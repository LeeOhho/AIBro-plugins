import CoreServices
import Foundation
import IOKit
import IOKit.pwr_mgt

// MARK: - IOKit System Wake Monitor (Zero Subprocess, Zero AppKit RunLoop)

/// Listens for macOS `kIOMessageSystemHasPoweredOn` on a GCD queue via `IORegisterForSystemPower`.
/// Always acknowledges `kIOMessageCanSystemSleep` and `kIOMessageSystemWillSleep` via `IOAllowPowerChange`
/// so sleep is never delayed.
public final class SystemWakeMonitor: @unchecked Sendable {
    // Exact constants from <IOKit/IOMessage.h> (`iokit_common_msg(0x270 / 0x280 / 0x300)`).
    private static let messageCanSystemSleep: UInt32 = 0xE000_0270
    private static let messageSystemWillSleep: UInt32 = 0xE000_0280
    private static let messageSystemHasPoweredOn: UInt32 = 0xE000_0300

    private final class CallbackContext {
        var rootPort: io_connect_t = 0
        let onWake: @Sendable () -> Void
        init(onWake: @escaping @Sendable () -> Void) {
            self.onWake = onWake
        }
    }

    private let lock = NSLock()
    private var rootPort: io_connect_t = 0
    private var notifyPort: IONotificationPortRef?
    private var notifier: io_object_t = 0
    private var retainedContext: Unmanaged<CallbackContext>?
    private var started = false

    public init() {}

    deinit {
        stop()
    }

    public func start(queue: DispatchQueue, onWake: @escaping @Sendable () -> Void) {
        lock.withLock {
            guard !started else { return }
            let ctx = CallbackContext(onWake: onWake)
            let unmanaged = Unmanaged.passRetained(ctx)
            var portRef: IONotificationPortRef?
            var notifObj: io_object_t = 0

            let root = IORegisterForSystemPower(
                unmanaged.toOpaque(),
                &portRef,
                { refcon, _, messageType, messageArgument in
                    guard let refcon else { return }
                    let box = Unmanaged<CallbackContext>.fromOpaque(refcon).takeUnretainedValue()
                    switch messageType {
                    case SystemWakeMonitor.messageCanSystemSleep,
                         SystemWakeMonitor.messageSystemWillSleep:
                        if box.rootPort != 0 {
                            IOAllowPowerChange(box.rootPort, Int(bitPattern: messageArgument))
                        }
                    case SystemWakeMonitor.messageSystemHasPoweredOn:
                        box.onWake()
                    default:
                        break
                    }
                },
                &notifObj
            )

            guard root != 0, let portRef else {
                unmanaged.release()
                return
            }

            ctx.rootPort = root
            IONotificationPortSetDispatchQueue(portRef, queue)
            self.rootPort = root
            self.notifyPort = portRef
            self.notifier = notifObj
            self.retainedContext = unmanaged
            self.started = true
        }
    }

    public func stop() {
        lock.withLock {
            guard started else { return }
            started = false
            if notifier != 0 {
                IODeregisterForSystemPower(&notifier)
                notifier = 0
            }
            if let port = notifyPort {
                IONotificationPortDestroy(port)
                notifyPort = nil
            }
            if rootPort != 0 {
                IOServiceClose(rootPort)
                rootPort = 0
            }
            retainedContext?.release()
            retainedContext = nil
        }
    }
}

// MARK: - CoreServices FSEvents File / Folder Change Monitor

/// Watches ONLY user-configured paths for armed `fileWatch` triggers via macOS FSEvents.
/// Never scans or watches any directory unless explicitly configured by the user.
public final class FileChangeMonitor: @unchecked Sendable {
    private final class CallbackContext {
        let onChange: @Sendable ([String]) -> Void
        init(onChange: @escaping @Sendable ([String]) -> Void) {
            self.onChange = onChange
        }
    }

    private let lock = NSLock()
    private var stream: FSEventStreamRef?
    private var retainedContext: Unmanaged<CallbackContext>?
    private var currentRoots: [String] = []

    public init() {}

    deinit {
        stop()
    }

    /// Updates the watched path set. Passing an empty array stops and releases the FSEventStream immediately.
    public func updateWatchedPaths(
        _ rawPaths: [String],
        queue: DispatchQueue,
        onChange: @escaping @Sendable ([String]) -> Void
    ) {
        let roots = resolveWatchRoots(from: rawPaths)
        lock.withLock {
            if roots == currentRoots && (roots.isEmpty == (stream == nil)) {
                return
            }
            teardownLocked()
            guard !roots.isEmpty else { return }

            let ctxBox = CallbackContext(onChange: onChange)
            let unmanaged = Unmanaged.passRetained(ctxBox)
            var fsContext = FSEventStreamContext(
                version: 0,
                info: unmanaged.toOpaque(),
                retain: nil,
                release: nil,
                copyDescription: nil
            )
            let flags = FSEventStreamCreateFlags(
                kFSEventStreamCreateFlagFileEvents
                    | kFSEventStreamCreateFlagWatchRoot
                    | kFSEventStreamCreateFlagUseCFTypes
                    | kFSEventStreamCreateFlagNoDefer
            )

            guard let newStream = FSEventStreamCreate(
                nil,
                { _, info, numEvents, eventPaths, _, _ in
                    guard let info, numEvents > 0 else { return }
                    let box = Unmanaged<CallbackContext>.fromOpaque(info).takeUnretainedValue()
                    let cfArray = Unmanaged<CFArray>.fromOpaque(eventPaths).takeUnretainedValue()
                    var changed: [String] = []
                    changed.reserveCapacity(numEvents)
                    for idx in 0..<numEvents {
                        if let raw = CFArrayGetValueAtIndex(cfArray, idx) {
                            let str = Unmanaged<CFString>.fromOpaque(raw).takeUnretainedValue() as String
                            changed.append(str)
                        }
                    }
                    if !changed.isEmpty {
                        box.onChange(changed)
                    }
                },
                &fsContext,
                roots as CFArray,
                FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
                1.5,
                flags
            ) else {
                unmanaged.release()
                return
            }

            FSEventStreamSetDispatchQueue(newStream, queue)
            if FSEventStreamStart(newStream) {
                self.stream = newStream
                self.retainedContext = unmanaged
                self.currentRoots = roots
            } else {
                FSEventStreamInvalidate(newStream)
                FSEventStreamRelease(newStream)
                unmanaged.release()
            }
        }
    }

    public func stop() {
        lock.withLock {
            teardownLocked()
        }
    }

    private func teardownLocked() {
        if let active = stream {
            FSEventStreamStop(active)
            FSEventStreamInvalidate(active)
            FSEventStreamRelease(active)
            stream = nil
        }
        retainedContext?.release()
        retainedContext = nil
        currentRoots = []
    }

    private func resolveWatchRoots(from paths: [String]) -> [String] {
        var unique = Set<String>()
        for raw in paths {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: trimmed, isDirectory: &isDir) {
                if isDir.boolValue {
                    unique.insert(trimmed)
                } else {
                    unique.insert(URL(fileURLWithPath: trimmed).deletingLastPathComponent().path)
                }
            } else {
                let parent = URL(fileURLWithPath: trimmed).deletingLastPathComponent().path
                if FileManager.default.fileExists(atPath: parent) {
                    unique.insert(parent)
                }
            }
        }
        return unique.sorted()
    }
}
