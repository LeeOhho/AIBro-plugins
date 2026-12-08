import Darwin
import Foundation

public protocol TelemetryCollecting: AnyObject, Sendable {
    var hasLiveDeltaSample: Bool { get }
    func collect(mode: TelemetryCollectionMode, processSort: String) -> MacSystemSnapshot
    func processSnapshotAge(now: Date) -> TimeInterval
    func sortCachedProcesses(sortBy: String, limit: Int) -> [ProcessSnapshot]
    func triggerSlowCacheRefresh()
}

public extension TelemetryCollecting {
    func triggerSlowCacheRefresh() {}
}

extension MacTelemetryCollector: TelemetryCollecting {}

private struct PersistedUIPrefs: Codable, Sendable {
    var processSort: String
}

/// Resident JSON-RPC 2.0 stdio server for `com.aibro.plugin.mac-monitor` (AI 环境 / AI Environment).
///
/// Key concurrency & efficiency guarantees:
/// - Stdin reader stays non-blocking so `plugin.shutdown` exits promptly without waiting on slow probes.
/// - Background timer uses tiered collection + adaptive idle backoff (3s active -> 9s idle) and diff-based
///   badge/invalidation pushes, plus scheduled background AI-app & CLI update checks respecting `updateCheckHours`.
/// - `page.render` and `popover.render` reuse a freshly pushed snapshot instead of double-collecting
///   right after `host.ui.invalidate`.
/// - Both one-click optimization and software/CLI updates execute asynchronously on isolated serial queues
///   so `page.action` always responds in <50ms (well within the 15s host RPC timeout).
public final class MacMonitorServer: @unchecked Sendable {
    public typealias LineWriter = @Sendable ([String: Any]) -> Void

    private let writeLock = NSLock()
    private let stateLock = NSLock()
    private let workQueue = DispatchQueue(label: "com.aibro.plugin.mac-monitor.work", qos: .utility)

    private let collector: any TelemetryCollecting
    private let optimizer: any SystemOptimizing
    private let updater: any EnvironmentUpdating
    private let displayPower: any DisplayPowerControlling
    private let customWriter: LineWriter?
    private let enableTimer: Bool

    private var options = MonitorOptions()
    private var locale: MonitorLocale = .zhHans
    private var hostVersion: String?
    private var hostCapabilities: Set<String> = []
    private var uiPrefsFileURL: URL?
    private var updatesExpanded = false
    private var latestSnapshot: MacSystemSnapshot
    private var latestSnapshotAt: Date = .distantPast
    private var lastUIRequestAt: Date = .distantPast
    private var currentTimerInterval: TimeInterval = 0
    private var lastBadgeSignature: String?
    private var lastDynamicStateSignature: String?
    private var timer: DispatchSourceTimer?
    private var isShuttingDown = false

    public init(
        collector: (any TelemetryCollecting)? = nil,
        optimizer: (any SystemOptimizing)? = nil,
        updater: (any EnvironmentUpdating)? = nil,
        displayPower: (any DisplayPowerControlling)? = nil,
        writer: LineWriter? = nil,
        enableTimer: Bool = true
    ) {
        let resolvedCollector = collector ?? MacTelemetryCollector()
        self.collector = resolvedCollector
        self.optimizer = optimizer ?? SystemOptimizationCoordinator()
        self.updater = updater ?? EnvironmentUpdateCoordinator()
        self.displayPower = displayPower ?? LiveDisplayPowerController()
        self.customWriter = writer
        self.enableTimer = enableTimer
        self.latestSnapshot = resolvedCollector.collect(mode: .fast, processSort: "cpu")
        self.latestSnapshotAt = self.latestSnapshot.timestamp
    }

    public func run() {
        while let line = readLine(strippingNewline: true) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty,
                  let data = trimmed.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                continue
            }

            // Handle shutdown immediately on the reader loop so exit never stalls behind a slow probe.
            if (obj["method"] as? String) == "plugin.shutdown" {
                beginShutdown()
                break
            }

