import Foundation

public enum ResearchFileError: LocalizedError, Equatable {
    case workspaceRequired
    case invalidPath(String)
    case accessDenied(String)
    case searchError(String)

    public var errorDescription: String? {
        switch self {
        case .workspaceRequired:
            "A Project folder or working directory must be set to use file operations."
        case .invalidPath(let path):
            "Invalid or out-of-workspace path: \(path)"
        case .accessDenied(let message):
            "Access denied: \(message)"
        case .searchError(let message):
            "File search error: \(message)"
        }
    }
}

public struct ResearchFileService: Sendable {
    public static let defaultMaxDepth = 5
    public static let maxAllowedDepth = 5
    public static let defaultMaxEntries = 500
    public static let maxAllowedEntries = 500
    public static let defaultMaxSearchResults = 100
    public static let maxAllowedSearchResults = 100
    public static let maxAllowedContextLines = 20
    public static let defaultMaxMatchesPerFile = 20
    public static let defaultMaxSearchOutputBytes = 24_576
    public static let maxContentSearchFileBytes = 1_048_576 // 1MB

    private static let ignoredDirectoryNames: Set<String> = [
        ".git", "node_modules", "DerivedData", ".build", ".swiftpm", ".svn", ".hg", "Pods", "Carthage",
        "build", "dist", "target"
    ]

    private static let ignoredFileNames: Set<String> = [
        ".DS_Store"
    ]

    private static let ignoredBinaryExtensions: Set<String> = [
        "png", "jpg", "jpeg", "gif", "ico", "pdf", "zip", "tar", "gz", "bz2", "xz",
        "o", "a", "dylib", "so", "class", "jar", "exe", "bin", "mp3", "mp4", "mov", "wav"
    ]

    public init() {}

    public func listFiles(
        in workspaceURL: URL,
        subpath: String = ".",
        recursive: Bool = true,
        maxDepth: Int = defaultMaxDepth,
        maxEntries: Int = defaultMaxEntries
    ) throws -> [[String: Any]] {
        try listFilesWithMetadata(
            in: workspaceURL,
            subpath: subpath,
            recursive: recursive,
            maxDepth: maxDepth,
            maxEntries: maxEntries
        ).entries
    }

    public func listFilesWithMetadata(
        in workspaceURL: URL,
        subpath: String = ".",
        recursive: Bool = true,
        maxDepth: Int = defaultMaxDepth,
        maxEntries: Int = defaultMaxEntries
    ) throws -> (entries: [[String: Any]], truncated: Bool) {
        let rootURL = try resolveURL(subpath: subpath, workspaceURL: workspaceURL)
        let effectiveDepth = min(max(maxDepth, 1), Self.maxAllowedDepth)
        let effectiveMaxEntries = min(max(maxEntries, 1), Self.maxAllowedEntries)

        guard WorkspacePathResolver.isInsideWorkspace(rootURL, workspaceURL: workspaceURL) else {
            throw ResearchFileError.accessDenied("Path '\(rootURL.path)' is outside the workspace.")
        }
        let containmentRoot = workspaceURL
        let relativeBase = workspaceURL

        var entries: [[String: Any]] = []
        var truncated = false
        let fileManager = FileManager.default
        let standardizedContainmentPath = containmentRoot.standardizedFileURL.path

        if !recursive || effectiveDepth == 1 {
            let contents = try fileManager.contentsOfDirectory(
                at: rootURL,
                includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey],
                options: [.skipsHiddenFiles]
            )
            for fileURL in contents.sorted(by: { $0.path < $1.path }) {
                try Task.checkCancellation()
                let name = fileURL.lastPathComponent
                if name.hasPrefix(".") || Self.ignoredDirectoryNames.contains(name) { continue }
                let resolved = fileURL.resolvingSymlinksInPath()
                guard WorkspacePathResolver.isInsideWorkspace(resolved, workspaceURL: containmentRoot) else { continue }
                if PermissionEvaluator.isSensitivePath(fileURL) || PermissionEvaluator.isSensitivePath(resolved) { continue }
                if entries.count >= effectiveMaxEntries {
                    truncated = true
                    break
                }
                let relative = relativePath(from: relativeBase, to: fileURL)
                let isDir = (try? fileURL.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
                entries.append([
                    "path": relative,
                    "type": isDir ? "directory" : "file"
                ])
            }
            return (entries, truncated)
        }

        let enumerator = fileManager.enumerator(
            at: rootURL,
            includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey],
            options: [.skipsPackageDescendants, .skipsHiddenFiles]
        )

