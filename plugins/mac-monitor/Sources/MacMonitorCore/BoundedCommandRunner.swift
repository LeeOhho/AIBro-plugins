import Darwin
import Foundation

/// Runs a short-lived read-only system command with:
/// - forced `LC_ALL=C` (prevents localized decimal comma formatting in `ps` etc.)
/// - bounded timeout with SIGTERM -> SIGKILL process termination
/// - capped stdout buffer to avoid runaway memory use
public enum BoundedCommandRunner {
    private static let maxOutputBytes = 2 * 1_024 * 1_024

    public struct CommandResult: Sendable {
        public let exitCode: Int32
        public let stdout: Data
        public let timedOut: Bool

        public var stdoutText: String {
            String(decoding: stdout, as: UTF8.self)
        }
    }

    public static func runWithResult(
        executable: String,
        arguments: [String],
        timeoutSeconds: Double = 2.0,
        extraEnvironment: [String: String] = [:]
    ) -> CommandResult? {
        let proc = Process()
        let pipe = Pipe()
        proc.executableURL = URL(fileURLWithPath: executable)
        proc.arguments = arguments
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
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

        let readHandle = pipe.fileHandleForReading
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

        let didTimeout = lock.withLock { timedOut }
        return CommandResult(exitCode: proc.terminationStatus, stdout: buffer, timedOut: didTimeout)
    }

    public static func run(
        executable: String,
        arguments: [String],
        timeoutSeconds: Double = 2.0,
        extraEnvironment: [String: String] = [:]
    ) -> Data? {
        guard let result = runWithResult(
            executable: executable,
            arguments: arguments,
            timeoutSeconds: timeoutSeconds,
            extraEnvironment: extraEnvironment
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
