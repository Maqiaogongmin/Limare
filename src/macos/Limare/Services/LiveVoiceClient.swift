import Foundation

public enum LiveVoiceProtocol: String, Codable, CaseIterable, Equatable, Sendable {
    case openAIGPTLive
    case geminiLive
    case openAIRealtime
    case xAIRealtime
    case qwenOmniRealtime

    public static var allCases: [LiveVoiceProtocol] {
        [.geminiLive, .openAIRealtime, .openAIGPTLive, .xAIRealtime, .qwenOmniRealtime]
    }

    public var isRealtimeDialect: Bool {
        switch self {
        case .openAIRealtime, .xAIRealtime, .qwenOmniRealtime:
            return true
        case .openAIGPTLive, .geminiLive:
            return false
        }
    }

    public var emitsTurnCompleted: Bool {
        switch self {
        case .geminiLive, .openAIRealtime, .xAIRealtime, .qwenOmniRealtime:
            return true
        case .openAIGPTLive:
            return false
        }
    }

    public var supportsSessionResumption: Bool {
        switch self {
        case .geminiLive:
            return true
        case .openAIGPTLive, .openAIRealtime, .xAIRealtime, .qwenOmniRealtime:
            return false
        }
    }

    public var supportsOutputTruncation: Bool {
        switch self {
        case .openAIRealtime, .xAIRealtime:
            return true
        case .openAIGPTLive, .geminiLive, .qwenOmniRealtime:
            return false
        }
    }

    public var appendsV1Suffix: Bool {
        switch self {
        case .openAIGPTLive, .geminiLive, .openAIRealtime, .xAIRealtime:
            return true
        case .qwenOmniRealtime:
            return false
        }
    }

    public var usesDelegationCommentary: Bool {
        switch self {
        case .openAIGPTLive:
            return true
        case .geminiLive, .openAIRealtime, .xAIRealtime, .qwenOmniRealtime:
            return false
        }
    }

    public var displayName: String {
        switch self {
        case .openAIGPTLive:
            return "GPT-Live"
        case .geminiLive:
            return "Gemini Live"
        case .openAIRealtime:
            return "OpenAI Realtime"
        case .xAIRealtime:
            return "xAI Grok Voice"
        case .qwenOmniRealtime:
            return "Qwen Omni Realtime"
        }
    }

    public var audioSpec: LiveVoiceAudioSpec {
        switch self {
        case .geminiLive, .qwenOmniRealtime:
            return LiveVoiceAudioSpec(inputSampleRate: 16_000, outputSampleRate: 24_000)
        case .openAIGPTLive, .openAIRealtime, .xAIRealtime:
            return LiveVoiceAudioSpec(inputSampleRate: 24_000, outputSampleRate: 24_000)
        }
    }

    public var requiredProviderFormat: ProviderAPIFormat {
        switch self {
        case .geminiLive:
            return .geminiNative
        case .openAIRealtime, .openAIGPTLive, .xAIRealtime, .qwenOmniRealtime:
            return .responses
        }
    }

    public var defaultBaseURL: String {
        switch self {
        case .geminiLive:
            return "https://generativelanguage.googleapis.com"
        case .openAIRealtime, .openAIGPTLive:
            return "https://api.openai.com"
        case .xAIRealtime:
            return "https://api.x.ai"
        case .qwenOmniRealtime:
            return "https://dashscope.aliyuncs.com"
        }
    }

    public var defaultVoice: String {
        switch self {
        case .geminiLive:
            return GeminiLiveAdapter.defaultVoice
        case .openAIRealtime:
            return OpenAIRealtimeAdapter.defaultVoice
        case .openAIGPTLive:
            return "marin"
        case .xAIRealtime:
            return OpenAIRealtimeAdapter.defaultVoice(for: .xAIRealtime)
        case .qwenOmniRealtime:
            return OpenAIRealtimeAdapter.defaultVoice(for: .qwenOmniRealtime)
        }
    }

