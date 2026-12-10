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

public struct UsageProjectSummaryRow: Equatable, Sendable {
    public var project: String
    public var tokens: UsageTokens
    public var requests: Int64

    public init(project: String, tokens: UsageTokens, requests: Int64) {
        self.project = project
        self.tokens = tokens
        self.requests = requests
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
    public var projects: [UsageProjectSummaryRow]
    public var hasProjects: Bool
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
        projects: [UsageProjectSummaryRow] = [],
        hasProjects: Bool? = nil,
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
        self.projects = projects
        self.hasProjects = hasProjects ?? !projects.isEmpty
        self.sources = sources
        self.roots = roots
    }
}

extension UsageDatabase {
    /// Fast aggregated query tailored for the Magpie-inspired declarative UI and grouped menu bar popover.
    /// For `.hours24`, queries exact rolling 24 hours from `usage_selected_events` (indexed by `ts`) across
    /// 24 equal-width 60-minute rolling slices so bar #0 never absorbs >60m and bar #23 never drops to 0 at :01;
    /// for `.days7` / `.days30`, queries `usage_model_rollups` so sealed history (>14 days) is included seamlessly.
    func dashboardSummary(
        window: UsageDashboardWindow,
        sourceFilter: UsageSource? = nil,
        includeProjects: Bool = false,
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

        // Prepare chronological trend buckets (24 equal 60-minute rolling windows or 7 / 30 local days)
        var buckets: [UsageTrendBucket] = []
        var dayStarts: [Double] = []
        var dayKeys: [String] = []
        var nextDayBoundary: Double = 0
        let rolling24StartTs = bounds.start.timeIntervalSince1970

        switch window {
        case .hours24:
            buckets.reserveCapacity(24)
            for idx in 0..<24 {
                let sliceStart = rolling24StartTs + Double(idx) * 3_600.0
                let sliceEnd = sliceStart + 3_600.0
                let startDate = Date(timeIntervalSince1970: sliceStart)
                let endDate = Date(timeIntervalSince1970: sliceEnd)
                let startComps = calendar.dateComponents([.hour, .minute], from: startDate)
                let endComps = calendar.dateComponents([.hour, .minute], from: endDate)
                let label = String(format: "%02d", endComps.hour ?? 0)
                let tip = String(
                    format: "%02d:%02d–%02d:%02d",
                    startComps.hour ?? 0, startComps.minute ?? 0,
                    endComps.hour ?? 0, endComps.minute ?? 0
                )
                buckets.append(UsageTrendBucket(start: startDate, label: label, tooltipPrefix: tip))
            }
        case .days7, .days30:
            let dayCount = window == .days7 ? 7 : 30
            let today = calendar.startOfDay(for: now)
            buckets.reserveCapacity(dayCount)
            dayStarts.reserveCapacity(dayCount)
            dayKeys.reserveCapacity(dayCount)
            for offset in stride(from: dayCount - 1, through: 0, by: -1) {
                let day = calendar.date(byAdding: .day, value: -offset, to: today) ?? today
                let comps = calendar.dateComponents([.year, .month, .day], from: day)
                let y = comps.year ?? 1970
                let m = comps.month ?? 1
                let d = comps.day ?? 1
                let label = dayCount <= 7 ? String(format: "%d/%d", m, d) : String(format: "%02d", d)
                let tip = String(format: "%02d-%02d", m, d)
                buckets.append(UsageTrendBucket(start: day, label: label, tooltipPrefix: tip))
                dayStarts.append(day.timeIntervalSince1970)
                dayKeys.append(String(format: "%04d-%02d-%02d", y, m, d))
            }
            nextDayBoundary = (calendar.date(byAdding: .day, value: 1, to: today) ?? today.addingTimeInterval(86_400)).timeIntervalSince1970
        }

        // Execute exact SQL aggregation
        let statement: OpaquePointer
        if window == .hours24 {
            statement = try prepare("""
                SELECT source, model, CAST((ts - ?) / 3600 AS INTEGER) AS bidx,
                       SUM(input), SUM(output), SUM(cache_read), SUM(cache_write),
                       SUM(COALESCE(reasoning, 0)), SUM(CASE WHEN reasoning IS NOT NULL THEN 1 ELSE 0 END), COUNT(*)
                FROM usage_selected_events
                WHERE ts >= ? AND ts <= ? AND source <> ?
                GROUP BY source, model, bidx
                """, [String(rolling24StartTs), String(startTs), String(endTs), UsageSource.cindy.rawValue])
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
            let bucketColumn = sqlite3_column_double(statement, 2)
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
            if window == .hours24 {
                if !buckets.isEmpty {
                    let idx = min(buckets.count - 1, max(0, Int(bucketColumn)))
                    buckets[idx].totalTokens &+= total
                    buckets[idx].inputTokens &+= posInput
                    buckets[idx].outputTokens &+= posOutput
                    buckets[idx].requests &+= max(0, count)
                }
            } else if let idx = Self.localDayIndex(for: bucketColumn, dayStarts: dayStarts, upperBound: nextDayBoundary) {
                buckets[idx].totalTokens &+= total
                buckets[idx].inputTokens &+= posInput
                buckets[idx].outputTokens &+= posOutput
                buckets[idx].requests &+= max(0, count)
            }
        }

        // Single-pass indexed speed telemetry: computes per-tool/model speed AND chronological speedTrend together.
        let speedTelemetry = try dashboardSpeedTelemetry(
            window: window,
            sourceFilter: sourceFilter,
            startTs: startTs,
            endTs: endTs,
            rolling24StartTs: rolling24StartTs,
            dayStarts: dayStarts,
            dayKeys: dayKeys,
            nextDayBoundary: nextDayBoundary
        )
        let speedBySourceModel = speedTelemetry.bySourceModel
        let speedByModel = speedTelemetry.byModel
        let overallSpeed = speedTelemetry.overall
        let speedTrend = speedTelemetry.trend

        // Equal-length preceding period total for factual period-over-period delta
        let previousPeriodTotalTokens = try previousPeriodTotal(
            window: window,
            sourceFilter: sourceFilter,
            currentStartTs: startTs,
            historyFloor: historyFloor
        )

        // On-demand project breakdown (O(1) EXISTS check in default Tools view; full aggregation only in Projects view)
        let projects: [UsageProjectSummaryRow]
        let hasProjects: Bool
        if includeProjects {
            projects = try projectBreakdown(
                window: window,
                sourceFilter: sourceFilter,
                startTs: startTs,
                endTs: endTs
            )
            hasProjects = !projects.isEmpty
        } else {
            projects = []
            hasProjects = try hasProjectAttribution(
                window: window,
                sourceFilter: sourceFilter,
                startTs: startTs,
                endTs: endTs
            )
        }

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
            projects: projects,
            hasProjects: hasProjects,
            sources: status.sources,
            roots: roots
        )
    }

    /// DST-safe binary search over precomputed local-day boundaries (7 or 30 elements) — zero `Calendar` calls inside SQL loops.
    @inline(__always)
    private static func localDayIndex(for timestamp: Double, dayStarts: [Double], upperBound: Double) -> Int? {
        guard !dayStarts.isEmpty, timestamp >= dayStarts[0], timestamp < upperBound else { return nil }
        var lo = 0
        var hi = dayStarts.count - 1
        while lo < hi {
            let mid = (lo + hi + 1) >> 1
            if dayStarts[mid] <= timestamp {
                lo = mid
            } else {
                hi = mid - 1
            }
        }
        return lo
    }

    private struct DashboardSpeedTelemetry {
        var bySourceModel: [String: UsageSpeedMetric] = [:]
        var byModel: [String: UsageSpeedMetric] = [:]
        var overall = UsageSpeedMetric()
        var trend: [Double] = []
    }

    /// Single-pass indexed scan over `usage_speed` (via `usage_speed_time`) + `usage_speed_rollups`
    /// that simultaneously builds per-source/model aggregates and the chronological `speedTrend` curve.
    private func dashboardSpeedTelemetry(
        window: UsageDashboardWindow,
        sourceFilter: UsageSource?,
        startTs: Double,
        endTs: Double,
        rolling24StartTs: Double,
        dayStarts: [Double],
        dayKeys: [String],
        nextDayBoundary: Double
    ) throws -> DashboardSpeedTelemetry {
        struct SpeedBucket {
            var output: Int64 = 0
            var decodeMs: Int64 = 0
            var tps: Double? {
                guard decodeMs > 0, output > 0 else { return nil }
                return Double(output) / (Double(decodeMs) / 1_000.0)
            }
        }

        var result = DashboardSpeedTelemetry()
        var trendBuckets: [String: SpeedBucket] = [:]
        var sampleSpeeds: [Double] = []
        var dayCursor = 0

        func accumulateSummary(
            source: String,
            model: String,
            output: Int64,
            decodeMs: Int64,
            ttftSum: Int64,
            ttftCount: Int64,
            samples: Int64
        ) {
            guard samples > 0 else { return }
            let metric = UsageSpeedMetric(
                outputTokens: output,
                decodeMilliseconds: decodeMs,
                ttftSumMilliseconds: ttftSum,
                ttftCount: ttftCount,
                samples: samples
            )
            let smKey = source + "||" + model
            var smSpeed = result.bySourceModel[smKey] ?? UsageSpeedMetric()
            smSpeed.merge(metric)
            result.bySourceModel[smKey] = smSpeed

            if sourceFilter == nil || source == sourceFilter?.rawValue {
                var mSpeed = result.byModel[model] ?? UsageSpeedMetric()
                mSpeed.merge(metric)
                result.byModel[model] = mSpeed
                result.overall.merge(metric)
            }
        }

        let detailStmt = try prepare("""
            SELECT source, ts, json_extract(state,'$.model'),
                   json_extract(state,'$.outputTokens'),
                   json_extract(state,'$.decodeMilliseconds'),
                   CASE WHEN json_extract(state,'$.firstTokenMilliseconds') IS NULL THEN 0 ELSE json_extract(state,'$.firstTokenMilliseconds') END,
                   CASE WHEN json_extract(state,'$.firstTokenMilliseconds') IS NULL THEN 0 ELSE 1 END
            FROM usage_speed
            WHERE ts >= ? AND ts <= ?
            ORDER BY ts ASC
            """, [String(startTs), String(endTs)])
        defer { sqlite3_finalize(detailStmt) }

        while sqlite3_step(detailStmt) == SQLITE_ROW {
            let source = text(detailStmt, 0)
            let ts = sqlite3_column_double(detailStmt, 1)
            let model = text(detailStmt, 2)
            let output = sqlite3_column_int64(detailStmt, 3)
            let decodeMs = sqlite3_column_int64(detailStmt, 4)
            let ttft = sqlite3_column_int64(detailStmt, 5)
            let ttftCount = sqlite3_column_int64(detailStmt, 6)

            accumulateSummary(
                source: source,
                model: model,
                output: output,
                decodeMs: decodeMs,
                ttftSum: ttft,
                ttftCount: ttftCount,
                samples: 1
            )

            guard sourceFilter == nil || source == sourceFilter?.rawValue,
                  output > 0, decodeMs > 0 else { continue }
            sampleSpeeds.append(Double(output) / (Double(decodeMs) / 1_000.0))

            let key: String
            if window == .hours24 {
                let idx = min(23, max(0, Int(floor((ts - rolling24StartTs) / 3_600.0))))
                key = String(format: "%02d", idx)
            } else if !dayStarts.isEmpty && ts >= dayStarts[0] && ts < nextDayBoundary {
                // Rows arrive in `ts ASC` order via `usage_speed_time`; advance cursor in O(1) amortized.
                while dayCursor + 1 < dayStarts.count && ts >= dayStarts[dayCursor + 1] {
                    dayCursor += 1
                }
                key = dayKeys[dayCursor]
            } else {
                key = Self.speedDayKey(Date(timeIntervalSince1970: ts))
            }
            var bucket = trendBuckets[key] ?? SpeedBucket()
            bucket.output &+= output
            bucket.decodeMs &+= decodeMs
            trendBuckets[key] = bucket
        }

        if window != .hours24 {
            let startDay = Self.speedDayKey(Date(timeIntervalSince1970: startTs))
            let rollupStmt = try prepare("""
                SELECT source, day, model, output, decode, ttft_sum, ttft_count, samples
                FROM usage_speed_rollups
                WHERE day >= ?
                ORDER BY day ASC
                """, [startDay])
            defer { sqlite3_finalize(rollupStmt) }

            while sqlite3_step(rollupStmt) == SQLITE_ROW {
                let source = text(rollupStmt, 0)
                let day = text(rollupStmt, 1)
                let model = text(rollupStmt, 2)
                let output = sqlite3_column_int64(rollupStmt, 3)
                let decodeMs = sqlite3_column_int64(rollupStmt, 4)
                let ttftSum = sqlite3_column_int64(rollupStmt, 5)
                let ttftCount = sqlite3_column_int64(rollupStmt, 6)
                let samples = sqlite3_column_int64(rollupStmt, 7)

                accumulateSummary(
                    source: source,
                    model: model,
                    output: output,
                    decodeMs: decodeMs,
                    ttftSum: ttftSum,
                    ttftCount: ttftCount,
                    samples: samples
                )

                guard sourceFilter == nil || source == sourceFilter?.rawValue,
                      output > 0, decodeMs > 0 else { continue }
                var bucket = trendBuckets[day] ?? SpeedBucket()
                bucket.output &+= output
                bucket.decodeMs &+= decodeMs
                trendBuckets[day] = bucket
            }
        }

        let bucketedSeries = trendBuckets.keys.sorted().compactMap { trendBuckets[$0]?.tps }
        if bucketedSeries.count >= 2 {
            result.trend = Array(bucketedSeries.suffix(24))
        } else if sampleSpeeds.count >= 2 {
            result.trend = Array(sampleSpeeds.suffix(24))
        }
        return result
    }

    private func hasProjectAttribution(
        window: UsageDashboardWindow,
        sourceFilter: UsageSource?,
        startTs: Double,
        endTs: Double
    ) throws -> Bool {
        let sourceClause = sourceFilter == nil ? "" : " AND source = ?"
        var args: [String]
        let sql: String
        if window == .hours24 {
            args = [String(startTs), String(endTs), UsageSource.cindy.rawValue]
            if let sourceFilter { args.append(sourceFilter.rawValue) }
            sql = """
                SELECT 1 FROM usage_selected_events
                WHERE ts >= ? AND ts <= ? AND source <> ?\(sourceClause) AND project <> ''
                LIMIT 1
                """
        } else {
            let startBucket = floor(startTs / 900.0) * 900.0
            let endBucket = floor(endTs / 900.0) * 900.0
            args = [String(startBucket), String(endBucket), UsageSource.cindy.rawValue]
            if let sourceFilter { args.append(sourceFilter.rawValue) }
            sql = """
                SELECT 1 FROM usage_rollups
                WHERE bucket >= ? AND bucket <= ? AND source <> ?\(sourceClause) AND project <> ''
                LIMIT 1
                """
        }
        let stmt = try prepare(sql, args)
        defer { sqlite3_finalize(stmt) }
        return sqlite3_step(stmt) == SQLITE_ROW
    }

    private func projectBreakdown(
        window: UsageDashboardWindow,
        sourceFilter: UsageSource?,
        startTs: Double,
        endTs: Double
    ) throws -> [UsageProjectSummaryRow] {
        let sourceClause = sourceFilter == nil ? "" : " AND source = ?"
        var args: [String]
        let sql: String
        if window == .hours24 {
            args = [String(startTs), String(endTs), UsageSource.cindy.rawValue]
            if let sourceFilter { args.append(sourceFilter.rawValue) }
            sql = """
                SELECT project, SUM(input), SUM(output), SUM(cache_read), SUM(cache_write),
                       SUM(COALESCE(reasoning, 0)), SUM(CASE WHEN reasoning IS NOT NULL THEN 1 ELSE 0 END), COUNT(*)
                FROM usage_selected_events
                WHERE ts >= ? AND ts <= ? AND source <> ?\(sourceClause) AND project <> ''
                GROUP BY project
                """
        } else {
            let startBucket = floor(startTs / 900.0) * 900.0
            let endBucket = floor(endTs / 900.0) * 900.0
            args = [String(startBucket), String(endBucket), UsageSource.cindy.rawValue]
            if let sourceFilter { args.append(sourceFilter.rawValue) }
            sql = """
                SELECT project, SUM(input), SUM(output), SUM(cache_read), SUM(cache_write),
                       SUM(reasoning), SUM(known), SUM(n)
                FROM usage_rollups
                WHERE bucket >= ? AND bucket <= ? AND source <> ?\(sourceClause) AND project <> ''
                GROUP BY project
                """
        }
        let stmt = try prepare(sql, args)
        defer { sqlite3_finalize(stmt) }
        var rows: [UsageProjectSummaryRow] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let project = text(stmt, 0).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !project.isEmpty else { continue }
            let input = max(0, sqlite3_column_int64(stmt, 1))
            let output = max(0, sqlite3_column_int64(stmt, 2))
            let cacheRead = max(0, sqlite3_column_int64(stmt, 3))
            let cacheWrite = max(0, sqlite3_column_int64(stmt, 4))
            let reasoning = max(0, sqlite3_column_int64(stmt, 5))
            let known = sqlite3_column_int64(stmt, 6)
            let count = max(0, sqlite3_column_int64(stmt, 7))
            let tokens = UsageTokens(
                input: input,
                output: output,
                cacheRead: cacheRead,
                cacheWrite: cacheWrite,
                reasoning: known > 0 ? reasoning : nil
            )
            guard tokens.total > 0 else { continue }
            rows.append(UsageProjectSummaryRow(project: project, tokens: tokens, requests: count))
        }
        return rows.sorted { lhs, rhs in
            lhs.tokens.total == rhs.tokens.total ? lhs.project < rhs.project : lhs.tokens.total > rhs.tokens.total
        }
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
        includeProjects: Bool = false,
        now: Date = Date()
    ) throws -> UsageDashboardSummary {
        try database.dashboardSummary(window: window, sourceFilter: source, includeProjects: includeProjects, now: now)
    }
}

/// Dedicated WAL read-only actor backed by an independent `SQLITE_OPEN_READONLY` connection.
/// Completely decouples interactive UI reads (`24h` / `7d` / `30d`, tool filters, project views)
/// from `UsageMonitor.collect()` disk scanning and SQLite WAL commits.
public actor UsageDashboardReader {
    private let database: UsageDatabase

    public init(storageURL: URL, clock: @escaping @Sendable () -> Date = { .now }) throws {
        self.database = try UsageDatabase(readOnlyURL: storageURL, clock: clock)
    }

    public func dashboardSummary(
        window: UsageDashboardWindow = .hours24,
        source: UsageSource? = nil,
        includeProjects: Bool = false,
        now: Date = Date()
    ) throws -> UsageDashboardSummary {
        // Single read-only transaction guarantees one consistent WAL snapshot across all sub-queries
        // and immediately releases the WAL read-mark on commit.
        try database.execute("BEGIN")
        do {
            let summary = try database.dashboardSummary(
                window: window,
                sourceFilter: source,
                includeProjects: includeProjects,
                now: now
            )
            try? database.execute("COMMIT")
            return summary
        } catch {
            try? database.execute("ROLLBACK")
            throw error
        }
    }
}
