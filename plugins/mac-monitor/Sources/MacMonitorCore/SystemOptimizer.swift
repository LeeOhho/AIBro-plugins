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
            locale.text("清理 AI 应用更新残留与迁移备份", "Clearing AI app updater leftovers")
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

// MARK: - Safe Whitelist Cache & Log Sweeper (Zero Symlink Escape, File-Level Freshness, Running-App Guard)

public enum SafeDirectorySweeper {
    public struct Target: Sendable, Equatable {
        public let url: URL
        public let baseDirectory: URL
        public let bytes: UInt64
        /// Optional parent directories inside `baseDirectory` to prune if emptied after removing targets.
        public let pruneEmptyParentsUnder: URL?

        public init(url: URL, baseDirectory: URL, bytes: UInt64, pruneEmptyParentsUnder: URL? = nil) {
            self.url = url
            self.baseDirectory = baseDirectory
            self.bytes = bytes
            self.pruneEmptyParentsUnder = pruneEmptyParentsUnder
        }
    }

    public struct Plan: Sendable, Equatable {
        public let targets: [Target]
        public let skippedRunningAppNames: [String]
        public var totalBytes: UInt64 { targets.reduce(0) { $0 &+ $1.bytes } }

        public init(targets: [Target], skippedRunningAppNames: [String] = []) {
            self.targets = targets
            self.skippedRunningAppNames = skippedRunningAppNames
        }

        public static let empty = Plan(targets: [])
    }

    public struct BrowserCacheDescriptor: Sendable, Equatable {
        public let displayName: String
        public let relativeCacheRoot: String
        public let profileSubpaths: [String]
        public let bundleIDs: Set<String>

        public init(
            displayName: String,
            relativeCacheRoot: String,
            profileSubpaths: [String],
            bundleIDs: Set<String>
        ) {
            self.displayName = displayName
            self.relativeCacheRoot = relativeCacheRoot
            self.profileSubpaths = profileSubpaths
            self.bundleIDs = Set(bundleIDs.map { $0.lowercased() })
        }
    }

    public struct DesktopAppCacheDescriptor: Sendable, Equatable {
        public let displayName: String
        public let appSupportFolder: String
        public let bundleIDs: Set<String>

        public init(displayName: String, appSupportFolder: String, bundleIDs: Set<String>) {
            self.displayName = displayName
            self.appSupportFolder = appSupportFolder
            self.bundleIDs = Set(bundleIDs.map { $0.lowercased() })
        }
    }

    private static let allowedDiagnosticExtensions: Set<String> = ["ips", "crash", "diag", "spin", "hang", "gpurestart"]
    private static let allowedGeneralLogExtensions: Set<String> = ["log", "gz", "old", "bz2"]
    private static let updaterArchiveExtensions: Set<String> = ["zip", "dmg", "pkg", "blockmap", "nupkg", "tar", "gz", "xz"]
    private static let maxScanEntriesPerRoot = 150_000
    private static let activeWriteGraceSeconds: TimeInterval = 60.0
    private static let updaterResidualMinAgeSeconds: TimeInterval = 48.0 * 3_600.0
    private static let migrationBackupMinAgeSeconds: TimeInterval = 72.0 * 3_600.0
    private static let aiPartialMinAgeSeconds: TimeInterval = 24.0 * 3_600.0

    /// Known Chromium, AI browser & Firefox cache roots under `~/Library/Caches/`, paired with bundle IDs
    /// so running browsers/apps are NEVER corrupted mid-session.
    public static let browserCacheDescriptors: [BrowserCacheDescriptor] = [
        BrowserCacheDescriptor(
            displayName: "Chrome",
            relativeCacheRoot: "Library/Caches/Google/Chrome",
            profileSubpaths: ["Cache/Cache_Data", "Cache", "Code Cache"],
            bundleIDs: ["com.google.chrome", "com.google.chrome.beta", "com.google.chrome.dev", "com.google.chrome.canary"]
        ),
        BrowserCacheDescriptor(
            displayName: "Edge",
            relativeCacheRoot: "Library/Caches/Microsoft Edge",
            profileSubpaths: ["Cache/Cache_Data", "Cache", "Code Cache"],
            bundleIDs: ["com.microsoft.edgemac", "com.microsoft.edgemac.beta", "com.microsoft.edgemac.dev", "com.microsoft.edgemac.canary"]
        ),
        BrowserCacheDescriptor(
            displayName: "Brave",
            relativeCacheRoot: "Library/Caches/BraveSoftware/Brave-Browser",
            profileSubpaths: ["Cache/Cache_Data", "Cache", "Code Cache"],
            bundleIDs: ["com.brave.browser", "com.brave.browser.beta", "com.brave.browser.nightly"]
        ),
        BrowserCacheDescriptor(
            displayName: "Arc",
            relativeCacheRoot: "Library/Caches/company.thebrowser.Browser",
            profileSubpaths: ["Cache/Cache_Data", "Cache", "Code Cache"],
            bundleIDs: ["company.thebrowser.browser"]
        ),
        BrowserCacheDescriptor(
            displayName: "Dia",
            relativeCacheRoot: "Library/Caches/company.thebrowser.dia",
            profileSubpaths: ["Cache/Cache_Data", "Cache", "Code Cache"],
            bundleIDs: ["company.thebrowser.dia"]
        ),
        BrowserCacheDescriptor(
            displayName: "ego lite",
            relativeCacheRoot: "Library/Caches/Citro Labs/ego lite",
            profileSubpaths: ["Cache/Cache_Data", "Cache", "Code Cache"],
            bundleIDs: ["com.citrolabs.ego.lite"]
        ),
        BrowserCacheDescriptor(
            displayName: "Codex",
            relativeCacheRoot: "Library/Caches/Codex",
            profileSubpaths: ["Cache/Cache_Data", "Cache", "Code Cache", "Partitions"],
            bundleIDs: ["com.openai.codex", "com.openai.codex.desktop"]
        ),
        BrowserCacheDescriptor(
            displayName: "Chromium",
            relativeCacheRoot: "Library/Caches/Chromium",
            profileSubpaths: ["Cache/Cache_Data", "Cache", "Code Cache"],
            bundleIDs: ["org.chromium.chromium"]
        ),
        BrowserCacheDescriptor(
            displayName: "Vivaldi",
            relativeCacheRoot: "Library/Caches/Vivaldi",
            profileSubpaths: ["Cache/Cache_Data", "Cache", "Code Cache"],
            bundleIDs: ["com.vivaldi.vivaldi"]
        ),
        BrowserCacheDescriptor(
            displayName: "Firefox",
            relativeCacheRoot: "Library/Caches/Firefox/Profiles",
            profileSubpaths: ["cache2"],
            bundleIDs: ["org.mozilla.firefox", "org.mozilla.firefoxdeveloperedition", "org.mozilla.nightly"]
        ),
    ]

