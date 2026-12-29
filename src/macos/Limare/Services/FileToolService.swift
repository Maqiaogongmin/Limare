import Foundation
import CryptoKit

@MainActor
final class FileReadVersions {
    private var versions: [UUID: [String: SHA256.Digest]] = [:]

    func record(_ content: String, at url: URL, conversationID: UUID) {
        versions[conversationID, default: [:]][WorkspacePathResolver.canonicalPath(url)] = SHA256.hash(data: Data(content.utf8))
    }

    func requireCurrent(at url: URL, conversationID: UUID) throws {
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        guard let expected = versions[conversationID]?[WorkspacePathResolver.canonicalPath(url)] else {
            throw FileToolError.readRequired(url.path)
        }
        let current = try Data(contentsOf: url)
        guard SHA256.hash(data: current) == expected else { throw FileToolError.changedSinceRead(url.path) }
    }

    func forget(conversationID: UUID) { versions[conversationID] = nil }
}

enum FileToolError: LocalizedError {
    case notAFile(String)
    case tooLarge(limit: Int)
    case tooLargeForEdit(limit: Int)
    case invalidUTF8
    case emptyMatch
    case matchNotFound
    case matchNotFoundWithHint(String)
    case matchNotUnique(count: Int)
    case readRequired(String)
    case changedSinceRead(String)
    case hunkFailed(index: Int, reason: String)

    var errorDescription: String? {
        switch self {
        case .notAFile(let path): "Not a regular file: \(path)"
        case .tooLarge(let limit): "File exceeds the \(limit)-byte read limit."
        case .tooLargeForEdit(let limit): "File exceeds the \(limit)-byte edit limit."
        case .invalidUTF8: "The file is not valid UTF-8 text."
        case .emptyMatch: "file_edit requires a non-empty old_text value."
        case .matchNotFound: "old_text was not found in the file."
        case .matchNotFoundWithHint(let hint):
            "old_text was not found in the file.\nClosest matching section:\n\(hint)"
        case .matchNotUnique(let count): "old_text matched \(count) locations; provide a unique match or set replace_all: true."
        case .readRequired(let path): "Read \(path) with file_read before modifying it."
        case .changedSinceRead(let path): "\(path) changed since it was read. Read it again before modifying it."
        case .hunkFailed(let index, let reason): "Edit hunk #\(index) failed: \(reason)"
        }
    }
}

struct FileToolService: Sendable {
    struct ReadWindowResult: Sendable {
        let content: String
        let fullFileContent: String?
    }

    let maximumReadBytes: Int

    init(maximumReadBytes: Int = 1_048_576) {
        self.maximumReadBytes = maximumReadBytes
    }

    func read(url: URL) throws -> String {
        try MCPInfrastructureBoundary.requireAgentFileAccess(to: url)
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard values.isRegularFile == true else { throw FileToolError.notAFile(url.path) }
        if let size = values.fileSize, size > maximumReadBytes {
            throw FileToolError.tooLarge(limit: maximumReadBytes)
        }
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        guard let text = String(data: data, encoding: .utf8) else {
            throw FileToolError.invalidUTF8
        }
        return text
    }

    /// Reads a line-bounded window from `url`. Files within `maximumReadBytes` read the full text
    /// so callers can track `FileReadVersions`; larger files stream by line in bounded memory and
    /// return `fullFileContent == nil`.
    func readWindow(url: URL, offset: Double?, limit: Double?, maximumBytes: Int) throws -> ReadWindowResult {
        let start: Int
        let count: Int
        switch FileReadWindow.parseBounds(offset: offset, limit: limit) {
        case .success(let bounds):
            start = bounds.start
            count = bounds.count
        case .failure(let failure):
            throw failure
        }

        try MCPInfrastructureBoundary.requireAgentFileAccess(to: url)
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard values.isRegularFile == true else { throw FileToolError.notAFile(url.path) }

        if let size = values.fileSize, size <= maximumReadBytes {
            do {
                let full = try read(url: url)
                switch FileReadWindow.apply(full, offset: offset, limit: limit, maximumBytes: maximumBytes, includeLineNumbers: true) {
                case .success(let window):
                    return ReadWindowResult(content: window, fullFileContent: full)
                case .failure(let failure):
                    throw failure
                }
            } catch FileToolError.invalidUTF8 {
                if let extracted = AttachmentClassifier.extractTextClippingText(from: url, maxBytes: maximumReadBytes) {
                    switch FileReadWindow.apply(extracted, offset: offset, limit: limit, maximumBytes: maximumBytes, includeLineNumbers: true) {
                    case .success(let window):
                        return ReadWindowResult(content: window, fullFileContent: nil)
                    case .failure(let failure):
                        throw failure
                    }
                }
                throw FileToolError.invalidUTF8
            }
        }

        let content = try Self.streamWindow(
            url: url,
            startLine: start,
            lineCountLimit: count,
            maximumBytes: maximumBytes
        )
        return ReadWindowResult(content: content, fullFileContent: nil)
    }

