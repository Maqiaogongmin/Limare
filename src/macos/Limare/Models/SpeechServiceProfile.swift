import Foundation
import CryptoKit

// MARK: - Language Format

public enum SpeechLanguageFormat: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case iso639_1 = "iso639_1"
    case bcp47 = "bcp47"
}

// MARK: - Auth Scheme ("type"-tagged Codable)

public enum SpeechAuthScheme: Equatable, Hashable, Sendable {
    case bearer
    case token
    case header(name: String)
    case none

    public var ownedHeaderName: String? {
        switch self {
        case .bearer, .token:
            return "Authorization"
        case .header(let name):
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        case .none:
            return nil
        }
    }
}

extension SpeechAuthScheme: Codable {
    private enum CodingKeys: String, CodingKey {
        case type, name
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let type = try c.decode(String.self, forKey: .type)
        switch type {
        case "bearer":
            self = .bearer
        case "token":
            self = .token
        case "header":
            let name = try c.decode(String.self, forKey: .name)
            self = .header(name: name)
        case "none":
            self = .none
        default:
            throw DecodingError.dataCorruptedError(
                forKey: .type,
                in: c,
                debugDescription: "Unknown SpeechAuthScheme type '\(type)'"
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .bearer:
            try c.encode("bearer", forKey: .type)
        case .token:
            try c.encode("token", forKey: .type)
        case .header(let name):
            try c.encode("header", forKey: .type)
            try c.encode(name, forKey: .name)
        case .none:
            try c.encode("none", forKey: .type)
        }
    }
}

// MARK: - Credential Source ("type"-tagged Codable)

public enum SpeechCredentialSource: Equatable, Hashable, Sendable {
    case existingProvider(UUID)
    case customAPIKey
    case none

    public var isCustomAPIKey: Bool {
        if case .customAPIKey = self { return true }
        return false
    }

