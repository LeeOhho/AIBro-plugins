import AIBroDomain
import Foundation
import SQLite3

/// A transient projection of the same 15-minute rollups already used by the dashboard.
/// The series contain counts only. Point scrubbing never crosses the plug-in boundary.
struct UsageProbeData: Sendable {
    struct Pair: Hashable, Sendable {
        let source: UsageSource
        let model: String
    }

    let calendar: Calendar
    let count: Int
    let hourly: Bool
    var previous: [Int: Int64] = [:]
    private var values: [Pair: [Int64]] = [:]
    private var samples: [[Int64]]

    init(calendar: Calendar, count: Int, hourly: Bool) {
        self.calendar = calendar
        self.count = count
        self.hourly = hourly
        samples = hourly ? Array(repeating: [0, 0, 0, 0], count: count) : []
    }

    mutating func include(source: UsageSource, model: String, total: Int64, at index: Int, offset: Double) {
        guard total > 0 else { return }
        let key = Pair(source: source, model: model)
        let size = count
        values[key, default: Array(repeating: 0, count: size)][index] &+= total
        if hourly { samples[index][min(3, max(0, Int(offset / 900)))] &+= total }
    }

    private func shortTitle(_ raw: String) -> String {
        var text = ""
        for scalar in raw.unicodeScalars where !CharacterSet.controlCharacters.contains(scalar) {
            guard text.utf8.count + scalar.utf8.count <= 160 else { break }
            text.unicodeScalars.append(scalar)
        }
        return text.isEmpty ? "unknown" : text
    }

    private func breakdown(_ summary: UsageDashboardSummary, english: Bool) -> ([[String: Any]], [[String: Any]]) {
        let sources = summary.tools.map(\.source).filter { summary.sourceFilter == nil || $0 == summary.sourceFilter }
        let members = sources.map { ["id": $0.rawValue, "title": $0.title,
                                     "symbol": UsageDeclarativePresenter.toolSymbol(for: $0)] }
        let maxModels = min(64, 512 / max(1, sources.count))
        let grouped = summary.models.count > maxModels
        let models = summary.models.prefix(grouped ? maxModels - 1 : maxModels).map(\.model)
        var names = models.map(shortTitle)
        if grouped { names.append(english ? "Other models" : "其他模型") }
        let modelIDs = Dictionary(uniqueKeysWithValues: models.enumerated().map { ($1, $0) })
        let rowIDs = Dictionary(uniqueKeysWithValues: sources.enumerated().map { ($1, $0) })
        let columns = names.enumerated().map { ["id": "model.\($0)", "title": $1] }
        let dimensions: [[String: Any]] = [
            ["title": english ? "Tools" : "按工具", "members": members],
            ["title": english ? "Models" : "按模型", "members": columns]
        ]
        var matrix: [Int: [Int64]] = [:]
        for (pair, line) in values {
            guard let row = rowIDs[pair.source] else { continue }
            let column = modelIDs[pair.model] ?? models.count
            let cell = row * 64 + column
            if matrix[cell] == nil { matrix[cell] = line }
            else { for i in line.indices { matrix[cell]![i] &+= line[i] } }
        }
        let series: [[String: Any]] = matrix.keys.sorted().map {
            ["row": $0 / 64, "column": $0 % 64, "values": matrix[$0] ?? []]
        }
        return (dimensions, series)
    }

    func dateToken(_ date: Date, english: Bool = false, short: Bool = false) -> String {
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        let (y, m, d) = (c.year ?? 0, c.month ?? 0, c.day ?? 0)
        if short { return "\(m)/\(d)" }
        return english ? String(format: "%04d-%02d-%02d", y, m, d) : "\(y)年\(m)月\(d)日"
    }

