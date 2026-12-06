import Foundation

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
        let effectiveCode = resolvedBCP47Code ?? Self.zhCN.rawValue
        switch effectiveCode {
        case Self.zhTW.rawValue: return "你好，有什麼可以幫你？"
        case Self.enUS.rawValue: return "Hello, how can I help you?"
        case Self.jaJP.rawValue: return "こんにちは、何かお手伝いできますか？"
        case Self.koKR.rawValue: return "안녕하세요, 무엇을 도와드릴까요?"
        case Self.esES.rawValue: return "Hola, ¿en qué puedo ayudarte?"
        case Self.frFR.rawValue: return "Bonjour, comment puis-je vous aider ?"
        case Self.deDE.rawValue: return "Hallo, wie kann ich Ihnen helfen?"
        default: return "你好，有什么可以帮你？"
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
