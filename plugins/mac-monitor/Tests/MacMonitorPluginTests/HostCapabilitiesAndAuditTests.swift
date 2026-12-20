import CoreGraphics
import Foundation
import Testing
@testable import MacMonitorCore

// MARK: - Host v2.0.0+ Redesign & host.schedule Tests

final class SpyScheduleUpdater: EnvironmentUpdating, @unchecked Sendable {
    private let lock = NSLock()
    var checkCount = 0
    var due = true

    func configureDataDirectory(_ path: String?) {}
    func currentState(now: Date) -> EnvironmentUpdateUIState { .empty }
    func triggerCheck(
        now: Date,
        silentAutoUpdateAfterCheck: Bool,
        onStateChange: @escaping @Sendable (EnvironmentUpdateUIState) -> Void,
        onSilentCompleted: @escaping @Sendable (EnvironmentUpdateSummary) -> Void
    ) -> Bool {
        lock.withLock { checkCount += 1 }
        return true
    }
    func triggerUpdateAll(
        now: Date,
        silent: Bool,
        onStateChange: @escaping @Sendable (EnvironmentUpdateUIState) -> Void,
        onCompleted: @escaping @Sendable (EnvironmentUpdateSummary) -> Void
    ) -> Bool { false }
    func triggerUpdateItem(
        itemID: String,
        now: Date,
        onStateChange: @escaping @Sendable (EnvironmentUpdateUIState) -> Void,
        onCompleted: @escaping @Sendable (EnvironmentUpdateSummary) -> Void
    ) -> Bool { false }
    func shouldRunScheduledCheck(now: Date, intervalHours: Double) -> Bool {
        lock.withLock { due }
    }
    func dismissBanner() {}
    func cancel() {}
}

final class SpyAIStorageGovernor: AIStorageGoverning, @unchecked Sendable {
    private let lock = NSLock()
    var forcedRefreshCount = 0

    func currentState(now: Date) -> AIStorageGovernanceUIState { .empty }
    func refreshIfNeeded(
        now: Date,
        force: Bool,
        onStateChange: @escaping @Sendable (AIStorageGovernanceUIState) -> Void
    ) {
        if force {
            lock.withLock { forcedRefreshCount += 1 }
            onStateChange(.empty)
        }
    }
    func cleanItem(
        itemID: String,
        confirmationID: String?,
        retention: AIStorageRetentionPolicy,
        deleteMode: AIStorageDeleteMode,
        now: Date,
        onStateChange: @escaping @Sendable (AIStorageGovernanceUIState) -> Void
    ) {}
    func revealItem(
        itemID: String,
        now: Date,
        onStateChange: @escaping @Sendable (AIStorageGovernanceUIState) -> Void
    ) {}
    func dismissNotice() {}
    func cancel() {}
}

@Test("Main page uses streamlined v2.0.0 visual vocabulary: laptop battery ring, fan fallback segments, unified disk usedFraction, and indentLevel trees")
func mainPageStreamlinedV2VisualVocabularyAndTreeLists() throws {
    let t0 = Date(timeIntervalSince1970: 9_100_000)
    let base = makeFixtureSnapshot(now: t0)

    // 1. Laptop snapshot: 6th card renders as 12-tick precision ring (`showsValue: true`) with explicit unit `%`
    let laptopPower = PowerSnapshot(
        hasBattery: true,
        batteryPercent: 76,
        isCharging: false,
        isPluggedIn: false,
        timeRemainingMinutes: 215,
        cycleCount: 84,
        healthPercent: 95,
        condition: "正常",
        batteryTempCelsius: 31.2,
        adapterWatts: nil,
        systemPowerWatts: 13.4,
        batteryPowerWatts: 13.4
    )
    let extraDisk = DiskSnapshot(
        name: "AI Models SSD",
        mountPath: "/Volumes/AI-SSD",
        totalBytes: 2_000_000_000_000,
        availableBytes: 600_000_000_000,
        purgeableBytes: 0,
        isExternal: true,
        smartStatus: .verified
    )
    let laptopSnapshot = MacSystemSnapshot(
        timestamp: t0,
        hardware: base.hardware,
        cpu: base.cpu,
        memory: base.memory,
        gpu: base.gpu,
        network: base.network,
        diskIO: base.diskIO,
        disks: [base.disks[0], extraDisk],
        power: laptopPower,
        sensors: base.sensors,
        bluetoothDevices: base.bluetoothDevices,
        topProcesses: base.topProcesses,
        processCollectedAt: t0,
        processAlerts: [],
        zombieCount: 0,
        zombieParents: [],
        history: base.history
    )

    let mixedStorage = AIStorageGovernanceUIState(items: [
        AIStorageGovernanceItem(
            id: "codex-sessions",
            category: .codexSessions,
            titleZh: "Codex 会话日志",
            titleEn: "Codex Sessions",
            detailZh: "14 个会话文件",
            detailEn: "14 session files",
            symbol: "doc.text",
            bytes: 3_000_000_000,
            itemCount: 14,
            rootPath: "/tmp/codex",
            actionMode: .cleanableWithAgeFilter
        ),
        AIStorageGovernanceItem(
            id: "db-bloat-antigravity",
            category: .databaseBloat,
            titleZh: "Antigravity 状态库",
            titleEn: "Antigravity State DB",
            detailZh: "只读预警 · 请在应用内管理",
            detailEn: "Read-only advisory",
            symbol: "cylinder.split.1x2",
            bytes: 1_500_000_000,
            itemCount: 1,
            rootPath: "/tmp/ag.vscdb",
            actionMode: .revealOnly
        ),
    ])

    let laptopDoc = MacMonitorPresenter.pageDocument(
        snapshot: laptopSnapshot,
        options: MonitorOptions(),
        supportsBarsBlock: true,
        supportsFormAction: true,
        locale: .zhHans,
        aiStorage: mixedStorage,
        now: t0
    )
    let blocks = try #require(laptopDoc["blocks"] as? [[String: Any]])
    let metrics = try #require(blocks.first { ($0["id"] as? String) == "page-metrics" })
    let items = try #require(metrics["items"] as? [[String: Any]])
    #expect(items.count == 6)
    // Every primary card must carry an SF Symbol
    #expect(items.allSatisfy { ($0["symbol"] as? String)?.isEmpty == false })

    let powerCard = try #require(items.first { ($0["id"] as? String) == "m-power" })
    #expect(powerCard["unit"] as? String == "%")
    let powerVisual = try #require(powerCard["visual"] as? [String: Any])
    #expect(powerVisual["form"] as? String == "ring")
    #expect(powerVisual["showsValue"] as? Bool == true)

    let diskCard = try #require(items.first { ($0["id"] as? String) == "m-disk" })
    #expect(diskCard["progress"] as? Double == base.disks[0].usedFraction)
    #expect((diskCard["visual"] as? [String: Any])?["form"] as? String == "segments")
    #expect(diskCard["unit"] as? String == "TB")

    // AI Storage mixed cleanable + advisory emits 2-group indentLevel tree and zero dangling action bar
    let storageBlock = try #require(blocks.first { ($0["id"] as? String) == "page-ai-storage" })
    #expect(blocks.contains { ($0["id"] as? String) == "page-ai-storage-controls" } == false)
    let storageRows = try #require(storageBlock["rows"] as? [[String: Any]])
    #expect(storageRows.count == 4)
    #expect(storageRows[0]["id"] as? String == "ai-storage-group-cleanable")
    #expect(storageRows[0]["indentLevel"] as? Int == 0)
    #expect(storageRows[1]["indentLevel"] as? Int == 1)
    #expect((storageRows[1]["progress"] as? Double) != nil)
    #expect(storageRows[2]["id"] as? String == "ai-storage-group-advisory")
    #expect(storageRows[3]["indentLevel"] as? Int == 1)

    // Peripherals with both extra volume + Bluetooth emits 2-group indentLevel tree with unified usedFraction
    let periphBlock = try #require(blocks.first { ($0["id"] as? String) == "page-peripherals" })
    let periphRows = try #require(periphBlock["rows"] as? [[String: Any]])
    #expect(periphRows.contains { ($0["id"] as? String) == "periph-group-disks" && ($0["indentLevel"] as? Int) == 0 })
    #expect(periphRows.contains { ($0["id"] as? String) == "periph-group-bt" && ($0["indentLevel"] as? Int) == 0 })
    let extDiskRow = try #require(periphRows.first { ($0["id"] as? String) == "disk-/Volumes/AI-SSD" })
    #expect(extDiskRow["indentLevel"] as? Int == 1)
    #expect(extDiskRow["progress"] as? Double == extraDisk.usedFraction)

    // 2. Desktop fan-only fallback (no battery, no systemPowerWatts, fan present) -> `m-fan` with 12-segment LED + `unit: "RPM"`
    let fanOnlySnapshot = MacSystemSnapshot(
        timestamp: t0,
        hardware: base.hardware,
        cpu: base.cpu,
        memory: base.memory,
        gpu: base.gpu,
        network: base.network,
        diskIO: base.diskIO,
        disks: base.disks,
        power: .empty,
        sensors: base.sensors,
        bluetoothDevices: [],
        topProcesses: base.topProcesses,
        processCollectedAt: t0,
        processAlerts: [],
        zombieCount: 0,
        zombieParents: [],
        history: base.history
    )
    let fanDoc = MacMonitorPresenter.pageDocument(snapshot: fanOnlySnapshot, options: MonitorOptions(), now: t0)
    let fanBlocks = try #require(fanDoc["blocks"] as? [[String: Any]])
    let fanItems = try #require(fanBlocks.first { ($0["id"] as? String) == "page-metrics" }?["items"] as? [[String: Any]])
    let fanCard = try #require(fanItems.first { ($0["id"] as? String) == "m-fan" })
    #expect(fanCard["unit"] as? String == "RPM")
    #expect((fanCard["visual"] as? [String: Any])?["form"] as? String == "segments")
    #expect((fanCard["visual"] as? [String: Any])?["segments"] as? Int == 12)
    #expect(fanBlocks.contains { ($0["id"] as? String) == "page-peripherals" } == false)
}

