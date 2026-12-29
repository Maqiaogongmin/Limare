@preconcurrency import Foundation
import Darwin

final class ShellBackgroundHandle: @unchecked Sendable {
    let pid: Int32
    private let execution: ShellExecution

    fileprivate init(pid: Int32, execution: ShellExecution) {
        self.pid = pid
        self.execution = execution
    }

    func stop() {
        execution.cancel()
    }
}

struct ShellRunner: Sendable {
    func stream(_ request: ShellExecutionRequest, onTerminationObserved: (@Sendable (ShellExecutionResult) -> Void)? = nil) -> AsyncThrowingStream<ShellStreamEvent, Error> {
        AsyncThrowingStream { continuation in
            let execution = ShellExecution(
                request: request,
                onEvent: { event in continuation.yield(event) },
                onFinishStream: { continuation.finish() },
                onTerminationObserved: onTerminationObserved
            )
            continuation.onTermination = { @Sendable reason in
                if case .cancelled = reason {
                    execution.cancel()
                }
            }
            do {
                _ = try execution.start()
            } catch {
                continuation.finish(throwing: error)
            }
        }
    }

    /// Launches a process detached from any caller `Task` stream cancellation, returning a control
    /// handle immediately after `process.run()` succeeds.
    func launchBackground(
        _ request: ShellExecutionRequest,
        onEvent: @escaping @Sendable (ShellStreamEvent) -> Void,
        onTerminationObserved: (@Sendable (ShellExecutionResult) -> Void)? = nil
    ) throws -> ShellBackgroundHandle {
        let execution = ShellExecution(
            request: request,
            onEvent: onEvent,
            onFinishStream: nil,
            onTerminationObserved: onTerminationObserved
        )
        let pid = try execution.start()
        return ShellBackgroundHandle(pid: pid, execution: execution)
    }
}

private final class ShellExecution: @unchecked Sendable {
    private let onTerminationObserved: (@Sendable (ShellExecutionResult) -> Void)?
    private let request: ShellExecutionRequest
    private let onEvent: @Sendable (ShellStreamEvent) -> Void
    private let onFinishStream: (@Sendable () -> Void)?
    private let lock = NSLock()
    private let process = Process()
    private let stdoutPipe = Pipe()
    private let stderrPipe = Pipe()
    private var stdoutDecoder = IncrementalUTF8Decoder()
    private var stderrDecoder = IncrementalUTF8Decoder()
    private var stdoutBuffer = BoundedTextBuffer()
    private var stderrBuffer = BoundedTextBuffer()
    private var sequence = 0
    private var startedAt = ContinuousClock.now
    private var lastOutputAt: ContinuousClock.Instant?
    private var silentMillisecondsAtTimeout: Int?
    private var elapsedMillisecondsAtTimeout: Int?
    private var stdoutEnded = false
    private var stderrEnded = false
    private var processEnded = false
    private var didFinish = false
    private var timedOut = false
    private var cancelled = false
    private var processLaunched = false
    private var processPID: pid_t = 0
    private var ownsProcessGroup = false

    init(
        request: ShellExecutionRequest,
        onEvent: @escaping @Sendable (ShellStreamEvent) -> Void,
        onFinishStream: (@Sendable () -> Void)?,
        onTerminationObserved: (@Sendable (ShellExecutionResult) -> Void)?
    ) {
        self.onTerminationObserved = onTerminationObserved
        self.request = request
        self.onEvent = onEvent
        self.onFinishStream = onFinishStream
    }

    @discardableResult
    func start() throws -> pid_t {
        lock.lock()
        if cancelled {
            didFinish = true
            lock.unlock()
            throw CancellationError()
        }
        lock.unlock()

        guard !request.command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            lock.lock()
            didFinish = true
            lock.unlock()
            throw ShellRunnerError.emptyCommand
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: request.cwd.path, isDirectory: &isDirectory),
              isDirectory.boolValue else {
            lock.lock()
            didFinish = true
            lock.unlock()
            throw ShellRunnerError.invalidWorkingDirectory(request.cwd.path)
        }

