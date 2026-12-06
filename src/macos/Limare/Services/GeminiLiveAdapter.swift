import Foundation

public enum GeminiLiveAdapter {
    public static let defaultVoice = "Aoede"
    public static let bidiWebSocketPath = "/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent"

    public static func webSocketURL(for provider: ProviderConfiguration) throws -> URL {
        guard provider.protocolAdapter == .geminiNative else {
            throw LiveVoiceError.unsupportedProtocol("Gemini Live API requires Gemini Native protocol.")
        }
        guard provider.authenticationMode != .oauth else {
            throw LiveVoiceError.oauthNotSupported("Gemini Live")
        }

        let trimmed = provider.baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              var components = URLComponents(string: trimmed),
              let host = components.host, !host.isEmpty else {
            throw LiveVoiceError.invalidEndpoint("Invalid Gemini Live endpoint URL.")
        }

        switch components.scheme?.lowercased() {
        case "https": components.scheme = "wss"
        case "http": components.scheme = "ws"
        case "wss", "ws": break
        default:
            throw LiveVoiceError.invalidEndpoint("Unsupported URL scheme for Gemini Live WebSocket.")
        }

        components.percentEncodedPath = bidiWebSocketPath
        // Never leak credentials in WebSocket query parameters; auth uses x-goog-api-key header.
        components.query = nil
        components.fragment = nil

        guard let wsURL = components.url else {
            throw LiveVoiceError.invalidEndpoint("Failed to construct Gemini Live WebSocket URL.")
        }
        return wsURL
    }

    public static func makeWebSocketRequest(
        provider: ProviderConfiguration,
        apiKey: String?
    ) throws -> URLRequest {
        if provider.authenticationMode != .none {
            let trimmed = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !trimmed.isEmpty else {
                throw LiveVoiceError.missingAPIKey
            }
        }
        let wsURL = try webSocketURL(for: provider)
        var request = URLRequest(url: wsURL)
        ProviderRequestConfigurator.configureHeaders(
            request: &request,
            provider: provider,
            apiKey: apiKey,
            isChat: false
        )
        return request
    }

