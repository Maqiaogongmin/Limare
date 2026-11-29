import Foundation

public struct PresetCatalogSuggestions: Codable, Equatable, Hashable, Sendable {
    public var liveModels: [String]
    public var liveVoices: [SpeechVoiceOption]
    public var asrModels: [String]
    public var ttsModels: [String]
    public var ttsVoices: [SpeechVoiceOption]

    enum CodingKeys: String, CodingKey {
        case liveModels = "live_models"
        case liveVoices = "live_voices"
        case asrModels = "asr_models"
        case ttsModels = "tts_models"
        case ttsVoices = "tts_voices"
    }

    public init(
        liveModels: [String] = [],
        liveVoices: [SpeechVoiceOption] = [],
        asrModels: [String] = [],
        ttsModels: [String] = [],
        ttsVoices: [SpeechVoiceOption] = []
    ) {
        self.liveModels = liveModels
        self.liveVoices = liveVoices
        self.asrModels = asrModels
        self.ttsModels = ttsModels
        self.ttsVoices = ttsVoices
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        liveModels = try c.decodeIfPresent([String].self, forKey: .liveModels) ?? []
        liveVoices = try c.decodeIfPresent([SpeechVoiceOption].self, forKey: .liveVoices) ?? []
        asrModels = try c.decodeIfPresent([String].self, forKey: .asrModels) ?? []
        ttsModels = try c.decodeIfPresent([String].self, forKey: .ttsModels) ?? []
        ttsVoices = try c.decodeIfPresent([SpeechVoiceOption].self, forKey: .ttsVoices) ?? []
    }
}

public struct SpeechCatalogSuggestionsFile: Codable, Equatable, Sendable {
    public var schemaVersion: Int
    public var suggestions: [String: PresetCatalogSuggestions]

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case suggestions
    }

    public init(schemaVersion: Int = 1, suggestions: [String: PresetCatalogSuggestions] = [:]) {
        self.schemaVersion = schemaVersion
        self.suggestions = suggestions
    }
}

/// Strictly pure-display suggestions updater using ETag (If-None-Match), 48h TTL, 512 KB cap, and local Bundle fallback.
/// Never carries routing endpoints, auth schemes, headers, or request templates.
public final class SpeechCatalogSuggestionsUpdater: @unchecked Sendable {
    public static let defaultRemoteURL = URL(
        string: "https://raw.githubusercontent.com/Maqiaogongmin/Limare/HEAD/src/macos/Limare/Resources/speech-catalog-suggestions.json"
    )!
    public static let cacheTTL: TimeInterval = 48 * 3600
    public static let requestTimeout: TimeInterval = 15
    public static let maxPayloadBytes: Int = 512 * 1024

    public enum RefreshOutcome: Equatable, Sendable {
        case skippedCooldown
        case notModified
        case updated
        case fallbackOnFailure
    }

    private struct CacheMeta: Codable {
        var etag: String?
        var lastCheckedAt: Date
    }

    private let remoteURL: URL
    private let session: URLSession
    private let fileManager: FileManager
    private let cacheFileURL: URL
    private let metaFileURL: URL
    private let nowProvider: @Sendable () -> Date
    private let lock = NSLock()
    private var memoryCache: [String: PresetCatalogSuggestions]?

    public static let shared = SpeechCatalogSuggestionsUpdater()

