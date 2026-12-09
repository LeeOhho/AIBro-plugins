import AIBroDomain
import Foundation
import SQLite3

/// Rolling or multi-day window for the declarative AI Usage dashboard and menu bar popover.
public enum UsageDashboardWindow: String, CaseIterable, Codable, Sendable {
    case hours24 = "24h"
    case days7 = "7d"
    case days30 = "30d"

    public func interval(now: Date, calendar: Calendar = .current) -> (start: Date, end: Date) {
        switch self {
        case .hours24:
            return (now.addingTimeInterval(-86_400), now)
        case .days7:
            let today = calendar.startOfDay(for: now)
            let start = calendar.date(byAdding: .day, value: -6, to: today) ?? now.addingTimeInterval(-7 * 86_400)
            return (start, now)
        case .days30:
            let today = calendar.startOfDay(for: now)
            let start = calendar.date(byAdding: .day, value: -29, to: today) ?? now.addingTimeInterval(-30 * 86_400)
            return (start, now)
        }
    }
}

public struct UsageSpeedMetric: Equatable, Sendable {
    public var outputTokens: Int64 = 0
    public var decodeMilliseconds: Int64 = 0
    public var ttftSumMilliseconds: Int64 = 0
    public var ttftCount: Int64 = 0
    public var samples: Int64 = 0

    public init(
        outputTokens: Int64 = 0,
        decodeMilliseconds: Int64 = 0,
        ttftSumMilliseconds: Int64 = 0,
        ttftCount: Int64 = 0,
        samples: Int64 = 0
    ) {
        self.outputTokens = outputTokens
        self.decodeMilliseconds = decodeMilliseconds
        self.ttftSumMilliseconds = ttftSumMilliseconds
        self.ttftCount = ttftCount
        self.samples = samples
    }

    public var tokensPerSecond: Double? {
        guard decodeMilliseconds > 0, outputTokens > 0 else { return nil }
        return Double(outputTokens) / (Double(decodeMilliseconds) / 1_000.0)
    }

    public var averageTTFTSeconds: Double? {
        guard ttftCount > 0 else { return nil }
        return Double(ttftSumMilliseconds) / Double(ttftCount) / 1_000.0
    }

    public mutating func merge(_ other: UsageSpeedMetric) {
        outputTokens += other.outputTokens
        decodeMilliseconds += other.decodeMilliseconds
        ttftSumMilliseconds += other.ttftSumMilliseconds
        ttftCount += other.ttftCount
        samples += other.samples
    }
}

public struct UsageTrendBucket: Equatable, Sendable {
    public var start: Date
    public var label: String
    public var tooltipPrefix: String
    public var totalTokens: Int64
    public var inputTokens: Int64
    public var outputTokens: Int64
    public var requests: Int64

    public init(
        start: Date,
        label: String,
        tooltipPrefix: String,
        totalTokens: Int64 = 0,
        inputTokens: Int64 = 0,
        outputTokens: Int64 = 0,
        requests: Int64 = 0
    ) {
        self.start = start
        self.label = label
        self.tooltipPrefix = tooltipPrefix
        self.totalTokens = totalTokens
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.requests = requests
    }
}

public struct UsageModelSummaryRow: Equatable, Sendable {
    public var model: String
    public var tokens: UsageTokens
    public var requests: Int64
    public var speed: UsageSpeedMetric?
    public var sources: [UsageSource]

    public init(
        model: String,
        tokens: UsageTokens,
        requests: Int64,
        speed: UsageSpeedMetric? = nil,
        sources: [UsageSource] = []
    ) {
        self.model = model
        self.tokens = tokens
        self.requests = requests
        self.speed = speed
        self.sources = sources
    }
}

public struct UsageToolModelRow: Equatable, Sendable {
    public var model: String
    public var tokens: UsageTokens
    public var requests: Int64
    public var speed: UsageSpeedMetric?

    public init(model: String, tokens: UsageTokens, requests: Int64, speed: UsageSpeedMetric? = nil) {
        self.model = model
        self.tokens = tokens
        self.requests = requests
        self.speed = speed
    }
}

public struct UsageToolGroupRow: Equatable, Sendable {
    public var source: UsageSource
    public var tokens: UsageTokens
    public var requests: Int64
    public var models: [UsageToolModelRow]

    public init(source: UsageSource, tokens: UsageTokens, requests: Int64, models: [UsageToolModelRow]) {
        self.source = source
        self.tokens = tokens
        self.requests = requests
        self.models = models
    }
}

