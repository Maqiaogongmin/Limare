import SwiftUI
#if canImport(AppKit)
import AppKit
#endif

struct InlineVoiceDropdownPanel: View {
    let capabilityKey: String
    let voiceList: DeclarativeCatalogQuerySpec?
    let suggestedVoices: [SpeechVoiceOption]
    let catalogURL: String?
    let resolvedBaseURL: String
    let authScheme: SpeechAuthScheme
    let apiKey: String?
    let commonHeaders: [String: String]
    let language: LiveVoiceLanguage
    let modelID: String
    let currentVoiceID: String
    let ttsFallbackSpec: DeclarativeTTSSpec?
    let livePreviewHandler: (@MainActor (String) async throws -> Void)?
    let logs: DebugLogStore?
    let onSelect: (String, String?) -> Void

    @State private var searchText = ""
    @State private var debouncedQuery = ""
    @State private var selectedScope: String
    @State private var selectedLanguageFilter: String? = nil

    @State private var loadedVoices: [DiscoveredSpeechVoice] = []
    @State private var hasLoadedRemote = false
    @State private var fetchGeneration = 0
    @State private var nextCursor: String?
    @State private var hasMore = false
    @State private var isLoading = false
    @State private var isLoadingMore = false
    @State private var fetchError: String?

    @State private var previewingVoiceID: String?
    @State private var previewError: String?
    @State private var previewTask: Task<Void, Never>?
    @State private var searchDebounceTask: Task<Void, Never>?
    @State private var fetchTask: Task<Void, Never>?
    @State private var previewPlayer = AudioDataPlayer()

    private let httpClient = DeclarativeSpeechHTTPClient()

    init(
        capabilityKey: String,
        voiceList: DeclarativeCatalogQuerySpec?,
        suggestedVoices: [SpeechVoiceOption],
        catalogURL: String?,
        resolvedBaseURL: String,
        authScheme: SpeechAuthScheme,
        apiKey: String?,
        commonHeaders: [String: String],
        language: LiveVoiceLanguage,
        modelID: String,
        currentVoiceID: String,
        ttsFallbackSpec: DeclarativeTTSSpec?,
        livePreviewHandler: (@MainActor (String) async throws -> Void)?,
        logs: DebugLogStore? = nil,
        onSelect: @escaping (String, String?) -> Void
    ) {
        self.capabilityKey = capabilityKey
        self.voiceList = voiceList
        self.suggestedVoices = suggestedVoices
        self.catalogURL = catalogURL
        self.resolvedBaseURL = resolvedBaseURL
        self.authScheme = authScheme
        self.apiKey = apiKey
        self.commonHeaders = commonHeaders
        self.language = language
        self.modelID = modelID
        self.currentVoiceID = currentVoiceID
        self.ttsFallbackSpec = ttsFallbackSpec
        self.livePreviewHandler = livePreviewHandler
        self.logs = logs
        self.onSelect = onSelect
        _selectedScope = State(initialValue: voiceList?.scopes.first?.id ?? "")
    }

