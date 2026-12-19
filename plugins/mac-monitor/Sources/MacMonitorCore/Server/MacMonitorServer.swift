import Darwin
import Foundation

public protocol TelemetryCollecting: AnyObject, Sendable {
    var hasLiveDeltaSample: Bool { get }
    func collect(mode: TelemetryCollectionMode, processSort: String) -> MacSystemSnapshot
    func collect(mode: TelemetryCollectionMode, processSort: String, context: TelemetryCollectionContext) -> MacSystemSnapshot
    func processSnapshotAge(now: Date) -> TimeInterval
    func sortCachedProcesses(sortBy: String, limit: Int) -> [ProcessSnapshot]
    func triggerSlowCacheRefresh()
    func triggerProcessRefreshAsync(minAgeSeconds: TimeInterval, onCompleted: @escaping @Sendable () -> Void)
    func isDisplayAsleep() -> Bool
}

public extension TelemetryCollecting {
    func collect(mode: TelemetryCollectionMode, processSort: String, context: TelemetryCollectionContext) -> MacSystemSnapshot {
        collect(mode: mode, processSort: processSort)
    }
    func triggerSlowCacheRefresh() {}
    func triggerProcessRefreshAsync(minAgeSeconds: TimeInterval, onCompleted: @escaping @Sendable () -> Void) {}
    func isDisplayAsleep() -> Bool { false }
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
    private let aiStorage: any AIStorageGoverning
    private let unloadModels: @Sendable ([String]) -> (unloadedCount:Int,failedNames:[String])
    private let autopilot: any AutopilotCoordinating
    private let customWriter: LineWriter?
    private let enableTimer: Bool
    private let coalesceInvalidates: Bool
    private let minUIInvalidateSpacing: TimeInterval

    private var options = MonitorOptions()
    private var userPinnedProcessSort = false
    private var consecutiveHighMemoryTicks = 0
    private var locale: MonitorLocale = .zhHans
    private var hostVersion: String?
    private var hostCapabilities: Set<String> = []
    private var uiPrefsFileURL: URL?
    private var mainEnvironmentPage = EnvironmentPage.system
    private var popoverEnvironmentPage = EnvironmentPage.system
    private var updatesExpanded = false
    private var aiStorageExpanded = false
    private var isUnloadingOllamaModels = false
    private var failedModelUnload: String?
    private var isReclaimingOrphanMCPs = false
    private var latestSnapshot: MacSystemSnapshot
    private var latestSnapshotAt: Date = .distantPast
    private var lastPageRenderAt: Date = .distantPast
    private var lastPopoverRenderAt: Date = .distantPast
    private var currentTimerInterval: TimeInterval = 0
    private var lastBadgeSignature: String?
    private var lastDynamicStateSignature: String?
    private var lastMenuBarSignature: String?
    private var lastUIInvalidateAt: Date = .distantPast
    private var suppressPageInvalidateUntil: Date = .distantPast
    private var pendingUIInvalidateTarget: String?
    private var pendingUIInvalidateFireAt: Date?
    private var pendingUIInvalidateWorkItem: DispatchWorkItem?
    private var requestSequence: Int = 0
    private var lastScheduledUpdateCheckSeconds: Int?
    private var pendingScheduleListRequestID: String?
    private var timer: DispatchSourceTimer?
    private var optimizationUIWorkItems: [DispatchWorkItem] = []
    private var isShuttingDown = false

    public init(
        collector: (any TelemetryCollecting)? = nil,
        optimizer: (any SystemOptimizing)? = nil,
        updater: (any EnvironmentUpdating)? = nil,
        displayPower: (any DisplayPowerControlling)? = nil,
        aiStorage: (any AIStorageGoverning)? = nil,
        unloadModels: @escaping @Sendable ([String]) -> (unloadedCount:Int,failedNames:[String]) = { ProcessAndMCPAnalyzer.unloadOllamaModels(modelNames:$0) },
        autopilot: (any AutopilotCoordinating)? = nil,
        writer: LineWriter? = nil,
        enableTimer: Bool = true,
        coalesceInvalidates: Bool? = nil,
        minUIInvalidateSpacing: TimeInterval = 0.70
    ) {
        let resolvedCollector = collector ?? MacTelemetryCollector()
        self.collector = resolvedCollector
        self.optimizer = optimizer ?? SystemOptimizationCoordinator()
        self.updater = updater ?? EnvironmentUpdateCoordinator()
        self.displayPower = displayPower ?? LiveDisplayPowerController()
        self.unloadModels = unloadModels
        self.aiStorage = aiStorage ?? AIStorageGovernanceCoordinator(buildCachesOnly:true)
        self.autopilot = autopilot ?? AutopilotCoordinator()
        self.customWriter = writer
        self.enableTimer = enableTimer
        self.coalesceInvalidates = coalesceInvalidates ?? enableTimer
        self.minUIInvalidateSpacing = max(0.05, minUIInvalidateSpacing)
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
        let (items, pendingInv) = stateLock.withLock { () -> ([DispatchWorkItem], DispatchWorkItem?) in
            isShuttingDown = true
            let pending = optimizationUIWorkItems
            optimizationUIWorkItems.removeAll()
            let inv = pendingUIInvalidateWorkItem
            pendingUIInvalidateWorkItem = nil
            pendingUIInvalidateTarget = nil
            pendingUIInvalidateFireAt = nil
            return (pending, inv)
        }
        for item in items { item.cancel() }
        pendingInv?.cancel()
        optimizer.cancel()
        updater.cancel()
        aiStorage.cancel()
        autopilot.cancel()
        displayPower.shutdown()
        stopTimer()
    }

    private func replaceOptimizationUIWorkItems(_ newItems: [DispatchWorkItem]) {
        let oldItems = stateLock.withLock { () -> [DispatchWorkItem] in
            let previous = optimizationUIWorkItems
            optimizationUIWorkItems = isShuttingDown ? [] : newItems
            return previous
        }
        for item in oldItems { item.cancel() }
        if stateLock.withLock({ isShuttingDown }) {
            for item in newItems { item.cancel() }
        }
    }

