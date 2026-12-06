import Darwin
import Foundation

/// Resident JSON-RPC 2.0 stdio server for `com.aibro.plugin.ai-tasks`.
/// Stdin stays responsive so `plugin.shutdown` is not blocked by a process probe.
public final class AITasksServer: @unchecked Sendable {
    public typealias LineWriter = @Sendable ([String: Any]) -> Void

    private let writeLock = NSLock()
    private let stateLock = NSLock()
    private let workQueue = DispatchQueue(label: "com.aibro.plugin.ai-tasks.work", qos: .utility)
    private let collector: any AgentProcessCollecting
    private let customWriter: LineWriter?
    private let enableTimer: Bool

    private var options = TaskOptions()
    private var latest = AITaskSnapshot.empty
    private var residentMemory: [Int32: ResidentMemory] = [:]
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
            refreshAndPush(now: now)
            if enableTimer {
                startTimer()
            }

        case "plugin.localeChanged":
            if let locale = params["locale"] as? String {
                stateLock.withLock { options.english = TaskPresenter.isEnglish(locale) }
            }
            pushCurrent(now: now)

        case "plugin.optionsChanged":
            stateLock.withLock { options.apply(raw: params) }
            if enableTimer {
                startTimer()
            }
            refreshAndPush(now: now)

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
                sendNotification(method: "host.menubar.push", params: TaskPresenter.menuBarPayload(snapshot: snapshot, options: current))
                sendNotification(method: "host.ui.invalidate", params: ["target": "popover"])
            }
            sendResponse(id: requestID, result: TaskPresenter.pageDocument(snapshot: snapshot, options: current))

        case "page.action":
            refreshAndPush(now: now)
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

    private func refreshAndPush(now: Date) {
        guard !stateLock.withLock({ isShuttingDown }) else { return }
        _ = collect(now: now)
        pushCurrent(now: now)
    }

    private func pushCurrent(now: Date) {
        let (snapshot, current) = stateLock.withLock { (latest, options) }
        _ = now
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
        }
        return stamped
    }

    private func startTimer() {
        stopTimer()
        let interval = stateLock.withLock { options.refreshSeconds }
        let source = DispatchSource.makeTimerSource(queue: workQueue)
        source.schedule(deadline: .now() + interval, repeating: interval, leeway: .milliseconds(250))
        source.setEventHandler { [weak self] in
            self?.refreshAndPush(now: .now)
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
