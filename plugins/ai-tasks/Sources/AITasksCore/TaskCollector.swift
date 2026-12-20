import Darwin
import Foundation

/// Reads the process table and local read-only status indexes directly via Darwin kernel
/// syscalls (`sysctl` + `libproc`) with zero subprocess forks (`/bin/ps`, `/usr/sbin/lsof`,
/// or `/usr/bin/sqlite3`). Working directory names come from `PROC_PIDVNODEPATHINFO` and
/// are reduced to their last component. Commands, full paths, prompts, and project files
/// are never retained.
protocol AgentProcessCollecting: AnyObject, Sendable {
    func collect(showProject: Bool) -> AITaskSnapshot?
}

final class AgentProcessCollector: AgentProcessCollecting, @unchecked Sendable {
    private struct ProcessIdentityKey: Hashable {
        let pid: Int32
        let startSec: Int
        let startUsec: Int32
        let commHash: UInt64
    }

    private struct ProcessMatchFlags: OptionSet {
        let rawValue: UInt16
        static let mightMatch         = ProcessMatchFlags(rawValue: 1 << 0)
        static let antigravityDesktop = ProcessMatchFlags(rawValue: 1 << 1)
        static let antigravityHost    = ProcessMatchFlags(rawValue: 1 << 2)
        static let codexHost          = ProcessMatchFlags(rawValue: 1 << 3)
        static let zcodeHost          = ProcessMatchFlags(rawValue: 1 << 4)
        static let workbuddyHost      = ProcessMatchFlags(rawValue: 1 << 5)
        static let opencodeHost       = ProcessMatchFlags(rawValue: 1 << 6)
        static let minimaxHost        = ProcessMatchFlags(rawValue: 1 << 7)
        static let hermesHost         = ProcessMatchFlags(rawValue: 1 << 8)
        static let claudeHost         = ProcessMatchFlags(rawValue: 1 << 9)
    }

    private struct CachedProcessMeta {
        let childTool: String?
        let identity: AgentIdentity?
        let flags: ProcessMatchFlags
    }

    private struct CPUSample {
        let key: ProcessIdentityKey
        let cpuNanos: UInt64
        let wallNanos: UInt64
    }

    private struct RUsageSample {
        let key: ProcessIdentityKey
        let logicalWrites: UInt64
        let diskWrites: UInt64
        let wakeups: UInt64
        let childCPUNanos: UInt64
        let wallNanos: UInt64
    }

    private struct HostStarts {
        var antigravityDesktopOpen = false
        var antigravityMaxElapsed: Int?
        var codexMaxElapsed: Int?
        var zcodeMaxElapsed: Int?
        var workbuddyMaxElapsed: Int?
        var opencodeMaxElapsed: Int?
        var minimaxMaxElapsed: Int?
        var hermesMaxElapsed: Int?

        var hasAnyHost: Bool {
            antigravityDesktopOpen
                || antigravityMaxElapsed != nil
                || codexMaxElapsed != nil
                || zcodeMaxElapsed != nil
                || workbuddyMaxElapsed != nil
                || opencodeMaxElapsed != nil
                || minimaxMaxElapsed != nil
                || hermesMaxElapsed != nil
        }

        mutating func record(_ elapsed: Int, flags: ProcessMatchFlags) {
            if flags.contains(.antigravityDesktop) { antigravityDesktopOpen = true }
            if flags.contains(.antigravityHost) { antigravityMaxElapsed = max(antigravityMaxElapsed ?? -1, elapsed) }
            if flags.contains(.codexHost) { codexMaxElapsed = max(codexMaxElapsed ?? -1, elapsed) }
            if flags.contains(.zcodeHost) { zcodeMaxElapsed = max(zcodeMaxElapsed ?? -1, elapsed) }
            if flags.contains(.workbuddyHost) { workbuddyMaxElapsed = max(workbuddyMaxElapsed ?? -1, elapsed) }
            if flags.contains(.opencodeHost) { opencodeMaxElapsed = max(opencodeMaxElapsed ?? -1, elapsed) }
            if flags.contains(.minimaxHost) { minimaxMaxElapsed = max(minimaxMaxElapsed ?? -1, elapsed) }
            if flags.contains(.hermesHost) { hermesMaxElapsed = max(hermesMaxElapsed ?? -1, elapsed) }
        }
    }

    private struct ProcessQuickInfo {
        let pid: Int32
        let elapsedSeconds: Int
        let stat: Int8
        let pctcpu: UInt32
        let command: String
    }

    private static let sleepResetThresholdNanos: UInt64 = 15_000_000_000

