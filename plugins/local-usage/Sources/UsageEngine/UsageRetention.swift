import AIBroDomain
import Foundation
import SQLite3

extension UsageDatabase {
    /// Keep only the source, model and time buckets needed for accurate local-calendar
    /// totals. The hot and archived tables are disjoint after each transaction.
    func ensureTokenArchive() throws {
        guard try scalar("SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name='usage_token_archive'") == 0 else { return }
        try execute("BEGIN IMMEDIATE")
        do {
            try execute("""
                CREATE TABLE usage_token_archive(
                    source TEXT NOT NULL, bucket REAL NOT NULL, model TEXT NOT NULL,
                    input INTEGER NOT NULL, output INTEGER NOT NULL, cache_read INTEGER NOT NULL,
                    cache_write INTEGER NOT NULL, reasoning INTEGER NOT NULL, known INTEGER NOT NULL, n INTEGER NOT NULL,
                    PRIMARY KEY(source,bucket,model)) WITHOUT ROWID
                """)
            try execute("CREATE INDEX usage_token_archive_time ON usage_token_archive(bucket)")
            // A v1.4 cursor at EOF can represent a skipped file or a log with only
            // its last 92 days imported. Revisit it once, using normal scan budgets.
            try execute("DELETE FROM usage_cursors")
            try execute("DELETE FROM usage_settings WHERE id='replay-headers-v1'")
            for source in UsageSource.allCases {
                guard var status = try read(UsageSourceStatus.self, table: "usage_config", id: source.rawValue),
                      status.enabled else { continue }
                status.pending = true
                status.lastCheckedAt = nil
                try save(status, table: "usage_config", id: source.rawValue)
            }
            try execute("COMMIT")
        } catch { try? execute("ROLLBACK"); throw error }
    }

    /// Run only after compactDetails (or a verified rebuild) and inside its transaction.
    func archiveTokens(source: UsageSource, before start: Double) throws {
        let args = [source.rawValue, String(start)]
        try execute("""
            INSERT INTO usage_token_archive
            SELECT * FROM usage_model_rollups WHERE source=? AND bucket<?
            ON CONFLICT(source,bucket,model) DO UPDATE SET
                input=input+excluded.input, output=output+excluded.output,
                cache_read=cache_read+excluded.cache_read, cache_write=cache_write+excluded.cache_write,
                reasoning=reasoning+excluded.reasoning, known=known+excluded.known, n=n+excluded.n
            """, args)
        // Removing project attribution also subtracts the matching hot model rolls via trigger.
        try execute("DELETE FROM usage_rollups WHERE source=? AND bucket<?", args)
    }

    static func historyStart(_ now: Date) -> Double {
        floor(now.timeIntervalSince1970 / 86_400) * 86_400 - 92 * 86_400
    }
    static func detailStart(_ now: Date) -> Double {
        floor(now.timeIntervalSince1970 / 86_400) * 86_400 - 14 * 86_400
    }
    func acceptedStart(_ source: UsageSource) throws -> Double {
        let statement = try prepare("SELECT sealed_before FROM usage_retention WHERE source=?", [source.rawValue])
        defer { sqlite3_finalize(statement) }
        let start = sqlite3_step(statement) == SQLITE_ROW ? sqlite3_column_double(statement, 0) : Self.historyStart(clock())
        return max(start, Self.historyStart(clock()))
    }

    func observeCursor(_ id: String, source: UsageSource, complete: Bool, changed: Bool = true, pending: Bool = false) throws {
        // The cache entry is still authoritative when an unchanged file has no DB cursor.
        if coldCursors[id] != nil { return }
        // last_seen now means actual reading progress, not repeated directory visits.
        // A verified rebuild also records inspected duplicate files: they have no
        // parsing cursor but still prove that the previous history was checked.
        let day = floor(clock().timeIntervalSince1970 / 86_400) * 86_400
        try execute("""
            INSERT INTO usage_cursor_status SELECT ?,?,?,? WHERE ?='1' OR EXISTS(SELECT 1 FROM usage_cursors WHERE id=?)
            ON CONFLICT(id) DO UPDATE SET source=excluded.source,
                last_seen=CASE WHEN ?='1' THEN excluded.last_seen ELSE last_seen END,complete=excluded.complete
            WHERE (?='1' AND last_seen<>excluded.last_seen) OR complete<>excluded.complete
            """, [id, source.rawValue, String(day), complete ? "1" : "0", isRebuilding ? "1" : "0", id,
                  changed ? "1" : "0", changed ? "1" : "0"])
        if !pending, !isRebuilding { try retireCursorIfUnreferenced(id) }
    }

