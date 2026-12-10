import AIBroDomain
import Foundation
import SQLite3

public struct UsageQueryMetrics: Sendable, Equatable {
    public var aggregateReads = 0
    public var cacheHits = 0
    public var tokenRows = 0
    public var activityRows = 0
    public var fullScanSteps = 0
    public var sqlSteps = 0
}

struct UsageQueryCacheEntry {
    var revision: Int64
    var bucket: Double
    var snapshot: UsageSnapshot
}

extension UsageDatabase {
    func statusSnapshot(now date: Date? = nil) throws -> UsageSnapshot {
        var result = UsageSnapshot()
        result.dataRevision = try scalar("SELECT revision FROM usage_control WHERE id=1")
        let now = (date ?? clock()).timeIntervalSince1970
        result.dataTimeBucket = Int64(now / 900)
        let next = try prepare("SELECT MIN(t) FROM (SELECT MIN(ts) AS t FROM usage_events WHERE ts>? UNION ALL SELECT MIN(ts) FROM usage_activity WHERE ts>? UNION ALL SELECT MIN(ts) FROM usage_credits WHERE ts>?)", Array(repeating: String(now), count: 3))
        defer { sqlite3_finalize(next) }
        guard sqlite3_step(next) == SQLITE_ROW else { throw UsageReadError.storage }
        if sqlite3_column_type(next, 0) != SQLITE_NULL { result.nextDataChangeAt = Date(timeIntervalSince1970: sqlite3_column_double(next, 0)) }
        // Single batched read replaces 30 separate per-source point queries.
        var configBySource: [String: UsageSourceStatus] = [:]
        let cfgStmt = try prepare("SELECT source, state FROM usage_config")
        defer { sqlite3_finalize(cfgStmt) }
        while sqlite3_step(cfgStmt) == SQLITE_ROW {
            let srcKey = text(cfgStmt, 0)
            let rawState = text(cfgStmt, 1)
            if let decoded = try? jsonDecoder.decode(UsageSourceStatus.self, from: Data(rawState.utf8)) {
                configBySource[srcKey] = decoded
            }
        }
        result.sources = UsageSource.allCases.map {
            configBySource[$0.rawValue] ?? UsageSourceStatus(source: $0)
        }
        return result
    }

