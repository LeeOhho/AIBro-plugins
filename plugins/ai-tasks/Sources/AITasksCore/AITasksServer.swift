import Darwin
import Foundation

/// Resident JSON-RPC 2.0 stdio server for `com.aibro.plugin.ai-tasks`.
/// Stdin stays responsive so `plugin.shutdown` is not blocked by a process probe.
public final class AITasksServer: @unchecked Sendable {
    public typealias LineWriter = @Sendable ([String: Any]) -> Void

    static let activePollInterval: TimeInterval = 3.0
    static let idlePollInterval: TimeInterval = 8.0
    static let activeGraceWindow: TimeInterval = 15.0

    private let writeLock = NSLock()
    private let stateLock = NSLock()
    private let workQueue = DispatchQueue(label: "com.aibro.plugin.ai-tasks.work", qos: .utility)
    private let collector: any AgentProcessCollecting
    private let customWriter: LineWriter?
    private let enableTimer: Bool

    private var options = TaskOptions()
    private var latest = AITaskSnapshot.empty
    private var residentMemory: [Int32: ResidentMemory] = [:]
    private var lastPushedFingerprint: TaskRenderFingerprint?
    private var lastActiveAt: Date?
    private var currentPollInterval: TimeInterval = 0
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

    public func handleMessageSync(_ message: [String: Any], now: Date = .now) {
        handleMessage(message, now: now)
    }

    /// Exposed for unit tests verifying deduplication and adaptive poll intervals.
    func pollOnceSync(now: Date = .now) {
        refreshAndPush(now: now, forcePush: false)
    }

    var scheduledPollInterval: TimeInterval {
        stateLock.withLock { currentPollInterval }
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
            }
            sendResponse(id: requestID, result: [
                "protocolVersion": 1,
                "pluginID": TaskPresenter.pluginID,
                "pluginVersion": TaskPresenter.pluginVersion,
                "capabilities": ["companion", "ui.page", "ui.popover", "host.events"],
            ])
            sendLog(level: "info", message: "AI 任务 v\(TaskPresenter.pluginVersion) 已就绪")
            refreshAndPush(now: now, forcePush: true)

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
            let current = stateLock.withLock { options }
            sendResponse(id: requestID, result: TaskPresenter.popoverDocument(snapshot: snapshot, options: current))

        case "page.render":
            let forceRefresh = (params["forceRefresh"] as? Bool) == true
            let snapshot = snapshotForUI(now: now, forceRefresh: forceRefresh)
            let current = stateLock.withLock { options }
            if forceRefresh {
                let fingerprint = TaskPresenter.fingerprint(snapshot: snapshot, options: current)
                stateLock.withLock { lastPushedFingerprint = fingerprint }
                sendNotification(method: "host.menubar.push", params: TaskPresenter.menuBarPayload(snapshot: snapshot, options: current))
                sendNotification(method: "host.ui.invalidate", params: ["target": "popover"])
                updateTimerCadence(now: now)
            }
            sendResponse(id: requestID, result: TaskPresenter.pageDocument(snapshot: snapshot, options: current))

        case "page.action":
            refreshAndPush(now: now, forcePush: true)
            let (snapshot, current) = stateLock.withLock { (latest, options) }
            sendResponse(id: requestID, result: TaskPresenter.pageDocument(snapshot: snapshot, options: current))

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
        if !forceRefresh, cached.collectedAt != .distantPast, now.timeIntervalSince(cached.collectedAt) <= 1 {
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

    private func pushCurrent(force: Bool) {
        let (snapshot, current, previous) = stateLock.withLock { (latest, options, lastPushedFingerprint) }
        let fingerprint = TaskPresenter.fingerprint(snapshot: snapshot, options: current)
        guard force || fingerprint != previous else { return }
        stateLock.withLock { lastPushedFingerprint = fingerprint }
        sendNotification(method: "host.menubar.push", params: TaskPresenter.menuBarPayload(snapshot: snapshot, options: current))
        sendNotification(method: "host.ui.invalidate", params: ["target": "all"])
    }

    @discardableResult
    private func collect(now: Date) -> AITaskSnapshot? {
        let showProject = stateLock.withLock { options.showProject }
        guard let snapshot = collector.collect(showProject: showProject) else { return nil }
        var memory = stateLock.withLock { residentMemory }
        let tasks = TaskSession.refineResident(tasks: snapshot.tasks, now: now, memory: &memory)
        let stamped = AITaskSnapshot(collectedAt: now, tasks: tasks)
        stateLock.withLock {
            residentMemory = memory
            latest = stamped
            if !tasks.isEmpty {
                lastActiveAt = now
            }
        }
        return stamped
    }

    private func desiredPollInterval(now: Date) -> TimeInterval {
        let (hasTasks, lastActive) = stateLock.withLock { (!latest.tasks.isEmpty, lastActiveAt) }
        if hasTasks { return Self.activePollInterval }
        if let lastActive, now.timeIntervalSince(lastActive) <= Self.activeGraceWindow {
            return Self.activePollInterval
        }
        return Self.idlePollInterval
    }

    private func updateTimerCadence(now: Date) {
        let target = desiredPollInterval(now: now)
        let shouldReschedule = stateLock.withLock { () -> Bool in
            guard !isShuttingDown else { return false }
            if currentPollInterval == target, (timer != nil || !enableTimer) {
                return false
            }
            currentPollInterval = target
            return enableTimer
        }
        guard shouldReschedule else { return }
        startTimer(interval: target)
    }

    private func startTimer(interval: TimeInterval) {
        stopTimer()
        let source = DispatchSource.makeTimerSource(queue: workQueue)
        source.schedule(deadline: .now() + interval, repeating: interval, leeway: .milliseconds(250))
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
