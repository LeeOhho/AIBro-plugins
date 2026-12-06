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

// MARK: - Fixed 6-Step High-Impact One-Click Optimization Models

public enum OptimizationStepKind: String, CaseIterable, Sendable, Equatable, Codable {
    case kernelMemoryAndDNS
    case browserAndElectronCaches
    case developerToolCaches
    case staleLogsAndStates
    case quickLookCache
    case launchServices

    public func localizedTitle(_ locale: MonitorLocale) -> String {
        switch self {
        case .kernelMemoryAndDNS:
            locale.text("回收系统内存缓存并刷新 DNS", "Reclaiming kernel memory & flushing DNS")
        case .browserAndElectronCaches:
            locale.text("清理浏览器与桌面应用渲染缓存", "Clearing browser & Electron render caches")
        case .developerToolCaches:
            locale.text("清理开发工具可重建缓存", "Clearing regenerable dev tool caches")
        case .staleLogsAndStates:
            locale.text("清理过期日志与陈旧窗口状态", "Clearing stale logs & window states")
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
    public let reclaimedMemoryBytes: UInt64
    public let removedItems: Int
    public let durationSeconds: Double
    public let note: String?

    public init(
        kind: OptimizationStepKind,
        succeeded: Bool,
        reclaimedDiskBytes: UInt64 = 0,
        reclaimedMemoryBytes: UInt64 = 0,
        removedItems: Int = 0,
        durationSeconds: Double = 0,
        note: String? = nil
    ) {
        self.kind = kind
        self.succeeded = succeeded
        self.reclaimedDiskBytes = reclaimedDiskBytes
        self.reclaimedMemoryBytes = reclaimedMemoryBytes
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
    public let reclaimedMemoryBytes: UInt64
    public let memoryPurgeAuthorized: Bool
    public let removedItems: Int
    public let durationSeconds: Double
    public let totalRuns: Int
    public let lifetimeReclaimedBytes: UInt64

    public init(
        completedAt: Date,
        succeededSteps: Int,
        totalSteps: Int,
        reclaimedBytes: UInt64,
        reclaimedMemoryBytes: UInt64 = 0,
        memoryPurgeAuthorized: Bool = true,
        removedItems: Int,
        durationSeconds: Double,
        totalRuns: Int,
        lifetimeReclaimedBytes: UInt64
    ) {
        self.completedAt = completedAt
        self.succeededSteps = succeededSteps
        self.totalSteps = totalSteps
        self.reclaimedBytes = reclaimedBytes
        self.reclaimedMemoryBytes = reclaimedMemoryBytes
        self.memoryPurgeAuthorized = memoryPurgeAuthorized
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

    /// Returns whether the status banner should currently be rendered on `page` (25s TTL) or `popover` (10s TTL).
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
}

// MARK: - Memory Counter Measurement (Mach host_statistics64)

public struct MemoryFootprintSample: Sendable, Equatable {
    public let usedBytes: UInt64
    public let cachedBytes: UInt64

    public var totalOccupiedBytes: UInt64 { usedBytes &+ cachedBytes }

    public init(usedBytes: UInt64, cachedBytes: UInt64) {
        self.usedBytes = usedBytes
        self.cachedBytes = cachedBytes
    }

    public static func reclaimedBytes(before: MemoryFootprintSample, after: MemoryFootprintSample) -> UInt64 {
        let beforeTotal = before.totalOccupiedBytes
        let afterTotal = after.totalOccupiedBytes
        return beforeTotal > afterTotal ? beforeTotal - afterTotal : 0
    }
}

public protocol MemoryFootprintReading: Sendable {
    func sampleMemoryFootprint() -> MemoryFootprintSample
}

public struct MachMemoryFootprintReader: MemoryFootprintReading {
    public init() {}

    public func sampleMemoryFootprint() -> MemoryFootprintSample {
        var vmStats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.stride / MemoryLayout<integer_t>.stride)
        let kr = withUnsafeMutablePointer(to: &vmStats) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                host_statistics64(mach_host_self(), HOST_VM_INFO64, intPtr, &count)
            }
        }
        guard kr == KERN_SUCCESS else {
            return MemoryFootprintSample(usedBytes: 0, cachedBytes: 0)
        }
        var pageSize: vm_size_t = 0
        host_page_size(mach_host_self(), &pageSize)
        let pSize = UInt64(pageSize > 0 ? pageSize : 16_384)

        let internalPages = UInt64(vmStats.internal_page_count)
        let purgeable = UInt64(vmStats.purgeable_count)
        let appPages = internalPages >= purgeable ? internalPages - purgeable : internalPages
        let wiredPages = UInt64(vmStats.wire_count)
        let compressedPages = UInt64(vmStats.compressor_page_count)
        let externalPages = UInt64(vmStats.external_page_count)

        let usedBytes = (appPages + wiredPages + compressedPages) * pSize
        let cachedBytes = (externalPages + purgeable) * pSize
        return MemoryFootprintSample(usedBytes: usedBytes, cachedBytes: cachedBytes)
    }
}

// MARK: - Command & Running-App Abstractions (Deterministic & Testable)

public protocol OptimizationCommandRunning: Sendable {
    func runCommand(executable: String, arguments: [String], timeoutSeconds: Double) -> Bool
    func runPrivilegedMemoryAndDNSPurge(locale: MonitorLocale, timeoutSeconds: Double) -> Bool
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