    func aggregateSnapshot(now: Date, query: UsageReadQuery? = nil) throws -> UsageSnapshot {
        let interval = InfrastructurePerformance.begin("UsageQuery")
        defer { InfrastructurePerformance.end("UsageQuery", interval) }
        var result = try statusSnapshot(now: now)
        let revision = result.dataRevision ?? 0
        let current = UsageActivitySegment.bucket(now).timeIntervalSince1970
        let start = max(Self.historyStart(now), query?.start.timeIntervalSince1970 ?? -.greatestFiniteMagnitude)
        let end = min(query?.end.timeIntervalSince1970 ?? .greatestFiniteMagnitude, now.timeIntervalSince1970 + 0.001)
        guard start < end else { return result }
        let upper = min(current, floor((end - 0.001) / 900) * 900)
        let sourceClause = query?.source == nil ? "" : " AND source=?"
        let sourceArgs = query?.source.map { [$0.rawValue] } ?? []
        // Future records within the open bucket become visible as time advances even
        // without new ingestion. They deliberately bypass the bucket-level cache.
        let future = try upper == current && (scalar("SELECT EXISTS(SELECT 1 FROM usage_events WHERE ts>? AND ts<?)",
            [String(now.timeIntervalSince1970), String(current + 900)])) != 0
        let futureActivity = try upper == current && (scalar("SELECT EXISTS(SELECT 1 FROM usage_activity WHERE ts>? AND ts<?)",
            [String(now.timeIntervalSince1970), String(current + 900)])) != 0
        if let query, !future, !futureActivity, let cached = queryCache[query], cached.revision == revision, cached.bucket == current,
           cached.snapshot.nextDataChangeAt.map({ $0 > now }) ?? true {
            queryMetrics.cacheHits += 1
            let sources = result.sources
            result = cached.snapshot; result.sources = sources
            if query.includeRecentActivity { result.recentTools = try recentTools(now: now) }
            return result
        }
        queryMetrics.aggregateReads += 1
        let projects = query?.projects ?? true
        let dimensions = "source,bucket,model" + (projects ? ",project" : "")
        let project = projects ? "project" : "''"
        let table = projects ? "usage_rollups" : "usage_model_rollups"
        let regular = "SELECT source,bucket,model,\(project),SUM(input),SUM(output),SUM(cache_read),SUM(cache_write),CASE WHEN SUM(known)=SUM(n) THEN SUM(reasoning) ELSE NULL END FROM \(table) WHERE bucket>=? AND bucket\(future ? "<" : "<=")?\(sourceClause) GROUP BY \(dimensions)"
        var sql = regular
        var args = [String(start), String(future ? current : upper)] + sourceArgs
        if future {
            sql += " UNION ALL SELECT source,CAST(ts/900 AS INTEGER)*900,model,\(project),SUM(input),SUM(output),SUM(cache_read),SUM(cache_write),CASE WHEN COUNT(reasoning)=COUNT(*) THEN SUM(reasoning) ELSE NULL END FROM usage_selected_events WHERE ts>=? AND ts<=?\(sourceClause) GROUP BY source,CAST(ts/900 AS INTEGER),model\(projects ? ",project" : "")"
            args += [String(max(start, current)), String(min(now.timeIntervalSince1970, end - 0.001))] + sourceArgs
        }
        let statement = try prepare(sql, args)
        defer {
            queryMetrics.fullScanSteps += Int(sqlite3_stmt_status(statement, SQLITE_STMTSTATUS_FULLSCAN_STEP, 0))
            queryMetrics.sqlSteps += Int(sqlite3_stmt_status(statement, SQLITE_STMTSTATUS_VM_STEP, 0))
            sqlite3_finalize(statement)
        }
        while true {
            try Task.checkCancellation()
            let code = sqlite3_step(statement)
            if code == SQLITE_DONE { break }
            guard code == SQLITE_ROW, let source = UsageSource(rawValue: text(statement, 0)) else { throw UsageReadError.storage }
            let stamp = sqlite3_column_double(statement, 1), model = text(statement, 2), project = text(statement, 3)
            result.records.append(UsageRecord(source: source, eventID: "\(source.rawValue)|\(stamp)|\(model)|\(project)",
                date: Date(timeIntervalSince1970: stamp), model: model,
                tokens: UsageTokens(input: sqlite3_column_int64(statement, 4), output: sqlite3_column_int64(statement, 5),
                    cacheRead: sqlite3_column_int64(statement, 6), cacheWrite: sqlite3_column_int64(statement, 7),
                    reasoning: sqlite3_column_type(statement, 8) == SQLITE_NULL ? nil : sqlite3_column_int64(statement, 8)),
                project: project.isEmpty ? nil : project))
        }
        queryMetrics.tokenRows += result.records.count
        let activity = query?.activity ?? .overview
        if activity != .none {
            let segmentWhere = "bucket>=? AND bucket\(futureActivity ? "<" : "<=")?\(sourceClause)"
            let segmentArgs = [String(start), String(futureActivity ? current : upper)] + sourceArgs
            let eventWhere = "ts>=? AND ts<=?\(sourceClause)"
            let eventArgs = [String(max(start, current)), String(min(now.timeIntervalSince1970, end - 0.001))] + sourceArgs
            var sessions = "SELECT source,session FROM usage_activity_rollups WHERE \(segmentWhere)"
            var sessionArgs = segmentArgs
            if futureActivity { sessions += " UNION SELECT source,session FROM usage_selected_activity WHERE \(eventWhere)"; sessionArgs += eventArgs }
            sessions = "SELECT DISTINCT source,session FROM (\(sessions))"
            var pageClause = "", pageArgs: [String] = []
            if case let .page(page) = activity {
                result.activityTotalSessions = Int(try scalar("SELECT COUNT(*) FROM (\(sessions))", sessionArgs))
                pageClause = " AND (source,session) IN (\(sessions) ORDER BY source,session LIMIT ? OFFSET ?)"
                pageArgs = sessionArgs + [String(UsageReadQuery.activityPageSize), String(max(0, min(page, 1_000_000)) * UsageReadQuery.activityPageSize)]
            }
            result.activitySegments = try states(UsageActivitySegment.self,
                sql: "SELECT state FROM usage_activity_rollups WHERE \(segmentWhere)\(pageClause) ORDER BY bucket,source,session",
                arguments: segmentArgs + pageArgs)
            if futureActivity {
                result.activities = try states(UsageActivity.self,
                    sql: "SELECT state FROM usage_selected_activity WHERE \(eventWhere)\(pageClause) ORDER BY ts,id", arguments: eventArgs + pageArgs)
            }
            queryMetrics.activityRows += result.activities.count + result.activitySegments.count
        }
        if query?.source == nil || query?.source == .kiro {
            // Keep the previous credit-period baseline; filtering it out would invent a
            // smaller delta at the beginning of the selected date range.
            result.creditSnapshots = try states(UsageCredit.self, sql: "SELECT state FROM usage_credits WHERE ts<=? ORDER BY ts,id", arguments: [String(min(now.timeIntervalSince1970, end - 0.001))])
        }
        if let query, !future, !futureActivity, result.records.count + result.activitySegments.count < 50_000 {
            if queryCache.count >= 4, queryCache[query] == nil { queryCache.removeAll(keepingCapacity: true) }
            queryCache[query] = .init(revision: revision, bucket: current, snapshot: result)
        }
        if query?.includeRecentActivity == true { result.recentTools = try recentTools(now: now) }
        return result
    }

    /// The time index confines reads to the hot fifteen-minute window. Source
    /// selection uses the same de-duplication view as the durable totals.
    private func recentTools(now: Date) throws -> [UsageRecentTool] {
        let statement = try prepare("SELECT source,SUM(input+output),MAX(ts) FROM usage_selected_events WHERE ts>=? AND ts<=? AND source<>? GROUP BY source ORDER BY MAX(ts) DESC,source",
            [String(now.addingTimeInterval(-900).timeIntervalSince1970), String(now.timeIntervalSince1970), UsageSource.cindy.rawValue])
        defer { sqlite3_finalize(statement) }
        var result: [UsageRecentTool] = []
        while true {
            try Task.checkCancellation()
            let code = sqlite3_step(statement)
            if code == SQLITE_DONE { break }
            guard code == SQLITE_ROW, let source = UsageSource(rawValue: text(statement, 0)) else { throw UsageReadError.storage }
            let tokens = sqlite3_column_int64(statement, 1)
            guard tokens > 0 else { continue }
            result.append(.init(source: source, tokens: tokens, lastEventAt: Date(timeIntervalSince1970: sqlite3_column_double(statement, 2))))
        }
        return result
    }
}
