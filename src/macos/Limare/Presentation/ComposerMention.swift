import Foundation

/// The `@` token at the end of the draft: `@` at the start or after whitespace, then no
/// whitespace and no further `@`.
struct ComposerMentionQuery: Equatable {
    let tokenRange: Range<String.Index>
    let query: String
    /// Everything up to and including the last "/" of the query; "" when there is none.
    let directoryPart: String
    let namePrefix: String
}

enum ComposerMentionParser {
    static func query(in draft: String) -> ComposerMentionQuery? {
        guard let at = draft.lastIndex(of: "@") else { return nil }
        let rest = draft[draft.index(after: at)...]
        guard !rest.contains(where: { $0.isWhitespace || $0 == "@" }) else { return nil }
        if at > draft.startIndex, !draft[draft.index(before: at)].isWhitespace { return nil }
        let query = String(rest)
        let directoryPart: String
        let namePrefix: String
        if let slash = query.lastIndex(of: "/") {
            directoryPart = String(query[...slash])
            namePrefix = String(query[query.index(after: slash)...])
        } else {
            directoryPart = ""
            namePrefix = query
        }
        return ComposerMentionQuery(tokenRange: at..<draft.endIndex, query: query, directoryPart: directoryPart, namePrefix: namePrefix)
    }

    /// Replace the token with `@` and the candidate's absolute path or conversation ID. A file is
    /// followed by a space, which ends the token and closes the menu, as in Claude Code; a
    /// directory ends with "/", so the menu goes on listing its contents.
    static func insertion(of candidate: ComposerMentionCandidate, into draft: String, query: ComposerMentionQuery) -> String {
        let path = candidate.isDirectory ? candidate.id + "/" : candidate.id + " "
        return draft.replacingCharacters(in: query.tokenRange, with: "@" + path)
    }
}

struct ComposerMentionCandidate: Identifiable, Equatable {
    /// Absolute file path or conversation UUID.
    let id: String
    let name: String
    let relativePath: String
    let isDirectory: Bool
}

enum ComposerMentionProvider {
    static let listingLimit = 200

    /// Build a compact request-time index for explicitly mentioned `@<uuid>` conversations without mutating the user bubble.
    @MainActor
    static func conversationReferenceIndex(
        for text: String,
        conversations: [ConversationRecord],
        excluding current: UUID?,
        summaryLoader: ((UUID) -> String?)? = nil
    ) -> String? {
        guard text.contains("@") else { return nil }
        var sections: [String] = []
        var seen = Set<UUID>()
        for match in text.matches(of: #/(?:^|\s)@([0-9a-fA-F-]{36})(?![a-zA-Z0-9_-])/#) {
            guard let id = UUID(uuidString: String(match.1)), id != current, seen.insert(id).inserted,
                  let record = conversations.first(where: { $0.id == id && !$0.isNativeDelegationChild }) else { continue }
            let meaningful = record.messages.filter {
                $0.isUserPrompt || ($0.role == .assistant && !$0.content.isEmpty)
            }
            var lines: [String] = [
                "- \(record.displayTitle) (conversation_id: \(id.uuidString), messages: \(meaningful.count))"
            ]
            if let summary = summaryLoader?(id)?.trimmingCharacters(in: .whitespacesAndNewlines), !summary.isEmpty {
                let boundedSummary = summary.count > 800 ? String(summary.prefix(800)) + "…" : summary
                lines.append("  summary: \(boundedSummary)")
            }
            for message in meaningful.suffix(2) {
                let role = message.isUserPrompt ? "user" : "assistant"
                let normalized = message.content
                    .replacingOccurrences(of: "\r\n", with: " ")
                    .replacingOccurrences(of: "\n", with: " ")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let bounded = normalized.count > 240 ? String(normalized.prefix(240)) + "…" : normalized
                lines.append("  recent \(role): \(bounded)")
            }
            sections.append(lines.joined(separator: "\n"))
        }
        guard !sections.isEmpty else { return nil }
        return """
        [Referenced conversations]
        \(sections.joined(separator: "\n"))
        Call conversation_read(conversation_id: "<uuid>") if you need earlier messages, tool activity, or full details from a referenced conversation.
        """
    }

    /// Entries of one workspace directory (never a recursive scan) whose names match the
    /// prefix: names starting with it, then names containing it; directories first within
    /// each, then shorter paths.
    static func candidates(
        workspaceURL: URL,
        directoryPart: String,
        namePrefix: String,
        limit: Int = 30
    ) -> [ComposerMentionCandidate] {
        let root = workspaceURL.standardizedFileURL
        let directory: URL
        if directoryPart.hasPrefix("/") {
            directory = URL(fileURLWithPath: directoryPart, isDirectory: true).standardizedFileURL
        } else if directoryPart.isEmpty {
            directory = root
        } else {
            directory = root.appendingPathComponent(directoryPart, isDirectory: true).standardizedFileURL
        }
        guard WorkspacePathResolver.isInsideWorkspace(directory, workspaceURL: root) else { return [] }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDirectory), isDirectory.boolValue else { return [] }
        let subpath = directory.path == root.path ? "." : String(directory.path.dropFirst(root.path.count + 1))
        let entries = (try? ResearchFileService().listFiles(
            in: root, subpath: subpath, recursive: false, maxDepth: 1, maxEntries: listingLimit
        )) ?? []

        let needle = namePrefix.lowercased()
        let ranked: [(rank: Int, candidate: ComposerMentionCandidate)] = entries.compactMap { entry in
            guard let relative = entry["path"] as? String else { return nil }
            let name = (relative as NSString).lastPathComponent
            let lower = name.lowercased()
            let rank: Int
            if needle.isEmpty || lower.hasPrefix(needle) {
                rank = 0
            } else if lower.contains(needle) {
                rank = 1
            } else {
                return nil
            }
            let absolute = root.appendingPathComponent(relative).standardizedFileURL.path
            return (rank, ComposerMentionCandidate(
                id: absolute, name: name, relativePath: relative, isDirectory: (entry["type"] as? String) == "directory"
            ))
        }
        return ranked.sorted { lhs, rhs in
            if lhs.rank != rhs.rank { return lhs.rank < rhs.rank }
            if lhs.candidate.isDirectory != rhs.candidate.isDirectory { return lhs.candidate.isDirectory }
            if lhs.candidate.relativePath.count != rhs.candidate.relativePath.count {
                return lhs.candidate.relativePath.count < rhs.candidate.relativePath.count
            }
            return lhs.candidate.relativePath < rhs.candidate.relativePath
        }
        .prefix(limit)
        .map(\.candidate)
    }
}
