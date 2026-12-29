import AppKit
import Observation

/// What one window presents: its conversation (through a ChatStore of its own), its Work
/// Surface and Files, and whether it shows the chat or Settings. Runs, conversations and every
/// other store belong to the app and are shared by all windows.
@MainActor
@Observable
final class WindowSession: Identifiable {
    struct MessageJumpRequest: Equatable {
        let conversationID: UUID
        let messageID: UUID
        let token = UUID()
    }

    /// The scene every Limare window belongs to.
    static let sceneID = "conversation"

    let id = UUID()
    let chat: ChatStore
    let workSurface: WorkSurfaceStore
    let files: FilesSurfaceStore
    /// The Changes surface: Git's view of the working directory and the review comments on it.
    let changes: GitReviewStore
    var screen: AppScreen = .chat
    /// Pending scroll target after opening a full-text search hit.
    var pendingMessageJump: MessageJumpRequest? = nil
    /// The scheduled-task manager's selection, editor and error, shared by its two columns.
    let scheduledPanel = ScheduledPanelState()
    /// Bumped by the Focus Composer command; the composer makes its editor first responder.
    var composerFocusRequest = 0
    /// Quoting a reply focuses the composer at the end of the inserted text.
    var composerFocusAtEndRequest = 0
    /// The Run Details sheet of the shown conversation's latest run is open.
    var showsRunDetails = false
    /// The worktree details sheet's conversation.
    var worktreeDetails: UUID?
    /// Removing worktrees that hold uncommitted work waits on this question.
    var worktreeRemovalPrompt: WorktreeRemovalPrompt?
    /// Currently inspected subagent task in the Work Surface `Subagents` tab (`nil` shows list).
    var selectedSubagentTaskID: UUID? = nil
    /// Bumped when opening a task detail specifically to focus its continue/steer input field.
    var subagentContinueFocusRequest = 0
    /// The last request a composer acted on. A request made from Settings is acted on when the
    /// chat's composer appears.
    @ObservationIgnored var composerFocusServed = 0
    @ObservationIgnored weak var app: AppState?
    /// The AppKit window presenting this session, once it is on screen.
    @ObservationIgnored weak var hostWindow: NSWindow?
    /// Refreshes Changes when a run of the shown conversation ends.
    @ObservationIgnored private var runSubscription: ConversationRunSubscription?

    init(chat: ChatStore, reviewComments: ReviewCommentStore) {
        self.chat = chat
        self.workSurface = WorkSurfaceStore()
        self.files = FilesSurfaceStore()
        self.changes = GitReviewStore(comments: reviewComments)
    }

    var conversationID: UUID? { chat.viewedConversationID }
    var conversation: ConversationRecord? { chat.viewedConversation }

    /// Switches this window to chat, populates the draft with `prompt`, and focuses the composer at the end.
    func openChatWithPrompt(_ prompt: String, preferEmptyOverwrite: Bool = true) {
        screen = .chat
        let trimmedDraft = chat.draft.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedDraft.isEmpty {
            chat.draft = prompt
        } else if preferEmptyOverwrite {
            chat.draft += "\n" + prompt
        } else {
            chat.draft = prompt
        }
        composerFocusAtEndRequest += 1
    }

