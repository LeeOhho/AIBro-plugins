import CoreGraphics
import Foundation
import OSLog

/// Probes whether the user's Mac display is actively on (awake physical display + unlocked console session).
public protocol ScreenStateProbing: Sendable {
    func isScreenActivelyOn() -> Bool
}

public struct CoreGraphicsScreenProbe: ScreenStateProbing {
    public init() {}

    public func isScreenActivelyOn() -> Bool {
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
}

public enum ScreenLogSignal: Equatable, Sendable {
    /// Desktop Mac (no battery / no built-in screen) external monitor connection/power state.
    case desktopExternalDisplay(on: Bool)
    /// Physical framebuffer display state (`WindowServer[DisplayState]` `IOMFBDisplay`).
    case physicalDisplay(displayID: Int, on: Bool)
    /// `powerd[systemLoad]` `displayOff:0/1` flag.
    case systemDisplayOff(off: Bool)
    /// Explicit power/sleep/wake/display event (`pmset` or `powerd`).
    case powerDisplay(on: Bool)
}

public struct ScreenLogEvent: Equatable, Sendable {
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
}

public struct MacOSScreenLogBackfiller: ScreenLogBackfilling {
    public init() {}

    public func collectIntervals(since: Date, until: Date, isCurrentlyOn: Bool) -> [ScreenOnInterval] {
        guard until > since else { return [] }
        var events = readOSLogEvents(since: since, until: until)
        if events.isEmpty {
            events = readPmsetFallbackEvents(since: since, until: until)
        }
        return Self.reconstructIntervals(
            from: events,
            windowStart: since,
            windowEnd: until,
            isCurrentlyOn: isCurrentlyOn
        )
    }

    private func readOSLogEvents(since: Date, until: Date) -> [ScreenLogEvent] {
        do {
            let store = try OSLogStore.local()
            let position = store.position(date: since)
            let predicate = NSPredicate(
                format: "(process == %@ AND (category == %@ OR category == %@ OR category == %@)) OR (process == %@ AND category == %@)",
                "powerd", "displayState", "systemLoad", "sleepWake",
                "WindowServer", "DisplayState"
            )
            let entries = try store.getEntries(at: position, matching: predicate)
            var parsed: [ScreenLogEvent] = []
            for case let entry as OSLogEntryLog in entries {
                if entry.date > until { break }
                if let event = Self.parseOSLogEntry(
                    date: entry.date,
                    process: entry.process,
                    category: entry.category,
                    message: entry.composedMessage
                ) {
                    parsed.append(event)
                }
            }
            return parsed
        } catch {
            return []
        }
    }

    private func readPmsetFallbackEvents(since: Date, until: Date) -> [ScreenLogEvent] {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
        process.arguments = ["-g", "log"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice

        do {
            try process.run()
        } catch {
            return []
        }

        let deadline = Date().addingTimeInterval(3.0)
        var output = Data()
        let handle = pipe.fileHandleForReading
        while process.isRunning && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.05)
        }
        if process.isRunning {
            process.terminate()
            return []
        }
        output = handle.readDataToEndOfFile()
        guard let text = String(data: output, encoding: .utf8), !text.isEmpty else {
            return []
        }
        return Self.parsePmsetLog(text, calendar: .current).filter { $0.date >= since && $0.date <= until }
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
        }
        return nil
    }

    public static func parsePmsetLog(_ output: String, calendar: Calendar = .current) -> [ScreenLogEvent] {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = calendar.timeZone
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss Z"

        var events: [ScreenLogEvent] = []
        for line in output.split(separator: "\n") {
            let s = String(line)
            guard s.count >= 25 else { continue }
            let prefix = String(s.prefix(25))
            guard let date = formatter.date(from: prefix) else { continue }

            if s.contains("Display is turned on") {
                events.append(ScreenLogEvent(date: date, signal: .powerDisplay(on: true)))
            } else if s.contains("Display is turned off") || s.contains("Entering Sleep") {
                events.append(ScreenLogEvent(date: date, signal: .powerDisplay(on: false)))
            } else if s.contains("Wake from") && !s.contains("DarkWake") {
                events.append(ScreenLogEvent(date: date, signal: .powerDisplay(on: true)))
            }
        }
        return events
    }

    /// Reconstructs clean screen-on intervals from heterogeneous macOS display & power events.
    ///
    /// Rules:
    /// - On desktop Macs emitting `DesktopMode set 0/1 with battery 0`, `desktopExternalDisplay(on: false)`
    ///   authoritatively turns the screen off even when a Keep-Screen-On assertion keeps `displayOff:0`.
    /// - Physical framebuffer transitions (`IOMFBDisplay`) track each display ID independently.
    /// - On MacBooks (no `with battery 0` DesktopMode events), `systemDisplayOff` and `powerDisplay`
    ///   drive screen-on intervals directly.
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
        var lastOnEvidenceDate: Date?
        var desktopModeIsOff = false
        var physicalDisplays: [Int: Bool] = [:]

        func transition(to isOn: Bool, at date: Date) {
            if isOn {
                lastOnEvidenceDate = date
                if activeStart == nil {
                    activeStart = date
                }
            } else if let start = activeStart {
                if date > start {
                    intervals.append(ScreenOnInterval(start: start.timeIntervalSince1970, end: date.timeIntervalSince1970))
                }
                activeStart = nil
                lastOnEvidenceDate = nil
            }
        }

        for event in sorted {
            switch event.signal {
            case let .desktopExternalDisplay(on):
                desktopModeIsOff = !on
                transition(to: on, at: event.date)

            case let .physicalDisplay(displayID, on):
                physicalDisplays[displayID] = on
                let anyPhysicalOn = physicalDisplays.values.contains(true)
                if anyPhysicalOn {
                    desktopModeIsOff = false
                    transition(to: true, at: event.date)
                } else {
                    transition(to: false, at: event.date)
                }

            case let .systemDisplayOff(off):
                if off {
                    transition(to: false, at: event.date)
                } else if !hasDesktopExternalEvents && !desktopModeIsOff {
                    // On battery-less desktop Macs with DesktopMode logs, keep-awake assertions hold displayOff:0
                    // even while the external monitor is turned off; rely on DesktopMode / IOMFBDisplay there.
                    transition(to: true, at: event.date)
                } else if activeStart != nil {
                    lastOnEvidenceDate = event.date
                }

            case let .powerDisplay(on):
                if on {
                    if !(hasDesktopExternalEvents && desktopModeIsOff) {
                        transition(to: true, at: event.date)
                    }
                } else {
                    transition(to: false, at: event.date)
                }
            }
        }

        if let start = activeStart {
            let capEnd = isCurrentlyOn ? windowEnd : (lastOnEvidenceDate ?? start)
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
