import Foundation

enum AITaskPhase: String, Equatable, Sendable {
    case running
    case waiting
    /// The turn is blocked on a person: an approval or a question.
    case attention
    /// The current turn failed and the session is still the live one.
    case failed
}

struct TaskFacts: Equatable, Sendable {
    var model: String?
    var effort: String?
    var branch: String?
    var fileCount: Int?
    var additions: Int?
    var deletions: Int?
    var currentTool: String?
    var openTodos: Int?
    var stepCount: Int?
    var nested: Bool = false
    var agentName: String?

    static let empty = TaskFacts()
}

struct AITask: Equatable, Sendable, Identifiable {
    let pid: Int32
    let toolName: String
    let elapsedSeconds: Int
    let phase: AITaskPhase
    let project: String?
    /// Stays alive between turns. Shown only while busy, measured from the busy streak.
    var resident: Bool = false
    /// Short session name from a status index. Prompts are never stored here.
    var title: String? = nil
    var facts: TaskFacts = .empty

    var id: String { "pid-\(pid)" }
}

struct AITaskSnapshot: Equatable, Sendable {
    var collectedAt: Date
    var tasks: [AITask]

    static let empty = AITaskSnapshot(collectedAt: .distantPast, tasks: [])
}

struct ListedProcess: Equatable, Sendable {
    let pid: Int32
    let ppid: Int32
    let elapsedSeconds: Int
    let state: String
    let cpuPercent: Double
    let command: String
}

struct AgentIdentity: Equatable, Sendable {
    var name: String
    var resident: Bool
}

struct AntigravitySession: Equatable, Sendable {
    var id: String
    var project: String?
    var startedAt: Date?
    var title: String? = nil
    var phase: AITaskPhase = .running
    var facts: TaskFacts = .empty
}

struct ResidentMemory: Equatable, Sendable {
    var startedAt: Date
    var lastRunningAt: Date
}

enum TaskSession {
    static let runningCPUThreshold = 3.0
    static let residentGrace: TimeInterval = 12

    private static let strictNames: [String: String] = [
        "claude": "Claude Code",
        "claude-code": "Claude Code",
        "codex": "Codex",
        "codex-cli": "Codex",
        "cursor-agent": "Cursor Agent",
        "gemini": "Gemini",
        "qwen": "Qwen",
        "kimi": "Kimi",
        "kimi-cli": "Kimi",
        "grok": "Grok",
        "aider": "Aider",
        "openclaw": "OpenClaw",
        "opencode": "OpenCode",
        "hermes": "Hermes",
        "crush": "Crush",
        "goose": "Goose",
        "antigravity": "AntiGravity",
        "qoder": "Qoder",
        "workbuddy": "WorkBuddy",
        "minimax": "MiniMax",
        "mimocode": "MiMo",
        "dimagent": "DimAgent",
        "zcode": "zCode",
        "deepseek": "DeepSeek",
        "deepseek-harness": "DeepSeek",
        "trae-cli": "Trae",
    ]

    private static let shortNames: [String: String] = [
        "pi": "PI",
        "amp": "Amp",
        "droid": "Droid",
        "agy": "AntiGravity",
        "alma": "Alma",
        "dsh": "DeepSeek",
        "omp": "Oh My Pi",
        "trae": "Trae",
        "copilot": "Copilot",
        "mcode": "MiniMax",
    ]

    private static let markers: [(String, String)] = [
        ("@anthropic-ai/claude-code", "Claude Code"),
        ("claude-code", "Claude Code"),
        ("@openai/codex", "Codex"),
        ("@google/gemini-cli", "Gemini"),
        ("gemini-cli", "Gemini"),
        ("qwen-code", "Qwen"),
        ("kimi-code", "Kimi"),
        ("cursor-agent", "Cursor Agent"),
    ]

    private static let systemPrefixes = [
        "/usr/bin/", "/bin/", "/sbin/", "/usr/sbin/", "/System/", "/usr/libexec/",
    ]

