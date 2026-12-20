import Foundation

// MARK: - Disconnect Alert Option & ISO Weekdays (Shared by Attendance Auto-Fill & Wi-Fi Schedule)

public enum DisconnectAlertMode: String, Codable, Equatable, Hashable, Sendable {
    case warnAndNotify
    case notifyOnly
    case silent

    public init(rawOption: Any?) {
        guard let str = rawOption as? String,
              let parsed = DisconnectAlertMode(rawValue: str.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            self = .warnAndNotify
            return
        }
        self = parsed
    }

    public var warnsBeforeDisconnect: Bool {
        self == .warnAndNotify
    }

    public var notifiesOnSwitch: Bool {
        self == .warnAndNotify || self == .notifyOnly
    }
}

public enum ScheduleWeekdays {
    public static let all: [Int] = [1, 2, 3, 4, 5, 6, 7]
    public static let defaultWorkdays: [Int] = [1, 2, 3, 4, 5]

    public static func sanitize(_ days: [Int]) -> [Int] {
        Array(Set(days.filter { (1...7).contains($0) })).sorted()
    }

    public static func complement(of workdays: [Int]) -> [Int] {
        let set = Set(sanitize(workdays))
        return all.filter { !set.contains($0) }
    }

    public static func isoWeekday(for date: Date, calendar: Calendar) -> Int {
        let foundationWeekday = calendar.component(.weekday, from: date)
        return foundationWeekday == 1 ? 7 : (foundationWeekday - 1)
    }

    public static func isWorkday(_ date: Date, workdays: [Int], calendar: Calendar) -> Bool {
        let sanitized = sanitize(workdays)
        let active = sanitized.isEmpty ? defaultWorkdays : sanitized
        return active.contains(isoWeekday(for: date, calendar: calendar))
    }

    public static func shortBarLabel(_ isoDay: Int, locale: AttendanceLocale) -> String {
        switch isoDay {
        case 1: locale.t("一", "Mon")
        case 2: locale.t("二", "Tue")
        case 3: locale.t("三", "Wed")
        case 4: locale.t("四", "Thu")
        case 5: locale.t("五", "Fri")
        case 6: locale.t("六", "Sat")
        case 7: locale.t("日", "Sun")
        default: "?"
        }
    }

    public static func fullName(_ isoDay: Int, locale: AttendanceLocale) -> String {
        switch isoDay {
        case 1: locale.t("周一", "Mon")
        case 2: locale.t("周二", "Tue")
        case 3: locale.t("周三", "Wed")
        case 4: locale.t("周四", "Thu")
        case 5: locale.t("周五", "Fri")
        case 6: locale.t("周六", "Sat")
        case 7: locale.t("周日", "Sun")
        default: "?"
        }
    }

    public static func summary(_ rawDays: [Int], locale: AttendanceLocale) -> String {
        let days = sanitize(rawDays)
        if days.isEmpty {
            return locale.t("未勾选", "None")
        }
        if days == all {
            return locale.t("每天", "Every day")
        }
        if days == [6, 7] {
            return locale.t("周末", "Weekends")
        }

        var runs: [(start: Int, end: Int)] = []
        for day in days {
            if let last = runs.last, day == last.end + 1 {
                runs[runs.count - 1].end = day
            } else {
                runs.append((day, day))
            }
        }

        if runs.count == 1, let only = runs.first, only.end - only.start >= 2 {
            return locale.t(
                "\(fullName(only.start, locale: locale))至\(fullName(only.end, locale: locale))",
                "\(fullName(only.start, locale: locale))–\(fullName(only.end, locale: locale))"
            )
        }

        let parts: [String] = runs.map { run in
            if run.end - run.start >= 2 {
                return locale.t(
                    "\(fullName(run.start, locale: locale))至\(fullName(run.end, locale: locale))",
                    "\(fullName(run.start, locale: locale))–\(fullName(run.end, locale: locale))"
                )
            } else if run.end == run.start + 1 {
                return locale.t(
                    "\(fullName(run.start, locale: locale))、\(fullName(run.end, locale: locale))",
                    "\(fullName(run.start, locale: locale)), \(fullName(run.end, locale: locale))"
                )
            } else {
                return fullName(run.start, locale: locale)
            }
        }
        return locale.t(parts.joined(separator: "、"), parts.joined(separator: ", "))
    }

    public static func parseCustomWeekdays(_ raw: String) -> [Int]? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let normalized = trimmed
            .replacingOccurrences(of: "，", with: ",")
            .replacingOccurrences(of: "、", with: ",")
            .replacingOccurrences(of: "；", with: ",")
            .replacingOccurrences(of: ";", with: ",")
            .replacingOccurrences(of: "至", with: "-")
            .replacingOccurrences(of: "到", with: "-")
            .replacingOccurrences(of: "～", with: "-")
            .replacingOccurrences(of: "~", with: "-")
            .replacingOccurrences(of: "–", with: "-")
            .replacingOccurrences(of: "—", with: "-")

        let tokens = normalized
            .split(whereSeparator: { $0 == "," || $0.isWhitespace })
            .map(String.init)
            .filter { !$0.isEmpty }
        guard !tokens.isEmpty else { return nil }

        var result: Set<Int> = []
        for token in tokens {
            if token.contains("-") {
                let bounds = token.split(separator: "-", omittingEmptySubsequences: false).map(String.init)
                guard bounds.count == 2,
                      let start = parseSingleDayToken(bounds[0]),
                      let end = parseSingleDayToken(bounds[1]) else {
                    return nil
                }
                if start <= end {
                    for d in start...end { result.insert(d) }
                } else {
                    for d in start...7 { result.insert(d) }
                    for d in 1...end { result.insert(d) }
                }
            } else {
                guard let single = parseSingleDayToken(token) else { return nil }
                result.insert(single)
            }
        }
        let sorted = result.sorted()
        return sorted.isEmpty ? nil : sorted
    }

    private static func parseSingleDayToken(_ raw: String) -> Int? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if s.hasPrefix("星期") { s = String(s.dropFirst(2)) }
        if s.hasPrefix("周") { s = String(s.dropFirst(1)) }
        switch s {
        case "1", "一", "mon", "monday": return 1
        case "2", "二", "tue", "tues", "tuesday": return 2
        case "3", "三", "wed", "wednesday": return 3
        case "4", "四", "thu", "thur", "thurs", "thursday": return 4
        case "5", "五", "fri", "friday": return 5
        case "6", "六", "sat", "saturday": return 6
        case "7", "0", "日", "天", "sun", "sunday": return 7
        default: return nil
        }
    }
}