    private static let timebaseRatio: (numer: UInt64, denom: UInt64) = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return (UInt64(max(info.numer, 1)), UInt64(max(info.denom, 1)))
    }()

    private let homePath: String
    private let selfPID: Int32
    private let currentUID: uid_t = getuid()
    private let lock = NSLock()
    private var metaCache: [Int32: (key: ProcessIdentityKey, meta: CachedProcessMeta)] = [:]
    private var cpuSamples: [Int32: CPUSample] = [:]
    private var rusageSamples: [Int32: RUsageSample] = [:]
    private struct ProgressKey: Hashable {
        let source: String
        let id: String
        let startedAt: Date?
    }
    private var observedProgress: [ProgressKey: ProgressRecord] = [:]
    private var lastWallNanos: UInt64 = 0
    private var kinfoScratch: [kinfo_proc] = []
    private var procArgsScratch = [UInt8](repeating: 0, count: 32_768)

    init(homePath: String = NSHomeDirectory(), selfPID: Int32 = ProcessInfo.processInfo.processIdentifier) {
        self.homePath = homePath
        self.selfPID = selfPID
    }

    func collect(showProject: Bool) -> AITaskSnapshot? {
        let now = Date()
        guard let listed = collectDarwinProcesses(now: now) else {
            return nil
        }

        let tasks = TaskSession.assemble(
            processes: listed.candidateProcesses,
            identities: listed.identities,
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
                resident: task.resident,
                facts: task.facts,
                indexed: task.indexed
            )
        }

        let hostStarts = listed.hostStarts
        let antigravityHostStart = hostStarts.antigravityMaxElapsed.map { now.addingTimeInterval(-Double($0)) }
        let antigravitySessions = hostStarts.antigravityDesktopOpen ? AntigravitySessionStore.load(home: homePath) : nil
        let antigravityProgress = recordObservedProgress(antigravitySessions, source: "AntiGravity", now: now)
        let merged = TaskSession.applyingAntigravitySessions(
            tasks: named,
            sessions: antigravitySessions,
            now: now,
            hostEarliestStartedAt: antigravityHostStart,
            showProject: showProject,
            observedProgress: antigravityProgress
        )

        let codexHostStart = hostStarts.codexMaxElapsed.map { now.addingTimeInterval(-Double($0)) }
        let codexSessions = codexHostStart != nil ? CodexSessionStore.load(home: homePath, now: now) : nil
        let codexProgress = recordObservedProgress(codexSessions, source: "Codex", now: now)
        let withCodex = TaskSession.applyingCodexSessions(
            tasks: merged,
            sessions: codexSessions,
            now: now,
            hostEarliestStartedAt: codexHostStart,
            showProject: showProject,
            observedProgress: codexProgress
        )

        let indexed = applyIndexedSessions(
            tasks: withCodex,
            hostStarts: hostStarts,
            livePIDs: listed.livePIDs,
            now: now,
            showProject: showProject
        )
        let hasOpenHosts = hostStarts.hasAnyHost || !listed.candidateProcesses.isEmpty
        return AITaskSnapshot(collectedAt: now, tasks: indexed, hasOpenAIHosts: hasOpenHosts)
    }

    func recordObservedProgress(_ sessions: [IndexedSession]?, source: String, now: Date) -> [String: Date] {
        guard let sessions, !sessions.isEmpty else { return [:] }
        return lock.withLock {
            var dates: [String: Date] = [:]
            for session in sessions {
                let key = ProgressKey(source: source, id: session.id, startedAt: session.startedAt)
                let record = ProgressRecord(
                    stepCount: session.facts.stepCount,
                    currentTool: session.facts.currentTool,
                    fileCount: session.facts.fileCount,
                    additions: session.facts.additions,
                    deletions: session.facts.deletions,
                    lastObservedChangeAt: now
                )
                if let previous = observedProgress[key],
                   previous.stepCount == record.stepCount,
                   previous.currentTool == record.currentTool,
                   previous.fileCount == record.fileCount,
                   previous.additions == record.additions,
                   previous.deletions == record.deletions {
                    // Only treat an observed progress timestamp as freshness once we have actually seen
                    // at least one live change after first sighting; keep initial sighting timestamp neutral.
                    dates[session.id] = previous.lastObservedChangeAt
                } else if observedProgress[key] != nil {
                    observedProgress[key] = record
                    dates[session.id] = now
                } else {
                    // First sighting: store baseline using session's own activity date so stale rows
                    // never get artificially refreshed just by being observed for the first time.
                    var initial = record
                    initial.lastObservedChangeAt = TaskSession.maxDate(session.lastActivityAt, session.startedAt) ?? .distantPast
                    observedProgress[key] = initial
                }
            }
            if observedProgress.count > 256 {
                let cutoff = now.addingTimeInterval(-TaskSession.attentionInactivityLimit)
                for key in Array(observedProgress.keys) {
                    if let rec = observedProgress[key], rec.lastObservedChangeAt < cutoff {
                        observedProgress.removeValue(forKey: key)
                    }
                }
            }
            return dates
        }
    }

    private func collectDarwinProcesses(
        now: Date
    ) -> (candidateProcesses: [ListedProcess], identities: [Int32: AgentIdentity], livePIDs: Set<Int32>, hostStarts: HostStarts)? {
        let nowEpoch = now.timeIntervalSince1970
        let wallNanos = Self.machTicksToNanos(mach_continuous_time())

        return lock.withLock {
            guard let count = readKernelProcessListLocked() else {
                return nil
            }

            // Sleep-wake protection: if wall-clock gap exceeds 15s, reset CPU & rusage baselines
            // so wake bursts never misclassify idle resident agents as running.
            if lastWallNanos > 0, wallNanos > lastWallNanos,
               (wallNanos - lastWallNanos) > Self.sleepResetThresholdNanos {
                cpuSamples.removeAll(keepingCapacity: true)
                rusageSamples.removeAll(keepingCapacity: true)
            }
            lastWallNanos = wallNanos

            var candidateProcesses: [ListedProcess] = []
            var candidatePIDs = Set<Int32>()
            var parentOf: [Int32: Int32] = [:]
            parentOf.reserveCapacity(count)
            var childrenOf: [Int32: [Int32]] = [:]
            childrenOf.reserveCapacity(count / 2)
            var quickByPID: [Int32: ProcessQuickInfo] = [:]
            quickByPID.reserveCapacity(count)
            var identities: [Int32: AgentIdentity] = [:]
            var livePIDs = Set<Int32>(minimumCapacity: count)
            var hostStarts = HostStarts()

            for index in 0..<count {
                let kp = kinfoScratch[index]
                let pid = kp.kp_proc.p_pid
                guard pid > 0 else { continue }
                guard kp.kp_proc.p_stat != Int8(SZOMB) else { continue }
                livePIDs.insert(pid)

                let ppid = kp.kp_eproc.e_ppid
                parentOf[pid] = ppid
                if ppid > 1 {
                    childrenOf[ppid, default: []].append(pid)
                }
                let startSec = Int(kp.kp_proc.p_starttime.tv_sec)
                let startUsec = Int32(kp.kp_proc.p_starttime.tv_usec)
                let commHash = Self.hashComm(kp.kp_proc.p_comm)
                let key = ProcessIdentityKey(pid: pid, startSec: startSec, startUsec: startUsec, commHash: commHash)

                let meta: CachedProcessMeta
                if let cached = metaCache[pid], cached.key == key {
                    meta = cached.meta
                } else {
                    let path = Self.executablePath(pid: pid)
                    let name = Self.extractComm(kp.kp_proc.p_comm)
                    let source = path ?? name
                    // Inspect argv only for recognized tools or their launchers. Never cache it
                    // or the executable path. Retry transient path failures for possible agents.
                    let candidate = Self.needsArguments(source) || Self.needsArguments(name)
                    let args = candidate ? readCommandLineLocked(pid: pid) : nil
                    let command = args ?? source
                    let flags = Self.classifyCommand(command)
                    let identity = flags.contains(.mightMatch)
                        ? TaskSession.identify(command: command, executablePath: path ?? "") : nil
                    let childTool = TaskSession.workingChildToolName(command: source, elapsedSeconds: 0,
                        state: "R", cpuPercent: 0, hasLiveIOActivity: false)
                    meta = CachedProcessMeta(childTool: childTool, identity: identity, flags: flags)
                    if !candidate || (path != nil && args != nil) { metaCache[pid] = (key, meta) }
                    else { metaCache.removeValue(forKey: pid) }
                }

                let elapsedDouble = nowEpoch - (Double(startSec) + Double(startUsec) / 1_000_000.0)
                let elapsedSeconds = max(0, Int(elapsedDouble))
                quickByPID[pid] = ProcessQuickInfo(
                    pid: pid,
                    elapsedSeconds: elapsedSeconds,
                    stat: kp.kp_proc.p_stat,
                    pctcpu: kp.kp_proc.p_pctcpu,
                    command: meta.childTool ?? ""
                )

                if pid != selfPID, !meta.flags.isEmpty {
                    hostStarts.record(elapsedSeconds, flags: meta.flags)
                }

                // Sample per-task CPU & kernel rusage only for candidate AI agents (~0-15 PIDs).
                if pid != selfPID, meta.flags.contains(.mightMatch) {
                    var state = kp.kp_proc.p_stat == Int8(SRUN) ? "R" : "S"
                    var cpuPercent = Double(kp.kp_proc.p_pctcpu) * 100.0 / 2048.0
                    identities[pid] = meta.identity
                    if let taskInfo = Self.readTaskInfo(pid: pid) {
                        if taskInfo.pti_numrunning > 0 {
                            state = "R"
                        }
                        let totalTicks = taskInfo.pti_total_user &+ taskInfo.pti_total_system
                        let cpuNanos = Self.machTicksToNanos(totalTicks)
                        if let previous = cpuSamples[pid], previous.key == key,
                           wallNanos > previous.wallNanos {
                            let deltaWall = wallNanos - previous.wallNanos
                            if deltaWall >= 50_000_000 {
                                let deltaCPU = cpuNanos >= previous.cpuNanos ? (cpuNanos - previous.cpuNanos) : 0
                                cpuPercent = (Double(deltaCPU) / Double(deltaWall)) * 100.0
                            }
                        }
                        cpuSamples[pid] = CPUSample(key: key, cpuNanos: cpuNanos, wallNanos: wallNanos)
                    }

                    var hasLiveIO = sampleRUsageActivityLocked(
                        pid: pid,
                        key: key,
                        cpuPercent: cpuPercent,
                        wallNanos: wallNanos
                    )
                    if !hasLiveIO, meta.flags.contains(.claudeHost) {
                        hasLiveIO = ClaudeSessionActivityStore.isRecentlyActive(home: homePath, pid: pid, now: now)
                    }

                    candidatePIDs.insert(pid)
                    candidateProcesses.append(ListedProcess(
                        pid: pid,
                        ppid: ppid,
                        elapsedSeconds: elapsedSeconds,
                        state: state,
                        cpuPercent: cpuPercent,
                        command: meta.childTool ?? "",
                        activeChildTool: nil,
                        hasLiveIOActivity: hasLiveIO
                    ))
                }
            }

            // Detect active non-agent working child processes (e.g. `claude -> zsh -> swift test`)
            // so tool execution marks the parent agent `.running` and surfaces `currentTool`.
            for index in candidateProcesses.indices {
                let pid = candidateProcesses[index].pid
                if let childTool = findActiveWorkingChild(
                    rootPID: pid,
                    childrenOf: childrenOf,
                    quickByPID: quickByPID,
                    candidatePIDs: candidatePIDs
                ) {
                    candidateProcesses[index].activeChildTool = childTool
                }
            }

            // Include non-candidate intermediate ancestors of matched candidates so `TaskSession.assemble`
            // preserves exact parent-child collapse chains (up to depth 8).
            var neededAncestors = Set<Int32>()
            for pid in candidatePIDs {
                var current = parentOf[pid]
                for _ in 0..<8 {
                    guard let parent = current, parent > 1 else { break }
                    if !candidatePIDs.contains(parent) {
                        neededAncestors.insert(parent)
                    }
                    current = parentOf[parent]
                }
            }
            for ancestorPID in neededAncestors {
                guard let ppid = parentOf[ancestorPID] else { continue }
                candidateProcesses.append(ListedProcess(
                    pid: ancestorPID,
                    ppid: ppid,
                    elapsedSeconds: quickByPID[ancestorPID]?.elapsedSeconds ?? 0,
                    state: "S",
                    cpuPercent: 0,
                    command: ""
                ))
            }

            // In-place prune of exited PIDs to avoid full-dictionary reallocations every poll.
            for pid in Array(metaCache.keys) where !livePIDs.contains(pid) {
                metaCache.removeValue(forKey: pid)
            }
            for pid in Array(cpuSamples.keys) where !livePIDs.contains(pid) {
                cpuSamples.removeValue(forKey: pid)
            }
            for pid in Array(rusageSamples.keys) where !livePIDs.contains(pid) {
                rusageSamples.removeValue(forKey: pid)
            }

            return (candidateProcesses, identities, livePIDs, hostStarts)
        }
    }

    private func sampleRUsageActivityLocked(
        pid: Int32,
        key: ProcessIdentityKey,
        cpuPercent: Double,
        wallNanos: UInt64
    ) -> Bool {
        var info = rusage_info_v4()
        let rc = withUnsafeMutablePointer(to: &info) { ptr -> Int32 in
            ptr.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { raw in
                proc_pid_rusage(pid, RUSAGE_INFO_V4, raw)
            }
        }
        guard rc == 0 else { return false }

        let logicalWrites = info.ri_logical_writes
        let diskWrites = info.ri_diskio_byteswritten
        let wakeups = info.ri_pkg_idle_wkups &+ info.ri_interrupt_wkups
        let childCPUNanos = Self.machTicksToNanos(info.ri_child_user_time &+ info.ri_child_system_time)
        let current = RUsageSample(
            key: key,
            logicalWrites: logicalWrites,
            diskWrites: diskWrites,
            wakeups: wakeups,
            childCPUNanos: childCPUNanos,
            wallNanos: wallNanos
        )
        defer { rusageSamples[pid] = current }

        guard let previous = rusageSamples[pid], previous.key == key,
              wallNanos > previous.wallNanos else {
            return false
        }
        let deltaWall = wallNanos - previous.wallNanos
        guard deltaWall >= 50_000_000 else { return false }

        let deltaLogical = logicalWrites >= previous.logicalWrites ? (logicalWrites - previous.logicalWrites) : 0
        let deltaDisk = diskWrites >= previous.diskWrites ? (diskWrites - previous.diskWrites) : 0
        if deltaLogical >= 256 || deltaDisk >= 256 {
            return true
        }
        let deltaChildCPU = childCPUNanos >= previous.childCPUNanos ? (childCPUNanos - previous.childCPUNanos) : 0
        if deltaChildCPU >= 15_000_000 {
            return true
        }
        let deltaWakeups = wakeups >= previous.wakeups ? (wakeups - previous.wakeups) : 0
        let wakeupsPerSec = Double(deltaWakeups) / (Double(deltaWall) / 1_000_000_000.0)
        if wakeupsPerSec >= 6.0 && cpuPercent >= 0.4 {
            return true
        }
        return false
    }

    private func findActiveWorkingChild(
        rootPID: Int32,
        childrenOf: [Int32: [Int32]],
        quickByPID: [Int32: ProcessQuickInfo],
        candidatePIDs: Set<Int32>
    ) -> String? {
        var queue: [(pid: Int32, depth: Int)] = (childrenOf[rootPID] ?? []).map { ($0, 1) }
        var visited = Set<Int32>([rootPID])
        var fallbackShell: String?
        var idx = 0
        while idx < queue.count {
            let (pid, depth) = queue[idx]
            idx += 1
            guard depth <= 3, visited.insert(pid).inserted else { continue }
            guard !candidatePIDs.contains(pid), let info = quickByPID[pid] else { continue }

            // Check grandchildren first so `agent -> zsh -> swift` surfaces `swift` instead of `zsh`.
            if depth < 3, let grandChildren = childrenOf[pid], !grandChildren.isEmpty {
                for child in grandChildren {
                    queue.append((child, depth + 1))
                }
            }

            let state = info.stat == Int8(SRUN) ? "R" : "S"
            let cpuPercent = Double(info.pctcpu) * 100.0 / 2048.0
            if let tool = TaskSession.workingChildToolName(
                command: info.command,
                elapsedSeconds: info.elapsedSeconds,
                state: state,
                cpuPercent: cpuPercent,
                hasLiveIOActivity: false
            ) {
                let isShell = ["sh", "bash", "zsh", "fish", "dash"].contains(tool)
                if !isShell {
                    return tool
                }
                if fallbackShell == nil {
                    fallbackShell = tool
                }
            }
        }
        return fallbackShell
    }

    static func needsArguments(_ executable: String) -> Bool {
        if !classifyCommand(executable).isEmpty { return true }
        let name = executable.split(separator: "/").last?.lowercased() ?? ""
        return ["node", "nodejs", "bun", "deno", "npx", "python", "python3"].contains(name)
            || name.hasPrefix("python3.")
    }

    private static func classifyCommand(_ command: String) -> ProcessMatchFlags {
        var flags: ProcessMatchFlags = []
        if TaskSession.mightMatch(command: command) { flags.insert(.mightMatch) }
        if TaskSession.antigravityDesktopIsOpen(command: command) { flags.insert(.antigravityDesktop) }
        if TaskSession.antigravityHostIsOpen(command: command) { flags.insert(.antigravityHost) }
        if TaskSession.codexHostIsOpen(command: command) { flags.insert(.codexHost) }
        if TaskSession.zcodeHostIsOpen(command: command) { flags.insert(.zcodeHost) }
        if TaskSession.workbuddyHostIsOpen(command: command) { flags.insert(.workbuddyHost) }
        if TaskSession.opencodeHostIsOpen(command: command) { flags.insert(.opencodeHost) }
        if TaskSession.minimaxHostIsOpen(command: command) { flags.insert(.minimaxHost) }
        if TaskSession.hermesHostIsOpen(command: command) { flags.insert(.hermesHost) }
        let lowered = command.lowercased()
        if !lowered.contains(".app/"),
           (lowered.contains("claude-code") || lowered.hasPrefix("claude") || lowered.contains("/claude")) {
            flags.insert(.claudeHost)
        }
        return flags
    }

    /// Session indexes that store a short title and a live phase. A missing database
    /// keeps the process row. Prompts and message bodies are not selected.
    private func applyIndexedSessions(
        tasks: [AITask],
        hostStarts: HostStarts,
        livePIDs: Set<Int32>,
        now: Date,
        showProject: Bool
    ) -> [AITask] {
        var current = tasks
        let overlays: [(String, Int?, Bool, Bool, () -> [IndexedSession]?)] = [
            ("zCode", hostStarts.zcodeMaxElapsed, false, true, { ZCodeSessionStore.load(home: self.homePath, livePIDs: livePIDs) }),
            ("WorkBuddy", hostStarts.workbuddyMaxElapsed, false, true, { WorkBuddySessionStore.load(home: self.homePath) }),
            ("OpenCode", hostStarts.opencodeMaxElapsed, true, true, { OpenCodeSessionStore.load(home: self.homePath) }),
            ("MiniMax", hostStarts.minimaxMaxElapsed, true, true, { MiniMaxSessionStore.load(home: self.homePath) }),
            ("Hermes", hostStarts.hermesMaxElapsed, true, true, { HermesSessionStore.load(home: self.homePath, now: now) }),
        ]
        for (toolName, maxElapsed, replaceWhenEmpty, replaceResidentWhenEmpty, load) in overlays {
            guard let maxElapsed else { continue }
            let hostStart = now.addingTimeInterval(-Double(maxElapsed))
            let loaded = load()
            let progress = recordObservedProgress(loaded, source: toolName, now: now)
            current = TaskSession.applyingToolSessions(
                tasks: current,
                toolName: toolName,
                sessions: loaded,
                now: now,
                replaceWhenEmpty: replaceWhenEmpty,
                replaceResidentWhenEmpty: replaceResidentWhenEmpty,
                hostEarliestStartedAt: hostStart,
                showProject: showProject,
                observedProgress: progress
            )
        }
        return current
    }

    private func projectNames(for pids: [Int32]) -> [Int32: String] {
        guard !pids.isEmpty else { return [:] }
        var names: [Int32: String] = [:]
        for pid in pids where pid > 0 {
            if let cwd = Self.currentWorkingDirectory(pid: pid),
               let base = TaskSession.projectBasename(cwd: cwd, home: homePath) {
                names[pid] = base
            }
        }
        return names
    }

    static func currentWorkingDirectory(pid: Int32) -> String? {
        var info = proc_vnodepathinfo()
        let expected = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        let actual = proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, expected)
        guard actual == expected else { return nil }
        return withUnsafePointer(to: info.pvi_cdir.vip_path) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { cstr in
                let path = String(cString: cstr)
                return path.hasPrefix("/") ? path : nil
            }
        }
    }

    private func readKernelProcessListLocked() -> Int? {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_UID, Int32(currentUID)]
        var byteCount = 0
        guard sysctl(&mib, 4, nil, &byteCount, nil, 0) == 0, byteCount > 0 else {
            return nil
        }
        let strideSize = MemoryLayout<kinfo_proc>.stride
        let needed = (byteCount / strideSize) + 32
        if kinfoScratch.count < needed {
            kinfoScratch = [kinfo_proc](repeating: kinfo_proc(), count: needed)
        }
        var actualBytes = kinfoScratch.count * strideSize
        guard sysctl(&mib, 4, &kinfoScratch, &actualBytes, nil, 0) == 0, actualBytes > 0 else {
            return nil
        }
        return min(kinfoScratch.count, actualBytes / strideSize)
    }

    private func readCommandLineLocked(pid: Int32) -> String? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        // Darwin may include environment bytes after argv. Wipe the entire scratch
        // allocation even if the kernel only wrote a partial result on error.
        defer {
            procArgsScratch.withUnsafeMutableBytes { bytes in
                if let base = bytes.baseAddress { _ = memset_s(base, bytes.count, 0, bytes.count) }
            }
        }
        var size = procArgsScratch.count
        let rc = procArgsScratch.withUnsafeMutableBytes { raw -> Int32 in
            sysctl(&mib, 3, raw.baseAddress, &size, nil, 0)
        }
        guard rc == 0, size > MemoryLayout<Int32>.size else {
            return nil
        }
        return Self.parseProcArgs2(procArgsScratch, byteCount: min(size, procArgsScratch.count))
    }

    /// Parses Darwin `KERN_PROCARGS2` buffer layout:
    /// `[Int32 argc][exec_path\0][\0 padding][argv[0]\0]...[argv[argc-1]\0]`.
    static func parseProcArgs2(_ bytes: [UInt8], byteCount: Int) -> String? {
        guard byteCount >= MemoryLayout<Int32>.size, byteCount <= bytes.count else { return nil }
        let argc = bytes.withUnsafeBytes { raw -> Int32 in
            raw.loadUnaligned(as: Int32.self)
        }
        guard argc >= 1, argc <= 4096 else { return nil }

        var index = MemoryLayout<Int32>.size
        while index < byteCount, bytes[index] != 0 {
            index += 1
        }
        while index < byteCount, bytes[index] == 0 {
            index += 1
        }
        guard index < byteCount else { return nil }

        var args: [String] = []
        for position in 0..<argc {
            guard index < byteCount else { break }
            let start = index
            while index < byteCount, bytes[index] != 0 { index += 1 }
            guard index < byteCount else { break }
            let length = index - start
            index += 1
            guard length > 0, length <= (position < 2 ? 4096 : 64) else { continue }
            let piece = String(decoding: bytes[start..<(index - 1)], as: UTF8.self)
            if position == 0 {
                args.append(piece)
            } else if position == 1, !piece.hasPrefix("-"), !piece.contains(where: \.isWhitespace),
                      (piece.contains("/") || piece.hasSuffix(".js") || piece.hasSuffix(".mjs")),
                      !classifyCommand(piece).isEmpty, !piece.contains("://") {
                args.append(piece)
            } else if ["--type=gpu-process", "--type=utility", "--resume"].contains(piece) {
                args.append(piece)
            } else if let first = args.first, TaskSession.isOneShotCLICommand(first + " " + piece) {
                // Presence is sufficient. Prompt and message bodies never enter the projection.
                if !args.contains("exec") {
                    args.append(piece == "exec" ? piece : "--non-interactive")
                }
                break
            }
        }
        guard !args.isEmpty else { return nil }
        return args.joined(separator: " ")
    }

    private static func readTaskInfo(pid: Int32) -> proc_taskinfo? {
        var info = proc_taskinfo()
        let expected = Int32(MemoryLayout<proc_taskinfo>.size)
        let actual = proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &info, expected)
        guard actual == expected else { return nil }
        return info
    }

    private static func machTicksToNanos(_ ticks: UInt64) -> UInt64 {
        let ratio = timebaseRatio
        if ratio.numer == ratio.denom { return ticks }
        let (high, low) = ticks.multipliedFullWidth(by: ratio.numer)
        if high == 0 {
            return low / ratio.denom
        }
        return UInt64(Double(ticks) * Double(ratio.numer) / Double(ratio.denom))
    }

    private static func hashComm<T>(_ raw: T) -> UInt64 {
        withUnsafeBytes(of: raw) { bytes in
            var hash: UInt64 = 14_695_981_039_346_656_037
            for byte in bytes {
                if byte == 0 { break }
                hash ^= UInt64(byte)
                hash = hash &* 1_099_511_628_211
            }
            return hash
        }
    }

    private static func extractComm<T>(_ raw: T) -> String {
        withUnsafePointer(to: raw) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXCOMLEN) + 1) { cstr in
                String(cString: cstr)
            }
        }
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

