import Foundation

/// Persistent attendance and screen-on interval store.
/// All date math honors the injected `Calendar` so unit tests stay deterministic across timezones.
public final class AttendanceStore {
    public static let ledgerFilename = "attendance.v1.json"
    public static let currentBackfillVersion = 2
    public static let currentWeekendCleanupVersion = 1
    public static let currentPreInstallCleanupVersion = 1
    public static let retentionDays = 400
    public static let inactiveRetentionDays = 40
    public static let intervalMergeGapSeconds: TimeInterval = 45
    public static let noiseSegmentThresholdSeconds: TimeInterval = 30
    public static let overnightCutoffHour = 5
    public static let maxReasonableKeystrokeTickDelta = 500_000

    public let calendar: Calendar
    private var fileURL: URL?
    private var ledger = AttendanceLedgerFile()
    private var lastLiveSampleAt: Date?
    private var lastLiveSampleWasOn = false
    private var hasInProcessKeyboardSample = false
    private var screenDirty = false
    private var lastScreenSaveAt: Date = .distantPast

    public init(calendar: Calendar = .current) {
        self.calendar = calendar
    }

    public var records: [String: DailyAttendanceRecord] { ledger.records }
    public var screenIntervals: [ScreenOnInterval] { ledger.screenIntervals }
    public var liveInactiveIntervals: [ScreenOnInterval] { ledger.liveInactiveIntervals }
    public var dailyKeystrokes: [String: Int] { ledger.dailyKeystrokes }
    public var installedDateKey: String? { ledger.installedDateKey }
    public var lastBackfillTimestamp: TimeInterval? { ledger.lastBackfillTimestamp }
    public var needsBackfillUpgrade: Bool { ledger.backfillVersion < Self.currentBackfillVersion }

    /// Configures persistence under the host-assigned plugin `dataDirectory` and loads existing data.
    @discardableResult
    public func configure(dataDirectory: String?, now: Date = .now) -> String? {
        guard let dataDirectory, !dataDirectory.isEmpty else {
            fileURL = nil
            ensureInstalledDateInitialized(now: now)
            return nil
        }
        let dirURL = URL(fileURLWithPath: dataDirectory, isDirectory: true)
        fileURL = dirURL.appendingPathComponent(Self.ledgerFilename, isDirectory: false)
        var notes: [String] = []
        if let loadNote = loadIfPresent(now: now) {
            notes.append(loadNote)
        }
        ensureInstalledDateInitialized(now: now)
        if let preInstallNote = runPreInstallCleanupIfNeeded() {
            notes.append(preInstallNote)
        }
        return notes.isEmpty ? nil : notes.joined(separator: "；")
    }

    /// Sets `installedDateKey` once (never overwritten once established).
    /// Checks both `dataDirectory` (created once at first plugin launch and never atomically replaced)
    /// and `attendance.v1.json` so atomic ledger rewrites on later days never shift the inferred install date forward.
    public func ensureInstalledDateInitialized(now: Date) {
        guard ledger.installedDateKey == nil else { return }
        let todayKey = AttendanceTime.dateKey(for: now, calendar: calendar)
        var earliestKey = todayKey
        if let fileURL {
            for candidate in [fileURL.deletingLastPathComponent(), fileURL] {
                if let attrs = try? FileManager.default.attributesOfItem(atPath: candidate.path),
                   let createdAt = attrs[.creationDate] as? Date {
                    let createdKey = AttendanceTime.dateKey(for: createdAt, calendar: calendar)
                    if createdKey < earliestKey {
                        earliestKey = createdKey
                    }
                }
            }
        }
        ledger.installedDateKey = earliestKey
        saveNow()
    }

    /// One-time v1.0.3 migration: clears pre-install attendance records (`date < installedDateKey`)
    /// that may have been auto-filled by v1.0.1/v1.0.2, while preserving all screen-on history for display
    /// and all records from `installedDateKey` onward. Future manual edits on any date remain untouched.
    private func runPreInstallCleanupIfNeeded() -> String? {
        guard ledger.preInstallCleanupVersion < Self.currentPreInstallCleanupVersion,
              let installKey = ledger.installedDateKey else {
            return nil
        }
        var removedCount = 0
        for dateKey in Array(ledger.records.keys) where dateKey < installKey {
            ledger.records.removeValue(forKey: dateKey)
            removedCount += 1
        }
        ledger.preInstallCleanupVersion = Self.currentPreInstallCleanupVersion
        saveNow()
        if removedCount > 0 {
            return "已自动清理 \(removedCount) 条安装日（\(installKey)）前的历史补录考勤（亮屏历史仍保留展示）"
        }
        return nil
    }

