import Foundation
import Observation

private struct SpeechServiceProfilesFile: Codable, Sendable {
    var profiles: [SpeechServiceProfile]
    var activeLiveProfileID: UUID?
    var activeASRProfileID: UUID?
    var activeTTSProfileID: UUID?
    var migratedLegacyLiveProfiles: Bool?
}

private struct LegacyLiveVoiceProfilesFile: Codable, Sendable {
    var profiles: [LiveVoiceProfile]
    var activeProfileID: UUID?
}

@MainActor
@Observable
final class SpeechServiceProfileStore {
    private(set) var profiles: [SpeechServiceProfile] = []
    private(set) var activeLiveProfileID: UUID?
    private(set) var activeASRProfileID: UUID?
    private(set) var activeTTSProfileID: UUID?
    private var migratedLegacyLiveProfiles: Bool = false

    @ObservationIgnored private let fileManager: FileManager
    @ObservationIgnored private let rootURL: URL
    @ObservationIgnored private let fileURL: URL
    @ObservationIgnored private let secretVault: AppSecretFileVault
    @ObservationIgnored private let logs: DebugLogStore

    init(
        fileManager: FileManager = .default,
        storageRootURL: URL? = nil,
        logs: DebugLogStore
    ) {
        let root = storageRootURL
            ?? LimareStorage.applicationSupport
                .appendingPathComponent(LimareStorage.bundleIdentifier, isDirectory: true)
        try? fileManager.createDirectory(
            at: root,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        self.fileManager = fileManager
        self.rootURL = root
        self.fileURL = root.appendingPathComponent("speech-services.json")
        self.secretVault = AppSecretFileVault(
            storageRootURL: root,
            fileName: "speech-service-secrets.json",
            fileManager: fileManager
        )
        self.logs = logs
        load()
    }

    var activeLiveProfile: SpeechServiceProfile? {
        guard let activeLiveProfileID else { return nil }
        guard let match = profiles.first(where: { $0.id == activeLiveProfileID }), match.supportsLive else {
            return nil
        }
        return match
    }

    var activeASRProfile: SpeechServiceProfile? {
        guard let activeASRProfileID else { return nil }
        guard let match = profiles.first(where: { $0.id == activeASRProfileID }), match.supportsASR else {
            return nil
        }
        return match
    }

    var activeTTSProfile: SpeechServiceProfile? {
        guard let activeTTSProfileID else { return nil }
        guard let match = profiles.first(where: { $0.id == activeTTSProfileID }), match.supportsTTS else {
            return nil
        }
        return match
    }

    func profile(id: UUID) -> SpeechServiceProfile? {
        profiles.first(where: { $0.id == id })
    }

    func hasStoredAPIKey(profileID: UUID) -> Bool {
        guard let value = secretVault.value(for: profileID.uuidString) else { return false }
        return !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    func setActiveLive(id: UUID?) {
        if let id {
            guard let p = profile(id: id), p.supportsLive else { return }
            activeLiveProfileID = id
        } else {
            activeLiveProfileID = nil
        }
        try? persist()
    }

    func setActiveASR(id: UUID?) {
        if let id {
            guard let p = profile(id: id), p.supportsASR else { return }
            activeASRProfileID = id
        } else {
            activeASRProfileID = nil
        }
        try? persist()
    }

    func setActiveTTS(id: UUID?) {
        if let id {
            guard let p = profile(id: id), p.supportsTTS else { return }
            activeTTSProfileID = id
        } else {
            activeTTSProfileID = nil
        }
        try? persist()
    }

    func validateProfile(_ profile: SpeechServiceProfile) throws -> SpeechServiceProfile {
        var updated = profile
        updated.name = profile.name.trimmingCharacters(in: .whitespacesAndNewlines)
        updated.baseURL = profile.baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        updated.selectedLiveModel = profile.selectedLiveModel.trimmingCharacters(in: .whitespacesAndNewlines)
        updated.selectedLiveVoice = profile.selectedLiveVoice.trimmingCharacters(in: .whitespacesAndNewlines)
        updated.selectedASRModel = profile.selectedASRModel.trimmingCharacters(in: .whitespacesAndNewlines)
        updated.selectedTTSModel = profile.selectedTTSModel.trimmingCharacters(in: .whitespacesAndNewlines)
        updated.selectedVoice = profile.selectedVoice.trimmingCharacters(in: .whitespacesAndNewlines)

        guard !updated.name.isEmpty else {
            throw SpeechServiceProfileError.nameRequired
        }
        guard updated.live != nil || updated.asr != nil || updated.tts != nil else {
            throw SpeechServiceProfileError.capabilityRequired
        }

        if case .header(let headerName) = updated.authScheme {
            let trimmed = headerName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                throw SpeechServiceProfileError.authHeaderNameRequired
            }
            updated.authScheme = .header(name: trimmed)
        }

        if updated.credentialSource == .none && updated.authScheme != .none {
            throw SpeechServiceProfileError.authSchemeRequiresCredentials
        }

        try SpeechHeaderValidator.validate(headers: updated.commonHeaders, authScheme: updated.authScheme)

        // Validate baseURL only when not inheriting from an existing ProviderConfiguration.
        if updated.credentialSource.existingProviderID == nil {
            if DeclarativeSpeechHTTPClient.containsForbiddenKeyPlaceholder(updated.baseURL) {
                throw SpeechServiceProfileError.keyPlaceholderNotAllowedInURL
            }
            _ = try DeclarativeSpeechHTTPClient.buildURL(baseURL: updated.baseURL, pathTemplate: "", variables: [:])
        }

        let defaultBaseForValidation = updated.credentialSource.existingProviderID == nil
            ? updated.baseURL
            : "https://example.com"
        let sampleCatalogVars = DeclarativeSpeechHTTPClient.templateVariables(
            model: "m",
            voice: "v",
            language: updated.language,
            query: "q",
            page: 1,
            cursor: "c",
            scope: "s"
        )

        func validateOverrideAndCatalogs(
            override: String?,
            modelList: DeclarativeCatalogQuerySpec?,
            voiceList: DeclarativeCatalogQuerySpec?
        ) throws -> String {
            var base = defaultBaseForValidation
            if let override {
                let trimmed = override.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    if DeclarativeSpeechHTTPClient.containsForbiddenKeyPlaceholder(trimmed) {
                        throw SpeechServiceProfileError.keyPlaceholderNotAllowedInURL
                    }
                    _ = try DeclarativeSpeechHTTPClient.buildURL(baseURL: trimmed, pathTemplate: "", variables: [:])
                    base = trimmed
                }
            }
            for catalog in [modelList, voiceList].compactMap({ $0 }) {
                if DeclarativeSpeechHTTPClient.containsForbiddenKeyPlaceholder(catalog.pathTemplate) {
                    throw SpeechServiceProfileError.keyPlaceholderNotAllowedInURL
                }
                _ = try DeclarativeSpeechHTTPClient.buildURL(
                    baseURL: base,
                    pathTemplate: catalog.pathTemplate,
                    variables: sampleCatalogVars
                )
                try SpeechHeaderValidator.validate(headers: catalog.extraHeaders, authScheme: updated.authScheme)
                if let body = catalog.bodyTemplate,
                   !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    _ = try DeclarativeSpeechHTTPClient.renderJSONTemplate(body, variables: sampleCatalogVars)
                }
            }
            return base
        }

