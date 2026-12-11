import AttendanceArchiveReader
import CoreGraphics
import Darwin
import Foundation
import notify
import OSLog

/// Snapshot of macOS WindowServer's anonymous monotonic key-up counter and kernel boot time.
/// Requires zero Accessibility or Input Monitoring permissions and cannot observe key contents.
public struct KeyboardCounterReading: Equatable, Sendable {
    public let totalKeyUpCount: UInt32
    public let bootTimeSeconds: Int64

    public init(totalKeyUpCount: UInt32, bootTimeSeconds: Int64) {
        self.totalKeyUpCount = totalKeyUpCount
        self.bootTimeSeconds = bootTimeSeconds
    }
}

public protocol KeyboardCounterProbing: Sendable {
    func currentReading() -> KeyboardCounterReading?
}

public struct CoreGraphicsKeyboardProbe: KeyboardCounterProbing {
    /// Kernel boot timestamp is constant for the lifetime of this process; cache once to avoid repeated `sysctlbyname` syscalls.
    private static let cachedBootTimeSeconds: Int64 = readSystemBootTimeSeconds()

    public init() {}

    public func currentReading() -> KeyboardCounterReading? {
        // Use .combinedSessionState + .keyUp:
        // - Counts physical releases without key-repeat inflation when holding down a key.
        // - Covers both local hardware keyboards and remote desktop inputs (e.g. Screen Sharing / UURemote).
        // - Requires zero TCC permissions and physically cannot inspect which keys were pressed.
        let count = CGEventSource.counterForEventType(.combinedSessionState, eventType: .keyUp)
        return KeyboardCounterReading(totalKeyUpCount: count, bootTimeSeconds: Self.cachedBootTimeSeconds)
    }

    public static func systemBootTimeSeconds() -> Int64 {
        cachedBootTimeSeconds
    }

    private static func readSystemBootTimeSeconds() -> Int64 {
        var tv = timeval()
        var size = MemoryLayout<timeval>.stride
        guard sysctlbyname("kern.boottime", &tv, &size, nil, 0) == 0 else {
            return 0
        }
        return Int64(tv.tv_sec)
    }
}

/// Process-wide cache of Darwin shared-memory notify tokens so 15s probes read state in user space
/// without repeatedly registering and cancelling tokens on every tick.
private final class DarwinNotifyFlagCache: @unchecked Sendable {
    static let shared = DarwinNotifyFlagCache()

    private let lock = NSLock()
    private var tokens: [String: Int32] = [:]

    func isFlagActive(_ name: String) -> Bool {
        let token: Int32? = lock.withLock {
            if let existing = tokens[name] {
                return existing
            }
            var registered: Int32 = 0
            guard notify_register_check(name, &registered) == NOTIFY_STATUS_OK else {
                return nil
            }
            tokens[name] = registered
            return registered
        }
        guard let token else { return false }
        var state: UInt64 = 0
        guard notify_get_state(token, &state) == NOTIFY_STATUS_OK else {
            return false
        }
        return state != 0
    }
}

/// Probes whether the user's Mac display is actively on:
/// awake physical display + unlocked foreground console session + no active screensaver.
public protocol ScreenStateProbing: Sendable {
    func isScreenActivelyOn() -> Bool
}

public struct CoreGraphicsScreenProbe: ScreenStateProbing {
    /// When recent HID input occurred within this window, a screensaver cannot be active,
    /// allowing us to skip the expensive `CGWindowListCopyWindowInfo` WindowServer Mach IPC.
    private static let recentInputSkipWindowScanSeconds: TimeInterval = 30.0

    public init() {}