@Test("A recent storage scan covers the automatic reminder, never a manual refresh or a clock rollback")
func recentStorageScanCoversOnlyAutomaticReminders() async throws {
    let dir = try makeIsolatedTempDir("storage-schedule")
    defer { try? FileManager.default.removeItem(at: dir) }
    let storage = AIStorageGovernanceCoordinator(
        homeDirectory: dir,
        runningAppsProvider: MockRunningAppsProvider(ids: []),
        scanTTL: 600
    )
    let now = Date.now
    let server = MacMonitorServer(
        collector: MockCollector(snapshot: makeFixtureSnapshot(now: now)),
        updater: SpyScheduleUpdater(),
        displayPower: MockDisplayPowerController(state: .initial),
        aiStorage: storage, writer: { _ in }, enableTimer: false
    )
    let reminder: [String: Any] = ["method": "plugin.scheduleFired", "params": ["id": "ai-storage-rescan"]]
    func completed() async throws -> Date {
        for _ in 0..<200 {
            let state = storage.currentState(now: .now)
            if !state.isScanning, let done = state.lastScannedAt { return done }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw CancellationError()
    }

    storage.refreshIfNeeded(now: now, force: false) { _ in }
    let first = try await completed()
    server.handleMessageSync(reminder, now: first.addingTimeInterval(105))
    let reused = storage.currentState(now: .now)
    #expect(!reused.isScanning && reused.lastScannedAt == first)

    server.handleMessageSync([
        "id": "manual", "method": "page.action", "params": ["actionId": "rescan-ai-storage"]
    ], now: first.addingTimeInterval(106))
    let manual = try await completed()
    #expect(manual > first)

    server.handleMessageSync(reminder, now: manual.addingTimeInterval(600))
    let expired = try await completed()
    #expect(expired > manual)
    server.handleMessageSync(reminder, now: expired.addingTimeInterval(-1))
    let afterCorrection = try await completed()
    #expect(afterCorrection > expired)
}

@Test("Startup reconciles only known interval drift and preserves pending deliveries")
func reconcileHostIntervals() throws {
    let now = Date(timeIntervalSince1970: 9_200_000)
    for (check, storage, expected) in [(21600, 1800, "ai-env-update-check"), (43200, 3600, "ai-storage-rescan")] {
        let captured = CapturedMessages()
        let updater = SpyScheduleUpdater()
        let server = MacMonitorServer(
            collector: MockCollector(snapshot: makeFixtureSnapshot(now: now)),
            updater: updater, aiStorage: SpyAIStorageGovernor(), writer: { captured.append($0) },
            enableTimer: false
        )
        server.handleMessageSync([
            "id": "hs", "method": "plugin.handshake",
            "params": ["hostVersion": "3.3.0", "hostCapabilities": ["ui.activityState", "host.schedule"],
                       "options": ["updateCheckHours": 12]],
        ], now: now)
        let req = try #require(captured.all().first { ($0["method"] as? String) == "host.schedule.list" })
        let plans: [[String: Any]] = [
            ["id": "ai-env-update-check", "kind": "interval", "everySeconds": check, "missedSlots": 1, "pendingDelivery": true],
            ["id": "ai-storage-rescan", "kind": "interval", "everySeconds": storage],
        ]
        server.handleMessageSync(["id": req["id"] as Any, "result": ["items": plans]], now: now)
        let writes = captured.all().filter { ($0["method"] as? String) == "host.schedule.set" }
        #expect(writes.count == 1)
        let params = try #require(writes.first?["params"] as? [String: Any])
        #expect(params["id"] as? String == expected)
        #expect(params["everySeconds"] as? Int == (expected == "ai-env-update-check" ? 43200 : 1800))
        #expect(updater.checkCount == 0)
        server.handleMessageSync(["method": "plugin.shutdown"], now: now)
    }
}

@Test("Server registers host.schedule tasks on v2.0.0+ hosts, dispatches plugin.scheduleFired, and skips on legacy hosts")
func hostScheduleRegistrationAndDispatchWithLegacyFallback() throws {
    let t0 = Date(timeIntervalSince1970: 9_200_000)
    let snapshot = makeFixtureSnapshot(now: t0)

    // 1. Host v2.0.0+ advertising `host.schedule`
    let captured = CapturedMessages()
    let spyUpdater = SpyScheduleUpdater()
    let spyStorage = SpyAIStorageGovernor()
    let server = MacMonitorServer(
        collector: MockCollector(snapshot: snapshot),
        updater: spyUpdater,
        aiStorage: spyStorage,
        writer: { captured.append($0) },
        enableTimer: false
    )

    server.handleMessageSync([
        "id": "hs1",
        "method": "plugin.handshake",
        "params": [
            "hostVersion": "2.0.0",
            "hostCapabilities": ["ui.bars", "ui.form", "ui.visual", "host.schedule"],
            "options": ["updateCheckHours": 4],
        ],
    ], now: t0)

    let scheduleSets = captured.all().filter { ($0["method"] as? String) == "host.schedule.set" }
    #expect(scheduleSets.count == 2)
    let updSet = try #require(scheduleSets.first { (($0["params"] as? [String: Any])?["id"] as? String) == "ai-env-update-check" })
    #expect((updSet["params"] as? [String: Any])?["kind"] as? String == "interval")
    #expect((updSet["params"] as? [String: Any])?["everySeconds"] as? Int == 14_400)
    let storageSet = try #require(scheduleSets.first { (($0["params"] as? [String: Any])?["id"] as? String) == "ai-storage-rescan" })
    #expect((storageSet["params"] as? [String: Any])?["everySeconds"] as? Int == 1_800)

    // Host JSON-RPC response to `host.schedule.set` must be silently ignored (zero error frame)
    server.handleMessageSync([
        "jsonrpc": "2.0",
        "id": updSet["id"] as Any,
        "result": ["id": "ai-env-update-check", "nextFireAt": "2026-12-09T14:00:00Z"],
    ], now: t0.addingTimeInterval(0.1))
    #expect(captured.all().contains { $0["error"] != nil } == false)

    // Changing `updateCheckHours` re-syncs only `ai-env-update-check`
    server.handleMessageSync([
        "method": "plugin.optionsChanged",
        "params": ["updateCheckHours": 12],
    ], now: t0.addingTimeInterval(0.2))
    let updatedSets = captured.all().filter { ($0["method"] as? String) == "host.schedule.set" }
    #expect(updatedSets.count == 3)
    #expect((updatedSets.last?["params"] as? [String: Any])?["everySeconds"] as? Int == 43_200)

    // Dispatching `plugin.scheduleFired` triggers updater check & AI storage forced rescan + page invalidation
    server.handleMessageSync([
        "method": "plugin.scheduleFired",
        "params": ["id": "ai-env-update-check", "scheduledFor": "2026-12-09T14:00:00Z", "lateBySeconds": 5],
    ], now: t0.addingTimeInterval(1.0))
    #expect(spyUpdater.checkCount == 1)

    let invBefore = captured.all().filter { ($0["method"] as? String) == "host.ui.invalidate" }.count
    server.handleMessageSync([
        "method": "plugin.scheduleFired",
        "params": ["id": "ai-storage-rescan", "scheduledFor": "2026-12-09T14:30:00Z", "lateBySeconds": 0],
    ], now: t0.addingTimeInterval(2.0))
    #expect(spyStorage.forcedRefreshCount == 1)
    let invAfter = captured.all().filter { ($0["method"] as? String) == "host.ui.invalidate" }.count
    #expect(invAfter == invBefore + 1)

    // 2. Legacy host without `host.schedule` capability must NOT emit `host.schedule.set`
    let legacyCaptured = CapturedMessages()
    let legacyServer = MacMonitorServer(
        collector: MockCollector(snapshot: snapshot),
        writer: { legacyCaptured.append($0) },
        enableTimer: false
    )
    legacyServer.handleMessageSync([
        "id": "hs-legacy",
        "method": "plugin.handshake",
        "params": [
            "hostVersion": "1.3.8",
            "hostCapabilities": ["ui.bars", "ui.bentoMetrics"],
        ],
    ], now: t0)
    #expect(legacyCaptured.all().contains { ($0["method"] as? String) == "host.schedule.set" } == false)
}

// MARK: - Host v2.7.0 CancellationError Protection (Invalidate Coalescing & Quantized Menu Bar Dedupe)

final class BurstSpyOptimizer: SystemOptimizing, @unchecked Sendable {
    func plannedSteps(now: Date) -> [OptimizationStepKind] { [] }
    private let lock = NSLock()
    private var state: OptimizationUIState = .idle
    private var savedOnStateChange: (@Sendable (OptimizationUIState) -> Void)?
    private var savedOnCompleted: (@Sendable (OptimizationSummary) -> Void)?

    func configureDataDirectory(_ path: String?) {}
    func currentState(now: Date) -> OptimizationUIState { lock.withLock { state } }
    func dismissBanner() { lock.withLock { state = .idle } }
    func cancel() {}

    func startIfEligible(
        now: Date,
        locale: MonitorLocale,
        onStateChange: @escaping @Sendable (OptimizationUIState) -> Void,
        onCompleted: @escaping @Sendable (OptimizationSummary) -> Void
    ) -> OptimizationStartOutcome {
        lock.withLock {
            state = OptimizationUIState(
                phase: .running(
                    stepIndex: 1, totalSteps: 6, currentStep: .aiUpdaterResiduals,
                    progressFraction: 0.08, reclaimedBytesSoFar: 0, removedItemsSoFar: 0, startedAt: now
                )
            )
            savedOnStateChange = onStateChange
            savedOnCompleted = onCompleted
        }
        return .started
    }

    func fireProgressBurst(count: Int, now: Date) {
        let cb = lock.withLock { savedOnStateChange }
        for i in 1...count {
            let frac = min(0.95, 0.10 + Double(i) * 0.04)
            let s = OptimizationUIState(
                phase: .running(
                    stepIndex: min(6, 1 + i / 4), totalSteps: 6, currentStep: .aiToolArtifacts,
                    progressFraction: frac, reclaimedBytesSoFar: UInt64(i) * 2_000_000,
                    removedItemsSoFar: i, startedAt: now
                )
            )
            lock.withLock { state = s }
            cb?(s)
        }
    }

    func finishBurst(now: Date) {
        let (cb, done) = lock.withLock { (savedOnStateChange, savedOnCompleted) }
        let summary = OptimizationSummary(
            completedAt: now, succeededSteps: 6, totalSteps: 6,
            reclaimedBytes: 40_000_000, removedItems: 20, durationSeconds: 0.5,
            totalRuns: 1, lifetimeReclaimedBytes: 40_000_000
        )
        let finalState = OptimizationUIState(phase: .finished(summary: summary, dismissed: false))
        lock.withLock { state = finalState }
        cb?(finalState)
        done?(summary)
    }
}

final class ScanningPhaseAIStorageSpy: AIStorageGoverning, @unchecked Sendable {
    func currentState(now: Date) -> AIStorageGovernanceUIState { .empty }
    func refreshIfNeeded(
        now: Date,
        force: Bool,
        onStateChange: @escaping @Sendable (AIStorageGovernanceUIState) -> Void
    ) {
        // Simulates real coordinator: emits `isScanning: true` first, then final `!isScanning` result
        onStateChange(AIStorageGovernanceUIState(items: [], isScanning: true))
        onStateChange(AIStorageGovernanceUIState(items: [], isScanning: false, lastScannedAt: now))
    }
    func cleanItem(itemID: String, confirmationID: String?, retention: AIStorageRetentionPolicy, deleteMode: AIStorageDeleteMode, now: Date, onStateChange: @escaping @Sendable (AIStorageGovernanceUIState) -> Void) {}
    func revealItem(itemID: String, now: Date, onStateChange: @escaping @Sendable (AIStorageGovernanceUIState) -> Void) {}
    func dismissNotice() {}
    func cancel() {}
}

@Test("Server coalesces rapid optimize-now invalidation bursts, skips scanning-start empty redraws, and avoids render stalls")
func coalescesInvalidateStormDuringOptimizationAndAvoidsRenderStalls() throws {
    let t0 = Date(timeIntervalSince1970: 9_300_000)
    let snapshot = makeFixtureSnapshot(now: t0)
    let collector = MockCollector(snapshot: snapshot)
    let burstOptimizer = BurstSpyOptimizer()
    let storageSpy = ScanningPhaseAIStorageSpy()
    let captured = CapturedMessages()

    final class TimestampRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var stamps: [Date] = []
        func record() { lock.withLock { stamps.append(.now) } }
        func count() -> Int { lock.withLock { stamps.count } }
        func slice(from idx: Int) -> [Date] { lock.withLock { Array(stamps.dropFirst(idx)) } }
    }
    let invStamps = TimestampRecorder()

    let server = MacMonitorServer(
        collector: collector,
        optimizer: burstOptimizer,
        displayPower: MockDisplayPowerController(state: .initial),
        aiStorage: storageSpy,
        writer: { msg in
            captured.append(msg)
            if (msg["method"] as? String) == "host.ui.invalidate" {
                invStamps.record()
            }
        },
        enableTimer: false,
        coalesceInvalidates: true,
        minUIInvalidateSpacing: 0.20
    )

    server.handleMessageSync([
        "id": "hs",
        "method": "plugin.handshake",
        "params": ["hostVersion": "2.7.0", "hostCapabilities": ["ui.bars", "ui.form", "ui.visual", "host.schedule"]],
    ], now: t0)
    Thread.sleep(forTimeInterval: 0.05)

    // 1. Trigger optimize-now: page.action replies immediately, and 20 rapid progress callbacks coalesce instead of bursting 20 invalidates!
    let invStartIndex = invStamps.count()
    server.handleMessageSync(["id": "act1", "method": "page.action", "params": ["actionId": "optimize-now"]], now: t0)

    // While running, `page.render` MUST reuse cache even when processAge is stale (zero `/bin/ps` stall!)
    collector.simulatedProcessAge = 15.0
    let procBefore = collector.processCount
    let fastBefore = collector.fastCount
    server.handleMessageSync(["id": "pr-run", "method": "page.render", "params": [:]], now: t0.addingTimeInterval(0.05))
    #expect(collector.processCount == procBefore)
    #expect(collector.fastCount == fastBefore)

    // Fire 20 rapid progress callbacks + immediate completion burst back-to-back
    burstOptimizer.fireProgressBurst(count: 20, now: t0.addingTimeInterval(0.06))
    burstOptimizer.finishBurst(now: t0.addingTimeInterval(0.08))

    // Wait for trailing coalesced flush (spacing is 200ms)
    Thread.sleep(forTimeInterval: 0.35)
    let actionInvalidates = invStamps.slice(from: invStartIndex)
    #expect(actionInvalidates.count >= 1, "final coalesced invalidation must still be delivered")
    #expect(actionInvalidates.count <= 2, "20 rapid callbacks + completion must coalesce instead of flooding Host v2.7.0 (got \(actionInvalidates.count))")
    for idx in 1..<actionInvalidates.count {
        let gap = actionInvalidates[idx].timeIntervalSince(actionInvalidates[idx - 1])
        #expect(gap >= 0.15, "back-to-back invalidates (\(gap)s) would trigger Swift.CancellationError on Host v2.7.0")
    }

    // 2. `aiStorage.refreshIfNeeded` emitting `isScanning: true` then `false` must only trigger ONE page invalidate
    let syncCaptured = CapturedMessages()
    let syncServer = MacMonitorServer(
        collector: MockCollector(snapshot: snapshot),
        displayPower: MockDisplayPowerController(state: .initial),
        aiStorage: storageSpy,
        writer: { syncCaptured.append($0) },
        enableTimer: false,
        coalesceInvalidates: false
    )
    let beforeScan = syncCaptured.all().filter { ($0["method"] as? String) == "host.ui.invalidate" }.count
    syncServer.handleMessageSync([
        "method": "plugin.scheduleFired",
        "params": ["id": "ai-storage-rescan"],
    ], now: t0)
    let afterScan = syncCaptured.all().filter { ($0["method"] as? String) == "host.ui.invalidate" }.count
    #expect(afterScan - beforeScan == 1, "isScanning=true must not trigger a phantom duplicate page invalidate")
}

