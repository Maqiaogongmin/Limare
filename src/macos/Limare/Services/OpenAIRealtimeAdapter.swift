import Foundation

public enum OpenAIRealtimeAdapter {
    public static let defaultVoice = "marin"

    public static func defaultVoice(for protocolKind: LiveVoiceProtocol) -> String {
        switch protocolKind {
        case .xAIRealtime:
            return "ara"
        case .qwenOmniRealtime:
            return "Cherry"
        default:
            return defaultVoice
        }
    }

    final class InputTranscriptionDeduplicator: @unchecked Sendable {
        private let lock = NSLock()
        private var seenDeltaItemIDs: Set<String> = []

        func recordDelta(itemID: String?) {
            guard let itemID, !itemID.isEmpty else { return }
            lock.withLock {
                if seenDeltaItemIDs.count > 128 {
                    seenDeltaItemIDs.removeAll(keepingCapacity: true)
                }
                seenDeltaItemIDs.insert(itemID)
            }
        }

        func consumeCompletedShouldEmit(itemID: String?) -> Bool {
            guard let itemID, !itemID.isEmpty else { return true }
            return lock.withLock {
                if seenDeltaItemIDs.remove(itemID) != nil {
                    return false
                }
                return true
            }
        }
    }

    public static func webSocketURL(
        for provider: ProviderConfiguration,
        modelID: String,
        protocolKind: LiveVoiceProtocol = .openAIRealtime
    ) throws -> URL {
        guard provider.protocolAdapter == .responses || provider.protocolAdapter == .chatCompletions else {
            throw LiveVoiceError.unsupportedProtocol(
                "Protocol '\(provider.protocolAdapter.rawValue)' does not support \(protocolKind.displayName) sessions."
            )
        }
        guard provider.authenticationMode != .oauth else {
            throw LiveVoiceError.oauthNotSupported(protocolKind.displayName)
        }
        if provider.baseURL.lowercased().contains("generativelanguage.googleapis.com") {
            throw LiveVoiceError.unsupportedProtocol("Google Gemini endpoints do not support \(protocolKind.displayName) sessions.")
        }

        let trimmedBase = provider.baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedBase.isEmpty,
              let parsedBase = URLComponents(string: trimmedBase),
              let originalScheme = parsedBase.scheme?.lowercased(),
              parsedBase.host != nil else {
            throw LiveVoiceError.invalidEndpoint("Invalid \(protocolKind.displayName) endpoint URL.")
        }
        guard ["https", "http", "wss", "ws"].contains(originalScheme) else {
            throw LiveVoiceError.invalidEndpoint("Unsupported URL scheme for \(protocolKind.displayName) WebSocket.")
        }

        var components: URLComponents
        var trimmedPath = parsedBase.percentEncodedPath
        while trimmedPath.count > 1, trimmedPath.hasSuffix("/") {
            trimmedPath.removeLast()
        }

        if protocolKind == .qwenOmniRealtime {
            components = parsedBase
            if trimmedPath.lowercased().hasSuffix("/realtime") {
                components.percentEncodedPath = trimmedPath
            } else {
                components.percentEncodedPath = "/api-ws/v1/realtime"
            }
        } else if trimmedPath.lowercased().hasSuffix("/realtime") {
            components = parsedBase
            components.percentEncodedPath = trimmedPath
        } else {
            var httpSeed = parsedBase
            if originalScheme == "wss" {
                httpSeed.scheme = "https"
            } else if originalScheme == "ws" {
                httpSeed.scheme = "http"
            }
            guard let seedURLString = httpSeed.url?.absoluteString else {
                throw LiveVoiceError.invalidEndpoint("Invalid \(protocolKind.displayName) endpoint URL.")
            }
            let httpURL = try EndpointBuilder.endpoint(
                baseURL: seedURLString,
                appendV1Suffix: provider.appendV1Suffix,
                endpoint: "realtime"
            )
            guard let built = URLComponents(url: httpURL, resolvingAgainstBaseURL: false) else {
                throw LiveVoiceError.invalidEndpoint("Invalid \(protocolKind.displayName) endpoint URL.")
            }
            components = built
        }

        switch originalScheme {
        case "https", "wss": components.scheme = "wss"
        case "http", "ws": components.scheme = "ws"
        default:
            throw LiveVoiceError.invalidEndpoint("Unsupported URL scheme for \(protocolKind.displayName) WebSocket.")
        }

        let bareModel = LiveVoiceRouting.bareModelID(modelID)
        var queryItems = components.queryItems ?? []
        queryItems.removeAll { $0.name == "model" }
        queryItems.append(URLQueryItem(name: "model", value: bareModel))
        components.queryItems = queryItems

        guard let wsURL = components.url else {
            throw LiveVoiceError.invalidEndpoint("Failed to construct \(protocolKind.displayName) WebSocket URL.")
        }
        return wsURL
    }

