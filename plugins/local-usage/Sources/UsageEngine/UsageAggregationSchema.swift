import Foundation

extension UsageDatabase {
    func createAggregationSchema() throws {
        try execute("CREATE TABLE usage_control(id INTEGER PRIMARY KEY,suppress INTEGER NOT NULL,revision INTEGER NOT NULL)")
        try execute("INSERT INTO usage_control VALUES(1,0,0)")
        try execute("CREATE TABLE usage_retention(source TEXT PRIMARY KEY,sealed_before REAL NOT NULL)")
        try execute("CREATE TABLE usage_provenance(source TEXT NOT NULL,cursor TEXT NOT NULL,last_ts REAL NOT NULL,PRIMARY KEY(source,cursor))")
        try execute("CREATE TABLE usage_archived_ids(source TEXT NOT NULL,id TEXT NOT NULL,ts REAL NOT NULL,PRIMARY KEY(source,id)) WITHOUT ROWID")
        try execute("CREATE INDEX usage_archived_ids_time ON usage_archived_ids(ts)")
        try execute("CREATE TABLE usage_archived_activity_ids(id TEXT PRIMARY KEY,source TEXT NOT NULL,ts REAL NOT NULL) WITHOUT ROWID")
        try execute("CREATE INDEX usage_archived_activity_ids_time ON usage_archived_activity_ids(ts)")
        try execute("CREATE TABLE usage_cursor_status(id TEXT PRIMARY KEY,source TEXT NOT NULL,last_seen REAL NOT NULL,complete INTEGER NOT NULL)")
        try execute("CREATE TABLE usage_dirty_events(source TEXT NOT NULL,id TEXT NOT NULL,PRIMARY KEY(source,id))")
        try execute("CREATE TABLE usage_dirty_activity(source TEXT NOT NULL,session TEXT NOT NULL,bucket REAL NOT NULL,PRIMARY KEY(source,session,bucket))")
        let metrics = "input INTEGER NOT NULL,output INTEGER NOT NULL,cache_read INTEGER NOT NULL,cache_write INTEGER NOT NULL,reasoning INTEGER NOT NULL,known INTEGER NOT NULL,n INTEGER NOT NULL"
        try execute("CREATE TABLE usage_rollups(source TEXT NOT NULL,bucket REAL NOT NULL,model TEXT NOT NULL,project TEXT NOT NULL,\(metrics),PRIMARY KEY(source,bucket,model,project))")
        try execute("CREATE INDEX usage_rollups_time ON usage_rollups(bucket)")
        try execute("CREATE TABLE usage_contributions(source TEXT NOT NULL,id TEXT NOT NULL,bucket REAL NOT NULL,model TEXT NOT NULL,project TEXT NOT NULL,\(metrics),PRIMARY KEY(source,id))")
        try execute("CREATE INDEX usage_contributions_time ON usage_contributions(bucket)")
        try execute("CREATE TABLE usage_activity_rollups(source TEXT NOT NULL,session TEXT NOT NULL,bucket REAL NOT NULL,state TEXT NOT NULL,PRIMARY KEY(source,session,bucket))")
        try execute("CREATE INDEX usage_activity_rollups_time ON usage_activity_rollups(bucket)")
        try execute("ALTER TABLE usage_activity ADD COLUMN source TEXT NOT NULL DEFAULT ''")
        try execute("ALTER TABLE usage_activity ADD COLUMN session TEXT NOT NULL DEFAULT ''")
        try execute("UPDATE usage_activity SET source=json_extract(state,'$.source'),session=json_extract(state,'$.session')")
        try execute("CREATE INDEX usage_activity_session_time ON usage_activity(source,session,ts)")
        try execute("CREATE INDEX usage_membership_cursor ON usage_membership(cursor)")
        try execute("CREATE INDEX usage_credits_time ON usage_credits(ts)")
        try execute("""
            CREATE VIEW usage_selected_events AS
            SELECT e.*,COALESCE(a.project,'') AS project FROM usage_events e
            LEFT JOIN usage_annotations a ON e.source=a.source AND e.id=a.id
            WHERE NOT EXISTS(SELECT 1 FROM usage_membership m JOIN usage_file_selection f ON f.cursor=m.cursor
                             WHERE m.source=e.source AND m.event=e.id AND f.included=0)
               OR EXISTS(SELECT 1 FROM usage_membership m LEFT JOIN usage_file_selection f ON f.cursor=m.cursor
                         WHERE m.source=e.source AND m.event=e.id AND (f.included IS NULL OR f.included=1))
            """)
        try execute("""
            CREATE VIEW usage_selected_activity AS SELECT a.* FROM usage_activity a
            WHERE NOT EXISTS(SELECT 1 FROM usage_activity_membership m JOIN usage_file_selection f ON f.cursor=m.cursor
                             WHERE m.event=a.id AND f.included=0)
               OR EXISTS(SELECT 1 FROM usage_activity_membership m LEFT JOIN usage_file_selection f ON f.cursor=m.cursor
                         WHERE m.event=a.id AND (f.included IS NULL OR f.included=1))
            """)
        for table in ["usage_events", "usage_annotations", "usage_membership"] {
            let field = table == "usage_membership" ? "event" : "id"
            try dirtyTriggers(table: table) { row in
                "INSERT INTO usage_dirty_events VALUES(\(row).source,\(row).\(field)) ON CONFLICT DO NOTHING;"
            }
        }
        try dirtyTriggers(table: "usage_activity") { row in
            "INSERT INTO usage_dirty_activity VALUES(\(row).source,\(row).session,CAST(\(row).ts/900 AS INTEGER)*900) ON CONFLICT DO NOTHING;"
        }
        try dirtyTriggers(table: "usage_activity_membership") { row in
            "INSERT INTO usage_dirty_activity SELECT source,session,CAST(ts/900 AS INTEGER)*900 FROM usage_activity WHERE id=\(row).event ON CONFLICT DO NOTHING;"
        }
        try dirtyTriggers(table: "usage_file_selection") { row in
            """
            INSERT INTO usage_dirty_events SELECT source,event FROM usage_membership WHERE cursor=\(row).cursor ON CONFLICT DO NOTHING;
            INSERT INTO usage_dirty_activity SELECT a.source,a.session,CAST(a.ts/900 AS INTEGER)*900
              FROM usage_activity a JOIN usage_activity_membership m ON m.event=a.id WHERE m.cursor=\(row).cursor ON CONFLICT DO NOTHING;
            """
        }
    }

    private func dirtyTriggers(table: String, body: (String) -> String) throws {
        for operation in ["INSERT", "UPDATE", "DELETE"] {
            let rows = operation == "UPDATE" ? ["old", "new"] : [operation == "DELETE" ? "old" : "new"]
            try execute("""
                CREATE TRIGGER \(table)_aggregate_\(operation) AFTER \(operation) ON \(table)
                WHEN (SELECT suppress FROM usage_control WHERE id=1)=0
                BEGIN \(rows.map(body).joined(separator: "\n")) END
                """)
        }
    }
}