    /// Known AI & developer Electron/Chromium desktop apps under `~/Library/Application Support/<folder>/`
    /// paired with their bundle IDs so active apps are skipped safely and user logins/storage are never touched.
    public static let desktopAppCacheDescriptors: [DesktopAppCacheDescriptor] = [
        // AI IDEs & desktop assistants (synced with AIDesktopAppCatalog)
        DesktopAppCacheDescriptor(displayName: "Antigravity", appSupportFolder: "Antigravity", bundleIDs: ["com.google.antigravity"]),
        DesktopAppCacheDescriptor(displayName: "Cursor", appSupportFolder: "Cursor", bundleIDs: ["com.todesktop.230313mzl4w4u92"]),
        DesktopAppCacheDescriptor(displayName: "VS Code", appSupportFolder: "Code", bundleIDs: ["com.microsoft.vscode"]),
        DesktopAppCacheDescriptor(displayName: "VS Code Insiders", appSupportFolder: "Code - Insiders", bundleIDs: ["com.microsoft.vscodeinsiders"]),
        DesktopAppCacheDescriptor(displayName: "Windsurf", appSupportFolder: "Windsurf", bundleIDs: ["com.exafunction.windsurf"]),
        DesktopAppCacheDescriptor(displayName: "Trae", appSupportFolder: "Trae", bundleIDs: ["com.trae.app", "cn.trae.app"]),
        DesktopAppCacheDescriptor(displayName: "Trae CN", appSupportFolder: "Trae CN", bundleIDs: ["cn.trae.app", "com.trae.app"]),
        DesktopAppCacheDescriptor(displayName: "Claude", appSupportFolder: "Claude", bundleIDs: ["com.anthropic.claudefordesktop"]),
        DesktopAppCacheDescriptor(displayName: "ChatGPT", appSupportFolder: "ChatGPT", bundleIDs: ["com.openai.chat", "com.openai.codex"]),
        DesktopAppCacheDescriptor(displayName: "Codex", appSupportFolder: "Codex", bundleIDs: ["com.openai.codex.desktop", "com.openai.codex"]),
        DesktopAppCacheDescriptor(displayName: "Cherry Studio", appSupportFolder: "CherryStudio", bundleIDs: ["com.kangfenmao.cherrystudio"]),
        DesktopAppCacheDescriptor(displayName: "Cherry Studio", appSupportFolder: "Cherry Studio", bundleIDs: ["com.kangfenmao.cherrystudio"]),
        DesktopAppCacheDescriptor(displayName: "LM Studio", appSupportFolder: "LM Studio", bundleIDs: ["ai.elementlabs.lmstudio"]),
        DesktopAppCacheDescriptor(displayName: "Kiro", appSupportFolder: "Kiro", bundleIDs: ["dev.kiro.desktop", "com.aws.kiro"]),
        DesktopAppCacheDescriptor(displayName: "Qoder", appSupportFolder: "Qoder", bundleIDs: ["com.qoder.ide", "com.alibaba.qoder"]),
        DesktopAppCacheDescriptor(displayName: "CodeBuddy", appSupportFolder: "CodeBuddy", bundleIDs: ["com.tencent.codebuddy"]),
        DesktopAppCacheDescriptor(displayName: "CodeBuddy", appSupportFolder: "CodeBuddy IDE", bundleIDs: ["com.tencent.codebuddy"]),
        DesktopAppCacheDescriptor(displayName: "ZCode", appSupportFolder: "ZCode", bundleIDs: ["dev.zcode.app"]),
        DesktopAppCacheDescriptor(displayName: "OpenCode", appSupportFolder: "OpenCode", bundleIDs: ["ai.opencode.desktop"]),
        DesktopAppCacheDescriptor(displayName: "OpenCode", appSupportFolder: "ai.opencode.desktop", bundleIDs: ["ai.opencode.desktop"]),
        DesktopAppCacheDescriptor(displayName: "MiniMax", appSupportFolder: "MiniMax", bundleIDs: ["com.minimax.agent.cn.inside", "com.minimax.agent"]),
        DesktopAppCacheDescriptor(displayName: "MiniMax Inside Code", appSupportFolder: "MiniMax Inside Code", bundleIDs: ["com.minimax.agent.cn.inside", "com.minimax.agent"]),
        DesktopAppCacheDescriptor(displayName: "Msty", appSupportFolder: "Msty", bundleIDs: ["app.msty.app"]),
        DesktopAppCacheDescriptor(displayName: "AnythingLLM", appSupportFolder: "AnythingLLM", bundleIDs: ["com.anythingllm"]),
        DesktopAppCacheDescriptor(displayName: "Jan", appSupportFolder: "Jan", bundleIDs: ["jan.ai.app"]),
        DesktopAppCacheDescriptor(displayName: "ego lite", appSupportFolder: "ego lite", bundleIDs: ["com.citrolabs.ego.lite"]),
        // Common developer collaboration & knowledge apps
        DesktopAppCacheDescriptor(displayName: "QQ", appSupportFolder: "QQ", bundleIDs: ["com.tencent.qq"]),
        DesktopAppCacheDescriptor(displayName: "Feishu", appSupportFolder: "LarkShell", bundleIDs: ["com.electron.lark", "com.bytedance.lark", "com.electron.lark.iron"]),
        DesktopAppCacheDescriptor(displayName: "Feishu", appSupportFolder: "Feishu", bundleIDs: ["com.electron.lark", "com.bytedance.lark", "com.electron.lark.iron"]),
        DesktopAppCacheDescriptor(displayName: "Slack", appSupportFolder: "Slack", bundleIDs: ["com.tinyspeck.slackmacgap"]),
        DesktopAppCacheDescriptor(displayName: "Discord", appSupportFolder: "Discord", bundleIDs: ["com.hnc.discord"]),
        DesktopAppCacheDescriptor(displayName: "Notion", appSupportFolder: "Notion", bundleIDs: ["notion.id"]),
        DesktopAppCacheDescriptor(displayName: "Obsidian", appSupportFolder: "Obsidian", bundleIDs: ["md.obsidian"]),
    ]

    /// Preserved for compatibility: known Application Support folder names.
    public static var knownElectronAppNames: [String] {
        desktopAppCacheDescriptors.map(\.appSupportFolder)
    }

    /// Preserved for compatibility: Chromium browser cache roots under `~/Library/Caches/`.
    public static var chromiumBrowserCacheRoots: [String] {
        browserCacheDescriptors.filter { $0.displayName != "Firefox" }.map(\.relativeCacheRoot)
    }

    /// Stateless Chromium/Electron cache leaf subpaths ONLY (never touches logins/cookies/storage).
    public static let safeChromiumCacheSubpaths: [String] = [
        "Cache/Cache_Data",
        "Cache",
        "Code Cache",
        "GPUCache",
        "GraphiteDawnCache",
        "DawnCache",
        "DawnGraphiteCache",
        "DawnWebGPUCache",
        "GrShaderCache",
        "ShaderCache",
        "CachedData",
        "compile-cache",
    ]

    /// Stateless cache leaves allowed inside Electron/Chromium `Partitions/<id>/`.
    private static let safePartitionCacheSubpaths: [String] = [
        "Cache/Cache_Data",
        "Cache",
        "Code Cache",
        "GPUCache",
        "GraphiteDawnCache",
        "DawnCache",
        "DawnGraphiteCache",
    ]

    /// Pure downloaded package/installer archives (file-level cleanup after 60s write grace; skips `Homebrew/api`).
    public static let regenerableDownloadCacheRelativePaths: [String] = [
        "Library/Caches/Homebrew",
        "Library/Caches/com.apple.dt.Xcode/Downloads",
    ]

    /// Independent file-level incremental build & package caches (only individual files >= 7d old are reclaimed).
    public static let fileLevelBuildCacheRelativePaths: [String] = [
        "Library/Caches/pip",
        "Library/Caches/go-build",
        "Library/Caches/pnpm",
        ".npm/_cacache",
        "Library/Caches/typescript",
    ]

    /// Atomic directory-unit build caches (each direct child folder is only removed when its ENTIRE subtree is stale).
    public static let atomicUnitBuildCacheRelativePaths: [String] = [
        "Library/Caches/org.swift.swiftpm/repositories",
        "Library/Caches/CocoaPods/Pods",
        "Library/Caches/node-gyp",
    ]

    /// Preserved for compatibility: combined developer cache paths.
    public static var regenerableBuildCacheRelativePaths: [String] {
        fileLevelBuildCacheRelativePaths
            + ["Library/Caches/uv", "Library/Caches/Yarn"]
            + atomicUnitBuildCacheRelativePaths
    }

    public static var regenerableDevCacheRelativePaths: [String] {
        regenerableDownloadCacheRelativePaths + regenerableBuildCacheRelativePaths
    }

    // MARK: 0. AI Desktop App Updater Residuals & BundleMigration Backups (48h+ Grace)

    /// Reclaims stale `electron-updater` (`*-updater/{pending,update.zip}`), Squirrel (`*.ShipIt/update.*`),
    /// known AI updater caches (`com.google.antigravity`), `*.BundleMigration/backups`, and `Library/Caches/electron`.
    /// Enforces >= 48h age grace (72h for migration backups, 7d for electron zips) so freshly downloaded updates waiting
    /// for next restart are NEVER removed.
    public static func planAIUpdaterResidualsCleanup(
        homeDirectory: URL,
        now: Date = .now,
        runningBundleIDs: Set<String> = [],
        minUpdaterAgeHours: Int = 48,
        isCancelled: (() -> Bool)? = nil,
        onScanProgress: ((Double) -> Void)? = nil
    ) -> Plan {
        let cachesRoot = homeDirectory.appendingPathComponent("Library/Caches", isDirectory: true)
        guard let canonicalCaches = verifiedCanonicalDirectory(cachesRoot),
              let entries = try? FileManager.default.contentsOfDirectory(
                  at: canonicalCaches,
                  includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                  options: [.skipsSubdirectoryDescendants]
              ) else {
            return .empty
        }

        let runningLower = Set(runningBundleIDs.map { $0.lowercased() })
        let updaterAge = max(updaterResidualMinAgeSeconds, Double(max(1, minUpdaterAgeHours)) * 3_600.0)
        let updaterCutoff = now.addingTimeInterval(-updaterAge)
        let migrationCutoff = now.addingTimeInterval(-migrationBackupMinAgeSeconds)
        let electronCutoff = now.addingTimeInterval(-7.0 * 86_400.0)

        var targets: [Target] = []
        var seenLeafs: Set<String> = []
        let knownDirectUpdaterDirs: [String: Set<String>] = [
            "com.google.antigravity": ["com.google.antigravity"],
            "com.citrolabs.egoupdater": ["com.citrolabs.ego.lite"],
        ]

        let totalEntries = max(1, entries.count)
        for (idx, entry) in entries.enumerated() {
            if isCancelled?() == true { return .empty }
            defer { onScanProgress?(Double(idx + 1) / Double(totalEntries)) }

            guard let vals = try? entry.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                  vals.isSymbolicLink != true,
                  vals.isDirectory == true else {
                continue
            }

            let name = entry.lastPathComponent
            let lower = name.lowercased()

            // (a) Generic `*-updater` folders (electron-updater: `pending/` + `update.zip` double copies!)
            if lower.hasSuffix("-updater") {
                let inferredBundleID = String(lower.dropLast("-updater".count))
                if runningLower.contains(inferredBundleID) {
                    continue
                }
                appendElectronUpdaterResiduals(
                    in: entry,
                    cutoff: updaterCutoff,
                    seenLeafs: &seenLeafs,
                    into: &targets,
                    isCancelled: isCancelled
                )
                continue
            }

            // (b) Known direct bundle cache folders that store `pending/` + `update.zip` directly
            if let owningBundleIDs = knownDirectUpdaterDirs[lower] {
                if !owningBundleIDs.isDisjoint(with: runningLower) {
                    continue
                }
                appendElectronUpdaterResiduals(
                    in: entry,
                    cutoff: updaterCutoff,
                    seenLeafs: &seenLeafs,
                    into: &targets,
                    isCancelled: isCancelled
                )
                continue
            }

            // (c) Squirrel `*.ShipIt` unpacked update staging folders (`update.*`)
            if lower.hasSuffix(".shipit") {
                let inferredBundleID = String(lower.dropLast(".shipit".count))
                if runningLower.contains(inferredBundleID) {
                    continue
                }
                appendShipItResiduals(
                    in: entry,
                    cutoff: updaterCutoff,
                    into: &targets,
                    isCancelled: isCancelled
                )
                continue
            }

            // (d) `*.BundleMigration/backups` (e.g. WorkBuddy 1.0 GB leftover migration backup)
            if lower.hasSuffix(".bundlemigration") {
                let inferredBundleID = String(lower.dropLast(".bundlemigration".count))
                if runningLower.contains(inferredBundleID) {
                    continue
                }
                let backupsDir = entry.appendingPathComponent("backups", isDirectory: true)
                appendStaleAtomicDirectories(
                    in: backupsDir,
                    cutoff: migrationCutoff,
                    priorityProbeSubpaths: [],
                    into: &targets,
                    isCancelled: isCancelled
                )
                // Also sweep loose stale files directly in backups/
                appendStaleDirectRegularFiles(
                    in: backupsDir,
                    cutoff: migrationCutoff,
                    allowedExtensions: nil,
                    into: &targets,
                    isCancelled: isCancelled
                )
                continue
            }

            // (e) `~/Library/Caches/electron/` stale framework download zips (>= 7d)
            if lower == "electron" {
                appendStaleFilesRecursively(
                    in: entry,
                    cutoff: electronCutoff,
                    skipSubdirectoryNames: [],
                    seenLeafs: &seenLeafs,
                    into: &targets,
                    isCancelled: isCancelled
                )
            }
        }

        return Plan(targets: targets)
    }

