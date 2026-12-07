import Darwin
import Foundation

/// Resident JSON-RPC 2.0 stdio server for `com.aibro.plugin.custom-triggers` (自定义触发).
///
/// Design guarantees:
/// - Cold start NEVER scans `~/Documents`, `~/Desktop`, or `~/Downloads` and NEVER launches Terminal/PTY.
/// - Scripts execute asynchronously in isolated process groups so `page.action` returns immediately (< 5ms)
///   and Stop / Shutdown tear down child trees cleanly with zero orphan processes.
/// - Wall-clock `DispatchSourceTimer` (`wallDeadline`) drives scheduled triggers cleanly across sleep/wake.
public final class TriggerServer: @unchecked Sendable {
    public typealias LineWriter = @Sendable ([String: Any]) -> Void

    private let writeLock = NSLock()
    private let stateLock = NSLock()
    private let workQueue = DispatchQueue(label: "com.aibro.plugin.custom-triggers.work", qos: .utility)

    private let store: TriggerStore
    private let runner: any ScriptRunning
    private let customWriter: LineWriter?
    private let enableTimers: Bool

    private var locale: TriggerLocale = .zhHans
    private var notifyMode: TriggerNotifyMode = .failuresOnly
    private var hostSupportsFilePicker = false
    private var banner: TriggerStatusBanner?
    private var activeRuns: [String: ActiveScriptRunInfo] = [:]
    private var activeHandles: [String: any ScriptRunHandle] = [:]
    private var scheduleTimer: (any DispatchSourceTimer)?
    private var runningPulseTimer: (any DispatchSourceTimer)?
    private var lastMenuBarSignature: String?
    private var isShuttingDown = false