    public var existingProviderID: UUID? {
        if case .existingProvider(let id) = self { return id }
        return nil
    }
}

extension SpeechCredentialSource: Codable {
    private enum CodingKeys: String, CodingKey {
        case type
        case providerID = "provider_id"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let type = try c.decode(String.self, forKey: .type)
        switch type {
        case "existing_provider":
            let pid = try c.decode(UUID.self, forKey: .providerID)
            self = .existingProvider(pid)
        case "custom_api_key":
            self = .customAPIKey
        case "none":
            self = .none
        default:
            throw DecodingError.dataCorruptedError(
                forKey: .type,
                in: c,
                debugDescription: "Unknown SpeechCredentialSource type '\(type)'"
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .existingProvider(let pid):
            try c.encode("existing_provider", forKey: .type)
            try c.encode(pid, forKey: .providerID)
        case .customAPIKey:
            try c.encode("custom_api_key", forKey: .type)
        case .none:
            try c.encode("none", forKey: .type)
        }
    }
}

// MARK: - ASR Request & Response Formats ("type"-tagged Codable)

public enum DeclarativeASRRequestFormat: Equatable, Hashable, Sendable {
    case multipartFormData(
        fileField: String,
        audioContentType: String,
        filename: String,
        modelField: String?,
        languageField: String?,
        languageFormat: SpeechLanguageFormat?,
        extraFields: [String: String]
    )
    case rawBinaryAudio(contentType: String)
    case jsonTemplate(bodyTemplate: String)
}

extension DeclarativeASRRequestFormat: Codable {
    private enum CodingKeys: String, CodingKey {
        case type
        case fileField = "file_field"
        case audioContentType = "audio_content_type"
        case filename
        case modelField = "model_field"
        case languageField = "language_field"
        case languageFormat = "language_format"
        case extraFields = "extra_fields"
        case contentType = "content_type"
        case bodyTemplate = "body_template"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let type = try c.decode(String.self, forKey: .type)
        switch type {
        case "multipart_form_data":
            let fileField = try c.decode(String.self, forKey: .fileField)
            let audioContentType = try c.decodeIfPresent(String.self, forKey: .audioContentType) ?? "audio/wav"
            let filename = try c.decodeIfPresent(String.self, forKey: .filename) ?? "voice.wav"
            let modelField = try c.decodeIfPresent(String.self, forKey: .modelField)
            let languageField = try c.decodeIfPresent(String.self, forKey: .languageField)
            let languageFormat = try c.decodeIfPresent(SpeechLanguageFormat.self, forKey: .languageFormat)
            let extraFields = try c.decodeIfPresent([String: String].self, forKey: .extraFields) ?? [:]
            self = .multipartFormData(
                fileField: fileField,
                audioContentType: audioContentType,
                filename: filename,
                modelField: modelField,
                languageField: languageField,
                languageFormat: languageFormat,
                extraFields: extraFields
            )
        case "raw_binary_audio":
            let contentType = try c.decodeIfPresent(String.self, forKey: .contentType) ?? "audio/wav"
            self = .rawBinaryAudio(contentType: contentType)
        case "json_template":
            let template = try c.decode(String.self, forKey: .bodyTemplate)
            self = .jsonTemplate(bodyTemplate: template)
        default:
            throw DecodingError.dataCorruptedError(
                forKey: .type,
                in: c,
                debugDescription: "Unknown DeclarativeASRRequestFormat type '\(type)'"
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .multipartFormData(
            let fileField,
            let audioContentType,
            let filename,
            let modelField,
            let languageField,
            let languageFormat,
            let extraFields
        ):
            try c.encode("multipart_form_data", forKey: .type)
            try c.encode(fileField, forKey: .fileField)
            try c.encode(audioContentType, forKey: .audioContentType)
            try c.encode(filename, forKey: .filename)
            try c.encodeIfPresent(modelField, forKey: .modelField)
            try c.encodeIfPresent(languageField, forKey: .languageField)
            try c.encodeIfPresent(languageFormat, forKey: .languageFormat)
            try c.encode(extraFields, forKey: .extraFields)
        case .rawBinaryAudio(let contentType):
            try c.encode("raw_binary_audio", forKey: .type)
            try c.encode(contentType, forKey: .contentType)
        case .jsonTemplate(let bodyTemplate):
            try c.encode("json_template", forKey: .type)
            try c.encode(bodyTemplate, forKey: .bodyTemplate)
        }
    }
}

public enum DeclarativeASRResponseFormat: Equatable, Hashable, Sendable {
    case jsonPath(String)
    case plainText
}

extension DeclarativeASRResponseFormat: Codable {
    private enum CodingKeys: String, CodingKey {
        case type, path
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let type = try c.decode(String.self, forKey: .type)
        switch type {
        case "json_path":
            let path = try c.decode(String.self, forKey: .path)
            self = .jsonPath(path)
        case "plain_text":
            self = .plainText
        default:
            throw DecodingError.dataCorruptedError(
                forKey: .type,
                in: c,
                debugDescription: "Unknown DeclarativeASRResponseFormat type '\(type)'"
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .jsonPath(let path):
            try c.encode("json_path", forKey: .type)
            try c.encode(path, forKey: .path)
        case .plainText:
            try c.encode("plain_text", forKey: .type)
        }
    }
}

// MARK: - TTS Request & Response Formats ("type"-tagged Codable)

public enum DeclarativeTTSRequestFormat: Equatable, Hashable, Sendable {
    case jsonTemplate(bodyTemplate: String)
}

extension DeclarativeTTSRequestFormat: Codable {
    private enum CodingKeys: String, CodingKey {
        case type
        case bodyTemplate = "body_template"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let type = try c.decode(String.self, forKey: .type)
        switch type {
        case "json_template":
            let template = try c.decode(String.self, forKey: .bodyTemplate)
            self = .jsonTemplate(bodyTemplate: template)
        default:
            throw DecodingError.dataCorruptedError(
                forKey: .type,
                in: c,
                debugDescription: "Unknown DeclarativeTTSRequestFormat type '\(type)'"
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .jsonTemplate(let bodyTemplate):
            try c.encode("json_template", forKey: .type)
            try c.encode(bodyTemplate, forKey: .bodyTemplate)
        }
    }
}

public enum DeclarativeTTSResponseFormat: Equatable, Hashable, Sendable {
    case rawAudioBytes(pcmSampleRate: Int?)
    case jsonBase64Audio(path: String, pcmSampleRate: Int?)
    case jsonHex(path: String, pcmSampleRate: Int?)
    case ndjsonBase64(path: String, pcmSampleRate: Int?)
    case jsonAudioURL(path: String, requiresAuth: Bool)
}

extension DeclarativeTTSResponseFormat: Codable {
    private enum CodingKeys: String, CodingKey {
        case type
        case pcmSampleRate = "pcm_sample_rate"
        case path
        case requiresAuth = "requires_auth"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let type = try c.decode(String.self, forKey: .type)
        switch type {
        case "raw_audio_bytes":
            let rate = try c.decodeIfPresent(Int.self, forKey: .pcmSampleRate)
            self = .rawAudioBytes(pcmSampleRate: rate)
        case "json_base64_audio":
            let path = try c.decode(String.self, forKey: .path)
            let rate = try c.decodeIfPresent(Int.self, forKey: .pcmSampleRate)
            self = .jsonBase64Audio(path: path, pcmSampleRate: rate)
        case "json_hex":
            let path = try c.decode(String.self, forKey: .path)
            let rate = try c.decodeIfPresent(Int.self, forKey: .pcmSampleRate)
            self = .jsonHex(path: path, pcmSampleRate: rate)
        case "ndjson_base64":
            let path = try c.decode(String.self, forKey: .path)
            let rate = try c.decodeIfPresent(Int.self, forKey: .pcmSampleRate)
            self = .ndjsonBase64(path: path, pcmSampleRate: rate)
        case "json_audio_url":
            let path = try c.decode(String.self, forKey: .path)
            let requiresAuth = try c.decodeIfPresent(Bool.self, forKey: .requiresAuth) ?? false
            self = .jsonAudioURL(path: path, requiresAuth: requiresAuth)
        default:
            throw DecodingError.dataCorruptedError(
                forKey: .type,
                in: c,
                debugDescription: "Unknown DeclarativeTTSResponseFormat type '\(type)'"
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .rawAudioBytes(let pcmSampleRate):
            try c.encode("raw_audio_bytes", forKey: .type)
            try c.encodeIfPresent(pcmSampleRate, forKey: .pcmSampleRate)
        case .jsonBase64Audio(let path, let pcmSampleRate):
            try c.encode("json_base64_audio", forKey: .type)
            try c.encode(path, forKey: .path)
            try c.encodeIfPresent(pcmSampleRate, forKey: .pcmSampleRate)
        case .jsonHex(let path, let pcmSampleRate):
            try c.encode("json_hex", forKey: .type)
            try c.encode(path, forKey: .path)
            try c.encodeIfPresent(pcmSampleRate, forKey: .pcmSampleRate)
        case .ndjsonBase64(let path, let pcmSampleRate):
            try c.encode("ndjson_base64", forKey: .type)
            try c.encode(path, forKey: .path)
            try c.encodeIfPresent(pcmSampleRate, forKey: .pcmSampleRate)
        case .jsonAudioURL(let path, let requiresAuth):
            try c.encode("json_audio_url", forKey: .type)
            try c.encode(path, forKey: .path)
            try c.encode(requiresAuth, forKey: .requiresAuth)
        }
    }
}

// MARK: - Catalog Query, Error Check & Capability Specs

public enum DeclarativeHTTPMethod: String, Codable, Equatable, Hashable, Sendable {
    case get = "GET"
    case post = "POST"
}

public enum DeclarativeCatalogPagination: Equatable, Hashable, Sendable {
    case pageNumber
    case cursor(nextPath: String)
}

extension DeclarativeCatalogPagination: Codable {
    private enum CodingKeys: String, CodingKey {
        case type
        case nextPath = "next_path"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let type = try c.decode(String.self, forKey: .type)
        switch type {
        case "page_number":
            self = .pageNumber
        case "cursor":
            let nextPath = try c.decode(String.self, forKey: .nextPath)
            self = .cursor(nextPath: nextPath)
        default:
            throw DecodingError.dataCorruptedError(
                forKey: .type,
                in: c,
                debugDescription: "Unknown DeclarativeCatalogPagination type '\(type)'"
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .pageNumber:
            try c.encode("page_number", forKey: .type)
        case .cursor(let nextPath):
            try c.encode("cursor", forKey: .type)
            try c.encode(nextPath, forKey: .nextPath)
        }
    }
}

public struct DeclarativeCatalogFilter: Codable, Equatable, Hashable, Sendable {
    public var field: String
    public var equals: String?
    public var contains: String?
    public var regex: String?

