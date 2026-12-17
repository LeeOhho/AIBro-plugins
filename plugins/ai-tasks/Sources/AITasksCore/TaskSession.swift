import Foundation

enum AITaskPhase: String, Equatable, Sendable {
    case running
    case waiting
    /// The turn is blocked on a person: an approval, question, or paused workflow.
    case attention
    /// The current turn failed recently and the session is still relevant.
    case failed
    /// The turn just finished; kept in memory briefly (10s) for green-check confirmation only.
    case done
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
    /// True when backed by a verified status database/lease rather than raw process heuristics.
    var indexed: Bool = false

    var id: String { "pid-\(pid)" }
}

struct AITaskSnapshot: Equatable, Sendable {
    var collectedAt: Date
    var tasks: [AITask]
    /// True when at least one known AI desktop/CLI host process is running on this machine.
    var hasOpenAIHosts: Bool = false
    /// In-memory count of observed changes per sample, scoped to this live session.
    var activity: [String: [Double]] = [:]
    var stages: [String: [Stage]] = [:]

    // Only a closed vocabulary is kept. Never retain command lines, task
    // contents, paths, project names or unknown child process names here.
    enum Stage: Equatable, Sendable {
        case phase(AITaskPhase)
        case tool(String)

        init(_ task: AITask) {
            if task.phase == .running, let name = task.facts.currentTool,
               ["Shell", "Edit", "Thinking", "Writing", "Web", "Compacting",
                "Subagent", "Image", "Sleep", "Read", "test", "pytest", "xctest"].contains(name) {
                self = .tool(name)
            } else { self = .phase(task.phase) }
        }
    }

    mutating func observe(after previous: Self) {
        let earlier = Dictionary(previous.tasks.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        activity.removeAll(keepingCapacity: true)
        stages.removeAll(keepingCapacity: true)
        for task in tasks.prefix(128) {
            let stage = Stage(task)
            stages[task.id] = [stage]
            guard let old = earlier[task.id], old.toolName == task.toolName, old.title == task.title,
                  (old.elapsedSeconds ?? 0) <= (task.elapsedSeconds ?? Int.max) else { continue }
            var samples = previous.activity[task.id] ?? []
            let steps = max(0, (task.facts.stepCount ?? 0) - (old.facts.stepCount ?? 0))
            let changes = [old.phase != task.phase, old.facts.currentTool != task.facts.currentTool,
                           old.facts.fileCount != task.facts.fileCount, old.facts.openTodos != task.facts.openTodos]
            let sample = Double(steps) + Double(changes.filter { $0 }.count)
            samples.append(sample)
            activity[task.id] = Array(samples.suffix(66))
            var recent = previous.stages[task.id] ?? [Stage(old)]
            if recent.last != stage { recent.append(stage) }
            stages[task.id] = Array(recent.suffix(4))
        }
    }

    static let empty = AITaskSnapshot(collectedAt: .distantPast, tasks: [], hasOpenAIHosts: false)
}

struct ListedProcess: Equatable, Sendable {
    let pid: Int32
    let ppid: Int32
    let elapsedSeconds: Int
    let state: String
    let cpuPercent: Double
    let command: String
    /// Short name of an active non-daemon working child tool (e.g. `swift`, `pytest`, `git`).
    var activeChildTool: String? = nil
    /// True when kernel `rusage` (logical writes / wakeups / child CPU) or session stat shows active I/O.
    var hasLiveIOActivity: Bool = false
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

struct ProgressRecord: Equatable, Sendable {
    var stepCount: Int?
    var currentTool: String?
    var fileCount: Int?
    var additions: Int?
    var deletions: Int?
    var lastObservedChangeAt: Date
}

struct CompletedConfirmation: Equatable, Sendable {
    var task: AITask
    var completedAt: Date
}

struct TaskLifecycleState: Equatable, Sendable {
    var residentMemory: [Int32: ResidentMemory] = [:]
    var progressMemory: [String: ProgressRecord] = [:]
    var previousRunning: [String: AITask] = [:]
    var recentlyDone: [String: CompletedConfirmation] = [:]
}

enum TaskSession {
    static let runningCPUThreshold = 3.0
    static let residentGrace: TimeInterval = 20

