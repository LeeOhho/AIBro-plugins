import Foundation
import Testing
@testable import AITasksCore

private func process(
    pid: Int32,
    ppid: Int32 = 1,
    elapsed: Int = 30,
    state: String = "S",
    cpu: Double = 0,
    command: String
) -> ListedProcess {
    ListedProcess(pid: pid, ppid: ppid, elapsedSeconds: elapsed, state: state, cpuPercent: cpu, command: command)
}

@Test("ps parser reads etime, state, and the remainder as the command")
func parseProcessList() {
    let text = """
      42  7 01:02:03 R  12.5 /opt/homebrew/bin/claude --resume
      9  1 1-02:00:00 S  0.0 /usr/bin/login
      3  1 00:04 Z  0.0 <defunct>
    """
    let parsed = TaskSession.parseProcessList(text)
    #expect(parsed.count == 2)
    #expect(parsed[0].pid == 42)
    #expect(parsed[0].ppid == 7)
    #expect(parsed[0].elapsedSeconds == 3_723)
    #expect(parsed[0].state == "R")
    #expect(parsed[0].cpuPercent == 12.5)
    #expect(parsed[0].command == "/opt/homebrew/bin/claude --resume")
    #expect(parsed[1].elapsedSeconds == 93_600)
}

@Test("elapsed formatting stays short")
func formatElapsed() {
    #expect(TaskSession.formatElapsed(8) == "8s")
    #expect(TaskSession.formatElapsed(125) == "2m")
    #expect(TaskSession.formatElapsed(3_700) == "1h 1m")
    #expect(TaskSession.formatElapsed(90_000) == "1d 1h")
    #expect(TaskSession.formatElapsed(-1) == "—")
}

@Test("known agent executables match and GUI apps do not")
func matchAgents() {
    #expect(TaskSession.toolName(command: "claude", executablePath: "/opt/homebrew/bin/claude") == "Claude Code")
    #expect(TaskSession.toolName(command: "codex exec", executablePath: "/usr/local/bin/codex") == "Codex")
    #expect(TaskSession.toolName(
        command: "node /Users/lee/.npm/@anthropic-ai/claude-code/cli.js",
        executablePath: "/usr/local/bin/node"
    ) == "Claude Code")
    #expect(TaskSession.toolName(
        command: "/Applications/Cursor.app/Contents/MacOS/Cursor",
        executablePath: "/Applications/Cursor.app/Contents/MacOS/Cursor"
    ) == nil)
    #expect(TaskSession.toolName(
        command: "node server.js",
        executablePath: "/usr/local/bin/node"
    ) == nil)
    #expect(TaskSession.toolName(command: "pi", executablePath: "/usr/bin/pi") == nil)
    #expect(TaskSession.toolName(command: "pi", executablePath: "/opt/homebrew/bin/pi") == "PI")
    #expect(TaskSession.toolName(
        command: "/opt/homebrew/bin/aibro-plugin-ai-tasks",
        executablePath: "/opt/homebrew/bin/aibro-plugin-ai-tasks"
    ) == nil)
    #expect(TaskSession.toolName(
        command: "copilot-language-server",
        executablePath: "/opt/homebrew/bin/copilot-language-server"
    ) == nil)
    #expect(TaskSession.toolName(
        command: "/Applications/Antigravity.app/Contents/MacOS/Antigravity",
        executablePath: "/Applications/Antigravity.app/Contents/MacOS/Antigravity"
    ) == "AntiGravity")
    #expect(TaskSession.toolName(
        command: "/Applications/Antigravity.app/Contents/MacOS/Antigravity Helper --type=gpu-process",
        executablePath: "/Applications/Antigravity.app/Contents/MacOS/Antigravity Helper"
    ) == nil)
    #expect(TaskSession.identify(
        command: "/Applications/WorkBuddy.app/Contents/MacOS/WorkBuddy",
        executablePath: "/Applications/WorkBuddy.app/Contents/MacOS/WorkBuddy"
    ) == AgentIdentity(name: "WorkBuddy", resident: true))
    #expect(TaskSession.identify(
        command: "/Applications/ZCode.app/Contents/MacOS/ZCode Helper --type=gpu-process",
        executablePath: "/Applications/ZCode.app/Contents/MacOS/ZCode Helper"
    ) == nil)
    #expect(TaskSession.identify(
        command: "/Applications/ZCode.app/Contents/MacOS/ZCode",
        executablePath: "/Applications/ZCode.app/Contents/MacOS/ZCode"
    ) == AgentIdentity(name: "zCode", resident: true))
    #expect(TaskSession.identify(
        command: "node /opt/antigravity/antigravity-codex-daemon.mjs",
        executablePath: "/usr/local/bin/node"
    ) == AgentIdentity(name: "AntiGravity", resident: true))
    #expect(TaskSession.identify(
        command: "/opt/homebrew/bin/agy",
        executablePath: "/opt/homebrew/bin/agy"
    ) == AgentIdentity(name: "AntiGravity", resident: false))
}