    public var protocolSummary: String {
        switch self {
        case .geminiLive:
            return String(localized: "Gemini BidiGenerateContent WebSocket · 16 kHz in / 24 kHz out · API Key (x-goog-api-key)")
        case .openAIRealtime:
            return String(localized: "OpenAI /v1/realtime WebSocket · 24 kHz PCM16 · Bearer API Key")
        case .openAIGPTLive:
            return String(localized: "OpenAI /v1/live/sessions WebSocket · 24 kHz PCM16 · Bearer API Key")
        case .xAIRealtime:
            return String(localized: "xAI /v1/realtime WebSocket · 24 kHz PCM16 · Bearer API Key")
        case .qwenOmniRealtime:
            return String(localized: "DashScope /api-ws/v1/realtime WebSocket · 16 kHz in / 24 kHz out · Bearer API Key")
        }
    }
}

public struct LiveVoiceAudioSpec: Codable, Equatable, Sendable {
    public let inputSampleRate: Int
    public let outputSampleRate: Int

    public init(inputSampleRate: Int, outputSampleRate: Int) {
        self.inputSampleRate = inputSampleRate
        self.outputSampleRate = outputSampleRate
    }
}

public enum LiveVoiceRoutingDecision: Equatable, Sendable {
    case supported(LiveVoiceProtocol)
    case notLiveModel
    case unsupported(reason: String)
}

public enum LiveVoiceRouting {
    private static let openAIGPTLiveIDs: Set<String> = [
        "gpt-live-1",
        "gpt-live-1.1",
    ]

    private static let geminiLiveIDs: Set<String> = [
        "gemini-3.8-live",
        "gemini-3.8-live-extended-thinking",
    ]

    private static let openAIRealtimeIDs: Set<String> = [
        "gpt-realtime",
        "gpt-realtime-mini",
        "gpt-realtime-2.1",
        "gpt-realtime-2.1-mini",
    ]

    public static func bareModelID(_ modelID: String) -> String {
        let bare = modelID.split(separator: "/").last.map(String.init) ?? modelID
        return bare.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public static func normalizedBareModelID(_ modelID: String) -> String {
        bareModelID(modelID).lowercased()
    }

    private static func classifiedProtocol(for bareLowerID: String) -> LiveVoiceProtocol? {
        guard !bareLowerID.isEmpty else { return nil }
        // Exclude dedicated streaming transcription models (e.g. gpt-realtime-whisper, gpt-live-transcribe).
        if bareLowerID.contains("whisper") || bareLowerID.contains("transcribe") {
            return nil
        }
        if openAIGPTLiveIDs.contains(bareLowerID) {
            return .openAIGPTLive
        }
        if geminiLiveIDs.contains(bareLowerID) {
            return .geminiLive
        }
        if openAIRealtimeIDs.contains(bareLowerID)
            || bareLowerID.hasPrefix("gpt-realtime-20")
            || bareLowerID.hasPrefix("gpt-realtime-mini-20")
            || bareLowerID.hasPrefix("gpt-realtime-2.1-") {
            return .openAIRealtime
        }
        if bareLowerID == "grok-voice-latest" || bareLowerID.hasPrefix("grok-voice-") {
            return .xAIRealtime
        }
        if bareLowerID.hasPrefix("qwen")
            && bareLowerID.contains("omni")
            && bareLowerID.contains("realtime") {
            return .qwenOmniRealtime
        }
        return nil
    }

    public static func isLiveVoiceModel(_ modelID: String) -> Bool {
        classifiedProtocol(for: normalizedBareModelID(modelID)) != nil
    }

    public static func route(
        provider: ProviderConfiguration,
        modelID: String
    ) -> LiveVoiceRoutingDecision {
        let bareLower = normalizedBareModelID(modelID)
        guard let proto = classifiedProtocol(for: bareLower) else {
            return .notLiveModel
        }

        if provider.authenticationMode == .oauth {
            return .unsupported(
                reason: String(localized: "\(proto.displayName) does not support ChatGPT OAuth (API Key required).")
            )
        }

        switch proto {
        case .geminiLive:
            guard provider.protocolAdapter == .geminiNative else {
                return .unsupported(
                    reason: String(localized: "Gemini Live API requires Gemini Native protocol.")
                )
            }
            return .supported(.geminiLive)

        case .openAIGPTLive, .openAIRealtime, .xAIRealtime, .qwenOmniRealtime:
            if provider.isGoogleGeminiEndpoint {
                return .unsupported(
                    reason: String(localized: "Google Gemini endpoints do not support \(proto.displayName) sessions.")
                )
            }
            guard provider.protocolAdapter == .responses || provider.protocolAdapter == .chatCompletions else {
                return .unsupported(
                    reason: String(localized: "Protocol '\(provider.protocolAdapter.rawValue)' does not support \(proto.displayName) sessions.")
                )
            }
            return .supported(proto)
        }
    }
}

public enum LiveVoiceError: LocalizedError, Equatable, Sendable {
    case unsupportedModel(String)
    case unsupportedProtocol(String)
    case oauthNotSupported(String)
    case missingAPIKey
    case invalidEndpoint(String)
    case connectionClosed(String)
    case handshakeTimedOut(Int)
    case serverError(code: String?, message: String)
    case encodingFailed(String)

