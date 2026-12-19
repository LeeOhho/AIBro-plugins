import Darwin
import Foundation
import SQLite3

/// Strictly read-only SQLite helper backed by system `libsqlite3`.
/// Never creates, writes, or checkpoints database files or WAL sidecars.
final class ReadOnlySQLite {
    enum Value: Sendable {
        case text(String)
        case int(Int64)
        case double(Double)
    }

    private var handle: OpaquePointer?
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    private init(handle: OpaquePointer) {
        self.handle = handle
    }

    deinit {
        close()
    }

    func close() {
        if let handle {
            sqlite3_close_v2(handle)
            self.handle = nil
        }
    }

    /// Opens a database strictly read-only, runs `body`, and closes the handle immediately
    /// so external AI tools can freely checkpoint or replace their SQLite files.
    static func withDatabase<T>(path: String, _ body: (ReadOnlySQLite) -> T?) -> T? {
        guard let db = open(path: path) else { return nil }
        defer { db.close() }
        return body(db)
    }

    private static func open(path: String) -> ReadOnlySQLite? {
        guard FileManager.default.fileExists(atPath: path) else { return nil }
        let escaped = escapeURIPath(path)

        if isWALDatabase(path: path) {
            let hasSHM = FileManager.default.fileExists(atPath: path + "-shm")
            let hasWAL = FileManager.default.fileExists(atPath: path + "-wal")
            if hasSHM && hasWAL {
                // Active WAL writer holds `-shm`: normal read-only open sees live WAL frames
                // without creating any files in the external tool's directory.
                return openURI("file:\(escaped)?mode=ro")
            }
            // If either companion is absent, never create it. Refuse immutable reads if a non-empty WAL
            // exists (which would silently hide uncommitted WAL transitions like `completed`).
            guard !hasNonEmptyWAL(databasePath: path) else { return nil }
            guard let db = openURI("file:\(escaped)?mode=ro&immutable=1"),
                  !hasNonEmptyWAL(databasePath: path) else { return nil }
            return db
        }

        return openURI("file:\(escaped)?mode=ro")
    }

    private static func openURI(_ uri: String) -> ReadOnlySQLite? {
        var rawHandle: OpaquePointer?
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_URI | SQLITE_OPEN_NOMUTEX
        let code = sqlite3_open_v2(uri, &rawHandle, flags, nil)
        guard code == SQLITE_OK, let handle = rawHandle else {
            if let rawHandle {
                sqlite3_close_v2(rawHandle)
            }
            return nil
        }
        sqlite3_busy_timeout(handle, 150)
        _ = sqlite3_exec(handle, "PRAGMA query_only = ON;", nil, nil, nil)

        // Probe immediately: WAL-without-shm surfaces SQLITE_CANTOPEN on first prepare, not open.
        var probe: OpaquePointer?
        let prepareCode = sqlite3_prepare_v2(handle, "SELECT 1 FROM sqlite_master LIMIT 1;", -1, &probe, nil)
        if prepareCode != SQLITE_OK {
            sqlite3_finalize(probe)
            sqlite3_close_v2(handle)
            return nil
        }
        let stepCode = sqlite3_step(probe)
        sqlite3_finalize(probe)
        guard stepCode == SQLITE_ROW || stepCode == SQLITE_DONE else {
            sqlite3_close_v2(handle)
            return nil
        }
        return ReadOnlySQLite(handle: handle)
    }

