import Darwin
import Foundation

// MARK: - Tier-2 AI Storage Governance Models (User-Decided Cleanup & Read-Only Bloat Advisories)

public enum AIStorageItemCategory: String, Codable, Sendable, Equatable {
    case buildCache
    case codexSessions
    case codexArchived
    case codexGeneratedImages
    case antigravityGenerated
    case minimaxSessions
    case codexArtifacts
    case claudeSessions
    case opencodeSessions
    case agentExtensionTasks
    case comfyuiOutputs
    case zcodePatcherBackups
    case orphanWorkspaces
    case localModel
    case ollamaModel
    case uninstalledAppOrphan
    case staleInstaller
    case coldProjectArtifact
    case databaseBloat
}

public enum AIStorageActionMode: String, Codable, Sendable, Equatable {
    /// Cleanable with age retention options (`7d` / `30d` / `all`) + Trash (default) or Permanent delete.
    case cleanableWithAgeFilter
    /// Cleanable as a whole verified item set (orphan workspaces, patcher backups, HuggingFace/LM Studio model) + Trash/Permanent.
    case cleanableWhole
    /// Read-only advisory (live SQLite DBs, Ollama shared blob models, user conversation archives) -> Finder Reveal only.
    case revealOnly
}

public enum AIStorageRetentionPolicy: String, Codable, Sendable, Equatable {
    case keep7Days = "7d"
    case keep30Days = "30d"
    case all = "all"

    public init(raw: String?) {
        switch raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "30d": self = .keep30Days
        case "all": self = .all
        default: self = .keep7Days
        }
    }
}

public enum AIStorageDeleteMode: String, Codable, Sendable, Equatable {
    case trash = "trash"
    case permanent = "permanent"

    public init(raw: String?) {
        switch raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "permanent": self = .permanent
        default: self = .trash
        }
    }
}

public struct AIStorageGovernanceItem: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let category: AIStorageItemCategory
    public let titleZh: String
    public let titleEn: String
    public var detailZh: String
    public var detailEn: String
    public let symbol: String
    public let bytes: UInt64
    public let itemCount: Int
    public let rootPath: String
    public let actionMode: AIStorageActionMode
    public let owningAppName: String?
    public let blockingBundleIDs: [String]
    public let bytesOlderThan7Days: UInt64
    public let bytesOlderThan30Days: UInt64
    public let largestSingleFileBytes: UInt64
    public let newestModifiedAt: Date?
    public let modelIdentifier: String?
    public var isDuplicateModel: Bool
    var cacheConfirmationID: String?

    public init(
        id: String,
        category: AIStorageItemCategory,
        titleZh: String,
        titleEn: String,
        detailZh: String,
        detailEn: String,
        symbol: String,
        bytes: UInt64,
        itemCount: Int,
        rootPath: String,
        actionMode: AIStorageActionMode,
        owningAppName: String? = nil,
        blockingBundleIDs: [String] = [],
        bytesOlderThan7Days: UInt64 = 0,
        bytesOlderThan30Days: UInt64 = 0,
        largestSingleFileBytes: UInt64 = 0,
        newestModifiedAt: Date? = nil,
        modelIdentifier: String? = nil,
        isDuplicateModel: Bool = false
    ) {
        self.id = id
        self.category = category
        self.titleZh = titleZh
        self.titleEn = titleEn
        self.detailZh = detailZh
        self.detailEn = detailEn
        self.symbol = symbol
        self.bytes = bytes
        self.itemCount = itemCount
        self.rootPath = rootPath
        self.actionMode = actionMode
        self.owningAppName = owningAppName
        self.blockingBundleIDs = blockingBundleIDs
        self.bytesOlderThan7Days = bytesOlderThan7Days
        self.bytesOlderThan30Days = bytesOlderThan30Days
        self.largestSingleFileBytes = largestSingleFileBytes
        self.newestModifiedAt = newestModifiedAt
        self.modelIdentifier = modelIdentifier
        self.isDuplicateModel = isDuplicateModel
    }

    public func localizedTitle(_ locale: MonitorLocale) -> String {
        locale.text(titleZh, titleEn)
    }

    public func localizedDetail(_ locale: MonitorLocale) -> String {
        locale.text(detailZh, detailEn)
    }
}

public struct AIStorageNotice: Sendable, Equatable {
    public let titleZh: String
    public let titleEn: String
    public let messageZh: String
    public let messageEn: String
    public let tone: String
    public let expiresAt: Date

    public init(
        titleZh: String,
        titleEn: String,
        messageZh: String,
        messageEn: String,
        tone: String,
        expiresAt: Date
    ) {
        self.titleZh = titleZh
        self.titleEn = titleEn
        self.messageZh = messageZh
        self.messageEn = messageEn
        self.tone = tone
        self.expiresAt = expiresAt
    }

    public func isActive(now: Date) -> Bool {
        now < expiresAt
    }
}

public struct AIStorageGovernanceUIState: Sendable, Equatable {
    public let items: [AIStorageGovernanceItem]
    public let isScanning: Bool
    public let isCleaningItemID: String?
    public let lastScannedAt: Date?
    public let notice: AIStorageNotice?
    public let ignoredCount: Int

    public static let empty = AIStorageGovernanceUIState(
        items: [],
        isScanning: false,
        isCleaningItemID: nil,
        lastScannedAt: nil,
        notice: nil,
        ignoredCount: 0
    )

    public init(
        items: [AIStorageGovernanceItem],
        isScanning: Bool = false,
        isCleaningItemID: String? = nil,
        lastScannedAt: Date? = nil,
        notice: AIStorageNotice? = nil,
        ignoredCount: Int = 0
    ) {
        self.items = items
        self.isScanning = isScanning
        self.isCleaningItemID = isCleaningItemID
        self.lastScannedAt = lastScannedAt
        self.notice = notice
        self.ignoredCount = ignoredCount
    }

    public var totalBytes: UInt64 {
        items.reduce(0) { $0 &+ $1.bytes }
    }

    public var cleanableBytes: UInt64 {
        items.filter { $0.actionMode != .revealOnly }.reduce(0) { $0 &+ $1.bytes }
    }

    public func activeNotice(now: Date) -> AIStorageNotice? {
        guard let notice, notice.isActive(now: now) else { return nil }
        return notice
    }
}

public struct AIStorageCleanOutcome: Sendable, Equatable {
    public let succeeded: Bool
    public let blockedByRunningApp: String?
    public let removedItems: Int
    public let reclaimedBytes: UInt64
    public let deleteMode: AIStorageDeleteMode

    public init(
        succeeded: Bool,
        blockedByRunningApp: String? = nil,
        removedItems: Int = 0,
        reclaimedBytes: UInt64 = 0,
        deleteMode: AIStorageDeleteMode = .trash
    ) {
        self.succeeded = succeeded
        self.blockedByRunningApp = blockedByRunningApp
        self.removedItems = removedItems
        self.reclaimedBytes = reclaimedBytes
        self.deleteMode = deleteMode
    }
}

// MARK: - Tier-2 AI Storage Scanner & Safe Executor

public enum AIStorageScanner {
    internal static let maxEntriesPerRoot = 80_000
    internal static let activeSessionGuardSeconds: TimeInterval = 3_600.0 // Always protect sessions touched within 1h

    internal struct FolderStats {
        var totalBytes: UInt64 = 0
        var fileCount: Int = 0
        var bytesOlderThan7Days: UInt64 = 0
        var bytesOlderThan30Days: UInt64 = 0
        var largestFileBytes: UInt64 = 0
        var giantFileCount: Int = 0 // >= 100 MB
        var newestModifiedAt: Date?
    }

