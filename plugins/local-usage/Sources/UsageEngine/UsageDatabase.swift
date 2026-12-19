import AIBroDomain
import Darwin
import Foundation
import SQLite3

// File identity is checked on the opened descriptor and again at the path before
// committing. ctime records same-length edits even when a writer restores the mtime.
struct UsageFileVersion: Sendable, Equatable {
    let identity: String
    let size: UInt64
    let modified: Double
    let change: String
    var fingerprint: String { "\(identity)|\(size)|\(modified)|\(change)" }

    init(_ url: URL) throws {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { throw UsageReadError.unsafePath }
        try self.init(info)
    }

    init(_ handle: FileHandle) throws {
        var info = stat()
        guard fstat(handle.fileDescriptor, &info) == 0 else { throw UsageReadError.unsafePath }
        try self.init(info)
    }

    private init(_ info: stat) throws {
        guard info.st_mode & S_IFMT == S_IFREG, info.st_size >= 0 else { throw UsageReadError.unsafePath }
        identity = "\(info.st_dev)-\(info.st_ino)"
        size = UInt64(info.st_size)
        modified = Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1_000_000_000
        change = "\(info.st_ctimespec.tv_sec).\(info.st_ctimespec.tv_nsec)"
    }
}

struct UsageDatabaseError: Error, LocalizedError {
    var code: Int32
    var operation: String
    var errorDescription: String? { "本机统计未能保存，请重试" }
}

struct UsageCommitItem: Sendable {
    var records: [UsageRecord] = []
    var cursor: UsageLogCursor
    var id: String
    var replace: Bool = true
    /// Bypasses `usesMaxEventUpsert` so full-file authoritative replays or schema upgrades can lower
    /// previously over-counted values or update normalized model IDs.
    var forceReplace: Bool = false
    var activities: [UsageActivity] = []
    var credits: [UsageCredit] = []
    var speed: [UsageSpeedRow] = []
    var sweep: Bool = false
    var finishLedgerReplay: Bool = false
    /// Optional observation metadata so batch commits can also update cursor status in one pass.
    var observeSource: UsageSource?
    var observeComplete: Bool = false
    var observeChanged: Bool = false
    var observePending: Bool = false
}