@Test("child agents collapse into the parent session")
func collapseChildren() {
    let processes = [
        process(pid: 10, state: "S", cpu: 0.2, command: "/opt/homebrew/bin/claude"),
        process(pid: 11, ppid: 10, state: "R", cpu: 40, command: "node /opt/claude-code/cli.js"),
    ]
    let paths: [Int32: String] = [
        10: "/opt/homebrew/bin/claude",
        11: "/usr/local/bin/node",
    ]
    let tasks = TaskSession.assemble(processes: processes, executablePaths: paths, projectNames: [:], showProject: true, selfPID: 1)
    #expect(tasks.map(\.pid) == [10])
    #expect(tasks[0].toolName == "Claude Code")
    #expect(tasks[0].phase == .running)
}

@Test("running agents sort ahead of idle ones")
func sortRunningFirst() {
    let processes = [
        process(pid: 2, elapsed: 500, state: "S", cpu: 0, command: "codex"),
        process(pid: 3, elapsed: 20, state: "R", cpu: 10, command: "gemini"),
    ]
    let paths: [Int32: String] = [2: "/opt/homebrew/bin/codex", 3: "/opt/homebrew/bin/gemini"]
    let tasks = TaskSession.assemble(processes: processes, executablePaths: paths, projectNames: [:], showProject: false, selfPID: 99)
    #expect(tasks.map(\.toolName) == ["Gemini", "Codex"])
}

@Test("project names keep only the last path component")
func projectNames() {
    #expect(TaskSession.projectBasename(cwd: "/Users/lee/Desktop/work/AIBro", home: "/Users/lee") == "AIBro")
    #expect(TaskSession.projectBasename(cwd: "/Users/lee", home: "/Users/lee") == nil)
    #expect(TaskSession.projectBasename(cwd: "/opt/homebrew/bin", home: "/Users/lee") == nil)
    #expect(TaskSession.projectBasename(cwd: "/Users/lee/.codex", home: "/Users/lee") == nil)
    #expect(TaskSession.projectBasename(cwd: "/Users/lee/Library/Application Support/AI Bro", home: "/Users/lee") == nil)
    #expect(TaskSession.parseLsofCwd("p42\nfcwd\nn/Users/lee/Desktop/work/AIBro\n")[42] == "/Users/lee/Desktop/work/AIBro")
}

@Test("menu bar is idle with no tasks and names the single running agent")
func menuBarCopy() {
    let idle = TaskPresenter.menuBarPayload(snapshot: .empty, options: TaskOptions())
    #expect(idle["compactText"] as? String == "空闲")
    #expect(idle["tone"] as? String == "neutral")
    #expect(idle["gaugeFraction"] == nil)

    var english = TaskOptions()
    english.english = true
    let idleEn = TaskPresenter.menuBarPayload(snapshot: .empty, options: english)
    #expect(idleEn["compactText"] as? String == "Idle")

    let snapshot = AITaskSnapshot(collectedAt: .now, tasks: [
        AITask(pid: 7, toolName: "Codex", elapsedSeconds: 720, phase: .running, project: "AIBro"),
    ])
    let payload = TaskPresenter.menuBarPayload(snapshot: snapshot, options: TaskOptions())
    #expect(payload["compactText"] as? String == "Codex 12m")
    #expect(payload["standardText"] as? String == "Codex 12m · AIBro")
    #expect(payload["tone"] as? String == "healthy")

    let many = AITaskSnapshot(collectedAt: .now, tasks: [
        AITask(pid: 7, toolName: "Codex", elapsedSeconds: 720, phase: .running, project: nil),
        AITask(pid: 8, toolName: "Gemini", elapsedSeconds: 30, phase: .waiting, project: nil),
    ])
    let manyPayload = TaskPresenter.menuBarPayload(snapshot: many, options: english)
    #expect(manyPayload["compactText"] as? String == "2")
    #expect(manyPayload["standardText"] as? String == "2 tasks")
}