    /// Explicit setter for deterministic unit tests.
    public func setInstalledDateKey(_ dateKey: String) {
        ledger.installedDateKey = AttendanceTime.canonicalDateKey(dateKey, calendar: calendar) ?? dateKey
    }

    private func loadIfPresent(now: Date) -> String? {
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
                retentionCutoff: now.timeIntervalSince1970 - Double(Self.retentionDays) * 86_400
            )
            ledger.liveInactiveIntervals = Self.normalizeIntervals(
                decoded.liveInactiveIntervals,
                mergeGap: Self.intervalMergeGapSeconds,
                retentionCutoff: now.timeIntervalSince1970 - Double(Self.inactiveRetentionDays) * 86_400
            )
            // One-time v1.0.2 migration: clear weekend records from pre-1.0.2 ledgers (which could have been
            // auto-filled in v1.0.1), so weekends strictly require manual confirmation or single-day fill.
            if ledger.weekendCleanupVersion < Self.currentWeekendCleanupVersion {
                var removedWeekendCount = 0
                for dateKey in Array(ledger.records.keys) {
                    if let date = AttendanceTime.parseDateKey(dateKey, calendar: calendar),
                       calendar.isDateInWeekend(date) {
                        ledger.records.removeValue(forKey: dateKey)
                        removedWeekendCount += 1
                    }
                }
                ledger.weekendCleanupVersion = Self.currentWeekendCleanupVersion
                saveNow()
                if removedWeekendCount > 0 {
                    return "已清空旧版已补充的 \(removedWeekendCount) 条周末考勤记录（周末需手动确认或单日单独补充）"
                }
            }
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

    // MARK: - Unified Punch / Legacy Clock In & Out / Manual Edit

