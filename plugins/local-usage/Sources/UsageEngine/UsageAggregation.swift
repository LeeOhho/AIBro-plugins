import AIBroDomain
import Foundation
import SQLite3

extension UsageDatabase {
    /// Update only changed contributions, subtracting the last accepted version before adding the
    /// selected replacement. Counts make unknown reasoning and removal of empty groups reversible.
    func flushAggregates() throws {
        let changes = try scalar("SELECT (SELECT COUNT(*) FROM usage_dirty_events)+(SELECT COUNT(*) FROM usage_dirty_activity)")
        guard changes > 0 else { return }
        try applyContributions(sign: -1)
        try execute("DELETE FROM usage_contributions WHERE (source,id) IN (SELECT source,id FROM usage_dirty_events)")
        try execute("""
            INSERT INTO usage_contributions
            SELECT source,id,CAST(ts/900 AS INTEGER)*900,model,project,input,output,cache_read,cache_write,
                   COALESCE(reasoning,0),reasoning IS NOT NULL,1
            FROM usage_selected_events WHERE (source,id) IN (SELECT source,id FROM usage_dirty_events)
            """)
        try applyContributions(sign: 1)
        try execute("DELETE FROM usage_rollups WHERE n=0")
        guard try scalar("SELECT COUNT(*) FROM usage_rollups WHERE n<0 OR known<0 OR known>n OR input<0 OR output<0 OR cache_read<0 OR cache_write<0") == 0 else {
            throw UsageReadError.storage
        }
        let dirty = try prepare("SELECT source,session,bucket FROM usage_dirty_activity")
        defer { sqlite3_finalize(dirty) }
        while true {
            let code = sqlite3_step(dirty)
            if code == SQLITE_DONE { break }
            guard code == SQLITE_ROW else { throw UsageReadError.storage }
            try Task.checkCancellation()
            let source = text(dirty, 0), session = text(dirty, 1), bucket = sqlite3_column_double(dirty, 2)
            let arguments = [source, session, String(bucket)]
            try execute("DELETE FROM usage_activity_rollups WHERE source=? AND session=? AND bucket=?", arguments)
            let statement = try prepare("SELECT state FROM usage_selected_activity WHERE source=? AND session=? AND ts>=? AND ts<? ORDER BY ts,id",
                                        arguments + [String(bucket + 900)])
            defer { sqlite3_finalize(statement) }
            var segment: UsageActivitySegment?
            while true {
                let code = sqlite3_step(statement)
                if code == SQLITE_DONE { break }
                guard code == SQLITE_ROW else { throw UsageReadError.storage }
                let event = try JSONDecoder().decode(UsageActivity.self, from: Data(text(statement, 0).utf8))
                segment = segment.map { $0.appending(UsageActivitySegment(event)) } ?? UsageActivitySegment(event)
            }
            if let segment {
                try execute("INSERT INTO usage_activity_rollups VALUES(?,?,?,?)", arguments + [String(decoding: try JSONEncoder().encode(segment), as: UTF8.self)])
            }
        }
        try execute("DELETE FROM usage_dirty_events")
        try execute("DELETE FROM usage_dirty_activity")
        try execute("UPDATE usage_control SET revision=revision+1 WHERE id=1")
    }

    private func applyContributions(sign: Int) throws {
        let fields = ["input", "output", "cache_read", "cache_write", "reasoning", "known", "n"]
        let sums = fields.map { "\(sign)*SUM(\($0))" }.joined(separator: ",")
        let update = fields.map { "\($0)=usage_rollups.\($0)+excluded.\($0)" }.joined(separator: ",")
        try execute("""
            INSERT INTO usage_rollups SELECT source,bucket,model,project,\(sums) FROM usage_contributions
            WHERE (source,id) IN (SELECT source,id FROM usage_dirty_events) GROUP BY source,bucket,model,project
            ON CONFLICT(source,bucket,model,project) DO UPDATE SET \(update)
            """)
    }

    func scalar(_ sql: String, _ arguments: [String] = []) throws -> Int64 {
        let statement = try prepare(sql, arguments)
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else { throw UsageReadError.storage }
        return sqlite3_column_int64(statement, 0)
    }

    func states<T: Decodable>(_ type: T.Type, sql: String, arguments: [String] = []) throws -> [T] {
        let statement = try prepare(sql, arguments)
        defer { sqlite3_finalize(statement) }
        var values: [T] = []
        while true {
            try Task.checkCancellation()
            let code = sqlite3_step(statement)
            if code == SQLITE_DONE { break }
            guard code == SQLITE_ROW else { throw UsageReadError.storage }
            values.append(try JSONDecoder().decode(type, from: Data(text(statement, 0).utf8)))
        }
        return values
    }
}
