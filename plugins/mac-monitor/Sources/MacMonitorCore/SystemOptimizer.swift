import Foundation

// MARK: - Bilingual Locale Helper

public enum MonitorLocale: String, Sendable, Equatable, Codable {
    case zhHans = "zh-Hans"
    case en = "en"

    public init(raw: String?) {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !raw.isEmpty else {
            self = .zhHans
            return
        }
        if raw == "en" || raw.hasPrefix("en-") || raw.hasPrefix("en_") {
            self = .en
        } else {
            self = .zhHans
        }
    }

    public var isEnglish: Bool { self == .en }

    public func text(_ zh: String, _ en: String) -> String {
        self == .en ? en : zh
    }
}

// MARK: - Fixed Safe 5-Step One-Click Optimization Models

public enum OptimizationStepKind: String, CaseIterable, Sendable, Equatable, Codable {
    case dnsCache
    case quickLookCache
    case launchServices
    case staleSavedStates
    case staleDiagnosticReports

    public func localizedTitle(_ locale: MonitorLocale) -> String {
        switch self {
        case .dnsCache:
            locale.text("刷新 DNS 查找缓存", "Flushing DNS lookup cache")
        case .quickLookCache:
            locale.text("刷新 QuickLook 预览与缩略图缓存", "Refreshing QuickLook preview & thumbnail cache")
        case .launchServices:
            locale.text("整理 LaunchServices 系统关联库", "Compacting LaunchServices database")
        case .staleSavedStates:
            locale.text("清理陈旧应用窗口状态", "Clearing stale app window states")
        case .staleDiagnosticReports:
            locale.text("清理过期诊断与崩溃日志", "Clearing old diagnostic logs")
        }
    }
}

public struct OptimizationStepOutcome: Sendable, Equatable {
    public let kind: OptimizationStepKind
    public let succeeded: Bool
    public let reclaimedBytes: UInt64
    public let removedItems: Int
    public let durationSeconds: Double
    public let note: String?

    public init(
        kind: OptimizationStepKind,
        succeeded: Bool,
        reclaimedBytes: UInt64 = 0,
        removedItems: Int = 0,
        durationSeconds: Double = 0,
        note: String? = nil
    ) {
        self.kind = kind
        self.succeeded = succeeded
        self.reclaimedBytes = reclaimedBytes
        self.removedItems = removedItems
        self.durationSeconds = durationSeconds
        self.note = note
    }
}

public struct OptimizationSummary: Codable, Sendable, Equatable {
    public let completedAt: Date
    public let succeededSteps: Int
    public let totalSteps: Int
    public let reclaimedBytes: UInt64
    public let removedItems: Int
    public let durationSeconds: Double
    public let totalRuns: Int
    public let lifetimeReclaimedBytes: UInt64

    public init(
        completedAt: Date,
        succeededSteps: Int,
        totalSteps: Int,
        reclaimedBytes: UInt64,
        removedItems: Int,
        durationSeconds: Double,
        totalRuns: Int,
        lifetimeReclaimedBytes: UInt64
    ) {
        self.completedAt = completedAt
        self.succeededSteps = succeededSteps
        self.totalSteps = totalSteps
        self.reclaimedBytes = reclaimedBytes
        self.removedItems = removedItems
        self.durationSeconds = durationSeconds
        self.totalRuns = totalRuns
        self.lifetimeReclaimedBytes = lifetimeReclaimedBytes
    }
}

public enum OptimizationPhase: Sendable, Equatable {
    case idle
    case running(stepIndex: Int, totalSteps: Int, currentStep: OptimizationStepKind, startedAt: Date)
    case finished(summary: OptimizationSummary, dismissed: Bool)
}

public struct OptimizationUIState: Sendable, Equatable {
    public let phase: OptimizationPhase
    public let totalRuns: Int
    public let lifetimeReclaimedBytes: UInt64
    public let lastCompletedAt: Date?

    public static let idle = OptimizationUIState(
        phase: .idle,
        totalRuns: 0,
        lifetimeReclaimedBytes: 0,
        lastCompletedAt: nil
    )

