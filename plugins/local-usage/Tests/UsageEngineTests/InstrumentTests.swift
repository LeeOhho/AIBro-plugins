import Foundation
import Testing
import AIBroDomain
@testable import UsageEngine

@Test func bothSurfacesShareTheSelectedPeriodWithoutSourceControls() throws {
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
    let caps = UsageHostCapabilities.resolve(
        hostCapabilities: ["ui.instrument", "ui.linkedProbe", "ui.linkedProbe.compactHierarchy"], hostVersion: "3.4.2"
    )
    let older = UsageHostCapabilities.resolve(hostCapabilities:["ui.instrument","ui.linkedProbe"],hostVersion:"3.0.1")
    let summary = try db.dashboardSummary(window:.hours24,now:now,calendar:calendar,probeDay:start)
    for lang in ["en","zh-Hans"] {
        let doc = UsageDeclarativePresenter.pageDocument(summary:summary,locale:lang,capabilities:caps)
        let pop = UsageDeclarativePresenter.popoverDocument(summary:summary,locale:lang,capabilities:caps)
        let olderMenu = UsageDeclarativePresenter.popoverDocument(summary:summary,locale:lang,capabilities:older)
        let olderProbe = try #require((olderMenu["blocks"] as? [[String:Any]])?.last?["probe"] as? [String:Any])
        #expect(olderProbe["compactHierarchy"] == nil)
        let block = try #require((doc["blocks"] as? [[String:Any]])?.last)
        let probe = try #require(block["probe"] as? [String:Any])
        #expect(probe["inspector"] == nil)
        #expect(probe["initialSelectionMode"] as? String == "range")
        #expect(doc["headerActions"] == nil)
        let suffix = lang == "en" ? "-en" : ""
        try capture("usage"+suffix,doc)
        try capture("usage-mini"+suffix,pop)

        var partial = summary
        partial.sources = summary.sources.map { row in
            var status = row
            if row.source == .zcode || row.source == .dsh {
                status.incomplete = true
                status.message = row.source == .dsh ? (UsageReadError.incompatible.errorDescription ?? "") : "private error"
            }
            return status
        }
        let affected = UsageDeclarativePresenter.pageDocument(summary:partial,locale:lang,capabilities:caps)
        let tray = UsageDeclarativePresenter.popoverDocument(summary:partial,locale:lang,capabilities:caps)
        let blocks = try #require(tray["blocks"] as? [[String:Any]])
        #expect(blocks.compactMap { $0["id"] as? String } == ["pop-window-actions", "usage-timeline"])
        let popProbe = try #require(blocks.last?["probe"] as? [String:Any])
        #expect(popProbe["compactHierarchy"] as? Bool == true)
        #expect(popProbe["breakdownTitle"] as? String == (lang == "en" ? "AGENT / MODEL" : "AGENT / 模型"))
        #expect(probe["compactHierarchy"] as? Bool == true)
        #expect(probe["breakdownTitle"] as? String == (lang == "en" ? "Usage breakdown" : "用量构成"))
        let olderPage = UsageDeclarativePresenter.pageDocument(summary: summary, locale: lang, capabilities: older)
        let oldMain = try #require((olderPage["blocks"] as? [[String:Any]])?.last?["probe"] as? [String:Any])
        #expect(oldMain["compactHierarchy"] == nil)
        let values = try #require((popProbe["points"] as? [[String:Any]])?.compactMap { $0["value"] as? Int64 })
        #expect(values.reduce(0,+) == summary.totalTokens.total)
        // A source failure outside this period must not change either document or any reading.
        for (clean, mixed) in [(doc,affected),(pop,tray)] {
            let expected = try JSONSerialization.data(withJSONObject:clean, options:.sortedKeys)
            let result = try JSONSerialization.data(withJSONObject:mixed, options:.sortedKeys)
            #expect(expected == result)
        }
        let legacy = UsageDeclarativePresenter.popoverDocument(summary:summary,locale:lang,supportsTimeline:false)
        #expect(!String(describing:legacy).contains(lang == "en" ? "Last 24h" : "近 24 小时"))
        let periods = try #require(blocks.first?["items"] as? [[String:String]])
        #expect(periods.map { $0["title"] } == (lang == "en" ? ["Today","7 days","30 days","90 days","All time"] : ["今天","7 天","30 天","90 天","全部"]))
        let menuOptions = try #require(popProbe["periods"] as? [[String:Any]])
        #expect(menuOptions.compactMap { $0["id"] as? String } == periods.compactMap { $0["id"] })
        #expect(periods.allSatisfy { $0["style"] == "quiet" }) // A historical day is not today's window.
        let probePeriods = try #require(probe["periods"] as? [[String: Any]])
        #expect((probePeriods.first?["title"] as? String) == (lang == "en" ? "Today" : "今天"))
        let probeMetrics = try #require(probe["summaryMetrics"] as? [[String: Any]])
        #expect(probeMetrics.count == 4)
        #expect((probeMetrics.first?["label"] as? String) == (lang == "en" ? "Requests" : "请求数"))
        #expect(probeMetrics[2]["label"] as? String == (lang == "en" ? "Active Tools" : "活跃工具"))
        #expect(probeMetrics[2]["value"] as? String == "4")
        #expect(probeMetrics.allSatisfy { $0["subtitle"] == nil })
        let dims = try #require(probe["dimensions"] as? [[String: Any]])
        let toolMembers = try #require(dims.first?["members"] as? [[String: String]])
        for member in toolMembers {
            if let raw = member["id"], let src = UsageSource(rawValue: raw) {
                #expect(member["symbol"] == UsageDeclarativePresenter.toolSymbol(for: src))
            }
        }
        #expect(!String(describing:tray).contains("private error"))
        let headerIDs = (affected["headerActions"] as? [[String:String]])?.compactMap { $0["id"] } ?? []
        #expect(headerIDs.isEmpty)
        for view in [doc, pop, affected, tray] {
            let content = String(describing: view)
            for retired in ["view.sources", "view.analysis", "sources.", "zstd", "private error", "重新索引", "采集来源", "coverage", "统计可能不全", "Totals may be incomplete"] {
                #expect(!content.contains(retired))
            }
        }
        #expect(UsageSource.allCases.count == 30)
        #expect(partial.incompleteSources.count == 2)
        let points = try #require(probe["points"] as? [[String:Any]])
        #expect(points[11]["value"] as? Int64 == 0)
        #expect(points[11]["previous"] as? Int64 == 8540)
        try capture("usage-partial"+suffix,affected)
        try capture("usage-zero"+suffix,affected)
        try capture("usage-zero-mini"+suffix,tray)
        for i in partial.sources.indices where partial.sources[i].incomplete == true { partial.sources[i].enabled = false }
        #expect(partial.incompleteSources.isEmpty)
        let recovered = UsageDeclarativePresenter.pageDocument(summary:partial,locale:lang,capabilities:caps)
        #expect(!String(describing: recovered).contains("coverage"))
    }
}