public struct UsageDashboardSummary: Sendable {
    public var window: UsageDashboardWindow
    public var sourceFilter: UsageSource?
    public var generatedAt: Date
    public var dataRevision: Int64
    public var totalTokens: UsageTokens
    public var allToolsGrandTotal: Int64
    public var previousPeriodTotalTokens: Int64?
    public var totalRequests: Int64
    public var overallSpeed: UsageSpeedMetric?
    public var speedTrend: [Double]
    public var trendBuckets: [UsageTrendBucket]
    public var models: [UsageModelSummaryRow]
    public var tools: [UsageToolGroupRow]
    public var sources: [UsageSourceStatus]
    public var roots: [UsageRootProjection]

    public var pendingSources: [UsageSourceStatus] {
        sources.filter { $0.enabled && ($0.pending == true || $0.rebuildingHistory == true) }
    }

    public var incompleteSources: [UsageSourceStatus] {
        sources.filter { $0.enabled && $0.incomplete == true }
    }

    public var lastCheckedAt: Date? {
        sources.compactMap(\.lastCheckedAt).max()
    }

    public init(
        window: UsageDashboardWindow,
        sourceFilter: UsageSource? = nil,
        generatedAt: Date,
        dataRevision: Int64,
        totalTokens: UsageTokens,
        allToolsGrandTotal: Int64? = nil,
        previousPeriodTotalTokens: Int64? = nil,
        totalRequests: Int64,
        overallSpeed: UsageSpeedMetric?,
        speedTrend: [Double] = [],
        trendBuckets: [UsageTrendBucket],
        models: [UsageModelSummaryRow],
        tools: [UsageToolGroupRow],
        sources: [UsageSourceStatus],
        roots: [UsageRootProjection]
    ) {
        self.window = window
        self.sourceFilter = sourceFilter
        self.generatedAt = generatedAt
        self.dataRevision = dataRevision
        self.totalTokens = totalTokens
        self.allToolsGrandTotal = allToolsGrandTotal ?? totalTokens.total
        self.previousPeriodTotalTokens = previousPeriodTotalTokens
        self.totalRequests = totalRequests
        self.overallSpeed = overallSpeed
        self.speedTrend = speedTrend
        self.trendBuckets = trendBuckets
        self.models = models
        self.tools = tools
        self.sources = sources
        self.roots = roots
    }
}

