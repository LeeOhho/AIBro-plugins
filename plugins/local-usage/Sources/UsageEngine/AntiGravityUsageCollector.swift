import AIBroDomain
import Foundation
import SQLite3

private struct AntiGravityFileResult: Sendable {
    var file: URL
    var key: String
    var commitItem: UsageCommitItem?
    var incomplete: Bool = false
    var pending: Bool = false
    var didRead: Bool = false
    var failed: Bool = false
}

extension UsageMonitor {
    private static let antiGravityLayer = "antigravity-magpie-v3"

    func collectAntiGravity(deadline: UInt64) async throws -> UsageCollectionState {
        let inventory = try discoverFiles(.antigravity, deadline: deadline)
        if inventory.pending { return .completed(incomplete: inventory.incomplete, pending: true, success: "") }
        let files = inventory.files
        var incomplete = inventory.incomplete || roundIncomplete[.antigravity, default: false]
        guard inventory.found else { return UsageCollectionState(message: "未找到 AntiGravity App 或 CLI 默认记录目录") }
        guard !files.isEmpty else { return UsageCollectionState(message: incomplete ? "旧版 .pb 或受限记录暂不支持，未计入统计" : "默认目录中尚无用量数据库", incomplete: incomplete) }
        var outstanding = (remainingFiles[.antigravity] ?? Set(files)).intersection(files)

        // Sort pending files largest-first (Magpie strategy) so big DBs start immediately on workers.
        var candidates: [(file: URL, key: String, cursor: UsageLogCursor, size: UInt64, upgraded: Bool)] = []
        candidates.reserveCapacity(outstanding.count)
        for file in files where outstanding.contains(file) {
            let key = usageHash("antigravity|" + file.path)
            var cursor = try database.readCursor(key) ?? UsageLogCursor()
            let upgraded = cursor.layer != Self.antiGravityLayer
            if upgraded {
                cursor = UsageLogCursor()
                cursor.layer = Self.antiGravityLayer
            }
            let size = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.uint64Value ?? 0
            candidates.append((file, key, cursor, size, upgraded))
        }
        candidates.sort { $0.size > $1.size }

        let workerCount = min(Self.parallelReaderLimit, max(1, candidates.count))

        var batchCommits: [UsageCommitItem] = []
        batchCommits.reserveCapacity(candidates.count)
        var nonCommitObservations: [(id: String, complete: Bool, changed: Bool, pending: Bool)] = []
        var nextIndex = 0

        // Process pending DBs in bounded parallel waves off the actor, then commit together in one SQLite tx.
        while nextIndex < candidates.count {
            try Task.checkCancellation()
            if DispatchTime.now().uptimeNanoseconds >= deadline, !batchCommits.isEmpty || !nonCommitObservations.isEmpty { break }
            let waveEnd = min(candidates.count, nextIndex + workerCount * 4)
            let slice = Array(candidates[nextIndex..<waveEnd])
            nextIndex = waveEnd

            let waveResults: [AntiGravityFileResult]
            if slice.count == 1 || workerCount == 1 {
                waveResults = slice.map { item in
                    Self.readAntiGravityFile(
                        item.file, key: item.key, initialCursor: item.cursor,
                        upgraded: item.upgraded, deadline: deadline
                    )
                }
            } else {
                waveResults = await withTaskGroup(of: (Int, AntiGravityFileResult).self, returning: [AntiGravityFileResult].self) { group in
                    var launched = 0
                    var results = Array<AntiGravityFileResult?>(repeating: nil, count: slice.count)
                    while launched < min(workerCount, slice.count) {
                        let idx = launched
                        let item = slice[idx]
                        group.addTask(priority: .utility) {
                            let res = Self.readAntiGravityFile(
                                item.file, key: item.key, initialCursor: item.cursor,
                                upgraded: item.upgraded, deadline: deadline
                            )
                            return (idx, res)
                        }
                        launched += 1
                    }
                    while let (idx, res) = await group.next() {
                        results[idx] = res
                        if launched < slice.count && DispatchTime.now().uptimeNanoseconds < deadline {
                            let nextIdx = launched
                            let item = slice[nextIdx]
                            group.addTask(priority: .utility) {
                                let r = Self.readAntiGravityFile(
                                    item.file, key: item.key, initialCursor: item.cursor,
                                    upgraded: item.upgraded, deadline: deadline
                                )
                                return (nextIdx, r)
                            }
                            launched += 1
                        }
                    }
                    return results.compactMap { $0 }
                }
            }

            for res in waveResults {
                if res.failed {
                    incomplete = true
                    outstanding.remove(res.file)
                    nonCommitObservations.append((res.key, false, false, false))
                    continue
                }
                incomplete = incomplete || res.incomplete
                if !res.pending { outstanding.remove(res.file) }

                if var commitItem = res.commitItem {
                    commitItem.observeSource = .antigravity
                    commitItem.observeComplete = !res.pending && !res.incomplete
                    commitItem.observeChanged = res.didRead
                    commitItem.observePending = res.pending
                    batchCommits.append(commitItem)
                } else {
                    nonCommitObservations.append((res.key, !res.pending && !res.incomplete, res.didRead, res.pending))
                }
            }

            // Flush periodically if we've accumulated many records so memory stays bounded.
            if batchCommits.reduce(0, { $0 + $1.records.count }) >= 4_000 {
                try database.commitBatch(batchCommits)
                batchCommits.removeAll(keepingCapacity: true)
            }
            if DispatchTime.now().uptimeNanoseconds >= deadline { break }
        }

        if !batchCommits.isEmpty {
            try database.commitBatch(batchCommits)
        }
        for obs in nonCommitObservations {
            try database.observeCursor(obs.id, source: .antigravity, complete: obs.complete, changed: obs.changed, pending: obs.pending)
        }
        remainingFiles[.antigravity] = outstanding
        roundIncomplete[.antigravity] = outstanding.isEmpty ? nil : incomplete
        return .completed(incomplete: incomplete, pending: !outstanding.isEmpty, success: "已检查 App 与 CLI 本机用量数据库")
    }

