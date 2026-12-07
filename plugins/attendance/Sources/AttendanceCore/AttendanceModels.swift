import Foundation

public enum AttendanceLocale: String, Sendable, Equatable {
    case zhHans = "zh-Hans"
    case en = "en"

    public init(raw: String?) {
        if let raw, raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasPrefix("en") {
            self = .en
        } else {
            self = .zhHans
        }
    }

    public var isEnglish: Bool { self == .en }

    public func t(_ zh: String, _ en: String) -> String {
        self == .en ? en : zh
    }
}

public struct YearMonth: Codable, Equatable, Hashable, Comparable, Sendable {
    public let year: Int
    public let month: Int

    public init(year: Int, month: Int) {
        self.year = year
        self.month = min(12, max(1, month))
    }

    public init(date: Date, calendar: Calendar = .current) {
        let comps = calendar.dateComponents([.year, .month], from: date)
        self.year = comps.year ?? 2026
        self.month = min(12, max(1, comps.month ?? 1))
    }

    public var id: String {
        String(format: "%04d-%02d", year, month)
    }

    public static func < (lhs: YearMonth, rhs: YearMonth) -> Bool {
        if lhs.year != rhs.year { return lhs.year < rhs.year }
        return lhs.month < rhs.month
    }

    public func previous() -> YearMonth {
        if month == 1 {
            return YearMonth(year: year - 1, month: 12)
        }
        return YearMonth(year: year, month: month - 1)
    }

    public func next() -> YearMonth {
        if month == 12 {
            return YearMonth(year: year + 1, month: 1)
        }
        return YearMonth(year: year, month: month + 1)
    }

    public func firstDayDate(calendar: Calendar = .current) -> Date? {
        calendar.date(from: DateComponents(year: year, month: month, day: 1))
    }

    public func dayCount(calendar: Calendar = .current) -> Int {
        guard let first = firstDayDate(calendar: calendar),
              let range = calendar.range(of: .day, in: .month, for: first) else {
            return 30
        }
        return range.count
    }

    public func contains(dateKey: String) -> Bool {
        dateKey.hasPrefix(id + "-")
    }

    public func displayTitle(locale: AttendanceLocale) -> String {
        if locale.isEnglish {
            let names = [
                "Jan", "Feb", "Mar", "Apr", "May", "Jun",
                "Jul", "Aug", "Sep", "Oct", "Nov", "Dec",
            ]
            let m = names[max(0, min(11, month - 1))]
            return "\(m) \(year)"
        }
        return "\(year) 年 \(month) 月"
    }

    public func shortTitle(locale: AttendanceLocale) -> String {
        if locale.isEnglish {
            let names = [
                "Jan", "Feb", "Mar", "Apr", "May", "Jun",
                "Jul", "Aug", "Sep", "Oct", "Nov", "Dec",
            ]
            return names[max(0, min(11, month - 1))]
        }
        return "\(month)月"
    }
}

public struct DailyAttendanceRecord: Codable, Equatable, Hashable, Sendable {
    public let date: String
    public var clockInMinutes: Int?
    public var clockOutMinutes: Int?
    public var updatedAt: TimeInterval

    public init(
        date: String,
        clockInMinutes: Int? = nil,
        clockOutMinutes: Int? = nil,
        updatedAt: TimeInterval = Date().timeIntervalSince1970
    ) {
        self.date = date
        self.clockInMinutes = clockInMinutes
        self.clockOutMinutes = clockOutMinutes
        self.updatedAt = updatedAt
    }

    /// Completed work duration in minutes when both clock-in and clock-out are present and valid.
    public var completedWorkMinutes: Int? {
        guard let clockIn = clockInMinutes, let clockOut = clockOutMinutes, clockOut >= clockIn else {
            return nil
        }
        return clockOut - clockIn
    }

    public var isEmpty: Bool {
        clockInMinutes == nil && clockOutMinutes == nil
    }
}

public struct ScreenOnInterval: Codable, Equatable, Hashable, Sendable {
    public let start: TimeInterval
    public let end: TimeInterval