    public static func scan(
        homeDirectory: URL,
        now: Date = .now,
        minItemBytes: UInt64 = 20 * 1_048_576,
        minModelBytes: UInt64 = 200 * 1_048_576,
        isCancelled: (() -> Bool)? = nil
    ) -> [AIStorageGovernanceItem] {
        var items: [AIStorageGovernanceItem] = []

        // 1. Codex sessions (`~/.codex/sessions`) — strictly judged by LAST ACTIVITY (file mtime + SQLite + session_index + spawn tree)
        if isCancelled?() == true { return [] }
        let codexSessionsDir = homeDirectory.appendingPathComponent(".codex/sessions", isDirectory: true)
        if let canonical = SafeDirectorySweeper.verifiedCanonicalDirectory(codexSessionsDir) {
            let plan = SessionActivityResolver.planUnits(
                category: .codexSessions,
                canonicalRoot: canonical,
                homeDirectory: homeDirectory,
                now: now,
                isCancelled: isCancelled
            )
            if plan.totalBytes >= minItemBytes {
                let largestStr = MacMonitorPresenter.formatBytes(plan.largestFileBytes)
                let pinTagZh = plan.pinnedOrGoalProtectedCount > 0 ? " · 已保护 \(plan.pinnedOrGoalProtectedCount) 个置顶/目标会话" : ""
                let pinTagEn = plan.pinnedOrGoalProtectedCount > 0 ? " · \(plan.pinnedOrGoalProtectedCount) pinned protected" : ""
                let detailZh = plan.giantUnitCount > 0
                    ? "\(plan.giantUnitCount) 个超大会话 · 最大 \(largestStr) · 按最后活跃计算\(pinTagZh)"
                    : "\(plan.totalUnitCount) 个会话 · 按最后活跃时间计算\(pinTagZh)"
                let detailEn = plan.giantUnitCount > 0
                    ? "\(plan.giantUnitCount) huge sessions · max \(largestStr) · by last activity\(pinTagEn)"
                    : "\(plan.totalUnitCount) sessions · by last activity\(pinTagEn)"
                items.append(AIStorageGovernanceItem(
                    id: "codex-sessions",
                    category: .codexSessions,
                    titleZh: "Codex 会话记录",
                    titleEn: "Codex Sessions",
                    detailZh: detailZh,
                    detailEn: detailEn,
                    symbol: "doc.text",
                    bytes: plan.totalBytes,
                    itemCount: plan.totalUnitCount,
                    rootPath: canonical.path,
                    actionMode: .cleanableWithAgeFilter,
                    owningAppName: "Codex",
                    blockingBundleIDs: ["com.openai.codex", "com.openai.codex.desktop"],
                    bytesOlderThan7Days: plan.bytesOlderThan7Days,
                    bytesOlderThan30Days: plan.bytesOlderThan30Days,
                    largestSingleFileBytes: plan.largestFileBytes,
                    newestModifiedAt: plan.newestActivityAt
                ))
            }
        }

        // 2. Codex archived sessions (`~/.codex/archived_sessions`)
        if isCancelled?() == true { return [] }
        let codexArchivedDir = homeDirectory.appendingPathComponent(".codex/archived_sessions", isDirectory: true)
        if let canonical = SafeDirectorySweeper.verifiedCanonicalDirectory(codexArchivedDir) {
            let plan = SessionActivityResolver.planUnits(
                category: .codexArchived,
                canonicalRoot: canonical,
                homeDirectory: homeDirectory,
                now: now,
                isCancelled: isCancelled
            )
            if plan.totalBytes >= minItemBytes {
                items.append(AIStorageGovernanceItem(
                    id: "codex-archived",
                    category: .codexArchived,
                    titleZh: "Codex 已归档会话",
                    titleEn: "Codex Archived Sessions",
                    detailZh: "\(plan.totalUnitCount) 个归档会话 · 按最后活跃时间计算",
                    detailEn: "\(plan.totalUnitCount) archived sessions · by last activity",
                    symbol: "archivebox",
                    bytes: plan.totalBytes,
                    itemCount: plan.totalUnitCount,
                    rootPath: canonical.path,
                    actionMode: .cleanableWithAgeFilter,
                    owningAppName: "Codex",
                    blockingBundleIDs: ["com.openai.codex", "com.openai.codex.desktop"],
                    bytesOlderThan7Days: plan.bytesOlderThan7Days,
                    bytesOlderThan30Days: plan.bytesOlderThan30Days,
                    largestSingleFileBytes: plan.largestFileBytes,
                    newestModifiedAt: plan.newestActivityAt
                ))
            }
        }

        // 3. Codex generated images (`~/.codex/generated_images`)
        if isCancelled?() == true { return [] }
        let codexImagesDir = homeDirectory.appendingPathComponent(".codex/generated_images", isDirectory: true)
        if let canonical = SafeDirectorySweeper.verifiedCanonicalDirectory(codexImagesDir) {
            let plan = SessionActivityResolver.planUnits(
                category: .codexGeneratedImages,
                canonicalRoot: canonical,
                homeDirectory: homeDirectory,
                now: now,
                isCancelled: isCancelled
            )
            if plan.totalBytes >= minItemBytes {
                items.append(AIStorageGovernanceItem(
                    id: "codex-generated-images",
                    category: .codexGeneratedImages,
                    titleZh: "Codex 生成图片缓存",
                    titleEn: "Codex Generated Images",
                    detailZh: "\(plan.totalUnitCount) 张历史生成图片",
                    detailEn: "\(plan.totalUnitCount) generated images",
                    symbol: "photo.on.rectangle",
                    bytes: plan.totalBytes,
                    itemCount: plan.totalUnitCount,
                    rootPath: canonical.path,
                    actionMode: .cleanableWithAgeFilter,
                    owningAppName: "Codex",
                    blockingBundleIDs: ["com.openai.codex", "com.openai.codex.desktop"],
                    bytesOlderThan7Days: plan.bytesOlderThan7Days,
                    bytesOlderThan30Days: plan.bytesOlderThan30Days,
                    largestSingleFileBytes: plan.largestFileBytes,
                    newestModifiedAt: plan.newestActivityAt
                ))
            }
        }

        // 4. Codex artifact sessions (`~/Library/Application Support/Codex/artifact-sessions`)
        if isCancelled?() == true { return [] }
        let codexArtifactsDir = homeDirectory.appendingPathComponent("Library/Application Support/Codex/artifact-sessions", isDirectory: true)
        if let canonical = SafeDirectorySweeper.verifiedCanonicalDirectory(codexArtifactsDir) {
            let plan = SessionActivityResolver.planUnits(
                category: .codexArtifacts,
                canonicalRoot: canonical,
                homeDirectory: homeDirectory,
                now: now,
                isCancelled: isCancelled
            )
            if plan.totalBytes >= minItemBytes {
                items.append(AIStorageGovernanceItem(
                    id: "codex-artifacts",
                    category: .codexArtifacts,
                    titleZh: "Codex 任务产物缓存",
                    titleEn: "Codex Artifact Sessions",
                    detailZh: "\(plan.totalUnitCount) 组任务产物 · 按最后活跃时间计算",
                    detailEn: "\(plan.totalUnitCount) artifact sessions · by last activity",
                    symbol: "shippingbox",
                    bytes: plan.totalBytes,
                    itemCount: plan.totalUnitCount,
                    rootPath: canonical.path,
                    actionMode: .cleanableWithAgeFilter,
                    owningAppName: "Codex",
                    blockingBundleIDs: ["com.openai.codex", "com.openai.codex.desktop"],
                    bytesOlderThan7Days: plan.bytesOlderThan7Days,
                    bytesOlderThan30Days: plan.bytesOlderThan30Days,
                    largestSingleFileBytes: plan.largestFileBytes,
                    newestModifiedAt: plan.newestActivityAt
                ))
            }
        }

        // 5. Antigravity `.system_generated` intermediate screenshots/logs under `~/.gemini/antigravity/brain/*/.system_generated`
        if isCancelled?() == true { return [] }
        let brainDir = homeDirectory.appendingPathComponent(".gemini/antigravity/brain", isDirectory: true)
        if let canonicalBrain = SafeDirectorySweeper.verifiedCanonicalDirectory(brainDir) {
            let agStats = collectAntigravityGeneratedStats(brainRoot: canonicalBrain, now: now, isCancelled: isCancelled)
            if agStats.totalBytes >= minItemBytes {
                items.append(AIStorageGovernanceItem(
                    id: "antigravity-generated",
                    category: .antigravityGenerated,
                    titleZh: "Antigravity 过程截图与日志",
                    titleEn: "Antigravity Session Artifacts",
                    detailZh: "\(agStats.conversationCount) 个历史会话的中间产物 · 按最后活跃计算",
                    detailEn: "\(agStats.conversationCount) sessions' logs & screenshots · by last activity",
                    symbol: "photo.stack",
                    bytes: agStats.totalBytes,
                    itemCount: agStats.conversationCount,
                    rootPath: canonicalBrain.path,
                    actionMode: .cleanableWithAgeFilter,
                    owningAppName: "Antigravity",
                    blockingBundleIDs: [], // Safe per-conversation age guard skips any active session (< 1h)
                    bytesOlderThan7Days: agStats.bytesOlderThan7Days,
                    bytesOlderThan30Days: agStats.bytesOlderThan30Days,
                    largestSingleFileBytes: agStats.largestSingleFileBytes,
                    newestModifiedAt: agStats.newestModifiedAt
                ))
            }
        }

        // 6. MiniMax historical sessions (`~/.minimax/v2/sessions`)
        if isCancelled?() == true { return [] }
        let minimaxSessionsDir = homeDirectory.appendingPathComponent(".minimax/v2/sessions", isDirectory: true)
        if let canonical = SafeDirectorySweeper.verifiedCanonicalDirectory(minimaxSessionsDir) {
            let plan = SessionActivityResolver.planUnits(
                category: .minimaxSessions,
                canonicalRoot: canonical,
                homeDirectory: homeDirectory,
                now: now,
                isCancelled: isCancelled
            )
            if plan.totalBytes >= minItemBytes {
                items.append(AIStorageGovernanceItem(
                    id: "minimax-sessions",
                    category: .minimaxSessions,
                    titleZh: "MiniMax 历史会话",
                    titleEn: "MiniMax Sessions",
                    detailZh: "\(plan.totalUnitCount) 个会话 · 按最后活跃时间计算",
                    detailEn: "\(plan.totalUnitCount) sessions · by last activity",
                    symbol: "bubble.left.and.bubble.right",
                    bytes: plan.totalBytes,
                    itemCount: plan.totalUnitCount,
                    rootPath: canonical.path,
                    actionMode: .cleanableWithAgeFilter,
                    owningAppName: "MiniMax",
                    blockingBundleIDs: ["com.minimax.agent.cn.inside", "com.minimax.agent"],
                    bytesOlderThan7Days: plan.bytesOlderThan7Days,
                    bytesOlderThan30Days: plan.bytesOlderThan30Days,
                    largestSingleFileBytes: plan.largestFileBytes,
                    newestModifiedAt: plan.newestActivityAt
                ))
            }
        }

        // 7. ZCode patcher backups (`~/.zcode/patcher-backups`)
        if isCancelled?() == true { return [] }
        let zcodeBackupsDir = homeDirectory.appendingPathComponent(".zcode/patcher-backups", isDirectory: true)
        if let canonical = SafeDirectorySweeper.verifiedCanonicalDirectory(zcodeBackupsDir) {
            let stats = collectRegularFileStats(in: canonical, now: now, isCancelled: isCancelled)
            if stats.totalBytes >= minItemBytes {
                items.append(AIStorageGovernanceItem(
                    id: "zcode-patcher-backups",
                    category: .zcodePatcherBackups,
                    titleZh: "ZCode 补丁备份文件",
                    titleEn: "ZCode Patcher Backups",
                    detailZh: "\(stats.fileCount) 个备份包 · 若无需回退可清理",
                    detailEn: "\(stats.fileCount) backup archives · safe if rollback unneeded",
                    symbol: "doc.zipper",
                    bytes: stats.totalBytes,
                    itemCount: stats.fileCount,
                    rootPath: canonical.path,
                    actionMode: .cleanableWhole,
                    owningAppName: "ZCode",
                    blockingBundleIDs: ["dev.zcode.app"],
                    bytesOlderThan7Days: stats.bytesOlderThan7Days,
                    bytesOlderThan30Days: stats.bytesOlderThan30Days,
                    largestSingleFileBytes: stats.largestFileBytes,
                    newestModifiedAt: stats.newestModifiedAt
                ))
            }
        }

        // 8. Expanded AI Agent sessions, extension tasks & media outputs (Claude Code, OpenCode, Cline/Roo, ComfyUI)
        if isCancelled?() == true { return [] }
        items.append(contentsOf: scanExpandedAgentSessionsAndOutputs(
            homeDirectory: homeDirectory,
            now: now,
            minItemBytes: minItemBytes,
            isCancelled: isCancelled
        ))

        // 9. Orphan AI IDE workspaceStorage folders (where target local project folder no longer exists)
        if isCancelled?() == true { return [] }
        items.append(contentsOf: scanOrphanWorkspaces(
            homeDirectory: homeDirectory,
            minItemBytes: minItemBytes,
            isCancelled: isCancelled
        ))

        // 10. Local AI models (Per-model Ollama manifests, HF, LM Studio, Whisper, PyTorch, Jan, GPT4All, Draw Things + duplicate detection)
        if isCancelled?() == true { return [] }
        items.append(contentsOf: scanExpandedLocalModels(
            homeDirectory: homeDirectory,
            now: now,
            minModelBytes: minModelBytes,
            isCancelled: isCancelled
        ))

        // 11. Mole-inspired hygiene governance: uninstalled AI app orphans, stale ~/Downloads installers & >= 30d cold project artifacts
        if isCancelled?() == true { return [] }
        items.append(contentsOf: scanUninstalledAppOrphans(
            homeDirectory: homeDirectory,
            now: now,
            minItemBytes: minItemBytes,
            isCancelled: isCancelled
        ))
        if isCancelled?() == true { return [] }
        items.append(contentsOf: scanStaleDownloadInstallers(
            homeDirectory: homeDirectory,
            now: now,
            minItemBytes: minItemBytes,
            isCancelled: isCancelled
        ))
        if isCancelled?() == true { return [] }
        items.append(contentsOf: scanColdProjectArtifacts(
            homeDirectory: homeDirectory,
            now: now,
            minItemBytes: minItemBytes,
            isCancelled: isCancelled
        ))

        // 12. Read-only database & conversation archive bloat advisories (NEVER auto-deleted!)
        if isCancelled?() == true { return [] }
        items.append(contentsOf: scanDatabaseAndArchiveAdvisories(
            homeDirectory: homeDirectory,
            minItemBytes: max(minItemBytes, 100 * 1_048_576),
            isCancelled: isCancelled
        ))

        return items.sorted { lhs, rhs in
            if lhs.bytes != rhs.bytes { return lhs.bytes > rhs.bytes }
            return lhs.id < rhs.id
        }
    }