        if let live = updated.live {
            _ = try validateOverrideAndCatalogs(
                override: live.baseURLOverride,
                modelList: live.modelList,
                voiceList: live.voiceList
            )
        }

        if let asr = updated.asr {
            let asrBase = try validateOverrideAndCatalogs(
                override: asr.baseURLOverride,
                modelList: asr.modelList,
                voiceList: nil
            )
            if DeclarativeSpeechHTTPClient.containsForbiddenKeyPlaceholder(asr.pathTemplate) {
                throw SpeechServiceProfileError.keyPlaceholderNotAllowedInURL
            }
            _ = try DeclarativeSpeechHTTPClient.buildURL(
                baseURL: asrBase,
                pathTemplate: asr.pathTemplate,
                variables: DeclarativeSpeechHTTPClient.templateVariables(model: "m", voice: "v", language: updated.language)
            )
            try SpeechHeaderValidator.validate(headers: asr.extraHeaders, authScheme: updated.authScheme)
            switch asr.requestFormat {
            case .multipartFormData, .rawBinaryAudio:
                break
            case .jsonTemplate(let template):
                _ = try DeclarativeSpeechHTTPClient.renderJSONTemplate(
                    template,
                    variables: DeclarativeSpeechHTTPClient.templateVariables(
                        model: "m",
                        voice: "v",
                        language: updated.language,
                        audioBase64: "QQ==",
                        audioDataURI: "data:audio/wav;base64,QQ=="
                    )
                )
            }
        }

