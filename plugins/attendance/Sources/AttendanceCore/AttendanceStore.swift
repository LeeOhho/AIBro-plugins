import Foundation

/// Persistent attendance and screen-on interval store.
/// All date math honors the injected `Calendar` so unit tests stay deterministic across timezones.
public final class AttendanceStore {
    public static let ledgerFilename = "attendance.v1.json"
    public static let retentionDays = 400
    public static let intervalMergeGapSeconds: TimeInterval = 45
    public static let noiseSegmentThresholdSeconds: TimeInterval = 30
    public static let overnightCutoffHour = 5

    public let calendar: Calendar
    private var fileURL: URL?
    private var ledger = AttendanceLedgerFile()
    private var lastLiveSampleAt: Date?
    private var lastLiveSampleWasOn = false
    private var screenDirty = false
    private var lastScreenSaveAt: Date = .distantPast

    public init(calendar: Calendar = .current) {
        self.calendar = calendar
    }

    public var records: [String: DailyAttendanceRecord] { ledger.records }
    public var screenIntervals: [ScreenOnInterval] { ledger.screenIntervals }
    public var lastBackfillTimestamp: TimeInterval? { ledger.lastBackfillTimestamp }

    /// Configures persistence under the host-assigned plugin `dataDirectory` and loads existing data.
    @discardableResult
    public func configure(dataDirectory: String?) -> String? {
        guard let dataDirectory, !dataDirectory.isEmpty else {
            fileURL = nil
            return nil
        }
        let dirURL = URL(fileURLWithPath: dataDirectory, isDirectory: true)
        fileURL = dirURL.appendingPathComponent(Self.ledgerFilename, isDirectory: false)
        return loadIfPresent()
    }

    private func loadIfPresent() -> String? {
        guard let fileURL, FileManager.default.fileExists(atPath: fileURL.path) else {
            return nil
        }
        do {
            let data = try Data(contentsOf: fileURL)
            let decoded = try JSONDecoder().decode(AttendanceLedgerFile.self, from: data)
            ledger = decoded
            ledger.screenIntervals = Self.normalizeIntervals(
                decoded.screenIntervals,
                mergeGap: Self.intervalMergeGapSeconds,
                retentionCutoff: Date().timeIntervalSince1970 - Double(Self.retentionDays) * 86_400
            )
            return nil
        } catch {
            ledger = AttendanceLedgerFile()
            return "读取历史考勤数据失败，已初始化空账本：\(error.localizedDescription)"
        }
    }