@Test("Menu bar deduplication quantizes gaugeFraction jitter while pushing immediately on locale change")
func menuBarDedupeQuantizesGaugeAndSyncsLocale() throws {
    let t0 = Date(timeIntervalSince1970: 9_400_000)
    let base = makeFixtureSnapshot(now: t0)
    func snapshotWithCPU(_ cpuPct: Double) -> MacSystemSnapshot {
        let cpu = CPUSnapshot(
            usagePercent: cpuPct,
            perCoreUsage: base.cpu.perCoreUsage,
            load1: base.cpu.load1,
            load5: base.cpu.load5,
            load15: base.cpu.load15,
            logicalCores: base.cpu.logicalCores,
            tiers: base.cpu.tiers,
            thermalState: base.cpu.thermalState
        )
        return MacSystemSnapshot(
            timestamp: t0, hardware: base.hardware, cpu: cpu, memory: base.memory, gpu: base.gpu,
            network: base.network, diskIO: base.diskIO, disks: base.disks, power: base.power,
            sensors: base.sensors, bluetoothDevices: base.bluetoothDevices, topProcesses: base.topProcesses,
            processCollectedAt: t0, processAlerts: [], zombieCount: 0, zombieParents: [], history: base.history
        )
    }

    let collector = MockCollector(snapshot: snapshotWithCPU(12.11))
    let captured = CapturedMessages()
    let server = MacMonitorServer(
        collector: collector,
        displayPower: MockDisplayPowerController(state: .initial),
        writer: { captured.append($0) },
        enableTimer: false
    )

    server.handleMessageSync(["id": "h1", "method": "plugin.handshake", "params": ["locale": "zh-Hans"]], now: t0)
    let pushesAfterHandshake = captured.all().filter { ($0["method"] as? String) == "host.menubar.push" }.count
    #expect(pushesAfterHandshake == 1)

    // Tiny float jitter (12.11% -> 12.39%) rounds to same 12% -> MUST NOT re-push menu bar!
    collector.snapshotTemplate = snapshotWithCPU(12.39)
    server.refreshAndPush(now: t0.addingTimeInterval(3.0), forceProcesses: false, forceInvalidate: false)
    let pushesAfterJitter = captured.all().filter { ($0["method"] as? String) == "host.menubar.push" }.count
    #expect(pushesAfterJitter == pushesAfterHandshake, "sub-percent float jitter should be deduplicated")

    // Real 1%+ change (12.39% -> 15.2%) -> MUST push!
    collector.snapshotTemplate = snapshotWithCPU(15.2)
    server.refreshAndPush(now: t0.addingTimeInterval(6.0), forceProcesses: false, forceInvalidate: false)
    let pushesAfterDelta = captured.all().filter { ($0["method"] as? String) == "host.menubar.push" }.count
    #expect(pushesAfterDelta == pushesAfterHandshake + 1)

    // Locale switch -> MUST force push & update signature
    server.handleMessageSync(["method": "plugin.localeChanged", "params": ["locale": "en"]], now: t0.addingTimeInterval(7.0))
    let pushesAfterLocale = captured.all().filter { ($0["method"] as? String) == "host.menubar.push" }.count
    #expect(pushesAfterLocale == pushesAfterDelta + 1)
}