    public init(
        phase: OptimizationPhase,
        totalRuns: Int = 0,
        lifetimeReclaimedBytes: UInt64 = 0,
        lastCompletedAt: Date? = nil
    ) {
        self.phase = phase
        self.totalRuns = totalRuns
        self.lifetimeReclaimedBytes = lifetimeReclaimedBytes
        self.lastCompletedAt = lastCompletedAt
    }

    public var isRunning: Bool {
        if case .running = phase { return true }
        return false
    }

    /// Returns whether the status banner should currently be rendered on `page` (20s TTL) or `popover` (8s TTL).
    public func shouldShowBanner(now: Date, compact: Bool) -> Bool {
        switch phase {
        case .idle:
            return false
        case .running:
            return true
        case let .finished(summary, dismissed):
            guard !dismissed else { return false }
            let ttl: TimeInterval = compact ? 8.0 : 20.0
            let age = now.timeIntervalSince(summary.completedAt)
            return age >= -1.0 && age <= ttl
        }
    }
}

// MARK: - Command & Running-App Abstractions (Deterministic & Testable)

public protocol OptimizationCommandRunning: Sendable {
    func runCommand(executable: String, arguments: [String], timeoutSeconds: Double) -> Bool
}

public struct SystemOptimizationCommandRunner: OptimizationCommandRunning {
    public init() {}

    public func runCommand(executable: String, arguments: [String], timeoutSeconds: Double) -> Bool {
        guard executable.hasPrefix("/"),
              FileManager.default.isExecutableFile(atPath: executable) else {
            return false
        }
        return BoundedCommandRunner.run(
            executable: executable,
            arguments: arguments,
            timeoutSeconds: timeoutSeconds
        ) != nil
    }
}

public protocol RunningAppBundleProviding: Sendable {
    /// Returns lowercased bundle identifiers of currently running `.app` bundles.
    /// Returns `nil` when enumeration fails so saved-state cleanup can fail-closed safely.
    func activeBundleIdentifiers() -> Set<String>?
}

/// Discovers running `.app` bundle identifiers via `/bin/ps -Aeo comm=` + bundle `Info.plist`
/// without linking AppKit or opening a WindowServer connection.
public struct ProcessBundleIdentifierProvider: RunningAppBundleProviding {
    public init() {}

    public func activeBundleIdentifiers() -> Set<String>? {
        guard let output = BoundedCommandRunner.runText(
            executable: "/bin/ps",
            arguments: ["-Aeo", "comm="],
            timeoutSeconds: 2.0
        ) else {
            return nil
        }

        var bundleRoots: Set<String> = []
        for rawLine in output.split(whereSeparator: \.isNewline) {
            let path = String(rawLine).trimmingCharacters(in: .whitespacesAndNewlines)
            guard let appRange = path.range(of: ".app/") else { continue }
            let bundlePath = String(path[..<appRange.upperBound].dropLast()) // includes ".app"
            bundleRoots.insert(bundlePath)
        }

        var ids: Set<String> = []
        ids.reserveCapacity(bundleRoots.count)
        for bundlePath in bundleRoots {
            let infoPlist = URL(fileURLWithPath: bundlePath)
                .appendingPathComponent("Contents/Info.plist", isDirectory: false)
            if let data = try? Data(contentsOf: infoPlist),
               let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
               let bundleID = plist["CFBundleIdentifier"] as? String,
               !bundleID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                ids.insert(bundleID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
            }
        }
        return ids
    }
}

// MARK: - Safe Whitelist File Sweeper (Zero Symlink Escape, Zero Active-App Touch)

public enum SafeDirectorySweeper {
    public struct Target: Sendable, Equatable {
        public let url: URL
        public let bytes: UInt64

        public init(url: URL, bytes: UInt64) {
            self.url = url
            self.bytes = bytes
        }
    }

    public struct Plan: Sendable, Equatable {
        public let targets: [Target]
        public var totalBytes: UInt64 { targets.reduce(0) { $0 &+ $1.bytes } }

        public init(targets: [Target]) {
            self.targets = targets
        }

        public static let empty = Plan(targets: [])
    }

    private static let allowedDiagnosticExtensions: Set<String> = ["ips", "crash", "diag", "spin"]
    private static let maxSizeScanFilesPerTarget = 2_000

