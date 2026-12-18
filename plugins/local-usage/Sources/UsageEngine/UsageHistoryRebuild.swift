import AIBroDomain
import Foundation
import SQLite3

func usageCursorID(_ file: URL, source: UsageSource) -> String {
    if source == .antigravity { return usageHash("antigravity|" + file.path) }
    let prefix: String
    switch file.pathExtension {
    case "db", "sqlite": prefix = "ledger-v2|"
    case "json": prefix = "document-v2|"
    case "zstd": prefix = "compressed-v3|"
    default: prefix = "logs-v2|"
    }
    return usageHash(prefix + source.rawValue + file.path)
}

extension UsageMonitor {
    func startHistoryRebuild(_ statuses: [UsageSourceStatus]) async throws {
        let sources = statuses.filter(\.enabled).map(\.source)
        guard !sources.isEmpty else { return }
        let rebuild = try UsageMonitor(rebuilding:historyRebuildURL,toolHome:home,environment:environment,configurationKey:configurationKey)
        try await rebuild.prepareHistoryRebuild(statuses:statuses,
            roots:database.read([UsageStoredRoot].self,table:"usage_settings",id:"roots") ?? [])
        try database.save(sources,table:"usage_settings",id:"history-rebuild-sources")
        historySources = sources
        historyRebuild = rebuild
    }

    // The old WorkBuddy decoder also undercounted some *accepted* events. Sealed
    // IDs cannot be patched by a cursor replay. Reuse the verified, atomic rebuild
    // for this source only, leaving other cursors and disabled roots untouched.
    private static let workBuddyMigration = "workbuddy-totals-v2"
    func reconcileWorkBuddyHistoryIfNeeded() async throws {
        guard try database.read(Bool.self,table:"usage_settings",id:Self.workBuddyMigration) != true else { return }
        if try database.scalar("SELECT EXISTS(SELECT 1 FROM usage_archived_ids WHERE source=?)",[UsageSource.workbuddy.rawValue]) == 0 {
            try database.save(true,table:"usage_settings",id:Self.workBuddyMigration)
            return
        }
        var statuses = try database.statusSnapshot().sources
        guard statuses.contains(where: { $0.source == .workbuddy && $0.enabled }) else { return }
        for i in statuses.indices where statuses[i].source != .workbuddy { statuses[i].enabled = false }
        try await startHistoryRebuild(statuses)
    }

    func prepareHistoryRebuild(statuses: [UsageSourceStatus], roots: [UsageStoredRoot]) throws {
        for var status in statuses {
            status.lastCheckedAt = nil; status.pending = status.enabled; status.historyNotice = nil
            try database.save(status, table: "usage_config", id: status.source.rawValue)
        }
        try database.save(roots, table: "usage_settings", id: "roots")
    }

    func cancelHistoryRebuild() throws {
        try database.cancelHistoryRebuild(sources: historySources, notice: "历史核对已停止，保留原汇总")
        historyRebuild = nil; historySources = []
    }

    func advanceHistoryRebuild() async throws {
        guard let historyRebuild else { return }
        try Task.checkCancellation()
        let result = try await historyRebuild.collect(scheduled: true)
        for source in historySources {
            guard let rebuilt = result.sources.first(where: { $0.source == source }) else { continue }
            var status = try database.read(UsageSourceStatus.self, table: "usage_config", id: source.rawValue) ?? UsageSourceStatus(source: source)
            if rebuilt.pending == true {
                status.rebuildingHistory = true; status.historyNotice = "正在独立核对封存历史；当前汇总继续可用"
            } else {
                let replaced = try rebuilt.incomplete != true && database.replaceArchivedHistory(from: historyRebuildURL, source: source)
                status.historyNotice = replaced ? "封存历史已完整核对" : "部分历史源记录缺失或不完整，保留原汇总"
                status.rebuildingHistory = false
                if source == .workbuddy {
                    // A partial replay retains the prior totals. Do not repeatedly rescan missing files.
                    try database.save(true,table:"usage_settings",id:Self.workBuddyMigration)
                }
                historySources.removeAll { $0 == source }
                try await historyRebuild.disableRebuiltSource(source)
            }
            try database.save(status, table: "usage_config", id: source.rawValue)
        }
        try database.save(historySources, table: "usage_settings", id: "history-rebuild-sources")
        if historySources.isEmpty { try cancelHistoryRebuild() }
    }

