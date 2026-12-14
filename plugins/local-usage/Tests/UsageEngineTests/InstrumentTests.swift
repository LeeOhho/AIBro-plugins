import Foundation
import Testing
import AIBroDomain
@testable import UsageEngine

@Test func inspectorUsesOnlySourcesWithRecordsInSelectedDay() throws {
    let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["AIBRO_TEST_SCRATCH_ROOT"] ?? ".build/test-scratch")
        .appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories:true)
    defer { try? FileManager.default.removeItem(at:root) }
    var calendar = Calendar(identifier:.gregorian)
    calendar.timeZone = TimeZone(secondsFromGMT:8*3600)!
    let start = calendar.date(from:DateComponents(year:2026,month:12,day:11))!
    let now = start.addingTimeInterval(38*3600)
    let db = try UsageDatabase(url:root.appendingPathComponent("test.db"),clock:{ now })
    let counts = [13,7,5,4,3,4,7,13,27,58,89,70,40,72,132,93,56,77,46,42,59,36,21,18]
    let prior = String(start.timeIntervalSince1970 - 13 * 3600)
    try db.execute("INSERT INTO usage_model_rollups VALUES(?,?,?,?,?,0,0,0,0,1)",
                   ["codex",prior,"Model 0","8540","0"])
    for (k,id) in ["codex","claudeCode","droid","opencode"].enumerated() {
        for hour in counts.indices where hour != 11 {
            for quarter in 0..<4 {
                let factor = [230,147,77,52][k] * [9,10,8,7][quarter]
                let value = String(counts[hour]*factor/10)
                let ts = String(start.timeIntervalSince1970 + Double(hour*3600+quarter*900))
                try db.execute("INSERT INTO usage_model_rollups VALUES(?,?,?,?,?,0,0,0,0,1)",
                               [id,ts,"Model \(k)",value,"0"])
            }
        }
    }
    let caps = UsageHostCapabilities.resolve(hostCapabilities:["ui.instrument","ui.linkedProbe"],hostVersion:"3.0.1")
    let summary = try db.dashboardSummary(window:.hours24,now:now,calendar:calendar,probeDay:start)
    for lang in ["en","zh-Hans"] {
        let doc = UsageDeclarativePresenter.pageDocument(summary:summary,locale:lang,capabilities:caps)
        let pop = UsageDeclarativePresenter.popoverDocument(summary:summary,locale:lang)
        let block = try #require((doc["blocks"] as? [[String:Any]])?.last)
        let probe = try #require(block["probe"] as? [String:Any])
        let inspector = try #require(probe["inspector"] as? [String:Any])
        #expect(inspector["count"] as? String == (lang == "en" ? "4 sources" : "4 个来源"))
        let suffix = lang == "en" ? "-en" : ""
        try capture("usage"+suffix,doc)
        try capture("usage-mini"+suffix,pop)

        var partial = summary
        partial.sources = summary.sources.map { row in
            var status = row
            if row.source == .zcode || row.source == .dsh {
                status.incomplete = true
                status.message = row.source == .dsh ? (UsageReadError.compression.errorDescription ?? "") : "private error"
            }
            return status
        }
        let affected = UsageDeclarativePresenter.pageDocument(summary:partial,locale:lang,capabilities:caps)
        let tray = UsageDeclarativePresenter.popoverDocument(summary:partial,locale:lang)
        let blocks = try #require(tray["blocks"] as? [[String:Any]])
        #expect(blocks.compactMap { $0["id"] as? String } == ["pop-window-actions", "pop-total", "usage-timeline"])
        let totals = try #require(blocks[1]["rows"] as? [[String:String]])
        #expect(totals.first?["value"] == UsageDeclarativePresenter.formatCompactTokens(summary.totalTokens.total) + " tokens")
        let legacy = UsageDeclarativePresenter.popoverDocument(summary:summary,locale:lang,supportsTimeline:false)
        #expect(!String(describing:legacy).contains(lang == "en" ? "Last 24h" : "近 24 小时"))
        let periods = try #require(blocks.first?["items"] as? [[String:String]])
        #expect(periods.map { $0["title"] } == (lang == "en" ? ["Today","7 days","30 days","All time"] : ["今天","近 7 天","近 30 天","全部"]))
        #expect(periods.allSatisfy { $0["style"] == "quiet" }) // A historical day is not today's window.
        let probePeriods = try #require(probe["periods"] as? [[String: Any]])
        #expect((probePeriods.first?["title"] as? String) == (lang == "en" ? "Today" : "今天"))
        let probeMetrics = try #require(probe["summaryMetrics"] as? [[String: Any]])
        #expect(probeMetrics.count == 4)
        #expect((probeMetrics.first?["label"] as? String) == (lang == "en" ? "Requests" : "请求数"))
        if lang == "en" {
            let scopeSub = try #require(probeMetrics.first?["subtitle"] as? String)
            #expect(scopeSub.contains("tools") && scopeSub.contains("models") && !scopeSub.contains("T ·"))
        }
        let dims = try #require(probe["dimensions"] as? [[String: Any]])
        let toolMembers = try #require(dims.first?["members"] as? [[String: String]])
        for member in toolMembers {
            if let raw = member["id"], let src = UsageSource(rawValue: raw) {
                #expect(member["symbol"] == UsageDeclarativePresenter.toolSymbol(for: src))
            }
        }
        #expect(!String(describing:tray).contains("private error"))
        let headerIDs = (affected["headerActions"] as? [[String:String]])?.compactMap { $0["id"] } ?? []
        #expect(headerIDs == ["view.analysis", "view.sources"])
        let message = UsageDeclarativePresenter.coverageCaption(partial,locale:lang)
        #expect(message.contains("zCode") && message.contains("DSH") && !message.contains("Codex"))
        if lang == "zh-Hans" {
            #expect(!message.contains(" 的部分记录未核实"))
        }
        let review = UsageDeclarativePresenter.sourcePage(partial, locale:lang, expanded:false, confirming:false)
        let first = try #require((review["blocks"] as? [[String:Any]])?.first)
        let list = try #require((first["panel"] as? [String:Any])?["items"] as? [[String:Any]])
        #expect(first["id"] as? String == "issues")
        #expect(list.compactMap { $0["id"] as? String } == ["zcode","dsh"])
        #expect((list.last?["subtitle"] as? String)?.contains("zstd") == true)
        #expect(!String(describing: review).contains("private error"))
        let activeSection = try #require((review["blocks"] as? [[String:Any]])?.first { ($0["id"] as? String) == "active" })
        let activeItems = try #require((activeSection["panel"] as? [String:Any])?["items"] as? [[String:Any]])
        let topActiveSub = try #require(activeItems.first?["subtitle"] as? String)
        #expect(topActiveSub.contains(lang == "en" ? "reqs" : "请求"))
        #expect(topActiveSub.contains(lang == "en" ? "model" : "模型"))
        let full = UsageDeclarativePresenter.sourcePage(partial, locale:lang, expanded:true, confirming:false)
        let groups = try #require(full["blocks"] as? [[String:Any]])
        let items = groups.flatMap { (($0["panel"] as? [String:Any])?["items"] as? [[String:Any]]) ?? [] }
        #expect(items.count == UsageSource.allCases.count)
        #expect(items.allSatisfy { $0["toggle"] != nil })
        let confirm = UsageDeclarativePresenter.sourcePage(partial, locale:lang, expanded:false, confirming:true)
        #expect(String(describing:confirm).contains("sources.reindex"))
        #expect(!String(describing:review).contains("sources.reindex"))
        let points = try #require(probe["points"] as? [[String:Any]])
        #expect(points[11]["value"] as? Int64 == 0)
        #expect(points[11]["previous"] as? Int64 == 8540)
        try capture("usage-partial"+suffix,affected)
        try capture("usage-zero"+suffix,affected)
        try capture("usage-zero-mini"+suffix,tray)
        try capture("usage-sources"+suffix,review)
        try capture("usage-reindex"+suffix,confirm)
        for i in partial.sources.indices where partial.sources[i].incomplete == true { partial.sources[i].enabled = false }
        #expect(!UsageDeclarativePresenter.coverageCaption(partial,locale:lang).contains("DSH"))
    }
}

