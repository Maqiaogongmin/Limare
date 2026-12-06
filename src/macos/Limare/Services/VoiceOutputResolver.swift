import Foundation

@MainActor
final class VoiceOutputResolver {
    private let providers: ProviderStore
    private let speechServices: SpeechServiceProfileStore?
    private let declarativeClient: DeclarativeSpeechHTTPClient
    private let audioValidator: AudioDataValidating
    private let logs: DebugLogStore

    init(
        providers: ProviderStore,
        speechServices: SpeechServiceProfileStore? = nil,
        declarativeClient: DeclarativeSpeechHTTPClient = DeclarativeSpeechHTTPClient(),
        audioValidator: AudioDataValidating = AVAudioDataValidator(),
        logs: DebugLogStore
    ) {
        self.providers = providers
        self.speechServices = speechServices
        self.declarativeClient = declarativeClient
        self.audioValidator = audioValidator
        self.logs = logs
    }

    /// Identifies the configured Speech Service; audio synthesized under one configuration
    /// is not replayed under another. Nil when no Speech Service is configured.
    var configurationKey: String? {
        guard let activeProfile = speechServices?.activeTTSProfile,
              let speechServices else { return nil }
        let resolvedBase = speechServices.resolvedBaseURL(for: activeProfile, providers: providers)
        return activeProfile.ttsConfigurationFingerprint(resolvedBaseURL: resolvedBase)
    }

    func prepare(text: String) async throws -> PreparedVoiceOutput {
        let sanitized = VoiceTextSanitizer.sanitize(text)
        guard !sanitized.isEmpty else {
            throw VoiceOutputError.noSpeakableText
        }

        var candidateErrors: [String] = []

        // 0. If an explicit Speech Service is assigned in Settings -> Voice, try it first.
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
        }

        // 1. Fallback to System Speech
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
