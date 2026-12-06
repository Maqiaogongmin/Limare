import Foundation

public final class DeclarativeSpeechHTTPClient: Sendable {
    private let session: URLSession

    public init(session: URLSession = .shared) {
        self.session = session
    }

    // MARK: - Language & Template Variables

    public static func templateVariables(
        model: String = "",
        voice: String = "",
        text: String = "",
        language: LiveVoiceLanguage = .system,
        audioBase64: String = "",
        audioDataURI: String = "",
        query: String = "",
        page: Int? = nil,
        cursor: String = "",
        scope: String = "",
        uuid: String = UUID().uuidString.lowercased()
    ) -> [String: String] {
        let bcp47 = language.resolvedBCP47Code ?? ""
        let iso639_1 = language.resolvedISO639_1Code ?? ""
        return [
            "model": model.trimmingCharacters(in: .whitespacesAndNewlines),
            "voice": voice.trimmingCharacters(in: .whitespacesAndNewlines),
            "text": text,
            "language_bcp47": bcp47,
            "language_iso639_1": iso639_1,
            // Fallback alias if user-authored spec uses {{language}}: prefers bcp47.
            "language": bcp47,
            "audio_base64": audioBase64,
            "audio_data_uri": audioDataURI,
            "query": query.trimmingCharacters(in: .whitespacesAndNewlines),
            "page": page.map(String.init) ?? "",
            "cursor": cursor.trimmingCharacters(in: .whitespacesAndNewlines),
            "scope": scope.trimmingCharacters(in: .whitespacesAndNewlines),
            "uuid": uuid,
        ]
    }