    public func isScreenActivelyOn() -> Bool {
        // 1. Check CGSession lock & foreground console state.
        if let session = CGSessionCopyCurrentDictionary() as? [String: Any] {
            if let locked = session["CGSSessionScreenIsLocked"] as? Bool, locked {
                return false
            }
            if let lockedNum = session["CGSSessionScreenIsLocked"] as? NSNumber, lockedNum.boolValue {
                return false
            }
            if let onConsole = (session["kCGSSessionOnConsoleKey"] ?? session["kCGSessionOnConsoleKey"]) as? Bool,
               !onConsole {
                return false
            }
            if let onConsoleNum = (session["kCGSSessionOnConsoleKey"] ?? session["kCGSessionOnConsoleKey"]) as? NSNumber,
               !onConsoleNum.boolValue {
                return false
            }
        }

        // 2. Check loginwindow Darwin shared notify state for lock screen, shield window, and screensaver
        //    (covers macOS 14+ aerial/wallpaper screensavers as well as classic screensavers, zero permissions).
        if Self.isDarwinNotifyFlagActive("com.apple.sessionagent.screenIsLocked")
            || Self.isDarwinNotifyFlagActive("com.apple.sessionagent.shieldWindowIsShowing")
            || Self.isDarwinNotifyFlagActive("com.apple.sessionagent.screenLockUIIsShowing")
            || Self.isDarwinNotifyFlagActive("com.apple.sessionagent.screenSaverIsRunning") {
            return false
        }

        // 3. Fallback window check for standalone/legacy ScreenSaverEngine windows (zero Screen Recording TCC needed).
        //    Skip WindowServer IPC when the user had recent HID input (screensaver cannot be active while typing/mousing).
        let anyInputType = CGEventType(rawValue: ~0) ?? .keyUp
        let idleSeconds = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: anyInputType)
        if !idleSeconds.isFinite || idleSeconds >= Self.recentInputSkipWindowScanSeconds {
            if Self.isScreenSaverWindowOnScreen() {
                return false
            }
        }

        // 4. Verify at least one physical (non-virtual) display is online and awake.
        var count: UInt32 = 0
        var displays = [CGDirectDisplayID](repeating: 0, count: 16)
        guard CGGetOnlineDisplayList(16, &displays, &count) == .success, count > 0 else {
            return false
        }

        let unknownVirtualVendor: UInt32 = 0x756E6B6E // 'unkn' headless virtual display
        var hasPhysicalAwake = false
        for i in 0..<Int(count) {
            let displayID = displays[i]
            let isBuiltin = CGDisplayIsBuiltin(displayID) != 0
            let vendor = CGDisplayVendorNumber(displayID)
            if !isBuiltin && vendor == unknownVirtualVendor {
                continue
            }
            if CGDisplayIsAsleep(displayID) == 0 {
                hasPhysicalAwake = true
                break
            }
        }
        return hasPhysicalAwake
    }

    private static func isDarwinNotifyFlagActive(_ name: String) -> Bool {
        DarwinNotifyFlagCache.shared.isFlagActive(name)
    }

    private static func isScreenSaverWindowOnScreen() -> Bool {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] else {
            return false
        }
        for window in list {
            guard let owner = window[kCGWindowOwnerName as String] as? String else { continue }
            let lower = owner.lowercased()
            if lower == "screensaverengine" || lower == "legacyscreensaver" {
                return true
            }
            if lower.contains("screensaver"),
               let layer = window[kCGWindowLayer as String] as? Int,
               layer >= 1000 {
                return true
            }
        }
        return false
    }
}

public enum ScreenLogSignal: Codable, Equatable, Sendable {
    /// Desktop Mac (no battery / no built-in screen) external monitor connection/power state.
    case desktopExternalDisplay(on: Bool)
    /// Physical framebuffer display state (`WindowServer[DisplayState]` `IOMFBDisplay`).
    case physicalDisplay(displayID: Int, on: Bool)
    /// `powerd[systemLoad]` `displayOff:0/1` flag.
    case systemDisplayOff(off: Bool)
    /// Explicit power/sleep/wake/display event (`pmset` or `powerd`).
    case powerDisplay(on: Bool)
    /// Lock screen / shield window visibility (`loginwindow`).
    case screenLock(locked: Bool)
    /// Screen saver active state (`loginwindow`).
    case screenSaver(active: Bool)
}

public struct ScreenLogEvent: Codable, Equatable, Sendable {
    public let date: Date
    public let signal: ScreenLogSignal

    public init(date: Date, signal: ScreenLogSignal) {
        self.date = date
        self.signal = signal
    }
}

/// Recovers historical screen-on intervals from macOS unified logs (`OSLogStore`) with optional `pmset` fallback.
public protocol ScreenLogBackfilling: Sendable {
    func collectIntervals(since: Date, until: Date, isCurrentlyOn: Bool) -> [ScreenOnInterval]
    /// nil means a required log source failed. Leave the ledger and watermark untouched for retry.
    func completedScan(since: Date, until: Date, isCurrentlyOn: Bool) -> [ScreenOnInterval]?
}

