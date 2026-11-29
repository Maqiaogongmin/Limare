import Foundation
import Observation

enum LiveVoiceState: Equatable, Sendable {
    case idle
    case requestingPermission
    case connecting
    case active
    case reconnecting
    case disconnected(String)

    var isSessionLive: Bool {
        switch self {
        case .requestingPermission, .connecting, .active, .reconnecting:
            return true
        case .idle, .disconnected:
            return false
        }
    }
}

struct LiveVoiceModelOption: Identifiable, Equatable, Sendable {
    let entryID: String
    let provider: ProviderConfiguration
    let model: ProviderModel
    let protocolKind: LiveVoiceProtocol
    let profileID: UUID?
    let displayName: String?
    let voice: String?
    let language: LiveVoiceLanguage

    init(
        entryID: String,
        provider: ProviderConfiguration,
        model: ProviderModel,
        protocolKind: LiveVoiceProtocol,
        profileID: UUID? = nil,
        displayName: String? = nil,
        voice: String? = nil,
        language: LiveVoiceLanguage = .system
    ) {
        self.entryID = entryID
        self.provider = provider
        self.model = model
        self.protocolKind = protocolKind
        self.profileID = profileID
        self.displayName = displayName
        self.voice = voice
        self.language = language
    }

    var resolvedDisplayName: String {
        if let displayName {
            let trimmed = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        return model.displayName
    }

    var id: String { entryID }
}

struct LiveVoiceTranscriptTurn: Identifiable, Equatable, Sendable {
    let id: UUID
    let speaker: LiveVoiceSessionStore.TranscriptSpeaker
    var text: String
    var isFinal: Bool
    let timestamp: Date

    init(
        id: UUID = UUID(),
        speaker: LiveVoiceSessionStore.TranscriptSpeaker,
        text: String,
        isFinal: Bool = false,
        timestamp: Date = Date()
    ) {
        self.id = id
        self.speaker = speaker
        self.text = text
        self.isFinal = isFinal
        self.timestamp = timestamp
    }
}

@MainActor
@Observable
final class LiveVoiceSessionStore {
    enum TranscriptSpeaker: Equatable, Sendable {
        case user
        case assistant
    }

    private enum DelegationOrigin: Equatable, Sendable {
        case gptLive(delegationID: String)
        case toolCall(callID: String, name: String)          // Gemini NON_BLOCKING toolResponse
        case realtimeAsync(callID: String, name: String)     // Realtime-dialect immediate ack + deferred text injection

        var isRealtimeAsync: Bool {
            if case .realtimeAsync = self { return true }
            return false
        }
    }

    private struct TrackedDelegation: Equatable, Sendable {
        let origin: DelegationOrigin
        let conversationID: UUID
        let messageID: UUID
        var runID: UUID?
    }

    private struct PendingDelegationFeedback: Equatable, Sendable {
        let origin: DelegationOrigin
        let summary: String
    }

    static let selectedEntryDefaultsKey = "limare.liveVoice.selectedEntryID"

    static let dispatchTaskTool: LiveVoiceToolSpec = {
        let schema: [String: Any] = [
            "type": "object",
            "properties": [
                "prompt": [
                    "type": "string",
                    "description": "Clear, self-contained request describing what the user wants Limare's background agent to do.",
                ],
                "mode": [
                    "type": "string",
                    "enum": ["queue", "steer"],
                    "description": "Use 'queue' by default or 'steer' to redirect an active background task.",
                ],
            ],
            "required": ["prompt"],
        ]
        let data = try? JSONSerialization.data(withJSONObject: schema, options: [])
        return LiveVoiceToolSpec(
            name: "dispatch_task",
            description: "Forward any user request that requires external tools, live or real-time information, local environment access, or multi-step execution to Limare's background agent.",
            parametersJSON: data,
            nonBlocking: true
        )
    }()

    var state: LiveVoiceState = .idle
    var isMuted: Bool = false
    var activeProtocol: LiveVoiceProtocol?
    var activeModelName: String?
    var activeEntryID: String?
    var boundConversationID: UUID?
    var inputTranscript: String = ""
    var outputTranscript: String = ""
    var transcriptTurns: [LiveVoiceTranscriptTurn] = []
    var lastTranscriptSpeaker: TranscriptSpeaker?
    var inputAudioLevel: Float = 0
    var outputAudioLevel: Float = 0
    var lastStatusNotice: String?
    var errorMessage: String?

    var audioEnergy: Float {
        max(isMuted ? 0 : inputAudioLevel, outputAudioLevel)
    }

    var selectedEntryID: String? {
        didSet {
            if let selectedEntryID {
                defaults.set(selectedEntryID, forKey: Self.selectedEntryDefaultsKey)
            } else {
                defaults.removeObject(forKey: Self.selectedEntryDefaultsKey)
            }
        }
    }

    private(set) var activeDelegationCount: Int = 0

    @ObservationIgnored private let providers: ProviderStore
    @ObservationIgnored private let speechServices: SpeechServiceProfileStore?
    @ObservationIgnored private let conversations: ConversationStore?
    @ObservationIgnored private let artifacts: ArtifactStore?
    @ObservationIgnored private let interaction: ConversationInteractionService
    @ObservationIgnored private let runs: ConversationRunCoordinator
    @ObservationIgnored private let permissions: PermissionStore
    @ObservationIgnored private weak var voiceInput: VoiceInputStore?
    @ObservationIgnored private let logs: DebugLogStore
    @ObservationIgnored private let liveVoiceClient: LiveVoiceClient
    @ObservationIgnored private let audioFactory: @Sendable () -> any LiveVoiceAudioControlling
    @ObservationIgnored private let permissionAuthorizer: any MicrophonePermissionAuthorizing
    @ObservationIgnored private let defaults: UserDefaults

    @ObservationIgnored private var activeSession: (any LiveVoiceSession)?
    @ObservationIgnored private var activeAudioIO: (any LiveVoiceAudioControlling)?
    @ObservationIgnored private var connectTask: Task<Void, Never>?
    @ObservationIgnored private var eventTask: Task<Void, Never>?
    @ObservationIgnored private var audioSendContinuation: AsyncStream<Data>.Continuation?
    @ObservationIgnored private var audioSendTask: Task<Void, Never>?
    @ObservationIgnored private var sessionToken: UInt64 = 0
    @ObservationIgnored private var runSubscription: ConversationRunSubscription?
    @ObservationIgnored private var approvalObserverID: UUID?

    @ObservationIgnored private var activeOption: LiveVoiceModelOption?
    @ObservationIgnored private var activeAPIKey: String?
    @ObservationIgnored private var boundProjectID: UUID?
    @ObservationIgnored private var sessionStartedAt: Date?
    @ObservationIgnored private var hasPersistedCurrentCall = false
    @ObservationIgnored private var userHungUp = false
    @ObservationIgnored private var latestValidResumptionHandle: String?
    @ObservationIgnored private var canResumeFromLatest = false
    @ObservationIgnored private var pendingGPTLiveInputTranscript: String = ""
    @ObservationIgnored private var pendingGPTLiveOutputTranscript: String = ""
    @ObservationIgnored private var isAssistantTurnActive = false
    @ObservationIgnored private var pendingFeedbacks: [PendingDelegationFeedback] = []
    @ObservationIgnored private var trackedDelegations: [TrackedDelegation] = [] {
        didSet { activeDelegationCount = trackedDelegations.count }
    }

