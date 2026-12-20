import Foundation

/// Persistent attendance and screen-on interval store.
/// All date math honors the injected `Calendar` so unit tests stay deterministic across timezones.
public final class AttendanceStore {
    public static let ledgerFilename = "attendance.v1.json"
    public static let currentBackfillVersion = 2
    public static let currentWeekendCleanupVersion = 1
    public static let currentPreInstallCleanupVersion = 1
    public static let currentWifiScheduleMigrationVersion = 1
    public static let maxPersistedWifiLogs = 30
    public static let wifiFiredRetentionSeconds: TimeInterval = 7 * 86_400
    public static let wifiWarnedRetentionSeconds: TimeInterval = 3 * 86_400
    public static let wifiRecoveryRetentionSeconds: TimeInterval = 48 * 3600
    public static let retentionDays = 400
    public static let inactiveRetentionDays = 40
    public static let historicalArchiveAgeDays = 45
    public static let historicalCompactionThreshold = 1_000
    public static let intervalMergeGapSeconds: TimeInterval = 45
    public static let noiseSegmentThresholdSeconds: TimeInterval = 30
    /// Minimum active screen-on duration (15 min) required before a blank weekday qualifies for one-click auto-fill.
    public static let minAutoFillScreenSeconds: TimeInterval = 15 * 60
    public static let overnightCutoffHour = 5
    public static let maxReasonableKeystrokeTickDelta = 500_000

    public let calendar: Calendar
    private var fileURL: URL?
    private var writesBlocked = false
    private var wifiRecoveryBlocked = false
    private var pendingWifiKeys = [String: Date]()
    private var pendingWifiURL: URL? {
        fileURL?.deletingLastPathComponent().appendingPathComponent("wifi-pending.v1.json")
    }
    private var ledger = AttendanceLedgerFile()
    private var lastLiveSampleAt: Date?
    private var lastLiveSampleWasOn = false
    private var lastLiveSampleSSID: String?
    private var lastKeyboardSampleAt: TimeInterval?
    var countsKeys: Bool { ledger.keyboardCountingEnabled }
    var hasCounted: Bool { ledger.approvedCounting == true || countsKeys || !ledger.dailyKeystrokes.isEmpty }
    var hasScheduled: Bool { ledger.approvedSchedule ?? !ledger.wifiSchedule.rules.isEmpty }
    var firstCalendarKey: String? {
        [ledger.installedDateKey,ledger.records.keys.min(),ledger.dailyKeystrokes.keys.min()].compactMap({$0}).min()
    }

    /// With no confirmed network, an older broad rule stays paused. Its times remain editable.
    func restrictUnboundRules() {
        let hasOffice = !effectiveScheduleAllowedSSIDs.isEmpty
        var changed = false
        for i in ledger.wifiSchedule.rules.indices {
            let rule = ledger.wifiSchedule.rules[i]
            guard rule.enabled, !rule.isOnOnly, rule.networkName == nil, !hasOffice else { continue }
            ledger.wifiSchedule.rules[i].enabled = false
            changed = true
        }
        if changed { _ = saveNow() }
    }


    @discardableResult
    func setKeyCounting(_ enabled: Bool) -> Bool {
        guard enabled != countsKeys else { return true }
        let previous = ledger
        ledger.approvedCounting = true
        ledger.keyboardCountingEnabled = enabled
        ledger.needsKeyboardBaseline = true
        ledger.keyboardCheckpoint = nil
        let saved = saveNow()
        // Never start on a failed opt-in. A requested stop takes effect immediately
        // even if the preference has to be flushed again later.
        if !saved && enabled { ledger = previous; return false }
        if !saved { screenDirty = true }
        lastKeyboardSampleAt = nil
        hasInProcessKeyboardSample = false
        return saved
    }

    func hours(on date: String) -> [Int?] {
        guard let measured = ledger.measuredHours, measured.dateKey == date else {
            return Array(repeating: nil, count: 24)
        }
        return measured.counts
    }

    func hasCompleteHours(on date: String) -> Bool {
        guard let measured = ledger.measuredHours, measured.dateKey == date,
              let total = ledger.dailyKeystrokes[date], total > 0 else { return false }
        return measured.counts.compactMap { $0 }.reduce(0,+) == total
    }
    private var hasInProcessKeyboardSample = false
    private var screenDirty = false
    private var lastScreenSaveAt: Date = .distantPast
    private var batchSaveDepth = 0
    private var pendingBatchSave = false
    public private(set) var diskWriteCount = 0
    private var intervalsRevision: UInt64 = 0
    private var viewDataRevision: UInt64 = 0
    private var cachedEffectiveIntervals: (revision: UInt64, intervals: [ScreenOnInterval])?
    private struct MonthlyCacheKey: Equatable {
        let month: YearMonth
        let todayKey: String
        let minuteBucket: Int64
        let includeFallback: Bool
        let intervalsRev: UInt64
        let viewRev: UInt64
    }
    private var cachedMonthlySummary: (key: MonthlyCacheKey, value: MonthlyAttendanceSummary)?
    private struct TrendCacheKey: Equatable {
        let count: Int
        let todayKey: String
        let minuteBucket: Int64
        let intervalsRev: UInt64
        let viewRev: UInt64
    }
    private var cachedTrendDays: (key: TrendCacheKey, value: [TrendDayPoint])?
    private struct HeatmapCacheKey: Equatable {
        let weeks: Int
        let todayKey: String
        let minuteBucket: Int64
        let intervalsRev: UInt64
        let viewRev: UInt64
    }
    private var cachedHeatmap: (key: HeatmapCacheKey, value: [HeatmapDayCell])?
    /// In-memory spans continuously observed by this live process (adjacent ticks <= `maxBridgeGap`).
    /// Prevents 15s on->off state transitions from breaking `completeCoveredIncrement` and triggering needless archive scans.
    private var liveMonitoredSpans: [ScreenOnInterval] = []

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
    public var workdays: [Int] { ledger.workdays }
    public var wifiSchedule: WifiScheduleState { ledger.wifiSchedule }
    public var effectiveScheduleAllowedSSIDs: [String] {
        WifiScheduleEngine.effectiveAllowedSSIDs(state: ledger.wifiSchedule, companySSIDs: ledger.companySSIDs)
    }
    public var lastBackfillTimestamp: TimeInterval? { ledger.lastBackfillTimestamp }
    public var needsBackfillUpgrade: Bool { ledger.backfillVersion < Self.currentBackfillVersion }
    public var chartMetric: AttendanceChartMetric { ledger.chartMetric ?? .workHours }
    public var chartRange: AttendanceChartRange { ledger.chartRange ?? .month }
    public var isDirty: Bool { screenDirty }
    public var archivedDailyScreenCount: Int { ledger.archivedDailyScreen.count }

    public func isWorkday(_ date: Date) -> Bool {
        ScheduleWeekdays.isWorkday(date, workdays: ledger.workdays, calendar: calendar)
    }

    public func scheduleSnapshot(
        hardware: AttendanceWifiStatus,
        now: Date = .now,
        locale: AttendanceLocale = .zhHans
    ) -> WifiScheduleSnapshot {
        WifiScheduleEngine.buildSnapshot(
            state: ledger.wifiSchedule,
            workdays: ledger.workdays,
            companySSIDs: ledger.companySSIDs,
            hardware: hardware,
            now: now,
            locale: locale,
            calendar: calendar
        )
    }

    private func invalidateIntervalCache() {
        intervalsRevision &+= 1
        cachedEffectiveIntervals = nil
        invalidateViewCaches()
    }

    private func invalidateViewCaches() {
        viewDataRevision &+= 1
        cachedMonthlySummary = nil
        cachedTrendDays = nil
        cachedHeatmap = nil
    }

    /// Coalesces multiple consecutive mutations (e.g. a Wi-Fi schedule execution tick)
    /// into a single atomic `attendance.v1.json` disk write.
    public func beginBatch() {
        batchSaveDepth += 1
    }

    public func endBatch() {
        guard batchSaveDepth > 0 else { return }
        batchSaveDepth -= 1
        if batchSaveDepth == 0 && pendingBatchSave {
            pendingBatchSave = false
            saveNow()
        }
    }

    public func performBatch<T>(_ body: () -> T) -> T {
        beginBatch()
        defer { endBatch() }
        return body()
    }

    public func setChartMetric(_ metric: AttendanceChartMetric) {
        guard chartMetric != metric else { return }
        ledger.chartMetric = metric
        saveNow()
    }

    public func setChartRange(_ range: AttendanceChartRange) {
        guard chartRange != range else { return }
        ledger.chartRange = range
        saveNow()
    }