        if let tts = updated.tts {
            let ttsBase = try validateOverrideAndCatalogs(
                override: tts.baseURLOverride,
                modelList: tts.modelList,
                voiceList: tts.voiceList
            )
            if DeclarativeSpeechHTTPClient.containsForbiddenKeyPlaceholder(tts.pathTemplate) {
                throw SpeechServiceProfileError.keyPlaceholderNotAllowedInURL
            }
            _ = try DeclarativeSpeechHTTPClient.buildURL(
                baseURL: ttsBase,
                pathTemplate: tts.pathTemplate,
                variables: DeclarativeSpeechHTTPClient.templateVariables(model: "m", voice: "v", language: updated.language)
            )
            try SpeechHeaderValidator.validate(headers: tts.extraHeaders, authScheme: updated.authScheme)
            switch tts.requestFormat {
            case .jsonTemplate(let template):
                _ = try DeclarativeSpeechHTTPClient.renderJSONTemplate(
                    template,
                    variables: DeclarativeSpeechHTTPClient.templateVariables(model: "m", voice: "v", text: "hi", language: updated.language)
                )
            }
        }

        return updated
    }

    func save(_ profile: SpeechServiceProfile, apiKey: String?) throws {
        var updated = try validateProfile(profile)

        let keyArg = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines)
        let keyID = updated.id.uuidString
        let previousSecret = secretVault.value(for: keyID)
        var didModifySecret = false

        switch updated.credentialSource {
        case .customAPIKey:
            if DeclarativeSpeechHTTPClient.containsForbiddenKeyPlaceholder(updated.baseURL) {
                throw SpeechServiceProfileError.keyPlaceholderNotAllowedInURL
            }
            _ = try DeclarativeSpeechHTTPClient.buildURL(baseURL: updated.baseURL, pathTemplate: "", variables: [:])
            if updated.authScheme != .none {
                if let keyArg, !keyArg.isEmpty {
                    try secretVault.setValue(keyArg, for: keyID)
                    didModifySecret = true
                } else {
                    guard hasStoredAPIKey(profileID: updated.id) else {
                        throw SpeechServiceProfileError.apiKeyRequired
                    }
                }
                updated.hasStoredAPIKey = true
            } else {
                if previousSecret != nil {
                    try? secretVault.removeValue(for: keyID)
                }
                updated.hasStoredAPIKey = false
            }

        case .existingProvider:
            if previousSecret != nil {
                try? secretVault.removeValue(for: keyID)
            }
            updated.hasStoredAPIKey = false

        case .none:
            if DeclarativeSpeechHTTPClient.containsForbiddenKeyPlaceholder(updated.baseURL) {
                throw SpeechServiceProfileError.keyPlaceholderNotAllowedInURL
            }
            _ = try DeclarativeSpeechHTTPClient.buildURL(baseURL: updated.baseURL, pathTemplate: "", variables: [:])
            if previousSecret != nil {
                try? secretVault.removeValue(for: keyID)
            }
            updated.hasStoredAPIKey = false
        }

        let hadLiveProfileBefore = profiles.contains(where: \.supportsLive)
        let previousProfiles = profiles
        let previousLive = activeLiveProfileID
        let previousASR = activeASRProfileID
        let previousTTS = activeTTSProfileID

        if let index = profiles.firstIndex(where: { $0.id == updated.id }) {
            profiles[index] = updated
        } else {
            profiles.append(updated)
        }
        if !hadLiveProfileBefore && updated.supportsLive && activeLiveProfileID == nil {
            activeLiveProfileID = updated.id
        }
        if activeLiveProfileID == updated.id && !updated.supportsLive {
            activeLiveProfileID = nil
        }
        if activeASRProfileID == updated.id && !updated.supportsASR {
            activeASRProfileID = nil
        }
        if activeTTSProfileID == updated.id && !updated.supportsTTS {
            activeTTSProfileID = nil
        }

        do {
            try persist()
        } catch {
            profiles = previousProfiles
            activeLiveProfileID = previousLive
            activeASRProfileID = previousASR
            activeTTSProfileID = previousTTS
            if didModifySecret {
                if let previousSecret {
                    try? secretVault.setValue(previousSecret, for: keyID)
                } else {
                    try? secretVault.removeValue(for: keyID)
                }
            }
            throw error
        }

        logs.info("SpeechService", "Saved speech service '\(updated.name)' (Live=\(updated.supportsLive), ASR=\(updated.supportsASR), TTS=\(updated.supportsTTS)).")
    }

    func delete(id: UUID) {
        profiles.removeAll { $0.id == id }
        try? secretVault.removeValue(for: id.uuidString)
        if activeLiveProfileID == id {
            activeLiveProfileID = nil
        }
        if activeASRProfileID == id {
            activeASRProfileID = nil
        }
        if activeTTSProfileID == id {
            activeTTSProfileID = nil
        }
        try? persist()
        logs.info("SpeechService", "Deleted speech service \(id.uuidString).")
    }

    /// Resolves `(baseURL, apiKey)` for an HTTP profile. Never silently falls back to a different Provider.
    func resolveConnection(
        for profile: SpeechServiceProfile,
        pendingAPIKey: String? = nil,
        providers: ProviderStore
    ) throws -> (baseURL: String, apiKey: String?) {
        switch profile.credentialSource {
        case .existingProvider(let providerID):
            guard let source = providers.providers.first(where: { $0.id == providerID }) else {
                throw SpeechServiceProfileError.providerNotFound
            }
            guard source.authenticationMode != .oauth else {
                throw SpeechServiceProfileError.oauthProviderNotSupported
            }
            let key: String? = (source.authenticationMode == .none || profile.authScheme == .none)
                ? nil
                : try providers.apiKey(providerID: source.id)
            return (baseURL: source.baseURL, apiKey: key)

        case .customAPIKey:
            if profile.authScheme == .none {
                return (baseURL: profile.baseURL, apiKey: nil)
            }
            let pending = pendingAPIKey?.trimmingCharacters(in: .whitespacesAndNewlines)
            let resolvedKey: String?
            if let pending, !pending.isEmpty {
                resolvedKey = pending
            } else {
                resolvedKey = secretVault.value(for: profile.id.uuidString)?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }
            guard let resolvedKey, !resolvedKey.isEmpty else {
                throw SpeechServiceProfileError.apiKeyRequired
            }
            return (baseURL: profile.baseURL, apiKey: resolvedKey)

        case .none:
            return (baseURL: profile.baseURL, apiKey: nil)
        }
    }

    /// Resolves WebSocket Live Voice connection (`ProviderConfiguration`, API key, protocol).
    /// Strictly forbids silent fallback when `.existingProvider(id)` is missing or switched to `.oauth`.
    func resolveLiveConnection(
        for profile: SpeechServiceProfile,
        pendingAPIKey: String? = nil,
        providers: ProviderStore
    ) throws -> (provider: ProviderConfiguration, apiKey: String?, protocolKind: LiveVoiceProtocol) {
        guard let liveSpec = profile.live else {
            throw SpeechServiceProfileError.capabilityRequired
        }

        switch profile.credentialSource {
        case .existingProvider(let providerID):
            guard let source = providers.providers.first(where: { $0.id == providerID }) else {
                throw SpeechServiceProfileError.providerNotFound
            }
            guard source.authenticationMode != .oauth else {
                throw SpeechServiceProfileError.oauthProviderNotSupported
            }
            let key: String? = (source.authenticationMode == .none || profile.authScheme == .none)
                ? nil
                : try providers.apiKey(providerID: source.id)

            var effectiveProvider = source
            effectiveProvider.protocolAdapter = liveSpec.protocolKind.requiredProviderFormat
            if !profile.commonHeaders.isEmpty {
                effectiveProvider.extraHeaders = DeclarativeSpeechHTTPClient.mergedHeaders(
                    effectiveProvider.extraHeaders,
                    profile.commonHeaders
                )
            }
            if let override = liveSpec.baseURLOverride?.trimmingCharacters(in: .whitespacesAndNewlines),
               !override.isEmpty {
                effectiveProvider.baseURL = override
            }
            return (provider: effectiveProvider, apiKey: key, protocolKind: liveSpec.protocolKind)

        case .customAPIKey, .none:
            let override = liveSpec.baseURLOverride?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let primary = profile.baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
            let rawEndpoint = !override.isEmpty ? override : primary
            let endpoint = rawEndpoint.isEmpty ? liveSpec.protocolKind.defaultBaseURL : rawEndpoint
            guard let components = URLComponents(string: endpoint),
                  let host = components.host, !host.isEmpty else {
                throw SpeechServiceProfileError.endpointRequired
            }

            let resolvedKey: String?
            if profile.credentialSource == .none || profile.authScheme == .none {
                resolvedKey = nil
            } else {
                let pending = pendingAPIKey?.trimmingCharacters(in: .whitespacesAndNewlines)
                if let pending, !pending.isEmpty {
                    resolvedKey = pending
                } else {
                    resolvedKey = secretVault.value(for: profile.id.uuidString)?
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                }
                guard let keyVal = resolvedKey, !keyVal.isEmpty else {
                    throw SpeechServiceProfileError.apiKeyRequired
                }
            }

            let displayName = profile.name.trimmingCharacters(in: .whitespacesAndNewlines)
            let provider = ProviderConfiguration(
                id: profile.id,
                name: displayName.isEmpty ? liveSpec.protocolKind.displayName : displayName,
                baseURL: endpoint,
                appendV1Suffix: liveSpec.protocolKind != .qwenOmniRealtime,
                apiFormat: liveSpec.protocolKind.requiredProviderFormat,
                extraHeaders: profile.commonHeaders,
                hasStoredSecret: resolvedKey != nil,
                providerIdentity: .custom,
                authenticationSelection: (resolvedKey == nil) ? .none : .legacy(.bearer)
            )
            return (provider: provider, apiKey: resolvedKey, protocolKind: liveSpec.protocolKind)
        }
    }

    /// Best-effort baseURL resolution for cache key computation without requiring live credential access.
    func resolvedBaseURL(for profile: SpeechServiceProfile, providers: ProviderStore) -> String {
        switch profile.credentialSource {
        case .existingProvider(let providerID):
            return providers.providers.first(where: { $0.id == providerID })?.baseURL ?? profile.baseURL
        case .customAPIKey, .none:
            return profile.baseURL
        }
    }

    // MARK: - Spec Import / Export (Strictly Credential-Free)

    func exportSpecJSON(for profile: SpeechServiceProfile) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(profile.toExportSpec())
        return String(data: data, encoding: .utf8) ?? "{}"
    }

    func decodeSpecJSON(_ jsonString: String) throws -> SpeechServiceSpecExport {
        guard let data = jsonString.data(using: .utf8) else {
            throw SpeechServiceProfileError.invalidSpecJSON("UTF-8 encoding error.")
        }
        do {
            return try JSONDecoder().decode(SpeechServiceSpecExport.self, from: data)
        } catch {
            throw SpeechServiceProfileError.invalidSpecJSON(error.localizedDescription)
        }
    }

    func importSpecJSON(_ jsonString: String) throws -> SpeechServiceProfile {
        let spec = try decodeSpecJSON(jsonString)
        let profile = try validateProfile(SpeechServicePresetCatalog.makeProfile(from: spec))
        if profile.authScheme == .none {
            try save(profile, apiKey: nil)
        }
        return profile
    }

    // MARK: - Persistence & Legacy Live Migration

    private func load() {
        if fileManager.fileExists(atPath: fileURL.path) {
            do {
                let data = try Data(contentsOf: fileURL)
                let decoded = try JSONDecoder().decode(SpeechServiceProfilesFile.self, from: data)
                profiles = decoded.profiles.map { profile in
                    var item = profile
                    if item.credentialSource.isCustomAPIKey && item.authScheme != .none {
                        item.hasStoredAPIKey = hasStoredAPIKey(profileID: item.id)
                    } else {
                        item.hasStoredAPIKey = false
                    }
                    return item
                }
                if let liveID = decoded.activeLiveProfileID,
                   let match = profiles.first(where: { $0.id == liveID }), match.supportsLive {
                    activeLiveProfileID = liveID
                } else {
                    activeLiveProfileID = nil
                }
                if let asrID = decoded.activeASRProfileID,
                   let match = profiles.first(where: { $0.id == asrID }), match.supportsASR {
                    activeASRProfileID = asrID
                } else {
                    activeASRProfileID = nil
                }
                if let ttsID = decoded.activeTTSProfileID,
                   let match = profiles.first(where: { $0.id == ttsID }), match.supportsTTS {
                    activeTTSProfileID = ttsID
                } else {
                    activeTTSProfileID = nil
                }
                migratedLegacyLiveProfiles = decoded.migratedLegacyLiveProfiles ?? false
            } catch {
                logs.error("SpeechService", "Failed to load speech service profiles: \(error.localizedDescription)")
            }
        }
        migrateLegacyLiveProfilesIfNeeded()
    }

    private func migrateLegacyLiveProfilesIfNeeded() {
        guard !migratedLegacyLiveProfiles else { return }
        let legacyFileURL = rootURL.appendingPathComponent("live-voice-profiles.json")
        guard fileManager.fileExists(atPath: legacyFileURL.path) else { return }

        do {
            let data = try Data(contentsOf: legacyFileURL)
            let decoded = try JSONDecoder().decode(LegacyLiveVoiceProfilesFile.self, from: data)
            let legacySecrets = AppSecretFileVault(
                storageRootURL: rootURL,
                fileName: "live-voice-secrets.json",
                fileManager: fileManager
            )

            for legacy in decoded.profiles {
                guard !profiles.contains(where: { $0.id == legacy.id }) else { continue }

                let matchedPreset = SpeechServicePresetCatalog.livePreset(for: legacy.protocolKind)
                let trimmedLegacyEndpoint = legacy.endpointURL.trimmingCharacters(in: .whitespacesAndNewlines)

                let isOfficialOrEmptyEndpoint: Bool = {
                    guard !trimmedLegacyEndpoint.isEmpty else { return true }
                    guard let presetBase = matchedPreset?.baseURL,
                          let legacyURL = URL(string: trimmedLegacyEndpoint),
                          let officialURL = URL(string: presetBase) else {
                        return false
                    }
                    return DeclarativeSpeechHTTPClient.isSameOrigin(legacyURL, officialURL)
                }()

                var liveSpec = matchedPreset?.live ?? DeclarativeLiveSpec(
                    protocolKind: legacy.protocolKind,
                    defaultModel: legacy.modelID,
                    defaultVoice: legacy.voice
                )
                liveSpec.protocolKind = legacy.protocolKind
                liveSpec.baseURLOverride = nil

                let mappedCred: SpeechCredentialSource
                switch legacy.credentialSource {
                case .existingProvider(let pid):
                    mappedCred = .existingProvider(pid)
                case .customAPIKey:
                    mappedCred = .customAPIKey
                }

                var hasSecret = false
                if case .customAPIKey = mappedCred,
                   let secret = legacySecrets.value(for: legacy.id.uuidString)?
                    .trimmingCharacters(in: .whitespacesAndNewlines),
                   !secret.isEmpty {
                    try? secretVault.setValue(secret, for: legacy.id.uuidString)
                    hasSecret = true
                }

                let resolvedBaseURL: String
                let migratedASR: DeclarativeASRSpec?
                let migratedTTS: DeclarativeTTSSpec?
                if isOfficialOrEmptyEndpoint {
                    resolvedBaseURL = matchedPreset?.baseURL ?? legacy.protocolKind.defaultBaseURL
                    migratedASR = matchedPreset?.asr
                    migratedTTS = matchedPreset?.tts
                } else {
                    // Custom proxy URL: inherit endpoint as primary baseURL and DO NOT attach official vendor ASR/TTS specs
                    // so proxy API keys are never sent to official third-party hosts.
                    resolvedBaseURL = trimmedLegacyEndpoint
                    migratedASR = nil
                    migratedTTS = nil
                }

                let liveVoiceLabel = liveSpec.suggestedVoices.first(where: { $0.id == legacy.voice })?.label
                let ttsVoice = migratedTTS?.defaultVoice ?? ""
                let ttsVoiceLabel = migratedTTS?.suggestedVoices.first(where: { $0.id == ttsVoice })?.label

                let migrated = SpeechServiceProfile(
                    id: legacy.id,
                    name: legacy.name,
                    presetID: matchedPreset?.presetID,
                    baseURL: resolvedBaseURL,
                    authScheme: matchedPreset?.authScheme ?? .bearer,
                    commonHeaders: matchedPreset?.commonHeaders ?? [:],
                    credentialSource: mappedCred,
                    live: liveSpec,
                    asr: migratedASR,
                    tts: migratedTTS,
                    selectedLiveModel: legacy.modelID,
                    selectedLiveVoice: legacy.voice,
                    selectedLiveVoiceLabel: liveVoiceLabel,
                    selectedASRModel: migratedASR?.defaultModel ?? "",
                    selectedTTSModel: migratedTTS?.defaultModel ?? "",
                    selectedVoice: ttsVoice,
                    selectedVoiceLabel: ttsVoiceLabel,
                    language: legacy.language,
                    hasStoredAPIKey: hasSecret
                )
                profiles.append(migrated)
            }

            if activeLiveProfileID == nil {
                let candidateID = decoded.activeProfileID ?? decoded.profiles.first?.id
                if let candidateID,
                   let match = profiles.first(where: { $0.id == candidateID }),
                   match.supportsLive {
                    activeLiveProfileID = candidateID
                }
            }

            migratedLegacyLiveProfiles = true
            try persist()
            logs.info("SpeechService", "Migrated \(decoded.profiles.count) legacy Live Voice profile(s) into unified speech services.")
        } catch {
            logs.error("SpeechService", "Failed migrating legacy Live Voice profiles: \(error.localizedDescription)")
        }
    }

    private func persist() throws {
        let payload = SpeechServiceProfilesFile(
            profiles: profiles,
            activeLiveProfileID: activeLiveProfileID,
            activeASRProfileID: activeASRProfileID,
            activeTTSProfileID: activeTTSProfileID,
            migratedLegacyLiveProfiles: migratedLegacyLiveProfiles
        )
        let data = try JSONEncoder().encode(payload)
        try data.write(to: fileURL, options: [.atomic])
        try? fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
    }
}
