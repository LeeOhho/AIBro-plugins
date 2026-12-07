import Foundation
import Testing
@testable import WifiScheduleCore

// MARK: - Deterministic Mock Controller & Calendar Helpers

private final class MockWifiController: WifiControlling, @unchecked Sendable {
    private let lock = NSLock()
    var status: WifiHardwareStatus
    var forcedError: WifiControlError?
    var powerCalls: [Bool] = []
    private var monitorHandler: (@Sendable (WifiHardwareStatus) -> Void)?

    init(
        interfaceName: String? = "en1",
        isPowerOn: Bool = true,
        currentSSID: String? = nil,
        savedSSIDs: [String] = [],
        locationAuthStatus: WifiLocationAuthStatus = .authorized,
        hasActiveEthernet: Bool = false,
        forcedError: WifiControlError? = nil
    ) {
        self.status = WifiHardwareStatus(
            interfaceName: interfaceName,
            isPowerOn: isPowerOn,
            currentSSID: currentSSID,
            savedSSIDs: savedSSIDs,
            locationAuthStatus: locationAuthStatus,
            hasActiveEthernet: hasActiveEthernet,
            lastError: nil
        )
        self.forcedError = forcedError
    }

    func currentStatus() -> WifiHardwareStatus {
        lock.withLock { status }
    }

