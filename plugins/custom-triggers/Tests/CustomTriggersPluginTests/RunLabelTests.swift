import Foundation
import Testing
@testable import CustomTriggersCore

@Test func runningIsAStatusAndNotACommand() {
    let now = Date(timeIntervalSince1970: 1_797_100_000)
    for count in [1, 2] {
        let scripts = (0..<count).map { CustomScriptTrigger(id: String($0), name: "Sample", scriptPath: "/example/report.sh") }
        let config = CustomTriggersConfig(scripts: scripts, globalPaused: false, logs: [])
        let running = Dictionary(uniqueKeysWithValues: scripts.map { s in
            (s.id, ActiveScriptRunInfo(runID: "r" + s.id, scriptID: s.id, scriptName: s.name,
                                       source: .manual, startedAt: now.addingTimeInterval(-30)))
        })
        let snapshot = TriggerScheduleEngine.buildSnapshot(config: config, now: now, calendar: .current)
        for en in [true, false] {
            let menu = TriggerPresenter.menuBarPayload(config: config, snapshot: snapshot, activeRuns: running,
                                                       locale: en ? .en : .zhHans, now: now)
            for key in ["compactText", "standardText", "detailedText"] {
                #expect((menu[key] as? String)?.lowercased().contains(en ? "running" : "运行中") == true)
            }
        }
    }
}