    public init(
        field: String,
        equals: String? = nil,
        contains: String? = nil,
        regex: String? = nil
    ) {
        self.field = field
        self.equals = equals
        self.contains = contains
        self.regex = regex
    }
}

public struct DeclarativeCatalogScope: Codable, Equatable, Hashable, Sendable, Identifiable {
    public var id: String
    public var label: String

    public init(id: String, label: String) {
        self.id = id
        self.label = label
    }
}

public struct DeclarativeCatalogQuerySpec: Codable, Equatable, Hashable, Sendable {
    public var method: DeclarativeHTTPMethod
    public var pathTemplate: String
    public var bodyTemplate: String?
    public var extraHeaders: [String: String]
    public var itemsPaths: [String]
    public var idField: String
    public var idStripPrefix: String?
    public var nameField: String
    public var categoryField: String?
    public var languagesField: String?
    public var descriptionField: String?
    public var previewURLField: String?
    public var previewRequiresAuth: Bool
    public var filter: DeclarativeCatalogFilter?
    public var pagination: DeclarativeCatalogPagination?
    public var scopes: [DeclarativeCatalogScope]

    enum CodingKeys: String, CodingKey {
        case method
        case pathTemplate = "path_template"
        case bodyTemplate = "body_template"
        case extraHeaders = "extra_headers"
        case itemsPath = "items_path"
        case itemsPaths = "items_paths"
        case idField = "id_field"
        case idStripPrefix = "id_strip_prefix"
        case nameField = "name_field"
        case categoryField = "category_field"
        case languagesField = "languages_field"
        case descriptionField = "description_field"
        case previewURLField = "preview_url_field"
        case previewRequiresAuth = "preview_requires_auth"
        case filter
        case pagination
        case scopes
    }

    public init(
        method: DeclarativeHTTPMethod = .get,
        pathTemplate: String,
        bodyTemplate: String? = nil,
        extraHeaders: [String: String] = [:],
        itemsPaths: [String] = [],
        idField: String = "id",
        idStripPrefix: String? = nil,
        nameField: String = "name",
        categoryField: String? = nil,
        languagesField: String? = nil,
        descriptionField: String? = nil,
        previewURLField: String? = nil,
        previewRequiresAuth: Bool = false,
        filter: DeclarativeCatalogFilter? = nil,
        pagination: DeclarativeCatalogPagination? = nil,
        scopes: [DeclarativeCatalogScope] = []
    ) {
        self.method = method
        self.pathTemplate = pathTemplate
        self.bodyTemplate = bodyTemplate
        self.extraHeaders = extraHeaders
        self.itemsPaths = itemsPaths
        self.idField = idField
        self.idStripPrefix = idStripPrefix
        self.nameField = nameField
        self.categoryField = categoryField
        self.languagesField = languagesField
        self.descriptionField = descriptionField
        self.previewURLField = previewURLField
        self.previewRequiresAuth = previewRequiresAuth
        self.filter = filter
        self.pagination = pagination
        self.scopes = scopes
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        method = try c.decodeIfPresent(DeclarativeHTTPMethod.self, forKey: .method) ?? .get
        pathTemplate = try c.decode(String.self, forKey: .pathTemplate)
        bodyTemplate = try c.decodeIfPresent(String.self, forKey: .bodyTemplate)
        extraHeaders = try c.decodeIfPresent([String: String].self, forKey: .extraHeaders) ?? [:]
        if let decodedPaths = try c.decodeIfPresent([String].self, forKey: .itemsPaths) {
            itemsPaths = decodedPaths
        } else if let legacyPath = try c.decodeIfPresent(String.self, forKey: .itemsPath) {
            let trimmed = legacyPath.trimmingCharacters(in: .whitespacesAndNewlines)
            itemsPaths = trimmed.isEmpty ? [] : [trimmed]
        } else {
            itemsPaths = []
        }
        idField = try c.decodeIfPresent(String.self, forKey: .idField) ?? "id"
        idStripPrefix = try c.decodeIfPresent(String.self, forKey: .idStripPrefix)
        nameField = try c.decodeIfPresent(String.self, forKey: .nameField) ?? "name"
        categoryField = try c.decodeIfPresent(String.self, forKey: .categoryField)
        languagesField = try c.decodeIfPresent(String.self, forKey: .languagesField)
        descriptionField = try c.decodeIfPresent(String.self, forKey: .descriptionField)
        previewURLField = try c.decodeIfPresent(String.self, forKey: .previewURLField)
        previewRequiresAuth = try c.decodeIfPresent(Bool.self, forKey: .previewRequiresAuth) ?? false
        filter = try c.decodeIfPresent(DeclarativeCatalogFilter.self, forKey: .filter)
        pagination = try c.decodeIfPresent(DeclarativeCatalogPagination.self, forKey: .pagination)
        scopes = try c.decodeIfPresent([DeclarativeCatalogScope].self, forKey: .scopes) ?? []
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(method, forKey: .method)
        try c.encode(pathTemplate, forKey: .pathTemplate)
        try c.encodeIfPresent(bodyTemplate, forKey: .bodyTemplate)
        if !extraHeaders.isEmpty {
            try c.encode(extraHeaders, forKey: .extraHeaders)
        }
        try c.encode(itemsPaths, forKey: .itemsPaths)
        try c.encode(idField, forKey: .idField)
        try c.encodeIfPresent(idStripPrefix, forKey: .idStripPrefix)
        try c.encode(nameField, forKey: .nameField)
        try c.encodeIfPresent(categoryField, forKey: .categoryField)
        try c.encodeIfPresent(languagesField, forKey: .languagesField)
        try c.encodeIfPresent(descriptionField, forKey: .descriptionField)
        try c.encodeIfPresent(previewURLField, forKey: .previewURLField)
        if previewRequiresAuth {
            try c.encode(previewRequiresAuth, forKey: .previewRequiresAuth)
        }
        try c.encodeIfPresent(filter, forKey: .filter)
        try c.encodeIfPresent(pagination, forKey: .pagination)
        if !scopes.isEmpty {
            try c.encode(scopes, forKey: .scopes)
        }
    }

