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
    var probeDay: Date? = nil
}

private struct CachedSummaryEntry {
    let summary: UsageDashboardSummary
    let cachedAt: Date
    let revision: Int64
    let localDayKey: String
}

private struct HeatmapCacheKey: Hashable {
    let source: UsageSource?
}

private struct CachedHeatmapEntry {
    let days: [UsageHeatmapDay]
    let revision: Int64
    let localDayKey: String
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
    private var selectedDay: Date?
    private var usesProbe: Bool { hostCapabilities.contains("ui.linkedProbe") }
    private var localTime: Bool { usesProbe && resolvedHostCapabilities().supportsCivilTime }
    // The status item is today's receipt. Browsing a range never changes it or the page preference.
    private var menuWindow: UsageDashboardWindow { localTime ? .hours24 : activeWindow }
    private var popoverWindow: UsageDashboardWindow = .hours24
    private var visiblePopoverWindow: UsageDashboardWindow { localTime ? popoverWindow : activeWindow }
    private var pageFollowsPopover = false
    private var lastFirstDay: Date?
    private var scopeRevision = 0
    private var focusedTool: UsageSource?
    private var modelsExpanded = false
    private var toolsExpanded = false
    private var popoverToolsExpanded = false
    private var distributionMode: UsageDistributionMode = .tools
    /// Remembered in the plugin's own data directory: plugin-visual-spec §4.1.3
    /// forbids exposing the period as an optionsSchema default, so the in-page
    /// switcher has to persist the last choice itself.
    private var preferencesURL: URL?
    private let preferenceWrites = DispatchQueue(label: "local-usage.preferences", qos: .utility)
    private var isRefreshing = false
    private var scanState: UsageScanVisualState = .idle
    private var completedLockTask: Task<Void, Never>?
    private var prewarmTask: Task<Void, Never>?
    private var usesHostSchedule = false
    private var lastCollectedAt: Date = .distantPast
    private var collectingInBackground = false
    private var lastUserInteractionAt: Date = .distantPast
    private var lastPushedRevision: Int64 = -1
    private var lastMenuBarSignature: String?
    private var lastInvalidateAt: Date = .distantPast
    private var hadPendingSources = false
    private var hasPushedInitial = false
    private var initialMenuBarTask: Task<Void, Never>?
    private var backgroundLoop: Task<Void, Never>?
    private var isShuttingDown = false
    private var nextHostRequestSeq: Int64 = 0
    private var pendingHostResponses: [String: CheckedContinuation<SendableJSONBox?, Never>] = [:]
    private var summaryCache: [SummaryCacheKey: CachedSummaryEntry] = [:]
    private var heatmapCache: [HeatmapCacheKey: CachedHeatmapEntry] = [:]
    private var reads = UsageDashboardReadState()
    /// Rolling 24h boundary advances continuously; refresh at most every 60s when `dataRevision` is unchanged.
    /// Multi-day windows (`7d` / `30d` / `90d`) and the 91d heatmap stay valid indefinitely until `dataRevision` or local date changes.
    private let rolling24hCacheTTL: TimeInterval = 60
    /// Coalesce external-writer revision probes to once per 10s so warm cache hits never wait behind
    /// background pre-warming on `UsageDashboardReader` (all in-process writes invalidate synchronously).
    private let revisionProbeInterval: TimeInterval = 10

    init(writer: StdoutLineWriter) {
        self.writer = writer
    }

    private static func localDayKey(for date: Date) -> String {
        var seconds = time_t(date.timeIntervalSince1970.rounded(.towardZero))
        var local = tm()
        localtime_r(&seconds, &local)
        return String(
            format: "%04d-%02d-%02d",
            Int(local.tm_year) + 1900,
            Int(local.tm_mon) + 1,
            Int(local.tm_mday)
        )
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

    private func resolvedHostCapabilities() -> UsageHostCapabilities {
        UsageHostCapabilities.resolve(hostCapabilities: hostCapabilities, hostVersion: hostVersion)
    }

    /// Persists the period and distribution view asynchronously so tab switches never block on atomic fsync.
    private func persistPreferences() {
        guard let url = preferencesURL else { return }
        let payload: [String: Any] = [
            "activeWindow": activeWindow.rawValue,
            "distributionMode": distributionMode.rawValue,
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]) else { return }
        preferenceWrites.async {
            try? data.write(to: url, options: [.atomic])
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        }
    }

