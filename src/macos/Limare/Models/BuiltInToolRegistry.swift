import Foundation

/// Undo classification for built-in tools.
enum BuiltInToolUndoCategory: Sendable {
    case nonProject
    case recordedFile
    case externalEffect
}

/// Subagent role exposure policy for built-in tools.
enum BuiltInToolSubagentPolicy: Sendable {
    case researchAndCoding
    case codingOnly
    case excludedFromChildren
    case childOnly
}

/// Kernel capability metadata for a single built-in tool.
struct BuiltInToolDescriptor: Sendable {
    let name: String
    /// True when `ToolExecutor.executeInternal` dispatches this tool directly (`tool_search` is coordinator-only).
    let isExecutorBuiltIn: Bool
    /// True only for high-value pure local read tools safe to execute concurrently within a micro-batch.
    let isConcurrencySafe: Bool
    /// True when successful outcomes record/mutate external state and must be preserved from context offloading.
    let isMutationSensitive: Bool
    /// True when the tool is hidden behind `tool_search` by default on initial turns.
    let defaultDeferred: Bool
    let subagentPolicy: BuiltInToolSubagentPolicy
    let undoCategory: BuiltInToolUndoCategory

    init(
        name: String,
        isExecutorBuiltIn: Bool = true,
        isConcurrencySafe: Bool = false,
        isMutationSensitive: Bool = false,
        defaultDeferred: Bool = false,
        subagentPolicy: BuiltInToolSubagentPolicy,
        undoCategory: BuiltInToolUndoCategory
    ) {
        self.name = name
        self.isExecutorBuiltIn = isExecutorBuiltIn
        self.isConcurrencySafe = isConcurrencySafe
        self.isMutationSensitive = isMutationSensitive
        self.defaultDeferred = defaultDeferred
        self.subagentPolicy = subagentPolicy
        self.undoCategory = undoCategory
    }
}

