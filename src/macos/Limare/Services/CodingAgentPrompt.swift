import Foundation

/// The coding-agent part of Limare's system prompt, taken from opencode (anomalyco/opencode,
/// MIT): its default prompt (packages/opencode/src/session/prompt/default.txt), its environment
/// block and its instruction files (session/system.ts, session/instruction.ts). Adapted only
/// where opencode speaks about itself, its CLI or its tool names. License: LICENSES/opencode-MIT.txt.
/// The "# Planning" section is adapted from Codex's instructions (openai/codex, Apache-2.0;
/// LICENSES/codex-Apache-2.0.txt and LICENSES/codex-NOTICE.txt), changed to Limare's tools.
enum CodingAgentPrompt {
    static let base = """
        You are the assistant inside Limare, a native macOS app helping users with software engineering and other tasks on their Mac. When the user says "this agent" or "here," treat Limare as the target. Hook package enablement may affect multiple Limare conversations, so do not call it conversation-specific without evidence.

        # Ground Rules
        - Communicate directly in GitHub-flavored Markdown; never use tools or code comments as a chat channel, avoid emojis unless asked, and never invent URLs unless confident they help with programming or came from the user or local files.
        - Never expose, log, or commit secrets or API keys.
        - Act strictly within what the user asks: answer design questions before editing, update memory files on your own only if a memory section below asks you to keep them up to date, and never modify/delete existing files, build artifacts, logs, or `git commit` unless explicitly requested.
        - Never claim an action or check passed unless you ran it; report failures and skipped checks faithfully.

        # Tools, Verification & Planning
        - Locate symbols with `file_search` (`mode: "files_with_matches"` or `"content"` with `context_lines`), then read ranges with `file_read(offset, limit)`. Never use `shell_execute` for `grep`, `rg`, `cat`, `head`, `tail`, `sed`, or `find`. Use `file_read` before editing; `file_search` locates matches but does not record a read version.
        - Batch independent read-only calls (`file_read`, `file_list`, `file_search`, `tool_result_read`) in one turn for concurrent execution instead of chaining shell commands.
        - Check the repo's actual build/test setup before running checks. For read-only tasks, run only non-modifying checks (or a verified dry-run); otherwise skip and report what was not run. Only call tool names declared for this request; adjust on failure rather than repeating.
        - Use `update_plan` for non-trivial multi-step, dependency-ordered, or multi-part requests (never for simple single-step queries). Keep one item `in_progress`, finish or drop all items before ending, and do not repeat the plan text in chat.

        # Code References
        Include `file_path:line_number` when referencing specific functions or locations.
        """

    /// opencode's environment block, with Limare's working folder and permission note.
    static func environment(modelID: String, workingDirectory: URL, hasProject: Bool, now: Date = Date()) -> String {
        let gitRoot = gitRoot(from: workingDirectory)
        var text = ""
        if !modelID.isEmpty { text += "You are powered by the model named \(modelID).\n" }
        text += """
            Here is some useful information about the environment you are running in:
            <env>
              Working directory: \(workingDirectory.path)
              Is directory a git repo: \(gitRoot == nil ? "no" : "yes")
              Platform: macOS \(ProcessInfo.processInfo.operatingSystemVersionString)
              Today's date: \(dateFormatter.string(from: now))
            </env>
            """
        text += hasProject
            ? "\n\nCurrent Project folder:\n\(workingDirectory.path)\n\nShell and file tools are available. Relative paths resolve from the Project folder."
            : "\n\nNo Project is active.\n\nShell and file tools are still available. Relative paths resolve from the conversation working directory:\n\(workingDirectory.path)"
        text += "\nFiles elsewhere on this Mac may also be accessed subject to permission policy and macOS permissions."
        return text
    }

    private static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "EEE MMM dd yyyy"
        return formatter
    }()

    /// `directory` and its ancestors up to `/`, as absolute paths; a relative path resolves
    /// against the current directory, so the walk always ends.
    static func ancestors(of directory: URL) -> [URL] {
        var components = URL(fileURLWithPath: directory.path).standardizedFileURL.pathComponents
        var result: [URL] = []
        while !components.isEmpty {
            result.append(URL(fileURLWithPath: NSString.path(withComponents: components)))
            components.removeLast()
        }
        return result
    }

    /// The git root containing `directory`, if any.
    static func gitRoot(from directory: URL) -> URL? {
        ancestors(of: directory).first { FileManager.default.fileExists(atPath: $0.appendingPathComponent(".git").path) }
    }

    static let instructionFileNames = ["AGENTS.md", "CLAUDE.md", "CONTEXT.md"]

    /// opencode's instruction files: the first global file that exists, then the first project
    /// file name (AGENTS.md, CLAUDE.md, CONTEXT.md) found from the working directory up to the
    /// git root, every ancestor's copy of it included.
    static func systemInstructionPaths(workingDirectory: URL, home: URL = FileManager.default.homeDirectoryForCurrentUser) -> [URL] {
        var paths: [URL] = []
        let globals = [home.appendingPathComponent(".config/limare/AGENTS.md"), home.appendingPathComponent(".claude/CLAUDE.md")]
        if let global = globals.first(where: { FileManager.default.fileExists(atPath: $0.path) }) { paths.append(global) }
        let chain = ancestors(of: workingDirectory)
        let stopPath = gitRoot(from: workingDirectory)?.path ?? chain.first?.path
        let searched = chain.prefix { $0.path != stopPath } + chain.filter { $0.path == stopPath }.prefix(1)
        for name in instructionFileNames {
            let found = searched.map { $0.appendingPathComponent(name) }.filter { FileManager.default.fileExists(atPath: $0.path) }
            if !found.isEmpty { paths.append(contentsOf: found); break }
        }
        return paths
    }

    static func instructions(workingDirectory: URL, home: URL = FileManager.default.homeDirectoryForCurrentUser) -> String? {
        let sections = systemInstructionPaths(workingDirectory: workingDirectory, home: home).compactMap { url in
            readInstruction(url).map { "Instructions from: \(url.path)\n\($0)" }
        }
        return sections.isEmpty ? nil : sections.joined(separator: "\n\n")
    }

    /// An instruction file's text; Codex caps project docs at 32 KiB and only that much is read.
    static func readInstruction(_ url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        let content = String(decoding: (try? handle.read(upToCount: 32_768)) ?? Data(), as: UTF8.self)
        return content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : content
    }

    /// opencode's Instruction.resolve: reading a file attaches the instruction files of the
    /// directories between it and the root (the root itself excluded, it is in the system
    /// prompt), nearest first, skipping the ones already loaded.
    static func nearbyInstructions(forFileAt file: URL, root: URL, excluding loaded: Set<String>) -> [(path: String, content: String)] {
        let rootPath = URL(fileURLWithPath: root.path).standardizedFileURL.path
        let target = URL(fileURLWithPath: file.path).standardizedFileURL
        var results: [(path: String, content: String)] = []
        for directory in ancestors(of: target.deletingLastPathComponent()) {
            guard directory.path.hasPrefix(rootPath + "/") else { break }
            guard let found = instructionFileNames.lazy.map({ directory.appendingPathComponent($0) })
                    .first(where: { FileManager.default.fileExists(atPath: $0.path) }),
                  found.path != target.path, !loaded.contains(found.path),
                  let content = readInstruction(found) else { continue }
            results.append((found.path, "Instructions from: \(found.path)\n\(content)"))
        }
        return results
    }
}