@Test func liveDayKeepsSharedModelsInTheirOwnToolAndLeavesFutureHoursEmpty() throws {
    let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["AIBRO_TEST_SCRATCH_ROOT"] ?? ".build/test-scratch")
        .appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories:true)
    defer { try? FileManager.default.removeItem(at:root) }
    var calendar = Calendar(identifier:.gregorian)
    calendar.timeZone = TimeZone(secondsFromGMT:8*3600)!
    let start = calendar.date(from:DateComponents(year:2026,month:12,day:17))!
    let now = start.addingTimeInterval(16*3600 + 45*60)
    let db = try UsageDatabase(url:root.appendingPathComponent("day.db"),clock:{ now })
    let tools = [("codex","gpt-6.3-astra",123), ("codex","gpt-5.4",54),
                 ("antigravity","gemini-4-neon",61), ("antigravity","gemini-4-carbon",25),
                 ("opencode","gpt-5.4",13)]
    let rates = [12,31,64,42,26,19,65,23,0,0,74,129,86,24,36,84,42,28,0,0,0,7,11,22,31,54,42,35,27,19,21,12]
    var expected = Int64(0)
    for (step,rate) in rates.enumerated() where rate > 0 {
        for (i,item) in tools.enumerated() where (step + 2*i) % 4 != 0 {
            let stamp = start.timeIntervalSince1970 + Double((36+step)*900)
            let base = item.2 * rate
            try db.execute("INSERT INTO usage_model_rollups VALUES(?,?,?,?,?,?,0,0,1,1)",
                [item.0,String(stamp),item.1,String(29*base),String(base),String(25*base)])
            expected += Int64(30*base)
        }
    }
    // The final quarter starts at exactly 16:45. It enters the next snapshot only.
    let boundary = try db.dashboardSummary(window:.hours24,now:now,calendar:calendar,probeDay:start)
    let last = tools.enumerated().filter { (31 + 2*$0.offset) % 4 != 0 }
        .map { Int64(30 * $0.element.2 * rates[31]) }.reduce(0, +)
    #expect(boundary.totalTokens.total == expected - last)
    let day = try db.dashboardSummary(window:.hours24,now:now.addingTimeInterval(1),calendar:calendar,probeDay:start)
    #expect(day.totalTokens.total == expected)
    let caps = UsageHostCapabilities.resolve(
        hostCapabilities:["ui.instrument","ui.linkedProbe","ui.linkedProbe.compactHierarchy"],hostVersion:"3.5.0")
    for lang in ["zh-Hans","en"] {
        for compact in [false,true] {
            let doc = compact ? UsageDeclarativePresenter.popoverDocument(summary:day,locale:lang,capabilities:caps)
                              : UsageDeclarativePresenter.pageDocument(summary:day,locale:lang,capabilities:caps)
            let blocks = try #require(doc["blocks"] as? [[String:Any]])
            let probe = try #require(blocks.last?["probe"] as? [String:Any])
            let points = try #require(probe["points"] as? [[String:Any]])
            let pairs = try #require(probe["series"] as? [[String:Any]])
            #expect(points.count == 24)
            #expect(points[17...].allSatisfy { $0["available"] as? Bool == false })
            #expect(points.compactMap { $0["value"] as? Int64 }.reduce(0,+) == expected)
            #expect(pairs.count == tools.count)
            #expect(probe["compactHierarchy"] as? Bool == true)
            try capture("usage-today" + (compact ? "-mini" : "") + (lang == "en" ? "-en" : ""), doc)
        }
    }
}

