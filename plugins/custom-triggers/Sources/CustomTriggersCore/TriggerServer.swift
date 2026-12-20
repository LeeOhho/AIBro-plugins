import Darwin
import Foundation

/// Resident JSON-RPC 2.0 stdio server for `com.aibro.plugin.custom-triggers` (自定义触发).
///
/// Design guarantees:
/// - Cold start NEVER scans `~/Documents`, `~/Desktop`, or `~/Downloads` and NEVER launches Terminal/PTY.
/// - Runs scripts, `.app` apps, open-file/folder items, URLs, Apple Shortcuts, and inline shell commands
///   asynchronously in isolated process groups so `page.action` returns immediately (< 5ms).
/// - Synchronous process-group teardown on `plugin.shutdown`, stdin EOF, `SIGTERM`, and `SIGINT`
///   ensures zero orphaned child processes.
/// - Wall-clock `DispatchSourceTimer`, IOKit system wake monitor, and user-opted FSEvents file watcher
///   drive timed and event-driven triggers cleanly across sleep/wake.
public final class TriggerServer: @unchecked Sendable {
    public typealias LineWriter = @Sendable ([String: Any]) -> Void

    private static let workQueueKey = DispatchSpecificKey<UInt8>()
    private static let failureBannerWindowSeconds: Int = 602
    private static let wakeCooldownSeconds: TimeInterval = 60
    private static let launchCooldownSeconds: TimeInterval = 60
    private static let fileWatchCooldownSeconds: TimeInterval = 10

    private let writeLock = NSLock()
    private let stateLock = NSLock()
    private let workQueue: DispatchQueue
    private let signalQueue = DispatchQueue(label: "com.aibro.plugin.custom-triggers.signals", qos: .utility)

    private let store: TriggerStore
    private let runner: any ScriptRunning
    private let customWriter: LineWriter?
    private let enableTimers: Bool

    private let wakeMonitor = SystemWakeMonitor()
    private let fileMonitor = FileChangeMonitor()

    private var locale: TriggerLocale = .zhHans
    private var notifyMode: TriggerNotifyMode = .failuresOnly
    private var hostSupportsFilePicker = false
    private var instruments = false
    private var currentForms = false
    private var commands: [String:(task:CustomScriptTrigger, id:String)] = [:]

    // Issued actions are good for the target and result shown. The binding never leaves memory.
    private func commandIDsLocked() -> [String:String]? {
        guard currentForms else { return nil }
        commands = commands.filter { store.script(id:$0.key) != nil }
        for task in store.config.scripts where commands[task.id]?.task != task {
            commands[task.id] = (task,UUID().uuidString)
        }
        return commands.mapValues(\.id)
    }

    private func matchesLocked(_ id:String, _ payload:[String:Any]) -> Bool {
        guard currentForms else { return true }
        guard let command = commands[id] else { return false }
        return payload["revision"] as? String == command.id && store.script(id:id) == command.task
    }
    private var banner: TriggerStatusBanner?
    private var removal: (CustomScriptTrigger, Int)?
    private var activeRuns: [String: ActiveScriptRunInfo] = [:]
    private var activeHandles: [String: any ScriptRunHandle] = [:]
    private var lastEventFireByScriptID: [String: Date] = [:]
    private var useHostClock = false
    private var usesPlanSnapshot = false
    private var pendingStop: (id: String, plans: [CustomScriptTrigger])?
    private var activePlans: [CustomScriptTrigger] { store.config.globalPaused ? [] : store.config.scripts.filter { $0.schedule.isArmed } }
    private var scheduledByHost = false
    private var scheduleTimer: (any DispatchSourceTimer)?
    private var runningPulseTimer: (any DispatchSourceTimer)?
    private var failureClearTimer: (any DispatchSourceTimer)?
    private var signalSources: [any DispatchSourceSignal] = []
    private var lastMenuBarSignature: String?
    private var isShuttingDown = false

    public init(
        calendar: Calendar = .autoupdatingCurrent,
        homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path,
        runner: (any ScriptRunning)? = nil,
        initialConfig: CustomTriggersConfig = CustomTriggersConfig(),
        writer: LineWriter? = nil,
        enableTimers: Bool = true
    ) {
        let queue = DispatchQueue(label: "com.aibro.plugin.custom-triggers.work", qos: .utility)
        queue.setSpecific(key: Self.workQueueKey, value: 1)
        self.workQueue = queue
        self.store = TriggerStore(calendar: calendar, homeDirectory: homeDirectory, initialConfig: initialConfig)
        self.runner = runner ?? ProcessGroupScriptRunner(homeDirectory: homeDirectory)
        self.customWriter = writer
        self.enableTimers = enableTimers
    }