public extension ScreenLogBackfilling {
    func completedScan(since: Date, until: Date, isCurrentlyOn: Bool) -> [ScreenOnInterval]? {
        collectIntervals(since: since, until: until, isCurrentlyOn: isCurrentlyOn)
    }
}

public struct MacOSScreenLogBackfiller: ScreenLogBackfilling {
    private let workerExecutable: URL?
    public init(workerExecutable: URL? = nil) { self.workerExecutable = workerExecutable }

    public func collectIntervals(since: Date, until: Date, isCurrentlyOn: Bool) -> [ScreenOnInterval] {
        completedScan(since: since, until: until, isCurrentlyOn: isCurrentlyOn) ?? []
    }

    private static let diagnostics = Logger(subsystem: "com.aibro.plugin.attendance", category: "backfill")
    public func completedScan(since: Date, until: Date, isCurrentlyOn: Bool) -> [ScreenOnInterval]? {
        guard until > since else { return [] }
        var events = readOSLogEvents(since: since, until: until)
        if events.isEmpty {
            guard let fallback = readPmsetFallbackEvents(since: since, until: until) else { return nil }
            events = fallback
        } else if let earliest = events.map(\.date).min(),
                  earliest.timeIntervalSince(since) > 6 * 3600 {
            // OSLogStore retention is often shorter than pmset's log window; supplement only the earlier gap
            // while preserving high-precision OSLog lock/screensaver transitions for recent days.
            guard let olderPmset = readPmsetFallbackEvents(since: since, until: earliest.addingTimeInterval(-1)) else { return nil }
            if !olderPmset.isEmpty {
                events = olderPmset + events
            }
        }
        return Self.reconstructIntervals(
            from: events,
            windowStart: since,
            windowEnd: until,
            isCurrentlyOn: isCurrentlyOn
        )
    }

    enum ArchiveFilter {
        case categories, sources

        static let categoryNames = ["displayState", "systemLoad", "sleepWake", "DisplayState", "Standard"]

        init(duration: TimeInterval) {
            // A normal increment is 15 minutes plus a two-minute overlap. Avoid enumerating
            // broad categories in Swift during a long outage or an initial full-history scan.
            self = duration <= 20 * 60 ? .categories : .sources
        }

        var predicate: NSPredicate {
            switch self {
            case .categories:
                return NSPredicate(format: "category IN %@", Self.categoryNames)
            case .sources:
                return NSPredicate(
                    format: "(process == %@ AND (category == %@ OR category == %@ OR category == %@)) OR (process == %@ AND category == %@) OR (process == %@ AND category == %@ AND (composedMessage CONTAINS %@ OR composedMessage CONTAINS %@))",
                    "powerd", "displayState", "systemLoad", "sleepWake",
                    "WindowServer", "DisplayState",
                    "loginwindow", "Standard", "sendDistributedNotification:", "setNotifySharedSpace:"
                )
            }
        }
    }

    // Keep the identical source and message rules in both plans. Read message text only for an
    // allowed process/category pair, even if another process uses one of the same category names.
    static func archiveEvent(date: Date, process: String, category: String,
                             message: @autoclosure () -> String) -> ScreenLogEvent? {
        switch (process, category) {
        case ("powerd", "displayState"), ("powerd", "systemLoad"), ("powerd", "sleepWake"),
             ("WindowServer", "DisplayState"):
            return parseOSLogEntry(date: date, process: process, category: category, message: message())
        case ("loginwindow", "Standard"):
            let text = message()
            guard text.contains("sendDistributedNotification:") || text.contains("setNotifySharedSpace:")
            else { return nil }
            return parseOSLogEntry(date: date, process: process, category: category, message: text)
        default:
            return nil
        }
    }