    public static func encodeSetupPayload(config: LiveVoiceSessionConfig) throws -> String {
        let rawBare = LiveVoiceRouting.bareModelID(config.model)
        let modelPath = rawBare.hasPrefix("models/") ? rawBare : "models/\(rawBare)"
        let voice = (config.voice?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? defaultVoice

        var speechConfig: [String: Any] = [
            "voiceConfig": [
                "prebuiltVoiceConfig": [
                    "voiceName": voice,
                ],
            ],
        ]
        if let lang = config.languageCode?.trimmingCharacters(in: .whitespacesAndNewlines), !lang.isEmpty {
            speechConfig["languageCode"] = lang
        }

        var setup: [String: Any] = [
            "model": modelPath,
            "generationConfig": [
                "responseModalities": ["AUDIO"],
                "speechConfig": speechConfig,
            ],
            "contextWindowCompression": [
                "slidingWindow": [:] as [String: Any],
            ],
        ]

        if let instructions = config.instructions, !instructions.isEmpty {
            setup["systemInstruction"] = [
                "parts": [["text": instructions]],
            ]
        }

        if config.enableInputTranscription {
            setup["inputAudioTranscription"] = [:] as [String: Any]
            setup["outputAudioTranscription"] = [:] as [String: Any]
        }

        if let handle = config.resumptionHandle, !handle.isEmpty {
            setup["sessionResumption"] = ["handle": handle]
        } else {
            setup["sessionResumption"] = [:] as [String: Any]
        }

        if !config.tools.isEmpty {
            let declarations: [[String: Any]] = config.tools.map { tool in
                var decl: [String: Any] = [
                    "name": tool.name,
                    "description": tool.description,
                ]
                if let paramsData = tool.parametersJSON,
                   let paramsObj = try? JSONSerialization.jsonObject(with: paramsData) {
                    decl["parameters"] = paramsObj
                }
                if tool.nonBlocking {
                    decl["behavior"] = "NON_BLOCKING"
                }
                return decl
            }
            setup["tools"] = [["functionDeclarations": declarations]]
        }

        return try LiveVoiceTransportHelpers.encodeJSONObject(["setup": setup], context: "Gemini Live setup")
    }

    public static func encodeCommand(_ command: LiveVoiceClientCommand) throws -> [String] {
        switch command {
        case .sendPCM16Audio(let data):
            let payload: [String: Any] = [
                "realtimeInput": [
                    "audio": [
                        "mimeType": "audio/pcm;rate=16000",
                        "data": data.base64EncodedString(),
                    ],
                ],
            ]
            return [try LiveVoiceTransportHelpers.encodeJSONObject(payload, context: "Gemini realtimeInput.audio")]

        case .setMuted(let muted):
            guard muted else { return [] }
            let payload: [String: Any] = [
                "realtimeInput": [
                    "audioStreamEnd": true,
                ],
            ]
            return [try LiveVoiceTransportHelpers.encodeJSONObject(payload, context: "Gemini realtimeInput.audioStreamEnd")]

        case .sendText(let text):
            let payload: [String: Any] = [
                "clientContent": [
                    "turns": [
                        [
                            "role": "user",
                            "parts": [["text": text]],
                        ],
                    ],
                    "turnComplete": true,
                ],
            ]
            return [try LiveVoiceTransportHelpers.encodeJSONObject(payload, context: "Gemini clientContent")]

        case .sendToolResult(let callID, let name, let outputJSON):
            let responseBody: Any
            if let data = outputJSON.data(using: .utf8),
               let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                responseBody = parsed
            } else {
                responseBody = ["result": outputJSON]
            }
            let payload: [String: Any] = [
                "toolResponse": [
                    "functionResponses": [
                        [
                            "id": callID,
                            "name": name,
                            "response": responseBody,
                            "scheduling": "WHEN_IDLE",
                        ],
                    ],
                ],
            ]
            return [try LiveVoiceTransportHelpers.encodeJSONObject(payload, context: "Gemini toolResponse")]

        case .truncateOutputAudio, .cancelActiveResponse, .sendDelegationCommentary:
            return []
        }
    }

    public static func decodeEvents(from jsonString: String) -> [LiveVoiceServerEvent] {
        guard let data = jsonString.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return [.unknown(type: "invalid_json", rawJSON: jsonString)]
        }

        if let errObj = root["error"] as? [String: Any] {
            let code = (errObj["status"] as? String)
                ?? (errObj["code"] as? Int).map(String.init)
                ?? (errObj["code"] as? String)
            let message = (errObj["message"] as? String) ?? "Unknown Gemini Live server error"
            return [.error(code: code, message: message)]
        }

        var decoded: [LiveVoiceServerEvent] = []

        if root["setupComplete"] != nil {
            let sessionInfo = LiveVoiceSessionInfo(
                id: "gemini-live",
                protocolKind: .geminiLive,
                audioSpec: LiveVoiceProtocol.geminiLive.audioSpec,
                expiresAt: nil,
                status: "active"
            )
            decoded.append(.sessionReady(sessionInfo))
        }

