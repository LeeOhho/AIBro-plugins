import Darwin
import Foundation

// MARK: - Locale & Options

public enum TriggerLocale: String, Codable, Equatable, Sendable {
    case zhHans = "zh-Hans"
    case en = "en"

    public init(raw: String?) {
        let lower = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower.hasPrefix("en") {
            self = .en
        } else {
            self = .zhHans
        }
    }

    public func t(_ zh: String, _ en: String) -> String {
        self == .en ? en : zh
    }
}

public enum TriggerNotifyMode: String, Codable, Equatable, Sendable, CaseIterable {
    case failuresOnly
    case all
    case silent

    public init(rawOption: Any?) {
        if let raw = rawOption as? String, let parsed = TriggerNotifyMode(rawValue: raw) {
            self = parsed
        } else {
            self = .failuresOnly
        }
    }
}

// MARK: - Target Kinds, Execution & Schedule Modes

public enum TriggerTargetKind: String, Codable, Equatable, Hashable, Sendable, CaseIterable {
    case script
    case application
    case openItem
    case shellCommand
    case url
    case shortcut

    public func title(locale: TriggerLocale) -> String {
        switch self {
        case .script: locale.t("本地脚本（.sh / .py / .workflow 等）", "Local Script (.sh / .py / .workflow)")
        case .application: locale.t("启动 macOS 应用（.app）", "Launch macOS App (.app)")
        case .openItem: locale.t("打开文件或文件夹", "Open File or Folder")
        case .shellCommand: locale.t("自定义 Shell 命令", "Inline Shell Command")
        case .url: locale.t("打开网址 / URL Scheme", "Open URL / Deep Link")
        case .shortcut: locale.t("运行 Apple 快捷指令", "Run Apple Shortcut")
        }
    }

    public func shortLabel(locale: TriggerLocale) -> String {
        switch self {
        case .script: locale.t("脚本", "Script")
        case .application: locale.t("应用", "App")
        case .openItem: locale.t("打开", "Open")
        case .shellCommand: locale.t("命令", "Command")
        case .url: locale.t("网址", "URL")
        case .shortcut: locale.t("快捷指令", "Shortcut")
        }
    }

    public var isFileBased: Bool {
        switch self {
        case .script, .application, .openItem:
            return true
        case .shellCommand, .url, .shortcut:
            return false
        }
    }
}

public enum AppLaunchMode: String, Codable, Equatable, Hashable, Sendable, CaseIterable {
    case normal
    case background
    case newInstance

    public func title(locale: TriggerLocale) -> String {
        switch self {
        case .normal: locale.t("启动并置前（默认）", "Launch & Activate (Default)")
        case .background: locale.t("后台静默启动（不抢焦点）", "Background (No Focus Steal)")
        case .newInstance: locale.t("新建独立实例", "New Instance")
        }
    }

    public func shortLabel(locale: TriggerLocale) -> String {
        switch self {
        case .normal: locale.t("前台启动", "Foreground")
        case .background: locale.t("后台启动", "Background")
        case .newInstance: locale.t("新实例", "New Instance")
        }
    }
}

public enum OpenItemMode: String, Codable, Equatable, Hashable, Sendable, CaseIterable {
    case openDefault
    case revealInFinder

    public func title(locale: TriggerLocale) -> String {
        switch self {
        case .openDefault: locale.t("用默认或指定应用打开（模拟双击）", "Open with Default or Specified App")
        case .revealInFinder: locale.t("在访达中定位显示", "Reveal in Finder")
        }
    }

    public func shortLabel(locale: TriggerLocale) -> String {
        switch self {
        case .openDefault: locale.t("打开", "Open")
        case .revealInFinder: locale.t("访达显示", "Reveal")
        }
    }
}

public enum ScriptRunMode: String, Codable, Equatable, Hashable, Sendable, CaseIterable {
    case auto
    case terminal
    case systemOpen
    case zshLogin
    case bash
    case python3
    case node
    case osascript
    case direct

    public func title(locale: TriggerLocale) -> String {
        switch self {
        case .auto: locale.t("后台静默自动识别（推荐）", "Background Auto Detect (Recommended)")
        case .terminal: locale.t("在终端窗口运行（模拟双击）", "Run in Terminal Window")
        case .systemOpen: locale.t("按系统默认/指定应用打开", "Open with Default / Specified App")
        case .zshLogin: locale.t("后台 Zsh 登录环境", "Background Zsh Login Shell")
        case .bash: locale.t("后台 Bash", "Background Bash")
        case .python3: locale.t("后台 Python 3", "Background Python 3")
        case .node: locale.t("后台 Node.js", "Background Node.js")
        case .osascript: locale.t("后台 AppleScript (osascript)", "Background AppleScript (osascript)")
        case .direct: locale.t("后台直接执行（需 +x）", "Background Direct Executable (+x)")
        }
    }

    public func shortLabel(locale: TriggerLocale) -> String {
        switch self {
        case .auto: locale.t("自动", "Auto")
        case .terminal: locale.t("终端", "Terminal")
        case .systemOpen: locale.t("默认打开", "Open")
        case .zshLogin: "Zsh"
        case .bash: "Bash"
        case .python3: "Python"
        case .node: "Node"
        case .osascript: "AppleScript"
        case .direct: locale.t("直接", "Direct")
        }
    }

    public static var shellCommandChoices: [ScriptRunMode] {
        [.auto, .terminal, .zshLogin, .bash, .osascript, .python3, .node]
    }
}

public enum WorkingDirectoryMode: String, Codable, Equatable, Hashable, Sendable, CaseIterable {
    case scriptDir
    case home

    public func title(locale: TriggerLocale) -> String {
        switch self {
        case .scriptDir: locale.t("脚本所在目录（推荐）", "Script Folder (Recommended)")
        case .home: locale.t("用户主目录 (~)", "Home Directory (~)")
        }
    }
}

public enum TriggerScheduleKind: String, Codable, Equatable, Hashable, Sendable, CaseIterable {
    case manual
    case interval
    case daily
    case workdays
    case weekly
    case monthly
    case once
    case cron
    case onWake
    case onLaunch
    case fileWatch

    public func title(locale: TriggerLocale) -> String {
        switch self {
        case .manual: locale.t("仅手动触发", "Manual Only")
        case .interval: locale.t("每隔固定间隔", "Every Interval")
        case .daily: locale.t("每天定时", "Daily")
        case .workdays: locale.t("工作日定时（周一至周五）", "Weekdays (Mon–Fri)")
        case .weekly: locale.t("每周指定星期", "Selected Weekdays")
        case .monthly: locale.t("每月指定日期", "Monthly Days")
        case .once: locale.t("一次性定时", "One-Time Schedule")
        case .cron: locale.t("Cron 表达式（5 段）", "Cron Expression (5-Field)")
        case .onWake: locale.t("Mac 休眠唤醒时", "On Mac Wake")
        case .onLaunch: locale.t("AI Bro 启动时", "On AI Bro Launch")
        case .fileWatch: locale.t("文件 / 目录变更时", "On File / Folder Change")
        }
    }

    public var isEventDriven: Bool {
        switch self {
        case .onWake, .onLaunch, .fileWatch:
            return true
        case .manual, .interval, .daily, .workdays, .weekly, .monthly, .once, .cron:
            return false
        }
    }

    public var isTimed: Bool {
        self != .manual && !isEventDriven
    }
}

public struct TriggerSchedule: Codable, Equatable, Hashable, Sendable {
    public var kind: TriggerScheduleKind
    public var enabled: Bool
    /// Minutes since midnight (`0...1439`) for `daily`, `workdays`, `weekly`, `monthly`.
    public var timeMinutes: Int?
    /// Interval in minutes (`1...1440`) for `interval`.
    public var intervalMinutes: Int?
    /// ISO weekdays (`1 = Mon ... 7 = Sun`) for `weekly`.
    public var weekdays: [Int]
    /// Days of month (`1...31`, or `-1` for last day of month) for `monthly`.
    public var monthDays: [Int]
    /// Exact timestamp for `once`.
    public var onceAt: Date?
    /// Standard 5-field cron expression for `cron`.
    public var cronExpression: String?
    /// Normalized file or folder path monitored for `fileWatch`.
    public var watchPath: String?
    public var updatedAt: Date
    public var lastScheduledAt: Date?

