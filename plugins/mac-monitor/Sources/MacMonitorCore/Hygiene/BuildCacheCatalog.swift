import Foundation

/// Only replaceable compiler outputs are eligible. No project, session, download or model search.
enum BuildCacheCatalog: String, CaseIterable, Sendable {
    case codex, xcode, swiftpm

    var id: String { "build-cache-" + rawValue }

    var name: String {
        switch self {
        case .codex: "Codex"
        case .xcode: "Xcode"
        case .swiftpm: "SwiftPM"
        }
    }

    private var owners: Set<String> {
        switch self {
        case .codex: ["com.openai.codex", "com.openai.codex.desktop"]
        case .xcode, .swiftpm: ["com.apple.dt.xcode"]
        }
    }

    static func accepts(_ item: AIStorageGovernanceItem) -> Bool {
        item.category == .buildCache && item.bytes > 0 && item.itemCount > 0 &&
            allCases.contains { $0.id == item.id }
    }

    typealias Plan = SafeDirectorySweeper.Plan

    func plan(home: URL, now: Date, cancelled: @escaping () -> Bool) -> Plan {
        let base = home.resolvingSymlinksInPath().standardizedFileURL
        let cutoff = now.addingTimeInterval(-14 * 86_400)
        func directory(_ relative: String) -> URL? {
            let url = base.appendingPathComponent(relative, isDirectory:true).standardizedFileURL
            guard SafeDirectorySweeper.verifiedCanonicalDirectory(url)?.path == url.path,
                  SafeDirectorySweeper.isStrictlyInside(url, base:base) else { return nil }
            return url
        }
        var targets = [SafeDirectorySweeper.Target]()
        switch self {
        case .codex:
            // V8 compiled code and GPU shader caches. Leave Cookies, Local Storage and all of ~/.codex intact.
            for suffix in ["Code Cache/js","Code Cache/wasm","GPUCache"] {
                guard let root = directory("Library/Caches/Codex/" + suffix) else { continue }
                SafeDirectorySweeper.appendMatchingStaleFilesRecursively(
                    in:root,cutoff:cutoff,maxDepth:1,
                    namePredicate:{ name in
                        name.range(of:#"^(?:[0-9a-f]{16}_[01]|f_[0-9a-f]{6})$"#,options:.regularExpression) != nil
                    },into:&targets,isCancelled:cancelled)
            }
        case .xcode:
            // DerivedData can also contain local package checkouts. Limit removal to stale compiler modules.
            guard let root = directory("Library/Developer/Xcode/DerivedData/ModuleCache.noindex") else { return .empty }
            SafeDirectorySweeper.appendMatchingStaleFilesRecursively(in:root,cutoff:cutoff,maxDepth:2,
                namePredicate:{ $0.hasSuffix(".pcm") || $0.hasSuffix(".swiftmodule") },into:&targets,isCancelled:cancelled)
        case .swiftpm:
            guard let root = directory("Library/Caches/org.swift.swiftpm/repositories") else { return .empty }
            SafeDirectorySweeper.appendStaleAtomicDirectories(in:root,cutoff:cutoff,priorityProbeSubpaths:["HEAD","objects","refs"],
                                                              into:&targets,isCancelled:cancelled)
            targets.removeAll { target in
                let repo = target.url
                let fm = FileManager.default
                return repo.lastPathComponent.range(of:#"-[a-f0-9]{8,}$"#,options:.regularExpression) == nil ||
                    !fm.fileExists(atPath:repo.appendingPathComponent("HEAD").path) ||
                    !fm.fileExists(atPath:repo.appendingPathComponent("objects").path) ||
                    !fm.fileExists(atPath:repo.appendingPathComponent("refs").path) ||
                    fm.fileExists(atPath:repo.appendingPathComponent(".git").path)
            }
        }
        guard !cancelled() else { return .empty }
        return Plan(targets:targets.sorted { $0.url.path < $1.url.path })
    }

    func item(for plan: Plan) -> AIStorageGovernanceItem {
        var item = AIStorageGovernanceItem(id:id, category:.buildCache, titleZh:name,titleEn:name,
            detailZh:"构建缓存",detailEn:"Build cache",symbol:"folder",bytes:plan.totalBytes,itemCount:plan.targets.count,
            rootPath:"", actionMode:.cleanableWhole, blockingBundleIDs:Array(owners).sorted())
        item.cacheConfirmationID = plan.confirmationID
        return item
    }

    func clean(_ offered: Plan, home: URL, now: Date, running: Set<String>?,
               cancelled: @escaping () -> Bool) -> AIStorageCleanOutcome {
        guard let running, owners.isDisjoint(with:running.map { $0.lowercased() }) else {
            return AIStorageCleanOutcome(succeeded:false, blockedByRunningApp:running == nil ? nil : (self == .codex ? "Codex":"Xcode"))
        }
        guard !offered.targets.isEmpty, offered.totalBytes > 0,
              offered == plan(home:home,now:now,cancelled:cancelled), !cancelled() else {
            return AIStorageCleanOutcome(succeeded:false)
        }
        let outcome = SafeDirectorySweeper.execute(plan:offered,isCancelled:cancelled)
        return AIStorageCleanOutcome(succeeded:outcome.removedCount == offered.targets.count,
                                     removedItems:outcome.removedCount,reclaimedBytes:outcome.reclaimedBytes, deleteMode:.permanent)
    }
}
