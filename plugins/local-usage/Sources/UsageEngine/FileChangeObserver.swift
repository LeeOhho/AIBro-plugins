import CoreServices
import Foundation

/// Recursive filesystem events, not repeated scans of the user's tool directories.
public struct FileChanges: Sendable {
    public var paths: Set<String>
    public var requiresFullScan: Bool
    public init(paths: Set<String> = [], requiresFullScan: Bool = false) {
        self.paths = paths; self.requiresFullScan = requiresFullScan
    }
}

public final class FileChangeObserver: @unchecked Sendable {
    private let lock = NSLock()
    private var stream: FSEventStreamRef?
    private let callback: FileChangeCallback

    public init(paths: [String], onChange: @escaping @Sendable (FileChanges) -> Void) {
        callback = FileChangeCallback(onChange: onChange)
        guard !paths.isEmpty else { return }
        // The stream owns its callback context until native queued delivery is
        // finished. It must not keep an unretained pointer to this observer.
        var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(callback).toOpaque(),
            retain: { pointer in
                guard let pointer else { return nil }
                return UnsafeRawPointer(Unmanaged<FileChangeCallback>.fromOpaque(pointer).retain().toOpaque())
            }, release: { pointer in
                guard let pointer else { return }
                Unmanaged<FileChangeCallback>.fromOpaque(pointer).release()
            }, copyDescription: nil)
        stream = FSEventStreamCreate(nil, { _, info, count, rawPaths, flags, _ in
            guard let info else { return }
            let paths = unsafeBitCast(rawPaths, to: NSArray.self) as? [String] ?? []
            let lost = FSEventStreamEventFlags(kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagUserDropped |
                kFSEventStreamEventFlagKernelDropped | kFSEventStreamEventFlagEventIdsWrapped | kFSEventStreamEventFlagRootChanged)
            let full = paths.isEmpty || paths.count > 1024 || (0..<count).contains { flags[$0] & lost != 0 }
            Unmanaged<FileChangeCallback>.fromOpaque(info).takeUnretainedValue()
                .deliver(FileChanges(paths: full ? [] : Set(paths), requiresFullScan: full))
        }, &context, paths as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.6,
            FSEventStreamCreateFlags(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagWatchRoot | kFSEventStreamCreateFlagUseCFTypes))
        if let stream {
            FSEventStreamSetDispatchQueue(stream, .main)
            if !FSEventStreamStart(stream) {
                callback.cancel()
                FSEventStreamInvalidate(stream); FSEventStreamRelease(stream); self.stream = nil
            }
        }
    }
    public var isWatching: Bool { lock.withLock { stream != nil } }
    public func stop() {
        callback.cancel()
        let stream = lock.withLock {
            let value = self.stream
            self.stream = nil
            return value
        }
        if let stream {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
        }
    }
    deinit { stop() }
}

private final class FileChangeCallback: @unchecked Sendable {
    private let lock = NSLock()
    private var onChange: (@Sendable (FileChanges) -> Void)?
    init(onChange: @escaping @Sendable (FileChanges) -> Void) { self.onChange = onChange }
    func deliver(_ changes: FileChanges) {
        let action = lock.withLock { onChange }
        action?(changes)
    }
    func cancel() {
        let previous = lock.withLock {
            let action = onChange
            onChange = nil
            return action
        }
        // Client capture destructors may reenter stop; release outside the lock.
        withExtendedLifetime(previous) {}
    }
}