@Test func weeksClipBothBoundariesWithoutLosingTotalsAndSelectedMetrics() throws {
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
        #expect(lastTitle == "12/14")
        #expect(points.count == 10)
        #expect(points.first?["title"] as? String == "10/15 – 10/18")
        #expect(points.compactMap { $0["value"] as? Int64 }.reduce(0,+) == summary.totalTokens.total)
        let recent = try #require(points.last?["summaryMetrics"] as? [[String:Any]])
        #expect(recent.first?["value"] as? String == "3")
        #expect(recent[2]["value"] as? String == "1")
        let metrics = try #require(probe["summaryMetrics"] as? [[String: Any]])
        let io = try #require(metrics.last)
        #expect((io["value"] as? String) == "12.4B / 49.7M")
        #expect(io["subtitle"] == nil)
        #expect((probe["breakdownTitle"] as? String) == (lang == "en" ? "Usage breakdown" : "用量构成"))
        let long = try db.dashboardSummary(window: .days90, now: now, calendar: calendar, probeDay: now)
        #expect(long.trendUnit == .weekOfYear)
        #expect(long.trendBuckets.reduce(Int64(0)) { $0 + $1.totalTokens } == long.totalTokens.total)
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
    #expect(periods7.map { $0["title"] } == ["今天", "7 天", "30 天", "90 天", "全部"])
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
    #expect((dayProbe["breakdownTitle"] as? String) == "用量构成")
}

private func capture(_ key: String, _ document: [String: Any]) throws {
    let bytes = try JSONSerialization.data(withJSONObject: document)
    #expect(bytes.count < 4_194_304)
    guard let path = ProcessInfo.processInfo.environment["AIBRO_REVIEW_DIR"] else { return }
    let root = URL(fileURLWithPath: path, isDirectory: true)
    try bytes.write(to: root.appendingPathComponent(key + ".json"), options: .atomic)
}

