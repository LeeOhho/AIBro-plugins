import AIBroDomain
import Foundation
import SQLite3

/// Rolling or multi-day window for the declarative AI Usage dashboard and menu bar popover.
public enum UsageDashboardWindow: String, CaseIterable, Codable, Sendable {
    case hours24 = "24h"
    case days7 = "7d"
    case days30 = "30d"
    case days90 = "90d"
    case allTime = "all"

    public func interval(now: Date, calendar: Calendar = .current) -> (start: Date, end: Date) {
        switch self {
        case .allTime:
            return (Date(timeIntervalSince1970: 0), now)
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
        case .days90:
            let today = calendar.startOfDay(for: now)
            let start = calendar.date(byAdding: .day, value: -89, to: today) ?? now.addingTimeInterval(-90 * 86_400)
            return (start, now)
        }
    }
}

public struct UsageSpeedTrendPoint: Equatable, Sendable {
    public var label: String
    public var tokensPerSecond: Double

    public init(label: String, tokensPerSecond: Double) {
        self.label = label
        self.tokensPerSecond = tokensPerSecond
    }
}

public struct UsageHeatmapDay: Equatable, Sendable {
    public var dateKey: String
    public var label: String
    public var totalTokens: Int64
    public var requests: Int64
    public var level: Int

