import AIBroDomain
import CryptoKit
import Foundation

struct UsageReadBatch {
    var bytes = 0
    var incomplete = false
    var pending = false
    var didRead = false
}

struct UsageCollectionState {
    var message: String
    var pending = false
    var incomplete = false
    static func completed(incomplete: Bool, pending: Bool, success: String) -> Self {
        Self(message: pending
            ? (incomplete ? "正在补齐历史记录；另有部分格式不支持或读取受限" : "正在补齐历史记录，当前统计尚不完整")
            : (incomplete ? "可读取记录已检查；部分格式不支持或读取受限，统计不完整" : success), pending: pending, incomplete: incomplete)
    }
}

public actor UsageMonitor {
    let database: UsageDatabase
    let home: URL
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
    private var collectionInProgress = false
    static let collectionSliceNanoseconds: UInt64 = 150_000_000
    var fileInventory: [UsageSource: UsageFileInventory] = [:]
    var remainingFiles: [UsageSource: Set<URL>] = [:]
    var roundIncomplete: [UsageSource: Bool] = [:]
    var partialLogs: [String: UsagePartialLog] = [:]
    var antiGravityTiming: (file: URL, fingerprint: String, dates: [String: Date], incomplete: Bool)?
    private var demandDrivenQueries = false
    public func useDemandDrivenQueries() { demandDrivenQueries = true }
    public func queryMetrics() -> UsageQueryMetrics { database.queryMetrics }
    public func query(_ query: UsageReadQuery, now: Date = Date()) throws -> UsageSnapshot {
        try database.snapshot(now: now, query: query)
    }
    public init(storageURL: URL, toolHome: URL, configurationKey: SymmetricKey? = nil, clock: @escaping @Sendable () -> Date = { .now }) throws {
        database = try UsageDatabase(url: storageURL, clock: clock)
        home = toolHome
        self.configurationKey = configurationKey
        historySources = try database.read([UsageSource].self, table: "usage_settings", id: "history-rebuild-sources") ?? []
        if !historySources.isEmpty {
            let stage = storageURL.appendingPathExtension("rebuild")
            if FileManager.default.fileExists(atPath: stage.path) {
                historyRebuild = try UsageMonitor(rebuilding: stage, toolHome: toolHome, configurationKey: configurationKey)
            } else {
                try database.cancelHistoryRebuild(sources: historySources, notice: "历史核对暂存记录缺失，保留原汇总；可重新索引")
                historySources = []
            }
        }
    }
    init(rebuilding storageURL: URL, toolHome: URL, configurationKey: SymmetricKey?) throws {
        database = try UsageDatabase(url: storageURL, isRebuilding: true)
        home = toolHome; self.configurationKey = configurationKey
    }
    public func snapshot() throws -> UsageSnapshot {
        var result = try demandDrivenQueries ? database.statusSnapshot() : database.snapshot()
        result.roots = try (database.read([UsageStoredRoot].self, table: "usage_settings", id: "roots") ?? [])
            .map { UsageRootProjection(id: $0.id, source: $0.source, name: $0.name) }
        return result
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
        status.enabled = enabled
        status.pending = nil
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
        for source in UsageSource.allCases {
            try Task.checkCancellation()
            var status = try database.read(UsageSourceStatus.self, table: "usage_config", id: source.rawValue) ?? UsageSourceStatus(source: source)
            guard status.enabled else { continue }
            if scheduled, status.pending != true, let checked = status.lastCheckedAt, Date.now.timeIntervalSince(checked) < 60 { continue }
            status.pending = false
            status.incomplete = false
            database.rejectedFutureDates = false
            do {
                let result = try source == .antigravity ? collectAntiGravity() : collectSource(source)
                status.message = result.message
                status.pending = result.pending
                status.incomplete = result.incomplete || database.rejectedFutureDates
                if database.rejectedFutureDates { status.message = "部分记录时间异常，未计入无法核验的部分" }
            } catch is CancellationError { throw CancellationError() }
            catch let error as UsageReadError { status.message = error.localizedDescription; status.incomplete = true }
            catch { status.message = "读取受阻，统计可能不完整；请检查工具数据目录权限后重试"; status.incomplete = true }
            // Freeze the correction boundary while its isolated historical rebuild is running.
            // Otherwise a long rebuild could overwrite a day sealed after the rebuild began.
            if status.pending != true, !historySources.contains(source) { try database.sealHistory(source: source) }
            status.lastCheckedAt = .now
            try database.save(status, table: "usage_config", id: source.rawValue)
            // Each source has committed its batch. Let visible reads enter the owner
            // before starting another source; no SQLite transaction crosses this await.
            await Task.yield()
        }
        try await advanceHistoryRebuild()
        try database.maintain()
        return try snapshot()
    }

    private func collectSource(_ source: UsageSource) throws -> UsageCollectionState {
        let deadline = DispatchTime.now().uptimeNanoseconds + Self.collectionSliceNanoseconds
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
        var remaining = 16 * 1_024 * 1_024
        let latest = inventory.latest.flatMap { ordered.firstIndex(of: $0) } ?? start
        let active = ordered.indices.filter { partialLogs[usageHash("logs-v2|" + source.rawValue + ordered[$0].path)] != nil }
        let preferred = [latest] + active.filter { $0 != latest }
        let indices = preferred + (0..<ordered.count).map { (start + $0) % ordered.count }.filter { !preferred.contains($0) && outstanding.contains(ordered[$0]) }
        for (position, index) in indices.enumerated() {
            try Task.checkCancellation()
            if remaining <= 0 || DispatchTime.now().uptimeNanoseconds > deadline { break }
            let file = ordered[index]
            do {
                if source == .dsh {
                    if dshUnreadable.contains(file) { throw UsageReadError.incompatible }
                    if dshIgnored.contains(file) { outstanding.remove(file); continue }
                }
                let result: UsageReadBatch
                switch file.pathExtension {
                case "db", "sqlite": result = try collectLedger(file, source: source)
                case "json": result = try collectDocument(file, source: source)
                case "zstd": result = try collectCompressedLog(file, source: source)
                default: result = try collectLog(file, source: source, budget: min(remaining, (position == 0 ? 4 : 8) * 1_024 * 1_024))
                }
                remaining -= result.bytes
                incomplete = incomplete || result.incomplete
                if result.pending { outstanding.insert(file) } else { outstanding.remove(file) }
                try database.observeCursor(usageCursorID(file, source: source), source: source, complete: !result.pending && !result.incomplete, changed: result.didRead, pending: result.pending)
            } catch is CancellationError { throw CancellationError() }
            catch UsageReadError.compression { throw UsageReadError.compression }
            catch { incomplete = true; outstanding.remove(file); try database.observeCursor(usageCursorID(file, source: source), source: source, complete: false, changed: false) }
            if position > 0 || ordered.count == 1 { rotation.offset = UInt64((index + 1) % ordered.count) }
        }
        try database.save(rotation, table: "usage_cursors", id: rotationKey)
        remainingFiles[source] = outstanding
        roundIncomplete[source] = outstanding.isEmpty ? nil : incomplete
        return .completed(incomplete: incomplete, pending: !outstanding.isEmpty,
            success: "增量检查完成；仅统计日志明确提供的用量与时间")
    }

    private func collectLog(_ file: URL, source: UsageSource, budget: Int) throws -> UsageReadBatch {
        var replayBytes = 0
        if source == .codex {
            var remaining = budget
            let ready = try resolveReplay(file, budget: &remaining)
            replayBytes = budget - remaining
            if !ready { return UsageReadBatch(bytes: replayBytes, pending: true) }
            if codexIgnored.contains(file) { return UsageReadBatch(bytes: replayBytes) }
        }
        let logBudget = budget - replayBytes
        guard logBudget > 0 else { return UsageReadBatch(bytes: replayBytes, pending: true) }
        try UsageDatabase.checkPath(file)
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        let size = (attributes[.size] as? NSNumber)?.uint64Value ?? 0
        let modified = (attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let signature = "\(attributes[.systemNumber] ?? 0)-\(attributes[.systemFileNumber] ?? 0)"
        let key = usageHash("logs-v2|" + source.rawValue + file.path)
        var cursor = try database.readCursor(key) ?? UsageLogCursor()
        // 定向重放碰撞：新落地量纲把该来源的 layer 撞一次，触发已读完文件的一次性完整重放；
        // 记录与速度行均以 ID 幂等覆盖，任何已读文件不会因此双计。
        let companion = try companionFingerprint(file, source: source)
            + (source == .codex ? "canonical-v4-pages|cruise-v1|" : "")
            + (source == .dsh ? "speed-v1|" : "")
            + (codexReplay[file]?.fingerprint ?? "")
        if cursor.signature == signature, cursor.offset == size, cursor.modified == modified, cursor.layer == companion {
            return UsageReadBatch(bytes: replayBytes, incomplete: cursor.incomplete)
        }
        let handle = try UsageDatabase.inputHandle(file)
        defer { try? handle.close() }
        func boundary(at offset: UInt64) throws -> String {
            let length = min(offset, 256)
            try handle.seek(toOffset: offset - length)
            return SHA256.hash(data: try handle.read(upToCount: Int(length)) ?? Data()).map { String(format: "%02x", $0) }.joined()
        }
        if cursor.offset > 0, try (cursor.signature != signature || size < cursor.offset ||
            boundary(at: cursor.offset) != cursor.boundaryHash || cursor.layer != companion) {
            cursor = UsageLogCursor()
        }
        if cursor.offset == 0 {
            cursor.generation = UUID().uuidString
            cursor.session = UsageSourcePaths.sessionIdentity(file, source: source)
            cursor.replaySkip = codexReplay[file]?.skip
            try applyCompanion(file, source: source, cursor: &cursor)
        }
        cursor.signature = signature
        cursor.layer = companion
        var partial = partialLogs.removeValue(forKey: key)
        if let saved = partial, try (saved.start != cursor.offset || saved.signature != signature || saved.layer != companion ||
            saved.readOffset > size || boundary(at: saved.readOffset) != saved.boundary) { partial = nil }
        let readStart = partial?.readOffset ?? cursor.offset
        try handle.seek(toOffset: readStart)
        let data = try handle.read(upToCount: logBudget) ?? Data()
        var decoded = UsageDecoded()
        var start = 0
        if var saved = partial {
            if let newline = data.firstIndex(of: 10) {
                saved.projection.append(data.subdata(in: 0..<newline))
                do {
                    var line = saved.prefix
                    line.append(try saved.projection.finish()); line.append(10)
                    _ = try decodeLines(line, source: source, cursor: &cursor, result: &decoded)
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
            let rest = data.subdata(in: start..<data.count)
            let consumed = try decodeLines(rest, source: source, cursor: &cursor, result: &decoded)
            cursor.offset += UInt64(consumed)
            if consumed < rest.count, partialLogs.count >= 64,
               let idle = partialLogs.first(where: { $0.value.waitingForAppend })?.key { partialLogs[idle] = nil }
            if consumed < rest.count, partialLogs.count < 64 {
                let tail = rest.subdata(in: consumed..<rest.count)
                var projection = UsageJSONProjection(retainText: [.cline, .roo].contains(source))
                var prefix = Data()
                if source == .kiro, let brace = tail.firstIndex(of: 123), brace < 4096 {
                    prefix = tail.subdata(in: 0..<brace)
                    projection.append(tail.subdata(in: brace..<tail.count))
                } else { projection.append(tail) }
                partial = UsagePartialLog(projection: projection, prefix: prefix, start: cursor.offset,
                    readOffset: readStart + UInt64(data.count), boundary: "", signature: signature, layer: companion)
            }
        }
        if var saved = partial {
            saved.boundary = try boundary(at: saved.readOffset)
            saved.waitingForAppend = saved.readOffset == size
            partialLogs[key] = saved
        }
        cursor.boundaryHash = try boundary(at: cursor.offset)
        cursor.modified = modified
        if source == .droid { try appendDroidUsage(file, cursor: cursor, result: &decoded) }
        try database.commit(decoded.records, cursor: cursor, id: key, replace: true, activities: decoded.activities,
                            credits: decoded.credits, speed: decoded.speed, sweep: cursor.offset == size && !cursor.incomplete)
        let readEnd = partial?.readOffset ?? cursor.offset
        return UsageReadBatch(bytes: data.count + replayBytes,
                              incomplete: cursor.incomplete || (cursor.offset < size && readEnd == size),
                              pending: readEnd < size, didRead: !data.isEmpty)
    }

    func decodeLines(_ data: Data, source: UsageSource, cursor: inout UsageLogCursor, result: inout UsageDecoded) throws -> Int {
        var start = data.startIndex
        for range in UsageJSONLines.ranges(data) {
            try Task.checkCancellation()
            let line = data.subdata(in: range)
            start = range.upperBound + 1
            cursor.position = (cursor.position ?? 0) + 1
            if cursor.skippingLine == true { cursor.skippingLine = false; continue }
            if !line.isEmpty {
                do {
                    var item: UsageDecoded
                    if source == .kiro { item = try UsageDocumentDecoder.kiro(line) }
                    else {
                        let object: [String: Any]
                        if source == .codex {
                            guard let metadata = try UsageCodexMetadata.decode(line) else { continue }
                            object = metadata
                        } else {
                            let payload: Data
                            if line.count > 1_048_576 {
                                var projection = UsageJSONProjection(retainText: [.cline, .roo].contains(source))
                                projection.append(line)
                                payload = try projection.finish()
                            } else { payload = line }
                            guard let value = try JSONSerialization.jsonObject(with: payload) as? [String: Any] else { throw UsageReadError.incompatible }
                            object = value
                        }
                        item = try UsageAdditionalLogs.decode(object, source: source, cursor: &cursor)
                        if source == .dsh { try canonicalizeDSH(object, cursor: cursor, result: &item) }
                    }
                    result.merge(item)
                } catch { cursor.incomplete = true }
            }
        }
        if start < data.count, cursor.skippingLine == true ||
            (source == .codex && UsageCodexMetadata.ignores(data.subdata(in: start..<data.count))) {
            cursor.skippingLine = true
            return data.count
        }
        return start
    }
}
