import AIBroDomain
import CryptoKit
import Foundation

struct UsageStoredRoot: Codable, Sendable {
    var id: UUID
    var source: UsageSource
    var name: String
    var sealedPath: Data
}

extension UsageMonitor {
    func configuredRoots(_ source: UsageSource) throws -> [URL] {
        var result = try UsageSourcePaths.roots(source, home: home, environment: environment)
        let saved = try database.read([UsageStoredRoot].self, table: "usage_settings", id: "roots") ?? []
        for entry in saved where entry.source == source {
            guard let key = configurationKey else { throw UsageReadError.storage }
            let data = try AES.GCM.open(AES.GCM.SealedBox(combined: entry.sealedPath), using: key)
            guard let path = String(data: data, encoding: .utf8), path.hasPrefix("/") else { throw UsageReadError.storage }
            result.append(URL(fileURLWithPath: path))
        }
        // Dedupe on the literal path. Never map these through standardizedFileURL: for a path that
        // exists it rewrites the real /private/var and /private/tmp prefixes to the /var and /tmp
        // symlinks, and checkPath then rejects the root as unsafe.
        var seen = Set<String>()
        return result
            .filter { seen.insert($0.path).inserted }
            .sorted { $0.path < $1.path }
    }

    public func addRoot(_ url: URL, source: UsageSource) throws -> UsageSnapshot {
        guard url.isFileURL, let key = configurationKey else { throw UsageReadError.storage }
        // Keep the literal path for checkPath; standardizing a real /private/... path would rewrite it
        // to the /var or /tmp symlink and be rejected as unsafe.
        let root = URL(fileURLWithPath: url.path)
        try UsageDatabase.checkPath(root)
        guard try root.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true,
              root.path != "/", root != home.standardizedFileURL else { throw UsageReadError.unsafePath }
        guard !["Documents", "Desktop", "Downloads"].map({ home.appendingPathComponent($0).standardizedFileURL }).contains(root) else {
            throw UsageReadError.unsafePath
        }
        var saved = try database.read([UsageStoredRoot].self, table: "usage_settings", id: "roots") ?? []
        resetDiscovery()
        try cancelHistoryRebuild()
        if try !configuredRoots(source).contains(root) {
            guard let sealed = try AES.GCM.seal(Data(root.path.utf8), using: key).combined else { throw UsageReadError.storage }
            saved.append(UsageStoredRoot(id: UUID(), source: source, name: String(root.lastPathComponent.prefix(160)), sealedPath: sealed))
            try database.save(saved, table: "usage_settings", id: "roots")
        }
        return try snapshot()
    }

    public func removeRoot(_ id: UUID) throws -> UsageSnapshot {
        resetDiscovery()
        try cancelHistoryRebuild()
        var saved = try database.read([UsageStoredRoot].self, table: "usage_settings", id: "roots") ?? []
        saved.removeAll { $0.id == id }
        try database.save(saved, table: "usage_settings", id: "roots")
        return try snapshot()
    }

    /// Explicit user action. Replay metadata, preserving history from files no longer available.
    public func reindex() async throws -> UsageSnapshot {
        guard !collectionInProgress else { throw UsageReadError.interrupted }
        resetDiscovery()
        try cancelHistoryRebuild()
        try UsageStorageMigration.removeCandidate(database.url.appendingPathExtension("rebuild"))
        var statuses = try snapshot().sources
        var rebuildSources: [UsageSource] = []
        for index in statuses.indices {
            let source = statuses[index].source
            let cutoff = try database.acceptedStart(source)
            let archived = try database.scalar("SELECT EXISTS(SELECT 1 FROM usage_rollups WHERE source=? AND bucket<?) OR EXISTS(SELECT 1 FROM usage_activity_rollups WHERE source=? AND bucket<?) OR EXISTS(SELECT 1 FROM usage_token_archive WHERE source=?)",
                [source.rawValue, String(cutoff), source.rawValue, String(cutoff), source.rawValue]) > 0
            statuses[index].enabled = statuses[index].enabled && archived
            if statuses[index].enabled { rebuildSources.append(source) }
        }
        if !rebuildSources.isEmpty {
            let rebuild = try UsageMonitor(rebuilding: database.url.appendingPathExtension("rebuild"), toolHome: home, environment: environment, configurationKey: configurationKey)
            try await rebuild.prepareHistoryRebuild(statuses: statuses,
                roots: database.read([UsageStoredRoot].self, table: "usage_settings", id: "roots") ?? [])
            try database.save(rebuildSources, table: "usage_settings", id: "history-rebuild-sources")
            historySources = rebuildSources; historyRebuild = rebuild
        }
        replayIndexes = [:]; replayHeaders = [:]; codexCopySelections = [:]
        persistedReplayHeaders = [:]; replayHeadersDirty = false
        try database.execute("DELETE FROM usage_settings WHERE id='replay-headers-v1'")
        try database.execute("DELETE FROM usage_cursors")
        database.clearColdCursors()
        return try snapshot()
    }
}
