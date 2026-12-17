import Darwin
import Foundation

/// Resident JSON-RPC 2.0 stdio server for `com.aibro.plugin.ai-tasks`.
/// Stdin stays responsive so `plugin.shutdown` and cached renders are never blocked by collection.
public final class AITasksServer: @unchecked Sendable {
    public typealias LineWriter = @Sendable ([String: Any]) -> Void

    static let activePollInterval: TimeInterval = 3.0
    static let idleHostPollInterval: TimeInterval = 8.0
    static let deepIdlePollInterval: TimeInterval = 15.0
    static let activeGraceWindow: TimeInterval = 15.0
    static let concurrencySampleInterval: TimeInterval = 30.0
    static let maxConcurrencySamples = 60

    private let writeLock = NSLock()
    private let stateLock = NSLock()
    private let workQueue = DispatchQueue(label: "com.aibro.plugin.ai-tasks.work", qos: .utility)
    private let collector: any AgentProcessCollecting
    private let customWriter: LineWriter?
    private let enableTimer: Bool

    private var options = TaskOptions()
    private var hostCapabilities = HostCapabilities.none
    private var activeFilter = TaskFilter.all
    private var menuFilter = TaskFilter.all
    private var latest = AITaskSnapshot.empty
    private var lastCompleted: ContinuousClock.Instant?
    private var pendingChanges = 0
    private var refreshQueued = false
    private static let freshness: TimeInterval = 1.5
    private var lifecycleState = TaskLifecycleState()
    private var concurrencyHistory: [Double] = []
    private var lastConcurrencySampleAt: Date = .distantPast
    private var lastPushedFingerprint: TaskRenderFingerprint?
    private var lastBadge: String?
    private var lastActiveAt: Date?
    private var currentPollInterval: TimeInterval = 0
    private var useHostClock = false
    private var timer: DispatchSourceTimer?
    private var isShuttingDown = false

    public init() {
        self.collector = AgentProcessCollector()
        self.customWriter = nil
        self.enableTimer = true
    }

    init(
        collector: any AgentProcessCollecting,
        writer: LineWriter? = nil,
        enableTimer: Bool = true
    ) {
        self.collector = collector
        self.customWriter = writer
        self.enableTimer = enableTimer
    }