    public init(
        kind: TriggerScheduleKind = .manual,
        enabled: Bool = true,
        timeMinutes: Int? = nil,
        intervalMinutes: Int? = nil,
        weekdays: [Int] = [],
        monthDays: [Int] = [],
        onceAt: Date? = nil,
        cronExpression: String? = nil,
        watchPath: String? = nil,
        updatedAt: Date = .now,
        lastScheduledAt: Date? = nil
    ) {
        self.kind = kind
        self.enabled = enabled
        self.timeMinutes = timeMinutes
        self.intervalMinutes = intervalMinutes
        self.weekdays = TriggerWeekdays.sanitize(weekdays)
        self.monthDays = TriggerMonthDays.sanitize(monthDays)
        self.onceAt = onceAt
        self.cronExpression = cronExpression
        self.watchPath = watchPath
        self.updatedAt = updatedAt
        self.lastScheduledAt = lastScheduledAt
    }

    private enum CodingKeys: String, CodingKey {
        case kind, enabled, timeMinutes, intervalMinutes, weekdays
        case monthDays, onceAt, cronExpression, watchPath
        case updatedAt, lastScheduledAt
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        kind = try c.decodeIfPresent(TriggerScheduleKind.self, forKey: .kind) ?? .manual
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        timeMinutes = try c.decodeIfPresent(Int.self, forKey: .timeMinutes)
        intervalMinutes = try c.decodeIfPresent(Int.self, forKey: .intervalMinutes)
        weekdays = TriggerWeekdays.sanitize(try c.decodeIfPresent([Int].self, forKey: .weekdays) ?? [])
        monthDays = TriggerMonthDays.sanitize(try c.decodeIfPresent([Int].self, forKey: .monthDays) ?? [])
        onceAt = try c.decodeIfPresent(Date.self, forKey: .onceAt)
        cronExpression = try c.decodeIfPresent(String.self, forKey: .cronExpression)
        watchPath = try c.decodeIfPresent(String.self, forKey: .watchPath)
        updatedAt = try c.decodeIfPresent(Date.self, forKey: .updatedAt) ?? .now
        lastScheduledAt = try c.decodeIfPresent(Date.self, forKey: .lastScheduledAt)
    }

    public var isArmed: Bool {
        kind != .manual && enabled
    }

    public func summary(
        locale: TriggerLocale,
        homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path,
        calendar: Calendar = .current
    ) -> String {
        guard kind != .manual else {
            return locale.t("仅手动触发", "Manual only")
        }
        let core: String
        switch kind {
        case .manual:
            core = locale.t("仅手动触发", "Manual only")
        case .interval:
            let mins = max(1, intervalMinutes ?? 60)
            core = locale.t(
                "每 \(TriggerTimeHelper.formatInterval(minutes: mins, locale: locale))",
                "Every \(TriggerTimeHelper.formatInterval(minutes: mins, locale: locale))"
            )
        case .daily:
            let clock = TriggerTimeHelper.formatClockMinutes(timeMinutes ?? 540)
            core = locale.t("每天 \(clock)", "Daily \(clock)")
        case .workdays:
            let clock = TriggerTimeHelper.formatClockMinutes(timeMinutes ?? 540)
            core = locale.t("工作日 \(clock)", "Weekdays \(clock)")
        case .weekly:
            let clock = TriggerTimeHelper.formatClockMinutes(timeMinutes ?? 540)
            let days = TriggerWeekdays.summary(weekdays, locale: locale)
            core = "\(days) \(clock)"
        case .monthly:
            let clock = TriggerTimeHelper.formatClockMinutes(timeMinutes ?? 540)
            let days = TriggerMonthDays.summary(monthDays, locale: locale)
            core = locale.t("每月 \(days) \(clock)", "Monthly \(days) \(clock)")
        case .once:
            if let onceAt {
                let ts = TriggerTimeHelper.formatMonthDayClock(onceAt, calendar: calendar)
                core = locale.t("一次性 \(ts)", "Once \(ts)")
            } else {
                core = locale.t("一次性定时", "One-time")
            }
        case .cron:
            let expr = cronExpression ?? "* * * * *"
            core = "Cron \(expr)"
        case .onWake:
            core = locale.t("唤醒时自动触发", "On Mac wake")
        case .onLaunch:
            core = locale.t("启动时自动触发", "On launch")
        case .fileWatch:
            if let watchPath, !watchPath.isEmpty {
                let short = TriggerPathHelper.abbreviateHome(watchPath, homeDirectory: homeDirectory)
                let label = short.count <= 24 ? short : URL(fileURLWithPath: watchPath).lastPathComponent
                core = locale.t("监听变更 · \(label)", "Watch · \(label)")
            } else {
                core = locale.t("文件变更触发", "File watch")
            }
        }
        if !enabled {
            return locale.t("\(core)（已停用）", "\(core) (Off)")
        }
        return core
    }
}

// MARK: - Trigger Record & Execution Logs

public enum TriggerRunSource: String, Codable, Equatable, Hashable, Sendable {
    case manual
    case scheduled
    case onWake
    case onLaunch
    case fileWatch

    public func label(locale: TriggerLocale) -> String {
        switch self {
        case .manual: locale.t("手动", "Manual")
        case .scheduled: locale.t("定时", "Scheduled")
        case .onWake: locale.t("唤醒", "Wake")
        case .onLaunch: locale.t("启动", "Launch")
        case .fileWatch: locale.t("文件变更", "File Watch")
        }
    }
}

public enum TriggerRunOutcome: String, Codable, Equatable, Hashable, Sendable {
    case succeeded
    case failed
    case timedOut
    case stopped
    case missingFile
    case launchError
    case missedDuringSleep
    case skippedOverlap

    public var isError: Bool {
        switch self {
        case .failed, .timedOut, .missingFile, .launchError:
            return true
        case .succeeded, .stopped, .missedDuringSleep, .skippedOverlap:
            return false
        }
    }

    public func shortStatus(exitCode: Int32?, durationSeconds: Double?, locale: TriggerLocale) -> String {
        switch self {
        case .succeeded:
            if let durationSeconds {
                return locale.t("成功 \(TriggerTimeHelper.formatDuration(durationSeconds))", "OK \(TriggerTimeHelper.formatDuration(durationSeconds))")
            }
            return locale.t("成功", "OK")
        case .failed:
            if let exitCode {
                return locale.t("退出码 \(exitCode)", "Exit \(exitCode)")
            }
            return locale.t("失败", "Failed")
        case .timedOut:
            return locale.t("已超时", "Timed Out")
        case .stopped:
            return locale.t("已停止", "Stopped")
        case .missingFile:
            return locale.t("文件缺失", "Missing")
        case .launchError:
            return locale.t("启动失败", "Launch Err")
        case .missedDuringSleep:
            return locale.t("休眠跳过", "Sleep Skip")
        case .skippedOverlap:
            return locale.t("运行中跳过", "Busy Skip")
        }
    }
}

public struct CustomScriptTrigger: Codable, Equatable, Hashable, Sendable, Identifiable {
    public let id: String
    public var name: String
    public var targetKind: TriggerTargetKind
    /// Local path for `.script`, `.application`, `.openItem`.
    public var scriptPath: String
    /// Inline shell/AppleScript snippet for `.shellCommand`, URL for `.url`, shortcut name for `.shortcut`.
    public var commandOrURL: String
    public var runMode: ScriptRunMode
    public var appLaunchMode: AppLaunchMode
    public var openItemMode: OpenItemMode
    /// Optional app name or `.app` path passed to `/usr/bin/open -a` (for `.openItem`, `.url`, `.terminal`, `.systemOpen`).
    public var openWithApp: String
    public var arguments: String
    public var workingDirectoryMode: WorkingDirectoryMode
    /// Optional explicit working directory overriding `workingDirectoryMode` for `.script` and `.shellCommand`.
    public var customWorkingDirectory: String
    /// Optional newline-separated non-sensitive `KEY=VALUE` environment overrides for `.script` and `.shellCommand`.
    public var customEnvironment: String
    /// When `true`, manual clicks prompt a confirmation modal before executing.
    public var confirmBeforeRun: Bool
    public var timeoutSeconds: Int
    public var schedule: TriggerSchedule
    public var showInMenuBar: Bool
    public var createdAt: Date
    public var updatedAt: Date
    public var lastRunAt: Date?
    public var lastOutcome: TriggerRunOutcome?
    public var lastExitCode: Int32?
    public var lastDurationSeconds: Double?
    public var lastOutputSummary: String?

    var needsRunConsent: Bool {
        confirmBeforeRun || targetKind == .script || targetKind == .shellCommand || targetKind == .shortcut
    }

