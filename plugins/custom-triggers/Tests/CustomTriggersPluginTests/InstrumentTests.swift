import Foundation
import Testing
@testable import CustomTriggersCore

@Test func controlsPreserveSchedulesAndConfirmation() throws {
    let now = Date(timeIntervalSince1970: 1_797_100_000)
    let rules = [TriggerSchedule(kind: .workdays, timeMinutes: 1110),TriggerSchedule(kind: .daily, timeMinutes: 555),TriggerSchedule()]
    let names = ["整理下载目录","打开常用项目","汇总本周记录"]
    var scripts = rules.indices.map { i in
        CustomScriptTrigger(id: String(i), name: names[i], scriptPath: "/example/test.sh", confirmBeforeRun: true, schedule: rules[i])
    }
    scripts[0].lastRunAt = now
    scripts[0].lastOutcome = .succeeded
    scripts[1].lastRunAt = Calendar.current.date(byAdding:.day,value:-1,to:now)
    scripts[1].lastOutcome = .succeeded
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
        #expect(fields.compactMap { $0["key"] as? String } == ["scriptPath","frequency","time"])
        #expect(fields[0]["kind"] as? String == "file")
        #expect(fields[1]["defaultValue"] as? String == "manual")
        let condition = try #require(fields[2]["visibleWhen"] as? [String:[String]])
        #expect(condition["frequency"] == ["daily","workdays"])
        #expect(fields[2]["notice"] != nil)
        #expect(fields[2]["submitWhenVisible"] as? String == locale.t("保存并启用","Save and enable"))
        #expect(header.count == 1)
        #expect(blocks.count == 1)
        try capture("trigger"+suffix, doc)
        let mini = TriggerPresenter.popoverDocument(config: config, snapshot: snap, activeRuns: [:],
                    hostSupportsFilePicker: true, homeDirectory: "/example", locale: locale, now: now, instruments: true)
        let miniBlocks = try #require(mini["blocks"] as? [[String:Any]])
        let commands = try #require(miniBlocks.first?["panel"] as? [String:Any])
        let rows = try #require(commands["items"] as? [[String:Any]])
        #expect((rows[0]["subtitle"] as? String)?.hasPrefix(locale.t("工作日","Weekdays")) == true)
        #expect((rows[0]["actions"] as? [[String:Any]])?.first?["form"] != nil)
        #expect(rows[0]["detail"] as? String == TriggerTimeHelper.formatClockDate(now) + " " + locale.t("已完成","Completed"))
        #expect(rows[0]["tone"] as? String == "success")
        #expect(list[0]["tone"] as? String == "success")
        #expect(rows[1]["tone"] == nil && rows[2]["tone"] == nil)
        #expect(rows[1]["detail"] == nil && rows[2]["detail"] == nil)
        #expect((list[1]["detail"] as? String)?.contains(TriggerTimeHelper.formatMonthDayClock(try #require(scripts[1].lastRunAt))) == true)
        #expect((commands["actions"] as? [[String:Any]])?.first?["id"] as? String == "save-task")
        try capture("trigger-mini"+suffix, mini)
    }
}

private func capture(_ key: String, _ document: [String: Any]) throws {
    let bytes = try JSONSerialization.data(withJSONObject: document)
    #expect(bytes.count < 4_194_304)
    guard let path = ProcessInfo.processInfo.environment["AIBRO_REVIEW_DIR"] else { return }
    let root = URL(fileURLWithPath: path, isDirectory: true)
    try bytes.write(to: root.appendingPathComponent(key + ".json"), options: .atomic)
}