@Test("Host v2.7.1 upgrades: ui.activityState running/done, shared log sparklines, honest single-display sleep label, CJK badge width, and exact AI storage group totals")
func hostV271ActivityStateAndPolishInvariants() throws {
    let t0 = Date(timeIntervalSince1970: 9_500_000)
    let snapshot = makeFixtureSnapshot(now: t0)
    let opts = MonitorOptions()

    // 1. Native v2.7.1 `state: "running" | "done"` on optimization row, popover hero, update hero, storage row, and update rows
    let runOpt = OptimizationUIState(
        phase: .running(stepIndex: 2, totalSteps: 6, currentStep: .aiToolArtifacts, progressFraction: 0.4, reclaimedBytesSoFar: 4_000_000, removedItemsSoFar: 3, startedAt: t0)
    )
    let doneOpt = OptimizationUIState(
        phase: .finished(summary: OptimizationSummary(
            completedAt: t0, succeededSteps: 6, totalSteps: 6, reclaimedBytes: 25_000_000,
            removedItems: 12, durationSeconds: 1.1, totalRuns: 2, lifetimeReclaimedBytes: 50_000_000
        ), dismissed: false)
    )
    let runOptBlock = try #require(MacMonitorPresenter.optimizationCalloutBlock(state: runOpt, now: t0, compact: false, locale: .zhHans))
    #expect(((runOptBlock["rows"] as? [[String: Any]])?.first)?["state"] as? String == "running")
    let doneOptBlock = try #require(MacMonitorPresenter.optimizationCalloutBlock(state: doneOpt, now: t0, compact: false, locale: .zhHans))
    #expect(((doneOptBlock["rows"] as? [[String: Any]])?.first)?["state"] as? String == "done")

    let runPop = MacMonitorPresenter.popoverDocument(snapshot: snapshot, options: opts, locale: .zhHans, optimization: runOpt, now: t0)
    let runPopHero = try #require((runPop["blocks"] as? [[String: Any]])?.first { ($0["id"] as? String) == "pop-hero" })
    #expect(runPopHero["state"] as? String == "running")
    let donePop = MacMonitorPresenter.popoverDocument(snapshot: snapshot, options: opts, locale: .zhHans, optimization: doneOpt, now: t0)
    let donePopHero = try #require((donePop["blocks"] as? [[String: Any]])?.first { ($0["id"] as? String) == "pop-hero" })
    #expect(donePopHero["state"] as? String == "done")

    let updChecking = EnvironmentUpdateUIState(phase: .checking(progressFraction: 0.35, detail: "npm"), items: [], lastCheckedAt: nil)
    let updBanner = try #require(MacMonitorPresenter.updateBannerBlock(state: updChecking, now: t0, compact: false, locale: .zhHans))
    #expect(updBanner["state"] as? String == "running")
    let updDoneState = EnvironmentUpdateUIState(
        phase: .finished(summary: EnvironmentUpdateSummary(
            completedAt: t0, updatedCount: 1, deferredCount: 0, failedCount: 0, totalAttempted: 1,
            durationSeconds: 1.0, wasSilent: false, updatedNames: ["Cursor"]
        ), dismissed: false),
        items: [
            EnvironmentSoftwareItem(id: "cursor", name: "Cursor", kind: .aiApp, sourceLabel: "AI 应用", installedVersion: "2.0", latestVersion: "2.0", status: .updated),
            EnvironmentSoftwareItem(id: "codex", name: "codex", kind: .cli, sourceLabel: "npm", installedVersion: "1.0", latestVersion: "1.1", status: .updating),
        ],
        lastCheckedAt: t0
    )
    let updDoneBanner = try #require(MacMonitorPresenter.updateBannerBlock(state: updDoneState, now: t0, compact: false, locale: .zhHans))
    #expect(updDoneBanner["state"] as? String == "done")
    let expandedUpd = MacMonitorPresenter.environmentUpdatesBlocks(state: updDoneState, options: opts, expanded: true, locale: .zhHans)
    let updListBlock = try #require(expandedUpd.blocks.first { ($0["id"] as? String) == "page-updates" })
    let updRows = try #require(updListBlock["rows"] as? [[String: Any]])
    #expect(updRows.first { ($0["id"] as? String) == "env-cursor" }?["state"] as? String == "done")
    #expect(updRows.first { ($0["id"] as? String) == "env-codex" }?["state"] as? String == "running")

    // 2. Shared log rate normalization: idle 3 KB/s stays calm (<0.5), 10 MB/s hits 1.0, RX & TX share scale
    let idlePair = TelemetryAlgorithms.normalizeLogRatePair(primary: [3_072, 2_048, 4_096], secondary: [1_024, 2_048, 1_536], floor: 65_536)
    #expect((idlePair.primary.max() ?? 1.0) < 0.50, "idle 3-4 KB/s must not stretch to 1.0 full height")
    #expect((idlePair.primary.max() ?? 0.0) > 0.25, "idle 3-4 KB/s should still remain visibly above zero")
    #expect((idlePair.secondary.max() ?? 1.0) < (idlePair.primary.max() ?? 0.0))

    let activePair = TelemetryAlgorithms.normalizeLogRatePair(primary: [51_200, 10_485_760], secondary: [51_200, 102_400], floor: 65_536)
    #expect(abs(activePair.primary[1] - 1.0) < 0.001)
    #expect(activePair.primary[0] > 0.35 && activePair.primary[0] < 0.55)
    #expect(activePair.secondary[1] < activePair.primary[1])

    // 3. Single-display desktop (no built-in display, 1 external monitor) labels sleep action honestly as "息屏" / "关闭屏幕"
    let singleDesktop = DisplayPowerState(hasBuiltinDisplay: false, activeExternalDisplayCount: 1, externalDisplayNames: ["Studio Display"])
    let popDesktop = MacMonitorPresenter.popoverDocument(snapshot: snapshot, options: opts, locale: .zhHans, displayPower: singleDesktop, now: t0)
    let popDesktopAct = try #require((popDesktop["blocks"] as? [[String: Any]])?.first { ($0["id"] as? String) == "pop-actions" }?["items"] as? [[String: Any]])
    #expect(popDesktopAct.first { ($0["id"] as? String) == "toggle-external-display" }?["title"] as? String == "息屏")
    let pageDesktop = MacMonitorPresenter.pageDocument(snapshot: snapshot, options: opts, locale: .zhHans, displayPower: singleDesktop, now: t0)
    let pageDesktopPeriphRows = try #require((pageDesktop["blocks"] as? [[String: Any]])?.first { ($0["id"] as? String) == "page-peripherals" }?["rows"] as? [[String: Any]])
    let pageDesktopExtRow = try #require(pageDesktopPeriphRows.first { ($0["id"] as? String) == "periph-external-display" })
    #expect((pageDesktopExtRow["action"] as? [String: Any])?["title"] as? String == "关闭屏幕")

    // 4. CJK-aware display-width truncation prevents wide Chinese BT names from crushing the card label
    #expect(MacMonitorPresenter.truncateDisplayWidth("小米蓝牙语音遥控器", maxUnits: 12) == "小米蓝牙语音…")
    #expect(MacMonitorPresenter.truncateDisplayWidth("AirPods Pro", maxUnits: 12) == "AirPods Pro")

    // 5. Collapsed AI storage governance shows full group totals reconciling with section total, plus `state: "running"` while cleaning
    let manyStorageItems: [AIStorageGovernanceItem] = (1...6).map { i in
        AIStorageGovernanceItem(
            id: "clean-\(i)", category: .codexSessions, titleZh: "可清 \(i)", titleEn: "Clean \(i)",
            detailZh: "详情", detailEn: "Detail", symbol: "doc.text",
            bytes: 1_073_741_824, itemCount: 1, rootPath: "/tmp/c\(i)", actionMode: .cleanableWithAgeFilter
        )
    } + [
        AIStorageGovernanceItem(
            id: "adv-1", category: .databaseBloat, titleZh: "只读库", titleEn: "Advisory DB",
            detailZh: "只读", detailEn: "Read-only", symbol: "cylinder.split.1x2",
            bytes: 536_870_912, itemCount: 1, rootPath: "/tmp/a1", actionMode: .revealOnly
        ),
    ]
    let storageState = AIStorageGovernanceUIState(items: manyStorageItems, isCleaningItemID: "clean-1")
    let storageBlocks = MacMonitorPresenter.aiStorageGovernanceBlocks(state: storageState, expanded: false, supportsFormAction: true, locale: .zhHans, now: t0)
    let storageRows = try #require((storageBlocks.first { ($0["id"] as? String) == "page-ai-storage" })?["rows"] as? [[String: Any]])
    let cleanGroup = try #require(storageRows.first { ($0["id"] as? String) == "ai-storage-group-cleanable" })
    let advGroup = try #require(storageRows.first { ($0["id"] as? String) == "ai-storage-group-advisory" })
    #expect(cleanGroup["value"] as? String == "6.00 GB", "collapsed group header must show full 6 GB cleanable total")
    #expect(advGroup["value"] as? String == "512 MB", "advisory group must stay visible even when top-5 are all cleanable")
    let cleaningRow = try #require(storageRows.first { ($0["id"] as? String) == "ai-storage-clean-1" })
    #expect(cleaningRow["state"] as? String == "running")
}