    private func handleMessage(_ msg: [String: Any], now: Date = .now) {
        guard !stateLock.withLock({ isShuttingDown }) else { return }
        guard let method = msg["method"] as? String else {
            if let respID = msg["id"] as? String, let result = msg["result"] as? [String: Any] {
                handleHostResponse(id: respID, result: result, now: now)
            }
            return
        }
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
            aiStorage.configureDataDirectory(incomingDataDir)
            autopilot.configureDataDirectory(incomingDataDir)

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
                if explicitSort != nil {
                    userPinnedProcessSort = true
                } else if let saved = persistedPrefs?.processSort, saved == "cpu" || saved == "memory" {
                    options.processSort = saved
                    userPinnedProcessSort = true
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
            if currentSupportsHostSchedule() {
                if incomingCaps.contains("ui.activityState") {
                    // Host v2.7.1+: inspect `host.schedule.list` first so we preserve existing `lastFiredAt`
                    // and honor `missedSlots` after sleep/restart instead of blindly resetting schedules.
                    queryHostSchedulesForMissedSlots(options: opts)
                } else {
                    registerHostSchedules(options: opts)
                }
            }
            if enableTimer {
                // Warm process table asynchronously right after handshake so first popover/page render is < 10ms.
                // Coalesce startup invalidation with the +0.85s live-delta warm-up push instead of bursting twice.
                collector.triggerProcessRefreshAsync(minAgeSeconds: 0) { [weak self] in
                    guard let self, !self.stateLock.withLock({ self.isShuttingDown }) else { return }
                    self.workQueue.async { [weak self] in
                        guard let self, !self.stateLock.withLock({ self.isShuttingDown }) else { return }
                        let curOpts = self.currentOptions()
                        let nowAfter = Date.now
                        let refreshed = self.collector.collect(
                            mode: .fast,
                            processSort: curOpts.processSort,
                            context: TelemetryCollectionContext(isUIActive: true, menuBarMetric: curOpts.menuBarMetric)
                        )
                        self.stateLock.withLock {
                            self.latestSnapshot = refreshed
                            self.latestSnapshotAt = nowAfter
                        }
                        if self.collector.hasLiveDeltaSample {
                            self.refreshAndPush(now: nowAfter, forceProcesses: false, forceInvalidate: false)
                        }
                    }
                }
                // Single unified warm-up push ~0.85s after startup once live CPU/network/disk deltas + processes are ready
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
                lastMenuBarSignature = nil
            }
            let snap = currentSnapshot()
            let opts = currentOptions()
            pushMenuBarIfChanged(
                snapshot: snap,
                options: opts,
                locale: incomingLocale,
                optimization: optimizer.currentState(now: now),
                updates: updater.currentState(now: now),
                displayPower: displayPower.currentState(now: now),
                now: now,
                force: true
            )
            requestUIInvalidate(target: "all", minSpacing: 0.10, bypassSuppression: true)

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
            if currentSupportsHostSchedule() {
                syncUpdateCheckScheduleIfChanged(options: opts)
            }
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
            let popPage = stateLock.withLock { popoverEnvironmentPage }
            if enableTimer && popPage == .storage {
                aiStorage.refreshIfNeeded(now: now, force: false) { [weak self] state in
                    guard let self, !state.isScanning, !self.stateLock.withLock({ self.isShuttingDown }) else { return }
                    self.requestUIInvalidate(target: "all")
                }
            }
            let snap = snapshotForUIRequest(target: "popover", now: now, options: opts)
            if enableTimer {
                ensureTimerCadence(interval: opts.refreshSeconds)
            }
            let dispStateForPopover = displayPower.currentState(now: now)
            let (popUnloadingOllama, popReclaimingMCP) = stateLock.withLock {
                (isUnloadingOllamaModels, isReclaimingOrphanMCPs)
            }
            sendResponse(
                id: reqID,
                result: MacMonitorPresenter.popoverDocument(
                    snapshot: snap,
                    options: opts,
                    locale: loc,
                    optimization: optimizer.currentState(now: now),
                    updates: updater.currentState(now: now),
                    displayPower: dispStateForPopover,
                    hostCapabilities: currentHostUICapabilities(),
                    environmentPage: popPage,
                    aiStorage: aiStorage.currentState(now: now),
                    autopilot: autopilot.currentState(smartKeepAwakeActive: dispStateForPopover.autoKeepAwakeActive),
                    isUnloadingOllamaModels: popUnloadingOllama,
                    failedModelUnload: stateLock.withLock { failedModelUnload },
                    isReclaimingOrphanMCPs: popReclaimingMCP,
                    plan: visiblePlan(for: popPage, now: now),
                    now: now
                )
            )

        case "page.render":
            let opts = currentOptions()
            let loc = currentLocale()
            let forceRefresh = (params["forceRefresh"] as? Bool) == true
            if forceRefresh {
                collector.triggerSlowCacheRefresh()
                displayPower.invalidateTopologyCache()
            }
            if enableTimer && stateLock.withLock({ mainEnvironmentPage == .storage }) {
                aiStorage.refreshIfNeeded(now: now, force: forceRefresh) { [weak self] state in
                    guard let self, !state.isScanning, !self.stateLock.withLock({ self.isShuttingDown }) else { return }
                    self.requestUIInvalidate(target: "all")
                }
            }
            let snap = snapshotForUIRequest(target: "page", now: now, options: opts, forceRefresh: forceRefresh)
            if enableTimer {
                ensureTimerCadence(interval: opts.refreshSeconds)
            }
            let dispStateForPage = displayPower.currentState(now: now)
            let (unloadingOllama, reclaimingMCP, mainPage) = stateLock.withLock {
                (isUnloadingOllamaModels, isReclaimingOrphanMCPs, mainEnvironmentPage)
            }
            sendResponse(
                id: reqID,
                result: MacMonitorPresenter.pageDocument(
                    snapshot: snap,
                    options: opts,
                    hostCapabilities: currentHostUICapabilities(),
                    locale: loc,
                    optimization: optimizer.currentState(now: now),
                    updates: updater.currentState(now: now),
                    displayPower: dispStateForPage,
                    aiStorage: aiStorage.currentState(now: now),
                    autopilot: autopilot.currentState(smartKeepAwakeActive: dispStateForPage.autoKeepAwakeActive),
                    updatesExpanded: currentUpdatesExpanded(),
                    aiStorageExpanded: currentAIStorageExpanded(),
                    isUnloadingOllamaModels: unloadingOllama,
                    failedModelUnload: stateLock.withLock { failedModelUnload },
                    isReclaimingOrphanMCPs: reclaimingMCP,
                    environmentPage: mainPage,
                    plan: visiblePlan(for: mainPage, now: now),
                    now: now
                )
            )

        case "page.action":
            guard reqID != nil else { return }
            handlePageAction(reqID: reqID, params: params, now: now)

        case "plugin.scheduleTick":
            guard stateLock.withLock({ hostCapabilities.contains("host.schedule.live") }) else { return }
            sampleBackground(now: now)
            sendResponse(id: reqID, result: ["status": "ok"])

        case "plugin.scheduleFired":
            handleScheduleFired(params: params, now: now)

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
        stateLock.withLock {
            lastPageRenderAt = now
            lastPopoverRenderAt = now
        }
        if enableTimer {
            ensureTimerCadence(interval: currentOptions().refreshSeconds)
        }

        if actionID.hasPrefix("pop-env-"), currentHostUICapabilities().supportsInstruments,
           let rawPage = EnvironmentPage(rawValue: String(actionID.dropFirst("pop-env-".count))) {
            let page: EnvironmentPage = [.advanced,.progress].contains(rawPage) ? .system : rawPage
            stateLock.withLock { popoverEnvironmentPage = page }
            triggerLazyScanForEnvironmentTab(page, now: now)
            replyCurrentPageAndInvalidatePopover(reqID: reqID, now: now)
            return
        }
        if actionID.hasPrefix("environment-"), currentHostUICapabilities().supportsInstruments,
           let rawPage = EnvironmentPage(rawValue: String(actionID.dropFirst("environment-".count))) {
            let page: EnvironmentPage = [.advanced,.progress].contains(rawPage) ? .system : rawPage
            stateLock.withLock { mainEnvironmentPage = page }
            triggerLazyScanForEnvironmentTab(page, now: now)
            replyCurrentPageAndInvalidatePopover(reqID: reqID, now: now)
            return
        }
        // The current product exposes only operations on an identified item.
        // Old bulk, maintenance and diagnostic action IDs cannot be replayed.
        if currentHostUICapabilities().supportsInstruments &&
            !["unload-model","clean-build-cache","update-item"].contains(actionID) {
            if let reqID { sendError(id: reqID, code: -32602, message: "Invalid action") }
            return
        }
        switch actionID {
        case "clean-build-cache":
            guard let payload = params["payload"] as? [String:Any], payload["values"] is [String:Any],
                  let id = payload["cache"] as? String,
                  let item = aiStorage.currentState(now:now).items.first(where:{ $0.id == id }),
                  BuildCacheCatalog.accepts(item), let confirmation = payload["confirmation"] as? String,
                  confirmation == item.cacheConfirmationID, String(item.bytes) == payload["bytes"] as? String,
                  item.itemCount == payload["count"] as? Int else {
                sendResponse(id:reqID,result:["title":loc.text("AI 环境","AI Environment"),"blocks":[],
                    "formError":loc.text("缓存已变化，请重新选择。","Cache changed. Select it again.")])
                return
            }
            aiStorage.cleanItem(itemID:id, confirmationID:confirmation, retention:.all, deleteMode:.permanent, now:now) { [weak self] state in
                guard let self, state.isCleaningItemID == nil else { return }
                self.collector.triggerSlowCacheRefresh()
                self.workQueue.async { [weak self] in
                    guard let self, !self.stateLock.withLock({ self.isShuttingDown }) else { return }
                    self.refreshAndPush(now:.now,forceProcesses:false,forceInvalidate:true)
                }
            }
            replyCurrentPageAndInvalidatePopover(reqID:reqID,now:now)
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
            // Schedule follow-up UI invalidations once WindowServer/DCP finishes reconfiguring display topology.
            if enableTimer && (result.mode == "external_disabled" || result.mode == "external_enabled") {
                workQueue.asyncAfter(deadline: .now() + 0.9) { [weak self] in
                    guard let self, !self.stateLock.withLock({ self.isShuttingDown }) else { return }
                    self.pushUpdateUIState(now: .now)
                }
                workQueue.asyncAfter(deadline: .now() + 2.3) { [weak self] in
                    guard let self, !self.stateLock.withLock({ self.isShuttingDown }) else { return }
                    self.pushUpdateUIState(now: .now)
                }
            }

        case "toggle-updates-expand":
            stateLock.withLock { updatesExpanded.toggle() }
            replyCurrentPageAndInvalidatePopover(reqID: reqID, now: now)

        case "toggle-ai-storage-expand":
            stateLock.withLock { aiStorageExpanded.toggle() }
            replyCurrentPageAndInvalidatePopover(reqID: reqID, now: now)

        case "rescan-ai-storage":
            refreshStorage(now: now, manual: true)
            replyCurrentPageAndInvalidatePopover(reqID: reqID, now: now)

        case "ai-storage-dismiss":
            aiStorage.dismissNotice()
            replyCurrentPageAndInvalidatePopover(reqID: reqID, now: now)

        case "ai-storage-reset-ignored":
            aiStorage.resetIgnoredItems(now: now) { [weak self] _ in
                self?.requestUIInvalidate(target: "all")
            }
            replyCurrentPageAndInvalidatePopover(reqID: reqID, now: now)

        case "unload-model","unload-ollama-models":
            let models = currentSnapshot().localAIRuntimes
                .first(where: { $0.id == "ollama" && $0.supportsModelUnload })?.loadedModels.map(\.name) ?? []
            let targets: [String]
            if actionID == "unload-model" {
                guard let payload = params["payload"] as? [String:Any], payload["values"] is [String:Any],
                      let name = payload["model"] as? String, models.contains(name) else {
                    sendResponse(id:reqID,result:["title":loc.text("AI 环境","AI Environment"),"blocks":[],
                        "formError":loc.text("模型状态已变化，请重新选择。","Model state changed. Select it again.")])
                    return
                }
                targets = [name]
            } else { targets = models }
            let started = stateLock.withLock {
                if isUnloadingOllamaModels || targets.isEmpty { return false }
                isUnloadingOllamaModels = true
                failedModelUnload = nil
                return true
            }
            replyCurrentPageAndInvalidatePopover(reqID:reqID,now:now)
            guard started else { return }
            DispatchQueue.global(qos:.userInitiated).async { [weak self] in
                guard let self, !self.stateLock.withLock({ self.isShuttingDown }) else { return }
                let result = self.unloadModels(targets)
                self.collector.triggerSlowCacheRefresh()
                self.workQueue.async { [weak self] in
                    guard let self, !self.stateLock.withLock({ self.isShuttingDown }) else { return }
                    self.stateLock.withLock {
                        self.isUnloadingOllamaModels = false
                        self.failedModelUnload = result.failedNames.first
                    }
                    self.refreshAndPush(now:.now,forceProcesses:true,forceInvalidate:true)
                }
            }

        case "reclaim-orphan-mcp":
            let alreadyReclaiming: Bool = stateLock.withLock {
                if isReclaimingOrphanMCPs { return true }
                isReclaimingOrphanMCPs = true
                return false
            }
            let orphanPIDs = Set(currentSnapshot().mcpTopology.orphanPIDs)
            replyCurrentPageAndInvalidatePopover(reqID: reqID, now: now)
            guard !alreadyReclaiming else { return }
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                guard let self, !self.stateLock.withLock({ self.isShuttingDown }) else { return }
                let outcome = ProcessAndMCPAnalyzer.reclaimOrphanMCPProcesses(candidatePIDs: orphanPIDs)
                self.autopilot.recordManualOrphanReclaim(count: outcome.reclaimedCount)
                self.collector.triggerProcessRefreshAsync(minAgeSeconds: 0) { [weak self] in
                    guard let self else { return }
                    self.workQueue.async { [weak self] in
                        guard let self, !self.stateLock.withLock({ self.isShuttingDown }) else { return }
                        self.stateLock.withLock { self.isReclaimingOrphanMCPs = false }
                        let curLoc = self.currentLocale()
                        self.sendLog(
                            level: "info",
                            message: curLoc.text(
                                "已温和回收 \(outcome.reclaimedCount) 个孤儿 MCP 进程（释放 \(MacMonitorPresenter.formatBytes(outcome.reclaimedBytes))）",
                                "Reclaimed \(outcome.reclaimedCount) orphan MCP process(es) (freed \(MacMonitorPresenter.formatBytes(outcome.reclaimedBytes)))"
                            )
                        )
                        self.refreshAndPush(now: .now, forceProcesses: false, forceInvalidate: true)
                    }
                }
            }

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
                    self.pushMenuBarIfChanged(
                        snapshot: snap,
                        options: opts,
                        locale: currentLoc,
                        optimization: optState,
                        updates: self.updater.currentState(now: .now),
                        displayPower: self.displayPower.currentState(now: .now),
                        now: .now,
                        force: false
                    )
                    // Let `onCompleted` emit the single final invalidation after refreshing post-cleanup disk space
                    // so Host v2.7.0 never receives back-to-back invalidates that cancel the final `page.render`.
                    if case .running = optState.phase {
                        self.requestUIInvalidate(target: "all")
                    }
                },
                onCompleted: { [weak self] summary in
                    guard let self, !self.stateLock.withLock({ self.isShuttingDown }) else { return }
                    let currentLoc = self.currentLocale()
                    let freed = summary.reclaimedBytes >= 1024
                        ? currentLoc.text(
                            "，释放磁盘 \(MacMonitorPresenter.formatBytes(summary.reclaimedBytes))",
                            ", freed \(MacMonitorPresenter.formatBytes(summary.reclaimedBytes))"
                        )
                        : currentLoc.text("，释放不足 1 KB", ", freed less than 1 KB")
                    let skippedPart = summary.skippedRunningApps > 0
                        ? currentLoc.text(
                            "，跳过 \(summary.skippedRunningApps) 个运行中应用",
                            ", skipped \(summary.skippedRunningApps) running apps"
                        )
                        : ""
                    self.sendLog(
                        level: "info",
                        message: currentLoc.text(
                            String(format: "一键优化完成：%d/%d 项%@%@（%.1fs，累计 %d 次）", summary.succeededSteps, summary.totalSteps, freed, skippedPart, summary.durationSeconds, summary.totalRuns),
                            String(format: "One-click optimization done: %d/%d tasks%@%@ (%.1fs, %d runs)", summary.succeededSteps, summary.totalSteps, freed, skippedPart, summary.durationSeconds, summary.totalRuns)
                        )
                    )
                    self.workQueue.async { [weak self] in
                        self?.refreshAndPush(now: .now, forceProcesses: false, forceInvalidate: true)
                    }
                    if self.enableTimer {
                        let rescanStorage = DispatchWorkItem { [weak self] in
                            guard let self, !self.stateLock.withLock({ self.isShuttingDown }) else { return }
                            self.aiStorage.refreshIfNeeded(now: .now, force: true) { [weak self] state in
                                guard let self, !state.isScanning, !self.stateLock.withLock({ self.isShuttingDown }) else { return }
                                self.requestUIInvalidate(target: "all")
                            }
                        }
                        let piggybackUpdateCheck = DispatchWorkItem { [weak self] in
                            guard let self, !self.stateLock.withLock({ self.isShuttingDown }) else { return }
                            let hadItemsBefore = !self.updater.currentState(now: .now).items.isEmpty
                            _ = self.updater.triggerSilentBackgroundCheck(now: .now, minAgeSeconds: 30 * 60) { [weak self] updState in
                                guard let self, !self.stateLock.withLock({ self.isShuttingDown }) else { return }
                                // Only redraw UI when newly discovered updates or first-time inventory should appear.
                                if updState.pendingUpdateCount > 0 || !hadItemsBefore {
                                    self.requestUIInvalidate(target: "all")
                                }
                            }
                        }
                        let refreshPulse = DispatchWorkItem { [weak self] in
                            guard let self, !self.stateLock.withLock({ self.isShuttingDown }) else { return }
                            self.refreshAndPush(now: .now, forceProcesses: false, forceInvalidate: true)
                        }
                        let clearPopover = DispatchWorkItem { [weak self] in
                            guard let self, !self.stateLock.withLock({ self.isShuttingDown }) else { return }
                            self.requestUIInvalidate(target: "popover")
                        }
                        let clearPage = DispatchWorkItem { [weak self] in
                            guard let self, !self.stateLock.withLock({ self.isShuttingDown }) else { return }
                            self.requestUIInvalidate(target: "page")
                        }
                        self.replaceOptimizationUIWorkItems([rescanStorage, piggybackUpdateCheck, refreshPulse, clearPopover, clearPage])
                        self.workQueue.asyncAfter(deadline: .now() + 1.4, execute: rescanStorage)
                        self.workQueue.asyncAfter(deadline: .now() + 1.8, execute: piggybackUpdateCheck)
                        self.workQueue.asyncAfter(deadline: .now() + 3.4, execute: refreshPulse)
                        self.workQueue.asyncAfter(deadline: .now() + 10.3, execute: clearPopover)
                        self.workQueue.asyncAfter(deadline: .now() + 25.3, execute: clearPage)
                    }
                }
            )