    func schemaVersion() -> Int64? {
        guard let rows = queryRows("PRAGMA schema_version;", limit: 1),
              let raw = rows.first?.first else {
            return nil
        }
        return Int64(raw.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// Strictly read-only kernel check (`fcntl(F_GETLK)`) for whether another live process
    /// currently holds a POSIX write lock on `path`. Never acquires or modifies any lock.
    static func isFileLockedByOtherProcess(path: String) -> Bool {
        let fd = Darwin.open(path, O_RDONLY | O_NONBLOCK)
        guard fd >= 0 else { return false }
        defer { _ = Darwin.close(fd) }
        var lock = flock()
        lock.l_type = Int16(F_WRLCK)
        lock.l_whence = Int16(SEEK_SET)
        lock.l_start = 0
        lock.l_len = 0
        guard fcntl(fd, F_GETLK, &lock) == 0 else { return false }
        return lock.l_type != Int16(F_UNLCK) && lock.l_pid > 0 && lock.l_pid != getpid()
    }

    func tableExists(_ table: String) -> Bool {
        guard let rows = queryRows(
            "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ? LIMIT 1;",
            bindings: [.text(table)],
            limit: 1
        ) else {
            return false
        }
        return !rows.isEmpty
    }

    func columns(of table: String) -> Set<String> {
        guard table.unicodeScalars.allSatisfy({
            CharacterSet(charactersIn: "0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ_").contains($0)
        }) else {
            return []
        }
        guard let rows = queryRows("PRAGMA table_info(\"\(table)\");", limit: 256) else {
            return []
        }
        var names = Set<String>()
        for row in rows where row.count >= 2 {
            names.insert(row[1].lowercased())
        }
        return names
    }

    func queryRows(_ sql: String, bindings: [Value] = [], limit: Int = 512) -> [[String]]? {
        guard let handle else { return nil }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            sqlite3_finalize(statement)
            return nil
        }
        defer { sqlite3_finalize(statement) }

        for (index, value) in bindings.enumerated() {
            let slot = Int32(index + 1)
            let bindCode: Int32
            switch value {
            case .text(let string):
                bindCode = sqlite3_bind_text(statement, slot, string, -1, Self.transient)
            case .int(let number):
                bindCode = sqlite3_bind_int64(statement, slot, number)
            case .double(let number):
                bindCode = sqlite3_bind_double(statement, slot, number)
            }
            guard bindCode == SQLITE_OK else { return nil }
        }

        let columnCount = Int(sqlite3_column_count(statement))
        var rows: [[String]] = []
        while rows.count < limit {
            let step = sqlite3_step(statement)
            if step == SQLITE_ROW {
                var row: [String] = []
                row.reserveCapacity(columnCount)
                for col in 0..<columnCount {
                    row.append(columnString(statement: statement, index: Int32(col)))
                }
                rows.append(row)
            } else if step == SQLITE_DONE {
                return rows
            } else {
                return nil
            }
        }
        return rows
    }

    private func columnString(statement: OpaquePointer, index: Int32) -> String {
        switch sqlite3_column_type(statement, index) {
        case SQLITE_NULL:
            return ""
        case SQLITE_INTEGER:
            return String(sqlite3_column_int64(statement, index))
        case SQLITE_FLOAT:
            return String(sqlite3_column_double(statement, index))
        case SQLITE_TEXT:
            guard let ptr = sqlite3_column_text(statement, index) else { return "" }
            return String(cString: ptr)
        case SQLITE_BLOB:
            return ""
        default:
            return ""
        }
    }

    private static func escapeURIPath(_ path: String) -> String {
        var result = ""
        result.reserveCapacity(path.count)
        for char in path {
            switch char {
            case "%": result += "%25"
            case "?": result += "%3F"
            case "#": result += "%23"
            default: result.append(char)
            }
        }
        return result
    }

    private static func isWALDatabase(path: String) -> Bool {
        guard let handle = FileHandle(forReadingAtPath: path) else { return false }
        defer { try? handle.close() }
        guard let header = try? handle.read(upToCount: 20), header.count >= 20 else { return false }
        return header[18] == 2 || header[19] == 2
    }

    private static func hasNonEmptyWAL(databasePath: String) -> Bool {
        let walPath = databasePath + "-wal"
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: walPath),
              let size = attributes[.size] as? NSNumber else {
            return false
        }
        return size.int64Value > 0
    }
}
