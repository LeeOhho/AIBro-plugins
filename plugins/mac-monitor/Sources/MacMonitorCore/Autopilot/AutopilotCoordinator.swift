import Foundation

// MARK: - Autonomous Local AI Environment Patrol Coordinator (Autopilot)
//
// Closes the zero-touch autonomous loop across all 4 dimensions:
// 1. Smart Keep-Awake Guard: automatically prevents display/idle sleep during sustained heavy local AI inference
//    or multi-agent tasks (with 2-tick activation debounce & 3-tick release hysteresis, respecting battery/thermals).
// 2. Idle Auto-Hygiene: silently sweeps Tier-1 stateless AI & dev caches during low-CPU idle windows when >= 256 MB
//    has accumulated (never touching Tier-2 sessions, models, or running apps).
// 3. Idle Orphan MCP Reclamation: automatically reclaims `ppid == 1` leaked MCP server processes idle >= 10 min.
// 4. Deferred-Until-Quit Silent Upgrade: automatically upgrades `.deferredRunning` AI apps once the user quits them.

public struct AutopilotHistoryRecord: Codable, Sendable, Equatable {
    public var autoCleanRuns: Int
    public var autoReclaimedBytes: UInt64
    public var autoReclaimedOrphanMCPCount: Int
    public var lastAutoCleanAt: Date?
    public var lastOrphanReclaimAt: Date?

    public init(
        autoCleanRuns: Int = 0,
        autoReclaimedBytes: UInt64 = 0,
        autoReclaimedOrphanMCPCount: Int = 0,
        lastAutoCleanAt: Date? = nil,
        lastOrphanReclaimAt: Date? = nil
    ) {
        self.autoCleanRuns = autoCleanRuns
        self.autoReclaimedBytes = autoReclaimedBytes
        self.autoReclaimedOrphanMCPCount = autoReclaimedOrphanMCPCount
        self.lastAutoCleanAt = lastAutoCleanAt
        self.lastOrphanReclaimAt = lastOrphanReclaimAt
    }
}

public struct AutopilotUIState: Sendable, Equatable {
    public let autoCleanRuns: Int
    public let autoReclaimedBytes: UInt64
    public let autoReclaimedOrphanMCPCount: Int
    public let lastAutoCleanAt: Date?
    public let smartKeepAwakeActive: Bool

    public static let empty = AutopilotUIState(
        autoCleanRuns: 0,
        autoReclaimedBytes: 0,
        autoReclaimedOrphanMCPCount: 0,
        lastAutoCleanAt: nil,
        smartKeepAwakeActive: false
    )

    public init(
        autoCleanRuns: Int,
        autoReclaimedBytes: UInt64,
        autoReclaimedOrphanMCPCount: Int,
        lastAutoCleanAt: Date?,
        smartKeepAwakeActive: Bool
    ) {
        self.autoCleanRuns = autoCleanRuns
        self.autoReclaimedBytes = autoReclaimedBytes
        self.autoReclaimedOrphanMCPCount = autoReclaimedOrphanMCPCount
        self.lastAutoCleanAt = lastAutoCleanAt
        self.smartKeepAwakeActive = smartKeepAwakeActive
    }
}

public protocol AutopilotCoordinating: AnyObject, Sendable {
    func configureDataDirectory(_ path: String?)
    func currentState(smartKeepAwakeActive: Bool) -> AutopilotUIState
    func evaluateWorkloadKeepAwake(
        snapshot: MacSystemSnapshot,
        autopilotEnabled: Bool,
        displayPower: any DisplayPowerControlling,
        now: Date
    )
    func evaluateOrphanMCPPatrol(
        snapshot: MacSystemSnapshot,
        autopilotEnabled: Bool,
        now: Date,
        onReclaimed: @escaping @Sendable (Int, UInt64) -> Void
    )
    func evaluateDeferredSilentUpdates(
        autopilotEnabled: Bool,
        silentAutoUpdate: Bool,
        updater: any EnvironmentUpdating,
        now: Date,
        onStateChange: @escaping @Sendable (EnvironmentUpdateUIState) -> Void,
        onCompleted: @escaping @Sendable (EnvironmentUpdateSummary) -> Void
    )
    func runIdleAutoHygieneIfEligible(
        snapshot: MacSystemSnapshot,
        autopilotEnabled: Bool,
        optimizerBusy: Bool,
        now: Date,
        onCompleted: @escaping @Sendable (UInt64, Int) -> Void
    )
    func recordManualOrphanReclaim(count: Int)
    func cancel()
}

