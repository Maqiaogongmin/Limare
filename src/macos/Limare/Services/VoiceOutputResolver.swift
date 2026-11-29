import Foundation

@MainActor
final class VoiceOutputResolver {
    private let modelGroups: ModelGroupStore?
    private let providers: ProviderStore
    private let speechServices: SpeechServiceProfileStore?
    private let speechClient: OpenAIAudioSpeechClient
    private let geminiClient: GeminiTTSClient
    private let declarativeClient: DeclarativeSpeechHTTPClient
    private let audioValidator: AudioDataValidating
    private let logs: DebugLogStore

    init(
        modelGroups: ModelGroupStore?,
        providers: ProviderStore,
        speechServices: SpeechServiceProfileStore? = nil,
        speechClient: OpenAIAudioSpeechClient = OpenAIAudioSpeechClient(),
        geminiClient: GeminiTTSClient = GeminiTTSClient(),
        declarativeClient: DeclarativeSpeechHTTPClient = DeclarativeSpeechHTTPClient(),
        audioValidator: AudioDataValidating = AVAudioDataValidator(),
        logs: DebugLogStore
    ) {
        self.modelGroups = modelGroups
        self.providers = providers
        self.speechServices = speechServices
        self.speechClient = speechClient
        self.geminiClient = geminiClient
        self.declarativeClient = declarativeClient
        self.audioValidator = audioValidator
        self.logs = logs
    }

    /// Identifies the configured voice output group or active Speech Service; audio synthesized
    /// under one configuration is not replayed under another. Nil when neither is configured.
    var configurationKey: String? {
        if let activeProfile = speechServices?.activeTTSProfile,
           let speechServices {
            let resolvedBase = speechServices.resolvedBaseURL(for: activeProfile, providers: providers)
            return activeProfile.ttsConfigurationFingerprint(resolvedBaseURL: resolvedBase)
        }
        guard let modelGroups,
              let groupID = modelGroups.voiceOutputGroupId,
              let group = modelGroups.group(for: groupID) else { return nil }
        return ([group.id] + group.memberEntryIds).joined(separator: "|")
    }

