import Foundation

enum AITaskPhase: String, Equatable, Sendable {
    case running
    case waiting
}

struct AITask: Equatable, Sendable, Identifiable {
    let pid: Int32
    let toolName: String
    let elapsedSeconds: Int
    let phase: AITaskPhase
    let project: String?
    /// Stays alive between turns. Shown only while busy, measured from the busy streak.
    var resident: Bool = false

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

    static func mightMatch(command: String) -> Bool {
        let lowered = command.lowercased()
        if isAntigravityApp(command: lowered, executablePath: "") || lowered.contains("antigravity-codex-daemon") {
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
                    resident: true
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
                    resident: true
                ))
            }
        }
        memory = next
        return refineOrder(refined)
    }

    private static func refineOrder(_ tasks: [AITask]) -> [AITask] {
        tasks.sorted { lhs, rhs in
            if lhs.phase != rhs.phase { return lhs.phase == .running }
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

    /// Antigravity's desktop app stays open. GPU and media helpers are chrome, not the agent.
    private static func isAntigravityApp(command: String, executablePath: String) -> Bool {
        let executable = executablePath.lowercased()
        let commandLower = command.lowercased()
        let bundleSource = executable.isEmpty ? commandLower : executable
        guard bundleSource.contains("antigravity.app/") else { return false }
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