    public init(start: TimeInterval, end: TimeInterval) {
        self.start = min(start, end)
        self.end = max(start, end)
    }

    public var duration: TimeInterval {
        max(0, end - start)
    }
}

public struct DailyScreenSummary: Equatable, Hashable, Sendable {
    public let date: String
    public let totalSeconds: TimeInterval
    public let firstOnDate: Date
    public let lastOnDate: Date
    public let isCurrentlyOn: Bool

    public init(
        date: String,
        totalSeconds: TimeInterval,
        firstOnDate: Date,
        lastOnDate: Date,
        isCurrentlyOn: Bool = false
    ) {
        self.date = date
        self.totalSeconds = max(0, totalSeconds)
        self.firstOnDate = firstOnDate
        self.lastOnDate = lastOnDate
        self.isCurrentlyOn = isCurrentlyOn
    }

    public var totalMinutes: Int {
        guard totalSeconds > 0 else { return 0 }
        return max(1, Int((totalSeconds / 60.0).rounded()))
    }
}

public struct KeyboardCounterCheckpoint: Codable, Equatable, Hashable, Sendable {
    public let lastCounter: UInt32
    public let lastBootTime: Int64
    public let lastDateKey: String
    public let lastSampleAt: TimeInterval

    public init(lastCounter: UInt32, lastBootTime: Int64, lastDateKey: String, lastSampleAt: TimeInterval) {
        self.lastCounter = lastCounter
        self.lastBootTime = lastBootTime
        self.lastDateKey = lastDateKey
        self.lastSampleAt = lastSampleAt
    }
}

public struct DayAttendanceSnapshot: Equatable, Sendable {
    public let dateKey: String
    public let date: Date
    public let isToday: Bool
    public let record: DailyAttendanceRecord?
    public let screen: DailyScreenSummary?
    /// Live elapsed minutes since clock-in when clocked in today without clock-out.
    public let liveWorkMinutes: Int?
    /// Daily keyboard press count (nil when no sampling occurred on this date).
    public let keystrokes: Int?

    public init(
        dateKey: String,
        date: Date,
        isToday: Bool,
        record: DailyAttendanceRecord?,
        screen: DailyScreenSummary?,
        liveWorkMinutes: Int?,
        keystrokes: Int? = nil
    ) {
        self.dateKey = dateKey
        self.date = date
        self.isToday = isToday
        self.record = record
        self.screen = screen
        self.liveWorkMinutes = liveWorkMinutes
        self.keystrokes = keystrokes
    }

    public var completedWorkMinutes: Int? {
        record?.completedWorkMinutes
    }

    public var effectiveWorkMinutes: Int? {
        completedWorkMinutes ?? liveWorkMinutes
    }

    public var isWorking: Bool {
        isToday && record?.clockInMinutes != nil && record?.clockOutMinutes == nil
    }
}

public struct MonthlyAttendanceSummary: Equatable, Sendable {
    public let month: YearMonth
    public let isCurrentMonth: Bool
    public let today: DayAttendanceSnapshot
    public let completedDays: Int
    public let totalWorkMinutes: Int
    public let averageWorkMinutes: Double?
    public let screenDays: Int
    public let totalScreenSeconds: TimeInterval
    public let averageScreenSeconds: Double?
    public let keystrokeDays: Int
    public let totalKeystrokes: Int
    public let averageDailyKeystrokes: Double?
    public let peakDailyKeystrokes: Int?
    /// Number of days in this month with blank clock-in/out that can be filled from screen-on first/last times.
    public let fillableMissingDaysCount: Int
    /// Newest-first days with attendance or screen-on activity (always includes today for current month).
    public let listDays: [DayAttendanceSnapshot]
    /// Chronological days in the month (1...lastVisibleDay) for daily bar chart.
    public let chartDays: [DayAttendanceSnapshot]

