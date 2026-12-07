import Darwin
import Foundation

public struct ResolvedScriptCommand: Equatable, Sendable {
    public let executablePath: String
    public let arguments: [String]
    public let workingDirectory: String

    public init(executablePath: String, arguments: [String], workingDirectory: String) {
        self.executablePath = executablePath
        self.arguments = arguments
        self.workingDirectory = workingDirectory
    }
}

public struct ScriptExecutionResult: Equatable, Sendable {
    public let outcome: TriggerRunOutcome
    public let exitCode: Int32?
    public let durationSeconds: Double
    public let outputSummary: String?

    public init(
        outcome: TriggerRunOutcome,
        exitCode: Int32? = nil,
        durationSeconds: Double,
        outputSummary: String? = nil
    ) {
        self.outcome = outcome
        self.exitCode = exitCode
        self.durationSeconds = durationSeconds
        self.outputSummary = outputSummary
    }
}

public protocol ScriptRunHandle: Sendable {
    func stop()
}

public protocol ScriptRunning: Sendable {
    func start(
        script: CustomScriptTrigger,
        locale: TriggerLocale,
        onComplete: @escaping @Sendable (ScriptExecutionResult) -> Void
    ) -> any ScriptRunHandle
}

/// Real process-group script runner for macOS.
/// - Spawns every user script in its own process group (`POSIX_SPAWN_SETPGROUP`) so Stop/Timeout/Shutdown
///   cleanly tears down the entire child process tree with zero orphan processes.
/// - Connects stdin to `/dev/null` so accidentally interactive prompts fail fast instead of hanging.
/// - Captures bounded combined stdout+stderr (`8 KB` tail) asynchronously via non-blocking `DispatchSourceRead`.
/// - Builds a clean enriched `PATH` (including Homebrew and `~/.local/bin`) with zero AI Bro secrets.
public final class ProcessGroupScriptRunner: ScriptRunning, @unchecked Sendable {
    public static let maxCapturedOutputBytes = 8 * 1_024

    private let homeDirectory: String
    private let searchPaths: [String]

    public init(
        homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path
    ) {
        let trimmedHome = homeDirectory.hasSuffix("/") ? String(homeDirectory.dropLast()) : homeDirectory
        self.homeDirectory = trimmedHome
        self.searchPaths = [
            "/opt/homebrew/bin",
            "/opt/homebrew/sbin",
            "/usr/local/bin",
            "/usr/local/sbin",
            "\(trimmedHome)/.local/bin",
            "\(trimmedHome)/bin",
            "\(trimmedHome)/.cargo/bin",
            "\(trimmedHome)/go/bin",
            "/usr/bin",
            "/bin",
            "/usr/sbin",
            "/sbin",
        ]
    }

    public func start(
        script: CustomScriptTrigger,
        locale: TriggerLocale,
        onComplete: @escaping @Sendable (ScriptExecutionResult) -> Void
    ) -> any ScriptRunHandle {
        let startedAt = Date.now
        let resolved = resolveCommand(for: script, locale: locale)
        switch resolved {
        case let .failure(failure):
            let handle = NoopRunHandle()
            DispatchQueue.global(qos: .userInitiated).async {
                onComplete(ScriptExecutionResult(
                    outcome: failure.outcome,
                    exitCode: nil,
                    durationSeconds: max(0, Date.now.timeIntervalSince(startedAt)),
                    outputSummary: failure.message
                ))
            }
            return handle

        case let .success(command):
            let env = buildEnvironment()
            return ActiveProcessHandle.spawn(
                command: command,
                environment: env,
                timeoutSeconds: script.timeoutSeconds,
                startedAt: startedAt,
                locale: locale,
                onComplete: onComplete
            )
        }
    }

    // MARK: - Command Resolution (Testable Pure Logic)

    public struct CommandResolutionFailure: Error, Equatable, Sendable {
        public let outcome: TriggerRunOutcome
        public let message: String
    }

    public func resolveCommand(
        for script: CustomScriptTrigger,
        locale: TriggerLocale
    ) -> Result<ResolvedScriptCommand, CommandResolutionFailure> {
        let path = script.scriptPath
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir) else {
            return .failure(.init(
                outcome: .missingFile,
                message: locale.t("脚本文件不存在，可能已移动或删除", "Script file not found; it may have been moved or deleted")
            ))
        }
        guard !isDir.boolValue else {
            return .failure(.init(
                outcome: .launchError,
                message: locale.t("目标路径是文件夹，无法作为脚本运行", "Target path is a folder, not a script file")
            ))
        }

