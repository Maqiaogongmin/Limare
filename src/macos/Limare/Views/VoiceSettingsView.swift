import SwiftUI
#if canImport(AppKit)
import AppKit
import UniformTypeIdentifiers
#endif

enum VoiceSettingsSelection: Hashable {
    case overview
    case service(UUID)
    case newService
}

struct VoiceSettingsView: View {
    @Environment(AppState.self) private var appState

    @State private var selection: VoiceSettingsSelection = .overview
    @State private var newServiceDraft: SpeechServiceProfile?
    @State private var newServiceToken = UUID()
    @State private var newServiceStatusHint: (kind: InlineStatusKind, text: String)?
    @State private var sidebarNotice: String?
    @State private var isRefreshingSuggestions = false

    private var store: SpeechServiceProfileStore { appState.speechServices }

    var body: some View {
        HStack(spacing: 0) {
            sidebarPane

            detailPane
                .frame(
                    minWidth: AppLayout.settingsDetailMinimumWidth,
                    maxWidth: .infinity,
                    maxHeight: .infinity
                )
        }
        .onAppear {
            validateSelection()
        }
        .alert(
            "Voice Services",
            isPresented: Binding(
                get: { sidebarNotice != nil },
                set: { if !$0 { sidebarNotice = nil } }
            )
        ) {
            Button("OK") { sidebarNotice = nil }
        } message: {
            Text(sidebarNotice ?? "")
        }
    }

    // MARK: - Left Sidebar (Two Sections: Voice Settings & Voice Services)

    private var sidebarPane: some View {
        SettingsMasterList {
            HStack {
                Spacer()
                addMenu
            }
        } content: {
            masterSectionLabel("Voice Settings")
            SettingsMasterRow(
                isSelected: selection == .overview,
                onSelect: { selection = .overview }
            ) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Voice Use & Permissions")
                        .font(AppTypography.interface.weight(selection == .overview ? .semibold : .regular))
                        .foregroundStyle(AppColors.textPrimary)
                        .lineLimit(1)
                    Text("Live voice, speech input & output")
                        .font(AppTypography.interfaceCaption2)
                        .foregroundStyle(AppColors.textSecondary)
                        .lineLimit(1)
                }
                .padding(.horizontal, AppSemanticSpacing.resourceListRowPaddingHorizontal)
                .padding(.vertical, AppSemanticSpacing.resourceListRowPaddingVertical)
            }

            masterSectionLabel("Voice Services")
                .padding(.top, AppSpacing.small)

