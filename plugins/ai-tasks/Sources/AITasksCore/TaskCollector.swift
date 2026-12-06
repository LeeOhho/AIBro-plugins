import Darwin
import Foundation

@_silgen_name("proc_pidpath")
private func proc_pidpath(_ pid: Int32, _ buffer: UnsafeMutablePointer<CChar>, _ bufferSize: UInt32) -> Int32

protocol AgentProcessCollecting: AnyObject, Sendable {
    func collect(showProject: Bool) -> AITaskSnapshot?
}

/// Reads the process table only. Executable paths come from `proc_pidpath`.
/// The working directory name comes from `lsof` and is reduced to its last component.
/// Commands, full paths, prompts, and project files are never retained.
final class AgentProcessCollector: AgentProcessCollecting, @unchecked Sendable {
    private let homePath: String
    private let selfPID: Int32

    init(homePath: String = NSHomeDirectory(), selfPID: Int32 = ProcessInfo.processInfo.processIdentifier) {
        self.homePath = homePath
        self.selfPID = selfPID
    }

    func collect(showProject: Bool) -> AITaskSnapshot? {
        guard let listing = BoundedProcessProbe.runText(
            executable: "/bin/ps",
            arguments: ["-axo", "pid=,ppid=,etime=,state=,pcpu=,command="]
        ) else {
            return nil
        }
        let processes = TaskSession.parseProcessList(listing)
        let candidates = processes.filter { $0.pid != selfPID && TaskSession.mightMatch(command: $0.command) }
        var executablePaths: [Int32: String] = [:]
        for process in candidates {
            if let path = Self.executablePath(pid: process.pid) {
                executablePaths[process.pid] = path
            }
        }
        let tasks = TaskSession.assemble(
            processes: processes,
            executablePaths: executablePaths,
            projectNames: [:],
            showProject: false,
            selfPID: selfPID
        )
        let projects = showProject ? projectNames(for: tasks.map(\.pid)) : [:]
        let named = tasks.map { task in
            AITask(
                pid: task.pid,
                toolName: task.toolName,
                elapsedSeconds: task.elapsedSeconds,
                phase: task.phase,
                project: projects[task.pid],
                resident: task.resident
            )
        }
        let desktopOpen = processes.contains { process in
            process.pid != selfPID && TaskSession.antigravityDesktopIsOpen(command: process.command)
        }
        let sessions = desktopOpen ? AntigravitySessionStore.load(home: homePath) : nil
        let now = Date()
        let merged = TaskSession.applyingAntigravitySessions(tasks: named, sessions: sessions, now: now)
        let codexOpen = processes.contains { process in
            process.pid != selfPID && TaskSession.codexHostIsOpen(command: process.command)
        }
        let codexSessions = codexOpen ? CodexSessionStore.load(home: homePath) : nil
        let withCodex = TaskSession.applyingCodexSessions(tasks: merged, sessions: codexSessions, now: now)
        return AITaskSnapshot(collectedAt: .now, tasks: withCodex)
    }

    private func projectNames(for pids: [Int32]) -> [Int32: String] {
        guard !pids.isEmpty else { return [:] }
        var names: [Int32: String] = [:]
        let chunks = stride(from: 0, to: pids.count, by: 16).map { start in
            Array(pids[start..<min(start + 16, pids.count)])
        }
        for chunk in chunks {
            let argument = chunk.map(String.init).joined(separator: ",")
            guard let text = BoundedProcessProbe.runText(
                executable: "/usr/sbin/lsof",
                arguments: ["-n", "-P", "-a", "-p", argument, "-d", "cwd", "-Fn"]
            ) else {
                continue
            }
            for (pid, path) in TaskSession.parseLsofCwd(text) {
                if let base = TaskSession.projectBasename(cwd: path, home: homePath) {
                    names[pid] = base
                }
            }
        }
        return names
    }

    private static func executablePath(pid: Int32) -> String? {
        var buffer = [CChar](repeating: 0, count: 1024)
        let length = buffer.withUnsafeMutableBufferPointer { pointer -> Int32 in
            guard let base = pointer.baseAddress else { return 0 }
            return proc_pidpath(pid, base, UInt32(pointer.count))
        }
        guard length > 0 else { return nil }
        let bytes = buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        return String(decoding: bytes, as: UTF8.self)
    }
}