        switch request.boundary {
        case .primaryInteractive:
            // Align zsh globbing with POSIX/Bash (nonomatch) so unmatched globs pass literally
            // instead of aborting commands like `rm -f *.tmp` or unquoted URLs/brackets.
            let shellArguments = ["-o", "nonomatch", "-c", request.command]
            if request.unconfined {
                // Full access or an approved escalation runs with no Seatbelt profile at all, as
                // Codex's danger-full-access and Claude Code's unsandboxed commands do. Any profile,
                // even one that only denies a few roots, makes the process sandboxed, and macOS then
                // refuses it a sandbox of its own: swift build, xcodebuild and sandbox-exec fail.
                process.executableURL = URL(fileURLWithPath: "/bin/zsh")
                process.arguments = shellArguments
            } else {
                let launch = try MCPExecutionPolicy.launch(executable: "/bin/zsh", arguments: shellArguments, workspace: request.writableRoot)
                process.executableURL = launch.0
                process.arguments = launch.1
            }
            let allowed: Set<String> = ["PATH", "HOME", "USER", "LOGNAME", "SHELL", "LANG", "TMPDIR"]
            var environment = ProcessInfo.processInfo.environment.filter { allowed.contains($0.key) || $0.key.hasPrefix("LC_") }
            request.environment.forEach { environment[$0.key] = $0.value }
            process.environment = environment
        }