    /// Shows a conversation. Leaving another one stops what belonged to it in this window:
    /// dictation into this composer, reading one of its messages aloud, and the Computer Use
    /// session if that conversation holds it and has no run in progress. Other windows are not
    /// touched.
    func show(_ record: ConversationRecord) {
        if chat.lastLoadedConversationID != record.id,
           let editor = hostWindow?.firstResponder as? NativeAppKitDraftTextView,
           let visibleDraft = editor.endCompositionForConversationSwitch() {
            // The input method owns marked text and may not have sent textDidChange yet.
            // Preserve what is visible in the old conversation before ending composition;
            // otherwise its late callbacks can write into the newly selected conversation.
            chat.draft = visibleDraft
        }
        guard let app else {
            chat.loadConversation(record)
            return
        }
        if let leaving = chat.lastLoadedConversationID, leaving != record.id {
            if app.voiceInput.isTarget(chat) { app.voiceInput.cancel() }
            if let playing = app.voiceOutput.state.activeMessageID, chat.messages.contains(where: { $0.id == playing }) {
                app.voiceOutput.stop()
            }
            selectedSubagentTaskID = nil
        }
        chat.loadConversation(record)
        if app.focusedWindow === self, app.conversations.activeConversationID != record.id {
            app.conversations.activeConversationID = record.id
        }
        syncFilesRoot()
        app.windowContentChanged()
    }

    /// Files follow the effective working directory of the window's conversation. File tabs
    /// belong to a workspace: they close when it changes, and stay open when the next
    /// conversation works in the same one.
    func syncFilesRoot() {
        guard let app else { return }
        let root = conversationID.map { app.conversations.effectiveWorkingDirectory(for: $0) }
        if root != files.rootURL {
            workSurface.clearFilePreviews()
        }
        files.setRootURL(root)
        syncChanges()
    }

    // MARK: - Changes

    func syncChanges() {
        guard let app else { return }
        let root = conversationID.map { app.conversations.effectiveWorkingDirectory(for: $0) }
        var effectiveReviewWorkspace = root
        if conversation?.worktree == nil,
           let root,
           GitReviewService.enclosingGitEntry(of: root) == nil,
           GitReviewService.nestedRepositories(in: root).count != 1,
           let conv = conversation {
            let siblings = conv.projectID.map { pid in
                app.conversations.conversations.filter { $0.projectID == pid }
            } ?? []
            if let touched = GitReviewService.discoverTouchedRepository(in: conv, siblings: siblings, workspace: root) {
                effectiveReviewWorkspace = touched
            }
        }
        changes.log = { [weak app] line in app?.logs.info("Changes", line) }
        changes.bind(workspace: effectiveReviewWorkspace, conversationID: conversationID, refresh: showsChanges,
                     taskBase: conversation?.worktree?.baseCommit, taskBaseName: conversation?.worktree?.baseName)
        if runSubscription == nil {
            runSubscription = app.conversationRuns.observe { [weak self] event in
                guard let self, case .runFinished(let conversationID, _, _, _) = event,
                      conversationID == self.conversationID else { return }
                self.syncChanges()
                self.refreshChanges(.runFinished)
            }
        }
    }

    /// The window closed. Its comments stay with their conversation.
    func closeChanges() {
        changes.saveEditor()
        runSubscription?.cancel()
        runSubscription = nil
    }

    /// A Changes tab is open in this window.
    var showsChanges: Bool { workSurface.tabs.contains { $0.kind == .changes } }

    func reviewWorktree() {
        addSurface(.changes)
        changes.showTaskReview()
    }

    /// Refreshes Changes if this window shows it.
    func refreshChanges(_ reason: GitReviewStore.RefreshReason) {
        guard showsChanges else { return }
        changes.refresh(reason)
    }

    /// A subtask's conversation is written by its run; review comments go to its parent.
    var canAddReviewToMessage: Bool { conversation?.isNativeDelegationChild != true }

    /// Puts the review comments into the composer after what is already there, takes them out of
    /// Changes, hides the Work Surface and focuses the composer. Nothing is sent.
    func addReviewToMessage() {
        guard canAddReviewToMessage, let message = changes.takeMessage() else { return }
        chat.draft = GitReviewMessageBuilder.appending(message, to: chat.draft)
        workSurface.hide()
        composerFocusRequest += 1
    }

    // MARK: - Work Surface

