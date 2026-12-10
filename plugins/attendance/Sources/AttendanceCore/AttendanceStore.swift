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
    /// Minimum active screen-on duration (15 min) required before a blank weekday qualifies for one-click auto-fill.
    public static let minAutoFillScreenSeconds: TimeInterval = 15 * 60
    public static let overnightCutoffHour = 5
    public static let maxReasonableKeystrokeTickDelta = 500_000

    public let calendar: Calendar
    private var fileURL: URL?
    private var ledger = AttendanceLedgerFile()
    private var lastLiveSampleAt: Date?
    private var lastLiveSampleWasOn = false
    private var lastLiveSampleSSID: String?
    private var hasInProcessKeyboardSample = false
    private var screenDirty = false
    private var lastScreenSaveAt: Date = .distantPast

    public init(calendar: Calendar = .current) {
        self.calendar = calendar
    }

    public var records: [String: DailyAttendanceRecord] { ledger.records }
    public var screenIntervals: [ScreenOnInterval] { ledger.screenIntervals }
    public var wifiScreenIntervals: [WifiScreenInterval] { ledger.wifiScreenIntervals }
    public var liveInactiveIntervals: [ScreenOnInterval] { ledger.liveInactiveIntervals }
    public var dailyKeystrokes: [String: Int] { ledger.dailyKeystrokes }
    public var installedDateKey: String? { ledger.installedDateKey }
    public var autoFillExcludedDates: Set<String> { ledger.autoFillExcludedDates }
    public var companySSIDs: [String] { ledger.companySSIDs }
    public var isOfficeWifiScoped: Bool { !ledger.companySSIDs.isEmpty }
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
            let retentionCutoff = now.timeIntervalSince1970 - Double(Self.retentionDays) * 86_400
            ledger.companySSIDs = AttendanceWifiSSIDMatcher.parseList(decoded.companySSIDs.joined(separator: "\n"))
            ledger.screenIntervals = Self.normalizeIntervals(
                decoded.screenIntervals,
                mergeGap: Self.intervalMergeGapSeconds,
                retentionCutoff: retentionCutoff
            )
            ledger.wifiScreenIntervals = Self.normalizeWifiIntervals(
                decoded.wifiScreenIntervals,
                mergeGap: Self.intervalMergeGapSeconds,
                retentionCutoff: retentionCutoff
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
            // Never silently destroy a corrupted ledger on the next save.
            // Preserve the unreadable bytes alongside the fresh ledger for manual recovery.
            let stamp = Self.makeCorruptionStamp(now: now)
            let backupURL = fileURL
                .deletingLastPathComponent()
                .appendingPathComponent("attendance.v1.corrupt-\(stamp).json", isDirectory: false)
            var preserved = false
            if !FileManager.default.fileExists(atPath: backupURL.path) {
                preserved = (try? FileManager.default.copyItem(at: fileURL, to: backupURL)) != nil
                if preserved {
                    try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: backupURL.path)
                }
            }
            ledger = AttendanceLedgerFile()
            if preserved {
                return "读取历史考勤数据失败，原文件已备份为 \(backupURL.lastPathComponent)，已初始化空账本：\(error.localizedDescription)"
            }
            return "读取历史考勤数据失败，且无法备份原文件，已初始化空账本：\(error.localizedDescription)"
        }
    }

    private static func makeCorruptionStamp(now: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter.string(from: now)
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
                    ledger.autoFillExcludedDates.remove(yesterdayKey)
                    saveNow()
                    return PunchOutcome(record: yesterdayRec, kind: .overnightClockOut, punchMinutes: overnightMins)
                }
                if let existingOut = yesterdayRec.clockOutMinutes, existingOut >= 24 * 60 {
                    if overnightMins > existingOut {
                        yesterdayRec.clockOutMinutes = overnightMins
                        yesterdayRec.updatedAt = now.timeIntervalSince1970
                        ledger.records[yesterdayKey] = yesterdayRec
                        ledger.autoFillExcludedDates.remove(yesterdayKey)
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
            ledger.autoFillExcludedDates.remove(todayKey)
            saveNow()
            return PunchOutcome(record: rec, kind: .clockedIn, punchMinutes: mins)

        case let (existingIn?, nil):
            if mins > existingIn {
                rec.clockOutMinutes = mins
                rec.updatedAt = now.timeIntervalSince1970
                ledger.records[todayKey] = rec
                ledger.autoFillExcludedDates.remove(todayKey)
                saveNow()
                return PunchOutcome(record: rec, kind: .clockedOut, punchMinutes: mins)
            } else if mins < existingIn {
                rec.clockInMinutes = mins
                rec.clockOutMinutes = existingIn
                rec.updatedAt = now.timeIntervalSince1970
                ledger.records[todayKey] = rec
                ledger.autoFillExcludedDates.remove(todayKey)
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
                ledger.autoFillExcludedDates.remove(todayKey)
                saveNow()
                return PunchOutcome(record: rec, kind: .extendedEarlierIn, punchMinutes: mins)
            } else if mins > existingOut {
                rec.clockInMinutes = existingOut
                rec.clockOutMinutes = mins
                rec.updatedAt = now.timeIntervalSince1970
                ledger.records[todayKey] = rec
                ledger.autoFillExcludedDates.remove(todayKey)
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
                ledger.autoFillExcludedDates.remove(todayKey)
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
        // If an earlier or equal clock-out exists at/before the new clock-in, clear it to avoid an invalid or 0m span.
        if let existingOut = rec.clockOutMinutes, existingOut <= mins {
            rec.clockOutMinutes = nil
        }
        rec.updatedAt = now.timeIntervalSince1970
        ledger.records[key] = rec
        ledger.autoFillExcludedDates.remove(key)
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
                ledger.autoFillExcludedDates.remove(yesterdayKey)
                saveNow()
                return yesterdayRec
            }
        }

        var rec = ledger.records[todayKey] ?? DailyAttendanceRecord(date: todayKey, updatedAt: now.timeIntervalSince1970)
        if let existingIn = rec.clockInMinutes, mins <= existingIn {
            // Never fabricate a 0-minute or negative shift.
            return rec
        }
        rec.clockOutMinutes = mins
        rec.updatedAt = now.timeIntervalSince1970
        ledger.records[todayKey] = rec
        ledger.autoFillExcludedDates.remove(todayKey)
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
        let todayKey = AttendanceTime.dateKey(for: now, calendar: calendar)

        if clearRecord {
            ledger.records.removeValue(forKey: dateKey)
            ledger.autoFillExcludedDates.insert(dateKey)
            saveNow()
            return .success(nil)
        }

        if dateKey > todayKey {
            return .failure(.futureDate(dateKey))
        }

        var clockInMinutes: Int?
        var clockOutMinutes: Int?

        if useScreenTimes {
            // Prefer office-scoped screen summary; for single-day manual edits on WFH days when office
            // screen data is absent, fall back to all-location local screen summary if available.
            let screen = dailyScreenSummary(for: dateKey, now: now)
                ?? (isOfficeWifiScoped ? dailyScreenSummary(for: dateKey, intervals: ledger.screenIntervals, now: now) : nil)
            guard let screen, screen.totalSeconds > 0 else {
                return .failure(.noScreenDataAvailable)
            }
            let firstMins = AttendanceTime.minutesOfDay(for: screen.firstOnDate, calendar: calendar)
            clockInMinutes = firstMins
            if dateKey == todayKey {
                // Consistent with one-click auto-fill: recover today's morning clock-in without closing clock-out.
                if let existingOut = ledger.records[dateKey]?.clockOutMinutes, existingOut > firstMins {
                    clockOutMinutes = existingOut
                } else {
                    clockOutMinutes = nil
                }
            } else {
                let lastMins = AttendanceTime.minutesOfDay(for: screen.lastOnDate, calendar: calendar)
                clockOutMinutes = lastMins > firstMins ? lastMins : nil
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
            ledger.autoFillExcludedDates.insert(dateKey)
            saveNow()
            return .success(nil)
        }

        if let inMins = clockInMinutes, let outMins = clockOutMinutes, outMins <= inMins {
            return .failure(.clockOutBeforeClockIn)
        }

        let updated = DailyAttendanceRecord(
            date: dateKey,
            clockInMinutes: clockInMinutes,
            clockOutMinutes: clockOutMinutes,
            updatedAt: now.timeIntervalSince1970
        )
        ledger.records[dateKey] = updated
        ledger.autoFillExcludedDates.remove(dateKey)
        saveNow()
        return .success(updated)
    }

    /// Evaluates whether a weekday qualifies for screen-time auto-fill and computes the proposed record.
    /// Shared by both `autoFillMissingFromScreen` and `monthlySummary.fillableMissingDaysCount` so counts never drift.
    private func proposedAutoFillRecord(
        dateKey: String,
        dayDate: Date,
        screen: DailyScreenSummary?,
        isToday: Bool,
        activeOvernightDateKey: String?,
        minAllowedDateKey: String,
        now: Date
    ) -> (updated: DailyAttendanceRecord, addedClockIn: Bool, addedClockOut: Bool)? {
        guard dateKey >= minAllowedDateKey,
              !ledger.autoFillExcludedDates.contains(dateKey),
              !calendar.isDateInWeekend(dayDate),
              let screen,
              screen.totalSeconds >= Self.minAutoFillScreenSeconds,
              screen.hasFreshStartOnDay else {
            return nil
        }

        let existing = ledger.records[dateKey]
        var updated = existing ?? DailyAttendanceRecord(date: dateKey, updatedAt: now.timeIntervalSince1970)
        let firstMins = AttendanceTime.minutesOfDay(for: screen.firstOnDate, calendar: calendar)
        let lastMins = AttendanceTime.minutesOfDay(for: screen.lastOnDate, calendar: calendar)

        var addedClockIn = false
        var addedClockOut = false

        if updated.clockInMinutes == nil {
            if let existingOut = updated.clockOutMinutes {
                if firstMins < existingOut {
                    updated.clockInMinutes = firstMins
                    addedClockIn = true
                }
            } else {
                updated.clockInMinutes = firstMins
                addedClockIn = true
            }
        }

        let isStillActiveDay = isToday || (dateKey == activeOvernightDateKey)
        if !isStillActiveDay, updated.clockOutMinutes == nil {
            if let resolvedIn = updated.clockInMinutes {
                if lastMins > resolvedIn {
                    updated.clockOutMinutes = lastMins
                    addedClockOut = true
                }
            } else if lastMins > firstMins {
                updated.clockOutMinutes = lastMins
                addedClockOut = true
            }
        }

        guard addedClockIn || addedClockOut else { return nil }
        updated.updatedAt = now.timeIntervalSince1970
        return (updated, addedClockIn, addedClockOut)
    }

    /// One-click auto-fill: populates ONLY blank attendance times on **weekdays (Mon–Fri)** in `month`
    /// starting from the plugin installation date (`installedDateKey`, inclusive) using each day's
    /// first and last active screen-on times.
    /// - Dates strictly before `installedDateKey`, user-cleared days, and weekends are strictly excluded.
    /// - Requires at least 15 minutes of active screen-on starting fresh on that day (prevents brief unlocks or overnight tails from skewing averages).
    /// - Existing manual clock-in or clock-out records are strictly preserved and never overwritten.
    /// - For today (or an active pre-05:00 overnight shift): fills missing clock-in only without prematurely closing clock-out.
    public func autoFillMissingFromScreen(in month: YearMonth, now: Date) -> AutoFillResult {
        let currentMonth = YearMonth(date: now, calendar: calendar)
        guard month <= currentMonth else {
            return AutoFillResult(filledDays: 0, filledClockIns: 0, filledClockOuts: 0, previousRecords: [:])
        }

        let todayKey = AttendanceTime.dateKey(for: now, calendar: calendar)
        let minAllowedDateKey = ledger.installedDateKey ?? todayKey
        let activeOvernightKey = activeOvernightShift(at: now)?.dateKey
        let effectiveIntervals = effectiveAttendanceScreenIntervals()
        let lastDay = (month == currentMonth)
            ? calendar.component(.day, from: now)
            : month.dayCount(calendar: calendar)

        var filledDays = 0
        var filledClockIns = 0
        var filledClockOuts = 0
        var previousRecords: [String: DailyAttendanceRecord?] = [:]

        for day in 1...lastDay {
            let key = AttendanceTime.dateKey(year: month.year, month: month.month, day: day)
            guard let dayDate = AttendanceTime.parseDateKey(key, calendar: calendar) else { continue }
            let screen = dailyScreenSummary(for: key, intervals: effectiveIntervals, now: now)
            guard let proposal = proposedAutoFillRecord(
                dateKey: key,
                dayDate: dayDate,
                screen: screen,
                isToday: key == todayKey,
                activeOvernightDateKey: activeOvernightKey,
                minAllowedDateKey: minAllowedDateKey,
                now: now
            ) else {
                continue
            }

            previousRecords[key] = ledger.records[key]
            ledger.records[key] = proposal.updated
            if proposal.addedClockIn { filledClockIns += 1 }
            if proposal.addedClockOut { filledClockOuts += 1 }
            filledDays += 1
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

    // MARK: - Company Wi-Fi Allowlist Management

    /// Adds a single SSID to the locked company Wi-Fi allowlist (case-insensitive deduplication).
    @discardableResult
    public func addCompanySSID(_ raw: String) -> (ssid: String, alreadyPresent: Bool)? {
        guard let clean = AttendanceWifiSSIDMatcher.normalize(raw) else { return nil }
        if AttendanceWifiSSIDMatcher.contains(ssid: clean, in: ledger.companySSIDs) {
            return (clean, true)
        }
        ledger.companySSIDs.append(clean)
        saveNow()
        return (clean, false)
    }

    /// Removes a single SSID from the locked company Wi-Fi allowlist (case-insensitive).
    @discardableResult
    public func removeCompanySSID(_ raw: String) -> Bool {
        guard let clean = AttendanceWifiSSIDMatcher.normalize(raw) else { return false }
        let target = clean.lowercased()
        let before = ledger.companySSIDs.count
        ledger.companySSIDs.removeAll { AttendanceWifiSSIDMatcher.normalize($0)?.lowercased() == target }
        guard ledger.companySSIDs.count != before else { return false }
        saveNow()
        return true
    }

    /// Updates the locked company Wi-Fi allowlist from the management form.
    @discardableResult
    public func updateCompanySSIDs(
        rawText: String,
        addCurrentSSID: Bool,
        pickSavedSSID: String,
        clearAll: Bool,
        currentSSID: String?
    ) -> [String] {
        if clearAll {
            ledger.companySSIDs = []
            saveNow()
            return []
        }

        var next = AttendanceWifiSSIDMatcher.parseList(rawText)
        if addCurrentSSID,
           let current = AttendanceWifiSSIDMatcher.normalize(currentSSID),
           !AttendanceWifiSSIDMatcher.contains(ssid: current, in: next) {
            next.append(current)
        }
        let trimmedPick = pickSavedSSID.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedPick.isEmpty,
           trimmedPick != "__none__",
           let picked = AttendanceWifiSSIDMatcher.normalize(trimmedPick),
           !AttendanceWifiSSIDMatcher.contains(ssid: picked, in: next) {
            next.append(picked)
        }
        ledger.companySSIDs = next
        saveNow()
        return next
    }

    // MARK: - Screen-On Tracking & Backfill Merging

    /// Records a live probe tick (called every ~15s while resident, plus immediately on Wi-Fi transitions).
    /// - Active ticks extend `screenIntervals` (all-location screen-on) and, when `wifiSSID` is known,
    ///   separately extend `wifiScreenIntervals` tagged with that exact SSID without ever bridging across different SSIDs.
    /// - Confirmed inactive ticks (off / locked / screensaver) extend `liveInactiveIntervals` so
    ///   historical OSLog backfills never resurrect confirmed screensaver or lock periods.
    /// Returns `true` if active screen-on state or active Wi-Fi SSID transitioned.
    @discardableResult
    public func recordLiveScreenSample(
        isScreenOn: Bool,
        wifiSSID: String? = nil,
        at now: Date,
        maxBridgeGap: TimeInterval = 75
    ) -> Bool {
        let nowTS = now.timeIntervalSince1970
        let prevDate = lastLiveSampleAt
        let prevWasOn = lastLiveSampleWasOn
        let prevSSID = lastLiveSampleSSID
        let normalizedSSID = isScreenOn ? AttendanceWifiSSIDMatcher.normalize(wifiSSID) : nil
        let hadPrevious = (prevDate != nil)
        let stateTransitioned = !hadPrevious || (prevWasOn != isScreenOn)
        let ssidTransitioned = isScreenOn && (prevSSID?.lowercased() != normalizedSSID?.lowercased())
        lastLiveSampleAt = now
        lastLiveSampleWasOn = isScreenOn
        lastLiveSampleSSID = normalizedSSID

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

        let retentionCutoff = nowTS - Double(Self.retentionDays) * 86_400
        let added = ScreenOnInterval(start: startTS, end: nowTS)
        var next = ledger.screenIntervals
        if let last = next.last,
           added.start <= last.end + Self.intervalMergeGapSeconds,
           added.end >= last.start - Self.intervalMergeGapSeconds {
            next[next.count - 1] = ScreenOnInterval(start: min(last.start, added.start), end: max(last.end, added.end))
        } else {
            next.append(added)
            next = Self.normalizeIntervals(
                next,
                mergeGap: Self.intervalMergeGapSeconds,
                retentionCutoff: retentionCutoff
            )
        }
        if next != ledger.screenIntervals {
            ledger.screenIntervals = next
            screenDirty = true
        }

        // Independently record SSID-tagged screen-on intervals for office Wi-Fi scoping.
        // Strictly never bridge across different SSIDs or unknown/disconnected states.
        if let ssid = normalizedSSID {
            let wifiStartTS: TimeInterval
            if prevWasOn,
               let prevDate,
               prevSSID?.lowercased() == ssid.lowercased() {
                let delta = nowTS - prevDate.timeIntervalSince1970
                wifiStartTS = (delta >= 0 && delta <= maxBridgeGap) ? prevDate.timeIntervalSince1970 : nowTS
            } else {
                wifiStartTS = nowTS
            }

            let addedWifi = WifiScreenInterval(start: wifiStartTS, end: nowTS, ssid: ssid)
            var nextWifi = ledger.wifiScreenIntervals
            if let last = nextWifi.last,
               last.ssid.lowercased() == ssid.lowercased(),
               addedWifi.start <= last.end + Self.intervalMergeGapSeconds,
               addedWifi.end >= last.start - Self.intervalMergeGapSeconds {
                nextWifi[nextWifi.count - 1] = WifiScreenInterval(
                    start: min(last.start, addedWifi.start),
                    end: max(last.end, addedWifi.end),
                    ssid: last.ssid
                )
            } else {
                nextWifi.append(addedWifi)
                nextWifi = Self.normalizeWifiIntervals(
                    nextWifi,
                    mergeGap: Self.intervalMergeGapSeconds,
                    retentionCutoff: retentionCutoff
                )
            }
            if nextWifi != ledger.wifiScreenIntervals {
                ledger.wifiScreenIntervals = nextWifi
                screenDirty = true
            }
        }

        return stateTransitioned || ssidTransitioned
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

    /// Incremental history can only add active time outside confirmed inactive spans. If their union
    /// already covers the complete query (including its overlap), every possible archive result is a no-op.
    func completeCoveredIncrement(since: Date, through now: Date) -> Bool {
        let start = since.timeIntervalSince1970, end = now.timeIntervalSince1970
        guard !needsBackfillUpgrade, let mark = lastBackfillTimestamp, mark <= end, start < end,
              Self.covers(start: start, end: end, active: ledger.screenIntervals, inactive: ledger.liveInactiveIntervals)
        else { return false }
        // A nonempty archive merge can also trim expired history. If that side effect is possible,
        // let the original merge decide whether to trim it.
        if let oldest = ledger.screenIntervals.first,
           oldest.end < end - Double(Self.retentionDays) * 86_400 { return false }
        _ = mergeBackfillIntervals([], through: now)
        return true
    }

    static func covers(start: TimeInterval, end: TimeInterval,
                       active: [ScreenOnInterval], inactive: [ScreenOnInterval]) -> Bool {
        // Both arrays are normalized and ordered. Walk only the tails overlapping the recent window.
        var a = active.count, i = inactive.count, cursor = end
        while cursor > start {
            while a > 0 && active[a - 1].start >= cursor { a -= 1 }
            while i > 0 && inactive[i - 1].start >= cursor { i -= 1 }
            var next = cursor
            if a > 0, active[a - 1].end >= cursor { next = min(next, active[a - 1].start) }
            if i > 0, inactive[i - 1].end >= cursor { next = min(next, inactive[i - 1].start) }
            guard next < cursor else { return false }
            cursor = next
        }
        return true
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

    public static func normalizeWifiIntervals(
        _ raw: [WifiScreenInterval],
        mergeGap: TimeInterval = intervalMergeGapSeconds,
        retentionCutoff: TimeInterval = -.infinity
    ) -> [WifiScreenInterval] {
        var groupedByLowerSSID: [String: (displaySSID: String, intervals: [ScreenOnInterval])] = [:]
        for item in raw {
            guard item.start.isFinite,
                  item.end.isFinite,
                  item.end >= retentionCutoff,
                  let cleanSSID = AttendanceWifiSSIDMatcher.normalize(item.ssid) else {
                continue
            }
            let key = cleanSSID.lowercased()
            var entry = groupedByLowerSSID[key] ?? (cleanSSID, [])
            entry.intervals.append(ScreenOnInterval(start: item.start, end: item.end))
            groupedByLowerSSID[key] = entry
        }

        var result: [WifiScreenInterval] = []
        for (_, entry) in groupedByLowerSSID {
            let normalized = normalizeIntervals(entry.intervals, mergeGap: mergeGap, retentionCutoff: retentionCutoff)
            for span in normalized {
                result.append(WifiScreenInterval(start: span.start, end: span.end, ssid: entry.displaySSID))
            }
        }
        result.sort { lhs, rhs in
            if lhs.start != rhs.start { return lhs.start < rhs.start }
            if lhs.end != rhs.end { return lhs.end < rhs.end }
            return lhs.ssid.lowercased() < rhs.ssid.lowercased()
        }
        return result
    }

    /// Returns the effective screen-on intervals used for attendance display and one-click auto-fill:
    /// - When `companySSIDs` is empty (default): all-location `screenIntervals` (live + OSLog/pmset backfill).
    /// - When `companySSIDs` is non-empty: ONLY live `wifiScreenIntervals` matching the locked company SSIDs
    ///   (strictly excluding home Wi-Fi sessions and Wi-Fi-blind OSLog/pmset backfills).
    public func effectiveAttendanceScreenIntervals() -> [ScreenOnInterval] {
        guard !ledger.companySSIDs.isEmpty else {
            return ledger.screenIntervals
        }
        let matched = ledger.wifiScreenIntervals.compactMap { item -> ScreenOnInterval? in
            AttendanceWifiSSIDMatcher.contains(ssid: item.ssid, in: ledger.companySSIDs)
                ? item.asScreenInterval
                : nil
        }
        return Self.normalizeIntervals(matched, mergeGap: Self.intervalMergeGapSeconds)
    }

    // MARK: - Daily & Monthly Aggregation

    public func dailyScreenSummary(for dateKey: String, now: Date) -> DailyScreenSummary? {
        dailyScreenSummary(for: dateKey, intervals: effectiveAttendanceScreenIntervals(), now: now)
    }

    private func dailyScreenSummary(
        for dateKey: String,
        intervals: [ScreenOnInterval],
        now: Date
    ) -> DailyScreenSummary? {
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
        for interval in intervals {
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

        let isCurrentlyMatchedWifi: Bool = {
            guard isOfficeWifiScoped else { return true }
            guard let liveSSID = lastLiveSampleSSID else { return false }
            return AttendanceWifiSSIDMatcher.contains(ssid: liveSSID, in: ledger.companySSIDs)
        }()
        let currentlyOn = isToday && lastLiveSampleWasOn && isCurrentlyMatchedWifi
            && (now.timeIntervalSince1970 - (segments.last?.end ?? 0)) <= 90

        return DailyScreenSummary(
            date: dateKey,
            totalSeconds: totalSeconds,
            firstOnDate: Date(timeIntervalSince1970: firstTS),
            lastOnDate: Date(timeIntervalSince1970: max(firstTS, lastTS)),
            isCurrentlyOn: currentlyOn,
            hasFreshStartOnDay: !freshPool.isEmpty
        )
    }

    /// Returns yesterday's active overnight shift during the pre-05:00 grace window when today has no punches yet.
    public func activeOvernightShift(at now: Date) -> OvernightShiftSnapshot? {
        let todayKey = AttendanceTime.dateKey(for: now, calendar: calendar)
        let mins = AttendanceTime.minutesOfDay(for: now, calendar: calendar)
        guard mins < Self.overnightCutoffHour * 60 else { return nil }
        let todayRec = ledger.records[todayKey]
        guard todayRec == nil || todayRec?.isEmpty == true,
              let yesterdayDate = calendar.date(byAdding: .day, value: -1, to: now) else {
            return nil
        }
        let yesterdayKey = AttendanceTime.dateKey(for: yesterdayDate, calendar: calendar)
        guard let yesterdayRec = ledger.records[yesterdayKey],
              let clockIn = yesterdayRec.clockInMinutes else {
            return nil
        }
        let isOpenOrOvernight = yesterdayRec.clockOutMinutes == nil || (yesterdayRec.clockOutMinutes ?? 0) >= 24 * 60
        guard isOpenOrOvernight else { return nil }
        let liveMinutes = max(0, (24 * 60 + mins) - clockIn)
        return OvernightShiftSnapshot(
            dateKey: yesterdayKey,
            record: yesterdayRec,
            liveWorkMinutes: liveMinutes
        )
    }

    /// True whenever either today's workday or yesterday's pre-05:00 overnight shift is actively tracking live duration.
    public func hasActiveLiveShift(at now: Date) -> Bool {
        let todayKey = AttendanceTime.dateKey(for: now, calendar: calendar)
        if ledger.records[todayKey]?.clockInMinutes != nil {
            return true
        }
        return activeOvernightShift(at: now) != nil
    }

    public func daySnapshot(for dateKey: String, now: Date) -> DayAttendanceSnapshot? {
        daySnapshot(for: dateKey, intervals: effectiveAttendanceScreenIntervals(), now: now)
    }

    private func daySnapshot(
        for dateKey: String,
        intervals: [ScreenOnInterval],
        now: Date
    ) -> DayAttendanceSnapshot? {
        guard let date = AttendanceTime.parseDateKey(dateKey, calendar: calendar) else { return nil }
        let todayKey = AttendanceTime.dateKey(for: now, calendar: calendar)
        let isToday = (dateKey == todayKey)
        let record = ledger.records[dateKey]
        let screen = dailyScreenSummary(for: dateKey, intervals: intervals, now: now)
        let fallbackScreen: DailyScreenSummary?
        if isOfficeWifiScoped && (screen == nil || (screen?.totalSeconds ?? 0) <= 0) {
            let local = dailyScreenSummary(for: dateKey, intervals: ledger.screenIntervals, now: now)
            fallbackScreen = (local?.totalSeconds ?? 0) > 0 ? local : nil
        } else {
            fallbackScreen = nil
        }
        let liveMinutes: Int?
        if isToday, let clockIn = record?.clockInMinutes {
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
            fallbackScreen: fallbackScreen,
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

        let effectiveIntervals = effectiveAttendanceScreenIntervals()
        let todaySnapshot = daySnapshot(for: todayKey, intervals: effectiveIntervals, now: now) ?? DayAttendanceSnapshot(
            dateKey: todayKey,
            date: calendar.startOfDay(for: now),
            isToday: true,
            record: nil,
            screen: nil,
            liveWorkMinutes: nil,
            keystrokes: ledger.dailyKeystrokes[todayKey]
        )
        let activeOvernight = activeOvernightShift(at: now)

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
            guard let snap = daySnapshot(for: key, intervals: effectiveIntervals, now: now) else { continue }
            if let work = snap.completedWorkMinutes {
                completedDays += 1
                totalWorkMinutes += work
            }
            if let screen = snap.screen, screen.totalSeconds > 0 {
                screenDays += 1
                totalScreenSeconds += screen.totalSeconds
                if day <= lastChartDay,
                   proposedAutoFillRecord(
                       dateKey: key,
                       dayDate: snap.date,
                       screen: screen,
                       isToday: snap.isToday,
                       activeOvernightDateKey: activeOvernight?.dateKey,
                       minAllowedDateKey: minAutoFillDateKey,
                       now: now
                   ) != nil {
                    fillableMissingDaysCount += 1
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
            activeOvernight: activeOvernight,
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
            isOfficeWifiScoped: isOfficeWifiScoped,
            fillableMissingDaysCount: fillableMissingDaysCount,
            listDays: listDays,
            chartDays: chartDays
        )
    }
}