/// Strictly read-only activity probe for Claude Code: reads only `~/.claude/sessions/<pid>.json`
/// (`sessionId` & `cwd`) and stats the corresponding transcript `.jsonl` size/mtime without ever
/// opening or reading prompt/message content.
enum ClaudeSessionActivityStore {
    private final class Cache: @unchecked Sendable {
        let lock = NSLock()
        var sessionMapping: [Int32: (stamp: SQLiteFileCache.FileStamp, transcriptPath: String?)] = [:]
        var transcriptStamps: [String: SQLiteFileCache.FileStamp] = [:]
    }

    private static let cache = Cache()
    static let recentActivityWindow: TimeInterval = 20

    static func isRecentlyActive(home: String, pid: Int32, now: Date) -> Bool {
        let sessionFile = SessionDatabase.homeFile(home, ".claude/sessions/\(pid).json")
        let stamp = SQLiteFileCache.FileStamp.read(sessionFile)
        guard stamp.exists else { return false }

        let transcriptPath: String? = cache.lock.withLock {
            if let cached = cache.sessionMapping[pid], cached.stamp == stamp {
                return cached.transcriptPath
            }
            let resolved = resolveTranscriptPath(home: home, sessionFile: sessionFile)
            cache.sessionMapping[pid] = (stamp, resolved)
            if cache.sessionMapping.count > 64 {
                cache.sessionMapping.removeAll(keepingCapacity: true)
                cache.sessionMapping[pid] = (stamp, resolved)
            }
            return resolved
        }
        guard let transcriptPath else { return false }

        let tStamp = SQLiteFileCache.FileStamp.read(transcriptPath)
        guard tStamp.exists else { return false }

        let grew: Bool = cache.lock.withLock {
            let previous = cache.transcriptStamps[transcriptPath]
            cache.transcriptStamps[transcriptPath] = tStamp
            if cache.transcriptStamps.count > 128 {
                cache.transcriptStamps.removeAll(keepingCapacity: true)
                cache.transcriptStamps[transcriptPath] = tStamp
            }
            guard let previous else { return false }
            return tStamp.size > previous.size || tStamp.mtimeSec > previous.mtimeSec || tStamp.mtimeNsec != previous.mtimeNsec
        }
        if grew { return true }

        let mtime = Double(tStamp.mtimeSec) + Double(tStamp.mtimeNsec) / 1_000_000_000.0
        return (now.timeIntervalSince1970 - mtime) <= recentActivityWindow
    }