    public var errorDescription: String? {
        switch self {
        case .unsupportedModel(let model):
            return "Model '\(model)' is not a supported live voice model."
        case .unsupportedProtocol(let reason):
            return reason
        case .oauthNotSupported(let proto):
            return "\(proto) does not authorize WebSocket sessions with OAuth (API Key required)."
        case .missingAPIKey:
            return "API key is required for live voice sessions."
        case .invalidEndpoint(let msg):
            return msg
        case .connectionClosed(let reason):
            return "Live voice WebSocket closed: \(reason)"
        case .handshakeTimedOut(let seconds):
            return "Live voice handshake timed out after \(seconds)s."
        case .serverError(let code, let message):
            if let code, !code.isEmpty {
                return "Live voice error [\(code)]: \(message)"
            }
            return "Live voice error: \(message)"
        case .encodingFailed(let msg):
            return msg
        }
    }
}

public protocol LiveWebSocketTransport: Sendable {
    func sendText(_ text: String) async throws
    func receiveText() async throws -> String
    func close()
}

final class URLSessionLiveWebSocketTransport: LiveWebSocketTransport, @unchecked Sendable {
    private let task: URLSessionWebSocketTask

    init(session: URLSession, request: URLRequest) {
        self.task = session.webSocketTask(with: request)
        self.task.resume()
    }

    func sendText(_ text: String) async throws {
        try await task.send(.string(text))
    }

    func receiveText() async throws -> String {
        let message = try await task.receive()
        switch message {
        case .string(let text):
            return text
        case .data(let data):
            return String(decoding: data, as: UTF8.self)
        @unknown default:
            throw LiveVoiceError.connectionClosed("Unsupported WebSocket frame.")
        }
    }

    func close() {
        task.cancel(with: .normalClosure, reason: nil)
    }
}

public struct LiveVoiceToolSpec: Equatable, Sendable {
    public let name: String
    public let description: String
    public let parametersJSON: Data?
    public let nonBlocking: Bool

    public init(
        name: String,
        description: String,
        parametersJSON: Data? = nil,
        nonBlocking: Bool = true
    ) {
        self.name = name
        self.description = description
        self.parametersJSON = parametersJSON
        self.nonBlocking = nonBlocking
    }
}

public struct LiveVoiceSessionConfig: Equatable, Sendable {
    public let model: String
    public let instructions: String?
    public let voice: String?
    public let languageCode: String?
    public let tools: [LiveVoiceToolSpec]
    public let enableInputTranscription: Bool
    public let resumptionHandle: String?

