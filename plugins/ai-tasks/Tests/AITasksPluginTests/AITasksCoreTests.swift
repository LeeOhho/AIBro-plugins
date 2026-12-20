import Foundation
import SQLite3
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

private func makeScratchDirectory(name: String) throws -> URL {
    let base: URL
    if let root = ProcessInfo.processInfo.environment["AIBRO_TEST_SCRATCH_ROOT"], !root.isEmpty {
        base = URL(fileURLWithPath: root, isDirectory: true)
    } else {
        base = FileManager.default.temporaryDirectory
    }
    let dir = base.appendingPathComponent("ai-tasks-\(name)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

private func execSQLite(at path: String, sql: String) throws {
    let dir = URL(fileURLWithPath: path).deletingLastPathComponent()
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    var db: OpaquePointer?
    let openCode = sqlite3_open_v2(path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil)
    guard openCode == SQLITE_OK, let db else {
        if let db { sqlite3_close_v2(db) }
        throw NSError(domain: "SQLiteTest", code: Int(openCode))
    }
    defer { sqlite3_close_v2(db) }
    var errorMessage: UnsafeMutablePointer<CChar>?
    let execCode = sqlite3_exec(db, sql, nil, nil, &errorMessage)
    if let errorMessage {
        let message = String(cString: errorMessage)
        sqlite3_free(errorMessage)
        throw NSError(domain: "SQLiteTest", code: Int(execCode), userInfo: [NSLocalizedDescriptionKey: message])
    }
    guard execCode == SQLITE_OK else {
        throw NSError(domain: "SQLiteTest", code: Int(execCode))
    }
}

private func checkpointAndRemoveWALSidecars(at path: String) throws {
    try execSQLite(at: path, sql: "PRAGMA wal_checkpoint(TRUNCATE);")
    for suffix in ["-shm", "-wal"] {
        let sidecar = path + suffix
        if FileManager.default.fileExists(atPath: sidecar) {
            try FileManager.default.removeItem(atPath: sidecar)
        }
    }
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

@Test("elapsed formatting stays short and renders unknown as em-dash")
func formatElapsed() {
    #expect(TaskSession.formatElapsed(8) == "8s")
    #expect(TaskSession.formatElapsed(125) == "2m")
    #expect(TaskSession.formatElapsed(3_700) == "1h 1m")
    #expect(TaskSession.formatElapsed(90_000) == "1d 1h")
    #expect(TaskSession.formatElapsed(-1) == "—")
    #expect(TaskSession.formatElapsed(nil) == "—")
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
    ) == AgentIdentity(name: "AntiGravity", resident: true))
    #expect(TaskSession.identify(
        command: "/opt/homebrew/bin/claude -p \"fix tests\"",
        executablePath: "/opt/homebrew/bin/claude"
    ) == AgentIdentity(name: "Claude Code", resident: false))
    #expect(TaskSession.identify(
        command: "/opt/homebrew/bin/codex exec \"run build\"",
        executablePath: "/opt/homebrew/bin/codex"
    ) == AgentIdentity(name: "Codex", resident: false))

    // Desktop & CLI host matchers for session index overlays.
    #expect(TaskSession.opencodeHostIsOpen(command: "/Applications/OpenCode.app/Contents/MacOS/OpenCode"))
    #expect(TaskSession.hermesHostIsOpen(command: "/Applications/Hermes.app/Contents/MacOS/Hermes"))
    #expect(TaskSession.hermesHostIsOpen(command: "/Users/lee/.hermes/tools/python/bin/python3 -- /Users/lee/.hermes/bin/hermes gateway run"))
    #expect(TaskSession.minimaxHostIsOpen(command: "/Applications/MiniMax Inside Code.app/Contents/MacOS/MiniMax Inside Code"))
    #expect(TaskSession.zcodeHostIsOpen(command: "zcode-cli"))
    #expect(TaskSession.codexHostIsOpen(command: "node /usr/local/lib/node_modules/@openai/codex/bin/codex.js"))
    #expect(TaskSession.codexHostIsOpen(command: "/Users/lee/.nvm/bin/node /Users/lee/.gemini/antigravity/scripts/antigravity-codex-daemon.mjs") == false)
    #expect(TaskSession.codexHostIsOpen(command: "/Users/lee/.codex/plugins/cache/openai-bundled/chrome/latest/ChatGPT for Chrome") == false)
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

@Test("menu bar is idle with no tasks, names the single running agent, and omits unknown elapsed")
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
    #expect(payload["compactText"] as? String == "CDX 12m")
    #expect(payload["standardText"] as? String == "Codex 12m · AIBro")
    #expect(payload["tone"] as? String == "healthy")
    #expect(payload["gaugeFraction"] as? Double == 1.0)

    let unknownElapsed = AITaskSnapshot(collectedAt: .now, tasks: [
        AITask(pid: 9, toolName: "AntiGravity", elapsedSeconds: nil, phase: .running, project: "AIBro"),
    ])
    let unknownPayload = TaskPresenter.menuBarPayload(snapshot: unknownElapsed, options: TaskOptions())
    #expect(unknownPayload["compactText"] as? String == "AG")
    #expect(unknownPayload["standardText"] as? String == "AntiGravity · AIBro")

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
    #expect(page["subtitle"] as? String == "实时监测本机 AI 代理")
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
    #expect(items[0]["detail"] as? String == "1 个运行中")
    #expect(items[1]["detail"] as? String == "Claude Code")
    let list = try #require(liveBlocks.first { ($0["type"] as? String) == "list" })
    let rows = try #require(list["rows"] as? [[String: Any]])
    #expect(rows[0]["title"] as? String == "Claude Code")
    #expect(rows[0]["subtitle"] as? String == "AIBro")
    #expect(rows[0]["value"] as? String == "5s")
    let actions = try #require(live["headerActions"] as? [[String: Any]])
    #expect(actions.isEmpty)

    // Unknown elapsed renders "—" in both longest summary card and row (never fakes "0s").
    let unknownPage = TaskPresenter.pageDocument(
        snapshot: AITaskSnapshot(collectedAt: .now, tasks: [
            AITask(pid: 5, toolName: "AntiGravity", elapsedSeconds: nil, phase: .running, project: nil),
        ]),
        options: TaskOptions()
    )
    let unknownBlocks = try #require(unknownPage["blocks"] as? [[String: Any]])
    let unknownItems = try #require(unknownBlocks.first { ($0["id"] as? String) == "task-summary" }?["items"] as? [[String: Any]])
    #expect(unknownItems[1]["value"] as? String == "—")
    let unknownRows = try #require(unknownBlocks.first { ($0["type"] as? String) == "list" }?["rows"] as? [[String: Any]])
    #expect(unknownRows[0]["value"] as? String == "—")
}