    /// Plans deletion of stale `*.savedState` directories older than `minAgeDays`,
    /// strictly skipping symbolic links, path escapes, and any currently running app bundle ID.
    public static func planSavedStateCleanup(
        baseDirectory: URL,
        now: Date = .now,
        minAgeDays: Int = 30,
        runningBundleIDs: Set<String>
    ) -> Plan {
        guard let canonicalBase = verifiedCanonicalDirectory(baseDirectory) else {
            return .empty
        }
        let cutoff = now.addingTimeInterval(-Double(max(1, minAgeDays)) * 86_400.0)
        let runningLower = Set(runningBundleIDs.map { $0.lowercased() })

        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: canonicalBase,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey],
            options: [.skipsSubdirectoryDescendants]
        ) else {
            return .empty
        }

        var targets: [Target] = []
        for entry in entries {
            let name = entry.lastPathComponent
            guard name.hasSuffix(".savedState") else { continue }
            let bundleID = String(name.dropLast(".savedState".count)).lowercased()
            guard !bundleID.isEmpty, !runningLower.contains(bundleID) else { continue }

            guard let values = try? entry.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey]),
                  values.isSymbolicLink != true,
                  values.isDirectory == true,
                  let modified = values.contentModificationDate,
                  modified < cutoff else {
                continue
            }

            let canonicalEntry = entry.resolvingSymlinksInPath().standardizedFileURL
            guard isStrictlyInside(canonicalEntry, base: canonicalBase) else { continue }

            let size = directoryFileSize(canonicalEntry, allowedBase: canonicalBase)
            targets.append(Target(url: canonicalEntry, bytes: size))
        }

        return Plan(targets: targets.sorted { $0.url.lastPathComponent < $1.url.lastPathComponent })
    }

    /// Plans deletion of stale crash/diagnostic report files (`ips`, `crash`, `diag`, `spin`)
    /// older than `minAgeDays` inside `~/Library/Logs/DiagnosticReports`.
    public static func planDiagnosticReportsCleanup(
        baseDirectory: URL,
        now: Date = .now,
        minAgeDays: Int = 14
    ) -> Plan {
        guard let canonicalBase = verifiedCanonicalDirectory(baseDirectory) else {
            return .empty
        }
        let cutoff = now.addingTimeInterval(-Double(max(1, minAgeDays)) * 86_400.0)

        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: canonicalBase,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey, .fileSizeKey],
            options: [.skipsSubdirectoryDescendants]
        ) else {
            return .empty
        }

        var targets: [Target] = []
        for entry in entries {
            let ext = entry.pathExtension.lowercased()
            guard allowedDiagnosticExtensions.contains(ext) else { continue }

            guard let values = try? entry.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey, .fileSizeKey]),
                  values.isSymbolicLink != true,
                  values.isRegularFile == true,
                  let modified = values.contentModificationDate,
                  modified < cutoff else {
                continue
            }

            let canonicalEntry = entry.resolvingSymlinksInPath().standardizedFileURL
            guard isStrictlyInside(canonicalEntry, base: canonicalBase) else { continue }

            let bytes = UInt64(max(0, values.fileSize ?? 0))
            targets.append(Target(url: canonicalEntry, bytes: bytes))
        }

        return Plan(targets: targets.sorted { $0.url.lastPathComponent < $1.url.lastPathComponent })
    }

    /// Executes a planned sweep with a final containment + non-symlink re-check before each removal.
    public static func execute(
        plan: Plan,
        allowedBaseDirectory: URL,
        dryRun: Bool = false
    ) -> (removedCount: Int, reclaimedBytes: UInt64) {
        guard !plan.targets.isEmpty,
              let canonicalBase = verifiedCanonicalDirectory(allowedBaseDirectory) else {
            return (0, 0)
        }

        var removed = 0
        var reclaimed: UInt64 = 0
        let fm = FileManager.default

        for target in plan.targets {
            guard let vals = try? target.url.resourceValues(forKeys: [.isSymbolicLinkKey]),
                  vals.isSymbolicLink != true else {
                continue
            }
            let canonicalTarget = target.url.resolvingSymlinksInPath().standardizedFileURL
            guard isStrictlyInside(canonicalTarget, base: canonicalBase) else { continue }

            if dryRun {
                removed += 1
                reclaimed &+= target.bytes
                continue
            }

            do {
                try fm.removeItem(at: canonicalTarget)
                removed += 1
                reclaimed &+= target.bytes
            } catch {
                // Skip locked or concurrently removed entries cleanly without failing the batch.
                continue
            }
        }
        return (removed, reclaimed)
    }

    private static func verifiedCanonicalDirectory(_ url: URL) -> URL? {
        guard let vals = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
              vals.isSymbolicLink != true,
              vals.isDirectory == true else {
            return nil
        }
        let canonical = url.resolvingSymlinksInPath().standardizedFileURL
        guard !canonical.path.isEmpty, canonical.path != "/" else { return nil }
        return canonical
    }

    private static func isStrictlyInside(_ candidate: URL, base: URL) -> Bool {
        let basePath = base.path.hasSuffix("/") ? base.path : base.path + "/"
        return candidate.path.hasPrefix(basePath) && candidate.path.count > basePath.count
    }

    private static func directoryFileSize(_ dirURL: URL, allowedBase: URL) -> UInt64 {
        guard let enumerator = FileManager.default.enumerator(
            at: dirURL,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey],
            options: []
        ) else {
            return 0
        }
        var total: UInt64 = 0
        var scanned = 0
        for case let fileURL as URL in enumerator {
            scanned += 1
            if scanned > maxSizeScanFilesPerTarget { break }
            guard let vals = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
                  vals.isSymbolicLink != true else {
                continue
            }
            if vals.isRegularFile == true {
                let canonical = fileURL.resolvingSymlinksInPath().standardizedFileURL
                if isStrictlyInside(canonical, base: allowedBase) {
                    total &+= UInt64(max(0, vals.fileSize ?? 0))
                }
            }
        }
        return total
    }
}