// MARK: - Schedule Time Helpers

public enum ScheduleTime {
    public static func parseClockMinutes(_ raw: String) -> Int? {
        let trimmed = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "：", with: ":")
        guard !trimmed.isEmpty else { return nil }
        let parts = trimmed.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2,
              parts[0].count <= 2,
              parts[1].count == 2,
              let hour = Int(parts[0]),
              let minute = Int(parts[1]),
              (0...23).contains(hour),
              (0...59).contains(minute) else {
            return nil
        }
        return hour * 60 + minute
    }

    public static func formatClockMinutes(_ minutes: Int) -> String {
        let clamped = ((minutes % 1440) + 1440) % 1440
        return String(format: "%02d:%02d", clamped / 60, clamped % 60)
    }

    public static func formatMonthDayTime(_ date: Date, calendar: Calendar) -> String {
        let comps = calendar.dateComponents([.month, .day, .hour, .minute], from: date)
        return String(
            format: "%02d-%02d %02d:%02d",
            comps.month ?? 1,
            comps.day ?? 1,
            comps.hour ?? 0,
            comps.minute ?? 0
        )
    }

    public static func formatCountdown(seconds: TimeInterval, locale: AttendanceLocale) -> String {
        let total = max(0, Int(ceil(seconds)))
        if total < 60 {
            return locale.t("\(max(1, total)) 秒", "\(max(1, total))s")
        }
        let totalMinutes = (total + 59) / 60
        let hours = totalMinutes / 60
        let minutes = totalMinutes % 60
        if hours == 0 {
            return locale.t("\(minutes) 分钟", "\(minutes)m")
        }
        if minutes == 0 {
            return locale.t("\(hours) 小时", "\(hours)h")
        }
        return "\(hours)h \(minutes)m"
    }

    public static func formatCompactCountdown(seconds: TimeInterval) -> String {
        let total = max(0, Int(ceil(seconds)))
        if total < 60 {
            return "<1m"
        }
        let totalMinutes = (total + 59) / 60
        if totalMinutes < 60 {
            return "\(totalMinutes)m"
        }
        let hours = totalMinutes / 60
        let minutes = totalMinutes % 60
        return minutes == 0 ? "\(hours)h" : "\(hours)h\(minutes)m"
    }

    public static func formatDurationHours(minutes: Int) -> String {
        guard minutes > 0 else { return "—" }
        let hours = Double(minutes) / 60.0
        if minutes % 60 == 0 {
            return "\(minutes / 60)h"
        }
        return String(format: "%.1fh", hours)
    }

    public static func date(on dayStart: Date, minuteOfDay: Int, calendar: Calendar) -> Date {
        let clamped = max(0, min(1439, minuteOfDay))
        var comps = calendar.dateComponents([.year, .month, .day], from: dayStart)
        comps.hour = clamped / 60
        comps.minute = clamped % 60
        comps.second = 0
        return calendar.date(from: comps) ?? dayStart.addingTimeInterval(TimeInterval(clamped * 60))
    }

    public static func relativeDayLabel(for target: Date, now: Date, locale: AttendanceLocale, calendar: Calendar) -> String {
        let todayStart = calendar.startOfDay(for: now)
        let targetStart = calendar.startOfDay(for: target)
        let diff = calendar.dateComponents([.day], from: todayStart, to: targetStart).day ?? 0
        switch diff {
        case 0: return locale.t("今日", "Today")
        case 1: return locale.t("明日", "Tomorrow")
        default:
            let wd = ScheduleWeekdays.isoWeekday(for: target, calendar: calendar)
            return ScheduleWeekdays.fullName(wd, locale: locale)
        }
    }
}

// MARK: - Wi-Fi Schedule Rules & State Models

public enum RuleDayScope: String, Codable, Equatable, Hashable, Sendable, CaseIterable {
    case workdays
    case nonWorkdays
    case everyDay
    case custom

    public func title(workdays: [Int], locale: AttendanceLocale) -> String {
        let workSummary = ScheduleWeekdays.summary(workdays, locale: locale)
        let offSummary = ScheduleWeekdays.summary(ScheduleWeekdays.complement(of: workdays), locale: locale)
        switch self {
        case .workdays:
            return locale.t("自定义工作日（\(workSummary)）", "Workdays (\(workSummary))")
        case .nonWorkdays:
            return locale.t("非工作日（\(offSummary)）", "Non-Workdays (\(offSummary))")
        case .everyDay:
            return locale.t("每天", "Every day")
        case .custom:
            return locale.t("指定星期", "Custom days")
        }
    }

    public func shortLabel(workdays: [Int], customWeekdays: [Int], locale: AttendanceLocale) -> String {
        switch self {
        case .workdays:
            return locale.t(
                "工作日 · \(ScheduleWeekdays.summary(workdays, locale: locale))",
                "Workdays · \(ScheduleWeekdays.summary(workdays, locale: locale))"
            )
        case .nonWorkdays:
            let nonWork = ScheduleWeekdays.complement(of: workdays)
            return locale.t(
                "非工作日 · \(ScheduleWeekdays.summary(nonWork, locale: locale))",
                "Off-days · \(ScheduleWeekdays.summary(nonWork, locale: locale))"
            )
        case .everyDay:
            return locale.t("每天", "Every day")
        case .custom:
            return ScheduleWeekdays.summary(customWeekdays, locale: locale)
        }
    }
}

public struct WifiScheduleRule: Codable, Equatable, Hashable, Sendable, Identifiable {
    public var id: String
    public var name: String
    public var enabled: Bool
    /// A per-plan restriction never changes which networks count toward attendance.
    public var networkName: String? = nil
    public var offTimeMinutes: Int?
    public var onTimeMinutes: Int?
    public var dayScope: RuleDayScope
    public var customWeekdays: [Int]
    public var createdAt: Date
    public var updatedAt: Date

