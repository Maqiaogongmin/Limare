import Foundation

public enum LiveVoiceCredentialSource: Codable, Equatable, Hashable, Sendable {
    case existingProvider(UUID)
    case customAPIKey

    public var isCustomAPIKey: Bool {
        if case .customAPIKey = self { return true }
        return false
    }

    public var existingProviderID: UUID? {
        if case .existingProvider(let id) = self { return id }
        return nil
    }
}

public enum LiveVoiceLanguage: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case system
    case auto
    case zhCN = "zh-CN"
    case zhTW = "zh-TW"
    case enUS = "en-US"
    case jaJP = "ja-JP"
    case koKR = "ko-KR"
    case esES = "es-ES"
    case frFR = "fr-FR"
    case deDE = "de-DE"

    public var displayName: String {
        switch self {
        case .system:
            return String(localized: "System Default")
        case .auto:
            return String(localized: "Auto-detect")
        case .zhCN:
            return "简体中文"
        case .zhTW:
            return "繁體中文"
        case .enUS:
            return "English"
        case .jaJP:
            return "日本語"
        case .koKR:
            return "한국어"
        case .esES:
            return "Español"
        case .frFR:
            return "Français"
        case .deDE:
            return "Deutsch"
        }
    }

    public var resolvedBCP47Code: String? {
        switch self {
        case .auto:
            return nil
        case .system:
            return Self.systemPreferredBCP47()
        case .zhCN, .zhTW, .enUS, .jaJP, .koKR, .esES, .frFR, .deDE:
            return rawValue
        }
    }

    public var resolvedISO639_1Code: String? {
        guard let bcp = resolvedBCP47Code else { return nil }
        let code = bcp.split(whereSeparator: { $0 == "-" || $0 == "_" }).first.map { String($0).lowercased() }
        return (code?.isEmpty == false) ? code : nil
    }

    public var resolvedInstructionLanguageName: String? {
        guard let bcp = resolvedBCP47Code else { return nil }
        switch bcp {
        case "zh-CN": return "Simplified Chinese (简体中文)"
        case "zh-TW": return "Traditional Chinese (繁體中文)"
        case "en-US": return "English"
        case "ja-JP": return "Japanese"
        case "ko-KR": return "Korean"
        case "es-ES": return "Spanish"
        case "fr-FR": return "French"
        case "de-DE": return "German"
        default:
            return Locale(identifier: "en").localizedString(forIdentifier: bcp) ?? bcp
        }
    }

    public var testGreetingText: String {
        switch self {
        case .auto, .zhCN:
            return "你好，有什么可以帮你？"
        case .zhTW:
            return "你好，有什麼可以幫你？"
        case .system:
            switch resolvedBCP47Code {
            case "zh-TW": return "你好，有什麼可以幫你？"
            case "en-US": return "Hello, how can I help you?"
            case "ja-JP": return "こんにちは、何かお手伝いできますか？"
            case "ko-KR": return "안녕하세요, 무엇을 도와드릴까요?"
            case "es-ES": return "Hola, ¿en qué puedo ayudarte?"
            case "fr-FR": return "Bonjour, comment puis-je vous aider ?"
            case "de-DE": return "Hallo, wie kann ich Ihnen helfen?"
            default: return "你好，有什么可以帮你？"
            }
        case .enUS:
            return "Hello, how can I help you?"
        case .jaJP:
            return "こんにちは、何かお手伝いできますか？"
        case .koKR:
            return "안녕하세요, 무엇을 도와드릴까요?"
        case .esES:
            return "Hola, ¿en qué puedo ayudarte?"
        case .frFR:
            return "Bonjour, comment puis-je vous aider ?"
        case .deDE:
            return "Hallo, wie kann ich Ihnen helfen?"
        }
    }

    private static func systemPreferredBCP47() -> String {
        let raw = Locale.preferredLanguages.first ?? "zh-CN"
        let norm = raw.replacingOccurrences(of: "_", with: "-").lowercased()
        if norm.hasPrefix("zh-hant") || norm.hasPrefix("zh-tw") || norm.hasPrefix("zh-hk") || norm.hasPrefix("zh-mo") {
            return "zh-TW"
        }
        if norm.hasPrefix("zh") { return "zh-CN" }
        if norm.hasPrefix("ja") { return "ja-JP" }
        if norm.hasPrefix("ko") { return "ko-KR" }
        if norm.hasPrefix("es") { return "es-ES" }
        if norm.hasPrefix("fr") { return "fr-FR" }
        if norm.hasPrefix("de") { return "de-DE" }
        if norm.hasPrefix("en") { return "en-US" }
        return raw.replacingOccurrences(of: "_", with: "-")
    }
}

