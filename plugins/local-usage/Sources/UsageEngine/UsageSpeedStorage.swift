import AIBroDomain
import Foundation
import SQLite3

extension UsageDatabase {
    /// 速度行是独立小表计量，不外泄到用量汇总；首次打开时创建明细表、时间索引与封存 rollup。
    func ensureSpeedSchema() throws {
        let hasDetail = try scalar("SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name='usage_speed'") > 0
        let hasRollup = try scalar("SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name='usage_speed_rollups'") > 0
        let hasIndex = try scalar("SELECT COUNT(*) FROM sqlite_master WHERE type='index' AND name='usage_speed_time'") > 0
        let hasOwners = try scalar("SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name='usage_speed_membership'") > 0
        guard !(hasDetail && hasRollup && hasIndex && hasOwners) else { return }
        try execute("BEGIN IMMEDIATE")
        do {
            if !hasDetail {
                try execute("CREATE TABLE usage_speed(source TEXT NOT NULL,id TEXT NOT NULL,ts REAL NOT NULL,state TEXT NOT NULL,PRIMARY KEY(source,id)) WITHOUT ROWID")
            }
            if !hasIndex {
                try execute("CREATE INDEX IF NOT EXISTS usage_speed_time ON usage_speed(ts)")
            }
            if !hasRollup, try scalar("SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name='usage_speed_rollups'") == 0 {
                try execute("""
                    CREATE TABLE usage_speed_rollups(
                      source TEXT NOT NULL, day TEXT NOT NULL, model TEXT NOT NULL,
                      output INTEGER NOT NULL, decode INTEGER NOT NULL,
                      ttft_sum INTEGER NOT NULL, ttft_count INTEGER NOT NULL, samples INTEGER NOT NULL,
                      PRIMARY KEY(source,day,model)) WITHOUT ROWID
                    """)
            }
            // Existing rows have no proven owner until a verified reread. Never guess their origin.
            try execute("""
                CREATE TABLE IF NOT EXISTS usage_speed_membership(
                    cursor TEXT NOT NULL, source TEXT NOT NULL, sample TEXT NOT NULL, generation TEXT NOT NULL,
                    PRIMARY KEY(cursor, source, sample)) WITHOUT ROWID
                """)
            try execute("CREATE INDEX IF NOT EXISTS usage_speed_owner ON usage_speed_membership(source,sample)")
            try execute("""
                CREATE TRIGGER IF NOT EXISTS usage_speed_cleanup AFTER DELETE ON usage_speed BEGIN
                    DELETE FROM usage_speed_membership WHERE source=OLD.source AND sample=OLD.id;
                END
                """)
            try execute("COMMIT")
        } catch { try? execute("ROLLBACK"); throw error }
    }

    /// 明细行封存折叠：逐行解析 JSON 状态，按（本机日, 模型）累加进 rollup 后删除。
    /// 写入侧对 acceptedStart 有闸门，封存之后同一行不会复活重演；损坏行保留为不完整，不丢弃。
    func sealSpeedRows(source: UsageSource, cutoff: Double) throws {
        struct Bucket { var output: Int64 = 0; var decode: Int64 = 0; var ttft: Int64 = 0; var ttftCount: Int64 = 0; var samples: Int64 = 0 }
        let statement = try prepare("SELECT id,state FROM usage_speed WHERE source=? AND ts<?", [source.rawValue, String(cutoff)])
        defer { sqlite3_finalize(statement) }
        var buckets: [String: (model: String, day: String, values: Bucket)] = [:]
        var deletable: [String] = []
        var damaged = false
        while sqlite3_step(statement) == SQLITE_ROW {
            let id = text(statement, 0), blob = text(statement, 1)
            guard let row = try? JSONDecoder().decode(UsageSpeedRow.self, from: Data(blob.utf8)) else { damaged = true; continue }
            let day = Self.speedDayKey(row.date)
            let key = day + "|" + row.model
            var values = buckets[key]?.values ?? Bucket()
            values.output += row.outputTokens; values.decode += row.decodeMilliseconds
            values.ttft += row.firstTokenMilliseconds ?? 0
            values.ttftCount += row.firstTokenMilliseconds == nil ? 0 : 1
            values.samples += 1
            buckets[key] = (model: row.model, day: day, values: values)
            deletable.append(id)
        }
        for entry in buckets.values where entry.values.samples > 0 {
            try execute("""
                INSERT INTO usage_speed_rollups VALUES(?,?,?,?,?,?,?,?)
                ON CONFLICT(source,day,model) DO UPDATE SET
                  output=output+excluded.output, decode=decode+excluded.decode,
                  ttft_sum=ttft_sum+excluded.ttft_sum, ttft_count=ttft_count+excluded.ttft_count,
                  samples=samples+excluded.samples
                """, [source.rawValue, entry.day, entry.model, String(entry.values.output), String(entry.values.decode),
                      String(entry.values.ttft), String(entry.values.ttftCount), String(entry.values.samples)])
        }
        let deleteStmt = try prepare("DELETE FROM usage_speed WHERE source=? AND id=?")
        defer { sqlite3_finalize(deleteStmt) }
        for id in deletable {
            sqlite3_reset(deleteStmt)
            sqlite3_clear_bindings(deleteStmt)
            bindText(deleteStmt, 1, source.rawValue)
            bindText(deleteStmt, 2, id)
            guard sqlite3_step(deleteStmt) == SQLITE_DONE else { throw UsageReadError.storage }
        }
        if damaged { rejectedFutureDates = true }
    }