        while let fileURL = enumerator?.nextObject() as? URL {
            try Task.checkCancellation()
            let name = fileURL.lastPathComponent
            let isDir = (try? fileURL.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
            let resolved = fileURL.resolvingSymlinksInPath()

            if isDir {
                if name.hasPrefix(".") || Self.ignoredDirectoryNames.contains(name) || !WorkspacePathResolver.isInsideWorkspace(resolved, workspaceURL: containmentRoot) {
                    enumerator?.skipDescendants()
                    continue
                }
            } else {
                guard WorkspacePathResolver.isInsideWorkspace(resolved, workspaceURL: containmentRoot) else {
                    continue
                }
                if name.hasPrefix(".") || PermissionEvaluator.isSensitivePath(fileURL) || PermissionEvaluator.isSensitivePath(resolved) {
                    continue
                }
            }

            let standardURL = fileURL.standardizedFileURL
            guard standardURL.path.hasPrefix(standardizedContainmentPath) else {
                continue
            }

            // Check depth relative to rootURL
            let depth = fileURL.pathComponents.count - rootURL.pathComponents.count
            if depth > effectiveDepth {
                if isDir { enumerator?.skipDescendants() }
                continue
            }

            if entries.count >= effectiveMaxEntries {
                truncated = true
                break
            }
            let relative = relativePath(from: relativeBase, to: fileURL)
            entries.append([
                "path": relative,
                "type": isDir ? "directory" : "file"
            ])
        }

        return (entries, truncated)
    }

    public func searchFiles(
        in workspaceURL: URL,
        query: String,
        subpath: String = ".",
        mode: String = "content",
        isRegex: Bool = false,
        maxResults: Int = defaultMaxSearchResults,
        glob: String? = nil,
        contextLines: Int = 0
    ) throws -> [[String: Any]] {
        try searchFilesWithMetadata(
            in: workspaceURL,
            query: query,
            subpath: subpath,
            mode: mode,
            isRegex: isRegex,
            maxResults: maxResults,
            glob: glob,
            contextLines: contextLines
        ).results
    }