    public func saveNow() {
        guard let fileURL else { return }
        let dirURL = fileURL.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(
                at: dirURL,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(ledger)
            try data.write(to: fileURL, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
            screenDirty = false
            lastScreenSaveAt = .now
        } catch {
            // Keep in-memory state intact if disk write fails transiently.
        }
    }

    public func flushIfDirty(now: Date = .now, minInterval: TimeInterval = 60, force: Bool = false) {
        guard screenDirty else { return }
        if force || now.timeIntervalSince(lastScreenSaveAt) >= minInterval {
            saveNow()
        }
    }

    // MARK: - Clock In / Clock Out / Manual Edit

    @discardableResult
    public func clockIn(now: Date) -> DailyAttendanceRecord {
        let key = AttendanceTime.dateKey(for: now, calendar: calendar)
        let mins = AttendanceTime.minutesOfDay(for: now, calendar: calendar)
        var rec = ledger.records[key] ?? DailyAttendanceRecord(date: key, updatedAt: now.timeIntervalSince1970)
        rec.clockInMinutes = mins
        // If an earlier clock-out exists before the new clock-in, clear it to avoid an invalid negative span.
        if let existingOut = rec.clockOutMinutes, existingOut < mins {
            rec.clockOutMinutes = nil
        }
        rec.updatedAt = now.timeIntervalSince1970
        ledger.records[key] = rec
        saveNow()
        return rec
    }

    @discardableResult
    public func clockOut(now: Date) -> DailyAttendanceRecord {
        let todayKey = AttendanceTime.dateKey(for: now, calendar: calendar)
        let mins = AttendanceTime.minutesOfDay(for: now, calendar: calendar)

        // Overnight grace: before 05:00, if today has no clock-in and yesterday has an open shift, close yesterday.
        if mins < Self.overnightCutoffHour * 60,
           ledger.records[todayKey]?.clockInMinutes == nil,
           let yesterdayDate = calendar.date(byAdding: .day, value: -1, to: now) {
            let yesterdayKey = AttendanceTime.dateKey(for: yesterdayDate, calendar: calendar)
            if var yesterdayRec = ledger.records[yesterdayKey],
               yesterdayRec.clockInMinutes != nil,
               yesterdayRec.clockOutMinutes == nil {
                yesterdayRec.clockOutMinutes = 24 * 60 + mins
                yesterdayRec.updatedAt = now.timeIntervalSince1970
                ledger.records[yesterdayKey] = yesterdayRec
                saveNow()
                return yesterdayRec
            }
        }

        var rec = ledger.records[todayKey] ?? DailyAttendanceRecord(date: todayKey, updatedAt: now.timeIntervalSince1970)
        if let existingIn = rec.clockInMinutes, mins < existingIn {
            rec.clockOutMinutes = existingIn
        } else {
            rec.clockOutMinutes = mins
        }
        rec.updatedAt = now.timeIntervalSince1970
        ledger.records[todayKey] = rec
        saveNow()
        return rec
    }

    public func editDay(
        dateRaw: String,
        clockInRaw: String,
        clockOutRaw: String,
        useScreenTimes: Bool = false,
        clearRecord: Bool = false,
        now: Date
    ) -> Result<DailyAttendanceRecord?, AttendanceEditError> {
        guard let dateKey = AttendanceTime.canonicalDateKey(dateRaw, calendar: calendar) else {
            return .failure(.invalidDate(dateRaw))
        }

        if clearRecord {
            ledger.records.removeValue(forKey: dateKey)
            saveNow()
            return .success(nil)
        }

        var clockInMinutes: Int?
        var clockOutMinutes: Int?

        if useScreenTimes {
            guard let screen = dailyScreenSummary(for: dateKey, now: now) else {
                return .failure(.noScreenDataAvailable)
            }
            clockInMinutes = AttendanceTime.minutesOfDay(for: screen.firstOnDate, calendar: calendar)
            let lastMins = AttendanceTime.minutesOfDay(for: screen.lastOnDate, calendar: calendar)
            if let inMins = clockInMinutes, lastMins >= inMins {
                clockOutMinutes = lastMins
            } else {
                clockOutMinutes = clockInMinutes
            }
        } else {
            let trimmedIn = clockInRaw.trimmingCharacters(in: .whitespacesAndNewlines)
            let trimmedOut = clockOutRaw.trimmingCharacters(in: .whitespacesAndNewlines)

            if !trimmedIn.isEmpty {
                guard let parsed = AttendanceTime.parseTimeMinutes(trimmedIn, allowOvernight: false) else {
                    return .failure(.invalidClockIn(trimmedIn))
                }
                clockInMinutes = parsed
            }
            if !trimmedOut.isEmpty {
                guard let parsed = AttendanceTime.parseTimeMinutes(trimmedOut, allowOvernight: true) else {
                    return .failure(.invalidClockOut(trimmedOut))
                }
                clockOutMinutes = parsed
            }
        }

        if clockInMinutes == nil && clockOutMinutes == nil {
            ledger.records.removeValue(forKey: dateKey)
            saveNow()
            return .success(nil)
        }

        if let inMins = clockInMinutes, let outMins = clockOutMinutes, outMins < inMins {
            return .failure(.clockOutBeforeClockIn)
        }

        let updated = DailyAttendanceRecord(
            date: dateKey,
            clockInMinutes: clockInMinutes,
            clockOutMinutes: clockOutMinutes,
            updatedAt: now.timeIntervalSince1970
        )
        ledger.records[dateKey] = updated
        saveNow()
        return .success(updated)
    }

    // MARK: - Screen-On Tracking & Backfill Merging

    /// Records a live probe tick (called every ~15s while resident).
    /// Returns `true` if screen-on state transitioned (`on <-> off`), false for steady-state ticks.
    @discardableResult
    public func recordLiveScreenSample(
        isScreenOn: Bool,
        at now: Date,
        maxBridgeGap: TimeInterval = 75
    ) -> Bool {
        let nowTS = now.timeIntervalSince1970
        let prevDate = lastLiveSampleAt
        let prevWasOn = lastLiveSampleWasOn
        let hadPrevious = (prevDate != nil)
        let stateTransitioned = !hadPrevious || (prevWasOn != isScreenOn)
        lastLiveSampleAt = now
        lastLiveSampleWasOn = isScreenOn

        guard isScreenOn else {
            return hadPrevious && prevWasOn
        }

        let startTS: TimeInterval
        if prevWasOn, let prevDate {
            let delta = nowTS - prevDate.timeIntervalSince1970
            if delta >= 0 && delta <= maxBridgeGap {
                startTS = prevDate.timeIntervalSince1970
            } else {
                startTS = nowTS
            }
        } else {
            startTS = nowTS
        }

        let added = ScreenOnInterval(start: startTS, end: nowTS)
        var next = ledger.screenIntervals
        if let last = next.last, added.start <= last.end + Self.intervalMergeGapSeconds {
            next[next.count - 1] = ScreenOnInterval(start: min(last.start, added.start), end: max(last.end, added.end))
        } else {
            next.append(added)
            next = Self.normalizeIntervals(
                next,
                mergeGap: Self.intervalMergeGapSeconds,
                retentionCutoff: nowTS - Double(Self.retentionDays) * 86_400
            )
        }
        if next != ledger.screenIntervals {
            ledger.screenIntervals = next
            screenDirty = true
        }
        return stateTransitioned
    }

    /// Merges historical screen-on intervals recovered from macOS logs without erasing locally tracked history.
    @discardableResult
    public func mergeBackfillIntervals(_ incoming: [ScreenOnInterval], through watermark: Date) -> Bool {
        let previous = ledger.screenIntervals
        if !incoming.isEmpty {
            let cutoff = watermark.timeIntervalSince1970 - Double(Self.retentionDays) * 86_400
            ledger.screenIntervals = Self.normalizeIntervals(
                ledger.screenIntervals + incoming,
                mergeGap: Self.intervalMergeGapSeconds,
                retentionCutoff: cutoff
            )
        }
        ledger.lastBackfillTimestamp = watermark.timeIntervalSince1970
        let changed = ledger.screenIntervals != previous
        if changed {
            saveNow()
        } else {
            screenDirty = true
        }
        return changed
    }

    public static func normalizeIntervals(
        _ raw: [ScreenOnInterval],
        mergeGap: TimeInterval = intervalMergeGapSeconds,
        retentionCutoff: TimeInterval = -.infinity
    ) -> [ScreenOnInterval] {
        let filtered = raw.filter { $0.start.isFinite && $0.end.isFinite && $0.end >= retentionCutoff }
            .sorted { lhs, rhs in
                if lhs.start != rhs.start { return lhs.start < rhs.start }
                return lhs.end < rhs.end
            }
        guard !filtered.isEmpty else { return [] }
        var merged: [ScreenOnInterval] = [filtered[0]]
        for item in filtered.dropFirst() {
            let last = merged[merged.count - 1]
            if item.start <= last.end + mergeGap {
                merged[merged.count - 1] = ScreenOnInterval(start: last.start, end: max(last.end, item.end))
            } else {
                merged.append(item)
            }
        }
        return merged
    }

    // MARK: - Daily & Monthly Aggregation

    public func dailyScreenSummary(for dateKey: String, now: Date) -> DailyScreenSummary? {
        guard let dayStart = AttendanceTime.parseDateKey(dateKey, calendar: calendar),
              let nextMidnight = calendar.date(byAdding: .day, value: 1, to: dayStart) else {
            return nil
        }
        let todayKey = AttendanceTime.dateKey(for: now, calendar: calendar)
        let isToday = (dateKey == todayKey)
        let dayStartTS = dayStart.timeIntervalSince1970
        let hardEndTS = isToday ? min(nextMidnight.timeIntervalSince1970, now.timeIntervalSince1970) : nextMidnight.timeIntervalSince1970
        guard hardEndTS >= dayStartTS else { return nil }

        struct ClippedSegment {
            let start: TimeInterval
            let end: TimeInterval
            let startedFreshOnDay: Bool
        }

        var segments: [ClippedSegment] = []
        var totalSeconds: TimeInterval = 0
        for interval in ledger.screenIntervals {
            if interval.end < dayStartTS { continue }
            if interval.start > hardEndTS { break }
            let segStart = max(interval.start, dayStartTS)
            let segEnd = min(interval.end, hardEndTS)
            guard segEnd >= segStart else { continue }
            totalSeconds += (segEnd - segStart)
            segments.append(
                ClippedSegment(
                    start: segStart,
                    end: segEnd,
                    startedFreshOnDay: interval.start >= dayStartTS
                )
            )
        }

        guard !segments.isEmpty else { return nil }

        // Prefer fresh screen-on transitions (>= 30s if available) over an overnight midnight carryover tail,
        // so staying awake until 01:00 and starting work at 09:20 reports first screen-on as 09:20 rather than 00:00.
        let significant = segments.filter { ($0.end - $0.start) >= Self.noiseSegmentThresholdSeconds }
        let pool = significant.isEmpty ? segments : significant
        let freshPool = pool.filter(\.startedFreshOnDay)

        let firstTS = freshPool.first?.start ?? pool.first!.start
        let rawLastTS = pool.last!.end
        // Clamp exact next-midnight boundary to 23:59:00 so HH:mm displays 23:59 instead of 00:00.
        let lastTS = (rawLastTS >= nextMidnight.timeIntervalSince1970)
            ? (nextMidnight.timeIntervalSince1970 - 60)
            : rawLastTS

        let currentlyOn = isToday && lastLiveSampleWasOn
            && (now.timeIntervalSince1970 - (segments.last?.end ?? 0)) <= 90

        return DailyScreenSummary(
            date: dateKey,
            totalSeconds: totalSeconds,
            firstOnDate: Date(timeIntervalSince1970: firstTS),
            lastOnDate: Date(timeIntervalSince1970: max(firstTS, lastTS)),
            isCurrentlyOn: currentlyOn
        )
    }

    public func daySnapshot(for dateKey: String, now: Date) -> DayAttendanceSnapshot? {
        guard let date = AttendanceTime.parseDateKey(dateKey, calendar: calendar) else { return nil }
        let todayKey = AttendanceTime.dateKey(for: now, calendar: calendar)
        let isToday = (dateKey == todayKey)
        let record = ledger.records[dateKey]
        let screen = dailyScreenSummary(for: dateKey, now: now)
        let liveMinutes: Int?
        if isToday, let clockIn = record?.clockInMinutes, record?.clockOutMinutes == nil {
            liveMinutes = max(0, AttendanceTime.minutesOfDay(for: now, calendar: calendar) - clockIn)
        } else {
            liveMinutes = nil
        }
        return DayAttendanceSnapshot(
            dateKey: dateKey,
            date: date,
            isToday: isToday,
            record: record,
            screen: screen,
            liveWorkMinutes: liveMinutes
        )
    }

    public func monthlySummary(for month: YearMonth, now: Date) -> MonthlyAttendanceSummary {
        let currentMonth = YearMonth(date: now, calendar: calendar)
        let isCurrentMonth = (month == currentMonth)
        let todayKey = AttendanceTime.dateKey(for: now, calendar: calendar)
        let todayDayNumber = calendar.component(.day, from: now)
        let totalDaysInMonth = month.dayCount(calendar: calendar)
        let lastChartDay: Int
        if month == currentMonth {
            lastChartDay = todayDayNumber
        } else if month > currentMonth {
            lastChartDay = 0
        } else {
            lastChartDay = totalDaysInMonth
        }

        let todaySnapshot = daySnapshot(for: todayKey, now: now) ?? DayAttendanceSnapshot(
            dateKey: todayKey,
            date: calendar.startOfDay(for: now),
            isToday: true,
            record: nil,
            screen: nil,
            liveWorkMinutes: nil
        )

        var completedDays = 0
        var totalWorkMinutes = 0
        var screenDays = 0
        var totalScreenSeconds: TimeInterval = 0
        var chartDays: [DayAttendanceSnapshot] = []
        var listDays: [DayAttendanceSnapshot] = []

        for day in 1...totalDaysInMonth {
            let key = AttendanceTime.dateKey(year: month.year, month: month.month, day: day)
            guard let snap = daySnapshot(for: key, now: now) else { continue }
            if let work = snap.completedWorkMinutes {
                completedDays += 1
                totalWorkMinutes += work
            }
            if let screen = snap.screen, screen.totalSeconds > 0 {
                screenDays += 1
                totalScreenSeconds += screen.totalSeconds
            }
            if day <= lastChartDay {
                chartDays.append(snap)
            }
            let hasActivity = (snap.record != nil && !(snap.record?.isEmpty ?? true)) || snap.screen != nil
            if hasActivity || (isCurrentMonth && snap.isToday) {
                listDays.append(snap)
            }
        }

        listDays.reverse()

        let avgWork: Double? = completedDays > 0 ? Double(totalWorkMinutes) / Double(completedDays) : nil
        let avgScreen: Double? = screenDays > 0 ? totalScreenSeconds / Double(screenDays) : nil

        return MonthlyAttendanceSummary(
            month: month,
            isCurrentMonth: isCurrentMonth,
            today: todaySnapshot,
            completedDays: completedDays,
            totalWorkMinutes: totalWorkMinutes,
            averageWorkMinutes: avgWork,
            screenDays: screenDays,
            totalScreenSeconds: totalScreenSeconds,
            averageScreenSeconds: avgScreen,
            listDays: listDays,
            chartDays: chartDays
        )
    }
}