    // MARK: Safe Execution for User-Confirmed Tier-2 Cleanup

    public static func executeClean(
        item: AIStorageGovernanceItem,
        homeDirectory: URL,
        retention: AIStorageRetentionPolicy,
        deleteMode: AIStorageDeleteMode,
        now: Date = .now,
        runningBundleIDs: Set<String>?,
        trashHandler: @Sendable (URL) throws -> Void = defaultTrashHandler,
        ollamaModelRemover: @Sendable (String) -> Bool = removeOllamaModel
    ) -> AIStorageCleanOutcome {
        guard item.actionMode != .revealOnly else {
            return AIStorageCleanOutcome(succeeded: false, deleteMode: deleteMode)
        }

        // Enforce running-app protection when owning app has live locks on the directory
        if !item.blockingBundleIDs.isEmpty {
            guard let runningBundleIDs else {
                return AIStorageCleanOutcome(
                    succeeded: false,
                    blockedByRunningApp: item.owningAppName ?? "App",
                    deleteMode: deleteMode
                )
            }
            let runningLower = Set(runningBundleIDs.map { $0.lowercased() })
            let blockingLower = Set(item.blockingBundleIDs.map { $0.lowercased() })
            if !blockingLower.isDisjoint(with: runningLower) {
                return AIStorageCleanOutcome(
                    succeeded: false,
                    blockedByRunningApp: item.owningAppName ?? "App",
                    deleteMode: deleteMode
                )
            }
        }

        guard let canonicalHome = SafeDirectorySweeper.verifiedCanonicalDirectory(homeDirectory) else {
            return AIStorageCleanOutcome(succeeded: false, deleteMode: deleteMode)
        }

        func dispose(_ target: URL) -> Bool {
            do {
                switch deleteMode {
                case .trash:
                    try trashHandler(target)
                case .permanent:
                    try FileManager.default.removeItem(at: target)
                }
                return true
            } catch {
                return false
            }
        }

        if item.category == .ollamaModel {
            guard let tag = item.modelIdentifier, !tag.isEmpty else {
                return AIStorageCleanOutcome(succeeded: false, deleteMode: .permanent)
            }
            let ok = ollamaModelRemover(tag)
            return AIStorageCleanOutcome(
                succeeded: ok,
                removedItems: ok ? 1 : 0,
                reclaimedBytes: ok ? item.bytes : 0,
                deleteMode: .permanent
            )
        }

        if item.category == .staleInstaller {
            let brewDownloadsURL = canonicalHome.appendingPathComponent("Library/Caches/Homebrew/downloads", isDirectory: true)
            guard let canonicalDownloads = SafeDirectorySweeper.verifiedCanonicalDirectory(brewDownloadsURL) else {
                return AIStorageCleanOutcome(succeeded: false, deleteMode: deleteMode)
            }
            let fileURL = URL(fileURLWithPath: item.rootPath, isDirectory: false)
            guard let vals = try? fileURL.resourceValues(forKeys: SafeDirectorySweeper.fileSizeResourceKeys),
                  vals.isSymbolicLink != true,
                  vals.isRegularFile == true else {
                return AIStorageCleanOutcome(succeeded: false, deleteMode: deleteMode)
            }
            let canonicalFile = fileURL.resolvingSymlinksInPath().standardizedFileURL
            guard SafeDirectorySweeper.isStrictlyInside(canonicalFile, base: canonicalDownloads) else {
                return AIStorageCleanOutcome(succeeded: false, deleteMode: deleteMode)
            }
            let bytes = SafeDirectorySweeper.reclaimableRegularFileBytes(values: vals)
            let ok = dispose(canonicalFile)
            return AIStorageCleanOutcome(
                succeeded: ok,
                removedItems: ok ? 1 : 0,
                reclaimedBytes: ok ? bytes : 0,
                deleteMode: deleteMode
            )
        }

        let rootURL = URL(fileURLWithPath: item.rootPath, isDirectory: true)
        guard let canonicalRoot = SafeDirectorySweeper.verifiedCanonicalDirectory(rootURL),
              SafeDirectorySweeper.isStrictlyInside(canonicalRoot, base: canonicalHome) else {
            return AIStorageCleanOutcome(succeeded: false, deleteMode: deleteMode)
        }

        switch item.category {
        case .buildCache, .databaseBloat, .ollamaModel, .staleInstaller:
            return AIStorageCleanOutcome(succeeded: false, deleteMode: deleteMode)

        case .localModel, .coldProjectArtifact:
            let stats = collectRegularFileStats(in: canonicalRoot, now: now, isCancelled: nil)
            let ok = dispose(canonicalRoot)
            return AIStorageCleanOutcome(
                succeeded: ok,
                removedItems: ok ? 1 : 0,
                reclaimedBytes: ok ? stats.totalBytes : 0,
                deleteMode: deleteMode
            )

        case .uninstalledAppOrphan:
            // Re-verify right before deletion that the app was not reinstalled since scan
            if let appName = item.owningAppName,
               let desc = AIEcosystemCatalog.desktopApps.first(where: { $0.displayName == appName }),
               isDesktopAppCurrentlyInstalledOrShared(desc, homeDirectory: canonicalHome) {
                return AIStorageCleanOutcome(succeeded: false, deleteMode: deleteMode)
            }
            let stats = collectRegularFileStats(in: canonicalRoot, now: now, isCancelled: nil)
            let ok = dispose(canonicalRoot)
            return AIStorageCleanOutcome(
                succeeded: ok,
                removedItems: ok ? 1 : 0,
                reclaimedBytes: ok ? stats.totalBytes : 0,
                deleteMode: deleteMode
            )

        case .zcodePatcherBackups:
            return removeRegularFilesMatching(
                in: canonicalRoot,
                cutoff: now.addingTimeInterval(-60.0),
                dispose: dispose
            )

        case .orphanWorkspaces:
            // Re-verify each workspace folder's `workspace.json` target STILL does not exist on disk right before deletion
            let orphans = findOrphanWorkspaceDirectories(in: canonicalRoot)
            var removed = 0
            var reclaimed: UInt64 = 0
            for orphan in orphans {
                guard SafeDirectorySweeper.isStrictlyInside(orphan.url, base: canonicalRoot) else { continue }
                if dispose(orphan.url) {
                    removed += 1
                    reclaimed &+= orphan.bytes
                }
            }
            return AIStorageCleanOutcome(
                succeeded: true,
                removedItems: removed,
                reclaimedBytes: reclaimed,
                deleteMode: deleteMode
            )

        case .antigravityGenerated:
            let cutoff: Date = switch retention {
            case .keep7Days: now.addingTimeInterval(-7.0 * 86_400.0)
            case .keep30Days: now.addingTimeInterval(-30.0 * 86_400.0)
            case .all: now.addingTimeInterval(-activeSessionGuardSeconds)
            }
            return removeAntigravityGeneratedDirs(
                brainRoot: canonicalRoot,
                cutoff: cutoff,
                now: now,
                dispose: dispose
            )

        case .claudeSessions, .codexSessions, .codexArchived, .codexGeneratedImages, .minimaxSessions,
             .codexArtifacts, .opencodeSessions, .agentExtensionTasks, .comfyuiOutputs:
            let cutoff: Date = switch retention {
            case .keep7Days: now.addingTimeInterval(-7.0 * 86_400.0)
            case .keep30Days: now.addingTimeInterval(-30.0 * 86_400.0)
            case .all: now.addingTimeInterval(-activeSessionGuardSeconds)
            }
            let preservedChildren: Set<String> = switch item.category {
            case .codexArtifacts: ["exports"]
            case .opencodeSessions: ["session", "session_diff", "message", "part", "project"]
            default: []
            }
            let plan = SessionActivityResolver.planUnits(
                category: item.category,
                canonicalRoot: canonicalRoot,
                homeDirectory: canonicalHome,
                now: now
            )
            return SessionActivityResolver.disposeMatchingUnits(
                plan: plan,
                canonicalRoot: canonicalRoot,
                cutoff: cutoff,
                now: now,
                deleteMode: deleteMode,
                activeGuardSeconds: activeSessionGuardSeconds,
                preserveRootChildNames: preservedChildren,
                dispose: dispose
            )
        }
    }