    /// 与用量日桶一致的本机日键（如 2026-10-12）。
    static func speedDayKey(_ date: Date) -> String {
        let components = Calendar.current.dateComponents([.year, .month, .day], from: date)
        let y = components.year ?? 1970, m = components.month ?? 1, d = components.day ?? 1
        return String(format: "%04d-%02d-%02d", y, m, d)
    }

    /// 窗口速度汇总：明细 + 封存 rollup 合并，按“来源+模型”导出 token 加权结果。
    func speedReport(source: UsageSource?, start: Date) throws -> [UsageSpeedSummary] {
        var groups: [String: UsageSpeedSummary] = [:]
        func merge(source sourceName: String, model: String, output: Int64, decode: Int64, ttft: Int64, ttftCount: Int64, samples: Int64) {
            let key = sourceName + "||" + model
            var summary = groups[key] ?? UsageSpeedSummary(source: sourceName, model: model)
            summary.outputTokens += output; summary.decodeMilliseconds += decode
            summary.firstTokenMillisecondsSum += ttft
            summary.firstTokenMillisecondsCount += ttftCount
            summary.samples += samples
            groups[key] = summary
        }
        let detailArgs: [String] = source.map { [$0.rawValue, String(start.timeIntervalSince1970)] } ?? [String(start.timeIntervalSince1970)]
        let detailWhere = source == nil ? "ts>=?" : "source=? AND ts>=?"
        let detail = try prepare("""
            SELECT source,json_extract(state,'$.model'),json_extract(state,'$.outputTokens'),
                   json_extract(state,'$.decodeMilliseconds'),
                   CASE WHEN json_extract(state,'$.firstTokenMilliseconds') IS NULL THEN 0 ELSE json_extract(state,'$.firstTokenMilliseconds') END,
                   CASE WHEN json_extract(state,'$.firstTokenMilliseconds') IS NULL THEN 0 ELSE 1 END
            FROM usage_speed WHERE \(detailWhere)
            """, detailArgs)
        defer { sqlite3_finalize(detail) }
        while sqlite3_step(detail) == SQLITE_ROW {
            merge(source: text(detail, 0), model: text(detail, 1),
                  output: sqlite3_column_int64(detail, 2), decode: sqlite3_column_int64(detail, 3),
                  ttft: sqlite3_column_int64(detail, 4), ttftCount: sqlite3_column_int64(detail, 5), samples: 1)
        }
        // 封存 rollup 以“本机日”为键：只并入窗口起点当天及之后的封存内容（全天口径，见合同）。
        let startDay = Self.speedDayKey(start)
        let rollupArgs: [String] = source.map { [$0.rawValue, startDay] } ?? [startDay]
        let rollupWhere = source == nil ? "day>=?" : "source=? AND day>=?"
        let rollup = try prepare("""
            SELECT source,model,output,decode,ttft_sum,ttft_count,samples
            FROM usage_speed_rollups WHERE \(rollupWhere)
            """, rollupArgs)
        defer { sqlite3_finalize(rollup) }
        while sqlite3_step(rollup) == SQLITE_ROW {
            merge(source: text(rollup, 0), model: text(rollup, 1),
                  output: sqlite3_column_int64(rollup, 2), decode: sqlite3_column_int64(rollup, 3),
                  ttft: sqlite3_column_int64(rollup, 4), ttftCount: sqlite3_column_int64(rollup, 5),
                  samples: sqlite3_column_int64(rollup, 6))
        }
        return groups.values.sorted { lhs, rhs in
            lhs.source == rhs.source ? lhs.model < rhs.model : lhs.source < rhs.source
        }
    }

    /// 最近一条速度样本：只在明细（14 天在线窗口）内查找，访问不读正文。
    func latestSpeedRow(source: UsageSource?) throws -> UsageSpeedRow? {
        let sql = "SELECT state FROM usage_speed\(source == nil ? "" : " WHERE source=?") ORDER BY ts DESC LIMIT 1"
        let statement = try prepare(sql, source.map { [$0.rawValue] } ?? [])
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else { return nil }
        return try? JSONDecoder().decode(UsageSpeedRow.self, from: Data(text(statement, 0).utf8))
    }
}