@Test("empty page renders a single clean empty card and active page aligns summary cards without duplicate header refresh")
func pageEmptyAndList() throws {
    let page = TaskPresenter.pageDocument(snapshot: .empty, options: TaskOptions())
    #expect(page["title"] as? String == "AI 任务")
    let blocks = try #require(page["blocks"] as? [[String: Any]])
    #expect(blocks.count == 1)
    #expect(blocks[0]["type"] as? String == "empty")

    let snapshot = AITaskSnapshot(collectedAt: .now, tasks: [
        AITask(pid: 4, toolName: "Claude Code", elapsedSeconds: 5, phase: .running, project: "AIBro"),
    ])
    let live = TaskPresenter.pageDocument(snapshot: snapshot, options: TaskOptions())
    let liveBlocks = try #require(live["blocks"] as? [[String: Any]])
    #expect(!liveBlocks.contains { ($0["type"] as? String) == "empty" })
    let metrics = try #require(liveBlocks.first { ($0["id"] as? String) == "task-summary" })
    let items = try #require(metrics["items"] as? [[String: Any]])
    #expect(items[0]["detail"] as? String == "1 个进行中")
    #expect(items[1]["detail"] as? String == "Claude Code")
    let list = try #require(liveBlocks.first { ($0["type"] as? String) == "list" })
    let rows = try #require(list["rows"] as? [[String: Any]])
    #expect(rows[0]["title"] as? String == "Claude Code")
    #expect(rows[0]["subtitle"] as? String == "AIBro")
    #expect(rows[0]["value"] as? String == "5s")
    let actions = try #require(live["headerActions"] as? [[String: Any]])
    #expect(actions.isEmpty)
}

@Test("resident Cursor helpers stay hidden until they are actually busy")
func residentCursorHelper() {
    let now = Date(timeIntervalSince1970: 1_000)
    let idle = AITask(pid: 5, toolName: "Cursor Agent", elapsedSeconds: 1_200, phase: .waiting, project: "AIBro", resident: true)
    let cli = AITask(pid: 6, toolName: "Codex", elapsedSeconds: 40, phase: .waiting, project: nil)
    var memory: [Int32: ResidentMemory] = [:]
    let hidden = TaskSession.refineResident(tasks: [idle, cli], now: now, memory: &memory)
    #expect(hidden.map(\.pid) == [6])
    #expect(memory.isEmpty)

    let busy = AITask(pid: 5, toolName: "Cursor Agent", elapsedSeconds: 1_200, phase: .running, project: "AIBro", resident: true)
    let started = TaskSession.refineResident(tasks: [busy], now: now, memory: &memory)
    #expect(started.map(\.elapsedSeconds) == [0])
    let later = TaskSession.refineResident(tasks: [busy], now: now.addingTimeInterval(9), memory: &memory)
    #expect(later.map(\.elapsedSeconds) == [9])

    let paused = AITask(pid: 5, toolName: "Cursor Agent", elapsedSeconds: 1_200, phase: .waiting, project: "AIBro", resident: true)
    let grace = TaskSession.refineResident(tasks: [paused], now: now.addingTimeInterval(15), memory: &memory)
    #expect(grace.map(\.phase) == [.waiting])
    let gone = TaskSession.refineResident(tasks: [paused], now: now.addingTimeInterval(30), memory: &memory)
    #expect(gone.isEmpty)
}

