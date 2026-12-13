import AIBroDomain
import CryptoKit
import Foundation

struct UsageReadBatch: Sendable {
    var bytes = 0
    var incomplete = false
    var pending = false
    var didRead = false
}

struct UsageCollectionState: Sendable {
    var message: String
    var pending = false
    var incomplete = false
    static func completed(incomplete: Bool, pending: Bool, success: String) -> Self {
        Self(message: pending
            ? (incomplete ? "正在补齐历史记录；另有部分格式不支持或读取受限" : "正在补齐历史记录，当前统计尚不完整")
            : (incomplete ? "可读取记录已检查；部分格式不支持或读取受限，统计不完整" : success), pending: pending, incomplete: incomplete)
    }
}

private struct LogFileWorkItem: Sendable {
    var file: URL
    var key: String
    var cursor: UsageLogCursor
    var partial: UsagePartialLog?
    var companion: String
    var replaySkip: Int?
    var isReplayParent: Bool
    var size: UInt64
}

private struct LogFileWorkResult: Sendable {
    var file: URL
    var key: String
    var commitItem: UsageCommitItem?
    var partial: UsagePartialLog?
    var bytes: Int = 0
    var incomplete: Bool = false
    var pending: Bool = false
    var didRead: Bool = false
    var failed: Bool = false
}

