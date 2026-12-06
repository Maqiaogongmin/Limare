import Foundation

/// Session-scoped Ephemeral Runtime State (Tier 4) registry for managed background shells.
/// App termination does not promise process survival (`docs/shell-spec.md`).
@MainActor
final class BackgroundShellRegistry {
    enum TaskStatus: String, Sendable {
        case running
        case completed
        case failed
        case timedOut = "timed_out"
        case stopped
    }

    struct TaskSnapshot: Sendable {
        let taskID: String
        let conversationID: UUID
        let command: String
        let status: TaskStatus
        let pid: Int32
        let logPath: String
        let startedAt: Date
        let durationMilliseconds: Int?
        let exitCode: Int32?
    }

    struct LaunchSnapshot: Sendable {
        let taskID: String
        let pid: Int32
        let logPath: String
        let initialOutput: String
    }

    enum LaunchOutcome: Sendable {
        case finishedImmediately(result: ShellExecutionResult, rawDisplayOutput: String)
        case runningInBackground(LaunchSnapshot)
    }

    enum RegistryError: LocalizedError {
        case taskNotFound(String)

        var errorDescription: String? {
            switch self {
            case .taskNotFound(let id):
                return "No background shell task '\(id)' in this conversation."
            }
        }
    }

    private final class LogSink: @unchecked Sendable {
        private let queue = DispatchQueue(label: "app.limare.background-shell.log")
        private let handle: FileHandle?
        private let logPath: String
        private let secrets: [String]
        private let lock = NSLock()
        private var rawDisplay = ""
        private var sanitizedTail = ""
        private var pendingLine = ""
        private var writtenBytes = 0
        private var diskTruncated = false
        private var closed = false
        private var handleClosed = false
        private static let maxTailBytes = 65_536
        private static let maxRawDisplayBytes = 131_072
        private static let maxPendingLineBytes = 8_192
        private static let maxLogFileBytes = 10 * 1024 * 1024
        private static let tailDiskReadBytes = 65_536

        init(logURL: URL?, secrets: [String]) {
            self.secrets = secrets
            self.logPath = logURL?.path ?? ""
            if let logURL {
                FileManager.default.createFile(
                    atPath: logURL.path,
                    contents: Data(),
                    attributes: [.posixPermissions: 0o600]
                )
                self.handle = try? FileHandle(forWritingTo: logURL)
                _ = try? self.handle?.seekToEnd()
            } else {
                self.handle = nil
            }
        }

        func append(stream: ShellOutputStream, text: String) {
            guard !text.isEmpty else { return }
            let prefixed: String
            if stream == .stderr {
                lock.lock()
                let atLineStart = pendingLine.isEmpty || pendingLine.hasSuffix("\n")
                lock.unlock()
                prefixed = atLineStart ? "[stderr] " + text : text
            } else {
                prefixed = text
            }

            let chunkToFlush: String?
            lock.lock()
            rawDisplay = Self.boundedUTF8Suffix(rawDisplay + prefixed, maxBytes: Self.maxRawDisplayBytes)
            pendingLine += prefixed
            if let lastNewline = pendingLine.lastIndex(of: "\n") {
                let splitEnd = pendingLine.index(after: lastNewline)
                let complete = String(pendingLine[..<splitEnd])
                pendingLine = String(pendingLine[splitEnd...])
                chunkToFlush = complete
            } else if pendingLine.utf8.count >= Self.maxPendingLineBytes {
                let redactedPending = secrets.isEmpty ? pendingLine : SecretMasker.redact(pendingLine, secrets: secrets)
                let overlapBytes = max((secrets.map(\.utf8.count).max() ?? 1) - 1, 128)
                let retained = Self.boundedUTF8Suffix(redactedPending, maxBytes: overlapBytes)
                let flushCount = redactedPending.count - retained.count
                if flushCount > 0 {
                    let flushEnd = redactedPending.index(redactedPending.startIndex, offsetBy: flushCount)
                    chunkToFlush = String(redactedPending[..<flushEnd])
                    pendingLine = retained
                } else {
                    pendingLine = redactedPending
                    chunkToFlush = nil
                }
            } else {
                chunkToFlush = nil
            }
            lock.unlock()

            if let chunkToFlush {
                flushChunk(chunkToFlush)
            }
        }