    func prepare(text: String, sessionSeed: Int = 0) async throws -> PreparedVoiceOutput {
        let sanitized = VoiceTextSanitizer.sanitize(text)
        guard !sanitized.isEmpty else {
            throw VoiceOutputError.noSpeakableText
        }

        var candidateErrors: [String] = []

        // 0. If an explicit Speech Service is assigned in Settings -> Voice, it takes precedence.
        if let activeProfile = speechServices?.activeTTSProfile,
           let ttsSpec = activeProfile.tts,
           let speechServices {
            let maxChars = max(200, ttsSpec.maxChunkCharacters)
            let chunks = VoiceTextChunker.progressiveChunk(sanitized, maxCharacters: maxChars)
            if let firstChunk = chunks.first {
                let modelID = activeProfile.effectiveTTSModel
                let voiceID = activeProfile.effectiveVoice
                do {
                    let conn = try speechServices.resolveConnection(for: activeProfile, providers: providers)
                    let declarativeClient = self.declarativeClient
                    let audioValidator = self.audioValidator
                    let authScheme = activeProfile.authScheme
                    let commonHeaders = activeProfile.commonHeaders
                    let language = activeProfile.language
                    let synthesize: @Sendable (String) async throws -> Data = { chunk in
                        let data = try await declarativeClient.synthesizeSpeech(
                            baseURL: conn.baseURL,
                            authScheme: authScheme,
                            apiKey: conn.apiKey,
                            commonHeaders: commonHeaders,
                            spec: ttsSpec,
                            modelID: modelID,
                            voiceID: voiceID,
                            language: language,
                            text: chunk
                        )
                        try audioValidator.validate(data)
                        return data
                    }

                    logs.info("VoiceOutput", "Attempting declarative cloud TTS with '\(activeProfile.name)' (\(sanitized.count) chars, \(chunks.count) chunks)...")
                    try Task.checkCancellation()
                    let firstSegment = try await synthesize(firstChunk)
                    let label = activeProfile.name
                    logs.info("VoiceOutput", "Declarative cloud TTS started with '\(activeProfile.name)' (first chunk \(firstSegment.count) bytes)")
                    return .cloud(CloudVoiceSynthesis(
                        providerID: activeProfile.id,
                        modelID: modelID.isEmpty ? voiceID : modelID,
                        label: label,
                        chunks: chunks,
                        firstSegment: firstSegment,
                        synthesize: synthesize
                    ))
                } catch {
                    if Self.isCancellation(error) || Task.isCancelled {
                        throw CancellationError()
                    }
                    let errMsg = "\(activeProfile.name): \(error.localizedDescription)"
                    logs.info("VoiceOutput", "Declarative cloud TTS failed: \(errMsg). Falling back to System Voice...")
                    candidateErrors.append(errMsg)
                }
            }
        } else {
            // 1. Resolve Voice Output Group candidates
            var candidates: [(provider: ProviderConfiguration, modelID: String, entryId: String)] = []

            if let modelGroups,
               let groupID = modelGroups.voiceOutputGroupId,
               let group = modelGroups.group(for: groupID) {
                candidates = modelGroups.voiceOutputCandidates(for: group, providers: providers.providers, sessionSeed: sessionSeed)
                if candidates.isEmpty && !group.memberEntryIds.isEmpty {
                    for entryId in group.memberEntryIds {
                        let taskEval = ModelGroupStore.evaluateMemberTaskEligibility(
                            entryId: entryId,
                            task: .voiceOutputTTS,
                            providers: providers.providers
                        )
                        let pName = taskEval.provider?.name ?? "Provider"
                        let mId = taskEval.model?.id ?? (ModelGroup.parseEntryId(entryId)?.modelID ?? "Model")
                        let reason = taskEval.readiness.diagnosticReason
                        candidateErrors.append("\(pName)/\(mId): \(reason)")
                    }
                }
            }

            // 2. Try cloud candidates in order
            for candidate in candidates {
                try Task.checkCancellation()
                let provider = candidate.provider
                let modelID = candidate.modelID
                let apiKey: String?

                let route = VoiceOutputRouting.route(provider: provider, modelID: modelID)
                switch route {
                case .protocolUnsupported(let reason):
                    let errMsg = "\(provider.name)/\(modelID): \(reason)"
                    logs.info("VoiceOutput", "\(errMsg). Trying next candidate or fallback...")
                    candidateErrors.append(errMsg)
                    continue
                case .geminiNativeInteractions, .openAIAudioSpeech:
                    break
                }

                switch provider.authenticationMode {
                case .oauth:
                    let errMsg = "\(provider.name)/\(modelID): OAuth does not authorize speech synthesis (API Key required)"
                    logs.info("VoiceOutput", "\(errMsg). Trying next candidate or fallback...")
                    candidateErrors.append(errMsg)
                    continue
                case .none:
                    apiKey = nil
                case .bearer, .azureAPIKey:
                    do {
                        apiKey = try providers.apiKey(providerID: provider.id)
                    } catch {
                        let errMsg = "\(provider.name)/\(modelID): Credential resolution failed"
                        logs.info("VoiceOutput", "\(errMsg). Trying next candidate or fallback...")
                        candidateErrors.append(errMsg)
                        continue
                    }
                }

                let (maxChars, maxBytes): (Int, Int?) = {
                    switch route {
                    case .geminiNativeInteractions:
                        return (GeminiTTSClient.maxChunkCharacters, GeminiTTSClient.maxChunkBytes)
                    case .openAIAudioSpeech, .protocolUnsupported:
                        return (VoiceOutputDefaults.maxChunkCharacters, nil)
                    }
                }()
                let chunks = VoiceTextChunker.progressiveChunk(sanitized, maxCharacters: maxChars, maxBytes: maxBytes)
                guard let firstChunk = chunks.first else {
                    throw VoiceOutputError.noSpeakableText
                }

                let speechClient = self.speechClient
                let geminiClient = self.geminiClient
                let audioValidator = self.audioValidator
                let synthesize: @Sendable (String) async throws -> Data = { chunk in
                    let data: Data
                    switch route {
                    case .geminiNativeInteractions:
                        data = try await geminiClient.synthesizeSpeech(
                            provider: provider,
                            apiKey: apiKey,
                            modelID: modelID,
                            text: chunk,
                            voice: GeminiTTSClient.defaultVoice
                        )
                    case .openAIAudioSpeech:
                        data = try await speechClient.synthesizeSpeech(
                            provider: provider,
                            apiKey: apiKey,
                            modelID: modelID,
                            text: chunk
                        )
                    case .protocolUnsupported:
                        throw VoiceOutputError.synthesisFailed(String(localized: "Protocol unsupported"))
                    }
                    try audioValidator.validate(data)
                    return data
                }

                logs.info("VoiceOutput", "Attempting cloud TTS with \(provider.name) / \(modelID) (\(sanitized.count) chars, \(chunks.count) chunks)...")

                // Only the first chunk picks the candidate; the rest are synthesized while it plays.
                let firstSegment: Data
                do {
                    try Task.checkCancellation()
                    firstSegment = try await synthesize(firstChunk)
                } catch {
                    if Self.isCancellation(error) || Task.isCancelled {
                        throw CancellationError()
                    }
                    let errMsg = "\(provider.name)/\(modelID) chunk 1/\(chunks.count): \(error.localizedDescription)"
                    logs.info("VoiceOutput", "Cloud TTS failed: \(errMsg). Trying next candidate or fallback...")
                    candidateErrors.append(errMsg)
                    continue
                }

                let modelDisplayName = provider.models.first(where: { $0.id == modelID })?.displayName ?? modelID
                logs.info("VoiceOutput", "Cloud TTS started with \(provider.name) / \(modelID) (\(sanitized.count) chars, \(chunks.count) chunks, first chunk \(firstSegment.count) bytes)")
                return .cloud(CloudVoiceSynthesis(
                    providerID: provider.id,
                    modelID: modelID,
                    label: "\(provider.name) · \(modelDisplayName)",
                    chunks: chunks,
                    firstSegment: firstSegment,
                    synthesize: synthesize
                ))
            }
        }

        // 3. Fallback to System Speech
        let fallbackReason = candidateErrors.isEmpty ? nil : candidateErrors.joined(separator: "; ")
        if let fallbackReason {
            logs.info("VoiceOutput", "Falling back to macOS System Voice due to: \(fallbackReason)")
        } else {
            logs.info("VoiceOutput", "Falling back to macOS System Voice (\(sanitized.count) chars)...")
        }
        return .system(text: sanitized, fallbackReason: fallbackReason)
    }

    static func isCancellation(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        if let urlError = error as? URLError, urlError.code == .cancelled { return true }
        let nsError = error as NSError
        return nsError.domain == "Swift.CancellationError"
            || (nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled)
    }
}