    /// Maximum silence before an indexed turn is considered abandoned / crashed.
    static let runningInactivityLimit: TimeInterval = 45 * 60
    static let attentionInactivityLimit: TimeInterval = 2 * 60 * 60
    static let failedRetentionLimit: TimeInterval = 15 * 60
    /// In-memory green-check confirmation window after a running turn completes (never persisted).
    static let doneConfirmationWindow: TimeInterval = 10
    /// Minimum observed duration (for non-indexed process tasks) before showing a `done` confirmation.
    static let minimumProcessSecondsForDoneConfirmation = 3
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

    private static let shellNames: Set<String> = [
        "sh", "bash", "zsh", "fish", "dash", "csh", "tcsh", "ksh", "login",
    ]

    private static let ignoredChildSubstrings: [String] = [
        "mcp", "language-server", "language_server", "lsp", "crashpad",
        "daemon", "relay", "sidecar", "extension-host", "host-local",
        "code-mode-host", "caffeinate", "ssh-agent", "gpg-agent",
        "fseventsd", "watchman", "playwright", "chromedriver", "helper",
    ]

    /// Command-line flags/subcommands indicating a one-shot non-interactive CLI run
    /// that exits upon completion (should remain visible until exit even during silent LLM pauses).
    private static let oneShotTokens: Set<String> = [
        "exec", "-p", "--print", "--prompt", "--message", "-m",
        "--non-interactive", "--batch", "--headless",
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

    /// Returns true if a CLI command line is an explicit one-shot run (exits after finishing)
    /// rather than a persistent interactive REPL.
    static func isOneShotCLICommand(_ command: String) -> Bool {
        let tokens = command.split(whereSeparator: \.isWhitespace).dropFirst()
        for raw in tokens {
            let token = String(raw).lowercased()
            if oneShotTokens.contains(token) { return true }
            if token.hasPrefix("--prompt=") || token.hasPrefix("--message=") { return true }
        }
        return false
    }

    /// Evaluates whether a non-agent child process represents active tool work spawned by an AI agent.
    /// Filters out idle interactive shells and persistent MCP/LSP/crashpad/helper daemons.
    static func workingChildToolName(
        command: String,
        elapsedSeconds: Int,
        state: String,
        cpuPercent: Double,
        hasLiveIOActivity: Bool
    ) -> String? {
        let lowered = command.lowercased()
        if lowered.contains(".app/") { return nil }
        for ignored in ignoredChildSubstrings where lowered.contains(ignored) {
            return nil
        }
        let tool = basename(firstToken(command))
        guard !tool.isEmpty, tool.count <= 32 else { return nil }

        let activelyWorking = state.uppercased().hasPrefix("R")
            || cpuPercent >= 1.0
            || hasLiveIOActivity

        if shellNames.contains(tool) {
            return activelyWorking ? tool : nil
        }
        if activelyWorking || elapsedSeconds <= 1800 {
            return tool
        }
        return nil
    }

    /// Maps raw Codex `thread_items.item_type` tokens into short canonical tool/step labels.
    static func normalizeCodexItemType(_ raw: String) -> String? {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines) {
        case "commandExecution": return "Shell"
        case "fileChange": return "Edit"
        case "mcpToolCall": return "MCP"
        case "webSearch": return "Web"
        case "reasoning": return "Thinking"
        case "agentMessage": return "Writing"
        case "contextCompaction": return "Compacting"
        case "subAgentActivity", "collabAgentToolCall": return "Subagent"
        case "imageGeneration", "imageView": return "Image"
        case "sleep": return "Sleep"
        default: return nil
        }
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
        let isResidentCLI = !isOneShotCLICommand(command)
        let executableBase = basename(executable)
        if let name = strictNames[executableBase] {
            return AgentIdentity(name: name, resident: name == "Cursor Agent" || isResidentCLI)
        }
        let argv0 = basename(firstToken(command))
        if let name = strictNames[argv0] {
            return AgentIdentity(name: name, resident: name == "Cursor Agent" || isResidentCLI)
        }
        if let marker = markers.first(where: { blob.contains($0.0) }) {
            return AgentIdentity(name: marker.1, resident: marker.1 == "Cursor Agent" || isResidentCLI)
        }
        guard executable.contains("/"), !isSystemExecutable(executable), let name = shortNames[executableBase] else {
            return nil
        }
        return AgentIdentity(name: name, resident: isResidentCLI)
    }

