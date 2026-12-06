import AIBroDomain
import Darwin
import Foundation
import UsageEngine

private let kPluginID = UsageDeclarativePresenter.pluginID
private let kPluginVersion = UsageDeclarativePresenter.pluginVersion

private struct QueryRequest: Decodable {
    let params: UsageReadQuery
}

private struct CollectParams: Decodable {
    let scheduled: Bool?
}

private struct CollectRequest: Decodable {
    let params: CollectParams?
}

private struct SetEnabledParams: Decodable {
    let enabled: Bool
    let source: UsageSource
}

private struct SetEnabledRequest: Decodable {
    let params: SetEnabledParams
}

private struct AddRootParams: Decodable {
    let path: String
    let source: UsageSource
}

private struct AddRootRequest: Decodable {
    let params: AddRootParams
}

private struct RemoveRootParams: Decodable {
    let id: UUID
}

private struct RemoveRootRequest: Decodable {
    let params: RemoveRootParams
}

private struct SpeedSummariesParams: Decodable {
    let source: UsageSource?
    let since: Date
}

private struct SpeedSummariesRequest: Decodable {
    let params: SpeedSummariesParams
}

private struct LatestSpeedParams: Decodable {
    let source: UsageSource?
}

private struct LatestSpeedRequest: Decodable {
    let params: LatestSpeedParams?
}

private final class StdoutLineWriter: @unchecked Sendable {
    private let lock = NSLock()

    func writeRawJSON(_ data: Data) {
        var payload = data
        payload.append(0x0A)
        lock.withLock {
            FileHandle.standardOutput.write(payload)
        }
    }

    func writeJSONObject(_ object: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: []) else { return }
        writeRawJSON(data)
    }

    func writeEncodableResponse<T: Encodable>(id: Any, result: T) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let encodedResult = try? encoder.encode(result),
              let resultObj = try? JSONSerialization.jsonObject(with: encodedResult, options: [.fragmentsAllowed]) else {
            writeError(id: id, code: -32603, message: "failed to encode response")
            return
        }
        writeJSONObject([
            "jsonrpc": "2.0",
            "id": id,
            "result": resultObj,
        ])
    }

    func writeResponse(id: Any, result: Any) {
        writeJSONObject([
            "jsonrpc": "2.0",
            "id": id,
            "result": result,
        ])
    }

    func writeError(id: Any, code: Int, message: String) {
        writeJSONObject([
            "jsonrpc": "2.0",
            "id": id,
            "error": [
                "code": code,
                "message": message,
            ],
        ])
    }

    func writeNotification(method: String, params: [String: Any]) {
        writeJSONObject([
            "jsonrpc": "2.0",
            "method": method,
            "params": params,
        ])
    }
}

