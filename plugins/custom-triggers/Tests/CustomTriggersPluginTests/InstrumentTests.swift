import Foundation
import Testing
@testable import CustomTriggersCore

@Test func controlsPreserveSchedulesAndConfirmation() throws {
    let now = Date(timeIntervalSince1970: 1_797_100_000)
    let rules = [TriggerSchedule(kind: .workdays, timeMinutes: 1110),TriggerSchedule(kind: .daily, timeMinutes: 555),TriggerSchedule()]
    let names = ["整理下载目录","打开常用项目","汇总本周记录"]
    let scripts = rules.indices.map { i in
        CustomScriptTrigger(id: String(i), name: names[i], scriptPath: "/example/test.sh", confirmBeforeRun: true, schedule: rules[i])
    }
    let logs = [0,1].map { i in TriggerExecutionLogEntry(timestamp: now, scriptID: String(i), scriptName: names[i], source: .manual, outcome: .succeeded) }
    let config = CustomTriggersConfig(scripts: scripts, firedSlots: ["0|day": now], logs: logs)
    let store = TriggerStore(initialConfig: config)
    #expect(store.setScheduleEnabled(id: "0", enabled: false, now: now))
    #expect(!store.config.scripts[0].schedule.isArmed)
    #expect(store.setScheduleEnabled(id: "0", enabled: true, now: now))
    #expect(store.config.firedSlots == config.firedSlots)
    #expect(!store.setScheduleEnabled(id: "2", enabled: true, now: now))
    for locale in [TriggerLocale.zhHans, .en] {
        let suffix = locale == .en ? "-en" : ""
        let snap = TriggerScheduleEngine.buildSnapshot(config: config, now: now, calendar: .current)
        let doc = TriggerPresenter.pageDocument(config: config, snapshot: snap, activeRuns: [:], banner: nil, hostSupportsFilePicker: true,
                                                homeDirectory: "/example", locale: locale, now: now, instruments: true)
        let blocks = try #require(doc["blocks"] as? [[String: Any]])
        let first = try #require(blocks.first?["panel"] as? [String: Any])
        let list = try #require(first["items"] as? [[String: Any]])
        #expect(list.count == 3)
        let actions = try #require(list[0]["actions"] as? [[String: Any]])
        #expect(actions.first?["form"] != nil)
        let header = try #require(doc["headerActions"] as? [[String:Any]])
        let form = try #require(header.first?["form"] as? [String:Any])
        let fields = try #require(form["fields"] as? [[String:Any]])
        #expect(fields.count <= 12)
        let local = try #require(fields.first { $0["key"] as? String == "scriptPath" })
        let condition = try #require(local["visibleWhen"] as? [String:[String]])
        #expect(condition["targetKind"] == ["script", "application", "openItem"])
        try capture("trigger"+suffix, doc)
        try capture("trigger-mini"+suffix, TriggerPresenter.popoverDocument(config: config, snapshot: snap, activeRuns: [:],
                    hostSupportsFilePicker: true, homeDirectory: "/example", locale: locale, now: now, instruments: true))
    }
}

private func capture(_ key: String, _ document: [String: Any]) throws {
    let bytes = try JSONSerialization.data(withJSONObject: document)
    #expect(bytes.count < 4_194_304)
    guard let path = ProcessInfo.processInfo.environment["AIBRO_REVIEW_DIR"] else { return }
    let root = URL(fileURLWithPath: path, isDirectory: true)
    try bytes.write(to: root.appendingPathComponent(key + ".json"), options: .atomic)
}
