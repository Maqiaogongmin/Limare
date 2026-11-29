import SwiftUI
#if canImport(AppKit)
import AppKit
import UniformTypeIdentifiers
#endif

struct VoiceServiceDetailView: View {
    @Environment(AppState.self) private var appState

    let profile: SpeechServiceProfile
    let isNew: Bool
    let initialStatus: (kind: InlineStatusKind, text: String)?
    let onSaved: (UUID) -> Void
    let onCancelNew: () -> Void
    let onDeleted: () -> Void

    @State private var draft: SpeechServiceProfile
    @State private var pendingAPIKey = ""
    @State private var statusMessage: (kind: InlineStatusKind, text: String)?
    @State private var openDropdown: DropdownKind?
    @State private var isAdvancedExpanded = false
    @State private var commonHeaderRows: [HeaderRow] = []
    @State private var customAuthHeaderName = ""
    @State private var authKind: AuthKind = .bearer

    // Discovered models per capability (strictly in-memory)
    @State private var discoveredLiveModels: [DiscoveredSpeechModel] = []
    @State private var discoveredASRModels: [DiscoveredSpeechModel] = []
    @State private var discoveredTTSModels: [DiscoveredSpeechModel] = []
    @State private var fetchingModelsFor: ModelCapability?
    @State private var fetchModelsTask: Task<Void, Never>?

    // Live tests
    @State private var isTestingLiveConnection = false
    @State private var liveTestTask: Task<Void, Never>?

    // TTS preview (used only when TTS spec has no {{voice}} field)
    @State private var isPreviewingTTS = false
    @State private var previewTask: Task<Void, Never>?
    @State private var previewPlayer = AudioDataPlayer()

    // ASR real-mic test
    @State private var isRecordingASRTest = false
    @State private var isTranscribingASRTest = false
    @State private var asrTestTranscript: String?
    @State private var asrTestTask: Task<Void, Never>?
    @State private var asrTimeoutTask: Task<Void, Never>?
    @State private var asrRecorder = MicrophoneRecorder()

    // Spec editor & delete confirmation
    @State private var showSpecEditor = false
    @State private var specEditorText = ""
    @State private var specEditorError: String?
    @State private var confirmDelete = false

    private let httpClient = DeclarativeSpeechHTTPClient()
    private let micAuthorizer = MacMicrophonePermissionAuthorizer()

    private enum DropdownKind: Hashable {
        case provider
        case language
        case liveProtocol
        case liveModel
        case liveVoice
        case asrModel
        case ttsModel
        case ttsVoice
        case authScheme
    }

    private enum VoiceDropdownTarget {
        case live
        case tts
    }

    private enum CredentialMode: Hashable {
        case existingProvider
        case customAPIKey
        case none
    }

    private enum ModelCapability: Hashable {
        case live
        case asr
        case tts
    }

    private enum AuthKind: String, CaseIterable, Hashable {
        case bearer
        case token
        case header
        case none

        var displayName: String {
            switch self {
            case .bearer: return String(localized: "Bearer Token")
            case .token: return String(localized: "Token Header")
            case .header: return String(localized: "Custom Header")
            case .none: return String(localized: "None")
            }
        }
    }

    private struct HeaderRow: Identifiable, Equatable {
        let id: UUID
        var name: String
        var value: String

        init(id: UUID = UUID(), name: String = "", value: String = "") {
            self.id = id
            self.name = name
            self.value = value
        }
    }

    init(
        profile: SpeechServiceProfile,
        isNew: Bool,
        initialStatus: (kind: InlineStatusKind, text: String)? = nil,
        onSaved: @escaping (UUID) -> Void,
        onCancelNew: @escaping () -> Void,
        onDeleted: @escaping () -> Void
    ) {
        self.profile = profile
        self.isNew = isNew
        self.initialStatus = initialStatus
        self.onSaved = onSaved
        self.onCancelNew = onCancelNew
        self.onDeleted = onDeleted
        _draft = State(initialValue: profile)
        _statusMessage = State(initialValue: initialStatus)
    }

    private var store: SpeechServiceProfileStore { appState.speechServices }

    private var eligibleProviders: [ProviderConfiguration] {
        appState.providers.providers.filter { $0.authenticationMode != .oauth }
    }