        private func flushChunk(_ rawChunk: String) {
            let sanitized = ShellTextSanitizer.sanitize(rawChunk, masking: secrets, foldCarriageReturns: false)
            guard !sanitized.isEmpty else { return }

            let data = Data(sanitized.utf8)
            lock.lock()
            sanitizedTail = Self.boundedUTF8Suffix(sanitizedTail + sanitized, maxBytes: Self.maxTailBytes)
            if !closed, let handle {
                queue.async { [weak self] in
                    guard let self, !self.handleClosed else { return }
                    self.writeBoundedOnQueue(data, handle: handle)
                }
            }
            lock.unlock()
        }

        private func writeBoundedOnQueue(_ data: Data, handle: FileHandle) {
            guard writtenBytes < Self.maxLogFileBytes else { return }
            let remaining = Self.maxLogFileBytes - writtenBytes
            if data.count <= remaining {
                _ = try? handle.write(contentsOf: data)
                writtenBytes += data.count
            } else {
                if remaining > 0 {
                    let slice = Self.validUTF8Prefix(data, maxBytes: remaining)
                    if !slice.isEmpty {
                        _ = try? handle.write(contentsOf: slice)
                    }
                }
                let notice = Data("\n[log file truncated at 10 MB; tail continues in memory]\n".utf8)
                _ = try? handle.write(contentsOf: notice)
                writtenBytes = Self.maxLogFileBytes
                lock.lock()
                diskTruncated = true
                lock.unlock()
            }
        }

        func currentRawDisplay() -> String {
            lock.lock()
            defer { lock.unlock() }
            return rawDisplay
        }

        func currentSanitizedTail(maxBytes: Int = 4_096) -> String {
            lock.lock()
            let combined = combinedSanitizedTailLocked()
            lock.unlock()
            return Self.boundedUTF8Suffix(combined, maxBytes: maxBytes)
        }

        private func combinedSanitizedTailLocked() -> String {
            let pendingSanitized = pendingLine.isEmpty
                ? ""
                : ShellTextSanitizer.sanitize(pendingLine, masking: secrets, foldCarriageReturns: false)
            let combined = sanitizedTail + pendingSanitized
            guard !combined.isEmpty else { return "" }
            return SecretMasker.redact(combined, secrets: secrets)
        }

        func readTailLines(limit: Int, maxBytes: Int = 16_384) -> String {
            let diskSource: String? = queue.sync {
                lock.lock()
                let isTruncated = diskTruncated
                let path = logPath
                lock.unlock()
                guard !isTruncated, !path.isEmpty,
                      let reader = FileHandle(forReadingAtPath: path) else {
                    return nil
                }
                defer { try? reader.close() }
                guard let endOffset = try? reader.seekToEnd(), endOffset > 0 else { return nil }
                let startOffset = endOffset > UInt64(Self.tailDiskReadBytes)
                    ? endOffset - UInt64(Self.tailDiskReadBytes)
                    : 0
                do {
                    try reader.seek(toOffset: startOffset)
                    let tailData = try reader.readToEnd() ?? Data()
                    guard !tailData.isEmpty else { return nil }
                    var slice = tailData
                    if startOffset > 0, let newlineIdx = slice.firstIndex(of: 0x0A) {
                        slice = slice[slice.index(after: newlineIdx)...]
                    }
                    return String(decoding: slice, as: UTF8.self)
                } catch {
                    return nil
                }
            }

            let source: String
            lock.lock()
            if let diskSource, !diskSource.isEmpty {
                let pendingSanitized = pendingLine.isEmpty
                    ? ""
                    : ShellTextSanitizer.sanitize(pendingLine, masking: secrets, foldCarriageReturns: false)
                source = SecretMasker.redact(diskSource + pendingSanitized, secrets: secrets)
            } else {
                source = combinedSanitizedTailLocked()
            }
            lock.unlock()

            guard !source.isEmpty else { return "" }
            let lines = source.split(separator: "\n", omittingEmptySubsequences: false)
            let sliced = lines.suffix(limit).joined(separator: "\n")
            return Self.boundedUTF8Suffix(sliced, maxBytes: maxBytes)
        }