    public func run() {
        while let line = readLine(strippingNewline: true) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty,
                  let data = trimmed.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                continue
            }
            let method = object["method"] as? String
            if method == "plugin.shutdown" {
                beginShutdown()
                break
            }
            enqueue(object)
        }
        beginShutdown()
    }

    // Sampling is serialized, but a menu read can use the last complete snapshot while
    // the next one is in progress. Never overtake a filter, locale or privacy change.
    func enqueue(_ message: [String: Any]) {
        let method = message["method"] as? String
        if (method == "menubar.render" || method == "popover.render"), let id = message["id"] {
            let (snapshot, current, caps, selection, completed, changes) = stateLock.withLock {
                (latest, options, hostCapabilities, menuFilter, lastCompleted, pendingChanges)
            }
            if let completed, changes == 0 {
                if method == "menubar.render" {
                    sendResponse(id: id, result: TaskPresenter.menuBarPayload(snapshot: snapshot, options: current))
                } else {
                    sendResponse(id: id, result: TaskPresenter.popoverDocument(
                        snapshot: snapshot, options: current, capabilities: caps, filter: selection
                    ))
                    if completed.duration(to: .now) > .seconds(Self.freshness) {
                        refreshIfStillNeeded(completed)
                    }
                }
                return
            }
        }
        let changes = method == "plugin.handshake" || method == "plugin.optionsChanged"
            || method == "plugin.localeChanged" || method == "page.action"
        if changes { stateLock.withLock { pendingChanges += 1 } }
        let box = UncheckedJSONBox(message)
        workQueue.async { [weak self] in
            guard let self else { return }
            defer { if changes { stateLock.withLock { pendingChanges -= 1 } } }
            handleMessage(box.value)
        }
    }

    private func refreshIfStillNeeded(_ completed: ContinuousClock.Instant) {
        let enqueue = stateLock.withLock {
            guard !refreshQueued, lastCompleted == completed, !isShuttingDown else { return false }
            refreshQueued = true
            return true
        }
        guard enqueue else { return }
        workQueue.async { [weak self] in
            guard let self else { return }
            let stale = stateLock.withLock {
                refreshQueued = false
                return lastCompleted == completed
            }
            if stale { refreshAndPush(now: .now, forcePush: false) }
        }
    }

    public func handleMessageSync(_ message: [String: Any], now: Date = .now) {
        handleMessage(message, now: now)
    }

    /// Exposed for unit tests verifying deduplication, lifecycle transitions, and 3-tier poll cadence.
    func pollOnceSync(now: Date = .now) {
        refreshAndPush(now: now, forcePush: false)
    }

    var scheduledPollInterval: TimeInterval {
        stateLock.withLock { currentPollInterval }
    }

    var negotiatedCapabilities: HostCapabilities {
        stateLock.withLock { hostCapabilities }
    }

    private func beginShutdown() {
        stateLock.withLock { isShuttingDown = true }
        stopTimer()
    }

    private func handleMessage(_ message: [String: Any], now: Date = .now) {
        guard !stateLock.withLock({ isShuttingDown }) else { return }
        guard let method = message["method"] as? String else { return }
        let requestID = message["id"]
        let params = message["params"] as? [String: Any] ?? [:]

        switch method {
        case "plugin.handshake":
            stateLock.withLock {
                if let locale = params["locale"] as? String {
                    options.english = TaskPresenter.isEnglish(locale)
                }
                if let raw = params["options"] as? [String: Any] {
                    options.apply(raw: raw)
                }
                if let rawCaps = params["hostCapabilities"] as? [String] {
                    hostCapabilities = HostCapabilities(rawList: rawCaps)
                    useHostClock = rawCaps.contains("host.schedule.live")
                }
            }
            sendResponse(id: requestID, result: [
                "protocolVersion": 1,
                "pluginID": TaskPresenter.pluginID,
                "pluginVersion": TaskPresenter.pluginVersion,
                "capabilities": ["companion", "ui.page", "ui.popover", "host.events"],
            ])
            sendLog(level: "info", message: "AI 任务 v\(TaskPresenter.pluginVersion) 已就绪")
            refreshAndPush(now: now, forcePush: true)

        case "plugin.scheduleTick":
            guard stateLock.withLock({ useHostClock }) else { return }
            refreshAndPush(now: now, forcePush: false)
            sendResponse(id: requestID, result: ["status": "ok"])

        case "plugin.localeChanged":
            if let locale = params["locale"] as? String {
                stateLock.withLock { options.english = TaskPresenter.isEnglish(locale) }
            }
            pushCurrent(force: true)

        case "plugin.optionsChanged":
            stateLock.withLock { options.apply(raw: params) }
            refreshAndPush(now: now, forcePush: true)

        case "menubar.render":
            let (snapshot, current) = stateLock.withLock { (latest, options) }
            sendResponse(id: requestID, result: TaskPresenter.menuBarPayload(snapshot: snapshot, options: current))

        case "popover.render":
            let snapshot = snapshotForUI(now: now)
            let (current, caps, selection) = stateLock.withLock { (options, hostCapabilities, menuFilter) }
            sendResponse(
                id: requestID,
                result: TaskPresenter.popoverDocument(snapshot: snapshot, options: current, capabilities: caps, filter: selection)
            )

        case "page.render":
            let forceRefresh = (params["forceRefresh"] as? Bool) == true
            let snapshot = snapshotForUI(now: now, forceRefresh: forceRefresh)
            let (current, caps, filter, history, previousFP) = stateLock.withLock {
                (options, hostCapabilities, activeFilter, concurrencyHistory, lastPushedFingerprint)
            }
            if forceRefresh {
                let fp = TaskPresenter.fingerprint(
                    snapshot: snapshot,
                    options: current,
                    capabilities: caps,
                    filter: filter,
                    concurrencyHistory: history
                )
                if fp != previousFP {
                    stateLock.withLock { lastPushedFingerprint = fp }
                    if caps.instrument { pushBadge(snapshot, english:current.english) }
                    sendNotification(method: "host.menubar.push", params: TaskPresenter.menuBarPayload(snapshot: snapshot, options: current))
                    sendNotification(method: "host.ui.invalidate", params: ["target": "popover"])
                }
                updateTimerCadence(now: now)
            }
            sendResponse(
                id: requestID,
                result: TaskPresenter.pageDocument(
                    snapshot: snapshot,
                    options: current,
                    capabilities: caps,
                    filter: filter,
                    concurrencyHistory: history
                )
            )

        case "page.action":
            let actionID = (params["actionId"] as? String) ?? (params["actionID"] as? String) ?? (params["id"] as? String) ?? ""
            let inMenu = actionID.hasPrefix("menu.filter:")
            let prefix = inMenu ? "menu.filter:" : "filter:"
            if actionID.hasPrefix(prefix), let selected = TaskFilter(rawValue: String(actionID.dropFirst(prefix.count))),
               !inMenu || selected != .analysis {
                stateLock.withLock {
                    if inMenu { menuFilter = selected } else { activeFilter = selected }
                }
                let snapshot = snapshotForUI(now: now)
                let (current, caps, filter, history) = stateLock.withLock {
                    (options, hostCapabilities, activeFilter, concurrencyHistory)
                }
                sendResponse(
                    id: requestID,
                    result: TaskPresenter.pageDocument(
                        snapshot: snapshot,
                        options: current,
                        capabilities: caps,
                        filter: filter,
                        concurrencyHistory: history
                    )
                )
                return
            }
            refreshAndPush(now: now, forcePush: true)
            let (snapshot, current, caps, filter, history) = stateLock.withLock {
                (latest, options, hostCapabilities, activeFilter, concurrencyHistory)
            }
            sendResponse(
                id: requestID,
                result: TaskPresenter.pageDocument(
                    snapshot: snapshot,
                    options: current,
                    capabilities: caps,
                    filter: filter,
                    concurrencyHistory: history
                )
            )

        case "plugin.shutdown":
            beginShutdown()

        default:
            if let requestID {
                sendError(id: requestID, code: -32601, message: "不支持的方法：\(method)")
            }
        }
    }

    private func snapshotForUI(now: Date, forceRefresh: Bool = false) -> AITaskSnapshot {
        let cached = stateLock.withLock { latest }
        if !forceRefresh, cached.collectedAt != .distantPast, now.timeIntervalSince(cached.collectedAt) <= Self.freshness {
            return cached
        }
        return collect(now: now) ?? cached
    }

    private func refreshAndPush(now: Date, forcePush: Bool) {
        guard !stateLock.withLock({ isShuttingDown }) else { return }
        _ = collect(now: now)
        pushCurrent(force: forcePush)
        updateTimerCadence(now: now)
    }

    private func pushBadge(_ snapshot: AITaskSnapshot, english: Bool) {
        let count = snapshot.tasks.filter { TaskFilter.attention.matches($0.phase) }.count
        let label = count == 0 ? "" : (english ? "Check \(count)" : "待处理 \(count)")
        let changed = stateLock.withLock {
            guard label != lastBadge else { return false }
            lastBadge = label
            return true
        }
        if changed {
            sendNotification(method: "host.badge", params: label.isEmpty ? [:] : ["text":label,"tone":"warning"])
        }
    }

    private func pushCurrent(force: Bool) {
        let (snapshot, current, caps, filter, history, previous) = stateLock.withLock {
            (latest, options, hostCapabilities, activeFilter, concurrencyHistory, lastPushedFingerprint)
        }
        let fingerprint = TaskPresenter.fingerprint(
            snapshot: snapshot,
            options: current,
            capabilities: caps,
            filter: filter,
            concurrencyHistory: history
        )
        guard force || fingerprint != previous else { return }
        stateLock.withLock { lastPushedFingerprint = fingerprint }
        if caps.instrument { pushBadge(snapshot, english:current.english) }
        sendNotification(method: "host.menubar.push", params: TaskPresenter.menuBarPayload(snapshot: snapshot, options: current))
        sendNotification(method: "host.ui.invalidate", params: ["target": "all"])
    }

    @discardableResult
    private func collect(now: Date) -> AITaskSnapshot? {
        let showProject = stateLock.withLock { options.showProject }
        guard let snapshot = collector.collect(showProject: showProject) else { return nil }
        var state = stateLock.withLock { lifecycleState }
        let tasks = TaskSession.refineLifecycle(tasks: snapshot.tasks, now: now, state: &state)
        var stamped = AITaskSnapshot(
            collectedAt: now,
            tasks: tasks,
            hasOpenAIHosts: snapshot.hasOpenAIHosts
        )
        let activeCount = Double(tasks.filter { $0.phase != .done }.count)
        stateLock.withLock {
            lifecycleState = state
            if hostCapabilities.instrument { stamped.observe(after: latest) }
            latest = stamped
            lastCompleted = .now
            if !tasks.isEmpty {
                lastActiveAt = now
            }
            if activeCount > 0 || !concurrencyHistory.isEmpty {
                let countChanged = concurrencyHistory.last != activeCount
                let intervalElapsed = now.timeIntervalSince(lastConcurrencySampleAt) >= Self.concurrencySampleInterval
                if countChanged || intervalElapsed {
                    concurrencyHistory.append(activeCount)
                    if concurrencyHistory.count > Self.maxConcurrencySamples {
                        concurrencyHistory.removeFirst(concurrencyHistory.count - Self.maxConcurrencySamples)
                    }
                    lastConcurrencySampleAt = now
                }
            }
            if menuFilter != .all, !tasks.contains(where: { menuFilter.matches($0.phase) }) {
                menuFilter = .all
            }
            if activeFilter != .all, !tasks.contains(where: { activeFilter.matches($0.phase) }) {
                activeFilter = .all
            }
        }
        return stamped
    }

    private func desiredPollInterval(now: Date) -> TimeInterval {
        let (hasTasks, hasHosts, lastActive) = stateLock.withLock {
            (!latest.tasks.isEmpty, latest.hasOpenAIHosts, lastActiveAt)
        }
        if hasTasks { return Self.activePollInterval }
        if let lastActive, now.timeIntervalSince(lastActive) <= Self.activeGraceWindow {
            return Self.activePollInterval
        }
        return hasHosts ? Self.idleHostPollInterval : Self.deepIdlePollInterval
    }

    private func updateTimerCadence(now: Date) {
        let target = desiredPollInterval(now: now)
        let shouldReschedule = stateLock.withLock { () -> Bool in
            guard !isShuttingDown else { return false }
            if currentPollInterval == target, (useHostClock || timer != nil || !enableTimer) {
                return false
            }
            currentPollInterval = target
            return enableTimer
        }
        guard shouldReschedule else { return }
        if stateLock.withLock({ useHostClock }) {
            sendNotification(method: "host.schedule.live", params: ["seconds": target])
        } else {
            startTimer(interval: target)
        }
    }

    private func startTimer(interval: TimeInterval) {
        stopTimer()
        let leeway: DispatchTimeInterval = interval >= Self.deepIdlePollInterval
            ? .seconds(2)
            : (interval >= Self.idleHostPollInterval ? .seconds(1) : .milliseconds(250))
        let source = DispatchSource.makeTimerSource(queue: workQueue)
        source.schedule(deadline: .now() + interval, repeating: interval, leeway: leeway)
        source.setEventHandler { [weak self] in
            self?.refreshAndPush(now: .now, forcePush: false)
        }
        stateLock.withLock { timer = source }
        source.resume()
    }

    private func stopTimer() {
        let existing = stateLock.withLock { () -> DispatchSourceTimer? in
            let current = timer
            timer = nil
            return current
        }
        existing?.cancel()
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
