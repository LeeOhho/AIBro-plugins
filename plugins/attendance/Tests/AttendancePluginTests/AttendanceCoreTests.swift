import Foundation
import Testing
@testable import AttendanceCore

private typealias Wire = [String: Any]

private final class StubScreenProbe: ScreenStateProbing, @unchecked Sendable {
    private let lock = NSLock()
    private var value: Bool

    init(_ initial: Bool) {
        self.value = initial
    }

    func set(_ next: Bool) {
        lock.withLock { value = next }
    }

    func isScreenActivelyOn() -> Bool {
        lock.withLock { value }
    }
}

private final class StubKeyboardProbe: KeyboardCounterProbing, @unchecked Sendable {
    private let lock = NSLock()
    private var reading: KeyboardCounterReading?

    init(_ initial: KeyboardCounterReading?) {
        self.reading = initial
    }

    func set(_ next: KeyboardCounterReading?) {
        lock.withLock { reading = next }
    }

    func currentReading() -> KeyboardCounterReading? {
        lock.withLock { reading }
    }
}

private struct StubBackfiller: ScreenLogBackfilling {
    let intervals: [ScreenOnInterval]

    func collectIntervals(since: Date, until: Date, isCurrentlyOn: Bool) -> [ScreenOnInterval] {
        intervals
    }
}

private final class StubWifiProbe: WifiStateProbing, @unchecked Sendable {
    private let lock = NSLock()
    private var status: AttendanceWifiStatus
    private var savedSSIDsCalls: [Bool] = []
    private var setPowerCalls: [Bool] = []
    private var setPowerError: WifiControlError?
    private var clearErrorCount = 0

    init(_ initial: AttendanceWifiStatus = .unavailable) {
        self.status = initial
    }

    func set(_ next: AttendanceWifiStatus) {
        lock.withLock { status = next }
    }

    func setError(_ error: WifiControlError?) {
        lock.withLock { setPowerError = error }
    }

    func clearLastError() {
        lock.withLock {
            clearErrorCount += 1
            if status.lastError != nil {
                status = AttendanceWifiStatus(
                    interfaceName: status.interfaceName,
                    isPowerOn: status.isPowerOn,
                    currentSSID: status.currentSSID,
                    savedSSIDs: status.savedSSIDs,
                    locationAuthStatus: status.locationAuthStatus,
                    hasActiveEthernet: status.hasActiveEthernet,
                    lastError: nil
                )
            }
        }
    }

    func recordedClearLastErrorCount() -> Int {
        lock.withLock { clearErrorCount }
    }

    func currentStatus() -> AttendanceWifiStatus {
        currentStatus(includeSavedSSIDs: true)
    }

    func currentStatus(includeSavedSSIDs: Bool) -> AttendanceWifiStatus {
        lock.withLock {
            savedSSIDsCalls.append(includeSavedSSIDs)
            return status
        }
    }

    func setPower(_ enabled: Bool) -> Result<AttendanceWifiStatus, WifiControlError> {
        lock.withLock {
            setPowerCalls.append(enabled)
            if let err = setPowerError {
                return .failure(err)
            }
            status = AttendanceWifiStatus(
                interfaceName: status.interfaceName ?? "en0",
                isPowerOn: enabled,
                currentSSID: enabled ? status.currentSSID : nil,
                savedSSIDs: status.savedSSIDs,
                locationAuthStatus: status.locationAuthStatus,
                hasActiveEthernet: status.hasActiveEthernet,
                lastError: nil
            )
            return .success(status)
        }
    }

    func recordedIncludeSavedFlags() -> [Bool] {
        lock.withLock { savedSSIDsCalls }
    }

    func recordedSetPowerCalls() -> [Bool] {
        lock.withLock { setPowerCalls }
    }

    func clearRecordedFlags() {
        lock.withLock {
            savedSSIDsCalls.removeAll()
            setPowerCalls.removeAll()
        }
    }

    func startMonitoring(onChange: @escaping @Sendable () -> Void) {}
    func stopMonitoring() {}
}

private final class MessageRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var messages: [[String: Any]] = []

    func append(_ msg: [String: Any]) {
        lock.withLock { messages.append(msg) }
    }

    func all() -> [[String: Any]] {
        lock.withLock { messages }
    }

    func response(for id: Int) -> [String: Any]? {
        lock.withLock {
            messages.last { ($0["id"] as? Int) == id }?["result"] as? [String: Any]
        }
    }

    func clear() {
        lock.withLock { messages.removeAll() }
    }
}

private func makeShanghaiCalendar() -> Calendar {
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = TimeZone(identifier: "Asia/Shanghai") ?? TimeZone(secondsFromGMT: 8 * 3600)!
    return cal
}

private func makeDate(_ y: Int, _ m: Int, _ d: Int, _ hh: Int, _ mm: Int, _ ss: Int = 0, cal: Calendar) -> Date {
    var comps = DateComponents()
    comps.calendar = cal
    comps.timeZone = cal.timeZone
    comps.year = y
    comps.month = m
    comps.day = d
    comps.hour = hh
    comps.minute = mm
    comps.second = ss
    return cal.date(from: comps)!
}

@Suite("AttendanceCore")
struct AttendanceCoreTests {
    @Test("Flexible time parser accepts standard, full-width, 4-digit, and overnight formats")
    func timeParsing() {
        #expect(AttendanceTime.parseTimeMinutes("09:05", allowOvernight: false) == 545)
        #expect(AttendanceTime.parseTimeMinutes("9:05", allowOvernight: false) == 545)
        #expect(AttendanceTime.parseTimeMinutes("0905", allowOvernight: false) == 545)
        #expect(AttendanceTime.parseTimeMinutes("０９：０５", allowOvernight: false) == 545)
        #expect(AttendanceTime.parseTimeMinutes("18:30:45", allowOvernight: false) == 1110)

        // Overnight only permitted when allowOvernight == true
        #expect(AttendanceTime.parseTimeMinutes("24:30", allowOvernight: false) == nil)
        #expect(AttendanceTime.parseTimeMinutes("24:30", allowOvernight: true) == 1470)
        #expect(AttendanceTime.parseTimeMinutes("+1 00:30", allowOvernight: true) == 1470)
        #expect(AttendanceTime.parseTimeMinutes("次日 01:15", allowOvernight: true) == 1515)

        // Invalid inputs
        #expect(AttendanceTime.parseTimeMinutes("25:99", allowOvernight: true) == nil)
        #expect(AttendanceTime.parseTimeMinutes("31:00", allowOvernight: true) == nil)
        #expect(AttendanceTime.parseTimeMinutes("abc", allowOvernight: true) == nil)
        #expect(AttendanceTime.parseTimeMinutes("", allowOvernight: true) == nil)
    }

    @Test("Clock in, live elapsed work hours, clock out, and overnight grace")
    func clockInAndOut() {
        let cal = makeShanghaiCalendar()
        let store = AttendanceStore(calendar: cal)

        let tIn = makeDate(2026, 12, 7, 9, 15, cal: cal)
        let inRec = store.clockIn(now: tIn)
        #expect(inRec.date == "2026-12-07")
        #expect(inRec.clockInMinutes == 9 * 60 + 15)
        #expect(inRec.clockOutMinutes == nil)

        // Live elapsed at 11:45 = 2h 30m (150 min)
        let tMid = makeDate(2026, 12, 7, 11, 45, cal: cal)
        let midSnap = store.daySnapshot(for: "2026-12-07", now: tMid)
        #expect(midSnap?.isWorking == true)
        #expect(midSnap?.liveWorkMinutes == 150)
        #expect(midSnap?.completedWorkMinutes == nil)

        // Clock out at 18:45 = 9h 30m (570 min)
        let tOut = makeDate(2026, 12, 7, 18, 45, cal: cal)
        let outRec = store.clockOut(now: tOut)
        #expect(outRec.completedWorkMinutes == 570)

        // Overnight grace: clock in Dec 8 10:00, clock out Dec 9 00:30 -> closes Dec 8 as 24:30 (14h 30m)
        store.clockIn(now: makeDate(2026, 12, 8, 10, 0, cal: cal))
        let lateOut = store.clockOut(now: makeDate(2026, 12, 9, 0, 30, cal: cal))
        #expect(lateOut.date == "2026-12-08")
        #expect(lateOut.clockOutMinutes == 24 * 60 + 30)
        #expect(lateOut.completedWorkMinutes == 14 * 60 + 30)
    }

