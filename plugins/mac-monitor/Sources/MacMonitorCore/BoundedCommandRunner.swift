import Darwin
import Foundation

/// Thread-safe cooperative cancellation token that immediately terminates any active child process.
public final class CommandCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var activeProcesses: [ObjectIdentifier: Process] = [:]

    public init() {}

    public var isCancelled: Bool {
        lock.withLock { cancelled }
    }

    public func reset() {
        lock.withLock { cancelled = false }
    }

    public func cancel() {
        let procs: [Process] = lock.withLock {
            cancelled = true
            let list = Array(activeProcesses.values)
            activeProcesses.removeAll()
            return list
        }
        for proc in procs where proc.isRunning {
            proc.terminate()
            let pid = proc.processIdentifier
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.25) {
                if proc.isRunning {
                    _ = Darwin.kill(pid, SIGKILL)
                }
            }
        }
    }

    fileprivate func register(_ proc: Process) -> Bool {
        lock.withLock {
            if cancelled { return false }
            activeProcesses[ObjectIdentifier(proc)] = proc
            return true
        }
    }

    fileprivate func unregister(_ proc: Process) {
        lock.withLock {
            _ = activeProcesses.removeValue(forKey: ObjectIdentifier(proc))
        }
    }
}

/// Runs a short-lived system command with:
/// - forced `LC_ALL=C` (prevents localized decimal comma formatting in `ps` etc.)
/// - bounded timeout with SIGTERM -> SIGKILL process termination
/// - optional cooperative `CommandCancellation`
/// - capped stdout & stderr buffers read concurrently to avoid pipe deadlocks or runaway memory use
public enum BoundedCommandRunner {
    private static let maxOutputBytes = 2 * 1_024 * 1_024
    private static let maxStderrBytes = 64 * 1_024

    public struct CommandResult: Sendable {
        public let exitCode: Int32
        public let stdout: Data
        public let stderr: Data
        public let timedOut: Bool

        public var stdoutText: String {
            String(decoding: stdout, as: UTF8.self)
        }

        public var stderrText: String {
            String(decoding: stderr, as: UTF8.self)
        }
    }

    public static func runWithResult(
        executable: String,
        arguments: [String],
        timeoutSeconds: Double = 2.0,
        extraEnvironment: [String: String] = [:],
        captureStderr: Bool = false,
        cancellation: CommandCancellation? = nil
    ) -> CommandResult? {
        if cancellation?.isCancelled == true {
            return nil
        }

        let proc = Process()
        let outPipe = Pipe()
        let errPipe: Pipe? = captureStderr ? Pipe() : nil
        proc.executableURL = URL(fileURLWithPath: executable)
        proc.arguments = arguments
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = outPipe
        proc.standardError = errPipe ?? FileHandle.nullDevice
        var env = cLocaleEnvironment()
        for (k, v) in extraEnvironment {
            env[k] = v
        }
        proc.environment = env

        do {
            try proc.run()
        } catch {
            return nil
        }

        if let cancellation {
            if !cancellation.register(proc) {
                if proc.isRunning { proc.terminate() }
                return nil
            }
        }
        defer { cancellation?.unregister(proc) }

        let lock = NSLock()
        var timedOut = false
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        timer.schedule(deadline: .now() + max(0.2, timeoutSeconds))
        timer.setEventHandler {
            lock.withLock { timedOut = true }
            if proc.isRunning {
                proc.terminate()
                let pid = proc.processIdentifier
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.25) {
                    if proc.isRunning {
                        _ = Darwin.kill(pid, SIGKILL)
                    }
                }
            }
        }
        timer.resume()

        // Drain stderr concurrently when captured so neither pipe buffer can block the child process.
        final class DataBox: @unchecked Sendable { var data = Data() }
        let errBox = DataBox()
        let errGroup = DispatchGroup()
        if let errPipe {
            errGroup.enter()
            DispatchQueue.global(qos: .utility).async {
                defer { errGroup.leave() }
                let handle = errPipe.fileHandleForReading
                var buf = Data()
                while true {
                    let chunk = handle.availableData
                    if chunk.isEmpty { break }
                    if buf.count < maxStderrBytes {
                        buf.append(chunk.prefix(maxStderrBytes - buf.count))
                    }
                }
                errBox.data = buf
            }
        }

        let readHandle = outPipe.fileHandleForReading
        var buffer = Data()
        while true {
            let chunk = readHandle.availableData
            if chunk.isEmpty { break }
            if buffer.count < maxOutputBytes {
                let remaining = maxOutputBytes - buffer.count
                buffer.append(chunk.prefix(remaining))
            }
        }
        proc.waitUntilExit()
        timer.cancel()
        errGroup.wait()

        let didTimeout = lock.withLock { timedOut }
        return CommandResult(
            exitCode: proc.terminationStatus,
            stdout: buffer,
            stderr: errBox.data,
            timedOut: didTimeout
        )
    }

    public static func run(
        executable: String,
        arguments: [String],
        timeoutSeconds: Double = 2.0,
        extraEnvironment: [String: String] = [:],
        cancellation: CommandCancellation? = nil
    ) -> Data? {
        guard let result = runWithResult(
            executable: executable,
            arguments: arguments,
            timeoutSeconds: timeoutSeconds,
            extraEnvironment: extraEnvironment,
            cancellation: cancellation
        ), !result.timedOut, result.exitCode == 0 else {
            return nil
        }
        return result.stdout
    }

    public static func runText(
        executable: String,
        arguments: [String],
        timeoutSeconds: Double = 2.0
    ) -> String? {
        guard let data = run(executable: executable, arguments: arguments, timeoutSeconds: timeoutSeconds) else {
            return nil
        }
        return String(decoding: data, as: UTF8.self)
    }

    /// Produces a minimal C-locale environment so numbers never emit localized decimal commas.
    public static func cLocaleEnvironment(base: [String: String] = ProcessInfo.processInfo.environment) -> [String: String] {
        var env: [String: String] = [:]
        for (key, value) in base {
            if key == "LC_ALL" || key == "LANG" || key.hasPrefix("LC_") {
                continue
            }
            env[key] = value
        }
        env["LC_ALL"] = "C"
        return env
    }
}