    public init(
        calendar: Calendar = .current,
        homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path,
        runner: (any ScriptRunning)? = nil,
        initialConfig: CustomTriggersConfig = CustomTriggersConfig(),
        writer: LineWriter? = nil,
        enableTimers: Bool = true
    ) {
        self.store = TriggerStore(calendar: calendar, homeDirectory: homeDirectory, initialConfig: initialConfig)
        self.runner = runner ?? ProcessGroupScriptRunner(homeDirectory: homeDirectory)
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

    /// Synchronous schedule tick entrypoint for unit tests.
    public func runTickSync(now: Date = .now) {
        evaluateSchedule(now: now, pushIfUnchanged: false)
    }

    /// Current config snapshot for unit tests.
    public func currentConfigSnapshot() -> CustomTriggersConfig {
        stateLock.withLock { store.config }
    }

    /// Active runs snapshot for unit tests.
    public func currentActiveRunsSnapshot() -> [String: ActiveScriptRunInfo] {
        stateLock.withLock { activeRuns }
    }

    private func beginShutdown() {
        stopTimers()
        let handles: [any ScriptRunHandle] = stateLock.withLock {
            isShuttingDown = true
            let all = Array(activeHandles.values)
            activeHandles.removeAll()
            activeRuns.removeAll()
            store.flushIfDirty(force: true)
            return all
        }
        for handle in handles {
            handle.stop()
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
                let warning = store.configure(dataDirectory: dataDirectory, now: now)
                return (warning, store.config.scripts.count)
            }

            sendResponse(id: requestID, result: [
                "protocolVersion": 1,
                "pluginID": TriggerPresenter.pluginID,
                "pluginVersion": TriggerPresenter.pluginVersion,
                "capabilities": ["companion", "ui.page", "ui.popover", "host.events"],
            ])

            if let loadWarning {
                sendLog(level: "warning", message: loadWarning)
            }
            sendLog(
                level: "info",
                message: incomingLocale.t(
                    "自定义触发 v\(TriggerPresenter.pluginVersion) 已就绪（已收录 \(count) 个脚本）",
                    "Custom Triggers v\(TriggerPresenter.pluginVersion) ready (\(count) scripts enrolled)"
                )
            )

            evaluateSchedule(now: now, pushIfUnchanged: true)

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
        case "import-files":
            handleImportFiles(payload: payload, requestID: requestID, now: now)

        case "add-script":
            handleAddScript(payload: payload, requestID: requestID, now: now)

        case "toggle-pause":
            let (paused, loc) = stateLock.withLock { () -> (Bool, TriggerLocale) in
                let isPaused = store.toggleGlobalPaused(now: now)
                banner = nil
                return (isPaused, locale)
            }
            sendLog(
                level: "info",
                message: paused
                    ? loc.t("已暂停全部脚本定时触发", "Paused all scheduled script triggers")
                    : loc.t("已恢复脚本定时触发", "Resumed scheduled script triggers")
            )
            rearmAndRespond(now: now, requestID: requestID)

        case "stop-all":
            let (handles, loc) = stateLock.withLock { () -> ([any ScriptRunHandle], TriggerLocale) in
                let all = Array(activeHandles.values)
                banner = nil
                return (all, locale)
            }
            for handle in handles {
                handle.stop()
            }
            if !handles.isEmpty {
                sendLog(level: "info", message: loc.t("已请求停止 \(handles.count) 个运行中的脚本", "Requested stop for \(handles.count) running script(s)"))
            }
            rearmAndRespond(now: now, requestID: requestID)

        case "dismiss-banner":
            stateLock.withLock { banner = nil }
            sendResponse(id: requestID, result: buildCurrentPageDocument(now: now))

        default:
            if actionID.hasPrefix("run-") {
                let scriptID = (payload["scriptId"] as? String) ?? String(actionID.dropFirst("run-".count))
                handleManualRun(scriptID: scriptID, requestID: requestID, now: now)
            } else if actionID.hasPrefix("stop-") {
                let scriptID = (payload["scriptId"] as? String) ?? String(actionID.dropFirst("stop-".count))
                handleStopScript(scriptID: scriptID, requestID: requestID, now: now)
            } else if actionID.hasPrefix("edit-script-") {
                let scriptID = (payload["scriptId"] as? String) ?? String(actionID.dropFirst("edit-script-".count))
                handleEditScript(scriptID: scriptID, payload: payload, requestID: requestID, now: now)
            } else if actionID.hasPrefix("edit-schedule-") {
                let scriptID = (payload["scriptId"] as? String) ?? String(actionID.dropFirst("edit-schedule-".count))
                handleEditSchedule(scriptID: scriptID, payload: payload, requestID: requestID, now: now)
            } else if actionID.hasPrefix("relink-") {
                let scriptID = (payload["scriptId"] as? String) ?? String(actionID.dropFirst("relink-".count))
                handleRelinkScript(scriptID: scriptID, payload: payload, requestID: requestID, now: now)
            } else {
                sendResponse(id: requestID, result: buildCurrentPageDocument(now: now))
            }
        }
    }

    private func handleImportFiles(payload: [String: Any], requestID: Any?, now: Date) {
        let paths = (payload["paths"] as? [String]) ?? []
        let (outcome, loc) = stateLock.withLock { () -> (BatchEnrollOutcome, TriggerLocale) in
            let res = store.enrollPaths(paths, now: now, locale: locale)
            if !res.added.isEmpty {
                let names = res.added.prefix(3).map(\.displayName).joined(separator: locale.t("、", ", "))
                let more = res.added.count > 3 ? locale.t(" 等 \(res.added.count) 个", " +\(res.added.count - 3)") : ""
                let dupSuffix = res.skippedDuplicateNames.isEmpty
                    ? ""
                    : locale.t("（已跳过 \(res.skippedDuplicateNames.count) 个重复项）", " (skipped \(res.skippedDuplicateNames.count) duplicate)")
                banner = TriggerStatusBanner(
                    title: locale.t("已收录 \(res.added.count) 个脚本", "Enrolled \(res.added.count) Script(s)"),
                    message: locale.t(
                        "「\(names)\(more)」已加入触发列表\(dupSuffix)，现在可在菜单栏一键触发或点击「定时」配置周期执行。",
                        "Added \(names)\(more)\(dupSuffix). Trigger in 1 click from the menu bar or configure a schedule."
                    ),
                    tone: "success"
                )
            } else if !res.skippedDuplicateNames.isEmpty {
                let names = res.skippedDuplicateNames.prefix(2).joined(separator: locale.t("、", ", "))
                banner = TriggerStatusBanner(
                    title: locale.t("所选脚本已在列表中", "Script Already Enrolled"),
                    message: locale.t("「\(names)」已收录，无需重复添加。", "\"\(names)\" is already in your list."),
                    tone: "neutral"
                )
            } else if let firstFail = res.failures.first {
                banner = TriggerStatusBanner(
                    title: locale.t("无法收录所选文件", "Could Not Enroll File"),
                    message: firstFail,
                    tone: "warning"
                )
            }
            return (res, locale)
        }

        if !outcome.added.isEmpty {
            let names = outcome.added.map(\.displayName).joined(separator: ", ")
            sendLog(level: "info", message: loc.t("已收录脚本：\(names)", "Enrolled scripts: \(names)"))
        }
        rearmAndRespond(now: now, requestID: requestID)
    }