@Test("resident Cursor helpers stay hidden until they are actually busy")
func residentCursorHelper() {
    let now = Date(timeIntervalSince1970: 1_796_500_000)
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
    let grace = TaskSession.refineResident(tasks: [paused], now: now.addingTimeInterval(25), memory: &memory)
    #expect(grace.map(\.phase) == [.waiting])
    let gone = TaskSession.refineResident(tasks: [paused], now: now.addingTimeInterval(35), memory: &memory)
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

    let now = Date(timeIntervalSince1970: 1_796_500_000)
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

@Test("two running AntiGravity conversations stay separate, drop stale ghosts, and handle year-0001 subagent starts")
func antigravitySessionsSplit() throws {
    let app = AITask(
        pid: 10,
        toolName: "AntiGravity",
        elapsedSeconds: 90_000,
        phase: .running,
        project: nil,
        resident: true
    )
    let cli = AITask(pid: 8, toolName: "Codex", elapsedSeconds: 40, phase: .waiting, project: nil)
    let now = try #require(TaskSession.parseTimestamp("2026-12-06T07:20:00Z"))
    let text = """
    e638a7f5-da2f-468f-a753-578cc5bb2854\u{1f}["file:///Users/lee/Desktop/work/AIBro"]\u{1f}2026-12-06 07:15:07.000000+00:00\u{1f}Main\u{1f}12\u{1f}Cascade\u{1f}0\u{1f}2026-12-06 07:19:40.000000+00:00
    fd8f672c-8b81-4338-9ccb-4785ece199da\u{1f}["file:///Users/lee/Desktop/work/watch"]\u{1f}0001-01-01 00:00:00+00:00\u{1f}Sub\u{1f}4\u{1f}Subagent\u{1f}1\u{1f}2026-12-06 07:19:50.000000+00:00
    a1111111-2222-3333-4444-555555555555\u{1f}["file:///Users/lee/Desktop/work/old"]\u{1f}2026-08-01 07:12:47.000000+00:00\u{1f}Ghost\u{1f}2\u{1f}\u{1f}0\u{1f}2026-08-01 07:12:47.000000+00:00
    not-a-session\u{1f}[]\u{1f}
    """
    let sessions = TaskSession.parseAntigravitySessions(text, home: "/Users/lee")
    #expect(sessions.count == 3)

    let tasks = TaskSession.applyingAntigravitySessions(tasks: [app, cli], sessions: sessions, now: now)
    // Ghost from August is dropped; live main + year-0001 subagent with fresh modified time stay.
    #expect(tasks.map(\.toolName) == ["AntiGravity", "AntiGravity", "Codex"])
    #expect(tasks.contains { $0.title == "Ghost" } == false)
    let subagent = try #require(tasks.first { $0.title == "Sub" })
    #expect(subagent.elapsedSeconds == nil)
    #expect(subagent.project == "watch")

    // Respects showProject == false across indexed sessions too.
    let hiddenProjects = TaskSession.applyingAntigravitySessions(tasks: [app], sessions: sessions, now: now, showProject: false)
    #expect(hiddenProjects.allSatisfy { $0.project == nil })

    let fallback = TaskSession.applyingAntigravitySessions(tasks: [app, cli], sessions: nil, now: now)
    #expect(fallback.map(\.pid) == [10, 8])
}

@Test("an open Codex turn replaces the app process, stale or pre-restart turns are dropped, and idle host clears fallback")
func codexTurnsSplit() {
    #expect(TaskSession.codexHostIsOpen(command: "/opt/homebrew/bin/codex") == true)
    #expect(TaskSession.codexHostIsOpen(command: "/Applications/Codex.app/Contents/MacOS/Codex") == true)
    #expect(TaskSession.codexHostIsOpen(command: "/Applications/ChatGPT.app/Contents/MacOS/Codex --type=renderer") == true)
    #expect(TaskSession.codexHostIsOpen(command: "/Applications/Safari.app/Contents/MacOS/Safari") == false)

    let now = Date(timeIntervalSince1970: 1_796_492_600)
    // Row 1: started 10m ago, active.
    // Row 2: started 3h ago, but last item written 30s ago -> long-running LIVE turn!
    // Row 3: started 110 days ago with no recent activity -> 100+ day GHOST turn!
    // Row 4+5: older inProgress superseded by newer completed turn.
    let oldGhostEpoch = Int(now.timeIntervalSince1970 - 110 * 86_400)
    let longStartEpoch = Int(now.timeIntervalSince1970 - 3 * 3_600)
    let recentItemMs = Int((now.timeIntervalSince1970 - 30) * 1000)
    let text = """
    01a24713-53a8-7323-aa5b-86a30c6df5ce\u{1f}1796492000\u{1f}inProgress\u{1f}\u{1f}10
    01a24715-8e03-7221-b4d6-8f77ee6f550e\u{1f}\(longStartEpoch)\u{1f}inProgress\u{1f}\(recentItemMs)\u{1f}20
    01a00001-dead-beef-0000-111122223333\u{1f}\(oldGhostEpoch)\u{1f}inProgress\u{1f}\u{1f}5
    01a14002-d730-7d51\u{1f}1792241902\u{1f}inProgress\u{1f}\u{1f}10
    01a14002-d730-7d51\u{1f}1792680305\u{1f}completed\u{1f}\u{1f}20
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
    #expect(sessions.count == 3)

    let process = AITask(pid: 20, toolName: "Codex", elapsedSeconds: 90_000, phase: .waiting, project: nil)
    let other = AITask(pid: 21, toolName: "Gemini", elapsedSeconds: 12, phase: .running, project: nil)
    let hostStarted = now.addingTimeInterval(-4 * 3_600)
    let tasks = TaskSession.applyingCodexSessions(
        tasks: [process, other],
        sessions: sessions,
        now: now,
        hostEarliestStartedAt: hostStarted
    )
    // The 110-day ghost is dropped; both live turns stay (including the 3-hour active turn).
    #expect(tasks.filter { $0.toolName == "Codex" }.count == 2)
    #expect(tasks.contains { $0.title == "Checkout" && $0.facts.model == "gpt-5.2" && $0.facts.branch == "main" })
    #expect(tasks.contains { $0.elapsedSeconds == 3 * 3_600 })
    #expect(tasks.contains { $0.pid == 20 } == false)
    #expect(tasks.contains { $0.toolName == "Gemini" })

    // If Codex host just restarted 10 seconds ago, turns whose last activity was 10 min ago are dropped!
    let afterRestart = TaskSession.applyingCodexSessions(
        tasks: [process],
        sessions: sessions,
        now: now,
        hostEarliestStartedAt: now.addingTimeInterval(-10)
    )
    // Only the turn with activity 30s ago (within 120s slack of restart) survives; the 10-min-old one is dropped.
    #expect(afterRestart.count == 1)
    #expect(afterRestart.first?.elapsedSeconds == 3 * 3_600)

    let idle = TaskSession.applyingCodexSessions(tasks: [process, other], sessions: [], now: now)
    #expect(idle.map(\.toolName) == ["Gemini"])
    let fallback = TaskSession.applyingCodexSessions(tasks: [process], sessions: nil, now: now)
    #expect(fallback.map(\.pid) == [20])
}

@Test("Codex SQLite store handles WAL without shm, drops archived/deleted/100-day ghosts, and resolves continuation rollouts")
func codexSQLiteEndToEnd() throws {
    let dir = try makeScratchDirectory(name: "codex-e2e")
    defer { try? FileManager.default.removeItem(at: dir) }

    let home = dir.path
    let codexDir = dir.appendingPathComponent(".codex", isDirectory: true)
    let sessionsDir = codexDir.appendingPathComponent("sessions", isDirectory: true)
    try FileManager.default.createDirectory(at: sessionsDir, withIntermediateDirectories: true)

    let now = Date()
    let nowEpoch = Int64(now.timeIntervalSince1970)
    let ghostEpoch = nowEpoch - 120 * 86_400
    let liveEpoch = nowEpoch - 180
    let longEpoch = nowEpoch - 2 * 3_600
    let freshItemMs = Int64((now.timeIntervalSince1970 - 15) * 1000)

    let contRollout = sessionsDir.appendingPathComponent("rollout-parent_01a24715-8e03-7221-b4d6-8f77ee6f550e.jsonl")
    try Data("{}".utf8).write(to: contRollout)

    let historyPath = codexDir.appendingPathComponent("thread_history_1.sqlite").path
    try execSQLite(at: historyPath, sql: """
    PRAGMA journal_mode = WAL;
    CREATE TABLE thread_turns (
      thread_id TEXT NOT NULL,
      turn_id TEXT NOT NULL,
      rollout_ordinal INTEGER NOT NULL,
      status TEXT NOT NULL,
      started_at INTEGER,
      completed_at INTEGER,
      rollout_end_ordinal INTEGER,
      PRIMARY KEY (thread_id, turn_id)
    );
    CREATE TABLE thread_items (
      thread_id TEXT NOT NULL,
      turn_id TEXT NOT NULL,
      item_id TEXT NOT NULL,
      rollout_ordinal INTEGER NOT NULL,
      created_at_ms INTEGER NOT NULL,
      started_at_ms INTEGER,
      completed_at_ms INTEGER,
      PRIMARY KEY (thread_id, turn_id, item_id)
    );
    -- 1. 120-day ghost turn (unarchived in state DB, no subsequent turn)
    INSERT INTO thread_turns VALUES ('01a00001-1111-2222-3333-444444444444', 'turn-ghost', 10, 'inProgress', \(ghostEpoch), NULL, NULL);
    -- 2. Archived thread whose latest turn is inProgress
    INSERT INTO thread_turns VALUES ('01a00002-1111-2222-3333-444444444444', 'turn-arch', 10, 'inProgress', \(liveEpoch), NULL, NULL);
    -- 3. Deleted thread missing from state_5.sqlite
    INSERT INTO thread_turns VALUES ('01a00003-1111-2222-3333-444444444444', 'turn-del', 10, 'inProgress', \(liveEpoch), NULL, NULL);
    -- 4. Old inProgress superseded by newer completed ordinal
    INSERT INTO thread_turns VALUES ('01a00004-1111-2222-3333-444444444444', 'turn-old', 10, 'inProgress', \(liveEpoch), NULL, NULL);
    INSERT INTO thread_turns VALUES ('01a00004-1111-2222-3333-444444444444', 'turn-new', 20, 'completed', \(liveEpoch + 10), \(liveEpoch + 20), 25);
    -- 5. Genuine live turn (started 3 min ago)
    INSERT INTO thread_turns VALUES ('01a24713-53a8-7323-aa5b-86a30c6df5ce', 'turn-live', 10, 'inProgress', \(liveEpoch), NULL, NULL);
    -- 6. Long-running continuation rollout turn (started 2h ago, fresh item 15s ago)
    INSERT INTO thread_turns VALUES ('01a24715-8e03-7221-b4d6-8f77ee6f550e', 'turn-long', 50, 'inProgress', \(longEpoch), NULL, NULL);
    INSERT INTO thread_items VALUES ('01a24715-8e03-7221-b4d6-8f77ee6f550e', 'turn-long', 'item-1', 51, \(freshItemMs), \(freshItemMs), \(freshItemMs));
    """)

    let statePath = codexDir.appendingPathComponent("state_5.sqlite").path
    try execSQLite(at: statePath, sql: """
    PRAGMA journal_mode = WAL;
    CREATE TABLE threads (
      id TEXT PRIMARY KEY,
      rollout_path TEXT NOT NULL,
      created_at INTEGER NOT NULL,
      updated_at INTEGER NOT NULL,
      updated_at_ms INTEGER,
      archived INTEGER NOT NULL DEFAULT 0,
      cwd TEXT NOT NULL,
      name TEXT,
      model TEXT,
      reasoning_effort TEXT,
      git_branch TEXT
    );
    INSERT INTO threads VALUES ('01a00001-1111-2222-3333-444444444444', '', \(ghostEpoch), \(ghostEpoch), \(ghostEpoch * 1000), 0, '/Users/lee/Desktop/work/OldProj', 'Ancient Ghost', 'gpt-5', 'high', 'main');
    INSERT INTO threads VALUES ('01a00002-1111-2222-3333-444444444444', '', \(liveEpoch), \(liveEpoch), \(liveEpoch * 1000), 1, '/Users/lee/Desktop/work/ArchProj', 'Archived One', 'gpt-5', 'high', 'main');
    INSERT INTO threads VALUES ('01a24713-53a8-7323-aa5b-86a30c6df5ce', '', \(liveEpoch), \(liveEpoch), \(liveEpoch * 1000), 0, '/Users/lee/Desktop/work/AIBro', 'Live Fix', 'gpt-5.2', 'high', 'feat/fix');
    INSERT INTO threads VALUES ('01a14002-d730-7d51-a4bb-ccdab2ee3ed8', '\(contRollout.path)', \(longEpoch), \(nowEpoch - 10), \((nowEpoch - 10) * 1000), 0, '/Users/lee/Desktop/work/Watch', 'Long Run', 'gpt-5.2', 'xhigh', 'main');
    """)

    // Simulate cleanly closed WAL databases (no `-shm`/`-wal` sidecars, like Rust SQLite on shutdown).
    try checkpointAndRemoveWALSidecars(at: historyPath)
    try checkpointAndRemoveWALSidecars(at: statePath)
    #expect(!FileManager.default.fileExists(atPath: historyPath + "-shm"))
    #expect(!FileManager.default.fileExists(atPath: statePath + "-shm"))

    let loaded = try #require(CodexSessionStore.load(home: home))
    // Archived & deleted & superseded turns are already dropped by CodexSessionStore.load.
    #expect(loaded.contains { $0.id == "01a00002-1111-2222-3333-444444444444" } == false)
    #expect(loaded.contains { $0.id == "01a00003-1111-2222-3333-444444444444" } == false)
    #expect(loaded.contains { $0.id == "01a00004-1111-2222-3333-444444444444" } == false)

    // Sidecars were NOT created by read-only reads.
    #expect(!FileManager.default.fileExists(atPath: historyPath + "-shm"))
    #expect(!FileManager.default.fileExists(atPath: statePath + "-shm"))

    // Applying liveness filter drops the 120-day ghost and keeps both live turns (including continuation rollout).
    let liveTasks = TaskSession.applyingCodexSessions(
        tasks: [],
        sessions: loaded,
        now: now,
        hostEarliestStartedAt: now.addingTimeInterval(-3 * 3_600)
    )
    #expect(liveTasks.count == 2)
    #expect(liveTasks.contains { $0.title == "Ancient Ghost" } == false)
    let liveFix = try #require(liveTasks.first { $0.title == "Live Fix" })
    #expect(liveFix.project == "AIBro")
    #expect(liveFix.facts.branch == "feat/fix")
    let longRun = try #require(liveTasks.first { $0.title == "Long Run" })
    #expect(longRun.project == "Watch")
    #expect(longRun.facts.effort == "xhigh")
}

@Test("ReadOnlySQLite refuses immutable fallback when an orphaned non-empty WAL exists")
func walSafetyGuard() throws {
    let dir = try makeScratchDirectory(name: "wal-guard")
    defer { try? FileManager.default.removeItem(at: dir) }

    let dbPath = dir.appendingPathComponent("test.sqlite").path
    try execSQLite(at: dbPath, sql: """
    PRAGMA journal_mode = WAL;
    CREATE TABLE t (v TEXT);
    INSERT INTO t VALUES ('ok');
    """)

    // Simulate cleanly closed WAL without sidecars -> readable via immutable fallback without creating sidecars.
    try checkpointAndRemoveWALSidecars(at: dbPath)
    let cleanRead: [[String]]? = ReadOnlySQLite.withDatabase(path: dbPath) { $0.queryRows("SELECT v FROM t;") }
    #expect(cleanRead == [["ok"]])
    #expect(!FileManager.default.fileExists(atPath: dbPath + "-shm"))

    // Simulate a non-empty `-wal` left behind without `-shm`: must NOT bypass WAL via immutable=1.
    try Data(repeating: 0x41, count: 4096).write(to: URL(fileURLWithPath: dbPath + "-wal"))
    let unsafeRead: [[String]]? = ReadOnlySQLite.withDatabase(path: dbPath) { $0.queryRows("SELECT v FROM t;") }
    #expect(unsafeRead == nil)
}

@Test("zCode verifies live PID and uses explicit pending approval whitelist")
func zcodePidAndApprovalGuard() throws {
    let dir = try makeScratchDirectory(name: "zcode-e2e")
    defer { try? FileManager.default.removeItem(at: dir) }

    let now = Date()
    let nowMs = Int64(now.timeIntervalSince1970 * 1000)
    let dbPath = dir.appendingPathComponent(".zcode/cli/db/db.sqlite").path
    try execSQLite(at: dbPath, sql: """
    CREATE TABLE session_runtime_presence (session_id TEXT NOT NULL, owner_id TEXT NOT NULL, process_id INTEGER NOT NULL, PRIMARY KEY(session_id, owner_id));
    CREATE TABLE session (id TEXT PRIMARY KEY, directory TEXT, title TEXT, summary_files INTEGER, summary_additions INTEGER, summary_deletions INTEGER, time_updated INTEGER, time_archived INTEGER DEFAULT 0, time_deleted INTEGER DEFAULT 0);
    CREATE TABLE turn_usage (session_id TEXT, status TEXT, started_at INTEGER, completed_at INTEGER);
    CREATE TABLE tool_usage (session_id TEXT, tool_name TEXT, approval_status TEXT, status TEXT, started_at INTEGER, completed_at INTEGER);
    CREATE TABLE model_usage (session_id TEXT, model_id TEXT, started_at INTEGER);
    CREATE TABLE todo (session_id TEXT, status TEXT);

    -- 1. Dead PID presence row -> must be filtered out when livePIDs does not contain 99999
    INSERT INTO session_runtime_presence VALUES ('sess_dead0001', 'o1', 99999);
    INSERT INTO session VALUES ('sess_dead0001', '/Users/lee/Desktop/work/AIBro', 'Dead Owner', 0, 0, 0, \(nowMs), 0, 0);
    INSERT INTO turn_usage VALUES ('sess_dead0001', 'running', \(nowMs - 5000), 0);

    -- 2. Alive PID with rejected tool approval -> must NOT become attention
    INSERT INTO session_runtime_presence VALUES ('sess_rej00002', 'o2', 2001);
    INSERT INTO session VALUES ('sess_rej00002', '/Users/lee/Desktop/work/AIBro', 'Rejected Tool', 0, 0, 0, \(nowMs), 0, 0);
    INSERT INTO turn_usage VALUES ('sess_rej00002', 'completed', \(nowMs - 10000), \(nowMs - 5000));
    INSERT INTO tool_usage VALUES ('sess_rej00002', 'Bash', 'rejected', 'cancelled', \(nowMs - 8000), 0);

    -- 3. Alive PID with pending approval -> attention
    INSERT INTO session_runtime_presence VALUES ('sess_ask00003', 'o3', 2002);
    INSERT INTO session VALUES ('sess_ask00003', '/Users/lee/Desktop/work/AIBro', 'Needs OK', 2, 10, 3, \(nowMs), 0, 0);
    INSERT INTO turn_usage VALUES ('sess_ask00003', 'running', \(nowMs - 10000), 0);
    INSERT INTO tool_usage VALUES ('sess_ask00003', 'Edit', 'pending', 'running', \(nowMs - 2000), 0);
    """)

    let sessions = try #require(ZCodeSessionStore.load(home: dir.path, livePIDs: [2001, 2002]))
    #expect(sessions.map(\.id) == ["sess_ask00003"])
    #expect(sessions[0].phase == .attention)
    #expect(sessions[0].title == "Needs OK")
    #expect(sessions[0].facts.currentTool == "Edit")
}

@Test("Hermes prefers active turn leases so idle sessions do not linger")
func hermesTurnLeases() throws {
    let dir = try makeScratchDirectory(name: "hermes-e2e")
    defer { try? FileManager.default.removeItem(at: dir) }

    let now = Date()
    let nowSec = now.timeIntervalSince1970
    let dbPath = dir.appendingPathComponent(".hermes/state.db").path
    try execSQLite(at: dbPath, sql: """
    CREATE TABLE sessions (id TEXT PRIMARY KEY, title TEXT, cwd TEXT, model TEXT, git_branch TEXT, ended_at REAL, archived INTEGER DEFAULT 0, last_activity_at REAL);
    CREATE TABLE session_turn_leases (conversation_id TEXT PRIMARY KEY, holder TEXT NOT NULL, acquired_at REAL NOT NULL, expires_at REAL NOT NULL);

    -- Open idle session (active 2 min ago) with NO lease -> must NOT show as running.
    INSERT INTO sessions VALUES ('hermes_idle01', 'Idle Chat', '/Users/lee/Desktop/work/AIBro', 'gpt-5', 'main', NULL, 0, \(nowSec - 120));
    -- Session with EXPIRED lease -> must NOT show as running.
    INSERT INTO sessions VALUES ('hermes_exp002', 'Expired Turn', '/Users/lee/Desktop/work/AIBro', 'gpt-5', 'main', NULL, 0, \(nowSec - 60));
    INSERT INTO session_turn_leases VALUES ('hermes_exp002', 'worker', \(nowSec - 90), \(nowSec - 10));
    -- Session with ACTIVE lease -> MUST show as running with acquired_at start.
    INSERT INTO sessions VALUES ('hermes_live03', 'Active Turn', '/Users/lee/Desktop/work/AIBro', 'claude-4', 'dev', NULL, 0, \(nowSec - 5));
    INSERT INTO session_turn_leases VALUES ('hermes_live03', 'worker', \(nowSec - 45), \(nowSec + 60));
    """)

    let sessions = try #require(HermesSessionStore.load(home: dir.path, now: now))
    #expect(sessions.map(\.id) == ["hermes_live03"])
    #expect(sessions[0].title == "Active Turn")
    #expect(sessions[0].facts.model == "claude-4")
    #expect(sessions[0].facts.branch == "dev")
}

@Test("MiniMax ignores answered or dismissed questionnaires and selects newest runtime DB")
func miniMaxStoreGuards() throws {
    let dir = try makeScratchDirectory(name: "minimax-e2e")
    defer { try? FileManager.default.removeItem(at: dir) }

    let now = Date()
    let nowMs = Int64(now.timeIntervalSince1970 * 1000)
    let oldPath = dir.appendingPathComponent(".minimax/v2/sqlite/runtime-state.sqlite").path
    let newPath = dir.appendingPathComponent(".mavis/v2/sqlite/runtime-state.sqlite").path

    let schema = """
    CREATE TABLE local_runtime_sessions (session_id TEXT PRIMARY KEY, updated_at_ms INTEGER, created_at_ms INTEGER, agent_name TEXT, status TEXT, archived INTEGER DEFAULT 0, workspace_dir TEXT, project_workspace_dir TEXT, title TEXT);
    CREATE TABLE questionnaire_requests (request_id TEXT PRIMARY KEY, session_id TEXT, agent_name TEXT, status TEXT, created_at INTEGER, answered_at INTEGER, dismissed_at INTEGER);
    """
    try execSQLite(at: oldPath, sql: schema + """
    INSERT INTO local_runtime_sessions VALUES ('mm_old0001', \(nowMs), \(nowMs), 'old-agent', 'running', 0, '/Users/lee/Desktop/work/Old', NULL, 'Old DB');
    """)
    try execSQLite(at: newPath, sql: schema + """
    INSERT INTO local_runtime_sessions VALUES ('mm_live001', \(nowMs - 5000), \(nowMs - 20000), 'coder', 'running', 0, '/Users/lee/Desktop/work/AIBro', NULL, 'New DB');
    INSERT INTO questionnaire_requests VALUES ('req_ans001', 'mm_live001', 'coder', 'pending', \(nowMs - 4000), \(nowMs - 1000), NULL);
    INSERT INTO questionnaire_requests VALUES ('req_dis002', 'mm_live001', 'coder', 'pending', \(nowMs - 4000), NULL, \(nowMs - 1000));
    INSERT INTO questionnaire_requests VALUES ('req_open03', 'mm_live001', 'coder', 'pending', \(nowMs - 3000), NULL, NULL);
    """)
    // Ensure `.mavis` is strictly newer than `.minimax`.
    try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-60)], ofItemAtPath: oldPath)
    try FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: newPath)

    let sessions = try #require(MiniMaxSessionStore.load(home: dir.path))
    #expect(sessions.map(\.id) == ["mm_live001", "req_open03"])
    #expect(sessions[0].title == "New DB")
    #expect(sessions[0].project == "AIBro")
    #expect(sessions[1].phase == .attention)
}

@Test("indexed sessions keep a short title and surface a decision separately")
func indexedSessionTitles() {
    let now = Date(timeIntervalSince1970: 1_796_492_600)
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
    #expect(rows?.first?["badge"] as? String == "待确认")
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
    let now = Date(timeIntervalSince1970: 1_796_492_600)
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
    #expect(rows.first?["secondaryValue"] as? String == "Bash")
    let subtitle = rows.first?["subtitle"] as? String ?? ""
    #expect(!subtitle.contains("Bash"))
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

@Test("handshake speaks protocol version 1, follows locale, deduplicates unchanged pushes, and adapts poll cadence")
func handshakeLocaleAndAdaptivePolling() {
    let baseNow = Date(timeIntervalSince1970: 1_796_500_000)
    let collector = StubCollector()
    collector.snapshot = AITaskSnapshot(collectedAt: baseNow, tasks: [])
    let box = ResponseBox()
    let server = AITasksServer(collector: collector, writer: { box.append($0) }, enableTimer: false)

    server.handleMessageSync([
        "jsonrpc": "2.0",
        "id": 1,
        "method": "plugin.handshake",
        "params": [
            "protocolVersion": 1,
            "locale": "zh-Hans",
            "options": ["refreshSeconds": "5"],
            "hostCapabilities": ["ui.visual", "ui.activityState", "ui.chartStyles", "ui.chartRawScale", "ui.composition"],
        ],
    ], now: baseNow)
    let handshake = box.messages.first { $0["id"] as? Int == 1 }
    let result = handshake?["result"] as? [String: Any]
    #expect(result?["protocolVersion"] as? Int == 1)
    #expect(result?["pluginID"] as? String == "com.aibro.plugin.ai-tasks")
    #expect(result?["pluginVersion"] as? String == TaskPresenter.pluginVersion)
    #expect(server.negotiatedCapabilities == .allV28)
    #expect(server.scheduledPollInterval == AITasksServer.deepIdlePollInterval)

    // Repeated idle poll with unchanged state must emit zero redundant pushes.
    box.clear()
    server.pollOnceSync(now: baseNow.addingTimeInterval(8))
    #expect(box.messages.isEmpty)

    // Open AI host with 0 tasks -> switches from 15s deep-idle to 8s idle-host cadence.
    collector.snapshot = AITaskSnapshot(collectedAt: baseNow.addingTimeInterval(12), tasks: [], hasOpenAIHosts: true)
    server.pollOnceSync(now: baseNow.addingTimeInterval(12))
    #expect(server.scheduledPollInterval == AITasksServer.idleHostPollInterval)

    // Active task appears -> immediately pushes and accelerates to active poll cadence (3s).
    collector.snapshot = AITaskSnapshot(collectedAt: baseNow.addingTimeInterval(16), tasks: [
        AITask(pid: 4, toolName: "Codex", elapsedSeconds: 10, phase: .waiting, project: "AIBro"),
    ], hasOpenAIHosts: true)
    server.pollOnceSync(now: baseNow.addingTimeInterval(16))
    #expect(box.messages.contains { ($0["method"] as? String) == "host.menubar.push" })
    #expect(server.scheduledPollInterval == AITasksServer.activePollInterval)

    // Locale switch pushes immediately in English without polling-interval noise in subtitle.
    box.clear()
    server.handleMessageSync([
        "jsonrpc": "2.0",
        "method": "plugin.localeChanged",
        "params": ["locale": "en"],
    ], now: baseNow.addingTimeInterval(16))
    let pushed = box.messages.first { ($0["method"] as? String) == "host.menubar.push" }
    let params = pushed?["params"] as? [String: Any]
    #expect(params?["pluginName"] as? String == "AI Tasks")
    #expect(params?["compactText"] as? String == "Waiting")
    #expect(params?["standardText"] as? String == "Codex · Waiting · AIBro")
    #expect(params?["detailedText"] as? String == "Codex · 10s · AIBro · Waiting")
    #expect(params?["gaugeFraction"] as? Double == 0)
    #expect(params?["tone"] as? String == "neutral")

    box.clear()
    server.handleMessageSync([
        "jsonrpc": "2.0",
        "id": 2,
        "method": "page.render",
    ], now: baseNow.addingTimeInterval(16))
    let page = (box.messages.first { $0["id"] as? Int == 2 }?["result"] as? [String: Any])
    #expect(page?["title"] as? String == "AI Tasks")
    #expect(page?["subtitle"] as? String == "1 waiting")

    // Tasks clear -> stays on active cadence during 15s grace, then backs off to idle-host (8s) or deep-idle (15s).
    collector.snapshot = AITaskSnapshot(collectedAt: baseNow.addingTimeInterval(20), tasks: [], hasOpenAIHosts: true)
    server.pollOnceSync(now: baseNow.addingTimeInterval(20))
    #expect(server.scheduledPollInterval == AITasksServer.activePollInterval)
    server.pollOnceSync(now: baseNow.addingTimeInterval(40))
    #expect(server.scheduledPollInterval == AITasksServer.idleHostPollInterval)
    collector.snapshot = AITaskSnapshot(collectedAt: baseNow.addingTimeInterval(50), tasks: [], hasOpenAIHosts: false)
    server.pollOnceSync(now: baseNow.addingTimeInterval(50))
    #expect(server.scheduledPollInterval == AITasksServer.deepIdlePollInterval)
}

@Test("working child tools, I/O activity, and interactive REPL hiding accurately track CLI turns")
func cliAccuracyAndChildTools() {
    // Persistent MCP/LSP daemons and idle shells must NOT mark an agent running.
    #expect(TaskSession.workingChildToolName(command: "zcode-mcp-documents", elapsedSeconds: 5, state: "S", cpuPercent: 0.1, hasLiveIOActivity: false) == nil)
    #expect(TaskSession.workingChildToolName(command: "copilot-language-server", elapsedSeconds: 5, state: "R", cpuPercent: 10, hasLiveIOActivity: false) == nil)
    #expect(TaskSession.workingChildToolName(command: "/bin/zsh", elapsedSeconds: 10, state: "S", cpuPercent: 0.0, hasLiveIOActivity: false) == nil)
    #expect(TaskSession.workingChildToolName(command: "/usr/bin/swift test", elapsedSeconds: 12, state: "S", cpuPercent: 0.2, hasLiveIOActivity: false) == "swift")
    #expect(TaskSession.workingChildToolName(command: "/bin/zsh -c make", elapsedSeconds: 3, state: "R", cpuPercent: 8.0, hasLiveIOActivity: false) == "zsh")

    // Interactive Claude REPL sitting idle (0% CPU, no child tool, no I/O) is hidden by refineLifecycle.
    let now = Date(timeIntervalSince1970: 1_796_500_000)
    let idleClaude = ListedProcess(pid: 100, ppid: 1, elapsedSeconds: 18_000, state: "S", cpuPercent: 0.0, command: "/opt/homebrew/bin/claude")
    let busyClaude = ListedProcess(
        pid: 101,
        ppid: 1,
        elapsedSeconds: 18_000,
        state: "S",
        cpuPercent: 0.2,
        command: "/opt/homebrew/bin/claude",
        activeChildTool: "swift",
        hasLiveIOActivity: false
    )
    let streamingGemini = ListedProcess(
        pid: 102,
        ppid: 1,
        elapsedSeconds: 9_000,
        state: "S",
        cpuPercent: 0.6,
        command: "/opt/homebrew/bin/gemini",
        activeChildTool: nil,
        hasLiveIOActivity: true
    )
    let oneShotClaude = ListedProcess(pid: 103, ppid: 1, elapsedSeconds: 25, state: "S", cpuPercent: 0.1, command: "/opt/homebrew/bin/claude -p summarize")
    let paths: [Int32: String] = [
        100: "/opt/homebrew/bin/claude",
        101: "/opt/homebrew/bin/claude",
        102: "/opt/homebrew/bin/gemini",
        103: "/opt/homebrew/bin/claude",
    ]
    let assembled = TaskSession.assemble(
        processes: [idleClaude, busyClaude, streamingGemini, oneShotClaude],
        executablePaths: paths,
        projectNames: [100: "Old", 101: "AIBro", 102: "Docs", 103: "Batch"],
        showProject: true,
        selfPID: 1
    )
    var lifecycle = TaskLifecycleState()
    let refined = TaskSession.refineLifecycle(tasks: assembled, now: now, state: &lifecycle)
    // Idle 5-hour Claude REPL (pid 100) is hidden; tool-running Claude (101), streaming Gemini (102), and one-shot Claude (103) stay!
    #expect(refined.contains { $0.pid == 100 } == false)
    #expect(refined.contains { $0.pid == 101 && $0.phase == .running && $0.facts.currentTool == "swift" && $0.elapsedSeconds == 0 })
    #expect(refined.contains { $0.pid == 102 && $0.phase == .running && $0.elapsedSeconds == 0 })
    #expect(refined.contains { $0.pid == 103 && $0.phase == .waiting && $0.elapsedSeconds == 25 })
}

@Test("Claude read-only session stat probe detects fresh transcript growth without reading content")
func claudeSessionStatActivity() throws {
    let dir = try makeScratchDirectory(name: "claude-stat")
    defer { try? FileManager.default.removeItem(at: dir) }

    let now = Date()
    let sessionsDir = dir.appendingPathComponent(".claude/sessions", isDirectory: true)
    let projectDir = dir.appendingPathComponent(".claude/projects/-Users-lee-work", isDirectory: true)
    try FileManager.default.createDirectory(at: sessionsDir, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: projectDir, withIntermediateDirectories: true)

    let sessionMeta = #"{"pid":4242,"sessionId":"sess_abc123","cwd":"/Users/lee/work"}"#
    try Data(sessionMeta.utf8).write(to: sessionsDir.appendingPathComponent("4242.json"))
    let transcript = projectDir.appendingPathComponent("sess_abc123.jsonl")
    try Data("{\"type\":\"turn\"}\n".utf8).write(to: transcript)
    try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-120)], ofItemAtPath: transcript.path)

    // Old untouched transcript -> idle (false).
    #expect(ClaudeSessionActivityStore.isRecentlyActive(home: dir.path, pid: 4242, now: now) == false)

    // Appending bytes -> immediately detected via stat size growth (true).
    try Data("{\"type\":\"turn\"}\n{\"type\":\"step\"}\n".utf8).write(to: transcript)
    #expect(ClaudeSessionActivityStore.isRecentlyActive(home: dir.path, pid: 4242, now: now) == true)
}

@Test("completed running turns stay 10s as done confirmation then vanish, and restart clears done")
func doneConfirmationLifecycle() {
    let t0 = Date(timeIntervalSince1970: 1_796_500_000)
    var state = TaskLifecycleState()
    let liveTurn = AITask(pid: -101, toolName: "Codex", elapsedSeconds: 95, phase: .running, project: "AIBro", title: "Fix Bug", indexed: true)
    let step1 = TaskSession.refineLifecycle(tasks: [liveTurn], now: t0, state: &state)
    #expect(step1.map(\.phase) == [.running])

    // Turn finishes cleanly at t0 + 3s -> enters 10s `.done` green-check state.
    let finished = AITask(pid: -101, toolName: "Codex", elapsedSeconds: 98, phase: .done, project: "AIBro",
                          title: "Fix Bug", indexed: true, completedAt: t0.addingTimeInterval(3))
    let step2 = TaskSession.refineLifecycle(tasks: [finished], now: t0.addingTimeInterval(3), state: &state)
    #expect(step2.count == 1)
    #expect(step2[0].phase == .done)
    #expect(step2[0].title == "Fix Bug")

    // Menu bar immediately returns to Idle while popover/page briefly shows the green check.
    let menu = TaskPresenter.menuBarPayload(snapshot: AITaskSnapshot(collectedAt: t0.addingTimeInterval(3), tasks: step2), options: TaskOptions())
    #expect(menu["compactText"] as? String == "空闲")

    // Still present at +12s (9s since completion), gone at +14s (11s since completion).
    _ = TaskSession.refineLifecycle(tasks: [finished], now: t0.addingTimeInterval(10), state: &state)
    let step3 = TaskSession.refineLifecycle(tasks: [], now: t0.addingTimeInterval(12), state: &state)
    #expect(step3.map(\.phase) == [.done])
    let step4 = TaskSession.refineLifecycle(tasks: [], now: t0.addingTimeInterval(14), state: &state)
    #expect(step4.isEmpty)
}

@Test("Codex item_type, recent failed turn, zCode workflow_run, OpenCode job/suspended, and Hermes worker_executions")
func extendedL1SessionStores() throws {
    let dir = try makeScratchDirectory(name: "extended-l1")
    defer { try? FileManager.default.removeItem(at: dir) }

    let now = Date()
    let nowSec = Int64(now.timeIntervalSince1970)
    let nowMs = nowSec * 1000

    // 1. Codex: item_type -> currentTool ("Shell") + recent failed turn (5m ago) vs old failed turn (2h ago).
    let historyPath = dir.appendingPathComponent(".codex/thread_history_1.sqlite").path
    let statePath = dir.appendingPathComponent(".codex/state_5.sqlite").path
    try execSQLite(at: historyPath, sql: """
    CREATE TABLE thread_turns (thread_id TEXT, turn_id TEXT, rollout_ordinal INTEGER, status TEXT, started_at INTEGER, completed_at INTEGER, rollout_end_ordinal INTEGER);
    CREATE TABLE thread_items (thread_id TEXT, turn_id TEXT, item_id TEXT, rollout_ordinal INTEGER, created_at_ms INTEGER, item_type TEXT);
    INSERT INTO thread_turns VALUES ('01a24713-53a8-7323-aa5b-86a30c6df5ce', 't1', 10, 'inProgress', \(nowSec - 40), NULL, NULL);
    INSERT INTO thread_items VALUES ('01a24713-53a8-7323-aa5b-86a30c6df5ce', 't1', 'i1', 11, \((nowSec - 5) * 1000), 'commandExecution');
    INSERT INTO thread_turns VALUES ('01a24715-8e03-7221-b4d6-8f77ee6f550e', 't2', 10, 'failed', \(nowSec - 360), \(nowSec - 300), 15);
    INSERT INTO thread_turns VALUES ('01a00009-8e03-7221-b4d6-8f77ee6f550e', 't3', 10, 'failed', \(nowSec - 7200), \(nowSec - 7100), 15);
    """)
    try execSQLite(at: statePath, sql: """
    CREATE TABLE threads (id TEXT PRIMARY KEY, rollout_path TEXT, updated_at INTEGER, archived INTEGER, cwd TEXT, name TEXT, model TEXT, reasoning_effort TEXT, git_branch TEXT);
    INSERT INTO threads VALUES ('01a24713-53a8-7323-aa5b-86a30c6df5ce', '', \(nowSec - 5), 0, '/Users/lee/Desktop/work/AIBro', 'Build', 'gpt-5.2', 'high', 'main');
    INSERT INTO threads VALUES ('01a24715-8e03-7221-b4d6-8f77ee6f550e', '', \(nowSec - 300), 0, '/Users/lee/Desktop/work/AIBro', 'Broken', 'gpt-5.2', 'high', 'main');
    INSERT INTO threads VALUES ('01a00009-8e03-7221-b4d6-8f77ee6f550e', '', \(nowSec - 7100), 0, '/Users/lee/Desktop/work/AIBro', 'OldFail', 'gpt-5.2', 'high', 'main');
    """)
    let codexRaw = try #require(CodexSessionStore.load(home: dir.path, now: now))
    let codexTasks = TaskSession.applyingCodexSessions(tasks: [], sessions: codexRaw, now: now, hostEarliestStartedAt: now.addingTimeInterval(-3600))
    #expect(codexTasks.count == 2)
    #expect(codexTasks.contains { $0.title == "Build" && $0.phase == .running && $0.facts.currentTool == "Shell" })
    #expect(codexTasks.contains { $0.title == "Broken" && $0.phase == .failed })
    #expect(codexTasks.contains { $0.title == "OldFail" } == false)

    // 2. zCode: workflow_run paused -> attention, AND replaceResidentWhenEmpty clears idle Electron shell.
    let zcodePath = dir.appendingPathComponent(".zcode/cli/db/db.sqlite").path
    try execSQLite(at: zcodePath, sql: """
    CREATE TABLE session_runtime_presence (session_id TEXT, owner_id TEXT, process_id INTEGER);
    CREATE TABLE session (id TEXT PRIMARY KEY, directory TEXT, title TEXT, summary_files INTEGER, summary_additions INTEGER, summary_deletions INTEGER, time_updated INTEGER, time_archived INTEGER DEFAULT 0, time_deleted INTEGER DEFAULT 0);
    CREATE TABLE turn_usage (session_id TEXT, status TEXT, started_at INTEGER, completed_at INTEGER);
    CREATE TABLE workflow_run (id TEXT PRIMARY KEY, name TEXT, cwd TEXT, status TEXT, current_phase TEXT, time_created INTEGER, time_started INTEGER, time_updated INTEGER);
    INSERT INTO workflow_run VALUES ('run001', 'Nightly Release', '/Users/lee/Desktop/work/AIBro', 'paused', 'approve', \(nowMs - 60_000), \(nowMs - 50_000), \(nowMs - 5_000));
    """)
    let zcodeSessions = try #require(ZCodeSessionStore.load(home: dir.path, livePIDs: []))
    #expect(zcodeSessions.count == 1)
    #expect(zcodeSessions[0].phase == .attention)
    #expect(zcodeSessions[0].title == "Nightly Release")

    let idleElectron = AITask(pid: 88, toolName: "zCode", elapsedSeconds: 5, phase: .running, project: nil, resident: true)
    let clearedElectron = TaskSession.applyingToolSessions(
        tasks: [idleElectron],
        toolName: "zCode",
        sessions: [],
        now: now,
        replaceWhenEmpty: false,
        replaceResidentWhenEmpty: true
    )
    #expect(clearedElectron.isEmpty)

    // 3. OpenCode: suspended session excluded, recent failed outcome + active job included.
    let opencodePath = dir.appendingPathComponent(".local/share/opencode/opencode.db").path
    try execSQLite(at: opencodePath, sql: """
    CREATE TABLE session_v2 (id TEXT PRIMARY KEY, title TEXT, directory TEXT, model TEXT, agent TEXT, summary_files INTEGER, summary_additions INTEGER, summary_deletions INTEGER, time_updated INTEGER, time_idle INTEGER, time_archived INTEGER, time_suspended INTEGER, time_busy INTEGER, idle_outcome TEXT);
    CREATE TABLE job (notification_id TEXT PRIMARY KEY, id TEXT, session_id TEXT, kind TEXT, title TEXT, status TEXT, time_created INTEGER, time_updated INTEGER);
    INSERT INTO session_v2 VALUES ('oc_susp01', 'Paused', '/Users/lee/Desktop/work/AIBro', 'gpt-5', 'coder', 0, 0, 0, \(nowMs - 5000), NULL, NULL, \(nowMs - 4000), \(nowMs - 10000), NULL);
    INSERT INTO session_v2 VALUES ('oc_fail02', 'Build Fail', '/Users/lee/Desktop/work/AIBro', 'gpt-5', 'coder', 0, 0, 0, \(nowMs - 60_000), \(nowMs - 60_000), NULL, NULL, \(nowMs - 90_000), 'failed');
    INSERT INTO job VALUES ('n1', 'bg001', 'oc_fail02', 'subagent', 'Index Repo', 'running', \(nowMs - 30_000), \(nowMs - 2000));
    """)
    let ocSessions = try #require(OpenCodeSessionStore.load(home: dir.path))
    #expect(ocSessions.contains { $0.id == "oc_susp01" } == false)
    #expect(ocSessions.contains { $0.id == "oc_fail02" && $0.phase == .failed })
    #expect(ocSessions.contains { $0.id == "job_bg001" && $0.phase == .running })

    // 4. Hermes: active worker_executions surfaced alongside turn leases.
    let hermesPath = dir.appendingPathComponent(".hermes/state.db").path
    try execSQLite(at: hermesPath, sql: """
    CREATE TABLE sessions (id TEXT PRIMARY KEY, title TEXT, cwd TEXT, model TEXT, git_branch TEXT, ended_at REAL, archived INTEGER DEFAULT 0, last_activity_at REAL);
    CREATE TABLE session_turn_leases (conversation_id TEXT PRIMARY KEY, holder TEXT, acquired_at REAL, expires_at REAL);
    CREATE TABLE worker_executions (execution_id TEXT PRIMARY KEY, session_id TEXT, kind TEXT, status TEXT);
    INSERT INTO sessions VALUES ('h_sess01', 'Cron Sync', '/Users/lee/Desktop/work/AIBro', 'claude-4', 'main', NULL, 0, \(Double(nowSec - 15)));
    INSERT INTO worker_executions VALUES ('exec001', 'h_sess01', 'cron', 'running');
    """)
    let hermesSessions = try #require(HermesSessionStore.load(home: dir.path, now: now))
    #expect(hermesSessions.count == 1)
    #expect(hermesSessions[0].id == "wk_exec001")
    #expect(hermesSessions[0].facts.currentTool == "cron")
}

@Test("v2.8 UI emits activityState, wash rows, 3-col concurrency sparkline, composition, filter bar, and degrades cleanly on legacy hosts")
func v28PrimitivesAndLegacyDegradation() throws {
    let now = Date(timeIntervalSince1970: 1_796_500_000)
    let tasks = [
        AITask(pid: -1, toolName: "Codex", elapsedSeconds: 300, phase: .attention, project: "AIBro", title: "Approve PR", facts: TaskFacts(model: "gpt-5.2", currentTool: "Shell"), indexed: true),
        AITask(pid: -2, toolName: "AntiGravity", elapsedSeconds: 720, phase: .running, project: "AIBro", title: "Refactor", facts: TaskFacts(stepCount: 42), indexed: true),
        AITask(pid: -3, toolName: "Claude Code", elapsedSeconds: 90, phase: .running, project: "Docs", title: nil, facts: TaskFacts(currentTool: "swift"), indexed: false),
        AITask(pid: -4, toolName: "zCode", elapsedSeconds: 45, phase: .done, project: "Watch", title: "Tests", indexed: true),
    ]
    let snapshot = AITaskSnapshot(collectedAt: now, tasks: tasks, hasOpenAIHosts: true)

    // 1. Legacy host (HostCapabilities.none): zero v2.7/v2.8 fields emitted.
    let legacyPage = TaskPresenter.pageDocument(snapshot: snapshot, options: TaskOptions(), capabilities: .none, concurrencyHistory: [1, 2, 3])
    let legacyBlocks = try #require(legacyPage["blocks"] as? [[String: Any]])
    #expect(!legacyBlocks.contains { ($0["type"] as? String) == "composition" })
    let legacyList = try #require(legacyBlocks.first { ($0["id"] as? String) == "task-list" })
    let legacyRows = try #require(legacyList["rows"] as? [[String: Any]])
    #expect(legacyRows.allSatisfy { $0["state"] == nil && $0["visual"] == nil })

    // 2. Host v2.8 (HostCapabilities.allV28): full progressive enhancement.
    let v28Page = TaskPresenter.pageDocument(
        snapshot: snapshot,
        options: TaskOptions(),
        capabilities: .allV28,
        filter: .all,
        concurrencyHistory: [1, 2, 3, 3]
    )
    let blocks = try #require(v28Page["blocks"] as? [[String: Any]])
    let summary = try #require(blocks.first { ($0["id"] as? String) == "task-summary" })
    let summaryItems = try #require(summary["items"] as? [[String: Any]])
    #expect(summaryItems.count == 3)
    // Row weight parity (v2.8.1): all 3 KPI cards in row 1 are pure-readout cards (no mixed tall chart).
    #expect(summaryItems.allSatisfy { $0["sparkline"] == nil })
    #expect(summaryItems[0]["state"] as? String == "running")
    #expect(summaryItems[1]["unit"] as? String == "m")
    #expect(summaryItems[2]["value"] as? String == "3")

    // Single-tool active page with >= 3 samples renders a dedicated full-width span:3 trend row.
    let singleToolPage = TaskPresenter.pageDocument(
        snapshot: AITaskSnapshot(collectedAt: now, tasks: [tasks[1]], hasOpenAIHosts: true),
        options: TaskOptions(),
        capabilities: .allV28,
        concurrencyHistory: [1, 2, 1]
    )
    let singleBlocks = try #require(singleToolPage["blocks"] as? [[String: Any]])
    let trend = try #require(singleBlocks.first { ($0["id"] as? String) == "task-trend" })
    let trendItems = try #require(trend["items"] as? [[String: Any]])
    #expect(trendItems.first?["span"] as? Int == 3)
    #expect(((trendItems.first?["visual"] as? [String: Any])?["curveStyle"] as? String) == "step")

    let composition = try #require(blocks.first { ($0["type"] as? String) == "composition" })
    let segments = try #require(composition["segments"] as? [[String: Any]])
    #expect(segments.count == 3) // excludes `.done` from live agent split

    let filterBar = try #require(blocks.first { ($0["id"] as? String) == "task-filter" })
    let filterActions = try #require(filterBar["actions"] as? [[String: Any]])
    #expect(filterActions.count == 3)
    #expect(filterActions[0]["style"] as? String == "primary")
    #expect(filterActions[1]["style"] as? String == "quiet")

    let list = try #require(blocks.first { ($0["id"] as? String) == "task-list" })
    let rows = try #require(list["rows"] as? [[String: Any]])
    // Child row without title under grouped Claude Code uses project ("Docs") instead of repeating "Claude Code".
    let claudeRow = try #require(rows.first { ($0["id"] as? String) == "pid--3" })
    #expect(claudeRow["title"] as? String == "Docs")
    #expect(claudeRow["state"] as? String == "running")
    #expect(claudeRow["secondaryValue"] as? String == "swift")
    #expect(((claudeRow["visual"] as? [String: Any])?["form"] as? String) == "wash")

    // Done row has state == "done" and NO wash bar.
    let doneRow = try #require(rows.first { ($0["id"] as? String) == "pid--4" })
    #expect(doneRow["state"] as? String == "done")
    #expect(doneRow["visual"] == nil)

    // Popover with 4 distinct single-task tools stays flat (no group headers stealing rows) and <= 6 rows.
    let popover = TaskPresenter.popoverDocument(snapshot: snapshot, options: TaskOptions(), capabilities: .allV28)
    let popBlocks = try #require(popover["blocks"] as? [[String: Any]])
    #expect(popBlocks.count == 2) // compact 2-block budget for 380pt zero-scroll
    let popRows = try #require(popBlocks[1]["rows"] as? [[String: Any]])
    #expect(popRows.count == 4)
    #expect(popRows.allSatisfy { ($0["indentLevel"] as? Int) == nil })
}

@Test("native Darwin KERN_PROCARGS2 parser and PROC_PIDVNODEPATHINFO cwd work without subprocesses")
func nativeDarwinProcessCollectorPrimitives() {
    var payload: [UInt8] = []
    var argc: Int32 = 3
    withUnsafeBytes(of: &argc) { payload.append(contentsOf: $0) }
    payload.append(contentsOf: "/opt/homebrew/bin/node".utf8)
    payload.append(contentsOf: [0, 0, 0, 0]) // exec_path NUL + padding NULs
    payload.append(contentsOf: "node".utf8); payload.append(0)
    payload.append(contentsOf: "/Users/lee/.npm/@anthropic-ai/claude-code/cli.js".utf8); payload.append(0)
    payload.append(contentsOf: "--resume".utf8); payload.append(0)
    payload.append(contentsOf: "ENV=1".utf8); payload.append(0)

    let parsed = AgentProcessCollector.parseProcArgs2(payload, byteCount: payload.count)
    #expect(parsed == "node /Users/lee/.npm/@anthropic-ai/claude-code/cli.js --resume")
    #expect(AgentProcessCollector.parseProcArgs2([0, 0], byteCount: 2) == nil)

    let selfCwd = AgentProcessCollector.currentWorkingDirectory(pid: getpid())
    #expect(selfCwd != nil)
    #expect(selfCwd?.hasPrefix("/") == true)

    let liveCollector = AgentProcessCollector()
    let first = liveCollector.collect(showProject: true)
    let second = liveCollector.collect(showProject: true)
    #expect(first != nil)
    #expect(second != nil)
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

@Test func backgroundAttentionBadgeFollowsSessionWithoutPageRefresh() {
    let now = Date(timeIntervalSince1970:1_796_500_000)
    let collector = StubCollector(), box = ResponseBox()
    collector.snapshot = AITaskSnapshot(collectedAt:now,tasks:[])
    let server = AITasksServer(collector:collector,writer:{box.append($0)},enableTimer:false)
    server.handleMessageSync(["jsonrpc":"2.0","id":1,"method":"plugin.handshake",
        "params":["protocolVersion":1,"locale":"zh-Hans","hostCapabilities":["ui.instrument"]]], now:now)
    func poll(_ value: AITaskPhase, _ elapsed: Int) -> [[String:Any]] {
        box.clear()
        let instant = now.addingTimeInterval(Double(elapsed))
        collector.snapshot = AITaskSnapshot(collectedAt:instant,tasks:[
            AITask(pid:4,toolName:"Codex",elapsedSeconds:elapsed,phase:value,project:nil)])
        server.pollOnceSync(now:instant)
        return box.messages.filter { $0["method"] as? String == "host.badge" }.compactMap { $0["params"] as? [String:Any] }
    }
    #expect(poll(.attention,5).first?["text"] as? String == "待确认 1")
    #expect(poll(.attention,10).isEmpty)
    #expect(poll(.running,15).first?.isEmpty == true)
}

@Test("Cached identities preserve parent selection while child activity and elapsed time change")
func cachedIdentitiesKeepActivityLive() {
    let identities = [Int32(20): AgentIdentity(name: "Claude Code", resident: true),
                      Int32(23): AgentIdentity(name: "Codex", resident: true)]
    for cpu in [0.0, 90.0, 0.0] {
        let processes = [
            process(pid: 20, elapsed: 91, command: "claude"),
            process(pid: 22, ppid: 20, command: "sh"),
            process(pid: 23, ppid: 22, cpu: cpu, command: "codex")
        ]
        let rows = TaskSession.assemble(processes: processes, identities: identities, projectNames: [:],
                                        showProject: false, selfPID: 999)
        #expect(rows.count == 1)
        #expect(rows.first?.pid == 20)
        #expect(rows.first?.elapsedSeconds == 91)
        #expect(rows.first?.phase == (cpu == 0 ? .waiting : .running))
    }
}

@Test("Host live scheduling registers only cadence changes and leaves old hosts on local time")
func liveSchedulingNegotiation() {
    for useHost in [false, true] {
        let collector = StubCollector()
        let box = ResponseBox()
        let server = AITasksServer(collector: collector, writer: { box.append($0) }, enableTimer: true)
        let t = Date.now
        collector.snapshot = AITaskSnapshot(collectedAt: t, tasks: [])
        server.handleMessageSync(["method": "plugin.handshake", "id": 1,
            "params": ["hostCapabilities": useHost ? ["host.schedule.live"] : []]], now: t)
        defer { server.handleMessageSync(["method": "plugin.shutdown"]) }
        func plans() -> [Double] {
            box.messages.filter { $0["method"] as? String == "host.schedule.live" }.compactMap {
                ($0["params"] as? [String: Any])?["seconds"] as? Double
            }
        }
        #expect(plans() == (useHost ? [15] : []))
        guard useHost else { continue }
        collector.snapshot = AITaskSnapshot(collectedAt: t, tasks: [
            AITask(pid: 72, toolName: "Codex", elapsedSeconds: 1, phase: .running, project: nil)
        ])
        for id in [2, 3] {
            server.handleMessageSync(["method": "plugin.scheduleTick", "id": id], now: t.addingTimeInterval(Double(id)))
            let response = box.messages.first { $0["id"] as? Int == id }?["result"] as? [String: String]
            #expect(response?["status"] == "ok")
        }
        #expect(plans() == [15, 3])
    }
}

@Test("An in-flight poll cannot block the popover or overtake the next locale change")
func popoverDuringCollection() throws {
    final class Paused: AgentProcessCollecting, @unchecked Sendable {
        let started = DispatchSemaphore(value: 0)
        let resume = DispatchSemaphore(value: 0)
        private var calls = 0 // Accessed only by the serial collector.
        func collect(showProject: Bool) -> AITaskSnapshot? {
            calls += 1
            if calls == 2 {
                started.signal()
                guard resume.wait(timeout: .now() + 5) == .success else { return nil }
            }
            return AITaskSnapshot(collectedAt: .now, tasks: [
                AITask(pid: 72, toolName: "Codex", elapsedSeconds: calls, phase: calls == 1 ? .running : .attention, project: nil)
            ])
        }
    }
    let collector = Paused(), box = ResponseBox()
    let changed = DispatchSemaphore(value: 0)
    let server = AITasksServer(collector: collector, writer: { message in
        box.append(message)
        if message["id"] as? Int == 4 { changed.signal() }
    }, enableTimer: false)
    defer { collector.resume.signal() }
    server.handleMessageSync(["method": "plugin.handshake", "id": 1,
                              "params": ["hostCapabilities": ["host.schedule.live", "ui.instrument"]]])
    box.clear()
    server.enqueue(["method": "plugin.scheduleTick", "id": 2])
    try #require(collector.started.wait(timeout: .now() + 3) == .success)
    server.enqueue(["method": "popover.render", "id": 3])
    let cached = try #require(box.messages.first { $0["id"] as? Int == 3 }?["result"] as? [String: Any])
    #expect(cached["title"] as? String == "AI 任务")
    #expect(box.messages.allSatisfy { $0["id"] as? Int != 2 })
    server.enqueue(["method": "plugin.localeChanged", "params": ["locale": "en"]])
    server.enqueue(["method": "popover.render", "id": 4])
    #expect(box.messages.allSatisfy { $0["id"] as? Int != 4 })
    collector.resume.signal()
    try #require(changed.wait(timeout: .now() + 3) == .success)
    let updated = try #require(box.messages.first { $0["id"] as? Int == 4 }?["result"] as? [String: Any])
    #expect(updated["title"] as? String == "AI Tasks")
    #expect(box.messages.filter { $0["id"] as? Int == 2 }.count == 1)
    #expect(box.messages.contains { $0["method"] as? String == "host.ui.invalidate" })
}

@Test func taskSamplingHasNoCrossSessionHistoryOrSyntheticSteps() {
    let t = Date(timeIntervalSince1970: 1_796_500_000)
    func job(_ project: String, _ seconds: Int, _ steps: Int?, _ phase: AITaskPhase = .running) -> AITask {
        AITask(pid: 19, toolName: "Codex", elapsedSeconds: seconds, phase: phase, project: project, resident: true,
               facts: TaskFacts(stepCount: steps))
    }
    let live = job("One", 240, nil)
    let next = job("One",241,404)
    #expect(next.continues(live))
    #expect(next.visibleElapsed == nil)
    for replacement in [job("Two", 242, 500), job("One", 2, 5), job("One", 242, 0)] {
        #expect(!replacement.continues(next))
        let snapshot = AITaskSnapshot(collectedAt: t.addingTimeInterval(2), tasks: [replacement])
        let page = TaskPresenter.pageDocument(snapshot: snapshot, options: .init(),
                                               capabilities: HostCapabilities(rawList: ["ui.instrument"]))
        #expect(!String(describing: page).contains("samples"))
        #expect(!String(describing: page).contains("404"))
    }
    var state = TaskLifecycleState()
    _ = TaskSession.refineLifecycle(tasks: [live], now: t, state: &state)
    let fresh = TaskSession.refineLifecycle(tasks: [job("Two", 270, nil)], now: t.addingTimeInterval(30), state: &state)
    #expect(fresh.first?.elapsedSeconds == 0)
    #expect(state.residentMemory[live.pid]?.lastTask.project == "Two")
    #expect(state.residentMemory[live.pid]?.startedAt == t.addingTimeInterval(30))
    #expect(fresh.first?.id == live.id)
    let paused = TaskSession.refineLifecycle(tasks: [job("Three", 1, nil, .waiting)], now: t.addingTimeInterval(31), state: &state)
    #expect(paused.isEmpty)
}

@Test func taskMetadataExcludesPayloadsAndInvalidClocks() {
    func parse(_ argv: [String]) -> String? {
        var data = withUnsafeBytes(of: Int32(argv.count)) { Array($0) }
        for field in ["/usr/local/bin/fixture"] + argv + ["PRIVATE_ENV"] {
            data.append(contentsOf: field.utf8)
            data.append(0)
        }
        return AgentProcessCollector.parseProcArgs2(data, byteCount: data.count)
    }
    #expect(!AgentProcessCollector.needsArguments("/usr/bin/printf"))
    #expect(!AgentProcessCollector.needsArguments("/bin/sh"))
    #expect(AgentProcessCollector.needsArguments("/usr/local/bin/node"))
    #expect(AgentProcessCollector.needsArguments("/opt/codex"))
    #expect(AgentProcessCollector.parseProcArgs2([], byteCount: 500) == nil)
    #expect(parse(["claude", "--prompt=PRIVATE_PROMPT"]) == "claude --non-interactive")
    #expect(parse(["codex", "exec", "--prompt=PRIVATE_PROMPT", "/private/work", "PRIVATE_VALUE"]) == "codex exec")
    #expect(parse(["node", "safe.js", "read @openai/codex elsewhere"]) == "node")
    #expect(parse(["node", "/opt/@openai/codex/bin/codex.js", "exec", "PRIVATE_VALUE"]) == "node /opt/@openai/codex/bin/codex.js exec")
    #expect(TaskSession.parseEtime("9223372036854775807-10:05:11") == nil)
    #expect(TaskSession.parseEtime("11::12") == nil)
    #expect(TaskSession.parseEtime("01:60") == nil)
    #expect(TaskSession.parseEtime("1-10:59:12") == 125952)
    #expect(TaskSession.parseUnixTimestamp("infinity") == nil)
}

@Test func stoppedTaskServerDiscardsLateCollection() {
    final class StoppingCollector: AgentProcessCollecting, @unchecked Sendable {
        weak var owner: AITasksServer?
        func collect(showProject: Bool) -> AITaskSnapshot? {
            owner?.handleMessageSync(["method": "plugin.shutdown"])
            return AITaskSnapshot(collectedAt: .now, tasks: [
                AITask(pid: 1, toolName: "Codex", elapsedSeconds: 33, phase: .attention, project: nil)
            ])
        }
    }
    let collector = StoppingCollector(), box = ResponseBox()
    let server = AITasksServer(collector: collector, writer: { box.append($0) }, enableTimer: false)
    collector.owner = server
    server.pollOnceSync()
    #expect(box.messages.isEmpty)
}

@Test func orphanShmDoesNotCreateOrChangeAnExternalDatabaseSidecar() throws {
    let dir = try makeScratchDirectory(name: "orphan-shm")
    defer { try? FileManager.default.removeItem(at: dir) }
    let db = dir.appendingPathComponent("session.sqlite").path
    try execSQLite(at: db, sql: "PRAGMA journal_mode=WAL; CREATE TABLE t (v TEXT); INSERT INTO t VALUES ('ok');")
    try checkpointAndRemoveWALSidecars(at: db)
    let shm = URL(fileURLWithPath: db + "-shm"), initial = Data(repeating: 0, count: 32768)
    try initial.write(to: shm)
    let rows: [[String]]? = ReadOnlySQLite.withDatabase(path: db) { $0.queryRows("SELECT v FROM t;") }
    #expect(rows == [["ok"]])
    #expect(!FileManager.default.fileExists(atPath: db + "-wal"))
    #expect(try Data(contentsOf: shm) == initial)
}

@Test func indexedProgressBelongsToOneToolAndOneTurn() {
    let collector = AgentProcessCollector(), now = Date()
    var row = IndexedSession(id: "same-id", startedAt: now.addingTimeInterval(-8000), facts: TaskFacts(stepCount: 1))
    #expect(collector.recordObservedProgress([row], source: "Codex", now: now).isEmpty)
    row.facts.stepCount = 4
    #expect(collector.recordObservedProgress([row], source: "zCode", now: now).isEmpty)
    #expect(collector.recordObservedProgress([row], source: "Codex", now: now)[row.id] == now)
    row.startedAt = now.addingTimeInterval(-7000)
    #expect(collector.recordObservedProgress([row], source: "Codex", now: now).isEmpty)
}

@Test func openingTasksFromMenuOverridesOnlyThePreviousWindowFilter() throws {
    let now = Date(timeIntervalSince1970: 1_796_500_000)
    let collector = StubCollector(), box = ResponseBox()
    let waiting = AITask(pid: 9, toolName: "Codex", elapsedSeconds: 43, phase: .waiting, project: nil)
    let blocked = AITask(pid: 3, toolName: "Cursor", elapsedSeconds: nil, phase: .attention, project: nil)
    collector.snapshot = AITaskSnapshot(collectedAt: now, tasks: [waiting, blocked, blocked])
    let server = AITasksServer(collector: collector, writer: { box.append($0) }, enableTimer: false)
    func read(_ method: String, _ params: [String: Any] = [:]) throws -> [String: Any] {
        box.clear()
        server.handleMessageSync(["method":method,"id":36,"params":params], now: now)
        let message = try #require(box.messages.first { $0["id"] as? Int == 36 })
        return try #require(message["result"] as? [String: Any])
    }
    func count(_ result: [String: Any]) throws -> Int {
        let blocks = try #require(result["blocks"] as? [[String: Any]])
        let panel = try #require(blocks.last?["panel"] as? [String: Any])
        return try #require(panel["items"] as? [[String: Any]]).count
    }
    _ = try read("plugin.handshake", ["protocolVersion":1, "hostCapabilities":["ui.instrument", "ui.page.fromPopover"]])
    #expect(try count(read("page.action", ["actionId":"filter:waiting"])) == 1)
    #expect(try read("menubar.render")["sidebarText"] as? String == "2")
    #expect(try read("menubar.render")["sidebarAttention"] as? Bool == true)
    #expect(try count(read("popover.render")) == 2)
    #expect(try read("popover.render")["alignPageOnOpen"] as? Bool == true)
    #expect(try count(read("page.render")) == 1)
    #expect(try count(read("page.render", ["fromPopover":true])) == 2)
    #expect(try count(read("page.render")) == 2)
}

@Test func terminalTurnElapsedCannotGrowWhenMetadataIsTouched() throws {
    let now = Date(timeIntervalSince1970: 1_796_500_000)
    let rows = TaskSession.parseCodexTurnRows([["thread-1234567890A", "1796499900", "failed", "", "9", "", "1796499923"]])
    let meta = CodexThreadMetadata(threadID:"thread-1234567890A", archived:false, updatedAt:now, facts:.empty)
    let merged = TaskSession.mergeCodexMetadata(rows, byThreadID: ["thread-1234567890A":meta], stateIndexAvailable: true)
    for seconds in [0, 10] {
        let live = TaskSession.applyingCodexSessions(tasks: [], sessions: merged, now: now.addingTimeInterval(Double(seconds)))
        #expect(live.first?.elapsedSeconds == 23)
    }
    let never = TaskSession.applyingCodexSessions(tasks: [], sessions: merged, now: now.addingTimeInterval(850))
    #expect(never.isEmpty)
    #expect(TaskSession.sessionTitle("/Users/example/private") == nil)
    #expect(TaskSession.sessionTitle("sh -c 'echo hello'") == nil)
}

@Test func absentTurnIsNotProofOfCompletion() {
    let now = Date(timeIntervalSince1970: 1_796_500_000)
    for indexed in [false,true] {
        var state = TaskLifecycleState()
        func snapshot(_ offset: Int, _ phase: AITaskPhase?) -> [AITaskPhase] {
            let rows = phase.map { [AITask(pid: 18, toolName:"Runner", elapsedSeconds:90, phase:$0,
                                          project:nil, indexed:indexed)] } ?? []
            return TaskSession.refineLifecycle(tasks:rows,now:now.addingTimeInterval(Double(offset)),state:&state).map(\.phase)
        }
        #expect(snapshot(0, .running) == [.running])
        #expect(snapshot(3, nil).isEmpty)
        #expect(snapshot(6, .running) == [.running])
        #expect(snapshot(7, .failed) == [.failed])
        #expect(snapshot(8, nil).isEmpty)
        #expect(snapshot(9, .running) == [.running])
        #expect(snapshot(10, .done) == [.done])
        #expect(snapshot(11, .running) == [.running])
        #expect(snapshot(12, nil).isEmpty)
    }
}