    public init(
        model: String,
        instructions: String? = nil,
        voice: String? = nil,
        languageCode: String? = nil,
        tools: [LiveVoiceToolSpec] = [],
        enableInputTranscription: Bool = true,
        resumptionHandle: String? = nil
    ) {
        self.model = model
        self.instructions = instructions
        self.voice = voice
        self.languageCode = languageCode
        self.tools = tools
        self.enableInputTranscription = enableInputTranscription
        self.resumptionHandle = resumptionHandle
    }
}

public struct LiveVoiceSessionInfo: Equatable, Sendable {
    public let id: String
    public let protocolKind: LiveVoiceProtocol
    public let audioSpec: LiveVoiceAudioSpec
    public let expiresAt: Int?
    public let status: String

    public init(
        id: String,
        protocolKind: LiveVoiceProtocol,
        audioSpec: LiveVoiceAudioSpec? = nil,
        expiresAt: Int? = nil,
        status: String
    ) {
        self.id = id
        self.protocolKind = protocolKind
        self.audioSpec = audioSpec ?? protocolKind.audioSpec
        self.expiresAt = expiresAt
        self.status = status
    }
}

public enum LiveVoiceClientCommand: Equatable, Sendable {
    case sendPCM16Audio(Data)
    case setMuted(Bool)
    case truncateOutputAudio(itemID: String, contentIndex: Int, audioEndMs: Int)
    case cancelActiveResponse
    case sendText(String)
    case sendDelegationCommentary(delegationID: String?, text: String)
    case sendToolResult(callID: String, name: String, outputJSON: String)
}

public enum LiveVoiceServerEvent: Equatable, Sendable {
    case sessionReady(LiveVoiceSessionInfo)
    case inputTranscriptDelta(String)
    case outputTranscriptDelta(String)
    case outputAudioDelta(itemID: String?, data: Data)
    case interrupted
    case turnCompleted
    case delegationSignaled(id: String, target: String?, timestampMs: Int?, rawJSON: String)
    case toolCallCompleted(callID: String, name: String, argumentsJSON: String, rawJSON: String)
    case resumptionUpdated(resumable: Bool, newHandle: String?)
    case goAway(timeLeft: String?)
    case toolCallsCancelled([String])
    case error(code: String?, message: String)
    case unknown(type: String, rawJSON: String)
}

public protocol LiveVoiceSession: AnyObject, Sendable {
    var sessionInfo: LiveVoiceSessionInfo { get }
    var events: AsyncThrowingStream<LiveVoiceServerEvent, Error> { get }
    func send(_ command: LiveVoiceClientCommand) async throws
    func close()
}

final class TransportLiveVoiceSession: LiveVoiceSession, @unchecked Sendable {
    let sessionInfo: LiveVoiceSessionInfo
    let events: AsyncThrowingStream<LiveVoiceServerEvent, Error>

    private let transport: any LiveWebSocketTransport
    private let encodeCommand: @Sendable (LiveVoiceClientCommand) throws -> [String]
    private let receiveTask: Task<Void, Never>

    init(
        sessionInfo: LiveVoiceSessionInfo,
        transport: any LiveWebSocketTransport,
        encodeCommand: @escaping @Sendable (LiveVoiceClientCommand) throws -> [String],
        decodeEvents: @escaping @Sendable (String) -> [LiveVoiceServerEvent]
    ) {
        self.sessionInfo = sessionInfo
        self.transport = transport
        self.encodeCommand = encodeCommand

        var continuationRef: AsyncThrowingStream<LiveVoiceServerEvent, Error>.Continuation?
        let stream = AsyncThrowingStream<LiveVoiceServerEvent, Error> { continuation in
            continuationRef = continuation
        }
        self.events = stream

        let continuation = continuationRef!
        self.receiveTask = Task {
            do {
                while !Task.isCancelled {
                    let raw = try await transport.receiveText()
                    for event in decodeEvents(raw) {
                        continuation.yield(event)
                    }
                }
                continuation.finish()
            } catch is CancellationError {
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
        }
    }

    func send(_ command: LiveVoiceClientCommand) async throws {
        let frames = try encodeCommand(command)
        for frame in frames {
            try await transport.sendText(frame)
        }
    }

    func close() {
        receiveTask.cancel()
        transport.close()
    }
}

enum LiveVoiceTransportHelpers {
    static func encodeJSONObject(_ object: [String: Any], context: String) throws -> String {
        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes]),
              let json = String(data: data, encoding: .utf8) else {
            throw LiveVoiceError.encodingFailed("Failed to encode \(context).")
        }
        return json
    }