    /// Configures persistence under the host-assigned plugin `dataDirectory` and loads existing data.
    @discardableResult
    public func configure(dataDirectory: String?, now: Date = .now) -> String? {
        pendingWifiKeys.removeAll()
        writesBlocked = false
        wifiRecoveryBlocked = false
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
        if writesBlocked { return notes.first }
        if let pendingWifiURL, FileManager.default.fileExists(atPath: pendingWifiURL.path) {
            do {
                let keys = try JSONDecoder().decode([String: Date].self, from: Data(contentsOf: pendingWifiURL))
                pendingWifiKeys = keys
                ledger.wifiSchedule.firedEventKeys.merge(keys, uniquingKeysWith: max)
                pruneExpiredWifiRuntimeState(now: now)
                if !saveNow() { screenDirty = true }
            } catch {
                // A partially recorded switch must not be replayed.
                // Keep the original journal and the user's plan untouched. Attendance still works.
                wifiRecoveryBlocked = true
                notes.append("无法确认上次 Wi-Fi 计划的执行状态。")
            }
        }
        ensureInstalledDateInitialized(now: now)
        if let preInstallNote = runPreInstallCleanupIfNeeded() {
            notes.append(preInstallNote)
        }
        if let migrationNote = migrateLegacyWifiScheduleIfNeeded(dirURL: dirURL, now: now) {
            notes.append(migrationNote)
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

    /// One-time lossless read-only migration from legacy `com.aibro.plugin.wifi-schedule/schedule.json`.
    /// Never modifies or deletes the legacy file; safe to re-launch idempotently.
    private func migrateLegacyWifiScheduleIfNeeded(dirURL: URL, now: Date) -> String? {
        guard ledger.migratedWifiScheduleVersion < Self.currentWifiScheduleMigrationVersion else {
            return nil
        }

        let parentDir = dirURL.deletingLastPathComponent()
        let candidates = [
            dirURL.appendingPathComponent("schedule.json", isDirectory: false),
            parentDir.appendingPathComponent("com.aibro.plugin.wifi-schedule", isDirectory: true)
                .appendingPathComponent("schedule.json", isDirectory: false),
            parentDir.appendingPathComponent("wifi-schedule", isDirectory: true)
                .appendingPathComponent("schedule.json", isDirectory: false),
        ]

        guard let sourceURL = candidates.first(where: { FileManager.default.fileExists(atPath: $0.path) }) else {
            ledger.migratedWifiScheduleVersion = Self.currentWifiScheduleMigrationVersion
            saveNow()
            return nil
        }

        do {
            let data = try Data(contentsOf: sourceURL)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let legacy = try decoder.decode(LegacyWifiScheduleFile.self, from: data)

            let before = ledger
            let hadExistingCompanySSIDs = !ledger.companySSIDs.isEmpty
            var importedRuleCount = 0
            var existingRuleIDs = Set(ledger.wifiSchedule.rules.map(\.id))
            for rule in legacy.rules where existingRuleIDs.insert(rule.id).inserted {
                ledger.wifiSchedule.rules.append(rule)
                importedRuleCount += 1
            }

            var adoptedCustomWorkdays = false
            if ledger.workdays == ScheduleWeekdays.defaultWorkdays,
               !legacy.workdays.isEmpty,
               legacy.workdays != ScheduleWeekdays.defaultWorkdays {
                ledger.workdays = legacy.workdays
                adoptedCustomWorkdays = true
            }

            var importedSSIDCount = 0
            for ssid in legacy.allowedSSIDs {
                if !AttendanceWifiSSIDMatcher.contains(ssid: ssid, in: ledger.companySSIDs) {
                    ledger.companySSIDs.append(ssid)
                    importedSSIDCount += 1
                }
            }
            if importedSSIDCount > 0 {
                invalidateIntervalCache()
            }

            // Preserve prior behavior when user already had company Wi-Fi locked for attendance,
            // while their legacy Wi-Fi schedule intentionally ran on all networks (empty allowedSSIDs).
            if !legacy.rules.isEmpty && legacy.allowedSSIDs.isEmpty && hadExistingCompanySSIDs {
                ledger.wifiSchedule.respectCompanySSIDs = false
            }

            ledger.wifiSchedule.globalPaused = ledger.wifiSchedule.globalPaused || legacy.globalPaused
            if ledger.wifiSchedule.skippedDateKey == nil {
                ledger.wifiSchedule.skippedDateKey = legacy.skippedDateKey
            }
            if ledger.wifiSchedule.snooze == nil {
                ledger.wifiSchedule.snooze = legacy.snooze
            }
            for (k, v) in legacy.firedEventKeys where ledger.wifiSchedule.firedEventKeys[k] == nil {
                ledger.wifiSchedule.firedEventKeys[k] = v
            }
            for (k, v) in legacy.warnedEventKeys where ledger.wifiSchedule.warnedEventKeys[k] == nil {
                ledger.wifiSchedule.warnedEventKeys[k] = v
            }
            for (k, v) in legacy.pendingAllowedWifiRecoveryKeys where ledger.wifiSchedule.pendingAllowedWifiRecoveryKeys[k] == nil {
                ledger.wifiSchedule.pendingAllowedWifiRecoveryKeys[k] = v
            }
            if ledger.wifiSchedule.pendingAllowedWifiDisconnectAt == nil {
                ledger.wifiSchedule.pendingAllowedWifiDisconnectAt = legacy.pendingAllowedWifiDisconnectAt
            }
            if !legacy.logs.isEmpty {
                var seenLogIDs = Set(ledger.wifiSchedule.logs.map(\.id))
                var mergedLogs = ledger.wifiSchedule.logs
                for entry in legacy.logs where seenLogIDs.insert(entry.id).inserted {
                    mergedLogs.append(entry)
                }
                mergedLogs.sort { $0.timestamp > $1.timestamp }
                ledger.wifiSchedule.logs = Array(mergedLogs.prefix(Self.maxPersistedWifiLogs))
            }

            pruneExpiredWifiRuntimeState(now: now)
            ledger.migratedWifiScheduleVersion = Self.currentWifiScheduleMigrationVersion
            guard saveNow() else {
                ledger = before
                invalidateIntervalCache()
                return "定时计划未保存，将在下次启动时重试。"
            }

            var parts: [String] = []
            if importedRuleCount > 0 { parts.append("\(importedRuleCount) 条定时规则") }
            if importedSSIDCount > 0 { parts.append("\(importedSSIDCount) 个公司 Wi-Fi") }
            if adoptedCustomWorkdays { parts.append("自定义工作日") }
            if !parts.isEmpty {
                return "已自动从原「定时断网」插件迁移：" + parts.joined(separator: "、")
            }
            return nil
        } catch {
            return "旧版定时计划未读入，将在下次启动时重试。"
        }
    }

    /// Explicit setter for deterministic unit tests.
    public func setInstalledDateKey(_ dateKey: String) {
        ledger.installedDateKey = AttendanceTime.canonicalDateKey(dateKey, calendar: calendar) ?? dateKey
        invalidateViewCaches()
    }

    private func loadIfPresent(now: Date) -> String? {
        guard let fileURL, FileManager.default.fileExists(atPath: fileURL.path) else {
            return nil
        }
        do {
            let data = try Data(contentsOf: fileURL)
            let decoded = try JSONDecoder().decode(AttendanceLedgerFile.self, from: data)
            guard decoded.schemaVersion == 1,
                  Set(decoded.wifiSchedule.rules.map(\.id)).count == decoded.wifiSchedule.rules.count else {
                writesBlocked = true
                ledger = AttendanceLedgerFile()
                invalidateIntervalCache()
                return "考勤文件暂不能读取，原文件已保留。"
            }
            ledger = decoded
            if ledger.measuredHours?.dateKey != AttendanceTime.dateKey(for:now, calendar:calendar) {
                ledger.measuredHours = nil
            }
            hasInProcessKeyboardSample = false
            let retentionCutoff = now.timeIntervalSince1970 - Double(Self.retentionDays) * 86_400
            ledger.companySSIDs = AttendanceWifiSSIDMatcher.distinctNames(decoded.companySSIDs)
            let sanitizedWorkdays = ScheduleWeekdays.sanitize(decoded.workdays)
            ledger.workdays = sanitizedWorkdays.isEmpty ? ScheduleWeekdays.defaultWorkdays : sanitizedWorkdays
            pruneExpiredWifiRuntimeState(now: now)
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
            if let retentionCutoffDate = calendar.date(byAdding: .day, value: -Self.retentionDays, to: now) {
                let retentionCutoffKey = AttendanceTime.dateKey(for: retentionCutoffDate, calendar: calendar)
                ledger.closedScreenDays = ledger.closedScreenDays.filter { $0.key >= retentionCutoffKey }
                ledger.archivedDailyScreen = ledger.archivedDailyScreen.filter { $0.key >= retentionCutoffKey }
                ledger.archivedDailyWifiScreen = ledger.archivedDailyWifiScreen.filter { $0.key >= retentionCutoffKey }
            }
            lastKeyboardSampleAt = ledger.keyboardCheckpoint?.lastSampleAt
            invalidateIntervalCache()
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
            lastKeyboardSampleAt = nil
            invalidateIntervalCache()
            if preserved {
                return "读取历史考勤数据失败，原文件已备份为 \(backupURL.lastPathComponent)，已初始化空账本：\(error.localizedDescription)"
            }
            writesBlocked = true
            return "考勤文件无法备份，原文件已保留。"
        }
    }

    private static func makeCorruptionStamp(now: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter.string(from: now)
    }

    // All UI edits use one atomic ledger write. On failure restore the previous records and exclusion flags.
    struct RecordChange {
        fileprivate var previous: [String: DailyAttendanceRecord?]
        fileprivate var excluded: Set<String>
        fileprivate var after: [String: DailyAttendanceRecord?]
        fileprivate var excludedAfter: Set<String>
        var count: Int { previous.count }
    }

    // Old host actions can still arrive after a plugin update. Do not let an uncommitted
    // edit survive in memory and get written by an unrelated sample or later edit.
    func savedEdit<T>(_ body: () -> T) -> T? {
        guard batchSaveDepth == 0, !writesBlocked else { return nil }
        let before = ledger, writes = diskWriteCount
        let result = performBatch(body)
        if fileURL != nil && diskWriteCount == writes && before != ledger {
            ledger = before
            invalidateViewCaches()
            invalidateIntervalCache()
            return nil
        }
        return result
    }

    func changeRecords<T>(_ body: () -> T) -> (T, RecordChange?)? {
        let before = ledger
        guard let result = savedEdit(body) else { return nil }
        let changed = Set(before.records.keys).union(ledger.records.keys)
            .filter { before.records[$0] != ledger.records[$0] }
            .union(before.autoFillExcludedDates.symmetricDifference(ledger.autoFillExcludedDates))
        guard !changed.isEmpty else { return (result, nil) }
        return (result, RecordChange(
            previous: Dictionary(uniqueKeysWithValues: changed.map { ($0, before.records[$0]) }),
            excluded: before.autoFillExcludedDates.intersection(changed),
            after: Dictionary(uniqueKeysWithValues: changed.map { ($0, ledger.records[$0]) }),
            excludedAfter: ledger.autoFillExcludedDates.intersection(changed)
        ))
    }

    func undo(_ change: RecordChange) -> Bool {
        guard change.after.allSatisfy({ ledger.records[$0.key] == $0.value }),
              ledger.autoFillExcludedDates.intersection(change.after.keys) == change.excludedAfter else { return false }
        let before = ledger
        for (key, value) in change.previous {
            ledger.records[key] = value
            if change.excluded.contains(key) { ledger.autoFillExcludedDates.insert(key) }
            else { ledger.autoFillExcludedDates.remove(key) }
        }
        guard change.previous.keys.allSatisfy({ key in
            ledger.records[key].flatMap { shiftConflict($0) } == nil
        }), saveNow() else {
            ledger = before
            invalidateViewCaches()
            return false
        }
        return true
    }

    func isOfficeDay(_ key: String) -> Bool {
        ledger.closedScreenDays[key]?.office ?? isOfficeWifiScoped
    }

    private func closeScreenDays(before now: Date) {
        let start = calendar.startOfDay(for:now)
        let minimum = calendar.date(byAdding:.day,value:-Self.retentionDays,to:start) ?? start
        let since = ledger.officeChangedAt.map { calendar.startOfDay(for:$0) }
            ?? ledger.installedDateKey.flatMap { AttendanceTime.parseDateKey($0,calendar:calendar) }
        var day = max(minimum,since ?? minimum)
        guard day <= start else { return }
        let intervals = effectiveAttendanceScreenIntervals()
        while day < start {
            let key = AttendanceTime.dateKey(for:day,calendar:calendar)
            if let reading = dailyScreenSummary(for:key,intervals:intervals,archivedWifiOnly:isOfficeWifiScoped,now:now),
               reading.totalSeconds > 0 {
                ledger.closedScreenDays[key] = .init(reading:reading,office:isOfficeWifiScoped)
            }
            guard let next = calendar.date(byAdding:.day,value:1,to:day) else { break }
            day = next
        }
        ledger.officeChangedAt = now
    }

    // Keep a named disconnect rule scoped to its own network. An older unnamed rule
    // which followed the office list must never expand to every network on unlock.
    func saveOfficeNetworks(_ names: [String], now: Date) -> Bool {
        let previous = ledger
        guard Set(names) != Set(previous.companySSIDs) else { return true }
        closeScreenDays(before:now)
        ledger.companySSIDs = names
        if ledger.wifiSchedule.respectCompanySSIDs {
            for i in ledger.wifiSchedule.rules.indices where ledger.wifiSchedule.rules[i].networkName == nil
                  && !ledger.wifiSchedule.rules[i].isOnOnly {
                ledger.wifiSchedule.rules[i].enabled = false
                ledger.wifiSchedule.rules[i].updatedAt = now
            }
            ledger.wifiSchedule.pendingAllowedWifiRecoveryKeys = [:]
            ledger.wifiSchedule.pendingAllowedWifiDisconnectAt = nil
        }
        guard saveNow() else { ledger = previous; return false }
        invalidateIntervalCache()
        return true
    }

    @discardableResult
    func updatePlans(approved: Bool = false, _ change: (inout [WifiScheduleRule]) -> Bool) -> Bool {
        let previous = ledger.wifiSchedule
        let accepted = ledger.approvedSchedule
        if approved { ledger.approvedSchedule = true }
        // An older master pause becomes individual pauses. Enabling one plan must not enable the rest.
        if previous.globalPaused {
            for i in ledger.wifiSchedule.rules.indices { ledger.wifiSchedule.rules[i].enabled = false }
            ledger.wifiSchedule.globalPaused = false
        }
        guard change(&ledger.wifiSchedule.rules), saveNow() else {
            ledger.approvedSchedule = accepted
            ledger.wifiSchedule = previous
            return false
        }
        return true
    }

    var hasActiveSchedules: Bool {
        !ledger.wifiSchedule.globalPaused && ledger.wifiSchedule.rules.contains(where: \.enabled)
    }

    func pauseForRemoval(now: Date) -> Bool {
        guard hasActiveSchedules else { return true }
        let previous = ledger.wifiSchedule
        for index in ledger.wifiSchedule.rules.indices where ledger.wifiSchedule.rules[index].enabled {
            ledger.wifiSchedule.rules[index].enabled = false
            ledger.wifiSchedule.rules[index].updatedAt = now
        }
        guard saveNow() else {
            ledger.wifiSchedule = previous
            return false
        }
        return true
    }

    // Reserve only the due slots before touching hardware. A crash between
    // switching and committing the normal batched ledger must not replay them.
    func reserveWifiSwitch(_ keys: [String], at now: Date) -> Bool {
        guard !writesBlocked, !wifiRecoveryBlocked, !keys.isEmpty else { return false }
        guard let fileURL, let pendingWifiURL else { return true }
        do {
            // The URL may still cache resource values from a failed write.
            let files = FileManager.default
            let info = try files.attributesOfItem(atPath: fileURL.path)
            guard info[.type] as? FileAttributeType == .typeRegular,
                  files.isWritableFile(atPath: fileURL.path) else { return false }
            var next = pendingWifiKeys
            for key in keys { next[key] = now }
            try JSONEncoder().encode(next).write(to: pendingWifiURL, options: .atomic)
            pendingWifiKeys = next
            return true
        } catch { return false }
    }

    @discardableResult
    public func saveNow() -> Bool {
        invalidateViewCaches()
        guard !writesBlocked else { return false }
        if batchSaveDepth > 0 {
            pendingBatchSave = true
            return true
        }
        guard let fileURL else { return true }
        let dirURL = fileURL.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(
                at: dirURL,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            // Sync latest in-memory keyboard observation timestamp into checkpoint whenever we write.
            if let observedAt = lastKeyboardSampleAt, let cp = ledger.keyboardCheckpoint, observedAt > cp.lastSampleAt {
                ledger.keyboardCheckpoint = KeyboardCounterCheckpoint(
                    lastCounter: cp.lastCounter,
                    lastBootTime: cp.lastBootTime,
                    lastDateKey: cp.lastDateKey,
                    lastSampleAt: observedAt
                )
            }
            let encoder = JSONEncoder()
            let data = try encoder.encode(ledger)
            try data.write(to: fileURL, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
            diskWriteCount += 1
            if !pendingWifiKeys.isEmpty, let pendingWifiURL {
                try? FileManager.default.removeItem(at: pendingWifiURL)
                pendingWifiKeys.removeAll()
            }
            screenDirty = false
            lastScreenSaveAt = .now
            return true
        } catch {
            if !pendingWifiKeys.isEmpty { screenDirty = true }
            return false
        }
    }

    public func flushIfDirty(now: Date = .now, minInterval: TimeInterval = 180, force: Bool = false) {
        if force {
            let needsCheckpointTimestampSync: Bool = {
                guard let observedAt = lastKeyboardSampleAt,
                      let cp = ledger.keyboardCheckpoint else {
                    return false
                }
                return observedAt - cp.lastSampleAt >= 60
            }()
            if screenDirty || needsCheckpointTimestampSync {
                compactOldIntervalsIfNeeded(now: now, force: false)
                saveNow()
            }
            return
        }
        guard screenDirty else { return }
        if now.timeIntervalSince(lastScreenSaveAt) >= minInterval {
            compactOldIntervalsIfNeeded(now: now, force: false)
            saveNow()
        }
    }

    // MARK: - Unified Punch / Legacy Clock In & Out / Manual Edit

    /// Unified single-button punch:
    /// - First punch of the day sets `clockInMinutes` (上班).
    /// - Repeated punches keep the earliest punch as `clockInMinutes` (上班) and the latest punch as `clockOutMinutes` (下班).
    /// - Fully compatible with all existing/legacy `DailyAttendanceRecord` data (including manual edits, partial records, and auto-filled days).
    /// - Overnight grace: before 05:00, if today has no record yet and yesterday has an open shift, close it without ever extending a settled record.
    @discardableResult
    public func punch(now: Date) -> PunchOutcome {
        let todayKey = AttendanceTime.dateKey(for: now, calendar: calendar)
        let mins = AttendanceTime.minutesOfDay(for: now, calendar: calendar)

        // Overnight grace: before 05:00, if today has no punches yet, close yesterday's still-open shift. A settled shift stays settled.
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

    /// Records use local calendar minutes. Compare adjacent civil dates, never 86400-second offsets.
    /// A partial punch inside another shift conflicts, but touching endpoints are allowed.
    func shiftConflict(_ candidate: DailyAttendanceRecord) -> String? {
        guard let date = AttendanceTime.parseDateKey(candidate.date,calendar:calendar),
              let start = candidate.clockInMinutes ?? candidate.clockOutMinutes,
              let stop = candidate.clockOutMinutes ?? candidate.clockInMinutes else { return nil }
        for offset in [-1, 1] {
            guard let adjacent = calendar.date(byAdding:.day,value:offset,to:date) else { continue }
            let key = AttendanceTime.dateKey(for:adjacent,calendar:calendar)
            guard let prior = ledger.records[key], let first = prior.clockInMinutes ?? prior.clockOutMinutes,
                  let last = prior.clockOutMinutes ?? prior.clockInMinutes else { continue }
            let a = first + offset * 1440, b = last + offset * 1440
            if (start < b && a < stop) || (start == a && (prior.clockInMinutes != nil || candidate.clockInMinutes != nil)) {
                return key
            }
        }
        return nil
    }

    func canPunch(at now: Date) -> Bool {
        let night = activeOvernightShift(at:now)
        let key = night?.dateKey ?? AttendanceTime.dateKey(for:now,calendar:calendar)
        var record = ledger.records[key] ?? DailyAttendanceRecord(date:key)
        guard record.clockOutMinutes == nil else { return false }
        let minute = AttendanceTime.minutesOfDay(for:now,calendar:calendar) + (night == nil ? 0 : 1440)
        if let start = record.clockInMinutes {
            guard minute > start else { return false }
            record.clockOutMinutes = minute
        } else { record.clockInMinutes = minute }
        return shiftConflict(record) == nil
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
                ?? (isOfficeWifiScoped ? dailyScreenSummary(for: dateKey, intervals: ledger.screenIntervals, archivedWifiOnly: false, now: now) : nil)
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

        let currentMinutes = AttendanceTime.minutesOfDay(for: now, calendar: calendar)
        if let date = AttendanceTime.parseDateKey(dateKey, calendar: calendar) {
            let priorDays = calendar.dateComponents([.day], from: calendar.startOfDay(for: date), to: calendar.startOfDay(for: now)).day ?? 0
            let latest = max(0, priorDays) * 1440 + currentMinutes
            if (clockInMinutes ?? 0) > latest || (clockOutMinutes ?? 0) > latest {
                return .failure(.futureTime)
            }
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
        if let key = shiftConflict(updated) { return .failure(.overlaps(key)) }
        ledger.records[dateKey] = updated
        ledger.autoFillExcludedDates.remove(dateKey)
        saveNow()
        return .success(updated)
    }

    func canFill(_ day: DayAttendanceSnapshot, now: Date) -> Bool {
        let today = AttendanceTime.dateKey(for: now, calendar: calendar)
        return day.dateKey <= today && proposedAutoFillRecord(
            dateKey: day.dateKey, dayDate: day.date, screen: day.screen, isToday: day.dateKey == today,
            activeOvernightDateKey: activeOvernightShift(at: now)?.dateKey,
            minAllowedDateKey: ledger.installedDateKey ?? today, now: now
        ) != nil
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
              isWorkday(dayDate),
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

        guard (addedClockIn || addedClockOut), shiftConflict(updated) == nil else { return nil }
        if isToday {
            let limit = AttendanceTime.minutesOfDay(for:now,calendar:calendar)
            guard (updated.clockInMinutes ?? 0) <= limit, (updated.clockOutMinutes ?? 0) <= limit else { return nil }
        }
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

        let screenByDay = batchDailyScreenSummaries(
            forMonth: month,
            lastDay: lastDay,
            intervals: effectiveIntervals,
            archivedWifiOnly: isOfficeWifiScoped,
            now: now
        )

        var filledDays = 0
        var filledClockIns = 0
        var filledClockOuts = 0
        var previousRecords: [String: DailyAttendanceRecord?] = [:]

        for day in 1...lastDay {
            let key = AttendanceTime.dateKey(year: month.year, month: month.month, day: day)
            guard let dayDate = AttendanceTime.parseDateKey(key, calendar: calendar) else { continue }
            let screen = screenByDay[key]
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

    // MARK: - Company Wi-Fi Allowlist & Shared Workdays Management

    /// Adds a single SSID to the locked company Wi-Fi allowlist (case-insensitive deduplication).
    @discardableResult
    public func addCompanySSID(_ raw: String, now: Date = .now) -> (ssid: String, alreadyPresent: Bool)? {
        guard let clean = AttendanceWifiSSIDMatcher.normalize(raw) else { return nil }
        if AttendanceWifiSSIDMatcher.contains(ssid: clean, in: ledger.companySSIDs) {
            return (clean, true)
        }
        ledger.companySSIDs.append(clean)
        bumpAllWifiRuleTimestamps(now: now)
        invalidateIntervalCache()
        saveNow()
        return (clean, false)
    }

    /// Removes a single SSID from the locked company Wi-Fi allowlist (case-insensitive).
    @discardableResult
    public func removeCompanySSID(_ raw: String, now: Date = .now) -> Bool {
        guard let clean = AttendanceWifiSSIDMatcher.normalize(raw) else { return false }
        let target = clean
        let before = ledger.companySSIDs.count
        ledger.companySSIDs.removeAll { AttendanceWifiSSIDMatcher.normalize($0) == target }
        guard ledger.companySSIDs.count != before else { return false }
        if effectiveScheduleAllowedSSIDs.isEmpty {
            ledger.wifiSchedule.pendingAllowedWifiRecoveryKeys = [:]
            ledger.wifiSchedule.pendingAllowedWifiDisconnectAt = nil
        }
        bumpAllWifiRuleTimestamps(now: now)
        invalidateIntervalCache()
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
        currentSSID: String?,
        respectCompanySSIDsForSchedule: Bool? = nil,
        now: Date = .now
    ) -> [String] {
        if let respect = respectCompanySSIDsForSchedule {
            ledger.wifiSchedule.respectCompanySSIDs = respect
        }
        if clearAll {
            ledger.companySSIDs = []
            ledger.wifiSchedule.pendingAllowedWifiRecoveryKeys = [:]
            ledger.wifiSchedule.pendingAllowedWifiDisconnectAt = nil
            bumpAllWifiRuleTimestamps(now: now)
            invalidateIntervalCache()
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
        if effectiveScheduleAllowedSSIDs.isEmpty {
            ledger.wifiSchedule.pendingAllowedWifiRecoveryKeys = [:]
            ledger.wifiSchedule.pendingAllowedWifiDisconnectAt = nil
        }
        bumpAllWifiRuleTimestamps(now: now)
        invalidateIntervalCache()
        saveNow()
        return next
    }

    public func setWifiScheduleRespectCompanySSIDs(_ enabled: Bool, now: Date = .now) {
        guard ledger.wifiSchedule.respectCompanySSIDs != enabled else { return }
        ledger.wifiSchedule.respectCompanySSIDs = enabled
        if effectiveScheduleAllowedSSIDs.isEmpty {
            ledger.wifiSchedule.pendingAllowedWifiRecoveryKeys = [:]
            ledger.wifiSchedule.pendingAllowedWifiDisconnectAt = nil
        }
        bumpAllWifiRuleTimestamps(now: now)
        saveNow()
    }

    public func updateWorkdays(_ days: [Int], now: Date = .now) -> Result<[Int], ScheduleValidationError> {
        let sanitized = ScheduleWeekdays.sanitize(days)
        guard !sanitized.isEmpty else {
            return .failure(.emptyWorkdays)
        }
        ledger.workdays = sanitized
        for idx in ledger.wifiSchedule.rules.indices
            where ledger.wifiSchedule.rules[idx].dayScope == .workdays
               || ledger.wifiSchedule.rules[idx].dayScope == .nonWorkdays {
            ledger.wifiSchedule.rules[idx].updatedAt = now
        }
        saveNow()
        return .success(sanitized)
    }

    // MARK: - Wi-Fi Schedule Rules & Runtime Overrides

    private func bumpAllWifiRuleTimestamps(now: Date) {
        for idx in ledger.wifiSchedule.rules.indices {
            ledger.wifiSchedule.rules[idx].updatedAt = now
        }
    }

    public func addWifiRule(
        nameRaw: String,
        offTimeRaw: String,
        onTimeRaw: String,
        dayScopeRaw: String,
        customWeekdaysRaw: String,
        enabled: Bool,
        now: Date = .now
    ) -> Result<WifiScheduleRule, ScheduleValidationError> {
        switch Self.parseAndValidateWifiRuleFields(
            nameRaw: nameRaw,
            offTimeRaw: offTimeRaw,
            onTimeRaw: onTimeRaw,
            dayScopeRaw: dayScopeRaw,
            customWeekdaysRaw: customWeekdaysRaw
        ) {
        case let .failure(err):
            return .failure(err)
        case let .success(parsed):
            let rule = WifiScheduleRule(
                name: parsed.name,
                enabled: enabled,
                offTimeMinutes: parsed.offMinutes,
                onTimeMinutes: parsed.onMinutes,
                dayScope: parsed.dayScope,
                customWeekdays: parsed.customWeekdays,
                createdAt: now,
                updatedAt: now
            )
            ledger.wifiSchedule.rules.append(rule)
            saveNow()
            return .success(rule)
        }
    }

    public func updateWifiRule(
        id: String,
        nameRaw: String,
        offTimeRaw: String,
        onTimeRaw: String,
        dayScopeRaw: String,
        customWeekdaysRaw: String,
        enabled: Bool,
        deleteRule: Bool,
        now: Date = .now
    ) -> Result<WifiScheduleRule?, ScheduleValidationError> {
        guard let index = ledger.wifiSchedule.rules.firstIndex(where: { $0.id == id }) else {
            return .failure(.ruleNotFound)
        }

        if deleteRule {
            let removed = ledger.wifiSchedule.rules.remove(at: index)
            if ledger.wifiSchedule.snooze?.eventKey.hasPrefix("\(removed.id)|") == true {
                ledger.wifiSchedule.snooze = nil
            }
            saveNow()
            return .success(nil)
        }

        switch Self.parseAndValidateWifiRuleFields(
            nameRaw: nameRaw,
            offTimeRaw: offTimeRaw,
            onTimeRaw: onTimeRaw,
            dayScopeRaw: dayScopeRaw,
            customWeekdaysRaw: customWeekdaysRaw
        ) {
        case let .failure(err):
            return .failure(err)
        case let .success(parsed):
            var updated = ledger.wifiSchedule.rules[index]
            updated.name = parsed.name
            updated.offTimeMinutes = parsed.offMinutes
            updated.onTimeMinutes = parsed.onMinutes
            updated.dayScope = parsed.dayScope
            updated.customWeekdays = parsed.customWeekdays
            updated.enabled = enabled
            updated.updatedAt = now
            ledger.wifiSchedule.rules[index] = updated
            if ledger.wifiSchedule.snooze?.eventKey.hasPrefix("\(updated.id)|") == true {
                ledger.wifiSchedule.snooze = nil
            }
            saveNow()
            return .success(updated)
        }
    }

    @discardableResult
    public func toggleWifiRule(id: String, now: Date = .now) -> WifiScheduleRule? {
        guard let index = ledger.wifiSchedule.rules.firstIndex(where: { $0.id == id }) else { return nil }
        ledger.wifiSchedule.rules[index].enabled.toggle()
        ledger.wifiSchedule.rules[index].updatedAt = now
        if !ledger.wifiSchedule.rules[index].enabled,
           ledger.wifiSchedule.snooze?.eventKey.hasPrefix("\(id)|") == true {
            ledger.wifiSchedule.snooze = nil
        }
        saveNow()
        return ledger.wifiSchedule.rules[index]
    }

    @discardableResult
    public func applyRecommendedWifiPreset(locale: AttendanceLocale, now: Date = .now) -> WifiScheduleRule {
        let rule = WifiScheduleRule(
            name: locale.t("下班断网", "After-Hours Offline"),
            enabled: true,
            offTimeMinutes: 22 * 60 + 30,
            onTimeMinutes: 8 * 60 + 30,
            dayScope: .workdays,
            customWeekdays: [],
            createdAt: now,
            updatedAt: now
        )
        ledger.wifiSchedule.rules.append(rule)
        ledger.wifiSchedule.globalPaused = false
        saveNow()
        return rule
    }

    @discardableResult
    public func toggleWifiGlobalPaused(now: Date = .now) -> Bool {
        ledger.wifiSchedule.globalPaused.toggle()
        if !ledger.wifiSchedule.globalPaused {
            bumpAllWifiRuleTimestamps(now: now)
        }
        saveNow()
        return ledger.wifiSchedule.globalPaused
    }

    @discardableResult
    public func toggleWifiSkipToday(now: Date = .now) -> Bool {
        let todayKey = AttendanceTime.dateKey(for: now, calendar: calendar)
        if ledger.wifiSchedule.skippedDateKey == todayKey {
            ledger.wifiSchedule.skippedDateKey = nil
            bumpAllWifiRuleTimestamps(now: now)
            saveNow()
            return false
        } else {
            ledger.wifiSchedule.skippedDateKey = todayKey
            ledger.wifiSchedule.snooze = nil
            saveNow()
            return true
        }
    }

    public func snoozeNextWifiTurnOff(
        event: ScheduledWifiEvent,
        addMinutes: Int = 30,
        now: Date = .now
    ) -> WifiSnoozeState {
        let baseTime: Date
        let totalAdded: Int
        if let existing = ledger.wifiSchedule.snooze, existing.eventKey == event.key {
            baseTime = max(now, existing.delayedUntil)
            totalAdded = existing.addedMinutes + addMinutes
        } else {
            baseTime = max(now, event.scheduledAt)
            totalAdded = addMinutes
        }

        var delayedUntil = baseTime.addingTimeInterval(TimeInterval(addMinutes * 60))
        if let windowEnd = event.windowEndAt, delayedUntil > windowEnd {
            delayedUntil = windowEnd
        }

        let state = WifiSnoozeState(
            eventKey: event.key,
            delayedUntil: delayedUntil,
            ruleName: event.ruleName,
            addedMinutes: totalAdded
        )
        ledger.wifiSchedule.snooze = state
        ledger.wifiSchedule.warnedEventKeys.removeValue(forKey: event.key)
        saveNow()
        return state
    }

    public func clearWifiSnooze() {
        guard ledger.wifiSchedule.snooze != nil else { return }
        ledger.wifiSchedule.snooze = nil
        saveNow()
    }

    public func markWifiEventsFired(_ keys: [String], at now: Date) {
        guard !keys.isEmpty else { return }
        for key in keys {
            ledger.wifiSchedule.firedEventKeys[key] = now
        }
        pruneExpiredWifiRuntimeState(now: now)
        saveNow()
    }

    public func markWifiEventWarned(_ key: String, at now: Date) {
        ledger.wifiSchedule.warnedEventKeys[key] = now
        pruneExpiredWifiRuntimeState(now: now)
        saveNow()
    }

    public func clearExpiredWifiOverrides(clearSnooze: Bool, clearSkipDate: Bool) {
        var changed = false
        if clearSnooze && ledger.wifiSchedule.snooze != nil {
            ledger.wifiSchedule.snooze = nil
            changed = true
        }
        if clearSkipDate && ledger.wifiSchedule.skippedDateKey != nil {
            ledger.wifiSchedule.skippedDateKey = nil
            changed = true
        }
        if changed {
            saveNow()
        }
    }

    public func recordAllowedWifiDisconnect(windowEndKey: String?, at now: Date) {
        if let windowEndKey {
            ledger.wifiSchedule.pendingAllowedWifiRecoveryKeys[windowEndKey] = now
        }
        ledger.wifiSchedule.pendingAllowedWifiDisconnectAt = now
        pruneExpiredWifiRuntimeState(now: now)
        saveNow()
    }

    public func clearPendingAllowedWifiDisconnect(matchingEventKey: String? = nil) {
        var changed = false
        if let matchingEventKey,
           ledger.wifiSchedule.pendingAllowedWifiRecoveryKeys.removeValue(forKey: matchingEventKey) != nil {
            changed = true
        }
        if matchingEventKey == nil && !ledger.wifiSchedule.pendingAllowedWifiRecoveryKeys.isEmpty {
            ledger.wifiSchedule.pendingAllowedWifiRecoveryKeys.removeAll()
            changed = true
        }
        if ledger.wifiSchedule.pendingAllowedWifiDisconnectAt != nil {
            ledger.wifiSchedule.pendingAllowedWifiDisconnectAt = nil
            changed = true
        }
        if changed {
            saveNow()
        }
    }

    public func appendWifiLog(_ entry: WifiExecutionLogEntry) {
        ledger.wifiSchedule.logs.insert(entry, at: 0)
        if ledger.wifiSchedule.logs.count > Self.maxPersistedWifiLogs {
            ledger.wifiSchedule.logs = Array(ledger.wifiSchedule.logs.prefix(Self.maxPersistedWifiLogs))
        }
        saveNow()
    }

    public func pruneExpiredWifiRuntimeState(now: Date) {
        let firedCutoff = now.addingTimeInterval(-Self.wifiFiredRetentionSeconds)
        ledger.wifiSchedule.firedEventKeys = ledger.wifiSchedule.firedEventKeys.filter { $0.value >= firedCutoff }

        let warnedCutoff = now.addingTimeInterval(-Self.wifiWarnedRetentionSeconds)
        ledger.wifiSchedule.warnedEventKeys = ledger.wifiSchedule.warnedEventKeys.filter { $0.value >= warnedCutoff }

        let recoveryCutoff = now.addingTimeInterval(-Self.wifiRecoveryRetentionSeconds)
        ledger.wifiSchedule.pendingAllowedWifiRecoveryKeys = ledger.wifiSchedule.pendingAllowedWifiRecoveryKeys.filter {
            $0.value >= recoveryCutoff
        }
        if let lastOff = ledger.wifiSchedule.pendingAllowedWifiDisconnectAt, lastOff < recoveryCutoff {
            ledger.wifiSchedule.pendingAllowedWifiDisconnectAt = nil
        }

        let todayKey = AttendanceTime.dateKey(for: now, calendar: calendar)
        if let skipped = ledger.wifiSchedule.skippedDateKey, skipped < todayKey {
            ledger.wifiSchedule.skippedDateKey = nil
        }
    }

    private struct ParsedWifiRuleFields {
        let name: String
        let offMinutes: Int?
        let onMinutes: Int?
        let dayScope: RuleDayScope
        let customWeekdays: [Int]
    }

    private static func parseAndValidateWifiRuleFields(
        nameRaw: String,
        offTimeRaw: String,
        onTimeRaw: String,
        dayScopeRaw: String,
        customWeekdaysRaw: String
    ) -> Result<ParsedWifiRuleFields, ScheduleValidationError> {
        let trimmedOff = offTimeRaw.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedOn = onTimeRaw.trimmingCharacters(in: .whitespacesAndNewlines)

        if trimmedOff.isEmpty && trimmedOn.isEmpty {
            return .failure(.bothTimesEmpty)
        }

        let offMinutes: Int?
        if trimmedOff.isEmpty {
            offMinutes = nil
        } else {
            guard let parsed = ScheduleTime.parseClockMinutes(trimmedOff) else {
                return .failure(.invalidOffTime)
            }
            offMinutes = parsed
        }

        let onMinutes: Int?
        if trimmedOn.isEmpty {
            onMinutes = nil
        } else {
            guard let parsed = ScheduleTime.parseClockMinutes(trimmedOn) else {
                return .failure(.invalidOnTime)
            }
            onMinutes = parsed
        }

        if let off = offMinutes, let on = onMinutes, off == on {
            return .failure(.identicalOffAndOnTime)
        }

        let scope = RuleDayScope(rawValue: dayScopeRaw.trimmingCharacters(in: .whitespacesAndNewlines)) ?? .workdays
        let customWeekdays: [Int]
        if scope == .custom {
            guard let parsedDays = ScheduleWeekdays.parseCustomWeekdays(customWeekdaysRaw) else {
                return .failure(.invalidCustomWeekdays)
            }
            customWeekdays = parsedDays
        } else {
            customWeekdays = []
        }

        let cleanName = String(nameRaw.trimmingCharacters(in: .whitespacesAndNewlines).prefix(40))
        return .success(
            ParsedWifiRuleFields(
                name: cleanName,
                offMinutes: offMinutes,
                onMinutes: onMinutes,
                dayScope: scope,
                customWeekdays: customWeekdays
            )
        )
    }

    // MARK: - Screen-On Tracking & Backfill Merging

    /// Records a live probe tick (called every ~15s while resident, plus immediately on Wi-Fi transitions).
    /// - Active ticks extend `screenIntervals` (all-location screen-on) and, when `wifiSSID` is known,
    ///   separately extend `wifiScreenIntervals` tagged with that exact SSID without ever bridging across different SSIDs.
    /// - Confirmed inactive ticks (off / locked / screensaver) extend `liveInactiveIntervals` so
    ///   historical OSLog backfills never resurrect confirmed screensaver or lock periods.
    /// - Continuously monitored spans (`delta <= maxBridgeGap`) extend in-memory `liveMonitoredSpans`
    ///   so brief on->off transition ticks never trigger redundant OSLog/worker archive scans.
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
        let ssidTransitioned = isScreenOn && (prevSSID != normalizedSSID)
        lastLiveSampleAt = now
        lastLiveSampleWasOn = isScreenOn
        lastLiveSampleSSID = normalizedSSID

        // Track continuous live observation window in memory (across both active and inactive ticks, including on->off flips).
        if let prevDate {
            let delta = nowTS - prevDate.timeIntervalSince1970
            if delta > 0 && delta <= maxBridgeGap {
                recordLiveMonitoredSpan(start: prevDate.timeIntervalSince1970, end: nowTS)
            }
        }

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
            invalidateIntervalCache()
            screenDirty = true
        }

        // Independently record SSID-tagged screen-on intervals for office Wi-Fi scoping.
        // Strictly never bridge across different SSIDs or unknown/disconnected states.
        if let ssid = normalizedSSID {
            let wifiStartTS: TimeInterval
            if prevWasOn,
               let prevDate,
               prevSSID == ssid {
                let delta = nowTS - prevDate.timeIntervalSince1970
                wifiStartTS = (delta >= 0 && delta <= maxBridgeGap) ? prevDate.timeIntervalSince1970 : nowTS
            } else {
                wifiStartTS = nowTS
            }

            let addedWifi = WifiScreenInterval(start: wifiStartTS, end: nowTS, ssid: ssid)
            var nextWifi = ledger.wifiScreenIntervals
            if let last = nextWifi.last,
               last.ssid == ssid,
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
                invalidateIntervalCache()
                screenDirty = true
            }
        }

        return stateTransitioned || ssidTransitioned
    }

    private func recordLiveMonitoredSpan(start: TimeInterval, end: TimeInterval) {
        let added = ScreenOnInterval(start: start, end: end)
        let retention = end - 86_400 // Only recent 24h is ever relevant to incremental backfill windows.
        if let last = liveMonitoredSpans.last,
           added.start <= last.end + 0.001,
           added.end >= last.start - 0.001 {
            liveMonitoredSpans[liveMonitoredSpans.count - 1] = ScreenOnInterval(
                start: min(last.start, added.start),
                end: max(last.end, added.end)
            )
            if liveMonitoredSpans.count > 64 {
                liveMonitoredSpans.removeAll { $0.end < retention }
            }
        } else {
            liveMonitoredSpans.append(added)
            liveMonitoredSpans = Self.normalizeIntervals(liveMonitoredSpans, mergeGap: 0, retentionCutoff: retention)
        }
    }

    /// Accumulates anonymous keyboard key-up deltas into today's counter while cleanly handling:
    /// - Same-day plugin restarts/upgrades (resumes from persisted checkpoint without losing keystrokes)
    /// - Midnight rollover and overnight Mac sleep (attributes post-wake deltas to the new day)
    /// - Same-day Mac reboots (captures keystrokes typed since today's boot)
    /// - Offline cross-day relaunches (resets baseline instead of attributing yesterday's offline typing to today)
    /// - Zero-write idle discipline: never marks the ledger dirty merely because `lastSampleAt` ticked forward.
    /// Returns the non-negative delta added to today's count.
    @discardableResult
    public func recordKeyboardSample(_ reading: KeyboardCounterReading, at now: Date) -> Int {
        guard countsKeys else { return 0 }
        let nowTS = now.timeIntervalSince1970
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
            let prevSampleAt = lastKeyboardSampleAt ?? prev.lastSampleAt
            let elapsed = nowTS - prevSampleAt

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

        if ledger.needsKeyboardBaseline {
            // Discard the disabled interval, including across a process restart.
            delta = 0
            ledger.needsKeyboardBaseline = false
        }
        if ledger.measuredHours?.dateKey != todayKey {
            ledger.measuredHours = .init(dateKey: todayKey)
        }
        // Never attribute a launch total or an unknown interval across hours to one column.
        if wasInProcess, let prior = lastKeyboardSampleAt, nowTS >= prior,
           let previous, previous.lastBootTime == reading.bootTimeSeconds, previous.lastDateKey == todayKey,
           calendar.isDate(Date(timeIntervalSince1970: prior), equalTo: now, toGranularity: .hour) {
            let hour = calendar.component(.hour, from: now)
            if (0..<24).contains(hour) {
                let count = ledger.measuredHours?.counts[hour] ?? 0
                ledger.measuredHours?.counts[hour] = count + delta
            }
        }
        lastKeyboardSampleAt = nowTS

        let hadTodayEntry = ledger.dailyKeystrokes[todayKey] != nil
        if delta > 0 {
            ledger.dailyKeystrokes[todayKey, default: 0] += delta
            screenDirty = true
            invalidateViewCaches()
        } else if !hadTodayEntry {
            ledger.dailyKeystrokes[todayKey] = 0
            screenDirty = true
            invalidateViewCaches()
        }

        // Only update persisted checkpoint (and dirty flag) when counter, boot time, or calendar day actually changed.
        // Idle ticks with unchanged counter stay strictly in memory -> zero idle SSD writes!
        let checkpointMeaningfullyChanged: Bool = {
            guard let prev = previous else { return true }
            return prev.lastCounter != reading.totalKeyUpCount
                || prev.lastBootTime != reading.bootTimeSeconds
                || prev.lastDateKey != todayKey
        }()
        if checkpointMeaningfullyChanged {
            ledger.keyboardCheckpoint = KeyboardCounterCheckpoint(
                lastCounter: reading.totalKeyUpCount,
                lastBootTime: reading.bootTimeSeconds,
                lastDateKey: todayKey,
                lastSampleAt: nowTS
            )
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
        if changed {
            invalidateIntervalCache()
        }
        if changed || previousVersion != ledger.backfillVersion {
            saveNow()
        } else {
            screenDirty = true
        }
        return changed
    }

    /// Incremental history can only add active time outside confirmed inactive spans. If their union
    /// (together with this process's continuous live-monitored observation spans) already covers
    /// the complete query including overlap, every possible archive result is a no-op.
    func completeCoveredIncrement(since: Date, through now: Date) -> Bool {
        let start = since.timeIntervalSince1970, end = now.timeIntervalSince1970
        guard !needsBackfillUpgrade, let mark = lastBackfillTimestamp, mark <= end, start < end,
              Self.covers(
                  start: start,
                  end: end,
                  active: ledger.screenIntervals,
                  inactive: ledger.liveInactiveIntervals,
                  monitored: liveMonitoredSpans
              )
        else { return false }
        // A nonempty archive merge can also trim expired history. If that side effect is possible,
        // let the original merge decide whether to trim it.
        if let oldest = ledger.screenIntervals.first,
           oldest.end < end - Double(Self.retentionDays) * 86_400 { return false }
        _ = mergeBackfillIntervals([], through: now)
        return true
    }

    static func covers(
        start: TimeInterval,
        end: TimeInterval,
        active: [ScreenOnInterval],
        inactive: [ScreenOnInterval],
        monitored: [ScreenOnInterval] = []
    ) -> Bool {
        // All input arrays are normalized and ordered. Walk only the tails overlapping the recent window.
        var a = active.count, i = inactive.count, m = monitored.count, cursor = end
        while cursor > start {
            while a > 0 && active[a - 1].start >= cursor { a -= 1 }
            while i > 0 && inactive[i - 1].start >= cursor { i -= 1 }
            while m > 0 && monitored[m - 1].start >= cursor { m -= 1 }
            var next = cursor
            if a > 0, active[a - 1].end >= cursor { next = min(next, active[a - 1].start) }
            if i > 0, inactive[i - 1].end >= cursor { next = min(next, inactive[i - 1].start) }
            if m > 0, monitored[m - 1].end >= cursor { next = min(next, monitored[m - 1].start) }
            guard next < cursor else { return false }
            cursor = next
        }
        return true
    }

    /// Compacts historical raw intervals older than `historicalArchiveAgeDays` (45d) into lossless daily summaries
    /// when interval counts grow large (or when `force == true`), keeping the on-disk ledger small across 400 days.
    @discardableResult
    public func compactOldIntervalsIfNeeded(now: Date, force: Bool = false) -> Bool {
        let shouldRun = force
            || ledger.screenIntervals.count > Self.historicalCompactionThreshold
            || ledger.wifiScreenIntervals.count > Self.historicalCompactionThreshold
        guard shouldRun else { return false }

        let todayStart = calendar.startOfDay(for: now)
        guard let archiveCutoffDate = calendar.date(byAdding: .day, value: -Self.historicalArchiveAgeDays, to: todayStart),
              let retentionCutoffDate = calendar.date(byAdding: .day, value: -Self.retentionDays, to: todayStart) else {
            return false
        }
        let archiveCutoffTS = archiveCutoffDate.timeIntervalSince1970
        let retentionCutoffKey = AttendanceTime.dateKey(for: retentionCutoffDate, calendar: calendar)
        var mutated = false

        // 1. Compact old all-location `screenIntervals`
        let oldScreen = ledger.screenIntervals.filter { $0.end <= archiveCutoffTS }
        if !oldScreen.isEmpty {
            let keptScreen = ledger.screenIntervals.filter { $0.end > archiveCutoffTS }
            let rolled = rollupDailyScreen(from: oldScreen)
            for (key, summary) in rolled where key >= retentionCutoffKey {
                if let existing = ledger.archivedDailyScreen[key] {
                    ledger.archivedDailyScreen[key] = Self.mergeArchivedDaily(existing, summary)
                } else {
                    ledger.archivedDailyScreen[key] = summary
                }
            }
            ledger.screenIntervals = keptScreen
            mutated = true
        }

        // 2. Compact old SSID-tagged `wifiScreenIntervals` per (day, ssid) so future `companySSIDs` changes remain lossless
        let oldWifi = ledger.wifiScreenIntervals.filter { $0.end <= archiveCutoffTS }
        if !oldWifi.isEmpty {
            let keptWifi = ledger.wifiScreenIntervals.filter { $0.end > archiveCutoffTS }
            var groupedBySSID: [String: (display: String, intervals: [ScreenOnInterval])] = [:]
            for item in oldWifi {
                guard let clean = AttendanceWifiSSIDMatcher.normalize(item.ssid) else { continue }
                let lower = clean
                var bucket = groupedBySSID[lower] ?? (clean, [])
                bucket.intervals.append(item.asScreenInterval)
                groupedBySSID[lower] = bucket
            }
            for (_, bucket) in groupedBySSID {
                let normalized = Self.normalizeIntervals(bucket.intervals, mergeGap: Self.intervalMergeGapSeconds)
                let rolled = rollupDailyScreen(from: normalized)
                for (dateKey, summary) in rolled where dateKey >= retentionCutoffKey {
                    let entry = ArchivedWifiDayEntry(
                        ssid: bucket.display,
                        totalSeconds: summary.totalSeconds,
                        firstOnTS: summary.firstOnTS,
                        lastOnTS: summary.lastOnTS,
                        hasFreshStartOnDay: summary.hasFreshStartOnDay
                    )
                    var existingEntries = ledger.archivedDailyWifiScreen[dateKey] ?? []
                    if let idx = existingEntries.firstIndex(where: { $0.ssid == bucket.display }) {
                        let prev = existingEntries[idx]
                        let merged = Self.mergeArchivedDaily(
                            ArchivedDailyScreen(totalSeconds: prev.totalSeconds, firstOnTS: prev.firstOnTS, lastOnTS: prev.lastOnTS, hasFreshStartOnDay: prev.hasFreshStartOnDay),
                            summary
                        )
                        existingEntries[idx] = ArchivedWifiDayEntry(
                            ssid: prev.ssid,
                            totalSeconds: merged.totalSeconds,
                            firstOnTS: merged.firstOnTS,
                            lastOnTS: merged.lastOnTS,
                            hasFreshStartOnDay: merged.hasFreshStartOnDay
                        )
                    } else {
                        existingEntries.append(entry)
                    }
                    ledger.archivedDailyWifiScreen[dateKey] = existingEntries
                }
            }
            ledger.wifiScreenIntervals = keptWifi
            mutated = true
        }

        // Prune expired archived days beyond 400-day retention
        let prevArchivedCount = ledger.archivedDailyScreen.count + ledger.archivedDailyWifiScreen.count
        ledger.archivedDailyScreen = ledger.archivedDailyScreen.filter { $0.key >= retentionCutoffKey }
        ledger.archivedDailyWifiScreen = ledger.archivedDailyWifiScreen.filter { $0.key >= retentionCutoffKey }
        if ledger.archivedDailyScreen.count + ledger.archivedDailyWifiScreen.count != prevArchivedCount {
            mutated = true
        }

        if mutated {
            invalidateIntervalCache()
            screenDirty = true
        }
        return mutated
    }

    private func rollupDailyScreen(from intervals: [ScreenOnInterval]) -> [String: ArchivedDailyScreen] {
        guard !intervals.isEmpty else { return [:] }
        struct DaySeg {
            let start: TimeInterval
            let end: TimeInterval
            let fresh: Bool
            let nextMidnightTS: TimeInterval
        }
        var byDay: [String: [DaySeg]] = [:]
        for interval in intervals where interval.end > interval.start {
            var cursor = calendar.startOfDay(for: Date(timeIntervalSince1970: interval.start))
            while cursor.timeIntervalSince1970 < interval.end {
                guard let nextMidnight = calendar.date(byAdding: .day, value: 1, to: cursor) else { break }
                let dayStartTS = cursor.timeIntervalSince1970
                let nextMidTS = nextMidnight.timeIntervalSince1970
                let segStart = max(interval.start, dayStartTS)
                let segEnd = min(interval.end, nextMidTS)
                if segEnd > segStart {
                    let key = AttendanceTime.dateKey(for: cursor, calendar: calendar)
                    byDay[key, default: []].append(
                        DaySeg(start: segStart, end: segEnd, fresh: interval.start >= dayStartTS, nextMidnightTS: nextMidTS)
                    )
                }
                cursor = nextMidnight
            }
        }
        var out: [String: ArchivedDailyScreen] = [:]
        for (key, segs) in byDay where !segs.isEmpty {
            let total = segs.reduce(0.0) { $0 + ($1.end - $1.start) }
            let significant = segs.filter { ($0.end - $0.start) >= Self.noiseSegmentThresholdSeconds }
            let pool = significant.isEmpty ? segs : significant
            let freshPool = pool.filter(\.fresh)
            let firstTS = freshPool.first?.start ?? pool.first!.start
            let lastSeg = pool.last!
            let lastTS = lastSeg.end >= lastSeg.nextMidnightTS ? (lastSeg.nextMidnightTS - 60) : lastSeg.end
            out[key] = ArchivedDailyScreen(
                totalSeconds: total,
                firstOnTS: firstTS,
                lastOnTS: max(firstTS, lastTS),
                hasFreshStartOnDay: !freshPool.isEmpty
            )
        }
        return out
    }

    private static func mergeArchivedDaily(_ lhs: ArchivedDailyScreen, _ rhs: ArchivedDailyScreen) -> ArchivedDailyScreen {
        let total = min(86_400, lhs.totalSeconds + rhs.totalSeconds)
        let firstTS: TimeInterval
        if lhs.hasFreshStartOnDay && !rhs.hasFreshStartOnDay {
            firstTS = lhs.firstOnTS
        } else if !lhs.hasFreshStartOnDay && rhs.hasFreshStartOnDay {
            firstTS = rhs.firstOnTS
        } else {
            firstTS = min(lhs.firstOnTS, rhs.firstOnTS)
        }
        let lastTS = max(lhs.lastOnTS, rhs.lastOnTS)
        return ArchivedDailyScreen(
            totalSeconds: total,
            firstOnTS: firstTS,
            lastOnTS: max(firstTS, lastTS),
            hasFreshStartOnDay: lhs.hasFreshStartOnDay || rhs.hasFreshStartOnDay
        )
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
            let key = cleanSSID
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
            return lhs.ssid < rhs.ssid
        }
        return result
    }

    /// Returns the effective screen-on intervals used for attendance display and one-click auto-fill,
    /// cached by `intervalsRevision` so repeated renders avoid re-filtering and re-sorting 400 days of Wi-Fi intervals.
    public func effectiveAttendanceScreenIntervals() -> [ScreenOnInterval] {
        if let cached = cachedEffectiveIntervals, cached.revision == intervalsRevision {
            return cached.intervals
        }
        let resolved: [ScreenOnInterval]
        if ledger.companySSIDs.isEmpty {
            resolved = ledger.screenIntervals
        } else {
            let allowedNames = Set(ledger.companySSIDs.compactMap { AttendanceWifiSSIDMatcher.normalize($0) })
            let matched = ledger.wifiScreenIntervals.compactMap { item -> ScreenOnInterval? in
                guard let clean = AttendanceWifiSSIDMatcher.normalize(item.ssid),
                      allowedNames.contains(clean) else {
                    return nil
                }
                return item.asScreenInterval
            }
            resolved = Self.normalizeIntervals(matched, mergeGap: Self.intervalMergeGapSeconds)
        }
        cachedEffectiveIntervals = (intervalsRevision, resolved)
        return resolved
    }

    /// Binary searches normalized non-overlapping sorted intervals for the first index whose `end >= threshold`.
    private static func firstIntervalIndex(in intervals: [ScreenOnInterval], endingAtOrAfter threshold: TimeInterval) -> Int {
        var lo = 0
        var hi = intervals.count
        while lo < hi {
            let mid = lo + (hi - lo) / 2
            if intervals[mid].end < threshold {
                lo = mid + 1
            } else {
                hi = mid
            }
        }
        return lo
    }

    private func archivedSummary(for dateKey: String, wifiOnly: Bool) -> ArchivedDailyScreen? {
        if wifiOnly {
            guard let entries = ledger.archivedDailyWifiScreen[dateKey], !entries.isEmpty else { return nil }
            let allowedNames = Set(ledger.companySSIDs.compactMap { AttendanceWifiSSIDMatcher.normalize($0) })
            var merged: ArchivedDailyScreen?
            for entry in entries where allowedNames.contains(entry.ssid) {
                let candidate = ArchivedDailyScreen(
                    totalSeconds: entry.totalSeconds,
                    firstOnTS: entry.firstOnTS,
                    lastOnTS: entry.lastOnTS,
                    hasFreshStartOnDay: entry.hasFreshStartOnDay
                )
                merged = merged.map { Self.mergeArchivedDaily($0, candidate) } ?? candidate
            }
            return merged
        }
        return ledger.archivedDailyScreen[dateKey]
    }

    // MARK: - Daily, Monthly, Heatmap & 90-Day Aggregations

    public func dailyScreenSummary(for dateKey: String, now: Date) -> DailyScreenSummary? {
        dailyScreenSummary(
            for: dateKey,
            intervals: effectiveAttendanceScreenIntervals(),
            archivedWifiOnly: isOfficeWifiScoped,
            now: now
        )
    }

    private func dailyScreenSummary(
        for dateKey: String,
        intervals: [ScreenOnInterval],
        archivedWifiOnly: Bool = false,
        now: Date
    ) -> DailyScreenSummary? {
        guard let dayStart = AttendanceTime.parseDateKey(dateKey, calendar: calendar),
              let nextMidnight = calendar.date(byAdding: .day, value: 1, to: dayStart) else {
            return nil
        }
        let startIdx = Self.firstIntervalIndex(in: intervals, endingAtOrAfter: dayStart.timeIntervalSince1970)
        let todayKey = AttendanceTime.dateKey(for: now, calendar: calendar)
        return buildDailyScreenSummary(
            dateKey: dateKey,
            dayStart: dayStart,
            nextMidnight: nextMidnight,
            todayKey: todayKey,
            intervals: intervals,
            startIndex: startIdx,
            archivedWifiOnly: archivedWifiOnly,
            now: now
        )
    }

    /// Single-pass `O(log N + D + K)` batch aggregation across chronologically ordered dates.
    private func batchDailyScreenSummaries(
        forMonth month: YearMonth,
        lastDay: Int,
        intervals: [ScreenOnInterval],
        archivedWifiOnly: Bool,
        now: Date
    ) -> [String: DailyScreenSummary] {
        guard lastDay >= 1 else { return [:] }
        var days: [(dateKey: String, dayStart: Date, nextMidnight: Date)] = []
        days.reserveCapacity(lastDay)
        for day in 1...lastDay {
            let key = AttendanceTime.dateKey(year: month.year, month: month.month, day: day)
            guard let dayStart = AttendanceTime.parseDateKey(key, calendar: calendar),
                  let nextMidnight = calendar.date(byAdding: .day, value: 1, to: dayStart) else {
                continue
            }
            days.append((key, dayStart, nextMidnight))
        }
        return batchDailyScreenSummaries(
            orderedDays: days,
            intervals: intervals,
            archivedWifiOnly: archivedWifiOnly,
            now: now
        )
    }

    private func batchDailyScreenSummaries(
        orderedDays: [(dateKey: String, dayStart: Date, nextMidnight: Date)],
        intervals: [ScreenOnInterval],
        archivedWifiOnly: Bool,
        now: Date
    ) -> [String: DailyScreenSummary] {
        guard let firstDay = orderedDays.first else { return [:] }
        let todayKey = AttendanceTime.dateKey(for: now, calendar: calendar)
        var cursorIdx = Self.firstIntervalIndex(in: intervals, endingAtOrAfter: firstDay.dayStart.timeIntervalSince1970)
        var results: [String: DailyScreenSummary] = [:]
        results.reserveCapacity(orderedDays.count)

        for day in orderedDays {
            let dayStartTS = day.dayStart.timeIntervalSince1970
            while cursorIdx < intervals.count && intervals[cursorIdx].end < dayStartTS {
                cursorIdx += 1
            }
            if let summary = buildDailyScreenSummary(
                dateKey: day.dateKey,
                dayStart: day.dayStart,
                nextMidnight: day.nextMidnight,
                todayKey: todayKey,
                intervals: intervals,
                startIndex: cursorIdx,
                archivedWifiOnly: archivedWifiOnly,
                now: now
            ) {
                results[day.dateKey] = summary
            }
        }
        return results
    }

    private func buildDailyScreenSummary(
        dateKey: String,
        dayStart: Date,
        nextMidnight: Date,
        todayKey: String,
        intervals: [ScreenOnInterval],
        startIndex: Int,
        archivedWifiOnly: Bool,
        now: Date
    ) -> DailyScreenSummary? {
        let isToday = (dateKey == todayKey)
        var dayStartTS = dayStart.timeIntervalSince1970
        if archivedWifiOnly == isOfficeWifiScoped, let changed = ledger.officeChangedAt {
            if nextMidnight <= changed { return ledger.closedScreenDays[dateKey]?.reading }
            if isOfficeWifiScoped { dayStartTS = max(dayStartTS,changed.timeIntervalSince1970) }
        }
        let hardEndTS = isToday ? min(nextMidnight.timeIntervalSince1970, now.timeIntervalSince1970) : nextMidnight.timeIntervalSince1970
        guard hardEndTS >= dayStartTS else { return nil }

        struct ClippedSegment {
            let start: TimeInterval
            let end: TimeInterval
            let startedFreshOnDay: Bool
        }

        var segments: [ClippedSegment] = []
        var totalSeconds: TimeInterval = 0
        var idx = startIndex
        while idx < intervals.count {
            let interval = intervals[idx]
            idx += 1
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
                    startedFreshOnDay: interval.start >= dayStart.timeIntervalSince1970
                )
            )
        }

        let archived = archivedSummary(for: dateKey, wifiOnly: archivedWifiOnly)
        if segments.isEmpty {
            guard let archived, archived.totalSeconds > 0 else { return nil }
            return DailyScreenSummary(
                date: dateKey,
                totalSeconds: archived.totalSeconds,
                firstOnDate: Date(timeIntervalSince1970: archived.firstOnTS),
                lastOnDate: Date(timeIntervalSince1970: archived.lastOnTS),
                isCurrentlyOn: false,
                hasFreshStartOnDay: archived.hasFreshStartOnDay
            )
        }

        // Prefer fresh screen-on transitions (>= 30s if available) over an overnight midnight carryover tail,
        // so staying awake until 01:00 and starting work at 09:20 reports first screen-on as 09:20 rather than 00:00.
        let significant = segments.filter { ($0.end - $0.start) >= Self.noiseSegmentThresholdSeconds }
        let pool = significant.isEmpty ? segments : significant
        let freshPool = pool.filter(\.startedFreshOnDay)

        var firstTS = freshPool.first?.start ?? pool.first!.start
        let rawLastTS = pool.last!.end
        // Clamp exact next-midnight boundary to 23:59:00 so HH:mm displays 23:59 instead of 00:00.
        var lastTS = (rawLastTS >= nextMidnight.timeIntervalSince1970)
            ? (nextMidnight.timeIntervalSince1970 - 60)
            : rawLastTS
        var hasFresh = !freshPool.isEmpty

        if let archived, archived.totalSeconds > 0 {
            let liveArchived = ArchivedDailyScreen(
                totalSeconds: totalSeconds,
                firstOnTS: firstTS,
                lastOnTS: max(firstTS, lastTS),
                hasFreshStartOnDay: hasFresh
            )
            let merged = Self.mergeArchivedDaily(archived, liveArchived)
            totalSeconds = merged.totalSeconds
            firstTS = merged.firstOnTS
            lastTS = merged.lastOnTS
            hasFresh = merged.hasFreshStartOnDay
        }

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
            hasFreshStartOnDay: hasFresh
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
        guard yesterdayRec.clockOutMinutes == nil else { return nil }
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
        if ledger.records[todayKey]?.clockInMinutes != nil && ledger.records[todayKey]?.clockOutMinutes == nil {
            return true
        }
        return activeOvernightShift(at: now) != nil
    }

    /// Lightweight `O(log N + M)` summary for `menubar.render` and background `host.menubar.push`
    /// (avoids scanning 31 days of historical screen intervals and WFH fallback intervals).
    public func menuBarSummary(now: Date) -> MenuBarSummary {
        let currentMonth = YearMonth(date: now, calendar: calendar)
        let todayKey = AttendanceTime.dateKey(for: now, calendar: calendar)
        let effectiveIntervals = effectiveAttendanceScreenIntervals()
        let todaySnap = daySnapshot(
            for: todayKey,
            intervals: effectiveIntervals,
            includeFallback: false,
            now: now
        ) ?? DayAttendanceSnapshot(
            dateKey: todayKey,
            date: calendar.startOfDay(for: now),
            isToday: true,
            record: nil,
            screen: nil,
            liveWorkMinutes: nil,
            keystrokes: ledger.dailyKeystrokes[todayKey]
        )
        let activeOvernight = activeOvernightShift(at: now)

        let monthPrefix = currentMonth.id + "-"
        var completedDays = 0
        var totalWorkMinutes = 0
        for (key, rec) in ledger.records where key.hasPrefix(monthPrefix) && key <= todayKey {
            if let work = rec.completedWorkMinutes, shiftConflict(rec) == nil {
                completedDays += 1
                totalWorkMinutes += work
            }
        }
        let avgWork: Double? = completedDays > 0 ? Double(totalWorkMinutes) / Double(completedDays) : nil
        return MenuBarSummary(
            month: currentMonth,
            today: todaySnap,
            activeOvernight: activeOvernight,
            completedDays: completedDays,
            averageWorkMinutes: avgWork,
            isOfficeWifiScoped: isOfficeWifiScoped
        )
    }

    public func daySnapshot(for dateKey: String, now: Date) -> DayAttendanceSnapshot? {
        daySnapshot(for: dateKey, intervals: effectiveAttendanceScreenIntervals(), includeFallback: true, now: now)
    }

    private func daySnapshot(
        for dateKey: String,
        intervals: [ScreenOnInterval],
        includeFallback: Bool,
        now: Date
    ) -> DayAttendanceSnapshot? {
        guard let date = AttendanceTime.parseDateKey(dateKey, calendar: calendar) else { return nil }
        let todayKey = AttendanceTime.dateKey(for: now, calendar: calendar)
        let isToday = (dateKey == todayKey)
        let record = ledger.records[dateKey]
        let screen = dailyScreenSummary(for: dateKey, intervals: intervals, archivedWifiOnly: isOfficeWifiScoped, now: now)
        let fallbackScreen: DailyScreenSummary?
        if includeFallback && isOfficeWifiScoped && (screen == nil || (screen?.totalSeconds ?? 0) <= 0) {
            let local = dailyScreenSummary(for: dateKey, intervals: ledger.screenIntervals, archivedWifiOnly: false, now: now)
            fallbackScreen = (local?.totalSeconds ?? 0) > 0 ? local : nil
        } else {
            fallbackScreen = nil
        }
        let liveMinutes: Int?
        if isToday, record?.clockOutMinutes == nil, let clockIn = record?.clockInMinutes {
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
            keystrokes: ledger.dailyKeystrokes[dateKey], conflict: record.flatMap(shiftConflict)
        )
    }

    public func monthlySummary(
        for month: YearMonth,
        now: Date,
        includeFallbackScreens: Bool = true
    ) -> MonthlyAttendanceSummary {
        let todayKey = AttendanceTime.dateKey(for: now, calendar: calendar)
        let minuteBucket = Int64(now.timeIntervalSince1970 / 60.0)
        let cacheKey = MonthlyCacheKey(
            month: month,
            todayKey: todayKey,
            minuteBucket: minuteBucket,
            includeFallback: includeFallbackScreens,
            intervalsRev: intervalsRevision,
            viewRev: viewDataRevision
        )
        if let cached = cachedMonthlySummary, cached.key == cacheKey {
            return cached.value
        }

        let currentMonth = YearMonth(date: now, calendar: calendar)
        let isCurrentMonth = (month == currentMonth)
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

        // Pre-build chronological day boundaries for single-pass O(log N + D + K) batch screen summarization.
        var monthDays: [(day: Int, dateKey: String, dayStart: Date, nextMidnight: Date)] = []
        monthDays.reserveCapacity(totalDaysInMonth)
        for day in 1...totalDaysInMonth {
            let key = AttendanceTime.dateKey(year: month.year, month: month.month, day: day)
            guard let dayStart = AttendanceTime.parseDateKey(key, calendar: calendar),
                  let nextMidnight = calendar.date(byAdding: .day, value: 1, to: dayStart) else {
                continue
            }
            monthDays.append((day, key, dayStart, nextMidnight))
        }

        let orderedDayInputs = monthDays.map { ($0.dateKey, $0.dayStart, $0.nextMidnight) }
        let effectiveScreenByDay = batchDailyScreenSummaries(
            orderedDays: orderedDayInputs,
            intervals: effectiveIntervals,
            archivedWifiOnly: isOfficeWifiScoped,
            now: now
        )
        // Compute all-location screen summaries in a single pass only when office Wi-Fi is locked and caller needs
        // WFH fallback references or office-vs-non-office composition breakdown.
        let allLocationScreenByDay: [String: DailyScreenSummary]
        if isOfficeWifiScoped && includeFallbackScreens {
            allLocationScreenByDay = batchDailyScreenSummaries(
                orderedDays: orderedDayInputs,
                intervals: ledger.screenIntervals,
                archivedWifiOnly: false,
                now: now
            )
        } else {
            allLocationScreenByDay = [:]
        }

        let todaySnapshot: DayAttendanceSnapshot
        if isCurrentMonth, let todayEntry = monthDays.first(where: { $0.dateKey == todayKey }) {
            let record = ledger.records[todayKey]
            let screen = effectiveScreenByDay[todayKey]
            let fallback: DailyScreenSummary? = (includeFallbackScreens && isOfficeWifiScoped && (screen?.totalSeconds ?? 0) <= 0)
                ? allLocationScreenByDay[todayKey]
                : nil
            let liveMinutes = record?.clockOutMinutes != nil ? nil : record?.clockInMinutes.map { max(0, AttendanceTime.minutesOfDay(for: now, calendar: calendar) - $0) }
            todaySnapshot = DayAttendanceSnapshot(
                dateKey: todayKey,
                date: todayEntry.dayStart,
                isToday: true,
                record: record,
                screen: screen,
                fallbackScreen: fallback,
                liveWorkMinutes: liveMinutes,
                keystrokes: ledger.dailyKeystrokes[todayKey], conflict: record.flatMap(shiftConflict)
            )
        } else {
            todaySnapshot = daySnapshot(
                for: todayKey,
                intervals: effectiveIntervals,
                includeFallback: false,
                now: now
            ) ?? DayAttendanceSnapshot(
                dateKey: todayKey,
                date: calendar.startOfDay(for: now),
                isToday: true,
                record: nil,
                screen: nil,
                liveWorkMinutes: nil,
                keystrokes: ledger.dailyKeystrokes[todayKey]
            )
        }
        let activeOvernight = activeOvernightShift(at: now)

        var completedDays = 0
        var totalWorkMinutes = 0
        var screenDays = 0
        var totalScreenSeconds: TimeInterval = 0
        var totalAllLocationScreenSeconds: TimeInterval = 0
        var keystrokeDays = 0
        var totalKeystrokes = 0
        var peakDailyKeystrokes: Int?
        var fillableMissingDaysCount = 0
        var completedWorkdays = 0
        var activeOrPartialWorkdays = 0
        var otherWorkdays = 0
        var chartDays: [DayAttendanceSnapshot] = []
        var listDays: [DayAttendanceSnapshot] = []
        var workHoursSparkline: [Double] = []
        var workHoursSparklineLabels: [String] = []
        var keystrokesSparkline: [Double] = []
        var keystrokesSparklineLabels: [String] = []

        let minAutoFillDateKey = ledger.installedDateKey ?? todayKey
        for entry in monthDays where entry.day <= lastChartDay {
            let key = entry.dateKey
            let isToday = (key == todayKey)
            let record = ledger.records[key]
            let screen = effectiveScreenByDay[key]
            let fallbackScreen: DailyScreenSummary? = (includeFallbackScreens && isOfficeWifiScoped && (screen?.totalSeconds ?? 0) <= 0)
                ? allLocationScreenByDay[key]
                : nil
            let liveMinutes: Int? = (isToday && record?.clockInMinutes != nil && record?.clockOutMinutes == nil)
                ? max(0, AttendanceTime.minutesOfDay(for: now, calendar: calendar) - record!.clockInMinutes!)
                : nil
            let snap = DayAttendanceSnapshot(
                dateKey: key,
                date: entry.dayStart,
                isToday: isToday,
                record: record,
                screen: screen,
                fallbackScreen: fallbackScreen,
                liveWorkMinutes: liveMinutes,
                keystrokes: ledger.dailyKeystrokes[key], conflict: record.flatMap(shiftConflict)
            )

            if let work = snap.completedWorkMinutes {
                completedDays += 1
                totalWorkMinutes += work
            }
            if let allScreen = allLocationScreenByDay[key] {
                totalAllLocationScreenSeconds += allScreen.totalSeconds
            }

            var isFillableDay = false
            if let screen = snap.screen, screen.totalSeconds > 0 {
                screenDays += 1
                totalScreenSeconds += screen.totalSeconds
                if entry.day <= lastChartDay,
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
                    isFillableDay = true
                }
            }

            // Workday composition counts (custom workdays up to lastChartDay)
            if entry.day <= lastChartDay && isWorkday(entry.dayStart) {
                if snap.completedWorkMinutes != nil {
                    completedWorkdays += 1
                } else if snap.isWorking || (snap.record != nil && !(snap.record?.isEmpty ?? true)) {
                    activeOrPartialWorkdays += 1
                } else if !isFillableDay {
                    otherWorkdays += 1
                }
            }

            if let keys = snap.keystrokes, keys > 0 {
                keystrokeDays += 1
                totalKeystrokes += keys
                peakDailyKeystrokes = max(peakDailyKeystrokes ?? 0, keys)
                if entry.day <= lastChartDay {
                    keystrokesSparkline.append(Double(keys))
                    keystrokesSparklineLabels.append(String(format: "%02d-%02d", month.month, entry.day))
                }
            }

            if entry.day <= lastChartDay {
                chartDays.append(snap)
                if let workMins = snap.completedWorkMinutes {
                    workHoursSparkline.append((Double(workMins) / 60.0 * 100.0).rounded() / 100.0)
                    workHoursSparklineLabels.append(String(format: "%02d-%02d", month.month, entry.day))
                }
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

        let officeMinutes = Int((totalScreenSeconds / 60.0).rounded())
        let allMinutes = Int((totalAllLocationScreenSeconds / 60.0).rounded())
        let nonOfficeMinutes = isOfficeWifiScoped ? max(0, allMinutes - officeMinutes) : 0
        let composition = MonthCompositionSummary(
            officeScreenMinutes: isOfficeWifiScoped ? officeMinutes : 0,
            nonOfficeScreenMinutes: nonOfficeMinutes,
            completedWorkdays: completedWorkdays,
            activeOrPartialWorkdays: activeOrPartialWorkdays,
            fillableWorkdays: fillableMissingDaysCount,
            otherWorkdays: otherWorkdays
        )

        let built = MonthlyAttendanceSummary(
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
            chartDays: chartDays,
            composition: composition,
            workHoursSparkline: workHoursSparkline,
            workHoursSparklineLabels: workHoursSparklineLabels,
            keystrokesSparkline: keystrokesSparkline,
            keystrokesSparklineLabels: keystrokesSparklineLabels
        )
        cachedMonthlySummary = (cacheKey, built)
        return built
    }

    /// Single-pass `O(log N + D + K)` recent multi-month daily trend (up to 90 days for Host v2.8 `bars`).
    public func trendDays(lastDays: Int = 90, now: Date) -> [TrendDayPoint] {
        let count = min(120, max(7, lastDays))
        let todayStart = calendar.startOfDay(for: now)
        let todayKey = AttendanceTime.dateKey(for: now, calendar: calendar)
        let minuteBucket = Int64(now.timeIntervalSince1970 / 60.0)
        let cacheKey = TrendCacheKey(
            count: count,
            todayKey: todayKey,
            minuteBucket: minuteBucket,
            intervalsRev: intervalsRevision,
            viewRev: viewDataRevision
        )
        if let cached = cachedTrendDays, cached.key == cacheKey {
            return cached.value
        }
        guard let startDay = calendar.date(byAdding: .day, value: -(count - 1), to: todayStart) else {
            return []
        }

        var ordered: [(dateKey: String, dayStart: Date, nextMidnight: Date)] = []
        ordered.reserveCapacity(count)
        for offset in 0..<count {
            guard let dayStart = calendar.date(byAdding: .day, value: offset, to: startDay),
                  let nextMidnight = calendar.date(byAdding: .day, value: 1, to: dayStart) else {
                continue
            }
            let key = AttendanceTime.dateKey(for: dayStart, calendar: calendar)
            ordered.append((key, dayStart, nextMidnight))
        }

        let effectiveIntervals = effectiveAttendanceScreenIntervals()
        let screenByDay = batchDailyScreenSummaries(
            orderedDays: ordered,
            intervals: effectiveIntervals,
            archivedWifiOnly: isOfficeWifiScoped,
            now: now
        )

        let built: [TrendDayPoint] = ordered.map { item in
            let isToday = (item.dateKey == todayKey)
            let rec = ledger.records[item.dateKey]
            let isWorking = isToday && rec?.clockInMinutes != nil && rec?.clockOutMinutes == nil
            let effectiveWork: Int?
            if isWorking, let clockIn = rec?.clockInMinutes {
                effectiveWork = max(0, AttendanceTime.minutesOfDay(for: now, calendar: calendar) - clockIn)
            } else {
                effectiveWork = rec?.completedWorkMinutes
            }
            return TrendDayPoint(
                dateKey: item.dateKey,
                date: item.dayStart,
                isToday: isToday,
                isWorking: isWorking,
                effectiveWorkMinutes: effectiveWork,
                clockOutMinutes: rec?.clockOutMinutes,
                screen: screenByDay[item.dateKey],
                keystrokes: ledger.dailyKeystrokes[item.dateKey]
            )
        }
        cachedTrendDays = (cacheKey, built)
        return built
    }

    /// Single-pass `O(log N + W*7 + K)` 16-week attendance rhythm heatmap aligned to ISO Monday.
    // The new grid starts on Sunday. One batched query covers all visible dates,
    // including the extra leading Sunday when the legacy Monday grid ends midweek.
    func workCalendar(now: Date, compact: Bool) -> [(DayAttendanceSnapshot, Bool)] {
        let today = calendar.startOfDay(for: now)
        let first = compact ? -29 : -(105 + calendar.component(.weekday, from: today) - 1)
        let screens = compact ? [:] : Dictionary(uniqueKeysWithValues: heatmapDays(weeks: 17, now: now).compactMap { cell in
            cell.screen.map { (cell.dateKey, $0) }
        })
        let overnight = activeOvernightShift(at: now)?.dateKey
        let earliest = ledger.installedDateKey ?? AttendanceTime.dateKey(for: now, calendar: calendar)
        return (first..<(first + (compact ? 30 : 112))).compactMap { offset in
            guard let date = calendar.date(byAdding: .day, value: offset, to: today) else { return nil }
            let key = AttendanceTime.dateKey(for: date, calendar: calendar)
            let rec = ledger.records[key]
            let live = offset == 0 && rec?.clockOutMinutes == nil ? rec?.clockInMinutes.map { max(0,AttendanceTime.minutesOfDay(for: now, calendar: calendar) - $0) } : nil
            let day = DayAttendanceSnapshot(dateKey:key,date:date,isToday:offset == 0,record:rec,screen:screens[key],
                                            fallbackScreen:nil,liveWorkMinutes:live,keystrokes:ledger.dailyKeystrokes[key],conflict:rec.flatMap(shiftConflict))
            let missing = !compact && offset <= 0 && calendar.isDate(date, equalTo: now, toGranularity: .month) && screens[key] != nil && proposedAutoFillRecord(
                dateKey:key,dayDate:date,screen:screens[key],isToday:offset == 0,activeOvernightDateKey:overnight,
                minAllowedDateKey:earliest,now:now) != nil
            return (day, missing)
        }
    }

    public func heatmapDays(weeks: Int = 16, now: Date) -> [HeatmapDayCell] {
        let clampedWeeks = min(52, max(4, weeks))
        let todayStart = calendar.startOfDay(for: now)
        let todayKey = AttendanceTime.dateKey(for: now, calendar: calendar)
        let minuteBucket: Int64 = hasActiveLiveShift(at: now) ? Int64(now.timeIntervalSince1970 / 60.0) : 0
        let cacheKey = HeatmapCacheKey(
            weeks: clampedWeeks,
            todayKey: todayKey,
            minuteBucket: minuteBucket,
            intervalsRev: intervalsRevision,
            viewRev: viewDataRevision
        )
        if let cached = cachedHeatmap, cached.key == cacheKey {
            return cached.value
        }
        // ISO Monday offset: weekday 1 = Sun (offset 6), 2 = Mon (0), ..., 7 = Sat (5).
        let weekday = calendar.component(.weekday, from: todayStart)
        let daysSinceMonday = (weekday + 5) % 7
        guard let thisMonday = calendar.date(byAdding: .day, value: -daysSinceMonday, to: todayStart),
              let gridStart = calendar.date(byAdding: .day, value: -(clampedWeeks - 1) * 7, to: thisMonday) else {
            return []
        }

        var ordered: [(dateKey: String, dayStart: Date, nextMidnight: Date)] = []
        ordered.reserveCapacity(clampedWeeks * 7)
        var cursor = gridStart
        while cursor <= todayStart {
            guard let nextMidnight = calendar.date(byAdding: .day, value: 1, to: cursor) else { break }
            ordered.append((AttendanceTime.dateKey(for: cursor, calendar: calendar), cursor, nextMidnight))
            cursor = nextMidnight
        }

        let effectiveIntervals = effectiveAttendanceScreenIntervals()
        let screenByDay = batchDailyScreenSummaries(
            orderedDays: ordered,
            intervals: effectiveIntervals,
            archivedWifiOnly: isOfficeWifiScoped,
            now: now
        )

        let built: [HeatmapDayCell] = ordered.map { item in
            let isToday = (item.dateKey == todayKey)
            let rec = ledger.records[item.dateKey]
            let workMinutes: Int?
            if isToday, rec?.clockOutMinutes == nil, let clockIn = rec?.clockInMinutes {
                workMinutes = max(0, AttendanceTime.minutesOfDay(for: now, calendar: calendar) - clockIn)
            } else {
                workMinutes = rec?.completedWorkMinutes
            }
            let screen = screenByDay[item.dateKey]
            let activeMinutes = workMinutes ?? (screen.map { $0.totalMinutes > 0 ? $0.totalMinutes : 0 } ?? 0)
            let hours = (Double(activeMinutes) / 60.0 * 100.0).rounded() / 100.0
            let level: Int
            if activeMinutes <= 0 {
                level = 0
            } else if activeMinutes < 360 { // < 6h
                level = 1
            } else if activeMinutes < 510 { // 6h - 8.5h
                level = 2
            } else if activeMinutes < 630 { // 8.5h - 10.5h
                level = 3
            } else { // >= 10.5h
                level = 4
            }
            return HeatmapDayCell(
                dateKey: item.dateKey,
                date: item.dayStart,
                isToday: isToday,
                workMinutes: workMinutes,
                screen: screen,
                level: level,
                hoursValue: hours
            )
        }
        cachedHeatmap = (cacheKey, built)
        return built
    }

    /// Generates an RFC 4180 UTF-8 BOM CSV ledger for `month` (Excel/Numbers-friendly, bilingual headers).
    public func exportMonthlyCSV(for month: YearMonth, now: Date, locale: AttendanceLocale) -> String {
        let summary = monthlySummary(for: month, now: now, includeFallbackScreens: false)
        let screenHeader = summary.isOfficeWifiScoped
            ? locale.t("在司亮屏(h)", "Office Screen (h)")
            : locale.t("亮屏时长(h)", "Screen On (h)")
        let header = [
            locale.t("日期", "Date"),
            locale.t("星期", "Weekday"),
            locale.t("上班", "Clock In"),
            locale.t("下班", "Clock Out"),
            locale.t("工时(h)", "Work Hours (h)"),
            locale.t("首次亮屏", "First Screen"),
            locale.t("末次亮屏", "Last Screen"),
            screenHeader,
            locale.t("键盘敲击", "Keystrokes"),
        ]

        var lines: [String] = [header.map(Self.csvEscape).joined(separator: ",")]
        let weekdaysZh = ["周日", "周一", "周二", "周三", "周四", "周五", "周六"]
        let weekdaysEn = ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"]

        for day in summary.chartDays {
            let wd = max(1, min(7, calendar.component(.weekday, from: day.date)))
            let weekdayText = locale.isEnglish ? weekdaysEn[wd - 1] : weekdaysZh[wd - 1]
            let inText = day.record?.clockInMinutes.map { AttendanceTime.formatFormMinutes($0) } ?? ""
            let outText = day.record?.clockOutMinutes.map { AttendanceTime.formatFormMinutes($0) } ?? ""
            let workText = day.effectiveWorkMinutes.map { String(format: "%.2f", Double($0) / 60.0) } ?? ""
            let firstScreen = day.screen.map { AttendanceTime.formatClockDate($0.firstOnDate, calendar: calendar) } ?? ""
            let lastScreen = day.screen.map { AttendanceTime.formatClockDate($0.lastOnDate, calendar: calendar) } ?? ""
            let screenHours = day.screen.map { String(format: "%.2f", $0.totalSeconds / 3600.0) } ?? ""
            let keysText = day.keystrokes.map(String.init) ?? ""

            let row = [day.dateKey, weekdayText, inText, outText, workText, firstScreen, lastScreen, screenHours, keysText]
            lines.append(row.map(Self.csvEscape).joined(separator: ","))
        }

        let avgWorkText = summary.averageWorkMinutes.map { String(format: "%.2f", $0 / 60.0) } ?? ""
        let totalWorkText = summary.completedDays > 0 ? String(format: "%.2f", Double(summary.totalWorkMinutes) / 60.0) : ""
        let totalScreenText = summary.totalScreenSeconds > 0 ? String(format: "%.2f", summary.totalScreenSeconds / 3600.0) : ""
        let totalKeysText = summary.totalKeystrokes > 0 ? String(summary.totalKeystrokes) : ""
        let summaryRow = [
            locale.t("月度汇总 (\(summary.month.id))", "Monthly Summary (\(summary.month.id))"),
            locale.t("已结算 \(summary.completedDays) 天", "\(summary.completedDays) settled"),
            "",
            locale.t("月均 \(avgWorkText)h", "Avg \(avgWorkText)h"),
            totalWorkText,
            "",
            "",
            totalScreenText,
            totalKeysText,
        ]
        lines.append(summaryRow.map(Self.csvEscape).joined(separator: ","))

        return "\u{FEFF}" + lines.joined(separator: "\r\n") + "\r\n"
    }

    private static func csvEscape(_ field: String) -> String {
        if field.contains(",") || field.contains("\"") || field.contains("\n") || field.contains("\r") {
            return "\"\(field.replacingOccurrences(of: "\"", with: "\"\""))\""
        }
        return field
    }
}
