import Darwin
import Foundation
import SQLite3

// MARK: - Session-Unit Last-Activity Resolver (Zero Creation-Time Deletion, Zero Multi-File Session Tearing)
//
// Core safety invariants for AI session & conversation cleanup:
// 1. NEVER use `creationDate` (`birthtime`) or `YYYY/MM/DD` directory names to judge session age.
// 2. Always resolve a session's true LAST ACTIVITY timestamp (`max` across all constituent files in the session
//    plus authoritative index/SQLite metadata such as Codex `state_*.sqlite` `updated_at`/`recency_at`,
//    `session_index.jsonl`, and parent<->subagent `thread_spawn_edges`).
// 3. Multi-file session directories (Claude Code `<id>.jsonl` + `<id>/`, MiniMax `<session_dir>/`,
//    OpenCode `session`+`message`+`part`, Cline/Roo `tasks/<id>/`, Codex `artifact-sessions/exports/<hash>/`)
//    are planned and disposed as ATOMIC units so creation-time sibling files (like `manifest.json` or early
//    messages/subagent outputs) are NEVER ripped out of a recently resumed conversation.
// 4. Persistent project memories (`~/.claude/projects/*/memory/**`, `CLAUDE.md`), pinned Codex threads
//    (`is_pinned = 1`), active Codex `/goal` threads, `< 1h` active sessions, and files with unreadable
//    timestamps are strictly protected (fail-closed) under all retention policies.

internal enum SessionActivityResolver {
    struct SessionUnit: Sendable {
        let id: String
        let targets: [URL]
        let bytes: UInt64
        let largestFileBytes: UInt64
        let lastActivityAt: Date
        let isProtected: Bool
    }

    struct SessionPlan: Sendable {
        var units: [SessionUnit] = []
        var totalBytes: UInt64 = 0
        var totalUnitCount: Int = 0
        var bytesOlderThan7Days: UInt64 = 0
        var bytesOlderThan30Days: UInt64 = 0
        var largestFileBytes: UInt64 = 0
        var giantUnitCount: Int = 0
        var newestActivityAt: Date?
        var pinnedOrGoalProtectedCount: Int = 0
    }

    /// Unified planner used by BOTH `AIStorageScanner.scan` and `AIStorageScanner.executeClean`
    /// so estimated retention bytes and actual Trashed units are 100% consistent.
    static func planUnits(
        category: AIStorageItemCategory,
        canonicalRoot: URL,
        homeDirectory: URL,
        now: Date,
        activeGuardSeconds: TimeInterval = AIStorageScanner.activeSessionGuardSeconds,
        isCancelled: (() -> Bool)? = nil
    ) -> SessionPlan {
        let rawResult: (units: [SessionUnit], pinnedCount: Int) = switch category {
        case .codexSessions, .codexArchived:
            planCodexRolloutUnits(
                canonicalRoot: canonicalRoot,
                codexHome: homeDirectory.appendingPathComponent(".codex", isDirectory: true),
                now: now,
                activeGuardSeconds: activeGuardSeconds,
                isCancelled: isCancelled
            )
        case .codexArtifacts:
            (planCodexArtifactUnits(
                canonicalRoot: canonicalRoot,
                now: now,
                activeGuardSeconds: activeGuardSeconds,
                isCancelled: isCancelled
            ), 0)
        case .claudeSessions:
            (planClaudeProjectSessionUnits(
                canonicalProjectsRoot: canonicalRoot,
                now: now,
                activeGuardSeconds: activeGuardSeconds,
                isCancelled: isCancelled
            ), 0)
        case .minimaxSessions:
            (planLeafDirectorySessionUnits(
                canonicalRoot: canonicalRoot,
                now: now,
                activeGuardSeconds: activeGuardSeconds,
                isCancelled: isCancelled
            ), 0)
        case .agentExtensionTasks:
            (planDirectChildDirectoryUnits(
                canonicalRoot: canonicalRoot,
                now: now,
                activeGuardSeconds: activeGuardSeconds,
                isCancelled: isCancelled
            ), 0)
        case .opencodeSessions:
            (planOpenCodeSessionUnits(
                canonicalStorageRoot: canonicalRoot,
                now: now,
                activeGuardSeconds: activeGuardSeconds,
                isCancelled: isCancelled
            ), 0)
        case .codexGeneratedImages, .comfyuiOutputs:
            (planIndependentMediaFileUnits(
                canonicalRoot: canonicalRoot,
                now: now,
                activeGuardSeconds: activeGuardSeconds,
                isCancelled: isCancelled
            ), 0)
        default:
            ([], 0)
        }

        return summarize(units: rawResult.units, pinnedCount: rawResult.pinnedCount, now: now)
    }

    static func disposeMatchingUnits(
        plan: SessionPlan,
        canonicalRoot: URL,
        cutoff: Date,
        now: Date,
        deleteMode: AIStorageDeleteMode = .trash,
        activeGuardSeconds: TimeInterval = AIStorageScanner.activeSessionGuardSeconds,
        preserveRootChildNames: Set<String> = [],
        dispose: (URL) -> Bool
    ) -> AIStorageCleanOutcome {
        let effectiveCutoff = min(cutoff, now.addingTimeInterval(-activeGuardSeconds))
        var removedUnits = 0
        var reclaimedBytes: UInt64 = 0
        var parentDirs: Set<URL> = []

        for unit in plan.units {
            guard !unit.isProtected,
                  unit.bytes > 0,
                  unit.lastActivityAt < effectiveCutoff else {
                continue
            }
            var allTargetsDisposed = true
            var anyDisposed = false
            for target in unit.targets {
                let canonicalTarget = target.resolvingSymlinksInPath().standardizedFileURL
                guard SafeDirectorySweeper.isStrictlyInside(canonicalTarget, base: canonicalRoot) else {
                    allTargetsDisposed = false
                    continue
                }
                if dispose(canonicalTarget) {
                    anyDisposed = true
                    parentDirs.insert(canonicalTarget.deletingLastPathComponent())
                } else {
                    allTargetsDisposed = false
                }
            }
            if anyDisposed {
                removedUnits += 1
                if allTargetsDisposed {
                    reclaimedBytes &+= unit.bytes
                }
            }
        }

        // Prune emptied intermediate date/bucket folders inside `canonicalRoot` (never deleting `canonicalRoot` or preserved dirs)
        let fm = FileManager.default
        let preservedPaths = Set(preserveRootChildNames.map {
            canonicalRoot.appendingPathComponent($0, isDirectory: true).standardizedFileURL.path
        })
        for startDir in parentDirs.sorted(by: { $0.path.count > $1.path.count }) {
            var current = startDir.standardizedFileURL
            while SafeDirectorySweeper.isStrictlyInside(current, base: canonicalRoot) {
                if preservedPaths.contains(current.path) { break }
                if let remaining = try? fm.contentsOfDirectory(atPath: current.path), remaining.isEmpty {
                    guard Darwin.rmdir(current.path) == 0 else { break }
                } else {
                    break
                }
                let next = current.deletingLastPathComponent().standardizedFileURL
                if next.path == current.path { break }
                current = next
            }
        }

        return AIStorageCleanOutcome(
            succeeded: true,
            removedItems: removedUnits,
            reclaimedBytes: reclaimedBytes,
            deleteMode: deleteMode
        )
    }

    // MARK: - 1. Codex Rollouts (`~/.codex/sessions` & `~/.codex/archived_sessions`)