    static func withTimeout<T: Sendable>(
        seconds: Int,
        sleeper: @escaping LiveVoiceClient.Sleeper,
        operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask {
                try await operation()
            }
            group.addTask {
                try await sleeper(UInt64(max(1, seconds)) * 1_000_000_000)
                throw LiveVoiceError.handshakeTimedOut(seconds)
            }
            do {
                guard let result = try await group.next() else {
                    throw LiveVoiceError.connectionClosed("Handshake stream ended unexpectedly.")
                }
                group.cancelAll()
                return result
            } catch {
                group.cancelAll()
                throw error
            }
        }
    }

    static func redactedError(
        _ error: Error,
        provider: ProviderConfiguration,
        apiKey: String?
    ) -> Error {
        if error is CancellationError {
            return CancellationError()
        }
        if let liveError = error as? LiveVoiceError {
            return liveError
        }
        if let gptError = error as? GPTLiveError {
            switch gptError {
            case .invalidModel(let m): return LiveVoiceError.unsupportedModel(m)
            case .unsupportedProtocol(let p): return LiveVoiceError.unsupportedProtocol(p)
            case .oauthNotSupported: return LiveVoiceError.oauthNotSupported("GPT-Live")
            case .missingAPIKey: return LiveVoiceError.missingAPIKey
            case .invalidEndpoint(let msg): return LiveVoiceError.invalidEndpoint(msg)
            case .connectionClosed(let msg): return LiveVoiceError.connectionClosed(msg)
            case .handshakeTimedOut(let sec): return LiveVoiceError.handshakeTimedOut(sec)
            case .serverError(let code, let msg): return LiveVoiceError.serverError(code: code, message: msg)
            case .encodingFailed(let msg): return LiveVoiceError.encodingFailed(msg)
            }
        }
        let secrets = [apiKey].compactMap { $0 } + Array(provider.extraHeaders.values)
        return LiveVoiceError.connectionClosed(SecretMasker.redact(error.localizedDescription, secrets: secrets))
    }

    static func secretsList(provider: ProviderConfiguration, apiKey: String?) -> [String] {
        [apiKey].compactMap { $0 } + Array(provider.extraHeaders.values)
    }
}

public final class LiveVoiceClient: Sendable {
    public typealias TransportFactory = @Sendable (URLRequest) throws -> any LiveWebSocketTransport
    public typealias Sleeper = @Sendable (UInt64) async throws -> Void

    public static let defaultHandshakeTimeoutSeconds = 15

    private let transportFactory: TransportFactory
    private let sleeper: Sleeper
    private let gptLiveClient: OpenAIGPTLiveClient

    public init(
        session: URLSession = .shared,
        sleeper: @escaping Sleeper = { try await Task.sleep(nanoseconds: $0) },
        gptLiveClient: OpenAIGPTLiveClient? = nil
    ) {
        let factory: TransportFactory = { request in
            URLSessionLiveWebSocketTransport(session: session, request: request)
        }
        self.transportFactory = factory
        self.sleeper = sleeper
        self.gptLiveClient = gptLiveClient ?? OpenAIGPTLiveClient(transportFactory: factory, sleeper: sleeper)
    }

