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

// MARK: - Execution & Schedule Modes

public enum ScriptRunMode: String, Codable, Equatable, Hashable, Sendable, CaseIterable {
    case auto
    case zshLogin
    case bash
    case python3
    case node
    case osascript
    case direct

    public func title(locale: TriggerLocale) -> String {
        switch self {
        case .auto: locale.t("自动识别（推荐）", "Auto Detect (Recommended)")
        case .zshLogin: locale.t("Zsh 登录环境", "Zsh Login Shell")
        case .bash: locale.t("Bash", "Bash")
        case .python3: locale.t("Python 3", "Python 3")
        case .node: locale.t("Node.js", "Node.js")
        case .osascript: locale.t("AppleScript (osascript)", "AppleScript (osascript)")
        case .direct: locale.t("直接执行（需 +x）", "Direct Executable (+x)")
        }
    }

    public func shortLabel(locale: TriggerLocale) -> String {
        switch self {
        case .auto: locale.t("自动", "Auto")
        case .zshLogin: "Zsh"
        case .bash: "Bash"
        case .python3: "Python"
        case .node: "Node"
        case .osascript: "AppleScript"
        case .direct: locale.t("直接", "Direct")
        }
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

    public func title(locale: TriggerLocale) -> String {
        switch self {
        case .manual: locale.t("仅手动触发", "Manual Only")
        case .interval: locale.t("每隔固定间隔", "Every Interval")
        case .daily: locale.t("每天定时", "Daily")
        case .workdays: locale.t("工作日定时（周一至周五）", "Weekdays (Mon–Fri)")
        case .weekly: locale.t("每周指定星期", "Selected Weekdays")
        }
    }
}

public struct TriggerSchedule: Codable, Equatable, Hashable, Sendable {
    public var kind: TriggerScheduleKind
    public var enabled: Bool
    /// Minutes since midnight (`0...1439`) for `daily`, `workdays`, `weekly`.
    public var timeMinutes: Int?
    /// Interval in minutes (`1...1440`) for `interval`.
    public var intervalMinutes: Int?
    /// ISO weekdays (`1 = Mon ... 7 = Sun`) for `weekly`.
    public var weekdays: [Int]
    public var updatedAt: Date
    public var lastScheduledAt: Date?

    public init(
        kind: TriggerScheduleKind = .manual,
        enabled: Bool = true,
        timeMinutes: Int? = nil,
        intervalMinutes: Int? = nil,
        weekdays: [Int] = [],
        updatedAt: Date = .now,
        lastScheduledAt: Date? = nil
    ) {
        self.kind = kind
        self.enabled = enabled
        self.timeMinutes = timeMinutes
        self.intervalMinutes = intervalMinutes
        self.weekdays = TriggerWeekdays.sanitize(weekdays)
        self.updatedAt = updatedAt
        self.lastScheduledAt = lastScheduledAt
    }

    public var isArmed: Bool {
        kind != .manual && enabled
    }