            if store.profiles.isEmpty && selection != .newService {
                Text("No Voice Services")
                    .font(AppTypography.interfaceCaption)
                    .foregroundStyle(AppColors.textSecondary)
                    .padding(.horizontal, AppSpacing.small)
                    .padding(.vertical, AppSpacing.xxSmall)
            } else {
                ForEach(store.profiles) { profile in
                    let rowSelection = VoiceSettingsSelection.service(profile.id)
                    let isSelected = selection == rowSelection
                    let isActiveLive = store.activeLiveProfileID == profile.id
                    let isActiveASR = store.activeASRProfileID == profile.id
                    let isActiveTTS = store.activeTTSProfileID == profile.id
                    let resolvedURL = store.resolvedBaseURL(for: profile, providers: appState.providers)
                    let hostText = URL(string: resolvedURL)?.host ?? resolvedURL

                    SettingsMasterRow(isSelected: isSelected, onSelect: { selection = rowSelection }) {
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: AppSpacing.xxSmall) {
                                Text(profile.name)
                                    .font(AppTypography.interface.weight(isSelected ? .semibold : .regular))
                                    .foregroundStyle(AppColors.textPrimary)
                                    .lineLimit(1)
                                    .truncationMode(.tail)

                                Spacer(minLength: 0)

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

                            Text(serviceSubtitle(for: profile, hostText: hostText))
                                .font(AppTypography.interfaceCaption2)
                                .foregroundStyle(AppColors.textSecondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        .padding(.horizontal, AppSemanticSpacing.resourceListRowPaddingHorizontal)
                        .padding(.vertical, AppSemanticSpacing.resourceListRowPaddingVertical)
                    }
                }
            }

            if selection == .newService, let draft = newServiceDraft {
                SettingsMasterRow(isSelected: true, onSelect: { selection = .newService }) {
                    ResourceRow(
                        title: draft.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            ? String(localized: "New Voice Service")
                            : draft.name,
                        subtitle: String(localized: "Unsaved Draft"),
                        isSelected: true
                    )
                }
            }
        }
    }

    private func serviceSubtitle(for profile: SpeechServiceProfile, hostText: String) -> String {
        var caps: [String] = []
        if profile.supportsLive { caps.append("Live") }
        if profile.supportsASR { caps.append("ASR") }
        if profile.supportsTTS { caps.append("TTS") }
        let capText = caps.joined(separator: "·")
        if hostText.isEmpty {
            return capText
        }
        return capText.isEmpty ? hostText : "\(capText) · \(hostText)"
    }

    private var addMenu: some View {
        let shape = RoundedRectangle(cornerRadius: AppRadius.row, style: .continuous)
        return Menu {
            Section("Voice Service Presets") {
                ForEach(SpeechServicePresetCatalog.presets) { preset in
                    Button(presetMenuLabel(preset)) {
                        startNewServiceFromPreset(preset)
                    }
                }
            }

            Divider()

            Button("Custom HTTP Voice Service…") {
                startNewCustomService()
            }

            #if canImport(AppKit)
            Button("Import Spec (.json)…") {
                importSpecFromPanel()
            }
            #endif

            Divider()

            Button(isRefreshingSuggestions ? "Refreshing Catalog Suggestions…" : "Refresh Catalog Suggestions") {
                refreshCatalogSuggestions()
            }
            .disabled(isRefreshingSuggestions)
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "plus")
                Text("Add")
            }
            .font(.system(size: 12))
            .foregroundStyle(Color.primary.opacity(0.85))
            .padding(.horizontal, 10)
            .frame(height: 26)
            .background(shape.fill(AppColors.workSurface))
            .overlay(shape.strokeBorder(Color.primary.opacity(0.12), lineWidth: 1))
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("Add a voice service provider")
    }

    private func presetMenuLabel(_ preset: SpeechServiceSpecExport) -> String {
        var caps: [String] = []
        if preset.live != nil { caps.append("Live") }
        if preset.asr != nil { caps.append("ASR") }
        if preset.tts != nil { caps.append("TTS") }
        return caps.isEmpty ? preset.displayName : "\(preset.displayName) — \(caps.joined(separator: " · "))"
    }

    private func masterSectionLabel(_ title: LocalizedStringKey) -> some View {
        Text(title)
            .font(AppTypography.interfaceCaption.weight(.semibold))
            .foregroundStyle(AppColors.textSecondary)
            .padding(.horizontal, AppSpacing.small)
            .padding(.top, AppSpacing.xxSmall)
            .accessibilityAddTraits(.isHeader)
    }

    // MARK: - Right Detail Pane

    @ViewBuilder
    private var detailPane: some View {
        switch selection {
        case .overview:
            VoiceOverviewDetailView(
                onImportLiveOption: { option in startImportedLiveService(from: option) },
                onAddServicePreset: { preset in startNewServiceFromPreset(preset) }
            )

        case .service(let id):
            if let profile = store.profile(id: id) {
                VoiceServiceDetailView(
                    profile: profile,
                    isNew: false,
                    initialStatus: nil,
                    onSaved: { savedID in
                        selection = .service(savedID)
                    },
                    onCancelNew: { selection = .overview },
                    onDeleted: { selection = .overview }
                )
                .id(profile.id)
            } else {
                VoiceOverviewDetailView(
                    onImportLiveOption: { option in startImportedLiveService(from: option) },
                    onAddServicePreset: { preset in startNewServiceFromPreset(preset) }
                )
            }

        case .newService:
            if let draft = newServiceDraft {
                VoiceServiceDetailView(
                    profile: draft,
                    isNew: true,
                    initialStatus: newServiceStatusHint,
                    onSaved: { savedID in
                        newServiceDraft = nil
                        newServiceStatusHint = nil
                        selection = .service(savedID)
                    },
                    onCancelNew: {
                        newServiceDraft = nil
                        newServiceStatusHint = nil
                        selection = .overview
                    },
                    onDeleted: { selection = .overview }
                )
                .id(newServiceToken)
            }
        }
    }

    // MARK: - Actions

    private var eligibleProviders: [ProviderConfiguration] {
        appState.providers.providers.filter { $0.authenticationMode != .oauth }
    }

    private func validateSelection() {
        switch selection {
        case .service(let id):
            if store.profile(id: id) == nil { selection = .overview }
        case .newService:
            if newServiceDraft == nil { selection = .overview }
        case .overview:
            break
        }
    }

    private func startNewServiceFromPreset(_ preset: SpeechServiceSpecExport) {
        let defaultProviderID = preset.presetID == "openai-compatible" ? eligibleProviders.first?.id : nil
        newServiceDraft = SpeechServicePresetCatalog.makeProfile(from: preset, existingProviderID: defaultProviderID)
        newServiceStatusHint = nil
        newServiceToken = UUID()
        selection = .newService
    }

    private func startImportedLiveService(from option: LiveVoiceModelOption) {
        if let preset = SpeechServicePresetCatalog.livePreset(for: option.protocolKind) {
            var draft = SpeechServicePresetCatalog.makeProfile(from: preset, existingProviderID: option.provider.id)
            draft.credentialSource = .existingProvider(option.provider.id)
            draft.baseURL = option.provider.baseURL
            draft.name = option.model.displayName
            draft.live?.protocolKind = option.protocolKind
            draft.selectedLiveModel = option.model.id
            newServiceDraft = draft
        } else {
            let liveSpec = DeclarativeLiveSpec(
                protocolKind: option.protocolKind,
                defaultModel: option.model.id,
                suggestedModels: [option.model.id],
                defaultVoice: option.protocolKind.defaultVoice
            )
            newServiceDraft = SpeechServiceProfile(
                id: UUID(),
                name: option.model.displayName,
                baseURL: option.provider.baseURL,
                authScheme: .bearer,
                credentialSource: .existingProvider(option.provider.id),
                live: liveSpec,
                selectedLiveModel: option.model.id,
                selectedLiveVoice: option.protocolKind.defaultVoice,
                language: .system
            )
        }
        newServiceStatusHint = nil
        newServiceToken = UUID()
        selection = .newService
    }

    private func startNewCustomService() {
        newServiceDraft = SpeechServiceProfile.customDraft(existingProviderID: nil)
        newServiceStatusHint = nil
        newServiceToken = UUID()
        selection = .newService
    }

    private func refreshCatalogSuggestions() {
        isRefreshingSuggestions = true
        Task { @MainActor in
            let outcome = await SpeechCatalogSuggestionsUpdater.shared.refreshIfNeeded(force: true)
            isRefreshingSuggestions = false
            switch outcome {
            case .updated:
                sidebarNotice = String(localized: "Updated built-in model and voice catalog suggestions.")
            case .notModified, .skippedCooldown:
                sidebarNotice = String(localized: "Catalog suggestions are already up to date.")
            case .fallbackOnFailure:
                sidebarNotice = String(localized: "Could not refresh remote suggestions; using built-in catalog.")
            }
        }
    }

    #if canImport(AppKit)
    private func importSpecFromPanel() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let text = try String(contentsOf: url, encoding: .utf8)
            let imported = try store.importSpecJSON(text)
            if imported.authScheme == .none {
                newServiceDraft = nil
                newServiceStatusHint = nil
                selection = .service(imported.id)
            } else {
                newServiceDraft = imported
                newServiceStatusHint = (
                    .info,
                    String(localized: "Imported spec '\(imported.name)'. Enter your API key and click Save.")
                )
                newServiceToken = UUID()
                selection = .newService
            }
        } catch {
            sidebarNotice = error.localizedDescription
        }
    }
    #endif
}