private func checkPopoverPeriods(_ blocks: [[String: Any]], locale: String, selected: Int) throws {
    let ids = ["menu.today", "menu.7d", "menu.30d", "menu.90d", "menu.all"]
    let titles = locale == "en" ? ["Today", "7 days", "30 days", "90 days", "All time"]
                                : ["今天", "7 天", "30 天", "90 天", "全部"]
    #expect(blocks.first?["id"] as? String == "pop-window-actions")
    let actions = try #require(blocks.first?["items"] as? [[String: String]])
    #expect(actions.compactMap { $0["id"] } == ids)
    #expect(actions.compactMap { $0["title"] } == titles)
    #expect(actions.filter { $0["style"] == "primary" }.compactMap { $0["id"] } == [ids[selected]])
    let probe = try #require(blocks.last?["probe"] as? [String: Any])
    let periods = try #require(probe["periods"] as? [[String: Any]])
    #expect(periods.compactMap { $0["id"] as? String } == ids)
    #expect(periods.filter { $0["selected"] as? Bool == true }.compactMap { $0["id"] as? String } == [ids[selected]])
}

@Test func localPopoverPeriodsKeepTheirTotalsAndFullChoices() throws {
    let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["AIBRO_TEST_SCRATCH_ROOT"] ?? ".build/test-scratch")
        .appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(secondsFromGMT: 8 * 3600)!
    let now = calendar.date(from: DateComponents(year: 2026, month: 12, day: 19, hour: 12))!
    let today = calendar.startOfDay(for: now)
    let db = try UsageDatabase(url: root.appendingPathComponent("periods.sqlite"), clock: { now })
    let caps = UsageHostCapabilities.resolve(hostCapabilities: [
        "ui.linkedProbe", "ui.linkedProbe.compactHierarchy", "ui.linkedProbe.localTime", "ui.page.fromPopover",
        "ui.popover.temporaryScope"
    ], hostVersion: "3.7.2")
    // Midnight at each inclusive start, the preceding day, and yesterday evening.
    let hoursAgo = [0, 1, 6*24, 7*24, 29*24, 30*24, 89*24, 90*24]
    let records = hoursAgo.enumerated().map { index, hours in
        UsageRecord(source: index.isMultiple(of: 2) ? .codex : .pi, eventID: "p\(index)",
                    date: today.addingTimeInterval(-Double(hours) * 3600),
                    model: "shared", tokens: UsageTokens(input: Int64(1 << index)))
    }
    try db.commit(records, cursor: UsageLogCursor(), id: "periods")
    for (index, window) in UsageDashboardWindow.allCases.enumerated() {
        let summary = try db.dashboardSummary(window: window, now: now, calendar: calendar, probeDay: today)
        let total: Int64 = [1, 7, 31, 127, 255][index]
        #expect(summary.totalTokens.total == total)
        for locale in ["zh-Hans", "en"] {
            let doc = UsageDeclarativePresenter.popoverDocument(summary: summary, locale: locale, capabilities: caps)
            let blocks = try #require(doc["blocks"] as? [[String: Any]])
            try checkPopoverPeriods(blocks, locale: locale, selected: index)
            #expect((doc["temporaryScope"] as? Bool ?? false) == (index != 0))
            let probe = try #require(blocks.last?["probe"] as? [String: Any])
            #expect(probe["compactHierarchy"] as? Bool == true)
            let points = try #require(probe["points"] as? [[String: Any]])
            #expect(points.compactMap { $0["value"] as? Int64 }.reduce(0, +) == total)
            let series = try #require(probe["series"] as? [[String: Any]])
            #expect(series.count == (index == 0 ? 1 : 2))
            #expect(series.flatMap { $0["values"] as? [Int64] ?? [] }.reduce(0, +) == total)
            let metrics = try #require(probe["summaryMetrics"] as? [[String: Any]])
            #expect(metrics.first?["value"] as? String == String([1, 3, 5, 7, 8][index]))
        }
    }
}

