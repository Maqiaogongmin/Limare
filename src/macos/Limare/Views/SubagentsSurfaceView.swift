import SwiftUI
import AppKit

/// Pure presentation helpers shared between the titlebar pill, inline `delegate_task` cards,
/// and the Work Surface `Subagents` tab.
@MainActor
enum SubagentTaskPresentation {
    private static let taskIDOutputRegex = try? NSRegularExpression(
        pattern: #"task_id ([0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12})"#
    )

    static func isActive(_ status: SubagentStatus) -> Bool {
        status == .queued || status == .running
    }

    static func activeCount(in tasks: [SubagentTask]) -> Int {
        tasks.reduce(0) { $0 + (isActive($1.status) ? 1 : 0) }
    }

    static func decodedTitles(from toolInput: String) -> [String] {
        guard !toolInput.isEmpty,
              toolInput != "Receiving arguments…",
              let data = toolInput.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rawTasks = json["tasks"] as? [[String: Any]] else {
            return []
        }
        return rawTasks.compactMap { ($0["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    /// Resolves the `SubagentTask` records started by a `delegate_task` tool call.
    static func resolveTasks(
        for toolCall: ToolCallRecord,
        conversationID: UUID?,
        store: SubagentStore
    ) -> [SubagentTask] {
        guard toolCall.name == "delegate_task" else { return [] }
        let titles = decodedTitles(from: toolCall.input)

        // Primary match: exact deterministic IDs derived the same way `ToolExecutor` derives them.
        if let conversationID, let runID = toolCall.owningRunID {
            let maxCount = max(titles.count, 3)
            var matched: [SubagentTask] = []
            for index in 0..<maxCount {
                let id = ToolExecutor.delegationIdentity(
                    "subagent-v2:\(conversationID):\(runID):\(toolCall.providerCallID):\(index)"
                )
                if let task = store.tasks[id] {
                    matched.append(task)
                }
            }
            if !matched.isEmpty {
                return matched
            }
        }

        // Fallback 1: extract `task_id <UUID>` markers from the tool output (for legacy records without owningRunID).
        if !toolCall.output.isEmpty, let regex = taskIDOutputRegex {
            let range = NSRange(toolCall.output.startIndex..<toolCall.output.endIndex, in: toolCall.output)
            var seen: Set<UUID> = []
            var matched: [SubagentTask] = []
            for match in regex.matches(in: toolCall.output, range: range) {
                guard match.numberOfRanges > 1,
                      let uuidRange = Range(match.range(at: 1), in: toolCall.output),
                      let id = UUID(uuidString: String(toolCall.output[uuidRange])),
                      seen.insert(id).inserted,
                      let task = store.tasks[id] else { continue }
                matched.append(task)
            }
            if !matched.isEmpty {
                return matched
            }
        }

        // Fallback 2: match decoded titles against tasks in the conversation.
        if let conversationID, !titles.isEmpty {
            let conversationTasks = store.tasks(for: conversationID)
            var seen: Set<UUID> = []
            var matched: [SubagentTask] = []
            for title in titles {
                if let task = conversationTasks.first(where: { $0.title == title && seen.insert($0.id).inserted }) {
                    matched.append(task)
                }
            }
            return matched
        }

        return []
    }

    static func statusLabel(for task: SubagentTask) -> String {
        switch task.status {
        case .queued:
            return String(localized: "Queued")
        case .running:
            return String(localized: "Running")
        case .completed:
            return task.result?.partial == true
                ? String(localized: "Partial result")
                : String(localized: "Completed")
        case .failed:
            return String(localized: "Failed")
        case .cancelled:
            return String(localized: "Stopped")
        case .interrupted:
            return String(localized: "Interrupted")
        }
    }

    static func durationSeconds(for task: SubagentTask, now: Date = Date()) -> Int {
        if task.status == .running {
            let start = task.startedAt ?? task.createdAt
            return max(0, Int(now.timeIntervalSince(start)))
        }
        if task.cumulativeSpent.seconds > 0 {
            return Int(task.cumulativeSpent.seconds.rounded())
        }
        if let start = task.startedAt, let end = task.finishedAt {
            return max(0, Int(end.timeIntervalSince(start)))
        }
        return 0
    }

    static func roleLabel(for role: SubagentRole) -> String {
        switch role {
        case .research:
            return String(localized: "Research")
        case .coding:
            return String(localized: "Coding")
        }
    }

    static func usageTooltip(for task: SubagentTask, now: Date = Date()) -> String {
        let total = task.cumulativeSpent
        let totalLine = String(localized: "Total: requests \(total.modelRequests) · tools \(total.toolCalls) · \(Int(total.seconds)) s")
        guard task.status == .running else { return totalLine }
        let elapsed = durationSeconds(for: task, now: now)
        let round = String(localized: "This round: requests \(task.spent.modelRequests)/\(task.allowance.modelRequests) · tools \(task.spent.toolCalls)/\(task.allowance.toolCalls) · \(elapsed)/\(Int(task.allowance.seconds)) s")
        return "\(round)\n\(totalLine)"
    }

    static func activity(for task: SubagentTask, conversations: [ConversationRecord]) -> String {
        switch task.status {
        case .running:
            guard let runID = task.runID,
                  let child = conversations.first(where: { $0.id == task.childConversationID }),
                  let tool = child.messages.flatMap(\.toolCalls).last(where: { $0.owningRunID == runID }) else {
                return String(localized: "Thinking")
            }
            guard let state = ToolCallPresentationResolver.statusLabel(for: tool.state) else {
                return tool.name
            }
            return "\(tool.name) · \(state)"
        case .queued:
            return String(localized: "Queued")
        case .failed:
            return task.failure ?? String(localized: "Failed")
        case .interrupted:
            return task.failure ?? String(localized: "Interrupted")
        case .completed, .cancelled:
            return statusLabel(for: task)
        }
    }
}

// MARK: - Monochrome Status Glyph

/// Native SF Symbol silhouettes matching Limare's restrained monochrome ink hierarchy.
struct SubagentStatusGlyph: View {
    let task: SubagentTask

    var body: some View {
        Group {
            switch task.status {
            case .queued:
                Image(systemName: "clock")
                    .font(.system(size: 12))
                    .foregroundStyle(AppColors.textMuted)
            case .running:
                ProgressView()
                    .controlSize(.mini)
                    .scaleEffect(0.78)
                    .tint(AppColors.textPrimary)
            case .completed:
                if task.result?.partial == true {
                    Image(systemName: "circle.lefthalf.filled")
                        .font(.system(size: 12.5))
                        .foregroundStyle(AppColors.textSecondary)
                } else {
                    Image(systemName: "checkmark")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(AppColors.textSecondary)
                }
            case .failed:
                Image(systemName: "exclamationmark.circle")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(Color.primary.opacity(0.78))
            case .cancelled:
                Image(systemName: "stop.circle")
                    .font(.system(size: 12.5))
                    .foregroundStyle(Color.primary.opacity(0.45))
            case .interrupted:
                Image(systemName: "pause.circle")
                    .font(.system(size: 12.5))
                    .foregroundStyle(AppColors.textSecondary)
            }
        }
        .frame(width: 14, height: 14)
        .accessibilityLabel(SubagentTaskPresentation.statusLabel(for: task))
    }
}

// MARK: - Titlebar Pill

/// Quiet monochrome subagent entry point in the chat toolbar when Work Surface is hidden.
struct SubagentTitlebarPill: View {
    @Environment(AppState.self) private var appState
    @Environment(WindowSession.self) private var window
    let conversationID: UUID

    @State private var isHovered = false
    @State private var pulse = false

    var body: some View {
        let tasks = appState.subagents.store.tasks(for: conversationID)
        if !tasks.isEmpty {
            let activeCount = SubagentTaskPresentation.activeCount(in: tasks)
            let isRunning = activeCount > 0
            Button {
                window.openSubagents(taskID: nil)
            } label: {
                HStack(spacing: 6) {
                    if isRunning {
                        Circle()
                            .fill(Color.primary.opacity(0.78))
                            .frame(width: 6, height: 6)
                            .opacity(pulse ? 0.35 : 0.95)
                            .onAppear {
                                guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
                                withAnimation(.easeInOut(duration: 1.0).repeatForever(autoreverses: true)) {
                                    pulse = true
                                }
                            }
                            .onDisappear { pulse = false }

                        Text("Subagents · \(activeCount) running")
                            .font(AppTypography.interfaceCaption.weight(.medium))
                            .foregroundStyle(AppColors.textPrimary)
                            .monospacedDigit()
                            .lineLimit(1)
                    } else {
                        Image(systemName: "point.3.connected.trianglepath.dotted")
                            .font(.system(size: 12.5))
                        Text("\(tasks.count)")
                            .font(AppTypography.interfaceCaption.weight(.medium).monospacedDigit())
                            .lineLimit(1)
                    }
                }
                .foregroundStyle(isHovered ? AppColors.textPrimary : AppColors.ghostIdle)
                .padding(.horizontal, isRunning ? 9 : 7)
                .frame(height: AppControlHeight.composerButton)
                .background(
                    RoundedRectangle(cornerRadius: AppRadius.control, style: .continuous)
                        .fill(isRunning ? AppColors.raisedSurface : (isHovered ? AppColors.ghostHover : .clear))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: AppRadius.control, style: .continuous)
                        .strokeBorder(isRunning ? AppColors.cardStroke : .clear, lineWidth: 1)
                )
                .contentShape(RoundedRectangle(cornerRadius: AppRadius.control, style: .continuous))
            }
            .buttonStyle(.plain)
            .onHover { isHovered = $0 }
            .animation(AppMotion.resolved(AppMotion.quick), value: isHovered)
            .help("Open Subagents in Work Surface")
            .accessibilityIdentifier("chat.toolbar.subagents")
            .accessibilityLabel(
                isRunning
                    ? String(localized: "Subagents · \(activeCount) running")
                    : String(localized: "Subagents (\(tasks.count))")
            )
        }
    }
}

// MARK: - Inline Transcript Cards

/// Inline monochrome subagent cards rendered in the chat transcript, jumping directly into Work Surface detail.
struct InlineSubagentTaskCards: View {
    @Environment(AppState.self) private var appState
    @Environment(WindowSession.self) private var window

    let tasks: [SubagentTask]?
    let toolCalls: [ToolCallRecord]?

    init(tasks: [SubagentTask]) {
        self.tasks = tasks
        self.toolCalls = nil
    }

    init(toolCalls: [ToolCallRecord]) {
        self.tasks = nil
        self.toolCalls = toolCalls
    }

    private var resolvedTasks: [SubagentTask] {
        if let tasks { return tasks }
        guard let toolCalls else { return [] }
        var seen: Set<UUID> = []
        var result: [SubagentTask] = []
        for call in toolCalls {
            let convID = call.owningRunID.flatMap { appState.conversationRuns.conversationID(forRunID: $0) }
                ?? window.conversationID
            for task in SubagentTaskPresentation.resolveTasks(for: call, conversationID: convID, store: appState.subagents.store) {
                if seen.insert(task.id).inserted {
                    result.append(task)
                }
            }
        }
        return result
    }

    var body: some View {
        let items = resolvedTasks
        if !items.isEmpty {
            VStack(alignment: .leading, spacing: AppSpacing.xxSmall) {
                ForEach(items) { task in
                    InlineSubagentTaskRow(task: task)
                }
            }
        }
    }
}

private struct InlineSubagentTaskRow: View {
    @Environment(WindowSession.self) private var window
    let task: SubagentTask

    @State private var isHovered = false

    private var isSelectedInWorkSurface: Bool {
        window.workSurface.isPresented
            && window.workSurface.activeTab?.kind == .subagents
            && window.selectedSubagentTaskID == task.id
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: AppRadius.card, style: .continuous)
        Button {
            window.openSubagents(taskID: task.id)
        } label: {
            HStack(spacing: AppSpacing.small) {
                SubagentStatusGlyph(task: task)

                Text(task.title)
                    .font(AppTypography.interfaceSubheadline.weight(.medium))
                    .foregroundStyle(task.status == .cancelled ? AppColors.textSecondary : AppColors.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.tail)

                Text(verbatim: "delegate_task")
                    .font(AppTypography.interfaceCaption)
                    .foregroundStyle(AppColors.textMuted)
                    .fixedSize()

                Spacer(minLength: AppSpacing.small)

                if task.status == .running {
                    TimelineView(.periodic(from: task.startedAt ?? task.createdAt, by: 1)) { context in
                        statusText(now: context.date)
                    }
                } else {
                    statusText(now: Date())
                }

                Text("View ↗")
                    .font(AppTypography.interfaceCaption.weight(.medium))
                    .foregroundStyle(isHovered ? AppColors.textPrimary : AppColors.textSecondary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(
                        RoundedRectangle(cornerRadius: AppRadius.row, style: .continuous)
                            .fill(isHovered ? Color.primary.opacity(0.06) : .clear)
                    )
                    .fixedSize()
            }
            .padding(.horizontal, AppSpacing.small + 2)
            .padding(.vertical, 7)
            .background(shape.fill(AppColors.fileCard))
            .overlay(shape.fill(isHovered ? AppColors.pillHover : .clear))
            .overlay(
                shape.strokeBorder(
                    isSelectedInWorkSurface ? Color.primary.opacity(0.32) : AppColors.cardStroke,
                    lineWidth: 1
                )
            )
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .onHover { isHovered = $0 }
        .animation(AppMotion.resolved(AppMotion.quick), value: isHovered)
        .accessibilityIdentifier("subagent.inline.\(task.id)")
    }

    private func statusText(now: Date) -> some View {
        let label = SubagentTaskPresentation.statusLabel(for: task)
        let seconds = SubagentTaskPresentation.durationSeconds(for: task, now: now)
        return Text(verbatim: "\(label) · \(seconds)s")
            .font(AppTypography.interfaceCaption.monospacedDigit())
            .foregroundStyle(AppColors.textSecondary)
            .fixedSize()
    }
}

// MARK: - Work Surface Subagents Panel

/// Hosts the Level 1 list and Level 2 detail view for subagents inside the Right Work Surface.
struct SubagentsSurfaceView: View {
    @Environment(AppState.self) private var appState
    @Environment(WindowSession.self) private var window

    private var tasks: [SubagentTask] {
        guard let conversationID = window.conversationID else { return [] }
        return appState.subagents.store.tasks(for: conversationID)
    }

    var body: some View {
        if tasks.isEmpty {
            VStack(spacing: AppSpacing.small) {
                Image(systemName: "point.3.connected.trianglepath.dotted")
                    .font(.system(size: 24))
                    .foregroundStyle(AppColors.textMuted)
                Text("No subagent tasks in this conversation.")
                    .font(AppTypography.interfaceSubheadline)
                    .foregroundStyle(AppColors.textSecondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let selectedID = window.selectedSubagentTaskID,
                  let task = tasks.first(where: { $0.id == selectedID }) {
            SubagentTaskDetailView(task: task)
        } else {
            SubagentTaskListView(tasks: tasks)
        }
    }
}

private struct SubagentTaskListView: View {
    @Environment(AppState.self) private var appState
    @Environment(WindowSession.self) private var window
    let tasks: [SubagentTask]

    @State private var confirmingDeleteID: UUID?
    @State private var errorMessage: String?

    private var activeTasks: [SubagentTask] {
        tasks.filter { SubagentTaskPresentation.isActive($0.status) }
    }

    private var finishedTasks: [SubagentTask] {
        tasks.filter { !SubagentTaskPresentation.isActive($0.status) }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: AppSpacing.standard) {
                if let errorMessage {
                    HStack(spacing: AppSpacing.small) {
                        Image(systemName: "exclamationmark.circle")
                            .foregroundStyle(AppColors.dangerText)
                        Text(errorMessage)
                            .font(AppTypography.interfaceCaption)
                            .foregroundStyle(AppColors.dangerText)
                            .textSelection(.enabled)
                        Spacer()
                        Button {
                            self.errorMessage = nil
                        } label: {
                            Image(systemName: "xmark")
                        }
                        .buttonStyle(GhostIconButtonStyle(size: 20, iconSize: 10))
                    }
                    .padding(AppSpacing.small)
                    .background(
                        RoundedRectangle(cornerRadius: AppRadius.card, style: .continuous)
                            .fill(AppColors.noticeFill)
                    )
                }

                if !activeTasks.isEmpty {
                    section(title: String(localized: "Active · \(activeTasks.count)"), items: activeTasks)
                }
                if !finishedTasks.isEmpty {
                    section(title: String(localized: "Finished · \(finishedTasks.count)"), items: finishedTasks)
                }
            }
            .padding(AppSpacing.medium)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private func section(title: String, items: [SubagentTask]) -> some View {
        VStack(alignment: .leading, spacing: AppSpacing.xxSmall) {
            Text(title)
                .font(AppTypography.interfaceCaption.weight(.semibold))
                .foregroundStyle(AppColors.textMuted)
                .padding(.horizontal, AppSpacing.small)
                .padding(.bottom, 2)

            ForEach(items) { task in
                SubagentTaskListRow(
                    task: task,
                    isConfirmingDelete: confirmingDeleteID == task.id,
                    onSelect: {
                        confirmingDeleteID = nil
                        window.selectedSubagentTaskID = task.id
                    },
                    onCancelTask: {
                        appState.subagents.cancel(taskID: task.id)
                    },
                    onContinueTask: {
                        confirmingDeleteID = nil
                        window.openSubagents(taskID: task.id, focusContinueInput: true)
                    },
                    onRequestDelete: {
                        confirmingDeleteID = task.id
                    },
                    onConfirmDelete: {
                        do {
                            try appState.subagents.deleteFinishedTask(task.id)
                            errorMessage = nil
                            confirmingDeleteID = nil
                        } catch {
                            errorMessage = error.localizedDescription
                        }
                    },
                    onAbortDelete: {
                        confirmingDeleteID = nil
                    }
                )
            }
        }
    }
}

private struct SubagentTaskListRow: View {
    @Environment(AppState.self) private var appState
    let task: SubagentTask
    let isConfirmingDelete: Bool
    let onSelect: () -> Void
    let onCancelTask: () -> Void
    let onContinueTask: () -> Void
    let onRequestDelete: () -> Void
    let onConfirmDelete: () -> Void
    let onAbortDelete: () -> Void

    @State private var isHovered = false

    var body: some View {
        HStack(alignment: .center, spacing: AppSpacing.small + 2) {
            SubagentStatusGlyph(task: task)
                .alignmentGuide(.firstTextBaseline) { d in d[VerticalAlignment.center] }

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: AppSpacing.xSmall) {
                    Text(task.title)
                        .font(AppTypography.interfaceSubheadline.weight(.medium))
                        .foregroundStyle(task.status == .cancelled ? AppColors.textSecondary : AppColors.textPrimary)
                        .lineLimit(1)
                        .truncationMode(.tail)

                    Text(SubagentTaskPresentation.roleLabel(for: task.role))
                        .font(AppTypography.interfaceCaption2.weight(.medium))
                        .foregroundStyle(AppColors.textSecondary)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(
                            RoundedRectangle(cornerRadius: AppRadius.small, style: .continuous)
                                .fill(Color.primary.opacity(0.05))
                        )
                        .fixedSize()
                }

                TimelineView(.periodic(from: task.startedAt ?? task.createdAt, by: task.status == .running ? 1 : 60)) { context in
                    let activity = SubagentTaskPresentation.activity(for: task, conversations: appState.conversations.conversations)
                    let seconds = SubagentTaskPresentation.durationSeconds(for: task, now: context.date)
                    Text(verbatim: "\(activity) · \(seconds)s")
                        .font(AppTypography.interfaceCaption.monospacedDigit())
                        .foregroundStyle(AppColors.textSecondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .help(SubagentTaskPresentation.usageTooltip(for: task, now: context.date))
                }
            }

            Spacer(minLength: AppSpacing.xSmall)

            if isConfirmingDelete {
                HStack(spacing: AppSpacing.xxSmall) {
                    Button("Confirm Delete", action: onConfirmDelete)
                        .buttonStyle(GhostTextButtonStyle(isDestructive: true))
                        .foregroundStyle(AppColors.dangerText)
                    Button("Cancel", action: onAbortDelete)
                        .buttonStyle(GhostTextButtonStyle())
                }
            } else {
                HStack(spacing: 2) {
                    if isHovered {
                        if SubagentTaskPresentation.isActive(task.status) {
                            Button(action: onCancelTask) {
                                Image(systemName: "stop.fill")
                            }
                            .buttonStyle(GhostIconButtonStyle(size: 24, iconSize: 10))
                            .help("Stop subtask")
                        } else {
                            Button(action: onContinueTask) {
                                Image(systemName: "arrow.right")
                            }
                            .buttonStyle(GhostIconButtonStyle(size: 24, iconSize: 11))
                            .help("Continue this subtask")

                            Button(action: onRequestDelete) {
                                Image(systemName: "trash")
                            }
                            .buttonStyle(GhostIconButtonStyle(size: 24, iconSize: 11))
                            .help("Delete subtask")
                        }
                    }

                    Image(systemName: "chevron.right")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(AppColors.textMuted)
                        .frame(width: 14)
                }
            }
        }
        .padding(.horizontal, AppSpacing.small + 2)
        .padding(.vertical, AppSpacing.small)
        .background(
            RoundedRectangle(cornerRadius: AppRadius.card, style: .continuous)
                .fill(isHovered ? AppColors.choiceHover : .clear)
        )
        .contentShape(RoundedRectangle(cornerRadius: AppRadius.card, style: .continuous))
        .onTapGesture(perform: onSelect)
        .onHover { isHovered = $0 }
        .animation(AppMotion.resolved(AppMotion.quick), value: isHovered)
        .accessibilityIdentifier("subagent.list.\(task.id)")
    }
}

private struct SubagentTaskDetailView: View {
    @Environment(AppState.self) private var appState
    @Environment(WindowSession.self) private var window
    let task: SubagentTask

    @State private var continueInput = ""
    @State private var errorMessage: String?
    @State private var showDeleteDialog = false
    @FocusState private var isContinueFocused: Bool

    private var childConversation: ConversationRecord? {
        appState.conversations.conversations.first { $0.id == task.childConversationID }
    }

    private var childMessages: [ChatMessage] {
        guard let messages = childConversation?.messages else { return [] }
        if let first = messages.first, first.role == .user, first.content == task.goal {
            return Array(messages.dropFirst())
        }
        return messages
    }

    private var showsFallbackSummary: Bool {
        guard task.status.isFinished,
              let summary = task.result?.summary.trimmingCharacters(in: .whitespacesAndNewlines),
              !summary.isEmpty else { return false }
        return !childMessages.contains {
            $0.role == .assistant && $0.content.trimmingCharacters(in: .whitespacesAndNewlines).contains(summary)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            detailHeader

            Rectangle()
                .fill(AppColors.hairline)
                .frame(height: 1)

            ScrollView {
                VStack(alignment: .leading, spacing: AppSpacing.medium) {
                    // Delegated goal card
                    VStack(alignment: .leading, spacing: AppSpacing.xxSmall) {
                        Text("Delegated goal")
                            .font(AppTypography.interfaceCaption.weight(.semibold))
                            .foregroundStyle(AppColors.textMuted)
                        Text(task.goal)
                            .font(AppTypography.interfaceSubheadline)
                            .foregroundStyle(AppColors.textPrimary)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(AppSpacing.small + 2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        RoundedRectangle(cornerRadius: AppRadius.card, style: .continuous)
                            .fill(AppColors.surfaceElevated)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: AppRadius.card, style: .continuous)
                            .strokeBorder(AppColors.hairline, lineWidth: 1)
                    )

                    // Child transcript (tool calls, follow-ups, assistant responses)
                    ForEach(childMessages) { msg in
                        childMessageRow(msg)
                    }

                    // Structured result summary fallback if not already visible in child assistant prose
                    if showsFallbackSummary, let result = task.result {
                        LimareMarkdownView(source: result.summary, profile: .document)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }

                    if let result = task.result, (!result.changedFiles.isEmpty || !result.openItems.isEmpty) {
                        VStack(alignment: .leading, spacing: AppSpacing.xxSmall) {
                            if !result.changedFiles.isEmpty {
                                Text("Changed files: \(result.changedFiles.joined(separator: ", "))")
                                    .font(AppTypography.interfaceCaption)
                                    .foregroundStyle(AppColors.textSecondary)
                                    .textSelection(.enabled)
                            }
                            if !result.openItems.isEmpty {
                                Text("Open items: \(result.openItems.joined(separator: "; "))")
                                    .font(AppTypography.interfaceCaption)
                                    .foregroundStyle(AppColors.textSecondary)
                                    .textSelection(.enabled)
                            }
                        }
                    }

                    if let failure = task.failure, !failure.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        HStack(alignment: .top, spacing: AppSpacing.small) {
                            Image(systemName: "exclamationmark.circle")
                                .font(.system(size: 12.5))
                                .foregroundStyle(AppColors.textSecondary)
                                .padding(.top, 1)
                            Text(failure)
                                .font(AppTypography.interfaceCaption)
                                .foregroundStyle(AppColors.textSecondary)
                                .textSelection(.enabled)
                        }
                        .padding(AppSpacing.small + 2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(
                            RoundedRectangle(cornerRadius: AppRadius.card, style: .continuous)
                                .fill(AppColors.noticeFill)
                        )
                    }

                    if task.status == .running {
                        TimelineView(.periodic(from: task.startedAt ?? task.createdAt, by: 1)) { context in
                            let activity = SubagentTaskPresentation.activity(for: task, conversations: appState.conversations.conversations)
                            let seconds = SubagentTaskPresentation.durationSeconds(for: task, now: context.date)
                            HStack(spacing: AppSpacing.small) {
                                ProgressView()
                                    .controlSize(.mini)
                                    .tint(AppColors.textPrimary)
                                Text(verbatim: "\(activity) · \(seconds)s")
                                    .font(AppTypography.interfaceCaption.monospacedDigit())
                                    .foregroundStyle(AppColors.textSecondary)
                                    .lineLimit(1)
                            }
                            .padding(.top, AppSpacing.xxSmall)
                        }
                    }
                }
                .padding(AppSpacing.medium)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            Rectangle()
                .fill(AppColors.hairline)
                .frame(height: 1)

            continueBar
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .confirmationDialog("Delete finished subtask?", isPresented: $showDeleteDialog, titleVisibility: .visible) {
            Button("Delete Subtask", role: .destructive) {
                do {
                    try appState.subagents.deleteFinishedTask(task.id)
                    errorMessage = nil
                    window.selectedSubagentTaskID = nil
                } catch {
                    errorMessage = error.localizedDescription
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Its conversation and task history will be deleted.")
        }
        .onAppear {
            if window.subagentContinueFocusRequest > 0 {
                isContinueFocused = true
            }
        }
        .onChange(of: window.subagentContinueFocusRequest) { _, _ in
            isContinueFocused = true
        }
    }

    private var detailHeader: some View {
        VStack(alignment: .leading, spacing: AppSpacing.xSmall) {
            HStack(spacing: AppSpacing.small) {
                Button {
                    window.selectedSubagentTaskID = nil
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 11, weight: .semibold))
                        Text("Subagents")
                            .font(AppTypography.interfaceSubheadline.weight(.medium))
                    }
                    .foregroundStyle(AppColors.textSecondary)
                }
                .buttonStyle(.plain)

                Spacer()

                if SubagentTaskPresentation.isActive(task.status) {
                    Button("Stop") {
                        appState.subagents.cancel(taskID: task.id)
                    }
                    .buttonStyle(GhostTextButtonStyle(isDestructive: true))
                } else {
                    Menu {
                        Button("Delete Task", role: .destructive) {
                            showDeleteDialog = true
                        }
                    } label: {
                        Image(systemName: "ellipsis")
                    }
                    .menuStyle(.button)
                    .menuIndicator(.hidden)
                    .buttonStyle(GhostIconButtonStyle(size: 24, iconSize: 12))
                    .help("More actions")
                }
            }

            Text(task.title)
                .font(AppTypography.interfaceMedium.weight(.semibold))
                .foregroundStyle(AppColors.textPrimary)
                .lineLimit(2)

            TimelineView(.periodic(from: task.startedAt ?? task.createdAt, by: task.status == .running ? 1 : 60)) { context in
                let seconds = SubagentTaskPresentation.durationSeconds(for: task, now: context.date)
                let tools = task.cumulativeSpent.toolCalls
                let turns = task.cumulativeSpent.modelRequests
                HStack(spacing: 6) {
                    Text(SubagentTaskPresentation.statusLabel(for: task))
                        .font(AppTypography.interfaceCaption2.weight(.medium))
                        .foregroundStyle(AppColors.textSecondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(
                            RoundedRectangle(cornerRadius: AppRadius.small, style: .continuous)
                                .fill(Color.primary.opacity(0.06))
                        )

                    Text("·")
                        .foregroundStyle(AppColors.textMuted)

                    Text(SubagentTaskPresentation.roleLabel(for: task.role))
                        .font(AppTypography.interfaceCaption)
                        .foregroundStyle(AppColors.textSecondary)

                    Text("·")
                        .foregroundStyle(AppColors.textMuted)

                    Text("\(seconds)s · \(tools) tools · \(turns) turns")
                        .font(AppTypography.interfaceCaption.monospacedDigit())
                        .foregroundStyle(AppColors.textSecondary)
                }
                .help(SubagentTaskPresentation.usageTooltip(for: task, now: context.date))
            }
        }
        .padding(.horizontal, AppSpacing.medium)
        .padding(.vertical, AppSpacing.small + 2)
    }

    @ViewBuilder
    private func childMessageRow(_ msg: ChatMessage) -> some View {
        if msg.role == .user && !msg.isSystemNotice {
            let trimmed = msg.content.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                HStack {
                    Spacer(minLength: AppSpacing.large)
                    Text(trimmed)
                        .font(AppTypography.interfaceSubheadline)
                        .foregroundStyle(AppColors.textPrimary)
                        .textSelection(.enabled)
                        .padding(.horizontal, AppSpacing.medium)
                        .padding(.vertical, AppSpacing.small)
                        .background(
                            RoundedRectangle(cornerRadius: AppRadius.bubble, style: .continuous)
                                .fill(AppColors.surfaceInteractive)
                        )
                }
            }
        } else if msg.role == .assistant {
            VStack(alignment: .leading, spacing: AppSpacing.xSmall) {
                if !msg.toolCalls.isEmpty {
                    VStack(alignment: .leading, spacing: AppSpacing.xxSmall) {
                        ForEach(msg.toolCalls) { call in
                            ToolCallCard(toolCall: call)
                        }
                    }
                }
                let trimmed = msg.content.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    LimareMarkdownView(
                        source: trimmed,
                        profile: .chat(isStreaming: msg.state == .streaming, messageId: msg.id.uuidString)
                    )
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }

    private var continueBar: some View {
        let trimmed = continueInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let isActive = SubagentTaskPresentation.isActive(task.status)
        let placeholder = isActive
            ? String(localized: "Send an instruction to steer this subtask…")
            : String(localized: "Enter an instruction to continue this subtask…")

        return VStack(alignment: .leading, spacing: AppSpacing.xxSmall) {
            if let errorMessage {
                Text(errorMessage)
                    .font(AppTypography.interfaceCaption)
                    .foregroundStyle(AppColors.dangerText)
            }

            HStack(spacing: AppSpacing.small) {
                TextField(placeholder, text: $continueInput)
                    .textFieldStyle(.plain)
                    .font(AppTypography.interfaceSubheadline)
                    .focused($isContinueFocused)
                    .onSubmit(submitContinue)

                Button(action: submitContinue) {
                    Image(systemName: "arrow.up")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(trimmed.isEmpty ? AppColors.textMuted : AppColors.sendGlyph)
                        .frame(width: 24, height: 24)
                        .background(
                            Circle()
                                .fill(trimmed.isEmpty ? AppColors.surfaceInteractive : AppColors.sendFill)
                        )
                }
                .buttonStyle(.plain)
                .disabled(trimmed.isEmpty)
                .help("Send")
            }
            .padding(.horizontal, AppSpacing.small + 2)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: AppRadius.card, style: .continuous)
                    .fill(AppColors.raisedSurface)
            )
            .overlay(
                RoundedRectangle(cornerRadius: AppRadius.card, style: .continuous)
                    .strokeBorder(AppColors.composerStroke, lineWidth: 1)
            )
        }
        .padding(.horizontal, AppSpacing.medium)
        .padding(.vertical, AppSpacing.small)
    }

    private func submitContinue() {
        let trimmed = continueInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        do {
            _ = try appState.subagents.continueTask(taskID: task.id, instruction: trimmed)
            continueInput = ""
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