// MARK: - Persistent Optimization History (Stored in Plugin `dataDirectory`)

public struct OptimizationHistoryRecord: Codable, Sendable, Equatable {
    public var totalRuns: Int
    public var lifetimeReclaimedBytes: UInt64
    public var lastCompletedAt: Date?

    public init(totalRuns: Int = 0, lifetimeReclaimedBytes: UInt64 = 0, lastCompletedAt: Date? = nil) {
        self.totalRuns = totalRuns
        self.lifetimeReclaimedBytes = lifetimeReclaimedBytes
        self.lastCompletedAt = lastCompletedAt
    }
}

public final class OptimizationHistoryStore: @unchecked Sendable {
    private let lock = NSLock()
    private var fileURL: URL?
    private var record = OptimizationHistoryRecord()

    public init(dataDirectory: URL? = nil) {
        if let dataDirectory {
            configure(dataDirectory: dataDirectory)
        }
    }

    public func configure(dataDirectory: URL?) {
        lock.withLock {
            guard let dataDirectory, !dataDirectory.path.isEmpty else {
                fileURL = nil
                return
            }
            let target = dataDirectory.appendingPathComponent("optimize-history.json", isDirectory: false)
            fileURL = target
            if let data = try? Data(contentsOf: target) {
                let decoder = JSONDecoder()
                decoder.dateDecodingStrategy = .iso8601
                if let loaded = try? decoder.decode(OptimizationHistoryRecord.self, from: data) {
                    record = loaded
                }
            }
        }
    }

    public func currentRecord() -> OptimizationHistoryRecord {
        lock.withLock { record }
    }

