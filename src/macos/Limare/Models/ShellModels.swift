import Foundation

enum ShellExecutionBoundary: Sendable {
    case primaryInteractive
}

struct ShellExecutionRequest: Sendable {
    let command: String
    let cwd: URL
    let environment: [String: String]
    let timeoutSeconds: TimeInterval
    let boundary: ShellExecutionBoundary
    /// Runs outside the sandbox (Full access, or an approved escalation); Limare's reserved
    /// paths stay closed either way.
    let unconfined: Bool
    /// The folder the sandbox lets the command write (with temp): the workspace, as Codex's
    /// writable root is the session's working directory, not each command's `cwd`.
    let writableRoot: URL

    init(
        command: String,
        cwd: URL,
        environment: [String: String] = [:],
        timeoutSeconds: TimeInterval = 120,
        boundary: ShellExecutionBoundary = .primaryInteractive,
        unconfined: Bool = false,
        writableRoot: URL? = nil
    ) {
        self.command = command
        self.cwd = cwd
        self.environment = environment
        self.timeoutSeconds = timeoutSeconds
        self.boundary = boundary
        self.unconfined = unconfined
        self.writableRoot = writableRoot ?? cwd
    }
}

enum ShellOutputStream: String, Codable, Sendable {
    case stdout
    case stderr
}

struct ShellExecutionResult: Sendable {
    let stdout: String
    let stderr: String
    let stdoutOriginalByteCount: Int
    let stderrOriginalByteCount: Int
    let exitCode: Int32?
    let durationMilliseconds: Int
    let timedOut: Bool
    let cancelled: Bool
    let truncated: Bool
    var processID: Int32? = nil
    var processGroupID: Int32? = nil
    var processExitObserved: Bool = false
    /// Only the original process group is observed. Detached descendants and
    /// prior external effects are not represented as stopped/reverted.
    var originalProcessGroupAbsent: Bool? = nil
    var silentMillisecondsAtTimeout: Int? = nil
    var elapsedMillisecondsAtTimeout: Int? = nil
}

enum ShellStreamEvent: Sendable {
    case output(stream: ShellOutputStream, sequence: Int, elapsedMilliseconds: Int, text: String)
    case finished(ShellExecutionResult)
}

enum ShellRunnerError: LocalizedError {
    case emptyCommand
    case invalidWorkingDirectory(String)
    case spawnFailed(String)

    var errorDescription: String? {
        switch self {
        case .emptyCommand: "shell_execute requires a non-empty command."
        case .invalidWorkingDirectory(let path): "Shell working directory does not exist: \(path)"
        case .spawnFailed(let message): "Could not start shell: \(message)"
        }
    }
}

/// Shared terminal-control stripping and secret redaction for foreground and background shell output.
enum ShellTextSanitizer {
    static func sanitize(_ text: String, masking secrets: [String], foldCarriageReturns: Bool = true) -> String {
        let withoutControls = stripTerminalControls(text)
        let normalized = withoutControls.replacingOccurrences(of: "\r\n", with: "\n")
        let processed: String
        if foldCarriageReturns {
            processed = normalized
                .split(separator: "\n", omittingEmptySubsequences: false)
                .map { line in
                    line.split(separator: "\r", omittingEmptySubsequences: false).last.map(String.init) ?? ""
                }
                .joined(separator: "\n")
        } else {
            processed = normalized.replacingOccurrences(of: "\r", with: "\n")
        }
        return SecretMasker.redact(processed, secrets: secrets)
    }

    static func stripTerminalControls(_ text: String) -> String {
        let scalars = Array(text.unicodeScalars)
        var result: [UnicodeScalar] = []
        result.reserveCapacity(scalars.count)
        var index = 0
        while index < scalars.count {
            let value = scalars[index].value
            if value == 0x1B {
                guard index + 1 < scalars.count else { break }
                let introducer = scalars[index + 1].value
                if introducer == 0x5B {
                    index += 2
                    while index < scalars.count {
                        let candidate = scalars[index].value
                        index += 1
                        if (0x40...0x7E).contains(candidate) { break }
                    }
                    continue
                }
                if introducer == 0x5D {
                    index += 2
                    while index < scalars.count {
                        if scalars[index].value == 0x07 {
                            index += 1
                            break
                        }
                        if scalars[index].value == 0x1B,
                           index + 1 < scalars.count,
                           scalars[index + 1].value == 0x5C {
                            index += 2
                            break
                        }
                        index += 1
                    }
                    continue
                }
                index += 2
                continue
            }
            if value < 0x20, value != 0x09, value != 0x0A, value != 0x0D {
                index += 1
                continue
            }
            result.append(scalars[index])
            index += 1
        }
        return String(String.UnicodeScalarView(result))
    }
}
