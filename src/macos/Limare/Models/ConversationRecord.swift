import Foundation

enum ConversationModelSource: Codable, Equatable, Hashable, Sendable {
    case direct(providerID: UUID, modelID: String)
    case group(groupID: String)

    private enum CodingKeys: String, CodingKey {
        case type, providerID, modelID, groupID
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let type = try container.decode(String.self, forKey: .type)
        switch type {
        case "direct":
            let providerID = try container.decode(UUID.self, forKey: .providerID)
            let modelID = try container.decode(String.self, forKey: .modelID)
            self = .direct(providerID: providerID, modelID: modelID)
        case "group":
            let groupID = try container.decode(String.self, forKey: .groupID)
            self = .group(groupID: groupID)
        default:
            throw DecodingError.dataCorrupted(
                DecodingError.Context(codingPath: decoder.codingPath, debugDescription: "Unknown model source type: \(type)")
            )
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .direct(let providerID, let modelID):
            try container.encode("direct", forKey: .type)
            try container.encode(providerID, forKey: .providerID)
            try container.encode(modelID, forKey: .modelID)
        case .group(let groupID):
            try container.encode("group", forKey: .type)
            try container.encode(groupID, forKey: .groupID)
        }
    }
}

/// A Compact command that finished: the transcript shows it as a line after the message that
/// was last when it ran, as Claude Code and Codex show theirs. Display only; what the model
/// reads is the context lifecycle's state.
struct CompactionMarker: Codable, Equatable, Sendable {
    let afterMessageID: UUID
    let tokensBefore: Int
    let tokensAfter: Int
    let date: Date
}

struct VoiceCallTurn: Codable, Identifiable, Equatable, Sendable {
    enum Speaker: String, Codable, Sendable {
        case user
        case assistant
    }

    let id: UUID
    let speaker: Speaker
    let text: String
    let timestamp: Date

    init(id: UUID = UUID(), speaker: Speaker, text: String, timestamp: Date = Date()) {
        self.id = id
        self.speaker = speaker
        self.text = text
        self.timestamp = timestamp
    }
}

struct VoiceCallRecord: Codable, Identifiable, Equatable, Sendable {
    let id: UUID
    let afterMessageID: UUID?
    let artifactID: UUID?
    let startedAt: Date
    let endedAt: Date
    let modelName: String
    let turns: [VoiceCallTurn]

    init(
        id: UUID = UUID(),
        afterMessageID: UUID? = nil,
        artifactID: UUID? = nil,
        startedAt: Date,
        endedAt: Date,
        modelName: String,
        turns: [VoiceCallTurn]
    ) {
        self.id = id
        self.afterMessageID = afterMessageID
        self.artifactID = artifactID
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.modelName = modelName
        self.turns = turns
    }

    var durationSeconds: Int {
        max(0, Int(endedAt.timeIntervalSince(startedAt).rounded()))
    }

    var formattedDuration: String {
        let total = durationSeconds
        if total < 60 {
            return String(localized: "\(total)s")
        }
        let minutes = total / 60
        let seconds = total % 60
        if seconds == 0 {
            return String(localized: "\(minutes)m")
        }
        return String(localized: "\(minutes)m \(seconds)s")
    }

