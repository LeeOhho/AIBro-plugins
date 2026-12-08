import Darwin
import Foundation

@_silgen_name("proc_pidpath")
private func proc_pidpath(_ pid: Int32, _ buffer: UnsafeMutablePointer<CChar>, _ bufferSize: UInt32) -> Int32

protocol AgentProcessCollecting: AnyObject, Sendable {
    func collect(showProject: Bool) -> AITaskSnapshot?
}

/// Reads the process table and local read-only status indexes.
/// Executable paths come from `proc_pidpath`; working directory names come from `lsof`
/// and are reduced to their last component. Commands, full paths, prompts, and project
/// files are never retained.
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
        let livePIDs = Set(processes.map(\.pid))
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
        let now = Date()

        let antigravityDesktopOpen = processes.contains { process in
            process.pid != selfPID && TaskSession.antigravityDesktopIsOpen(command: process.command)
        }
        let antigravityHostStart = TaskSession.earliestHostStart(
            in: processes,
            now: now,
            selfPID: selfPID,
            matching: TaskSession.antigravityHostIsOpen
        )
        let antigravitySessions = antigravityDesktopOpen ? AntigravitySessionStore.load(home: homePath) : nil
        let merged = TaskSession.applyingAntigravitySessions(
            tasks: named,
            sessions: antigravitySessions,
            now: now,
            hostEarliestStartedAt: antigravityHostStart,
            showProject: showProject
        )

        let codexHostStart = TaskSession.earliestHostStart(
            in: processes,
            now: now,
            selfPID: selfPID,
            matching: TaskSession.codexHostIsOpen
        )
        let codexSessions = codexHostStart != nil ? CodexSessionStore.load(home: homePath) : nil
        let withCodex = TaskSession.applyingCodexSessions(
            tasks: merged,
            sessions: codexSessions,
            now: now,
            hostEarliestStartedAt: codexHostStart,
            showProject: showProject
        )

        let indexed = applyIndexedSessions(
            tasks: withCodex,
            processes: processes,
            livePIDs: livePIDs,
            now: now,
            showProject: showProject
        )
        return AITaskSnapshot(collectedAt: now, tasks: indexed)
    }

    /// Session indexes that store a short title and a live phase. A missing database
    /// keeps the process row. Prompts and message bodies are not selected.
    private func applyIndexedSessions(
        tasks: [AITask],
        processes: [ListedProcess],
        livePIDs: Set<Int32>,
        now: Date,
        showProject: Bool
    ) -> [AITask] {
        var current = tasks
        let overlays: [(String, (String) -> Bool, Bool, () -> [IndexedSession]?)] = [
            ("zCode", TaskSession.zcodeHostIsOpen, false, { ZCodeSessionStore.load(home: self.homePath, livePIDs: livePIDs) }),
            ("WorkBuddy", TaskSession.workbuddyHostIsOpen, false, { WorkBuddySessionStore.load(home: self.homePath) }),
            ("OpenCode", TaskSession.opencodeHostIsOpen, true, { OpenCodeSessionStore.load(home: self.homePath) }),
            ("MiniMax", TaskSession.minimaxHostIsOpen, true, { MiniMaxSessionStore.load(home: self.homePath) }),
            ("Hermes", TaskSession.hermesHostIsOpen, true, { HermesSessionStore.load(home: self.homePath, now: now) }),
        ]
        for (toolName, matcher, replaceWhenEmpty, load) in overlays {
            guard let hostStart = TaskSession.earliestHostStart(
                in: processes,
                now: now,
                selfPID: selfPID,
                matching: matcher
            ) else {
                continue
            }
            current = TaskSession.applyingToolSessions(
                tasks: current,
                toolName: toolName,
                sessions: load(),
                now: now,
                replaceWhenEmpty: replaceWhenEmpty,
                hostEarliestStartedAt: hostStart,
                showProject: showProject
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
    /// Reads the running flag, conversation id, workspace URI, turn start, last modified time,
    /// and a short title. Previews and message bodies stay in the database.
    static func load(home: String) -> [IndexedSession]? {
        let database = SessionDatabase.homeFile(home, ".gemini/antigravity/conversation_summaries.db")
        return ReadOnlySQLite.withDatabase(path: database) { db in
            guard db.tableExists("conversation_summaries") else { return nil }
            let cols = db.columns(of: "conversation_summaries")
            let titleExpr = cols.contains("title") ? SessionSQL.text("title", 48) : "''"
            let stepExpr = cols.contains("step_count") ? "ifnull(step_count, '')" : "''"
            let agentExpr = cols.contains("agent_name") ? SessionSQL.text("agent_name", 24) : "''"
            let nestedExpr: String
            if cols.contains("parent_conversation_id"), cols.contains("nesting_depth") {
                nestedExpr = """
                CASE
                  WHEN parent_conversation_id IS NOT NULL AND trim(parent_conversation_id) != ''
                    AND ifnull(nesting_depth, 0) > 0 THEN '1'
                  ELSE ''
                END
                """
            } else {
                nestedExpr = "''"
            }
            let modifiedExpr = cols.contains("last_modified_time") ? "ifnull(last_modified_time, '')" : "''"
            let killedClause = cols.contains("killed") ? "AND ifnull(killed, 0) = 0" : ""
            let sql = """
            SELECT conversation_id,
                   ifnull(workspace_uris, ''),
                   ifnull(last_user_input_time, ''),
                   \(titleExpr),
                   \(stepExpr),
                   \(agentExpr),
                   \(nestedExpr),
                   \(modifiedExpr)
            FROM conversation_summaries
            WHERE status = 'CASCADE_RUN_STATUS_RUNNING' \(killedClause)
            """
            guard let rows = db.queryRows(sql) else { return nil }
            return TaskSession.parseAntigravitySessionRows(rows, home: home)
        }
    }
}

enum CodexSessionStore {
    /// Reads only the newest unclosed `inProgress` turn per thread using indexed SQL queries,
    /// cross-checks `state_*.sqlite` to exclude archived/deleted threads, and gathers latest
    /// write timestamps (`thread_items`, `threads.updated_at`, and `rollout_path` mtime) for liveness.
    /// Prompts, previews, and turn items stay in the database.
    static func load(home: String) -> [IndexedSession]? {
        let directory = URL(fileURLWithPath: home, isDirectory: true)
            .appendingPathComponent(".codex", isDirectory: true)
            .path
        guard let historyPath = latestSQLite(in: directory, prefix: "thread_history_") else { return nil }

        guard let candidates = loadLiveTurnCandidates(historyPath: historyPath) else {
            return nil
        }
        guard !candidates.isEmpty else { return [] }

        guard let statePath = latestSQLite(in: directory, prefix: "state_") else {
            return candidates
        }
        guard let stateResult = loadThreadMetadata(statePath: statePath, threadIDs: candidates.map(\.id), home: home) else {
            return candidates
        }
        var rolloutMtimes: [String: Date] = [:]
        for meta in stateResult.values where !meta.archived {
            if let path = meta.rolloutPath, !path.isEmpty,
               let attrs = try? FileManager.default.attributesOfItem(atPath: path),
               let mtime = attrs[.modificationDate] as? Date {
                rolloutMtimes[path] = mtime
            }
        }
        return TaskSession.mergeCodexMetadata(
            candidates,
            byThreadID: stateResult,
            stateIndexAvailable: true,
            rolloutMtimes: rolloutMtimes
        )
    }

    private static func loadLiveTurnCandidates(historyPath: String) -> [IndexedSession]? {
        ReadOnlySQLite.withDatabase(path: historyPath) { db in
            guard db.tableExists("thread_turns") else { return nil }
            let turnCols = db.columns(of: "thread_turns")
            let itemCols = db.tableExists("thread_items") ? db.columns(of: "thread_items") : []

            let completedGuard = turnCols.contains("completed_at") ? "AND t.completed_at IS NULL" : ""
            let endOrdinalGuard = turnCols.contains("rollout_end_ordinal") ? "AND t.rollout_end_ordinal IS NULL" : ""
            let hasOrdinal = turnCols.contains("rollout_ordinal")
            let newerCondition: String
            if hasOrdinal {
                newerCondition = """
                AND NOT EXISTS (
                  SELECT 1 FROM thread_turns newer
                  WHERE newer.thread_id = t.thread_id
                    AND (
                      newer.rollout_ordinal > t.rollout_ordinal
                      OR (newer.rollout_ordinal = t.rollout_ordinal AND ifnull(newer.started_at, 0) > ifnull(t.started_at, 0))
                    )
                )
                """
            } else {
                newerCondition = """
                AND NOT EXISTS (
                  SELECT 1 FROM thread_turns newer
                  WHERE newer.thread_id = t.thread_id
                    AND ifnull(newer.started_at, 0) > ifnull(t.started_at, 0)
                )
                """
            }

            let itemStampExpr: String
            var itemStampCandidates: [String] = []
            if itemCols.contains("completed_at_ms") { itemStampCandidates.append("i.completed_at_ms") }
            if itemCols.contains("started_at_ms") { itemStampCandidates.append("i.started_at_ms") }
            if itemCols.contains("created_at_ms") { itemStampCandidates.append("i.created_at_ms") }
            if !itemStampCandidates.isEmpty, itemCols.contains("thread_id"), itemCols.contains("turn_id"), turnCols.contains("turn_id") {
                let expr = itemStampCandidates.count == 1
                    ? itemStampCandidates[0]
                    : "COALESCE(\(itemStampCandidates.joined(separator: ", ")))"
                itemStampExpr = """
                ifnull((SELECT MAX(\(expr))
                        FROM thread_items i
                        WHERE i.thread_id = t.thread_id AND i.turn_id = t.turn_id), '')
                """
            } else {
                itemStampExpr = "''"
            }

            let ordinalExpr = hasOrdinal ? "ifnull(t.rollout_ordinal, '')" : "''"
            let sql = """
            SELECT t.thread_id,
                   ifnull(t.started_at, ''),
                   t.status,
                   \(itemStampExpr),
                   \(ordinalExpr)
            FROM thread_turns t
            WHERE t.status = 'inProgress'
              \(completedGuard)
              \(endOrdinalGuard)
              \(newerCondition)
            """
            guard let rows = db.queryRows(sql, limit: 128) else { return nil }
            return TaskSession.parseCodexTurnRows(rows)
        }
    }

    private static func loadThreadMetadata(
        statePath: String,
        threadIDs: [String],
        home: String
    ) -> [String: CodexThreadMetadata]? {
        guard !threadIDs.isEmpty else { return [:] }
        return ReadOnlySQLite.withDatabase(path: statePath) { db in
            guard db.tableExists("threads") else { return nil }
            let cols = db.columns(of: "threads")

            let archivedExpr = cols.contains("archived") ? "ifnull(archived, 0)" : "0"
            let cwdExpr = cols.contains("cwd") ? "ifnull(cwd, '')" : "''"
            let titleExpr = cols.contains("name") ? SessionSQL.text("name", 48) : "''"
            let modelExpr = cols.contains("model") ? SessionSQL.text("model", 40) : "''"
            let effortExpr = cols.contains("reasoning_effort") ? SessionSQL.text("reasoning_effort", 16) : "''"
            let branchExpr = cols.contains("git_branch") ? SessionSQL.text("git_branch", 40) : "''"
            let updatedExpr: String
            if cols.contains("updated_at_ms"), cols.contains("updated_at") {
                updatedExpr = "ifnull(COALESCE(updated_at_ms, updated_at * 1000), '')"
            } else if cols.contains("updated_at_ms") {
                updatedExpr = "ifnull(updated_at_ms, '')"
            } else if cols.contains("updated_at") {
                updatedExpr = "ifnull(updated_at, '')"
            } else {
                updatedExpr = "''"
            }
            let rolloutExpr = cols.contains("rollout_path") ? "ifnull(rollout_path, '')" : "''"

            let placeholders = Array(repeating: "?", count: threadIDs.count).joined(separator: ",")
            let selectPrefix = """
            SELECT id,
                   \(archivedExpr),
                   \(cwdExpr),
                   \(titleExpr),
                   \(modelExpr),
                   \(effortExpr),
                   \(branchExpr),
                   \(updatedExpr),
                   \(rolloutExpr)
            FROM threads
            """
            guard let directRows = db.queryRows(
                "\(selectPrefix) WHERE id IN (\(placeholders))",
                bindings: threadIDs.map { .text($0) },
                limit: threadIDs.count * 2
            ) else {
                return nil
            }

            var result: [String: CodexThreadMetadata] = [:]
            for row in directRows {
                if let meta = parseStateRow(row, keyOverride: nil, home: home) {
                    result[meta.threadID] = meta
                }
            }

            // Continuation rollouts store `<parent>_<child>.jsonl` in `rollout_path` while
            // `thread_turns.thread_id` holds `<child>`. Resolve any unmatched candidate via suffix.
            if cols.contains("rollout_path") {
                for id in threadIDs where result[id] == nil {
                    guard let matched = db.queryRows(
                        "\(selectPrefix) WHERE rollout_path LIKE ? LIMIT 1",
                        bindings: [.text("%" + id + ".jsonl")],
                        limit: 1
                    ), let row = matched.first,
                          let meta = parseStateRow(row, keyOverride: id, home: home) else {
                        continue
                    }
                    result[id] = meta
                }
            }
            return result
        }
    }

    private static func parseStateRow(_ fields: [String], keyOverride: String?, home: String) -> CodexThreadMetadata? {
        guard fields.count >= 9 else { return nil }
        let rawID = fields[0].trimmingCharacters(in: .whitespacesAndNewlines)
        let key = keyOverride ?? rawID
        guard !key.isEmpty else { return nil }
        let archived = (Int(fields[1].trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0) != 0
        let project = TaskSession.projectBasename(cwd: fields[2], home: home)
        let title = TaskSession.sessionTitle(fields[3])
        var facts = TaskFacts()
        facts.model = TaskSession.shortLabel(fields[4], limit: 40)
        facts.effort = TaskSession.shortLabel(fields[5], limit: 16)
        facts.branch = TaskSession.shortLabel(fields[6], limit: 40)
        let updatedAt = TaskSession.parseUnixTimestamp(fields[7])
        let rolloutPath = fields[8].trimmingCharacters(in: .whitespacesAndNewlines)
        return CodexThreadMetadata(
            threadID: key,
            archived: archived,
            project: project,
            title: title,
            updatedAt: updatedAt,
            rolloutPath: rolloutPath.isEmpty ? nil : rolloutPath,
            facts: facts
        )
    }

    static func latestSQLite(in directory: String, prefix: String) -> String? {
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
}

enum SessionSQL {
    static func text(_ expr: String, _ limit: Int) -> String {
        """
        CASE WHEN \(expr) IS NULL OR length(trim(\(expr))) = 0 OR length(trim(\(expr))) > \(limit) OR instr(\(expr), char(10)) > 0 OR instr(\(expr), char(31)) > 0 THEN '' ELSE trim(\(expr)) END
        """
    }
}

enum SessionDatabase {
    static func homeFile(_ home: String, _ relative: String) -> String {
        URL(fileURLWithPath: home, isDirectory: true).appendingPathComponent(relative).path
    }

    static func newestExistingFile(home: String, relatives: [String]) -> String? {
        let candidates: [(Date, String)] = relatives.compactMap { rel in
            let path = homeFile(home, rel)
            guard FileManager.default.fileExists(atPath: path) else { return nil }
            let mtime = (try? FileManager.default.attributesOfItem(atPath: path)[.modificationDate] as? Date) ?? .distantPast
            return (mtime, path)
        }
        return candidates.max(by: { $0.0 < $1.0 })?.1
    }
}

enum ZCodeSessionStore {
    /// A live attached session whose runtime owner PID is still alive.
    /// Uses an explicit pending-approval whitelist and checks `completed_at` + activity timestamps.
    static func load(home: String, livePIDs: Set<Int32>? = nil) -> [IndexedSession]? {
        let database = SessionDatabase.homeFile(home, ".zcode/cli/db/db.sqlite")
        return ReadOnlySQLite.withDatabase(path: database) { db in
            guard db.tableExists("session_runtime_presence"),
                  db.tableExists("session"),
                  db.tableExists("turn_usage") else {
                return nil
            }
            let presenceCols = db.columns(of: "session_runtime_presence")
            let pidExpr = presenceCols.contains("process_id") ? "ifnull(p.process_id, 0)" : "0"
            let hasToolUsage = db.tableExists("tool_usage")
            let hasModelUsage = db.tableExists("model_usage")
            let hasTodo = db.tableExists("todo")

            let attentionClause: String
            let currentToolExpr: String
            let latestToolStartExpr: String
            if hasToolUsage {
                attentionClause = """
                WHEN EXISTS (
                  SELECT 1 FROM tool_usage u
                  WHERE u.session_id = p.session_id
                    AND ifnull(u.completed_at, 0) = 0
                    AND lower(ifnull(u.approval_status, '')) IN (
                      'pending', 'waiting', 'requested', 'required',
                      'awaiting', 'needs_approval', 'pending_approval', 'ask', 'asking'
                    )
                    AND lower(ifnull(u.status, '')) NOT IN (
                      'completed', 'complete', 'done', 'error', 'failed',
                      'cancelled', 'canceled', 'rejected', 'denied'
                    )
                ) THEN 'attention'
                """
                currentToolExpr = SessionSQL.text("""
                (SELECT tool_name FROM tool_usage u
                 WHERE u.session_id = p.session_id
                   AND ifnull(u.completed_at, 0) = 0
                   AND lower(ifnull(u.status, '')) NOT IN ('completed', 'complete', 'done', 'error', 'failed', 'cancelled', 'canceled', 'rejected', 'denied')
                 ORDER BY started_at DESC LIMIT 1)
                """, 32)
                latestToolStartExpr = "ifnull((SELECT started_at FROM tool_usage u WHERE u.session_id = p.session_id ORDER BY started_at DESC LIMIT 1), 0)"
            } else {
                attentionClause = ""
                currentToolExpr = "''"
                latestToolStartExpr = "0"
            }

            let modelExpr = hasModelUsage
                ? SessionSQL.text("(SELECT model_id FROM model_usage m WHERE m.session_id = p.session_id ORDER BY started_at DESC LIMIT 1)", 40)
                : "''"

            let todoExpr = hasTodo
                ? """
                CASE WHEN (
                  SELECT COUNT(*) FROM todo d
                  WHERE d.session_id = p.session_id AND lower(ifnull(d.status, '')) IN ('pending', 'in_progress', 'inprogress', 'open', 'running')
                ) > 0 THEN (
                  SELECT COUNT(*) FROM todo d
                  WHERE d.session_id = p.session_id AND lower(ifnull(d.status, '')) IN ('pending', 'in_progress', 'inprogress', 'open', 'running')
                ) ELSE '' END
                """
                : "''"

            let sql = """
            SELECT p.session_id,
                   \(SessionSQL.text("s.title", 48)),
                   ifnull(s.directory, ''),
                   ifnull((SELECT started_at FROM turn_usage t WHERE t.session_id = p.session_id ORDER BY started_at DESC LIMIT 1), ''),
                   CASE
                     \(attentionClause)
                     WHEN ifnull((
                       SELECT completed_at FROM turn_usage t WHERE t.session_id = p.session_id ORDER BY started_at DESC LIMIT 1
                     ), 0) = 0
                       AND lower(ifnull((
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
                       ), 0) > 0
                     THEN 'failed'
                     ELSE 'idle'
                   END,
                   \(modelExpr),
                   '',
                   '',
                   CASE WHEN ifnull(s.summary_files, 0) > 0 THEN s.summary_files ELSE '' END,
                   CASE WHEN ifnull(s.summary_additions, 0) > 0 THEN s.summary_additions ELSE '' END,
                   CASE WHEN ifnull(s.summary_deletions, 0) > 0 THEN s.summary_deletions ELSE '' END,
                   \(currentToolExpr),
                   \(todoExpr),
                   '',
                   '',
                   '',
                   CASE
                     WHEN lower(ifnull((
                       SELECT status FROM turn_usage t WHERE t.session_id = p.session_id ORDER BY started_at DESC LIMIT 1
                     ), '')) IN ('error', 'failed')
                     THEN ifnull((SELECT completed_at FROM turn_usage t WHERE t.session_id = p.session_id ORDER BY started_at DESC LIMIT 1), '')
                     ELSE MAX(
                       ifnull((SELECT started_at FROM turn_usage t WHERE t.session_id = p.session_id ORDER BY started_at DESC LIMIT 1), 0),
                       \(latestToolStartExpr),
                       ifnull(s.time_updated, 0)
                     )
                   END,
                   \(pidExpr)
            FROM session_runtime_presence p
            JOIN session s ON s.id = p.session_id
            WHERE ifnull(s.time_archived, 0) = 0 AND ifnull(s.time_deleted, 0) = 0
            """
            guard let rows = db.queryRows(sql) else { return nil }
            let filteredRows: [[String]]
            if let livePIDs {
                filteredRows = rows.filter { row in
                    guard row.count >= 18, let ownerPID = Int32(row[17].trimmingCharacters(in: .whitespacesAndNewlines)), ownerPID > 0 else {
                        return true
                    }
                    return livePIDs.contains(ownerPID)
                }
            } else {
                filteredRows = rows
            }
            return TaskSession.parseIndexedSessionRows(filteredRows, home: home)
        }
    }
}

enum WorkBuddySessionStore {
    /// Live session rows only. A completed or failed session is not a task.
    static func load(home: String) -> [IndexedSession]? {
        let database = SessionDatabase.homeFile(home, ".workbuddy/workbuddy.db")
        return ReadOnlySQLite.withDatabase(path: database) { db in
            guard db.tableExists("sessions") else { return nil }
            let cols = db.columns(of: "sessions")
            let titleSource = cols.contains("custom_title")
                ? "ifnull(custom_title, ifnull(title, ''))"
                : "ifnull(title, '')"
            let modelExpr = cols.contains("model") ? SessionSQL.text("model", 40) : "''"
            let effortExpr = cols.contains("thought_level") ? SessionSQL.text("thought_level", 16) : "''"
            let activityExpr = cols.contains("updated_at")
                ? "MAX(ifnull(last_activity_at, 0), ifnull(updated_at, 0))"
                : "ifnull(last_activity_at, '')"
            let startExpr = cols.contains("updated_at")
                ? "COALESCE(last_activity_at, updated_at, '')"
                : "ifnull(last_activity_at, '')"
            let sql = """
            SELECT id,
                   \(SessionSQL.text(titleSource, 48)),
                   ifnull(cwd, ''),
                   \(startExpr),
                   CASE
                     WHEN lower(status) IN (
                       'waiting', 'waiting_for_user', 'waiting_for_permission',
                       'needs_approval', 'pending_approval', 'ask', 'asking'
                     ) THEN 'attention'
                     ELSE 'running'
                   END,
                   \(modelExpr),
                   \(effortExpr),
                   '', '', '', '', '', '', '', '', '',
                   \(activityExpr)
            FROM sessions
            WHERE deleted_at IS NULL
              AND lower(status) IN (
                'running', 'in_progress', 'inprogress', 'streaming', 'tool_executing',
                'model_streaming', 'model_requesting', 'retrying',
                'waiting', 'waiting_for_user', 'waiting_for_permission',
                'needs_approval', 'pending_approval', 'ask', 'asking'
              )
            """
            guard let rows = db.queryRows(sql) else { return nil }
            return TaskSession.parseIndexedSessionRows(rows, home: home)
        }
    }
}

enum OpenCodeSessionStore {
    /// Busy when the session's busy mark is newer than its idle mark.
    static func load(home: String) -> [IndexedSession]? {
        let database = SessionDatabase.homeFile(home, ".local/share/opencode/opencode.db")
        return ReadOnlySQLite.withDatabase(path: database) { db in
            guard db.tableExists("session_v2") else { return nil }
            let cols = db.columns(of: "session_v2")
            let activityExpr = cols.contains("time_updated")
                ? "MAX(ifnull(time_busy, 0), ifnull(time_updated, 0))"
                : "ifnull(time_busy, '')"
            let sql = """
            SELECT id,
                   \(SessionSQL.text("title", 48)),
                   ifnull(directory, ''),
                   ifnull(time_busy, ''),
                   'running',
                   \(cols.contains("model") ? SessionSQL.text("model", 40) : "''"),
                   '',
                   '',
                   CASE WHEN ifnull(summary_files, 0) > 0 THEN summary_files ELSE '' END,
                   CASE WHEN ifnull(summary_additions, 0) > 0 THEN summary_additions ELSE '' END,
                   CASE WHEN ifnull(summary_deletions, 0) > 0 THEN summary_deletions ELSE '' END,
                   '', '', '', '',
                   \(cols.contains("agent") ? SessionSQL.text("agent", 24) : "''"),
                   \(activityExpr)
            FROM session_v2
            WHERE time_archived IS NULL
              AND time_busy IS NOT NULL
              AND (time_idle IS NULL OR time_busy > time_idle)
            """
            guard let rows = db.queryRows(sql) else { return nil }
            return TaskSession.parseIndexedSessionRows(rows, home: home)
        }
    }
}

enum MiniMaxSessionStore {
    /// An open runtime status, plus an unanswered & undismissed questionnaire waiting for input.
    static func load(home: String) -> [IndexedSession]? {
        let relatives = [
            ".minimax/v2/sqlite/runtime-state.sqlite",
            ".mavis/v2/sqlite/runtime-state.sqlite",
            ".minimax-code/v2/sqlite/runtime-state.sqlite",
        ]
        guard let database = SessionDatabase.newestExistingFile(home: home, relatives: relatives) else {
            return nil
        }
        return ReadOnlySQLite.withDatabase(path: database) { db in
            guard db.tableExists("local_runtime_sessions") else { return nil }
            let sessionCols = db.columns(of: "local_runtime_sessions")
            let titleExpr = sessionCols.contains("title") ? SessionSQL.text("title", 48) : "''"
            let dirExpr: String
            if sessionCols.contains("project_workspace_dir"), sessionCols.contains("workspace_dir") {
                dirExpr = "COALESCE(project_workspace_dir, workspace_dir, '')"
            } else if sessionCols.contains("workspace_dir") {
                dirExpr = "ifnull(workspace_dir, '')"
            } else {
                dirExpr = "''"
            }
            let startExpr = sessionCols.contains("created_at_ms")
                ? "COALESCE(updated_at_ms, created_at_ms, '')"
                : "ifnull(updated_at_ms, '')"
            let agentExpr = sessionCols.contains("agent_name") ? SessionSQL.text("agent_name", 24) : "''"

            var sql = """
            SELECT session_id,
                   \(titleExpr),
                   \(dirExpr),
                   \(startExpr),
                   'running',
                   '', '', '', '', '', '', '', '', '', '',
                   \(agentExpr),
                   ifnull(updated_at_ms, '')
            FROM local_runtime_sessions
            WHERE ifnull(archived, 0) = 0
              AND lower(ifnull(status, '')) IN (
                'running', 'working', 'active', 'processing', 'streaming', 'in_progress', 'inprogress'
              )
            """

            if db.tableExists("questionnaire_requests") {
                let qCols = db.columns(of: "questionnaire_requests")
                let answeredGuard = qCols.contains("answered_at") ? "AND q.answered_at IS NULL" : ""
                let dismissedGuard = qCols.contains("dismissed_at") ? "AND q.dismissed_at IS NULL" : ""
                let qAgentExpr = qCols.contains("agent_name") ? SessionSQL.text("q.agent_name", 24) : "''"
                let qTitleExpr = sessionCols.contains("title") ? SessionSQL.text("s.title", 48) : "''"
                let qDirExpr: String
                if sessionCols.contains("project_workspace_dir"), sessionCols.contains("workspace_dir") {
                    qDirExpr = "COALESCE(s.project_workspace_dir, s.workspace_dir, '')"
                } else if sessionCols.contains("workspace_dir") {
                    qDirExpr = "ifnull(s.workspace_dir, '')"
                } else {
                    qDirExpr = "''"
                }
                let qJoin = qCols.contains("session_id")
                    ? "LEFT JOIN local_runtime_sessions s ON s.session_id = q.session_id"
                    : "LEFT JOIN local_runtime_sessions s ON 0 = 1"
                sql += """

                UNION ALL
                SELECT q.request_id,
                       \(qTitleExpr),
                       \(qDirExpr),
                       ifnull(q.created_at, ''),
                       'attention',
                       '', '', '', '', '', '', '', '', '', '',
                       \(qAgentExpr),
                       ifnull(q.created_at, '')
                FROM questionnaire_requests q
                \(qJoin)
                WHERE lower(ifnull(q.status, '')) IN (
                  'pending', 'waiting', 'asked', 'open', 'awaiting', 'unanswered'
                )
                  \(answeredGuard)
                  \(dismissedGuard)
                  AND (s.session_id IS NULL OR ifnull(s.archived, 0) = 0)
                """
            }

            guard let rows = db.queryRows(sql) else { return nil }
            return TaskSession.parseIndexedSessionRows(rows, home: home)
        }
    }
}

enum HermesSessionStore {
    /// Prefers active non-expired turn leases in `session_turn_leases` so idle sessions
    /// disappear immediately after a turn completes. Falls back to recent open `sessions`
    /// only on older schemas without a lease table.
    static func load(home: String, now: Date = .now) -> [IndexedSession]? {
        let database = SessionDatabase.homeFile(home, ".hermes/state.db")
        return ReadOnlySQLite.withDatabase(path: database) { db in
            guard db.tableExists("sessions") else { return nil }
            let nowEpoch = now.timeIntervalSince1970

            if db.tableExists("session_turn_leases") {
                let leaseCols = db.columns(of: "session_turn_leases")
                if leaseCols.contains("conversation_id"), leaseCols.contains("expires_at") {
                    let acquiredExpr = leaseCols.contains("acquired_at") ? "ifnull(l.acquired_at, '')" : "ifnull(s.last_activity_at, '')"
                    let activityExpr = leaseCols.contains("acquired_at")
                        ? "MAX(ifnull(l.acquired_at, 0), ifnull(s.last_activity_at, 0))"
                        : "ifnull(s.last_activity_at, '')"
                    let sql = """
                    SELECT l.conversation_id,
                           \(SessionSQL.text("s.title", 48)),
                           ifnull(s.cwd, ''),
                           \(acquiredExpr),
                           'running',
                           \(SessionSQL.text("s.model", 40)),
                           '',
                           \(SessionSQL.text("s.git_branch", 40)),
                           '', '', '', '', '', '', '', '',
                           \(activityExpr)
                    FROM session_turn_leases l
                    LEFT JOIN sessions s ON s.id = l.conversation_id
                    WHERE l.expires_at > ?
                      AND (s.id IS NULL OR (s.ended_at IS NULL AND ifnull(s.archived, 0) = 0))
                    """
                    guard let rows = db.queryRows(sql, bindings: [.double(nowEpoch)]) else { return nil }
                    return TaskSession.parseIndexedSessionRows(rows, home: home)
                }
            }

            let cutoff = nowEpoch - 300
            let sql = """
            SELECT id,
                   \(SessionSQL.text("title", 48)),
                   ifnull(cwd, ''),
                   ifnull(last_activity_at, ''),
                   'running',
                   \(SessionSQL.text("model", 40)),
                   '',
                   \(SessionSQL.text("git_branch", 40)),
                   '', '', '', '', '', '', '', '',
                   ifnull(last_activity_at, '')
            FROM sessions
            WHERE ended_at IS NULL
              AND ifnull(archived, 0) = 0
              AND last_activity_at > ?
            """
            guard let rows = db.queryRows(sql, bindings: [.double(cutoff)]) else { return nil }
            return TaskSession.parseIndexedSessionRows(rows, home: home)
        }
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