    @discardableResult
    public func recordRun(reclaimedBytes: UInt64, completedAt: Date) -> OptimizationHistoryRecord {
        let (updated, url) = lock.withLock { () -> (OptimizationHistoryRecord, URL?) in
            record.totalRuns += 1
            record.lifetimeReclaimedBytes &+= reclaimedBytes
            record.lastCompletedAt = completedAt
            return (record, fileURL)
        }
        if let url {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            if let data = try? encoder.encode(updated) {
                try? FileManager.default.createDirectory(
                    at: url.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                try? data.write(to: url, options: .atomic)
            }
        }
        return updated
    }
}

// MARK: - Asynchronous Serial Optimization Coordinator

public protocol SystemOptimizing: AnyObject, Sendable {
    func configureDataDirectory(_ path: String?)
    func currentState(now: Date) -> OptimizationUIState
    func startIfEligible(
        now: Date,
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

    private let commandRunner: any OptimizationCommandRunning
    private let runningAppsProvider: any RunningAppBundleProviding
    private let historyStore: OptimizationHistoryStore
    private let savedStateDirectory: URL
    private let diagnosticReportsDirectory: URL
    private let cooldownSeconds: TimeInterval
    private let dryRun: Bool

    private var phase: OptimizationPhase = .idle
    private var lastFinishedAt: Date = .distantPast
    private var isCancelled = false

    public init(
        commandRunner: any OptimizationCommandRunning = SystemOptimizationCommandRunner(),
        runningAppsProvider: any RunningAppBundleProviding = ProcessBundleIdentifierProvider(),
        historyStore: OptimizationHistoryStore = OptimizationHistoryStore(),
        savedStateDirectory: URL? = nil,
        diagnosticReportsDirectory: URL? = nil,
        cooldownSeconds: TimeInterval = 10.0,
        dryRun: Bool = false
    ) {
        let home = FileManager.default.homeDirectoryForCurrentUser
        self.commandRunner = commandRunner
        self.runningAppsProvider = runningAppsProvider
        self.historyStore = historyStore
        self.savedStateDirectory = savedStateDirectory
            ?? home.appendingPathComponent("Library/Saved Application State", isDirectory: true)
        self.diagnosticReportsDirectory = diagnosticReportsDirectory
            ?? home.appendingPathComponent("Library/Logs/DiagnosticReports", isDirectory: true)
        self.cooldownSeconds = max(0, cooldownSeconds)
        self.dryRun = dryRun
    }

    public func configureDataDirectory(_ path: String?) {
        guard let trimmed = path?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return
        }
        historyStore.configure(dataDirectory: URL(fileURLWithPath: trimmed, isDirectory: true))
    }

    public func currentState(now: Date = .now) -> OptimizationUIState {
        let currentPhase = lock.withLock { phase }
        let hist = historyStore.currentRecord()
        return OptimizationUIState(
            phase: currentPhase,
            totalRuns: hist.totalRuns,
            lifetimeReclaimedBytes: hist.lifetimeReclaimedBytes,
            lastCompletedAt: hist.lastCompletedAt
        )
    }

    public func dismissBanner() {
        lock.withLock {
            if case let .finished(summary, _) = phase {
                phase = .finished(summary: summary, dismissed: true)
            }
        }
    }

    public func cancel() {
        lock.withLock {
            isCancelled = true
        }
    }