@Test func localHourLedgerUsesTheSameCutoffAndLeavesMissingHoursUnknown() throws {
    let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["AIBRO_TEST_SCRATCH_ROOT"] ?? ".build/test-scratch")
        .appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = TimeZone(secondsFromGMT: 8*3600)!
    let start = cal.date(from: DateComponents(year: 2026, month: 12, day: 19))!
    let cutoff = start.addingTimeInterval(23 * 3600)
    let db = try UsageDatabase(url: root.appendingPathComponent("native.sqlite"), clock: { cutoff })
    func insert(_ source: String, _ hour: Int, _ input: Int, _ output: Int, _ read: Int, _ n: Int) throws {
        let stamp = start.addingTimeInterval(TimeInterval(hour*3600))
        try db.execute("INSERT INTO usage_model_rollups VALUES(?,?,?,?,?,?,0,0,0,?)",
            [source,String(stamp.timeIntervalSince1970),"gpt-6.3-astra",String(input),String(output),String(read),String(n)])
    }
    try insert("codex",-65*24,1,0,0,1)
    for hour in 4...17 { try insert("codex", hour, 20_000_000, 0, 20_000_000, 130) }
    try insert("codex", 18, 63_053_271,566_188, 58_649_056, 406)
    try insert("codex", 19, 70_000_000,520_473, 69_000_000, 452)
    try insert("codex", 22, 83_472_093,193_856,82_539_741,570)
    try insert("pi", 2, 0,0,0,1)
    try insert("codex", 23, 100_000_000, 0, 0, 1)
    let summary = try db.dashboardSummary(window: .hours24, now: cutoff, calendar: cal, probeDay: start)
    #expect(summary.totalTokens.total == 497_805_881)
    #expect(summary.totalTokens.cacheRead == 490_188_797)
    #expect(summary.totalRequests == 3249)
    let caps = UsageHostCapabilities.resolve(hostCapabilities:[
        "ui.linkedProbe", "ui.linkedProbe.compactHierarchy", "ui.linkedProbe.localTime", "ui.page.fromPopover"
    ],hostVersion:"3.6.0")
    for mini in [false,true] {
        let doc = mini ? UsageDeclarativePresenter.popoverDocument(summary: summary, capabilities: caps)
                       : UsageDeclarativePresenter.pageDocument(summary: summary, capabilities: caps)
        try capture(mini ? "usage-cutoff-mini" : "usage-cutoff", doc)
        let blocks = try #require(doc["blocks"] as? [[String:Any]])
        #expect(blocks.count == (mini ? 2 : 1))
        let probe = try #require(blocks.last?["probe"] as? [String:Any])
        let points = try #require(probe["points"] as? [[String:Any]])
        #expect(points.count == 24)
        #expect(points.allSatisfy { $0["samples"] == nil })
        #expect(points[2]["hasRecord"] as? Bool == true)
        #expect(points[3]["hasRecord"] as? Bool == false)
        #expect(points[23]["available"] as? Bool == false)
        #expect(points[22]["value"] as? Int64 == 83_665_949)
        #expect(points[22]["title"] as? String == "22:00–23:00")
        let stats = try #require(probe["summaryMetrics"] as? [[String:Any]])
        #expect(stats.compactMap { $0["value"] as? String } == ["3,249","98.7%","496.53M / 1.28M"])
        let hour = try #require(points[22]["summaryMetrics"] as? [[String:Any]])
        #expect(hour.compactMap { $0["value"] as? String } == ["570","98.9%","83.47M / 193.86k"])
        #expect((stats.first?["help"] as? String)?.contains("Pi") == true)
        if mini {
            try checkPopoverPeriods(blocks, locale: "zh-Hans", selected: 0)
            #expect(doc["alignPageOnOpen"] as? Bool == true)
        } else {
            let options = try #require(probe["periods"] as? [[String:Any]])
            #expect(options.compactMap { $0["title"] as? String } == ["今天","7 天","30 天","全部"])
            #expect((probe["dates"] as? [[String:Any]])?.count == 66)
        }
    }
}

@Test func openQuarterUsesRawCountsAndPreservesModelOverflow() throws {
    let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["AIBRO_TEST_SCRATCH_ROOT"] ?? ".build/test-scratch")
        .appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = TimeZone(secondsFromGMT: 8*3600)!
    let now = cal.date(from: DateComponents(year: 2026, month: 12, day: 19, hour: 22, minute: 7))!
    let db = try UsageDatabase(url: root.appendingPathComponent("open.sqlite"), clock: { now })
    var records = [UsageRecord]()
    for i in 0..<68 {
        records.append(UsageRecord(source: .codex, eventID: "v\(i)", date: now.addingTimeInterval(-3),
            model: "m\(i)", tokens: UsageTokens(input: 100, output: 1)))
    }
    for i in 0...1 {
        records.append(UsageRecord(source: .codex, eventID: "f\(i)", date: now.addingTimeInterval(Double(i)),
            model: "m0", tokens: UsageTokens(input: 800, output: 2)))
    }
    try db.commit(records, cursor: UsageLogCursor(), id: "events")
    for window in [UsageDashboardWindow.hours24,.days7,.allTime] {
        let summary = try db.dashboardSummary(window: window, now: now, calendar: cal, probeDay: now)
        #expect(summary.totalRequests == 68)
        #expect(summary.totalTokens.total == 6868)
        let probe = try #require(summary.probe?.payload(summary, locale: "zh-Hans", local: true))
        let series = try #require(probe["series"] as? [[String:Any]])
        #expect(series.count == 64)
        #expect(series.flatMap { $0["values"] as? [Int64] ?? [] }.reduce(0, +) == 6868)
        let tail = try #require(series.last?["values"] as? [Int64])
        #expect(tail.reduce(0, +) == 505)
        if window == .hours24 {
            let points = try #require(probe["points"] as? [[String:Any]])
            #expect(points[22]["title"] as? String == "22:00–22:07")
        }
    }
}