    private var trimmedCurrentVoiceID: String {
        currentVoiceID.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var supportsRemoteQuerySearch: Bool {
        guard let voiceList else { return false }
        if voiceList.pathTemplate.contains("{{query}}") { return true }
        if voiceList.bodyTemplate?.contains("{{query}}") == true { return true }
        return false
    }

    private var fallbackCatalogItems: [DiscoveredSpeechVoice] {
        suggestedVoices.map { opt in
            let parsedName: String
            let parsedCategory: String?
            if let paren = opt.label.range(of: " — ") {
                parsedName = String(opt.label[..<paren.lowerBound])
                parsedCategory = String(opt.label[paren.upperBound...])
            } else {
                parsedName = opt.label
                parsedCategory = nil
            }
            return DiscoveredSpeechVoice(
                id: opt.id,
                name: parsedName,
                category: parsedCategory,
                languages: [],
                description: nil,
                previewURL: nil,
                previewRequiresAuth: false
            )
        }
    }

    private var baseDisplayedVoices: [DiscoveredSpeechVoice] {
        let source: [DiscoveredSpeechVoice]
        if voiceList == nil {
            source = fallbackCatalogItems
        } else if !hasLoadedRemote && fetchError == nil {
            source = fallbackCatalogItems
        } else if fetchError != nil && loadedVoices.isEmpty {
            let isDefaultScope = selectedScope == (voiceList?.scopes.first?.id ?? "")
            let isDefaultQuery = debouncedQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            source = (isDefaultScope && isDefaultQuery) ? fallbackCatalogItems : []
        } else {
            source = loadedVoices
        }

        var filtered = source.filter { voice in
            if let selectedLanguageFilter {
                let matchesLang = voice.languages.contains {
                    $0.caseInsensitiveCompare(selectedLanguageFilter) == .orderedSame
                }
                if !matchesLang { return false }
            }
            let needle = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !needle.isEmpty && !supportsRemoteQuerySearch {
                return voice.name.localizedCaseInsensitiveContains(needle)
                    || voice.id.localizedCaseInsensitiveContains(needle)
                    || (voice.category?.localizedCaseInsensitiveContains(needle) == true)
                    || (voice.description?.localizedCaseInsensitiveContains(needle) == true)
                    || voice.languages.contains(where: { $0.localizedCaseInsensitiveContains(needle) })
            }
            return true
        }

        let needle = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedCurrentVoiceID.isEmpty,
           needle.isEmpty,
           selectedLanguageFilter == nil,
           !filtered.contains(where: { $0.id == trimmedCurrentVoiceID }) {
            let synthetic = DiscoveredSpeechVoice(
                id: trimmedCurrentVoiceID,
                name: trimmedCurrentVoiceID,
                category: String(localized: "Custom"),
                languages: [],
                description: nil,
                previewURL: nil,
                previewRequiresAuth: false
            )
            filtered.insert(synthetic, at: 0)
        }

        return filtered
    }

    private var availableLanguages: [String] {
        var ordered: [String] = []
        var seen = Set<String>()
        for voice in loadedVoices {
            for raw in voice.languages {
                let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                let key = clean.lowercased()
                guard !clean.isEmpty, seen.insert(key).inserted else { continue }
                ordered.append(clean)
            }
        }
        return ordered
    }

    private var showsSearchOrRefreshRow: Bool {
        voiceList != nil || fallbackCatalogItems.count > 8
    }

    private var validCatalogURL: URL? {
        guard let catalogURL,
              let url = URL(string: catalogURL),
              url.scheme?.lowercased() == "https" else {
            return nil
        }
        return url
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: AppRadius.card + 1, style: .continuous)
        VStack(alignment: .leading, spacing: AppSpacing.xxSmall) {
            if let voiceList, !voiceList.scopes.isEmpty {
                SettingsSegmentedPicker(
                    selection: $selectedScope,
                    options: voiceList.scopes.map { (value: $0.id, title: $0.label) }
                )
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 6)
                .padding(.top, 6)
            }

            if showsSearchOrRefreshRow {
                HStack(spacing: AppSpacing.xxSmall) {
                    TextField(
                        supportsRemoteQuerySearch ? "Search voices online…" : "Filter voices…",
                        text: $searchText
                    )
                    .textFieldStyle(.plain)
                    .font(AppTypography.interfaceCaption)
                    .padding(.horizontal, AppSpacing.xSmall)
                    .frame(height: 24)
                    .background(
                        RoundedRectangle(cornerRadius: AppRadius.row, style: .continuous)
                            .fill(Color.primary.opacity(0.04))
                    )

                    if voiceList != nil {
                        Button {
                            searchDebounceTask?.cancel()
                            debouncedQuery = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
                            loadFirstPage(forceRefresh: true)
                        } label: {
                            if isLoading {
                                ProgressView().controlSize(.mini)
                                    .frame(width: 24, height: 24)
                            } else {
                                Image(systemName: "arrow.clockwise")
                                    .font(.system(size: 11, weight: .medium))
                                    .frame(width: 24, height: 24)
                            }
                        }
                        .buttonStyle(.settingsOutline)
                        .disabled(isLoading)
                        .help("Refresh voice catalog")
                    }
                }
                .padding(.horizontal, 6)
                .padding(.top, (voiceList?.scopes.isEmpty ?? true) ? 6 : 2)
            }

            if availableLanguages.count >= 2 {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 4) {
                        languagePill(title: String(localized: "All"), languageCode: nil)
                        ForEach(availableLanguages, id: \.self) { lang in
                            languagePill(title: lang.uppercased(), languageCode: lang)
                        }
                    }
                    .padding(.horizontal, 6)
                }
            }

            if let fetchError {
                HStack(spacing: AppSpacing.xSmall) {
                    Text(fetchError)
                        .font(AppTypography.interfaceCaption2)
                        .foregroundStyle(AppColors.statusWarning)
                        .lineLimit(2)
                    Spacer(minLength: 0)
                    if voiceList != nil {
                        Button("Retry") {
                            loadFirstPage(forceRefresh: true)
                        }
                        .font(.system(size: 11, weight: .medium))
                        .buttonStyle(.settingsOutline)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 2)
            }

            if let previewError {
                Text(previewError)
                    .font(AppTypography.interfaceCaption2)
                    .foregroundStyle(AppColors.statusError)
                    .lineLimit(2)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 2)
            }

            voiceListArea

            if let url = validCatalogURL {
                Divider()
                    .opacity(0.6)
                HStack {
                    Spacer(minLength: 0)
                    #if canImport(AppKit)
                    Button {
                        NSWorkspace.shared.open(url)
                    } label: {
                        Label("Official Library", systemImage: "arrow.up.right.square")
                            .font(AppTypography.interfaceCaption2)
                            .foregroundStyle(AppColors.textSecondary)
                    }
                    .buttonStyle(.plain)
                    .padding(.horizontal, 8)
                    .padding(.bottom, 6)
                    #endif
                }
            }
        }
        .background(
            shape
                .fill(AppColors.raisedSurface)
                .shadow(color: .black.opacity(0.14), radius: 14, x: 0, y: 6)
        )
        .overlay(shape.strokeBorder(AppColors.cardStroke, lineWidth: 1))
        .contentShape(shape)
        .onTapGesture {}
        .onAppear {
            if voiceList != nil {
                loadFirstPage(forceRefresh: false)
            }
        }
        .onDisappear {
            cancelAll()
        }
        .onChange(of: selectedScope) {
            selectedLanguageFilter = nil
            loadedVoices = []
            nextCursor = nil
            hasMore = false
            hasLoadedRemote = false
            fetchError = nil
            loadFirstPage(forceRefresh: false)
        }
        .onChange(of: searchText) { _, newValue in
            guard supportsRemoteQuerySearch else { return }
            searchDebounceTask?.cancel()
            searchDebounceTask = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(300))
                guard !Task.isCancelled else { return }
                let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
                if debouncedQuery != trimmed {
                    debouncedQuery = trimmed
                    loadFirstPage(forceRefresh: false)
                }
            }
        }
    }

    // MARK: - List Body

    @ViewBuilder
    private var voiceListArea: some View {
        if isLoading && loadedVoices.isEmpty && fallbackCatalogItems.isEmpty {
            HStack(spacing: AppSpacing.xSmall) {
                ProgressView().controlSize(.small)
                Text("Loading voices…")
                    .font(AppTypography.interfaceCaption)
                    .foregroundStyle(AppColors.textSecondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, AppSpacing.medium)
        } else if baseDisplayedVoices.isEmpty {
            Text("No matching voices found.")
                .font(AppTypography.interfaceCaption)
                .foregroundStyle(AppColors.textSecondary)
                .frame(maxWidth: .infinity)
                .padding(.vertical, AppSpacing.medium)
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 1) {
                    ForEach(baseDisplayedVoices) { voice in
                        InlineVoiceOptionRow(
                            voice: voice,
                            isSelected: voice.id == trimmedCurrentVoiceID,
                            isPreviewing: previewingVoiceID == voice.id,
                            onSelect: {
                                cancelAll()
                                onSelect(voice.id, voice.name == voice.id ? nil : voice.name)
                            },
                            onTogglePreview: {
                                togglePreview(for: voice)
                            }
                        )
                    }

                    if hasMore && voiceList != nil {
                        HStack {
                            Spacer()
                            Button {
                                loadNextPage()
                            } label: {
                                if isLoadingMore {
                                    ProgressView().controlSize(.small)
                                } else {
                                    Text("Load More")
                                }
                            }
                            .buttonStyle(.settingsOutline)
                            .disabled(isLoadingMore)
                            Spacer()
                        }
                        .padding(.vertical, AppSpacing.xSmall)
                    }
                }
                .padding(4)
            }
            .frame(maxHeight: 240)
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func languagePill(title: String, languageCode: String?) -> some View {
        let isSelected = selectedLanguageFilter == languageCode
        let shape = Capsule()
        return Button {
            selectedLanguageFilter = languageCode
        } label: {
            Text(title)
                .font(.system(size: 10.5, weight: isSelected ? .semibold : .regular))
                .foregroundStyle(isSelected ? AppColors.sendGlyph : AppColors.textSecondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(shape.fill(isSelected ? AppColors.sendFill : Color.primary.opacity(0.05)))
        }
        .buttonStyle(.plain)
    }

    // MARK: - Networking & Cache

    private func cacheKey(query: String) -> VoiceCatalogCache.CacheKey {
        VoiceCatalogCache.CacheKey(
            resolvedBaseURL: resolvedBaseURL,
            authScheme: authScheme,
            apiKey: apiKey,
            commonHeaders: commonHeaders,
            spec: voiceList,
            capability: capabilityKey,
            scope: selectedScope,
            query: supportsRemoteQuerySearch ? query : ""
        )
    }

    private func loadFirstPage(forceRefresh: Bool) {
        guard let voiceList else { return }
        fetchTask?.cancel()
        fetchGeneration &+= 1
        let generation = fetchGeneration
        isLoadingMore = false
        fetchError = nil

        let queryVal = supportsRemoteQuerySearch ? debouncedQuery : ""
        let key = cacheKey(query: queryVal)
        if !forceRefresh, let cached = VoiceCatalogCache.shared.voices(for: key) {
            loadedVoices = cached.items
            nextCursor = cached.nextCursor
            hasMore = cached.hasMore
            hasLoadedRemote = true
            isLoading = false
            return
        }

        isLoading = true
        fetchTask = Task { @MainActor in
            defer {
                if generation == fetchGeneration {
                    isLoading = false
                }
            }
            do {
                let pageResult = try await httpClient.queryVoices(
                    baseURL: resolvedBaseURL,
                    authScheme: authScheme,
                    apiKey: apiKey,
                    commonHeaders: commonHeaders,
                    spec: voiceList,
                    query: queryVal,
                    page: 1,
                    cursor: nil,
                    scope: selectedScope
                )
                guard !Task.isCancelled, generation == fetchGeneration else { return }
                loadedVoices = pageResult.items
                nextCursor = pageResult.nextCursor
                hasMore = pageResult.hasMore
                hasLoadedRemote = true
                VoiceCatalogCache.shared.storeVoices(
                    VoiceCatalogCache.VoiceEntry(
                        items: pageResult.items,
                        nextCursor: pageResult.nextCursor,
                        hasMore: pageResult.hasMore,
                        fetchedAt: Date()
                    ),
                    for: key
                )
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, generation == fetchGeneration else { return }
                fetchError = error.localizedDescription
                logs?.error("SpeechService", "Voice catalog fetch (\(capabilityKey)) failed: \(error.localizedDescription)")
            }
        }
    }

    private func loadNextPage() {
        guard let voiceList, hasMore, !isLoadingMore, !isLoading else { return }
        let generation = fetchGeneration
        isLoadingMore = true
        fetchError = nil

        let queryVal = supportsRemoteQuerySearch ? debouncedQuery : ""
        let key = cacheKey(query: queryVal)
        let cursorSnapshot = nextCursor
        let nextPageNumber = (Int(cursorSnapshot ?? "") ?? 2)

        fetchTask = Task { @MainActor in
            defer {
                if generation == fetchGeneration {
                    isLoadingMore = false
                }
            }
            do {
                let pageResult = try await httpClient.queryVoices(
                    baseURL: resolvedBaseURL,
                    authScheme: authScheme,
                    apiKey: apiKey,
                    commonHeaders: commonHeaders,
                    spec: voiceList,
                    query: queryVal,
                    page: nextPageNumber,
                    cursor: cursorSnapshot,
                    scope: selectedScope
                )
                guard !Task.isCancelled, generation == fetchGeneration else { return }

                var merged = loadedVoices
                var seen = Set(merged.map(\.id))
                for item in pageResult.items where seen.insert(item.id).inserted {
                    merged.append(item)
                }
                loadedVoices = merged
                nextCursor = pageResult.nextCursor
                hasMore = pageResult.hasMore
                hasLoadedRemote = true
                VoiceCatalogCache.shared.storeVoices(
                    VoiceCatalogCache.VoiceEntry(
                        items: merged,
                        nextCursor: pageResult.nextCursor,
                        hasMore: pageResult.hasMore,
                        fetchedAt: Date()
                    ),
                    for: key
                )
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, generation == fetchGeneration else { return }
                fetchError = error.localizedDescription
                logs?.error("SpeechService", "Voice catalog fetch (\(capabilityKey)) failed: \(error.localizedDescription)")
            }
        }
    }

    // MARK: - 2-Tier Preview Playback

    private func togglePreview(for voice: DiscoveredSpeechVoice) {
        if previewingVoiceID == voice.id {
            previewTask?.cancel()
            previewTask = nil
            previewPlayer.stop()
            previewingVoiceID = nil
            return
        }

        previewTask?.cancel()
        previewPlayer.stop()
        previewError = nil
        previewingVoiceID = voice.id

        previewTask = Task { @MainActor in
            defer {
                if previewingVoiceID == voice.id {
                    previewingVoiceID = nil
                }
            }
            do {
                if let previewURL = voice.previewURL, !previewURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    let audio = try await httpClient.fetchVoicePreviewAudio(
                        urlString: previewURL,
                        serviceBaseURL: resolvedBaseURL,
                        authScheme: authScheme,
                        apiKey: apiKey,
                        commonHeaders: commonHeaders,
                        requiresAuth: voice.previewRequiresAuth
                    )
                    try AVAudioDataValidator().validate(audio)
                    try await previewPlayer.play(data: audio)
                } else if let ttsFallbackSpec {
                    let audio = try await httpClient.synthesizeSpeech(
                        baseURL: resolvedBaseURL,
                        authScheme: authScheme,
                        apiKey: apiKey,
                        commonHeaders: commonHeaders,
                        spec: ttsFallbackSpec,
                        modelID: modelID,
                        voiceID: voice.id,
                        language: language,
                        text: language.testGreetingText
                    )
                    try AVAudioDataValidator().validate(audio)
                    try await previewPlayer.play(data: audio)
                } else if let livePreviewHandler {
                    try await livePreviewHandler(voice.id)
                } else {
                    previewError = String(localized: "No preview sample or synthesis endpoint is available for this voice.")
                }
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                previewError = error.localizedDescription
                logs?.error("SpeechService", "Voice preview (\(capabilityKey), voice: \(voice.id)) failed: \(error.localizedDescription)")
            }
        }
    }

    private func cancelAll() {
        searchDebounceTask?.cancel()
        searchDebounceTask = nil
        fetchTask?.cancel()
        fetchTask = nil
        previewTask?.cancel()
        previewTask = nil
        previewPlayer.stop()
        previewingVoiceID = nil
    }
}

