import AIBroDomain
import CryptoKit
import Foundation

struct UsageReplayPlan: Sendable {
    var skip: Int?
    var fingerprint: String
}

struct UsageReplayDependency {
    var parents: [URL]
    var born: Date
}

struct UsageReplayToken {
    var fingerprint: String
    var time: Date
}
struct UsageReplayCache {
    var fingerprint = ""
    var observedSize: UInt64 = 0
    var offset: UInt64 = 0
    var boundary = ""
    var tokens: [UsageReplayToken] = []
    var skippingLine = false
    var recordCount = 0
}

struct UsageReplayHeader {
    var fingerprint: String
    var metadata: [String: Any]
}

/// Compact Codable projection of `UsageReplayHeader` persisted across plugin restarts
/// so unchanged Codex/DSH files do not need to be re-opened or decompressed on every launch.
struct PersistedReplayHeader: Codable, Sendable {
    var fingerprint: String
    var id: String
    var timestamp: String?
    var forkedFromID: String?
    var parentThreadID: String?
    var parentSession: String?
    var seedLength: Int?
    var pageStart: Int64?

    init?(fingerprint: String, metadata: [String: Any]) {
        guard let id = UsageValue.string(metadata["id"]) else { return nil }
        self.fingerprint = fingerprint
        self.id = id
        self.timestamp = UsageValue.string(metadata["timestamp"])
        self.forkedFromID = UsageValue.string(metadata["forked_from_id"])
        self.parentThreadID = UsageValue.string(metadata["parent_thread_id"])
        self.parentSession = UsageValue.string(metadata["parentSession"])
        self.seedLength = metadata["seedLength"] as? Int
        self.pageStart = (metadata["page_start"] as? NSNumber)?.int64Value
    }

    func toMetadata() -> [String: Any] {
        var out: [String: Any] = ["id": id]
        if let timestamp { out["timestamp"] = timestamp }
        if let forkedFromID { out["forked_from_id"] = forkedFromID }
        if let parentThreadID { out["parent_thread_id"] = parentThreadID }
        if let parentSession { out["parentSession"] = parentSession }
        if let seedLength { out["seedLength"] = seedLength }
        if let pageStart { out["page_start"] = pageStart }
        return out
    }
}

final class UsageReplayPreparation {
    var revision: UUID?
    var files: [URL]
    var knownFiles: Set<URL>
    var queued: Set<URL>
    var index = 0
    var ready = false
    var headers: [URL: [String: Any]] = [:]
    var identities: [String: URL] = [:]
    init(files: [URL], revision: UUID?) {
        self.files = files; self.revision = revision; knownFiles = Set(files); queued = Set(files)
    }
}

enum UsageReplay {
    /// Find a copied prefix that ends at the parent's snapshot boundary.
    /// The Z-array compares accounting fingerprints, never stores conversation content.
    static func inheritedPrefix(child: [String], parent: [String]) -> Int {
        guard !child.isEmpty, !parent.isEmpty else { return 0 }
        let values = child + ["replay-boundary"] + parent
        var z = [Int](repeating: 0, count: values.count)
        var left = 0, right = 0, complete = 0, partial = 0
        for index in 1..<values.count {
            if index <= right { z[index] = min(right - index + 1, z[index - left]) }
            while index + z[index] < values.count, values[z[index]] == values[index + z[index]] { z[index] += 1 }
            if index + z[index] - 1 > right { left = index; right = index + z[index] - 1 }
            if index > child.count {
                let count = min(child.count, z[index])
                if index + count == values.count { complete = max(complete, count) }
                if count == child.count { partial = count }
            }
        }
        return max(complete, partial)
    }
}

extension UsageMonitor {
    private func loadPersistedReplayHeadersIfNeeded() {
        guard !loadedPersistedReplayHeaders else { return }
        loadedPersistedReplayHeaders = true
        persistedReplayHeaders = (try? database.read([String: PersistedReplayHeader].self, table: "usage_settings", id: "replay-headers-v1")) ?? [:]
    }

