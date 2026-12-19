import Foundation
import Testing
@testable import AITasksCore

@Test func menuAndPanelUseSameTaskNames() throws {
    let tasks = [AITaskPhase.running, .attention].enumerated().map {
        AITask(pid: Int32($0.offset + 1), toolName: $0.offset == 0 ? "Codex" : "Cursor",
               elapsedSeconds: 360, phase: $0.element, project: "Demo", title: "Sample",
               facts: TaskFacts(currentTool: nil, stepCount: 5))
    }
    let snapshot = AITaskSnapshot(collectedAt: .now, tasks: tasks)
    for en in [false, true] {
        let opts = TaskOptions(showProject: false, english: en)
        let menu = TaskPresenter.menuBarPayload(snapshot: snapshot, options: opts)
        let tip = try #require(menu["tooltip"] as? String)
        let mini = TaskPresenter.popoverDocument(snapshot: snapshot, options: opts, capabilities: HostCapabilities(rawList: ["ui.instrument"]))
        let body = String(decoding: try JSONSerialization.data(withJSONObject: mini), as: UTF8.self)
        for status in en ? ["Running", "Needs input"] : ["运行中", "待确认"] {
            #expect(tip.contains(status))
            #expect(body.contains(status))
        }
        #expect(TaskPresenter.attentionLabel(hasFailure: true, english: en) == (en ? "Needs attention" : "需处理"))
    }
}