public final class AutopilotCoordinator: AutopilotCoordinating, @unchecked Sendable {
    public typealias OrphanReclaimer = @Sendable (MCPTopologySnapshot, Int) -> (reclaimedCount: Int, freedRSSBytes: UInt64)

    private let lock = NSLock()
    private let queue = DispatchQueue(label: "com.aibro.plugin.mac-monitor.autopilot", qos: .utility)

    private let homeDirectory: URL
    private let runningAppsProvider: any RunningAppBundleProviding
    private let orphanReclaimer: OrphanReclaimer
    private let minAutoHygieneBytes: UInt64
    private let autoHygieneIntervalSeconds: TimeInterval
    private let orphanMinAgeSeconds: Int

    private var history = AutopilotHistoryRecord()
    private var persistenceURL: URL?
    private var consecutiveHeavyTicks = 0
    private var consecutiveIdleTicks = 0
    private var autoKeepAwakeLatched = false
    private var isAutoHygieneRunning = false
    private var isOrphanPatrolRunning = false
    private var lastOrphanCheckAt: Date = .distantPast
    private var lastDeferredUpdateProbeAt: Date = .distantPast
    private var isCancelled = false

    public init(
        homeDirectory: URL? = nil,
        runningAppsProvider: any RunningAppBundleProviding = ProcessBundleIdentifierProvider(),
        orphanReclaimer: @escaping OrphanReclaimer = { topology, minAge in
            let eligiblePIDs = Set(
                topology.servers
                    .filter { $0.isOrphan && $0.orphanDurationSeconds >= TimeInterval(minAge) }
                    .map(\.pid)
            )
            guard !eligiblePIDs.isEmpty else { return (0, 0) }
            let res = ProcessAndMCPAnalyzer.reclaimOrphanMCPProcesses(candidatePIDs: eligiblePIDs)
            return (res.reclaimedCount, res.reclaimedBytes)
        },
        minAutoHygieneBytes: UInt64 = 256 * 1_048_576,
        autoHygieneIntervalSeconds: TimeInterval = 6.0 * 3_600.0,
        orphanMinAgeSeconds: Int = 600
    ) {
        self.homeDirectory = homeDirectory ?? FileManager.default.homeDirectoryForCurrentUser
        self.runningAppsProvider = runningAppsProvider
        self.orphanReclaimer = orphanReclaimer
        self.minAutoHygieneBytes = minAutoHygieneBytes
        self.autoHygieneIntervalSeconds = max(60.0, autoHygieneIntervalSeconds)
        self.orphanMinAgeSeconds = max(60, orphanMinAgeSeconds)
    }