    public func run() {
        installSignalHandlers()
        // A daily or cron trigger can now sleep until its next slot. Recompute in the
        // new local calendar on travel without running any action from the observer.
        let zoneObserver = NotificationCenter.default.addObserver(
            forName: .NSSystemTimeZoneDidChange, object: nil, queue: nil
        ) { [weak self] _ in
            self?.workQueue.async { [weak self] in
                guard let self, self.scheduledByHost else { return }
                let delay = self.stateLock.withLock {
                    TriggerScheduleEngine.nextWakeupSeconds(config: self.store.config, now: .now, calendar: self.store.calendar)
                }
                self.armScheduleTimer(delaySeconds: delay)
            }
        }
        defer { NotificationCenter.default.removeObserver(zoneObserver) }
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

    /// Synchronous schedule tick entrypoint for unit tests.
    public func runTickSync(now: Date = .now) {
        evaluateSchedule(now: now, pushIfUnchanged: false)
    }

    /// Synchronous system wake event entrypoint for unit tests.
    public func handleSystemWakeSync(now: Date = .now) {
        handleWakeEvent(now: now)
    }

    /// Synchronous plugin launch trigger entrypoint for unit tests.
    public func handleLaunchSync(now: Date = .now) {
        handleLaunchTriggers(now: now)
    }

    /// Synchronous file change event entrypoint for unit tests.
    public func handleFileChangeSync(changedPaths: [String], now: Date = .now) {
        handleFileChangeEvent(changedPaths: changedPaths, now: now)
    }

    /// Synchronous clean shutdown entrypoint (also testable).
    public func shutdownSync() {
        beginShutdown()
    }

    /// Current config snapshot for unit tests.
    public func currentConfigSnapshot() -> CustomTriggersConfig {
        stateLock.withLock { store.config }
    }

    /// Active runs snapshot for unit tests.
    public func currentActiveRunsSnapshot() -> [String: ActiveScriptRunInfo] {
        stateLock.withLock { activeRuns }
    }

    private func installSignalHandlers() {
        guard enableTimers else { return }
        for sig in [SIGTERM, SIGINT] {
            signal(sig, SIG_IGN)
            let src = DispatchSource.makeSignalSource(signal: sig, queue: signalQueue)
            src.setEventHandler { [weak self] in
                self?.beginShutdown()
                Darwin._exit(0)
            }
            src.resume()
            signalSources.append(src)
        }
    }

    private func beginShutdown() {
        let shouldProceed: Bool = stateLock.withLock {
            if isShuttingDown { return false }
            isShuttingDown = true
            return true
        }
        guard shouldProceed else { return }

        // Drain any already-queued work item and cancel timers cleanly on workQueue to avoid races.
        if DispatchQueue.getSpecific(key: Self.workQueueKey) == nil {
            workQueue.sync {
                self.stopTimers()
            }
        } else {
            stopTimers()
        }
        wakeMonitor.stop()
        fileMonitor.stop()

        let handles: [any ScriptRunHandle] = stateLock.withLock {
            let all = Array(activeHandles.values)
            activeHandles.removeAll()
            activeRuns.removeAll()
            store.flushIfDirty(force: true)
            return all
        }
        // Synchronously terminate every child process group before process exit so zero orphans survive.
        for handle in handles {
            handle.stopSync()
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
            let incomingLocale = TriggerLocale(raw: params["locale"] as? String)
            let dataDirectory = params["dataDirectory"] as? String
            let options = params["options"] as? [String: Any] ?? [:]
            let incomingNotify = TriggerNotifyMode(rawOption: options["notifyMode"])
            let hostCaps = params["hostCapabilities"] as? [String] ?? []
            let supportsPicker = hostCaps.contains("ui.filePicker")

            let (loadWarning, count): (String?, Int) = stateLock.withLock {
                locale = incomingLocale
                notifyMode = incomingNotify
                hostSupportsFilePicker = supportsPicker
                instruments = hostCaps.contains("ui.instrument")
                currentForms = instruments && hostCaps.contains("ui.form.fileNotice") && hostCaps.contains("ui.action.openInWindow")
                commands.removeAll()
                useHostClock = hostCaps.contains("host.schedule.live")
                usesPlanSnapshot = hostCaps.contains("host.removalProtection.snapshot")
                pendingStop = nil
                let warning = store.configure(dataDirectory: dataDirectory, now: now, locale: incomingLocale)
                return (warning, store.config.scripts.count)
            }

            sendResponse(id: requestID, result: [
                "protocolVersion": 1,
                "pluginID": TriggerPresenter.pluginID,
                "pluginVersion": TriggerPresenter.pluginVersion,
                "capabilities": ["companion", "ui.page", "ui.popover", "host.events", "plugin.removalProtection"],
            ])

            if let loadWarning {
                sendLog(level: "warning", message: loadWarning)
            }
            sendLog(
                level: "info",
                message: incomingLocale.t(
                    "自定义触发 v\(TriggerPresenter.pluginVersion) 已就绪（共 \(count) 项）",
                    "Custom Triggers v\(TriggerPresenter.pluginVersion) ready (\(count) triggers)"
                )
            )

            evaluateSchedule(now: now, pushIfUnchanged: true)
            syncEventMonitors()
            scheduleLaunchTriggersIfNeeded()

        case "plugin.scheduleTick":
            guard useHostClock else { return }
            scheduledByHost = false
            let saved = evaluateSchedule(now: now, pushIfUnchanged: false)
            sendResponse(id: requestID, result: ["status": saved ? "ok" : "retry"])

        case "plugin.localeChanged":
            let incomingLocale = TriggerLocale(raw: params["locale"] as? String)
            stateLock.withLock { locale = incomingLocale }
            pushUpdates(now: now, target: "all")

        case "plugin.optionsChanged":
            let rawOptions = (params["options"] as? [String: Any]) ?? params
            let incomingNotify = TriggerNotifyMode(rawOption: rawOptions["notifyMode"])
            stateLock.withLock { notifyMode = incomingNotify }
            pushUpdates(now: now, target: "all")

        case "menubar.render":
            sendResponse(id: requestID, result: buildCurrentMenuBarPayload(now: now))

        case "popover.render":
            sendResponse(id: requestID, result: buildCurrentPopoverDocument(now: now))

        case "page.render":
            let forceRefresh = (params["forceRefresh"] as? Bool) == true
            if forceRefresh {
                evaluateSchedule(now: now, pushIfUnchanged: false)
                pushUpdates(now: now, target: "popover")
            }
            sendResponse(id: requestID, result: buildCurrentPageDocument(now: now))

        case "page.action":
            guard requestID != nil else { return }
            handlePageAction(requestID: requestID, params: params, now: now)

        case "plugin.removal.status":
            let status = stateLock.withLock { () -> Any in
                guard usesPlanSnapshot else { return store.hasActiveSchedules }
                let revision = UUID().uuidString
                let plans = activePlans
                pendingStop = (revision, plans)
                return ["count": plans.count, "running": !activeRuns.isEmpty, "revision": revision] as [String: Any]
            }
            sendResponse(id: requestID, result: status)
        case "plugin.removal.pause":
            let saved = stateLock.withLock { () -> Bool in
                defer { pendingStop = nil }
                if usesPlanSnapshot {
                    guard let pendingStop, params["revision"] as? String == pendingStop.id,
                          activeRuns.isEmpty, activePlans == pendingStop.plans else { return false }
                }
                return store.pauseForRemoval(now: now)
            }
            if saved {
                armScheduleTimer(delaySeconds: nil)
                syncEventMonitors()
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

    // MARK: - Actions

    private func handlePageAction(requestID: Any?, params: [String: Any], now: Date) {
        let actionID = params["actionId"] as? String ?? ""
        let payload = params["payload"] as? [String: Any] ?? [:]

        switch actionID {
        case "save-task", "remove-task", "undo-task":
            let error: String? = stateLock.withLock {
                let t = locale.t
                let id = payload["scriptId"] as? String
                if let id, activeRuns[id] != nil { return t("任务正在运行","Task is running") }
                if let id, !matchesLocked(id,payload) { return t("操作已更改，请重新打开。","The action changed. Reopen it.") }
                switch actionID {
                case "remove-task":
                    guard let id, let saved = store.removeTask(id:id) else { return t("未能删除","Could not delete") }
                    commands.removeValue(forKey:id)
                    removal = saved
                    banner = TriggerStatusBanner(title:t("已删除触发任务","Trigger deleted"),message:"",tone:"success",
                                                 actionID:"undo-task",actionTitle:t("撤销","Undo"))
                case "undo-task":
                    guard banner?.actionID == actionID, let removal, store.restoreTask(removal,now:now) else {
                        return t("未能撤销","Could not undo")
                    }
                    self.removal = nil
                    banner = nil
                default:
                    guard let values = payload["values"] as? [String:Any] else { return t("请选择操作","Choose an action") }
                    let error = store.saveTask(id:id,path:values["scriptPath"] as? String,
                        frequency:values["frequency"] as? String ?? "",time:values["time"] as? String ?? "",now:now,locale:locale)
                    if error == nil { banner = nil; removal = nil }
                    return error
                }
                return nil
            }
            if let error, actionID == "save-task" {
                var doc = buildCurrentPageDocument(now:now)
                doc["formError"] = error
                sendResponse(id:requestID,result:doc)
            } else {
                if let error {
                    stateLock.withLock { banner = TriggerStatusBanner(title:error,message:"",tone:"warning") }
                }
                rearmAndRespond(now:now,requestID:requestID)
            }

        case "import-files":
            handleImportFiles(payload: payload, requestID: requestID, now: now)

        case "add-script":
            handleAddTrigger(payload: payload, requestID: requestID, now: now)

        case "set-schedule-enabled":
            stateLock.withLock {
                guard let id = payload["scriptId"] as? String, let enabled = payload["enabled"] as? Bool,
                      activeRuns[id] == nil, matchesLocked(id,payload),
                      !enabled || !instruments || store.script(id:id)?.needsRunConsent != true || payload["values"] != nil,
                      store.setScheduleEnabled(id: id, enabled: enabled, now: now) else {
                    banner = TriggerStatusBanner(title: locale.t("未更改", "Not changed"),
                        message: locale.t("请检查当前触发条件后重试。", "Check the schedule and try again."), tone: "warning")
                    return
                }
                banner = nil
            }
            rearmAndRespond(now: now, requestID: requestID)
        case "toggle-pause":
            let (paused, loc) = stateLock.withLock { () -> (Bool?, TriggerLocale) in
                if let desired = payload["paused"] as? Bool, desired == store.config.globalPaused {
                    return (desired,locale)
                }
                let prior = store.config.globalPaused
                let isPaused = store.toggleGlobalPaused(now: now)
                guard prior != isPaused else { return (nil, locale) }
                banner = nil
                return (isPaused, locale)
            }
            guard let paused else {
                return sendError(id: requestID, code: -32000, message: TriggerValidationError.saveFailed.localizedMessage(locale: loc))
            }
            sendLog(
                level: "info",
                message: paused
                    ? loc.t("已暂停全部自动触发", "Paused all automatic triggers")
                    : loc.t("已恢复自动触发", "Resumed automatic triggers")
            )
            rearmAndRespond(now: now, requestID: requestID)

        case "stop-all":
            let (handles, loc) = stateLock.withLock { () -> ([any ScriptRunHandle], TriggerLocale) in
                let all = activeHandles.compactMap { entry -> (any ScriptRunHandle)? in
                    guard activeRuns[entry.key]?.stopping == false else { return nil }
                    activeRuns[entry.key]?.stopping = true
                    return entry.value
                }
                banner = nil
                return (all, locale)
            }
            for handle in handles {
                handle.stop()
            }
            if !handles.isEmpty {
                sendLog(level: "info", message: loc.t("已请求停止 \(handles.count) 个运行中的任务", "Requested stop for \(handles.count) running task(s)"))
            }
            rearmAndRespond(now: now, requestID: requestID)

        case "clear-logs":
            let saved = stateLock.withLock {
                guard store.clearLogs() else { return false }
                banner = nil
                return true
            }
            guard saved else {
                return sendError(id: requestID, code: -32000, message: TriggerValidationError.saveFailed.localizedMessage(locale: locale))
            }
            cancelFailureClearTimer()
            rearmAndRespond(now: now, requestID: requestID)

        case "dismiss-banner":
            stateLock.withLock { banner = nil }
            sendResponse(id: requestID, result: buildCurrentPageDocument(now: now))

        default:
            if actionID.hasPrefix("run-") {
                let scriptID = (payload["scriptId"] as? String) ?? String(actionID.dropFirst("run-".count))
                handleManualRun(scriptID: scriptID, payload: payload, requestID: requestID, now: now)
            } else if actionID.hasPrefix("stop-") {
                let scriptID = (payload["scriptId"] as? String) ?? String(actionID.dropFirst("stop-".count))
                handleStopScript(scriptID: scriptID, runID:payload["runId"] as? String, requestID: requestID, now: now)
            } else if actionID.hasPrefix("edit-script-") {
                let scriptID = (payload["scriptId"] as? String) ?? String(actionID.dropFirst("edit-script-".count))
                handleEditTrigger(scriptID: scriptID, payload: payload, requestID: requestID, now: now)
            } else if actionID.hasPrefix("edit-schedule-") {
                let scriptID = (payload["scriptId"] as? String) ?? String(actionID.dropFirst("edit-schedule-".count))
                handleEditSchedule(scriptID: scriptID, payload: payload, requestID: requestID, now: now)
            } else if actionID.hasPrefix("relink-") {
                let scriptID = (payload["scriptId"] as? String) ?? String(actionID.dropFirst("relink-".count))
                handleRelinkScript(scriptID: scriptID, payload: payload, requestID: requestID, now: now)
            } else if actionID.hasPrefix("inspect-log-") {
                let logID = (payload["logId"] as? String) ?? String(actionID.dropFirst("inspect-log-".count))
                handleInspectLog(logID: logID, requestID: requestID, now: now)
            } else if let requestID {
                sendError(id: requestID, code: -32602, message: "Invalid action")
            }
        }
    }

    private func handleImportFiles(payload: [String: Any], requestID: Any?, now: Date) {
        let paths = (payload["paths"] as? [String]) ?? []
        let (outcome, loc) = stateLock.withLock { () -> (BatchEnrollOutcome, TriggerLocale) in
            let res = store.enrollPaths(paths, now: now, locale: locale)
            if !res.added.isEmpty {
                let names = res.added.prefix(3).map(\.displayName).joined(separator: locale.t("、", ", "))
                let more = res.added.count > 3 ? locale.t(" 等 \(res.added.count) 项", " +\(res.added.count - 3)") : ""
                let dupSuffix = res.skippedDuplicateNames.isEmpty
                    ? ""
                    : locale.t("（跳过 \(res.skippedDuplicateNames.count) 个重复）", " (\(res.skippedDuplicateNames.count) duplicate skipped)")
                banner = TriggerStatusBanner(
                    title: locale.t("已添加 \(res.added.count) 项触发", "Added \(res.added.count) Trigger(s)"),
                    message: locale.t("「\(names)\(more)」已就绪\(dupSuffix)。", "Ready: \(names)\(more)\(dupSuffix)."),
                    tone: "success"
                )
            } else if !res.skippedDuplicateNames.isEmpty {
                let names = res.skippedDuplicateNames.prefix(2).joined(separator: locale.t("、", ", "))
                banner = TriggerStatusBanner(
                    title: locale.t("已在列表中", "Already Added"),
                    message: locale.t("「\(names)」已存在，无需重复添加。", "\"\(names)\" is already in your list."),
                    tone: "neutral"
                )
            } else if let firstFail = res.failures.first {
                banner = TriggerStatusBanner(
                    title: locale.t("无法添加所选文件", "Could Not Add File"),
                    message: firstFail,
                    tone: "warning"
                )
            }
            return (res, locale)
        }

        if !outcome.added.isEmpty {
            let names = outcome.added.map(\.displayName).joined(separator: ", ")
            sendLog(level: "info", message: loc.t("已添加触发项：\(names)", "Added triggers: \(names)"))
        }
        rearmAndRespond(now: now, requestID: requestID)
    }

    private func handleAddTrigger(payload: [String: Any], requestID: Any?, now: Date) {
        let values = (payload["values"] as? [String: Any]) ?? payload
        let targetKindRaw = (values["targetKind"] as? String) ?? TriggerTargetKind.script.rawValue
        let nameRaw = (values["name"] as? String) ?? ""
        let pathRaw = (values["scriptPath"] as? String) ?? ""
        let commandOrURLRaw = (values["commandOrURL"] as? String) ?? ""
        let runModeRaw = (values["runMode"] as? String) ?? ScriptRunMode.auto.rawValue
        let appLaunchModeRaw = (values["appLaunchMode"] as? String) ?? AppLaunchMode.normal.rawValue
        let openItemModeRaw = (values["openItemMode"] as? String) ?? OpenItemMode.openDefault.rawValue
        let openWithAppRaw = (values["openWithApp"] as? String) ?? ""
        let argsRaw = (values["arguments"] as? String) ?? ""
        let cwdRaw = (values["workingDirectoryMode"] as? String) ?? WorkingDirectoryMode.scriptDir.rawValue
        let customCwdRaw = (values["customWorkingDirectory"] as? String) ?? ""
        let customEnvRaw = (values["customEnvironment"] as? String) ?? ""
        let confirmBeforeRun = boolValue(values["confirmBeforeRun"])
        let timeoutRaw = (values["timeoutSeconds"] as? String) ?? ""
        let showInMenuBar = values["showInMenuBar"] == nil ? true : boolValue(values["showInMenuBar"])

        let (result, loc) = stateLock.withLock { () -> (Result<CustomScriptTrigger, TriggerValidationError>, TriggerLocale) in
            let res = store.addTrigger(
                targetKindRaw: targetKindRaw,
                nameRaw: nameRaw,
                pathRaw: pathRaw,
                commandOrURLRaw: commandOrURLRaw,
                runModeRaw: runModeRaw,
                appLaunchModeRaw: appLaunchModeRaw,
                openItemModeRaw: openItemModeRaw,
                openWithAppRaw: openWithAppRaw,
                argumentsRaw: argsRaw,
                workingDirectoryModeRaw: cwdRaw,
                customWorkingDirectoryRaw: customCwdRaw,
                customEnvironmentRaw: customEnvRaw,
                confirmBeforeRun: confirmBeforeRun,
                timeoutRaw: timeoutRaw,
                showInMenuBar: showInMenuBar,
                now: now
            )
            switch res {
            case let .success(created):
                banner = TriggerStatusBanner(
                    title: locale.t("已创建触发项", "Trigger Created"),
                    message: locale.t("「\(created.displayName)」已加入列表。", "\"\(created.displayName)\" added."),
                    tone: "success"
                )
            case let .failure(err):
                banner = TriggerStatusBanner(
                    title: locale.t("无法创建触发项", "Could Not Create Trigger"),
                    message: err.localizedMessage(locale: locale),
                    tone: "warning"
                )
            }
            return (res, locale)
        }

        if case let .success(created) = result {
            sendLog(level: "info", message: loc.t("已创建触发项：\(created.displayName)", "Created trigger: \(created.displayName)"))
        }
        rearmAndRespond(now: now, requestID: requestID)
    }

    private func handleEditTrigger(scriptID: String, payload: [String: Any], requestID: Any?, now: Date) {
        let values = (payload["values"] as? [String: Any]) ?? payload
        let targetKindRaw = values["targetKind"] as? String
        let nameRaw = (values["name"] as? String) ?? ""
        let pathRaw = (values["scriptPath"] as? String) ?? ""
        let commandOrURLRaw = (values["commandOrURL"] as? String) ?? ""
        let runModeRaw = values["runMode"] as? String
        let appLaunchModeRaw = values["appLaunchMode"] as? String
        let openItemModeRaw = values["openItemMode"] as? String
        let openWithAppRaw = values["openWithApp"] as? String
        let argsRaw = values["arguments"] as? String
        let cwdRaw = values["workingDirectoryMode"] as? String
        let customCwdRaw = values["customWorkingDirectory"] as? String
        let customEnvRaw = values["customEnvironment"] as? String
        let confirmBeforeRun: Bool? = values["confirmBeforeRun"] == nil ? nil : boolValue(values["confirmBeforeRun"])
        let timeoutRaw = values["timeoutSeconds"] as? String
        let showInMenuBar = values["showInMenuBar"] == nil ? true : boolValue(values["showInMenuBar"])
        let moveToTop = boolValue(values["moveToTop"])
        let removeScript = boolValue(values["removeScript"])

        let (result, stoppedHandle, loc) = stateLock.withLock { () -> (Result<CustomScriptTrigger?, TriggerValidationError>, (any ScriptRunHandle)?, TriggerLocale) in
            let existing = store.script(id: scriptID)
            let existingName = existing?.displayName ?? scriptID
            let effectivePath = values["scriptPath"] == nil ? (existing?.scriptPath ?? "") : pathRaw
            let effectiveCmd = values["commandOrURL"] == nil ? (existing?.commandOrURL ?? "") : commandOrURLRaw
            let res = store.updateTrigger(
                id: scriptID,
                targetKindRaw: targetKindRaw,
                nameRaw: nameRaw,
                pathRaw: effectivePath,
                commandOrURLRaw: effectiveCmd,
                runModeRaw: runModeRaw,
                appLaunchModeRaw: appLaunchModeRaw,
                openItemModeRaw: openItemModeRaw,
                openWithAppRaw: openWithAppRaw,
                argumentsRaw: argsRaw,
                workingDirectoryModeRaw: cwdRaw,
                customWorkingDirectoryRaw: customCwdRaw,
                customEnvironmentRaw: customEnvRaw,
                confirmBeforeRun: confirmBeforeRun,
                timeoutRaw: timeoutRaw,
                showInMenuBar: showInMenuBar,
                moveToTop: moveToTop,
                removeScript: removeScript,
                now: now
            )
            var handleToStop: (any ScriptRunHandle)?
            switch res {
            case .success(nil):
                handleToStop = activeHandles.removeValue(forKey: scriptID)
                activeRuns.removeValue(forKey: scriptID)
                lastEventFireByScriptID.removeValue(forKey: scriptID)
                banner = TriggerStatusBanner(
                    title: locale.t("已移出列表", "Removed from List"),
                    message: locale.t("「\(existingName)」已移出，磁盘原文件未改动。", "\"\(existingName)\" removed; original file untouched."),
                    tone: "neutral"
                )
            case .success(.some):
                banner = nil
            case let .failure(err):
                banner = TriggerStatusBanner(
                    title: locale.t("无法更新配置", "Could Not Update Trigger"),
                    message: err.localizedMessage(locale: locale),
                    tone: "warning"
                )
            }
            return (res, handleToStop, locale)
        }

        stoppedHandle?.stop()
        if case let .success(updated) = result {
            if let updated {
                sendLog(level: "info", message: loc.t("已更新触发项：\(updated.displayName)", "Updated trigger: \(updated.displayName)"))
            } else {
                sendLog(level: "info", message: loc.t("已移出触发项：\(scriptID)", "Removed trigger: \(scriptID)"))
            }
        }
        rearmAndRespond(now: now, requestID: requestID)
    }

    private func handleRelinkScript(scriptID: String, payload: [String: Any], requestID: Any?, now: Date) {
        let paths = (payload["paths"] as? [String]) ?? []
        guard let pickedPath = paths.first else {
            rearmAndRespond(now: now, requestID: requestID)
            return
        }

        let (result, loc) = stateLock.withLock { () -> (Result<CustomScriptTrigger, TriggerValidationError>, TriggerLocale) in
            let res = store.relinkScriptPath(id: scriptID, pathRaw: pickedPath, now: now)
            switch res {
            case let .success(updated):
                let short = TriggerPathHelper.abbreviateHome(updated.scriptPath, homeDirectory: store.homeDirectory)
                banner = TriggerStatusBanner(
                    title: locale.t("已更新文件位置", "Path Relinked"),
                    message: locale.t("「\(updated.displayName)」-> \(short)", "\"\(updated.displayName)\" -> \(short)"),
                    tone: "success"
                )
            case let .failure(err):
                banner = TriggerStatusBanner(
                    title: locale.t("无法重新关联", "Could Not Relink"),
                    message: err.localizedMessage(locale: locale),
                    tone: "warning"
                )
            }
            return (res, locale)
        }

        if case let .success(updated) = result {
            sendLog(level: "info", message: loc.t("已重新定位：\(updated.displayName)", "Relinked: \(updated.displayName)"))
        }
        rearmAndRespond(now: now, requestID: requestID)
    }

    private func handleEditSchedule(scriptID: String, payload: [String: Any], requestID: Any?, now: Date) {
        let values = (payload["values"] as? [String: Any]) ?? payload
        let kindRaw = (values["scheduleKind"] as? String) ?? TriggerScheduleKind.manual.rawValue
        let timeRaw = (values["scheduleTime"] as? String) ?? ""
        let ruleRaw = (values["scheduleRule"] as? String) ?? ""
        let intervalRaw = (values["scheduleInterval"] as? String) ?? ""
        let weekdaysRaw = (values["scheduleWeekdays"] as? String) ?? ""
        let watchPathRaw = (values["watchPath"] as? String) ?? ""
        let enabled = values["scheduleEnabled"] == nil ? true : boolValue(values["scheduleEnabled"])

        let (result, loc) = stateLock.withLock { () -> (Result<CustomScriptTrigger, TriggerValidationError>, TriggerLocale) in
            let res = store.updateSchedule(
                scriptID: scriptID,
                kindRaw: kindRaw,
                timeRaw: timeRaw,
                ruleRaw: ruleRaw,
                intervalRaw: intervalRaw,
                weekdaysRaw: weekdaysRaw,
                watchPathRaw: watchPathRaw,
                enabled: enabled,
                now: now
            )
            switch res {
            case let .success(updated):
                let summary = updated.schedule.summary(locale: locale, homeDirectory: store.homeDirectory, calendar: store.calendar)
                banner = TriggerStatusBanner(
                    title: locale.t("已保存触发条件", "Condition Saved"),
                    message: locale.t("\(updated.displayName)：\(summary)", "\(updated.displayName): \(summary)"),
                    tone: "success"
                )
            case let .failure(err):
                banner = TriggerStatusBanner(
                    title: locale.t("触发条件无效", "Invalid Condition"),
                    message: err.localizedMessage(locale: locale),
                    tone: "warning"
                )
            }
            return (res, locale)
        }

        if case let .success(updated) = result {
            let summary = updated.schedule.summary(locale: loc, homeDirectory: store.homeDirectory, calendar: store.calendar)
            sendLog(level: "info", message: loc.t("已更新条件：\(updated.displayName) -> \(summary)", "Updated condition: \(updated.displayName) -> \(summary)"))
        }
        rearmAndRespond(now: now, requestID: requestID)
    }

    private func handleInspectLog(logID: String, requestID: Any?, now: Date) {
        stateLock.withLock {
            guard let entry = store.logEntry(id: logID) else {
                banner = nil
                return
            }
            let clock = TriggerTimeHelper.formatMonthDayClock(entry.timestamp, calendar: store.calendar)
            let status = entry.outcome.shortStatus(exitCode: entry.exitCode, durationSeconds: entry.durationSeconds, locale: locale)
            let detail = entry.outputDetail ?? entry.outputSummary ?? locale.t("（无标准输出）", "(No stdout/stderr output)")
            banner = TriggerStatusBanner(
                title: locale.t(
                    "\(entry.scriptName) · \(status)（\(clock)）",
                    "\(entry.scriptName) · \(status) (\(clock))"
                ),
                message: detail,
                tone: entry.outcome.isError ? "warning" : "neutral"
            )
        }
        sendResponse(id: requestID, result: buildCurrentPageDocument(now: now))
    }

    private func handleManualRun(scriptID: String, payload: [String: Any], requestID: Any?, now: Date) {
        let values = (payload["values"] as? [String: Any]) ?? payload
        let permitted = stateLock.withLock {
            guard let task = store.script(id:scriptID), matchesLocked(scriptID,payload) else { return false }
            if instruments { return !task.needsRunConsent || payload["values"] as? [String:Any] != nil }
            return (!task.confirmBeforeRun && values["confirmed"] == nil) || boolValue(values["confirmed"])
        }
        if !permitted {
            sendResponse(id: requestID, result: buildCurrentPageDocument(now: now))
            return
        }
        let started = triggerScript(scriptID: scriptID, context: ScriptExecutionContext(source: .manual), now: now)
        if !started {
            stateLock.withLock {
                if store.script(id: scriptID) == nil {
                    banner = TriggerStatusBanner(
                        title: locale.t("触发项不存在", "Trigger Not Found"),
                        message: locale.t("未找到该触发项记录。", "Trigger entry no longer exists."),
                        tone: "warning"
                    )
                }
            }
        }
        rearmAndRespond(now: now, requestID: requestID)
    }

    private func handleStopScript(scriptID: String, runID: String?, requestID: Any?, now: Date) {
        let handle: (any ScriptRunHandle)? = stateLock.withLock {
            guard let active = activeRuns[scriptID], !active.stopping,
                  active.runID == runID || (!currentForms && runID == nil),
                  let handle = activeHandles[scriptID] else { return nil }
            activeRuns[scriptID]?.stopping = true
            banner = nil
            return handle
        }
        handle?.stop()
        rearmAndRespond(now: now, requestID: requestID)
    }

    // MARK: - Event-Driven Triggers (onLaunch, onWake, fileWatch)

    private func syncEventMonitors() {
        guard enableTimers else { return }
        let (needsWake, watchPaths) = stateLock.withLock { () -> (Bool, [String]) in
            guard !isShuttingDown, !store.config.globalPaused else {
                return (false, [])
            }
            let wakeArmed = !store.armedTriggers(for: .onWake).isEmpty
            let paths = store.armedTriggers(for: .fileWatch).compactMap(\.schedule.watchPath)
            return (wakeArmed, paths)
        }

        if needsWake {
            wakeMonitor.start(queue: workQueue) { [weak self] in
                guard let self else { return }
                self.workQueue.asyncAfter(deadline: .now() + .seconds(3)) { [weak self] in
                    self?.handleWakeEvent(now: .now)
                }
            }
        } else {
            wakeMonitor.stop()
        }

        fileMonitor.updateWatchedPaths(watchPaths, queue: workQueue) { [weak self] changed in
            self?.handleFileChangeEvent(changedPaths: changed, now: .now)
        }
    }

    private func scheduleLaunchTriggersIfNeeded() {
        guard enableTimers else { return }
        let hasLaunch = stateLock.withLock { !store.armedTriggers(for: .onLaunch).isEmpty }
        guard hasLaunch else { return }
        workQueue.asyncAfter(deadline: .now() + .seconds(2)) { [weak self] in
            self?.handleLaunchTriggers(now: .now)
        }
    }

    private func handleLaunchTriggers(now: Date) {
        let candidates: [CustomScriptTrigger] = stateLock.withLock {
            guard !isShuttingDown else { return [] }
            return store.armedTriggers(for: .onLaunch).filter { script in
                if let last = script.lastRunAt, now.timeIntervalSince(last) < Self.launchCooldownSeconds {
                    return false
                }
                return true
            }
        }
        var triggeredAny = false
        for script in candidates {
            if triggerScript(scriptID: script.id, context: ScriptExecutionContext(source: .onLaunch), now: now) {
                triggeredAny = true
            }
        }
        if triggeredAny {
            pushUpdates(now: now, target: "all")
        }
    }

    private func handleWakeEvent(now: Date) {
        let candidates: [CustomScriptTrigger] = stateLock.withLock {
            guard !isShuttingDown else { return [] }
            return store.armedTriggers(for: .onWake).filter { script in
                if let last = lastEventFireByScriptID[script.id], now.timeIntervalSince(last) < Self.wakeCooldownSeconds {
                    return false
                }
                lastEventFireByScriptID[script.id] = now
                return true
            }
        }
        var triggeredAny = false
        for script in candidates {
            if triggerScript(scriptID: script.id, context: ScriptExecutionContext(source: .onWake), now: now) {
                triggeredAny = true
            }
        }
        if triggeredAny {
            pushUpdates(now: now, target: "all")
        }
    }

    private func handleFileChangeEvent(changedPaths: [String], now: Date) {
        guard !changedPaths.isEmpty else { return }
        let normalizedChanges = changedPaths.map { URL(fileURLWithPath: $0).standardizedFileURL.path }

        let matched: [(script: CustomScriptTrigger, changedPath: String)] = stateLock.withLock {
            guard !isShuttingDown else { return [] }
            var pairs: [(CustomScriptTrigger, String)] = []
            for script in store.armedTriggers(for: .fileWatch) {
                guard let watchPath = script.schedule.watchPath, !watchPath.isEmpty else { continue }
                let watchPrefix = watchPath.hasSuffix("/") ? watchPath : watchPath + "/"
                guard let hit = normalizedChanges.first(where: { $0 == watchPath || $0.hasPrefix(watchPrefix) }) else {
                    continue
                }
                if let last = lastEventFireByScriptID[script.id], now.timeIntervalSince(last) < Self.fileWatchCooldownSeconds {
                    continue
                }
                lastEventFireByScriptID[script.id] = now
                pairs.append((script, hit))
            }
            return pairs
        }

        var triggeredAny = false
        for pair in matched {
            let ctx = ScriptExecutionContext(source: .fileWatch, changedPath: pair.changedPath)
            if triggerScript(scriptID: pair.script.id, context: ctx, now: now) {
                triggeredAny = true
            }
        }
        if triggeredAny {
            pushUpdates(now: now, target: "all")
        }
    }

    // MARK: - Asynchronous Script Execution

    @discardableResult
    private func triggerScript(scriptID: String, context: ScriptExecutionContext, now: Date) -> Bool {
        let prep: (script: CustomScriptTrigger, runID: String, loc: TriggerLocale)? = stateLock.withLock {
            guard !isShuttingDown, let script = store.script(id: scriptID) else {
                return nil
            }
            if activeRuns[scriptID] != nil {
                if context.source != .manual {
                    store.appendLog(TriggerExecutionLogEntry(
                        timestamp: now,
                        scriptID: script.id,
                        scriptName: script.displayName,
                        source: context.source,
                        outcome: .skippedOverlap,
                        outputSummary: locale.t("上次运行尚未结束", "Previous run still active")
                    ))
                }
                return nil
            }
            let runID = UUID().uuidString
            commands.removeValue(forKey:scriptID)
            activeRuns[scriptID] = ActiveScriptRunInfo(
                runID: runID,
                scriptID: script.id,
                scriptName: script.displayName,
                source: context.source,
                startedAt: now
            )
            if context.source == .manual {
                banner = nil
            }
            return (script, runID, locale)
        }

        guard let prep else { return false }

        sendLog(
            level: "info",
            message: prep.loc.t(
                "开始\(context.source.label(locale: prep.loc))执行：\(prep.script.displayName)",
                "Starting \(context.source.label(locale: prep.loc).lowercased()) run: \(prep.script.displayName)"
            )
        )

        let handle = runner.start(script: prep.script, context: context, locale: prep.loc) { [weak self] result in
            guard let self else { return }
            self.workQueue.async {
                self.handleScriptFinished(
                    scriptID: prep.script.id,
                    runID: prep.runID,
                    scriptName: prep.script.displayName,
                    source: context.source,
                    result: result,
                    finishedAt: .now
                )
            }
        }

        let stillActive = stateLock.withLock {
            guard !isShuttingDown, activeRuns[scriptID]?.runID == prep.runID else { return false }
            activeHandles[scriptID] = handle
            return true
        }
        guard stillActive else { handle.stopSync(); return false }
        ensureRunningPulseTimer()
        return true
    }

    private func handleScriptFinished(
        scriptID: String,
        runID: String,
        scriptName: String,
        source: TriggerRunSource,
        result: ScriptExecutionResult,
        finishedAt: Date
    ) {
        let (shouldProcess, loc, mode, hasRemainingRuns) = stateLock.withLock { () -> (Bool, TriggerLocale, TriggerNotifyMode, Bool) in
            guard !isShuttingDown else { return (false, locale, notifyMode, false) }
            // A late or repeated callback cannot consume another run's handle or log.
            guard activeRuns[scriptID]?.runID == runID else { return (false, locale, notifyMode, !activeRuns.isEmpty) }
            activeRuns.removeValue(forKey: scriptID)
            commands.removeValue(forKey:scriptID)
            activeHandles.removeValue(forKey: scriptID)
            guard store.script(id: scriptID) != nil else { return (false, locale, notifyMode, !activeRuns.isEmpty) }
            store.recordExecutionResult(
                scriptID: scriptID,
                scriptName: scriptName,
                source: source,
                result: result,
                finishedAt: finishedAt
            )
            return (true, locale, notifyMode, !activeRuns.isEmpty)
        }
        if !hasRemainingRuns { stopRunningPulseTimer() }
        guard shouldProcess else { return }

        if result.outcome.isError {
            armFailureClearTimer()
        } else {
            cancelFailureClearTimer()
        }

        let statusText = result.outcome.shortStatus(
            exitCode: result.exitCode,
            durationSeconds: result.durationSeconds,
            locale: loc
        )
        let logLevel = result.outcome.isError ? "warning" : "info"
        sendLog(
            level: logLevel,
            message: loc.t(
                "执行结束：\(scriptName)（\(statusText)）",
                "Finished: \(scriptName) (\(statusText))"
            )
        )

        let shouldNotify: Bool = switch mode {
        case .silent: false
        case .failuresOnly: result.outcome.isError
        case .all: result.outcome != .stopped
        }
        if shouldNotify {
            sendNotification(
                title: result.outcome.isError
                    ? loc.t("触发失败：\(scriptName)", "Trigger Failed: \(scriptName)")
                    : loc.t("触发完成：\(scriptName)", "Trigger Finished: \(scriptName)"),
                body: statusText,
                tone: result.outcome.isError ? "critical" : "success",
                dedupeKey: "run-\(scriptID)-\(result.outcome.rawValue)",
                cooldownSeconds: 30
            )
        }

        pushUpdates(now: finishedAt, target: "all")
    }

    // MARK: - Scheduler Evaluation & Timers

    @discardableResult
    private func evaluateSchedule(now: Date, pushIfUnchanged: Bool) -> Bool {
        let (outcome, loc) = stateLock.withLock { () -> (TriggerTickOutcome?, TriggerLocale) in
            guard !isShuttingDown else {
                return (TriggerTickOutcome(eventsToRun: [], missedEvents: [], slotKeysToMarkFired: [], intervalScriptIDsTriggered: [], onceScriptIDsToDisable: [], nextWakeupSeconds: nil), locale)
            }
            let eval = TriggerScheduleEngine.evaluateTick(config: store.config, now: now, calendar: store.calendar)
            let saved = store.applyTickState(
                slotKeys: eval.slotKeysToMarkFired,
                intervalScriptIDs: eval.intervalScriptIDsTriggered,
                onceScriptIDsToDisable: eval.onceScriptIDsToDisable,
                missedEvents: eval.missedEvents,
                now: now
            )
            return (saved ? eval : nil, locale)
        }
        guard let outcome else {
            // Retry inside the normal grace window. The next evaluation decides
            // whether the slot is still due or should be recorded as missed.
            armScheduleTimer(delaySeconds: 60)
            return false
        }

        for missed in outcome.missedEvents {
            let clock = TriggerTimeHelper.formatClockDate(missed.scheduledAt, calendar: store.calendar)
            sendLog(
                level: "info",
                message: loc.t(
                    "休眠期间错过「\(missed.scriptName)」\(clock) 定时，已跳过",
                    "Missed \(clock) schedule for \(missed.scriptName) while asleep; skipped"
                )
            )
        }

        var triggeredAny = false
        for event in outcome.eventsToRun {
            if triggerScript(scriptID: event.scriptID, context: ScriptExecutionContext(source: .scheduled), now: now) {
                triggeredAny = true
            }
        }

        armScheduleTimer(delaySeconds: outcome.nextWakeupSeconds)
        if pushIfUnchanged || triggeredAny || !outcome.missedEvents.isEmpty || !outcome.onceScriptIDsToDisable.isEmpty {
            pushUpdates(now: now, target: "all")
        } else {
            pushMenuBarIfChanged(now: now)
        }
        return true
    }

    private func rearmAndRespond(now: Date, requestID: Any?) {
        let nextWakeup: TimeInterval? = stateLock.withLock {
            TriggerScheduleEngine.nextWakeupSeconds(config: store.config, now: now, calendar: store.calendar)
        }
        armScheduleTimer(delaySeconds: nextWakeup)
        syncEventMonitors()
        let pageDoc = buildCurrentPageDocument(now: now)
        sendResponse(id: requestID, result: pageDoc)
        pushUpdates(now: now, target: "all")
    }

    private func armScheduleTimer(delaySeconds: TimeInterval?) {
        guard enableTimers else { return }
        scheduleTimer?.cancel()
        scheduleTimer = nil
        guard !stateLock.withLock({ isShuttingDown }) else { return }
        if useHostClock {
            guard scheduledByHost || delaySeconds != nil else { return }
            scheduledByHost = delaySeconds != nil
            let seconds = delaySeconds.map { min(604_800, max(1, ceil($0))) } ?? 0
            sendNotification(method: "host.schedule.live", params: ["seconds": seconds, "once": true])
            return
        }
        guard let delaySeconds else { return }

        let clamped = max(1, min(60, Int(ceil(delaySeconds))))
        let timer = DispatchSource.makeTimerSource(queue: workQueue)
        timer.schedule(wallDeadline: .now() + .seconds(clamped), leeway: .milliseconds(250))
        timer.setEventHandler { [weak self] in
            self?.evaluateSchedule(now: .now, pushIfUnchanged: false)
        }
        scheduleTimer = timer
        timer.resume()
    }

    private func ensureRunningPulseTimer() {
        guard enableTimers, runningPulseTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: workQueue)
        timer.schedule(deadline: .now() + .seconds(5), repeating: .seconds(5), leeway: .milliseconds(300))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let hasRuns = self.stateLock.withLock { !self.isShuttingDown && !self.activeRuns.isEmpty }
            if hasRuns {
                self.pushUpdates(now: .now, target: "all")
            } else {
                self.stopRunningPulseTimer()
            }
        }
        runningPulseTimer = timer
        timer.resume()
    }

    private func stopRunningPulseTimer() {
        runningPulseTimer?.cancel()
        runningPulseTimer = nil
    }

    private func armFailureClearTimer() {
        guard enableTimers else { return }
        failureClearTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: workQueue)
        timer.schedule(wallDeadline: .now() + .seconds(Self.failureBannerWindowSeconds), leeway: .seconds(2))
        timer.setEventHandler { [weak self] in
            self?.pushMenuBarIfChanged(now: .now)
            self?.cancelFailureClearTimer()
        }
        failureClearTimer = timer
        timer.resume()
    }

    private func cancelFailureClearTimer() {
        failureClearTimer?.cancel()
        failureClearTimer = nil
    }

    private func stopTimers() {
        scheduleTimer?.cancel()
        scheduleTimer = nil
        stopRunningPulseTimer()
        cancelFailureClearTimer()
    }

    // MARK: - View Builders & Push Events

    private func buildCurrentMenuBarPayload(now: Date) -> [String: Any] {
        stateLock.withLock {
            let snapshot = TriggerScheduleEngine.buildSnapshot(config: store.config, now: now, calendar: store.calendar)
            return TriggerPresenter.menuBarPayload(
                config: store.config,
                snapshot: snapshot,
                activeRuns: activeRuns,
                locale: locale,
                now: now,
                calendar: store.calendar
            )
        }
    }

    private func buildCurrentPopoverDocument(now: Date) -> [String: Any] {
        stateLock.withLock {
            let snapshot = TriggerScheduleEngine.buildSnapshot(config: store.config, now: now, calendar: store.calendar)
            return TriggerPresenter.popoverDocument(
                config: store.config,
                snapshot: snapshot,
                activeRuns: activeRuns,
                hostSupportsFilePicker: hostSupportsFilePicker,
                homeDirectory: store.homeDirectory,
                locale: locale,
                now: now,
                calendar: store.calendar, instruments: instruments, commandIDs:commandIDsLocked()
            )
        }
    }

    private func buildCurrentPageDocument(now: Date) -> [String: Any] {
        stateLock.withLock {
            let snapshot = TriggerScheduleEngine.buildSnapshot(config: store.config, now: now, calendar: store.calendar)
            return TriggerPresenter.pageDocument(
                config: store.config,
                snapshot: snapshot,
                activeRuns: activeRuns,
                banner: banner,
                hostSupportsFilePicker: hostSupportsFilePicker,
                homeDirectory: store.homeDirectory,
                locale: locale,
                now: now,
                calendar: store.calendar, instruments: instruments, commandIDs:commandIDsLocked()
            )
        }
    }

    private func pushUpdates(now: Date, target: String) {
        let menuBar = buildCurrentMenuBarPayload(now: now)
        sendNotification(method: "host.menubar.push", params: menuBar)
        if let sig = canonicalSignature(menuBar) {
            stateLock.withLock { lastMenuBarSignature = sig }
        }
        sendNotification(method: "host.ui.invalidate", params: ["target": target])
    }

    private func pushMenuBarIfChanged(now: Date) {
        let menuBar = buildCurrentMenuBarPayload(now: now)
        guard let sig = canonicalSignature(menuBar) else { return }
        let changed = stateLock.withLock { () -> Bool in
            if lastMenuBarSignature == sig { return false }
            lastMenuBarSignature = sig
            return true
        }
        if changed {
            sendNotification(method: "host.menubar.push", params: menuBar)
        }
    }

    private func canonicalSignature(_ dict: [String: Any]) -> String? {
        guard let data = try? JSONSerialization.data(withJSONObject: dict, options: [.sortedKeys]) else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    // MARK: - Wire I/O

    private func sendResponse(id: Any?, result: Any) {
        guard let id else { return }
        writeEnvelope(["jsonrpc": "2.0", "id": id, "result": result])
    }

    private func sendError(id: Any?, code: Int, message: String) {
        guard let id else { return }
        writeEnvelope([
            "jsonrpc": "2.0",
            "id": id,
            "error": ["code": code, "message": message],
        ])
    }

    private func sendNotification(method: String, params: [String: Any]) {
        writeEnvelope([
            "jsonrpc": "2.0",
            "method": method,
            "params": params,
        ])
    }

    private func sendLog(level: String, message: String) {
        sendNotification(method: "host.log", params: ["level": level, "message": message])
    }

    private func sendNotification(
        title: String,
        body: String,
        tone: String,
        dedupeKey: String,
        cooldownSeconds: Int
    ) {
        sendNotification(method: "host.notify", params: [
            "title": title,
            "body": body,
            "tone": tone,
            "dedupeKey": dedupeKey,
            "cooldownSeconds": cooldownSeconds,
        ])
    }

    private func writeEnvelope(_ object: [String: Any]) {
        if let customWriter {
            customWriter(object)
            return
        }
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: []) else { return }
        writeLock.withLock {
            FileHandle.standardOutput.write(data)
            FileHandle.standardOutput.write(Data([0x0A]))
        }
    }

    private func boolValue(_ value: Any?) -> Bool {
        if let b = value as? Bool { return b }
        if let n = value as? NSNumber { return n.boolValue }
        if let s = value as? String {
            return ["1", "true", "yes", "on"].contains(s.lowercased())
        }
        return false
    }
}

private struct UncheckedJSONBox: @unchecked Sendable {
    let value: [String: Any]
    init(_ value: [String: Any]) {
        self.value = value
    }
}
