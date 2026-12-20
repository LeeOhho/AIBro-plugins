import Foundation
import Testing
@testable import CustomTriggersCore

private typealias Row = [String: Any]
private let triggerNow = Date(timeIntervalSince1970:1_797_100_000)
private func task(_ id: String, _ kind: TriggerScheduleKind, _ enabled: Bool = true) -> CustomScriptTrigger {
    CustomScriptTrigger(id:id, name:"清单 \(id)", scriptPath:"/example/run.sh",
                        schedule:.init(kind:kind, enabled:enabled, timeMinutes:kind == .manual ? nil : 555))
}

@Test func coverageConflictsIncludeEnableAndUndoButKeepPausedAndDistinctTargets() throws {
    var weekend = task("s",.weekly)
    weekend.schedule.weekdays = [6,7]
    let work = task("w",.workdays)
    let paused = task("p",.daily,false)
    let store = TriggerStore(initialConfig:.init(scripts:[weekend,work,paused]))
    func save(_ id:String, _ frequency:String) -> String? {
        store.saveTask(id:id,path:nil,frequency:frequency,time:"09:15",now:triggerNow,locale:.zhHans)
    }
    #expect(save("w","workdays") == nil)
    #expect(save("p","daily") == nil)
    #expect(store.script(id:"p")?.schedule.isArmed == false)
    #expect(save("w","daily") != nil)
    #expect(!store.setScheduleEnabled(id:"p",enabled:true,now:triggerNow))
    #expect(store.script(id:"w")?.schedule.kind == .workdays)
    let removed = try #require(store.removeTask(id:"w"))
    #expect(store.setScheduleEnabled(id:"s",enabled:false,now:triggerNow))
    #expect(store.setScheduleEnabled(id:"p",enabled:true,now:triggerNow))
    #expect(!store.restoreTask(removed,now:triggerNow))
    #expect(store.setScheduleEnabled(id:"p",enabled:false,now:triggerNow))
    #expect(store.restoreTask(removed,now:triggerNow))
    #expect(store.config.scripts.map(\.id) == ["s","w","p"])
    var other = task("two",.daily)
    other.scriptPath = "/example/other.sh"
    let valid = TriggerStore(initialConfig:.init(scripts:[work,other]))
    #expect(valid.saveTask(id:other.id,path:nil,frequency:"daily",time:"09:15",now:triggerNow,locale:.zhHans) == nil)
}

private final class ActionHarness: ScriptRunning, ScriptRunHandle, @unchecked Sendable {
    private let lock = NSLock()
    private var result: Row = [:]
    private var completions = [@Sendable (ScriptExecutionResult) -> Void]()
    private var stopCount = 0
    let config: CustomTriggersConfig
    lazy var server = TriggerServer(runner:self, initialConfig:config, writer:{ [weak self] message in
        if let value = message["result"] as? Row { self?.lock.withLock { self?.result = value } }
    },enableTimers:false)
    init(_ tasks: [CustomScriptTrigger]) {
        config = .init(scripts:tasks)
        _ = send("plugin.handshake", ["locale":"zh-Hans",
            "hostCapabilities":["ui.filePicker","ui.instrument","ui.form.fileNotice","ui.action.openInWindow"]])
    }
    var starts: Int { lock.withLock { completions.count } }
    var stops: Int { lock.withLock { stopCount } }
    func start(script:CustomScriptTrigger,context:ScriptExecutionContext,locale:TriggerLocale,
               onComplete:@escaping @Sendable (ScriptExecutionResult)->Void) -> any ScriptRunHandle {
        lock.withLock { completions.append(onComplete) }
        return self
    }
    func stop() { lock.withLock { stopCount += 1 } }
    func finish(_ index: Int, _ outcome: TriggerRunOutcome) async throws {
        let callback = try #require(lock.withLock { completions.indices.contains(index) ? completions[index] : nil })
        callback(.init(outcome:outcome,durationSeconds:0.4))
        for _ in 0..<100 where !server.currentActiveRunsSnapshot().isEmpty {
            try await Task.sleep(for:.milliseconds(5))
        }
    }
    func send(_ method: String, _ params:Row = [:]) -> Row {
        lock.withLock { result = [:] }
        server.handleMessageSync(["method":method,"id":8,"params":params],now:triggerNow)
        return lock.withLock { result }
    }
    func invoke(_ button:Row, confirmed:Bool = false) {
        var values = button["payload"] as? Row ?? [:]
        if confirmed { values["values"] = Row() }
        _ = send("page.action",["actionId":button["id"] as? String ?? "", "payload":values])
    }
    func block(_ menu:Bool) throws -> Row {
        let all = send(menu ? "popover.render" : "page.render")
        return try #require((all["blocks"] as? [Row])?.first)
    }
    func first(_ menu:Bool = false) throws -> Row {
        let panel = try #require(try block(menu)["panel"] as? Row)
        return try #require((panel["items"] as? [Row])?.first)
    }
}