// MARK: - Overview Detail View

private struct VoiceOverviewDetailView: View {
    @Environment(AppState.self) private var appState

    let onImportLiveOption: (LiveVoiceModelOption) -> Void
    let onAddServicePreset: (SpeechServiceSpecExport) -> Void

    @State private var micStatus: MicrophonePermissionStatus = .notDetermined
    @State private var openDropdown: OverviewDropdownKind?
    private let micAuthorizer = MacMicrophonePermissionAuthorizer()
    private let groupState = ModelGroupsSettingsState()

    private enum OverviewDropdownKind: Hashable {
        case liveRoute
        case asrRoute
        case ttsRoute
    }

    private enum SpeechRouteOption: Hashable {
        case system
        case speechService(UUID)
        case modelGroup(String)
    }

    private var store: SpeechServiceProfileStore { appState.speechServices }
    private var modelGroups: ModelGroupStore { appState.modelGroups }

    private var liveProfiles: [SpeechServiceProfile] {
        store.profiles.filter(\.supportsLive)
    }

    private var asrProfiles: [SpeechServiceProfile] {
        store.profiles.filter(\.supportsASR)
    }

    private var ttsProfiles: [SpeechServiceProfile] {
        store.profiles.filter(\.supportsTTS)
    }

    private var currentASRRoute: SpeechRouteOption {
        if let active = store.activeASRProfile {
            return .speechService(active.id)
        }
        if let gid = modelGroups.voiceInputGroupId, modelGroups.group(for: gid) != nil {
            return .modelGroup(gid)
        }
        return .system
    }