            switch outcome {
            case .started:
                replaceOptimizationUIWorkItems([])
                let eligibleOrphanPIDs = Set(
                    currentSnapshot().mcpTopology.servers
                        .filter { $0.isOrphan && $0.orphanDurationSeconds >= 30 }
                        .map(\.pid)
                )
                if !eligibleOrphanPIDs.isEmpty {
                    DispatchQueue.global(qos: .utility).async { [weak self] in
                        guard let self, !self.stateLock.withLock({ self.isShuttingDown }) else { return }
                        let res = ProcessAndMCPAnalyzer.reclaimOrphanMCPProcesses(candidatePIDs: eligibleOrphanPIDs)
                        if res.reclaimedCount > 0 {
                            self.autopilot.recordManualOrphanReclaim(count: res.reclaimedCount)
                        }
                    }
                }
                sendLog(
                    level: "info",
                    message: loc.text("已启动免密一键优化（安全缓存瘦身与残片清理）", "Started passwordless one-click optimization")
                )
            case .alreadyRunning:
                break
            case let .coolingDown(remaining):
                sendLog(
                    level: "info",
                    message: loc.text("刚刚已完成优化（请 \(remaining)s 后再试）", "Optimization recently finished (retry in \(remaining)s)")
                )
                if enableTimer {
                    let clearCooldownNotice = DispatchWorkItem { [weak self] in
                        guard let self, !self.stateLock.withLock({ self.isShuttingDown }) else { return }
                        self.requestUIInvalidate(target: "all")
                    }
                    replaceOptimizationUIWorkItems([clearCooldownNotice])
                    workQueue.asyncAfter(deadline: .now() + min(3.6, Double(remaining) + 0.15), execute: clearCooldownNotice)
                }
            }
            replyCurrentPageAndInvalidatePopover(reqID: reqID, now: now)