    // MARK: 1. Browser & Desktop App Stateless Cache Planner (Skips Running Apps + Partitions + File-Level Grace)

    public static func planBrowserAndElectronCacheCleanup(
        homeDirectory: URL,
        now: Date = .now,
        runningBundleIDs: Set<String> = [],
        isCancelled: (() -> Bool)? = nil,
        onScanProgress: ((Double) -> Void)? = nil
    ) -> Plan {
        var targets: [Target] = []
        var seenCanonicalLeafs: Set<String> = []
        var skippedAppNames: [String] = []
        var skippedNameSet: Set<String> = []
        let runningLower = Set(runningBundleIDs.map { $0.lowercased() })
        let minGraceCutoff = now.addingTimeInterval(-activeWriteGraceSeconds)

        let totalWorkUnits = max(1, browserCacheDescriptors.count + desktopAppCacheDescriptors.count)
        var completedUnits = 0

        func emitScanProgress() {
            completedUnits += 1
            onScanProgress?(Double(completedUnits) / Double(totalWorkUnits))
        }

        func recordSkipped(_ name: String) {
            if skippedNameSet.insert(name).inserted {
                skippedAppNames.append(name)
            }
        }

        // (a) Chromium-family browsers, AI browsers & Firefox under ~/Library/Caches/
        for browser in browserCacheDescriptors {
            if isCancelled?() == true { return .empty }
            defer { emitScanProgress() }

            let rootURL = homeDirectory.appendingPathComponent(browser.relativeCacheRoot, isDirectory: true)
            guard let canonicalRoot = verifiedCanonicalDirectory(rootURL) else { continue }

            if !browser.bundleIDs.isDisjoint(with: runningLower) {
                recordSkipped(browser.displayName)
                continue
            }

            guard let profiles = try? FileManager.default.contentsOfDirectory(
                at: canonicalRoot,
                includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                options: [.skipsSubdirectoryDescendants]
            ) else {
                continue
            }

            for profile in profiles {
                if isCancelled?() == true { return .empty }
                guard let vals = try? profile.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                      vals.isSymbolicLink != true,
                      vals.isDirectory == true else {
                    continue
                }
                for sub in browser.profileSubpaths {
                    if sub == "Partitions" {
                        appendPartitionCaches(
                            partitionsRoot: profile.appendingPathComponent("Partitions", isDirectory: true),
                            cutoff: minGraceCutoff,
                            seenLeafs: &seenCanonicalLeafs,
                            into: &targets,
                            isCancelled: isCancelled
                        )
                        continue
                    }
                    if sub == "Cache" {
                        let nested = profile.appendingPathComponent("Cache/Cache_Data", isDirectory: true)
                        if verifiedCanonicalDirectory(nested) != nil {
                            continue
                        }
                    }
                    let leaf = profile.appendingPathComponent(sub, isDirectory: true)
                    appendStaleFilesRecursively(
                        in: leaf,
                        cutoff: minGraceCutoff,
                        skipSubdirectoryNames: [],
                        seenLeafs: &seenCanonicalLeafs,
                        into: &targets,
                        isCancelled: isCancelled
                    )
                }
            }
        }

        // (b) Known Electron/AI desktop apps under ~/Library/Application Support/<App>/
        let appSupport = homeDirectory.appendingPathComponent("Library/Application Support", isDirectory: true)
        for app in desktopAppCacheDescriptors {
            if isCancelled?() == true { return .empty }
            defer { emitScanProgress() }

            let appDir = appSupport.appendingPathComponent(app.appSupportFolder, isDirectory: true)
            guard verifiedCanonicalDirectory(appDir) != nil else { continue }

            if !app.bundleIDs.isDisjoint(with: runningLower) {
                recordSkipped(app.displayName)
                continue
            }

            for sub in safeChromiumCacheSubpaths {
                if isCancelled?() == true { return .empty }
                if sub == "Cache" {
                    let nested = appDir.appendingPathComponent("Cache/Cache_Data", isDirectory: true)
                    if verifiedCanonicalDirectory(nested) != nil {
                        continue
                    }
                }
                let leaf = appDir.appendingPathComponent(sub, isDirectory: true)
                appendStaleFilesRecursively(
                    in: leaf,
                    cutoff: minGraceCutoff,
                    skipSubdirectoryNames: [],
                    seenLeafs: &seenCanonicalLeafs,
                    into: &targets,
                    isCancelled: isCancelled
                )
            }

            // Safely sweep stateless cache leaves inside Electron `Partitions/*/` without touching storage/cookies
            appendPartitionCaches(
                partitionsRoot: appDir.appendingPathComponent("Partitions", isDirectory: true),
                cutoff: minGraceCutoff,
                seenLeafs: &seenCanonicalLeafs,
                into: &targets,
                isCancelled: isCancelled
            )
        }

        return Plan(targets: targets, skippedRunningAppNames: skippedAppNames)
    }

    // MARK: 2. Developer Tool & Build Cache Planner (File-Level Age + Atomic Subtree Freshness)