    private var currentTTSRoute: SpeechRouteOption {
        if let active = store.activeTTSProfile {
            return .speechService(active.id)
        }
        if let gid = modelGroups.voiceOutputGroupId, modelGroups.group(for: gid) != nil {
            return .modelGroup(gid)
        }
        return .system
    }

    private var currentLiveRouteLabel: String {
        store.activeLiveProfile?.name ?? String(localized: "Off")
    }

    private var currentASRRouteLabel: String {
        switch currentASRRoute {
        case .system:
            return String(localized: "System Speech (Auto)")
        case .speechService:
            return store.activeASRProfile?.name ?? String(localized: "System Speech (Auto)")
        case .modelGroup(let gid):
            if let group = modelGroups.group(for: gid) {
                return "\(group.name) (\(String(localized: "Group")))"
            }
            return String(localized: "System Speech (Auto)")
        }
    }

    private var currentTTSRouteLabel: String {
        switch currentTTSRoute {
        case .system:
            return String(localized: "System Voice (Auto)")
        case .speechService:
            return store.activeTTSProfile?.name ?? String(localized: "System Voice (Auto)")
        case .modelGroup(let gid):
            if let group = modelGroups.group(for: gid) {
                return "\(group.name) (\(String(localized: "Group")))"
            }
            return String(localized: "System Voice (Auto)")
        }
    }