    public static let defaultTrashHandler: @Sendable (URL) throws -> Void = { url in
        try FileManager.default.trashItem(at: url, resultingItemURL: nil)
    }

    // MARK: Private Scanning & Cleanup Helpers

    internal static func collectRegularFileStats(
        in root: URL,
        now: Date,
        isCancelled: (() -> Bool)?
    ) -> FolderStats {
        var stats = FolderStats()
        let cutoff7d = now.addingTimeInterval(-7.0 * 86_400.0)
        let cutoff30d = now.addingTimeInterval(-30.0 * 86_400.0)

        guard let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: Array(SafeDirectorySweeper.fileSizeResourceKeys),
            options: []
        ) else {
            return stats
        }

        var scanned = 0
        for case let entry as URL in enumerator {
            if isCancelled?() == true { return stats }
            scanned += 1
            if scanned > maxEntriesPerRoot { break }

            guard let vals = try? entry.resourceValues(forKeys: SafeDirectorySweeper.fileSizeResourceKeys) else {
                continue
            }
            if vals.isSymbolicLink == true {
                enumerator.skipDescendants()
                continue
            }
            guard vals.isRegularFile == true else { continue }

            let bytes = SafeDirectorySweeper.reclaimableRegularFileBytes(values: vals)
            stats.totalBytes &+= bytes
            stats.fileCount += 1
            if bytes > stats.largestFileBytes {
                stats.largestFileBytes = bytes
            }
            if bytes >= 100 * 1_048_576 {
                stats.giantFileCount += 1
            }
            if let modified = vals.contentModificationDate {
                if stats.newestModifiedAt == nil || modified > stats.newestModifiedAt! {
                    stats.newestModifiedAt = modified
                }
                if modified < cutoff7d {
                    stats.bytesOlderThan7Days &+= bytes
                }
                if modified < cutoff30d {
                    stats.bytesOlderThan30Days &+= bytes
                }
            }
        }
        return stats
    }

    private struct AntigravityGeneratedStats {
        var totalBytes: UInt64 = 0
        var conversationCount: Int = 0
        var bytesOlderThan7Days: UInt64 = 0
        var bytesOlderThan30Days: UInt64 = 0
        var largestSingleFileBytes: UInt64 = 0
        var newestModifiedAt: Date?
    }

    private static func collectAntigravityGeneratedStats(
        brainRoot: URL,
        now: Date,
        isCancelled: (() -> Bool)?
    ) -> AntigravityGeneratedStats {
        var out = AntigravityGeneratedStats()
        let activeGuardCutoff = now.addingTimeInterval(-activeSessionGuardSeconds)
        let cutoff7d = now.addingTimeInterval(-7.0 * 86_400.0)
        let cutoff30d = now.addingTimeInterval(-30.0 * 86_400.0)

        guard let sessions = try? FileManager.default.contentsOfDirectory(
            at: brainRoot,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey],
            options: [.skipsSubdirectoryDescendants]
        ) else {
            return out
        }

        for sessionDir in sessions {
            if isCancelled?() == true { return out }
            guard let vals = try? sessionDir.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey]),
                  vals.isSymbolicLink != true,
                  vals.isDirectory == true else {
                continue
            }
            let sysGenDir = sessionDir.appendingPathComponent(".system_generated", isDirectory: true)
            guard let canonicalSysGen = SafeDirectorySweeper.verifiedCanonicalDirectory(sysGenDir) else {
                continue
            }
            let stats = collectRegularFileStats(in: canonicalSysGen, now: now, isCancelled: isCancelled)
            guard stats.totalBytes > 0 else { continue }

            let artifactActivity = newestNonSystemArtifactActivity(in: sessionDir)
            let sessionActivity = max(
                vals.contentModificationDate ?? .distantPast,
                max(stats.newestModifiedAt ?? .distantPast, artifactActivity ?? .distantPast)
            )
            // Always exclude actively running/recent (< 1h) conversation
            guard sessionActivity < activeGuardCutoff else { continue }

            out.totalBytes &+= stats.totalBytes
            out.conversationCount += 1
            if stats.largestFileBytes > out.largestSingleFileBytes {
                out.largestSingleFileBytes = stats.largestFileBytes
            }
            if out.newestModifiedAt == nil || sessionActivity > out.newestModifiedAt! {
                out.newestModifiedAt = sessionActivity
            }
            if sessionActivity < cutoff7d {
                out.bytesOlderThan7Days &+= stats.totalBytes
            }
            if sessionActivity < cutoff30d {
                out.bytesOlderThan30Days &+= stats.totalBytes
            }
        }
        return out
    }

    private static func removeAntigravityGeneratedDirs(
        brainRoot: URL,
        cutoff: Date,
        now: Date,
        dispose: (URL) -> Bool
    ) -> AIStorageCleanOutcome {
        let activeGuardCutoff = min(cutoff, now.addingTimeInterval(-activeSessionGuardSeconds))
        guard let sessions = try? FileManager.default.contentsOfDirectory(
            at: brainRoot,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey],
            options: [.skipsSubdirectoryDescendants]
        ) else {
            return AIStorageCleanOutcome(succeeded: true)
        }

        var removed = 0
        var reclaimed: UInt64 = 0
        for sessionDir in sessions {
            guard let vals = try? sessionDir.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey]),
                  vals.isSymbolicLink != true,
                  vals.isDirectory == true else {
                continue
            }
            let sysGenDir = sessionDir.appendingPathComponent(".system_generated", isDirectory: true)
            guard let canonicalSysGen = SafeDirectorySweeper.verifiedCanonicalDirectory(sysGenDir),
                  SafeDirectorySweeper.isStrictlyInside(canonicalSysGen, base: brainRoot) else {
                continue
            }
            let stats = collectRegularFileStats(in: canonicalSysGen, now: now, isCancelled: nil)
            let artifactActivity = newestNonSystemArtifactActivity(in: sessionDir)
            let sessionActivity = max(
                vals.contentModificationDate ?? .distantPast,
                max(stats.newestModifiedAt ?? .distantPast, artifactActivity ?? .distantPast)
            )
            guard sessionActivity < activeGuardCutoff else { continue }

            if dispose(canonicalSysGen) {
                removed += 1
                reclaimed &+= stats.totalBytes
            }
        }
        return AIStorageCleanOutcome(succeeded: true, removedItems: removed, reclaimedBytes: reclaimed)
    }

    /// Inspects user-facing artifacts (`*.md`, images, `scratch/`, etc.) outside `.system_generated` inside `brain/<conv-id>/`
    /// so editing or updating an artifact counts toward the conversation's true last-activity timestamp.
    private static func newestNonSystemArtifactActivity(in sessionDir: URL) -> Date? {
        guard let enumerator = FileManager.default.enumerator(
            at: sessionDir,
            includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey],
            options: []
        ) else {
            return nil
        }
        var newest: Date?
        var scanned = 0
        for case let entry as URL in enumerator {
            scanned += 1
            if scanned > 2_000 { break }
            if entry.lastPathComponent == ".system_generated" {
                enumerator.skipDescendants()
                continue
            }
            guard let vals = try? entry.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey]),
                  vals.isSymbolicLink != true,
                  vals.isRegularFile == true,
                  let mod = vals.contentModificationDate else {
                continue
            }
            if newest == nil || mod > newest! {
                newest = mod
            }
        }
        return newest
    }

    internal static func removeRegularFilesMatching(
        in canonicalRoot: URL,
        cutoff: Date,
        dispose: (URL) -> Bool
    ) -> AIStorageCleanOutcome {
        guard let enumerator = FileManager.default.enumerator(
            at: canonicalRoot,
            includingPropertiesForKeys: Array(SafeDirectorySweeper.fileSizeResourceKeys),
            options: []
        ) else {
            return AIStorageCleanOutcome(succeeded: true)
        }

        var targets: [(url: URL, bytes: UInt64)] = []
        var scanned = 0
        for case let entry as URL in enumerator {
            scanned += 1
            if scanned > maxEntriesPerRoot { break }
            guard let vals = try? entry.resourceValues(forKeys: SafeDirectorySweeper.fileSizeResourceKeys) else {
                continue
            }
            if vals.isSymbolicLink == true {
                enumerator.skipDescendants()
                continue
            }
            guard vals.isRegularFile == true else { continue }
            // Fail-closed: never delete a file whose modification timestamp cannot be read
            guard let modified = vals.contentModificationDate, modified < cutoff else {
                continue
            }
            let canonicalFile = entry.resolvingSymlinksInPath().standardizedFileURL
            guard SafeDirectorySweeper.isStrictlyInside(canonicalFile, base: canonicalRoot) else { continue }
            targets.append((canonicalFile, SafeDirectorySweeper.reclaimableRegularFileBytes(values: vals)))
        }

        var removed = 0
        var reclaimed: UInt64 = 0
        var parentDirs: Set<URL> = []
        for target in targets {
            if dispose(target.url) {
                removed += 1
                reclaimed &+= target.bytes
                parentDirs.insert(target.url.deletingLastPathComponent())
            }
        }

        // Prune emptied intermediate date directories inside canonicalRoot (never deleting canonicalRoot itself)
        let fm = FileManager.default
        let sortedParents = parentDirs.sorted { $0.path.count > $1.path.count }
        for startDir in sortedParents {
            var current = startDir.standardizedFileURL
            while SafeDirectorySweeper.isStrictlyInside(current, base: canonicalRoot) {
                if let remaining = try? fm.contentsOfDirectory(atPath: current.path), remaining.isEmpty {
                    guard Darwin.rmdir(current.path) == 0 else { break }
                } else {
                    break
                }
                let next = current.deletingLastPathComponent().standardizedFileURL
                if next.path == current.path { break }
                current = next
            }
        }

        return AIStorageCleanOutcome(succeeded: true, removedItems: removed, reclaimedBytes: reclaimed)
    }

    private static func findOrphanWorkspaceDirectories(in workspaceStorageRoot: URL) -> [(url: URL, bytes: UInt64)] {
        guard let canonicalRoot = SafeDirectorySweeper.verifiedCanonicalDirectory(workspaceStorageRoot),
              let entries = try? FileManager.default.contentsOfDirectory(
                  at: canonicalRoot,
                  includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                  options: [.skipsSubdirectoryDescendants]
              ) else {
            return []
        }

        let fm = FileManager.default
        var results: [(URL, UInt64)] = []
        for entry in entries {
            guard let vals = try? entry.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                  vals.isSymbolicLink != true,
                  vals.isDirectory == true else {
                continue
            }
            let canonicalEntry = entry.resolvingSymlinksInPath().standardizedFileURL
            guard SafeDirectorySweeper.isStrictlyInside(canonicalEntry, base: canonicalRoot) else { continue }

            let wsJSON = canonicalEntry.appendingPathComponent("workspace.json", isDirectory: false)
            guard let data = try? Data(contentsOf: wsJSON),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let uriString = (obj["folder"] as? String) ?? (obj["workspace"] as? String),
                  uriString.hasPrefix("file://"),
                  let targetURL = URL(string: uriString),
                  targetURL.isFileURL else {
                continue
            }
            // Skip external volumes (/Volumes/...) that might merely be unmounted right now!
            if targetURL.path.hasPrefix("/Volumes/") { continue }
            if !fm.fileExists(atPath: targetURL.path) {
                let stats = collectRegularFileStats(in: canonicalEntry, now: .now, isCancelled: nil)
                results.append((canonicalEntry, stats.totalBytes))
            }
        }
        return results
    }

    private static func scanOrphanWorkspaces(
        homeDirectory: URL,
        minItemBytes: UInt64,
        isCancelled: (() -> Bool)?
    ) -> [AIStorageGovernanceItem] {
        let ides = AIEcosystemCatalog.workspaceStorageTargets

        var items: [AIStorageGovernanceItem] = []
        for ide in ides {
            if isCancelled?() == true { return items }
            let wsRoot = homeDirectory
                .appendingPathComponent("Library/Application Support/\(ide.folder)/User/workspaceStorage", isDirectory: true)
            guard let canonical = SafeDirectorySweeper.verifiedCanonicalDirectory(wsRoot) else { continue }
            let orphans = findOrphanWorkspaceDirectories(in: canonical)
            let totalBytes = orphans.reduce(0) { $0 &+ $1.bytes }
            guard !orphans.isEmpty, totalBytes >= minItemBytes else { continue }
            items.append(AIStorageGovernanceItem(
                id: "orphan-workspaces-\(ide.id)",
                category: .orphanWorkspaces,
                titleZh: "\(ide.name) 孤儿工作区索引",
                titleEn: "\(ide.name) Orphan Workspaces",
                detailZh: "\(orphans.count) 个已删除项目的残留索引",
                detailEn: "\(orphans.count) indexes for deleted folders",
                symbol: "folder.badge.questionmark",
                bytes: totalBytes,
                itemCount: orphans.count,
                rootPath: canonical.path,
                actionMode: .cleanableWhole,
                owningAppName: ide.name,
                blockingBundleIDs: ide.bundleIDs
            ))
        }
        return items
    }

    internal static func scanBaseLocalModels(
        homeDirectory: URL,
        now: Date,
        minModelBytes: UInt64,
        includeFallbackOllamaAggregate: Bool,
        isCancelled: (() -> Bool)?
    ) -> [AIStorageGovernanceItem] {
        var items: [AIStorageGovernanceItem] = []

        // (a) HuggingFace Hub models (`~/.cache/huggingface/hub/models--org--repo`)
        let hfRoot = homeDirectory.appendingPathComponent(".cache/huggingface/hub", isDirectory: true)
        if let canonicalHF = SafeDirectorySweeper.verifiedCanonicalDirectory(hfRoot),
           let entries = try? FileManager.default.contentsOfDirectory(
               at: canonicalHF,
               includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
               options: [.skipsSubdirectoryDescendants]
           ) {
            for entry in entries {
                if isCancelled?() == true { return items }
                let name = entry.lastPathComponent
                guard name.hasPrefix("models--"),
                      let canonicalModel = SafeDirectorySweeper.verifiedCanonicalDirectory(entry) else {
                    continue
                }
                let stats = collectRegularFileStats(in: canonicalModel, now: now, isCancelled: isCancelled)
                guard stats.totalBytes >= minModelBytes else { continue }
                let display = String(name.dropFirst("models--".count)).replacingOccurrences(of: "--", with: "/")
                let days = stats.newestModifiedAt.map { max(0, Int(now.timeIntervalSince($0) / 86_400)) } ?? 0
                items.append(AIStorageGovernanceItem(
                    id: "hf-model-\(name)",
                    category: .localModel,
                    titleZh: "HF 模型 · \(display)",
                    titleEn: "HF Model · \(display)",
                    detailZh: days > 0 ? "本地 HuggingFace 权重 · \(days) 天前更新" : "本地 HuggingFace 权重",
                    detailEn: days > 0 ? "Local HuggingFace weights · \(days)d ago" : "Local HuggingFace weights",
                    symbol: "cpu",
                    bytes: stats.totalBytes,
                    itemCount: stats.fileCount,
                    rootPath: canonicalModel.path,
                    actionMode: .cleanableWhole,
                    newestModifiedAt: stats.newestModifiedAt,
                    modelIdentifier: display
                ))
            }
        }

        // (b) LM Studio models (`~/.lmstudio/models/<author>/<repo>` or `~/.cache/lm-studio/models/<author>/<repo>`)
        var seenLMStudioPaths: Set<String> = []
        for rel in [".lmstudio/models", ".cache/lm-studio/models"] {
            let root = homeDirectory.appendingPathComponent(rel, isDirectory: true)
            guard let canonicalRoot = SafeDirectorySweeper.verifiedCanonicalDirectory(root),
                  seenLMStudioPaths.insert(canonicalRoot.path).inserted,
                  let authors = try? FileManager.default.contentsOfDirectory(
                      at: canonicalRoot,
                      includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                      options: [.skipsSubdirectoryDescendants]
                  ) else {
                continue
            }
            for author in authors {
                if isCancelled?() == true { return items }
                guard let canonicalAuthor = SafeDirectorySweeper.verifiedCanonicalDirectory(author),
                      let repos = try? FileManager.default.contentsOfDirectory(
                          at: canonicalAuthor,
                          includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                          options: [.skipsSubdirectoryDescendants]
                      ) else {
                    continue
                }
                for repo in repos {
                    if isCancelled?() == true { return items }
                    guard let canonicalRepo = SafeDirectorySweeper.verifiedCanonicalDirectory(repo) else { continue }
                    let stats = collectRegularFileStats(in: canonicalRepo, now: now, isCancelled: isCancelled)
                    guard stats.totalBytes >= minModelBytes else { continue }
                    let label = "\(author.lastPathComponent)/\(repo.lastPathComponent)"
                    let days = stats.newestModifiedAt.map { max(0, Int(now.timeIntervalSince($0) / 86_400)) } ?? 0
                    items.append(AIStorageGovernanceItem(
                        id: "lmstudio-model-\(label)",
                        category: .localModel,
                        titleZh: "LM Studio · \(label)",
                        titleEn: "LM Studio · \(label)",
                        detailZh: days > 0 ? "本地大模型权重 · \(days) 天前更新" : "本地大模型权重",
                        detailEn: days > 0 ? "Local model weights · \(days)d ago" : "Local model weights",
                        symbol: "cpu",
                        bytes: stats.totalBytes,
                        itemCount: stats.fileCount,
                        rootPath: canonicalRepo.path,
                        actionMode: .cleanableWhole,
                        owningAppName: "LM Studio",
                        blockingBundleIDs: ["ai.elementlabs.lmstudio"],
                        newestModifiedAt: stats.newestModifiedAt,
                        modelIdentifier: label
                    ))
                }
            }
        }

        // (c) Fallback aggregate Ollama models (`~/.ollama/models/blobs` -> read-only advisory ONLY when no per-model manifests exist)
        if includeFallbackOllamaAggregate {
            let ollamaBlobs = homeDirectory.appendingPathComponent(".ollama/models/blobs", isDirectory: true)
            let ollamaRoot = homeDirectory.appendingPathComponent(".ollama/models", isDirectory: true)
            if let canonicalOllama = SafeDirectorySweeper.verifiedCanonicalDirectory(ollamaBlobs)
                ?? SafeDirectorySweeper.verifiedCanonicalDirectory(ollamaRoot) {
                let stats = collectRegularFileStats(in: canonicalOllama, now: now, isCancelled: isCancelled)
                if stats.totalBytes >= minModelBytes {
                    items.append(AIStorageGovernanceItem(
                        id: "ollama-models-store",
                        category: .localModel,
                        titleZh: "Ollama 本地模型库",
                        titleEn: "Ollama Local Models",
                        detailZh: "建议终端执行 ollama list / ollama rm 按需清理",
                        detailEn: "Use `ollama list` / `ollama rm` to remove unused models",
                        symbol: "cpu",
                        bytes: stats.totalBytes,
                        itemCount: stats.fileCount,
                        rootPath: canonicalOllama.path,
                        actionMode: .revealOnly,
                        newestModifiedAt: stats.newestModifiedAt
                    ))
                }
            }
        }

        // (d) ModelScope Hub cache (`~/.cache/modelscope/hub` -> read-only advisory so downloaded weights are never auto-removed)
        let modelScopeHub = homeDirectory.appendingPathComponent(".cache/modelscope/hub", isDirectory: true)
        if let canonicalMS = SafeDirectorySweeper.verifiedCanonicalDirectory(modelScopeHub) {
            let stats = collectRegularFileStats(in: canonicalMS, now: now, isCancelled: isCancelled)
            if stats.totalBytes >= minModelBytes {
                items.append(AIStorageGovernanceItem(
                    id: "modelscope-models-store",
                    category: .localModel,
                    titleZh: "ModelScope 本地模型缓存",
                    titleEn: "ModelScope Model Cache",
                    detailZh: "\(stats.fileCount) 个权重文件 · 建议在访达按需清理",
                    detailEn: "\(stats.fileCount) model files · inspect in Finder before removing",
                    symbol: "cube.box",
                    bytes: stats.totalBytes,
                    itemCount: stats.fileCount,
                    rootPath: canonicalMS.path,
                    actionMode: .revealOnly,
                    newestModifiedAt: stats.newestModifiedAt
                ))
            }
        }

        return items
    }

    private static func scanDatabaseAndArchiveAdvisories(
        homeDirectory: URL,
        minItemBytes: UInt64,
        isCancelled: (() -> Bool)?
    ) -> [AIStorageGovernanceItem] {
        var items: [AIStorageGovernanceItem] = []

        // Single large SQLite / state files (strictly reveal-only!)
        let fileAdvisories: [(id: String, rel: String, zh: String, en: String, detailZh: String, detailEn: String)] = [
            (
                "db-codex-thread-history",
                ".codex/thread_history_1.sqlite",
                "Codex 历史数据库",
                "Codex Thread History DB",
                "活跃 SQLite 库 · 勿直接删除，可在访达查看",
                "Active SQLite DB · inspect in Finder only"
            ),
            (
                "db-codexmate-analytics",
                ".codex/codexmate/analytics-v3.sqlite",
                "CodexMate 统计数据库",
                "CodexMate Analytics DB",
                "活跃 SQLite 库 · 建议在应用内清理",
                "Active SQLite DB · manage inside app"
            ),
        ]

        for adv in fileAdvisories {
            if isCancelled?() == true { return items }
            let url = homeDirectory.appendingPathComponent(adv.rel, isDirectory: false)
            guard let vals = try? url.resourceValues(forKeys: SafeDirectorySweeper.fileSizeResourceKeys),
                  vals.isSymbolicLink != true,
                  vals.isRegularFile == true else {
                continue
            }
            let bytes = SafeDirectorySweeper.reclaimableRegularFileBytes(values: vals)
            guard bytes >= minItemBytes else { continue }
            let canonical = url.resolvingSymlinksInPath().standardizedFileURL
            items.append(AIStorageGovernanceItem(
                id: adv.id,
                category: .databaseBloat,
                titleZh: adv.zh,
                titleEn: adv.en,
                detailZh: adv.detailZh,
                detailEn: adv.detailEn,
                symbol: "cylinder.split.1x2",
                bytes: bytes,
                itemCount: 1,
                rootPath: canonical.path,
                actionMode: .revealOnly,
                newestModifiedAt: vals.contentModificationDate
            ))
        }

        // Directory-level DB/conversation advisories (strictly reveal-only!)
        let dirAdvisories: [(id: String, rel: String, zh: String, en: String, detailZh: String, detailEn: String)] = [
            (
                "db-cursor-global-storage",
                "Library/Application Support/Cursor/User/globalStorage",
                "Cursor 全局状态与对话库",
                "Cursor Global Storage DB",
                "含历史对话与配置 · 仅提供访达定位",
                "Contains chat history & state · reveal only"
            ),
            (
                "db-antigravity-conversations",
                ".gemini/antigravity/conversations",
                "Antigravity 对话存档",
                "Antigravity Conversations",
                "历史对话记录 · 仅提供访达定位",
                "Saved conversation history · reveal only"
            ),
        ]

        for adv in dirAdvisories {
            if isCancelled?() == true { return items }
            let url = homeDirectory.appendingPathComponent(adv.rel, isDirectory: true)
            guard let canonical = SafeDirectorySweeper.verifiedCanonicalDirectory(url) else { continue }
            let stats = collectRegularFileStats(in: canonical, now: .now, isCancelled: isCancelled)
            guard stats.totalBytes >= minItemBytes else { continue }
            items.append(AIStorageGovernanceItem(
                id: adv.id,
                category: .databaseBloat,
                titleZh: adv.zh,
                titleEn: adv.en,
                detailZh: adv.detailZh,
                detailEn: adv.detailEn,
                symbol: "cylinder.split.1x2",
                bytes: stats.totalBytes,
                itemCount: stats.fileCount,
                rootPath: canonical.path,
                actionMode: .revealOnly,
                newestModifiedAt: stats.newestModifiedAt
            ))
        }

        return items
    }
}