    func readOSLogEvents(since: Date, until: Date, filter: ArchiveFilter? = nil) -> [ScreenLogEvent] {
        let plan = filter ?? ArchiveFilter(duration: until.timeIntervalSince(since))
        let start = DispatchTime.now().uptimeNanoseconds
        let result: ArchiveScan?
        if plan == .categories, let workerExecutable, AttendanceArchiveReaderAvailable(),
           let indexed = ShortArchiveWorker.collect(executable: workerExecutable, since: since, until: until) {
            result = indexed
        } else {
            result = try? Self.scanArchive(since: since, until: until, plan: plan)
        }
        let elapsed = (DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
        Self.diagnostics.info("OSLog ms=\(elapsed) entries=\(result?.examined ?? 0) matches=\(result?.events.count ?? 0) success=\(result != nil) indexed=\(result?.indexed ?? false)")
        return result?.events ?? []
    }

    static func scanArchive(since: Date, until: Date, plan: ArchiveFilter) throws -> ArchiveScan {
        let store = try OSLogStore.local()
        let position = store.position(date: since)
        let entries: AnySequence<OSLogEntry>
        do {
            entries = try store.getEntries(at: position, matching: plan.predicate)
        } catch where plan == .categories {
            entries = try store.getEntries(at: position, matching: ArchiveFilter.sources.predicate)
        }
        var result = ArchiveScan(examined: 0, events: [], indexed: false)
        for case let entry as OSLogEntryLog in entries {
            let date = entry.date
            if date > until { break }
            guard date >= since else { continue }
            result.examined += 1
            if let event = archiveEvent(date: date, process: entry.process, category: entry.category,
                                        message: entry.composedMessage) {
                result.events.append(event)
            }
        }
        return result
    }

    private func readPmsetFallbackEvents(since: Date, until: Date) -> [ScreenLogEvent]? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
        process.arguments = ["-g", "log"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        let start = DispatchTime.now()
        let deadline = start + .seconds(3)
        var bytesRead = 0
        var success = false
        var parser = PmsetWindowParser(since: since, until: until)
        defer {
            let elapsed = (DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000
            Self.diagnostics.info("pmset ms=\(elapsed) stdoutBytes=\(bytesRead) matches=\(parser.events.count) success=\(success)")
            if !success && process.isRunning { process.terminate() }
        }
        do { try process.run() } catch { return nil }
        try? pipe.fileHandleForWriting.close()
        let fd = pipe.fileHandleForReading.fileDescriptor
        var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        var bytes = [UInt8](repeating: 0, count: 32 * 1024)
        while true {
            let now = DispatchTime.now()
            guard now < deadline else { return nil }
            let milliseconds = Int32((deadline.uptimeNanoseconds - now.uptimeNanoseconds) / 1_000_000 + 1)
            let ready = poll(&descriptor, 1, milliseconds)
            if ready < 0 && errno == EINTR { continue }
            guard ready > 0 else { return nil }
            let n = Darwin.read(fd, &bytes, bytes.count)
            if n < 0 && errno == EINTR { continue }
            guard n >= 0 else { return nil }
            if n == 0 { break }
            bytesRead += n
            parser.append(bytes[..<n])
        }
        guard exited.wait(timeout: deadline) == .success, process.terminationStatus == 0 else { return nil }
        parser.finish()
        success = true
        return parser.events
    }

    // MARK: - Pure Log Parsers (Unit Testable)

    public static func parseOSLogEntry(
        date: Date,
        process: String,
        category: String,
        message: String
    ) -> ScreenLogEvent? {
        if process == "powerd" {
            if category == "displayState" {
                // Only treat DesktopMode as authoritative display on/off on battery-less desktop Macs (Mac mini/Studio/Pro).
                if message.contains("DesktopMode set 1 with battery 0") {
                    return ScreenLogEvent(date: date, signal: .desktopExternalDisplay(on: true))
                }
                if message.contains("DesktopMode set 0 with battery 0") {
                    return ScreenLogEvent(date: date, signal: .desktopExternalDisplay(on: false))
                }
            }
            if category == "systemLoad" {
                if message.contains("displayOff:1") {
                    return ScreenLogEvent(date: date, signal: .systemDisplayOff(off: true))
                }
                if message.contains("displayOff:0") {
                    return ScreenLogEvent(date: date, signal: .systemDisplayOff(off: false))
                }
            }
            if message.contains("Display is turned on") {
                return ScreenLogEvent(date: date, signal: .powerDisplay(on: true))
            }
            if message.contains("Display is turned off")
                || message.contains("Entering Sleep")
                || message.contains("Clamshell Sleep") {
                return ScreenLogEvent(date: date, signal: .powerDisplay(on: false))
            }
            if message.contains("Wake from") && !message.contains("DarkWake") {
                return ScreenLogEvent(date: date, signal: .powerDisplay(on: true))
            }
        } else if process == "WindowServer" && category == "DisplayState" {
            // Distinguish real physical displays (IOMFBDisplay) from headless virtual displays (VirtualDisplay).
            guard message.contains("IOMFBDisplay::set_display_state"),
                  let displayID = extractInt(after: "display_id=", in: message) else {
                return nil
            }
            if message.contains("target_state=on") {
                return ScreenLogEvent(date: date, signal: .physicalDisplay(displayID: displayID, on: true))
            }
            if message.contains("target_state=off") {
                return ScreenLogEvent(date: date, signal: .physicalDisplay(displayID: displayID, on: false))
            }
        } else if process == "loginwindow" {
            // Lock screen / shield window events
            if message.contains("com.apple.screenIsLocked")
                || message.contains("com.apple.shieldWindowRaised")
                || message.contains("com.apple.screenLockUIIsShown")
                || message.contains("com.apple.sessionagent.screenIsLocked, to value:1")
                || message.contains("com.apple.sessionagent.shieldWindowIsShowing, to value:1")
                || message.contains("com.apple.sessionagent.screenLockUIIsShowing, to value:1") {
                return ScreenLogEvent(date: date, signal: .screenLock(locked: true))
            }
            if message.contains("com.apple.screenIsUnlocked")
                || message.contains("com.apple.shieldWindowLowered")
                || message.contains("com.apple.screenLockUIIsHidden")
                || message.contains("com.apple.sessionagent.screenIsLocked, to value:0")
                || message.contains("com.apple.sessionagent.shieldWindowIsShowing, to value:0")
                || message.contains("com.apple.sessionagent.screenLockUIIsShowing, to value:0") {
                return ScreenLogEvent(date: date, signal: .screenLock(locked: false))
            }
            // Screen saver start / stop events
            if message.contains("com.apple.screensaver.didstart")
                || message.contains("com.apple.sessionagent.screenSaverIsRunning, to value:1") {
                return ScreenLogEvent(date: date, signal: .screenSaver(active: true))
            }
            if message.contains("com.apple.screensaver.didstop")
                || message.contains("com.apple.screensaver.willstop")
                || message.contains("com.apple.sessionagent.screenSaverIsRunning, to value:0") {
                return ScreenLogEvent(date: date, signal: .screenSaver(active: false))
            }
        }
        return nil
    }

    public static func parsePmsetLog(_ output: String, calendar: Calendar = .current) -> [ScreenLogEvent] {
        var parser = PmsetWindowParser(since: .distantPast, until: .distantFuture, calendar: calendar)
        parser.append(Array(output.utf8)[...])
        parser.finish()
        return parser.events
    }

    /// Reconstructs active screen-on intervals from macOS display, power, lock-screen, and screensaver events.
    ///
    /// Rules:
    /// - Active screen-on requires: `displayAwake && !isLocked && !isScreenSaverActive`.
    /// - Lock screen and screensaver periods are strictly excluded from active screen-on duration.
    /// - On desktop Macs emitting `DesktopMode set 0/1 with battery 0`, `desktopExternalDisplay(on: false)`
    ///   authoritatively turns the display off even when a Keep-Screen-On assertion keeps `displayOff:0`.
    /// - Physical framebuffer transitions (`IOMFBDisplay`) track each display ID independently.
    /// - On MacBooks (no `with battery 0` DesktopMode events), `systemDisplayOff` and `powerDisplay`
    ///   drive display-awake state directly.
    public static func reconstructIntervals(
        from rawEvents: [ScreenLogEvent],
        windowStart: Date,
        windowEnd: Date,
        isCurrentlyOn: Bool
    ) -> [ScreenOnInterval] {
        let sorted = rawEvents
            .filter { $0.date >= windowStart && $0.date <= windowEnd }
            .sorted { $0.date < $1.date }
        guard !sorted.isEmpty else { return [] }

        let hasDesktopExternalEvents = sorted.contains {
            if case .desktopExternalDisplay = $0.signal { return true }
            return false
        }

        var intervals: [ScreenOnInterval] = []
        var activeStart: Date?
        var lastActiveEvidenceDate: Date?
        var displayAwake = false
        var isLocked = false
        var isScreenSaverActive = false
        var desktopModeIsOff = false
        var physicalDisplays: [Int: Bool] = [:]

        func syncEffectiveState(at date: Date) {
            let effectivelyOn = displayAwake && !isLocked && !isScreenSaverActive
            if effectivelyOn {
                lastActiveEvidenceDate = date
                if activeStart == nil {
                    activeStart = date
                }
            } else if let start = activeStart {
                if date > start {
                    intervals.append(ScreenOnInterval(start: start.timeIntervalSince1970, end: date.timeIntervalSince1970))
                }
                activeStart = nil
                lastActiveEvidenceDate = nil
            }
        }

        for event in sorted {
            switch event.signal {
            case let .desktopExternalDisplay(on):
                desktopModeIsOff = !on
                displayAwake = on
                syncEffectiveState(at: event.date)

            case let .physicalDisplay(displayID, on):
                physicalDisplays[displayID] = on
                let anyPhysicalOn = physicalDisplays.values.contains(true)
                if anyPhysicalOn {
                    desktopModeIsOff = false
                    displayAwake = true
                } else {
                    displayAwake = false
                }
                syncEffectiveState(at: event.date)

            case let .systemDisplayOff(off):
                if off {
                    displayAwake = false
                    syncEffectiveState(at: event.date)
                } else if !hasDesktopExternalEvents && !desktopModeIsOff {
                    // On battery-less desktop Macs with DesktopMode logs, keep-awake assertions hold displayOff:0
                    // even while the external monitor is turned off; rely on DesktopMode / IOMFBDisplay there.
                    displayAwake = true
                    syncEffectiveState(at: event.date)
                } else if activeStart != nil {
                    lastActiveEvidenceDate = event.date
                }

            case let .powerDisplay(on):
                if on {
                    if !(hasDesktopExternalEvents && desktopModeIsOff) {
                        displayAwake = true
                        syncEffectiveState(at: event.date)
                    }
                } else {
                    displayAwake = false
                    syncEffectiveState(at: event.date)
                }

            case let .screenLock(locked):
                isLocked = locked
                syncEffectiveState(at: event.date)

            case let .screenSaver(active):
                isScreenSaverActive = active
                syncEffectiveState(at: event.date)
            }
        }

        if let start = activeStart {
            let capEnd = isCurrentlyOn ? windowEnd : (lastActiveEvidenceDate ?? start)
            if capEnd > start {
                intervals.append(ScreenOnInterval(start: start.timeIntervalSince1970, end: capEnd.timeIntervalSince1970))
            }
        }

        return AttendanceStore.normalizeIntervals(intervals)
    }

    private static func extractInt(after prefix: String, in text: String) -> Int? {
        guard let range = text.range(of: prefix) else { return nil }
        let suffix = text[range.upperBound...]
        let digits = suffix.prefix { $0.isNumber }
        return Int(digits)
    }
}

/// Keep only the in-window events and one bounded line. Chunk boundaries can divide even a UTF-8 scalar.
struct PmsetWindowParser {
    let since: Date, until: Date
    private let formatter: DateFormatter
    private var line = [UInt8]()
    private var skipRemainder = false
    private(set) var events = [ScreenLogEvent]()
    init(since: Date, until: Date, calendar: Calendar = .current) {
        self.since = since
        self.until = until
        formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = calendar.timeZone
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss Z"
    }
    mutating func append(_ chunk: ArraySlice<UInt8>) {
        var rest = chunk
        while !rest.isEmpty {
            let end = rest.firstIndex(of: 10) ?? rest.endIndex
            if !skipRemainder {
                if line.count + (end - rest.startIndex) <= 64 * 1024 { line.append(contentsOf: rest[..<end]) }
                else { skipRemainder = true; line.removeAll(keepingCapacity: true) }
            }
            guard end != rest.endIndex else { return }
            finish()
            rest = rest[(end + 1)...]
        }
    }
    mutating func finish() {
        defer { line.removeAll(keepingCapacity: true); skipRemainder = false }
        guard !skipRemainder, line.count >= 25 else { return }
        let s = String(decoding: line, as: UTF8.self)
        let on: Bool
        if s.contains("Display is turned on") { on = true }
        else if s.contains("Display is turned off") || s.contains("Entering Sleep") { on = false }
        else if s.contains("Wake from") && !s.contains("DarkWake") { on = true }
        else { return }
        guard let date = formatter.date(from: String(decoding: line.prefix(25), as: UTF8.self)),
              date >= since, date <= until else { return }
        events.append(ScreenLogEvent(date: date, signal: .powerDisplay(on: on)))
    }
}
