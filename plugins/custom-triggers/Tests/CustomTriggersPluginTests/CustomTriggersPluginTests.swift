import CustomTriggersCore
import Foundation
import XCTest

final class CustomTriggersPluginTests: XCTestCase {
    private var fixedCalendar: Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 8 * 3600)!
        return cal
    }

    private func makeDate(year: Int, month: Int, day: Int, hour: Int, minute: Int, second: Int = 0) -> Date {
        let comps = DateComponents(
            calendar: fixedCalendar,
            timeZone: fixedCalendar.timeZone,
            year: year,
            month: month,
            day: day,
            hour: hour,
            minute: minute,
            second: second
        )
        return fixedCalendar.date(from: comps)!
    }

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("aibro-custom-triggers-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    // MARK: - Helpers & Parsers

    func testPathNormalizationAndAbbreviation() {
        let home = "/Users/tester"
        XCTAssertEqual(
            TriggerPathHelper.normalizePath("  '~/Documents/backup.sh'  ", homeDirectory: home),
            .success("/Users/tester/Documents/backup.sh")
        )
        XCTAssertEqual(
            TriggerPathHelper.normalizePath("\"/Users/tester/Desktop/每日同步.py\"", homeDirectory: home),
            .success("/Users/tester/Desktop/每日同步.py")
        )
        XCTAssertEqual(
            TriggerPathHelper.abbreviateHome("/Users/tester/Documents/backup.sh", homeDirectory: home),
            "~/Documents/backup.sh"
        )
        XCTAssertEqual(
            TriggerPathHelper.abbreviateHome("/opt/scripts/run.sh", homeDirectory: home),
            "/opt/scripts/run.sh"
        )
        if case .failure(.emptyPath) = TriggerPathHelper.normalizePath("   ", homeDirectory: home) {
            // expected
        } else {
            XCTFail("Expected emptyPath failure")
        }

        XCTAssertEqual(
            TriggerPathHelper.parentFolderLabel(for: "/Users/tester/Desktop/foo.sh", homeDirectory: home, locale: .zhHans),
            "桌面"
        )
        XCTAssertEqual(
            TriggerPathHelper.parentFolderLabel(for: "/Users/tester/Documents/bar.py", homeDirectory: home, locale: .en),
            "Documents"
        )
        XCTAssertEqual(TriggerPathHelper.nonScriptExtensionIfDisallowed(for: "/Users/tester/Desktop/shot.PNG"), "png")
        XCTAssertNil(TriggerPathHelper.nonScriptExtensionIfDisallowed(for: "/Users/tester/Desktop/deploy.sh"))
    }

    func testArgumentTokenizerAndOutputSanitizer() {
        XCTAssertEqual(
            TriggerArgumentParser.tokenize("--env prod \"my folder/file.txt\" 'a b' foo\\ bar"),
            .success(["--env", "prod", "my folder/file.txt", "a b", "foo bar"])
        )
        if case .failure(.invalidArguments) = TriggerArgumentParser.tokenize("--flag \"unclosed") {
            // expected
        } else {
            XCTFail("Expected invalidArguments for unclosed quote")
        }

        let rawOutput = "line 1\n\u{1B}[32mSynced 18 files cleanly\u{1B}[0m\n   \n"
        XCTAssertEqual(TriggerOutputSanitizer.summarize(rawOutput), "Synced 18 files cleanly")
    }

    func testTimeIntervalAndWeekdayParsing() {
        XCTAssertEqual(TriggerTimeHelper.parseClockMinutes("09:00"), 540)
        XCTAssertEqual(TriggerTimeHelper.parseClockMinutes("9：30"), 570)
        XCTAssertEqual(TriggerTimeHelper.parseClockMinutes("2145"), 21 * 60 + 45)
        XCTAssertNil(TriggerTimeHelper.parseClockMinutes("25:00"))

        XCTAssertEqual(TriggerTimeHelper.parseIntervalMinutes("30"), 30)
        XCTAssertEqual(TriggerTimeHelper.parseIntervalMinutes("45m"), 45)
        XCTAssertEqual(TriggerTimeHelper.parseIntervalMinutes("1.5h"), 90)
        XCTAssertEqual(TriggerTimeHelper.parseIntervalMinutes("2小时"), 120)
        XCTAssertEqual(TriggerTimeHelper.parseIntervalMinutes("1d"), 1440)
        XCTAssertNil(TriggerTimeHelper.parseIntervalMinutes("0m"))
        XCTAssertNil(TriggerTimeHelper.parseIntervalMinutes("25h"))

        XCTAssertEqual(TriggerWeekdays.parse("1,3,5"), [1, 3, 5])
        XCTAssertEqual(TriggerWeekdays.parse("周一、三、五"), [1, 3, 5])
        XCTAssertEqual(TriggerWeekdays.parse("Mon-Fri"), [1, 2, 3, 4, 5])
    }

    // MARK: - Command Resolution

    func testAutoCommandResolutionRespectsShebangAndExtensionWithoutChmodX() {
        let finder: (String) -> String? = { name in
            name == "python3" ? "/opt/homebrew/bin/python3" : nil
        }

        let shebangRes = ProcessGroupScriptRunner.buildCommand(
            scriptPath: "/Users/demo/Desktop/sync_tool",
            runMode: .auto,
            userArguments: ["--fast"],
            workingDirectory: "/Users/demo/Desktop",
            isExecutable: false,
            firstLine: "#!/usr/bin/env python3",
            executableFinder: finder,
            locale: .zhHans
        )
        XCTAssertEqual(
            shebangRes,
            .success(ResolvedScriptCommand(
                executablePath: "/opt/homebrew/bin/python3",
                arguments: ["/Users/demo/Desktop/sync_tool", "--fast"],
                workingDirectory: "/Users/demo/Desktop"
            ))
        )

        let pyRes = ProcessGroupScriptRunner.buildCommand(
            scriptPath: "/Users/demo/Documents/clean.py",
            runMode: .auto,
            userArguments: [],
            workingDirectory: "/Users/demo/Documents",
            isExecutable: false,
            firstLine: "print('hi')",
            executableFinder: finder,
            locale: .en
        )
        XCTAssertEqual(
            pyRes,
            .success(ResolvedScriptCommand(
                executablePath: "/opt/homebrew/bin/python3",
                arguments: ["/Users/demo/Documents/clean.py"],
                workingDirectory: "/Users/demo/Documents"
            ))
        )

        let directFail = ProcessGroupScriptRunner.buildCommand(
            scriptPath: "/Users/demo/Documents/no_x.sh",
            runMode: .direct,
            userArguments: [],
            workingDirectory: "/Users/demo/Documents",
            isExecutable: false,
            firstLine: "#!/bin/sh",
            executableFinder: finder,
            locale: .zhHans
        )
        if case .failure(let err) = directFail {
            XCTAssertEqual(err.outcome, .launchError)
        } else {
            XCTFail("Direct mode must fail clearly when executable bit is missing")
        }

        let binaryFail = ProcessGroupScriptRunner.buildCommand(
            scriptPath: "/Users/demo/Desktop/rawfile",
            runMode: .auto,
            userArguments: [],
            workingDirectory: "/Users/demo/Desktop",
            isExecutable: false,
            isBinary: true,
            firstLine: nil,
            executableFinder: finder,
            locale: .zhHans
        )
        if case .failure(let err) = binaryFail {
            XCTAssertEqual(err.outcome, .launchError)
        } else {
            XCTFail("Non-executable binary file must not be handed to zsh")
        }
    }

    // MARK: - Schedule Engine

    func testDailyScheduleFiresOnceAndSkipsMissedSleepWindow() {
        let updatedAt = makeDate(year: 2026, month: 12, day: 7, hour: 8, minute: 0) // Monday 08:00
        let script = CustomScriptTrigger(
            id: "s1",
            name: "每日备份",
            scriptPath: "/tmp/backup.sh",
            schedule: TriggerSchedule(kind: .daily, enabled: true, timeMinutes: 9 * 60, updatedAt: updatedAt)
        )
        var config = CustomTriggersConfig(scripts: [script], lastTickAt: makeDate(year: 2026, month: 12, day: 7, hour: 8, minute: 59))

        // 09:00:15 -> within 120s grace window, fires once
        let fireTime = makeDate(year: 2026, month: 12, day: 7, hour: 9, minute: 0, second: 15)
        let eval1 = TriggerScheduleEngine.evaluateTick(config: config, now: fireTime, calendar: fixedCalendar)
        XCTAssertEqual(eval1.eventsToRun.map(\.scriptID), ["s1"])
        XCTAssertTrue(eval1.missedEvents.isEmpty)
        XCTAssertEqual(eval1.slotKeysToMarkFired.count, 1)

        // Marking slot fired prevents duplicate trigger at 09:00:40
        for key in eval1.slotKeysToMarkFired {
            config.firedSlots[key] = fireTime
        }
        let eval2 = TriggerScheduleEngine.evaluateTick(
            config: config,
            now: makeDate(year: 2026, month: 12, day: 7, hour: 9, minute: 0, second: 40),
            calendar: fixedCalendar
        )
        XCTAssertTrue(eval2.eventsToRun.isEmpty)

        // Next day wake up at 09:15 (15m late > 120s grace) -> marked missedDuringSleep, not fired late
        config.lastTickAt = makeDate(year: 2026, month: 12, day: 8, hour: 8, minute: 50)
        let lateWake = makeDate(year: 2026, month: 12, day: 8, hour: 9, minute: 15)
        let evalLate = TriggerScheduleEngine.evaluateTick(config: config, now: lateWake, calendar: fixedCalendar)
        XCTAssertTrue(evalLate.eventsToRun.isEmpty)
        XCTAssertEqual(evalLate.missedEvents.map(\.scriptID), ["s1"])
    }

    func testWorkdaysAndIntervalSchedules() {
        // 2026-12-12 is Saturday; next workday is Monday 2026-12-14 09:30
        let sat = makeDate(year: 2026, month: 12, day: 12, hour: 8, minute: 0)
        let workdayScript = CustomScriptTrigger(
            id: "w1",
            name: "工作日汇报",
            scriptPath: "/tmp/report.sh",
            schedule: TriggerSchedule(kind: .workdays, enabled: true, timeMinutes: 9 * 60 + 30, updatedAt: sat)
        )
        let nextWorkday = TriggerScheduleEngine.nextScheduledDate(
            for: workdayScript,
            firedSlots: [:],
            now: sat,
            calendar: fixedCalendar
        )
        XCTAssertEqual(nextWorkday, makeDate(year: 2026, month: 12, day: 14, hour: 9, minute: 30))

        // Interval every 30m
        let start = makeDate(year: 2026, month: 12, day: 7, hour: 10, minute: 0)
        let intervalScript = CustomScriptTrigger(
            id: "i1",
            name: "每半小时同步",
            scriptPath: "/tmp/sync.sh",
            schedule: TriggerSchedule(kind: .interval, enabled: true, intervalMinutes: 30, updatedAt: start)
        )
        let cfg = CustomTriggersConfig(scripts: [intervalScript])
        let beforeDue = TriggerScheduleEngine.evaluateTick(
            config: cfg,
            now: makeDate(year: 2026, month: 12, day: 7, hour: 10, minute: 29),
            calendar: fixedCalendar
        )
        XCTAssertTrue(beforeDue.eventsToRun.isEmpty)

        let atDue = TriggerScheduleEngine.evaluateTick(
            config: cfg,
            now: makeDate(year: 2026, month: 12, day: 7, hour: 10, minute: 30),
            calendar: fixedCalendar
        )
        XCTAssertEqual(atDue.eventsToRun.map(\.scriptID), ["i1"])
        XCTAssertEqual(atDue.intervalScriptIDsTriggered, ["i1"])
    }

    // MARK: - Real Process Group Runner Tests

    func testRealScriptExecutionWithoutExecutableBitCapturesArgsCwdAndOutput() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let scriptURL = dir.appendingPathComponent("hello sync.sh")
        // Intentionally NO chmod +x (0o644) to verify Auto Detect handles scattered non-executable scripts.
        let body = """
        #!/bin/sh
        echo "CWD=$(pwd)"
        echo "ARG1=$1 ARG2=$2"
        """
        try Data(body.utf8).write(to: scriptURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: scriptURL.path)

        let script = CustomScriptTrigger(
            id: "run1",
            name: "Hello Sync",
            scriptPath: scriptURL.path,
            runMode: .auto,
            arguments: "alpha \"beta gamma\"",
            workingDirectoryMode: .scriptDir,
            timeoutSeconds: 10
        )

        let runner = ProcessGroupScriptRunner()
        let exp = expectation(description: "script completed")
        let box = ResultBox()
        _ = runner.start(script: script, locale: .zhHans) { result in
            box.set(result)
            exp.fulfill()
        }
        wait(for: [exp], timeout: 5)

        let res = try XCTUnwrap(box.get())
        XCTAssertEqual(res.outcome, .succeeded)
        XCTAssertEqual(res.exitCode, 0)
        XCTAssertEqual(res.outputSummary, "ARG1=alpha ARG2=beta gamma")
    }

    func testRealScriptFailureStopAndTimeout() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        // 1. Failing script
        let failURL = dir.appendingPathComponent("fail.sh")
        try Data("echo 'disk full' >&2\nexit 7\n".utf8).write(to: failURL)
        let runner = ProcessGroupScriptRunner()

        let failExp = expectation(description: "fail completed")
        let failBox = ResultBox()
        _ = runner.start(
            script: CustomScriptTrigger(id: "f1", scriptPath: failURL.path, timeoutSeconds: 10),
            locale: .zhHans
        ) { res in
            failBox.set(res)
            failExp.fulfill()
        }
        wait(for: [failExp], timeout: 5)
        let failRes = try XCTUnwrap(failBox.get())
        XCTAssertEqual(failRes.outcome, .failed)
        XCTAssertEqual(failRes.exitCode, 7)
        XCTAssertEqual(failRes.outputSummary, "disk full")

        // 2. Stoppable long-running script
        let sleepURL = dir.appendingPathComponent("slow.sh")
        try Data("sleep 30\n".utf8).write(to: sleepURL)
        let stopExp = expectation(description: "stopped")
        let stopBox = ResultBox()
        let handle = runner.start(
            script: CustomScriptTrigger(id: "sl1", scriptPath: sleepURL.path, timeoutSeconds: 30),
            locale: .zhHans
        ) { res in
            stopBox.set(res)
            stopExp.fulfill()
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.15) {
            handle.stop()
        }
        wait(for: [stopExp], timeout: 5)
        XCTAssertEqual(stopBox.get()?.outcome, .stopped)

        // 3. Timed-out script
        let timeoutExp = expectation(description: "timed out")
        let timeoutBox = ResultBox()
        _ = runner.start(
            script: CustomScriptTrigger(id: "to1", scriptPath: sleepURL.path, timeoutSeconds: 1),
            locale: .zhHans
        ) { res in
            timeoutBox.set(res)
            timeoutExp.fulfill()
        }
        wait(for: [timeoutExp], timeout: 5)
        XCTAssertEqual(timeoutBox.get()?.outcome, .timedOut)

        // 4. Missing file
        let missingExp = expectation(description: "missing")
        let missingBox = ResultBox()
        _ = runner.start(
            script: CustomScriptTrigger(id: "m1", scriptPath: dir.appendingPathComponent("nope.sh").path),
            locale: .zhHans
        ) { res in
            missingBox.set(res)
            missingExp.fulfill()
        }
        wait(for: [missingExp], timeout: 5)
        XCTAssertEqual(missingBox.get()?.outcome, .missingFile)
    }

    // MARK: - End-to-End JSON-RPC Server Tests

    func testServerFilePickerEnrollmentTriggerScheduleBilingualAndSafeRemove() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let dataDir = dir.appendingPathComponent("data", isDirectory: true)
        let docScript = dir.appendingPathComponent("backup.sh")
        let desktopScript = dir.appendingPathComponent("clean.py")
        try Data("echo 'backed up'\n".utf8).write(to: docScript)
        try Data("print('cleaned')\n".utf8).write(to: desktopScript)

        let fakeRunner = StubScriptRunner()
        let recorder = MessageRecorder()
        let server = TriggerServer(
            calendar: fixedCalendar,
            homeDirectory: dir.path,
            runner: fakeRunner,
            writer: { msg in recorder.append(msg) },
            enableTimers: false
        )

        let t0 = makeDate(year: 2026, month: 12, day: 7, hour: 10, minute: 0)
        // 1. Handshake with ui.filePicker capability
        server.handleMessageSync([
            "jsonrpc": "2.0",
            "id": "h1",
            "method": "plugin.handshake",
            "params": [
                "protocolVersion": 1,
                "hostVersion": "1.3.6",
                "locale": "zh-Hans",
                "pluginID": TriggerPresenter.pluginID,
                "dataDirectory": dataDir.path,
                "hostCapabilities": ["design.hostFirst.v1", "ui.form", "ui.filePicker"],
            ],
        ], now: t0)

        let handshakeResp = recorder.first(id: "h1")
        let handshakeResult = handshakeResp?["result"] as? [String: Any]
        XCTAssertEqual(handshakeResult?["protocolVersion"] as? Int, 1)
        XCTAssertEqual(handshakeResult?["pluginID"] as? String, TriggerPresenter.pluginID)

        // 2. Empty state page uses filePicker primary action, has zero manual-entry header action, and omits dead KPI cards
        server.handleMessageSync(["jsonrpc": "2.0", "id": "p0", "method": "page.render", "params": [:]], now: t0)
        let page0 = recorder.first(id: "p0")?["result"] as? [String: Any]
        let headers0 = page0?["headerActions"] as? [[String: Any]] ?? []
        XCTAssertTrue(headers0.isEmpty, "Empty state with ui.filePicker must not show a manual-entry header button")
        let blocks0 = page0?["blocks"] as? [[String: Any]] ?? []
        XCTAssertEqual(blocks0.count, 1)
        XCTAssertEqual(blocks0.first?["type"] as? String, "empty")
        let emptyAction = blocks0.first?["action"] as? [String: Any]
        let emptyPicker = emptyAction?["filePicker"] as? [String: Any]
        XCTAssertNotNil(emptyPicker)
        XCTAssertEqual(emptyPicker?["prompt"] as? String, "打开")

        // 3. Batch enroll via import-files (with a duplicate to test dedupe)
        server.handleMessageSync([
            "jsonrpc": "2.0",
            "id": "a1",
            "method": "page.action",
            "params": [
                "actionId": "import-files",
                "payload": [
                    "paths": [docScript.path, desktopScript.path, docScript.path],
                ],
            ],
        ], now: t0)

        let cfgAfterEnroll = server.currentConfigSnapshot()
        XCTAssertEqual(cfgAfterEnroll.scripts.count, 2)
        let firstID = cfgAfterEnroll.scripts[0].id

        // Active page has only the single Finder filePicker header action (no manual path entry button)
        let page1 = recorder.first(id: "a1")?["result"] as? [String: Any]
        let headers1 = page1?["headerActions"] as? [[String: Any]] ?? []
        XCTAssertEqual(headers1.count, 1)
        XCTAssertEqual(headers1.first?["id"] as? String, "import-files")
        XCTAssertNotNil(headers1.first?["filePicker"])

        // Verify persisted triggers.json exists
        XCTAssertTrue(FileManager.default.fileExists(atPath: dataDir.appendingPathComponent("triggers.json").path))

        // 4. Configure daily 11:00 schedule
        server.handleMessageSync([
            "jsonrpc": "2.0",
            "id": "s1",
            "method": "page.action",
            "params": [
                "actionId": "edit-schedule-\(firstID)",
                "payload": [
                    "scriptId": firstID,
                    "values": [
                        "scheduleKind": "daily",
                        "scheduleTime": "11:00",
                        "scheduleEnabled": true,
                    ],
                ],
            ],
        ], now: t0)
        XCTAssertEqual(server.currentConfigSnapshot().scripts[0].schedule.kind, .daily)
        XCTAssertEqual(server.currentConfigSnapshot().scripts[0].schedule.timeMinutes, 660)

        // 5. Trigger manually from menu bar popover -> immediately enters activeRuns + popover shows "进行中" & "停止"
        server.handleMessageSync([
            "jsonrpc": "2.0",
            "id": "r1",
            "method": "page.action",
            "params": [
                "actionId": "run-\(firstID)",
                "payload": ["scriptId": firstID],
            ],
        ], now: t0)
        XCTAssertNotNil(server.currentActiveRunsSnapshot()[firstID])

        server.handleMessageSync(["jsonrpc": "2.0", "id": "pop1", "method": "popover.render", "params": [:]], now: t0)
        let pop1 = recorder.first(id: "pop1")?["result"] as? [String: Any]
        let popBlocks = pop1?["blocks"] as? [[String: Any]] ?? []
        let popList = popBlocks.first { ($0["id"] as? String) == "custom-triggers-popover-list" }
        let popRows = popList?["rows"] as? [[String: Any]] ?? []
        XCTAssertEqual(popRows.first?["badge"] as? String, "进行中")
        XCTAssertEqual((popRows.first?["action"] as? [String: Any])?["id"] as? String, "stop-\(firstID)")

        // Complete the stub run and verify log & state update
        fakeRunner.completeLatest(with: ScriptExecutionResult(outcome: .succeeded, exitCode: 0, durationSeconds: 0.4, outputSummary: "backed up"))
        let finishWait = expectation(description: "wait finish")
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.15) { finishWait.fulfill() }
        wait(for: [finishWait], timeout: 2)
        XCTAssertNil(server.currentActiveRunsSnapshot()[firstID])
        XCTAssertEqual(server.currentConfigSnapshot().scripts[0].lastOutcome, .succeeded)
        XCTAssertEqual(server.currentConfigSnapshot().logs.first?.outputSummary, "backed up")

        // 6. Bilingual switch to English
        server.handleMessageSync([
            "jsonrpc": "2.0",
            "method": "plugin.localeChanged",
            "params": ["locale": "en"],
        ], now: t0)
        server.handleMessageSync(["jsonrpc": "2.0", "id": "pEn", "method": "page.render", "params": [:]], now: t0)
        let pageEn = recorder.first(id: "pEn")?["result"] as? [String: Any]
        XCTAssertEqual(pageEn?["title"] as? String, "Custom Triggers")

        // 7. Relink a moved/missing script via Finder filePicker
        let movedScript = dir.appendingPathComponent("backup-moved.sh")
        try Data("echo 'moved'\n".utf8).write(to: movedScript)
        server.handleMessageSync([
            "jsonrpc": "2.0",
            "id": "rl1",
            "method": "page.action",
            "params": [
                "actionId": "relink-\(firstID)",
                "payload": [
                    "scriptId": firstID,
                    "paths": [movedScript.path],
                ],
            ],
        ], now: t0)
        XCTAssertEqual(server.currentConfigSnapshot().scripts[0].scriptPath, movedScript.path)

        // 8. Remove from list NEVER deletes the original file on disk
        server.handleMessageSync([
            "jsonrpc": "2.0",
            "id": "rm1",
            "method": "page.action",
            "params": [
                "actionId": "edit-script-\(firstID)",
                "payload": [
                    "scriptId": firstID,
                    "values": [
                        "scriptPath": movedScript.path,
                        "removeScript": true,
                    ],
                ],
            ],
        ], now: t0)
        XCTAssertEqual(server.currentConfigSnapshot().scripts.count, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: movedScript.path))
    }

    func testOlderHostWithoutFilePickerCapabilityFallsBackToTextForm() {
        let recorder = MessageRecorder()
        let server = TriggerServer(
            calendar: fixedCalendar,
            runner: StubScriptRunner(),
            writer: { msg in recorder.append(msg) },
            enableTimers: false
        )

        let t0 = makeDate(year: 2026, month: 12, day: 7, hour: 10, minute: 0)
        server.handleMessageSync([
            "jsonrpc": "2.0",
            "id": "hOld",
            "method": "plugin.handshake",
            "params": [
                "protocolVersion": 1,
                "hostVersion": "1.3.6",
                "locale": "zh-Hans",
                "pluginID": TriggerPresenter.pluginID,
                "hostCapabilities": ["design.hostFirst.v1", "ui.form"],
            ],
        ], now: t0)

        server.handleMessageSync(["jsonrpc": "2.0", "id": "pOld", "method": "page.render", "params": [:]], now: t0)
        let pageOld = recorder.first(id: "pOld")?["result"] as? [String: Any]
        let blocks = pageOld?["blocks"] as? [[String: Any]] ?? []
        let emptyAction = blocks.first?["action"] as? [String: Any]
        XCTAssertNil(emptyAction?["filePicker"])
        let form = emptyAction?["form"] as? [String: Any]
        let fields = form?["fields"] as? [[String: Any]] ?? []
        let pathField = fields.first { ($0["key"] as? String) == "scriptPath" }
        XCTAssertEqual(pathField?["kind"] as? String, "text")
    }
}

