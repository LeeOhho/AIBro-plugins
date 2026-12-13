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
        #expect((tray["blocks"] as? [[String:Any]])?.count == 1)
        #expect((affected["headerActions"] as? [[String:String]])?.first?["id"] == "view.sources")
        let message = UsageDeclarativePresenter.coverageCaption(partial,locale:lang)
        #expect(message.contains("zCode") && message.contains("DSH") && !message.contains("Codex"))
        let review = UsageDeclarativePresenter.sourcePage(partial, locale:lang, expanded:false, confirming:false)
        let first = try #require((review["blocks"] as? [[String:Any]])?.first)
        let list = try #require((first["panel"] as? [String:Any])?["items"] as? [[String:Any]])
        #expect(first["id"] as? String == "issues")
        #expect(list.compactMap { $0["id"] as? String } == ["zcode","dsh"])
        #expect((list.last?["subtitle"] as? String)?.contains("zstd") == true)
        #expect(!String(describing: review).contains("private error"))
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

private func capture(_ key: String, _ document: [String: Any]) throws {
    let bytes = try JSONSerialization.data(withJSONObject: document)
    #expect(bytes.count < 4_194_304)
    guard let path = ProcessInfo.processInfo.environment["AIBRO_REVIEW_DIR"] else { return }
    let root = URL(fileURLWithPath: path, isDirectory: true)
    try bytes.write(to: root.appendingPathComponent(key + ".json"), options: .atomic)
}
