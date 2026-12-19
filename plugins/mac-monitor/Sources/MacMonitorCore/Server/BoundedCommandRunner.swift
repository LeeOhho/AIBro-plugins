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

        guard timeoutSeconds.isFinite, timeoutSeconds > 0 else { return nil }
        let deadline = DispatchTime.now() + timeoutSeconds
        let exited = DispatchSemaphore(value: 0)
        proc.terminationHandler = { _ in exited.signal() }
        do { try proc.run() } catch { return nil }
        try? outPipe.fileHandleForWriting.close()
        try? errPipe?.fileHandleForWriting.close()
        defer {
            cancellation?.unregister(proc)
            if proc.isRunning {
                proc.terminate()
                if exited.wait(timeout: .now() + 0.25) == .timedOut, proc.isRunning {
                    _ = Darwin.kill(proc.processIdentifier, SIGKILL)
                }
            }
        }
        guard cancellation?.register(proc) != false else { return nil }

        // A grandchild can keep either writer open after its parent exits. Apply the
        // deadline to both streams and process exit, including cancellation.
        var streams = [outPipe.fileHandleForReading]
        if let errPipe { streams.append(errPipe.fileHandleForReading) }
        defer { for stream in streams { try? stream.close() } }
        var descriptors = streams.map { pollfd(fd: $0.fileDescriptor, events: Int16(POLLIN), revents: 0) }
        var data = [Data(), Data()]
        let limits = [maxOutputBytes, maxStderrBytes]
        var bytes = [UInt8](repeating: 0, count: 32_768)
        let timeout = CommandResult(exitCode: -1, stdout: Data(), stderr: Data(), timedOut: true)
        while descriptors.contains(where: { $0.fd >= 0 }) {
            guard cancellation?.isCancelled != true else { return nil }
            let now = DispatchTime.now()
            guard now < deadline else { return timeout }
            let ms = Int32(min(100, (deadline.uptimeNanoseconds - now.uptimeNanoseconds) / 1_000_000 + 1))
            let count = nfds_t(descriptors.count)
            let ready = poll(&descriptors, count, ms)
            if ready == 0 || (ready < 0 && errno == EINTR) { continue }
            guard ready > 0 else { return nil }
            for i in descriptors.indices where descriptors[i].revents != 0 {
                let n = Darwin.read(descriptors[i].fd, &bytes, bytes.count)
                if n < 0, errno == EINTR { continue }
                guard n >= 0, n <= limits[i] - data[i].count else { return nil }
                if n == 0 { descriptors[i].fd = -1 } else { data[i].append(contentsOf: bytes.prefix(n)) }
            }
        }
        guard exited.wait(timeout: deadline) == .success else { return timeout }
        guard cancellation?.isCancelled != true else { return nil }
        return CommandResult(exitCode: proc.terminationStatus, stdout: data[0], stderr: data[1], timedOut: false)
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