    public static func makeWebSocketRequest(
        provider: ProviderConfiguration,
        apiKey: String?,
        modelID: String,
        protocolKind: LiveVoiceProtocol = .openAIRealtime
    ) throws -> URLRequest {
        if provider.authenticationMode != .none {
            let trimmed = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !trimmed.isEmpty else {
                throw LiveVoiceError.missingAPIKey
            }
        }
        let wsURL = try webSocketURL(for: provider, modelID: modelID, protocolKind: protocolKind)
        var request = URLRequest(url: wsURL)
        ProviderRequestConfigurator.configureHeaders(
            request: &request,
            provider: provider,
            apiKey: apiKey,
            isChat: false
        )
        // OpenAI Realtime GA rejects the legacy OpenAI-Beta header with beta_api_shape_disabled.
        request.setValue(nil, forHTTPHeaderField: "OpenAI-Beta")
        return request
    }

    public static func encodeSessionUpdate(
        config: LiveVoiceSessionConfig,
        protocolKind: LiveVoiceProtocol = .openAIRealtime,
        eventID: String = "evt_\(UUID().uuidString.prefix(8))"
    ) throws -> String {
        let fallbackVoice = defaultVoice(for: protocolKind)
        let voice = (config.voice?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? fallbackVoice

        let sessionObj: [String: Any]
        switch protocolKind {
        case .xAIRealtime:
            var obj: [String: Any] = [
                "voice": voice,
                "turn_detection": ["type": "server_vad"],
                "audio": [
                    "input": [
                        "format": [
                            "type": "audio/pcm",
                            "rate": 24_000,
                        ],
                    ],
                    "output": [
                        "format": [
                            "type": "audio/pcm",
                            "rate": 24_000,
                        ],
                    ],
                ],
            ]
            if let instructions = config.instructions, !instructions.isEmpty {
                obj["instructions"] = instructions
            }
            if !config.tools.isEmpty {
                obj["tools"] = config.tools.map { tool -> [String: Any] in
                    var def: [String: Any] = [
                        "type": "function",
                        "name": tool.name,
                        "description": tool.description,
                    ]
                    if let paramsData = tool.parametersJSON,
                       let paramsObj = try? JSONSerialization.jsonObject(with: paramsData) {
                        def["parameters"] = paramsObj
                    }
                    return def
                }
            }
            sessionObj = obj

        case .qwenOmniRealtime:
            var obj: [String: Any] = [
                "modalities": ["text", "audio"],
                "voice": voice,
                "input_audio_format": "pcm",
                "output_audio_format": "pcm",
                "turn_detection": [
                    "type": "server_vad",
                    "threshold": 0.5,
                    "silence_duration_ms": 800,
                ],
            ]
            if let instructions = config.instructions, !instructions.isEmpty {
                obj["instructions"] = instructions
            }
            if !config.tools.isEmpty {
                obj["enable_search"] = false
                obj["tools"] = config.tools.map { tool -> [String: Any] in
                    var fn: [String: Any] = [
                        "name": tool.name,
                        "description": tool.description,
                    ]
                    if let paramsData = tool.parametersJSON,
                       let paramsObj = try? JSONSerialization.jsonObject(with: paramsData) {
                        fn["parameters"] = paramsObj
                    }
                    return [
                        "type": "function",
                        "function": fn,
                    ]
                }
            }
            sessionObj = obj

        case .openAIRealtime, .openAIGPTLive, .geminiLive:
            var inputAudio: [String: Any] = [
                "format": [
                    "type": "audio/pcm",
                    "rate": 24_000,
                ],
            ]
            if config.enableInputTranscription {
                var transcription: [String: Any] = [
                    "model": "gpt-4o-mini-transcribe",
                ]
                if let lang = config.languageCode?.trimmingCharacters(in: .whitespacesAndNewlines), !lang.isEmpty {
                    let iso = lang.split(whereSeparator: { $0 == "-" || $0 == "_" }).first.map { String($0).lowercased() } ?? lang.lowercased()
                    if !iso.isEmpty {
                        transcription["language"] = iso
                    }
                }
                inputAudio["transcription"] = transcription
            }

            var obj: [String: Any] = [
                "type": "realtime",
                "audio": [
                    "input": inputAudio,
                    "output": [
                        "format": [
                            "type": "audio/pcm",
                            "rate": 24_000,
                        ],
                        "voice": voice,
                    ],
                ],
            ]

            if let instructions = config.instructions, !instructions.isEmpty {
                obj["instructions"] = instructions
            }

            if !config.tools.isEmpty {
                obj["tools"] = config.tools.map { tool -> [String: Any] in
                    var def: [String: Any] = [
                        "type": "function",
                        "name": tool.name,
                        "description": tool.description,
                    ]
                    if let paramsData = tool.parametersJSON,
                       let paramsObj = try? JSONSerialization.jsonObject(with: paramsData) {
                        def["parameters"] = paramsObj
                    }
                    return def
                }
            }
            sessionObj = obj
        }

        let payload: [String: Any] = [
            "type": "session.update",
            "event_id": eventID,
            "session": sessionObj,
        ]
        return try LiveVoiceTransportHelpers.encodeJSONObject(payload, context: "\(protocolKind.displayName) session.update")
    }

    public static func encodeCommand(_ command: LiveVoiceClientCommand) throws -> [String] {
        switch command {
        case .sendPCM16Audio(let data):
            let payload: [String: Any] = [
                "type": "input_audio_buffer.append",
                "audio": data.base64EncodedString(),
            ]
            return [try LiveVoiceTransportHelpers.encodeJSONObject(payload, context: "input_audio_buffer.append")]

        case .setMuted:
            return []

        case .truncateOutputAudio(let itemID, let contentIndex, let audioEndMs):
            let payload: [String: Any] = [
                "type": "conversation.item.truncate",
                "item_id": itemID,
                "content_index": max(0, contentIndex),
                "audio_end_ms": max(0, audioEndMs),
            ]
            return [try LiveVoiceTransportHelpers.encodeJSONObject(payload, context: "conversation.item.truncate")]

        case .cancelActiveResponse:
            return [try LiveVoiceTransportHelpers.encodeJSONObject(["type": "response.cancel"], context: "response.cancel")]

        case .sendText(let text):
            let createItem: [String: Any] = [
                "type": "conversation.item.create",
                "item": [
                    "type": "message",
                    "role": "user",
                    "content": [
                        ["type": "input_text", "text": text],
                    ],
                ],
            ]
            let createResponse: [String: Any] = ["type": "response.create"]
            return [
                try LiveVoiceTransportHelpers.encodeJSONObject(createItem, context: "conversation.item.create"),
                try LiveVoiceTransportHelpers.encodeJSONObject(createResponse, context: "response.create"),
            ]

        case .sendToolResult(let callID, _, let outputJSON):
            let createItem: [String: Any] = [
                "type": "conversation.item.create",
                "item": [
                    "type": "function_call_output",
                    "call_id": callID,
                    "output": outputJSON,
                ],
            ]
            let createResponse: [String: Any] = ["type": "response.create"]
            return [
                try LiveVoiceTransportHelpers.encodeJSONObject(createItem, context: "function_call_output"),
                try LiveVoiceTransportHelpers.encodeJSONObject(createResponse, context: "response.create"),
            ]

        case .sendDelegationCommentary:
            return []
        }
    }

    public static func decodeEvents(
        from jsonString: String,
        protocolKind: LiveVoiceProtocol = .openAIRealtime
    ) -> [LiveVoiceServerEvent] {
        decodeEvents(from: jsonString, protocolKind: protocolKind, deduplicator: nil)
    }

    static func decodeEvents(
        from jsonString: String,
        protocolKind: LiveVoiceProtocol = .openAIRealtime,
        deduplicator: InputTranscriptionDeduplicator?
    ) -> [LiveVoiceServerEvent] {
        guard let data = jsonString.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = root["type"] as? String else {
            return [.unknown(type: "invalid_json", rawJSON: jsonString)]
        }

        switch type {
        case "session.updated":
            let session = root["session"] as? [String: Any] ?? [:]
            let id = (session["id"] as? String) ?? ""
            let expiresAt = session["expires_at"] as? Int
            return [
                .sessionReady(
                    LiveVoiceSessionInfo(
                        id: id,
                        protocolKind: protocolKind,
                        audioSpec: protocolKind.audioSpec,
                        expiresAt: expiresAt,
                        status: "active"
                    )
                ),
            ]

        case "response.output_audio.delta", "response.audio.delta":
            let b64 = (root["delta"] as? String) ?? ""
            let decoded = Data(base64Encoded: b64, options: [.ignoreUnknownCharacters]) ?? Data()
            let itemID = root["item_id"] as? String
            return [.outputAudioDelta(itemID: itemID, data: decoded)]

        case "response.output_audio_transcript.delta", "response.audio_transcript.delta":
            let delta = (root["delta"] as? String) ?? ""
            return [.outputTranscriptDelta(delta)]

        case "conversation.item.input_audio_transcription.delta":
            deduplicator?.recordDelta(itemID: root["item_id"] as? String)
            let delta = (root["delta"] as? String) ?? ""
            return [.inputTranscriptDelta(delta)]

        case "conversation.item.input_audio_transcription.completed":
            let itemID = root["item_id"] as? String
            guard deduplicator?.consumeCompletedShouldEmit(itemID: itemID) ?? true else {
                return [.unknown(type: type, rawJSON: jsonString)]
            }
            let transcript = (root["transcript"] as? String) ?? ""
            guard !transcript.isEmpty else {
                return [.unknown(type: type, rawJSON: jsonString)]
            }
            return [.inputTranscriptDelta(transcript)]

        case "input_audio_buffer.speech_started":
            return [.interrupted]

        case "response.done":
            guard let response = root["response"] as? [String: Any],
                  let status = response["status"] as? String else {
                return [.unknown(type: type, rawJSON: jsonString)]
            }
            if status == "failed" {
                let details = response["status_details"] as? [String: Any]
                let errObj = details?["error"] as? [String: Any]
                let code = errObj?["code"] as? String
                let message = (errObj?["message"] as? String) ?? "\(protocolKind.displayName) response failed"
                return [.error(code: code, message: message)]
            }
            // Only extract function_call items from successfully completed responses;
            // cancelled responses (after barge-in) may still have emitted function_call_arguments.done earlier.
            guard status == "completed" else {
                return [.unknown(type: type, rawJSON: jsonString)]
            }
            let outputItems = (response["output"] as? [[String: Any]]) ?? []
            let toolEvents = outputItems.compactMap { item -> LiveVoiceServerEvent? in
                guard (item["type"] as? String) == "function_call" else { return nil }
                let nestedFunction = item["function"] as? [String: Any]
                let callID = (item["call_id"] as? String) ?? (item["id"] as? String) ?? ""
                let name = (item["name"] as? String) ?? (nestedFunction?["name"] as? String) ?? ""
                let rawArguments = item["arguments"] ?? nestedFunction?["arguments"]
                let arguments: String
                if let argString = rawArguments as? String {
                    arguments = argString
                } else if let argObject = rawArguments,
                          JSONSerialization.isValidJSONObject(argObject),
                          let argData = try? JSONSerialization.data(withJSONObject: argObject, options: []),
                          let encoded = String(data: argData, encoding: .utf8) {
                    arguments = encoded
                } else {
                    arguments = "{}"
                }
                return .toolCallCompleted(callID: callID, name: name, argumentsJSON: arguments, rawJSON: jsonString)
            }
            return toolEvents + [.turnCompleted]

        case "error":
            let errObj = root["error"] as? [String: Any]
            let code = (errObj?["code"] as? String) ?? (root["code"] as? String)
            let message = (errObj?["message"] as? String) ?? (root["message"] as? String) ?? "Unknown \(protocolKind.displayName) error"
            return [.error(code: code, message: message)]

        default:
            return [.unknown(type: type, rawJSON: jsonString)]
        }
    }

    static func startSession(
        protocolKind: LiveVoiceProtocol = .openAIRealtime,
        provider: ProviderConfiguration,
        apiKey: String?,
        config: LiveVoiceSessionConfig,
        timeoutSeconds: Int,
        transportFactory: LiveVoiceClient.TransportFactory,
        sleeper: @escaping LiveVoiceClient.Sleeper
    ) async throws -> any LiveVoiceSession {
        let request = try makeWebSocketRequest(
            provider: provider,
            apiKey: apiKey,
            modelID: config.model,
            protocolKind: protocolKind
        )
        let transport = try transportFactory(request)
        let secrets = LiveVoiceTransportHelpers.secretsList(provider: provider, apiKey: apiKey)

        do {
            let info = try await LiveVoiceTransportHelpers.withTimeout(seconds: timeoutSeconds, sleeper: sleeper) {
                var createdSessionID: String?
                var sentSessionUpdate = false

                while true {
                    try Task.checkCancellation()
                    let raw = try await transport.receiveText()
                    guard let data = raw.data(using: .utf8),
                          let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                          let type = root["type"] as? String else {
                        continue
                    }

                    switch type {
                    case "session.created":
                        if let sess = root["session"] as? [String: Any] {
                            createdSessionID = sess["id"] as? String
                        }
                        if !sentSessionUpdate {
                            let updatePayload = try encodeSessionUpdate(config: config, protocolKind: protocolKind)
                            try await transport.sendText(updatePayload)
                            sentSessionUpdate = true
                        }
                    case "session.updated":
                        let sess = root["session"] as? [String: Any] ?? [:]
                        let id = (sess["id"] as? String) ?? createdSessionID ?? ""
                        let expiresAt = sess["expires_at"] as? Int
                        return LiveVoiceSessionInfo(
                            id: id,
                            protocolKind: protocolKind,
                            audioSpec: protocolKind.audioSpec,
                            expiresAt: expiresAt,
                            status: "active"
                        )
                    case "error":
                        let errObj = root["error"] as? [String: Any]
                        let code = (errObj?["code"] as? String) ?? (root["code"] as? String)
                        let message = (errObj?["message"] as? String) ?? (root["message"] as? String) ?? "Unknown \(protocolKind.displayName) error"
                        throw LiveVoiceError.serverError(
                            code: code,
                            message: SecretMasker.redact(message, secrets: secrets)
                        )
                    default:
                        continue
                    }
                }
            }

            let deduplicator = InputTranscriptionDeduplicator()
            return TransportLiveVoiceSession(
                sessionInfo: info,
                transport: transport,
                encodeCommand: { try encodeCommand($0) },
                decodeEvents: { decodeEvents(from: $0, protocolKind: protocolKind, deduplicator: deduplicator) }
            )
        } catch {
            transport.close()
            throw LiveVoiceTransportHelpers.redactedError(error, provider: provider, apiKey: apiKey)
        }
    }
}