    private func savePersistedReplayHeadersIfDirty() {
        guard replayHeadersDirty else { return }
        replayHeadersDirty = false
        // Bound persisted cache size to keep SQLite compact even on huge historical workspaces.
        if persistedReplayHeaders.count > 8_192 {
            persistedReplayHeaders = Dictionary(uniqueKeysWithValues: persistedReplayHeaders.prefix(4_096).map { ($0.key, $0.value) })
        }
        try? database.save(persistedReplayHeaders, table: "usage_settings", id: "replay-headers-v1")
    }

    func prepareReplay(_ files: [URL], source: UsageSource, deadline: UInt64 = .max, inventoryRevision: UUID? = nil, entryBudget: Int = .max) throws -> Bool {
        guard source == .codex || source == .dsh else { return true }
        let interval = InfrastructurePerformance.begin("UsageReplayPrepare")
        defer { InfrastructurePerformance.end("UsageReplayPrepare", interval) }
        loadPersistedReplayHeadersIfNeeded()

        let preparation: UsageReplayPreparation
        let present = Set(files)
        let changed = replayChangedFiles.removeValue(forKey: source) ?? []
        if let existing = replayPreparation[source], inventoryRevision != nil {
            let added = present.subtracting(existing.knownFiles)
            let removed = existing.knownFiles.subtracting(present)
            let fullValidation = existing.ready && existing.revision != inventoryRevision && added.isEmpty && removed.isEmpty
            let refresh = (fullValidation ? present : added.union(changed)).intersection(present)
            if existing.ready && refresh.isEmpty && removed.isEmpty { return true }
            for file in removed {
                existing.headers[file] = nil; replayHeaders[file] = nil; replayIndexes[file] = nil
                dshUnreadable.remove(file)
                let pKey = usageHash("rh|" + source.rawValue + "|" + file.path)
                if persistedReplayHeaders.removeValue(forKey: pKey) != nil { replayHeadersDirty = true }
            }
            for file in refresh.sorted(by: { $0.path < $1.path }) where !existing.queued.contains(file) {
                existing.files.append(file); existing.queued.insert(file)
            }
            existing.knownFiles = present; existing.revision = inventoryRevision; existing.ready = false
            preparation = existing
        } else {
            if source == .codex { replayIndexes = replayIndexes.filter { present.contains($0.key) } }
            for old in replayPreparation[source]?.knownFiles ?? [] where !present.contains(old) { replayHeaders[old] = nil }
            preparation = UsageReplayPreparation(files: files, revision: inventoryRevision)
            replayPreparation[source] = preparation
        }
        var headers = preparation.headers, identities = preparation.identities
        defer {
            preparation.headers = headers
            preparation.identities = identities
            savePersistedReplayHeadersIfDirty()
        }
        var visited = 0
        while preparation.index < preparation.files.count {
            try Task.checkCancellation()
            if visited >= entryBudget || DispatchTime.now().uptimeNanoseconds >= deadline { return false }
            let file = preparation.files[preparation.index]
            preparation.index += 1; preparation.queued.remove(file); visited += 1
            guard present.contains(file) else { continue }
            headers[file] = nil
            dshUnreadable.remove(file)
            try Task.checkCancellation()
            do {
                let fingerprint = try usageFingerprint(file)
                if let cached = replayHeaders[file], cached.fingerprint == fingerprint {
                    let metadata = cached.metadata
                    if let id = UsageValue.string(metadata["id"]) {
                        headers[file] = metadata; identities[id] = file
                        if source == .dsh, let parent = UsageValue.string(metadata["parentSession"]), let seed = metadata["seedLength"] as? Int, seed >= 0 {
                            dshParents[usageHash(id)] = (usageHash(parent), seed)
                        }
                    }
                    continue
                }
                let pKey = usageHash("rh|" + source.rawValue + "|" + file.path)
                if let saved = persistedReplayHeaders[pKey], saved.fingerprint == fingerprint {
                    let metadata = saved.toMetadata()
                    replayHeaders[file] = UsageReplayHeader(fingerprint: fingerprint, metadata: metadata)
                    headers[file] = metadata; identities[saved.id] = file
                    if source == .dsh, let parent = saved.parentSession, let seed = saved.seedLength, seed >= 0 {
                        dshParents[usageHash(saved.id)] = (usageHash(parent), seed)
                    }
                    continue
                }
                var object: [String: Any]
                var decoded: Data?
                if file.pathExtension == "zstd" {
                    let data = try UsageZstandard.decode(file)
                    decoded = data
                    guard let first = data.split(separator: 10).first,
                          let value = try JSONSerialization.jsonObject(with: Data(first)) as? [String: Any] else { continue }
                    object = value
                } else {
                    try UsageDatabase.checkPath(file)
                    let handle = try UsageDatabase.inputHandle(file, pathChecked: true)
                    defer { try? handle.close() }
                    let first = (try handle.read(upToCount: 65_536) ?? Data()).split(separator: 10).first ?? Data.SubSequence()
                    guard let value = try JSONSerialization.jsonObject(with: Data(first)) as? [String: Any] else { continue }
                    object = value
                }
                if source == .dsh { object = try UsageDSHFormat.replayHeader(object, file: file, decoded: decoded) }
                var metadata = source == .codex ? object["payload"] as? [String: Any] ?? [:] : object
                if metadata["timestamp"] == nil { metadata["timestamp"] = object["timestamp"] }
                guard let id = UsageValue.string(metadata["id"]) else { continue }
                // Cache only the identity and inheritance metadata used below, never the header body.
                let keys = ["id", "timestamp", "forked_from_id", "parent_thread_id", "parentSession", "seedLength"]
                var safe = metadata.filter { keys.contains($0.key) }
                if source == .codex, let ordinal = try UsageCodexMetadata.pageStartOrdinal(metadata) {
                    safe["page_start"] = ordinal
                }
                if let parent = UsageValue.at(metadata, "source.subagent.thread_spawn.parent_thread_id") {
                    safe["parent_thread_id"] = safe["parent_thread_id"] ?? parent
                }
                metadata = safe
                replayHeaders[file] = UsageReplayHeader(fingerprint: fingerprint, metadata: metadata)
                if let persisted = PersistedReplayHeader(fingerprint: fingerprint, metadata: metadata) {
                    persistedReplayHeaders[pKey] = persisted
                    replayHeadersDirty = true
                }
                headers[file] = metadata; identities[id] = file
                if source == .dsh, let parent = UsageValue.string(metadata["parentSession"]), let seed = metadata["seedLength"] as? Int, seed >= 0 {
                    dshParents[usageHash(id)] = (usageHash(parent), seed)
                }
            } catch is CancellationError { throw CancellationError() }
            catch {
                if source == .dsh { dshUnreadable.insert(file) }
                continue // The normal reader reports malformed/inaccessible files with its source status.
            }
        }
        preparation.files = []; preparation.index = 0; preparation.queued = []
        identities = [:]
        for file in files {
            if let id = UsageValue.string(headers[file]?["id"]) { identities[id] = file }
        }
        if source == .dsh {
            try selectDSHGenerations(headers)
            dshParents = [:]
            for (file, metadata) in headers where !dshIgnored.contains(file) {
                if let id = UsageValue.string(metadata["id"]), let parent = UsageValue.string(metadata["parentSession"]), let seed = metadata["seedLength"] as? Int, seed >= 0 {
                    dshParents[usageHash(id)] = (usageHash(parent), seed)
                }
            }
            preparation.ready = true
            return true
        }
        codexReplay = [:]; replayParents = [:]; codexCopies = [:]; codexIgnored = []
        let threads = Dictionary(grouping: files.filter { headers[$0] != nil }) { UsageValue.string(headers[$0]?["id"])! }
        let groups = Dictionary(grouping: files.filter { headers[$0] != nil }) {
            UsageValue.string(headers[$0]?["id"])! + "|" + (headers[$0]?["page_start"].map { "page:\($0)" } ?? "root")
        }
        for group in groups.values {
            for file in group { codexCopies[file] = group }
        }
        func parentID(_ header: [String: Any]) -> String? {
            UsageValue.string(header["forked_from_id"] ?? header["parent_thread_id"] ??
                UsageValue.at(header, "source.subagent.thread_spawn.parent_thread_id"))
        }
        for (file, header) in headers {
            guard let parentID = parentID(header) else { continue }
            guard let parents = threads[parentID], !parents.contains(file),
                  let born = try? UsageValue.date(header["timestamp"]) else {
                codexReplay[file] = UsageReplayPlan(skip: nil, fingerprint: "unresolved"); continue
            }
            replayParents[file] = UsageReplayDependency(parents: parents.sorted {
                let a = (headers[$0]?["page_start"] as? NSNumber)?.int64Value ?? -1
                let b = (headers[$1]?["page_start"] as? NSNumber)?.int64Value ?? -1
                return a == b ? $0.path < $1.path : a < b
            }, born: born)
        }
        preparation.ready = true
        return true
    }