@Test("Antigravity.app counts while a renderer is busy and ignores GPU helpers")
func antigravityAppBusy() {
    let app = "/Applications/Antigravity.app/Contents/MacOS/Antigravity"
    let renderer = "/Applications/Antigravity.app/Contents/MacOS/Antigravity Helper (Renderer) --type=renderer"
    let gpu = "/Applications/Antigravity.app/Contents/MacOS/Antigravity Helper --type=gpu-process"
    let language = "/Applications/Antigravity.app/Contents/Resources/bin/language_server"
    let paths: [Int32: String] = [
        10: app,
        11: "/Applications/Antigravity.app/Contents/MacOS/Antigravity Helper (Renderer)",
        12: "/Applications/Antigravity.app/Contents/MacOS/Antigravity Helper",
        13: language,
    ]
    let busy = TaskSession.assemble(
        processes: [
            process(pid: 10, elapsed: 90_000, state: "S", cpu: 0.1, command: app),
            process(pid: 11, ppid: 10, elapsed: 80_000, state: "R", cpu: 26, command: renderer),
            process(pid: 12, ppid: 10, elapsed: 90_000, state: "S", cpu: 42, command: gpu),
            process(pid: 13, ppid: 10, elapsed: 90_000, state: "S", cpu: 0.4, command: language),
        ],
        executablePaths: paths,
        projectNames: [:],
        showProject: false,
        selfPID: 1
    )
    #expect(busy.map(\.pid) == [10])
    #expect(busy[0].toolName == "AntiGravity")
    #expect(busy[0].phase == .running)
    #expect(busy[0].resident)

    let now = Date(timeIntervalSince1970: 5_000)
    var memory: [Int32: ResidentMemory] = [:]
    let shown = TaskSession.refineResident(tasks: busy, now: now, memory: &memory)
    #expect(shown.map(\.elapsedSeconds) == [0])

    let idle = TaskSession.assemble(
        processes: [
            process(pid: 10, elapsed: 90_000, state: "S", cpu: 0.1, command: app),
            process(pid: 11, ppid: 10, elapsed: 80_000, state: "S", cpu: 0.2, command: renderer),
            process(pid: 12, ppid: 10, elapsed: 90_000, state: "S", cpu: 40, command: gpu),
        ],
        executablePaths: paths,
        projectNames: [:],
        showProject: false,
        selfPID: 1
    )
    var fresh: [Int32: ResidentMemory] = [:]
    #expect(TaskSession.refineResident(tasks: idle, now: now, memory: &fresh).isEmpty)
}

@Test("two running AntiGravity conversations stay separate")
func antigravitySessionsSplit() {
    let app = AITask(
        pid: 10,
        toolName: "AntiGravity",
        elapsedSeconds: 90_000,
        phase: .running,
        project: nil,
        resident: true
    )
    let cli = AITask(pid: 8, toolName: "Codex", elapsedSeconds: 40, phase: .waiting, project: nil)
    let now = Date(timeIntervalSince1970: 1_767_000_000)
    let text = """
    e638a7f5-da2f-468f-a753-578cc5bb2854\u{1f}["file:///Users/lee/Desktop/work/AIBro"]\u{1f}2026-12-06 07:15:07.000000+00:00
    fd8f672c-8b81-4338-9ccb-4785ece199da\u{1f}["file:///Users/lee/Desktop/work/watch"]\u{1f}2026-12-06 07:12:47.000000+00:00
    not-a-session\u{1f}[]\u{1f}
    """
    let sessions = TaskSession.parseAntigravitySessions(text, home: "/Users/lee")
    #expect(sessions.map(\.project) == ["AIBro", "watch"])
    let tasks = TaskSession.applyingAntigravitySessions(tasks: [app, cli], sessions: sessions, now: now)
    #expect(tasks.map(\.toolName) == ["AntiGravity", "AntiGravity", "Codex"])
    #expect(tasks.filter { $0.toolName == "AntiGravity" }.map(\.pid).allSatisfy { $0 < 0 })
    #expect(Set(tasks.map(\.pid)).count == 3)
    #expect(tasks.contains { $0.project == "AIBro" && $0.phase == .running })
    #expect(tasks.contains { $0.project == "watch" && $0.phase == .running })

    let fallback = TaskSession.applyingAntigravitySessions(tasks: [app, cli], sessions: nil, now: now)
    #expect(fallback.map(\.pid) == [10, 8])
}