private actor LocalUsageCoordinator {
    private let writer: StdoutLineWriter
    private var monitor: UsageMonitor?
    private var locale: String = "zh-Hans"
    private var hostCapabilities: Set<String> = []
    private var options = LocalUsageOptions()
    private var activeWindow: UsageDashboardWindow = .hours24
    private var pageMode: LocalUsagePageMode = .overview
    private var banner: LocalUsageBanner?
    private var isRefreshing = false
    private var lastCollectedAt: Date = .distantPast
    private var lastPushedRevision: Int64 = -1
    private var hasPushedInitial = false
    private var backgroundLoop: Task<Void, Never>?
    private var isShuttingDown = false

    init(writer: StdoutLineWriter) {
        self.writer = writer
    }

    private func ensureMonitor(dataDirectory: String?) async throws -> UsageMonitor {
        if let existing = monitor { return existing }
        let rawDir = dataDirectory
            ?? ProcessInfo.processInfo.environment["AIBRO_PLUGIN_DATA_DIR"]
            ?? FileManager.default.temporaryDirectory.appendingPathComponent("aibro-local-usage", isDirectory: true).path
        let dirURL = URL(fileURLWithPath: rawDir, isDirectory: true).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let dbURL = dirURL.appendingPathComponent("usage.sqlite3")
        let created = try UsageMonitor(
            storageURL: dbURL,
            toolHome: FileManager.default.homeDirectoryForCurrentUser
        )
        await created.useDemandDrivenQueries()
        monitor = created
        return created
    }

    private func supportsBarsBlock() -> Bool {
        hostCapabilities.isEmpty || hostCapabilities.contains("ui.bars")
    }

    private func pushMenuBarAndInvalidate(target: String, summary: UsageDashboardSummary) {
        let payload = UsageDeclarativePresenter.menuBarPayload(
            summary: summary,
            options: options,
            locale: locale
        )
        writer.writeNotification(method: "host.menubar.push", params: payload)
        writer.writeNotification(method: "host.ui.invalidate", params: ["target": target])
        lastPushedRevision = summary.dataRevision
        hasPushedInitial = true
    }

    private func pushCurrentState(target: String = "all") async {
        guard !isShuttingDown, let owner = try? await ensureMonitor(dataDirectory: nil) else { return }
        if let summary = try? await owner.dashboardSummary(window: activeWindow) {
            pushMenuBarAndInvalidate(target: target, summary: summary)
        }
    }

    private func startBackgroundLoopIfNeeded() {
        guard backgroundLoop == nil, !isShuttingDown else { return }
        backgroundLoop = Task { [weak self] in
            guard let self else { return }
            // Fast initial warm-up collection so cold start populates UI quickly
            await self.runBackgroundCollection(force: true)
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(60))
                if Task.isCancelled { break }
                await self.runBackgroundCollection(force: false)
            }
        }
    }

    private func runBackgroundCollection(force: Bool) async {
        guard !isShuttingDown else { return }
        if !force, Date.now.timeIntervalSince(lastCollectedAt) < 45 {
            return
        }
        guard let owner = try? await ensureMonitor(dataDirectory: nil) else { return }
        var rounds = 0
        let maxRounds = force ? 6 : 2
        var latestSnap: UsageSnapshot?
        while rounds < maxRounds && !Task.isCancelled && !isShuttingDown {
            do {
                let snap = try await owner.collect(scheduled: !force && rounds == 0)
                latestSnap = snap
                lastCollectedAt = .now
                rounds += 1
                if snap.pendingSources.isEmpty { break }
            } catch {
                break
            }
        }
        if let summary = try? await owner.dashboardSummary(window: activeWindow) {
            let revChanged = summary.dataRevision != lastPushedRevision
            let finishedPending = latestSnap?.pendingSources.isEmpty == true
            if !hasPushedInitial || revChanged || finishedPending {
                pushMenuBarAndInvalidate(target: "all", summary: summary)
            }
        }
    }

    func shutdown() async {
        isShuttingDown = true
        backgroundLoop?.cancel()
        backgroundLoop = nil
        await monitor?.stopDiscovery()
    }

    func handleMessage(rawData: Data, object: [String: Any]) async {
        guard !isShuttingDown else { return }
        guard let method = object["method"] as? String else { return }
        let reqID = object["id"]
        let params = object["params"] as? [String: Any] ?? [:]

        switch method {
        case "plugin.shutdown":
            await shutdown()
            exit(0)

        case "plugin.cancel":
            return

        case "plugin.localeChanged":
            if let incoming = params["locale"] as? String, !incoming.isEmpty {
                locale = incoming
                await pushCurrentState(target: "all")
            }
            return

        case "plugin.optionsChanged":
            let prevDefault = options.defaultWindow
            options.apply(raw: params)
            if options.defaultWindow != prevDefault {
                activeWindow = options.defaultWindow
            }
            await pushCurrentState(target: "all")
            return

        default:
            break
        }

        guard let id = reqID else { return }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        do {
            switch method {
            case "plugin.handshake":
                if let incomingLocale = params["locale"] as? String, !incomingLocale.isEmpty {
                    locale = incomingLocale
                }
                if let caps = params["hostCapabilities"] as? [String] {
                    hostCapabilities = Set(caps)
                }
                if let rawOpts = params["options"] as? [String: Any] {
                    options.apply(raw: rawOpts)
                    activeWindow = options.defaultWindow
                }
                let dataDir = params["dataDirectory"] as? String
                let owner = try await ensureMonitor(dataDirectory: dataDir)
                writer.writeResponse(id: id, result: [
                    "protocolVersion": 1,
                    "pluginID": kPluginID,
                    "pluginVersion": kPluginVersion,
                    "capabilities": ["local.usage", "ui.page", "ui.popover", "host.events"],
                ])
                writer.writeNotification(method: "host.log", params: [
                    "level": "info",
                    "message": "AI用量 v\(kPluginVersion) 已就绪（默认窗口：\(activeWindow.rawValue)）",
                ])
                if let summary = try? await owner.dashboardSummary(window: activeWindow) {
                    pushMenuBarAndInvalidate(target: "all", summary: summary)
                }
                startBackgroundLoopIfNeeded()

            case "plugin.health":
                writer.writeResponse(id: id, result: ["ok": true])

            case "menubar.render":
                let owner = try await ensureMonitor(dataDirectory: nil)
                let summary = try await owner.dashboardSummary(window: activeWindow)
                let payload = UsageDeclarativePresenter.menuBarPayload(
                    summary: summary,
                    options: options,
                    locale: locale
                )
                writer.writeResponse(id: id, result: payload)

            case "popover.render":
                let owner = try await ensureMonitor(dataDirectory: nil)
                let summary = try await owner.dashboardSummary(window: activeWindow)
                let doc = UsageDeclarativePresenter.popoverDocument(
                    summary: summary,
                    locale: locale,
                    isRefreshing: isRefreshing
                )
                writer.writeResponse(id: id, result: doc)

            case "page.render":
                let owner = try await ensureMonitor(dataDirectory: nil)
                let summary = try await owner.dashboardSummary(window: activeWindow)
                let doc = UsageDeclarativePresenter.pageDocument(
                    summary: summary,
                    mode: pageMode,
                    locale: locale,
                    supportsBarsBlock: supportsBarsBlock(),
                    isRefreshing: isRefreshing,
                    banner: banner
                )
                writer.writeResponse(id: id, result: doc)

            case "page.action":
                let actionID = params["actionId"] as? String ?? ""
                let payload = params["payload"] as? [String: Any] ?? [:]
                let owner = try await ensureMonitor(dataDirectory: nil)
                let updatedDoc = try await handlePageAction(actionID: actionID, payload: payload, monitor: owner)
                writer.writeResponse(id: id, result: updatedDoc)

            // MARK: Legacy `usage.*` JSON-RPC methods (preserved for full host compatibility)

            case "usage.snapshot":
                let owner = try await ensureMonitor(dataDirectory: nil)
                let snap = try await owner.snapshot()
                writer.writeEncodableResponse(id: id, result: snap)

            case "usage.collect":
                let owner = try await ensureMonitor(dataDirectory: nil)
                let parsed = try? decoder.decode(CollectRequest.self, from: rawData)
                let snap = try await owner.collect(scheduled: parsed?.params?.scheduled ?? false)
                lastCollectedAt = .now
                writer.writeEncodableResponse(id: id, result: snap)
                if let rev = snap.dataRevision, rev != lastPushedRevision || !hasPushedInitial {
                    await pushCurrentState(target: "all")
                }

            case "usage.query":
                let owner = try await ensureMonitor(dataDirectory: nil)
                let parsed = try decoder.decode(QueryRequest.self, from: rawData)
                let snap = try await owner.query(parsed.params)
                writer.writeEncodableResponse(id: id, result: snap)

            case "usage.setEnabled":
                let owner = try await ensureMonitor(dataDirectory: nil)
                let parsed = try decoder.decode(SetEnabledRequest.self, from: rawData)
                let snap = try await owner.setEnabled(parsed.params.enabled, source: parsed.params.source)
                writer.writeEncodableResponse(id: id, result: snap)
                await pushCurrentState(target: "all")

            case "usage.addRoot":
                let owner = try await ensureMonitor(dataDirectory: nil)
                let parsed = try decoder.decode(AddRootRequest.self, from: rawData)
                let snap = try await owner.addRoot(URL(fileURLWithPath: parsed.params.path, isDirectory: true), source: parsed.params.source)
                writer.writeEncodableResponse(id: id, result: snap)
                await pushCurrentState(target: "all")

            case "usage.removeRoot":
                let owner = try await ensureMonitor(dataDirectory: nil)
                let parsed = try decoder.decode(RemoveRootRequest.self, from: rawData)
                let snap = try await owner.removeRoot(parsed.params.id)
                writer.writeEncodableResponse(id: id, result: snap)
                await pushCurrentState(target: "all")

            case "usage.reindex":
                let owner = try await ensureMonitor(dataDirectory: nil)
                let snap = try await owner.reindex()
                writer.writeEncodableResponse(id: id, result: snap)
                await pushCurrentState(target: "all")

            case "usage.speedSummaries":
                let owner = try await ensureMonitor(dataDirectory: nil)
                let parsed = try decoder.decode(SpeedSummariesRequest.self, from: rawData)
                let rows = try await owner.speedSummaries(source: parsed.params.source, since: parsed.params.since)
                writer.writeEncodableResponse(id: id, result: rows)

            case "usage.latestSpeedSample":
                let owner = try await ensureMonitor(dataDirectory: nil)
                let parsed = try? decoder.decode(LatestSpeedRequest.self, from: rawData)
                let row = try await owner.latestSpeedSample(source: parsed?.params?.source)
                writer.writeEncodableResponse(id: id, result: row)

            default:
                writer.writeError(id: id, code: -32601, message: "unsupported method: \(method)")
            }
        } catch {
            writer.writeError(id: id, code: -32000, message: error.localizedDescription)
        }
    }

    private func handlePageAction(
        actionID: String,
        payload: [String: Any],
        monitor: UsageMonitor
    ) async throws -> [String: Any] {
        let isEn = locale.lowercased().hasPrefix("en")
        switch actionID {
        case "window.24h":
            activeWindow = .hours24
            banner = nil
        case "window.7d":
            activeWindow = .days7
            banner = nil
        case "window.30d":
            activeWindow = .days30
            banner = nil
        case "view.sources":
            pageMode = .sources
            banner = nil
        case "view.overview":
            pageMode = .overview
            banner = nil
        case "banner.dismiss":
            banner = nil
        case "refresh":
            isRefreshing = true
            defer { isRefreshing = false }
            var rounds = 0
            while rounds < 6 {
                let snap = try await monitor.collect(scheduled: false)
                lastCollectedAt = .now
                rounds += 1
                if snap.pendingSources.isEmpty { break }
            }
            banner = nil
        case "source.toggle":
            if let rawSource = payload["source"] as? String,
               let source = UsageSource(rawValue: rawSource),
               let enabled = payload["enabled"] as? Bool {
                _ = try await monitor.setEnabled(enabled, source: source)
                if enabled {
                    _ = try? await monitor.collect(scheduled: false)
                    lastCollectedAt = .now
                }
            }
        case "root.add":
            let values = payload["values"] as? [String: Any] ?? payload
            let rawSource = (values["source"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let rawPath = (values["path"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard let source = UsageSource(rawValue: rawSource), !rawPath.isEmpty else {
                banner = LocalUsageBanner(
                    title: isEn ? "Invalid Folder" : "目录参数无效",
                    message: isEn ? "Select a tool and provide a valid local folder path." : "请选择目标工具并填写有效的本机目录路径。",
                    tone: "warning"
                )
                break
            }
            let expanded = NSString(string: rawPath).expandingTildeInPath
            do {
                _ = try await monitor.addRoot(URL(fileURLWithPath: expanded, isDirectory: true), source: source)
                _ = try? await monitor.collect(scheduled: false)
                lastCollectedAt = .now
                banner = LocalUsageBanner(
                    title: isEn ? "Folder Added" : "已添加目录",
                    message: "\(source.title): \(expanded)",
                    tone: "success"
                )
            } catch {
                banner = LocalUsageBanner(
                    title: isEn ? "Failed to Add Folder" : "添加目录失败",
                    message: error.localizedDescription,
                    tone: "warning"
                )
            }
        case "root.remove":
            if let rawID = payload["id"] as? String, let uuid = UUID(uuidString: rawID) {
                _ = try await monitor.removeRoot(uuid)
                banner = LocalUsageBanner(
                    title: isEn ? "Folder Removed" : "已移除自定义目录",
                    message: isEn ? "Removed from future scans." : "后续采集不再扫描该目录。",
                    tone: "neutral"
                )
            }
        case "reindex":
            _ = try await monitor.reindex()
            _ = try? await monitor.collect(scheduled: false)
            lastCollectedAt = .now
            banner = LocalUsageBanner(
                title: isEn ? "Reindex Started" : "已开始重新索引",
                message: isEn ? "Rebuilding local usage history incrementally." : "正在后台增量重建本机用量历史。",
                tone: "accent"
            )
        default:
            break
        }

        let summary = try await monitor.dashboardSummary(window: activeWindow)
        pushMenuBarAndInvalidate(target: "popover", summary: summary)
        return UsageDeclarativePresenter.pageDocument(
            summary: summary,
            mode: pageMode,
            locale: locale,
            supportsBarsBlock: supportsBarsBlock(),
            isRefreshing: isRefreshing,
            banner: banner
        )
    }
}

private struct SendableJSONBox: @unchecked Sendable {
    let value: [String: Any]
}

@main
struct LocalUsagePluginMain {
    static func main() async {
        let writer = StdoutLineWriter()
        let coordinator = LocalUsageCoordinator(writer: writer)

        let lineStream = AsyncStream<(Data, SendableJSONBox)> { continuation in
            let readerThread = Thread {
                while let line = readLine(strippingNewline: true) {
                    let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty,
                          let data = trimmed.data(using: .utf8),
                          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                        continue
                    }
                    if (obj["method"] as? String) == "plugin.shutdown" {
                        continuation.yield((data, SendableJSONBox(value: obj)))
                        break
                    }
                    continuation.yield((data, SendableJSONBox(value: obj)))
                }
                continuation.finish()
            }
            readerThread.name = "com.aibro.plugin.local-usage.stdin"
            readerThread.start()
        }

        for await (data, box) in lineStream {
            if (box.value["method"] as? String) == "plugin.shutdown" {
                await coordinator.shutdown()
                exit(0)
            }
            Task {
                await coordinator.handleMessage(rawData: data, object: box.value)
            }
        }
        await coordinator.shutdown()
    }
}