    /// Backfills missing optional discovery fields from `preset` when targeting the same endpoint.
    public func backfillingMissingFields(from preset: DeclarativeCatalogQuerySpec) -> DeclarativeCatalogQuerySpec {
        guard method == preset.method,
              pathTemplate == preset.pathTemplate else {
            return self
        }
        var merged = self
        if merged.bodyTemplate == nil {
            merged.bodyTemplate = preset.bodyTemplate
        }
        if merged.idStripPrefix == nil {
            merged.idStripPrefix = preset.idStripPrefix
        }
        if merged.categoryField == nil {
            merged.categoryField = preset.categoryField
        }
        if merged.languagesField == nil {
            merged.languagesField = preset.languagesField
        }
        if merged.descriptionField == nil {
            merged.descriptionField = preset.descriptionField
        }
        if merged.previewURLField == nil, let presetPreview = preset.previewURLField {
            merged.previewURLField = presetPreview
            merged.previewRequiresAuth = preset.previewRequiresAuth
        }
        if merged.filter == nil {
            merged.filter = preset.filter
        }
        if merged.pagination == nil {
            merged.pagination = preset.pagination
        }
        if merged.scopes.isEmpty && !preset.scopes.isEmpty {
            merged.scopes = preset.scopes
        }
        if merged.extraHeaders.isEmpty && !preset.extraHeaders.isEmpty {
            merged.extraHeaders = preset.extraHeaders
        }
        return merged
    }
}

public struct DeclarativeJSONErrorCheck: Codable, Equatable, Hashable, Sendable {
    public var codePath: String
    public var successValues: [String]
    public var messagePath: String?
    public var requirePresent: Bool

    enum CodingKeys: String, CodingKey {
        case codePath = "code_path"
        case successValues = "success_values"
        case messagePath = "message_path"
        case requirePresent = "require_present"
    }

    public init(
        codePath: String,
        successValues: [String],
        messagePath: String? = nil,
        requirePresent: Bool = false
    ) {
        self.codePath = codePath
        self.successValues = successValues
        self.messagePath = messagePath
        self.requirePresent = requirePresent
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        codePath = try c.decode(String.self, forKey: .codePath)
        successValues = try c.decodeIfPresent([String].self, forKey: .successValues) ?? []
        messagePath = try c.decodeIfPresent(String.self, forKey: .messagePath)
        requirePresent = try c.decodeIfPresent(Bool.self, forKey: .requirePresent) ?? false
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(codePath, forKey: .codePath)
        try c.encode(successValues, forKey: .successValues)
        try c.encodeIfPresent(messagePath, forKey: .messagePath)
        if requirePresent {
            try c.encode(requirePresent, forKey: .requirePresent)
        }
    }
}

// MARK: - In-Memory Discovery DTOs (Never Persisted)

public struct DiscoveredSpeechModel: Identifiable, Equatable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let description: String?
    public let languages: [String]

    public init(id: String, name: String, description: String? = nil, languages: [String] = []) {
        self.id = id
        self.name = name
        self.description = description
        self.languages = languages
    }
}

public struct DiscoveredSpeechVoice: Identifiable, Equatable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let category: String?
    public let languages: [String]
    public let description: String?
    public let previewURL: String?
    public let previewRequiresAuth: Bool

    public init(
        id: String,
        name: String,
        category: String? = nil,
        languages: [String] = [],
        description: String? = nil,
        previewURL: String? = nil,
        previewRequiresAuth: Bool = false
    ) {
        self.id = id
        self.name = name
        self.category = category
        self.languages = languages
        self.description = description
        self.previewURL = previewURL
        self.previewRequiresAuth = previewRequiresAuth
    }
}

public struct CatalogQueryPage<Item: Equatable & Hashable & Sendable>: Equatable, Hashable, Sendable {
    public let items: [Item]
    public let nextCursor: String?
    public let hasMore: Bool

    public init(items: [Item], nextCursor: String? = nil, hasMore: Bool = false) {
        self.items = items
        self.nextCursor = nextCursor
        self.hasMore = hasMore
    }
}

public struct SpeechVoiceOption: Identifiable, Codable, Equatable, Hashable, Sendable {
    public let id: String
    public let label: String

    public init(id: String, label: String) {
        self.id = id
        self.label = label
    }
}

public struct DeclarativeLiveSpec: Codable, Equatable, Hashable, Sendable {
    public var protocolKind: LiveVoiceProtocol
    public var baseURLOverride: String?
    public var defaultModel: String
    public var suggestedModels: [String]
    public var defaultVoice: String
    public var suggestedVoices: [SpeechVoiceOption]
    public var modelList: DeclarativeCatalogQuerySpec?
    public var voiceList: DeclarativeCatalogQuerySpec?
    public var catalogURL: String?

    enum CodingKeys: String, CodingKey {
        case protocolKind = "protocol_kind"
        case baseURLOverride = "base_url_override"
        case defaultModel = "default_model"
        case suggestedModels = "suggested_models"
        case defaultVoice = "default_voice"
        case suggestedVoices = "suggested_voices"
        case modelList = "model_list"
        case voiceList = "voice_list"
        case catalogURL = "catalog_url"
    }

    public init(
        protocolKind: LiveVoiceProtocol,
        baseURLOverride: String? = nil,
        defaultModel: String = "",
        suggestedModels: [String] = [],
        defaultVoice: String = "",
        suggestedVoices: [SpeechVoiceOption] = [],
        modelList: DeclarativeCatalogQuerySpec? = nil,
        voiceList: DeclarativeCatalogQuerySpec? = nil,
        catalogURL: String? = nil
    ) {
        self.protocolKind = protocolKind
        self.baseURLOverride = baseURLOverride
        self.defaultModel = defaultModel
        self.suggestedModels = suggestedModels
        self.defaultVoice = defaultVoice
        self.suggestedVoices = suggestedVoices
        self.modelList = modelList
        self.voiceList = voiceList
        self.catalogURL = catalogURL
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        protocolKind = try c.decode(LiveVoiceProtocol.self, forKey: .protocolKind)
        baseURLOverride = try c.decodeIfPresent(String.self, forKey: .baseURLOverride)
        defaultModel = try c.decodeIfPresent(String.self, forKey: .defaultModel) ?? ""
        suggestedModels = try c.decodeIfPresent([String].self, forKey: .suggestedModels) ?? []
        defaultVoice = try c.decodeIfPresent(String.self, forKey: .defaultVoice) ?? ""
        suggestedVoices = try c.decodeIfPresent([SpeechVoiceOption].self, forKey: .suggestedVoices) ?? []
        modelList = try c.decodeIfPresent(DeclarativeCatalogQuerySpec.self, forKey: .modelList)
        voiceList = try c.decodeIfPresent(DeclarativeCatalogQuerySpec.self, forKey: .voiceList)
        catalogURL = try c.decodeIfPresent(String.self, forKey: .catalogURL)
    }
}

public struct DeclarativeASRSpec: Codable, Equatable, Hashable, Sendable {
    public var baseURLOverride: String?
    public var pathTemplate: String
    public var extraHeaders: [String: String]
    public var requestFormat: DeclarativeASRRequestFormat
    public var responseFormat: DeclarativeASRResponseFormat
    public var errorCheck: DeclarativeJSONErrorCheck?
    public var defaultModel: String
    public var suggestedModels: [String]
    public var modelList: DeclarativeCatalogQuerySpec?