        if let serverContent = root["serverContent"] as? [String: Any] {
            if serverContent["interrupted"] as? Bool == true {
                decoded.append(.interrupted)
            }
            if let inputTrans = serverContent["inputTranscription"] as? [String: Any],
               let text = inputTrans["text"] as? String, !text.isEmpty {
                decoded.append(.inputTranscriptDelta(text))
            }
            if let outputTrans = serverContent["outputTranscription"] as? [String: Any],
               let text = outputTrans["text"] as? String, !text.isEmpty {
                decoded.append(.outputTranscriptDelta(text))
            }
            if let modelTurn = serverContent["modelTurn"] as? [String: Any],
               let parts = modelTurn["parts"] as? [[String: Any]] {
                for part in parts {
                    if let inline = part["inlineData"] as? [String: Any],
                       let mime = inline["mimeType"] as? String,
                       mime.lowercased().hasPrefix("audio/pcm"),
                       let b64 = inline["data"] as? String,
                       let audioData = Data(base64Encoded: b64, options: [.ignoreUnknownCharacters]),
                       !audioData.isEmpty {
                        decoded.append(.outputAudioDelta(itemID: nil, data: audioData))
                    }
                }
            }
            if serverContent["turnComplete"] as? Bool == true {
                decoded.append(.turnCompleted)
            }
        }

        if let toolCall = root["toolCall"] as? [String: Any],
           let calls = toolCall["functionCalls"] as? [[String: Any]] {
            for call in calls {
                let id = (call["id"] as? String) ?? ""
                let name = (call["name"] as? String) ?? ""
                let argsJSON: String
                if let args = call["args"],
                   JSONSerialization.isValidJSONObject(args),
                   let argsData = try? JSONSerialization.data(withJSONObject: args, options: []) {
                    argsJSON = String(data: argsData, encoding: .utf8) ?? "{}"
                } else {
                    argsJSON = "{}"
                }
                decoded.append(.toolCallCompleted(callID: id, name: name, argumentsJSON: argsJSON, rawJSON: jsonString))
            }
        }

        if let cancellation = root["toolCallCancellation"] as? [String: Any],
           let ids = cancellation["ids"] as? [String], !ids.isEmpty {
            decoded.append(.toolCallsCancelled(ids))
        }

        if let resumption = root["sessionResumptionUpdate"] as? [String: Any] {
            let resumable = (resumption["resumable"] as? Bool) ?? false
            let newHandle = resumption["newHandle"] as? String
            decoded.append(.resumptionUpdated(resumable: resumable, newHandle: newHandle))
        }

        if let goAway = root["goAway"] as? [String: Any] {
            let timeLeft = goAway["timeLeft"] as? String
            decoded.append(.goAway(timeLeft: timeLeft))
        }

        if decoded.isEmpty {
            let typeKey = root.keys.sorted().first ?? "unknown"
            return [.unknown(type: typeKey, rawJSON: jsonString)]
        }
        return decoded
    }

    static func startSession(
        provider: ProviderConfiguration,
        apiKey: String?,
        config: LiveVoiceSessionConfig,
        timeoutSeconds: Int,
        transportFactory: LiveVoiceClient.TransportFactory,
        sleeper: @escaping LiveVoiceClient.Sleeper
    ) async throws -> any LiveVoiceSession {
        let request = try makeWebSocketRequest(provider: provider, apiKey: apiKey)
        let transport = try transportFactory(request)
        let secrets = LiveVoiceTransportHelpers.secretsList(provider: provider, apiKey: apiKey)

        do {
            let setupPayload = try encodeSetupPayload(config: config)
            try await transport.sendText(setupPayload)

            let info = try await LiveVoiceTransportHelpers.withTimeout(seconds: timeoutSeconds, sleeper: sleeper) {
                while true {
                    try Task.checkCancellation()
                    let raw = try await transport.receiveText()
                    for event in decodeEvents(from: raw) {
                        switch event {
                        case .sessionReady(let info):
                            return info
                        case .error(let code, let message):
                            throw LiveVoiceError.serverError(
                                code: code,
                                message: SecretMasker.redact(message, secrets: secrets)
                            )
                        default:
                            continue
                        }
                    }
                }
            }

            return TransportLiveVoiceSession(
                sessionInfo: info,
                transport: transport,
                encodeCommand: { try encodeCommand($0) },
                decodeEvents: { decodeEvents(from: $0) }
            )
        } catch {
            transport.close()
            throw LiveVoiceTransportHelpers.redactedError(error, provider: provider, apiKey: apiKey)
        }
    }
}
