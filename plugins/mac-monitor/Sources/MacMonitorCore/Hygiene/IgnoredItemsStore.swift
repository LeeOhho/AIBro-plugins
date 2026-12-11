import Foundation

// MARK: - Persistent Whitelist / Ignore Store for Tier-2 Storage & Model Governance (Mole `--whitelist` GUI Equivalent)

public final class IgnoredItemsStore: @unchecked Sendable {
    private let lock = NSLock()
    private var fileURL: URL?
    private var ignored: Set<String> = []

    public init(fileURL: URL? = nil) {
        self.fileURL = fileURL
        if let fileURL {
            loadFromDisk(url: fileURL)
        }
    }

    public func configureDataDirectory(_ path: String?) {
        guard let trimmed = path?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return
        }
        let url = URL(fileURLWithPath: trimmed, isDirectory: true)
            .appendingPathComponent("ignored-storage-items.json", isDirectory: false)
        lock.withLock { self.fileURL = url }
        loadFromDisk(url: url)
    }

    public func ignoredIDs() -> Set<String> {
        lock.withLock { ignored }
    }

    public func ignore(_ itemID: String) {
        let clean = itemID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        let changed = lock.withLock { ignored.insert(clean).inserted }
        if changed { persist() }
    }

    public func resetAll() {
        let hadItems = lock.withLock { () -> Bool in
            let nonEmpty = !ignored.isEmpty
            ignored.removeAll()
            return nonEmpty
        }
        if hadItems { persist() }
    }

    private func loadFromDisk(url: URL) {
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode([String].self, from: data) else {
            return
        }
        lock.withLock {
            ignored.formUnion(decoded)
        }
    }

    private func persist() {
        let (url, snapshot) = lock.withLock { (fileURL, Array(ignored).sorted()) }
        guard let url else { return }
        if snapshot.isEmpty {
            try? FileManager.default.removeItem(at: url)
            return
        }
        if let data = try? JSONEncoder().encode(snapshot) {
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: url, options: .atomic)
        }
    }
}
