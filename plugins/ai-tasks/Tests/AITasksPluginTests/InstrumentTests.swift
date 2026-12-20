import Foundation
import Testing
@testable import AITasksCore

@Test func sessionInstrumentsRespectSelectionAndLifetime() throws {
    let caps = HostCapabilities(rawList: ["ui.instrument"])
    let phases: [AITaskPhase] = [.running,.running,.attention,.done,.done]
    let labels = ["检查模型用量汇总","整理主题样式与字阶","更新依赖版本","检查本地环境","整理变更说明"]
    let tools = ["Codex","Claude Code","Cursor","OpenCode","Codex"]
    let snapshot = AITaskSnapshot(collectedAt: .now, tasks: phases.indices.map { i in
        AITask(pid: Int32(1+i), toolName: tools[i], elapsedSeconds: 425-12*i, phase: phases[i],
               project: "Hidden", title: labels[i], facts: TaskFacts(currentTool: i == 0 ? "test" : nil, stepCount: 5))
    })
    for english in [false, true] {
        let options = TaskOptions(showProject: false, english: english)
        let suffix = english ? "-en" : ""
        let page = TaskPresenter.pageDocument(snapshot: snapshot, options: options, capabilities: caps)
        try capture("tasks"+suffix, page)
        let mini = TaskPresenter.popoverDocument(snapshot: snapshot, options: options, capabilities: caps)
        try capture("tasks-mini"+suffix, mini)
        for filter in [TaskFilter.all, .running, .attention, .done, .waiting] {
            let document = TaskPresenter.popoverDocument(snapshot:snapshot, options:options, capabilities:caps, filter:filter)
            let blocks = try #require(document["blocks"] as? [[String:Any]])
            let board = try #require(blocks.first?["panel"] as? [String:Any])
            let counters = try #require(board["items"] as? [[String:Any]])
            #expect(counters.count == 3)
            let rows = try #require(blocks.last?["panel"] as? [String:Any])
            let sessions = try #require(rows["items"] as? [[String:Any]])
            #expect(sessions.count == phases.count)
            #expect(sessions.allSatisfy { $0["detail"] == nil || $0["subtitle"] == nil })
            #expect(counters[1]["tone"] as? String == "success")
            #expect(sessions.allSatisfy { ($0["value"] as? String)?.contains(":") == true })
            #expect(sessions.allSatisfy { $0["milestones"] == nil && $0["samples"] == nil && $0["action"] == nil })
            #expect(!String(describing: document).contains("filter:analysis"))
            #expect(rows["actions"] == nil)
            #expect(counters.allSatisfy { $0["action"] == nil && $0["systemImage"] == nil })
            #expect(document["alignPageOnOpen"] as? Bool == true)
            #expect(!String(describing:document).contains("Hidden"))
        }
        #expect(!String(decoding: try JSONSerialization.data(withJSONObject: page), as: UTF8.self).contains("Hidden"))
        for filter in [TaskFilter.running, .attention, .done] {
            let doc = TaskPresenter.pageDocument(snapshot: snapshot, options: options, capabilities: caps, filter: filter)
            let blocks = try #require(doc["blocks"] as? [[String: Any]])
            let list = try #require(blocks[1]["panel"] as? [String: Any])
            let sessions = try #require(list["items"] as? [[String: Any]])
            #expect(sessions.count == phases.filter { filter.matches($0) }.count)
            #expect(sessions.allSatisfy { $0["detail"] == nil || $0["subtitle"] == nil })
            #expect(sessions.allSatisfy { $0["samples"] == nil && $0["action"] == nil })
            let board = try #require(blocks.first?["panel"] as? [String:Any])
            let counters = try #require(board["items"] as? [[String:Any]])
            let chosen = try #require(counters.first { $0["id"] as? String == filter.rawValue })
            #expect((chosen["action"] as? [String:String])?["id"] == "filter:all")
            #expect(counters.compactMap { $0["value"] as? String } == ["1","2","2"])
            #expect(blocks.count == 2)
            #expect((list["actions"] as? [[String:String]])?.first?["id"] == "filter:all")
        }
    }
    var next = snapshot
    next.tasks[0].title = "New session"
    next.tasks[0].facts.currentTool = "unknown-name"
    let newPage = TaskPresenter.pageDocument(snapshot: next, options: TaskOptions(), capabilities: caps)
    let text = String(describing: newPage)
    #expect(!text.contains("unknown-name"))
    #expect(!text.contains(labels[0]))
    #expect(!text.contains("samples"))
    #expect(!text.contains("milestones"))
}

private func capture(_ key: String, _ document: [String: Any]) throws {
    let bytes = try JSONSerialization.data(withJSONObject: document)
    #expect(bytes.count < 4_194_304)
    guard let path = ProcessInfo.processInfo.environment["AIBRO_REVIEW_DIR"] else { return }
    let root = URL(fileURLWithPath: path, isDirectory: true)
    try bytes.write(to: root.appendingPathComponent(key + ".json"), options: .atomic)
}