    /// Reads back remembered UI choices; anything unreadable falls back safely instead of failing handshake.
    private func restorePreferences(fallbackWindow: UsageDashboardWindow) {
        activeWindow = fallbackWindow
        distributionMode = .tools
        guard let url = preferencesURL,
              let data = try? Data(contentsOf: url),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return
        }
        if let rawWin = root["activeWindow"] as? String,
           let parsedWin = UsageDashboardWindow(rawValue: rawWin) {
            activeWindow = parsedWin
        }
        if let rawDist = root["distributionMode"] as? String,
           let parsedDist = UsageDistributionMode(rawValue: rawDist) {
            distributionMode = parsedDist
        }
    }

    private func invalidateSummaryCache() {
        reads.invalidate()
        summaryCache.removeAll(keepingCapacity: true)
        heatmapCache.removeAll(keepingCapacity: true)
    }

    private func probeLiveRevisionIfDue(now: Date) async -> Int64? {
        if let verified = reads.revision, (0..<revisionProbeInterval).contains(now.timeIntervalSince(reads.checkedAt)) {
            return verified
        }
        guard !isShuttingDown, let reader = dashboardReader else { return reads.revision }
        let epoch = reads.epoch
        if let rev = try? await reader.currentDataRevision(), !isShuttingDown, !Task.isCancelled {
            _ = reads.accept(rev, epoch: epoch)
        }
        return reads.revision
    }

    private func isCachedSummaryValid(
        _ entry: CachedSummaryEntry,
        window: UsageDashboardWindow,
        liveRevision: Int64?,
        now: Date,
        todayKey: String
    ) -> Bool {
        if let liveRevision, entry.revision != liveRevision {
            return false
        }
        if entry.localDayKey != todayKey {
            return false
        }
        if window == .hours24 {
            return now >= entry.cachedAt && now.timeIntervalSince(entry.cachedAt) < rolling24hCacheTTL
                && Calendar.current.isDate(now, equalTo: entry.cachedAt, toGranularity: .hour)
        }
        return true
    }

    private func cachedSummary(
        monitor: UsageMonitor,
        window: UsageDashboardWindow,
        source: UsageSource?,
        includeProjects: Bool = false,
        menu: Bool = true,
        bypassCache: Bool = false,
        retryOnChange: Bool = true
    ) async throws -> UsageDashboardSummary {
        guard !isShuttingDown, !Task.isCancelled else { throw CancellationError() }
        let now = Date.now
        let today = Calendar.current.startOfDay(for: now)
        if let day = selectedDay, day > today || day != Calendar.current.startOfDay(for: day)
            || (Calendar.current.dateComponents([.day], from: day, to: today).day ?? 90) >= 90 {
            selectedDay = nil
        }
        // Both workspaces use one civil-day boundary. A menu bar reading never changes the selected day.
        let timeline = usesProbe
        let probeDay = timeline ? (window == .hours24 && !(menu && localTime) ? selectedDay ?? today : today)
            : (menu && window == .hours24 ? today : nil)
        let key = SummaryCacheKey(window: window, source: source, includeProjects: includeProjects, probeDay: probeDay)
        let todayKey = Self.localDayKey(for: now)
        if !bypassCache, let cached = summaryCache[key] {
            let cachedEpoch = reads.epoch
            let liveRev = await probeLiveRevisionIfDue(now: now)
            guard !isShuttingDown, !Task.isCancelled else { throw CancellationError() }
            if reads.epoch == cachedEpoch, isCachedSummaryValid(cached, window: window, liveRevision: liveRev, now: now, todayKey: todayKey) {
                return cached.summary
            }
        }
        let readEpoch = reads.epoch
        let fresh: UsageDashboardSummary
        if let reader = dashboardReader {
            fresh = try await reader.dashboardSummary(
                window: window,
                source: source,
                includeProjects: includeProjects,
                now: now,
                probeDay: probeDay
            )
        } else {
            fresh = try await monitor.dashboardSummary(
                window: window,
                source: source,
                includeProjects: includeProjects,
                now: now,
                probeDay: probeDay
            )
        }
        guard !isShuttingDown, !Task.isCancelled else { throw CancellationError() }
        guard reads.accept(fresh.dataRevision, epoch: readEpoch) else {
            guard retryOnChange else { throw CancellationError() }
            return try await cachedSummary(
                monitor: monitor, window: window, source: source, includeProjects: includeProjects,
                menu: menu, bypassCache: true, retryOnChange: false
            )
        }
        summaryCache[key] = CachedSummaryEntry(
            summary: fresh, cachedAt: Date.now, revision: fresh.dataRevision, localDayKey: todayKey
        )
        return fresh
    }

    private func cachedHeatmap(
        monitor: UsageMonitor,
        source: UsageSource?,
        bypassCache: Bool = false
    ) async -> [UsageHeatmapDay] {
        guard resolvedHostCapabilities().supportsHeatmap else { return [] }
        let key = HeatmapCacheKey(source: source)
        let now = Date.now
        let todayKey = Self.localDayKey(for: now)
        let liveRev = await probeLiveRevisionIfDue(now: now)
        if !bypassCache,
           let cached = heatmapCache[key],
           cached.localDayKey == todayKey,
           (liveRev == nil || cached.revision == liveRev) {
            return cached.days
        }
        let readEpoch = reads.epoch
        let fresh: UsageHeatmapSnapshot?
        if let reader = dashboardReader {
            fresh = try? await reader.heatmapSnapshot(days: 91, source: source, now: now)
        } else {
            fresh = try? await monitor.heatmapSnapshot(days: 91, source: source, now: now)
        }
        guard let fresh, !isShuttingDown, !Task.isCancelled, !fresh.days.isEmpty,
              reads.accept(fresh.revision, epoch: readEpoch) else { return [] }
        heatmapCache[key] = CachedHeatmapEntry(days: fresh.days, revision: fresh.revision, localDayKey: todayKey)
        return fresh.days
    }

    private func scheduleSiblingWindowPrewarm() {
        guard !isShuttingDown, let reader = dashboardReader else { return }
        prewarmTask?.cancel()
        let targets: [UsageDashboardWindow] = usesProbe
            ? [.hours24, .days7, .days30].filter { $0 != activeWindow }
            : UsageDashboardWindow.allCases.filter { $0 != activeWindow && $0 != .allTime }
        let shouldPrewarmHeatmap = !usesProbe && resolvedHostCapabilities().supportsHeatmap
        let readEpoch = reads.epoch
        prewarmTask = Task(priority: .utility) { [weak self] in
            // Yield briefly so an immediate post-handshake `page.render` / `popover.render`
            // never queues behind background pre-warming on `UsageDashboardReader`.
            try? await Task.sleep(for: .milliseconds(120))
            if Task.isCancelled { return }
            if shouldPrewarmHeatmap, let self {
                let alreadyWarm = await self.isHeatmapCached(source: nil)
                if !alreadyWarm {
                    let now = Date.now
                    if let map = try? await reader.heatmapSnapshot(days: 91, source: nil, now: now),
                       !map.days.isEmpty {
                        await self.storePrewarmedHeatmap(map.days, revision: map.revision, todayKey: Self.localDayKey(for: now), epoch: readEpoch)
                    }
                }
            }
            for window in targets {
                if Task.isCancelled { return }
                guard let self else { return }
                let now = Date.now
                let prewarmProbeDay: Date? = (window == .hours24) ? Calendar.current.startOfDay(for: now) : nil
                let alreadyWarm = await self.isSummaryCached(window: window, probeDay: prewarmProbeDay)
                if alreadyWarm { continue }
                if let summary = try? await reader.dashboardSummary(
                    window: window,
                    source: nil,
                    includeProjects: false,
                    now: now,
                    probeDay: prewarmProbeDay
                ) {
                    await self.storePrewarmedSummary(summary, for: window, probeDay: prewarmProbeDay, todayKey: Self.localDayKey(for: now), epoch: readEpoch)
                }
            }
        }
    }

    private func isSummaryCached(window: UsageDashboardWindow, probeDay: Date? = nil) -> Bool {
        let key = SummaryCacheKey(window: window, source: nil, includeProjects: false, probeDay: probeDay)
        guard let cached = summaryCache[key] else { return false }
        let now = Date.now
        return isCachedSummaryValid(cached, window: window, liveRevision: nil, now: now, todayKey: Self.localDayKey(for: now))
    }

    private func isHeatmapCached(source: UsageSource?) -> Bool {
        let key = HeatmapCacheKey(source: source)
        guard let cached = heatmapCache[key] else { return false }
        return cached.localDayKey == Self.localDayKey(for: Date.now)
    }

    private func storePrewarmedSummary(_ summary: UsageDashboardSummary, for window: UsageDashboardWindow, probeDay: Date? = nil, todayKey: String, epoch: Int64) {
        guard !isShuttingDown, !Task.isCancelled, reads.accept(summary.dataRevision, epoch: epoch) else { return }
        let key = SummaryCacheKey(window: window, source: nil, includeProjects: false, probeDay: probeDay)
        summaryCache[key] = CachedSummaryEntry(summary: summary, cachedAt: Date.now, revision: summary.dataRevision, localDayKey: todayKey)
    }

    private func storePrewarmedHeatmap(_ days: [UsageHeatmapDay], revision: Int64, todayKey: String, epoch: Int64) {
        guard !isShuttingDown, !Task.isCancelled, reads.accept(revision, epoch: epoch) else { return }
        heatmapCache[HeatmapCacheKey(source: nil)] = CachedHeatmapEntry(days: days, revision: revision, localDayKey: todayKey)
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

    private func menuReading(_ summary: UsageDashboardSummary) -> [String: Any] {
        var payload = UsageDeclarativePresenter.menuBarPayload(summary: summary, options: options,
                                                              locale: locale, scanState: scanState)
        if localTime {
            let amount = summary.totalTokens.total
            payload["sidebarText"] = summary.hasRecord ? UsageDeclarativePresenter.ledgerAmount(amount) : ""
            payload["sidebarAttention"] = false
            if summary.hasRecord {
                let label = locale.hasPrefix("en") ? "Today" : "今天"
                payload["tooltip"] = "\(label) \(UsageDeclarativePresenter.formatInteger(amount)) tokens"
            }
        }
        return payload
    }

    private func pushMenuBarIfChanged(summary: UsageDashboardSummary, force: Bool = false) {
        guard !isShuttingDown, !Task.isCancelled, reads.canPublish(summary, window: menuWindow) else { return }
        let payload = menuReading(summary)
        let signature = UsageDeclarativePresenter.menuBarSignature(for: payload)
        if force || signature != lastMenuBarSignature {
            writer.writeNotification(method: "host.menubar.push", params: payload)
            lastMenuBarSignature = signature
        }
        lastPushedRevision = summary.dataRevision
        hasPushedInitial = true
    }

    private func notifyInvalidate(target: String, minInterval: TimeInterval = 0) {
        guard !isShuttingDown, !Task.isCancelled else { return }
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
        if let summary = try? await cachedSummary(monitor: owner, window: menuWindow, source: nil) {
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
        let interval = 180
        var existingFound = false
        var missedSlots = 0

        // Phase 1 (at +350ms, pure IPC): query `host.schedule.list` BEFORE `host.schedule.set` so an
        // already-registered schedule preserves its `lastFiredAt` and `missedSlots` bookkeeping.
        if let listResult = await sendHostRequest(method: "host.schedule.list", params: [:]),
           let items = listResult["items"] as? [[String: Any]],
           let existing = items.first(where: { ($0["id"] as? String) == scheduleID }),
           (existing["kind"] as? String ?? "interval") == "interval",
           (existing["everySeconds"] as? Int ?? interval) == interval {
            existingFound = true
            missedSlots = (existing["missedSlots"] as? Int) ?? 0
            // The scheduled callback owns this catch-up, including any coalesced rounds.
            if missedSlots > 0, existing["pendingDelivery"] as? Bool == true { return }
        }

        guard !isShuttingDown, !Task.isCancelled else { return }
        if !existingFound {
            writer.writeRequest(
                id: "sched-set-usage-periodic",
                method: "host.schedule.set",
                params: [
                    "id": scheduleID,
                    "kind": "interval",
                    "everySeconds": interval,
                ]
            )
        }

        guard !isShuttingDown, let owner = try? await ensureMonitor(dataDirectory: nil) else { return }
        let summary = try? await cachedSummary(monitor: owner, window: menuWindow, source: nil)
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
        guard !isShuttingDown, !isRefreshing else { return }
        isRefreshing = true
        defer { isRefreshing = false }
        completedLockTask?.cancel()
        completedLockTask = nil
        let beforeSummary = try? await cachedSummary(monitor: monitor, window: menuWindow, source: nil)
        let beforeTokens = beforeSummary?.totalTokens.total ?? 0
        let totalSources = max(1, beforeSummary?.sources.filter(\.enabled).count ?? UsageSource.allCases.count)

        guard !isShuttingDown, !Task.isCancelled else { throw CancellationError() }
        var completedNormally = false
        defer {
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
            if let interim = try? await cachedSummary(monitor: monitor, window: menuWindow, source: nil, bypassCache: true) {
                // Respect Host v2.7.1 180ms invalidate coalescing while keeping progress responsive.
                pushMenuBarAndInvalidate(target: "all", summary: interim, minInvalidateInterval: 0.22)
            }
        }

        invalidateSummaryCache()
        let afterSummary = try await cachedSummary(monitor: monitor, window: menuWindow, source: nil, bypassCache: true)
        let added = beforeSummary?.window == afterSummary.window
            ? max(0, afterSummary.totalTokens.total - beforeTokens) : 0
        let verifiedCount = max(1, (latestSnap?.sources ?? afterSummary.sources).filter(\.enabled).count)
        scanState = afterSummary.pendingSources.isEmpty && afterSummary.incompleteSources.isEmpty
            ? .completed(addedTokens: added, totalSources: verifiedCount) : .idle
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
        guard !isShuttingDown, !isRefreshing, !collectingInBackground else { return }
        collectingInBackground = true
        defer { collectingInBackground = false }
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
        if let summary = try? await cachedSummary(monitor: owner, window: menuWindow, source: nil, bypassCache: true) {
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
        invalidateSummaryCache()
        preferenceWrites.sync {}
        prewarmTask?.cancel()
        prewarmTask = nil
        completedLockTask?.cancel()
        completedLockTask = nil
        initialMenuBarTask?.cancel()
        initialMenuBarTask = nil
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
            guard params["id"] as? String == "usage-periodic-collect" else { return }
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
                hostCapabilities = Set(params["hostCapabilities"] as? [String] ?? [])
                if let rawOpts = params["options"] as? [String: Any] {
                    options.apply(raw: rawOpts)
                }
                let dataDir = params["dataDirectory"] as? String
                let owner = try await ensureMonitor(dataDirectory: dataDir)
                // The remembered in-page choice wins over the optionsSchema default.
                restorePreferences(fallbackWindow: options.defaultWindow)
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
                // Do NOT synchronously query SQLite or emit `host.ui.invalidate("all")` during handshake:
                // the host immediately issues `popover.render` / `page.render` / `menubar.render`, so staying
                // non-blocking cuts cold-start first-paint latency and eliminates a redundant 180ms second fade-in.
                scheduleInitialMenuBarPushIfNeeded(monitor: owner)
                scheduleSiblingWindowPrewarm()
                startSchedulerOrFallbackLoop()

            case "plugin.health":
                writer.writeResponse(id: id, result: ["ok": true])

            case "menubar.render":
                let owner = try await ensureMonitor(dataDirectory: nil)
                let summary = try await cachedSummary(monitor: owner, window: menuWindow, source: nil)
                guard reads.canPublish(summary, window: menuWindow) else { throw CancellationError() }
                let payload = menuReading(summary)
                lastMenuBarSignature = UsageDeclarativePresenter.menuBarSignature(for: payload)
                lastPushedRevision = summary.dataRevision
                hasPushedInitial = true
                writer.writeResponse(id: id, result: payload)

            case "popover.render":
                lastUserInteractionAt = .now
                if localTime && params["resetScope"] as? Bool == true { popoverWindow = .hours24 }
                let owner = try await ensureMonitor(dataDirectory: nil)
                let summary = try await cachedSummary(monitor: owner, window: visiblePopoverWindow, source: nil)
                guard reads.canPublish(summary, window: visiblePopoverWindow) else { throw CancellationError() }
                let caps = resolvedHostCapabilities()
                let doc = UsageDeclarativePresenter.popoverDocument(
                    summary: summary,
                    locale: locale,
                    isRefreshing: isRefreshing,
                    supportsRowIndent: caps.supportsRowIndent,
                    scanState: scanState,
                    popoverExpanded: popoverToolsExpanded,
                    supportsTimeline: usesProbe,
                    capabilities: caps
                )
                writer.writeResponse(id: id, result: doc)

            case "page.render":
                lastUserInteractionAt = .now
                let owner = try await ensureMonitor(dataDirectory: nil)
                if localTime && params["fromPopover"] as? Bool == true {
                    scopeRevision &+= 1
                    activeWindow = popoverWindow
                    pageFollowsPopover = true
                    selectedDay = nil
                    persistPreferences()
                }
                let forceRefresh = (params["forceRefresh"] as? Bool) == true
                if forceRefresh {
                    try await runManualRefresh(monitor: owner, returningPageDocument: true)
                }
                let doc = try await makePage(monitor: owner)
                writer.writeResponse(id: id, result: doc)

            case "page.action":
                lastUserInteractionAt = .now
                let actionID = params["actionId"] as? String ?? ""
                if localTime, let period = UsageDashboardWindow.allCases.first(where: { $0.menuActionID == actionID }) {
                    // A null page result tells the host to refresh only this popover.
                    popoverWindow = period
                    return writer.writeResponse(id: id, result: NSNull())
                }
                let owner = try await ensureMonitor(dataDirectory: nil)
                guard let updatedDoc = try await handlePageAction(actionID: actionID, monitor: owner) else {
                    return writer.writeError(id: id, code: -32602, message: "Invalid action")
                }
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
            guard !isShuttingDown else { return }
            writer.writeError(id: id, code: -32000, message: error.localizedDescription)
        }
    }

    private func scheduleInitialMenuBarPushIfNeeded(monitor: UsageMonitor) {
        initialMenuBarTask?.cancel()
        initialMenuBarTask = Task(priority: .utility) { [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled, let self else { return }
            await self.pushInitialMenuBarIfUnrendered(monitor: monitor)
        }
    }

    private func pushInitialMenuBarIfUnrendered(monitor: UsageMonitor) async {
        guard !isShuttingDown, !hasPushedInitial else { return }
        if let summary = try? await cachedSummary(monitor: monitor, window: menuWindow, source: nil) {
            pushMenuBarIfChanged(summary: summary, force: true)
        }
    }

    private func handlePageAction(
        actionID: String,
        monitor: UsageMonitor
    ) async throws -> [String: Any]? {
        var windowChanged = false
        var popoverStateChanged = false
        if localTime && !actionID.hasPrefix("date.") && !actionID.hasPrefix("window.") && actionID != "probe.day" {
            return nil
        }
        switch actionID {
        case let id where id.hasPrefix("date.") && hostCapabilities.contains("ui.linkedProbe"):
            guard let day = UsageDashboardSummary.selectedDay(actionID: id) else { return nil }
            if localTime, let lastFirstDay, day < lastFirstDay { return nil }
            selectedDay = Calendar.current.isDateInToday(day) ? nil : day
            activeWindow = .hours24
            invalidateSummaryCache()
            windowChanged = true
        case "probe.day" where hostCapabilities.contains("ui.linkedProbe"),
             "window.24h", "window.7d", "window.30d", "window.90d", "window.all",
             "menu.today", "menu.7d", "menu.30d", "menu.90d", "menu.all":
            if localTime || actionID == "probe.day" || actionID == "menu.today" {
                selectedDay = nil
            }
            if actionID.hasPrefix("menu.") {
                popoverToolsExpanded = false
            }
            let period = actionID.split(separator: ".").last.map(String.init) ?? ""
            activeWindow = UsageDashboardWindow(rawValue: period) ?? .hours24
            modelsExpanded = false
            toolsExpanded = false
            persistPreferences()
            windowChanged = true
        case "models.toggleExpand":
            modelsExpanded.toggle()
        case "tools.toggleExpand":
            toolsExpanded.toggle()
        case "popover.toggleExpand":
            popoverToolsExpanded.toggle()
            popoverStateChanged = true
        case "distribution.projects":
            distributionMode = .projects
            persistPreferences()
        case "distribution.tools":
            distributionMode = .tools
            persistPreferences()
        case "filter.clear":
            focusedTool = nil
            modelsExpanded = false
        case _ where actionID.hasPrefix("filter.tool::"):
            let raw = String(actionID.dropFirst("filter.tool::".count))
            guard let parsed = UsageSource(rawValue: raw) else { return nil }
            focusedTool = (focusedTool == parsed) ? nil : parsed
            modelsExpanded = false
        case "refresh":
            try await runManualRefresh(monitor: monitor, returningPageDocument: true)
        default:
            return nil
        }

        if windowChanged {
            pageFollowsPopover = false
            scopeRevision &+= 1
        }
        if windowChanged && !localTime {
            let popSummary = try await cachedSummary(monitor: monitor, window: menuWindow, source: nil)
            // Host v2.7.3+ automatically increments `popoverRevisions` on `page.action` return;
            // skip emitting a redundant `host.ui.invalidate("popover")` that caused a second 180ms-delayed render.
            if UsageDeclarativePresenter.hostAutoRefreshesPopoverAfterAction(hostVersion: hostVersion) {
                pushMenuBarIfChanged(summary: popSummary)
            } else {
                pushMenuBarAndInvalidate(target: "popover", summary: popSummary)
            }
        } else if popoverStateChanged,
                  !UsageDeclarativePresenter.hostAutoRefreshesPopoverAfterAction(hostVersion: hostVersion) {
            notifyInvalidate(target: "popover")
        }
        return try await makePage(monitor: monitor)
    }

    private func makePage(monitor: UsageMonitor) async throws -> [String: Any] {
        let timeline = usesProbe
        let requestedWindow = activeWindow
        let requestedRevision = scopeRevision
        var pageSummary = try await cachedSummary(
            monitor: monitor,
            window: requestedWindow,
            source: timeline ? nil : focusedTool,
            includeProjects: !timeline && distributionMode == .projects && activeWindow != .allTime,
            menu: false
        )
        if localTime {
            guard activeWindow == requestedWindow, scopeRevision == requestedRevision else {
                throw CancellationError()
            }
            // An explicit handoff keeps the chosen period even when all recorded days fit inside it.
            if !pageSummary.offersWindow && !pageFollowsPopover {
                activeWindow = .allTime
                pageSummary = try await cachedSummary(monitor: monitor, window: .allTime, source: nil, menu: false)
            } else if let selectedDay, let first = pageSummary.firstDay, selectedDay < first {
                self.selectedDay = nil
                pageSummary = try await cachedSummary(monitor: monitor, window: .hours24, source: nil, menu: false)
            }
            guard scopeRevision == requestedRevision else { throw CancellationError() }
            lastFirstDay = pageSummary.firstDay
        }
        let caps = resolvedHostCapabilities()
        let needsHeatmap = !timeline && (activeWindow == .days30 || activeWindow == .days90)
        let heatmapDays = needsHeatmap ? await cachedHeatmap(monitor: monitor, source: focusedTool) : []
        let doc = UsageDeclarativePresenter.pageDocument(
            summary: pageSummary,
            locale: locale,
            supportsBarsBlock: caps.supportsBarsBlock,
            isRefreshing: isRefreshing,
            modelsExpanded: modelsExpanded,
            toolsExpanded: toolsExpanded,
            distributionMode: distributionMode,
            scanState: scanState,
            heatmapDays: heatmapDays,
            capabilities: caps
        )
        return doc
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