    public init(
        id: String = UUID().uuidString.lowercased(),
        name: String,
        enabled: Bool = true,
        offTimeMinutes: Int?,
        onTimeMinutes: Int?,
        dayScope: RuleDayScope = .workdays,
        customWeekdays: [Int] = [],
        createdAt: Date = .now,
        updatedAt: Date = .now
    ) {
        self.id = id
        self.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        self.enabled = enabled
        self.offTimeMinutes = offTimeMinutes
        self.onTimeMinutes = onTimeMinutes
        self.dayScope = dayScope
        self.customWeekdays = ScheduleWeekdays.sanitize(customWeekdays)
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    public var isOvernight: Bool {
        guard let off = offTimeMinutes, let on = onTimeMinutes else { return false }
        return on < off
    }

    public var isSameDayWindow: Bool {
        guard let off = offTimeMinutes, let on = onTimeMinutes else { return false }
        return off < on
    }

    public var isOffOnly: Bool {
        offTimeMinutes != nil && onTimeMinutes == nil
    }

    public var isOnOnly: Bool {
        offTimeMinutes == nil && onTimeMinutes != nil
    }

    public func effectiveWeekdays(workdays: [Int]) -> Set<Int> {
        switch dayScope {
        case .workdays:
            return Set(ScheduleWeekdays.sanitize(workdays))
        case .nonWorkdays:
            return Set(ScheduleWeekdays.complement(of: workdays))
        case .everyDay:
            return Set(ScheduleWeekdays.all)
        case .custom:
            return Set(ScheduleWeekdays.sanitize(customWeekdays))
        }
    }

    public func displayName(locale: AttendanceLocale) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed == "下班断网" || trimmed == "After-Hours Offline" {
            return locale.t("下班断网", "After-Hours Offline")
        }
        if !trimmed.isEmpty { return trimmed }
        return timeRangeText(locale: locale)
    }

    public func timeRangeText(locale: AttendanceLocale) -> String {
        switch (offTimeMinutes, onTimeMinutes) {
        case let (off?, on?):
            return "\(ScheduleTime.formatClockMinutes(off)) → \(ScheduleTime.formatClockMinutes(on))"
        case let (off?, nil):
            return locale.t("\(ScheduleTime.formatClockMinutes(off)) 关", "Off \(ScheduleTime.formatClockMinutes(off))")
        case let (nil, on?):
            return locale.t("\(ScheduleTime.formatClockMinutes(on)) 开", "On \(ScheduleTime.formatClockMinutes(on))")
        case (nil, nil):
            return "—"
        }
    }

    public var symbolName: String {
        if isOvernight { return "moon.stars" }
        if isSameDayWindow { return "clock" }
        if isOffOnly { return "wifi.slash" }
        return "wifi"
    }
}

public enum WifiActionKind: String, Codable, Equatable, Hashable, Sendable {
    case turnOff
    case turnOn
}

public enum WifiLogSource: String, Codable, Equatable, Hashable, Sendable {
    case scheduled
    case wakeRecovery
    case manual
}

public enum WifiLogOutcome: String, Codable, Equatable, Hashable, Sendable {
    case succeeded
    case alreadyInState
    case skippedSleep
    case skippedOutsideAllowedWifi
    case skippedWifiUnreadable
    case failedPermission
    case failedError
}

public struct WifiExecutionLogEntry: Codable, Equatable, Hashable, Sendable, Identifiable {
    public let id: String
    public let timestamp: Date
    public let action: WifiActionKind
    public let source: WifiLogSource
    public let outcome: WifiLogOutcome
    public let ruleName: String?
    public let detail: String?

    public init(
        id: String = UUID().uuidString.lowercased(),
        timestamp: Date = .now,
        action: WifiActionKind,
        source: WifiLogSource,
        outcome: WifiLogOutcome,
        ruleName: String? = nil,
        detail: String? = nil
    ) {
        self.id = id
        self.timestamp = timestamp
        self.action = action
        self.source = source
        self.outcome = outcome
        self.ruleName = ruleName
        self.detail = detail
    }
}

public struct WifiSnoozeState: Codable, Equatable, Hashable, Sendable {
    public let eventKey: String
    public let delayedUntil: Date
    public let ruleName: String
    public let addedMinutes: Int

    public init(eventKey: String, delayedUntil: Date, ruleName: String, addedMinutes: Int) {
        self.eventKey = eventKey
        self.delayedUntil = delayedUntil
        self.ruleName = ruleName
        self.addedMinutes = addedMinutes
    }
}

/// Embedded scheduled Wi-Fi state inside `AttendanceLedgerFile`.
/// Shares `workdays` and `companySSIDs` with attendance tracking; `respectCompanySSIDs` allows
/// decoupling Wi-Fi schedule scope (e.g. run on all Wi-Fi) without duplicating SSID lists.
public struct WifiScheduleState: Codable, Equatable, Sendable {
    public var rules: [WifiScheduleRule]
    public var respectCompanySSIDs: Bool
    public var globalPaused: Bool
    public var skippedDateKey: String?
    public var snooze: WifiSnoozeState?
    public var firedEventKeys: [String: Date]
    public var warnedEventKeys: [String: Date]
    public var pendingAllowedWifiRecoveryKeys: [String: Date]
    public var pendingAllowedWifiDisconnectAt: Date?
    public var logs: [WifiExecutionLogEntry]

    public init(
        rules: [WifiScheduleRule] = [],
        respectCompanySSIDs: Bool = true,
        globalPaused: Bool = false,
        skippedDateKey: String? = nil,
        snooze: WifiSnoozeState? = nil,
        firedEventKeys: [String: Date] = [:],
        warnedEventKeys: [String: Date] = [:],
        pendingAllowedWifiRecoveryKeys: [String: Date] = [:],
        pendingAllowedWifiDisconnectAt: Date? = nil,
        logs: [WifiExecutionLogEntry] = []
    ) {
        self.rules = rules
        self.respectCompanySSIDs = respectCompanySSIDs
        self.globalPaused = globalPaused
        self.skippedDateKey = skippedDateKey
        self.snooze = snooze
        self.firedEventKeys = firedEventKeys
        self.warnedEventKeys = warnedEventKeys
        self.pendingAllowedWifiRecoveryKeys = pendingAllowedWifiRecoveryKeys
        self.pendingAllowedWifiDisconnectAt = pendingAllowedWifiDisconnectAt
        self.logs = logs
    }

