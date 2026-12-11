import Darwin
import Foundation

/// Resident JSON-RPC 2.0 stdio server for `com.aibro.plugin.wifi-schedule` (定时断网).
///
/// Design guarantees:
/// - Stdin loop handles `plugin.shutdown` immediately AND resolves bidirectional Plugin -> Host
///   RPC replies (`host.wifi.status` / `host.wifi.requestAuthorization`) without deadlocking `workQueue`.
/// - Uses wall-clock `DispatchSourceTimer` (`wallDeadline`) so macOS sleep/wake and clock jumps
///   re-evaluate immediately without requiring AppKit RunLoop.
/// - Real-time `CWEventDelegate` reflects manual Control Center Wi-Fi switches and SSID changes,
///   respecting manual overrides without bouncing Wi-Fi back off.
public final class WifiScheduleServer: @unchecked Sendable {
    public typealias LineWriter = @Sendable ([String: Any]) -> Void
    public typealias HostCaller = @Sendable (String, [String: Any]) -> [String: Any]?

    private let writeLock = NSLock()
    private let stateLock = NSLock()
    private let hostCallLock = NSLock()
    private let workQueue = DispatchQueue(label: "com.aibro.plugin.wifi-schedule.work", qos: .utility)

    private let store: WifiScheduleStore
    private let wifiController: any WifiControlling
    private let customWriter: LineWriter?
    private let customHostCaller: HostCaller?
    private let enableTimers: Bool

    private var locale: ScheduleLocale = .zhHans
    private var alertMode: DisconnectAlertMode = .warnAndNotify
    private var hostSupportsWifiRPC = false
    private var hardwareStatus: WifiHardwareStatus
    private var banner: StatusBanner?
    private var lastQuickAddedSSID: String?
    private var tickTimer: DispatchSourceTimer?
    private var lastMenuBarSignature: String?
    private var isShuttingDown = false
    private var hostRequestSeq = 0
    private var pendingHostCalls: [String: PendingHostReply] = [:]

