import AppKit
import Darwin
import Foundation

extension SafeDirectorySweeper {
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

    internal static func appendElectronUpdaterResiduals(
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

    internal static func appendShipItResiduals(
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

    internal static func appendStaleDirectRegularFiles(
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

    internal static func appendPartitionCaches(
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

    internal static func planPlaywrightOldVersions(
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

    internal static func planPuppeteerOldVersions(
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

    internal static func planClaudeOldVersionBinaries(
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

    internal static func planIDEStaleExtensionVersions(
        homeDirectory: URL,
        runningBundleIDs: Set<String>,
        cutoff: Date,
        into targets: inout [Target],
        isCancelled: (() -> Bool)?
    ) {
        let runningLower = Set(runningBundleIDs.map { $0.lowercased() })

        for ide in AIEcosystemCatalog.ideExtensionRelativeRoots {
            if isCancelled?() == true { return }
            let ideBundles = Set(ide.bundleIDs.map { $0.lowercased() })
            guard ideBundles.isDisjoint(with: runningLower) else { continue }

            let extRoot = homeDirectory.appendingPathComponent(ide.relativePath, isDirectory: true)
            guard let canonicalRoot = verifiedCanonicalDirectory(extRoot),
                  let entries = try? FileManager.default.contentsOfDirectory(
                      at: canonicalRoot,
                      includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey],
                      options: [.skipsSubdirectoryDescendants]
                  ) else {
                continue
            }

            let protectedNames = parseProtectedExtensionFolderNames(in: canonicalRoot)
            var grouped: [String: [(url: URL, folderName: String, version: String, modified: Date)]] = [:]

            for entry in entries {
                if isCancelled?() == true { return }
                let folderName = entry.lastPathComponent
                if folderName.hasPrefix(".") { continue }
                guard let vals = try? entry.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey]),
                      vals.isSymbolicLink != true,
                      vals.isDirectory == true,
                      let parsed = parseIDEExtensionFolderName(folderName) else {
                    continue
                }
                let canonicalEntry = entry.resolvingSymlinksInPath().standardizedFileURL
                guard isStrictlyInside(canonicalEntry, base: canonicalRoot) else { continue }
                grouped[parsed.groupKey, default: []].append((
                    canonicalEntry,
                    folderName,
                    parsed.version,
                    vals.contentModificationDate ?? .distantPast
                ))
            }

            for (_, candidates) in grouped where candidates.count >= 2 {
                let sorted = candidates.sorted { lhs, rhs in
                    let lhsNorm = EnvironmentUpdateAlgorithms.normalizeVersion(lhs.version)
                    let rhsNorm = EnvironmentUpdateAlgorithms.normalizeVersion(rhs.version)
                    if lhsNorm != rhsNorm {
                        return EnvironmentUpdateAlgorithms.isUpdateAvailable(installed: rhsNorm, candidate: lhsNorm)
                    }
                    return lhs.modified > rhs.modified
                }

                // Always preserve index 0 (highest SemVer) AND every folder referenced in `extensions.json`.
                for older in sorted.dropFirst() {
                    if isCancelled?() == true { return }
                    if protectedNames.contains(older.folderName.lowercased()) { continue }
                    guard let bytes = inspectAtomicDirectoryIfFullyStale(
                        older.url,
                        allowedBase: canonicalRoot,
                        cutoff: cutoff,
                        priorityProbeSubpaths: ["package.json", "out", "dist"],
                        isCancelled: isCancelled
                    ) else {
                        continue
                    }
                    targets.append(Target(url: older.url, baseDirectory: canonicalRoot, bytes: bytes))
                }
            }
        }
    }

    private static func parseProtectedExtensionFolderNames(in extensionsRoot: URL) -> Set<String> {
        let manifestURL = extensionsRoot.appendingPathComponent("extensions.json", isDirectory: false)
        guard let data = try? Data(contentsOf: manifestURL),
              let array = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            return []
        }
        var protected: Set<String> = []
        for entry in array {
            if let rel = entry["relativeLocation"] as? String, !rel.isEmpty {
                protected.insert(URL(fileURLWithPath: rel).lastPathComponent.lowercased())
            }
            if let loc = entry["location"] as? [String: Any] {
                if let path = loc["path"] as? String, !path.isEmpty {
                    protected.insert(URL(fileURLWithPath: path).lastPathComponent.lowercased())
                }
                if let relPath = loc["relativePath"] as? String, !relPath.isEmpty {
                    protected.insert(URL(fileURLWithPath: relPath).lastPathComponent.lowercased())
                }
            }
            if let ident = entry["identifier"] as? [String: Any],
               let extID = ident["id"] as? String,
               let ver = entry["version"] as? String,
               !extID.isEmpty, !ver.isEmpty {
                protected.insert("\(extID)-\(ver)".lowercased())
            }
        }
        return protected
    }

    internal static func parseIDEExtensionFolderName(_ folderName: String) -> (groupKey: String, version: String)? {
        let parts = folderName.split(separator: "-", omittingEmptySubsequences: false).map(String.init)
        guard parts.count >= 2 else { return nil }
        var versionIndex: Int?
        for idx in 1..<parts.count {
            let token = parts[idx]
            if let first = token.first, first.isNumber, token.contains(".") {
                versionIndex = idx
                break
            }
        }
        guard let vIdx = versionIndex else { return nil }
        let extPrefix = parts[..<vIdx].joined(separator: "-").lowercased()
        guard !extPrefix.isEmpty, extPrefix.contains(".") else { return nil }
        let version = parts[vIdx]
        let platformSuffix = vIdx + 1 < parts.count ? parts[(vIdx + 1)...].joined(separator: "-").lowercased() : ""
        let groupKey = platformSuffix.isEmpty ? extPrefix : "\(extPrefix)::\(platformSuffix)"
        return (groupKey, version)
    }

    /// Recursively collects regular files older than `cutoff` inside `leafDirectory` (never deletes `leafDirectory` itself).
    internal static func appendStaleFilesRecursively(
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

    internal static func appendMatchingStaleFilesRecursively(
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

    internal static func planUvCache(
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

    internal static func planYarnCache(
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
    internal static func appendStaleAtomicDirectories(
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
    internal static func inspectAtomicDirectoryIfFullyStale(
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
    internal static func pruneEmptyDirectories(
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
            _ = Darwin.rmdir(canonicalDir.path)
        }
    }

    /// Process-local comparison only. Include inode and nanosecond change time, so restoring
    /// a file's size and mtime cannot make a replacement pass a previous confirmation.
    static func identity(of url: URL, cancelled: (() -> Bool)? = nil) -> Int? {
        var pending = [url.path]
        var count = 0
        var hasher = Hasher()
        while let path = pending.popLast() {
            count += 1
            var info = stat()
            guard count <= maxScanEntriesPerRoot, cancelled?() != true,
                  lstat(path, &info) == 0 else { return nil }
            hasher.combine(path)
            hasher.combine(info.st_dev)
            hasher.combine(info.st_ino)
            hasher.combine(info.st_size)
            hasher.combine(info.st_mode)
            hasher.combine(info.st_mtimespec.tv_sec)
            hasher.combine(info.st_mtimespec.tv_nsec)
            hasher.combine(info.st_ctimespec.tv_sec)
            hasher.combine(info.st_ctimespec.tv_nsec)
            switch info.st_mode & S_IFMT {
            case S_IFDIR:
                guard let entries = try? FileManager.default.contentsOfDirectory(atPath: path),
                      entries.count + count + pending.count <= maxScanEntriesPerRoot else { return nil }
                pending.append(contentsOf: entries.sorted().map { (path as NSString).appendingPathComponent($0) })
            case S_IFREG: break
            default: return nil
            }
        }
        return hasher.finalize()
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