    public init(dateKey: String, label: String, totalTokens: Int64 = 0, requests: Int64 = 0, level: Int = 0) {
        self.dateKey = dateKey
        self.label = label
        self.totalTokens = totalTokens
        self.requests = requests
        self.level = level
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
    var cacheRead: Int64 = 0
    var cacheWrite: Int64 = 0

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
    var probe: UsageProbeData?
    var trendUnit: Calendar.Component = .day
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
    public var speedTrendPoints: [UsageSpeedTrendPoint]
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
        speedTrendPoints: [UsageSpeedTrendPoint] = [],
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
        self.speedTrendPoints = speedTrendPoints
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
    /// Reads only `usage_control.revision` and `usage_config` (skipping the 3-table `UNION ALL`
    /// future-timestamp scan and unused `roots` query) for sub-millisecond dashboard snapshots.
    func currentDataRevision() throws -> Int64 {
        try scalar("SELECT revision FROM usage_control WHERE id=1")
    }

    private func dashboardStatus() throws -> (revision: Int64, sources: [UsageSourceStatus]) {
        let revision = try currentDataRevision()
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
        let sources = UsageSource.allCases.map {
            configBySource[$0.rawValue] ?? UsageSourceStatus(source: $0)
        }
        return (revision, sources)
    }

    /// O(1) probe: returns `true` only if the user explicitly excluded a duplicate Codex copy.
    /// When `false` (the 99.9% case), `.hours24` queries hit `usage_events` directly without
    /// evaluating `usage_selected_events`'s per-row correlated `usage_membership` subqueries.
    private func hasExcludedFileSelections() throws -> Bool {
        let stmt = try prepare("SELECT 1 FROM usage_file_selection WHERE included=0 LIMIT 1")
        defer { sqlite3_finalize(stmt) }
        return sqlite3_step(stmt) == SQLITE_ROW
    }

    /// Compress the axis, never the accounting interval. The host allows at most
    /// 120 points. Labels and bucket boundaries follow the same local calendar.
    /// Full local calendar weeks begin on Monday. Clip both boundary weeks before assigning rollups.
    private func weeklyAxis(from first: Date, through now: Date, calendar: Calendar) -> [UsageTrendBucket]? {
        var iso = calendar
        iso.firstWeekday = 2
        let last = calendar.startOfDay(for: now)
        var date = calendar.startOfDay(for: first)
        var buckets: [UsageTrendBucket] = []
        func label(_ d: Date) -> String { "\(iso.component(.month, from: d))/\(iso.component(.day, from: d))" }
        while date <= last {
            guard buckets.count < 120, let next = iso.dateInterval(of: .weekOfYear, for: date)?.end,
                  next > date, let end = iso.date(byAdding: .day, value: -1, to: next) else { return nil }
            let right = min(last, end)
            let title = right == date ? label(date) : "\(label(date)) – \(label(right))"
            buckets.append(UsageTrendBucket(start: date, label: label(date), tooltipPrefix: title))
            date = next
        }
        return buckets.count >= 2 ? buckets : nil
    }

    private func earliestReading(now: Date, source: UsageSource?) throws -> Date {
        let condition = " WHERE source<>?" + (source == nil ? "" : " AND source=?")
        let args = [UsageSource.cindy.rawValue] + (source.map { [$0.rawValue] } ?? [])
        let statement = try prepare("""
            SELECT MIN(oldest) FROM (
                SELECT MIN(bucket) oldest FROM usage_model_rollups \(condition)
                UNION ALL SELECT MIN(bucket) FROM usage_token_archive \(condition))
            """, args + args)
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else { throw UsageReadError.storage }
        return sqlite3_column_type(statement, 0) == SQLITE_NULL ? now : min(now, Date(timeIntervalSince1970: sqlite3_column_double(statement, 0)))
    }

    private func lifetimeAxis(now: Date, calendar: Calendar, first: Date, useWeeks: Bool) throws
        -> (Calendar.Component, [UsageTrendBucket]) {
        if useWeeks, (calendar.dateComponents([.day], from: calendar.startOfDay(for: first), to: now).day ?? 0) >= 30,
           let weeks = weeklyAxis(from: first, through: now, calendar: calendar) { return (.weekOfYear, weeks) }
        for unit in [Calendar.Component.day, .month, .year] {
            guard let start = calendar.dateInterval(of: unit, for: first)?.start,
                  let end = calendar.dateInterval(of: unit, for: now)?.start,
                  let distance = calendar.dateComponents([unit], from: start, to: end).value(for: unit),
                  distance < 120 else { continue }
            var buckets: [UsageTrendBucket] = []
            for offset in stride(from: max(1, distance), through: 0, by: -1) {
                guard let date = calendar.date(byAdding: unit, value: -offset, to: end) else { throw UsageReadError.storage }
                let parts = calendar.dateComponents([.year, .month, .day], from: date)
                let y = parts.year ?? 0, m = parts.month ?? 0, d = parts.day ?? 0
                let label: String, title: String
                switch unit {
                case .year: label = String(y); title = label
                case .month: label = String(format: "%02d/%02d", y % 100, m); title = String(format: "%04d-%02d", y, m)
                default: label = "\(m)/\(d)"; title = String(format: "%04d-%02d-%02d", y, m, d)
                }
                buckets.append(UsageTrendBucket(start: date, label: label, tooltipPrefix: title))
            }
            return (unit, buckets)
        }
        throw UsageReadError.storage
    }

    /// Fast aggregated query tailored for the declarative UI and grouped menu bar popover.
    /// For `.hours24`, queries exact rolling 24 hours (direct `usage_events` fast-path when no
    /// excluded file copies exist) across 24 equal-width 60-minute slices; for `.days7` / `.days30`
    /// / `.days90`, queries `usage_model_rollups` so sealed history (up to 92 days) is included seamlessly.
    func dashboardSummary(
        window: UsageDashboardWindow,
        sourceFilter: UsageSource? = nil,
        includeProjects: Bool = false,
        now: Date,
        calendar: Calendar = .current,
        probeDay: Date? = nil
    ) throws -> UsageDashboardSummary {
        let status = try dashboardStatus()
        let revision = status.revision
        let bounds = window.interval(now: now, calendar: calendar)
        let historyFloor = Self.historyStart(now)
        // Only the opt-in instrument uses a local civil day. Analysis and old hosts stay rolling.
        let day = window == .hours24 ? probeDay.flatMap { calendar.dateInterval(of: .day, for: $0) } : nil
        let startTs = window == .allTime ? 0 : max(historyFloor, (day?.start ?? bounds.start).timeIntervalSince1970)
        let first = try (probeDay != nil || window == .allTime) ? earliestReading(now: now, source: sourceFilter) : now
        let cutoff = min(now.timeIntervalSince1970, day?.end.timeIntervalSince1970 ?? .infinity)
        let endTs = probeDay == nil ? now.timeIntervalSince1970 + 0.001 : cutoff.nextDown
        let hasExcludedFiles = (window == .hours24 && day == nil) ? (try hasExcludedFileSelections()) : false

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

        // Rolling hours, actual hours in a civil day, or local days.
        var buckets: [UsageTrendBucket] = []
        var dayStarts: [Double] = []
        var dayKeys: [String] = []
        var nextDayBoundary: Double = 0
        let rolling24StartTs = (day?.start ?? bounds.start).timeIntervalSince1970

        var trendUnit: Calendar.Component = .day
        switch window {
        case .allTime:
            (trendUnit, buckets) = try lifetimeAxis(now: now, calendar: calendar, first: first, useWeeks: probeDay != nil)
            dayStarts = buckets.map(\.start.timeIntervalSince1970)
            nextDayBoundary = now.timeIntervalSince1970 + 0.001
        case .hours24:
            trendUnit = .hour
            let count = day.map { Int(ceil($0.duration / 3_600)) } ?? 24
            buckets.reserveCapacity(count)
            for idx in 0..<count {
                let sliceStart = rolling24StartTs + Double(idx) * 3_600.0
                let sliceEnd = min(sliceStart + 3_600.0, day?.end.timeIntervalSince1970 ?? .infinity)
                let startDate = Date(timeIntervalSince1970: sliceStart)
                let endDate = Date(timeIntervalSince1970: day != nil && cutoff > sliceStart ? min(sliceEnd, cutoff) : sliceEnd)
                let startComps = calendar.dateComponents([.hour, .minute], from: startDate)
                let endComps = calendar.dateComponents([.hour, .minute], from: endDate)
                let label = String(format: "%02d", (day == nil ? endComps : startComps).hour ?? 0)
                let tip = String(
                    format: "%02d:%02d–%02d:%02d",
                    startComps.hour ?? 0, startComps.minute ?? 0,
                    endComps.hour ?? 0, endComps.minute ?? 0
                )
                buckets.append(UsageTrendBucket(start: startDate, label: label, tooltipPrefix: tip))
            }
        case .days7, .days30, .days90:
            let dayCount = switch window {
            case .days7: 7
            case .days30: 30
            case .days90: 90
            case .hours24, .allTime: 1
            }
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
                let label = String(format: "%d/%d", m, d)
                let tip = label
                buckets.append(UsageTrendBucket(start: day, label: label, tooltipPrefix: tip))
                dayStarts.append(day.timeIntervalSince1970)
                dayKeys.append(String(format: "%04d-%02d-%02d", y, m, d))
            }
            if window == .days90, probeDay != nil,
               let weeks = weeklyAxis(from: bounds.start, through: now, calendar: calendar) {
                buckets = weeks
                dayStarts = weeks.map(\.start.timeIntervalSince1970)
                trendUnit = .weekOfYear
            }
            nextDayBoundary = (calendar.date(byAdding: .day, value: 1, to: today) ?? today.addingTimeInterval(86_400)).timeIntervalSince1970
        }

        // Rollups are keyed to the start of a quarter. At the open right edge, only
        // contributions timestamped before this snapshot belong in the current bucket.
        let partial = floor(cutoff / 900) * 900
        let beyond = probeDay != nil && cutoff > partial && cutoff > startTs
            ? try excludedAtCutoff(cutoff, end: partial + 900) : [:]
        var probe = probeDay.map { _ in UsageProbeData(calendar: calendar, count: buckets.count, hourly: day != nil, first: first) }
        let statement: OpaquePointer
        if window == .hours24 && day == nil {
            let sourceTable = hasExcludedFiles ? "usage_selected_events" : "usage_events"
            statement = try prepare("""
                SELECT source, model, CAST((ts - ?) / 3600 AS INTEGER) AS bidx,
                       SUM(input), SUM(output), SUM(cache_read), SUM(cache_write),
                       SUM(COALESCE(reasoning, 0)), SUM(CASE WHEN reasoning IS NOT NULL THEN 1 ELSE 0 END), COUNT(*)
                FROM \(sourceTable)
                WHERE ts >= ? AND ts <= ? AND source <> ?
                GROUP BY source, model, bidx
                """, [String(rolling24StartTs), String(startTs), String(endTs), UsageSource.cindy.rawValue])
        } else if window == .allTime {
            // Hot and archived events are disjoint. A late arrival may share a
            // bucket, so both contributions must go through the same accumulator.
            let columns = "source,model,bucket,input,output,cache_read,cache_write,reasoning,known,n"
            statement = try prepare("""
                SELECT \(columns) FROM usage_model_rollups WHERE bucket<=? AND source<>?
                UNION ALL
                SELECT \(columns) FROM usage_token_archive WHERE bucket<=? AND source<>?
                """, [String(endTs), UsageSource.cindy.rawValue, String(endTs), UsageSource.cindy.rawValue])
        } else {
            let startBucket = floor(startTs / 900.0) * 900.0
            let endBucket = floor(endTs / 900.0) * 900.0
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
            let remove = bucketColumn == partial ? beyond[.init(source: source, model: model)] : nil
            func adjusted(_ i: Int32) -> Int64 {
                let amount = sqlite3_column_int64(statement, i)
                guard let remove, amount >= 0 else { return amount }
                return max(0, amount - remove[Int(i) - 3])
            }
            let input = adjusted(3), output = adjusted(4)
            let cacheRead = adjusted(5), cacheWrite = adjusted(6)
            let reasoning = adjusted(7), known = adjusted(8)
            let count = adjusted(9)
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
            let index: Int?
            if window == .hours24 {
                index = day == nil ? min(buckets.count - 1, max(0, Int(bucketColumn)))
                    : Int(floor((bucketColumn - rolling24StartTs) / 3_600))
            } else {
                index = Self.localDayIndex(for: bucketColumn, dayStarts: dayStarts, upperBound: nextDayBoundary)
            }
            if let idx = index, buckets.indices.contains(idx) {
                buckets[idx].totalTokens &+= total
                buckets[idx].inputTokens &+= posInput
                buckets[idx].outputTokens &+= posOutput
                buckets[idx].requests &+= max(0, count)
                buckets[idx].cacheRead &+= max(0, cacheRead)
                buckets[idx].cacheWrite &+= max(0, cacheWrite)
                probe?.include(source: source, model: model, total: total, requests: count, at: idx,
                               offset: bucketColumn - buckets[idx].start.timeIntervalSince1970)
            }
        }

        // Single-pass indexed speed telemetry: computes per-tool/model speed AND labeled chronological speedTrend together.
        let hourLabels = (window == .hours24) ? buckets.map(\.tooltipPrefix) : []
        let speedTelemetry = try window == .allTime ? DashboardSpeedTelemetry() : dashboardSpeedTelemetry(
            window: window,
            sourceFilter: sourceFilter,
            startTs: startTs,
            endTs: endTs,
            rolling24StartTs: rolling24StartTs,
            hourLabels: hourLabels,
            dayStarts: dayStarts,
            dayKeys: dayKeys,
            nextDayBoundary: nextDayBoundary
        )
        let speedBySourceModel = speedTelemetry.bySourceModel
        let speedByModel = speedTelemetry.byModel
        let overallSpeed = speedTelemetry.overall
        let speedTrendPoints = speedTelemetry.trendPoints
        let speedTrend = speedTrendPoints.map(\.tokensPerSecond)

        // Equal-length preceding period total for factual period-over-period delta
        if probe != nil, window != .days90, window != .allTime {
            probe?.previous = try probeComparison(buckets: buckets, calendar: calendar, hourly: day != nil,
                                                  now: now, sourceFilter: sourceFilter, historyFloor: historyFloor)
        }
        let previousPeriodTotalTokens = probe != nil ? nil : try previousPeriodTotal(
            window: window,
            sourceFilter: sourceFilter,
            currentStartTs: startTs,
            historyFloor: historyFloor,
            hasExcludedFiles: hasExcludedFiles
        )

        // On-demand project breakdown (O(1) EXISTS check in default Tools view; full aggregation only in Projects view)
        let projects: [UsageProjectSummaryRow]
        let hasProjects: Bool
        if probe != nil || window == .allTime {
            projects = []
            hasProjects = false
        } else if includeProjects {
            projects = try projectBreakdown(
                window: window,
                sourceFilter: sourceFilter,
                startTs: startTs,
                endTs: endTs,
                hasExcludedFiles: hasExcludedFiles
            )
            hasProjects = !projects.isEmpty
        } else {
            projects = []
            hasProjects = try hasProjectAttribution(
                window: window,
                sourceFilter: sourceFilter,
                startTs: startTs,
                endTs: endTs,
                hasExcludedFiles: hasExcludedFiles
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

        var result = UsageDashboardSummary(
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
            speedTrendPoints: speedTrendPoints,
            trendBuckets: buckets,
            models: modelRows,
            tools: toolRows,
            projects: projects,
            hasProjects: hasProjects,
            sources: status.sources,
            roots: []
        )
        result.probe = probe
        result.trendUnit = trendUnit
        return result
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
        var trendPoints: [UsageSpeedTrendPoint] = []
    }

    /// Single-pass indexed scan over `usage_speed` (via `usage_speed_time`) + `usage_speed_rollups`
    /// that simultaneously builds per-source/model aggregates and the labeled chronological `speedTrendPoints` curve.
    private func dashboardSpeedTelemetry(
        window: UsageDashboardWindow,
        sourceFilter: UsageSource?,
        startTs: Double,
        endTs: Double,
        rolling24StartTs: Double,
        hourLabels: [String],
        dayStarts: [Double],
        dayKeys: [String],
        nextDayBoundary: Double
    ) throws -> DashboardSpeedTelemetry {
        struct SpeedBucket {
            var label: String
            var output: Int64 = 0
            var decodeMs: Int64 = 0
            var tps: Double? {
                guard decodeMs > 0, output > 0 else { return nil }
                return Double(output) / (Double(decodeMs) / 1_000.0)
            }
        }

        var result = DashboardSpeedTelemetry()
        var trendBuckets: [String: SpeedBucket] = [:]
        var samplePoints: [UsageSpeedTrendPoint] = []
        samplePoints.reserveCapacity(64)
        var dayCursor = 0
        let hourKeys = (0..<max(24, hourLabels.count)).map { String(format: "%02d", $0) }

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

        @inline(__always)
        func shortDayLabel(_ dayKey: String) -> String {
            dayKey.count == 10 ? String(dayKey.dropFirst(5)) : dayKey
        }

        let detailSourceClause = sourceFilter == nil ? "" : " AND source = ?"
        var detailArgs = [String(startTs), String(endTs)]
        if let sourceFilter { detailArgs.append(sourceFilter.rawValue) }
        // Single extraction of `firstTokenMilliseconds` (checked via SQLITE_NULL) eliminates 2 redundant
        // `json_extract` evaluations per row compared to CASE WHEN ... IS NULL THEN ... ELSE ... END.
        let detailStmt = try prepare("""
            SELECT source, ts, json_extract(state,'$.model'),
                   json_extract(state,'$.outputTokens'),
                   json_extract(state,'$.decodeMilliseconds'),
                   json_extract(state,'$.firstTokenMilliseconds')
            FROM usage_speed
            WHERE ts >= ? AND ts <= ?\(detailSourceClause)
            ORDER BY ts ASC
            """, detailArgs)
        defer { sqlite3_finalize(detailStmt) }

        while sqlite3_step(detailStmt) == SQLITE_ROW {
            let source = text(detailStmt, 0)
            let ts = sqlite3_column_double(detailStmt, 1)
            let model = text(detailStmt, 2)
            let output = sqlite3_column_int64(detailStmt, 3)
            let decodeMs = sqlite3_column_int64(detailStmt, 4)
            let hasTTFT = sqlite3_column_type(detailStmt, 5) != SQLITE_NULL
            let ttft = hasTTFT ? sqlite3_column_int64(detailStmt, 5) : 0
            let ttftCount: Int64 = hasTTFT ? 1 : 0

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
            let sampleTPS = Double(output) / (Double(decodeMs) / 1_000.0)

            let key: String
            let label: String
            if window == .hours24 {
                let idx = min(hourKeys.count - 1, max(0, Int(floor((ts - rolling24StartTs) / 3_600.0))))
                key = hourKeys[idx]
                if idx < hourLabels.count {
                    let full = hourLabels[idx]
                    label = full.count >= 5 ? String(full.prefix(5)) : full
                } else {
                    label = "\(key):00"
                }
            } else if !dayStarts.isEmpty && ts >= dayStarts[0] && ts < nextDayBoundary {
                // Rows arrive in `ts ASC` order via `usage_speed_time`; advance cursor in O(1) amortized.
                while dayCursor + 1 < dayStarts.count && ts >= dayStarts[dayCursor + 1] {
                    dayCursor += 1
                }
                key = dayKeys[dayCursor]
                label = shortDayLabel(key)
            } else {
                key = Self.speedDayKey(Date(timeIntervalSince1970: ts))
                label = shortDayLabel(key)
            }
            samplePoints.append(UsageSpeedTrendPoint(label: label, tokensPerSecond: sampleTPS))
            var bucket = trendBuckets[key] ?? SpeedBucket(label: label)
            bucket.output &+= output
            bucket.decodeMs &+= decodeMs
            trendBuckets[key] = bucket
        }

        if window != .hours24 {
            let startDay = Self.speedDayKey(Date(timeIntervalSince1970: startTs))
            let rollupSourceClause = sourceFilter == nil ? "" : " AND source = ?"
            var rollupArgs = [startDay]
            if let sourceFilter { rollupArgs.append(sourceFilter.rawValue) }
            let rollupStmt = try prepare("""
                SELECT source, day, model, output, decode, ttft_sum, ttft_count, samples
                FROM usage_speed_rollups
                WHERE day >= ?\(rollupSourceClause)
                ORDER BY day ASC
                """, rollupArgs)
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
                var bucket = trendBuckets[day] ?? SpeedBucket(label: shortDayLabel(day))
                bucket.output &+= output
                bucket.decodeMs &+= decodeMs
                trendBuckets[day] = bucket
            }
        }

        let maxTrendPoints = (window == .days90) ? 90 : (window == .days30 ? 30 : 24)
        let bucketedSeries: [UsageSpeedTrendPoint] = trendBuckets.keys.sorted().compactMap { key in
            guard let bucket = trendBuckets[key], let tps = bucket.tps else { return nil }
            return UsageSpeedTrendPoint(label: bucket.label, tokensPerSecond: tps)
        }
        if bucketedSeries.count >= 2 {
            result.trendPoints = Array(bucketedSeries.suffix(maxTrendPoints))
        } else if samplePoints.count >= 2 {
            result.trendPoints = Array(samplePoints.suffix(60))
        }
        return result
    }

    private func hasProjectAttribution(
        window: UsageDashboardWindow,
        sourceFilter: UsageSource?,
        startTs: Double,
        endTs: Double,
        hasExcludedFiles: Bool
    ) throws -> Bool {
        var args: [String]
        let sql: String
        if window == .hours24 {
            args = [String(startTs), String(endTs), UsageSource.cindy.rawValue]
            if let sourceFilter { args.append(sourceFilter.rawValue) }
            if hasExcludedFiles {
                let sourceClause = sourceFilter == nil ? "" : " AND source = ?"
                sql = """
                    SELECT 1 FROM usage_selected_events
                    WHERE ts >= ? AND ts <= ? AND source <> ?\(sourceClause) AND project <> ''
                    LIMIT 1
                    """
            } else {
                let sourceClause = sourceFilter == nil ? "" : " AND e.source = ?"
                sql = """
                    SELECT 1 FROM usage_events e
                    INNER JOIN usage_annotations a ON e.source = a.source AND e.id = a.id
                    WHERE e.ts >= ? AND e.ts <= ? AND e.source <> ?\(sourceClause)
                      AND a.project IS NOT NULL AND a.project <> ''
                    LIMIT 1
                    """
            }
        } else {
            let sourceClause = sourceFilter == nil ? "" : " AND source = ?"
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
        endTs: Double,
        hasExcludedFiles: Bool
    ) throws -> [UsageProjectSummaryRow] {
        var args: [String]
        let sql: String
        if window == .hours24 {
            args = [String(startTs), String(endTs), UsageSource.cindy.rawValue]
            if let sourceFilter { args.append(sourceFilter.rawValue) }
            if hasExcludedFiles {
                let sourceClause = sourceFilter == nil ? "" : " AND source = ?"
                sql = """
                    SELECT project, SUM(input), SUM(output), SUM(cache_read), SUM(cache_write),
                           SUM(COALESCE(reasoning, 0)), SUM(CASE WHEN reasoning IS NOT NULL THEN 1 ELSE 0 END), COUNT(*)
                    FROM usage_selected_events
                    WHERE ts >= ? AND ts <= ? AND source <> ?\(sourceClause) AND project <> ''
                    GROUP BY project
                    """
            } else {
                let sourceClause = sourceFilter == nil ? "" : " AND e.source = ?"
                sql = """
                    SELECT a.project, SUM(e.input), SUM(e.output), SUM(e.cache_read), SUM(e.cache_write),
                           SUM(COALESCE(e.reasoning, 0)), SUM(CASE WHEN e.reasoning IS NOT NULL THEN 1 ELSE 0 END), COUNT(*)
                    FROM usage_events e
                    INNER JOIN usage_annotations a ON e.source = a.source AND e.id = a.id
                    WHERE e.ts >= ? AND e.ts <= ? AND e.source <> ?\(sourceClause)
                      AND a.project IS NOT NULL AND a.project <> ''
                    GROUP BY a.project
                    """
            }
        } else {
            let sourceClause = sourceFilter == nil ? "" : " AND source = ?"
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
        historyFloor: Double,
        hasExcludedFiles: Bool
    ) throws -> Int64? {
        // Retention holds 92 days; there is no full preceding 90-day baseline to compare against.
        guard window != .days90, window != .allTime else { return nil }
        let spanSeconds: Double = switch window {
        case .hours24: 86_400
        case .days7: 7 * 86_400
        case .days30: 30 * 86_400
        case .days90: 90 * 86_400
        case .allTime: 0
        }
        let prevStart = max(historyFloor, currentStartTs - spanSeconds)
        let prevEnd = currentStartTs
        guard prevStart < prevEnd else { return nil }

        let sourceClause = sourceFilter == nil ? "" : " AND source = ?"
        var args: [String]
        let sql: String
        if window == .hours24 {
            let sourceTable = hasExcludedFiles ? "usage_selected_events" : "usage_events"
            args = [String(prevStart), String(prevEnd), UsageSource.cindy.rawValue]
            if let sourceFilter { args.append(sourceFilter.rawValue) }
            sql = """
                SELECT COALESCE(SUM(input + output), 0)
                FROM \(sourceTable)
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

    /// Aggregates a 13-week (91-day) local-calendar activity heatmap directly from `usage_model_rollups`
    /// with DST-safe binary search and adaptive 4-level quantile intensity scoring.
    func dailyHeatmap(
        days: Int = 91,
        sourceFilter: UsageSource? = nil,
        now: Date,
        calendar: Calendar = .current
    ) throws -> [UsageHeatmapDay] {
        let dayCount = max(7, min(371, days))
        let today = calendar.startOfDay(for: now)
        var cells: [UsageHeatmapDay] = []
        var dayStarts: [Double] = []
        cells.reserveCapacity(dayCount)
        dayStarts.reserveCapacity(dayCount)

        for offset in stride(from: dayCount - 1, through: 0, by: -1) {
            let day = calendar.date(byAdding: .day, value: -offset, to: today) ?? today
            let comps = calendar.dateComponents([.year, .month, .day], from: day)
            let y = comps.year ?? 1970
            let m = comps.month ?? 1
            let d = comps.day ?? 1
            let dateKey = String(format: "%04d-%02d-%02d", y, m, d)
            let label = String(format: "%d/%d", m, d)
            cells.append(UsageHeatmapDay(dateKey: dateKey, label: label))
            dayStarts.append(day.timeIntervalSince1970)
        }
        let nextDayBoundary = (calendar.date(byAdding: .day, value: 1, to: today) ?? today.addingTimeInterval(86_400)).timeIntervalSince1970

        let historyFloor = Self.historyStart(now)
        let startTs = max(historyFloor, dayStarts[0])
        let startBucket = floor(startTs / 900.0) * 900.0
        let endBucket = floor(now.timeIntervalSince1970 / 900.0) * 900.0
        let sourceClause = sourceFilter == nil ? "" : " AND source = ?"
        var args = [String(startBucket), String(endBucket), UsageSource.cindy.rawValue]
        if let sourceFilter { args.append(sourceFilter.rawValue) }

        let stmt = try prepare("""
            SELECT bucket, SUM(input + output), SUM(n)
            FROM usage_model_rollups
            WHERE bucket >= ? AND bucket <= ? AND source <> ?\(sourceClause)
            GROUP BY bucket
            """, args)
        defer { sqlite3_finalize(stmt) }

        while true {
            try Task.checkCancellation()
            let code = sqlite3_step(stmt)
            if code == SQLITE_DONE { break }
            guard code == SQLITE_ROW else { throw UsageReadError.storage }
            let bucket = sqlite3_column_double(stmt, 0)
            let total = max(0, sqlite3_column_int64(stmt, 1))
            let reqs = max(0, sqlite3_column_int64(stmt, 2))
            guard total > 0 || reqs > 0 else { continue }
            if let idx = Self.localDayIndex(for: bucket, dayStarts: dayStarts, upperBound: nextDayBoundary) {
                cells[idx].totalTokens &+= total
                cells[idx].requests &+= reqs
            }
        }

        // Compute adaptive 4-level intensity so a single outlier spike day never flattens normal activity.
        let activeTotals = cells.map(\.totalTokens).filter { $0 > 0 }.sorted()
        guard !activeTotals.isEmpty else { return cells }

        if activeTotals.count >= 4 {
            let n = activeTotals.count
            let q25 = activeTotals[(n - 1) / 4]
            let q50 = activeTotals[(n - 1) / 2]
            let q75 = activeTotals[((n - 1) * 3) / 4]
            for i in cells.indices where cells[i].totalTokens > 0 {
                let v = cells[i].totalTokens
                if v <= q25 { cells[i].level = 1 }
                else if v <= q50 { cells[i].level = 2 }
                else if v <= q75 { cells[i].level = 3 }
                else { cells[i].level = 4 }
            }
        } else if let peak = activeTotals.last, peak > 0 {
            let logPeak = log1p(Double(peak))
            for i in cells.indices where cells[i].totalTokens > 0 {
                let ratio = logPeak > 0 ? log1p(Double(cells[i].totalTokens)) / logPeak : 1.0
                if ratio <= 0.25 { cells[i].level = 1 }
                else if ratio <= 0.50 { cells[i].level = 2 }
                else if ratio <= 0.75 { cells[i].level = 3 }
                else { cells[i].level = 4 }
            }
        }
        return cells
    }
}

/// Revisions increase within a database. An invalidation separates outstanding reads
/// from the next collection, including when the selected day changed without a write.
package struct UsageDashboardReadState {
    package private(set) var epoch: Int64 = 0
    package private(set) var revision: Int64?
    package private(set) var checkedAt: Date = .distantPast

    package init() {}

    package mutating func invalidate() {
        epoch &+= 1
        revision = nil
        checkedAt = .distantPast
    }

    package mutating func accept(_ value: Int64, epoch request: Int64, now: Date = .now) -> Bool {
        guard request == epoch, value >= (revision ?? 0) else { return false }
        revision = value
        checkedAt = now
        return true
    }

    package func canPublish(_ summary: UsageDashboardSummary, window: UsageDashboardWindow) -> Bool {
        summary.window == window && summary.sourceFilter == nil && revision == summary.dataRevision
    }
}

package struct UsageHeatmapSnapshot: Sendable {
    package let days: [UsageHeatmapDay]
    package let revision: Int64
}

extension UsageDatabase {
    /// Keep the data and its revision on one SQLite snapshot, even during collection.
    func heatmapSnapshot(days: Int, source: UsageSource?, now: Date) throws -> UsageHeatmapSnapshot {
        try execute("BEGIN")
        do {
            let revision = try currentDataRevision()
            let values = try dailyHeatmap(days: days, sourceFilter: source, now: now)
            try execute("COMMIT")
            return UsageHeatmapSnapshot(days: values, revision: revision)
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }
}

extension UsageMonitor {
    package func heatmapSnapshot(days: Int, source: UsageSource?, now: Date) throws -> UsageHeatmapSnapshot {
        try database.heatmapSnapshot(days: days, source: source, now: now)
    }

    /// Returns a fast pre-aggregated rolling dashboard summary (default 24h) for declarative plugin UI rendering.
    public func dashboardSummary(
        window: UsageDashboardWindow = .hours24,
        source: UsageSource? = nil,
        includeProjects: Bool = false,
        now: Date = Date(),
        probeDay: Date? = nil
    ) throws -> UsageDashboardSummary {
        try database.dashboardSummary(window: window, sourceFilter: source, includeProjects: includeProjects, now: now, probeDay: probeDay)
    }

    /// Returns a 91-day (13-week) daily token activity heatmap from pre-aggregated `usage_model_rollups`.
    public func dailyHeatmap(
        days: Int = 91,
        source: UsageSource? = nil,
        now: Date = Date()
    ) throws -> [UsageHeatmapDay] {
        try database.dailyHeatmap(days: days, sourceFilter: source, now: now)
    }
}

/// Dedicated WAL read-only actor backed by an independent `SQLITE_OPEN_READONLY` connection.
/// Completely decouples interactive UI reads (`24h` / `7d` / `30d` / `90d`, tool filters, project views,
/// and 91-day heatmaps) from `UsageMonitor.collect()` disk scanning and SQLite WAL commits.
public actor UsageDashboardReader {
    private let database: UsageDatabase

    public init(storageURL: URL, clock: @escaping @Sendable () -> Date = { .now }) throws {
        self.database = try UsageDatabase(readOnlyURL: storageURL, clock: clock)
    }

    /// Ultra-fast (< 0.02ms) monotonic revision probe used by coordinator caches to avoid blind TTL misses.
    public func currentDataRevision() throws -> Int64 {
        try database.currentDataRevision()
    }

    public func dashboardSummary(
        window: UsageDashboardWindow = .hours24,
        source: UsageSource? = nil,
        includeProjects: Bool = false,
        now: Date = Date(),
        probeDay: Date? = nil
    ) throws -> UsageDashboardSummary {
        // Single read-only transaction guarantees one consistent WAL snapshot across all sub-queries
        // and immediately releases the WAL read-mark on commit.
        try database.execute("BEGIN")
        do {
            let summary = try database.dashboardSummary(
                window: window,
                sourceFilter: source,
                includeProjects: includeProjects,
                now: now,
                probeDay: probeDay
            )
            try database.execute("COMMIT")
            return summary
        } catch {
            try? database.execute("ROLLBACK")
            throw error
        }
    }

    public func dailyHeatmap(
        days: Int = 91,
        source: UsageSource? = nil,
        now: Date = Date()
    ) throws -> [UsageHeatmapDay] {
        try heatmapSnapshot(days: days, source: source, now: now).days
    }

    package func heatmapSnapshot(days: Int, source: UsageSource?, now: Date) throws -> UsageHeatmapSnapshot {
        try database.heatmapSnapshot(days: days, source: source, now: now)
    }
}