    public static func resolvedCapabilityBaseURL(profileBaseURL: String, override: String?) -> String {
        if let override {
            let trimmed = override.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return trimmed
            }
        }
        return profileBaseURL
    }

    public static func mergedHeaders(_ groups: [String: String]...) -> [String: String] {
        var result: [String: String] = [:]
        var lowerToCanonical: [String: String] = [:]
        for group in groups {
            for (rawKey, value) in group {
                let key = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !key.isEmpty else { continue }
                let lower = key.lowercased()
                if let existingKey = lowerToCanonical[lower], existingKey != key {
                    result.removeValue(forKey: existingKey)
                }
                lowerToCanonical[lower] = key
                result[key] = value
            }
        }
        return result
    }

    // MARK: - URL Construction (Double /v1 & /v1beta Dedup + Safe Encoding + ESS-I07 Guard)

    public static func containsForbiddenKeyPlaceholder(_ raw: String) -> Bool {
        let lower = raw.lowercased()
        let forbidden = [
            "{{api_key}}", "{{apikey}}", "{{key}}", "{{token}}", "{{secret}}",
        ]
        return forbidden.contains { lower.contains($0) }
    }

    public static func buildURL(
        baseURL: String,
        pathTemplate: String,
        variables: [String: String]
    ) throws -> URL {
        let trimmedBase = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedPath = pathTemplate.trimmingCharacters(in: .whitespacesAndNewlines)

        if containsForbiddenKeyPlaceholder(trimmedBase) || containsForbiddenKeyPlaceholder(trimmedPath) {
            throw SpeechServiceProfileError.keyPlaceholderNotAllowedInURL
        }

        guard let baseComponents = URLComponents(string: trimmedBase),
              let scheme = baseComponents.scheme?.lowercased(),
              ["http", "https"].contains(scheme),
              let host = baseComponents.host,
              !host.isEmpty else {
            throw SpeechServiceProfileError.endpointRequired
        }

        // Split pathTemplate into path part and query part.
        let pathAndQuery = trimmedPath.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
        var rawPath = pathAndQuery.first.map(String.init) ?? ""
        let rawQuery = pathAndQuery.count > 1 ? String(pathAndQuery[1]) : nil

        // Fold duplicate `/v1beta` and `/v1` prefixes when baseURL ends with them and pathTemplate starts with them.
        var basePath = baseComponents.percentEncodedPath
        while basePath.hasSuffix("/") { basePath.removeLast() }

        let normalizedBaseLower = basePath.lowercased()
        let normalizedTemplatePath = rawPath.hasPrefix("/") ? rawPath : (rawPath.isEmpty ? "" : "/" + rawPath)
        let normalizedTemplateLower = normalizedTemplatePath.lowercased()

        var folded = false
        for prefix in ["/v1beta", "/v1"] {
            if normalizedBaseLower.hasSuffix(prefix) {
                if normalizedTemplateLower == prefix {
                    rawPath = ""
                    folded = true
                    break
                } else if normalizedTemplateLower.hasPrefix(prefix + "/") {
                    rawPath = String(normalizedTemplatePath.dropFirst(prefix.count))
                    folded = true
                    break
                }
            }
        }
        if !folded {
            rawPath = normalizedTemplatePath
        }

        // Substitute path placeholders segment-by-segment using segment-safe percent encoding (no `/` or `?` injection).
        var segmentAllowed = CharacterSet.urlPathAllowed
        segmentAllowed.remove(charactersIn: "/?#")

        let encodedPath = renderPathTemplate(rawPath, variables: variables, allowedSet: segmentAllowed)
        let combinedPath: String
        if basePath.isEmpty {
            combinedPath = encodedPath.isEmpty ? "" : (encodedPath.hasPrefix("/") ? encodedPath : "/" + encodedPath)
        } else if encodedPath.isEmpty {
            combinedPath = basePath
        } else {
            combinedPath = basePath + (encodedPath.hasPrefix("/") ? encodedPath : "/" + encodedPath)
        }

        var result = URLComponents()
        result.scheme = scheme
        result.host = host
        result.port = baseComponents.port
        result.percentEncodedPath = combinedPath

        var queryPairs: [String] = []
        if let existingQuery = baseComponents.percentEncodedQuery, !existingQuery.isEmpty {
            queryPairs.append(existingQuery)
        }

        if let rawQuery, !rawQuery.isEmpty {
            var queryAllowed = CharacterSet.urlQueryAllowed
            queryAllowed.remove(charactersIn: "&=+#")
            for pair in rawQuery.split(separator: "&", omittingEmptySubsequences: true) {
                let kv = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                let key = String(kv[0])
                if kv.count == 1 {
                    let renderedKey = substitutePlaceholders(in: key, variables: variables)
                    if !renderedKey.isEmpty {
                        let enc = renderedKey.addingPercentEncoding(withAllowedCharacters: queryAllowed) ?? renderedKey
                        queryPairs.append(enc)
                    }
                } else {
                    let rawVal = String(kv[1])
                    let valTrimmed = rawVal.trimmingCharacters(in: .whitespacesAndNewlines)
                    let renderedVal = substitutePlaceholders(in: rawVal, variables: variables)
                    // Drop optional query parameter when value was solely a placeholder that resolved to empty.
                    if isSinglePlaceholder(valTrimmed), renderedVal.isEmpty {
                        continue
                    }
                    let encKey = key.addingPercentEncoding(withAllowedCharacters: queryAllowed) ?? key
                    let encVal = renderedVal.addingPercentEncoding(withAllowedCharacters: queryAllowed) ?? renderedVal
                    queryPairs.append("\(encKey)=\(encVal)")
                }
            }
        }

        if !queryPairs.isEmpty {
            result.percentEncodedQuery = queryPairs.joined(separator: "&")
        }

        guard let url = result.url else {
            throw SpeechServiceProfileError.invalidPathTemplate("Could not construct valid URL.")
        }
        return url
    }

    private static func renderPathTemplate(
        _ template: String,
        variables: [String: String],
        allowedSet: CharacterSet
    ) -> String {
        guard let regex = try? NSRegularExpression(pattern: "\\{\\{([a-zA-Z0-9_]+)\\}\\}") else {
            return template
        }
        let ns = template as NSString
        let matches = regex.matches(in: template, range: NSRange(location: 0, length: ns.length))
        if matches.isEmpty {
            return template
        }
        var out = ""
        var cursor = 0
        for match in matches {
            let fullRange = match.range(at: 0)
            let keyRange = match.range(at: 1)
            if fullRange.location > cursor {
                out += ns.substring(with: NSRange(location: cursor, length: fullRange.location - cursor))
            }
            let key = ns.substring(with: keyRange)
            let rawValue = variables[key] ?? ""
            let encoded = rawValue.addingPercentEncoding(withAllowedCharacters: allowedSet) ?? rawValue
            out += encoded
            cursor = fullRange.location + fullRange.length
        }
        if cursor < ns.length {
            out += ns.substring(from: cursor)
        }
        return out
    }

    // MARK: - Structured JSON Leaf Substitution

    public static func renderJSONTemplate(
        _ bodyTemplate: String,
        variables: [String: String]
    ) throws -> Data {
        guard let templateData = bodyTemplate.data(using: .utf8),
              let parsed = try? JSONSerialization.jsonObject(with: templateData, options: [.fragmentsAllowed]) else {
            throw SpeechServiceProfileError.invalidJSONTemplate("Template is not valid JSON.")
        }
        let rendered = substituteJSONNode(parsed, variables: variables)
        guard JSONSerialization.isValidJSONObject(rendered) else {
            throw SpeechServiceProfileError.invalidJSONTemplate("Root JSON template must be an object or array.")
        }
        return try JSONSerialization.data(withJSONObject: rendered, options: [])
    }

    private static func substituteJSONNode(_ node: Any, variables: [String: String]) -> Any {
        if let str = node as? String {
            return substitutePlaceholders(in: str, variables: variables)
        }
        if let arr = node as? [Any] {
            return arr.map { substituteJSONNode($0, variables: variables) }
        }
        if let dict = node as? [String: Any] {
            var out: [String: Any] = [:]
            for (k, v) in dict {
                if let strVal = v as? String {
                    let trimmed = strVal.trimmingCharacters(in: .whitespacesAndNewlines)
                    let substituted = substitutePlaceholders(in: strVal, variables: variables)
                    // Omit dict key when value is solely a single placeholder resolving to empty (e.g. optional language/voice).
                    if isSinglePlaceholder(trimmed) && substituted.isEmpty {
                        continue
                    }
                    out[k] = substituted
                } else {
                    out[k] = substituteJSONNode(v, variables: variables)
                }
            }
            return out
        }
        return node
    }

    public static func substitutePlaceholders(in template: String, variables: [String: String]) -> String {
        guard template.contains("{{") else { return template }
        guard let regex = try? NSRegularExpression(pattern: "\\{\\{([a-zA-Z0-9_]+)\\}\\}") else {
            return template
        }
        let ns = template as NSString
        let matches = regex.matches(in: template, range: NSRange(location: 0, length: ns.length))
        if matches.isEmpty {
            return template
        }
        var out = ""
        var cursor = 0
        for match in matches {
            let fullRange = match.range(at: 0)
            let keyRange = match.range(at: 1)
            if fullRange.location > cursor {
                out += ns.substring(with: NSRange(location: cursor, length: fullRange.location - cursor))
            }
            let key = ns.substring(with: keyRange)
            if let value = variables[key] {
                out += value
            } else {
                out += ns.substring(with: fullRange)
            }
            cursor = fullRange.location + fullRange.length
        }
        if cursor < ns.length {
            out += ns.substring(from: cursor)
        }
        return out
    }

    private static func isSinglePlaceholder(_ trimmed: String) -> Bool {
        guard trimmed.hasPrefix("{{") && trimmed.hasSuffix("}}") else { return false }
        let inner = trimmed.dropFirst(2).dropLast(2)
        return !inner.isEmpty && inner.allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" }
    }

    // MARK: - Auth & Headers

    public static func applyAuth(
        to request: inout URLRequest,
        authScheme: SpeechAuthScheme,
        apiKey: String?
    ) {
        request.setValue(nil, forHTTPHeaderField: "Authorization")
        if let owned = authScheme.ownedHeaderName, owned.caseInsensitiveCompare("Authorization") != .orderedSame {
            request.setValue(nil, forHTTPHeaderField: owned)
        }
        let trimmedKey = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        switch authScheme {
        case .bearer:
            if !trimmedKey.isEmpty {
                request.setValue("Bearer \(trimmedKey)", forHTTPHeaderField: "Authorization")
            }
        case .token:
            if !trimmedKey.isEmpty {
                request.setValue("Token \(trimmedKey)", forHTTPHeaderField: "Authorization")
            }
        case .header(let name):
            let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedName.isEmpty && !trimmedKey.isEmpty {
                request.setValue(trimmedKey, forHTTPHeaderField: trimmedName)
            }
        case .none:
            break
        }
    }

    public static func applyExtraHeaders(
        to request: inout URLRequest,
        extraHeaders: [String: String],
        authScheme: SpeechAuthScheme,
        variables: [String: String]
    ) throws {
        try SpeechHeaderValidator.validate(headers: extraHeaders, authScheme: authScheme)
        // Strip secret-capable variable if somehow present; extraHeaders never interpolate secrets.
        for (name, rawValue) in extraHeaders {
            let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
            let renderedValue = substitutePlaceholders(in: rawValue, variables: variables)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if renderedValue.isEmpty {
                continue
            }
            request.setValue(renderedValue, forHTTPHeaderField: trimmedName)
        }
    }

    // MARK: - Redaction

    public static func redactError(_ message: String, apiKey: String?, extraSecrets: [String] = []) -> String {
        let secrets = ([apiKey].compactMap { $0 } + extraSecrets).filter { !$0.isEmpty }
        var safe = SecretMasker.redactCredentials(message, secrets: secrets)
        if safe.count > 1000 {
            safe = String(safe.prefix(1000)) + "… (truncated)"
        }
        return safe
    }

    // MARK: - ASR Execution

    public func transcribeAudio(
        baseURL: String,
        authScheme: SpeechAuthScheme,
        apiKey: String?,
        commonHeaders: [String: String] = [:],
        spec: DeclarativeASRSpec,
        modelID: String,
        language: LiveVoiceLanguage,
        audioData: Data
    ) async throws -> String {
        let effectiveModel = modelID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? spec.defaultModel
            : modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        let targetBaseURL = Self.resolvedCapabilityBaseURL(profileBaseURL: baseURL, override: spec.baseURLOverride)
        let audioBase64 = audioData.base64EncodedString()
        let audioMime = Self.detectAudioMimeType(audioData)
        let audioDataURI = "data:\(audioMime);base64,\(audioBase64)"
        let vars = Self.templateVariables(
            model: effectiveModel,
            language: language,
            audioBase64: audioBase64,
            audioDataURI: audioDataURI
        )
        let url = try Self.buildURL(baseURL: targetBaseURL, pathTemplate: spec.pathTemplate, variables: vars)

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 120.0
        request.setValue(LimareUserAgent.default, forHTTPHeaderField: "User-Agent")
        Self.applyAuth(to: &request, authScheme: authScheme, apiKey: apiKey)
        let mergedExtra = Self.mergedHeaders(commonHeaders, spec.extraHeaders)
        try Self.applyExtraHeaders(to: &request, extraHeaders: mergedExtra, authScheme: authScheme, variables: vars)
        if request.value(forHTTPHeaderField: "Accept") == nil {
            request.setValue("application/json", forHTTPHeaderField: "Accept")
        }

        switch spec.requestFormat {
        case .multipartFormData(
            let fileField,
            let audioContentType,
            let filename,
            let modelField,
            let languageField,
            let languageFormat,
            let extraFields
        ):
            let boundary = "Boundary-\(UUID().uuidString)"
            request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
            request.httpBody = Self.buildMultipartBody(
                boundary: boundary,
                fileField: fileField,
                audioContentType: audioContentType,
                filename: filename,
                audioData: audioData,
                modelField: modelField,
                modelValue: effectiveModel,
                languageField: languageField,
                languageValue: Self.resolvedLanguageValue(language: language, format: languageFormat),
                extraFields: extraFields
            )
        case .rawBinaryAudio(let contentType):
            request.setValue(contentType, forHTTPHeaderField: "Content-Type")
            request.httpBody = audioData
        case .jsonTemplate(let bodyTemplate):
            if request.value(forHTTPHeaderField: "Content-Type") == nil {
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            }
            request.httpBody = try Self.renderJSONTemplate(bodyTemplate, variables: vars)
        }

        let (data, response) = try await performData(for: request, apiKey: apiKey, extraSecrets: Array(commonHeaders.values), domain: .asr)
        guard let http = response as? HTTPURLResponse else {
            throw VoiceInputError.transcriptionFailed("Invalid HTTP response from speech service.")
        }
        guard (200...299).contains(http.statusCode) else {
            let parsed = Self.parseErrorMessage(from: data) ?? (String(data: data, encoding: .utf8) ?? "")
            let safe = Self.redactError(parsed, apiKey: apiKey, extraSecrets: Array(commonHeaders.values))
            throw VoiceInputError.transcriptionFailed("HTTP \(http.statusCode): \(safe)")
        }

        switch spec.responseFormat {
        case .jsonPath(let path):
            guard let json = try? JSONSerialization.jsonObject(with: data, options: []) else {
                throw VoiceInputError.transcriptionFailed("Speech service returned non-JSON ASR response.")
            }
            try Self.validateJSONErrorCheck(spec.errorCheck, json: json, apiKey: apiKey, extraSecrets: Array(commonHeaders.values), isASR: true)
            guard let text = Self.extractString(atPath: path, from: json) else {
                throw VoiceInputError.transcriptionFailed("ASR response missing field at '\(path)'.")
            }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                throw VoiceInputError.emptyTranscription
            }
            return trimmed

        case .plainText:
            let trimmed = (String(data: data, encoding: .utf8) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                throw VoiceInputError.emptyTranscription
            }
            return trimmed
        }
    }

    // MARK: - TTS Execution

    public func synthesizeSpeech(
        baseURL: String,
        authScheme: SpeechAuthScheme,
        apiKey: String?,
        commonHeaders: [String: String] = [:],
        spec: DeclarativeTTSSpec,
        modelID: String,
        voiceID: String,
        language: LiveVoiceLanguage,
        text: String
    ) async throws -> Data {
        let effectiveModel = modelID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? spec.defaultModel
            : modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveVoice = voiceID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? spec.defaultVoice
            : voiceID.trimmingCharacters(in: .whitespacesAndNewlines)
        let targetBaseURL = Self.resolvedCapabilityBaseURL(profileBaseURL: baseURL, override: spec.baseURLOverride)

        let vars = Self.templateVariables(
            model: effectiveModel,
            voice: effectiveVoice,
            text: text,
            language: language
        )
        let url = try Self.buildURL(baseURL: targetBaseURL, pathTemplate: spec.pathTemplate, variables: vars)

        try Task.checkCancellation()

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 120.0
        request.setValue(LimareUserAgent.default, forHTTPHeaderField: "User-Agent")
        Self.applyAuth(to: &request, authScheme: authScheme, apiKey: apiKey)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let mergedExtra = Self.mergedHeaders(commonHeaders, spec.extraHeaders)
        try Self.applyExtraHeaders(to: &request, extraHeaders: mergedExtra, authScheme: authScheme, variables: vars)

        switch spec.requestFormat {
        case .jsonTemplate(let bodyTemplate):
            request.httpBody = try Self.renderJSONTemplate(bodyTemplate, variables: vars)
        }

        let (data, response) = try await performData(for: request, apiKey: apiKey, extraSecrets: Array(commonHeaders.values), domain: .tts)
        try Task.checkCancellation()

        guard let http = response as? HTTPURLResponse else {
            throw VoiceOutputError.synthesisFailed("Invalid HTTP response from speech service.")
        }
        guard (200...299).contains(http.statusCode) else {
            let parsed = Self.parseErrorMessage(from: data) ?? (String(data: data, encoding: .utf8) ?? "")
            let safe = Self.redactError(parsed, apiKey: apiKey, extraSecrets: Array(commonHeaders.values))
            throw VoiceOutputError.synthesisFailed("HTTP \(http.statusCode): \(safe)")
        }
        guard !data.isEmpty else {
            throw VoiceOutputError.synthesisFailed("Empty audio data returned from speech service.")
        }
        // Pre-decode protection allows 2x segment limit for Base64 (1.33x) / Hex (2x) wire encodings.
        if Int64(data.count) > VoiceOutputDefaults.maxSegmentBytes * 2 {
            throw VoiceOutputError.audioTooLarge(Int64(data.count))
        }

        let finalAudioData: Data
        switch spec.responseFormat {
        case .rawAudioBytes(let pcmSampleRate):
            // Catch HTTP 200 JSON error responses masked as raw audio payloads (e.g. ElevenLabs {"detail": ...}).
            let contentType = (http.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()
            let isSmallJSONError = data.count < 4096 && Self.parseErrorMessage(from: data) != nil
            if contentType.contains("json") || isSmallJSONError {
                let parsed = Self.parseErrorMessage(from: data) ?? "Speech service returned JSON instead of audio."
                throw VoiceOutputError.invalidAudioResponse(Self.redactError(parsed, apiKey: apiKey))
            }
            if let rate = pcmSampleRate, rate > 0, !Self.hasAudioContainerHeader(data) {
                finalAudioData = Self.wrapPCM16WAV(data, sampleRate: rate)
            } else {
                finalAudioData = data
            }

        case .jsonBase64Audio(let path, let pcmSampleRate):
            guard let json = try? JSONSerialization.jsonObject(with: data, options: []) else {
                throw VoiceOutputError.invalidAudioResponse("Speech service returned non-JSON payload for json_base64_audio.")
            }
            try Self.validateJSONErrorCheck(spec.errorCheck, json: json, apiKey: apiKey, isASR: false)
            guard let rawBase64 = Self.extractString(atPath: path, from: json) else {
                throw VoiceOutputError.invalidAudioResponse("Audio base64 field missing at '\(path)'.")
            }
            guard let decoded = Self.decodeBase64Audio(rawBase64), !decoded.isEmpty else {
                throw VoiceOutputError.invalidAudioResponse("Failed to decode base64 audio at '\(path)'.")
            }
            if let rate = pcmSampleRate, rate > 0, !Self.hasAudioContainerHeader(decoded) {
                finalAudioData = Self.wrapPCM16WAV(decoded, sampleRate: rate)
            } else {
                finalAudioData = decoded
            }

        case .jsonHex(let path, let pcmSampleRate):
            guard let json = try? JSONSerialization.jsonObject(with: data, options: []) else {
                throw VoiceOutputError.invalidAudioResponse("Speech service returned non-JSON payload for json_hex.")
            }
            try Self.validateJSONErrorCheck(spec.errorCheck, json: json, apiKey: apiKey, isASR: false)
            guard let rawHex = Self.extractString(atPath: path, from: json) else {
                throw VoiceOutputError.invalidAudioResponse("Audio hex field missing at '\(path)'.")
            }
            guard let decoded = Self.decodeHexData(rawHex), !decoded.isEmpty else {
                throw VoiceOutputError.invalidAudioResponse("Failed to decode hex audio at '\(path)'.")
            }
            if let rate = pcmSampleRate, rate > 0, !Self.hasAudioContainerHeader(decoded) {
                finalAudioData = Self.wrapPCM16WAV(decoded, sampleRate: rate)
            } else {
                finalAudioData = decoded
            }

        case .ndjsonBase64(let path, let pcmSampleRate):
            guard let textPayload = String(data: data, encoding: .utf8) else {
                throw VoiceOutputError.invalidAudioResponse("Speech service returned non-UTF-8 NDJSON payload.")
            }
            var buffer = Data()
            let lines = textPayload.split(whereSeparator: \.isNewline)
            for rawLine in lines {
                let trimmedLine = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmedLine.isEmpty { continue }
                guard let lineData = trimmedLine.data(using: .utf8),
                      let lineJSON = try? JSONSerialization.jsonObject(with: lineData, options: []) else {
                    throw VoiceOutputError.invalidAudioResponse("Invalid JSON line in NDJSON audio stream.")
                }
                if let errorCheck = spec.errorCheck,
                   Self.extractValue(atPath: errorCheck.codePath, from: lineJSON) != nil {
                    try Self.validateJSONErrorCheck(errorCheck, json: lineJSON, apiKey: apiKey, isASR: false)
                }
                if let chunkB64 = Self.extractString(atPath: path, from: lineJSON),
                   let decodedChunk = Self.decodeBase64Audio(chunkB64),
                   !decodedChunk.isEmpty {
                    buffer.append(decodedChunk)
                    if Int64(buffer.count) > VoiceOutputDefaults.maxSegmentBytes {
                        throw VoiceOutputError.audioTooLarge(Int64(buffer.count))
                    }
                }
            }
            guard !buffer.isEmpty else {
                throw VoiceOutputError.invalidAudioResponse("NDJSON response contained no decodable audio chunks at '\(path)'.")
            }
            if let rate = pcmSampleRate, rate > 0, !Self.hasAudioContainerHeader(buffer) {
                finalAudioData = Self.wrapPCM16WAV(buffer, sampleRate: rate)
            } else {
                finalAudioData = buffer
            }

        case .jsonAudioURL(let path, let requiresAuth):
            guard let json = try? JSONSerialization.jsonObject(with: data, options: []) else {
                throw VoiceOutputError.invalidAudioResponse("Speech service returned non-JSON payload for json_audio_url.")
            }
            try Self.validateJSONErrorCheck(spec.errorCheck, json: json, apiKey: apiKey, isASR: false)
            guard let audioURLString = Self.extractString(atPath: path, from: json) else {
                throw VoiceOutputError.invalidAudioResponse("Audio URL field missing at '\(path)'.")
            }
            finalAudioData = try await downloadSafeAudio(
                from: audioURLString,
                serviceBaseURL: targetBaseURL,
                authScheme: authScheme,
                apiKey: apiKey,
                commonHeaders: commonHeaders,
                extraHeaders: spec.extraHeaders,
                requiresAuth: requiresAuth,
                variables: vars
            )
        }

        guard !finalAudioData.isEmpty else {
            throw VoiceOutputError.synthesisFailed("Empty audio data returned from speech service.")
        }
        if Int64(finalAudioData.count) > VoiceOutputDefaults.maxSegmentBytes {
            throw VoiceOutputError.audioTooLarge(Int64(finalAudioData.count))
        }
        return finalAudioData
    }

    // MARK: - Safe Audio Download (Shared by json_audio_url & Preview Playback)

    public func fetchVoicePreviewAudio(
        urlString: String,
        serviceBaseURL: String,
        authScheme: SpeechAuthScheme,
        apiKey: String?,
        commonHeaders: [String: String] = [:],
        requiresAuth: Bool
    ) async throws -> Data {
        try await downloadSafeAudio(
            from: urlString,
            serviceBaseURL: serviceBaseURL,
            authScheme: authScheme,
            apiKey: apiKey,
            commonHeaders: commonHeaders,
            extraHeaders: [:],
            requiresAuth: requiresAuth,
            variables: [:]
        )
    }

    private func downloadSafeAudio(
        from urlString: String,
        serviceBaseURL: String,
        authScheme: SpeechAuthScheme,
        apiKey: String?,
        commonHeaders: [String: String],
        extraHeaders: [String: String],
        requiresAuth: Bool,
        variables: [String: String]
    ) async throws -> Data {
        let trimmedURL = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmedURL),
              Self.isSafeAudioURL(url) else {
            throw VoiceOutputError.invalidAudioResponse("Blocked invalid or insecure audio URL.")
        }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 60.0
        request.setValue(LimareUserAgent.default, forHTTPHeaderField: "User-Agent")

        let canAttachSameOriginAuth: Bool = {
            guard requiresAuth else { return false }
            guard let serviceURL = URL(string: serviceBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)) else {
                return false
            }
            return Self.isSameOrigin(url, serviceURL)
        }()

        var sensitiveHeadersToStripOnRedirect: [String] = ["Authorization"]
        if let owned = authScheme.ownedHeaderName {
            sensitiveHeadersToStripOnRedirect.append(owned)
        }

        if canAttachSameOriginAuth {
            Self.applyAuth(to: &request, authScheme: authScheme, apiKey: apiKey)
            let merged = Self.mergedHeaders(commonHeaders, extraHeaders)
            let filteredHeaders = merged.filter {
                let lower = $0.key.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                return lower != "accept" && lower != "content-type"
            }
            try Self.applyExtraHeaders(to: &request, extraHeaders: filteredHeaders, authScheme: authScheme, variables: variables)
            sensitiveHeadersToStripOnRedirect.append(contentsOf: filteredHeaders.keys)
        }

        let serviceOriginURL = URL(string: serviceBaseURL.trimmingCharacters(in: .whitespacesAndNewlines))
        let delegate = SafeAudioDownloadDelegate(
            allowedOriginURL: serviceOriginURL,
            attachedAuth: canAttachSameOriginAuth,
            headersToStrip: sensitiveHeadersToStripOnRedirect,
            apiKey: apiKey
        )

        let dataTask = session.dataTask(with: request)
        dataTask.delegate = delegate

        let collected: Data = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                delegate.start(task: dataTask, continuation: continuation)
            }
        } onCancel: {
            delegate.cancel()
            dataTask.cancel()
        }
        // Keep delegate alive through continuation resumption.
        withExtendedLifetime(delegate) {}
        return collected
    }

    public static func isSafeAudioURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(),
              let host = url.host?.lowercased(),
              !host.isEmpty else {
            return false
        }
        if scheme == "https" {
            return true
        }
        if scheme == "http" {
            return host == "localhost" || host == "127.0.0.1" || host == "::1"
        }
        return false
    }

    public static func isSameOrigin(_ a: URL, _ b: URL) -> Bool {
        guard let schemeA = a.scheme?.lowercased(),
              let schemeB = b.scheme?.lowercased(),
              schemeA == schemeB,
              let hostA = a.host?.lowercased(),
              let hostB = b.host?.lowercased(),
              hostA == hostB else {
            return false
        }
        let portA = a.port ?? (schemeA == "https" ? 443 : (schemeA == "http" ? 80 : nil))
        let portB = b.port ?? (schemeB == "https" ? 443 : (schemeB == "http" ? 80 : nil))
        return portA == portB
    }

    // MARK: - Declarative Model & Voice Catalog Discovery

    public func queryModels(
        baseURL: String,
        authScheme: SpeechAuthScheme,
        apiKey: String?,
        commonHeaders: [String: String] = [:],
        spec: DeclarativeCatalogQuerySpec,
        query: String = "",
        page: Int = 1,
        cursor: String? = nil,
        scope: String? = nil,
        extraVariables: [String: String] = [:]
    ) async throws -> CatalogQueryPage<DiscoveredSpeechModel> {
        let result = try await performCatalogQuery(
            baseURL: baseURL,
            authScheme: authScheme,
            apiKey: apiKey,
            commonHeaders: commonHeaders,
            spec: spec,
            query: query,
            page: page,
            cursor: cursor,
            scope: scope,
            extraVariables: extraVariables
        )
        let models = result.rawItems.map { raw in
            DiscoveredSpeechModel(
                id: raw.id,
                name: raw.name,
                description: raw.description,
                languages: raw.languages
            )
        }
        return CatalogQueryPage(items: models, nextCursor: result.nextCursor, hasMore: result.hasMore)
    }

    public func queryVoices(
        baseURL: String,
        authScheme: SpeechAuthScheme,
        apiKey: String?,
        commonHeaders: [String: String] = [:],
        spec: DeclarativeCatalogQuerySpec,
        query: String = "",
        page: Int = 1,
        cursor: String? = nil,
        scope: String? = nil,
        extraVariables: [String: String] = [:]
    ) async throws -> CatalogQueryPage<DiscoveredSpeechVoice> {
        let result = try await performCatalogQuery(
            baseURL: baseURL,
            authScheme: authScheme,
            apiKey: apiKey,
            commonHeaders: commonHeaders,
            spec: spec,
            query: query,
            page: page,
            cursor: cursor,
            scope: scope,
            extraVariables: extraVariables
        )
        let voices = result.rawItems.map { raw in
            DiscoveredSpeechVoice(
                id: raw.id,
                name: raw.name,
                category: raw.category,
                languages: raw.languages,
                description: raw.description,
                previewURL: raw.previewURL,
                previewRequiresAuth: spec.previewRequiresAuth
            )
        }
        return CatalogQueryPage(items: voices, nextCursor: result.nextCursor, hasMore: result.hasMore)
    }

    private struct RawCatalogItem {
        let id: String
        let name: String
        let category: String?
        let languages: [String]
        let description: String?
        let previewURL: String?
    }

    private func performCatalogQuery(
        baseURL: String,
        authScheme: SpeechAuthScheme,
        apiKey: String?,
        commonHeaders: [String: String],
        spec: DeclarativeCatalogQuerySpec,
        query: String,
        page: Int,
        cursor: String?,
        scope: String?,
        extraVariables: [String: String]
    ) async throws -> (rawItems: [RawCatalogItem], nextCursor: String?, hasMore: Bool) {
        let effectiveScope = scope ?? spec.scopes.first?.id ?? ""
        var vars = Self.templateVariables(
            query: query,
            page: max(1, page),
            cursor: cursor ?? "",
            scope: effectiveScope
        )
        for (k, v) in extraVariables {
            vars[k] = v
        }

        let url = try Self.buildURL(baseURL: baseURL, pathTemplate: spec.pathTemplate, variables: vars)
        var request = URLRequest(url: url)
        request.httpMethod = spec.method.rawValue
        request.timeoutInterval = 30.0
        request.setValue(LimareUserAgent.default, forHTTPHeaderField: "User-Agent")
        Self.applyAuth(to: &request, authScheme: authScheme, apiKey: apiKey)

        let merged = Self.mergedHeaders(commonHeaders, spec.extraHeaders)
        let filteredHeaders = merged.filter {
            let lower = $0.key.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return lower != "accept" && lower != "content-type"
        }
        try Self.applyExtraHeaders(to: &request, extraHeaders: filteredHeaders, authScheme: authScheme, variables: vars)
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        if spec.method == .post {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            if let bodyTemplate = spec.bodyTemplate,
               !bodyTemplate.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                request.httpBody = try Self.renderJSONTemplate(bodyTemplate, variables: vars)
            } else {
                request.httpBody = Data("{}".utf8)
            }
        }

        let extraSecrets = Array(commonHeaders.values)
        var (data, response) = try await performData(for: request, apiKey: apiKey, extraSecrets: extraSecrets, domain: .catalog)
        guard var http = response as? HTTPURLResponse else {
            throw SpeechServiceProfileError.catalogFetchFailed("Invalid HTTP response while fetching catalog.")
        }
        let hasAPIKey = !(apiKey?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        if (http.statusCode == 401 || http.statusCode == 403),
           spec.method == .get,
           authScheme != .none,
           hasAPIKey,
           effectiveScope.isEmpty {
            var publicRequest = request
            Self.applyAuth(to: &publicRequest, authScheme: authScheme, apiKey: nil)
            if let (retryData, retryResponse) = try? await performData(
                for: publicRequest,
                apiKey: nil,
                extraSecrets: extraSecrets,
                domain: .catalog
            ),
               let retryHTTP = retryResponse as? HTTPURLResponse,
               (200...299).contains(retryHTTP.statusCode) {
                data = retryData
                http = retryHTTP
            }
            try Task.checkCancellation()
        }
        guard (200...299).contains(http.statusCode) else {
            let parsed = Self.parseErrorMessage(from: data) ?? (String(data: data, encoding: .utf8) ?? "")
            throw SpeechServiceProfileError.catalogFetchFailed(
                "HTTP \(http.statusCode): \(Self.redactError(parsed, apiKey: apiKey, extraSecrets: extraSecrets))"
            )
        }
        guard let json = try? JSONSerialization.jsonObject(with: data, options: []) else {
            throw SpeechServiceProfileError.catalogFetchFailed("Catalog endpoint returned non-JSON payload.")
        }

        let itemGroups: [([[String: Any]], String?)]
        let cleanedPaths = spec.itemsPaths.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        if cleanedPaths.isEmpty {
            guard let rootArray = json as? [[String: Any]] else {
                throw SpeechServiceProfileError.catalogFetchFailed("Catalog response did not contain a JSON array.")
            }
            itemGroups = [(rootArray, nil)]
        } else {
            var collected: [([[String: Any]], String?)] = []
            var matchedAtLeastOneArray = false
            for path in cleanedPaths {
                if let extracted = Self.extractValue(atPath: path, from: json) as? [[String: Any]] {
                    collected.append((extracted, path))
                    matchedAtLeastOneArray = true
                }
            }
            if !matchedAtLeastOneArray {
                if let errMsg = Self.parseErrorMessage(from: data) {
                    throw SpeechServiceProfileError.catalogFetchFailed(
                        Self.redactError(errMsg, apiKey: apiKey, extraSecrets: extraSecrets)
                    )
                } else if let rootArray = json as? [[String: Any]] {
                    collected.append((rootArray, nil))
                } else if cleanedPaths.count == 1 {
                    throw SpeechServiceProfileError.catalogFetchFailed("Catalog response did not contain an array at '\(cleanedPaths[0])'.")
                }
            }
            itemGroups = collected
        }

        var rawItems: [RawCatalogItem] = []
        var seen = Set<String>()
        var totalRawItemsInResponse = 0

        for (groupItems, sourcePath) in itemGroups {
            totalRawItemsInResponse += groupItems.count
            for item in groupItems {
                if let filter = spec.filter, !Self.matchesFilter(filter, item: item) {
                    continue
                }
                guard var id = Self.extractString(atPath: spec.idField, from: item), !id.isEmpty else {
                    continue
                }
                if let prefix = spec.idStripPrefix, !prefix.isEmpty, id.hasPrefix(prefix) {
                    id = String(id.dropFirst(prefix.count))
                }
                id = id.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !id.isEmpty, !seen.contains(id) else { continue }
                seen.insert(id)

                let name = Self.extractString(atPath: spec.nameField, from: item) ?? id
                let explicitCategory = spec.categoryField.flatMap { Self.extractString(atPath: $0, from: item) }
                let category = explicitCategory ?? (cleanedPaths.count > 1 ? sourcePath : nil)
                let languages = spec.languagesField.map { Self.extractStringArray(atPath: $0, from: item) } ?? []
                let description = spec.descriptionField.flatMap { Self.extractString(atPath: $0, from: item) }
                let previewURL = spec.previewURLField.flatMap { Self.extractString(atPath: $0, from: item) }

                rawItems.append(RawCatalogItem(
                    id: id,
                    name: name,
                    category: category,
                    languages: languages,
                    description: description,
                    previewURL: previewURL
                ))
            }
        }

        let nextCursor: String?
        let hasMore: Bool
        switch spec.pagination {
        case .none:
            nextCursor = nil
            hasMore = false
        case .cursor(let nextPath):
            let extractedNext = Self.extractString(atPath: nextPath, from: json)
            if let extractedNext, !extractedNext.isEmpty {
                nextCursor = extractedNext
                hasMore = true
            } else {
                nextCursor = nil
                hasMore = false
            }
        case .pageNumber:
            if totalRawItemsInResponse == 0 {
                nextCursor = nil
                hasMore = false
            } else if let requestedPageSize = Self.extractPageSize(from: url), totalRawItemsInResponse < requestedPageSize {
                nextCursor = nil
                hasMore = false
            } else {
                let nextPage = max(1, page) + 1
                nextCursor = String(nextPage)
                hasMore = true
            }
        }

        return (rawItems, nextCursor, hasMore)
    }

    private static func extractPageSize(from url: URL) -> Int? {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let items = components.queryItems else {
            return nil
        }
        for key in ["page_size", "per_page", "limit"] {
            if let raw = items.first(where: { $0.name == key })?.value,
               let parsed = Int(raw), parsed > 0 {
                return parsed
            }
        }
        return nil
    }

    // MARK: - Helpers

    private enum RequestErrorDomain {
        case asr
        case tts
        case catalog
    }

    private func performData(
        for request: URLRequest,
        apiKey: String?,
        extraSecrets: [String] = [],
        domain: RequestErrorDomain
    ) async throws -> (Data, URLResponse) {
        do {
            return try await session.data(for: request)
        } catch is CancellationError {
            throw CancellationError()
        } catch let urlError as URLError where urlError.code == .cancelled {
            throw CancellationError()
        } catch let nsError as NSError
            where nsError.domain == "Swift.CancellationError"
            || (nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled) {
            throw CancellationError()
        } catch {
            if Task.isCancelled { throw CancellationError() }
            let safeMsg = Self.redactError(error.localizedDescription, apiKey: apiKey, extraSecrets: extraSecrets)
            switch domain {
            case .asr:
                throw VoiceInputError.networkError(safeMsg)
            case .tts:
                throw VoiceOutputError.networkError(safeMsg)
            case .catalog:
                throw SpeechServiceProfileError.catalogFetchFailed(safeMsg)
            }
        }
    }

    private static func resolvedLanguageValue(
        language: LiveVoiceLanguage,
        format: SpeechLanguageFormat?
    ) -> String? {
        switch format ?? .iso639_1 {
        case .iso639_1:
            return language.resolvedISO639_1Code
        case .bcp47:
            return language.resolvedBCP47Code
        }
    }

    private static func buildMultipartBody(
        boundary: String,
        fileField: String,
        audioContentType: String,
        filename: String,
        audioData: Data,
        modelField: String?,
        modelValue: String,
        languageField: String?,
        languageValue: String?,
        extraFields: [String: String]
    ) -> Data {
        var body = Data()

        func appendTextField(name: String, value: String) {
            body.append(Data("--\(boundary)\r\n".utf8))
            body.append(Data("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n".utf8))
            body.append(Data("\(value)\r\n".utf8))
        }

        body.append(Data("--\(boundary)\r\n".utf8))
        body.append(Data("Content-Disposition: form-data; name=\"\(fileField)\"; filename=\"\(filename)\"\r\n".utf8))
        body.append(Data("Content-Type: \(audioContentType)\r\n\r\n".utf8))
        body.append(audioData)
        body.append(Data("\r\n".utf8))

        if let modelField = modelField?.trimmingCharacters(in: .whitespacesAndNewlines),
           !modelField.isEmpty,
           !modelValue.isEmpty {
            appendTextField(name: modelField, value: modelValue)
        }

        if let languageField = languageField?.trimmingCharacters(in: .whitespacesAndNewlines),
           !languageField.isEmpty,
           let languageValue,
           !languageValue.isEmpty {
            appendTextField(name: languageField, value: languageValue)
        }

        for key in extraFields.keys.sorted() {
            if let value = extraFields[key], !value.isEmpty {
                appendTextField(name: key, value: value)
            }
        }

        body.append(Data("--\(boundary)--\r\n".utf8))
        return body
    }

    /// Supports dotted object keys, numeric array indices, and `arrayKey[field=value]` conditional matching (using last(where:)).
    public static func extractValue(atPath path: String, from root: Any) -> Any? {
        let components = path.split(separator: ".", omittingEmptySubsequences: true).map(String.init)
        var current: Any = root
        for token in components {
            if let openBracket = token.firstIndex(of: "["),
               token.hasSuffix("]") {
                let arrayKey = String(token[..<openBracket])
                let conditionStart = token.index(after: openBracket)
                let conditionEnd = token.index(before: token.endIndex)
                let condition = String(token[conditionStart..<conditionEnd])
                let parts = condition.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                guard parts.count == 2 else { return nil }
                let matchField = String(parts[0]).trimmingCharacters(in: .whitespacesAndNewlines)
                let matchValue = String(parts[1]).trimmingCharacters(in: .whitespacesAndNewlines)

                let targetArrayAny: Any?
                if arrayKey.isEmpty {
                    targetArrayAny = current
                } else if let dict = current as? [String: Any] {
                    targetArrayAny = dict[arrayKey]
                } else {
                    return nil
                }
                guard let arr = targetArrayAny as? [Any] else { return nil }
                guard let matched = arr.last(where: { element in
                    guard let elemDict = element as? [String: Any],
                          let fieldVal = elemDict[matchField],
                          let scalar = scalarString(from: fieldVal) else {
                        return false
                    }
                    return scalar == matchValue
                }) else {
                    return nil
                }
                current = matched
            } else if let dict = current as? [String: Any], let next = dict[token] {
                current = next
            } else if let arr = current as? [Any], let index = Int(token), index >= 0, index < arr.count {
                current = arr[index]
            } else {
                return nil
            }
        }
        return current
    }

    public static func extractString(atPath path: String, from root: Any) -> String? {
        guard let value = extractValue(atPath: path, from: root) else { return nil }
        if let str = value as? String {
            let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        if let num = value as? NSNumber {
            guard CFGetTypeID(num) != CFBooleanGetTypeID() else { return nil }
            return num.stringValue
        }
        if let arr = value as? [Any] {
            let parts = arr.compactMap { elem -> String? in
                guard let s = elem as? String else { return nil }
                let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? nil : trimmed
            }
            return parts.isEmpty ? nil : parts.joined(separator: ", ")
        }
        return nil
    }

    public static func extractStringArray(atPath path: String, from root: Any) -> [String] {
        guard let value = extractValue(atPath: path, from: root) else { return [] }
        if let str = value as? String {
            let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? [] : [trimmed]
        }
        if let arr = value as? [Any] {
            return arr.compactMap { elem -> String? in
                guard let s = elem as? String else { return nil }
                let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? nil : trimmed
            }
        }
        return []
    }

    private static func scalarString(from value: Any) -> String? {
        if let str = value as? String {
            return str.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let num = value as? NSNumber {
            if CFGetTypeID(num) == CFBooleanGetTypeID() {
                return num.boolValue ? "true" : "false"
            }
            return num.stringValue
        }
        return nil
    }

    private static func matchesFilter(_ filter: DeclarativeCatalogFilter, item: [String: Any]) -> Bool {
        guard let value = extractValue(atPath: filter.field, from: item) else {
            return false
        }
        let candidates: [String]
        if let arr = value as? [Any] {
            candidates = arr.compactMap { scalarString(from: $0) }
        } else if let scalar = scalarString(from: value) {
            candidates = [scalar]
        } else {
            candidates = []
        }
        guard !candidates.isEmpty else { return false }

        if let eq = filter.equals {
            if !candidates.contains(where: { $0 == eq }) {
                return false
            }
        }
        if let sub = filter.contains {
            if !candidates.contains(where: { $0.localizedCaseInsensitiveContains(sub) }) {
                return false
            }
        }
        if let pattern = filter.regex,
           let regex = try? NSRegularExpression(pattern: pattern, options: []) {
            let matched = candidates.contains { candidate in
                let range = NSRange(location: 0, length: (candidate as NSString).length)
                return regex.firstMatch(in: candidate, range: range) != nil
            }
            if !matched {
                return false
            }
        }
        return true
    }

    private static func validateJSONErrorCheck(
        _ errorCheck: DeclarativeJSONErrorCheck?,
        json: Any,
        apiKey: String?,
        extraSecrets: [String] = [],
        isASR: Bool
    ) throws {
        guard let errorCheck else { return }
        let codeVal = extractValue(atPath: errorCheck.codePath, from: json).flatMap { scalarString(from: $0) }
        guard let codeVal else {
            if errorCheck.requirePresent {
                let extractedMsg = errorCheck.messagePath.flatMap { extractString(atPath: $0, from: json) }
                let message = extractedMsg ?? "Service response missing expected success status at '\(errorCheck.codePath)'."
                let redacted = redactError(message, apiKey: apiKey, extraSecrets: extraSecrets)
                if isASR {
                    throw VoiceInputError.transcriptionFailed(redacted)
                } else {
                    throw VoiceOutputError.synthesisFailed(redacted)
                }
            }
            return
        }
        if errorCheck.successValues.contains(codeVal) {
            return
        }
        let extractedMsg = errorCheck.messagePath.flatMap { extractString(atPath: $0, from: json) }
        let message = extractedMsg ?? "Service returned status code '\(codeVal)'."
        let redacted = redactError(message, apiKey: apiKey, extraSecrets: extraSecrets)
        if isASR {
            throw VoiceInputError.transcriptionFailed(redacted)
        } else {
            throw VoiceOutputError.synthesisFailed(redacted)
        }
    }

    private static func decodeBase64Audio(_ raw: String) -> Data? {
        var cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.hasPrefix("data:"),
           let commaRange = cleaned.range(of: ";base64,") {
            cleaned = String(cleaned[commaRange.upperBound...])
        }
        return Data(base64Encoded: cleaned, options: [.ignoreUnknownCharacters])
    }

    private static func decodeHexData(_ hexString: String) -> Data? {
        let trimmed = hexString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count % 2 == 0 else { return nil }
        var data = Data(capacity: trimmed.count / 2)
        var index = trimmed.startIndex
        while index < trimmed.endIndex {
            let nextIndex = trimmed.index(index, offsetBy: 2)
            guard let byte = UInt8(trimmed[index..<nextIndex], radix: 16) else {
                return nil
            }
            data.append(byte)
            index = nextIndex
        }
        return data
    }

    private static func detectAudioMimeType(_ data: Data) -> String {
        guard data.count >= 4 else { return "audio/wav" }
        let b = [UInt8](data.prefix(4))
        if b == [0x52, 0x49, 0x46, 0x46] { return "audio/wav" }
        if (b[0] == 0x49 && b[1] == 0x44 && b[2] == 0x33) || (b[0] == 0xFF && (b[1] & 0xE0) == 0xE0) {
            return "audio/mpeg"
        }
        if b == [0x66, 0x4C, 0x61, 0x43] { return "audio/flac" }
        if b == [0x4F, 0x67, 0x67, 0x53] { return "audio/ogg" }
        return "audio/wav"
    }

    static func parseErrorMessage(from data: Data) -> String? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        if let errorObj = json["error"] as? [String: Any],
           let msg = errorObj["message"] as? String, !msg.isEmpty {
            return msg
        }
        if let detailObj = json["detail"] as? [String: Any],
           let msg = detailObj["message"] as? String, !msg.isEmpty {
            return msg
        }
        if let baseResp = json["base_resp"] as? [String: Any],
           let msg = baseResp["status_msg"] as? String, !msg.isEmpty {
            return msg
        }
        if let detailStr = json["detail"] as? String, !detailStr.isEmpty {
            return detailStr
        }
        if let errStr = json["error"] as? String, !errStr.isEmpty {
            return errStr
        }
        if let msg = json["message"] as? String, !msg.isEmpty {
            return msg
        }
        return nil
    }

    private static func hasAudioContainerHeader(_ data: Data) -> Bool {
        guard data.count >= 4 else { return false }
        let b = [UInt8](data.prefix(4))
        // RIFF (WAV), ID3 (MP3), fLaC (FLAC), OggS (Ogg), MP3 sync frame (FF FB / FF F3 / FF F2)
        if b == [0x52, 0x49, 0x46, 0x46] { return true }
        if b[0] == 0x49 && b[1] == 0x44 && b[2] == 0x33 { return true }
        if b == [0x66, 0x4C, 0x61, 0x43] { return true }
        if b == [0x4F, 0x67, 0x67, 0x53] { return true }
        if b[0] == 0xFF && (b[1] & 0xE0) == 0xE0 { return true }
        return false
    }

    public static func wrapPCM16WAV(_ pcm: Data, sampleRate: Int) -> Data {
        let channels: UInt16 = 1
        let bitsPerSample: UInt16 = 16
        let byteRate = UInt32(sampleRate) * UInt32(channels) * UInt32(bitsPerSample / 8)
        let blockAlign = channels * (bitsPerSample / 8)
        let dataSize = UInt32(pcm.count)
        var wav = Data(capacity: 44 + pcm.count)
        func le32(_ v: UInt32) { var x = v.littleEndian; wav.append(Data(bytes: &x, count: 4)) }
        func le16(_ v: UInt16) { var x = v.littleEndian; wav.append(Data(bytes: &x, count: 2)) }
        wav.append(Data("RIFF".utf8))
        le32(36 + dataSize)
        wav.append(Data("WAVE".utf8))
        wav.append(Data("fmt ".utf8))
        le32(16)
        le16(1)
        le16(channels)
        le32(UInt32(sampleRate))
        le32(byteRate)
        le16(blockAlign)
        le16(bitsPerSample)
        wav.append(Data("data".utf8))
        le32(dataSize)
        wav.append(pcm)
        return wav
    }
}