    enum CodingKeys: String, CodingKey {
        case baseURLOverride = "base_url_override"
        case pathTemplate = "path_template"
        case extraHeaders = "extra_headers"
        case requestFormat = "request_format"
        case responseFormat = "response_format"
        case errorCheck = "error_check"
        case defaultModel = "default_model"
        case suggestedModels = "suggested_models"
        case modelList = "model_list"
    }

    public init(
        baseURLOverride: String? = nil,
        pathTemplate: String,
        extraHeaders: [String: String] = [:],
        requestFormat: DeclarativeASRRequestFormat,
        responseFormat: DeclarativeASRResponseFormat,
        errorCheck: DeclarativeJSONErrorCheck? = nil,
        defaultModel: String = "",
        suggestedModels: [String] = [],
        modelList: DeclarativeCatalogQuerySpec? = nil
    ) {
        self.baseURLOverride = baseURLOverride
        self.pathTemplate = pathTemplate
        self.extraHeaders = extraHeaders
        self.requestFormat = requestFormat
        self.responseFormat = responseFormat
        self.errorCheck = errorCheck
        self.defaultModel = defaultModel
        self.suggestedModels = suggestedModels
        self.modelList = modelList
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        baseURLOverride = try c.decodeIfPresent(String.self, forKey: .baseURLOverride)
        pathTemplate = try c.decode(String.self, forKey: .pathTemplate)
        extraHeaders = try c.decodeIfPresent([String: String].self, forKey: .extraHeaders) ?? [:]
        requestFormat = try c.decode(DeclarativeASRRequestFormat.self, forKey: .requestFormat)
        responseFormat = try c.decode(DeclarativeASRResponseFormat.self, forKey: .responseFormat)
        errorCheck = try c.decodeIfPresent(DeclarativeJSONErrorCheck.self, forKey: .errorCheck)
        defaultModel = try c.decodeIfPresent(String.self, forKey: .defaultModel) ?? ""
        suggestedModels = try c.decodeIfPresent([String].self, forKey: .suggestedModels) ?? []
        modelList = try c.decodeIfPresent(DeclarativeCatalogQuerySpec.self, forKey: .modelList)
    }

    /// True when changing the selected ASR model has an actual effect on requests.
    public var usesModelPlaceholder: Bool {
        if pathTemplate.contains("{{model}}") { return true }
        if extraHeaders.values.contains(where: { $0.contains("{{model}}") }) { return true }
        switch requestFormat {
        case .multipartFormData(_, _, _, let modelField, _, _, _):
            return modelField?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        case .rawBinaryAudio:
            return false
        case .jsonTemplate(let body):
            return body.contains("{{model}}")
        }
    }
}

public struct DeclarativeTTSSpec: Codable, Equatable, Hashable, Sendable {
    public var baseURLOverride: String?
    public var pathTemplate: String
    public var extraHeaders: [String: String]
    public var requestFormat: DeclarativeTTSRequestFormat
    public var responseFormat: DeclarativeTTSResponseFormat
    public var errorCheck: DeclarativeJSONErrorCheck?
    public var maxChunkCharacters: Int
    public var defaultModel: String
    public var suggestedModels: [String]
    public var defaultVoice: String
    public var suggestedVoices: [SpeechVoiceOption]
    public var modelList: DeclarativeCatalogQuerySpec?
    public var voiceList: DeclarativeCatalogQuerySpec?
    public var catalogURL: String?

    enum CodingKeys: String, CodingKey {
        case baseURLOverride = "base_url_override"
        case pathTemplate = "path_template"
        case extraHeaders = "extra_headers"
        case requestFormat = "request_format"
        case responseFormat = "response_format"
        case errorCheck = "error_check"
        case maxChunkCharacters = "max_chunk_characters"
        case defaultModel = "default_model"
        case suggestedModels = "suggested_models"
        case defaultVoice = "default_voice"
        case suggestedVoices = "suggested_voices"
        case modelList = "model_list"
        case voiceList = "voice_list"
        case catalogURL = "catalog_url"
    }

    public init(
        baseURLOverride: String? = nil,
        pathTemplate: String,
        extraHeaders: [String: String] = [:],
        requestFormat: DeclarativeTTSRequestFormat,
        responseFormat: DeclarativeTTSResponseFormat,
        errorCheck: DeclarativeJSONErrorCheck? = nil,
        maxChunkCharacters: Int = 2500,
        defaultModel: String = "",
        suggestedModels: [String] = [],
        defaultVoice: String = "",
        suggestedVoices: [SpeechVoiceOption] = [],
        modelList: DeclarativeCatalogQuerySpec? = nil,
        voiceList: DeclarativeCatalogQuerySpec? = nil,
        catalogURL: String? = nil
    ) {
        self.baseURLOverride = baseURLOverride
        self.pathTemplate = pathTemplate
        self.extraHeaders = extraHeaders
        self.requestFormat = requestFormat
        self.responseFormat = responseFormat
        self.errorCheck = errorCheck
        self.maxChunkCharacters = maxChunkCharacters
        self.defaultModel = defaultModel
        self.suggestedModels = suggestedModels
        self.defaultVoice = defaultVoice
        self.suggestedVoices = suggestedVoices
        self.modelList = modelList
        self.voiceList = voiceList
        self.catalogURL = catalogURL
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        baseURLOverride = try c.decodeIfPresent(String.self, forKey: .baseURLOverride)
        pathTemplate = try c.decode(String.self, forKey: .pathTemplate)
        extraHeaders = try c.decodeIfPresent([String: String].self, forKey: .extraHeaders) ?? [:]
        requestFormat = try c.decode(DeclarativeTTSRequestFormat.self, forKey: .requestFormat)
        responseFormat = try c.decode(DeclarativeTTSResponseFormat.self, forKey: .responseFormat)
        errorCheck = try c.decodeIfPresent(DeclarativeJSONErrorCheck.self, forKey: .errorCheck)
        maxChunkCharacters = try c.decodeIfPresent(Int.self, forKey: .maxChunkCharacters) ?? 2500
        defaultModel = try c.decodeIfPresent(String.self, forKey: .defaultModel) ?? ""
        suggestedModels = try c.decodeIfPresent([String].self, forKey: .suggestedModels) ?? []
        defaultVoice = try c.decodeIfPresent(String.self, forKey: .defaultVoice) ?? ""
        suggestedVoices = try c.decodeIfPresent([SpeechVoiceOption].self, forKey: .suggestedVoices) ?? []
        modelList = try c.decodeIfPresent(DeclarativeCatalogQuerySpec.self, forKey: .modelList)
        voiceList = try c.decodeIfPresent(DeclarativeCatalogQuerySpec.self, forKey: .voiceList)
        catalogURL = try c.decodeIfPresent(String.self, forKey: .catalogURL)
    }

