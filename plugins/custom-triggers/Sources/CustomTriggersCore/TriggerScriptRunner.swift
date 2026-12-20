import Darwin
import Foundation

public struct ResolvedScriptCommand: Equatable, Sendable {
    public let executablePath: String
    public let arguments: [String]
    public let workingDirectory: String
    public let successFallbackSummary: String?
    /// When set, `ProcessGroupScriptRunner.start` writes this transient `0o700` `.command` script
    /// and launches it via `/usr/bin/open -a <terminalApp> <trampolinePath>`.
    public let terminalScriptContent: String?
    public let terminalApp: String?

    public init(
        executablePath: String,
        arguments: [String],
        workingDirectory: String,
        successFallbackSummary: String? = nil,
        terminalScriptContent: String? = nil,
        terminalApp: String? = nil
    ) {
        self.executablePath = executablePath
        self.arguments = arguments
        self.workingDirectory = workingDirectory
        self.successFallbackSummary = successFallbackSummary
        self.terminalScriptContent = terminalScriptContent
        self.terminalApp = terminalApp
    }
}

public struct ScriptExecutionContext: Equatable, Sendable {
    public let source: TriggerRunSource
    public let changedPath: String?

    public init(source: TriggerRunSource = .manual, changedPath: String? = nil) {
        self.source = source
        self.changedPath = changedPath
    }
}

public struct ScriptExecutionResult: Equatable, Sendable {
    public let outcome: TriggerRunOutcome
    public let exitCode: Int32?
    public let durationSeconds: Double
    public let outputSummary: String?
    public let outputDetail: String?

    public init(
        outcome: TriggerRunOutcome,
        exitCode: Int32? = nil,
        durationSeconds: Double,
        outputSummary: String? = nil,
        outputDetail: String? = nil
    ) {
        self.outcome = outcome
        self.exitCode = exitCode
        self.durationSeconds = durationSeconds
        self.outputSummary = outputSummary.flatMap { TriggerOutputSanitizer.summarize($0) }
        self.outputDetail = outputDetail.flatMap { TriggerOutputSanitizer.cleanTail($0) }
    }
}

public protocol ScriptRunHandle: Sendable {
    /// Requests asynchronous termination of the running process group (non-blocking for UI actions).
    func stop()
    /// Synchronously terminates and reaps the running process group (used during plugin shutdown/signal).
    func stopSync()
}

public extension ScriptRunHandle {
    func stopSync() {
        stop()
    }
}

public protocol ScriptRunning: Sendable {
    func start(
        script: CustomScriptTrigger,
        context: ScriptExecutionContext,
        locale: TriggerLocale,
        onComplete: @escaping @Sendable (ScriptExecutionResult) -> Void
    ) -> any ScriptRunHandle
}

public extension ScriptRunning {
    func start(
        script: CustomScriptTrigger,
        locale: TriggerLocale,
        onComplete: @escaping @Sendable (ScriptExecutionResult) -> Void
    ) -> any ScriptRunHandle {
        start(script: script, context: ScriptExecutionContext(source: .manual), locale: locale, onComplete: onComplete)
    }
}

