import Darwin
import Foundation

/// Resident JSON-RPC 2.0 stdio server for `com.aibro.plugin.attendance` (考勤助手).
///
/// Concurrency guarantees:
/// - Stdin loop handles `plugin.shutdown` immediately so host teardown never stalls.
/// - Live CoreGraphics screen probe runs every 15s (<1ms, zero subprocesses) on `workQueue`.
/// - Historical macOS unified log backfill (`OSLogStore` + `pmset` fallback) runs asynchronously on
///   a separate low-priority `backfillQueue` so handshake and UI RPCs respond immediately.
public final class AttendanceServer: @unchecked Sendable {
    public typealias LineWriter = @Sendable ([String: Any]) -> Void

    private let writeLock = NSLock()
    private let stateLock = NSLock()
    private let workQueue = DispatchQueue(label: "com.aibro.plugin.attendance.work", qos: .utility)
    private let backfillQueue = DispatchQueue(label: "com.aibro.plugin.attendance.backfill", qos: .utility)

    private let store: AttendanceStore
    private let screenProbe: any ScreenStateProbing
    private let keyboardProbe: any KeyboardCounterProbing
    private let logBackfiller: any ScreenLogBackfilling
    private let customWriter: LineWriter?
    private let enableTimers: Bool

    private var locale: AttendanceLocale = .zhHans
    private var selectedMonth: YearMonth
    private var lastObservedDateKey: String
    private var lastObservedMonth: YearMonth
    private var banner: StatusBanner?
    private var lastAutoFillUndo: [String: DailyAttendanceRecord?]?
    private var sampleTimer: DispatchSourceTimer?
    private var backfillInFlight = false
    private var lastBackfillAttemptAt: Date = .distantPast
    private var lastMinuteBucket: Int = -1
    private var isShuttingDown = false

    public init(
        calendar: Calendar = .current,
        screenProbe: (any ScreenStateProbing)? = nil,
        keyboardProbe: (any KeyboardCounterProbing)? = nil,
        logBackfiller: (any ScreenLogBackfilling)? = nil,
        writer: LineWriter? = nil,
        enableTimers: Bool = true,
        installedDateKey: String? = nil,
        now: Date = .now
    ) {
        self.store = AttendanceStore(calendar: calendar)
        if let installedDateKey {
            self.store.setInstalledDateKey(installedDateKey)
        }
        self.screenProbe = screenProbe ?? CoreGraphicsScreenProbe()
        self.keyboardProbe = keyboardProbe ?? CoreGraphicsKeyboardProbe()
        self.logBackfiller = logBackfiller ?? MacOSScreenLogBackfiller()
        self.customWriter = writer
        self.enableTimers = enableTimers
        self.selectedMonth = YearMonth(date: now, calendar: calendar)
        self.lastObservedDateKey = AttendanceTime.dateKey(for: now, calendar: calendar)
        self.lastObservedMonth = YearMonth(date: now, calendar: calendar)
    }