        process.currentDirectoryURL = request.cwd
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        stdoutPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            self?.consume(handle.availableData, stream: .stdout)
        }
        stderrPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            self?.consume(handle.availableData, stream: .stderr)
        }
        process.terminationHandler = { [weak self] _ in
            self?.markProcessEnded()
        }

        startedAt = .now
        do {
            try process.run()
        } catch {
            stdoutPipe.fileHandleForReading.readabilityHandler = nil
            stderrPipe.fileHandleForReading.readabilityHandler = nil
            lock.lock()
            didFinish = true
            lock.unlock()
            throw ShellRunnerError.spawnFailed(error.localizedDescription)
        }

        let pid = process.processIdentifier
        guard pid > 0 else {
            stdoutPipe.fileHandleForReading.readabilityHandler = nil
            stderrPipe.fileHandleForReading.readabilityHandler = nil
            lock.lock()
            didFinish = true
            lock.unlock()
            throw ShellRunnerError.spawnFailed("Process spawned with invalid PID: \(pid)")
        }

        lock.lock()
        processLaunched = true
        processPID = pid
        ownsProcessGroup = setpgid(pid, pid) == 0 || getpgid(pid) == pid
        let shouldStop = cancelled || timedOut
        lock.unlock()

        if shouldStop {
            stopProcess(cancelled: false, timedOut: false)
            return pid
        }

        if request.timeoutSeconds > 0 {
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + request.timeoutSeconds) { [weak self] in
                self?.timeout()
            }
        }
        return pid
    }

    func cancel() {
        stopProcess(cancelled: true, timedOut: false)
    }

    private func timeout() {
        stopProcess(cancelled: false, timedOut: true)
    }

    private func stopProcess(cancelled: Bool, timedOut: Bool) {
        lock.lock()
        guard !didFinish else {
            lock.unlock()
            return
        }
        self.cancelled = self.cancelled || cancelled
        self.timedOut = self.timedOut || timedOut
        if timedOut, silentMillisecondsAtTimeout == nil {
            let now = ContinuousClock.now
            silentMillisecondsAtTimeout = elapsedMilliseconds((lastOutputAt ?? startedAt).duration(to: now))
            elapsedMillisecondsAtTimeout = elapsedMilliseconds(startedAt.duration(to: now))
        }
        guard processLaunched, processPID > 0,
              ownsProcessGroup || (!processEnded && !didFinish) else {
            lock.unlock()
            return
        }
        let pid = processPID
        let useGroup = ownsProcessGroup
        lock.unlock()

        send(signal: SIGINT, pid: pid, processGroup: useGroup)
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.5) { [weak self] in
            self?.escalate(signal: SIGTERM)
        }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1.0) { [weak self] in
            self?.escalate(signal: SIGKILL)
        }
    }

    private func escalate(signal: Int32) {
        lock.lock()
        // The shell may exit on SIGINT while a background descendant ignores it.
        // Continue escalation for the owned group until it is actually absent.
        guard processLaunched, processPID > 0,
              ownsProcessGroup || (!processEnded && !didFinish) else {
            lock.unlock()
            return
        }
        let pid = processPID
        let useGroup = ownsProcessGroup
        lock.unlock()
        if useGroup, Darwin.kill(-pid, 0) == -1, errno == ESRCH { return }
        send(signal: signal, pid: pid, processGroup: useGroup)
    }

    private func send(signal: Int32, pid: Int32, processGroup: Bool) {
        guard pid > 0 else { return }
        Darwin.kill(processGroup ? -pid : pid, signal)
    }

    private func consume(_ data: Data, stream: ShellOutputStream) {
        lock.lock()
        if data.isEmpty {
            let finalText: String
            switch stream {
            case .stdout:
                finalText = stdoutDecoder.finish()
                stdoutBuffer.append(finalText)
                stdoutEnded = true
            case .stderr:
                finalText = stderrDecoder.finish()
                stderrBuffer.append(finalText)
                stderrEnded = true
            }
            let event = makeOutputEvent(stream: stream, text: finalText)
            let result = makeResultIfReady()
            lock.unlock()
            if let event { onEvent(event) }
            finishIfReady(result)
            return
        }

        let text: String
        lastOutputAt = .now
        switch stream {
        case .stdout:
            text = stdoutDecoder.append(data)
            stdoutBuffer.append(text)
        case .stderr:
            text = stderrDecoder.append(data)
            stderrBuffer.append(text)
        }
        let event = makeOutputEvent(stream: stream, text: text)
        lock.unlock()
        if let event { onEvent(event) }
    }

    private func markProcessEnded() {
        lock.lock()
        processEnded = true
        let result = makeResultIfReady()
        lock.unlock()
        guard result == nil else {
            finishIfReady(result)
            return
        }
        // The pipes normally close when the command exits. A descendant that inherited them
        // keeps them open, and the group kill misses one that left the process group (any
        // helper launched through Foundation's Process gets a group of its own), so waiting
        // for EOF could wait forever. Like Codex's IO drain timeout, give the pipes a short
        // grace and then report what was read.
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + Self.outputDrainGraceSeconds) { [weak self] in
            self?.abandonOpenOutput()
        }
    }

    private static let outputDrainGraceSeconds: TimeInterval = 2

    private func abandonOpenOutput() {
        lock.lock()
        guard !didFinish else {
            lock.unlock()
            return
        }
        if !stdoutEnded {
            stdoutBuffer.append(stdoutDecoder.finish())
            stdoutEnded = true
        }
        if !stderrEnded {
            stderrBuffer.append(stderrDecoder.finish())
            stderrEnded = true
        }
        let result = makeResultIfReady()
        lock.unlock()
        finishIfReady(result)
        try? stdoutPipe.fileHandleForReading.close()
        try? stderrPipe.fileHandleForReading.close()
    }

    private func makeOutputEvent(stream: ShellOutputStream, text: String) -> ShellStreamEvent? {
        guard !text.isEmpty else { return nil }
        sequence += 1
        return .output(
            stream: stream,
            sequence: sequence,
            elapsedMilliseconds: elapsedMilliseconds(),
            text: text
        )
    }

    private func makeResultIfReady() -> ShellExecutionResult? {
        guard processEnded, stdoutEnded, stderrEnded, !didFinish else { return nil }
        didFinish = true
        let elapsed = startedAt.duration(to: .now)
        return ShellExecutionResult(
            stdout: stdoutBuffer.text,
            stderr: stderrBuffer.text,
            stdoutOriginalByteCount: stdoutBuffer.originalByteCount,
            stderrOriginalByteCount: stderrBuffer.originalByteCount,
            exitCode: process.terminationStatus,
            durationMilliseconds: elapsedMilliseconds(elapsed),
            timedOut: timedOut,
            cancelled: cancelled,
            truncated: stdoutBuffer.truncated || stderrBuffer.truncated,
            processID: processPID > 0 ? processPID : nil,
            processGroupID: ownsProcessGroup ? processPID : nil,
            processExitObserved: processEnded,
            originalProcessGroupAbsent: ownsProcessGroup
                ? (Darwin.kill(-processPID, 0) == -1 && errno == ESRCH) : nil,
            silentMillisecondsAtTimeout: silentMillisecondsAtTimeout,
            elapsedMillisecondsAtTimeout: elapsedMillisecondsAtTimeout
        )
    }

    private func elapsedMilliseconds() -> Int {
        elapsedMilliseconds(startedAt.duration(to: .now))
    }

    private func elapsedMilliseconds(_ duration: Duration) -> Int {
        Int(duration.components.seconds * 1_000)
            + Int(duration.components.attoseconds / 1_000_000_000_000_000)
    }

    private func finishIfReady(_ result: ShellExecutionResult?) {
        guard let result else { return }
        stdoutPipe.fileHandleForReading.readabilityHandler = nil
        stderrPipe.fileHandleForReading.readabilityHandler = nil
        onTerminationObserved?(result)
        onEvent(.finished(result))
        onFinishStream?()
    }
}