    static func phase(
        state: String,
        cpuPercent: Double,
        activeChildTool: String? = nil,
        hasLiveIOActivity: Bool = false
    ) -> AITaskPhase {
        if state.uppercased().hasPrefix("R")
            || cpuPercent >= runningCPUThreshold
            || activeChildTool != nil
            || hasLiveIOActivity {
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
        var identities: [Int32: AgentIdentity] = [:]
        for process in processes where process.pid != selfPID && mightMatch(command: process.command) {
            identities[process.pid] = identify(command: process.command, executablePath: executablePaths[process.pid] ?? "")
        }
        return assemble(processes: processes, identities: identities, projectNames: projectNames,
                        showProject: showProject, selfPID: selfPID)
    }

    static func assemble(
        processes: [ListedProcess],
        identities: [Int32: AgentIdentity],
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
            guard let identity = identities[process.pid] else { continue }
            matched.append((process, identity))
            matchedPIDs.insert(process.pid)
            ownPhase[process.pid] = phase(
                state: process.state,
                cpuPercent: process.cpuPercent,
                activeChildTool: process.activeChildTool,
                hasLiveIOActivity: process.hasLiveIOActivity
            )
        }
        var runningRoots = Set<Int32>()
        var collapsed = Set<Int32>()
        var childToolForRoot: [Int32: String] = [:]
        for (process, _) in matched {
            let root = rootPID(process.pid, parents: parentOf, matched: matchedPIDs)
            if root != process.pid { collapsed.insert(process.pid) }
            if ownPhase[process.pid] == .running {
                runningRoots.insert(root)
            }
            if let tool = process.activeChildTool, childToolForRoot[root] == nil {
                childToolForRoot[root] = tool
            }
        }

        let tasks = matched.compactMap { process, identity -> AITask? in
            if collapsed.contains(process.pid) {
                return nil
            }
            let project = showProject ? projectNames[process.pid] : nil
            let resolvedPhase: AITaskPhase = runningRoots.contains(process.pid) ? .running : (ownPhase[process.pid] ?? .waiting)
            var facts = TaskFacts.empty
            facts.currentTool = childToolForRoot[process.pid]
            return AITask(
                pid: process.pid,
                toolName: identity.name,
                elapsedSeconds: process.elapsedSeconds,
                phase: resolvedPhase,
                project: project,
                resident: identity.resident,
                facts: facts,
                indexed: false
            )
        }
        return refineOrder(tasks)
    }

