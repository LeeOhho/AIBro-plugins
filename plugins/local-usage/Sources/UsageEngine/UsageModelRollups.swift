import Foundation

extension UsageDatabase {
    /// A derived projection, compatible with V2 rollback. SQLite triggers keep it
    /// correct even when an older app seals history or replaces project rollups.
    func ensureModelRollups() throws {
        guard try scalar("SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name='usage_model_rollups'") == 0 else { return }
        try execute("BEGIN IMMEDIATE")
        do {
            if try scalar("SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name='usage_model_rollups'") == 0 {
                let fields = ["input", "output", "cache_read", "cache_write", "reasoning", "known", "n"]
                try execute("CREATE TABLE usage_model_rollups(source TEXT NOT NULL,bucket REAL NOT NULL,model TEXT NOT NULL,\(fields.map { "\($0) INTEGER NOT NULL" }.joined(separator: ",")),PRIMARY KEY(source,bucket,model)) WITHOUT ROWID")
                try execute("CREATE INDEX usage_model_rollups_time ON usage_model_rollups(bucket)")
                try execute("INSERT INTO usage_model_rollups SELECT source,bucket,model,\(fields.map { "SUM(\($0))" }.joined(separator: ",")) FROM usage_rollups GROUP BY source,bucket,model")
                func contribution(_ row: String, sign: Int) -> String {
                    let values = fields.map { "\(sign)*\(row).\($0)" }.joined(separator: ",")
                    let updates = fields.map { "\($0)=usage_model_rollups.\($0)+excluded.\($0)" }.joined(separator: ",")
                    return """
                        INSERT INTO usage_model_rollups VALUES(\(row).source,\(row).bucket,\(row).model,\(values))
                        ON CONFLICT(source,bucket,model) DO UPDATE SET \(updates);
                        DELETE FROM usage_model_rollups WHERE source=\(row).source AND bucket=\(row).bucket AND model=\(row).model AND n=0;
                        """
                }
                for operation in ["INSERT", "UPDATE", "DELETE"] {
                    let subtract = operation == "INSERT" ? "" : contribution("old", sign: -1)
                    let add = operation == "DELETE" ? "" : contribution("new", sign: 1)
                    try execute("CREATE TRIGGER usage_rollups_model_\(operation) AFTER \(operation) ON usage_rollups BEGIN \(subtract) \(add) END")
                }
            }
            try execute("COMMIT")
        } catch { try? execute("ROLLBACK"); throw error }
    }
}
