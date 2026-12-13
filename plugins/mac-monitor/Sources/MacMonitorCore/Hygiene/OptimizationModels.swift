import AppKit
import Darwin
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

// MARK: - Passwordless One-Click Optimization Models

public enum OptimizationStepKind: String, CaseIterable, Sendable, Equatable, Codable {
    case aiUpdaterResiduals
    case browserAndElectronCaches
    case aiToolArtifacts
    case developerToolCaches
    case staleLogsAndStates
    case launchServices

    public func localizedTitle(_ locale: MonitorLocale) -> String {
        switch self {
        case .aiUpdaterResiduals:
            locale.text("清理 AI 应用更新残留与迁移备份", "Clearing AI updater files & migration backups")
        case .browserAndElectronCaches:
            locale.text("清理已关闭浏览器与 AI 桌面缓存", "Clearing inactive browser & AI app caches")
        case .aiToolArtifacts:
            locale.text("清理 AI 临时缓存、旧版工具与残片", "Clearing AI temps, old runtimes & partials")
        case .developerToolCaches:
            locale.text("清理开发工具与过期构建缓存", "Clearing dev & stale build caches")
        case .staleLogsAndStates:
            locale.text("清理过期日志与陈旧窗口状态", "Clearing stale logs & window states")
        case .launchServices:
            locale.text("整理 LaunchServices 孤立关联记录", "Compacting orphaned LaunchServices entries")
        }
    }

    public func localizedShortCategory(_ locale: MonitorLocale) -> String {
        switch self {
        case .aiUpdaterResiduals:
            locale.text("更新残包", "Updaters")
        case .browserAndElectronCaches:
            locale.text("应用缓存", "Apps")
        case .aiToolArtifacts:
            locale.text("AI 垃圾", "AI Temps")
        case .developerToolCaches:
            locale.text("开发缓存", "Dev")
        case .staleLogsAndStates:
            locale.text("日志与状态", "Logs")
        case .launchServices:
            locale.text("关联库", "LaunchServices")
        }
    }
}

public struct OptimizationStepOutcome: Sendable, Equatable {
    public let kind: OptimizationStepKind
    public let succeeded: Bool
    public let reclaimedDiskBytes: UInt64
    public let removedItems: Int
    public let skippedRunningAppNames: [String]
    public let durationSeconds: Double
    public let note: String?

    public init(
        kind: OptimizationStepKind,
        succeeded: Bool,
        reclaimedDiskBytes: UInt64 = 0,
        removedItems: Int = 0,
        skippedRunningAppNames: [String] = [],
        durationSeconds: Double = 0,
        note: String? = nil
    ) {
        self.kind = kind
        self.succeeded = succeeded
        self.reclaimedDiskBytes = reclaimedDiskBytes
        self.removedItems = removedItems
        self.skippedRunningAppNames = skippedRunningAppNames
        self.durationSeconds = durationSeconds
        self.note = note
    }
}

public struct OptimizationCategoryBreakdown: Codable, Sendable, Equatable {
    public let kind: OptimizationStepKind
    public let reclaimedBytes: UInt64
    public let removedItems: Int
    public let skippedRunningApps: Int
    public let succeeded: Bool
    public let note: String?

    public init(
        kind: OptimizationStepKind,
        reclaimedBytes: UInt64 = 0,
        removedItems: Int = 0,
        skippedRunningApps: Int = 0,
        succeeded: Bool = true,
        note: String? = nil
    ) {
        self.kind = kind
        self.reclaimedBytes = reclaimedBytes
        self.removedItems = removedItems
        self.skippedRunningApps = skippedRunningApps
        self.succeeded = succeeded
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
    public let breakdowns: [OptimizationCategoryBreakdown]
    public let skippedRunningAppNames: [String]
    public let didCompactLaunchServices: Bool

    public var skippedRunningApps: Int {
        skippedRunningAppNames.count
    }

    public init(
        completedAt: Date,
        succeededSteps: Int,
        totalSteps: Int,
        reclaimedBytes: UInt64,
        removedItems: Int,
        durationSeconds: Double,
        totalRuns: Int,
        lifetimeReclaimedBytes: UInt64,
        breakdowns: [OptimizationCategoryBreakdown] = [],
        skippedRunningAppNames: [String] = [],
        didCompactLaunchServices: Bool = false
    ) {
        self.completedAt = completedAt
        self.succeededSteps = succeededSteps
        self.totalSteps = totalSteps
        self.reclaimedBytes = reclaimedBytes
        self.removedItems = removedItems
        self.durationSeconds = durationSeconds
        self.totalRuns = totalRuns
        self.lifetimeReclaimedBytes = lifetimeReclaimedBytes
        self.breakdowns = breakdowns
        self.skippedRunningAppNames = skippedRunningAppNames
        self.didCompactLaunchServices = didCompactLaunchServices
    }
}

public enum OptimizationPhase: Sendable, Equatable {
    case idle
    case running(
        stepIndex: Int,
        totalSteps: Int,
        currentStep: OptimizationStepKind,
        progressFraction: Double,
        reclaimedBytesSoFar: UInt64,
        removedItemsSoFar: Int,
        startedAt: Date
    )
    case finished(summary: OptimizationSummary, dismissed: Bool)
}

public struct OptimizationCooldownNotice: Sendable, Equatable {
    public let remainingSeconds: Int
    public let expiresAt: Date