    private nonisolated static func hasWALHeader(_ file: URL) throws -> Bool {
        let input = try UsageDatabase.inputHandle(file)
        defer { try? input.close() }
        guard let header = try input.read(upToCount:20), header.count == 20 else { return false }
        return header.starts(with:"SQLite format 3\0".utf8) && header[18] == 2 && header[19] == 2
    }

    private nonisolated static func readAntiGravityFile(
        _ file: URL,
        key: String,
        initialCursor: UsageLogCursor,
        upgraded: Bool,
        deadline: UInt64
    ) -> AntiGravityFileResult {
        do {
            var cursor = initialCursor
            func fileState() throws -> (stamp: String, identity: String, size: UInt64, standalone: Bool) {
                var fingerprint = ""
                var mainIdentity = ""
                var mainSize: UInt64 = 0
                var standalone = true
                for suffix in ["", "-wal", "-shm", "-journal"] {
                    let part = URL(fileURLWithPath: file.path + suffix)
                    try UsageDatabase.checkPath(part, allowMissing: !suffix.isEmpty)
                    guard FileManager.default.fileExists(atPath: part.path) else { continue }
                    let attributes = try FileManager.default.attributesOfItem(atPath: part.path)
                    guard attributes[.type] as? FileAttributeType == .typeRegular else { throw UsageReadError.unsafePath }
                    if !suffix.isEmpty { standalone = false }
                    if suffix != "-shm" {
                        let mod = (attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
                        let sz = (attributes[.size] as? NSNumber)?.uint64Value ?? 0
                        let ino = attributes[.systemFileNumber] ?? 0
                        if suffix.isEmpty {
                            mainIdentity = "\(attributes[.systemNumber] ?? 0)|\(ino)"
                            mainSize = sz
                        }
                        fingerprint += "\(suffix):\(ino):\(sz):\(mod)|"
                    }
                }
                return (fingerprint,mainIdentity,mainSize,standalone)
            }
            let (fingerprint,mainIdentity,mainSize,standalone) = try fileState()

            if cursor.offset == 0, cursor.signature == fingerprint {
                return AntiGravityFileResult(file: file, key: key, incomplete: cursor.incomplete, pending: false, didRead: false)
            }

            if DispatchTime.now().uptimeNanoseconds >= deadline {
                return AntiGravityFileResult(file: file, key: key, incomplete: cursor.incomplete, pending: true, didRead: false)
            }

            let queryDeadline = max(deadline, DispatchTime.now().uptimeNanoseconds + 600_000_000)
            // SQLite can create -wal/-shm even on a read-only connection. A closed,
            // checkpointed WAL database has neither. Verify its identity again before commit.
            let closedWAL = try standalone && Self.hasWALHeader(file)
            let reader = try UsageReadOnlySQLite(file:file,deadline:queryDeadline,
                                                 maximumBlobBytes:32 * 1_024 * 1_024,closedWAL:closedWAL)

            let isInsiders = file.path.contains("/antigravity-insiders/")
            let nsPrefix = isInsiders ? "insiders|" : ""
            let sessionID = usageHash(nsPrefix + file.deletingPathExtension().lastPathComponent)

            cursor.incomplete = false

            // Pass 1 (Magpie `antigravityRead`): read `gen_metadata` for generator->model map,
            // and keep partial rows as fallback for legacy DBs where `steps` lacks usage fields.
            var modelsByGen: [Int64: String] = [:]
            var fallbackPartials: [AntiGravityUsageDecoder.PartialDecodedRecord] = []
            var highestGenIdx: Int64 = -1
            if try !reader.columns("gen_metadata").isEmpty {
                let gmStmt = try reader.prepare("SELECT idx,data FROM gen_metadata WHERE data IS NOT NULL ORDER BY idx")
                defer { sqlite3_finalize(gmStmt) }
                while true {
                    if Task.isCancelled { return AntiGravityFileResult(file: file, key: key, pending: true) }
                    let step = sqlite3_step(gmStmt)
                    if step == SQLITE_DONE { break }
                    if step == SQLITE_INTERRUPT {
                        return AntiGravityFileResult(file: file, key: key, incomplete: initialCursor.incomplete, pending: true, didRead: false)
                    }
                    guard step == SQLITE_ROW else { throw UsageReadError.incompatible }
                    let idx = sqlite3_column_int64(gmStmt, 0)
                    guard idx >= 0 else { throw UsageReadError.incompatible }
                    highestGenIdx = max(highestGenIdx, idx)
                    do {
                        guard let data = try reader.blob(gmStmt, 1) else { continue }
                        if let modelName = try AntiGravityUsageDecoder.decodeModel(data) {
                            modelsByGen[idx] = modelName
                        }
                        if let partial = try AntiGravityUsageDecoder.decodePartial(data) {
                            fallbackPartials.append(partial)
                        }
                    } catch {
                        cursor.incomplete = true
                    }
                }
            }

            // Pass 2 (Magpie `antigravityRead`): read `steps.metadata` in order, merging multi-step
            // responses by response ID (preserving earliest `began` & `first`, updating `ended` & tokens),
            // and collecting both token records (including steps-only compaction calls) and TTFT/decode speed.
            struct MergedCall {
                var stepIndex: Int64
                var responseID: String?
                var model: String
                var at: Date
                var began: Date
                var first: Date?
                var ended: Date?
                var tokens: UsageTokens
            }

            var stepCalls: [MergedCall] = []
            var callIndexByResponse: [String: Int] = [:]
            var stepResponseDates: [String: Date] = [:]
            var stepDateConflicts = Set<String>()

            if try !reader.columns("steps").isEmpty {
                let stepStmt = try reader.prepare("SELECT idx,metadata FROM steps WHERE metadata IS NOT NULL ORDER BY idx")
                defer { sqlite3_finalize(stepStmt) }
                while true {
                    if Task.isCancelled { return AntiGravityFileResult(file: file, key: key, pending: true) }
                    let code = sqlite3_step(stepStmt)
                    if code == SQLITE_DONE { break }
                    if code == SQLITE_INTERRUPT {
                        return AntiGravityFileResult(file: file, key: key, incomplete: initialCursor.incomplete, pending: true, didRead: false)
                    }
                    guard code == SQLITE_ROW else { throw UsageReadError.incompatible }
                    let idx = sqlite3_column_int64(stepStmt, 0)
                    do {
                        guard let meta = try reader.blob(stepStmt, 1) else { continue }
                        let (decodedStep, fallbackDate) = try AntiGravityUsageDecoder.decodeStep(meta, stepIndex: idx)
                        if decodedStep == nil, let fb = fallbackDate {
                            let h = usageHash(fb.rawID)
                            if let prev = stepResponseDates[h], prev != fb.date {
                                stepDateConflicts.insert(h)
                            }
                            stepResponseDates[h] = fb.date
                        }
                        guard let s = decodedStep else { continue }
                        let resolvedModel = modelsByGen[s.genIndex] ?? "antigravity"
                        if let rid = s.responseID, !rid.isEmpty, let existingIdx = callIndexByResponse[rid] {
                            let prev = stepCalls[existingIdx]
                            let mergedModel = modelsByGen[s.genIndex] ?? prev.model
                            stepCalls[existingIdx] = MergedCall(
                                stepIndex: s.stepIndex,
                                responseID: rid,
                                model: mergedModel,
                                at: s.at,
                                began: prev.began,
                                first: prev.first ?? s.first,
                                ended: s.ended ?? prev.ended,
                                tokens: s.tokens
                            )
                        } else {
                            let call = MergedCall(
                                stepIndex: s.stepIndex,
                                responseID: s.responseID,
                                model: resolvedModel,
                                at: s.at,
                                began: s.began,
                                first: s.first,
                                ended: s.ended,
                                tokens: s.tokens
                            )
                            if let rid = s.responseID, !rid.isEmpty {
                                callIndexByResponse[rid] = stepCalls.count
                            }
                            stepCalls.append(call)
                        }
                    } catch {
                        cursor.incomplete = true
                    }
                }
            }
            for conflict in stepDateConflicts { stepResponseDates.removeValue(forKey: conflict) }

            var records: [UsageRecord] = []
            var activities: [UsageActivity] = []
            var speedRows: [UsageSpeedRow] = []
            records.reserveCapacity(max(stepCalls.count, fallbackPartials.count))
            activities.reserveCapacity(max(stepCalls.count, fallbackPartials.count))
            var seenRawResponses = Set<String>()

            for call in stepCalls {
                let rawKey: String
                let eventID: String
                if let rid = call.responseID, !rid.isEmpty {
                    seenRawResponses.insert(rid)
                    rawKey = "\(nsPrefix)\(rid)"
                    eventID = usageHash(rawKey)
                } else {
                    rawKey = "antigravity-step|\(nsPrefix)\(sessionID)|\(call.stepIndex)"
                    eventID = usageHash(rawKey)
                }
                let modelName = String(call.model.prefix(160))
                let record = UsageRecord(
                    source: .antigravity,
                    eventID: eventID,
                    date: call.at,
                    model: modelName,
                    tokens: call.tokens,
                    session: sessionID
                )
                records.append(record)
                activities.append(UsageActivity(source: .antigravity, id: eventID, session: sessionID, date: call.at, role: .assistant))

                // Magpie `stepTimesOf` / `timesFrom`: TTFT = first - began, decode = ended - first.
                // Require explicit `first` (viewable_at) within [began, ended] and positive decode duration
                // so decode TPS is never diluted by prompt prefill / TTFT wait.
                if let ended = call.ended, ended >= call.began,
                   let first = call.first, first >= call.began, first <= ended,
                   call.tokens.output > 0 {
                    let totalMs = max(Int64(1), Int64((ended.timeIntervalSince(call.began) * 1_000.0).rounded()))
                    let ttftMs = max(Int64(1), Int64((first.timeIntervalSince(call.began) * 1_000.0).rounded()))
                    let decodeMs = totalMs - ttftMs
                    if decodeMs > 0 {
                        speedRows.append(UsageSpeedRow(
                            id: usageHash("antigravity-speed|" + rawKey),
                            source: .antigravity,
                            date: ended,
                            model: modelName,
                            session: sessionID,
                            outputTokens: call.tokens.output,
                            decodeMilliseconds: decodeMs,
                            firstTokenMilliseconds: ttftMs
                        ))
                    }
                }
            }

            // Fallback: include any `gen_metadata` calls whose response ID did not appear with usage in `steps`.
            for partial in fallbackPartials where !seenRawResponses.contains(partial.rawResponseID) {
                guard let ts = partial.date ?? stepResponseDates[partial.eventID] else {
                    cursor.incomplete = true
                    continue
                }
                let eventID = isInsiders ? usageHash("\(nsPrefix)\(partial.rawResponseID)") : partial.eventID
                let record = UsageRecord(
                    source: .antigravity,
                    eventID: eventID,
                    date: ts,
                    model: String(partial.model.prefix(160)),
                    tokens: partial.tokens,
                    session: sessionID
                )
                records.append(record)
                activities.append(UsageActivity(source: .antigravity, id: eventID, session: sessionID, date: ts, role: .assistant))
            }

            // Never commit a result spanning a concurrent checkpoint or write.
            if closedWAL {
                let after = try fileState()
                guard after.standalone, after.stamp == fingerprint, after.identity == mainIdentity else {
                    throw UsageReadError.interrupted
                }
            }
            cursor.offset = 0
            cursor.signature = fingerprint
            cursor.boundaryHash = ""
            cursor.ledgerIdentity = mainIdentity
            cursor.ledgerSize = mainSize
            if highestGenIdx >= 0 { cursor.position = Int(highestGenIdx) }

            return AntiGravityFileResult(
                file: file,
                key: key,
                commitItem: UsageCommitItem(
                    records: records,
                    cursor: cursor,
                    id: key,
                    replace: true,
                    forceReplace: upgraded || !stepCalls.isEmpty,
                    activities: activities,
                    speed: speedRows
                ),
                incomplete: cursor.incomplete,
                pending: false,
                didRead: true
            )
        } catch UsageReadError.interrupted {
            return AntiGravityFileResult(file: file, key: key, incomplete: initialCursor.incomplete, pending: true, didRead: false, failed: false)
        } catch is CancellationError {
            return AntiGravityFileResult(file: file, key: key, incomplete: initialCursor.incomplete, pending: true, didRead: false, failed: false)
        } catch {
            return AntiGravityFileResult(file: file, key: key, incomplete: true, pending: false, didRead: false, failed: true)
        }
    }
}

/// Bounded read-only SQLite access shared by usage adapters; no temporary database copies.
final class UsageReadOnlySQLite {
    private let connection: OpaquePointer
    private let deadline: UnsafeMutablePointer<UInt64>
    private let maximumBlobBytes: Int
    init(file: URL, deadline: UInt64, maximumBlobBytes: Int = 1_048_576, closedWAL: Bool = false) throws {
        var pointer: OpaquePointer?
        let path = closedWAL ? file.absoluteString + "?mode=ro&immutable=1" : file.path
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_NOFOLLOW | (closedWAL ? SQLITE_OPEN_URI : 0)
        guard sqlite3_open_v2(path, &pointer, flags, nil) == SQLITE_OK,
              let pointer else {
            if let pointer { sqlite3_close(pointer) }
            throw UsageReadError.unsafePath
        }
        connection = pointer
        self.maximumBlobBytes = maximumBlobBytes
        self.deadline = .allocate(capacity: 1)
        self.deadline.initialize(to: deadline)
        sqlite3_busy_timeout(pointer, 100)
        sqlite3_limit(pointer, SQLITE_LIMIT_LENGTH, Int32(maximumBlobBytes))
        sqlite3_progress_handler(pointer, 1000, { context in
            guard let context else { return 1 }
            return DispatchTime.now().uptimeNanoseconds >= context.assumingMemoryBound(to: UInt64.self).pointee ? 1 : 0
        }, self.deadline)
    }
    deinit {
        sqlite3_progress_handler(connection, 0, nil, nil)
        sqlite3_close(connection)
        deadline.deinitialize(count: 1); deadline.deallocate()
    }
    func prepare(_ sql: String) throws -> OpaquePointer {
        var statement: OpaquePointer?
        let code = sqlite3_prepare_v2(connection, sql, -1, &statement, nil)
        if code == SQLITE_INTERRUPT { throw UsageReadError.interrupted }
        guard code == SQLITE_OK, let statement else { throw UsageReadError.incompatible }
        return statement
    }
    func blob(_ statement: OpaquePointer, _ column: Int32) throws -> Data? {
        if sqlite3_column_type(statement, column) == SQLITE_NULL { return nil }
        let size = Int(sqlite3_column_bytes(statement, column))
        guard size <= maximumBlobBytes, let pointer = sqlite3_column_blob(statement, column) else { throw UsageReadError.incompatible }
        return Data(bytes: pointer, count: size)
    }
    func columns(_ table: String) throws -> Set<String> {
        let statement = try prepare("PRAGMA table_info(\(table))")
        defer { sqlite3_finalize(statement) }
        var names = Set<String>()
        while true {
            let code = sqlite3_step(statement)
            if code == SQLITE_DONE { return names }
            if code == SQLITE_INTERRUPT { throw UsageReadError.interrupted }
            guard code == SQLITE_ROW, let pointer = sqlite3_column_text(statement, 1) else { throw UsageReadError.incompatible }
            names.insert(String(cString: pointer))
        }
    }
}