        func close() {
            lock.lock()
            if closed {
                lock.unlock()
                return
            }
            closed = true
            let finalSanitized: String?
            if !pendingLine.isEmpty {
                let sanitized = ShellTextSanitizer.sanitize(pendingLine, masking: secrets, foldCarriageReturns: false)
                pendingLine = ""
                if !sanitized.isEmpty {
                    sanitizedTail = SecretMasker.redact(
                        Self.boundedUTF8Suffix(sanitizedTail + sanitized, maxBytes: Self.maxTailBytes),
                        secrets: secrets
                    )
                    finalSanitized = sanitized
                } else {
                    finalSanitized = nil
                }
            } else {
                finalSanitized = nil
            }
            let finalData = finalSanitized.map { Data($0.utf8) }
            queue.async { [weak self] in
                guard let self else { return }
                if let handle = self.handle, !self.handleClosed {
                    if let finalData, !finalData.isEmpty {
                        self.writeBoundedOnQueue(finalData, handle: handle)
                    }
                    try? handle.close()
                    self.handleClosed = true
                }
            }
            lock.unlock()
        }

        private static func validUTF8Prefix(_ data: Data, maxBytes: Int) -> Data {
            guard data.count > maxBytes else { return data }
            var cutoff = maxBytes
            while cutoff > 0 && (data[cutoff] & 0b1100_0000) == 0b1000_0000 {
                cutoff -= 1
            }
            return data.prefix(cutoff)
        }

        private static func boundedUTF8Suffix(_ text: String, maxBytes: Int) -> String {
            guard text.utf8.count > maxBytes else { return text }
            var start = text.endIndex
            var bytes = 0
            while start > text.startIndex {
                let prev = text.index(before: start)
                let charBytes = text[prev].utf8.count
                if bytes + charBytes > maxBytes { break }
                bytes += charBytes
                start = prev
            }
            return String(text[start...])
        }
    }

    @MainActor
    private final class Entry {
        let id: String
        let conversationID: UUID
        let displayCommand: String
        let logURL: URL?
        let logSink: LogSink
        let startedAt: Date
        var handle: ShellBackgroundHandle?
        var pid: Int32 = 0
        var status: TaskStatus = .running
        var exitCode: Int32?
        var durationMilliseconds: Int?
        var promotedToBackground = false
        var explicitlyStopped = false
        var activeWaitCount = 0
        var consumedByWait = false
        var steeredNoticeMessageID: UUID?
        var completionWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]

        init(id: String, conversationID: UUID, displayCommand: String, logURL: URL?, secrets: [String]) {
            self.id = id
            self.conversationID = conversationID
            self.displayCommand = displayCommand
            self.logURL = logURL
            self.logSink = LogSink(logURL: logURL, secrets: secrets)
            self.startedAt = Date()
        }

