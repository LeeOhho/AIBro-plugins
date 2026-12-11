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
    public typealias HostCaller = @Sendable (String, [String: Any]) -> [String: Any]?

    private static let wifiCacheTTLSeconds: TimeInterval = 8.0
    private static let backgroundWifiCacheTTLSeconds: TimeInterval = 60.0
    private static let activeSampleIntervalSeconds: TimeInterval = 15.0
    private static let idleSampleIntervalSeconds: TimeInterval = 30.0
    private static let backgroundFlushIntervalSeconds: TimeInterval = 180.0
    private static let doneStateHoldSeconds: TimeInterval = 3.0
    private static let midnightScheduleID = "midnight-rollover"

    private let writeLock = NSLock()
    private let stateLock = NSLock()
    private let hostCallLock = NSLock()
    private let workQueue = DispatchQueue(label: "com.aibro.plugin.attendance.work", qos: .utility)
    private let backfillQueue = DispatchQueue(label: "com.aibro.plugin.attendance.backfill", qos: .utility)

    private let store: AttendanceStore
    private let screenProbe: any ScreenStateProbing
    private let keyboardProbe: any KeyboardCounterProbing
    private let wifiProbe: any WifiStateProbing
    private let logBackfiller: any ScreenLogBackfilling
    private let customWriter: LineWriter?
    private let customHostCaller: HostCaller?
    private let enableTimers: Bool

    private var locale: AttendanceLocale = .zhHans
    private var selectedMonth: YearMonth
    private var lastObservedDateKey: String
    private var lastObservedMonth: YearMonth
    private var hostCapabilities: AttendanceHostCapabilities = .legacy
    private var wifiHardwareStatus: AttendanceWifiStatus
    private var lastWifiRefreshAt: Date = .distantPast
    private var lastMenuBarSignature: String?
    private var pendingKeystrokePush = false
    private var banner: StatusBanner?
    private var lastAutoFillUndo: [String: DailyAttendanceRecord?]?
    private var recentlyAutoFilledDates: Set<String> = []
    private var lastQuickAddedCompanySSID: String?
    private var sampleTimer: DispatchSourceTimer?
    private var currentTimerIntervalSeconds: TimeInterval = 0
    private var backfillInFlight = false
    private var backfillActivityState: AttendanceActivityState = .idle
    private var doneResetWorkItem: DispatchWorkItem?
    private var lastBackfillAttemptAt: Date = .distantPast
    private var lastMinuteBucket: Int = -1
    private var isShuttingDown = false
    private var hostRequestSeq = 0
    private var pendingHostCalls: [String: PendingAttendanceHostReply] = [:]

    public init(
        calendar: Calendar = .current,
        screenProbe: (any ScreenStateProbing)? = nil,
        keyboardProbe: (any KeyboardCounterProbing)? = nil,
        wifiProbe: (any WifiStateProbing)? = nil,
        logBackfiller: (any ScreenLogBackfilling)? = nil,
        writer: LineWriter? = nil,
        hostCaller: HostCaller? = nil,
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
        let resolvedWifiProbe = wifiProbe ?? CoreWLANWifiProbe()
        self.wifiProbe = resolvedWifiProbe
        self.wifiHardwareStatus = resolvedWifiProbe.currentStatus()
        self.logBackfiller = logBackfiller ?? MacOSScreenLogBackfiller()
        self.customWriter = writer
        self.customHostCaller = hostCaller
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

            // Route Host -> Plugin reply for outbound Plugin -> Host RPCs (`host.wifi.*`) without deadlocking `workQueue`.
            if object["method"] == nil, let replyID = object["id"] {
                resolvePendingHostCall(id: replyID, envelope: object)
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
        let needsUpgrade = stateLock.withLock { store.needsBackfillUpgrade }
        let since = computeBackfillStart(now: now, fullLookback: fullLookback || needsUpgrade)
        if !fullLookback, stateLock.withLock({ store.completeCoveredIncrement(since: since, through: now) }) { return }
        let isOn = screenProbe.isScreenActivelyOn()
        guard let intervals = logBackfiller.completedScan(since: since, until: now, isCurrentlyOn: isOn) else { return }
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
        wifiProbe.stopMonitoring()
        cancelAllPendingHostCalls()
        let keyReading = keyboardProbe.currentReading()
        let now = Date()
        let pendingReset: DispatchWorkItem? = stateLock.withLock {
            let item = doneResetWorkItem
            doneResetWorkItem = nil
            if let keyReading {
                _ = store.recordKeyboardSample(keyReading, at: now)
            }
            isShuttingDown = true
            store.flushIfDirty(now: now, force: true)
            return item
        }
        pendingReset?.cancel()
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
            let hostCaps = params["hostCapabilities"] as? [String] ?? []
            let parsedCaps = AttendanceHostCapabilities(capabilityNames: hostCaps)
            let baseWifi = wifiProbe.currentStatus(includeSavedSSIDs: true)
            let loadWarning: String? = stateLock.withLock {
                locale = incomingLocale
                hostCapabilities = parsedCaps
                wifiHardwareStatus = applyHostWifiCapabilityFallback(baseWifi, supportsHostWifi: parsedCaps.hostWifi)
                lastWifiRefreshAt = .distantPast
                lastMenuBarSignature = nil
                backfillActivityState = .idle
                recentlyAutoFilledDates = []
                let currentMonth = YearMonth(date: now, calendar: store.calendar)
                selectedMonth = currentMonth
                lastObservedMonth = currentMonth
                lastObservedDateKey = AttendanceTime.dateKey(for: now, calendar: store.calendar)
                return store.configure(dataDirectory: dataDirectory, now: now)
            }

            // Reply to handshake immediately before issuing any outbound Host RPC (`host.wifi.status` / `host.schedule.set`).
            sendResponse(id: requestID, result: [
                "protocolVersion": 1,
                "pluginID": AttendancePresenter.pluginID,
                "pluginVersion": AttendancePresenter.pluginVersion,
                "capabilities": ["companion", "ui.page", "ui.popover", "host.events"],
            ])

            if parsedCaps.hostWifi {
                refreshWifiStatus(requestAuthorization: false, force: true, includeSavedSSIDs: true, now: now)
            }
            if parsedCaps.hostSchedule {
                registerMidnightSchedule()
            }

            // Record an immediate live display + Wi-Fi + anonymous keyboard counter sample.
            let isOn = screenProbe.isScreenActivelyOn()
            let keyReading = keyboardProbe.currentReading()
            let isOfficeScoped: Bool = stateLock.withLock {
                let currentSSID = wifiHardwareStatus.isPowerOn ? wifiHardwareStatus.currentSSID : nil
                _ = store.recordLiveScreenSample(isScreenOn: isOn, wifiSSID: currentSSID, at: now)
                if let keyReading {
                    _ = store.recordKeyboardSample(keyReading, at: now)
                }
                lastMinuteBucket = Int(now.timeIntervalSince1970 / 60)
                return store.isOfficeWifiScoped
            }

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
            pushUpdates(now: now, target: "all", forceMenuBar: true)

            if enableTimers {
                wifiProbe.startMonitoring { [weak self] in
                    guard let self else { return }
                    self.workQueue.async {
                        self.sampleLiveScreen(
                            now: .now,
                            shouldPush: true,
                            refreshWifi: true,
                            forceWifiRefresh: true,
                            includeSavedSSIDs: false,
                            isBackgroundTick: false
                        )
                    }
                }
                if !isOfficeScoped {
                    triggerAsyncBackfill(now: now, fullLookback: false)
                }
                scheduleTimer(active: isOn)
            }

        case "plugin.localeChanged":
            let incomingLocale = AttendanceLocale(raw: params["locale"] as? String)
            stateLock.withLock { locale = incomingLocale }
            pushUpdates(now: now, target: "all", forceMenuBar: true)

        case "plugin.optionsChanged":
            pushUpdates(now: now, target: "all", forceMenuBar: true)

        case "plugin.scheduleFired":
            // Host v2.0+/v2.7.1 sleep-aware midnight rollover trigger (coalesced after overnight sleep).
            sampleLiveScreen(now: now, shouldPush: false, refreshWifi: false, includeSavedSSIDs: false)
            pushUpdates(now: now, target: "all", forceMenuBar: true)

        case "menubar.render":
            sampleLiveScreen(now: now, shouldPush: false, refreshWifi: true, includeSavedSSIDs: false)
            let payload = stateLock.withLock { () -> [String: Any] in
                syncCalendarRolloverLocked(now: now)
                let summary = store.menuBarSummary(now: now)
                let wifiScope = currentWifiScopeLocked()
                return AttendancePresenter.menuBarPayload(
                    summary: summary,
                    wifiScope: wifiScope,
                    locale: locale,
                    calendar: store.calendar
                )
            }
            sendResponse(id: requestID, result: payload)

        case "popover.render":
            sampleLiveScreen(now: now, shouldPush: false, refreshWifi: true, includeSavedSSIDs: false)
            let doc = stateLock.withLock { () -> [String: Any] in
                syncCalendarRolloverLocked(now: now)
                let summary = store.monthlySummary(
                    for: YearMonth(date: now, calendar: store.calendar),
                    now: now,
                    includeFallbackScreens: false
                )
                let wifiScope = currentWifiScopeLocked()
                return AttendancePresenter.popoverDocument(
                    summary: summary,
                    wifiScope: wifiScope,
                    banner: banner,
                    isBackfilling: backfillInFlight,
                    backfillState: backfillActivityState,
                    capabilities: hostCapabilities,
                    locale: locale,
                    calendar: store.calendar
                )
            }
            sendResponse(id: requestID, result: doc)

        case "page.render":
            let forceRefresh = (params["forceRefresh"] as? Bool) == true
            sampleLiveScreen(
                now: now,
                shouldPush: false,
                refreshWifi: true,
                forceWifiRefresh: forceRefresh,
                includeSavedSSIDs: true
            )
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
                recentlyAutoFilledDates = []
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
                    recentlyAutoFilledDates = Set(res.previousRecords.keys)
                    let scopeHint = store.isOfficeWifiScoped
                        ? locale.t("在司亮屏", "office screen time")
                        : locale.t("有效亮屏", "active screen time")
                    banner = StatusBanner(
                        title: locale.t("已完成一键补考勤", "Missing Attendance Filled"),
                        message: locale.t(
                            "已按首末\(scopeHint)补齐 \(res.filledDays) 个工作日空白考勤（仅含安装日起\(scopeHint) ≥15 分钟的工作日，已跳过周末、已清除日期与已有打卡）。",
                            "Filled \(res.filledDays) workday(s) with ≥15m \(scopeHint) since install (weekends, cleared days & existing punches skipped)."
                        ),
                        tone: "success",
                        actionID: "undo-auto-fill",
                        actionTitle: locale.t("撤销", "Undo")
                    )
                } else {
                    lastAutoFillUndo = nil
                    let sinceLabel = store.installedDateKey ?? AttendanceTime.dateKey(for: now, calendar: store.calendar)
                    let scopeHint = store.isOfficeWifiScoped
                        ? locale.t("在司亮屏", "office screen time")
                        : locale.t("有效亮屏", "active screen time")
                    banner = StatusBanner(
                        title: locale.t("无需补充", "Nothing to Fill"),
                        message: locale.t(
                            "自安装日（\(sinceLabel)）起，当前月份满足条件（\(scopeHint) ≥15 分钟）的工作日均已打卡（安装前、周末与已清除日期不参与补齐）。",
                            "All eligible workdays (≥15m \(scopeHint)) since install (\(sinceLabel)) are already logged (pre-install, weekends & cleared days skipped)."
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
                recentlyAutoFilledDates = []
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
                recentlyAutoFilledDates = []
            }
            sendResponse(id: requestID, result: buildCurrentPageDocument(now: now))

        case "next-month":
            let current = YearMonth(date: now, calendar: store.calendar)
            stateLock.withLock {
                let candidate = selectedMonth.next()
                selectedMonth = candidate <= current ? candidate : current
                banner = nil
                lastAutoFillUndo = nil
                recentlyAutoFilledDates = []
            }
            sendResponse(id: requestID, result: buildCurrentPageDocument(now: now))

        case "current-month":
            stateLock.withLock {
                selectedMonth = YearMonth(date: now, calendar: store.calendar)
                banner = nil
                lastAutoFillUndo = nil
                recentlyAutoFilledDates = []
            }
            sendResponse(id: requestID, result: buildCurrentPageDocument(now: now))

        case "dismiss-banner":
            stateLock.withLock {
                banner = nil
                lastAutoFillUndo = nil
                recentlyAutoFilledDates = []
                lastQuickAddedCompanySSID = nil
            }
            sendResponse(id: requestID, result: buildCurrentPageDocument(now: now))

        case "chart-metric-workHours":
            stateLock.withLock { store.setChartMetric(.workHours) }
            sendResponse(id: requestID, result: buildCurrentPageDocument(now: now))

        case "chart-metric-screenTime":
            stateLock.withLock { store.setChartMetric(.screenTime) }
            sendResponse(id: requestID, result: buildCurrentPageDocument(now: now))

        case "chart-metric-keystrokes":
            stateLock.withLock { store.setChartMetric(.keystrokes) }
            sendResponse(id: requestID, result: buildCurrentPageDocument(now: now))

        case "chart-range-month":
            stateLock.withLock { store.setChartRange(.month) }
            sendResponse(id: requestID, result: buildCurrentPageDocument(now: now))

        case "chart-range-last90Days":
            stateLock.withLock { store.setChartRange(.last90Days) }
            sendResponse(id: requestID, result: buildCurrentPageDocument(now: now))

        case "export-csv":
            handleExportCSV(requestID: requestID, payload: payload, now: now)

        case "add-current-wifi":
            handleAddCurrentCompanyWifi(requestID: requestID, payload: payload, now: now)

        case "remove-current-wifi":
            handleRemoveCurrentCompanyWifi(requestID: requestID, payload: payload, now: now)

        case "undo-add-company-wifi":
            handleUndoAddCompanyWifi(requestID: requestID, now: now)

        case "edit-company-wifis":
            handleEditCompanyWifis(requestID: requestID, payload: payload, now: now)

        case "request-wifi-auth":
            handleRequestWifiAuth(requestID: requestID, now: now)

        case "refresh-wifi":
            sampleLiveScreen(now: now, shouldPush: false, refreshWifi: true, forceWifiRefresh: true)
            pushUpdates(now: now, target: "popover")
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

    // MARK: - Monthly CSV Export (`ui.filePicker`)

    private func handleExportCSV(requestID: Any?, payload: [String: Any], now: Date) {
        let paths = payload["paths"] as? [String] ?? []
        let requestedMonth = (payload["month"] as? String).flatMap(YearMonth.init(id:))

        let (csvContent, targetMonth, loc) = stateLock.withLock { () -> (String, YearMonth, AttendanceLocale) in
            syncCalendarRolloverLocked(now: now)
            let month = requestedMonth ?? selectedMonth
            let content = store.exportMonthlyCSV(for: month, now: now, locale: locale)
            return (content, month, locale)
        }

        guard let rawDir = paths.first?.trimmingCharacters(in: .whitespacesAndNewlines), !rawDir.isEmpty else {
            stateLock.withLock {
                banner = StatusBanner(
                    title: locale.t("未选择导出目录", "No Export Folder Selected"),
                    message: locale.t("请通过原生目录选择器选定导出路径后再试。", "Select a destination folder to export the CSV."),
                    tone: "warning"
                )
            }
            sendResponse(id: requestID, result: buildCurrentPageDocument(now: now))
            return
        }

        let dirURL = URL(fileURLWithPath: rawDir, isDirectory: true)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: dirURL.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            stateLock.withLock {
                banner = StatusBanner(
                    title: locale.t("导出失败", "Export Failed"),
                    message: locale.t("所选路径不是有效目录：\(dirURL.lastPathComponent)", "Selected path is not a valid folder: \(dirURL.lastPathComponent)"),
                    tone: "warning"
                )
            }
            sendResponse(id: requestID, result: buildCurrentPageDocument(now: now))
            return
        }

        let filename = "attendance-\(targetMonth.id).csv"
        let destURL = dirURL.appendingPathComponent(filename, isDirectory: false)
        do {
            try Data(csvContent.utf8).write(to: destURL, options: .atomic)
            stateLock.withLock {
                banner = StatusBanner(
                    title: locale.t("已导出 \(filename)", "Exported \(filename)"),
                    message: locale.t(
                        "已保存至 \(dirURL.lastPathComponent)/\(filename)（UTF-8 带 BOM，可直接用 Excel / Numbers 打开）。",
                        "Saved to \(dirURL.lastPathComponent)/\(filename) (UTF-8 BOM, Excel & Numbers ready)."
                    ),
                    tone: "success"
                )
            }
            sendLog(level: "info", message: loc.t("已导出月度考勤 CSV：\(destURL.path)", "Exported monthly CSV: \(destURL.path)"))
        } catch {
            stateLock.withLock {
                banner = StatusBanner(
                    title: locale.t("导出 CSV 失败", "CSV Export Failed"),
                    message: error.localizedDescription,
                    tone: "warning"
                )
            }
            sendLog(level: "warning", message: loc.t("导出 CSV 失败：\(error.localizedDescription)", "CSV export failed: \(error.localizedDescription)"))
        }
        sendResponse(id: requestID, result: buildCurrentPageDocument(now: now))
    }

    // MARK: - Company Wi-Fi Scope Actions

    private func handleAddCurrentCompanyWifi(requestID: Any?, payload: [String: Any], now: Date) {
        refreshWifiStatus(requestAuthorization: false, force: true, includeSavedSSIDs: true, now: now)
        let explicitSSID = AttendanceWifiSSIDMatcher.normalize(payload["ssid"] as? String)

        let (addedInfo, loc) = stateLock.withLock { () -> ((ssid: String, alreadyPresent: Bool)?, AttendanceLocale) in
            syncCalendarRolloverLocked(now: now)
            lastAutoFillUndo = nil
            let target = wifiHardwareStatus.currentSSID ?? explicitSSID
            guard let target, let info = store.addCompanySSID(target) else {
                banner = StatusBanner(
                    title: locale.t("无法获取当前 Wi-Fi 名称", "Current Wi-Fi Unavailable"),
                    message: locale.t(
                        "请先连接公司 Wi-Fi 并授权读取 Wi-Fi 名称，再点击「设为公司 Wi-Fi」。",
                        "Connect to your office Wi-Fi and authorize SSID access first."
                    ),
                    tone: "warning"
                )
                return (nil, locale)
            }

            if info.alreadyPresent {
                lastQuickAddedCompanySSID = nil
                banner = StatusBanner(
                    title: locale.t("当前 Wi-Fi 已在公司名单内", "Wi-Fi Already Locked"),
                    message: locale.t(
                        "「\(info.ssid)」已在公司 Wi-Fi 名单中，在司亮屏统计已生效。",
                        "\"\(info.ssid)\" is already in your office Wi-Fi list."
                    ),
                    tone: "neutral"
                )
            } else {
                lastQuickAddedCompanySSID = info.ssid
                banner = StatusBanner(
                    title: locale.t("已锁定公司 Wi-Fi：\(info.ssid)", "Locked Office Wi-Fi: \(info.ssid)"),
                    message: locale.t(
                        "后续仅记录连接公司 Wi-Fi 期间的在司首末亮屏与一键补考勤，带电脑回家不再拉长到 23:59。",
                        "Only screen activity on office Wi-Fi counts toward office presence & auto-fill; home usage is excluded."
                    ),
                    tone: "success",
                    actionID: "undo-add-company-wifi",
                    actionTitle: locale.t("撤销", "Undo")
                )
            }
            return (info, locale)
        }

        if let addedInfo, !addedInfo.alreadyPresent {
            sendLog(level: "info", message: loc.t("已添加公司 Wi-Fi：\(addedInfo.ssid)", "Added office Wi-Fi: \(addedInfo.ssid)"))
        }
        sampleLiveScreen(now: now, shouldPush: false, refreshWifi: false)
        pushUpdates(now: now, target: "all")
        sendResponse(id: requestID, result: buildCurrentPageDocument(now: now))
    }

    private func handleRemoveCurrentCompanyWifi(requestID: Any?, payload: [String: Any], now: Date) {
        let explicitSSID = AttendanceWifiSSIDMatcher.normalize(payload["ssid"] as? String)
        let (removed, loc, becameUnrestricted) = stateLock.withLock { () -> (String?, AttendanceLocale, Bool) in
            syncCalendarRolloverLocked(now: now)
            lastAutoFillUndo = nil
            lastQuickAddedCompanySSID = nil
            let wasScoped = store.isOfficeWifiScoped
            let target = explicitSSID ?? wifiHardwareStatus.currentSSID
            guard let target, store.removeCompanySSID(target) else {
                return (nil, locale, false)
            }
            banner = StatusBanner(
                title: locale.t("已移出公司 Wi-Fi「\(target)」", "Removed \"\(target)\""),
                message: store.companySSIDs.isEmpty
                    ? locale.t("公司 Wi-Fi 名单已清空，现已恢复记录本机全部亮屏。", "Office Wi-Fi list is now empty; tracking all screen-on time.")
                    : locale.t("「\(target)」已移出名单，连接该 Wi-Fi 时不再计入在司亮屏。", "\"\(target)\" removed; screen time on it won't count as office time."),
                tone: "neutral"
            )
            return (target, locale, wasScoped && !store.isOfficeWifiScoped)
        }
        if let removed {
            sendLog(level: "info", message: loc.t("已移出公司 Wi-Fi：\(removed)", "Removed office Wi-Fi: \(removed)"))
        }
        if becameUnrestricted && enableTimers {
            triggerAsyncBackfill(now: now, fullLookback: false)
        }
        pushUpdates(now: now, target: "all")
        sendResponse(id: requestID, result: buildCurrentPageDocument(now: now))
    }

    private func handleUndoAddCompanyWifi(requestID: Any?, now: Date) {
        let (removed, loc, becameUnrestricted) = stateLock.withLock { () -> (String?, AttendanceLocale, Bool) in
            guard let target = lastQuickAddedCompanySSID else {
                banner = nil
                return (nil, locale, false)
            }
            let wasScoped = store.isOfficeWifiScoped
            _ = store.removeCompanySSID(target)
            lastQuickAddedCompanySSID = nil
            banner = nil
            return (target, locale, wasScoped && !store.isOfficeWifiScoped)
        }
        if let removed {
            sendLog(level: "info", message: loc.t("已撤销添加公司 Wi-Fi：\(removed)", "Undid adding office Wi-Fi: \(removed)"))
        }
        if becameUnrestricted && enableTimers {
            triggerAsyncBackfill(now: now, fullLookback: false)
        }
        pushUpdates(now: now, target: "all")
        sendResponse(id: requestID, result: buildCurrentPageDocument(now: now))
    }

    private func handleEditCompanyWifis(requestID: Any?, payload: [String: Any], now: Date) {
        refreshWifiStatus(requestAuthorization: false, force: true, includeSavedSSIDs: true, now: now)
        let values = payload["values"] as? [String: Any] ?? payload
        let rawText = (values["companySSIDs"] as? String) ?? ""
        let addCurrent = boolValue(values["addCurrentWifi"])
        let pickSaved = (values["pickSavedWifi"] as? String) ?? ""
        let clearAll = boolValue(values["clearCompanyWifis"])

        let (updated, loc, becameUnrestricted) = stateLock.withLock { () -> ([String], AttendanceLocale, Bool) in
            syncCalendarRolloverLocked(now: now)
            lastAutoFillUndo = nil
            lastQuickAddedCompanySSID = nil
            let wasScoped = store.isOfficeWifiScoped
            let next = store.updateCompanySSIDs(
                rawText: rawText,
                addCurrentSSID: addCurrent,
                pickSavedSSID: pickSaved,
                clearAll: clearAll,
                currentSSID: wifiHardwareStatus.currentSSID
            )
            if next.isEmpty {
                banner = StatusBanner(
                    title: locale.t("已清空公司 Wi-Fi 名单", "Office Wi-Fi List Cleared"),
                    message: locale.t(
                        "已恢复记录本机全部亮屏时长与首末亮屏时间。",
                        "Restored tracking for all local screen-on activity."
                    ),
                    tone: "neutral"
                )
            } else {
                banner = StatusBanner(
                    title: locale.t("已保存公司 Wi-Fi 名单（\(next.count) 个）", "Office Wi-Fi List Saved (\(next.count))"),
                    message: locale.t(
                        "仅连接名单内 Wi-Fi 才计入在司亮屏与一键补考勤，带回家用电脑不再污染补卡。",
                        "Only screen activity on listed office Wi-Fi counts toward office presence & auto-fill."
                    ),
                    tone: "success"
                )
            }
            return (next, locale, wasScoped && next.isEmpty)
        }

        let desc = updated.isEmpty ? loc.t("清空（全部亮屏）", "cleared (all screen time)") : updated.joined(separator: ", ")
        sendLog(level: "info", message: loc.t("公司 Wi-Fi 名单已更新：\(desc)", "Updated office Wi-Fi list: \(desc)"))
        sampleLiveScreen(now: now, shouldPush: false, refreshWifi: false)
        if becameUnrestricted && enableTimers {
            triggerAsyncBackfill(now: now, fullLookback: false)
        }
        pushUpdates(now: now, target: "all")
        sendResponse(id: requestID, result: buildCurrentPageDocument(now: now))
    }

    private func handleRequestWifiAuth(requestID: Any?, now: Date) {
        refreshWifiStatus(requestAuthorization: true, force: true, includeSavedSSIDs: true, now: now)
        let loc = stateLock.withLock { () -> AttendanceLocale in
            syncCalendarRolloverLocked(now: now)
            lastAutoFillUndo = nil
            switch wifiHardwareStatus.locationAuthStatus {
            case .authorized:
                if let ssid = wifiHardwareStatus.currentSSID {
                    let alreadyListed = AttendanceWifiSSIDMatcher.contains(ssid: ssid, in: store.companySSIDs)
                    banner = StatusBanner(
                        title: locale.t("已识别当前 Wi-Fi：\(ssid)", "Detected Wi-Fi: \(ssid)"),
                        message: alreadyListed
                            ? locale.t("已命中公司名单，正在记录在司亮屏首末。", "Matched your office Wi-Fi list; office tracking is active.")
                            : locale.t("可直接点击「设为公司 Wi-Fi」锁定该网络。", "Tap Lock as Office to scope auto-fill to this Wi-Fi."),
                        tone: "success",
                        actionID: alreadyListed ? nil : "add-current-wifi",
                        actionTitle: alreadyListed ? nil : locale.t("设为公司 Wi-Fi", "Lock as Office")
                    )
                } else {
                    banner = nil
                }
            case .notDetermined:
                banner = StatusBanner(
                    title: locale.t("请在系统弹窗中点击「允许」", "Click Allow in the System Prompt"),
                    message: locale.t(
                        "授权后即可自动识别当前 Wi-Fi 名称（仅用于匹配公司 Wi-Fi，绝不上传位置）。",
                        "Once allowed, your current Wi-Fi name will appear automatically (never uploads location)."
                    ),
                    tone: "neutral"
                )
            case .denied, .restricted, .disabled:
                banner = StatusBanner(
                    title: locale.t("已打开系统定位服务设置", "Opened Location Services Settings"),
                    message: locale.t(
                        "请开启「定位服务」并勾选 AI Bro，完成后返回点击刷新。",
                        "Enable Location Services and toggle AI Bro on, then refresh."
                    ),
                    tone: "warning"
                )
            case .hostUpgradeRequired:
                banner = StatusBanner(
                    title: locale.t("请升级 AI Bro 基座", "Upgrade AI Bro Host"),
                    message: locale.t(
                        "当前基座尚未开放宿主 Wi-Fi 名称读取接口；更新基座至 v1.3.5+ 后即可授权自动识别。",
                        "Current host lacks host.wifi capability; update AI Bro to v1.3.5+ to auto-detect SSID."
                    ),
                    tone: "warning"
                )
            }
            return locale
        }
        sendLog(level: "info", message: loc.t("已触发 Wi-Fi 名称读取授权请求", "Requested Wi-Fi SSID authorization"))
        sampleLiveScreen(now: now, shouldPush: false, refreshWifi: false)
        pushUpdates(now: now, target: "all")
        sendResponse(id: requestID, result: buildCurrentPageDocument(now: now))
    }

    // MARK: - Background Sampling, Wi-Fi Refresh, Host Schedule & Backfill

    private func registerMidnightSchedule() {
        _ = callHostSync(
            method: "host.schedule.set",
            params: [
                "id": Self.midnightScheduleID,
                "kind": "daily",
                "hour": 0,
                "minute": 1,
            ]
        )
    }

    private func refreshWifiStatus(
        requestAuthorization: Bool,
        force: Bool = false,
        includeSavedSSIDs: Bool = false,
        ttlSeconds: TimeInterval = wifiCacheTTLSeconds,
        skipHostRPCIfUnscoped: Bool = false,
        now: Date = .now
    ) {
        let (supportsHost, isFresh, isScoped): (Bool, Bool, Bool) = stateLock.withLock {
            let elapsed = now.timeIntervalSince(lastWifiRefreshAt)
            let fresh = !requestAuthorization && !force && elapsed >= 0 && elapsed < ttlSeconds
            return (hostCapabilities.hostWifi, fresh, store.isOfficeWifiScoped)
        }
        guard !isFresh else { return }
        if skipHostRPCIfUnscoped && !isScoped && !requestAuthorization && !force {
            return
        }

        let base = wifiProbe.currentStatus(includeSavedSSIDs: includeSavedSSIDs)
        let merged: AttendanceWifiStatus
        if supportsHost,
           let hostResult = callHostSync(
               method: requestAuthorization ? "host.wifi.requestAuthorization" : "host.wifi.status",
               params: [:]
           ) {
            let hostAuth = AttendanceWifiAuthStatus(rawHostValue: hostResult["authorizationStatus"] as? String)
            let hostSSID = AttendanceWifiSSIDMatcher.normalize(hostResult["ssid"] as? String)
            let hostSaved = (hostResult["savedSSIDs"] as? [String]) ?? base.savedSSIDs
            let hostIface = (hostResult["interfaceName"] as? String) ?? base.interfaceName
            let hostPower = (hostResult["powerOn"] as? Bool) ?? base.isPowerOn

            merged = AttendanceWifiStatus(
                interfaceName: hostIface,
                isPowerOn: hostPower,
                currentSSID: hostSSID ?? base.currentSSID,
                savedSSIDs: hostSaved.isEmpty ? base.savedSSIDs : hostSaved,
                locationAuthStatus: (hostSSID != nil || base.currentSSID != nil) ? .authorized : hostAuth
            )
        } else {
            merged = applyHostWifiCapabilityFallback(base, supportsHostWifi: supportsHost)
        }

        stateLock.withLock {
            wifiHardwareStatus = merged
            lastWifiRefreshAt = now
        }
    }

    private func applyHostWifiCapabilityFallback(
        _ status: AttendanceWifiStatus,
        supportsHostWifi: Bool
    ) -> AttendanceWifiStatus {
        guard !supportsHostWifi, status.currentSSID == nil, status.locationAuthStatus != .authorized else {
            return status
        }
        return AttendanceWifiStatus(
            interfaceName: status.interfaceName,
            isPowerOn: status.isPowerOn,
            currentSSID: status.currentSSID,
            savedSSIDs: status.savedSSIDs,
            locationAuthStatus: .hostUpgradeRequired
        )
    }

    private func currentWifiScopeLocked() -> AttendanceWifiScopeState {
        AttendanceWifiScopeState(
            companySSIDs: store.companySSIDs,
            hardware: wifiHardwareStatus
        )
    }

    private func sampleLiveScreen(
        now: Date,
        shouldPush: Bool,
        refreshWifi: Bool = true,
        forceWifiRefresh: Bool = false,
        includeSavedSSIDs: Bool = false,
        isBackgroundTick: Bool = false
    ) {
        if refreshWifi {
            refreshWifiStatus(
                requestAuthorization: false,
                force: forceWifiRefresh,
                includeSavedSSIDs: includeSavedSSIDs,
                ttlSeconds: isBackgroundTick ? Self.backgroundWifiCacheTTLSeconds : Self.wifiCacheTTLSeconds,
                skipHostRPCIfUnscoped: isBackgroundTick,
                now: now
            )
        }
        let isOn = screenProbe.isScreenActivelyOn()
        let keyReading = keyboardProbe.currentReading()
        let (dateChanged, stateTransitioned, minuteChanged, isWorking, hadPendingKeystrokes, viewingCurrentMonth) = stateLock.withLock {
            () -> (Bool, Bool, Bool, Bool, Bool, Bool) in
            let rolledOver = syncCalendarRolloverLocked(now: now)
            let currentSSID = wifiHardwareStatus.isPowerOn ? wifiHardwareStatus.currentSSID : nil
            let transitioned = store.recordLiveScreenSample(isScreenOn: isOn, wifiSSID: currentSSID, at: now)
            let delta = keyReading.map { store.recordKeyboardSample($0, at: now) } ?? 0
            if delta > 0 {
                pendingKeystrokePush = true
            }
            store.flushIfDirty(now: now, minInterval: Self.backgroundFlushIntervalSeconds)
            let bucket = Int(now.timeIntervalSince1970 / 60)
            let minuteChanged = bucket != lastMinuteBucket
            let hadKeys = pendingKeystrokePush
            if shouldPush {
                lastMinuteBucket = bucket
            }
            let working = store.hasActiveLiveShift(at: now)
            let currentMonth = YearMonth(date: now, calendar: store.calendar)
            return (rolledOver, transitioned, minuteChanged, working, hadKeys, selectedMonth == currentMonth)
        }
        if enableTimers {
            scheduleTimer(active: isOn)
        }
        // Avoid spamming host.ui.invalidate every 15s on keystroke deltas alone:
        // push immediately on calendar rollover or screen/Wi-Fi transitions, and coalesce keystroke/elapsed updates to 1/min.
        let needsPush = dateChanged || stateTransitioned || (minuteChanged && (isWorking || isOn || hadPendingKeystrokes))
        if shouldPush && needsPush {
            stateLock.withLock { pendingKeystrokePush = false }
            let target = (dateChanged || stateTransitioned || viewingCurrentMonth || isWorking) ? "all" : "popover"
            pushUpdates(now: now, target: target)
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
        if !fullLookback, let lastWatermark, lastWatermark <= now.timeIntervalSince1970 {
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
        let (shouldRun, needsUpgrade, prevReset): (Bool, Bool, DispatchWorkItem?) = stateLock.withLock {
            guard !isShuttingDown, !backfillInFlight else { return (false, false, nil) }
            backfillInFlight = true
            backfillActivityState = .running
            let oldReset = doneResetWorkItem
            doneResetWorkItem = nil
            lastBackfillAttemptAt = now
            return (true, store.needsBackfillUpgrade, oldReset)
        }
        prevReset?.cancel()
        guard shouldRun else { return }

        let since = computeBackfillStart(now: now, fullLookback: fullLookback || needsUpgrade)
        if !fullLookback, stateLock.withLock({
            guard store.completeCoveredIncrement(since: since, through: now) else { return false }
            backfillInFlight = false
            backfillActivityState = .idle
            return true
        }) { return }
        backfillQueue.async { [weak self] in
            guard let self else { return }
            let isOn = self.screenProbe.isScreenActivelyOn()
            let intervals = self.logBackfiller.completedScan(since: since, until: now, isCurrentlyOn: isOn)
            let (changed, shutdown, showDone) = self.stateLock.withLock { () -> (Bool, Bool, Bool) in
                self.backfillInFlight = false
                guard !self.isShuttingDown else {
                    self.backfillActivityState = .idle
                    return (false, true, false)
                }
                guard let intervals else {
                    self.backfillActivityState = .idle
                    return (false, false, false)
                }
                let didChange = self.store.mergeBackfillIntervals(
                    intervals,
                    windowStart: since,
                    through: now,
                    replaceWindow: needsUpgrade
                )
                let shouldShowDone = fullLookback || didChange
                self.backfillActivityState = shouldShowDone ? .done : .idle
                return (didChange, false, shouldShowDone)
            }
            if !shutdown {
                // Always invalidate UI when backfill completes so `running` transitions smoothly to `done` or `idle`.
                self.pushUpdates(now: .now, target: "all", forceMenuBar: changed)
                if showDone && self.enableTimers {
                    self.scheduleDoneStateReset()
                }
            }
        }
    }

    private func scheduleDoneStateReset() {
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            let didReset = self.stateLock.withLock { () -> Bool in
                self.doneResetWorkItem = nil
                guard !self.isShuttingDown, self.backfillActivityState == .done else { return false }
                self.backfillActivityState = .idle
                return true
            }
            if didReset {
                self.sendNotification(method: "host.ui.invalidate", params: ["target": "all"])
            }
        }
        let previous = stateLock.withLock { () -> DispatchWorkItem? in
            let prev = doneResetWorkItem
            doneResetWorkItem = item
            return prev
        }
        previous?.cancel()
        workQueue.asyncAfter(deadline: .now() + Self.doneStateHoldSeconds, execute: item)
    }

    private func scheduleTimer(active: Bool) {
        let interval = active ? Self.activeSampleIntervalSeconds : Self.idleSampleIntervalSeconds
        let leeway: DispatchTimeInterval = active ? .seconds(2) : .seconds(5)
        let shouldRebuild = stateLock.withLock { () -> Bool in
            guard !isShuttingDown else { return false }
            if sampleTimer != nil && currentTimerIntervalSeconds == interval {
                return false
            }
            return true
        }
        guard shouldRebuild else { return }

        stopTimer()
        let source = DispatchSource.makeTimerSource(queue: workQueue)
        source.schedule(wallDeadline: .now() + interval, repeating: interval, leeway: leeway)
        source.setEventHandler { [weak self] in
            guard let self else { return }
            let now = Date()
            self.sampleLiveScreen(
                now: now,
                shouldPush: true,
                refreshWifi: true,
                forceWifiRefresh: false,
                includeSavedSSIDs: false,
                isBackgroundTick: true
            )
            let shouldPeriodicBackfill = self.stateLock.withLock {
                !self.isShuttingDown
                    && !self.store.isOfficeWifiScoped
                    && now.timeIntervalSince(self.lastBackfillAttemptAt) >= 15 * 60
            }
            if shouldPeriodicBackfill {
                self.triggerAsyncBackfill(now: now, fullLookback: false)
            }
        }
        stateLock.withLock {
            sampleTimer = source
            currentTimerIntervalSeconds = interval
        }
        source.resume()
    }

    private func stopTimer() {
        let existing = stateLock.withLock { () -> DispatchSourceTimer? in
            let current = sampleTimer
            sampleTimer = nil
            currentTimerIntervalSeconds = 0
            return current
        }
        existing?.cancel()
    }

    // MARK: - Rendering & JSON-RPC Transport

    private func buildCurrentPageDocument(now: Date) -> [String: Any] {
        stateLock.withLock {
            syncCalendarRolloverLocked(now: now)
            let currentMonth = YearMonth(date: now, calendar: store.calendar)
            let summary = store.monthlySummary(for: selectedMonth, now: now, includeFallbackScreens: true)
            let wifiScope = currentWifiScopeLocked()
            let chartMetric = store.chartMetric
            let chartRange = store.chartRange
            let trendDays: [TrendDayPoint] = (hostCapabilities.chartRawScale && chartRange == .last90Days)
                ? store.trendDays(lastDays: 90, now: now)
                : []
            let heatmapDays: [HeatmapDayCell] = hostCapabilities.heatmap
                ? store.heatmapDays(weeks: 16, now: now)
                : []
            return AttendancePresenter.pageDocument(
                summary: summary,
                wifiScope: wifiScope,
                currentMonth: currentMonth,
                banner: banner,
                isBackfilling: backfillInFlight,
                backfillState: backfillActivityState,
                capabilities: hostCapabilities,
                chartMetric: chartMetric,
                chartRange: chartRange,
                trendDays: trendDays,
                heatmapDays: heatmapDays,
                recentlyAutoFilledDates: recentlyAutoFilledDates,
                locale: locale,
                now: now,
                calendar: store.calendar
            )
        }
    }

    private func pushUpdates(now: Date, target: String, forceMenuBar: Bool = false) {
        let (payload, shouldPushMenuBar): ([String: Any], Bool) = stateLock.withLock {
            syncCalendarRolloverLocked(now: now)
            let summary = store.menuBarSummary(now: now)
            let wifiScope = currentWifiScopeLocked()
            let built = AttendancePresenter.menuBarPayload(
                summary: summary,
                wifiScope: wifiScope,
                locale: locale,
                calendar: store.calendar
            )
            let signature = menuBarSignature(for: built)
            let changed = forceMenuBar || signature != lastMenuBarSignature
            if changed {
                lastMenuBarSignature = signature
            }
            return (built, changed)
        }
        if shouldPushMenuBar {
            sendNotification(method: "host.menubar.push", params: payload)
        }
        sendNotification(method: "host.ui.invalidate", params: ["target": target])
    }

    private func menuBarSignature(for payload: [String: Any]) -> String {
        let sym = payload["symbol"] as? String ?? ""
        let compact = payload["compactText"] as? String ?? ""
        let standard = payload["standardText"] as? String ?? ""
        let detailed = payload["detailedText"] as? String ?? ""
        let tone = payload["tone"] as? String ?? ""
        let attention = (payload["needsAttention"] as? Bool) == true ? "1" : "0"
        let gauge: String = (payload["gaugeFraction"] as? Double).map { String(Int(($0 * 100.0).rounded())) } ?? "-"
        let secGauge: String = (payload["secondaryGaugeFraction"] as? Double).map { String(Int(($0 * 100.0).rounded())) } ?? "-"
        let tooltip = payload["tooltip"] as? String ?? ""
        return "\(sym)|\(compact)|\(standard)|\(detailed)|\(tone)|\(attention)|\(gauge)|\(secGauge)|\(tooltip)"
    }

    // MARK: - Bidirectional Plugin -> Host RPC

    private func callHostSync(method: String, params: [String: Any], timeoutSeconds: TimeInterval = 2.5) -> [String: Any]? {
        if let customHostCaller {
            return customHostCaller(method, params)
        }
        // In unit tests with customWriter (no stdin loop), do not block on stdio.
        if customWriter != nil {
            return nil
        }

        let reqID: String = hostCallLock.withLock {
            hostRequestSeq += 1
            return "attendance-host-\(hostRequestSeq)"
        }
        let pending = PendingAttendanceHostReply()
        hostCallLock.withLock {
            pendingHostCalls[reqID] = pending
        }

        writeLine([
            "jsonrpc": "2.0",
            "id": reqID,
            "method": method,
            "params": params,
        ])

        let waited = pending.semaphore.wait(timeout: .now() + timeoutSeconds)
        hostCallLock.withLock {
            _ = pendingHostCalls.removeValue(forKey: reqID)
        }
        guard waited == .success else { return nil }
        return pending.result()
    }

    private func resolvePendingHostCall(id: Any, envelope: [String: Any]) {
        let key: String
        if let s = id as? String {
            key = s
        } else if let n = id as? NSNumber {
            key = n.stringValue
        } else {
            return
        }
        let pending = hostCallLock.withLock { pendingHostCalls.removeValue(forKey: key) }
        guard let pending else { return }
        pending.complete(result: envelope["result"] as? [String: Any])
    }

    private func cancelAllPendingHostCalls() {
        let all = hostCallLock.withLock { () -> [PendingAttendanceHostReply] in
            let values = Array(pendingHostCalls.values)
            pendingHostCalls.removeAll()
            return values
        }
        for item in all {
            item.complete(result: nil)
        }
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

private final class PendingAttendanceHostReply: @unchecked Sendable {
    let semaphore = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var payload: [String: Any]?

    func complete(result: [String: Any]?) {
        lock.withLock { payload = result }
        semaphore.signal()
    }

    func result() -> [String: Any]? {
        lock.withLock { payload }
    }
}

private struct UncheckedJSONBox: @unchecked Sendable {
    let value: [String: Any]
    init(_ value: [String: Any]) { self.value = value }
}