private final class MessageRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var messages: [[String: Any]] = []

    func append(_ message: [String: Any]) {
        lock.withLock { messages.append(message) }
    }

    func first(id: String) -> [String: Any]? {
        lock.withLock { messages.first { ($0["id"] as? String) == id } }
    }
}

private final class ResultBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: ScriptExecutionResult?
    func set(_ result: ScriptExecutionResult) { lock.withLock { value = result } }
    func get() -> ScriptExecutionResult? { lock.withLock { value } }
}

private final class StubScriptRunner: ScriptRunning, @unchecked Sendable {
    private let lock = NSLock()
    private var completions: [@Sendable (ScriptExecutionResult) -> Void] = []

    func start(
        script: CustomScriptTrigger,
        locale: TriggerLocale,
        onComplete: @escaping @Sendable (ScriptExecutionResult) -> Void
    ) -> any ScriptRunHandle {
        lock.withLock { completions.append(onComplete) }
        return StubHandle { [weak self] in
            self?.completeLatest(with: ScriptExecutionResult(outcome: .stopped, exitCode: nil, durationSeconds: 0.1))
        }
    }

    func completeLatest(with result: ScriptExecutionResult) {
        let cb: (@Sendable (ScriptExecutionResult) -> Void)? = lock.withLock {
            guard !completions.isEmpty else { return nil }
            return completions.removeLast()
        }
        cb?(result)
    }

    private struct StubHandle: ScriptRunHandle {
        let onStop: @Sendable () -> Void
        func stop() { onStop() }
    }
}
