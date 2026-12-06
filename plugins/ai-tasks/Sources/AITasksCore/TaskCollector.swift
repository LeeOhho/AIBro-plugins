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
        let indexed = applyIndexedSessions(tasks: withCodex, processes: processes, now: now)
        return AITaskSnapshot(collectedAt: .now, tasks: indexed)
    }

    /// Session indexes that store a short title and a live phase. A missing database
    /// keeps the process row. Prompts and message bodies are not selected.
    private func applyIndexedSessions(tasks: [AITask], processes: [ListedProcess], now: Date) -> [AITask] {
        let commands = processes.filter { $0.pid != selfPID }.map(\.command)
        var current = tasks
        let overlays: [(String, Bool, Bool, () -> [AntigravitySession]?)] = [
            ("zCode", commands.contains(where: TaskSession.zcodeHostIsOpen), false, { ZCodeSessionStore.load(home: self.homePath) }),
            ("WorkBuddy", commands.contains(where: TaskSession.workbuddyHostIsOpen), false, { WorkBuddySessionStore.load(home: self.homePath) }),
            ("OpenCode", commands.contains(where: TaskSession.opencodeHostIsOpen), true, { OpenCodeSessionStore.load(home: self.homePath) }),
            ("MiniMax", commands.contains(where: TaskSession.minimaxHostIsOpen), true, { MiniMaxSessionStore.load(home: self.homePath) }),
            ("Hermes", commands.contains(where: TaskSession.hermesHostIsOpen), false, { HermesSessionStore.load(home: self.homePath) }),
        ]
        for (toolName, open, replaceWhenEmpty, load) in overlays where open {
            current = TaskSession.applyingToolSessions(
                tasks: current,
                toolName: toolName,
                sessions: load(),
                now: now,
                replaceWhenEmpty: replaceWhenEmpty
            )
        }
        return current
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
    /// Reads the running flag, conversation id, workspace URI, turn start, and a short title.
    /// Previews and message bodies stay in the database.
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
                SELECT conversation_id, ifnull(workspace_uris, ''), ifnull(last_user_input_time, ''),
                CASE
                  WHEN title IS NULL OR length(trim(title)) > 48
                    OR instr(title, char(10)) > 0 OR instr(title, char(31)) > 0 THEN ''
                  ELSE trim(title)
                END,
                ifnull(step_count, ''),
                \(SessionSQL.text("agent_name", 24)),
                CASE
                  WHEN parent_conversation_id IS NOT NULL AND trim(parent_conversation_id) != ''
                    AND ifnull(nesting_depth, 0) > 0 THEN '1'
                  ELSE ''
                END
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
    /// Reads open-turn status, start time, the working directory name, and the short thread name.
    /// Prompts, previews, and turn items stay in the database.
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
                "SELECT thread_id, ifnull(started_at, ''), status FROM thread_turns",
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
                    """
                    SELECT id, ifnull(cwd, ''),
                    CASE
                      WHEN name IS NULL OR length(trim(name)) > 48
                        OR instr(name, char(10)) > 0 OR instr(name, char(31)) > 0 THEN ''
                      ELSE trim(name)
                    END,
                    \(SessionSQL.text("model", 40)),
                    \(SessionSQL.text("reasoning_effort", 16)),
                    \(SessionSQL.text("git_branch", 40))
                    FROM threads WHERE ifnull(archived, 0) = 0 AND id IN (\(identifiers))
                    """,
                ]
              ) else {
            return sessions
        }
        let metadata = TaskSession.parseCodexProjects(projects, home: home)
        return TaskSession.assignCodexProjects(
            sessions,
            projects: metadata.projects,
            titles: metadata.titles,
            facts: metadata.facts
        )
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

enum SessionSQL {
    static func text(_ expr: String, _ limit: Int) -> String {
        """
        CASE WHEN \(expr) IS NULL OR length(trim(\(expr))) = 0 OR length(trim(\(expr))) > \(limit) OR instr(\(expr), char(10)) > 0 OR instr(\(expr), char(31)) > 0 THEN '' ELSE trim(\(expr)) END
        """
    }

    static func count(_ expr: String) -> String {
        "CASE WHEN \(expr) IS NULL OR \(expr) < 0 THEN '' ELSE CAST(\(expr) AS INTEGER) END"
    }
}

enum SessionDatabase {
    static func homeFile(_ home: String, _ relative: String) -> String {
        URL(fileURLWithPath: home, isDirectory: true).appendingPathComponent(relative).path
    }

    static func query(database: String, sql: String) -> String? {
        guard FileManager.default.fileExists(atPath: database) else { return nil }
        return BoundedProcessProbe.runText(
            executable: "/usr/bin/sqlite3",
            arguments: ["-readonly", "-batch", "-noheader", "-separator", "\u{1f}", database, sql]
        )
    }
}