/// Real process-group runner for macOS supporting scripts, `.app` bundles, Automator workflows,
/// open-file/folder actions, URLs/deep links, Apple Shortcuts, and inline shell commands.
/// - Spawns every trigger in its own process group (`POSIX_SPAWN_SETPGROUP`) so Stop/Timeout/Shutdown
///   cleanly tears down the entire child process tree with zero orphan processes.
/// - Connects stdin to `/dev/null` so accidentally interactive prompts fail fast instead of hanging.
/// - Captures bounded combined stdout+stderr (`12 KB` tail) asynchronously via non-blocking `DispatchSourceRead`.
/// - Builds a clean enriched `PATH` with zero AI Bro secrets and non-intrusive UTF-8 locale.
public final class ProcessGroupScriptRunner: ScriptRunning, @unchecked Sendable {
    public static let maxCapturedOutputBytes = 12 * 1_024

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
            "\(trimmedHome)/.bun/bin",
            "\(trimmedHome)/.deno/bin",
            "\(trimmedHome)/.volta/bin",
            "\(trimmedHome)/.cargo/bin",
            "\(trimmedHome)/go/bin",
            "\(trimmedHome)/.pyenv/shims",
            "\(trimmedHome)/.rbenv/shims",
            "\(trimmedHome)/.asdf/shims",
            "\(trimmedHome)/.mise/shims",
            "\(trimmedHome)/.fnm/current/bin",
            "/usr/bin",
            "/bin",
            "/usr/sbin",
            "/sbin",
        ]
    }

    public func start(
        script: CustomScriptTrigger,
        context: ScriptExecutionContext,
        locale: TriggerLocale,
        onComplete: @escaping @Sendable (ScriptExecutionResult) -> Void
    ) -> any ScriptRunHandle {
        let startedAt = Date.now
        let resolved = resolveCommand(for: script, context: context, locale: locale)
        switch resolved {
        case let .failure(failure):
            let handle = NoopRunHandle()
            DispatchQueue.global(qos: .userInitiated).async {
                onComplete(ScriptExecutionResult(
                    outcome: failure.outcome,
                    exitCode: nil,
                    durationSeconds: max(0, Date.now.timeIntervalSince(startedAt)),
                    outputSummary: failure.message,
                    outputDetail: failure.message
                ))
            }
            return handle

        case let .success(command):
            let effectiveCommand: ResolvedScriptCommand
            if let trampolineContent = command.terminalScriptContent {
                switch materializeTerminalTrampoline(
                    content: trampolineContent,
                    terminalApp: command.terminalApp ?? "Terminal",
                    workingDirectory: command.workingDirectory,
                    successFallbackSummary: command.successFallbackSummary,
                    locale: locale
                ) {
                case let .success(cmd):
                    effectiveCommand = cmd
                case let .failure(failure):
                    let handle = NoopRunHandle()
                    DispatchQueue.global(qos: .userInitiated).async {
                        onComplete(ScriptExecutionResult(
                            outcome: failure.outcome,
                            exitCode: nil,
                            durationSeconds: max(0, Date.now.timeIntervalSince(startedAt)),
                            outputSummary: failure.message,
                            outputDetail: failure.message
                        ))
                    }
                    return handle
                }
            } else {
                effectiveCommand = command
            }

            let env = buildEnvironment(script: script, context: context)
            return ActiveProcessHandle.spawn(
                command: effectiveCommand,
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
        context: ScriptExecutionContext = ScriptExecutionContext(source: .manual),
        locale: TriggerLocale
    ) -> Result<ResolvedScriptCommand, CommandResolutionFailure> {
        switch script.targetKind {
        case .application:
            return resolveApplicationCommand(for: script, locale: locale)
        case .openItem:
            return resolveOpenItemCommand(for: script, locale: locale)
        case .url:
            return resolveURLCommand(for: script, locale: locale)
        case .shortcut:
            return resolveShortcutCommand(for: script, locale: locale)
        case .shellCommand:
            return resolveInlineCommand(for: script, context: context, locale: locale)
        case .script:
            return resolveScriptFileCommand(for: script, context: context, locale: locale)
        }
    }

    private func resolveApplicationCommand(
        for script: CustomScriptTrigger,
        locale: TriggerLocale
    ) -> Result<ResolvedScriptCommand, CommandResolutionFailure> {
        let path = script.scriptPath
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir) else {
            return .failure(.init(
                outcome: .missingFile,
                message: locale.t("应用包不存在，可能已移动或卸载", "Application bundle not found; it may have been moved or removed")
            ))
        }
        guard TriggerPathHelper.isApplicationBundlePath(path), isDir.boolValue else {
            return .failure(.init(
                outcome: .launchError,
                message: locale.t("目标不是有效的 .app 应用包", "Target is not a valid .app bundle")
            ))
        }
        let parsedArgs: [String]
        switch TriggerArgumentParser.tokenize(script.arguments) {
        case let .success(tokens): parsedArgs = tokens
        case let .failure(err):
            return .failure(.init(outcome: .launchError, message: err.localizedMessage(locale: locale)))
        }
        return .success(Self.buildApplicationCommand(
            appPath: path,
            launchMode: script.appLaunchMode,
            userArguments: parsedArgs,
            workingDirectory: homeDirectory,
            displayName: script.displayName,
            locale: locale
        ))
    }

    public static func buildApplicationCommand(
        appPath: String,
        launchMode: AppLaunchMode,
        userArguments: [String],
        workingDirectory: String,
        displayName: String,
        locale: TriggerLocale
    ) -> ResolvedScriptCommand {
        var openArgs: [String] = []
        switch launchMode {
        case .normal:
            break
        case .background:
            openArgs.append("-g")
        case .newInstance:
            openArgs.append("-n")
        }
        openArgs.append(appPath)
        if !userArguments.isEmpty {
            openArgs.append("--args")
            openArgs.append(contentsOf: userArguments)
        }
        return ResolvedScriptCommand(
            executablePath: "/usr/bin/open",
            arguments: openArgs,
            workingDirectory: workingDirectory,
            successFallbackSummary: locale.t("已启动 \(displayName)", "Launched \(displayName)")
        )
    }

    private func resolveOpenItemCommand(
        for script: CustomScriptTrigger,
        locale: TriggerLocale
    ) -> Result<ResolvedScriptCommand, CommandResolutionFailure> {
        let path = script.scriptPath
        guard FileManager.default.fileExists(atPath: path) else {
            return .failure(.init(
                outcome: .missingFile,
                message: locale.t("目标文件或文件夹不存在", "Target file or folder not found")
            ))
        }
        switch script.openItemMode {
        case .revealInFinder:
            return .success(ResolvedScriptCommand(
                executablePath: "/usr/bin/open",
                arguments: ["-R", path],
                workingDirectory: homeDirectory,
                successFallbackSummary: locale.t("已在访达中显示 \(script.displayName)", "Revealed \(script.displayName) in Finder")
            ))
        case .openDefault:
            let app = script.openWithApp.trimmingCharacters(in: .whitespacesAndNewlines)
            if !app.isEmpty {
                let appLabel = shortAppDisplayName(app)
                return .success(ResolvedScriptCommand(
                    executablePath: "/usr/bin/open",
                    arguments: ["-a", app, path],
                    workingDirectory: homeDirectory,
                    successFallbackSummary: locale.t("已用 \(appLabel) 打开 \(script.displayName)", "Opened \(script.displayName) with \(appLabel)")
                ))
            }
            return .success(ResolvedScriptCommand(
                executablePath: "/usr/bin/open",
                arguments: [path],
                workingDirectory: homeDirectory,
                successFallbackSummary: locale.t("已打开 \(script.displayName)", "Opened \(script.displayName)")
            ))
        }
    }

    private func resolveURLCommand(
        for script: CustomScriptTrigger,
        locale: TriggerLocale
    ) -> Result<ResolvedScriptCommand, CommandResolutionFailure> {
        switch TriggerPathHelper.validateURL(script.commandOrURL) {
        case let .failure(err):
            return .failure(.init(outcome: .launchError, message: err.localizedMessage(locale: locale)))
        case let .success(validURL):
            let app = script.openWithApp.trimmingCharacters(in: .whitespacesAndNewlines)
            if !app.isEmpty {
                let appLabel = shortAppDisplayName(app)
                return .success(ResolvedScriptCommand(
                    executablePath: "/usr/bin/open",
                    arguments: ["-a", app, "-u", validURL],
                    workingDirectory: homeDirectory,
                    successFallbackSummary: locale.t("已用 \(appLabel) 打开 \(script.displayName)", "Opened \(script.displayName) with \(appLabel)")
                ))
            }
            return .success(ResolvedScriptCommand(
                executablePath: "/usr/bin/open",
                arguments: ["-u", validURL],
                workingDirectory: homeDirectory,
                successFallbackSummary: locale.t("已打开 \(script.displayName)", "Opened \(script.displayName)")
            ))
        }
    }

    private func resolveShortcutCommand(
        for script: CustomScriptTrigger,
        locale: TriggerLocale
    ) -> Result<ResolvedScriptCommand, CommandResolutionFailure> {
        let name = script.commandOrURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else {
            return .failure(.init(
                outcome: .launchError,
                message: locale.t("未填写 Apple 快捷指令名称", "Apple Shortcut name is empty")
            ))
        }
        return .success(ResolvedScriptCommand(
            executablePath: "/usr/bin/shortcuts",
            arguments: ["run", name],
            workingDirectory: homeDirectory,
            successFallbackSummary: locale.t("已运行快捷指令「\(name)」", "Ran Shortcut \"\(name)\"")
        ))
    }

    private func resolveInlineCommand(
        for script: CustomScriptTrigger,
        context: ScriptExecutionContext,
        locale: TriggerLocale
    ) -> Result<ResolvedScriptCommand, CommandResolutionFailure> {
        let body = script.commandOrURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty else {
            return .failure(.init(
                outcome: .launchError,
                message: locale.t("命令内容为空", "Inline command is empty")
            ))
        }
        let cwd: String
        switch resolveWorkingDirectory(for: script, defaultDir: homeDirectory, locale: locale) {
        case let .success(dir): cwd = dir
        case let .failure(err): return .failure(err)
        }

        if script.runMode == .terminal {
            let inner = ResolvedScriptCommand(
                executablePath: "/bin/zsh",
                arguments: ["-c", body],
                workingDirectory: cwd
            )
            return buildTerminalWrappedCommand(
                innerCommand: inner,
                script: script,
                context: context,
                locale: locale
            )
        }

        return Self.buildInlineCommand(
            commandBody: body,
            runMode: script.runMode,
            workingDirectory: cwd,
            executableFinder: { [self] name in self.findExecutable(named: name) },
            locale: locale
        )
    }

    public static func buildInlineCommand(
        commandBody: String,
        runMode: ScriptRunMode,
        workingDirectory: String,
        executableFinder: (String) -> String?,
        locale: TriggerLocale
    ) -> Result<ResolvedScriptCommand, CommandResolutionFailure> {
        switch runMode {
        case .auto, .direct, .terminal, .systemOpen:
            return .success(ResolvedScriptCommand(
                executablePath: "/bin/zsh",
                arguments: ["-c", commandBody],
                workingDirectory: workingDirectory
            ))
        case .zshLogin:
            return .success(ResolvedScriptCommand(
                executablePath: "/bin/zsh",
                arguments: ["-lc", commandBody],
                workingDirectory: workingDirectory
            ))
        case .bash:
            return .success(ResolvedScriptCommand(
                executablePath: "/bin/bash",
                arguments: ["-c", commandBody],
                workingDirectory: workingDirectory
            ))
        case .osascript:
            return .success(ResolvedScriptCommand(
                executablePath: "/usr/bin/osascript",
                arguments: ["-e", commandBody],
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
                arguments: ["-c", commandBody],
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
                arguments: ["-e", commandBody],
                workingDirectory: workingDirectory
            ))
        }
    }

    private func resolveScriptFileCommand(
        for script: CustomScriptTrigger,
        context: ScriptExecutionContext,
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

        if script.runMode == .systemOpen {
            let app = script.openWithApp.trimmingCharacters(in: .whitespacesAndNewlines)
            if !app.isEmpty {
                let appLabel = shortAppDisplayName(app)
                return .success(ResolvedScriptCommand(
                    executablePath: "/usr/bin/open",
                    arguments: ["-a", app, path],
                    workingDirectory: homeDirectory,
                    successFallbackSummary: locale.t("已用 \(appLabel) 打开 \(script.displayName)", "Opened \(script.displayName) with \(appLabel)")
                ))
            }
            return .success(ResolvedScriptCommand(
                executablePath: "/usr/bin/open",
                arguments: [path],
                workingDirectory: homeDirectory,
                successFallbackSummary: locale.t("已打开 \(script.displayName)", "Opened \(script.displayName)")
            ))
        }

        let isRunnableBundle = TriggerPathHelper.isRunnableScriptBundlePath(path)
        if isDir.boolValue && !isRunnableBundle {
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

        let defaultCwd: String = {
            switch script.workingDirectoryMode {
            case .scriptDir:
                let parent = URL(fileURLWithPath: path).deletingLastPathComponent().path
                return FileManager.default.fileExists(atPath: parent) ? parent : homeDirectory
            case .home:
                return homeDirectory
            }
        }()
        let cwd: String
        switch resolveWorkingDirectory(for: script, defaultDir: defaultCwd, locale: locale) {
        case let .success(dir): cwd = dir
        case let .failure(err): return .failure(err)
        }

        let isExecutable = !isDir.boolValue && Darwin.access(path, X_OK) == 0
        let inspection = isDir.boolValue ? (isBinary: false, firstLine: nil) : inspectFileHeader(atPath: path)

        let effectiveMode: ScriptRunMode = script.runMode == .terminal ? .auto : script.runMode
        let resolved = Self.buildCommand(
            scriptPath: path,
            runMode: effectiveMode,
            userArguments: parsedArgs,
            workingDirectory: cwd,
            isExecutable: isExecutable,
            isBinary: inspection.isBinary,
            firstLine: inspection.firstLine,
            executableFinder: { [self] name in self.findExecutable(named: name) },
            locale: locale
        )

        if script.runMode == .terminal {
            switch resolved {
            case let .success(inner):
                return buildTerminalWrappedCommand(
                    innerCommand: inner,
                    script: script,
                    context: context,
                    locale: locale
                )
            case let .failure(err):
                return .failure(err)
            }
        }
        return resolved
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

        case .systemOpen:
            return .success(ResolvedScriptCommand(
                executablePath: "/usr/bin/open",
                arguments: [scriptPath],
                workingDirectory: workingDirectory
            ))

        case .auto, .terminal:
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

            // 2. Match known script extensions and macOS runnable bundles (.workflow / .scptd).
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
            case "scpt", "scptd", "applescript", "jxa":
                return .success(ResolvedScriptCommand(
                    executablePath: "/usr/bin/osascript",
                    arguments: [scriptPath] + userArguments,
                    workingDirectory: workingDirectory
                ))
            case "workflow":
                return .success(ResolvedScriptCommand(
                    executablePath: "/usr/bin/automator",
                    arguments: [scriptPath],
                    workingDirectory: workingDirectory
                ))
            default:
                break
            }

            // 3. Executable binary / extensionless executable (`chmod +x`).
            if isExecutable {
                return .success(ResolvedScriptCommand(
                    executablePath: scriptPath,
                    arguments: userArguments,
                    workingDirectory: workingDirectory
                ))
            }

            // 4. Reject non-executable binaries and arbitrary non-script text files (never feed random text into zsh).
            if isBinary {
                return .failure(.init(
                    outcome: .launchError,
                    message: locale.t(
                        "该文件不是可执行的脚本文件，请选择 .sh / .py / .app 等目标",
                        "File is a non-executable binary; choose a script or .app"
                    )
                ))
            }
            return .failure(.init(
                outcome: .launchError,
                message: locale.t(
                    "无法识别该文件的解释器（缺少脚本后缀、#! 头部或 +x 权限）；请手动指定执行方式或改用「打开文件」",
                    "Cannot detect interpreter (missing script extension, #! shebang, or +x); set an explicit run mode or use Open File"
                )
            ))
        }
    }

    public struct ParsedShebang: Equatable, Sendable {
        public let interpreter: String
        public let arguments: [String]
    }

    public static func parseShebang(_ firstLine: String?) -> ParsedShebang? {
        guard let firstLine else { return nil }
        var trimmed = firstLine.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("\u{FEFF}") {
            trimmed = String(trimmed.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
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

    public func buildEnvironment(
        script: CustomScriptTrigger,
        context: ScriptExecutionContext
    ) -> [String: String] {
        let hostLang = ProcessInfo.processInfo.environment["LANG"]
        let safeLang: String = {
            if let hostLang, hostLang.uppercased().contains("UTF-8") || hostLang.uppercased().contains("UTF8") {
                return hostLang
            }
            return "en_US.UTF-8"
        }()

        var env: [String: String] = [
            "PATH": searchPaths.joined(separator: ":"),
            "HOME": homeDirectory,
            "TMPDIR": NSTemporaryDirectory(),
            "SHELL": "/bin/zsh",
            "LANG": safeLang,
            "LC_CTYPE": "UTF-8",
            "TERM": "xterm-256color",
            "AIBRO_TRIGGER_ID": script.id,
            "AIBRO_TRIGGER_NAME": script.displayName,
            "AIBRO_TRIGGER_SOURCE": context.source.rawValue,
        ]
        if let changedPath = context.changedPath, !changedPath.isEmpty {
            env["AIBRO_TRIGGER_CHANGED_PATH"] = changedPath
        }
        if let user = ProcessInfo.processInfo.environment["USER"], !user.isEmpty {
            env["USER"] = user
            env["LOGNAME"] = user
        }
        if case let .success(customEnv) = TriggerEnvironmentParser.parse(script.customEnvironment) {
            for (k, v) in customEnv {
                env[k] = v
            }
        }
        return env
    }

    // MARK: - Working Directory, Terminal Trampoline & Escaping Helpers

    private func resolveWorkingDirectory(
        for script: CustomScriptTrigger,
        defaultDir: String,
        locale: TriggerLocale
    ) -> Result<String, CommandResolutionFailure> {
        let custom = script.customWorkingDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !custom.isEmpty else { return .success(defaultDir) }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: custom, isDirectory: &isDir), isDir.boolValue else {
            return .failure(.init(
                outcome: .launchError,
                message: locale.t(
                    "自定义工作目录不存在：\(TriggerPathHelper.abbreviateHome(custom, homeDirectory: homeDirectory))",
                    "Working directory not found: \(TriggerPathHelper.abbreviateHome(custom, homeDirectory: homeDirectory))"
                )
            ))
        }
        return .success(custom)
    }

    private func buildTerminalWrappedCommand(
        innerCommand: ResolvedScriptCommand,
        script: CustomScriptTrigger,
        context: ScriptExecutionContext,
        locale: TriggerLocale
    ) -> Result<ResolvedScriptCommand, CommandResolutionFailure> {
        var extraEnv: [String: String] = [
            "AIBRO_TRIGGER_ID": script.id,
            "AIBRO_TRIGGER_NAME": script.displayName,
            "AIBRO_TRIGGER_SOURCE": context.source.rawValue,
        ]
        if let changedPath = context.changedPath, !changedPath.isEmpty {
            extraEnv["AIBRO_TRIGGER_CHANGED_PATH"] = changedPath
        }
        if case let .success(customEnv) = TriggerEnvironmentParser.parse(script.customEnvironment) {
            for (k, v) in customEnv {
                extraEnv[k] = v
            }
        }

        let terminalAppRaw = script.openWithApp.trimmingCharacters(in: .whitespacesAndNewlines)
        let terminalApp = terminalAppRaw.isEmpty ? "Terminal" : terminalAppRaw
        let terminalLabel = shortAppDisplayName(terminalApp)
        let content = Self.buildTerminalTrampolineScript(command: innerCommand, extraEnv: extraEnv)

        return .success(ResolvedScriptCommand(
            executablePath: "/usr/bin/open",
            arguments: ["-a", terminalApp, "<trampoline>"],
            workingDirectory: innerCommand.workingDirectory,
            successFallbackSummary: locale.t("已在 \(terminalLabel) 中打开 \(script.displayName)", "Opened \(script.displayName) in \(terminalLabel)"),
            terminalScriptContent: content,
            terminalApp: terminalApp
        ))
    }

    /// Generates an injection-proof POSIX/Zsh `.command` trampoline script that sets cwd & env,
    /// unlinks itself immediately before `exec`, and hands full interactive TTY control to the target command.
    public static func buildTerminalTrampolineScript(
        command: ResolvedScriptCommand,
        extraEnv: [String: String]
    ) -> String {
        var lines: [String] = [
            "#!/bin/zsh",
            "cd -- \(shellQuote(command.workingDirectory)) || exit 1",
        ]
        for key in extraEnv.keys.sorted() {
            if let value = extraEnv[key] {
                lines.append("export \(key)=\(shellQuote(value))")
            }
        }
        let argvTokens = ([command.executablePath] + command.arguments).map(shellQuote).joined(separator: " ")
        lines.append("rm -f -- \"$0\"")
        lines.append("exec \(argvTokens)")
        return lines.joined(separator: "\n") + "\n"
    }

    public static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private func materializeTerminalTrampoline(
        content: String,
        terminalApp: String,
        workingDirectory: String,
        successFallbackSummary: String?,
        locale: TriggerLocale
    ) -> Result<ResolvedScriptCommand, CommandResolutionFailure> {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("aibro-triggers-term", isDirectory: true)
        do {
            try FileManager.default.createDirectory(
                at: dir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            // Prune stale trampolines older than 1 hour.
            if let existing = try? FileManager.default.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [.contentModificationDateKey],
                options: [.skipsHiddenFiles]
            ) {
                let cutoff = Date.now.addingTimeInterval(-3600)
                for url in existing {
                    if let mod = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                       mod < cutoff {
                        try? FileManager.default.removeItem(at: url)
                    }
                }
            }
            let fileURL = dir.appendingPathComponent("run-\(UUID().uuidString.prefix(8).lowercased()).command")
            try Data(content.utf8).write(to: fileURL, options: [.atomic])
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fileURL.path)
            return .success(ResolvedScriptCommand(
                executablePath: "/usr/bin/open",
                arguments: ["-a", terminalApp, fileURL.path],
                workingDirectory: workingDirectory,
                successFallbackSummary: successFallbackSummary
            ))
        } catch {
            return .failure(.init(
                outcome: .launchError,
                message: locale.t("无法创建终端启动脚本：\(error.localizedDescription)", "Failed to prepare terminal launcher: \(error.localizedDescription)")
            ))
        }
    }

    private func shortAppDisplayName(_ app: String) -> String {
        let last = URL(fileURLWithPath: app).lastPathComponent
        if last.lowercased().hasSuffix(".app") && last.count > 4 {
            return String(last.dropLast(4))
        }
        return last.isEmpty ? app : last
    }
}

