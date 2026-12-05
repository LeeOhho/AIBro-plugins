import AIBroDomain
import Darwin
import Foundation
import SQLite3

struct UsageDatabaseError: Error, LocalizedError {
    var code: Int32
    var operation: String
    var errorDescription: String? { "本机统计未能保存，请重试" }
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
                try maintain(force: true)
            }
            try ensureModelRollups()
            try ensureSpeedSchema()
        } catch { try? execute("ROLLBACK"); closed = true; sqlite3_close(db); throw error }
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
        var part = url.standardizedFileURL
        while part.path != "/" {
            var info = stat()
            if lstat(part.path, &info) != 0 {
                if allowMissing && errno == ENOENT { part.deleteLastPathComponent(); continue }
                throw UsageReadError.unsafePath
            }
            guard info.st_mode & S_IFMT != S_IFLNK else { throw UsageReadError.unsafePath }
            part.deleteLastPathComponent()
        }
    }

    func execute(_ sql: String, _ arguments: [String] = []) throws {
        let statement = try prepare(sql, arguments)
        defer { sqlite3_finalize(statement) }
        let code = sqlite3_step(statement)
        guard code == SQLITE_DONE || code == SQLITE_ROW else {
            throw UsageDatabaseError(code: sqlite3_extended_errcode(connection), operation: sql.split(whereSeparator: \.isWhitespace).prefix(2).joined(separator: " "))
        }
    }
    static func inputHandle(_ url: URL) throws -> FileHandle {
        try checkPath(url)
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
        return try JSONDecoder().decode(type, from: Data(text(statement, 0).utf8))
    }
    func save<T: Encodable>(_ value: T, table: String, id: String) throws {
        let column = table == "usage_config" ? "source" : "id"
        let encoded = String(decoding: try JSONEncoder().encode(value), as: UTF8.self)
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
        try execute("BEGIN IMMEDIATE")
        do {
            var cutoffs: [UsageSource: Double] = [:]
            let ceiling = clock().timeIntervalSince1970 + 2 * 86_400
            func plausible(_ date: Date) -> Bool { date.timeIntervalSince1970.isFinite && date.timeIntervalSince1970 <= ceiling }
            let invalidDates = records.contains { !plausible($0.date) } || activities.contains { !plausible($0.date) } || credits.contains { !plausible($0.date) } || speed.contains { !plausible($0.date) }
            rejectedFutureDates = rejectedFutureDates || invalidDates
            for source in Set(records.map(\.source) + activities.map(\.source) + speed.map(\.source)) { cutoffs[source] = try acceptedStart(source) }
            for record in records where plausible(record.date) && record.date.timeIntervalSince1970 >= cutoffs[record.source, default: 0] {
                // A parser/date repair must not resurrect an ID whose earlier contribution is sealed.
                // A verified history rebuild will move that contribution across the boundary atomically.
                guard try scalar("SELECT COUNT(*) FROM usage_archived_ids WHERE source=? AND id=?", [record.source.rawValue, record.eventID]) == 0 else { continue }
                let update: String
                if replace, [.antigravity, .claudeCode, .pi, .omp, .craftAgent, .openclaw, .workbuddy].contains(record.source) {
                    // App/CLI histories can contain the same response. A stale copy must not shrink its final usage.
                    update = """
                        DO UPDATE SET ts=excluded.ts,model=excluded.model,input=excluded.input,output=excluded.output,
                        cache_read=excluded.cache_read,cache_write=excluded.cache_write,reasoning=excluded.reasoning
                        WHERE excluded.input+excluded.output>input+output OR
                        (excluded.input+excluded.output=input+output AND (reasoning IS NULL OR excluded.reasoning IS NOT NULL))
                        """
                } else {
                    update = replace ? "DO UPDATE SET ts=excluded.ts,model=excluded.model,input=excluded.input,output=excluded.output,cache_read=excluded.cache_read,cache_write=excluded.cache_write,reasoning=excluded.reasoning" : "DO NOTHING"
                }
                try execute("""
                    INSERT INTO usage_events VALUES(?,?,?,?,?,?,?,?,NULLIF(?,''))
                    ON CONFLICT(source,id) \(update)
                    """, [record.source.rawValue, record.eventID, String(record.date.timeIntervalSince1970), record.model,
                          String(record.tokens.input), String(record.tokens.output), String(record.tokens.cacheRead),
                          String(record.tokens.cacheWrite), record.tokens.reasoning.map(String.init) ?? ""])
                try execute("INSERT INTO usage_annotations VALUES(?,?,NULLIF(?,''),NULLIF(?,'')) ON CONFLICT(source,id) DO UPDATE SET project=excluded.project,session=excluded.session",
                    [record.source.rawValue, record.eventID, record.project ?? "", record.session ?? ""])
                try execute("INSERT INTO usage_membership VALUES(?,?,?,?) ON CONFLICT(cursor,source,event) DO UPDATE SET generation=excluded.generation",
                    [id, record.source.rawValue, record.eventID, cursor.generation ?? "ledger"])
            }
            for activity in activities where plausible(activity.date) && activity.date.timeIntervalSince1970 >= cutoffs[activity.source, default: 0] {
                guard try scalar("SELECT COUNT(*) FROM usage_archived_activity_ids WHERE id=?", [activity.source.rawValue + "|" + activity.id]) == 0 else { continue }
                let data = String(decoding: try JSONEncoder().encode(activity), as: UTF8.self)
                try execute("INSERT INTO usage_activity(id,ts,state,source,session) VALUES(?,?,?,?,?) ON CONFLICT(id) DO UPDATE SET ts=excluded.ts,state=excluded.state,source=excluded.source,session=excluded.session",
                    [activity.source.rawValue + "|" + activity.id, String(activity.date.timeIntervalSince1970), data, activity.source.rawValue, activity.session])
                try execute("INSERT INTO usage_activity_membership VALUES(?,?,?) ON CONFLICT(cursor,event) DO UPDATE SET generation=excluded.generation",
                    [id, activity.source.rawValue + "|" + activity.id, cursor.generation ?? "ledger"])
            }
            if sweep, let generation = cursor.generation {
                // Only reconcile records previously owned by this file after a complete, successful replay.
                // A copied record that is still referenced by another file remains present.
                let stale = """
                    SELECT m.source,m.event FROM usage_membership m WHERE m.cursor=? AND m.generation<>?
                    AND NOT EXISTS(SELECT 1 FROM usage_membership other WHERE other.source=m.source AND other.event=m.event
                    AND (other.cursor<>m.cursor OR other.generation=?))
                    """
                try execute("DELETE FROM usage_annotations WHERE (source,id) IN (\(stale))", [id, generation, generation])
                try execute("DELETE FROM usage_events WHERE (source,id) IN (\(stale))", [id, generation, generation])
                try execute("DELETE FROM usage_membership WHERE cursor=? AND generation<>?", [id, generation])
                try execute("""
                    DELETE FROM usage_activity WHERE id IN(SELECT m.event FROM usage_activity_membership m
                    WHERE m.cursor=? AND m.generation<>? AND NOT EXISTS(SELECT 1 FROM usage_activity_membership other
                    WHERE other.event=m.event AND (other.cursor<>m.cursor OR other.generation=?)))
                    """, [id, generation, generation])
                try execute("DELETE FROM usage_activity_membership WHERE cursor=? AND generation<>?", [id, generation])
            }
            for row in speed where plausible(row.date) && row.date.timeIntervalSince1970 >= cutoffs[row.source, default: 0] {
                let data = String(decoding: try JSONEncoder().encode(row), as: UTF8.self)
                try execute("INSERT INTO usage_speed VALUES(?,?,?,?) ON CONFLICT(source,id) DO UPDATE SET ts=excluded.ts,state=excluded.state",
                    [row.source.rawValue, row.id, String(row.date.timeIntervalSince1970), data])
            }
            for credit in credits where plausible(credit.date) && credit.date.timeIntervalSince1970 >= Self.historyStart(clock()) {
                try execute("INSERT INTO usage_credits VALUES(?,?,?) ON CONFLICT(id) DO UPDATE SET ts=excluded.ts,state=excluded.state WHERE ts<>excluded.ts OR state<>excluded.state",
                    [credit.id, String(credit.date.timeIntervalSince1970), String(decoding: try JSONEncoder().encode(credit), as: UTF8.self)])
                if sqlite3_changes(connection) > 0 { try execute("UPDATE usage_control SET revision=revision+1 WHERE id=1") }
            }
            var savedCursor = cursor
            savedCursor.incomplete = savedCursor.incomplete || invalidDates
            try save(savedCursor, table: "usage_cursors", id: id)
            coldCursors[id] = nil
            try flushAggregates()
            try execute("COMMIT")
        } catch { try? execute("ROLLBACK"); throw error }
    }
    func snapshot(now: Date? = nil, query: UsageReadQuery? = nil) throws -> UsageSnapshot {
        try aggregateSnapshot(now: now ?? clock(), query: query)
    }
}