    public static func planDeveloperToolCacheCleanup(
        homeDirectory: URL,
        now: Date = .now,
        derivedDataMinAgeDays: Int = 14,
        buildCacheMinAgeDays: Int = 7,
        isCancelled: (() -> Bool)? = nil,
        onScanProgress: ((Double) -> Void)? = nil
    ) -> Plan {
        var targets: [Target] = []
        var seenCanonicalLeafs: Set<String> = []
        let minGraceCutoff = now.addingTimeInterval(-activeWriteGraceSeconds)
        let buildCacheCutoff = now.addingTimeInterval(-Double(max(1, buildCacheMinAgeDays)) * 86_400.0)
        let derivedDataCutoff = now.addingTimeInterval(-Double(max(1, derivedDataMinAgeDays)) * 86_400.0)
        let atomicUnitCutoff = now.addingTimeInterval(-Double(max(1, max(buildCacheMinAgeDays, 14))) * 86_400.0)

        let totalWorkUnits = max(
            1,
            regenerableDownloadCacheRelativePaths.count
                + fileLevelBuildCacheRelativePaths.count
                + 2 // uv + Yarn
                + atomicUnitBuildCacheRelativePaths.count
                + 1 // DerivedData
        )
        var completedUnits = 0

        func emitScanProgress() {
            completedUnits += 1
            onScanProgress?(Double(completedUnits) / Double(totalWorkUnits))
        }

        // (a) Pure downloaded archives (60s write grace; preserve Homebrew/api metadata so brew stays warm)
        for relPath in regenerableDownloadCacheRelativePaths {
            if isCancelled?() == true { return .empty }
            defer { emitScanProgress() }
            let leaf = homeDirectory.appendingPathComponent(relPath, isDirectory: true)
            let skipDirs: Set<String> = relPath == "Library/Caches/Homebrew" ? ["api"] : []
            appendStaleFilesRecursively(
                in: leaf,
                cutoff: minGraceCutoff,
                skipSubdirectoryNames: skipDirs,
                seenLeafs: &seenCanonicalLeafs,
                into: &targets,
                isCancelled: isCancelled
            )
        }

        // (b) Independent file-level caches (pip, go-build, pnpm, .npm/_cacache, typescript)
        for relPath in fileLevelBuildCacheRelativePaths {
            if isCancelled?() == true { return .empty }
            defer { emitScanProgress() }
            let leaf = homeDirectory.appendingPathComponent(relPath, isDirectory: true)
            appendStaleFilesRecursively(
                in: leaf,
                cutoff: buildCacheCutoff,
                skipSubdirectoryNames: [],
                seenLeafs: &seenCanonicalLeafs,
                into: &targets,
                isCancelled: isCancelled
            )
        }

        // (c) uv cache: unpacked package buckets (`archive-v*`, `sdists-v*`, `git-v*`) use atomic unit check,
        //     while `wheels-v*` / `simple-v*` / direct files use file-level age check.
        if isCancelled?() == true { return .empty }
        planUvCache(
            uvRoot: homeDirectory.appendingPathComponent("Library/Caches/uv", isDirectory: true),
            cutoff: buildCacheCutoff,
            seenLeafs: &seenCanonicalLeafs,
            into: &targets,
            isCancelled: isCancelled
        )
        emitScanProgress()

        // (d) Yarn cache: version buckets (`v6/npm-*`, `v4/npm-*`) are atomic package units; loose files use file-level cutoff.
        if isCancelled?() == true { return .empty }
        planYarnCache(
            yarnRoot: homeDirectory.appendingPathComponent("Library/Caches/Yarn", isDirectory: true),
            cutoff: buildCacheCutoff,
            seenLeafs: &seenCanonicalLeafs,
            into: &targets,
            isCancelled: isCancelled
        )
        emitScanProgress()

        // (e) Atomic directory-unit caches (SwiftPM git repos, CocoaPods, node-gyp)
        for relPath in atomicUnitBuildCacheRelativePaths {
            if isCancelled?() == true { return .empty }
            defer { emitScanProgress() }
            let base = homeDirectory.appendingPathComponent(relPath, isDirectory: true)
            appendStaleAtomicDirectories(
                in: base,
                cutoff: atomicUnitCutoff,
                priorityProbeSubpaths: [],
                into: &targets,
                isCancelled: isCancelled
            )
        }

        // (f) Stale Xcode DerivedData project folders: ONLY remove when ENTIRE project subtree is >= 14d untouched
        if isCancelled?() == true { return .empty }
        let derivedData = homeDirectory.appendingPathComponent("Library/Developer/Xcode/DerivedData", isDirectory: true)
        appendStaleAtomicDirectories(
            in: derivedData,
            cutoff: derivedDataCutoff,
            priorityProbeSubpaths: ["Logs/Build", "Build/Intermediates.noindex", "Build", "info.plist"],
            into: &targets,
            isCancelled: isCancelled
        )
        emitScanProgress()

        return Plan(targets: targets)
    }

    // MARK: 3. AI Agent Temps, Multi-Version Tool Deduplication & Model Download Partials
    // Strictly protects runtimes (`codex-runtimes`, `preinstalled-tools`, `opencode/bin`, `computer-use`),
    // live SQLite databases, completed model weights, skills, auth, and current versions.

    public static func planAIToolArtifactsCleanup(
        homeDirectory: URL,
        now: Date = .now,
        runningBundleIDs: Set<String> = [],
        minAgeHours: Int = 24,
        staleDays: Int = 7,
        isCancelled: (() -> Bool)? = nil,
        onScanProgress: ((Double) -> Void)? = nil
    ) -> Plan {
        var targets: [Target] = []
        var seenLeafs: Set<String> = []
        let runningLower = Set(runningBundleIDs.map { $0.lowercased() })
        let partialCutoff = now.addingTimeInterval(-max(aiPartialMinAgeSeconds, Double(max(1, minAgeHours)) * 3_600.0))
        let staleCutoff = now.addingTimeInterval(-Double(max(1, staleDays)) * 86_400.0)

        let totalUnits = 11
        var doneUnits = 0
        func tick() {
            doneUnits += 1
            onScanProgress?(Double(doneUnits) / Double(totalUnits))
        }

        // (a) Model download incomplete partials (>= 24h; NEVER touches completed model weights)
        let partialRoots: [(url: URL, predicate: (String) -> Bool)] = [
            (
                homeDirectory.appendingPathComponent(".cache/huggingface/hub", isDirectory: true),
                { name in name.lowercased().hasSuffix(".incomplete") }
            ),
            (
                homeDirectory.appendingPathComponent(".ollama/models/blobs", isDirectory: true),
                { name in name.lowercased().contains("-partial") }
            ),
            (
                homeDirectory.appendingPathComponent(".cache/modelscope/hub", isDirectory: true),
                { name in
                    let lower = name.lowercased()
                    return lower.hasSuffix(".incomplete") || lower.hasSuffix(".tmp")
                }
            ),
        ]
        for item in partialRoots {
            if isCancelled?() == true { return .empty }
            appendMatchingStaleFilesRecursively(
                in: item.url,
                cutoff: partialCutoff,
                maxDepth: 5,
                namePredicate: item.predicate,
                into: &targets,
                isCancelled: isCancelled
            )
            tick()
        }

        // (b) Codex temp & regenerable plugin catalog cache (skip if Codex is running; never touch sessions/sqlite/skills)
        if isCancelled?() == true { return .empty }
        let codexBundleIDs: Set<String> = ["com.openai.codex", "com.openai.codex.desktop"]
        if codexBundleIDs.isDisjoint(with: runningLower) {
            appendStaleFilesRecursively(
                in: homeDirectory.appendingPathComponent(".codex/.tmp", isDirectory: true),
                cutoff: partialCutoff,
                skipSubdirectoryNames: [],
                seenLeafs: &seenLeafs,
                into: &targets,
                isCancelled: isCancelled
            )
            appendStaleFilesRecursively(
                in: homeDirectory.appendingPathComponent(".codex/cache", isDirectory: true),
                cutoff: staleCutoff,
                skipSubdirectoryNames: [],
                seenLeafs: &seenLeafs,
                into: &targets,
                isCancelled: isCancelled
            )
        }
        tick()

        // (c) MiniMax plugin caches (skip if MiniMax running; never touch sessions/sqlite/workspaces)
        if isCancelled?() == true { return .empty }
        let minimaxBundleIDs: Set<String> = ["com.minimax.agent.cn.inside", "com.minimax.agent"]
        if minimaxBundleIDs.isDisjoint(with: runningLower) {
            for rel in [".minimax/v2/plugin-cache", ".minimax/v2/plugin-hook-cache", ".minimax/cache"] {
                appendStaleFilesRecursively(
                    in: homeDirectory.appendingPathComponent(rel, isDirectory: true),
                    cutoff: staleCutoff,
                    skipSubdirectoryNames: [],
                    seenLeafs: &seenLeafs,
                    into: &targets,
                    isCancelled: isCancelled
                )
            }
        }
        tick()

        // (d) ZCode CLI logs & image-cache (never touch preinstalled-tools, cli/plugins, cli/db, patcher-backups, or computer-use)
        if isCancelled?() == true { return .empty }
        appendMatchingStaleFilesRecursively(
            in: homeDirectory.appendingPathComponent(".zcode/cli/log", isDirectory: true),
            cutoff: staleCutoff,
            maxDepth: 2,
            namePredicate: isAllowedGeneralLogFileName,
            into: &targets,
            isCancelled: isCancelled
        )
        if !runningLower.contains("dev.zcode.app") {
            appendStaleFilesRecursively(
                in: homeDirectory.appendingPathComponent(".zcode/cli/image-cache", isDirectory: true),
                cutoff: staleCutoff,
                skipSubdirectoryNames: [],
                seenLeafs: &seenLeafs,
                into: &targets,
                isCancelled: isCancelled
            )
        }
        tick()

        // (e) Claude Code debug logs & shell snapshots (>= 7d; never touch projects/settings/skills)
        if isCancelled?() == true { return .empty }
        for rel in [".claude/debug", ".claude/shell-snapshots"] {
            appendStaleFilesRecursively(
                in: homeDirectory.appendingPathComponent(rel, isDirectory: true),
                cutoff: staleCutoff,
                skipSubdirectoryNames: [],
                seenLeafs: &seenLeafs,
                into: &targets,
                isCancelled: isCancelled
            )
        }
        tick()

        // (f) MCP & one-shot CLI `~/.npm/_npx` atomic package caches (>= 7d full-subtree stale)
        if isCancelled?() == true { return .empty }
        appendStaleAtomicDirectories(
            in: homeDirectory.appendingPathComponent(".npm/_npx", isDirectory: true),
            cutoff: staleCutoff,
            priorityProbeSubpaths: [],
            into: &targets,
            isCancelled: isCancelled
        )
        tick()

        // (g) Playwright old headless browsers: ALWAYS keep newest revision per browser family
        if isCancelled?() == true { return .empty }
        planPlaywrightOldVersions(
            root: homeDirectory.appendingPathComponent("Library/Caches/ms-playwright", isDirectory: true),
            cutoff: staleCutoff,
            into: &targets,
            isCancelled: isCancelled
        )
        tick()

        // (h) Puppeteer old headless browsers: ALWAYS keep newest revision per browser folder
        if isCancelled?() == true { return .empty }
        planPuppeteerOldVersions(
            root: homeDirectory.appendingPathComponent(".cache/puppeteer", isDirectory: true),
            cutoff: staleCutoff,
            into: &targets,
            isCancelled: isCancelled
        )
        tick()

        // (i) Claude Code old version binaries: ALWAYS keep newest version & active symlink target
        if isCancelled?() == true { return .empty }
        planClaudeOldVersionBinaries(
            homeDirectory: homeDirectory,
            cutoff: staleCutoff,
            into: &targets,
            isCancelled: isCancelled
        )
        tick()

        return Plan(targets: targets)
    }