    private enum CodingKeys: String, CodingKey {
        case rules, respectCompanySSIDs, globalPaused, skippedDateKey, snooze
        case firedEventKeys, warnedEventKeys, pendingAllowedWifiRecoveryKeys
        case pendingAllowedWifiDisconnectAt, logs
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        rules = try c.decodeIfPresent([WifiScheduleRule].self, forKey: .rules) ?? []
        respectCompanySSIDs = try c.decodeIfPresent(Bool.self, forKey: .respectCompanySSIDs) ?? true
        globalPaused = try c.decodeIfPresent(Bool.self, forKey: .globalPaused) ?? false
        skippedDateKey = try c.decodeIfPresent(String.self, forKey: .skippedDateKey)
        snooze = try c.decodeIfPresent(WifiSnoozeState.self, forKey: .snooze)
        firedEventKeys = try c.decodeIfPresent([String: Date].self, forKey: .firedEventKeys) ?? [:]
        warnedEventKeys = try c.decodeIfPresent([String: Date].self, forKey: .warnedEventKeys) ?? [:]
        pendingAllowedWifiRecoveryKeys = try c.decodeIfPresent([String: Date].self, forKey: .pendingAllowedWifiRecoveryKeys) ?? [:]
        pendingAllowedWifiDisconnectAt = try c.decodeIfPresent(Date.self, forKey: .pendingAllowedWifiDisconnectAt)
        logs = try c.decodeIfPresent([WifiExecutionLogEntry].self, forKey: .logs) ?? []
    }

    public func isSkippedToday(now: Date, calendar: Calendar) -> Bool {
        guard let skippedDateKey else { return false }
        return skippedDateKey == AttendanceTime.dateKey(for: now, calendar: calendar)
    }
}

/// Decoder for one-time lossless migration from legacy `com.aibro.plugin.wifi-schedule/schedule.json`.
public struct LegacyWifiScheduleFile: Codable, Equatable, Sendable {
    public var workdays: [Int]
    public var rules: [WifiScheduleRule]
    public var allowedSSIDs: [String]
    public var globalPaused: Bool
    public var skippedDateKey: String?
    public var snooze: WifiSnoozeState?
    public var firedEventKeys: [String: Date]
    public var warnedEventKeys: [String: Date]
    public var pendingAllowedWifiRecoveryKeys: [String: Date]
    public var pendingAllowedWifiDisconnectAt: Date?
    public var logs: [WifiExecutionLogEntry]

    private enum CodingKeys: String, CodingKey {
        case workdays, rules, allowedSSIDs, globalPaused, skippedDateKey, snooze
        case firedEventKeys, warnedEventKeys, pendingAllowedWifiRecoveryKeys
        case pendingAllowedWifiDisconnectAt, logs
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        workdays = ScheduleWeekdays.sanitize(try c.decodeIfPresent([Int].self, forKey: .workdays) ?? ScheduleWeekdays.defaultWorkdays)
        rules = try c.decodeIfPresent([WifiScheduleRule].self, forKey: .rules) ?? []
        let rawSSIDs = try c.decodeIfPresent([String].self, forKey: .allowedSSIDs) ?? []
        allowedSSIDs = AttendanceWifiSSIDMatcher.parseList(rawSSIDs.joined(separator: "\n"))
        globalPaused = try c.decodeIfPresent(Bool.self, forKey: .globalPaused) ?? false
        skippedDateKey = try c.decodeIfPresent(String.self, forKey: .skippedDateKey)
        snooze = try c.decodeIfPresent(WifiSnoozeState.self, forKey: .snooze)
        firedEventKeys = try c.decodeIfPresent([String: Date].self, forKey: .firedEventKeys) ?? [:]
        warnedEventKeys = try c.decodeIfPresent([String: Date].self, forKey: .warnedEventKeys) ?? [:]
        pendingAllowedWifiRecoveryKeys = try c.decodeIfPresent([String: Date].self, forKey: .pendingAllowedWifiRecoveryKeys) ?? [:]
        pendingAllowedWifiDisconnectAt = try c.decodeIfPresent(Date.self, forKey: .pendingAllowedWifiDisconnectAt)
        logs = try c.decodeIfPresent([WifiExecutionLogEntry].self, forKey: .logs) ?? []
    }
}

public enum ScheduleValidationError: Error, Equatable, Sendable {
    case bothTimesEmpty
    case invalidOffTime
    case invalidOnTime
    case identicalOffAndOnTime
    case invalidCustomWeekdays
    case emptyWorkdays
    case ruleNotFound

    public func localizedMessage(locale: AttendanceLocale) -> String {
        switch self {
        case .bothTimesEmpty:
            return locale.t(
                "请至少填写「自动关闭时间」或「自动开启时间」中的一项。",
                "Enter at least one of Auto-Off Time or Auto-On Time."
            )
        case .invalidOffTime:
            return locale.t(
                "自动关闭时间格式无效，请使用 24 小时制 HH:mm（例如 22:30）。",
                "Invalid Auto-Off Time. Use 24-hour HH:mm format (e.g. 22:30)."
            )
        case .invalidOnTime:
            return locale.t(
                "自动开启时间格式无效，请使用 24 小时制 HH:mm（例如 08:30）。",
                "Invalid Auto-On Time. Use 24-hour HH:mm format (e.g. 08:30)."
            )
        case .identicalOffAndOnTime:
            return locale.t(
                "自动关闭时间与自动开启时间不能相同。",
                "Auto-Off Time and Auto-On Time cannot be identical."
            )
        case .invalidCustomWeekdays:
            return locale.t(
                "指定星期格式无效，请填写如 1,3,5 或 1-5 或 周一、三、五。",
                "Invalid custom weekdays. Use formats like 1,3,5 or 1-5 or Mon,Wed,Fri."
            )
        case .emptyWorkdays:
            return locale.t(
                "请至少勾选 1 天作为自定义工作日。",
                "Select at least one day as a custom workday."
            )
        case .ruleNotFound:
            return locale.t("未找到该定时规则。", "Schedule rule not found.")
        }
    }
}

// MARK: - Schedule Engine Data Structures

public struct ScheduledWifiEvent: Equatable, Hashable, Sendable {
    public let key: String
    public let action: WifiActionKind
    public let scheduledAt: Date
    public let originalScheduledAt: Date
    public let ruleID: String
    public let ruleName: String
    public let ruleUpdatedAt: Date
    public let isOvernightRecovery: Bool
    public let isSnoozed: Bool
    public let windowEndAt: Date?
    public let windowEndKey: String?
}

public struct MergedOfflineInterval: Equatable, Sendable {
    public let start: Date
    public let end: Date
    public let startKey: String
    public let endKey: String
    public let startRuleID: String
    public let startRuleName: String
    public let startRuleUpdatedAt: Date
    public let endRuleID: String
    public let endRuleName: String
    public let endRuleUpdatedAt: Date
    public let originalStart: Date
    public let isOvernightEnd: Bool
    public let isSnoozed: Bool
}

public struct WeeklyCoverageDay: Equatable, Sendable {
    public let isoWeekday: Int
    public let date: Date
    public let offlineMinutes: Int
    public let isToday: Bool
    public let isWorkday: Bool