    /// True when `{{model}}` appears in path, headers, or request template.
    public var usesModelPlaceholder: Bool {
        if pathTemplate.contains("{{model}}") { return true }
        if extraHeaders.values.contains(where: { $0.contains("{{model}}") }) { return true }
        switch requestFormat {
        case .jsonTemplate(let body):
            return body.contains("{{model}}")
        }
    }

    /// True when `{{voice}}` appears in path, headers, or request template.
    public var usesVoicePlaceholder: Bool {
        if pathTemplate.contains("{{voice}}") { return true }
        if extraHeaders.values.contains(where: { $0.contains("{{voice}}") }) { return true }
        switch requestFormat {
        case .jsonTemplate(let body):
            return body.contains("{{voice}}")
        }
    }
}

// MARK: - Preset & Exportable Spec (Credential-Free)

public struct SpeechServiceSpecExport: Codable, Equatable, Hashable, Identifiable, Sendable {
    public var presetID: String
    public var displayName: String
    public var summary: String
    public var baseURL: String
    public var authScheme: SpeechAuthScheme
    public var commonHeaders: [String: String]
    public var live: DeclarativeLiveSpec?
    public var asr: DeclarativeASRSpec?
    public var tts: DeclarativeTTSSpec?

    public var id: String { presetID }

    enum CodingKeys: String, CodingKey {
        case presetID = "preset_id"
        case displayName = "display_name"
        case summary
        case baseURL = "base_url"
        case authScheme = "auth_scheme"
        case commonHeaders = "common_headers"
        case live
        case asr
        case tts
    }

    public init(
        presetID: String,
        displayName: String,
        summary: String = "",
        baseURL: String,
        authScheme: SpeechAuthScheme,
        commonHeaders: [String: String] = [:],
        live: DeclarativeLiveSpec? = nil,
        asr: DeclarativeASRSpec? = nil,
        tts: DeclarativeTTSSpec? = nil
    ) {
        self.presetID = presetID
        self.displayName = displayName
        self.summary = summary
        self.baseURL = baseURL
        self.authScheme = authScheme
        self.commonHeaders = commonHeaders
        self.live = live
        self.asr = asr
        self.tts = tts
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        presetID = try c.decode(String.self, forKey: .presetID)
        displayName = try c.decode(String.self, forKey: .displayName)
        summary = try c.decodeIfPresent(String.self, forKey: .summary) ?? ""
        baseURL = try c.decode(String.self, forKey: .baseURL)
        authScheme = try c.decode(SpeechAuthScheme.self, forKey: .authScheme)
        commonHeaders = try c.decodeIfPresent([String: String].self, forKey: .commonHeaders) ?? [:]
        live = try c.decodeIfPresent(DeclarativeLiveSpec.self, forKey: .live)
        asr = try c.decodeIfPresent(DeclarativeASRSpec.self, forKey: .asr)
        tts = try c.decodeIfPresent(DeclarativeTTSSpec.self, forKey: .tts)
    }
}

// MARK: - Profile

public struct SpeechServiceProfile: Identifiable, Codable, Equatable, Hashable, Sendable {
    public let id: UUID
    public var name: String
    public var presetID: String?
    public var baseURL: String
    public var authScheme: SpeechAuthScheme
    public var commonHeaders: [String: String]
    public var credentialSource: SpeechCredentialSource
    public var live: DeclarativeLiveSpec?
    public var asr: DeclarativeASRSpec?
    public var tts: DeclarativeTTSSpec?
    public var selectedLiveModel: String
    public var selectedLiveVoice: String
    public var selectedLiveVoiceLabel: String?
    public var selectedASRModel: String
    public var selectedTTSModel: String
    public var selectedVoice: String
    public var selectedVoiceLabel: String?
    public var language: LiveVoiceLanguage
    public var hasStoredAPIKey: Bool

    enum CodingKeys: String, CodingKey {
        case id
        case name
        case presetID = "preset_id"
        case baseURL = "base_url"
        case authScheme = "auth_scheme"
        case commonHeaders = "common_headers"
        case credentialSource = "credential_source"
        case live
        case asr
        case tts
        case selectedLiveModel = "selected_live_model"
        case selectedLiveVoice = "selected_live_voice"
        case selectedLiveVoiceLabel = "selected_live_voice_label"
        case selectedASRModel = "selected_asr_model"
        case selectedTTSModel = "selected_tts_model"
        case selectedVoice = "selected_voice"
        case selectedVoiceLabel = "selected_voice_label"
        case language
        case hasStoredAPIKey = "has_stored_api_key"
    }