@Test func allTimeRangeTitleAndIoRatioStayCompactAcrossLocales() throws {
    let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["AIBRO_TEST_SCRATCH_ROOT"] ?? ".build/test-scratch")
        .appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(secondsFromGMT: 8 * 3600)!
    let start = calendar.date(from: DateComponents(year: 2026, month: 10, day: 15))!
    let now = calendar.date(from: DateComponents(year: 2026, month: 12, day: 14, hour: 12))!
    let db = try UsageDatabase(url: root.appendingPathComponent("alltime.db"), clock: { now })
    try db.execute("INSERT INTO usage_model_rollups VALUES(?,?,?,?,?,0,0,0,0,12)",
                   ["codex", String(start.timeIntervalSince1970), "gpt-6", "12340000000", "49550000"])
    try db.execute("INSERT INTO usage_model_rollups VALUES(?,?,?,?,?,0,0,0,0,3)",
                   ["antigravity", String(now.timeIntervalSince1970 - 3600), "gemini-4", "35170000", "155570"])
    let summary = try db.dashboardSummary(window: .allTime, now: now, calendar: calendar, probeDay: calendar.startOfDay(for: now))
    for lang in ["zh-Hans", "en"] {
        let doc = UsageDeclarativePresenter.pageDocument(summary: summary, locale: lang)
        let block = try #require((doc["blocks"] as? [[String: Any]])?.last)
        let probe = try #require(block["probe"] as? [String: Any])
        #expect((probe["title"] as? String) == "10/15 – 12/14")
        let points = try #require(probe["points"] as? [[String: Any]])
        let lastTitle = try #require(points.last?["title"] as? String)
        #expect(lastTitle == (lang == "en" ? "2026-12-14" : "2026年12月14日"))
        let metrics = try #require(probe["summaryMetrics"] as? [[String: Any]])
        let io = try #require(metrics.last)
        #expect((io["value"] as? String) == "12.4B / 49.7M")
        let ratioSub = try #require(io["subtitle"] as? String)
        #expect(ratioSub == (lang == "en" ? "Ratio 249:1" : "比例 249:1"))
        #expect((probe["breakdownTitle"] as? String) == (lang == "en" ? "Daily breakdown" : "单日构成"))
    }
}