    private var historyRebuildURL: URL { database.url.appendingPathExtension("rebuild") }

    private func disableRebuiltSource(_ source: UsageSource) throws {
        var status = try database.read(UsageSourceStatus.self, table: "usage_config", id: source.rawValue) ?? UsageSourceStatus(source: source)
        status.enabled = false; status.pending = false
        try database.save(status, table: "usage_config", id: source.rawValue)
    }
}

extension UsageDatabase {
    func cancelHistoryRebuild(sources: [UsageSource], notice: String) throws {
        try execute("BEGIN IMMEDIATE")
        do {
            for source in sources {
                if var status = try read(UsageSourceStatus.self, table: "usage_config", id: source.rawValue) {
                    status.rebuildingHistory = false
                    status.historyNotice = notice
                    try save(status, table: "usage_config", id: source.rawValue)
                }
            }
            try save([UsageSource](), table: "usage_settings", id: "history-rebuild-sources")
            try execute("COMMIT")
        } catch { try? execute("ROLLBACK"); throw error }
    }

    func replaceArchivedHistory(from stage: URL, source: UsageSource) throws -> Bool {
        try Self.checkPath(stage)
        try execute("ATTACH DATABASE ? AS rebuilt", [stage.absoluteString + "?mode=ro"])
        defer { try? execute("DETACH DATABASE rebuilt") }
        // Recheck all archived token history, even when the original file is now
        // missing or has been truncated. Activity rows retain their own shorter horizon.
        let horizon = 0.0, cutoff = try acceptedStart(source)
        let missing = try scalar("""
            SELECT COUNT(*) FROM usage_provenance p WHERE p.source=? AND p.last_ts>=?
            AND NOT EXISTS(SELECT 1 FROM rebuilt.usage_cursor_status c WHERE c.id=p.cursor AND c.source=p.source AND c.complete=1)
            """, [source.rawValue, String(horizon)])
        let evidence = try scalar("SELECT COUNT(*) FROM usage_provenance WHERE source=? AND last_ts>=?", [source.rawValue, String(horizon)])
        guard missing == 0, evidence > 0, try scalar("""
            SELECT EXISTS(SELECT 1 FROM main.usage_archived_ids a WHERE a.source=?
              AND NOT EXISTS(SELECT 1 FROM rebuilt.usage_events e WHERE e.source=a.source AND e.id=a.id))
            """, [source.rawValue]) == 0 else { return false }
        try execute("BEGIN")
        do {
            let movedBack = """
                SELECT e.source,e.id FROM rebuilt.usage_events e JOIN main.usage_events old
                ON old.source=e.source AND old.id=e.id WHERE e.source=? AND e.ts>=? AND e.ts<?
                """
            let range = [source.rawValue, String(horizon), String(cutoff)]
            try execute("DELETE FROM main.usage_annotations WHERE (source,id) IN (\(movedBack))", range)
            try execute("DELETE FROM main.usage_membership WHERE (source,event) IN (\(movedBack))", range)
            try execute("DELETE FROM main.usage_events WHERE (source,id) IN (\(movedBack))", range)
            let activitiesMovedBack = "SELECT id FROM rebuilt.usage_activity WHERE source=? AND ts>=? AND ts<?"
            try execute("DELETE FROM main.usage_activity_membership WHERE event IN (\(activitiesMovedBack))", range)
            try execute("DELETE FROM main.usage_activity WHERE id IN (\(activitiesMovedBack))", range)
            // A verified timestamp repair can move a previously sealed ID into the recent window.
            // Restore only these known IDs; ordinary recent collection retains its own latest facts.
            try execute("""
                INSERT OR REPLACE INTO main.usage_events SELECT e.* FROM rebuilt.usage_events e
                JOIN main.usage_archived_ids a ON a.source=e.source AND a.id=e.id WHERE e.source=? AND e.ts>=?
                """, [source.rawValue, String(cutoff)])
            try execute("""
                INSERT OR REPLACE INTO main.usage_annotations SELECT a.* FROM rebuilt.usage_annotations a
                JOIN rebuilt.usage_events e ON e.source=a.source AND e.id=a.id
                JOIN main.usage_archived_ids old ON old.source=e.source AND old.id=e.id WHERE e.source=? AND e.ts>=?
                """, [source.rawValue, String(cutoff)])
            try execute("""
                INSERT OR REPLACE INTO main.usage_membership SELECT m.* FROM rebuilt.usage_membership m
                JOIN rebuilt.usage_events e ON e.source=m.source AND e.id=m.event
                JOIN main.usage_archived_ids old ON old.source=e.source AND old.id=e.id WHERE e.source=? AND e.ts>=?
                """, [source.rawValue, String(cutoff)])
            try execute("""
                INSERT OR REPLACE INTO main.usage_activity SELECT a.* FROM rebuilt.usage_activity a
                JOIN main.usage_archived_activity_ids old ON old.id=a.id WHERE a.source=? AND a.ts>=?
                """, [source.rawValue, String(cutoff)])
            try execute("""
                INSERT OR REPLACE INTO main.usage_activity_membership SELECT m.* FROM rebuilt.usage_activity_membership m
                JOIN rebuilt.usage_activity a ON a.id=m.event JOIN main.usage_archived_activity_ids old ON old.id=a.id
                WHERE a.source=? AND a.ts>=?
                """, [source.rawValue, String(cutoff)])
            try flushAggregates()
            for table in ["usage_rollups", "usage_activity_rollups"] {
                try execute("DELETE FROM main.\(table) WHERE source=? AND bucket<?", [source.rawValue, String(cutoff)])
                try execute("INSERT INTO main.\(table) SELECT * FROM rebuilt.\(table) WHERE source=? AND bucket>=? AND bucket<?",
                            [source.rawValue, String(horizon), String(cutoff)])
            }
            try execute("DELETE FROM main.usage_token_archive WHERE source=?", [source.rawValue])
            try archiveTokens(source: source, before: Self.historyStart(clock()))
            try execute("DELETE FROM main.usage_archived_ids WHERE source=?", [source.rawValue])
            try execute("INSERT INTO main.usage_archived_ids SELECT source,id,ts FROM rebuilt.usage_events WHERE source=? AND ts>=? AND ts<?",
                        [source.rawValue, String(horizon), String(cutoff)])
            try execute("DELETE FROM main.usage_archived_activity_ids WHERE source=?", [source.rawValue])
            try execute("INSERT INTO main.usage_archived_activity_ids SELECT id,source,ts FROM rebuilt.usage_activity WHERE source=? AND ts>=? AND ts<?",
                        [source.rawValue, String(horizon), String(cutoff)])
            try execute("DELETE FROM main.usage_provenance WHERE source=?", [source.rawValue])
            try execute("""
                INSERT INTO main.usage_provenance SELECT e.source,m.cursor,MAX(e.ts)
                FROM rebuilt.usage_events e JOIN rebuilt.usage_membership m ON m.source=e.source AND m.event=e.id
                WHERE e.source=? AND e.ts>=? AND e.ts<? GROUP BY e.source,m.cursor
                """, [source.rawValue, String(horizon), String(cutoff)])
            try execute("""
                INSERT INTO main.usage_provenance SELECT a.source,m.cursor,MAX(a.ts)
                FROM rebuilt.usage_activity a JOIN rebuilt.usage_activity_membership m ON m.event=a.id
                WHERE a.source=? AND a.ts>=? AND a.ts<? GROUP BY a.source,m.cursor
                ON CONFLICT(source,cursor) DO UPDATE SET last_ts=MAX(last_ts,excluded.last_ts)
                """, [source.rawValue, String(horizon), String(cutoff)])
            try execute("UPDATE main.usage_control SET revision=revision+1 WHERE id=1")
            try execute("COMMIT")
        } catch { try? execute("ROLLBACK"); throw error }
        return true
    }
}
