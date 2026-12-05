import Darwin
import Foundation

/// Resident JSON-RPC 2.0 stdio server for `com.aibro.plugin.mac-monitor`.
final class MacMonitorServer: @unchecked Sendable {
    private let writeLock = NSLock()
    private let stateLock = NSLock()
    private let collector = MacTelemetryCollector()

    private var options = MonitorOptions()
    private var latestSnapshot: MacSystemSnapshot
    private var timer: DispatchSourceTimer?
    private var isShuttingDown = false

    init() {
        latestSnapshot = collector.collect(processSort: "cpu")
    }

    func run() {
        while let line = readLine(strippingNewline: true) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty,
                  let data = trimmed.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                continue
            }
            handleMessage(obj)
            if stateLock.withLock({ isShuttingDown }) {
                break
            }
        }
        stopTimer()
    }

    private func handleMessage(_ msg: [String: Any]) {
        guard let method = msg["method"] as? String else { return }
        let reqID = msg["id"]
        let params = msg["params"] as? [String: Any] ?? [:]

        switch method {
        case "plugin.handshake":
            if let opts = params["options"] as? [String: Any] {
                stateLock.withLock { options.apply(raw: opts) }
            }
            let result: [String: Any] = [
                "protocolVersion": 1,
                "pluginID": MacMonitorPresenter.pluginID,
                "pluginVersion": "1.0.0",
                "capabilities": ["companion", "ui.page", "ui.popover", "host.events"],
            ]
            sendResponse(id: reqID, result: result)
            sendLog(level: "info", message: "Mac 状态监控已就绪（采样间隔 \(Int(currentOptions().refreshSeconds))s）")
            refreshAndPush()
            startTimer()

        case "plugin.optionsChanged":
            stateLock.withLock { options.apply(raw: params) }
            let opts = currentOptions()
            sendLog(level: "info", message: "配置已更新：菜单栏=\(opts.menuBarMetric)，采样=\(Int(opts.refreshSeconds))s，排序=\(opts.processSort)")
            startTimer()
            refreshAndPush()

        case "menubar.render":
            let snap = currentSnapshot()
            let opts = currentOptions()
            sendResponse(id: reqID, result: MacMonitorPresenter.menuBarPayload(snapshot: snap, options: opts))

        case "popover.render":
            let opts = currentOptions()
            let snap = collector.collect(processSort: opts.processSort)
            stateLock.withLock { latestSnapshot = snap }
            sendResponse(id: reqID, result: MacMonitorPresenter.popoverDocument(snapshot: snap, options: opts))

        case "page.render":
            let opts = currentOptions()
            let snap = collector.collect(processSort: opts.processSort)
            stateLock.withLock { latestSnapshot = snap }
            sendResponse(id: reqID, result: MacMonitorPresenter.pageDocument(snapshot: snap, options: opts))

        case "page.action":
            let actionID = params["actionId"] as? String ?? ""
            if actionID == "toggle-sort" {
                stateLock.withLock {
                    options.processSort = options.processSort == "memory" ? "cpu" : "memory"
                }
            }
            let opts = currentOptions()
            let snap = collector.collect(processSort: opts.processSort)
            stateLock.withLock { latestSnapshot = snap }
            sendResponse(id: reqID, result: MacMonitorPresenter.pageDocument(snapshot: snap, options: opts))
            sendNotification(method: "host.ui.invalidate", params: ["target": "popover"])

        case "plugin.shutdown":
            stateLock.withLock { isShuttingDown = true }
            stopTimer()

        default:
            if let reqID {
                sendError(id: reqID, code: -32601, message: "不支持的方法：\(method)")
            }
        }
    }

    private func startTimer() {
        stopTimer()
        let interval = currentOptions().refreshSeconds
        let source = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        source.schedule(deadline: .now() + interval, repeating: interval, leeway: .milliseconds(250))
        source.setEventHandler { [weak self] in
            self?.refreshAndPush()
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

    private func refreshAndPush() {
        guard !stateLock.withLock({ isShuttingDown }) else { return }
        let opts = currentOptions()
        let snap = collector.collect(processSort: opts.processSort)
        stateLock.withLock { latestSnapshot = snap }

        // Push live menu bar payload + trigger reactive UI updates.
        sendNotification(
            method: "host.menubar.push",
            params: MacMonitorPresenter.menuBarPayload(snapshot: snap, options: opts)
        )
        sendNotification(method: "host.ui.invalidate", params: ["target": "all"])

        // Evaluate quiet health alerts & sidebar badge.
        var alertBadge: [String: Any]?
        if opts.lowBatteryAlert,
           let lowBT = snap.bluetoothDevices.first(where: { ($0.batteryPercent ?? 100) < 20 }),
           let pct = lowBT.batteryPercent {
            alertBadge = ["text": "低电", "tone": "warning", "ttlSeconds": 300]
            sendNotification(method: "host.notify", params: [
                "title": "蓝牙设备电量低",
                "body": "\(lowBT.name) 当前电量 \(pct)%",
                "tone": "warning",
                "dedupeKey": "bt-low-\(lowBT.name)",
                "cooldownSeconds": 1800,
            ])
        } else if opts.lowDiskAlert,
                  let rootDisk = snap.disks.first,
                  rootDisk.freeFraction < 0.10 {
            alertBadge = ["text": "空间低", "tone": "critical", "ttlSeconds": 300]
            sendNotification(method: "host.notify", params: [
                "title": "系统磁盘空间不足",
                "body": "\(rootDisk.name) 仅剩 \(MacMonitorPresenter.formatBytes(rootDisk.availableBytes))",
                "tone": "critical",
                "dedupeKey": "disk-low-\(rootDisk.mountPath)",
                "cooldownSeconds": 3600,
            ])
        }
        sendNotification(method: "host.badge", params: alertBadge ?? [:])
    }

    private func currentOptions() -> MonitorOptions {
        stateLock.withLock { options }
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
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: []) else { return }
        var line = data
        line.append(0x0A)
        writeLock.withLock {
            FileHandle.standardOutput.write(line)
        }
    }
}

setbuf(stdout, nil)
let server = MacMonitorServer()
server.run()