    private func handleAddScript(payload: [String: Any], requestID: Any?, now: Date) {
        let values = (payload["values"] as? [String: Any]) ?? payload
        let nameRaw = (values["name"] as? String) ?? ""
        let pathRaw = (values["scriptPath"] as? String) ?? ""
        let runModeRaw = (values["runMode"] as? String) ?? ScriptRunMode.auto.rawValue
        let argsRaw = (values["arguments"] as? String) ?? ""
        let cwdRaw = (values["workingDirectoryMode"] as? String) ?? WorkingDirectoryMode.scriptDir.rawValue
        let showInMenuBar = values["showInMenuBar"] == nil ? true : boolValue(values["showInMenuBar"])

        let (result, loc) = stateLock.withLock { () -> (Result<CustomScriptTrigger, TriggerValidationError>, TriggerLocale) in
            let res = store.addScript(
                nameRaw: nameRaw,
                pathRaw: pathRaw,
                runModeRaw: runModeRaw,
                argumentsRaw: argsRaw,
                workingDirectoryModeRaw: cwdRaw,
                showInMenuBar: showInMenuBar,
                now: now
            )
            switch res {
            case let .success(created):
                banner = TriggerStatusBanner(
                    title: locale.t("已收录脚本", "Script Enrolled"),
                    message: locale.t(
                        "「\(created.displayName)」已加入自定义触发，可在菜单栏一键执行或设置定时。",
                        "\"\(created.displayName)\" is ready to trigger from the menu bar or on schedule."
                    ),
                    tone: "success"
                )
            case let .failure(err):
                banner = TriggerStatusBanner(
                    title: locale.t("无法收录脚本", "Could Not Enroll Script"),
                    message: err.localizedMessage(locale: locale),
                    tone: "warning"
                )
            }
            return (res, locale)
        }

        if case let .success(created) = result {
            sendLog(level: "info", message: loc.t("已收录脚本：\(created.displayName)", "Enrolled script: \(created.displayName)"))
        }
        rearmAndRespond(now: now, requestID: requestID)
    }