@Test("an open Codex turn replaces the app process, and an idle host does not")
func codexTurnsSplit() {
    #expect(TaskSession.codexHostIsOpen(command: "/opt/homebrew/bin/codex") == true)
    #expect(TaskSession.codexHostIsOpen(command: "/Applications/Codex.app/Contents/MacOS/Codex") == true)
    #expect(TaskSession.codexHostIsOpen(command: "/Applications/ChatGPT.app/Contents/MacOS/Codex --type=renderer") == true)
    #expect(TaskSession.codexHostIsOpen(command: "/Applications/Safari.app/Contents/MacOS/Safari") == false)

    let now = Date(timeIntervalSince1970: 1_796_500_000)
    let text = """
    01a24713-53a8-7323-aa5b-86a30c6df5ce\u{1f}1796488778\u{1f}inProgress
    01a24715-8e03-7221-b4d6-8f77ee6f550e\u{1f}1796492000\u{1f}inProgress
    01a14002-d730-7d51\u{1f}1792241902\u{1f}inProgress
    01a14002-d730-7d51\u{1f}1792680305\u{1f}completed
    not-valid\u{1f}1\u{1f}inProgress
    """
    var sessions = TaskSession.parseCodexTurns(text)
    let metadata = TaskSession.parseCodexProjects(
        "01a24713-53a8-7323-aa5b-86a30c6df5ce\u{1f}/Users/lee/Desktop/work/AIBro\u{1f}Checkout\u{1f}gpt-5.2\u{1f}high\u{1f}main\n",
        home: "/Users/lee"
    )
    sessions = TaskSession.assignCodexProjects(
        sessions,
        projects: metadata.projects,
        titles: metadata.titles,
        facts: metadata.facts
    )
    #expect(sessions.map(\.id) == [
        "01a24713-53a8-7323-aa5b-86a30c6df5ce",
        "01a24715-8e03-7221-b4d6-8f77ee6f550e",
    ])
    #expect(sessions[0].project == "AIBro")
    #expect(sessions[0].title == "Checkout")
    #expect(sessions[0].facts.model == "gpt-5.2")
    #expect(sessions[0].facts.effort == "high")
    #expect(sessions[0].facts.branch == "main")

    let process = AITask(pid: 20, toolName: "Codex", elapsedSeconds: 90_000, phase: .waiting, project: nil)
    let other = AITask(pid: 21, toolName: "Gemini", elapsedSeconds: 12, phase: .running, project: nil)
    let tasks = TaskSession.applyingCodexSessions(tasks: [process, other], sessions: sessions, now: now)
    #expect(tasks.filter { $0.toolName == "Codex" }.count == 2)
    #expect(tasks.contains { $0.pid == 20 } == false)
    #expect(tasks.contains { $0.toolName == "Gemini" })

    let idle = TaskSession.applyingCodexSessions(tasks: [process, other], sessions: [], now: now)
    #expect(idle.map(\.toolName) == ["Gemini"])
    let fallback = TaskSession.applyingCodexSessions(tasks: [process], sessions: nil, now: now)
    #expect(fallback.map(\.pid) == [20])
}

