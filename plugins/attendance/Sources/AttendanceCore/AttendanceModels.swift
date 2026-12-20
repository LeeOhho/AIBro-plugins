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

/// Host capabilities parsed from `plugin.handshake` for progressive v2.8 enhancement
/// while preserving full backwards compatibility down to `minHostVersion: "1.2.4"`.
public struct AttendanceHostCapabilities: Equatable, Sendable {
    public var hostWifi: Bool
    public var hostSchedule: Bool
    public var hostPrivilegedHelper: Bool
    public var hostPermissions: Bool
    public var filePicker: Bool
    public var visual: Bool
    public var activityState: Bool
    public var chartStyles: Bool
    public var chartRawScale: Bool
    public var composition: Bool
    public var instruments = false
    public var monthlyGrid = false
    public var heatmap: Bool

    public init(
        hostWifi: Bool = false,
        hostSchedule: Bool = false,
        hostPrivilegedHelper: Bool = false,
        hostPermissions: Bool = false,
        filePicker: Bool = false,
        visual: Bool = false,
        activityState: Bool = false,
        chartStyles: Bool = false,
        chartRawScale: Bool = false,
        composition: Bool = false,
        heatmap: Bool = false
    ) {
        self.hostWifi = hostWifi
        self.hostSchedule = hostSchedule
        self.hostPrivilegedHelper = hostPrivilegedHelper
        self.hostPermissions = hostPermissions
        self.filePicker = filePicker
        self.visual = visual
        self.activityState = activityState
        self.chartStyles = chartStyles
        self.chartRawScale = chartRawScale
        self.composition = composition
        self.heatmap = heatmap
    }

    public init(capabilityNames: [String]) {
        let set = Set(capabilityNames)
        self.hostWifi = set.contains("host.wifi")
        self.hostSchedule = set.contains("host.schedule")
        self.hostPrivilegedHelper = set.contains("host.privilegedHelper")
        self.hostPermissions = set.contains("host.permissions")
        self.filePicker = set.contains("ui.filePicker")
        self.visual = set.contains("ui.visual")
        self.activityState = set.contains("ui.activityState")
        self.chartStyles = set.contains("ui.chartStyles")
        self.chartRawScale = set.contains("ui.chartRawScale")
        self.composition = set.contains("ui.composition")
        self.instruments = set.contains("ui.instrument")
        self.monthlyGrid = set.contains("ui.instrument.month") && set.contains("ui.form.review")
        self.heatmap = set.contains("ui.heatmap")
    }

    public static let legacy = AttendanceHostCapabilities()

    public static let v28 = AttendanceHostCapabilities(
        hostWifi: true,
        hostSchedule: true,
        filePicker: true,
        visual: true,
        activityState: true,
        chartStyles: true,
        chartRawScale: true,
        composition: true,
        heatmap: true
    )
}

public enum AttendanceChartMetric: String, Codable, Equatable, Hashable, Sendable {
    case workHours
    case screenTime
    case keystrokes
}

public enum AttendanceChartRange: String, Codable, Equatable, Hashable, Sendable {
    case month
    case last90Days
}

public enum AttendanceActivityState: String, Equatable, Sendable {
    case idle
    case running
    case done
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

    public init?(id: String) {
        let parts = id.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: "-")
        guard parts.count == 2,
              parts[0].count == 4,
              let y = Int(parts[0]),
              let m = Int(parts[1]),
              (2000...2100).contains(y),
              (1...12).contains(m) else {
            return nil
        }
        self.year = y
        self.month = m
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