// MARK: - Asynchronous Governance Coordinator (Background Cached Scan + Safe User-Confirmed Actions)

public protocol AIStorageGoverning: AnyObject, Sendable {
    func configureDataDirectory(_ path: String?)
    func currentState(now: Date) -> AIStorageGovernanceUIState
    func refreshIfNeeded(
        now: Date,
        force: Bool,
        onStateChange: @escaping @Sendable (AIStorageGovernanceUIState) -> Void
    )
    func cleanItem(
        itemID: String,
        confirmationID: String?,
        retention: AIStorageRetentionPolicy,
        deleteMode: AIStorageDeleteMode,
        now: Date,
        onStateChange: @escaping @Sendable (AIStorageGovernanceUIState) -> Void
    )
    func revealItem(
        itemID: String,
        now: Date,
        onStateChange: @escaping @Sendable (AIStorageGovernanceUIState) -> Void
    )
    func ignoreItem(
        itemID: String,
        now: Date,
        onStateChange: @escaping @Sendable (AIStorageGovernanceUIState) -> Void
    )
    func resetIgnoredItems(
        now: Date,
        onStateChange: @escaping @Sendable (AIStorageGovernanceUIState) -> Void
    )
    func dismissNotice()
    func cancel()
}

public extension AIStorageGoverning {
    func configureDataDirectory(_ path: String?) {}
    func ignoreItem(
        itemID: String,
        now: Date,
        onStateChange: @escaping @Sendable (AIStorageGovernanceUIState) -> Void
    ) {}
    func resetIgnoredItems(
        now: Date,
        onStateChange: @escaping @Sendable (AIStorageGovernanceUIState) -> Void
    ) {}
}