@Test("indexed sessions keep a short title and surface a decision separately")
func indexedSessionTitles() {
    let now = Date(timeIntervalSince1970: 1_796_500_000)
    let text = """
    sess_live01\u{1f}Checkout\u{1f}/Users/lee/Desktop/work/AIBro\u{1f}1796492000000\u{1f}running
    sess_ask001\u{1f}Approve the edit\u{1f}/Users/lee/Desktop/work/watch\u{1f}1796491000000\u{1f}attention
    sess_idle01\u{1f}Old\u{1f}/Users/lee/Desktop/work/AIBro\u{1f}1796490000000\u{1f}idle
    sess_long1\u{1f}\(String(repeating: "p", count: 49))\u{1f}/Users/lee/Desktop/work/AIBro\u{1f}1796492000000\u{1f}running
    """
    let sessions = TaskSession.parseIndexedSessions(text, home: "/Users/lee")
    #expect(sessions.map(\.id) == ["sess_ask001", "sess_live01", "sess_long1"])
    #expect(sessions[0].phase == .attention)
    #expect(sessions[0].title == "Approve the edit")
    #expect(sessions[1].project == "AIBro")
    #expect(sessions[2].title == nil)
    #expect(TaskSession.sessionTitle("line\none") == nil)

    let process = AITask(pid: 30, toolName: "WorkBuddy", elapsedSeconds: 40, phase: .running, project: nil, resident: true)
    let kept = TaskSession.applyingToolSessions(
        tasks: [process],
        toolName: "WorkBuddy",
        sessions: [],
        now: now,
        replaceWhenEmpty: false
    )
    #expect(kept.map(\.pid) == [30])
    let replaced = TaskSession.applyingToolSessions(
        tasks: [process],
        toolName: "WorkBuddy",
        sessions: sessions,
        now: now,
        replaceWhenEmpty: false
    )
    #expect(replaced.contains { $0.pid == 30 } == false)
    #expect(replaced.first?.phase == .attention)
    #expect(replaced.first?.title == "Approve the edit")

    let page = TaskPresenter.pageDocument(
        snapshot: AITaskSnapshot(collectedAt: now, tasks: replaced),
        options: TaskOptions()
    )
    let blocks = page["blocks"] as? [[String: Any]]
    let rows = (blocks?.first { ($0["type"] as? String) == "list" }?["rows"] as? [[String: Any]])
    #expect(rows?.first?["title"] as? String == "Approve the edit")
    #expect(rows?.first?["badge"] as? String == "待决定")
    #expect(rows?.first?["badgeTone"] as? String == "warning")
    let menu = TaskPresenter.menuBarPayload(
        snapshot: AITaskSnapshot(collectedAt: now, tasks: replaced),
        options: TaskOptions()
    )
    #expect(menu["needsAttention"] as? Bool == true)
    #expect(menu["tone"] as? String == "warning")
}

@Test("status facts stay on the row and tools group only when several are live")
func sessionFactsAndGroups() {
    let line = "sess_fact01\u{1f}Checkout\u{1f}/Users/lee/Desktop/work/AIBro\u{1f}1796492000000\u{1f}failed\u{1f}gpt-5.2\u{1f}high\u{1f}main\u{1f}4\u{1f}12\u{1f}3\u{1f}Bash\u{1f}2\u{1f}9\u{1f}1\u{1f}planner"
    let sessions = TaskSession.parseIndexedSessions(line, home: "/Users/lee")
    #expect(sessions.count == 1)
    #expect(sessions[0].phase == .failed)
    #expect(sessions[0].facts.model == "gpt-5.2")
    #expect(sessions[0].facts.branch == "main")
    #expect(sessions[0].facts.currentTool == "Bash")
    #expect(sessions[0].facts.fileCount == 4)
    #expect(sessions[0].facts.additions == 12)
    #expect(sessions[0].facts.openTodos == 2)
    #expect(sessions[0].facts.stepCount == 9)
    #expect(sessions[0].facts.nested)
    #expect(sessions[0].facts.agentName == "planner")

    let antigravity = "e638a7f5-1111-2222-3333-444444444444\u{1f}[\"file:///Users/lee/Desktop/work/AIBro\"]\u{1f}2026-12-06T07:15:07.000Z\u{1f}AI 订阅\u{1f}12\u{1f}Cascade\u{1f}1"
    let parsed = TaskSession.parseAntigravitySessions(antigravity, home: "/Users/lee")
    #expect(parsed.first?.facts.stepCount == 12)
    #expect(parsed.first?.facts.agentName == "Cascade")
    #expect(parsed.first?.facts.nested == true)
    #expect(parsed.first?.title == "AI 订阅")

    let now = Date(timeIntervalSince1970: 1_796_500_000)
    let tasks = TaskSession.applyingToolSessions(
        tasks: [],
        toolName: "zCode",
        sessions: sessions,
        now: now,
        replaceWhenEmpty: false
    )
    let page = TaskPresenter.pageDocument(snapshot: AITaskSnapshot(collectedAt: now, tasks: tasks), options: TaskOptions())
    let rows = ((page["blocks"] as? [[String: Any]])?.first { ($0["type"] as? String) == "list" }?["rows"] as? [[String: Any]]) ?? []
    #expect(rows.first?["badge"] as? String == "出错")
    #expect(rows.first?["badgeTone"] as? String == "critical")
    #expect(rows.first?["indentLevel"] == nil)
    let subtitle = rows.first?["subtitle"] as? String ?? ""
    #expect(subtitle.contains("Bash"))
    #expect(subtitle.contains("gpt-5.2"))
    #expect(subtitle.contains("+12 -3"))
    let items = ((page["blocks"] as? [[String: Any]])?.first { ($0["id"] as? String) == "task-summary" }?["items"] as? [[String: Any]]) ?? []
    #expect(items.last?["detail"] as? String == "zCode")

    let other = AITask(pid: 2, toolName: "Codex", elapsedSeconds: 10, phase: .running, project: "watch")
    let mixed = TaskPresenter.pageDocument(
        snapshot: AITaskSnapshot(collectedAt: now, tasks: tasks + [other]),
        options: TaskOptions()
    )
    let mixedRows = ((mixed["blocks"] as? [[String: Any]])?.first { ($0["type"] as? String) == "list" }?["rows"] as? [[String: Any]]) ?? []
    #expect(mixedRows.contains { ($0["title"] as? String) == "zCode" && ($0["indentLevel"] as? Int) == nil })
    #expect(mixedRows.contains { ($0["indentLevel"] as? Int) == 1 })
}