    /// Invokes macOS native Administrator Authorization (Touch ID / Password) via `osascript`
    /// with a fixed compile-time shell command (zero dynamic interpolation, zero Finder automation).
    public func runPrivilegedMemoryAndDNSPurge(locale: MonitorLocale, timeoutSeconds: Double) -> Bool {
        guard FileManager.default.isExecutableFile(atPath: "/usr/bin/osascript") else {
            return false
        }
        let script: String = if locale.isEnglish {
            #"do shell script "/usr/sbin/purge && /usr/bin/dscacheutil -flushcache && /usr/bin/killall -HUP mDNSResponder" with administrator privileges with prompt "AI Bro needs administrator permission to reclaim kernel memory cache and flush system DNS.""#
        } else {
            #"do shell script "/usr/sbin/purge && /usr/bin/dscacheutil -flushcache && /usr/bin/killall -HUP mDNSResponder" with administrator privileges with prompt "AI Bro 需要管理员权限以回收系统内存缓存并刷新系统 DNS。""#
        }
        return BoundedCommandRunner.run(
            executable: "/usr/bin/osascript",
            arguments: ["-e", script],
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

    /// Regenerable developer tool cache directories (children deleted, root preserved).
    public static let regenerableDevCacheRelativePaths: [String] = [
        "Library/Caches/Homebrew",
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
        "Library/Caches/com.apple.dt.Xcode/Downloads",
    ]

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
                // If Cache/Cache_Data already exists, skip parent "Cache" so we don't delete Cache_Data folder handle itself.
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
        derivedDataMinAgeDays: Int = 14
    ) -> Plan {
        var targets: [Target] = []
        var seenCanonicalLeafs: Set<String> = []
        let minGraceCutoff = now.addingTimeInterval(-activeWriteGraceSeconds)

        for relPath in regenerableDevCacheRelativePaths {
            let leaf = homeDirectory.appendingPathComponent(relPath, isDirectory: true)
            appendLeafChildren(
                leafDirectory: leaf,
                cutoff: minGraceCutoff,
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

    /// Plans deletion of stale `*.savedState` directories older than `minAgeDays`,
    /// strictly skipping symbolic links, path escapes, and any currently running app bundle ID.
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

    /// Plans deletion of stale crash/diagnostic report files (`ips`, `crash`, `diag`, `spin`)
    /// older than `minAgeDays` inside `~/Library/Logs/DiagnosticReports`.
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

    /// Plans deletion of old rotated `.log`/`.gz`/`.old` files (> `minAgeDays`) under `~/Library/Logs`
    /// (top-level and 1-level app subdirectories only; excludes `DiagnosticReports` handled separately).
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

    /// Executes a planned sweep with a final containment + non-symlink re-check before each removal.
    public static func execute(
        plan: Plan,
        dryRun: Bool = false
    ) -> (removedCount: Int, reclaimedBytes: UInt64) {
        guard !plan.targets.isEmpty else { return (0, 0) }
        var removed = 0
        var reclaimed: UInt64 = 0
        let fm = FileManager.default

        for target in plan.targets {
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
                continue
            }

            do {
                try fm.removeItem(at: canonicalTarget)
                removed += 1
                reclaimed &+= target.bytes
            } catch {
                continue
            }
        }
        return (removed, reclaimed)
    }

    /// Legacy overload kept for explicit single-base callers & tests.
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
            // Skip files actively being written within the grace window (60s)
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

// MARK: - Asynchronous Serial Optimization Coordinator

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
    private let memoryReader: any MemoryFootprintReading
    private let historyStore: OptimizationHistoryStore
    private let homeDirectory: URL
    private let savedStateDirectory: URL
    private let diagnosticReportsDirectory: URL
    private let userLogsDirectory: URL
    private let cooldownSeconds: TimeInterval
    private let postPurgeSettleSeconds: TimeInterval
    private let dryRun: Bool

    private var phase: OptimizationPhase = .idle
    private var lastFinishedAt: Date = .distantPast
    private var isCancelled = false

    public init(
        commandRunner: any OptimizationCommandRunning = SystemOptimizationCommandRunner(),
        runningAppsProvider: any RunningAppBundleProviding = ProcessBundleIdentifierProvider(),
        memoryReader: any MemoryFootprintReading = MachMemoryFootprintReader(),
        historyStore: OptimizationHistoryStore = OptimizationHistoryStore(),
        homeDirectory: URL? = nil,
        savedStateDirectory: URL? = nil,
        diagnosticReportsDirectory: URL? = nil,
        userLogsDirectory: URL? = nil,
        cooldownSeconds: TimeInterval = 10.0,
        postPurgeSettleSeconds: TimeInterval = 0.35,
        dryRun: Bool = false
    ) {
        let resolvedHome = homeDirectory ?? FileManager.default.homeDirectoryForCurrentUser
        self.commandRunner = commandRunner
        self.runningAppsProvider = runningAppsProvider
        self.memoryReader = memoryReader
        self.historyStore = historyStore
        self.homeDirectory = resolvedHome
        self.savedStateDirectory = savedStateDirectory
            ?? resolvedHome.appendingPathComponent("Library/Saved Application State", isDirectory: true)
        self.diagnosticReportsDirectory = diagnosticReportsDirectory
            ?? resolvedHome.appendingPathComponent("Library/Logs/DiagnosticReports", isDirectory: true)
        self.userLogsDirectory = userLogsDirectory
            ?? resolvedHome.appendingPathComponent("Library/Logs", isDirectory: true)
        self.cooldownSeconds = max(0, cooldownSeconds)
        self.postPurgeSettleSeconds = max(0, postPurgeSettleSeconds)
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
                locale: locale,
                onStateChange: onStateChange,
                onCompleted: onCompleted
            )
        }
        return .started
    }

    private func runPipeline(
        steps: [OptimizationStepKind],
        startedAt: Date,
        locale: MonitorLocale,
        onStateChange: @escaping @Sendable (OptimizationUIState) -> Void,
        onCompleted: @escaping @Sendable (OptimizationSummary) -> Void
    ) {
        let wallStart = Date.now
        var succeededCount = 0
        var totalDiskReclaimed: UInt64 = 0
        var totalMemoryReclaimed: UInt64 = 0
        var memoryPurgeAuthorized = true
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

            let outcome = executeStep(step, now: .now, locale: locale)
            if outcome.succeeded {
                succeededCount += 1
            }
            if step == .kernelMemoryAndDNS {
                memoryPurgeAuthorized = outcome.note != "unauthorized"
            }
            totalDiskReclaimed &+= outcome.reclaimedDiskBytes
            totalMemoryReclaimed &+= outcome.reclaimedMemoryBytes
            totalRemoved += outcome.removedItems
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
            reclaimedMemoryBytes: totalMemoryReclaimed,
            memoryPurgeAuthorized: memoryPurgeAuthorized,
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

    private func executeStep(_ step: OptimizationStepKind, now: Date, locale: MonitorLocale) -> OptimizationStepOutcome {
        let t0 = Date.now
        switch step {
        case .kernelMemoryAndDNS:
            let before = memoryReader.sampleMemoryFootprint()
            let authorized = commandRunner.runPrivilegedMemoryAndDNSPurge(
                locale: locale,
                timeoutSeconds: 45.0
            )
            if authorized {
                if postPurgeSettleSeconds > 0 {
                    Thread.sleep(forTimeInterval: postPurgeSettleSeconds)
                }
                let after = memoryReader.sampleMemoryFootprint()
                let reclaimedRAM = MemoryFootprintSample.reclaimedBytes(before: before, after: after)
                return OptimizationStepOutcome(
                    kind: step,
                    succeeded: true,
                    reclaimedMemoryBytes: reclaimedRAM,
                    durationSeconds: Date.now.timeIntervalSince(t0)
                )
            } else {
                // User cancelled auth or elevation unavailable -> gracefully flush user-space DNS and continue.
                let fallbackOK = commandRunner.runCommand(
                    executable: "/usr/bin/dscacheutil",
                    arguments: ["-flushcache"],
                    timeoutSeconds: 6.0
                )
                return OptimizationStepOutcome(
                    kind: step,
                    succeeded: fallbackOK,
                    durationSeconds: Date.now.timeIntervalSince(t0),
                    note: "unauthorized"
                )
            }

        case .browserAndElectronCaches:
            let plan = SafeDirectorySweeper.planBrowserAndElectronCacheCleanup(
                homeDirectory: homeDirectory,
                now: now
            )
            let (removed, reclaimed) = SafeDirectorySweeper.execute(plan: plan, dryRun: dryRun)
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
            let (removed, reclaimed) = SafeDirectorySweeper.execute(plan: plan, dryRun: dryRun)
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
                // Fail-closed: never delete saved states if active apps cannot be determined.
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
