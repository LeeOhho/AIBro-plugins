import Foundation

// MARK: - Locale & Options

public enum ScheduleLocale: String, Sendable, Equatable {
    case zhHans = "zh-Hans"
    case en = "en"

    public init(raw: String?) {
        let normalized = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        self = normalized.hasPrefix("en") ? .en : .zhHans
    }

    public func t(_ zh: String, _ en: String) -> String {
        self == .en ? en : zh
    }
}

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

// MARK: - ISO Weekdays (1 = Monday ... 7 = Sunday)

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

    public static func shortBarLabel(_ isoDay: Int, locale: ScheduleLocale) -> String {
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

    public static func fullName(_ isoDay: Int, locale: ScheduleLocale) -> String {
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

    public static func summary(_ rawDays: [Int], locale: ScheduleLocale) -> String {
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

// MARK: - Time Utilities

public enum ScheduleTime {
    public static func dateKey(for date: Date, calendar: Calendar) -> String {
        let comps = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", comps.year ?? 1970, comps.month ?? 1, comps.day ?? 1)
    }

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

    public static func formatClockDate(_ date: Date, calendar: Calendar) -> String {
        let comps = calendar.dateComponents([.hour, .minute], from: date)
        return String(format: "%02d:%02d", comps.hour ?? 0, comps.minute ?? 0)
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

    public static func formatCountdown(seconds: TimeInterval, locale: ScheduleLocale) -> String {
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
        return locale.t("\(hours)h \(minutes)m", "\(hours)h \(minutes)m")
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

    public static func relativeDayLabel(for target: Date, now: Date, locale: ScheduleLocale, calendar: Calendar) -> String {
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

// MARK: - Wi-Fi SSID Allowlist Matching

public enum WifiLocationAuthStatus: String, Codable, Equatable, Hashable, Sendable {
    case authorized
    case notDetermined
    case denied
    case restricted
    case disabled
    case hostUpgradeRequired

    public init(rawHostValue: String?) {
        switch (rawHostValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines) {
        case "authorized": self = .authorized
        case "notDetermined": self = .notDetermined
        case "denied": self = .denied
        case "restricted": self = .restricted
        case "disabled": self = .disabled
        default: self = .notDetermined
        }
    }
}

public enum WifiMatchStatus: Equatable, Hashable, Sendable {
    case unrestricted
    case matched(ssid: String)
    case notMatched(currentSSID: String?)
    case unavailable(authStatus: WifiLocationAuthStatus)

    public var isAllowedForScheduledOff: Bool {
        switch self {
        case .unrestricted, .matched: true
        case .notMatched, .unavailable: false
        }
    }

    public var isMatched: Bool {
        if case .matched = self { return true }
        return false
    }
}

public enum WifiSSIDMatcher {
    public static func normalize(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.lowercased() != "<redacted>" else { return nil }
        return String(trimmed.prefix(64))
    }

    /// Parses multiline or comma-separated Wi-Fi SSID names while preserving internal spaces
    /// (e.g. "Infinix GT 50 Pro", "Company Guest 5G"). Deduplicates case-insensitively.
    public static func parseList(_ raw: String) -> [String] {
        let normalized = raw
            .replacingOccurrences(of: "，", with: "\n")
            .replacingOccurrences(of: "；", with: "\n")
            .replacingOccurrences(of: ";", with: "\n")
            .replacingOccurrences(of: ",", with: "\n")

        var result: [String] = []
        var seenLower: Set<String> = []
        for segment in normalized.split(whereSeparator: \.isNewline) {
            guard let clean = normalize(String(segment)) else { continue }
            if seenLower.insert(clean.lowercased()).inserted {
                result.append(clean)
            }
        }
        return result
    }

    public static func contains(ssid: String, in allowedSSIDs: [String]) -> Bool {
        guard let clean = normalize(ssid) else { return false }
        let target = clean.lowercased()
        return allowedSSIDs.contains { normalize($0)?.lowercased() == target }
    }

    public static func evaluate(
        allowedSSIDs: [String],
        hardware: WifiHardwareStatus
    ) -> WifiMatchStatus {
        let cleanList = allowedSSIDs.compactMap { normalize($0) }
        guard !cleanList.isEmpty else {
            return .unrestricted
        }
        guard hardware.isPowerOn else {
            return .notMatched(currentSSID: nil)
        }
        if let current = normalize(hardware.currentSSID) {
            if contains(ssid: current, in: cleanList) {
                return .matched(ssid: current)
            }
            return .notMatched(currentSSID: current)
        }
        if hardware.locationAuthStatus != .authorized {
            return .unavailable(authStatus: hardware.locationAuthStatus)
        }
        return .notMatched(currentSSID: nil)
    }
}

// MARK: - Schedule Rules & Config

public enum RuleDayScope: String, Codable, Equatable, Hashable, Sendable, CaseIterable {
    case workdays
    case nonWorkdays
    case everyDay
    case custom

    public func title(workdays: [Int], locale: ScheduleLocale) -> String {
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

    public func shortLabel(workdays: [Int], customWeekdays: [Int], locale: ScheduleLocale) -> String {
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

    public func compactPopoverLabel(workdays: [Int], customWeekdays: [Int], locale: ScheduleLocale) -> String {
        switch self {
        case .workdays:
            return locale.t("工作日", "Workdays")
        case .nonWorkdays:
            return locale.t("非工作日", "Off-days")
        case .everyDay:
            return locale.t("每天", "Daily")
        case .custom:
            return ScheduleWeekdays.summary(customWeekdays, locale: locale)
        }
    }
}

public struct WifiScheduleRule: Codable, Equatable, Hashable, Sendable, Identifiable {
    public var id: String
    public var name: String
    public var enabled: Bool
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

    public func displayName(locale: ScheduleLocale) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        return timeRangeText(locale: locale)
    }

    public func timeRangeText(locale: ScheduleLocale) -> String {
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

    public func popoverTimeRangeText(locale: ScheduleLocale) -> String {
        switch (offTimeMinutes, onTimeMinutes) {
        case let (off?, on?):
            return "\(ScheduleTime.formatClockMinutes(off))–\(ScheduleTime.formatClockMinutes(on))"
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

public struct WifiScheduleConfig: Codable, Equatable, Sendable {
    public var schemaVersion: Int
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

    public init(
        schemaVersion: Int = 1,
        workdays: [Int] = ScheduleWeekdays.defaultWorkdays,
        rules: [WifiScheduleRule] = [],
        allowedSSIDs: [String] = [],
        globalPaused: Bool = false,
        skippedDateKey: String? = nil,
        snooze: WifiSnoozeState? = nil,
        firedEventKeys: [String: Date] = [:],
        warnedEventKeys: [String: Date] = [:],
        pendingAllowedWifiRecoveryKeys: [String: Date] = [:],
        pendingAllowedWifiDisconnectAt: Date? = nil,
        logs: [WifiExecutionLogEntry] = []
    ) {
        self.schemaVersion = schemaVersion
        self.workdays = ScheduleWeekdays.sanitize(workdays)
        self.rules = rules
        self.allowedSSIDs = WifiSSIDMatcher.parseList(allowedSSIDs.joined(separator: "\n"))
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
        case schemaVersion, workdays, rules, allowedSSIDs, globalPaused
        case skippedDateKey, snooze, firedEventKeys, warnedEventKeys
        case pendingAllowedWifiRecoveryKeys, pendingAllowedWifiDisconnectAt, logs
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try c.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
        workdays = ScheduleWeekdays.sanitize(try c.decodeIfPresent([Int].self, forKey: .workdays) ?? ScheduleWeekdays.defaultWorkdays)
        rules = try c.decodeIfPresent([WifiScheduleRule].self, forKey: .rules) ?? []
        let rawSSIDs = try c.decodeIfPresent([String].self, forKey: .allowedSSIDs) ?? []
        allowedSSIDs = WifiSSIDMatcher.parseList(rawSSIDs.joined(separator: "\n"))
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
        return skippedDateKey == ScheduleTime.dateKey(for: now, calendar: calendar)
    }

    public var hasWifiRestriction: Bool {
        !allowedSSIDs.isEmpty
    }
}

// MARK: - Hardware Status & Errors

public enum WifiControlError: Error, Equatable, Hashable, Sendable {
    case noInterface
    case authorizationRequired(String)
    case commandFailed(String)

    public func localizedTitle(locale: ScheduleLocale) -> String {
        switch self {
        case .noInterface:
            return locale.t("未检测到本机 Wi-Fi 网卡", "No Wi-Fi Interface Detected")
        case .authorizationRequired:
            return locale.t("系统已锁定 Wi-Fi 开关权限", "Administrator Authorization Required")
        case .commandFailed:
            return locale.t("Wi-Fi 切换失败", "Wi-Fi Switch Failed")
        }
    }

    public func localizedMessage(locale: ScheduleLocale) -> String {
        switch self {
        case .noInterface:
            return locale.t(
                "当前 Mac 未发现可用 Wi-Fi 硬件接口，自动断网功能无法执行。",
                "No Wi-Fi hardware interface was found on this Mac."
            )
        case .authorizationRequired:
            return locale.t(
                "检测到 macOS 开启了「开关 Wi-Fi 需要管理员密码」。为避免打扰，插件不弹密码框；请在系统设置中关闭该限制后重试。",
                "macOS requires administrator authorization to toggle Wi-Fi. Disable this restriction in System Settings to allow silent scheduled switching."
            )
        case let .commandFailed(detail):
            return locale.t("系统返回错误：\(detail)", "System returned an error: \(detail)")
        }
    }
}

public struct WifiHardwareStatus: Equatable, Hashable, Sendable {
    public let interfaceName: String?
    public let isPowerOn: Bool
    public let currentSSID: String?
    public let savedSSIDs: [String]
    public let locationAuthStatus: WifiLocationAuthStatus
    public let hasActiveEthernet: Bool
    public let lastError: WifiControlError?

    public init(
        interfaceName: String?,
        isPowerOn: Bool,
        currentSSID: String? = nil,
        savedSSIDs: [String] = [],
        locationAuthStatus: WifiLocationAuthStatus = .authorized,
        hasActiveEthernet: Bool = false,
        lastError: WifiControlError? = nil
    ) {
        self.interfaceName = interfaceName
        self.isPowerOn = isPowerOn
        self.currentSSID = WifiSSIDMatcher.normalize(currentSSID)
        self.savedSSIDs = savedSSIDs
        self.locationAuthStatus = locationAuthStatus
        self.hasActiveEthernet = hasActiveEthernet
        self.lastError = lastError
    }

    public var hasWifiInterface: Bool {
        interfaceName != nil
    }
}

// MARK: - Rule Validation Error & Transient UI Banner

public enum ScheduleValidationError: Error, Equatable, Sendable {
    case bothTimesEmpty
    case invalidOffTime
    case invalidOnTime
    case identicalOffAndOnTime
    case invalidCustomWeekdays
    case emptyWorkdays
    case emptyWifiName
    case ruleNotFound

    public func localizedMessage(locale: ScheduleLocale) -> String {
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
                "Auto-Off Time and Auto-On Time cannot be the same."
            )
        case .invalidCustomWeekdays:
            return locale.t(
                "指定星期格式无效，可填 1,3,5、1-5 或 周一、三、五。",
                "Invalid custom weekdays. Use formats like 1,3,5, 1-5, or Mon,Wed,Fri."
            )
        case .emptyWorkdays:
            return locale.t(
                "请至少勾选一天作为自定义工作日。",
                "Select at least one day as a custom workday."
            )
        case .emptyWifiName:
            return locale.t(
                "Wi-Fi 名称不能为空。",
                "Wi-Fi name cannot be empty."
            )
        case .ruleNotFound:
            return locale.t("未找到对应规则。", "Rule not found.")
        }
    }
}

public struct StatusBanner: Equatable, Sendable {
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