        case "optimize-dismiss":
            stateLock.withLock {
                if mainEnvironmentPage == .progress { mainEnvironmentPage = .system }
                if popoverEnvironmentPage == .progress { popoverEnvironmentPage = .system }
            }
            replaceOptimizationUIWorkItems([])
            optimizer.dismissBanner()
            replyCurrentPageAndInvalidatePopover(reqID: reqID, now: now)

        default:
            if actionID.hasPrefix("ai-storage-clean::") {
                let itemID = String(actionID.dropFirst("ai-storage-clean::".count))
                let payloadDict = params["payload"] as? [String: Any] ?? [:]
                let values = (payloadDict["values"] as? [String: Any]) ?? payloadDict
                let rawDeleteMode = (values["deleteMode"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if rawDeleteMode == "ignore" {
                    aiStorage.ignoreItem(itemID: itemID, now: now) { [weak self] _ in
                        self?.requestUIInvalidate(target: "all")
                    }
                    replyCurrentPageAndInvalidatePopover(reqID: reqID, now: now)
                    return
                }
                let retention = AIStorageRetentionPolicy(raw: values["retention"] as? String)
                let deleteMode = AIStorageDeleteMode(raw: rawDeleteMode)
                aiStorage.cleanItem(
                    itemID: itemID,
                    confirmationID: nil,
                    retention: retention,
                    deleteMode: deleteMode,
                    now: now
                ) { [weak self] _ in
                    guard let self, !self.stateLock.withLock({ self.isShuttingDown }) else { return }
                    self.workQueue.async { [weak self] in
                        self?.refreshAndPush(now: .now, forceProcesses: false, forceInvalidate: true)
                    }
                }
                replyCurrentPageAndInvalidatePopover(reqID: reqID, now: now)
                return
            }
            if actionID.hasPrefix("ai-storage-ignore::") {
                let itemID = String(actionID.dropFirst("ai-storage-ignore::".count))
                aiStorage.ignoreItem(itemID: itemID, now: now) { [weak self] _ in
                    self?.requestUIInvalidate(target: "all")
                }
                replyCurrentPageAndInvalidatePopover(reqID: reqID, now: now)
                return
            }
            if actionID.hasPrefix("ai-storage-reveal::") {
                let itemID = String(actionID.dropFirst("ai-storage-reveal::".count))
                aiStorage.revealItem(itemID: itemID, now: now) { [weak self] _ in
                    guard let self, !self.stateLock.withLock({ self.isShuttingDown }) else { return }
                    self.requestUIInvalidate(target: "all")
                }
                replyCurrentPageAndInvalidatePopover(reqID: reqID, now: now)
                return
            }
            guard actionID == "toggle-sort" else {
                if let reqID { sendError(id: reqID, code: -32602, message: "Invalid action") }
                return
            }
            let updatedSort: String = stateLock.withLock {
                options.processSort = options.processSort == "memory" ? "cpu" : "memory"
                userPinnedProcessSort = true
                return options.processSort
            }
            persistUIPrefs(processSort: updatedSort)
            let opts = currentOptions()
            let existing = currentSnapshot()
            let procAge = collector.processSnapshotAge(now: now)
            // Zero-blocking stale-while-revalidate on live UI clicks: always resort cached processes in <0.1ms
            // when live timer mode has cached processes, refreshing `/bin/ps` asynchronously if stale (>= 5s).
            if procAge < 5.0 || (enableTimer && !existing.topProcesses.isEmpty) {
                let resorted = collector.sortCachedProcesses(sortBy: opts.processSort, limit: 8)
                let snap = MacSystemSnapshot(
                    timestamp: existing.timestamp,
                    hasLiveDelta: existing.hasLiveDelta,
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
                    history: existing.history,
                    localAIRuntimes: existing.localAIRuntimes,
                    aiProcessFootprint: existing.aiProcessFootprint,
                    mcpTopology: existing.mcpTopology,
                    doctor: existing.doctor
                )
                stateLock.withLock {
                    latestSnapshot = snap
                    latestSnapshotAt = now
                }
                if enableTimer && procAge >= 5.0 {
                    collector.triggerProcessRefreshAsync(minAgeSeconds: 5.0) { [weak self] in
                        guard let self, !self.stateLock.withLock({ self.isShuttingDown }) else { return }
                        self.workQueue.async { [weak self] in
                            guard let self, !self.stateLock.withLock({ self.isShuttingDown }) else { return }
                            let curOpts = self.currentOptions()
                            let refreshed = self.collector.collect(
                                mode: .fast,
                                processSort: curOpts.processSort,
                                context: TelemetryCollectionContext(isUIActive: true, menuBarMetric: curOpts.menuBarMetric)
                            )
                            self.stateLock.withLock {
                                self.latestSnapshot = refreshed
                                self.latestSnapshotAt = .now
                            }
                            self.requestUIInvalidate(target: "all")
                        }
                    }
                }
            } else {
                let snap = collector.collect(mode: .withProcesses, processSort: opts.processSort)
                stateLock.withLock {
                    latestSnapshot = snap
                    latestSnapshotAt = now
                }
            }
            replyCurrentPageAndInvalidatePopover(reqID: reqID, now: now)
        }
    }

