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
    /// Elapsed turn or process seconds. `nil` when start time is unavailable (rendered as "—").
    let elapsedSeconds: Int?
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

struct IndexedSession: Equatable, Sendable {
    var id: String
    var project: String?
    var startedAt: Date?
    /// Latest observed write/activity timestamp for this turn (e.g. last item, DB update, or rollout mtime).
    var lastActivityAt: Date? = nil
    var title: String? = nil
    var phase: AITaskPhase = .running
    var facts: TaskFacts = .empty
}

typealias AntigravitySession = IndexedSession

struct CodexThreadMetadata: Equatable, Sendable {
    var threadID: String
    var archived: Bool
    var project: String?
    var title: String?
    var updatedAt: Date?
    var rolloutPath: String?
    var facts: TaskFacts
}

struct ResidentMemory: Equatable, Sendable {
    var startedAt: Date
    var lastRunningAt: Date
}

enum TaskSession {
    static let runningCPUThreshold = 3.0
    static let residentGrace: TimeInterval = 12

    /// Maximum silence before an indexed turn is considered abandoned / crashed.
    static let runningInactivityLimit: TimeInterval = 45 * 60
    static let attentionInactivityLimit: TimeInterval = 2 * 60 * 60
    static let failedRetentionLimit: TimeInterval = 30 * 60
    /// Tolerance for clock / `ps etime` rounding when comparing activity against host process start.
    static let hostStartSlack: TimeInterval = 120
    /// Tolerance for minor forward clock skew; timestamps beyond this or before 2020 are invalid.
    static let maxFutureSkew: TimeInterval = 300
    static let minimumPlausibleEpoch: TimeInterval = 1_577_836_800 // 2020-01-01T00:00:00Z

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

    static func antigravityHostIsOpen(command: String) -> Bool {
        let lowered = command.lowercased()
        if isDesktopBundle(command: lowered, executablePath: "", marker: "antigravity.app/") {
            return true
        }
        if lowered.contains("antigravity-codex-daemon") {
            return true
        }
        let name = basename(firstToken(command))
        return (name == "agy" || name == "antigravity") && !lowered.contains(".app/")
    }

    static func workbuddyHostIsOpen(command: String) -> Bool {
        isDesktopBundle(command: command, executablePath: "", marker: "workbuddy.app/")
            || (basename(firstToken(command)) == "workbuddy" && !command.lowercased().contains(".app/"))
    }

    static func zcodeHostIsOpen(command: String) -> Bool {
        let lowered = command.lowercased()
        if isDesktopBundle(command: lowered, executablePath: "", marker: "zcode.app/") {
            return true
        }
        guard !lowered.contains(".app/") else { return false }
        let name = basename(firstToken(command))
        return name == "zcode" || name == "zcode-cli" || name.hasPrefix("zcode-host")
    }

    static func opencodeHostIsOpen(command: String) -> Bool {
        let lowered = command.lowercased()
        if isDesktopBundle(command: lowered, executablePath: "", marker: "opencode.app/") {
            return true
        }
        return basename(firstToken(command)) == "opencode" && !lowered.contains(".app/")
    }

    static func hermesHostIsOpen(command: String) -> Bool {
        let lowered = command.lowercased()
        if isDesktopBundle(command: lowered, executablePath: "", marker: "hermes.app/") {
            return true
        }
        guard !lowered.contains(".app/") else { return false }
        if basename(firstToken(command)) == "hermes" {
            return true
        }
        return lowered.contains("/.hermes/") && lowered.contains("hermes")
    }

    static func minimaxHostIsOpen(command: String) -> Bool {
        let lowered = command.lowercased()
        if isDesktopBundle(command: lowered, executablePath: "", marker: "minimax inside code.app/")
            || isDesktopBundle(command: lowered, executablePath: "", marker: "minimax.app/") {
            return true
        }
        let name = basename(firstToken(command))
        return (name == "minimax" || name == "mcode") && !lowered.contains(".app/")
    }

    /// Codex CLI, Codex.app, VS Code Codex app-server, or the Codex binary hosted inside ChatGPT.app.
    static func codexHostIsOpen(command: String) -> Bool {
        let lowered = command.lowercased()
        if lowered.contains("/codex.app/") { return true }
        if lowered.contains("chatgpt.app/"), lowered.contains("codex") { return true }
        guard !lowered.contains(".app/") else { return false }
        let name = basename(firstToken(command))
        if name == "codex" || name == "codex-cli" { return true }
        return lowered.contains("@openai/codex")
    }