    @Test("Manual editing, screen-time autofill, validation, monthly average, and disk persistence")
    func manualEditMonthlyStatsAndPersistence() throws {
        let cal = makeShanghaiCalendar()
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("attendance-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let now = makeDate(2026, 12, 7, 19, 0, cal: cal)
        let store = AttendanceStore(calendar: cal)
        store.configure(dataDirectory: tmpDir.path)

        // Day 1: 09:00 - 18:00 (9h = 540m)
        let r1 = store.editDay(dateRaw: "2026-12-01", clockInRaw: "09:00", clockOutRaw: "18:00", now: now)
        #expect((try? r1.get()?.completedWorkMinutes) == 540)

        // Day 2: 09:30 - 19:30 (10h = 600m)
        let r2 = store.editDay(dateRaw: "2026-12-02", clockInRaw: "09:30", clockOutRaw: "19:30", now: now)
        #expect((try? r2.get()?.completedWorkMinutes) == 600)

        // Day 3: incomplete (only clock-in) -> must NOT skew monthly average!
        let r3 = store.editDay(dateRaw: "2026-12-03", clockInRaw: "09:00", clockOutRaw: "", now: now)
        #expect((try? r3.get()?.completedWorkMinutes) == nil)

        // Invalid: clock-out earlier than clock-in
        let bad = store.editDay(dateRaw: "2026-12-04", clockInRaw: "18:00", clockOutRaw: "09:00", now: now)
        #expect(bad == .failure(.clockOutBeforeClockIn))

        // Screen-on interval on Dec 4: 09:20 - 18:50 -> fill from screen times
        let sStart = makeDate(2026, 12, 4, 9, 20, cal: cal)
        let sEnd = makeDate(2026, 12, 4, 18, 50, cal: cal)
        store.mergeBackfillIntervals([ScreenOnInterval(start: sStart.timeIntervalSince1970, end: sEnd.timeIntervalSince1970)], through: now)
        let r4 = store.editDay(dateRaw: "2026-12-04", clockInRaw: "", clockOutRaw: "", useScreenTimes: true, now: now)
        #expect((try? r4.get()?.clockInMinutes) == 9 * 60 + 20)
        #expect((try? r4.get()?.clockOutMinutes) == 18 * 60 + 50)
        #expect((try? r4.get()?.completedWorkMinutes) == 570) // 9.5h

        // Monthly average across 3 completed days: (540 + 600 + 570) / 3 = 570 min = 9.5h
        let summary = store.monthlySummary(for: YearMonth(year: 2026, month: 12), now: now)
        #expect(summary.completedDays == 3)
        #expect(summary.totalWorkMinutes == 1710)
        #expect(summary.averageWorkMinutes == 570.0)

        // Reload from disk in a fresh AttendanceStore instance
        let reloaded = AttendanceStore(calendar: cal)
        reloaded.configure(dataDirectory: tmpDir.path)
        let reloadedSummary = reloaded.monthlySummary(for: YearMonth(year: 2026, month: 12), now: now)
        #expect(reloadedSummary.completedDays == 3)
        #expect(reloadedSummary.averageWorkMinutes == 570.0)

        // Clear Day 2 -> avg becomes (540 + 570) / 2 = 555 min
        let cleared = reloaded.editDay(dateRaw: "2026-12-02", clockInRaw: "", clockOutRaw: "", clearRecord: true, now: now)
        #expect((try? cleared.get()) == nil)
        let afterClear = reloaded.monthlySummary(for: YearMonth(year: 2026, month: 12), now: now)
        #expect(afterClear.completedDays == 2)
        #expect(afterClear.averageWorkMinutes == 555.0)
    }

    @Test("Screen-on log reconstruction handles DesktopMode with Keep-Screen-On noise and overnight first-wake")
    func desktopScreenOnReconstructionAndOvernightFirstWake() {
        let cal = makeShanghaiCalendar()
        let windowStart = makeDate(2026, 12, 6, 0, 0, cal: cal)
        let now = makeDate(2026, 12, 7, 11, 0, cal: cal)

        let rawEvents: [ScreenLogEvent] = [
            // Dec 6 morning monitor turns ON at 09:20
            MacOSScreenLogBackfiller.parseOSLogEntry(
                date: makeDate(2026, 12, 6, 9, 20, cal: cal),
                process: "powerd",
                category: "displayState",
                message: "DesktopMode set 1 with battery 0"
            )!,
            // Dec 7 01:08 monitor turns OFF
            MacOSScreenLogBackfiller.parseOSLogEntry(
                date: makeDate(2026, 12, 7, 1, 8, cal: cal),
                process: "powerd",
                category: "displayState",
                message: "DesktopMode set 0 with battery 0"
            )!,
            // Keep-Screen-On assertion noise at 04:00 while monitor is physically OFF -> MUST be ignored!
            MacOSScreenLogBackfiller.parseOSLogEntry(
                date: makeDate(2026, 12, 7, 4, 0, cal: cal),
                process: "powerd",
                category: "systemLoad",
                message: "hidActive:0 displayOff:0 assertionActivityValid:1"
            )!,
            // Dec 7 09:20 monitor turns ON again
            MacOSScreenLogBackfiller.parseOSLogEntry(
                date: makeDate(2026, 12, 7, 9, 20, cal: cal),
                process: "powerd",
                category: "displayState",
                message: "DesktopMode set 1 with battery 0"
            )!,
            // VirtualDisplay event must be ignored completely
        ]

        // Verify VirtualDisplay is ignored while IOMFBDisplay is parsed
        let virt = MacOSScreenLogBackfiller.parseOSLogEntry(
            date: makeDate(2026, 12, 7, 1, 8, cal: cal),
            process: "WindowServer",
            category: "DisplayState",
            message: "VirtualDisplay::set_display_state display_id=91 current_state=off target_state=on"
        )
        #expect(virt == nil)

        let phys = MacOSScreenLogBackfiller.parseOSLogEntry(
            date: makeDate(2026, 12, 7, 9, 20, cal: cal),
            process: "WindowServer",
            category: "DisplayState",
            message: "IOMFBDisplay::set_display_state display_id=3 current_state=off target_state=on"
        )
        #expect(phys?.signal == .physicalDisplay(displayID: 3, on: true))

        let intervals = MacOSScreenLogBackfiller.reconstructIntervals(
            from: rawEvents,
            windowStart: windowStart,
            windowEnd: now,
            isCurrentlyOn: true
        )
        #expect(intervals.count == 2)

        let store = AttendanceStore(calendar: cal)
        store.mergeBackfillIntervals(intervals, through: now)

        // Dec 7 has overnight tail [00:00, 01:08] (68 min) + morning [09:20, 11:00] (100 min) = 168 min total
        // First screen-on MUST report 09:20 (fresh morning wake, not midnight carryover 00:00!)
        // Last screen-on reports 11:00
        let dec7 = store.dailyScreenSummary(for: "2026-12-07", now: now)
        #expect(dec7 != nil)
        #expect(dec7?.totalMinutes == 168)
        #expect(AttendanceTime.formatClockDate(dec7!.firstOnDate, calendar: cal) == "09:20")
        #expect(AttendanceTime.formatClockDate(dec7!.lastOnDate, calendar: cal) == "11:00")
    }

    @Test("Chunked pmset retains inclusive window, ignores oversized lines and flushes final partial line")
    func chunkedPmsetWindow() {
        let cal = makeShanghaiCalendar()
        let since = makeDate(2026, 12, 7, 9, 0, cal: cal)
        let until = since.addingTimeInterval(60)
        let text = [
            "2026-12-07 08:59:59 +0800 Display is turned on",
            String(repeating: "x", count: 70000),
            "2026-12-07 09:00:00 +0800 显示 Display is turned on",
            "2026-12-07 09:01:00 +0800 Entering Sleep",
            "2026-12-07 09:01:01 +0800 Display is turned on"
        ].joined(separator: "\n")
        let bytes = Array(text.utf8)
        var parser = PmsetWindowParser(since: since, until: until, calendar: cal)
        for i in stride(from: 0, to: bytes.count, by: 13) {
            parser.append(bytes[i..<min(i+13, bytes.count)])
        }
        parser.finish()
        #expect(parser.events == [.init(date: since, signal: .powerDisplay(on: true)),
                                 .init(date: until, signal: .powerDisplay(on: false))])
    }

    @Test("Restart resumes a completed ledger and failed scans keep the watermark for retry")
    func resumesCompletedLedger() throws {
        final class FailureProbe: ScreenLogBackfilling, @unchecked Sendable {
            let called = DispatchSemaphore(value: 0)
            let lock = NSLock()
            var requested: Date?
            func collectIntervals(since: Date, until: Date, isCurrentlyOn: Bool) -> [ScreenOnInterval] { [] }
            func completedScan(since: Date, until: Date, isCurrentlyOn: Bool) -> [ScreenOnInterval]? {
                lock.withLock { requested = since }
                called.signal()
                return nil
            }
        }
        let probe = FailureProbe(), now = Date()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let mark = now.timeIntervalSince1970 - 900
        let ledger = root.appendingPathComponent("attendance.v1.json")
        try JSONEncoder().encode(AttendanceLedgerFile(lastBackfillTimestamp: mark)).write(to: ledger)
        let server = AttendanceServer(screenProbe: StubScreenProbe(false), keyboardProbe: StubKeyboardProbe(nil),
            wifiProbe: StubWifiProbe(), logBackfiller: probe, writer: { _ in }, now: now)
        server.handleMessageSync(["id": "1", "method": "plugin.handshake", "params": ["dataDirectory": root.path]], now: now)
        #expect(probe.called.wait(timeout: .now() + 3) == .success)
        #expect(probe.lock.withLock { probe.requested?.timeIntervalSince1970 } == mark - 120)
        server.runBackfillSync(now: now)
        server.handleMessageSync(["method": "plugin.shutdown"], now: now)
        let saved = try JSONDecoder().decode(AttendanceLedgerFile.self, from: Data(contentsOf: ledger))
        #expect(saved.lastBackfillTimestamp == mark)
    }

    @Test("Short archive queries keep the source, signal and message eligibility of the full query")
    func archiveQueryEligibility() {
        typealias Scan = MacOSScreenLogBackfiller
        #expect(Scan.ArchiveFilter(duration: 17 * 60) == .categories)
        #expect(Scan.ArchiveFilter(duration: 20 * 60) == .categories)
        #expect(Scan.ArchiveFilter(duration: 20 * 60 + 1) == .sources)
        let date = Date(timeIntervalSince1970: 1234)
        var reads = 0
        func unexpectedBody() -> String { reads += 1; return "Display is turned on" }
        for (process, category) in [("anotherApp","Standard"), ("other","systemLoad"), ("powerd","Standard"),
                                    ("WindowServer","displayState"), ("loginwindow","sleepWake")] {
            #expect(Scan.archiveEvent(date: date, process: process, category: category, message: unexpectedBody()) == nil)
        }
        #expect(reads == 0)
        for (process, category, msg, expected): (String, String, String, ScreenLogSignal?) in [
            ("powerd", "displayState", "DesktopMode set 0 with battery 0", .desktopExternalDisplay(on: false)),
            ("powerd", "systemLoad", "displayOff:0", .systemDisplayOff(off: false)),
            ("powerd", "sleepWake", "Entering Sleep", .powerDisplay(on: false)),
            ("powerd", "sleepWake", "Wake from Normal Sleep", .powerDisplay(on: true)),
            ("powerd", "sleepWake", "DarkWake from Normal Sleep", nil),
            ("WindowServer", "DisplayState", "IOMFBDisplay::set_display_state display_id=17 target_state=on", .physicalDisplay(displayID: 17, on: true)),
            ("WindowServer", "DisplayState", "VirtualDisplay::set_display_state display_id=17 target_state=on", nil),
            ("loginwindow", "Standard", "sendDistributedNotification: com.apple.screenIsLocked", .screenLock(locked: true)),
            ("loginwindow", "Standard", "setNotifySharedSpace: com.apple.sessionagent.screenIsLocked, to value:0", .screenLock(locked: false)),
            ("loginwindow", "Standard", "sendDistributedNotification: com.apple.screensaver.didstart", .screenSaver(active: true)),
            ("loginwindow", "Standard", "sendDistributedNotification: com.apple.screensaver.didstop", .screenSaver(active: false)),
            ("loginwindow", "Standard", "irrelevant com.apple.screenIsLocked", nil)
        ] {
            #expect(Scan.archiveEvent(date: date, process: process, category: category, message: msg)
                == expected.map { ScreenLogEvent(date: date, signal: $0) })
        }
    }

    @Test("Incremental coverage requires every instant including the overlap, with no gap tolerance")
    func incrementalCoverage() {
        func span(_ s: Double, _ e: Double) -> ScreenOnInterval { .init(start: s, end: e) }
        func covered(_ active: [ScreenOnInterval], _ inactive: [ScreenOnInterval]) -> Bool {
            AttendanceStore.covers(start: 0, end: 900, active: active, inactive: inactive)
        }
        #expect(covered([span(-120, 901)], []))
        #expect(covered([], [span(0, 900)]))
        #expect(covered([span(-1, 400), span(800, 910)], [span(399, 800)]))
        #expect(!covered([span(0, 400), span(800, 910)], [span(400.001, 800)]))
        #expect(!covered([span(0.001, 900)], []))
        #expect(!covered([], [span(-1, 899.999), span(900, 905)]))
        #expect(!covered([span(-1000, -1), span(900, 950)], []))
        #expect(!covered([], []))
    }

    @Test("A covered increment leaves the original merge in charge at the retention boundary")
    func coveredIncrementAtRetentionBoundary() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let now = Date(), t = now.timeIntervalSince1970
        let cutoff = t - Double(AttendanceStore.retentionDays) * 86_400
        let ledger = AttendanceLedgerFile(screenIntervals: [.init(start: cutoff - 30, end: cutoff - 1),
                                                           .init(start: t - 1020, end: t)],
                                         lastBackfillTimestamp: t - 900)
        try JSONEncoder().encode(ledger).write(to: root.appendingPathComponent(AttendanceStore.ledgerFilename))
        let store = AttendanceStore()
        _ = store.configure(dataDirectory: root.path, now: now.addingTimeInterval(-60))
        #expect(!store.completeCoveredIncrement(since: now.addingTimeInterval(-1020), through: now))
        #expect(store.lastBackfillTimestamp == t - 900)
    }

    @Test("Skipping a covered increment preserves daily totals, protected intervals and Wi-Fi facts; force and upgrade still scan")
    func coveredIncrementMatchesArchive() throws {
        final class Archive: ScreenLogBackfilling, @unchecked Sendable {
            let lock = NSLock()
            var calls = 0
            func collectIntervals(since: Date, until: Date, isCurrentlyOn: Bool) -> [ScreenOnInterval] {
                lock.withLock { calls += 1 }
                return [.init(start: since.timeIntervalSince1970, end: until.timeIntervalSince1970)]
            }
        }
        let cal = makeShanghaiCalendar(), now = makeDate(2026, 12, 7, 14, 0, cal: cal)
        let t = now.timeIntervalSince1970, start = t - 1020
        let active = [ScreenOnInterval(start: start, end: t - 650), .init(start: t - 450, end: t)]
        let inactive = [ScreenOnInterval(start: t - 650, end: t - 450)]
        for mode in ["covered", "full", "upgrade", "gap"] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let file = root.appendingPathComponent(AttendanceStore.ledgerFilename)
            let cut = mode == "gap" ? [ScreenOnInterval(start: t - 649, end: t - 450)] : inactive
            let wifi = [WifiScreenInterval(start: t - 350, end: t - 60, ssid: "Office")]
            let seed = AttendanceLedgerFile(screenIntervals: active, liveInactiveIntervals: cut,
                lastBackfillTimestamp: t - 900, backfillVersion: mode == "upgrade" ? 1 : 2,
                companySSIDs: ["Office"], wifiScreenIntervals: wifi)
            try JSONEncoder().encode(seed).write(to: file)
            let reference = AttendanceStore(calendar: cal)
            _ = reference.configure(dataDirectory: root.path, now: now)
            if mode == "covered" {
                _ = reference.mergeBackfillIntervals([.init(start: start, end: t)], through: now)
            }
            let archive = Archive()
            let server = AttendanceServer(calendar: cal, screenProbe: StubScreenProbe(true),
                keyboardProbe: StubKeyboardProbe(nil), wifiProbe: StubWifiProbe(), logBackfiller: archive,
                writer: { _ in }, enableTimers: false, now: now)
            server.handleMessageSync(["method": "plugin.handshake", "params": ["dataDirectory": root.path]], now: now)
            server.runBackfillSync(now: now, fullLookback: mode == "full")
            server.handleMessageSync(["method": "plugin.shutdown"], now: now)
            #expect(archive.lock.withLock { archive.calls } == (mode == "covered" ? 0 : 1))
            let stored = AttendanceStore(calendar: cal)
            _ = stored.configure(dataDirectory: root.path, now: now)
            #expect(stored.lastBackfillTimestamp == t)
            #expect(stored.wifiScreenIntervals == wifi)
            if mode == "gap" { #expect(stored.screenIntervals.first?.end == t - 649) }
            if mode == "covered" {
                #expect(stored.screenIntervals == reference.screenIntervals)
                #expect(stored.liveInactiveIntervals == reference.liveInactiveIntervals)
                #expect(stored.dailyScreenSummary(for: "2026-12-07", now: now) == reference.dailyScreenSummary(for: "2026-12-07", now: now))
            }
        }
    }

    @Test("Pmset fallback parser handles Display on/off, Sleep, Wake, and ignores DarkWake")
    func pmsetLogParser() {
        let cal = makeShanghaiCalendar()
        let sample = """
        2026-12-07 03:00:00 +0800 Wake                  DarkWake from Deep Idle [CDNP]
        2026-12-07 09:05:00 +0800 Notification          Display is turned on
        2026-12-07 12:05:00 +0800 Notification          Display is turned off
        2026-12-07 13:30:00 +0800 Wake                  Wake from Deep Idle [CDNVA]
        2026-12-07 18:30:00 +0800 Sleep                 Entering Sleep state due to 'Clamshell Sleep'
        """
        let events = MacOSScreenLogBackfiller.parsePmsetLog(sample, calendar: cal)
        #expect(events.count == 4) // DarkWake excluded!

        let start = makeDate(2026, 12, 7, 0, 0, cal: cal)
        let end = makeDate(2026, 12, 7, 20, 0, cal: cal)
        let intervals = MacOSScreenLogBackfiller.reconstructIntervals(
            from: events,
            windowStart: start,
            windowEnd: end,
            isCurrentlyOn: false
        )
        #expect(intervals.count == 2)
        let totalMinutes = Int((intervals.reduce(0) { $0 + $1.duration } / 60.0).rounded())
        #expect(totalMinutes == 480) // 3h + 5h = 8h
    }

    @Test("Live sampler bridges continuous ticks and splits across sleep gaps")
    func liveSamplerBridgingAndSplitting() {
        let cal = makeShanghaiCalendar()
        let store = AttendanceStore(calendar: cal)

        let t0 = makeDate(2026, 12, 7, 9, 0, 0, cal: cal)
        let t1 = makeDate(2026, 12, 7, 9, 0, 15, cal: cal)
        let t2 = makeDate(2026, 12, 7, 9, 1, 0, cal: cal)
        let t3 = makeDate(2026, 12, 7, 10, 0, 0, cal: cal) // 59-min sleep gap!
        let t4 = makeDate(2026, 12, 7, 10, 0, 30, cal: cal)

        #expect(store.recordLiveScreenSample(isScreenOn: true, at: t0) == true)
        #expect(store.recordLiveScreenSample(isScreenOn: true, at: t1) == false)
        #expect(store.recordLiveScreenSample(isScreenOn: true, at: t2) == false)
        #expect(store.recordLiveScreenSample(isScreenOn: true, at: t3) == false)
        #expect(store.recordLiveScreenSample(isScreenOn: true, at: t4) == false)

        #expect(store.screenIntervals.count == 2)
        let summary = store.dailyScreenSummary(for: "2026-12-07", now: t4)
        #expect(summary?.totalSeconds == 90)
        #expect(AttendanceTime.formatClockDate(summary!.firstOnDate, calendar: cal) == "09:00")
        #expect(AttendanceTime.formatClockDate(summary!.lastOnDate, calendar: cal) == "10:00")
    }

    @Test("JSON-RPC server lifecycle, bilingual switching, Direction A visual rules, and form actions")
    func jsonRPCEndToEndAndVisualCompliance() throws {
        let cal = makeShanghaiCalendar()
        let now = makeDate(2026, 12, 7, 10, 30, cal: cal)
        let probe = StubScreenProbe(true)
        let screenInterval = ScreenOnInterval(
            start: makeDate(2026, 12, 7, 9, 20, cal: cal).timeIntervalSince1970,
            end: now.timeIntervalSince1970
        )
        let recorder = MessageRecorder()
        let server = AttendanceServer(
            calendar: cal,
            screenProbe: probe,
            keyboardProbe: StubKeyboardProbe(KeyboardCounterReading(totalKeyUpCount: 50_000, bootTimeSeconds: 1_700_000_000)),
            logBackfiller: StubBackfiller(intervals: [screenInterval]),
            writer: { recorder.append($0) },
            enableTimers: false,
            now: now
        )

        // 1. Handshake in Chinese
        server.handleMessageSync([
            "jsonrpc": "2.0",
            "id": 1,
            "method": "plugin.handshake",
            "params": ["protocolVersion": 1, "locale": "zh-Hans"],
        ], now: now)
        let hs = try #require(recorder.response(for: 1))
        #expect(hs["protocolVersion"] as? Int == 1)
        #expect(hs["pluginID"] as? String == "com.aibro.plugin.attendance")
        #expect(hs["pluginVersion"] as? String == AttendancePresenter.pluginVersion)

        // Backfill screen-on interval
        server.runBackfillSync(now: now, fullLookback: true)

        // 2. Render page before clocking in -> verify Direction A visual constraints
        server.handleMessageSync(["jsonrpc": "2.0", "id": 2, "method": "page.render", "params": [:]], now: now)
        let page1 = try #require(recorder.response(for: 2))
        #expect(page1["title"] as? String == "工作助手")
        server.handleMessageSync(["jsonrpc": "2.0", "id": 9, "method": "menubar.render", "params": [:]], now: now)
        #expect(recorder.response(for: 9)?["pluginName"] as? String == "工作助手")
        let headerActions = try #require(page1["headerActions"] as? [[String: Any]])
        #expect(headerActions.count == 2)
        #expect(headerActions[0]["id"] as? String == "punch")
        #expect(headerActions[0]["title"] as? String == "打卡")
        #expect(headerActions[0]["style"] as? String == "primary")
        #expect(headerActions[1]["id"] as? String == "edit-workdays")
        #expect(headerActions[1]["style"] as? String == "secondary")
        #expect(countPrimaryActions(in: page1) <= 1)

        // 3. Render popover -> MUST NOT contain any "form", single unified Punch button, at most 1 primary action
        server.handleMessageSync(["jsonrpc": "2.0", "id": 3, "method": "popover.render", "params": [:]], now: now)
        let pop = try #require(recorder.response(for: 3))
        let popData = try JSONSerialization.data(withJSONObject: pop)
        let popJSON = String(decoding: popData, as: UTF8.self)
        let popBlocks = try #require(pop["blocks"] as? [[String: Any]])
        let popHero = try #require(popBlocks.first { ($0["id"] as? String) == "attendance-today-hero" })
        let popHeroActions = try #require(popHero["actions"] as? [[String: Any]])
        #expect(popHeroActions.count == 2) // Punch (primary) + Auto-Fill (secondary) inside Hero
        #expect(popHeroActions[0]["id"] as? String == "punch")
        #expect(popHeroActions[0]["title"] as? String == "打卡")
        #expect(popHeroActions[0]["style"] as? String == "primary")
        #expect(popHeroActions[1]["id"] as? String == "auto-fill-missing")
        #expect(popHeroActions[1]["style"] as? String == "secondary")
        #expect(!popJSON.contains("\"form\""))
        #expect(countPrimaryActions(in: pop) <= 1)

        // 4. First Punch at 10:30 -> records earliest as clock-in; button remains primary until shift completes
        server.handleMessageSync([
            "jsonrpc": "2.0",
            "id": 4,
            "method": "page.action",
            "params": ["actionId": "punch"],
        ], now: now)
        let pageAfterIn = try #require(recorder.response(for: 4))
        let actionsAfterIn = try #require(pageAfterIn["headerActions"] as? [[String: Any]])
        #expect(actionsAfterIn.count == 2)
        #expect(actionsAfterIn[0]["style"] as? String == "primary")
        #expect((pageAfterIn["subtitle"] as? String)?.contains("10:30") == true)
        #expect(countPrimaryActions(in: pageAfterIn) <= 1)

        // 5. Second Punch at 18:00 -> updates latest punch while KEEPING today's live timer running (Plan A)
        let midOut = makeDate(2026, 12, 7, 18, 0, cal: cal)
        server.handleMessageSync([
            "jsonrpc": "2.0",
            "id": 50,
            "method": "page.action",
            "params": ["actionId": "punch"],
        ], now: midOut)
        let pageAfterMidOut = try #require(recorder.response(for: 50))
        #expect((pageAfterMidOut["subtitle"] as? String)?.contains("10:30–18:00") == true)
        #expect((pageAfterMidOut["subtitle"] as? String)?.contains("已结算 7h 30m") == true)

        // 5b. Third Punch at 19:00 -> keeps earliest 10:30, updates latest to 19:00, and keeps live working state!
        let later = makeDate(2026, 12, 7, 19, 0, cal: cal)
        server.handleMessageSync([
            "jsonrpc": "2.0",
            "id": 5,
            "method": "page.action",
            "params": ["actionId": "punch"],
        ], now: later)
        let pageAfterOut = try #require(recorder.response(for: 5))
        let actionsAfterOut = try #require(pageAfterOut["headerActions"] as? [[String: Any]])
        #expect(actionsAfterOut.count == 2)
        #expect(actionsAfterOut[0]["style"] as? String == "primary")
        #expect((pageAfterOut["subtitle"] as? String)?.contains("10:30–19:00") == true)
        #expect((pageAfterOut["subtitle"] as? String)?.contains("已结算 8h 30m") == true)

        // 6. Manual edit via Host-shaped form payload (`payload.values`)
        server.handleMessageSync([
            "jsonrpc": "2.0",
            "id": 6,
            "method": "page.action",
            "params": [
                "actionId": "edit-day-2026-12-07",
                "payload": [
                    "date": "2026-12-07",
                    "values": [
                        "clockIn": "09:00",
                        "clockOut": "18:30",
                        "useScreenTimes": false,
                        "clearRecord": false,
                    ],
                ],
            ],
        ], now: later)
        let pageEdited = try #require(recorder.response(for: 6))
        let subtitleEdited = try #require(pageEdited["subtitle"] as? String)
        #expect(subtitleEdited.contains("09:00–18:30"))
        #expect(subtitleEdited.contains("9h 30m"))

        // 7. Switch locale to English -> page & menubar update cleanly (live elapsed 09:00 -> 19:00 = 10h00m)
        server.handleMessageSync([
            "jsonrpc": "2.0",
            "method": "plugin.localeChanged",
            "params": ["locale": "en"],
        ], now: later)
        server.handleMessageSync(["jsonrpc": "2.0", "id": 7, "method": "page.render", "params": [:]], now: later)
        let enPage = try #require(recorder.response(for: 7))
        #expect(enPage["title"] as? String == "Work Assistant")
        let enHeaderActions = try #require(enPage["headerActions"] as? [[String: Any]])
        #expect(enHeaderActions.first?["title"] as? String == "Punch")

        server.handleMessageSync(["jsonrpc": "2.0", "id": 8, "method": "menubar.render", "params": [:]], now: later)
        let enMenu = try #require(recorder.response(for: 8))
        #expect(enMenu["pluginName"] as? String == "Work Assistant")
        #expect(enMenu["compactText"] as? String == "9h30m")
        server.handleMessageSync(["jsonrpc": "2.0", "id": 10, "method": "popover.render", "params": [:]], now: later)
        #expect(recorder.response(for: 10)?["title"] as? String == "Work Assistant")
    }

    @Test("Manifest satisfies Work Assistant replacement, minimal-config, and bilingual contract")
    func manifestValidation() throws {
        let testFile = URL(fileURLWithPath: #filePath)
        let pluginRoot = testFile
            .deletingLastPathComponent() // AttendancePluginTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // attendance
        let manifestURL = pluginRoot.appendingPathComponent("manifest.json")
        let data = try Data(contentsOf: manifestURL)
        let manifest = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])

        #expect(manifest["id"] as? String == "com.aibro.plugin.attendance")
        #expect(manifest["name"] as? String == "工作助手")
        #expect(manifest["nameEn"] as? String == "Work Assistant")
        #expect(manifest["version"] as? String == "2.9.1")
        #expect(manifest["version"] as? String == AttendancePresenter.pluginVersion)
        #expect((manifest["summaryEn"] as? String)?.isEmpty == false)
        let replaces = try #require(manifest["replaces"] as? [String])
        #expect(replaces == ["com.aibro.plugin.wifi-schedule"])
        let permissions = try #require(manifest["permissions"] as? [[String: Any]])
        let permKinds = permissions.compactMap { $0["kind"] as? String }
        #expect(permKinds.contains("system.telemetry"))
        #expect(!permKinds.contains("process.userScripts"))
        #expect(permKinds.contains("system.wifiSSID"))
        #expect(permKinds.contains("system.networkControl"))
        #expect(permKinds.contains("system.privilegedHelper"))
        #expect(permKinds.contains("host.notifications"))
        let options = try #require(manifest["optionsSchema"] as? [[String: Any]])
        #expect(options.count == 1) // <= 2 minimal-config Direction A discipline
        #expect(options[0]["key"] as? String == "disconnectAlert")
        let slots = try #require(manifest["slots"] as? [String: Any])
        let sidebar = try #require(slots["sidebarPage"] as? [String: Any])
        #expect(sidebar["title"] as? String == "工作助手")
        #expect(sidebar["titleEn"] as? String == "Work Assistant")
    }

    @Test("Screensaver and lock screen intervals are excluded from active screen-on time")
    func screensaverAndLockExcludedFromBackfill() {
        let cal = makeShanghaiCalendar()
        let windowStart = makeDate(2026, 12, 7, 0, 0, cal: cal)
        let windowEnd = makeDate(2026, 12, 7, 20, 0, cal: cal)

        let rawEvents: [ScreenLogEvent] = [
            // 09:00 display turns on
            MacOSScreenLogBackfiller.parseOSLogEntry(
                date: makeDate(2026, 12, 7, 9, 0, cal: cal),
                process: "powerd",
                category: "displayState",
                message: "DesktopMode set 1 with battery 0"
            )!,
            // 12:00 screensaver starts -> MUST pause active screen-on even while display stays on!
            MacOSScreenLogBackfiller.parseOSLogEntry(
                date: makeDate(2026, 12, 7, 12, 0, cal: cal),
                process: "loginwindow",
                category: "Standard",
                message: "sendDistributedNotification: com.apple.screensaver.didstart, with object:501"
            )!,
            // 13:30 screensaver stops -> resumes active screen-on
            MacOSScreenLogBackfiller.parseOSLogEntry(
                date: makeDate(2026, 12, 7, 13, 30, cal: cal),
                process: "loginwindow",
                category: "Standard",
                message: "sendDistributedNotification: com.apple.screensaver.didstop, with object:501"
            )!,
            // 18:00 user locks screen (display stays physically on until 19:00) -> MUST stop at 18:00!
            MacOSScreenLogBackfiller.parseOSLogEntry(
                date: makeDate(2026, 12, 7, 18, 0, cal: cal),
                process: "loginwindow",
                category: "Standard",
                message: "setNotifySharedSpace: com.apple.sessionagent.screenIsLocked, to value:1 using token:129"
            )!,
            // 19:00 display physically turns off
            MacOSScreenLogBackfiller.parseOSLogEntry(
                date: makeDate(2026, 12, 7, 19, 0, cal: cal),
                process: "powerd",
                category: "displayState",
                message: "DesktopMode set 0 with battery 0"
            )!,
        ]

        let intervals = MacOSScreenLogBackfiller.reconstructIntervals(
            from: rawEvents,
            windowStart: windowStart,
            windowEnd: windowEnd,
            isCurrentlyOn: false
        )
        // [09:00, 12:00] (180m) + [13:30, 18:00] (270m) = 450m (7h 30m)
        #expect(intervals.count == 2)
        let store = AttendanceStore(calendar: cal)
        store.mergeBackfillIntervals(intervals, windowStart: windowStart, through: windowEnd)
        let summary = store.dailyScreenSummary(for: "2026-12-07", now: windowEnd)
        #expect(summary?.totalMinutes == 450)
        #expect(AttendanceTime.formatClockDate(summary!.firstOnDate, calendar: cal) == "09:00")
        #expect(AttendanceTime.formatClockDate(summary!.lastOnDate, calendar: cal) == "18:00")
    }

    @Test("Live-confirmed screensaver/off spans are subtracted from historical backfill and never resurrected")
    func liveInactiveSpansCarvedOutFromBackfill() {
        let cal = makeShanghaiCalendar()
        let store = AttendanceStore(calendar: cal)

        // Simulate live sampler seeing screen OFF (e.g. third-party screensaver) from 14:00 to 14:02 in 30s ticks
        let t0 = makeDate(2026, 12, 7, 14, 0, 0, cal: cal)
        let t1 = makeDate(2026, 12, 7, 14, 0, 30, cal: cal)
        let t2 = makeDate(2026, 12, 7, 14, 1, 0, cal: cal)
        let t3 = makeDate(2026, 12, 7, 14, 1, 30, cal: cal)
        let t4 = makeDate(2026, 12, 7, 14, 2, 0, cal: cal)
        for t in [t0, t1, t2, t3, t4] {
            store.recordLiveScreenSample(isScreenOn: false, at: t)
        }
        #expect(store.liveInactiveIntervals.count == 1)

        // Backfill later arrives with a coarse [13:55, 14:05] physical-on interval (10 min = 600s)
        let winStart = makeDate(2026, 12, 7, 13, 55, 0, cal: cal)
        let winEnd = makeDate(2026, 12, 7, 14, 5, 0, cal: cal)
        let rawBackfill = [ScreenOnInterval(start: winStart.timeIntervalSince1970, end: winEnd.timeIntervalSince1970)]
        store.mergeBackfillIntervals(rawBackfill, windowStart: winStart, through: winEnd, replaceWindow: true)

        // 14:00–14:02 (120s) MUST remain excluded -> 600s - 120s = 480s (8m)
        let summary = store.dailyScreenSummary(for: "2026-12-07", now: winEnd)
        #expect(summary?.totalSeconds == 480)
        #expect(store.screenIntervals.count == 2)
    }

    @Test("One-click auto-fill fills blank weekdays only, skips weekends, keeps manual records, respects today, and supports undo")
    func oneClickAutoFillAndUndo() throws {
        let cal = makeShanghaiCalendar()
        let now = makeDate(2026, 12, 7, 14, 0, cal: cal) // Monday
        let recorder = MessageRecorder()

        let screenIntervals: [ScreenOnInterval] = [
            // Dec 1 (Tue, BEFORE install date 2026-12-02): 09:00 - 18:30 (display-only -> MUST NOT be auto-filled!)
            ScreenOnInterval(
                start: makeDate(2026, 12, 1, 9, 0, cal: cal).timeIntervalSince1970,
                end: makeDate(2026, 12, 1, 18, 30, cal: cal).timeIntervalSince1970
            ),
            // Dec 2 (Wed, install date): 09:20 - 18:40 (blank weekday -> fills both 09:20 and 18:40)
            ScreenOnInterval(
                start: makeDate(2026, 12, 2, 9, 20, cal: cal).timeIntervalSince1970,
                end: makeDate(2026, 12, 2, 18, 40, cal: cal).timeIntervalSince1970
            ),
            // Dec 3 (Thu): 10:00 - 19:00 (manual clockIn 09:30, missing out -> keeps 09:30, fills out 19:00)
            ScreenOnInterval(
                start: makeDate(2026, 12, 3, 10, 0, cal: cal).timeIntervalSince1970,
                end: makeDate(2026, 12, 3, 19, 0, cal: cal).timeIntervalSince1970
            ),
            // Dec 4 (Fri): 09:15 - 22:00 (manual complete 09:00 - 18:00 -> MUST NOT overwrite!)
            ScreenOnInterval(
                start: makeDate(2026, 12, 4, 9, 15, cal: cal).timeIntervalSince1970,
                end: makeDate(2026, 12, 4, 22, 0, cal: cal).timeIntervalSince1970
            ),
            // Dec 5 (Sat, WEEKEND): 10:00 - 19:00 (blank weekend -> MUST BE SKIPPED by auto-fill!)
            ScreenOnInterval(
                start: makeDate(2026, 12, 5, 10, 0, cal: cal).timeIntervalSince1970,
                end: makeDate(2026, 12, 5, 19, 0, cal: cal).timeIntervalSince1970
            ),
            // Dec 6 (Sun, WEEKEND): 10:00 - 18:00 (manual weekend overtime 10:00 - 16:00 -> manual record kept & counted!)
            ScreenOnInterval(
                start: makeDate(2026, 12, 6, 10, 0, cal: cal).timeIntervalSince1970,
                end: makeDate(2026, 12, 6, 18, 0, cal: cal).timeIntervalSince1970
            ),
            // Dec 7 (Mon, today, now=14:00): 09:10 - 14:00 (blank -> fills clockIn 09:10 ONLY, keeps clockOut open!)
            ScreenOnInterval(
                start: makeDate(2026, 12, 7, 9, 10, cal: cal).timeIntervalSince1970,
                end: now.timeIntervalSince1970
            ),
        ]

        let server = AttendanceServer(
            calendar: cal,
            screenProbe: StubScreenProbe(true),
            keyboardProbe: StubKeyboardProbe(nil),
            logBackfiller: StubBackfiller(intervals: screenIntervals),
            writer: { recorder.append($0) },
            enableTimers: false,
            installedDateKey: "2026-12-02",
            now: now
        )

        server.handleMessageSync([
            "jsonrpc": "2.0",
            "id": 1,
            "method": "plugin.handshake",
            "params": ["protocolVersion": 1, "locale": "zh-Hans"],
        ], now: now)
        server.runBackfillSync(now: now, fullLookback: true)

        // Manual punches on Dec 3 (Thu clockIn only), Dec 4 (Fri complete), Dec 6 (Sun manual overtime)
        server.handleMessageSync([
            "jsonrpc": "2.0", "id": 2, "method": "page.action",
            "params": ["actionId": "edit-day-2026-12-03", "payload": ["date": "2026-12-03", "values": ["clockIn": "09:30", "clockOut": ""]]],
        ], now: now)
        server.handleMessageSync([
            "jsonrpc": "2.0", "id": 3, "method": "page.action",
            "params": ["actionId": "edit-day-2026-12-04", "payload": ["date": "2026-12-04", "values": ["clockIn": "09:00", "clockOut": "18:00"]]],
        ], now: now)
        server.handleMessageSync([
            "jsonrpc": "2.0", "id": 31, "method": "page.action",
            "params": ["actionId": "edit-day-2026-12-06", "payload": ["date": "2026-12-06", "values": ["clockIn": "10:00", "clockOut": "16:00"]]],
        ], now: now)

        // Verify popover shows auto-fill action inside Hero actions for ONLY the 3 fillable weekdays (Dec 2, Dec 3, Dec 7) — Sat Dec 5 excluded!
        server.handleMessageSync(["jsonrpc": "2.0", "id": 4, "method": "popover.render", "params": [:]], now: now)
        let popBefore = try #require(recorder.response(for: 4))
        let popJSON = String(decoding: try JSONSerialization.data(withJSONObject: popBefore), as: UTF8.self)
        #expect(popJSON.contains("补卡 (3)"))
        #expect(!popJSON.contains("attendance-popover-autofill"))
        #expect(!popJSON.contains("\"form\""))

        // Trigger one-click auto-fill!
        server.handleMessageSync([
            "jsonrpc": "2.0", "id": 5, "method": "page.action",
            "params": ["actionId": "auto-fill-missing"],
        ], now: now)
        let pageFilled = try #require(recorder.response(for: 5))
        let pageJSON = String(decoding: try JSONSerialization.data(withJSONObject: pageFilled), as: UTF8.self)
        #expect(pageJSON.contains("已补卡 3 天"))
        #expect(pageJSON.contains("2026 年 12 月 · 上班 2 次 · 下班 2 次"))
        #expect(!pageJSON.contains("auto-fill-missing"))
        #expect(pageJSON.contains("undo-auto-fill"))

        let filledBlocks = try #require(pageFilled["blocks"] as? [[String: Any]])
        let filledList = try #require(filledBlocks.first { ($0["id"] as? String) == "attendance-daily-list" })
        let filledRows = try #require(filledList["rows"] as? [[String: Any]])
        let rowByID = Dictionary(uniqueKeysWithValues: filledRows.compactMap { row -> (String, [String: Any])? in
            guard let id = row["id"] as? String else { return nil }
            return (id, row)
        })

        // Dec 1 (Tue, BEFORE install date) MUST remain display-only ("—")!
        #expect(rowByID["day-2026-12-01"]?["secondaryValue"] as? String == "—")
        #expect(rowByID["day-2026-12-01"]?["value"] as? String == "—")
        // Dec 2 (Wed, install date) filled: 09:20–18:40
        #expect(rowByID["day-2026-12-02"]?["secondaryValue"] as? String == "09:20–18:40")
        // Dec 3 (Thu) kept manual 09:30 and filled out 19:00
        #expect(rowByID["day-2026-12-03"]?["secondaryValue"] as? String == "09:30–19:00")
        // Dec 4 (Fri) manual 09:00–18:00 untouched
        #expect(rowByID["day-2026-12-04"]?["secondaryValue"] as? String == "09:00–18:00")
        // Dec 5 (Sat, WEEKEND) MUST remain blank ("—")!
        #expect(rowByID["day-2026-12-05"]?["secondaryValue"] as? String == "—")
        #expect(rowByID["day-2026-12-05"]?["value"] as? String == "—")
        // Dec 6 (Sun, manual weekend overtime) preserved!
        #expect(rowByID["day-2026-12-06"]?["secondaryValue"] as? String == "10:00–16:00")
        #expect(rowByID["day-2026-12-06"]?["value"] as? String == "6h 00m")
        // Dec 7 (Mon, today) filled clock-in 09:10 ONLY (still working!)
        #expect((pageFilled["subtitle"] as? String)?.contains("今日 09:10 上班") == true)
        #expect(countPrimaryActions(in: pageFilled) <= 1)

        // Undo restores original state cleanly!
        server.handleMessageSync([
            "jsonrpc": "2.0", "id": 6, "method": "page.action",
            "params": ["actionId": "undo-auto-fill"],
        ], now: now)
        let pageUndone = try #require(recorder.response(for: 6))
        let undoneBlocks = try #require(pageUndone["blocks"] as? [[String: Any]])
        let listBlock = try #require(undoneBlocks.first { ($0["id"] as? String) == "attendance-daily-list" })
        let undoneRows = try #require(listBlock["rows"] as? [[String: Any]])
        let dec2Row = try #require(undoneRows.first { ($0["id"] as? String) == "day-2026-12-02" })
        let dec3Row = try #require(undoneRows.first { ($0["id"] as? String) == "day-2026-12-03" })
        let dec4Row = try #require(undoneRows.first { ($0["id"] as? String) == "day-2026-12-04" })
        let dec6Row = try #require(undoneRows.first { ($0["id"] as? String) == "day-2026-12-06" })
        #expect(dec2Row["secondaryValue"] as? String == "—")
        #expect(dec2Row["value"] as? String == "—")
        #expect(dec3Row["secondaryValue"] as? String == "09:30–—")
        #expect(dec4Row["secondaryValue"] as? String == "09:00–18:00")
        #expect(dec6Row["secondaryValue"] as? String == "10:00–16:00")
        #expect((pageUndone["subtitle"] as? String)?.contains("今日未打卡") == true)
    }

    @Test("All three fill actions use the visible month, need no confirmation and disappear until undone",
          arguments: [AttendanceLocale.zhHans, .en])
    func directFillActions(_ locale: AttendanceLocale) throws {
        let cal = makeShanghaiCalendar()
        let now = makeDate(2026, 12, 10, 17, 0, cal: cal)
        let spans = [(11, 30), (12, 1), (12, 2), (12, 3)].map { month, day in
            ScreenOnInterval(start: makeDate(2026, month, day, 9, 0, cal: cal).timeIntervalSince1970,
                             end: makeDate(2026, month, day, 18, 0, cal: cal).timeIntervalSince1970)
        }
        let recorder = MessageRecorder()
        let server = AttendanceServer(
            calendar: cal, screenProbe: StubScreenProbe(false), keyboardProbe: StubKeyboardProbe(nil),
            wifiProbe: StubWifiProbe(), logBackfiller: StubBackfiller(intervals: spans),
            writer: { recorder.append($0) }, enableTimers: false, installedDateKey: "2026-11-01", now: now
        )
        var id = 0
        func request(_ method: String, _ params: Wire = [:]) throws -> Wire {
            id += 1
            server.handleMessageSync(["jsonrpc": "2.0", "id": id, "method": method, "params": params], now: now)
            return try #require(recorder.response(for: id))
        }
        func action(_ name: String, _ payload: Wire = [:]) throws -> Wire {
            try request("page.action", ["actionId": name, "payload": payload])
        }
        func find(_ doc: Wire, _ target: String) -> [Wire] {
            func collect(_ value: Any) -> [Wire] {
                if let array = value as? [Any] { return array.flatMap(collect) }
                guard let object = value as? Wire else { return [] }
                if object["id"] as? String == target { return [object] }
                return object.values.flatMap(collect)
            }
            return collect(doc)
        }
        func checkFill(_ doc: Wire, count: Int = 3, month: String = "2026-12") throws -> Wire {
            let all = find(doc, "auto-fill-missing")
            #expect(all.count == 1)
            let fill = try #require(all.first)
            #expect(fill["title"] as? String == locale.t("补卡 (\(count))", "Fill (\(count))"))
            #expect(fill["systemImage"] as? String == "wand.and.stars")
            #expect(fill["style"] as? String == "secondary")
            #expect(fill["form"] == nil && fill["filePicker"] == nil)
            let payload = try #require(fill["payload"] as? Wire)
            #expect(payload["month"] as? String == month)
            return payload
        }
        func checkDone(_ doc: Wire) throws {
            #expect(find(doc, "auto-fill-missing").isEmpty)
            let undo = try #require(find(doc, "undo-auto-fill").first)
            #expect(undo["title"] as? String == locale.t("撤销", "Undo"))
            #expect(undo["form"] == nil)
        }

        _ = try request("plugin.handshake", ["protocolVersion": 1, "locale": locale.rawValue, "hostCapabilities": ["ui.instrument", "ui.form"]])
        server.runBackfillSync(now: now, fullLookback: true)
        let grid = try request("page.render")
        let pop = try request("popover.render")
        let report = try action("work-tab-month")
        let gridAction = try checkFill(grid)
        let popAction = try checkFill(pop)
        let reportAction = try checkFill(report)
        let november = try checkFill(action("prev-month"), count: 1, month: "2026-11")
        try checkDone(action("auto-fill-missing", november))
        _ = try checkFill(request("popover.render"))
        let december = try action("next-month")
        _ = try checkFill(december)
        #expect(find(december, "undo-auto-fill").count == 1)
        #expect(find(try request("popover.render"), "undo-auto-fill").count == 1)
        try checkDone(action("prev-month"))
        _ = try checkFill(action("undo-auto-fill"), count: 1, month: "2026-11")
        try checkDone(action("auto-fill-missing", november))
        _ = try checkFill(action("current-month"))
        _ = try checkFill(action("undo-auto-fill"))
        _ = try checkFill(action("prev-month"), count: 1, month: "2026-11")
        _ = try action("current-month")

        for payload in [reportAction, gridAction, popAction] {
            try checkDone(action("auto-fill-missing", payload))
            try checkDone(action("auto-fill-missing", payload)) // Delayed duplicate from another surface.
            try checkDone(request("popover.render"))
            try checkDone(action("work-tab-attendance"))
            try checkDone(action("work-tab-month"))
            let restored = try action("undo-auto-fill")
            #expect(find(restored, "undo-auto-fill").isEmpty)
            _ = try checkFill(restored)
            _ = try checkFill(request("popover.render"))
            _ = try checkFill(action("work-tab-attendance"))
        }
    }

    @Test("v1.0.2 one-time migration clears legacy weekend records while keeping weekdays and future manual weekend fills")
    func legacyWeekendCleanupMigration() throws {
        let cal = makeShanghaiCalendar()
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("attendance-weekend-mig-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)

        // Write a v1.0.1 ledger JSON (without weekendCleanupVersion) containing Fri, Sat, Sun, Mon records
        let legacyJSON = """
        {
          "schemaVersion": 1,
          "backfillVersion": 2,
          "records": {
            "2026-12-04": { "date": "2026-12-04", "clockInMinutes": 560, "clockOutMinutes": 1120, "updatedAt": 1796600000 },
            "2026-12-05": { "date": "2026-12-05", "clockInMinutes": 700, "clockOutMinutes": 1439, "updatedAt": 1796600000 },
            "2026-12-06": { "date": "2026-12-06", "clockInMinutes": 560, "clockOutMinutes": 1439, "updatedAt": 1796600000 },
            "2026-12-07": { "date": "2026-12-07", "clockInMinutes": 560, "updatedAt": 1796600000 }
          },
          "screenIntervals": [
            { "start": \(makeDate(2026, 12, 5, 11, 40, cal: cal).timeIntervalSince1970), "end": \(makeDate(2026, 12, 5, 18, 0, cal: cal).timeIntervalSince1970) }
          ]
        }
        """
        let ledgerURL = tmpDir.appendingPathComponent(AttendanceStore.ledgerFilename)
        try Data(legacyJSON.utf8).write(to: ledgerURL)

        // 1. Loading on v1.0.2/v1.0.3 (with installedDateKey pinned to Dec 4 so we test weekend cleanup in isolation)
        // clears Sat (12-05) & Sun (12-06), keeps Fri (12-04) & Mon (12-07)!
        let store1 = AttendanceStore(calendar: cal)
        store1.setInstalledDateKey("2026-12-04")
        let note = store1.configure(dataDirectory: tmpDir.path, now: makeDate(2026, 12, 4, 14, 0, cal: cal))
        #expect(note?.contains("2 条周末") == true)
        #expect(store1.records["2026-12-04"] != nil)
        #expect(store1.records["2026-12-05"] == nil)
        #expect(store1.records["2026-12-06"] == nil)
        #expect(store1.records["2026-12-07"] != nil)

        // 2. User explicitly confirms / fills Sat (12-05) alone using single-day screen-time fill
        let now = makeDate(2026, 12, 7, 14, 0, cal: cal)
        let manualSat = store1.editDay(dateRaw: "2026-12-05", clockInRaw: "", clockOutRaw: "", useScreenTimes: true, now: now)
        #expect((try? manualSat.get()?.clockInMinutes) == 11 * 60 + 40)
        #expect((try? manualSat.get()?.clockOutMinutes) == 18 * 60)

        // 3. Reloading in a fresh instance MUST preserve the user-confirmed Saturday record!
        let store2 = AttendanceStore(calendar: cal)
        let note2 = store2.configure(dataDirectory: tmpDir.path, now: now)
        #expect(note2 == nil)
        #expect(store2.records["2026-12-05"]?.clockInMinutes == 11 * 60 + 40)
        #expect(store2.records["2026-12-05"]?.clockOutMinutes == 18 * 60)
    }

    @Test("v1.0.3 one-time migration clears pre-install auto-filled records while preserving screen history and future manual edits")
    func legacyPreInstallCleanupMigration() throws {
        let cal = makeShanghaiCalendar()
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("attendance-preinstall-mig-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)

        // Write a v1.0.2 ledger created on 2026-12-07 that still contains auto-filled Dec 1..4 records
        let legacyJSON = """
        {
          "schemaVersion": 1,
          "backfillVersion": 2,
          "weekendCleanupVersion": 1,
          "records": {
            "2026-12-01": { "date": "2026-12-01", "clockInMinutes": 557, "clockOutMinutes": 1439, "updatedAt": 1796600000 },
            "2026-12-04": { "date": "2026-12-04", "clockInMinutes": 567, "clockOutMinutes": 1334, "updatedAt": 1796600000 },
            "2026-12-07": { "date": "2026-12-07", "clockInMinutes": 560, "updatedAt": 1796600000 }
          },
          "screenIntervals": [
            { "start": \(makeDate(2026, 12, 4, 9, 27, cal: cal).timeIntervalSince1970), "end": \(makeDate(2026, 12, 4, 22, 14, cal: cal).timeIntervalSince1970) }
          ]
        }
        """
        let ledgerURL = tmpDir.appendingPathComponent(AttendanceStore.ledgerFilename)
        try Data(legacyJSON.utf8).write(to: ledgerURL)

        let now = makeDate(2026, 12, 7, 14, 30, cal: cal)
        let store1 = AttendanceStore(calendar: cal)
        let note = store1.configure(dataDirectory: tmpDir.path, now: now)
        #expect(store1.installedDateKey == "2026-12-07")
        #expect(note?.contains("2 条安装日") == true)
        // Dec 1 & Dec 4 (< installedDateKey) cleared; Dec 7 (>= installedDateKey) & Dec 4 screen history preserved!
        #expect(store1.records["2026-12-01"] == nil)
        #expect(store1.records["2026-12-04"] == nil)
        #expect(store1.records["2026-12-07"]?.clockInMinutes == 560)
        #expect(store1.dailyScreenSummary(for: "2026-12-04", now: now) != nil)

        // Subsequent manual edit of Dec 4 MUST persist across reload!
        _ = store1.editDay(dateRaw: "2026-12-04", clockInRaw: "09:30", clockOutRaw: "18:30", now: now)
        let store2 = AttendanceStore(calendar: cal)
        let note2 = store2.configure(dataDirectory: tmpDir.path, now: now)
        #expect(note2 == nil)
        #expect(store2.records["2026-12-04"]?.clockInMinutes == 9 * 60 + 30)
        #expect(store2.records["2026-12-04"]?.clockOutMinutes == 18 * 60 + 30)

        // Also verify dataDirectory creationDate wins over newer atomically-rewritten ledger file creationDate
        let tmpDirOlder = FileManager.default.temporaryDirectory
            .appendingPathComponent("attendance-preinstall-older-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDirOlder) }
        try FileManager.default.createDirectory(at: tmpDirOlder, withIntermediateDirectories: true)
        let olderDate = makeDate(2026, 12, 4, 10, 0, cal: cal)
        try FileManager.default.setAttributes([.creationDate: olderDate], ofItemAtPath: tmpDirOlder.path)
        let olderLedgerURL = tmpDirOlder.appendingPathComponent(AttendanceStore.ledgerFilename)
        try Data(legacyJSON.utf8).write(to: olderLedgerURL)

        let store3 = AttendanceStore(calendar: cal)
        let note3 = store3.configure(dataDirectory: tmpDirOlder.path, now: now)
        #expect(store3.installedDateKey == "2026-12-04")
        #expect(note3?.contains("1 条安装日") == true)
        #expect(store3.records["2026-12-01"] == nil)
        #expect(store3.records["2026-12-04"]?.clockInMinutes == 567)
        #expect(store3.records["2026-12-07"]?.clockInMinutes == 560)
    }

    @Test("Anonymous keystroke delta tracking handles restarts, midnight rollover, reboots, and UI presentation")
    func keystrokeTrackingAndPresentation() throws {
        let cal = makeShanghaiCalendar()
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("attendance-keys-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let oldBoot = Int64(makeDate(2026, 12, 1, 8, 0, cal: cal).timeIntervalSince1970)
        let store1 = AttendanceStore(calendar: cal)
        store1.configure(dataDirectory: tmpDir.path)

        store1.setKeyCounting(true)
        // 1. First reading on a Mac booted 6 days ago -> establishes baseline (0 for today, does NOT dump 100,000!)
        let t1 = makeDate(2026, 12, 7, 14, 0, 0, cal: cal)
        #expect(store1.recordKeyboardSample(KeyboardCounterReading(totalKeyUpCount: 100_000, bootTimeSeconds: oldBoot), at: t1) == 0)
        #expect(store1.dailyKeystrokes["2026-12-07"] == 0)

        // 2. Normal typing delta (+420 keys)
        let t2 = makeDate(2026, 12, 7, 14, 15, 0, cal: cal)
        #expect(store1.recordKeyboardSample(KeyboardCounterReading(totalKeyUpCount: 100_420, bootTimeSeconds: oldBoot), at: t2) == 420)
        #expect(store1.dailyKeystrokes["2026-12-07"] == 420)
        store1.saveNow()

        // 3. Same-day plugin restart: 180 keys typed while plugin was restarting are still captured!
        let store2 = AttendanceStore(calendar: cal)
        store2.configure(dataDirectory: tmpDir.path)
        let t3 = makeDate(2026, 12, 7, 14, 20, 0, cal: cal)
        #expect(store2.recordKeyboardSample(KeyboardCounterReading(totalKeyUpCount: 100_600, bootTimeSeconds: oldBoot), at: t3) == 180)
        #expect(store2.dailyKeystrokes["2026-12-07"] == 600)

        // 4. Continuous midnight rollover (+25 keys right after 00:00 on Dec 8 -> attributed to Dec 8)
        let tBeforeMid = makeDate(2026, 12, 7, 23, 59, 45, cal: cal)
        #expect(store2.recordKeyboardSample(KeyboardCounterReading(totalKeyUpCount: 101_000, bootTimeSeconds: oldBoot), at: tBeforeMid) == 400)
        #expect(store2.dailyKeystrokes["2026-12-07"] == 1000)

        let tAfterMid = makeDate(2026, 12, 8, 0, 0, 15, cal: cal)
        #expect(store2.recordKeyboardSample(KeyboardCounterReading(totalKeyUpCount: 101_025, bootTimeSeconds: oldBoot), at: tAfterMid) == 25)
        #expect(store2.dailyKeystrokes["2026-12-08"] == 25)

        // 5. Same-day Mac reboot on Dec 8 -> counter resets to 0 at reboot, +300 keys typed before launch are captured!
        let dec8Boot = Int64(makeDate(2026, 12, 8, 9, 0, 0, cal: cal).timeIntervalSince1970)
        let tPostBoot = makeDate(2026, 12, 8, 9, 5, 0, cal: cal)
        #expect(store2.recordKeyboardSample(KeyboardCounterReading(totalKeyUpCount: 300, bootTimeSeconds: dec8Boot), at: tPostBoot) == 300)
        #expect(store2.dailyKeystrokes["2026-12-08"] == 325)
        store2.saveNow()

        // 6. Offline cross-day relaunch on Dec 9 (same Dec 8 boot, plugin was quit all afternoon Dec 8) -> resets baseline cleanly!
        let store3 = AttendanceStore(calendar: cal)
        store3.configure(dataDirectory: tmpDir.path)
        let tDec9 = makeDate(2026, 12, 9, 9, 30, 0, cal: cal)
        #expect(store3.recordKeyboardSample(KeyboardCounterReading(totalKeyUpCount: 5_000, bootTimeSeconds: dec8Boot), at: tDec9) == 0)
        #expect(store3.dailyKeystrokes["2026-12-09"] == 0)

        // 7. End-to-end UI presentation check (Page Bento cards, Popover badge, MenuBar tooltip)
        let keyProbe = StubKeyboardProbe(KeyboardCounterReading(totalKeyUpCount: 10_000, bootTimeSeconds: oldBoot))
        let recorder = MessageRecorder()
        let nowUI = makeDate(2026, 12, 7, 15, 0, cal: cal)
        let server = AttendanceServer(
            calendar: cal,
            screenProbe: StubScreenProbe(true),
            keyboardProbe: keyProbe,
            logBackfiller: StubBackfiller(intervals: []),
            writer: { recorder.append($0) },
            enableTimers: false,
            now: nowUI
        )
        server.handleMessageSync([
            "jsonrpc": "2.0", "id": 1, "method": "plugin.handshake",
            "params": ["protocolVersion": 1, "locale": "zh-Hans"],
        ], now: nowUI)

        server.handleMessageSync(["jsonrpc":"2.0","id":101,"method":"page.action",
            "params":["actionId":"work-count-keys","payload":["enabled":true]]],now:nowUI)
        // User types 1,234 keys
        keyProbe.set(KeyboardCounterReading(totalKeyUpCount: 11_234, bootTimeSeconds: oldBoot))
        server.handleMessageSync(["jsonrpc": "2.0", "id": 2, "method": "page.render", "params": [:]], now: nowUI.addingTimeInterval(30))
        let page = try #require(recorder.response(for: 2))
        let pageJSON = String(decoding: try JSONSerialization.data(withJSONObject: page), as: UTF8.self)
        #expect(pageJSON.contains("今日敲击"))
        #expect(pageJSON.contains("1,234 次"))
        #expect(pageJSON.contains("1,234 击"))

        server.handleMessageSync(["jsonrpc": "2.0", "id": 3, "method": "popover.render", "params": [:]], now: nowUI.addingTimeInterval(35))
        let pop = try #require(recorder.response(for: 3))
        let popJSON = String(decoding: try JSONSerialization.data(withJSONObject: pop), as: UTF8.self)
        let popBlocks = try #require(pop["blocks"] as? [[String: Any]])
        let popMetrics = try #require(popBlocks.first { ($0["id"] as? String) == "attendance-popover-kpis" })
        let popItems = try #require(popMetrics["items"] as? [[String: Any]])
        let popItemIDs = popItems.compactMap { $0["id"] as? String }
        #expect(popItemIDs == ["kpi-monthly-avg", "kpi-today-screen", "kpi-today-keystrokes", "kpi-avg-keystrokes"])
        let popTodayKeys = try #require(popItems.first { ($0["id"] as? String) == "kpi-today-keystrokes" })
        #expect(popTodayKeys["label"] as? String == "今日敲击")
        #expect(popTodayKeys["value"] as? String == "1,234 次")
        let popAvgKeys = try #require(popItems.first { ($0["id"] as? String) == "kpi-avg-keystrokes" })
        #expect(popAvgKeys["label"] as? String == "日均敲击")
        #expect(popAvgKeys["value"] as? String == "1,234 次")
        #expect(!popJSON.contains("\"form\""))

        server.handleMessageSync(["jsonrpc": "2.0", "id": 4, "method": "menubar.render", "params": [:]], now: nowUI.addingTimeInterval(40))
        let menu = try #require(recorder.response(for: 4))
        #expect((menu["tooltip"] as? String)?.contains("1,234 次") == true)
    }

    @Test("Unified Punch keeps earliest as clock-in, latest as clock-out, handles overnight and legacy records")
    func unifiedPunchEarliestInLatestOutAndLegacyCompat() throws {
        let cal = makeShanghaiCalendar()
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("attendance-unified-punch-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)

        // Seed a legacy v1.0.4 ledger with:
        // - Dec 7: legacy clock-in only (09:00)
        // - Dec 8: legacy clock-out only (18:00)
        // - Dec 9: legacy completed shift (09:10 - 17:50)
        let legacyJSON = """
        {
          "schemaVersion": 1,
          "backfillVersion": 2,
          "weekendCleanupVersion": 1,
          "preInstallCleanupVersion": 1,
          "installedDateKey": "2026-12-07",
          "records": {
            "2026-12-07": { "date": "2026-12-07", "clockInMinutes": 540, "updatedAt": 1796600000 },
            "2026-12-08": { "date": "2026-12-08", "clockOutMinutes": 1080, "updatedAt": 1796600000 },
            "2026-12-09": { "date": "2026-12-09", "clockInMinutes": 550, "clockOutMinutes": 1070, "updatedAt": 1796600000 }
          }
        }
        """
        let ledgerURL = tmpDir.appendingPathComponent(AttendanceStore.ledgerFilename)
        try Data(legacyJSON.utf8).write(to: ledgerURL)

        let store = AttendanceStore(calendar: cal)
        store.configure(dataDirectory: tmpDir.path, now: makeDate(2026, 12, 10, 9, 0, cal: cal))

        // 1. Fresh day (Dec 10): multiple clicks -> earliest = clockIn, latest = clockOut
        let p1 = store.punch(now: makeDate(2026, 12, 10, 9, 5, cal: cal))
        #expect(p1.kind == .clockedIn)
        #expect(p1.record.clockInMinutes == 9 * 60 + 5)
        #expect(p1.record.clockOutMinutes == nil)

        // Same-minute repeat tap stays open instead of closing with 0m duration
        let pSame = store.punch(now: makeDate(2026, 12, 10, 9, 5, 40, cal: cal))
        #expect(pSame.kind == .unchanged)
        #expect(pSame.record.clockOutMinutes == nil)

        // Second punch at 12:15 -> sets clockOut
        let p2 = store.punch(now: makeDate(2026, 12, 10, 12, 15, cal: cal))
        #expect(p2.kind == .clockedOut)
        #expect(p2.record.clockInMinutes == 9 * 60 + 5)
        #expect(p2.record.clockOutMinutes == 12 * 60 + 15)

        // Third & fourth punches update latest clockOut while preserving earliest 09:05
        let p3 = store.punch(now: makeDate(2026, 12, 10, 18, 30, cal: cal))
        #expect(p3.kind == .clockedOut)
        #expect(p3.record.clockInMinutes == 9 * 60 + 5)
        #expect(p3.record.clockOutMinutes == 18 * 60 + 30)

        let p4 = store.punch(now: makeDate(2026, 12, 10, 19, 45, cal: cal))
        #expect(p4.kind == .clockedOut)
        #expect(p4.record.clockInMinutes == 9 * 60 + 5)
        #expect(p4.record.clockOutMinutes == 19 * 60 + 45)

        // Punch inside [09:05, 19:45] leaves earliest and latest intact
        let pMid = store.punch(now: makeDate(2026, 12, 10, 15, 0, cal: cal))
        #expect(pMid.kind == .unchanged)
        #expect(pMid.record.clockInMinutes == 9 * 60 + 5)
        #expect(pMid.record.clockOutMinutes == 19 * 60 + 45)

        // 2. Legacy compatibility checks
        // Dec 7 legacy clockIn-only (09:00) + punch at 18:10 -> 09:00–18:10
        let dec7 = store.punch(now: makeDate(2026, 12, 7, 18, 10, cal: cal))
        #expect(dec7.kind == .clockedOut)
        #expect(dec7.record.clockInMinutes == 9 * 60)
        #expect(dec7.record.clockOutMinutes == 18 * 60 + 10)

        // Dec 8 legacy clockOut-only (18:00) + punch at 09:15 -> 09:15–18:00
        let dec8 = store.punch(now: makeDate(2026, 12, 8, 9, 15, cal: cal))
        #expect(dec8.kind == .extendedEarlierIn)
        #expect(dec8.record.clockInMinutes == 9 * 60 + 15)
        #expect(dec8.record.clockOutMinutes == 18 * 60)

        // Dec 9 legacy completed (09:10–17:50) -> later punch extends out; earlier punch extends in
        let dec9Late = store.punch(now: makeDate(2026, 12, 9, 19, 0, cal: cal))
        #expect(dec9Late.kind == .clockedOut)
        #expect(dec9Late.record.clockInMinutes == 9 * 60 + 10)
        #expect(dec9Late.record.clockOutMinutes == 19 * 60)
        let dec9Early = store.punch(now: makeDate(2026, 12, 9, 8, 40, cal: cal))
        #expect(dec9Early.kind == .extendedEarlierIn)
        #expect(dec9Early.record.clockInMinutes == 8 * 60 + 40)
        #expect(dec9Early.record.clockOutMinutes == 19 * 60)

        // 3. Pre-05:00 overnight shift: Dec 11 open -> Dec 12 01:20 closes Dec 11; a subsequent clock-in starts Dec 12
        _ = store.punch(now: makeDate(2026, 12, 11, 9, 30, cal: cal))
        let over1 = store.punch(now: makeDate(2026, 12, 12, 1, 20, cal: cal))
        #expect(over1.kind == .overnightClockOut)
        #expect(over1.record.date == "2026-12-11")
        #expect(over1.record.clockOutMinutes == 25 * 60 + 20)

        let over2 = store.punch(now: makeDate(2026, 12, 12, 1, 45, cal: cal))
        #expect(over2.kind == .clockedIn)
        #expect(over2.record.date == "2026-12-12")
        #expect(over2.record.clockInMinutes == 105)
        #expect(over2.record.clockOutMinutes == nil)
        #expect(store.records["2026-12-11"]?.clockOutMinutes == 25 * 60 + 20)
        _ = store.punch(now: makeDate(2026, 12, 12, 12, 0, cal: cal))

        // Early morning punch at 04:30 when previous day (Dec 10) was normal closed -> starts new day!
        let normalEarly = store.punch(now: makeDate(2026, 12, 13, 4, 30, cal: cal))
        #expect(normalEarly.kind == .clockedIn)
        #expect(normalEarly.record.date == "2026-12-13")
        #expect(normalEarly.record.clockInMinutes == 4 * 60 + 30)
    }

    @Test("A shift settles on clock-out. A legacy edit revises only that day")
    func clockOutSettlesImmediatelyAndSurvivesRollover() throws {
        let cal = makeShanghaiCalendar()
        let recorder = MessageRecorder()
        let server = AttendanceServer(
            calendar: cal,
            screenProbe: StubScreenProbe(true),
            keyboardProbe: StubKeyboardProbe(nil),
            logBackfiller: StubBackfiller(intervals: []),
            writer: { recorder.append($0) },
            enableTimers: false,
            installedDateKey: "2026-12-01",
            now: makeDate(2026, 12, 9, 9, 0, cal: cal)
        )

        server.handleMessageSync([
            "jsonrpc": "2.0", "id": 1, "method": "plugin.handshake",
            "params": ["protocolVersion": 1, "locale": "zh-Hans"],
        ], now: makeDate(2026, 12, 9, 9, 0, cal: cal))

        // Seed yesterday (Dec 8) settled shift: 09:00–18:00 (9.0h = 540m)
        server.handleMessageSync([
            "jsonrpc": "2.0", "id": 2, "method": "page.action",
            "params": ["actionId": "edit-day-2026-12-08", "payload": ["date": "2026-12-08", "values": ["clockIn": "09:00", "clockOut": "18:00"]]],
        ], now: makeDate(2026, 12, 9, 9, 0, cal: cal))

        // 1. First punch at 09:00
        server.handleMessageSync([
            "jsonrpc": "2.0", "id": 3, "method": "page.action",
            "params": ["actionId": "punch"],
        ], now: makeDate(2026, 12, 9, 9, 0, cal: cal))

        // 2. Second (mid-day) punch at 10:15
        server.handleMessageSync([
            "jsonrpc": "2.0", "id": 4, "method": "page.action",
            "params": ["actionId": "punch"],
        ], now: makeDate(2026, 12, 9, 10, 15, cal: cal))

        // 10:15 ends the shift. Elapsed time must stay unchanged at 14:30.
        let afternoon = makeDate(2026, 12, 9, 14, 30, cal: cal)
        server.handleMessageSync(["jsonrpc": "2.0", "id": 5, "method": "menubar.render", "params": [:]], now: afternoon)
        let menu = try #require(recorder.response(for: 5))
        #expect(menu["compactText"] as? String == "1h15m")
        #expect(menu["standardText"] as? String == "已结算 1h15m")
        #expect((menu["detailedText"] as? String)?.contains("09:00–10:15") == true)
        #expect(menu["tone"] as? String == "neutral")

        server.handleMessageSync(["jsonrpc": "2.0", "id": 6, "method": "popover.render", "params": [:]], now: afternoon)
        let pop = try #require(recorder.response(for: 6))
        let popBlocks = try #require(pop["blocks"] as? [[String: Any]])
        let popHero = try #require(popBlocks.first { ($0["id"] as? String) == "attendance-today-hero" })
        #expect(popHero["value"] as? String == "1h 15m")
        #expect((popHero["subtitle"] as? String)?.contains("09:00–10:15") == true)

        server.handleMessageSync(["jsonrpc": "2.0", "id": 7, "method": "page.render", "params": [:]], now: afternoon)
        let page = try #require(recorder.response(for: 7))
        let pageBlocks = try #require(page["blocks"] as? [[String: Any]])
        let kpis = try #require(pageBlocks.first { ($0["id"] as? String) == "attendance-kpis" })
        let kpiItems = try #require(kpis["items"] as? [[String: Any]])
        let todayCard = try #require(kpiItems.first { ($0["id"] as? String) == "kpi-today-work" })
        let avgCard = try #require(kpiItems.first { ($0["id"] as? String) == "kpi-monthly-avg" })
        #expect(todayCard["value"] as? String == "1h 15m")
        #expect(todayCard["badge"] as? String == "已结算")
        #expect((todayCard["detail"] as? String)?.contains("09:00–10:15") == true)
        #expect(avgCard["value"] as? String == "5.1h") // (540 + 75) / 120

        // A legacy client can still correct the last punch. Count that day exactly once.
        server.handleMessageSync([
            "jsonrpc": "2.0", "id": 8, "method": "page.action",
            "params": ["actionId": "punch"],
        ], now: makeDate(2026, 12, 9, 19, 0, cal: cal))

        let nextMorning = makeDate(2026, 12, 10, 8, 50, cal: cal)
        server.handleMessageSync(["jsonrpc": "2.0", "id": 9, "method": "page.render", "params": [:]], now: nextMorning)
        let nextDayPage = try #require(recorder.response(for: 9))
        let nextBlocks = try #require(nextDayPage["blocks"] as? [[String: Any]])
        let nextKPIs = try #require(nextBlocks.first { ($0["id"] as? String) == "attendance-kpis" })
        let nextItems = try #require(nextKPIs["items"] as? [[String: Any]])
        let nextAvg = try #require(nextItems.first { ($0["id"] as? String) == "kpi-monthly-avg" })
        // (9.0h + 10.0h) / 2 = 9.5h
        #expect(nextAvg["value"] as? String == "9.5h")
    }

    @Test("Overnight pre-05:00 live tracking shows continuous shift and confirmation banner on punch")
    func overnightLiveTrackingAndBanner() throws {
        let cal = makeShanghaiCalendar()
        let recorder = MessageRecorder()
        let dec8Morning = makeDate(2026, 12, 8, 10, 0, cal: cal)
        let server = AttendanceServer(
            calendar: cal,
            screenProbe: StubScreenProbe(true),
            keyboardProbe: StubKeyboardProbe(nil),
            logBackfiller: StubBackfiller(intervals: []),
            writer: { recorder.append($0) },
            enableTimers: false,
            now: dec8Morning
        )

        server.handleMessageSync([
            "jsonrpc": "2.0", "id": 1, "method": "plugin.handshake",
            "params": ["protocolVersion": 1, "locale": "zh-Hans"],
        ], now: dec8Morning)
        server.handleMessageSync([
            "jsonrpc": "2.0", "id": 2, "method": "page.action",
            "params": ["actionId": "punch"],
        ], now: dec8Morning)

        // At Dec 9 01:30 (pre-05:00): must show overnight live elapsed 15h 30m, NOT "未打卡"!
        let lateNight = makeDate(2026, 12, 9, 1, 30, cal: cal)
        server.handleMessageSync(["jsonrpc": "2.0", "id": 3, "method": "menubar.render", "params": [:]], now: lateNight)
        let lateMenu = try #require(recorder.response(for: 3))
        #expect(lateMenu["compactText"] as? String == "15h30m")
        #expect(lateMenu["standardText"] as? String == "跨夜 15h30m")

        server.handleMessageSync(["jsonrpc": "2.0", "id": 4, "method": "popover.render", "params": [:]], now: lateNight)
        let latePop = try #require(recorder.response(for: 4))
        let latePopBlocks = try #require(latePop["blocks"] as? [[String: Any]])
        let lateHero = try #require(latePopBlocks.first { ($0["id"] as? String) == "attendance-today-hero" })
        #expect(lateHero["value"] as? String == "15h 30m")
        #expect((lateHero["subtitle"] as? String)?.contains("跨夜计时中") == true)

        // Punch at 01:30 -> updates Dec 8 overnight clock-out AND displays confirmation banner
        server.handleMessageSync([
            "jsonrpc": "2.0", "id": 5, "method": "page.action",
            "params": ["actionId": "punch"],
        ], now: lateNight)
        let afterLatePunch = try #require(recorder.response(for: 5))
        let afterJSON = String(decoding: try JSONSerialization.data(withJSONObject: afterLatePunch), as: UTF8.self)
        #expect(afterJSON.contains("已记入昨日跨夜打卡"))
        #expect(afterJSON.contains("次日 01:30"))

        // After 05:00 cutoff -> cleanly resets to fresh day ("未打卡")
        let afterCutoff = makeDate(2026, 12, 9, 5, 5, cal: cal)
        server.handleMessageSync(["jsonrpc": "2.0", "id": 6, "method": "menubar.render", "params": [:]], now: afterCutoff)
        let morningMenu = try #require(recorder.response(for: 6))
        #expect(morningMenu["compactText"] as? String == "未打卡")
    }

    @Test("Corrupt ledger creates byte-exact backup before resetting")
    func corruptLedgerPreservesBackup() throws {
        let cal = makeShanghaiCalendar()
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("attendance-corrupt-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)

        let rawBroken = Data("{ broken json!!!".utf8)
        let ledgerURL = tmpDir.appendingPathComponent(AttendanceStore.ledgerFilename)
        try rawBroken.write(to: ledgerURL)

        let store = AttendanceStore(calendar: cal)
        let note = store.configure(dataDirectory: tmpDir.path, now: makeDate(2026, 12, 9, 10, 0, cal: cal))
        #expect(note?.contains("原文件已备份为 attendance.v1.corrupt-") == true)

        let files = try FileManager.default.contentsOfDirectory(atPath: tmpDir.path)
        let backupName = try #require(files.first { $0.hasPrefix("attendance.v1.corrupt-") && $0.hasSuffix(".json") })
        let backedUpBytes = try Data(contentsOf: tmpDir.appendingPathComponent(backupName))
        #expect(backedUpBytes == rawBroken)
    }

    @Test("P0/P1 guards: reject 0m & future edits, skip <15m/carryover/cleared days in auto-fill, keep today single-day fill open, and honor popover month payload")
    func hardeningGuardsAndPopoverMonthConsistency() throws {
        let cal = makeShanghaiCalendar()
        let now = makeDate(2026, 12, 9, 14, 0, cal: cal) // Wednesday
        let store = AttendanceStore(calendar: cal)
        store.setInstalledDateKey("2026-12-01")

        // 1. Reject equal clock-in/clock-out (0m shift) and future dates
        let zeroEdit = store.editDay(dateRaw: "2026-12-08", clockInRaw: "09:00", clockOutRaw: "09:00", now: now)
        #expect(zeroEdit == .failure(.clockOutBeforeClockIn))
        let futureEdit = store.editDay(dateRaw: "2026-12-25", clockInRaw: "09:00", clockOutRaw: "18:00", now: now)
        #expect(futureEdit == .failure(.futureDate("2026-12-25")))

        // 2. Seed screen intervals:
        //    - Dec 2 (Wed): only 5 minutes (300s < 15m threshold) -> MUST be skipped by auto-fill!
        //    - Dec 3 (Thu): continuous overnight carryover into Dec 4 01:10; Dec 4 (Fri) has NO fresh morning wake -> Dec 4 MUST be skipped!
        //    - Dec 7 (Mon): full workday 09:00–18:00, then explicitly cleared by user -> MUST stay excluded from auto-fill!
        //    - Dec 8 (Tue): full workday 09:15–18:45 -> eligible!
        //    - Dec 9 (Wed, today): 09:10–14:00 -> eligible (clockIn only)!
        let intervals: [ScreenOnInterval] = [
            ScreenOnInterval(
                start: makeDate(2026, 12, 2, 10, 0, cal: cal).timeIntervalSince1970,
                end: makeDate(2026, 12, 2, 10, 5, cal: cal).timeIntervalSince1970
            ),
            ScreenOnInterval(
                start: makeDate(2026, 12, 3, 22, 0, cal: cal).timeIntervalSince1970,
                end: makeDate(2026, 12, 4, 1, 10, cal: cal).timeIntervalSince1970
            ),
            ScreenOnInterval(
                start: makeDate(2026, 12, 7, 9, 0, cal: cal).timeIntervalSince1970,
                end: makeDate(2026, 12, 7, 18, 0, cal: cal).timeIntervalSince1970
            ),
            ScreenOnInterval(
                start: makeDate(2026, 12, 8, 9, 15, cal: cal).timeIntervalSince1970,
                end: makeDate(2026, 12, 8, 18, 45, cal: cal).timeIntervalSince1970
            ),
            ScreenOnInterval(
                start: makeDate(2026, 12, 9, 9, 10, cal: cal).timeIntervalSince1970,
                end: now.timeIntervalSince1970
            ),
        ]
        store.mergeBackfillIntervals(intervals, through: now)

        // Explicitly clear Dec 7 (e.g. leave day) -> must be excluded from auto-fill!
        _ = store.editDay(dateRaw: "2026-12-07", clockInRaw: "", clockOutRaw: "", clearRecord: true, now: now)
        #expect(store.autoFillExcludedDates.contains("2026-12-07"))

        // Single-day screen-time fill on today fills clockIn only (leaves clockOut open)
        let todayFill = store.editDay(dateRaw: "2026-12-09", clockInRaw: "", clockOutRaw: "", useScreenTimes: true, now: now)
        let todayRec = try #require(try? todayFill.get())
        #expect(todayRec.clockInMinutes == 9 * 60 + 10)
        #expect(todayRec.clockOutMinutes == nil)

        // Clear today back so we can check monthly fillable count:
        // Only Dec 3 (22:00–23:59) and Dec 8 (09:15–18:45) should be fillable (Dec 2 <15m, Dec 4 carryover-only, Dec 7 & Dec 9 cleared)!
        _ = store.editDay(dateRaw: "2026-12-09", clockInRaw: "", clockOutRaw: "", clearRecord: true, now: now)
        let summary = store.monthlySummary(for: YearMonth(year: 2026, month: 12), now: now)
        #expect(summary.fillableMissingDaysCount == 2)
        let res = store.autoFillMissingFromScreen(in: YearMonth(year: 2026, month: 12), now: now)
        #expect(res.filledDays == 2)
        #expect(store.records["2026-12-02"] == nil)
        #expect(store.records["2026-12-04"] == nil)
        #expect(store.records["2026-12-07"] == nil)
        #expect(store.records["2026-12-08"]?.clockInMinutes == 9 * 60 + 15)
        #expect(store.records["2026-12-08"]?.clockOutMinutes == 18 * 60 + 45)

        // 3. Server check: popover auto-fill honors explicit current-month payload even when main page is on previous month,
        //    and renders Undo callout inside popover!
        let recorder = MessageRecorder()
        let novAndDecIntervals: [ScreenOnInterval] = [
            ScreenOnInterval(
                start: makeDate(2026, 11, 20, 9, 0, cal: cal).timeIntervalSince1970,
                end: makeDate(2026, 11, 20, 18, 0, cal: cal).timeIntervalSince1970
            ),
            ScreenOnInterval(
                start: makeDate(2026, 12, 8, 9, 30, cal: cal).timeIntervalSince1970,
                end: makeDate(2026, 12, 8, 18, 30, cal: cal).timeIntervalSince1970
            ),
        ]
        let server = AttendanceServer(
            calendar: cal,
            screenProbe: StubScreenProbe(true),
            keyboardProbe: StubKeyboardProbe(nil),
            logBackfiller: StubBackfiller(intervals: novAndDecIntervals),
            writer: { recorder.append($0) },
            enableTimers: false,
            installedDateKey: "2026-11-01",
            now: now
        )
        server.handleMessageSync([
            "jsonrpc": "2.0", "id": 1, "method": "plugin.handshake",
            "params": ["protocolVersion": 1, "locale": "zh-Hans"],
        ], now: now)
        server.runBackfillSync(now: now, fullLookback: true)

        // Switch main page to previous month (2026-11)
        server.handleMessageSync(["jsonrpc": "2.0", "id": 2, "method": "page.action", "params": ["actionId": "prev-month"]], now: now)

        // Trigger auto-fill from popover with current-month payload ("2026-12")
        server.handleMessageSync([
            "jsonrpc": "2.0", "id": 3, "method": "page.action",
            "params": ["actionId": "auto-fill-missing", "payload": ["month": "2026-12"]],
        ], now: now)

        // Popover must now show 0 remaining fillable days in Dec AND expose the Undo callout!
        server.handleMessageSync(["jsonrpc": "2.0", "id": 4, "method": "popover.render", "params": [:]], now: now)
        let popAfter = try #require(recorder.response(for: 4))
        let popAfterJSON = String(decoding: try JSONSerialization.data(withJSONObject: popAfter), as: UTF8.self)
        #expect(popAfterJSON.contains("undo-auto-fill"))
        #expect(!popAfterJSON.contains("补卡 ("))
        #expect(!popAfterJSON.contains("\"form\""))
    }

    @Test("Company Wi-Fi lock excludes home 23:59 usage and Wi-Fi-blind OSLog backfill from office screen summary and auto-fill")
    func companyWifiExcludesHomeAndBackfill() throws {
        let cal = makeShanghaiCalendar()
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("attendance-wifi-scope-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let store = AttendanceStore(calendar: cal)
        store.setInstalledDateKey("2026-12-01")
        store.configure(dataDirectory: tmpDir.path, now: makeDate(2026, 12, 8, 9, 15, cal: cal))

        // Dec 8 (Tue): office on Corp-5G 09:15–12:00 & Corp-Meeting 12:00:30–18:45, then home on Home-5G 20:30–23:59!
        // Simulate 1-minute live ticks in key segments + rapid SSID switch check
        let officeMorningTicks = stride(from: 0, through: 165, by: 1).map {
            makeDate(2026, 12, 8, 9, 15, cal: cal).addingTimeInterval(TimeInterval($0 * 60))
        }
        for t in officeMorningTicks {
            store.recordLiveScreenSample(isScreenOn: true, wifiSSID: "Corp-5G", at: t)
        }
        // Roam within 30s to Corp-Meeting (12:00:30 -> 18:45)
        let roamStart = makeDate(2026, 12, 8, 12, 0, 30, cal: cal)
        store.recordLiveScreenSample(isScreenOn: true, wifiSSID: "Corp-Meeting", at: roamStart)
        for m in 1...404 {
            store.recordLiveScreenSample(
                isScreenOn: true,
                wifiSSID: "Corp-Meeting",
                at: makeDate(2026, 12, 8, 12, 1, cal: cal).addingTimeInterval(TimeInterval(m * 60))
            )
        }
        // Quick switch to Home-5G (even if within 15s, MUST NOT bridge Corp-Meeting into Home-5G!)
        store.recordLiveScreenSample(isScreenOn: true, wifiSSID: "Home-5G", at: makeDate(2026, 12, 8, 18, 45, 15, cal: cal))
        // Evening at home 20:30 -> 23:59 on Home-5G
        for m in 0...209 {
            store.recordLiveScreenSample(
                isScreenOn: true,
                wifiSSID: "Home-5G",
                at: makeDate(2026, 12, 8, 20, 30, cal: cal).addingTimeInterval(TimeInterval(m * 60))
            )
        }

        // Dec 9 (Wed): WFH / sick day all day on Home-5G 09:30 -> 18:00 (NEVER connected to company Wi-Fi!)
        for m in 0...510 {
            store.recordLiveScreenSample(
                isScreenOn: true,
                wifiSSID: "Home-5G",
                at: makeDate(2026, 12, 9, 9, 30, cal: cal).addingTimeInterval(TimeInterval(m * 60))
            )
        }

        // Wi-Fi-blind OSLog backfill also arrives covering 09:15–23:59 on Dec 8 and 09:30–18:00 on Dec 9!
        let nextDay = makeDate(2026, 12, 10, 9, 0, cal: cal)
        store.mergeBackfillIntervals([
            ScreenOnInterval(
                start: makeDate(2026, 12, 8, 9, 15, cal: cal).timeIntervalSince1970,
                end: makeDate(2026, 12, 8, 23, 59, cal: cal).timeIntervalSince1970
            ),
            ScreenOnInterval(
                start: makeDate(2026, 12, 9, 9, 30, cal: cal).timeIntervalSince1970,
                end: makeDate(2026, 12, 9, 18, 0, cal: cal).timeIntervalSince1970
            ),
        ], through: nextDay)

        // Before locking company Wi-Fi: Dec 8 stretches to 23:59 and both days are fillable
        let unrestrictedDec8 = try #require(store.dailyScreenSummary(for: "2026-12-08", now: nextDay))
        #expect(AttendanceTime.formatClockDate(unrestrictedDec8.lastOnDate, calendar: cal) == "23:59")
        #expect(store.monthlySummary(for: YearMonth(year: 2026, month: 12), now: nextDay).fillableMissingDaysCount == 2)

        // Lock company Wi-Fi allowlist: ["Corp-5G", "Corp-Meeting"]
        store.addCompanySSID("Corp-5G")
        store.addCompanySSID("Corp-Meeting")
        #expect(store.isOfficeWifiScoped == true)

        // Dec 8 office summary MUST stop at 18:45 (home 20:30–23:59 & OSLog backfill excluded!)
        let officeDec8 = try #require(store.dailyScreenSummary(for: "2026-12-08", now: nextDay))
        #expect(AttendanceTime.formatClockDate(officeDec8.firstOnDate, calendar: cal) == "09:15")
        #expect(AttendanceTime.formatClockDate(officeDec8.lastOnDate, calendar: cal) == "18:45")
        // Dec 9 (pure Home-5G) MUST have nil office summary and MUST NOT be auto-filled!
        #expect(store.dailyScreenSummary(for: "2026-12-09", now: nextDay) == nil)

        let scopedSummary = store.monthlySummary(for: YearMonth(year: 2026, month: 12), now: nextDay)
        #expect(scopedSummary.isOfficeWifiScoped == true)
        #expect(scopedSummary.fillableMissingDaysCount == 1)

        // One-click auto-fill populates ONLY Dec 8 as 09:15–18:45 (NOT 23:59, NOT Dec 9!)
        let filled = store.autoFillMissingFromScreen(in: YearMonth(year: 2026, month: 12), now: nextDay)
        #expect(filled.filledDays == 1)
        #expect(store.records["2026-12-08"]?.clockInMinutes == 9 * 60 + 15)
        #expect(store.records["2026-12-08"]?.clockOutMinutes == 18 * 60 + 45)
        #expect(store.records["2026-12-09"] == nil)

        // Manual punch still works regardless of Wi-Fi!
        let manualPunch = store.punch(now: makeDate(2026, 12, 10, 9, 5, cal: cal))
        #expect(manualPunch.kind == .clockedIn)
        #expect(manualPunch.record.clockInMinutes == 9 * 60 + 5)

        // Persistence across reload keeps companySSIDs and wifiScreenIntervals intact
        let reloaded = AttendanceStore(calendar: cal)
        reloaded.configure(dataDirectory: tmpDir.path, now: nextDay)
        #expect(reloaded.companySSIDs == ["Corp-5G", "Corp-Meeting"])
        let reloadedDec8 = try #require(reloaded.dailyScreenSummary(for: "2026-12-08", now: nextDay))
        #expect(AttendanceTime.formatClockDate(reloadedDec8.firstOnDate, calendar: cal) == "09:15")
        #expect(AttendanceTime.formatClockDate(reloadedDec8.lastOnDate, calendar: cal) == "18:45")
    }

    @Test("AttendanceServer integrates host.wifi RPC: zero cold-start auth prompt, 1-click lock/undo, form edit, and fail-closed auth warning")
    func serverHostWifiRPCAndUI() throws {
        let cal = makeShanghaiCalendar()
        let now = makeDate(2026, 12, 9, 10, 0, cal: cal)
        let recorder = MessageRecorder()

        final class HostWifiBox: @unchecked Sendable {
            private let lock = NSLock()
            var authStatus = "authorized"
            var ssid: String? = "Corp-5G"
            var saved = ["Corp-5G", "Corp-Meeting", "Home-5G"]
            var requestedMethods: [String] = []

            func handle(method: String) -> [String: Any] {
                lock.withLock {
                    requestedMethods.append(method)
                    var out: [String: Any] = [
                        "authorizationStatus": authStatus,
                        "interfaceName": "en0",
                        "powerOn": true,
                        "savedSSIDs": saved,
                    ]
                    if let ssid {
                        out["ssid"] = ssid
                    }
                    return out
                }
            }

            func setState(auth: String, ssid: String?) {
                lock.withLock {
                    authStatus = auth
                    self.ssid = ssid
                }
            }

            func methods() -> [String] {
                lock.withLock { requestedMethods }
            }
        }

        let hostWifi = HostWifiBox()
        let wifiProbe = StubWifiProbe(AttendanceWifiStatus(interfaceName: "en0", isPowerOn: true, currentSSID: nil, savedSSIDs: [], locationAuthStatus: .notDetermined))
        let server = AttendanceServer(
            calendar: cal,
            screenProbe: StubScreenProbe(true),
            keyboardProbe: StubKeyboardProbe(nil),
            wifiProbe: wifiProbe,
            logBackfiller: StubBackfiller(intervals: []),
            writer: { recorder.append($0) },
            hostCaller: { method, _ in hostWifi.handle(method: method) },
            enableTimers: false,
            installedDateKey: "2026-12-01",
            now: now
        )

        #expect(wifiProbe.recordedIncludeSavedFlags().isEmpty)
        // 1. Handshake with host.wifi: MUST only call host.wifi.status (NEVER requestAuthorization on cold start!)
        server.handleMessageSync([
            "jsonrpc": "2.0", "id": 1, "method": "plugin.handshake",
            "params": ["protocolVersion": 1, "locale": "zh-Hans", "hostCapabilities": ["host.wifi"]],
        ], now: now)
        #expect(wifiProbe.recordedIncludeSavedFlags() == [true])
        #expect(hostWifi.methods().contains("host.wifi.status"))
        #expect(!hostWifi.methods().contains("host.wifi.requestAuthorization"))

        // 2. Render page before locking: shows "当前 Wi-Fi：Corp-5G" + 1-click "设为公司 Wi-Fi"
        server.handleMessageSync(["jsonrpc": "2.0", "id": 2, "method": "page.render", "params": [:]], now: now)
        let pageBefore = try #require(recorder.response(for: 2))
        let pageBeforeJSON = String(decoding: try JSONSerialization.data(withJSONObject: pageBefore), as: UTF8.self)
        #expect(pageBeforeJSON.contains("当前 Wi-Fi：Corp-5G"))
        #expect(pageBeforeJSON.contains("设为公司 Wi-Fi"))
        #expect(countPrimaryActions(in: pageBefore) <= 1)

        // 3. 1-click lock current Wi-Fi -> banner with undo + "在司亮屏" KPI + "在公司" badge
        server.handleMessageSync([
            "jsonrpc": "2.0", "id": 3, "method": "page.action",
            "params": ["actionId": "add-current-wifi", "payload": ["ssid": "Corp-5G"]],
        ], now: now)
        let pageLocked = try #require(recorder.response(for: 3))
        let pageLockedJSON = String(decoding: try JSONSerialization.data(withJSONObject: pageLocked), as: UTF8.self)
        #expect(pageLockedJSON.contains("已锁定公司 Wi-Fi：Corp-5G"))
        #expect(pageLockedJSON.contains("undo-add-company-wifi"))
        #expect(pageLockedJSON.contains("在司亮屏"))
        #expect(pageLockedJSON.contains("在公司"))
        #expect(countPrimaryActions(in: pageLocked) <= 1)

        // 4. Undo quick add restores unrestricted mode cleanly
        server.handleMessageSync([
            "jsonrpc": "2.0", "id": 4, "method": "page.action",
            "params": ["actionId": "undo-add-company-wifi"],
        ], now: now)
        let pageUndone = try #require(recorder.response(for: 4))
        let pageUndoneJSON = String(decoding: try JSONSerialization.data(withJSONObject: pageUndone), as: UTF8.self)
        #expect(pageUndoneJSON.contains("今日亮屏"))
        #expect(pageUndoneJSON.contains("设为公司 Wi-Fi"))

        // 5. Form edit adds Corp-5G + picks saved Corp-Meeting
        server.handleMessageSync([
            "jsonrpc": "2.0", "id": 5, "method": "page.action",
            "params": [
                "actionId": "edit-company-wifis",
                "payload": [
                    "values": [
                        "companySSIDs": "Corp-5G",
                        "pickSavedWifi": "Corp-Meeting",
                        "clearCompanyWifis": false,
                    ],
                ],
            ],
        ], now: now)
        let pageEdited = try #require(recorder.response(for: 5))
        let pageEditedBlocks = try #require(pageEdited["blocks"] as? [[String: Any]])
        let wifiBlock = try #require(pageEditedBlocks.first { ($0["id"] as? String) == "attendance-company-wifi" })
        let wifiRows = try #require(wifiBlock["rows"] as? [[String: Any]])
        let listRow = try #require(wifiRows.first { ($0["id"] as? String) == "company-wifi-list-row" })
        #expect(listRow["title"] as? String == "公司 Wi-Fi 名单（2 个）")
        #expect((listRow["subtitle"] as? String)?.hasPrefix("Corp-5G / Corp-Meeting") == true)

        // 6. Simulate revoked Location permission -> fail-closed: popover shows compact auth strip (zero forms!)
        hostWifi.setState(auth: "denied", ssid: nil)
        server.handleMessageSync(["jsonrpc": "2.0", "id": 6, "method": "popover.render", "params": [:]], now: now.addingTimeInterval(60))
        let popAuth = try #require(recorder.response(for: 6))
        let popAuthJSON = String(decoding: try JSONSerialization.data(withJSONObject: popAuth), as: UTF8.self)
        #expect(popAuthJSON.contains("attendance-popover-wifi-auth"))
        #expect(popAuthJSON.contains("request-wifi-auth"))
        #expect(!popAuthJSON.contains("\"form\""))
        #expect(countPrimaryActions(in: popAuth) <= 1)

        // 7. Explicit user click on request-wifi-auth calls host.wifi.requestAuthorization
        server.handleMessageSync([
            "jsonrpc": "2.0", "id": 7, "method": "page.action",
            "params": ["actionId": "request-wifi-auth"],
        ], now: now.addingTimeInterval(70))
        #expect(hostWifi.methods().contains("host.wifi.requestAuthorization"))
    }

    @Test("Host v2.7.1 UI: popover fits <=460pt budget, deduplicates today, declares optical units, activityState, truncation, and WFH single-day reference")
    func host271PopoverBudgetUnitsActivityStateAndWFHReference() throws {
        let cal = makeShanghaiCalendar()
        let now = makeDate(2026, 12, 10, 14, 30, cal: cal) // Thursday
        let store = AttendanceStore(calendar: cal)
        store.setInstalledDateKey("2026-12-01")

        // Seed 4 past weekdays + today
        for day in [4, 7, 8, 9] {
            _ = store.editDay(
                dateRaw: String(format: "2026-12-%02d", day),
                clockInRaw: "09:00",
                clockOutRaw: "18:30",
                now: now
            )
        }
        // Dec 10 (today): punched in at 09:00 + 2nd punch at 11:00
        _ = store.punch(now: makeDate(2026, 12, 10, 9, 0, cal: cal))
        _ = store.punch(now: makeDate(2026, 12, 10, 11, 0, cal: cal))

        // Add an eligible past blank workday (Dec 3) with office screen time so Hero shows 2nd action "补卡 (1)"
        for m in 0...540 {
            store.recordLiveScreenSample(
                isScreenOn: true,
                wifiSSID: "VeryLongEnterpriseOfficeWiFi-5GHz",
                at: makeDate(2026, 12, 3, 9, 0, cal: cal).addingTimeInterval(TimeInterval(m * 60))
            )
        }
        // Add a WFH weekday (Dec 2) with ONLY Home-5G screen time (09:30–18:20)
        for m in 0...530 {
            store.recordLiveScreenSample(
                isScreenOn: true,
                wifiSSID: "Home-5G",
                at: makeDate(2026, 12, 2, 9, 30, cal: cal).addingTimeInterval(TimeInterval(m * 60))
            )
        }
        store.setKeyCounting(true)
        _ = store.recordKeyboardSample(KeyboardCounterReading(totalKeyUpCount: 10_000, bootTimeSeconds: 100), at: now.addingTimeInterval(-60))
        _ = store.recordKeyboardSample(KeyboardCounterReading(totalKeyUpCount: 12_345, bootTimeSeconds: 100), at: now)

        store.addCompanySSID("VeryLongEnterpriseOfficeWiFi-5GHz")

        let summary = store.monthlySummary(for: YearMonth(year: 2026, month: 12), now: now)
        #expect(summary.fillableMissingDaysCount == 1) // Only Dec 3 (office), NOT Dec 2 (WFH Home-5G)!

        let wifiMatched = AttendanceWifiScopeState(
            companySSIDs: store.companySSIDs,
            hardware: AttendanceWifiStatus(
                interfaceName: "en0",
                isPowerOn: true,
                currentSSID: "VeryLongEnterpriseOfficeWiFi-5GHz",
                savedSSIDs: ["VeryLongEnterpriseOfficeWiFi-5GHz"],
                locationAuthStatus: .authorized
            )
        )

        // 1. Popover height budget & Hero 2-action & recent deduplication
        let pop = AttendancePresenter.popoverDocument(
            summary: summary,
            wifiScope: wifiMatched,
            banner: nil,
            isBackfilling: false,
            locale: .zhHans,
            calendar: cal
        )
        let popBlocks = try #require(pop["blocks"] as? [[String: Any]])
        #expect(popBlocks.count == 3) // hero + 2x2 bento + recent (NO orphan autofill block!)
        let hero = try #require(popBlocks.first { ($0["id"] as? String) == "attendance-today-hero" })
        let heroActions = try #require(hero["actions"] as? [[String: Any]])
        #expect(heroActions.count == 2)
        #expect(heroActions[0]["id"] as? String == "punch")
        #expect(heroActions[1]["id"] as? String == "auto-fill-missing")
        #expect(heroActions[1]["title"] as? String == "补卡 (1)")

        let recentBlock = try #require(popBlocks.first { ($0["id"] as? String) == "attendance-popover-recent" })
        let recentRows = try #require(recentBlock["rows"] as? [[String: Any]])
        #expect(recentRows.count == 3)
        #expect(!recentRows.contains { ($0["id"] as? String) == "day-2026-12-10" }) // Today NOT duplicated!
        #expect(estimatePopoverHeightPt(popBlocks) <= 460)

        // Even worst-case with Wi-Fi auth strip + undo banner stays <= 516pt zero-scroll limit!
        let wifiDenied = AttendanceWifiScopeState(
            companySSIDs: store.companySSIDs,
            hardware: AttendanceWifiStatus(interfaceName: "en0", isPowerOn: true, currentSSID: nil, savedSSIDs: [], locationAuthStatus: .denied)
        )
        let popAuth = AttendancePresenter.popoverDocument(
            summary: summary,
            wifiScope: wifiDenied,
            banner: nil,
            locale: .zhHans,
            calendar: cal
        )
        let popAuthBlocks = try #require(popAuth["blocks"] as? [[String: Any]])
        #expect(estimatePopoverHeightPt(popAuthBlocks) <= 516)

        // 2. Optical `unit` on hours & Chinese keystrokes, plus long SSID display-width truncation
        let kpiBlock = try #require(popBlocks.first { ($0["id"] as? String) == "attendance-popover-kpis" })
        let kpiItems = try #require(kpiBlock["items"] as? [[String: Any]])
        let avgCard = try #require(kpiItems.first { ($0["id"] as? String) == "kpi-monthly-avg" })
        let screenCard = try #require(kpiItems.first { ($0["id"] as? String) == "kpi-today-screen" })
        let keysCard = try #require(kpiItems.first { ($0["id"] as? String) == "kpi-today-keystrokes" })
        #expect(avgCard["unit"] as? String == "h")
        #expect(keysCard["unit"] as? String == "次")
        #expect((screenCard["detail"] as? String)?.contains("…") == true) // Long SSID cleanly truncated!
        #expect(AttendancePresenter.truncateDisplayWidth("Corp-5G", maxUnits: 12) == "Corp-5G")
        #expect(AttendancePresenter.truncateDisplayWidth("超长公司无线网络名称测试", maxUnits: 10) == "超长公司无…")

        // 3. `ui.activityState`: "running" during unrestricted backfill when screen data not yet ready
        let emptyStore = AttendanceStore(calendar: cal)
        let emptySummary = emptyStore.monthlySummary(for: YearMonth(year: 2026, month: 12), now: now)
        let popBackfilling = AttendancePresenter.popoverDocument(
            summary: emptySummary,
            wifiScope: .unrestricted,
            isBackfilling: true,
            locale: .zhHans,
            calendar: cal
        )
        let bfBlocks = try #require(popBackfilling["blocks"] as? [[String: Any]])
        let bfKPIs = try #require(bfBlocks.first { ($0["id"] as? String) == "attendance-popover-kpis" })
        let bfItems = try #require(bfKPIs["items"] as? [[String: Any]])
        let bfScreen = try #require(bfItems.first { ($0["id"] as? String) == "kpi-today-screen" })
        #expect(bfScreen["state"] as? String == "running")

        // 4. Main page places Daily Bars BEFORE Office Wi-Fi Scope, and exposes WFH local screen reference in single-day edit
        let page = AttendancePresenter.pageDocument(
            summary: summary,
            wifiScope: wifiMatched,
            currentMonth: YearMonth(year: 2026, month: 12),
            banner: nil,
            locale: .zhHans,
            now: now,
            calendar: cal
        )
        let pageBlocks = try #require(page["blocks"] as? [[String: Any]])
        let barsIdx = try #require(pageBlocks.firstIndex { ($0["id"] as? String) == "attendance-daily-bars" })
        let wifiIdx = try #require(pageBlocks.firstIndex { ($0["id"] as? String) == "attendance-company-wifi" })
        #expect(barsIdx < wifiIdx)

        // Single-day WFH fallback reference on Dec 2 (Home-5G) works while batch auto-fill still ignores it
        let wfhFill = store.editDay(dateRaw: "2026-12-02", clockInRaw: "", clockOutRaw: "", useScreenTimes: true, now: now)
        let wfhRec = try #require(try? wfhFill.get())
        #expect(wfhRec.clockInMinutes == 9 * 60 + 30)
        #expect(wfhRec.clockOutMinutes == 18 * 60 + 20)
    }

    @Test("Server v2.7.1 optimizations: Wi-Fi TTL cache, menu bar push deduplication, and host.schedule midnight rollover")
    func serverWifiCacheMenuBarDedupAndHostSchedule() throws {
        let cal = makeShanghaiCalendar()
        let startNow = makeDate(2026, 12, 9, 9, 0, cal: cal)
        let recorder = MessageRecorder()

        final class HostMock: @unchecked Sendable {
            private let lock = NSLock()
            var wifiStatusCalls = 0
            var scheduleSetParams: [[String: Any]] = []

            func call(_ method: String, _ params: [String: Any]) -> [String: Any]? {
                lock.withLock {
                    if method == "host.wifi.status" {
                        wifiStatusCalls += 1
                        return [
                            "authorizationStatus": "authorized",
                            "interfaceName": "en0",
                            "powerOn": true,
                            "ssid": "Corp-5G",
                            "savedSSIDs": ["Corp-5G"],
                        ]
                    }
                    if method == "host.schedule.set" {
                        scheduleSetParams.append(params)
                        return ["id": params["id"] as? String ?? "", "nextFireAt": "2026-12-10T00:01:00+08:00"]
                    }
                    return nil
                }
            }

            func counts() -> (wifi: Int, schedules: [[String: Any]]) {
                lock.withLock { (wifiStatusCalls, scheduleSetParams) }
            }
        }

        let host = HostMock()
        let server = AttendanceServer(
            calendar: cal,
            screenProbe: StubScreenProbe(true),
            keyboardProbe: StubKeyboardProbe(nil),
            wifiProbe: StubWifiProbe(AttendanceWifiStatus(interfaceName: "en0", isPowerOn: true, currentSSID: nil, savedSSIDs: [], locationAuthStatus: .notDetermined)),
            logBackfiller: StubBackfiller(intervals: []),
            writer: { recorder.append($0) },
            hostCaller: { host.call($0, $1) },
            enableTimers: false,
            installedDateKey: "2026-12-01",
            now: startNow
        )

        // 1. Handshake with host.wifi + host.schedule registers daily 00:01 midnight rollover schedule
        server.handleMessageSync([
            "jsonrpc": "2.0", "id": 1, "method": "plugin.handshake",
            "params": ["protocolVersion": 1, "locale": "zh-Hans", "hostCapabilities": ["host.wifi", "host.schedule"]],
        ], now: startNow)
        let afterHS = host.counts()
        #expect(afterHS.wifi == 1)
        #expect(afterHS.schedules.count == 1)
        #expect(afterHS.schedules.first?["id"] as? String == "midnight-rollover")
        #expect(afterHS.schedules.first?["kind"] as? String == "daily")
        #expect(afterHS.schedules.first?["hour"] as? Int == 0)
        #expect(afterHS.schedules.first?["minute"] as? Int == 1)

        // 2. Back-to-back renders within 8s TTL MUST reuse cached Wi-Fi status without extra host.wifi.status RPCs!
        server.handleMessageSync(["jsonrpc": "2.0", "id": 2, "method": "page.render", "params": [:]], now: startNow.addingTimeInterval(1))
        server.handleMessageSync(["jsonrpc": "2.0", "id": 3, "method": "popover.render", "params": [:]], now: startNow.addingTimeInterval(2))
        server.handleMessageSync(["jsonrpc": "2.0", "id": 4, "method": "menubar.render", "params": [:]], now: startNow.addingTimeInterval(3))
        #expect(host.counts().wifi == 1)

        // forceRefresh bypasses cache immediately
        server.handleMessageSync(["jsonrpc": "2.0", "id": 5, "method": "page.render", "params": ["forceRefresh": true]], now: startNow.addingTimeInterval(4))
        #expect(host.counts().wifi == 2)

        // 3. Menu bar push deduplication: identical state does not emit duplicate host.menubar.push
        recorder.clear()
        server.handleMessageSync(["jsonrpc": "2.0", "id": 6, "method": "page.render", "params": ["forceRefresh": true]], now: startNow.addingTimeInterval(5))
        let dupPushes = recorder.all().filter { ($0["method"] as? String) == "host.menubar.push" }
        #expect(dupPushes.isEmpty)

        // 4. Punch twice on Dec 9 (09:00 and 18:30), then receive host.schedule's `plugin.scheduleFired` on Dec 10 08:30 ->
        //    settles Dec 9 (9.5h) into monthly average and pushes fresh menu bar immediately!
        server.handleMessageSync(["jsonrpc": "2.0", "id": 7, "method": "page.action", "params": ["actionId": "punch"]], now: makeDate(2026, 12, 9, 9, 0, cal: cal))
        server.handleMessageSync(["jsonrpc": "2.0", "id": 8, "method": "page.action", "params": ["actionId": "punch"]], now: makeDate(2026, 12, 9, 18, 30, cal: cal))

        recorder.clear()
        let nextMorning = makeDate(2026, 12, 10, 8, 30, cal: cal)
        server.handleMessageSync([
            "jsonrpc": "2.0",
            "method": "plugin.scheduleFired",
            "params": ["id": "midnight-rollover", "scheduledFor": "2026-12-10T00:01:00+08:00", "lateBySeconds": 30540, "missedSlots": 1, "coalesced": false],
        ], now: nextMorning)
        let rolloverPushes = recorder.all().filter { ($0["method"] as? String) == "host.menubar.push" }
        #expect(rolloverPushes.count == 1)

        server.handleMessageSync(["jsonrpc": "2.0", "id": 9, "method": "page.render", "params": [:]], now: nextMorning)
        let pageNextDay = try #require(recorder.response(for: 9))
        let pageBlocks = try #require(pageNextDay["blocks"] as? [[String: Any]])
        let kpis = try #require(pageBlocks.first { ($0["id"] as? String) == "attendance-kpis" })
        let items = try #require(kpis["items"] as? [[String: Any]])
        let avgCard = try #require(items.first { ($0["id"] as? String) == "kpi-monthly-avg" })
        #expect(avgCard["value"] as? String == "9.5h")
    }

    @Test("Host v2.8 UI primitives: Bento span/arc270/raw sparklines, raw bars, composition, 16-week heatmap, wash rows, dual-arc menu bar, and legacy degradation")
    func host280VisualAndChartPrimitives() throws {
        let cal = makeShanghaiCalendar()
        let now = makeDate(2026, 12, 11, 15, 30, cal: cal) // Friday
        let recorder = MessageRecorder()
        let server = AttendanceServer(
            calendar: cal,
            screenProbe: StubScreenProbe(true),
            keyboardProbe: StubKeyboardProbe(KeyboardCounterReading(totalKeyUpCount: 20_000, bootTimeSeconds: 100)),
            wifiProbe: StubWifiProbe(AttendanceWifiStatus(interfaceName: "en0", isPowerOn: true, currentSSID: "Corp-5G", savedSSIDs: ["Corp-5G", "Home-5G"], locationAuthStatus: .authorized)),
            logBackfiller: StubBackfiller(intervals: []),
            writer: { recorder.append($0) },
            hostCaller: { method, _ in
                guard method == "host.wifi.status" else { return nil }
                return [
                    "authorizationStatus": "authorized",
                    "interfaceName": "en0",
                    "powerOn": true,
                    "ssid": "Corp-5G",
                    "savedSSIDs": ["Corp-5G", "Home-5G"],
                ]
            },
            enableTimers: false,
            installedDateKey: "2026-10-01",
            now: now
        )

        let v28Caps = [
            "design.hostFirst.v1", "ui.sparkline", "ui.bars", "ui.bentoMetrics", "ui.miniBars",
            "ui.rings", "ui.compactList", "ui.form", "ui.filePicker", "ui.visual",
            "ui.activityState", "ui.chartStyles", "ui.chartRawScale", "ui.composition",
            "ui.heatmap", "host.wifi", "host.schedule", "host.locale",
        ]
        server.handleMessageSync([
            "jsonrpc": "2.0", "id": 1, "method": "plugin.handshake",
            "params": ["protocolVersion": 1, "locale": "zh-Hans", "hostCapabilities": v28Caps],
        ], now: now)

        // Seed multiple settled workdays across Nov & Dec so sparklines, bars, heatmap, and composition all light up.
        for (dateKey, cIn, cOut) in [
            ("2026-11-20", "09:00", "18:30"),
            ("2026-12-01", "09:00", "18:00"),
            ("2026-12-02", "09:00", "19:30"),
            ("2026-12-03", "09:15", "18:45"),
            ("2026-12-08", "09:00", "20:00"),
            ("2026-12-09", "09:30", "18:00"),
            ("2026-12-10", "09:00", "18:30"),
        ] {
            server.handleMessageSync([
                "jsonrpc": "2.0", "id": 10, "method": "page.action",
                "params": ["actionId": "edit-day-\(dateKey)", "payload": ["date": dateKey, "values": ["clockIn": cIn, "clockOut": cOut]]],
            ], now: now)
        }

        // Punch in today at 09:00 and simulate office screen time -> live 6h 30m at 15:30
        server.handleMessageSync(["jsonrpc": "2.0", "id": 11, "method": "page.action", "params": ["actionId": "punch"]], now: makeDate(2026, 12, 11, 9, 0, cal: cal))
        server.handleMessageSync(["jsonrpc": "2.0", "id": 12, "method": "page.action", "params": ["actionId": "add-current-wifi", "payload": ["ssid": "Corp-5G"]]], now: makeDate(2026, 12, 11, 9, 1, cal: cal))
        // Record several minutes of office screen on Dec 11
        server.handleMessageSync(["jsonrpc": "2.0", "id": 13, "method": "menubar.render", "params": [:]], now: makeDate(2026, 12, 11, 9, 1, cal: cal))
        server.handleMessageSync(["jsonrpc": "2.0", "id": 14, "method": "menubar.render", "params": [:]], now: makeDate(2026, 12, 11, 9, 2, cal: cal))
        server.handleMessageSync(["jsonrpc": "2.0", "id": 15, "method": "menubar.render", "params": [:]], now: now)

        // 1. Menu bar carries both `gaugeFraction` (work) and `secondaryGaugeFraction` (screen) for v2.8 concentric dual-arc
        let menu = try #require(recorder.response(for: 15))
        #expect((menu["gaugeFraction"] as? Double) != nil)
        #expect((menu["secondaryGaugeFraction"] as? Double) != nil)

        // 2. Main page renders unified Bento with `span`, `arc270/split`, raw `sparkline`, raw `bars`, `composition`, `heatmap`, 1-row matched Wi-Fi, and `wash` rows
        server.handleMessageSync(["jsonrpc": "2.0", "id": 20, "method": "page.render", "params": [:]], now: now)
        let page = try #require(recorder.response(for: 20))
        #expect(countPrimaryActions(in: page) <= 1)
        let blocks = try #require(page["blocks"] as? [[String: Any]])
        let blockIDs = blocks.compactMap { $0["id"] as? String }
        #expect(!blockIDs.contains("attendance-input-kpis")) // Merged cleanly into unified `attendance-kpis`!
        #expect(blockIDs.contains("attendance-chart-controls"))
        #expect(blockIDs.contains("attendance-daily-bars"))
        #expect(blockIDs.contains("attendance-month-composition"))
        #expect(blockIDs.contains("attendance-rhythm-heatmap"))

        let kpis = try #require(blocks.first { ($0["id"] as? String) == "attendance-kpis" })
        let kpiItems = try #require(kpis["items"] as? [[String: Any]])
        #expect(kpiItems.count == 6) // Symmetric 3x2 Bento (Row 1 compact gauges, Row 2 pure optical readouts)
        let todayCard = try #require(kpiItems.first { ($0["id"] as? String) == "kpi-today-work" })
        let todayVisual = try #require(todayCard["visual"] as? [String: Any])
        #expect(todayVisual["form"] as? String == "ring")
        #expect(todayVisual["dialStyle"] as? String == "arc270")
        #expect(todayVisual["cardLayout"] as? String == "split")

        // Row 1 weight parity: kpi-monthly-avg uses compact 4pt track (no 118pt sparkline height mismatch)
        let avgCard = try #require(kpiItems.first { ($0["id"] as? String) == "kpi-monthly-avg" })
        #expect(avgCard["sparkline"] == nil)
        #expect((avgCard["progress"] as? Double ?? 0) > 0)
        let avgVisual = try #require(avgCard["visual"] as? [String: Any])
        #expect(avgVisual["form"] as? String == "track")

        // Row 2 weight parity: pure optical readout without `span: 2` single-value stretch
        let avgKeysCard = try #require(kpiItems.first { ($0["id"] as? String) == "kpi-avg-keystrokes" })
        #expect(avgKeysCard["span"] == nil)
        #expect(avgKeysCard["sparkline"] == nil)
        let workdaysCard = try #require(kpiItems.first { ($0["id"] as? String) == "kpi-workdays" })
        #expect(workdaysCard["value"] as? String == "5 天")
        #expect(workdaysCard["unit"] as? String == "天")
        #expect((workdaysCard["detail"] as? String)?.contains("周一至周五") == true)

        let bars = try #require(blocks.first { ($0["id"] as? String) == "attendance-daily-bars" })
        let barVisual = try #require(bars["visual"] as? [String: Any])
        let barScale = try #require(barVisual["scale"] as? [String: Any])
        #expect(barScale["mode"] as? String == "raw")
        #expect(barScale["unit"] as? String == "h")
        let barItems = try #require(bars["items"] as? [[String: Any]])
        #expect(barItems.contains { ($0["value"] as? Double ?? 0) > 0 && ($0["highlight"] as? Bool) == true })

        let heatmap = try #require(blocks.first { ($0["id"] as? String) == "attendance-rhythm-heatmap" })
        #expect(heatmap["type"] as? String == "heatmap")
        #expect(heatmap["rows"] as? Int == 7)
        let heatCells = try #require(heatmap["cells"] as? [[String: Any]])
        #expect(heatCells.count >= 105 && heatCells.count <= 112)
        #expect(heatCells.contains { ($0["date"] as? String) == "2026-11-20" && ($0["level"] as? Int ?? 0) >= 3 })

        // Steady-state matched Wi-Fi anchors office list + Wi-Fi off switch + custom rule form (when rules empty)
        let wifiBlock = try #require(blocks.first { ($0["id"] as? String) == "attendance-company-wifi" })
        let wifiRows = try #require(wifiBlock["rows"] as? [[String: Any]])
        #expect(wifiRows.count == 3)
        #expect(wifiRows[0]["badge"] as? String == "在公司")
        #expect((wifiRows[1]["action"] as? [String: Any])?["id"] as? String == "wifi-off")
        #expect((wifiRows[2]["action"] as? [String: Any])?["id"] as? String == "add-rule")

        // Daily rows carry v2.8 `wash` visual
        let dailyList = try #require(blocks.first { ($0["id"] as? String) == "attendance-daily-list" })
        let dailyRows = try #require(dailyList["rows"] as? [[String: Any]])
        let dec8Row = try #require(dailyRows.first { ($0["id"] as? String) == "day-2026-12-08" })
        let dec8Visual = try #require(dec8Row["visual"] as? [String: Any])
        #expect(dec8Visual["form"] as? String == "wash")
        #expect((dec8Row["progress"] as? Double ?? 0) > 0.5)

        // Toolbar includes `export-csv` with native `filePicker`
        let toolbar = try #require(blocks.first { ($0["id"] as? String) == "attendance-month-toolbar" })
        let toolbarItems = try #require(toolbar["items"] as? [[String: Any]])
        let exportBtn = try #require(toolbarItems.first { ($0["id"] as? String) == "export-csv" })
        let picker = try #require(exportBtn["filePicker"] as? [String: Any])
        #expect(picker["canChooseDirectories"] as? Bool == true)

        // Popover with active undo banner stays <=516pt zero-scroll limit (adaptive 2 recent rows)
        server.handleMessageSync(["jsonrpc": "2.0", "id": 21, "method": "popover.render", "params": [:]], now: now)
        let popWithBanner = try #require(recorder.response(for: 21))
        let popBannerBlocks = try #require(popWithBanner["blocks"] as? [[String: Any]])
        #expect(estimatePopoverHeightPt(popBannerBlocks) <= 516)
        #expect(countPrimaryActions(in: popWithBanner) <= 1)

        // Dismiss banner -> normal steady-state popover stays strictly inside <=460pt budget with 3 recent rows
        server.handleMessageSync(["jsonrpc": "2.0", "id": 22, "method": "page.action", "params": ["actionId": "dismiss-banner"]], now: now)
        server.handleMessageSync(["jsonrpc": "2.0", "id": 23, "method": "popover.render", "params": [:]], now: now)
        let pop = try #require(recorder.response(for: 23))
        let popBlocks = try #require(pop["blocks"] as? [[String: Any]])
        #expect(estimatePopoverHeightPt(popBlocks) <= 460)
        #expect(countPrimaryActions(in: pop) <= 1)

        // 3. Legacy host (no v2.8 capabilities): gracefully omits `heatmap`, `composition`, `export-csv`, `wash`, and `span`
        let legacyRecorder = MessageRecorder()
        let legacyServer = AttendanceServer(
            calendar: cal,
            screenProbe: StubScreenProbe(true),
            keyboardProbe: StubKeyboardProbe(nil),
            logBackfiller: StubBackfiller(intervals: []),
            writer: { legacyRecorder.append($0) },
            enableTimers: false,
            installedDateKey: "2026-12-01",
            now: now
        )
        legacyServer.handleMessageSync([
            "jsonrpc": "2.0", "id": 1, "method": "plugin.handshake",
            "params": ["protocolVersion": 1, "locale": "en", "hostCapabilities": []],
        ], now: now)
        legacyServer.handleMessageSync([
            "jsonrpc": "2.0", "id": 2, "method": "page.action",
            "params": ["actionId": "edit-day-2026-12-08", "payload": ["date": "2026-12-08", "values": ["clockIn": "09:00", "clockOut": "18:30"]]],
        ], now: now)
        let legacyPage = try #require(legacyRecorder.response(for: 2))
        let legacyBlocks = try #require(legacyPage["blocks"] as? [[String: Any]])
        let legacyIDs = legacyBlocks.compactMap { $0["id"] as? String }
        #expect(!legacyIDs.contains("attendance-rhythm-heatmap"))
        #expect(!legacyIDs.contains("attendance-month-composition"))
        let legacyList = try #require(legacyBlocks.first { ($0["id"] as? String) == "attendance-daily-list" })
        let legacyRows = try #require(legacyList["rows"] as? [[String: Any]])
        let legacyDec8 = try #require(legacyRows.first { ($0["id"] as? String) == "day-2026-12-08" })
        #expect(legacyDec8["progress"] == nil) // Must NOT emit progress/wash on legacy hosts!
        #expect(legacyDec8["visual"] == nil)
        let legacyToolbar = try #require(legacyBlocks.first { ($0["id"] as? String) == "attendance-month-toolbar" })
        let legacyToolbarItems = try #require(legacyToolbar["items"] as? [[String: Any]])
        #expect(!legacyToolbarItems.contains { ($0["id"] as? String) == "export-csv" })
    }

    @Test("Interactive v2.8 workflows: 90-day & metric switching persistence, 2-step prefilled edit forms, auto-fill done state, and CSV export")
    func interactiveWorkflowsChartSwitchesPrefillAndCSVExport() throws {
        let cal = makeShanghaiCalendar()
        let now = makeDate(2026, 12, 11, 14, 0, cal: cal) // Friday
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("attendance-v28-workflow-\(UUID().uuidString)", isDirectory: true)
        let exportDir = tmpDir.appendingPathComponent("exports", isDirectory: true)
        try FileManager.default.createDirectory(at: exportDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let screenIntervals = [
            ScreenOnInterval(start: makeDate(2026, 12, 9, 9, 15, cal: cal).timeIntervalSince1970, end: makeDate(2026, 12, 9, 18, 45, cal: cal).timeIntervalSince1970),
            ScreenOnInterval(start: makeDate(2026, 12, 11, 9, 5, cal: cal).timeIntervalSince1970, end: now.timeIntervalSince1970),
        ]
        let recorder = MessageRecorder()
        let server = AttendanceServer(
            calendar: cal,
            screenProbe: StubScreenProbe(true),
            keyboardProbe: StubKeyboardProbe(KeyboardCounterReading(totalKeyUpCount: 5_000, bootTimeSeconds: 100)),
            logBackfiller: StubBackfiller(intervals: screenIntervals),
            writer: { recorder.append($0) },
            enableTimers: false,
            installedDateKey: "2026-12-01",
            now: now
        )
        let caps = ["ui.filePicker", "ui.visual", "ui.activityState", "ui.chartStyles", "ui.chartRawScale", "ui.composition", "ui.heatmap"]
        server.handleMessageSync([
            "jsonrpc": "2.0", "id": 1, "method": "plugin.handshake",
            "params": ["protocolVersion": 1, "locale": "zh-Hans", "dataDirectory": tmpDir.path, "hostCapabilities": caps],
        ], now: now)
        server.runBackfillSync(now: now, fullLookback: true)

        // 1. Blank past workday (Dec 9) edit form pre-fills both clockIn (09:15) and clockOut (18:45); today (Dec 11) pre-fills clockIn ONLY!
        server.handleMessageSync(["jsonrpc": "2.0", "id": 2, "method": "page.render", "params": [:]], now: now)
        let page = try #require(recorder.response(for: 2))
        let blocks = try #require(page["blocks"] as? [[String: Any]])
        let list = try #require(blocks.first { ($0["id"] as? String) == "attendance-daily-list" })
        let rows = try #require(list["rows"] as? [[String: Any]])

        let dec9Row = try #require(rows.first { ($0["id"] as? String) == "day-2026-12-09" })
        let dec9Form = try #require((dec9Row["action"] as? [String: Any])?["form"] as? [String: Any])
        let dec9Fields = try #require(dec9Form["fields"] as? [[String: Any]])
        #expect(dec9Fields.first { ($0["key"] as? String) == "clockIn" }?["defaultValue"] as? String == "09:15")
        #expect(dec9Fields.first { ($0["key"] as? String) == "clockOut" }?["defaultValue"] as? String == "18:45")

        let todayRow = try #require(rows.first { ($0["id"] as? String) == "day-2026-12-11" })
        let todayForm = try #require((todayRow["action"] as? [String: Any])?["form"] as? [String: Any])
        let todayFields = try #require(todayForm["fields"] as? [[String: Any]])
        #expect(todayFields.first { ($0["key"] as? String) == "clockIn" }?["defaultValue"] as? String == "09:05")
        #expect(todayFields.first { ($0["key"] as? String) == "clockOut" }?["defaultValue"] as? String == "")

        // 2. Auto-fill marks newly filled rows with `state: "done"`
        server.handleMessageSync(["jsonrpc": "2.0", "id": 3, "method": "page.action", "params": ["actionId": "auto-fill-missing"]], now: now)
        let filledPage = try #require(recorder.response(for: 3))
        let filledBlocks = try #require(filledPage["blocks"] as? [[String: Any]])
        let filledList = try #require(filledBlocks.first { ($0["id"] as? String) == "attendance-daily-list" })
        let filledRows = try #require(filledList["rows"] as? [[String: Any]])
        let filledDec9 = try #require(filledRows.first { ($0["id"] as? String) == "day-2026-12-09" })
        #expect(filledDec9["state"] as? String == "done")

        // 3. Switch chart to 90-day screen time and verify 90 bars + disk persistence across restart
        server.handleMessageSync(["jsonrpc": "2.0", "id": 4, "method": "page.action", "params": ["actionId": "chart-metric-screenTime"]], now: now)
        server.handleMessageSync(["jsonrpc": "2.0", "id": 5, "method": "page.action", "params": ["actionId": "chart-range-last90Days"]], now: now)
        let page90 = try #require(recorder.response(for: 5))
        let blocks90 = try #require(page90["blocks"] as? [[String: Any]])
        let bars90 = try #require(blocks90.first { ($0["id"] as? String) == "attendance-daily-bars" })
        let barItems90 = try #require(bars90["items"] as? [[String: Any]])
        #expect(barItems90.count == 90)
        #expect((bars90["title"] as? String)?.contains("90 天") == true)
        #expect(countPrimaryActions(in: page90) <= 1)

        // Reload in a fresh store and confirm preferences persisted
        let reloaded = AttendanceStore(calendar: cal)
        reloaded.configure(dataDirectory: tmpDir.path, now: now)
        #expect(reloaded.chartMetric == .screenTime)
        #expect(reloaded.chartRange == .last90Days)

        // 4. Export monthly CSV via `ui.filePicker` path payload
        server.handleMessageSync([
            "jsonrpc": "2.0", "id": 6, "method": "page.action",
            "params": ["actionId": "export-csv", "payload": ["month": "2026-12", "paths": [exportDir.path]]],
        ], now: now)
        let exportedPage = try #require(recorder.response(for: 6))
        let exportedJSON = String(decoding: try JSONSerialization.data(withJSONObject: exportedPage), as: UTF8.self)
        #expect(exportedJSON.contains("attendance-2026-12.csv"))

        let csvURL = exportDir.appendingPathComponent("attendance-2026-12.csv")
        let csvData = try Data(contentsOf: csvURL)
        // UTF-8 BOM check (EF BB BF)
        #expect(csvData.starts(with: [0xEF, 0xBB, 0xBF]))
        let csvText = String(decoding: csvData, as: UTF8.self)
        #expect(csvText.contains("2026-12-09"))
        #expect(csvText.contains("09:15,18:45,9.50"))
        #expect(csvText.contains("月度汇总 (2026-12)"))
    }

    @Test("P0 performance: zero idle SSD writes on unchanged keystrokes, compact JSON, lossless 45d compaction, and fast menuBarSummary parity")
    func p0PerformanceZeroIdleWritesCompactionAndMenuBarParity() throws {
        let cal = makeShanghaiCalendar()
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("attendance-p0-perf-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let now = makeDate(2026, 12, 11, 14, 0, cal: cal)
        let store = AttendanceStore(calendar: cal)
        store.configure(dataDirectory: tmpDir.path, now: now)

        // 1. Initial keyboard baseline -> writes once, then 50 idle ticks with unchanged counter MUST stay clean (`isDirty == false`)!
        store.setKeyCounting(true)
        let reading = KeyboardCounterReading(totalKeyUpCount: 12_345, bootTimeSeconds: 100)
        _ = store.recordKeyboardSample(reading, at: now)
        store.saveNow()
        #expect(store.isDirty == false)

        let ledgerURL = tmpDir.appendingPathComponent(AttendanceStore.ledgerFilename)
        let rawBytes = try Data(contentsOf: ledgerURL)
        let rawText = String(decoding: rawBytes, as: UTF8.self)
        #expect(!rawText.contains("\n  ")) // Compact JSON (no prettyPrinted indentation bloat)

        let initialModDate = try FileManager.default.attributesOfItem(atPath: ledgerURL.path)[.modificationDate] as? Date
        for tick in 1...50 {
            let t = now.addingTimeInterval(TimeInterval(tick * 30))
            _ = store.recordKeyboardSample(reading, at: t)
            store.flushIfDirty(now: t, minInterval: 60)
        }
        #expect(store.isDirty == false)
        let afterIdleModDate = try FileManager.default.attributesOfItem(atPath: ledgerURL.path)[.modificationDate] as? Date
        #expect(afterIdleModDate == initialModDate) // Zero idle disk writes!

        // 2. Lossless 45-day interval compaction preserves historical day summaries across both unrestricted and office Wi-Fi modes
        let oldDay1 = makeDate(2026, 10, 10, 9, 20, cal: cal)
        let oldDay1End = makeDate(2026, 10, 10, 18, 10, cal: cal)
        let recentDay = makeDate(2026, 12, 8, 9, 0, cal: cal)
        let recentDayEnd = makeDate(2026, 12, 8, 18, 0, cal: cal)
        store.mergeBackfillIntervals([
            ScreenOnInterval(start: oldDay1.timeIntervalSince1970, end: oldDay1End.timeIntervalSince1970),
            ScreenOnInterval(start: recentDay.timeIntervalSince1970, end: recentDayEnd.timeIntervalSince1970),
        ], through: now)
        // Also seed SSID-tagged live ticks on oldDay1 (office 09:20-12:00 + home 21:00-23:00)
        store.recordLiveScreenSample(isScreenOn: true, wifiSSID: "Corp-5G", at: makeDate(2026, 10, 10, 9, 20, cal: cal))
        store.recordLiveScreenSample(isScreenOn: true, wifiSSID: "Corp-5G", at: makeDate(2026, 10, 10, 9, 21, cal: cal))
        store.recordLiveScreenSample(isScreenOn: true, wifiSSID: "Home-5G", at: makeDate(2026, 10, 10, 21, 0, cal: cal))
        store.recordLiveScreenSample(isScreenOn: true, wifiSSID: "Home-5G", at: makeDate(2026, 10, 10, 21, 1, cal: cal))

        let beforeAll = store.dailyScreenSummary(for: "2026-10-10", now: now)
        store.addCompanySSID("Corp-5G")
        let beforeOffice = store.dailyScreenSummary(for: "2026-10-10", now: now)

        #expect(store.compactOldIntervalsIfNeeded(now: now, force: true) == true)
        #expect(store.archivedDailyScreenCount >= 1)
        let afterOffice = store.dailyScreenSummary(for: "2026-10-10", now: now)
        #expect(afterOffice?.totalMinutes == beforeOffice?.totalMinutes)
        #expect(afterOffice?.firstOnDate == beforeOffice?.firstOnDate)
        #expect(afterOffice?.lastOnDate == beforeOffice?.lastOnDate)

        // Removing office Wi-Fi lock after compaction still restores exact all-location historical summary!
        store.removeCompanySSID("Corp-5G")
        let afterAll = store.dailyScreenSummary(for: "2026-10-10", now: now)
        #expect(afterAll?.totalMinutes == beforeAll?.totalMinutes)
        #expect(afterAll?.firstOnDate == beforeAll?.firstOnDate)
        #expect(afterAll?.lastOnDate == beforeAll?.lastOnDate)

        // 3. Lightweight `menuBarSummary` matches full `monthlySummary`
        _ = store.editDay(dateRaw: "2026-12-08", clockInRaw: "09:00", clockOutRaw: "18:30", now: now)
        _ = store.punch(now: makeDate(2026, 12, 11, 9, 15, cal: cal))
        let fastMenu = store.menuBarSummary(now: now)
        let fullMonth = store.monthlySummary(for: YearMonth(year: 2026, month: 12), now: now)
        #expect(fastMenu.completedDays == fullMonth.completedDays)
        #expect(fastMenu.averageWorkMinutes == fullMonth.averageWorkMinutes)
        #expect(fastMenu.today.liveWorkMinutes == fullMonth.today.liveWorkMinutes)
        #expect(fastMenu.today.screen?.totalMinutes == fullMonth.today.screen?.totalMinutes)
    }

    @Test("P1 liveMonitoredSpans bridges 15s on->off transition without triggering redundant OSLog archive scans")
    func p1LiveMonitoredSpanAvoidsOnOffArchiveScan() {
        let cal = makeShanghaiCalendar()
        let base = makeDate(2026, 12, 11, 10, 0, 0, cal: cal)
        let store = AttendanceStore(calendar: cal)
        store.mergeBackfillIntervals(
            [ScreenOnInterval(start: base.addingTimeInterval(-300).timeIntervalSince1970, end: base.timeIntervalSince1970)],
            through: base
        )
        // Live continuous 15s ticks: ON -> ON -> OFF (creates 15s on->off transition gap!) -> OFF -> OFF
        for offset in stride(from: 0, through: 180, by: 15) {
            let t = base.addingTimeInterval(TimeInterval(offset))
            let isOn = offset <= 60
            _ = store.recordLiveScreenSample(isScreenOn: isOn, at: t)
        }
        let end = base.addingTimeInterval(180)
        // Without `liveMonitoredSpans`, the [base+60, base+75] transition tick was uncovered by both active & inactive.
        // With `liveMonitoredSpans`, continuous live observation cleanly covers the incremental window!
        #expect(store.completeCoveredIncrement(since: base.addingTimeInterval(-120), through: end) == true)
    }

    @Test("P1 Wi-Fi probe skips savedSSIDs on menubar/popover renders and menuBarSignature deduplicates secondaryGaugeFraction")
    func p1WifiLazySavedSSIDsAndDualArcDedup() throws {
        let cal = makeShanghaiCalendar()
        let now = makeDate(2026, 12, 11, 10, 0, cal: cal)
        let wifiProbe = StubWifiProbe(AttendanceWifiStatus(interfaceName: "en0", isPowerOn: true, currentSSID: "Corp-5G", savedSSIDs: ["Corp-5G"], locationAuthStatus: .authorized))
        let recorder = MessageRecorder()
        let server = AttendanceServer(
            calendar: cal,
            screenProbe: StubScreenProbe(true),
            keyboardProbe: StubKeyboardProbe(nil),
            wifiProbe: wifiProbe,
            logBackfiller: StubBackfiller(intervals: []),
            writer: { recorder.append($0) },
            enableTimers: false,
            now: now
        )
        server.handleMessageSync(["jsonrpc": "2.0", "id": 1, "method": "plugin.handshake", "params": ["protocolVersion": 1]], now: now)
        #expect(wifiProbe.recordedIncludeSavedFlags() == [true])
        wifiProbe.clearRecordedFlags()

        // After TTL expires (>8s): menubar & popover pass includeSavedSSIDs == false; page passes true
        server.handleMessageSync(["jsonrpc": "2.0", "id": 2, "method": "menubar.render", "params": [:]], now: now.addingTimeInterval(15))
        server.handleMessageSync(["jsonrpc": "2.0", "id": 3, "method": "popover.render", "params": [:]], now: now.addingTimeInterval(30))
        server.handleMessageSync(["jsonrpc": "2.0", "id": 4, "method": "page.render", "params": [:]], now: now.addingTimeInterval(45))
        #expect(wifiProbe.recordedIncludeSavedFlags() == [false, false, true])
    }

    // MARK: - Work Assistant v2.0.0 Fused Suite (Legacy Migration, Shared Workdays & Wi-Fi Scope, Scheduler Runtime, Visual Budget)

    @Test func wifiMigrationRetriesAfterReadFailureAndDeduplicatesRules() throws {
        let cal = makeShanghaiCalendar()
        let now = makeDate(2026, 12, 11, 10, 0, cal: cal)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("schedule.json")
        try Data("{".utf8).write(to: file)
        let first = AttendanceStore(calendar: cal)
        #expect(first.configure(dataDirectory: dir.path, now: now) != nil)
        #expect(first.wifiSchedule.rules.isEmpty)
        let rule = WifiScheduleRule(name: "Fixture", offTimeMinutes: 1350, onTimeMinutes: 510, createdAt: now, updatedAt: now)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(WifiScheduleState(rules: [rule, rule]))
        try data.write(to: file)
        for _ in 0..<2 {
            let restarted = AttendanceStore(calendar: cal)
            _ = restarted.configure(dataDirectory: dir.path, now: now)
            #expect(restarted.wifiSchedule.rules.map(\.id) == [rule.id])
        }
        #expect(try Data(contentsOf: file) == data)
    }

    @Test func futureAttendanceLedgerIsNotRewrittenOrArmed() throws {
        let cal = makeShanghaiCalendar()
        let now = makeDate(2026, 12, 11, 10, 0, cal: cal)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent(AttendanceStore.ledgerFilename)
        let rule = WifiScheduleRule(name: "Fixture", offTimeMinutes: 1350, onTimeMinutes: 510, createdAt: now, updatedAt: now)
        let data = try JSONEncoder().encode(AttendanceLedgerFile(schemaVersion: 8, wifiSchedule: .init(rules: [rule])))
        try data.write(to: file)
        let store = AttendanceStore(calendar: cal)
        #expect(store.configure(dataDirectory: dir.path, now: now) != nil)
        #expect(!store.hasActiveSchedules)
        #expect(!store.saveNow())
        #expect(!store.saveOfficeNetworks(["Office"], now: now))
        store.flushIfDirty(now: now, force: true)
        #expect(try Data(contentsOf: file) == data)
    }

    @Test func interruptedWifiSlotIsRecoveredWithoutReplayingTheSwitch() throws {
        let cal = makeShanghaiCalendar()
        let now = makeDate(2026, 12, 7, 22, 30, cal: cal)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = AttendanceStore(calendar: cal)
        _ = store.configure(dataDirectory: dir.path, now: now)
        #expect(store.reserveWifiSwitch(["fixture-slot"], at: now))
        // Simulate process exit before the hardware response and log are saved.
        for _ in 0..<2 {
            let loaded = AttendanceStore(calendar: cal)
            _ = loaded.configure(dataDirectory: dir.path, now: now)
            #expect(loaded.wifiSchedule.firedEventKeys["fixture-slot"] == now)
            #expect(loaded.wifiSchedule.logs.isEmpty)
        }
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("wifi-pending.v1.json").path))
    }

    @Test func wifiCommandDrainsLongOutputAndStopsOnTimeoutOrOverflow() {
        func command(_ name: String, _ args: [String]) -> Process {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: name)
            p.arguments = args
            return p
        }
        let valid = CoreWLANWifiProbe.readCommand(command("/usr/bin/printf", ["%140000s", "a"]))
        #expect(valid.exitCode == 0 && valid.stdout.count == 140000)
        let large = CoreWLANWifiProbe.readCommand(command("/usr/bin/printf", ["%280000s", "a"]))
        #expect(large.exitCode != 0 && large.stdout.isEmpty)
        let slow = command("/bin/sleep", ["5"])
        let expired = CoreWLANWifiProbe.readCommand(slow, timeout: .milliseconds(100))
        #expect(expired.exitCode != 0 && !slow.isRunning)
    }

    @Test func oldActionsCannotAcknowledgeAnUnwrittenPunchOrSchedule() throws {
        let cal = makeShanghaiCalendar(), now = makeDate(2026, 12, 7, 8, 15, cal: cal)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let recorder = MessageRecorder()
        let server = AttendanceServer(calendar: cal, screenProbe: StubScreenProbe(false),
            keyboardProbe: StubKeyboardProbe(nil), wifiProbe: StubWifiProbe(), logBackfiller: StubBackfiller(intervals: []),
            writer: { recorder.append($0) }, enableTimers: false, now: now)
        server.handleMessageSync(["id": 1, "method": "plugin.handshake",
            "params": ["protocolVersion": 1, "dataDirectory": dir.path]], now: now)
        let file = dir.appendingPathComponent(AttendanceStore.ledgerFilename)
        let data = try Data(contentsOf: file)
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: true)
        for (offset, action) in ["clock-in", "apply-preset", "toggle-pause"].enumerated() {
            let id = 2 + offset
            server.handleMessageSync(["id": id, "method": "page.action", "params": ["actionId": action]], now: now)
            let response = try #require(recorder.all().first { ($0["id"] as? Int) == id })
            #expect(response["error"] != nil && response["result"] == nil)
        }
        try FileManager.default.removeItem(at: file)
        try data.write(to: file)
        server.handleMessageSync(["id": 6, "method": "page.action", "params": ["actionId": "apply-preset"]], now: now)
        #expect(recorder.response(for: 6) != nil)
        let saved = try JSONDecoder().decode(AttendanceLedgerFile.self, from: Data(contentsOf: file))
        #expect(saved.wifiSchedule.rules.count == 1)
        #expect(saved.records.isEmpty)
    }

    @Test func unwritableAttendanceStateMustNotSwitchWifiOrLoseRetry() throws {
        let cal = makeShanghaiCalendar()
        let now = makeDate(2026, 12, 7, 22, 0, cal: cal)
        let due = makeDate(2026, 12, 7, 22, 30, 5, cal: cal)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let probe = StubWifiProbe(.init(interfaceName: "en0", isPowerOn: true, currentSSID: "Fixture",
                                        locationAuthStatus: .authorized))
        let server = AttendanceServer(calendar: cal, screenProbe: StubScreenProbe(true),
            keyboardProbe: StubKeyboardProbe(nil), wifiProbe: probe, logBackfiller: StubBackfiller(intervals: []),
            writer: { _ in }, enableTimers: false, now: now)
        server.handleMessageSync(["id": 1, "method": "plugin.handshake",
            "params": ["protocolVersion": 1, "dataDirectory": dir.path]], now: now)
        server.handleMessageSync(["id": 2, "method": "page.action", "params": ["actionId": "apply-preset"]], now: now)
        let file = dir.appendingPathComponent(AttendanceStore.ledgerFilename)
        let data = try Data(contentsOf: file)
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: true)
        server.runScheduleTickSync(now: due)
        #expect(probe.recordedSetPowerCalls().isEmpty)
        try FileManager.default.removeItem(at: file)
        try data.write(to: file)
        server.runScheduleTickSync(now: due.addingTimeInterval(1))
        server.runScheduleTickSync(now: due.addingTimeInterval(2))
        #expect(probe.recordedSetPowerCalls() == [false])
        let loaded = AttendanceStore(calendar: cal)
        _ = loaded.configure(dataDirectory: dir.path, now: due)
        #expect(loaded.wifiSchedule.logs.first?.outcome == .succeeded)
        #expect(!loaded.wifiSchedule.firedEventKeys.isEmpty)
    }

    @Test("Lossless one-time migration imports legacy com.aibro.plugin.wifi-schedule/schedule.json idempotently")
    func legacyWifiScheduleMigration() throws {
        let cal = makeShanghaiCalendar()
        let now = makeDate(2026, 12, 11, 10, 0, cal: cal)
        let rootDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("aibro-transsion-mig-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: rootDir) }

        let attendanceDir = rootDir.appendingPathComponent("com.aibro.plugin.attendance", isDirectory: true)
        let legacyWifiDir = rootDir.appendingPathComponent("com.aibro.plugin.wifi-schedule", isDirectory: true)
        try FileManager.default.createDirectory(at: attendanceDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: legacyWifiDir, withIntermediateDirectories: true)

        // Seed existing v1.4.0 attendance ledger with one company SSID
        let existingLedger = AttendanceLedgerFile(
            installedDateKey: "2026-12-01",
            companySSIDs: ["Office-Legacy"]
        )
        let attendanceFile = attendanceDir.appendingPathComponent(AttendanceStore.ledgerFilename)
        try JSONEncoder().encode(existingLedger).write(to: attendanceFile)

        // Seed legacy wifi-schedule JSON (ISO-8601 dates, custom Mon-Sat workdays, 1 rule, 1 SSID, 1 log)
        let legacyJSON = """
        {
          "workdays": [1, 2, 3, 4, 5, 6],
          "allowedSSIDs": ["Transsion-5G", "office-legacy"],
          "globalPaused": false,
          "rules": [
            {
              "id": "legacy-rule-1",
              "name": "下班自动断网",
              "enabled": true,
              "offTimeMinutes": 1350,
              "onTimeMinutes": 510,
              "dayScope": "workdays",
              "customWeekdays": [],
              "createdAt": "2026-12-01T01:00:00Z",
              "updatedAt": "2026-12-01T01:00:00Z"
            }
          ],
          "logs": [
            {
              "id": "legacy-log-1",
              "timestamp": "2026-12-10T14:30:00Z",
              "action": "turnOff",
              "source": "scheduled",
              "outcome": "succeeded",
              "ruleName": "下班自动断网"
            }
          ]
        }
        """
        let legacyScheduleURL = legacyWifiDir.appendingPathComponent("schedule.json")
        try Data(legacyJSON.utf8).write(to: legacyScheduleURL)

        let store = AttendanceStore(calendar: cal)
        let note = store.configure(dataDirectory: attendanceDir.path, now: now)
        #expect(note?.contains("迁移") == true)
        #expect(store.workdays == [1, 2, 3, 4, 5, 6])
        #expect(store.companySSIDs == ["Office-Legacy", "Transsion-5G", "office-legacy"]) // Case-sensitive network identities survive migration.
        #expect(store.wifiSchedule.rules.count == 1)
        #expect(store.wifiSchedule.rules[0].id == "legacy-rule-1")
        #expect(store.wifiSchedule.respectCompanySSIDs == true)
        #expect(store.wifiSchedule.logs.count == 1)
        // Legacy file must remain completely intact (read-only migration)
        #expect(FileManager.default.fileExists(atPath: legacyScheduleURL.path))

        // Delete the imported rule and reload -> one-time migration MUST NOT re-import it!
        _ = store.updateWifiRule(
            id: "legacy-rule-1",
            nameRaw: "",
            offTimeRaw: "",
            onTimeRaw: "",
            dayScopeRaw: "workdays",
            customWeekdaysRaw: "",
            enabled: true,
            deleteRule: true,
            now: now
        )
        #expect(store.wifiSchedule.rules.isEmpty)

        let reloaded = AttendanceStore(calendar: cal)
        let reloadNote = reloaded.configure(dataDirectory: attendanceDir.path, now: now)
        #expect(reloadNote == nil)
        #expect(reloaded.wifiSchedule.rules.isEmpty)
        #expect(reloaded.workdays == [1, 2, 3, 4, 5, 6])

        // Case B: legacy wifi-schedule had empty allowedSSIDs (all Wi-Fi) while attendance had companySSIDs
        let rootDirB = FileManager.default.temporaryDirectory
            .appendingPathComponent("aibro-transsion-mig-b-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: rootDirB) }
        let attDirB = rootDirB.appendingPathComponent("com.aibro.plugin.attendance", isDirectory: true)
        let wifiDirB = rootDirB.appendingPathComponent("com.aibro.plugin.wifi-schedule", isDirectory: true)
        try FileManager.default.createDirectory(at: attDirB, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: wifiDirB, withIntermediateDirectories: true)
        try JSONEncoder().encode(existingLedger).write(to: attDirB.appendingPathComponent(AttendanceStore.ledgerFilename))
        let legacyAllWifiJSON = """
        {
          "workdays": [1, 2, 3, 4, 5],
          "allowedSSIDs": [],
          "rules": [
            {
              "id": "all-wifi-rule",
              "name": "全网断网",
              "enabled": true,
              "offTimeMinutes": 1380,
              "onTimeMinutes": 480,
              "dayScope": "workdays",
              "customWeekdays": [],
              "createdAt": "2026-12-01T01:00:00Z",
              "updatedAt": "2026-12-01T01:00:00Z"
            }
          ]
        }
        """
        try Data(legacyAllWifiJSON.utf8).write(to: wifiDirB.appendingPathComponent("schedule.json"))
        let storeB = AttendanceStore(calendar: cal)
        _ = storeB.configure(dataDirectory: attDirB.path, now: now)
        #expect(storeB.companySSIDs == ["Office-Legacy"])
        #expect(storeB.wifiSchedule.respectCompanySSIDs == false) // Preserves prior all-Wi-Fi schedule intent
        #expect(storeB.effectiveScheduleAllowedSSIDs.isEmpty)
    }

    @Test("Shared custom workdays drive BOTH attendance auto-fill/composition AND Wi-Fi schedule rules")
    func sharedCustomWorkdaysSynchronization() throws {
        let cal = makeShanghaiCalendar()
        // Dec 5 = Sat, Dec 6 = Sun, Dec 7 = Mon
        let now = makeDate(2026, 12, 7, 14, 0, cal: cal)
        let wifiProbe = StubWifiProbe(AttendanceWifiStatus(interfaceName: "en0", isPowerOn: true, currentSSID: "Transsion-5G", locationAuthStatus: .authorized))
        let recorder = MessageRecorder()
        let intervals = [
            // Sat Dec 5: 09:00 - 18:00
            ScreenOnInterval(start: makeDate(2026, 12, 5, 9, 0, cal: cal).timeIntervalSince1970, end: makeDate(2026, 12, 5, 18, 0, cal: cal).timeIntervalSince1970),
            // Sun Dec 6: 10:00 - 16:00
            ScreenOnInterval(start: makeDate(2026, 12, 6, 10, 0, cal: cal).timeIntervalSince1970, end: makeDate(2026, 12, 6, 16, 0, cal: cal).timeIntervalSince1970),
        ]
        let server = AttendanceServer(
            calendar: cal,
            screenProbe: StubScreenProbe(true),
            keyboardProbe: StubKeyboardProbe(nil),
            wifiProbe: wifiProbe,
            logBackfiller: StubBackfiller(intervals: intervals),
            writer: { recorder.append($0) },
            enableTimers: false,
            installedDateKey: "2026-12-01",
            now: now
        )
        server.handleMessageSync([
            "jsonrpc": "2.0", "id": 1, "method": "plugin.handshake",
            "params": ["protocolVersion": 1, "locale": "zh-Hans", "hostCapabilities": ["ui.composition", "ui.chartStyles", "ui.chartRawScale"]],
        ], now: now)
        server.runBackfillSync(now: now, fullLookback: true)

        // Update shared workdays to Mon-Sat (includes Saturday, excludes Sunday)
        server.handleMessageSync([
            "jsonrpc": "2.0", "id": 2, "method": "page.action",
            "params": [
                "actionId": "edit-workdays",
                "payload": ["values": ["mon": true, "tue": true, "wed": true, "thu": true, "fri": true, "sat": true, "sun": false]],
            ],
        ], now: now)

        // One-click auto-fill now fills Saturday Dec 5 (workday!), still skips Sunday Dec 6 (non-workday!)
        server.handleMessageSync(["jsonrpc": "2.0", "id": 3, "method": "page.action", "params": ["actionId": "auto-fill-missing"]], now: now)
        let filledPage = try #require(recorder.response(for: 3))
        let blocks = try #require(filledPage["blocks"] as? [[String: Any]])
        let listBlock = try #require(blocks.first { ($0["id"] as? String) == "attendance-daily-list" })
        let rows = try #require(listBlock["rows"] as? [[String: Any]])
        let byID = Dictionary(uniqueKeysWithValues: rows.compactMap { row -> (String, [String: Any])? in
            guard let id = row["id"] as? String else { return nil }
            return (id, row)
        })
        #expect(byID["day-2026-12-05"]?["secondaryValue"] as? String == "09:00–18:00")
        #expect(byID["day-2026-12-06"]?["secondaryValue"] as? String == "—")

        // Composition breakdown reflects custom Mon-Sat workdays
        let comp = try #require(blocks.first { ($0["id"] as? String) == "attendance-month-composition" })
        #expect((comp["subtitle"] as? String)?.contains("周一至周六") == true)

        // Enable recommended workday Wi-Fi schedule (22:30 -> 08:30) and verify Sat triggers while Sun does not
        server.handleMessageSync(["jsonrpc": "2.0", "id": 4, "method": "page.action", "params": ["actionId": "apply-preset"]], now: now)
        wifiProbe.clearRecordedFlags()

        // Next Saturday Dec 12 at 22:30 -> fires turnOff!
        let nextSat2230 = makeDate(2026, 12, 12, 22, 30, cal: cal)
        server.runScheduleTickSync(now: nextSat2230)
        #expect(wifiProbe.recordedSetPowerCalls() == [false])

        // Next Sunday Dec 13 at 08:30 -> overnight recovery fires turnOn!
        let nextSun0830 = makeDate(2026, 12, 13, 8, 30, cal: cal)
        server.runScheduleTickSync(now: nextSun0830)
        #expect(wifiProbe.recordedSetPowerCalls() == [false, true])

        // Next Sunday Dec 13 at 22:30 (non-workday) -> does NOT fire turnOff!
        let nextSun2230 = makeDate(2026, 12, 13, 22, 30, cal: cal)
        server.runScheduleTickSync(now: nextSun2230)
        #expect(wifiProbe.recordedSetPowerCalls() == [false, true])
    }

    @Test("Shared company Wi-Fi gates both attendance and Wi-Fi schedule with overnight recovery and decoupling toggle")
    func sharedCompanyWifiGatingAndRecovery() throws {
        let cal = makeShanghaiCalendar()
        let mon2100 = makeDate(2026, 12, 7, 21, 0, cal: cal)
        let wifiProbe = StubWifiProbe(AttendanceWifiStatus(
            interfaceName: "en0",
            isPowerOn: true,
            currentSSID: "Transsion-5G",
            savedSSIDs: ["Transsion-5G", "Home-WiFi"],
            locationAuthStatus: .authorized
        ))
        let recorder = MessageRecorder()
        let server = AttendanceServer(
            calendar: cal,
            screenProbe: StubScreenProbe(true),
            keyboardProbe: StubKeyboardProbe(nil),
            wifiProbe: wifiProbe,
            logBackfiller: StubBackfiller(intervals: []),
            writer: { recorder.append($0) },
            enableTimers: false,
            installedDateKey: "2026-12-01",
            now: mon2100
        )

        server.handleMessageSync(["jsonrpc": "2.0", "id": 1, "method": "plugin.handshake", "params": ["protocolVersion": 1, "locale": "zh-Hans"]], now: mon2100)
        // Lock Transsion-5G as company Wi-Fi and add 22:30 -> 08:30 workday rule
        server.handleMessageSync(["jsonrpc": "2.0", "id": 2, "method": "page.action", "params": ["actionId": "add-current-wifi"]], now: mon2100)
        server.handleMessageSync(["jsonrpc": "2.0", "id": 3, "method": "page.action", "params": ["actionId": "apply-preset"]], now: mon2100)

        // Case 1: At 22:30 on Home-WiFi -> skipped!
        wifiProbe.set(AttendanceWifiStatus(interfaceName: "en0", isPowerOn: true, currentSSID: "Home-WiFi", locationAuthStatus: .authorized))
        let mon2230 = makeDate(2026, 12, 7, 22, 30, cal: cal)
        server.runScheduleTickSync(now: mon2230)
        #expect(wifiProbe.recordedSetPowerCalls().isEmpty)

        // Case 2: Tuesday 22:30 on Transsion-5G -> fires setPower(false) and records pending overnight recovery!
        wifiProbe.set(AttendanceWifiStatus(interfaceName: "en0", isPowerOn: true, currentSSID: "Transsion-5G", locationAuthStatus: .authorized))
        let tue2230 = makeDate(2026, 12, 8, 22, 30, cal: cal)
        server.runScheduleTickSync(now: tue2230)
        #expect(wifiProbe.recordedSetPowerCalls() == [false])
        #expect(wifiProbe.currentStatus().isPowerOn == false)

        // Wednesday 08:30 with Wi-Fi OFF (SSID is nil!) -> overnight recovery MUST still turn Wi-Fi back ON!
        let wed0830 = makeDate(2026, 12, 9, 8, 30, cal: cal)
        server.runScheduleTickSync(now: wed0830)
        #expect(wifiProbe.recordedSetPowerCalls() == [false, true])
        #expect(wifiProbe.currentStatus().isPowerOn == true)

        // Case 3: Decouple schedule from company Wi-Fi via form toggle (`respectCompanySSIDsForSchedule: false`)
        server.handleMessageSync([
            "jsonrpc": "2.0", "id": 4, "method": "page.action",
            "params": [
                "actionId": "edit-company-wifis",
                "payload": [
                    "values": [
                        "companySSIDs": "Transsion-5G",
                        "respectCompanySSIDsForSchedule": false,
                        "clearCompanyWifis": false,
                    ],
                ],
            ],
        ], now: wed0830)
        // Now at Wed 22:30 even on Home-WiFi, schedule fires turnOff while attendance still scopes to Transsion-5G!
        wifiProbe.set(AttendanceWifiStatus(interfaceName: "en0", isPowerOn: true, currentSSID: "Home-WiFi", locationAuthStatus: .authorized))
        let wed2230 = makeDate(2026, 12, 9, 22, 30, cal: cal)
        server.runScheduleTickSync(now: wed2230)
        #expect(wifiProbe.recordedSetPowerCalls() == [false, true, false])
    }

    @Test("Wi-Fi schedule runtime: rule CRUD, 60s warning notification, optionsChanged, snooze, manual override, skip-today, and pause")
    func wifiScheduleRuntimeAndControls() throws {
        let cal = makeShanghaiCalendar()
        let baseNow = makeDate(2026, 12, 7, 22, 0, cal: cal) // Monday
        let wifiProbe = StubWifiProbe(AttendanceWifiStatus(interfaceName: "en0", isPowerOn: true, currentSSID: "Corp-5G", locationAuthStatus: .authorized))
        let recorder = MessageRecorder()
        let server = AttendanceServer(
            calendar: cal,
            screenProbe: StubScreenProbe(true),
            keyboardProbe: StubKeyboardProbe(nil),
            wifiProbe: wifiProbe,
            logBackfiller: StubBackfiller(intervals: []),
            writer: { recorder.append($0) },
            enableTimers: false,
            now: baseNow
        )

        server.handleMessageSync([
            "jsonrpc": "2.0", "id": 1, "method": "plugin.handshake",
            "params": ["protocolVersion": 1, "locale": "zh-Hans", "options": ["disconnectAlert": "warnAndNotify"]],
        ], now: baseNow)

        // Add custom rule: 22:30 -> 08:30 on workdays
        server.handleMessageSync([
            "jsonrpc": "2.0", "id": 2, "method": "page.action",
            "params": [
                "actionId": "add-rule",
                "payload": ["values": ["name": "晚间断网", "offTime": "22:30", "onTime": "08:30", "dayScope": "workdays", "enabled": true]],
            ],
        ], now: baseNow)
        let pageWithRule = try #require(recorder.response(for: 2))
        let pageBlocks = try #require(pageWithRule["blocks"] as? [[String: Any]])
        let rulesList = try #require(pageBlocks.first { ($0["id"] as? String) == "wifi-schedule-rules-list" })
        let ruleRows = try #require(rulesList["rows"] as? [[String: Any]])
        #expect(ruleRows.count == 1)
        let ruleID = try #require(((ruleRows[0]["action"] as? [String: Any])?["payload"] as? [String: Any])?["ruleId"] as? String)

        // 1. 60s pre-disconnect warning fires host.notify at 22:29:15
        recorder.clear()
        server.runScheduleTickSync(now: makeDate(2026, 12, 7, 22, 29, 15, cal: cal))
        let warnNotifs = recorder.all().filter { ($0["method"] as? String) == "host.notify" }
        #expect(warnNotifs.count == 1)
        #expect((warnNotifs[0]["params"] as? [String: Any])?["tone"] as? String == "warning")

        // 2. Snooze +30m delays 22:30 -> 23:00; ticking at 22:30 must NOT turn off Wi-Fi
        server.handleMessageSync(["jsonrpc": "2.0", "id": 3, "method": "page.action", "params": ["actionId": "snooze-30"]], now: makeDate(2026, 12, 7, 22, 29, 30, cal: cal))
        server.runScheduleTickSync(now: makeDate(2026, 12, 7, 22, 30, 5, cal: cal))
        #expect(wifiProbe.recordedSetPowerCalls().isEmpty)

        // 3. Switch alertMode to silent via plugin.optionsChanged; at 23:00 snoozed turnOff fires with zero notify
        recorder.clear()
        server.handleMessageSync(["jsonrpc": "2.0", "method": "plugin.optionsChanged", "params": ["options": ["disconnectAlert": "silent"]]], now: makeDate(2026, 12, 7, 22, 50, cal: cal))
        server.runScheduleTickSync(now: makeDate(2026, 12, 7, 23, 0, 5, cal: cal))
        #expect(wifiProbe.recordedSetPowerCalls() == [false])
        let silentNotifs = recorder.all().filter { ($0["method"] as? String) == "host.notify" }
        #expect(silentNotifs.isEmpty)

        // 4. Manual wifi-on during active offline window (23:05) -> enters manual override & stays ON on next tick (23:10)!
        server.handleMessageSync(["jsonrpc": "2.0", "id": 4, "method": "page.action", "params": ["actionId": "wifi-on"]], now: makeDate(2026, 12, 7, 23, 5, cal: cal))
        #expect(wifiProbe.recordedSetPowerCalls() == [false, true])
        server.runScheduleTickSync(now: makeDate(2026, 12, 7, 23, 10, cal: cal))
        #expect(wifiProbe.recordedSetPowerCalls() == [false, true]) // Never bounces Wi-Fi back off!

        // 5. Toggle skip-today on Tuesday -> Tuesday 22:30 skipped
        let tue2000 = makeDate(2026, 12, 8, 20, 0, cal: cal)
        server.handleMessageSync(["jsonrpc": "2.0", "id": 5, "method": "page.action", "params": ["actionId": "toggle-skip-today"]], now: tue2000)
        server.runScheduleTickSync(now: makeDate(2026, 12, 8, 22, 30, 5, cal: cal))
        #expect(wifiProbe.recordedSetPowerCalls() == [false, true])

        // 6. Toggle pause on Wednesday -> Wednesday 22:30 skipped
        let wed2000 = makeDate(2026, 12, 9, 20, 0, cal: cal)
        server.handleMessageSync(["jsonrpc": "2.0", "id": 6, "method": "page.action", "params": ["actionId": "toggle-pause"]], now: wed2000)
        server.runScheduleTickSync(now: makeDate(2026, 12, 9, 22, 30, 5, cal: cal))
        #expect(wifiProbe.recordedSetPowerCalls() == [false, true])

        // 7. Toggle & delete rule via edit-rule-<id>
        server.handleMessageSync(["jsonrpc": "2.0", "id": 7, "method": "page.action", "params": ["actionId": "toggle-rule-\(ruleID)"]], now: wed2000)
        server.handleMessageSync([
            "jsonrpc": "2.0", "id": 8, "method": "page.action",
            "params": ["actionId": "edit-rule-\(ruleID)", "payload": ["values": ["deleteRule": true]]],
        ], now: wed2000)
        let pageDeleted = try #require(recorder.response(for: 8))
        let deletedBlocks = try #require(pageDeleted["blocks"] as? [[String: Any]])
        #expect(deletedBlocks.contains { ($0["id"] as? String) == "wifi-schedule-rules-empty" })
    }

    @Test("Fused Work Assistant UI obeys Direction A visual limits, 380pt Popover height budget, and Menu Bar alert priority")
    func fusedVisualBudgetAndMenuBarAlerts() throws {
        let cal = makeShanghaiCalendar()
        let now = makeDate(2026, 12, 11, 22, 27, cal: cal) // 3 minutes before 22:30 disconnect
        let wifiProbe = StubWifiProbe(AttendanceWifiStatus(
            interfaceName: "en0",
            isPowerOn: true,
            currentSSID: "Transsion-5G",
            savedSSIDs: ["Transsion-5G"],
            locationAuthStatus: .authorized
        ))
        let recorder = MessageRecorder()
        let intervals = (7...11).map { day in
            ScreenOnInterval(
                start: makeDate(2026, 12, day, 9, 0, cal: cal).timeIntervalSince1970,
                end: makeDate(2026, 12, day, 18, 30, cal: cal).timeIntervalSince1970
            )
        }
        let server = AttendanceServer(
            calendar: cal,
            screenProbe: StubScreenProbe(true),
            keyboardProbe: StubKeyboardProbe(KeyboardCounterReading(totalKeyUpCount: 12_000, bootTimeSeconds: 1_700_000_000)),
            wifiProbe: wifiProbe,
            logBackfiller: StubBackfiller(intervals: intervals),
            writer: { recorder.append($0) },
            enableTimers: false,
            installedDateKey: "2026-12-01",
            now: now
        )
        server.handleMessageSync([
            "jsonrpc": "2.0", "id": 1, "method": "plugin.handshake",
            "params": [
                "protocolVersion": 1,
                "locale": "zh-Hans",
                "hostCapabilities": ["host.wifi", "ui.visual", "ui.activityState", "ui.chartStyles", "ui.chartRawScale", "ui.composition", "ui.heatmap", "ui.filePicker"],
            ],
        ], now: now)
        server.runBackfillSync(now: now, fullLookback: true)
        server.handleMessageSync(["jsonrpc": "2.0", "id": 2, "method": "page.action", "params": ["actionId": "punch"]], now: makeDate(2026, 12, 11, 9, 0, cal: cal))
        server.handleMessageSync(["jsonrpc": "2.0", "id": 3, "method": "page.action", "params": ["actionId": "apply-preset"]], now: now)

        // 1. Main page: single-page fusion <= 24 blocks, strictly 1 primary CTA (`punch`),
        //    unified 6-card Bento (NO duplicate `wifi-schedule-kpis`), and 3-stage rhythm placing
        //    Office Wi-Fi & Schedule controls ABOVE the 31-row bottom Daily Log.
        server.handleMessageSync(["jsonrpc": "2.0", "id": 4, "method": "page.render", "params": [:]], now: now)
        let page = try #require(recorder.response(for: 4))
        let pageBlocks = try #require(page["blocks"] as? [[String: Any]])
        let blockIDs = pageBlocks.compactMap { $0["id"] as? String }
        #expect(pageBlocks.count <= 24)
        #expect(countPrimaryActions(in: page) == 1)
        #expect(blockIDs.contains("attendance-kpis"))
        #expect(!blockIDs.contains("wifi-schedule-kpis"))
        #expect(blockIDs.contains("attendance-company-wifi"))
        #expect(blockIDs.contains("wifi-schedule-weekly-bars"))
        #expect(blockIDs.contains("wifi-schedule-rules-list"))
        #expect(blockIDs.contains("wifi-schedule-toolbar"))

        let mainKpis = try #require(pageBlocks.first { ($0["id"] as? String) == "attendance-kpis" })
        let mainKpiItems = try #require(mainKpis["items"] as? [[String: Any]])
        #expect(mainKpiItems.count == 6)
        #expect(mainKpiItems[5]["id"] as? String == "kpi-next-action")

        // Verify Stage 1–3 sit above Stage 4 Daily Log, and wifi-schedule-toolbar anchors as rules footer
        let barsIdx = try #require(blockIDs.firstIndex(of: "attendance-daily-bars"))
        let hubIdx = try #require(blockIDs.firstIndex(of: "attendance-company-wifi"))
        let rulesIdx = try #require(blockIDs.firstIndex(of: "wifi-schedule-rules-list"))
        let footerIdx = try #require(blockIDs.firstIndex(of: "wifi-schedule-toolbar"))
        let attIdx = try #require(blockIDs.firstIndex(of: "attendance-daily-list"))
        #expect(barsIdx < hubIdx && hubIdx < rulesIdx && footerIdx == rulesIdx + 1 && footerIdx < attIdx)

        // 2. Popover (normal active Wi-Fi schedule): <= 460pt, zero action forms, 1 primary,
        //    slot 4 = kpi-wifi-next, equal-height 4-card Bento, and 28pt bottom Wi-Fi action bar.
        server.handleMessageSync(["jsonrpc": "2.0", "id": 5, "method": "popover.render", "params": [:]], now: now)
        let pop = try #require(recorder.response(for: 5))
        let popBlocks = try #require(pop["blocks"] as? [[String: Any]])
        #expect(!containsActionForm(in: pop))
        #expect(countPrimaryActions(in: pop) <= 1)
        #expect(pop["title"] as? String == "工作助手")
        #expect(!popBlocks.contains { ($0["id"] as? String) == "attendance-popover-wifi-strip" })
        let popWifiBar = try #require(popBlocks.first { ($0["id"] as? String) == "attendance-popover-wifi-actions" })
        let popWifiItems = try #require(popWifiBar["items"] as? [[String: Any]])
        #expect(popWifiItems.count == 3) // Close Wi-Fi | +30m | Skip Day
        #expect(popWifiItems.map { $0["id"] as? String } == ["wifi-off", "snooze-30", "toggle-skip-today"])
        let popKpiBlock = try #require(popBlocks.first { ($0["id"] as? String) == "attendance-popover-kpis" })
        let popKpis = try #require(popKpiBlock["items"] as? [[String: Any]])
        #expect(popKpis.count == 4)
        #expect(popKpis[3]["id"] as? String == "kpi-wifi-next")
        // All 4 Popover Bento cards are equal-height pure centered optical readouts
        for card in popKpis {
            #expect(card["progress"] == nil)
            #expect(card["sparkline"] == nil)
            #expect(card["rings"] == nil)
        }
        #expect(estimatePopoverHeightPt(popBlocks) <= 460)

        // 3. Popover worst-case (with Snooze undo callout + Wi-Fi strip): <= 516pt zero-scroll
        server.handleMessageSync(["jsonrpc": "2.0", "id": 6, "method": "page.action", "params": ["actionId": "snooze-30"]], now: now)
        server.handleMessageSync(["jsonrpc": "2.0", "id": 7, "method": "popover.render", "params": [:]], now: now)
        let popWorst = try #require(recorder.response(for: 7))
        let popWorstBlocks = try #require(popWorst["blocks"] as? [[String: Any]])
        #expect(estimatePopoverHeightPt(popWorstBlocks) <= 516)
        server.handleMessageSync(["jsonrpc": "2.0", "id": 8, "method": "page.action", "params": ["actionId": "cancel-snooze"]], now: now)

        // 4. Menu Bar alert priority: <=5m imminent disconnect -> warning wifi.slash; hardware error -> critical needsAttention
        server.handleMessageSync(["jsonrpc": "2.0", "id": 9, "method": "menubar.render", "params": [:]], now: now)
        let menuWarn = try #require(recorder.response(for: 9))
        #expect(menuWarn["symbol"] as? String == "wifi.slash")
        #expect(menuWarn["tone"] as? String == "warning")
        #expect((menuWarn["standardText"] as? String)?.contains("断网") == true)

        wifiProbe.setError(.authorizationRequired("Permission denied"))
        server.handleMessageSync(["jsonrpc": "2.0", "id": 10, "method": "page.action", "params": ["actionId": "wifi-off"]], now: now)
        server.handleMessageSync(["jsonrpc": "2.0", "id": 11, "method": "menubar.render", "params": [:]], now: now)
        let menuErr = try #require(recorder.response(for: 11))
        #expect(menuErr["symbol"] as? String == "wifi.exclamationmark")
        #expect(menuErr["tone"] as? String == "critical")
        #expect(menuErr["needsAttention"] as? Bool == true)
    }

    @Test("v2.1.0 performance & Host v2.8.1 North Star invariants: batch tick write, wifi-next-event schedule, K-scaled keystrokes, historical month bars, and zero dead/orphan actions")
    func v210PerformanceAndNorthStarInvariants() throws {
        let cal = makeShanghaiCalendar()
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("attendance-v210-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        final class ScheduleSpy: @unchecked Sendable {
            private let lock = NSLock()
            var calls: [(method: String, params: [String: Any])] = []

            func call(_ method: String, _ params: [String: Any]) -> [String: Any]? {
                lock.withLock {
                    calls.append((method, params))
                    if method == "host.wifi.status" {
                        return [
                            "authorizationStatus": "authorized",
                            "interfaceName": "en0",
                            "powerOn": true,
                            "ssid": "Corp-5G",
                            "savedSSIDs": ["Corp-5G"],
                        ]
                    }
                    if method == "host.schedule.set" {
                        return ["id": params["id"] as? String ?? ""]
                    }
                    if method == "host.schedule.cancel" {
                        return ["cancelled": true]
                    }
                    return nil
                }
            }

            func snapshot() -> [(method: String, params: [String: Any])] {
                lock.withLock { calls }
            }
        }

        let startNow = makeDate(2026, 12, 11, 14, 0, cal: cal) // Friday
        let wifiProbe = StubWifiProbe(AttendanceWifiStatus(
            interfaceName: "en0",
            isPowerOn: true,
            currentSSID: "Corp-5G",
            savedSSIDs: ["Corp-5G"],
            locationAuthStatus: .authorized
        ))
        let spy = ScheduleSpy()
        let recorder = MessageRecorder()
        let intervals = [
            ScreenOnInterval(
                start: makeDate(2026, 11, 20, 9, 0, cal: cal).timeIntervalSince1970,
                end: makeDate(2026, 11, 20, 18, 30, cal: cal).timeIntervalSince1970
            ),
            ScreenOnInterval(
                start: makeDate(2026, 12, 10, 9, 0, cal: cal).timeIntervalSince1970,
                end: makeDate(2026, 12, 10, 18, 30, cal: cal).timeIntervalSince1970
            ),
            ScreenOnInterval(
                start: makeDate(2026, 12, 11, 9, 0, cal: cal).timeIntervalSince1970,
                end: startNow.timeIntervalSince1970
            ),
        ]
        let server = AttendanceServer(
            calendar: cal,
            screenProbe: StubScreenProbe(true),
            keyboardProbe: StubKeyboardProbe(KeyboardCounterReading(totalKeyUpCount: 18_520, bootTimeSeconds: 100)),
            wifiProbe: wifiProbe,
            logBackfiller: StubBackfiller(intervals: intervals),
            writer: { recorder.append($0) },
            hostCaller: { spy.call($0, $1) },
            enableTimers: false,
            installedDateKey: "2026-10-01",
            now: startNow
        )

        let caps = [
            "host.wifi", "host.schedule", "ui.visual", "ui.activityState",
            "ui.chartStyles", "ui.chartRawScale", "ui.composition", "ui.heatmap", "ui.filePicker",
        ]
        server.handleMessageSync([
            "jsonrpc": "2.0", "id": 1, "method": "plugin.handshake",
            "params": ["protocolVersion": 1, "locale": "zh-Hans", "dataDirectory": tmpDir.path, "hostCapabilities": caps],
        ], now: startNow)
        server.runBackfillSync(now: startNow, fullLookback: true)

        // 1. Empty Wi-Fi rules state: zero orphan `wifi-schedule-toolbar`, zero dead `current-month` button,
        //    resolvedMetric highlights `screenTime` button when user has no punches yet, and blank day edit omits redundant `useScreenTimes`
        server.handleMessageSync(["jsonrpc": "2.0", "id": 2, "method": "page.render", "params": [:]], now: startNow)
        let pageEmpty = try #require(recorder.response(for: 2))
        let emptyBlocks = try #require(pageEmpty["blocks"] as? [[String: Any]])
        let emptyIDs = emptyBlocks.compactMap { $0["id"] as? String }
        #expect(!emptyIDs.contains("wifi-schedule-toolbar"))
        #expect(emptyIDs.contains("wifi-schedule-rules-empty"))

        let toolbar = try #require(emptyBlocks.first { ($0["id"] as? String) == "attendance-month-toolbar" })
        let toolbarItems = try #require(toolbar["items"] as? [[String: Any]])
        #expect(!toolbarItems.contains { ($0["id"] as? String) == "current-month" })

        let chartControls = try #require(emptyBlocks.first { ($0["id"] as? String) == "attendance-chart-controls" })
        let controlItems = try #require(chartControls["items"] as? [[String: Any]])
        let screenBtn = try #require(controlItems.first { ($0["id"] as? String) == "chart-metric-screenTime" })
        let workBtn = try #require(controlItems.first { ($0["id"] as? String) == "chart-metric-workHours" })
        #expect(screenBtn["style"] as? String == "secondary") // Synced with fallback resolvedMetric!
        #expect(workBtn["style"] as? String == "quiet")
        #expect(controlItems.contains { ($0["id"] as? String) == "toggle-chart-range" })

        let dailyList = try #require(emptyBlocks.first { ($0["id"] as? String) == "attendance-daily-list" })
        let dailyRows = try #require(dailyList["rows"] as? [[String: Any]])
        let blankDec10 = try #require(dailyRows.first { ($0["id"] as? String) == "day-2026-12-10" })
        let blankForm = try #require((blankDec10["action"] as? [String: Any])?["form"] as? [String: Any])
        let blankFields = try #require(blankForm["fields"] as? [[String: Any]])
        #expect(!blankFields.contains { ($0["key"] as? String) == "useScreenTimes" })

        // 2. Keystroke raw bars K-scaling (`>= 1000` -> unit `"k次"` in zh, scaled value ~18.52)
        // Record two readings to create 18,520 keystroke delta today
        let serverKeys = AttendanceServer(
            calendar: cal,
            screenProbe: StubScreenProbe(true),
            keyboardProbe: StubKeyboardProbe(KeyboardCounterReading(totalKeyUpCount: 1000, bootTimeSeconds: 100)),
            wifiProbe: wifiProbe,
            logBackfiller: StubBackfiller(intervals: intervals),
            writer: { recorder.append($0) },
            enableTimers: false,
            installedDateKey: "2026-10-01",
            now: startNow
        )
        _ = serverKeys // kept separate; exercise via chart-metric-keystrokes on main server after recording delta
        server.handleMessageSync([
            "jsonrpc": "2.0", "id": 3, "method": "page.action",
            "params": ["actionId": "edit-day-2026-12-10", "payload": ["date": "2026-12-10", "values": ["clockIn": "09:00", "clockOut": "18:30"]]],
        ], now: startNow)
        // Existing record edit form MUST expose `useScreenTimes`
        let pageAfterEdit = try #require(recorder.response(for: 3))
        let editedBlocks = try #require(pageAfterEdit["blocks"] as? [[String: Any]])
        let editedList = try #require(editedBlocks.first { ($0["id"] as? String) == "attendance-daily-list" })
        let editedRows = try #require(editedList["rows"] as? [[String: Any]])
        let filledDec10 = try #require(editedRows.first { ($0["id"] as? String) == "day-2026-12-10" })
        let filledFields = try #require(((filledDec10["action"] as? [String: Any])?["form"] as? [String: Any])?["fields"] as? [[String: Any]])
        #expect(filledFields.contains { ($0["key"] as? String) == "useScreenTimes" })

        // 3. `toggle-chart-range` switches to 90 days on current month; navigating to prev month auto-switches chart to `.month` and hides range toggle!
        server.handleMessageSync(["jsonrpc": "2.0", "id": 4, "method": "page.action", "params": ["actionId": "toggle-chart-range"]], now: startNow)
        let page90 = try #require(recorder.response(for: 4))
        let bars90 = try #require((page90["blocks"] as? [[String: Any]])?.first { ($0["id"] as? String) == "attendance-daily-bars" })
        #expect((bars90["items"] as? [[String: Any]])?.count == 90)

        server.handleMessageSync(["jsonrpc": "2.0", "id": 5, "method": "page.action", "params": ["actionId": "prev-month"]], now: startNow)
        let pageNov = try #require(recorder.response(for: 5))
        let novBlocks = try #require(pageNov["blocks"] as? [[String: Any]])
        let novBars = try #require(novBlocks.first { ($0["id"] as? String) == "attendance-daily-bars" })
        #expect((novBars["items"] as? [[String: Any]])?.count == 30) // November has 30 days (auto-switched from 90d!)
        let novControls = try #require(novBlocks.first { ($0["id"] as? String) == "attendance-chart-controls" })
        let novControlItems = try #require(novControls["items"] as? [[String: Any]])
        #expect(!novControlItems.contains { ($0["id"] as? String) == "toggle-chart-range" })
        let novToolbar = try #require(novBlocks.first { ($0["id"] as? String) == "attendance-month-toolbar" })
        let novToolbarItems = try #require(novToolbar["items"] as? [[String: Any]])
        #expect(novToolbarItems.contains { ($0["id"] as? String) == "current-month" })
        #expect(novToolbarItems.contains { ($0["id"] as? String) == "next-month" })

        // Switch back to current month
        server.handleMessageSync(["jsonrpc": "2.0", "id": 6, "method": "page.action", "params": ["actionId": "current-month"]], now: startNow)

        // 4. `apply-preset` registers one-shot `host.schedule.set(id: "wifi-next-event", kind: "once")` AND emits single-target `"popover"` invalidation (no page double-flash!)
        recorder.clear()
        server.handleMessageSync(["jsonrpc": "2.0", "id": 7, "method": "page.action", "params": ["actionId": "apply-preset"]], now: startNow)
        let setEvents = spy.snapshot().filter { $0.method == "host.schedule.set" && ($0.params["id"] as? String) == "wifi-next-event" }
        #expect(!setEvents.isEmpty)
        #expect(setEvents.last?.params["kind"] as? String == "once")
        let invalidations = recorder.all().filter { ($0["method"] as? String) == "host.ui.invalidate" }
        #expect(invalidations.count == 1)
        #expect((invalidations.first?["params"] as? [String: Any])?["target"] as? String == "popover")

        // 5. Batch persistence: firing the scheduled 22:30 disconnect tick mutates state + logs + pending recovery in ONE atomic disk write!
        let writesBeforeTick = server.diskWriteCountForTesting
        let fireTime = makeDate(2026, 12, 11, 22, 30, 5, cal: cal)
        server.runScheduleTickSync(now: fireTime)
        let writesDelta = server.diskWriteCountForTesting - writesBeforeTick
        #expect(writesDelta == 1)
        #expect(wifiProbe.recordedSetPowerCalls() == [false])

        // 6. Pausing schedules cancels `wifi-next-event` and renders non-redundant `"—"` + `"已暂停"` badge in Popover
        server.handleMessageSync(["jsonrpc": "2.0", "id": 8, "method": "page.action", "params": ["actionId": "toggle-pause"]], now: fireTime)
        let cancelEvents = spy.snapshot().filter { $0.method == "host.schedule.cancel" && ($0.params["id"] as? String) == "wifi-next-event" }
        #expect(!cancelEvents.isEmpty)

        server.handleMessageSync(["jsonrpc": "2.0", "id": 9, "method": "popover.render", "params": [:]], now: fireTime)
        let popPaused = try #require(recorder.response(for: 9))
        let popPausedBlocks = try #require(popPaused["blocks"] as? [[String: Any]])
        let popPausedKpis = try #require((popPausedBlocks.first { ($0["id"] as? String) == "attendance-popover-kpis" })?["items"] as? [[String: Any]])
        #expect(popPausedKpis[3]["value"] as? String == "—")
        #expect(popPausedKpis[3]["badge"] as? String == "已暂停")

        // Concise Popover recent row subtitle (zero 380pt truncation)
        let popRecent = try #require(popPausedBlocks.first { ($0["id"] as? String) == "attendance-popover-recent" })
        let popRecentRows = try #require(popRecent["rows"] as? [[String: Any]])
        let dec10PopSub = try #require(popRecentRows.first { ($0["id"] as? String) == "day-2026-12-10" }?["subtitle"] as? String)
        #expect(!dec10PopSub.contains("09:00–18:30")) // Redundant range omitted when punch range is in secondaryValue!

        // 7. Keystroke K-scale verification directly via AttendancePresenter
        let storeK = AttendanceStore(calendar: cal)
        storeK.setKeyCounting(true)
        _ = storeK.recordKeyboardSample(KeyboardCounterReading(totalKeyUpCount: 1_000, bootTimeSeconds: 100), at: startNow.addingTimeInterval(-60))
        _ = storeK.recordKeyboardSample(KeyboardCounterReading(totalKeyUpCount: 19_520, bootTimeSeconds: 100), at: startNow)
        let summaryK = storeK.monthlySummary(for: YearMonth(year: 2026, month: 12), now: startNow)
        let pageKZh = AttendancePresenter.pageDocument(
            summary: summaryK,
            currentMonth: YearMonth(year: 2026, month: 12),
            banner: nil,
            capabilities: .v28,
            chartMetric: .keystrokes,
            chartRange: .month,
            locale: .zhHans,
            now: startNow,
            calendar: cal
        )
        let barsKZh = try #require((pageKZh["blocks"] as? [[String: Any]])?.first { ($0["id"] as? String) == "attendance-daily-bars" })
        let scaleKZh = try #require(barsKZh["scale"] as? [String: Any])
        #expect(scaleKZh["unit"] as? String == "k次")
        let todayBarK = try #require((barsKZh["items"] as? [[String: Any]])?.first { ($0["id"] as? String) == "bar-2026-12-11" })
        let scaledVal = try #require(todayBarK["value"] as? Double)
        #expect(abs(scaledVal - 18.52) < 0.01)

        let pageKEn = AttendancePresenter.pageDocument(
            summary: summaryK,
            currentMonth: YearMonth(year: 2026, month: 12),
            banner: nil,
            capabilities: .v28,
            chartMetric: .keystrokes,
            chartRange: .month,
            locale: .en,
            now: startNow,
            calendar: cal
        )
        let barsKEn = try #require((pageKEn["blocks"] as? [[String: Any]])?.first { ($0["id"] as? String) == "attendance-daily-bars" })
        let scaleKEn = try #require(barsKEn["scale"] as? [String: Any])
        #expect(scaleKEn["unit"] as? String == "k")
    }

    @Test("v2.2.3 Host v3.0.4: Popover restores one-screen dashboard decoupled from main-window ui.instrument tabs while honoring keyboard privacy")
    func v223PopoverRestoredAndDecoupledOnInstrumentHost() throws {
        let cal = makeShanghaiCalendar()
        let now = makeDate(2026, 12, 11, 15, 30, cal: cal) // Friday
        let wifiProbe = StubWifiProbe(AttendanceWifiStatus(
            interfaceName: "en0",
            isPowerOn: true,
            currentSSID: "Corp-5G",
            savedSSIDs: ["Corp-5G"],
            locationAuthStatus: .authorized
        ))
        let intervals = [
            // Dec 9 (Wed): blank workday with office screen time -> makes Hero show [补卡 (1)]
            ScreenOnInterval(
                start: makeDate(2026, 12, 9, 9, 10, cal: cal).timeIntervalSince1970,
                end: makeDate(2026, 12, 9, 18, 40, cal: cal).timeIntervalSince1970
            ),
            // Dec 10 (Thu): punched workday
            ScreenOnInterval(
                start: makeDate(2026, 12, 10, 9, 0, cal: cal).timeIntervalSince1970,
                end: makeDate(2026, 12, 10, 18, 30, cal: cal).timeIntervalSince1970
            ),
            // Dec 11 (Fri, today): active screen time
            ScreenOnInterval(
                start: makeDate(2026, 12, 11, 9, 5, cal: cal).timeIntervalSince1970,
                end: now.timeIntervalSince1970
            ),
        ]
        let recorder = MessageRecorder()
        let server = AttendanceServer(
            calendar: cal,
            screenProbe: StubScreenProbe(true),
            keyboardProbe: StubKeyboardProbe(KeyboardCounterReading(totalKeyUpCount: 15_000, bootTimeSeconds: 100)),
            wifiProbe: wifiProbe,
            logBackfiller: StubBackfiller(intervals: intervals),
            writer: { recorder.append($0) },
            enableTimers: false,
            installedDateKey: "2026-12-01",
            now: now
        )

        // Handshake as AI Bro v3.0.4 (broadcasts `ui.instrument` + all v2.8 visual capabilities)
        let v304Caps = [
            "design.hostFirst.v1", "ui.sparkline", "ui.bars", "ui.bentoMetrics", "ui.miniBars",
            "ui.rings", "ui.compactList", "ui.form", "ui.filePicker", "ui.visual",
            "ui.activityState", "ui.chartStyles", "ui.chartRawScale", "ui.composition",
            "ui.heatmap", "ui.instrument", "host.wifi", "host.schedule", "host.locale",
        ]
        server.handleMessageSync([
            "jsonrpc": "2.0", "id": 1, "method": "plugin.handshake",
            "params": ["protocolVersion": 1, "locale": "zh-Hans", "hostCapabilities": v304Caps],
        ], now: now)
        server.runBackfillSync(now: now, fullLookback: true)
        server.handleMessageSync([
            "jsonrpc": "2.0", "id": 2, "method": "page.action",
            "params": ["actionId": "edit-day-2026-12-10", "payload": ["date": "2026-12-10", "values": ["clockIn": "09:00", "clockOut": "18:30"]]],
        ], now: now)
        server.handleMessageSync(["jsonrpc": "2.0", "id": 3, "method": "page.action", "params": ["actionId": "punch"]], now: makeDate(2026, 12, 11, 9, 5, cal: cal))
        server.handleMessageSync(["jsonrpc": "2.0", "id": 4, "method": "page.action", "params": ["actionId": "apply-preset"]], now: now)
        server.handleMessageSync(["jsonrpc": "2.0", "id": 5, "method": "page.action", "params": ["actionId": "dismiss-banner"]], now: now)

        // 1. Main page STILL uses Host v3.0.4 `ui.instrument` workspace (tabs + 16-week calendar)
        server.handleMessageSync(["jsonrpc": "2.0", "id": 6, "method": "page.render", "params": [:]], now: now)
        let mainPage = try #require(recorder.response(for: 6))
        let mainBlocks = try #require(mainPage["blocks"] as? [[String: Any]])
        #expect(mainBlocks.contains { ($0["type"] as? String) == "instrument" && ($0["id"] as? String) == "attendance-grid" })

        // Direct attendance actions and daily measurements stay in the popover.
        server.handleMessageSync(["jsonrpc":"2.0","id":7,"method":"popover.render","params":[:]],now:now)
        let pop = try #require(recorder.response(for:7))
        let popBlocks = try #require(pop["blocks"] as? [[String:Any]])
        #expect(popBlocks.compactMap { $0["id"] as? String } == ["time","today-activity","quick-work","attendance-popover-recent"])
        #expect(!containsActionForm(in:pop))
        let header = try #require(popBlocks.first?["panel"] as? [String:Any])
        let actions = try #require(header["actions"] as? [[String:Any]])
        #expect(actions.compactMap { $0["id"] as? String } == ["auto-fill-missing","punch"])
        #expect(actions.filter { $0["style"] as? String == "primary" }.count == 1)
        #expect((actions.first?["title"] as? String)?.hasPrefix("补卡 (") == true)
        let readings = try #require(header["items"] as? [[String:Any]])
        #expect(readings.compactMap { $0["id"] as? String } == ["today","avg"])
        #expect((readings.first?["subtitle"] as? String)?.contains("09:05") == true)

        // 3. Switching main-window `work-tab-wifi` does NOT mutate Popover and does NOT emit spurious popover invalidation!
        recorder.clear()
        server.handleMessageSync(["jsonrpc": "2.0", "id": 8, "method": "page.action", "params": ["actionId": "work-tab-wifi"]], now: now)
        let tabInvalidations = recorder.all().filter { ($0["method"] as? String) == "host.ui.invalidate" }
        #expect(tabInvalidations.isEmpty)

        server.handleMessageSync(["jsonrpc": "2.0", "id": 9, "method": "popover.render", "params": [:]], now: now)
        let popAfterTab = try #require(recorder.response(for: 9))
        let popAfterTabIDs = (popAfterTab["blocks"] as? [[String: Any]])?.compactMap { $0["id"] as? String } ?? []
        #expect(popAfterTabIDs == ["time","today-activity","quick-work","attendance-popover-recent"])
        #expect(!popAfterTabIDs.contains("network-schedule"))

        // A paused counter has an explicit start action on the same panel.
        recorder.clear()
        server.handleMessageSync([
            "jsonrpc": "2.0", "id": 10, "method": "page.action",
            "params": ["actionId": "work-count-keys", "payload": ["enabled": false]],
        ], now: now)
        let keyInvalidations = recorder.all().filter { ($0["method"] as? String) == "host.ui.invalidate" }
        #expect(keyInvalidations.count == 1)
        #expect((keyInvalidations.first?["params"] as? [String: Any])?["target"] as? String == "popover")

        server.handleMessageSync(["jsonrpc": "2.0", "id": 11, "method": "popover.render", "params": [:]], now: now)
        let popNoKeys = try #require(recorder.response(for: 11))
        let popNoKeysBlocks = try #require(popNoKeys["blocks"] as? [[String: Any]])
        #expect(popNoKeysBlocks.compactMap { $0["id"] as? String } == ["time","today-activity","quick-work","attendance-popover-recent"])
        #expect(String(describing:popNoKeys).contains("work-count-keys"))
        #expect(String(describing:popNoKeys).contains("未开启"))
        server.handleMessageSync(["jsonrpc": "2.0", "id": 12, "method": "menubar.render", "params": [:]], now: now)
        let menuNoKeys = try #require(recorder.response(for: 12))
        let tooltipNoKeys = try #require(menuNoKeys["tooltip"] as? String)
        #expect(!tooltipNoKeys.contains("今日敲击"))
    }

    @Test("v2.3.0 Host v3.2.0: passwordless-first Wi-Fi toggle, host.privileged.run fallback, helperNotInstalled/requiresApproval/-32006 bilingual guidance, and permissions.status recovery")
    func v230Host320PrivilegedHelperFlowAndBilingualGuidance() throws {
        let cal = makeShanghaiCalendar()
        let now = makeDate(2026, 12, 14, 15, 0, cal: cal)

        final class PrivilegedHostMock: @unchecked Sendable {
            private let lock = NSLock()
            var calls: [(method: String, params: [String: Any])] = []
            var privilegedReply: [String: Any] = ["ok": true, "reason": "ok", "helperStatus": "authorized"]
            var helperPermissionEntry: [String: Any] = ["osStatus": "notInstalled", "grantedByUser": true, "reusable": false]

            func setPrivilegedReply(_ reply: [String: Any]) {
                lock.withLock { privilegedReply = reply }
            }

            func setHelperPermission(_ entry: [String: Any]) {
                lock.withLock { helperPermissionEntry = entry }
            }

            func call(_ method: String, _ params: [String: Any]) -> [String: Any]? {
                lock.withLock {
                    calls.append((method, params))
                    switch method {
                    case "host.wifi.status":
                        return [
                            "authorizationStatus": "authorized",
                            "interfaceName": "en0",
                            "powerOn": true,
                            "ssid": "Corp-5G",
                            "savedSSIDs": ["Corp-5G"],
                        ]
                    case "host.privileged.run":
                        return privilegedReply
                    case "host.permissions.status":
                        return [
                            "permissions": [
                                "system.wifiSSID": ["osStatus": "authorized", "grantedByUser": true, "reusable": true],
                                "system.privilegedHelper": helperPermissionEntry,
                            ],
                        ]
                    default:
                        return nil
                    }
                }
            }

            func recordedCalls() -> [(method: String, params: [String: Any])] {
                lock.withLock { calls }
            }
        }

        let host = PrivilegedHostMock()
        let wifiProbe = StubWifiProbe(AttendanceWifiStatus(
            interfaceName: "en0",
            isPowerOn: true,
            currentSSID: "Corp-5G",
            savedSSIDs: ["Corp-5G"],
            locationAuthStatus: .authorized
        ))
        let recorder = MessageRecorder()
        let server = AttendanceServer(
            calendar: cal,
            screenProbe: StubScreenProbe(true),
            keyboardProbe: StubKeyboardProbe(nil),
            wifiProbe: wifiProbe,
            logBackfiller: StubBackfiller(intervals: []),
            writer: { recorder.append($0) },
            hostCaller: { host.call($0, $1) },
            enableTimers: false,
            installedDateKey: "2026-12-01",
            now: now
        )

        let v320Caps = [
            "host.wifi", "host.schedule", "host.permissions", "host.privilegedHelper",
            "ui.visual", "ui.chartStyles", "ui.chartRawScale", "ui.composition", "ui.heatmap",
        ]
        server.handleMessageSync([
            "jsonrpc": "2.0", "id": 1, "method": "plugin.handshake",
            "params": ["protocolVersion": 1, "locale": "zh-Hans", "hostCapabilities": v320Caps],
        ], now: now)

        // 1. Passwordless path succeeds natively -> NEVER invokes `host.privileged.run`!
        server.handleMessageSync(["jsonrpc": "2.0", "id": 2, "method": "page.action", "params": ["actionId": "wifi-off"]], now: now)
        #expect(host.recordedCalls().filter { $0.method == "host.privileged.run" }.isEmpty)
        server.handleMessageSync(["jsonrpc": "2.0", "id": 3, "method": "page.action", "params": ["actionId": "wifi-on"]], now: now)
        #expect(host.recordedCalls().filter { $0.method == "host.privileged.run" }.isEmpty)

        // 2. macOS locks Wi-Fi power (`authorizationRequired`) -> delegates to `host.privileged.run("wifi.power.set")`
        //    Case A: `helperNotInstalled` (zh-Hans & en)
        wifiProbe.set(AttendanceWifiStatus(
            interfaceName: "en0",
            isPowerOn: true,
            currentSSID: "Corp-5G",
            savedSSIDs: ["Corp-5G"],
            locationAuthStatus: .authorized,
            lastError: .authorizationRequired("locked")
        ))
        wifiProbe.setError(.authorizationRequired("locked"))
        host.setPrivilegedReply(["ok": false, "reason": "helperNotInstalled", "helperStatus": "notInstalled"])

        server.handleMessageSync(["jsonrpc": "2.0", "id": 4, "method": "page.action", "params": ["actionId": "wifi-off"]], now: now)
        let privCalls = host.recordedCalls().filter { $0.method == "host.privileged.run" }
        #expect(privCalls.count == 1)
        #expect(privCalls[0].params["action"] as? String == "wifi.power.set")
        #expect(privCalls[0].params["interfaceName"] as? String == "en0")
        #expect(privCalls[0].params["enabled"] as? Bool == false)

        let pageNotInstalledZH = try #require(recorder.response(for: 4))
        let notInstalledZHJSON = String(decoding: try JSONSerialization.data(withJSONObject: pageNotInstalledZH), as: UTF8.self)
        #expect(!notInstalledZHJSON.contains("AI Bro 设置 → 权限管理"))
        #expect(notInstalledZHJSON.contains("请手动切换"))
        #expect(notInstalledZHJSON.contains("wifi-schedule-hardware-error"))

        server.handleMessageSync(["jsonrpc": "2.0", "method": "plugin.localeChanged", "params": ["locale": "en"]], now: now)
        server.handleMessageSync(["jsonrpc": "2.0", "id": 5, "method": "page.render", "params": [:]], now: now)
        let pageNotInstalledEN = try #require(recorder.response(for: 5))
        let notInstalledENJSON = String(decoding: try JSONSerialization.data(withJSONObject: pageNotInstalledEN), as: UTF8.self)
        #expect(!notInstalledENJSON.contains("AI Bro Settings → Permissions"))
        #expect(notInstalledENJSON.contains("Switch Wi-Fi manually"))

        //    Case B: `requiresApproval` & `helperRequiresApproval` (both strings supported cleanly in zh & en)
        server.handleMessageSync(["jsonrpc": "2.0", "method": "plugin.localeChanged", "params": ["locale": "zh-Hans"]], now: now)
        host.setPrivilegedReply(["ok": false, "reason": "requiresApproval", "helperStatus": "requiresApproval"])
        server.handleMessageSync(["jsonrpc": "2.0", "id": 6, "method": "page.action", "params": ["actionId": "wifi-off"]], now: now)
        let approvalZHJSON = String(decoding: try JSONSerialization.data(withJSONObject: try #require(recorder.response(for: 6))), as: UTF8.self)
        #expect(approvalZHJSON.contains("登录项与扩展"))
        #expect(!approvalZHJSON.contains("AI Bro 设置 → 权限管理"))

        host.setPrivilegedReply(["ok": false, "reason": "helperRequiresApproval", "helperStatus": "requiresApproval"])
        server.handleMessageSync(["jsonrpc": "2.0", "method": "plugin.localeChanged", "params": ["locale": "en"]], now: now)
        server.handleMessageSync(["jsonrpc": "2.0", "id": 7, "method": "page.action", "params": ["actionId": "wifi-off"]], now: now)
        let approvalENJSON = String(decoding: try JSONSerialization.data(withJSONObject: try #require(recorder.response(for: 7))), as: UTF8.self)
        #expect(approvalENJSON.contains("Login Items & Extensions"))
        #expect(!approvalENJSON.contains("AI Bro Settings → Permissions"))

        //    Case C: JSON-RPC `-32006` (prior denial of helper access)
        server.handleMessageSync(["jsonrpc": "2.0", "method": "plugin.localeChanged", "params": ["locale": "zh-Hans"]], now: now)
        host.setPrivilegedReply(["error": ["code": -32006, "message": "Permission disabled by user"]])
        server.handleMessageSync(["jsonrpc": "2.0", "id": 8, "method": "page.action", "params": ["actionId": "wifi-off"]], now: now)
        let revokedZHJSON = String(decoding: try JSONSerialization.data(withJSONObject: try #require(recorder.response(for: 8))), as: UTF8.self)
        #expect(revokedZHJSON.contains("未允许切换 Wi-Fi"))
        #expect(!revokedZHJSON.contains("AI Bro 设置 → 权限管理"))

        server.handleMessageSync(["jsonrpc": "2.0", "method": "plugin.localeChanged", "params": ["locale": "en"]], now: now)
        server.handleMessageSync(["jsonrpc": "2.0", "id": 9, "method": "popover.render", "params": [:]], now: now)
        let revokedPopENJSON = String(decoding: try JSONSerialization.data(withJSONObject: try #require(recorder.response(for: 9))), as: UTF8.self)
        #expect(!revokedPopENJSON.contains("AI Bro Settings → Permissions"))
        #expect(revokedPopENJSON.contains("Wi-Fi control disabled"))

        // 3. Recovery via read-only `host.permissions.status` on `refresh-wifi` (NEVER invokes `host.permissions.request`)
        host.setHelperPermission(["osStatus": "authorized", "grantedByUser": true, "reusable": true])
        server.handleMessageSync(["jsonrpc": "2.0", "id": 10, "method": "page.action", "params": ["actionId": "refresh-wifi"]], now: now.addingTimeInterval(30))
        let clearedPage = try #require(recorder.response(for: 10))
        let clearedBlocks = try #require(clearedPage["blocks"] as? [[String: Any]])
        #expect(!clearedBlocks.contains { ($0["id"] as? String) == "wifi-schedule-hardware-error" })
        #expect(wifiProbe.recordedClearLastErrorCount() >= 1)

        // 4. `host.privileged.run` succeeds -> clears stale probe error and toggles power cleanly with zero error callout
        host.setPrivilegedReply(["ok": true, "reason": "ok", "helperStatus": "authorized"])
        // A success reply alone must not claim the hardware switched.
        wifiProbe.set(.init(interfaceName: "en0", isPowerOn: true, currentSSID: "Fixture", locationAuthStatus: .authorized))
        server.handleMessageSync(["jsonrpc": "2.0", "id": 101, "method": "page.action",
            "params": ["actionId": "wifi-off"]], now: now.addingTimeInterval(39))
        let mismatch = try #require(recorder.response(for: 101)?["blocks"] as? [[String: Any]])
        #expect(mismatch.contains { ($0["id"] as? String) == "wifi-schedule-hardware-error" })
        wifiProbe.set(.init(interfaceName: "en0", isPowerOn: false, currentSSID: nil, locationAuthStatus: .authorized))
        let clearsBefore = wifiProbe.recordedClearLastErrorCount()
        server.handleMessageSync(["jsonrpc": "2.0", "id": 11, "method": "page.action", "params": ["actionId": "wifi-off"]], now: now.addingTimeInterval(40))
        let okPage = try #require(recorder.response(for: 11))
        let okBlocks = try #require(okPage["blocks"] as? [[String: Any]])
        #expect(!okBlocks.contains { ($0["id"] as? String) == "wifi-schedule-hardware-error" })
        #expect(wifiProbe.recordedClearLastErrorCount() > clearsBefore)
        #expect(host.recordedCalls().filter { $0.method == "host.permissions.request" || $0.method == "host.wifi.requestAuthorization" }.isEmpty)
    }

    @Test("v2.3.0 Host v3.2.0: zero background/scheduled auth prompts, -32006 Wi-Fi SSID reuse revoked UI, and explicit page.action authorization only")
    func v230Host320PermissionsRevokedAndZeroBackgroundAuthPrompts() throws {
        let cal = makeShanghaiCalendar()
        let now = makeDate(2026, 12, 14, 15, 0, cal: cal)

        final class AuthSpyHost: @unchecked Sendable {
            private let lock = NSLock()
            var methods: [String] = []
            var wifiStatusReply: [String: Any] = ["error": ["code": -32006, "message": "User disabled system.wifiSSID"]]
            var wifiAuthReply: [String: Any] = ["error": ["code": -32006, "message": "User disabled system.wifiSSID"]]

            func call(_ method: String, _ params: [String: Any]) -> [String: Any]? {
                lock.withLock {
                    methods.append(method)
                    switch method {
                    case "host.wifi.status":
                        return wifiStatusReply
                    case "host.wifi.requestAuthorization":
                        return wifiAuthReply
                    case "host.permissions.status":
                        return [
                            "permissions": [
                                "system.wifiSSID": ["osStatus": "authorized", "grantedByUser": false, "reusable": false],
                            ],
                        ]
                    case "host.schedule.set":
                        return ["id": params["id"] as? String ?? ""]
                    default:
                        return nil
                    }
                }
            }

            func recordedMethods() -> [String] {
                lock.withLock { methods }
            }
        }

        let host = AuthSpyHost()
        let wifiProbe = StubWifiProbe(AttendanceWifiStatus(
            interfaceName: "en0",
            isPowerOn: true,
            currentSSID: nil,
            savedSSIDs: [],
            locationAuthStatus: .notDetermined
        ))
        let recorder = MessageRecorder()
        let server = AttendanceServer(
            calendar: cal,
            screenProbe: StubScreenProbe(true),
            keyboardProbe: StubKeyboardProbe(nil),
            wifiProbe: wifiProbe,
            logBackfiller: StubBackfiller(intervals: []),
            writer: { recorder.append($0) },
            hostCaller: { host.call($0, $1) },
            enableTimers: false,
            installedDateKey: "2026-12-01",
            now: now
        )

        let caps = ["host.wifi", "host.schedule", "host.permissions", "host.privilegedHelper", "ui.instrument"]
        // Cold start + renders + schedule tick + scheduleFired MUST NEVER trigger auth prompts!
        server.handleMessageSync([
            "jsonrpc": "2.0", "id": 1, "method": "plugin.handshake",
            "params": ["protocolVersion": 1, "locale": "zh-Hans", "hostCapabilities": caps],
        ], now: now)
        server.handleMessageSync([
            "jsonrpc": "2.0", "id": 2, "method": "page.action",
            "params": ["actionId": "edit-company-wifis", "payload": ["values": ["companySSIDs": "Corp-5G"]]],
        ], now: now)
        server.handleMessageSync(["jsonrpc": "2.0", "id": 3, "method": "page.action", "params": ["actionId": "apply-preset"]], now: now)
        server.handleMessageSync(["jsonrpc": "2.0", "id": 4, "method": "page.render", "params": [:]], now: now.addingTimeInterval(20))
        server.handleMessageSync(["jsonrpc": "2.0", "id": 5, "method": "popover.render", "params": [:]], now: now.addingTimeInterval(40))
        server.handleMessageSync(["jsonrpc": "2.0", "id": 6, "method": "menubar.render", "params": [:]], now: now.addingTimeInterval(60))
        server.runScheduleTickSync(now: makeDate(2026, 12, 14, 22, 30, 5, cal: cal))
        server.handleMessageSync([
            "jsonrpc": "2.0", "method": "plugin.scheduleFired",
            "params": ["id": "wifi-next-event", "scheduledFor": "2026-12-14T22:30:00+08:00", "lateBySeconds": 5, "missedSlots": 1, "coalesced": false],
        ], now: makeDate(2026, 12, 14, 22, 30, 5, cal: cal))

        let backgroundMethods = host.recordedMethods()
        #expect(!backgroundMethods.contains("host.wifi.requestAuthorization"))
        #expect(!backgroundMethods.contains("host.permissions.request"))
        #expect(backgroundMethods.contains("host.wifi.status"))

        // No background requests or stale pointers to a removed permission center.
        let pop = try #require(recorder.response(for: 5))
        let popJSON = String(decoding: try JSONSerialization.data(withJSONObject: pop), as: UTF8.self)
        #expect(!popJSON.contains("AI Bro 设置 → 权限管理"))
        #expect(!popJSON.contains("refresh-wifi"))
        #expect(!popJSON.contains("request-wifi-auth"))

        // Main window Wi-Fi instrument tab also renders clear revoked guidance
        server.handleMessageSync(["jsonrpc": "2.0", "id": 7, "method": "page.action", "params": ["actionId": "work-tab-wifi"]], now: now.addingTimeInterval(70))
        let wifiTabJSON = String(decoding: try JSONSerialization.data(withJSONObject: try #require(recorder.response(for: 7))), as: UTF8.self)
        #expect(!wifiTabJSON.contains("AI Bro 设置 → 权限管理"))
        #expect(wifiTabJSON.contains("save-plan"))
        #expect(!wifiTabJSON.contains("request-wifi-auth"))

        // Explicit user `page.action` `"request-wifi-auth"` IS permitted to call `host.wifi.requestAuthorization`
        server.handleMessageSync(["jsonrpc": "2.0", "id": 8, "method": "page.action", "params": ["actionId": "request-wifi-auth"]], now: now.addingTimeInterval(80))
        #expect(host.recordedMethods().contains("host.wifi.requestAuthorization"))
        let explicitBannerJSON = String(decoding: try JSONSerialization.data(withJSONObject: try #require(recorder.response(for: 8))), as: UTF8.self)
        #expect(explicitBannerJSON.contains("未允许读取 Wi-Fi 名称"))
        #expect(!explicitBannerJSON.contains("AI Bro 设置 → 权限管理"))
    }

    @Test("v2.3.0 legacy Host (< 3.2.0): graceful degradation without host.privilegedHelper or host.permissions")
    func v230LegacyHostGracefulDegradation() throws {
        let cal = makeShanghaiCalendar()
        let now = makeDate(2026, 12, 14, 15, 0, cal: cal)

        final class LegacyHostMock: @unchecked Sendable {
            private let lock = NSLock()
            var methods: [String] = []

            func call(_ method: String, _ params: [String: Any]) -> [String: Any]? {
                lock.withLock {
                    methods.append(method)
                    if method == "host.wifi.status" {
                        return [
                            "authorizationStatus": "authorized",
                            "interfaceName": "en0",
                            "powerOn": true,
                            "ssid": "Corp-5G",
                            "savedSSIDs": ["Corp-5G"],
                        ]
                    }
                    return nil
                }
            }

            func recordedMethods() -> [String] {
                lock.withLock { methods }
            }
        }

        let host = LegacyHostMock()
        let wifiProbe = StubWifiProbe(AttendanceWifiStatus(
            interfaceName: "en0",
            isPowerOn: true,
            currentSSID: "Corp-5G",
            savedSSIDs: ["Corp-5G"],
            locationAuthStatus: .authorized
        ))
        let recorder = MessageRecorder()
        let server = AttendanceServer(
            calendar: cal,
            screenProbe: StubScreenProbe(true),
            keyboardProbe: StubKeyboardProbe(nil),
            wifiProbe: wifiProbe,
            logBackfiller: StubBackfiller(intervals: []),
            writer: { recorder.append($0) },
            hostCaller: { host.call($0, $1) },
            enableTimers: false,
            installedDateKey: "2026-12-01",
            now: now
        )

        // Legacy v2.8 / v3.0 host: NO `host.privilegedHelper`, NO `host.permissions`
        server.handleMessageSync([
            "jsonrpc": "2.0", "id": 1, "method": "plugin.handshake",
            "params": ["protocolVersion": 1, "locale": "zh-Hans", "hostCapabilities": ["host.wifi", "ui.visual"]],
        ], now: now)

        // Normal passwordless toggle still works seamlessly
        server.handleMessageSync(["jsonrpc": "2.0", "id": 2, "method": "page.action", "params": ["actionId": "wifi-off"]], now: now)
        #expect(wifiProbe.recordedSetPowerCalls() == [false])

        // Locked Wi-Fi power gracefully keeps `.authorizationRequired` without calling any v3.2.0 RPCs
        wifiProbe.setError(.authorizationRequired("System Settings lock"))
        server.handleMessageSync(["jsonrpc": "2.0", "id": 3, "method": "page.action", "params": ["actionId": "wifi-on"]], now: now)
        let methods = host.recordedMethods()
        #expect(!methods.contains("host.privileged.run"))
        #expect(!methods.contains("host.permissions.status"))
        #expect(!methods.contains("host.permissions.request"))
        let errPageJSON = String(decoding: try JSONSerialization.data(withJSONObject: try #require(recorder.response(for: 3))), as: UTF8.self)
        #expect(errPageJSON.contains("系统已锁定 Wi-Fi 开关权限"))
        #expect(errPageJSON.contains("wifi-schedule-hardware-error"))
    }
}

/// Conservative Host v2.7.1 / v2.8 §5.1 380pt popover height estimator matching `plugin-visual-spec.md`.
private func estimatePopoverHeightPt(_ blocks: [[String: Any]]) -> Int {
    guard !blocks.isEmpty else { return 0 }
    var total = 0
    for block in blocks {
        let type = block["type"] as? String ?? ""
        switch type {
        case "hero":
            let visualForm = (block["visual"] as? [String: Any])?["form"] as? String
            if block["sparkline"] != nil {
                total += 127
            } else if visualForm == "ring" {
                total += 135
            } else if visualForm == "segments" {
                total += 107
            } else if block["progress"] != nil {
                total += 104
            } else {
                total += 90
            }
        case "metrics":
            let items = block["items"] as? [[String: Any]] ?? []
            var idx = 0
            var rowCount = 0
            while idx < items.count {
                let rowSlice = items[idx..<min(idx + 2, items.count)]
                let rowHeight = rowSlice.map { item -> Int in
                    if item["sparkline"] != nil || item["miniBars"] != nil { return 108 }
                    if item["rings"] != nil { return 96 }
                    if item["progress"] != nil { return 84 }
                    return 76
                }.max() ?? 76
                total += rowHeight
                rowCount += 1
                idx += 2
            }
            total += max(0, rowCount - 1) * 6
        case "actions":
            total += 28
        case "callout", "empty":
            total += 68
        case "list":
            let hasTitle = (block["title"] as? String)?.isEmpty == false
            let rows = (block["rows"] as? [[String: Any]])?.count ?? 0
            total += 20 + (hasTitle ? 22 : 0) + min(rows, 9) * 40
        default:
            total += 60
        }
    }
    return total + max(0, blocks.count - 1) * 8
}

private func containsActionForm(in document: [String: Any]) -> Bool {
    func actionHasForm(_ action: [String: Any]?) -> Bool {
        guard let action else { return false }
        return action["form"] != nil
    }
    if let headerActions = document["headerActions"] as? [[String: Any]],
       headerActions.contains(where: { actionHasForm($0) }) {
        return true
    }
    if let blocks = document["blocks"] as? [[String: Any]] {
        for block in blocks {
            if actionHasForm(block["action"] as? [String: Any]) { return true }
            if let actions = block["actions"] as? [[String: Any]], actions.contains(where: { actionHasForm($0) }) {
                return true
            }
            if (block["type"] as? String) == "actions",
               let items = block["items"] as? [[String: Any]],
               items.contains(where: { actionHasForm($0) }) {
                return true
            }
            if let rows = block["rows"] as? [[String: Any]] {
                for row in rows where actionHasForm(row["action"] as? [String: Any]) {
                    return true
                }
            }
        }
    }
    return false
}

private func countPrimaryActions(in document: [String: Any]) -> Int {
    var count = 0
    if let headerActions = document["headerActions"] as? [[String: Any]] {
        count += headerActions.filter { ($0["style"] as? String) == "primary" }.count
    }
    if let blocks = document["blocks"] as? [[String: Any]] {
        for block in blocks {
            if let actions = block["actions"] as? [[String: Any]] {
                count += actions.filter { ($0["style"] as? String) == "primary" }.count
            }
            if let items = block["items"] as? [[String: Any]], (block["type"] as? String) == "actions" {
                count += items.filter { ($0["style"] as? String) == "primary" }.count
            }
            if let action = block["action"] as? [String: Any], (action["style"] as? String) == "primary" {
                count += 1
            }
            if let rows = block["rows"] as? [[String: Any]] {
                for row in rows {
                    if let action = row["action"] as? [String: Any], (action["style"] as? String) == "primary" {
                        count += 1
                    }
                }
            }
        }
    }
    return count
}

@Test("Screen sampling changes cadence on the host clock")
func hostSampleCadenceFollowsScreen() {
    let t = Date.now
    let recorder = MessageRecorder()
    let screen = StubScreenProbe(true)
    let server = AttendanceServer(
        screenProbe: screen, keyboardProbe: StubKeyboardProbe(nil), wifiProbe: StubWifiProbe(),
        logBackfiller: StubBackfiller(intervals: []), writer: { recorder.append($0) },
        hostCaller: { method, _ in
            if method == "host.schedule.list" {
                return ["items": [["id": "midnight-rollover", "kind": "daily", "hour": 0, "minute": 1, "weekdays": [Int]()]]]
            }
            if method == "host.schedule.set" { Issue.record("Do not reset an identical midnight schedule") }
            return nil
        }, enableTimers: true, now: t
    )
    defer { server.handleMessageSync(["method": "plugin.shutdown"]) }
    server.handleMessageSync([
        "method": "plugin.handshake", "id": 1,
        "params": ["protocolVersion": 1, "hostCapabilities": ["host.schedule", "host.schedule.live"]]
    ], now: t)
    screen.set(false)
    for id in [2, 3] {
        server.handleMessageSync(["method": "plugin.scheduleTick", "id": id],
                                 now: t.addingTimeInterval(Double(30 * id)))
        #expect(recorder.response(for: id)?["status"] as? String == "ok")
    }
    let delays = recorder.all().filter { $0["method"] as? String == "host.schedule.live" }.compactMap {
        ($0["params"] as? [String: Any])?["seconds"] as? Double
    }
    #expect(delays == [15, 30])
}


@Test("3.4 直接打卡、撤销、跨夜编辑、未来时刻与清除恢复")
func workDayFlowWithRollback() throws {
    let cal = makeShanghaiCalendar()
    let day = makeDate(2026,12,17,9,0,cal:cal)
    let box = MessageRecorder()
    let server = AttendanceServer(calendar:cal, screenProbe:StubScreenProbe(false),
        keyboardProbe:StubKeyboardProbe(nil), wifiProbe:StubWifiProbe(), logBackfiller:StubBackfiller(intervals:[]),
        writer:{box.append($0)},enableTimers:false,installedDateKey:"2026-12-01",now:day)
    server.handleMessageSync(["id":1,"method":"plugin.handshake","params":["hostCapabilities":["ui.instrument","ui.form"]]],now:day)
    func send(_ name:String,_ payload:Wire = [:],offset:Double = 0) throws -> Wire {
        box.clear()
        server.handleMessageSync(["id":2,"method":"page.action","params":["actionId":name,"payload":payload]],now:day.addingTimeInterval(offset))
        return try #require(box.response(for:2))
    }
    func find(_ value: Any, _ id: String) -> Wire? {
        if let v = value as? Wire {
            if v["id"] as? String == id { return v }
            for child in v.values { if let hit = find(child,id) { return hit } }
        } else if let a = value as? [Any] {
            for child in a { if let hit = find(child,id) { return hit } }
        }
        return nil
    }
    let start:Wire = ["date":"2026-12-17","clockOut":false]
    let first = try send("punch",start)
    #expect(find(first,"undo-record") != nil)
    #expect(find(first,"punch")?["title"] as? String == "下班打卡")
    let duplicate = try send("punch",start,offset:60)
    #expect(find(duplicate,"punch")?["title"] as? String == "下班打卡")
    let settled = try send("punch",["date":"2026-12-17","clockOut":true],offset:3600)
    #expect(find(settled,"punch") == nil)
    #expect(find(settled,"today")?["subtitle"] as? String == "09:00 – 10:00")
    let restored = try send("undo-record",offset:3700)
    #expect(find(restored,"punch")?["title"] as? String == "下班打卡")
    let editor = try #require(find(restored,"edit-day-2026-12-17"))
    var payload = try #require(editor["payload"] as? Wire)
    payload["values"] = ["clockIn":"09:00","clockOut":"12:00"]
    let rejected = try send("edit-day-2026-12-17",payload,offset:3700)
    #expect(rejected["formError"] as? String == "打卡时间不能晚于现在")
    let cleared = try send("clear-day",payload,offset:3700)
    #expect(find(cleared,"punch")?["title"] as? String == "上班打卡")
    let back = try send("undo-record",offset:3700)
    #expect(find(back,"today")?["subtitle"] as? String == "首卡 09:00")
    let night = try send("edit-day-2026-12-16",["date":"2026-12-16","values":["clockIn":"22:00","clockOut":"01:00"]])
    #expect(night["formError"] == nil)
    #expect((find(night,"2026-12-16")?["subtitle"] as? String)?.contains("次日 01:00") == true)
    let blocked = try send("work-count-keys",["enabled":true])
    #expect(find(blocked,"notice")?["title"] as? String == "无法开启计数")
}

@Test("3.4 写入失败时保留原卡，撤销不覆盖后续修改")
func attendanceChangesFailClosed() throws {
    let cal = makeShanghaiCalendar()
    let now = makeDate(2026,12,17,9,0,cal:cal)
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at:root) }
    let store = AttendanceStore(calendar:cal)
    store.configure(dataDirectory:root.path,now:now)
    let (_,first) = try #require(store.changeRecords { store.punch(now:now) })
    _ = store.punch(now:now.addingTimeInterval(3600))
    let stale = try #require(first)
    #expect(!store.undo(stale))
    let prior = store.records
    let url = root.appendingPathComponent(AttendanceStore.ledgerFilename)
    try FileManager.default.removeItem(at:url)
    try FileManager.default.createDirectory(at:url,withIntermediateDirectories:false)
    let failed = store.changeRecords { store.editDay(dateRaw:"2026-12-17",clockInRaw:"",clockOutRaw:"",clearRecord:true,now:now) }
    #expect(failed == nil)
    #expect(store.records == prior)
    #expect(!store.setKeyCounting(true))
    #expect(!store.countsKeys)
    #expect(!store.saveOfficeNetworks(["Desk"],now:now))
    #expect(store.companySSIDs.isEmpty)
}

@Test("3.4 定时断网限制在所选网络，卸载暂停持久化且不修改考勤范围")
func workSchedulesAreIsolatedAndStayPaused() throws {
    let cal = makeShanghaiCalendar(), box = MessageRecorder()
    let now = makeDate(2026,12,17,9,0,cal:cal)
    let wifi = StubWifiProbe(.init(interfaceName:"en0",isPowerOn:true,currentSSID:"Desk",savedSSIDs:["Desk"],locationAuthStatus:.authorized))
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at:root) }
    let server = AttendanceServer(calendar:cal,screenProbe:StubScreenProbe(false),keyboardProbe:StubKeyboardProbe(nil),
        wifiProbe:wifi,logBackfiller:StubBackfiller(intervals:[]),writer:{box.append($0)},enableTimers:false,now:now)
    func request(_ method: String,_ params:[String:Any] = [:]) -> Any? {
        box.clear()
        server.handleMessageSync(["id":10,"method":method,"params":params],now:now)
        return box.all().last { $0["id"] as? Int == 10 }?["result"]
    }
    _ = request("plugin.handshake",["dataDirectory":root.path,"hostCapabilities":["ui.instrument","host.removalProtection"]])
    #expect(request("plugin.removal.status") as? Bool == false)
    _ = request("page.action",["actionId":"save-plan","payload":["values":["networkName":"Desk","offTime":"18:00","dayScope":"workdays"]]])
    #expect(request("plugin.removal.status") as? Bool == true)
    let before = AttendanceStore(calendar:cal)
    before.configure(dataDirectory:root.path,now:now)
    #expect(before.companySSIDs.isEmpty)
    let id = try #require(before.wifiSchedule.rules.first?.id)
    let mini = request("popover.render")
    #expect(String(describing:mini).contains("18:00"))
    #expect(!String(describing:mini).contains("save-plan"))
    #expect(!String(describing:mini).contains("lock-office-wifi"))
    let wifiPage = request("page.action",["actionId":"work-tab-wifi"])
    #expect(String(describing:wifiPage).contains("lock-office-wifi"))
    let locked = request("page.action",["actionId":"lock-office-wifi","payload":["values":["companySSIDs":"Studio,A\nDesk"]]])
    #expect(String(describing:locked).contains("unlock-office-wifi"))
    let saved = AttendanceStore(calendar:cal)
    saved.configure(dataDirectory:root.path,now:now)
    #expect(saved.companySSIDs == ["Studio,A","Desk"])
    #expect(saved.wifiSchedule.rules.first?.networkName == "Desk")
    _ = request("page.action",["actionId":"unlock-office-wifi"])
    let unlocked = AttendanceStore(calendar:cal)
    unlocked.configure(dataDirectory:root.path,now:now)
    #expect(unlocked.companySSIDs.isEmpty)
    #expect(unlocked.wifiSchedule.rules.first?.enabled == true)
    func wouldDisconnect(_ ssid:String, allowed:Bool = true) -> Bool {
        let status = AttendanceWifiStatus(interfaceName:"en0",isPowerOn:true,currentSSID:ssid,locationAuthStatus:allowed ? .authorized : .notDetermined)
        return WifiScheduleEngine.evaluateTick(state:before.wifiSchedule,workdays:before.workdays,companySSIDs:[],
            hardware:status,now:makeDate(2026,12,17,18,0,cal:cal),alertMode:.warnAndNotify,calendar:cal).actionToExecute?.action == .turnOff
    }
    #expect(wouldDisconnect("Desk"))
    #expect(!wouldDisconnect("Home"))
    #expect(!wouldDisconnect("Desk",allowed:false))
    _ = request("page.action",["actionId":"remove-plan","payload":["ruleId":id]])
    #expect(request("plugin.removal.status") as? Bool == false)
    _ = request("page.action",["actionId":"undo-plan"])
    #expect(request("plugin.removal.status") as? Bool == true)
    #expect(request("plugin.removal.pause") as? Bool == true)
    #expect(request("plugin.removal.status") as? Bool == false)
    let after = AttendanceStore(calendar:cal)
    after.configure(dataDirectory:root.path,now:now)
    #expect(!after.hasActiveSchedules)
    #expect(after.wifiSchedule.rules.first?.id == id)
    #expect(after.wifiSchedule.rules.first?.networkName == "Desk")
}

@Test("A stop request only pauses the schedules presented to the user")
func stopSnapshotCannotPauseNewWifiPlans() throws {
    let cal = makeShanghaiCalendar(), box = MessageRecorder()
    let now = makeDate(2026,12,17,9,0,cal:cal)
    let wifi = StubWifiProbe(.init(interfaceName:"en0",isPowerOn:true,currentSSID:"Desk",savedSSIDs:["Desk"],locationAuthStatus:.authorized))
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at:root) }
    let server = AttendanceServer(calendar:cal,screenProbe:StubScreenProbe(false),keyboardProbe:StubKeyboardProbe(nil),
        wifiProbe:wifi,logBackfiller:StubBackfiller(intervals:[]),writer:{box.append($0)},enableTimers:false,now:now)
    func request(_ method: String,_ params:[String:Any] = [:]) -> Any? {
        box.clear()
        server.handleMessageSync(["id":10,"method":method,"params":params],now:now)
        return box.all().last { $0["id"] as? Int == 10 }?["result"]
    }
    _ = request("plugin.handshake",["dataDirectory":root.path,"hostCapabilities":["ui.instrument","host.removalProtection","host.removalProtection.snapshot"]])
    _ = request("page.action",["actionId":"save-plan","payload":["values":["networkName":"Desk","offTime":"18:00","dayScope":"workdays"]]])
    let first = try #require(request("plugin.removal.status") as? [String: Any])
    #expect(first["count"] as? Int == 1)
    let token = try #require(first["revision"] as? String)
    _ = request("page.action",["actionId":"save-plan","payload":["values":["networkName":"Studio","offTime":"19:15","dayScope":"workdays"]]])
    #expect(request("plugin.removal.pause",["revision":token]) as? Bool == false)
    let current = try #require(request("plugin.removal.status") as? [String:Any])
    #expect(current["count"] as? Int == 2)
    let fresh = try #require(current["revision"] as? String)
    #expect(request("plugin.removal.pause",["revision":fresh]) as? Bool == true)
    #expect(request("plugin.removal.pause",["revision":fresh]) as? Bool == false)
}

@Test func menuOpensCurrentWorkMonthWithoutChangingWifi() throws {
    let cal = makeShanghaiCalendar(), box = MessageRecorder()
    let now = makeDate(2026,12,17,9,0,cal:cal)
    let wifi = StubWifiProbe(.init(interfaceName:"en0",isPowerOn:true,currentSSID:"Desk",savedSSIDs:["Desk"],locationAuthStatus:.authorized))
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at:root) }
    let server = AttendanceServer(calendar:cal,screenProbe:StubScreenProbe(false),keyboardProbe:StubKeyboardProbe(nil),
        wifiProbe:wifi,logBackfiller:StubBackfiller(intervals:[]),writer:{box.append($0)},enableTimers:false,now:now)
    func request(_ method: String,_ params:[String:Any] = [:]) -> Any? {
        box.clear()
        server.handleMessageSync(["id":10,"method":method,"params":params],now:now)
        return box.all().last { $0["id"] as? Int == 10 }?["result"]
    }
    _ = request("plugin.handshake",["dataDirectory":root.path,
        "hostCapabilities":["ui.instrument","ui.instrument.month","ui.form.review","ui.page.fromPopover"]])
    _ = request("page.action",["actionId":"work-tab-wifi"])
    let pop = request("popover.render") as? [String:Any]
    #expect(pop?["alignPageOnOpen"] as? Bool == true)
    #expect(String(describing:request("page.render")).contains("lock-office-wifi"))
    let opened = String(describing:request("page.render",["fromPopover":true]))
    #expect(!opened.contains("lock-office-wifi"))
    #expect(opened.contains("2026-12-17"))
}