    public func searchFilesWithMetadata(
        in workspaceURL: URL,
        query: String,
        subpath: String = ".",
        mode: String = "content",
        isRegex: Bool = false,
        maxResults: Int = defaultMaxSearchResults,
        glob: String? = nil,
        contextLines: Int = 0
    ) throws -> (results: [[String: Any]], truncated: Bool, perFileTruncatedFiles: Int) {
        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedQuery.isEmpty else {
            throw ResearchFileError.searchError("Search query cannot be empty.")
        }
        let rootURL = try resolveURL(subpath: subpath, workspaceURL: workspaceURL)
        let effectiveMaxResults = min(max(maxResults, 1), Self.maxAllowedSearchResults)
        let normalizedMode = mode.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        guard ["content", "files_with_matches", "count", "name"].contains(normalizedMode) else {
            throw ResearchFileError.searchError("Invalid mode '\(mode)'. Supported modes: content, files_with_matches, count, name.")
        }
        let searchContent = (normalizedMode != "name")
        let effectiveContextLines = min(max(contextLines, 0), Self.maxAllowedContextLines)
        let trimmedGlob = glob?.trimmingCharacters(in: .whitespacesAndNewlines)
        let globFilter = (trimmedGlob?.isEmpty == false) ? trimmedGlob : nil
        let gitIgnore = GitIgnoreMatcher.load(from: workspaceURL)
        let fileManager = FileManager.default

        guard WorkspacePathResolver.isInsideWorkspace(rootURL, workspaceURL: workspaceURL) else {
            throw ResearchFileError.accessDenied("Path '\(rootURL.path)' is outside the workspace.")
        }
        let containmentRoot = workspaceURL
        let relativeBase = workspaceURL
        let standardizedContainmentPath = containmentRoot.standardizedFileURL.path

        var regex: NSRegularExpression?
        if isRegex {
            do {
                regex = try NSRegularExpression(pattern: trimmedQuery, options: [.caseInsensitive])
            } catch {
                throw ResearchFileError.searchError("Invalid regular expression: \(error.localizedDescription). Pass regex: false for literal matching.")
            }
        }

        var results: [[String: Any]] = []
        var truncated = false
        var perFileTruncatedFiles = 0

        // A file path searches that file, as grep and rg do.
        var isDirectory: ObjCBool = false
        var singleFile: URL? = fileManager.fileExists(atPath: rootURL.path, isDirectory: &isDirectory) && !isDirectory.boolValue ? rootURL : nil
        let isSingleFileSearch = singleFile != nil
        // Keep hidden non-sensitive files (.github, .swiftlint.yml, etc.) searchable while pruning ignored VCS/build/sensitive entries.
        let enumerator = singleFile == nil ? fileManager.enumerator(
            at: rootURL,
            includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey, .fileSizeKey],
            options: [.skipsPackageDescendants]
        ) : nil
        func nextFile() -> URL? {
            if let file = singleFile {
                singleFile = nil
                return file
            }
            return enumerator?.nextObject() as? URL
        }

