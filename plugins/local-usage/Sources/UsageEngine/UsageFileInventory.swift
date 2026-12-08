import AIBroDomain
import Foundation

struct UsageFileInventory: Sendable {
    var files: [URL]
    var found: Bool
    var incomplete: Bool
    var checked: Date
    var pending = false
    var latest: URL?
    var revision = UUID()
    var fileStamps: [URL: String] = [:]
}

/// Actor-owned continuation. A budget boundary does not discard the directory cursor.
final class UsageDiscoveryPass {
    let roots: [URL]
    var rootIndex = 0
    var iterator: FileManager.DirectoryEnumerator?
    var files = Set<URL>()
    var fileStamps: [URL: String] = [:]
    var found = false
    var incomplete = false
    var latest: URL?
    var latestDate = Date.distantPast
    init(roots: [URL]) { self.roots = roots }
}

extension UsageMonitor {
    func resetDiscovery() {
        fileInventory = [:]; discoveryPasses = [:]; remainingFiles = [:]; roundIncomplete = [:]
        // Reuse the same registration queue even when a native registration is
        // still waiting; repeated reindex/configuration must not create workers.
        discoveryWatcher?.update(paths: []); watchedRoots = [:]; discoveryChanges = [:]
        replayPreparation = [:]; replayChangedFiles = [:]
    }
    public func stopDiscovery() { discoveryWatcher?.stop(); discoveryWatcher = nil; discoveryPasses = [:] }

    private func watchDiscovery(_ roots: [URL], source: UsageSource) {
        guard !database.isRebuilding, watchedRoots[source] != roots else { return }
        watchedRoots[source] = roots
        if discoveryWatcher == nil {
            discoveryWatcher = UsageDiscoveryObservation { [weak self] changes in
                Task { await self?.receiveDiscoveryChanges(changes) }
            }
        }
        discoveryWatcher?.update(paths: Array(Set(watchedRoots.values.flatMap { $0.map(\.path) })).sorted())
    }
    func receiveDiscoveryChanges(_ changes: FileChanges) {
        for (source, roots) in watchedRoots {
            let paths = changes.paths.filter { path in roots.contains { path == $0.path || path.hasPrefix($0.path + "/") } }
            guard changes.requiresFullScan || !paths.isEmpty else { continue }
            var value = discoveryChanges[source] ?? .init()
            value.paths.formUnion(paths)
            value.requiresFullScan = value.requiresFullScan || changes.requiresFullScan || value.paths.count > 1024
            if value.requiresFullScan { value.paths = [] }
            discoveryChanges[source] = value
        }
    }

    private static func hasCompanionFiles(_ source: UsageSource) -> Bool {
        switch source {
        case .grok, .trae, .droid, .cline, .roo: return true
        default: return false
        }
    }