enum AntigravitySessionStore {
    /// Reads only the running flag, conversation id, workspace URI, and turn start.
    /// Titles, previews, and message bodies stay in the database.
    static func load(home: String) -> [AntigravitySession]? {
        let database = URL(fileURLWithPath: home, isDirectory: true)
            .appendingPathComponent(".gemini/antigravity/conversation_summaries.db", isDirectory: false)
            .path
        guard FileManager.default.fileExists(atPath: database) else { return nil }
        guard let text = BoundedProcessProbe.runText(
            executable: "/usr/bin/sqlite3",
            arguments: [
                "-readonly",
                "-batch",
                "-noheader",
                "-separator",
                "\u{1f}",
                database,
                """
                SELECT conversation_id, ifnull(workspace_uris, ''), ifnull(last_user_input_time, '')
                FROM conversation_summaries
                WHERE status = 'CASCADE_RUN_STATUS_RUNNING' AND ifnull(killed, 0) = 0
                """,
            ]
        ) else {
            return nil
        }
        return TaskSession.parseAntigravitySessions(text, home: home)
    }
}

enum CodexSessionStore {
    /// Reads open-turn status, start time, and the working directory name.
    /// Titles, prompts, and turn items stay in the database.
    static func load(home: String) -> [AntigravitySession]? {
        let directory = URL(fileURLWithPath: home, isDirectory: true)
            .appendingPathComponent(".codex", isDirectory: true)
            .path
        guard let history = latestSQLite(in: directory, prefix: "thread_history_") else { return nil }
        guard let turns = BoundedProcessProbe.runText(
            executable: "/usr/bin/sqlite3",
            arguments: [
                "-readonly", "-batch", "-noheader", "-separator", "\u{1f}",
                history,
                "SELECT thread_id, ifnull(started_at, '') FROM thread_turns WHERE status = 'inProgress'",
            ]
        ) else {
            return nil
        }
        let sessions = TaskSession.parseCodexTurns(turns)
        guard !sessions.isEmpty,
              let state = latestSQLite(in: directory, prefix: "state_"),
              let identifiers = sqlList(sessions.map(\.id)),
              let projects = BoundedProcessProbe.runText(
                executable: "/usr/bin/sqlite3",
                arguments: [
                    "-readonly", "-batch", "-noheader", "-separator", "\u{1f}",
                    state,
                    "SELECT id, ifnull(cwd, '') FROM threads WHERE ifnull(archived, 0) = 0 AND id IN (\(identifiers))",
                ]
              ) else {
            return sessions
        }
        return TaskSession.assignCodexProjects(sessions, projects: TaskSession.parseCodexProjects(projects, home: home))
    }

    private static func latestSQLite(in directory: String, prefix: String) -> String? {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory) else { return nil }
        let ranked: [(Int, String)] = names.compactMap { name in
            guard name.hasPrefix(prefix), name.hasSuffix(".sqlite") else { return nil }
            let middle = name.dropFirst(prefix.count).dropLast(".sqlite".count)
            guard let number = Int(middle) else { return nil }
            return (number, name)
        }
        guard let best = ranked.max(by: { $0.0 < $1.0 }) else { return nil }
        return URL(fileURLWithPath: directory, isDirectory: true).appendingPathComponent(best.1).path
    }

    private static func sqlList(_ identifiers: [String]) -> String? {
        let quoted = identifiers.map { "'" + $0 + "'" }
        guard !quoted.isEmpty else { return nil }
        return quoted.joined(separator: ",")
    }
}

enum BoundedProcessProbe {
    private static let maxOutputBytes = 2 * 1_024 * 1_024

    static func runText(executable: String, arguments: [String], timeoutSeconds: Double = 2.0) -> String? {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        var environment: [String: String] = [:]
        for (key, value) in ProcessInfo.processInfo.environment where key != "LC_ALL" && key != "LANG" && !key.hasPrefix("LC_") {
            environment[key] = value
        }
        environment["LC_ALL"] = "C"
        process.environment = environment

        do {
            try process.run()
        } catch {
            return nil
        }

        let lock = NSLock()
        var timedOut = false
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        timer.schedule(deadline: .now() + max(0.2, timeoutSeconds))
        timer.setEventHandler {
            lock.withLock { timedOut = true }
            if process.isRunning {
                process.terminate()
                let pid = process.processIdentifier
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.25) {
                    if process.isRunning {
                        _ = Darwin.kill(pid, SIGKILL)
                    }
                }
            }
        }
        timer.resume()

        let handle = pipe.fileHandleForReading
        var buffer = Data()
        while true {
            let chunk = handle.availableData
            if chunk.isEmpty { break }
            if buffer.count < maxOutputBytes {
                buffer.append(chunk.prefix(maxOutputBytes - buffer.count))
            }
        }
        process.waitUntilExit()
        timer.cancel()
        let didTimeout = lock.withLock { timedOut }
        guard !didTimeout, process.terminationStatus == 0 else { return nil }
        return String(decoding: buffer, as: UTF8.self)
    }
}