public struct LiveVoiceProfile: Identifiable, Codable, Equatable, Hashable, Sendable {
    public let id: UUID
    public var name: String
    public var protocolKind: LiveVoiceProtocol
    public var credentialSource: LiveVoiceCredentialSource
    public var endpointURL: String
    public var modelID: String
    public var voice: String
    public var language: LiveVoiceLanguage
    public var hasStoredAPIKey: Bool

    enum CodingKeys: String, CodingKey {
        case id, name, protocolKind, credentialSource, endpointURL, modelID, voice, language, hasStoredAPIKey
    }

    public init(
        id: UUID = UUID(),
        name: String,
        protocolKind: LiveVoiceProtocol,
        credentialSource: LiveVoiceCredentialSource,
        endpointURL: String,
        modelID: String,
        voice: String,
        language: LiveVoiceLanguage = .system,
        hasStoredAPIKey: Bool = false
    ) {
        self.id = id
        self.name = name
        self.protocolKind = protocolKind
        self.credentialSource = credentialSource
        self.endpointURL = endpointURL
        self.modelID = modelID
        self.voice = voice
        self.language = language
        self.hasStoredAPIKey = hasStoredAPIKey
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        protocolKind = try container.decode(LiveVoiceProtocol.self, forKey: .protocolKind)
        credentialSource = try container.decode(LiveVoiceCredentialSource.self, forKey: .credentialSource)
        endpointURL = try container.decode(String.self, forKey: .endpointURL)
        modelID = try container.decode(String.self, forKey: .modelID)
        voice = try container.decode(String.self, forKey: .voice)
        language = try container.decodeIfPresent(LiveVoiceLanguage.self, forKey: .language) ?? .system
        hasStoredAPIKey = try container.decodeIfPresent(Bool.self, forKey: .hasStoredAPIKey) ?? false
    }

    public static func newDraft(
        protocolKind: LiveVoiceProtocol = .geminiLive,
        existingProviderID: UUID? = nil
    ) -> LiveVoiceProfile {
        LiveVoiceProfile(
            id: UUID(),
            name: protocolKind.displayName,
            protocolKind: protocolKind,
            credentialSource: existingProviderID.map { .existingProvider($0) } ?? .customAPIKey,
            endpointURL: protocolKind.defaultBaseURL,
            modelID: protocolKind.defaultModelID,
            voice: protocolKind.defaultVoice,
            language: .system,
            hasStoredAPIKey: false
        )
    }
}

public enum LiveVoiceProfileError: LocalizedError, Equatable, Sendable {
    case nameRequired
    case modelRequired
    case endpointRequired
    case apiKeyRequired
    case providerNotFound
    case oauthProviderNotSupported

    public var errorDescription: String? {
        switch self {
        case .nameRequired:
            return String(localized: "Voice service name is required.")
        case .modelRequired:
            return String(localized: "Model ID is required.")
        case .endpointRequired:
            return String(localized: "Enter a valid endpoint URL (e.g. https://api.openai.com).")
        case .apiKeyRequired:
            return String(localized: "API key is required.")
        case .providerNotFound:
            return String(localized: "The referenced provider no longer exists.")
        case .oauthProviderNotSupported:
            return String(localized: "ChatGPT OAuth accounts do not support real-time voice WebSocket APIs. Choose an API-key provider or enter a Custom API Key.")
        }
    }
}