    static func parseProcessList(_ text: String) -> [ListedProcess] {
        var processes: [ListedProcess] = []
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }
            let parts = line.split(separator: " ", maxSplits: 5, omittingEmptySubsequences: true)
            guard parts.count == 6,
                  let pid = Int32(parts[0]), pid > 0,
                  let ppid = Int32(parts[1]),
                  let elapsed = parseEtime(String(parts[2])),
                  let cpu = Double(parts[4]) else {
                continue
            }
            let state = String(parts[3])
            guard !state.uppercased().hasPrefix("Z") else { continue }
            let command = String(parts[5]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !command.isEmpty else { continue }
            processes.append(ListedProcess(
                pid: pid,
                ppid: ppid,
                elapsedSeconds: max(0, elapsed),
                state: state,
                cpuPercent: cpu,
                command: String(command.prefix(4096))
            ))
        }
        return processes
    }

    static func parseEtime(_ raw: String) -> Int? {
        var days = 0
        var clock = raw
        if let dash = raw.firstIndex(of: "-") {
            guard let parsedDays = Int(raw[..<dash]) else { return nil }
            days = parsedDays
            clock = String(raw[raw.index(after: dash)...])
        }
        let pieces = clock.split(separator: ":").compactMap { Int($0) }
        guard pieces.count == clock.split(separator: ":").count else { return nil }
        let seconds: Int
        switch pieces.count {
        case 2: seconds = pieces[0] * 60 + pieces[1]
        case 3: seconds = pieces[0] * 3600 + pieces[1] * 60 + pieces[2]
        default: return nil
        }
        return days * 86_400 + seconds
    }

    static func antigravityDesktopIsOpen(command: String) -> Bool {
        isDesktopBundle(command: command, executablePath: "", marker: "antigravity.app/")
    }

    static func workbuddyHostIsOpen(command: String) -> Bool {
        isDesktopBundle(command: command, executablePath: "", marker: "workbuddy.app/")
            || (basename(firstToken(command)) == "workbuddy" && !command.lowercased().contains(".app/"))
    }

    static func zcodeHostIsOpen(command: String) -> Bool {
        isDesktopBundle(command: command, executablePath: "", marker: "zcode.app/")
            || (basename(firstToken(command)) == "zcode" && !command.lowercased().contains(".app/"))
    }

    static func opencodeHostIsOpen(command: String) -> Bool {
        basename(firstToken(command)) == "opencode" && !command.lowercased().contains(".app/")
    }

    static func hermesHostIsOpen(command: String) -> Bool {
        basename(firstToken(command)) == "hermes" && !command.lowercased().contains(".app/")
    }

    static func minimaxHostIsOpen(command: String) -> Bool {
        let name = basename(firstToken(command))
        return (name == "minimax" || name == "mcode") && !command.lowercased().contains(".app/")
    }

    /// Codex CLI, Codex.app, or the Codex binary hosted inside ChatGPT.app.
    static func codexHostIsOpen(command: String) -> Bool {
        let lowered = command.lowercased()
        if lowered.contains("/codex.app/") { return true }
        if lowered.contains("chatgpt.app/"), lowered.contains("codex") { return true }
        return basename(firstToken(command)) == "codex" && !lowered.contains(".app/")
    }

    static func mightMatch(command: String) -> Bool {
        let lowered = command.lowercased()
        if isAntigravityApp(command: lowered, executablePath: "") || lowered.contains("antigravity-codex-daemon") {
            return true
        }
        if isDesktopBundle(command: lowered, executablePath: "", marker: "workbuddy.app/")
            || isDesktopBundle(command: lowered, executablePath: "", marker: "zcode.app/") {
            return true
        }
        if lowered.contains(".app/") || lowered.contains("aibro-plugin") || lowered.contains("language-server") {
            return false
        }
        let argv0 = basename(firstToken(command))
        if strictNames[argv0] != nil || shortNames[argv0] != nil {
            return true
        }
        return markers.contains { lowered.contains($0.0) }
    }

    static func toolName(command: String, executablePath: String) -> String? {
        identify(command: command, executablePath: executablePath)?.name
    }

    static func identify(command: String, executablePath: String) -> AgentIdentity? {
        let executable = executablePath.trimmingCharacters(in: .whitespacesAndNewlines)
        let blob = (command + " " + executable).lowercased()
        if isAntigravityApp(command: command, executablePath: executable) || blob.contains("antigravity-codex-daemon") {
            return AgentIdentity(name: "AntiGravity", resident: true)
        }
        if isDesktopBundle(command: command, executablePath: executable, marker: "workbuddy.app/") {
            return AgentIdentity(name: "WorkBuddy", resident: true)
        }
        if isDesktopBundle(command: command, executablePath: executable, marker: "zcode.app/") {
            return AgentIdentity(name: "zCode", resident: true)
        }
        if blob.contains(".app/") || blob.contains("aibro-plugin") || blob.contains("language-server") {
            return nil
        }
        let executableBase = basename(executable)
        if let name = strictNames[executableBase] {
            return AgentIdentity(name: name, resident: name == "Cursor Agent")
        }
        let argv0 = basename(firstToken(command))
        if let name = strictNames[argv0] {
            return AgentIdentity(name: name, resident: name == "Cursor Agent")
        }
        if let marker = markers.first(where: { blob.contains($0.0) }) {
            return AgentIdentity(name: marker.1, resident: marker.1 == "Cursor Agent")
        }
        guard executable.contains("/"), !isSystemExecutable(executable), let name = shortNames[executableBase] else {
            return nil
        }
        return AgentIdentity(name: name, resident: false)
    }

    static func phase(state: String, cpuPercent: Double) -> AITaskPhase {
        if state.uppercased().hasPrefix("R") || cpuPercent >= runningCPUThreshold {
            return .running
        }
        return .waiting
    }

    static func assemble(
        processes: [ListedProcess],
        executablePaths: [Int32: String],
        projectNames: [Int32: String],
        showProject: Bool,
        selfPID: Int32
    ) -> [AITask] {
        var parentOf: [Int32: Int32] = [:]
        parentOf.reserveCapacity(processes.count)
        for process in processes {
            parentOf[process.pid] = process.ppid
        }

        var matched: [(ListedProcess, AgentIdentity)] = []
        var matchedPIDs = Set<Int32>()
        var ownPhase: [Int32: AITaskPhase] = [:]
        for process in processes where process.pid != selfPID {
            guard mightMatch(command: process.command) else { continue }
            let executable = executablePaths[process.pid] ?? ""
            guard let identity = identify(command: process.command, executablePath: executable) else { continue }
            matched.append((process, identity))
            matchedPIDs.insert(process.pid)
            ownPhase[process.pid] = phase(state: process.state, cpuPercent: process.cpuPercent)
        }
        var runningRoots = Set<Int32>()
        for (process, _) in matched where ownPhase[process.pid] == .running {
            runningRoots.insert(rootPID(process.pid, parents: parentOf, matched: matchedPIDs))
        }

        let tasks = matched.compactMap { process, identity -> AITask? in
            if hasMatchedAncestor(pid: process.pid, parents: parentOf, matched: matchedPIDs) {
                return nil
            }
            let project = showProject ? projectNames[process.pid] : nil
            let resolvedPhase: AITaskPhase = runningRoots.contains(process.pid) ? .running : (ownPhase[process.pid] ?? .waiting)
            return AITask(
                pid: process.pid,
                toolName: identity.name,
                elapsedSeconds: process.elapsedSeconds,
                phase: resolvedPhase,
                project: project,
                resident: identity.resident
            )
        }
        return refineOrder(tasks)
    }

    /// The desktop app is one process for every open conversation. When the session
    /// index is readable, each running conversation is its own task. `nil` keeps the
    /// process fallback.
    static func applyingAntigravitySessions(
        tasks: [AITask],
        sessions: [AntigravitySession]?,
        now: Date
    ) -> [AITask] {
        guard let sessions else { return tasks }
        let kept = tasks.filter { !($0.toolName == "AntiGravity" && $0.resident) }
        let extras = sessions.map { session in
            let elapsed = session.startedAt.map { max(0, Int(now.timeIntervalSince($0))) } ?? 0
            return AITask(
                pid: syntheticPID(for: session.id),
                toolName: "AntiGravity",
                elapsedSeconds: elapsed,
                phase: session.phase,
                project: session.project,
                title: session.title,
                facts: session.facts
            )
        }
        return refineOrder(kept + extras)
    }

    /// Codex keeps one row per open turn. An open app with no turn is not a task.
    /// `nil` keeps the process fallback.
    static func applyingCodexSessions(
        tasks: [AITask],
        sessions: [AntigravitySession]?,
        now: Date
    ) -> [AITask] {
        guard let sessions else { return tasks }
        let kept = tasks.filter { $0.toolName != "Codex" }
        let extras = sessions.map { session in
            let elapsed = session.startedAt.map { max(0, Int(now.timeIntervalSince($0))) } ?? 0
            return AITask(
                pid: syntheticPID(for: "codex-" + session.id),
                toolName: "Codex",
                elapsedSeconds: elapsed,
                phase: session.phase,
                project: session.project,
                title: session.title,
                facts: session.facts
            )
        }
        return refineOrder(kept + extras)
    }

    /// Each thread keeps its newest turn. An older row left at `inProgress` is not a live task.
    static func parseCodexTurns(_ text: String) -> [AntigravitySession] {
        struct Row {
            var startedAt: Date?
            var status: String
            var stamp: TimeInterval
        }
        var latest: [String: Row] = [:]
        for raw in text.split(whereSeparator: \.isNewline) {
            let fields = raw.split(separator: "\u{1f}", omittingEmptySubsequences: false).map(String.init)
            guard fields.count >= 3 else { continue }
            let id = fields[0].trimmingCharacters(in: .whitespacesAndNewlines)
            let status = fields[2].trimmingCharacters(in: .whitespacesAndNewlines)
            guard isTrackID(id), !status.isEmpty else { continue }
            let startedAt = parseUnixTimestamp(fields[1])
            let stamp = startedAt?.timeIntervalSince1970 ?? -1
            if let existing = latest[id], existing.stamp >= stamp { continue }
            latest[id] = Row(startedAt: startedAt, status: status, stamp: stamp)
        }
        return latest.compactMap { id, row in
            guard row.status == "inProgress" else { return nil }
            return AntigravitySession(id: id, project: nil, startedAt: row.startedAt)
        }.sorted { $0.id < $1.id }
    }

    /// A session index replaces that tool's process rows. An empty index removes them
    /// only when `replaceWhenEmpty` is set; otherwise the process row stays.
    static func applyingToolSessions(
        tasks: [AITask],
        toolName: String,
        sessions: [AntigravitySession]?,
        now: Date,
        replaceWhenEmpty: Bool
    ) -> [AITask] {
        guard let sessions else { return tasks }
        if sessions.isEmpty, !replaceWhenEmpty { return tasks }
        let kept = tasks.filter { $0.toolName != toolName }
        let extras = sessions.map { session in
            let elapsed = session.startedAt.map { max(0, Int(now.timeIntervalSince($0))) } ?? 0
            return AITask(
                pid: syntheticPID(for: toolName + "-" + session.id),
                toolName: toolName,
                elapsedSeconds: elapsed,
                phase: session.phase,
                project: session.project,
                title: session.title,
                facts: session.facts
            )
        }
        return refineOrder(kept + extras)
    }

    static func assignCodexProjects(
        _ sessions: [AntigravitySession],
        projects: [String: String],
        titles: [String: String] = [:],
        facts: [String: TaskFacts] = [:]
    ) -> [AntigravitySession] {
        sessions.map { session in
            AntigravitySession(
                id: session.id,
                project: projects[session.id] ?? session.project,
                startedAt: session.startedAt,
                title: titles[session.id] ?? session.title,
                phase: session.phase,
                facts: facts[session.id] ?? session.facts
            )
        }
    }

    static func parseCodexProjects(_ text: String, home: String) -> (projects: [String: String], titles: [String: String], facts: [String: TaskFacts]) {
        var projects: [String: String] = [:]
        var titles: [String: String] = [:]
        var facts: [String: TaskFacts] = [:]
        for raw in text.split(whereSeparator: \.isNewline) {
            let fields = raw.split(separator: "\u{1f}", omittingEmptySubsequences: false).map(String.init)
            guard fields.count >= 2 else { continue }
            let id = fields[0].trimmingCharacters(in: .whitespacesAndNewlines)
            guard isTrackID(id) else { continue }
            if projects[id] == nil, let name = projectBasename(cwd: fields[1], home: home) {
                projects[id] = name
            }
            if titles[id] == nil, fields.count >= 3, let title = sessionTitle(fields[2]) {
                titles[id] = title
            }
            if facts[id] == nil {
                facts[id] = parseFacts(fields, start: 3)
            }
        }
        return (projects, titles, facts)
    }

    /// Rows are id, short title, directory, start time, and `running`, `attention`, or `failed`.
    /// Optional columns after that are model, effort, branch, file count, additions, deletions,
    /// current tool, open todos, steps, nested flag, and agent name.
    static func parseIndexedSessions(_ text: String, home: String) -> [AntigravitySession] {
        var sessions: [AntigravitySession] = []
        var seen = Set<String>()
        for raw in text.split(whereSeparator: \.isNewline) {
            let fields = raw.split(separator: "\u{1f}", omittingEmptySubsequences: false).map(String.init)
            guard fields.count >= 5 else { continue }
            let id = fields[0].trimmingCharacters(in: .whitespacesAndNewlines)
            let token = fields[4].trimmingCharacters(in: .whitespacesAndNewlines)
            guard isSessionKey(id), seen.insert(id).inserted, token == "running" || token == "attention" || token == "failed" else { continue }
            let startedAt = parseUnixTimestamp(fields[3]) ?? parseTimestamp(fields[3])
            let phase: AITaskPhase = switch token {
            case "attention": .attention
            case "failed": .failed
            default: .running
            }
            sessions.append(AntigravitySession(
                id: id,
                project: projectBasename(cwd: fields[2], home: home),
                startedAt: startedAt,
                title: sessionTitle(fields[1]),
                phase: phase,
                facts: parseFacts(fields, start: 5)
            ))
        }
        return sessions.sorted { $0.id < $1.id }
    }

    /// Short labels and counters. Empty columns stay empty. Zero is kept so a deletion count can be zero beside a positive addition.
    static func parseFacts(_ fields: [String], start: Int) -> TaskFacts {
        func text(_ offset: Int, _ limit: Int) -> String? {
            guard fields.count > start + offset else { return nil }
            return shortLabel(fields[start + offset], limit: limit)
        }
        func number(_ offset: Int) -> Int? {
            guard fields.count > start + offset else { return nil }
            let raw = fields[start + offset].trimmingCharacters(in: .whitespacesAndNewlines)
            guard let value = Int(raw), (0..<1_000_000).contains(value) else { return nil }
            return value
        }
        let nested = fields.count > start + 9 && fields[start + 9].trimmingCharacters(in: .whitespacesAndNewlines) == "1"
        return TaskFacts(
            model: text(0, 40),
            effort: text(1, 16),
            branch: text(2, 40),
            fileCount: number(3),
            additions: number(4),
            deletions: number(5),
            currentTool: text(6, 32),
            openTodos: number(7),
            stepCount: number(8),
            nested: nested,
            agentName: text(10, 24)
        )
    }

    static func shortLabel(_ raw: String, limit: Int) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...limit).contains(trimmed.count) else { return nil }
        guard !trimmed.unicodeScalars.contains(where: { $0.value < 32 }) else { return nil }
        return trimmed
    }

    /// A display name, never a prompt. One line, at most 48 characters.
    static func sessionTitle(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...48).contains(trimmed.count) else { return nil }
        guard !trimmed.unicodeScalars.contains(where: { $0.value < 32 }) else { return nil }
        return trimmed
    }

    static func parseAntigravitySessions(_ text: String, home: String) -> [AntigravitySession] {
        var sessions: [AntigravitySession] = []
        var seen = Set<String>()
        for raw in text.split(whereSeparator: \.isNewline) {
            let fields = raw.split(separator: "\u{1f}", omittingEmptySubsequences: false).map(String.init)
            guard fields.count >= 3 else { continue }
            let id = fields[0].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard isConversationID(id), seen.insert(id).inserted else { continue }
            let project = projectName(fromWorkspaceURIs: fields[1], home: home)
            let startedAt = parseTimestamp(fields[2])
            let title = fields.count >= 4 ? sessionTitle(fields[3]) : nil
            var facts = TaskFacts()
            if fields.count >= 5, let steps = Int(fields[4].trimmingCharacters(in: .whitespacesAndNewlines)), (0..<1_000_000).contains(steps) {
                facts.stepCount = steps
            }
            if fields.count >= 6 {
                facts.agentName = shortLabel(fields[5], limit: 24)
            }
            if fields.count >= 7 {
                facts.nested = fields[6].trimmingCharacters(in: .whitespacesAndNewlines) == "1"
            }
            sessions.append(AntigravitySession(id: id, project: project, startedAt: startedAt, title: title, facts: facts))
        }
        return sessions
    }

    static func syntheticPID(for sessionID: String) -> Int32 {
        var hash: UInt32 = 2_166_136_261
        for byte in sessionID.utf8 {
            hash ^= UInt32(byte)
            hash = hash &* 16_777_619
        }
        let value = Int32(bitPattern: hash | 0x8000_0000)
        return value == Int32.min ? -1 : value
    }

    /// Resident helpers stay alive between turns. Count one only while it is
    /// actually running, and measure that busy streak instead of process uptime.
    static func refineResident(
        tasks: [AITask],
        now: Date,
        memory: inout [Int32: ResidentMemory]
    ) -> [AITask] {
        var next: [Int32: ResidentMemory] = [:]
        var refined: [AITask] = []
        for task in tasks {
            guard task.resident else {
                refined.append(task)
                continue
            }
            if task.phase == .running {
                let started = memory[task.pid]?.startedAt ?? now
                next[task.pid] = ResidentMemory(startedAt: started, lastRunningAt: now)
                refined.append(AITask(
                    pid: task.pid,
                    toolName: task.toolName,
                    elapsedSeconds: max(0, Int(now.timeIntervalSince(started))),
                    phase: .running,
                    project: task.project,
                    resident: true,
                    title: task.title,
                    facts: task.facts
                ))
            } else if let previous = memory[task.pid],
                      now.timeIntervalSince(previous.lastRunningAt) <= residentGrace {
                next[task.pid] = previous
                refined.append(AITask(
                    pid: task.pid,
                    toolName: task.toolName,
                    elapsedSeconds: max(0, Int(now.timeIntervalSince(previous.startedAt))),
                    phase: .waiting,
                    project: task.project,
                    resident: true,
                    title: task.title,
                    facts: task.facts
                ))
            }
        }
        memory = next
        return refineOrder(refined)
    }

    private static func refineOrder(_ tasks: [AITask]) -> [AITask] {
        tasks.sorted { lhs, rhs in
            if lhs.phase != rhs.phase { return phaseRank(lhs.phase) < phaseRank(rhs.phase) }
            if lhs.elapsedSeconds != rhs.elapsedSeconds { return lhs.elapsedSeconds > rhs.elapsedSeconds }
            if lhs.toolName != rhs.toolName { return lhs.toolName < rhs.toolName }
            return lhs.pid < rhs.pid
        }
    }

    static func projectBasename(cwd: String, home: String) -> String? {
        let path = cwd.trimmingCharacters(in: .whitespacesAndNewlines)
        guard path.hasPrefix("/") else { return nil }
        let standard = URL(fileURLWithPath: path).standardizedFileURL.path
        let homePath = URL(fileURLWithPath: home).standardizedFileURL.path
        if standard == "/" || standard == homePath { return nil }
        let blocked = ["/usr", "/bin", "/sbin", "/System", "/Library", "/Applications", "/opt", "/private", "/tmp", "/var"]
        if blocked.contains(where: { standard == $0 || standard.hasPrefix($0 + "/") }) {
            return nil
        }
        if standard.hasPrefix(homePath + "/Library/") { return nil }
        let base = URL(fileURLWithPath: standard).lastPathComponent
        guard !base.isEmpty, base != ".", base != "..", !base.hasPrefix(".") else { return nil }
        guard base.count <= 48, !base.contains("/"), !base.unicodeScalars.contains(where: { $0.value < 32 }) else {
            return nil
        }
        return base
    }

    static func formatElapsed(_ seconds: Int) -> String {
        guard seconds >= 0 else { return "—" }
        if seconds < 60 { return "\(seconds)s" }
        if seconds < 3_600 { return "\(seconds / 60)m" }
        if seconds < 86_400 {
            let hours = seconds / 3_600
            let minutes = (seconds % 3_600) / 60
            return minutes == 0 ? "\(hours)h" : "\(hours)h \(minutes)m"
        }
        let days = seconds / 86_400
        let hours = (seconds % 86_400) / 3_600
        return hours == 0 ? "\(days)d" : "\(days)d \(hours)h"
    }

    static func parseLsofCwd(_ text: String) -> [Int32: String] {
        var paths: [Int32: String] = [:]
        var currentPID: Int32?
        var expectPath = false
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = String(raw)
            if line.hasPrefix("p"), let pid = Int32(line.dropFirst()), pid > 0 {
                currentPID = pid
                expectPath = false
            } else if line == "fcwd" {
                expectPath = true
            } else if expectPath, line.hasPrefix("n"), let pid = currentPID {
                let path = String(line.dropFirst())
                if path.hasPrefix("/") {
                    paths[pid] = path
                }
                expectPath = false
            }
        }
        return paths
    }

    private static func rootPID(_ pid: Int32, parents: [Int32: Int32], matched: Set<Int32>) -> Int32 {
        var current = pid
        var root = pid
        var seen = Set<Int32>()
        while let parent = parents[current], parent > 1, matched.contains(parent), seen.insert(parent).inserted {
            root = parent
            current = parent
        }
        return root
    }

    private static func hasMatchedAncestor(pid: Int32, parents: [Int32: Int32], matched: Set<Int32>) -> Bool {
        var current = parents[pid]
        var seen = Set<Int32>()
        for _ in 0..<8 {
            guard let parent = current, parent > 1, seen.insert(parent).inserted else { return false }
            if matched.contains(parent) { return true }
            current = parents[parent]
        }
        return false
    }

    static func parseUnixTimestamp(_ raw: String) -> Date? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let value = Double(trimmed), value > 0 else { return nil }
        let seconds = value > 10_000_000_000 ? value / 1000 : value
        return Date(timeIntervalSince1970: seconds)
    }

    private static func isSessionKey(_ value: String) -> Bool {
        guard (8...96).contains(value.count) else { return false }
        return value.unicodeScalars.allSatisfy {
            CharacterSet(charactersIn: "0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ_-").contains($0)
        }
    }

    private static func isTrackID(_ value: String) -> Bool {
        guard (16...80).contains(value.count) else { return false }
        return value.unicodeScalars.allSatisfy { CharacterSet(charactersIn: "0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ_-").contains($0) }
    }

    private static func isConversationID(_ value: String) -> Bool {
        guard value.count == 36 else { return false }
        let pieces = value.split(separator: "-")
        let lengths = pieces.map(\.count)
        guard lengths == [8, 4, 4, 4, 12] else { return false }
        return value.unicodeScalars.allSatisfy { CharacterSet(charactersIn: "0123456789abcdef-").contains($0) }
    }

    static func parseTimestamp(_ raw: String) -> Date? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let normalized = trimmed.replacingOccurrences(of: " ", with: "T")
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: normalized) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: normalized)
    }

    private static func projectName(fromWorkspaceURIs text: String, home: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let data = trimmed.data(using: .utf8),
              let values = try? JSONDecoder().decode([String].self, from: data) else {
            return nil
        }
        for value in values {
            let path: String
            if let url = URL(string: value), url.isFileURL {
                path = url.path
            } else if value.hasPrefix("/") {
                path = value
            } else {
                continue
            }
            if let name = projectBasename(cwd: path, home: home) {
                return name
            }
        }
        return nil
    }

    private static func phaseRank(_ phase: AITaskPhase) -> Int {
        switch phase {
        case .attention: return 0
        case .failed: return 1
        case .running: return 2
        case .waiting: return 3
        }
    }

    /// Antigravity's desktop app stays open. GPU and media helpers are chrome, not the agent.
    private static func isAntigravityApp(command: String, executablePath: String) -> Bool {
        isDesktopBundle(command: command, executablePath: executablePath, marker: "antigravity.app/")
    }

    /// A desktop agent stays open. GPU and media helpers are chrome, not the agent.
    private static func isDesktopBundle(command: String, executablePath: String, marker: String) -> Bool {
        let executable = executablePath.lowercased()
        let commandLower = command.lowercased()
        let bundleSource = executable.isEmpty ? commandLower : executable
        guard bundleSource.contains(marker) else { return false }
        let blob = commandLower + " " + executable
        if blob.contains("--type=gpu-process") || blob.contains("--type=utility") {
            return false
        }
        return true
    }

    private static func isSystemExecutable(_ path: String) -> Bool {
        systemPrefixes.contains { path.hasPrefix($0) }
    }

    private static func firstToken(_ command: String) -> String {
        command.split(whereSeparator: \.isWhitespace).first.map(String.init) ?? ""
    }

    private static func basename(_ token: String) -> String {
        var value = token.trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
        if let slash = value.lastIndex(of: "/") {
            value = String(value[value.index(after: slash)...])
        }
        return value.lowercased()
    }
}
