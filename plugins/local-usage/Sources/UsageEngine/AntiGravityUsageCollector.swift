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
    var cachedTiming: (file: URL, fingerprint: String, dates: [String: Date], incomplete: Bool)?
}

extension UsageMonitor {
    func collectAntiGravity(deadline: UInt64) async throws -> UsageCollectionState {
        let inventory = try discoverFiles(.antigravity, deadline: deadline)
        if inventory.pending { return .completed(incomplete: inventory.incomplete, pending: true, success: "") }
        let files = inventory.files
        var incomplete = inventory.incomplete || roundIncomplete[.antigravity, default: false]
        guard inventory.found else { return UsageCollectionState(message: "未找到 AntiGravity App 或 CLI 默认记录目录") }
        guard !files.isEmpty else { return UsageCollectionState(message: incomplete ? "旧版 .pb 或受限记录暂不支持，未计入统计" : "默认目录中尚无用量数据库", incomplete: incomplete) }
        var outstanding = (remainingFiles[.antigravity] ?? Set(files)).intersection(files)
        let horizonCutoff = horizonFastSkipCutoff()

        // Sort pending files largest-first (Magpie strategy) so big DBs start immediately on workers.
        var candidates: [(file: URL, key: String, cursor: UsageLogCursor, size: UInt64)] = []
        candidates.reserveCapacity(outstanding.count)
        for file in files where outstanding.contains(file) {
            let key = usageHash("antigravity|" + file.path)
            var cursor = try database.readCursor(key) ?? UsageLogCursor()
            if cursor.layer != "antigravity-response-time-v2" {
                cursor = UsageLogCursor(); cursor.layer = "antigravity-response-time-v2"
            }
            let size = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.uint64Value ?? 0
            candidates.append((file, key, cursor, size))
        }
        candidates.sort { $0.size > $1.size }

        let savedTiming = antiGravityTiming
        let workerCount = min(Self.parallelReaderLimit, max(1, candidates.count))

        var batchCommits: [UsageCommitItem] = []
        batchCommits.reserveCapacity(candidates.count)
        var nonCommitObservations: [(id: String, complete: Bool, changed: Bool, pending: Bool)] = []
        var nextIndex = 0
        var updatedTiming = savedTiming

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
                        deadline: deadline, horizonCutoff: horizonCutoff,
                        isRebuilding: database.isRebuilding, cachedTiming: updatedTiming
                    )
                }
            } else {
                let isRebuilding = database.isRebuilding
                waveResults = await withTaskGroup(of: (Int, AntiGravityFileResult).self, returning: [AntiGravityFileResult].self) { group in
                    var launched = 0
                    var results = Array<AntiGravityFileResult?>(repeating: nil, count: slice.count)
                    while launched < min(workerCount, slice.count) {
                        let idx = launched
                        let item = slice[idx]
                        let timingForFile = updatedTiming?.file == item.file ? updatedTiming : nil
                        group.addTask(priority: .utility) {
                            let res = Self.readAntiGravityFile(
                                item.file, key: item.key, initialCursor: item.cursor,
                                deadline: deadline, horizonCutoff: horizonCutoff,
                                isRebuilding: isRebuilding, cachedTiming: timingForFile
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
                            let timingForFile = updatedTiming?.file == item.file ? updatedTiming : nil
                            group.addTask(priority: .utility) {
                                let r = Self.readAntiGravityFile(
                                    item.file, key: item.key, initialCursor: item.cursor,
                                    deadline: deadline, horizonCutoff: horizonCutoff,
                                    isRebuilding: isRebuilding, cachedTiming: timingForFile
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
                if let t = res.cachedTiming { updatedTiming = t }
                else if updatedTiming?.file == res.file && !res.pending { updatedTiming = nil }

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

        antiGravityTiming = updatedTiming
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

    private nonisolated static func readAntiGravityFile(
        _ file: URL,
        key: String,
        initialCursor: UsageLogCursor,
        deadline: UInt64,
        horizonCutoff: Double?,
        isRebuilding: Bool,
        cachedTiming: (file: URL, fingerprint: String, dates: [String: Date], incomplete: Bool)?
    ) -> AntiGravityFileResult {
        do {
            var cursor = initialCursor
            var fingerprint = ""
            var mainIdentity = ""
            var mainSize: UInt64 = 0
            var maxModified: Double = 0
            for suffix in ["", "-wal", "-shm"] {
                let part = URL(fileURLWithPath: file.path + suffix)
                try UsageDatabase.checkPath(part, allowMissing: !suffix.isEmpty)
                guard FileManager.default.fileExists(atPath: part.path) else { continue }
                let attributes = try FileManager.default.attributesOfItem(atPath: part.path)
                guard attributes[.type] as? FileAttributeType == .typeRegular else { throw UsageReadError.unsafePath }
                if suffix != "-shm" {
                    let mod = (attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
                    let sz = (attributes[.size] as? NSNumber)?.uint64Value ?? 0
                    let ino = attributes[.systemFileNumber] ?? 0
                    if suffix.isEmpty {
                        mainIdentity = "\(attributes[.systemNumber] ?? 0)|\(ino)"
                        mainSize = sz
                    }
                    maxModified = max(maxModified, mod)
                    fingerprint += "\(suffix):\(ino):\(sz):\(mod)|"
                }
            }

            if cursor.offset == 0, cursor.signature == fingerprint {
                return AntiGravityFileResult(file: file, key: key, incomplete: cursor.incomplete, pending: false, didRead: false)
            }

            // Fast-skip untouched historical DBs strictly older than the 92-day retention horizon.
            if !isRebuilding, let horizonCutoff, maxModified > 0, maxModified < horizonCutoff, !cursor.incomplete {
                cursor.offset = 0
                cursor.signature = fingerprint
                cursor.boundaryHash = ""
                cursor.ledgerIdentity = mainIdentity
                cursor.ledgerSize = mainSize
                return AntiGravityFileResult(
                    file: file, key: key,
                    commitItem: UsageCommitItem(cursor: cursor, id: key, replace: true),
                    incomplete: false, pending: false, didRead: false
                )
            }

            if DispatchTime.now().uptimeNanoseconds >= deadline {
                return AntiGravityFileResult(file: file, key: key, incomplete: cursor.incomplete, pending: true, didRead: false)
            }

            let canIncrementalResume = cursor.offset == 0
                && !cursor.incomplete
                && cursor.ledgerIdentity == mainIdentity
                && mainSize >= (cursor.ledgerSize ?? 0)
                && cursor.position != nil

            let queryDeadline = max(deadline, DispatchTime.now().uptimeNanoseconds + 600_000_000)
            let reader = try UsageReadOnlySQLite(file: file, deadline: queryDeadline, maximumBlobBytes: 32 * 1_024 * 1_024)

            let startIdx: Int64
            if cursor.offset > 0 {
                startIdx = Int64(cursor.offset)
            } else if canIncrementalResume, let lastPos = cursor.position {
                // O(1) B-tree check: skip completely if gen_metadata didn't advance, or only scan trailing window.
                let maxStmt = try reader.prepare("SELECT MAX(idx) FROM gen_metadata")
                defer { sqlite3_finalize(maxStmt) }
                if sqlite3_step(maxStmt) == SQLITE_ROW, sqlite3_column_type(maxStmt, 0) != SQLITE_NULL {
                    let maxIdx = sqlite3_column_int64(maxStmt, 0)
                    if maxIdx >= Int64(lastPos) {
                        // Re-read the last 4 rows so any in-flight streaming response updates cleanly via max-upsert.
                        startIdx = max(0, Int64(lastPos) - 3)
                    } else {
                        startIdx = 0
                    }
                } else {
                    // Empty gen_metadata table
                    cursor.offset = 0
                    cursor.signature = fingerprint
                    cursor.boundaryHash = ""
                    cursor.ledgerIdentity = mainIdentity
                    cursor.ledgerSize = mainSize
                    return AntiGravityFileResult(
                        file: file, key: key,
                        commitItem: UsageCommitItem(cursor: cursor, id: key, replace: true),
                        incomplete: cursor.incomplete, pending: false, didRead: true
                    )
                }
            } else {
                startIdx = 0
            }

            if cursor.offset == 0 {
                cursor.boundaryHash = fingerprint
                if !canIncrementalResume { cursor.incomplete = false }
            }

            let sessionID = usageHash(file.deletingPathExtension().lastPathComponent)
            let statement = try reader.prepare("SELECT idx,data FROM gen_metadata WHERE idx>=? ORDER BY idx")
            defer { sqlite3_finalize(statement) }
            sqlite3_bind_int64(statement, 1, startIdx)

            var records: [UsageRecord] = []
            var activities: [UsageActivity] = []
            var needingStepTime: [AntiGravityUsageDecoder.PartialDecodedRecord] = []
            var highestIdx: Int64 = cursor.position.map(Int64.init) ?? -1
            var count = 0
            var finished = true

            while true {
                if Task.isCancelled { return AntiGravityFileResult(file: file, key: key, pending: true) }
                if count > 0 && (count & 63) == 0 && DispatchTime.now().uptimeNanoseconds >= deadline {
                    // Hit slice deadline cleanly after decoding at least one batch; resume from next row.
                    cursor.offset = UInt64(highestIdx + 1)
                    finished = false
                    break
                }
                let step = sqlite3_step(statement)
                if step == SQLITE_DONE { break }
                if step == SQLITE_INTERRUPT {
                    if count > 0 {
                        cursor.offset = UInt64(highestIdx + 1)
                        finished = false
                        break
                    }
                    return AntiGravityFileResult(file: file, key: key, incomplete: cursor.incomplete, pending: true, didRead: false)
                }
                guard step == SQLITE_ROW else { throw UsageReadError.incompatible }
                let index = sqlite3_column_int64(statement, 0)
                guard index >= 0 else { throw UsageReadError.incompatible }
                highestIdx = max(highestIdx, index)
                count += 1
                do {
                    guard let data = try reader.blob(statement, 1) else { throw UsageReadError.incompatible }
                    if let partial = try AntiGravityUsageDecoder.decodePartial(data) {
                        if let ts = partial.date {
                            let record = UsageRecord(
                                source: .antigravity, eventID: partial.eventID, date: ts,
                                model: partial.model, tokens: partial.tokens, session: sessionID
                            )
                            activities.append(UsageActivity(source: .antigravity, id: record.eventID, session: sessionID, date: ts, role: .assistant))
                            records.append(record)
                        } else {
                            needingStepTime.append(partial)
                        }
                    }
                } catch {
                    cursor.incomplete = true
                }
            }

            // Lazy steps scan: ONLY read `steps.metadata` when a generator row lacks its own timestamp!
            var resultTiming: (file: URL, fingerprint: String, dates: [String: Date], incomplete: Bool)?
            if !needingStepTime.isEmpty {
                let timing: (dates: [String: Date], incomplete: Bool)
                if let cached = cachedTiming, cached.file == file, cached.fingerprint == fingerprint {
                    timing = (cached.dates, cached.incomplete)
                } else {
                    timing = try antiGravityResponseTimes(reader)
                }
                cursor.incomplete = cursor.incomplete || timing.incomplete
                for partial in needingStepTime {
                    if let ts = timing.dates[partial.eventID] {
                        let record = UsageRecord(
                            source: .antigravity, eventID: partial.eventID, date: ts,
                            model: partial.model, tokens: partial.tokens, session: sessionID
                        )
                        activities.append(UsageActivity(source: .antigravity, id: record.eventID, session: sessionID, date: ts, role: .assistant))
                        records.append(record)
                    } else {
                        cursor.incomplete = true
                    }
                }
                if !finished {
                    resultTiming = (file, fingerprint, timing.dates, timing.incomplete)
                }
            }

            if finished {
                cursor.offset = 0
                cursor.signature = cursor.boundaryHash
                cursor.boundaryHash = ""
                cursor.ledgerIdentity = mainIdentity
                cursor.ledgerSize = mainSize
                if highestIdx >= 0 { cursor.position = Int(highestIdx) }
            }

            return AntiGravityFileResult(
                file: file,
                key: key,
                commitItem: UsageCommitItem(records: records, cursor: cursor, id: key, replace: true, activities: activities),
                incomplete: cursor.incomplete,
                pending: !finished,
                didRead: true,
                cachedTiming: resultTiming
            )
        } catch UsageReadError.interrupted {
            return AntiGravityFileResult(file: file, key: key, incomplete: initialCursor.incomplete, pending: true, didRead: false, failed: false)
        } catch is CancellationError {
            return AntiGravityFileResult(file: file, key: key, incomplete: initialCursor.incomplete, pending: true, didRead: false, failed: false)
        } catch {
            return AntiGravityFileResult(file: file, key: key, incomplete: true, pending: false, didRead: false, failed: true)
        }
    }

    private nonisolated static func antiGravityResponseTimes(_ reader: UsageReadOnlySQLite) throws -> (dates: [String: Date], incomplete: Bool) {
        // Generator and step indexes have different sequences. Only the response ID identifies the same call.
        let statement = try reader.prepare("SELECT metadata FROM steps WHERE metadata IS NOT NULL")
        defer { sqlite3_finalize(statement) }
        var dates: [String: Date] = [:]
        var conflicts = Set<String>()
        var incomplete = false
        while true {
            try Task.checkCancellation()
            let code = sqlite3_step(statement)
            if code == SQLITE_DONE { break }
            if code == SQLITE_INTERRUPT { throw UsageReadError.interrupted }
            guard code == SQLITE_ROW else { throw UsageReadError.incompatible }
            do {
                guard let metadata = try reader.blob(statement, 0),
                      let response = try AntiGravityUsageDecoder.responseTimestamp(metadata) else { continue }
                if let previous = dates[response.id], previous != response.date { conflicts.insert(response.id) }
                dates[response.id] = response.date
            } catch { incomplete = true }
        }
        for id in conflicts { dates.removeValue(forKey: id) }
        return (dates, incomplete || !conflicts.isEmpty)
    }
}

/// Bounded read-only SQLite access shared by usage adapters; no temporary database copies.
final class UsageReadOnlySQLite {
    private let connection: OpaquePointer
    private let deadline: UnsafeMutablePointer<UInt64>
    private let maximumBlobBytes: Int
    init(file: URL, deadline: UInt64, maximumBlobBytes: Int = 1_048_576) throws {
        var pointer: OpaquePointer?
        guard sqlite3_open_v2(file.path, &pointer, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOFOLLOW, nil) == SQLITE_OK,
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