extension UsageDatabase {
    /// Fast aggregated query tailored for the Magpie-inspired declarative UI and grouped menu bar popover.
    /// For `.hours24`, queries exact rolling 24 hours from `usage_selected_events` (indexed by `ts`);
    /// for `.days7` / `.days30`, queries `usage_model_rollups` so sealed history (>14 days) is included seamlessly.
    func dashboardSummary(
        window: UsageDashboardWindow,
        sourceFilter: UsageSource? = nil,
        now: Date,
        calendar: Calendar = .current
    ) throws -> UsageDashboardSummary {
        let status = try statusSnapshot(now: now)
        let revision = status.dataRevision ?? 0
        let bounds = window.interval(now: now, calendar: calendar)
        let historyFloor = Self.historyStart(now)
        let startTs = max(historyFloor, bounds.start.timeIntervalSince1970)
        let endTs = now.timeIntervalSince1970 + 0.001

        struct Accum {
            var input: Int64 = 0
            var output: Int64 = 0
            var cacheRead: Int64 = 0
            var cacheWrite: Int64 = 0
            var reasoningSum: Int64 = 0
            var reasoningKnownCount: Int64 = 0
            var requests: Int64 = 0

            mutating func add(
                input i: Int64, output o: Int64, cacheRead cr: Int64, cacheWrite cw: Int64,
                reasoning r: Int64?, known: Int64, count n: Int64
            ) {
                input &+= max(0, i)
                output &+= max(0, o)
                cacheRead &+= max(0, cr)
                cacheWrite &+= max(0, cw)
                if let r, known > 0 {
                    reasoningSum &+= max(0, r)
                    reasoningKnownCount &+= known
                }
                requests &+= max(0, n)
            }

            func toTokens() -> UsageTokens {
                UsageTokens(
                    input: input,
                    output: output,
                    cacheRead: cacheRead,
                    cacheWrite: cacheWrite,
                    reasoning: reasoningKnownCount > 0 ? reasoningSum : nil
                )
            }
        }

        var totalAccum = Accum()
        var allToolsGrandTotal: Int64 = 0
        var bySourceModel: [String: (source: UsageSource, model: String, accum: Accum)] = [:]
        var byModel: [String: (accum: Accum, sources: Set<UsageSource>)] = [:]
        var bySource: [UsageSource: Accum] = [:]

        // Prepare chronological trend buckets (24 rolling hours or 7 / 30 local days)
        var buckets: [UsageTrendBucket] = []
        var bucketIndexByKey: [Int64: Int] = [:]

        switch window {
        case .hours24:
            let currentHourStart = floor(now.timeIntervalSince1970 / 3_600.0) * 3_600.0
            let firstHourStart = currentHourStart - 23.0 * 3_600.0
            buckets.reserveCapacity(24)
            for idx in 0..<24 {
                let ts = firstHourStart + Double(idx) * 3_600.0
                let date = Date(timeIntervalSince1970: ts)
                let hour = calendar.component(.hour, from: date)
                let label = String(format: "%02d", hour)
                let tip = String(format: "%02d:00", hour)
                buckets.append(UsageTrendBucket(start: date, label: label, tooltipPrefix: tip))
                bucketIndexByKey[Int64(ts)] = idx
            }
        case .days7, .days30:
            let dayCount = window == .days7 ? 7 : 30
            let today = calendar.startOfDay(for: now)
            buckets.reserveCapacity(dayCount)
            for offset in stride(from: dayCount - 1, through: 0, by: -1) {
                let day = calendar.date(byAdding: .day, value: -offset, to: today) ?? today
                let comps = calendar.dateComponents([.month, .day], from: day)
                let m = comps.month ?? 1
                let d = comps.day ?? 1
                let label = dayCount <= 7 ? String(format: "%d/%d", m, d) : String(format: "%02d", d)
                let tip = String(format: "%02d-%02d", m, d)
                let idx = buckets.count
                buckets.append(UsageTrendBucket(start: day, label: label, tooltipPrefix: tip))
                bucketIndexByKey[Int64(day.timeIntervalSince1970)] = idx
            }
        }

        // Execute exact SQL aggregation
        let statement: OpaquePointer
        if window == .hours24 {
            statement = try prepare("""
                SELECT source, model, CAST(ts / 3600 AS INTEGER) * 3600 AS hbucket,
                       SUM(input), SUM(output), SUM(cache_read), SUM(cache_write),
                       SUM(COALESCE(reasoning, 0)), SUM(CASE WHEN reasoning IS NOT NULL THEN 1 ELSE 0 END), COUNT(*)
                FROM usage_selected_events
                WHERE ts >= ? AND ts <= ? AND source <> ?
                GROUP BY source, model, hbucket
                """, [String(startTs), String(endTs), UsageSource.cindy.rawValue])
        } else {
            let startBucket = floor(startTs / 900.0) * 900.0
            let endBucket = floor(now.timeIntervalSince1970 / 900.0) * 900.0
            statement = try prepare("""
                SELECT source, model, bucket,
                       SUM(input), SUM(output), SUM(cache_read), SUM(cache_write),
                       SUM(reasoning), SUM(known), SUM(n)
                FROM usage_model_rollups
                WHERE bucket >= ? AND bucket <= ? AND source <> ?
                GROUP BY source, model, bucket
                """, [String(startBucket), String(endBucket), UsageSource.cindy.rawValue])
        }
        defer { sqlite3_finalize(statement) }

        while true {
            try Task.checkCancellation()
            let code = sqlite3_step(statement)
            if code == SQLITE_DONE { break }
            guard code == SQLITE_ROW else { throw UsageReadError.storage }
            guard let source = UsageSource(rawValue: text(statement, 0)) else { continue }
            let rawModel = text(statement, 1).trimmingCharacters(in: .whitespacesAndNewlines)
            let model = rawModel.isEmpty ? "unknown" : rawModel
            let bucketTs = sqlite3_column_double(statement, 2)
            let input = sqlite3_column_int64(statement, 3)
            let output = sqlite3_column_int64(statement, 4)
            let cacheRead = sqlite3_column_int64(statement, 5)
            let cacheWrite = sqlite3_column_int64(statement, 6)
            let reasoning = sqlite3_column_int64(statement, 7)
            let known = sqlite3_column_int64(statement, 8)
            let count = sqlite3_column_int64(statement, 9)
            let posInput = max(0, input)
            let posOutput = max(0, output)
            let total = posInput &+ posOutput
            guard total > 0 || count > 0 else { continue }

            allToolsGrandTotal &+= total

            let smKey = source.rawValue + "||" + model
            var sm = bySourceModel[smKey] ?? (source: source, model: model, accum: Accum())
            sm.accum.add(input: input, output: output, cacheRead: cacheRead, cacheWrite: cacheWrite,
                         reasoning: known > 0 ? reasoning : nil, known: known, count: count)
            bySourceModel[smKey] = sm

            var sEntry = bySource[source] ?? Accum()
            sEntry.add(input: input, output: output, cacheRead: cacheRead, cacheWrite: cacheWrite,
                       reasoning: known > 0 ? reasoning : nil, known: known, count: count)
            bySource[source] = sEntry

            // When focused on a single tool, keep `tools` populated for switching while scoping
            // headline metrics, models, and trend buckets strictly to the focused source.
            guard sourceFilter == nil || source == sourceFilter else { continue }

            totalAccum.add(input: input, output: output, cacheRead: cacheRead, cacheWrite: cacheWrite,
                           reasoning: known > 0 ? reasoning : nil, known: known, count: count)

            var mEntry = byModel[model] ?? (accum: Accum(), sources: Set<UsageSource>())
            mEntry.accum.add(input: input, output: output, cacheRead: cacheRead, cacheWrite: cacheWrite,
                             reasoning: known > 0 ? reasoning : nil, known: known, count: count)
            mEntry.sources.insert(source)
            byModel[model] = mEntry

            // Assign to trend bucket (with I/O breakdown for dual-track sparkline)
            let targetKey: Int64
            if window == .hours24 {
                targetKey = Int64(floor(bucketTs / 3_600.0) * 3_600.0)
            } else {
                let dayStart = calendar.startOfDay(for: Date(timeIntervalSince1970: bucketTs))
                targetKey = Int64(dayStart.timeIntervalSince1970)
            }
            if let idx = bucketIndexByKey[targetKey] {
                buckets[idx].totalTokens &+= total
                buckets[idx].inputTokens &+= posInput
                buckets[idx].outputTokens &+= posOutput
                buckets[idx].requests &+= max(0, count)
            } else if window == .hours24, !buckets.isEmpty, bucketTs < buckets[0].start.timeIntervalSince1970 {
                // Clamp the opening sub-hour sliver of the rolling 24h window into the oldest bar so totals match 100%.
                buckets[0].totalTokens &+= total
                buckets[0].inputTokens &+= posInput
                buckets[0].outputTokens &+= posOutput
                buckets[0].requests &+= max(0, count)
            }
        }

        // Load speed telemetry for the same window (exact `ts >= start` for 24h; rollups + detail for 7d/30d)
        var speedBySourceModel: [String: UsageSpeedMetric] = [:]
        var speedByModel: [String: UsageSpeedMetric] = [:]
        var overallSpeed = UsageSpeedMetric()

        let speedRows = try speedReport(source: nil, start: Date(timeIntervalSince1970: startTs))
        for item in speedRows {
            let metric = UsageSpeedMetric(
                outputTokens: item.outputTokens,
                decodeMilliseconds: item.decodeMilliseconds,
                ttftSumMilliseconds: item.firstTokenMillisecondsSum,
                ttftCount: item.firstTokenMillisecondsCount,
                samples: item.samples
            )
            guard metric.samples > 0 else { continue }
            let smKey = item.source + "||" + item.model
            var smSpeed = speedBySourceModel[smKey] ?? UsageSpeedMetric()
            smSpeed.merge(metric)
            speedBySourceModel[smKey] = smSpeed

            if sourceFilter == nil || item.source == sourceFilter?.rawValue {
                var mSpeed = speedByModel[item.model] ?? UsageSpeedMetric()
                mSpeed.merge(metric)
                speedByModel[item.model] = mSpeed

                overallSpeed.merge(metric)
            }
        }

        // Chronological measured decode-speed series (for the Decode Speed card sparkline)
        let speedTrend = try speedTrendSeries(
            window: window,
            sourceFilter: sourceFilter,
            startTs: startTs,
            endTs: endTs,
            calendar: calendar
        )

        // Equal-length preceding period total for factual period-over-period delta
        let previousPeriodTotalTokens = try previousPeriodTotal(
            window: window,
            sourceFilter: sourceFilter,
            currentStartTs: startTs,
            historyFloor: historyFloor
        )

        // Build sorted model rows (Magpie breakdown)
        let modelRows: [UsageModelSummaryRow] = byModel.map { model, entry in
            let tokens = entry.accum.toTokens()
            let sortedSources = entry.sources.sorted { lhs, rhs in
                let lt = bySource[lhs]?.toTokens().total ?? 0
                let rt = bySource[rhs]?.toTokens().total ?? 0
                return lt == rt ? lhs.title < rhs.title : lt > rt
            }
            return UsageModelSummaryRow(
                model: model,
                tokens: tokens,
                requests: entry.accum.requests,
                speed: speedByModel[model],
                sources: sortedSources
            )
        }
        .filter { $0.tokens.total > 0 }
        .sorted { lhs, rhs in
            lhs.tokens.total == rhs.tokens.total ? lhs.model < rhs.model : lhs.tokens.total > rhs.tokens.total
        }

        // Build sorted grouped Tool -> Nested Models rows (Image 3 layout)
        var modelsBySource: [UsageSource: [UsageToolModelRow]] = [:]
        for (smKey, entry) in bySourceModel {
            let tokens = entry.accum.toTokens()
            guard tokens.total > 0 else { continue }
            modelsBySource[entry.source, default: []].append(
                UsageToolModelRow(
                    model: entry.model,
                    tokens: tokens,
                    requests: entry.accum.requests,
                    speed: speedBySourceModel[smKey]
                )
            )
        }

        let toolRows: [UsageToolGroupRow] = bySource.compactMap { source, accum in
            let tokens = accum.toTokens()
            guard tokens.total > 0 else { return nil }
            let nested = (modelsBySource[source] ?? []).sorted { lhs, rhs in
                lhs.tokens.total == rhs.tokens.total ? lhs.model < rhs.model : lhs.tokens.total > rhs.tokens.total
            }
            return UsageToolGroupRow(
                source: source,
                tokens: tokens,
                requests: accum.requests,
                models: nested
            )
        }
        .sorted { lhs, rhs in
            lhs.tokens.total == rhs.tokens.total ? lhs.source.title < rhs.source.title : lhs.tokens.total > rhs.tokens.total
        }

        // Include custom root projections for source management view
        let roots = try configuredRootsSummary()

        return UsageDashboardSummary(
            window: window,
            sourceFilter: sourceFilter,
            generatedAt: now,
            dataRevision: revision,
            totalTokens: totalAccum.toTokens(),
            allToolsGrandTotal: allToolsGrandTotal,
            previousPeriodTotalTokens: previousPeriodTotalTokens,
            totalRequests: totalAccum.requests,
            overallSpeed: overallSpeed.samples > 0 ? overallSpeed : nil,
            speedTrend: speedTrend,
            trendBuckets: buckets,
            models: modelRows,
            tools: toolRows,
            sources: status.sources,
            roots: roots
        )
    }