    public func run() {
        while let line = readLine(strippingNewline: true) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty,
                  let data = trimmed.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                continue
            }
            if (object["method"] as? String) == "plugin.shutdown" {
                beginShutdown()
                break
            }
            let box = UncheckedJSONBox(object)
            workQueue.async { [weak self] in
                self?.handleMessage(box.value)
            }
        }
        beginShutdown()
    }

    /// Synchronous message entrypoint for unit tests and deterministic protocol checks.
    public func handleMessageSync(_ message: [String: Any], now: Date = .now) {
        handleMessage(message, now: now)
    }

    /// Runs a synchronous historical screen-on backfill (used by tests or explicit sync).
    public func runBackfillSync(now: Date = .now, fullLookback: Bool = false) {
        let isOn = screenProbe.isScreenActivelyOn()
        let needsUpgrade = stateLock.withLock { store.needsBackfillUpgrade }
        let since = computeBackfillStart(now: now, fullLookback: fullLookback || needsUpgrade)
        let intervals = logBackfiller.collectIntervals(since: since, until: now, isCurrentlyOn: isOn)
        let changed = stateLock.withLock {
            store.mergeBackfillIntervals(
                intervals,
                windowStart: since,
                through: now,
                replaceWindow: needsUpgrade
            )
        }
        if changed {
            pushUpdates(now: now, target: "all")
        }
    }

    private func beginShutdown() {
        stopTimer()
        let keyReading = keyboardProbe.currentReading()
        let now = Date()
        stateLock.withLock {
            if let keyReading {
                _ = store.recordKeyboardSample(keyReading, at: now)
            }
            isShuttingDown = true
            store.flushIfDirty(force: true)
        }
    }

    private func handleMessage(_ message: [String: Any], now: Date = .now) {
        guard !stateLock.withLock({ isShuttingDown }) else { return }
        guard let method = message["method"] as? String else { return }
        let requestID = message["id"]
        let params = message["params"] as? [String: Any] ?? [:]

        switch method {
        case "plugin.handshake":
            let incomingLocale = AttendanceLocale(raw: params["locale"] as? String)
            let dataDirectory = params["dataDirectory"] as? String
            let loadWarning: String? = stateLock.withLock {
                locale = incomingLocale
                let currentMonth = YearMonth(date: now, calendar: store.calendar)
                selectedMonth = currentMonth
                lastObservedMonth = currentMonth
                lastObservedDateKey = AttendanceTime.dateKey(for: now, calendar: store.calendar)
                return store.configure(dataDirectory: dataDirectory, now: now)
            }

            // Record an immediate live display + anonymous keyboard counter sample (<1ms).
            let isOn = screenProbe.isScreenActivelyOn()
            let keyReading = keyboardProbe.currentReading()
            stateLock.withLock {
                _ = store.recordLiveScreenSample(isScreenOn: isOn, at: now)
                if let keyReading {
                    _ = store.recordKeyboardSample(keyReading, at: now)
                }
                lastMinuteBucket = Int(now.timeIntervalSince1970 / 60)
            }

            sendResponse(id: requestID, result: [
                "protocolVersion": 1,
                "pluginID": AttendancePresenter.pluginID,
                "pluginVersion": AttendancePresenter.pluginVersion,
                "capabilities": ["companion", "ui.page", "ui.popover", "host.events"],
            ])

            if let loadWarning {
                sendLog(level: "warning", message: loadWarning)
            }
            sendLog(
                level: "info",
                message: incomingLocale.t(
                    "考勤助手 v\(AttendancePresenter.pluginVersion) 已就绪",
                    "Attendance v\(AttendancePresenter.pluginVersion) ready"
                )
            )
            pushUpdates(now: now, target: "all")

            if enableTimers {
                triggerAsyncBackfill(now: now, fullLookback: true)
                startTimer()
            }

        case "plugin.localeChanged":
            let incomingLocale = AttendanceLocale(raw: params["locale"] as? String)
            stateLock.withLock { locale = incomingLocale }
            pushUpdates(now: now, target: "all")

        case "plugin.optionsChanged":
            pushUpdates(now: now, target: "all")

        case "menubar.render":
            sampleLiveScreen(now: now, shouldPush: false)
            let payload = stateLock.withLock { () -> [String: Any] in
                let summary = store.monthlySummary(for: YearMonth(date: now, calendar: store.calendar), now: now)
                return AttendancePresenter.menuBarPayload(summary: summary, locale: locale, calendar: store.calendar)
            }
            sendResponse(id: requestID, result: payload)

        case "popover.render":
            sampleLiveScreen(now: now, shouldPush: false)
            let doc = stateLock.withLock { () -> [String: Any] in
                syncCalendarRolloverLocked(now: now)
                let summary = store.monthlySummary(for: YearMonth(date: now, calendar: store.calendar), now: now)
                return AttendancePresenter.popoverDocument(
                    summary: summary,
                    banner: banner,
                    locale: locale,
                    calendar: store.calendar
                )
            }
            sendResponse(id: requestID, result: doc)

        case "page.render":
            let forceRefresh = (params["forceRefresh"] as? Bool) == true
            sampleLiveScreen(now: now, shouldPush: false)
            if forceRefresh {
                if enableTimers {
                    triggerAsyncBackfill(now: now, fullLookback: true)
                }
                pushUpdates(now: now, target: "popover")
            }
            let doc = buildCurrentPageDocument(now: now)
            sendResponse(id: requestID, result: doc)

        case "page.action":
            handlePageAction(requestID: requestID, params: params, now: now)

        case "plugin.shutdown":
            beginShutdown()

        default:
            if let requestID {
                sendError(id: requestID, code: -32601, message: "Unsupported method: \(method)")
            }
        }
    }

    private func handlePageAction(requestID: Any?, params: [String: Any], now: Date) {
        let actionID = params["actionId"] as? String ?? ""
        let payload = params["payload"] as? [String: Any] ?? [:]

        switch actionID {
        case "punch":
            let (outcome, loc) = stateLock.withLock { () -> (PunchOutcome, AttendanceLocale) in
                syncCalendarRolloverLocked(now: now)
                let result = store.punch(now: now)
                selectedMonth = YearMonth(date: now, calendar: store.calendar)
                lastAutoFillUndo = nil
                if result.kind == .overnightClockOut {
                    let inText = result.record.clockInMinutes.map { AttendanceTime.formatClockMinutes($0, locale: locale) } ?? "—"
                    let outText = result.record.clockOutMinutes.map { AttendanceTime.formatClockMinutes($0, locale: locale) } ?? "—"
                    banner = StatusBanner(
                        title: locale.t("已记入昨日跨夜打卡", "Recorded Overnight Punch"),
                        message: locale.t(
                            "\(result.record.date) \(inText)–\(outText)（次日 05:00 前自动归入昨日班次）。",
                            "\(result.record.date) \(inText)–\(outText) (punches before 05:00 extend yesterday's shift)."
                        ),
                        tone: "neutral"
                    )
                } else if result.kind == .unchanged && result.record.clockOutMinutes == nil,
                          let inMins = result.record.clockInMinutes {
                    let inText = AttendanceTime.formatClockMinutes(inMins, locale: locale)
                    banner = StatusBanner(
                        title: locale.t("今日已在 \(inText) 打卡上班", "Already punched in at \(inText)"),
                        message: locale.t(
                            "当日在岗时长会持续实时统计；跨分钟后再次点击「打卡」会更新末卡时间，次日按首末自动结算。",
                            "Live work hours keep counting all day; punch again later to update your latest punch for next-day settlement."
                        ),
                        tone: "neutral"
                    )
                } else {
                    banner = nil
                }
                return (result, locale)
            }
            let rec = outcome.record
            let punchText = AttendanceTime.formatClockMinutes(outcome.punchMinutes, locale: loc)
            let inText = rec.clockInMinutes.map { AttendanceTime.formatClockMinutes($0, locale: loc) } ?? "—"
            let outText = rec.clockOutMinutes.map { AttendanceTime.formatClockMinutes($0, locale: loc) } ?? "—"
            switch outcome.kind {
            case .clockedIn:
                sendLog(level: "info", message: loc.t("已打卡上班：\(rec.date) \(punchText)", "Punched in: \(rec.date) \(punchText)"))
            case .clockedOut:
                sendLog(level: "info", message: loc.t("已更新下班打卡：\(rec.date) \(inText)–\(outText)", "Updated clock-out: \(rec.date) \(inText)–\(outText)"))
            case .extendedEarlierIn:
                sendLog(level: "info", message: loc.t("已更新最早打卡：\(rec.date) \(inText)–\(outText)", "Updated earliest punch: \(rec.date) \(inText)–\(outText)"))
            case .overnightClockOut:
                sendLog(level: "info", message: loc.t("已更新跨夜下班打卡：\(rec.date) \(inText)–\(outText)", "Updated overnight clock-out: \(rec.date) \(inText)–\(outText)"))
            case .unchanged:
                sendLog(level: "info", message: loc.t("今日已记录：\(rec.date) \(inText)–\(outText)", "Punch unchanged: \(rec.date) \(inText)–\(outText)"))
            }
            pushUpdates(now: now, target: "popover")
            sendResponse(id: requestID, result: buildCurrentPageDocument(now: now))

        case "clock-in":
            let (rec, loc) = stateLock.withLock { () -> (DailyAttendanceRecord, AttendanceLocale) in
                let updated = store.clockIn(now: now)
                selectedMonth = YearMonth(date: now, calendar: store.calendar)
                banner = nil
                lastAutoFillUndo = nil
                return (updated, locale)
            }
            if let inMins = rec.clockInMinutes {
                let timeStr = AttendanceTime.formatClockMinutes(inMins, locale: loc)
                sendLog(level: "info", message: loc.t("已记录上班打卡：\(rec.date) \(timeStr)", "Clocked in: \(rec.date) \(timeStr)"))
            }
            pushUpdates(now: now, target: "popover")
            sendResponse(id: requestID, result: buildCurrentPageDocument(now: now))

        case "clock-out":
            let (rec, loc) = stateLock.withLock { () -> (DailyAttendanceRecord, AttendanceLocale) in
                let updated = store.clockOut(now: now)
                selectedMonth = YearMonth(date: now, calendar: store.calendar)
                banner = nil
                lastAutoFillUndo = nil
                return (updated, locale)
            }
            if let outMins = rec.clockOutMinutes {
                let timeStr = AttendanceTime.formatClockMinutes(outMins, locale: loc)
                sendLog(level: "info", message: loc.t("已记录下班打卡：\(rec.date) \(timeStr)", "Clocked out: \(rec.date) \(timeStr)"))
            }
            pushUpdates(now: now, target: "popover")
            sendResponse(id: requestID, result: buildCurrentPageDocument(now: now))

        case "auto-fill-missing":
            let requestedMonth = (payload["month"] as? String).flatMap(YearMonth.init(id:))
            let (result, loc, targetMonth) = stateLock.withLock { () -> (AutoFillResult, AttendanceLocale, YearMonth) in
                syncCalendarRolloverLocked(now: now)
                let current = YearMonth(date: now, calendar: store.calendar)
                let month: YearMonth
                if let requestedMonth, requestedMonth <= current {
                    month = requestedMonth
                } else {
                    month = selectedMonth
                }
                let res = store.autoFillMissingFromScreen(in: month, now: now)
                if res.filledDays > 0 {
                    lastAutoFillUndo = res.previousRecords
                    banner = StatusBanner(
                        title: locale.t("已完成一键补考勤", "Missing Attendance Filled"),
                        message: locale.t(
                            "已按首末亮屏补齐 \(res.filledDays) 个工作日空白考勤（仅含安装日起有效亮屏 ≥15 分钟的工作日，已跳过周末、已清除日期与已有打卡）。",
                            "Filled \(res.filledDays) workday(s) with ≥15m screen time since install (weekends, cleared days & existing punches skipped)."
                        ),
                        tone: "success",
                        actionID: "undo-auto-fill",
                        actionTitle: locale.t("撤销", "Undo")
                    )
                } else {
                    lastAutoFillUndo = nil
                    let sinceLabel = store.installedDateKey ?? AttendanceTime.dateKey(for: now, calendar: store.calendar)
                    banner = StatusBanner(
                        title: locale.t("无需补充", "Nothing to Fill"),
                        message: locale.t(
                            "自安装日（\(sinceLabel)）起，当前月份满足条件（有效亮屏 ≥15 分钟）的工作日均已打卡（安装前、周末与已清除日期不参与补齐）。",
                            "All eligible workdays (≥15m active screen time) since install (\(sinceLabel)) are already logged (pre-install, weekends & cleared days skipped)."
                        ),
                        tone: "neutral"
                    )
                }
                return (res, locale, month)
            }
            if result.filledDays > 0 {
                sendLog(
                    level: "info",
                    message: loc.t(
                        "一键补考勤（\(targetMonth.id)）：补齐 \(result.filledDays) 天（上班 \(result.filledClockIns) 项，下班 \(result.filledClockOuts) 项）",
                        "Auto-filled \(targetMonth.id): \(result.filledDays) day(s) (\(result.filledClockIns) clock-in, \(result.filledClockOuts) clock-out)"
                    )
                )
                pushUpdates(now: now, target: "all")
            }
            sendResponse(id: requestID, result: buildCurrentPageDocument(now: now))

        case "undo-auto-fill":
            let (restoredCount, loc) = stateLock.withLock { () -> (Int, AttendanceLocale) in
                guard let snapshot = lastAutoFillUndo else {
                    banner = nil
                    return (0, locale)
                }
                store.restoreRecords(snapshot)
                lastAutoFillUndo = nil
                banner = nil
                return (snapshot.count, locale)
            }
            if restoredCount > 0 {
                sendLog(level: "info", message: loc.t("已撤销一键补考勤（恢复 \(restoredCount) 天）", "Undid auto-fill (\(restoredCount) day(s) restored)"))
                pushUpdates(now: now, target: "all")
            }
            sendResponse(id: requestID, result: buildCurrentPageDocument(now: now))

        case "prev-month":
            stateLock.withLock {
                selectedMonth = selectedMonth.previous()
                banner = nil
                lastAutoFillUndo = nil
            }
            sendResponse(id: requestID, result: buildCurrentPageDocument(now: now))

        case "next-month":
            let current = YearMonth(date: now, calendar: store.calendar)
            stateLock.withLock {
                let candidate = selectedMonth.next()
                selectedMonth = candidate <= current ? candidate : current
                banner = nil
                lastAutoFillUndo = nil
            }
            sendResponse(id: requestID, result: buildCurrentPageDocument(now: now))

        case "current-month":
            stateLock.withLock {
                selectedMonth = YearMonth(date: now, calendar: store.calendar)
                banner = nil
                lastAutoFillUndo = nil
            }
            sendResponse(id: requestID, result: buildCurrentPageDocument(now: now))

        case "dismiss-banner":
            stateLock.withLock {
                banner = nil
                lastAutoFillUndo = nil
            }
            sendResponse(id: requestID, result: buildCurrentPageDocument(now: now))

        case "edit-any-day":
            handleEditAction(requestID: requestID, payload: payload, explicitDate: nil, now: now)

        default:
            if actionID == "edit-day" || actionID.hasPrefix("edit-day-") {
                let explicitDate = payload["date"] as? String
                    ?? (actionID.hasPrefix("edit-day-") ? String(actionID.dropFirst("edit-day-".count)) : nil)
                handleEditAction(requestID: requestID, payload: payload, explicitDate: explicitDate, now: now)
            } else {
                sendResponse(id: requestID, result: buildCurrentPageDocument(now: now))
            }
        }
    }

    private func handleEditAction(
        requestID: Any?,
        payload: [String: Any],
        explicitDate: String?,
        now: Date
    ) {
        let values = payload["values"] as? [String: Any] ?? payload
        let dateRaw = (explicitDate ?? (values["date"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let clockInRaw = (values["clockIn"] as? String) ?? ""
        let clockOutRaw = (values["clockOut"] as? String) ?? ""
        let useScreenTimes = boolValue(values["useScreenTimes"])
        let clearRecord = boolValue(values["clearRecord"])

        let (result, loc) = stateLock.withLock { () -> (Result<DailyAttendanceRecord?, AttendanceEditError>, AttendanceLocale) in
            let res = store.editDay(
                dateRaw: dateRaw,
                clockInRaw: clockInRaw,
                clockOutRaw: clockOutRaw,
                useScreenTimes: useScreenTimes,
                clearRecord: clearRecord,
                now: now
            )
            switch res {
            case .success:
                banner = nil
                lastAutoFillUndo = nil
                if let canonical = AttendanceTime.parseDateKey(dateRaw, calendar: store.calendar) {
                    let targetMonth = YearMonth(date: canonical, calendar: store.calendar)
                    let current = YearMonth(date: now, calendar: store.calendar)
                    if targetMonth <= current {
                        selectedMonth = targetMonth
                    }
                }
            case let .failure(err):
                banner = StatusBanner(
                    title: locale.t("无法保存考勤修改", "Could Not Save Edit"),
                    message: err.localizedMessage(locale: locale),
                    tone: "warning"
                )
            }
            return (res, locale)
        }

        if case let .success(updated) = result {
            if let updated {
                sendLog(level: "info", message: loc.t("已修改考勤：\(updated.date)", "Updated attendance: \(updated.date)"))
            } else {
                sendLog(level: "info", message: loc.t("已清除考勤记录：\(dateRaw)", "Cleared attendance: \(dateRaw)"))
            }
            pushUpdates(now: now, target: "popover")
        }

        sendResponse(id: requestID, result: buildCurrentPageDocument(now: now))
    }

    // MARK: - Background Sampling & Backfill

    private func sampleLiveScreen(now: Date, shouldPush: Bool) {
        let isOn = screenProbe.isScreenActivelyOn()
        let keyReading = keyboardProbe.currentReading()
        let (dateChanged, stateTransitioned, keystrokeDelta, minuteChanged, isWorking) = stateLock.withLock { () -> (Bool, Bool, Int, Bool, Bool) in
            let rolledOver = syncCalendarRolloverLocked(now: now)
            let transitioned = store.recordLiveScreenSample(isScreenOn: isOn, at: now)
            let delta = keyReading.map { store.recordKeyboardSample($0, at: now) } ?? 0
            store.flushIfDirty(now: now, minInterval: 60)
            let bucket = Int(now.timeIntervalSince1970 / 60)
            let minuteChanged = bucket != lastMinuteBucket
            if shouldPush {
                lastMinuteBucket = bucket
            }
            let working = store.hasActiveLiveShift(at: now)
            return (rolledOver, transitioned, delta, minuteChanged, working)
        }
        if shouldPush && (dateChanged || stateTransitioned || keystrokeDelta > 0 || (minuteChanged && (isWorking || isOn))) {
            pushUpdates(now: now, target: "all")
        }
    }

    @discardableResult
    private func syncCalendarRolloverLocked(now: Date) -> Bool {
        let todayKey = AttendanceTime.dateKey(for: now, calendar: store.calendar)
        let currentMonth = YearMonth(date: now, calendar: store.calendar)
        let dateChanged = (todayKey != lastObservedDateKey)
        if currentMonth != lastObservedMonth {
            if selectedMonth == lastObservedMonth {
                selectedMonth = currentMonth
            }
            lastObservedMonth = currentMonth
        }
        if selectedMonth > currentMonth {
            selectedMonth = currentMonth
        }
        lastObservedDateKey = todayKey
        return dateChanged
    }

    private func computeBackfillStart(now: Date, fullLookback: Bool) -> Date {
        let (lastWatermark, calendar) = stateLock.withLock { (store.lastBackfillTimestamp, store.calendar) }
        if !fullLookback, let lastWatermark {
            return Date(timeIntervalSince1970: max(0, lastWatermark - 120))
        }
        // Look back to at least 2 days before the start of the current month (capped at 35 days)
        // so overnight transitions entering day 1 of the month are captured cleanly.
        let monthStart = YearMonth(date: now, calendar: calendar).firstDayDate(calendar: calendar) ?? now
        let twoDaysBeforeMonth = calendar.date(byAdding: .day, value: -2, to: monthStart) ?? monthStart
        let thirtyFiveDaysAgo = now.addingTimeInterval(-35 * 86_400)
        return max(thirtyFiveDaysAgo, min(twoDaysBeforeMonth, now.addingTimeInterval(-7 * 86_400)))
    }

    private func triggerAsyncBackfill(now: Date, fullLookback: Bool) {
        let (shouldRun, needsUpgrade): (Bool, Bool) = stateLock.withLock {
            guard !isShuttingDown, !backfillInFlight else { return (false, false) }
            backfillInFlight = true
            lastBackfillAttemptAt = now
            return (true, store.needsBackfillUpgrade)
        }
        guard shouldRun else { return }

        let since = computeBackfillStart(now: now, fullLookback: fullLookback || needsUpgrade)
        backfillQueue.async { [weak self] in
            guard let self else { return }
            let isOn = self.screenProbe.isScreenActivelyOn()
            let intervals = self.logBackfiller.collectIntervals(since: since, until: now, isCurrentlyOn: isOn)
            let (changed, shutdown) = self.stateLock.withLock { () -> (Bool, Bool) in
                self.backfillInFlight = false
                guard !self.isShuttingDown else { return (false, true) }
                let didChange = self.store.mergeBackfillIntervals(
                    intervals,
                    windowStart: since,
                    through: now,
                    replaceWindow: needsUpgrade
                )
                return (didChange, false)
            }
            if !shutdown && changed {
                self.pushUpdates(now: .now, target: "all")
            }
        }
    }

    private func startTimer() {
        stopTimer()
        let source = DispatchSource.makeTimerSource(queue: workQueue)
        source.schedule(deadline: .now() + 15, repeating: 15, leeway: .seconds(1))
        source.setEventHandler { [weak self] in
            guard let self else { return }
            let now = Date()
            self.sampleLiveScreen(now: now, shouldPush: true)
            let shouldPeriodicBackfill = self.stateLock.withLock {
                !self.isShuttingDown && now.timeIntervalSince(self.lastBackfillAttemptAt) >= 15 * 60
            }
            if shouldPeriodicBackfill {
                self.triggerAsyncBackfill(now: now, fullLookback: false)
            }
        }
        stateLock.withLock { sampleTimer = source }
        source.resume()
    }

    private func stopTimer() {
        let existing = stateLock.withLock { () -> DispatchSourceTimer? in
            let current = sampleTimer
            sampleTimer = nil
            return current
        }
        existing?.cancel()
    }

    // MARK: - Rendering & JSON-RPC Transport

    private func buildCurrentPageDocument(now: Date) -> [String: Any] {
        stateLock.withLock {
            syncCalendarRolloverLocked(now: now)
            let currentMonth = YearMonth(date: now, calendar: store.calendar)
            let summary = store.monthlySummary(for: selectedMonth, now: now)
            return AttendancePresenter.pageDocument(
                summary: summary,
                currentMonth: currentMonth,
                banner: banner,
                locale: locale,
                now: now,
                calendar: store.calendar
            )
        }
    }

    private func pushUpdates(now: Date, target: String) {
        let payload: [String: Any] = stateLock.withLock {
            let summary = store.monthlySummary(for: YearMonth(date: now, calendar: store.calendar), now: now)
            return AttendancePresenter.menuBarPayload(summary: summary, locale: locale, calendar: store.calendar)
        }
        sendNotification(method: "host.menubar.push", params: payload)
        sendNotification(method: "host.ui.invalidate", params: ["target": target])
    }

    private func boolValue(_ raw: Any?) -> Bool {
        if let b = raw as? Bool { return b }
        if let n = raw as? NSNumber { return n.boolValue }
        if let s = raw as? String {
            let lower = s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return lower == "true" || lower == "1" || lower == "yes"
        }
        return false
    }

    private func sendLog(level: String, message: String) {
        sendNotification(method: "host.log", params: ["level": level, "message": message])
    }

    private func sendNotification(method: String, params: [String: Any]) {
        writeLine(["jsonrpc": "2.0", "method": method, "params": params])
    }

    private func sendResponse(id: Any?, result: Any) {
        guard let id else { return }
        writeLine(["jsonrpc": "2.0", "id": id, "result": result])
    }

    private func sendError(id: Any, code: Int, message: String) {
        writeLine(["jsonrpc": "2.0", "id": id, "error": ["code": code, "message": message]])
    }

    private func writeLine(_ object: [String: Any]) {
        if let customWriter {
            customWriter(object)
            return
        }
        guard let data = try? JSONSerialization.data(withJSONObject: object) else { return }
        var line = data
        line.append(0x0A)
        writeLock.withLock {
            FileHandle.standardOutput.write(line)
        }
    }
}

private struct UncheckedJSONBox: @unchecked Sendable {
    let value: [String: Any]
    init(_ value: [String: Any]) { self.value = value }
}