    public init(
        month: YearMonth,
        isCurrentMonth: Bool,
        today: DayAttendanceSnapshot,
        completedDays: Int,
        totalWorkMinutes: Int,
        averageWorkMinutes: Double?,
        screenDays: Int,
        totalScreenSeconds: TimeInterval,
        averageScreenSeconds: Double?,
        keystrokeDays: Int = 0,
        totalKeystrokes: Int = 0,
        averageDailyKeystrokes: Double? = nil,
        peakDailyKeystrokes: Int? = nil,
        fillableMissingDaysCount: Int = 0,
        listDays: [DayAttendanceSnapshot],
        chartDays: [DayAttendanceSnapshot]
    ) {
        self.month = month
        self.isCurrentMonth = isCurrentMonth
        self.today = today
        self.completedDays = completedDays
        self.totalWorkMinutes = totalWorkMinutes
        self.averageWorkMinutes = averageWorkMinutes
        self.screenDays = screenDays
        self.totalScreenSeconds = totalScreenSeconds
        self.averageScreenSeconds = averageScreenSeconds
        self.keystrokeDays = keystrokeDays
        self.totalKeystrokes = totalKeystrokes
        self.averageDailyKeystrokes = averageDailyKeystrokes
        self.peakDailyKeystrokes = peakDailyKeystrokes
        self.fillableMissingDaysCount = fillableMissingDaysCount
        self.listDays = listDays
        self.chartDays = chartDays
    }
}

public struct AutoFillResult: Equatable, Sendable {
    public let filledDays: Int
    public let filledClockIns: Int
    public let filledClockOuts: Int
    public let previousRecords: [String: DailyAttendanceRecord?]

    public init(
        filledDays: Int,
        filledClockIns: Int,
        filledClockOuts: Int,
        previousRecords: [String: DailyAttendanceRecord?]
    ) {
        self.filledDays = filledDays
        self.filledClockIns = filledClockIns
        self.filledClockOuts = filledClockOuts
        self.previousRecords = previousRecords
    }
}

public struct AttendanceLedgerFile: Codable, Equatable, Sendable {
    public var schemaVersion: Int
    public var records: [String: DailyAttendanceRecord]
    public var screenIntervals: [ScreenOnInterval]
    /// Live-confirmed off / lock-screen / screensaver spans that historical backfill must never overwrite.
    public var liveInactiveIntervals: [ScreenOnInterval]
    public var lastBackfillTimestamp: TimeInterval?
    /// Tracks backfill algorithm revision (2 = excludes lock screen & screensaver).
    public var backfillVersion: Int
    /// One-time migration revision (1 = cleared legacy v1.0.0/v1.0.1 weekend records so weekends require manual confirmation).
    public var weekendCleanupVersion: Int
    /// Daily anonymous keyboard press totals (`"YYYY-MM-DD": count`).
    public var dailyKeystrokes: [String: Int]
    /// Last WindowServer counter checkpoint for crash/restart-safe delta accumulation.
    public var keyboardCheckpoint: KeyboardCounterCheckpoint?
    /// Local calendar date (`YYYY-MM-DD`) when this plugin was first installed/initialized.
    /// One-click auto-fill only operates on dates `>= installedDateKey`; earlier dates are display-only unless manually edited.
    public var installedDateKey: String?
    /// One-time migration revision (1 = cleared legacy pre-install records that were auto-filled before v1.0.3).
    public var preInstallCleanupVersion: Int