/// Only used by UsageMonitor's actor. V2 is a bounded accounting store, separate from product facts.
final class UsageDatabase {
    let connection: OpaquePointer
    let clock: () -> Date
    let isRebuilding: Bool
    let url: URL
    var rejectedFutureDates = false
    var queryCache: [UsageReadQuery: UsageQueryCacheEntry] = [:]
    var queryMetrics = UsageQueryMetrics()
    let jsonEncoder = JSONEncoder()
    let jsonDecoder = JSONDecoder()
    // Completed files without retained accounting references need no persistent cursor.
    // A bounded FIFO avoids rereading common cold files; eviction only costs a safe replay.
    static let maximumColdCursors = 1024
    private(set) var coldCursors: [String: UsageLogCursor] = [:]
    private var coldOrder: [String] = []
    private var coldPosition = 0
    private var closed = false
    private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    init(url: URL, clock: @escaping () -> Date = { .now }, isRebuilding: Bool = false) throws {
        self.clock = clock; self.isRebuilding = isRebuilding; self.url = url
        try Self.checkPath(url, allowMissing: true)
        let descriptor = open(url.path, O_CREAT | O_RDWR | O_NOFOLLOW | O_NONBLOCK, S_IRUSR | S_IWUSR)
        guard descriptor >= 0 else { throw UsageReadError.storage }
        var identity = stat()
        guard fstat(descriptor, &identity) == 0, identity.st_mode & S_IFMT == S_IFREG,
              identity.st_uid == getuid(), identity.st_nlink == 1 else {
            close(descriptor); throw UsageReadError.unsafePath
        }
        guard fchmod(descriptor, S_IRUSR | S_IWUSR) == 0 else { close(descriptor); throw UsageReadError.storage }
        close(descriptor)
        for suffix in ["-wal", "-shm"] {
            try Self.checkPath(URL(fileURLWithPath: url.path + suffix), allowMissing: true)
        }
        var db: OpaquePointer?
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOFOLLOW | SQLITE_OPEN_URI, nil) == SQLITE_OK,
              let db else {
            if let db { sqlite3_close(db) }
            throw UsageReadError.storage
        }
        connection = db
        do {
            let version = try prepare("PRAGMA user_version")
            let readVersion = sqlite3_step(version) == SQLITE_ROW ? sqlite3_column_int(version, 0) : -1
            let supported = (0...2).contains(readVersion)
            sqlite3_finalize(version)
            guard supported else { throw UsageReadError.incompatible }
            try execute("PRAGMA auto_vacuum=INCREMENTAL")
            try execute("PRAGMA journal_mode=WAL")
            try execute("PRAGMA synchronous=NORMAL")
            try execute("PRAGMA temp_store=MEMORY")
            try execute("PRAGMA cache_size=-16000")
            try execute("PRAGMA journal_size_limit=8388608")
            try execute("PRAGMA wal_autocheckpoint=1000")
            try execute("PRAGMA busy_timeout=1000")
            if readVersion < 2 {
                try execute("BEGIN IMMEDIATE")
                try execute("CREATE TABLE IF NOT EXISTS usage_config(source TEXT PRIMARY KEY, state TEXT NOT NULL)")
                try execute("CREATE TABLE IF NOT EXISTS usage_cursors(id TEXT PRIMARY KEY, state TEXT NOT NULL)")
                try execute("""
                    CREATE TABLE IF NOT EXISTS usage_events(
                      source TEXT NOT NULL, id TEXT NOT NULL, ts REAL NOT NULL, model TEXT NOT NULL,
                      input INTEGER NOT NULL, output INTEGER NOT NULL, cache_read INTEGER NOT NULL,
                      cache_write INTEGER NOT NULL, reasoning INTEGER, PRIMARY KEY(source,id))
                    """)
                try execute("CREATE INDEX IF NOT EXISTS usage_events_time ON usage_events(ts)")
                try execute("CREATE TABLE IF NOT EXISTS usage_annotations(source TEXT NOT NULL,id TEXT NOT NULL,project TEXT,session TEXT,PRIMARY KEY(source,id))")
                try execute("CREATE TABLE IF NOT EXISTS usage_activity(id TEXT PRIMARY KEY, ts REAL NOT NULL, state TEXT NOT NULL)")
                try execute("CREATE INDEX IF NOT EXISTS usage_activity_time ON usage_activity(ts)")
                try execute("CREATE TABLE IF NOT EXISTS usage_settings(id TEXT PRIMARY KEY,state TEXT NOT NULL)")
                try execute("CREATE TABLE IF NOT EXISTS usage_credits(id TEXT PRIMARY KEY,ts REAL NOT NULL,state TEXT NOT NULL)")
                try execute("CREATE TABLE IF NOT EXISTS usage_membership(cursor TEXT NOT NULL,source TEXT NOT NULL,event TEXT NOT NULL,generation TEXT NOT NULL,PRIMARY KEY(cursor,source,event))")
                try execute("CREATE INDEX IF NOT EXISTS usage_membership_event ON usage_membership(source,event)")
                try execute("CREATE TABLE IF NOT EXISTS usage_activity_membership(cursor TEXT NOT NULL,event TEXT NOT NULL,generation TEXT NOT NULL,PRIMARY KEY(cursor,event))")
                try execute("CREATE INDEX IF NOT EXISTS usage_activity_membership_event ON usage_activity_membership(event)")
                try execute("CREATE TABLE IF NOT EXISTS usage_file_selection(cursor TEXT PRIMARY KEY,included INTEGER NOT NULL)")
                try execute("""
                    CREATE TABLE IF NOT EXISTS usage_speed(
                      source TEXT NOT NULL, id TEXT NOT NULL, ts REAL NOT NULL, state TEXT NOT NULL,
                      PRIMARY KEY(source,id)) WITHOUT ROWID
                    """)
                try execute("CREATE INDEX IF NOT EXISTS usage_speed_time ON usage_speed(ts)")
                try execute("""
                    CREATE TABLE IF NOT EXISTS usage_speed_rollups(
                      source TEXT NOT NULL, day TEXT NOT NULL, model TEXT NOT NULL,
                      output INTEGER NOT NULL, decode INTEGER NOT NULL,
                      ttft_sum INTEGER NOT NULL, ttft_count INTEGER NOT NULL, samples INTEGER NOT NULL,
                      PRIMARY KEY(source,day,model)) WITHOUT ROWID
                    """)
                try createAggregationSchema()
                try execute("INSERT INTO usage_cursor_status SELECT id,'',?,0 FROM usage_cursors", [String(clock().timeIntervalSince1970)])
                try execute("INSERT INTO usage_dirty_events SELECT source,id FROM usage_events")
                try execute("INSERT OR IGNORE INTO usage_dirty_activity SELECT source,session,CAST(ts/900 AS INTEGER)*900 FROM usage_activity")
                try flushAggregates()
                try validateAggregates()
                try execute("PRAGMA user_version=2")
                try execute("COMMIT")
            }
            try ensureModelRollups()
            try ensureSpeedSchema()
            try ensureTokenArchive()
            if readVersion < 2 { try maintain(force: true) }
        } catch { try? execute("ROLLBACK"); closed = true; sqlite3_close(db); throw error }
    }

    /// Opens a dedicated WAL read-only SQLite connection (`SQLITE_OPEN_READONLY` + `PRAGMA query_only=ON`)
    /// so UI dashboard queries execute concurrently without ever queueing behind `UsageMonitor.collect()`.
    init(readOnlyURL url: URL, clock: @escaping () -> Date = { .now }) throws {
        self.clock = clock
        self.isRebuilding = false
        self.url = url
        try Self.checkPath(url, allowMissing: false)
        var db: OpaquePointer?
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOFOLLOW | SQLITE_OPEN_URI, nil) == SQLITE_OK,
              let db else {
            if let db { sqlite3_close(db) }
            throw UsageReadError.storage
        }
        connection = db
        do {
            try execute("PRAGMA query_only=ON")
            try execute("PRAGMA temp_store=MEMORY")
            try execute("PRAGMA cache_size=-16000")
            try execute("PRAGMA mmap_size=67108864")
            try execute("PRAGMA busy_timeout=1000")
        } catch {
            closed = true
            sqlite3_close(db)
            throw error
        }
    }
    deinit { if !closed { sqlite3_close(connection) } }

    func selectCodexCopy(copies: [URL], selected: URL) throws {
        try execute("BEGIN IMMEDIATE")
        do {
            for file in copies {
                try execute("INSERT INTO usage_file_selection VALUES(?,?) ON CONFLICT(cursor) DO UPDATE SET included=excluded.included",
                    [usageHash("logs-v2|codex" + file.path), file == selected ? "1" : "0"])
            }
            try flushAggregates()
            try execute("COMMIT")
        } catch { try? execute("ROLLBACK"); throw error }
    }

    static func checkPath(_ url: URL, allowMissing: Bool = false) throws {
        // Walk the literal path from the root and reject any symlinked component. Do not normalize
        // with URL.standardizedFileURL first: for a path that exists it rewrites the real
        // /private/var and /private/tmp prefixes to /var and /tmp, both of which are symlinks, so
        // every legitimate file under them would be rejected as unsafe.
        var prefix = ""
        for component in lexicalComponents(url.path) {
            prefix += "/" + component
            var info = stat()
            if lstat(prefix, &info) != 0 {
                // A missing component means every deeper component is missing too.
                if allowMissing && errno == ENOENT { return }
                throw UsageReadError.unsafePath
            }
            guard info.st_mode & S_IFMT != S_IFLNK else { throw UsageReadError.unsafePath }
        }
    }

    /// Splits an absolute path into components lexically, without consulting the filesystem.
    private static func lexicalComponents(_ path: String) -> [String] {
        var components: [String] = []
        for piece in path.split(separator: "/", omittingEmptySubsequences: true) {
            switch piece {
            case ".": continue
            case "..": if !components.isEmpty { components.removeLast() }
            default: components.append(String(piece))
            }
        }
        return components
    }

    func execute(_ sql: String, _ arguments: [String] = []) throws {
        let statement = try prepare(sql, arguments)
        defer { sqlite3_finalize(statement) }
        let code = sqlite3_step(statement)
        guard code == SQLITE_DONE || code == SQLITE_ROW else {
            throw UsageDatabaseError(code: sqlite3_extended_errcode(connection), operation: sql.split(whereSeparator: \.isWhitespace).prefix(2).joined(separator: " "))
        }
    }
    static func inputHandle(_ url: URL, pathChecked: Bool = false) throws -> FileHandle {
        if !pathChecked { try checkPath(url) }
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard descriptor >= 0 else { throw UsageReadError.unsafePath }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            close(descriptor); throw UsageReadError.unsafePath
        }
        return FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    }
    func prepare(_ sql: String, _ arguments: [String] = []) throws -> OpaquePointer {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(connection, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw UsageDatabaseError(code: sqlite3_extended_errcode(connection), operation: sql.split(whereSeparator: \.isWhitespace).prefix(2).joined(separator: " "))
        }
        for (index, value) in arguments.enumerated() {
            guard sqlite3_bind_text(statement, Int32(index + 1), value, -1, transient) == SQLITE_OK else {
                sqlite3_finalize(statement); throw UsageReadError.storage
            }
        }
        return statement
    }
    @inline(__always)
    func bindText(_ statement: OpaquePointer, _ index: Int32, _ value: String) {
        sqlite3_bind_text(statement, index, value, -1, transient)
    }
    @inline(__always)
    func bindOptionalText(_ statement: OpaquePointer, _ index: Int32, _ value: String?) {
        if let value, !value.isEmpty {
            sqlite3_bind_text(statement, index, value, -1, transient)
        } else {
            sqlite3_bind_null(statement, index)
        }
    }
    @inline(__always)
    func bindInt64(_ statement: OpaquePointer, _ index: Int32, _ value: Int64) {
        sqlite3_bind_int64(statement, index, value)
    }
    @inline(__always)
    func bindOptionalInt64(_ statement: OpaquePointer, _ index: Int32, _ value: Int64?) {
        if let value {
            sqlite3_bind_int64(statement, index, value)
        } else {
            sqlite3_bind_null(statement, index)
        }
    }
    @inline(__always)
    func bindDouble(_ statement: OpaquePointer, _ index: Int32, _ value: Double) {
        sqlite3_bind_double(statement, index, value)
    }
    @inline(__always)
    func stepDone(_ statement: OpaquePointer, operation: String) throws {
        let code = sqlite3_step(statement)
        guard code == SQLITE_DONE || code == SQLITE_ROW else {
            throw UsageDatabaseError(code: sqlite3_extended_errcode(connection), operation: operation)
        }
    }
    func text(_ statement: OpaquePointer, _ column: Int32) -> String {
        guard let value = sqlite3_column_text(statement, column) else { return "" }
        return String(cString: value)
    }
    func read<T: Decodable>(_ type: T.Type, table: String, id: String) throws -> T? {
        let column = table == "usage_config" ? "source" : "id"
        let statement = try prepare("SELECT state FROM \(table) WHERE \(column)=?", [id])
        defer { sqlite3_finalize(statement) }
        let result = sqlite3_step(statement)
        if result == SQLITE_DONE { return nil }
        guard result == SQLITE_ROW else { throw UsageReadError.storage }
        return try jsonDecoder.decode(type, from: Data(text(statement, 0).utf8))
    }
    func save<T: Encodable>(_ value: T, table: String, id: String) throws {
        let column = table == "usage_config" ? "source" : "id"
        let encoded = String(decoding: try jsonEncoder.encode(value), as: UTF8.self)
        try execute("INSERT INTO \(table)(\(column),state) VALUES(?,?) ON CONFLICT(\(column)) DO UPDATE SET state=excluded.state", [id, encoded])
    }
    func readCursor(_ id: String) throws -> UsageLogCursor? {
        if let cached = coldCursors[id] { return cached }
        return try read(UsageLogCursor.self, table: "usage_cursors", id: id)
    }
    func cacheColdCursor(_ cursor: UsageLogCursor, id: String) {
        if !coldOrder.contains(id) {
            if coldOrder.count < Self.maximumColdCursors { coldOrder.append(id) }
            else {
                coldCursors[coldOrder[coldPosition]] = nil
                coldOrder[coldPosition] = id
                coldPosition = (coldPosition + 1) % Self.maximumColdCursors
            }
        }
        coldCursors[id] = cursor
    }
    func clearColdCursors() { coldCursors = [:]; coldOrder = []; coldPosition = 0 }

    func commit(_ records: [UsageRecord], cursor: UsageLogCursor, id: String, replace: Bool = false,
                activities: [UsageActivity] = [], credits: [UsageCredit] = [], speed: [UsageSpeedRow] = [], sweep: Bool = false) throws {
        try commitBatch([UsageCommitItem(
            records: records, cursor: cursor, id: id, replace: replace,
            activities: activities, credits: credits, speed: speed, sweep: sweep
        )])
    }

    /// Commits one or more parsed files/chunks inside a single SQLite transaction using reused
    /// prepared statements and a single aggregate flush at the end.
    func commitBatch(_ items: [UsageCommitItem]) throws {
        guard !items.isEmpty else { return }
        try execute("BEGIN IMMEDIATE")
        do {
            var cutoffs: [UsageSource: Double] = [:]
            let nowTS = clock().timeIntervalSince1970
            let ceiling = nowTS + 2 * 86_400
            let historyFloor = Self.historyStart(clock())
            @inline(__always) func plausible(_ date: Date) -> Bool {
                let t = date.timeIntervalSince1970
                return t.isFinite && t > 0 && t <= ceiling
            }

            var neededSources = Set<UsageSource>()
            for item in items {
                for a in item.activities { neededSources.insert(a.source) }
                for s in item.speed { neededSources.insert(s.source) }
            }
            for source in neededSources { cutoffs[source] = try acceptedStart(source) }

            let hasRecords = items.contains { !$0.records.isEmpty }
            let hasActivities = items.contains { !$0.activities.isEmpty }
            let hasSpeed = items.contains { !$0.speed.isEmpty }
            let hasCredits = items.contains { !$0.credits.isEmpty }

            // Pre-prepare statements once for the entire transaction
            let checkArchivedEvent = hasRecords ? try prepare("SELECT 1 FROM usage_archived_ids WHERE source=? AND id=? LIMIT 1") : nil
            let insertEventMax = hasRecords ? try prepare("""
                INSERT INTO usage_events VALUES(?,?,?,?,?,?,?,?,?)
                ON CONFLICT(source,id) DO UPDATE SET ts=excluded.ts,model=excluded.model,input=excluded.input,output=excluded.output,
                cache_read=excluded.cache_read,cache_write=excluded.cache_write,reasoning=excluded.reasoning
                WHERE excluded.input+excluded.output>input+output OR
                (excluded.input+excluded.output=input+output AND (reasoning IS NULL OR excluded.reasoning IS NOT NULL))
                """) : nil
            let insertEventReplace = hasRecords ? try prepare("""
                INSERT INTO usage_events VALUES(?,?,?,?,?,?,?,?,?)
                ON CONFLICT(source,id) DO UPDATE SET ts=excluded.ts,model=excluded.model,input=excluded.input,output=excluded.output,
                cache_read=excluded.cache_read,cache_write=excluded.cache_write,reasoning=excluded.reasoning
                """) : nil
            let insertEventKeep = hasRecords ? try prepare("""
                INSERT INTO usage_events VALUES(?,?,?,?,?,?,?,?,?) ON CONFLICT(source,id) DO NOTHING
                """) : nil
            let insertAnnotation = hasRecords ? try prepare("""
                INSERT INTO usage_annotations VALUES(?,?,?,?)
                ON CONFLICT(source,id) DO UPDATE SET project=excluded.project,session=excluded.session
                """) : nil
            let insertMembership = hasRecords ? try prepare("""
                INSERT INTO usage_membership VALUES(?,?,?,?)
                ON CONFLICT(cursor,source,event) DO UPDATE SET generation=excluded.generation
                """) : nil

            let checkArchivedActivity = hasActivities ? try prepare("SELECT 1 FROM usage_archived_activity_ids WHERE id=? LIMIT 1") : nil
            let insertActivity = hasActivities ? try prepare("""
                INSERT INTO usage_activity(id,ts,state,source,session) VALUES(?,?,?,?,?)
                ON CONFLICT(id) DO UPDATE SET ts=excluded.ts,state=excluded.state,source=excluded.source,session=excluded.session
                """) : nil
            let insertActivityMembership = hasActivities ? try prepare("""
                INSERT INTO usage_activity_membership VALUES(?,?,?)
                ON CONFLICT(cursor,event) DO UPDATE SET generation=excluded.generation
                """) : nil

            let insertSpeed = hasSpeed ? try prepare("""
                INSERT INTO usage_speed VALUES(?,?,?,?)
                ON CONFLICT(source,id) DO UPDATE SET ts=excluded.ts,state=excluded.state
                WHERE ts<>excluded.ts OR state<>excluded.state
                """) : nil
            let insertSpeedOwner = hasSpeed ? try prepare("""
                INSERT INTO usage_speed_membership VALUES(?,?,?,?)
                ON CONFLICT(cursor,source,sample) DO UPDATE SET generation=excluded.generation
                """) : nil
            let insertCredit = hasCredits ? try prepare("""
                INSERT INTO usage_credits VALUES(?,?,?)
                ON CONFLICT(id) DO UPDATE SET ts=excluded.ts,state=excluded.state WHERE ts<>excluded.ts OR state<>excluded.state
                """) : nil
            let saveCursorStmt = try prepare("INSERT INTO usage_cursors(id,state) VALUES(?,?) ON CONFLICT(id) DO UPDATE SET state=excluded.state")

            defer {
                if let s = checkArchivedEvent { sqlite3_finalize(s) }
                if let s = insertEventMax { sqlite3_finalize(s) }
                if let s = insertEventReplace { sqlite3_finalize(s) }
                if let s = insertEventKeep { sqlite3_finalize(s) }
                if let s = insertAnnotation { sqlite3_finalize(s) }
                if let s = insertMembership { sqlite3_finalize(s) }
                if let s = checkArchivedActivity { sqlite3_finalize(s) }
                if let s = insertActivity { sqlite3_finalize(s) }
                if let s = insertActivityMembership { sqlite3_finalize(s) }
                if let s = insertSpeed { sqlite3_finalize(s) }
                if let s = insertSpeedOwner { sqlite3_finalize(s) }
                if let s = insertCredit { sqlite3_finalize(s) }
                sqlite3_finalize(saveCursorStmt)
            }

            var auxiliaryChanged = false
            for item in items {
                let invalidDates = item.records.contains { !plausible($0.date) }
                    || item.activities.contains { !plausible($0.date) }
                    || item.credits.contains { !plausible($0.date) }
                    || item.speed.contains { !plausible($0.date) }
                rejectedFutureDates = rejectedFutureDates || invalidDates
                let generation = item.cursor.generation ?? "ledger"

                if let checkArchivedEvent, let insertEventMax, let insertEventReplace, let insertEventKeep,
                   let insertAnnotation, let insertMembership {
                    for record in item.records {
                        let ts = record.date.timeIntervalSince1970
                        // Token totals accept every dated event, including newly found old
                        // files. Previously sealed events are already represented in the rollups.
                        guard plausible(record.date), ts > 0 else { continue }
                        sqlite3_reset(checkArchivedEvent)
                        sqlite3_clear_bindings(checkArchivedEvent)
                        bindText(checkArchivedEvent, 1, record.source.rawValue)
                        bindText(checkArchivedEvent, 2, record.eventID)
                        let archivedCode = sqlite3_step(checkArchivedEvent)
                        if archivedCode == SQLITE_ROW { continue }
                        guard archivedCode == SQLITE_DONE else { throw UsageReadError.storage }

                        let eventStmt: OpaquePointer
                        if item.replace && !item.forceReplace && Self.usesMaxEventUpsert(record.source) {
                            eventStmt = insertEventMax
                        } else {
                            eventStmt = item.replace ? insertEventReplace : insertEventKeep
                        }
                        sqlite3_reset(eventStmt)
                        sqlite3_clear_bindings(eventStmt)
                        bindText(eventStmt, 1, record.source.rawValue)
                        bindText(eventStmt, 2, record.eventID)
                        bindDouble(eventStmt, 3, ts)
                        bindText(eventStmt, 4, record.model)
                        bindInt64(eventStmt, 5, record.tokens.input)
                        bindInt64(eventStmt, 6, record.tokens.output)
                        bindInt64(eventStmt, 7, record.tokens.cacheRead)
                        bindInt64(eventStmt, 8, record.tokens.cacheWrite)
                        bindOptionalInt64(eventStmt, 9, record.tokens.reasoning)
                        try stepDone(eventStmt, operation: "INSERT usage_events")

                        sqlite3_reset(insertAnnotation)
                        sqlite3_clear_bindings(insertAnnotation)
                        bindText(insertAnnotation, 1, record.source.rawValue)
                        bindText(insertAnnotation, 2, record.eventID)
                        bindOptionalText(insertAnnotation, 3, record.project)
                        bindOptionalText(insertAnnotation, 4, record.session)
                        try stepDone(insertAnnotation, operation: "INSERT usage_annotations")

                        sqlite3_reset(insertMembership)
                        sqlite3_clear_bindings(insertMembership)
                        bindText(insertMembership, 1, item.id)
                        bindText(insertMembership, 2, record.source.rawValue)
                        bindText(insertMembership, 3, record.eventID)
                        bindText(insertMembership, 4, generation)
                        try stepDone(insertMembership, operation: "INSERT usage_membership")
                    }
                }

                if let checkArchivedActivity, let insertActivity, let insertActivityMembership {
                    for activity in item.activities {
                        let ts = activity.date.timeIntervalSince1970
                        guard plausible(activity.date), ts >= cutoffs[activity.source, default: 0] else { continue }
                        let key = activity.source.rawValue + "|" + activity.id
                        sqlite3_reset(checkArchivedActivity)
                        sqlite3_clear_bindings(checkArchivedActivity)
                        bindText(checkArchivedActivity, 1, key)
                        let archivedCode = sqlite3_step(checkArchivedActivity)
                        if archivedCode == SQLITE_ROW { continue }
                        guard archivedCode == SQLITE_DONE else { throw UsageReadError.storage }

                        let data = String(decoding: try jsonEncoder.encode(activity), as: UTF8.self)
                        sqlite3_reset(insertActivity)
                        sqlite3_clear_bindings(insertActivity)
                        bindText(insertActivity, 1, key)
                        bindDouble(insertActivity, 2, ts)
                        bindText(insertActivity, 3, data)
                        bindText(insertActivity, 4, activity.source.rawValue)
                        bindText(insertActivity, 5, activity.session)
                        try stepDone(insertActivity, operation: "INSERT usage_activity")

                        sqlite3_reset(insertActivityMembership)
                        sqlite3_clear_bindings(insertActivityMembership)
                        bindText(insertActivityMembership, 1, item.id)
                        bindText(insertActivityMembership, 2, key)
                        bindText(insertActivityMembership, 3, generation)
                        try stepDone(insertActivityMembership, operation: "INSERT usage_activity_membership")
                    }
                }

                let verifiedReplay = item.sweep && !item.cursor.incomplete && !invalidDates
                if verifiedReplay, let gen = item.cursor.generation {
                    // Only reconcile records previously owned by this file after a complete, successful replay.
                    let stale = """
                        SELECT m.source,m.event FROM usage_membership m WHERE m.cursor=? AND m.generation<>?
                        AND NOT EXISTS(SELECT 1 FROM usage_membership other WHERE other.source=m.source AND other.event=m.event
                        AND (other.cursor<>m.cursor OR other.generation=?))
                        """
                    try execute("DELETE FROM usage_annotations WHERE (source,id) IN (\(stale))", [item.id, gen, gen])
                    try execute("DELETE FROM usage_events WHERE (source,id) IN (\(stale))", [item.id, gen, gen])
                    try execute("DELETE FROM usage_membership WHERE cursor=? AND generation<>?", [item.id, gen])
                    try execute("""
                        DELETE FROM usage_activity WHERE id IN(SELECT m.event FROM usage_activity_membership m
                        WHERE m.cursor=? AND m.generation<>? AND NOT EXISTS(SELECT 1 FROM usage_activity_membership other
                        WHERE other.event=m.event AND (other.cursor<>m.cursor OR other.generation=?)))
                        """, [item.id, gen, gen])
                    try execute("DELETE FROM usage_activity_membership WHERE cursor=? AND generation<>?", [item.id, gen])
                }

                if let insertSpeed, let insertSpeedOwner {
                    for row in item.speed {
                        let ts = row.date.timeIntervalSince1970
                        guard plausible(row.date), ts >= cutoffs[row.source, default: 0] else { continue }
                        let data = String(decoding: try jsonEncoder.encode(row), as: UTF8.self)
                        sqlite3_reset(insertSpeed)
                        sqlite3_clear_bindings(insertSpeed)
                        bindText(insertSpeed, 1, row.source.rawValue)
                        bindText(insertSpeed, 2, row.id)
                        bindDouble(insertSpeed, 3, ts)
                        bindText(insertSpeed, 4, data)
                        try stepDone(insertSpeed, operation: "INSERT usage_speed")
                        if sqlite3_changes(connection) > 0 { auxiliaryChanged = true }
                        sqlite3_reset(insertSpeedOwner)
                        sqlite3_clear_bindings(insertSpeedOwner)
                        bindText(insertSpeedOwner, 1, item.id)
                        bindText(insertSpeedOwner, 2, row.source.rawValue)
                        bindText(insertSpeedOwner, 3, row.id)
                        bindText(insertSpeedOwner, 4, generation)
                        try stepDone(insertSpeedOwner, operation: "INSERT usage_speed_membership")
                    }
                }
                if verifiedReplay, let gen = item.cursor.generation {
                    try execute("""
                        DELETE FROM usage_speed WHERE (source,id) IN (
                            SELECT m.source,m.sample FROM usage_speed_membership m
                            WHERE m.cursor=? AND m.generation<>? AND NOT EXISTS(
                                SELECT 1 FROM usage_speed_membership other
                                WHERE other.source=m.source AND other.sample=m.sample AND other.cursor<>m.cursor))
                        """, [item.id, gen])
                    if sqlite3_changes(connection) > 0 { auxiliaryChanged = true }
                    try execute("DELETE FROM usage_speed_membership WHERE cursor=? AND generation<>?", [item.id, gen])
                }

                if let insertCredit {
                    for credit in item.credits {
                        let ts = credit.date.timeIntervalSince1970
                        guard plausible(credit.date), ts >= historyFloor else { continue }
                        let data = String(decoding: try jsonEncoder.encode(credit), as: UTF8.self)
                        sqlite3_reset(insertCredit)
                        sqlite3_clear_bindings(insertCredit)
                        bindText(insertCredit, 1, credit.id)
                        bindDouble(insertCredit, 2, ts)
                        bindText(insertCredit, 3, data)
                        try stepDone(insertCredit, operation: "INSERT usage_credits")
                        if sqlite3_changes(connection) > 0 { auxiliaryChanged = true }
                    }
                }

                var savedCursor = item.cursor
                if item.finishLedgerReplay { savedCursor.generation = nil }
                savedCursor.incomplete = savedCursor.incomplete || invalidDates
                let encodedCursor = String(decoding: try jsonEncoder.encode(savedCursor), as: UTF8.self)
                sqlite3_reset(saveCursorStmt)
                sqlite3_clear_bindings(saveCursorStmt)
                bindText(saveCursorStmt, 1, item.id)
                bindText(saveCursorStmt, 2, encodedCursor)
                try stepDone(saveCursorStmt, operation: "INSERT usage_cursors")
                coldCursors[item.id] = nil

                if let observeSource = item.observeSource {
                    try observeCursor(item.id, source: observeSource, complete: item.observeComplete,
                                      changed: item.observeChanged, pending: item.observePending)
                }
            }

            if auxiliaryChanged {
                try execute("UPDATE usage_control SET revision=revision+1 WHERE id=1")
            }
            try flushAggregates()
            try execute("COMMIT")
        } catch { try? execute("ROLLBACK"); throw error }
    }

    @inline(__always)
    private static func usesMaxEventUpsert(_ source: UsageSource) -> Bool {
        switch source {
        case .antigravity, .claudeCode, .pi, .omp, .craftAgent, .openclaw, .workbuddy: return true
        default: return false
        }
    }

    func snapshot(now: Date? = nil, query: UsageReadQuery? = nil) throws -> UsageSnapshot {
        try aggregateSnapshot(now: now ?? clock(), query: query)
    }
}