@Test func pauseAndManualConfigurationStayDistinctAndUnpinnedRunCanStop() throws {
    let now = Date(timeIntervalSince1970:1_797_100_000)
    var pinned = CustomScriptTrigger(id:"one",name:"生成周报",scriptPath:"/example/report.sh")
    pinned.showInMenuBar = true
    pinned.lastOutcome = .failed
    pinned.lastRunAt = now
    pinned.lastExitCode = 3
    var other = CustomScriptTrigger(id:"two",name:"整理文件",scriptPath:"/example/tidy.sh",schedule:.init(kind:.workdays,timeMinutes:1110))
    other.showInMenuBar = false
    let log = TriggerExecutionLogEntry(timestamp:now,scriptID:"one",scriptName:"生成周报",source:.manual,outcome:.failed,outputSummary:"Example failed")
    let config = CustomTriggersConfig(scripts:[pinned,other],globalPaused:true,logs:[log])
    let running = ["two":ActiveScriptRunInfo(runID:"a",scriptID:"two",scriptName:"整理文件",source:.manual,startedAt:now.addingTimeInterval(-35))]
    let snap = TriggerScheduleEngine.buildSnapshot(config:config,now:now,calendar:.current)
    for locale in [TriggerLocale.zhHans,.en] {
        let suffix = locale == .en ? "-en" : ""
        let doc = TriggerPresenter.pageDocument(config:config,snapshot:snap,activeRuns:running,banner:nil,hostSupportsFilePicker:true,
                                                 homeDirectory:"/example",locale:locale,now:now,instruments:true)
        let mini = TriggerPresenter.popoverDocument(config:config,snapshot:snap,activeRuns:running,hostSupportsFilePicker:true,
                                                    homeDirectory:"/example",locale:locale,now:now,instruments:true)
        let blocks = try #require(doc["blocks"] as? [[String:Any]])
        let panel = try #require(blocks[0]["panel"] as? [String:Any])
        let items = try #require(panel["items"] as? [[String:Any]])
        #expect(items[0]["toggle"] == nil && items[0]["isOn"] == nil)
        #expect(items[1]["toggle"] == nil)
        #expect((items[1]["actions"] as? [[String:Any]])?.compactMap { $0["id"] as? String } == ["stop-two"])
        let actions = try #require(items[0]["actions"] as? [[String:Any]])
        #expect(actions.last?["id"] as? String == "save-task")
        #expect(String(describing:actions.last).contains("visibleWhen"))
        #expect(String(describing:mini).contains("stop-two"))
        #expect(String(describing:mini).contains(locale.t("未完成","Not completed")))
        #expect(!String(describing:mini).contains(locale.t("恢复自动触发","Resume automation")))
        #expect(!String(describing:mini).contains("Example failed"))
        #expect(String(describing:doc).contains("stop-two"))
        #expect(!String(describing:doc).contains("stop-all"))
        #expect(!String(describing:doc).contains("inspect-log-"))
        #expect(!String(describing:doc).contains("clear-logs"))
        #expect(blocks.count == 1)
        #expect(String(describing:actions.last).contains("remove-task"))
        try capture("trigger-running"+suffix,doc)
        try capture("trigger-running-mini"+suffix,mini)
    }
}