    private func handleEditScript(scriptID: String, payload: [String: Any], requestID: Any?, now: Date) {
        let values = (payload["values"] as? [String: Any]) ?? payload
        let nameRaw = (values["name"] as? String) ?? ""
        let pathRaw = (values["scriptPath"] as? String) ?? ""
        let runModeRaw = (values["runMode"] as? String) ?? ScriptRunMode.auto.rawValue
        let argsRaw = (values["arguments"] as? String) ?? ""
        let cwdRaw = (values["workingDirectoryMode"] as? String) ?? WorkingDirectoryMode.scriptDir.rawValue
        let showInMenuBar = values["showInMenuBar"] == nil ? true : boolValue(values["showInMenuBar"])
        let removeScript = boolValue(values["removeScript"])

        let (result, stoppedHandle, loc) = stateLock.withLock { () -> (Result<CustomScriptTrigger?, TriggerValidationError>, (any ScriptRunHandle)?, TriggerLocale) in
            let existingName = store.script(id: scriptID)?.displayName ?? scriptID
            let res = store.updateScript(
                id: scriptID,
                nameRaw: nameRaw,
                pathRaw: pathRaw,
                runModeRaw: runModeRaw,
                argumentsRaw: argsRaw,
                workingDirectoryModeRaw: cwdRaw,
                showInMenuBar: showInMenuBar,
                removeScript: removeScript,
                now: now
            )
            var handleToStop: (any ScriptRunHandle)?
            switch res {
            case .success(nil):
                handleToStop = activeHandles.removeValue(forKey: scriptID)
                activeRuns.removeValue(forKey: scriptID)
                banner = TriggerStatusBanner(
                    title: locale.t("已移出收录列表", "Removed from List"),
                    message: locale.t(
                        "「\(existingName)」已从触发列表移除（原脚本文件保留在原目录未被删除）。",
                        "\"\(existingName)\" was removed from your list (the original file on disk is untouched)."
                    ),
                    tone: "neutral"
                )
            case .success(.some):
                banner = nil
            case let .failure(err):
                banner = TriggerStatusBanner(
                    title: locale.t("无法更新脚本", "Could Not Update Script"),
                    message: err.localizedMessage(locale: locale),
                    tone: "warning"
                )
            }
            return (res, handleToStop, locale)
        }

        stoppedHandle?.stop()
        if case let .success(updated) = result {
            if let updated {
                sendLog(level: "info", message: loc.t("已更新脚本配置：\(updated.displayName)", "Updated script: \(updated.displayName)"))
            } else {
                sendLog(level: "info", message: loc.t("已移出脚本：\(scriptID)", "Removed script: \(scriptID)"))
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
                banner = TriggerStatusBanner(
                    title: locale.t("已更新脚本文件位置", "Script File Relinked"),
                    message: locale.t(
                        "「\(updated.displayName)」已重新关联至 \(TriggerPathHelper.abbreviateHome(updated.scriptPath, homeDirectory: store.homeDirectory))。",
                        "\"\(updated.displayName)\" now points to \(TriggerPathHelper.abbreviateHome(updated.scriptPath, homeDirectory: store.homeDirectory))."
                    ),
                    tone: "success"
                )
            case let .failure(err):
                banner = TriggerStatusBanner(
                    title: locale.t("无法重新关联脚本", "Could Not Relink Script"),
                    message: err.localizedMessage(locale: locale),
                    tone: "warning"
                )
            }
            return (res, locale)
        }

        if case let .success(updated) = result {
            sendLog(level: "info", message: loc.t("已重新定位脚本文件：\(updated.displayName)", "Relinked script file: \(updated.displayName)"))
        }
        rearmAndRespond(now: now, requestID: requestID)
    }

    private func handleEditSchedule(scriptID: String, payload: [String: Any], requestID: Any?, now: Date) {
        let values = (payload["values"] as? [String: Any]) ?? payload
        let kindRaw = (values["scheduleKind"] as? String) ?? TriggerScheduleKind.manual.rawValue
        let timeRaw = (values["scheduleTime"] as? String) ?? ""
        let intervalRaw = (values["scheduleInterval"] as? String) ?? ""
        let weekdaysRaw = (values["scheduleWeekdays"] as? String) ?? ""
        let enabled = values["scheduleEnabled"] == nil ? true : boolValue(values["scheduleEnabled"])

        let (result, loc) = stateLock.withLock { () -> (Result<CustomScriptTrigger, TriggerValidationError>, TriggerLocale) in
            let res = store.updateSchedule(
                scriptID: scriptID,
                kindRaw: kindRaw,
                timeRaw: timeRaw,
                intervalRaw: intervalRaw,
                weekdaysRaw: weekdaysRaw,
                enabled: enabled,
                now: now
            )
            switch res {
            case let .success(updated):
                banner = TriggerStatusBanner(
                    title: locale.t("已保存定时配置", "Schedule Saved"),
                    message: locale.t(
                        "「\(updated.displayName)」：\(updated.schedule.summary(locale: locale))。",
                        "\"\(updated.displayName)\": \(updated.schedule.summary(locale: locale))."
                    ),
                    tone: "success"
                )
            case let .failure(err):
                banner = TriggerStatusBanner(
                    title: locale.t("无法保存定时配置", "Invalid Schedule"),
                    message: err.localizedMessage(locale: locale),
                    tone: "warning"
                )
            }
            return (res, locale)
        }

        if case let .success(updated) = result {
            sendLog(level: "info", message: loc.t("已更新定时：\(updated.displayName) -> \(updated.schedule.summary(locale: loc))", "Updated schedule: \(updated.displayName) -> \(updated.schedule.summary(locale: loc))"))
        }
        rearmAndRespond(now: now, requestID: requestID)
    }

