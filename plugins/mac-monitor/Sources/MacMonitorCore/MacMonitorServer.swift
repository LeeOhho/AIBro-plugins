import Darwin
import Foundation

public protocol TelemetryCollecting: AnyObject, Sendable {
    var hasLiveDeltaSample: Bool { get }
    func collect(mode: TelemetryCollectionMode, processSort: String) -> MacSystemSnapshot
    func processSnapshotAge(now: Date) -> TimeInterval
    func sortCachedProcesses(sortBy: String, limit: Int) -> [ProcessSnapshot]
}

extension MacTelemetryCollector: TelemetryCollecting {}

/// Resident JSON-RPC 2.0 stdio server for `com.aibro.plugin.mac-monitor`.
///
/// Key concurrency & efficiency guarantees:
/// - Stdin reader stays non-blocking so `plugin.shutdown` exits promptly without waiting on slow probes.
/// - Background timer uses tiered collection: zero-subprocess fast path on idle ticks, gentle 10s
///   process checks when runaway alerts are enabled, and full refresh only when UI is actively viewed.
/// - `page.render` and `popover.render` reuse a freshly pushed snapshot instead of double-collecting
///   right after `host.ui.invalidate`.
/// - One-click optimization executes asynchronously on its own serial coordinator queue so `page.action`
///   always responds in <50ms (well within the 15s host RPC timeout).
public final class MacMonitorServer: @unchecked Sendable {
    public typealias LineWriter = @Sendable ([String: Any]) -> Void

    private let writeLock = NSLock()
    private let stateLock = NSLock()
    private let workQueue = DispatchQueue(label: "com.aibro.plugin.mac-monitor.work", qos: .utility)

    private let collector: any TelemetryCollecting
    private let optimizer: any SystemOptimizing
    private let customWriter: LineWriter?
    private let enableTimer: Bool

    private var options = MonitorOptions()
    private var locale: MonitorLocale = .zhHans
    private var hostVersion: String?
    private var latestSnapshot: MacSystemSnapshot
    private var latestSnapshotAt: Date = .distantPast
    private var lastUIRequestAt: Date = .distantPast
    private var timer: DispatchSourceTimer?
    private var isShuttingDown = false