@Test("3.4 文件操作默认为手动，修改和撤销保留原文件、参数与停用状态")
func singleFormEditingPreservesDataAndDoesNotRun() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at:root,withIntermediateDirectories:false)
    defer { try? FileManager.default.removeItem(at:root) }
    let path = root.appendingPathComponent("example.sh")
    let source = Data("# isolated test file".utf8)
    try source.write(to:path)
    let now = Date(timeIntervalSince1970:1_797_100_000)
    let store = TriggerStore()
    _ = store.configure(dataDirectory:root.path,now:now)
    #expect(store.saveTask(id:nil,path:path.path,frequency:"manual",time:"",now:now,locale:.zhHans) == nil)
    let task = try #require(store.config.scripts.first)
    #expect(task.needsRunConsent)
    #expect(!store.hasActiveSchedules)
    #expect(store.saveTask(id:nil,path:path.path,frequency:"manual",time:"",now:now,locale:.zhHans) != nil)
    #expect(store.saveTask(id:task.id,path:path.path,frequency:"workdays",time:"27:00",now:now,locale:.zhHans) != nil)
    #expect(!store.hasActiveSchedules)
    #expect(store.saveTask(id:task.id,path:path.path,frequency:"workdays",time:"09:15",now:now,locale:.zhHans) == nil)
    #expect(store.hasActiveSchedules)
    let removed = try #require(store.removeTask(id:task.id))
    #expect(store.config.scripts.isEmpty)
    #expect(try Data(contentsOf:path) == source)
    #expect(store.restoreTask(removed,now:now))
    #expect(store.config.scripts[0].schedule.timeMinutes == 555)
    #expect(!store.restoreTask(removed,now:now))
    #expect(store.pauseForRemoval(now:now))
    let restarted = TriggerStore()
    _ = restarted.configure(dataDirectory:root.path,now:now)
    #expect(!restarted.hasActiveSchedules)
    #expect(restarted.config.scripts.first?.id == task.id)
    #expect(restarted.config.logs.isEmpty)
    var legacy = task
    legacy.arguments = "--example"
    legacy.customWorkingDirectory = root.path
    legacy.schedule = TriggerSchedule(kind:.onWake)
    let old = TriggerStore(initialConfig:CustomTriggersConfig(scripts:[legacy]))
    #expect(old.saveTask(id:task.id,path:path.path,frequency:"onWake",time:"",now:now,locale:.zhHans) == nil)
    #expect(old.config.scripts.first?.arguments == legacy.arguments)
    #expect(old.config.scripts.first?.customWorkingDirectory == root.path)
    #expect(old.config.scripts.first?.schedule == legacy.schedule)
}

@Test("整体暂停迁移不会误启用其他触发任务")
func individualEnableDoesNotResumeOthers() {
    let a = CustomScriptTrigger(id:"a",name:"one",scriptPath:"/test/a.sh",schedule:.init(kind:.daily,timeMinutes:110))
    let b = CustomScriptTrigger(id:"b",name:"two",scriptPath:"/test/b.sh",schedule:.init(kind:.workdays,timeMinutes:120))
    let store = TriggerStore(initialConfig:.init(scripts:[a,b],globalPaused:true))
    #expect(!store.hasActiveSchedules)
    #expect(store.setScheduleEnabled(id:"b",enabled:true,now:.now))
    #expect(store.hasActiveSchedules)
    #expect(store.script(id:"a")?.schedule.isArmed == false)
    #expect(store.script(id:"b")?.schedule.isArmed == true)
}

@Test func mainOnlyTriggersAreActionableInMenuOnlyWhileRunning() throws {
    let now = Date(timeIntervalSince1970:1_797_100_000)
    let hidden = CustomScriptTrigger(id:"hidden",name:"Only here",scriptPath:"/example/b.sh",showInMenuBar:false)
    let pinned = CustomScriptTrigger(id:"pinned",name:"Visible",scriptPath:"/example/a.sh")
    let run = ActiveScriptRunInfo(runID:"r",scriptID:hidden.id,scriptName:hidden.displayName,source:.manual,startedAt:now)
    for scripts in [[pinned,hidden],[hidden]] {
        let config = CustomTriggersConfig(scripts:scripts,globalPaused:false,logs:[])
        let snapshot = TriggerScheduleEngine.buildSnapshot(config:config,now:now,calendar:.current)
        func popover(_ active: Bool) -> String {
            String(describing: TriggerPresenter.popoverDocument(config:config,snapshot:snapshot,
                activeRuns:active ? [hidden.id:run] : [:],hostSupportsFilePicker:true,homeDirectory:"/example",
                locale:.zhHans,now:now,instruments:true,commandIDs:["hidden":"a","pinned":"b"]))
        }
        let resting = popover(false)
        #expect(!resting.contains("run-hidden"))
        #expect(!resting.contains("Only here"))
        #expect(resting.contains("run-pinned") == (scripts.count > 1))
        #expect(popover(true).contains("stop-hidden"))
        #expect(!popover(true).contains("run-hidden"))
        let page = TriggerPresenter.pageDocument(config:config,snapshot:snapshot,activeRuns:[:],banner:nil,
            hostSupportsFilePicker:true,homeDirectory:"/example",locale:.zhHans,now:now,instruments:true)
        #expect(String(describing:page).contains("run-hidden"))
    }
}