    private static func streamWindow(
        url: URL,
        startLine: Int,
        lineCountLimit: Int,
        maximumBytes: Int
    ) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }

        let chunkSize = 65_536
        let (endSum, overflow) = (startLine - 1).addingReportingOverflow(lineCountLimit)
        let targetEndLine = overflow ? Int.max : endSum

        var chunk = Data()
        var chunkCursor = 0
        var eof = false

        func refillChunkIfNeeded() throws {
            while chunkCursor >= chunk.count && !eof {
                let next = try handle.read(upToCount: chunkSize) ?? Data()
                if next.isEmpty {
                    eof = true
                } else {
                    chunk = next
                    chunkCursor = 0
                }
            }
        }

        var lineNumber = 0
        var output = ""
        var usedBytes = 0
        var linesCollected = 0
        var lastIncludedLine = 0

        var pendingUTF8Carry = Data()
        func validateStreamingUTF8Slice(_ slice: Data, isLineEnd: Bool) throws {
            var combined: Data
            if pendingUTF8Carry.isEmpty {
                combined = slice
            } else {
                combined = pendingUTF8Carry
                combined.append(slice)
                pendingUTF8Carry.removeAll(keepingCapacity: true)
            }
            if isLineEnd {
                guard String(data: combined, encoding: .utf8) != nil else {
                    throw FileToolError.invalidUTF8
                }
                return
            }
            let carryCount = trailingIncompleteUTF8ByteCount(in: combined)
            let validCount = combined.count - carryCount
            if validCount > 0 {
                let prefix = combined.prefix(validCount)
                guard String(data: prefix, encoding: .utf8) != nil else {
                    throw FileToolError.invalidUTF8
                }
            }
            if carryCount > 0 {
                pendingUTF8Carry = Data(combined.suffix(carryCount))
            }
        }

        while true {
            try refillChunkIfNeeded()
            if chunkCursor >= chunk.count && eof {
                break
            }

            lineNumber += 1
            let isTargetLine = lineNumber >= startLine && lineNumber <= targetEndLine

            var lineBuffer = Data()
            var lineByteCount = 0
            var lineTerminatedByNewline = false
            var lineCappedInMemory = false
            let maxLineBufferBytes = maximumBytes + 4

            while true {
                try refillChunkIfNeeded()
                if chunkCursor >= chunk.count && eof {
                    break
                }
                let remainingRange = chunk.index(chunk.startIndex, offsetBy: chunkCursor)..<chunk.endIndex
                if let nlIndex = chunk[remainingRange].firstIndex(of: 0x0A) {
                    let segEndOffset = chunk.distance(from: chunk.startIndex, to: nlIndex)
                    let segSlice = chunk[remainingRange.lowerBound..<nlIndex]
                    lineByteCount += segSlice.count
                    if isTargetLine && !lineCappedInMemory {
                        if lineBuffer.count + segSlice.count <= maxLineBufferBytes {
                            lineBuffer.append(segSlice)
                        } else {
                            let room = max(0, maxLineBufferBytes - lineBuffer.count)
                            if room > 0 {
                                lineBuffer.append(segSlice.prefix(room))
                            }
                            lineCappedInMemory = true
                            try validateStreamingUTF8Slice(lineBuffer, isLineEnd: false)
                            let overflowTail = segSlice.dropFirst(room)
                            if !overflowTail.isEmpty {
                                try validateStreamingUTF8Slice(Data(overflowTail), isLineEnd: false)
                            }
                        }
                    } else {
                        try validateStreamingUTF8Slice(Data(segSlice), isLineEnd: false)
                    }
                    try validateStreamingUTF8Slice(Data(), isLineEnd: true)
                    chunkCursor = segEndOffset + 1
                    lineTerminatedByNewline = true
                    break
                } else {
                    let segSlice = chunk[remainingRange]
                    lineByteCount += segSlice.count
                    if isTargetLine && !lineCappedInMemory {
                        if lineBuffer.count + segSlice.count <= maxLineBufferBytes {
                            lineBuffer.append(segSlice)
                        } else {
                            let room = max(0, maxLineBufferBytes - lineBuffer.count)
                            if room > 0 {
                                lineBuffer.append(segSlice.prefix(room))
                            }
                            lineCappedInMemory = true
                            try validateStreamingUTF8Slice(lineBuffer, isLineEnd: false)
                            let overflowTail = segSlice.dropFirst(room)
                            if !overflowTail.isEmpty {
                                try validateStreamingUTF8Slice(Data(overflowTail), isLineEnd: false)
                            }
                        }
                    } else {
                        try validateStreamingUTF8Slice(Data(segSlice), isLineEnd: false)
                    }
                    chunkCursor = chunk.count
                }
            }

            if !lineTerminatedByNewline {
                try validateStreamingUTF8Slice(Data(), isLineEnd: true)
            }

            if lineNumber < startLine {
                continue
            }

            let prefixText = FileReadWindow.linePrefix(for: lineNumber)
            let formattedBytes = prefixText.utf8.count + lineByteCount
            let separator = linesCollected == 0 ? 0 : 1
            if usedBytes + separator + formattedBytes > maximumBytes {
                if linesCollected > 0 {
                    return output + "\n… stopped at line \(lastIncludedLine); continue with offset \(lastIncludedLine + 1) …"
                }
                let decodedPrefix = decodeValidUTF8Prefix(from: lineBuffer)
                guard !decodedPrefix.isEmpty || lineBuffer.isEmpty else {
                    throw FileToolError.invalidUTF8
                }
                let contentBudget = max(0, maximumBytes - prefixText.utf8.count)
                let cut = FileReadWindow.prefix(decodedPrefix, maximumBytes: contentBudget)
                var hasMoreLines = false
                if lineTerminatedByNewline {
                    try refillChunkIfNeeded()
                    hasMoreLines = chunkCursor < chunk.count
                }
                var note = "\n… line \(lineNumber) is longer than the read limit and was cut at \(cut.utf8.count) of \(lineByteCount) bytes; read the rest of it with shell_execute"
                note += hasMoreLines ? "; continue with offset \(lineNumber + 1) …" : " …"
                return prefixText + cut + note
            }

            guard let lineText = String(data: lineBuffer, encoding: .utf8) else {
                throw FileToolError.invalidUTF8
            }
            if separator == 1 { output += "\n" }
            output += prefixText + lineText
            usedBytes += separator + formattedBytes
            linesCollected += 1
            lastIncludedLine = lineNumber

            if lineNumber == targetEndLine {
                if lineTerminatedByNewline {
                    try refillChunkIfNeeded()
                    if chunkCursor < chunk.count {
                        output += "\n… lines \(startLine)–\(lastIncludedLine); continue with offset \(lastIncludedLine + 1) …"
                    }
                }
                return output
            }
        }

        if startLine > max(lineNumber, 1) {
            throw FileReadWindow.Failure.offsetPastEnd(offset: startLine, lineCount: lineNumber)
        }
        return output
    }

    private static func trailingIncompleteUTF8ByteCount(in data: Data) -> Int {
        guard !data.isEmpty else { return 0 }
        let count = data.count
        let tailMax = min(3, count)
        for back in 1...tailMax {
            let byte = data[data.index(data.endIndex, offsetBy: -back)]
            if byte < 0x80 {
                return 0
            }
            if (byte & 0xC0) == 0xC0 {
                let expectedLength: Int
                if (byte & 0xE0) == 0xC0 { expectedLength = 2 }
                else if (byte & 0xF0) == 0xE0 { expectedLength = 3 }
                else if (byte & 0xF8) == 0xF0 { expectedLength = 4 }
                else { return 0 }
                return back < expectedLength ? back : 0
            }
        }
        return 0
    }

    private static func decodeValidUTF8Prefix(from data: Data) -> String {
        if let direct = String(data: data, encoding: .utf8) {
            return direct
        }
        for trim in 1...min(3, data.count) {
            if let valid = String(data: data.dropLast(trim), encoding: .utf8) {
                return valid
            }
        }
        return ""
    }

    func write(url: URL, content: String) throws -> Int {
        try MCPInfrastructureBoundary.requireAgentFileAccess(to: url)
        let parent = url.deletingLastPathComponent()
        if !FileManager.default.fileExists(atPath: parent.path) {
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        }
        let data = Data(content.utf8)
        try data.write(to: url, options: .atomic)
        return data.count
    }

    /// Writes `content` at a location pinned to its directory (see `AnchoredFileSystem`).
    func write(content: String, at location: AnchoredPath) throws -> Int {
        let data = Data(content.utf8)
        try AnchoredFileSystem.write(data, to: location)
        return data.count
    }

    /// Replaces the unique match of `oldText`. With `location`, the result is written there
    /// (pinned to its directory); otherwise to `url`.
    func edit(url: URL, oldText: String, newText: String, writingTo location: AnchoredPath? = nil) throws -> Int {
        try editContent(url: url, oldText: oldText, newText: newText, writingTo: location).utf8.count
    }

    func editContent(url: URL, oldText: String, newText: String, writingTo location: AnchoredPath? = nil) throws -> String {
        try editContent(url: url, hunks: [(oldText: oldText, newText: newText, replaceAll: false)], writingTo: location).content
    }

    /// Validates and applies one or more edits in memory before writing the file atomically once.
    func editContent(
        url: URL,
        hunks: [(oldText: String, newText: String, replaceAll: Bool)],
        writingTo location: AnchoredPath? = nil
    ) throws -> (content: String, replacements: Int) {
        var working = try read(url: url)
        var totalReplacements = 0
        let isBatch = hunks.count > 1

        for (index, hunk) in hunks.enumerated() {
            do {
                guard !hunk.oldText.isEmpty else { throw FileToolError.emptyMatch }
                let matches = working.ranges(of: hunk.oldText)
                guard !matches.isEmpty else {
                    if let hint = Self.nearestMatchHint(in: working, for: hunk.oldText) {
                        throw FileToolError.matchNotFoundWithHint(hint)
                    }
                    throw FileToolError.matchNotFound
                }
                if !hunk.replaceAll && matches.count > 1 {
                    throw FileToolError.matchNotUnique(count: matches.count)
                }
                if hunk.replaceAll {
                    for range in matches.reversed() {
                        working.replaceSubrange(range, with: hunk.newText)
                    }
                    totalReplacements += matches.count
                } else {
                    working.replaceSubrange(matches[0], with: hunk.newText)
                    totalReplacements += 1
                }
            } catch let error as FileToolError where isBatch {
                throw FileToolError.hunkFailed(index: index + 1, reason: error.localizedDescription)
            }
        }

        let data = Data(working.utf8)
        if let location {
            try AnchoredFileSystem.write(data, to: location)
        } else {
            try data.write(to: url, options: .atomic)
        }
        return (working, totalReplacements)
    }

    /// Finds the closest whitespace-trimmed match window for a failed `old_text` lookup to help the
    /// model recover without re-reading the entire file. Never performs fuzzy replacement.
    static func nearestMatchHint(in content: String, for needle: String) -> String? {
        let needleLines = needle.components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard let anchor = needleLines.first else { return nil }

        let fileLines = content.components(separatedBy: "\n")
        var bestStartIndex: Int?
        var bestScore = 0
        let windowSpan = max(needleLines.count, 1)

        for idx in fileLines.indices {
            let trimmedLine = fileLines[idx].trimmingCharacters(in: .whitespaces)
            guard !trimmedLine.isEmpty else { continue }
            var score = 0
            if trimmedLine == anchor {
                score = 2
            } else if anchor.count >= 6 && (trimmedLine.contains(anchor) || anchor.contains(trimmedLine)) {
                score = 1
            } else {
                continue
            }

            if needleLines.count > 1 {
                let endIdx = min(fileLines.count, idx + windowSpan + 2)
                let candidateSlice = fileLines[idx..<endIdx].map { $0.trimmingCharacters(in: .whitespaces) }
                for extraNeedle in needleLines.dropFirst() where candidateSlice.contains(extraNeedle) {
                    score += 2
                }
            }

            if score > bestScore {
                bestScore = score
                bestStartIndex = idx
            }
        }

        guard let startIndex = bestStartIndex else { return nil }
        let contextBefore = max(0, startIndex - 1)
        let desiredCount = min(12, max(needleLines.count + 2, 5))
        let contextAfter = min(fileLines.count, startIndex + desiredCount)
        let formatted = (contextBefore..<contextAfter).map { lineIndex in
            "\(lineIndex + 1): \(fileLines[lineIndex])"
        }.joined(separator: "\n")
        if formatted.utf8.count <= 800 {
            return formatted
        }
        var end = formatted.startIndex
        var bytes = 0
        while end < formatted.endIndex {
            let next = formatted.index(after: end)
            let charBytes = formatted[end..<next].utf8.count
            if bytes + charBytes > 800 { break }
            bytes += charBytes
            end = next
        }
        return String(formatted[..<end]) + "\n…"
    }
}

private extension String {
    func ranges(of needle: String) -> [Range<String.Index>] {
        var result: [Range<String.Index>] = []
        var searchRange = startIndex..<endIndex
        while let range = range(of: needle, options: [], range: searchRange) {
            result.append(range)
            searchRange = range.upperBound..<endIndex
        }
        return result
    }
}
