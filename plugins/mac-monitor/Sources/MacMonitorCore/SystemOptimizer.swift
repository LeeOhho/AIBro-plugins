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

// MARK: - Fixed 6-Step Passwordless One-Click Optimization Models

public enum OptimizationStepKind: String, CaseIterable, Sendable, Equatable, Codable {
    case browserAndElectronCaches
    case developerToolCaches
    case staleLogsAndStates
    case dnsCache
    case quickLookCache
    case launchServices

    public func localizedTitle(_ locale: MonitorLocale) -> String {
        switch self {
        case .browserAndElectronCaches:
            locale.text("清理浏览器与桌面应用渲染缓存", "Clearing browser & Electron caches")
        case .developerToolCaches:
            locale.text("清理开发工具可重建缓存", "Clearing regenerable dev caches")
        case .staleLogsAndStates:
            locale.text("清理过期日志与陈旧窗口状态", "Clearing stale logs & window states")
        case .dnsCache:
            locale.text("刷新 DNS 查找缓存", "Flushing DNS lookup cache")
        case .quickLookCache:
            locale.text("刷新 QuickLook 预览与缩略图缓存", "Refreshing QuickLook preview cache")
        case .launchServices:
            locale.text("整理 LaunchServices 系统关联库", "Compacting LaunchServices database")
        }
    }
}

public struct OptimizationStepOutcome: Sendable, Equatable {
    public let kind: OptimizationStepKind
    public let succeeded: Bool
    public let reclaimedDiskBytes: UInt64
    public let removedItems: Int
    public let durationSeconds: Double
    public let note: String?