@Test func fullPeriodPopoverShowsYesterdayCodexAlongsideTodayAndTrimsFutureHours() throws {
    let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["AIBRO_TEST_SCRATCH_ROOT"] ?? ".build/test-scratch")
        .appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(secondsFromGMT: 8 * 3600)!
    let today = calendar.date(from: DateComponents(year: 2026, month: 12, day: 14))!
    let now = today.addingTimeInterval(13 * 3600 + 1800) // 13:30 local
    let yesterday = today.addingTimeInterval(-86_400 + 18 * 3600)
    let db = try UsageDatabase(url: root.appendingPathComponent("popover.db"), clock: { now })
    try db.execute("INSERT INTO usage_model_rollups VALUES(?,?,?,?,?,0,0,0,0,50)",
                   ["codex", String(yesterday.timeIntervalSince1970), "gpt-6.3-astra", "400000000", "2000000"])
    try db.execute("INSERT INTO usage_model_rollups VALUES(?,?,?,?,?,0,0,0,0,20)",
                   ["antigravity", String(today.addingTimeInterval(11 * 3600).timeIntervalSince1970), "gemini-4-neon", "100000000", "500000"])

    let week = try db.dashboardSummary(window: .days7, now: now, calendar: calendar, probeDay: nil)
    let pop7 = UsageDeclarativePresenter.popoverDocument(summary: week, locale: "zh-Hans", supportsTimeline: false)
    let blocks7 = try #require(pop7["blocks"] as? [[String: Any]])
    #expect(blocks7.map { $0["id"] as? String } == ["pop-window-actions", "pop-hero-7d", "pop-kpis", "pop-tool-model-hierarchy"])
    let periods7 = try #require(blocks7[0]["items"] as? [[String: String]])
    #expect(periods7.map { $0["title"] } == ["今天", "近 7 天", "近 30 天", "全部"])
    let rows7 = try #require(blocks7[3]["rows"] as? [[String: Any]])
    let rowIDs7 = rows7.compactMap { $0["id"] as? String }
    #expect(rowIDs7.contains("tool-codex") && rowIDs7.contains("tool-antigravity"))

    let day = try db.dashboardSummary(window: .hours24, now: now, calendar: calendar, probeDay: today)
    let popToday = UsageDeclarativePresenter.popoverDocument(summary: day, locale: "zh-Hans", supportsTimeline: false)
    let blocksToday = try #require(popToday["blocks"] as? [[String: Any]])
    let sparkToday = try #require(blocksToday[1]["sparkline"] as? [Double])
    #expect(sparkToday.count == 14) // 00:00 through 13:00 elapsed hours only
    let dayPage = UsageDeclarativePresenter.pageDocument(summary: day, locale: "zh-Hans")
    let dayProbe = try #require((dayPage["blocks"] as? [[String: Any]])?.last?["probe"] as? [String: Any])
    #expect((dayProbe["breakdownTitle"] as? String) == "分时构成")
}

private func capture(_ key: String, _ document: [String: Any]) throws {
    let bytes = try JSONSerialization.data(withJSONObject: document)
    #expect(bytes.count < 4_194_304)
    guard let path = ProcessInfo.processInfo.environment["AIBRO_REVIEW_DIR"] else { return }
    let root = URL(fileURLWithPath: path, isDirectory: true)
    try bytes.write(to: root.appendingPathComponent(key + ".json"), options: .atomic)
}