    public init(
        collector: (any TelemetryCollecting)? = nil,
        optimizer: (any SystemOptimizing)? = nil,
        writer: LineWriter? = nil,
        enableTimer: Bool = true
    ) {
        let resolvedCollector = collector ?? MacTelemetryCollector()
        self.collector = resolvedCollector
        self.optimizer = optimizer ?? SystemOptimizationCoordinator()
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
            let incomingLocale = MonitorLocale(raw: params["locale"] as? String)
            let incomingDataDir = params["dataDirectory"] as? String
            optimizer.configureDataDirectory(incomingDataDir)

            stateLock.withLock {
                hostVersion = incomingHostVersion
                locale = incomingLocale
                if let opts = params["options"] as? [String: Any] {
                    options.apply(raw: opts)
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
            let barsNote = currentSupportsBarsBlock()
                ? loc.text("，已启用核心柱阵与实时曲线", ", per-core bars & sparklines active")
                : ""
            sendLog(
                level: "info",
                message: loc.text(
                    "本机监控 v\(MacMonitorPresenter.pluginVersion) 已就绪（采样间隔 \(Int(currentOptions().refreshSeconds))s\(barsNote)）",
                    "Mac Monitor v\(MacMonitorPresenter.pluginVersion) ready (interval \(Int(currentOptions().refreshSeconds))s\(barsNote))"
                )
            )
            refreshAndPush(now: now, forceProcesses: false)
            if enableTimer {
                // Warm-up push ~0.85s after startup so live CPU/network/disk I/O deltas & async metadata land quickly.
                workQueue.asyncAfter(deadline: .now() + 0.85) { [weak self] in
                    self?.refreshAndPush(now: .now, forceProcesses: false)
                }
                startTimer()
            }

        case "plugin.localeChanged":
            let incomingLocale = MonitorLocale(raw: params["locale"] as? String)
            stateLock.withLock { locale = incomingLocale }
            let snap = currentSnapshot()
            let opts = currentOptions()
            sendNotification(
                method: "host.menubar.push",
                params: MacMonitorPresenter.menuBarPayload(snapshot: snap, options: opts, locale: incomingLocale)
            )
            sendNotification(method: "host.ui.invalidate", params: ["target": "all"])

        case "plugin.optionsChanged":
            stateLock.withLock { options.apply(raw: params) }
            let opts = currentOptions()
            let loc = currentLocale()
            sendLog(
                level: "info",
                message: loc.text(
                    "配置已更新：菜单栏=\(opts.menuBarMetric)，采样=\(Int(opts.refreshSeconds))s，排序=\(opts.processSort)",
                    "Options updated: menuBar=\(opts.menuBarMetric), interval=\(Int(opts.refreshSeconds))s, sort=\(opts.processSort)"
                )
            )
            if enableTimer {
                startTimer()
            }
            refreshAndPush(now: now, forceProcesses: false)

        case "menubar.render":
            let snap = currentSnapshot()
            let opts = currentOptions()
            let loc = currentLocale()
            let optState = optimizer.currentState(now: now)
            sendResponse(
                id: reqID,
                result: MacMonitorPresenter.menuBarPayload(
                    snapshot: snap,
                    options: opts,
                    locale: loc,
                    optimization: optState,
                    now: now
                )
            )

        case "popover.render":
            let opts = currentOptions()
            let loc = currentLocale()
            let snap = snapshotForUIRequest(now: now, options: opts)
            let optState = optimizer.currentState(now: now)
            sendResponse(
                id: reqID,
                result: MacMonitorPresenter.popoverDocument(
                    snapshot: snap,
                    options: opts,
                    locale: loc,
                    optimization: optState,
                    now: now
                )
            )

        case "page.render":
            let opts = currentOptions()
            let loc = currentLocale()
            let forceRefresh = (params["forceRefresh"] as? Bool) == true
            let snap = snapshotForUIRequest(now: now, options: opts, forceRefresh: forceRefresh)
            let optState = optimizer.currentState(now: now)
            sendResponse(
                id: reqID,
                result: MacMonitorPresenter.pageDocument(
                    snapshot: snap,
                    options: opts,
                    supportsBarsBlock: currentSupportsBarsBlock(),
                    locale: loc,
                    optimization: optState,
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

        switch actionID {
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
                    // Immediately sample fresh disk & system counters so dashboard cards reflect freed space live.
                    self.workQueue.async { [weak self] in
                        self?.refreshAndPush(now: .now, forceProcesses: false)
                    }
                    if self.enableTimer {
                        // Smoothly restore normal menu bar metric after the 3s green aha-moment pulse.
                        self.workQueue.asyncAfter(deadline: .now() + 3.2) { [weak self] in
                            guard let self, !self.stateLock.withLock({ self.isShuttingDown }) else { return }
                            self.refreshAndPush(now: .now, forceProcesses: false)
                        }
                        // Auto-hide the completed hero panel cleanly after popover (10s) and page (25s) TTLs.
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
                    message: loc.text("已启动免密一键优化（深度缓存瘦身 + 系统维护）", "Started passwordless one-click optimization (deep cache sweep + maintenance)")
                )
            case .alreadyRunning:
                break
            case let .coolingDown(remaining):
                sendLog(
                    level: "debug",
                    message: loc.text("刚刚已完成优化（\(remaining)s 冷却中）", "Optimization recently finished (\(remaining)s cooldown)")
                )
            }

            let opts = currentOptions()
            let snap = currentSnapshot()
            let optState = optimizer.currentState(now: now)
            sendResponse(
                id: reqID,
                result: MacMonitorPresenter.pageDocument(
                    snapshot: snap,
                    options: opts,
                    supportsBarsBlock: currentSupportsBarsBlock(),
                    locale: loc,
                    optimization: optState,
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
                    now: now
                )
            )
            sendNotification(method: "host.ui.invalidate", params: ["target": "popover"])

        case "optimize-dismiss":
            optimizer.dismissBanner()
            let opts = currentOptions()
            let snap = currentSnapshot()
            let optState = optimizer.currentState(now: now)
            sendResponse(
                id: reqID,
                result: MacMonitorPresenter.pageDocument(
                    snapshot: snap,
                    options: opts,
                    supportsBarsBlock: currentSupportsBarsBlock(),
                    locale: loc,
                    optimization: optState,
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
                    now: now
                )
            )
            sendNotification(method: "host.ui.invalidate", params: ["target": "popover"])

        default:
            if actionID == "toggle-sort" {
                stateLock.withLock {
                    options.processSort = options.processSort == "memory" ? "cpu" : "memory"
                }
            }
            let opts = currentOptions()
            let snap: MacSystemSnapshot
            if collector.processSnapshotAge(now: now) < 5.0 {
                // Re-sort cached processes instantly with zero extra `ps` spawn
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
            let optState = optimizer.currentState(now: now)
            sendResponse(
                id: reqID,
                result: MacMonitorPresenter.pageDocument(
                    snapshot: snap,
                    options: opts,
                    supportsBarsBlock: currentSupportsBarsBlock(),
                    locale: loc,
                    optimization: optState,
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
                    now: now
                )
            )
            sendNotification(method: "host.ui.invalidate", params: ["target": "popover"])
        }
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

    private func startTimer() {
        stopTimer()
        let interval = currentOptions().refreshSeconds
        let source = DispatchSource.makeTimerSource(queue: workQueue)
        source.schedule(deadline: .now() + interval, repeating: interval, leeway: .milliseconds(250))
        source.setEventHandler { [weak self] in
            self?.refreshAndPush(now: .now, forceProcesses: false)
        }
        stateLock.withLock { timer = source }
        source.resume()
    }

    private func stopTimer() {
        let existing = stateLock.withLock { () -> DispatchSourceTimer? in
            let t = timer
            timer = nil
            return t
        }
        existing?.cancel()
    }

    public func refreshAndPush(now: Date = .now, forceProcesses: Bool = false) {
        guard !stateLock.withLock({ isShuttingDown }) else { return }
        let (opts, lastUI, loc) = stateLock.withLock { (options, lastUIRequestAt, locale) }

        let uiActive = now.timeIntervalSince(lastUI) <= max(15.0, opts.refreshSeconds * 4.0)
        let procAge = collector.processSnapshotAge(now: now)

        let mode: TelemetryCollectionMode
        if forceProcesses {
            mode = .withProcesses
        } else if uiActive {
            mode = procAge >= max(3.0, opts.refreshSeconds * 0.9) ? .withProcesses : .fast
        } else if opts.runawayProcessAlert {
            // Gentle 10-second background cadence for sustained runaway process detection
            mode = procAge >= 10.0 ? .withProcesses : .fast
        } else {
            mode = .fast
        }

        let snap = collector.collect(mode: mode, processSort: opts.processSort)
        stateLock.withLock {
            latestSnapshot = snap
            latestSnapshotAt = now
        }

        // Push live menu bar payload + trigger reactive UI updates.
        let optState = optimizer.currentState(now: now)
        sendNotification(
            method: "host.menubar.push",
            params: MacMonitorPresenter.menuBarPayload(
                snapshot: snap,
                options: opts,
                locale: loc,
                optimization: optState,
                now: now
            )
        )
        sendNotification(method: "host.ui.invalidate", params: ["target": "all"])

        // Evaluate objective quiet health alerts & sidebar badge.
        if let alert = MacMonitorPresenter.evaluatePrimaryAlert(snapshot: snap, options: opts, locale: loc) {
            sendNotification(method: "host.notify", params: [
                "title": alert.title,
                "body": alert.message,
                "tone": alert.tone,
                "dedupeKey": alert.dedupeKey,
                "cooldownSeconds": alert.cooldownSeconds,
            ])
            sendNotification(method: "host.badge", params: [
                "text": alert.badgeText,
                "tone": alert.tone,
                "ttlSeconds": 300,
            ])
        } else {
            sendNotification(method: "host.badge", params: [:])
        }
    }

    private func currentOptions() -> MonitorOptions {
        stateLock.withLock { options }
    }

    private func currentLocale() -> MonitorLocale {
        stateLock.withLock { locale }
    }

    private func currentSupportsBarsBlock() -> Bool {
        let ver = stateLock.withLock { hostVersion }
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
