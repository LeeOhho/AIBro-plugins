import AppKit
import Darwin
import Foundation

// MARK: - Asynchronous Serial Optimization Coordinator (100% Passwordless, Cancellable, Honest & Transparent)

public protocol SystemOptimizing: AnyObject, Sendable {
    func plannedSteps(now: Date) -> [OptimizationStepKind]
    func configureDataDirectory(_ path: String?)
    func currentState(now: Date) -> OptimizationUIState
    func startIfEligible(
        now: Date,
        locale: MonitorLocale,
        onStateChange: @escaping @Sendable (OptimizationUIState) -> Void,
        onCompleted: @escaping @Sendable (OptimizationSummary) -> Void
    ) -> OptimizationStartOutcome
    func dismissBanner()
    func cancel()
}

public enum OptimizationStartOutcome: Sendable, Equatable {
    case started
    case alreadyRunning
    case coolingDown(remainingSeconds: Int)
}

public final class SystemOptimizationCoordinator: SystemOptimizing, @unchecked Sendable {
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "com.aibro.plugin.mac-monitor.optimize", qos: .userInitiated)
    private let commandCancellation = CommandCancellation()

    private let commandRunner: any OptimizationCommandRunning
    private let runningAppsProvider: any RunningAppBundleProviding
    private let historyStore: OptimizationHistoryStore
    private let homeDirectory: URL
    private let savedStateDirectory: URL
    private let diagnosticReportsDirectory: URL
    private let userLogsDirectory: URL
    private let cooldownSeconds: TimeInterval
    private let launchServicesGCIntervalSeconds: TimeInterval
    private let minStepDurationSeconds: TimeInterval
    private let dryRun: Bool

    private var phase: OptimizationPhase = .idle
    private var lastFinishedAt: Date = .distantPast
    private var cooldownNotice: OptimizationCooldownNotice?
    private var isCancelled = false
    private var activeSleepSemaphore: DispatchSemaphore?

    public init(
        commandRunner: any OptimizationCommandRunning = SystemOptimizationCommandRunner(),
        runningAppsProvider: any RunningAppBundleProviding = ProcessBundleIdentifierProvider(),
        historyStore: OptimizationHistoryStore = OptimizationHistoryStore(),
        homeDirectory: URL? = nil,
        savedStateDirectory: URL? = nil,
        diagnosticReportsDirectory: URL? = nil,
        userLogsDirectory: URL? = nil,
        cooldownSeconds: TimeInterval = 10.0,
        launchServicesGCIntervalSeconds: TimeInterval = 7.0 * 86_400.0,
        minStepDurationSeconds: TimeInterval = 0.14,
        dryRun: Bool = false
    ) {
        let resolvedHome = homeDirectory ?? FileManager.default.homeDirectoryForCurrentUser
        self.commandRunner = commandRunner
        self.runningAppsProvider = runningAppsProvider
        self.historyStore = historyStore
        self.homeDirectory = resolvedHome
        self.savedStateDirectory = savedStateDirectory
            ?? resolvedHome.appendingPathComponent("Library/Saved Application State", isDirectory: true)
        self.diagnosticReportsDirectory = diagnosticReportsDirectory
            ?? resolvedHome.appendingPathComponent("Library/Logs/DiagnosticReports", isDirectory: true)
        self.userLogsDirectory = userLogsDirectory
            ?? resolvedHome.appendingPathComponent("Library/Logs", isDirectory: true)
        self.cooldownSeconds = max(0, cooldownSeconds)
        self.launchServicesGCIntervalSeconds = max(0, launchServicesGCIntervalSeconds)
        self.minStepDurationSeconds = max(0, minStepDurationSeconds)
        self.dryRun = dryRun
        if let persistedCompleted = historyStore.currentRecord().lastCompletedAt {
            self.lastFinishedAt = persistedCompleted
        }
    }

    public func configureDataDirectory(_ path: String?) {
        guard let trimmed = path?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return
        }
        historyStore.configure(dataDirectory: URL(fileURLWithPath: trimmed, isDirectory: true))
        if let persistedCompleted = historyStore.currentRecord().lastCompletedAt {
            lock.withLock {
                if persistedCompleted > lastFinishedAt {
                    lastFinishedAt = persistedCompleted
                }
            }
        }
    }

    public func currentState(now: Date = .now) -> OptimizationUIState {
        let (currentPhase, activeNotice) = lock.withLock { () -> (OptimizationPhase, OptimizationCooldownNotice?) in
            let validNotice = cooldownNotice.flatMap { $0.isActive(now: now) ? $0 : nil }
            if validNotice == nil {
                cooldownNotice = nil
            }
            return (phase, validNotice)
        }
        let hist = historyStore.currentRecord()
        return OptimizationUIState(
            phase: currentPhase,
            totalRuns: hist.totalRuns,
            lifetimeReclaimedBytes: hist.lifetimeReclaimedBytes,
            lastCompletedAt: hist.lastCompletedAt,
            cooldownNotice: activeNotice
        )
    }

    public func dismissBanner() {
        lock.withLock {
            if case let .finished(summary, _) = phase {
                phase = .finished(summary: summary, dismissed: true)
            }
            cooldownNotice = nil
        }
    }

    public func cancel() {
        let sem = lock.withLock { () -> DispatchSemaphore? in
            isCancelled = true
            return activeSleepSemaphore
        }
        commandCancellation.cancel()
        sem?.signal()
    }

    public func startIfEligible(
        now: Date = .now,
        locale: MonitorLocale = .zhHans,
        onStateChange: @escaping @Sendable (OptimizationUIState) -> Void,
        onCompleted: @escaping @Sendable (OptimizationSummary) -> Void
    ) -> OptimizationStartOutcome {
        _ = locale
        let steps = plannedSteps(now: now)
        let checkResult: OptimizationStartOutcome = lock.withLock {
            if case .running = phase {
                return .alreadyRunning
            }
            let elapsedSinceLast = now.timeIntervalSince(lastFinishedAt)
            if cooldownSeconds > 0 && elapsedSinceLast >= 0 && elapsedSinceLast < cooldownSeconds {
                let remaining = max(1, Int(ceil(cooldownSeconds - elapsedSinceLast)))
                cooldownNotice = OptimizationCooldownNotice(
                    remainingSeconds: remaining,
                    expiresAt: now.addingTimeInterval(min(3.5, Double(remaining)))
                )
                return .coolingDown(remainingSeconds: remaining)
            }
            isCancelled = false
            cooldownNotice = nil
            commandCancellation.reset()
            phase = .running(
                stepIndex: 1,
                totalSteps: steps.count,
                currentStep: steps[0],
                progressFraction: 0.08,
                reclaimedBytesSoFar: 0,
                removedItemsSoFar: 0,
                startedAt: now
            )
            return .started
        }

        guard checkResult == .started else {
            return checkResult
        }

        queue.async { [weak self] in
            self?.runPipeline(
                steps: steps,
                startedAt: now,
                onStateChange: onStateChange,
                onCompleted: onCompleted
            )
        }
        return .started
    }

    public func plannedSteps(now: Date) -> [OptimizationStepKind] {
        var steps: [OptimizationStepKind] = [
            .aiUpdaterResiduals,
            .browserAndElectronCaches,
            .aiToolArtifacts,
            .developerToolCaches,
            .staleLogsAndStates,
        ]
        let lastGC = historyStore.currentRecord().lastLaunchServicesGCAt
        let shouldRunGC: Bool = if let lastGC {
            now.timeIntervalSince(lastGC) >= launchServicesGCIntervalSeconds
        } else {
            true
        }
        if shouldRunGC {
            steps.append(.launchServices)
        }
        return steps
    }

    private func checkCancelled() -> Bool {
        lock.withLock { isCancelled }
    }

    private func cancellableWait(_ duration: TimeInterval) {
        guard duration > 0.005 else { return }
        let sem = DispatchSemaphore(value: 0)
        let shouldWait = lock.withLock { () -> Bool in
            if isCancelled { return false }
            activeSleepSemaphore = sem
            return true
        }
        guard shouldWait else { return }
        _ = sem.wait(timeout: .now() + duration)
        lock.withLock {
            if activeSleepSemaphore === sem {
                activeSleepSemaphore = nil
            }
        }
    }

    private func runPipeline(
        steps: [OptimizationStepKind],
        startedAt: Date,
        onStateChange: @escaping @Sendable (OptimizationUIState) -> Void,
        onCompleted: @escaping @Sendable (OptimizationSummary) -> Void
    ) {
        let wallStart = Date.now
        var succeededCount = 0
        var totalDiskReclaimed: UInt64 = 0
        var totalRemoved = 0
        var breakdowns: [OptimizationCategoryBreakdown] = []
        var skippedRunningNames: [String] = []
        var skippedRunningSet: Set<String> = []
        var didCompactLaunchServices = false
        var launchServicesCompletedAt: Date?
        let totalCount = Double(steps.count)
        // Coordinator-level progress throttle: emit immediately on step transitions and at most
        // once every 0.55s during intra-step sweeps so rapid directory scans never flood JSON-RPC.
        var lastPublishedStepIndex = 1
        var lastPublishAt = wallStart

        // Inspect running GUI apps once up front and reuse across browser/desktop cache & saved-state steps.
        let runningBundleIDs = runningAppsProvider.activeBundleIdentifiers()

        for (index, step) in steps.enumerated() {
            if checkCancelled() {
                lock.withLock { phase = .idle }
                return
            }

            let stepStartFraction = max(0.08, Double(index) / totalCount)
            let stepEndFraction = min(0.95, Double(index + 1) / totalCount)
            let stepStart = Date.now

            if index > 0 {
                lastPublishedStepIndex = index + 1
                lastPublishAt = stepStart
                publishRunning(
                    stepIndex: index + 1,
                    totalSteps: steps.count,
                    currentStep: step,
                    progressFraction: stepStartFraction,
                    reclaimedBytes: totalDiskReclaimed,
                    removedItems: totalRemoved,
                    startedAt: startedAt,
                    onStateChange: onStateChange
                )
            }

            let baseReclaimed = totalDiskReclaimed
            let baseRemoved = totalRemoved

            let outcome = executeStep(
                step,
                now: .now,
                runningBundleIDs: runningBundleIDs,
                onPartialProgress: { [weak self] stepRemoved, stepBytes, subFraction in
                    guard let self, !self.checkCancelled() else { return }
                    let nowTick = Date.now
                    guard index + 1 != lastPublishedStepIndex || nowTick.timeIntervalSince(lastPublishAt) >= 0.55 else {
                        return
                    }
                    lastPublishedStepIndex = index + 1
                    lastPublishAt = nowTick
                    let blended = stepStartFraction + (stepEndFraction - stepStartFraction) * min(1, max(0, subFraction))
                    self.publishRunning(
                        stepIndex: index + 1,
                        totalSteps: steps.count,
                        currentStep: step,
                        progressFraction: blended,
                        reclaimedBytes: baseReclaimed &+ stepBytes,
                        removedItems: baseRemoved + stepRemoved,
                        startedAt: startedAt,
                        onStateChange: onStateChange
                    )
                }
            )

            if checkCancelled() {
                lock.withLock { phase = .idle }
                return
            }

            if outcome.succeeded {
                succeededCount += 1
                if step == .launchServices {
                    didCompactLaunchServices = true
                    launchServicesCompletedAt = Date.now
                }
            }
            totalDiskReclaimed &+= outcome.reclaimedDiskBytes
            totalRemoved += outcome.removedItems
            for name in outcome.skippedRunningAppNames where skippedRunningSet.insert(name).inserted {
                skippedRunningNames.append(name)
            }
            breakdowns.append(OptimizationCategoryBreakdown(
                kind: step,
                reclaimedBytes: outcome.reclaimedDiskBytes,
                removedItems: outcome.removedItems,
                skippedRunningApps: outcome.skippedRunningAppNames.count,
                succeeded: outcome.succeeded,
                note: outcome.note
            ))

            if minStepDurationSeconds > 0 {
                let remaining = minStepDurationSeconds - Date.now.timeIntervalSince(stepStart)
                if remaining > 0.01 && !checkCancelled() {
                    let nowTick = Date.now
                    if nowTick.timeIntervalSince(lastPublishAt) >= 0.45 {
                        lastPublishAt = nowTick
                        publishRunning(
                            stepIndex: index + 1,
                            totalSteps: steps.count,
                            currentStep: step,
                            progressFraction: stepEndFraction,
                            reclaimedBytes: totalDiskReclaimed,
                            removedItems: totalRemoved,
                            startedAt: startedAt,
                            onStateChange: onStateChange
                        )
                    }
                    cancellableWait(remaining)
                }
            }
        }

        if checkCancelled() {
            lock.withLock { phase = .idle }
            return
        }

        let finishedAt = Date.now
        let elapsed = max(0.1, finishedAt.timeIntervalSince(wallStart))
        let updatedHist = historyStore.recordRun(
            reclaimedBytes: totalDiskReclaimed,
            completedAt: finishedAt,
            launchServicesGCAt: launchServicesCompletedAt
        )

        let summary = OptimizationSummary(
            completedAt: finishedAt,
            succeededSteps: succeededCount,
            totalSteps: steps.count,
            reclaimedBytes: totalDiskReclaimed,
            removedItems: totalRemoved,
            durationSeconds: elapsed,
            totalRuns: updatedHist.totalRuns,
            lifetimeReclaimedBytes: updatedHist.lifetimeReclaimedBytes,
            breakdowns: breakdowns,
            skippedRunningAppNames: skippedRunningNames,
            didCompactLaunchServices: didCompactLaunchServices
        )

        lock.withLock {
            phase = .finished(summary: summary, dismissed: false)
            lastFinishedAt = finishedAt
            cooldownNotice = nil
        }

        let finalState = currentState(now: finishedAt)
        onStateChange(finalState)
        onCompleted(summary)
    }

    private func publishRunning(
        stepIndex: Int,
        totalSteps: Int,
        currentStep: OptimizationStepKind,
        progressFraction: Double,
        reclaimedBytes: UInt64,
        removedItems: Int,
        startedAt: Date,
        onStateChange: @escaping @Sendable (OptimizationUIState) -> Void
    ) {
        lock.withLock {
            phase = .running(
                stepIndex: stepIndex,
                totalSteps: totalSteps,
                currentStep: currentStep,
                progressFraction: min(0.96, max(0.06, progressFraction)),
                reclaimedBytesSoFar: reclaimedBytes,
                removedItemsSoFar: removedItems,
                startedAt: startedAt
            )
        }
        onStateChange(currentState(now: .now))
    }

    private func executeStep(
        _ step: OptimizationStepKind,
        now: Date,
        runningBundleIDs: Set<String>?,
        onPartialProgress: ((_ removed: Int, _ bytes: UInt64, _ fraction: Double) -> Void)?
    ) -> OptimizationStepOutcome {
        let t0 = Date.now
        let cancelledCheck: () -> Bool = { [weak self] in
            self?.checkCancelled() ?? true
        }

        // Throttle scan progress notifications so large directories stay smooth without spamming JSON-RPC.
        var lastScanEmit = Date.distantPast
        let emitScan: (Double) -> Void = { frac in
            guard let onPartialProgress else { return }
            let current = Date.now
            if frac >= 0.99 || current.timeIntervalSince(lastScanEmit) >= 0.12 {
                lastScanEmit = current
                onPartialProgress(0, 0, min(0.45, max(0.0, frac * 0.45)))
            }
        }

        switch step {
        case .aiUpdaterResiduals:
            guard let runningBundleIDs else {
                return OptimizationStepOutcome(
                    kind: step,
                    succeeded: false,
                    durationSeconds: Date.now.timeIntervalSince(t0),
                    note: "running-apps-unavailable"
                )
            }
            let plan = SafeDirectorySweeper.planAIUpdaterResidualsCleanup(
                homeDirectory: homeDirectory,
                now: now,
                runningBundleIDs: runningBundleIDs,
                minUpdaterAgeHours: 48,
                isCancelled: cancelledCheck,
                onScanProgress: emitScan
            )
            let (removed, reclaimed) = SafeDirectorySweeper.execute(
                plan: plan,
                dryRun: dryRun,
                isCancelled: cancelledCheck,
                onProgress: { rem, bytes, frac in
                    onPartialProgress?(rem, bytes, 0.45 + 0.55 * frac)
                }
            )
            return OptimizationStepOutcome(
                kind: step,
                succeeded: true,
                reclaimedDiskBytes: reclaimed,
                removedItems: removed,
                durationSeconds: Date.now.timeIntervalSince(t0)
            )

        case .browserAndElectronCaches:
            guard let runningBundleIDs else {
                return OptimizationStepOutcome(
                    kind: step,
                    succeeded: false,
                    durationSeconds: Date.now.timeIntervalSince(t0),
                    note: "running-apps-unavailable"
                )
            }
            let plan = SafeDirectorySweeper.planBrowserAndElectronCacheCleanup(
                homeDirectory: homeDirectory,
                now: now,
                runningBundleIDs: runningBundleIDs,
                isCancelled: cancelledCheck,
                onScanProgress: emitScan
            )
            let (removed, reclaimed) = SafeDirectorySweeper.execute(
                plan: plan,
                dryRun: dryRun,
                isCancelled: cancelledCheck,
                onProgress: { rem, bytes, frac in
                    onPartialProgress?(rem, bytes, 0.45 + 0.55 * frac)
                }
            )
            return OptimizationStepOutcome(
                kind: step,
                succeeded: true,
                reclaimedDiskBytes: reclaimed,
                removedItems: removed,
                skippedRunningAppNames: plan.skippedRunningAppNames,
                durationSeconds: Date.now.timeIntervalSince(t0)
            )

        case .developerToolCaches:
            let plan = SafeDirectorySweeper.planDeveloperToolCacheCleanup(
                homeDirectory: homeDirectory,
                now: now,
                derivedDataMinAgeDays: 14,
                buildCacheMinAgeDays: 7,
                isCancelled: cancelledCheck,
                onScanProgress: emitScan
            )
            let (removed, reclaimed) = SafeDirectorySweeper.execute(
                plan: plan,
                dryRun: dryRun,
                isCancelled: cancelledCheck,
                onProgress: { rem, bytes, frac in
                    onPartialProgress?(rem, bytes, 0.45 + 0.55 * frac)
                }
            )
            return OptimizationStepOutcome(
                kind: step,
                succeeded: true,
                reclaimedDiskBytes: reclaimed,
                removedItems: removed,
                durationSeconds: Date.now.timeIntervalSince(t0)
            )

        case .aiToolArtifacts:
            guard let runningBundleIDs else {
                return OptimizationStepOutcome(
                    kind: step,
                    succeeded: false,
                    durationSeconds: Date.now.timeIntervalSince(t0),
                    note: "running-apps-unavailable"
                )
            }
            let plan = SafeDirectorySweeper.planAIToolArtifactsCleanup(
                homeDirectory: homeDirectory,
                now: now,
                runningBundleIDs: runningBundleIDs,
                minAgeHours: 24,
                staleDays: 7,
                isCancelled: cancelledCheck,
                onScanProgress: emitScan
            )
            let (removed, reclaimed) = SafeDirectorySweeper.execute(
                plan: plan,
                dryRun: dryRun,
                isCancelled: cancelledCheck,
                onProgress: { rem, bytes, frac in
                    onPartialProgress?(rem, bytes, 0.45 + 0.55 * frac)
                }
            )
            return OptimizationStepOutcome(
                kind: step,
                succeeded: true,
                reclaimedDiskBytes: reclaimed,
                removedItems: removed,
                durationSeconds: Date.now.timeIntervalSince(t0)
            )

        case .staleLogsAndStates:
            var totalRemoved = 0
            var totalReclaimed: UInt64 = 0
            var savedStatesOK = true

            if let runningBundleIDs {
                let savedPlan = SafeDirectorySweeper.planSavedStateCleanup(
                    baseDirectory: savedStateDirectory,
                    now: now,
                    minAgeDays: 14,
                    runningBundleIDs: runningBundleIDs,
                    isCancelled: cancelledCheck
                )
                let savedRes = SafeDirectorySweeper.execute(
                    plan: savedPlan,
                    dryRun: dryRun,
                    isCancelled: cancelledCheck,
                    onProgress: { rem, bytes, frac in
                        onPartialProgress?(rem, bytes, frac * 0.33)
                    }
                )
                totalRemoved += savedRes.removedCount
                totalReclaimed &+= savedRes.reclaimedBytes
            } else {
                savedStatesOK = false
            }

            if cancelledCheck() {
                return OptimizationStepOutcome(kind: step, succeeded: false, durationSeconds: Date.now.timeIntervalSince(t0))
            }

            let baseRemoved1 = totalRemoved
            let baseBytes1 = totalReclaimed
            let diagPlan = SafeDirectorySweeper.planDiagnosticReportsCleanup(
                baseDirectory: diagnosticReportsDirectory,
                now: now,
                minAgeDays: 7,
                isCancelled: cancelledCheck
            )
            let diagRes = SafeDirectorySweeper.execute(
                plan: diagPlan,
                dryRun: dryRun,
                isCancelled: cancelledCheck,
                onProgress: { rem, bytes, frac in
                    onPartialProgress?(baseRemoved1 + rem, baseBytes1 &+ bytes, 0.33 + frac * 0.33)
                }
            )
            totalRemoved += diagRes.removedCount
            totalReclaimed &+= diagRes.reclaimedBytes

            if cancelledCheck() {
                return OptimizationStepOutcome(kind: step, succeeded: false, durationSeconds: Date.now.timeIntervalSince(t0))
            }

            let baseRemoved2 = totalRemoved
            let baseBytes2 = totalReclaimed
            let logPlan = SafeDirectorySweeper.planGeneralUserLogsCleanup(
                logsDirectory: userLogsDirectory,
                now: now,
                minAgeDays: 7,
                isCancelled: cancelledCheck
            )
            let logRes = SafeDirectorySweeper.execute(
                plan: logPlan,
                dryRun: dryRun,
                isCancelled: cancelledCheck,
                onProgress: { rem, bytes, frac in
                    onPartialProgress?(baseRemoved2 + rem, baseBytes2 &+ bytes, 0.66 + frac * 0.34)
                }
            )
            totalRemoved += logRes.removedCount
            totalReclaimed &+= logRes.reclaimedBytes

            return OptimizationStepOutcome(
                kind: step,
                succeeded: savedStatesOK,
                reclaimedDiskBytes: totalReclaimed,
                removedItems: totalRemoved,
                durationSeconds: Date.now.timeIntervalSince(t0),
                note: savedStatesOK ? nil : "saved-states-skipped"
            )

        case .launchServices:
            let ok = commandRunner.runCommand(
                executable: "/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister",
                arguments: ["-gc"],
                timeoutSeconds: 10.0,
                cancellation: commandCancellation
            )
            return OptimizationStepOutcome(
                kind: step,
                succeeded: ok,
                durationSeconds: Date.now.timeIntervalSince(t0)
            )
        }
    }
}