    public init(
        schemaVersion: Int = 1,
        records: [String: DailyAttendanceRecord] = [:],
        screenIntervals: [ScreenOnInterval] = [],
        liveInactiveIntervals: [ScreenOnInterval] = [],
        lastBackfillTimestamp: TimeInterval? = nil,
        backfillVersion: Int = 2,
        weekendCleanupVersion: Int = 1,
        dailyKeystrokes: [String: Int] = [:],
        keyboardCheckpoint: KeyboardCounterCheckpoint? = nil,
        installedDateKey: String? = nil,
        preInstallCleanupVersion: Int = 1
    ) {
        self.schemaVersion = schemaVersion
        self.records = records
        self.screenIntervals = screenIntervals
        self.liveInactiveIntervals = liveInactiveIntervals
        self.lastBackfillTimestamp = lastBackfillTimestamp
        self.backfillVersion = backfillVersion
        self.weekendCleanupVersion = weekendCleanupVersion
        self.dailyKeystrokes = dailyKeystrokes
        self.keyboardCheckpoint = keyboardCheckpoint
        self.installedDateKey = installedDateKey
        self.preInstallCleanupVersion = preInstallCleanupVersion
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion, records, screenIntervals, liveInactiveIntervals, lastBackfillTimestamp
        case backfillVersion, weekendCleanupVersion, dailyKeystrokes, keyboardCheckpoint
        case installedDateKey, preInstallCleanupVersion
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try c.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
        records = try c.decodeIfPresent([String: DailyAttendanceRecord].self, forKey: .records) ?? [:]
        screenIntervals = try c.decodeIfPresent([ScreenOnInterval].self, forKey: .screenIntervals) ?? []
        liveInactiveIntervals = try c.decodeIfPresent([ScreenOnInterval].self, forKey: .liveInactiveIntervals) ?? []
        lastBackfillTimestamp = try c.decodeIfPresent(TimeInterval.self, forKey: .lastBackfillTimestamp)
        backfillVersion = try c.decodeIfPresent(Int.self, forKey: .backfillVersion) ?? 1
        weekendCleanupVersion = try c.decodeIfPresent(Int.self, forKey: .weekendCleanupVersion) ?? 0
        dailyKeystrokes = try c.decodeIfPresent([String: Int].self, forKey: .dailyKeystrokes) ?? [:]
        keyboardCheckpoint = try c.decodeIfPresent(KeyboardCounterCheckpoint.self, forKey: .keyboardCheckpoint)
        installedDateKey = try c.decodeIfPresent(String.self, forKey: .installedDateKey)
        preInstallCleanupVersion = try c.decodeIfPresent(Int.self, forKey: .preInstallCleanupVersion) ?? 0
    }
}

public enum PunchKind: String, Equatable, Sendable {
    case clockedIn
    case clockedOut
    case extendedEarlierIn
    case overnightClockOut
    case unchanged
}

public struct PunchOutcome: Equatable, Sendable {
    public let record: DailyAttendanceRecord
    public let kind: PunchKind
    public let punchMinutes: Int

    public init(record: DailyAttendanceRecord, kind: PunchKind, punchMinutes: Int) {
        self.record = record
        self.kind = kind
        self.punchMinutes = punchMinutes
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
        tone: String = "warning",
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

public enum AttendanceEditError: Error, Equatable, Sendable {
    case invalidDate(String)
    case invalidClockIn(String)
    case invalidClockOut(String)
    case clockOutBeforeClockIn
    case noScreenDataAvailable

    public func localizedMessage(locale: AttendanceLocale) -> String {
        switch self {
        case let .invalidDate(raw):
            return locale.t(
                "日期格式无效（\(raw)），请使用 YYYY-MM-DD（如 2026-12-07）。",
                "Invalid date (\(raw)). Use YYYY-MM-DD (e.g. 2026-12-07)."
            )
        case let .invalidClockIn(raw):
            return locale.t(
                "上班时间格式无效（\(raw)），请使用 HH:mm（如 09:05）。",
                "Invalid clock-in time (\(raw)). Use HH:mm (e.g. 09:05)."
            )
        case let .invalidClockOut(raw):
            return locale.t(
                "下班时间格式无效（\(raw)），请使用 HH:mm（如 18:30，跨夜可填 24:30）。",
                "Invalid clock-out time (\(raw)). Use HH:mm (e.g. 18:30, or 24:30 for overnight)."
            )
        case .clockOutBeforeClockIn:
            return locale.t(
                "下班时间不能早于上班时间（跨夜加班请填写 24:30 等格式）。",
                "Clock-out cannot be earlier than clock-in (use 24:30 for overnight shifts)."
            )
        case .noScreenDataAvailable:
            return locale.t(
                "该日期暂无亮屏记录可供填充。",
                "No screen-on record is available for that date."
            )
        }
    }
}