    /// A child waits for a verified inherited prefix, without blocking all other tools and files.
    func resolveReplay(_ file: URL, budget: inout Int) throws -> Bool {
        guard let selected = try preferredCopy(file, budget: &budget) else { return false }
        if selected != file { return true }
        guard let dependency = replayParents[file] else { return true }
        var parent: [UsageReplayToken] = [], visited = Set<URL>()
        for page in dependency.parents {
            guard let parentFile = try preferredCopy(page, budget: &budget) else { return false }
            guard visited.insert(parentFile).inserted else { continue }
            guard let tokens = try replayTokens(parentFile, budget: &budget) else { return false }
            parent.append(contentsOf: tokens)
        }
        guard let child = try replayTokens(file, budget: &budget) else { return false }
        let boundary = parent.filter { $0.time <= dependency.born }
        let skip = UsageReplay.inheritedPrefix(child: child.map(\.fingerprint), parent: boundary.map(\.fingerprint))
        codexReplay[file] = UsageReplayPlan(skip: skip, fingerprint: usageHash("\(skip)|" + (boundary.last?.fingerprint ?? "")))
        return true
    }

    private func preferredCopy(_ file: URL, budget: inout Int) throws -> URL? {
        guard let copies = codexCopies[file] else { return file }
        if copies.count > 1 {
            for candidate in copies {
                guard try replayTokens(candidate, budget: &budget) != nil else { return nil }
            }
        }
        // Compare logical record coverage, not bytes: embedded images can make a short copy much larger.
        let selected = copies.count == 1 ? copies[0] : copies.max {
            let a = replayIndexes[$0]!.recordCount, b = replayIndexes[$1]!.recordCount
            return a == b ? $0.path > $1.path : a < b
        }!
        codexIgnored.formUnion(copies.filter { $0 != selected })
        if codexCopySelections[selected] != copies {
            try database.selectCodexCopy(copies: copies, selected: selected)
            codexCopySelections = codexCopySelections.filter { !copies.contains($0.key) }
            codexCopySelections[selected] = copies
        }
        return selected
    }