    init(
        providers: ProviderStore,
        speechServices: SpeechServiceProfileStore? = nil,
        conversations: ConversationStore? = nil,
        artifacts: ArtifactStore? = nil,
        interaction: ConversationInteractionService,
        runs: ConversationRunCoordinator,
        permissions: PermissionStore,
        voiceInput: VoiceInputStore? = nil,
        logs: DebugLogStore,
        liveVoiceClient: LiveVoiceClient = LiveVoiceClient(),
        audioFactory: @escaping @Sendable () -> any LiveVoiceAudioControlling = { LiveVoiceAudioIO() },
        permissionAuthorizer: any MicrophonePermissionAuthorizing = MacMicrophonePermissionAuthorizer(),
        defaults: UserDefaults = .standard
    ) {
        self.providers = providers
        self.speechServices = speechServices
        self.conversations = conversations
        self.artifacts = artifacts
        self.interaction = interaction
        self.runs = runs
        self.permissions = permissions
        self.voiceInput = voiceInput
        self.logs = logs
        self.liveVoiceClient = liveVoiceClient
        self.audioFactory = audioFactory
        self.permissionAuthorizer = permissionAuthorizer
        self.defaults = defaults
        self.selectedEntryID = defaults.string(forKey: Self.selectedEntryDefaultsKey)
    }

    var availableModels: [LiveVoiceModelOption] {
        if let speechServices {
            let liveProfiles = speechServices.profiles.filter(\.supportsLive)
            if !liveProfiles.isEmpty {
                return liveProfiles.compactMap { profile in
                    guard let resolved = try? speechServices.resolveLiveConnection(for: profile, providers: providers) else {
                        return nil
                    }
                    let modelID = profile.effectiveLiveModel
                    let trimmedVoice = profile.effectiveLiveVoice.trimmingCharacters(in: .whitespacesAndNewlines)
                    return LiveVoiceModelOption(
                        entryID: "profile:\(profile.id.uuidString)",
                        provider: resolved.provider,
                        model: ProviderModel(id: modelID, displayName: modelID),
                        protocolKind: resolved.protocolKind,
                        profileID: profile.id,
                        displayName: profile.name,
                        voice: trimmedVoice.isEmpty ? nil : trimmedVoice,
                        language: profile.language
                    )
                }
            }
        }
        return autoDiscoveredProviderModels
    }

    var autoDiscoveredProviderModels: [LiveVoiceModelOption] {
        let selectedID = providers.selectedProviderID
        var items: [LiveVoiceModelOption] = []
        for provider in providers.providers {
            let hasCredential = provider.authenticationMode == .none || providers.hasStoredAPIKey(providerID: provider.id)
            guard hasCredential else { continue }
            for model in provider.models where !model.discovery.isRemoved && !model.isHidden {
                if case .supported(let proto) = LiveVoiceRouting.route(provider: provider, modelID: model.id) {
                    items.append(
                        LiveVoiceModelOption(
                            entryID: ModelGroup.makeEntryId(providerID: provider.id, modelID: model.id),
                            provider: provider,
                            model: model,
                            protocolKind: proto
                        )
                    )
                }
            }
        }
        return items.sorted { lhs, rhs in
            let lSelected = lhs.provider.id == selectedID
            let rSelected = rhs.provider.id == selectedID
            if lSelected != rSelected { return lSelected }
            if lhs.provider.name != rhs.provider.name {
                return lhs.provider.name.localizedCaseInsensitiveCompare(rhs.provider.name) == .orderedAscending
            }
            return lhs.model.displayName.localizedCaseInsensitiveCompare(rhs.model.displayName) == .orderedAscending
        }
    }

    var effectiveOption: LiveVoiceModelOption? {
        let all = availableModels
        if let speechServices {
            let liveProfiles = speechServices.profiles.filter(\.supportsLive)
            if !liveProfiles.isEmpty {
                guard let activeID = speechServices.activeLiveProfileID,
                      let match = all.first(where: { $0.profileID == activeID }) else {
                    return nil
                }
                return match
            }
        }
        if let selectedEntryID, let match = all.first(where: { $0.entryID == selectedEntryID }) {
            return match
        }
        return all.first
    }

    func selectOption(_ option: LiveVoiceModelOption) {
        selectedEntryID = option.entryID
        if let profileID = option.profileID {
            speechServices?.setActiveLive(id: profileID)
        }
    }

    func clearError() {
        errorMessage = nil
    }

    func testConnection(draft: SpeechServiceProfile, pendingAPIKey: String?) async throws -> LiveVoiceSessionInfo {
        let trimmedModel = draft.effectiveLiveModel.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedModel.isEmpty else {
            throw SpeechServiceProfileError.modelRequired
        }
        guard let speechServices else {
            throw SpeechServiceProfileError.providerNotFound
        }
        let resolved = try speechServices.resolveLiveConnection(
            for: draft,
            pendingAPIKey: pendingAPIKey,
            providers: providers
        )
        let trimmedVoice = draft.effectiveLiveVoice.trimmingCharacters(in: .whitespacesAndNewlines)
        return try await liveVoiceClient.probeConnection(
            protocolKind: resolved.protocolKind,
            provider: resolved.provider,
            apiKey: resolved.apiKey,
            modelID: trimmedModel,
            voice: trimmedVoice.isEmpty ? nil : trimmedVoice,
            languageCode: draft.language.resolvedBCP47Code
        )
    }