    private static let unreferencedCursor = """
        NOT EXISTS(SELECT 1 FROM usage_provenance p WHERE p.cursor=c.id)
        AND NOT EXISTS(SELECT 1 FROM usage_membership m WHERE m.cursor=c.id)
        AND NOT EXISTS(SELECT 1 FROM usage_activity_membership a WHERE a.cursor=c.id)
        AND NOT EXISTS(SELECT 1 FROM usage_speed_membership s WHERE s.cursor=c.id)
        """

    private func retireCursorIfUnreferenced(_ id: String) throws {
        let statement = try prepare("SELECT c.state FROM usage_cursors c WHERE c.id=? AND \(Self.unreferencedCursor)", [id])
        defer { sqlite3_finalize(statement) }
        let result = sqlite3_step(statement)
        if result == SQLITE_DONE { return }
        guard result == SQLITE_ROW else { throw UsageReadError.storage }
        let cursor = try JSONDecoder().decode(UsageLogCursor.self, from: Data(text(statement, 0).utf8))
        try execute("DELETE FROM usage_cursors WHERE id=?", [id])
        try execute("DELETE FROM usage_cursor_status WHERE id=?", [id])
        cacheColdCursor(cursor, id: id)
    }

    private func retireExpiredCursors() throws {
        guard !isRebuilding else { return }
        let condition = """
            c.id IN (SELECT id FROM usage_cursor_status WHERE complete=1 OR last_seen<?)
            AND \(Self.unreferencedCursor)
            """
        let args = [String(Self.detailStart(clock()))]
        let statement = try prepare("SELECT c.id,c.state FROM usage_cursors c WHERE \(condition) LIMIT ?", args + [String(Self.maximumColdCursors)])
        defer { sqlite3_finalize(statement) }
        var retired: [(String, UsageLogCursor)] = []
        while true {
            let result = sqlite3_step(statement)
            if result == SQLITE_DONE { break }
            guard result == SQLITE_ROW else { throw UsageReadError.storage }
            retired.append((text(statement, 0), try JSONDecoder().decode(UsageLogCursor.self, from: Data(text(statement, 1).utf8))))
        }
        try execute("DELETE FROM usage_cursors WHERE id IN (SELECT c.id FROM usage_cursors c WHERE \(condition))", args)
        try execute("DELETE FROM usage_cursor_status WHERE id NOT IN (SELECT id FROM usage_cursors)")
        for (id, cursor) in retired { cacheColdCursor(cursor, id: id) }
    }

    func sealHistory(source: UsageSource) throws {
        guard !isRebuilding else { return }
        let cutoff = Self.detailStart(clock())
        let sourceID = source.rawValue
        guard try scalar("""
            SELECT EXISTS(SELECT 1 FROM usage_events WHERE source=? AND ts<?)
                OR EXISTS(SELECT 1 FROM usage_activity WHERE source=? AND ts<?)
                OR EXISTS(SELECT 1 FROM usage_speed WHERE source=? AND ts<?)
            """, [sourceID, String(cutoff), sourceID, String(cutoff), sourceID, String(cutoff)]) != 0 else { return }
        try execute("BEGIN IMMEDIATE")
        do {
            try flushAggregates()
            try execute("INSERT INTO usage_retention VALUES(?,?) ON CONFLICT(source) DO UPDATE SET sealed_before=excluded.sealed_before",
                        [source.rawValue, String(cutoff)])
            try compactDetails(source: source, before: cutoff)
            try archiveTokens(source: source, before: Self.historyStart(clock()))
            try execute("COMMIT")
        } catch { try? execute("ROLLBACK"); throw error }
    }