        let parsedArgs: [String]
        switch TriggerArgumentParser.tokenize(script.arguments) {
        case let .success(tokens):
            parsedArgs = tokens
        case let .failure(err):
            return .failure(.init(
                outcome: .launchError,
                message: err.localizedMessage(locale: locale)
            ))
        }

        let cwd: String = {
            switch script.workingDirectoryMode {
            case .scriptDir:
                let parent = URL(fileURLWithPath: path).deletingLastPathComponent().path
                return FileManager.default.fileExists(atPath: parent) ? parent : homeDirectory
            case .home:
                return homeDirectory
            }
        }()

        let isExecutable = Darwin.access(path, X_OK) == 0
        let inspection = inspectFileHeader(atPath: path)

        return Self.buildCommand(
            scriptPath: path,
            runMode: script.runMode,
            userArguments: parsedArgs,
            workingDirectory: cwd,
            isExecutable: isExecutable,
            isBinary: inspection.isBinary,
            firstLine: inspection.firstLine,
            executableFinder: { [self] name in self.findExecutable(named: name) },
            locale: locale
        )
    }

    public static func buildCommand(
        scriptPath: String,
        runMode: ScriptRunMode,
        userArguments: [String],
        workingDirectory: String,
        isExecutable: Bool,
        isBinary: Bool = false,
        firstLine: String?,
        executableFinder: (String) -> String?,
        locale: TriggerLocale
    ) -> Result<ResolvedScriptCommand, CommandResolutionFailure> {
        switch runMode {
        case .direct:
            guard isExecutable else {
                return .failure(.init(
                    outcome: .launchError,
                    message: locale.t("文件缺少可执行权限（chmod +x），可改用「自动识别」执行", "File is not executable (chmod +x); switch to Auto Detect")
                ))
            }
            return .success(ResolvedScriptCommand(
                executablePath: scriptPath,
                arguments: userArguments,
                workingDirectory: workingDirectory
            ))

        case .zshLogin:
            return .success(ResolvedScriptCommand(
                executablePath: "/bin/zsh",
                arguments: ["-l", scriptPath] + userArguments,
                workingDirectory: workingDirectory
            ))

        case .bash:
            return .success(ResolvedScriptCommand(
                executablePath: "/bin/bash",
                arguments: [scriptPath] + userArguments,
                workingDirectory: workingDirectory
            ))

        case .python3:
            guard let py = executableFinder("python3") else {
                return .failure(.init(
                    outcome: .launchError,
                    message: locale.t("未找到 python3 解释器", "python3 interpreter not found")
                ))
            }
            return .success(ResolvedScriptCommand(
                executablePath: py,
                arguments: [scriptPath] + userArguments,
                workingDirectory: workingDirectory
            ))

        case .node:
            guard let node = executableFinder("node") else {
                return .failure(.init(
                    outcome: .launchError,
                    message: locale.t("未找到 node 运行时", "node runtime not found")
                ))
            }
            return .success(ResolvedScriptCommand(
                executablePath: node,
                arguments: [scriptPath] + userArguments,
                workingDirectory: workingDirectory
            ))

        case .osascript:
            return .success(ResolvedScriptCommand(
                executablePath: "/usr/bin/osascript",
                arguments: [scriptPath] + userArguments,
                workingDirectory: workingDirectory
            ))

        case .auto:
            // 1. Respect `#!` shebang even when user forgot `chmod +x`.
            if let shebang = parseShebang(firstLine) {
                if shebang.interpreter == "/usr/bin/env", let tool = shebang.arguments.first {
                    if tool == "-S" {
                        return .success(ResolvedScriptCommand(
                            executablePath: "/usr/bin/env",
                            arguments: shebang.arguments + [scriptPath] + userArguments,
                            workingDirectory: workingDirectory
                        ))
                    }
                    if let resolvedTool = executableFinder(tool) {
                        let extra = Array(shebang.arguments.dropFirst())
                        return .success(ResolvedScriptCommand(
                            executablePath: resolvedTool,
                            arguments: extra + [scriptPath] + userArguments,
                            workingDirectory: workingDirectory
                        ))
                    }
                    return .success(ResolvedScriptCommand(
                        executablePath: "/usr/bin/env",
                        arguments: shebang.arguments + [scriptPath] + userArguments,
                        workingDirectory: workingDirectory
                    ))
                }
                if FileManager.default.isExecutableFile(atPath: shebang.interpreter) {
                    return .success(ResolvedScriptCommand(
                        executablePath: shebang.interpreter,
                        arguments: shebang.arguments + [scriptPath] + userArguments,
                        workingDirectory: workingDirectory
                    ))
                }
            }

            // 2. Match common script file extensions.
            let ext = URL(fileURLWithPath: scriptPath).pathExtension.lowercased()
            switch ext {
            case "sh":
                return .success(ResolvedScriptCommand(
                    executablePath: "/bin/sh",
                    arguments: [scriptPath] + userArguments,
                    workingDirectory: workingDirectory
                ))
            case "zsh", "command":
                return .success(ResolvedScriptCommand(
                    executablePath: "/bin/zsh",
                    arguments: [scriptPath] + userArguments,
                    workingDirectory: workingDirectory
                ))
            case "bash":
                return .success(ResolvedScriptCommand(
                    executablePath: "/bin/bash",
                    arguments: [scriptPath] + userArguments,
                    workingDirectory: workingDirectory
                ))
            case "py":
                let py = executableFinder("python3") ?? "/usr/bin/python3"
                return .success(ResolvedScriptCommand(
                    executablePath: py,
                    arguments: [scriptPath] + userArguments,
                    workingDirectory: workingDirectory
                ))
            case "js", "mjs", "cjs":
                if let node = executableFinder("node") ?? executableFinder("bun") {
                    return .success(ResolvedScriptCommand(
                        executablePath: node,
                        arguments: [scriptPath] + userArguments,
                        workingDirectory: workingDirectory
                    ))
                }
                return .failure(.init(
                    outcome: .launchError,
                    message: locale.t("未找到 node 或 bun 运行时", "Neither node nor bun was found in PATH")
                ))
            case "ts", "mts":
                if let bun = executableFinder("bun") {
                    return .success(ResolvedScriptCommand(
                        executablePath: bun,
                        arguments: [scriptPath] + userArguments,
                        workingDirectory: workingDirectory
                    ))
                }
                if let tsx = executableFinder("tsx") {
                    return .success(ResolvedScriptCommand(
                        executablePath: tsx,
                        arguments: [scriptPath] + userArguments,
                        workingDirectory: workingDirectory
                    ))
                }
                if let deno = executableFinder("deno") {
                    return .success(ResolvedScriptCommand(
                        executablePath: deno,
                        arguments: ["run", scriptPath] + userArguments,
                        workingDirectory: workingDirectory
                    ))
                }
                if let node = executableFinder("node") {
                    return .success(ResolvedScriptCommand(
                        executablePath: node,
                        arguments: [scriptPath] + userArguments,
                        workingDirectory: workingDirectory
                    ))
                }
                return .failure(.init(
                    outcome: .launchError,
                    message: locale.t("未找到 bun / tsx / deno / node 运行时", "No TypeScript runtime (bun/tsx/deno/node) found")
                ))
            case "rb":
                let ruby = executableFinder("ruby") ?? "/usr/bin/ruby"
                return .success(ResolvedScriptCommand(
                    executablePath: ruby,
                    arguments: [scriptPath] + userArguments,
                    workingDirectory: workingDirectory
                ))
            case "pl":
                let perl = executableFinder("perl") ?? "/usr/bin/perl"
                return .success(ResolvedScriptCommand(
                    executablePath: perl,
                    arguments: [scriptPath] + userArguments,
                    workingDirectory: workingDirectory
                ))
            case "php":
                let php = executableFinder("php") ?? "/usr/bin/php"
                return .success(ResolvedScriptCommand(
                    executablePath: php,
                    arguments: [scriptPath] + userArguments,
                    workingDirectory: workingDirectory
                ))
            case "swift":
                return .success(ResolvedScriptCommand(
                    executablePath: "/usr/bin/swift",
                    arguments: [scriptPath] + userArguments,
                    workingDirectory: workingDirectory
                ))
            case "scpt", "applescript", "jxa":
                return .success(ResolvedScriptCommand(
                    executablePath: "/usr/bin/osascript",
                    arguments: [scriptPath] + userArguments,
                    workingDirectory: workingDirectory
                ))
            default:
                break
            }

            // 3. Executable binary / extensionless executable.
            if isExecutable {
                return .success(ResolvedScriptCommand(
                    executablePath: scriptPath,
                    arguments: userArguments,
                    workingDirectory: workingDirectory
                ))
            }

            // 4. Reject non-executable binary files (e.g. PNG/PDF/ZIP) instead of feeding garbage into zsh.
            if isBinary {
                return .failure(.init(
                    outcome: .launchError,
                    message: locale.t("该文件不是可执行的脚本文件，请选择 .sh / .py / .command 等脚本", "File is a non-executable binary; choose a script such as .sh, .py, or .command")
                ))
            }

            // 5. Fallback to zsh for plain extensionless shell script files.
            return .success(ResolvedScriptCommand(
                executablePath: "/bin/zsh",
                arguments: [scriptPath] + userArguments,
                workingDirectory: workingDirectory
            ))
        }
    }

    public struct ParsedShebang: Equatable, Sendable {
        public let interpreter: String
        public let arguments: [String]
    }

    public static func parseShebang(_ firstLine: String?) -> ParsedShebang? {
        guard let firstLine else { return nil }
        let trimmed = firstLine.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("#!") else { return nil }
        let body = trimmed.dropFirst(2).trimmingCharacters(in: .whitespaces)
        guard !body.isEmpty else { return nil }
        let parts = body.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
        guard let interpreter = parts.first, interpreter.hasPrefix("/") else { return nil }
        return ParsedShebang(interpreter: interpreter, arguments: Array(parts.dropFirst()))
    }

    private func inspectFileHeader(atPath path: String) -> (isBinary: Bool, firstLine: String?) {
        guard let handle = FileHandle(forReadingAtPath: path) else { return (false, nil) }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: 512), !data.isEmpty else { return (false, nil) }
        if data.contains(0) {
            return (true, nil)
        }
        guard let text = String(data: data, encoding: .utf8) else { return (true, nil) }
        if let newlineIdx = text.firstIndex(where: { $0 == "\n" || $0 == "\r" }) {
            return (false, String(text[..<newlineIdx]))
        }
        return (false, text)
    }

    private func findExecutable(named name: String) -> String? {
        for dir in searchPaths {
            let candidate = "\(dir)/\(name)"
            if Darwin.access(candidate, X_OK) == 0 {
                return candidate
            }
        }
        return nil
    }

    private func buildEnvironment() -> [String: String] {
        var env: [String: String] = [
            "PATH": searchPaths.joined(separator: ":"),
            "HOME": homeDirectory,
            "TMPDIR": NSTemporaryDirectory(),
            "SHELL": "/bin/zsh",
            "LANG": "zh_CN.UTF-8",
            "LC_ALL": "zh_CN.UTF-8",
            "TERM": "xterm-256color",
        ]
        if let user = ProcessInfo.processInfo.environment["USER"], !user.isEmpty {
            env["USER"] = user
            env["LOGNAME"] = user
        }
        return env
    }
}