    private func triggerLazyScanForEnvironmentTab(_ page: EnvironmentPage, now: Date) {
        guard enableTimer else { return }
        switch page {
        case .storage:
            aiStorage.refreshIfNeeded(now: now, force: false) { [weak self] state in
                guard let self, !state.isScanning, !self.stateLock.withLock({ self.isShuttingDown }) else { return }
                self.requestUIInvalidate(target: "all")
            }
        case .tools:
            let updState = updater.currentState(now: now)
            if updState.items.isEmpty && !updState.isBusy {
                _ = updater.triggerCheck(
                    now: now,
                    silentAutoUpdateAfterCheck: false,
                    onStateChange: { [weak self] _ in
                        self?.pushUpdateUIState(now: .now)
                    },
                    onSilentCompleted: { _ in }
                )
            }
        case .system, .progress, .advanced:
            break
        }
    }

    private func visiblePlan(for page: EnvironmentPage, now: Date) -> [OptimizationStepKind] {
        guard page == .progress else { return [] }
        return optimizer.plannedSteps(now: now)
    }

    private func replyCurrentPageAndInvalidatePopover(reqID: Any?, now: Date) {
        let opts = currentOptions()
        let snap = currentSnapshot()
        let loc = currentLocale()
        let optState = optimizer.currentState(now: now)
        let updState = updater.currentState(now: now)
        let dispState = displayPower.currentState(now: now)
        let (unloadingOllama, reclaimingMCP, mainPage) = stateLock.withLock {
            (isUnloadingOllamaModels, isReclaimingOrphanMCPs, mainEnvironmentPage)
        }
        sendResponse(
            id: reqID,
            result: MacMonitorPresenter.pageDocument(
                snapshot: snap,
                options: opts,
                hostCapabilities: currentHostUICapabilities(),
                locale: loc,
                optimization: optState,
                updates: updState,
                displayPower: dispState,
                aiStorage: aiStorage.currentState(now: now),
                autopilot: autopilot.currentState(smartKeepAwakeActive: dispState.autoKeepAwakeActive),
                updatesExpanded: currentUpdatesExpanded(),
                aiStorageExpanded: currentAIStorageExpanded(),
                isUnloadingOllamaModels: unloadingOllama,
                failedModelUnload: stateLock.withLock { failedModelUnload },
                isReclaimingOrphanMCPs: reclaimingMCP,
                environmentPage: mainPage,
                plan: visiblePlan(for: mainPage, now: now),
                now: now
            )
        )
        // The host just received the fresh `PluginPageDocument` in this `page.action` response:
        // suppress competing `page`/`all` invalidations briefly so background tasks never cancel
        // the host's in-flight action/render transition (avoiding `Swift.CancellationError` on Host v2.7.0).
        stateLock.withLock {
            suppressPageInvalidateUntil = Date.now.addingTimeInterval(minUIInvalidateSpacing)
        }
        pushMenuBarIfChanged(
            snapshot: snap,
            options: opts,
            locale: loc,
            optimization: optState,
            updates: updState,
            displayPower: dispState,
            now: now,
            force: true
        )
        requestUIInvalidate(target: "popover", minSpacing: 0.12, bypassSuppression: true)
    }