    public init(
        calendar: Calendar = .current,
        wifiController: (any WifiControlling)? = nil,
        initialConfig: WifiScheduleConfig = WifiScheduleConfig(),
        writer: LineWriter? = nil,
        hostCaller: HostCaller? = nil,
        enableTimers: Bool = true
    ) {
        self.store = WifiScheduleStore(calendar: calendar, initialConfig: initialConfig)
        let controller = wifiController ?? CoreWLANWifiController()
        self.wifiController = controller
        self.hardwareStatus = controller.currentStatus()
        self.customWriter = writer
        self.customHostCaller = hostCaller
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

            // Route Host -> Plugin reply for an outbound Plugin -> Host RPC request (`method == nil && id != nil`).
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

    /// Synchronous schedule tick evaluation entrypoint for unit tests.
    public func runTickSync(now: Date = .now) {
        evaluateSchedule(now: now, refreshHardware: true, pushIfUnchanged: false)
    }

    private func beginShutdown() {
        stopTimer()
        wifiController.stopMonitoring()
        cancelAllPendingHostCalls()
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
            let hostCaps = params["hostCapabilities"] as? [String] ?? []
            let supportsHostWifi = hostCaps.contains("host.wifi")
            let baseStatus = wifiController.currentStatus()

            let loadWarning: String? = stateLock.withLock {
                locale = incomingLocale
                alertMode = incomingAlert
                hostSupportsWifiRPC = supportsHostWifi
                hardwareStatus = applyHostCapabilityFallback(baseStatus, supportsHostWifi: supportsHostWifi)
                return store.configure(dataDirectory: dataDirectory, now: now)
            }

            // Reply to handshake immediately before issuing any outbound Host RPCs.
            sendResponse(id: requestID, result: [
                "protocolVersion": 1,
                "pluginID": WifiSchedulePresenter.pluginID,
                "pluginVersion": WifiSchedulePresenter.pluginVersion,
                "capabilities": ["companion", "ui.page", "ui.popover", "host.events"],
            ])

            if let loadWarning {
                sendLog(level: "warning", message: loadWarning)
            }

            if supportsHostWifi {
                refreshHardwareStatus(requestAuthorization: false)
            }

            let currentIface = stateLock.withLock { hardwareStatus.interfaceName ?? "未检测" }
            sendLog(
                level: "info",
                message: incomingLocale.t(
                    "定时断网 v\(WifiSchedulePresenter.pluginVersion) 已就绪（接口：\(currentIface)）",
                    "Wi-Fi Schedule v\(WifiSchedulePresenter.pluginVersion) ready (interface: \(currentIface))"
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
            refreshHardwareStatus(requestAuthorization: false)
            let payload = buildCurrentMenuBarPayload(now: now)
            sendResponse(id: requestID, result: payload)

        case "popover.render":
            refreshHardwareStatus(requestAuthorization: false)
            let doc = buildCurrentPopoverDocument(now: now)
            sendResponse(id: requestID, result: doc)

        case "page.render":
            let forceRefresh = (params["forceRefresh"] as? Bool) == true
            refreshHardwareStatus(requestAuthorization: false)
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

        case "edit-allowed-wifis":
            handleEditAllowedWifis(payload: payload, requestID: requestID, now: now)

        case "add-current-wifi":
            handleAddCurrentWifi(payload: payload, requestID: requestID, now: now)

        case "remove-current-wifi":
            handleRemoveCurrentWifi(payload: payload, requestID: requestID, now: now)

        case "undo-add-current-wifi":
            handleUndoAddCurrentWifi(requestID: requestID, now: now)

        case "request-wifi-auth":
            handleRequestWifiAuth(requestID: requestID, now: now)

        case "refresh-wifi":
            refreshHardwareStatus(requestAuthorization: false)
            rearmTimerAndPush(now: now, requestID: requestID)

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
                hardwareStatus = applyHostCapabilityFallback(status, supportsHostWifi: hostSupportsWifiRPC)
                banner = nil
                if enable {
                    store.clearPendingAllowedWifiDisconnect()
                }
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
                    currentSSID: hardwareStatus.currentSSID,
                    savedSSIDs: hardwareStatus.savedSSIDs,
                    locationAuthStatus: hardwareStatus.locationAuthStatus,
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

        if errOpt == nil && enable {
            refreshHardwareStatus(requestAuthorization: false)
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

    private func handleEditAllowedWifis(payload: [String: Any], requestID: Any?, now: Date) {
        refreshHardwareStatus(requestAuthorization: false)
        let values = payload["values"] as? [String: Any] ?? payload
        let rawText = (values["allowedSSIDs"] as? String) ?? ""
        let addCurrent = boolValue(values["addCurrentWifi"])
        let pickSaved = (values["pickSavedWifi"] as? String) ?? ""
        let clearAll = boolValue(values["clearAllowedWifis"])

        let (list, loc) = stateLock.withLock { () -> ([String], ScheduleLocale) in
            lastQuickAddedSSID = nil
            let updated = store.updateAllowedSSIDs(
                rawText: rawText,
                addCurrentSSID: addCurrent,
                pickSavedSSID: pickSaved,
                clearAll: clearAll,
                currentSSID: hardwareStatus.currentSSID,
                now: now
            )
            if updated.isEmpty {
                banner = StatusBanner(
                    title: locale.t("已清空限定 Wi-Fi 名单", "Allowed Wi-Fi List Cleared"),
                    message: locale.t(
                        "定时开关 Wi-Fi 现已在全部 Wi-Fi 下生效。",
                        "Wi-Fi schedules now apply on all Wi-Fi networks."
                    ),
                    tone: "neutral"
                )
            } else {
                banner = StatusBanner(
                    title: locale.t("已保存限定 Wi-Fi 名单（\(updated.count) 个）", "Allowed Wi-Fi List Saved (\(updated.count))"),
                    message: locale.t(
                        "到预定时间时仅连接名单内 Wi-Fi 才执行定时开关，非名单内 Wi-Fi 自动不生效。",
                        "Schedules only run when connected to a listed Wi-Fi network."
                    ),
                    tone: "success"
                )
            }
            return (updated, locale)
        }

        let desc = list.isEmpty ? loc.t("清空（全部 Wi-Fi）", "cleared (all Wi-Fi)") : list.joined(separator: ", ")
        sendLog(level: "info", message: loc.t("限定 Wi-Fi 名单已更新：\(desc)", "Updated allowed Wi-Fi list: \(desc)"))
        rearmTimerAndPush(now: now, requestID: requestID)
    }

    private func handleAddCurrentWifi(payload: [String: Any], requestID: Any?, now: Date) {
        refreshHardwareStatus(requestAuthorization: false)
        let explicitSSID = WifiSSIDMatcher.normalize(payload["ssid"] as? String)

        let (result, loc) = stateLock.withLock { () -> (Result<(ssid: String, alreadyPresent: Bool), ScheduleValidationError>?, ScheduleLocale) in
            let target = hardwareStatus.currentSSID ?? explicitSSID
            guard let target else {
                banner = StatusBanner(
                    title: locale.t("无法获取当前 Wi-Fi 名称", "Current Wi-Fi Name Unavailable"),
                    message: locale.t(
                        "请先连接目标 Wi-Fi 并授权读取 Wi-Fi 名称，再点击「一键加入名单」。",
                        "Connect to your Wi-Fi and authorize Wi-Fi SSID access first."
                    ),
                    tone: "warning"
                )
                return (nil, locale)
            }

            let res = store.addAllowedSSID(target, now: now)
            switch res {
            case let .success(info):
                if info.alreadyPresent {
                    lastQuickAddedSSID = nil
                    banner = StatusBanner(
                        title: locale.t("当前 Wi-Fi 已在名单内", "Wi-Fi Already in List"),
                        message: locale.t(
                            "「\(info.ssid)」已在限定名单中，定时开关正常生效。",
                            "\"\(info.ssid)\" is already in your allowlist."
                        ),
                        tone: "neutral"
                    )
                } else {
                    lastQuickAddedSSID = info.ssid
                    banner = StatusBanner(
                        title: locale.t("已将当前 Wi-Fi 加入名单", "Added Current Wi-Fi to List"),
                        message: locale.t(
                            "已加入「\(info.ssid)」。到预定时间仅当连接名单内 Wi-Fi 才执行定时开关。",
                            "Added \"\(info.ssid)\". Schedules will only run on listed Wi-Fi networks."
                        ),
                        tone: "success",
                        actionID: "undo-add-current-wifi",
                        actionTitle: locale.t("撤销", "Undo")
                    )
                }
            case let .failure(err):
                lastQuickAddedSSID = nil
                banner = StatusBanner(
                    title: locale.t("无法加入名单", "Could Not Add Wi-Fi"),
                    message: err.localizedMessage(locale: locale),
                    tone: "warning"
                )
            }
            return (res, locale)
        }

        if let result, case let .success(info) = result, !info.alreadyPresent {
            sendLog(level: "info", message: loc.t("已一键将当前 Wi-Fi 加入名单：\(info.ssid)", "Quick-added Wi-Fi to list: \(info.ssid)"))
        }
        rearmTimerAndPush(now: now, requestID: requestID)
    }

    private func handleRemoveCurrentWifi(payload: [String: Any], requestID: Any?, now: Date) {
        let explicitSSID = WifiSSIDMatcher.normalize(payload["ssid"] as? String)
        let (removed, loc) = stateLock.withLock { () -> (String?, ScheduleLocale) in
            let target = explicitSSID ?? hardwareStatus.currentSSID
            guard let target, store.removeAllowedSSID(target, now: now) else {
                return (nil, locale)
            }
            lastQuickAddedSSID = nil
            banner = StatusBanner(
                title: locale.t("已从名单移除「\(target)」", "Removed \"\(target)\""),
                message: store.config.allowedSSIDs.isEmpty
                    ? locale.t("名单已空，定时开关现已在全部 Wi-Fi 生效。", "Allowlist is now empty; schedules apply on all Wi-Fi.")
                    : locale.t("「\(target)」已移出生效名单，连接该 Wi-Fi 时定时将不再触发。", "\"\(target)\" removed; schedules will not run on this Wi-Fi."),
                tone: "neutral"
            )
            return (target, locale)
        }
        if let removed {
            sendLog(level: "info", message: loc.t("已将 Wi-Fi 移出名单：\(removed)", "Removed Wi-Fi from list: \(removed)"))
        }
        rearmTimerAndPush(now: now, requestID: requestID)
    }

    private func handleUndoAddCurrentWifi(requestID: Any?, now: Date) {
        let (removed, loc) = stateLock.withLock { () -> (String?, ScheduleLocale) in
            guard let target = lastQuickAddedSSID else {
                banner = nil
                return (nil, locale)
            }
            _ = store.removeAllowedSSID(target, now: now)
            lastQuickAddedSSID = nil
            banner = nil
            return (target, locale)
        }
        if let removed {
            sendLog(level: "info", message: loc.t("已撤销加入 Wi-Fi：\(removed)", "Undid adding Wi-Fi: \(removed)"))
        }
        rearmTimerAndPush(now: now, requestID: requestID)
    }

    private func handleRequestWifiAuth(requestID: Any?, now: Date) {
        refreshHardwareStatus(requestAuthorization: true)
        let loc = stateLock.withLock { () -> ScheduleLocale in
            switch hardwareStatus.locationAuthStatus {
            case .authorized:
                if let ssid = hardwareStatus.currentSSID {
                    banner = StatusBanner(
                        title: locale.t("已识别当前 Wi-Fi：\(ssid)", "Detected Wi-Fi: \(ssid)"),
                        message: locale.t("可直接点击「一键加入名单」限定该 Wi-Fi。", "Tap Add to List to restrict schedules to this Wi-Fi."),
                        tone: "success",
                        actionID: WifiSSIDMatcher.contains(ssid: ssid, in: store.config.allowedSSIDs) ? nil : "add-current-wifi",
                        actionTitle: WifiSSIDMatcher.contains(ssid: ssid, in: store.config.allowedSSIDs) ? nil : locale.t("一键加入名单", "Add to List")
                    )
                } else {
                    banner = nil
                }
            case .notDetermined:
                banner = StatusBanner(
                    title: locale.t("请在系统弹窗中点击「允许」", "Click Allow in the System Prompt"),
                    message: locale.t("授权后将自动识别当前 Wi-Fi 名称（仅用于匹配名单，绝不上传位置）。", "Once allowed, your current Wi-Fi name will appear automatically."),
                    tone: "neutral"
                )
            case .denied, .restricted, .disabled:
                banner = StatusBanner(
                    title: locale.t("已打开系统定位服务设置", "Opened Location Services Settings"),
                    message: locale.t("请开启「定位服务」并勾选 AI Bro，完成后返回点击刷新。", "Enable Location Services and toggle AI Bro on, then refresh."),
                    tone: "warning"
                )
            case .hostUpgradeRequired:
                banner = StatusBanner(
                    title: locale.t("请升级 AI Bro 基座", "Upgrade AI Bro Host"),
                    message: locale.t("当前基座版本尚未开放宿主 Wi-Fi 名称读取接口；更新基座后即可授权自动检测当前 Wi-Fi。", "Current host lacks host.wifi capability; update AI Bro to enable SSID detection."),
                    tone: "warning"
                )
            }
            return locale
        }
        sendLog(level: "info", message: loc.t("已触发 Wi-Fi 名称读取授权请求", "Requested Wi-Fi SSID authorization"))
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
        let supportsHost = stateLock.withLock { hostSupportsWifiRPC }
        if supportsHost {
            refreshHardwareStatus(requestAuthorization: false)
            pushUpdates(now: now, target: "all")
            return
        }

        let changed = stateLock.withLock { () -> Bool in
            guard !isShuttingDown else { return false }
            let resolved = applyHostCapabilityFallback(status, supportsHostWifi: false)
            if resolved.isPowerOn && !hardwareStatus.isPowerOn {
                store.clearPendingAllowedWifiDisconnect()
            }
            let diff = resolved != hardwareStatus
            hardwareStatus = resolved
            return diff
        }
        if changed {
            pushUpdates(now: now, target: "all")
        }
    }

    private func refreshHardwareStatus(requestAuthorization: Bool) {
        let base = wifiController.currentStatus()
        let supportsHost = stateLock.withLock { hostSupportsWifiRPC }

        let merged: WifiHardwareStatus
        if supportsHost,
           let hostResult = callHostSync(
               method: requestAuthorization ? "host.wifi.requestAuthorization" : "host.wifi.status",
               params: [:]
           ) {
            let hostAuth = WifiLocationAuthStatus(rawHostValue: hostResult["authorizationStatus"] as? String)
            let hostSSID = WifiSSIDMatcher.normalize(hostResult["ssid"] as? String)
            let hostSaved = (hostResult["savedSSIDs"] as? [String]) ?? base.savedSSIDs
            let hostIface = (hostResult["interfaceName"] as? String) ?? base.interfaceName
            let hostPower = (hostResult["powerOn"] as? Bool) ?? base.isPowerOn

            merged = WifiHardwareStatus(
                interfaceName: hostIface,
                isPowerOn: hostPower,
                currentSSID: hostSSID ?? base.currentSSID,
                savedSSIDs: hostSaved.isEmpty ? base.savedSSIDs : hostSaved,
                locationAuthStatus: (hostSSID != nil || base.currentSSID != nil) ? .authorized : hostAuth,
                hasActiveEthernet: base.hasActiveEthernet,
                lastError: base.lastError
            )
        } else {
            merged = applyHostCapabilityFallback(base, supportsHostWifi: supportsHost)
        }

        stateLock.withLock {
            if merged.isPowerOn && !hardwareStatus.isPowerOn {
                store.clearPendingAllowedWifiDisconnect()
            }
            if merged.lastError == nil, hardwareStatus.lastError != nil, merged.isPowerOn == hardwareStatus.isPowerOn {
                hardwareStatus = WifiHardwareStatus(
                    interfaceName: merged.interfaceName,
                    isPowerOn: merged.isPowerOn,
                    currentSSID: merged.currentSSID,
                    savedSSIDs: merged.savedSSIDs,
                    locationAuthStatus: merged.locationAuthStatus,
                    hasActiveEthernet: merged.hasActiveEthernet,
                    lastError: hardwareStatus.lastError
                )
            } else {
                hardwareStatus = merged
            }
        }
    }

    private func applyHostCapabilityFallback(
        _ status: WifiHardwareStatus,
        supportsHostWifi: Bool
    ) -> WifiHardwareStatus {
        guard !supportsHostWifi, status.currentSSID == nil, status.locationAuthStatus != .authorized else {
            return status
        }
        return WifiHardwareStatus(
            interfaceName: status.interfaceName,
            isPowerOn: status.isPowerOn,
            currentSSID: status.currentSSID,
            savedSSIDs: status.savedSSIDs,
            locationAuthStatus: .hostUpgradeRequired,
            hasActiveEthernet: status.hasActiveEthernet,
            lastError: status.lastError
        )
    }

    private func evaluateSchedule(now: Date, refreshHardware: Bool, pushIfUnchanged: Bool) {
        if refreshHardware {
            refreshHardwareStatus(requestAuthorization: false)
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
                store.appendLog(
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
                store.markEventWarned(warn.key, at: now)
            }
            return (tick, locale, alertMode, hardwareStatus)
        }

        for skipped in outcome.skippedByWifiFilterEvents {
            let verb = skipped.action == .turnOff ? loc.t("关闭", "off") : loc.t("开启", "on")
            sendLog(
                level: "info",
                message: loc.t(
                    "到达预定时间但当前 Wi-Fi 未命中生效名单，已跳过自动\(verb)（\(skipped.ruleName)）",
                    "Current Wi-Fi not in allowlist; skipped auto-\(verb) (\(skipped.ruleName))"
                )
            )
        }

        var didMutateUI = !outcome.missedOffEventsToLog.isEmpty
            || !outcome.skippedByWifiFilterEvents.isEmpty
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
                wifiMatchStatus: outcome.wifiMatchStatus,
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
        wifiMatchStatus: WifiMatchStatus,
        currentHardware: WifiHardwareStatus,
        alertMode: DisconnectAlertMode,
        locale: ScheduleLocale,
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
                        ruleName: event.ruleName,
                        detail: matchedWifiDetail
                    )
                )
            }
            return
        }

        let result = wifiController.setPower(targetOn)
        switch result {
        case let .success(updatedStatus):
            stateLock.withLock {
                hardwareStatus = applyHostCapabilityFallback(updatedStatus, supportsHostWifi: hostSupportsWifiRPC)
                if store.config.snooze?.eventKey == event.key {
                    store.clearSnooze()
                }
                if !targetOn && wifiMatchStatus.isMatched {
                    store.recordAllowedWifiDisconnect(windowEndKey: event.windowEndKey, at: now)
                } else if targetOn {
                    store.clearPendingAllowedWifiDisconnect(matchingEventKey: event.key)
                }
                store.appendLog(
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
            let outcome: WifiLogOutcome = {
                if case .authorizationRequired = err { return .failedPermission }
                return .failedError
            }()
            stateLock.withLock {
                hardwareStatus = WifiHardwareStatus(
                    interfaceName: hardwareStatus.interfaceName,
                    isPowerOn: hardwareStatus.isPowerOn,
                    currentSSID: hardwareStatus.currentSSID,
                    savedSSIDs: hardwareStatus.savedSSIDs,
                    locationAuthStatus: hardwareStatus.locationAuthStatus,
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
            return "wifi-host-\(hostRequestSeq)"
        }
        let pending = PendingHostReply()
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
        let all = hostCallLock.withLock { () -> [PendingHostReply] in
            let values = Array(pendingHostCalls.values)
            pendingHostCalls.removeAll()
            return values
        }
        for item in all {
            item.complete(result: nil)
        }
    }

    // MARK: - Wall-Clock Timer

    private func armTimer(afterSeconds seconds: TimeInterval) {
        stopTimer()
        guard !stateLock.withLock({ isShuttingDown }) else { return }

        let delay = max(1.0, min(30.0, seconds))
        let source = DispatchSource.makeTimerSource(queue: workQueue)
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

private final class PendingHostReply: @unchecked Sendable {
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