    /// Unified single-button punch:
    /// - First punch of the day sets `clockInMinutes` (上班).
    /// - Repeated punches keep the earliest punch as `clockInMinutes` (上班) and the latest punch as `clockOutMinutes` (下班).
    /// - Fully compatible with all existing/legacy `DailyAttendanceRecord` data (including manual edits, partial records, and auto-filled days).
    /// - Overnight grace: before 05:00, if today has no record yet and yesterday has an open or overnight shift, updates yesterday's clock-out.
    @discardableResult
    public func punch(now: Date) -> PunchOutcome {
        let todayKey = AttendanceTime.dateKey(for: now, calendar: calendar)
        let mins = AttendanceTime.minutesOfDay(for: now, calendar: calendar)

        // Overnight grace: before 05:00, if today has no punches yet, close or extend yesterday's overnight shift.
        let todayRecord = ledger.records[todayKey]
        if mins < Self.overnightCutoffHour * 60,
           (todayRecord == nil || todayRecord?.isEmpty == true),
           let yesterdayDate = calendar.date(byAdding: .day, value: -1, to: now) {
            let yesterdayKey = AttendanceTime.dateKey(for: yesterdayDate, calendar: calendar)
            if var yesterdayRec = ledger.records[yesterdayKey],
               yesterdayRec.clockInMinutes != nil {
                let overnightMins = 24 * 60 + mins
                if yesterdayRec.clockOutMinutes == nil {
                    yesterdayRec.clockOutMinutes = overnightMins
                    yesterdayRec.updatedAt = now.timeIntervalSince1970
                    ledger.records[yesterdayKey] = yesterdayRec
                    saveNow()
                    return PunchOutcome(record: yesterdayRec, kind: .overnightClockOut, punchMinutes: overnightMins)
                }
                if let existingOut = yesterdayRec.clockOutMinutes, existingOut >= 24 * 60 {
                    if overnightMins > existingOut {
                        yesterdayRec.clockOutMinutes = overnightMins
                        yesterdayRec.updatedAt = now.timeIntervalSince1970
                        ledger.records[yesterdayKey] = yesterdayRec
                        saveNow()
                        return PunchOutcome(record: yesterdayRec, kind: .overnightClockOut, punchMinutes: overnightMins)
                    } else {
                        return PunchOutcome(record: yesterdayRec, kind: .unchanged, punchMinutes: overnightMins)
                    }
                }
            }
        }

        var rec = todayRecord ?? DailyAttendanceRecord(date: todayKey, updatedAt: now.timeIntervalSince1970)
        switch (rec.clockInMinutes, rec.clockOutMinutes) {
        case (nil, nil):
            rec.clockInMinutes = mins
            rec.clockOutMinutes = nil
            rec.updatedAt = now.timeIntervalSince1970
            ledger.records[todayKey] = rec
            saveNow()
            return PunchOutcome(record: rec, kind: .clockedIn, punchMinutes: mins)

        case let (existingIn?, nil):
            if mins > existingIn {
                rec.clockOutMinutes = mins
                rec.updatedAt = now.timeIntervalSince1970
                ledger.records[todayKey] = rec
                saveNow()
                return PunchOutcome(record: rec, kind: .clockedOut, punchMinutes: mins)
            } else if mins < existingIn {
                rec.clockInMinutes = mins
                rec.clockOutMinutes = existingIn
                rec.updatedAt = now.timeIntervalSince1970
                ledger.records[todayKey] = rec
                saveNow()
                return PunchOutcome(record: rec, kind: .extendedEarlierIn, punchMinutes: mins)
            } else {
                // Same-minute repeat right after first punch: stay in working state instead of creating a 0m shift.
                return PunchOutcome(record: rec, kind: .unchanged, punchMinutes: mins)
            }

        case let (nil, existingOut?):
            // Legacy partial record with only clock-out: earliest = clockIn, latest = clockOut.
            if mins < existingOut {
                rec.clockInMinutes = mins
                rec.clockOutMinutes = existingOut
                rec.updatedAt = now.timeIntervalSince1970
                ledger.records[todayKey] = rec
                saveNow()
                return PunchOutcome(record: rec, kind: .extendedEarlierIn, punchMinutes: mins)
            } else if mins > existingOut {
                rec.clockInMinutes = existingOut
                rec.clockOutMinutes = mins
                rec.updatedAt = now.timeIntervalSince1970
                ledger.records[todayKey] = rec
                saveNow()
                return PunchOutcome(record: rec, kind: .clockedOut, punchMinutes: mins)
            } else {
                return PunchOutcome(record: rec, kind: .unchanged, punchMinutes: mins)
            }

        case let (existingIn?, existingOut?):
            let earliest = min(existingIn, mins)
            let latest = max(existingOut, mins)
            if earliest != existingIn || latest != existingOut {
                let kind: PunchKind = latest > existingOut ? .clockedOut : .extendedEarlierIn
                rec.clockInMinutes = earliest
                rec.clockOutMinutes = latest
                rec.updatedAt = now.timeIntervalSince1970
                ledger.records[todayKey] = rec
                saveNow()
                return PunchOutcome(record: rec, kind: kind, punchMinutes: mins)
            } else {
                return PunchOutcome(record: rec, kind: .unchanged, punchMinutes: mins)
            }
        }
    }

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