    private func replayTokens(_ file: URL, budget: inout Int) throws -> [UsageReplayToken]? {
        let fingerprint = try usageFingerprint(file)
        let size = (try FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.uint64Value ?? 0
        if let cached = replayIndexes[file], cached.fingerprint == fingerprint, cached.offset == size { return cached.tokens }
        try UsageDatabase.checkPath(file)
        let handle = try UsageDatabase.inputHandle(file, pathChecked: true)
        defer { try? handle.close() }
        var cache = replayIndexes[file] ?? UsageReplayCache()
        func boundary(_ offset: UInt64) throws -> String {
            let length = min(offset, 256)
            try handle.seek(toOffset: offset - length)
            return usageHashData(try handle.read(upToCount: Int(length)) ?? Data())
        }
        let replaced = cache.fingerprint != fingerprint && cache.observedSize >= size
        if cache.offset > 0, try (replaced || cache.offset > size || cache.fingerprint.split(separator: "|").first != fingerprint.split(separator: "|").first ||
            boundary(cache.offset) != cache.boundary) { cache = UsageReplayCache() }
        try handle.seek(toOffset: cache.offset)
        var pending = Data(), result = cache.tokens
        let allowlistedFields: Set<String> = [
            "input_tokens", "output_tokens", "cached_input_tokens",
            "cache_write_input_tokens", "reasoning_output_tokens", "total_tokens",
        ]
        while budget > 0, let block = try handle.read(upToCount: min(budget, 4 * 1_024 * 1_024)), !block.isEmpty {
            try Task.checkCancellation()
            budget -= block.count
            if pending.isEmpty { pending = block } else { pending.append(block) }
            var start = UsageJSONLines.forEachLine(in: pending) { lineBytes in
                if lineBytes.count > 0 || cache.skippingLine { cache.recordCount += 1 }
                if cache.skippingLine { cache.skippingLine = false; return }
                guard let object = UsageCodexMetadata.decodeReplayTokenCount(lineBytes),
                      let payload = object["payload"] as? [String: Any],
                      let info = payload["info"] as? [String: Any],
                      info["total_token_usage"] is [String: Any],
                      let time = try? UsageValue.date(object["timestamp"]) else { return }
                // Only allowlisted counter fields participate. Outer timestamps can change when replayed.
                var accounting: [String: Any] = [:]
                for key in ["total_token_usage", "last_token_usage"] {
                    if let raw = info[key] as? [String: Any] {
                        accounting[key] = raw.filter { allowlistedFields.contains($0.key) }
                    }
                }
                if let bytes = try? JSONSerialization.data(withJSONObject: accounting, options: [.sortedKeys]) {
                    result.append(UsageReplayToken(fingerprint: usageHashData(bytes), time: time))
                }
            }
            if start < pending.count {
                let tailSkip = pending.withUnsafeBytes { buf -> Bool in
                    let tail = UnsafeRawBufferPointer(rebasing: buf[start..<buf.count])
                    return cache.skippingLine || UsageCodexMetadata.ignores(tail)
                }
                if tailSkip {
                    cache.skippingLine = true
                    start = pending.count
                }
            }
            pending = start == pending.count ? Data() : pending.subdata(in: start..<pending.endIndex)
            cache.offset += UInt64(start)
            guard pending.count <= 8 * 1_024 * 1_024 else { throw UsageReadError.budget }
        }
        guard try usageFingerprint(file) == fingerprint else { return nil }
        cache.observedSize = size
        cache.fingerprint = fingerprint; cache.tokens = result; cache.boundary = try boundary(cache.offset)
        replayIndexes[file] = cache
        return cache.offset == size ? result : nil
    }

    nonisolated static func canonicalizeDSH(_ object: [String: Any], cursor: UsageLogCursor, dshParents: [String: (String, Int)], result: inout UsageDecoded) throws {
        guard let sequence = object["seq"] as? Int, sequence >= 0 else { return }
        var owner = cursor.session, seen = Set<String>()
        while let (parent, seed) = dshParents[owner], sequence < seed {
            guard seen.insert(owner).inserted else { throw UsageReadError.incompatible }
            owner = parent
        }
        for index in result.records.indices {
            let record = result.records[index]
            let t = record.tokens
            // Divergent inherited metadata must not suppress either branch; identical copies share one identity.
            result.records[index].eventID = usageHash("\(owner)|\(sequence)|\(record.model)|\(t.input)|\(t.output)|\(t.cacheRead)|\(t.cacheWrite)|\(t.reasoning ?? -1)")
            result.records[index].session = owner
        }
        for index in result.activities.indices {
            result.activities[index].id = usageHash("\(owner)|\(sequence)|\(result.activities[index].role.rawValue)|\(result.activities[index].date.timeIntervalSince1970)")
            result.activities[index].session = owner
        }
    }

    func canonicalizeDSH(_ object: [String: Any], cursor: UsageLogCursor, result: inout UsageDecoded) throws {
        try Self.canonicalizeDSH(object, cursor: cursor, dshParents: dshParents, result: &result)
    }
}