    private static func resolveTranscriptPath(home: String, sessionFile: String) -> String? {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: sessionFile)),
              data.count <= 8_192,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let sessionID = json["sessionId"] as? String,
              !sessionID.isEmpty,
              sessionID.unicodeScalars.allSatisfy({
                  CharacterSet(charactersIn: "0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ_-").contains($0)
              }) else {
            return nil
        }
        guard let cwd = json["cwd"] as? String, cwd.hasPrefix("/") else { return nil }
        let encoded = cwd.replacingOccurrences(of: "/", with: "-")
        return SessionDatabase.homeFile(home, ".claude/projects/\(encoded)/\(sessionID).jsonl")
    }
}

enum SQLiteFileCache {
    struct FileStamp: Equatable {
        let exists: Bool
        let ino: UInt64
        let size: Int64
        let mtimeSec: Int
        let mtimeNsec: Int

        var mtimeDate: Date? {
            guard exists else { return nil }
            return Date(timeIntervalSince1970: Double(mtimeSec) + Double(mtimeNsec) / 1_000_000_000.0)
        }

        static func read(_ path: String) -> FileStamp {
            var st = stat()
            guard stat(path, &st) == 0 else {
                return FileStamp(exists: false, ino: 0, size: 0, mtimeSec: 0, mtimeNsec: 0)
            }
            return FileStamp(
                exists: true,
                ino: st.st_ino,
                size: st.st_size,
                mtimeSec: st.st_mtimespec.tv_sec,
                mtimeNsec: st.st_mtimespec.tv_nsec
            )
        }
    }

