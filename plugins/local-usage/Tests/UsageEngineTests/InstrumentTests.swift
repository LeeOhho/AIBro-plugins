import Foundation
import Testing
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
    for (k,id) in ["codex","claudeCode","droid","opencode"].enumerated() {
        for hour in counts.indices {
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
    }
}

private func capture(_ key: String, _ document: [String: Any]) throws {
    let bytes = try JSONSerialization.data(withJSONObject: document)
    #expect(bytes.count < 4_194_304)
    guard let path = ProcessInfo.processInfo.environment["AIBRO_REVIEW_DIR"] else { return }
    let root = URL(fileURLWithPath: path, isDirectory: true)
    try bytes.write(to: root.appendingPathComponent(key + ".json"), options: .atomic)
}