@Test("Holistic v2.2.8 upgrade: 4-layer main page order, single idle header action, local AI runtimes, AI footprint, adaptive popover 4th card, AC battery drain alert, ModelScope advisory, and silent piggyback update check")
func holisticLayoutLocalAIAndAdaptivePopoverInvariants() throws {
    let t0 = Date(timeIntervalSince1970: 9_600_000)
    let base = makeFixtureSnapshot(now: t0)
    let opts = MonitorOptions()

    // 1. Ollama `/api/ps` parsing + local AI runtime detection + AI process footprint
    let ollamaJSON = Data(#"{"models":[{"name":"qwen2.5:14b","size":9000000000,"size_vram":9000000000},{"name":"nomic-embed-text","size":274000000,"size_vram":274000000}]}"#.utf8)
    let parsedModels = TelemetryAlgorithms.parseOllamaPSResponse(ollamaJSON)
    #expect(parsedModels.count == 2)
    #expect(parsedModels[0].name == "qwen2.5:14b")
    #expect(parsedModels[0].vramBytes == 9_000_000_000)

    let sampleProcs: [ProcessSnapshot] = [
        ProcessSnapshot(pid: 10, ppid: 1, state: "S", name: "ollama", command: "/opt/homebrew/bin/ollama", cpuPercent: 12.0, memoryPercent: 2.0, rssBytes: 400_000_000),
        ProcessSnapshot(pid: 11, ppid: 1, state: "S", name: "Cursor", command: "/Applications/Cursor.app/Contents/MacOS/Cursor", cpuPercent: 18.0, memoryPercent: 8.0, rssBytes: 1_500_000_000),
        ProcessSnapshot(pid: 12, ppid: 11, state: "S", name: "Cursor Helper (Renderer)", command: "/Applications/Cursor.app/Contents/Frameworks/Cursor Helper (Renderer).app/Contents/MacOS/Cursor Helper (Renderer)", cpuPercent: 24.0, memoryPercent: 12.0, rssBytes: 2_500_000_000),
        ProcessSnapshot(pid: 13, ppid: 1, state: "S", name: "LM Studio", command: "/Applications/LM Studio.app/Contents/MacOS/LM Studio", cpuPercent: 3.0, memoryPercent: 5.0, rssBytes: 1_200_000_000),
        ProcessSnapshot(pid: 14, ppid: 1, state: "S", name: "OrbStack", command: "/Applications/OrbStack.app/Contents/MacOS/OrbStack", cpuPercent: 4.0, memoryPercent: 10.0, rssBytes: 3_000_000_000),
        ProcessSnapshot(pid: 15, ppid: 1, state: "S", name: "Safari", command: "/Applications/Safari.app/Contents/MacOS/Safari", cpuPercent: 5.0, memoryPercent: 4.0, rssBytes: 800_000_000),
    ]
    let runtimes = TelemetryAlgorithms.detectLocalAIRuntimes(from: sampleProcs, ollamaModels: parsedModels)
    #expect(runtimes.map(\.id) == ["ollama", "orbstack", "lm-studio"])
    #expect(runtimes[0].loadedModels.count == 2)
    #expect(runtimes[0].effectiveMemoryBytes == 9_274_000_000)

    let footprint = TelemetryAlgorithms.computeAIProcessFootprint(from: sampleProcs)
    // Ollama + Cursor (aggregated) + LM Studio = 3 AI tools (Safari & OrbStack excluded from AI tools total)
    #expect(footprint.appCount == 3)
    #expect(footprint.totalRSSBytes == 5_600_000_000)
    #expect(abs(footprint.totalCPUPercent - 57.0) < 0.01)

    // 2. Plugged-in battery drain detection + Layer 1 alert + 4-layer main page ordering
    let drainingLaptopPower = PowerSnapshot(
        hasBattery: true, batteryPercent: 62, isCharging: false, isPluggedIn: true,
        timeRemainingMinutes: nil, cycleCount: 80, healthPercent: 96, condition: "正常",
        batteryTempCelsius: 36.0, adapterWatts: 30, systemPowerWatts: 46.0, batteryPowerWatts: 16.0
    )
    #expect(drainingLaptopPower.isPluggedInDraining == true)
    #expect(abs((drainingLaptopPower.pluggedInDrainWatts ?? 0) - 16.0) < 0.01)

    let highMemSnapshot = MemorySnapshot(
        usedBytes: 14_000_000_000, totalBytes: 16_000_000_000, usedFraction: 0.875,
        swapUsedBytes: 2_000_000_000, swapTotalBytes: 4_000_000_000,
        pressureLabel: "偏高", pressureLevel: 2
    )
    let richSnap = MacSystemSnapshot(
        timestamp: t0,
        hardware: base.hardware,
        cpu: base.cpu,
        memory: highMemSnapshot,
        gpu: base.gpu,
        network: base.network,
        diskIO: base.diskIO,
        disks: base.disks,
        power: drainingLaptopPower,
        sensors: base.sensors,
        bluetoothDevices: base.bluetoothDevices,
        topProcesses: TelemetryAlgorithms.aggregateProcessesByApp(sampleProcs, sortBy: "cpu", limit: 6),
        processCollectedAt: t0,
        processAlerts: [],
        zombieCount: 0,
        zombieParents: [],
        history: base.history,
        localAIRuntimes: runtimes,
        aiProcessFootprint: footprint
    )

    let primaryAlert = try #require(MacMonitorPresenter.evaluatePrimaryAlert(snapshot: richSnap, options: opts, locale: .zhHans))
    #expect(primaryAlert.id == "alert-power-drain")

    let storageState = AIStorageGovernanceUIState(items: [
        AIStorageGovernanceItem(
            id: "codex-sessions", category: .codexSessions, titleZh: "Codex 会话", titleEn: "Codex Sessions",
            detailZh: "10 个文件", detailEn: "10 files", symbol: "doc.text",
            bytes: 1_073_741_824, itemCount: 10, rootPath: "/tmp/codex", actionMode: .cleanableWithAgeFilter
        ),
    ])
    let page = MacMonitorPresenter.pageDocument(
        snapshot: richSnap,
        options: opts,
        supportsBarsBlock: true,
        locale: .zhHans,
        updates: .empty,
        aiStorage: storageState,
        now: t0
    )

    // Steady-state headerActions anchors `[optimize-now (primary), toggle-keep-awake (secondary)]` (zero floating quick-controls bar)
    let headerActions = try #require(page["headerActions"] as? [[String: Any]])
    #expect(headerActions.count == 2)
    #expect(headerActions[0]["id"] as? String == "optimize-now")
    #expect(headerActions[0]["style"] as? String == "primary")
    #expect(headerActions[1]["id"] as? String == "toggle-keep-awake")
    #expect(headerActions[1]["style"] as? String == "secondary")

    // Verify strict 4-layer progressive block order with zero floating action strips:
    // Layer 1 (alerts) -> Layer 2 (metrics -> local-ai -> processes) -> Layer 3 (ai-storage -> updates) -> Layer 4 (cpu-cores -> peripherals)
    let blockIDs = try #require(page["blocks"] as? [[String: Any]]).compactMap { $0["id"] as? String }
    #expect(!blockIDs.contains("page-quick-controls"))
    #expect(!blockIDs.contains("page-processes-controls"))
    let idxAlert = try #require(blockIDs.firstIndex(of: "alert-power-drain"))
    let idxMetrics = try #require(blockIDs.firstIndex(of: "page-metrics"))
    let idxLocalAI = try #require(blockIDs.firstIndex(of: "page-local-ai"))
    let idxProcs = try #require(blockIDs.firstIndex(of: "page-processes"))
    let idxStorage = try #require(blockIDs.firstIndex(of: "page-ai-storage"))
    let idxUpdates = try #require(blockIDs.firstIndex(of: "page-updates"))
    let idxBars = try #require(blockIDs.firstIndex(of: "page-cpu-cores"))
    let idxPeriph = try #require(blockIDs.firstIndex(of: "page-peripherals"))
    #expect(idxAlert < idxMetrics)
    #expect(idxMetrics < idxLocalAI)
    #expect(idxLocalAI < idxProcs)
    #expect(idxProcs < idxStorage)
    #expect(idxStorage < idxUpdates)
    #expect(idxUpdates < idxBars)
    #expect(idxBars < idxPeriph)

    // Processes title includes AI tools total footprint & anchored footer row nudges memory sort on pressure >= 2
    let procsBlock = try #require((page["blocks"] as? [[String: Any]])?[idxProcs])
    #expect((procsBlock["title"] as? String)?.contains("AI 工具") == true)
    let procRows = try #require(procsBlock["rows"] as? [[String: Any]])
    let sortRow = try #require(procRows.first { ($0["id"] as? String) == "proc-toggle-sort" })
    let sortAction = try #require(sortRow["action"] as? [String: Any])
    #expect(sortAction["id"] as? String == "toggle-sort")
    #expect(sortAction["style"] as? String == "secondary")
    #expect((sortAction["title"] as? String)?.contains("内存") == true)

    // Unchecked updates row lives in Layer 3 with direct `check-updates` entry
    let updBlock = try #require((page["blocks"] as? [[String: Any]])?[idxUpdates])
    let updFirstRow = try #require((updBlock["rows"] as? [[String: Any]])?.first)
    #expect(updFirstRow["id"] as? String == "env-summary-unchecked")
    #expect((updFirstRow["action"] as? [String: Any])?["id"] as? String == "check-updates")

    // Laptop m-power card reflects plugged-in draining state
    let metricItems = try #require(((page["blocks"] as? [[String: Any]])?[idxMetrics])?["items"] as? [[String: Any]])
    let powerCard = try #require(metricItems.first { ($0["id"] as? String) == "m-power" })
    #expect(powerCard["badge"] as? String == "耗电中")
    #expect(powerCard["badgeTone"] as? String == "warning")

    // 3. Adaptive 380pt popover 4th Bento card across laptop, urgent low BT, and zero-BT desktop
    let popLaptop = MacMonitorPresenter.popoverDocument(snapshot: richSnap, options: opts, locale: .zhHans, now: t0)
    let popLaptopMetrics = try #require((popLaptop["blocks"] as? [[String: Any]])?.first { ($0["id"] as? String) == "pop-metrics" }?["items"] as? [[String: Any]])
    #expect(popLaptopMetrics[3]["id"] as? String == "pm-power")
    #expect(popLaptopMetrics[3]["badge"] as? String == "耗电中")

    let lowBTLaptop = MacSystemSnapshot(
        timestamp: t0, hardware: base.hardware, cpu: base.cpu, memory: base.memory, gpu: base.gpu,
        network: base.network, diskIO: base.diskIO, disks: base.disks, power: drainingLaptopPower,
        sensors: base.sensors,
        bluetoothDevices: [BluetoothDeviceSnapshot(name: "AirPods Pro", typeLabel: "耳机", batteryPercent: 18, batteryDetail: nil, rssi: -60)],
        topProcesses: base.topProcesses, history: base.history
    )
    let popLowBT = MacMonitorPresenter.popoverDocument(snapshot: lowBTLaptop, options: opts, locale: .zhHans, now: t0)
    let popLowBTMetrics = try #require((popLowBT["blocks"] as? [[String: Any]])?.first { ($0["id"] as? String) == "pop-metrics" }?["items"] as? [[String: Any]])
    #expect(popLowBTMetrics[3]["id"] as? String == "pm-bt", "urgent <=25% Bluetooth battery must override laptop battery card")

    let zeroBTDesktop = MacSystemSnapshot(
        timestamp: t0, hardware: base.hardware, cpu: base.cpu, memory: base.memory, gpu: base.gpu,
        network: base.network, diskIO: base.diskIO, disks: base.disks, power: base.power,
        sensors: base.sensors, bluetoothDevices: [], topProcesses: base.topProcesses, history: base.history
    )
    let popZeroBT = MacMonitorPresenter.popoverDocument(snapshot: zeroBTDesktop, options: opts, locale: .zhHans, now: t0)
    let popZeroBTMetrics = try #require((popZeroBT["blocks"] as? [[String: Any]])?.first { ($0["id"] as? String) == "pop-metrics" }?["items"] as? [[String: Any]])
    #expect(popZeroBTMetrics[3]["id"] as? String == "pm-power", "desktop with 0 BT devices shows live watts instead of '蓝牙 0 台'")
    #expect(popZeroBTMetrics[3]["value"] as? String == "4.8 W")

    // 4. ModelScope local model cache scanned as strictly read-only advisory
    let tmpHome = FileManager.default.temporaryDirectory.appendingPathComponent("mac-monitor-ms-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: tmpHome) }
    let msDir = tmpHome.appendingPathComponent(".cache/modelscope/hub/Qwen", isDirectory: true)
    try FileManager.default.createDirectory(at: msDir, withIntermediateDirectories: true)
    try Data(count: 256 * 1024).write(to: msDir.appendingPathComponent("model.safetensors"))
    let msItems = AIStorageScanner.scan(homeDirectory: tmpHome, now: t0, minItemBytes: 1024, minModelBytes: 64 * 1024)
    let msItem = try #require(msItems.first { $0.id == "modelscope-models-store" })
    #expect(msItem.actionMode == .revealOnly)

    // 5. Silent background piggyback update check updates items without switching phase to `.checking`
    final class StubScanner: EnvironmentScanning, @unchecked Sendable {
        var calls = 0
        var itemsToReturn: [EnvironmentSoftwareItem] = [
            EnvironmentSoftwareItem(id: "claude", name: "Claude", kind: .aiApp, sourceLabel: "AI 应用", installedVersion: "1.0", latestVersion: "1.1", status: .updateAvailable),
        ]
        func scanEnvironment(onProgress: @escaping @Sendable (Double, String) -> Void) -> [EnvironmentSoftwareItem] {
            calls += 1
            onProgress(0.5, "checking")
            return itemsToReturn
        }
    }
    let stubScanner = StubScanner()
    let coord = EnvironmentUpdateCoordinator(scanner: stubScanner, minStepDurationSeconds: 0)
    let sem = DispatchSemaphore(value: 0)
    final class StateBox: @unchecked Sendable { var state: EnvironmentUpdateUIState? }
    let box = StateBox()
    let started = coord.triggerSilentBackgroundCheck(now: t0, minAgeSeconds: 1800) { st in
        box.state = st
        sem.signal()
    }
    #expect(started == true)
    #expect(coord.currentState(now: t0).phase == .idle, "silent piggyback check must NOT enter `.checking` phase")
    #expect(sem.wait(timeout: .now() + 2.0) == .success)
    #expect(box.state?.pendingUpdateCount == 1)
    #expect(coord.currentState(now: t0).phase == .idle)
    // Immediate repeat within minAgeSeconds is rejected
    let skipped = coord.triggerSilentBackgroundCheck(now: Date.now, minAgeSeconds: 1800) { _ in }
    #expect(skipped == false)
}

@Test("Host v2.8.0 UI primitives: mirror raw network trace, unified memory composition, wash rows, stable app IDs, arc270 split dial, auto disk segments, skyline raw CPU bars, and compact JSON float quantization")
func hostV280ChartsCompositionWashAndQuantization() throws {
    let t0 = Date(timeIntervalSince1970: 9_700_000)
    let base = makeFixtureSnapshot(now: t0)
    let opts = MonitorOptions()

    let richHistory = TelemetryHistorySnapshot(
        netRx: [0.1, 0.4, 0.7],
        netTx: [0.05, 0.15, 0.2],
        cpu: [0.2, 0.35, 0.5],
        gpu: [0.1, 0.25, 0.3],
        powerWatts: [0.2, 0.4, 0.6],
        rawNetRxBytesPerSec: [500_000, 2_200_000, 4_800_000],
        rawNetTxBytesPerSec: [120_000, 480_000, 900_000],
        rawCPUPercent: [20.123456, 35.6789, 50.1111],
        rawGPUPercent: [10.0, 25.4, 30.8],
        rawPowerWatts: [12.345, 24.678, 31.222],
        sampleSpanSeconds: 185
    )
    let memWithBreakdown = MemorySnapshot(
        usedBytes: 22_000_000_000, totalBytes: 36_000_000_000, usedFraction: 22.0 / 36.0,
        appBytes: 12_000_000_000, wiredBytes: 6_000_000_000, compressedBytes: 4_000_000_000,
        cachedBytes: 5_000_000_000, swapUsedBytes: 1_500_000_000, swapTotalBytes: 4_000_000_000,
        pressureLabel: "正常", pressureLevel: 1
    )
    let cursorA = ProcessSnapshot(pid: 1001, ppid: 1, state: "S", name: "Cursor", command: "/Applications/Cursor.app/Contents/MacOS/Cursor", cpuPercent: 28.0, memoryPercent: 10.0, rssBytes: 3_000_000_000, processCount: 6)
    let cursorB = ProcessSnapshot(pid: 9999, ppid: 1, state: "S", name: "Cursor", command: "/Applications/Cursor.app/Contents/Frameworks/Cursor Helper.app/Contents/MacOS/Cursor Helper", cpuPercent: 32.0, memoryPercent: 10.0, rssBytes: 3_000_000_000, processCount: 6)
    let snap = MacSystemSnapshot(
        timestamp: t0,
        hardware: base.hardware,
        cpu: base.cpu,
        memory: memWithBreakdown,
        gpu: base.gpu,
        network: base.network,
        diskIO: base.diskIO,
        disks: base.disks,
        power: base.power,
        sensors: base.sensors,
        bluetoothDevices: base.bluetoothDevices,
        topProcesses: [cursorA],
        processCollectedAt: t0,
        history: richHistory,
        localAIRuntimes: [LocalAIRuntimeSnapshot(id: "ollama", name: "Ollama", symbol: "cpu", port: 11434, rssBytes: 4_000_000_000)],
        aiProcessFootprint: AIProcessFootprint(appCount: 2, totalRSSBytes: 7_000_000_000, totalCPUPercent: 30.0)
    )

    // 1. Stable row ID survives helper PID changes for multi-process `.app` bundles
    let cursorID = MacMonitorPresenter.stableProcessRowID(prefix: "proc", proc: cursorA)
    #expect(cursorID.hasPrefix("proc-app-") && !cursorID.contains("/"))
    #expect(MacMonitorPresenter.stableProcessRowID(prefix: "proc", proc: cursorB) == cursorID)

    // 2. Host v2.8.0 pageDocument emits mirror raw net trace, raw CPU/GPU/power scales, auto disk segments, composition, wash rows, and skyline raw CPU bars
    let page280 = MacMonitorPresenter.pageDocument(
        snapshot: snap, options: opts, hostCapabilities: .v280, locale: .zhHans, now: t0
    )
    let blocks280 = try #require(page280["blocks"] as? [[String: Any]])
    let ids280 = blocks280.compactMap { $0["id"] as? String }
    let idxMetrics = try #require(ids280.firstIndex(of: "page-metrics"))
    let idxComp = try #require(ids280.firstIndex(of: "page-memory-composition"))
    let idxLocalAI = try #require(ids280.firstIndex(of: "page-local-ai"))
    #expect(idxComp == idxMetrics + 1 && idxComp < idxLocalAI)

    let compBlock = blocks280[idxComp]
    #expect(compBlock["type"] as? String == "composition")
    let compSegs = try #require(compBlock["segments"] as? [[String: Any]])
    #expect(compSegs.count == 5)
    #expect(compSegs.map { $0["series"] as? String } == ["series1", "series2", "series3", "series4", "series5"])

    let metricItems = try #require(blocks280[idxMetrics]["items"] as? [[String: Any]])
    let netCard = try #require(metricItems.first { ($0["id"] as? String) == "m-net" })
    let netVisual = try #require(netCard["visual"] as? [String: Any])
    #expect(netVisual["traceLayout"] as? String == "mirror")
    #expect(netVisual["curveStyle"] as? String == "smooth")
    #expect(netVisual["interactiveProbe"] as? Bool == true)
    let netScale = try #require(netVisual["scale"] as? [String: Any])
    #expect(netScale["mode"] as? String == "raw")
    #expect(netScale["unit"] as? String == "MB/s")
    #expect(netScale["labels"] as? [String] == ["-3m", "现在"])

    let cpuCard = try #require(metricItems.first { ($0["id"] as? String) == "m-cpu" })
    let cpuVisual = try #require(cpuCard["visual"] as? [String: Any])
    #expect((cpuVisual["scale"] as? [String: Any])?["mode"] as? String == "raw")
    #expect(cpuVisual["showBenchmark"] as? Bool == true)

    let diskCard = try #require(metricItems.first { ($0["id"] as? String) == "m-disk" })
    #expect((diskCard["visual"] as? [String: Any])?["segments"] as? String == "auto")
    #expect((diskCard["visual"] as? [String: Any])?["thermalGradient"] as? Bool == true)

    let procBlock = try #require(blocks280.first { ($0["id"] as? String) == "page-processes" })
    let firstProcRow = try #require((procBlock["rows"] as? [[String: Any]])?.first)
    #expect(firstProcRow["id"] as? String == cursorID)
    #expect((firstProcRow["visual"] as? [String: Any])?["form"] as? String == "wash")

    let localAIRow = try #require((blocks280[idxLocalAI]["rows"] as? [[String: Any]])?.first)
    #expect((localAIRow["visual"] as? [String: Any])?["form"] as? String == "wash")

    let barsBlock = try #require(blocks280.first { ($0["id"] as? String) == "page-cpu-cores" })
    #expect((barsBlock["visual"] as? [String: Any])?["barStyle"] as? String == "skyline")
    #expect((barsBlock["visual"] as? [String: Any])?["thermalGradient"] as? Bool == true)
    #expect((barsBlock["scale"] as? [String: Any])?["mode"] as? String == "raw")
    let barItems = try #require(barsBlock["items"] as? [[String: Any]])
    #expect(barItems.contains { ($0["highlight"] as? Bool) == true })

    // 3. Compact JSON quantization: zero IEEE-754 floating-point trailing garbage in serialized payload
    let jsonData = try JSONSerialization.data(withJSONObject: page280, options: [])
    let jsonStr = String(decoding: jsonData, as: UTF8.self)
    #expect(!jsonStr.contains("0000000000"))
    #expect(!jsonStr.contains("9999999999"))

    // 4. Laptop battery card on v2.8.0 adopts 270° arc + split layout
    let laptopSnap = MacSystemSnapshot(
        timestamp: t0, hardware: base.hardware, cpu: base.cpu, memory: memWithBreakdown, gpu: base.gpu,
        network: base.network, diskIO: base.diskIO, disks: base.disks,
        power: PowerSnapshot(hasBattery: true, batteryPercent: 80, isCharging: false, isPluggedIn: false, timeRemainingMinutes: 200, cycleCount: 50, healthPercent: 98, condition: "正常", batteryTempCelsius: 30, adapterWatts: nil, systemPowerWatts: 12, batteryPowerWatts: 12),
        sensors: base.sensors, bluetoothDevices: [], topProcesses: [cursorA], history: richHistory
    )
    let laptopPage = MacMonitorPresenter.pageDocument(snapshot: laptopSnap, options: opts, hostCapabilities: .v280, locale: .zhHans, now: t0)
    let laptopMetrics = try #require((laptopPage["blocks"] as? [[String: Any]])?.first { ($0["id"] as? String) == "page-metrics" }?["items"] as? [[String: Any]])
    let laptopPower = try #require(laptopMetrics.first { ($0["id"] as? String) == "m-power" })
    #expect((laptopPower["visual"] as? [String: Any])?["dialStyle"] as? String == "arc270")
    #expect((laptopPower["visual"] as? [String: Any])?["cardLayout"] as? String == "split")

    // 5. Popover on v2.8.0 uses mirror raw trace, auto disk segments, and wash rows; legacy host falls back cleanly
    let pop280 = MacMonitorPresenter.popoverDocument(snapshot: snap, options: opts, hostCapabilities: .v280, now: t0)
    let pop280Blocks = try #require(pop280["blocks"] as? [[String: Any]])
    let popHero = try #require(pop280Blocks.first { ($0["id"] as? String) == "pop-hero" })
    #expect((popHero["visual"] as? [String: Any])?["traceLayout"] as? String == "mirror")
    let popProcs = try #require(pop280Blocks.first { ($0["id"] as? String) == "pop-procs" })
    let popFirstProc = try #require((popProcs["rows"] as? [[String: Any]])?.first)
    #expect((popFirstProc["visual"] as? [String: Any])?["form"] as? String == "wash")

    let pageLegacy = MacMonitorPresenter.pageDocument(snapshot: snap, options: opts, hostCapabilities: .legacy, locale: .zhHans, now: t0)
    let legacyIDs = try #require(pageLegacy["blocks"] as? [[String: Any]]).compactMap { $0["id"] as? String }
    #expect(!legacyIDs.contains("page-memory-composition"))
}

@Test("Server fixes & performance: toggle-sort preserves localAIRuntimes/footprint, menu bar dedupes secondaryGaugeFraction, targeted invalidates, display-sleep backoff, and v2.7.1+ host.schedule.list missedSlots")
func serverV280FixesTargetedInvalidatesAndScheduleMissedSlots() throws {
    let t0 = Date(timeIntervalSince1970: 9_800_000)
    let base = makeFixtureSnapshot(now: t0)

    final class PerfMockCollector: TelemetryCollecting, @unchecked Sendable {
        private let lock = NSLock()
        var snapshot: MacSystemSnapshot
        var asleep = false
        var lastContext: TelemetryCollectionContext?

        init(snapshot: MacSystemSnapshot) { self.snapshot = snapshot }
        var hasLiveDeltaSample: Bool { true }
        func collect(mode: TelemetryCollectionMode, processSort: String) -> MacSystemSnapshot {
            lock.withLock { snapshot }
        }
        func collect(mode: TelemetryCollectionMode, processSort: String, context: TelemetryCollectionContext) -> MacSystemSnapshot {
            lock.withLock {
                lastContext = context
                return snapshot
            }
        }
        func processSnapshotAge(now: Date) -> TimeInterval { 1.0 }
        func sortCachedProcesses(sortBy: String, limit: Int) -> [ProcessSnapshot] {
            lock.withLock { snapshot.topProcesses }
        }
        func isDisplayAsleep() -> Bool { lock.withLock { asleep } }
    }

    let richSnap = MacSystemSnapshot(
        timestamp: t0, hardware: base.hardware, cpu: base.cpu, memory: base.memory, gpu: base.gpu,
        network: base.network, diskIO: base.diskIO, disks: base.disks, power: base.power,
        sensors: base.sensors, bluetoothDevices: base.bluetoothDevices, topProcesses: base.topProcesses,
        processCollectedAt: t0, history: base.history,
        localAIRuntimes: [LocalAIRuntimeSnapshot(id: "ollama", name: "Ollama", symbol: "cpu", port: 11434, rssBytes: 4_000_000_000)],
        aiProcessFootprint: AIProcessFootprint(appCount: 1, totalRSSBytes: 4_000_000_000, totalCPUPercent: 15.0)
    )
    let collector = PerfMockCollector(snapshot: richSnap)
    let spyUpdater = SpyScheduleUpdater()
    let spyStorage = SpyAIStorageGovernor()
    let captured = CapturedMessages()

    let server = MacMonitorServer(
        collector: collector,
        updater: spyUpdater,
        displayPower: MockDisplayPowerController(state: .initial),
        aiStorage: spyStorage,
        writer: { captured.append($0) },
        enableTimer: false
    )

    // 1. Handshake with v2.8.0 + `ui.activityState` + `host.schedule` queries `host.schedule.list` first (never wipes bookkeeping)
    server.handleMessageSync([
        "id": "hs1",
        "method": "plugin.handshake",
        "params": [
            "hostVersion": "2.8.0",
            "hostCapabilities": ["ui.bars", "ui.form", "ui.visual", "ui.activityState", "ui.chartStyles", "ui.chartRawScale", "ui.composition", "ui.mirrorTrace", "host.schedule"],
        ],
    ], now: t0)
    let listReq = try #require(captured.all().first { ($0["method"] as? String) == "host.schedule.list" })
    #expect(captured.all().contains { ($0["method"] as? String) == "host.schedule.set" } == false)

    // Reply with existing update-check (missedSlots: 2) and missing ai-storage-rescan
    server.handleMessageSync([
        "jsonrpc": "2.0",
        "id": listReq["id"] as Any,
        "result": [
            "items": [
                ["id": "ai-env-update-check", "kind": "interval", "nextFireAt": "2026-12-11T18:00:00Z", "lastFiredAt": "2026-12-11T06:00:00Z", "missedSlots": 2],
            ],
        ],
    ], now: t0.addingTimeInterval(0.1))
    #expect(spyUpdater.checkCount == 1, "missedSlots > 0 must trigger catch-up update check")
    let postSets = captured.all().filter { ($0["method"] as? String) == "host.schedule.set" }
    #expect(postSets.count == 1)
    #expect((postSets[0]["params"] as? [String: Any])?["id"] as? String == "ai-storage-rescan")

    // 2. `toggle-sort` preserves `page-local-ai` and AI footprint in immediate action reply (fixes blink bug)
    server.handleMessageSync([
        "id": "act-sort",
        "method": "page.action",
        "params": ["actionId": "toggle-sort"],
    ], now: t0.addingTimeInterval(1.0))
    let sortReply = try #require(captured.all().first { ($0["id"] as? String) == "act-sort" }?["result"] as? [String: Any])
    let sortBlocks = try #require(sortReply["blocks"] as? [[String: Any]])
    #expect(sortBlocks.contains { ($0["id"] as? String) == "page-local-ai" })
    let sortProcs = try #require(sortBlocks.first { ($0["id"] as? String) == "page-processes" })
    #expect((sortProcs["title"] as? String)?.contains("AI 工具") == true)

    // 3. Menu bar dedupe tracks `secondaryGaugeFraction` (network dual-arc: CPU outer + Memory inner)
    let pushesBefore = captured.all().filter { ($0["method"] as? String) == "host.menubar.push" }.count
    let higherMem = MemorySnapshot(
        usedBytes: 14_000_000_000, totalBytes: 16_000_000_000, usedFraction: 0.88,
        pressureLabel: "正常", pressureLevel: 1
    )
    collector.snapshot = MacSystemSnapshot(
        timestamp: t0.addingTimeInterval(3.0), hardware: base.hardware, cpu: base.cpu, memory: higherMem,
        gpu: base.gpu, network: base.network, diskIO: base.diskIO, disks: base.disks, power: base.power,
        sensors: base.sensors, bluetoothDevices: base.bluetoothDevices, topProcesses: base.topProcesses,
        processCollectedAt: t0, history: base.history
    )
    server.refreshAndPush(now: t0.addingTimeInterval(3.0), forceProcesses: false, forceInvalidate: false)
    let pushesAfter = captured.all().filter { ($0["method"] as? String) == "host.menubar.push" }
    #expect(pushesAfter.count == pushesBefore + 1, "secondaryGaugeFraction change must trigger menu bar push")
    let latestMB = try #require(pushesAfter.last?["params"] as? [String: Any])
    #expect(abs((latestMB["secondaryGaugeFraction"] as? Double ?? 0) - 0.88) < 0.01)

    // 4. Targeted invalidation: popover-only view emits `target: "popover"` (not `"all"`)
    server.handleMessageSync(["id": "pop-only", "method": "popover.render", "params": [:]], now: t0.addingTimeInterval(30.0))
    let invCountBefore = captured.all().filter { ($0["method"] as? String) == "host.ui.invalidate" }.count
    server.refreshAndPush(now: t0.addingTimeInterval(35.0), forceProcesses: false, forceInvalidate: false)
    let invAfterPop = captured.all().filter { ($0["method"] as? String) == "host.ui.invalidate" }
    #expect(invAfterPop.count == invCountBefore + 1)
    #expect((invAfterPop.last?["params"] as? [String: Any])?["target"] as? String == "popover")

    // 5. Display-asleep suppresses UI invalidations & passes idle context
    collector.asleep = true
    let invBeforeSleep = captured.all().filter { ($0["method"] as? String) == "host.ui.invalidate" }.count
    server.refreshAndPush(now: t0.addingTimeInterval(38.0), forceProcesses: false, forceInvalidate: false)
    let invAfterSleep = captured.all().filter { ($0["method"] as? String) == "host.ui.invalidate" }.count
    #expect(invAfterSleep == invBeforeSleep, "display-asleep must skip host.ui.invalidate")
    #expect(collector.lastContext?.isUIActive == false)
}

@Test("Host v2.8.1 audit polish: display topology TTL cache, cold-start em-dash unknowns, Row 2 weight parity, coherent polarity, deduped memory detail, aligned lists, and wash peripherals")
func v281AuditPolishTopologyCacheColdStartParityAndPolarity() throws {
    let t0 = Date(timeIntervalSince1970: 9_900_000)
    let base = makeFixtureSnapshot(now: t0)
    let opts = MonitorOptions()

    // 1. LiveDisplayPowerController topology cache hits within TTL, expires after TTL, and clears on invalidate/toggle
    final class CountingDisplayBackend: DisplayHardwareBackend, @unchecked Sendable {
        private let lock = NSLock()
        var inspectCalls = 0
        var duringRead: (@Sendable () -> Void)?
        var topology = DisplayTopologySnapshot(
            allOnlineIDs: [1, 42],
            hasBuiltinActive: true,
            activeExternalIDs: [42],
            inactiveExternalIDs: [],
            externalNames: ["Studio Display"],
            mainDisplayID: 1
        )
        func inspectTopology(trackedDisabledIDs: Set<CGDirectDisplayID>) -> DisplayTopologySnapshot {
            lock.withLock {
                inspectCalls += 1
                duringRead?()
                return topology
            }
        }
        func setDisplaysEnabled(_ ids: [CGDirectDisplayID], enabled: Bool) -> [CGDirectDisplayID] { ids }
        func sleepDisplaysNow() -> Bool { true }
        func currentBootTimeSeconds() -> Int64 { 1_700_000_000 }
    }
    let changing = CountingDisplayBackend()
    let race = LiveDisplayPowerController(backend: changing, topologyCacheTTL: 3)
    changing.duringRead = { [weak race] in race?.invalidateTopologyCache() }
    _ = race.backgroundState(now: t0)
    changing.duringRead = nil
    _ = race.backgroundState(now: t0.addingTimeInterval(0.1))
    #expect(changing.inspectCalls == 2, "a display change during inspection must invalidate the in-flight result")
    _ = race.backgroundState(now: t0.addingTimeInterval(3.2))
    #expect(changing.inspectCalls == 3, "without a live hardware callback even background readings retain the short TTL")
    race.shutdown()

    let countingBackend = CountingDisplayBackend()
    let cachedCtrl = LiveDisplayPowerController(backend: countingBackend, topologyCacheTTL: 3.0)
    _ = cachedCtrl.currentState(now: t0)
    _ = cachedCtrl.currentState(now: t0.addingTimeInterval(0.5))
    _ = cachedCtrl.currentState(now: t0.addingTimeInterval(2.9))
    #expect(countingBackend.inspectCalls == 1, "repeated renders within 3s TTL must reuse cached topology")

    // Advancing past 3s TTL refreshes topology once
    _ = cachedCtrl.currentState(now: t0.addingTimeInterval(3.1))
    #expect(countingBackend.inspectCalls == 2)

    // Explicit `invalidateTopologyCache()` forces immediate re-probe on next call
    cachedCtrl.invalidateTopologyCache()
    _ = cachedCtrl.currentState(now: t0.addingTimeInterval(3.2))
    #expect(countingBackend.inspectCalls == 3)

    // Toggling external display immediately invalidates cache and bypasses cache during grace window
    _ = cachedCtrl.toggleOrSleepExternalDisplay(now: t0.addingTimeInterval(3.3))
    #expect(countingBackend.inspectCalls == 4)
    _ = cachedCtrl.currentState(now: t0.addingTimeInterval(3.5))
    #expect(countingBackend.inspectCalls == 5, "grace window must bypass topology cache to track WindowServer teardown")
    cachedCtrl.shutdown()

    // 2. Cold-start `!hasLiveDelta` outputs `"—"` (zero fake `0%` / `0 KB/s`) across Menu Bar, Popover, and Main Page
    let coldSnap = MacSystemSnapshot(
        timestamp: t0,
        hasLiveDelta: false,
        hardware: base.hardware,
        cpu: CPUSnapshot(usagePercent: 0, perCoreUsage: [], load1: 1.2, load5: 1.1, load15: 1.0, logicalCores: 10),
        memory: base.memory,
        gpu: base.gpu,
        network: NetworkSnapshot(interfaceName: "en0", interfaceDisplayName: "Wi-Fi", ipAddress: "192.168.1.10", rxBytesPerSec: 0, txBytesPerSec: 0),
        diskIO: .zero,
        disks: base.disks,
        power: base.power,
        sensors: base.sensors,
        bluetoothDevices: base.bluetoothDevices,
        topProcesses: [],
        history: .empty
    )
    let coldMB = MacMonitorPresenter.menuBarPayload(snapshot: coldSnap, options: opts, locale: .zhHans, now: t0)
    #expect(coldMB["compactText"] as? String == "—")
    #expect(coldMB["standardText"] as? String == "↓— ↑—")
    #expect(coldMB["gaugeFraction"] == nil)

    let coldPop = MacMonitorPresenter.popoverDocument(snapshot: coldSnap, options: opts, hostCapabilities: .v280, now: t0)
    let coldPopBlocks = try #require(coldPop["blocks"] as? [[String: Any]])
    let coldPopHero = try #require(coldPopBlocks.first { ($0["id"] as? String) == "pop-hero" })
    #expect(coldPopHero["value"] as? String == "—")
    #expect(coldPopHero["unit"] == nil)
    #expect(coldPopHero["sparkline"] == nil)
    let coldPopCPU = try #require((coldPopBlocks.first { ($0["id"] as? String) == "pop-metrics" }?["items"] as? [[String: Any]])?.first { ($0["id"] as? String) == "pm-cpu" })
    #expect(coldPopCPU["value"] as? String == "—")
    #expect(coldPopCPU["progress"] == nil)

    let coldPage = MacMonitorPresenter.pageDocument(snapshot: coldSnap, options: opts, hostCapabilities: .v280, locale: .zhHans, now: t0)
    let coldPageMetrics = try #require((coldPage["blocks"] as? [[String: Any]])?.first { ($0["id"] as? String) == "page-metrics" }?["items"] as? [[String: Any]])
    let coldNet = try #require(coldPageMetrics.first { ($0["id"] as? String) == "m-net" })
    #expect(coldNet["value"] as? String == "—")
    #expect(coldNet["sparkline"] == nil)
    let coldCPU = try #require(coldPageMetrics.first { ($0["id"] as? String) == "m-cpu" })
    #expect(coldCPU["value"] as? String == "—")
    #expect(coldCPU["sparkline"] == nil)

    // 3. v2.8.1 Row 2 weight parity, coherent polarity, deduped memory detail, aligned lists, and wash peripherals
    let richHistory = TelemetryHistorySnapshot(
        netRx: [0.1, 0.5, 0.8], netTx: [0.05, 0.2, 0.3], cpu: [0.2, 0.4, 0.5], gpu: [0.1, 0.2, 0.3],
        powerWatts: [0.2, 0.3, 0.4],
        rawNetRxBytesPerSec: [500_000, 1_500_000, 3_000_000],
        rawNetTxBytesPerSec: [100_000, 400_000, 800_000],
        rawCPUPercent: [20, 40, 50],
        rawGPUPercent: [10, 20, 30],
        rawPowerWatts: [18.0, 24.0, 30.0],
        sampleSpanSeconds: 180
    )
    let warnMem = MemorySnapshot(
        usedBytes: 13_500_000_000, totalBytes: 16_000_000_000, usedFraction: 0.84,
        appBytes: 7_000_000_000, wiredBytes: 3_500_000_000, compressedBytes: 3_000_000_000,
        cachedBytes: 1_500_000_000, swapUsedBytes: 1_200_000_000, swapTotalBytes: 2_000_000_000,
        pressureLabel: "偏高", pressureLevel: 2
    )
    let auditSnap = MacSystemSnapshot(
        timestamp: t0,
        hardware: base.hardware,
        cpu: base.cpu,
        memory: warnMem,
        gpu: base.gpu,
        network: base.network,
        diskIO: base.diskIO,
        disks: base.disks,
        power: base.power, // desktop with systemPowerWatts: 4.8
        sensors: base.sensors,
        bluetoothDevices: [BluetoothDeviceSnapshot(name: "Magic Mouse", typeLabel: "鼠标", batteryPercent: 20, batteryDetail: nil, rssi: -55)],
        topProcesses: base.topProcesses,
        processCollectedAt: t0,
        zombieCount: 2,
        zombieParents: [ZombieParentSnapshot(pid: 88, name: "zsh", count: 2)],
        history: richHistory,
        localAIRuntimes: [LocalAIRuntimeSnapshot(id: "ollama", name: "Ollama", symbol: "cpu", port: 11434, rssBytes: 4_000_000_000, cpuPercent: 14.5)],
        aiProcessFootprint: AIProcessFootprint(appCount: 1, totalRSSBytes: 4_000_000_000, totalCPUPercent: 14.5)
    )

    let page281 = MacMonitorPresenter.pageDocument(snapshot: auditSnap, options: opts, hostCapabilities: .v280, locale: .zhHans, now: t0)
    let blocks281 = try #require(page281["blocks"] as? [[String: Any]])
    #expect(blocks281.contains { ($0["type"] as? String) == "actions" } == false)

    let metrics281 = try #require(blocks281.first { ($0["id"] as? String) == "page-metrics" }?["items"] as? [[String: Any]])
    // Desktop m-power on v2.8.0+ uses compact segments (no tall 46pt sparkline stretching Row 2!)
    let desktopPower = try #require(metrics281.first { ($0["id"] as? String) == "m-power" })
    #expect(desktopPower["sparkline"] == nil)
    #expect((desktopPower["visual"] as? [String: Any])?["form"] as? String == "segments")
    #expect((desktopPower["visual"] as? [String: Any])?["segments"] as? String == "auto")
    #expect((desktopPower["progress"] as? Double) != nil)

    // Memory pressure 2 has coherent `warning` polarity AND omits duplicate Swap from `m-mem.detail` when composition renders
    let mem281 = try #require(metrics281.first { ($0["id"] as? String) == "m-mem" })
    #expect(mem281["tone"] as? String == "warning")
    #expect(mem281["badgeTone"] as? String == "warning")
    #expect((mem281["detail"] as? String)?.contains("Swap") == false)

    // Local AI keeps single aligned right column (no `secondaryValue`) and folds CPU into `subtitle`
    let localAIRow = try #require((blocks281.first { ($0["id"] as? String) == "page-local-ai" }?["rows"] as? [[String: Any]])?.first)
    #expect(localAIRow["secondaryValue"] == nil)
    #expect((localAIRow["subtitle"] as? String)?.contains("CPU 15%") == true)

    // Zombie row aligns `secondaryValue: "Z 状态"` and stays quiet (no badge) when count < 5
    let procRows281 = try #require(blocks281.first { ($0["id"] as? String) == "page-processes" }?["rows"] as? [[String: Any]])
    let zombieRow = try #require(procRows281.first { ($0["id"] as? String) == "proc-zombies" })
    #expect(zombieRow["secondaryValue"] as? String == "Z 状态")
    #expect(zombieRow["badge"] == nil)

    // Peripherals Bluetooth row adopts `wash` on v2.8.0+
    let periphRows281 = try #require(blocks281.first { ($0["id"] as? String) == "page-peripherals" }?["rows"] as? [[String: Any]])
    let btRow281 = try #require(periphRows281.first { ($0["id"] as? String) == "bt-Magic Mouse" })
    #expect((btRow281["visual"] as? [String: Any])?["form"] as? String == "wash")

    // Popover: 28pt `pop-hero` omits bottom `scale.labels`, `pm-mem` & `pm-bt` have coherent warning polarity,
    // and zero-BT desktop `pm-power` has `track` + `progress` matching `pm-disk` height!
    let pop281 = MacMonitorPresenter.popoverDocument(snapshot: auditSnap, options: opts, hostCapabilities: .v280, now: t0)
    let pop281Blocks = try #require(pop281["blocks"] as? [[String: Any]])
    let pop281Hero = try #require(pop281Blocks.first { ($0["id"] as? String) == "pop-hero" })
    let pop281Scale = try #require((pop281Hero["visual"] as? [String: Any])?["scale"] as? [String: Any])
    #expect(pop281Scale["labels"] == nil, "28pt popover waveform must omit cramped bottom time labels")
    let pop281Metrics = try #require(pop281Blocks.first { ($0["id"] as? String) == "pop-metrics" }?["items"] as? [[String: Any]])
    let popMem281 = try #require(pop281Metrics.first { ($0["id"] as? String) == "pm-mem" })
    #expect(popMem281["tone"] as? String == "warning")
    let popBT281 = try #require(pop281Metrics.first { ($0["id"] as? String) == "pm-bt" })
    #expect(popBT281["tone"] as? String == "warning")

    let zeroBTDesktopSnap = MacSystemSnapshot(
        timestamp: t0, hardware: base.hardware, cpu: base.cpu, memory: base.memory, gpu: base.gpu,
        network: base.network, diskIO: base.diskIO, disks: base.disks, power: base.power,
        sensors: base.sensors, bluetoothDevices: [], topProcesses: base.topProcesses, history: richHistory
    )
    let popDesktop281 = MacMonitorPresenter.popoverDocument(snapshot: zeroBTDesktopSnap, options: opts, hostCapabilities: .v280, now: t0)
    let popDesktopMetrics = try #require((popDesktop281["blocks"] as? [[String: Any]])?.first { ($0["id"] as? String) == "pop-metrics" }?["items"] as? [[String: Any]])
    let popDesktopPower = try #require(popDesktopMetrics.first { ($0["id"] as? String) == "pm-power" })
    #expect((popDesktopPower["visual"] as? [String: Any])?["form"] as? String == "track")
    #expect((popDesktopPower["progress"] as? Double) != nil)

    // AI Storage expand row copy deduplication ("其余 N 项..." + "展开全部")
    let sevenStorageItems: [AIStorageGovernanceItem] = (1...7).map { i in
        AIStorageGovernanceItem(
            id: "s-\(i)", category: .codexSessions, titleZh: "项 \(i)", titleEn: "Item \(i)",
            detailZh: "详情", detailEn: "Detail", symbol: "doc.text",
            bytes: 100_000_000, itemCount: 1, rootPath: "/tmp/s\(i)", actionMode: .cleanableWhole
        )
    }
    let stBlocks = MacMonitorPresenter.aiStorageGovernanceBlocks(
        state: AIStorageGovernanceUIState(items: sevenStorageItems),
        expanded: false, supportsFormAction: true, supportsWashRows: true, locale: .zhHans, now: t0
    )
    let stRows = try #require((stBlocks.first { ($0["id"] as? String) == "page-ai-storage" })?["rows"] as? [[String: Any]])
    let expandRow = try #require(stRows.first { ($0["id"] as? String) == "ai-storage-toggle-expand" })
    #expect((expandRow["title"] as? String)?.contains("其余 2 项") == true)
    #expect((expandRow["action"] as? [String: Any])?["title"] as? String == "展开全部")
}