    struct BundleStamp: Equatable {
        let db: FileStamp
        let wal: FileStamp
        let shm: FileStamp

        static func read(_ dbPath: String) -> BundleStamp {
            BundleStamp(
                db: .read(dbPath),
                wal: .read(dbPath + "-wal"),
                shm: .read(dbPath + "-shm")
            )
        }
    }

    private struct SchemaCacheKey: Hashable {
        let dbPath: String
        let schemaVersion: Int64
    }

    private final class Store: @unchecked Sendable {
        let lock = NSLock()
        var entries: [String: (stamp: BundleStamp, value: [IndexedSession]?)] = [:]
        var rawRowEntries: [String: (stamp: BundleStamp, value: [[String]]?)] = [:]
        var codexStateEntries: [String: (stamp: BundleStamp, ids: [String], value: [String: CodexThreadMetadata]?)] = [:]
        var dirLatestEntries: [String: (stamp: FileStamp, path: String?)] = [:]
        var schemaColumns: [SchemaCacheKey: [String: Set<String>]] = [:]
    }

    private static let store = Store()

    static func columns(db: ReadOnlySQLite, dbPath: String, tables: [String]) -> [String: Set<String>] {
        let version = db.schemaVersion()
        if let version {
            let key = SchemaCacheKey(dbPath: dbPath, schemaVersion: version)
            if let cached = store.lock.withLock({ store.schemaColumns[key] }) {
                if tables.allSatisfy({ cached[$0] != nil }) {
                    return cached
                }
            }
            var resolved: [String: Set<String>] = [:]
            for table in tables {
                resolved[table] = db.tableExists(table) ? db.columns(of: table) : []
            }
            store.lock.withLock {
                if store.schemaColumns.count > 64 {
                    store.schemaColumns.removeAll(keepingCapacity: true)
                }
                store.schemaColumns[key] = resolved
            }
            return resolved
        }
        var resolved: [String: Set<String>] = [:]
        for table in tables {
            resolved[table] = db.tableExists(table) ? db.columns(of: table) : []
        }
        return resolved
    }