    public static let defaultTimeoutSeconds = 300
    public static let maxTimeoutSeconds = 86_400

    public init(
        id: String,
        name: String = "",
        targetKind: TriggerTargetKind = .script,
        scriptPath: String = "",
        commandOrURL: String = "",
        runMode: ScriptRunMode = .auto,
        appLaunchMode: AppLaunchMode = .normal,
        openItemMode: OpenItemMode = .openDefault,
        openWithApp: String = "",
        arguments: String = "",
        workingDirectoryMode: WorkingDirectoryMode = .scriptDir,
        customWorkingDirectory: String = "",
        customEnvironment: String = "",
        confirmBeforeRun: Bool = false,
        timeoutSeconds: Int = CustomScriptTrigger.defaultTimeoutSeconds,
        schedule: TriggerSchedule = TriggerSchedule(),
        showInMenuBar: Bool = true,
        createdAt: Date = .now,
        updatedAt: Date = .now,
        lastRunAt: Date? = nil,
        lastOutcome: TriggerRunOutcome? = nil,
        lastExitCode: Int32? = nil,
        lastDurationSeconds: Double? = nil,
        lastOutputSummary: String? = nil
    ) {
        self.id = id
        self.name = name
        self.targetKind = targetKind
        self.scriptPath = scriptPath
        self.commandOrURL = commandOrURL
        self.runMode = runMode
        self.appLaunchMode = appLaunchMode
        self.openItemMode = openItemMode
        self.openWithApp = openWithApp
        self.arguments = arguments
        self.workingDirectoryMode = workingDirectoryMode
        self.customWorkingDirectory = customWorkingDirectory
        self.customEnvironment = customEnvironment
        self.confirmBeforeRun = confirmBeforeRun
        self.timeoutSeconds = max(0, min(Self.maxTimeoutSeconds, timeoutSeconds))
        self.schedule = schedule
        self.showInMenuBar = showInMenuBar
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.lastRunAt = lastRunAt
        self.lastOutcome = lastOutcome
        self.lastExitCode = lastExitCode
        self.lastDurationSeconds = lastDurationSeconds
        self.lastOutputSummary = lastOutputSummary
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, targetKind, scriptPath, commandOrURL, runMode, appLaunchMode
        case openItemMode, openWithApp, arguments, workingDirectoryMode
        case customWorkingDirectory, customEnvironment, confirmBeforeRun
        case timeoutSeconds, schedule, showInMenuBar
        case createdAt, updatedAt, lastRunAt, lastOutcome, lastExitCode
        case lastDurationSeconds, lastOutputSummary
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        targetKind = try c.decodeIfPresent(TriggerTargetKind.self, forKey: .targetKind) ?? .script
        scriptPath = try c.decodeIfPresent(String.self, forKey: .scriptPath) ?? ""
        commandOrURL = try c.decodeIfPresent(String.self, forKey: .commandOrURL) ?? ""
        runMode = try c.decodeIfPresent(ScriptRunMode.self, forKey: .runMode) ?? .auto
        appLaunchMode = try c.decodeIfPresent(AppLaunchMode.self, forKey: .appLaunchMode) ?? .normal
        openItemMode = try c.decodeIfPresent(OpenItemMode.self, forKey: .openItemMode) ?? .openDefault
        openWithApp = try c.decodeIfPresent(String.self, forKey: .openWithApp) ?? ""
        arguments = try c.decodeIfPresent(String.self, forKey: .arguments) ?? ""
        workingDirectoryMode = try c.decodeIfPresent(WorkingDirectoryMode.self, forKey: .workingDirectoryMode) ?? .scriptDir
        customWorkingDirectory = try c.decodeIfPresent(String.self, forKey: .customWorkingDirectory) ?? ""
        customEnvironment = try c.decodeIfPresent(String.self, forKey: .customEnvironment) ?? ""
        confirmBeforeRun = try c.decodeIfPresent(Bool.self, forKey: .confirmBeforeRun) ?? false
        let rawTimeout = try c.decodeIfPresent(Int.self, forKey: .timeoutSeconds) ?? Self.defaultTimeoutSeconds
        timeoutSeconds = max(0, min(Self.maxTimeoutSeconds, rawTimeout))
        schedule = try c.decodeIfPresent(TriggerSchedule.self, forKey: .schedule) ?? TriggerSchedule()
        showInMenuBar = try c.decodeIfPresent(Bool.self, forKey: .showInMenuBar) ?? true
        createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt) ?? .now
        updatedAt = try c.decodeIfPresent(Date.self, forKey: .updatedAt) ?? .now
        lastRunAt = try c.decodeIfPresent(Date.self, forKey: .lastRunAt)
        lastOutcome = try c.decodeIfPresent(TriggerRunOutcome.self, forKey: .lastOutcome)
        lastExitCode = try c.decodeIfPresent(Int32.self, forKey: .lastExitCode)
        lastDurationSeconds = try c.decodeIfPresent(Double.self, forKey: .lastDurationSeconds)
        lastOutputSummary = try c.decodeIfPresent(String.self, forKey: .lastOutputSummary)
    }

    public var displayName: String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            return trimmed
        }
        switch targetKind {
        case .application:
            let last = URL(fileURLWithPath: scriptPath).lastPathComponent
            if last.lowercased().hasSuffix(".app") && last.count > 4 {
                return String(last.dropLast(4))
            }
            return last.isEmpty ? scriptPath : last
        case .script, .openItem:
            return TriggerPathHelper.defaultDisplayName(for: scriptPath)
        case .url:
            if let parsed = URL(string: commandOrURL), let host = parsed.host, !host.isEmpty {
                return host
            }
            return String(commandOrURL.prefix(28))
        case .shortcut:
            return commandOrURL.trimmingCharacters(in: .whitespacesAndNewlines)
        case .shellCommand:
            let firstLine = commandOrURL
                .split(whereSeparator: \.isNewline)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .first { !$0.isEmpty && !$0.hasPrefix("#") } ?? commandOrURL
            if firstLine.count <= 28 {
                return firstLine
            }
            return String(firstLine.prefix(27)) + "…"
        }
    }

    public var symbolName: String {
        switch targetKind {
        case .application:
            return "macwindow"
        case .url:
            return "link"
        case .shortcut:
            return "command"
        case .shellCommand:
            return runMode == .osascript ? "gearshape" : "terminal"
        case .openItem:
            let ext = URL(fileURLWithPath: scriptPath).pathExtension.lowercased()
            if TriggerPathHelper.webBookmarkExtensions.contains(ext) {
                return "link"
            }
            var isDir: ObjCBool = false
            if !scriptPath.isEmpty, FileManager.default.fileExists(atPath: scriptPath, isDirectory: &isDir), isDir.boolValue {
                return "folder"
            }
            return "doc"
        case .script:
            return TriggerPathHelper.symbolName(for: scriptPath, runMode: runMode)
        }
    }

    public func targetDescription(homeDirectory: String) -> String {
        switch targetKind {
        case .script, .application, .openItem:
            return TriggerPathHelper.abbreviateHome(scriptPath, homeDirectory: homeDirectory)
        case .url:
            return commandOrURL
        case .shortcut:
            return "shortcuts://\(commandOrURL)"
        case .shellCommand:
            let first = commandOrURL
                .split(whereSeparator: \.isNewline)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .first { !$0.isEmpty } ?? commandOrURL
            return first.count <= 64 ? first : String(first.prefix(63)) + "…"
        }
    }
}

public struct TriggerExecutionLogEntry: Codable, Equatable, Hashable, Sendable, Identifiable {
    public let id: String
    public let timestamp: Date
    public let scriptID: String
    public let scriptName: String
    public let source: TriggerRunSource
    public let outcome: TriggerRunOutcome
    public let exitCode: Int32?
    public let durationSeconds: Double?
    public let outputSummary: String?
    public let outputDetail: String?

    public init(
        id: String = UUID().uuidString,
        timestamp: Date,
        scriptID: String,
        scriptName: String,
        source: TriggerRunSource,
        outcome: TriggerRunOutcome,
        exitCode: Int32? = nil,
        durationSeconds: Double? = nil,
        outputSummary: String? = nil,
        outputDetail: String? = nil
    ) {
        self.id = id
        self.timestamp = timestamp
        self.scriptID = scriptID
        self.scriptName = scriptName
        self.source = source
        self.outcome = outcome
        self.exitCode = exitCode
        self.durationSeconds = durationSeconds
        self.outputSummary = outputSummary
        self.outputDetail = outputDetail
    }

