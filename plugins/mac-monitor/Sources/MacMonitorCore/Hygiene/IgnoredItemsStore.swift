import Foundation

// MARK: - Persistent Whitelist / Ignore Store for Tier-2 Storage & Model Governance (Mole `--whitelist` GUI Equivalent)

public final class IgnoredItemsStore: @unchecked Sendable {
    private let lock = NSLock()
    private var fileURL: URL?
    private var ignored: Set<String> = []
    private var canSave = true

    public init(fileURL: URL? = nil) {
        if let fileURL { load(fileURL) }
    }

    public func configureDataDirectory(_ path: String?) {
        guard let path = path?.trimmingCharacters(in: .whitespacesAndNewlines), !path.isEmpty else { return }
        let url = URL(fileURLWithPath: path, isDirectory: true).appendingPathComponent("ignored-storage-items.json")
        lock.withLock { load(url) }
    }

    public func ignoredIDs() -> Set<String> { lock.withLock { ignored } }

    @discardableResult
    public func ignore(_ itemID: String) -> Bool {
        let clean = itemID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return false }
        return lock.withLock { save(ignored.union([clean])) }
    }

    @discardableResult
    public func resetAll() -> Bool { lock.withLock { save([]) } }

    private func load(_ url: URL) {
        fileURL = url
        ignored = []
        do {
            ignored = Set(try JSONDecoder().decode([String].self, from: Data(contentsOf: url)))
            canSave = true
        } catch {
            canSave = (error as? CocoaError)?.code == .fileReadNoSuchFile
        }
    }

    private func save(_ next: Set<String>) -> Bool {
        guard canSave else { return false }
        guard next != ignored else { return true }
        if let url = fileURL {
            do {
                let data = try JSONEncoder().encode(next.sorted())
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: url, options: .atomic)
            } catch { return false }
        }
        ignored = next
        return true
    }
}