    public init(
        id: UUID = UUID(),
        name: String,
        presetID: String? = nil,
        baseURL: String,
        authScheme: SpeechAuthScheme,
        commonHeaders: [String: String] = [:],
        credentialSource: SpeechCredentialSource = .customAPIKey,
        live: DeclarativeLiveSpec? = nil,
        asr: DeclarativeASRSpec? = nil,
        tts: DeclarativeTTSSpec? = nil,
        selectedLiveModel: String = "",
        selectedLiveVoice: String = "",
        selectedLiveVoiceLabel: String? = nil,
        selectedASRModel: String = "",
        selectedTTSModel: String = "",
        selectedVoice: String = "",
        selectedVoiceLabel: String? = nil,
        language: LiveVoiceLanguage = .system,
        hasStoredAPIKey: Bool = false
    ) {
        self.id = id
        self.name = name
        self.presetID = presetID
        self.baseURL = baseURL
        self.authScheme = authScheme
        self.commonHeaders = commonHeaders
        self.credentialSource = credentialSource
        self.live = live
        self.asr = asr
        self.tts = tts
        self.selectedLiveModel = selectedLiveModel
        self.selectedLiveVoice = selectedLiveVoice
        self.selectedLiveVoiceLabel = selectedLiveVoiceLabel
        self.selectedASRModel = selectedASRModel
        self.selectedTTSModel = selectedTTSModel
        self.selectedVoice = selectedVoice
        self.selectedVoiceLabel = selectedVoiceLabel
        self.language = language
        self.hasStoredAPIKey = hasStoredAPIKey
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        presetID = try c.decodeIfPresent(String.self, forKey: .presetID)
        baseURL = try c.decode(String.self, forKey: .baseURL)
        authScheme = try c.decode(SpeechAuthScheme.self, forKey: .authScheme)
        commonHeaders = try c.decodeIfPresent([String: String].self, forKey: .commonHeaders) ?? [:]
        credentialSource = try c.decode(SpeechCredentialSource.self, forKey: .credentialSource)
        live = try c.decodeIfPresent(DeclarativeLiveSpec.self, forKey: .live)
        asr = try c.decodeIfPresent(DeclarativeASRSpec.self, forKey: .asr)
        tts = try c.decodeIfPresent(DeclarativeTTSSpec.self, forKey: .tts)
        selectedLiveModel = try c.decodeIfPresent(String.self, forKey: .selectedLiveModel) ?? ""
        selectedLiveVoice = try c.decodeIfPresent(String.self, forKey: .selectedLiveVoice) ?? ""
        selectedLiveVoiceLabel = try c.decodeIfPresent(String.self, forKey: .selectedLiveVoiceLabel)
        selectedASRModel = try c.decodeIfPresent(String.self, forKey: .selectedASRModel) ?? ""
        selectedTTSModel = try c.decodeIfPresent(String.self, forKey: .selectedTTSModel) ?? ""
        selectedVoice = try c.decodeIfPresent(String.self, forKey: .selectedVoice) ?? ""
        selectedVoiceLabel = try c.decodeIfPresent(String.self, forKey: .selectedVoiceLabel)
        language = try c.decodeIfPresent(LiveVoiceLanguage.self, forKey: .language) ?? .system
        hasStoredAPIKey = try c.decodeIfPresent(Bool.self, forKey: .hasStoredAPIKey) ?? false
    }

    public var supportsLive: Bool { live != nil }
    public var supportsASR: Bool { asr != nil }
    public var supportsTTS: Bool { tts != nil }

    public var effectiveLiveModel: String {
        let trimmed = selectedLiveModel.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? (live?.defaultModel ?? "") : trimmed
    }

    public var effectiveLiveVoice: String {
        let trimmed = selectedLiveVoice.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? (live?.defaultVoice ?? "") : trimmed
    }

    public var effectiveASRModel: String {
        let trimmed = selectedASRModel.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? (asr?.defaultModel ?? "") : trimmed
    }

    public var effectiveTTSModel: String {
        let trimmed = selectedTTSModel.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? (tts?.defaultModel ?? "") : trimmed
    }

    public var effectiveVoice: String {
        let trimmed = selectedVoice.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? (tts?.defaultVoice ?? "") : trimmed
    }

    /// Exports a strictly credential-free Spec JSON payload.
    public func toExportSpec() -> SpeechServiceSpecExport {
        var sanitizedLive = live
        if var l = sanitizedLive {
            l.defaultModel = effectiveLiveModel
            l.defaultVoice = effectiveLiveVoice
            sanitizedLive = l
        }
        var sanitizedASR = asr
        if var s = sanitizedASR {
            s.defaultModel = effectiveASRModel
            sanitizedASR = s
        }
        var sanitizedTTS = tts
        if var t = sanitizedTTS {
            t.defaultModel = effectiveTTSModel
            t.defaultVoice = effectiveVoice
            sanitizedTTS = t
        }
        return SpeechServiceSpecExport(
            presetID: presetID ?? "custom-\(id.uuidString.prefix(8).lowercased())",
            displayName: name,
            summary: "",
            baseURL: baseURL,
            authScheme: authScheme,
            commonHeaders: commonHeaders,
            live: sanitizedLive,
            asr: sanitizedASR,
            tts: sanitizedTTS
        )
    }