private final class NoopRunHandle: ScriptRunHandle, Sendable {
    func stop() {}
    func stopSync() {}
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
    private var requestedExit: (TriggerRunOutcome,String?)?
    private var selfRetain: ActiveProcessHandle?
    private let startedAt: Date
    private let locale: TriggerLocale
    private let successFallbackSummary: String?
    private let onComplete: @Sendable (ScriptExecutionResult) -> Void

    private init(
        startedAt: Date,
        locale: TriggerLocale,
        successFallbackSummary: String?,
        onComplete: @escaping @Sendable (ScriptExecutionResult) -> Void
    ) {
        self.startedAt = startedAt
        self.locale = locale
        self.successFallbackSummary = successFallbackSummary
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
        let handle = ActiveProcessHandle(
            startedAt: startedAt,
            locale: locale,
            successFallbackSummary: command.successFallbackSummary,
            onComplete: onComplete
        )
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
                fallbackMessage: locale.t("启动失败：\(reason)", "Failed to launch: \(reason)")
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

    func stopSync() {
        // Guaranteed synchronous teardown of the child process group before plugin exit.
        queue.sync {
            self.terminateWithOutcome(.stopped, fallbackMessage: nil)
        }
    }

    private func handleTimedOut() {
        terminateWithOutcome(
            .timedOut,
            fallbackMessage: locale.t("执行超时，已终止进程组", "Timed out; process group terminated")
        )
    }

    private func terminateWithOutcome(_ outcome: TriggerRunOutcome, fallbackMessage: String?) {
        let (targetPID, alreadyFinished) = lock.withLock { (pid, finished) }
        guard !alreadyFinished, targetPID > 0 else { return }

        guard requestedExit == nil else { return }
        requestedExit = (outcome, fallbackMessage)
        _ = Darwin.kill(-targetPID, SIGTERM)
        var reaped = false
        func pollGroup(until deadline: ContinuousClock.Instant) -> Bool {
            repeat {
                if !reaped {
                    var status: Int32 = 0
                    let w = Darwin.waitpid(targetPID, &status, WNOHANG)
                    reaped = w == targetPID || (w == -1 && errno == ECHILD)
                }
                if reaped, Darwin.kill(-targetPID,0) == -1 && errno == ESRCH { return true }
                usleep(15_000)
            } while ContinuousClock.now < deadline
            return false
        }
        // A shell can exit before the programs it started. Signal only our isolated group.
        if !pollGroup(until:.now + .milliseconds(450)) {
            _ = Darwin.kill(-targetPID, SIGKILL)
            if !pollGroup(until:.now + .milliseconds(350)) {
                // The dispatch source owns an unreaped leader. Never report success on timeout.
                guard reaped else { return }
                finish(outcome:.failed,exitCode:nil,
                       fallbackMessage:locale.t("无法确认任务已停止","Could not confirm the action stopped"))
                return
            }
        }
        let rfd = lock.withLock { readFD }
        if rfd >= 0 { drainOutputFD(rfd) }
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
            let rfd = lock.withLock { readFD }
            if rfd >= 0 {
                drainOutputFD(rfd)
            }
            finish(
                outcome: .failed,
                exitCode: nil,
                fallbackMessage: locale.t("进程异常结束（无法读取退出码）", "Process exited unexpectedly (no exit status)")
            )
        }
    }

    private func completeAfterReap(status: Int32) {
        let rfd = lock.withLock { readFD }
        if rfd >= 0 {
            drainOutputFD(rfd)
        }
        if let (outcome, message) = requestedExit {
            finish(outcome:outcome,exitCode:nil,fallbackMessage:message)
            return
        }
        let exitedNormally = (status & 0x7F) == 0
        let code: Int32
        if exitedNormally {
            code = (status >> 8) & 0xFF
        } else {
            code = 128 + (status & 0x7F)
        }
        let outcome: TriggerRunOutcome = (exitedNormally && code == 0) ? .succeeded : .failed
        let fallback = outcome == .succeeded ? successFallbackSummary : nil
        finish(outcome: outcome, exitCode: code, fallbackMessage: fallback)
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
        let detail = TriggerOutputSanitizer.cleanTail(rawText) ?? fallbackMessage
        let duration = max(0, Date.now.timeIntervalSince(startedAt))
        onComplete(ScriptExecutionResult(
            outcome: outcome,
            exitCode: exitCode,
            durationSeconds: duration,
            outputSummary: summary,
            outputDetail: detail
        ))
    }
}