private struct IncrementalUTF8Decoder {
    private var pending = Data()

    mutating func append(_ data: Data) -> String {
        pending.append(data)
        let count = completePrefixCount(in: pending)
        guard count > 0 else { return "" }
        let prefix = pending.prefix(count)
        pending.removeFirst(count)
        return String(decoding: prefix, as: UTF8.self)
    }

    mutating func finish() -> String {
        defer { pending.removeAll(keepingCapacity: false) }
        return String(decoding: pending, as: UTF8.self)
    }

    private func completePrefixCount(in data: Data) -> Int {
        let bytes = Array(data)
        var index = 0
        while index < bytes.count {
            let first = bytes[index]
            let expected: Int
            switch first {
            case 0x00...0x7F: expected = 1
            case 0xC2...0xDF: expected = 2
            case 0xE0...0xEF: expected = 3
            case 0xF0...0xF4: expected = 4
            default: expected = 1
            }
            if index + expected > bytes.count { return index }
            if expected > 1 {
                let continuationBytes = bytes[(index + 1)..<(index + expected)]
                if continuationBytes.contains(where: { $0 & 0xC0 != 0x80 }) {
                    index += 1
                    continue
                }
            }
            index += expected
        }
        return index
    }
}

private struct BoundedTextBuffer {
    private static let maximumBytes = 1_048_576
    private static let halfBytes = maximumBytes / 2
    private var head = Data()
    private var tail = Data()
    private(set) var truncated = false
    private(set) var originalByteCount = 0

    mutating func append(_ text: String) {
        guard !text.isEmpty else { return }
        var incoming = Data(text.utf8)
        originalByteCount += incoming.count
        if !truncated, head.count + incoming.count <= Self.maximumBytes {
            head.append(incoming)
            return
        }
        if !truncated {
            let combined = head + incoming
            head = combined.prefix(Self.halfBytes)
            tail = combined.suffix(Self.halfBytes)
            truncated = true
            return
        }
        incoming = tail + incoming
        tail = incoming.suffix(Self.halfBytes)
    }

    var text: String {
        if truncated {
            return String(decoding: head, as: UTF8.self)
                + "\n… output truncated; original \(originalByteCount) bytes …\n"
                + String(decoding: tail, as: UTF8.self)
        }
        return String(decoding: head, as: UTF8.self)
    }
}