    func setPower(_ enabled: Bool) -> Result<WifiHardwareStatus, WifiControlError> {
        lock.withLock {
            powerCalls.append(enabled)
            if let forcedError {
                return .failure(forcedError)
            }
            guard let iface = status.interfaceName else {
                return .failure(.noInterface)
            }
            status = WifiHardwareStatus(
                interfaceName: iface,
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

    func startMonitoring(onPowerChange: @escaping @Sendable (WifiHardwareStatus) -> Void) {
        lock.withLock { monitorHandler = onPowerChange }
    }

    func stopMonitoring() {
        lock.withLock { monitorHandler = nil }
    }

    func simulateExternalSwitch(isPowerOn: Bool, ssid: String? = nil) {
        let (updated, handler) = lock.withLock { () -> (WifiHardwareStatus, (@Sendable (WifiHardwareStatus) -> Void)?) in
            status = WifiHardwareStatus(
                interfaceName: status.interfaceName,
                isPowerOn: isPowerOn,
                currentSSID: isPowerOn ? (ssid ?? status.currentSSID) : nil,
                savedSSIDs: status.savedSSIDs,
                locationAuthStatus: status.locationAuthStatus,
                hasActiveEthernet: status.hasActiveEthernet,
                lastError: nil
            )
            return (status, monitorHandler)
        }
        handler?(updated)
    }
}

private final class CapturedMessages: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [[String: Any]] = []

    func append(_ message: [String: Any]) {
        lock.withLock { items.append(message) }
    }

    func all() -> [[String: Any]] {
        lock.withLock { items }
    }

    func clear() {
        lock.withLock { items.removeAll() }
    }

    func response(forID id: Int) -> [String: Any]? {
        lock.withLock {
            items.last { ($0["id"] as? Int) == id }
        }
    }

    func notifications(named method: String) -> [[String: Any]] {
        lock.withLock {
            items.filter { ($0["method"] as? String) == method }
        }
    }
}

private func makeUTC8Calendar() -> Calendar {
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = TimeZone(secondsFromGMT: 8 * 3600)!
    return cal
}

private func makeDate(
    _ year: Int,
    _ month: Int,
    _ day: Int,
    _ hour: Int,
    _ minute: Int,
    _ second: Int = 0,
    calendar: Calendar
) -> Date {
    var comps = DateComponents()
    comps.year = year
    comps.month = month
    comps.day = day
    comps.hour = hour
    comps.minute = minute
    comps.second = second
    return calendar.date(from: comps)!
}

// MARK: - Weekday & Time Parsing Tests

@Test("Weekday summaries and custom parsers handle CN/EN formats")
func weekdayFormattingAndParsing() {
    #expect(ScheduleWeekdays.summary([1, 2, 3, 4, 5], locale: .zhHans) == "周一至周五")
    #expect(ScheduleWeekdays.summary([1, 2, 3, 4, 5], locale: .en) == "Mon–Fri")
    #expect(ScheduleWeekdays.summary([1, 2, 3, 4, 5, 6], locale: .zhHans) == "周一至周六")
    #expect(ScheduleWeekdays.summary([6, 7], locale: .zhHans) == "周末")
    #expect(ScheduleWeekdays.summary([1, 2, 3, 4, 5, 6, 7], locale: .en) == "Every day")
    #expect(ScheduleWeekdays.summary([1, 3, 5], locale: .zhHans) == "周一、周三、周五")

    #expect(ScheduleWeekdays.parseCustomWeekdays("1,3,5") == [1, 3, 5])
    #expect(ScheduleWeekdays.parseCustomWeekdays("1-5") == [1, 2, 3, 4, 5])
    #expect(ScheduleWeekdays.parseCustomWeekdays("周一、三、五") == [1, 3, 5])
    #expect(ScheduleWeekdays.parseCustomWeekdays("Mon, Wed, Sun") == [1, 3, 7])
    #expect(ScheduleWeekdays.parseCustomWeekdays("invalid") == nil)
    #expect(ScheduleWeekdays.parseCustomWeekdays("") == nil)

    #expect(ScheduleTime.parseClockMinutes("22:30") == 22 * 60 + 30)
    #expect(ScheduleTime.parseClockMinutes("8:05") == 8 * 60 + 5)
    #expect(ScheduleTime.parseClockMinutes("22：30") == 22 * 60 + 30)
    #expect(ScheduleTime.parseClockMinutes("24:00") == nil)
    #expect(ScheduleTime.parseClockMinutes("12:60") == nil)
    #expect(ScheduleTime.parseClockMinutes("9:5") == nil)
}

// MARK: - Overnight Workday Rollover & Overlapping Window Tests

@Test("Overnight workday rule closes Friday night and recovers Saturday morning, skipping Saturday night")
func overnightWorkdayRollover() {
    let cal = makeUTC8Calendar()
    // 2026-12-07 is Monday; 2026-12-11 is Friday; 2026-12-12 is Saturday.
    let createdAt = makeDate(2026, 12, 7, 9, 0, calendar: cal)
    let rule = WifiScheduleRule(
        id: "r1",
        name: "下班断网",
        enabled: true,
        offTimeMinutes: 22 * 60 + 30,
        onTimeMinutes: 8 * 60 + 30,
        dayScope: .workdays,
        createdAt: createdAt,
        updatedAt: createdAt
    )
    let config = WifiScheduleConfig(workdays: [1, 2, 3, 4, 5], rules: [rule])
    let hardware = WifiHardwareStatus(interfaceName: "en1", isPowerOn: true)

    // Friday 22:30 should trigger turnOff
    let fridayOff = makeDate(2026, 12, 11, 22, 30, 0, calendar: cal)
    let offTick = WifiScheduleEngine.evaluateTick(
        config: config,
        hardware: hardware,
        now: fridayOff,
        alertMode: .warnAndNotify,
        calendar: cal
    )
    #expect(offTick.actionToExecute?.action == .turnOff)
    #expect(offTick.actionToExecute?.scheduledAt == fridayOff)

    // Saturday 08:30 should trigger turnOn (overnight recovery for Friday's disconnect!)
    var configAfterFridayOff = config
    configAfterFridayOff.firedEventKeys[offTick.actionToExecute!.key] = fridayOff
    let satMorning = makeDate(2026, 12, 12, 8, 30, 0, calendar: cal)
    let onTick = WifiScheduleEngine.evaluateTick(
        config: configAfterFridayOff,
        hardware: WifiHardwareStatus(interfaceName: "en1", isPowerOn: false),
        now: satMorning,
        alertMode: .warnAndNotify,
        calendar: cal
    )
    #expect(onTick.actionToExecute?.action == .turnOn)
    #expect(onTick.actionToExecute?.isOvernightRecovery == true)

    // Saturday 22:30 should NOT trigger turnOff (Saturday is not a workday)
    let satNight = makeDate(2026, 12, 12, 22, 30, 0, calendar: cal)
    var configAfterSatOn = configAfterFridayOff
    configAfterSatOn.firedEventKeys[onTick.actionToExecute!.key] = satMorning
    let satNightTick = WifiScheduleEngine.evaluateTick(
        config: configAfterSatOn,
        hardware: WifiHardwareStatus(interfaceName: "en1", isPowerOn: true),
        now: satNight,
        alertMode: .warnAndNotify,
        calendar: cal
    )
    #expect(satNightTick.actionToExecute == nil)

    // Verify weekly coverage bars reflect overnight rollover into Saturday morning
    let snapshot = WifiScheduleEngine.buildSnapshot(
        config: config,
        hardware: hardware,
        now: makeDate(2026, 12, 7, 15, 0, calendar: cal),
        calendar: cal
    )
    #expect(snapshot.weeklyCoverage.count == 7)
    // Mon: 22:30-24:00 = 90m; Tue-Fri: 510m + 90m = 600m; Sat: 00:00-08:30 = 510m; Sun: 0m
    #expect(snapshot.weeklyCoverage[0].offlineMinutes == 90)
    #expect(snapshot.weeklyCoverage[1].offlineMinutes == 600)
    #expect(snapshot.weeklyCoverage[4].offlineMinutes == 600)
    #expect(snapshot.weeklyCoverage[5].offlineMinutes == 510)
    #expect(snapshot.weeklyCoverage[6].offlineMinutes == 0)
}

@Test("Overlapping offline windows merge cleanly without mid-window Wi-Fi flicker")
func overlappingWindowsMergeCleanly() {
    let cal = makeUTC8Calendar()
    let createdAt = makeDate(2026, 12, 7, 9, 0, calendar: cal)
    let ruleA = WifiScheduleRule(
        id: "a",
        name: "A",
        offTimeMinutes: 18 * 60,
        onTimeMinutes: 20 * 60,
        dayScope: .everyDay,
        createdAt: createdAt,
        updatedAt: createdAt
    )
    let ruleB = WifiScheduleRule(
        id: "b",
        name: "B",
        offTimeMinutes: 19 * 60,
        onTimeMinutes: 22 * 60,
        dayScope: .everyDay,
        createdAt: createdAt,
        updatedAt: createdAt
    )
    let config = WifiScheduleConfig(workdays: [1, 2, 3, 4, 5], rules: [ruleA, ruleB])
    let ref = makeDate(2026, 12, 7, 15, 0, calendar: cal)

    let (intervals, events) = WifiScheduleEngine.buildTimeline(
        config: config,
        referenceDate: ref,
        dayOffsetStart: 0,
        dayOffsetEnd: 0,
        calendar: cal
    )
    #expect(intervals.count == 1)
    #expect(intervals[0].start == makeDate(2026, 12, 7, 18, 0, calendar: cal))
    #expect(intervals[0].end == makeDate(2026, 12, 7, 22, 0, calendar: cal))
    #expect(events.count == 2)
    #expect(events[0].action == .turnOff)
    #expect(events[1].action == .turnOn)
}

// MARK: - Manual Override, Sleep/Wake Recovery, and Pre-Warning Tests

@Test("Edge-triggered execution respects manual Wi-Fi re-enable without bouncing off")
func manualOverrideProtection() {
    let cal = makeUTC8Calendar()
    let createdAt = makeDate(2026, 12, 7, 10, 0, calendar: cal)
    let rule = WifiScheduleRule(
        id: "night",
        name: "下班断网",
        offTimeMinutes: 22 * 60 + 30,
        onTimeMinutes: 8 * 60 + 30,
        dayScope: .workdays,
        createdAt: createdAt,
        updatedAt: createdAt
    )
    let controller = MockWifiController(interfaceName: "en1", isPowerOn: true)
    let captured = CapturedMessages()
    let server = WifiScheduleServer(
        calendar: cal,
        wifiController: controller,
        initialConfig: WifiScheduleConfig(workdays: [1, 2, 3, 4, 5], rules: [rule]),
        writer: { captured.append($0) },
        enableTimers: false
    )

    // 22:29:15 -> triggers 60s pre-disconnect warning once
    let warnTime = makeDate(2026, 12, 7, 22, 29, 15, calendar: cal)
    server.runTickSync(now: warnTime)
    #expect(controller.powerCalls.isEmpty)
    #expect(captured.notifications(named: "host.notify").count == 1)

    // Repeat tick at 22:29:30 -> warning is deduplicated
    server.runTickSync(now: makeDate(2026, 12, 7, 22, 29, 30, calendar: cal))
    #expect(captured.notifications(named: "host.notify").count == 1)

    // 22:30:00 -> turns Wi-Fi OFF
    server.runTickSync(now: makeDate(2026, 12, 7, 22, 30, 0, calendar: cal))
    #expect(controller.powerCalls == [false])
    #expect(controller.currentStatus().isPowerOn == false)

    // User manually turns Wi-Fi back ON at 22:35 via macOS Control Center
    controller.simulateExternalSwitch(isPowerOn: true)
    server.runTickSync(now: makeDate(2026, 12, 7, 22, 36, 0, calendar: cal))
    server.runTickSync(now: makeDate(2026, 12, 7, 22, 45, 0, calendar: cal))

    // Must NOT force Wi-Fi back off!
    #expect(controller.powerCalls == [false])
    #expect(controller.currentStatus().isPowerOn == true)

    // Verify page reflects manual override
    server.handleMessageSync(["jsonrpc": "2.0", "id": 10, "method": "page.render", "params": [:]], now: makeDate(2026, 12, 7, 22, 45, 0, calendar: cal))
    let resp = captured.response(forID: 10)
    let result = resp?["result"] as? [String: Any]
    let subtitle = result?["subtitle"] as? String ?? ""
    #expect(subtitle.contains("手动接管中"))
}

@Test("Sleep wake auto-recovers missed turnOn but skips stale turnOff")
func sleepWakeSemantics() {
    let cal = makeUTC8Calendar()
    let createdAt = makeDate(2026, 12, 7, 10, 0, calendar: cal)
    let rule = WifiScheduleRule(
        id: "night",
        name: "下班断网",
        offTimeMinutes: 22 * 60 + 30,
        onTimeMinutes: 8 * 60 + 30,
        dayScope: .workdays,
        createdAt: createdAt,
        updatedAt: createdAt
    )

    // Case 1: Mac slept through 22:30 and woke at 23:10 (40m late > 5m grace) -> do NOT shock-disconnect
    let controller1 = MockWifiController(interfaceName: "en1", isPowerOn: true)
    let server1 = WifiScheduleServer(
        calendar: cal,
        wifiController: controller1,
        initialConfig: WifiScheduleConfig(workdays: [1, 2, 3, 4, 5], rules: [rule]),
        writer: { _ in },
        enableTimers: false
    )
    server1.runTickSync(now: makeDate(2026, 12, 7, 23, 10, 0, calendar: cal))
    #expect(controller1.powerCalls.isEmpty)
    #expect(controller1.currentStatus().isPowerOn == true)

    // Case 2: Wi-Fi was turned off at 22:30, Mac slept through 08:30 and woke at 09:20 -> auto-recover ON!
    let controller2 = MockWifiController(interfaceName: "en1", isPowerOn: false)
    let offKey = WifiScheduleEngine.eventKey(ruleID: "night", action: .turnOff, dateKey: "2026-12-07", minuteOfDay: 22 * 60 + 30)
    var cfg2 = WifiScheduleConfig(workdays: [1, 2, 3, 4, 5], rules: [rule])
    cfg2.firedEventKeys[offKey] = makeDate(2026, 12, 7, 22, 30, 0, calendar: cal)
    let server2 = WifiScheduleServer(
        calendar: cal,
        wifiController: controller2,
        initialConfig: cfg2,
        writer: { _ in },
        enableTimers: false
    )
    server2.runTickSync(now: makeDate(2026, 12, 8, 9, 20, 0, calendar: cal))
    #expect(controller2.powerCalls == [true])
    #expect(controller2.currentStatus().isPowerOn == true)
}

@Test("Snooze stacks 30 minutes and Skip Today skips today's disconnect while allowing prior overnight recovery")
func snoozeAndSkipToday() {
    let cal = makeUTC8Calendar()
    let createdAt = makeDate(2026, 12, 7, 9, 0, calendar: cal)
    let rule = WifiScheduleRule(
        id: "night",
        name: "下班断网",
        offTimeMinutes: 22 * 60 + 30,
        onTimeMinutes: 8 * 60 + 30,
        dayScope: .workdays,
        createdAt: createdAt,
        updatedAt: createdAt
    )
    let store = WifiScheduleStore(
        calendar: cal,
        initialConfig: WifiScheduleConfig(workdays: [1, 2, 3, 4, 5], rules: [rule])
    )
    let hw = WifiHardwareStatus(interfaceName: "en1", isPowerOn: true)

    let at2220 = makeDate(2026, 12, 7, 22, 20, calendar: cal)
    let snap0 = WifiScheduleEngine.buildSnapshot(config: store.config, hardware: hw, now: at2220, calendar: cal)
    let firstOff = try! #require(snap0.nextTurnOff)
    #expect(firstOff.scheduledAt == makeDate(2026, 12, 7, 22, 30, calendar: cal))

    // Snooze once: 22:30 -> 23:00
    let snooze1 = store.snoozeNextTurnOff(event: firstOff, addMinutes: 30, now: at2220)
    #expect(snooze1.delayedUntil == makeDate(2026, 12, 7, 23, 0, calendar: cal))

    // At 22:30, should NOT fire
    let tickAt2230 = WifiScheduleEngine.evaluateTick(
        config: store.config,
        hardware: hw,
        now: makeDate(2026, 12, 7, 22, 30, calendar: cal),
        alertMode: .warnAndNotify,
        calendar: cal
    )
    #expect(tickAt2230.actionToExecute == nil)

    // Snooze again -> 23:30
    let snap1 = WifiScheduleEngine.buildSnapshot(config: store.config, hardware: hw, now: makeDate(2026, 12, 7, 22, 40, calendar: cal), calendar: cal)
    let snooze2 = store.snoozeNextTurnOff(event: try! #require(snap1.nextTurnOff), addMinutes: 30, now: makeDate(2026, 12, 7, 22, 40, calendar: cal))
    #expect(snooze2.delayedUntil == makeDate(2026, 12, 7, 23, 30, calendar: cal))
    #expect(snooze2.addedMinutes == 60)

    // Skip Tuesday (2026-12-08): Monday's overnight 08:30 recovery still runs, Tuesday 22:30 disconnect is skipped!
    let tuesdayMorning = makeDate(2026, 12, 8, 8, 0, calendar: cal)
    store.clearSnooze()
    _ = store.toggleSkipToday(now: tuesdayMorning)
    let snapTue = WifiScheduleEngine.buildSnapshot(config: store.config, hardware: WifiHardwareStatus(interfaceName: "en1", isPowerOn: false), now: tuesdayMorning, calendar: cal)
    #expect(snapTue.nextTurnOn?.scheduledAt == makeDate(2026, 12, 8, 8, 30, calendar: cal))
    #expect(snapTue.nextTurnOff?.scheduledAt == makeDate(2026, 12, 9, 22, 30, calendar: cal))
}

// MARK: - JSON-RPC Protocol, Persistence, Locale, and Visual Spec Tests

@Test("JSON-RPC handshake, CRUD forms, persistence, bilingual switch, and Direction A constraints")
func jsonRpcProtocolAndVisualInvariants() throws {
    let cal = makeUTC8Calendar()
    let tempDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("wifi-schedule-test-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let controller = MockWifiController(interfaceName: "en1", isPowerOn: true, hasActiveEthernet: true)
    let captured = CapturedMessages()
    let now = makeDate(2026, 12, 7, 15, 0, calendar: cal)

    let server = WifiScheduleServer(
        calendar: cal,
        wifiController: controller,
        writer: { captured.append($0) },
        enableTimers: false
    )

    // 1. Handshake
    server.handleMessageSync([
        "jsonrpc": "2.0",
        "id": 1,
        "method": "plugin.handshake",
        "params": [
            "protocolVersion": 1,
            "hostVersion": "1.3.3",
            "locale": "zh-Hans",
            "dataDirectory": tempDir.path,
            "options": ["disconnectAlert": "warnAndNotify"],
        ],
    ], now: now)

    let hsResult = try #require(captured.response(forID: 1)?["result"] as? [String: Any])
    #expect((hsResult["protocolVersion"] as? Int) == 1)
    #expect((hsResult["pluginID"] as? String) == WifiSchedulePresenter.pluginID)

    // 2. Empty state page check: <= 1 primary button
    server.handleMessageSync(["jsonrpc": "2.0", "id": 2, "method": "page.render", "params": [:]], now: now)
    let emptyPage = try #require(captured.response(forID: 2)?["result"] as? [String: Any])
    #expect(countPrimaryActions(inPageDocument: emptyPage) <= 1)

    // 3. Popover has ZERO forms
    server.handleMessageSync(["jsonrpc": "2.0", "id": 3, "method": "popover.render", "params": [:]], now: now)
    let emptyPopover = try #require(captured.response(forID: 3)?["result"] as? [String: Any])
    #expect(containsAnyForm(in: emptyPopover) == false)

    // 4. Edit custom workdays to Mon–Sat (6-day week)
    server.handleMessageSync([
        "jsonrpc": "2.0",
        "id": 4,
        "method": "page.action",
        "params": [
            "actionId": "edit-workdays",
            "payload": [
                "values": [
                    "mon": true, "tue": true, "wed": true, "thu": true, "fri": true, "sat": true, "sun": false,
                ],
            ],
        ],
    ], now: now)

    // 5. Add a custom rule via form submission
    server.handleMessageSync([
        "jsonrpc": "2.0",
        "id": 5,
        "method": "page.action",
        "params": [
            "actionId": "add-rule",
            "payload": [
                "values": [
                    "name": "午休专注",
                    "offTime": "12:00",
                    "onTime": "13:30",
                    "dayScope": "workdays",
                    "customWeekdays": "",
                    "enabled": true,
                ],
            ],
        ],
    ], now: now)

    let populatedPage = try #require(captured.response(forID: 5)?["result"] as? [String: Any])
    #expect(countPrimaryActions(inPageDocument: populatedPage) <= 1)

    // 6. Verify popover still has ZERO forms when populated
    server.handleMessageSync(["jsonrpc": "2.0", "id": 6, "method": "popover.render", "params": [:]], now: now)
    let populatedPopover = try #require(captured.response(forID: 6)?["result"] as? [String: Any])
    #expect(containsAnyForm(in: populatedPopover) == false)

    // 7. Locale switch to English updates page & menu bar immediately
    server.handleMessageSync([
        "jsonrpc": "2.0",
        "method": "plugin.localeChanged",
        "params": ["locale": "en"],
    ], now: now)
    server.handleMessageSync(["jsonrpc": "2.0", "id": 7, "method": "page.render", "params": [:]], now: now)
    let enPage = try #require(captured.response(forID: 7)?["result"] as? [String: Any])
    #expect((enPage["title"] as? String) == "Wi-Fi Schedule")

    // 8. Persistence round-trip: reload store from same dataDirectory
    let reloadedStore = WifiScheduleStore(calendar: cal)
    let warning = reloadedStore.configure(dataDirectory: tempDir.path, now: now)
    #expect(warning == nil)
    #expect(reloadedStore.config.workdays == [1, 2, 3, 4, 5, 6])
    #expect(reloadedStore.config.rules.count == 1)
    #expect(reloadedStore.config.rules[0].name == "午休专注")
    #expect(reloadedStore.config.rules[0].offTimeMinutes == 12 * 60)
    #expect(reloadedStore.config.rules[0].onTimeMinutes == 13 * 60 + 30)
}

@Test("Authorization denial surfaces warning callout and critical menu bar state without crashing")
func authorizationErrorSurfacesCleanly() throws {
    let cal = makeUTC8Calendar()
    let now = makeDate(2026, 12, 7, 15, 0, calendar: cal)
    let controller = MockWifiController(
        interfaceName: "en1",
        isPowerOn: true,
        forcedError: .authorizationRequired("Administrator authorization required")
    )
    let captured = CapturedMessages()
    let server = WifiScheduleServer(
        calendar: cal,
        wifiController: controller,
        writer: { captured.append($0) },
        enableTimers: false
    )

    server.handleMessageSync([
        "jsonrpc": "2.0",
        "id": 1,
        "method": "page.action",
        "params": ["actionId": "wifi-off"],
    ], now: now)

    let page = try #require(captured.response(forID: 1)?["result"] as? [String: Any])
    let blocks = try #require(page["blocks"] as? [[String: Any]])
    let hasErrorCallout = blocks.contains { ($0["id"] as? String) == "wifi-schedule-hardware-error" }
    #expect(hasErrorCallout == true)

    server.handleMessageSync(["jsonrpc": "2.0", "id": 2, "method": "menubar.render", "params": [:]], now: now)
    let bar = try #require(captured.response(forID: 2)?["result"] as? [String: Any])
    #expect((bar["tone"] as? String) == "critical")
    #expect((bar["needsAttention"] as? Bool) == true)
    #expect((bar["symbol"] as? String) == "wifi.exclamationmark")
}

@Test("Rule validation, one-way rules, custom weekday rules, edit/delete, and alert modes")
func validationOneWayAndAlertModes() throws {
    let cal = makeUTC8Calendar()
    let now = makeDate(2026, 12, 7, 10, 0, calendar: cal) // Monday
    let store = WifiScheduleStore(calendar: cal)

    // Validation checks
    #expect(store.addRule(nameRaw: "", offTimeRaw: "", onTimeRaw: "", dayScopeRaw: "workdays", customWeekdaysRaw: "", enabled: true, now: now) == .failure(.bothTimesEmpty))
    #expect(store.addRule(nameRaw: "", offTimeRaw: "25:00", onTimeRaw: "", dayScopeRaw: "workdays", customWeekdaysRaw: "", enabled: true, now: now) == .failure(.invalidOffTime))
    #expect(store.addRule(nameRaw: "", offTimeRaw: "22:30", onTimeRaw: "22:30", dayScopeRaw: "workdays", customWeekdaysRaw: "", enabled: true, now: now) == .failure(.identicalOffAndOnTime))
    #expect(store.addRule(nameRaw: "", offTimeRaw: "22:30", onTimeRaw: "", dayScopeRaw: "custom", customWeekdaysRaw: "bad", enabled: true, now: now) == .failure(.invalidCustomWeekdays))
    #expect(store.updateWorkdays([], now: now) == .failure(.emptyWorkdays))

    // One-way off-only rule on custom Mon/Wed/Fri
    let offOnly = try store.addRule(
        nameRaw: "深夜关网",
        offTimeRaw: "23:30",
        onTimeRaw: "",
        dayScopeRaw: "custom",
        customWeekdaysRaw: "1,3,5",
        enabled: true,
        now: now
    ).get()
    #expect(offOnly.isOffOnly == true)
    #expect(offOnly.customWeekdays == [1, 3, 5])

    // One-way on-only rule on non-workdays (Sat/Sun)
    let onOnly = try store.addRule(
        nameRaw: "周末开网",
        offTimeRaw: "",
        onTimeRaw: "09:00",
        dayScopeRaw: "nonWorkdays",
        customWeekdaysRaw: "",
        enabled: true,
        now: now
    ).get()
    #expect(onOnly.isOnOnly == true)
    #expect(onOnly.effectiveWeekdays(workdays: store.config.workdays) == [6, 7])

    // Edit & delete rule
    let edited = try store.updateRule(
        id: offOnly.id,
        nameRaw: "深夜关网-改",
        offTimeRaw: "23:45",
        onTimeRaw: "",
        dayScopeRaw: "custom",
        customWeekdaysRaw: "1,3,5",
        enabled: true,
        deleteRule: false,
        now: now
    ).get()
    #expect(edited?.offTimeMinutes == 23 * 60 + 45)

    let deleted = try store.updateRule(
        id: onOnly.id,
        nameRaw: "",
        offTimeRaw: "",
        onTimeRaw: "",
        dayScopeRaw: "nonWorkdays",
        customWeekdaysRaw: "",
        enabled: true,
        deleteRule: true,
        now: now
    ).get()
    #expect(deleted == nil)
    #expect(store.config.rules.count == 1)

    // Silent alert mode suppresses all host.notify calls
    let controller = MockWifiController(interfaceName: "en1", isPowerOn: true)
    let captured = CapturedMessages()
    let server = WifiScheduleServer(
        calendar: cal,
        wifiController: controller,
        initialConfig: store.config,
        writer: { captured.append($0) },
        enableTimers: false
    )
    server.handleMessageSync([
        "jsonrpc": "2.0",
        "method": "plugin.optionsChanged",
        "params": ["disconnectAlert": "silent"],
    ], now: now)
    server.runTickSync(now: makeDate(2026, 12, 7, 23, 44, 30, calendar: cal))
    server.runTickSync(now: makeDate(2026, 12, 7, 23, 45, 0, calendar: cal))
    #expect(controller.powerCalls == [false])
    #expect(captured.notifications(named: "host.notify").isEmpty)
}

// MARK: - Wi-Fi SSID Allowlist, 1-Click Add, Closed-Loop Recovery & Host RPC Tests

@Test("Wi-Fi SSID allowlist preserves spaces, skips unlisted Wi-Fi, and recovers overnight after allowed disconnect")
func wifiSSIDAllowlistAndClosedLoopRecovery() throws {
    let cal = makeUTC8Calendar()
    let createdAt = makeDate(2026, 12, 7, 10, 0, calendar: cal) // Monday
    let rule = WifiScheduleRule(
        id: "night",
        name: "下班断网",
        offTimeMinutes: 22 * 60 + 30,
        onTimeMinutes: 8 * 60 + 30,
        dayScope: .workdays,
        createdAt: createdAt,
        updatedAt: createdAt
    )

    // Parser preserves spaces inside SSIDs and deduplicates case-insensitively
    let parsed = WifiSSIDMatcher.parseList("Company Guest 5G\ncompany guest 5g, NJDPD\n<redacted>")
    #expect(parsed == ["Company Guest 5G", "NJDPD"])

    // Case 1: Connected to Home-5G (NOT in allowlist) -> no warning and no disconnect at 22:30!
    let homeController = MockWifiController(
        interfaceName: "en1",
        isPowerOn: true,
        currentSSID: "Home-5G",
        locationAuthStatus: .authorized
    )
    let homeCaptured = CapturedMessages()
    let homeServer = WifiScheduleServer(
        calendar: cal,
        wifiController: homeController,
        initialConfig: WifiScheduleConfig(
            workdays: [1, 2, 3, 4, 5],
            rules: [rule],
            allowedSSIDs: ["Company Guest 5G"]
        ),
        writer: { homeCaptured.append($0) },
        enableTimers: false
    )
    homeServer.runTickSync(now: makeDate(2026, 12, 7, 22, 29, 30, calendar: cal))
    #expect(homeCaptured.notifications(named: "host.notify").isEmpty)
    homeServer.runTickSync(now: makeDate(2026, 12, 7, 22, 30, 0, calendar: cal))
    #expect(homeController.powerCalls.isEmpty)
    #expect(homeController.currentStatus().isPowerOn == true)

    // Case 2: Connected to "Company Guest 5G" (IN allowlist) -> disconnects at 22:30 AND recovers ON at 08:30 next morning even while Wi-Fi is OFF (ssid == nil)!
    let officeController = MockWifiController(
        interfaceName: "en1",
        isPowerOn: true,
        currentSSID: "Company Guest 5G",
        locationAuthStatus: .authorized
    )
    let officeCaptured = CapturedMessages()
    let officeServer = WifiScheduleServer(
        calendar: cal,
        wifiController: officeController,
        initialConfig: WifiScheduleConfig(
            workdays: [1, 2, 3, 4, 5],
            rules: [rule],
            allowedSSIDs: ["Company Guest 5G"]
        ),
        writer: { officeCaptured.append($0) },
        enableTimers: false
    )
    officeServer.runTickSync(now: makeDate(2026, 12, 7, 22, 29, 30, calendar: cal))
    #expect(officeCaptured.notifications(named: "host.notify").count == 1)

    officeServer.runTickSync(now: makeDate(2026, 12, 7, 22, 30, 0, calendar: cal))
    #expect(officeController.powerCalls == [false])
    #expect(officeController.currentStatus().isPowerOn == false)
    #expect(officeController.currentStatus().currentSSID == nil)

    // Next morning 08:30 -> Wi-Fi is OFF (ssid is nil), MUST still recover ON because disconnect happened on allowed Wi-Fi!
    officeServer.runTickSync(now: makeDate(2026, 12, 8, 8, 30, 0, calendar: cal))
    #expect(officeController.powerCalls == [false, true])
    #expect(officeController.currentStatus().isPowerOn == true)

    // Case 3: Location permission NOT authorized -> fail-safe, must NOT disconnect unknown Wi-Fi!
    let unauthController = MockWifiController(
        interfaceName: "en1",
        isPowerOn: true,
        currentSSID: nil,
        locationAuthStatus: .notDetermined
    )
    let unauthServer = WifiScheduleServer(
        calendar: cal,
        wifiController: unauthController,
        initialConfig: WifiScheduleConfig(
            workdays: [1, 2, 3, 4, 5],
            rules: [rule],
            allowedSSIDs: ["Company Guest 5G"]
        ),
        writer: { _ in },
        enableTimers: false
    )
    unauthServer.runTickSync(now: makeDate(2026, 12, 7, 22, 30, 0, calendar: cal))
    #expect(unauthController.powerCalls.isEmpty)
    #expect(unauthController.currentStatus().isPowerOn == true)
}

@Test("1-click add current Wi-Fi via host.wifi RPC, undo, saved Wi-Fi pick, and v1.0.0 config backward compatibility")
func oneClickAddCurrentWifiAndHostRpc() throws {
    let cal = makeUTC8Calendar()
    let now = makeDate(2026, 12, 7, 15, 0, calendar: cal)
    let tempDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("wifi-schedule-ssid-test-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    // Write a legacy v1.0.0 schedule.json without allowedSSIDs / recovery fields
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    let legacyJSON = """
    {
      "schemaVersion": 1,
      "workdays": [1, 2, 3, 4, 5],
      "rules": [],
      "globalPaused": false,
      "firedEventKeys": {},
      "warnedEventKeys": {},
      "logs": []
    }
    """
    try Data(legacyJSON.utf8).write(to: tempDir.appendingPathComponent("schedule.json"))

    let controller = MockWifiController(
        interfaceName: "en1",
        isPowerOn: true,
        currentSSID: nil,
        savedSSIDs: ["NJDPD", "Office-5G"],
        locationAuthStatus: .notDetermined
    )
    let captured = CapturedMessages()
    let server = WifiScheduleServer(
        calendar: cal,
        wifiController: controller,
        writer: { captured.append($0) },
        hostCaller: { method, _ in
            if method == "host.wifi.status" || method == "host.wifi.requestAuthorization" {
                return [
                    "authorizationStatus": "authorized",
                    "interfaceName": "en1",
                    "powerOn": true,
                    "ssid": "Office-5G",
                    "savedSSIDs": ["Office-5G", "NJDPD"],
                ]
            }
            return nil
        },
        enableTimers: false
    )

    // Handshake advertising host.wifi triggers Host SSID overlay
    server.handleMessageSync([
        "jsonrpc": "2.0",
        "id": 1,
        "method": "plugin.handshake",
        "params": [
            "protocolVersion": 1,
            "hostVersion": "1.3.3",
            "locale": "zh-Hans",
            "dataDirectory": tempDir.path,
            "hostCapabilities": ["design.hostFirst.v1", "host.wifi"],
        ],
    ], now: now)

    // Page displays detected current Wi-Fi ("Office-5G") with 1-click "add-current-wifi" button
    server.handleMessageSync(["jsonrpc": "2.0", "id": 2, "method": "page.render", "params": [:]], now: now)
    let page = try #require(captured.response(forID: 2)?["result"] as? [String: Any])
    let blocks = try #require(page["blocks"] as? [[String: Any]])
    let wifiBlock = try #require(blocks.first { ($0["id"] as? String) == "wifi-schedule-allowed-wifi" })
    let rows = try #require(wifiBlock["rows"] as? [[String: Any]])
    #expect((rows[0]["title"] as? String) == "当前 Wi-Fi：Office-5G")
    #expect(((rows[0]["action"] as? [String: Any])?["id"] as? String) == "add-current-wifi")

    // Popover also exposes 1-click add-current-wifi without any form!
    server.handleMessageSync(["jsonrpc": "2.0", "id": 3, "method": "popover.render", "params": [:]], now: now)
    let popover = try #require(captured.response(forID: 3)?["result"] as? [String: Any])
    #expect(containsAnyForm(in: popover) == false)

    // Click 1-click add-current-wifi
    server.handleMessageSync([
        "jsonrpc": "2.0",
        "id": 4,
        "method": "page.action",
        "params": ["actionId": "add-current-wifi"],
    ], now: now)

    let reloaded = WifiScheduleStore(calendar: cal)
    #expect(reloaded.configure(dataDirectory: tempDir.path, now: now) == nil)
    #expect(reloaded.config.allowedSSIDs == ["Office-5G"])

    // Undo quick-add removes it cleanly
    server.handleMessageSync([
        "jsonrpc": "2.0",
        "id": 5,
        "method": "page.action",
        "params": ["actionId": "undo-add-current-wifi"],
    ], now: now)
    let reloadedAfterUndo = WifiScheduleStore(calendar: cal)
    #expect(reloadedAfterUndo.configure(dataDirectory: tempDir.path, now: now) == nil)
    #expect(reloadedAfterUndo.config.allowedSSIDs.isEmpty)

    // Pick saved Wi-Fi via form
    server.handleMessageSync([
        "jsonrpc": "2.0",
        "id": 6,
        "method": "page.action",
        "params": [
            "actionId": "edit-allowed-wifis",
            "payload": [
                "values": [
                    "allowedSSIDs": "",
                    "addCurrentWifi": true,
                    "pickSavedWifi": "NJDPD",
                    "clearAllowedWifis": false,
                ],
            ],
        ],
    ], now: now)
    let reloadedAfterForm = WifiScheduleStore(calendar: cal)
    #expect(reloadedAfterForm.configure(dataDirectory: tempDir.path, now: now) == nil)
    #expect(reloadedAfterForm.config.allowedSSIDs == ["Office-5G", "NJDPD"])
}

@Test("380pt popover layout discipline: omits empty KPIs, keeps <=3 override buttons, surfaces SSID & scope row, and refines top status bar")
func popoverAndMenuBarLayoutDiscipline() throws {
    let cal = makeUTC8Calendar()
    let now = makeDate(2026, 12, 7, 15, 0, calendar: cal)

    // 1. Empty state with connected Wi-Fi: Hero shows SSID directly, Scope row hosts 1-click "仅限此网",
    //    and dead "—" Bento KPI cards are omitted per plugin-visual-spec.md §4.2.
    let connectedHw = WifiHardwareStatus(
        interfaceName: "en1",
        isPowerOn: true,
        currentSSID: "Company-Office-5G",
        savedSSIDs: ["Company-Office-5G"],
        locationAuthStatus: .authorized
    )
    let emptyConfig = WifiScheduleConfig(workdays: [1, 2, 3, 4, 5], rules: [])
    let emptySnap = WifiScheduleEngine.buildSnapshot(config: emptyConfig, hardware: connectedHw, now: now, calendar: cal)
    let emptyPopover = WifiSchedulePresenter.popoverDocument(
        config: emptyConfig,
        hardware: connectedHw,
        snapshot: emptySnap,
        locale: .zhHans,
        now: now,
        calendar: cal
    )
    let emptyBlocks = try #require(emptyPopover["blocks"] as? [[String: Any]])
    #expect(emptyBlocks.contains { ($0["id"] as? String) == "wifi-schedule-popover-kpis" } == false)
    #expect(emptyBlocks.contains { ($0["id"] as? String) == "wifi-schedule-popover-controls" } == false)
    #expect(emptyBlocks.contains { ($0["id"] as? String) == "wifi-schedule-popover-empty" } == true)

    let hero = try #require(emptyBlocks.first { ($0["id"] as? String) == "wifi-schedule-popover-hero" })
    #expect((hero["title"] as? String) == "本机 Wi-Fi · 已开启")
    #expect((hero["value"] as? String) == "Company-Office-5G")

    let scopeBlock = try #require(emptyBlocks.first { ($0["id"] as? String) == "wifi-schedule-popover-wifi-scope" })
    let scopeRows = try #require(scopeBlock["rows"] as? [[String: Any]])
    #expect(scopeRows.count == 1)
    #expect(((scopeRows[0]["action"] as? [String: Any])?["id"] as? String) == "add-current-wifi")
    #expect(((scopeRows[0]["action"] as? [String: Any])?["title"] as? String) == "仅限此网")

    // 2. Populated state with 4 rules & allowlist:
    //    - KPIs appear
    //    - Action bar strictly <= 3 short items (never mixes Wi-Fi enrollment into the action bar)
    //    - Rule list header shows 3/4 count and uses compact "22:30–08:30" range
    //    - Scope row shows matched badge + 1-click "remove-current-wifi"
    let rules = (1...4).map { idx in
        WifiScheduleRule(
            id: "r\(idx)",
            name: "规则\(idx)",
            offTimeMinutes: (20 + idx % 3) * 60 + 30,
            onTimeMinutes: 8 * 60 + 30,
            dayScope: .workdays,
            createdAt: now,
            updatedAt: now
        )
    }
    let activeConfig = WifiScheduleConfig(
        workdays: [1, 2, 3, 4, 5],
        rules: rules,
        allowedSSIDs: ["Company-Office-5G"]
    )
    let activeSnap = WifiScheduleEngine.buildSnapshot(config: activeConfig, hardware: connectedHw, now: now, calendar: cal)
    let activePopover = WifiSchedulePresenter.popoverDocument(
        config: activeConfig,
        hardware: connectedHw,
        snapshot: activeSnap,
        locale: .zhHans,
        now: now,
        calendar: cal
    )
    let activeBlocks = try #require(activePopover["blocks"] as? [[String: Any]])
    #expect(activeBlocks.contains { ($0["id"] as? String) == "wifi-schedule-popover-kpis" } == true)
    let controls = try #require(activeBlocks.first { ($0["id"] as? String) == "wifi-schedule-popover-controls" })
    let controlItems = try #require(controls["items"] as? [[String: Any]])
    #expect(controlItems.count <= 3)
    #expect(controlItems.contains { ($0["id"] as? String) == "add-current-wifi" } == false)

    let activeScope = try #require(activeBlocks.first { ($0["id"] as? String) == "wifi-schedule-popover-wifi-scope" })
    let activeScopeRows = try #require(activeScope["rows"] as? [[String: Any]])
    #expect((activeScopeRows[0]["badge"] as? String) == "已命中")
    #expect(((activeScopeRows[0]["action"] as? [String: Any])?["id"] as? String) == "remove-current-wifi")

    let rulesBlock = try #require(activeBlocks.first { ($0["id"] as? String) == "wifi-schedule-popover-rules" })
    #expect((rulesBlock["title"] as? String) == "定时规则（前 3/4）")
    let ruleRows = try #require(rulesBlock["rows"] as? [[String: Any]])
    #expect(ruleRows.count == 3)
    #expect((ruleRows[0]["value"] as? String)?.contains("–") == true)

    // 3. Top menu bar payload: concise standardText without redundant "Wi-Fi " prefix + manual override support
    let barNormal = WifiSchedulePresenter.menuBarPayload(
        config: activeConfig,
        hardware: connectedHw,
        snapshot: activeSnap,
        locale: .zhHans,
        now: now,
        calendar: cal
    )
    #expect((barNormal["standardText"] as? String)?.hasSuffix("断网") == true)
    #expect((barNormal["standardText"] as? String)?.contains("Wi-Fi") == false)

    // Manual override during active offline interval surfaces "手动接管" in menu bar
    let nightTime = makeDate(2026, 12, 7, 22, 45, calendar: cal)
    let nightRule = WifiScheduleRule(
        id: "night",
        name: "下班断网",
        offTimeMinutes: 22 * 60 + 30,
        onTimeMinutes: 8 * 60 + 30,
        dayScope: .workdays,
        createdAt: now,
        updatedAt: now
    )
    var nightConfig = WifiScheduleConfig(workdays: [1, 2, 3, 4, 5], rules: [nightRule])
    let offKey = WifiScheduleEngine.eventKey(ruleID: "night", action: .turnOff, dateKey: "2026-12-07", minuteOfDay: 22 * 60 + 30)
    nightConfig.firedEventKeys[offKey] = makeDate(2026, 12, 7, 22, 30, calendar: cal)
    let nightSnap = WifiScheduleEngine.buildSnapshot(config: nightConfig, hardware: connectedHw, now: nightTime, calendar: cal)
    #expect(nightSnap.isManualOverride == true)
    let barOverride = WifiSchedulePresenter.menuBarPayload(
        config: nightConfig,
        hardware: connectedHw,
        snapshot: nightSnap,
        locale: .zhHans,
        now: nightTime,
        calendar: cal
    )
    #expect((barOverride["standardText"] as? String) == "手动接管")
    #expect((barOverride["compactText"] as? String) == "接管")
}

// MARK: - Visual Invariant Helpers

private func countPrimaryActions(inPageDocument doc: [String: Any]) -> Int {
    var count = 0
    if let headerActions = doc["headerActions"] as? [[String: Any]] {
        count += headerActions.filter { ($0["style"] as? String) == "primary" }.count
    }
    if let blocks = doc["blocks"] as? [[String: Any]] {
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

private func containsAnyForm(in object: Any) -> Bool {
    if let dict = object as? [String: Any] {
        if dict["form"] != nil { return true }
        return dict.values.contains { containsAnyForm(in: $0) }
    }
    if let array = object as? [Any] {
        return array.contains { containsAnyForm(in: $0) }
    }
    return false
}