    public init(
        kind: OptimizationStepKind,
        succeeded: Bool,
        reclaimedDiskBytes: UInt64 = 0,
        removedItems: Int = 0,
        durationSeconds: Double = 0,
        note: String? = nil
    ) {
        self.kind = kind
        self.succeeded = succeeded
        self.reclaimedDiskBytes = reclaimedDiskBytes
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

    /// Returns whether the animated optimization panel should render on `page` (25s TTL) or `popover` (10s TTL).
    public func shouldShowBanner(now: Date, compact: Bool) -> Bool {
        switch phase {
        case .idle:
            return false
        case .running:
            return true
        case let .finished(summary, dismissed):
            guard !dismissed else { return false }
            let ttl: TimeInterval = compact ? 10.0 : 25.0
            let age = now.timeIntervalSince(summary.completedAt)
            return age >= -1.0 && age <= ttl
        }
    }

    /// Returns whether the menu bar should show a live sweep progress or 3s green completion pulse.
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

// MARK: - Command & Running-App Abstractions (Strictly Passwordless & Testable)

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

// MARK: - Safe Whitelist Cache & Log Sweeper (Zero Symlink Escape, Zero Login/User Data Touch)

public enum SafeDirectorySweeper {
    public struct Target: Sendable, Equatable {
        public let url: URL
        public let baseDirectory: URL
        public let bytes: UInt64

        public init(url: URL, baseDirectory: URL, bytes: UInt64) {
            self.url = url
            self.baseDirectory = baseDirectory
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
    private static let allowedGeneralLogExtensions: Set<String> = ["log", "gz", "old"]
    private static let maxSizeScanFilesPerTarget = 150_000
    private static let activeWriteGraceSeconds: TimeInterval = 60.0

    /// Known Electron/Chromium apps whose stateless render/HTTP/GPU cache leaf directories
    /// under `~/Library/Application Support/<App>/` can be safely emptied without touching
    /// Cookies, Local Storage, IndexedDB, Sessions, Preferences, or Extensions.
    public static let knownElectronAppNames: [String] = [
        "Antigravity",
        "Cursor",
        "Code",
        "QQ",
        "LarkShell",
        "Feishu",
        "ChatGPT",
        "Slack",
        "Discord",
        "Notion",
        "Obsidian",
        "Windsurf",
        "Trae",
        "Claude",
    ]

    /// Stateless Chromium/Electron cache leaf subpaths ONLY (never touches logins/cookies/storage).
    public static let safeChromiumCacheSubpaths: [String] = [
        "Cache/Cache_Data",
        "Cache",
        "Code Cache",
        "GPUCache",
        "DawnCache",
        "DawnGraphiteCache",
        "DawnWebGPUCache",
        "GrShaderCache",
        "ShaderCache",
        "CachedData",
    ]

    /// Known Chromium-family browser roots under `~/Library/Caches/`.
    public static let chromiumBrowserCacheRoots: [String] = [
        "Library/Caches/Google/Chrome",
        "Library/Caches/Microsoft Edge",
        "Library/Caches/BraveSoftware/Brave-Browser",
        "Library/Caches/company.thebrowser.Browser",
        "Library/Caches/Chromium",
        "Library/Caches/Vivaldi",
    ]

    /// Pure downloaded package/installer archives (safe to reclaim after 60s write grace).
    public static let regenerableDownloadCacheRelativePaths: [String] = [
        "Library/Caches/Homebrew",
        "Library/Caches/com.apple.dt.Xcode/Downloads",
    ]

    /// Incremental build & package-manager caches (only stale entries >= 7 days old are reclaimed
    /// so developers' active Go/Swift/Python/Node builds stay warm).
    public static let regenerableBuildCacheRelativePaths: [String] = [
        "Library/Caches/pip",
        "Library/Caches/uv",
        "Library/Caches/go-build",
        "Library/Caches/Yarn",
        "Library/Caches/pnpm",
        ".npm/_cacache",
        "Library/Caches/CocoaPods",
        "Library/Caches/org.swift.swiftpm",
        "Library/Caches/typescript",
        "Library/Caches/node-gyp",
    ]

    /// Combined developer tool cache paths (preserved for API compatibility).
    public static var regenerableDevCacheRelativePaths: [String] {
        regenerableDownloadCacheRelativePaths + regenerableBuildCacheRelativePaths
    }

    // MARK: 1. Browser & Electron Stateless Render/HTTP Cache Planner

    public static func planBrowserAndElectronCacheCleanup(
        homeDirectory: URL,
        now: Date = .now
    ) -> Plan {
        var targets: [Target] = []
        var seenCanonicalLeafs: Set<String> = []
        let minGraceCutoff = now.addingTimeInterval(-activeWriteGraceSeconds)

        // (a) Chromium-family browsers under ~/Library/Caches/<Browser>/<Profile>/{Cache,Code Cache}
        for relRoot in chromiumBrowserCacheRoots {
            let rootURL = homeDirectory.appendingPathComponent(relRoot, isDirectory: true)
            guard let canonicalRoot = verifiedCanonicalDirectory(rootURL),
                  let profiles = try? FileManager.default.contentsOfDirectory(
                      at: canonicalRoot,
                      includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                      options: [.skipsSubdirectoryDescendants]
                  ) else {
                continue
            }
            for profile in profiles {
                guard let vals = try? profile.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                      vals.isSymbolicLink != true,
                      vals.isDirectory == true else {
                    continue
                }
                for sub in ["Cache/Cache_Data", "Cache", "Code Cache"] {
                    if sub == "Cache" {
                        let nested = profile.appendingPathComponent("Cache/Cache_Data", isDirectory: true)
                        if verifiedCanonicalDirectory(nested) != nil {
                            continue
                        }
                    }
                    let leaf = profile.appendingPathComponent(sub, isDirectory: true)
                    appendLeafChildren(
                        leafDirectory: leaf,
                        cutoff: minGraceCutoff,
                        seenLeafs: &seenCanonicalLeafs,
                        into: &targets
                    )
                }
            }
        }

        // (b) Firefox profile cache2 under ~/Library/Caches/Firefox/Profiles/*/cache2
        let firefoxProfiles = homeDirectory.appendingPathComponent("Library/Caches/Firefox/Profiles", isDirectory: true)
        if let canonicalFF = verifiedCanonicalDirectory(firefoxProfiles),
           let profiles = try? FileManager.default.contentsOfDirectory(
               at: canonicalFF,
               includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
               options: [.skipsSubdirectoryDescendants]
           ) {
            for profile in profiles {
                let leaf = profile.appendingPathComponent("cache2", isDirectory: true)
                appendLeafChildren(
                    leafDirectory: leaf,
                    cutoff: minGraceCutoff,
                    seenLeafs: &seenCanonicalLeafs,
                    into: &targets
                )
            }
        }

        // (c) Safari WebKitCache (only if accessible without TCC error)
        let safariWebKit = homeDirectory.appendingPathComponent("Library/Caches/com.apple.Safari/WebKitCache", isDirectory: true)
        appendLeafChildren(
            leafDirectory: safariWebKit,
            cutoff: minGraceCutoff,
            seenLeafs: &seenCanonicalLeafs,
            into: &targets
        )

        // (d) Known Electron apps stateless leaf cache folders under ~/Library/Application Support/<App>/
        let appSupport = homeDirectory.appendingPathComponent("Library/Application Support", isDirectory: true)
        for appName in knownElectronAppNames {
            let appDir = appSupport.appendingPathComponent(appName, isDirectory: true)
            guard verifiedCanonicalDirectory(appDir) != nil else { continue }
            for sub in safeChromiumCacheSubpaths {
                let leaf = appDir.appendingPathComponent(sub, isDirectory: true)
                if sub == "Cache" {
                    let nested = appDir.appendingPathComponent("Cache/Cache_Data", isDirectory: true)
                    if verifiedCanonicalDirectory(nested) != nil {
                        continue
                    }
                }
                appendLeafChildren(
                    leafDirectory: leaf,
                    cutoff: minGraceCutoff,
                    seenLeafs: &seenCanonicalLeafs,
                    into: &targets
                )
            }
        }

        return Plan(targets: targets)
    }

    // MARK: 2. Developer Tool Regenerable Cache Planner

    public static func planDeveloperToolCacheCleanup(
        homeDirectory: URL,
        now: Date = .now,
        derivedDataMinAgeDays: Int = 14,
        buildCacheMinAgeDays: Int = 7
    ) -> Plan {
        var targets: [Target] = []
        var seenCanonicalLeafs: Set<String> = []
        let minGraceCutoff = now.addingTimeInterval(-activeWriteGraceSeconds)
        let buildCacheCutoff = now.addingTimeInterval(-Double(max(1, buildCacheMinAgeDays)) * 86_400.0)

        for relPath in regenerableDownloadCacheRelativePaths {
            let leaf = homeDirectory.appendingPathComponent(relPath, isDirectory: true)
            appendLeafChildren(
                leafDirectory: leaf,
                cutoff: minGraceCutoff,
                seenLeafs: &seenCanonicalLeafs,
                into: &targets
            )
        }

        for relPath in regenerableBuildCacheRelativePaths {
            let leaf = homeDirectory.appendingPathComponent(relPath, isDirectory: true)
            appendLeafChildren(
                leafDirectory: leaf,
                cutoff: buildCacheCutoff,
                seenLeafs: &seenCanonicalLeafs,
                into: &targets
            )
        }

        // Stale Xcode DerivedData project folders (>14 days untouched so active builds stay warm)
        let derivedData = homeDirectory.appendingPathComponent("Library/Developer/Xcode/DerivedData", isDirectory: true)
        if let canonicalDD = verifiedCanonicalDirectory(derivedData),
           let projects = try? FileManager.default.contentsOfDirectory(
               at: canonicalDD,
               includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey],
               options: [.skipsSubdirectoryDescendants]
           ) {
            let ddCutoff = now.addingTimeInterval(-Double(max(1, derivedDataMinAgeDays)) * 86_400.0)
            for proj in projects {
                guard let vals = try? proj.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey]),
                      vals.isSymbolicLink != true,
                      vals.isDirectory == true,
                      let modified = vals.contentModificationDate,
                      modified < ddCutoff else {
                    continue
                }
                let canonicalProj = proj.resolvingSymlinksInPath().standardizedFileURL
                guard isStrictlyInside(canonicalProj, base: canonicalDD) else { continue }
                let size = itemSize(canonicalProj, allowedBase: canonicalDD)
                targets.append(Target(url: canonicalProj, baseDirectory: canonicalDD, bytes: size))
            }
        }

        return Plan(targets: targets)
    }

    // MARK: 3. Stale Saved States, Diagnostic Reports & General User Logs

    public static func planSavedStateCleanup(
        baseDirectory: URL,
        now: Date = .now,
        minAgeDays: Int = 14,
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

            let size = itemSize(canonicalEntry, allowedBase: canonicalBase)
            targets.append(Target(url: canonicalEntry, baseDirectory: canonicalBase, bytes: size))
        }

        return Plan(targets: targets.sorted { $0.url.lastPathComponent < $1.url.lastPathComponent })
    }

