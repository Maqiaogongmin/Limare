import Foundation

enum ToolCallTone: String, Sendable, Equatable {
    case neutral
    case active
    case success
    case warning
    case danger
}

struct ToolCallPresentationModel: Sendable, Equatable {
    let displayToolName: String
    let namespaceLabel: String?
    let summary: String?
    /// A finished call's result in a few words ("12 items", "exit 2"), before its duration.
    let resultDigest: String?
    let tone: ToolCallTone
    let symbolName: String

    init(
        displayToolName: String,
        namespaceLabel: String? = nil,
        summary: String? = nil,
        resultDigest: String? = nil,
        tone: ToolCallTone,
        symbolName: String
    ) {
        self.displayToolName = displayToolName
        self.namespaceLabel = namespaceLabel
        self.summary = summary
        self.resultDigest = resultDigest
        self.tone = tone
        self.symbolName = symbolName
    }
}

enum ToolCallPresentationResolver {

    /// `awaitingAnswer`: the call is the question card its conversation now waits on, so while
    /// it runs it waits for the user rather than working. `workspace`: the conversation's working
    /// directory, which file paths are shown relative to.
    static func resolve(
        toolCall: ToolCallRecord,
        awaitingAnswer: Bool = false,
        workspace: URL? = nil
    ) -> ToolCallPresentationModel {
        let (displayToolName, namespaceLabel) = resolveToolNames(name: toolCall.name)
        let summary = resolveSummary(name: toolCall.name, input: toolCall.input, workspace: workspace)

        let tone: ToolCallTone
        let symbolName: String

        if awaitingAnswer, toolCall.state == .running {
            (tone, symbolName) = (.neutral, "questionmark.bubble")
        } else {
            (tone, symbolName) = resolveToneAndSymbol(state: toolCall.state, toolName: toolCall.name)
        }

        return ToolCallPresentationModel(
            displayToolName: displayToolName,
            namespaceLabel: namespaceLabel,
            summary: summary,
            resultDigest: ToolCallDetail.resultDigest(toolCall),
            tone: tone,
            symbolName: symbolName
        )
    }

    static func resolveToolNames(name: String) -> (displayName: String, namespaceLabel: String?) {
        if let (serverID, toolName) = MCPToolNamespace.parse(exposedName: name) {
            return (toolName, "MCP: \(serverID)")
        }
        return (name, nil)
    }

    static func resolveSummary(name: String, input: String, workspace: URL? = nil) -> String? {
        guard !input.isEmpty, input != "Receiving arguments…" else { return nil }
        guard let data = input.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }

        if name == "shell_execute" || name.hasSuffix("shell_execute") {
            if let description = shellDescription(json) {
                return description
            }
            if let command = json["command"] as? String {
                return "$ \(command)"
            }
        }

        if name == "ask_user_question",
           let questions = json["questions"] as? [[String: Any]],
           let header = questions.first?["header"] as? String {
            return questions.count > 1 ? String(localized: "\(header) and \(questions.count - 1) more questions") : header
        }

