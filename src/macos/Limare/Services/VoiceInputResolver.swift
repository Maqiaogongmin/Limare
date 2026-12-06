import Foundation

@MainActor
final class VoiceInputResolver {
    private let providers: ProviderStore
    private let speechServices: SpeechServiceProfileStore?
    private let declarativeClient: DeclarativeSpeechHTTPClient
    private let systemSpeechTranscriber: any SystemSpeechTranscribing
    private let logs: DebugLogStore

    init(
        providers: ProviderStore,
        speechServices: SpeechServiceProfileStore? = nil,
        declarativeClient: DeclarativeSpeechHTTPClient = DeclarativeSpeechHTTPClient(),
        systemSpeechTranscriber: any SystemSpeechTranscribing = SystemSpeechTranscriber(),
        logs: DebugLogStore
    ) {
        self.providers = providers
        self.speechServices = speechServices
        self.declarativeClient = declarativeClient
        self.systemSpeechTranscriber = systemSpeechTranscriber
        self.logs = logs
    }

    func transcribe(audioFileURL: URL, duration: Double) async throws -> VoiceTranscriptionResult {
        let audioData: Data
        do {
            audioData = try Data(contentsOf: audioFileURL)
        } catch {
            throw VoiceInputError.recordingFailed(String(localized: "Failed to read recorded audio file: \(error.localizedDescription)"))
        }

        var candidateErrors: [String] = []

        // 0. If an explicit Speech Service is assigned in Settings -> Voice, try it first.
        if let activeProfile = speechServices?.activeASRProfile,
           let asrSpec = activeProfile.asr,
           let speechServices {
            let modelID = activeProfile.effectiveASRModel
            logs.info("VoiceInput", "Attempting declarative cloud ASR with '\(activeProfile.name)' (\(modelID))...")
            do {
                let conn = try speechServices.resolveConnection(for: activeProfile, providers: providers)
                let text = try await declarativeClient.transcribeAudio(
                    baseURL: conn.baseURL,
                    authScheme: activeProfile.authScheme,
                    apiKey: conn.apiKey,
                    commonHeaders: activeProfile.commonHeaders,
                    spec: asrSpec,
                    modelID: modelID,
                    language: activeProfile.language,
                    audioData: audioData
                )
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else {
                    throw VoiceInputError.emptyTranscription
                }
                logs.info("VoiceInput", "Declarative cloud ASR succeeded with '\(activeProfile.name)' (\(trimmed.count) chars, \(String(format: "%.1f", duration))s)")
                return VoiceTranscriptionResult(
                    text: trimmed,
                    providerID: activeProfile.id,
                    modelID: modelID.isEmpty ? nil : modelID,
                    source: "cloud",
                    durationSeconds: duration
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                let errMsg = "\(activeProfile.name)/\(modelID.isEmpty ? "asr" : modelID): \(error.localizedDescription)"
                logs.info("VoiceInput", "Declarative cloud ASR failed: \(errMsg). Falling back to System Speech...")
                candidateErrors.append(errMsg)
            }
        }

        // 1. Fallback to System Speech
        logs.info("VoiceInput", "Falling back to macOS System Speech recognition...")
        do {
            let text = try await systemSpeechTranscriber.transcribe(audioFileURL: audioFileURL)
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                throw VoiceInputError.emptyTranscription
            }
            logs.info("VoiceInput", "System Speech succeeded (\(trimmed.count) chars, \(String(format: "%.1f", duration))s)")
            return VoiceTranscriptionResult(
                text: trimmed,
                providerID: nil,
                modelID: nil,
                source: "system_speech",
                durationSeconds: duration
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            let sysErr = error.localizedDescription
            logs.error("VoiceInput", "System Speech failed: \(sysErr)")
            if candidateErrors.isEmpty {
                throw error
            } else {
                throw VoiceInputError.transcriptionFailed(String(localized: "All ASR attempts failed. Cloud: [\(candidateErrors.joined(separator: ", "))]; System Speech: \(sysErr)"))
            }
        }
    }
}