    public static func planDiagnosticReportsCleanup(
        baseDirectory: URL,
        now: Date = .now,
        minAgeDays: Int = 7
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
            targets.append(Target(url: canonicalEntry, baseDirectory: canonicalBase, bytes: bytes))
        }

        return Plan(targets: targets.sorted { $0.url.lastPathComponent < $1.url.lastPathComponent })
    }

    public static func planGeneralUserLogsCleanup(
        logsDirectory: URL,
        now: Date = .now,
        minAgeDays: Int = 7
    ) -> Plan {
        guard let canonicalBase = verifiedCanonicalDirectory(logsDirectory) else {
            return .empty
        }
        let cutoff = now.addingTimeInterval(-Double(max(1, minAgeDays)) * 86_400.0)
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: canonicalBase,
            includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey, .fileSizeKey],
            options: [.skipsSubdirectoryDescendants]
        ) else {
            return .empty
        }

        var targets: [Target] = []
        for entry in entries {
            let name = entry.lastPathComponent
            if name == "DiagnosticReports" { continue }
            guard let vals = try? entry.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey, .fileSizeKey]),
                  vals.isSymbolicLink != true else {
                continue
            }
            if vals.isRegularFile == true {
                if allowedGeneralLogExtensions.contains(entry.pathExtension.lowercased()),
                   let modified = vals.contentModificationDate,
                   modified < cutoff {
                    let canonicalFile = entry.resolvingSymlinksInPath().standardizedFileURL
                    if isStrictlyInside(canonicalFile, base: canonicalBase) {
                        targets.append(Target(url: canonicalFile, baseDirectory: canonicalBase, bytes: UInt64(max(0, vals.fileSize ?? 0))))
                    }
                }
            } else if vals.isDirectory == true {
                let canonicalSub = entry.resolvingSymlinksInPath().standardizedFileURL
                guard isStrictlyInside(canonicalSub, base: canonicalBase),
                      let subEntries = try? FileManager.default.contentsOfDirectory(
                          at: canonicalSub,
                          includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey, .fileSizeKey],
                          options: [.skipsSubdirectoryDescendants]
                      ) else {
                    continue
                }
                for subFile in subEntries {
                    guard allowedGeneralLogExtensions.contains(subFile.pathExtension.lowercased()),
                          let svals = try? subFile.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey, .fileSizeKey]),
                          svals.isSymbolicLink != true,
                          svals.isRegularFile == true,
                          let modified = svals.contentModificationDate,
                          modified < cutoff else {
                        continue
                    }
                    let canonicalFile = subFile.resolvingSymlinksInPath().standardizedFileURL
                    if isStrictlyInside(canonicalFile, base: canonicalSub) {
                        targets.append(Target(url: canonicalFile, baseDirectory: canonicalSub, bytes: UInt64(max(0, svals.fileSize ?? 0))))
                    }
                }
            }
        }
        return Plan(targets: targets)
    }

    /// Executes a planned sweep with final containment + non-symlink re-checks and live throttled progress ticks.
    public static func execute(
        plan: Plan,
        dryRun: Bool = false,
        onProgress: ((_ removedSoFar: Int, _ reclaimedSoFar: UInt64, _ fraction: Double) -> Void)? = nil
    ) -> (removedCount: Int, reclaimedBytes: UInt64) {
        guard !plan.targets.isEmpty else { return (0, 0) }
        var removed = 0
        var reclaimed: UInt64 = 0
        let total = plan.targets.count
        var lastEmit = Date.distantPast
        let fm = FileManager.default

        for (idx, target) in plan.targets.enumerated() {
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
        return (removed, reclaimed)
    }

    public static func execute(
        plan: Plan,
        allowedBaseDirectory: URL,
        dryRun: Bool = false
    ) -> (removedCount: Int, reclaimedBytes: UInt64) {
        guard let canonicalAllowed = verifiedCanonicalDirectory(allowedBaseDirectory) else {
            return (0, 0)
        }
        let filtered = Plan(targets: plan.targets.filter {
            isStrictlyInside($0.url.resolvingSymlinksInPath().standardizedFileURL, base: canonicalAllowed)
        })
        return execute(plan: filtered, dryRun: dryRun)
    }

    // MARK: Private Containment & Size Helpers

    private static func appendLeafChildren(
        leafDirectory: URL,
        cutoff: Date,
        seenLeafs: inout Set<String>,
        into targets: inout [Target]
    ) {
        guard let canonicalLeaf = verifiedCanonicalDirectory(leafDirectory) else { return }
        guard seenLeafs.insert(canonicalLeaf.path).inserted else { return }

        guard let children = try? FileManager.default.contentsOfDirectory(
            at: canonicalLeaf,
            includingPropertiesForKeys: [.isSymbolicLinkKey, .contentModificationDateKey, .isRegularFileKey, .fileSizeKey],
            options: [.skipsSubdirectoryDescendants]
        ) else {
            return
        }

        for child in children {
            guard let vals = try? child.resourceValues(forKeys: [.isSymbolicLinkKey, .contentModificationDateKey, .isRegularFileKey, .fileSizeKey]),
                  vals.isSymbolicLink != true else {
                continue
            }
            if let modified = vals.contentModificationDate, modified >= cutoff {
                continue
            }
            let canonicalChild = child.resolvingSymlinksInPath().standardizedFileURL
            guard isStrictlyInside(canonicalChild, base: canonicalLeaf) else { continue }
            let size: UInt64 = if vals.isRegularFile == true {
                UInt64(max(0, vals.fileSize ?? 0))
            } else {
                itemSize(canonicalChild, allowedBase: canonicalLeaf)
            }
            targets.append(Target(url: canonicalChild, baseDirectory: canonicalLeaf, bytes: size))
        }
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

    private static func itemSize(_ url: URL, allowedBase: URL) -> UInt64 {
        if let vals = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
           vals.isSymbolicLink != true,
           vals.isRegularFile == true {
            return UInt64(max(0, vals.fileSize ?? 0))
        }
        guard let enumerator = FileManager.default.enumerator(
            at: url,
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

// MARK: - Asynchronous Serial Optimization Coordinator (100% Passwordless + Live LED Sweep Pacing)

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

    private let commandRunner: any OptimizationCommandRunning
    private let runningAppsProvider: any RunningAppBundleProviding
    private let historyStore: OptimizationHistoryStore
    private let homeDirectory: URL
    private let savedStateDirectory: URL
    private let diagnosticReportsDirectory: URL
    private let userLogsDirectory: URL
    private let cooldownSeconds: TimeInterval
    private let minStepDurationSeconds: TimeInterval
    private let dryRun: Bool

    private var phase: OptimizationPhase = .idle
    private var lastFinishedAt: Date = .distantPast
    private var isCancelled = false

    public init(
        commandRunner: any OptimizationCommandRunning = SystemOptimizationCommandRunner(),
        runningAppsProvider: any RunningAppBundleProviding = ProcessBundleIdentifierProvider(),
        historyStore: OptimizationHistoryStore = OptimizationHistoryStore(),
        homeDirectory: URL? = nil,
        savedStateDirectory: URL? = nil,
        diagnosticReportsDirectory: URL? = nil,
        userLogsDirectory: URL? = nil,
        cooldownSeconds: TimeInterval = 10.0,
        minStepDurationSeconds: TimeInterval = 0.18,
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
        self.minStepDurationSeconds = max(0, minStepDurationSeconds)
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
        locale: MonitorLocale = .zhHans,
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
        let totalCount = Double(steps.count)

        for (index, step) in steps.enumerated() {
            if lock.withLock({ isCancelled }) {
                lock.withLock { phase = .idle }
                return
            }

            let stepStartFraction = max(0.08, Double(index) / totalCount)
            let stepEndFraction = min(0.95, Double(index + 1) / totalCount)
            let stepStart = Date.now

            if index > 0 {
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
                onPartialProgress: { [weak self] stepRemoved, stepBytes, subFraction in
                    guard let self, !self.lock.withLock({ self.isCancelled }) else { return }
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

            if outcome.succeeded {
                succeededCount += 1
            }
            totalDiskReclaimed &+= outcome.reclaimedDiskBytes
            totalRemoved += outcome.removedItems

            // Ensure a tactile, readable LED sweep cadence when a step finishes in a few milliseconds.
            if minStepDurationSeconds > 0 {
                let remaining = minStepDurationSeconds - Date.now.timeIntervalSince(stepStart)
                if remaining > 0.01 && !lock.withLock({ isCancelled }) {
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
                    Thread.sleep(forTimeInterval: remaining)
                }
            }
        }

        if lock.withLock({ isCancelled }) {
            lock.withLock { phase = .idle }
            return
        }

        let finishedAt = Date.now
        let elapsed = max(0.1, finishedAt.timeIntervalSince(wallStart))
        let updatedHist = historyStore.recordRun(reclaimedBytes: totalDiskReclaimed, completedAt: finishedAt)

        let summary = OptimizationSummary(
            completedAt: finishedAt,
            succeededSteps: succeededCount,
            totalSteps: steps.count,
            reclaimedBytes: totalDiskReclaimed,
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
        onPartialProgress: ((_ removed: Int, _ bytes: UInt64, _ fraction: Double) -> Void)?
    ) -> OptimizationStepOutcome {
        let t0 = Date.now
        switch step {
        case .browserAndElectronCaches:
            let plan = SafeDirectorySweeper.planBrowserAndElectronCacheCleanup(
                homeDirectory: homeDirectory,
                now: now
            )
            let (removed, reclaimed) = SafeDirectorySweeper.execute(
                plan: plan,
                dryRun: dryRun,
                onProgress: onPartialProgress
            )
            return OptimizationStepOutcome(
                kind: step,
                succeeded: true,
                reclaimedDiskBytes: reclaimed,
                removedItems: removed,
                durationSeconds: Date.now.timeIntervalSince(t0)
            )

        case .developerToolCaches:
            let plan = SafeDirectorySweeper.planDeveloperToolCacheCleanup(
                homeDirectory: homeDirectory,
                now: now,
                derivedDataMinAgeDays: 14
            )
            let (removed, reclaimed) = SafeDirectorySweeper.execute(
                plan: plan,
                dryRun: dryRun,
                onProgress: onPartialProgress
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

            if let runningBundleIDs = runningAppsProvider.activeBundleIdentifiers() {
                let savedPlan = SafeDirectorySweeper.planSavedStateCleanup(
                    baseDirectory: savedStateDirectory,
                    now: now,
                    minAgeDays: 14,
                    runningBundleIDs: runningBundleIDs
                )
                let savedRes = SafeDirectorySweeper.execute(plan: savedPlan, dryRun: dryRun)
                totalRemoved += savedRes.removedCount
                totalReclaimed &+= savedRes.reclaimedBytes
            } else {
                savedStatesOK = false
            }

            let diagPlan = SafeDirectorySweeper.planDiagnosticReportsCleanup(
                baseDirectory: diagnosticReportsDirectory,
                now: now,
                minAgeDays: 7
            )
            let diagRes = SafeDirectorySweeper.execute(plan: diagPlan, dryRun: dryRun)
            totalRemoved += diagRes.removedCount
            totalReclaimed &+= diagRes.reclaimedBytes

            let logPlan = SafeDirectorySweeper.planGeneralUserLogsCleanup(
                logsDirectory: userLogsDirectory,
                now: now,
                minAgeDays: 7
            )
            let logRes = SafeDirectorySweeper.execute(plan: logPlan, dryRun: dryRun)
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
        }
    }
}
