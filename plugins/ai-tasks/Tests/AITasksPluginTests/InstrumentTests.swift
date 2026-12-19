import Foundation
import Testing
@testable import AITasksCore

@Test func sessionInstrumentsRespectSelectionAndLifetime() throws {
    let caps = HostCapabilities(rawList: ["ui.instrument"])
    let phases: [AITaskPhase] = [.running,.running,.attention,.done,.done]
    let labels = ["检查模型用量汇总","整理主题样式与字阶","更新依赖版本","检查本地环境","整理变更说明"]
    let tools = ["Codex","Claude Code","Cursor","OpenCode","Codex"]
    var snapshot = AITaskSnapshot(collectedAt: .now, tasks: phases.indices.map { i in
        AITask(pid: Int32(1+i), toolName: tools[i], elapsedSeconds: 425-12*i, phase: phases[i],
               project: "Hidden", title: labels[i], facts: TaskFacts(currentTool: i == 0 ? "test" : nil, stepCount: 5))
    })
    for i in 0..<80 {
        let old = snapshot
        for j in snapshot.tasks.indices {
            let steps = Int((sin(Double(i*3+j*7)*0.11)+1)*2.3) + (i*7+j*3)%5
            snapshot.tasks[j].facts.stepCount = (snapshot.tasks[j].facts.stepCount ?? 0) + steps
        }
        snapshot.tasks[0].facts.currentTool = ["Read", "Thinking", "Shell", "test"][i/20]
        snapshot.tasks[1].facts.currentTool = ["Thinking", "Edit"][i/40]
        snapshot.observe(after: old)
    }
    #expect(snapshot.activity.values.allSatisfy { $0.count == 66 })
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
            let effective = filter == .waiting ? TaskFilter.all : filter
            #expect(sessions.count == phases.filter { effective.matches($0) }.count)
            #expect(sessions.allSatisfy { $0["detail"] == nil || $0["subtitle"] == nil })
            #expect(counters[1]["tone"] as? String == "success")
            #expect(sessions.allSatisfy { ($0["value"] as? String)?.contains(":") == true })
            #expect(sessions.allSatisfy { $0["milestones"] == nil && $0["samples"] == nil && $0["action"] == nil })
            #expect(!String(describing: document).contains("filter:analysis"))
            if effective != .all {
                let reset = try #require(rows["actions"] as? [[String:String]])
                #expect(reset.first?["id"] == "menu.filter:all")
            }
            let action = try #require(counters[0]["action"] as? [String:String])
            #expect(action["id"] == (filter == .attention ? "menu.filter:all" : "menu.filter:attention"))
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
            #expect(sessions.allSatisfy { ($0["samples"] as? [Double])?.count == 66 && $0["action"] == nil })
            #expect(blocks.count == 2)
            #expect((list["actions"] as? [[String:String]])?.first?["id"] == "filter:all")
        }
    }
    var idle = AITaskSnapshot.empty
    idle.observe(after: snapshot)
    #expect(idle.activity.isEmpty)
    #expect(snapshot.stages["pid-1"] == [.tool("Read"),.tool("Thinking"),.tool("Shell"),.tool("test")])
    var next = snapshot
    next.tasks[0].title = "New session"
    next.tasks[0].facts.currentTool = "unknown-name"
    next.observe(after: snapshot)
    #expect(next.stages["pid-1"] == [.phase(.running)])
    #expect(next.activity["pid-1"] == nil)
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
            #expect(rows.first?["id"] as? String == "pid-4")
            #expect(rows[1]["id"] as? String == "pid-5")
            #expect(rows.first?["value"] as? String == "1:05:00")
            #expect((rows.first?["detail"] as? String)?.contains("Example") == true)
            #expect(rows.first?["detail"] as? String != "Example")
            #expect(rows.first?["badge"] == nil)
            #expect((rows[1]["detail"] as? String)?.contains("Claude Code") == true)
            #expect(rows[2]["detail"] == nil)
        }
        #expect(!TaskFilter.running.matches(.waiting))
        try capture("tasks-attention"+suffix,doc)
        try capture("tasks-attention-mini"+suffix,mini)
    }
}
