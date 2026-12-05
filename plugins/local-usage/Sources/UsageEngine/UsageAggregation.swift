import AIBroDomain
import Foundation
import SQLite3

extension UsageDatabase {
    /// Update only changed contributions, subtracting the last accepted version before adding the
    /// selected replacement. Counts make unknown reasoning and removal of empty groups reversible.
    func flushAggregates() throws {
        let changes = try scalar("SELECT (SELECT COUNT(*) FROM usage_dirty_events)+(SELECT COUNT(*) FROM usage_dirty_activity)")
        guard changes > 0 else { return }
        let dirtyEvents = try scalar("SELECT COUNT(*) FROM usage_dirty_events")
        if dirtyEvents > 0 {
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
            try execute("DELETE FROM usage_dirty_events")
        }

        let dirty = try prepare("SELECT source,session,bucket FROM usage_dirty_activity")
        defer { sqlite3_finalize(dirty) }
        var deleteActivityRollup: OpaquePointer?
        var selectActivityRows: OpaquePointer?
        var insertActivityRollup: OpaquePointer?
        defer {
            if let s = deleteActivityRollup { sqlite3_finalize(s) }
            if let s = selectActivityRows { sqlite3_finalize(s) }
            if let s = insertActivityRollup { sqlite3_finalize(s) }
        }
        var hadDirtyActivity = false
        while true {
            let code = sqlite3_step(dirty)
            if code == SQLITE_DONE { break }
            guard code == SQLITE_ROW else { throw UsageReadError.storage }
            try Task.checkCancellation()
            hadDirtyActivity = true
            let source = text(dirty, 0), session = text(dirty, 1), bucket = sqlite3_column_double(dirty, 2)

            if deleteActivityRollup == nil {
                deleteActivityRollup = try prepare("DELETE FROM usage_activity_rollups WHERE source=? AND session=? AND bucket=?")
                selectActivityRows = try prepare("SELECT state FROM usage_selected_activity WHERE source=? AND session=? AND ts>=? AND ts<? ORDER BY ts,id")
                insertActivityRollup = try prepare("INSERT INTO usage_activity_rollups VALUES(?,?,?,?)")
            }

            sqlite3_reset(deleteActivityRollup!)
            sqlite3_clear_bindings(deleteActivityRollup!)
            bindText(deleteActivityRollup!, 1, source)
            bindText(deleteActivityRollup!, 2, session)
            bindDouble(deleteActivityRollup!, 3, bucket)
            try stepDone(deleteActivityRollup!, operation: "DELETE usage_activity_rollups")

            sqlite3_reset(selectActivityRows!)
            sqlite3_clear_bindings(selectActivityRows!)
            bindText(selectActivityRows!, 1, source)
            bindText(selectActivityRows!, 2, session)
            bindDouble(selectActivityRows!, 3, bucket)
            bindDouble(selectActivityRows!, 4, bucket + 900)
            var segment: UsageActivitySegment?
            while true {
                let rowCode = sqlite3_step(selectActivityRows!)
                if rowCode == SQLITE_DONE { break }
                guard rowCode == SQLITE_ROW else { throw UsageReadError.storage }
                let event = try jsonDecoder.decode(UsageActivity.self, from: Data(text(selectActivityRows!, 0).utf8))
                segment = segment.map { $0.appending(UsageActivitySegment(event)) } ?? UsageActivitySegment(event)
            }
            if let segment {
                let encoded = String(decoding: try jsonEncoder.encode(segment), as: UTF8.self)
                sqlite3_reset(insertActivityRollup!)
                sqlite3_clear_bindings(insertActivityRollup!)
                bindText(insertActivityRollup!, 1, source)
                bindText(insertActivityRollup!, 2, session)
                bindDouble(insertActivityRollup!, 3, bucket)
                bindText(insertActivityRollup!, 4, encoded)
                try stepDone(insertActivityRollup!, operation: "INSERT usage_activity_rollups")
            }
        }
        if hadDirtyActivity {
            try execute("DELETE FROM usage_dirty_activity")
        }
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
            values.append(try jsonDecoder.decode(type, from: Data(text(statement, 0).utf8)))
        }
        return values
    }
}