    private func lifetimeRangeTitle(_ summary: UsageDashboardSummary, buckets: [UsageTrendBucket]) -> String {
        guard let first = buckets.first, let last = buckets.last else { return "" }
        switch summary.trendUnit {
        case .year:
            return first.label == last.label ? first.label : "\(first.label) – \(last.label)"
        case .month:
            let f = calendar.dateComponents([.year, .month], from: first.start)
            let l = calendar.dateComponents([.year, .month], from: last.start)
            let fy = f.year ?? 0, fm = f.month ?? 0
            let ly = l.year ?? 0, lm = l.month ?? 0
            if fy == ly {
                return fm == lm ? "\(fy)/\(fm)" : "\(fy)/\(fm) – \(lm)"
            }
            return String(format: "%02d/%d – %02d/%d", fy % 100, fm, ly % 100, lm)
        default:
            let fy = calendar.component(.year, from: first.start)
            let ly = calendar.component(.year, from: last.start)
            let startShort = dateToken(first.start, short: true)
            let endShort = dateToken(last.start, short: true)
            if fy == ly {
                return startShort == endShort ? startShort : "\(startShort) – \(endShort)"
            }
            return String(format: "%02d/%@ – %02d/%@", fy % 100, startShort, ly % 100, endShort)
        }
    }

    func payload(_ summary: UsageDashboardSummary, locale: String) -> [String: Any] {
        let english = locale.hasPrefix("en")
        let buckets = summary.trendBuckets
        let now = summary.generatedAt
        let start = buckets.first?.start ?? now
        let lifetime = summary.window == .allTime
        let title = lifetime ? lifetimeRangeTitle(summary, buckets: buckets)
            : hourly ? dateToken(start, english: english)
            : "\(dateToken(start, short: true)) – \(dateToken(now, short: true))"
        let (dimensions, series) = breakdown(summary, english: english)
        let labels = Dictionary(grouping: buckets, by: \.label)
        var points: [[String: Any]] = []
        var initial: String?
        for (index, bucket) in buckets.enumerated() {
            let id = "t\(Int(bucket.start.timeIntervalSince1970))"
            let label = hourly ? String(bucket.tooltipPrefix.prefix(5)) : bucket.label
            let tick = bucket.label
            let usesRawPrefix = hourly || (lifetime && summary.trendUnit != .day)
            var interval = usesRawPrefix ? bucket.tooltipPrefix : dateToken(bucket.start, english: english)
            if hourly, (labels[bucket.label]?.count ?? 0) > 1 {
                let minutes = calendar.timeZone.secondsFromGMT(for: bucket.start) / 60
                interval += String(format: " UTC%+03d:%02d", minutes / 60, abs(minutes % 60))
            }
            var point: [String: Any] = ["id": id, "label": label, "tick": tick, "title": interval, "value": bucket.totalTokens]
            if bucket.start > now {
                point["available"] = false
            } else {
                if hourly { point["samples"] = samples[index] }
                if let value = previous[index] { point["previous"] = value }
                if bucket.totalTokens > 0 { initial = id }
            }
            points.append(point)
        }
        let periods: [[String: Any]] = UsageDashboardWindow.allCases.map { window in
            let days = String(window.rawValue.dropLast())
            let text: String
            switch window {
            case .hours24: text = english ? "Today" : "今天"
            case .allTime: text = english ? "All" : "全部"
            default: text = english ? "\(days)d" : "\(days) 天"
            }
            return ["id": window == .hours24 ? "probe.day" : "window.\(window.rawValue)",
                    "title": text, "selected": window == summary.window]
        }
        let scale: String = switch summary.trendUnit {
        case .year: english ? "Year" : "年份"
        case .month: english ? "Month" : "月份"
        case .hour: english ? "Hour" : "小时"
        default: english ? "Day" : "日期"
        }
        let breakdownTitle: String = switch summary.trendUnit {
        case .year: english ? "Yearly breakdown" : "年度构成"
        case .month: english ? "Monthly breakdown" : "单月构成"
        case .hour: english ? "Hourly breakdown" : "分时构成"
        default: english ? "Daily breakdown" : "单日构成"
        }
        var data: [String: Any] = [
            "title": title, "groupID": hourly ? "hour" : summary.window.rawValue,
            "dataRevision": String(summary.dataRevision), "unit": "tokens",
            "scaleTitle": scale,
            "breakdownTitle": breakdownTitle,
            "points": points, "series": series, "dimensions": dimensions, "periods": periods
        ]
        data["initialPointID"] = initial ?? points.last(where: { $0["available"] == nil })?["id"]
        if !previous.isEmpty {
            data["comparisonTitle"] = hourly ? (english ? "Same hour yesterday" : "较前一天同一小时")
                : (english ? "Previous period" : "较上一周期")
        }
        if hourly {
            data["dates"] = Self.selectableDays(now: now, calendar: calendar).map { entry -> [String: Any] in
                ["id": entry.action, "title": dateToken(entry.date, english: english), "selected": entry.date == start]
            }
        }
        let metrics = summaryMetrics(summary, english: english)
        if !metrics.isEmpty {
            data["summaryMetrics"] = metrics
        }
        return data
    }