    private enum CodingKeys: String, CodingKey {
        case id, timestamp, scriptID, scriptName, source, outcome
        case exitCode, durationSeconds, outputSummary, outputDetail
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? UUID().uuidString
        timestamp = try c.decode(Date.self, forKey: .timestamp)
        scriptID = try c.decode(String.self, forKey: .scriptID)
        scriptName = try c.decode(String.self, forKey: .scriptName)
        source = try c.decodeIfPresent(TriggerRunSource.self, forKey: .source) ?? .manual
        outcome = try c.decode(TriggerRunOutcome.self, forKey: .outcome)
        exitCode = try c.decodeIfPresent(Int32.self, forKey: .exitCode)
        durationSeconds = try c.decodeIfPresent(Double.self, forKey: .durationSeconds)
        outputSummary = try c.decodeIfPresent(String.self, forKey: .outputSummary)
        outputDetail = try c.decodeIfPresent(String.self, forKey: .outputDetail)
    }
}

public struct CustomTriggersConfig: Codable, Equatable, Sendable {
    public var schemaVersion: Int
    public var scripts: [CustomScriptTrigger]
    public var globalPaused: Bool
    public var firedSlots: [String: Date]
    public var logs: [TriggerExecutionLogEntry]
    public var lastTickAt: Date?

    public init(
        schemaVersion: Int = 2,
        scripts: [CustomScriptTrigger] = [],
        globalPaused: Bool = false,
        firedSlots: [String: Date] = [:],
        logs: [TriggerExecutionLogEntry] = [],
        lastTickAt: Date? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.scripts = scripts
        self.globalPaused = globalPaused
        self.firedSlots = firedSlots
        self.logs = logs
        self.lastTickAt = lastTickAt
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion, scripts, globalPaused, firedSlots, logs, lastTickAt
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try c.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
        scripts = try c.decodeIfPresent([CustomScriptTrigger].self, forKey: .scripts) ?? []
        globalPaused = try c.decodeIfPresent(Bool.self, forKey: .globalPaused) ?? false
        firedSlots = try c.decodeIfPresent([String: Date].self, forKey: .firedSlots) ?? [:]
        logs = try c.decodeIfPresent([TriggerExecutionLogEntry].self, forKey: .logs) ?? []
        lastTickAt = try c.decodeIfPresent(Date.self, forKey: .lastTickAt)
    }
}

// MARK: - Runtime Banner & Active Run Info

public struct TriggerStatusBanner: Equatable, Sendable {
    public let title: String
    public let message: String
    public let tone: String
    public let actionID: String?
    public let actionTitle: String?

    public init(
        title: String,
        message: String,
        tone: String = "neutral",
        actionID: String? = nil,
        actionTitle: String? = nil
    ) {
        self.title = title
        self.message = message
        self.tone = tone
        self.actionID = actionID
        self.actionTitle = actionTitle
    }
}

public struct ActiveScriptRunInfo: Equatable, Sendable {
    public let runID: String
    public let scriptID: String
    public let scriptName: String
    public let source: TriggerRunSource
    public let startedAt: Date
}

// MARK: - Validation Errors (Fully Bilingual, Zero Hardcoded Chinese)

public enum TriggerPathErrorReason: Equatable, Sendable {
    case controlCharacters
    case mustBeAbsolute(String)
}

public enum TriggerArgumentErrorReason: Equatable, Sendable {
    case trailingEscape
    case unclosedQuote
}

public enum TriggerValidationError: Error, Equatable, Sendable {
    case saveFailed
    case emptyPath
    case invalidPath(TriggerPathErrorReason)
    case directoryNotSupported(String)
    case invalidApplicationBundle(String)
    case unsupportedNonScriptFile(String)
    case emptyCommandOrURL(TriggerTargetKind)
    case invalidURL(String)
    case duplicateTarget(String)
    case scriptNotFound
    case maxScriptsReached(Int)
    case invalidArguments(TriggerArgumentErrorReason)
    case invalidEnvironment(String)
    case invalidWorkingDirectory(String)
    case invalidTimeout(String)
    case invalidScheduleTime(String?)
    case invalidScheduleInterval(String?)
    case invalidScheduleWeekdays(String?)
    case invalidScheduleMonthDays(String?)
    case invalidScheduleOnceDate(String?)
    case invalidCronExpression(String?)
    case invalidWatchPath(String?)

    public func localizedMessage(locale: TriggerLocale) -> String {
        switch self {
        case .saveFailed:
            return locale.t("未能保存，请重试。", "Could not save. Try again.")
        case .emptyPath:
            return locale.t("请选择或填写有效的文件路径。", "Choose or enter a valid file path.")
        case let .invalidPath(reason):
            switch reason {
            case .controlCharacters:
                return locale.t("路径包含非法控制字符。", "Path contains invalid control characters.")
            case let .mustBeAbsolute(raw):
                return locale.t("路径必须以 / 或 ~ 开头：\(raw)", "Path must start with / or ~: \(raw)")
            }
        case let .directoryNotSupported(path):
            return locale.t(
                "「\(path)」是文件夹；如需打开目录，请点击「新建触发」选择「打开文件或文件夹」。",
                "\"\(path)\" is a folder. Use New Trigger -> Open File or Folder to open directories."
            )
        case let .invalidApplicationBundle(path):
            return locale.t("「\(path)」不是有效的 macOS .app 应用包。", "\"\(path)\" is not a valid macOS .app bundle.")
        case let .unsupportedNonScriptFile(ext):
            return locale.t(
                "「.\(ext)」不是可执行脚本或应用；如需打开文档，请用「新建触发」选「打开文件或文件夹」。",
                "\".\(ext)\" is not a script or .app. Use New Trigger -> Open File or Folder to open documents."
            )
        case let .emptyCommandOrURL(kind):
            switch kind {
            case .shellCommand:
                return locale.t("请填写要执行的 Shell 命令。", "Enter a shell command to run.")
            case .url:
                return locale.t("请填写要打开的网址或 URL Scheme。", "Enter a URL or app URL scheme.")
            case .shortcut:
                return locale.t("请填写 Apple 快捷指令名称。", "Enter an Apple Shortcut name.")
            default:
                return locale.t("请填写有效的触发目标。", "Enter a valid trigger target.")
            }
        case let .invalidURL(raw):
            return locale.t(
                "网址格式无效「\(raw)」，请使用 https:// 或应用协议（如 obsidian://）。",
                "Invalid URL \"\(raw)\". Use https:// or an app scheme such as obsidian://."
            )
        case let .duplicateTarget(name):
            return locale.t("该触发项已存在：「\(name)」。", "This trigger already exists as \"\(name)\".")
        case .scriptNotFound:
            return locale.t("未找到该触发项记录。", "Trigger entry not found.")
        case let .maxScriptsReached(limit):
            return locale.t("最多可保存 \(limit) 个触发项。", "Up to \(limit) triggers can be saved.")
        case let .invalidArguments(reason):
            switch reason {
            case .trailingEscape:
                return locale.t("启动参数末尾转义符不完整。", "Invalid arguments: trailing backslash escape.")
            case .unclosedQuote:
                return locale.t("启动参数引号未闭合。", "Invalid arguments: unclosed quote.")
            }
        case let .invalidEnvironment(line):
            return locale.t(
                "环境变量格式有误「\(line)」，请每行填写 KEY=VALUE（禁止 DYLD_ 前缀）。",
                "Invalid environment entry \"\(line)\". Use one KEY=VALUE per line (DYLD_* disallowed)."
            )
        case let .invalidWorkingDirectory(raw):
            return locale.t(
                "工作目录「\(raw)」无效，请填写以 / 或 ~ 开头的目录路径。",
                "Invalid working directory \"\(raw)\". Enter an absolute path starting with / or ~."
            )
        case let .invalidTimeout(raw):
            return locale.t(
                "超时时间「\(raw)」无效，请填 0（不限时）或 1s–24h（如 300、5m）。",
                "Invalid timeout \"\(raw)\". Enter 0 (no limit) or 1s–24h (e.g. 300, 5m)."
            )
        case let .invalidScheduleTime(raw):
            let shown = raw.flatMap { $0.isEmpty ? nil : $0 } ?? locale.t("空", "empty")
            return locale.t("触发时刻「\(shown)」无效，请使用 HH:mm（如 09:00）。", "Invalid time \"\(shown)\". Use HH:mm (e.g. 09:00).")
        case let .invalidScheduleInterval(raw):
            let shown = raw.flatMap { $0.isEmpty ? nil : $0 } ?? locale.t("空", "empty")
            return locale.t("触发间隔「\(shown)」无效，请填 1m–24h（如 30m 或 2h）。", "Invalid interval \"\(shown)\". Enter 1m–24h (e.g. 30m or 2h).")
        case let .invalidScheduleWeekdays(raw):
            let shown = raw.flatMap { $0.isEmpty ? nil : $0 } ?? locale.t("空", "empty")
            return locale.t("指定星期「\(shown)」无效，请填 1–7 或星期名（如 1,3,5）。", "Invalid weekdays \"\(shown)\". Use 1–7 or names (e.g. 1,3,5 or Mon,Wed,Fri).")
        case let .invalidScheduleMonthDays(raw):
            let shown = raw.flatMap { $0.isEmpty ? nil : $0 } ?? locale.t("空", "empty")
            return locale.t("每月日期「\(shown)」无效，请填 1–31 或「月末」（如 1,15,月末）。", "Invalid days \"\(shown)\". Enter 1–31 or last (e.g. 1,15,last).")
        case let .invalidScheduleOnceDate(raw):
            let shown = raw.flatMap { $0.isEmpty ? nil : $0 } ?? locale.t("空", "empty")
            return locale.t("一次性时间「\(shown)」无效，请填 YYYY-MM-DD HH:mm 或 HH:mm。", "Invalid one-time date \"\(shown)\". Use YYYY-MM-DD HH:mm or HH:mm.")
        case let .invalidCronExpression(raw):
            let shown = raw.flatMap { $0.isEmpty ? nil : $0 } ?? locale.t("空", "empty")
            return locale.t("Cron 表达式「\(shown)」无效，请填 5 段标准格式（如 */15 9-18 * * 1-5）。", "Invalid 5-field cron \"\(shown)\" (e.g. */15 9-18 * * 1-5).")
        case let .invalidWatchPath(raw):
            let shown = raw.flatMap { $0.isEmpty ? nil : $0 } ?? locale.t("空", "empty")
            return locale.t("监听路径「\(shown)」无效，请填写以 / 或 ~ 开头的路径。", "Invalid watch path \"\(shown)\". Enter an absolute path starting with / or ~.")
        }
    }
}