    public var fraction: Double {
        min(1.0, max(0.0, Double(offlineMinutes) / 1440.0))
    }
}

public struct WifiScheduleSnapshot: Equatable, Sendable {
    public let nextEvent: ScheduledWifiEvent?
    public let nextTurnOff: ScheduledWifiEvent?
    public let nextTurnOn: ScheduledWifiEvent?
    public let activeOfflineInterval: MergedOfflineInterval?
    public let isManualOverride: Bool
    public let isTodayWorkday: Bool
    public let isTodaySkipped: Bool
    public let enabledRuleCount: Int
    public let totalRuleCount: Int
    public let todayActiveRuleCount: Int
    public let weeklyCoverage: [WeeklyCoverageDay]
    public let wifiMatchStatus: AttendanceWifiMatchStatus
    public let isPendingWifiRecovery: Bool
    public let effectiveAllowedSSIDs: [String]
}

public struct ScheduleTickOutcome: Equatable, Sendable {
    public let actionToExecute: ScheduledWifiEvent?
    public let actionSource: WifiLogSource
    public let wifiMatchStatus: AttendanceWifiMatchStatus
    public let missedOffEventsToLog: [ScheduledWifiEvent]
    public let skippedByWifiFilterEvents: [ScheduledWifiEvent]
    public let eventKeysToMarkFired: [String]
    public let warningEvent: ScheduledWifiEvent?
    public let shouldClearExpiredSnooze: Bool
    public let shouldClearExpiredSkipDate: Bool
    public let nextWakeupSeconds: TimeInterval
}

// MARK: - Pure Scheduling Engine (Edge-Triggered, Idempotent, Sleep-Safe, Company Wi-Fi Gated)

public enum WifiScheduleEngine {
    public static let turnOffGraceSeconds: TimeInterval = 5 * 60
    public static let turnOnWakeRecoveryWindowSeconds: TimeInterval = 12 * 3600
    public static let preDisconnectWarningSeconds: TimeInterval = 60

    public static func eventKey(ruleID: String, action: WifiActionKind, dateKey: String, minuteOfDay: Int) -> String {
        "\(ruleID)|\(action.rawValue)|\(dateKey)|\(ScheduleTime.formatClockMinutes(minuteOfDay))"
    }

    public static func effectiveAllowedSSIDs(
        state: WifiScheduleState,
        companySSIDs: [String]
    ) -> [String] {
        state.respectCompanySSIDs ? companySSIDs : []
    }