    /// Deterministic SHA256 fingerprint over ONLY TTS synthesis-affecting fields (excludes suggestedModels/suggestedVoices/catalog/labels/live/asr).
    public func ttsConfigurationFingerprint(resolvedBaseURL: String) -> String {
        struct CacheSnapshot: Encodable {
            let id: UUID
            let baseURL: String
            let authScheme: SpeechAuthScheme
            let commonHeaders: [String: String]
            let ttsBaseURLOverride: String?
            let ttsPathTemplate: String?
            let ttsExtraHeaders: [String: String]?
            let ttsRequestFormat: DeclarativeTTSRequestFormat?
            let ttsResponseFormat: DeclarativeTTSResponseFormat?
            let ttsErrorCheck: DeclarativeJSONErrorCheck?
            let ttsMaxChunkCharacters: Int?
            let selectedTTSModel: String
            let selectedVoice: String
            let language: LiveVoiceLanguage
        }
        let snapshot = CacheSnapshot(
            id: id,
            baseURL: resolvedBaseURL.trimmingCharacters(in: .whitespacesAndNewlines),
            authScheme: authScheme,
            commonHeaders: commonHeaders,
            ttsBaseURLOverride: tts?.baseURLOverride,
            ttsPathTemplate: tts?.pathTemplate,
            ttsExtraHeaders: tts?.extraHeaders,
            ttsRequestFormat: tts?.requestFormat,
            ttsResponseFormat: tts?.responseFormat,
            ttsErrorCheck: tts?.errorCheck,
            ttsMaxChunkCharacters: tts?.maxChunkCharacters,
            selectedTTSModel: effectiveTTSModel,
            selectedVoice: effectiveVoice,
            language: language
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(snapshot) else {
            return "speech:\(id.uuidString)|\(resolvedBaseURL)|\(effectiveTTSModel)|\(effectiveVoice)|\(language.rawValue)"
        }
        let digest = SHA256.hash(data: data)
        return "speech:" + digest.map { String(format: "%02x", $0) }.joined()
    }

    public static func customDraft(existingProviderID: UUID? = nil) -> SpeechServiceProfile {
        let base = SpeechServicePresetCatalog.preset(id: "openai-compatible")
        let fallbackASR = DeclarativeASRSpec(
            pathTemplate: "/v1/audio/transcriptions",
            requestFormat: .multipartFormData(
                fileField: "file",
                audioContentType: "audio/wav",
                filename: "voice.wav",
                modelField: "model",
                languageField: "language",
                languageFormat: .iso639_1,
                extraFields: ["response_format": "json"]
            ),
            responseFormat: .jsonPath("text"),
            defaultModel: "whisper-1",
            suggestedModels: ["whisper-1"]
        )
        let fallbackTTS = DeclarativeTTSSpec(
            pathTemplate: "/v1/audio/speech",
            extraHeaders: ["Accept": "audio/mpeg"],
            requestFormat: .jsonTemplate(
                bodyTemplate: "{\"model\":\"{{model}}\",\"input\":\"{{text}}\",\"voice\":\"{{voice}}\",\"response_format\":\"mp3\"}"
            ),
            responseFormat: .rawAudioBytes(pcmSampleRate: nil),
            maxChunkCharacters: VoiceOutputDefaults.maxChunkCharacters,
            defaultModel: "tts-1",
            suggestedModels: ["tts-1"],
            defaultVoice: VoiceOutputDefaults.cloudVoice,
            suggestedVoices: [SpeechVoiceOption(id: VoiceOutputDefaults.cloudVoice, label: "Alloy")]
        )
        let asrSpec = base?.asr ?? fallbackASR
        let ttsSpec = base?.tts ?? fallbackTTS
        let defaultASRModel = asrSpec.defaultModel.isEmpty ? "whisper-1" : asrSpec.defaultModel
        let defaultTTSModel = ttsSpec.defaultModel.isEmpty ? "tts-1" : ttsSpec.defaultModel
        let defaultVoice = ttsSpec.defaultVoice.isEmpty ? VoiceOutputDefaults.cloudVoice : ttsSpec.defaultVoice

        return SpeechServiceProfile(
            id: UUID(),
            name: String(localized: "Custom Speech Service"),
            presetID: nil,
            baseURL: "",
            authScheme: .bearer,
            credentialSource: existingProviderID.map { .existingProvider($0) } ?? .customAPIKey,
            asr: asrSpec,
            tts: ttsSpec,
            selectedASRModel: defaultASRModel,
            selectedTTSModel: defaultTTSModel,
            selectedVoice: defaultVoice,
            language: .system,
            hasStoredAPIKey: false
        )
    }
}

// MARK: - Speech Header Validator (Allows Accept / Content-Type / Protocol Headers)

public enum SpeechHeaderValidator {
    /// Rejects invalid characters, `Host`, and the auth header owned by `authScheme`.
    /// Deliberately permits `Accept`, `Content-Type`, `Cartesia-Version`, `model`, etc.
    public static func validate(headers: [String: String], authScheme: SpeechAuthScheme) throws {
        var seen = Set<String>()
        let ownedAuth = authScheme.ownedHeaderName?.lowercased()

        for (rawName, value) in headers {
            let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                throw SpeechServiceProfileError.invalidHeader(String(localized: "Header name cannot be empty."))
            }
            if trimmed.unicodeScalars.contains(where: { $0 == "\n" || $0 == "\r" || $0 == ":" || $0.value < 33 || $0.value > 126 }) {
                throw SpeechServiceProfileError.invalidHeader(String(localized: "Header name '\(trimmed)' contains invalid characters."))
            }
            let lower = trimmed.lowercased()
            if lower == "host" {
                throw SpeechServiceProfileError.invalidHeader(String(localized: "'Host' header cannot be overridden."))
            }
            if let ownedAuth, lower == ownedAuth {
                throw SpeechServiceProfileError.invalidHeader(
                    String(localized: "Header '\(trimmed)' conflicts with the selected Authentication scheme.")
                )
            }
            if seen.contains(lower) {
                throw SpeechServiceProfileError.invalidHeader(String(localized: "Duplicate header name '\(trimmed)'."))
            }
            seen.insert(lower)
            if value.unicodeScalars.contains(where: { $0 == "\n" || $0 == "\r" }) {
                throw SpeechServiceProfileError.invalidHeader(String(localized: "Header value for '\(trimmed)' contains newlines."))
            }
        }
    }
}

// MARK: - Errors

public enum SpeechServiceProfileError: LocalizedError, Equatable, Sendable {
    case nameRequired
    case modelRequired
    case capabilityRequired
    case endpointRequired
    case invalidPathTemplate(String)
    case keyPlaceholderNotAllowedInURL
    case invalidJSONTemplate(String)
    case invalidHeader(String)
    case apiKeyRequired
    case providerNotFound
    case oauthProviderNotSupported
    case invalidSpecJSON(String)
    case authHeaderNameRequired
    case authSchemeRequiresCredentials
    case catalogFetchFailed(String)

    public var errorDescription: String? {
        switch self {
        case .nameRequired:
            return String(localized: "Speech service name is required.")
        case .modelRequired:
            return String(localized: "Model ID is required.")
        case .capabilityRequired:
            return String(localized: "Configure at least one capability (Live, ASR, or TTS).")
        case .endpointRequired:
            return String(localized: "Enter a valid base URL (e.g. https://api.example.com).")
        case .invalidPathTemplate(let reason):
            return String(localized: "Invalid endpoint path template: \(reason)")
        case .keyPlaceholderNotAllowedInURL:
            return String(localized: "API keys and secrets must be sent in HTTP headers, not inside the URL.")
        case .invalidJSONTemplate(let reason):
            return String(localized: "Invalid JSON body template: \(reason)")
        case .invalidHeader(let reason):
            return reason
        case .apiKeyRequired:
            return String(localized: "API key is required.")
        case .providerNotFound:
            return String(localized: "The referenced provider no longer exists. Choose another provider or switch to Custom API Key.")
        case .oauthProviderNotSupported:
            return String(localized: "ChatGPT OAuth accounts do not authorize third-party speech REST APIs. Choose an API-key provider or switch to Custom API Key.")
        case .invalidSpecJSON(let reason):
            return String(localized: "Invalid speech service JSON: \(reason)")
        case .authHeaderNameRequired:
            return String(localized: "Header name is required for Custom Header authentication.")
        case .authSchemeRequiresCredentials:
            return String(localized: "The selected Authentication scheme requires credentials. Set Credentials to Custom API Key / Existing Provider or change Auth Scheme to None.")
        case .catalogFetchFailed(let reason):
            return String(localized: "Failed to fetch catalog: \(reason)")
        }
    }
}