        var boundary = MCPInfrastructureBoundary.AccessChecker()
        var accumulatedBytes = 0
        while let fileURL = nextFile() {
            try Task.checkCancellation()
            if results.count >= effectiveMaxResults {
                truncated = true
                break
            }
            do { try boundary.require(fileURL) }
            catch { enumerator?.skipDescendants(); continue }
            let name = fileURL.lastPathComponent
            let isDir = (try? fileURL.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
            let resolved = fileURL.resolvingSymlinksInPath()
            let relative = relativePath(from: relativeBase, to: fileURL)

            if isDir {
                if Self.ignoredDirectoryNames.contains(name)
                    || PermissionEvaluator.isSensitivePath(fileURL)
                    || PermissionEvaluator.isSensitivePath(resolved)
                    || !WorkspacePathResolver.isInsideWorkspace(resolved, workspaceURL: containmentRoot)
                    || (!isSingleFileSearch
                        && gitIgnore.isIgnored(relativePath: relative, isDirectory: true)
                        && !gitIgnore.hasNegationUnder(directoryPath: relative)) {
                    enumerator?.skipDescendants()
                }
                continue
            }

            guard WorkspacePathResolver.isInsideWorkspace(resolved, workspaceURL: containmentRoot) else {
                continue
            }

            if Self.ignoredFileNames.contains(name)
                || PermissionEvaluator.isSensitivePath(fileURL)
                || PermissionEvaluator.isSensitivePath(resolved) {
                continue
            }

            if !isSingleFileSearch && gitIgnore.isIgnored(relativePath: relative, isDirectory: false) {
                continue
            }

            let standardURL = fileURL.standardizedFileURL
            guard standardURL.path.hasPrefix(standardizedContainmentPath) else {
                continue
            }

            if let globFilter {
                let searchRootRelative = (rootURL.standardizedFileURL == relativeBase.standardizedFileURL)
                    ? nil
                    : relativePath(from: rootURL, to: fileURL)
                let matchedWorkspace = Self.matchesGlob(relativePath: relative, fileName: name, pattern: globFilter)
                let matchedSearchRoot = searchRootRelative.map {
                    Self.matchesGlob(relativePath: $0, fileName: name, pattern: globFilter)
                } ?? false
                if !matchedWorkspace && !matchedSearchRoot {
                    continue
                }
            }

            if !searchContent {
                // Name search mode
                let matches: Bool
                if let regex {
                    matches = regex.firstMatch(in: name, range: NSRange(location: 0, length: name.utf16.count)) != nil
                } else {
                    matches = name.localizedCaseInsensitiveContains(trimmedQuery)
                }
                if matches {
                    if results.count >= effectiveMaxResults {
                        truncated = true
                        break
                    }
                    results.append([
                        "path": relative,
                        "type": "file"
                    ])
                }
            } else {
                // Content search mode ('content', 'files_with_matches', 'count')
                // Defense-in-depth: skip binary files and sensitive paths
                let ext = fileURL.pathExtension.lowercased()
                if Self.ignoredBinaryExtensions.contains(ext) {
                    continue
                }

                guard let values = try? fileURL.resourceValues(forKeys: [.fileSizeKey]),
                      let size = values.fileSize,
                      size <= Self.maxContentSearchFileBytes else {
                    continue
                }

                guard let data = try? Data(contentsOf: resolved, options: .mappedIfSafe),
                      let content = String(data: data, encoding: .utf8) else {
                    continue
                }

                var fileMatchCount = 0
                let lines = content.components(separatedBy: .newlines)
                for (index, line) in lines.enumerated() {
                    try Task.checkCancellation()
                    let lineMatches: Bool
                    if let regex {
                        lineMatches = regex.firstMatch(in: line, range: NSRange(location: 0, length: line.utf16.count)) != nil
                    } else {
                        lineMatches = line.localizedCaseInsensitiveContains(trimmedQuery)
                    }

                    guard lineMatches else { continue }

                    if normalizedMode == "files_with_matches" {
                        let entryBytes = relative.utf8.count + 24
                        if !results.isEmpty && accumulatedBytes + entryBytes > Self.defaultMaxSearchOutputBytes {
                            truncated = true
                            break
                        }
                        if results.count >= effectiveMaxResults {
                            truncated = true
                            break
                        }
                        results.append(["path": relative])
                        accumulatedBytes += entryBytes
                        break
                    }

                    fileMatchCount += 1
                    if normalizedMode == "count" {
                        continue
                    }

                    if !isSingleFileSearch && fileMatchCount > Self.defaultMaxMatchesPerFile {
                        perFileTruncatedFiles += 1
                        break
                    }
                    if results.count >= effectiveMaxResults {
                        truncated = true
                        break
                    }
                    let boundedSnippet = Self.boundedSearchLine(line)
                    var entry: [String: Any] = [
                        "path": relative,
                        "line": index + 1,
                        "snippet": boundedSnippet
                    ]
                    var entryBytes = relative.utf8.count + boundedSnippet.utf8.count + 48
                    if effectiveContextLines > 0 {
                        let beforeStart = max(0, index - effectiveContextLines)
                        let afterEnd = min(lines.count - 1, index + effectiveContextLines)
                        let before = (beforeStart..<index).map { Self.boundedSearchLine(lines[$0]) }
                        let after = (index < afterEnd) ? ((index + 1)...afterEnd).map { Self.boundedSearchLine(lines[$0]) } : []
                        if !before.isEmpty {
                            entry["context_before"] = before
                            entryBytes += before.reduce(0) { $0 + $1.utf8.count + 4 }
                        }
                        if !after.isEmpty {
                            entry["context_after"] = after
                            entryBytes += after.reduce(0) { $0 + $1.utf8.count + 4 }
                        }
                    }
                    if !results.isEmpty && accumulatedBytes + entryBytes > Self.defaultMaxSearchOutputBytes {
                        truncated = true
                        break
                    }
                    results.append(entry)
                    accumulatedBytes += entryBytes
                }
                if !truncated && normalizedMode == "count" && fileMatchCount > 0 {
                    let entryBytes = relative.utf8.count + 32
                    if !results.isEmpty && accumulatedBytes + entryBytes > Self.defaultMaxSearchOutputBytes {
                        truncated = true
                    } else if results.count >= effectiveMaxResults {
                        truncated = true
                    } else {
                        results.append([
                            "path": relative,
                            "matches": fileMatchCount
                        ])
                        accumulatedBytes += entryBytes
                    }
                }
                if truncated {
                    break
                }
            }
        }

        return (results, truncated, perFileTruncatedFiles)
    }