        var snapshot: TaskSnapshot {
            TaskSnapshot(
                taskID: id,
                conversationID: conversationID,
                command: displayCommand,
                status: status,
                pid: pid,
                logPath: logURL?.path ?? "",
                startedAt: startedAt,
                durationMilliseconds: durationMilliseconds,
                exitCode: exitCode
            )
        }
    }

    var fastFailWindowSeconds: TimeInterval = 3.0
    var maxCompletedPerConversation = 20
    static let defaultWaitSeconds: TimeInterval = 30
    static func clampedWait(_ seconds: TimeInterval?) -> TimeInterval { min(3600, max(10, seconds ?? defaultWaitSeconds)) }

    var isConversationActive: (@MainActor (UUID) -> Bool)?
    var steer: (@MainActor (UUID, ChatMessage) -> Bool)?
    var deliverNotice: (@MainActor (UUID, ChatMessage, ConversationModelSource) -> Bool)?
    var modelSourceForConversation: (@MainActor (UUID) -> ConversationModelSource?)?

    private var entries: [String: Entry] = [:]
    private var quietConversations: Set<UUID> = []

    init() {}

    func launch(
        conversationID: UUID,
        request: ShellExecutionRequest,
        displayCommand: String,
        secrets: [String],
        shellRunner: ShellRunner,
        logDirectory: URL
    ) async throws -> LaunchOutcome {
        try Task.checkCancellation()
        let taskID = "bg-\(String(UUID().uuidString.prefix(8)).lowercased())"
        let logURL = prepareLogURL(directory: logDirectory, taskID: taskID)
        let entry = Entry(id: taskID, conversationID: conversationID, displayCommand: displayCommand, logURL: logURL, secrets: secrets)
        entries[taskID] = entry

        @MainActor final class FastFailWaitState {
            var waiter: CheckedContinuation<Void, Never>?
            var resolved = false
            var observedResult: ShellExecutionResult?
            var timerTask: Task<Void, Never>?

            func resolveIfNeeded() {
                guard !resolved else { return }
                resolved = true
                timerTask?.cancel()
                waiter?.resume()
                waiter = nil
            }
        }

        let waitState = FastFailWaitState()
        let logSink = entry.logSink

        let handle: ShellBackgroundHandle
        do {
            handle = try shellRunner.launchBackground(
                request,
                onEvent: { event in
                    if case .output(let stream, _, _, let text) = event {
                        logSink.append(stream: stream, text: text)
                    }
                },
                onTerminationObserved: { [weak self] result in
                    Task { @MainActor [weak self] in
                        waitState.observedResult = result
                        if let self, let currentEntry = self.entries[taskID] {
                            self.handleCompletion(entry: currentEntry, result: result)
                        }
                        waitState.resolveIfNeeded()
                    }
                }
            )
        } catch {
            entry.logSink.close()
            if let logURL { try? FileManager.default.removeItem(at: logURL) }
            entries.removeValue(forKey: taskID)
            throw error
        }

        entry.handle = handle
        entry.pid = handle.pid

        if waitState.observedResult == nil && fastFailWindowSeconds > 0 {
            let window = fastFailWindowSeconds
            await withTaskCancellationHandler {
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    if waitState.observedResult != nil || waitState.resolved {
                        continuation.resume()
                        return
                    }
                    waitState.waiter = continuation
                    waitState.timerTask = Task { @MainActor in
                        try? await Task.sleep(for: .seconds(window))
                        waitState.resolveIfNeeded()
                    }
                }
            } onCancel: {
                handle.stop()
                Task { @MainActor in
                    waitState.resolveIfNeeded()
                }
            }
        }

        if Task.isCancelled {
            entry.explicitlyStopped = true
            handle.stop()
            entry.logSink.close()
            if let logURL { try? FileManager.default.removeItem(at: logURL) }
            entries.removeValue(forKey: taskID)
            throw CancellationError()
        }

        if let finished = waitState.observedResult {
            let rawDisplay = entry.logSink.currentRawDisplay()
            entry.logSink.close()
            if let logURL { try? FileManager.default.removeItem(at: logURL) }
            entries.removeValue(forKey: taskID)
            return .finishedImmediately(result: finished, rawDisplayOutput: rawDisplay)
        }

        entry.promotedToBackground = true
        pruneHistory(for: conversationID)
        let initial = ShellTextSanitizer.sanitize(entry.logSink.currentRawDisplay(), masking: secrets)
        return .runningInBackground(LaunchSnapshot(
            taskID: taskID,
            pid: entry.pid,
            logPath: entry.logURL?.path ?? "",
            initialOutput: initial
        ))
    }

    func list(conversationID: UUID) -> [TaskSnapshot] {
        entries.values
            .filter { $0.conversationID == conversationID && $0.promotedToBackground }
            .sorted {
                if ($0.status == .running) != ($1.status == .running) {
                    return $0.status == .running
                }
                return $0.startedAt > $1.startedAt
            }
            .map(\.snapshot)
    }

    func tail(conversationID: UUID, taskID: String, lines: Int) throws -> (snapshot: TaskSnapshot, output: String) {
        guard let entry = entries[taskID],
              entry.conversationID == conversationID,
              entry.promotedToBackground else {
            throw RegistryError.taskNotFound(taskID)
        }
        let clampedLines = min(max(lines, 1), 500)
        return (entry.snapshot, entry.logSink.readTailLines(limit: clampedLines))
    }

    func wait(
        conversationID: UUID,
        taskID: String,
        timeoutSeconds: TimeInterval,
        lines: Int = 80
    ) async throws -> (snapshot: TaskSnapshot, output: String, timedOutWaiting: Bool) {
        guard let entry = entries[taskID],
              entry.conversationID == conversationID,
              entry.promotedToBackground else {
            throw RegistryError.taskNotFound(taskID)
        }
        let clampedLines = min(max(lines, 1), 500)
        if entry.status != .running {
            entry.consumedByWait = true
            return (entry.snapshot, entry.logSink.readTailLines(limit: clampedLines), false)
        }

        try Task.checkCancellation()
        entry.activeWaitCount += 1
        defer { entry.activeWaitCount = max(0, entry.activeWaitCount - 1) }

        let waiterID = UUID()
        let boundedTimeout = max(0.05, timeoutSeconds)
        let timer = Task { @MainActor in
            try? await Task.sleep(for: .seconds(boundedTimeout))
            entry.completionWaiters.removeValue(forKey: waiterID)?.resume()
        }
        defer {
            timer.cancel()
            entry.completionWaiters.removeValue(forKey: waiterID)?.resume()
        }

        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                if entry.status != .running {
                    continuation.resume()
                } else {
                    entry.completionWaiters[waiterID] = continuation
                }
            }
        } onCancel: {
            Task { @MainActor in
                entry.completionWaiters.removeValue(forKey: waiterID)?.resume()
            }
        }

        try Task.checkCancellation()
        let stillRunning = (entry.status == .running)
        if !stillRunning {
            entry.consumedByWait = true
        }
        return (entry.snapshot, entry.logSink.readTailLines(limit: clampedLines), stillRunning)
    }

    func takeSupersededNoticeMessageID(conversationID: UUID, taskID: String) -> UUID? {
        guard let entry = entries[taskID],
              entry.conversationID == conversationID,
              entry.consumedByWait,
              let messageID = entry.steeredNoticeMessageID else { return nil }
        entry.steeredNoticeMessageID = nil
        return messageID
    }

    func stop(conversationID: UUID, taskID: String) throws -> TaskSnapshot {
        guard let entry = entries[taskID],
              entry.conversationID == conversationID,
              entry.promotedToBackground else {
            throw RegistryError.taskNotFound(taskID)
        }
        if entry.status == .running {
            entry.explicitlyStopped = true
            entry.status = .stopped
            entry.handle?.stop()
            resumeWaiters(for: entry)
        }
        return entry.snapshot
    }

    private func resumeWaiters(for entry: Entry) {
        let waiters = Array(entry.completionWaiters.values)
        entry.completionWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
    }

    func userRunStarted(conversationID: UUID) {
        quietConversations.remove(conversationID)
    }

    /// Marks the conversation quiet if the foreground run ended non-completed (Stop/Failed/Interrupted),
    /// preventing background exits from waking up a stopped conversation while leaving running processes intact.
    func runFinished(conversationID: UUID, completed: Bool) {
        if !completed {
            quietConversations.insert(conversationID)
        }
    }

    func stopAll(for conversationID: UUID) {
        quietConversations.remove(conversationID)
        let matching = entries.values.filter { $0.conversationID == conversationID }
        for entry in matching {
            if entry.status == .running {
                entry.explicitlyStopped = true
                entry.status = .stopped
                entry.handle?.stop()
                resumeWaiters(for: entry)
            }
            entry.logSink.close()
            entries.removeValue(forKey: entry.id)
        }
    }

    func stopAll() {
        quietConversations.removeAll()
        let allEntries = Array(entries.values)
        for entry in allEntries {
            if entry.status == .running {
                entry.explicitlyStopped = true
                entry.status = .stopped
                entry.handle?.stop()
                resumeWaiters(for: entry)
            }
            entry.logSink.close()
        }
        entries.removeAll()
    }

    private func handleCompletion(entry: Entry, result: ShellExecutionResult) {
        entry.logSink.close()
        guard entry.promotedToBackground else { return }

        if entry.explicitlyStopped || result.cancelled {
            entry.status = .stopped
        } else if result.timedOut {
            entry.status = .timedOut
        } else if result.exitCode == 0 {
            entry.status = .completed
        } else {
            entry.status = .failed
        }
        entry.exitCode = result.exitCode
        entry.durationMilliseconds = result.durationMilliseconds
        pruneHistory(for: entry.conversationID)
        let hasActiveWaiter = entry.activeWaitCount > 0
        if hasActiveWaiter {
            entry.consumedByWait = true
        }
        resumeWaiters(for: entry)

        guard !hasActiveWaiter, !entry.consumedByWait else { return }
        guard !entry.explicitlyStopped else { return }
        guard !quietConversations.contains(entry.conversationID) else { return }

        let noticeText = buildCompletionNotice(for: entry, result: result)
        let message = ChatMessage.systemNotice(noticeText)
        if isConversationActive?(entry.conversationID) == true {
            if steer?(entry.conversationID, message) == true {
                entry.steeredNoticeMessageID = message.id
            }
        } else if let source = modelSourceForConversation?(entry.conversationID) {
            _ = deliverNotice?(entry.conversationID, message, source)
        }
    }

    private func buildCompletionNotice(for entry: Entry, result: ShellExecutionResult) -> String {
        let statusWord = entry.status.rawValue
        let exitString = result.exitCode.map(String.init) ?? "none"
        let tail = entry.logSink.currentSanitizedTail(maxBytes: 4_096).trimmingCharacters(in: .whitespacesAndNewlines)
        var lines: [String] = [
            "\(ChatMessage.backgroundShellNoticePrefix) Background shell task \(entry.id) \(statusWord) (exit_code: \(exitString), duration_ms: \(result.durationMilliseconds)). This is a delivery from the system, not a new request from the user.",
            "Command: \(entry.displayCommand)"
        ]
        if let logPath = entry.logURL?.path, !logPath.isEmpty {
            lines.append("Log: \(logPath)")
        }
        if tail.isEmpty {
            lines.append("Output tail: (empty)")
        } else {
            lines.append("Output tail:\n```\n\(tail)\n```")
        }
        return lines.joined(separator: "\n")
    }

    private func prepareLogURL(directory: URL, taskID: String) -> URL? {
        do {
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            return directory.appendingPathComponent("limare-bg-\(taskID).log")
        } catch {
            return nil
        }
    }

    private func pruneHistory(for conversationID: UUID) {
        let completed = entries.values
            .filter { $0.conversationID == conversationID && $0.promotedToBackground && $0.status != .running }
            .sorted { $0.startedAt < $1.startedAt }
        let overflow = completed.count - maxCompletedPerConversation
        guard overflow > 0 else { return }
        for old in completed.prefix(overflow) {
            old.logSink.close()
            entries.removeValue(forKey: old.id)
        }
    }
}
