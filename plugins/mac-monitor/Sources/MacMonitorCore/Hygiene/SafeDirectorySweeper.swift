import AppKit
import Darwin
import Foundation

// MARK: - Safe Whitelist Cache & Log Sweeper (Zero Symlink Escape, File-Level Freshness, Running-App Guard)

public enum SafeDirectorySweeper {
    public struct Target: Sendable, Equatable {
        public let url: URL
        public let baseDirectory: URL
        public let bytes: UInt64
        /// Optional parent directories inside `baseDirectory` to prune if emptied after removing targets.
        public let pruneEmptyParentsUnder: URL?
        fileprivate let identity: Int?

        public init(url: URL, baseDirectory: URL, bytes: UInt64, pruneEmptyParentsUnder: URL? = nil) {
            self.url = url
            self.baseDirectory = baseDirectory
            self.bytes = bytes
            self.pruneEmptyParentsUnder = pruneEmptyParentsUnder
            self.identity = SafeDirectorySweeper.identity(of: url)
        }
    }

    public struct Plan: Sendable, Equatable {
        public let targets: [Target]
        // A confirmation belongs to a single scan, even when count and total bytes do not change.
        let confirmationID = UUID().uuidString

        public static func == (lhs: Plan, rhs: Plan) -> Bool {
            lhs.targets == rhs.targets && lhs.skippedRunningAppNames == rhs.skippedRunningAppNames
        }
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

    internal static let allowedDiagnosticExtensions: Set<String> = ["ips", "crash", "diag", "spin", "hang", "gpurestart"]
    internal static let allowedGeneralLogExtensions: Set<String> = ["log", "gz", "old", "bz2"]
    internal static let updaterArchiveExtensions: Set<String> = ["zip", "dmg", "pkg", "blockmap", "nupkg", "tar", "gz", "xz"]
    internal static let maxScanEntriesPerRoot = 150_000
    internal static let activeWriteGraceSeconds: TimeInterval = 60.0
    internal static let updaterResidualMinAgeSeconds: TimeInterval = 48.0 * 3_600.0
    internal static let migrationBackupMinAgeSeconds: TimeInterval = 72.0 * 3_600.0
    internal static let aiPartialMinAgeSeconds: TimeInterval = 24.0 * 3_600.0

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
            displayName: "Comet",
            relativeCacheRoot: "Library/Caches/ai.perplexity.comet",
            profileSubpaths: ["Cache/Cache_Data", "Cache", "Code Cache"],
            bundleIDs: ["ai.perplexity.comet"]
        ),
        BrowserCacheDescriptor(
            displayName: "ChatGPT Atlas",
            relativeCacheRoot: "Library/Caches/com.openai.atlas",
            profileSubpaths: ["Cache/Cache_Data", "Cache", "Code Cache"],
            bundleIDs: ["com.openai.atlas"]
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
    /// derived automatically from unified `AIEcosystemCatalog.desktopApps` plus core developer collaboration apps.
    public static let desktopAppCacheDescriptors: [DesktopAppCacheDescriptor] = {
        var list: [DesktopAppCacheDescriptor] = []
        var seenFolders: Set<String> = []
        func appendEntry(displayName: String, folder: String, bundleIDs: Set<String>) {
            let key = folder.lowercased()
            guard seenFolders.insert(key).inserted else { return }
            list.append(DesktopAppCacheDescriptor(displayName: displayName, appSupportFolder: folder, bundleIDs: bundleIDs))
        }
        for app in AIEcosystemCatalog.desktopApps {
            for folder in app.appSupportFolders {
                appendEntry(displayName: app.displayName, folder: folder, bundleIDs: app.bundleIDs)
            }
        }
        // Core developer IDEs & collaboration apps
        let extraDevApps: [(String, String, Set<String>)] = [
            ("VS Code", "Code", ["com.microsoft.vscode"]),
            ("VS Code Insiders", "Code - Insiders", ["com.microsoft.vscodeinsiders"]),
            ("QQ", "QQ", ["com.tencent.qq"]),
            ("Feishu", "LarkShell", ["com.electron.lark", "com.bytedance.lark", "com.electron.lark.iron"]),
            ("Feishu", "Feishu", ["com.electron.lark", "com.bytedance.lark", "com.electron.lark.iron"]),
            ("Slack", "Slack", ["com.tinyspeck.slackmacgap"]),
            ("Discord", "Discord", ["com.hnc.discord"]),
            ("Notion", "Notion", ["notion.id"]),
            ("Obsidian", "Obsidian", ["md.obsidian"]),
        ]
        for (name, folder, bids) in extraDevApps {
            appendEntry(displayName: name, folder: folder, bundleIDs: bids)
        }
        return list
    }()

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
    internal static let safePartitionCacheSubpaths: [String] = [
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

        let totalUnits = 13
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

        // (j) Stale older versions of AI IDE extensions (`~/.cursor/extensions`, `~/.windsurf/extensions`, etc.):
        // ALWAYS preserves every folder listed in `extensions.json` plus the highest SemVer per extension ID.
        if isCancelled?() == true { return .empty }
        planIDEStaleExtensionVersions(
            homeDirectory: homeDirectory,
            runningBundleIDs: runningLower,
            cutoff: staleCutoff,
            into: &targets,
            isCancelled: isCancelled
        )
        tick()

        // (k) Stale headless agent browser temp caches & Claude/MCP rotated logs (>= 7d)
        if isCancelled?() == true { return .empty }
        for rel in [".cache/ms-playwright-mcp", ".cache/chrome-devtools-mcp", ".cache/agent-browser/tmp"] {
            appendStaleFilesRecursively(
                in: homeDirectory.appendingPathComponent(rel, isDirectory: true),
                cutoff: staleCutoff,
                skipSubdirectoryNames: [],
                seenLeafs: &seenLeafs,
                into: &targets,
                isCancelled: isCancelled
            )
        }
        if !runningLower.contains("com.anthropic.claudefordesktop") {
            appendMatchingStaleFilesRecursively(
                in: homeDirectory.appendingPathComponent("Library/Logs/Claude", isDirectory: true),
                cutoff: staleCutoff,
                maxDepth: 2,
                namePredicate: isAllowedGeneralLogFileName,
                into: &targets,
                isCancelled: isCancelled
            )
        }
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
            guard canonicalBase.path == target.baseDirectory.standardizedFileURL.path,
                  canonicalTarget.path == target.url.standardizedFileURL.path,
                  isStrictlyInside(canonicalTarget, base: canonicalBase), let identity = target.identity,
                  identity == Self.identity(of: canonicalTarget, cancelled: isCancelled),
                  isCancelled?() != true else { continue }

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

}
