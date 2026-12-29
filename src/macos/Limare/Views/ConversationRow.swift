import SwiftUI

struct ConversationRow: View {
    @Environment(AppState.self) private var appState
    @Environment(WindowSession.self) private var window
    @Environment(\.openWindow) private var openWindow
    let conversation: ConversationRecord
    var isIndented: Bool = false
    var searchHit: ConversationSearchHit? = nil
    var searchTokens: [String] = []

    @State private var isRenaming = false
    @State private var renameText = ""
    @State private var isConfirmingDelete = false

    /// The shown conversation, unless the window shows Schedules, whose row is the selected one then.
    private var isSelected: Bool {
        window.screen == .chat && window.conversationID == conversation.id
    }

    private var iconForegroundStyle: Color {
        if isSelected {
            return Color.primary.opacity(0.85)
        }
        return Color.secondary
    }

    var body: some View {
        SidebarRowContainer(
            isSelected: isSelected,
            isIndented: isIndented,
            onSelect: {
                if let messageID = searchHit?.matchedMessageID {
                    window.pendingMessageJump = WindowSession.MessageJumpRequest(
                        conversationID: conversation.id,
                        messageID: messageID
                    )
                }
                appState.showChat(in: window)
                appState.conversations.selectConversation(id: conversation.id)
            }
        ) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: AppSpacing.xSmall) {
                    Image(systemName: conversation.isPinned ? "pin.fill" : "bubble.left")
                        .font(AppTypography.interfaceSubheadline)
                        .foregroundStyle(iconForegroundStyle)

                    titleText
                        .lineLimit(1)
                        .truncationMode(.tail)

                    if conversation.isUnread {
                        Circle()
                            .fill(Color.accentColor)
                            .frame(width: 7, height: 7)
                            .accessibilityLabel("Unread")
                    }

                    if appState.conversationsAwaitingApproval.contains(conversation.id) {
                        Image(systemName: "hand.raised.fill")
                            .font(.caption2)
                            .foregroundStyle(.orange)
                            .help("Waiting for your approval")
                    } else if appState.conversationsAwaitingAnswer.contains(conversation.id) {
                        Image(systemName: "questionmark.bubble.fill")
                            .font(.caption2)
                            .foregroundStyle(Color.accentColor)
                            .help("Waiting for your answer")
                    } else if appState.conversationRuns.hasInterruptedRun(for: conversation.id) {
                        Image(systemName: "exclamationmark.circle.fill")
                            .font(.caption2)
                            .foregroundStyle(.orange)
                    } else if appState.conversationRuns.isPaused(conversationID: conversation.id) {
                        Image(systemName: "pause.circle.fill")
                            .font(.caption2)
                            .foregroundStyle(.orange)
                    } else if appState.conversationRuns.isActive(conversationID: conversation.id) {
                        ProgressView()
                            .controlSize(.mini)
                            .scaleEffect(0.7)
                    }

                    if let matchCount = searchHit?.matchCount, matchCount > 1 {
                        Spacer(minLength: AppSpacing.xxSmall)
                        Text("\(matchCount)")
                            .font(.system(size: 10, weight: .medium).monospacedDigit())
                            .foregroundStyle(Color.secondary)
                            .padding(.horizontal, AppSpacing.xSmall)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(Color.primary.opacity(0.06)))
                            .fixedSize()
                    }
                }

                if let snippet = searchHit?.snippet {
                    highlightedText(
                        snippet,
                        baseFont: AppTypography.interfaceCaption,
                        baseColor: Color.secondary,
                        highlightColor: Color.primary.opacity(0.9),
                        baseWeight: .regular
                    )
                    .lineLimit(2)
                    .truncationMode(.tail)
                    .padding(.leading, 20)
                }
            }
        } actions: {
            SidebarHoverIconButton(
                systemImage: conversation.isPinned ? "pin.slash" : "pin",
                tooltip: conversation.isPinned ? "Unpin Conversation" : "Pin Conversation"
            ) {
                appState.conversations.toggleConversationPinned(id: conversation.id)
            }

            SidebarHoverIconButton(
                systemImage: "archivebox",
                tooltip: "Archive Conversation"
            ) {
                appState.conversations.archiveConversation(id: conversation.id)
            }

            Menu {
                conversationMenuItems
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: AppControlHeight.small, height: AppControlHeight.small)
                    .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .frame(width: AppControlHeight.small, height: AppControlHeight.small)
            .help("Conversation Actions")
        }
        .contextMenu {
            conversationMenuItems
        }
        .sheet(isPresented: $isRenaming) {
            SidebarRenameSheet(
                title: "Rename Conversation",
                placeholder: "Conversation Title",
                text: $renameText,
                onSave: { newTitle in
                    appState.conversations.renameConversation(id: conversation.id, title: newTitle)
                    isRenaming = false
                },
                onCancel: {
                    isRenaming = false
                }
            )
        }
        .confirmationDialog(
            "Delete Conversation?",
            isPresented: $isConfirmingDelete,
            titleVisibility: .visible
        ) {
            Button("Delete Conversation", role: .destructive) {
                appState.requestDeleteConversations([conversation.id], in: window)
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Are you sure you want to permanently delete '\(conversation.displayTitle)'? This action cannot be undone.")
        }
    }

    private var titleText: Text {
        let baseColor = isSelected ? Color.primary : Color.primary.opacity(0.88)
        let baseWeight: Font.Weight = conversation.isUnread ? .semibold : .regular
        guard searchHit != nil, !searchTokens.isEmpty else {
            return Text(conversation.displayTitle)
                .font(AppTypography.interfaceSubheadline)
                .fontWeight(baseWeight)
                .foregroundStyle(baseColor)
        }
        return highlightedText(
            conversation.displayTitle,
            baseFont: AppTypography.interfaceSubheadline,
            baseColor: baseColor,
            highlightColor: Color.primary,
            baseWeight: baseWeight
        )
    }

    private func highlightedText(
        _ string: String,
        baseFont: Font,
        baseColor: Color,
        highlightColor: Color,
        baseWeight: Font.Weight
    ) -> Text {
        var attributed = AttributedString(string)
        attributed.font = baseFont.weight(baseWeight)
        attributed.foregroundColor = baseColor
        let highlightWeight: Font.Weight = baseWeight == .semibold ? .bold : .semibold
        for token in searchTokens where !token.isEmpty {
            var searchStart = string.startIndex
            while searchStart < string.endIndex,
                  let range = string.range(of: token, options: .caseInsensitive, range: searchStart..<string.endIndex, locale: .current) {
                if let lower = AttributedString.Index(range.lowerBound, within: attributed),
                   let upper = AttributedString.Index(range.upperBound, within: attributed) {
                    attributed[lower..<upper].font = baseFont.weight(highlightWeight)
                    attributed[lower..<upper].foregroundColor = highlightColor
                }
                searchStart = range.upperBound
            }
        }
        return Text(attributed)
    }

    @ViewBuilder
    private var conversationMenuItems: some View {
        if conversation.worktree != nil {
            Button { window.worktreeDetails = conversation.id } label: {
                Label("Worktree…", systemImage: "arrow.triangle.branch")
            }
        }
        Button {
            appState.prepareWindow(for: conversation.id)
            openWindow(id: WindowSession.sceneID)
        } label: {
            Label("Open in New Window", systemImage: "macwindow.badge.plus")
        }

        Divider()

        Button {
            appState.conversations.setConversationUnread(id: conversation.id, isUnread: !conversation.isUnread)
        } label: {
            if conversation.isUnread {
                Label("Mark as Read", systemImage: "envelope.open")
            } else {
                Label("Mark as Unread", systemImage: "envelope.badge")
            }
        }

        Button {
            MessageClipboard.copy(text: conversation.id.uuidString)
        } label: {
            Label("Copy Conversation ID", systemImage: "doc.on.doc")
        }

        Button {
            renameText = conversation.displayTitle
            isRenaming = true
        } label: {
            Label("Rename", systemImage: "pencil")
        }

        Button {
            appState.conversations.toggleConversationPinned(id: conversation.id)
        } label: {
            Label(
                conversation.isPinned ? "Unpin Conversation" : "Pin Conversation",
                systemImage: conversation.isPinned ? "pin.slash" : "pin"
            )
        }

        Menu("Move to Project") {
            Button("None (Standalone)") {
                appState.conversations.moveConversation(id: conversation.id, toProjectID: nil)
            }
            if !appState.conversations.projects.isEmpty {
                Divider()
                ForEach(appState.conversations.projects) { proj in
                    Button(proj.name) {
                        appState.conversations.moveConversation(id: conversation.id, toProjectID: proj.id)
                    }
                }
            }
        }

        Button {
            appState.conversations.archiveConversation(id: conversation.id)
        } label: {
            Label("Archive Conversation", systemImage: "archivebox")
        }

        Button {
            appState.showChat(in: window)
            appState.conversations.selectConversation(id: conversation.id)
            window.chat.compactConversation()
        } label: {
            Label("Compact Conversation", systemImage: "arrow.down.right.and.arrow.up.left")
        }
        .disabled(!appState.conversationRuns.canStartRun(conversationID: conversation.id))
        .help("Summarize the earlier conversation so each request sends less (/compact)")

        Divider()

        Button(role: .destructive) {
            isConfirmingDelete = true
        } label: {
            Label("Delete Conversation…", systemImage: "trash")
        }
    }
}