@Test func stopIsOneRequestForThatRunAndLateReceiptsCannotRewriteIt() async throws {
    var pending = task("r",.workdays,false)
    pending.lastOutcome = .failed
    let harness = ActionHarness([pending])
    let initial = try harness.first(true)
    #expect(initial["detail"] as? String == "未完成")
    #expect(initial["subtitle"] as? String == "已暂停 · 周一至周五 09:15")
    #expect(harness.send("menubar.render")["sidebarText"] as? String == "未完成")
    let retry = try #require((initial["actions"] as? [Row])?.first)
    #expect(retry["form"] != nil)
    harness.invoke(retry)
    #expect(harness.starts == 0)
    harness.invoke(retry,confirmed:true)
    #expect(harness.starts == 1)
    let run = try harness.first()
    #expect(harness.send("menubar.render")["sidebarText"] as? String == "运行中")
    let stop = try #require((run["actions"] as? [Row])?.first)
    harness.invoke(stop)
    harness.invoke(stop)
    #expect(harness.stops == 1)
    let stopping = try harness.first(true)
    #expect(stopping["detail"] as? String == "停止中")
    #expect((stopping["actions"] as? [Row])?.isEmpty != false)
    try await harness.finish(0,.stopped)
    try await harness.finish(0,.succeeded)
    #expect(harness.server.currentConfigSnapshot().scripts.first?.lastOutcome == .stopped)
    let again = try #require((try harness.first()["actions"] as? [Row])?.first)
    harness.invoke(again,confirmed:true)
    harness.invoke(stop)
    #expect(harness.stops == 1)
    #expect(harness.server.currentConfigSnapshot().scripts.first?.schedule.enabled == false)
    try await harness.finish(1,.succeeded)
    harness.server.shutdownSync()
}

@Test func createOnlyFromAnEmptyMenuOrAWindowWithSpace() throws {
    let empty = ActionHarness([])
    let create = try #require(try empty.block(true)["action"] as? Row)
    #expect(create["openInWindow"] as? Bool == true)
    #expect(create["form"] != nil)
    let full = ActionHarness((0..<32).map { task("c\($0)",.manual) })
    let mini = try #require(try full.block(true)["panel"] as? Row)
    #expect(mini["actions"] == nil)
    #expect(full.send("page.render")["headerActions"] == nil)
    let one = ActionHarness([task("p",.daily,false)])
    let menu = try #require(try one.block(true)["panel"] as? Row)
    #expect(menu["actions"] == nil)
    let editor = try #require((try one.first()["actions"] as? [Row])?.last?["form"] as? Row)
    let clock = try #require((editor["fields"] as? [Row])?.last)
    #expect((clock["notice"] as? String)?.contains("暂停") == true)
    #expect(clock["submitWhenVisible"] == nil)
    #expect(one.send("menubar.render")["sidebarText"] as? String == "1 项")
}


@Test func expiredOneShotAndChangedTargetsCannotReuseConsentOrOldResults() throws {
    var one = task("a",.manual)
    one.schedule = .init(kind:.once,onceAt:triggerNow.addingTimeInterval(10),updatedAt:triggerNow)
    var other = task("b",.manual)
    other.scriptPath = "/example/other.sh"
    let store = TriggerStore(initialConfig:.init(scripts:[one,other]))
    let saved = try #require(store.removeTask(id:one.id))
    store.recordExecutionResult(scriptID:other.id,scriptName:other.displayName,source:.manual,
        result:.init(outcome:.succeeded,durationSeconds:0.2),finishedAt:triggerNow)
    #expect(store.restoreTask(saved,now:triggerNow.addingTimeInterval(40)))
    #expect(store.script(id:one.id)?.schedule.isArmed == false)
    #expect(store.script(id:other.id)?.lastOutcome == .succeeded)

    let privateMarker = "synthetic_argument_should_not_be_projected"
    let command = CustomScriptTrigger(id:"a", targetKind:.shellCommand,commandOrURL:"echo \(privateMarker)")
    let harness = ActionHarness([command])
    let item = try harness.first()
    #expect(!String(describing:item).contains(privateMarker) && !String(describing:item).contains("synthetic_argument"))
    let actions = try #require(item["actions"] as? [Row])
    let run = try #require(actions.first)
    let edit = try #require(actions.last)
    var payload = try #require(edit["payload"] as? Row)
    payload["values"] = ["frequency":"daily","time":"10:20"]
    _ = harness.send("page.action",["actionId":"save-task","payload":payload])
    harness.invoke(run,confirmed:true)
    #expect(harness.starts == 0)
    harness.server.shutdownSync()
}

@Test func stopWaitsForSpawnedChildEvenAfterGroupLeaderExits() throws {
    final class Outcome: @unchecked Sendable {
        let lock = NSLock()
        var result: TriggerRunOutcome?
        func set(_ value: TriggerRunOutcome) { lock.withLock { result = value } }
        func read() -> TriggerRunOutcome? { lock.withLock { result } }
    }
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true)
    defer { try? FileManager.default.removeItem(at:dir) }
    // This child ignores the polite stop. Even on a failed test it will exit after three seconds.
    let child = dir.appendingPathComponent("child")
    let task = CustomScriptTrigger(id:"test",targetKind:.shellCommand,
       commandOrURL:"/bin/sh -c 'trap \"\" TERM; echo $$ > \"\(child.path)\"; exec /bin/sleep 3' & wait")
    let runner = ProcessGroupScriptRunner(homeDirectory:dir.path)
    let outcome = Outcome()
    let handle = runner.start(script:task,locale:.en) { outcome.set($0.outcome) }
    for _ in 0..<200 where !FileManager.default.fileExists(atPath:child.path) { usleep(5000) }
    let childPID = try #require(Int32(try String(contentsOf:child,encoding:.utf8).trimmingCharacters(in:.whitespacesAndNewlines)))
    #expect(childPID > 1)
    handle.stopSync()
    #expect(outcome.read() == .stopped)
    for _ in 0..<40 where kill(childPID,0) == 0 { usleep(5000) }
    #expect(kill(childPID,0) == -1 && errno == ESRCH)
}