    public func configureDataDirectory(_ path: String?) {
        guard let trimmed = path?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return
        }
        let target = URL(fileURLWithPath: trimmed, isDirectory: true)
            .appendingPathComponent("autopilot-state.json", isDirectory: false)
        var loadedRecord: AutopilotHistoryRecord?
        if let data = try? Data(contentsOf: target) {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            loadedRecord = try? decoder.decode(AutopilotHistoryRecord.self, from: data)
        }
        lock.withLock {
            persistenceURL = target
            if let loadedRecord {
                history = loadedRecord
            }
        }
    }

    public func currentState(smartKeepAwakeActive: Bool = false) -> AutopilotUIState {
        lock.withLock {
            AutopilotUIState(
                autoCleanRuns: history.autoCleanRuns,
                autoReclaimedBytes: history.autoReclaimedBytes,
                autoReclaimedOrphanMCPCount: history.autoReclaimedOrphanMCPCount,
                lastAutoCleanAt: history.lastAutoCleanAt,
                smartKeepAwakeActive: smartKeepAwakeActive
            )
        }
    }

    public func recordManualOrphanReclaim(count: Int) {
        guard count > 0 else { return }
        lock.withLock {
            history.autoReclaimedOrphanMCPCount += count
            history.lastOrphanReclaimAt = .now
        }
        persist()
    }

    public func cancel() {
        lock.withLock { isCancelled = true }
    }

    // MARK: 1. Smart Workload Keep-Awake Guard (2-tick activate, 3-tick release hysteresis)

    private static let containerRuntimeIDs: Set<String> = [
        "orbstack", "docker", "podman", "lima", "apple-container",
    ]

    public static func isSustainedHeavyAIWorkload(_ snapshot: MacSystemSnapshot) -> Bool {
        let localInferenceCPU = snapshot.localAIRuntimes
            .filter { !containerRuntimeIDs.contains($0.id) }
            .reduce(0.0) { $0 + $1.cpuPercent }
        if localInferenceCPU >= 35.0 { return true }
        if !snapshot.localAIRuntimes.isEmpty && (snapshot.gpu.deviceUtilization ?? 0) >= 55.0 { return true }
        if snapshot.aiProcessFootprint.totalCPUPercent >= 85.0 { return true }
        return false
    }

    public func evaluateWorkloadKeepAwake(
        snapshot: MacSystemSnapshot,
        autopilotEnabled: Bool,
        displayPower: any DisplayPowerControlling,
        now: Date = .now
    ) {
        let shouldHoldAssertion: Bool = lock.withLock {
            guard autopilotEnabled && !isCancelled else {
                consecutiveHeavyTicks = 0
                consecutiveIdleTicks = 0
                autoKeepAwakeLatched = false
                return false
            }
            if Self.isSustainedHeavyAIWorkload(snapshot) {
                consecutiveHeavyTicks += 1
                consecutiveIdleTicks = 0
                if consecutiveHeavyTicks >= 2 {
                    autoKeepAwakeLatched = true
                }
            } else {
                consecutiveIdleTicks += 1
                consecutiveHeavyTicks = 0
                if consecutiveIdleTicks >= 3 {
                    autoKeepAwakeLatched = false
                }
            }
            return autoKeepAwakeLatched
        }

        displayPower.setAutoWorkloadKeepAwake(
            shouldHoldAssertion,
            power: snapshot.power,
            thermal: snapshot.cpu.thermalState,
            now: now
        )
    }

    // MARK: 2. Idle Orphan MCP Server Reclamation (`ppid == 1`, idle >= 10m)

    public func evaluateOrphanMCPPatrol(
        snapshot: MacSystemSnapshot,
        autopilotEnabled: Bool,
        now: Date = .now,
        onReclaimed: @escaping @Sendable (Int, UInt64) -> Void
    ) {
        guard autopilotEnabled else { return }
        let minAge = TimeInterval(orphanMinAgeSeconds)
        let hasStaleOrphans = snapshot.mcpTopology.servers.contains {
            $0.isOrphan && $0.orphanDurationSeconds >= minAge
        }
        guard hasStaleOrphans else { return }

        let accepted: Bool = lock.withLock {
            if isCancelled || isOrphanPatrolRunning { return false }
            if now.timeIntervalSince(lastOrphanCheckAt) < 45.0 { return false }
            isOrphanPatrolRunning = true
            lastOrphanCheckAt = now
            return true
        }
        guard accepted else { return }

        let topology = snapshot.mcpTopology
        let requiredAge = orphanMinAgeSeconds
        queue.async { [weak self] in
            guard let self else { return }
            let result = self.orphanReclaimer(topology, requiredAge)
            let cancelled = self.lock.withLock { () -> Bool in
                self.isOrphanPatrolRunning = false
                if self.isCancelled { return true }
                if result.reclaimedCount > 0 {
                    self.history.autoReclaimedOrphanMCPCount += result.reclaimedCount
                    self.history.lastOrphanReclaimAt = .now
                }
                return false
            }
            if !cancelled && result.reclaimedCount > 0 {
                self.persist()
                onReclaimed(result.reclaimedCount, result.freedRSSBytes)
            }
        }
    }

    // MARK: 3. Deferred-Until-Quit Silent AI App Upgrade

    public func evaluateDeferredSilentUpdates(
        autopilotEnabled: Bool,
        silentAutoUpdate: Bool,
        updater: any EnvironmentUpdating,
        now: Date = .now,
        onStateChange: @escaping @Sendable (EnvironmentUpdateUIState) -> Void,
        onCompleted: @escaping @Sendable (EnvironmentUpdateSummary) -> Void
    ) {
        guard autopilotEnabled && silentAutoUpdate else { return }
        let updState = updater.currentState(now: now)
        guard !updState.isBusy,
              updState.items.contains(where: { $0.status == .deferredRunning && $0.canSilentAutoUpdate }) else {
            return
        }

        let shouldProbe: Bool = lock.withLock {
            if isCancelled || now.timeIntervalSince(lastDeferredUpdateProbeAt) < 25.0 { return false }
            lastDeferredUpdateProbeAt = now
            return true
        }
        guard shouldProbe else { return }

        queue.async { [weak self] in
            guard let self, !self.lock.withLock({ self.isCancelled }) else { return }
            guard let activeBundles = self.runningAppsProvider.activeBundleIdentifiers() else { return }
            _ = updater.retryDeferredSilentUpdatesIfExited(
                activeBundleIDs: activeBundles,
                now: .now,
                onStateChange: onStateChange,
                onCompleted: onCompleted
            )
        }
    }

    // MARK: 4. Silent Idle Tier-1 Stateless Cache Hygiene

    public func runIdleAutoHygieneIfEligible(
        snapshot: MacSystemSnapshot,
        autopilotEnabled: Bool,
        optimizerBusy: Bool,
        now: Date = .now,
        onCompleted: @escaping @Sendable (UInt64, Int) -> Void
    ) {
        guard autopilotEnabled && !optimizerBusy else { return }
        // Only sweep during calm CPU & healthy battery conditions
        guard snapshot.cpu.usagePercent < 35.0 else { return }
        if snapshot.power.hasBattery && !snapshot.power.isPluggedIn && (snapshot.power.batteryPercent ?? 100) <= 35 {
            return
        }

        let shouldStart: Bool = lock.withLock {
            if isCancelled || isAutoHygieneRunning { return false }
            if let last = history.lastAutoCleanAt, now.timeIntervalSince(last) < autoHygieneIntervalSeconds {
                return false
            }
            isAutoHygieneRunning = true
            return true
        }
        guard shouldStart else { return }

        queue.async { [weak self] in
            guard let self else { return }
            let cancelCheck: () -> Bool = { [weak self] in
                self?.lock.withLock { self?.isCancelled ?? true } ?? true
            }
            guard let activeBundles = self.runningAppsProvider.activeBundleIdentifiers(), !cancelCheck() else {
                self.lock.withLock { self.isAutoHygieneRunning = false }
                return
            }

            let sweepTime = Date.now
            let aiPlan = SafeDirectorySweeper.planAIToolArtifactsCleanup(
                homeDirectory: self.homeDirectory,
                now: sweepTime,
                runningBundleIDs: activeBundles,
                isCancelled: cancelCheck
            )
            let devPlan = SafeDirectorySweeper.planDeveloperToolCacheCleanup(
                homeDirectory: self.homeDirectory,
                now: sweepTime,
                isCancelled: cancelCheck
            )
            let combinedTargets = aiPlan.targets + devPlan.targets
            let combinedBytes = combinedTargets.reduce(UInt64(0)) { $0 &+ $1.bytes }
            let combinedPlan = SafeDirectorySweeper.Plan(targets: combinedTargets)

            guard !cancelCheck(), combinedBytes >= self.minAutoHygieneBytes else {
                let shouldPersistCleanProbe = self.lock.withLock { () -> Bool in
                    self.isAutoHygieneRunning = false
                    // Record probe timestamp when clean so we do not re-scan every few minutes.
                    // IMPORTANT: inspect `self.isCancelled` directly here — NEVER call `cancelCheck()` inside `self.lock.withLock`!
                    guard !self.isCancelled else { return false }
                    self.history.lastAutoCleanAt = sweepTime
                    return true
                }
                if shouldPersistCleanProbe {
                    self.persist()
                }
                return
            }

            let result = SafeDirectorySweeper.execute(plan: combinedPlan, isCancelled: cancelCheck)
            let doneAt = Date.now
            let cancelled = self.lock.withLock { () -> Bool in
                self.isAutoHygieneRunning = false
                if self.isCancelled { return true }
                self.history.lastAutoCleanAt = doneAt
                if result.reclaimedBytes > 0 {
                    self.history.autoCleanRuns += 1
                    self.history.autoReclaimedBytes &+= result.reclaimedBytes
                }
                return false
            }
            if !cancelled {
                self.persist()
                if result.reclaimedBytes > 0 {
                    onCompleted(result.reclaimedBytes, result.removedCount)
                }
            }
        }
    }

    private func persist() {
        let (record, url) = lock.withLock { (history, persistenceURL) }
        guard let url else { return }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(record) {
            try? FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try? data.write(to: url, options: .atomic)
        }
    }
}