    static func cachedLatestFile(
        directory: String,
        prefix: String,
        resolver: () -> String?
    ) -> String? {
        let stamp = FileStamp.read(directory)
        let key = "\(directory)::\(prefix)"
        guard stamp.exists else {
            _ = store.lock.withLock { store.dirLatestEntries.removeValue(forKey: key) }
            return nil
        }
        if let cached = store.lock.withLock({ store.dirLatestEntries[key] }), cached.stamp == stamp {
            return cached.path
        }
        let resolved = resolver()
        store.lock.withLock {
            store.dirLatestEntries[key] = (stamp, resolved)
        }
        return resolved
    }

    static func loadCachedRows(
        key: String,
        dbPath: String,
        loader: () -> [[String]]?
    ) -> [[String]]? {
        let stamp = BundleStamp.read(dbPath)
        guard stamp.db.exists else {
            _ = store.lock.withLock { store.rawRowEntries.removeValue(forKey: key) }
            return nil
        }
        if let cached = store.lock.withLock({ store.rawRowEntries[key] }), cached.stamp == stamp {
            return cached.value
        }
        let fresh = loader()
        store.lock.withLock {
            store.rawRowEntries[key] = (stamp, fresh)
        }
        return fresh
    }

    static func loadCached(
        key: String,
        dbPath: String,
        cacheOnlyWhenEmpty: Bool = false,
        loader: () -> [IndexedSession]?
    ) -> [IndexedSession]? {
        let stamp = BundleStamp.read(dbPath)
        guard stamp.db.exists else {
            _ = store.lock.withLock { store.entries.removeValue(forKey: key) }
            return nil
        }
        if let cached = store.lock.withLock({ store.entries[key] }), cached.stamp == stamp {
            return cached.value
        }
        let fresh = loader()
        store.lock.withLock {
            if !cacheOnlyWhenEmpty || (fresh?.isEmpty ?? true) {
                store.entries[key] = (stamp, fresh)
            } else {
                store.entries.removeValue(forKey: key)
            }
        }
        return fresh
    }

    static func loadCachedCodexState(
        statePath: String,
        threadIDs: [String],
        loader: () -> [String: CodexThreadMetadata]?
    ) -> [String: CodexThreadMetadata]? {
        let stamp = BundleStamp.read(statePath)
        guard stamp.db.exists else {
            _ = store.lock.withLock { store.codexStateEntries.removeValue(forKey: statePath) }
            return nil
        }
        let sortedIDs = threadIDs.sorted()
        if let cached = store.lock.withLock({ store.codexStateEntries[statePath] }),
           cached.stamp == stamp,
           cached.ids == sortedIDs {
            return cached.value
        }
        let fresh = loader()
        store.lock.withLock {
            store.codexStateEntries[statePath] = (stamp, sortedIDs, fresh)
        }
        return fresh
    }
}