    private struct CodexThreadRecord {
        var lastActivityAt: Date?
        var isPinned: Bool = false
        var hasActiveGoal: Bool = false
    }

    private struct CodexActivityMetadata {
        var byThreadID: [String: CodexThreadRecord] = [:]
        var threadIDByCanonicalPath: [String: String] = [:]
        var threadIDByRolloutStem: [String: String] = [:]
        var spawnAdjacency: [String: Set<String>] = [:]
    }

    private static func planCodexRolloutUnits(
        canonicalRoot: URL,
        codexHome: URL,
        now: Date,
        activeGuardSeconds: TimeInterval,
        isCancelled: (() -> Bool)?
    ) -> (units: [SessionUnit], pinnedCount: Int) {
        let meta = loadCodexActivityMetadata(codexHome: codexHome)
        let activeCutoff = now.addingTimeInterval(-activeGuardSeconds)

        guard let enumerator = FileManager.default.enumerator(
            at: canonicalRoot,
            includingPropertiesForKeys: Array(SafeDirectorySweeper.fileSizeResourceKeys),
            options: []
        ) else {
            return ([], 0)
        }

        struct CandidateRollout {
            let url: URL
            let threadID: String?
            let bytes: UInt64
            let ownActivityAt: Date
            let unreadableTimestamp: Bool
            let directlyPinnedOrGoal: Bool
        }

        var candidates: [CandidateRollout] = []
        var activityByThreadID: [String: Date] = [:]
        var protectedByThreadID: [String: Bool] = [:]
        for (tid, rec) in meta.byThreadID {
            if let act = rec.lastActivityAt {
                activityByThreadID[tid] = act
            }
            if rec.isPinned || rec.hasActiveGoal {
                protectedByThreadID[tid] = true
            }
        }

        var scanned = 0
        for case let entry as URL in enumerator {
            if isCancelled?() == true { return ([], 0) }
            scanned += 1
            if scanned > AIStorageScanner.maxEntriesPerRoot { break }

            guard let vals = try? entry.resourceValues(forKeys: SafeDirectorySweeper.fileSizeResourceKeys) else {
                continue
            }
            if vals.isSymbolicLink == true {
                enumerator.skipDescendants()
                continue
            }
            guard vals.isRegularFile == true else { continue }
            // Skip macOS `.DS_Store` metadata noise
            if entry.lastPathComponent == ".DS_Store" { continue }

            let canonicalFile = entry.resolvingSymlinksInPath().standardizedFileURL
            guard SafeDirectorySweeper.isStrictlyInside(canonicalFile, base: canonicalRoot) else { continue }

            let bytes = SafeDirectorySweeper.reclaimableRegularFileBytes(values: vals)
            let stem = rolloutStem(fromFileName: canonicalFile.lastPathComponent)
            let matchedThreadID = meta.threadIDByCanonicalPath[canonicalFile.path]
                ?? meta.threadIDByRolloutStem[stem]
                ?? extractTrailingUUID(from: stem)

            // Fail-closed: if filesystem `contentModificationDate` cannot be read, treat as `now` & protected!
            let unreadable = (vals.contentModificationDate == nil)
            var ownActivity = vals.contentModificationDate ?? now
            if canonicalFile.pathExtension.lowercased() == "jsonl",
               let tailEventDate = readJSONLTailEventTimestamp(at: canonicalFile),
               tailEventDate > ownActivity {
                ownActivity = tailEventDate
            }
            var pinnedOrGoal = false

            if let tid = matchedThreadID, let rec = meta.byThreadID[tid] {
                if let dbAct = rec.lastActivityAt, dbAct > ownActivity {
                    ownActivity = dbAct
                }
                if rec.isPinned || rec.hasActiveGoal {
                    pinnedOrGoal = true
                }
            }

            if let tid = matchedThreadID {
                if let existing = activityByThreadID[tid] {
                    if ownActivity > existing { activityByThreadID[tid] = ownActivity }
                } else {
                    activityByThreadID[tid] = ownActivity
                }
                if pinnedOrGoal || unreadable {
                    protectedByThreadID[tid] = true
                }
            }

            candidates.append(CandidateRollout(
                url: canonicalFile,
                threadID: matchedThreadID,
                bytes: bytes,
                ownActivityAt: ownActivity,
                unreadableTimestamp: unreadable,
                directlyPinnedOrGoal: pinnedOrGoal
            ))
        }

        // Propagate latest activity & pin/goal protection across connected `thread_spawn_edges` (parent <-> subagent threads)
        var componentActivity: [String: Date] = [:]
        var componentProtected: [String: Bool] = [:]
        var visited: Set<String> = []

        for startID in meta.spawnAdjacency.keys where !visited.contains(startID) {
            var queue = [startID]
            var comp: [String] = []
            visited.insert(startID)
            var maxDate: Date?
            var anyProt = false

            while let curr = queue.popLast() {
                comp.append(curr)
                if let d = activityByThreadID[curr], maxDate == nil || d > maxDate! {
                    maxDate = d
                }
                if protectedByThreadID[curr] == true {
                    anyProt = true
                }
                if let neighbors = meta.spawnAdjacency[curr] {
                    for nxt in neighbors where visited.insert(nxt).inserted {
                        queue.append(nxt)
                    }
                }
            }
            for member in comp {
                if let maxDate { componentActivity[member] = maxDate }
                if anyProt { componentProtected[member] = true }
            }
        }

        var units: [SessionUnit] = []
        units.reserveCapacity(candidates.count)
        var pinnedCount = 0

        for cand in candidates {
            var effectiveActivity = cand.ownActivityAt
            var isPinnedOrGoal = cand.directlyPinnedOrGoal
            if let tid = cand.threadID {
                if let compAct = componentActivity[tid], compAct > effectiveActivity {
                    effectiveActivity = compAct
                }
                if componentProtected[tid] == true {
                    isPinnedOrGoal = true
                }
            }
            if isPinnedOrGoal {
                pinnedCount += 1
            }
            let isProtected = cand.unreadableTimestamp || isPinnedOrGoal || effectiveActivity >= activeCutoff
            units.append(SessionUnit(
                id: cand.url.path,
                targets: [cand.url],
                bytes: cand.bytes,
                largestFileBytes: cand.bytes,
                lastActivityAt: effectiveActivity,
                isProtected: isProtected
            ))
        }

        return (units, pinnedCount)
    }

    private static func loadCodexActivityMetadata(codexHome: URL) -> CodexActivityMetadata {
        var meta = CodexActivityMetadata()
        guard let canonicalCodex = SafeDirectorySweeper.verifiedCanonicalDirectory(codexHome) else {
            return meta
        }
        let fm = FileManager.default

        // 1. Parse `session_index.jsonl` (`{"id": "...", "updated_at": "2026-12-10T..."}`)
        let indexURL = canonicalCodex.appendingPathComponent("session_index.jsonl", isDirectory: false)
        if let vals = try? indexURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
           vals.isSymbolicLink != true,
           vals.isRegularFile == true,
           let size = vals.fileSize, size > 0, size <= 8 * 1_048_576,
           let data = try? Data(contentsOf: indexURL) {
            let text = String(decoding: data, as: UTF8.self)
            for rawLine in text.split(whereSeparator: \.isNewline) {
                guard let obj = (try? JSONSerialization.jsonObject(with: Data(String(rawLine).utf8))) as? [String: Any],
                      let rawID = (obj["id"] as? String)?.lowercased(),
                      !rawID.isEmpty else {
                    continue
                }
                if let updatedStr = obj["updated_at"] as? String,
                   let parsedDate = parseFlexibleISO8601(updatedStr) {
                    var rec = meta.byThreadID[rawID] ?? CodexThreadRecord()
                    if rec.lastActivityAt == nil || parsedDate > rec.lastActivityAt! {
                        rec.lastActivityAt = parsedDate
                    }
                    meta.byThreadID[rawID] = rec
                }
            }
        }

        // 2. Read highest-numbered `state_<N>.sqlite` (`threads` + `thread_spawn_edges`) in strictly read-only mode
        let entries = (try? fm.contentsOfDirectory(
            at: canonicalCodex,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsSubdirectoryDescendants] // Do NOT skip hidden files so `.codex-global-state.sqlite` is visible
        )) ?? []
        if let stateDB = highestVersionedSQLiteFile(in: entries, prefix: "state_") {
            loadCodexStateSQLite(at: stateDB, into: &meta)
        }