public final class AIStorageGovernanceCoordinator: AIStorageGoverning, @unchecked Sendable {
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "com.aibro.plugin.mac-monitor.ai-storage", qos: .utility)

    private let homeDirectory: URL
    private let runningAppsProvider: any RunningAppBundleProviding
    private let trashHandler: @Sendable (URL) throws -> Void
    private let revealHandler: @Sendable (URL) -> Bool
    private let ollamaModelRemover: @Sendable (String) -> Bool
    private let ignoredStore: IgnoredItemsStore
    private let scanTTL: TimeInterval
    private let minItemBytes: UInt64
    private let minModelBytes: UInt64
    private let buildCachesOnly: Bool
    // Access only from the serial scan/cleanup queue. Paths never travel over RPC.
    private var cachePlans: [String: BuildCacheCatalog.Plan] = [:]

    private var items: [AIStorageGovernanceItem] = []
    private var isScanning = false
    private var isCleaningItemID: String?
    private var lastScannedAt: Date?
    private var notice: AIStorageNotice?
    private var isCancelled = false

    public init(
        homeDirectory: URL? = nil,
        runningAppsProvider: any RunningAppBundleProviding = ProcessBundleIdentifierProvider(),
        trashHandler: @escaping @Sendable (URL) throws -> Void = AIStorageScanner.defaultTrashHandler,
        revealHandler: @escaping @Sendable (URL) -> Bool = AIStorageGovernanceCoordinator.defaultRevealHandler,
        ollamaModelRemover: @escaping @Sendable (String) -> Bool = AIStorageScanner.removeOllamaModel,
        ignoredStore: IgnoredItemsStore = IgnoredItemsStore(),
        scanTTL: TimeInterval = 600.0,
        minItemBytes: UInt64 = 20 * 1_048_576,
        minModelBytes: UInt64 = 200 * 1_048_576,
        buildCachesOnly: Bool = false
    ) {
        self.buildCachesOnly = buildCachesOnly
        self.homeDirectory = homeDirectory ?? FileManager.default.homeDirectoryForCurrentUser
        self.runningAppsProvider = runningAppsProvider
        self.trashHandler = trashHandler
        self.revealHandler = revealHandler
        self.ollamaModelRemover = ollamaModelRemover
        self.ignoredStore = ignoredStore
        self.scanTTL = max(10.0, scanTTL)
        self.minItemBytes = minItemBytes
        self.minModelBytes = minModelBytes
    }

    public func configureDataDirectory(_ path: String?) {
        ignoredStore.configureDataDirectory(path)
    }

    public static let defaultRevealHandler: @Sendable (URL) -> Bool = { url in
        BoundedCommandRunner.run(
            executable: "/usr/bin/open",
            arguments: ["-R", url.path],
            timeoutSeconds: 3.0
        ) != nil
    }

    public func currentState(now: Date = .now) -> AIStorageGovernanceUIState {
        let ignored = ignoredStore.ignoredIDs()
        return lock.withLock {
            let validNotice = notice.flatMap { $0.isActive(now: now) ? $0 : nil }
            if validNotice == nil { notice = nil }
            let visibleItems = ignored.isEmpty ? items : items.filter { !ignored.contains($0.id) }
            return AIStorageGovernanceUIState(
                items: visibleItems,
                isScanning: isScanning,
                isCleaningItemID: isCleaningItemID,
                lastScannedAt: lastScannedAt,
                notice: validNotice,
                ignoredCount: ignored.count
            )
        }
    }

    public func ignoreItem(
        itemID: String,
        now: Date = .now,
        onStateChange: @escaping @Sendable (AIStorageGovernanceUIState) -> Void
    ) {
        ignoredStore.ignore(itemID)
        onStateChange(currentState(now: now))
    }

    public func resetIgnoredItems(
        now: Date = .now,
        onStateChange: @escaping @Sendable (AIStorageGovernanceUIState) -> Void
    ) {
        ignoredStore.resetAll()
        onStateChange(currentState(now: now))
    }

    public func dismissNotice() {
        lock.withLock { notice = nil }
    }

    public func cancel() {
        lock.withLock { isCancelled = true }
    }

    private func scanItems() -> [AIStorageGovernanceItem] {
        if buildCachesOnly {
            var next: [String: BuildCacheCatalog.Plan] = [:]
            var result = [AIStorageGovernanceItem]()
            for cache in BuildCacheCatalog.allCases {
                let plan = cache.plan(home:homeDirectory,now:.now) { self.lock.withLock { self.isCancelled } }
                guard plan.totalBytes > 0 else { continue }
                next[cache.id] = plan
                result.append(cache.item(for:plan))
            }
            cachePlans = next
            return result
        }
        return AIStorageScanner.scan(
                homeDirectory: self.homeDirectory,
                now: .now,
                minItemBytes: self.minItemBytes,
                minModelBytes: self.minModelBytes,
                isCancelled: { [weak self] in self?.lock.withLock { self?.isCancelled ?? true } ?? true }
            )
    }

    public func refreshIfNeeded(
        now: Date = .now,
        force: Bool = false,
        onStateChange: @escaping @Sendable (AIStorageGovernanceUIState) -> Void
    ) {
        let shouldStart: Bool = lock.withLock {
            if isCancelled || isScanning || isCleaningItemID != nil { return false }
            if !force, let last = lastScannedAt, now >= last, now.timeIntervalSince(last) < scanTTL {
                return false
            }
            isScanning = true
            return true
        }
        guard shouldStart else { return }
        onStateChange(currentState(now: now))

        queue.async { [weak self] in
            guard let self else { return }
            let scanned = self.scanItems()
            let doneAt = Date.now
            let cancelled = self.lock.withLock { () -> Bool in
                self.isScanning = false
                if self.isCancelled { return true }
                self.items = scanned
                self.lastScannedAt = doneAt
                return false
            }
            if !cancelled {
                onStateChange(self.currentState(now: doneAt))
            }
        }
    }

    public func cleanItem(
        itemID: String,
        confirmationID: String? = nil,
        retention: AIStorageRetentionPolicy,
        deleteMode: AIStorageDeleteMode,
        now: Date = .now,
        onStateChange: @escaping @Sendable (AIStorageGovernanceUIState) -> Void
    ) {
        let targetItem: AIStorageGovernanceItem? = lock.withLock {
            guard !isCancelled, !isScanning, isCleaningItemID == nil else { return nil }
            guard let found = items.first(where: { $0.id == itemID }), found.actionMode != .revealOnly else {
                return nil
            }
            if buildCachesOnly && (confirmationID == nil || confirmationID != found.cacheConfirmationID) { return nil }
            isCleaningItemID = itemID
            notice = nil
            return found
        }
        guard let targetItem else { return }
        onStateChange(currentState(now: now))

        queue.async { [weak self] in
            guard let self else { return }
            let running = self.runningAppsProvider.activeBundleIdentifiers()
            let outcome: AIStorageCleanOutcome
            if self.buildCachesOnly {
                if let cache = BuildCacheCatalog.allCases.first(where: { $0.id == targetItem.id }),
                   let plan = self.cachePlans[cache.id], cache.item(for:plan) == targetItem, deleteMode == .permanent {
                    outcome = cache.clean(plan, home:self.homeDirectory, now:.now, running:running) {
                        self.lock.withLock { self.isCancelled }
                    }
                } else { outcome = AIStorageCleanOutcome(succeeded:false) }
            } else {
                outcome = AIStorageScanner.executeClean(
                item: targetItem,
                homeDirectory: self.homeDirectory,
                retention: retention,
                deleteMode: deleteMode,
                now: .now,
                runningBundleIDs: running,
                trashHandler: self.trashHandler,
                ollamaModelRemover: self.ollamaModelRemover
                )
            }

            // Rescan immediately after cleanup so the displayed sizes stay 100% accurate
            let refreshed = self.scanItems()
            let doneAt = Date.now

            let newNotice: AIStorageNotice
            if let blockingApp = outcome.blockedByRunningApp {
                newNotice = AIStorageNotice(
                    titleZh: "\(blockingApp) 正在运行",
                    titleEn: "\(blockingApp) Is Running",
                    messageZh: "为防止读写冲突，请先退出 \(blockingApp) 后再清理「\(targetItem.titleZh)」。",
                    messageEn: "Quit \(blockingApp) first before cleaning \(targetItem.titleEn).",
                    tone: "warning",
                    expiresAt: doneAt.addingTimeInterval(10.0)
                )
            } else if self.buildCachesOnly {
                let name = targetItem.titleZh
                let bytes = MacMonitorPresenter.formatDiskBytes(outcome.reclaimedBytes)
                let success = outcome.succeeded && outcome.removedItems > 0
                let zh = success ? "已清理 \(name) · \(bytes)" : (outcome.removedItems > 0 ? "\(name) 部分清理 · \(bytes)" : "\(name) 缓存未清理，请重试")
                let en = success ? "Cleaned \(name) · \(bytes)" : (outcome.removedItems > 0 ? "\(name) partially cleaned · \(bytes)" : "\(name) cache unchanged. Try again.")
                newNotice = AIStorageNotice(titleZh:zh, titleEn:en, messageZh:"", messageEn:"",
                    tone:success ? "success" : "warning", expiresAt:doneAt.addingTimeInterval(10))
            } else if outcome.removedItems > 0 {
                let freed = MacMonitorPresenter.formatBytes(outcome.reclaimedBytes)
                if deleteMode == .trash {
                    newNotice = AIStorageNotice(
                        titleZh: "已移至废纸篓 · \(freed)",
                        titleEn: "Moved to Trash · \(freed)",
                        messageZh: "已将「\(targetItem.titleZh)」中的 \(outcome.removedItems) 项移至废纸篓，随时可恢复或清空释盘。",
                        messageEn: "Moved \(outcome.removedItems) item(s) from \(targetItem.titleEn) to Trash.",
                        tone: "success",
                        expiresAt: doneAt.addingTimeInterval(12.0)
                    )
                } else {
                    newNotice = AIStorageNotice(
                        titleZh: "已永久删除 · 释放 \(freed)",
                        titleEn: "Permanently Deleted · Freed \(freed)",
                        messageZh: "已从「\(targetItem.titleZh)」清理 \(outcome.removedItems) 项。",
                        messageEn: "Deleted \(outcome.removedItems) item(s) from \(targetItem.titleEn).",
                        tone: "success",
                        expiresAt: doneAt.addingTimeInterval(12.0)
                    )
                }
            } else {
                newNotice = AIStorageNotice(
                    titleZh: "当前范围内无符合条件的旧文件",
                    titleEn: "No Matching Stale Items",
                    messageZh: "「\(targetItem.titleZh)」内没有超过所选保留期的文件。",
                    messageEn: "No files older than the selected retention window in \(targetItem.titleEn).",
                    tone: "neutral",
                    expiresAt: doneAt.addingTimeInterval(8.0)
                )
            }

            let cancelled = self.lock.withLock { () -> Bool in
                self.isCleaningItemID = nil
                if self.isCancelled { return true }
                self.items = refreshed
                self.lastScannedAt = doneAt
                self.notice = newNotice
                return false
            }
            if !cancelled {
                onStateChange(self.currentState(now: doneAt))
            }
        }
    }

    public func revealItem(
        itemID: String,
        now: Date = .now,
        onStateChange: @escaping @Sendable (AIStorageGovernanceUIState) -> Void
    ) {
        let targetItem = lock.withLock { items.first(where: { $0.id == itemID }) }
        guard let targetItem else { return }

        let targetURL = URL(fileURLWithPath: targetItem.rootPath)
        guard let canonicalHome = SafeDirectorySweeper.verifiedCanonicalDirectory(homeDirectory) else { return }
        let canonicalTarget = targetURL.resolvingSymlinksInPath().standardizedFileURL
        guard SafeDirectorySweeper.isStrictlyInside(canonicalTarget, base: canonicalHome) else { return }

        queue.async { [weak self] in
            guard let self else { return }
            _ = self.revealHandler(canonicalTarget)
            onStateChange(self.currentState(now: .now))
        }
    }
}