    func addSurface(_ kind: WorkSurfaceKind) {
        guard let app else { return }
        if kind == .browser {
            if !workSurface.tabs.contains(where: { $0.kind == .browser }) {
                workSurface.openBrowser()
            } else {
                let key = UUID().uuidString
                let rt = BrowserRuntime(
                    websiteDataStore: app.browser.websiteDataStore,
                    attachmentStore: app.attachments,
                    artifactStore: app.artifacts,
                    logs: app.logs,
                    snapshotProvider: app.browser.snapshotProvider
                )
                let tab = BrowserTab(
                    conversationID: UUID(),
                    runtime: rt,
                    owner: .user
                )
                workSurface.additionalBrowsers[key] = tab
                workSurface.open(kind: .browser, contentID: key, title: String(localized: "Browser"))
            }
        } else if kind == .changes {
            workSurface.open(kind: .changes, contentID: WorkSurfaceStore.changesID)
            syncChanges()
            changes.refresh(.opened)
        } else if kind == .files {
            openFilesTree()
        } else if kind == .subagents {
            openSubagents()
        }
    }

    /// Opens or focuses the Subagents tab in the Right Work Surface, optionally drilling into `taskID`.
    func openSubagents(taskID: UUID? = nil, focusContinueInput: Bool = false) {
        selectedSubagentTaskID = taskID
        workSurface.openSubagents()
        if focusContinueInput {
            subagentContinueFocusRequest += 1
        }
    }

    /// Opens or focuses a Voice Transcript tab inside the Right Work Surface.
    func openVoiceTranscript(_ record: VoiceCallRecord) {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        let title = "\(String(localized: "Voice Transcript")) · \(formatter.string(from: record.startedAt))"
        workSurface.open(
            kind: .voiceTranscript,
            contentID: record.id.uuidString,
            title: title,
            systemImage: "text.bubble"
        )
    }

    /// Shows a Files tab with nothing previewed: one already open, else the navigator, else a new one.
    private func openFilesTree() {
        if let tab = workSurface.tabs.first(where: { $0.kind == .files && filesStore(for: $0)?.previewSource == nil }) {
            filesStore(for: tab)?.clearSelection()
            workSurface.focus(id: tab.id)
        } else if !workSurface.tabs.contains(where: { $0.matches(kind: .files, contentID: WorkSurfaceStore.filesNavigatorID) }) {
            workSurface.openFiles()
        } else {
            let key = UUID().uuidString
            workSurface.filePreviews[key] = FilesSurfaceStore(rootURL: files.rootURL)
            workSurface.open(kind: .files, contentID: key)
        }
    }

    // MARK: - File previews
    //
    // A Files tab shows the workspace tree and, once a file is chosen, that file's preview beside
    // it. A tab showing only the tree opens the first file chosen in place; from a tab that
    // already shows a file, the next one gets its own tab, so several files stay open at once.
    // The navigator is the Files tab backed by `files`; every other Files tab has its own store.
    // Opening a file a tab already shows focuses that tab.

    /// Previews a workspace file in its own tab.
    func previewWorkspaceFile(_ url: URL) {
        openPreviewTab { $0.selectFile(url: url) }
    }

    func previewExternalFile(_ url: URL) {
        openPreviewTab { $0.selectExternalFile(url: url) }
    }

    /// Previews a chat attachment in its own tab.
    func previewAttachment(_ attachment: ChatAttachment) {
        guard let app else { return }
        openPreviewTab { $0.selectAttachment(attachment: attachment, attachmentStore: app.attachments) }
    }

    /// Previews a conversation's artifact in its own tab.
    func previewArtifact(id: UUID, conversationID: UUID) {
        guard let artifacts = app?.artifacts else { return }
        if let source = workspaceSource(ofArtifact: id, conversationID: conversationID) {
            previewWorkspaceFile(source)
            return
        }
        openPreviewTab { $0.selectArtifact(id: id, conversationID: conversationID, artifactStore: artifacts) }
    }