    /// Real, bounded KPI summary cards for Host v3.0.4+ `linkedProbe.summaryMetrics` (<= 4 items).
    private func summaryMetrics(_ summary: UsageDashboardSummary, english: Bool) -> [[String: Any]] {
        var out: [[String: Any]] = []
        let reqs = summary.totalRequests
        let toolCount = summary.tools.count
        let modelCount = summary.models.count
        let scopeSub = english
            ? "\(toolCount) \(toolCount == 1 ? "tool" : "tools") · \(modelCount) \(modelCount == 1 ? "model" : "models")"
            : "\(toolCount) 工具 · \(modelCount) 模型"
        out.append([
            "label": english ? "Requests" : "请求数",
            "value": UsageDeclarativePresenter.formatInteger(reqs),
            "subtitle": scopeSub,
            "tone": "neutral"
        ])

        let cacheRate = summary.totalTokens.cacheHitRate
        var cacheItem: [String: Any] = [
            "label": english ? "Cache Hit" : "缓存命中",
            "value": UsageDeclarativePresenter.formatPercent(cacheRate),
            "tone": (cacheRate ?? 0) >= 0.70 ? "success" : "neutral"
        ]
        if summary.totalTokens.cacheRead > 0 {
            let readStr = UsageDeclarativePresenter.formatCompactTokens(summary.totalTokens.cacheRead)
            cacheItem["subtitle"] = english ? "Read \(readStr)" : "读取 \(readStr)"
        }
        out.append(cacheItem)

        if let speed = summary.overallSpeed, let tps = speed.tokensPerSecond, tps.isFinite, tps > 0 {
            let rounded = UsageDeclarativePresenter.formatCompactTokens(max(1, Int64(tps.rounded())))
            var speedItem: [String: Any] = [
                "label": english ? "Decode" : "解码速度",
                "value": rounded,
                "unit": "tok/s",
                "tone": "neutral"
            ]
            if let ttft = speed.averageTTFTSeconds, ttft.isFinite, ttft > 0 {
                let sec = ttft >= 10.0 ? "\(Int(ttft.rounded()))" : String(format: "%.1f", ttft)
                speedItem["subtitle"] = english ? "TTFT \(sec)s" : "首字 \(sec)s"
            } else if speed.samples > 0 {
                let countStr = UsageDeclarativePresenter.formatInteger(speed.samples)
                speedItem["subtitle"] = english ? "\(countStr) timed" : "\(countStr) 次计时"
            }
            out.append(speedItem)
        } else if let reasoning = summary.totalTokens.reasoning, reasoning > 0 {
            let share = UsageDeclarativePresenter.formatShare(reasoning, of: summary.totalTokens.output)
            out.append([
                "label": english ? "Reasoning" : "推理输出",
                "value": UsageDeclarativePresenter.formatCompactTokens(reasoning),
                "subtitle": english ? "\(share) of output" : "占输出 \(share)",
                "tone": "neutral"
            ])
        } else {
            out.append([
                "label": english ? "Active Tools" : "活跃工具",
                "value": "\(toolCount)",
                "subtitle": english ? "\(modelCount) models" : "\(modelCount) 个模型",
                "tone": "neutral"
            ])
        }

        let inTotal = max(0, summary.totalTokens.input)
        let outTotal = max(0, summary.totalTokens.output)
        let inStr = UsageDeclarativePresenter.formatCompactTokens(inTotal)
        let outStr = UsageDeclarativePresenter.formatCompactTokens(outTotal)
        var ioItem: [String: Any] = [
            "label": english ? "In / Out" : "输入 / 输出",
            "value": "\(inStr) / \(outStr)",
            "tone": "neutral"
        ]
        if inTotal > 0, outTotal > 0 {
            let ratio = Double(inTotal) / Double(outTotal)
            let ratioStr = ratio >= 10 ? "\(Int(ratio.rounded())):1" : String(format: "%.1f:1", ratio)
            ioItem["subtitle"] = english ? "Ratio \(ratioStr)" : "比例 \(ratioStr)"
        } else if let delta = UsageDeclarativePresenter.formatPeriodDelta(
            current: summary.totalTokens.total,
            previous: summary.previousPeriodTotalTokens
        ) {
            ioItem["subtitle"] = english ? "vs prior \(delta)" : "较上期 \(delta)"
        } else if let reasoning = summary.totalTokens.reasoning, reasoning > 0 {
            let rStr = UsageDeclarativePresenter.formatCompactTokens(reasoning)
            ioItem["subtitle"] = english ? "Reasoning \(rStr)" : "推理 \(rStr)"
        }
        out.append(ioItem)
        return out
    }