private final class NoopRunHandle: ScriptRunHandle, Sendable {
    func stop() {}
}

private final class ActiveProcessHandle: ScriptRunHandle, @unchecked Sendable {
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "com.aibro.plugin.custom-triggers.proc", qos: .utility)
    private var pid: pid_t = -1
    private var readFD: Int32 = -1
    private var readSource: (any DispatchSourceRead)?
    private var procSource: (any DispatchSourceProcess)?
    private var timeoutTimer: (any DispatchSourceTimer)?
    private var outputBuffer = Data()
    private var finished = false
    private var selfRetain: ActiveProcessHandle?
    private let startedAt: Date
    private let locale: TriggerLocale
    private let onComplete: @Sendable (ScriptExecutionResult) -> Void

    private init(
        startedAt: Date,
        locale: TriggerLocale,
        onComplete: @escaping @Sendable (ScriptExecutionResult) -> Void
    ) {
        self.startedAt = startedAt
        self.locale = locale
        self.onComplete = onComplete
    }

    static func spawn(
        command: ResolvedScriptCommand,
        environment: [String: String],
        timeoutSeconds: Int,
        startedAt: Date,
        locale: TriggerLocale,
        onComplete: @escaping @Sendable (ScriptExecutionResult) -> Void
    ) -> ActiveProcessHandle {
        let handle = ActiveProcessHandle(startedAt: startedAt, locale: locale, onComplete: onComplete)
        handle.lock.withLock { handle.selfRetain = handle }
        handle.launch(command: command, environment: environment, timeoutSeconds: timeoutSeconds)
        return handle
    }

    private func launch(
        command: ResolvedScriptCommand,
        environment: [String: String],
        timeoutSeconds: Int
    ) {
        var outPipe: [Int32] = [-1, -1]
        guard Darwin.pipe(&outPipe) == 0 else {
            finish(outcome: .launchError, exitCode: nil, fallbackMessage: locale.t("无法创建输出管道", "Failed to create output pipe"))
            return
        }
        _ = Darwin.fcntl(outPipe[0], F_SETFD, FD_CLOEXEC)

        var fileActions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&fileActions)
        defer { posix_spawn_file_actions_destroy(&fileActions) }
        posix_spawn_file_actions_addopen(&fileActions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_adddup2(&fileActions, outPipe[1], STDOUT_FILENO)
        posix_spawn_file_actions_adddup2(&fileActions, outPipe[1], STDERR_FILENO)
        posix_spawn_file_actions_addclose(&fileActions, outPipe[0])
        posix_spawn_file_actions_addclose(&fileActions, outPipe[1])
        command.workingDirectory.withCString { cDir in
            _ = posix_spawn_file_actions_addchdir_np(&fileActions, cDir)
        }

        var attr: posix_spawnattr_t?
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }
        let flags = Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT)
        posix_spawnattr_setflags(&attr, flags)
        posix_spawnattr_setpgroup(&attr, 0)

        let argvStrings = [command.executablePath] + command.arguments
        var argv = argvStrings.map { strdup($0) }
        argv.append(nil)
        defer { for ptr in argv where ptr != nil { free(ptr) } }

        let envStrings = environment.map { "\($0.key)=\($0.value)" }
        var envp = envStrings.map { strdup($0) }
        envp.append(nil)
        defer { for ptr in envp where ptr != nil { free(ptr) } }

        var childPID: pid_t = 0
        let spawnErr = command.executablePath.withCString { execPath in
            posix_spawn(&childPID, execPath, &fileActions, &attr, &argv, &envp)
        }

        // Parent closes child write end immediately.
        Darwin.close(outPipe[1])

        guard spawnErr == 0 else {
            Darwin.close(outPipe[0])
            let reason = String(cString: strerror(spawnErr))
            finish(
                outcome: .launchError,
                exitCode: nil,
                fallbackMessage: locale.t("启动脚本失败：\(reason)", "Failed to launch script: \(reason)")
            )
            return
        }

        let rfd = outPipe[0]
        let fdFlags = Darwin.fcntl(rfd, F_GETFL)
        if fdFlags >= 0 {
            _ = Darwin.fcntl(rfd, F_SETFL, fdFlags | O_NONBLOCK)
        }

        let rSrc = DispatchSource.makeReadSource(fileDescriptor: rfd, queue: queue)
        rSrc.setEventHandler { [weak self] in
            self?.drainOutputFD(rfd)
        }
        rSrc.setCancelHandler {
            Darwin.close(rfd)
        }

        let pSrc = DispatchSource.makeProcessSource(identifier: childPID, eventMask: .exit, queue: queue)
        pSrc.setEventHandler { [weak self] in
            self?.handleChildExited()
        }

        var tTimer: (any DispatchSourceTimer)?
        if timeoutSeconds > 0 {
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + .seconds(timeoutSeconds), leeway: .milliseconds(250))
            timer.setEventHandler { [weak self] in
                self?.handleTimedOut()
            }
            tTimer = timer
        }

        lock.withLock {
            self.pid = childPID
            self.readFD = rfd
            self.readSource = rSrc
            self.procSource = pSrc
            self.timeoutTimer = tTimer
        }

        rSrc.resume()
        pSrc.resume()
        tTimer?.resume()

        // Race guard: if the child exited before procSource was armed, reap on queue immediately.
        queue.async { [weak self] in
            self?.checkAlreadyExited()
        }
    }

    func stop() {
        queue.async { [weak self] in
            self?.terminateWithOutcome(.stopped, fallbackMessage: nil)
        }
    }

    private func handleTimedOut() {
        terminateWithOutcome(
            .timedOut,
            fallbackMessage: locale.t("脚本执行超时，已自动终止进程组", "Script timed out; process group terminated")
        )
    }

    private func terminateWithOutcome(_ outcome: TriggerRunOutcome, fallbackMessage: String?) {
        let (targetPID, alreadyFinished) = lock.withLock { (pid, finished) }
        guard !alreadyFinished, targetPID > 0 else { return }

        _ = Darwin.kill(-targetPID, SIGTERM)
        let deadline = Date.now.addingTimeInterval(0.45)
        var status: Int32 = 0
        var reaped = false
        while Date.now < deadline {
            let w = Darwin.waitpid(targetPID, &status, WNOHANG)
            if w == targetPID || (w == -1 && errno == ECHILD) {
                reaped = true
                break
            }
            usleep(15_000)
        }
        if !reaped {
            _ = Darwin.kill(-targetPID, SIGKILL)
            let killDeadline = Date.now.addingTimeInterval(0.35)
            while Date.now < killDeadline {
                let w = Darwin.waitpid(targetPID, &status, WNOHANG)
                if w == targetPID || (w == -1 && errno == ECHILD) {
                    break
                }
                usleep(15_000)
            }
        }
        let rfd = lock.withLock { readFD }
        if rfd >= 0 {
            drainOutputFD(rfd)
        }
        finish(outcome: outcome, exitCode: nil, fallbackMessage: fallbackMessage)
    }

    private func checkAlreadyExited() {
        let (targetPID, alreadyFinished) = lock.withLock { (pid, finished) }
        guard !alreadyFinished, targetPID > 0 else { return }
        var status: Int32 = 0
        let waited = Darwin.waitpid(targetPID, &status, WNOHANG)
        if waited == targetPID {
            completeAfterReap(status: status)
        }
    }

    private func handleChildExited() {
        let (targetPID, alreadyFinished) = lock.withLock { (pid, finished) }
        guard !alreadyFinished, targetPID > 0 else { return }
        var status: Int32 = 0
        let waited = Darwin.waitpid(targetPID, &status, WNOHANG)
        if waited == targetPID {
            completeAfterReap(status: status)
        } else if waited == -1 && errno == ECHILD {
            completeAfterReap(status: 0)
        }
    }

    private func completeAfterReap(status: Int32) {
        let rfd = lock.withLock { readFD }
        if rfd >= 0 {
            drainOutputFD(rfd)
        }
        let exitedNormally = (status & 0x7F) == 0
        let code: Int32
        if exitedNormally {
            code = (status >> 8) & 0xFF
        } else {
            code = 128 + (status & 0x7F)
        }
        let outcome: TriggerRunOutcome = (exitedNormally && code == 0) ? .succeeded : .failed
        finish(outcome: outcome, exitCode: code, fallbackMessage: nil)
    }

    private func drainOutputFD(_ fd: Int32) {
        var chunk = [UInt8](repeating: 0, count: 4_096)
        var hitEOF = false
        while true {
            let count = Darwin.read(fd, &chunk, chunk.count)
            if count > 0 {
                lock.withLock {
                    outputBuffer.append(contentsOf: chunk.prefix(count))
                    if outputBuffer.count > ProcessGroupScriptRunner.maxCapturedOutputBytes {
                        outputBuffer = Data(outputBuffer.suffix(ProcessGroupScriptRunner.maxCapturedOutputBytes))
                    }
                }
                continue
            }
            if count == 0 {
                hitEOF = true
                break
            }
            if errno == EINTR { continue }
            if errno == EAGAIN || errno == EWOULDBLOCK { break }
            hitEOF = true
            break
        }
        if hitEOF {
            let src = lock.withLock { () -> (any DispatchSourceRead)? in
                let existing = readSource
                readSource = nil
                readFD = -1
                return existing
            }
            src?.cancel()
        }
    }

    private func finish(outcome: TriggerRunOutcome, exitCode: Int32?, fallbackMessage: String?) {
        let state: (shouldInvoke: Bool, rSrc: (any DispatchSourceRead)?, pSrc: (any DispatchSourceProcess)?, timer: (any DispatchSourceTimer)?, output: Data) = lock.withLock {
            guard !finished else {
                return (false, nil, nil, nil, Data())
            }
            finished = true
            let r = readSource
            let p = procSource
            let t = timeoutTimer
            readSource = nil
            procSource = nil
            timeoutTimer = nil
            readFD = -1
            pid = -1
            selfRetain = nil
            return (true, r, p, t, outputBuffer)
        }
        guard state.shouldInvoke else { return }
        state.timer?.cancel()
        state.pSrc?.cancel()
        state.rSrc?.cancel()

        let rawText = String(decoding: state.output, as: UTF8.self)
        let summary = TriggerOutputSanitizer.summarize(rawText) ?? fallbackMessage
        let duration = max(0, Date.now.timeIntervalSince(startedAt))
        onComplete(ScriptExecutionResult(
            outcome: outcome,
            exitCode: exitCode,
            durationSeconds: duration,
            outputSummary: summary
        ))
    }
}