        if (name == "update_plan" || name.hasSuffix("update_plan")),
           MCPToolNamespace.parse(exposedName: name) == nil {
            if let explanation = (json["explanation"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !explanation.isEmpty {
                return explanation
            }
            if let plan = json["plan"] as? [[String: Any]] {
                if let active = plan.first(where: { ($0["status"] as? String) == "in_progress" })?["step"] as? String {
                    let trimmed = active.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty { return trimmed }
                }
                if let first = plan.first?["step"] as? String {
                    let trimmed = first.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty { return trimmed }
                }
            }
        }

        if name.contains("file_") {
            if let path = json["path"] as? String {
                return displayPath(path, workspace: workspace)
            }
        }

        if name == "model_use" || name.hasSuffix("model_use") {
            let action = json["action"] as? String ?? ""
            if (action == "generate_image" || action == "generate_video" || action == "generate_audio"),
               let prompt = json["prompt"] as? String {
                return "\(action): \(prompt.trimmingCharacters(in: .whitespacesAndNewlines))"
            } else if action == "run", let prompt = json["prompt"] as? String {
                return "run: \(prompt.trimmingCharacters(in: .whitespacesAndNewlines))"
            } else if action == "search", let query = json["query"] as? String {
                return "search: \(query.trimmingCharacters(in: .whitespacesAndNewlines))"
            } else if !action.isEmpty {
                return action
            }
        }

        if name == "browser_use" || name.hasSuffix("browser_use") {
            let action = json["action"] as? String ?? ""
            if action == "navigate", let url = json["url"] as? String {
                return "navigate: \(url)"
            } else if action == "click", let sel = json["selector"] as? String {
                return "click: \(sel)"
            } else if action == "type", let sel = json["selector"] as? String {
                return "type: \(sel)"
            } else if action == "new_tab", let url = json["url"] as? String {
                return "new_tab: \(url)"
            } else if action == "switch_tab" || action == "close_tab", let tab = json["tab_id"] {
                return "\(action): \(tab)"
            } else if !action.isEmpty {
                return action
            }
        }

        if name == "delegate_task",
           let tasks = json["tasks"] as? [[String: Any]] {
            let titles = tasks.compactMap { ($0["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            if let first = titles.first {
                return titles.count > 1 ? "\(first) (+\(titles.count - 1))" : first
            }
        }

        return nil
    }

    /// An absolute path as a row shows it: relative inside the workspace, under `~` inside the
    /// home folder, otherwise as it is. Relative paths are already relative to the workspace.
    static func displayPath(_ path: String, workspace: URL?) -> String {
        guard path.hasPrefix("/") else { return path }
        let standardized = URL(fileURLWithPath: path).standardizedFileURL.path
        if let root = workspace?.standardizedFileURL.path, root != "/", standardized.hasPrefix(root + "/") {
            return String(standardized.dropFirst(root.count + 1))
        }
        let home = NSHomeDirectory()
        if standardized.hasPrefix(home + "/") {
            return "~" + standardized.dropFirst(home.count)
        }
        return path
    }

    /// The model's own words for a shell command, when it gave any.
    private static func shellDescription(_ json: [String: Any]) -> String? {
        guard let description = (json["description"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !description.isEmpty else { return nil }
        return description
    }

    /// The words a row shows for its state. A completed call shows none: success needs no mark.
    /// A running call whose question card waits (`awaitingAnswer`) waits for the user.
    static func statusLabel(for state: ToolExecutionState, awaitingAnswer: Bool = false) -> String? {
        if awaitingAnswer, state == .running { return String(localized: "Waiting for your answer") }
        return switch state {
        case .queued: String(localized: "Queued")
        case .awaitingApproval: String(localized: "Waiting for approval")
        case .running: String(localized: "Running")
        case .completed: nil
        case .failed: String(localized: "Failed")
        case .timedOut: String(localized: "Timed out")
        case .cancelled: String(localized: "Cancelled")
        case .denied: String(localized: "Denied")
        case .interrupted: String(localized: "Interrupted")
        }
    }

    /// The approval a call went through, in words; nothing when none was needed.
    static func approvalLabel(for state: ToolApprovalState) -> String? {
        switch state {
        case .notRequired: nil
        case .awaitingApproval: String(localized: "Waiting for approval")
        case .approved: String(localized: "Approved")
        case .denied: String(localized: "Denied")
        }
    }

    static func resolveToneAndSymbol(
        state: ToolExecutionState,
        toolName: String = ""
    ) -> (tone: ToolCallTone, symbol: String) {
        let isBrowser = toolName == "browser_use" || toolName.hasSuffix("browser_use")
        switch state {
        case .queued:
            return (.neutral, isBrowser ? "globe" : "clock")
        case .awaitingApproval:
            return (.warning, "exclamationmark.shield.fill")
        case .running:
            return (.active, isBrowser ? "globe" : "progress.indicator")
        case .completed:
            return (.success, isBrowser ? "globe" : "checkmark.circle.fill")
        case .failed:
            return (.danger, "xmark.circle.fill")
        case .timedOut:
            return (.danger, "timer")
        case .cancelled:
            return (.warning, "stop.circle.fill")
        case .denied:
            return (.danger, "hand.raised.fill")
        case .interrupted:
            return (.warning, "exclamationmark.triangle.fill")
        }
    }
}