    /// The workspace file an artifact was registered from, while it is still there. Such an
    /// artifact opens as that file, as a file link does in Codex: one tab with the tree's,
    /// showing the current content. The stored copy stands in once the file is gone.
    func workspaceSource(ofArtifact id: UUID, conversationID: UUID) -> URL? {
        guard let descriptor = try? app?.artifacts?.resolveDescriptor(artifactID: id, conversationID: conversationID),
              descriptor.producerProvenance == .workspaceRegistration,
              let source = descriptor.workspaceProvenance,
              let root = files.rootURL,
              FileManager.default.fileExists(atPath: source.path),
              WorkspacePathResolver.isInsideWorkspace(source.standardizedFileURL.resolvingSymlinksInPath(), workspaceURL: root)
        else { return nil }
        return source
    }

    /// Closes a Work Surface tab. A Files tab forgets the file it showed, the navigator too,
    /// so Files opens on the tree next time.
    func closeWorkSurfaceTab(id: UUID) {
        if let tab = workSurface.tabs.first(where: { $0.id == id }) {
            filesStore(for: tab)?.clearSelection()
            if tab.kind == .changes { changes.saveEditor() }
        }
        workSurface.close(id: id)
    }

    /// Opens `url`, chosen in the tree of the tab backed by `store`, the way every file click
    /// opens (`FileOpening`). A preview goes in that tab when it shows only the tree, otherwise
    /// in a tab of its own.
    func openTreeFile(_ url: URL, in store: FilesSurfaceStore) {
        FileOpening.open(url) {
            let source = FilePreviewSource.workspace(url.standardizedFileURL.resolvingSymlinksInPath())
            if let tab = filesTab(showing: source) {
                workSurface.focus(id: tab.id)
            } else if store.previewSource == nil {
                store.selectFile(url: url)
            } else {
                previewWorkspaceFile(url)
            }
        }
    }

    /// The store behind a Files tab.
    func filesStore(for tab: WorkSurfaceTab) -> FilesSurfaceStore? {
        guard tab.kind == .files else { return nil }
        return tab.contentID == WorkSurfaceStore.filesNavigatorID ? files : workSurface.filePreviews[tab.contentID]
    }

    /// A Files tab is named by the file it shows; a browser tab the user opened, by its page,
    /// as in a browser. The agent's own browser tab stays "Browser".
    func workSurfaceTitle(for tab: WorkSurfaceTab) -> String {
        switch tab.kind {
        case .files:
            return filesStore(for: tab)?.previewSource?.displayName ?? tab.kind.defaultTitle
        case .changes, .voiceTranscript, .subagents:
            return tab.title
        case .browser:
            let pageTitle = workSurface.additionalBrowsers[tab.contentID]?.title.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return pageTitle.isEmpty ? tab.title : pageTitle
        }
    }

    func workSurfaceSystemImage(for tab: WorkSurfaceTab) -> String {
        guard tab.kind == .files, filesStore(for: tab)?.previewSource != nil else { return tab.systemImage }
        return "doc.text"
    }

    /// Lets `select` validate and load a file into a new store, then focuses a tab already
    /// showing that file or opens a tab for it. A file that fails validation opens nothing.
    private func openPreviewTab(_ select: (FilesSurfaceStore) -> Void) {
        let preview = FilesSurfaceStore(rootURL: files.rootURL)
        select(preview)
        guard let source = preview.previewSource else {
            app?.logs.info("Files", "Nothing to preview: \(preview.previewState)")
            return
        }
        if let tab = filesTab(showing: source) {
            preview.clearSelection()
            workSurface.focus(id: tab.id)
            return
        }
        let key = UUID().uuidString
        workSurface.filePreviews[key] = preview
        workSurface.open(kind: .files, contentID: key, title: source.displayName)
    }

    private func filesTab(showing source: FilePreviewSource) -> WorkSurfaceTab? {
        workSurface.tabs.first { filesStore(for: $0)?.previewSource?.identity == source.identity }
    }
}