    private static func boundedSearchLine(_ line: String) -> String {
        String(line.trimmingCharacters(in: .whitespaces).prefix(200))
    }

    static func matchesGlob(relativePath: String, fileName: String, pattern: String) -> Bool {
        var cleanPattern = pattern.trimmingCharacters(in: .whitespacesAndNewlines)
        while cleanPattern.hasPrefix("./") { cleanPattern.removeFirst(2) }
        while cleanPattern.hasPrefix("/") { cleanPattern.removeFirst() }
        guard !cleanPattern.isEmpty else { return true }
        let normalizedPath = relativePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if cleanPattern.contains("/") {
            return matchPathSegments(
                path: normalizedPath.split(separator: "/").map(String.init),
                pattern: cleanPattern.split(separator: "/").map(String.init)
            )
        }
        return matchSingleSegment(fileName, pattern: cleanPattern)
    }

    fileprivate static func matchPathSegments(path: [String], pattern: [String]) -> Bool {
        var memo: [Int: Bool] = [:]
        func step(_ pi: Int, _ patI: Int) -> Bool {
            let key = (pi << 16) ^ patI
            if let cached = memo[key] { return cached }
            let result: Bool
            if patI == pattern.count {
                result = (pi == path.count)
            } else if pattern[patI] == "**" {
                result = step(pi, patI + 1) || (pi < path.count && step(pi + 1, patI))
            } else if pi < path.count && matchSingleSegment(path[pi], pattern: pattern[patI]) {
                result = step(pi + 1, patI + 1)
            } else {
                result = false
            }
            memo[key] = result
            return result
        }
        return step(0, 0)
    }

    fileprivate static func matchSingleSegment(_ text: String, pattern: String) -> Bool {
        let s = Array(text)
        let p = Array(pattern)
        var si = 0
        var pi = 0
        var starIndex: Int?
        var matchIndex = 0
        while si < s.count {
            if pi < p.count && (p[pi] == "?" || p[pi] == s[si]) {
                si += 1
                pi += 1
            } else if pi < p.count && p[pi] == "*" {
                starIndex = pi
                matchIndex = si
                pi += 1
            } else if let star = starIndex {
                pi = star + 1
                matchIndex += 1
                si = matchIndex
            } else {
                return false
            }
        }
        while pi < p.count && p[pi] == "*" { pi += 1 }
        return pi == p.count
    }

    private struct GitIgnoreRule {
        let negated: Bool
        let directoryOnly: Bool
        let anchored: Bool
        let pattern: String
        let segments: [String]
    }

    private struct GitIgnoreMatcher {
        private let rules: [GitIgnoreRule]

        static func load(from workspaceURL: URL) -> GitIgnoreMatcher {
            let url = workspaceURL.appendingPathComponent(".gitignore")
            guard let content = try? String(contentsOf: url, encoding: .utf8) else {
                return GitIgnoreMatcher(rules: [])
            }
            var parsed: [GitIgnoreRule] = []
            for rawLine in content.components(separatedBy: .newlines) {
                var line = rawLine.trimmingCharacters(in: .whitespaces)
                guard !line.isEmpty, !line.hasPrefix("#") else { continue }
                var negated = false
                if line.hasPrefix("!") {
                    negated = true
                    line.removeFirst()
                }
                guard !line.isEmpty else { continue }
                var directoryOnly = false
                if line.hasSuffix("/") {
                    directoryOnly = true
                    line.removeLast()
                }
                var anchored = false
                if line.hasPrefix("/") {
                    anchored = true
                    line.removeFirst()
                }
                if line.contains("/") {
                    anchored = true
                }
                guard !line.isEmpty else { continue }
                let segments = line.split(separator: "/").map(String.init)
                parsed.append(GitIgnoreRule(
                    negated: negated,
                    directoryOnly: directoryOnly,
                    anchored: anchored,
                    pattern: line,
                    segments: segments
                ))
            }
            return GitIgnoreMatcher(rules: parsed)
        }