/// Single Source of Truth for built-in tool kernel metadata across execution, concurrency,
/// context management, subagent filtering, deferral, and undo planning.
enum BuiltInToolCatalog {
    static let all: [BuiltInToolDescriptor] = [
        // Pure local read-only tools (safe for concurrent micro-batching)
        BuiltInToolDescriptor(
            name: "file_read",
            isConcurrencySafe: true,
            subagentPolicy: .researchAndCoding,
            undoCategory: .nonProject
        ),
        BuiltInToolDescriptor(
            name: "file_list",
            isConcurrencySafe: true,
            subagentPolicy: .researchAndCoding,
            undoCategory: .nonProject
        ),
        BuiltInToolDescriptor(
            name: "file_search",
            isConcurrencySafe: true,
            subagentPolicy: .researchAndCoding,
            undoCategory: .nonProject
        ),
        BuiltInToolDescriptor(
            name: "tool_result_read",
            isConcurrencySafe: true,
            subagentPolicy: .researchAndCoding,
            undoCategory: .nonProject
        ),
        BuiltInToolDescriptor(
            name: "conversation_read",
            isConcurrencySafe: true,
            subagentPolicy: .researchAndCoding,
            undoCategory: .nonProject
        ),

        // Recorded project file mutations
        BuiltInToolDescriptor(
            name: "file_write",
            isMutationSensitive: true,
            subagentPolicy: .codingOnly,
            undoCategory: .recordedFile
        ),
        BuiltInToolDescriptor(
            name: "file_edit",
            isMutationSensitive: true,
            subagentPolicy: .codingOnly,
            undoCategory: .recordedFile
        ),
        BuiltInToolDescriptor(
            name: "attachment_copy",
            defaultDeferred: true,
            subagentPolicy: .codingOnly,
            undoCategory: .recordedFile
        ),

        // Shell execution & managed background task control
        BuiltInToolDescriptor(
            name: "shell_execute",
            isMutationSensitive: true,
            subagentPolicy: .researchAndCoding,
            undoCategory: .externalEffect
        ),
        BuiltInToolDescriptor(
            name: "shell_task",
            subagentPolicy: .excludedFromChildren,
            undoCategory: .nonProject
        ),

        // Vision / Media / Modeling / Resources
        BuiltInToolDescriptor(
            name: "read_image",
            subagentPolicy: .researchAndCoding,
            undoCategory: .nonProject
        ),
        BuiltInToolDescriptor(
            name: "model_use",
            defaultDeferred: true,
            subagentPolicy: .codingOnly,
            undoCategory: .nonProject
        ),
        BuiltInToolDescriptor(
            name: "resource_convert",
            defaultDeferred: true,
            subagentPolicy: .codingOnly,
            undoCategory: .nonProject
        ),
        BuiltInToolDescriptor(
            name: "artifact_acquire",
            subagentPolicy: .codingOnly,
            undoCategory: .nonProject
        ),
        BuiltInToolDescriptor(
            name: "artifact_register",
            subagentPolicy: .codingOnly,
            undoCategory: .nonProject
        ),

        // Planning, UI interaction, Automation, External Services
        BuiltInToolDescriptor(
            name: "update_plan",
            subagentPolicy: .codingOnly,
            undoCategory: .nonProject
        ),
        BuiltInToolDescriptor(
            name: "ask_user_question",
            subagentPolicy: .excludedFromChildren,
            undoCategory: .nonProject
        ),
        BuiltInToolDescriptor(
            name: "browser_use",
            subagentPolicy: .codingOnly,
            undoCategory: .externalEffect
        ),
        BuiltInToolDescriptor(
            name: "computer_use",
            subagentPolicy: .excludedFromChildren,
            undoCategory: .externalEffect
        ),
        BuiltInToolDescriptor(
            name: "mcp_manage",
            defaultDeferred: true,
            subagentPolicy: .codingOnly,
            undoCategory: .externalEffect
        ),
        BuiltInToolDescriptor(
            name: "schedule_manage",
            defaultDeferred: true,
            subagentPolicy: .excludedFromChildren,
            undoCategory: .externalEffect
        ),

        // Subagent delegation & Coordinator-level tool search
        BuiltInToolDescriptor(
            name: "delegate_task",
            subagentPolicy: .excludedFromChildren,
            undoCategory: .externalEffect
        ),
        BuiltInToolDescriptor(
            name: "delegation_control",
            subagentPolicy: .excludedFromChildren,
            undoCategory: .nonProject
        ),
        BuiltInToolDescriptor(
            name: "delegation_result",
            subagentPolicy: .childOnly,
            undoCategory: .nonProject
        ),
        BuiltInToolDescriptor(
            name: "tool_search",
            isExecutorBuiltIn: false,
            subagentPolicy: .codingOnly,
            undoCategory: .nonProject
        ),
    ]

    private static let byName: [String: BuiltInToolDescriptor] = Dictionary(
        uniqueKeysWithValues: all.map { ($0.name, $0) }
    )

    static func descriptor(for name: String) -> BuiltInToolDescriptor? {
        byName[name.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)]
    }

    static let executorBuiltInNames: Set<String> = Set(
        all.filter(\.isExecutorBuiltIn).map(\.name)
    )

    static let defaultDeferredNames: Set<String> = Set(
        all.filter(\.defaultDeferred).map(\.name)
    )

    static let researchToolNames: Set<String> = Set(
        all.filter { $0.subagentPolicy == .researchAndCoding }.map(\.name)
    )

    static let excludedFromChildrenNames: Set<String> = Set(
        all.filter { $0.subagentPolicy == .excludedFromChildren }.map(\.name)
    )

    static let nonProjectToolNames: Set<String> = Set(
        all.filter { $0.undoCategory == .nonProject }.map(\.name)
    )

    static let recordedFileToolNames: Set<String> = Set(
        all.filter { $0.undoCategory == .recordedFile }.map(\.name)
    )

    static let concurrencySafeToolNames: Set<String> = Set(
        all.filter(\.isConcurrencySafe).map(\.name)
    )

    static func isConcurrencySafe(_ name: String) -> Bool {
        descriptor(for: name)?.isConcurrencySafe ?? false
    }
}