    private var hasUnsavedChanges: Bool {
        if isNew { return true }
        if !pendingAPIKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return true }
        guard let saved = store.profile(id: profile.id) else { return true }
        return draft != saved
    }

    private var canSave: Bool {
        !draft.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && hasUnsavedChanges
    }

    var body: some View {
        SettingsPage {
            detailHeader

            if let statusMessage {
                InlineStatus(kind: statusMessage.kind, message: "\(statusMessage.text)")
            }

            connectionSection
                .zIndex((openDropdown == .provider || openDropdown == .language) ? 40 : 10)

            if draft.live != nil {
                liveSection
                    .zIndex((openDropdown == .liveProtocol || openDropdown == .liveModel || openDropdown == .liveVoice) ? 40 : 10)
            }

            if draft.asr != nil {
                asrSection
                    .zIndex(openDropdown == .asrModel ? 40 : 10)
            }

            if draft.tts != nil {
                ttsSection
                    .zIndex((openDropdown == .ttsModel || openDropdown == .ttsVoice) ? 40 : 10)
            }

            advancedSection
                .zIndex(openDropdown == .authScheme ? 40 : 10)

            if openDropdown == .liveVoice || openDropdown == .ttsVoice {
                Color.clear
                    .frame(height: 280)
                    .allowsHitTesting(false)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture {
            if openDropdown != nil {
                openDropdown = nil
            }
        }
        .onKeyPress(.escape) {
            guard openDropdown != nil else { return .ignored }
            openDropdown = nil
            return .handled
        }
        .onAppear {
            syncAuthState(from: draft.authScheme)
            syncDraftToHeaders()
        }
        .onDisappear {
            cancelAllOperations()
            openDropdown = nil
        }
        .confirmationDialog(
            "Delete this voice service and its stored API key?",
            isPresented: $confirmDelete,
            titleVisibility: .visible
        ) {
            Button("Delete", role: .destructive) {
                cancelAllOperations()
                store.delete(id: profile.id)
                onDeleted()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("If this service used a custom API key, that key will be removed from Limare private storage.")
        }
        .sheet(isPresented: $showSpecEditor) {
            specEditorSheet
        }
    }

    // MARK: - Header (Save / Cancel only)

    private var detailHeader: some View {
        let isActiveLive = !isNew && store.activeLiveProfileID == profile.id
        let isActiveASR = !isNew && store.activeASRProfileID == profile.id
        let isActiveTTS = !isNew && store.activeTTSProfileID == profile.id
        let resolvedURL = store.resolvedBaseURL(for: draft, providers: appState.providers)

        return HStack(alignment: .center) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: AppSpacing.small) {
                    Text(draft.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                         ? String(localized: "New Voice Service")
                         : draft.name)
                        .font(.title2.weight(.bold))
                        .foregroundStyle(AppColors.textPrimary)

                    if isNew {
                        SettingsBadge("Draft")
                    } else {
                        if isActiveLive {
                            SettingsBadge("Live", tone: .positive)
                        }
                        if isActiveASR {
                            SettingsBadge("Input", tone: .positive)
                        }
                        if isActiveTTS {
                            SettingsBadge("Output", tone: .positive)
                        }
                    }
                }

                Text(resolvedURL.isEmpty ? String(localized: "Configure voice service endpoint") : resolvedURL)
                    .font(.caption)
                    .foregroundStyle(AppColors.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer()

            HStack(spacing: AppSpacing.small) {
                if isNew {
                    Button("Cancel") {
                        cancelAllOperations()
                        onCancelNew()
                    }
                    .buttonStyle(.settingsOutline)
                }

                Button("Save") {
                    saveDraft()
                }
                .buttonStyle(.charcoalProminent)
                .disabled(!canSave)
            }
        }
    }

    // MARK: - Connection Section

    private var connectionSection: some View {
        SettingsSection(title: "Connection") {
            FormField("Name") {
                TextField("e.g. Fish Audio", text: $draft.name)
                    .settingsFieldWell()
            }

            FormField("Credentials") {
                SettingsSegmentedPicker(
                    selection: Binding<CredentialMode>(
                        get: { credentialMode(for: draft.credentialSource) },
                        set: { switchCredentialMode($0) }
                    ),
                    options: [
                        (value: .existingProvider, title: String(localized: "Existing Provider")),
                        (value: .customAPIKey, title: String(localized: "Custom API Key")),
                        (value: .none, title: String(localized: "None")),
                    ]
                )
                .frame(maxWidth: .infinity)
            }

            switch draft.credentialSource {
            case .existingProvider(let selectedPID):
                if let matched = appState.providers.providers.first(where: { $0.id == selectedPID }) {
                    if matched.authenticationMode == .oauth {
                        InlineStatus(
                            kind: .warning,
                            message: "'\(matched.name)' uses OAuth, which cannot authorize third-party speech APIs. Select an API-key provider or switch to Custom API Key."
                        )
                    }
                    providerPickerRow(selectedID: selectedPID, currentLabel: matched.name.isEmpty ? matched.baseURL : matched.name)
                    FormField("Inherited Endpoint") {
                        Text(matched.baseURL)
                            .font(AppTypography.interfaceCaption)
                            .foregroundStyle(AppColors.textSecondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                } else {
                    InlineStatus(
                        kind: .warning,
                        message: "The referenced provider was deleted. Choose an existing API-key provider below or switch to Custom API Key."
                    )
                    providerPickerRow(selectedID: selectedPID, currentLabel: String(localized: "Missing Provider — Choose One"))
                }

            case .customAPIKey:
                FormField("Base URL") {
                    TextField("https://api.example.com", text: $draft.baseURL)
                        .settingsFieldWell()
                }

                if draft.authScheme != .none {
                    FormField("API Key") {
                        SecureField(
                            draft.hasStoredAPIKey
                                ? "Saved in Limare private storage (leave blank to keep)"
                                : "Enter API key",
                            text: $pendingAPIKey
                        )
                        .settingsFieldWell()
                    }
                }

            case .none:
                FormField("Base URL") {
                    TextField("http://127.0.0.1:8080", text: $draft.baseURL)
                        .settingsFieldWell()
                }
            }

            FormField("Language") {
                inlineSelectField(
                    kind: .language,
                    selectedText: draft.language.displayName
                ) {
                    dropdownPanel(maxHeight: 180) {
                        ForEach(LiveVoiceLanguage.allCases, id: \.self) { lang in
                            InlineDropdownOptionRow(
                                title: lang.displayName,
                                isSelected: draft.language == lang
                            ) {
                                draft.language = lang
                                openDropdown = nil
                            }
                        }
                    }
                }
            }
            .zIndex(openDropdown == .language ? 50 : 0)
        }
    }

    // MARK: - Live Voice Section

    @ViewBuilder
    private var liveSection: some View {
        if let liveSpec = draft.live {
            let isActiveLive = !isNew && store.activeLiveProfileID == profile.id
            let modelOptions = mergedModelOptions(
                presetSuggested: SpeechServicePresetCatalog.suggestedModels(
                    forPresetID: draft.presetID,
                    capabilityBase: liveSpec.suggestedModels,
                    keyPath: \.liveModels
                ),
                discovered: discoveredLiveModels
            )
            let currentLiveModel = draft.selectedLiveModel.trimmingCharacters(in: .whitespacesAndNewlines)

            SettingsSection(title: "Live Voice", trailing: {
                if !isNew {
                    Button(isActiveLive ? "Using Live" : "Use Live") {
                        let nextID: UUID? = isActiveLive ? nil : profile.id
                        store.setActiveLive(id: nextID)
                        appState.liveVoice.selectedEntryID = nextID.map { "profile:\($0.uuidString)" }
                    }
                    .buttonStyle(.settingsOutline)
                }
            }) {
                if liveSpec.protocolKind == .openAIRealtime || liveSpec.protocolKind == .openAIGPTLive || draft.presetID == nil {
                    FormField("Protocol", caption: "\(liveSpec.protocolKind.protocolSummary)") {
                        inlineSelectField(
                            kind: .liveProtocol,
                            selectedText: liveSpec.protocolKind.displayName
                        ) {
                            dropdownPanel(maxHeight: 160) {
                                ForEach(liveProtocolChoices(for: liveSpec), id: \.self) { proto in
                                    InlineDropdownOptionRow(
                                        title: proto.displayName,
                                        isSelected: liveSpec.protocolKind == proto
                                    ) {
                                        var updatedLive = liveSpec
                                        updatedLive.protocolKind = proto
                                        draft.live = updatedLive
                                        openDropdown = nil
                                    }
                                }
                            }
                        }
                    }
                    .zIndex(openDropdown == .liveProtocol ? 50 : 0)
                }

                FormField("Live Model") {
                    HStack(spacing: AppSpacing.small) {
                        inlineComboField(
                            kind: .liveModel,
                            prompt: liveSpec.defaultModel,
                            text: $draft.selectedLiveModel,
                            chevronHelp: String(localized: "Available Live models")
                        ) {
                            dropdownPanel(maxHeight: 170) {
                                ForEach(modelOptions, id: \.self) { modelID in
                                    InlineDropdownOptionRow(
                                        title: modelID,
                                        isSelected: currentLiveModel == modelID
                                    ) {
                                        draft.selectedLiveModel = modelID
                                        syncOpenAILiveProtocol(for: modelID)
                                        openDropdown = nil
                                    }
                                }
                            }
                        }
                        .onChange(of: draft.selectedLiveModel) { _, newValue in
                            syncOpenAILiveProtocol(for: newValue)
                        }

                        if let modelList = liveSpec.modelList {
                            refreshModelsButton(capability: .live, baseOverride: liveSpec.baseURLOverride, spec: modelList)
                        }

                        Button {
                            testLiveConnection()
                        } label: {
                            if isTestingLiveConnection {
                                ProgressView().controlSize(.small)
                            } else {
                                Text("Test")
                            }
                        }
                        .buttonStyle(.settingsOutline)
                        .disabled(isTestingLiveConnection)
                        .fixedSize()
                    }
                }
                .zIndex(openDropdown == .liveModel ? 50 : 0)

                FormField("Live Voice", caption: liveVoiceCaption) {
                    inlineComboField(
                        kind: .liveVoice,
                        prompt: liveSpec.defaultVoice.isEmpty ? String(localized: "Voice ID") : liveSpec.defaultVoice,
                        text: manualLiveVoiceBinding,
                        chevronHelp: String(localized: "Available Live voices")
                    ) {
                        inlineVoiceDropdown(for: .live)
                    }
                }
                .zIndex(openDropdown == .liveVoice ? 50 : 0)
            }
        }
    }

    private var liveVoiceCaption: LocalizedStringKey? {
        if let label = draft.selectedLiveVoiceLabel?.trimmingCharacters(in: .whitespacesAndNewlines),
           !label.isEmpty,
           label != draft.selectedLiveVoice.trimmingCharacters(in: .whitespacesAndNewlines) {
            return "\(label)"
        }
        return nil
    }

    private var manualLiveVoiceBinding: Binding<String> {
        Binding<String>(
            get: { draft.selectedLiveVoice },
            set: { newValue in
                if draft.selectedLiveVoice != newValue {
                    draft.selectedLiveVoice = newValue
                    draft.selectedLiveVoiceLabel = nil
                }
            }
        )
    }

    private func syncOpenAILiveProtocol(for modelID: String) {
        guard var liveSpec = draft.live else { return }
        guard liveSpec.protocolKind == .openAIRealtime || liveSpec.protocolKind == .openAIGPTLive else { return }
        let trimmed = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let targetProtocol: LiveVoiceProtocol = OpenAIGPTLiveRouting.isGPTLiveModel(trimmed)
            ? .openAIGPTLive
            : .openAIRealtime
        if liveSpec.protocolKind != targetProtocol {
            liveSpec.protocolKind = targetProtocol
            draft.live = liveSpec
        }
    }

    private func liveProtocolChoices(for spec: DeclarativeLiveSpec) -> [LiveVoiceProtocol] {
        if draft.presetID == "openai" || spec.protocolKind == .openAIRealtime || spec.protocolKind == .openAIGPTLive {
            return [.openAIRealtime, .openAIGPTLive]
        }
        return LiveVoiceProtocol.allCases
    }

    // MARK: - ASR Section

    @ViewBuilder
    private var asrSection: some View {
        if let asrSpec = draft.asr {
            let isActiveASR = !isNew && store.activeASRProfileID == profile.id
            let modelOptions = mergedModelOptions(
                presetSuggested: SpeechServicePresetCatalog.suggestedModels(
                    forPresetID: draft.presetID,
                    capabilityBase: asrSpec.suggestedModels,
                    keyPath: \.asrModels
                ),
                discovered: discoveredASRModels
            )
            let currentASRModel = draft.selectedASRModel.trimmingCharacters(in: .whitespacesAndNewlines)

            SettingsSection(title: "Voice Input (ASR)", trailing: {
                if !isNew {
                    Button(isActiveASR ? "Using Input" : "Use Input") {
                        let nextID: UUID? = isActiveASR ? nil : profile.id
                        store.setActiveASR(id: nextID)
                        if nextID != nil {
                            appState.modelGroups.voiceInputGroupId = nil
                        }
                    }
                    .buttonStyle(.settingsOutline)
                }
            }) {
                if asrSpec.usesModelPlaceholder {
                    FormField("ASR Model") {
                        HStack(spacing: AppSpacing.small) {
                            inlineComboField(
                                kind: .asrModel,
                                prompt: asrSpec.defaultModel,
                                text: $draft.selectedASRModel,
                                chevronHelp: String(localized: "Available ASR models")
                            ) {
                                dropdownPanel(maxHeight: 160) {
                                    ForEach(modelOptions, id: \.self) { modelID in
                                        InlineDropdownOptionRow(
                                            title: modelID,
                                            isSelected: currentASRModel == modelID
                                        ) {
                                            draft.selectedASRModel = modelID
                                            openDropdown = nil
                                        }
                                    }
                                }
                            }

                            if let modelList = asrSpec.modelList {
                                refreshModelsButton(capability: .asr, baseOverride: asrSpec.baseURLOverride, spec: modelList)
                            }

                            asrTestButton
                        }
                    }
                    .zIndex(openDropdown == .asrModel ? 50 : 0)
                } else {
                    FormField("Test ASR") {
                        asrTestButton
                    }
                }

                if let asrTestTranscript, !asrTestTranscript.isEmpty {
                    InlineStatus(kind: .success, message: "“\(asrTestTranscript)”")
                }
            }
        }
    }

    private var asrTestButton: some View {
        Button {
            toggleRealMicASRTest(snapshot: draft)
        } label: {
            if isRecordingASRTest {
                Label("Stop & Transcribe", systemImage: "stop.circle.fill")
            } else if isTranscribingASRTest {
                Label("Transcribing…", systemImage: "waveform")
            } else {
                Label("Record & Test", systemImage: "mic.fill")
            }
        }
        .buttonStyle(.settingsOutline)
        .disabled(isTranscribingASRTest)
        .fixedSize()
    }

    // MARK: - TTS Section

    @ViewBuilder
    private var ttsSection: some View {
        if let ttsSpec = draft.tts {
            let isActiveTTS = !isNew && store.activeTTSProfileID == profile.id
            let modelOptions = mergedModelOptions(
                presetSuggested: SpeechServicePresetCatalog.suggestedModels(
                    forPresetID: draft.presetID,
                    capabilityBase: ttsSpec.suggestedModels,
                    keyPath: \.ttsModels
                ),
                discovered: discoveredTTSModels
            )
            let currentTTSModel = draft.selectedTTSModel.trimmingCharacters(in: .whitespacesAndNewlines)

            SettingsSection(title: "Voice Output (TTS)", trailing: {
                if !isNew {
                    Button(isActiveTTS ? "Using Output" : "Use Output") {
                        let nextID: UUID? = isActiveTTS ? nil : profile.id
                        store.setActiveTTS(id: nextID)
                        if nextID != nil {
                            appState.modelGroups.voiceOutputGroupId = nil
                        }
                    }
                    .buttonStyle(.settingsOutline)
                }
            }) {
                if ttsSpec.usesModelPlaceholder {
                    FormField("TTS Model") {
                        HStack(spacing: AppSpacing.small) {
                            inlineComboField(
                                kind: .ttsModel,
                                prompt: ttsSpec.defaultModel,
                                text: $draft.selectedTTSModel,
                                chevronHelp: String(localized: "Available TTS models")
                            ) {
                                dropdownPanel(maxHeight: 160) {
                                    ForEach(modelOptions, id: \.self) { modelID in
                                        InlineDropdownOptionRow(
                                            title: modelID,
                                            isSelected: currentTTSModel == modelID
                                        ) {
                                            draft.selectedTTSModel = modelID
                                            openDropdown = nil
                                        }
                                    }
                                }
                            }

                            if let modelList = ttsSpec.modelList {
                                refreshModelsButton(capability: .tts, baseOverride: ttsSpec.baseURLOverride, spec: modelList)
                            }
                        }
                    }
                    .zIndex(openDropdown == .ttsModel ? 50 : 0)
                }

                if ttsSpec.usesVoicePlaceholder {
                    FormField("Voice", caption: ttsVoiceCaption) {
                        inlineComboField(
                            kind: .ttsVoice,
                            prompt: ttsSpec.defaultVoice.isEmpty ? String(localized: "Voice ID") : ttsSpec.defaultVoice,
                            text: manualTTSVoiceBinding,
                            chevronHelp: String(localized: "Available TTS voices")
                        ) {
                            inlineVoiceDropdown(for: .tts)
                        }
                    }
                    .zIndex(openDropdown == .ttsVoice ? 50 : 0)
                } else {
                    FormField("Test TTS") {
                        Button {
                            toggleTTSPreview(snapshot: draft)
                        } label: {
                            Label(isPreviewingTTS ? "Stop" : "Preview", systemImage: isPreviewingTTS ? "stop.fill" : "play.fill")
                        }
                        .buttonStyle(.settingsOutline)
                    }
                }
            }
        }
    }

    private var ttsVoiceCaption: LocalizedStringKey? {
        if let label = draft.selectedVoiceLabel?.trimmingCharacters(in: .whitespacesAndNewlines),
           !label.isEmpty,
           label != draft.selectedVoice.trimmingCharacters(in: .whitespacesAndNewlines) {
            return "\(label)"
        }
        return nil
    }

    private var manualTTSVoiceBinding: Binding<String> {
        Binding<String>(
            get: { draft.selectedVoice },
            set: { newValue in
                if draft.selectedVoice != newValue {
                    draft.selectedVoice = newValue
                    draft.selectedVoiceLabel = nil
                }
            }
        )
    }

    // MARK: - Top-Level Advanced Disclosure Card

    private var advancedSection: some View {
        DisclosureSection(
            title: "Advanced Configuration",
            summary: "Auth header, common HTTP headers & JSON spec",
            isExpanded: $isAdvancedExpanded
        ) {
            let isNoCredentialMode = draft.credentialSource == .none
            FormField("Auth Scheme") {
                HStack(spacing: AppSpacing.small) {
                    inlineSelectField(
                        kind: .authScheme,
                        selectedText: authKind.displayName
                    ) {
                        dropdownPanel(maxHeight: 150) {
                            ForEach(AuthKind.allCases, id: \.self) { kind in
                                InlineDropdownOptionRow(
                                    title: kind.displayName,
                                    isSelected: authKind == kind
                                ) {
                                    applyAuthKind(kind)
                                    openDropdown = nil
                                }
                            }
                        }
                    }
                    .disabled(isNoCredentialMode)
                    .opacity(isNoCredentialMode ? 0.55 : 1)

                    if authKind == .header && !isNoCredentialMode {
                        TextField("Header Name (e.g. xi-api-key)", text: $customAuthHeaderName)
                            .settingsFieldWell()
                            .onChange(of: customAuthHeaderName) { _, newValue in
                                draft.authScheme = .header(name: newValue)
                            }
                    }
                }
            }
            .zIndex(openDropdown == .authScheme ? 50 : 0)

            commonHeadersSection

            HStack(spacing: AppSpacing.small) {
                Button("Edit Spec JSON…") {
                    openSpecEditor(for: draft)
                }
                .buttonStyle(.settingsOutline)

                #if canImport(AppKit)
                Button("Export Spec (.json)…") {
                    exportSpecToPanel(for: draft)
                }
                .buttonStyle(.settingsOutline)
                #endif
            }

            if !isNew {
                SettingsDivider()
                    .padding(.vertical, AppSpacing.xxSmall)

                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Delete Voice Service")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(AppColors.statusError)
                        Text("Permanently removes this service and any stored custom API key.")
                            .font(.caption2)
                            .foregroundStyle(AppColors.textSecondary)
                    }

                    Spacer()

                    Button(role: .destructive) {
                        openDropdown = nil
                        confirmDelete = true
                    } label: {
                        Text("Delete…")
                            .foregroundStyle(AppColors.statusError)
                    }
                    .buttonStyle(.settingsOutline)
                }
            }
        }
    }

    @ViewBuilder
    private func providerPickerRow(selectedID: UUID, currentLabel: String) -> some View {
        if eligibleProviders.isEmpty {
            InlineStatus(
                kind: .info,
                message: "No API-key provider configured. Switch Credentials to Custom API Key."
            )
        } else {
            FormField("Provider") {
                inlineSelectField(
                    kind: .provider,
                    selectedText: currentLabel
                ) {
                    dropdownPanel(maxHeight: 180) {
                        ForEach(eligibleProviders) { provider in
                            let title = provider.name.isEmpty ? provider.baseURL : provider.name
                            InlineDropdownOptionRow(
                                title: title,
                                isSelected: selectedID == provider.id
                            ) {
                                draft.credentialSource = .existingProvider(provider.id)
                                draft.baseURL = provider.baseURL
                                statusMessage = nil
                                openDropdown = nil
                            }
                        }
                    }
                }
            }
            .zIndex(openDropdown == .provider ? 50 : 0)
        }
    }

    private var commonHeadersSection: some View {
        VStack(alignment: .leading, spacing: AppSpacing.xxSmall) {
            HStack {
                Text("Common HTTP Headers")
                    .font(AppTypography.interfaceCaption.weight(.medium))
                    .foregroundStyle(AppColors.textSecondary)

                Spacer()

                Button {
                    commonHeaderRows.append(HeaderRow())
                } label: {
                    Label("Add Header", systemImage: "plus")
                        .font(.caption)
                }
                .buttonStyle(.settingsOutline)
            }

            if commonHeaderRows.isEmpty {
                Text("No common headers configured (inherited by ASR, TTS, and catalog discovery).")
                    .font(AppTypography.interfaceCaption2)
                    .foregroundStyle(AppColors.textMuted)
            } else {
                ForEach($commonHeaderRows) { $row in
                    HStack(spacing: AppSpacing.xSmall) {
                        TextField("Header Name", text: $row.name)
                            .settingsFieldWell()
                            .frame(maxWidth: 170)
                        TextField("Value (supports {{model}}, {{voice}})", text: $row.value)
                            .settingsFieldWell()
                        Button(role: .destructive) {
                            if let idx = commonHeaderRows.firstIndex(where: { $0.id == row.id }) {
                                commonHeaderRows.remove(at: idx)
                                syncHeadersToDraft()
                            }
                        } label: {
                            Image(systemName: "minus.circle")
                                .foregroundStyle(AppColors.textSecondary)
                        }
                        .buttonStyle(.plain)
                    }
                    .onChange(of: row.name) { syncHeadersToDraft() }
                    .onChange(of: row.value) { syncHeadersToDraft() }
                }
            }
        }
    }

    // MARK: - Inline Voice Dropdown Builder

    @ViewBuilder
    private func inlineVoiceDropdown(for target: VoiceDropdownTarget) -> some View {
        let keySnapshot = pendingAPIKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : pendingAPIKey
        let resolvedConn = try? store.resolveConnection(for: draft, pendingAPIKey: keySnapshot, providers: appState.providers)
        let baseRoot = resolvedConn?.baseURL ?? store.resolvedBaseURL(for: draft, providers: appState.providers)
        let resolvedKey = resolvedConn?.apiKey

        switch target {
        case .live:
            let liveSpec = draft.live
            let capBase = DeclarativeSpeechHTTPClient.resolvedCapabilityBaseURL(profileBaseURL: baseRoot, override: liveSpec?.baseURLOverride)
            let suggested = SpeechServicePresetCatalog.suggestedVoices(
                forPresetID: draft.presetID,
                capabilityBase: liveSpec?.suggestedVoices ?? [],
                keyPath: \.liveVoices
            )
            InlineVoiceDropdownPanel(
                capabilityKey: "live.voices",
                voiceList: liveSpec?.voiceList,
                suggestedVoices: suggested,
                catalogURL: liveSpec?.catalogURL,
                resolvedBaseURL: capBase,
                authScheme: draft.authScheme,
                apiKey: resolvedKey,
                commonHeaders: draft.commonHeaders,
                language: draft.language,
                modelID: draft.effectiveLiveModel,
                currentVoiceID: draft.effectiveLiveVoice,
                ttsFallbackSpec: nil,
                livePreviewHandler: { voiceID in
                    var previewDraft = draft
                    previewDraft.selectedLiveVoice = voiceID
                    _ = try await appState.liveVoice.testVoice(draft: previewDraft, pendingAPIKey: keySnapshot)
                },
                onSelect: { id, label in
                    draft.selectedLiveVoice = id
                    draft.selectedLiveVoiceLabel = label
                    openDropdown = nil
                }
            )

        case .tts:
            let ttsSpec = draft.tts
            let capBase = DeclarativeSpeechHTTPClient.resolvedCapabilityBaseURL(profileBaseURL: baseRoot, override: ttsSpec?.baseURLOverride)
            let suggested = SpeechServicePresetCatalog.suggestedVoices(
                forPresetID: draft.presetID,
                capabilityBase: ttsSpec?.suggestedVoices ?? [],
                keyPath: \.ttsVoices
            )
            InlineVoiceDropdownPanel(
                capabilityKey: "tts.voices",
                voiceList: ttsSpec?.voiceList,
                suggestedVoices: suggested,
                catalogURL: ttsSpec?.catalogURL,
                resolvedBaseURL: capBase,
                authScheme: draft.authScheme,
                apiKey: resolvedKey,
                commonHeaders: draft.commonHeaders,
                language: draft.language,
                modelID: draft.effectiveTTSModel,
                currentVoiceID: draft.effectiveVoice,
                ttsFallbackSpec: ttsSpec,
                livePreviewHandler: nil,
                onSelect: { id, label in
                    draft.selectedVoice = id
                    draft.selectedVoiceLabel = label
                    openDropdown = nil
                }
            )
        }
    }

    // MARK: - Edit Spec JSON Sheet

    private var specEditorSheet: some View {
        VStack(alignment: .leading, spacing: AppSpacing.small) {
            HStack {
                Text("Edit Voice Service Spec JSON")
                    .font(.headline)
                Spacer()
                Button("Cancel") {
                    showSpecEditor = false
                }
                .buttonStyle(.settingsOutline)
                Button("Apply") {
                    applySpecEditorJSON()
                }
                .buttonStyle(.charcoalProminent)
            }

            Text("Edit endpoints, auth header scheme, request body templates, and response paths directly without hardcoded code.")
                .font(AppTypography.interfaceCaption)
                .foregroundStyle(AppColors.textSecondary)

            if let specEditorError {
                InlineStatus(kind: .error, message: "\(specEditorError)")
            }

            TextEditor(text: $specEditorText)
                .font(.system(.caption, design: .monospaced))
                .frame(minHeight: 340)
                .overlay(
                    RoundedRectangle(cornerRadius: AppRadius.control)
                        .strokeBorder(AppColors.hairline, lineWidth: 1)
                )
        }
        .padding(AppSemanticSpacing.settingsPageInset)
        .frame(width: 620, height: 480)
    }

    // MARK: - Inline Dropdown & Combo Primitives

    private func refreshModelsButton(
        capability: ModelCapability,
        baseOverride: String?,
        spec: DeclarativeCatalogQuerySpec
    ) -> some View {
        Button {
            fetchModels(capability: capability, baseOverride: baseOverride, spec: spec)
        } label: {
            if fetchingModelsFor == capability {
                ProgressView().controlSize(.small)
            } else {
                Image(systemName: "arrow.clockwise")
            }
        }
        .buttonStyle(.settingsOutline)
        .disabled(fetchingModelsFor != nil)
        .help("Fetch available models from service")
    }

    private func inlineSelectField<DropdownContent: View>(
        kind: DropdownKind,
        selectedText: String,
        @ViewBuilder dropdown: () -> DropdownContent
    ) -> some View {
        let isOpen = openDropdown == kind
        let shape = RoundedRectangle(cornerRadius: AppRadius.row, style: .continuous)

        return Button {
            openDropdown = isOpen ? nil : kind
        } label: {
            HStack(spacing: AppSpacing.xSmall) {
                Text(selectedText)
                    .font(AppTypography.interface)
                    .foregroundStyle(AppColors.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 0)
                Image(systemName: "chevron.down")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(isOpen ? AppColors.textPrimary : AppColors.textSecondary)
                    .rotationEffect(.degrees(isOpen ? 180 : 0))
            }
            .padding(.horizontal, AppSpacing.small)
            .frame(height: 28)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(shape.fill(isOpen ? AppColors.workSurface : Color.primary.opacity(0.04)))
            .overlay(shape.strokeBorder(isOpen ? Color.accentColor : Color.clear, lineWidth: 1))
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(alignment: .topLeading) {
            if isOpen {
                dropdown()
                    .frame(maxWidth: .infinity)
                    .offset(y: 32)
            }
        }
    }

    private func inlineComboField<DropdownContent: View>(
        kind: DropdownKind,
        prompt: String,
        text: Binding<String>,
        chevronHelp: String,
        @ViewBuilder dropdown: () -> DropdownContent
    ) -> some View {
        let isOpen = openDropdown == kind
        let shape = RoundedRectangle(cornerRadius: AppRadius.row, style: .continuous)

        return HStack(spacing: 0) {
            TextField(prompt, text: text)
                .textFieldStyle(.plain)
                .padding(.leading, AppSpacing.small)
                .padding(.trailing, AppSpacing.xxSmall)
                .frame(maxHeight: .infinity)

            Button {
                openDropdown = isOpen ? nil : kind
            } label: {
                Image(systemName: "chevron.down")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(isOpen ? AppColors.textPrimary : AppColors.textSecondary)
                    .rotationEffect(.degrees(isOpen ? 180 : 0))
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(chevronHelp)
        }
        .frame(height: 28)
        .background(shape.fill(isOpen ? AppColors.workSurface : Color.primary.opacity(0.04)))
        .overlay(shape.strokeBorder(isOpen ? Color.accentColor : Color.clear, lineWidth: 1))
        .overlay(alignment: .topLeading) {
            if isOpen {
                dropdown()
                    .frame(maxWidth: .infinity)
                    .offset(y: 32)
            }
        }
    }

    private func dropdownPanel<Content: View>(
        maxHeight: CGFloat,
        @ViewBuilder content: () -> Content
    ) -> some View {
        let shape = RoundedRectangle(cornerRadius: AppRadius.card + 1, style: .continuous)
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 1) {
                content()
            }
            .padding(4)
        }
        .frame(maxHeight: maxHeight)
        .fixedSize(horizontal: false, vertical: true)
        .background(
            shape
                .fill(AppColors.raisedSurface)
                .shadow(color: .black.opacity(0.14), radius: 14, x: 0, y: 6)
        )
        .overlay(shape.strokeBorder(AppColors.cardStroke, lineWidth: 1))
        .contentShape(shape)
        .onTapGesture {}
    }

    // MARK: - Actions

    private func mergedModelOptions(presetSuggested: [String], discovered: [DiscoveredSpeechModel]) -> [String] {
        var result: [String] = []
        var seen = Set<String>()
        for model in discovered {
            let trimmed = model.id.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { continue }
            result.append(trimmed)
        }
        for id in presetSuggested {
            let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { continue }
            result.append(trimmed)
        }
        return result
    }

    private func cancelAllOperations() {
        fetchModelsTask?.cancel()
        fetchModelsTask = nil
        fetchingModelsFor = nil

        liveTestTask?.cancel()
        liveTestTask = nil
        isTestingLiveConnection = false

        previewTask?.cancel()
        previewTask = nil
        previewPlayer.stop()
        isPreviewingTTS = false

        asrTestTask?.cancel()
        asrTestTask = nil
        asrTimeoutTask?.cancel()
        asrTimeoutTask = nil
        if isRecordingASRTest {
            asrRecorder.cancelRecording()
            isRecordingASRTest = false
        }
        isTranscribingASRTest = false
    }

    private func credentialMode(for source: SpeechCredentialSource) -> CredentialMode {
        switch source {
        case .existingProvider: return .existingProvider
        case .customAPIKey: return .customAPIKey
        case .none: return .none
        }
    }

    private func switchCredentialMode(_ mode: CredentialMode) {
        openDropdown = nil
        switch mode {
        case .existingProvider:
            if let first = eligibleProviders.first {
                draft.credentialSource = .existingProvider(first.id)
                draft.baseURL = first.baseURL
            } else {
                draft.credentialSource = .existingProvider(UUID())
            }
            if draft.authScheme == .none {
                draft.authScheme = .bearer
                syncAuthState(from: .bearer)
            }
            pendingAPIKey = ""
        case .customAPIKey:
            draft.credentialSource = .customAPIKey
            if draft.authScheme == .none {
                draft.authScheme = .bearer
                syncAuthState(from: .bearer)
            }
        case .none:
            draft.credentialSource = .none
            draft.authScheme = .none
            syncAuthState(from: .none)
            pendingAPIKey = ""
        }
        statusMessage = nil
    }

    private func syncAuthState(from scheme: SpeechAuthScheme) {
        switch scheme {
        case .bearer:
            authKind = .bearer
            customAuthHeaderName = ""
        case .token:
            authKind = .token
            customAuthHeaderName = ""
        case .header(let name):
            authKind = .header
            customAuthHeaderName = name
        case .none:
            authKind = .none
            customAuthHeaderName = ""
        }
    }

    private func applyAuthKind(_ kind: AuthKind) {
        authKind = kind
        switch kind {
        case .bearer:
            draft.authScheme = .bearer
        case .token:
            draft.authScheme = .token
        case .header:
            let name = customAuthHeaderName.trimmingCharacters(in: .whitespacesAndNewlines)
            draft.authScheme = .header(name: name.isEmpty ? "xi-api-key" : name)
            if name.isEmpty { customAuthHeaderName = "xi-api-key" }
        case .none:
            draft.authScheme = .none
            draft.credentialSource = .none
            pendingAPIKey = ""
        }
    }

    private func syncDraftToHeaders() {
        commonHeaderRows = draft.commonHeaders.keys.sorted().map {
            HeaderRow(name: $0, value: draft.commonHeaders[$0] ?? "")
        }
    }

    private func syncHeadersToDraft() {
        var dict: [String: String] = [:]
        for row in commonHeaderRows {
            let k = row.name.trimmingCharacters(in: .whitespacesAndNewlines)
            if !k.isEmpty {
                dict[k] = row.value
            }
        }
        draft.commonHeaders = dict
    }

    private func saveDraft() {
        cancelAllOperations()
        openDropdown = nil

        var seenHeaderNames = Set<String>()
        for row in commonHeaderRows {
            let k = row.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !k.isEmpty else {
                statusMessage = (.error, String(localized: "Header name cannot be empty."))
                return
            }
            let lower = k.lowercased()
            guard !seenHeaderNames.contains(lower) else {
                statusMessage = (.error, String(localized: "Duplicate header name '\(k)'."))
                return
            }
            seenHeaderNames.insert(lower)
        }

        syncHeadersToDraft()
        let current = draft

        if case .existingProvider(let pid) = current.credentialSource {
            guard let provider = appState.providers.providers.first(where: { $0.id == pid }) else {
                statusMessage = (.error, SpeechServiceProfileError.providerNotFound.localizedDescription)
                return
            }
            if provider.authenticationMode == .oauth {
                statusMessage = (.error, SpeechServiceProfileError.oauthProviderNotSupported.localizedDescription)
                return
            }
        }

        do {
            let keyToSave = pendingAPIKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : pendingAPIKey
            try store.save(current, apiKey: keyToSave)
            if let saved = store.profile(id: current.id) {
                draft = saved
                syncAuthState(from: saved.authScheme)
                syncDraftToHeaders()
                onSaved(saved.id)
            }
            pendingAPIKey = ""
            statusMessage = (.success, String(localized: "Saved."))
        } catch {
            statusMessage = (.error, error.localizedDescription)
        }
    }

    // MARK: - Model Discovery

    private func fetchModels(
        capability: ModelCapability,
        baseOverride: String?,
        spec: DeclarativeCatalogQuerySpec,
        forceRefresh: Bool = true
    ) {
        fetchModelsTask?.cancel()
        fetchingModelsFor = capability
        statusMessage = nil

        let keySnapshot = pendingAPIKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : pendingAPIKey
        let snapshot = draft

        fetchModelsTask = Task { @MainActor in
            defer {
                if fetchingModelsFor == capability {
                    fetchingModelsFor = nil
                }
            }
            do {
                let conn = try store.resolveConnection(for: snapshot, pendingAPIKey: keySnapshot, providers: appState.providers)
                let capBase = DeclarativeSpeechHTTPClient.resolvedCapabilityBaseURL(profileBaseURL: conn.baseURL, override: baseOverride)
                let capKey: String = switch capability {
                case .live: "live.models"
                case .asr: "asr.models"
                case .tts: "tts.models"
                }
                let cacheKey = VoiceCatalogCache.CacheKey(
                    resolvedBaseURL: capBase,
                    authScheme: snapshot.authScheme,
                    apiKey: conn.apiKey,
                    commonHeaders: snapshot.commonHeaders,
                    spec: spec,
                    capability: capKey
                )
                let models: [DiscoveredSpeechModel]
                if !forceRefresh, let cached = VoiceCatalogCache.shared.models(for: cacheKey) {
                    models = cached
                } else {
                    let page = try await httpClient.queryModels(
                        baseURL: capBase,
                        authScheme: snapshot.authScheme,
                        apiKey: conn.apiKey,
                        commonHeaders: snapshot.commonHeaders,
                        spec: spec
                    )
                    models = page.items
                    VoiceCatalogCache.shared.storeModels(models, for: cacheKey)
                }

                switch capability {
                case .live:
                    discoveredLiveModels = models
                case .asr:
                    discoveredASRModels = models
                case .tts:
                    discoveredTTSModels = models
                }
                statusMessage = (.success, String(localized: "Fetched \(models.count) models."))
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                statusMessage = (.error, error.localizedDescription)
            }
        }
    }

    // MARK: - Live Connection Test

    private func testLiveConnection() {
        liveTestTask?.cancel()
        isTestingLiveConnection = true
        statusMessage = nil
        let snapshot = draft
        let keySnapshot = pendingAPIKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : pendingAPIKey

        liveTestTask = Task { @MainActor in
            defer { isTestingLiveConnection = false }
            do {
                let info = try await appState.liveVoice.testConnection(draft: snapshot, pendingAPIKey: keySnapshot)
                let modelLabel = snapshot.effectiveLiveModel.isEmpty ? info.protocolKind.displayName : snapshot.effectiveLiveModel
                statusMessage = (.success, String(localized: "Connected (\(modelLabel))."))
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                statusMessage = (.error, error.localizedDescription)
            }
        }
    }

    // MARK: - TTS Preview

    private func toggleTTSPreview(snapshot: SpeechServiceProfile) {
        if isPreviewingTTS {
            previewTask?.cancel()
            previewTask = nil
            previewPlayer.stop()
            isPreviewingTTS = false
            return
        }
        guard let ttsSpec = snapshot.tts else { return }

        isPreviewingTTS = true
        statusMessage = nil
        let keySnapshot = pendingAPIKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : pendingAPIKey

        previewTask = Task { @MainActor in
            defer { isPreviewingTTS = false }
            do {
                let conn = try store.resolveConnection(for: snapshot, pendingAPIKey: keySnapshot, providers: appState.providers)
                let greeting = snapshot.language.testGreetingText
                let audioData = try await httpClient.synthesizeSpeech(
                    baseURL: conn.baseURL,
                    authScheme: snapshot.authScheme,
                    apiKey: conn.apiKey,
                    commonHeaders: snapshot.commonHeaders,
                    spec: ttsSpec,
                    modelID: snapshot.effectiveTTSModel,
                    voiceID: snapshot.effectiveVoice,
                    language: snapshot.language,
                    text: greeting
                )
                try AVAudioDataValidator().validate(audioData)
                try await previewPlayer.play(data: audioData)
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                statusMessage = (.error, error.localizedDescription)
            }
        }
    }

    // MARK: - Real-Mic ASR Test

    private func toggleRealMicASRTest(snapshot: SpeechServiceProfile) {
        if isRecordingASRTest {
            finishASRRecording(snapshot: snapshot)
            return
        }

        asrTestTranscript = nil
        statusMessage = nil
        let status = micAuthorizer.authorizationStatus()
        if status == .authorized {
            startASRRecording(snapshot: snapshot)
        } else if status == .notDetermined {
            Task { @MainActor in
                let granted = await micAuthorizer.requestAccess()
                if granted {
                    startASRRecording(snapshot: snapshot)
                } else {
                    statusMessage = (.error, String(localized: "Microphone permission denied."))
                }
            }
        } else {
            statusMessage = (.error, String(localized: "Microphone permission is required for ASR testing."))
        }
    }

    private func startASRRecording(snapshot: SpeechServiceProfile) {
        do {
            try asrRecorder.startRecording()
            isRecordingASRTest = true
            statusMessage = (.info, String(localized: "Recording (up to 30s)… Speak clearly, then click Stop & Transcribe."))
            asrTimeoutTask?.cancel()
            asrTimeoutTask = Task { @MainActor in
                try? await Task.sleep(for: .seconds(30))
                guard !Task.isCancelled, isRecordingASRTest else { return }
                finishASRRecording(snapshot: draft)
            }
        } catch {
            isRecordingASRTest = false
            statusMessage = (.error, error.localizedDescription)
        }
    }

    private func finishASRRecording(snapshot: SpeechServiceProfile) {
        asrTimeoutTask?.cancel()
        asrTimeoutTask = nil
        guard let asrSpec = snapshot.asr else {
            asrRecorder.cancelRecording()
            isRecordingASRTest = false
            return
        }
        isRecordingASRTest = false
        isTranscribingASRTest = true
        statusMessage = nil
        asrTestTranscript = nil

        let keySnapshot = pendingAPIKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : pendingAPIKey
        asrTestTask = Task { @MainActor in
            defer { isTranscribingASRTest = false }
            do {
                let recorded = try asrRecorder.stopRecording()
                defer { try? FileManager.default.removeItem(at: recorded.fileURL) }
                let audioData = try Data(contentsOf: recorded.fileURL)
                let conn = try store.resolveConnection(for: snapshot, pendingAPIKey: keySnapshot, providers: appState.providers)
                let text = try await httpClient.transcribeAudio(
                    baseURL: conn.baseURL,
                    authScheme: snapshot.authScheme,
                    apiKey: conn.apiKey,
                    commonHeaders: snapshot.commonHeaders,
                    spec: asrSpec,
                    modelID: snapshot.effectiveASRModel,
                    language: snapshot.language,
                    audioData: audioData
                )
                asrTestTranscript = text
                statusMessage = (.success, String(localized: "ASR test succeeded."))
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                statusMessage = (.error, error.localizedDescription)
            }
        }
    }

    // MARK: - Spec JSON Editor & Export

    private func openSpecEditor(for profile: SpeechServiceProfile) {
        specEditorError = nil
        do {
            specEditorText = try store.exportSpecJSON(for: profile)
            showSpecEditor = true
        } catch {
            statusMessage = (.error, error.localizedDescription)
        }
    }

    private func applySpecEditorJSON() {
        specEditorError = nil
        do {
            let parsed = try store.decodeSpecJSON(specEditorText)
            var current = draft
            current.name = parsed.displayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? current.name : parsed.displayName
            current.baseURL = parsed.baseURL
            current.authScheme = parsed.authScheme
            if parsed.authScheme != .none && current.credentialSource == .none {
                current.credentialSource = .customAPIKey
            } else if parsed.authScheme == .none && current.credentialSource == .customAPIKey {
                current.credentialSource = .none
            }
            current.commonHeaders = parsed.commonHeaders
            current.live = parsed.live
            current.asr = parsed.asr
            current.tts = parsed.tts
            current.selectedLiveVoiceLabel = nil
            current.selectedVoiceLabel = nil

            if let live = parsed.live {
                if current.selectedLiveModel.isEmpty || (!live.defaultModel.isEmpty && current.selectedLiveModel != live.defaultModel) {
                    current.selectedLiveModel = live.defaultModel
                }
                if current.selectedLiveVoice.isEmpty || (!live.defaultVoice.isEmpty && current.selectedLiveVoice != live.defaultVoice) {
                    current.selectedLiveVoice = live.defaultVoice
                }
            }
            if let asr = parsed.asr {
                if current.selectedASRModel.isEmpty || (!asr.defaultModel.isEmpty && current.selectedASRModel != asr.defaultModel) {
                    current.selectedASRModel = asr.defaultModel
                }
            }
            if let tts = parsed.tts {
                if current.selectedTTSModel.isEmpty || (!tts.defaultModel.isEmpty && current.selectedTTSModel != tts.defaultModel) {
                    current.selectedTTSModel = tts.defaultModel
                }
                if current.selectedVoice.isEmpty || (!tts.defaultVoice.isEmpty && current.selectedVoice != tts.defaultVoice) {
                    current.selectedVoice = tts.defaultVoice
                }
            }
            let validated = try store.validateProfile(current)
            draft = validated
            syncAuthState(from: validated.authScheme)
            syncDraftToHeaders()
            showSpecEditor = false
            statusMessage = (.info, String(localized: "Spec JSON applied to draft. Click Save to persist."))
        } catch {
            specEditorError = error.localizedDescription
        }
    }

    #if canImport(AppKit)
    private func exportSpecToPanel(for profile: SpeechServiceProfile) {
        do {
            let json = try store.exportSpecJSON(for: profile)
            let panel = NSSavePanel()
            panel.allowedContentTypes = [.json]
            let safeName = profile.name
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: "/", with: "-")
            panel.nameFieldStringValue = (safeName.isEmpty ? "voice-service" : safeName) + ".spec.json"
            guard panel.runModal() == .OK, let url = panel.url else { return }
            try json.write(to: url, atomically: true, encoding: .utf8)
            statusMessage = (.success, String(localized: "Exported credential-free spec JSON."))
        } catch {
            statusMessage = (.error, error.localizedDescription)
        }
    }
    #endif
}

struct InlineDropdownOptionRow: View {
    let title: String
    let isSelected: Bool
    let onSelect: () -> Void

    @State private var isHovering = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: AppRadius.row, style: .continuous)
        Button(action: onSelect) {
            HStack(spacing: AppSpacing.xSmall) {
                Image(systemName: "checkmark")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 12)
                    .opacity(isSelected ? 1 : 0)

                Text(title)
                    .font(AppTypography.interfaceSubheadline.weight(isSelected ? .medium : .regular))
                    .foregroundStyle(AppColors.textPrimary)
                    .lineLimit(1)

                Spacer(minLength: 0)
            }
            .padding(.horizontal, AppSpacing.small)
            .frame(height: 28)
            .background(
                shape.fill(isSelected ? Color.accentColor.opacity(0.10) : (isHovering ? Color.primary.opacity(0.05) : Color.clear))
            )
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
    }
}