// MARK: - Path, Argument, Output & Time Helpers

public enum TriggerPathHelper {
    /// Known script & runnable bundle extensions.
    public static let knownScriptExtensions: Set<String> = [
        "sh", "zsh", "bash", "command",
        "py", "js", "mjs", "cjs", "ts", "mts", "rb", "pl", "php", "swift",
        "scpt", "scptd", "applescript", "jxa",
        "workflow",
    ]

    /// macOS bundle packages that appear as directories on disk but are directly executable/launchable.
    public static let packageDirectoryExtensions: Set<String> = [
        "app", "workflow", "scptd",
    ]

    /// Web shortcut files opened directly via `/usr/bin/open`.
    public static let webBookmarkExtensions: Set<String> = [
        "webloc", "inetloc",
    ]

    /// Extensions that are non-script media, document, text/config, or archive files.
    public static let nonScriptExtensions: Set<String> = [
        "png", "jpg", "jpeg", "gif", "webp", "heic", "heif", "bmp", "tiff", "tif", "svg", "ico", "icns",
        "mp4", "mov", "mkv", "avi", "webm", "mp3", "wav", "m4a", "flac", "aac",
        "pdf", "doc", "docx", "xls", "xlsx", "ppt", "pptx", "pages", "numbers", "key",
        "zip", "tar", "gz", "tgz", "bz2", "xz", "7z", "rar", "dmg", "iso", "pkg",
        "txt", "md", "markdown", "rtf", "json", "yaml", "yml", "toml", "xml",
        "csv", "tsv", "log", "ini", "conf", "env", "plist", "html", "htm", "css", "sql", "lock",
    ]

    public static func isApplicationBundlePath(_ path: String) -> Bool {
        URL(fileURLWithPath: path).pathExtension.lowercased() == "app"
    }

    public static func isRunnableScriptBundlePath(_ path: String) -> Bool {
        let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
        return ext == "workflow" || ext == "scptd"
    }

    public static func isWebBookmarkPath(_ path: String) -> Bool {
        webBookmarkExtensions.contains(URL(fileURLWithPath: path).pathExtension.lowercased())
    }

