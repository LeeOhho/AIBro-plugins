import AIBroDomain
import Darwin
import Foundation
import SQLite3

enum UsageMigrationError: Error { case reclamationMode, integrity, checkpoint }

enum UsageStorageMigration {
    /// Leave v1 untouched for application rollback. A failed candidate is never promoted.
    static func prepare(in root: URL) throws -> URL {
        let target = root.appendingPathComponent("usage-v2.sqlite3")
        if FileManager.default.fileExists(atPath: target.path) { try UsageDatabase.checkPath(target); return target }
        let legacy = root.appendingPathComponent("usage-v1.sqlite3")
        guard FileManager.default.fileExists(atPath: legacy.path) else { return target }
        let candidate = root.appendingPathComponent("usage-v2-migration.sqlite3")
        let compacted = root.appendingPathComponent("usage-v2-compact.sqlite3")
        try removeCandidate(candidate)
        try removeCandidate(compacted)
        defer { try? removeCandidate(candidate); try? removeCandidate(compacted) }
        do {
            try backup(from: legacy, to: candidate)
            try upgrade(candidate, into: compacted)
            try verify(compacted)
            let file = try FileHandle(forWritingTo: compacted)
            try file.synchronize(); try file.close()
            try FileManager.default.moveItem(at: compacted, to: target)
        } catch { throw error }
        return target
    }

    private static func upgrade(_ url: URL, into compacted: URL) throws {
        let database = try UsageDatabase(url: url)
        // All existing contributions have been verified before any pruning. Existing history is
        // complete to the extent originally observed, so it can be sealed without another source scan.
        for source in UsageSource.allCases {
            let status = try database.read(UsageSourceStatus.self, table: "usage_config", id: source.rawValue)
            if status?.pending != true { try database.sealHistory(source: source) }
        }
        // An explicit destination avoids Apple's unnamed temporary-file failure under NOFOLLOW
        // and keeps all migration work in the owned support directory. It also builds pointer maps.
        // Apple's VACUUM INTO refuses even an existing zero-byte output. The private parent protects
        // the candidate during creation; verify() immediately enforces the final 0600 file mode.
        var parent = stat()
        guard lstat(compacted.deletingLastPathComponent().path, &parent) == 0,
              parent.st_mode & S_IFMT == S_IFDIR, parent.st_mode & 0o077 == 0, parent.st_uid == getuid() else {
            throw UsageReadError.unsafePath
        }
        try database.execute("PRAGMA auto_vacuum=INCREMENTAL")
        try database.execute("VACUUM INTO ?", [compacted.path])
    }

    private static func verify(_ url: URL) throws {
        let database = try UsageDatabase(url: url)
        guard try database.scalar("PRAGMA auto_vacuum") == 2 else { throw UsageMigrationError.reclamationMode }
        let check = try database.prepare("PRAGMA integrity_check")
        let intact = sqlite3_step(check) == SQLITE_ROW && database.text(check, 0) == "ok"
        sqlite3_finalize(check)
        guard intact else { throw UsageMigrationError.integrity }
        guard try database.scalar("PRAGMA wal_checkpoint(TRUNCATE)") == 0 else { throw UsageMigrationError.checkpoint }
    }

    static func backup(from source: URL, to destination: URL) throws {
        try UsageDatabase.checkPath(source)
        try UsageDatabase.checkPath(destination, allowMissing: true)
        for suffix in ["-wal", "-shm", "-journal"] {
            try UsageDatabase.checkPath(URL(fileURLWithPath: source.path + suffix), allowMissing: true)
        }
        let before = try identity(source)
        let immutable = !hasJournal(source)
        // A closed WAL database has no shared-memory files. Apple's read-only VFS cannot recreate
        // them. Immutable mode is only used for a quiescent file, whose identity/time/size and absence
        // of journals are checked again after backup; a concurrent change rejects the candidate.
        let address = immutable ? source.absoluteString + "?immutable=1" : source.path
        var input: OpaquePointer?, output: OpaquePointer?
        guard sqlite3_open_v2(address, &input, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOFOLLOW | SQLITE_OPEN_URI, nil) == SQLITE_OK,
              let input else { if let input { sqlite3_close(input) }; throw UsageReadError.storage }
        defer { sqlite3_close(input) }
        FileManager.default.createFile(atPath: destination.path, contents: nil, attributes: [.posixPermissions: 0o600])
        guard sqlite3_open_v2(destination.path, &output, SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOFOLLOW, nil) == SQLITE_OK,
              let output else { if let output { sqlite3_close(output) }; throw UsageReadError.storage }
        defer { sqlite3_close(output) }
        guard let copy = sqlite3_backup_init(output, "main", input, "main") else { throw UsageReadError.storage }
        let result = sqlite3_backup_step(copy, -1)
        let finish = sqlite3_backup_finish(copy)
        guard result == SQLITE_DONE, finish == SQLITE_OK else { throw UsageReadError.storage }
        if immutable, try hasJournal(source) || identity(source) != before { throw UsageReadError.storage }
    }

    private static func hasJournal(_ url: URL) -> Bool {
        ["-wal", "-journal"].contains { FileManager.default.fileExists(atPath: url.path + $0) }
    }

    private static func identity(_ url: URL) throws -> [Int64] {
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(), info.st_nlink == 1 else {
            throw UsageReadError.unsafePath
        }
        return [Int64(info.st_dev), Int64(info.st_ino), Int64(info.st_size), Int64(info.st_mtimespec.tv_sec),
                Int64(info.st_mtimespec.tv_nsec), Int64(info.st_ctimespec.tv_sec), Int64(info.st_ctimespec.tv_nsec)]
    }

    static func removeCandidate(_ url: URL) throws {
        for suffix in ["", "-wal", "-shm"] {
            let file = URL(fileURLWithPath: url.path + suffix)
            try UsageDatabase.checkPath(file, allowMissing: true)
            if FileManager.default.fileExists(atPath: file.path) { try FileManager.default.removeItem(at: file) }
        }
    }
}

extension UsageDatabase {
    /// Full parity is a migration/rebuild gate, never part of a normal refresh.
    func validateAggregates() throws {
        let differences = try scalar("""
            WITH expected AS (
                SELECT source,CAST(ts/900 AS INTEGER)*900 AS bucket,model,project,
                    SUM(input) AS input,SUM(output) AS output,SUM(cache_read) AS cache_read,SUM(cache_write) AS cache_write,
                    SUM(COALESCE(reasoning,0)) AS reasoning,COUNT(reasoning) AS known,COUNT(*) AS n
                FROM usage_selected_events GROUP BY source,bucket,model,project
            ), missing AS (SELECT * FROM expected EXCEPT SELECT * FROM usage_rollups),
               extra AS (SELECT * FROM usage_rollups EXCEPT SELECT * FROM expected)
            SELECT (SELECT COUNT(*) FROM missing)+(SELECT COUNT(*) FROM extra)
            """)
        guard differences == 0 else { throw UsageReadError.storage }
        let activities = try scalar("""
            SELECT (SELECT COUNT(*) FROM usage_selected_activity WHERE json_extract(state,'$.role') IN ('user','assistant'))
                 - COALESCE((SELECT SUM(json_extract(state,'$.messages')) FROM usage_activity_rollups),0)
            """)
        let prompts = try scalar("""
            SELECT (SELECT COUNT(*) FROM usage_selected_activity WHERE json_extract(state,'$.role')='user')
                 - COALESCE((SELECT SUM(json_extract(state,'$.userMessages')) FROM usage_activity_rollups),0)
            """)
        guard activities == 0, prompts == 0 else { throw UsageReadError.storage }
    }
}