        // 3. Read highest-numbered `thread_history_<N>.sqlite` (`thread_turns` + `thread_items` turn/item completion times)
        if let historyDB = highestVersionedSQLiteFile(in: entries, prefix: "thread_history_") {
            loadCodexThreadHistorySQLite(at: historyDB, into: &meta)
        }

        // 4. Read `.codex-global-state.sqlite` (`thread-user-activity-times-v1`, `aeon-last-activity-v1:*`, `unified-sidebar-pinned-order-v1`)
        let globalStateDB = canonicalCodex.appendingPathComponent(".codex-global-state.sqlite", isDirectory: false)
        if fm.fileExists(atPath: globalStateDB.path) {
            loadCodexGlobalStateSQLite(at: globalStateDB, into: &meta)
        }

        // 5. Read highest-numbered `goals_<N>.sqlite` (`thread_goals` where `status != 'complete'`)
        if let goalsDB = highestVersionedSQLiteFile(in: entries, prefix: "goals_") {
            loadCodexGoalsSQLite(at: goalsDB, into: &meta)
        }

        return meta
    }

    private static func highestVersionedSQLiteFile(in entries: [URL], prefix: String) -> URL? {
        var best: (version: Int, url: URL)?
        for url in entries {
            let name = url.lastPathComponent
            guard name.hasPrefix(prefix), name.hasSuffix(".sqlite") else { continue }
            let numStr = String(name.dropFirst(prefix.count).dropLast(".sqlite".count))
            let ver = Int(numStr) ?? 0
            if best == nil || ver > best!.version {
                best = (ver, url)
            }
        }
        return best?.url
    }

    private static func loadCodexStateSQLite(at dbURL: URL, into meta: inout CodexActivityMetadata) {
        var db: OpaquePointer?
        guard sqlite3_open_v2(dbURL.path, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK,
              let db else {
            if let db { sqlite3_close(db) }
            return
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 40)

        let cols = sqliteTableColumns(db: db, table: "threads")
        guard cols.contains("id") else { return }

        let rolloutExpr = cols.contains("rollout_path") ? "rollout_path" : "''"
        let updatedSecExpr = cols.contains("updated_at") ? "COALESCE(updated_at, 0)" : "0"
        let updatedMsExpr = cols.contains("updated_at_ms") ? "COALESCE(updated_at_ms, 0)" : "0"
        let recencySecExpr = cols.contains("recency_at") ? "COALESCE(recency_at, 0)" : "0"
        let recencyMsExpr = cols.contains("recency_at_ms") ? "COALESCE(recency_at_ms, 0)" : "0"
        let pinnedExpr = cols.contains("is_pinned") ? "COALESCE(is_pinned, 0)" : "0"

        let sql = "SELECT id, \(rolloutExpr), \(updatedSecExpr), \(updatedMsExpr), \(recencySecExpr), \(recencyMsExpr), \(pinnedExpr) FROM threads;"
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt {
            defer { sqlite3_finalize(stmt) }
            while sqlite3_step(stmt) == SQLITE_ROW {
                guard let idPtr = sqlite3_column_text(stmt, 0) else { continue }
                let tid = String(cString: idPtr).lowercased()
                guard !tid.isEmpty else { continue }

                var rec = meta.byThreadID[tid] ?? CodexThreadRecord()
                if let rpPtr = sqlite3_column_text(stmt, 1) {
                    let rp = String(cString: rpPtr)
                    if !rp.isEmpty {
                        let canonicalPath = URL(fileURLWithPath: rp).resolvingSymlinksInPath().standardizedFileURL.path
                        meta.threadIDByCanonicalPath[canonicalPath] = tid
                        let stem = rolloutStem(fromFileName: (rp as NSString).lastPathComponent)
                        if !stem.isEmpty {
                            meta.threadIDByRolloutStem[stem] = tid
                        }
                    }
                }
                for colIdx: Int32 in [2, 3, 4, 5] {
                    if let d = normalizeUnixEpoch(sqlite3_column_int64(stmt, colIdx)) {
                        if rec.lastActivityAt == nil || d > rec.lastActivityAt! {
                            rec.lastActivityAt = d
                        }
                    }
                }
                if sqlite3_column_int64(stmt, 6) != 0 {
                    rec.isPinned = true
                }
                meta.byThreadID[tid] = rec
            }
        }

        let edgeCols = sqliteTableColumns(db: db, table: "thread_spawn_edges")
        if edgeCols.contains("parent_thread_id") && edgeCols.contains("child_thread_id") {
            var edgeStmt: OpaquePointer?
            let edgeSQL = "SELECT parent_thread_id, child_thread_id FROM thread_spawn_edges;"
            if sqlite3_prepare_v2(db, edgeSQL, -1, &edgeStmt, nil) == SQLITE_OK, let edgeStmt {
                defer { sqlite3_finalize(edgeStmt) }
                while sqlite3_step(edgeStmt) == SQLITE_ROW {
                    guard let pPtr = sqlite3_column_text(edgeStmt, 0),
                          let cPtr = sqlite3_column_text(edgeStmt, 1) else {
                        continue
                    }
                    let p = String(cString: pPtr).lowercased()
                    let c = String(cString: cPtr).lowercased()
                    guard !p.isEmpty, !c.isEmpty, p != c else { continue }
                    meta.spawnAdjacency[p, default: []].insert(c)
                    meta.spawnAdjacency[c, default: []].insert(p)
                }
            }
        }
    }

    private static func loadCodexThreadHistorySQLite(at dbURL: URL, into meta: inout CodexActivityMetadata) {
        var db: OpaquePointer?
        guard sqlite3_open_v2(dbURL.path, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK,
              let db else {
            if let db { sqlite3_close(db) }
            return
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 40)

        let turnCols = sqliteTableColumns(db: db, table: "thread_turns")
        if turnCols.contains("thread_id") && (turnCols.contains("completed_at") || turnCols.contains("started_at")) {
            let expr = turnCols.contains("completed_at") && turnCols.contains("started_at")
                ? "MAX(COALESCE(completed_at, started_at, 0))"
                : (turnCols.contains("completed_at") ? "MAX(COALESCE(completed_at, 0))" : "MAX(COALESCE(started_at, 0))")
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(db, "SELECT thread_id, \(expr) FROM thread_turns GROUP BY thread_id;", -1, &stmt, nil) == SQLITE_OK,
               let stmt {
                defer { sqlite3_finalize(stmt) }
                while sqlite3_step(stmt) == SQLITE_ROW {
                    guard let idPtr = sqlite3_column_text(stmt, 0),
                          let d = normalizeUnixEpoch(sqlite3_column_int64(stmt, 1)) else { continue }
                    let tid = String(cString: idPtr).lowercased()
                    guard !tid.isEmpty else { continue }
                    var rec = meta.byThreadID[tid] ?? CodexThreadRecord()
                    if rec.lastActivityAt == nil || d > rec.lastActivityAt! {
                        rec.lastActivityAt = d
                    }
                    meta.byThreadID[tid] = rec
                }
            }
        }

        let itemCols = sqliteTableColumns(db: db, table: "thread_items")
        if itemCols.contains("thread_id") && (itemCols.contains("completed_at_ms") || itemCols.contains("created_at_ms")) {
            let expr = itemCols.contains("completed_at_ms") && itemCols.contains("created_at_ms")
                ? "MAX(COALESCE(completed_at_ms, created_at_ms, 0))"
                : (itemCols.contains("completed_at_ms") ? "MAX(COALESCE(completed_at_ms, 0))" : "MAX(COALESCE(created_at_ms, 0))")
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(db, "SELECT thread_id, \(expr) FROM thread_items GROUP BY thread_id;", -1, &stmt, nil) == SQLITE_OK,
               let stmt {
                defer { sqlite3_finalize(stmt) }
                while sqlite3_step(stmt) == SQLITE_ROW {
                    guard let idPtr = sqlite3_column_text(stmt, 0),
                          let d = normalizeUnixEpoch(sqlite3_column_int64(stmt, 1)) else { continue }
                    let tid = String(cString: idPtr).lowercased()
                    guard !tid.isEmpty else { continue }
                    var rec = meta.byThreadID[tid] ?? CodexThreadRecord()
                    if rec.lastActivityAt == nil || d > rec.lastActivityAt! {
                        rec.lastActivityAt = d
                    }
                    meta.byThreadID[tid] = rec
                }
            }
        }
    }

    private static func loadCodexGlobalStateSQLite(at dbURL: URL, into meta: inout CodexActivityMetadata) {
        var db: OpaquePointer?
        guard sqlite3_open_v2(dbURL.path, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK,
              let db else {
            if let db { sqlite3_close(db) }
            return
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 40)

        let cols = sqliteTableColumns(db: db, table: "settings")
        guard cols.contains("key") && cols.contains("value") else { return }

        let sql = """
        SELECT key, value FROM settings
        WHERE key = 'thread-user-activity-times-v1'
           OR key = 'unified-sidebar-pinned-order-v1'
           OR key LIKE 'aeon-last-activity-v1:%';
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return }
        defer { sqlite3_finalize(stmt) }

        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let kPtr = sqlite3_column_text(stmt, 0),
                  let vPtr = sqlite3_column_text(stmt, 1) else {
                continue
            }
            let key = String(cString: kPtr)
            let val = String(cString: vPtr)

            if key == "thread-user-activity-times-v1" {
                guard let dict = (try? JSONSerialization.jsonObject(with: Data(val.utf8))) as? [String: Any] else { continue }
                for (rawKey, rawTS) in dict {
                    guard let tid = extractAnyUUID(from: rawKey) else { continue }
                    let numVal: Int64? = if let n = rawTS as? NSNumber {
                        n.int64Value
                    } else {
                        nil
                    }
                    if let numVal, let d = normalizeUnixEpoch(numVal) {
                        var rec = meta.byThreadID[tid] ?? CodexThreadRecord()
                        if rec.lastActivityAt == nil || d > rec.lastActivityAt! {
                            rec.lastActivityAt = d
                        }
                        meta.byThreadID[tid] = rec
                    }
                }
            } else if key == "unified-sidebar-pinned-order-v1" {
                guard let arr = (try? JSONSerialization.jsonObject(with: Data(val.utf8))) as? [Any] else { continue }
                for elem in arr {
                    if let s = elem as? String, let tid = extractAnyUUID(from: s) {
                        var rec = meta.byThreadID[tid] ?? CodexThreadRecord()
                        rec.isPinned = true
                        meta.byThreadID[tid] = rec
                    }
                }
            } else if key.hasPrefix("aeon-last-activity-v1:") {
                let suffix = String(key.dropFirst("aeon-last-activity-v1:".count))
                guard let tid = extractAnyUUID(from: suffix),
                      let rawInt = Int64(val.trimmingCharacters(in: .whitespacesAndNewlines)),
                      let d = normalizeUnixEpoch(rawInt) else {
                    continue
                }
                var rec = meta.byThreadID[tid] ?? CodexThreadRecord()
                if rec.lastActivityAt == nil || d > rec.lastActivityAt! {
                    rec.lastActivityAt = d
                }
                meta.byThreadID[tid] = rec
            }
        }
    }

    private static func readJSONLTailEventTimestamp(at fileURL: URL) -> Date? {
        guard let handle = try? FileHandle(forReadingFrom: fileURL) else { return nil }
        defer { try? handle.close() }
        guard let endOffset = try? handle.seekToEnd(), endOffset > 0 else { return nil }
        let readLen: UInt64 = min(endOffset, 16_384)
        try? handle.seek(toOffset: endOffset - readLen)
        guard let chunk = try? handle.readToEnd(), !chunk.isEmpty else { return nil }
        let text = String(decoding: chunk, as: UTF8.self)
        for rawLine in text.split(whereSeparator: \.isNewline).reversed() {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("{"), trimmed.hasSuffix("}"),
                  let obj = (try? JSONSerialization.jsonObject(with: Data(String(trimmed).utf8))) as? [String: Any],
                  let tsStr = obj["timestamp"] as? String,
                  let parsed = parseFlexibleISO8601(tsStr) else {
                continue
            }
            return parsed
        }
        return nil
    }

    private static func extractAnyUUID(from text: String) -> String? {
        let chars = Array(text.lowercased())
        guard chars.count >= 36 else { return nil }
        let hyphenOffsets: Set<Int> = [8, 13, 18, 23]
        for start in 0...(chars.count - 36) {
            var ok = true
            for off in 0..<36 {
                let ch = chars[start + off]
                if hyphenOffsets.contains(off) {
                    if ch != "-" { ok = false; break }
                } else if !((ch >= "0" && ch <= "9") || (ch >= "a" && ch <= "f")) {
                    ok = false; break
                }
            }
            if ok {
                return String(chars[start..<(start + 36)])
            }
        }
        return nil
    }

    private static func loadCodexGoalsSQLite(at dbURL: URL, into meta: inout CodexActivityMetadata) {
        var db: OpaquePointer?
        guard sqlite3_open_v2(dbURL.path, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK,
              let db else {
            if let db { sqlite3_close(db) }
            return
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 40)

        let cols = sqliteTableColumns(db: db, table: "thread_goals")
        guard cols.contains("thread_id") && cols.contains("status") else { return }

        var stmt: OpaquePointer?
        let sql = "SELECT thread_id FROM thread_goals WHERE status != 'complete';"
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt {
            defer { sqlite3_finalize(stmt) }
            while sqlite3_step(stmt) == SQLITE_ROW {
                guard let idPtr = sqlite3_column_text(stmt, 0) else { continue }
                let tid = String(cString: idPtr).lowercased()
                guard !tid.isEmpty else { continue }
                var rec = meta.byThreadID[tid] ?? CodexThreadRecord()
                rec.hasActiveGoal = true
                meta.byThreadID[tid] = rec
            }
        }
    }

    private static func sqliteTableColumns(db: OpaquePointer, table: String) -> Set<String> {
        var cols: Set<String> = []
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "PRAGMA table_info(\(table));", -1, &stmt, nil) == SQLITE_OK,
              let stmt else {
            return cols
        }
        defer { sqlite3_finalize(stmt) }
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let namePtr = sqlite3_column_text(stmt, 1) {
                cols.insert(String(cString: namePtr).lowercased())
            }
        }
        return cols
    }

    private static func normalizeUnixEpoch(_ raw: Int64) -> Date? {
        guard raw > 0 else { return nil }
        let seconds = raw >= 10_000_000_000 ? Double(raw) / 1000.0 : Double(raw)
        return Date(timeIntervalSince1970: seconds)
    }

    private static func parseFlexibleISO8601(_ raw: String) -> Date? {
        let frac = ISO8601DateFormatter()
        frac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = frac.date(from: raw) { return d }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return plain.date(from: raw)
    }

    private static func rolloutStem(fromFileName name: String) -> String {
        var s = name
        if s.lowercased().hasSuffix(".zst") {
            s = String(s.dropLast(4))
        }
        if s.lowercased().hasSuffix(".jsonl") {
            s = String(s.dropLast(6))
        }
        return s
    }

    internal static func extractTrailingUUID(from stem: String) -> String? {
        guard stem.count >= 36 else { return nil }
        let tail = String(stem.suffix(36)).lowercased()
        let chars = Array(tail)
        let hyphenIndices: Set<Int> = [8, 13, 18, 23]
        for (idx, ch) in chars.enumerated() {
            if hyphenIndices.contains(idx) {
                if ch != "-" { return nil }
            } else {
                let isHex = (ch >= "0" && ch <= "9") || (ch >= "a" && ch <= "f")
                if !isHex { return nil }
            }
        }
        return tail
    }

    // MARK: - 2. Codex Artifact Sessions (`~/Library/Application Support/Codex/artifact-sessions`)

    /// Strictly skips Codex's internal runtime engine (`runtime-generations`) and socket/receipt store (`store`, `latest`),
    /// targeting ONLY historical exported artifact session folders under `exports/<hash>/` (or direct non-runtime session dirs).
    private static let codexArtifactProtectedNames: Set<String> = [
        "runtime-generations", "runtime", "store", "latest",
    ]

    private static func planCodexArtifactUnits(
        canonicalRoot: URL,
        now: Date,
        activeGuardSeconds: TimeInterval,
        isCancelled: (() -> Bool)?
    ) -> [SessionUnit] {
        let fm = FileManager.default
        let activeCutoff = now.addingTimeInterval(-activeGuardSeconds)
        guard let topEntries = try? fm.contentsOfDirectory(
            at: canonicalRoot,
            includingPropertiesForKeys: Array(SafeDirectorySweeper.fileSizeResourceKeys),
            options: [.skipsSubdirectoryDescendants]
        ) else {
            return []
        }

        var units: [SessionUnit] = []
        for entry in topEntries {
            if isCancelled?() == true { return units }
            let name = entry.lastPathComponent
            if name == ".DS_Store" || name.hasPrefix(".") || codexArtifactProtectedNames.contains(name.lowercased()) {
                continue
            }
            guard let vals = try? entry.resourceValues(forKeys: SafeDirectorySweeper.fileSizeResourceKeys),
                  vals.isSymbolicLink != true else {
                continue
            }
            let canonicalEntry = entry.resolvingSymlinksInPath().standardizedFileURL
            guard SafeDirectorySweeper.isStrictlyInside(canonicalEntry, base: canonicalRoot) else { continue }

            if vals.isDirectory == true {
                if name == "exports" {
                    let rawExports = planDirectChildDirectoryUnits(
                        canonicalRoot: canonicalEntry,
                        now: now,
                        activeGuardSeconds: activeGuardSeconds,
                        isCancelled: isCancelled
                    )
                    units.append(contentsOf: rawExports.filter { unit in
                        guard let first = unit.targets.first else { return false }
                        return !codexArtifactProtectedNames.contains(first.lastPathComponent.lowercased())
                    })
                } else if let unit = buildAtomicDirectoryUnit(
                    directory: canonicalEntry,
                    now: now,
                    activeCutoff: activeCutoff,
                    isCancelled: isCancelled
                ) {
                    units.append(unit)
                }
            } else if vals.isRegularFile == true {
                let bytes = SafeDirectorySweeper.reclaimableRegularFileBytes(values: vals)
                let mod = vals.contentModificationDate ?? now
                let unreadable = (vals.contentModificationDate == nil)
                units.append(SessionUnit(
                    id: canonicalEntry.path,
                    targets: [canonicalEntry],
                    bytes: bytes,
                    largestFileBytes: bytes,
                    lastActivityAt: mod,
                    isProtected: unreadable || mod >= activeCutoff
                ))
            }
        }
        return units
    }

    // MARK: - 3. Claude Code Transcripts (`~/.claude/projects/<proj>/<session>.jsonl` + `<session>/`, Protecting `memory/`)

    private static let claudeProtectedNames: Set<String> = [
        "memory", "claude.md", "memory.md", "settings.json", "settings.local.json", "sessions-index.json",
    ]

    private static func planClaudeProjectSessionUnits(
        canonicalProjectsRoot: URL,
        now: Date,
        activeGuardSeconds: TimeInterval,
        isCancelled: (() -> Bool)?
    ) -> [SessionUnit] {
        let fm = FileManager.default
        let activeCutoff = now.addingTimeInterval(-activeGuardSeconds)
        guard let projectDirs = try? fm.contentsOfDirectory(
            at: canonicalProjectsRoot,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: [.skipsSubdirectoryDescendants]
        ) else {
            return []
        }

        var units: [SessionUnit] = []
        for projDir in projectDirs {
            if isCancelled?() == true { return units }
            guard let pVals = try? projDir.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                  pVals.isSymbolicLink != true,
                  pVals.isDirectory == true,
                  let canonicalProj = SafeDirectorySweeper.verifiedCanonicalDirectory(projDir),
                  SafeDirectorySweeper.isStrictlyInside(canonicalProj, base: canonicalProjectsRoot),
                  let children = try? fm.contentsOfDirectory(
                      at: canonicalProj,
                      includingPropertiesForKeys: Array(SafeDirectorySweeper.fileSizeResourceKeys),
                      options: [.skipsSubdirectoryDescendants]
                  ) else {
                continue
            }

            struct PartialClaudeSession {
                var jsonlFile: (url: URL, bytes: UInt64, mod: Date, unreadable: Bool)?
                var companionDir: (url: URL, bytes: UInt64, largest: UInt64, newestMod: Date, unreadable: Bool)?
            }

            var bySessionKey: [String: PartialClaudeSession] = [:]
            for child in children {
                if isCancelled?() == true { return units }
                let name = child.lastPathComponent
                let lower = name.lowercased()
                if name.hasPrefix(".") || claudeProtectedNames.contains(lower) {
                    continue
                }
                guard let cVals = try? child.resourceValues(forKeys: SafeDirectorySweeper.fileSizeResourceKeys),
                      cVals.isSymbolicLink != true else {
                    continue
                }
                let canonicalChild = child.resolvingSymlinksInPath().standardizedFileURL
                guard SafeDirectorySweeper.isStrictlyInside(canonicalChild, base: canonicalProj) else { continue }

                if cVals.isRegularFile == true && lower.hasSuffix(".jsonl") {
                    let key = String(name.dropLast(".jsonl".count))
                    guard !key.isEmpty, !claudeProtectedNames.contains(key.lowercased()) else { continue }
                    let bytes = SafeDirectorySweeper.reclaimableRegularFileBytes(values: cVals)
                    var entry = bySessionKey[key] ?? PartialClaudeSession()
                    entry.jsonlFile = (
                        canonicalChild,
                        bytes,
                        cVals.contentModificationDate ?? now,
                        cVals.contentModificationDate == nil
                    )
                    bySessionKey[key] = entry
                } else if cVals.isDirectory == true {
                    // Companion session directory `<session-id>/` (`subagents/`, `tool-results/`, etc.)
                    guard let dirAgg = aggregateDirectoryTree(canonicalChild, now: now, isCancelled: isCancelled),
                          dirAgg.fileCount > 0 else {
                        continue
                    }
                    var entry = bySessionKey[name] ?? PartialClaudeSession()
                    entry.companionDir = (
                        canonicalChild,
                        dirAgg.totalBytes,
                        dirAgg.largestFileBytes,
                        dirAgg.newestModifiedAt,
                        dirAgg.hadUnreadableTimestamp
                    )
                    bySessionKey[name] = entry
                }
            }

            for (sessionKey, part) in bySessionKey {
                // Only treat a standalone directory (without `<key>.jsonl`) as a session unit if `<key>` is a UUID
                // so future non-session directories inside `~/.claude/projects/<proj>/` are never touched.
                if part.jsonlFile == nil && extractTrailingUUID(from: sessionKey) == nil {
                    continue
                }

                var targets: [URL] = []
                var totalBytes: UInt64 = 0
                var largest: UInt64 = 0
                var latestActivity: Date = .distantPast
                var unreadable = false

                if let jf = part.jsonlFile {
                    targets.append(jf.url)
                    totalBytes &+= jf.bytes
                    largest = max(largest, jf.bytes)
                    latestActivity = max(latestActivity, jf.mod)
                    if jf.unreadable { unreadable = true }
                }
                if let cd = part.companionDir {
                    targets.append(cd.url)
                    totalBytes &+= cd.bytes
                    largest = max(largest, cd.largest)
                    latestActivity = max(latestActivity, cd.newestMod)
                    if cd.unreadable { unreadable = true }
                }
                guard !targets.isEmpty, totalBytes > 0 else { continue }

                units.append(SessionUnit(
                    id: "\(canonicalProj.lastPathComponent)/\(sessionKey)",
                    targets: targets,
                    bytes: totalBytes,
                    largestFileBytes: largest,
                    lastActivityAt: latestActivity,
                    isProtected: unreadable || latestActivity >= activeCutoff
                ))
            }
        }
        return units
    }

    // MARK: - 4. OpenCode Session Storage (`~/.local/share/opencode/storage`)

    private static func planOpenCodeSessionUnits(
        canonicalStorageRoot: URL,
        now: Date,
        activeGuardSeconds: TimeInterval,
        isCancelled: (() -> Bool)?
    ) -> [SessionUnit] {
        let fm = FileManager.default
        let activeCutoff = now.addingTimeInterval(-activeGuardSeconds)

        let sessionDir = canonicalStorageRoot.appendingPathComponent("session", isDirectory: true)
        let diffDir = canonicalStorageRoot.appendingPathComponent("session_diff", isDirectory: true)
        let messageDir = canonicalStorageRoot.appendingPathComponent("message", isDirectory: true)
        let partDir = canonicalStorageRoot.appendingPathComponent("part", isDirectory: true)

        let hasStructuredLayout = fm.fileExists(atPath: sessionDir.path)
            || fm.fileExists(atPath: messageDir.path)
            || fm.fileExists(atPath: partDir.path)

        guard hasStructuredLayout else {
            return planLeafDirectorySessionUnits(
                canonicalRoot: canonicalStorageRoot,
                excludingTopLevelDirs: ["project"],
                now: now,
                activeGuardSeconds: activeGuardSeconds,
                isCancelled: isCancelled
            )
        }

        struct OpenCodePartial {
            var targets: [URL] = []
            var bytes: UInt64 = 0
            var largestFileBytes: UInt64 = 0
            var lastActivityAt: Date = .distantPast
            var unreadable: Bool = false

            mutating func absorbFile(_ url: URL, vals: URLResourceValues, now: Date) {
                let b = SafeDirectorySweeper.reclaimableRegularFileBytes(values: vals)
                targets.append(url)
                bytes &+= b
                largestFileBytes = max(largestFileBytes, b)
                if let m = vals.contentModificationDate {
                    lastActivityAt = max(lastActivityAt, m)
                } else {
                    lastActivityAt = max(lastActivityAt, now)
                    unreadable = true
                }
            }

            mutating func absorbDir(_ url: URL, agg: DirectoryTreeAggregate) {
                targets.append(url)
                bytes &+= agg.totalBytes
                largestFileBytes = max(largestFileBytes, agg.largestFileBytes)
                lastActivityAt = max(lastActivityAt, agg.newestModifiedAt)
                if agg.hadUnreadableTimestamp {
                    unreadable = true
                }
            }
        }

        var bySessionID: [String: OpenCodePartial] = [:]
        var messageIDToSessionID: [String: String] = [:]

        // (a) `session/<project>/<ses_id>.json`
        if let canonicalSession = SafeDirectorySweeper.verifiedCanonicalDirectory(sessionDir),
           let enumerator = fm.enumerator(
               at: canonicalSession,
               includingPropertiesForKeys: Array(SafeDirectorySweeper.fileSizeResourceKeys),
               options: []
           ) {
            for case let entry as URL in enumerator {
                if isCancelled?() == true { return [] }
                guard let vals = try? entry.resourceValues(forKeys: SafeDirectorySweeper.fileSizeResourceKeys) else { continue }
                if vals.isSymbolicLink == true { enumerator.skipDescendants(); continue }
                guard vals.isRegularFile == true, entry.pathExtension.lowercased() == "json" else { continue }
                let canonicalFile = entry.resolvingSymlinksInPath().standardizedFileURL
                guard SafeDirectorySweeper.isStrictlyInside(canonicalFile, base: canonicalSession) else { continue }
                let sesID = canonicalFile.deletingPathExtension().lastPathComponent
                guard !sesID.isEmpty else { continue }
                bySessionID[sesID, default: OpenCodePartial()].absorbFile(canonicalFile, vals: vals, now: now)
            }
        }

        // (b) `session_diff/<ses_id>.json`
        if let canonicalDiff = SafeDirectorySweeper.verifiedCanonicalDirectory(diffDir),
           let entries = try? fm.contentsOfDirectory(
               at: canonicalDiff,
               includingPropertiesForKeys: Array(SafeDirectorySweeper.fileSizeResourceKeys),
               options: [.skipsSubdirectoryDescendants]
           ) {
            for entry in entries {
                if isCancelled?() == true { return [] }
                guard let vals = try? entry.resourceValues(forKeys: SafeDirectorySweeper.fileSizeResourceKeys),
                      vals.isSymbolicLink != true,
                      vals.isRegularFile == true else { continue }
                let canonicalFile = entry.resolvingSymlinksInPath().standardizedFileURL
                guard SafeDirectorySweeper.isStrictlyInside(canonicalFile, base: canonicalDiff) else { continue }
                let sesID = canonicalFile.deletingPathExtension().lastPathComponent
                guard !sesID.isEmpty else { continue }
                bySessionID[sesID, default: OpenCodePartial()].absorbFile(canonicalFile, vals: vals, now: now)
            }
        }

        // (c) `message/<ses_id>/<msg_id>.json`
        if let canonicalMsgRoot = SafeDirectorySweeper.verifiedCanonicalDirectory(messageDir),
           let sesDirs = try? fm.contentsOfDirectory(
               at: canonicalMsgRoot,
               includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
               options: [.skipsSubdirectoryDescendants]
           ) {
            for sesFolder in sesDirs {
                if isCancelled?() == true { return [] }
                guard let sVals = try? sesFolder.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                      sVals.isSymbolicLink != true,
                      sVals.isDirectory == true,
                      let canonicalSesFolder = SafeDirectorySweeper.verifiedCanonicalDirectory(sesFolder),
                      SafeDirectorySweeper.isStrictlyInside(canonicalSesFolder, base: canonicalMsgRoot) else {
                    continue
                }
                let sesID = canonicalSesFolder.lastPathComponent
                if let msgFiles = try? fm.contentsOfDirectory(at: canonicalSesFolder, includingPropertiesForKeys: nil, options: [.skipsSubdirectoryDescendants]) {
                    for mf in msgFiles where mf.pathExtension.lowercased() == "json" {
                        let msgID = mf.deletingPathExtension().lastPathComponent
                        if !msgID.isEmpty {
                            messageIDToSessionID[msgID] = sesID
                        }
                    }
                }
                if let agg = aggregateDirectoryTree(canonicalSesFolder, now: now, isCancelled: isCancelled), agg.fileCount > 0 {
                    bySessionID[sesID, default: OpenCodePartial()].absorbDir(canonicalSesFolder, agg: agg)
                }
            }
        }

        // (d) `part/<msg_id>/<part_id>.json` (linked back to owning `<ses_id>` so early parts inherit latest session activity!)
        var orphanUnits: [SessionUnit] = []
        if let canonicalPartRoot = SafeDirectorySweeper.verifiedCanonicalDirectory(partDir),
           let partBuckets = try? fm.contentsOfDirectory(
               at: canonicalPartRoot,
               includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
               options: [.skipsSubdirectoryDescendants]
           ) {
            for bucket in partBuckets {
                if isCancelled?() == true { return [] }
                guard let bVals = try? bucket.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                      bVals.isSymbolicLink != true,
                      bVals.isDirectory == true,
                      let canonicalBucket = SafeDirectorySweeper.verifiedCanonicalDirectory(bucket),
                      SafeDirectorySweeper.isStrictlyInside(canonicalBucket, base: canonicalPartRoot),
                      let agg = aggregateDirectoryTree(canonicalBucket, now: now, isCancelled: isCancelled),
                      agg.fileCount > 0 else {
                    continue
                }
                let bucketKey = canonicalBucket.lastPathComponent
                if let owningSesID = messageIDToSessionID[bucketKey] ?? (bySessionID[bucketKey] != nil ? bucketKey : nil) {
                    bySessionID[owningSesID, default: OpenCodePartial()].absorbDir(canonicalBucket, agg: agg)
                } else {
                    orphanUnits.append(SessionUnit(
                        id: canonicalBucket.path,
                        targets: [canonicalBucket],
                        bytes: agg.totalBytes,
                        largestFileBytes: agg.largestFileBytes,
                        lastActivityAt: agg.newestModifiedAt,
                        isProtected: agg.hadUnreadableTimestamp || agg.newestModifiedAt >= activeCutoff
                    ))
                }
            }
        }

        var units: [SessionUnit] = orphanUnits
        for (sesID, part) in bySessionID where !part.targets.isEmpty && part.bytes > 0 {
            units.append(SessionUnit(
                id: sesID,
                targets: part.targets,
                bytes: part.bytes,
                largestFileBytes: part.largestFileBytes,
                lastActivityAt: part.lastActivityAt,
                isProtected: part.unreadable || part.lastActivityAt >= activeCutoff
            ))
        }
        return units
    }

    // MARK: - 5. Atomic Directory & Media Helpers (MiniMax, Cline/Roo Tasks, ComfyUI, Codex Images)

    private static func planDirectChildDirectoryUnits(
        canonicalRoot: URL,
        now: Date,
        activeGuardSeconds: TimeInterval,
        isCancelled: (() -> Bool)?
    ) -> [SessionUnit] {
        let fm = FileManager.default
        let activeCutoff = now.addingTimeInterval(-activeGuardSeconds)
        guard let children = try? fm.contentsOfDirectory(
            at: canonicalRoot,
            includingPropertiesForKeys: Array(SafeDirectorySweeper.fileSizeResourceKeys),
            options: [.skipsSubdirectoryDescendants]
        ) else {
            return []
        }

        var units: [SessionUnit] = []
        for child in children {
            if isCancelled?() == true { return units }
            if child.lastPathComponent == ".DS_Store" { continue }
            guard let vals = try? child.resourceValues(forKeys: SafeDirectorySweeper.fileSizeResourceKeys),
                  vals.isSymbolicLink != true else {
                continue
            }
            let canonicalChild = child.resolvingSymlinksInPath().standardizedFileURL
            guard SafeDirectorySweeper.isStrictlyInside(canonicalChild, base: canonicalRoot) else { continue }

            if vals.isDirectory == true {
                if let unit = buildAtomicDirectoryUnit(
                    directory: canonicalChild,
                    now: now,
                    activeCutoff: activeCutoff,
                    isCancelled: isCancelled
                ) {
                    units.append(unit)
                }
            } else if vals.isRegularFile == true {
                let bytes = SafeDirectorySweeper.reclaimableRegularFileBytes(values: vals)
                let mod = vals.contentModificationDate ?? now
                let unreadable = (vals.contentModificationDate == nil)
                units.append(SessionUnit(
                    id: canonicalChild.path,
                    targets: [canonicalChild],
                    bytes: bytes,
                    largestFileBytes: bytes,
                    lastActivityAt: mod,
                    isProtected: unreadable || mod >= activeCutoff
                ))
            }
        }
        return units
    }

    /// Recursively descends intermediate date/bucket folders (`2026/12/05/`) until hitting a directory that directly
    /// contains session files (e.g. `manifest.json` + `messages.jsonl`), treating that directory as ONE atomic unit.
    private static func planLeafDirectorySessionUnits(
        canonicalRoot: URL,
        excludingTopLevelDirs: Set<String> = [],
        now: Date,
        activeGuardSeconds: TimeInterval,
        isCancelled: (() -> Bool)?
    ) -> [SessionUnit] {
        let fm = FileManager.default
        let activeCutoff = now.addingTimeInterval(-activeGuardSeconds)
        var units: [SessionUnit] = []

        func walk(_ dir: URL, depth: Int) {
            if isCancelled?() == true || depth > 8 { return }
            guard let children = try? fm.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: Array(SafeDirectorySweeper.fileSizeResourceKeys),
                options: [.skipsSubdirectoryDescendants]
            ) else {
                return
            }

            var subdirs: [URL] = []
            var regularFiles: [(url: URL, vals: URLResourceValues)] = []

            for child in children {
                let name = child.lastPathComponent
                if name == ".DS_Store" { continue }
                if depth == 0 && excludingTopLevelDirs.contains(name) { continue }
                guard let vals = try? child.resourceValues(forKeys: SafeDirectorySweeper.fileSizeResourceKeys),
                      vals.isSymbolicLink != true else {
                    continue
                }
                let canonicalChild = child.resolvingSymlinksInPath().standardizedFileURL
                guard SafeDirectorySweeper.isStrictlyInside(canonicalChild, base: canonicalRoot) else { continue }
                if vals.isDirectory == true {
                    subdirs.append(canonicalChild)
                } else if vals.isRegularFile == true {
                    regularFiles.append((canonicalChild, vals))
                }
            }

            // If `dir` is a true session folder (not the root and not a pure numeric `YYYY`/`MM`/`DD` date bucket)
            // and contains files, treat the entire `dir` subtree as ONE atomic session unit!
            if depth > 0 && !regularFiles.isEmpty && !isNumericDateBucketName(dir.lastPathComponent) {
                if let unit = buildAtomicDirectoryUnit(
                    directory: dir,
                    now: now,
                    activeCutoff: activeCutoff,
                    isCancelled: isCancelled
                ) {
                    units.append(unit)
                }
                return
            }

            // Loose regular files at root or inside `YYYY/MM/DD` date buckets become individual file units
            for rf in regularFiles {
                let bytes = SafeDirectorySweeper.reclaimableRegularFileBytes(values: rf.vals)
                let mod = rf.vals.contentModificationDate ?? now
                let unreadable = (rf.vals.contentModificationDate == nil)
                units.append(SessionUnit(
                    id: rf.url.path,
                    targets: [rf.url],
                    bytes: bytes,
                    largestFileBytes: bytes,
                    lastActivityAt: mod,
                    isProtected: unreadable || mod >= activeCutoff
                ))
            }

            for sub in subdirs {
                walk(sub, depth: depth + 1)
            }
        }

        walk(canonicalRoot, depth: 0)
        return units
    }

    /// Returns `true` for pure calendar bucket folder names like `"2026"`, `"12"`, `"05"`, or `"2026-12-05"`,
    /// while returning `false` for session directories like `"08-34-29-512-session_abc"` or UUIDs (`>= 32` chars).
    private static func isNumericDateBucketName(_ name: String) -> Bool {
        guard !name.isEmpty, name.count <= 10 else { return false }
        return name.allSatisfy { $0.isNumber || $0 == "-" }
    }

    private static func planIndependentMediaFileUnits(
        canonicalRoot: URL,
        now: Date,
        activeGuardSeconds: TimeInterval,
        isCancelled: (() -> Bool)?
    ) -> [SessionUnit] {
        let activeCutoff = now.addingTimeInterval(-activeGuardSeconds)
        guard let enumerator = FileManager.default.enumerator(
            at: canonicalRoot,
            includingPropertiesForKeys: Array(SafeDirectorySweeper.fileSizeResourceKeys),
            options: []
        ) else {
            return []
        }

        var units: [SessionUnit] = []
        var scanned = 0
        for case let entry as URL in enumerator {
            if isCancelled?() == true { return units }
            scanned += 1
            if scanned > AIStorageScanner.maxEntriesPerRoot { break }
            if entry.lastPathComponent == ".DS_Store" { continue }

            guard let vals = try? entry.resourceValues(forKeys: SafeDirectorySweeper.fileSizeResourceKeys) else {
                continue
            }
            if vals.isSymbolicLink == true {
                enumerator.skipDescendants()
                continue
            }
            guard vals.isRegularFile == true else { continue }
            let canonicalFile = entry.resolvingSymlinksInPath().standardizedFileURL
            guard SafeDirectorySweeper.isStrictlyInside(canonicalFile, base: canonicalRoot) else { continue }

            let bytes = SafeDirectorySweeper.reclaimableRegularFileBytes(values: vals)
            let mod = vals.contentModificationDate ?? now
            let unreadable = (vals.contentModificationDate == nil)
            units.append(SessionUnit(
                id: canonicalFile.path,
                targets: [canonicalFile],
                bytes: bytes,
                largestFileBytes: bytes,
                lastActivityAt: mod,
                isProtected: unreadable || mod >= activeCutoff
            ))
        }
        return units
    }

    private struct DirectoryTreeAggregate {
        var totalBytes: UInt64 = 0
        var fileCount: Int = 0
        var largestFileBytes: UInt64 = 0
        var newestModifiedAt: Date = .distantPast
        var hadUnreadableTimestamp: Bool = false
    }

    private static func aggregateDirectoryTree(
        _ directory: URL,
        now: Date,
        isCancelled: (() -> Bool)?
    ) -> DirectoryTreeAggregate? {
        guard let enumerator = FileManager.default.enumerator(
            at: directory,
            includingPropertiesForKeys: Array(SafeDirectorySweeper.fileSizeResourceKeys),
            options: []
        ) else {
            return nil
        }

        var agg = DirectoryTreeAggregate()
        var scanned = 0
        for case let entry as URL in enumerator {
            if isCancelled?() == true { return nil }
            scanned += 1
            if scanned > AIStorageScanner.maxEntriesPerRoot { break }
            if entry.lastPathComponent == ".DS_Store" { continue }

            guard let vals = try? entry.resourceValues(forKeys: SafeDirectorySweeper.fileSizeResourceKeys) else {
                continue
            }
            if vals.isSymbolicLink == true {
                enumerator.skipDescendants()
                continue
            }
            guard vals.isRegularFile == true else { continue }

            let bytes = SafeDirectorySweeper.reclaimableRegularFileBytes(values: vals)
            agg.totalBytes &+= bytes
            agg.fileCount += 1
            agg.largestFileBytes = max(agg.largestFileBytes, bytes)
            if let mod = vals.contentModificationDate {
                agg.newestModifiedAt = max(agg.newestModifiedAt, mod)
            } else {
                agg.newestModifiedAt = max(agg.newestModifiedAt, now)
                agg.hadUnreadableTimestamp = true
            }
        }
        return agg
    }

    private static func buildAtomicDirectoryUnit(
        directory: URL,
        now: Date,
        activeCutoff: Date,
        isCancelled: (() -> Bool)?
    ) -> SessionUnit? {
        guard let agg = aggregateDirectoryTree(directory, now: now, isCancelled: isCancelled),
              agg.fileCount > 0,
              agg.totalBytes > 0 else {
            return nil
        }
        return SessionUnit(
            id: directory.path,
            targets: [directory],
            bytes: agg.totalBytes,
            largestFileBytes: agg.largestFileBytes,
            lastActivityAt: agg.newestModifiedAt,
            isProtected: agg.hadUnreadableTimestamp || agg.newestModifiedAt >= activeCutoff
        )
    }

    private static func summarize(units: [SessionUnit], pinnedCount: Int, now: Date) -> SessionPlan {
        var out = SessionPlan()
        out.units = units
        out.pinnedOrGoalProtectedCount = pinnedCount
        let cutoff7d = now.addingTimeInterval(-7.0 * 86_400.0)
        let cutoff30d = now.addingTimeInterval(-30.0 * 86_400.0)

        for unit in units where unit.bytes > 0 {
            out.totalBytes &+= unit.bytes
            out.totalUnitCount += 1
            out.largestFileBytes = max(out.largestFileBytes, unit.largestFileBytes)
            if unit.bytes >= 100 * 1_048_576 {
                out.giantUnitCount += 1
            }
            if out.newestActivityAt == nil || unit.lastActivityAt > out.newestActivityAt! {
                out.newestActivityAt = unit.lastActivityAt
            }
            guard !unit.isProtected else { continue }
            if unit.lastActivityAt < cutoff7d {
                out.bytesOlderThan7Days &+= unit.bytes
            }
            if unit.lastActivityAt < cutoff30d {
                out.bytesOlderThan30Days &+= unit.bytes
            }
        }
        return out
    }
}
