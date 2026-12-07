import Darwin
import Foundation

/// Resident JSON-RPC 2.0 stdio server for `com.aibro.plugin.wifi-schedule` (定时断网).
///
/// Design guarantees:
/// - Stdin loop handles `plugin.shutdown` immediately so host teardown never stalls.
/// - Uses wall-clock `DispatchSourceTimer` (`wallDeadline`) so macOS sleep/wake and clock jumps
///   re-evaluate immediately without requiring AppKit RunLoop.
/// - Real-time `CWEventDelegate` reflects manual Control Center Wi-Fi switches within <100ms
///   and respects manual overrides without bouncing Wi-Fi back off.
public final class WifiScheduleServer: @unchecked Sendable {
    public typealias LineWriter = @Sendable ([String: Any]) -> Void

    private let writeLock = NSLock()
    private let stateLock = NSLock()
    private let workQueue = DispatchQueue(label: "com.aibro.plugin.wifi-schedule.work", qos: .utility)

    private let store: WifiScheduleStore
    private let wifiController: any WifiControlling
    private let customWriter: LineWriter?
    private let enableTimers: Bool

    private var locale: ScheduleLocale = .zhHans
    private var alertMode: DisconnectAlertMode = .warnAndNotify
    private var hardwareStatus: WifiHardwareStatus
    private var banner: StatusBanner?
    private var tickTimer: DispatchSourceTimer?
    private var lastMenuBarSignature: String?
    private var isShuttingDown = false