    /// One-click auto-fill: populates ONLY blank attendance times on **weekdays (Mon–Fri)** in `month`
    /// starting from the plugin installation date (`installedDateKey`, inclusive) using each day's
    /// first and last active screen-on times.
    /// - Dates strictly before `installedDateKey` are display-only and excluded from one-click auto-fill.
    /// - Weekends (Saturday & Sunday) are strictly excluded unless manually punched/edited by the user.
    /// - Existing manual clock-in or clock-out records are strictly preserved and never overwritten.
    /// - For today (`isToday`, if a weekday): fills a missing clock-in from today's first screen-on time
    ///   without prematurely closing clock-out while the workday is still in progress.
    /// - For past weekdays (`>= installedDateKey`): fills both blank clock-in and blank clock-out (or whichever side is missing).
    public func autoFillMissingFromScreen(in month: YearMonth, now: Date) -> AutoFillResult {
        let currentMonth = YearMonth(date: now, calendar: calendar)
        guard month <= currentMonth else {
            return AutoFillResult(filledDays: 0, filledClockIns: 0, filledClockOuts: 0, previousRecords: [:])
        }

        let todayKey = AttendanceTime.dateKey(for: now, calendar: calendar)
        let minAllowedDateKey = ledger.installedDateKey ?? todayKey
        let lastDay = (month == currentMonth)
            ? calendar.component(.day, from: now)
            : month.dayCount(calendar: calendar)

        var filledDays = 0
        var filledClockIns = 0
        var filledClockOuts = 0
        var previousRecords: [String: DailyAttendanceRecord?] = [:]

        for day in 1...lastDay {
            let key = AttendanceTime.dateKey(year: month.year, month: month.month, day: day)
            guard key >= minAllowedDateKey,
                  let dayDate = AttendanceTime.parseDateKey(key, calendar: calendar),
                  !calendar.isDateInWeekend(dayDate),
                  let screen = dailyScreenSummary(for: key, now: now),
                  screen.totalSeconds > 0 else {
                continue
            }

            let isToday = (key == todayKey)
            let existing = ledger.records[key]
            var updated = existing ?? DailyAttendanceRecord(date: key, updatedAt: now.timeIntervalSince1970)
            let firstMins = AttendanceTime.minutesOfDay(for: screen.firstOnDate, calendar: calendar)
            let lastMins = max(firstMins, AttendanceTime.minutesOfDay(for: screen.lastOnDate, calendar: calendar))

            var changed = false

            if updated.clockInMinutes == nil {
                if let existingOut = updated.clockOutMinutes {
                    updated.clockInMinutes = min(firstMins, existingOut)
                } else {
                    updated.clockInMinutes = firstMins
                }
                filledClockIns += 1
                changed = true
            }

            if !isToday, updated.clockOutMinutes == nil {
                if let resolvedIn = updated.clockInMinutes {
                    updated.clockOutMinutes = max(resolvedIn, lastMins)
                } else {
                    updated.clockOutMinutes = lastMins
                }
                filledClockOuts += 1
                changed = true
            }

            if changed {
                previousRecords[key] = existing
                updated.updatedAt = now.timeIntervalSince1970
                ledger.records[key] = updated
                filledDays += 1
            }
        }

        if filledDays > 0 {
            saveNow()
        }

        return AutoFillResult(
            filledDays: filledDays,
            filledClockIns: filledClockIns,
            filledClockOuts: filledClockOuts,
            previousRecords: previousRecords
        )
    }

    /// Restores a snapshot of records captured prior to `autoFillMissingFromScreen` (for one-click Undo).
    public func restoreRecords(_ previousRecords: [String: DailyAttendanceRecord?]) {
        guard !previousRecords.isEmpty else { return }
        for (dateKey, previous) in previousRecords {
            if let previous {
                ledger.records[dateKey] = previous
            } else {
                ledger.records.removeValue(forKey: dateKey)
            }
        }
        saveNow()
    }

    // MARK: - Screen-On Tracking & Backfill Merging

    /// Records a live probe tick (called every ~15s while resident).
    /// - Active ticks extend `screenIntervals`.
    /// - Confirmed inactive ticks (off / locked / screensaver) extend `liveInactiveIntervals` so
    ///   historical OSLog backfills never resurrect confirmed screensaver or lock periods.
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
            if hadPrevious, !prevWasOn, let prevDate {
                let delta = nowTS - prevDate.timeIntervalSince1970
                if delta > 0 && delta <= maxBridgeGap {
                    let inactiveSpan = ScreenOnInterval(start: prevDate.timeIntervalSince1970, end: nowTS)
                    let updatedInactive = Self.normalizeIntervals(
                        ledger.liveInactiveIntervals + [inactiveSpan],
                        mergeGap: Self.intervalMergeGapSeconds,
                        retentionCutoff: nowTS - Double(Self.inactiveRetentionDays) * 86_400
                    )
                    if updatedInactive != ledger.liveInactiveIntervals {
                        ledger.liveInactiveIntervals = updatedInactive
                        screenDirty = true
                    }
                }
            }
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