@Test("handshake speaks protocol version 1 and follows locale")
func handshakeAndLocale() {
    let collector = StubCollector()
    collector.snapshot = AITaskSnapshot(collectedAt: .now, tasks: [
        AITask(pid: 4, toolName: "Codex", elapsedSeconds: 10, phase: .waiting, project: "AIBro"),
    ])
    let box = ResponseBox()
    let server = AITasksServer(collector: collector, writer: { box.append($0) }, enableTimer: false)
    server.handleMessageSync([
        "jsonrpc": "2.0",
        "id": 1,
        "method": "plugin.handshake",
        "params": ["protocolVersion": 1, "locale": "zh-Hans", "options": ["refreshSeconds": "5"]],
    ])
    let handshake = box.messages.first { $0["id"] as? Int == 1 }
    let result = handshake?["result"] as? [String: Any]
    #expect(result?["protocolVersion"] as? Int == 1)
    #expect(result?["pluginID"] as? String == "com.aibro.plugin.ai-tasks")

    box.clear()
    server.handleMessageSync([
        "jsonrpc": "2.0",
        "method": "plugin.localeChanged",
        "params": ["locale": "en"],
    ])
    let pushed = box.messages.first { ($0["method"] as? String) == "host.menubar.push" }
    let params = pushed?["params"] as? [String: Any]
    #expect(params?["pluginName"] as? String == "AI Tasks")
    #expect(params?["compactText"] as? String == "Codex 10s")

    box.clear()
    server.handleMessageSync([
        "jsonrpc": "2.0",
        "id": 2,
        "method": "page.render",
    ])
    let page = (box.messages.first { $0["id"] as? Int == 2 }?["result"] as? [String: Any])
    #expect(page?["title"] as? String == "AI Tasks")
    #expect(page?["subtitle"] as? String == "1 waiting · Every 5s")
    #expect(params?["tone"] as? String == "neutral")
}

private final class StubCollector: AgentProcessCollecting, @unchecked Sendable {
    var snapshot = AITaskSnapshot.empty
    func collect(showProject: Bool) -> AITaskSnapshot? { snapshot }
}

private final class ResponseBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [[String: Any]] = []

    func append(_ message: [String: Any]) {
        lock.withLock { storage.append(message) }
    }

    var messages: [[String: Any]] {
        lock.withLock { storage }
    }

    func clear() {
        lock.withLock { storage.removeAll() }
    }
}