    public init(
        calendar: Calendar = .current,
        wifiController: (any WifiControlling)? = nil,
        initialConfig: WifiScheduleConfig = WifiScheduleConfig(),
        writer: LineWriter? = nil,
        enableTimers: Bool = true
    ) {
        self.store = WifiScheduleStore(calendar: calendar, initialConfig: initialConfig)
        let controller = wifiController ?? CoreWLANWifiController()
        self.wifiController = controller
        self.hardwareStatus = controller.currentStatus()
        self.customWriter = writer
        self.enableTimers = enableTimers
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

    /// Synchronous schedule tick evaluation entrypoint for unit tests.
    public func runTickSync(now: Date = .now) {
        evaluateSchedule(now: now, refreshHardware: true, pushIfUnchanged: false)
    }

    private func beginShutdown() {
        stopTimer()
        wifiController.stopMonitoring()
        stateLock.withLock {
            isShuttingDown = true
            store.flushIfDirty(force: true)
        }
    }

    // MARK: - JSON-RPC Dispatch

    private func handleMessage(_ message: [String: Any], now: Date = .now) {
        guard !stateLock.withLock({ isShuttingDown }) else { return }
        guard let method = message["method"] as? String else { return }
        let requestID = message["id"]
        let params = message["params"] as? [String: Any] ?? [:]

        switch method {
        case "plugin.handshake":
            let incomingLocale = ScheduleLocale(raw: params["locale"] as? String)
            let dataDirectory = params["dataDirectory"] as? String
            let options = params["options"] as? [String: Any] ?? [:]
            let incomingAlert = DisconnectAlertMode(rawOption: options["disconnectAlert"])
            let freshStatus = wifiController.currentStatus()

            let loadWarning: String? = stateLock.withLock {
                locale = incomingLocale
                alertMode = incomingAlert
                hardwareStatus = freshStatus
                return store.configure(dataDirectory: dataDirectory, now: now)
            }

            sendResponse(id: requestID, result: [
                "protocolVersion": 1,
                "pluginID": WifiSchedulePresenter.pluginID,
                "pluginVersion": WifiSchedulePresenter.pluginVersion,
                "capabilities": ["companion", "ui.page", "ui.popover", "host.events"],
            ])

            if let loadWarning {
                sendLog(level: "warning", message: loadWarning)
            }
            sendLog(
                level: "info",
                message: incomingLocale.t(
                    "定时断网 v\(WifiSchedulePresenter.pluginVersion) 已就绪（接口：\(freshStatus.interfaceName ?? "未检测")）",
                    "Wi-Fi Schedule v\(WifiSchedulePresenter.pluginVersion) ready (interface: \(freshStatus.interfaceName ?? "none"))"
                )
            )

            evaluateSchedule(now: now, refreshHardware: false, pushIfUnchanged: true)

            if enableTimers {
                wifiController.startMonitoring { [weak self] updatedStatus in
                    guard let self else { return }
                    self.workQueue.async {
                        self.handleExternalHardwareChange(updatedStatus, now: .now)
                    }
                }
            }

        case "plugin.localeChanged":
            let incomingLocale = ScheduleLocale(raw: params["locale"] as? String)
            stateLock.withLock { locale = incomingLocale }
            pushUpdates(now: now, target: "all")

        case "plugin.optionsChanged":
            let rawOptions = (params["options"] as? [String: Any]) ?? params
            let incomingAlert = DisconnectAlertMode(rawOption: rawOptions["disconnectAlert"])
            stateLock.withLock { alertMode = incomingAlert }
            pushUpdates(now: now, target: "all")

        case "menubar.render":
            refreshHardwareStatus()
            let payload = buildCurrentMenuBarPayload(now: now)
            sendResponse(id: requestID, result: payload)

        case "popover.render":
            refreshHardwareStatus()
            let doc = buildCurrentPopoverDocument(now: now)
            sendResponse(id: requestID, result: doc)

        case "page.render":
            let forceRefresh = (params["forceRefresh"] as? Bool) == true
            refreshHardwareStatus()
            if forceRefresh {
                evaluateSchedule(now: now, refreshHardware: false, pushIfUnchanged: false)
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

    // MARK: - Actions

    private func handlePageAction(requestID: Any?, params: [String: Any], now: Date) {
        let actionID = params["actionId"] as? String ?? ""
        let payload = params["payload"] as? [String: Any] ?? [:]

        switch actionID {
        case "wifi-off":
            handleManualWifiToggle(enable: false, requestID: requestID, now: now)

        case "wifi-on":
            handleManualWifiToggle(enable: true, requestID: requestID, now: now)

        case "apply-preset":
            let (rule, loc) = stateLock.withLock { () -> (WifiScheduleRule, ScheduleLocale) in
                let created = store.applyRecommendedPreset(locale: locale, now: now)
                banner = StatusBanner(
                    title: locale.t("已启用推荐工作日计划", "Workday Schedule Added"),
                    message: locale.t(
                        "工作日（\(ScheduleWeekdays.summary(store.config.workdays, locale: locale))）将在 22:30 自动关闭 Wi-Fi，次日 08:30 自动恢复开启。",
                        "Wi-Fi will turn off at 22:30 and restore at 08:30 next morning on workdays (\(ScheduleWeekdays.summary(store.config.workdays, locale: locale)))."
                    ),
                    tone: "success"
                )
                return (created, locale)
            }
            sendLog(level: "info", message: loc.t("已启用推荐计划：\(rule.displayName(locale: loc))", "Applied preset: \(rule.displayName(locale: loc))"))
            rearmTimerAndPush(now: now, requestID: requestID)

        case "add-rule":
            handleAddRule(payload: payload, requestID: requestID, now: now)

        case "edit-workdays":
            handleEditWorkdays(payload: payload, requestID: requestID, now: now)

        case "snooze-30":
            handleSnooze(addMinutes: 30, requestID: requestID, now: now)

        case "cancel-snooze":
            let loc = stateLock.withLock { () -> ScheduleLocale in
                store.clearSnooze()
                banner = nil
                return locale
            }
            sendLog(level: "info", message: loc.t("已取消延后断网", "Cancelled snooze"))
            rearmTimerAndPush(now: now, requestID: requestID)

        case "toggle-skip-today":
            let (skipped, loc) = stateLock.withLock { () -> (Bool, ScheduleLocale) in
                let isSkipped = store.toggleSkipToday(now: now)
                banner = isSkipped
                    ? StatusBanner(
                        title: locale.t("已跳过今日定时", "Skipped Today"),
                        message: locale.t(
                            "今天不再自动开关 Wi-Fi，明日 00:00 自动恢复正常计划。",
                            "Today's schedules are skipped and will automatically resume tomorrow at 00:00."
                        ),
                        tone: "neutral"
                    )
                    : nil
                return (isSkipped, locale)
            }
            sendLog(
                level: "info",
                message: skipped
                    ? loc.t("已跳过今日定时断网", "Skipped today's Wi-Fi schedules")
                    : loc.t("已恢复今日定时断网", "Resumed today's Wi-Fi schedules")
            )
            rearmTimerAndPush(now: now, requestID: requestID)

        case "toggle-pause":
            let (paused, loc) = stateLock.withLock { () -> (Bool, ScheduleLocale) in
                let isPaused = store.toggleGlobalPaused(now: now)
                banner = nil
                return (isPaused, locale)
            }
            sendLog(
                level: "info",
                message: paused
                    ? loc.t("已暂停全部定时断网计划", "Paused all Wi-Fi schedules")
                    : loc.t("已恢复定时断网计划", "Resumed Wi-Fi schedules")
            )
            rearmTimerAndPush(now: now, requestID: requestID)

        case "dismiss-banner":
            stateLock.withLock { banner = nil }
            sendResponse(id: requestID, result: buildCurrentPageDocument(now: now))

        default:
            if actionID.hasPrefix("edit-rule-") {
                let ruleID = (payload["ruleId"] as? String) ?? String(actionID.dropFirst("edit-rule-".count))
                handleEditRule(ruleID: ruleID, payload: payload, requestID: requestID, now: now)
            } else if actionID.hasPrefix("toggle-rule-") {
                let ruleID = (payload["ruleId"] as? String) ?? String(actionID.dropFirst("toggle-rule-".count))
                handleToggleRule(ruleID: ruleID, requestID: requestID, now: now)
            } else {
                sendResponse(id: requestID, result: buildCurrentPageDocument(now: now))
            }
        }
    }

    private func handleManualWifiToggle(enable: Bool, requestID: Any?, now: Date) {
        let action: WifiActionKind = enable ? .turnOn : .turnOff
        let result = wifiController.setPower(enable)

        let (loc, errOpt) = stateLock.withLock { () -> (ScheduleLocale, WifiControlError?) in
            switch result {
            case let .success(status):
                hardwareStatus = status
                banner = nil
                store.appendLog(
                    WifiExecutionLogEntry(
                        timestamp: now,
                        action: action,
                        source: .manual,
                        outcome: .succeeded
                    )
                )
                return (locale, nil)
            case let .failure(err):
                hardwareStatus = WifiHardwareStatus(
                    interfaceName: hardwareStatus.interfaceName,
                    isPowerOn: hardwareStatus.isPowerOn,
                    hasActiveEthernet: hardwareStatus.hasActiveEthernet,
                    lastError: err
                )
                let outcome: WifiLogOutcome = {
                    if case .authorizationRequired = err { return .failedPermission }
                    return .failedError
                }()
                store.appendLog(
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
        rearmTimerAndPush(now: now, requestID: requestID)
    }

    private func handleAddRule(payload: [String: Any], requestID: Any?, now: Date) {
        let values = payload["values"] as? [String: Any] ?? payload
        let nameRaw = (values["name"] as? String) ?? ""
        let offRaw = (values["offTime"] as? String) ?? ""
        let onRaw = (values["onTime"] as? String) ?? ""
        let scopeRaw = (values["dayScope"] as? String) ?? RuleDayScope.workdays.rawValue
        let customDaysRaw = (values["customWeekdays"] as? String) ?? ""
        let enabled = values["enabled"] == nil ? true : boolValue(values["enabled"])

        let (result, loc) = stateLock.withLock { () -> (Result<WifiScheduleRule, ScheduleValidationError>, ScheduleLocale) in
            let res = store.addRule(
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
                    title: locale.t("已保存定时规则", "Schedule Saved"),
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
        }

        if case let .success(rule) = result {
            sendLog(level: "info", message: loc.t("已新增定时规则：\(rule.displayName(locale: loc))", "Added rule: \(rule.displayName(locale: loc))"))
        }
        rearmTimerAndPush(now: now, requestID: requestID)
    }

    private func handleEditRule(ruleID: String, payload: [String: Any], requestID: Any?, now: Date) {
        let values = payload["values"] as? [String: Any] ?? payload
        let nameRaw = (values["name"] as? String) ?? ""
        let offRaw = (values["offTime"] as? String) ?? ""
        let onRaw = (values["onTime"] as? String) ?? ""
        let scopeRaw = (values["dayScope"] as? String) ?? RuleDayScope.workdays.rawValue
        let customDaysRaw = (values["customWeekdays"] as? String) ?? ""
        let enabled = values["enabled"] == nil ? true : boolValue(values["enabled"])
        let deleteRule = boolValue(values["deleteRule"])

        let (result, loc) = stateLock.withLock { () -> (Result<WifiScheduleRule?, ScheduleValidationError>, ScheduleLocale) in
            let res = store.updateRule(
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
        }

        if case let .success(updated) = result {
            if let updated {
                sendLog(level: "info", message: loc.t("已更新定时规则：\(updated.displayName(locale: loc))", "Updated rule: \(updated.displayName(locale: loc))"))
            } else {
                sendLog(level: "info", message: loc.t("已删除定时规则：\(ruleID)", "Deleted rule: \(ruleID)"))
            }
        }
        rearmTimerAndPush(now: now, requestID: requestID)
    }

    private func handleToggleRule(ruleID: String, requestID: Any?, now: Date) {
        let (toggled, loc) = stateLock.withLock { () -> (WifiScheduleRule?, ScheduleLocale) in
            let updated = store.toggleRule(id: ruleID, now: now)
            banner = nil
            return (updated, locale)
        }
        if let toggled {
            sendLog(
                level: "info",
                message: toggled.enabled
                    ? loc.t("已启用规则：\(toggled.displayName(locale: loc))", "Enabled rule: \(toggled.displayName(locale: loc))")
                    : loc.t("已停用规则：\(toggled.displayName(locale: loc))", "Disabled rule: \(toggled.displayName(locale: loc))")
            )
        }
        rearmTimerAndPush(now: now, requestID: requestID)
    }

    private func handleEditWorkdays(payload: [String: Any], requestID: Any?, now: Date) {
        let values = payload["values"] as? [String: Any] ?? payload
        let keys = ["mon", "tue", "wed", "thu", "fri", "sat", "sun"]
        var selected: [Int] = []
        for (idx, key) in keys.enumerated() where boolValue(values[key]) {
            selected.append(idx + 1)
        }

        let (result, loc) = stateLock.withLock { () -> (Result<[Int], ScheduleValidationError>, ScheduleLocale) in
            let res = store.updateWorkdays(selected, now: now)
            switch res {
            case let .success(days):
                let summary = ScheduleWeekdays.summary(days, locale: locale)
                banner = StatusBanner(
                    title: locale.t("已更新自定义工作日", "Custom Workdays Updated"),
                    message: locale.t(
                        "当前工作日：\(summary)，所有绑定工作日的定时规则已同步生效。",
                        "Active workdays: \(summary). All workday rules updated."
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
        }

        if case let .success(days) = result {
            let summary = ScheduleWeekdays.summary(days, locale: loc)
            sendLog(level: "info", message: loc.t("自定义工作日已更新为：\(summary)", "Updated workdays: \(summary)"))
        }
        rearmTimerAndPush(now: now, requestID: requestID)
    }

    private func handleSnooze(addMinutes: Int, requestID: Any?, now: Date) {
        let (snoozed, loc) = stateLock.withLock { () -> (WifiSnoozeState?, ScheduleLocale) in
            let snap = WifiScheduleEngine.buildSnapshot(
                config: store.config,
                hardware: hardwareStatus,
                now: now,
                locale: locale,
                calendar: store.calendar
            )
            guard let nextOff = snap.nextTurnOff else {
                return (nil, locale)
            }
            let state = store.snoozeNextTurnOff(event: nextOff, addMinutes: addMinutes, now: now)
            let newClock = ScheduleTime.formatClockDate(state.delayedUntil, calendar: store.calendar)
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
        }
        if let snoozed {
            let clock = ScheduleTime.formatClockDate(snoozed.delayedUntil, calendar: store.calendar)
            sendLog(level: "info", message: loc.t("已将「\(snoozed.ruleName)」延后至 \(clock)", "Snoozed \(snoozed.ruleName) until \(clock)"))
        }
        rearmTimerAndPush(now: now, requestID: requestID)
    }

    // MARK: - Scheduler Evaluation & Hardware Events

    private func handleExternalHardwareChange(_ status: WifiHardwareStatus, now: Date) {
        let changed = stateLock.withLock { () -> Bool in
            guard !isShuttingDown else { return false }
            let diff = status != hardwareStatus
            hardwareStatus = status
            return diff
        }
        if changed {
            pushUpdates(now: now, target: "all")
        }
    }

    private func refreshHardwareStatus() {
        let fresh = wifiController.currentStatus()
        stateLock.withLock {
            // Preserve lastError from failed write attempts unless hardware state changed or recovered.
            if fresh.lastError == nil, hardwareStatus.lastError != nil, fresh.isPowerOn == hardwareStatus.isPowerOn {
                hardwareStatus = WifiHardwareStatus(
                    interfaceName: fresh.interfaceName,
                    isPowerOn: fresh.isPowerOn,
                    hasActiveEthernet: fresh.hasActiveEthernet,
                    lastError: hardwareStatus.lastError
                )
            } else {
                hardwareStatus = fresh
            }
        }
    }

    private func evaluateSchedule(now: Date, refreshHardware: Bool, pushIfUnchanged: Bool) {
        if refreshHardware {
            refreshHardwareStatus()
        }

        let (outcome, loc, currentAlertMode, currentHardware) = stateLock.withLock {
            () -> (ScheduleTickOutcome, ScheduleLocale, DisconnectAlertMode, WifiHardwareStatus) in
            let tick = WifiScheduleEngine.evaluateTick(
                config: store.config,
                hardware: hardwareStatus,
                now: now,
                alertMode: alertMode,
                locale: locale,
                calendar: store.calendar
            )
            if tick.shouldClearExpiredSnooze || tick.shouldClearExpiredSkipDate {
                store.clearExpiredOverrides(
                    clearSnooze: tick.shouldClearExpiredSnooze,
                    clearSkipDate: tick.shouldClearExpiredSkipDate
                )
            }
            if !tick.eventKeysToMarkFired.isEmpty {
                store.markEventsFired(tick.eventKeysToMarkFired, at: now)
            }
            for missed in tick.missedOffEventsToLog {
                store.appendLog(
                    WifiExecutionLogEntry(
                        timestamp: now,
                        action: .turnOff,
                        source: .scheduled,
                        outcome: .skippedSleep,
                        ruleName: missed.ruleName,
                        detail: locale.t(
                            "原定 \(ScheduleTime.formatClockDate(missed.scheduledAt, calendar: store.calendar))",
                            "Planned \(ScheduleTime.formatClockDate(missed.scheduledAt, calendar: store.calendar))"
                        )
                    )
                )
            }
            if let warn = tick.warningEvent {
                store.markEventWarned(warn.key, at: now)
            }
            return (tick, locale, alertMode, hardwareStatus)
        }

        var didMutateUI = !outcome.missedOffEventsToLog.isEmpty
            || outcome.shouldClearExpiredSnooze
            || outcome.shouldClearExpiredSkipDate

        if let warn = outcome.warningEvent {
            didMutateUI = true
            let clock = ScheduleTime.formatClockDate(warn.scheduledAt, calendar: store.calendar)
            sendNotify(
                title: loc.t("即将自动关闭 Wi-Fi", "Wi-Fi Turning Off Soon"),
                body: loc.t(
                    "规则「\(warn.ruleName)」将在 1 分钟后（\(clock)）关闭本机 Wi-Fi，可在菜单栏延后 30 分钟或跳过今日。",
                    "\(warn.ruleName) will turn off Wi-Fi at \(clock). Open the menu bar to snooze 30m or skip today."
                ),
                tone: "warning",
                dedupeKey: "warn-\(warn.key)",
                cooldownSeconds: 60
            )
        }

        if let event = outcome.actionToExecute {
            didMutateUI = true
            executeScheduledEvent(
                event,
                source: outcome.actionSource,
                currentHardware: currentHardware,
                alertMode: currentAlertMode,
                locale: loc,
                now: now
            )
        }

        if enableTimers {
            armTimer(afterSeconds: outcome.nextWakeupSeconds)
        }

        let currentSignature = menuBarSignature(for: buildCurrentMenuBarPayload(now: now))
        let menuBarChanged = stateLock.withLock { currentSignature != lastMenuBarSignature }

        if didMutateUI || pushIfUnchanged || menuBarChanged {
            pushUpdates(now: now, target: "all")
        }
    }

    private func executeScheduledEvent(
        _ event: ScheduledWifiEvent,
        source: WifiLogSource,
        currentHardware: WifiHardwareStatus,
        alertMode: DisconnectAlertMode,
        locale: ScheduleLocale,
        now: Date
    ) {
        let targetOn = (event.action == .turnOn)

        if !currentHardware.hasWifiInterface {
            stateLock.withLock {
                store.appendLog(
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
                if store.config.snooze?.eventKey == event.key {
                    store.clearSnooze()
                }
                store.appendLog(
                    WifiExecutionLogEntry(
                        timestamp: now,
                        action: event.action,
                        source: source,
                        outcome: .alreadyInState,
                        ruleName: event.ruleName
                    )
                )
            }
            return
        }

        let result = wifiController.setPower(targetOn)
        switch result {
        case let .success(updatedStatus):
            stateLock.withLock {
                hardwareStatus = updatedStatus
                if store.config.snooze?.eventKey == event.key {
                    store.clearSnooze()
                }
                store.appendLog(
                    WifiExecutionLogEntry(
                        timestamp: now,
                        action: event.action,
                        source: source,
                        outcome: .succeeded,
                        ruleName: event.ruleName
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
            let outcome: WifiLogOutcome = {
                if case .authorizationRequired = err { return .failedPermission }
                return .failedError
            }()
            stateLock.withLock {
                hardwareStatus = WifiHardwareStatus(
                    interfaceName: hardwareStatus.interfaceName,
                    isPowerOn: hardwareStatus.isPowerOn,
                    hasActiveEthernet: hardwareStatus.hasActiveEthernet,
                    lastError: err
                )
                store.appendLog(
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

    // MARK: - Wall-Clock Timer (Sleep/Wake Responsive)

    private func armTimer(afterSeconds seconds: TimeInterval) {
        stopTimer()
        guard !stateLock.withLock({ isShuttingDown }) else { return }

        let delay = max(1.0, min(30.0, seconds))
        let source = DispatchSource.makeTimerSource(queue: workQueue)
        // Use wallDeadline so macOS sleep/wake immediately fires any overdue schedule check.
        source.schedule(
            wallDeadline: .now() + delay,
            repeating: .never,
            leeway: .milliseconds(500)
        )
        source.setEventHandler { [weak self] in
            guard let self else { return }
            guard !self.stateLock.withLock({ self.isShuttingDown }) else { return }
            self.evaluateSchedule(now: .now, refreshHardware: true, pushIfUnchanged: false)
        }
        stateLock.withLock { tickTimer = source }
        source.resume()
    }

    private func stopTimer() {
        let existing = stateLock.withLock { () -> DispatchSourceTimer? in
            let current = tickTimer
            tickTimer = nil
            return current
        }
        existing?.cancel()
    }

    private func rearmTimerAndPush(now: Date, requestID: Any?) {
        if enableTimers {
            let wakeup = stateLock.withLock { () -> TimeInterval in
                WifiScheduleEngine.evaluateTick(
                    config: store.config,
                    hardware: hardwareStatus,
                    now: now,
                    alertMode: alertMode,
                    locale: locale,
                    calendar: store.calendar
                ).nextWakeupSeconds
            }
            armTimer(afterSeconds: wakeup)
        }
        pushUpdates(now: now, target: "popover")
        sendResponse(id: requestID, result: buildCurrentPageDocument(now: now))
    }

    // MARK: - Document Builders & JSON-RPC Transport

    private func buildCurrentMenuBarPayload(now: Date) -> [String: Any] {
        stateLock.withLock {
            let snapshot = WifiScheduleEngine.buildSnapshot(
                config: store.config,
                hardware: hardwareStatus,
                now: now,
                locale: locale,
                calendar: store.calendar
            )
            return WifiSchedulePresenter.menuBarPayload(
                config: store.config,
                hardware: hardwareStatus,
                snapshot: snapshot,
                locale: locale,
                now: now,
                calendar: store.calendar
            )
        }
    }

    private func buildCurrentPopoverDocument(now: Date) -> [String: Any] {
        stateLock.withLock {
            let snapshot = WifiScheduleEngine.buildSnapshot(
                config: store.config,
                hardware: hardwareStatus,
                now: now,
                locale: locale,
                calendar: store.calendar
            )
            return WifiSchedulePresenter.popoverDocument(
                config: store.config,
                hardware: hardwareStatus,
                snapshot: snapshot,
                locale: locale,
                now: now,
                calendar: store.calendar
            )
        }
    }

    private func buildCurrentPageDocument(now: Date) -> [String: Any] {
        stateLock.withLock {
            let snapshot = WifiScheduleEngine.buildSnapshot(
                config: store.config,
                hardware: hardwareStatus,
                now: now,
                locale: locale,
                calendar: store.calendar
            )
            return WifiSchedulePresenter.pageDocument(
                config: store.config,
                hardware: hardwareStatus,
                snapshot: snapshot,
                banner: banner,
                locale: locale,
                now: now,
                calendar: store.calendar
            )
        }
    }

    private func pushUpdates(now: Date, target: String) {
        let payload = buildCurrentMenuBarPayload(now: now)
        let signature = menuBarSignature(for: payload)
        stateLock.withLock { lastMenuBarSignature = signature }
        sendNotification(method: "host.menubar.push", params: payload)
        sendNotification(method: "host.ui.invalidate", params: ["target": target])
    }

    private func menuBarSignature(for payload: [String: Any]) -> String {
        let sym = payload["symbol"] as? String ?? ""
        let compact = payload["compactText"] as? String ?? ""
        let standard = payload["standardText"] as? String ?? ""
        let tone = payload["tone"] as? String ?? ""
        return "\(sym)|\(compact)|\(standard)|\(tone)"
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

private struct UncheckedJSONBox: @unchecked Sendable {
    let value: [String: Any]
    init(_ value: [String: Any]) { self.value = value }
}