    private func previousPeriodTotal(
        window: UsageDashboardWindow,
        sourceFilter: UsageSource?,
        currentStartTs: Double,
        historyFloor: Double
    ) throws -> Int64? {
        let spanSeconds: Double = switch window {
        case .hours24: 86_400
        case .days7: 7 * 86_400
        case .days30: 30 * 86_400
        }
        let prevStart = max(historyFloor, currentStartTs - spanSeconds)
        let prevEnd = currentStartTs
        guard prevStart < prevEnd else { return nil }

        let sourceClause = sourceFilter == nil ? "" : " AND source = ?"
        var args: [String]
        let sql: String
        if window == .hours24 {
            args = [String(prevStart), String(prevEnd), UsageSource.cindy.rawValue]
            if let sourceFilter { args.append(sourceFilter.rawValue) }
            sql = """
                SELECT COALESCE(SUM(input + output), 0)
                FROM usage_selected_events
                WHERE ts >= ? AND ts < ? AND source <> ?\(sourceClause)
                """
        } else {
            let prevStartBucket = floor(prevStart / 900.0) * 900.0
            let prevEndBucket = floor(prevEnd / 900.0) * 900.0
            guard prevStartBucket < prevEndBucket else { return nil }
            args = [String(prevStartBucket), String(prevEndBucket), UsageSource.cindy.rawValue]
            if let sourceFilter { args.append(sourceFilter.rawValue) }
            sql = """
                SELECT COALESCE(SUM(input + output), 0)
                FROM usage_model_rollups
                WHERE bucket >= ? AND bucket < ? AND source <> ?\(sourceClause)
                """
        }
        let stmt = try prepare(sql, args)
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        let total = sqlite3_column_int64(stmt, 0)
        return total > 0 ? total : nil
    }