enum ZCodeSessionStore {
    /// A live attached session. A turn still marked open, or a tool waiting on approval.
    static func load(home: String) -> [AntigravitySession]? {
        guard let text = SessionDatabase.query(
            database: SessionDatabase.homeFile(home, ".zcode/cli/db/db.sqlite"),
            sql: """
            SELECT p.session_id,
            CASE
              WHEN s.title IS NULL OR length(trim(s.title)) > 48
                OR instr(s.title, char(10)) > 0 OR instr(s.title, char(31)) > 0 THEN ''
              ELSE trim(s.title)
            END,
            ifnull(s.directory, ''),
            ifnull((SELECT started_at FROM turn_usage t WHERE t.session_id = p.session_id ORDER BY started_at DESC LIMIT 1), ''),
            CASE
              WHEN EXISTS (
                SELECT 1 FROM tool_usage u
                WHERE u.session_id = p.session_id
                  AND ifnull(u.completed_at, 0) = 0
                  AND lower(ifnull(u.approval_status, '')) NOT IN ('', 'none', 'approved')
              ) THEN 'attention'
              WHEN lower(ifnull((
                SELECT status FROM turn_usage t WHERE t.session_id = p.session_id ORDER BY started_at DESC LIMIT 1
              ), '')) NOT IN (
                '', 'completed', 'complete', 'done', 'cancelled', 'canceled',
                'error', 'failed', 'aborted', 'interrupted', 'discarded', 'promoted'
              ) THEN 'running'
              WHEN lower(ifnull((
                SELECT status FROM turn_usage t WHERE t.session_id = p.session_id ORDER BY started_at DESC LIMIT 1
              ), '')) IN ('error', 'failed')
                AND ifnull((
                  SELECT completed_at FROM turn_usage t WHERE t.session_id = p.session_id ORDER BY started_at DESC LIMIT 1
                ), 0) > (strftime('%s','now') * 1000 - 1800000)
              THEN 'failed'
              ELSE 'idle'
            END,
            \(SessionSQL.text("(SELECT model_id FROM model_usage m WHERE m.session_id = p.session_id ORDER BY started_at DESC LIMIT 1)", 40)),
            '',
            '',
            CASE WHEN ifnull(s.summary_files, 0) > 0 THEN s.summary_files ELSE '' END,
            CASE WHEN ifnull(s.summary_additions, 0) > 0 THEN s.summary_additions ELSE '' END,
            CASE WHEN ifnull(s.summary_deletions, 0) > 0 THEN s.summary_deletions ELSE '' END,
            \(SessionSQL.text("(SELECT tool_name FROM tool_usage u WHERE u.session_id = p.session_id AND ifnull(u.completed_at, 0) = 0 AND lower(ifnull(u.status, '')) NOT IN ('completed', 'complete', 'done', 'error', 'failed', 'cancelled', 'canceled') ORDER BY started_at DESC LIMIT 1)", 32)),
            CASE WHEN (
              SELECT COUNT(*) FROM todo d
              WHERE d.session_id = p.session_id AND lower(ifnull(d.status, '')) IN ('pending', 'in_progress', 'inprogress', 'open', 'running')
            ) > 0 THEN (
              SELECT COUNT(*) FROM todo d
              WHERE d.session_id = p.session_id AND lower(ifnull(d.status, '')) IN ('pending', 'in_progress', 'inprogress', 'open', 'running')
            ) ELSE '' END,
            '',
            '',
            ''
            FROM session_runtime_presence p
            JOIN session s ON s.id = p.session_id
            WHERE ifnull(s.time_archived, 0) = 0 AND ifnull(s.time_deleted, 0) = 0
            """
        ) else { return nil }
        return TaskSession.parseIndexedSessions(text, home: home)
    }
}