    private func handleManualRun(scriptID: String, requestID: Any?, now: Date) {
        let started = triggerScript(scriptID: scriptID, source: .manual, now: now)
        if !started {
            stateLock.withLock {
                if store.script(id: scriptID) == nil {
                    banner = TriggerStatusBanner(
                        title: locale.t("脚本不存在", "Script Not Found"),
                        message: locale.t("未找到该脚本记录。", "Script entry no longer exists."),
                        tone: "warning"
                    )
                }
            }
        }
        rearmAndRespond(now: now, requestID: requestID)
    }

    private func handleStopScript(scriptID: String, requestID: Any?, now: Date) {
        let (handle, name, loc) = stateLock.withLock { () -> ((any ScriptRunHandle)?, String?, TriggerLocale) in
            let h = activeHandles[scriptID]
            let n = activeRuns[scriptID]?.scriptName ?? store.script(id: scriptID)?.displayName
            banner = nil
            return (h, n, locale)
        }
        handle?.stop()
        if let name {
            sendLog(level: "info", message: loc.t("已停止脚本：\(name)", "Stopped script: \(name)"))
        }
        rearmAndRespond(now: now, requestID: requestID)
    }

    // MARK: - Asynchronous Script Execution

    @discardableResult
    private func triggerScript(scriptID: String, source: TriggerRunSource, now: Date) -> Bool {
        let prep: (script: CustomScriptTrigger, runID: String, loc: TriggerLocale)? = stateLock.withLock {
            guard !isShuttingDown, let script = store.script(id: scriptID) else {
                return nil
            }
            if activeRuns[scriptID] != nil {
                if source == .scheduled {
                    store.appendLog(TriggerExecutionLogEntry(
                        timestamp: now,
                        scriptID: script.id,
                        scriptName: script.displayName,
                        source: .scheduled,
                        outcome: .skippedOverlap,
                        outputSummary: locale.t("上次运行尚未结束", "Previous run still active")
                    ))
                }
                return nil
            }
            let runID = UUID().uuidString
            activeRuns[scriptID] = ActiveScriptRunInfo(
                runID: runID,
                scriptID: script.id,
                scriptName: script.displayName,
                source: source,
                startedAt: now
            )
            if source == .manual {
                banner = nil
            }
            return (script, runID, locale)
        }

        guard let prep else { return false }

        sendLog(
            level: "info",
            message: prep.loc.t(
                "开始\(source.label(locale: prep.loc))执行：\(prep.script.displayName)",
                "Starting \(source.label(locale: prep.loc).lowercased()) run: \(prep.script.displayName)"
            )
        )

        let handle = runner.start(script: prep.script, locale: prep.loc) { [weak self] result in
            guard let self else { return }
            self.workQueue.async {
                self.handleScriptFinished(
                    scriptID: prep.script.id,
                    runID: prep.runID,
                    scriptName: prep.script.displayName,
                    source: source,
                    result: result,
                    finishedAt: .now
                )
            }
        }

        stateLock.withLock {
            if activeRuns[scriptID]?.runID == prep.runID {
                activeHandles[scriptID] = handle
            }
        }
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
            if activeRuns[scriptID]?.runID == runID {
                activeRuns.removeValue(forKey: scriptID)
                activeHandles.removeValue(forKey: scriptID)
            }
            store.recordExecutionResult(
                scriptID: scriptID,
                scriptName: scriptName,
                source: source,
                result: result,
                finishedAt: finishedAt
            )
            return (true, locale, notifyMode, !activeRuns.isEmpty)
        }
        guard shouldProcess else { return }