    static func selectableDays(now: Date, calendar: Calendar) -> [(action: String, date: Date)] {
        let today = calendar.startOfDay(for: now)
        return (-89...0).compactMap { n in
            guard let date = calendar.date(byAdding: .day, value: n, to: today) else { return nil }
            let start = calendar.startOfDay(for: date)
            return ("date.\(Int(start.timeIntervalSince1970))", start)
        }
    }
}

extension UsageDashboardSummary {
    /// Resolve only options that the instrument can currently offer.
    public static func selectedDay(actionID: String, now: Date = .now, calendar: Calendar = .current) -> Date? {
        UsageProbeData.selectableDays(now: now, calendar: calendar).first { $0.action == actionID }?.date
    }
}

extension UsageDatabase {
    /// Compare only complete, matching local periods with observations in retained history.
    /// A skipped or repeated hour and a missing reference period are not zero readings.
    func probeComparison(buckets: [UsageTrendBucket], calendar: Calendar, hourly: Bool, now: Date,
                         sourceFilter: UsageSource?, historyFloor: Double) throws -> [Int: Int64] {
        let days = hourly ? 1 : buckets.count
        guard let start = buckets.first?.start, let previous = calendar.date(byAdding: .day, value: -days, to: start),
              previous.timeIntervalSince1970 >= historyFloor else { return [:] }
        if hourly {
            guard calendar.dateInterval(of: .day, for: start)?.duration == 86_400,
                  calendar.dateInterval(of: .day, for: previous)?.duration == 86_400 else { return [:] }
        }
        let sql = """
            SELECT bucket, SUM(input + output) FROM usage_model_rollups
            WHERE bucket >= ? AND bucket < ? AND source <> ?
            """ + (sourceFilter == nil ? "" : " AND source = ?") + " GROUP BY bucket ORDER BY bucket"
        var params = [String(previous.timeIntervalSince1970), String(start.timeIntervalSince1970), UsageSource.cindy.rawValue]
        if let sourceFilter { params.append(sourceFilter.rawValue) }
        let statement = try prepare(sql, params)
        defer { sqlite3_finalize(statement) }
        let limits = buckets.map { calendar.date(byAdding: .day, value: -days, to: $0.start) ?? start } + [start]
        var index = 0
        var totals: [Int: Int64] = [:]
        while true {
            try Task.checkCancellation()
            let code = sqlite3_step(statement)
            if code == SQLITE_DONE { break }
            guard code == SQLITE_ROW else { throw UsageReadError.storage }
            let t = sqlite3_column_double(statement, 0)
            while index + 1 < buckets.count && limits[index + 1].timeIntervalSince1970 <= t { index += 1 }
            guard let end = calendar.date(byAdding: hourly ? .hour : .day, value: 1, to: buckets[index].start),
                  end <= now else { continue }
            totals[index, default: 0] &+= sqlite3_column_int64(statement, 1)
        }
        return totals
    }
}