enum AntigravitySessionStore {
    /// Reads the running/waiting flag, conversation id, workspace URI, turn start, last modified time,
    /// and a short title. Previews and message bodies stay in the database.
    static func load(home: String) -> [IndexedSession]? {
        let database = SessionDatabase.homeFile(home, ".gemini/antigravity/conversation_summaries.db")
        return SQLiteFileCache.loadCached(key: "antigravity:\(database)", dbPath: database) {
            ReadOnlySQLite.withDatabase(path: database) { db in
                let schema = SQLiteFileCache.columns(db: db, dbPath: database, tables: ["conversation_summaries"])
                guard let cols = schema["conversation_summaries"], !cols.isEmpty else { return nil }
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
                       \(modifiedExpr),
                       ifnull(status, '')
                FROM conversation_summaries
                WHERE (status = 'CASCADE_RUN_STATUS_RUNNING'
                       OR upper(ifnull(status, '')) LIKE '%WAITING%'
                       OR upper(ifnull(status, '')) LIKE '%APPROVAL%')
                  \(killedClause)
                """
                guard let rows = db.queryRows(sql) else { return nil }
                return TaskSession.parseAntigravitySessionRows(rows, home: home)
            }
        }
    }
}

enum CodexSessionStore {
    /// Reads only the newest unclosed `inProgress` or recent `failed` turn per thread using indexed SQL,
    /// cross-checks `state_*.sqlite` to exclude archived/deleted threads, surfaces `thread_items.item_type`,
    /// and verifies liveness via `thread_items`, `threads.updated_at`, rollout file `mtime`, and read-only
    /// `fcntl(F_GETLK)` checks on `thread-writer-locks/*.lock`.
    static func load(home: String, now: Date = .now) -> [IndexedSession]? {
        let directory = URL(fileURLWithPath: home, isDirectory: true)
            .appendingPathComponent(".codex", isDirectory: true)
            .path
        guard let historyPath = cachedLatestSQLite(in: directory, prefix: "thread_history_") else { return nil }

        let candidates = SQLiteFileCache.loadCached(
            key: "codex-history:\(historyPath)",
            dbPath: historyPath,
            cacheOnlyWhenEmpty: false
        ) {
            loadLiveTurnCandidates(historyPath: historyPath, now: now)
        }
        guard let candidates else {
            return nil
        }
        guard !candidates.isEmpty else { return [] }

        guard let statePath = cachedLatestSQLite(in: directory, prefix: "state_") else {
            return candidates
        }
        let threadIDs = candidates.map(\.id)
        guard let stateResult = SQLiteFileCache.loadCachedCodexState(
            statePath: statePath,
            threadIDs: threadIDs,
            loader: { loadThreadMetadata(statePath: statePath, threadIDs: threadIDs, home: home) }
        ) else {
            return candidates
        }

        var rolloutMtimes: [String: Date] = [:]
        var activeLockIDs = Set<String>()
        let locksDir = URL(fileURLWithPath: directory, isDirectory: true)
            .appendingPathComponent("thread-writer-locks", isDirectory: true)
            .path

        for session in candidates {
            guard let meta = stateResult[session.id], !meta.archived else { continue }
            if let path = meta.rolloutPath, !path.isEmpty,
               let mtime = SQLiteFileCache.FileStamp.read(path).mtimeDate {
                rolloutMtimes[path] = mtime
            }
            if session.phase == .running {
                let lockPath = URL(fileURLWithPath: locksDir, isDirectory: true)
                    .appendingPathComponent("\(session.id).lock")
                    .path
                if ReadOnlySQLite.isFileLockedByOtherProcess(path: lockPath) {
                    activeLockIDs.insert(session.id)
                }
            }
        }

        return TaskSession.mergeCodexMetadata(
            candidates,
            byThreadID: stateResult,
            stateIndexAvailable: true,
            rolloutMtimes: rolloutMtimes,
            activeLockIDs: activeLockIDs,
            now: now
        )
    }

    private static func loadLiveTurnCandidates(historyPath: String, now: Date) -> [IndexedSession]? {
        ReadOnlySQLite.withDatabase(path: historyPath) { db in
            let schema = SQLiteFileCache.columns(db: db, dbPath: historyPath, tables: ["thread_turns", "thread_items"])
            guard let turnCols = schema["thread_turns"], !turnCols.isEmpty else { return nil }
            let itemCols = schema["thread_items"] ?? []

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
            let canJoinItems = itemCols.contains("thread_id") && itemCols.contains("turn_id") && turnCols.contains("turn_id")
            if !itemStampCandidates.isEmpty, canJoinItems {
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

            let itemTypeExpr: String
            if canJoinItems, itemCols.contains("item_type"), itemCols.contains("rollout_ordinal") {
                itemTypeExpr = """
                ifnull((SELECT i.item_type
                        FROM thread_items i
                        WHERE i.thread_id = t.thread_id AND i.turn_id = t.turn_id
                        ORDER BY i.rollout_ordinal DESC LIMIT 1), '')
                """
            } else {
                itemTypeExpr = "''"
            }

            let ordinalExpr = hasOrdinal ? "ifnull(t.rollout_ordinal, '')" : "''"
            let completedExpr = turnCols.contains("completed_at") ? "ifnull(t.completed_at, '')" : "''"
            let hasEnd = turnCols.contains("completed_at")
            let failedBranch = hasEnd ? """
                OR (t.status IN ('failed', 'completed') AND t.completed_at IS NOT NULL
                    AND (CASE WHEN t.completed_at > 10000000000 THEN t.completed_at / 1000.0 ELSE t.completed_at END)
                        > CASE WHEN t.status = 'completed' THEN ?1 ELSE ?2 END)
                """ : ""
            let cutoffs: [ReadOnlySQLite.Value] = hasEnd ? [
                .double(now.timeIntervalSince1970 - TaskSession.doneConfirmationWindow),
                .double(now.timeIntervalSince1970 - TaskSession.failedRetentionLimit - 1)
            ] : []
            let sql = """
            SELECT t.thread_id,
                   ifnull(t.started_at, ''),
                   t.status,
                   \(itemStampExpr),
                   \(ordinalExpr),
                   \(itemTypeExpr),
                   \(completedExpr)
            FROM thread_turns t
            WHERE (
                (t.status = 'inProgress' \(completedGuard) \(endOrdinalGuard))
                \(failedBranch)
              )
              \(newerCondition)
            ORDER BY ifnull(t.started_at, 0) DESC
            """
            guard let rows = db.queryRows(sql, bindings: cutoffs, limit: 512) else { return nil }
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
            let schema = SQLiteFileCache.columns(db: db, dbPath: statePath, tables: ["threads"])
            guard let cols = schema["threads"], !cols.isEmpty else { return nil }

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

    private static func cachedLatestSQLite(in directory: String, prefix: String) -> String? {
        SQLiteFileCache.cachedLatestFile(directory: directory, prefix: prefix) {
            latestSQLite(in: directory, prefix: prefix)
        }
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

    /// Selects the most recently modified existing file using lightweight POSIX `stat()`.
    static func newestExistingFile(home: String, relatives: [String]) -> String? {
        var bestPath: String?
        var bestSec = Int.min
        var bestNsec = Int.min
        for rel in relatives {
            let path = homeFile(home, rel)
            let stamp = SQLiteFileCache.FileStamp.read(path)
            guard stamp.exists else { continue }
            if bestPath == nil || stamp.mtimeSec > bestSec || (stamp.mtimeSec == bestSec && stamp.mtimeNsec > bestNsec) {
                bestPath = path
                bestSec = stamp.mtimeSec
                bestNsec = stamp.mtimeNsec
            }
        }
        return bestPath
    }
}

enum ZCodeSessionStore {
    /// A live attached session whose runtime owner PID is still alive, plus any running/paused workflow_run.
    static func load(home: String, livePIDs: Set<Int32>? = nil) -> [IndexedSession]? {
        let database = SessionDatabase.homeFile(home, ".zcode/cli/db/db.sqlite")
        guard let rows = SQLiteFileCache.loadCachedRows(key: "zcode:\(database)", dbPath: database, loader: {
            ReadOnlySQLite.withDatabase(path: database) { db in
                let schema = SQLiteFileCache.columns(
                    db: db,
                    dbPath: database,
                    tables: ["session_runtime_presence", "session", "turn_usage", "tool_usage", "model_usage", "todo", "workflow_run"]
                )
                guard let presenceCols = schema["session_runtime_presence"], !presenceCols.isEmpty,
                      !(schema["session"]?.isEmpty ?? true),
                      !(schema["turn_usage"]?.isEmpty ?? true) else {
                    return nil
                }
                let pidExpr = presenceCols.contains("process_id") ? "ifnull(p.process_id, 0)" : "0"
                let hasToolUsage = !(schema["tool_usage"]?.isEmpty ?? true)
                let hasModelUsage = !(schema["model_usage"]?.isEmpty ?? true)
                let hasTodo = !(schema["todo"]?.isEmpty ?? true)
                let wfCols = schema["workflow_run"] ?? []
                let hasWorkflow = wfCols.contains("id") && wfCols.contains("name") && wfCols.contains("status")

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

                var sql = """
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

                if hasWorkflow {
                    sql += """

                    UNION ALL
                    SELECT 'wf_' || w.id,
                           \(SessionSQL.text("w.name", 48)),
                           ifnull(w.cwd, ''),
                           COALESCE(w.time_started, w.time_created, ''),
                           CASE WHEN lower(w.status) = 'paused' THEN 'attention' ELSE 'running' END,
                           '', '', '', '', '', '',
                           \(SessionSQL.text("w.current_phase", 32)),
                           '', '', '', 'workflow',
                           COALESCE(w.time_updated, w.time_started, w.time_created, ''),
                           0
                    FROM workflow_run w
                    WHERE lower(w.status) IN ('running', 'paused')
                    """
                }
                return db.queryRows(sql)
            }
        }) else {
            return nil
        }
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

enum WorkBuddySessionStore {
    /// Live session rows plus recent errors (pruned by `failedRetentionLimit`).
    static func load(home: String) -> [IndexedSession]? {
        let database = SessionDatabase.homeFile(home, ".workbuddy/workbuddy.db")
        return SQLiteFileCache.loadCached(key: "workbuddy:\(database)", dbPath: database) {
            ReadOnlySQLite.withDatabase(path: database) { db in
                let schema = SQLiteFileCache.columns(db: db, dbPath: database, tables: ["sessions"])
                guard let cols = schema["sessions"], !cols.isEmpty else { return nil }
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
                         WHEN lower(status) IN ('error', 'failed') THEN 'failed'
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
                    'needs_approval', 'pending_approval', 'ask', 'asking',
                    'error', 'failed'
                  )
                """
                guard let rows = db.queryRows(sql) else { return nil }
                return TaskSession.parseIndexedSessionRows(rows, home: home)
            }
        }
    }
}

enum OpenCodeSessionStore {
    /// Busy (and not suspended) sessions, recent failed sessions, plus active background `job` rows.
    static func load(home: String) -> [IndexedSession]? {
        let database = SessionDatabase.homeFile(home, ".local/share/opencode/opencode.db")
        return SQLiteFileCache.loadCached(key: "opencode:\(database)", dbPath: database) {
            ReadOnlySQLite.withDatabase(path: database) { db in
                let schema = SQLiteFileCache.columns(db: db, dbPath: database, tables: ["session_v2", "job"])
                guard let cols = schema["session_v2"], !cols.isEmpty else { return nil }
                let jobCols = schema["job"] ?? []
                let hasJob = jobCols.contains("id") && jobCols.contains("session_id") && jobCols.contains("status")
                let activityExpr = cols.contains("time_updated")
                    ? "MAX(ifnull(time_busy, 0), ifnull(time_updated, 0))"
                    : "ifnull(time_busy, '')"
                let suspendedGuard = cols.contains("time_suspended") ? "AND time_suspended IS NULL" : ""
                let failedBranch = cols.contains("idle_outcome")
                    ? "OR lower(ifnull(idle_outcome, '')) IN ('failed', 'error')"
                    : ""
                let phaseExpr = cols.contains("idle_outcome")
                    ? """
                    CASE
                      WHEN time_busy IS NOT NULL AND (time_idle IS NULL OR time_busy > time_idle) \(suspendedGuard)
                        THEN 'running'
                      WHEN lower(ifnull(idle_outcome, '')) IN ('failed', 'error')
                        THEN 'failed'
                      ELSE 'idle'
                    END
                    """
                    : "'running'"

                var sql = """
                SELECT id,
                       \(SessionSQL.text("title", 48)),
                       ifnull(directory, ''),
                       COALESCE(time_busy, time_updated, ''),
                       \(phaseExpr),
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
                  AND (
                    (time_busy IS NOT NULL AND (time_idle IS NULL OR time_busy > time_idle) \(suspendedGuard))
                    \(failedBranch)
                  )
                """

                if hasJob {
                    sql += """

                    UNION ALL
                    SELECT 'job_' || j.id,
                           \(SessionSQL.text("COALESCE(j.title, s.title, '')", 48)),
                           ifnull(s.directory, ''),
                           ifnull(j.time_created, ''),
                           CASE WHEN lower(j.status) IN ('failed', 'error') THEN 'failed' ELSE 'running' END,
                           \(cols.contains("model") ? SessionSQL.text("s.model", 40) : "''"),
                           '', '', '', '', '',
                           \(SessionSQL.text("j.kind", 32)),
                           '', '', '1',
                           \(cols.contains("agent") ? SessionSQL.text("s.agent", 24) : "''"),
                           COALESCE(j.time_updated, j.time_created, '')
                    FROM job j
                    LEFT JOIN session_v2 s ON s.id = j.session_id
                    WHERE lower(ifnull(j.status, '')) IN ('running', 'in_progress', 'inprogress', 'pending', 'queued', 'failed', 'error')
                      AND (s.id IS NULL OR s.time_archived IS NULL)
                    """
                }
                guard let rows = db.queryRows(sql) else { return nil }
                return TaskSession.parseIndexedSessionRows(rows, home: home)
            }
        }
    }
}

enum MiniMaxSessionStore {
    /// An open runtime status, recent error, plus unanswered & undismissed questionnaires.
    static func load(home: String) -> [IndexedSession]? {
        let relatives = [
            ".minimax/v2/sqlite/runtime-state.sqlite",
            ".mavis/v2/sqlite/runtime-state.sqlite",
            ".minimax-code/v2/sqlite/runtime-state.sqlite",
        ]
        guard let database = SessionDatabase.newestExistingFile(home: home, relatives: relatives) else {
            return nil
        }
        return SQLiteFileCache.loadCached(key: "minimax:\(database)", dbPath: database) {
            ReadOnlySQLite.withDatabase(path: database) { db in
                let schema = SQLiteFileCache.columns(db: db, dbPath: database, tables: ["local_runtime_sessions", "questionnaire_requests"])
                guard let sessionCols = schema["local_runtime_sessions"], !sessionCols.isEmpty else { return nil }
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
                       CASE WHEN lower(ifnull(status, '')) IN ('error', 'failed') THEN 'failed' ELSE 'running' END,
                       '', '', '', '', '', '', '', '', '', '',
                       \(agentExpr),
                       ifnull(updated_at_ms, '')
                FROM local_runtime_sessions
                WHERE ifnull(archived, 0) = 0
                  AND lower(ifnull(status, '')) IN (
                    'running', 'working', 'active', 'processing', 'streaming', 'in_progress', 'inprogress',
                    'error', 'failed'
                  )
                """

                if let qCols = schema["questionnaire_requests"], !qCols.isEmpty {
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
}

enum HermesSessionStore {
    /// Prefers active non-expired turn leases in `session_turn_leases` plus active
    /// `worker_executions` (`status = 'running'`), wrapped in `SQLiteFileCache` so idle
    /// `hermes gateway` daemons never re-open SQLite on unchanged DB+WAL stamps.
    static func load(home: String, now: Date = .now) -> [IndexedSession]? {
        let database = SessionDatabase.homeFile(home, ".hermes/state.db")
        return SQLiteFileCache.loadCached(
            key: "hermes:\(database)",
            dbPath: database,
            cacheOnlyWhenEmpty: true
        ) {
            ReadOnlySQLite.withDatabase(path: database) { db in
                let schema = SQLiteFileCache.columns(
                    db: db,
                    dbPath: database,
                    tables: ["sessions", "session_turn_leases", "worker_executions"]
                )
                guard !(schema["sessions"]?.isEmpty ?? true) else { return nil }
                let nowEpoch = now.timeIntervalSince1970

                if let leaseCols = schema["session_turn_leases"],
                   leaseCols.contains("conversation_id"),
                   leaseCols.contains("expires_at") {
                    let acquiredExpr = leaseCols.contains("acquired_at") ? "ifnull(l.acquired_at, '')" : "ifnull(s.last_activity_at, '')"
                    let activityExpr = leaseCols.contains("acquired_at")
                        ? "MAX(ifnull(l.acquired_at, 0), ifnull(s.last_activity_at, 0))"
                        : "ifnull(s.last_activity_at, '')"
                    var sql = """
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
                    if let workerCols = schema["worker_executions"],
                       workerCols.contains("execution_id"),
                       workerCols.contains("session_id"),
                       workerCols.contains("status") {
                        let kindExpr = workerCols.contains("kind") ? SessionSQL.text("w.kind", 24) : "''"
                        sql += """

                        UNION ALL
                        SELECT 'wk_' || w.execution_id,
                               \(SessionSQL.text("s.title", 48)),
                               ifnull(s.cwd, ''),
                               ifnull(s.last_activity_at, ''),
                               'running',
                               \(SessionSQL.text("s.model", 40)),
                               '',
                               \(SessionSQL.text("s.git_branch", 40)),
                               '', '', '',
                               \(kindExpr),
                               '', '', '1',
                               \(kindExpr),
                               ifnull(s.last_activity_at, '')
                        FROM worker_executions w
                        JOIN sessions s ON s.id = w.session_id
                        WHERE lower(w.status) = 'running'
                          AND s.ended_at IS NULL
                          AND ifnull(s.archived, 0) = 0
                        """
                    }
                    guard let rows = db.queryRows(sql, bindings: [.double(nowEpoch)]) else { return nil }
                    return TaskSession.parseIndexedSessionRows(rows, home: home)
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
}