    /// Connects to the live model with playback-only audio (no microphone access), asks it to
    /// speak a short fixed greeting, plays the received audio, and cleanly disconnects.
    func testVoice(draft: SpeechServiceProfile, pendingAPIKey: String?) async throws -> LiveVoiceSessionInfo {
        guard !state.isSessionLive else {
            throw LiveVoiceError.serverError(
                code: nil,
                message: String(localized: "Hang up the active live voice call before testing voice.")
            )
        }
        let trimmedModel = draft.effectiveLiveModel.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedModel.isEmpty else {
            throw SpeechServiceProfileError.modelRequired
        }
        guard let speechServices else {
            throw SpeechServiceProfileError.providerNotFound
        }
        let resolved = try speechServices.resolveLiveConnection(
            for: draft,
            pendingAPIKey: pendingAPIKey,
            providers: providers
        )
        let trimmedVoice = draft.effectiveLiveVoice.trimmingCharacters(in: .whitespacesAndNewlines)
        let greeting = draft.language.testGreetingText
        let langSuffix = draft.language.resolvedInstructionLanguageName.map { " Speak in \($0)." } ?? ""
        let config = LiveVoiceSessionConfig(
            model: trimmedModel,
            instructions: "You are running a voice preview. Speak the exact greeting requested by the user clearly and naturally, without adding any extra words.\(langSuffix)",
            voice: trimmedVoice.isEmpty ? nil : trimmedVoice,
            languageCode: draft.language.resolvedBCP47Code,
            tools: [],
            enableInputTranscription: false
        )

        let session = try await liveVoiceClient.startSession(
            protocolKind: resolved.protocolKind,
            provider: resolved.provider,
            apiKey: resolved.apiKey,
            config: config
        )
        let audioIO = audioFactory()
        defer {
            audioIO.stop()
            session.close()
        }

        try audioIO.start(spec: session.sessionInfo.audioSpec, enableInput: false)
        try await session.send(.sendText("Please say only this greeting: \(greeting)"))

        let secrets = LiveVoiceTransportHelpers.secretsList(provider: resolved.provider, apiKey: resolved.apiKey)
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                var receivedAudio = false
                var gptLiveIdleTask: Task<Void, Never>?
                defer { gptLiveIdleTask?.cancel() }

                for try await event in session.events {
                    try Task.checkCancellation()
                    switch event {
                    case .outputAudioDelta(let itemID, let data):
                        receivedAudio = true
                        audioIO.enqueueOutputAudio(data, itemID: itemID)
                        if session.sessionInfo.protocolKind == .openAIGPTLive {
                            gptLiveIdleTask?.cancel()
                            gptLiveIdleTask = Task {
                                try? await Task.sleep(for: .milliseconds(1200))
                                if !Task.isCancelled {
                                    session.close()
                                }
                            }
                        }
                    case .turnCompleted:
                        if receivedAudio { return }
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
            group.addTask {
                try await Task.sleep(for: .seconds(12))
                throw LiveVoiceError.handshakeTimedOut(12)
            }
            do {
                _ = try await group.next()
                group.cancelAll()
            } catch {
                group.cancelAll()
                throw error
            }
        }

        // Let buffered PCM chunks finish playing before stopping playback engine.
        for _ in 0..<80 {
            try Task.checkCancellation()
            if !audioIO.hasPendingOutputPlayback { break }
            try await Task.sleep(for: .milliseconds(50))
        }

        return session.sessionInfo
    }

    func start(conversationID: UUID?, projectID: UUID? = nil, option explicitOption: LiveVoiceModelOption? = nil) {
        guard !state.isSessionLive else { return }

        guard let candidateOption = explicitOption ?? effectiveOption else {
            let msg = availableModels.isEmpty
                ? String(localized: "No live voice service configured. Open Settings → Voice to add one.")
                : String(localized: "Live voice is turned off. Enable a service in Settings → Voice.")
            errorMessage = msg
            state = .disconnected(msg)
            return
        }

        var option = candidateOption
        let apiKey: String?
        if let profileID = candidateOption.profileID,
           let speechServices,
           let profile = speechServices.profile(id: profileID),
           profile.supportsLive {
            do {
                let resolved = try speechServices.resolveLiveConnection(for: profile, providers: providers)
                apiKey = resolved.apiKey
                let modelID = profile.effectiveLiveModel
                let trimmedVoice = profile.effectiveLiveVoice.trimmingCharacters(in: .whitespacesAndNewlines)
                option = LiveVoiceModelOption(
                    entryID: candidateOption.entryID,
                    provider: resolved.provider,
                    model: ProviderModel(id: modelID, displayName: modelID),
                    protocolKind: resolved.protocolKind,
                    profileID: profile.id,
                    displayName: profile.name,
                    voice: trimmedVoice.isEmpty ? nil : trimmedVoice,
                    language: profile.language
                )
            } catch {
                let msg = error.localizedDescription
                errorMessage = msg
                state = .disconnected(msg)
                return
            }
        } else if candidateOption.provider.authenticationMode == .none {
            apiKey = nil
        } else {
            do {
                apiKey = try providers.apiKey(providerID: candidateOption.provider.id)
            } catch {
                let msg = String(localized: "API key unavailable for \(candidateOption.provider.name).")
                errorMessage = msg
                state = .disconnected(msg)
                return
            }
        }
        selectedEntryID = option.entryID
        if let profileID = option.profileID {
            speechServices?.setActiveLive(id: profileID)
        }

        // Stop composer dictation first so two AVAudioEngines do not contend for the mic.
        voiceInput?.cancel()

        connectTask?.cancel()
        connectTask = nil
        sessionToken &+= 1
        let token = sessionToken

        userHungUp = false
        hasPersistedCurrentCall = false
        sessionStartedAt = nil
        errorMessage = nil
        lastStatusNotice = nil
        inputTranscript = ""
        outputTranscript = ""
        transcriptTurns = []
        lastTranscriptSpeaker = nil
        inputAudioLevel = 0
        outputAudioLevel = 0
        pendingGPTLiveInputTranscript = ""
        pendingGPTLiveOutputTranscript = ""
        isAssistantTurnActive = false
        pendingFeedbacks = []
        isMuted = false
        latestValidResumptionHandle = nil
        canResumeFromLatest = false
        trackedDelegations = []

        activeOption = option
        activeAPIKey = apiKey
        activeProtocol = option.protocolKind
        activeModelName = option.resolvedDisplayName
        activeEntryID = option.entryID
        boundConversationID = conversationID
        boundProjectID = projectID

        connectTask = Task { @MainActor [weak self] in
            await self?.authorizeAndConnect(option: option, apiKey: apiKey, token: token)
        }
    }

    func retry(conversationID: UUID? = nil, projectID: UUID? = nil) {
        let conv = conversationID ?? boundConversationID
        let proj = projectID ?? boundProjectID
        let opt = activeOption ?? effectiveOption
        if case .disconnected = state { state = .idle }
        start(conversationID: conv, projectID: proj, option: opt)
    }

    func dismissDisconnected() {
        if case .disconnected = state {
            resetEphemeralState()
            state = .idle
        }
    }

    func toggleMute() {
        setMuted(!isMuted)
    }

    func setMuted(_ muted: Bool) {
        guard state == .active || state == .reconnecting else { return }
        isMuted = muted
        activeAudioIO?.setInputMuted(muted)
        let session = activeSession
        Task {
            try? await session?.send(.setMuted(muted))
        }
    }

    func hangUp() {
        userHungUp = true
        sessionToken &+= 1
        connectTask?.cancel()
        connectTask = nil
        teardownTransportAndAudio()
        teardownObservers()
        persistTranscriptIfNeeded()
        resetEphemeralState()
        state = .idle
        logs.info("LiveVoice", "Live voice session hung up by user.")
    }

    private func authorizeAndConnect(option: LiveVoiceModelOption, apiKey: String?, token: UInt64) async {
        let status = permissionAuthorizer.authorizationStatus()
        switch status {
        case .authorized:
            break
        case .notDetermined:
            state = .requestingPermission
            let granted = await permissionAuthorizer.requestAccess()
            guard !userHungUp, sessionToken == token, !Task.isCancelled else { return }
            if !granted {
                let msg = String(localized: "Microphone access is denied. Enable it in System Settings → Privacy & Security → Microphone.")
                failSession(reason: msg)
                return
            }
        case .denied, .restricted:
            guard !userHungUp, sessionToken == token, !Task.isCancelled else { return }
            let msg = String(localized: "Microphone access is denied. Enable it in System Settings → Privacy & Security → Microphone.")
            failSession(reason: msg)
            return
        }

        await connectSession(option: option, apiKey: apiKey, resumptionHandle: nil, token: token)
    }

    private func connectSession(
        option: LiveVoiceModelOption,
        apiKey: String?,
        resumptionHandle: String?,
        token: UInt64
    ) async {
        guard !userHungUp, sessionToken == token, !Task.isCancelled else { return }
        state = resumptionHandle == nil ? .connecting : .reconnecting

        let capabilitiesSummary = runs.liveVoiceDelegationCapabilitiesSummary(conversationID: boundConversationID)
        let recentContextSummary = recentConversationContextSummary(conversationID: boundConversationID)
        let config = LiveVoiceSessionConfig(
            model: option.model.id,
            instructions: Self.systemInstruction(
                for: option.protocolKind,
                language: option.language,
                capabilitiesSummary: capabilitiesSummary,
                recentContextSummary: recentContextSummary
            ),
            voice: option.voice,
            languageCode: option.language.resolvedBCP47Code,
            tools: option.protocolKind == .openAIGPTLive ? [] : [Self.dispatchTaskTool],
            enableInputTranscription: true,
            resumptionHandle: resumptionHandle
        )

        do {
            let session = try await liveVoiceClient.startSession(
                protocolKind: option.protocolKind,
                provider: option.provider,
                apiKey: apiKey,
                config: config
            )
            guard !userHungUp, sessionToken == token, !Task.isCancelled else {
                session.close()
                return
            }

            let (audioStream, audioContinuation) = AsyncStream<Data>.makeStream(bufferingPolicy: .bufferingNewest(8))
            let audioIO = audioFactory()
            audioIO.onInputAudioChunk = { chunk in
                audioContinuation.yield(chunk)
            }
            audioIO.onAudioError = { [weak self] reason in
                Task { @MainActor [weak self] in
                    guard let self, self.sessionToken == token, !self.userHungUp else { return }
                    self.failSession(reason: reason)
                }
            }
            audioIO.onAudioLevel = { [weak self] inLevel, outLevel in
                Task { @MainActor [weak self] in
                    guard let self, self.sessionToken == token, !self.userHungUp else { return }
                    self.inputAudioLevel = inLevel
                    self.outputAudioLevel = outLevel
                }
            }

            do {
                try audioIO.start(spec: session.sessionInfo.audioSpec, enableInput: true)
            } catch {
                audioContinuation.finish()
                audioIO.onInputAudioChunk = nil
                audioIO.onAudioError = nil
                audioIO.onAudioLevel = nil
                audioIO.stop()
                session.close()
                throw error
            }

            if isMuted {
                audioIO.setInputMuted(true)
            }

            let sendTask = Task.detached(priority: .userInitiated) { [weak self] in
                for await chunk in audioStream {
                    if Task.isCancelled { break }
                    do {
                        try await session.send(.sendPCM16Audio(chunk))
                    } catch is CancellationError {
                        break
                    } catch {
                        let secrets = LiveVoiceTransportHelpers.secretsList(provider: option.provider, apiKey: apiKey)
                        let safe = SecretMasker.redact(error.localizedDescription, secrets: secrets)
                        await MainActor.run { [weak self] in
                            guard let self, self.sessionToken == token, !self.userHungUp else { return }
                            self.logs.error("LiveVoice", "Audio uplink send failed: \(safe)")
                        }
                        break
                    }
                }
            }

            self.audioSendContinuation = audioContinuation
            self.audioSendTask = sendTask
            self.activeSession = session
            self.activeAudioIO = audioIO
            self.activeProtocol = session.sessionInfo.protocolKind
            self.isAssistantTurnActive = false
            if self.sessionStartedAt == nil {
                self.sessionStartedAt = Date()
            }
            self.state = .active
            ensureObserversRegistered()
            logs.info("LiveVoice", "Started \(session.sessionInfo.protocolKind.displayName) session (\(option.model.id)).")

            await flushPendingFeedbacks(to: session)

            eventTask?.cancel()
            eventTask = Task { @MainActor [weak self] in
                await self?.consumeSessionEvents(session, token: token)
            }
        } catch is CancellationError {
            if !userHungUp, sessionToken == token {
                failSession(reason: String(localized: "Live voice connection was cancelled."))
            }
        } catch {
            guard !userHungUp, sessionToken == token else { return }
            let secrets = LiveVoiceTransportHelpers.secretsList(provider: option.provider, apiKey: apiKey)
            let safeMessage = SecretMasker.redact(error.localizedDescription, secrets: secrets)
            failSession(reason: safeMessage)
        }
    }

    private func consumeSessionEvents(_ session: any LiveVoiceSession, token: UInt64) async {
        var streamError: String?
        do {
            for try await event in session.events {
                if Task.isCancelled || userHungUp || sessionToken != token || activeSession !== session { return }
                await handleServerEvent(event, session: session, token: token)
                if Task.isCancelled || userHungUp || sessionToken != token || activeSession !== session { return }
            }
        } catch is CancellationError {
            return
        } catch {
            let secrets = activeOption.map { LiveVoiceTransportHelpers.secretsList(provider: $0.provider, apiKey: activeAPIKey) } ?? []
            streamError = SecretMasker.redact(error.localizedDescription, secrets: secrets)
        }

        guard !userHungUp, sessionToken == token, activeSession === session else { return }
        teardownTransportAndAudio(cancelEventTask: false)

        // Gemini Live reconnection: only attempt when server gave a valid resumable=true handle.
        if activeProtocol == .geminiLive,
           canResumeFromLatest,
           let handle = latestValidResumptionHandle, !handle.isEmpty,
           let option = activeOption {
            canResumeFromLatest = false
            latestValidResumptionHandle = nil
            logs.info("LiveVoice", "Attempting Gemini Live session resumption.")
            await connectSession(option: option, apiKey: activeAPIKey, resumptionHandle: handle, token: token)
            return
        }

        let reason = streamError ?? String(localized: "Live voice session disconnected.")
        failSession(reason: reason)
    }

    private func handleServerEvent(
        _ event: LiveVoiceServerEvent,
        session: any LiveVoiceSession,
        token: UInt64
    ) async {
        switch event {
        case .sessionReady(let info):
            activeProtocol = info.protocolKind

        case .inputTranscriptDelta(let delta):
            inputTranscript = Self.appendBoundedTranscript(inputTranscript, delta: delta)
            pendingGPTLiveInputTranscript = Self.appendBoundedTranscript(pendingGPTLiveInputTranscript, delta: delta, limit: 1200)
            appendTurnDelta(speaker: .user, delta: delta)
            lastTranscriptSpeaker = .user
            errorMessage = nil

        case .outputTranscriptDelta(let delta):
            isAssistantTurnActive = true
            outputTranscript = Self.appendBoundedTranscript(outputTranscript, delta: delta)
            pendingGPTLiveOutputTranscript = Self.appendBoundedTranscript(pendingGPTLiveOutputTranscript, delta: delta, limit: 800)
            appendTurnDelta(speaker: .assistant, delta: delta)
            lastTranscriptSpeaker = .assistant
            errorMessage = nil

        case .outputAudioDelta(let itemID, let data):
            isAssistantTurnActive = true
            activeAudioIO?.enqueueOutputAudio(data, itemID: itemID)
            errorMessage = nil

        case .turnCompleted:
            isAssistantTurnActive = false
            finalizeOpenTranscriptTurn()
            await flushPendingFeedbacks(to: session)

        case .interrupted:
            isAssistantTurnActive = false
            finalizeOpenTranscriptTurn()
            let interrupted = activeAudioIO?.interruptPlayback() ?? (itemID: nil, playedMs: 0)
            if activeProtocol?.isRealtimeDialect == true, let itemID = interrupted.itemID {
                try? await session.send(.cancelActiveResponse)
                if activeProtocol == .openAIRealtime || activeProtocol == .xAIRealtime {
                    try? await session.send(
                        .truncateOutputAudio(
                            itemID: itemID,
                            contentIndex: 0,
                            audioEndMs: interrupted.playedMs
                        )
                    )
                }
            }

        case .resumptionUpdated(let resumable, let newHandle):
            if resumable, let newHandle, !newHandle.isEmpty {
                latestValidResumptionHandle = newHandle
                canResumeFromLatest = true
            } else {
                canResumeFromLatest = false
            }

        case .goAway(let timeLeft):
            logs.info("LiveVoice", "Received Gemini goAway notice (timeLeft: \(timeLeft ?? "unknown")).")
            if activeProtocol == .geminiLive,
               canResumeFromLatest,
               let handle = latestValidResumptionHandle, !handle.isEmpty,
               let option = activeOption {
                canResumeFromLatest = false
                latestValidResumptionHandle = nil
                teardownTransportAndAudio(cancelEventTask: false)
                await connectSession(option: option, apiKey: activeAPIKey, resumptionHandle: handle, token: token)
            }

        case .toolCallsCancelled(let ids):
            let idSet = Set(ids)
            guard !idSet.isEmpty else { return }
            trackedDelegations.removeAll { entry in
                if case .toolCall(let callID, _) = entry.origin {
                    return idSet.contains(callID)
                }
                return false
            }
            pendingFeedbacks.removeAll { pending in
                if case .toolCall(let callID, _) = pending.origin {
                    return idSet.contains(callID)
                }
                return false
            }
            logs.info("LiveVoice", "Cancelled live tool feedback tracking for \(ids.joined(separator: ",")).")

        case .delegationSignaled(let delegationID, _, _, _):
            errorMessage = nil
            let prompt = Self.assembleGPTLiveDelegationPrompt(
                inputTranscript: pendingGPTLiveInputTranscript,
                outputTranscript: pendingGPTLiveOutputTranscript
            )
            guard !prompt.isEmpty else {
                try? await session.send(
                    .sendDelegationCommentary(
                        delegationID: delegationID,
                        text: "Ask the user to state the concrete task before delegating."
                    )
                )
                return
            }
            pendingGPTLiveInputTranscript = ""
            pendingGPTLiveOutputTranscript = ""
            await submitDelegation(
                origin: .gptLive(delegationID: delegationID),
                prompt: prompt,
                mode: .queue,
                session: session
            )

        case .toolCallCompleted(let callID, let name, let argumentsJSON, _):
            errorMessage = nil
            guard name == Self.dispatchTaskTool.name else {
                logs.info("LiveVoice", "Received unsupported live tool call '\(name)' (id: \(callID)).")
                let errPayload = Self.encodeJSONString(["error": "Unsupported live tool '\(name)'."])
                try? await session.send(.sendToolResult(callID: callID, name: name, outputJSON: errPayload))
                return
            }
            let parsed = Self.parseDispatchArguments(argumentsJSON)
            let modeLabel = (parsed.mode == .steerOrSend) ? "steer" : "queue"
            let promptPreview = Self.truncateSpokenSummary(parsed.prompt, maxLength: 80)
            logs.info("LiveVoice", "Received live tool call '\(name)' (id: \(callID), mode: \(modeLabel), prompt: \(promptPreview)).")
            guard !parsed.prompt.isEmpty else {
                let errPayload = Self.encodeJSONString(["error": "Missing non-empty 'prompt' for dispatch_task."])
                try? await session.send(.sendToolResult(callID: callID, name: name, outputJSON: errPayload))
                return
            }
            let origin: DelegationOrigin = (activeProtocol?.isRealtimeDialect == true)
                ? .realtimeAsync(callID: callID, name: name)
                : .toolCall(callID: callID, name: name)
            await submitDelegation(
                origin: origin,
                prompt: parsed.prompt,
                mode: parsed.mode,
                session: session
            )

        case .error(let code, let message):
            if activeProtocol?.isRealtimeDialect == true, code == "response_cancel_not_active" {
                logs.info("LiveVoice", "Ignoring benign response_cancel_not_active race from OpenAI Realtime.")
                return
            }
            let secrets = activeOption.map { LiveVoiceTransportHelpers.secretsList(provider: $0.provider, apiKey: activeAPIKey) } ?? []
            let safe = SecretMasker.redact(message, secrets: secrets)
            let formatted = code.map { "[\($0)] \(safe)" } ?? safe
            errorMessage = formatted
            logs.error("LiveVoice", "Live voice server error: \(formatted)")

        case .unknown:
            break
        }
    }

    private func submitDelegation(
        origin: DelegationOrigin,
        prompt: String,
        mode: ConversationInteractionService.Mode,
        session: any LiveVoiceSession
    ) async {
        let admission = interaction.submit(
            ConversationInteractionService.Input(
                conversationID: boundConversationID,
                projectID: boundProjectID,
                text: prompt,
                mode: mode
            )
        )

        switch admission {
        case .started(let convID, let runID, let messageID):
            boundConversationID = convID
            trackedDelegations.append(
                TrackedDelegation(origin: origin, conversationID: convID, messageID: messageID, runID: runID)
            )
            lastStatusNotice = String(localized: "Background task started")
            logs.info("LiveVoice", "Delegated task started run '\(runID.uuidString)'.")
            await acknowledgeRealtimeAsyncIfNeeded(origin: origin, statusLabel: "started", session: session)

        case .queued(let convID, let messageID):
            boundConversationID = convID
            trackedDelegations.append(
                TrackedDelegation(origin: origin, conversationID: convID, messageID: messageID, runID: nil)
            )
            lastStatusNotice = String(localized: "Background task queued")
            logs.info("LiveVoice", "Delegated task queued message '\(messageID.uuidString)'.")
            await acknowledgeRealtimeAsyncIfNeeded(origin: origin, statusLabel: "queued", session: session)

        case .steered(let convID, let messageID):
            boundConversationID = convID
            if let activeRun = runs.run(for: convID), !activeRun.status.isTerminal {
                trackedDelegations.append(
                    TrackedDelegation(origin: origin, conversationID: convID, messageID: messageID, runID: activeRun.id)
                )
                await acknowledgeRealtimeAsyncIfNeeded(origin: origin, statusLabel: "steered", session: session)
            } else {
                let summary = "Added your instruction to the active task."
                if case .realtimeAsync(let callID, let name) = origin {
                    let payload = Self.encodeJSONString(["result": summary])
                    try? await session.send(.sendToolResult(callID: callID, name: name, outputJSON: payload))
                } else {
                    await deliverDelegationFeedback(
                        origin: origin,
                        summary: summary,
                        session: session
                    )
                }
            }
            lastStatusNotice = String(localized: "Redirected active background task")

        case .committedNotStarted(let convID, _):
            boundConversationID = convID
            let summary = "The request was saved, but the background run did not start."
            if case .realtimeAsync(let callID, let name) = origin {
                let payload = Self.encodeJSONString(["result": summary])
                try? await session.send(.sendToolResult(callID: callID, name: name, outputJSON: payload))
            } else {
                await deliverDelegationFeedback(
                    origin: origin,
                    summary: summary,
                    session: session
                )
            }

        case .compacting(let convID):
            boundConversationID = convID
            let summary = "Conversation is compacting; please retry in a moment."
            if case .realtimeAsync(let callID, let name) = origin {
                let payload = Self.encodeJSONString(["result": summary])
                try? await session.send(.sendToolResult(callID: callID, name: name, outputJSON: payload))
            } else {
                await deliverDelegationFeedback(
                    origin: origin,
                    summary: summary,
                    session: session
                )
            }

        case .refused(let refusal):
            let reason = refusal.errorDescription ?? "Task could not be started."
            let summary = "Cannot start background task: \(reason)"
            if case .realtimeAsync(let callID, let name) = origin {
                let payload = Self.encodeJSONString(["result": summary])
                try? await session.send(.sendToolResult(callID: callID, name: name, outputJSON: payload))
            } else {
                await deliverDelegationFeedback(
                    origin: origin,
                    summary: summary,
                    session: session
                )
            }
        }
    }

    private func acknowledgeRealtimeAsyncIfNeeded(
        origin: DelegationOrigin,
        statusLabel: String,
        session: any LiveVoiceSession
    ) async {
        guard case .realtimeAsync(let callID, let name) = origin else { return }
        let ackPayload = Self.encodeJSONString([
            "status": statusLabel,
            "message": "Background task accepted. Briefly tell the user you are handling it and continue conversing.",
        ])
        try? await session.send(.sendToolResult(callID: callID, name: name, outputJSON: ackPayload))
    }

    private func ensureObserversRegistered() {
        if runSubscription == nil {
            runSubscription = runs.observe { [weak self] event in
                self?.handleRunEvent(event)
            }
        }
        if approvalObserverID == nil {
            approvalObserverID = permissions.addApprovalObserver { [weak self] approval in
                self?.handleApprovalPresented(approval)
            }
        }
    }

    private func teardownObservers() {
        runSubscription?.cancel()
        runSubscription = nil
        if let approvalObserverID {
            permissions.removeApprovalObserver(approvalObserverID)
            self.approvalObserverID = nil
        }
    }

    private func handleRunEvent(_ event: ConversationRunEvent) {
        switch event {
        case .messagesChanged(let conversationID), .turnStarted(let conversationID, _):
            bindQueuedDelegationsIfStarted(conversationID: conversationID)

        case .runFinished(let conversationID, let runID, let status, let error):
            bindQueuedDelegationsIfStarted(conversationID: conversationID)
            let matchedIndexes = trackedDelegations.indices.filter { idx in
                let entry = trackedDelegations[idx]
                return entry.conversationID == conversationID && entry.runID == runID
            }
            if !matchedIndexes.isEmpty {
                let matched = matchedIndexes.map { trackedDelegations[$0] }
                for idx in matchedIndexes.reversed() {
                    trackedDelegations.remove(at: idx)
                }

                let summary = summarizeRunOutcome(
                    conversationID: conversationID,
                    status: status,
                    error: error
                )
                switch status {
                case .completed:
                    lastStatusNotice = String(localized: "Background task finished")
                case .failed:
                    lastStatusNotice = String(localized: "Background task failed")
                case .cancelled, .interrupted:
                    lastStatusNotice = String(localized: "Background task stopped")
                case .queued, .running, .paused:
                    lastStatusNotice = String(localized: "Background task updated")
                }
                for delegation in matched {
                    deliverOrBufferFeedback(origin: delegation.origin, summary: summary)
                }
            }

            // ConversationRunCoordinator suspends the queue when a run terminates abnormally (cancelled/failed/interrupted)
            // or completes with a pending pause request, setting isQueueSuspended AFTER publish(.runFinished).
            let hasQueued = trackedDelegations.contains { $0.conversationID == conversationID && $0.runID == nil }
            if hasQueued {
                if status == .failed || status == .cancelled || status == .interrupted {
                    failSuspendedQueuedDelegations(
                        conversationID: conversationID,
                        reason: "Earlier task \(status.rawValue); queued background task was paused."
                    )
                } else if status == .completed {
                    Task { @MainActor [weak self] in
                        guard let self, self.runs.isQueueSuspended[conversationID] == true else { return }
                        self.failSuspendedQueuedDelegations(
                            conversationID: conversationID,
                            reason: "Queue was paused; queued background task did not start."
                        )
                    }
                }
            }

        case .reasoningDelta, .textDelta, .toolCallAccumulated, .toolUpdated, .toolOutcome, .assistantCompleted, .providerHistoryUpdated:
            break
        }
    }

    private func failSuspendedQueuedDelegations(conversationID: UUID, reason: String) {
        let queuedIndexes = trackedDelegations.indices.filter { idx in
            trackedDelegations[idx].conversationID == conversationID && trackedDelegations[idx].runID == nil
        }
        guard !queuedIndexes.isEmpty else { return }
        let items = queuedIndexes.map { trackedDelegations[$0] }
        for idx in queuedIndexes.reversed() {
            trackedDelegations.remove(at: idx)
        }
        lastStatusNotice = reason
        for entry in items {
            deliverOrBufferFeedback(origin: entry.origin, summary: reason)
        }
    }

    private func deliverOrBufferFeedback(origin: DelegationOrigin, summary: String) {
        if let session = activeSession {
            if origin.isRealtimeAsync && isAssistantTurnActive {
                if pendingFeedbacks.count >= 16 {
                    pendingFeedbacks.removeFirst()
                }
                pendingFeedbacks.append(PendingDelegationFeedback(origin: origin, summary: summary))
                return
            }
            Task { @MainActor [weak self] in
                await self?.deliverDelegationFeedback(
                    origin: origin,
                    summary: summary,
                    session: session
                )
            }
        } else if state.isSessionLive {
            if pendingFeedbacks.count >= 16 {
                pendingFeedbacks.removeFirst()
            }
            pendingFeedbacks.append(PendingDelegationFeedback(origin: origin, summary: summary))
        }
    }

    private func flushPendingFeedbacks(to session: any LiveVoiceSession) async {
        guard !pendingFeedbacks.isEmpty else { return }
        let queued = pendingFeedbacks
        pendingFeedbacks.removeAll()
        for item in queued {
            guard activeSession === session else { break }
            await deliverDelegationFeedback(origin: item.origin, summary: item.summary, session: session)
        }
    }

    private func bindQueuedDelegationsIfStarted(conversationID: UUID) {
        guard let activeRun = runs.run(for: conversationID), !activeRun.status.isTerminal,
              let ownerMessageID = runs.runOwnerMessageIDs[activeRun.id] else {
            return
        }
        for idx in trackedDelegations.indices {
            if trackedDelegations[idx].conversationID == conversationID,
               trackedDelegations[idx].runID == nil,
               trackedDelegations[idx].messageID == ownerMessageID {
                trackedDelegations[idx].runID = activeRun.id
            }
        }
    }

    private func handleApprovalPresented(_ approval: PendingApproval) {
        let matchesSession = (approval.conversationID != nil && approval.conversationID == boundConversationID)
            || (approval.runID != nil && trackedDelegations.contains(where: { $0.runID == approval.runID }))
        guard matchesSession else { return }

        let notice = "Waiting for on-screen approval: \(approval.toolName)"
        lastStatusNotice = notice

        guard let session = activeSession, let proto = activeProtocol else { return }
        let spokenPrompt = "The background task is waiting for your on-screen permission approval for \(approval.toolName). Please briefly let the user know."

        Task {
            switch proto {
            case .openAIGPTLive:
                let firstGPTLiveID: String? = trackedDelegations.compactMap { entry in
                    if case .gptLive(let id) = entry.origin { return id }
                    return nil
                }.first
                try? await session.send(.sendDelegationCommentary(delegationID: firstGPTLiveID, text: spokenPrompt))
            case .geminiLive, .openAIRealtime, .xAIRealtime, .qwenOmniRealtime:
                try? await session.send(.sendText(spokenPrompt))
            }
        }
    }

    private func deliverDelegationFeedback(
        origin: DelegationOrigin,
        summary: String,
        session: any LiveVoiceSession
    ) async {
        do {
            switch origin {
            case .gptLive(let delegationID):
                try await session.send(.sendDelegationCommentary(delegationID: delegationID, text: summary))
            case .toolCall(let callID, let name):
                let payload = Self.encodeJSONString(["result": summary])
                try await session.send(.sendToolResult(callID: callID, name: name, outputJSON: payload))
            case .realtimeAsync:
                try await session.send(.sendText("[Background task finished] \(summary)\nBriefly share this result with the user."))
            }
            logs.info("LiveVoice", "Delivered delegation feedback (\(summary.count) chars).")
        } catch {
            let secrets = activeOption.map { LiveVoiceTransportHelpers.secretsList(provider: $0.provider, apiKey: activeAPIKey) } ?? []
            let safe = SecretMasker.redact(error.localizedDescription, secrets: secrets)
            logs.error("LiveVoice", "Failed to deliver delegation feedback: \(safe)")
        }
    }

    private func summarizeRunOutcome(
        conversationID: UUID,
        status: ConversationRunStatus,
        error: String?
    ) -> String {
        let assistantText = runs.conversationMessages(for: conversationID)
            .last(where: { $0.role == .assistant && !$0.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })?
            .content
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let sanitized = VoiceTextSanitizer.sanitize(assistantText)
        let bounded = Self.truncatePreservingLines(sanitized, maxLength: 4000)

        switch status {
        case .completed:
            if !bounded.isEmpty { return bounded }
            if !assistantText.isEmpty {
                return "Background task completed with code or structured output. Check the conversation for details."
            }
            return "Background task completed."
        case .failed:
            let errText = Self.truncateSpokenSummary(error ?? "Unknown error", maxLength: 100)
            return bounded.isEmpty ? "Background task failed: \(errText)" : "Background task failed (\(errText)): \(bounded)"
        case .cancelled, .interrupted:
            return "Background task was stopped."
        case .queued, .running, .paused:
            return bounded.isEmpty ? "Background task updated." : bounded
        }
    }

    private func teardownTransportAndAudio(cancelEventTask: Bool = true) {
        if cancelEventTask {
            eventTask?.cancel()
        }
        eventTask = nil
        audioSendContinuation?.finish()
        audioSendContinuation = nil
        audioSendTask?.cancel()
        audioSendTask = nil
        activeAudioIO?.onInputAudioChunk = nil
        activeAudioIO?.onAudioError = nil
        activeAudioIO?.onAudioLevel = nil
        activeAudioIO?.stop()
        activeAudioIO = nil
        inputAudioLevel = 0
        outputAudioLevel = 0
        activeSession?.close()
        activeSession = nil
    }

    private func failSession(reason: String) {
        sessionToken &+= 1
        connectTask?.cancel()
        connectTask = nil
        teardownTransportAndAudio()
        teardownObservers()
        persistTranscriptIfNeeded()
        errorMessage = reason
        state = .disconnected(reason)
        logs.error("LiveVoice", "Live voice session disconnected: \(reason)")
    }

    private func persistTranscriptIfNeeded() {
        guard !hasPersistedCurrentCall else { return }
        let validTurns = transcriptTurns.compactMap { turn -> VoiceCallTurn? in
            let trimmed = turn.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            let speaker: VoiceCallTurn.Speaker = turn.speaker == .user ? .user : .assistant
            return VoiceCallTurn(id: turn.id, speaker: speaker, text: trimmed, timestamp: turn.timestamp)
        }
        guard !validTurns.isEmpty else { return }
        guard let conversations,
              let convID = boundConversationID ?? conversations.activeConversationID else {
            return
        }
        hasPersistedCurrentCall = true

        let afterMessageID = runs.conversationMessages(for: convID).last?.id
            ?? conversations.conversations.first(where: { $0.id == convID })?.messages.last?.id
        let startedAt = sessionStartedAt ?? validTurns.first?.timestamp ?? Date()
        let endedAt = Date()
        let modelName = activeModelName ?? activeProtocol?.displayName ?? String(localized: "Live Voice")

        let draft = VoiceCallRecord(
            afterMessageID: afterMessageID,
            artifactID: nil,
            startedAt: startedAt,
            endedAt: endedAt,
            modelName: modelName,
            turns: validTurns
        )

        var savedArtifactID: UUID?
        if let artifacts, let markdownData = draft.markdownDocument().data(using: .utf8) {
            let formatter = DateFormatter()
            formatter.dateFormat = "HHmm"
            let filename = "voice-transcript-\(formatter.string(from: startedAt)).md"
            do {
                let descriptor = try artifacts.save(
                    data: markdownData,
                    conversationID: convID,
                    filename: filename,
                    mimeType: "text/markdown",
                    producerProvenance: .hostAcquisition,
                    retentionClass: .conversationRetained
                )
                savedArtifactID = descriptor.artifactID
            } catch {
                logs.error("LiveVoice", "Failed to save voice transcript artifact: \(error.localizedDescription)")
            }
        }

        let finalRecord = VoiceCallRecord(
            id: draft.id,
            afterMessageID: draft.afterMessageID,
            artifactID: savedArtifactID,
            startedAt: draft.startedAt,
            endedAt: draft.endedAt,
            modelName: draft.modelName,
            turns: draft.turns
        )
        conversations.recordVoiceCall(id: convID, record: finalRecord)
    }

    private func resetEphemeralState() {
        isMuted = false
        sessionStartedAt = nil
        hasPersistedCurrentCall = false
        activeOption = nil
        activeAPIKey = nil
        activeProtocol = nil
        activeModelName = nil
        activeEntryID = nil
        latestValidResumptionHandle = nil
        canResumeFromLatest = false
        pendingGPTLiveInputTranscript = ""
        pendingGPTLiveOutputTranscript = ""
        isAssistantTurnActive = false
        pendingFeedbacks = []
        trackedDelegations = []
        lastStatusNotice = nil
        errorMessage = nil
        inputTranscript = ""
        outputTranscript = ""
        transcriptTurns = []
        lastTranscriptSpeaker = nil
        inputAudioLevel = 0
        outputAudioLevel = 0
    }

    private func appendTurnDelta(speaker: TranscriptSpeaker, delta: String) {
        guard !delta.isEmpty else { return }
        if var last = transcriptTurns.last, last.speaker == speaker, !last.isFinal {
            last.text = Self.appendBoundedTranscript(last.text, delta: delta, limit: 1200)
            transcriptTurns[transcriptTurns.count - 1] = last
            return
        }
        if !transcriptTurns.isEmpty {
            transcriptTurns[transcriptTurns.count - 1].isFinal = true
        }
        transcriptTurns.append(LiveVoiceTranscriptTurn(speaker: speaker, text: delta, isFinal: false))
        if transcriptTurns.count > 500 {
            transcriptTurns.removeFirst(transcriptTurns.count - 500)
        }
    }

    private func finalizeOpenTranscriptTurn() {
        if !transcriptTurns.isEmpty {
            transcriptTurns[transcriptTurns.count - 1].isFinal = true
        }
    }

    private func recentConversationContextSummary(conversationID: UUID?) -> String {
        guard let conversationID else { return "" }
        let titleLine = runs.conversationTitle(for: conversationID).map { "Conversation title: \($0)" }
        let recent = runs.conversationMessages(for: conversationID)
            .filter { ($0.role == .user || $0.role == .assistant) && !$0.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .suffix(6)

        var lines: [String] = []
        for message in recent {
            let sanitized = VoiceTextSanitizer.sanitize(message.content)
            let compact = Self.truncatePreservingLines(sanitized, maxLength: 600)
            guard !compact.isEmpty else { continue }
            let speaker = message.role == .user ? "User" : "Assistant"
            lines.append("\(speaker): \(compact)")
        }

        var total = 0
        var keptReversed: [String] = []
        let bodyBudget = 2400 - (titleLine.map { $0.count + 1 } ?? 0)
        for line in lines.reversed() {
            let cost = line.count + (keptReversed.isEmpty ? 0 : 1)
            if !keptReversed.isEmpty && total + cost > bodyBudget {
                break
            }
            keptReversed.append(line)
            total += cost
        }
        var sections: [String] = []
        if let titleLine {
            sections.append(titleLine)
        }
        sections.append(contentsOf: keptReversed.reversed())
        return String(sections.joined(separator: "\n").suffix(2400))
    }

    private static func systemInstruction(
        for proto: LiveVoiceProtocol,
        language: LiveVoiceLanguage,
        capabilitiesSummary: String,
        recentContextSummary: String = ""
    ) -> String {
        var sections: [String] = []
        let pronunciationRule = #"Pronounce "Limare" as "lih-MAIR" (IPA: /lɪˈmɛər/, roughly "利-梅尔" in Chinese); never pronounce a separate trailing "-re" syllable."#
        switch proto {
        case .openAIGPTLive:
            sections.append("""
            You are Limare's concise real-time voice front-end. \(pronunciationRule) Keep spoken replies brief and conversational, and never fabricate outputs or observations. \
            Answer casual conversation and general knowledge directly. Whenever a user request requires external tools, live or real-time information, local environment access, or multi-step execution beyond your own audio model, never refuse by claiming you cannot do it — immediately trigger client delegation so Limare's background agent executes it, and briefly tell the user you are handling it. \
            When a background task returns a detailed result, summarize the key points naturally in speech and use the full returned content to answer follow-up questions.
            """)
        case .geminiLive, .openAIRealtime, .xAIRealtime, .qwenOmniRealtime:
            sections.append("""
            You are Limare's concise real-time voice front-end. \(pronunciationRule) Keep spoken replies brief and conversational, and never fabricate outputs or observations. \
            Answer casual conversation and general knowledge directly. Whenever a user request requires external tools, live or real-time information, local environment access, or multi-step execution beyond your own audio model, never refuse by claiming you cannot do it — immediately call dispatch_task so Limare's background agent executes it, and briefly tell the user you are handling it. \
            While a dispatch_task is already running, do not repeatedly call dispatch_task for the same request; if the user corrects or narrows an in-flight request, pass mode: "steer" instead of queueing duplicates. \
            When a background task returns a detailed result, summarize the key points naturally in speech and use the full returned content to answer follow-up questions.
            """)
        }

        let trimmedCaps = capabilitiesSummary.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedCaps.isEmpty {
            sections.append("Background agent capabilities currently available:\n\(trimmedCaps)")
        }
        let trimmedContext = recentContextSummary.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedContext.isEmpty {
            sections.append("Recent conversation context (most recent turns in this chat):\n\(trimmedContext)")
        }
        if let langName = language.resolvedInstructionLanguageName {
            sections.append("RESPOND IN \(langName). Unless the user explicitly asks to switch languages, speak and respond in \(langName).")
        }
        return sections.joined(separator: "\n\n")
    }

    private static func appendBoundedTranscript(_ current: String, delta: String, limit: Int = 2000) -> String {
        let updated = current + delta
        if updated.count <= limit { return updated }
        return String(updated.suffix(limit))
    }

    private static func assembleGPTLiveDelegationPrompt(inputTranscript: String, outputTranscript: String) -> String {
        let userText = inputTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        if !userText.isEmpty {
            return String(userText.suffix(800))
        }
        return String(outputTranscript.trimmingCharacters(in: .whitespacesAndNewlines).suffix(400))
    }

    private static func parseDispatchArguments(_ json: String) -> (prompt: String, mode: ConversationInteractionService.Mode) {
        guard let data = json.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return ("", .queue)
        }
        let prompt = (obj["prompt"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let modeRaw = (obj["mode"] as? String)?.lowercased() ?? "queue"
        let mode: ConversationInteractionService.Mode = (modeRaw == "steer") ? .steerOrSend : .queue
        return (prompt, mode)
    }

    private static func truncatePreservingLines(_ text: String, maxLength: Int) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > maxLength else { return trimmed }
        return String(trimmed.prefix(max(0, maxLength - 1))) + "…"
    }

    private static func truncateSpokenSummary(_ text: String, maxLength: Int) -> String {
        let singleLine = text
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard singleLine.count > maxLength else { return singleLine }
        return String(singleLine.prefix(max(0, maxLength - 1))) + "…"
    }

    private static func encodeJSONString(_ obj: [String: Any]) -> String {
        guard JSONSerialization.isValidJSONObject(obj),
              let data = try? JSONSerialization.data(withJSONObject: obj, options: [.withoutEscapingSlashes]),
              let str = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return str
    }
}