    private func speedTrendSeries(
        window: UsageDashboardWindow,
        sourceFilter: UsageSource?,
        startTs: Double,
        endTs: Double,
        calendar: Calendar
    ) throws -> [Double] {
        struct SpeedBucket {
            var output: Int64 = 0
            var decodeMs: Int64 = 0
            var tps: Double? {
                guard decodeMs > 0, output > 0 else { return nil }
                return Double(output) / (Double(decodeMs) / 1_000.0)
            }
        }

        let sourceClause = sourceFilter == nil ? "" : " AND source = ?"
        var detailArgs = [String(startTs), String(endTs)]
        if let sourceFilter { detailArgs.append(sourceFilter.rawValue) }

        let detailStmt = try prepare("""
            SELECT ts, json_extract(state,'$.outputTokens'), json_extract(state,'$.decodeMilliseconds')
            FROM usage_speed
            WHERE ts >= ? AND ts <= ?\(sourceClause)
            ORDER BY ts ASC
            """, detailArgs)
        defer { sqlite3_finalize(detailStmt) }

        var hourlyOrDaily: [String: SpeedBucket] = [:]
        var sampleSpeeds: [Double] = []

        while sqlite3_step(detailStmt) == SQLITE_ROW {
            let ts = sqlite3_column_double(detailStmt, 0)
            let output = sqlite3_column_int64(detailStmt, 1)
            let decodeMs = sqlite3_column_int64(detailStmt, 2)
            guard output > 0, decodeMs > 0 else { continue }
            let tps = Double(output) / (Double(decodeMs) / 1_000.0)
            sampleSpeeds.append(tps)

            let key: String
            if window == .hours24 {
                key = String(Int64(floor(ts / 3_600.0) * 3_600.0))
            } else {
                key = Self.speedDayKey(Date(timeIntervalSince1970: ts))
            }
            var bucket = hourlyOrDaily[key] ?? SpeedBucket()
            bucket.output &+= output
            bucket.decodeMs &+= decodeMs
            hourlyOrDaily[key] = bucket
        }

        if window != .hours24 {
            let startDay = Self.speedDayKey(Date(timeIntervalSince1970: startTs))
            var rollupArgs = [startDay]
            if let sourceFilter { rollupArgs.append(sourceFilter.rawValue) }
            let rollupStmt = try prepare("""
                SELECT day, SUM(output), SUM(decode)
                FROM usage_speed_rollups
                WHERE day >= ?\(sourceClause)
                GROUP BY day
                ORDER BY day ASC
                """, rollupArgs)
            defer { sqlite3_finalize(rollupStmt) }
            while sqlite3_step(rollupStmt) == SQLITE_ROW {
                let day = text(rollupStmt, 0)
                let output = sqlite3_column_int64(rollupStmt, 1)
                let decodeMs = sqlite3_column_int64(rollupStmt, 2)
                guard output > 0, decodeMs > 0 else { continue }
                var bucket = hourlyOrDaily[day] ?? SpeedBucket()
                bucket.output &+= output
                bucket.decodeMs &+= decodeMs
                hourlyOrDaily[day] = bucket
            }
        }

        let bucketedSeries = hourlyOrDaily.keys.sorted().compactMap { hourlyOrDaily[$0]?.tps }
        if bucketedSeries.count >= 2 {
            return Array(bucketedSeries.suffix(24))
        }
        // If all samples landed in a single hour/day, preserve per-sample progression so the speed waveform stays alive.
        if sampleSpeeds.count >= 2 {
            return Array(sampleSpeeds.suffix(24))
        }
        return []
    }

    private func configuredRootsSummary() throws -> [UsageRootProjection] {
        let saved = try read([UsageStoredRoot].self, table: "usage_settings", id: "roots") ?? []
        return saved.map { UsageRootProjection(id: $0.id, source: $0.source, name: $0.name) }
    }
}

extension UsageMonitor {
    /// Returns a fast pre-aggregated rolling dashboard summary (default 24h) for declarative plugin UI rendering.
    public func dashboardSummary(
        window: UsageDashboardWindow = .hours24,
        source: UsageSource? = nil,
        now: Date = Date()
    ) throws -> UsageDashboardSummary {
        try database.dashboardSummary(window: window, sourceFilter: source, now: now)
    }
}