    public init(
        transportFactory: @escaping TransportFactory,
        sleeper: @escaping Sleeper = { try await Task.sleep(nanoseconds: $0) },
        gptLiveClient: OpenAIGPTLiveClient? = nil
    ) {
        self.transportFactory = transportFactory
        self.sleeper = sleeper
        self.gptLiveClient = gptLiveClient ?? OpenAIGPTLiveClient(transportFactory: transportFactory, sleeper: sleeper)
    }

    public func startSession(
        protocolKind: LiveVoiceProtocol,
        provider: ProviderConfiguration,
        apiKey: String?,
        config: LiveVoiceSessionConfig,
        timeoutSeconds: Int = defaultHandshakeTimeoutSeconds
    ) async throws -> any LiveVoiceSession {
        let trimmedModel = config.model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedModel.isEmpty else {
            throw LiveVoiceError.unsupportedModel(config.model)
        }
        guard provider.authenticationMode != .oauth else {
            throw LiveVoiceError.oauthNotSupported(protocolKind.displayName)
        }

        switch protocolKind {
        case .openAIGPTLive:
            return try await gptLiveClient.startUnifiedSession(
                provider: provider,
                apiKey: apiKey,
                config: config,
                timeoutSeconds: timeoutSeconds,
                validateModelName: false
            )
        case .geminiLive:
            return try await GeminiLiveAdapter.startSession(
                provider: provider,
                apiKey: apiKey,
                config: config,
                timeoutSeconds: timeoutSeconds,
                transportFactory: transportFactory,
                sleeper: sleeper
            )
        case .openAIRealtime, .xAIRealtime, .qwenOmniRealtime:
            return try await OpenAIRealtimeAdapter.startSession(
                protocolKind: protocolKind,
                provider: provider,
                apiKey: apiKey,
                config: config,
                timeoutSeconds: timeoutSeconds,
                transportFactory: transportFactory,
                sleeper: sleeper
            )
        }
    }

    public func probeConnection(
        protocolKind: LiveVoiceProtocol,
        provider: ProviderConfiguration,
        apiKey: String?,
        modelID: String,
        voice: String? = nil,
        languageCode: String? = nil,
        timeoutSeconds: Int = defaultHandshakeTimeoutSeconds
    ) async throws -> LiveVoiceSessionInfo {
        let session = try await startSession(
            protocolKind: protocolKind,
            provider: provider,
            apiKey: apiKey,
            config: LiveVoiceSessionConfig(
                model: modelID,
                voice: voice,
                languageCode: languageCode,
                enableInputTranscription: false
            ),
            timeoutSeconds: timeoutSeconds
        )
        let info = session.sessionInfo
        session.close()
        return info
    }

    public func startSession(
        provider: ProviderConfiguration,
        apiKey: String?,
        config: LiveVoiceSessionConfig,
        timeoutSeconds: Int = defaultHandshakeTimeoutSeconds
    ) async throws -> any LiveVoiceSession {
        switch LiveVoiceRouting.route(provider: provider, modelID: config.model) {
        case .notLiveModel:
            throw LiveVoiceError.unsupportedModel(config.model)
        case .unsupported(let reason):
            throw LiveVoiceError.unsupportedProtocol(reason)
        case .supported(let proto):
            return try await startSession(
                protocolKind: proto,
                provider: provider,
                apiKey: apiKey,
                config: config,
                timeoutSeconds: timeoutSeconds
            )
        }
    }

    public func probeConnection(
        provider: ProviderConfiguration,
        apiKey: String?,
        modelID: String,
        timeoutSeconds: Int = defaultHandshakeTimeoutSeconds
    ) async throws -> LiveVoiceSessionInfo {
        let session = try await startSession(
            provider: provider,
            apiKey: apiKey,
            config: LiveVoiceSessionConfig(model: modelID, enableInputTranscription: false),
            timeoutSeconds: timeoutSeconds
        )
        let info = session.sessionInfo
        session.close()
        return info
    }
}