            let box = UncheckedJSONBox(obj)
            workQueue.async { [weak self] in
                self?.handleMessage(box.value)
            }
        }
        beginShutdown()
    }

    /// Synchronous message entrypoint for unit tests and deterministic protocol checks.
    public func handleMessageSync(_ msg: [String: Any], now: Date = .now) {
        handleMessage(msg, now: now)
    }

    private func beginShutdown() {
        stateLock.withLock { isShuttingDown = true }
        optimizer.cancel()
        updater.cancel()
        displayPower.shutdown()
        stopTimer()
    }

    private func handleMessage(_ msg: [String: Any], now: Date = .now) {
        guard !stateLock.withLock({ isShuttingDown }) else { return }
        guard let method = msg["method"] as? String else { return }
        let reqID = msg["id"]
        let params = msg["params"] as? [String: Any] ?? [:]

        switch method {
        case "plugin.handshake":
            let incomingHostVersion = params["hostVersion"] as? String
            let incomingCaps = Set(params["hostCapabilities"] as? [String] ?? [])
            let incomingLocale = MonitorLocale(raw: params["locale"] as? String)
            let incomingDataDir = params["dataDirectory"] as? String
            optimizer.configureDataDirectory(incomingDataDir)
            updater.configureDataDirectory(incomingDataDir)
            displayPower.configureDataDirectory(incomingDataDir)

            let persistedPrefs = loadUIPrefs(dataDirectory: incomingDataDir)
            let rawOpts = params["options"] as? [String: Any]
            let explicitSort = (rawOpts?["processSort"] as? String).flatMap { $0 == "cpu" || $0 == "memory" ? $0 : nil }

            stateLock.withLock {
                hostVersion = incomingHostVersion
                hostCapabilities = incomingCaps
                locale = incomingLocale
                if let dir = incomingDataDir?.trimmingCharacters(in: .whitespacesAndNewlines), !dir.isEmpty {
                    uiPrefsFileURL = URL(fileURLWithPath: dir, isDirectory: true)
                        .appendingPathComponent("ui-prefs.json", isDirectory: false)
                }
                if let rawOpts {
                    options.apply(raw: rawOpts)
                }
                if explicitSort == nil, let saved = persistedPrefs?.processSort, saved == "cpu" || saved == "memory" {
                    options.processSort = saved
                }
            }
            let result: [String: Any] = [
                "protocolVersion": 1,
                "pluginID": MacMonitorPresenter.pluginID,
                "pluginVersion": MacMonitorPresenter.pluginVersion,
                "capabilities": ["companion", "ui.page", "ui.popover", "host.events"],
            ]
            sendResponse(id: reqID, result: result)
            let loc = currentLocale()
            let opts = currentOptions()
            let autoNote = opts.silentAutoUpdate
                ? loc.text("，静默更新已启用", ", silent updates on")
                : ""
            sendLog(
                level: "info",
                message: loc.text(
                    "AI 环境 v\(MacMonitorPresenter.pluginVersion) 已就绪（采样 \(Int(opts.refreshSeconds))s\(autoNote)）",
                    "AI Environment v\(MacMonitorPresenter.pluginVersion) ready (interval \(Int(opts.refreshSeconds))s\(autoNote))"
                )
            )
            refreshAndPush(now: now, forceProcesses: false, forceInvalidate: true)
            if enableTimer {
                // Warm-up push ~0.85s after startup for live CPU/network/disk deltas
                workQueue.asyncAfter(deadline: .now() + 0.85) { [weak self] in
                    self?.refreshAndPush(now: .now, forceProcesses: false, forceInvalidate: true)
                }
                // Deferred background AI-app & CLI update check 8s after startup, honoring `updateCheckHours`
                // so frequent restarts never re-hammer package registries or silently run unsolicited updates.
                workQueue.asyncAfter(deadline: .now() + 8.0) { [weak self] in
                    self?.runScheduledUpdateCheckIfDue(now: .now, forceInitialCheck: false)
                }
                ensureTimerCadence(interval: opts.refreshSeconds)
            }

        case "plugin.localeChanged":
            let incomingLocale = MonitorLocale(raw: params["locale"] as? String)
            stateLock.withLock {
                locale = incomingLocale
                lastBadgeSignature = nil
            }
            let snap = currentSnapshot()
            let opts = currentOptions()
            sendNotification(
                method: "host.menubar.push",
                params: MacMonitorPresenter.menuBarPayload(
                    snapshot: snap,
                    options: opts,
                    locale: incomingLocale,
                    optimization: optimizer.currentState(now: now),
                    updates: updater.currentState(now: now),
                    displayPower: displayPower.currentState(now: now),
                    now: now
                )
            )
            sendNotification(method: "host.ui.invalidate", params: ["target": "all"])

        case "plugin.optionsChanged":
            stateLock.withLock { options.apply(raw: params) }
            let opts = currentOptions()
            let loc = currentLocale()
            sendLog(
                level: "info",
                message: loc.text(
                    "配置已更新：静默更新=\(opts.silentAutoUpdate ? "开" : "关")，菜单栏=\(opts.menuBarMetric)，采样=\(Int(opts.refreshSeconds))s",
                    "Options updated: autoUpdate=\(opts.silentAutoUpdate), menuBar=\(opts.menuBarMetric), interval=\(Int(opts.refreshSeconds))s"
                )
            )
            if enableTimer {
                ensureTimerCadence(interval: opts.refreshSeconds)
            }
            refreshAndPush(now: now, forceProcesses: false, forceInvalidate: true)

        case "menubar.render":
            let snap = currentSnapshot()
            let opts = currentOptions()
            let loc = currentLocale()
            sendResponse(
                id: reqID,
                result: MacMonitorPresenter.menuBarPayload(
                    snapshot: snap,
                    options: opts,
                    locale: loc,
                    optimization: optimizer.currentState(now: now),
                    updates: updater.currentState(now: now),
                    displayPower: displayPower.currentState(now: now),
                    now: now
                )
            )

        case "popover.render":
            let opts = currentOptions()
            let loc = currentLocale()
            let snap = snapshotForUIRequest(now: now, options: opts)
            if enableTimer {
                ensureTimerCadence(interval: opts.refreshSeconds)
            }
            sendResponse(
                id: reqID,
                result: MacMonitorPresenter.popoverDocument(
                    snapshot: snap,
                    options: opts,
                    locale: loc,
                    optimization: optimizer.currentState(now: now),
                    updates: updater.currentState(now: now),
                    displayPower: displayPower.currentState(now: now),
                    now: now
                )
            )

        case "page.render":
            let opts = currentOptions()
            let loc = currentLocale()
            let forceRefresh = (params["forceRefresh"] as? Bool) == true
            if forceRefresh {
                collector.triggerSlowCacheRefresh()
            }
            let snap = snapshotForUIRequest(now: now, options: opts, forceRefresh: forceRefresh)
            if enableTimer {
                ensureTimerCadence(interval: opts.refreshSeconds)
            }
            sendResponse(
                id: reqID,
                result: MacMonitorPresenter.pageDocument(
                    snapshot: snap,
                    options: opts,
                    supportsBarsBlock: currentSupportsBarsBlock(),
                    locale: loc,
                    optimization: optimizer.currentState(now: now),
                    updates: updater.currentState(now: now),
                    displayPower: displayPower.currentState(now: now),
                    updatesExpanded: currentUpdatesExpanded(),
                    now: now
                )
            )

        case "page.action":
            handlePageAction(reqID: reqID, params: params, now: now)

        case "plugin.shutdown":
            beginShutdown()

        default:
            if let reqID {
                sendError(id: reqID, code: -32601, message: "Unsupported method: \(method)")
            }
        }
    }

    private func handlePageAction(reqID: Any?, params: [String: Any], now: Date) {
        let actionID = params["actionId"] as? String ?? ""
        let loc = currentLocale()
        stateLock.withLock { lastUIRequestAt = now }
        if enableTimer {
            ensureTimerCadence(interval: currentOptions().refreshSeconds)
        }

        switch actionID {
        case "toggle-keep-awake":
            let result = displayPower.toggleKeepAwake(now: now)
            let snap = currentSnapshot()
            displayPower.evaluateSafetyGuards(power: snap.power, thermal: snap.cpu.thermalState, now: now)
            sendLog(level: result.success ? "info" : "warning", message: result.localizedMessage(loc))
            replyCurrentPageAndInvalidatePopover(reqID: reqID, now: now)

        case "toggle-external-display":
            let result = displayPower.toggleOrSleepExternalDisplay(now: now)
            sendLog(level: result.success ? "info" : "warning", message: result.localizedMessage(loc))
            replyCurrentPageAndInvalidatePopover(reqID: reqID, now: now)
            // Schedule a follow-up UI invalidation once WindowServer finishes reconfiguring display topology.
            if enableTimer && (result.mode == "external_disabled" || result.mode == "external_enabled") {
                workQueue.asyncAfter(deadline: .now() + 0.8) { [weak self] in
                    guard let self, !self.stateLock.withLock({ self.isShuttingDown }) else { return }
                    self.pushUpdateUIState(now: .now)
                }
            }

        case "toggle-updates-expand":
            stateLock.withLock { updatesExpanded.toggle() }
            replyCurrentPageAndInvalidatePopover(reqID: reqID, now: now)

        case "check-updates":
            let started = updater.triggerCheck(
                now: now,
                silentAutoUpdateAfterCheck: false,
                onStateChange: { [weak self] _ in
                    self?.pushUpdateUIState(now: .now)
                },
                onSilentCompleted: { _ in }
            )
            if started {
                sendLog(
                    level: "info",
                    message: loc.text("开始检查已安装 AI 软件与本机 CLI 更新", "Checking installed AI apps & local CLI updates")
                )
            }
            replyCurrentPageAndInvalidatePopover(reqID: reqID, now: now)

        case "update-all":
            let started = updater.triggerUpdateAll(
                now: now,
                silent: false,
                onStateChange: { [weak self] _ in
                    self?.pushUpdateUIState(now: .now)
                },
                onCompleted: { [weak self] summary in
                    self?.handleUpdateCompleted(summary: summary)
                }
            )
            if started {
                sendLog(
                    level: "info",
                    message: loc.text("开始一键更新待升级的 AI 软件与 CLI", "Started one-click update for AI apps & CLIs")
                )
            }
            replyCurrentPageAndInvalidatePopover(reqID: reqID, now: now)

        case "update-item":
            let itemID = (params["payload"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !itemID.isEmpty {
                let started = updater.triggerUpdateItem(
                    itemID: itemID,
                    now: now,
                    onStateChange: { [weak self] _ in
                        self?.pushUpdateUIState(now: .now)
                    },
                    onCompleted: { [weak self] summary in
                        self?.handleUpdateCompleted(summary: summary)
                    }
                )
                if started {
                    sendLog(
                        level: "info",
                        message: loc.text("开始更新单项：\(itemID)", "Started single-item update: \(itemID)")
                    )
                }
            }
            replyCurrentPageAndInvalidatePopover(reqID: reqID, now: now)

        case "update-dismiss":
            updater.dismissBanner()
            replyCurrentPageAndInvalidatePopover(reqID: reqID, now: now)

        case "optimize-now":
            let outcome = optimizer.startIfEligible(
                now: now,
                locale: loc,
                onStateChange: { [weak self] optState in
                    guard let self, !self.stateLock.withLock({ self.isShuttingDown }) else { return }
                    let snap = self.currentSnapshot()
                    let opts = self.currentOptions()
                    let currentLoc = self.currentLocale()
                    self.sendNotification(
                        method: "host.menubar.push",
                        params: MacMonitorPresenter.menuBarPayload(
                            snapshot: snap,
                            options: opts,
                            locale: currentLoc,
                            optimization: optState,
                            updates: self.updater.currentState(now: .now),
                            displayPower: self.displayPower.currentState(now: .now),
                            now: .now
                        )
                    )
                    self.sendNotification(method: "host.ui.invalidate", params: ["target": "all"])
                },
                onCompleted: { [weak self] summary in
                    guard let self, !self.stateLock.withLock({ self.isShuttingDown }) else { return }
                    let currentLoc = self.currentLocale()
                    let freed = summary.reclaimedBytes >= 1024
                        ? currentLoc.text(
                            "，释放磁盘 \(MacMonitorPresenter.formatBytes(summary.reclaimedBytes))",
                            ", freed \(MacMonitorPresenter.formatBytes(summary.reclaimedBytes))"
                        )
                        : ""
                    self.sendLog(
                        level: "info",
                        message: currentLoc.text(
                            String(format: "一键优化完成：%d/%d 项%@（%.1fs，累计 %d 次）", summary.succeededSteps, summary.totalSteps, freed, summary.durationSeconds, summary.totalRuns),
                            String(format: "One-click optimization done: %d/%d tasks%@ (%.1fs, %d runs)", summary.succeededSteps, summary.totalSteps, freed, summary.durationSeconds, summary.totalRuns)
                        )
                    )
                    self.workQueue.async { [weak self] in
                        self?.refreshAndPush(now: .now, forceProcesses: false, forceInvalidate: true)
                    }
                    if self.enableTimer {
                        self.workQueue.asyncAfter(deadline: .now() + 3.2) { [weak self] in
                            guard let self, !self.stateLock.withLock({ self.isShuttingDown }) else { return }
                            self.refreshAndPush(now: .now, forceProcesses: false, forceInvalidate: true)
                        }
                        self.workQueue.asyncAfter(deadline: .now() + 10.3) { [weak self] in
                            guard let self, !self.stateLock.withLock({ self.isShuttingDown }) else { return }
                            self.sendNotification(method: "host.ui.invalidate", params: ["target": "popover"])
                        }
                        self.workQueue.asyncAfter(deadline: .now() + 25.3) { [weak self] in
                            guard let self, !self.stateLock.withLock({ self.isShuttingDown }) else { return }
                            self.sendNotification(method: "host.ui.invalidate", params: ["target": "page"])
                        }
                    }
                }
            )

            switch outcome {
            case .started:
                sendLog(
                    level: "info",
                    message: loc.text("已启动免密一键优化（深度缓存瘦身 + 系统维护）", "Started passwordless one-click optimization")
                )
            case .alreadyRunning:
                break
            case let .coolingDown(remaining):
                sendLog(
                    level: "debug",
                    message: loc.text("刚刚已完成优化（\(remaining)s 冷却中）", "Optimization recently finished (\(remaining)s cooldown)")
                )
            }
            replyCurrentPageAndInvalidatePopover(reqID: reqID, now: now)

        case "optimize-dismiss":
            optimizer.dismissBanner()
            replyCurrentPageAndInvalidatePopover(reqID: reqID, now: now)

        default:
            if actionID == "toggle-sort" {
                let updatedSort: String = stateLock.withLock {
                    options.processSort = options.processSort == "memory" ? "cpu" : "memory"
                    return options.processSort
                }
                persistUIPrefs(processSort: updatedSort)
            }
            let opts = currentOptions()
            let snap: MacSystemSnapshot
            if collector.processSnapshotAge(now: now) < 5.0 {
                let existing = currentSnapshot()
                let resorted = collector.sortCachedProcesses(sortBy: opts.processSort, limit: 8)
                snap = MacSystemSnapshot(
                    timestamp: existing.timestamp,
                    hardware: existing.hardware,
                    cpu: existing.cpu,
                    memory: existing.memory,
                    gpu: existing.gpu,
                    network: existing.network,
                    diskIO: existing.diskIO,
                    disks: existing.disks,
                    power: existing.power,
                    sensors: existing.sensors,
                    bluetoothDevices: existing.bluetoothDevices,
                    topProcesses: resorted,
                    processCollectedAt: existing.processCollectedAt,
                    processAlerts: existing.processAlerts,
                    zombieCount: existing.zombieCount,
                    zombieParents: existing.zombieParents,
                    history: existing.history
                )
                stateLock.withLock {
                    latestSnapshot = snap
                    latestSnapshotAt = now
                }
            } else {
                snap = collector.collect(mode: .withProcesses, processSort: opts.processSort)
                stateLock.withLock {
                    latestSnapshot = snap
                    latestSnapshotAt = now
                }
            }
            replyCurrentPageAndInvalidatePopover(reqID: reqID, now: now)
        }
    }

    private func replyCurrentPageAndInvalidatePopover(reqID: Any?, now: Date) {
        let opts = currentOptions()
        let snap = currentSnapshot()
        let loc = currentLocale()
        let optState = optimizer.currentState(now: now)
        let updState = updater.currentState(now: now)
        let dispState = displayPower.currentState(now: now)
        sendResponse(
            id: reqID,
            result: MacMonitorPresenter.pageDocument(
                snapshot: snap,
                options: opts,
                supportsBarsBlock: currentSupportsBarsBlock(),
                locale: loc,
                optimization: optState,
                updates: updState,
                displayPower: dispState,
                updatesExpanded: currentUpdatesExpanded(),
                now: now
            )
        )
        sendNotification(
            method: "host.menubar.push",
            params: MacMonitorPresenter.menuBarPayload(
                snapshot: snap,
                options: opts,
                locale: loc,
                optimization: optState,
                updates: updState,
                displayPower: dispState,
                now: now
            )
        )
        sendNotification(method: "host.ui.invalidate", params: ["target": "popover"])
    }

    private func pushUpdateUIState(now: Date) {
        guard !stateLock.withLock({ isShuttingDown }) else { return }
        let snap = currentSnapshot()
        let opts = currentOptions()
        let loc = currentLocale()
        let optState = optimizer.currentState(now: now)
        let updState = updater.currentState(now: now)
        let dispState = displayPower.currentState(now: now)
        sendNotification(
            method: "host.menubar.push",
            params: MacMonitorPresenter.menuBarPayload(
                snapshot: snap,
                options: opts,
                locale: loc,
                optimization: optState,
                updates: updState,
                displayPower: dispState,
                now: now
            )
        )
        sendNotification(method: "host.ui.invalidate", params: ["target": "all"])
        pushBadgeIfNeeded(snapshot: snap, options: opts, locale: loc, updates: updState)
    }

    private func handleUpdateCompleted(summary: EnvironmentUpdateSummary) {
        guard !stateLock.withLock({ isShuttingDown }) else { return }
        let loc = currentLocale()
        let names = summary.updatedNames.prefix(4).joined(separator: ", ")
        let modeText = summary.wasSilent ? loc.text("静默更新", "Silent update") : loc.text("一键更新", "One-click update")
        sendLog(
            level: "info",
            message: loc.text(
                "\(modeText)完成：成功 \(summary.updatedCount) 项，跳过 \(summary.deferredCount) 项，失败 \(summary.failedCount) 项\(names.isEmpty ? "" : "（\(names)）")",
                "\(modeText) done: \(summary.updatedCount) updated, \(summary.deferredCount) deferred, \(summary.failedCount) failed\(names.isEmpty ? "" : " (\(names))")"
            )
        )

        if summary.wasSilent && summary.updatedCount > 0 {
            let preview = summary.updatedNames.prefix(3).joined(separator: loc.text("、", ", "))
            sendNotification(method: "host.notify", params: [
                "title": loc.text("AI 环境已静默更新 \(summary.updatedCount) 项", "AI Environment Updated \(summary.updatedCount) Items"),
                "body": loc.text("已完成更新：\(preview)", "Updated: \(preview)"),
                "tone": "success",
                "dedupeKey": "ai-env-silent-update-\(summary.updatedNames.sorted().joined(separator: ","))",
                "cooldownSeconds": 1800,
            ])
        }

        if updater.currentState(now: .now).pendingUpdateCount == 0 {
            stateLock.withLock { updatesExpanded = false }
        }
        pushUpdateUIState(now: .now)

        if enableTimer && !summary.wasSilent {
            workQueue.asyncAfter(deadline: .now() + 3.2) { [weak self] in
                guard let self, !self.stateLock.withLock({ self.isShuttingDown }) else { return }
                self.refreshAndPush(now: .now, forceProcesses: false, forceInvalidate: true)
            }
            workQueue.asyncAfter(deadline: .now() + 10.3) { [weak self] in
                guard let self, !self.stateLock.withLock({ self.isShuttingDown }) else { return }
                self.sendNotification(method: "host.ui.invalidate", params: ["target": "popover"])
            }
            workQueue.asyncAfter(deadline: .now() + 25.3) { [weak self] in
                guard let self, !self.stateLock.withLock({ self.isShuttingDown }) else { return }
                self.sendNotification(method: "host.ui.invalidate", params: ["target": "page"])
            }
        }
    }

    private func runScheduledUpdateCheckIfDue(now: Date, forceInitialCheck: Bool = false) {
        guard !stateLock.withLock({ isShuttingDown }) else { return }
        let opts = currentOptions()
        let isDue = forceInitialCheck || updater.shouldRunScheduledCheck(now: now, intervalHours: opts.updateCheckHours)
        guard isDue else { return }

        _ = updater.triggerCheck(
            now: now,
            silentAutoUpdateAfterCheck: opts.silentAutoUpdate,
            onStateChange: { [weak self] _ in
                self?.pushUpdateUIState(now: .now)
            },
            onSilentCompleted: { [weak self] summary in
                self?.handleUpdateCompleted(summary: summary)
            }
        )
    }

    /// Serves a fresh cached snapshot to `page.render` / `popover.render` without duplicating collection
    /// immediately after a timer push (`host.ui.invalidate`), unless `forceRefresh` is requested explicitly.
    private func snapshotForUIRequest(
        now: Date,
        options: MonitorOptions,
        forceRefresh: Bool = false
    ) -> MacSystemSnapshot {
        let (cached, cachedAt) = stateLock.withLock { () -> (MacSystemSnapshot, Date) in
            lastUIRequestAt = now
            return (latestSnapshot, latestSnapshotAt)
        }

        let snapshotAge = now.timeIntervalSince(cachedAt)
        let processAge = collector.processSnapshotAge(now: now)
        let freshWindow = min(2.0, max(1.0, options.refreshSeconds * 0.7))
        let processFreshWindow = max(6.0, options.refreshSeconds * 2.0)

        if !forceRefresh && snapshotAge <= freshWindow && processAge <= processFreshWindow && collector.hasLiveDeltaSample {
            return cached
        }

        let mode: TelemetryCollectionMode = (forceRefresh || processAge >= 3.0) ? .withProcesses : .fast
        let fresh = collector.collect(mode: mode, processSort: options.processSort)
        stateLock.withLock {
            latestSnapshot = fresh
            latestSnapshotAt = now
        }
        return fresh
    }

    private func ensureTimerCadence(interval: TimeInterval) {
        let normalized = max(1.5, interval)
        let alreadyScheduled = stateLock.withLock {
            timer != nil && abs(currentTimerInterval - normalized) < 0.05
        }
        guard !alreadyScheduled else { return }

        stopTimer()
        let source = DispatchSource.makeTimerSource(queue: workQueue)
        source.schedule(deadline: .now() + normalized, repeating: normalized, leeway: .milliseconds(250))
        source.setEventHandler { [weak self] in
            let now = Date.now
            self?.refreshAndPush(now: now, forceProcesses: false)
            self?.runScheduledUpdateCheckIfDue(now: now)
        }
        stateLock.withLock {
            timer = source
            currentTimerInterval = normalized
        }
        source.resume()
    }

    private func stopTimer() {
        let existing = stateLock.withLock { () -> DispatchSourceTimer? in
            let t = timer
            timer = nil
            currentTimerInterval = 0
            return t
        }
        existing?.cancel()
    }

    public func refreshAndPush(now: Date = .now, forceProcesses: Bool = false, forceInvalidate: Bool = false) {
        guard !stateLock.withLock({ isShuttingDown }) else { return }
        let (opts, lastUI, loc) = stateLock.withLock { (options, lastUIRequestAt, locale) }

        let uiAge = now.timeIntervalSince(lastUI)
        let uiActive = uiAge <= max(15.0, opts.refreshSeconds * 4.0)
        let uiRecentlyViewed = uiAge <= 45.0
        let procAge = collector.processSnapshotAge(now: now)

        let mode: TelemetryCollectionMode
        if forceProcesses {
            mode = .withProcesses
        } else if uiActive {
            mode = procAge >= max(3.0, opts.refreshSeconds * 0.9) ? .withProcesses : .fast
        } else if opts.runawayProcessAlert {
            mode = procAge >= 10.0 ? .withProcesses : .fast
        } else {
            mode = .fast
        }

        let snap = collector.collect(mode: mode, processSort: opts.processSort)
        stateLock.withLock {
            latestSnapshot = snap
            latestSnapshotAt = now
        }

        displayPower.evaluateSafetyGuards(power: snap.power, thermal: snap.cpu.thermalState, now: now)

        let optState = optimizer.currentState(now: now)
        let updState = updater.currentState(now: now)
        let dispState = displayPower.currentState(now: now)
        let primaryAlert = MacMonitorPresenter.evaluatePrimaryAlert(snapshot: snap, options: opts, locale: loc)

        // Adaptive background throttling: slow timer cadence when UI is idle and no task is running.
        if enableTimer {
            let busy = optState.isRunning || updState.isBusy
            let targetInterval = (!uiRecentlyViewed && !busy)
                ? max(9.0, opts.refreshSeconds * 3.0)
                : opts.refreshSeconds
            ensureTimerCadence(interval: targetInterval)
        }

        sendNotification(
            method: "host.menubar.push",
            params: MacMonitorPresenter.menuBarPayload(
                snapshot: snap,
                options: opts,
                locale: loc,
                optimization: optState,
                updates: updState,
                displayPower: dispState,
                now: now
            )
        )

        let stateSig = "\(primaryAlert?.id ?? "none")|\(updState.pendingUpdateCount)|\(optState.isRunning)|\(dispState.keepAwakeEnabled)|\(dispState.disabledExternalDisplayCount)"
        let stateChanged: Bool = stateLock.withLock {
            let changed = lastDynamicStateSignature != stateSig
            lastDynamicStateSignature = stateSig
            return changed
        }
        if forceInvalidate || uiRecentlyViewed || optState.isRunning || updState.isBusy || stateChanged {
            sendNotification(method: "host.ui.invalidate", params: ["target": "all"])
        }

        if let alert = primaryAlert {
            sendNotification(method: "host.notify", params: [
                "title": alert.title,
                "body": alert.message,
                "tone": alert.tone,
                "dedupeKey": alert.dedupeKey,
                "cooldownSeconds": alert.cooldownSeconds,
            ])
        }
        pushBadgeIfNeeded(snapshot: snap, options: opts, locale: loc, updates: updState)
    }

    private func pushBadgeIfNeeded(
        snapshot: MacSystemSnapshot,
        options: MonitorOptions,
        locale: MonitorLocale,
        updates: EnvironmentUpdateUIState
    ) {
        let signature: String
        let payload: [String: Any]
        if let alert = MacMonitorPresenter.evaluatePrimaryAlert(snapshot: snapshot, options: options, locale: locale) {
            signature = "alert:\(alert.badgeText):\(alert.tone)"
            payload = [
                "text": alert.badgeText,
                "tone": alert.tone,
                "ttlSeconds": 300,
            ]
        } else if updates.pendingUpdateCount > 0 {
            signature = "upd:\(updates.pendingUpdateCount)"
            payload = [
                "count": updates.pendingUpdateCount,
                "tone": "accent",
                "ttlSeconds": 3600,
            ]
        } else {
            signature = "clear"
            payload = [:]
        }

        let shouldSend: Bool = stateLock.withLock {
            if lastBadgeSignature == signature { return false }
            lastBadgeSignature = signature
            return true
        }
        if shouldSend {
            sendNotification(method: "host.badge", params: payload)
        }
    }

    private func loadUIPrefs(dataDirectory: String?) -> PersistedUIPrefs? {
        guard let dir = dataDirectory?.trimmingCharacters(in: .whitespacesAndNewlines), !dir.isEmpty else {
            return nil
        }
        let url = URL(fileURLWithPath: dir, isDirectory: true).appendingPathComponent("ui-prefs.json", isDirectory: false)
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(PersistedUIPrefs.self, from: data)
    }

    private func persistUIPrefs(processSort: String) {
        guard let url = stateLock.withLock({ uiPrefsFileURL }) else { return }
        let record = PersistedUIPrefs(processSort: processSort)
        if let data = try? JSONEncoder().encode(record) {
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: url, options: .atomic)
        }
    }

    private func currentOptions() -> MonitorOptions {
        stateLock.withLock { options }
    }

    private func currentLocale() -> MonitorLocale {
        stateLock.withLock { locale }
    }

    private func currentUpdatesExpanded() -> Bool {
        stateLock.withLock { updatesExpanded }
    }

    private func currentSupportsBarsBlock() -> Bool {
        let (caps, ver) = stateLock.withLock { (hostCapabilities, hostVersion) }
        if !caps.isEmpty {
            return caps.contains("ui.bars")
        }
        return TelemetryAlgorithms.hostSupportsBarsBlock(hostVersion: ver)
    }

    private func currentSnapshot() -> MacSystemSnapshot {
        stateLock.withLock { latestSnapshot }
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
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: []) else { return }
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