private struct InlineVoiceOptionRow: View {
    let voice: DiscoveredSpeechVoice
    let isSelected: Bool
    let isPreviewing: Bool
    let onSelect: () -> Void
    let onTogglePreview: () -> Void

    @State private var isHoveringRow = false
    @State private var isHoveringPlay = false

    private var subtitleText: String? {
        var parts: [String] = []
        if let category = voice.category, !category.isEmpty, category != voice.name {
            parts.append(category)
        }
        if !voice.languages.isEmpty {
            parts.append(voice.languages.prefix(2).joined(separator: ", ").uppercased())
        }
        if voice.id != voice.name {
            parts.append(voice.id)
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    var body: some View {
        let rowShape = RoundedRectangle(cornerRadius: AppRadius.row, style: .continuous)
        let btnShape = RoundedRectangle(cornerRadius: AppRadius.row, style: .continuous)

        HStack(spacing: AppSpacing.xxSmall) {
            Button(action: onSelect) {
                HStack(spacing: AppSpacing.xSmall) {
                    Image(systemName: "checkmark")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(Color.accentColor)
                        .frame(width: 12)
                        .opacity(isSelected ? 1 : 0)

                    VStack(alignment: .leading, spacing: 1) {
                        HStack(spacing: AppSpacing.xSmall) {
                            Text(voice.name)
                                .font(AppTypography.interfaceSubheadline.weight(isSelected ? .semibold : .medium))
                                .foregroundStyle(AppColors.textPrimary)
                                .lineLimit(1)

                            if let desc = voice.description, !desc.isEmpty {
                                Text(desc)
                                    .font(AppTypography.interfaceCaption)
                                    .foregroundStyle(AppColors.textSecondary)
                                    .lineLimit(1)
                            }
                        }

                        if let subtitleText {
                            Text(subtitleText)
                                .font(AppTypography.interfaceCaption2)
                                .foregroundStyle(AppColors.textMuted)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }

                    Spacer(minLength: 0)
                }
                .padding(.leading, AppSpacing.small)
                .padding(.trailing, AppSpacing.xxSmall)
                .padding(.vertical, 4)
                .frame(minHeight: 28)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button(action: onTogglePreview) {
                Image(systemName: isPreviewing ? "stop.fill" : "play.fill")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle((isHoveringPlay || isPreviewing) ? AppColors.textPrimary : AppColors.textSecondary)
                    .frame(width: 24, height: 24)
                    .background(
                        btnShape.fill((isHoveringPlay || isPreviewing) ? Color.primary.opacity(0.08) : Color.clear)
                    )
                    .contentShape(btnShape)
            }
            .buttonStyle(.plain)
            .padding(.trailing, 3)
            .opacity((isHoveringRow || isPreviewing) ? 1 : 0)
            .allowsHitTesting(isHoveringRow || isPreviewing)
            .onHover { isHoveringPlay = $0 }
            .help(isPreviewing ? String(localized: "Stop preview") : String(localized: "Preview voice"))
            .accessibilityLabel(isPreviewing ? String(localized: "Stop preview") : String(localized: "Preview voice"))
        }
        .background(
            rowShape.fill(
                isSelected
                    ? Color.accentColor.opacity(0.10)
                    : ((isHoveringRow || isPreviewing) ? Color.primary.opacity(0.05) : Color.clear)
            )
        )
        .onHover { isHoveringRow = $0 }
    }
}

struct InlineSelectField<DropdownContent: View>: View {
    let isOpen: Bool
    let selectedText: String
    let onToggle: () -> Void
    @ViewBuilder let dropdown: () -> DropdownContent

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: AppRadius.row, style: .continuous)

        Button(action: onToggle) {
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
}

struct InlineDropdownPanel<Content: View>: View {
    let maxHeight: CGFloat
    @ViewBuilder let content: () -> Content

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: AppRadius.card + 1, style: .continuous)
        ScrollView {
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
}

struct InlineDropdownSectionHeader: View {
    let title: LocalizedStringKey

    init(_ title: LocalizedStringKey) {
        self.title = title
    }

    var body: some View {
        Text(title)
            .font(AppTypography.interfaceCaption2.weight(.semibold))
            .foregroundStyle(AppColors.textMuted)
            .padding(.horizontal, AppSpacing.small)
            .padding(.top, 6)
            .padding(.bottom, 2)
    }
}
