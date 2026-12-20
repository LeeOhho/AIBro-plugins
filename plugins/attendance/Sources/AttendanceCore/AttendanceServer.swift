import Darwin
import Foundation

/// Resident JSON-RPC 2.0 stdio server for `com.aibro.plugin.attendance` (工作助手).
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
    private static let wifiEventScheduleID = "wifi-next-event"

    private let writeLock = NSLock()
    private let stateLock = NSLock()
    private let hostCallLock = NSLock()
    private let workQueue = DispatchQueue(label: "com.aibro.plugin.attendance.work", qos: .utility)
    private let backfillQueue = DispatchQueue(label: "com.aibro.plugin.attendance.backfill", qos: .utility)
    private let wifiRefreshQueue = DispatchQueue(label: "com.aibro.plugin.attendance.wifi-refresh", qos: .utility)

    private let store: AttendanceStore
    private let screenProbe: any ScreenStateProbing
    private let keyboardProbe: any KeyboardCounterProbing
    private let wifiProbe: any WifiStateProbing
    private let logBackfiller: any ScreenLogBackfilling
    private let customWriter: LineWriter?
    private let customHostCaller: HostCaller?
    private let enableTimers: Bool

    private var locale: AttendanceLocale = .zhHans
    private var alertMode: DisconnectAlertMode = .warnAndNotify
    private var selectedMonth: YearMonth
    private var lastObservedDateKey: String
    private var lastObservedMonth: YearMonth
    private var workPage = WorkPage.attendance
    private var hostCapabilities: AttendanceHostCapabilities = .legacy
    private var wifiHardwareStatus: AttendanceWifiStatus
    private var lastWifiRefreshAt: Date = .distantPast
    private var hasCompletedInitialWifiRefresh = false
    private var wifiRefreshInFlight = false
    private var registeredWifiScheduleAt: TimeInterval?
    private var lastMenuBarSignature: String?
    private var pendingKeystrokePush = false
    private var banner: StatusBanner?
    private var lastAutoFillUndo: AttendanceStore.RecordChange?
    private var lastRecordUndo: AttendanceStore.RecordChange?
    private var deletedPlan: (WifiScheduleRule, Int)?
    private var pausedPlan: (id:String,stamp:Date)?
    private var recentlyAutoFilledDates: Set<String> = []
    private var lastQuickAddedCompanySSID: String?
    private var useHostClock = false
    private var usesPlanSnapshot = false
    private var pendingStop: (id: String, plans: [WifiScheduleRule])?
    private var activePlans: [WifiScheduleRule] { store.wifiSchedule.globalPaused ? [] : store.wifiSchedule.rules.filter(\.enabled) }
    private var sampleTimer: DispatchSourceTimer?
    private var currentTimerIntervalSeconds: TimeInterval = 0
    private var nextScheduleWakeupSeconds: TimeInterval = 30.0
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
        self.wifiProbe = wifiProbe ?? CoreWLANWifiProbe()
        self.wifiHardwareStatus = .unavailable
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

    /// Synchronous Wi-Fi schedule tick evaluation entrypoint for deterministic unit tests.
    public func runScheduleTickSync(now: Date = .now) {
        evaluateWifiSchedule(now: now, refreshHardware: true, pushIfUnchanged: false)
    }

    /// Exposes cumulative disk writes for deterministic batch-persistence tests.
    public var diskWriteCountForTesting: Int {
        stateLock.withLock { store.diskWriteCount }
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
        let keyReading = stateLock.withLock { store.countsKeys } ? keyboardProbe.currentReading() : nil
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
            let options = params["options"] as? [String: Any] ?? [:]
            let incomingAlert = DisconnectAlertMode(rawOption: options["disconnectAlert"])
            let hostCaps = params["hostCapabilities"] as? [String] ?? []
            let parsedCaps = AttendanceHostCapabilities(capabilityNames: hostCaps)
            let pluginName = AttendancePresenter.pluginDisplayName(locale: incomingLocale)
            let loadNote: String? = stateLock.withLock {
                locale = incomingLocale
                alertMode = incomingAlert
                hostCapabilities = parsedCaps
                useHostClock = hostCaps.contains("host.schedule.live")
                usesPlanSnapshot = hostCaps.contains("host.removalProtection.snapshot")
                pendingStop = nil
                hasCompletedInitialWifiRefresh = false
                lastWifiRefreshAt = .distantPast
                lastMenuBarSignature = nil
                backfillActivityState = .idle
                recentlyAutoFilledDates = []
                let currentMonth = YearMonth(date: now, calendar: store.calendar)
                selectedMonth = currentMonth
                lastObservedMonth = currentMonth
                lastObservedDateKey = AttendanceTime.dateKey(for: now, calendar: store.calendar)
                let note = store.configure(dataDirectory: dataDirectory, now: now)
                if parsedCaps.monthlyGrid { store.restrictUnboundRules() }
                if let note, note.hasPrefix("已自动从原「定时断网」插件迁移") {
                    banner = StatusBanner(
                        title: incomingLocale.t("已自动吸收原「定时断网」配置", "Migrated Wi-Fi Schedule Settings"),
                        message: incomingLocale.t(
                            "\(note)。原定时规则、自定义工作日与 Wi-Fi 名单已合并至\(pluginName)。",
                            "Imported your previous Wi-Fi Schedule rules, custom workdays, and Wi-Fi allowlist seamlessly."
                        ),
                        tone: "success"
                    )
                }
                return note
            }

            // Reply to handshake immediately before issuing any outbound Host RPC (`host.wifi.status` / `host.schedule.set`).
            sendResponse(id: requestID, result: [
                "protocolVersion": 1,
                "pluginID": AttendancePresenter.pluginID,
                "pluginVersion": AttendancePresenter.pluginVersion,
                "capabilities": ["companion", "ui.page", "ui.popover", "host.events", "plugin.removalProtection"],
            ])

            // Read the hardware once, after acknowledging the handshake. The first
            // screen sample and schedule evaluation both use this merged snapshot.
            refreshWifiStatus(requestAuthorization: false, force: true, includeSavedSSIDs: true, now: now)
            if parsedCaps.hostSchedule {
                registerMidnightSchedule()
            }

            // Record an immediate live display + Wi-Fi + anonymous keyboard counter sample.
            let isOn = screenProbe.isScreenActivelyOn()
            let keyReading = stateLock.withLock { store.countsKeys } ? keyboardProbe.currentReading() : nil
            let isOfficeScoped: Bool = stateLock.withLock {
                let currentSSID = wifiHardwareStatus.isPowerOn ? wifiHardwareStatus.currentSSID : nil
                _ = store.recordLiveScreenSample(isScreenOn: isOn, wifiSSID: currentSSID, at: now)
                if let keyReading {
                    _ = store.recordKeyboardSample(keyReading, at: now)
                }
                lastMinuteBucket = Int(now.timeIntervalSince1970 / 60)
                return store.isOfficeWifiScoped
            }

            if let loadNote {
                let level = loadNote.hasPrefix("已自动从原「定时断网」插件迁移") ? "info" : "warning"
                sendLog(level: level, message: loadNote)
            }
            let displayVersion = "\(pluginName) v\(AttendancePresenter.pluginVersion)"
            sendLog(level: "info", message: incomingLocale.t("\(displayVersion) 已就绪", "\(displayVersion) ready"))
            evaluateWifiSchedule(now: now, refreshHardware: false, pushIfUnchanged: false)
            pushUpdates(now: now, target: "all", forceMenuBar: true)

            if enableTimers {
                wifiProbe.startMonitoring { [weak self] in
                    guard let self else { return }
                    self.workQueue.async {
                        let eventNow = Date()
                        self.sampleLiveScreen(
                            now: eventNow,
                            shouldPush: true,
                            refreshWifi: true,
                            forceWifiRefresh: true,
                            includeSavedSSIDs: false,
                            isBackgroundTick: false
                        )
                        self.evaluateWifiSchedule(now: eventNow, refreshHardware: false, pushIfUnchanged: false)
                    }
                }
                if !isOfficeScoped {
                    triggerAsyncBackfill(now: now, fullLookback: false)
                }
                scheduleTimer(active: isOn)
            }

        case "plugin.localeChanged":
            let incomingLocale = AttendanceLocale(raw: params["locale"] as? String)
            stateLock.withLock {
                if locale != incomingLocale {
                    locale = incomingLocale
                    banner = nil
                }
            }
            pushUpdates(now: now, target: "all", forceMenuBar: true)

        case "plugin.optionsChanged":
            let rawOptions = (params["options"] as? [String: Any]) ?? params
            let incomingAlert = DisconnectAlertMode(rawOption: rawOptions["disconnectAlert"])
            stateLock.withLock { alertMode = incomingAlert }
            pushUpdates(now: now, target: "all", forceMenuBar: true)

        case "plugin.scheduleTick":
            guard stateLock.withLock({ useHostClock }) else { return }
            sampleBackground(now: now)
            sendResponse(id: requestID, result: ["status": "ok"])

        case "plugin.scheduleFired":
            // Host v2.0+/v2.7.1 sleep-aware midnight rollover trigger (coalesced after overnight sleep).
            sampleLiveScreen(now: now, shouldPush: false, refreshWifi: true, forceWifiRefresh: true, includeSavedSSIDs: false)
            evaluateWifiSchedule(now: now, refreshHardware: false, pushIfUnchanged: false)
            pushUpdates(now: now, target: "all", forceMenuBar: true)

        case "menubar.render":
            sampleLiveScreen(now: now, shouldPush: false, refreshWifi: true, includeSavedSSIDs: false, allowAsyncWifiSWR: true)
            let payload = stateLock.withLock { () -> [String: Any] in
                syncCalendarRolloverLocked(now: now)
                let summary = store.menuBarSummary(now: now)
                let wifiScope = currentWifiScopeLocked()
                let snap = store.scheduleSnapshot(hardware: wifiHardwareStatus, now: now, locale: locale)
                return AttendancePresenter.menuBarPayload(
                    summary: summary,
                    wifiScope: wifiScope,
                    workdays: store.workdays,
                    wifiSchedule: store.wifiSchedule,
                    scheduleSnapshot: snap,
                    countsKeys: store.countsKeys,
                    locale: locale,
                    now: now,
                    calendar: store.calendar
                )
            }
            sendResponse(id: requestID, result: payload)

        case "popover.render":
            sampleLiveScreen(now: now, shouldPush: false, refreshWifi: true, includeSavedSSIDs: false, allowAsyncWifiSWR: true)
            let doc = stateLock.withLock { () -> [String: Any] in
                syncCalendarRolloverLocked(now: now)
                let summary = store.monthlySummary(
                    for: YearMonth(date: now, calendar: store.calendar),
                    now: now,
                    includeFallbackScreens: false
                )
                let wifiScope = currentWifiScopeLocked()
                if hostCapabilities.instruments {
                    return AttendancePresenter.workDocument(summary,store:store,wifi:wifiScope,page:.attendance,
                        banner:banner,compact:true,locale:locale,now:now,monthlyGrid:hostCapabilities.monthlyGrid)
                }
                let snap = store.scheduleSnapshot(hardware: wifiHardwareStatus, now: now, locale: locale)
                return AttendancePresenter.popoverDocument(
                    summary: summary,
                    wifiScope: wifiScope,
                    workdays: store.workdays,
                    wifiSchedule: store.wifiSchedule,
                    scheduleSnapshot: snap,
                    banner: banner,
                    isBackfilling: backfillInFlight,
                    backfillState: backfillActivityState,
                    countsKeys: store.countsKeys,
                    capabilities: hostCapabilities,
                    locale: locale,
                    now: now,
                    calendar: store.calendar
                )
            }
            sendResponse(id: requestID, result: doc)

        case "page.render":
            if params["fromPopover"] as? Bool == true {
                stateLock.withLock {
                    if hostCapabilities.monthlyGrid {
                        workPage = .attendance
                        selectedMonth = YearMonth(date:now,calendar:store.calendar)
                    }
                }
            }
            let forceRefresh = (params["forceRefresh"] as? Bool) == true
            sampleLiveScreen(
                now: now,
                shouldPush: false,
                refreshWifi: true,
                forceWifiRefresh: forceRefresh,
                includeSavedSSIDs: true,
                allowAsyncWifiSWR: !forceRefresh
            )
            if forceRefresh {
                evaluateWifiSchedule(now: now, refreshHardware: false, pushIfUnchanged: false)
                if enableTimers {
                    triggerAsyncBackfill(now: now, fullLookback: true)
                }
                pushUpdates(now: now, target: "popover")
            }
            let doc = buildCurrentPageDocument(now: now)
            sendResponse(id: requestID, result: doc)

        case "page.action":
            guard requestID != nil else { return }
            handlePageAction(requestID: requestID, params: params, now: now)

        case "plugin.removal.status":
            let status = stateLock.withLock { () -> Any in
                guard usesPlanSnapshot else { return store.hasActiveSchedules }
                let revision = UUID().uuidString
                let plans = activePlans
                pendingStop = (revision, plans)
                return ["count": plans.count, "running": false, "revision": revision] as [String: Any]
            }
            sendResponse(id: requestID, result: status)
        case "plugin.removal.pause":
            let saved = stateLock.withLock { () -> Bool in
                defer { pendingStop = nil }
                if usesPlanSnapshot {
                    guard let pendingStop, params["revision"] as? String == pendingStop.id,
                          activePlans == pendingStop.plans else { return false }
                }
                return store.pauseForRemoval(now: now)
            }
            if saved {
                syncWifiHostSchedule(now: now)
            }
            sendResponse(id: requestID, result: saved)

        case "plugin.shutdown":
            beginShutdown()

        default:
            if let requestID {
                sendError(id: requestID, code: -32601, message: "Unsupported method: \(method)")
            }
        }
    }

    private func savedEdit<T>(_ id: Any?, _ body: () -> T) -> T? {
        let saved: T? = stateLock.withLock {
            let previous = (banner, selectedMonth, lastAutoFillUndo, recentlyAutoFilledDates, lastQuickAddedCompanySSID)
            if let value = store.savedEdit(body) { return value }
            (banner, selectedMonth, lastAutoFillUndo, recentlyAutoFilledDates, lastQuickAddedCompanySSID) = previous
            return nil
        }
        if saved == nil, let id {
            let message = stateLock.withLock { locale.t("未能保存，请重试", "Could not save. Try again.") }
            sendError(id: id, code: -32000, message: message)
        }
        return saved
    }

    private func handlePageAction(requestID: Any?, params: [String: Any], now: Date) {
        let actionID = params["actionId"] as? String ?? ""
        let payload = params["payload"] as? [String: Any] ?? [:]

        if actionID.hasPrefix("work-tab-"), let target = WorkPage(rawValue:String(actionID.dropFirst(9))) {
            stateLock.withLock {
                workPage = target
                if target != .month { selectedMonth = YearMonth(date:now,calendar:store.calendar) }
            }
            sendResponse(id:requestID,result:buildCurrentPageDocument(now:now))
            return
        }
        if hostCapabilities.instruments {
            switch actionID {
            case "show-current-month":
                stateLock.withLock { workPage = hostCapabilities.monthlyGrid ? .attendance : .month; selectedMonth = YearMonth(date:now,calendar:store.calendar) }
                sendResponse(id:requestID,result:buildCurrentPageDocument(now:now))
                return
            case "lock-office-wifi", "unlock-office-wifi":
                changeOfficeWifi(lock:actionID == "lock-office-wifi",payload:payload,requestID:requestID,now:now)
                return
            case "save-plan", "plan-toggle", "remove-plan", "undo-plan", "undo-pause":
                handlePlan(actionID, payload: payload, requestID:requestID, now:now)
                return
            case "punch", "undo-record", "clear-day":
                handleDay(actionID, payload:payload, requestID:requestID, now:now)
                return
            default:
                if actionID.hasPrefix("edit-day-") {
                    handleDay(actionID, payload:payload, requestID:requestID, now:now)
                    return
                }
            }
        }
        switch actionID {
        case "work-count-keys":
            if let enabled = payload["enabled"] as? Bool {
                let baseline = enabled ? keyboardProbe.currentReading() : nil
                stateLock.withLock {
                    if enabled && baseline == nil {
                        banner = StatusBanner(title:locale.t("无法开启计数","Could not start counting"),message:"")
                    } else if !store.setKeyCounting(enabled) {
                        banner = StatusBanner(title:enabled ? locale.t("无法开启计数","Could not start counting")
                            : locale.t("已停止计数，设置未保存","Counting stopped. Could not save."),message:"")
                    } else {
                        if let baseline { _ = store.recordKeyboardSample(baseline, at:now) }
                        banner = nil
                    }
                }
            }
            pushUpdates(now: now, target: "popover")
            sendResponse(id:requestID,result:buildCurrentPageDocument(now:now))
        case "punch":
            guard let (outcome, loc) = savedEdit(requestID, { () -> (PunchOutcome, AttendanceLocale) in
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
            }) else { return }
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
            guard let (rec, loc) = savedEdit(requestID, { () -> (DailyAttendanceRecord, AttendanceLocale) in
                let updated = store.clockIn(now: now)
                selectedMonth = YearMonth(date: now, calendar: store.calendar)
                banner = nil
                lastAutoFillUndo = nil
                return (updated, locale)
            }) else { return }
            if let inMins = rec.clockInMinutes {
                let timeStr = AttendanceTime.formatClockMinutes(inMins, locale: loc)
                sendLog(level: "info", message: loc.t("已记录上班打卡：\(rec.date) \(timeStr)", "Clocked in: \(rec.date) \(timeStr)"))
            }
            pushUpdates(now: now, target: "popover")
            sendResponse(id: requestID, result: buildCurrentPageDocument(now: now))

        case "clock-out":
            guard let (rec, loc) = savedEdit(requestID, { () -> (DailyAttendanceRecord, AttendanceLocale) in
                let updated = store.clockOut(now: now)
                selectedMonth = YearMonth(date: now, calendar: store.calendar)
                banner = nil
                lastAutoFillUndo = nil
                return (updated, locale)
            }) else { return }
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
                guard let (res, change) = store.changeRecords({ store.autoFillMissingFromScreen(in: month,now:now) }) else {
                    banner = StatusBanner(title:locale.t("补卡未保存，请重试","Could not save. Try again."),message:"")
                    return (AutoFillResult(filledDays:0,filledClockIns:0,filledClockOuts:0,previousRecords:[:]),locale,month)
                }
                if res.filledDays > 0 {
                    lastAutoFillUndo = change
                    lastRecordUndo = nil
                    recentlyAutoFilledDates = Set(res.previousRecords.keys)
                    let days = res.filledDays
                    let period = month.displayTitle(locale: locale)
                    banner = StatusBanner(
                        title: locale.t("已补卡 \(days) 天", days == 1 ? "Filled 1 day" : "Filled \(days) days"),
                        message: locale.t(
                            "\(period) · 上班 \(res.filledClockIns) 次 · 下班 \(res.filledClockOuts) 次",
                            "\(period) · In: \(res.filledClockIns) · Out: \(res.filledClockOuts)"
                        ),
                        tone: "success",
                        actionID: "undo-auto-fill",
                        actionTitle: locale.t("撤销", "Undo")
                    )
                } else if banner?.actionID != "undo-auto-fill" {
                    // A duplicate tap from a stale view must not discard the last successful undo.
                    lastAutoFillUndo = nil
                    recentlyAutoFilledDates = []
                    banner = StatusBanner(
                        title: locale.t("无需补卡", "Nothing to fill"),
                        message: month.displayTitle(locale: locale),
                        tone: "neutral"
                    )
                }
                return (res, locale, month)
            }
            if result.filledDays > 0 {
                sendLog(
                    level: "info",
                    message: loc.t(
                        "补卡（\(targetMonth.id)）：补齐 \(result.filledDays) 天（上班 \(result.filledClockIns) 项，下班 \(result.filledClockOuts) 项）",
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
                guard store.undo(snapshot) else {
                    banner = StatusBanner(title:locale.t("未能撤销","Could not undo"),message:"",
                        actionID:"undo-auto-fill",actionTitle:locale.t("重试","Retry"))
                    return (0,locale)
                }
                lastAutoFillUndo = nil
                recentlyAutoFilledDates = []
                banner = nil
                return (snapshot.count, locale)
            }
            if restoredCount > 0 {
                sendLog(level: "info", message: loc.t("已撤销补卡（恢复 \(restoredCount) 天）", "Undid auto-fill (\(restoredCount) day(s) restored)"))
                pushUpdates(now: now, target: "all")
            }
            sendResponse(id: requestID, result: buildCurrentPageDocument(now: now))

        case "prev-month", "next-month", "current-month":
            let current = YearMonth(date: now, calendar: store.calendar)
            stateLock.withLock {
                switch actionID {
                case "prev-month":
                    let earliest = store.firstCalendarKey.flatMap { AttendanceTime.parseDateKey($0,calendar:store.calendar) }
                    if !hostCapabilities.monthlyGrid || earliest.map({ YearMonth(date:$0,calendar:store.calendar) < selectedMonth }) == true {
                        selectedMonth = selectedMonth.previous()
                    }
                case "next-month":
                    let next = selectedMonth.next()
                    selectedMonth = next <= current ? next : current
                default: selectedMonth = current
                }
                // Browsing a different month doesn't change records. Keep the original
                // transaction and its period visible on both surfaces until it is undone.
                if banner?.actionID != "undo-auto-fill" && banner?.actionID != "undo-record" {
                    banner = nil
                    lastAutoFillUndo = nil
                    recentlyAutoFilledDates = []
                }
            }
            sendResponse(id: requestID, result: buildCurrentPageDocument(now: now))

        case "dismiss-banner":
            stateLock.withLock {
                banner = nil
                lastRecordUndo = nil
                lastAutoFillUndo = nil
                recentlyAutoFilledDates = []
                lastQuickAddedCompanySSID = nil
            }
            sendResponse(id: requestID, result: buildCurrentPageDocument(now: now))

        case "chart-metric-workHours":
            guard savedEdit(requestID, { store.setChartMetric(.workHours) }) != nil else { return }
            sendResponse(id: requestID, result: buildCurrentPageDocument(now: now))

        case "chart-metric-screenTime":
            guard savedEdit(requestID, { store.setChartMetric(.screenTime) }) != nil else { return }
            sendResponse(id: requestID, result: buildCurrentPageDocument(now: now))

        case "chart-metric-keystrokes":
            guard savedEdit(requestID, { store.setChartMetric(.keystrokes) }) != nil else { return }
            sendResponse(id: requestID, result: buildCurrentPageDocument(now: now))

        case "chart-range-month":
            guard savedEdit(requestID, { store.setChartRange(.month) }) != nil else { return }
            sendResponse(id: requestID, result: buildCurrentPageDocument(now: now))

        case "chart-range-last90Days":
            guard savedEdit(requestID, { store.setChartRange(.last90Days) }) != nil else { return }
            sendResponse(id: requestID, result: buildCurrentPageDocument(now: now))

        case "toggle-chart-range":
            guard savedEdit(requestID, {
                store.setChartRange(store.chartRange == .month ? .last90Days : .month)
            }) != nil else { return }
            sendResponse(id: requestID, result: buildCurrentPageDocument(now: now))

        case "export-csv":
            handleExportCSV(requestID: requestID, payload: payload, now: now)

        case "add-current-wifi":
            handleAddCurrentCompanyWifi(requestID: requestID, payload: payload, now: now)

        case "remove-current-wifi":
            handleRemoveCurrentCompanyWifi(requestID: requestID, payload: payload, now: now)

        case "undo-add-company-wifi", "undo-add-current-wifi":
            handleUndoAddCompanyWifi(requestID: requestID, now: now)

        case "edit-company-wifis":
            handleEditCompanyWifis(requestID: requestID, payload: payload, now: now)

        case "request-wifi-auth":
            handleRequestWifiAuth(requestID: requestID, now: now)

        case "refresh-wifi":
            sampleLiveScreen(now: now, shouldPush: false, refreshWifi: true, forceWifiRefresh: true)
            evaluateWifiSchedule(now: now, refreshHardware: false, pushIfUnchanged: false)
            pushUpdates(now: now, target: "all")
            sendResponse(id: requestID, result: buildCurrentPageDocument(now: now))

        case "edit-workdays":
            handleEditWorkdays(requestID: requestID, payload: payload, now: now)

        case "wifi-off":
            handleManualWifiToggle(enable: false, requestID: requestID, now: now)

        case "wifi-on":
            handleManualWifiToggle(enable: true, requestID: requestID, now: now)

        case "apply-preset":
            handleApplyWifiPreset(requestID: requestID, now: now)

        case "add-rule":
            handleAddWifiRule(requestID: requestID, payload: payload, now: now)

        case "snooze-30":
            handleSnoozeWifi(addMinutes: 30, requestID: requestID, now: now)

        case "cancel-snooze":
            guard let loc = savedEdit(requestID, { () -> AttendanceLocale in
                store.clearWifiSnooze()
                banner = nil
                return locale
            }) else { return }
            sendLog(level: "info", message: loc.t("已取消延后断网", "Cancelled Wi-Fi snooze"))
            rearmScheduleAndRespond(now: now, requestID: requestID, invalidateTarget: "all")

        case "toggle-skip-today":
            guard let (skipped, loc) = savedEdit(requestID, { () -> (Bool, AttendanceLocale) in
                let isSkipped = store.toggleWifiSkipToday(now: now)
                banner = isSkipped
                    ? StatusBanner(
                        title: locale.t("已跳过今日定时断网", "Skipped Today's Wi-Fi Schedule"),
                        message: locale.t(
                            "今天不再自动开关 Wi-Fi，明日 00:00 自动恢复正常计划。",
                            "Today's Wi-Fi schedules are skipped and will automatically resume tomorrow at 00:00."
                        ),
                        tone: "neutral"
                    )
                    : nil
                return (isSkipped, locale)
            }) else { return }
            sendLog(
                level: "info",
                message: skipped
                    ? loc.t("已跳过今日定时断网", "Skipped today's Wi-Fi schedules")
                    : loc.t("已恢复今日定时断网", "Resumed today's Wi-Fi schedules")
            )
            rearmScheduleAndRespond(now: now, requestID: requestID, invalidateTarget: "all")

        case "toggle-pause":
            guard let (paused, loc) = savedEdit(requestID, { () -> (Bool, AttendanceLocale) in
                if let desired = payload["paused"] as? Bool, desired == store.wifiSchedule.globalPaused {
                    return (desired,locale)
                }
                let isPaused = store.toggleWifiGlobalPaused(now: now)
                banner = nil
                return (isPaused, locale)
            }) else { return }
            sendLog(
                level: "info",
                message: paused
                    ? loc.t("已暂停全部定时断网计划", "Paused all Wi-Fi schedules")
                    : loc.t("已恢复定时断网计划", "Resumed Wi-Fi schedules")
            )
            rearmScheduleAndRespond(now: now, requestID: requestID, invalidateTarget: "all")

        case "edit-any-day":
            handleEditAction(requestID: requestID, payload: payload, explicitDate: nil, now: now)

        default:
            if actionID == "edit-day" || actionID.hasPrefix("edit-day-") {
                let explicitDate = payload["date"] as? String
                    ?? (actionID.hasPrefix("edit-day-") ? String(actionID.dropFirst("edit-day-".count)) : nil)
                handleEditAction(requestID: requestID, payload: payload, explicitDate: explicitDate, now: now)
            } else if actionID.hasPrefix("edit-rule-") {
                let ruleID = (payload["ruleId"] as? String) ?? String(actionID.dropFirst("edit-rule-".count))
                handleEditWifiRule(ruleID: ruleID, payload: payload, requestID: requestID, now: now)
            } else if actionID.hasPrefix("toggle-rule-") {
                let ruleID = (payload["ruleId"] as? String) ?? String(actionID.dropFirst("toggle-rule-".count))
                handleToggleWifiRule(ruleID: ruleID, desired: payload["enabled"] as? Bool, requestID: requestID, now: now)
            } else if let requestID {
                sendError(id: requestID, code: -32602, message: "Invalid action")
            }
        }
    }

    private func handleDay(_ action: String, payload: [String:Any], requestID: Any?, now: Date) {
        let values = payload["values"] as? [String:Any] ?? payload
        let error: String? = stateLock.withLock {
            syncCalendarRolloverLocked(now: now)
            let t = locale.t
            let saveError = t("未能保存，请重试","Could not save. Try again.")
            let conflict = t("记录已变化，请重新打开","The record changed. Reopen it.")
            if action == "undo-record" {
                guard let change = lastRecordUndo, banner?.actionID == action else { return nil }
                guard store.undo(change) else { return saveError }
                banner = nil
                lastRecordUndo = nil
                return nil
            }
            let today = AttendanceTime.dateKey(for:now,calendar:store.calendar)
            let date = payload["date"] as? String ?? (action == "punch" ? today : "")
            let previous = store.records[date]
            let change: AttendanceStore.RecordChange?
            let message: String
            if action == "punch" {
                let key = store.activeOvernightShift(at:now)?.dateKey ?? today
                guard date == key, previous?.clockOutMinutes == nil,
                      (payload["clockOut"] as? Bool ?? (previous?.clockInMinutes != nil)) == (previous?.clockInMinutes != nil)
                else { return nil }
                guard store.canPunch(at:now) else { return t("请核对相邻打卡时间","Check the adjacent punch times") }
                guard let (outcome, saved) = store.changeRecords({ store.punch(now:now) }) else { return saveError }
                guard outcome.kind != .unchanged else { return t("请在上班时间后打卡","Clock out after your start time") }
                change = saved
                message = previous?.clockInMinutes == nil ? t("已上班打卡","Clocked in") : t("已下班打卡","Clocked out")
            } else {
                guard let canonical = AttendanceTime.canonicalDateKey(date,calendar:store.calendar),
                      canonical <= today, canonical == date,
                      (payload["revision"] as? Double) == previous?.updatedAt else { return conflict }
                let clear = action == "clear-day"
                let start = (values["clockIn"] as? String ?? "").trimmingCharacters(in:.whitespacesAndNewlines)
                var stop = (values["clockOut"] as? String ?? "").trimmingCharacters(in:.whitespacesAndNewlines)
                if !clear, start.isEmpty && stop.isEmpty { return AttendanceEditError.emptyTime.localizedMessage(locale:locale) }
                if let first = AttendanceTime.parseTimeMinutes(start,allowOvernight:false),
                   let end = AttendanceTime.parseTimeMinutes(stop,allowOvernight:false), end < first {
                    stop = AttendanceTime.formatClockMinutes(end+1440,locale:locale)
                }
                guard let (result, saved) = store.changeRecords({
                    store.editDay(dateRaw:date,clockInRaw:start,clockOutRaw:stop,clearRecord:clear,now:now)
                }) else { return saveError }
                if case .failure(let reason) = result { return reason.localizedMessage(locale:locale) }
                change = saved
                message = clear ? t("已清除记录","Record cleared") : t("已保存记录","Record saved")
            }
            if let change {
                lastRecordUndo = change
                lastAutoFillUndo = nil
                recentlyAutoFilledDates = []
                banner = StatusBanner(title:message,message:"",tone:"success",actionID:"undo-record",actionTitle:t("撤销","Undo"))
            }
            return nil
        }
        respondToEdit(requestID:requestID, now:now, error:error, form:action.hasPrefix("edit-day-"))
    }

    private func respondToEdit(requestID:Any?, now:Date, error:String?, form:Bool) {
        if let error, !form {
            stateLock.withLock {
                let retry = banner?.actionID?.hasPrefix("undo-") == true ? banner?.actionID : nil
                banner = StatusBanner(title:error,message:"",actionID:retry,actionTitle:retry == nil ? nil : locale.t("撤销","Undo"))
            }
        }
        var doc = buildCurrentPageDocument(now:now)
        if form { doc["formError"] = error }
        if error == nil { pushUpdates(now:now,target:"all") }
        sendResponse(id:requestID,result:doc)
    }

    private func changeOfficeWifi(lock: Bool, payload: [String:Any], requestID: Any?, now: Date) {
        var names = [String]()
        if lock {
            let values = payload["values"] as? [String:Any] ?? payload
            // Only newlines separate names here. Commas and semicolons are valid SSID characters.
            let raw = values["companySSIDs"] as? String ?? ""
            names = AttendanceWifiSSIDMatcher.distinctNames(raw.components(separatedBy:.newlines))
            guard !names.isEmpty else {
                respondToEdit(requestID:requestID,now:now,error:locale.t("请输入 Wi-Fi 名称","Enter a Wi-Fi name"),form:true)
                return
            }
            refreshWifiStatus(requestAuthorization:true,force:true,includeSavedSSIDs:false,now:now)
        }
        let error: String? = stateLock.withLock {
            if lock && wifiHardwareStatus.locationAuthStatus != .authorized {
                return locale.t("请允许读取 Wi-Fi 名称后再锁定","Allow Wi-Fi name access to lock this network")
            }
            let before = store.wifiSchedule
            guard store.saveOfficeNetworks(names,now:now) else {
                return locale.t("未能保存公司 Wi-Fi","Could not save office Wi-Fi")
            }
            lastQuickAddedCompanySSID = nil
            let count = before.globalPaused ? 0 : before.rules.filter(\.enabled).count - store.wifiSchedule.rules.filter(\.enabled).count
            banner = count > 0 ? StatusBanner(title:locale.t("已暂停 \(count) 条关联计划","Paused \(count) linked schedules"),
                                               message:"",tone:"neutral") : nil
            return nil
        }
        if error == nil {
            sampleLiveScreen(now:now,shouldPush:false,refreshWifi:false)
            syncWifiHostSchedule(now:now)
        }
        respondToEdit(requestID:requestID,now:now,error:error,form:lock)
    }

    private func handlePlan(_ action:String, payload:[String:Any], requestID:Any?, now:Date) {
        let values = payload["values"] as? [String:Any] ?? payload
        let restoring = action == "undo-pause"
        let planID = restoring ? stateLock.withLock { pausedPlan?.id } : payload["ruleId"] as? String
        let enabling = restoring || (action == "plan-toggle" && payload["enabled"] as? Bool == true)
        let requiresName = stateLock.withLock {
            let rule = store.wifiSchedule.rules.first { $0.id == planID }
            return (action == "save-plan" && rule?.isOnOnly != true) || (enabling && rule?.isOnOnly != true)
        }
        if requiresName {
            refreshWifiStatus(requestAuthorization:true,force:true,includeSavedSSIDs:true,now:now)
        }
        let error: String? = stateLock.withLock {
            let t = locale.t
            let failure = t("计划未保存，请重试","Could not save the schedule. Try again.")
            let rules = store.wifiSchedule.rules
            let index = rules.firstIndex { $0.id == planID }
            if let _ = planID, index == nil { return t("计划已变化，请重新打开","The schedule changed. Reopen it.") }
            if requiresName, wifiHardwareStatus.locationAuthStatus != .authorized {
                return t("需要允许读取工作网络","Allow access to the work network")
            }
            if let index, let stamp = payload["revision"] as? Double, abs(rules[index].updatedAt.timeIntervalSince1970 - stamp) > 0.0001 {
                return t("计划已变化，请重新打开","The schedule changed. Reopen it.")
            }
            func problem(_ rule: WifiScheduleRule) -> String? {
                rule.issue(among:store.wifiSchedule.globalPaused ? [] : rules,
                           workdays:store.workdays,office:store.effectiveScheduleAllowedSSIDs,locale:locale)
            }
            if action == "remove-plan" {
                guard let index else { return failure }
                var removed = rules[index]
                removed.enabled = removed.enabled && !store.wifiSchedule.globalPaused
                guard store.updatePlans({ $0.remove(at:index); return true }) else { return failure }
                deletedPlan = (removed,index)
                banner = StatusBanner(title:t("已删除计划","Schedule deleted"),message:"",tone:"success",
                                      actionID:"undo-plan",actionTitle:t("撤销","Undo"))
            } else if action == "undo-plan" {
                guard banner?.actionID == "undo-plan", let (rule,position) = deletedPlan else { return nil }
                var restored = rule
                restored.updatedAt = now
                if let issue = problem(restored) { return issue }
                guard !rules.contains(where:{ $0.id == rule.id }), store.updatePlans({ list in
                    list.insert(restored, at:min(position,list.count)); return true
                }) else { return failure }
                deletedPlan = nil
                banner = nil
            } else if action == "plan-toggle" || restoring {
                guard let index, let enabled = restoring ? true : payload["enabled"] as? Bool else { return failure }
                if restoring && (banner?.actionID != action || rules[index].updatedAt != pausedPlan?.stamp) { return failure }
                if enabled == (rules[index].enabled && !store.wifiSchedule.globalPaused) { return nil }
                var candidate = rules[index]
                candidate.enabled = enabled
                if let issue = problem(candidate) { return issue }
                guard store.updatePlans(approved:enabled,{ list in
                    list[index].enabled = enabled
                    list[index].updatedAt = now
                    return true
                }) else { return failure }
                pausedPlan = enabled ? nil : (rules[index].id,now)
                banner = enabled ? nil : StatusBanner(title:t("计划已暂停","Schedule paused"),message:"",tone:"neutral",
                                                      actionID:"undo-pause",actionTitle:t("撤销","Undo"))
            } else {
                var rule = index.map { rules[$0] } ?? WifiScheduleRule(name:"",offTimeMinutes:nil,onTimeMinutes:nil,createdAt:now,updatedAt:now)
                if requiresName {
                    guard let name = AttendanceWifiSSIDMatcher.normalize(values["networkName"] as? String) else {
                        return t("请选择工作网络","Select a work network")
                    }
                    guard let off = ScheduleTime.parseClockMinutes(values["offTime"] as? String ?? "") else {
                        return t("请填写断开时间","Enter the disconnect time")
                    }
                    rule.networkName = name
                    rule.offTimeMinutes = off
                }
                if rule.onTimeMinutes != nil {
                    guard let on = ScheduleTime.parseClockMinutes(values["onTime"] as? String ?? ""),
                          rule.offTimeMinutes != on else { return t("请检查开启时间","Check the connection time") }
                    rule.onTimeMinutes = on
                }
                guard let scope = RuleDayScope(rawValue:values["dayScope"] as? String ?? ""),
                      scope == .workdays || scope == .everyDay || (index != nil && rule.dayScope == scope) else {
                    return t("请选择重复范围","Choose when to repeat")
                }
                rule.dayScope = scope
                rule.updatedAt = now
                if index != nil { rule.enabled = rule.enabled && !store.wifiSchedule.globalPaused }
                guard index != nil || rules.count < 128 else { return t("计划已满","Schedule limit reached") }
                if let issue = problem(rule) { return issue }
                guard store.updatePlans(approved:rule.enabled,{ list in
                    if let index { list[index] = rule }
                    else { list.append(rule) }
                    return true
                }) else { return failure }
                banner = nil
            }
            return nil
        }
        if error == nil { syncWifiHostSchedule(now:now) }
        respondToEdit(requestID:requestID,now:now,error:error,form:action=="save-plan")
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

        guard let (result, loc) = savedEdit(requestID, { () -> (Result<DailyAttendanceRecord?, AttendanceEditError>, AttendanceLocale) in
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
        }) else { return }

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
        let explicitSSID = AttendanceWifiSSIDMatcher.normalize(payload["ssid"] as? String)
        if explicitSSID == nil {
            refreshWifiStatus(requestAuthorization: false, force: true, includeSavedSSIDs: true, now: now)
        } else {
            refreshWifiStatus(requestAuthorization: false, force: false, includeSavedSSIDs: false, allowAsyncSWR: true, now: now)
        }

        guard let (addedInfo, loc) = savedEdit(requestID, { () -> ((ssid: String, alreadyPresent: Bool)?, AttendanceLocale) in
            syncCalendarRolloverLocked(now: now)
            lastAutoFillUndo = nil
            let target = wifiHardwareStatus.currentSSID ?? explicitSSID
            guard let target, let info = store.addCompanySSID(target, now: now) else {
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
                        "后续仅记录连接公司 Wi-Fi 期间的在司首末亮屏与补卡，带电脑回家不再拉长到 23:59。",
                        "Only screen activity on office Wi-Fi counts toward office presence & auto-fill; home usage is excluded."
                    ),
                    tone: "success",
                    actionID: "undo-add-company-wifi",
                    actionTitle: locale.t("撤销", "Undo")
                )
            }
            return (info, locale)
        }) else { return }

        if let addedInfo, !addedInfo.alreadyPresent {
            sendLog(level: "info", message: loc.t("已添加公司 Wi-Fi：\(addedInfo.ssid)", "Added office Wi-Fi: \(addedInfo.ssid)"))
        }
        sampleLiveScreen(now: now, shouldPush: false, refreshWifi: false)
        syncWifiHostSchedule(now: now)
        pushUpdates(now: now, target: "popover")
        sendResponse(id: requestID, result: buildCurrentPageDocument(now: now))
    }

    private func handleRemoveCurrentCompanyWifi(requestID: Any?, payload: [String: Any], now: Date) {
        let explicitSSID = AttendanceWifiSSIDMatcher.normalize(payload["ssid"] as? String)
        guard let (removed, loc, becameUnrestricted) = savedEdit(requestID, { () -> (String?, AttendanceLocale, Bool) in
            syncCalendarRolloverLocked(now: now)
            lastAutoFillUndo = nil
            lastQuickAddedCompanySSID = nil
            let wasScoped = store.isOfficeWifiScoped
            let target = explicitSSID ?? wifiHardwareStatus.currentSSID
            guard let target, store.removeCompanySSID(target, now: now) else {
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
        }) else { return }
        if let removed {
            sendLog(level: "info", message: loc.t("已移出公司 Wi-Fi：\(removed)", "Removed office Wi-Fi: \(removed)"))
        }
        if becameUnrestricted && enableTimers {
            triggerAsyncBackfill(now: now, fullLookback: false)
        }
        syncWifiHostSchedule(now: now)
        pushUpdates(now: now, target: "popover")
        sendResponse(id: requestID, result: buildCurrentPageDocument(now: now))
    }

    private func handleUndoAddCompanyWifi(requestID: Any?, now: Date) {
        guard let (removed, loc, becameUnrestricted) = savedEdit(requestID, { () -> (String?, AttendanceLocale, Bool) in
            guard let target = lastQuickAddedCompanySSID else {
                banner = nil
                return (nil, locale, false)
            }
            let wasScoped = store.isOfficeWifiScoped
            _ = store.removeCompanySSID(target, now: now)
            lastQuickAddedCompanySSID = nil
            banner = nil
            return (target, locale, wasScoped && !store.isOfficeWifiScoped)
        }) else { return }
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
        let respectScheduleOpt: Bool? = values["respectCompanySSIDsForSchedule"] != nil
            ? boolValue(values["respectCompanySSIDsForSchedule"])
            : nil

        guard let (updated, loc, becameUnrestricted) = savedEdit(requestID, { () -> ([String], AttendanceLocale, Bool) in
            syncCalendarRolloverLocked(now: now)
            lastAutoFillUndo = nil
            lastQuickAddedCompanySSID = nil
            let wasScoped = store.isOfficeWifiScoped
            let next = store.updateCompanySSIDs(
                rawText: rawText,
                addCurrentSSID: addCurrent,
                pickSavedSSID: pickSaved,
                clearAll: clearAll,
                currentSSID: wifiHardwareStatus.currentSSID,
                respectCompanySSIDsForSchedule: respectScheduleOpt,
                now: now
            )
            if next.isEmpty {
                banner = StatusBanner(
                    title: locale.t("已清空公司 Wi-Fi 名单", "Office Wi-Fi List Cleared"),
                    message: locale.t(
                        "已恢复全网记录亮屏时长，定时断网现已在全部 Wi-Fi 下生效。",
                        "Restored tracking for all screen time; Wi-Fi schedules now apply on all networks."
                    ),
                    tone: "neutral"
                )
            } else {
                let scheduleDetail = store.wifiSchedule.respectCompanySSIDs
                    ? locale.t("在司亮屏、补卡与定时断网均仅在名单内 Wi-Fi 生效。", "Office screen, auto-fill & Wi-Fi schedules all scope to listed Wi-Fi.")
                    : locale.t("仅在司亮屏与补卡限定在名单内 Wi-Fi（定时断网仍全网生效）。", "Office screen & auto-fill scope to listed Wi-Fi (Wi-Fi schedules run on all networks).")
                banner = StatusBanner(
                    title: locale.t("已保存公司 Wi-Fi 名单（\(next.count) 个）", "Office Wi-Fi List Saved (\(next.count))"),
                    message: scheduleDetail,
                    tone: "success"
                )
            }
            return (next, locale, wasScoped && next.isEmpty)
        }) else { return }

        let desc = updated.isEmpty ? loc.t("清空（全部亮屏）", "cleared (all screen time)") : updated.joined(separator: ", ")
        sendLog(level: "info", message: loc.t("公司 Wi-Fi 名单已更新：\(desc)", "Updated office Wi-Fi list: \(desc)"))
        sampleLiveScreen(now: now, shouldPush: false, refreshWifi: false)
        if becameUnrestricted && enableTimers {
            triggerAsyncBackfill(now: now, fullLookback: false)
        }
        syncWifiHostSchedule(now: now)
        pushUpdates(now: now, target: "popover")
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
                        "允许后可识别公司网络和计划指定的 Wi-Fi。",
                        "Allow access to identify office networks and networks in your schedules."
                    ),
                    tone: "neutral"
                )
            case .denied, .restricted, .disabled:
                banner = StatusBanner(
                    title: locale.t("已打开系统定位服务设置", "Opened Location Services Settings"),
                    message: locale.t(
                        "请在系统定位服务中允许 AI Bro 读取 Wi-Fi 名称。",
                        "Allow AI Bro in Location Services to read the Wi-Fi name."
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
            case .permissionRevokedByHost:
                banner = StatusBanner(
                    title: locale.t("未允许读取 Wi-Fi 名称", "Wi-Fi name access disabled"),
                    message: locale.t(
                        "无法自动识别公司网络。",
                        "Office networks cannot be detected automatically."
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

    // MARK: - Wi-Fi Schedule Actions & Shared Workdays

    private func handleEditWorkdays(requestID: Any?, payload: [String: Any], now: Date) {
        let values = payload["values"] as? [String: Any] ?? payload
        let keys = ["mon", "tue", "wed", "thu", "fri", "sat", "sun"]
        var selected: [Int] = []
        for (idx, key) in keys.enumerated() where boolValue(values[key]) {
            selected.append(idx + 1)
        }

        guard let (result, loc) = savedEdit(requestID, { () -> (Result<[Int], ScheduleValidationError>, AttendanceLocale) in
            syncCalendarRolloverLocked(now: now)
            let res = store.updateWorkdays(selected, now: now)
            switch res {
            case let .success(days):
                let summary = ScheduleWeekdays.summary(days, locale: locale)
                banner = StatusBanner(
                    title: locale.t("已更新共享工作日", "Shared Workdays Updated"),
                    message: locale.t(
                        "当前工作日：\(summary)，已同步应用于考勤补卡、工作日构成与定时断网规则。",
                        "Active workdays: \(summary). Synced across attendance auto-fill, breakdown, and Wi-Fi rules."
                    ),
                    tone: "success"
                )
            case let .failure(err):
                banner = StatusBanner(
                    title: locale.t("无法保存工作日", "Could Not Save Workdays"),
                    message: err.localizedMessage(locale: locale),
                    tone: "warning"
                )
            }
            return (res, locale)
        }) else { return }

        if case let .success(days) = result {
            let summary = ScheduleWeekdays.summary(days, locale: loc)
            sendLog(level: "info", message: loc.t("共享工作日已更新为：\(summary)", "Updated shared workdays: \(summary)"))
        }
        rearmScheduleAndRespond(now: now, requestID: requestID)
    }

    private func handleApplyWifiPreset(requestID: Any?, now: Date) {
        guard let (rule, loc) = savedEdit(requestID, { () -> (WifiScheduleRule, AttendanceLocale) in
            syncCalendarRolloverLocked(now: now)
            let created = store.applyRecommendedWifiPreset(locale: locale, now: now)
            let workdaysText = ScheduleWeekdays.summary(store.workdays, locale: locale)
            banner = StatusBanner(
                title: locale.t("已启用推荐断网计划", "Workday Wi-Fi Plan Added"),
                message: locale.t(
                    "工作日（\(workdaysText)）将在 22:30 自动关闭 Wi-Fi，次日 08:30 自动恢复开启。",
                    "Wi-Fi will turn off at 22:30 and restore at 08:30 next morning on workdays (\(workdaysText))."
                ),
                tone: "success"
            )
            return (created, locale)
        }) else { return }
        sendLog(level: "info", message: loc.t("已启用推荐断网计划：\(rule.displayName(locale: loc))", "Applied Wi-Fi preset: \(rule.displayName(locale: loc))"))
        rearmScheduleAndRespond(now: now, requestID: requestID)
    }

    /// Validates a Wi-Fi BSD interface name against the Host `host.privileged.run` `en0`–`en99` allowlist.
    private static func sanitizedPrivilegedInterfaceName(_ raw: String?) -> String {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              trimmed.hasPrefix("en") else {
            return "en0"
        }
        let suffix = trimmed.dropFirst(2)
        guard !suffix.isEmpty, suffix.count <= 2, suffix.allSatisfy(\.isNumber) else {
            return "en0"
        }
        return trimmed
    }

    /// Attempts passwordless CoreWLAN/networksetup Wi-Fi power toggle first; only when macOS locks
    /// Wi-Fi power (`authorizationRequired`) and the Host advertises `host.privilegedHelper` does it
    /// delegate to the single Host-owned privileged helper via `host.privileged.run` (never prompts
    /// for an administrator password from the plugin process).
    private func setWifiPowerWithHostFallback(_ enable: Bool) -> Result<AttendanceWifiStatus, WifiControlError> {
        let primary = wifiProbe.setPower(enable)
        if case let .success(observed) = primary, !observed.hasWifiInterface || observed.isPowerOn != enable {
            return .failure(.commandFailed("Wi-Fi"))
        }
        guard case let .failure(.authorizationRequired(rawDetail)) = primary else {
            return primary
        }
        let (supportsHelper, cachedIface) = stateLock.withLock {
            (hostCapabilities.hostPrivilegedHelper, wifiHardwareStatus.interfaceName)
        }
        guard supportsHelper else {
            return primary
        }
        let rawIface = cachedIface ?? wifiProbe.currentStatus(includeSavedSSIDs: false).interfaceName
        let ifaceName = Self.sanitizedPrivilegedInterfaceName(rawIface)
        let reply = callHostReplySync(
            method: "host.privileged.run",
            params: [
                "action": "wifi.power.set",
                "interfaceName": ifaceName,
                "enabled": enable,
            ],
            timeoutSeconds: 5.0
        )
        switch reply {
        case let .result(hostResult):
            if (hostResult["ok"] as? Bool) == true {
                let refreshed = wifiProbe.currentStatus(includeSavedSSIDs: false)
                guard refreshed.interfaceName == ifaceName, refreshed.isPowerOn == enable else {
                    return .failure(.commandFailed("Wi-Fi"))
                }
                wifiProbe.clearLastError()
                return .success(AttendanceWifiStatus(
                    interfaceName: refreshed.interfaceName, isPowerOn: refreshed.isPowerOn,
                    currentSSID: enable ? refreshed.currentSSID : nil, savedSSIDs: refreshed.savedSSIDs,
                    locationAuthStatus: refreshed.locationAuthStatus, hasActiveEthernet: refreshed.hasActiveEthernet))
            }
            let reason = (hostResult["reason"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let helperStatus = (hostResult["helperStatus"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if reason == "helperNotInstalled" || reason == "notInstalled" || helperStatus == "notInstalled" {
                return .failure(.privilegedHelperNotInstalled)
            }
            if reason == "helperRequiresApproval" || reason == "requiresApproval" || helperStatus == "requiresApproval" {
                return .failure(.privilegedHelperRequiresApproval)
            }
            if reason == "permissionRevoked" || reason == "permissionDeniedByUser" {
                return .failure(.privilegedHelperPermissionRevoked)
            }
            return .failure(.authorizationRequired(reason.isEmpty ? rawDetail : reason))

        case let .rpcError(code, message):
            if code == -32006 {
                return .failure(.privilegedHelperPermissionRevoked)
            }
            return .failure(.authorizationRequired(message.isEmpty ? rawDetail : message))

        case .unavailable:
            return primary
        }
    }

    private func handleManualWifiToggle(enable: Bool, requestID: Any?, now: Date) {
        let action: WifiActionKind = enable ? .turnOn : .turnOff
        let result = setWifiPowerWithHostFallback(enable)

        let (loc, errOpt) = stateLock.withLock { () -> (AttendanceLocale, WifiControlError?) in
            syncCalendarRolloverLocked(now: now)
            switch result {
            case let .success(status):
                wifiHardwareStatus = applyHostWifiCapabilityFallback(status, supportsHostWifi: hostCapabilities.hostWifi)
                lastWifiRefreshAt = now
                banner = nil
                if enable {
                    store.clearPendingAllowedWifiDisconnect()
                }
                store.appendWifiLog(
                    WifiExecutionLogEntry(
                        timestamp: now,
                        action: action,
                        source: .manual,
                        outcome: .succeeded
                    )
                )
                return (locale, nil)
            case let .failure(err):
                wifiHardwareStatus = AttendanceWifiStatus(
                    interfaceName: wifiHardwareStatus.interfaceName,
                    isPowerOn: wifiHardwareStatus.isPowerOn,
                    currentSSID: wifiHardwareStatus.currentSSID,
                    savedSSIDs: wifiHardwareStatus.savedSSIDs,
                    locationAuthStatus: wifiHardwareStatus.locationAuthStatus,
                    hasActiveEthernet: wifiHardwareStatus.hasActiveEthernet,
                    lastError: err
                )
                let outcome: WifiLogOutcome = err.isPermissionError ? .failedPermission : .failedError
                store.appendWifiLog(
                    WifiExecutionLogEntry(
                        timestamp: now,
                        action: action,
                        source: .manual,
                        outcome: outcome,
                        detail: err.localizedTitle(locale: locale)
                    )
                )
                return (locale, err)
            }
        }

        if errOpt == nil && enable {
            refreshWifiStatus(requestAuthorization: false, force: true, includeSavedSSIDs: false, now: now)
        }

        if let errOpt {
            sendLog(level: "warning", message: errOpt.localizedMessage(locale: loc))
        } else {
            sendLog(
                level: "info",
                message: enable
                    ? loc.t("已手动开启本机 Wi-Fi", "Manually turned Wi-Fi on")
                    : loc.t("已手动关闭本机 Wi-Fi", "Manually turned Wi-Fi off")
            )
        }
        rearmScheduleAndRespond(now: now, requestID: requestID, invalidateTarget: "all")
    }

    private func handleAddWifiRule(requestID: Any?, payload: [String: Any], now: Date) {
        let values = payload["values"] as? [String: Any] ?? payload
        let nameRaw = (values["name"] as? String) ?? ""
        let offRaw = (values["offTime"] as? String) ?? ""
        let onRaw = (values["onTime"] as? String) ?? ""
        let scopeRaw = (values["dayScope"] as? String) ?? RuleDayScope.workdays.rawValue
        let customDaysRaw = (values["customWeekdays"] as? String) ?? ""
        let enabled = values["enabled"] == nil ? true : boolValue(values["enabled"])

        guard let (result, loc) = savedEdit(requestID, { () -> (Result<WifiScheduleRule, ScheduleValidationError>, AttendanceLocale) in
            syncCalendarRolloverLocked(now: now)
            let res = store.addWifiRule(
                nameRaw: nameRaw,
                offTimeRaw: offRaw,
                onTimeRaw: onRaw,
                dayScopeRaw: scopeRaw,
                customWeekdaysRaw: customDaysRaw,
                enabled: enabled,
                now: now
            )
            switch res {
            case let .success(created):
                banner = StatusBanner(
                    title: locale.t("已保存定时断网规则", "Wi-Fi Schedule Saved"),
                    message: locale.t(
                        "「\(created.displayName(locale: locale))」(\(created.timeRangeText(locale: locale))) 已加入调度队列。",
                        "\(created.displayName(locale: locale)) (\(created.timeRangeText(locale: locale))) is now scheduled."
                    ),
                    tone: "success"
                )
            case let .failure(err):
                banner = StatusBanner(
                    title: locale.t("无法保存规则", "Could Not Save Rule"),
                    message: err.localizedMessage(locale: locale),
                    tone: "warning"
                )
            }
            return (res, locale)
        }) else { return }

        if case let .success(rule) = result {
            sendLog(level: "info", message: loc.t("已新增定时断网规则：\(rule.displayName(locale: loc))", "Added Wi-Fi rule: \(rule.displayName(locale: loc))"))
        }
        rearmScheduleAndRespond(now: now, requestID: requestID)
    }

    private func handleEditWifiRule(ruleID: String, payload: [String: Any], requestID: Any?, now: Date) {
        let values = payload["values"] as? [String: Any] ?? payload
        let nameRaw = (values["name"] as? String) ?? ""
        let offRaw = (values["offTime"] as? String) ?? ""
        let onRaw = (values["onTime"] as? String) ?? ""
        let scopeRaw = (values["dayScope"] as? String) ?? RuleDayScope.workdays.rawValue
        let customDaysRaw = (values["customWeekdays"] as? String) ?? ""
        let enabled = values["enabled"] == nil ? true : boolValue(values["enabled"])
        let deleteRule = boolValue(values["deleteRule"])

        guard let (result, loc) = savedEdit(requestID, { () -> (Result<WifiScheduleRule?, ScheduleValidationError>, AttendanceLocale) in
            syncCalendarRolloverLocked(now: now)
            let res = store.updateWifiRule(
                id: ruleID,
                nameRaw: nameRaw,
                offTimeRaw: offRaw,
                onTimeRaw: onRaw,
                dayScopeRaw: scopeRaw,
                customWeekdaysRaw: customDaysRaw,
                enabled: enabled,
                deleteRule: deleteRule,
                now: now
            )
            switch res {
            case .success(nil):
                banner = StatusBanner(
                    title: locale.t("已删除定时规则", "Schedule Deleted"),
                    message: locale.t("该规则已从本地调度移除。", "The schedule has been removed."),
                    tone: "neutral"
                )
            case .success(.some):
                banner = nil
            case let .failure(err):
                banner = StatusBanner(
                    title: locale.t("无法更新规则", "Could Not Update Rule"),
                    message: err.localizedMessage(locale: locale),
                    tone: "warning"
                )
            }
            return (res, locale)
        }) else { return }

        if case let .success(updated) = result {
            if let updated {
                sendLog(level: "info", message: loc.t("已更新定时规则：\(updated.displayName(locale: loc))", "Updated Wi-Fi rule: \(updated.displayName(locale: loc))"))
            } else {
                sendLog(level: "info", message: loc.t("已删除定时规则：\(ruleID)", "Deleted Wi-Fi rule: \(ruleID)"))
            }
        }
        rearmScheduleAndRespond(now: now, requestID: requestID)
    }

    private func handleToggleWifiRule(ruleID: String, desired: Bool?, requestID: Any?, now: Date) {
        guard let (toggled, loc) = savedEdit(requestID, { () -> (WifiScheduleRule?, AttendanceLocale) in
            syncCalendarRolloverLocked(now: now)
            if let desired, let rule = store.wifiSchedule.rules.first(where: { $0.id == ruleID }), rule.enabled == desired {
                return (rule,locale)
            }
            let updated = store.toggleWifiRule(id: ruleID, now: now)
            banner = nil
            return (updated, locale)
        }) else { return }
        if let toggled {
            sendLog(
                level: "info",
                message: toggled.enabled
                    ? loc.t("已启用定时规则：\(toggled.displayName(locale: loc))", "Enabled Wi-Fi rule: \(toggled.displayName(locale: loc))")
                    : loc.t("已停用定时规则：\(toggled.displayName(locale: loc))", "Disabled Wi-Fi rule: \(toggled.displayName(locale: loc))")
            )
        }
        rearmScheduleAndRespond(now: now, requestID: requestID)
    }

    private func handleSnoozeWifi(addMinutes: Int, requestID: Any?, now: Date) {
        guard let (snoozed, loc) = savedEdit(requestID, { () -> (WifiSnoozeState?, AttendanceLocale) in
            syncCalendarRolloverLocked(now: now)
            let snap = store.scheduleSnapshot(hardware: wifiHardwareStatus, now: now, locale: locale)
            guard let nextOff = snap.nextTurnOff else {
                return (nil, locale)
            }
            let state = store.snoozeNextWifiTurnOff(event: nextOff, addMinutes: addMinutes, now: now)
            let newClock = AttendanceTime.formatClockDate(state.delayedUntil, calendar: store.calendar)
            banner = StatusBanner(
                title: locale.t("已延后自动断网", "Disconnect Snoozed"),
                message: locale.t(
                    "「\(state.ruleName)」本次自动关闭已推迟至 \(newClock)（累计延后 \(state.addedMinutes) 分钟）。",
                    "\(state.ruleName) delayed until \(newClock) (+\(state.addedMinutes)m total)."
                ),
                tone: "accent",
                actionID: "cancel-snooze",
                actionTitle: locale.t("撤销延后", "Undo")
            )
            return (state, locale)
        }) else { return }
        if let snoozed {
            let clock = AttendanceTime.formatClockDate(snoozed.delayedUntil, calendar: store.calendar)
            sendLog(level: "info", message: loc.t("已将「\(snoozed.ruleName)」延后至 \(clock)", "Snoozed \(snoozed.ruleName) until \(clock)"))
        }
        rearmScheduleAndRespond(now: now, requestID: requestID, invalidateTarget: "all")
    }

    private func rearmScheduleAndRespond(now: Date, requestID: Any?, invalidateTarget: String = "popover") {
        let nextWakeup = stateLock.withLock { () -> TimeInterval in
            let tick = WifiScheduleEngine.evaluateTick(
                state: store.wifiSchedule,
                workdays: store.workdays,
                companySSIDs: store.companySSIDs,
                hardware: wifiHardwareStatus,
                now: now,
                alertMode: alertMode,
                locale: locale,
                calendar: store.calendar
            )
            nextScheduleWakeupSeconds = tick.nextWakeupSeconds
            return tick.nextWakeupSeconds
        }
        if enableTimers {
            scheduleTimer(active: screenProbe.isScreenActivelyOn(), scheduleWakeupSeconds: nextWakeup)
        }
        syncWifiHostSchedule(now: now)
        pushUpdates(now: now, target: invalidateTarget)
        sendResponse(id: requestID, result: buildCurrentPageDocument(now: now))
    }

    // MARK: - Wi-Fi Schedule Evaluation & Execution

    private func evaluateWifiSchedule(now: Date, refreshHardware: Bool, pushIfUnchanged: Bool) {
        if refreshHardware {
            refreshWifiStatus(requestAuthorization: false, force: true, includeSavedSSIDs: false, now: now)
        }

        stateLock.withLock { store.beginBatch() }
        defer { stateLock.withLock { store.endBatch() } }

        let (outcome, loc, currentAlertMode, currentHardware) = stateLock.withLock {
            () -> (ScheduleTickOutcome?, AttendanceLocale, DisconnectAlertMode, AttendanceWifiStatus) in
            syncCalendarRolloverLocked(now: now)
            let tick = WifiScheduleEngine.evaluateTick(
                state: store.wifiSchedule,
                workdays: store.workdays,
                companySSIDs: store.companySSIDs,
                hardware: wifiHardwareStatus,
                now: now,
                alertMode: alertMode,
                locale: locale,
                calendar: store.calendar
            )
            if let event = tick.actionToExecute, wifiHardwareStatus.hasWifiInterface,
               wifiHardwareStatus.isPowerOn != (event.action == .turnOn),
               !store.reserveWifiSwitch(tick.eventKeysToMarkFired, at: now) {
                nextScheduleWakeupSeconds = 60
                return (nil, locale, alertMode, wifiHardwareStatus)
            }
            nextScheduleWakeupSeconds = tick.nextWakeupSeconds
            if tick.shouldClearExpiredSnooze || tick.shouldClearExpiredSkipDate {
                store.clearExpiredWifiOverrides(
                    clearSnooze: tick.shouldClearExpiredSnooze,
                    clearSkipDate: tick.shouldClearExpiredSkipDate
                )
            }
            if !tick.eventKeysToMarkFired.isEmpty {
                store.markWifiEventsFired(tick.eventKeysToMarkFired, at: now)
            }
            for missed in tick.missedOffEventsToLog {
                store.appendWifiLog(
                    WifiExecutionLogEntry(
                        timestamp: now,
                        action: .turnOff,
                        source: .scheduled,
                        outcome: .skippedSleep,
                        ruleName: missed.ruleName,
                        detail: locale.t(
                            "原定 \(AttendanceTime.formatClockDate(missed.scheduledAt, calendar: store.calendar))",
                            "Planned \(AttendanceTime.formatClockDate(missed.scheduledAt, calendar: store.calendar))"
                        )
                    )
                )
            }
            for skipped in tick.skippedByWifiFilterEvents {
                let outcomeKind: WifiLogOutcome
                let detail: String
                switch tick.wifiMatchStatus {
                case .unavailable:
                    outcomeKind = .skippedWifiUnreadable
                    detail = locale.t("需授予定位服务读取当前 Wi-Fi 名称", "Location permission needed to read Wi-Fi SSID")
                case let .notMatched(current):
                    outcomeKind = .skippedOutsideAllowedWifi
                    detail = current.map { locale.t("当前 Wi-Fi：\($0)", "Current Wi-Fi: \($0)") }
                        ?? locale.t("当前未连接 Wi-Fi", "Not connected to Wi-Fi")
                case .unrestricted, .matched:
                    outcomeKind = .skippedOutsideAllowedWifi
                    detail = ""
                }
                store.appendWifiLog(
                    WifiExecutionLogEntry(
                        timestamp: now,
                        action: skipped.action,
                        source: .scheduled,
                        outcome: outcomeKind,
                        ruleName: skipped.ruleName,
                        detail: detail
                    )
                )
            }
            if let warn = tick.warningEvent {
                store.markWifiEventWarned(warn.key, at: now)
            }
            return (tick, locale, alertMode, wifiHardwareStatus)
        }

        guard let outcome else {
            if enableTimers { scheduleTimer(active: screenProbe.isScreenActivelyOn(), scheduleWakeupSeconds: 60) }
            return
        }

        for skipped in outcome.skippedByWifiFilterEvents {
            let verb = skipped.action == .turnOff ? loc.t("关闭", "off") : loc.t("开启", "on")
            sendLog(
                level: "info",
                message: loc.t(
                    "到达预定时间但当前 Wi-Fi 未命中公司名单，已跳过自动\(verb)（\(skipped.ruleName)）",
                    "Current Wi-Fi outside office list; skipped auto-\(verb) (\(skipped.ruleName))"
                )
            )
        }

        var didMutateUI = !outcome.missedOffEventsToLog.isEmpty
            || !outcome.skippedByWifiFilterEvents.isEmpty
            || outcome.shouldClearExpiredSnooze
            || outcome.shouldClearExpiredSkipDate

        if let warn = outcome.warningEvent {
            didMutateUI = true
            let clock = AttendanceTime.formatClockDate(warn.scheduledAt, calendar: store.calendar)
            sendNotify(
                title: loc.t("即将自动关闭 Wi-Fi", "Wi-Fi Turning Off Soon"),
                body: loc.t(
                    "将在 \(clock) 关闭本机 Wi-Fi。",
                    "Wi-Fi will turn off at \(clock)."
                ),
                tone: "warning",
                dedupeKey: "warn-\(warn.key)",
                cooldownSeconds: 60
            )
        }

        if let event = outcome.actionToExecute {
            didMutateUI = true
            executeScheduledWifiEvent(
                event,
                source: outcome.actionSource,
                wifiMatchStatus: outcome.wifiMatchStatus,
                currentHardware: currentHardware,
                alertMode: currentAlertMode,
                locale: loc,
                now: now
            )
        }

        if enableTimers {
            scheduleTimer(active: screenProbe.isScreenActivelyOn(), scheduleWakeupSeconds: outcome.nextWakeupSeconds)
        }
        syncWifiHostSchedule(now: now)

        if didMutateUI || pushIfUnchanged {
            pushUpdates(now: now, target: "all")
        }
    }

    private func executeScheduledWifiEvent(
        _ event: ScheduledWifiEvent,
        source: WifiLogSource,
        wifiMatchStatus: AttendanceWifiMatchStatus,
        currentHardware: AttendanceWifiStatus,
        alertMode: DisconnectAlertMode,
        locale: AttendanceLocale,
        now: Date
    ) {
        let targetOn = (event.action == .turnOn)
        let matchedWifiDetail: String? = {
            if case let .matched(ssid) = wifiMatchStatus {
                return locale.t("命中 Wi-Fi：\(ssid)", "Matched Wi-Fi: \(ssid)")
            }
            return nil
        }()

        if !currentHardware.hasWifiInterface {
            stateLock.withLock {
                store.appendWifiLog(
                    WifiExecutionLogEntry(
                        timestamp: now,
                        action: event.action,
                        source: source,
                        outcome: .failedError,
                        ruleName: event.ruleName,
                        detail: WifiControlError.noInterface.localizedTitle(locale: locale)
                    )
                )
            }
            return
        }

        if currentHardware.isPowerOn == targetOn {
            stateLock.withLock {
                if store.wifiSchedule.snooze?.eventKey == event.key {
                    store.clearWifiSnooze()
                }
                store.appendWifiLog(
                    WifiExecutionLogEntry(
                        timestamp: now,
                        action: event.action,
                        source: source,
                        outcome: .alreadyInState,
                        ruleName: event.ruleName,
                        detail: matchedWifiDetail
                    )
                )
            }
            return
        }

        let result = setWifiPowerWithHostFallback(targetOn)
        switch result {
        case let .success(updatedStatus):
            stateLock.withLock {
                wifiHardwareStatus = applyHostWifiCapabilityFallback(updatedStatus, supportsHostWifi: hostCapabilities.hostWifi)
                lastWifiRefreshAt = now
                if store.wifiSchedule.snooze?.eventKey == event.key {
                    store.clearWifiSnooze()
                }
                if !targetOn && wifiMatchStatus.isMatched {
                    store.recordAllowedWifiDisconnect(windowEndKey: event.windowEndKey, at: now)
                } else if targetOn {
                    store.clearPendingAllowedWifiDisconnect(matchingEventKey: event.key)
                }
                store.appendWifiLog(
                    WifiExecutionLogEntry(
                        timestamp: now,
                        action: event.action,
                        source: source,
                        outcome: .succeeded,
                        ruleName: event.ruleName,
                        detail: matchedWifiDetail
                    )
                )
            }
            sendLog(
                level: "info",
                message: targetOn
                    ? locale.t("已按计划开启 Wi-Fi（\(event.ruleName)）", "Turned Wi-Fi on per schedule (\(event.ruleName))")
                    : locale.t("已按计划关闭 Wi-Fi（\(event.ruleName)）", "Turned Wi-Fi off per schedule (\(event.ruleName))")
            )
            if alertMode.notifiesOnSwitch {
                let title = targetOn
                    ? locale.t("已自动开启 Wi-Fi", "Wi-Fi Turned On")
                    : locale.t("已自动关闭 Wi-Fi", "Wi-Fi Turned Off")
                let body = targetOn
                    ? locale.t(
                        source == .wakeRecovery
                            ? "休眠唤醒后已按「\(event.ruleName)」自动恢复本机 Wi-Fi。"
                            : "已按规则「\(event.ruleName)」自动开启本机 Wi-Fi。",
                        source == .wakeRecovery
                            ? "Restored local Wi-Fi after wake per \(event.ruleName)."
                            : "Turned local Wi-Fi on per \(event.ruleName)."
                    )
                    : locale.t(
                        "已按规则「\(event.ruleName)」自动关闭本机 Wi-Fi；如需临时用网，手动重新打开后不会被再次强制断开。",
                        "Turned local Wi-Fi off per \(event.ruleName). Turning it back on manually will not be overridden."
                    )
                sendNotify(
                    title: title,
                    body: body,
                    tone: targetOn ? "success" : "neutral",
                    dedupeKey: "exec-\(event.key)",
                    cooldownSeconds: 60
                )
            }

        case let .failure(err):
            let outcome: WifiLogOutcome = err.isPermissionError ? .failedPermission : .failedError
            stateLock.withLock {
                wifiHardwareStatus = AttendanceWifiStatus(
                    interfaceName: wifiHardwareStatus.interfaceName,
                    isPowerOn: wifiHardwareStatus.isPowerOn,
                    currentSSID: wifiHardwareStatus.currentSSID,
                    savedSSIDs: wifiHardwareStatus.savedSSIDs,
                    locationAuthStatus: wifiHardwareStatus.locationAuthStatus,
                    hasActiveEthernet: wifiHardwareStatus.hasActiveEthernet,
                    lastError: err
                )
                store.appendWifiLog(
                    WifiExecutionLogEntry(
                        timestamp: now,
                        action: event.action,
                        source: source,
                        outcome: outcome,
                        ruleName: event.ruleName,
                        detail: err.localizedTitle(locale: locale)
                    )
                )
            }
            sendLog(level: "warning", message: err.localizedMessage(locale: locale))
            if alertMode.notifiesOnSwitch {
                sendNotify(
                    title: err.localizedTitle(locale: locale),
                    body: err.localizedMessage(locale: locale),
                    tone: "critical",
                    dedupeKey: "err-\(event.key)",
                    cooldownSeconds: 120
                )
            }
        }
    }

    // MARK: - Background Sampling, Wi-Fi Refresh, Host Schedule & Backfill

    private func registerMidnightSchedule() {
        // Re-registering an identical daily plan would erase its last delivered date.
        if useHostClock,
           let result = callHostSync(method: "host.schedule.list", params: [:]),
           let items = result["items"] as? [[String: Any]],
           items.contains(where: {
               $0["id"] as? String == Self.midnightScheduleID && $0["kind"] as? String == "daily"
                   && $0["hour"] as? Int == 0 && $0["minute"] as? Int == 1
                   && ($0["weekdays"] as? [Int])?.isEmpty == true
           }) { return }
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

    /// Registers (or cancels) a one-shot Host v2.0+ `host.schedule` wakeup for the next Wi-Fi switch
    /// so macOS sleep/wake triggers immediate recovery via `plugin.scheduleFired` with zero 30s polling wait.
    private func syncWifiHostSchedule(now: Date) {
        let plan: (supported: Bool, nextAt: Date?, needsUpdate: Bool) = stateLock.withLock {
            guard hostCapabilities.hostSchedule && !isShuttingDown else {
                return (false, nil, false)
            }
            let nextDate: Date? = store.wifiSchedule.globalPaused
                ? nil
                : store.scheduleSnapshot(hardware: wifiHardwareStatus, now: now, locale: locale).nextEvent?.scheduledAt
            let nextTS = nextDate?.timeIntervalSince1970
            let changed: Bool
            switch (registeredWifiScheduleAt, nextTS) {
            case (nil, nil): changed = false
            case let (a?, b?): changed = abs(a - b) >= 1.0
            default: changed = true
            }
            if changed {
                registeredWifiScheduleAt = nextTS
            }
            return (true, nextDate, changed)
        }
        guard plan.supported && plan.needsUpdate else { return }

        let performSync: @Sendable () -> Void = { [weak self] in
            guard let self else { return }
            if let nextAt = plan.nextAt {
                let iso = ISO8601DateFormatter().string(from: nextAt)
                _ = self.callHostSync(
                    method: "host.schedule.set",
                    params: [
                        "id": Self.wifiEventScheduleID,
                        "kind": "once",
                        "at": iso,
                    ]
                )
            } else {
                _ = self.callHostSync(
                    method: "host.schedule.cancel",
                    params: ["id": Self.wifiEventScheduleID]
                )
            }
        }

        if enableTimers {
            wifiRefreshQueue.async(execute: performSync)
        } else {
            performSync()
        }
    }

    private func refreshWifiStatus(
        requestAuthorization: Bool,
        force: Bool = false,
        includeSavedSSIDs: Bool = false,
        ttlSeconds: TimeInterval = wifiCacheTTLSeconds,
        skipHostRPCIfUnscoped: Bool = false,
        allowAsyncSWR: Bool = false,
        now: Date = .now
    ) {
        let (supportsHost, supportsHostPermissions, isFresh, isScoped, hasScheduleRules, canUseAsyncSWR): (Bool, Bool, Bool, Bool, Bool, Bool) = stateLock.withLock {
            let elapsed = now.timeIntervalSince(lastWifiRefreshAt)
            let fresh = !requestAuthorization && !force && elapsed >= 0 && elapsed < ttlSeconds
            let swr = allowAsyncSWR && enableTimers && hasCompletedInitialWifiRefresh && !requestAuthorization && !force
            return (
                hostCapabilities.hostWifi,
                hostCapabilities.hostPermissions,
                fresh,
                store.isOfficeWifiScoped,
                !store.wifiSchedule.rules.isEmpty,
                swr
            )
        }
        guard !isFresh else { return }
        if skipHostRPCIfUnscoped && !isScoped && !hasScheduleRules && !requestAuthorization && !force {
            return
        }

        // Stale-While-Revalidate in resident mode: never block `page.render` / `popover.render` / `menubar.render`
        // on CoreWLAN or Host IPC; reply immediately (<2ms) with in-memory snapshot and refresh asynchronously.
        if canUseAsyncSWR {
            let shouldLaunch: Bool = stateLock.withLock {
                guard !wifiRefreshInFlight && !isShuttingDown else { return false }
                wifiRefreshInFlight = true
                return true
            }
            guard shouldLaunch else { return }
            wifiRefreshQueue.async { [weak self] in
                guard let self else { return }
                let changed = self.performWifiStatusFetch(
                    supportsHost: supportsHost,
                    supportsHostPermissions: supportsHostPermissions,
                    requestAuthorization: false,
                    force: false,
                    includeSavedSSIDs: includeSavedSSIDs,
                    skipHostRPCIfUnscoped: skipHostRPCIfUnscoped,
                    isScoped: isScoped,
                    now: Date()
                )
                self.stateLock.withLock { self.wifiRefreshInFlight = false }
                if changed {
                    self.workQueue.async { [weak self] in
                        guard let self, !self.stateLock.withLock({ self.isShuttingDown }) else { return }
                        self.pushUpdates(now: Date(), target: "all")
                    }
                }
            }
            return
        }

        _ = performWifiStatusFetch(
            supportsHost: supportsHost,
            supportsHostPermissions: supportsHostPermissions,
            requestAuthorization: requestAuthorization,
            force: force,
            includeSavedSSIDs: includeSavedSSIDs,
            skipHostRPCIfUnscoped: skipHostRPCIfUnscoped,
            isScoped: isScoped,
            now: now
        )
    }

    @discardableResult
    private func performWifiStatusFetch(
        supportsHost: Bool,
        supportsHostPermissions: Bool,
        requestAuthorization: Bool,
        force: Bool,
        includeSavedSSIDs: Bool,
        skipHostRPCIfUnscoped: Bool,
        isScoped: Bool,
        now: Date
    ) -> Bool {
        let base = wifiProbe.currentStatus(includeSavedSSIDs: includeSavedSSIDs)
        let shouldCallHostRPC = supportsHost && (!skipHostRPCIfUnscoped || isScoped || requestAuthorization || force)
        var merged: AttendanceWifiStatus
        if shouldCallHostRPC {
            let reply = callHostReplySync(
                method: requestAuthorization ? "host.wifi.requestAuthorization" : "host.wifi.status",
                params: [:]
            )
            switch reply {
            case let .result(hostResult):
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
                    locationAuthStatus: (hostSSID != nil || base.currentSSID != nil) ? .authorized : hostAuth,
                    hasActiveEthernet: base.hasActiveEthernet,
                    lastError: base.lastError
                )
            case let .rpcError(code, _) where code == -32006:
                merged = AttendanceWifiStatus(
                    interfaceName: base.interfaceName,
                    isPowerOn: base.isPowerOn,
                    currentSSID: nil,
                    savedSSIDs: base.savedSSIDs,
                    locationAuthStatus: .permissionRevokedByHost,
                    hasActiveEthernet: base.hasActiveEthernet,
                    lastError: base.lastError
                )
            case .rpcError, .unavailable:
                merged = applyHostWifiCapabilityFallback(base, supportsHostWifi: supportsHost)
            }
        } else if !supportsHost && supportsHostPermissions && requestAuthorization {
            // Explicit user `page.action` fallback when Host advertises `host.permissions` without `host.wifi`.
            let reqReply = callHostReplySync(
                method: "host.permissions.request",
                params: ["permission": "system.wifiSSID"]
            )
            if case let .rpcError(code, _) = reqReply, code == -32006 {
                merged = AttendanceWifiStatus(
                    interfaceName: base.interfaceName,
                    isPowerOn: base.isPowerOn,
                    currentSSID: nil,
                    savedSSIDs: base.savedSSIDs,
                    locationAuthStatus: .permissionRevokedByHost,
                    hasActiveEthernet: base.hasActiveEthernet,
                    lastError: base.lastError
                )
            } else {
                merged = applyHostWifiCapabilityFallback(base, supportsHostWifi: supportsHost)
            }
        } else {
            merged = applyHostWifiCapabilityFallback(base, supportsHostWifi: supportsHost)
        }

        // Read-only `host.permissions.status` sync (NEVER calls `host.permissions.request` here):
        // reconciles user-disabled reuse toggles and clears resolved Host Privileged Helper errors on retry/refresh.
        let existingError = stateLock.withLock { wifiHardwareStatus.lastError }
        var helperErrorOverride: WifiControlError?? = nil
        let shouldQueryPermissionStatus = supportsHostPermissions && (
            existingError?.isPrivilegedHelperError == true
                || (force && merged.locationAuthStatus != .authorized)
                || merged.locationAuthStatus == .permissionRevokedByHost
        )
        if shouldQueryPermissionStatus,
           case let .result(permResult) = callHostReplySync(method: "host.permissions.status", params: [:]),
           let perms = permResult["permissions"] as? [String: Any] {
            if let wifiPerm = perms["system.wifiSSID"] as? [String: Any] {
                let granted = (wifiPerm["grantedByUser"] as? Bool) ?? true
                if !granted {
                    merged = AttendanceWifiStatus(
                        interfaceName: merged.interfaceName,
                        isPowerOn: merged.isPowerOn,
                        currentSSID: nil,
                        savedSSIDs: merged.savedSSIDs,
                        locationAuthStatus: .permissionRevokedByHost,
                        hasActiveEthernet: merged.hasActiveEthernet,
                        lastError: merged.lastError
                    )
                }
            }
            if existingError?.isPrivilegedHelperError == true,
               let helperPerm = perms["system.privilegedHelper"] as? [String: Any] {
                let osStatus = (helperPerm["osStatus"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let granted = (helperPerm["grantedByUser"] as? Bool) ?? true
                let reusable = (helperPerm["reusable"] as? Bool) ?? false
                if !granted {
                    helperErrorOverride = .some(.privilegedHelperPermissionRevoked)
                } else if reusable && osStatus == "authorized" {
                    wifiProbe.clearLastError()
                    helperErrorOverride = .some(nil)
                } else if osStatus == "requiresApproval" || osStatus == "helperRequiresApproval" {
                    helperErrorOverride = .some(.privilegedHelperRequiresApproval)
                } else if osStatus == "notInstalled" || osStatus == "notDetermined" || osStatus == "helperNotInstalled" {
                    helperErrorOverride = .some(.privilegedHelperNotInstalled)
                }
            }
        }

        return stateLock.withLock {
            let previous = wifiHardwareStatus
            if hasCompletedInitialWifiRefresh && merged.isPowerOn && !wifiHardwareStatus.isPowerOn {
                store.clearPendingAllowedWifiDisconnect()
            }
            let resolvedError: WifiControlError?
            if let override = helperErrorOverride {
                resolvedError = override
            } else if merged.lastError == nil, wifiHardwareStatus.lastError != nil, merged.isPowerOn == wifiHardwareStatus.isPowerOn {
                resolvedError = wifiHardwareStatus.lastError
            } else {
                resolvedError = merged.lastError
            }
            wifiHardwareStatus = AttendanceWifiStatus(
                interfaceName: merged.interfaceName,
                isPowerOn: merged.isPowerOn,
                currentSSID: merged.currentSSID,
                savedSSIDs: merged.savedSSIDs,
                locationAuthStatus: merged.locationAuthStatus,
                hasActiveEthernet: merged.hasActiveEthernet,
                lastError: resolvedError
            )
            hasCompletedInitialWifiRefresh = true
            lastWifiRefreshAt = now
            return wifiHardwareStatus != previous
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
            locationAuthStatus: .hostUpgradeRequired,
            hasActiveEthernet: status.hasActiveEthernet,
            lastError: status.lastError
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
        isBackgroundTick: Bool = false,
        allowAsyncWifiSWR: Bool = false
    ) {
        if refreshWifi {
            refreshWifiStatus(
                requestAuthorization: false,
                force: forceWifiRefresh,
                includeSavedSSIDs: includeSavedSSIDs,
                ttlSeconds: isBackgroundTick ? Self.backgroundWifiCacheTTLSeconds : Self.wifiCacheTTLSeconds,
                skipHostRPCIfUnscoped: isBackgroundTick,
                allowAsyncSWR: allowAsyncWifiSWR,
                now: now
            )
        }
        let isOn = screenProbe.isScreenActivelyOn()
        let keyReading = stateLock.withLock { store.countsKeys } ? keyboardProbe.currentReading() : nil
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

    private func scheduleTimer(active: Bool, scheduleWakeupSeconds: TimeInterval? = nil) {
        let baseInterval = active ? Self.activeSampleIntervalSeconds : Self.idleSampleIntervalSeconds
        let effectiveScheduleWakeup: TimeInterval = stateLock.withLock {
            let candidate = scheduleWakeupSeconds ?? nextScheduleWakeupSeconds
            let hasActiveRules = !store.wifiSchedule.globalPaused && store.wifiSchedule.rules.contains(where: \.enabled)
            return hasActiveRules ? candidate : baseInterval
        }
        let interval = max(1.0, min(baseInterval, effectiveScheduleWakeup))
        let leeway: DispatchTimeInterval = interval <= 5.0
            ? .milliseconds(250)
            : (active ? .seconds(2) : .seconds(5))
        let shouldRebuild = stateLock.withLock { () -> Bool in
            guard !isShuttingDown else { return false }
            if (useHostClock || sampleTimer != nil) && abs(currentTimerIntervalSeconds - interval) < 0.5 {
                return false
            }
            return true
        }
        guard shouldRebuild else { return }
        if stateLock.withLock({ useHostClock }) {
            stateLock.withLock { currentTimerIntervalSeconds = interval }
            sendNotification(method: "host.schedule.live", params: ["seconds": interval])
            return
        }

        stopTimer()
        let source = DispatchSource.makeTimerSource(queue: workQueue)
        source.schedule(wallDeadline: .now() + interval, repeating: interval, leeway: leeway)
        source.setEventHandler { [weak self] in
            self?.sampleBackground(now: Date())
        }
        stateLock.withLock {
            sampleTimer = source
            currentTimerIntervalSeconds = interval
        }
        source.resume()
    }

    private func sampleBackground(now: Date) {
        sampleLiveScreen(
            now: now,
            shouldPush: true,
            refreshWifi: true,
            forceWifiRefresh: false,
            includeSavedSSIDs: false,
            isBackgroundTick: true
        )
        evaluateWifiSchedule(now: now, refreshHardware: false, pushIfUnchanged: false)
        let shouldPeriodicBackfill = stateLock.withLock {
            !isShuttingDown
                && !store.isOfficeWifiScoped
                && now.timeIntervalSince(lastBackfillAttemptAt) >= 15 * 60
        }
        if shouldPeriodicBackfill {
            triggerAsyncBackfill(now: now, fullLookback: false)
        }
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
            if hostCapabilities.instruments {
                return AttendancePresenter.workDocument(summary,store:store,wifi:wifiScope,page:workPage,
                    banner:banner,compact:false,locale:locale,now:now,monthlyGrid:hostCapabilities.monthlyGrid)
            }
            let scheduleSnap = store.scheduleSnapshot(hardware: wifiHardwareStatus, now: now, locale: locale)
            let chartMetric = store.chartMetric
            let chartRange = store.chartRange
            let trendDays: [TrendDayPoint] = (hostCapabilities.chartRawScale && chartRange == .last90Days)
                ? store.trendDays(lastDays: 90, now: now)
                : []
            let heatmapDays: [HeatmapDayCell] = hostCapabilities.heatmap
                ? store.heatmapDays(weeks: 16, now: now)
                : []
            let document = AttendancePresenter.pageDocument(
                summary: summary,
                wifiScope: wifiScope,
                workdays: store.workdays,
                wifiSchedule: store.wifiSchedule,
                scheduleSnapshot: scheduleSnap,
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
            return document
        }
    }

    private func pushUpdates(now: Date, target: String, forceMenuBar: Bool = false) {
        let (payload, shouldPushMenuBar): ([String: Any], Bool) = stateLock.withLock {
            syncCalendarRolloverLocked(now: now)
            let summary = store.menuBarSummary(now: now)
            let wifiScope = currentWifiScopeLocked()
            let scheduleSnap = store.scheduleSnapshot(hardware: wifiHardwareStatus, now: now, locale: locale)
            let built = AttendancePresenter.menuBarPayload(
                summary: summary,
                wifiScope: wifiScope,
                workdays: store.workdays,
                wifiSchedule: store.wifiSchedule,
                scheduleSnapshot: scheduleSnap,
                countsKeys: store.countsKeys,
                locale: locale,
                now: now,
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
        if case let .result(res) = callHostReplySync(method: method, params: params, timeoutSeconds: timeoutSeconds) {
            return res
        }
        return nil
    }

    private func callHostReplySync(method: String, params: [String: Any], timeoutSeconds: TimeInterval = 2.5) -> HostRPCReply {
        if let customHostCaller {
            guard let raw = customHostCaller(method, params) else {
                return .unavailable
            }
            if let errDict = raw["error"] as? [String: Any], let code = errDict["code"] as? Int {
                return .rpcError(code: code, message: (errDict["message"] as? String) ?? "")
            }
            return .result(raw)
        }
        // In unit tests with customWriter (no stdin loop), do not block on stdio.
        if customWriter != nil {
            return .unavailable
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
        guard waited == .success else { return .unavailable }
        return pending.reply()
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
        if let errDict = envelope["error"] as? [String: Any], let code = errDict["code"] as? Int {
            pending.complete(reply: .rpcError(code: code, message: (errDict["message"] as? String) ?? ""))
        } else if let result = envelope["result"] as? [String: Any] {
            pending.complete(reply: .result(result))
        } else {
            pending.complete(reply: .unavailable)
        }
    }

    private func cancelAllPendingHostCalls() {
        let all = hostCallLock.withLock { () -> [PendingAttendanceHostReply] in
            let values = Array(pendingHostCalls.values)
            pendingHostCalls.removeAll()
            return values
        }
        for item in all {
            item.complete(reply: .unavailable)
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

    private func sendNotify(title: String, body: String, tone: String, dedupeKey: String, cooldownSeconds: Int) {
        sendNotification(
            method: "host.notify",
            params: [
                "title": title,
                "body": body,
                "tone": tone,
                "dedupeKey": dedupeKey,
                "cooldownSeconds": cooldownSeconds,
            ]
        )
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

private enum HostRPCReply: @unchecked Sendable {
    case result([String: Any])
    case rpcError(code: Int, message: String)
    case unavailable
}

private final class PendingAttendanceHostReply: @unchecked Sendable {
    let semaphore = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var payload: HostRPCReply = .unavailable

    func complete(reply: HostRPCReply) {
        lock.withLock { payload = reply }
        semaphore.signal()
    }

    func reply() -> HostRPCReply {
        lock.withLock { payload }
    }
}

private struct UncheckedJSONBox: @unchecked Sendable {
    let value: [String: Any]
    init(_ value: [String: Any]) { self.value = value }
}