    /// Rejects stale, orphaned, or pre-restart rows left behind in local status databases.
    /// A long-running turn stays visible as long as its latest activity (item write, DB update,
    /// rollout file modification, or observed progress delta) is within the inactivity window
    /// and not older than the earliest currently running host process.
    static func filterLiveSessions(
        _ sessions: [IndexedSession],
        now: Date,
        hostEarliestStartedAt: Date? = nil,
        enforceInactivityWindow: Bool = true,
        observedProgress: [String: Date] = [:]
    ) -> [IndexedSession] {
        sessions.filter { session in
            let validStart = validTimestamp(session.startedAt, now: now)
            let validActivity = validTimestamp(session.lastActivityAt, now: now)
            let validObserved = validTimestamp(observedProgress[session.id], now: now)
            let effectiveActivity = maxDate(maxDate(validStart, validActivity), validObserved)
            guard let effectiveActivity else { return false }

            if enforceInactivityWindow {
                let idleSeconds = max(0, now.timeIntervalSince(effectiveActivity))
                let limit: TimeInterval = switch session.phase {
                case .running, .waiting: runningInactivityLimit
                case .attention: attentionInactivityLimit
                case .failed: failedRetentionLimit
                case .done: doneConfirmationWindow
                }
                guard idleSeconds <= limit else { return false }
            }

            if let hostEarliestStartedAt, session.phase != .failed {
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
        showProject: Bool = true,
        observedProgress: [String: Date] = [:]
    ) -> [AITask] {
        guard let sessions else { return tasks }
        let live = filterLiveSessions(
            sessions,
            now: now,
            hostEarliestStartedAt: hostEarliestStartedAt,
            observedProgress: observedProgress
        )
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
        showProject: Bool = true,
        observedProgress: [String: Date] = [:]
    ) -> [AITask] {
        guard let sessions else { return tasks }
        let live = filterLiveSessions(
            sessions,
            now: now,
            hostEarliestStartedAt: hostEarliestStartedAt,
            observedProgress: observedProgress
        )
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

    /// A session index replaces that tool's process rows.
    /// - When `replaceWhenEmpty` is true, an empty index clears all process rows of `toolName`.
    /// - When `replaceResidentWhenEmpty` is true, an empty index clears resident desktop shell rows
    ///   (preventing Electron UI repaint CPU spikes from creating ghost tasks) while keeping non-resident one-shot CLIs.
    static func applyingToolSessions(
        tasks: [AITask],
        toolName: String,
        sessions: [IndexedSession]?,
        now: Date,
        replaceWhenEmpty: Bool,
        replaceResidentWhenEmpty: Bool = false,
        hostEarliestStartedAt: Date? = nil,
        enforceInactivityWindow: Bool = true,
        showProject: Bool = true,
        observedProgress: [String: Date] = [:]
    ) -> [AITask] {
        guard let sessions else { return tasks }
        let live = filterLiveSessions(
            sessions,
            now: now,
            hostEarliestStartedAt: hostEarliestStartedAt,
            enforceInactivityWindow: enforceInactivityWindow,
            observedProgress: observedProgress
        )
        if live.isEmpty {
            if replaceWhenEmpty {
                return refineOrder(tasks.filter { $0.toolName != toolName })
            }
            if replaceResidentWhenEmpty {
                return refineOrder(tasks.filter { !($0.toolName == toolName && $0.resident) })
            }
            return tasks
        }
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
            facts: session.facts,
            indexed: true
        )
    }

    /// Parses live or recently failed Codex turn rows returned by `thread_turns`.
    /// Supports 3-column (`thread_id`, `started_at`, `status`), 4/5-column (+ `last_item_at_ms`, `rollout_ordinal`),
    /// and 6/7-column (+ `latest_item_type`, `completed_at`).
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
            var completedAt: Date?
            var status: String
            var ordinal: Int64?
            var itemType: String?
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
            let itemType = fields.count >= 6 ? normalizeCodexItemType(fields[5]) : nil
            let completedAt = fields.count >= 7 ? parseUnixTimestamp(fields[6]) : nil
            let stamp = startedAt?.timeIntervalSince1970 ?? -1
            if let existing = latest[id] {
                if let existingOrd = existing.ordinal, let newOrd = ordinal {
                    if existingOrd > newOrd { continue }
                    if existingOrd == newOrd, existing.stamp >= stamp { continue }
                } else if existing.stamp >= stamp {
                    continue
                }
            }
            latest[id] = Row(
                startedAt: startedAt,
                lastItemAt: lastItemAt,
                completedAt: completedAt,
                status: status,
                ordinal: ordinal,
                itemType: itemType,
                stamp: stamp
            )
        }
        return latest.compactMap { id, row in
            let phase: AITaskPhase
            let activity: Date?
            switch row.status {
            case "inProgress":
                phase = .running
                activity = maxDate(row.startedAt, row.lastItemAt)
            case "failed":
                phase = .failed
                activity = maxDate(row.completedAt, maxDate(row.lastItemAt, row.startedAt))
            default:
                return nil
            }
            var facts = TaskFacts.empty
            if phase == .running {
                facts.currentTool = row.itemType
            }
            return IndexedSession(
                id: id,
                project: nil,
                startedAt: row.startedAt,
                lastActivityAt: activity,
                phase: phase,
                facts: facts
            )
        }.sorted { $0.id < $1.id }
    }