    /// Infers the appropriate `(TriggerTargetKind, ScriptRunMode)` when enrolling any file directly from Finder.
    /// - `.app` -> `.application`
    /// - `.command` -> `.script` with `.terminal` (matches Finder double-click in Terminal!)
    /// - Known script extensions, `#!` shebang, or `+x` executables -> `.script` with `.auto`
    /// - Any other document, media, archive, `.webloc`, `.dmg`, or Finder alias -> `.openItem` (safe Finder double-click via `/usr/bin/open`, never fed to zsh)
    public static func inferFinderEnrollment(for path: String) -> (kind: TriggerTargetKind, runMode: ScriptRunMode) {
        if isApplicationBundlePath(path) {
            return (.application, .auto)
        }
        let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
        if ext == "command" {
            return (.script, .terminal)
        }
        if knownScriptExtensions.contains(ext) {
            return (.script, .auto)
        }
        if webBookmarkExtensions.contains(ext) || (!ext.isEmpty && nonScriptExtensions.contains(ext)) {
            return (.openItem, .auto)
        }
        // Inspect file header / executable bit only for unknown or extensionless files
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: path, isDirectory: &isDir), !isDir.boolValue {
            if Darwin.access(path, X_OK) == 0 || fileStartsWithShebang(atPath: path) {
                return (.script, .auto)
            }
        }
        return (.openItem, .auto)
    }

    public static func inferTargetKindForFinderPath(_ path: String) -> TriggerTargetKind {
        inferFinderEnrollment(for: path).kind
    }

    private static func fileStartsWithShebang(atPath path: String) -> Bool {
        guard let handle = FileHandle(forReadingAtPath: path) else { return false }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: 64), !data.isEmpty, !data.contains(0),
              let text = String(data: data, encoding: .utf8) else {
            return false
        }
        let trimmed = text.hasPrefix("\u{FEFF}") ? String(text.dropFirst()) : text
        return trimmed.hasPrefix("#!")
    }

    public static func nonScriptExtensionIfDisallowed(for path: String) -> String? {
        let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
        guard !ext.isEmpty, nonScriptExtensions.contains(ext) else { return nil }
        return ext
    }

    public static func validateURL(_ raw: String) -> Result<String, TriggerValidationError> {
        let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else {
            return .failure(.emptyCommandOrURL(.url))
        }
        if cleaned.unicodeScalars.contains(where: { $0.value <= 0x20 || $0.value == 0x7F }) {
            return .failure(.invalidURL(cleaned))
        }
        guard let url = URL(string: cleaned),
              let scheme = url.scheme?.lowercased(),
              !scheme.isEmpty else {
            return .failure(.invalidURL(cleaned))
        }
        let blockedSchemes: Set<String> = ["javascript", "vbscript", "data"]
        guard !blockedSchemes.contains(scheme) else {
            return .failure(.invalidURL(cleaned))
        }
        if scheme == "http" || scheme == "https" {
            guard let host = url.host, !host.isEmpty else {
                return .failure(.invalidURL(cleaned))
            }
        }
        return .success(cleaned)
    }

    public static func parentFolderLabel(
        for path: String,
        homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path,
        locale: TriggerLocale
    ) -> String {
        let parent = URL(fileURLWithPath: path).deletingLastPathComponent().path
        let base = homeDirectory.hasSuffix("/") ? String(homeDirectory.dropLast()) : homeDirectory
        if parent == "/Applications" || parent == "/System/Applications" || parent == "\(base)/Applications" {
            return locale.t("应用程序", "Applications")
        }
        if parent == "\(base)/Desktop" {
            return locale.t("桌面", "Desktop")
        }
        if parent == "\(base)/Documents" {
            return locale.t("文稿", "Documents")
        }
        if parent == "\(base)/Downloads" {
            return locale.t("下载", "Downloads")
        }
        if parent == base {
            return "~"
        }
        let abbrev = abbreviateHome(parent, homeDirectory: base)
        if abbrev.count <= 22 {
            return abbrev
        }
        return URL(fileURLWithPath: parent).lastPathComponent
    }

    public static func normalizePath(
        _ raw: String,
        homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path
    ) -> Result<String, TriggerValidationError> {
        var cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.count >= 2 {
            if (cleaned.hasPrefix("\"") && cleaned.hasSuffix("\""))
                || (cleaned.hasPrefix("'") && cleaned.hasSuffix("'")) {
                cleaned = String(cleaned.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        guard !cleaned.isEmpty else {
            return .failure(.emptyPath)
        }
        if cleaned.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) {
            return .failure(.invalidPath(.controlCharacters))
        }
        if cleaned == "~" {
            cleaned = homeDirectory
        } else if cleaned.hasPrefix("~/") {
            let trimmedHome = homeDirectory.hasSuffix("/") ? String(homeDirectory.dropLast()) : homeDirectory
            cleaned = trimmedHome + String(cleaned.dropFirst())
        }
        guard cleaned.hasPrefix("/") else {
            return .failure(.invalidPath(.mustBeAbsolute(cleaned)))
        }
        let standardized = URL(fileURLWithPath: cleaned).standardizedFileURL.path
        guard !standardized.isEmpty, standardized != "/" else {
            return .failure(.invalidPath(.mustBeAbsolute(cleaned)))
        }
        return .success(standardized)
    }

    public static func abbreviateHome(
        _ path: String,
        homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path
    ) -> String {
        let base = homeDirectory.hasSuffix("/") ? String(homeDirectory.dropLast()) : homeDirectory
        if path == base {
            return "~"
        }
        if path.hasPrefix(base + "/") {
            return "~" + String(path.dropFirst(base.count))
        }
        return path
    }

    public static func defaultDisplayName(for path: String) -> String {
        let last = URL(fileURLWithPath: path).lastPathComponent
        return last.isEmpty ? path : last
    }

    public static func symbolName(for path: String, runMode: ScriptRunMode) -> String {
        switch runMode {
        case .python3, .node:
            return "chevron.left.forwardslash.chevron.right"
        case .osascript:
            return "gearshape"
        case .zshLogin, .bash, .terminal:
            return "terminal"
        case .systemOpen:
            return "arrow.up.forward.app"
        case .direct:
            return "bolt"
        case .auto:
            let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
            switch ext {
            case "sh", "zsh", "bash", "command":
                return "terminal"
            case "py", "js", "mjs", "cjs", "ts", "mts", "rb", "pl", "php", "swift":
                return "chevron.left.forwardslash.chevron.right"
            case "scpt", "scptd", "applescript", "jxa", "workflow":
                return "gearshape"
            case "app":
                return "macwindow"
            case "webloc", "inetloc":
                return "link"
            default:
                return "bolt"
            }
        }
    }
}

public enum TriggerArgumentParser {
    /// Splits a raw shell-style argument string into discrete argv tokens (supports single/double quotes and backslash escapes).
    public static func tokenize(_ raw: String) -> Result<[String], TriggerValidationError> {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .success([]) }

        var tokens: [String] = []
        var current = ""
        var inSingle = false
        var inDouble = false
        var escaping = false
        var hasActiveToken = false

        for ch in trimmed {
            if escaping {
                current.append(ch)
                escaping = false
                hasActiveToken = true
                continue
            }
            if inSingle {
                if ch == "'" {
                    inSingle = false
                } else {
                    current.append(ch)
                }
                hasActiveToken = true
                continue
            }
            if inDouble {
                if ch == "\"" {
                    inDouble = false
                } else if ch == "\\" {
                    escaping = true
                } else {
                    current.append(ch)
                }
                hasActiveToken = true
                continue
            }

            switch ch {
            case "\\":
                escaping = true
                hasActiveToken = true
            case "'":
                inSingle = true
                hasActiveToken = true
            case "\"":
                inDouble = true
                hasActiveToken = true
            case " ", "\t", "\n", "\r":
                if hasActiveToken {
                    tokens.append(current)
                    current = ""
                    hasActiveToken = false
                }
            default:
                current.append(ch)
                hasActiveToken = true
            }
        }

        if escaping {
            return .failure(.invalidArguments(.trailingEscape))
        }
        if inSingle || inDouble {
            return .failure(.invalidArguments(.unclosedQuote))
        }
        if hasActiveToken {
            tokens.append(current)
        }
        return .success(tokens)
    }
}

public enum TriggerEnvironmentParser {
    /// Parses newline-separated `KEY=VALUE` lines into validated non-secret environment variables.
    /// Blank lines and `#` comments are skipped; `DYLD_*` linker injection keys are blocked.
    public static func parse(_ raw: String) -> Result<[String: String], TriggerValidationError> {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .success([:]) }

        var env: [String: String] = [:]
        let lines = trimmed
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init)

        for rawLine in lines {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") {
                continue
            }
            guard let eqIdx = line.firstIndex(of: "=") else {
                return .failure(.invalidEnvironment(line))
            }
            let key = String(line[..<eqIdx]).trimmingCharacters(in: .whitespaces)
            var value = String(line[line.index(after: eqIdx)...]).trimmingCharacters(in: .whitespaces)
            if value.count >= 2,
               (value.hasPrefix("\"") && value.hasSuffix("\"")) || (value.hasPrefix("'") && value.hasSuffix("'")) {
                value = String(value.dropFirst().dropLast())
            }
            guard isValidEnvKey(key), !key.uppercased().hasPrefix("DYLD_") else {
                return .failure(.invalidEnvironment(line))
            }
            env[key] = value
        }
        return .success(env)
    }

    private static func isValidEnvKey(_ key: String) -> Bool {
        guard let first = key.unicodeScalars.first else { return false }
        let validStart = (first.value >= 65 && first.value <= 90)
            || (first.value >= 97 && first.value <= 122)
            || first == "_"
        guard validStart else { return false }
        return key.unicodeScalars.allSatisfy { sc in
            (sc.value >= 65 && sc.value <= 90)
                || (sc.value >= 97 && sc.value <= 122)
                || (sc.value >= 48 && sc.value <= 57)
                || sc == "_"
        }
    }
}

public enum TriggerOutputSanitizer {
    /// Strips ANSI escapes and summarizes the trailing output (up to 2 informative lines when helpful), bounded for row display.
    public static func summarize(_ raw: String, maxChars: Int = 160) -> String? {
        let lines = cleanedLines(raw)
        guard let last = lines.last else { return nil }
        let candidate: String
        if lines.count >= 2, last.count < 56 {
            let prev = lines[lines.count - 2]
            let combined = "\(prev) · \(last)"
            candidate = combined.count <= maxChars ? combined : last
        } else {
            candidate = last
        }
        if candidate.count <= maxChars {
            return candidate
        }
        return String(candidate.prefix(maxChars - 1)) + "…"
    }

    /// Returns a clean multi-line tail of captured output suitable for log detail inspection.
    public static func cleanTail(_ raw: String, maxChars: Int = 900) -> String? {
        let lines = cleanedLines(raw)
        guard !lines.isEmpty else { return nil }
        let joined = lines.suffix(12).joined(separator: "\n")
        if joined.count <= maxChars {
            return joined
        }
        return "…" + String(joined.suffix(maxChars - 1))
    }

    // Discard whole credential lines before clipping. A clipped secret may no
    // longer have its field name and cannot safely be identified downstream.
    private static let credentialLine = #"(?i)(?:authorization|(?:set-)?cookie|api[_-]?key|password|secret|token)["']?\s*[:=]|\bbearer\s+\S+|://[^\s/]+:[^\s/]+@"#

    private static func cleanedLines(_ raw: String) -> [String] {
        guard !raw.isEmpty else { return [] }
        let stripped = stripANSI(raw)
        return stripped
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: true)
            .map { line -> String in
                let filtered = String(line.unicodeScalars.filter { $0.value >= 0x20 && $0.value != 0x7F })
                guard filtered.range(of: credentialLine, options: .regularExpression) == nil else { return "" }
                return filtered.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            .filter { !$0.isEmpty }
    }

    private static func stripANSI(_ text: String) -> String {
        var result = ""
        result.reserveCapacity(text.count)
        let chars = Array(text)
        var i = 0
        while i < chars.count {
            if chars[i] == "\u{1B}", i + 1 < chars.count, chars[i + 1] == "[" {
                i += 2
                while i < chars.count {
                    let scalar = chars[i].unicodeScalars.first?.value ?? 0
                    i += 1
                    if scalar >= 0x40 && scalar <= 0x7E {
                        break
                    }
                }
            } else {
                result.append(chars[i])
                i += 1
            }
        }
        return result
    }
}