    /// Accumulates anonymous keyboard key-up deltas into today's counter while cleanly handling:
    /// - Same-day plugin restarts/upgrades (resumes from persisted checkpoint without losing keystrokes)
    /// - Midnight rollover and overnight Mac sleep (attributes post-wake deltas to the new day)
    /// - Same-day Mac reboots (captures keystrokes typed since today's boot)
    /// - Offline cross-day relaunches (resets baseline instead of attributing yesterday's offline typing to today)
    /// Returns the non-negative delta added to today's count.
    @discardableResult
    public func recordKeyboardSample(_ reading: KeyboardCounterReading, at now: Date) -> Int {
        let todayKey = AttendanceTime.dateKey(for: now, calendar: calendar)
        let bootDateKey: String? = reading.bootTimeSeconds > 0
            ? AttendanceTime.dateKey(for: Date(timeIntervalSince1970: TimeInterval(reading.bootTimeSeconds)), calendar: calendar)
            : nil
        let isSameDayBoot = (bootDateKey == todayKey)
        let previous = ledger.keyboardCheckpoint
        let wasInProcess = hasInProcessKeyboardSample
        hasInProcessKeyboardSample = true

        var delta = 0
        if let prev = previous {
            let sameBoot = (reading.bootTimeSeconds == prev.lastBootTime)
            let sameDay = (todayKey == prev.lastDateKey)
            let elapsed = now.timeIntervalSince1970 - prev.lastSampleAt

            if sameBoot {
                if reading.totalKeyUpCount >= prev.lastCounter {
                    let rawDelta = Int(reading.totalKeyUpCount - prev.lastCounter)
                    if sameDay || wasInProcess || (elapsed >= 0 && elapsed <= 180) {
                        delta = rawDelta
                    }
                } else {
                    // WindowServer session counter reset without a kernel reboot (e.g. logout/login).
                    if sameDay || wasInProcess || (elapsed >= 0 && elapsed <= 180) {
                        delta = Int(reading.totalKeyUpCount)
                    }
                }
            } else if isSameDayBoot {
                // Mac rebooted today: counter started at 0 at today's boot.
                delta = Int(reading.totalKeyUpCount)
            }
        } else if isSameDayBoot {
            // First launch ever on a Mac freshly booted today: counter is purely from today.
            delta = Int(reading.totalKeyUpCount)
        }

        if delta < 0 || delta > Self.maxReasonableKeystrokeTickDelta {
            delta = 0
        }

        let nextCheckpoint = KeyboardCounterCheckpoint(
            lastCounter: reading.totalKeyUpCount,
            lastBootTime: reading.bootTimeSeconds,
            lastDateKey: todayKey,
            lastSampleAt: now.timeIntervalSince1970
        )

        let hadTodayEntry = ledger.dailyKeystrokes[todayKey] != nil
        if delta > 0 {
            ledger.dailyKeystrokes[todayKey, default: 0] += delta
            screenDirty = true
        } else if !hadTodayEntry {
            ledger.dailyKeystrokes[todayKey] = 0
            screenDirty = true
        }

        if ledger.keyboardCheckpoint != nextCheckpoint {
            ledger.keyboardCheckpoint = nextCheckpoint
            screenDirty = true
        }

        // Prune keystroke entries older than retention window occasionally when adding a new day.
        if !hadTodayEntry, let cutoffDate = calendar.date(byAdding: .day, value: -Self.retentionDays, to: now) {
            let cutoffKey = AttendanceTime.dateKey(for: cutoffDate, calendar: calendar)
            ledger.dailyKeystrokes = ledger.dailyKeystrokes.filter { $0.key >= cutoffKey }
        }

        return delta
    }

    /// Merges historical screen-on intervals recovered from macOS logs while subtracting
    /// live-confirmed inactive (off / locked / screensaver) spans so they are never resurrected.
    @discardableResult
    public func mergeBackfillIntervals(
        _ incoming: [ScreenOnInterval],
        windowStart: Date? = nil,
        through watermark: Date,
        replaceWindow: Bool = false
    ) -> Bool {
        let previous = ledger.screenIntervals
        let previousVersion = ledger.backfillVersion
        let cutoff = watermark.timeIntervalSince1970 - Double(Self.retentionDays) * 86_400
        let filteredIncoming = Self.subtractIntervals(incoming, removing: ledger.liveInactiveIntervals)

        if replaceWindow, let windowStart {
            let winStartTS = windowStart.timeIntervalSince1970
            let winEndTS = watermark.timeIntervalSince1970
            let preservedOutsideWindow = Self.subtractIntervals(
                ledger.screenIntervals,
                removing: [ScreenOnInterval(start: winStartTS, end: winEndTS)]
            )
            ledger.screenIntervals = Self.normalizeIntervals(
                preservedOutsideWindow + filteredIncoming,
                mergeGap: Self.intervalMergeGapSeconds,
                retentionCutoff: cutoff
            )
        } else if !filteredIncoming.isEmpty {
            ledger.screenIntervals = Self.normalizeIntervals(
                ledger.screenIntervals + filteredIncoming,
                mergeGap: Self.intervalMergeGapSeconds,
                retentionCutoff: cutoff
            )
        }
        ledger.lastBackfillTimestamp = watermark.timeIntervalSince1970
        ledger.backfillVersion = Self.currentBackfillVersion
        let changed = ledger.screenIntervals != previous
        if changed || previousVersion != ledger.backfillVersion {
            saveNow()
        } else {
            screenDirty = true
        }
        return changed
    }