        func hasNegationUnder(directoryPath: String) -> Bool {
            let negations = rules.filter(\.negated)
            guard !negations.isEmpty else { return false }
            let clean = directoryPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            guard !clean.isEmpty, clean != "." else { return true }
            let dirSegments = clean.split(separator: "/").map(String.init)
            for rule in negations {
                if !rule.anchored { return true }
                if Self.patternCanMatchUnder(directorySegments: dirSegments, pattern: rule.segments) {
                    return true
                }
            }
            return false
        }

        private static func patternCanMatchUnder(directorySegments: [String], pattern: [String]) -> Bool {
            func step(_ di: Int, _ pi: Int) -> Bool {
                if di == directorySegments.count { return true }
                if pi == pattern.count { return false }
                if pattern[pi] == "**" {
                    return step(di, pi + 1) || step(di + 1, pi)
                }
                if ResearchFileService.matchSingleSegment(directorySegments[di], pattern: pattern[pi]) {
                    return step(di + 1, pi + 1)
                }
                return false
            }
            return step(0, 0)
        }

        func isIgnored(relativePath: String, isDirectory: Bool) -> Bool {
            guard !rules.isEmpty else { return false }
            let clean = relativePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            guard !clean.isEmpty, clean != "." else { return false }
            let pathSegments = clean.split(separator: "/").map(String.init)
            guard let baseName = pathSegments.last else { return false }

            var ignored = false
            for rule in rules {
                let selfMatched: Bool
                if rule.directoryOnly && !isDirectory {
                    selfMatched = false
                } else if rule.anchored {
                    selfMatched = ResearchFileService.matchPathSegments(path: pathSegments, pattern: rule.segments)
                } else {
                    selfMatched = ResearchFileService.matchSingleSegment(baseName, pattern: rule.pattern)
                }

                var ancestorMatched = false
                if !selfMatched && !rule.negated && pathSegments.count > 1 {
                    if !rule.anchored {
                        ancestorMatched = pathSegments.dropLast().contains {
                            ResearchFileService.matchSingleSegment($0, pattern: rule.pattern)
                        }
                    } else {
                        for prefixLength in 1..<pathSegments.count {
                            if ResearchFileService.matchPathSegments(
                                path: Array(pathSegments.prefix(prefixLength)),
                                pattern: rule.segments
                            ) {
                                ancestorMatched = true
                                break
                            }
                        }
                    }
                }

                if selfMatched || ancestorMatched {
                    ignored = !rule.negated
                }
            }
            return ignored
        }
    }

    private func resolveURL(subpath: String, workspaceURL: URL) throws -> URL {
        let cleanSubpath = subpath.trimmingCharacters(in: .whitespacesAndNewlines)
        return try WorkspacePathResolver.resolve(
            cleanSubpath.isEmpty ? "." : cleanSubpath,
            relativeTo: workspaceURL,
            mustExist: true
        )
    }

    private func relativePath(from baseURL: URL, to targetURL: URL) -> String {
        let basePath = baseURL.standardizedFileURL.path
        let targetPath = targetURL.standardizedFileURL.path
        if targetPath.hasPrefix(basePath) {
            let relative = targetPath.dropFirst(basePath.count)
            let trimmed = relative.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            return trimmed.isEmpty ? "." : trimmed
        }
        return targetPath
    }
}