private final class SafeAudioDownloadDelegate: NSObject, URLSessionDataDelegate, URLSessionTaskDelegate, @unchecked Sendable {
    private let allowedOriginURL: URL?
    private let attachedAuth: Bool
    private let headersToStrip: [String]
    private let apiKey: String?

    private let lock = NSLock()
    private var continuation: CheckedContinuation<Data, Error>?
    private var collected = Data()
    private var terminalError: Error?
    private var cancelledByCaller = false

    init(allowedOriginURL: URL?, attachedAuth: Bool, headersToStrip: [String], apiKey: String?) {
        self.allowedOriginURL = allowedOriginURL
        self.attachedAuth = attachedAuth
        self.headersToStrip = headersToStrip
        self.apiKey = apiKey
    }

    func start(task: URLSessionDataTask, continuation: CheckedContinuation<Data, Error>) {
        let shouldCancelImmediately: Bool = lock.withLock {
            if cancelledByCaller {
                return true
            }
            self.continuation = continuation
            return false
        }
        if shouldCancelImmediately {
            continuation.resume(throwing: CancellationError())
            return
        }
        task.resume()
    }

    func cancel() {
        lock.withLock {
            cancelledByCaller = true
            if terminalError == nil {
                terminalError = CancellationError()
            }
        }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard let targetURL = request.url, DeclarativeSpeechHTTPClient.isSafeAudioURL(targetURL) else {
            lock.withLock {
                if terminalError == nil {
                    terminalError = VoiceOutputError.invalidAudioResponse("Blocked invalid or insecure redirect URL.")
                }
            }
            completionHandler(nil)
            return
        }
        if attachedAuth,
           let allowedOriginURL,
           !DeclarativeSpeechHTTPClient.isSameOrigin(targetURL, allowedOriginURL) {
            // Cross-origin redirect: strip all auth and custom headers so credentials never leak to third parties.
            var sanitized = request
            for field in headersToStrip {
                sanitized.setValue(nil, forHTTPHeaderField: field)
            }
            completionHandler(sanitized)
            return
        }
        completionHandler(request)
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard let http = response as? HTTPURLResponse else {
            lock.withLock {
                if terminalError == nil {
                    terminalError = VoiceOutputError.synthesisFailed("Invalid HTTP response while downloading audio.")
                }
            }
            completionHandler(.cancel)
            return
        }
        guard (200...299).contains(http.statusCode) else {
            lock.withLock {
                if terminalError == nil {
                    terminalError = VoiceOutputError.synthesisFailed("HTTP \(http.statusCode) while downloading audio.")
                }
            }
            completionHandler(.cancel)
            return
        }
        if http.expectedContentLength > VoiceOutputDefaults.maxSegmentBytes {
            lock.withLock {
                if terminalError == nil {
                    terminalError = VoiceOutputError.audioTooLarge(http.expectedContentLength)
                }
            }
            completionHandler(.cancel)
            return
        }
        let contentType = (http.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()
        if contentType.contains("json") || contentType.contains("text/html") {
            lock.withLock {
                if terminalError == nil {
                    terminalError = VoiceOutputError.invalidAudioResponse("Audio download URL returned non-audio content (\(contentType)).")
                }
            }
            completionHandler(.cancel)
            return
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let exceeded: Bool = lock.withLock {
            guard terminalError == nil else { return false }
            collected.append(data)
            if Int64(collected.count) > VoiceOutputDefaults.maxSegmentBytes {
                terminalError = VoiceOutputError.audioTooLarge(Int64(collected.count))
                return true
            }
            return false
        }
        if exceeded {
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let (cont, storedError, dataSnapshot): (CheckedContinuation<Data, Error>?, Error?, Data) = lock.withLock {
            let c = continuation
            continuation = nil
            return (c, terminalError, collected)
        }
        guard let cont else { return }
        if let storedError {
            cont.resume(throwing: storedError)
            return
        }
        if let error {
            let nsErr = error as NSError
            if error is CancellationError
                || (nsErr.domain == NSURLErrorDomain && nsErr.code == NSURLErrorCancelled) {
                cont.resume(throwing: CancellationError())
            } else {
                cont.resume(throwing: VoiceOutputError.networkError(DeclarativeSpeechHTTPClient.redactError(error.localizedDescription, apiKey: apiKey)))
            }
            return
        }
        guard !dataSnapshot.isEmpty else {
            cont.resume(throwing: VoiceOutputError.invalidAudioResponse("Audio download URL returned empty payload."))
            return
        }
        cont.resume(returning: dataSnapshot)
    }
}