    /// Subtracts `cutouts` from `base` intervals, returning normalized remaining intervals.
    public static func subtractIntervals(
        _ base: [ScreenOnInterval],
        removing cutouts: [ScreenOnInterval]
    ) -> [ScreenOnInterval] {
        let normBase = normalizeIntervals(base, mergeGap: 0)
        let normCut = normalizeIntervals(cutouts, mergeGap: 0)
        guard !normBase.isEmpty, !normCut.isEmpty else { return normBase }

        var result: [ScreenOnInterval] = []
        var cutIdx = 0

        for interval in normBase {
            var cursor = interval.start
            let end = interval.end

            while cutIdx < normCut.count && normCut[cutIdx].end <= cursor {
                cutIdx += 1
            }

            var scan = cutIdx
            while scan < normCut.count && normCut[scan].start < end {
                let cut = normCut[scan]
                if cut.start > cursor {
                    result.append(ScreenOnInterval(start: cursor, end: min(cut.start, end)))
                }
                cursor = max(cursor, cut.end)
                if cursor >= end {
                    break
                }
                scan += 1
            }

            if cursor < end {
                result.append(ScreenOnInterval(start: cursor, end: end))
            }
        }
        return result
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
            liveWorkMinutes: liveMinutes,
            keystrokes: ledger.dailyKeystrokes[dateKey]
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
            liveWorkMinutes: nil,
            keystrokes: ledger.dailyKeystrokes[todayKey]
        )

        var completedDays = 0
        var totalWorkMinutes = 0
        var screenDays = 0
        var totalScreenSeconds: TimeInterval = 0
        var keystrokeDays = 0
        var totalKeystrokes = 0
        var peakDailyKeystrokes: Int?
        var fillableMissingDaysCount = 0
        var chartDays: [DayAttendanceSnapshot] = []
        var listDays: [DayAttendanceSnapshot] = []

        let minAutoFillDateKey = ledger.installedDateKey ?? todayKey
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
                if day <= lastChartDay, key >= minAutoFillDateKey, !calendar.isDateInWeekend(snap.date) {
                    let missingIn = snap.record?.clockInMinutes == nil
                    let missingOut = !snap.isToday && snap.record?.clockOutMinutes == nil
                    if missingIn || missingOut {
                        fillableMissingDaysCount += 1
                    }
                }
            }
            if let keys = snap.keystrokes, keys > 0 {
                keystrokeDays += 1
                totalKeystrokes += keys
                peakDailyKeystrokes = max(peakDailyKeystrokes ?? 0, keys)
            }
            if day <= lastChartDay {
                chartDays.append(snap)
            }
            let hasActivity = (snap.record != nil && !(snap.record?.isEmpty ?? true))
                || snap.screen != nil
                || (snap.keystrokes ?? 0) > 0
            if hasActivity || (isCurrentMonth && snap.isToday) {
                listDays.append(snap)
            }
        }

        listDays.reverse()

        let avgWork: Double? = completedDays > 0 ? Double(totalWorkMinutes) / Double(completedDays) : nil
        let avgScreen: Double? = screenDays > 0 ? totalScreenSeconds / Double(screenDays) : nil
        let avgKeystrokes: Double? = keystrokeDays > 0 ? Double(totalKeystrokes) / Double(keystrokeDays) : nil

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
            keystrokeDays: keystrokeDays,
            totalKeystrokes: totalKeystrokes,
            averageDailyKeystrokes: avgKeystrokes,
            peakDailyKeystrokes: peakDailyKeystrokes,
            fillableMissingDaysCount: fillableMissingDaysCount,
            listDays: listDays,
            chartDays: chartDays
        )
    }
}