    var previewText: String? {
        if let userTurn = turns.first(where: { $0.speaker == .user && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) {
            return userTurn.text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let firstTurn = turns.first(where: { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) {
            return firstTurn.text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return nil
    }

    func markdownDocument() -> String {
        let dateFormatter = DateFormatter()
        dateFormatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        let timeFormatter = DateFormatter()
        timeFormatter.dateFormat = "HH:mm:ss"

        var lines: [String] = [
            "# Voice Transcript",
            "- Model: \(modelName)",
            "- Started: \(dateFormatter.string(from: startedAt))",
            "- Duration: \(durationSeconds)s",
            "- Turns: \(turns.count)",
            "",
        ]
        for turn in turns {
            let trimmed = turn.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let speakerLabel = turn.speaker == .user ? "User" : "Assistant"
            lines.append("**\(speakerLabel)** (\(timeFormatter.string(from: turn.timestamp))):")
            lines.append(trimmed)
            lines.append("")
        }
        return lines.joined(separator: "\n")
    }
}

struct ConversationRecord: Identifiable, Codable, Equatable, Sendable {
    static let currentSchemaVersion = 6
    /// Stored as the title of a conversation that has none yet; shown as `displayTitle`.
    static let defaultTitle = "New Conversation"

    let id: UUID
    var title: String
    var createdAt: Date
    var updatedAt: Date
    var projectID: UUID?
    var workspace: WorkspaceConfiguration?
    var worktree: ConversationWorktree?
    var providerID: UUID?
    var modelID: String?
    var modelSource: ConversationModelSource?
    var subModelSource: ConversationModelSource?
    /// Conversation policy: may this Primary conversation admit new delegated Children?
    /// Orthogonal to `subModelSource` (which helper model a Child would use). Turning it off
    /// never clears `subModelSource` and never cancels existing Children. A new conversation
    /// starts with it off (`defaultSubagentEnabled`); records from before schema 5 decode as
    /// `true`, the policy they ran under. Ignored for Native Children, which never delegate.
    var subagentEnabled: Bool
    /// Delegation spends extra tokens on a helper model, so a new conversation asks for it.
    static let defaultSubagentEnabled = false
    var thinkingLevelOverride: ThinkingLevel?
    var messages: [ChatMessage]
    var memoryEnabled: Bool
    var pinnedAt: Date?
    var archivedAt: Date?
    /// A manual marker or a reply that completed while the conversation was not being read.
    var isUnread: Bool = false
    var nativeDelegationTaskID: UUID?
    var nativeDelegationParentID: UUID?
    /// The user message an automatically generated title was derived from; nil for titles the
    /// user set and for records written before titles carried provenance. Retracting that
    /// message resets the title, and a late generation result for a retracted message is dropped.
    var generatedTitleSourceMessageID: UUID?
    /// Fence written in the same save that retracts a turn whose interrupted run still had a
    /// recovery record. Startup reconciliation never offers recovery for this run, even when
    /// the separate discard of its recovery record failed or never happened.
    var retractedRecoveryRunID: UUID?
    /// Finished Compact commands, oldest first.
    var compactionMarkers: [CompactionMarker] = []
    /// Completed or interrupted live voice call transcripts, oldest first.
    var voiceCallRecords: [VoiceCallRecord] = []
    /// The fork's provenance and frozen working directory, independent of runtime recovery.
    var forkParentConversationID: UUID? = nil
    var forkPointMessageID: UUID? = nil
    var forkWorkingDirectory: WorkspaceConfiguration? = nil
    var isNativeDelegationChild: Bool { nativeDelegationTaskID != nil }
    var schemaVersion: Int

    /// The title as people see it: an untitled conversation shows a bounded preview of its first
    /// user message (or "New Conversation" before any message is sent), while `title` keeps the
    /// stored, language-independent value until a formal title is set.
    var displayTitle: String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.isEmpty || trimmed == Self.defaultTitle else { return title }
        return ConversationTitleGenerator.previewTitle(for: self)
            ?? String(localized: "conversation.untitled", defaultValue: "New Conversation", comment: "The title of a conversation that has none yet; File > New Conversation is the command")
    }

    var isPinned: Bool {
        pinnedAt != nil
    }

    var isArchived: Bool {
        archivedAt != nil
    }

    /// Semantic accessor for conversation-scoped Memory projection policy (MEM-G04).
    /// Preserves underlying Codable `memoryEnabled` schema field for backwards compatibility.
    var shouldProjectMemory: Bool {
        !isNativeDelegationChild
    }

    var effectiveModelSource: ConversationModelSource? {
        if let modelSource {
            return modelSource
        }
        if let providerID, let modelID, !modelID.isEmpty {
            return .direct(providerID: providerID, modelID: modelID)
        }
        return nil
    }

    init(
        id: UUID = UUID(),
        title: String = ConversationRecord.defaultTitle,
        createdAt: Date = Date(),
        updatedAt: Date = Date(),
        projectID: UUID? = nil,
        workspace: WorkspaceConfiguration? = nil,
        worktree: ConversationWorktree? = nil,
        providerID: UUID? = nil,
        modelID: String? = nil,
        modelSource: ConversationModelSource? = nil,
        subModelSource: ConversationModelSource? = nil,
        subagentEnabled: Bool = ConversationRecord.defaultSubagentEnabled,
        thinkingLevelOverride: ThinkingLevel? = nil,
        messages: [ChatMessage] = [],
        memoryEnabled: Bool = true,
        pinnedAt: Date? = nil,
        archivedAt: Date? = nil,
        nativeDelegationTaskID: UUID? = nil,
        nativeDelegationParentID: UUID? = nil,
        generatedTitleSourceMessageID: UUID? = nil,
        retractedRecoveryRunID: UUID? = nil,
        schemaVersion: Int = ConversationRecord.currentSchemaVersion
    ) {
        self.id = id
        self.title = title
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.projectID = projectID
        self.workspace = workspace
        self.worktree = worktree
        if case .direct(let pID, let mID) = modelSource {
            self.providerID = providerID ?? pID
            self.modelID = modelID ?? mID
        } else {
            self.providerID = providerID
            self.modelID = modelID
        }
        self.modelSource = modelSource ?? (providerID != nil && modelID != nil ? .direct(providerID: providerID!, modelID: modelID!) : nil)
        self.subModelSource = subModelSource
        self.subagentEnabled = subagentEnabled
        self.thinkingLevelOverride = thinkingLevelOverride
        self.messages = messages
        self.memoryEnabled = memoryEnabled
        self.pinnedAt = pinnedAt
        self.archivedAt = archivedAt
        self.nativeDelegationTaskID = nativeDelegationTaskID
        self.nativeDelegationParentID = nativeDelegationParentID
        self.generatedTitleSourceMessageID = generatedTitleSourceMessageID
        self.retractedRecoveryRunID = retractedRecoveryRunID
        self.schemaVersion = schemaVersion
    }

    var isDisposablePlaceholder: Bool {
        !isNativeDelegationChild && messages.isEmpty && voiceCallRecords.isEmpty
            && worktree == nil
            && (title.isEmpty || title == Self.defaultTitle)
            && pinnedAt == nil
            && archivedAt == nil
            && !isUnread
    }

    private enum CodingKeys: String, CodingKey {
        case id, title, createdAt, updatedAt, projectID, workspace, worktree, providerID, modelID, modelSource, subModelSource, subagentEnabled
        case thinkingLevelOverride, messages, memoryEnabled, pinnedAt, archivedAt, isUnread, schemaVersion
        case nativeDelegationTaskID, nativeDelegationParentID, generatedTitleSourceMessageID
        case retractedRecoveryRunID, compactionMarkers, voiceCallRecords, forkParentConversationID, forkPointMessageID, forkWorkingDirectory
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        title = try container.decode(String.self, forKey: .title)
        createdAt = try container.decode(Date.self, forKey: .createdAt)
        updatedAt = try container.decode(Date.self, forKey: .updatedAt)
        projectID = try container.decodeIfPresent(UUID.self, forKey: .projectID)
        workspace = try container.decodeIfPresent(WorkspaceConfiguration.self, forKey: .workspace)
        worktree = try container.decodeIfPresent(ConversationWorktree.self, forKey: .worktree)
        providerID = try container.decodeIfPresent(UUID.self, forKey: .providerID)
        modelID = try container.decodeIfPresent(String.self, forKey: .modelID)
        modelSource = try container.decodeIfPresent(ConversationModelSource.self, forKey: .modelSource)
        subModelSource = try container.decodeIfPresent(ConversationModelSource.self, forKey: .subModelSource)
        subagentEnabled = try container.decodeIfPresent(Bool.self, forKey: .subagentEnabled) ?? true
        thinkingLevelOverride = try container.decodeIfPresent(ThinkingLevel.self, forKey: .thinkingLevelOverride)
        if modelSource == nil, let providerID, let modelID, !modelID.isEmpty {
            modelSource = .direct(providerID: providerID, modelID: modelID)
        }
        messages = try container.decode([ChatMessage].self, forKey: .messages)
        memoryEnabled = try container.decodeIfPresent(Bool.self, forKey: .memoryEnabled) ?? true
        pinnedAt = try container.decodeIfPresent(Date.self, forKey: .pinnedAt)
        archivedAt = try container.decodeIfPresent(Date.self, forKey: .archivedAt)
        isUnread = try container.decodeIfPresent(Bool.self, forKey: .isUnread) ?? false
        nativeDelegationTaskID = try container.decodeIfPresent(UUID.self, forKey: .nativeDelegationTaskID)
        nativeDelegationParentID = try container.decodeIfPresent(UUID.self, forKey: .nativeDelegationParentID)
        generatedTitleSourceMessageID = try container.decodeIfPresent(UUID.self, forKey: .generatedTitleSourceMessageID)
        retractedRecoveryRunID = try container.decodeIfPresent(UUID.self, forKey: .retractedRecoveryRunID)
        compactionMarkers = try container.decodeIfPresent([CompactionMarker].self, forKey: .compactionMarkers) ?? []
        voiceCallRecords = try container.decodeIfPresent([VoiceCallRecord].self, forKey: .voiceCallRecords) ?? []
        forkParentConversationID = try container.decodeIfPresent(UUID.self, forKey: .forkParentConversationID)
        forkPointMessageID = try container.decodeIfPresent(UUID.self, forKey: .forkPointMessageID)
        forkWorkingDirectory = try container.decodeIfPresent(WorkspaceConfiguration.self, forKey: .forkWorkingDirectory)
        schemaVersion = try container.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
    }
}