@Test func emptyLocalDayOmitsUnavailableRequestHelpOnBothSurfaces() throws {
    let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["AIBRO_TEST_SCRATCH_ROOT"] ?? ".build/test-scratch")
        .appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(secondsFromGMT: 8*3600)!
    let start = calendar.date(from: DateComponents(year: 2026, month: 12, day: 19))!
    let now = start.addingTimeInterval(4*3600)
    let db = try UsageDatabase(url: root.appendingPathComponent("clean.sqlite"), clock: { now })
    let summary = try db.dashboardSummary(window: .hours24, now: now, calendar: calendar, probeDay: start)
    let caps = UsageHostCapabilities.resolve(hostCapabilities: [
        "ui.linkedProbe", "ui.linkedProbe.compactHierarchy", "ui.linkedProbe.localTime", "ui.page.fromPopover"
    ], hostVersion: "3.6.0")
    for locale in ["zh-Hans", "en"] {
        for mini in [false,true] {
            let doc = mini ? UsageDeclarativePresenter.popoverDocument(summary: summary, locale: locale, capabilities: caps)
                           : UsageDeclarativePresenter.pageDocument(summary: summary, locale: locale, capabilities: caps)
            try capture("usage-empty" + (mini ? "-mini" : "") + (locale == "en" ? "-en" : ""), doc)
            let blocks = try #require(doc["blocks"] as? [[String:Any]])
            let probe = try #require(blocks.last?["probe"] as? [String:Any])
            let stats = try #require(probe["summaryMetrics"] as? [[String:Any]])
            #expect(stats.first?["value"] as? String == "0")
            #expect(stats.first?["help"] == nil)
            if mini { try checkPopoverPeriods(blocks, locale: locale, selected: 0) }
            let points = try #require(probe["points"] as? [[String:Any]])
            #expect(points.count == 24)
            #expect(points.allSatisfy { $0["hasRecord"] as? Bool == false })
        }
    }
}

@Test func noReadingAndARecordedZeroHaveDistinctMenuLabels() throws {
    let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["AIBRO_TEST_SCRATCH_ROOT"] ?? ".build/test-scratch")
        .appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
    defer { try? FileManager.default.removeItem(at:root) }
    var calendar = Calendar(identifier:.gregorian)
    calendar.timeZone = TimeZone(secondsFromGMT:8*3600)!
    let start = calendar.date(from: DateComponents(year:2026,month:12,day:19))!
    let now = start.addingTimeInterval(4*3600)
    let db = try UsageDatabase(url:root.appendingPathComponent("usage.sqlite"),clock:{now})
    for recorded in [false,true] {
        if recorded {
            try db.execute("INSERT INTO usage_model_rollups VALUES(?,?,?,?,?,?,0,0,0,?)",
                           ["codex",String(start.timeIntervalSince1970),"m","0","0","0","1"])
        }
        let summary = try db.dashboardSummary(window:.hours24,now:now,calendar:calendar,probeDay:start)
        #expect(summary.hasRecord == recorded)
        for locale in ["zh-Hans","en"] {
            let menu = UsageDeclarativePresenter.menuBarPayload(summary:summary,options:.init(),locale:locale)
            for key in ["compactText","standardText","detailedText","tooltip"] {
                let text = try #require(menu[key] as? String)
                #expect(text.contains("0") == recorded)
            }
            if !recorded { #expect(menu["gaugeFraction"] == nil) }
        }
    }
}