public actor UsageMonitor {
    let database: UsageDatabase
    let home: URL
    /// Tool-relocation variables (FACTORY_HOME_OVERRIDE, OPENCODE_DB, ...) are injected rather than read
    /// from the process so an isolated toolHome never picks up the caller's real tool directories.
    let environment: [String: String]
    let configurationKey: SymmetricKey?
    var codexReplay: [URL: UsageReplayPlan] = [:]
    var replayIndexes: [URL: UsageReplayCache] = [:]
    var replayParents: [URL: UsageReplayDependency] = [:]
    var codexCopies: [URL: [URL]] = [:]
    var codexIgnored = Set<URL>()
    var codexCopySelections: [URL: [URL]] = [:]
    var dshParents: [String: (String, Int)] = [:]
    var dshFileSelections: [URL: Bool] = [:]
    var dshIgnored = Set<URL>()
    var dshUnreadable = Set<URL>()
    var replayHeaders: [URL: UsageReplayHeader] = [:]
    var persistedReplayHeaders: [String: PersistedReplayHeader] = [:]
    var loadedPersistedReplayHeaders = false
    var replayHeadersDirty = false
    var historyRebuild: UsageMonitor?
    var historySources: [UsageSource] = []
    var forceDiscovery = true
    var discoveryPasses: [UsageSource: UsageDiscoveryPass] = [:]
    var discoveryWatcher: UsageDiscoveryObservation?
    var watchedRoots: [UsageSource: [URL]] = [:]
    var discoveryChanges: [UsageSource: FileChanges] = [:]
    var discoveryEntries = 0
    var replayPreparation: [UsageSource: UsageReplayPreparation] = [:]
    var replayChangedFiles: [UsageSource: Set<URL>] = [:]
    private(set) var collectionInProgress = false
    /// Bounded parallel file-parsing concurrency (Magpie scanReaders strategy: half of cores, capped at 6).
    static let parallelReaderLimit = max(2, min(6, ProcessInfo.processInfo.activeProcessorCount / 2))
    /// Overall wall-clock budget per `collect()` RPC so catch-up drains gigabytes rapidly while staying responsive.
    static let totalCollectBudgetNanoseconds: UInt64 = 2_500_000_000
    /// Per-source slice budget inside a multi-source pass.
    static let collectionSliceNanoseconds: UInt64 = 1_500_000_000
    static let logReadChunkBytes = 4 * 1_024 * 1_024
    static let logCheckpointByteLimit = 256 * 1_024 * 1_024
    static let logCheckpointRecordLimit = 16_000
    var fileInventory: [UsageSource: UsageFileInventory] = [:]
    var remainingFiles: [UsageSource: Set<URL>] = [:]
    var roundIncomplete: [UsageSource: Bool] = [:]
    var partialLogs: [String: UsagePartialLog] = [:]
    private var demandDrivenQueries = false
    public func useDemandDrivenQueries() { demandDrivenQueries = true }
    public func queryMetrics() -> UsageQueryMetrics { database.queryMetrics }
    public func query(_ query: UsageReadQuery, now: Date = Date()) throws -> UsageSnapshot {
        try database.snapshot(now: now, query: query)
    }
    public init(storageURL: URL, toolHome: URL, environment: [String: String] = ProcessInfo.processInfo.environment,
                configurationKey: SymmetricKey? = nil, clock: @escaping @Sendable () -> Date = { .now }) throws {
        database = try UsageDatabase(url: storageURL, clock: clock)
        home = toolHome
        self.environment = environment
        self.configurationKey = configurationKey
        historySources = try database.read([UsageSource].self, table: "usage_settings", id: "history-rebuild-sources") ?? []
        if !historySources.isEmpty {
            let stage = storageURL.appendingPathExtension("rebuild")
            if FileManager.default.fileExists(atPath: stage.path) {
                historyRebuild = try UsageMonitor(rebuilding: stage, toolHome: toolHome, environment: environment, configurationKey: configurationKey)
            } else {
                try database.cancelHistoryRebuild(sources: historySources, notice: "历史核对暂存记录缺失，保留原汇总；可重新索引")
                historySources = []
            }
        }
    }
    init(rebuilding storageURL: URL, toolHome: URL, environment: [String: String], configurationKey: SymmetricKey?) throws {
        database = try UsageDatabase(url: storageURL, isRebuilding: true)
        home = toolHome; self.environment = environment; self.configurationKey = configurationKey
    }
    public func snapshot() throws -> UsageSnapshot {
        var result = try demandDrivenQueries ? database.statusSnapshot() : database.snapshot()
        result.roots = try (database.read([UsageStoredRoot].self, table: "usage_settings", id: "roots") ?? [])
            .map { UsageRootProjection(id: $0.id, source: $0.source, name: $0.name) }
        return result
    }

    /// Files with filesystem mtime strictly older than BOTH the database clock horizon and real wall-clock
    /// horizon (minus 2 days margin) cannot contribute events within the 92-day online retention window.
    func horizonFastSkipCutoff() -> Double? {
        guard !database.isRebuilding else { return nil }
        let clockHorizon = UsageDatabase.historyStart(database.clock())
        let wallHorizon = UsageDatabase.historyStart(Date.now)
        return min(clockHorizon, wallHorizon) - 2 * 86_400
    }

    /// 窗口速度汇总：token 加权 decode TPS 与 TTFT 均值；合并明细与封存 rollup。
    public func speedSummaries(source: UsageSource?, since start: Date) throws -> [UsageSpeedSummary] {
        try database.speedReport(source: source, start: start)
    }

    /// 最近一条速度样本：模型/计数/时刻元数据，不读正文。
    public func latestSpeedSample(source: UsageSource?) throws -> UsageSpeedRow? {
        try database.latestSpeedRow(source: source)
    }

    /// 只剩测试使用：当前速度明细行数，用于留存封存验收。
    func speedDetailCountForTest() throws -> Int64 {
        try database.scalar("SELECT COUNT(*) FROM usage_speed", [])
    }
    public func setEnabled(_ enabled: Bool, source: UsageSource) throws -> UsageSnapshot {
        if !enabled, historySources.contains(source) { try cancelHistoryRebuild() }
        var status = try database.read(UsageSourceStatus.self, table: "usage_config", id: source.rawValue) ?? UsageSourceStatus(source: source)
        guard status.enabled != enabled else { return try snapshot() }
        status.enabled = enabled
        status.pending = nil
        status.incomplete = nil
        status.lastCheckedAt = nil
        status.message = enabled ? "等待首次采集" : "采集已关闭，历史按 90 天保留"
        try database.save(status, table: "usage_config", id: source.rawValue)
        return try snapshot()
    }

    public func collect(scheduled: Bool = false) async throws -> UsageSnapshot {
        guard !collectionInProgress else { return try snapshot() }
        collectionInProgress = true
        defer { collectionInProgress = false }
        let interval = InfrastructurePerformance.begin("UsageCollect")
        defer { InfrastructurePerformance.end("UsageCollect", interval) }
        forceDiscovery = !scheduled
        if historyRebuild == nil, !database.isRebuilding {
            try UsageStorageMigration.removeCandidate(database.url.appendingPathExtension("rebuild"))
        }

        let overallDeadline = DispatchTime.now().uptimeNanoseconds + Self.totalCollectBudgetNanoseconds
        var pendingQueue: [UsageSource] = []

        func runSource(_ source: UsageSource, sliceDeadline: UInt64) async throws -> Bool {
            var status = try database.read(UsageSourceStatus.self, table: "usage_config", id: source.rawValue) ?? UsageSourceStatus(source: source)
            guard status.enabled else { return false }
            status.pending = false
            status.incomplete = false
            database.rejectedFutureDates = false
            do {
                let result = source == .antigravity
                    ? try await collectAntiGravity(deadline: sliceDeadline)
                    : try await collectSource(source, deadline: sliceDeadline)
                status.message = result.message
                status.pending = result.pending
                status.incomplete = result.incomplete || database.rejectedFutureDates
                if database.rejectedFutureDates { status.message = "部分记录时间异常，未计入无法核验的部分" }
            } catch is CancellationError { throw CancellationError() }
            catch let error as UsageReadError { status.message = error.localizedDescription; status.incomplete = true }
            catch { status.message = "读取受阻，统计可能不完整；请检查工具数据目录权限后重试"; status.incomplete = true }
            // Freeze the correction boundary while its isolated historical rebuild is running.
            if status.pending != true, !historySources.contains(source) { try database.sealHistory(source: source) }
            // A page action can disable a source while the collector is suspended.
            if try database.read(UsageSourceStatus.self, table: "usage_config", id: source.rawValue)?.enabled == false { return false }
            status.lastCheckedAt = .now
            try database.save(status, table: "usage_config", id: source.rawValue)
            await Task.yield()
            return status.pending == true
        }

        // Pass 1 gives every enabled source a fair 500ms first slice so fast sources complete immediately,
        // then the catch-up drain loop hands the remaining budget to any heavy pending source (e.g. Codex).
        let firstPassSliceNanoseconds: UInt64 = 500_000_000
        for source in UsageSource.allCases {
            try Task.checkCancellation()
            let status = try database.read(UsageSourceStatus.self, table: "usage_config", id: source.rawValue) ?? UsageSourceStatus(source: source)
            guard status.enabled else { continue }
            if scheduled, status.pending != true, let checked = status.lastCheckedAt, Date.now.timeIntervalSince(checked) < 60 { continue }
            let now = DispatchTime.now().uptimeNanoseconds
            let slice = now < overallDeadline
                ? min(overallDeadline, now + firstPassSliceNanoseconds)
                : now + 200_000_000
            let stillPending = try await runSource(source, sliceDeadline: slice)
            if stillPending { pendingQueue.append(source) }
        }

        // Drain any still-pending sources within the remaining overall catch-up budget instead of
        // returning early and sleeping between tiny chunks.
        forceDiscovery = false
        while !pendingQueue.isEmpty && DispatchTime.now().uptimeNanoseconds < overallDeadline {
            try Task.checkCancellation()
            var nextPending: [UsageSource] = []
            let count = pendingQueue.count
            for source in pendingQueue {
                try Task.checkCancellation()
                let now = DispatchTime.now().uptimeNanoseconds
                guard now < overallDeadline else {
                    nextPending.append(source)
                    continue
                }
                let share = count == 1 ? (overallDeadline - now) : min(overallDeadline - now, Self.collectionSliceNanoseconds)
                if try await runSource(source, sliceDeadline: now + share) {
                    nextPending.append(source)
                }
            }
            pendingQueue = nextPending
        }

        try await advanceHistoryRebuild()
        try database.maintain()
        return try snapshot()
    }

    private func collectSource(_ source: UsageSource, deadline: UInt64) async throws -> UsageCollectionState {
        let inventory = try discoverFiles(source, deadline: deadline)
        if inventory.pending { return .completed(incomplete: inventory.incomplete, pending: true, success: "") }
        guard inventory.found else { return UsageCollectionState(message: "未找到数据目录；可添加此工具的自定义记录目录") }
        let ordered = inventory.files
        var incomplete = inventory.incomplete || roundIncomplete[source, default: false]
        guard !ordered.isEmpty else { return UsageCollectionState(message: incomplete ? "目录读取不完整，请检查访问权限" : "记录目录中尚无可采集用量", incomplete: incomplete) }
        var outstanding = (remainingFiles[source] ?? Set(ordered)).intersection(ordered)
        guard try prepareReplay(ordered, source: source, deadline: deadline, inventoryRevision: inventory.revision) else {
            return .completed(incomplete: incomplete, pending: true, success: "")
        }
        if source == .codex { codexIgnored = [] }
        let rotationKey = "rotation-v2|" + source.rawValue
        var rotation = try database.read(UsageLogCursor.self, table: "usage_cursors", id: rotationKey) ?? UsageLogCursor()
        let start = Int(rotation.offset % UInt64(ordered.count))
        let latest = inventory.latest.flatMap { ordered.firstIndex(of: $0) } ?? start
        let active = ordered.indices.filter { partialLogs[usageHash("logs-v2|" + source.rawValue + ordered[$0].path)] != nil }
        let preferred = [latest] + active.filter { $0 != latest }
        var restIndices = (0..<ordered.count).map { (start + $0) % ordered.count }.filter { !preferred.contains($0) && outstanding.contains(ordered[$0]) }
        // Sort remaining pending files largest-first (Magpie strategy) so huge rollouts run concurrently first.
        if restIndices.count > 1 {
            var sizes: [Int: UInt64] = [:]
            sizes.reserveCapacity(restIndices.count)
            for idx in restIndices {
                sizes[idx] = (try? FileManager.default.attributesOfItem(atPath: ordered[idx].path)[.size] as? NSNumber)?.uint64Value ?? 0
            }
            restIndices.sort { (sizes[$0] ?? 0) > (sizes[$1] ?? 0) }
        }
        let indices = preferred + restIndices

        // Partition files into non-log files (SQLite ledgers, JSON documents, zstd) and plain JSONL/log files.
        var logQueue: [URL] = []
        var replayParentSet = Set<URL>()
        if source == .codex {
            for dep in replayParents.values {
                replayParentSet.formUnion(dep.parents)
            }
        }

        for (position, index) in indices.enumerated() {
            try Task.checkCancellation()
            if DispatchTime.now().uptimeNanoseconds > deadline, position > 0 { break }
            let file = ordered[index]
            if source == .dsh {
                if dshUnreadable.contains(file) {
                    incomplete = true
                    outstanding.remove(file)
                    try database.observeCursor(usageCursorID(file, source: source), source: source, complete: false, changed: false)
                    continue
                }
                if dshIgnored.contains(file) { outstanding.remove(file); continue }
            }
            switch file.pathExtension {
            case "db", "sqlite":
                do {
                    let result = try collectLedger(file, source: source, deadline: deadline)
                    incomplete = incomplete || result.incomplete
                    if result.pending { outstanding.insert(file) } else { outstanding.remove(file) }
                    try database.observeCursor(usageCursorID(file, source: source), source: source, complete: !result.pending && !result.incomplete, changed: result.didRead, pending: result.pending)
                } catch is CancellationError { throw CancellationError() }
                catch { incomplete = true; outstanding.remove(file); try database.observeCursor(usageCursorID(file, source: source), source: source, complete: false, changed: false) }
                if position > 0 || ordered.count == 1 { rotation.offset = UInt64((index + 1) % ordered.count) }
            case "json":
                do {
                    let result = try collectDocument(file, source: source, deadline: deadline)
                    incomplete = incomplete || result.incomplete
                    if result.pending { outstanding.insert(file) } else { outstanding.remove(file) }
                    try database.observeCursor(usageCursorID(file, source: source), source: source, complete: !result.pending && !result.incomplete, changed: result.didRead, pending: result.pending)
                } catch is CancellationError { throw CancellationError() }
                catch { incomplete = true; outstanding.remove(file); try database.observeCursor(usageCursorID(file, source: source), source: source, complete: false, changed: false) }
                if position > 0 || ordered.count == 1 { rotation.offset = UInt64((index + 1) % ordered.count) }
            case "zstd":
                do {
                    let result = try collectCompressedLog(file, source: source)
                    incomplete = incomplete || result.incomplete
                    if result.pending { outstanding.insert(file) } else { outstanding.remove(file) }
                    try database.observeCursor(usageCursorID(file, source: source), source: source, complete: !result.pending && !result.incomplete, changed: result.didRead, pending: result.pending)
                } catch is CancellationError { throw CancellationError() }
                catch UsageReadError.compression { throw UsageReadError.compression }
                catch { incomplete = true; outstanding.remove(file); try database.observeCursor(usageCursorID(file, source: source), source: source, complete: false, changed: false) }
                if position > 0 || ordered.count == 1 { rotation.offset = UInt64((index + 1) % ordered.count) }
            default:
                logQueue.append(file)
            }
        }

        // Process JSONL / plain log files with continuous draining & bounded parallel workers!
        if !logQueue.isEmpty {
            let horizonCutoff = horizonFastSkipCutoff()
            let dshParentsSnapshot = source == .dsh ? dshParents : [:]
            var readyItems: [LogFileWorkItem] = []
            readyItems.reserveCapacity(logQueue.count)

            // Resolve Codex replay dependencies & load cursors on the actor before fanning out pure file parsing.
            var replayBudget = 64 * 1_024 * 1_024
            for file in logQueue {
                try Task.checkCancellation()
                if source == .codex {
                    do {
                        let ready = try resolveReplay(file, budget: &replayBudget)
                        if !ready {
                            outstanding.insert(file)
                            continue
                        }
                        if codexIgnored.contains(file) {
                            outstanding.remove(file)
                            try database.observeCursor(usageCursorID(file, source: source), source: source, complete: true, changed: false, pending: false)
                            continue
                        }
                    } catch is CancellationError { throw CancellationError() }
                    catch {
                        incomplete = true
                        outstanding.remove(file)
                        try database.observeCursor(usageCursorID(file, source: source), source: source, complete: false, changed: false)
                        continue
                    }
                }
                let key = usageHash("logs-v2|" + source.rawValue + file.path)
                let cursor = try database.readCursor(key) ?? UsageLogCursor()
                let partial = partialLogs.removeValue(forKey: key)
                let companion: String
                do {
                    companion = try companionFingerprint(file, source: source)
                        + (source == .codex ? "canonical-v4-pages|cruise-v1|" : "")
                        + (source == .dsh ? "speed-v1|" : "")
                        + (source == .droid ? "droid-v3|" : "")
                        + (codexReplay[file]?.fingerprint ?? "")
                } catch {
                    incomplete = true
                    outstanding.remove(file)
                    try database.observeCursor(key, source: source, complete: false, changed: false)
                    continue
                }
                let size = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.uint64Value ?? 0
                readyItems.append(LogFileWorkItem(
                    file: file,
                    key: key,
                    cursor: cursor,
                    partial: partial,
                    companion: companion,
                    replaySkip: codexReplay[file]?.skip,
                    isReplayParent: replayParentSet.contains(file),
                    size: size
                ))
            }

            // Drain ready log files in parallel waves (and keep draining any large file that hit a checkpoint!)
            var pendingItems = readyItems
            var didAnyRound = false
            while !pendingItems.isEmpty {
                try Task.checkCancellation()
                if didAnyRound && DispatchTime.now().uptimeNanoseconds >= deadline { break }
                didAnyRound = true

                let waveCount = min(pendingItems.count, Self.parallelReaderLimit * 4)
                let wave = Array(pendingItems.prefix(waveCount))
                pendingItems.removeFirst(waveCount)

                let workerCount = min(Self.parallelReaderLimit, wave.count)
                let waveResults: [LogFileWorkResult]
                if wave.count == 1 || workerCount == 1 {
                    waveResults = wave.map { item in
                        Self.readLogFile(
                            item, source: source, dshParents: dshParentsSnapshot,
                            horizonCutoff: horizonCutoff, deadline: deadline
                        )
                    }
                } else {
                    waveResults = await withTaskGroup(of: (Int, LogFileWorkResult).self, returning: [LogFileWorkResult].self) { group in
                        var launched = 0
                        var results = Array<LogFileWorkResult?>(repeating: nil, count: wave.count)
                        while launched < min(workerCount, wave.count) {
                            let idx = launched
                            let item = wave[idx]
                            group.addTask(priority: .utility) {
                                let res = Self.readLogFile(
                                    item, source: source, dshParents: dshParentsSnapshot,
                                    horizonCutoff: horizonCutoff, deadline: deadline
                                )
                                return (idx, res)
                            }
                            launched += 1
                        }
                        while let (idx, res) = await group.next() {
                            results[idx] = res
                            if launched < wave.count && DispatchTime.now().uptimeNanoseconds < deadline {
                                let nextIdx = launched
                                let item = wave[nextIdx]
                                group.addTask(priority: .utility) {
                                    let r = Self.readLogFile(
                                        item, source: source, dshParents: dshParentsSnapshot,
                                        horizonCutoff: horizonCutoff, deadline: deadline
                                    )
                                    return (nextIdx, r)
                                }
                                launched += 1
                            }
                        }
                        return results.compactMap { $0 }
                    }
                }

                var batchCommits: [UsageCommitItem] = []
                batchCommits.reserveCapacity(waveResults.count)
                var nonCommitObs: [(String, Bool, Bool, Bool)] = []
                var requeued: [LogFileWorkItem] = []

                for (pos, res) in waveResults.enumerated() {
                    if let partial = res.partial {
                        if partialLogs.count >= 64,
                           let idle = partialLogs.first(where: { $0.value.waitingForAppend })?.key {
                            partialLogs[idle] = nil
                        }
                        if partialLogs.count < 64 {
                            partialLogs[res.key] = partial
                        }
                    }
                    if res.failed {
                        incomplete = true
                        outstanding.remove(res.file)
                        nonCommitObs.append((res.key, false, false, false))
                        continue
                    }
                    incomplete = incomplete || res.incomplete
                    if res.pending {
                        outstanding.insert(res.file)
                    } else {
                        outstanding.remove(res.file)
                    }
                    if var commitItem = res.commitItem {
                        commitItem.observeSource = source
                        commitItem.observeComplete = !res.pending && !res.incomplete
                        commitItem.observeChanged = res.didRead
                        commitItem.observePending = res.pending
                        batchCommits.append(commitItem)
                        // If a giant file hit its checkpoint (64 MiB / 8,000 records) and we still have
                        // budget left in this slice, immediately re-queue it to keep draining!
                        if res.pending && DispatchTime.now().uptimeNanoseconds < deadline {
                            var nextItem = wave[pos]
                            nextItem.cursor = commitItem.cursor
                            nextItem.partial = partialLogs.removeValue(forKey: res.key)
                            requeued.append(nextItem)
                        }
                    } else {
                        nonCommitObs.append((res.key, !res.pending && !res.incomplete, res.didRead, res.pending))
                    }
                }

                if !batchCommits.isEmpty {
                    try database.commitBatch(batchCommits)
                }
                for obs in nonCommitObs {
                    try database.observeCursor(obs.0, source: source, complete: obs.1, changed: obs.2, pending: obs.3)
                }
                if !requeued.isEmpty {
                    pendingItems.insert(contentsOf: requeued, at: 0)
                }
            }

            // Put back any untouched partialLogs for items that weren't reached before deadline
            for item in pendingItems {
                if let partial = item.partial, partialLogs.count < 64 {
                    partialLogs[item.key] = partial
                }
            }
        }

        try database.save(rotation, table: "usage_cursors", id: rotationKey)
        remainingFiles[source] = outstanding
        roundIncomplete[source] = outstanding.isEmpty ? nil : incomplete
        return .completed(incomplete: incomplete, pending: !outstanding.isEmpty,
            success: "增量检查完成；仅统计日志明确提供的用量与时间")
    }

    private nonisolated static func readLogFile(
        _ item: LogFileWorkItem,
        source: UsageSource,
        dshParents: [String: (String, Int)],
        horizonCutoff: Double?,
        deadline: UInt64
    ) -> LogFileWorkResult {
        let file = item.file
        let key = item.key
        do {
            try UsageDatabase.checkPath(file)
            let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
            let size = (attributes[.size] as? NSNumber)?.uint64Value ?? 0
            let modified = (attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
            let signature = "\(attributes[.systemNumber] ?? 0)-\(attributes[.systemFileNumber] ?? 0)"
            var cursor = item.cursor
            let companion = item.companion

            if cursor.signature == signature, cursor.offset == size, cursor.modified == modified, cursor.layer == companion {
                return LogFileWorkResult(file: file, key: key, incomplete: cursor.incomplete, pending: false, didRead: false)
            }

            // Fast-skip untouched files strictly older than the 92-day retention horizon (except Kiro baselines & replay parents).
            if let horizonCutoff, source != .kiro, !item.isReplayParent, modified > 0, modified < horizonCutoff, !cursor.incomplete {
                cursor.offset = size
                cursor.signature = signature
                cursor.modified = modified
                cursor.layer = companion
                return LogFileWorkResult(
                    file: file, key: key,
                    commitItem: UsageCommitItem(cursor: cursor, id: key, replace: true),
                    incomplete: false, pending: false, didRead: false
                )
            }

            let handle = try UsageDatabase.inputHandle(file, pathChecked: true)
            defer { try? handle.close() }
            func boundary(at offset: UInt64) throws -> String {
                let length = min(offset, 256)
                try handle.seek(toOffset: offset - length)
                return usageHashData(try handle.read(upToCount: Int(length)) ?? Data())
            }

            if cursor.offset > 0, try (cursor.signature != signature || size < cursor.offset ||
                boundary(at: cursor.offset) != cursor.boundaryHash || cursor.layer != companion) {
                cursor = UsageLogCursor()
            }
            if cursor.offset == 0 {
                cursor.generation = UUID().uuidString
                cursor.session = UsageSourcePaths.sessionIdentity(file, source: source)
                cursor.replaySkip = item.replaySkip
                try Self.applyCompanionStatic(file, source: source, cursor: &cursor)
            }
            cursor.signature = signature
            cursor.layer = companion

            var partial = item.partial
            if let saved = partial, try (saved.start != cursor.offset || saved.signature != signature || saved.layer != companion ||
                saved.readOffset > size || boundary(at: saved.readOffset) != saved.boundary) {
                partial = nil
            }

            var decoded = UsageDecoded()
            var totalBytesRead = 0
            var readStart = partial?.readOffset ?? cursor.offset
            try handle.seek(toOffset: readStart)

            // Stream continuously in 4 MiB chunks until EOF, checkpoint budget, or slice deadline!
            while readStart < size {
                if Task.isCancelled { break }
                if totalBytesRead > 0 {
                    if totalBytesRead >= Self.logCheckpointByteLimit
                        || decoded.records.count + decoded.activities.count >= Self.logCheckpointRecordLimit
                        || DispatchTime.now().uptimeNanoseconds >= deadline {
                        break
                    }
                }
                let toRead = Int(min(UInt64(Self.logReadChunkBytes), size - readStart))
                guard toRead > 0, let data = try handle.read(upToCount: toRead), !data.isEmpty else { break }
                totalBytesRead += data.count
                var start = 0

                if var saved = partial {
                    if let newline = data.firstIndex(of: 10) {
                        saved.projection.append(data.subdata(in: 0..<newline))
                        do {
                            var line = saved.prefix
                            line.append(try saved.projection.finish()); line.append(10)
                            _ = try Self.decodeLinesStatic(line, source: source, dshParents: dshParents, cursor: &cursor, result: &decoded)
                        } catch { cursor.incomplete = true; cursor.position = (cursor.position ?? 0) + 1 }
                        start = newline + 1
                        cursor.offset = readStart + UInt64(start)
                        partial = nil
                    } else {
                        saved.projection.append(data)
                        saved.readOffset += UInt64(data.count)
                        partial = saved
                        start = data.count
                    }
                }
                if start < data.count {
                    let rest = start == 0 ? data : data.subdata(in: start..<data.count)
                    let consumed = try Self.decodeLinesStatic(rest, source: source, dshParents: dshParents, cursor: &cursor, result: &decoded)
                    cursor.offset += UInt64(consumed)
                    if consumed < rest.count {
                        let tail = rest.subdata(in: consumed..<rest.count)
                        var projection = UsageJSONProjection(retainText: [.cline, .roo].contains(source))
                        var prefix = Data()
                        if source == .kiro, let brace = tail.firstIndex(of: 123), brace < 4096 {
                            prefix = tail.subdata(in: 0..<brace)
                            projection.append(tail.subdata(in: brace..<tail.count))
                        } else {
                            projection.append(tail)
                        }
                        partial = UsagePartialLog(projection: projection, prefix: prefix, start: cursor.offset,
                            readOffset: readStart + UInt64(data.count), boundary: "", signature: signature, layer: companion)
                    }
                }
                readStart += UInt64(data.count)
            }

            if var saved = partial {
                saved.boundary = try boundary(at: saved.readOffset)
                saved.waitingForAppend = saved.readOffset == size
                partial = saved
            }
            cursor.boundaryHash = try boundary(at: cursor.offset)
            cursor.modified = modified
            let readEnd = partial?.readOffset ?? cursor.offset
            let finished = readEnd >= size
            if source == .droid, finished {
                try Self.appendDroidUsageStatic(file, cursor: cursor, fileModified: modified > 0 ? Date(timeIntervalSince1970: modified) : nil, result: &decoded)
            }
            let commitItem = UsageCommitItem(
                records: decoded.records,
                cursor: cursor,
                id: key,
                replace: true,
                activities: decoded.activities,
                credits: decoded.credits,
                speed: decoded.speed,
                sweep: cursor.offset == size && !cursor.incomplete
            )
            return LogFileWorkResult(
                file: file,
                key: key,
                commitItem: commitItem,
                partial: partial,
                bytes: totalBytesRead,
                incomplete: cursor.incomplete || (cursor.offset < size && readEnd == size),
                pending: !finished,
                didRead: totalBytesRead > 0
            )
        } catch {
            return LogFileWorkResult(file: file, key: key, incomplete: true, pending: false, didRead: false, failed: true)
        }
    }

    func decodeLines(_ data: Data, source: UsageSource, cursor: inout UsageLogCursor, result: inout UsageDecoded) throws -> Int {
        try Self.decodeLinesStatic(data, source: source, dshParents: dshParents, cursor: &cursor, result: &result)
    }

    nonisolated static func decodeLinesStatic(
        _ data: Data,
        source: UsageSource,
        dshParents: [String: (String, Int)],
        cursor: inout UsageLogCursor,
        result: inout UsageDecoded
    ) throws -> Int {
        let projectSmallThreshold: Int
        switch source {
        case .claudeCode, .pi, .omp, .craftAgent, .openclaw, .droid, .workbuddy:
            projectSmallThreshold = 16_384
        default:
            projectSmallThreshold = 1_048_576
        }

        let start = try UsageJSONLines.forEachLine(in: data) { lineBytes in
            try Task.checkCancellation()
            cursor.position = (cursor.position ?? 0) + 1
            if cursor.skippingLine == true { cursor.skippingLine = false; return }
            guard lineBytes.count > 0 else { return }

            do {
                var item: UsageDecoded
                if source == .kiro {
                    if UsageLineFilter.canSkip(lineBytes, source: .kiro) { return }
                    let slice = Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: lineBytes.baseAddress!),
                                     count: lineBytes.count, deallocator: .none)
                    item = try UsageDocumentDecoder.kiro(slice)
                } else if source == .codex {
                    guard let metadata = try UsageCodexMetadata.decode(lineBytes) else { return }
                    item = try UsageAdditionalLogs.decode(metadata, source: .codex, cursor: &cursor)
                } else {
                    if UsageLineFilter.canSkip(lineBytes, source: source) { return }
                    let object: [String: Any]
                    if lineBytes.count > projectSmallThreshold {
                        var projection = UsageJSONProjection(retainText: [.cline, .roo].contains(source))
                        projection.append(lineBytes)
                        let payload = try projection.finish()
                        guard let value = try JSONSerialization.jsonObject(with: payload) as? [String: Any] else {
                            throw UsageReadError.incompatible
                        }
                        object = value
                    } else {
                        let slice = Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: lineBytes.baseAddress!),
                                         count: lineBytes.count, deallocator: .none)
                        guard let value = try JSONSerialization.jsonObject(with: slice) as? [String: Any] else {
                            throw UsageReadError.incompatible
                        }
                        object = value
                    }
                    item = try UsageAdditionalLogs.decode(object, source: source, cursor: &cursor)
                    if source == .dsh { try Self.canonicalizeDSH(object, cursor: cursor, dshParents: dshParents, result: &item) }
                }
                result.merge(item)
            } catch {
                cursor.incomplete = true
            }
        }
        if start < data.count {
            let canSkipTail = cursor.skippingLine == true || (source == .codex && data.withUnsafeBytes { buf in
                UsageCodexMetadata.ignores(UnsafeRawBufferPointer(rebasing: buf[start..<buf.count]))
            })
            if canSkipTail {
                cursor.skippingLine = true
                return data.count
            }
        }
        return start
    }
}