    private func compactDetails(source: UsageSource, before cutoff: Double) throws {
        let args = [source.rawValue, String(cutoff)]
        try execute("""
            INSERT INTO usage_provenance SELECT e.source,m.cursor,MAX(e.ts)
            FROM usage_events e JOIN usage_membership m ON m.source=e.source AND m.event=e.id
            WHERE e.source=? AND e.ts<? GROUP BY e.source,m.cursor
            ON CONFLICT(source,cursor) DO UPDATE SET last_ts=MAX(last_ts,excluded.last_ts)
            """, args)
        try execute("""
            INSERT INTO usage_provenance SELECT a.source,m.cursor,MAX(a.ts)
            FROM usage_activity a JOIN usage_activity_membership m ON m.event=a.id
            WHERE a.source=? AND a.ts<? GROUP BY a.source,m.cursor
            ON CONFLICT(source,cursor) DO UPDATE SET last_ts=MAX(last_ts,excluded.last_ts)
            """, args)
        // The aggregates have already accepted these contributions. Retiring a detail is not a
        // business deletion. This switch and all deletes live in the same rollback-safe transaction.
        try execute("UPDATE usage_control SET suppress=1 WHERE id=1")
        try execute("INSERT OR REPLACE INTO usage_archived_ids SELECT source,id,ts FROM usage_events WHERE source=? AND ts<?", args)
        try execute("INSERT OR REPLACE INTO usage_archived_activity_ids SELECT id,source,ts FROM usage_activity WHERE source=? AND ts<?", args)
        let expired = "SELECT source,id FROM usage_events WHERE source=? AND ts<?"
        try execute("DELETE FROM usage_annotations WHERE (source,id) IN (\(expired))", args)
        try execute("DELETE FROM usage_membership WHERE (source,event) IN (\(expired))", args)
        try execute("DELETE FROM usage_contributions WHERE (source,id) IN (\(expired))", args)
        try execute("DELETE FROM usage_events WHERE source=? AND ts<?", args)
        try execute("DELETE FROM usage_activity_membership WHERE event IN (SELECT id FROM usage_activity WHERE source=? AND ts<?)", args)
        try execute("DELETE FROM usage_activity WHERE source=? AND ts<?", args)
        // 速度明细按同一封存边界折叠到日/来源/模型 rollup；rollup 之外不保留明细。
        try sealSpeedRows(source: source, cutoff: cutoff)
        try execute("UPDATE usage_control SET suppress=0 WHERE id=1")
    }

    func maintain(force: Bool = false) throws {
        guard !isRebuilding else { return }
        let today = floor(clock().timeIntervalSince1970 / 86_400) * 86_400
        let previous = try read(Double.self, table: "usage_settings", id: "maintenance-day")
        guard force || previous != today else { return }
        let start = Self.historyStart(clock())
        try execute("BEGIN IMMEDIATE")
        do {
            try flushAggregates()
            for source in UsageSource.allCases {
                let status = try read(UsageSourceStatus.self, table: "usage_config", id: source.rawValue)
                guard status?.pending != true else { continue }
                try compactDetails(source: source, before: start)
                try archiveTokens(source: source, before: start)
            }
            try execute("DELETE FROM usage_activity_rollups WHERE bucket<?", [String(start)])
            // Retain token event IDs and cursor provenance for replay and rebuild verification.
            try execute("DELETE FROM usage_archived_activity_ids WHERE ts<?", [String(start)])
            try retireExpiredCursors()
            try execute("""
                DELETE FROM usage_file_selection WHERE cursor NOT IN (SELECT cursor FROM usage_provenance)
                AND cursor NOT IN (SELECT cursor FROM usage_membership)
                AND cursor NOT IN (SELECT cursor FROM usage_activity_membership)
                AND cursor NOT IN (SELECT cursor FROM usage_speed_membership)
                """)
            // Keep one baseline per still-active credit period, so the first visible increment remains exact.
            try execute("""
                DELETE FROM usage_credits WHERE ts<? AND id NOT IN (
                    SELECT id FROM usage_credits c WHERE c.ts=(SELECT MAX(p.ts) FROM usage_credits p
                        WHERE json_extract(p.state,'$.period')=json_extract(c.state,'$.period') AND p.ts<?)
                    AND EXISTS(SELECT 1 FROM usage_credits n WHERE n.ts>=? AND json_extract(n.state,'$.period')=json_extract(c.state,'$.period')))
                """, [String(start), String(start), String(start)])
            try save(today, table: "usage_settings", id: "maintenance-day")
            try execute("UPDATE usage_control SET revision=revision+1 WHERE id=1")
            try execute("COMMIT")
        } catch { try? execute("ROLLBACK"); throw error }
        // Incremental reclamation has a fixed work budget; VACUUM is reserved for the one-off migration.
        let reclaim = try prepare("PRAGMA incremental_vacuum(1024)")
        defer { sqlite3_finalize(reclaim) }
        while true {
            let code = sqlite3_step(reclaim)
            if code == SQLITE_DONE { break }
            guard code == SQLITE_ROW else { throw UsageReadError.storage }
            try Task.checkCancellation()
        }
        try execute("PRAGMA wal_checkpoint(PASSIVE)")
    }
}