    public static func buildTimeline(
        state: WifiScheduleState,
        workdays: [Int],
        referenceDate: Date,
        dayOffsetStart: Int = -2,
        dayOffsetEnd: Int = 8,
        respectRuntimeOverrides: Bool = true,
        locale: AttendanceLocale = .zhHans,
        calendar: Calendar = .current
    ) -> (intervals: [MergedOfflineInterval], events: [ScheduledWifiEvent]) {
        let enabledRules = state.rules.filter(\.enabled)
        guard !enabledRules.isEmpty else { return ([], []) }

        let todayStart = calendar.startOfDay(for: referenceDate)
        let skippedKey = respectRuntimeOverrides ? state.skippedDateKey : nil
        let snooze = respectRuntimeOverrides ? state.snooze : nil

        var rawIntervals: [MergedOfflineInterval] = []
        var standaloneEvents: [ScheduledWifiEvent] = []

        for offset in dayOffsetStart...dayOffsetEnd {
            guard let dayStart = calendar.date(byAdding: .day, value: offset, to: todayStart) else { continue }
            let isoDay = ScheduleWeekdays.isoWeekday(for: dayStart, calendar: calendar)
            let dayKey = AttendanceTime.dateKey(for: dayStart, calendar: calendar)
            let isDaySkipped = (skippedKey != nil && skippedKey == dayKey)

            for rule in enabledRules {
                let activeDays = rule.effectiveWeekdays(workdays: workdays)
                guard activeDays.contains(isoDay) else { continue }
                let label = rule.displayName(locale: locale)

                if let offMins = rule.offTimeMinutes, let onMins = rule.onTimeMinutes {
                    if isDaySkipped { continue }

                    let originalStart = ScheduleTime.date(on: dayStart, minuteOfDay: offMins, calendar: calendar)
                    let endDayStart: Date
                    let isOvernight: Bool
                    if onMins > offMins {
                        endDayStart = dayStart
                        isOvernight = false
                    } else {
                        endDayStart = calendar.date(byAdding: .day, value: 1, to: dayStart) ?? dayStart.addingTimeInterval(86_400)
                        isOvernight = true
                    }
                    let endDate = ScheduleTime.date(on: endDayStart, minuteOfDay: onMins, calendar: calendar)
                    let endDayKey = AttendanceTime.dateKey(for: endDayStart, calendar: calendar)

                    let startKey = eventKey(ruleID: rule.id, action: .turnOff, dateKey: dayKey, minuteOfDay: offMins)
                    let endKey = eventKey(ruleID: rule.id, action: .turnOn, dateKey: endDayKey, minuteOfDay: onMins)

                    var effectiveStart = originalStart
                    var isSnoozed = false
                    if let snooze, snooze.eventKey == startKey {
                        if snooze.delayedUntil >= endDate {
                            continue
                        }
                        if snooze.delayedUntil > effectiveStart {
                            effectiveStart = snooze.delayedUntil
                            isSnoozed = true
                        }
                    }

                    rawIntervals.append(
                        MergedOfflineInterval(
                            start: effectiveStart,
                            end: endDate,
                            startKey: startKey,
                            endKey: endKey,
                            startRuleID: rule.id,
                            startRuleName: label,
                            startRuleUpdatedAt: rule.updatedAt,
                            endRuleID: rule.id,
                            endRuleName: label,
                            endRuleUpdatedAt: rule.updatedAt,
                            originalStart: originalStart,
                            isOvernightEnd: isOvernight,
                            isSnoozed: isSnoozed
                        )
                    )
                } else if let offMins = rule.offTimeMinutes {
                    if isDaySkipped { continue }

                    let originalTime = ScheduleTime.date(on: dayStart, minuteOfDay: offMins, calendar: calendar)
                    let key = eventKey(ruleID: rule.id, action: .turnOff, dateKey: dayKey, minuteOfDay: offMins)
                    var effectiveTime = originalTime
                    var isSnoozed = false
                    if let snooze, snooze.eventKey == key, snooze.delayedUntil > effectiveTime {
                        effectiveTime = snooze.delayedUntil
                        isSnoozed = true
                    }

                    standaloneEvents.append(
                        ScheduledWifiEvent(
                            key: key,
                            action: .turnOff,
                            scheduledAt: effectiveTime,
                            originalScheduledAt: originalTime,
                            ruleID: rule.id,
                            ruleName: label,
                            ruleUpdatedAt: rule.updatedAt,
                            isOvernightRecovery: false,
                            isSnoozed: isSnoozed,
                            windowEndAt: nil,
                            windowEndKey: nil
                        )
                    )
                } else if let onMins = rule.onTimeMinutes {
                    if isDaySkipped { continue }

                    let time = ScheduleTime.date(on: dayStart, minuteOfDay: onMins, calendar: calendar)
                    let key = eventKey(ruleID: rule.id, action: .turnOn, dateKey: dayKey, minuteOfDay: onMins)
                    standaloneEvents.append(
                        ScheduledWifiEvent(
                            key: key,
                            action: .turnOn,
                            scheduledAt: time,
                            originalScheduledAt: time,
                            ruleID: rule.id,
                            ruleName: label,
                            ruleUpdatedAt: rule.updatedAt,
                            isOvernightRecovery: false,
                            isSnoozed: false,
                            windowEndAt: nil,
                            windowEndKey: nil
                        )
                    )
                }
            }
        }

        let sortedIntervals = rawIntervals.sorted {
            if $0.start != $1.start { return $0.start < $1.start }
            return $0.end < $1.end
        }

        var merged: [MergedOfflineInterval] = []
        for interval in sortedIntervals {
            if let last = merged.last, interval.start <= last.end {
                let takesNewEnd = interval.end >= last.end
                let combined = MergedOfflineInterval(
                    start: last.start,
                    end: takesNewEnd ? interval.end : last.end,
                    startKey: last.startKey,
                    endKey: takesNewEnd ? interval.endKey : last.endKey,
                    startRuleID: last.startRuleID,
                    startRuleName: last.startRuleName,
                    startRuleUpdatedAt: min(last.startRuleUpdatedAt, interval.startRuleUpdatedAt),
                    endRuleID: takesNewEnd ? interval.endRuleID : last.endRuleID,
                    endRuleName: takesNewEnd ? interval.endRuleName : last.endRuleName,
                    endRuleUpdatedAt: takesNewEnd ? interval.endRuleUpdatedAt : last.endRuleUpdatedAt,
                    originalStart: last.originalStart,
                    isOvernightEnd: takesNewEnd ? interval.isOvernightEnd : last.isOvernightEnd,
                    isSnoozed: last.isSnoozed
                )
                merged[merged.count - 1] = combined
            } else {
                merged.append(interval)
            }
        }

        var events: [ScheduledWifiEvent] = []
        events.reserveCapacity(merged.count * 2 + standaloneEvents.count)
        for interval in merged {
            events.append(
                ScheduledWifiEvent(
                    key: interval.startKey,
                    action: .turnOff,
                    scheduledAt: interval.start,
                    originalScheduledAt: interval.originalStart,
                    ruleID: interval.startRuleID,
                    ruleName: interval.startRuleName,
                    ruleUpdatedAt: interval.startRuleUpdatedAt,
                    isOvernightRecovery: false,
                    isSnoozed: interval.isSnoozed,
                    windowEndAt: interval.end,
                    windowEndKey: interval.endKey
                )
            )
            events.append(
                ScheduledWifiEvent(
                    key: interval.endKey,
                    action: .turnOn,
                    scheduledAt: interval.end,
                    originalScheduledAt: interval.end,
                    ruleID: interval.endRuleID,
                    ruleName: interval.endRuleName,
                    ruleUpdatedAt: interval.endRuleUpdatedAt,
                    isOvernightRecovery: interval.isOvernightEnd,
                    isSnoozed: false,
                    windowEndAt: nil,
                    windowEndKey: nil
                )
            )
        }

        for ev in standaloneEvents {
            let duplicated = events.contains {
                $0.action == ev.action && abs($0.scheduledAt.timeIntervalSince(ev.scheduledAt)) < 1
            }
            if !duplicated {
                events.append(ev)
            }
        }

        events.sort { lhs, rhs in
            if lhs.scheduledAt != rhs.scheduledAt { return lhs.scheduledAt < rhs.scheduledAt }
            if lhs.action != rhs.action { return lhs.action == .turnOff }
            return lhs.key < rhs.key
        }

        return (merged, events)
    }