    static func assignCodexProjects(
        _ sessions: [IndexedSession],
        projects: [String: String],
        titles: [String: String] = [:],
        facts: [String: TaskFacts] = [:]
    ) -> [IndexedSession] {
        sessions.map { session in
            var mergedFacts = facts[session.id] ?? session.facts
            if mergedFacts.currentTool == nil {
                mergedFacts.currentTool = session.facts.currentTool
            }
            return IndexedSession(
                id: session.id,
                project: projects[session.id] ?? session.project,
                startedAt: session.startedAt,
                lastActivityAt: session.lastActivityAt,
                title: titles[session.id] ?? session.title,
                phase: session.phase,
                facts: mergedFacts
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
        rolloutMtimes: [String: Date] = [:],
        activeLockIDs: Set<String> = [],
        now: Date = .now
    ) -> [IndexedSession] {
        sessions.compactMap { session in
            guard let meta = byThreadID[session.id] else {
                return stateIndexAvailable ? nil : session
            }
            guard !meta.archived else { return nil }
            let mtime = meta.rolloutPath.flatMap { rolloutMtimes[$0] }
            var activity = maxDate(maxDate(session.lastActivityAt, session.startedAt), maxDate(meta.updatedAt, mtime))
            if session.phase == .running, activeLockIDs.contains(session.id) {
                activity = maxDate(activity, now)
            }
            var mergedFacts = meta.facts
            if mergedFacts.currentTool == nil {
                mergedFacts.currentTool = session.facts.currentTool
            }
            return IndexedSession(
                id: session.id,
                project: meta.project ?? session.project,
                startedAt: session.startedAt,
                lastActivityAt: activity,
                title: meta.title ?? session.title,
                phase: session.phase,
                facts: mergedFacts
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
            let statusToken = fields.count >= 9 ? fields[8].trimmingCharacters(in: .whitespacesAndNewlines).uppercased() : ""
            let phase: AITaskPhase = (statusToken.contains("WAITING") || statusToken.contains("APPROVAL")) ? .attention : .running
            let lastActivity = maxDate(startedAt, modifiedAt)
            sessions.append(IndexedSession(
                id: id,
                project: project,
                startedAt: startedAt,
                lastActivityAt: lastActivity,
                title: title,
                phase: phase,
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

    /// Resident helpers and interactive CLI REPLs stay alive between turns. Count one only
    /// while it is actually busy, and measure that busy streak instead of process uptime.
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
                    facts: task.facts,
                    indexed: task.indexed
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
                    facts: task.facts,
                    indexed: task.indexed
                ))
            }
        }
        memory = next
        return refineOrder(refined)
    }

    /// Full lifecycle refinement:
    /// 1. Refines resident helpers & interactive CLI streaks (`residentGrace`).
    /// 2. Tracks per-task progress advances (`stepCount`, `currentTool`, file counts).
    /// 3. Emits a brief in-memory `done` green-check confirmation (`doneConfirmationWindow`, 10s)
    ///    when a verified or sustained running turn cleanly completes, then lets it disappear.
    static func refineLifecycle(
        tasks: [AITask],
        now: Date,
        state: inout TaskLifecycleState
    ) -> [AITask] {
        let active = refineResident(tasks: tasks, now: now, memory: &state.residentMemory)
        let activeIDs = Set(active.map(\.id))

        // Update observed progress memory for currently active tasks.
        var nextProgress: [String: ProgressRecord] = [:]
        for task in active {
            let current = ProgressRecord(
                stepCount: task.facts.stepCount,
                currentTool: task.facts.currentTool,
                fileCount: task.facts.fileCount,
                additions: task.facts.additions,
                deletions: task.facts.deletions,
                lastObservedChangeAt: now
            )
            if let prev = state.progressMemory[task.id],
               prev.stepCount == current.stepCount,
               prev.currentTool == current.currentTool,
               prev.fileCount == current.fileCount,
               prev.additions == current.additions,
               prev.deletions == current.deletions {
                nextProgress[task.id] = prev
            } else {
                nextProgress[task.id] = current
            }
        }
        state.progressMemory = nextProgress

        // Detect running turns that just finished cleanly (not replaced by attention/failed).
        for (id, prevTask) in state.previousRunning where !activeIDs.contains(id) {
            let qualified = prevTask.indexed
                || (prevTask.elapsedSeconds ?? 0) >= minimumProcessSecondsForDoneConfirmation
            guard qualified else { continue }
            let completedTask = AITask(
                pid: prevTask.pid,
                toolName: prevTask.toolName,
                elapsedSeconds: prevTask.elapsedSeconds,
                phase: .done,
                project: prevTask.project,
                resident: false,
                title: prevTask.title,
                facts: TaskFacts(
                    model: prevTask.facts.model,
                    effort: prevTask.facts.effort,
                    branch: prevTask.facts.branch,
                    fileCount: prevTask.facts.fileCount,
                    additions: prevTask.facts.additions,
                    deletions: prevTask.facts.deletions,
                    currentTool: nil,
                    openTodos: prevTask.facts.openTodos,
                    stepCount: prevTask.facts.stepCount,
                    nested: prevTask.facts.nested,
                    agentName: prevTask.facts.agentName
                ),
                indexed: prevTask.indexed
            )
            state.recentlyDone[id] = CompletedConfirmation(task: completedTask, completedAt: now)
        }

        // Prune expired or restarted `done` confirmations.
        state.recentlyDone = state.recentlyDone.filter { id, entry in
            !activeIDs.contains(id) && now.timeIntervalSince(entry.completedAt) < doneConfirmationWindow
        }

        // Record current running tasks for next tick's transition detection.
        var nextRunning: [String: AITask] = [:]
        for task in active where task.phase == .running {
            nextRunning[task.id] = task
        }
        state.previousRunning = nextRunning

        let doneTasks = state.recentlyDone.values.map(\.task)
        return refineOrder(active + doneTasks)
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

    /// Returns a trailing unit token when `formatElapsed` renders a single-unit value (e.g. `12m` -> `"m"`),
    /// enabling crisp v2.8 optical value/unit baseline splitting without touching compound strings like `1h 5m`.
    static func singleElapsedUnit(_ seconds: Int?) -> String? {
        guard let seconds, seconds >= 0 else { return nil }
        if seconds < 60 { return "s" }
        if seconds < 3_600 { return "m" }
        if seconds < 86_400 {
            return (seconds % 3_600) / 60 == 0 ? "h" : nil
        }
        return (seconds % 86_400) / 3_600 == 0 ? "d" : nil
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
        var seen: Set<Int32> = [pid]
        // Traverse the same intervening shells retained by the collector. An active child
        // must contribute its phase to the row that remains after collapsing the tree.
        for _ in 0..<8 {
            guard let parent = parents[current], parent > 1, seen.insert(parent).inserted else { break }
            if matched.contains(parent) { root = parent }
            current = parent
        }
        return root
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
        case .done: return 4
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