public enum TriggerWeekdays {
    public static let workdays: [Int] = [1, 2, 3, 4, 5]

    public static func sanitize(_ days: [Int]) -> [Int] {
        Array(Set(days.filter { (1...7).contains($0) })).sorted()
    }

    public static func isoWeekday(for date: Date, calendar: Calendar) -> Int {
        let apple = calendar.component(.weekday, from: date)
        return apple == 1 ? 7 : (apple - 1)
    }

    public static func parse(_ raw: String) -> [Int]? {
        let normalized = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "，", with: ",")
            .replacingOccurrences(of: "、", with: ",")
            .replacingOccurrences(of: "；", with: ",")
            .replacingOccurrences(of: ";", with: ",")
            .replacingOccurrences(of: "至", with: "-")
            .replacingOccurrences(of: "到", with: "-")
            .replacingOccurrences(of: "～", with: "-")
            .replacingOccurrences(of: "~", with: "-")
        guard !normalized.isEmpty else { return nil }

        let tokens = normalized
            .split(whereSeparator: { $0 == "," || $0 == " " || $0 == "\t" })
            .map(String.init)
            .filter { !$0.isEmpty }
        guard !tokens.isEmpty else { return nil }

        var result: [Int] = []
        for token in tokens {
            if token.contains("-") {
                let parts = token.split(separator: "-", omittingEmptySubsequences: false).map(String.init)
                guard parts.count == 2,
                      let start = parseSingle(parts[0]),
                      let end = parseSingle(parts[1]) else {
                    return nil
                }
                if start <= end {
                    result.append(contentsOf: start...end)
                } else {
                    result.append(contentsOf: start...7)
                    result.append(contentsOf: 1...end)
                }
            } else if let day = parseSingle(token) {
                result.append(day)
            } else {
                return nil
            }
        }
        let cleaned = sanitize(result)
        return cleaned.isEmpty ? nil : cleaned
    }

    private static func parseSingle(_ raw: String) -> Int? {
        let key = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch key {
        case "1", "一", "周一", "星期一", "礼拜一", "mon", "monday": return 1
        case "2", "二", "周二", "星期二", "礼拜二", "tue", "tues", "tuesday": return 2
        case "3", "三", "周三", "星期三", "礼拜三", "wed", "wednesday": return 3
        case "4", "四", "周四", "星期四", "礼拜四", "thu", "thur", "thurs", "thursday": return 4
        case "5", "五", "周五", "星期五", "礼拜五", "fri", "friday": return 5
        case "6", "六", "周六", "星期六", "礼拜六", "sat", "saturday": return 6
        case "7", "日", "天", "周日", "周天", "星期日", "星期天", "礼拜日", "sun", "sunday": return 7
        default: return nil
        }
    }

    public static func summary(_ days: [Int], locale: TriggerLocale) -> String {
        let cleaned = sanitize(days)
        if cleaned.isEmpty { return locale.t("未设置", "None") }
        if cleaned == [1, 2, 3, 4, 5, 6, 7] { return locale.t("每天", "Daily") }
        if cleaned == [1, 2, 3, 4, 5] { return locale.t("周一至周五", "Mon–Fri") }
        if cleaned == [6, 7] { return locale.t("周末", "Weekends") }
        return cleaned.map { shortName($0, locale: locale) }.joined(separator: locale.t("、", ", "))
    }

    public static func shortName(_ iso: Int, locale: TriggerLocale) -> String {
        switch iso {
        case 1: locale.t("周一", "Mon")
        case 2: locale.t("周二", "Tue")
        case 3: locale.t("周三", "Wed")
        case 4: locale.t("周四", "Thu")
        case 5: locale.t("周五", "Fri")
        case 6: locale.t("周六", "Sat")
        case 7: locale.t("周日", "Sun")
        default: ""
        }
    }
}

public enum TriggerMonthDays {
    /// Sentinel value representing the last calendar day of any month (28/29/30/31).
    public static let lastDaySentinel = -1

    public static func sanitize(_ days: [Int]) -> [Int] {
        var positives = Set<Int>()
        var hasLast = false
        for d in days {
            if d == lastDaySentinel {
                hasLast = true
            } else if (1...31).contains(d) {
                positives.insert(d)
            }
        }
        var sorted = positives.sorted()
        if hasLast {
            sorted.append(lastDaySentinel)
        }
        return sorted
    }

    public static func parse(_ raw: String) -> [Int]? {
        let normalized = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "，", with: ",")
            .replacingOccurrences(of: "、", with: ",")
            .replacingOccurrences(of: "；", with: ",")
            .replacingOccurrences(of: ";", with: ",")
            .replacingOccurrences(of: "日", with: "")
            .replacingOccurrences(of: "号", with: "")
        guard !normalized.isEmpty else { return nil }
        let tokens = normalized
            .split(whereSeparator: { $0 == "," || $0 == " " || $0 == "\t" })
            .map(String.init)
            .filter { !$0.isEmpty }
        guard !tokens.isEmpty else { return nil }

        var result: [Int] = []
        for token in tokens {
            let lower = token.lowercased()
            if lower == "last" || lower == "l" || lower == "月末" || lower == "月底" || lower == "最后一天" {
                result.append(lastDaySentinel)
            } else if token.contains("-") {
                let parts = token.split(separator: "-", omittingEmptySubsequences: false).map(String.init)
                guard parts.count == 2,
                      let a = Int(parts[0]), let b = Int(parts[1]),
                      (1...31).contains(a), (1...31).contains(b), a <= b else {
                    return nil
                }
                result.append(contentsOf: a...b)
            } else if let n = Int(token), (1...31).contains(n) {
                result.append(n)
            } else {
                return nil
            }
        }
        let cleaned = sanitize(result)
        return cleaned.isEmpty ? nil : cleaned
    }

    public static func summary(_ days: [Int], locale: TriggerLocale) -> String {
        let cleaned = sanitize(days)
        guard !cleaned.isEmpty else { return locale.t("未设置", "None") }
        return cleaned.map { d -> String in
            if d == lastDaySentinel {
                return locale.t("月末", "Last")
            }
            return locale.t("\(d)日", "\(d)")
        }.joined(separator: locale.t("、", ", "))
    }

    public static func formatInput(_ days: [Int], locale: TriggerLocale) -> String {
        let cleaned = sanitize(days)
        guard !cleaned.isEmpty else { return "1" }
        return cleaned.map { d -> String in
            if d == lastDaySentinel {
                return locale.t("月末", "last")
            }
            return "\(d)"
        }.joined(separator: ",")
    }
}

public enum TriggerTimeHelper {
    public static func parseClockMinutes(_ raw: String) -> Int? {
        let cleaned = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "：", with: ":")
        guard !cleaned.isEmpty else { return nil }