    public func summary(locale: TriggerLocale) -> String {
        guard kind != .manual else {
            return locale.t("仅手动触发", "Manual only")
        }
        let core: String
        switch kind {
        case .manual:
            core = locale.t("仅手动触发", "Manual only")
        case .interval:
            let mins = max(1, intervalMinutes ?? 60)
            core = locale.t("每 \(TriggerTimeHelper.formatInterval(minutes: mins, locale: locale))", "Every \(TriggerTimeHelper.formatInterval(minutes: mins, locale: locale))")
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

    public func label(locale: TriggerLocale) -> String {
        switch self {
        case .manual: locale.t("手动", "Manual")
        case .scheduled: locale.t("定时", "Scheduled")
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
    public var scriptPath: String
    public var runMode: ScriptRunMode
    public var arguments: String
    public var workingDirectoryMode: WorkingDirectoryMode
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

    public static let defaultTimeoutSeconds = 300

    public init(
        id: String,
        name: String = "",
        scriptPath: String,
        runMode: ScriptRunMode = .auto,
        arguments: String = "",
        workingDirectoryMode: WorkingDirectoryMode = .scriptDir,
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
        self.scriptPath = scriptPath
        self.runMode = runMode
        self.arguments = arguments
        self.workingDirectoryMode = workingDirectoryMode
        self.timeoutSeconds = max(0, timeoutSeconds)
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

    public var displayName: String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            return trimmed
        }
        return TriggerPathHelper.defaultDisplayName(for: scriptPath)
    }

    public var symbolName: String {
        TriggerPathHelper.symbolName(for: scriptPath, runMode: runMode)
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

    public init(
        id: String = UUID().uuidString,
        timestamp: Date,
        scriptID: String,
        scriptName: String,
        source: TriggerRunSource,
        outcome: TriggerRunOutcome,
        exitCode: Int32? = nil,
        durationSeconds: Double? = nil,
        outputSummary: String? = nil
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
        schemaVersion: Int = 1,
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

// MARK: - Validation Errors

public enum TriggerValidationError: Error, Equatable, Sendable {
    case emptyPath
    case invalidPath(String)
    case directoryNotSupported(String)
    case unsupportedNonScriptFile(String)
    case duplicatePath(String)
    case scriptNotFound
    case maxScriptsReached(Int)
    case invalidArguments(String)
    case invalidScheduleTime(String)
    case invalidScheduleInterval(String)
    case invalidScheduleWeekdays(String)

    public func localizedMessage(locale: TriggerLocale) -> String {
        switch self {
        case .emptyPath:
            return locale.t("请选择或填写有效的脚本文件路径。", "Choose or enter a valid script file path.")
        case let .invalidPath(detail):
            return locale.t("脚本路径格式不合法：\(detail)", "Invalid script path: \(detail)")
        case let .directoryNotSupported(path):
            return locale.t("「\(path)」是文件夹，请选择具体的脚本文件。", "\"\(path)\" is a folder; select an executable or script file.")
        case let .unsupportedNonScriptFile(ext):
            return locale.t("「.\(ext)」不是可执行脚本文件，请选择 .sh / .zsh / .py / .command / .js 等脚本。", "\".\(ext)\" is not an executable script; choose a script such as .sh, .zsh, .py, .command, or .js.")
        case let .duplicatePath(name):
            return locale.t("该脚本已收录为「\(name)」，无需重复添加。", "This script is already enrolled as \"\(name)\".")
        case .scriptNotFound:
            return locale.t("未找到该脚本记录。", "Script entry not found.")
        case let .maxScriptsReached(limit):
            return locale.t("最多可收录 \(limit) 个脚本。", "Up to \(limit) scripts can be enrolled.")
        case let .invalidArguments(detail):
            return locale.t("启动参数格式有误：\(detail)", "Invalid arguments syntax: \(detail)")
        case let .invalidScheduleTime(raw):
            return locale.t("定时时刻「\(raw)」无效，请使用 HH:mm（例如 09:00 或 21:30）。", "Invalid time \"\(raw)\". Use HH:mm (e.g. 09:00 or 21:30).")
        case let .invalidScheduleInterval(raw):
            return locale.t("触发间隔「\(raw)」无效，请填写 1 分钟至 24 小时（例如 30m 或 2h）。", "Invalid interval \"\(raw)\". Enter 1m to 24h (e.g. 30m or 2h).")
        case let .invalidScheduleWeekdays(raw):
            return locale.t("指定星期「\(raw)」无效，请填写 1–7 或星期名（例如 1,3,5 或 周一、三、五）。", "Invalid weekdays \"\(raw)\". Use 1–7 or weekday names (e.g. 1,3,5 or Mon,Wed,Fri).")
        }
    }
}

// MARK: - Path, Argument, Output & Time Helpers

public enum TriggerPathHelper {
    /// Extensions that are unambiguously non-script media, document, or archive files.
    public static let nonScriptExtensions: Set<String> = [
        "png", "jpg", "jpeg", "gif", "webp", "heic", "heif", "bmp", "tiff", "tif", "svg", "ico", "icns",
        "mp4", "mov", "mkv", "avi", "webm", "mp3", "wav", "m4a", "flac", "aac",
        "pdf", "doc", "docx", "xls", "xlsx", "ppt", "pptx", "pages", "numbers", "key",
        "zip", "tar", "gz", "tgz", "bz2", "xz", "7z", "rar", "dmg", "iso", "pkg",
    ]

    public static func nonScriptExtensionIfDisallowed(for path: String) -> String? {
        let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
        guard !ext.isEmpty, nonScriptExtensions.contains(ext) else { return nil }
        return ext
    }

    public static func parentFolderLabel(
        for path: String,
        homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path,
        locale: TriggerLocale
    ) -> String {
        let parent = URL(fileURLWithPath: path).deletingLastPathComponent().path
        let base = homeDirectory.hasSuffix("/") ? String(homeDirectory.dropLast()) : homeDirectory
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
            return .failure(.invalidPath("包含控制字符"))
        }
        if cleaned == "~" {
            cleaned = homeDirectory
        } else if cleaned.hasPrefix("~/") {
            let trimmedHome = homeDirectory.hasSuffix("/") ? String(homeDirectory.dropLast()) : homeDirectory
            cleaned = trimmedHome + String(cleaned.dropFirst())
        }
        guard cleaned.hasPrefix("/") else {
            return .failure(.invalidPath(cleaned))
        }
        let standardized = URL(fileURLWithPath: cleaned).standardizedFileURL.path
        guard !standardized.isEmpty, standardized != "/" else {
            return .failure(.invalidPath(cleaned))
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
        case .zshLogin, .bash:
            return "terminal"
        case .direct:
            return "bolt"
        case .auto:
            let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
            switch ext {
            case "sh", "zsh", "bash", "command":
                return "terminal"
            case "py", "js", "mjs", "cjs", "ts", "mts", "rb", "pl", "php", "swift":
                return "chevron.left.forwardslash.chevron.right"
            case "scpt", "applescript", "jxa":
                return "gearshape"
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
            return .failure(.invalidArguments("末尾转义符不完整"))
        }
        if inSingle || inDouble {
            return .failure(.invalidArguments("引号未闭合"))
        }
        if hasActiveToken {
            tokens.append(current)
        }
        return .success(tokens)
    }
}

public enum TriggerOutputSanitizer {
    /// Strips ANSI CSI escapes and extracts the last meaningful non-empty line, bounded for UI display.
    public static func summarize(_ raw: String, maxChars: Int = 140) -> String? {
        guard !raw.isEmpty else { return nil }
        let stripped = stripANSI(raw)
        let lines = stripped
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: true)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard let last = lines.last else { return nil }
        let clean = String(last.unicodeScalars.filter { $0.value >= 0x20 && $0.value != 0x7F })
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return nil }
        if clean.count <= maxChars {
            return clean
        }
        return String(clean.prefix(maxChars - 1)) + "…"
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