    private static func fileStamp(for file: URL, size: Int?, modified: Date?, source: UsageSource) -> String {
        var stamp = "\(size ?? 0)|\((modified ?? .distantPast).timeIntervalSince1970)"
        if source == .antigravity || file.pathExtension == "db" || file.pathExtension == "sqlite" {
            // Include -wal mtime/size so live SQLite WAL writes are always detected during reconciliation.
            if let walAttrs = try? FileManager.default.attributesOfItem(atPath: file.path + "-wal") {
                let walSize = (walAttrs[.size] as? NSNumber)?.uint64Value ?? 0
                let walMod = (walAttrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
                stamp += "|w:\(walSize):\(walMod)"
            }
        }
        if hasCompanionFiles(source) {
            for companion in companionFilesStatic(file, source: source) {
                if let attrs = try? FileManager.default.attributesOfItem(atPath: companion.path) {
                    let cSize = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
                    let cMod = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
                    stamp += "|c:\(cSize):\(cMod)"
                }
            }
        }
        return stamp
    }

    func discoverFiles(_ source: UsageSource, deadline: UInt64 = DispatchTime.now().uptimeNanoseconds + 2_000_000_000,
                       entryBudget: Int = 20_000) throws -> UsageFileInventory {
        let interval = InfrastructurePerformance.begin("UsageDiscovery")
        defer { InfrastructurePerformance.end("UsageDiscovery", interval) }
        if discoveryPasses[source] == nil, var cached = fileInventory[source], !forceDiscovery {
            if let changes = discoveryChanges.removeValue(forKey: source) {
                var full = changes.requiresFullScan, files = Set(cached.files)
                for changedPath in changes.paths {
                    let path = changedPath.hasSuffix("-wal") || changedPath.hasSuffix("-shm") ? String(changedPath.dropLast(4)) : changedPath
                    let file = URL(fileURLWithPath: path)
                    if !FileManager.default.fileExists(atPath: path) {
                        if files.remove(file) == nil { full = true }
                        cached.fileStamps[file] = nil
                        continue
                    }
                    do {
                        try UsageDatabase.checkPath(file)
                        let values = try file.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey])
                        if values.isDirectory == true { full = true; continue }
                        if values.isSymbolicLink == true { full = true; continue }
                        if values.isRegularFile == true, source == .antigravity ? file.pathExtension == "db" : UsageSourcePaths.accepts(file, source: source, environment: environment) {
                            files.insert(file); cached.latest = file
                            cached.fileStamps[file] = Self.fileStamp(for: file, size: values.fileSize, modified: values.contentModificationDate, source: source)
                            remainingFiles[source]?.insert(file)
                            replayChangedFiles[source, default: []].insert(file)
                        } else {
                            // Companion metadata can change attribution without changing
                            // the usage file itself. Reconcile it through the normal readers.
                            full = true
                        }
                    } catch { full = true }
                }
                if files != Set(cached.files) {
                    cached.revision = UUID()
                    cached.files = files.sorted { $0.path < $1.path }
                }
                if full { cached.checked = .distantPast }
                fileInventory[source] = cached
            }
            let interval: TimeInterval = discoveryWatcher?.isWatching == true ? 300 : 60
            if Date.now.timeIntervalSince(cached.checked) < interval { return cached }
        }
        let pass: UsageDiscoveryPass
        if let existing = discoveryPasses[source] { pass = existing }
        else {
            let roots = try configuredRoots(source)
            pass = UsageDiscoveryPass(roots: roots); discoveryPasses[source] = pass
            watchDiscovery(roots.filter { FileManager.default.fileExists(atPath: $0.path) }, source: source)
        }
        let antiGravity = source == .antigravity
        let flatRoot = UsageSourcePaths.isFlatRoot(source)
        var visited = 0
        while pass.rootIndex < pass.roots.count {
            try Task.checkCancellation()
            if visited >= entryBudget || DispatchTime.now().uptimeNanoseconds >= deadline { break }
            let currentRoot = pass.roots[pass.rootIndex]
            if pass.iterator == nil {
                guard FileManager.default.fileExists(atPath: currentRoot.path) else { pass.rootIndex += 1; continue }
                do {
                    try UsageDatabase.checkPath(currentRoot)
                    pass.found = true
                    let options: FileManager.DirectoryEnumerationOptions = flatRoot
                        ? (antiGravity ? [.skipsSubdirectoryDescendants, .skipsHiddenFiles] : [.skipsSubdirectoryDescendants])
                        : []
                    pass.iterator = FileManager.default.enumerator(at: currentRoot,
                        includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey, .fileSizeKey],
                        options: options,
                        errorHandler: { [weak pass] _, _ in pass?.incomplete = true; return true })
                } catch { pass.incomplete = true }
                guard pass.iterator != nil else { pass.incomplete = true; pass.rootIndex += 1; continue }
            }
            guard let file = pass.iterator?.nextObject() as? URL else { pass.iterator = nil; pass.rootIndex += 1; continue }
            visited += 1; discoveryEntries += 1
            do {
                let values = try file.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey, .fileSizeKey])
                if values.isDirectory == true && !flatRoot && UsageSourcePaths.shouldSkipSubdirectory(file, under: currentRoot, source: source) {
                    pass.iterator?.skipDescendants()
                    continue
                }
                if values.isSymbolicLink == true {
                    pass.iterator?.skipDescendants()
                    // Ignore symlinks inside flat roots whose name isn't an accepted usage file
                    if !flatRoot || (antiGravity ? (file.pathExtension == "db" || file.pathExtension == "pb") : UsageSourcePaths.accepts(file, source: source, environment: environment)) {
                        pass.incomplete = true
                    }
                    continue
                }
                if antiGravity, file.pathExtension == "pb" { pass.incomplete = true; continue }
                if values.isRegularFile == true, antiGravity ? file.pathExtension == "db" : UsageSourcePaths.accepts(file, source: source, environment: environment) {
                    pass.files.insert(file)
                    let modified = values.contentModificationDate ?? .distantPast
                    pass.fileStamps[file] = Self.fileStamp(for: file, size: values.fileSize, modified: modified, source: source)
                    if pass.latest == nil || modified > pass.latestDate { pass.latest = file; pass.latestDate = modified }
                }
            } catch { pass.incomplete = true }
        }
        let pending = pass.rootIndex < pass.roots.count
        // Keep the previous complete inventory until the replacement is complete. Inheritance
        // and duplicate selection must not be evaluated against a partial directory listing.
        if pending {
            var result = fileInventory[source] ?? UsageFileInventory(files: [], found: pass.found, incomplete: pass.incomplete, checked: .distantPast)
            result.pending = true; return result
        }
        let sortedFiles = pass.files.sorted { $0.path < $1.path }
        let previous = fileInventory[source]
        let sameMembership = previous?.files == sortedFiles
        let result = UsageFileInventory(
            files: sortedFiles,
            found: pass.found,
            incomplete: pass.incomplete,
            checked: .now,
            latest: pass.latest,
            revision: sameMembership ? (previous?.revision ?? UUID()) : UUID(),
            fileStamps: pass.fileStamps
        )
        // Only queue files that actually changed or appeared (instead of forcing a full rescan of all
        // unchanged files every 5 minutes). Companion-file sources still recheck on explicit manual refresh.
        var changedFiles = Set<URL>()
        let now = Date.now
        if let old = previous {
            for file in pass.files {
                let stamp = pass.fileStamps[file]
                if old.fileStamps[file] != stamp {
                    changedFiles.insert(file)
                } else if forceDiscovery {
                    // Guard against coarse filesystem timestamps on rapid test/live writes within the racy window.
                    if let modStr = stamp?.split(separator: "|").dropFirst().first,
                       let mod = Double(modStr),
                       abs(now.timeIntervalSince1970 - mod) < 3.0 || abs(old.checked.timeIntervalSince1970 - mod) < 2.0 {
                        changedFiles.insert(file)
                    }
                }
            }
        } else {
            changedFiles = pass.files
        }
        if replayPreparation[source]?.ready == true, !changedFiles.isEmpty {
            replayChangedFiles[source, default: []].formUnion(changedFiles)
        }
        if let old = previous, let remaining = remainingFiles[source] {
            if forceDiscovery && Self.hasCompanionFiles(source) {
                remainingFiles[source] = pass.files
            } else {
                let updated = remaining.union(changedFiles).union(pass.files.subtracting(old.files)).intersection(pass.files)
                remainingFiles[source] = updated
            }
        }
        discoveryPasses[source] = nil; fileInventory[source] = result
        return result
    }
}
