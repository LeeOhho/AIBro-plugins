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

    func writeRequest(id: String, method: String, params: [String: Any]) {
        writeJSONObject([
            "jsonrpc": "2.0",
            "id": id,
            "method": method,
            "params": params,
        ])
    }
}

private struct SendableJSONBox: @unchecked Sendable {
    let value: [String: Any]
}

private struct SummaryCacheKey: Hashable {
    let window: UsageDashboardWindow
    let source: UsageSource?
    let includeProjects: Bool
}

private actor LocalUsageCoordinator {
    private let writer: StdoutLineWriter
    private var monitor: UsageMonitor?
    private var dashboardReader: UsageDashboardReader?
    private var locale: String = "zh-Hans"
    private var hostVersion: String?
    private var hostCapabilities: Set<String> = []
    private var options = LocalUsageOptions()
    private var activeWindow: UsageDashboardWindow = .hours24
    private var focusedTool: UsageSource?
    private var modelsExpanded = false
    private var distributionMode: UsageDistributionMode = .tools
    /// Remembered in the plugin's own data directory: plugin-visual-spec §4.1.3
    /// forbids exposing the period as an optionsSchema default, so the in-page
    /// switcher has to persist the last choice itself.
    private var preferencesURL: URL?
    private var isRefreshing = false
    private var scanState: UsageScanVisualState = .idle
    private var completedLockTask: Task<Void, Never>?
    private var prewarmTask: Task<Void, Never>?
    private var usesHostSchedule = false
    private var lastCollectedAt: Date = .distantPast
    private var lastUserInteractionAt: Date = .distantPast
    private var lastPushedRevision: Int64 = -1
    private var lastMenuBarSignature: String?
    private var lastInvalidateAt: Date = .distantPast
    private var hadPendingSources = false
    private var hasPushedInitial = false
    private var backgroundLoop: Task<Void, Never>?
    private var isShuttingDown = false
    private var nextHostRequestSeq: Int64 = 0
    private var pendingHostResponses: [String: CheckedContinuation<SendableJSONBox?, Never>] = [:]
    private var summaryCache: [SummaryCacheKey: (summary: UsageDashboardSummary, cachedAt: Date)] = [:]
    private var cacheEpoch: Int64 = 0
    private let summaryCacheTTL: TimeInterval = 15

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
        preferencesURL = dirURL.appendingPathComponent("preferences.v1.json")
        let dbURL = dirURL.appendingPathComponent("usage.sqlite3")
        let created = try UsageMonitor(
            storageURL: dbURL,
            toolHome: FileManager.default.homeDirectoryForCurrentUser
        )
        await created.useDemandDrivenQueries()
        monitor = created
        // Open independent WAL read-only connection after schema/WAL initialization so UI reads
        // never wait behind `UsageMonitor.collect()`.
        dashboardReader = try? UsageDashboardReader(storageURL: dbURL)
        return created
    }

    private func supportsBarsBlock() -> Bool {
        hostCapabilities.isEmpty || hostCapabilities.contains("ui.bars")
    }

    /// Persists the period the user last picked asynchronously so tab switches never block on atomic fsync.
    private func persistActiveWindow() {
        guard let url = preferencesURL else { return }
        let payload: [String: Any] = ["activeWindow": activeWindow.rawValue]
        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]) else { return }
        Task.detached(priority: .utility) {
            try? data.write(to: url, options: [.atomic])
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        }
    }

    /// Reads back the remembered period; anything unreadable falls back to the
    /// caller's default instead of failing the handshake.
    private func restoredActiveWindow(fallback: UsageDashboardWindow) -> UsageDashboardWindow {
        guard let url = preferencesURL,
              let data = try? Data(contentsOf: url),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let raw = root["activeWindow"] as? String,
              let parsed = UsageDashboardWindow(rawValue: raw) else {
            return fallback
        }
        return parsed
    }

    private func invalidateSummaryCache() {
        cacheEpoch &+= 1
        summaryCache.removeAll(keepingCapacity: true)
    }

    private func cachedSummary(
        monitor: UsageMonitor,
        window: UsageDashboardWindow,
        source: UsageSource?,
        includeProjects: Bool = false,
        bypassCache: Bool = false
    ) async throws -> UsageDashboardSummary {
        let key = SummaryCacheKey(window: window, source: source, includeProjects: includeProjects)
        let now = Date.now
        if !bypassCache,
           let cached = summaryCache[key],
           now.timeIntervalSince(cached.cachedAt) < summaryCacheTTL {
            return cached.summary
        }
        let readEpoch = cacheEpoch
        let fresh: UsageDashboardSummary
        if let reader = dashboardReader {
            fresh = try await reader.dashboardSummary(
                window: window,
                source: source,
                includeProjects: includeProjects,
                now: now
            )
        } else {
            fresh = try await monitor.dashboardSummary(
                window: window,
                source: source,
                includeProjects: includeProjects,
                now: now
            )
        }
        if readEpoch == cacheEpoch {
            summaryCache[key] = (fresh, Date.now)
        }
        return fresh
    }

    /// Pre-warms the other 2 time windows (`24h` / `7d` / `30d`) on the WAL read-only connection so
    /// switching periods in the popover or main page hits in-memory cache immediately (~0.01ms).
    private func scheduleSiblingWindowPrewarm() {
        guard !isShuttingDown, let reader = dashboardReader else { return }
        prewarmTask?.cancel()
        let targets = UsageDashboardWindow.allCases.filter { $0 != activeWindow }
        let readEpoch = cacheEpoch
        prewarmTask = Task(priority: .utility) { [weak self] in
            for window in targets {
                if Task.isCancelled { return }
                guard let self else { return }
                let alreadyWarm = await self.isSummaryCached(window: window)
                if alreadyWarm { continue }
                if let summary = try? await reader.dashboardSummary(
                    window: window,
                    source: nil,
                    includeProjects: false,
                    now: Date.now
                ) {
                    await self.storePrewarmedSummary(summary, for: window, epoch: readEpoch)
                }
            }
        }
    }

    private func isSummaryCached(window: UsageDashboardWindow) -> Bool {
        let key = SummaryCacheKey(window: window, source: nil, includeProjects: false)
        guard let cached = summaryCache[key] else { return false }
        return Date.now.timeIntervalSince(cached.cachedAt) < summaryCacheTTL
    }

    private func storePrewarmedSummary(_ summary: UsageDashboardSummary, for window: UsageDashboardWindow, epoch: Int64) {
        guard !isShuttingDown, epoch == cacheEpoch else { return }
        let key = SummaryCacheKey(window: window, source: nil, includeProjects: false)
        summaryCache[key] = (summary, Date.now)
    }

    private func responseIDString(from raw: Any?) -> String? {
        if let str = raw as? String { return str }
        if let num = raw as? Int { return String(num) }
        if let num = raw as? Int64 { return String(num) }
        return nil
    }

    private func sendHostRequest(
        method: String,
        params: [String: Any],
        timeoutMs: Int = 2_000
    ) async -> [String: Any]? {
        guard !isShuttingDown else { return nil }
        nextHostRequestSeq += 1
        let reqID = "host-req-\(nextHostRequestSeq)"
        let box: SendableJSONBox? = await withCheckedContinuation { continuation in
            pendingHostResponses[reqID] = continuation
            writer.writeRequest(id: reqID, method: method, params: params)
            Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(timeoutMs))
                await self?.timeoutHostRequest(id: reqID)
            }
        }
        return box?.value
    }

    private func timeoutHostRequest(id: String) {
        if let continuation = pendingHostResponses.removeValue(forKey: id) {
            continuation.resume(returning: nil)
        }
    }

    private func resolveHostResponse(id: String, object: [String: Any]) {
        guard let continuation = pendingHostResponses.removeValue(forKey: id) else { return }
        if let result = object["result"] as? [String: Any] {
            continuation.resume(returning: SendableJSONBox(value: result))
        } else {
            continuation.resume(returning: nil)
        }
    }

    private func pushMenuBarIfChanged(summary: UsageDashboardSummary, force: Bool = false) {
        let payload = UsageDeclarativePresenter.menuBarPayload(
            summary: summary,
            options: options,
            locale: locale,
            scanState: scanState
        )
        let signature = UsageDeclarativePresenter.menuBarSignature(for: payload)
        if force || signature != lastMenuBarSignature {
            writer.writeNotification(method: "host.menubar.push", params: payload)
            lastMenuBarSignature = signature
        }
        lastPushedRevision = summary.dataRevision
        hasPushedInitial = true
    }

    private func notifyInvalidate(target: String, minInterval: TimeInterval = 0) {
        let now = Date.now
        if minInterval > 0, now.timeIntervalSince(lastInvalidateAt) < minInterval {
            return
        }
        lastInvalidateAt = now
        writer.writeNotification(method: "host.ui.invalidate", params: ["target": target])
    }

    private func pushMenuBarAndInvalidate(
        target: String,
        summary: UsageDashboardSummary,
        forceMenuBar: Bool = false,
        minInvalidateInterval: TimeInterval = 0
    ) {
        pushMenuBarIfChanged(summary: summary, force: forceMenuBar)
        notifyInvalidate(target: target, minInterval: minInvalidateInterval)
    }

    private func pushCurrentState(target: String = "all", forceMenuBar: Bool = false) async {
        guard !isShuttingDown, let owner = try? await ensureMonitor(dataDirectory: nil) else { return }
        if let summary = try? await cachedSummary(monitor: owner, window: activeWindow, source: nil) {
            pushMenuBarAndInvalidate(target: target, summary: summary, forceMenuBar: forceMenuBar)
        }
    }

    private func startSchedulerOrFallbackLoop() {
        guard !isShuttingDown, backgroundLoop == nil else { return }
        if hostCapabilities.contains("host.schedule") {
            usesHostSchedule = true
            backgroundLoop = Task { [weak self] in
                // Yield briefly so cold-start `menubar.render` / `popover.render` / `page.render`
                // return immediately from SQLite without waiting behind disk scanning.
                try? await Task.sleep(for: .milliseconds(350))
                guard !Task.isCancelled, let self else { return }
                await self.reconcileHostScheduleAndWarmCollect()
            }
            return
        }

        // Legacy host (< v2.0.0) fallback: self-managed 180s loop.
        backgroundLoop = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(1_200))
            guard !Task.isCancelled, let self else { return }
            await self.waitForInteractionQuietWindow()
            guard !Task.isCancelled else { return }
            await self.runBackgroundCollection(force: true)
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(180))
                if Task.isCancelled { break }
                await self.runBackgroundCollection(force: false)
            }
        }
    }

    /// Gives the user a short quiet window right after waking `on-demand` so heavy disk crawling does not
    /// compete for CPU/SSD I/O during initial popover inspection and period switching (capped at 3s).
    private func waitForInteractionQuietWindow() async {
        let deadline = Date.now.addingTimeInterval(3.0)
        while !Task.isCancelled && !isShuttingDown {
            let sinceInteraction = Date.now.timeIntervalSince(lastUserInteractionAt)
            if sinceInteraction >= 0.9 || Date.now >= deadline {
                return
            }
            let waitMs = max(120, min(600, Int((0.9 - sinceInteraction) * 1_000.0)))
            try? await Task.sleep(for: .milliseconds(waitMs))
        }
    }

    private func reconcileHostScheduleAndWarmCollect() async {
        guard !isShuttingDown else { return }
        let scheduleID = "usage-periodic-collect"
        var existingFound = false
        var missedSlots = 0

        // Phase 1 (at +350ms, pure IPC): query `host.schedule.list` BEFORE `host.schedule.set` so an
        // already-registered schedule preserves its `lastFiredAt` and `missedSlots` bookkeeping.
        if let listResult = await sendHostRequest(method: "host.schedule.list", params: [:]),
           let items = listResult["items"] as? [[String: Any]],
           let existing = items.first(where: { ($0["id"] as? String) == scheduleID }) {
            existingFound = true
            missedSlots = (existing["missedSlots"] as? Int) ?? 0
        }

        if !existingFound {
            writer.writeRequest(
                id: "sched-set-usage-periodic",
                method: "host.schedule.set",
                params: [
                    "id": scheduleID,
                    "kind": "interval",
                    "everySeconds": 180,
                ]
            )
        }

        guard !isShuttingDown, let owner = try? await ensureMonitor(dataDirectory: nil) else { return }
        let summary = try? await cachedSummary(monitor: owner, window: activeWindow, source: nil)
        let checkedAt = summary?.lastCheckedAt
        let isFresh = checkedAt.map { Date.now.timeIntervalSince($0) < 90 } ?? false
        let hasPending = summary?.sources.contains(where: { $0.enabled && $0.pending == true }) ?? false

        if missedSlots > 0 || !isFresh || hasPending {
            // Phase 2: defer heavy disk scanning past the initial interaction window (~1.2s total).
            try? await Task.sleep(for: .milliseconds(850))
            await waitForInteractionQuietWindow()
            guard !Task.isCancelled, !isShuttingDown else { return }
            let rounds: Int
            if checkedAt == nil || hasPending {
                rounds = 6
            } else if missedSlots > 1 {
                rounds = 4
            } else {
                rounds = 2
            }
            await runBackgroundCollection(force: true, maxRounds: rounds)
        }
    }

    private func runManualRefresh(monitor: UsageMonitor, returningPageDocument: Bool = false) async throws {
        completedLockTask?.cancel()
        completedLockTask = nil

        let beforeSummary = try? await cachedSummary(monitor: monitor, window: activeWindow, source: nil)
        let beforeTokens = beforeSummary?.totalTokens.total ?? 0
        let totalSources = max(1, beforeSummary?.sources.filter(\.enabled).count ?? UsageSource.allCases.count)

        isRefreshing = true
        var completedNormally = false
        defer {
            isRefreshing = false
            if !completedNormally {
                scanState = .idle
            }
        }
        scanState = .scanning(progress: 0.16, currentSource: nil, completedSources: 0, totalSources: totalSources)
        if let beforeSummary {
            pushMenuBarAndInvalidate(target: "all", summary: beforeSummary)
        }

        var rounds = 0
        let maxRounds = 6
        var latestSnap: UsageSnapshot?
        while rounds < maxRounds && !isShuttingDown {
            let snap = try await monitor.collect(scheduled: false)
            latestSnap = snap
            lastCollectedAt = .now
            invalidateSummaryCache()
            rounds += 1
            if snap.pendingSources.isEmpty { break }
            let pendingCount = snap.pendingSources.count
            let completed = max(0, totalSources - pendingCount)
            let fraction = min(0.92, max(0.24, Double(rounds) / Double(maxRounds)))
            scanState = .scanning(
                progress: fraction,
                currentSource: snap.pendingSources.first?.title,
                completedSources: completed,
                totalSources: totalSources
            )
            if let interim = try? await cachedSummary(monitor: monitor, window: activeWindow, source: nil, bypassCache: true) {
                // Respect Host v2.7.1 180ms invalidate coalescing while keeping progress responsive.
                pushMenuBarAndInvalidate(target: "all", summary: interim, minInvalidateInterval: 0.22)
            }
        }

        invalidateSummaryCache()
        let afterSummary = try await cachedSummary(monitor: monitor, window: activeWindow, source: nil, bypassCache: true)
        let added = max(0, afterSummary.totalTokens.total - beforeTokens)
        let verifiedCount = max(1, (latestSnap?.sources ?? afterSummary.sources).filter(\.enabled).count)
        scanState = .completed(addedTokens: added, totalSources: verifiedCount)
        completedNormally = true
        // When invoked inside `page.render` or `page.action`, the fresh page document is returned directly;
        // only invalidate `popover` to avoid triggering a redundant coalesced host `page.render`.
        pushMenuBarAndInvalidate(
            target: returningPageDocument ? "popover" : "all",
            summary: afterSummary
        )
        scheduleSiblingWindowPrewarm()

        completedLockTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(2_500))
            guard !Task.isCancelled, let self else { return }
            await self.clearCompletedScanLock()
        }
    }

    private func clearCompletedScanLock() async {
        guard !isShuttingDown else { return }
        if case .completed = scanState {
            scanState = .idle
            await pushCurrentState(target: "all")
        }
    }

    private func runBackgroundCollection(force: Bool, maxRounds overrideRounds: Int? = nil) async {
        guard !isShuttingDown, !isRefreshing else { return }
        if !force, Date.now.timeIntervalSince(lastCollectedAt) < 120 {
            return
        }
        guard let owner = try? await ensureMonitor(dataDirectory: nil) else { return }
        let wasPending = hadPendingSources
        var rounds = 0
        let maxRounds = overrideRounds ?? (force ? 6 : 2)
        var latestSnap: UsageSnapshot?
        while rounds < maxRounds && !Task.isCancelled && !isShuttingDown {
            do {
                let snap = try await owner.collect(scheduled: !force && rounds == 0)
                latestSnap = snap
                lastCollectedAt = .now
                invalidateSummaryCache()
                rounds += 1
                if snap.pendingSources.isEmpty { break }
            } catch {
                break
            }
        }
        let nowPending = !(latestSnap?.pendingSources.isEmpty ?? true)
        hadPendingSources = nowPending
        if let summary = try? await cachedSummary(monitor: owner, window: activeWindow, source: nil, bypassCache: true) {
            let revChanged = summary.dataRevision != lastPushedRevision
            let drainedPending = wasPending && !nowPending
            if !hasPushedInitial || revChanged || drainedPending {
                pushMenuBarAndInvalidate(target: "all", summary: summary)
                scheduleSiblingWindowPrewarm()
            }
        }
    }

    func shutdown() async {
        isShuttingDown = true
        prewarmTask?.cancel()
        prewarmTask = nil
        completedLockTask?.cancel()
        completedLockTask = nil
        backgroundLoop?.cancel()
        backgroundLoop = nil
        let pending = pendingHostResponses
        pendingHostResponses.removeAll()
        for (_, continuation) in pending {
            continuation.resume(returning: nil)
        }
        dashboardReader = nil
        await monitor?.stopDiscovery()
    }

    func handleMessage(rawData: Data, object: [String: Any]) async {
        guard !isShuttingDown else { return }
        if object["method"] == nil {
            if let responseID = responseIDString(from: object["id"]) {
                resolveHostResponse(id: responseID, object: object)
            }
            return
        }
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
                await pushCurrentState(target: "all", forceMenuBar: true)
            }
            return

        case "plugin.optionsChanged":
            let prevDefault = options.defaultWindow
            options.apply(raw: params)
            if options.defaultWindow != prevDefault {
                activeWindow = options.defaultWindow
            }
            await pushCurrentState(target: "all", forceMenuBar: true)
            return

        case "plugin.scheduleFired":
            let reportedMissed = (params["missedSlots"] as? Int) ?? 1
            let coalesced = (params["coalesced"] as? Bool) == true
            let effectiveMissed = max(reportedMissed, coalesced ? 2 : 1)
            await runBackgroundCollection(
                force: effectiveMissed > 1,
                maxRounds: effectiveMissed > 1 ? 4 : 2
            )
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
                if let incomingHostVersion = params["hostVersion"] as? String, !incomingHostVersion.isEmpty {
                    hostVersion = incomingHostVersion
                }
                if let incomingLocale = params["locale"] as? String, !incomingLocale.isEmpty {
                    locale = incomingLocale
                }
                if let caps = params["hostCapabilities"] as? [String] {
                    hostCapabilities = Set(caps)
                }
                if let rawOpts = params["options"] as? [String: Any] {
                    options.apply(raw: rawOpts)
                }
                let dataDir = params["dataDirectory"] as? String
                let owner = try await ensureMonitor(dataDirectory: dataDir)
                // The remembered in-page choice wins over the optionsSchema default.
                activeWindow = restoredActiveWindow(fallback: options.defaultWindow)
                writer.writeResponse(id: id, result: [
                    "protocolVersion": 1,
                    "pluginID": kPluginID,
                    "pluginVersion": kPluginVersion,
                    "capabilities": ["local.usage", "ui.page", "ui.popover", "host.events"],
                ])
                writer.writeNotification(method: "host.log", params: [
                    "level": "info",
                    "message": "AI 用量 v\(kPluginVersion) 已就绪（默认窗口：\(activeWindow.rawValue)）",
                ])
                if let summary = try? await cachedSummary(monitor: owner, window: activeWindow, source: nil) {
                    pushMenuBarAndInvalidate(target: "all", summary: summary, forceMenuBar: true)
                }
                scheduleSiblingWindowPrewarm()
                startSchedulerOrFallbackLoop()

            case "plugin.health":
                writer.writeResponse(id: id, result: ["ok": true])

            case "menubar.render":
                let owner = try await ensureMonitor(dataDirectory: nil)
                let summary = try await cachedSummary(monitor: owner, window: activeWindow, source: nil)
                let payload = UsageDeclarativePresenter.menuBarPayload(
                    summary: summary,
                    options: options,
                    locale: locale,
                    scanState: scanState
                )
                lastMenuBarSignature = UsageDeclarativePresenter.menuBarSignature(for: payload)
                writer.writeResponse(id: id, result: payload)

            case "popover.render":
                lastUserInteractionAt = .now
                let owner = try await ensureMonitor(dataDirectory: nil)
                let summary = try await cachedSummary(monitor: owner, window: activeWindow, source: nil)
                let doc = UsageDeclarativePresenter.popoverDocument(
                    summary: summary,
                    locale: locale,
                    isRefreshing: isRefreshing,
                    supportsRowIndent: UsageDeclarativePresenter.supportsHierarchicalListRows(hostVersion: hostVersion),
                    scanState: scanState
                )
                writer.writeResponse(id: id, result: doc)

            case "page.render":
                lastUserInteractionAt = .now
                let owner = try await ensureMonitor(dataDirectory: nil)
                let forceRefresh = (params["forceRefresh"] as? Bool) == true
                if forceRefresh {
                    try await runManualRefresh(monitor: owner, returningPageDocument: true)
                }
                let summary = try await cachedSummary(
                    monitor: owner,
                    window: activeWindow,
                    source: focusedTool,
                    includeProjects: distributionMode == .projects
                )
                let doc = UsageDeclarativePresenter.pageDocument(
                    summary: summary,
                    locale: locale,
                    supportsBarsBlock: supportsBarsBlock(),
                    isRefreshing: isRefreshing,
                    modelsExpanded: modelsExpanded,
                    distributionMode: distributionMode,
                    scanState: scanState
                )
                writer.writeResponse(id: id, result: doc)

            case "page.action":
                lastUserInteractionAt = .now
                let actionID = params["actionId"] as? String ?? ""
                let owner = try await ensureMonitor(dataDirectory: nil)
                let updatedDoc = try await handlePageAction(actionID: actionID, monitor: owner)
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
                invalidateSummaryCache()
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
                invalidateSummaryCache()
                writer.writeEncodableResponse(id: id, result: snap)
                await pushCurrentState(target: "all")

            case "usage.addRoot":
                let owner = try await ensureMonitor(dataDirectory: nil)
                let parsed = try decoder.decode(AddRootRequest.self, from: rawData)
                let snap = try await owner.addRoot(URL(fileURLWithPath: parsed.params.path, isDirectory: true), source: parsed.params.source)
                invalidateSummaryCache()
                writer.writeEncodableResponse(id: id, result: snap)
                await pushCurrentState(target: "all")

            case "usage.removeRoot":
                let owner = try await ensureMonitor(dataDirectory: nil)
                let parsed = try decoder.decode(RemoveRootRequest.self, from: rawData)
                let snap = try await owner.removeRoot(parsed.params.id)
                invalidateSummaryCache()
                writer.writeEncodableResponse(id: id, result: snap)
                await pushCurrentState(target: "all")

            case "usage.reindex":
                let owner = try await ensureMonitor(dataDirectory: nil)
                let snap = try await owner.reindex()
                invalidateSummaryCache()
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
        monitor: UsageMonitor
    ) async throws -> [String: Any] {
        var invalidatePopover = false
        switch actionID {
        case "window.24h":
            activeWindow = .hours24
            modelsExpanded = false
            persistActiveWindow()
            invalidatePopover = true
        case "window.7d":
            activeWindow = .days7
            modelsExpanded = false
            persistActiveWindow()
            invalidatePopover = true
        case "window.30d":
            activeWindow = .days30
            modelsExpanded = false
            persistActiveWindow()
            invalidatePopover = true
        case "models.toggleExpand":
            modelsExpanded.toggle()
        case "distribution.projects":
            distributionMode = .projects
        case "distribution.tools":
            distributionMode = .tools
        case "filter.clear":
            focusedTool = nil
            modelsExpanded = false
        case _ where actionID.hasPrefix("filter.tool::"):
            let raw = String(actionID.dropFirst("filter.tool::".count))
            if let parsed = UsageSource(rawValue: raw) {
                focusedTool = (focusedTool == parsed) ? nil : parsed
                modelsExpanded = false
            }
        case "refresh":
            try await runManualRefresh(monitor: monitor, returningPageDocument: true)
        default:
            break
        }

        if invalidatePopover {
            let popSummary = try await cachedSummary(monitor: monitor, window: activeWindow, source: nil)
            pushMenuBarAndInvalidate(target: "popover", summary: popSummary)
        }
        let pageSummary = try await cachedSummary(
            monitor: monitor,
            window: activeWindow,
            source: focusedTool,
            includeProjects: distributionMode == .projects
        )
        return UsageDeclarativePresenter.pageDocument(
            summary: pageSummary,
            locale: locale,
            supportsBarsBlock: supportsBarsBlock(),
            isRefreshing: isRefreshing,
            modelsExpanded: modelsExpanded,
            distributionMode: distributionMode,
            scanState: scanState
        )
    }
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