    public static func evaluateTick(
        state: WifiScheduleState,
        workdays: [Int],
        companySSIDs: [String],
        hardware: AttendanceWifiStatus,
        now: Date,
        alertMode: DisconnectAlertMode,
        locale: AttendanceLocale = .zhHans,
        calendar: Calendar = .current
    ) -> ScheduleTickOutcome {
        let todayKey = AttendanceTime.dateKey(for: now, calendar: calendar)
        let shouldClearExpiredSkipDate: Bool = {
            guard let skipped = state.skippedDateKey else { return false }
            return skipped < todayKey
        }()
        let shouldClearExpiredSnooze: Bool = {
            guard let snooze = state.snooze else { return false }
            return state.firedEventKeys[snooze.eventKey] != nil || now.timeIntervalSince(snooze.delayedUntil) > turnOffGraceSeconds
        }()

        let allowedSSIDs = effectiveAllowedSSIDs(state: state, companySSIDs: companySSIDs)
        let wifiMatchStatus = AttendanceWifiSSIDMatcher.evaluate(companySSIDs: allowedSSIDs, status: hardware)

        guard !state.globalPaused && !state.rules.isEmpty else {
            return ScheduleTickOutcome(
                actionToExecute: nil,
                actionSource: .scheduled,
                wifiMatchStatus: wifiMatchStatus,
                missedOffEventsToLog: [],
                skippedByWifiFilterEvents: [],
                eventKeysToMarkFired: [],
                warningEvent: nil,
                shouldClearExpiredSnooze: shouldClearExpiredSnooze,
                shouldClearExpiredSkipDate: shouldClearExpiredSkipDate,
                nextWakeupSeconds: 30
            )
        }

        let (intervals, events) = buildTimeline(
            state: state,
            workdays: workdays,
            referenceDate: now,
            dayOffsetStart: -2,
            dayOffsetEnd: 8,
            respectRuntimeOverrides: true,
            locale: locale,
            calendar: calendar
        )

        func match(_ event: ScheduledWifiEvent) -> AttendanceWifiMatchStatus {
            guard event.action == .turnOff else { return .unrestricted }
            guard let name = state.rules.first(where: { $0.id == event.ruleID })?.networkName else {
                return wifiMatchStatus
            }
            guard hardware.locationAuthStatus == .authorized else { return .unavailable(authStatus: hardware.locationAuthStatus) }
            guard !name.isEmpty, name == hardware.currentSSID else { return .notMatched(currentSSID: hardware.currentSSID) }
            return .matched(ssid: name)
        }

        var keysToMarkFired: [String] = []
        var freshDueEvents: [ScheduledWifiEvent] = []
        var missedOffToLog: [ScheduledWifiEvent] = []
        var skippedByWifiFilter: [ScheduledWifiEvent] = []
        var wakeRecoveryTurnOn: ScheduledWifiEvent?

        for event in events where event.scheduledAt <= now {
            if state.firedEventKeys[event.key] != nil {
                continue
            }
            if event.scheduledAt < event.ruleUpdatedAt {
                continue
            }

            let age = now.timeIntervalSince(event.scheduledAt)
            if age <= turnOffGraceSeconds {
                freshDueEvents.append(event)
                keysToMarkFired.append(event.key)
            } else {
                keysToMarkFired.append(event.key)
                switch event.action {
                case .turnOff:
                    if age <= turnOnWakeRecoveryWindowSeconds && match(event).isAllowedForScheduledOff {
                        missedOffToLog.append(event)
                    }
                case .turnOn:
                    if age <= turnOnWakeRecoveryWindowSeconds {
                        wakeRecoveryTurnOn = event
                    }
                }
            }
        }

        let insideActiveOfflineWindow = intervals.contains { $0.start <= now && now < $0.end }

        var actionToExecute: ScheduledWifiEvent?
        var actionSource: WifiLogSource = .scheduled

        // Independent schedules at the same time may apply to different networks.
        freshDueEvents.removeAll { event in
            if event.action == .turnOff && !match(event).isAllowedForScheduledOff {
                skippedByWifiFilter.append(event)
                return true
            }
            return false
        }
        if let latestFresh = freshDueEvents.last {
            if isAllowedByWifiFilter(
                event: latestFresh,
                wifiMatchStatus: match(latestFresh),
                state: state,
                hardware: hardware,
                now: now
            ) {
                actionToExecute = latestFresh
                actionSource = .scheduled
            } else if latestFresh.action == .turnOff || !hardware.isPowerOn {
                skippedByWifiFilter.append(latestFresh)
            }
        } else if let recoveryOn = wakeRecoveryTurnOn,
                  !insideActiveOfflineWindow,
                  hardware.hasWifiInterface,
                  !hardware.isPowerOn {
            if isAllowedByWifiFilter(
                event: recoveryOn,
                wifiMatchStatus: match(recoveryOn),
                state: state,
                hardware: hardware,
                now: now
            ) {
                actionToExecute = recoveryOn
                actionSource = .wakeRecovery
            } else {
                skippedByWifiFilter.append(recoveryOn)
            }
        }

        let firedSet = Set(state.firedEventKeys.keys).union(keysToMarkFired)
        let upcomingEvents = events.filter { $0.scheduledAt > now && !firedSet.contains($0.key) }
        let nextTurnOff = upcomingEvents.first { $0.action == .turnOff && match($0).isAllowedForScheduledOff }

        var warningEvent: ScheduledWifiEvent?
        if alertMode.warnsBeforeDisconnect,
           hardware.hasWifiInterface,
           hardware.isPowerOn,
           let nextTurnOff, match(nextTurnOff).isAllowedForScheduledOff {
            let lead = nextTurnOff.scheduledAt.timeIntervalSince(now)
            if lead > 0 && lead <= preDisconnectWarningSeconds && state.warnedEventKeys[nextTurnOff.key] == nil {
                warningEvent = nextTurnOff
            }
        }

        let nextWakeup = computeNextWakeupSeconds(
            now: now,
            upcomingEvents: upcomingEvents,
            nextTurnOff: nextTurnOff,
            calendar: calendar
        )

        return ScheduleTickOutcome(
            actionToExecute: actionToExecute,
            actionSource: actionSource,
            wifiMatchStatus: (actionToExecute ?? skippedByWifiFilter.first).map(match) ?? wifiMatchStatus,
            missedOffEventsToLog: missedOffToLog,
            skippedByWifiFilterEvents: skippedByWifiFilter,
            eventKeysToMarkFired: keysToMarkFired,
            warningEvent: warningEvent,
            shouldClearExpiredSnooze: shouldClearExpiredSnooze,
            shouldClearExpiredSkipDate: shouldClearExpiredSkipDate,
            nextWakeupSeconds: nextWakeup
        )
    }

    public static func isAllowedByWifiFilter(
        event: ScheduledWifiEvent,
        wifiMatchStatus: AttendanceWifiMatchStatus,
        state: WifiScheduleState,
        hardware: AttendanceWifiStatus,
        now: Date
    ) -> Bool {
        switch wifiMatchStatus {
        case .unrestricted, .matched:
            return true
        case .notMatched, .unavailable:
            switch event.action {
            case .turnOff:
                return false
            case .turnOn:
                if state.pendingAllowedWifiRecoveryKeys[event.key] != nil {
                    return true
                }
                if let lastOffAt = state.pendingAllowedWifiDisconnectAt,
                   !hardware.isPowerOn,
                   now.timeIntervalSince(lastOffAt) >= 0,
                   now.timeIntervalSince(lastOffAt) <= 36 * 3600 {
                    return true
                }
                return false
            }
        }
    }

