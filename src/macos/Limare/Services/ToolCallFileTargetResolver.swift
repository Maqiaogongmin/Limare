import Foundation

/// Resolves target file paths from file tool calls (`file_read`, `file_write`, `file_edit`)
/// and validates containment within the active workspace.
enum ToolCallFileTargetResolver {
    private static let fileToolNames: [String] = ["file_read"] + Array(BuiltInToolCatalog.recordedFileToolNames).sorted()

    private static func canonicalFileToolName(_ rawName: String) -> String? {
        let lower = rawName.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        for candidate in fileToolNames where lower == candidate || lower.hasSuffix(candidate) {
            return candidate
        }
        return nil
    }

    private static func extractJSONPath(from rawJSON: String) -> String? {
        guard !rawJSON.isEmpty,
              let data = rawJSON.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let path = json["path"] as? String else {
            return nil
        }
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Extracts the raw target file path from a tool call's JSON input.
    static func extractPath(from toolCall: ToolCallRecord) -> String? {
        guard let canonical = canonicalFileToolName(toolCall.name),
              canonical != "attachment_copy" else {
            return nil
        }
        return extractJSONPath(from: toolCall.input)
    }

    /// Extracts the touched file path and write classification for file tools, including
    /// completed `attachment_copy` calls whose final workspace path is returned in JSON output.
    static func touchedFile(from toolCall: ToolCallRecord) -> (path: String, isWrite: Bool)? {
        guard let canonical = canonicalFileToolName(toolCall.name) else {
            return nil
        }
        let path: String?
        if canonical == "attachment_copy" {
            guard toolCall.state == .completed else { return nil }
            path = extractJSONPath(from: toolCall.output)
        } else {
            path = extractJSONPath(from: toolCall.input)
        }
        guard let path else { return nil }
        return (path: path, isWrite: BuiltInToolCatalog.recordedFileToolNames.contains(canonical))
    }

    /// Resolves the target file URL relative to the active workspace URL and ensures workspace containment.
    static func resolveTargetURL(for toolCall: ToolCallRecord, in workspaceURL: URL?) -> URL? {
        guard let workspaceURL, let rawPath = extractPath(from: toolCall) else {
            return nil
        }

        guard let resolved = try? WorkspacePathResolver.resolve(rawPath, relativeTo: workspaceURL, mustExist: false) else {
            return nil
        }

        guard WorkspacePathResolver.isInsideWorkspace(resolved, workspaceURL: workspaceURL) else {
            return nil
        }

        return resolved
    }
}