enum WorkBuddySessionStore {
    /// Live session rows only. A completed or failed session is not a task.
    static func load(home: String) -> [AntigravitySession]? {
        guard let text = SessionDatabase.query(
            database: SessionDatabase.homeFile(home, ".workbuddy/workbuddy.db"),
            sql: """
            SELECT id,
            CASE
              WHEN length(trim(ifnull(custom_title, ifnull(title, '')))) BETWEEN 1 AND 48
                AND instr(ifnull(custom_title, ifnull(title, '')), char(10)) = 0
                AND instr(ifnull(custom_title, ifnull(title, '')), char(31)) = 0
                THEN trim(ifnull(custom_title, ifnull(title, '')))
              ELSE ''
            END,
            ifnull(cwd, ''),
            ifnull(last_activity_at, ifnull(created_at, '')),
            CASE
              WHEN lower(status) IN (
                'waiting', 'waiting_for_user', 'waiting_for_permission',
                'needs_approval', 'pending_approval', 'ask', 'asking'
              ) THEN 'attention'
              ELSE 'running'
            END,
            \(SessionSQL.text("model", 40)),
            \(SessionSQL.text("thought_level", 16)),
            '', '', '', '', '', '', '', '', ''
            FROM sessions
            WHERE deleted_at IS NULL
              AND lower(status) IN (
                'running', 'in_progress', 'inprogress', 'streaming', 'tool_executing',
                'model_streaming', 'model_requesting', 'retrying',
                'waiting', 'waiting_for_user', 'waiting_for_permission',
                'needs_approval', 'pending_approval', 'ask', 'asking'
              )
            """
        ) else { return nil }
        return TaskSession.parseIndexedSessions(text, home: home)
    }
}

enum OpenCodeSessionStore {
    /// Busy when the session's busy mark is newer than its idle mark.
    static func load(home: String) -> [AntigravitySession]? {
        guard let text = SessionDatabase.query(
            database: SessionDatabase.homeFile(home, ".local/share/opencode/opencode.db"),
            sql: """
            SELECT id,
            CASE
              WHEN title IS NULL OR length(trim(title)) > 48
                OR instr(title, char(10)) > 0 OR instr(title, char(31)) > 0 THEN ''
              ELSE trim(title)
            END,
            ifnull(directory, ''),
            ifnull(time_busy, ''),
            'running',
            \(SessionSQL.text("model", 40)),
            '',
            '',
            CASE WHEN ifnull(summary_files, 0) > 0 THEN summary_files ELSE '' END,
            CASE WHEN ifnull(summary_additions, 0) > 0 THEN summary_additions ELSE '' END,
            CASE WHEN ifnull(summary_deletions, 0) > 0 THEN summary_deletions ELSE '' END,
            '', '', '', '',
            \(SessionSQL.text("agent", 24))
            FROM session_v2
            WHERE time_archived IS NULL
              AND time_busy IS NOT NULL
              AND (time_idle IS NULL OR time_busy > time_idle)
            """
        ) else { return nil }
        return TaskSession.parseIndexedSessions(text, home: home)
    }
}

enum MiniMaxSessionStore {
    /// An open runtime status, plus a questionnaire that is still waiting for an answer.
    static func load(home: String) -> [AntigravitySession]? {
        let relatives = [
            ".minimax/v2/sqlite/runtime-state.sqlite",
            ".mavis/v2/sqlite/runtime-state.sqlite",
            ".minimax-code/v2/sqlite/runtime-state.sqlite",
        ]
        guard let database = relatives
            .map({ SessionDatabase.homeFile(home, $0) })
            .first(where: { FileManager.default.fileExists(atPath: $0) }) else {
            return nil
        }
        guard let text = SessionDatabase.query(
            database: database,
            sql: """
            SELECT session_id, '', '', ifnull(updated_at_ms, ''), 'running',
            '', '', '', '', '', '', '', '', '', '', \(SessionSQL.text("agent_name", 24))
            FROM local_runtime_sessions
            WHERE ifnull(archived, 0) = 0
              AND lower(ifnull(status, '')) IN (
                'running', 'working', 'active', 'processing', 'streaming', 'in_progress', 'inprogress'
              )
            UNION ALL
            SELECT request_id, '', '', ifnull(created_at, ''), 'attention',
            '', '', '', '', '', '', '', '', '', '', ''
            FROM questionnaire_requests
            WHERE lower(ifnull(status, '')) IN (
              'pending', 'waiting', 'asked', 'open', 'awaiting', 'unanswered'
            )
            """
        ) else { return nil }
        return TaskSession.parseIndexedSessions(text, home: home)
    }
}

enum HermesSessionStore {
    /// A session still open whose last activity is within half an hour.
    static func load(home: String) -> [AntigravitySession]? {
        guard let text = SessionDatabase.query(
            database: SessionDatabase.homeFile(home, ".hermes/state.db"),
            sql: """
            SELECT id,
            \(SessionSQL.text("title", 48)),
            ifnull(cwd, ''),
            ifnull(last_activity_at, ''),
            'running',
            \(SessionSQL.text("model", 40)),
            '',
            \(SessionSQL.text("git_branch", 40)),
            '', '', '', '', '', '', '', ''
            FROM sessions
            WHERE ended_at IS NULL
              AND ifnull(archived, 0) = 0
              AND last_activity_at > (strftime('%s','now') - 1800)
            """
        ) else { return nil }
        return TaskSession.parseIndexedSessions(text, home: home)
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