    /// Recorded work duration in minutes when both clock-in and clock-out are present and strictly positive.
    /// A 0-minute span (`clockOut == clockIn`) is never treated as a valid completed workday.
    public var completedWorkMinutes: Int? {
        guard let clockIn = clockInMinutes, let clockOut = clockOutMinutes, clockOut > clockIn else {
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

/// Live active screen-on interval tagged with the connected Wi-Fi SSID.
/// Kept strictly separate from Wi-Fi-blind OSLog/pmset backfill so home usage can never
/// leak into office-scoped attendance summaries or one-click auto-fill.
public struct WifiScreenInterval: Codable, Equatable, Hashable, Sendable {
    public let start: TimeInterval
    public let end: TimeInterval
    public let ssid: String

    public init(start: TimeInterval, end: TimeInterval, ssid: String) {
        self.start = min(start, end)
        self.end = max(start, end)
        self.ssid = ssid
    }

    public var duration: TimeInterval {
        max(0, end - start)
    }

    public var asScreenInterval: ScreenOnInterval {
        ScreenOnInterval(start: start, end: end)
    }
}

public struct DailyScreenSummary: Codable, Equatable, Hashable, Sendable {
    public let date: String
    public let totalSeconds: TimeInterval
    public let firstOnDate: Date
    public let lastOnDate: Date
    public let isCurrentlyOn: Bool
    /// True when at least one significant screen-on segment started fresh on this calendar day
    /// (false when the day only contains an overnight midnight carryover tail from the previous day).
    public let hasFreshStartOnDay: Bool

    public init(
        date: String,
        totalSeconds: TimeInterval,
        firstOnDate: Date,
        lastOnDate: Date,
        isCurrentlyOn: Bool = false,
        hasFreshStartOnDay: Bool = true
    ) {
        self.date = date
        self.totalSeconds = max(0, totalSeconds)
        self.firstOnDate = firstOnDate
        self.lastOnDate = lastOnDate
        self.isCurrentlyOn = isCurrentlyOn
        self.hasFreshStartOnDay = hasFreshStartOnDay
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
    /// All-location screen summary exposed ONLY as an optional reference in single-day manual editing
    /// when company Wi-Fi lock is active and the day has no office-Wi-Fi screen activity (e.g. WFH days).
    /// Batch one-click auto-fill strictly ignores this field.
    public let fallbackScreen: DailyScreenSummary?
    /// Live elapsed minutes since clock-in while today's workday is active.
    /// Completed shifts settle on the first day. A single continuing shift may span midnight.
    public let liveWorkMinutes: Int?
    public let conflict: String?
    /// Daily keyboard press count (nil when no sampling occurred on this date).
    public let keystrokes: Int?

    public init(
        dateKey: String,
        date: Date,
        isToday: Bool,
        record: DailyAttendanceRecord?,
        screen: DailyScreenSummary?,
        fallbackScreen: DailyScreenSummary? = nil,
        liveWorkMinutes: Int?,
        keystrokes: Int? = nil,
        conflict: String? = nil
    ) {
        self.conflict = conflict
        self.dateKey = dateKey
        self.date = date
        self.isToday = isToday
        self.record = record
        self.screen = screen
        self.fallbackScreen = fallbackScreen
        self.liveWorkMinutes = liveWorkMinutes
        self.keystrokes = keystrokes
    }

    /// Recorded earliest-to-latest punch span (available both during today after 2+ punches and on settled past days).
    public var recordedWorkMinutes: Int? {
        record?.completedWorkMinutes
    }

    /// Settled work duration counted toward monthly totals and averages.
    /// A conflicting legacy pair stays editable but contributes no time to summaries.
    public var completedWorkMinutes: Int? {
        conflict == nil ? record?.completedWorkMinutes : nil
    }

    public var effectiveWorkMinutes: Int? {
        isWorking ? liveWorkMinutes : completedWorkMinutes
    }

    /// A shift is live only until the user explicitly clocks out.
    public var isWorking: Bool {
        isToday && record?.clockInMinutes != nil && record?.clockOutMinutes == nil
    }

    public var hasLatestPunch: Bool {
        record?.clockInMinutes != nil && record?.clockOutMinutes != nil
    }
}

public struct OvernightShiftSnapshot: Equatable, Sendable {
    public let dateKey: String
    public let record: DailyAttendanceRecord
    public let liveWorkMinutes: Int

    public init(dateKey: String, record: DailyAttendanceRecord, liveWorkMinutes: Int) {
        self.dateKey = dateKey
        self.record = record
        self.liveWorkMinutes = max(0, liveWorkMinutes)
    }
}

/// Lightweight summary built exclusively for `menubar.render` and background `host.menubar.push`
/// without scanning 31 days of historical screen intervals or WFH fallback intervals.
public struct MenuBarSummary: Equatable, Sendable {
    public let month: YearMonth
    public let today: DayAttendanceSnapshot
    public let activeOvernight: OvernightShiftSnapshot?
    public let completedDays: Int
    public let averageWorkMinutes: Double?
    public let isOfficeWifiScoped: Bool

    public init(
        month: YearMonth,
        today: DayAttendanceSnapshot,
        activeOvernight: OvernightShiftSnapshot? = nil,
        completedDays: Int,
        averageWorkMinutes: Double?,
        isOfficeWifiScoped: Bool
    ) {
        self.month = month
        self.today = today
        self.activeOvernight = activeOvernight
        self.completedDays = completedDays
        self.averageWorkMinutes = averageWorkMinutes
        self.isOfficeWifiScoped = isOfficeWifiScoped
    }

    public init(from summary: MonthlyAttendanceSummary) {
        self.month = summary.month
        self.today = summary.today
        self.activeOvernight = summary.activeOvernight
        self.completedDays = summary.completedDays
        self.averageWorkMinutes = summary.averageWorkMinutes
        self.isOfficeWifiScoped = summary.isOfficeWifiScoped
    }
}

/// Daily point for 90-day / multi-metric trend bars (Host v2.8 supports up to 120 bars).
public struct TrendDayPoint: Equatable, Sendable {
    public let dateKey: String
    public let date: Date
    public let isToday: Bool
    public let isWorking: Bool
    public let effectiveWorkMinutes: Int?
    public let clockOutMinutes: Int?
    public let screen: DailyScreenSummary?
    public let keystrokes: Int?

    public init(
        dateKey: String,
        date: Date,
        isToday: Bool,
        isWorking: Bool,
        effectiveWorkMinutes: Int?,
        clockOutMinutes: Int?,
        screen: DailyScreenSummary?,
        keystrokes: Int?
    ) {
        self.dateKey = dateKey
        self.date = date
        self.isToday = isToday
        self.isWorking = isWorking
        self.effectiveWorkMinutes = effectiveWorkMinutes
        self.clockOutMinutes = clockOutMinutes
        self.screen = screen
        self.keystrokes = keystrokes
    }
}

/// Single day cell for Host v2.8 `type: "heatmap"` (16-week attendance rhythm matrix).
public struct HeatmapDayCell: Equatable, Sendable {
    public let dateKey: String
    public let date: Date
    public let isToday: Bool
    public let workMinutes: Int?
    public let screen: DailyScreenSummary?
    public let level: Int
    public let hoursValue: Double

    public init(
        dateKey: String,
        date: Date,
        isToday: Bool,
        workMinutes: Int?,
        screen: DailyScreenSummary?,
        level: Int,
        hoursValue: Double
    ) {
        self.dateKey = dateKey
        self.date = date
        self.isToday = isToday
        self.workMinutes = workMinutes
        self.screen = screen
        self.level = min(4, max(0, level))
        self.hoursValue = max(0, hoursValue)
    }
}

/// Monthly composition breakdown for Host v2.8 `type: "composition"`.
public struct MonthCompositionSummary: Equatable, Sendable {
    public let officeScreenMinutes: Int
    public let nonOfficeScreenMinutes: Int
    public let completedWorkdays: Int
    public let activeOrPartialWorkdays: Int
    public let fillableWorkdays: Int
    public let otherWorkdays: Int

    public init(
        officeScreenMinutes: Int = 0,
        nonOfficeScreenMinutes: Int = 0,
        completedWorkdays: Int = 0,
        activeOrPartialWorkdays: Int = 0,
        fillableWorkdays: Int = 0,
        otherWorkdays: Int = 0
    ) {
        self.officeScreenMinutes = max(0, officeScreenMinutes)
        self.nonOfficeScreenMinutes = max(0, nonOfficeScreenMinutes)
        self.completedWorkdays = max(0, completedWorkdays)
        self.activeOrPartialWorkdays = max(0, activeOrPartialWorkdays)
        self.fillableWorkdays = max(0, fillableWorkdays)
        self.otherWorkdays = max(0, otherWorkdays)
    }
}

/// Lossless daily screen rollup used to compact raw intervals older than 45 days.
public struct ArchivedDailyScreen: Codable, Equatable, Hashable, Sendable {
    public let totalSeconds: TimeInterval
    public let firstOnTS: TimeInterval
    public let lastOnTS: TimeInterval
    public let hasFreshStartOnDay: Bool

    public init(
        totalSeconds: TimeInterval,
        firstOnTS: TimeInterval,
        lastOnTS: TimeInterval,
        hasFreshStartOnDay: Bool
    ) {
        self.totalSeconds = max(0, totalSeconds)
        self.firstOnTS = firstOnTS
        self.lastOnTS = max(firstOnTS, lastOnTS)
        self.hasFreshStartOnDay = hasFreshStartOnDay
    }
}

/// Lossless per-SSID daily screen rollup so changing `companySSIDs` later still recomputes archived days accurately.
public struct ArchivedWifiDayEntry: Codable, Equatable, Hashable, Sendable {
    public let ssid: String
    public let totalSeconds: TimeInterval
    public let firstOnTS: TimeInterval
    public let lastOnTS: TimeInterval
    public let hasFreshStartOnDay: Bool

    public init(
        ssid: String,
        totalSeconds: TimeInterval,
        firstOnTS: TimeInterval,
        lastOnTS: TimeInterval,
        hasFreshStartOnDay: Bool
    ) {
        self.ssid = ssid
        self.totalSeconds = max(0, totalSeconds)
        self.firstOnTS = firstOnTS
        self.lastOnTS = max(firstOnTS, lastOnTS)
        self.hasFreshStartOnDay = hasFreshStartOnDay
    }
}

public struct MonthlyAttendanceSummary: Equatable, Sendable {
    public let month: YearMonth
    public let isCurrentMonth: Bool
    public let today: DayAttendanceSnapshot
    /// Active pre-05:00 overnight shift carried over from yesterday when today has no punches yet.
    public let activeOvernight: OvernightShiftSnapshot?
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
    /// True when screen summaries & one-click auto-fill are scoped to locked company Wi-Fi SSIDs.
    public let isOfficeWifiScoped: Bool
    /// Number of days in this month with blank clock-in/out that can be filled from screen-on first/last times.
    public let fillableMissingDaysCount: Int
    /// Newest-first days with attendance or screen-on activity (always includes today for current month).
    public let listDays: [DayAttendanceSnapshot]
    /// Chronological days in the month (1...lastVisibleDay) for daily bar chart.
    public let chartDays: [DayAttendanceSnapshot]
    /// Monthly composition metrics (office vs non-office screen split or workday status distribution).
    public let composition: MonthCompositionSummary
    /// Raw work-hour series for the month's settled/active days (drives Bento KPI sparklines on Host v2.8).
    public let workHoursSparkline: [Double]
    public let workHoursSparklineLabels: [String]
    /// Raw daily keystroke series for the month (drives Bento keystroke KPI sparkline on Host v2.8).
    public let keystrokesSparkline: [Double]
    public let keystrokesSparklineLabels: [String]

    public init(
        month: YearMonth,
        isCurrentMonth: Bool,
        today: DayAttendanceSnapshot,
        activeOvernight: OvernightShiftSnapshot? = nil,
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
        isOfficeWifiScoped: Bool = false,
        fillableMissingDaysCount: Int = 0,
        listDays: [DayAttendanceSnapshot],
        chartDays: [DayAttendanceSnapshot],
        composition: MonthCompositionSummary = MonthCompositionSummary(),
        workHoursSparkline: [Double] = [],
        workHoursSparklineLabels: [String] = [],
        keystrokesSparkline: [Double] = [],
        keystrokesSparklineLabels: [String] = []
    ) {
        self.month = month
        self.isCurrentMonth = isCurrentMonth
        self.today = today
        self.activeOvernight = activeOvernight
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
        self.isOfficeWifiScoped = isOfficeWifiScoped
        self.fillableMissingDaysCount = fillableMissingDaysCount
        self.listDays = listDays
        self.chartDays = chartDays
        self.composition = composition
        self.workHoursSparkline = workHoursSparkline
        self.workHoursSparklineLabels = workHoursSparklineLabels
        self.keystrokesSparkline = keystrokesSparkline
        self.keystrokesSparklineLabels = keystrokesSparklineLabels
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
    /// Keep closed dates under their original coverage, including days with no eligible office time.
    /// No second list of networks or raw intervals is needed.
    struct ClosedScreenDay: Codable, Equatable, Sendable {
        let reading: DailyScreenSummary
        let office: Bool
    }
    var closedScreenDays: [String:ClosedScreenDay] = [:]
    var officeChangedAt: Date?
    var approvedSchedule: Bool?
    var approvedCounting: Bool?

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
    // Only one local day. Missing hours are unknown, not zero. Older ledgers
    // can still contribute their daily totals without supplying this field.
    struct MeasuredHours: Codable, Equatable, Sendable {
        let dateKey: String
        var counts = [Int?](repeating: nil, count: 24)
    }
    var measuredHours: MeasuredHours?
    public var keyboardCountingEnabled = false
    public var needsKeyboardBaseline = true
    /// Last WindowServer counter checkpoint for crash/restart-safe delta accumulation.
    public var keyboardCheckpoint: KeyboardCounterCheckpoint?
    /// Local calendar date (`YYYY-MM-DD`) when this plugin was first installed/initialized.
    /// One-click auto-fill only operates on dates `>= installedDateKey`; earlier dates are display-only unless manually edited.
    public var installedDateKey: String?
    /// One-time migration revision (1 = cleared legacy pre-install records that were auto-filled before v1.0.3).
    public var preInstallCleanupVersion: Int
    /// Dates explicitly cleared by the user (e.g. leave/holiday) so one-click auto-fill skips them until punched/edited again.
    public var autoFillExcludedDates: Set<String>
    /// Optional locked company Wi-Fi SSID allowlist. Empty = track all screen-on (default); non-empty = scope screen-on & auto-fill to office Wi-Fi only.
    public var companySSIDs: [String]
    /// Live active screen-on intervals tagged with the connected Wi-Fi SSID.
    public var wifiScreenIntervals: [WifiScreenInterval]
    /// Persisted UI view preferences (remembered without polluting `optionsSchema`).
    public var chartMetric: AttendanceChartMetric?
    public var chartRange: AttendanceChartRange?
    /// Lossless daily rollups compacted from historical raw intervals older than 45 days.
    public var archivedDailyScreen: [String: ArchivedDailyScreen]
    public var archivedDailyWifiScreen: [String: [ArchivedWifiDayEntry]]
    /// Shared ISO weekdays (1=Mon ... 7=Sun) governing both attendance workday auto-fill/composition and Wi-Fi schedules.
    public var workdays: [Int]
    /// Embedded Wi-Fi scheduling rules, runtime overrides, recovery checkpoints, and execution logs.
    public var wifiSchedule: WifiScheduleState
    /// One-time migration revision (1 = checked & imported legacy `com.aibro.plugin.wifi-schedule/schedule.json`).
    public var migratedWifiScheduleVersion: Int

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
        preInstallCleanupVersion: Int = 1,
        autoFillExcludedDates: Set<String> = [],
        companySSIDs: [String] = [],
        wifiScreenIntervals: [WifiScreenInterval] = [],
        chartMetric: AttendanceChartMetric? = nil,
        chartRange: AttendanceChartRange? = nil,
        archivedDailyScreen: [String: ArchivedDailyScreen] = [:],
        archivedDailyWifiScreen: [String: [ArchivedWifiDayEntry]] = [:],
        workdays: [Int] = ScheduleWeekdays.defaultWorkdays,
        wifiSchedule: WifiScheduleState = WifiScheduleState(),
        migratedWifiScheduleVersion: Int = 0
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
        self.autoFillExcludedDates = autoFillExcludedDates
        self.companySSIDs = companySSIDs
        self.wifiScreenIntervals = wifiScreenIntervals
        self.chartMetric = chartMetric
        self.chartRange = chartRange
        self.archivedDailyScreen = archivedDailyScreen
        self.archivedDailyWifiScreen = archivedDailyWifiScreen
        let sanitizedWorkdays = ScheduleWeekdays.sanitize(workdays)
        self.workdays = sanitizedWorkdays.isEmpty ? ScheduleWeekdays.defaultWorkdays : sanitizedWorkdays
        self.wifiSchedule = wifiSchedule
        self.migratedWifiScheduleVersion = migratedWifiScheduleVersion
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion, records, screenIntervals, liveInactiveIntervals, lastBackfillTimestamp
        case backfillVersion, weekendCleanupVersion, dailyKeystrokes, measuredHours, keyboardCheckpoint, keyboardCountingEnabled, needsKeyboardBaseline
        case installedDateKey, preInstallCleanupVersion, autoFillExcludedDates
        case companySSIDs, wifiScreenIntervals, closedScreenDays, officeChangedAt, approvedSchedule, approvedCounting
        case chartMetric, chartRange, archivedDailyScreen, archivedDailyWifiScreen
        case workdays, wifiSchedule, migratedWifiScheduleVersion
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
        keyboardCountingEnabled = try c.decodeIfPresent(Bool.self, forKey: .keyboardCountingEnabled) ?? false
        needsKeyboardBaseline = try c.decodeIfPresent(Bool.self, forKey: .needsKeyboardBaseline) ?? !keyboardCountingEnabled
        dailyKeystrokes = try c.decodeIfPresent([String: Int].self, forKey: .dailyKeystrokes) ?? [:]
        if let saved = try? c.decode(MeasuredHours.self, forKey: .measuredHours),
           saved.counts.count == 24, let total = dailyKeystrokes[saved.dateKey], total >= 0 {
            var left = total
            if saved.counts.compactMap({ $0 }).allSatisfy({ count in
                guard count >= 0, count <= left else { return false }
                left -= count
                return true
            }) { measuredHours = saved }
        }
        keyboardCheckpoint = try c.decodeIfPresent(KeyboardCounterCheckpoint.self, forKey: .keyboardCheckpoint)
        installedDateKey = try c.decodeIfPresent(String.self, forKey: .installedDateKey)
        preInstallCleanupVersion = try c.decodeIfPresent(Int.self, forKey: .preInstallCleanupVersion) ?? 0
        autoFillExcludedDates = try c.decodeIfPresent(Set<String>.self, forKey: .autoFillExcludedDates) ?? []
        closedScreenDays = try c.decodeIfPresent([String:ClosedScreenDay].self,forKey:.closedScreenDays) ?? [:]
        approvedSchedule = try c.decodeIfPresent(Bool.self,forKey:.approvedSchedule)
        approvedCounting = try c.decodeIfPresent(Bool.self,forKey:.approvedCounting)
        officeChangedAt = try c.decodeIfPresent(Date.self,forKey:.officeChangedAt)
        companySSIDs = try c.decodeIfPresent([String].self, forKey: .companySSIDs) ?? []
        wifiScreenIntervals = try c.decodeIfPresent([WifiScreenInterval].self, forKey: .wifiScreenIntervals) ?? []
        chartMetric = try c.decodeIfPresent(AttendanceChartMetric.self, forKey: .chartMetric)
        chartRange = try c.decodeIfPresent(AttendanceChartRange.self, forKey: .chartRange)
        archivedDailyScreen = try c.decodeIfPresent([String: ArchivedDailyScreen].self, forKey: .archivedDailyScreen) ?? [:]
        archivedDailyWifiScreen = try c.decodeIfPresent([String: [ArchivedWifiDayEntry]].self, forKey: .archivedDailyWifiScreen) ?? [:]
        let decodedWorkdays = ScheduleWeekdays.sanitize(
            try c.decodeIfPresent([Int].self, forKey: .workdays) ?? ScheduleWeekdays.defaultWorkdays
        )
        workdays = decodedWorkdays.isEmpty ? ScheduleWeekdays.defaultWorkdays : decodedWorkdays
        wifiSchedule = try c.decodeIfPresent(WifiScheduleState.self, forKey: .wifiSchedule) ?? WifiScheduleState()
        migratedWifiScheduleVersion = try c.decodeIfPresent(Int.self, forKey: .migratedWifiScheduleVersion) ?? 0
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
    case futureDate(String)
    case futureTime
    case emptyTime
    case couldNotSave
    case invalidClockIn(String)
    case invalidClockOut(String)
    case clockOutBeforeClockIn
    case noScreenDataAvailable
    case overlaps(String)

    public func localizedMessage(locale: AttendanceLocale) -> String {
        switch self {
        case let .invalidDate(raw):
            return locale.t(
                "日期格式无效（\(raw)），请使用 YYYY-MM-DD（如 2026-12-07）。",
                "Invalid date (\(raw)). Use YYYY-MM-DD (e.g. 2026-12-07)."
            )
        case .futureTime: return locale.t("打卡时间不能晚于现在", "Time cannot be in the future")
        case .emptyTime: return locale.t("请填写打卡时间", "Enter a punch time")
        case .couldNotSave: return locale.t("未能保存，请重试", "Could not save. Try again.")
        case let .futureDate(raw):
            return locale.t(
                "不支持补录未来日期（\(raw)）。",
                "Cannot log attendance for a future date (\(raw))."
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
                "下班时间必须晚于上班时间（跨夜加班请填写 24:30 等格式）。",
                "Clock-out must be later than clock-in (use 24:30 for overnight shifts)."
            )
        case .overlaps(let date):
            return locale.t("与 \(date) 的打卡时间重叠", "Overlaps the shift on \(date)")
        case .noScreenDataAvailable:
            return locale.t(
                "该日期暂无亮屏记录可供填充。",
                "No screen-on record is available for that date."
            )
        }
    }
}
