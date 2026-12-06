import Foundation

public enum SpeechServicePresetCatalog {
    public static var presets: [SpeechServiceSpecExport] {
        let suggestions = SpeechCatalogSuggestionsUpdater.shared.currentSuggestions()
        return cachedBasePresets.map { mergeDisplaySuggestions($0, suggestions: suggestions[$0.presetID]) }
    }

    public static func preset(id: String) -> SpeechServiceSpecExport? {
        guard let base = cachedBasePresets.first(where: { $0.presetID == id }) else { return nil }
        let suggestions = SpeechCatalogSuggestionsUpdater.shared.currentSuggestions()[id]
        return mergeDisplaySuggestions(base, suggestions: suggestions)
    }

    public static func livePreset(for protocolKind: LiveVoiceProtocol) -> SpeechServiceSpecExport? {
        if protocolKind == .openAIGPTLive {
            return preset(id: "openai")
        }
        return presets.first { $0.live?.protocolKind == protocolKind }
    }

    public static func supportsExistingProviderBinding(presetID: String?) -> Bool {
        presetID == "openai-compatible"
    }

    public static func suggestedModels(
        forPresetID presetID: String?,
        capabilityBase: [String],
        keyPath: KeyPath<PresetCatalogSuggestions, [String]>
    ) -> [String] {
        let remote = presetID.flatMap { SpeechCatalogSuggestionsUpdater.shared.currentSuggestions()[$0]?[keyPath: keyPath] } ?? []
        return mergeUniqueStrings(remote.isEmpty ? capabilityBase : remote, [])
    }

    public static func suggestedVoices(
        forPresetID presetID: String?,
        capabilityBase: [SpeechVoiceOption],
        keyPath: KeyPath<PresetCatalogSuggestions, [SpeechVoiceOption]>
    ) -> [SpeechVoiceOption] {
        let remote = presetID.flatMap { SpeechCatalogSuggestionsUpdater.shared.currentSuggestions()[$0]?[keyPath: keyPath] } ?? []
        return mergeUniqueVoices(remote.isEmpty ? capabilityBase : remote, [])
    }

    public static func makeProfile(
        from preset: SpeechServiceSpecExport,
        existingProviderID: UUID? = nil
    ) -> SpeechServiceProfile {
        let useExisting = supportsExistingProviderBinding(presetID: preset.presetID) && existingProviderID != nil
        return SpeechServiceProfile(
            id: UUID(),
            name: preset.displayName,
            presetID: preset.presetID,
            baseURL: preset.baseURL,
            authScheme: preset.authScheme,
            commonHeaders: preset.commonHeaders,
            credentialSource: useExisting ? .existingProvider(existingProviderID!) : (preset.authScheme == .none ? .none : .customAPIKey),
            live: preset.live,
            asr: preset.asr,
            tts: preset.tts,
            selectedLiveModel: preset.live?.defaultModel ?? "",
            selectedLiveVoice: preset.live?.defaultVoice ?? "",
            selectedLiveVoiceLabel: preset.live?.suggestedVoices.first(where: { $0.id == preset.live?.defaultVoice })?.label,
            selectedASRModel: preset.asr?.defaultModel ?? "",
            selectedTTSModel: preset.tts?.defaultModel ?? "",
            selectedVoice: preset.tts?.defaultVoice ?? "",
            selectedVoiceLabel: preset.tts?.suggestedVoices.first(where: { $0.id == preset.tts?.defaultVoice })?.label,
            language: .system,
            hasStoredAPIKey: false
        )
    }

    static func mergeDisplaySuggestions(
        _ base: SpeechServiceSpecExport,
        suggestions: PresetCatalogSuggestions?
    ) -> SpeechServiceSpecExport {
        guard let suggestions else { return base }
        var copy = base
        if var live = copy.live {
            live.suggestedModels = mergeUniqueStrings(suggestions.liveModels, live.suggestedModels)
            live.suggestedVoices = mergeUniqueVoices(suggestions.liveVoices, live.suggestedVoices)
            copy.live = live
        }
        if var asr = copy.asr {
            asr.suggestedModels = mergeUniqueStrings(suggestions.asrModels, asr.suggestedModels)
            copy.asr = asr
        }
        if var tts = copy.tts {
            tts.suggestedModels = mergeUniqueStrings(suggestions.ttsModels, tts.suggestedModels)
            tts.suggestedVoices = mergeUniqueVoices(suggestions.ttsVoices, tts.suggestedVoices)
            copy.tts = tts
        }
        return copy
    }

    private static func mergeUniqueStrings(_ primary: [String], _ secondary: [String]) -> [String] {
        var result: [String] = []
        var seen = Set<String>()
        for item in primary + secondary {
            let trimmed = item.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { continue }
            result.append(trimmed)
        }
        return result
    }

    private static func mergeUniqueVoices(_ primary: [SpeechVoiceOption], _ secondary: [SpeechVoiceOption]) -> [SpeechVoiceOption] {
        var result: [SpeechVoiceOption] = []
        var seen = Set<String>()
        for item in primary + secondary {
            let id = item.id.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !id.isEmpty, seen.insert(id).inserted else { continue }
            result.append(SpeechVoiceOption(id: id, label: item.label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? id : item.label))
        }
        return result
    }

    /// Loads presets strictly from the trusted app bundle (or relative workspace path in CLI tests). Never downloads from remote.
    static func loadPresets() -> [SpeechServiceSpecExport] {
        let decoder = JSONDecoder()

        if let bundled = Bundle.main.url(forResource: "speech-service-presets", withExtension: "json"),
           let data = try? Data(contentsOf: bundled),
           let parsed = try? decoder.decode([SpeechServiceSpecExport].self, from: data) {
            return parsed
        }

        let candidates = [
            "src/macos/Limare/Resources/speech-service-presets.json",
            "../src/macos/Limare/Resources/speech-service-presets.json",
            "../../src/macos/Limare/Resources/speech-service-presets.json",
            "Resources/speech-service-presets.json",
        ]
        for path in candidates {
            if let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
               let parsed = try? decoder.decode([SpeechServiceSpecExport].self, from: data) {
                return parsed
            }
        }
        return []
    }

    private static let cachedBasePresets: [SpeechServiceSpecExport] = loadPresets()
}