        let hour: Int
        let minute: Int
        if cleaned.contains(":") {
            let parts = cleaned.split(separator: ":", omittingEmptySubsequences: false)
            guard parts.count == 2,
                  let h = Int(parts[0]),
                  let m = Int(parts[1]) else {
                return nil
            }
            hour = h
            minute = m
        } else if cleaned.count == 4, cleaned.allSatisfy(\.isNumber),
                  let h = Int(cleaned.prefix(2)),
                  let m = Int(cleaned.suffix(2)) {
            hour = h
            minute = m
        } else {
            return nil
        }
        guard (0...23).contains(hour), (0...59).contains(minute) else { return nil }
        return hour * 60 + minute
    }

    /// Parses one-time date/time inputs: `"YYYY-MM-DD HH:mm"`, `"YYYY/MM/DD HH:mm"`, `"MM-DD HH:mm"`, or `"HH:mm"`.
    public static func parseOnceDate(
        _ raw: String,
        now: Date,
        calendar: Calendar = .current
    ) -> Date? {
        let cleaned = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "：", with: ":")
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: "T", with: " ")
        guard !cleaned.isEmpty else { return nil }

        let parts = cleaned.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
        if parts.count == 1 {
            guard let mins = parseClockMinutes(parts[0]) else { return nil }
            var comps = calendar.dateComponents([.year, .month, .day], from: now)
            comps.hour = mins / 60
            comps.minute = mins % 60
            comps.second = 0
            guard let candidate = calendar.date(from: comps) else { return nil }
            if candidate > now {
                return candidate
            }
            return calendar.date(byAdding: .day, value: 1, to: candidate)
        }

        guard parts.count == 2, let mins = parseClockMinutes(parts[1]) else { return nil }
        let datePieces = parts[0].split(separator: "-", omittingEmptySubsequences: false).compactMap { Int($0) }
        var comps = DateComponents()
        comps.hour = mins / 60
        comps.minute = mins % 60
        comps.second = 0
        if datePieces.count == 3 {
            comps.year = datePieces[0]
            comps.month = datePieces[1]
            comps.day = datePieces[2]
        } else if datePieces.count == 2 {
            comps.year = calendar.component(.year, from: now)
            comps.month = datePieces[0]
            comps.day = datePieces[1]
        } else {
            return nil
        }
        guard let month = comps.month, (1...12).contains(month),
              let day = comps.day, (1...31).contains(day),
              let resolved = calendar.date(from: comps) else {
            return nil
        }
        // Reject overflow dates such as 2026-02-31
        let check = calendar.dateComponents([.month, .day], from: resolved)
        guard check.month == month, check.day == day else { return nil }
        return resolved
    }

    /// Parses `"30"`, `"30m"`, `"30分钟"`, `"2h"`, `"1.5h"`, `"2小时"`, `"1d"` into minutes (`1...1440`).
    public static func parseIntervalMinutes(_ raw: String) -> Int? {
        let cleaned = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: " ", with: "")
        guard !cleaned.isEmpty else { return nil }

        let multiplier: Double
        let numberPart: String
        if cleaned.hasSuffix("小时") {
            multiplier = 60
            numberPart = String(cleaned.dropLast(2))
        } else if cleaned.hasSuffix("分钟") {
            multiplier = 1
            numberPart = String(cleaned.dropLast(2))
        } else if cleaned.hasSuffix("min") {
            multiplier = 1
            numberPart = String(cleaned.dropLast(3))
        } else if cleaned.hasSuffix("hr") {
            multiplier = 60
            numberPart = String(cleaned.dropLast(2))
        } else if cleaned.hasSuffix("h") || cleaned.hasSuffix("时") {
            multiplier = 60
            numberPart = String(cleaned.dropLast(1))
        } else if cleaned.hasSuffix("m") || cleaned.hasSuffix("分") {
            multiplier = 1
            numberPart = String(cleaned.dropLast(1))
        } else if cleaned.hasSuffix("d") || cleaned.hasSuffix("天") {
            multiplier = 1440
            numberPart = String(cleaned.dropLast(1))
        } else {
            multiplier = 1
            numberPart = cleaned
        }

        guard let value = Double(numberPart), value.isFinite, value > 0 else { return nil }
        let minutes = Int((value * multiplier).rounded())
        guard (1...1440).contains(minutes) else { return nil }
        return minutes
    }

    /// Parses timeout input (`"0"`, `"none"`, `"300"`, `"30s"`, `"5m"`, `"1h"`) into seconds (`0...86400`).
    public static func parseTimeoutSeconds(_ raw: String) -> Int? {
        let cleaned = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: " ", with: "")
        if cleaned.isEmpty { return CustomScriptTrigger.defaultTimeoutSeconds }
        if ["0", "none", "unlimited", "off", "无", "不限", "不限时"].contains(cleaned) {
            return 0
        }

        let multiplier: Double
        let numberPart: String
        if cleaned.hasSuffix("小时") {
            multiplier = 3600
            numberPart = String(cleaned.dropLast(2))
        } else if cleaned.hasSuffix("分钟") {
            multiplier = 60
            numberPart = String(cleaned.dropLast(2))
        } else if cleaned.hasSuffix("sec") {
            multiplier = 1
            numberPart = String(cleaned.dropLast(3))
        } else if cleaned.hasSuffix("min") {
            multiplier = 60
            numberPart = String(cleaned.dropLast(3))
        } else if cleaned.hasSuffix("h") || cleaned.hasSuffix("时") {
            multiplier = 3600
            numberPart = String(cleaned.dropLast(1))
        } else if cleaned.hasSuffix("m") || cleaned.hasSuffix("分") {
            multiplier = 60
            numberPart = String(cleaned.dropLast(1))
        } else if cleaned.hasSuffix("s") || cleaned.hasSuffix("秒") {
            multiplier = 1
            numberPart = String(cleaned.dropLast(1))
        } else {
            multiplier = 1
            numberPart = cleaned
        }

        guard let value = Double(numberPart), value.isFinite, value >= 0 else { return nil }
        let seconds = Int((value * multiplier).rounded())
        guard (0...CustomScriptTrigger.maxTimeoutSeconds).contains(seconds) else { return nil }
        return seconds
    }

    public static func formatClockMinutes(_ minutes: Int) -> String {
        let clamped = max(0, min(1439, minutes))
        return String(format: "%02d:%02d", clamped / 60, clamped % 60)
    }

    public static func formatClockDate(_ date: Date, calendar: Calendar = .current) -> String {
        let c = calendar.dateComponents([.hour, .minute], from: date)
        return String(format: "%02d:%02d", c.hour ?? 0, c.minute ?? 0)
    }

    public static func formatMonthDayClock(_ date: Date, calendar: Calendar = .current) -> String {
        let c = calendar.dateComponents([.month, .day, .hour, .minute], from: date)
        return String(format: "%02d-%02d %02d:%02d", c.month ?? 1, c.day ?? 1, c.hour ?? 0, c.minute ?? 0)
    }

    public static func formatFullDateTime(_ date: Date, calendar: Calendar = .current) -> String {
        let c = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: date)
        return String(format: "%04d-%02d-%02d %02d:%02d", c.year ?? 2026, c.month ?? 1, c.day ?? 1, c.hour ?? 0, c.minute ?? 0)
    }

    public static func dateKey(_ date: Date, calendar: Calendar = .current) -> String {
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year ?? 1970, c.month ?? 1, c.day ?? 1)
    }

    public static func formatInterval(minutes: Int, locale: TriggerLocale) -> String {
        let clamped = max(1, minutes)
        if clamped % 60 == 0 {
            let hours = clamped / 60
            return locale.t("\(hours) 小时", "\(hours)h")
        }
        if clamped > 60 {
            let hours = clamped / 60
            let rem = clamped % 60
            return locale.t("\(hours) 小时 \(rem) 分", "\(hours)h \(rem)m")
        }
        return locale.t("\(clamped) 分钟", "\(clamped)m")
    }

    public static func formatTimeout(seconds: Int, locale: TriggerLocale) -> String {
        if seconds <= 0 {
            return locale.t("不限时", "No limit")
        }
        if seconds % 3600 == 0 {
            let h = seconds / 3600
            return locale.t("\(h) 小时", "\(h)h")
        }
        if seconds % 60 == 0 {
            let m = seconds / 60
            return locale.t("\(m) 分钟", "\(m)m")
        }
        return "\(seconds)s"
    }

    public static func formatDuration(_ seconds: Double) -> String {
        let safe = max(0, seconds)
        if safe < 10 {
            return String(format: "%.1fs", safe)
        }
        let whole = Int(safe.rounded())
        if whole < 60 {
            return "\(whole)s"
        }
        let mins = whole / 60
        let secs = whole % 60
        return secs == 0 ? "\(mins)m" : "\(mins)m\(secs)s"
    }

    public static func formatCountdown(seconds: TimeInterval, locale: TriggerLocale) -> String {
        let whole = max(0, Int(ceil(seconds)))
        if whole < 60 {
            return locale.t("< 1 分钟", "< 1m")
        }
        let mins = (whole + 59) / 60
        if mins < 60 {
            return locale.t("\(mins) 分钟后", "in \(mins)m")
        }
        let hours = mins / 60
        let remMins = mins % 60
        if hours < 24 {
            if remMins == 0 {
                return locale.t("\(hours) 小时后", "in \(hours)h")
            }
            return locale.t("\(hours)h \(remMins)m 后", "in \(hours)h \(remMins)m")
        }
        let days = hours / 24
        return locale.t("\(days) 天后", "in \(days)d")
    }

    public static func relativeDayLabel(
        for target: Date,
        now: Date,
        locale: TriggerLocale,
        calendar: Calendar = .current
    ) -> String {
        if calendar.isDate(target, inSameDayAs: now) {
            return locale.t("今天", "Today")
        }
        if let tomorrow = calendar.date(byAdding: .day, value: 1, to: now),
           calendar.isDate(target, inSameDayAs: tomorrow) {
            return locale.t("明天", "Tomorrow")
        }
        let iso = TriggerWeekdays.isoWeekday(for: target, calendar: calendar)
        return TriggerWeekdays.shortName(iso, locale: locale)
    }
}