    public func startIfEligible(
        now: Date = .now,
        onStateChange: @escaping @Sendable (OptimizationUIState) -> Void,
        onCompleted: @escaping @Sendable (OptimizationSummary) -> Void
    ) -> OptimizationStartOutcome {
        let steps = OptimizationStepKind.allCases
        let checkResult: OptimizationStartOutcome = lock.withLock {
            if case .running = phase {
                return .alreadyRunning
            }
            let elapsedSinceLast = now.timeIntervalSince(lastFinishedAt)
            if cooldownSeconds > 0 && elapsedSinceLast >= 0 && elapsedSinceLast < cooldownSeconds {
                let remaining = max(1, Int(ceil(cooldownSeconds - elapsedSinceLast)))
                return .coolingDown(remainingSeconds: remaining)
            }
            isCancelled = false
            phase = .running(
                stepIndex: 1,
                totalSteps: steps.count,
                currentStep: steps[0],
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

    private func runPipeline(
        steps: [OptimizationStepKind],
        startedAt: Date,
        onStateChange: @escaping @Sendable (OptimizationUIState) -> Void,
        onCompleted: @escaping @Sendable (OptimizationSummary) -> Void
    ) {
        let wallStart = Date.now
        var succeededCount = 0
        var totalReclaimed: UInt64 = 0
        var totalRemoved = 0

        for (index, step) in steps.enumerated() {
            if lock.withLock({ isCancelled }) {
                lock.withLock { phase = .idle }
                return
            }

            if index > 0 {
                lock.withLock {
                    phase = .running(
                        stepIndex: index + 1,
                        totalSteps: steps.count,
                        currentStep: step,
                        startedAt: startedAt
                    )
                }
                onStateChange(currentState(now: .now))
            }

            let outcome = executeStep(step, now: .now)
            if outcome.succeeded {
                succeededCount += 1
            }
            totalReclaimed &+= outcome.reclaimedBytes
            totalRemoved += outcome.removedItems
        }

        if lock.withLock({ isCancelled }) {
            lock.withLock { phase = .idle }
            return
        }

        let finishedAt = Date.now
        let elapsed = max(0.1, finishedAt.timeIntervalSince(wallStart))
        let updatedHist = historyStore.recordRun(reclaimedBytes: totalReclaimed, completedAt: finishedAt)

        let summary = OptimizationSummary(
            completedAt: finishedAt,
            succeededSteps: succeededCount,
            totalSteps: steps.count,
            reclaimedBytes: totalReclaimed,
            removedItems: totalRemoved,
            durationSeconds: elapsed,
            totalRuns: updatedHist.totalRuns,
            lifetimeReclaimedBytes: updatedHist.lifetimeReclaimedBytes
        )

        lock.withLock {
            phase = .finished(summary: summary, dismissed: false)
            lastFinishedAt = finishedAt
        }

        let finalState = currentState(now: finishedAt)
        onStateChange(finalState)
        onCompleted(summary)
    }

    private func executeStep(_ step: OptimizationStepKind, now: Date) -> OptimizationStepOutcome {
        let t0 = Date.now
        switch step {
        case .dnsCache:
            let ok = commandRunner.runCommand(
                executable: "/usr/bin/dscacheutil",
                arguments: ["-flushcache"],
                timeoutSeconds: 6.0
            )
            return OptimizationStepOutcome(
                kind: step,
                succeeded: ok,
                durationSeconds: Date.now.timeIntervalSince(t0)
            )

        case .quickLookCache:
            let reloadOK = commandRunner.runCommand(
                executable: "/usr/bin/qlmanage",
                arguments: ["-r"],
                timeoutSeconds: 6.0
            )
            let cacheOK = commandRunner.runCommand(
                executable: "/usr/bin/qlmanage",
                arguments: ["-r", "cache"],
                timeoutSeconds: 8.0
            )
            return OptimizationStepOutcome(
                kind: step,
                succeeded: reloadOK || cacheOK,
                durationSeconds: Date.now.timeIntervalSince(t0)
            )

        case .launchServices:
            let ok = commandRunner.runCommand(
                executable: "/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister",
                arguments: ["-gc"],
                timeoutSeconds: 10.0
            )
            return OptimizationStepOutcome(
                kind: step,
                succeeded: ok,
                durationSeconds: Date.now.timeIntervalSince(t0)
            )

        case .staleSavedStates:
            // Fail-closed: if running app bundle IDs cannot be determined, skip deleting saved states.
            guard let runningBundleIDs = runningAppsProvider.activeBundleIdentifiers() else {
                return OptimizationStepOutcome(
                    kind: step,
                    succeeded: false,
                    durationSeconds: Date.now.timeIntervalSince(t0),
                    note: "Skipped: could not inspect running applications"
                )
            }
            let plan = SafeDirectorySweeper.planSavedStateCleanup(
                baseDirectory: savedStateDirectory,
                now: now,
                minAgeDays: 30,
                runningBundleIDs: runningBundleIDs
            )
            let (removed, reclaimed) = SafeDirectorySweeper.execute(
                plan: plan,
                allowedBaseDirectory: savedStateDirectory,
                dryRun: dryRun
            )
            return OptimizationStepOutcome(
                kind: step,
                succeeded: true,
                reclaimedBytes: reclaimed,
                removedItems: removed,
                durationSeconds: Date.now.timeIntervalSince(t0)
            )

        case .staleDiagnosticReports:
            let plan = SafeDirectorySweeper.planDiagnosticReportsCleanup(
                baseDirectory: diagnosticReportsDirectory,
                now: now,
                minAgeDays: 14
            )
            let (removed, reclaimed) = SafeDirectorySweeper.execute(
                plan: plan,
                allowedBaseDirectory: diagnosticReportsDirectory,
                dryRun: dryRun
            )
            return OptimizationStepOutcome(
                kind: step,
                succeeded: true,
                reclaimedBytes: reclaimed,
                removedItems: removed,
                durationSeconds: Date.now.timeIntervalSince(t0)
            )
        }
    }
}