@Test func idleWaitingAndUrgentTasksAreDistinct() throws {
    let caps = HostCapabilities(rawList:["ui.instrument"])
    for en in [false,true] {
        let opts = TaskOptions(showProject:false,english:en)
        let suffix = en ? "-en" : ""
        let idle = TaskPresenter.pageDocument(snapshot:.empty,options:opts,capabilities:caps)
        #expect((idle["blocks"] as? [[String:Any]])?.count == 1)
        try capture("tasks-idle"+suffix,idle)
        let phases: [AITaskPhase] = [.running,.waiting,.done,.failed,.attention]
        let snapshot = AITaskSnapshot(collectedAt:.now,tasks:phases.indices.map { i in
            AITask(pid:Int32(i+1),toolName:["Codex","Cursor","OpenCode","Example","Claude Code"][i],
                   elapsedSeconds:3900,phase:phases[i],project:nil)
        })
        let doc = TaskPresenter.pageDocument(snapshot:snapshot,options:opts,capabilities:caps)
        let mini = TaskPresenter.popoverDocument(snapshot:snapshot,options:opts,capabilities:caps)
        for d in [doc,mini] {
            let blocks = try #require(d["blocks"] as? [[String:Any]])
            let panel = try #require(blocks.first { $0["id"] as? String == "sessions" }?["panel"] as? [String:Any])
            let rows = try #require(panel["items"] as? [[String:Any]])
            #expect(rows.first?["id"] as? String == "pid-5")
            #expect(rows[1]["id"] as? String == "pid-4")
            #expect(rows.first?["value"] as? String == "1:05:00")
            #expect(rows.first?["title"] as? String == "Claude Code")
            #expect((rows.first?["detail"] as? String)?.contains("Claude Code") == false)
            #expect(rows.first?["badge"] == nil)
            #expect(rows[1]["title"] as? String == "Example")
            #expect((rows[1]["detail"] as? String)?.contains("Example") == false)
            #expect(rows.first?["status"] as? String == (en ? "Needs input" : "待确认"))
            #expect(rows[1]["status"] as? String == (en ? "Error" : "出错"))
            #expect(rows[2]["detail"] == nil)
        }
        #expect(!TaskFilter.running.matches(.waiting))
        try capture("tasks-attention"+suffix,doc)
        try capture("tasks-attention-mini"+suffix,mini)
    }
}

@Test func taskOrderRangeAndStableTurnIdentity() throws {
    let now = Date(timeIntervalSince1970: 1_796_500_000)
    func task(_ pid: Int32, _ seconds: Int?) -> AITask {
        AITask(pid: pid, toolName: "Cursor", elapsedSeconds: seconds, phase: .running, project: nil)
    }
    let rows = (1...129).map { task(Int32($0), $0) } + [task(150, nil),task(100, 100)]
    let snap = AITaskSnapshot(collectedAt: now, tasks: rows)
    let caps = HostCapabilities(rawList: ["ui.instrument"])
    let page = TaskPresenter.pageDocument(snapshot: snap, options: .init(), capabilities: caps, filter: .waiting)
    let blocks = try #require(page["blocks"] as? [[String: Any]])
    let counts = try #require(blocks.first?["panel"] as? [String: Any])
    let summary = try #require(counts["items"] as? [[String: Any]])
    #expect(summary.count == 1)
    #expect(summary.first?["value"] as? String == "130")
    let list = try #require(blocks.last?["panel"] as? [String: Any])
    let visible = try #require(list["items"] as? [[String: Any]])
    #expect(visible.count == 128)
    #expect(visible.first?["id"] as? String == "pid-129")
    #expect(visible.last?["id"] as? String == "pid-2")
    #expect(list["title"] as? String == "本机会话 · 前 128 项，共 130 项")
    let same = "thread-A-123456789"
    let times = [["1796499900","23"],["1796499900","24"]]
    let records = times.flatMap { time in
        TaskSession.parseCodexTurnRows([[same, time[0], "completed", "", time[1], "", "1796499996"]])
    }
    let live = TaskSession.applyingCodexSessions(tasks: [], sessions: records, now: now)
    #expect(Set(live.map(\.id)).count == 2)
    #expect(live.allSatisfy { !$0.id.contains(same) && $0.elapsedSeconds == 96 && $0.phase == .done })
    #expect(TaskSession.applyingCodexSessions(tasks: [], sessions: records, now: now.addingTimeInterval(6)).isEmpty)
    let badge = TaskPresenter.menuBarPayload(snapshot: snap, options: .init())
    #expect(badge["sidebarText"] as? String == "130")
    #expect(badge["sidebarAttention"] as? Bool == false)
}