    public init(
        remoteURL: URL = SpeechCatalogSuggestionsUpdater.defaultRemoteURL,
        session: URLSession = .shared,
        storageRootURL: URL? = nil,
        fileManager: FileManager = .default,
        nowProvider: @escaping @Sendable () -> Date = { Date() }
    ) {
        let root = storageRootURL
            ?? LimareStorage.applicationSupport
                .appendingPathComponent(LimareStorage.bundleIdentifier, isDirectory: true)
        try? fileManager.createDirectory(
            at: root,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        self.remoteURL = remoteURL
        self.session = session
        self.fileManager = fileManager
        self.cacheFileURL = root.appendingPathComponent("speech-catalog-suggestions-cache.json")
        self.metaFileURL = root.appendingPathComponent("speech-catalog-suggestions-meta.json")
        self.nowProvider = nowProvider
    }

    /// Loads validated pure-display suggestions from in-memory cache (zero disk I/O after first load),
    /// preferring valid cached JSON and always falling back to bundled JSON.
    public func currentSuggestions(explicitBundleURL: URL? = nil) -> [String: PresetCatalogSuggestions] {
        if let explicitBundleURL,
           let parsed = Self.decodeValidatedCatalog(from: explicitBundleURL) {
            return parsed.suggestions
        }
        if let cached = lock.withLock({ memoryCache }) {
            return cached
        }
        let resolved = readCachedCatalog()?.suggestions ?? Self.loadBundledCatalog()?.suggestions ?? [:]
        lock.withLock {
            if memoryCache == nil {
                memoryCache = resolved
            }
        }
        return resolved
    }

    @discardableResult
    public func refreshIfNeeded(force: Bool = false) async -> RefreshOutcome {
        guard DeclarativeSpeechHTTPClient.isSafeAudioURL(remoteURL) else {
            return .fallbackOnFailure
        }

        let now = nowProvider()
        let existingMeta = readMeta()
        if !force, let meta = existingMeta,
           now.timeIntervalSince(meta.lastCheckedAt) < Self.cacheTTL,
           readCachedCatalog() != nil {
            return .skippedCooldown
        }

        var request = URLRequest(url: remoteURL)
        request.httpMethod = "GET"
        request.timeoutInterval = Self.requestTimeout
        request.setValue(LimareUserAgent.default, forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let etag = existingMeta?.etag, !etag.isEmpty, readCachedCatalog() != nil {
            request.setValue(etag, forHTTPHeaderField: "If-None-Match")
        }

        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                return .fallbackOnFailure
            }
            if http.statusCode == 304 {
                writeMeta(CacheMeta(etag: existingMeta?.etag, lastCheckedAt: now))
                return .notModified
            }
            guard (200...299).contains(http.statusCode) else {
                return .fallbackOnFailure
            }
            guard !data.isEmpty, data.count <= Self.maxPayloadBytes else {
                return .fallbackOnFailure
            }
            guard let decoded = Self.decodeValidatedCatalog(from: data) else {
                return .fallbackOnFailure
            }

            try writeCacheData(data, parsedSuggestions: decoded.suggestions)
            let newETag = http.value(forHTTPHeaderField: "ETag") ?? existingMeta?.etag
            writeMeta(CacheMeta(etag: newETag, lastCheckedAt: now))
            return .updated
        } catch {
            return .fallbackOnFailure
        }
    }

    // MARK: - Validation & Storage

    public static func decodeValidatedCatalog(from data: Data) -> SpeechCatalogSuggestionsFile? {
        guard !data.isEmpty, data.count <= maxPayloadBytes else { return nil }
        guard let decoded = try? JSONDecoder().decode(SpeechCatalogSuggestionsFile.self, from: data),
              decoded.schemaVersion == 1,
              !decoded.suggestions.isEmpty else {
            return nil
        }
        return decoded
    }

    private static func decodeValidatedCatalog(from url: URL) -> SpeechCatalogSuggestionsFile? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return decodeValidatedCatalog(from: data)
    }

    public static func loadBundledCatalog() -> SpeechCatalogSuggestionsFile? {
        if let bundled = Bundle.main.url(forResource: "speech-catalog-suggestions", withExtension: "json"),
           let parsed = decodeValidatedCatalog(from: bundled) {
            return parsed
        }
        let candidates = [
            "src/macos/Limare/Resources/speech-catalog-suggestions.json",
            "../src/macos/Limare/Resources/speech-catalog-suggestions.json",
            "../../src/macos/Limare/Resources/speech-catalog-suggestions.json",
            "Resources/speech-catalog-suggestions.json",
        ]
        for path in candidates {
            if let parsed = decodeValidatedCatalog(from: URL(fileURLWithPath: path)) {
                return parsed
            }
        }
        return nil
    }

    private func readCachedCatalog() -> SpeechCatalogSuggestionsFile? {
        lock.withLock {
            guard let data = try? Data(contentsOf: cacheFileURL) else { return nil }
            return Self.decodeValidatedCatalog(from: data)
        }
    }

    private func writeCacheData(_ data: Data, parsedSuggestions: [String: PresetCatalogSuggestions]) throws {
        try lock.withLock {
            try data.write(to: cacheFileURL, options: [.atomic])
            try? fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: cacheFileURL.path)
            memoryCache = parsedSuggestions
        }
    }

    private func readMeta() -> CacheMeta? {
        lock.withLock {
            guard let data = try? Data(contentsOf: metaFileURL) else { return nil }
            return try? JSONDecoder().decode(CacheMeta.self, from: data)
        }
    }

    private func writeMeta(_ meta: CacheMeta) {
        lock.withLock {
            guard let data = try? JSONEncoder().encode(meta) else { return }
            try? data.write(to: metaFileURL, options: [.atomic])
            try? fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: metaFileURL.path)
        }
    }
}
