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
}

/// Actor-owned continuation. A budget boundary does not discard the directory cursor.
final class UsageDiscoveryPass {
    let roots: [URL]
    var rootIndex = 0
    var iterator: FileManager.DirectoryEnumerator?
    var files = Set<URL>()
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
                        continue
                    }
                    do {
                        try UsageDatabase.checkPath(file)
                        let values = try file.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey])
                        if values.isDirectory == true { full = true; continue }
                        if values.isSymbolicLink == true { full = true; continue }
                        if values.isRegularFile == true, source == .antigravity ? file.pathExtension == "db" : UsageSourcePaths.accepts(file, source: source) {
                            files.insert(file); cached.latest = file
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
        var visited = 0
        while pass.rootIndex < pass.roots.count {
            try Task.checkCancellation()
            if visited >= entryBudget || DispatchTime.now().uptimeNanoseconds >= deadline { break }
            if pass.iterator == nil {
                let root = pass.roots[pass.rootIndex]
                guard FileManager.default.fileExists(atPath: root.path) else { pass.rootIndex += 1; continue }
                do {
                    try UsageDatabase.checkPath(root)
                    pass.found = true
                    pass.iterator = FileManager.default.enumerator(at: root,
                        includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey],
                        options: antiGravity ? [.skipsSubdirectoryDescendants, .skipsHiddenFiles] : [],
                        errorHandler: { [weak pass] _, _ in pass?.incomplete = true; return true })
                } catch { pass.incomplete = true }
                guard pass.iterator != nil else { pass.incomplete = true; pass.rootIndex += 1; continue }
            }
            guard let file = pass.iterator?.nextObject() as? URL else { pass.iterator = nil; pass.rootIndex += 1; continue }
            visited += 1; discoveryEntries += 1
            do {
                let values = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey])
                if values.isSymbolicLink == true { pass.iterator?.skipDescendants(); pass.incomplete = true; continue }
                if antiGravity, file.pathExtension == "pb" { pass.incomplete = true; continue }
                if values.isRegularFile == true, antiGravity ? file.pathExtension == "db" : UsageSourcePaths.accepts(file, source: source) {
                    pass.files.insert(file)
                    let modified = values.contentModificationDate ?? .distantPast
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
        let result = UsageFileInventory(files: pass.files.sorted { $0.path < $1.path }, found: pass.found,
            incomplete: pass.incomplete, checked: .now, latest: pass.latest)
        // A complete reconciliation must also detect missed edits to existing headers
        // when new files appeared. An unfinished preparation keeps its forward progress.
        if replayPreparation[source]?.ready == true {
            replayChangedFiles[source, default: []].formUnion(pass.files)
        }
        if let old = fileInventory[source], let remaining = remainingFiles[source] {
            // A completed periodic reconciliation checks every retained file once;
            // ordinary polls afterwards visit only changed/pending files and the latest log.
            remainingFiles[source] = remaining.isEmpty ? pass.files :
                remaining.union(pass.files.subtracting(old.files)).intersection(pass.files)
        }
        discoveryPasses[source] = nil; fileInventory[source] = result
        return result
    }
}