        if !hasRemainingRuns {
            stopRunningPulseTimer()
        }

        let statusText = result.outcome.shortStatus(
            exitCode: result.exitCode,
            durationSeconds: result.durationSeconds,
            locale: loc
        )
        let logLevel = result.outcome.isError ? "warning" : "info"
        let detailSuffix = result.outputSummary.map { " · \($0)" } ?? ""
        sendLog(
            level: logLevel,
            message: loc.t(
                "执行结束：\(scriptName)（\(statusText)）\(detailSuffix)",
                "Finished: \(scriptName) (\(statusText))\(detailSuffix)"
            )
        )

        let shouldNotify: Bool = switch mode {
        case .silent: false
        case .failuresOnly: result.outcome.isError
        case .all: result.outcome != .stopped
        }
        if shouldNotify {
            let body: String = {
                if let out = result.outputSummary, !out.isEmpty {
                    return "\(statusText) · \(out)"
                }
                return statusText
            }()
            sendNotification(
                title: result.outcome.isError
                    ? loc.t("脚本执行失败：\(scriptName)", "Script Failed: \(scriptName)")
                    : loc.t("脚本执行完成：\(scriptName)", "Script Finished: \(scriptName)"),
                body: body,
                tone: result.outcome.isError ? "critical" : "success",
                dedupeKey: "run-\(scriptID)-\(result.outcome.rawValue)",
                cooldownSeconds: 30
            )
        }

        pushUpdates(now: finishedAt, target: "all")
    }

    // MARK: - Scheduler Evaluation & Timers

    private func evaluateSchedule(now: Date, pushIfUnchanged: Bool) {
        let (outcome, loc) = stateLock.withLock { () -> (TriggerTickOutcome, TriggerLocale) in
            guard !isShuttingDown else {
                return (TriggerTickOutcome(eventsToRun: [], missedEvents: [], slotKeysToMarkFired: [], intervalScriptIDsTriggered: [], nextWakeupSeconds: nil), locale)
            }
            let eval = TriggerScheduleEngine.evaluateTick(config: store.config, now: now, calendar: store.calendar)
            store.applyTickState(
                slotKeys: eval.slotKeysToMarkFired,
                intervalScriptIDs: eval.intervalScriptIDsTriggered,
                missedEvents: eval.missedEvents,
                now: now
            )
            return (eval, locale)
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
            if triggerScript(scriptID: event.scriptID, source: .scheduled, now: now) {
                triggeredAny = true
            }
        }

        armScheduleTimer(delaySeconds: outcome.nextWakeupSeconds)
        if pushIfUnchanged || triggeredAny || !outcome.missedEvents.isEmpty {
            pushUpdates(now: now, target: "all")
        } else {
            pushMenuBarIfChanged(now: now)
        }
    }

    private func rearmAndRespond(now: Date, requestID: Any?) {
        let nextWakeup: TimeInterval? = stateLock.withLock {
            let eval = TriggerScheduleEngine.evaluateTick(config: store.config, now: now, calendar: store.calendar)
            return eval.nextWakeupSeconds
        }
        armScheduleTimer(delaySeconds: nextWakeup)
        let pageDoc = buildCurrentPageDocument(now: now)
        sendResponse(id: requestID, result: pageDoc)
        pushUpdates(now: now, target: "all")
    }

    private func armScheduleTimer(delaySeconds: TimeInterval?) {
        guard enableTimers else { return }
        scheduleTimer?.cancel()
        scheduleTimer = nil
        guard !stateLock.withLock({ isShuttingDown }), let delaySeconds else { return }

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

    private func stopTimers() {
        scheduleTimer?.cancel()
        scheduleTimer = nil
        stopRunningPulseTimer()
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
                calendar: store.calendar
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
                calendar: store.calendar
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
