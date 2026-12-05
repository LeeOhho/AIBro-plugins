import AIBroDomain
import Foundation
import SQLite3

extension UsageMonitor {
    func collectAntiGravity() throws -> UsageCollectionState {
        let deadline = DispatchTime.now().uptimeNanoseconds + Self.collectionSliceNanoseconds
        let inventory = try discoverFiles(.antigravity, deadline: deadline)
        if inventory.pending { return .completed(incomplete: inventory.incomplete, pending: true, success: "") }
        let files = inventory.files
        var incomplete = inventory.incomplete || roundIncomplete[.antigravity, default: false]
        guard inventory.found else { return UsageCollectionState(message: "未找到 AntiGravity App 或 CLI 默认记录目录") }
        guard !files.isEmpty else { return UsageCollectionState(message: incomplete ? "旧版 .pb 或受限记录暂不支持，未计入统计" : "默认目录中尚无用量数据库", incomplete: incomplete) }
        var outstanding = (remainingFiles[.antigravity] ?? Set(files)).intersection(files)
        let rotationKey = "antigravity-rotation-v1"
        var rotation = try database.read(UsageLogCursor.self, table: "usage_cursors", id: rotationKey) ?? UsageLogCursor()
        let start = Int(rotation.offset % UInt64(files.count))
        for distance in 0..<files.count {
            try Task.checkCancellation()
            if DispatchTime.now().uptimeNanoseconds >= deadline { break }
            let index = (start + distance) % files.count
            guard outstanding.contains(files[index]) else { continue }
            do {
                let batch = try readAntiGravity(files[index], deadline: deadline)
                incomplete = incomplete || batch.incomplete
                if !batch.pending { outstanding.remove(files[index]) }
                try database.observeCursor(usageCursorID(files[index], source: .antigravity), source: .antigravity, complete: !batch.pending && !batch.incomplete, changed: batch.didRead, pending: batch.pending)
            }
            catch is CancellationError { throw CancellationError() }
            catch { incomplete = true; outstanding.remove(files[index]); try database.observeCursor(usageCursorID(files[index], source: .antigravity), source: .antigravity, complete: false, changed: false) }
            rotation.offset = UInt64((index + 1) % files.count)
        }
        try database.save(rotation, table: "usage_cursors", id: rotationKey)
        remainingFiles[.antigravity] = outstanding
        roundIncomplete[.antigravity] = outstanding.isEmpty ? nil : incomplete
        return .completed(incomplete: incomplete, pending: !outstanding.isEmpty, success: "已检查 App 与 CLI 本机用量数据库")
    }

    private func readAntiGravity(_ file: URL, deadline: UInt64) throws -> UsageReadBatch {
        let key = usageHash("antigravity|" + file.path)
        var cursor = try database.readCursor(key) ?? UsageLogCursor()
        // Replay unchanged databases once to repair dates previously joined by unrelated row indexes.
        if cursor.layer != "antigravity-response-time-v2" {
            cursor = UsageLogCursor(); cursor.layer = "antigravity-response-time-v2"
        }
        var fingerprint = ""
        for suffix in ["", "-wal", "-shm"] {
            let part = URL(fileURLWithPath: file.path + suffix)
            try UsageDatabase.checkPath(part, allowMissing: !suffix.isEmpty)
            guard FileManager.default.fileExists(atPath: part.path) else { continue }
            let attributes = try FileManager.default.attributesOfItem(atPath: part.path)
            guard attributes[.type] as? FileAttributeType == .typeRegular else { throw UsageReadError.unsafePath }
            if suffix != "-shm" {
                fingerprint += "\(suffix):\(attributes[.systemFileNumber] ?? 0):\(attributes[.size] ?? 0):\((attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)|"
            }
        }
        if cursor.offset == 0, cursor.signature == fingerprint { return UsageReadBatch(incomplete: cursor.incomplete) }
        if cursor.offset == 0 { cursor.boundaryHash = fingerprint; cursor.incomplete = false }
        let reader = try UsageReadOnlySQLite(file: file, deadline: deadline, maximumBlobBytes: 32 * 1_024 * 1_024)
        let timing: (dates: [String: Date], incomplete: Bool)
        if let cached = antiGravityTiming, cached.file == file, cached.fingerprint == fingerprint {
            timing = (cached.dates, cached.incomplete)
        } else { timing = try antiGravityResponseTimes(reader) }
        cursor.incomplete = cursor.incomplete || timing.incomplete
        // Never query steps.data, trajectory metadata, titles, workspaces, auth or session bodies.
        let statement = try reader.prepare("""
            SELECT idx,data FROM gen_metadata WHERE idx>=? ORDER BY idx LIMIT 129
            """)
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int64(statement, 1, Int64(cursor.offset))
        var records: [UsageRecord] = []
        var activities: [UsageActivity] = []
        var count = 0
        var finished = true
        while true {
            try Task.checkCancellation()
            let step = sqlite3_step(statement)
            if step == SQLITE_DONE { break }
            guard step == SQLITE_ROW else { throw UsageReadError.incompatible }
            let index = sqlite3_column_int64(statement, 0)
            guard index >= 0 else { throw UsageReadError.incompatible }
            if count == 128 { cursor.offset = UInt64(index); finished = false; break }
            count += 1
            do {
                guard let data = try reader.blob(statement, 1) else { throw UsageReadError.incompatible }
                if var record = try AntiGravityUsageDecoder.decode(data, responseTimes: timing.dates) {
                    record.session = usageHash(file.deletingPathExtension().lastPathComponent)
                    activities.append(UsageActivity(source: .antigravity, id: record.eventID, session: record.session!,
                        date: record.date, role: .assistant))
                    records.append(record)
                }
            } catch { cursor.incomplete = true }
        }
        if finished {
            cursor.offset = 0; cursor.signature = cursor.boundaryHash; cursor.boundaryHash = ""
            if antiGravityTiming?.file == file { antiGravityTiming = nil }
        } else {
            // Retain at most one pending database's metadata map; any database/WAL change invalidates it.
            antiGravityTiming = (file, fingerprint, timing.dates, timing.incomplete)
        }
        try database.commit(records, cursor: cursor, id: key, replace: true, activities: activities)
        return UsageReadBatch(incomplete: cursor.incomplete, pending: !finished, didRead: true)
    }

    private func antiGravityResponseTimes(_ reader: UsageReadOnlySQLite) throws -> (dates: [String: Date], incomplete: Bool) {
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
        guard sqlite3_prepare_v2(connection, sql, -1, &statement, nil) == SQLITE_OK, let statement else { throw UsageReadError.incompatible }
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
            guard code == SQLITE_ROW, let pointer = sqlite3_column_text(statement, 1) else { throw UsageReadError.incompatible }
            names.insert(String(cString: pointer))
        }
    }
}