    private func pushUpdateUIState(now: Date) {
        guard !stateLock.withLock({ isShuttingDown }) else { return }
        let snap = currentSnapshot()
        let opts = currentOptions()
        let loc = currentLocale()
        let optState = optimizer.currentState(now: now)
        let updState = updater.currentState(now: now)
        let dispState = displayPower.currentState(now: now)
        pushMenuBarIfChanged(
            snapshot: snap,
            options: opts,
            locale: loc,
            optimization: optState,
            updates: updState,
            displayPower: dispState,
            now: now,
            force: false
        )
        requestUIInvalidate(target: "all")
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
                self.requestUIInvalidate(target: "popover")
            }
            workQueue.asyncAfter(deadline: .now() + 25.3) { [weak self] in
                guard let self, !self.stateLock.withLock({ self.isShuttingDown }) else { return }
                self.requestUIInvalidate(target: "page")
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
            silentAutoUpdateAfterCheck: !currentHostUICapabilities().supportsInstruments && opts.silentAutoUpdate,
            onStateChange: { [weak self] _ in
                self?.pushUpdateUIState(now: .now)
            },
            onSilentCompleted: { [weak self] summary in
                self?.handleUpdateCompleted(summary: summary)
            }
        )
    }

    /// Serves a fresh cached snapshot to `page.render` / `popover.render` without duplicating collection
    /// immediately after a timer push (`host.ui.invalidate`), and uses stale-while-revalidate async `/bin/ps`
    /// so UI renders stay < 8ms instead of blocking on `fork/exec`.
    private func snapshotForUIRequest(
        target: String,
        now: Date,
        options: MonitorOptions,
        forceRefresh: Bool = false
    ) -> MacSystemSnapshot {
        let (cached, cachedAt) = stateLock.withLock { () -> (MacSystemSnapshot, Date) in
            if target == "popover" {
                lastPopoverRenderAt = now
            } else {
                lastPageRenderAt = now
            }
            return (latestSnapshot, latestSnapshotAt)
        }

        let snapshotAge = now.timeIntervalSince(cachedAt)
        let processAge = collector.processSnapshotAge(now: now)
        let freshWindow = min(2.0, max(1.0, options.refreshSeconds * 0.7))
        let processFreshWindow = max(5.0, options.refreshSeconds * 1.7)

        let busyTask = optimizer.currentState(now: now).isRunning || updater.currentState(now: now).isBusy
        if !forceRefresh && busyTask && collector.hasLiveDeltaSample {
            return cached
        }

        if !forceRefresh && snapshotAge <= freshWindow && processAge <= processFreshWindow && collector.hasLiveDeltaSample {
            return cached
        }

        // Stale-while-revalidate: never synchronously block `popover.render`/`page.render` on `/bin/ps`
        // (including on cold startup, where handshake already kicked off `triggerProcessRefreshAsync`),
        // unless explicit `forceRefresh` was requested or timer-off deterministic unit tests are running.
        let canServeAsyncProcesses = !forceRefresh && enableTimer
        let mode: TelemetryCollectionMode = (forceRefresh || (!canServeAsyncProcesses && processAge >= 5.0)) ? .withProcesses : .fast
        let context = TelemetryCollectionContext(isUIActive: true, menuBarMetric: options.menuBarMetric)
        let fresh = collector.collect(mode: mode, processSort: options.processSort, context: context)
        stateLock.withLock {
            latestSnapshot = fresh
            latestSnapshotAt = now
        }

        if canServeAsyncProcesses && processAge >= 5.0 && !busyTask {
            collector.triggerProcessRefreshAsync(minAgeSeconds: 5.0) { [weak self] in
                guard let self, !self.stateLock.withLock({ self.isShuttingDown }) else { return }
                self.workQueue.async { [weak self] in
                    guard let self, !self.stateLock.withLock({ self.isShuttingDown }) else { return }
                    let curOpts = self.currentOptions()
                    let refreshed = self.collector.collect(
                        mode: .fast,
                        processSort: curOpts.processSort,
                        context: TelemetryCollectionContext(isUIActive: true, menuBarMetric: curOpts.menuBarMetric)
                    )
                    self.stateLock.withLock {
                        self.latestSnapshot = refreshed
                        self.latestSnapshotAt = .now
                    }
                    self.requestUIInvalidate(target: target)
                }
            }
        }
        return fresh
    }

    private func ensureTimerCadence(interval: TimeInterval) {
        let normalized = max(1.5, interval)
        let alreadyScheduled = stateLock.withLock {
            (timer != nil || hostCapabilities.contains("host.schedule.live")) && abs(currentTimerInterval - normalized) < 0.05
        }
        guard !alreadyScheduled else { return }
        if stateLock.withLock({ hostCapabilities.contains("host.schedule.live") }) {
            stateLock.withLock { currentTimerInterval = normalized }
            sendNotification(method: "host.schedule.live", params: ["seconds": normalized])
            return
        }

        stopTimer()
        let source = DispatchSource.makeTimerSource(queue: workQueue)
        source.schedule(deadline: .now() + normalized, repeating: normalized, leeway: .milliseconds(250))
        source.setEventHandler { [weak self] in
            self?.sampleBackground(now: .now)
        }
        stateLock.withLock {
            timer = source
            currentTimerInterval = normalized
        }
        source.resume()
    }

    private func sampleBackground(now: Date) {
        refreshAndPush(now: now, forceProcesses: false)
        if !currentSupportsHostSchedule() { runScheduledUpdateCheckIfDue(now: now) }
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
        let (opts, lastPage, lastPopover, loc) = stateLock.withLock {
            (options, lastPageRenderAt, lastPopoverRenderAt, locale)
        }

        let optState = optimizer.currentState(now: now)
        let updState = updater.currentState(now: now)
        let busy = optState.isRunning || updState.isBusy
        let displayAsleep = !forceInvalidate && !busy && collector.isDisplayAsleep()

        let pageAge = now.timeIntervalSince(lastPage)
        let popoverAge = now.timeIntervalSince(lastPopover)
        let activeWindow = max(12.0, opts.refreshSeconds * 4.0)
        let recentWindow = 20.0
        let pageActive = !displayAsleep && pageAge <= activeWindow
        let popoverActive = !displayAsleep && popoverAge <= activeWindow
        let pageRecent = !displayAsleep && pageAge <= recentWindow
        let popoverRecent = !displayAsleep && popoverAge <= recentWindow
        let uiActive = pageActive || popoverActive
        let uiRecentlyViewed = pageRecent || popoverRecent
        let procAge = collector.processSnapshotAge(now: now)

        let mode: TelemetryCollectionMode
        let asyncProcessMinAge: TimeInterval?
        if forceProcesses {
            mode = .withProcesses
            asyncProcessMinAge = nil
        } else if displayAsleep {
            mode = .fast
            asyncProcessMinAge = nil
        } else if enableTimer {
            // Never block `workQueue` on synchronous `/bin/ps` during live timer ticks so user `page.action`
            // clicks queued behind a tick still answer in <5ms.
            mode = .fast
            if uiActive {
                let threshold = max(5.0, opts.refreshSeconds * 1.5)
                asyncProcessMinAge = procAge >= threshold ? threshold : nil
            } else if opts.runawayProcessAlert {
                asyncProcessMinAge = procAge >= 25.0 ? 25.0 : nil
            } else {
                asyncProcessMinAge = nil
            }
        } else if uiActive {
            mode = procAge >= max(5.0, opts.refreshSeconds * 1.5) ? .withProcesses : .fast
            asyncProcessMinAge = nil
        } else if opts.runawayProcessAlert {
            mode = procAge >= 25.0 ? .withProcesses : .fast
            asyncProcessMinAge = nil
        } else {
            mode = .fast
            asyncProcessMinAge = nil
        }

        let context = TelemetryCollectionContext(isUIActive: uiActive || forceInvalidate, menuBarMetric: opts.menuBarMetric)
        let snap = collector.collect(mode: mode, processSort: opts.processSort, context: context)
        stateLock.withLock {
            latestSnapshot = snap
            latestSnapshotAt = now
        }

        if let minAge = asyncProcessMinAge, !busy {
            collector.triggerProcessRefreshAsync(minAgeSeconds: minAge) { [weak self] in
                guard let self, !self.stateLock.withLock({ self.isShuttingDown }) else { return }
                self.workQueue.async { [weak self] in
                    guard let self, !self.stateLock.withLock({ self.isShuttingDown }) else { return }
                    let nowAfter = Date.now
                    let (curOpts, pAt, popAt) = self.stateLock.withLock {
                        (self.options, self.lastPageRenderAt, self.lastPopoverRenderAt)
                    }
                    let pRecent = nowAfter.timeIntervalSince(pAt) <= 20.0
                    let popRecent = nowAfter.timeIntervalSince(popAt) <= 20.0
                    let refreshed = self.collector.collect(
                        mode: .fast,
                        processSort: curOpts.processSort,
                        context: TelemetryCollectionContext(isUIActive: pRecent || popRecent, menuBarMetric: curOpts.menuBarMetric)
                    )
                    self.stateLock.withLock {
                        self.latestSnapshot = refreshed
                        self.latestSnapshotAt = nowAfter
                    }
                    if pRecent && popRecent {
                        self.requestUIInvalidate(target: "all")
                    } else if pRecent {
                        self.requestUIInvalidate(target: "page")
                    } else if popRecent {
                        self.requestUIInvalidate(target: "popover")
                    }
                }
            }
        }

        displayPower.evaluateSafetyGuards(power: snap.power, thermal: snap.cpu.thermalState, now: now)
        let allowLegacyAutomation = !currentHostUICapabilities().supportsInstruments && opts.autopilotEnabled
        autopilot.evaluateWorkloadKeepAwake(
            snapshot: snap,
            autopilotEnabled: allowLegacyAutomation,
            displayPower: displayPower,
            now: now
        )
        autopilot.evaluateOrphanMCPPatrol(
            snapshot: snap,
            autopilotEnabled: allowLegacyAutomation,
            now: now
        ) { [weak self] count, bytes in
            guard let self, !self.stateLock.withLock({ self.isShuttingDown }) else { return }
            self.workQueue.async { [weak self] in
                guard let self, !self.stateLock.withLock({ self.isShuttingDown }) else { return }
                let curLoc = self.currentLocale()
                self.sendLog(
                    level: "info",
                    message: curLoc.text(
                        "自动巡航已回收 \(count) 个闲置孤儿 MCP 进程（释放 \(MacMonitorPresenter.formatBytes(bytes))）",
                        "Autopilot reclaimed \(count) idle orphan MCP process(es) (freed \(MacMonitorPresenter.formatBytes(bytes)))"
                    )
                )
                self.refreshAndPush(now: .now, forceProcesses: true, forceInvalidate: false)
            }
        }
        autopilot.evaluateDeferredSilentUpdates(
            autopilotEnabled: allowLegacyAutomation,
            silentAutoUpdate: opts.silentAutoUpdate,
            updater: updater,
            now: now,
            onStateChange: { [weak self] _ in
                self?.pushUpdateUIState(now: .now)
            },
            onCompleted: { [weak self] summary in
                self?.handleUpdateCompleted(summary: summary)
            }
        )

        // Smart Adaptive Process Sorting (2-tick hysteresis; yields permanently once user explicitly toggles sort)
        stateLock.withLock {
            guard options.autopilotEnabled && !userPinnedProcessSort else { return }
            if snap.memory.pressureLevel >= 2 {
                consecutiveHighMemoryTicks += 1
                if consecutiveHighMemoryTicks >= 2 && options.processSort != "memory" {
                    options.processSort = "memory"
                }
            } else {
                consecutiveHighMemoryTicks = 0
                if options.processSort != "cpu" {
                    options.processSort = "cpu"
                }
            }
        }

        let dispState = uiRecentlyViewed || busy || forceInvalidate
            ? displayPower.currentState(now: now) : displayPower.backgroundState(now: now)
        let primaryAlert = MacMonitorPresenter.evaluatePrimaryAlert(snapshot: snap, options: opts, locale: loc)

        // Adaptive background throttling: display-asleep -> 45s low-power backoff; idle -> 9s; active -> refreshSeconds.
        if enableTimer {
            let targetInterval: TimeInterval
            if displayAsleep {
                targetInterval = 45.0
            } else if !uiRecentlyViewed && !busy {
                targetInterval = max(9.0, opts.refreshSeconds * 3.0)
            } else {
                targetInterval = opts.refreshSeconds
            }
            ensureTimerCadence(interval: targetInterval)
        }

        pushMenuBarIfChanged(
            snapshot: snap,
            options: opts,
            locale: loc,
            optimization: optState,
            updates: updState,
            displayPower: dispState,
            now: now,
            force: forceInvalidate
        )

        let stateSig = "\(primaryAlert?.id ?? "none")|\(updState.pendingUpdateCount)|\(optState.isRunning)|\(dispState.keepAwakeEnabled)|\(dispState.disabledExternalDisplayCount)"
        let stateChanged: Bool = stateLock.withLock {
            let changed = lastDynamicStateSignature != stateSig
            lastDynamicStateSignature = stateSig
            return changed
        }
        if !displayAsleep {
            if forceInvalidate || busy || stateChanged || (pageRecent && popoverRecent) {
                requestUIInvalidate(target: "all")
            } else if pageRecent {
                requestUIInvalidate(target: "page")
            } else if popoverRecent {
                requestUIInvalidate(target: "popover")
            }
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

    private static func mergeInvalidateTarget(_ existing: String?, _ incoming: String) -> String {
        guard let existing else { return incoming }
        if existing == incoming { return existing }
        return "all"
    }

    /// Serializes and rate-limits `host.ui.invalidate` onto `workQueue` with trailing-edge coalescing
    /// so rapid progress/completion callbacks never burst faster than a host `page.render` roundtrip
    /// (preventing in-flight `Task` cancellation / `Swift.CancellationError` on AppKit Host v2.7.0).
    private func requestUIInvalidate(
        target: String,
        minSpacing: TimeInterval? = nil,
        bypassSuppression: Bool = false
    ) {
        guard !stateLock.withLock({ isShuttingDown }) else { return }
        if !coalesceInvalidates {
            sendNotification(method: "host.ui.invalidate", params: ["target": target])
            return
        }
        workQueue.async { [weak self] in
            self?.enqueueCoalescedInvalidateOnWorkQueue(
                target: target,
                minSpacing: minSpacing,
                bypassSuppression: bypassSuppression
            )
        }
    }

    private func enqueueCoalescedInvalidateOnWorkQueue(
        target: String,
        minSpacing: TimeInterval?,
        bypassSuppression: Bool
    ) {
        let now = Date.now
        let spacing = minSpacing ?? minUIInvalidateSpacing

        enum Action {
            case ignore
            case emitNow(target: String, cancelOld: DispatchWorkItem?)
            case schedule(delay: TimeInterval, fireAt: Date, cancelOld: DispatchWorkItem?)
        }

        let action: Action = stateLock.withLock {
            if isShuttingDown { return .ignore }

            let merged = Self.mergeInvalidateTarget(pendingUIInvalidateTarget, target)
            var earliest = lastUIInvalidateAt.addingTimeInterval(spacing)
            if !bypassSuppression && merged != "popover" {
                earliest = max(earliest, suppressPageInvalidateUntil)
            }

            if now >= earliest {
                let old = pendingUIInvalidateWorkItem
                pendingUIInvalidateWorkItem = nil
                pendingUIInvalidateTarget = nil
                pendingUIInvalidateFireAt = nil
                lastUIInvalidateAt = now
                return .emitNow(target: merged, cancelOld: old)
            }

            pendingUIInvalidateTarget = merged
            if let existingFireAt = pendingUIInvalidateFireAt,
               pendingUIInvalidateWorkItem != nil,
               abs(existingFireAt.timeIntervalSince(earliest)) <= 0.02 || (existingFireAt >= suppressPageInvalidateUntil && existingFireAt < earliest) {
                return .ignore
            }
            let old = pendingUIInvalidateWorkItem
            pendingUIInvalidateWorkItem = nil
            pendingUIInvalidateFireAt = earliest
            return .schedule(delay: max(0.02, earliest.timeIntervalSince(now)), fireAt: earliest, cancelOld: old)
        }

        switch action {
        case .ignore:
            return
        case let .emitNow(emitTarget, cancelOld):
            cancelOld?.cancel()
            sendNotification(method: "host.ui.invalidate", params: ["target": emitTarget])
        case let .schedule(delay, fireAt, cancelOld):
            cancelOld?.cancel()
            let item = DispatchWorkItem { [weak self] in
                guard let self else { return }
                let emitTarget: String? = self.stateLock.withLock {
                    guard !self.isShuttingDown, let pending = self.pendingUIInvalidateTarget else {
                        self.pendingUIInvalidateWorkItem = nil
                        self.pendingUIInvalidateFireAt = nil
                        return nil
                    }
                    self.pendingUIInvalidateTarget = nil
                    self.pendingUIInvalidateWorkItem = nil
                    self.pendingUIInvalidateFireAt = nil
                    self.lastUIInvalidateAt = .now
                    return pending
                }
                if let emitTarget {
                    self.sendNotification(method: "host.ui.invalidate", params: ["target": emitTarget])
                }
            }
            let shouldSchedule: Bool = stateLock.withLock {
                guard !isShuttingDown, pendingUIInvalidateFireAt == fireAt else { return false }
                pendingUIInvalidateWorkItem = item
                return true
            }
            if shouldSchedule {
                workQueue.asyncAfter(deadline: .now() + delay, execute: item)
            }
        }
    }

    private func pushMenuBarIfChanged(
        snapshot: MacSystemSnapshot,
        options: MonitorOptions,
        locale: MonitorLocale,
        optimization: OptimizationUIState,
        updates: EnvironmentUpdateUIState,
        displayPower: DisplayPowerState,
        now: Date,
        force: Bool
    ) {
        let menuBarPayload = MacMonitorPresenter.menuBarPayload(
            snapshot: snapshot,
            options: options,
            locale: locale,
            optimization: optimization,
            updates: updates,
            displayPower: displayPower,
            now: now
        )
        let quantizedGauge = (menuBarPayload["gaugeFraction"] as? Double).map { Int(($0 * 100.0).rounded()) } ?? -1
        let quantizedSecondary = (menuBarPayload["secondaryGaugeFraction"] as? Double).map { Int(($0 * 100.0).rounded()) } ?? -1
        let menuBarSig = [
            menuBarPayload["symbol"] as? String ?? "",
            menuBarPayload["compactText"] as? String ?? "",
            menuBarPayload["standardText"] as? String ?? "",
            menuBarPayload["detailedText"] as? String ?? "",
            menuBarPayload["tone"] as? String ?? "",
            String(quantizedGauge),
            String(quantizedSecondary),
            String(menuBarPayload["needsAttention"] as? Bool ?? false),
        ].joined(separator: "|")
        let shouldPush: Bool = stateLock.withLock {
            if !force, lastMenuBarSignature == menuBarSig {
                return false
            }
            lastMenuBarSignature = menuBarSig
            return true
        }
        if shouldPush {
            sendNotification(method: "host.menubar.push", params: menuBarPayload)
        }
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

    private func currentAIStorageExpanded() -> Bool {
        stateLock.withLock { aiStorageExpanded }
    }

    private func currentHostUICapabilities() -> HostUICapabilities {
        let (caps, ver) = stateLock.withLock { (hostCapabilities, hostVersion) }
        return HostUICapabilities.from(hostCapabilities: caps, hostVersion: ver)
    }

    private func currentSupportsHostSchedule() -> Bool {
        stateLock.withLock { hostCapabilities.contains("host.schedule") }
    }

    private static let updateCheckScheduleID = "ai-env-update-check"
    private static let aiStorageRescanScheduleID = "ai-storage-rescan"

    private func updateCheckIntervalSeconds(for opts: MonitorOptions) -> Int {
        min(604_800, max(3_600, Int((opts.updateCheckHours * 3_600).rounded())))
    }

    private func queryHostSchedulesForMissedSlots(options opts: MonitorOptions) {
        let updateSecs = updateCheckIntervalSeconds(for: opts)
        let reqID = sendRequest(method: "host.schedule.list", params: [:])
        stateLock.withLock {
            lastScheduledUpdateCheckSeconds = updateSecs
            pendingScheduleListRequestID = reqID
        }
    }

    private func handleHostResponse(id: String, result: [String: Any], now: Date) {
        let matchedScheduleList: Bool = stateLock.withLock {
            guard pendingScheduleListRequestID == id else { return false }
            pendingScheduleListRequestID = nil
            return true
        }
        guard matchedScheduleList else { return }

        let opts = currentOptions()
        let items = result["items"] as? [[String: Any]] ?? []
        // Missing cadence means an older host. Keep its anchor unless drift is known.
        func reconcile(_ id: String, every seconds: Int, catchUp: () -> Void) {
            guard let plan = items.first(where: { ($0["id"] as? String) == id }),
                  (plan["kind"] as? String ?? "interval") == "interval",
                  (plan["everySeconds"] as? Int ?? seconds) == seconds else {
                _ = sendRequest(method: "host.schedule.set", params: [
                    "id": id, "kind": "interval", "everySeconds": seconds,
                ])
                return
            }
            if (plan["missedSlots"] as? Int ?? 0) > 0, plan["pendingDelivery"] as? Bool != true {
                catchUp()
            }
        }
        reconcile(Self.updateCheckScheduleID, every: updateCheckIntervalSeconds(for: opts)) {
            runScheduledUpdateCheckIfDue(now: now, forceInitialCheck: true)
        }
        if currentHostUICapabilities().supportsInstruments {
            if items.contains(where: { $0["id"] as? String == Self.aiStorageRescanScheduleID }) {
                _ = sendRequest(method:"host.schedule.cancel",params:["id":Self.aiStorageRescanScheduleID])
            }
            return
        }
        reconcile(Self.aiStorageRescanScheduleID, every: 1_800) {
            refreshStorage(now: now, manual: false)
        }
    }

    private func registerHostSchedules(options opts: MonitorOptions) {
        let updateSecs = updateCheckIntervalSeconds(for: opts)
        stateLock.withLock { lastScheduledUpdateCheckSeconds = updateSecs }
        _ = sendRequest(method: "host.schedule.set", params: [
            "id": Self.updateCheckScheduleID,
            "kind": "interval",
            "everySeconds": updateSecs,
        ])
        guard !currentHostUICapabilities().supportsInstruments else { return }
        _ = sendRequest(method: "host.schedule.set", params: [
            "id": Self.aiStorageRescanScheduleID,
            "kind": "interval",
            "everySeconds": 1_800,
        ])
    }

    private func syncUpdateCheckScheduleIfChanged(options opts: MonitorOptions) {
        let updateSecs = updateCheckIntervalSeconds(for: opts)
        let changed: Bool = stateLock.withLock {
            if lastScheduledUpdateCheckSeconds == updateSecs { return false }
            lastScheduledUpdateCheckSeconds = updateSecs
            return true
        }
        guard changed else { return }
        _ = sendRequest(method: "host.schedule.set", params: [
            "id": Self.updateCheckScheduleID,
            "kind": "interval",
            "everySeconds": updateSecs,
        ])
    }

    private func refreshStorage(now: Date, manual: Bool) {
        // A startup scan may finish just before the half-hour reminder. Use the
        // coordinator's normal freshness window after the first completed scan.
        let force = manual || aiStorage.currentState(now: now).lastScannedAt == nil
        aiStorage.refreshIfNeeded(now: now, force: force) { [weak self] state in
            guard let self, !state.isScanning, !self.stateLock.withLock({ self.isShuttingDown }) else { return }
            self.requestUIInvalidate(target: "all")
        }
    }

    private func handleScheduleFired(params: [String: Any], now: Date) {
        let scheduleID = params["id"] as? String ?? ""
        switch scheduleID {
        case Self.updateCheckScheduleID:
            runScheduledUpdateCheckIfDue(now: now, forceInitialCheck: false)
        case Self.aiStorageRescanScheduleID:
            guard !currentHostUICapabilities().supportsInstruments else { return }
            refreshStorage(now: now, manual: false)
            let snap = currentSnapshot()
            let opts = currentOptions()
            autopilot.runIdleAutoHygieneIfEligible(
                snapshot: snap,
                autopilotEnabled: opts.autopilotEnabled,
                optimizerBusy: optimizer.currentState(now: now).isRunning,
                now: now
            ) { [weak self] reclaimedBytes, removedCount in
                guard let self, !self.stateLock.withLock({ self.isShuttingDown }) else { return }
                let curLoc = self.currentLocale()
                self.sendLog(
                    level: "info",
                    message: curLoc.text(
                        "自动护航已在空闲期静默清理 \(removedCount) 项无状态缓存（释放 \(MacMonitorPresenter.formatBytes(reclaimedBytes))）",
                        "Autopilot silently cleaned \(removedCount) stateless cache item(s) during idle (freed \(MacMonitorPresenter.formatBytes(reclaimedBytes)))"
                    )
                )
                self.workQueue.async { [weak self] in
                    self?.refreshAndPush(now: .now, forceProcesses: false, forceInvalidate: false)
                }
            }
        default:
            break
        }
    }

    private func currentSnapshot() -> MacSystemSnapshot {
        stateLock.withLock { latestSnapshot }
    }

    private func sendLog(level: String, message: String) {
        sendNotification(method: "host.log", params: ["level": level, "message": message])
    }

    @discardableResult
    private func sendRequest(method: String, params: [String: Any]) -> String {
        let seq = stateLock.withLock { () -> Int in
            requestSequence += 1
            return requestSequence
        }
        let reqID = "req-\(seq)"
        writeLine(["jsonrpc": "2.0", "id": reqID, "method": method, "params": params])
        return reqID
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