    public static func buildSnapshot(
        state: WifiScheduleState,
        workdays: [Int],
        companySSIDs: [String],
        hardware: AttendanceWifiStatus,
        now: Date,
        locale: AttendanceLocale = .zhHans,
        calendar: Calendar = .current
    ) -> WifiScheduleSnapshot {
        let enabledRules = state.rules.filter(\.enabled)
        let todayIso = ScheduleWeekdays.isoWeekday(for: now, calendar: calendar)
        let workdaySet = Set(ScheduleWeekdays.sanitize(workdays))
        let isTodayWorkday = workdaySet.contains(todayIso)
        let isTodaySkipped = state.isSkippedToday(now: now, calendar: calendar)

        let todayActiveRuleCount = enabledRules.filter {
            $0.effectiveWeekdays(workdays: workdays).contains(todayIso)
        }.count

        let weeklyCoverage = buildWeeklyCoverage(state: state, workdays: workdays, now: now, locale: locale, calendar: calendar)
        let allowedSSIDs = effectiveAllowedSSIDs(state: state, companySSIDs: companySSIDs)
        let wifiMatchStatus = AttendanceWifiSSIDMatcher.evaluate(companySSIDs: allowedSSIDs, status: hardware)
        let isPendingRecovery: Bool = {
            guard !allowedSSIDs.isEmpty, !hardware.isPowerOn else { return false }
            if !state.pendingAllowedWifiRecoveryKeys.isEmpty { return true }
            if let lastOff = state.pendingAllowedWifiDisconnectAt, now.timeIntervalSince(lastOff) <= 36 * 3600 {
                return true
            }
            return false
        }()

        guard !state.globalPaused else {
            return WifiScheduleSnapshot(
                nextEvent: nil,
                nextTurnOff: nil,
                nextTurnOn: nil,
                activeOfflineInterval: nil,
                isManualOverride: false,
                isTodayWorkday: isTodayWorkday,
                isTodaySkipped: isTodaySkipped,
                enabledRuleCount: enabledRules.count,
                totalRuleCount: state.rules.count,
                todayActiveRuleCount: todayActiveRuleCount,
                weeklyCoverage: weeklyCoverage,
                wifiMatchStatus: wifiMatchStatus,
                isPendingWifiRecovery: isPendingRecovery,
                effectiveAllowedSSIDs: allowedSSIDs
            )
        }

        let (intervals, events) = buildTimeline(
            state: state,
            workdays: workdays,
            referenceDate: now,
            dayOffsetStart: -2,
            dayOffsetEnd: 8,
            respectRuntimeOverrides: true,
            locale: locale,
            calendar: calendar
        )

        let upcoming = events.filter {
            $0.scheduledAt > now && state.firedEventKeys[$0.key] == nil
        }

        let nextEvent = upcoming.first
        let nextTurnOff = upcoming.first { $0.action == .turnOff }
        let nextTurnOn = upcoming.first { $0.action == .turnOn }

        let activeInterval = intervals.first { $0.start <= now && now < $0.end }
        let isManualOverride: Bool = {
            guard let activeInterval else { return false }
            let startAlreadyFired = state.firedEventKeys[activeInterval.startKey] != nil
            return startAlreadyFired
                && hardware.hasWifiInterface
                && hardware.isPowerOn
                && wifiMatchStatus.isAllowedForScheduledOff
        }()

        return WifiScheduleSnapshot(
            nextEvent: nextEvent,
            nextTurnOff: nextTurnOff,
            nextTurnOn: nextTurnOn,
            activeOfflineInterval: activeInterval,
            isManualOverride: isManualOverride,
            isTodayWorkday: isTodayWorkday,
            isTodaySkipped: isTodaySkipped,
            enabledRuleCount: enabledRules.count,
            totalRuleCount: state.rules.count,
            todayActiveRuleCount: todayActiveRuleCount,
            weeklyCoverage: weeklyCoverage,
            wifiMatchStatus: wifiMatchStatus,
            isPendingWifiRecovery: isPendingRecovery,
            effectiveAllowedSSIDs: allowedSSIDs
        )
    }

    public static func buildWeeklyCoverage(
        state: WifiScheduleState,
        workdays: [Int],
        now: Date,
        locale: AttendanceLocale = .zhHans,
        calendar: Calendar = .current
    ) -> [WeeklyCoverageDay] {
        let todayStart = calendar.startOfDay(for: now)
        let todayIso = ScheduleWeekdays.isoWeekday(for: now, calendar: calendar)
        let daysSinceMonday = todayIso - 1
        let mondayStart = calendar.date(byAdding: .day, value: -daysSinceMonday, to: todayStart) ?? todayStart
        let workdaySet = Set(ScheduleWeekdays.sanitize(workdays))

        let (intervals, _) = buildTimeline(
            state: state,
            workdays: workdays,
            referenceDate: mondayStart,
            dayOffsetStart: -1,
            dayOffsetEnd: 7,
            respectRuntimeOverrides: false,
            locale: locale,
            calendar: calendar
        )

        return (0..<7).map { offset in
            let dayStart = calendar.date(byAdding: .day, value: offset, to: mondayStart) ?? mondayStart
            let dayEnd = calendar.date(byAdding: .day, value: 1, to: dayStart) ?? dayStart.addingTimeInterval(86_400)
            let isoDay = offset + 1

            var totalSeconds: TimeInterval = 0
            for interval in intervals {
                let overlapStart = max(interval.start, dayStart)
                let overlapEnd = min(interval.end, dayEnd)
                if overlapEnd > overlapStart {
                    totalSeconds += overlapEnd.timeIntervalSince(overlapStart)
                }
            }
            let minutes = min(1440, Int((totalSeconds / 60.0).rounded()))
            return WeeklyCoverageDay(
                isoWeekday: isoDay,
                date: dayStart,
                offlineMinutes: minutes,
                isToday: isoDay == todayIso,
                isWorkday: workdaySet.contains(isoDay)
            )
        }
    }

    private static func computeNextWakeupSeconds(
        now: Date,
        upcomingEvents: [ScheduledWifiEvent],
        nextTurnOff: ScheduledWifiEvent?,
        calendar: Calendar
    ) -> TimeInterval {
        var candidates: [TimeInterval] = [30.0]

        if let first = upcomingEvents.first {
            let delta = first.scheduledAt.timeIntervalSince(now)
            if delta > 0 {
                candidates.append(delta)
                if delta <= 600 {
                    candidates.append(min(delta, 15.0))
                }
            }
        }

        if let nextTurnOff {
            let warnDelta = nextTurnOff.scheduledAt.timeIntervalSince(now) - preDisconnectWarningSeconds
            if warnDelta > 0 {
                candidates.append(warnDelta)
            }
            let fiveMinDelta = nextTurnOff.scheduledAt.timeIntervalSince(now) - 300
            if fiveMinDelta > 0 {
                candidates.append(fiveMinDelta)
            }
        }

        let todayStart = calendar.startOfDay(for: now)
        if let nextMidnight = calendar.date(byAdding: .day, value: 1, to: todayStart) {
            let midnightDelta = nextMidnight.timeIntervalSince(now)
            if midnightDelta > 0 {
                candidates.append(midnightDelta)
            }
        }

        let shortest = candidates.min() ?? 30.0
        return max(1.0, min(30.0, shortest))
    }
}
