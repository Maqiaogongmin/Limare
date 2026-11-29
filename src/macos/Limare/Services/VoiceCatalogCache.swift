import Foundation
import CryptoKit

@MainActor
final class VoiceCatalogCache {
    static let shared = VoiceCatalogCache()
    static let ttl: TimeInterval = 600 // 10 minutes; strictly in-memory, never persisted.

    struct CacheKey: Hashable {
        let resolvedBaseURL: String
        let authScheme: SpeechAuthScheme
        let keySHA256Prefix: String
        let headersFingerprint: String
        let specFingerprint: String
        let capability: String
        let scope: String
        let query: String

        init(
            resolvedBaseURL: String,
            authScheme: SpeechAuthScheme,
            apiKey: String?,
            commonHeaders: [String: String] = [:],
            spec: DeclarativeCatalogQuerySpec? = nil,
            capability: String,
            scope: String = "",
            query: String = ""
        ) {
            self.resolvedBaseURL = resolvedBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
            self.authScheme = authScheme
            self.keySHA256Prefix = VoiceCatalogCache.keyPrefix(apiKey: apiKey)
            self.headersFingerprint = VoiceCatalogCache.headersHash(
                commonHeaders: commonHeaders,
                extraHeaders: spec?.extraHeaders ?? [:]
            )
            self.specFingerprint = VoiceCatalogCache.specHash(spec)
            self.capability = capability
            self.scope = scope.trimmingCharacters(in: .whitespacesAndNewlines)
            self.query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    struct VoiceEntry {
        var items: [DiscoveredSpeechVoice]
        var nextCursor: String?
        var hasMore: Bool
        var fetchedAt: Date
    }

    struct ModelEntry {
        var items: [DiscoveredSpeechModel]
        var fetchedAt: Date
    }

    private var voiceEntries: [CacheKey: VoiceEntry] = [:]
    private var modelEntries: [CacheKey: ModelEntry] = [:]
    private let nowProvider: () -> Date

    init(nowProvider: @escaping () -> Date = { Date() }) {
        self.nowProvider = nowProvider
    }

    func voices(for key: CacheKey) -> VoiceEntry? {
        guard let entry = voiceEntries[key] else { return nil }
        guard nowProvider().timeIntervalSince(entry.fetchedAt) < Self.ttl else {
            voiceEntries.removeValue(forKey: key)
            return nil
        }
        return entry
    }

    func storeVoices(_ entry: VoiceEntry, for key: CacheKey) {
        voiceEntries[key] = entry
    }

    func models(for key: CacheKey) -> [DiscoveredSpeechModel]? {
        guard let entry = modelEntries[key] else { return nil }
        guard nowProvider().timeIntervalSince(entry.fetchedAt) < Self.ttl else {
            modelEntries.removeValue(forKey: key)
            return nil
        }
        return entry.items
    }

    func storeModels(_ items: [DiscoveredSpeechModel], for key: CacheKey) {
        modelEntries[key] = ModelEntry(items: items, fetchedAt: nowProvider())
    }

    func clearAll() {
        voiceEntries.removeAll()
        modelEntries.removeAll()
    }

    nonisolated static func keyPrefix(apiKey: String?) -> String {
        let trimmed = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !trimmed.isEmpty else { return "none" }
        let digest = SHA256.hash(data: Data(trimmed.utf8))
        return digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    nonisolated static func headersHash(
        commonHeaders: [String: String],
        extraHeaders: [String: String]
    ) -> String {
        let merged = DeclarativeSpeechHTTPClient.mergedHeaders(commonHeaders, extraHeaders)
        guard !merged.isEmpty else { return "none" }
        let serialized = merged.keys.sorted().map { "\($0)=\(merged[$0] ?? "")" }.joined(separator: "\n")
        let digest = SHA256.hash(data: Data(serialized.utf8))
        return digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    nonisolated static func specHash(_ spec: DeclarativeCatalogQuerySpec?) -> String {
        guard let spec else { return "none" }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(spec) else {
            return "\(spec.method.rawValue)|\(spec.pathTemplate)"
        }
        let digest = SHA256.hash(data: data)
        return digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }
}
