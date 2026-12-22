import AIBroDomain
import CryptoKit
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
    let first: Date
    var previous: [Int: Int64] = [:]
    private var requests: [UsageSource: [Int64]] = [:]
    private var values: [Pair: [Int64]] = [:]
    private var samples: [[Int64]]

    init(calendar: Calendar, count: Int, hourly: Bool, first: Date) {
        self.first = calendar.startOfDay(for: first)
        self.calendar = calendar
        self.count = count
        self.hourly = hourly
        samples = hourly ? Array(repeating: [0, 0, 0, 0], count: count) : []
    }

    mutating func include(source: UsageSource, model: String, total: Int64, requests n: Int64, at index: Int, offset: Double) {
        let size = count
        if n > 0 { requests[source, default: Array(repeating: 0, count: size)][index] += n }
        guard total > 0 else { return }
        let key = Pair(source: source, model: model)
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

    private func breakdown(_ summary: UsageDashboardSummary, english: Bool, local: Bool) -> ([[String: Any]], [[String: Any]]) {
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
        let columns = names.enumerated().map { index, title -> [String: String] in
            guard local else { return ["id":"model.\(index)", "title":title] }
            guard models.indices.contains(index) else { return ["id":"other","title":title] }
            let key = SHA256.hash(data: Data(models[index].utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
            return ["id":"model." + key, "title":title]
        }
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
        case .weekOfYear:
            return "\(dateToken(first.start, short: true)) – \(dateToken(summary.generatedAt, short: true))"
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

    func payload(_ summary: UsageDashboardSummary, locale: String, local: Bool = false, menu: Bool = false) -> [String: Any] {
        let english = locale.hasPrefix("en")
        let buckets = summary.trendBuckets
        let now = summary.generatedAt
        let start = buckets.first?.start ?? now
        let lifetime = summary.window == .allTime
        let acrossYears = !calendar.isDate(start, equalTo: now, toGranularity: .year)
        let title = local && !hourly && acrossYears
            ? dateToken(start, english: english) + " – " + dateToken(now, english: english)
            : lifetime ? lifetimeRangeTitle(summary, buckets: buckets)
            : hourly ? dateToken(start, english: english)
            : "\(dateToken(start, short: true)) – \(dateToken(now, short: true))"
        let (dimensions, series) = breakdown(summary, english: english, local: local)
        let labels = Dictionary(grouping: buckets, by: \.label)
        var points: [[String: Any]] = []
        var initial: String?
        for (index, bucket) in buckets.enumerated() {
            let id = "t\(Int(bucket.start.timeIntervalSince1970))"
            let label = hourly ? String(bucket.tooltipPrefix.prefix(5)) : bucket.label
            let tick = bucket.label
            let usesRawPrefix = hourly || summary.trendUnit == .weekOfYear || (lifetime && summary.trendUnit != .day)
            var interval = usesRawPrefix ? bucket.tooltipPrefix : dateToken(bucket.start, english: english)
            if hourly, (labels[bucket.label]?.count ?? 0) > 1 {
                let minutes = calendar.timeZone.secondsFromGMT(for: bucket.start) / 60
                interval += String(format: " UTC%+03d:%02d", minutes / 60, abs(minutes % 60))
            }
            var point: [String: Any] = ["id": id, "label": label, "tick": tick, "title": interval, "value": bucket.totalTokens]
            let tracked = bucket.totalTokens > 0 || bucket.requests > 0
            if local { point["hasRecord"] = tracked }
            if bucket.start > now || (local && bucket.start == now && !tracked) {
                point["available"] = false
            } else {
                if !local && hourly { point["samples"] = samples[index] }
                if !local, let value = previous[index] { point["previous"] = value }
                if local ? tracked : bucket.totalTokens > 0 {
                    initial = id
                    let active = Set(values.compactMap { pair, counts in counts[index] > 0 ? pair.source : nil })
                    point["summaryMetrics"] = metrics(tokens: UsageTokens(input: bucket.inputTokens,
                        output: bucket.outputTokens, cacheRead: bucket.cacheRead, cacheWrite: bucket.cacheWrite),
                        requests: bucket.requests, tools: active.count, english: english,
                        local: local, index: index, sourceFilter: summary.sourceFilter)
                }
            }
            points.append(point)
        }
        let periods: [[String: Any]] = UsageDashboardWindow.allCases.filter { window in
            menu || !local || offers(window, now: now) || window == summary.window
        }.map { window in
            let days = String(window.rawValue.dropLast())
            let text: String
            switch window {
            case .hours24: text = english ? "Today" : "今天"
            case .allTime: text = english ? "All" : "全部"
            default: text = english ? "\(days)d" : "\(days) 天"
            }
            return ["id": menu ? window.menuActionID : window.probeActionID, "title": text, "selected": window == summary.window]
        }
        let scale: String = switch summary.trendUnit {
        case .weekOfYear: english ? "Week" : "周"
        case .year: english ? "Year" : "年份"
        case .month: english ? "Month" : "月份"
        case .hour: english ? "Hour" : "小时"
        default: english ? "Day" : "日期"
        }
        let breakdownTitle = english ? "Usage breakdown" : "用量构成"
        var data: [String: Any] = [
            "title": title, "groupID": local ? summary.window.rawValue + "." + String(Int(start.timeIntervalSince1970))
                : hourly ? "hour" : summary.window.rawValue,
            "initialSelectionMode": "range",
            "dataRevision": String(summary.dataRevision), "unit": "tokens",
            "scaleTitle": scale,
            "breakdownTitle": breakdownTitle,
            "points": points, "series": series, "dimensions": dimensions, "periods": periods
        ]
        data["initialPointID"] = initial ?? points.last(where: { $0["available"] == nil })?["id"]
        if !local && !previous.isEmpty {
            data["comparisonTitle"] = hourly ? (english ? "Same hour yesterday" : "较前一天同一小时")
                : (english ? "Previous period" : "较上一周期")
        }
        if hourly {
            data["dates"] = Self.selectableDays(now: now, calendar: calendar).filter {
                !local || $0.date >= min(first, start)
            }.map { entry -> [String: Any] in
                ["id": entry.action, "title": dateToken(entry.date, english: english), "selected": entry.date == start]
            }
        }
        data["summaryMetrics"] = metrics(tokens: summary.totalTokens, requests: summary.totalRequests,
            tools: summary.tools.filter { $0.tokens.total > 0 }.count, english: english,
            local: local, index: nil, sourceFilter: summary.sourceFilter)
        return data
    }

    func offers(_ window: UsageDashboardWindow, now: Date) -> Bool {
        if window == .hours24 || window == .allTime { return true }
        return first < window.interval(now: now, calendar: calendar).start
    }

    private func metrics(tokens: UsageTokens, requests: Int64, tools: Int, english: Bool,
                         local: Bool, index: Int?, sourceFilter: UsageSource?) -> [[String: Any]] {
        if local {
            let counts = self.requests.compactMap { source, values -> String? in
                guard sourceFilter == nil || source == sourceFilter else { return nil }
                let total = index.map { values[$0] } ?? values.reduce(0, +)
                return total > 0 ? source.title + " " + UsageDeclarativePresenter.formatInteger(total) : nil
            }.sorted().joined(separator: " · ")
            let format = UsageDeclarativePresenter.formatInteger
            // An empty optional help string invalidates the entire linked probe on the host.
            var requestStat: [String: Any] = ["label": english ? "Requests" : "请求数", "value": format(requests)]
            if !counts.isEmpty { requestStat["help"] = counts }
            var stats: [[String: Any]] = [
                requestStat,
                ["label": english ? "Cache hit rate" : "缓存命中率",
                 "value": UsageDeclarativePresenter.formatPercent(tokens.cacheHitRate),
                 "help": tokens.cacheHitRate == nil ? "—" : "\(format(tokens.cacheRead)) / \(format(tokens.input))"]
            ]
            if tools > 1 { stats.append(["label": english ? "Active tools" : "活跃工具", "value": String(tools)]) }
            let abbreviate = UsageDeclarativePresenter.ledgerAmount
            stats.append(["label": english ? "In / Out" : "输入 / 输出",
                          "value": "\(abbreviate(tokens.input)) / \(abbreviate(tokens.output))",
                          "help": "\(format(tokens.input)) / \(format(tokens.output)) tokens"])
            return stats
        }
        let input = UsageDeclarativePresenter.formatCompactTokens(tokens.input)
        let output = UsageDeclarativePresenter.formatCompactTokens(tokens.output)
        return [
            ["label": english ? "Requests" : "请求数", "value": UsageDeclarativePresenter.formatInteger(requests)],
            ["label": english ? "Cache Hit" : "缓存命中", "value": UsageDeclarativePresenter.formatPercent(tokens.cacheHitRate)],
            ["label": english ? "Active Tools" : "活跃工具", "value": String(tools)],
            ["label": english ? "In / Out" : "输入 / 输出", "value": "\(input) / \(output)"]
        ]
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
    package var firstDay: Date? { probe?.first }
    package var hasRecord: Bool { totalTokens.total > 0 || totalRequests > 0 }
    package var offersWindow: Bool { probe?.offers(window, now: generatedAt) ?? true }

    /// Resolve only options that the instrument can currently offer.
    public static func selectedDay(actionID: String, now: Date = .now, calendar: Calendar = .current) -> Date? {
        UsageProbeData.selectableDays(now: now, calendar: calendar).first { $0.action == actionID }?.date
    }
}

extension UsageDatabase {
    /// A narrow range query over the still-open quarter also handles a system clock correction.
    func excludedAtCutoff(_ cutoff: Double, end: Double) throws -> [UsageProbeData.Pair: [Int64]] {
        let stmt = try prepare("""
            SELECT source, model, SUM(input), SUM(output), SUM(cache_read), SUM(cache_write),
                   SUM(COALESCE(reasoning, 0)), COUNT(reasoning), COUNT(*)
            FROM usage_selected_events WHERE ts >= ? AND ts < ? GROUP BY source, model
            """, [String(cutoff), String(end)])
        defer { sqlite3_finalize(stmt) }
        var result: [UsageProbeData.Pair: [Int64]] = [:]
        while true {
            let status = sqlite3_step(stmt)
            if status == SQLITE_DONE { return result }
            guard status == SQLITE_ROW else { throw UsageReadError.storage }
            guard let tool = UsageSource(rawValue: text(stmt, 0)) else { continue }
            let raw = text(stmt, 1).trimmingCharacters(in: .whitespacesAndNewlines)
            result[.init(source: tool, model: raw.isEmpty ? "unknown" : raw)] =
                (2...8).map { max(0, sqlite3_column_int64(stmt, Int32($0))) }
        }
    }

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