    /// Returns the earliest start date among all live host processes matching `predicate`.
    static func earliestHostStart(
        in processes: [ListedProcess],
        now: Date,
        selfPID: Int32,
        matching predicate: (String) -> Bool
    ) -> Date? {
        var maxElapsed: Int?
        for process in processes where process.pid != selfPID && predicate(process.command) {
            if let current = maxElapsed {
                if process.elapsedSeconds > current {
                    maxElapsed = process.elapsedSeconds
                }
            } else {
                maxElapsed = process.elapsedSeconds
            }
        }
        guard let maxElapsed else { return nil }
        return now.addingTimeInterval(-Double(maxElapsed))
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

    /// Rejects stale, orphaned, or pre-restart rows left behind in local status databases.
    /// A long-running turn stays visible as long as its latest activity (item write, DB update,
    /// or rollout file modification) is within the inactivity window and not older than the
    /// earliest currently running host process.
    static func filterLiveSessions(
        _ sessions: [IndexedSession],
        now: Date,
        hostEarliestStartedAt: Date? = nil,
        enforceInactivityWindow: Bool = true
    ) -> [IndexedSession] {
        sessions.filter { session in
            let validStart = validTimestamp(session.startedAt, now: now)
            let validActivity = validTimestamp(session.lastActivityAt, now: now)
            let effectiveActivity: Date?
            switch (validStart, validActivity) {
            case let (start?, activity?):
                effectiveActivity = max(start, activity)
            case let (start?, nil):
                effectiveActivity = start
            case let (nil, activity?):
                effectiveActivity = activity
            case (nil, nil):
                effectiveActivity = nil
            }
            guard let effectiveActivity else { return false }

            if enforceInactivityWindow {
                let idleSeconds = max(0, now.timeIntervalSince(effectiveActivity))
                let limit: TimeInterval = switch session.phase {
                case .running, .waiting: runningInactivityLimit
                case .attention: attentionInactivityLimit
                case .failed: failedRetentionLimit
                }
                guard idleSeconds <= limit else { return false }
            }

            if let hostEarliestStartedAt {
                let floor = hostEarliestStartedAt.addingTimeInterval(-hostStartSlack)
                guard effectiveActivity >= floor else { return false }
            }
            return true
        }
    }

    static func validTimestamp(_ date: Date?, now: Date) -> Date? {
        guard let date else { return nil }
        let epoch = date.timeIntervalSince1970
        guard epoch >= minimumPlausibleEpoch,
              date <= now.addingTimeInterval(maxFutureSkew) else {
            return nil
        }
        return date
    }

    /// The desktop app is one process for every open conversation. When the session
    /// index is readable, each running conversation is its own task. `nil` keeps the
    /// process fallback.
    static func applyingAntigravitySessions(
        tasks: [AITask],
        sessions: [IndexedSession]?,
        now: Date,
        hostEarliestStartedAt: Date? = nil,
        showProject: Bool = true
    ) -> [AITask] {
        guard let sessions else { return tasks }
        let live = filterLiveSessions(sessions, now: now, hostEarliestStartedAt: hostEarliestStartedAt)
        let kept = tasks.filter { !($0.toolName == "AntiGravity" && $0.resident) }
        let extras = live.map { session in
            makeTask(
                toolName: "AntiGravity",
                pidKey: session.id,
                session: session,
                now: now,
                showProject: showProject
            )
        }
        return refineOrder(kept + extras)
    }

    /// Codex keeps one row per open turn. An open app with no turn is not a task.
    /// `nil` keeps the process fallback.
    static func applyingCodexSessions(
        tasks: [AITask],
        sessions: [IndexedSession]?,
        now: Date,
        hostEarliestStartedAt: Date? = nil,
        showProject: Bool = true
    ) -> [AITask] {
        guard let sessions else { return tasks }
        let live = filterLiveSessions(sessions, now: now, hostEarliestStartedAt: hostEarliestStartedAt)
        let kept = tasks.filter { $0.toolName != "Codex" }
        let extras = live.map { session in
            makeTask(
                toolName: "Codex",
                pidKey: "codex-" + session.id,
                session: session,
                now: now,
                showProject: showProject
            )
        }
        return refineOrder(kept + extras)
    }

    /// A session index replaces that tool's process rows. An empty index removes them
    /// only when `replaceWhenEmpty` is set; otherwise the process row stays.
    static func applyingToolSessions(
        tasks: [AITask],
        toolName: String,
        sessions: [IndexedSession]?,
        now: Date,
        replaceWhenEmpty: Bool,
        hostEarliestStartedAt: Date? = nil,
        enforceInactivityWindow: Bool = true,
        showProject: Bool = true
    ) -> [AITask] {
        guard let sessions else { return tasks }
        let live = filterLiveSessions(
            sessions,
            now: now,
            hostEarliestStartedAt: hostEarliestStartedAt,
            enforceInactivityWindow: enforceInactivityWindow
        )
        if live.isEmpty, !replaceWhenEmpty { return tasks }
        let kept = tasks.filter { $0.toolName != toolName }
        let extras = live.map { session in
            makeTask(
                toolName: toolName,
                pidKey: toolName + "-" + session.id,
                session: session,
                now: now,
                showProject: showProject
            )
        }
        return refineOrder(kept + extras)
    }

    private static func makeTask(
        toolName: String,
        pidKey: String,
        session: IndexedSession,
        now: Date,
        showProject: Bool
    ) -> AITask {
        let elapsed = validTimestamp(session.startedAt, now: now).map { max(0, Int(now.timeIntervalSince($0))) }
        return AITask(
            pid: syntheticPID(for: pidKey),
            toolName: toolName,
            elapsedSeconds: elapsed,
            phase: session.phase,
            project: showProject ? session.project : nil,
            title: session.title,
            facts: session.facts
        )
    }

    /// Parses live Codex turn rows returned by `thread_turns`.
    /// Supports both legacy 3-column (`thread_id`, `started_at`, `status`) and extended
    /// 4/5-column (`thread_id`, `started_at`, `status`, `last_item_at_ms`, `rollout_ordinal`) outputs.
    /// Each thread keeps only its newest turn by `(rollout_ordinal, started_at)`.
    static func parseCodexTurns(_ text: String) -> [IndexedSession] {
        let rows = text.split(whereSeparator: \.isNewline).map {
            $0.split(separator: "\u{1f}", omittingEmptySubsequences: false).map(String.init)
        }
        return parseCodexTurnRows(rows)
    }

    static func parseCodexTurnRows(_ rows: [[String]]) -> [IndexedSession] {
        struct Row {
            var startedAt: Date?
            var lastItemAt: Date?
            var status: String
            var ordinal: Int64?
            var stamp: TimeInterval
        }
        var latest: [String: Row] = [:]
        for fields in rows {
            guard fields.count >= 3 else { continue }
            let id = fields[0].trimmingCharacters(in: .whitespacesAndNewlines)
            let status = fields[2].trimmingCharacters(in: .whitespacesAndNewlines)
            guard isTrackID(id), !status.isEmpty else { continue }
            let startedAt = parseUnixTimestamp(fields[1])
            let lastItemAt = fields.count >= 4 ? parseUnixTimestamp(fields[3]) : nil
            let ordinal = fields.count >= 5 ? Int64(fields[4].trimmingCharacters(in: .whitespacesAndNewlines)) : nil
            let stamp = startedAt?.timeIntervalSince1970 ?? -1
            if let existing = latest[id] {
                if let existingOrd = existing.ordinal, let newOrd = ordinal {
                    if existingOrd > newOrd { continue }
                    if existingOrd == newOrd, existing.stamp >= stamp { continue }
                } else if existing.stamp >= stamp {
                    continue
                }
            }
            latest[id] = Row(startedAt: startedAt, lastItemAt: lastItemAt, status: status, ordinal: ordinal, stamp: stamp)
        }
        return latest.compactMap { id, row in
            guard row.status == "inProgress" else { return nil }
            let activity = maxDate(row.startedAt, row.lastItemAt)
            return IndexedSession(id: id, project: nil, startedAt: row.startedAt, lastActivityAt: activity)
        }.sorted { $0.id < $1.id }
    }

    static func assignCodexProjects(
        _ sessions: [IndexedSession],
        projects: [String: String],
        titles: [String: String] = [:],
        facts: [String: TaskFacts] = [:]
    ) -> [IndexedSession] {
        sessions.map { session in
            IndexedSession(
                id: session.id,
                project: projects[session.id] ?? session.project,
                startedAt: session.startedAt,
                lastActivityAt: session.lastActivityAt,
                title: titles[session.id] ?? session.title,
                phase: session.phase,
                facts: facts[session.id] ?? session.facts
            )
        }
    }

    /// Merges `state_*.sqlite` thread metadata into candidate Codex turns.
    /// Drops archived threads and — when `stateIndexAvailable` is true — also drops orphaned turns
    /// whose thread no longer exists in `state_*.sqlite`.
    static func mergeCodexMetadata(
        _ sessions: [IndexedSession],
        byThreadID: [String: CodexThreadMetadata],
        stateIndexAvailable: Bool,
        rolloutMtimes: [String: Date] = [:]
    ) -> [IndexedSession] {
        sessions.compactMap { session in
            guard let meta = byThreadID[session.id] else {
                return stateIndexAvailable ? nil : session
            }
            guard !meta.archived else { return nil }
            let mtime = meta.rolloutPath.flatMap { rolloutMtimes[$0] }
            let activity = maxDate(maxDate(session.lastActivityAt, session.startedAt), maxDate(meta.updatedAt, mtime))
            return IndexedSession(
                id: session.id,
                project: meta.project ?? session.project,
                startedAt: session.startedAt,
                lastActivityAt: activity,
                title: meta.title ?? session.title,
                phase: session.phase,
                facts: meta.facts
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
    /// current tool, open todos, steps, nested flag, agent name, and optional last activity time (col 16).
    static func parseIndexedSessions(_ text: String, home: String) -> [IndexedSession] {
        let rows = text.split(whereSeparator: \.isNewline).map {
            $0.split(separator: "\u{1f}", omittingEmptySubsequences: false).map(String.init)
        }
        return parseIndexedSessionRows(rows, home: home)
    }

    static func parseIndexedSessionRows(_ rows: [[String]], home: String) -> [IndexedSession] {
        var sessions: [IndexedSession] = []
        var seen = Set<String>()
        for fields in rows {
            guard fields.count >= 5 else { continue }
            let id = fields[0].trimmingCharacters(in: .whitespacesAndNewlines)
            let token = fields[4].trimmingCharacters(in: .whitespacesAndNewlines)
            guard isSessionKey(id), seen.insert(id).inserted, token == "running" || token == "attention" || token == "failed" else { continue }
            let startedAt = parseFlexibleTimestamp(fields[3])
            let lastActivityRaw = fields.count >= 17 ? parseFlexibleTimestamp(fields[16]) : nil
            let lastActivity = maxDate(startedAt, lastActivityRaw)
            let phase: AITaskPhase = switch token {
            case "attention": .attention
            case "failed": .failed
            default: .running
            }
            sessions.append(IndexedSession(
                id: id,
                project: projectBasename(cwd: fields[2], home: home),
                startedAt: startedAt,
                lastActivityAt: lastActivity,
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

    static func parseAntigravitySessions(_ text: String, home: String) -> [IndexedSession] {
        let rows = text.split(whereSeparator: \.isNewline).map {
            $0.split(separator: "\u{1f}", omittingEmptySubsequences: false).map(String.init)
        }
        return parseAntigravitySessionRows(rows, home: home)
    }

    static func parseAntigravitySessionRows(_ rows: [[String]], home: String) -> [IndexedSession] {
        var sessions: [IndexedSession] = []
        var seen = Set<String>()
        for fields in rows {
            guard fields.count >= 3 else { continue }
            let id = fields[0].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard isConversationID(id), seen.insert(id).inserted else { continue }
            let project = projectName(fromWorkspaceURIs: fields[1], home: home)
            let startedAt = parseFlexibleTimestamp(fields[2])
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
            let modifiedAt = fields.count >= 8 ? parseFlexibleTimestamp(fields[7]) : nil
            let lastActivity = maxDate(startedAt, modifiedAt)
            sessions.append(IndexedSession(
                id: id,
                project: project,
                startedAt: startedAt,
                lastActivityAt: lastActivity,
                title: title,
                facts: facts
            ))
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
            let lhsElapsed = lhs.elapsedSeconds ?? -1
            let rhsElapsed = rhs.elapsedSeconds ?? -1
            if lhsElapsed != rhsElapsed { return lhsElapsed > rhsElapsed }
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

    static func formatElapsed(_ seconds: Int?) -> String {
        guard let seconds, seconds >= 0 else { return "—" }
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

    static func parseFlexibleTimestamp(_ raw: String) -> Date? {
        parseUnixTimestamp(raw) ?? parseTimestamp(raw)
    }

    static func parseUnixTimestamp(_ raw: String) -> Date? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let value = Double(trimmed), value > 0 else { return nil }
        let seconds = value > 10_000_000_000 ? value / 1000 : value
        return Date(timeIntervalSince1970: seconds)
    }

    static func maxDate(_ lhs: Date?, _ rhs: Date?) -> Date? {
        switch (lhs, rhs) {
        case let (a?, b?): max(a, b)
        case let (a?, nil): a
        case let (nil, b?): b
        case (nil, nil): nil
        }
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