    // MARK: 4. Stale Saved States, Diagnostic Reports & General User Logs

    public static func planSavedStateCleanup(
        baseDirectory: URL,
        now: Date = .now,
        minAgeDays: Int = 14,
        runningBundleIDs: Set<String>,
        isCancelled: (() -> Bool)? = nil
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
            if isCancelled?() == true { return .empty }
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

            // Verify every file inside `.savedState` is also older than cutoff (single pass with size).
            guard let allocatedBytes = inspectAtomicDirectoryIfFullyStale(
                canonicalEntry,
                allowedBase: canonicalBase,
                cutoff: cutoff,
                priorityProbeSubpaths: ["windows.plist", "data.data"],
                isCancelled: isCancelled
            ) else {
                continue
            }

            targets.append(Target(url: canonicalEntry, baseDirectory: canonicalBase, bytes: allocatedBytes))
        }

        return Plan(targets: targets.sorted { $0.url.lastPathComponent < $1.url.lastPathComponent })
    }

    public static func planDiagnosticReportsCleanup(
        baseDirectory: URL,
        now: Date = .now,
        minAgeDays: Int = 7,
        isCancelled: (() -> Bool)? = nil
    ) -> Plan {
        guard let canonicalBase = verifiedCanonicalDirectory(baseDirectory) else {
            return .empty
        }
        let cutoff = now.addingTimeInterval(-Double(max(1, minAgeDays)) * 86_400.0)

        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: canonicalBase,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey, .fileSizeKey, .totalFileAllocatedSizeKey, .fileAllocatedSizeKey, .linkCountKey],
            options: [.skipsSubdirectoryDescendants]
        ) else {
            return .empty
        }

        var targets: [Target] = []
        for entry in entries {
            if isCancelled?() == true { return .empty }
            let ext = entry.pathExtension.lowercased()
            guard allowedDiagnosticExtensions.contains(ext) else { continue }

            guard let values = try? entry.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey, .fileSizeKey, .totalFileAllocatedSizeKey, .fileAllocatedSizeKey, .linkCountKey]),
                  values.isSymbolicLink != true,
                  values.isRegularFile == true,
                  let modified = values.contentModificationDate,
                  modified < cutoff else {
                continue
            }

            let canonicalEntry = entry.resolvingSymlinksInPath().standardizedFileURL
            guard isStrictlyInside(canonicalEntry, base: canonicalBase) else { continue }

            let bytes = reclaimableRegularFileBytes(values: values)
            targets.append(Target(url: canonicalEntry, baseDirectory: canonicalBase, bytes: bytes))
        }

        return Plan(targets: targets.sorted { $0.url.lastPathComponent < $1.url.lastPathComponent })
    }

    public static func planGeneralUserLogsCleanup(
        logsDirectory: URL,
        now: Date = .now,
        minAgeDays: Int = 7,
        isCancelled: (() -> Bool)? = nil
    ) -> Plan {
        guard let canonicalBase = verifiedCanonicalDirectory(logsDirectory) else {
            return .empty
        }
        let cutoff = now.addingTimeInterval(-Double(max(1, minAgeDays)) * 86_400.0)
        var targets: [Target] = []

        func scanDirectory(_ dir: URL, depth: Int) {
            if isCancelled?() == true { return }
            guard let entries = try? FileManager.default.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey, .fileSizeKey, .totalFileAllocatedSizeKey, .fileAllocatedSizeKey, .linkCountKey],
                options: [.skipsSubdirectoryDescendants]
            ) else {
                return
            }

            for entry in entries {
                if isCancelled?() == true { return }
                let name = entry.lastPathComponent
                if depth == 0 && name == "DiagnosticReports" { continue }

                guard let vals = try? entry.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey, .fileSizeKey, .totalFileAllocatedSizeKey, .fileAllocatedSizeKey, .linkCountKey]),
                      vals.isSymbolicLink != true else {
                    continue
                }

                if vals.isRegularFile == true {
                    if isAllowedGeneralLogFileName(name),
                       let modified = vals.contentModificationDate,
                       modified < cutoff {
                        let canonicalFile = entry.resolvingSymlinksInPath().standardizedFileURL
                        if isStrictlyInside(canonicalFile, base: canonicalBase) {
                            targets.append(Target(
                                url: canonicalFile,
                                baseDirectory: canonicalBase,
                                bytes: reclaimableRegularFileBytes(values: vals)
                            ))
                        }
                    }
                } else if vals.isDirectory == true, depth < 2 {
                    let canonicalSub = entry.resolvingSymlinksInPath().standardizedFileURL
                    if isStrictlyInside(canonicalSub, base: canonicalBase) {
                        scanDirectory(canonicalSub, depth: depth + 1)
                    }
                }
            }
        }

        scanDirectory(canonicalBase, depth: 0)
        return Plan(targets: targets)
    }

    public static func isAllowedGeneralLogFileName(_ name: String) -> Bool {
        let lower = name.lowercased()
        let ext = (lower as NSString).pathExtension
        if allowedGeneralLogExtensions.contains(ext) {
            return true
        }
        // Match rotated log files like `app.log.1`, `app.log.2026-01-01`, `server.log.bak`
        if let range = lower.range(of: ".log.") {
            let suffix = lower[range.upperBound...]
            if !suffix.isEmpty, suffix.allSatisfy({ $0.isNumber || $0 == "-" || $0 == "_" || $0 == "." }) {
                return true
            }
        }
        return false
    }

    /// Executes a planned sweep with final containment + non-symlink re-checks, cooperative cancellation,
    /// empty-subdirectory pruning, and live throttled progress ticks.
    public static func execute(
        plan: Plan,
        dryRun: Bool = false,
        isCancelled: (() -> Bool)? = nil,
        onProgress: ((_ removedSoFar: Int, _ reclaimedSoFar: UInt64, _ fraction: Double) -> Void)? = nil
    ) -> (removedCount: Int, reclaimedBytes: UInt64) {
        guard !plan.targets.isEmpty else { return (0, 0) }
        var removed = 0
        var reclaimed: UInt64 = 0
        let total = plan.targets.count
        var lastEmit = Date.distantPast
        let fm = FileManager.default
        var candidateEmptyParents: [(parent: URL, root: URL)] = []

        for (idx, target) in plan.targets.enumerated() {
            if isCancelled?() == true { break }

            guard let canonicalBase = verifiedCanonicalDirectory(target.baseDirectory),
                  let vals = try? target.url.resourceValues(forKeys: [.isSymbolicLinkKey]),
                  vals.isSymbolicLink != true else {
                continue
            }
            let canonicalTarget = target.url.resolvingSymlinksInPath().standardizedFileURL
            guard isStrictlyInside(canonicalTarget, base: canonicalBase) else { continue }

            if dryRun {
                removed += 1
                reclaimed &+= target.bytes
            } else {
                do {
                    try fm.removeItem(at: canonicalTarget)
                    removed += 1
                    reclaimed &+= target.bytes
                    if let pruneRoot = target.pruneEmptyParentsUnder {
                        candidateEmptyParents.append((canonicalTarget.deletingLastPathComponent(), pruneRoot))
                    }
                } catch {
                    continue
                }
            }

            if let onProgress {
                let now = Date.now
                if idx == total - 1 || now.timeIntervalSince(lastEmit) >= 0.11 {
                    lastEmit = now
                    onProgress(removed, reclaimed, Double(idx + 1) / Double(total))
                }
            }
        }

        if !dryRun && !candidateEmptyParents.isEmpty && isCancelled?() != true {
            pruneEmptyDirectories(candidates: candidateEmptyParents, isCancelled: isCancelled)
        }

        return (removed, reclaimed)
    }

    public static func execute(
        plan: Plan,
        allowedBaseDirectory: URL,
        dryRun: Bool = false,
        isCancelled: (() -> Bool)? = nil,
        onProgress: ((_ removedSoFar: Int, _ reclaimedSoFar: UInt64, _ fraction: Double) -> Void)? = nil
    ) -> (removedCount: Int, reclaimedBytes: UInt64) {
        guard let canonicalAllowed = verifiedCanonicalDirectory(allowedBaseDirectory) else {
            return (0, 0)
        }
        let filtered = Plan(
            targets: plan.targets.filter {
                isStrictlyInside($0.url.resolvingSymlinksInPath().standardizedFileURL, base: canonicalAllowed)
            },
            skippedRunningAppNames: plan.skippedRunningAppNames
        )
        return execute(plan: filtered, dryRun: dryRun, isCancelled: isCancelled, onProgress: onProgress)
    }

    // MARK: Containment, Freshness & Disk Allocation Helpers

    internal static let fileSizeResourceKeys: Set<URLResourceKey> = [
        .isRegularFileKey,
        .isDirectoryKey,
        .isSymbolicLinkKey,
        .contentModificationDateKey,
        .fileSizeKey,
        .totalFileAllocatedSizeKey,
        .fileAllocatedSizeKey,
        .linkCountKey,
    ]

    /// Computes conservative, realistic disk space reclaimed by removing a single regular file.
    /// - Uses `totalFileAllocatedSize` (actual APFS/HFS+ blocks allocated) to avoid over-reporting sparse files.
    /// - Returns `0` when `linkCount > 1` (hardlinked files do not free disk blocks while other links remain).
    internal static func reclaimableRegularFileBytes(values: URLResourceValues) -> UInt64 {
        if let links = values.linkCount, links > 1 {
            return 0
        }
        if let allocated = values.totalFileAllocatedSize {
            return UInt64(max(0, allocated))
        }
        if let allocated = values.fileAllocatedSize {
            return UInt64(max(0, allocated))
        }
        return UInt64(max(0, values.fileSize ?? 0))
    }

    private static func appendElectronUpdaterResiduals(
        in updaterDir: URL,
        cutoff: Date,
        seenLeafs: inout Set<String>,
        into targets: inout [Target],
        isCancelled: (() -> Bool)?
    ) {
        guard let canonicalDir = verifiedCanonicalDirectory(updaterDir) else { return }

        // 1. `pending/` directory files older than cutoff
        let pendingDir = canonicalDir.appendingPathComponent("pending", isDirectory: true)
        appendStaleFilesRecursively(
            in: pendingDir,
            cutoff: cutoff,
            skipSubdirectoryNames: [],
            seenLeafs: &seenLeafs,
            into: &targets,
            isCancelled: isCancelled
        )

        // 2. Top-level duplicate update archives (`update.zip`, `*.dmg`, `*.blockmap`, etc.) older than cutoff
        appendStaleDirectRegularFiles(
            in: canonicalDir,
            cutoff: cutoff,
            allowedExtensions: updaterArchiveExtensions,
            into: &targets,
            isCancelled: isCancelled
        )
    }

    private static func appendShipItResiduals(
        in shipItDir: URL,
        cutoff: Date,
        into targets: inout [Target],
        isCancelled: (() -> Bool)?
    ) {
        guard let canonicalDir = verifiedCanonicalDirectory(shipItDir),
              let children = try? FileManager.default.contentsOfDirectory(
                  at: canonicalDir,
                  includingPropertiesForKeys: Array(fileSizeResourceKeys),
                  options: [.skipsSubdirectoryDescendants]
              ) else {
            return
        }

        for child in children {
            if isCancelled?() == true { return }
            let lower = child.lastPathComponent.lowercased()
            guard lower.hasPrefix("update.") || updaterArchiveExtensions.contains(child.pathExtension.lowercased()) else {
                continue
            }
            guard let vals = try? child.resourceValues(forKeys: fileSizeResourceKeys),
                  vals.isSymbolicLink != true else {
                continue
            }
            let canonicalChild = child.resolvingSymlinksInPath().standardizedFileURL
            guard isStrictlyInside(canonicalChild, base: canonicalDir) else { continue }

            if vals.isRegularFile == true {
                if let modified = vals.contentModificationDate, modified < cutoff {
                    targets.append(Target(
                        url: canonicalChild,
                        baseDirectory: canonicalDir,
                        bytes: reclaimableRegularFileBytes(values: vals)
                    ))
                }
            } else if vals.isDirectory == true {
                if let modified = vals.contentModificationDate, modified >= cutoff {
                    continue
                }
                if let bytes = inspectAtomicDirectoryIfFullyStale(
                    canonicalChild,
                    allowedBase: canonicalDir,
                    cutoff: cutoff,
                    priorityProbeSubpaths: [],
                    isCancelled: isCancelled
                ) {
                    targets.append(Target(url: canonicalChild, baseDirectory: canonicalDir, bytes: bytes))
                }
            }
        }
    }

    private static func appendStaleDirectRegularFiles(
        in directory: URL,
        cutoff: Date,
        allowedExtensions: Set<String>?,
        into targets: inout [Target],
        isCancelled: (() -> Bool)?
    ) {
        guard let canonicalDir = verifiedCanonicalDirectory(directory),
              let children = try? FileManager.default.contentsOfDirectory(
                  at: canonicalDir,
                  includingPropertiesForKeys: Array(fileSizeResourceKeys),
                  options: [.skipsSubdirectoryDescendants]
              ) else {
            return
        }

        for child in children {
            if isCancelled?() == true { return }
            if let allowedExtensions, !allowedExtensions.contains(child.pathExtension.lowercased()) {
                continue
            }
            guard let vals = try? child.resourceValues(forKeys: fileSizeResourceKeys),
                  vals.isSymbolicLink != true,
                  vals.isRegularFile == true,
                  let modified = vals.contentModificationDate,
                  modified < cutoff else {
                continue
            }
            let canonicalFile = child.resolvingSymlinksInPath().standardizedFileURL
            guard isStrictlyInside(canonicalFile, base: canonicalDir) else { continue }
            targets.append(Target(
                url: canonicalFile,
                baseDirectory: canonicalDir,
                bytes: reclaimableRegularFileBytes(values: vals)
            ))
        }
    }

    private static func appendPartitionCaches(
        partitionsRoot: URL,
        cutoff: Date,
        seenLeafs: inout Set<String>,
        into targets: inout [Target],
        isCancelled: (() -> Bool)?
    ) {
        guard let canonicalPartitions = verifiedCanonicalDirectory(partitionsRoot),
              let partitions = try? FileManager.default.contentsOfDirectory(
                  at: canonicalPartitions,
                  includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                  options: [.skipsSubdirectoryDescendants]
              ) else {
            return
        }

        for part in partitions {
            if isCancelled?() == true { return }
            guard let vals = try? part.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                  vals.isSymbolicLink != true,
                  vals.isDirectory == true else {
                continue
            }
            for sub in safePartitionCacheSubpaths {
                if isCancelled?() == true { return }
                if sub == "Cache" {
                    let nested = part.appendingPathComponent("Cache/Cache_Data", isDirectory: true)
                    if verifiedCanonicalDirectory(nested) != nil {
                        continue
                    }
                }
                let leaf = part.appendingPathComponent(sub, isDirectory: true)
                appendStaleFilesRecursively(
                    in: leaf,
                    cutoff: cutoff,
                    skipSubdirectoryNames: [],
                    seenLeafs: &seenLeafs,
                    into: &targets,
                    isCancelled: isCancelled
                )
            }
        }
    }

    private static func planPlaywrightOldVersions(
        root: URL,
        cutoff: Date,
        into targets: inout [Target],
        isCancelled: (() -> Bool)?
    ) {
        guard let canonicalRoot = verifiedCanonicalDirectory(root),
              let entries = try? FileManager.default.contentsOfDirectory(
                  at: canonicalRoot,
                  includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey],
                  options: [.skipsSubdirectoryDescendants]
              ) else {
            return
        }

        // Group `chromium-1148`, `chromium-1161` by family prefix before `-<digits>`.
        var byFamily: [String: [(url: URL, revision: Int, modified: Date)]] = [:]
        for entry in entries {
            if isCancelled?() == true { return }
            guard let vals = try? entry.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey]),
                  vals.isSymbolicLink != true,
                  vals.isDirectory == true else {
                continue
            }
            let name = entry.lastPathComponent
            guard let dashIdx = name.lastIndex(of: "-") else { continue }
            let family = String(name[..<dashIdx])
            let revStr = String(name[name.index(after: dashIdx)...])
            guard !family.isEmpty, let rev = Int(revStr) else { continue }
            byFamily[family, default: []].append((entry, rev, vals.contentModificationDate ?? .distantPast))
        }

        for (_, versions) in byFamily where versions.count >= 2 {
            let sorted = versions.sorted { lhs, rhs in
                if lhs.revision != rhs.revision { return lhs.revision > rhs.revision }
                return lhs.modified > rhs.modified
            }
            // Keep index 0 (newest revision); clean strictly older stale versions.
            for older in sorted.dropFirst() {
                if isCancelled?() == true { return }
                let canonicalUnit = older.url.resolvingSymlinksInPath().standardizedFileURL
                guard isStrictlyInside(canonicalUnit, base: canonicalRoot),
                      older.modified < cutoff,
                      let bytes = inspectAtomicDirectoryIfFullyStale(
                          canonicalUnit,
                          allowedBase: canonicalRoot,
                          cutoff: cutoff,
                          priorityProbeSubpaths: [],
                          isCancelled: isCancelled
                      ) else {
                    continue
                }
                targets.append(Target(url: canonicalUnit, baseDirectory: canonicalRoot, bytes: bytes))
            }
        }
    }

    private static func planPuppeteerOldVersions(
        root: URL,
        cutoff: Date,
        into targets: inout [Target],
        isCancelled: (() -> Bool)?
    ) {
        guard let canonicalRoot = verifiedCanonicalDirectory(root),
              let families = try? FileManager.default.contentsOfDirectory(
                  at: canonicalRoot,
                  includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                  options: [.skipsSubdirectoryDescendants]
              ) else {
            return
        }

        for familyDir in families {
            if isCancelled?() == true { return }
            guard let canonicalFamily = verifiedCanonicalDirectory(familyDir),
                  let versionDirs = try? FileManager.default.contentsOfDirectory(
                      at: canonicalFamily,
                      includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey],
                      options: [.skipsSubdirectoryDescendants]
                  ) else {
                continue
            }

            var candidates: [(url: URL, name: String, modified: Date)] = []
            for verDir in versionDirs {
                guard let vals = try? verDir.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey]),
                      vals.isSymbolicLink != true,
                      vals.isDirectory == true else {
                    continue
                }
                candidates.append((verDir, verDir.lastPathComponent, vals.contentModificationDate ?? .distantPast))
            }
            guard candidates.count >= 2 else { continue }
            let sorted = candidates.sorted { lhs, rhs in
                if lhs.modified != rhs.modified { return lhs.modified > rhs.modified }
                return lhs.name > rhs.name
            }
            for older in sorted.dropFirst() {
                if isCancelled?() == true { return }
                let canonicalUnit = older.url.resolvingSymlinksInPath().standardizedFileURL
                guard isStrictlyInside(canonicalUnit, base: canonicalFamily),
                      older.modified < cutoff,
                      let bytes = inspectAtomicDirectoryIfFullyStale(
                          canonicalUnit,
                          allowedBase: canonicalFamily,
                          cutoff: cutoff,
                          priorityProbeSubpaths: [],
                          isCancelled: isCancelled
                      ) else {
                    continue
                }
                targets.append(Target(url: canonicalUnit, baseDirectory: canonicalFamily, bytes: bytes))
            }
        }
    }

    private static func planClaudeOldVersionBinaries(
        homeDirectory: URL,
        cutoff: Date,
        into targets: inout [Target],
        isCancelled: (() -> Bool)?
    ) {
        let versionsDir = homeDirectory.appendingPathComponent(".local/share/claude/versions", isDirectory: true)
        guard let canonicalDir = verifiedCanonicalDirectory(versionsDir),
              let entries = try? FileManager.default.contentsOfDirectory(
                  at: canonicalDir,
                  includingPropertiesForKeys: Array(fileSizeResourceKeys),
                  options: [.skipsSubdirectoryDescendants]
              ) else {
            return
        }

        // Resolve `~/.local/bin/claude` symlink so the currently active version is ALWAYS preserved.
        let activeBin = homeDirectory.appendingPathComponent(".local/bin/claude")
        let activeResolvedPath = activeBin.resolvingSymlinksInPath().standardizedFileURL.path

        var versions: [(url: URL, name: String, modified: Date, bytes: UInt64)] = []
        for entry in entries {
            if isCancelled?() == true { return }
            guard let vals = try? entry.resourceValues(forKeys: fileSizeResourceKeys),
                  vals.isSymbolicLink != true,
                  vals.isRegularFile == true else {
                continue
            }
            let canonical = entry.resolvingSymlinksInPath().standardizedFileURL
            guard isStrictlyInside(canonical, base: canonicalDir) else { continue }
            versions.append((
                canonical,
                entry.lastPathComponent,
                vals.contentModificationDate ?? .distantPast,
                reclaimableRegularFileBytes(values: vals)
            ))
        }
        guard versions.count >= 2 else { return }

        let sorted = versions.sorted { lhs, rhs in
            let lhsNorm = EnvironmentUpdateAlgorithms.normalizeVersion(lhs.name)
            let rhsNorm = EnvironmentUpdateAlgorithms.normalizeVersion(rhs.name)
            if lhsNorm != rhsNorm {
                return EnvironmentUpdateAlgorithms.isUpdateAvailable(installed: rhsNorm, candidate: lhsNorm)
            }
            return lhs.modified > rhs.modified
        }

        for older in sorted.dropFirst() {
            if isCancelled?() == true { return }
            if older.url.path == activeResolvedPath { continue }
            guard older.modified < cutoff else { continue }
            targets.append(Target(url: older.url, baseDirectory: canonicalDir, bytes: older.bytes))
        }
    }

    /// Recursively collects regular files older than `cutoff` inside `leafDirectory` (never deletes `leafDirectory` itself).
    private static func appendStaleFilesRecursively(
        in leafDirectory: URL,
        cutoff: Date,
        skipSubdirectoryNames: Set<String>,
        seenLeafs: inout Set<String>,
        into targets: inout [Target],
        isCancelled: (() -> Bool)?
    ) {
        guard let canonicalLeaf = verifiedCanonicalDirectory(leafDirectory) else { return }
        guard seenLeafs.insert(canonicalLeaf.path).inserted else { return }

        guard let enumerator = FileManager.default.enumerator(
            at: canonicalLeaf,
            includingPropertiesForKeys: Array(fileSizeResourceKeys),
            options: []
        ) else {
            return
        }

        var scanned = 0
        for case let entry as URL in enumerator {
            if isCancelled?() == true { return }
            scanned += 1
            if scanned > maxScanEntriesPerRoot { break }

            guard let vals = try? entry.resourceValues(forKeys: fileSizeResourceKeys) else {
                continue
            }

            if vals.isSymbolicLink == true {
                enumerator.skipDescendants()
                continue
            }

            if vals.isDirectory == true {
                if !skipSubdirectoryNames.isEmpty, skipSubdirectoryNames.contains(entry.lastPathComponent) {
                    enumerator.skipDescendants()
                }
                continue
            }

            guard vals.isRegularFile == true else { continue }
            if let modified = vals.contentModificationDate, modified >= cutoff {
                continue
            }

            let canonicalFile = entry.resolvingSymlinksInPath().standardizedFileURL
            guard isStrictlyInside(canonicalFile, base: canonicalLeaf) else { continue }

            let bytes = reclaimableRegularFileBytes(values: vals)
            targets.append(Target(
                url: canonicalFile,
                baseDirectory: canonicalLeaf,
                bytes: bytes,
                pruneEmptyParentsUnder: canonicalLeaf
            ))
        }
    }

    private static func appendMatchingStaleFilesRecursively(
        in rootDirectory: URL,
        cutoff: Date,
        maxDepth: Int,
        namePredicate: (String) -> Bool,
        into targets: inout [Target],
        isCancelled: (() -> Bool)?
    ) {
        guard let canonicalRoot = verifiedCanonicalDirectory(rootDirectory) else { return }
        var scanned = 0

        func walk(_ dir: URL, depth: Int) {
            if isCancelled?() == true || scanned > maxScanEntriesPerRoot { return }
            guard let entries = try? FileManager.default.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: Array(fileSizeResourceKeys),
                options: [.skipsSubdirectoryDescendants]
            ) else {
                return
            }

            for entry in entries {
                if isCancelled?() == true || scanned > maxScanEntriesPerRoot { return }
                scanned += 1

                guard let vals = try? entry.resourceValues(forKeys: fileSizeResourceKeys),
                      vals.isSymbolicLink != true else {
                    continue
                }

                if vals.isRegularFile == true {
                    guard namePredicate(entry.lastPathComponent),
                          let modified = vals.contentModificationDate,
                          modified < cutoff else {
                        continue
                    }
                    let canonicalFile = entry.resolvingSymlinksInPath().standardizedFileURL
                    if isStrictlyInside(canonicalFile, base: canonicalRoot) {
                        targets.append(Target(
                            url: canonicalFile,
                            baseDirectory: canonicalRoot,
                            bytes: reclaimableRegularFileBytes(values: vals)
                        ))
                    }
                } else if vals.isDirectory == true, depth < maxDepth {
                    let canonicalSub = entry.resolvingSymlinksInPath().standardizedFileURL
                    if isStrictlyInside(canonicalSub, base: canonicalRoot) {
                        walk(canonicalSub, depth: depth + 1)
                    }
                }
            }
        }

        walk(canonicalRoot, depth: 0)
    }

    private static func planUvCache(
        uvRoot: URL,
        cutoff: Date,
        seenLeafs: inout Set<String>,
        into targets: inout [Target],
        isCancelled: (() -> Bool)?
    ) {
        guard let canonicalRoot = verifiedCanonicalDirectory(uvRoot),
              let children = try? FileManager.default.contentsOfDirectory(
                  at: canonicalRoot,
                  includingPropertiesForKeys: Array(fileSizeResourceKeys),
                  options: [.skipsSubdirectoryDescendants]
              ) else {
            return
        }

        for child in children {
            if isCancelled?() == true { return }
            guard let vals = try? child.resourceValues(forKeys: fileSizeResourceKeys),
                  vals.isSymbolicLink != true else {
                continue
            }

            if vals.isRegularFile == true {
                if let modified = vals.contentModificationDate, modified < cutoff {
                    let canonicalFile = child.resolvingSymlinksInPath().standardizedFileURL
                    if isStrictlyInside(canonicalFile, base: canonicalRoot) {
                        targets.append(Target(
                            url: canonicalFile,
                            baseDirectory: canonicalRoot,
                            bytes: reclaimableRegularFileBytes(values: vals)
                        ))
                    }
                }
                continue
            }

            guard vals.isDirectory == true else { continue }
            let name = child.lastPathComponent.lowercased()
            if name.hasPrefix("archive-v") || name.hasPrefix("sdists-v") || name.hasPrefix("git-v") {
                // Each child inside `archive-v0/` etc. is an atomic unpacked package directory.
                appendStaleAtomicDirectories(
                    in: child,
                    cutoff: cutoff,
                    priorityProbeSubpaths: [],
                    into: &targets,
                    isCancelled: isCancelled
                )
            } else {
                appendStaleFilesRecursively(
                    in: child,
                    cutoff: cutoff,
                    skipSubdirectoryNames: [],
                    seenLeafs: &seenLeafs,
                    into: &targets,
                    isCancelled: isCancelled
                )
            }
        }
    }

    private static func planYarnCache(
        yarnRoot: URL,
        cutoff: Date,
        seenLeafs: inout Set<String>,
        into targets: inout [Target],
        isCancelled: (() -> Bool)?
    ) {
        guard let canonicalRoot = verifiedCanonicalDirectory(yarnRoot),
              let children = try? FileManager.default.contentsOfDirectory(
                  at: canonicalRoot,
                  includingPropertiesForKeys: Array(fileSizeResourceKeys),
                  options: [.skipsSubdirectoryDescendants]
              ) else {
            return
        }

        for child in children {
            if isCancelled?() == true { return }
            guard let vals = try? child.resourceValues(forKeys: fileSizeResourceKeys),
                  vals.isSymbolicLink != true else {
                continue
            }

            if vals.isRegularFile == true {
                if let modified = vals.contentModificationDate, modified < cutoff {
                    let canonicalFile = child.resolvingSymlinksInPath().standardizedFileURL
                    if isStrictlyInside(canonicalFile, base: canonicalRoot) {
                        targets.append(Target(
                            url: canonicalFile,
                            baseDirectory: canonicalRoot,
                            bytes: reclaimableRegularFileBytes(values: vals)
                        ))
                    }
                }
                continue
            }

            guard vals.isDirectory == true else { continue }
            let name = child.lastPathComponent.lowercased()
            if name.hasPrefix("v"), name.dropFirst().allSatisfy(\.isNumber) {
                // Yarn v1/v6 versioned cache folder: each child inside `v6/` is an atomic package folder.
                appendStaleAtomicDirectories(
                    in: child,
                    cutoff: cutoff,
                    priorityProbeSubpaths: [],
                    into: &targets,
                    isCancelled: isCancelled
                )
            } else {
                appendStaleFilesRecursively(
                    in: child,
                    cutoff: cutoff,
                    skipSubdirectoryNames: [],
                    seenLeafs: &seenLeafs,
                    into: &targets,
                    isCancelled: isCancelled
                )
            }
        }
    }

    /// Evaluates each direct child directory in `baseDirectory` as an atomic unit:
    /// removes a unit ONLY if EVERY file & directory inside its subtree is strictly older than `cutoff`.
    private static func appendStaleAtomicDirectories(
        in baseDirectory: URL,
        cutoff: Date,
        priorityProbeSubpaths: [String],
        into targets: inout [Target],
        isCancelled: (() -> Bool)?
    ) {
        guard let canonicalBase = verifiedCanonicalDirectory(baseDirectory),
              let units = try? FileManager.default.contentsOfDirectory(
                  at: canonicalBase,
                  includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey],
                  options: [.skipsSubdirectoryDescendants]
              ) else {
            return
        }

        for unit in units {
            if isCancelled?() == true { return }
            guard let vals = try? unit.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey]),
                  vals.isSymbolicLink != true,
                  vals.isDirectory == true else {
                continue
            }
            if let modified = vals.contentModificationDate, modified >= cutoff {
                continue
            }

            let canonicalUnit = unit.resolvingSymlinksInPath().standardizedFileURL
            guard isStrictlyInside(canonicalUnit, base: canonicalBase) else { continue }

            guard let allocatedBytes = inspectAtomicDirectoryIfFullyStale(
                canonicalUnit,
                allowedBase: canonicalBase,
                cutoff: cutoff,
                priorityProbeSubpaths: priorityProbeSubpaths,
                isCancelled: isCancelled
            ) else {
                continue
            }

            targets.append(Target(url: canonicalUnit, baseDirectory: canonicalBase, bytes: allocatedBytes))
        }
    }

    /// Single-pass freshness check + allocated-size accumulation for an atomic directory unit.
    /// - Fast-exits (returns `nil`) the instant any priority subpath or descendant has `mtime >= cutoff`.
    /// - Fails closed (returns `nil`) if cancelled or if the entry cap (`maxScanEntriesPerRoot`) is exceeded.
    private static func inspectAtomicDirectoryIfFullyStale(
        _ unitDirectory: URL,
        allowedBase: URL,
        cutoff: Date,
        priorityProbeSubpaths: [String],
        isCancelled: (() -> Bool)?
    ) -> UInt64? {
        // Fast probe of known hot subpaths (e.g. Xcode `Logs/Build` & `Build/Intermediates.noindex`)
        for sub in priorityProbeSubpaths {
            if isCancelled?() == true { return nil }
            let probe = unitDirectory.appendingPathComponent(sub)
            if let vals = try? probe.resourceValues(forKeys: [.contentModificationDateKey, .isSymbolicLinkKey]),
               vals.isSymbolicLink != true,
               let modified = vals.contentModificationDate,
               modified >= cutoff {
                return nil
            }
        }

        guard let enumerator = FileManager.default.enumerator(
            at: unitDirectory,
            includingPropertiesForKeys: Array(fileSizeResourceKeys),
            options: []
        ) else {
            return nil
        }

        var totalBytes: UInt64 = 0
        var scanned = 0
        for case let entry as URL in enumerator {
            if isCancelled?() == true { return nil }
            scanned += 1
            if scanned > maxScanEntriesPerRoot {
                // Fail-closed: cannot prove huge subtree has no recent writes.
                return nil
            }

            guard let vals = try? entry.resourceValues(forKeys: fileSizeResourceKeys) else {
                continue
            }

            if vals.isSymbolicLink == true {
                enumerator.skipDescendants()
                continue
            }

            if let modified = vals.contentModificationDate, modified >= cutoff {
                return nil
            }

            if vals.isRegularFile == true {
                let canonical = entry.resolvingSymlinksInPath().standardizedFileURL
                if isStrictlyInside(canonical, base: allowedBase) {
                    totalBytes &+= reclaimableRegularFileBytes(values: vals)
                }
            }
        }

        return totalBytes
    }

    /// Removes emptied intermediate subdirectories bottom-up without ever deleting their verified leaf root.
    private static func pruneEmptyDirectories(
        candidates: [(parent: URL, root: URL)],
        isCancelled: (() -> Bool)?
    ) {
        let fm = FileManager.default
        var seen: Set<String> = []
        var uniquePairs: [(parent: URL, root: URL)] = []

        for pair in candidates {
            let rootPath = pair.root.standardizedFileURL.path
            var current = pair.parent.standardizedFileURL
            while current.path.count > rootPath.count && isStrictlyInside(current, base: pair.root) {
                let key = "\(rootPath)|\(current.path)"
                if seen.insert(key).inserted {
                    uniquePairs.append((current, pair.root))
                }
                let next = current.deletingLastPathComponent().standardizedFileURL
                if next.path == current.path { break }
                current = next
            }
        }

        // Remove deepest directories first so newly emptied parents can also be pruned.
        uniquePairs.sort { $0.parent.path.count > $1.parent.path.count }
        for pair in uniquePairs {
            if isCancelled?() == true { break }
            guard let canonicalRoot = verifiedCanonicalDirectory(pair.root),
                  let canonicalDir = verifiedCanonicalDirectory(pair.parent),
                  isStrictlyInside(canonicalDir, base: canonicalRoot),
                  let remaining = try? fm.contentsOfDirectory(atPath: canonicalDir.path),
                  remaining.isEmpty else {
                continue
            }
            try? fm.removeItem(at: canonicalDir)
        }
    }

    internal static func verifiedCanonicalDirectory(_ url: URL) -> URL? {
        guard let vals = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
              vals.isSymbolicLink != true,
              vals.isDirectory == true else {
            return nil
        }
        let canonical = url.resolvingSymlinksInPath().standardizedFileURL
        guard !canonical.path.isEmpty, canonical.path != "/" else { return nil }
        return canonical
    }

    internal static func isStrictlyInside(_ candidate: URL, base: URL) -> Bool {
        let basePath = base.path.hasSuffix("/") ? base.path : base.path + "/"
        return candidate.path.hasPrefix(basePath) && candidate.path.count > basePath.count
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

// MARK: - Asynchronous Serial Optimization Coordinator (100% Passwordless, Cancellable, Honest & Transparent)

public protocol SystemOptimizing: AnyObject, Sendable {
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

    private func plannedSteps(now: Date) -> [OptimizationStepKind] {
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