    public init(remainingSeconds: Int, expiresAt: Date) {
        self.remainingSeconds = remainingSeconds
        self.expiresAt = expiresAt
    }

    public func isActive(now: Date) -> Bool {
        now < expiresAt
    }
}

public struct OptimizationUIState: Sendable, Equatable {
    public let phase: OptimizationPhase
    public let totalRuns: Int
    public let lifetimeReclaimedBytes: UInt64
    public let lastCompletedAt: Date?
    public let cooldownNotice: OptimizationCooldownNotice?

    public static let idle = OptimizationUIState(
        phase: .idle,
        totalRuns: 0,
        lifetimeReclaimedBytes: 0,
        lastCompletedAt: nil,
        cooldownNotice: nil
    )

    public init(
        phase: OptimizationPhase,
        totalRuns: Int = 0,
        lifetimeReclaimedBytes: UInt64 = 0,
        lastCompletedAt: Date? = nil,
        cooldownNotice: OptimizationCooldownNotice? = nil
    ) {
        self.phase = phase
        self.totalRuns = totalRuns
        self.lifetimeReclaimedBytes = lifetimeReclaimedBytes
        self.lastCompletedAt = lastCompletedAt
        self.cooldownNotice = cooldownNotice
    }

    public var isRunning: Bool {
        if case .running = phase { return true }
        return false
    }

    public func activeCooldownNotice(now: Date) -> OptimizationCooldownNotice? {
        guard !isRunning, let notice = cooldownNotice, notice.isActive(now: now) else {
            return nil
        }
        return notice
    }

    /// Returns whether the optimization hero panel or transient cooldown notice should render on `page` (25s TTL) or `popover` (10s TTL).
    public func shouldShowBanner(now: Date, compact: Bool) -> Bool {
        switch phase {
        case .idle:
            return activeCooldownNotice(now: now) != nil
        case .running:
            return true
        case let .finished(summary, dismissed):
            if dismissed {
                return activeCooldownNotice(now: now) != nil
            }
            let ttl: TimeInterval = compact ? 10.0 : 25.0
            let age = now.timeIntervalSince(summary.completedAt)
            if age >= -1.0 && age <= ttl {
                return true
            }
            return activeCooldownNotice(now: now) != nil
        }
    }

    /// Returns whether the menu bar should show a live sweep progress or 3s completion pulse.
    public func shouldShowMenuBarPulse(now: Date) -> Bool {
        switch phase {
        case .idle:
            return false
        case .running:
            return true
        case let .finished(summary, dismissed):
            guard !dismissed else { return false }
            let age = now.timeIntervalSince(summary.completedAt)
            return age >= -1.0 && age <= 3.0
        }
    }
}

// MARK: - Command & Running-App Abstractions (Strictly Passwordless, Cancellable & Testable)

public protocol OptimizationCommandRunning: Sendable {
    func runCommand(
        executable: String,
        arguments: [String],
        timeoutSeconds: Double,
        cancellation: CommandCancellation?
    ) -> Bool
}

public extension OptimizationCommandRunning {
    func runCommand(executable: String, arguments: [String], timeoutSeconds: Double) -> Bool {
        runCommand(executable: executable, arguments: arguments, timeoutSeconds: timeoutSeconds, cancellation: nil)
    }
}

public struct SystemOptimizationCommandRunner: OptimizationCommandRunning {
    public init() {}

    public func runCommand(
        executable: String,
        arguments: [String],
        timeoutSeconds: Double,
        cancellation: CommandCancellation?
    ) -> Bool {
        guard executable.hasPrefix("/"),
              FileManager.default.isExecutableFile(atPath: executable) else {
            return false
        }
        return BoundedCommandRunner.run(
            executable: executable,
            arguments: arguments,
            timeoutSeconds: timeoutSeconds,
            cancellation: cancellation
        ) != nil
    }
}

public protocol RunningAppBundleProviding: Sendable {
    /// Returns lowercased bundle identifiers of currently running `.app` bundles.
    /// Returns `nil` when enumeration fails so running-app-sensitive cleanup fails closed safely.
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
            let bundlePath = String(path[..<appRange.upperBound].dropLast())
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


// MARK: - Persistent Optimization History (Stored in Plugin `dataDirectory`)

public struct OptimizationHistoryRecord: Codable, Sendable, Equatable {
    public var totalRuns: Int
    public var lifetimeReclaimedBytes: UInt64
    public var lastCompletedAt: Date?
    public var lastLaunchServicesGCAt: Date?

    public init(
        totalRuns: Int = 0,
        lifetimeReclaimedBytes: UInt64 = 0,
        lastCompletedAt: Date? = nil,
        lastLaunchServicesGCAt: Date? = nil
    ) {
        self.totalRuns = totalRuns
        self.lifetimeReclaimedBytes = lifetimeReclaimedBytes
        self.lastCompletedAt = lastCompletedAt
        self.lastLaunchServicesGCAt = lastLaunchServicesGCAt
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
    public func recordRun(
        reclaimedBytes: UInt64,
        completedAt: Date,
        launchServicesGCAt: Date? = nil
    ) -> OptimizationHistoryRecord {
        let (updated, url) = lock.withLock { () -> (OptimizationHistoryRecord, URL?) in
            record.totalRuns += 1
            record.lifetimeReclaimedBytes &+= reclaimedBytes
            record.lastCompletedAt = completedAt
            if let launchServicesGCAt {
                record.lastLaunchServicesGCAt = launchServicesGCAt
            }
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