    var body: some View {
        SettingsPage {
            VStack(alignment: .leading, spacing: 3) {
                Text("Voice Use & Permissions")
                    .font(.title2.weight(.bold))
                    .foregroundStyle(AppColors.textPrimary)
                Text("Choose which service handles real-time calls, dictation (ASR), and read-aloud (TTS).")
                    .font(.caption)
                    .foregroundStyle(AppColors.textSecondary)
            }

            SettingsSection(title: "Active Voice Routing") {
                // Live Voice
                SettingsRow("Live Voice", caption: "Used by the real-time voice button in chat.") {
                    if liveProfiles.isEmpty {
                        HStack(spacing: AppSpacing.small) {
                            Text("None")
                                .font(AppTypography.interfaceSubheadline)
                                .foregroundStyle(AppColors.textSecondary)
                            if let gemini = SpeechServicePresetCatalog.preset(id: "google-gemini") {
                                Button("Add") {
                                    onAddServicePreset(gemini)
                                }
                                .buttonStyle(.settingsOutline)
                            }
                        }
                    } else {
                        overviewSelectField(
                            kind: .liveRoute,
                            selectedText: currentLiveRouteLabel
                        ) {
                            overviewDropdownPanel(maxHeight: 200) {
                                InlineDropdownOptionRow(
                                    title: String(localized: "Off"),
                                    isSelected: store.activeLiveProfile == nil
                                ) {
                                    store.setActiveLive(id: nil)
                                    appState.liveVoice.selectedEntryID = nil
                                    openDropdown = nil
                                }

                                ForEach(liveProfiles) { profile in
                                    InlineDropdownOptionRow(
                                        title: profile.name,
                                        isSelected: store.activeLiveProfile?.id == profile.id
                                    ) {
                                        store.setActiveLive(id: profile.id)
                                        appState.liveVoice.selectedEntryID = "profile:\(profile.id.uuidString)"
                                        openDropdown = nil
                                    }
                                }
                            }
                        }
                        .frame(width: 240, alignment: .trailing)
                    }
                }
                .zIndex(openDropdown == .liveRoute ? 50 : 0)

                if liveProfiles.isEmpty,
                   let firstAuto = appState.liveVoice.autoDiscoveredProviderModels.first {
                    HStack(spacing: AppSpacing.small) {
                        Text("Detected \(firstAuto.model.displayName) in your providers.")
                            .font(AppTypography.interfaceCaption)
                            .foregroundStyle(AppColors.textSecondary)
                        Spacer(minLength: 0)
                        Button("Import") {
                            onImportLiveOption(firstAuto)
                        }
                        .buttonStyle(.settingsOutline)
                    }
                }

                SettingsDivider()

                // Voice Input (ASR)
                VStack(alignment: .leading, spacing: AppSpacing.xSmall) {
                    SettingsRow("Voice Input (ASR)", caption: "Dictation microphone transcription.") {
                        overviewSelectField(
                            kind: .asrRoute,
                            selectedText: currentASRRouteLabel
                        ) {
                            overviewDropdownPanel(maxHeight: 220) {
                                InlineDropdownOptionRow(
                                    title: String(localized: "System Speech (Auto)"),
                                    isSelected: currentASRRoute == .system
                                ) {
                                    store.setActiveASR(id: nil)
                                    modelGroups.voiceInputGroupId = nil
                                    openDropdown = nil
                                }

                                if !asrProfiles.isEmpty {
                                    overviewDropdownSectionHeader("Voice Services")
                                    ForEach(asrProfiles) { profile in
                                        InlineDropdownOptionRow(
                                            title: profile.name,
                                            isSelected: currentASRRoute == .speechService(profile.id)
                                        ) {
                                            store.setActiveASR(id: profile.id)
                                            modelGroups.voiceInputGroupId = nil
                                            openDropdown = nil
                                        }
                                    }
                                }

                                if !modelGroups.groups.isEmpty {
                                    overviewDropdownSectionHeader("Model Groups")
                                    ForEach(modelGroups.groups) { group in
                                        InlineDropdownOptionRow(
                                            title: "\(group.name) (\(String(localized: "Group")))",
                                            isSelected: currentASRRoute == .modelGroup(group.id)
                                        ) {
                                            store.setActiveASR(id: nil)
                                            modelGroups.voiceInputGroupId = group.id
                                            openDropdown = nil
                                        }
                                    }
                                }
                            }
                        }
                        .frame(width: 240, alignment: .trailing)
                    }

                    if case .modelGroup(let gid) = currentASRRoute,
                       let note = groupState.voiceInputStatus(
                           for: gid,
                           store: modelGroups,
                           providers: appState.providers.providers
                       ) {
                        InlineStatus(kind: .info, message: "\(note)")
                    }
                }
                .zIndex(openDropdown == .asrRoute ? 50 : 0)

                SettingsDivider()

                // Voice Output (TTS)
                VStack(alignment: .leading, spacing: AppSpacing.xSmall) {
                    SettingsRow("Voice Output (TTS)", caption: "Message read-aloud synthesis.") {
                        overviewSelectField(
                            kind: .ttsRoute,
                            selectedText: currentTTSRouteLabel
                        ) {
                            overviewDropdownPanel(maxHeight: 220) {
                                InlineDropdownOptionRow(
                                    title: String(localized: "System Voice (Auto)"),
                                    isSelected: currentTTSRoute == .system
                                ) {
                                    store.setActiveTTS(id: nil)
                                    modelGroups.voiceOutputGroupId = nil
                                    openDropdown = nil
                                }

                                if !ttsProfiles.isEmpty {
                                    overviewDropdownSectionHeader("Voice Services")
                                    ForEach(ttsProfiles) { profile in
                                        InlineDropdownOptionRow(
                                            title: profile.name,
                                            isSelected: currentTTSRoute == .speechService(profile.id)
                                        ) {
                                            store.setActiveTTS(id: profile.id)
                                            modelGroups.voiceOutputGroupId = nil
                                            openDropdown = nil
                                        }
                                    }
                                }

                                if !modelGroups.groups.isEmpty {
                                    overviewDropdownSectionHeader("Model Groups")
                                    ForEach(modelGroups.groups) { group in
                                        InlineDropdownOptionRow(
                                            title: "\(group.name) (\(String(localized: "Group")))",
                                            isSelected: currentTTSRoute == .modelGroup(group.id)
                                        ) {
                                            store.setActiveTTS(id: nil)
                                            modelGroups.voiceOutputGroupId = group.id
                                            openDropdown = nil
                                        }
                                    }
                                }
                            }
                        }
                        .frame(width: 240, alignment: .trailing)
                    }

                    if case .modelGroup(let gid) = currentTTSRoute,
                       let note = groupState.voiceOutputStatus(
                           for: gid,
                           store: modelGroups,
                           providers: appState.providers.providers
                       ) {
                        InlineStatus(kind: .info, message: "\(note)")
                    }
                }
                .zIndex(openDropdown == .ttsRoute ? 50 : 0)
            }
            .zIndex(openDropdown != nil ? 40 : 10)

            if store.profiles.isEmpty {
                SettingsSection(title: "Voice Services") {
                    VStack(alignment: .leading, spacing: AppSpacing.small) {
                        Text("Add Google Gemini, OpenAI, Fish Audio, MiniMax, Doubao, DashScope, ElevenLabs, Deepgram, Cartesia, or any OpenAI-compatible service under one unified profile.")
                            .font(AppTypography.interfaceCaption)
                            .foregroundStyle(AppColors.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)

                        HStack(spacing: AppSpacing.small) {
                            if let gemini = SpeechServicePresetCatalog.preset(id: "google-gemini") {
                                Button("Add Google Gemini") {
                                    onAddServicePreset(gemini)
                                }
                                .buttonStyle(.charcoalProminent)
                            }
                            if let fish = SpeechServicePresetCatalog.preset(id: "fish-audio") {
                                Button("Add Fish Audio") {
                                    onAddServicePreset(fish)
                                }
                                .buttonStyle(.settingsOutline)
                            }
                        }
                    }
                }
            }

            SettingsSection(title: "Microphone") {
                SettingsRow("Microphone Access") {
                    HStack(spacing: AppSpacing.small) {
                        micBadge

                        switch micStatus {
                        case .notDetermined:
                            Button("Request Access") {
                                Task {
                                    _ = await micAuthorizer.requestAccess()
                                    refreshMicStatus()
                                }
                            }
                            .buttonStyle(.settingsOutline)
                        case .denied, .restricted:
                            Button("Open System Settings") {
                                PrivacySettingsOpener.openMicrophoneSettings()
                            }
                            .buttonStyle(.settingsOutline)
                        case .authorized:
                            Button("System Settings") {
                                PrivacySettingsOpener.openMicrophoneSettings()
                            }
                            .buttonStyle(.settingsOutline)
                        }
                    }
                }
            }

            if openDropdown != nil {
                Color.clear
                    .frame(height: 180)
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
            refreshMicStatus()
        }
        .onDisappear {
            openDropdown = nil
        }
        #if canImport(AppKit)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refreshMicStatus()
        }
        #endif
    }

    private func overviewSelectField<DropdownContent: View>(
        kind: OverviewDropdownKind,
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

    private func overviewDropdownPanel<Content: View>(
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

    private func overviewDropdownSectionHeader(_ title: LocalizedStringKey) -> some View {
        Text(title)
            .font(AppTypography.interfaceCaption2.weight(.semibold))
            .foregroundStyle(AppColors.textMuted)
            .padding(.horizontal, AppSpacing.small)
            .padding(.top, 6)
            .padding(.bottom, 2)
    }

    @ViewBuilder
    private var micBadge: some View {
        switch micStatus {
        case .authorized:
            SettingsBadge("Allowed", tone: .positive)
        case .notDetermined:
            SettingsBadge("Not Requested", tone: .neutral)
        case .denied, .restricted:
            SettingsBadge("Denied", tone: .danger)
        }
    }

    private func refreshMicStatus() {
        micStatus = micAuthorizer.authorizationStatus()
    }
}
