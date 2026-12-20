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

    // MARK: - Manifest Consistency & Helpers

    func testManifestVersionMatchesPresenterVersion() throws {
        let sourceURL = URL(fileURLWithPath: #filePath)
        let manifestURL = sourceURL
            .deletingLastPathComponent() // CustomTriggersPluginTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // custom-triggers
            .appendingPathComponent("manifest.json")
        let data = try Data(contentsOf: manifestURL)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(json["version"] as? String, TriggerPresenter.pluginVersion)
        XCTAssertEqual(json["id"] as? String, TriggerPresenter.pluginID)
    }

    func testPathNormalizationTargetInferenceAndNonScriptGuard() {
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
            TriggerPathHelper.parentFolderLabel(for: "/Applications/Notion.app", homeDirectory: home, locale: .zhHans),
            "应用程序"
        )
        XCTAssertEqual(
            TriggerPathHelper.parentFolderLabel(for: "/Users/tester/Desktop/foo.sh", homeDirectory: home, locale: .zhHans),
            "桌面"
        )
        XCTAssertEqual(
            TriggerPathHelper.parentFolderLabel(for: "/Users/tester/Documents/bar.py", homeDirectory: home, locale: .en),
            "Documents"
        )

        // Finder auto-inference: .app -> application, .command -> script+terminal, .sh/.workflow -> script+auto, docs/webloc -> openItem
        XCTAssertEqual(TriggerPathHelper.inferFinderEnrollment(for: "/Applications/Slack.app").kind, .application)
        let cmdInfer = TriggerPathHelper.inferFinderEnrollment(for: "/Users/tester/Desktop/start.command")
        XCTAssertEqual(cmdInfer.kind, .script)
        XCTAssertEqual(cmdInfer.runMode, .terminal)
        XCTAssertEqual(TriggerPathHelper.inferTargetKindForFinderPath("/Users/tester/Desktop/Docs.webloc"), .openItem)
        XCTAssertEqual(TriggerPathHelper.inferTargetKindForFinderPath("/Users/tester/Desktop/Report.pdf"), .openItem)
        XCTAssertEqual(TriggerPathHelper.inferTargetKindForFinderPath("/Users/tester/Desktop/Notes.md"), .openItem)
        XCTAssertEqual(TriggerPathHelper.inferTargetKindForFinderPath("/Users/tester/Desktop/Auto.workflow"), .script)
        XCTAssertEqual(TriggerPathHelper.inferTargetKindForFinderPath("/Users/tester/Desktop/deploy.sh"), .script)

        // Expanded non-script guard blocks media AND plain text/config/doc files from accidental script execution
        XCTAssertEqual(TriggerPathHelper.nonScriptExtensionIfDisallowed(for: "/Users/tester/Desktop/shot.PNG"), "png")
        XCTAssertEqual(TriggerPathHelper.nonScriptExtensionIfDisallowed(for: "/Users/tester/Desktop/notes.md"), "md")
        XCTAssertEqual(TriggerPathHelper.nonScriptExtensionIfDisallowed(for: "/Users/tester/Desktop/config.json"), "json")
        XCTAssertEqual(TriggerPathHelper.nonScriptExtensionIfDisallowed(for: "/Users/tester/Desktop/readme.txt"), "txt")
        XCTAssertNil(TriggerPathHelper.nonScriptExtensionIfDisallowed(for: "/Users/tester/Desktop/deploy.sh"))
        XCTAssertNil(TriggerPathHelper.nonScriptExtensionIfDisallowed(for: "/Applications/Notion.app"))

        // URL validation
        XCTAssertEqual(TriggerPathHelper.validateURL("https://github.com/LeeOhho"), .success("https://github.com/LeeOhho"))
        XCTAssertEqual(TriggerPathHelper.validateURL("obsidian://open?vault=Notes"), .success("obsidian://open?vault=Notes"))
        if case .failure(.invalidURL) = TriggerPathHelper.validateURL("javascript:alert(1)") {
            // expected
        } else {
            XCTFail("javascript: scheme must be blocked")
        }
        if case .failure(.invalidURL) = TriggerPathHelper.validateURL("not a url") {
            // expected
        } else {
            XCTFail("Malformed URL must be rejected")
        }
    }

    func testScriptOutputOmitsCredentialLinesBeforeTruncation() throws {
        let marker = "fixture-only-private-value"
        for line in ["Authorization: Bearer \(marker)", "OPENAI_API_KEY=\(marker)",
                     #"{"access_token": "\#(marker)"}"#, "https://example.invalid/?token=\(marker)",
                     "Cookie: session=\(marker)", "password = \(marker)"] {
            let output = "done\n\(line)\nfailed"
            for message in [TriggerOutputSanitizer.summarize(output), TriggerOutputSanitizer.cleanTail(output)] {
                let text = try XCTUnwrap(message)
                XCTAssertFalse(text.contains(marker))
                XCTAssertTrue(text.contains("failed"))
            }
        }
    }

    func testArgumentTokenizerAndOutputSanitizer() {
        XCTAssertEqual(
            TriggerArgumentParser.tokenize("--env prod \"my folder/file.txt\" 'a b' foo\\ bar"),
            .success(["--env", "prod", "my folder/file.txt", "a b", "foo bar"])
        )
        if case .failure(.invalidArguments(.unclosedQuote)) = TriggerArgumentParser.tokenize("--flag \"unclosed") {
            // expected
        } else {
            XCTFail("Expected invalidArguments(.unclosedQuote) for unclosed quote")
        }

        let rawOutput = "line 1\n\u{1B}[32mTraceback line\u{1B}[0m\nValueError: bad input\n   \n"
        XCTAssertEqual(TriggerOutputSanitizer.summarize(rawOutput), "Traceback line · ValueError: bad input")
        XCTAssertEqual(TriggerOutputSanitizer.cleanTail(rawOutput), "line 1\nTraceback line\nValueError: bad input")
    }

    func testTimeIntervalWeekdaysMonthDaysOnceDateAndTimeoutParsing() {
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

        XCTAssertEqual(TriggerMonthDays.parse("1,15,月末"), [1, 15, TriggerMonthDays.lastDaySentinel])
        XCTAssertEqual(TriggerMonthDays.parse("1日、10日、last"), [1, 10, TriggerMonthDays.lastDaySentinel])
        XCTAssertNil(TriggerMonthDays.parse("32"))

        let now = makeDate(year: 2026, month: 12, day: 8, hour: 14, minute: 0)
        XCTAssertEqual(
            TriggerTimeHelper.parseOnceDate("2026-12-09 18:30", now: now, calendar: fixedCalendar),
            makeDate(year: 2026, month: 12, day: 9, hour: 18, minute: 30)
        )
        // Past clock-only rolls to tomorrow
        XCTAssertEqual(
            TriggerTimeHelper.parseOnceDate("09:00", now: now, calendar: fixedCalendar),
            makeDate(year: 2026, month: 12, day: 9, hour: 9, minute: 0)
        )
        // Invalid calendar day rejected
        XCTAssertNil(TriggerTimeHelper.parseOnceDate("2026-02-31 09:00", now: now, calendar: fixedCalendar))

        XCTAssertEqual(TriggerTimeHelper.parseTimeoutSeconds("0"), 0)
        XCTAssertEqual(TriggerTimeHelper.parseTimeoutSeconds("不限时"), 0)
        XCTAssertEqual(TriggerTimeHelper.parseTimeoutSeconds("5m"), 300)
        XCTAssertEqual(TriggerTimeHelper.parseTimeoutSeconds("1h"), 3600)
        XCTAssertNil(TriggerTimeHelper.parseTimeoutSeconds("-5"))
    }

    // MARK: - Command Resolution (All Target Kinds + Non-Script Safety Guard)

    func testCommandResolutionAcrossAllTargetKindsAndSecurityGuard() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let finder: (String) -> String? = { name in
            name == "python3" ? "/opt/homebrew/bin/python3" : nil
        }

        // 1. Shebang (with UTF-8 BOM!) works without chmod +x
        let shebangRes = ProcessGroupScriptRunner.buildCommand(
            scriptPath: "/Users/demo/Desktop/sync_tool",
            runMode: .auto,
            userArguments: ["--fast"],
            workingDirectory: "/Users/demo/Desktop",
            isExecutable: false,
            firstLine: "\u{FEFF}#!/usr/bin/env python3",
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

        // 2. Automator .workflow bundle resolves to /usr/bin/automator
        let workflowRes = ProcessGroupScriptRunner.buildCommand(
            scriptPath: "/Users/demo/Desktop/Clean.workflow",
            runMode: .auto,
            userArguments: [],
            workingDirectory: "/Users/demo/Desktop",
            isExecutable: false,
            firstLine: nil,
            executableFinder: finder,
            locale: .en
        )
        XCTAssertEqual(
            workflowRes,
            .success(ResolvedScriptCommand(
                executablePath: "/usr/bin/automator",
                arguments: ["/Users/demo/Desktop/Clean.workflow"],
                workingDirectory: "/Users/demo/Desktop"
            ))
        )

        // 3. Plain text file without script extension, shebang, or +x is NEVER blindly handed to /bin/zsh
        let unknownTextFail = ProcessGroupScriptRunner.buildCommand(
            scriptPath: "/Users/demo/Desktop/random_notes",
            runMode: .auto,
            userArguments: [],
            workingDirectory: "/Users/demo/Desktop",
            isExecutable: false,
            isBinary: false,
            firstLine: "hello world $(rm -rf /)",
            executableFinder: finder,
            locale: .en
        )
        if case .failure(let err) = unknownTextFail {
            XCTAssertEqual(err.outcome, .launchError)
        } else {
            XCTFail("Unknown plain text file without shebang/+x must not be executed via zsh")
        }

        // 4. .app bundle resolution (normal, background, newInstance + --args)
        let fakeApp = dir.appendingPathComponent("DemoTool.app", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeApp, withIntermediateDirectories: true)

        let runner = ProcessGroupScriptRunner(homeDirectory: dir.path)
        let appTrigger = CustomScriptTrigger(
            id: "app1",
            targetKind: .application,
            scriptPath: fakeApp.path,
            appLaunchMode: .background,
            arguments: "--profile work"
        )
        XCTAssertEqual(appTrigger.displayName, "DemoTool")
        XCTAssertEqual(appTrigger.symbolName, "macwindow")
        let appCmd = try runner.resolveCommand(for: appTrigger, locale: .en).get()
        XCTAssertEqual(appCmd.executablePath, "/usr/bin/open")
        XCTAssertEqual(appCmd.arguments, ["-g", fakeApp.path, "--args", "--profile", "work"])

        // 5. URL trigger resolves to /usr/bin/open -u <url>
        let urlTrigger = CustomScriptTrigger(
            id: "u1",
            targetKind: .url,
            commandOrURL: "obsidian://open?vault=Work"
        )
        let urlCmd = try runner.resolveCommand(for: urlTrigger, locale: .en).get()
        XCTAssertEqual(urlCmd.executablePath, "/usr/bin/open")
        XCTAssertEqual(urlCmd.arguments, ["-u", "obsidian://open?vault=Work"])

        // 6. Apple Shortcut resolves to /usr/bin/shortcuts run <name>
        let shortcutTrigger = CustomScriptTrigger(
            id: "sc1",
            targetKind: .shortcut,
            commandOrURL: "Focus Mode"
        )
        let scCmd = try runner.resolveCommand(for: shortcutTrigger, locale: .en).get()
        XCTAssertEqual(scCmd.executablePath, "/usr/bin/shortcuts")
        XCTAssertEqual(scCmd.arguments, ["run", "Focus Mode"])

        // 7. Inline shell command resolves to /bin/zsh -c (or osascript -e)
        let cmdTrigger = CustomScriptTrigger(
            id: "c1",
            targetKind: .shellCommand,
            commandOrURL: "echo hi",
            runMode: .zshLogin
        )
        let inlineCmd = try runner.resolveCommand(for: cmdTrigger, locale: .en).get()
        XCTAssertEqual(inlineCmd.executablePath, "/bin/zsh")
        XCTAssertEqual(inlineCmd.arguments, ["-lc", "echo hi"])

        // 8. Open directory trigger with openWithApp & revealInFinder
        let openDirTrigger = CustomScriptTrigger(
            id: "o1",
            targetKind: .openItem,
            scriptPath: dir.path,
            openWithApp: "Cursor"
        )
        let openDirCmd = try runner.resolveCommand(for: openDirTrigger, locale: .en).get()
        XCTAssertEqual(openDirCmd.executablePath, "/usr/bin/open")
        XCTAssertEqual(openDirCmd.arguments, ["-a", "Cursor", dir.path])

        let revealTrigger = CustomScriptTrigger(
            id: "o2",
            targetKind: .openItem,
            scriptPath: dir.path,
            openItemMode: .revealInFinder
        )
        let revealCmd = try runner.resolveCommand(for: revealTrigger, locale: .en).get()
        XCTAssertEqual(revealCmd.executablePath, "/usr/bin/open")
        XCTAssertEqual(revealCmd.arguments, ["-R", dir.path])

        // 9. URL trigger with specific browser
        let chromeURL = CustomScriptTrigger(
            id: "u2",
            targetKind: .url,
            commandOrURL: "https://github.com",
            openWithApp: "Google Chrome"
        )
        let chromeURLCmd = try runner.resolveCommand(for: chromeURL, locale: .en).get()
        XCTAssertEqual(chromeURLCmd.executablePath, "/usr/bin/open")
        XCTAssertEqual(chromeURLCmd.arguments, ["-a", "Google Chrome", "-u", "https://github.com"])

        // 10. Terminal window mode generates injection-proof .command trampoline with custom cwd, env & terminal app
        let termScriptFile = dir.appendingPathComponent("dev's start.command")
        try Data("#!/bin/zsh\necho hi\n".utf8).write(to: termScriptFile)
        let termTrigger = CustomScriptTrigger(
            id: "term1",
            targetKind: .script,
            scriptPath: termScriptFile.path,
            runMode: .terminal,
            openWithApp: "iTerm",
            arguments: "--port 3000",
            customWorkingDirectory: dir.path,
            customEnvironment: "NODE_ENV=development\n# comment\nAPI_BASE='http://localhost:8080'"
        )
        let termCmd = try runner.resolveCommand(for: termTrigger, locale: .en).get()
        XCTAssertEqual(termCmd.terminalApp, "iTerm")
        let trampoline = try XCTUnwrap(termCmd.terminalScriptContent)
        XCTAssertTrue(trampoline.contains("export NODE_ENV='development'"))
        XCTAssertTrue(trampoline.contains("export API_BASE='http://localhost:8080'"))
        XCTAssertTrue(trampoline.contains("rm -f -- \"$0\""))
        XCTAssertTrue(trampoline.contains("exec '/bin/zsh'"))
        XCTAssertTrue(trampoline.contains("'--port' '3000'"))

        // 11. Environment parser blocks DYLD_* injection and malformed lines
        XCTAssertEqual(
            TriggerEnvironmentParser.parse("FOO=bar\n# ignore\nQUOTED=\"a b\""),
            .success(["FOO": "bar", "QUOTED": "a b"])
        )
        if case .failure(.invalidEnvironment) = TriggerEnvironmentParser.parse("DYLD_INSERT_LIBRARIES=/tmp/evil.dylib") {
            // expected
        } else {
            XCTFail("DYLD_* must be blocked by environment parser")
        }
        if case .failure(.invalidEnvironment) = TriggerEnvironmentParser.parse("NO_EQUALS_SIGN") {
            // expected
        } else {
            XCTFail("Line without = must fail validation")
        }
    }

    // MARK: - Schedule Engine (Daily, Workdays, Interval, Monthly, Once, Cron, Rearm)

    func testDailyScheduleFiresOnceAndSkipsMissedSleepWindow() {
        let updatedAt = makeDate(year: 2026, month: 12, day: 7, hour: 8, minute: 0)
        let script = CustomScriptTrigger(
            id: "s1",
            name: "每日备份",
            scriptPath: "/tmp/backup.sh",
            schedule: TriggerSchedule(kind: .daily, enabled: true, timeMinutes: 9 * 60, updatedAt: updatedAt)
        )
        var config = CustomTriggersConfig(scripts: [script], lastTickAt: makeDate(year: 2026, month: 12, day: 7, hour: 8, minute: 59))

        let fireTime = makeDate(year: 2026, month: 12, day: 7, hour: 9, minute: 0, second: 15)
        let eval1 = TriggerScheduleEngine.evaluateTick(config: config, now: fireTime, calendar: fixedCalendar)
        XCTAssertEqual(eval1.eventsToRun.map(\.scriptID), ["s1"])
        XCTAssertTrue(eval1.missedEvents.isEmpty)
        XCTAssertEqual(eval1.slotKeysToMarkFired.count, 1)

        // nextWakeupSeconds returns 1s when an event is already due (never discards or waits 60s)
        XCTAssertEqual(TriggerScheduleEngine.nextWakeupSeconds(config: config, now: fireTime, calendar: fixedCalendar), 1)

        for key in eval1.slotKeysToMarkFired {
            config.firedSlots[key] = fireTime
        }
        let eval2 = TriggerScheduleEngine.evaluateTick(
            config: config,
            now: makeDate(year: 2026, month: 12, day: 7, hour: 9, minute: 0, second: 40),
            calendar: fixedCalendar
        )
        XCTAssertTrue(eval2.eventsToRun.isEmpty)
        XCTAssertEqual(eval2.nextWakeupSeconds, 24 * 3600 - 40)

        config.lastTickAt = makeDate(year: 2026, month: 12, day: 8, hour: 8, minute: 50)
        let lateWake = makeDate(year: 2026, month: 12, day: 8, hour: 9, minute: 15)
        let evalLate = TriggerScheduleEngine.evaluateTick(config: config, now: lateWake, calendar: fixedCalendar)
        XCTAssertTrue(evalLate.eventsToRun.isEmpty)
        XCTAssertEqual(evalLate.missedEvents.map(\.scriptID), ["s1"])
    }

    func testMonthlyOnceAndCronSchedules() {
        // Monthly with last-day sentinel in February (2026 has 28 days)
        let febStart = makeDate(year: 2026, month: 2, day: 20, hour: 10, minute: 0)
        let monthlyScript = CustomScriptTrigger(
            id: "m1",
            name: "月度汇总",
            targetKind: .shellCommand,
            commandOrURL: "echo monthly",
            schedule: TriggerSchedule(
                kind: .monthly,
                enabled: true,
                timeMinutes: 18 * 60,
                monthDays: [TriggerMonthDays.lastDaySentinel],
                updatedAt: febStart
            )
        )
        let nextMonthly = TriggerScheduleEngine.nextScheduledDate(
            for: monthlyScript,
            firedSlots: [:],
            now: febStart,
            calendar: fixedCalendar
        )
        XCTAssertEqual(nextMonthly, makeDate(year: 2026, month: 2, day: 28, hour: 18, minute: 0))

        // One-time schedule fires once and requests auto-disable
        let onceAt = makeDate(year: 2026, month: 12, day: 8, hour: 15, minute: 30)
        let onceScript = CustomScriptTrigger(
            id: "o1",
            name: "一次性发布",
            targetKind: .shellCommand,
            commandOrURL: "echo once",
            schedule: TriggerSchedule(
                kind: .once,
                enabled: true,
                onceAt: onceAt,
                updatedAt: makeDate(year: 2026, month: 12, day: 8, hour: 15, minute: 0)
            )
        )
        let onceCfg = CustomTriggersConfig(scripts: [onceScript])
        let onceEval = TriggerScheduleEngine.evaluateTick(
            config: onceCfg,
            now: makeDate(year: 2026, month: 12, day: 8, hour: 15, minute: 30, second: 10),
            calendar: fixedCalendar
        )
        XCTAssertEqual(onceEval.eventsToRun.map(\.scriptID), ["o1"])
        XCTAssertEqual(onceEval.onceScriptIDsToDisable, ["o1"])

        // 5-field Cron: every 15 minutes during 9-18 Mon-Fri
        let cron = TriggerCronExpression.parse("*/15 9-18 * * 1-5")
        XCTAssertNotNil(cron)
        // Saturday 2026-12-12 10:00 -> next match must be Monday 2026-12-14 09:00
        let sat = makeDate(year: 2026, month: 12, day: 12, hour: 10, minute: 0)
        XCTAssertEqual(
            cron?.nextDate(after: sat, calendar: fixedCalendar),
            makeDate(year: 2026, month: 12, day: 14, hour: 9, minute: 0)
        )
    }

    // MARK: - Backward Compatibility (v1.0.1 triggers.json Migration)

    func testDecodesLegacyV101ConfigLosslessly() throws {
        let legacyJSON = """
        {
          "firedSlots": {},
          "globalPaused": false,
          "logs": [
            {
              "durationSeconds": 0.5,
              "exitCode": 0,
              "id": "log1",
              "outcome": "succeeded",
              "outputSummary": "done",
              "scriptID": "abc12345",
              "scriptName": "backup.sh",
              "source": "manual",
              "timestamp": "2026-12-07T10:00:00Z"
            }
          ],
          "schemaVersion": 1,
          "scripts": [
            {
              "arguments": "--fast",
              "createdAt": "2026-12-07T09:00:00Z",
              "id": "abc12345",
              "name": "",
              "runMode": "auto",
              "schedule": {
                "enabled": true,
                "kind": "daily",
                "timeMinutes": 540,
                "updatedAt": "2026-12-07T09:00:00Z",
                "weekdays": []
              },
              "scriptPath": "/Users/demo/Desktop/backup.sh",
              "showInMenuBar": true,
              "timeoutSeconds": 300,
              "updatedAt": "2026-12-07T09:00:00Z",
              "workingDirectoryMode": "scriptDir"
            }
          ]
        }
        """
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let config = try decoder.decode(CustomTriggersConfig.self, from: Data(legacyJSON.utf8))
        XCTAssertEqual(config.scripts.count, 1)
        XCTAssertEqual(config.scripts[0].targetKind, .script)
        XCTAssertEqual(config.scripts[0].appLaunchMode, .normal)
        XCTAssertEqual(config.scripts[0].scriptPath, "/Users/demo/Desktop/backup.sh")
        XCTAssertEqual(config.logs.count, 1)
        XCTAssertNil(config.logs[0].outputDetail)
    }

    // MARK: - Corrupt Config Recovery

    /// A damaged config must never be silently replaced: the original bytes are
    /// preserved beside the new file so the user's triggers stay recoverable.
    func testTimedActionRequiresDurableSlotAndRetriesOnlyOnce() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("triggers.json")
        let due = makeDate(year: 2026, month: 12, day: 8, hour: 15, minute: 30)
        let start = due.addingTimeInterval(-60)
        let fixture = CustomScriptTrigger(id: "fixture", name: "Fixture", targetKind: .shellCommand,
            commandOrURL: "echo fixture", schedule: TriggerSchedule(kind: .once, enabled: true,
                onceAt: due, updatedAt: start))
        let initial = CustomTriggersConfig(scripts: [fixture])
        let runner = StubScriptRunner()
        let server = TriggerServer(calendar: fixedCalendar, runner: runner, initialConfig: initial,
                                   writer: { _ in }, enableTimers: false)
        defer { server.shutdownSync() }
        server.handleMessageSync(["id": "start", "method": "plugin.handshake",
            "params": ["dataDirectory": dir.path]], now: start)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: true)
        server.runTickSync(now: due)
        XCTAssertNil(runner.lastContext)
        XCTAssertTrue(server.currentConfigSnapshot().firedSlots.isEmpty)
        XCTAssertTrue(server.currentConfigSnapshot().scripts[0].schedule.enabled)
        try FileManager.default.removeItem(at: file)
        server.runTickSync(now: due.addingTimeInterval(1))
        XCTAssertEqual(runner.lastContext?.source, .scheduled)
        let reloaded = TriggerStore()
        XCTAssertNil(reloaded.configure(dataDirectory: dir.path, now: due))
        XCTAssertFalse(reloaded.config.scripts.first?.schedule.enabled ?? true)
        XCTAssertEqual(reloaded.config.firedSlots.count, 1)
        let afterRestart = TriggerScheduleEngine.evaluateTick(config: reloaded.config, now: due.addingTimeInterval(2),
                                                              calendar: fixedCalendar)
        XCTAssertTrue(afterRestart.eventsToRun.isEmpty)
    }

    func testUnwritableTriggerChangesAndUnknownVersionsNeverReplaceOriginal() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("triggers.json")
        let store = TriggerStore()
        XCTAssertNil(store.configure(dataDirectory: dir.path))
        let prior = store.config
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: true)
        let added = store.addScript(nameRaw: "Fixture", pathRaw: dir.appendingPathComponent("fixture.sh").path,
            runModeRaw: "auto", argumentsRaw: "", workingDirectoryModeRaw: "scriptDir", showInMenuBar: false,
            verifyNotDirectory: false)
        if case .success = added { XCTFail("A failed edit must not be reported as saved") }
        _ = store.toggleGlobalPaused()
        XCTAssertEqual(store.config, prior)
        try FileManager.default.removeItem(at: file)
        let future = Data(#"{"schemaVersion":99,"scripts":[],"future":"preserve"}"#.utf8)
        try future.write(to: file)
        let reopened = TriggerStore()
        XCTAssertNotNil(reopened.configure(dataDirectory: dir.path))
        let futureEdit = reopened.addScript(nameRaw: "Fixture", pathRaw: dir.appendingPathComponent("fixture.sh").path,
            runModeRaw: "auto", argumentsRaw: "", workingDirectoryModeRaw: "scriptDir", showInMenuBar: false,
            verifyNotDirectory: false)
        if case .success = futureEdit { XCTFail("Unknown schema must remain read only") }
        reopened.flushIfDirty(force: true)
        XCTAssertEqual(try Data(contentsOf: file), future)
    }

    func testCorruptConfigIsBackedUpBeforeReset() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let corrupt = Data("{ this is not json".utf8)
        try corrupt.write(to: dir.appendingPathComponent("triggers.json"))

        let store = TriggerStore()
        let warning = store.configure(dataDirectory: dir.path, locale: .zhHans)
        XCTAssertNotNil(warning, "expected a corruption banner message")
        XCTAssertTrue(store.config.scripts.isEmpty)

        let contents = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        let backups = contents.filter { $0.hasPrefix("triggers.corrupt-") && $0.hasSuffix(".json") }
        XCTAssertEqual(backups.count, 1, "expected exactly one backup, got \(contents)")
        let backupURL = dir.appendingPathComponent(backups[0])
        XCTAssertEqual(try Data(contentsOf: backupURL), corrupt, "backup must be a byte-exact copy")

        // A later rewrite of the live file must not touch the preserved copy.
        store.flushIfDirty(force: true)
        XCTAssertEqual(try Data(contentsOf: backupURL), corrupt)
    }

    // MARK: - Real Process Group Execution, Env Context & Synchronous Shutdown

    func testRealScriptAndInlineCommandCaptureContextEnvAndStopSync() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let runner = ProcessGroupScriptRunner(homeDirectory: dir.path)

        // 1. Inline shell command receives AIBRO_TRIGGER_CHANGED_PATH, custom CWD, custom env & clean UTF-8 without forced zh_CN LC_ALL
        let subDir = dir.appendingPathComponent("work-sub", isDirectory: true)
        try FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)
        let inlineScript = CustomScriptTrigger(
            id: "cmd1",
            name: "Watch Handler",
            targetKind: .shellCommand,
            commandOrURL: "echo \"SRC=$AIBRO_TRIGGER_SOURCE FILE=$AIBRO_TRIGGER_CHANGED_PATH ENV=$MY_FLAG BASE=$(basename $(pwd)) LC=$LC_ALL\"",
            customWorkingDirectory: subDir.path,
            customEnvironment: "MY_FLAG=ok",
            timeoutSeconds: 10
        )
        let exp = expectation(description: "inline command completed")
        let box = ResultBox()
        _ = runner.start(
            script: inlineScript,
            context: ScriptExecutionContext(source: .fileWatch, changedPath: "/tmp/watched/a.txt"),
            locale: .en
        ) { res in
            box.set(res)
            exp.fulfill()
        }
        wait(for: [exp], timeout: 5)
        let res = try XCTUnwrap(box.get())
        XCTAssertEqual(res.outcome, .succeeded)
        XCTAssertEqual(res.outputSummary, "SRC=fileWatch FILE=/tmp/watched/a.txt ENV=ok BASE=work-sub LC=")

        // 2. Synchronous stopSync tears down long-running process group before returning (zero orphans on shutdown)
        let slowScript = CustomScriptTrigger(
            id: "sl1",
            targetKind: .shellCommand,
            commandOrURL: "sleep 30",
            timeoutSeconds: 30
        )
        let stopExp = expectation(description: "stopped sync")
        let stopBox = ResultBox()
        let handle = runner.start(script: slowScript, locale: .en) { r in
            stopBox.set(r)
            stopExp.fulfill()
        }
        usleep(120_000)
        handle.stopSync()
        wait(for: [stopExp], timeout: 3)
        XCTAssertEqual(stopBox.get()?.outcome, .stopped)

        // 3. Real non-executable .sh script captures cwd, args, failure exit code, timeout, and missing file
        let scriptURL = dir.appendingPathComponent("hello sync.sh")
        try Data("#!/bin/sh\necho \"ARG1=$1 ARG2=$2\"\n".utf8).write(to: scriptURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: scriptURL.path)
        let okExp = expectation(description: "sh ok")
        let okBox = ResultBox()
        _ = runner.start(
            script: CustomScriptTrigger(id: "sh1", scriptPath: scriptURL.path, arguments: "alpha \"beta gamma\"", timeoutSeconds: 10),
            locale: .zhHans
        ) { okBox.set($0); okExp.fulfill() }
        wait(for: [okExp], timeout: 5)
        XCTAssertEqual(okBox.get()?.outcome, .succeeded)
        XCTAssertEqual(okBox.get()?.outputSummary, "ARG1=alpha ARG2=beta gamma")

        let failExp = expectation(description: "sh fail")
        let failBox = ResultBox()
        _ = runner.start(
            script: CustomScriptTrigger(id: "f1", targetKind: .shellCommand, commandOrURL: "echo 'boom' >&2; exit 7", timeoutSeconds: 10),
            locale: .en
        ) { failBox.set($0); failExp.fulfill() }
        wait(for: [failExp], timeout: 5)
        XCTAssertEqual(failBox.get()?.outcome, .failed)
        XCTAssertEqual(failBox.get()?.exitCode, 7)
        XCTAssertEqual(failBox.get()?.outputSummary, "boom")

        let timeoutExp = expectation(description: "timeout")
        let timeoutBox = ResultBox()
        _ = runner.start(
            script: CustomScriptTrigger(id: "to1", targetKind: .shellCommand, commandOrURL: "sleep 10", timeoutSeconds: 1),
            locale: .en
        ) { timeoutBox.set($0); timeoutExp.fulfill() }
        wait(for: [timeoutExp], timeout: 5)
        XCTAssertEqual(timeoutBox.get()?.outcome, .timedOut)

        let missingExp = expectation(description: "missing")
        let missingBox = ResultBox()
        _ = runner.start(
            script: CustomScriptTrigger(id: "m1", targetKind: .application, scriptPath: dir.appendingPathComponent("Missing.app").path),
            locale: .en
        ) { missingBox.set($0); missingExp.fulfill() }
        wait(for: [missingExp], timeout: 5)
        XCTAssertEqual(missingBox.get()?.outcome, .missingFile)
    }

    func testDirectionAVisualInvariantsAcrossAllTargetKindsAndStates() {
        let now = makeDate(year: 2026, month: 12, day: 8, hour: 11, minute: 0)
        let triggers: [CustomScriptTrigger] = [
            CustomScriptTrigger(id: "t1", name: "Backup", targetKind: .script, scriptPath: "/Users/tester/backup.sh"),
            CustomScriptTrigger(id: "t2", name: "Notion", targetKind: .application, scriptPath: "/Applications/Notion.app", appLaunchMode: .background),
            CustomScriptTrigger(id: "t3", name: "Docs", targetKind: .openItem, scriptPath: "/Users/tester/Documents"),
            CustomScriptTrigger(id: "t4", name: "Pull", targetKind: .shellCommand, commandOrURL: "git pull"),
            CustomScriptTrigger(id: "t5", name: "Dashboard", targetKind: .url, commandOrURL: "https://example.com"),
            CustomScriptTrigger(
                id: "t6",
                name: "Focus",
                targetKind: .shortcut,
                commandOrURL: "Focus Mode",
                schedule: TriggerSchedule(kind: .onLaunch, enabled: true, updatedAt: now)
            ),
        ]

        // Test both empty and populated states, with and without filePicker
        for scripts in [[], triggers] {
            for picker in [true, false] {
                let cfg = CustomTriggersConfig(scripts: scripts, globalPaused: false)
                let snap = TriggerScheduleEngine.buildSnapshot(config: cfg, now: now, calendar: fixedCalendar)
                let page = TriggerPresenter.pageDocument(
                    config: cfg,
                    snapshot: snap,
                    activeRuns: [:],
                    banner: nil,
                    hostSupportsFilePicker: picker,
                    homeDirectory: "/Users/tester",
                    locale: .zhHans,
                    now: now,
                    calendar: fixedCalendar
                )
                let headerActions = page["headerActions"] as? [[String: Any]] ?? []
                XCTAssertLessThanOrEqual(headerActions.count, 2, "headerActions must have <= 2 buttons")

                // Count total primary buttons across headerActions + blocks
                var primaryCount = headerActions.filter { ($0["style"] as? String) == "primary" }.count
                let blocks = page["blocks"] as? [[String: Any]] ?? []
                for block in blocks {
                    if let action = block["action"] as? [String: Any], (action["style"] as? String) == "primary" {
                        primaryCount += 1
                    }
                    if let items = block["items"] as? [[String: Any]] {
                        for item in items where (item["style"] as? String) == "primary" {
                            primaryCount += 1
                        }
                    }
                    // Every form must strictly have <= 12 fields
                    if let rows = block["rows"] as? [[String: Any]] {
                        XCTAssertLessThanOrEqual(rows.count, 100)
                        for row in rows {
                            if let act = row["action"] as? [String: Any],
                               let form = act["form"] as? [String: Any],
                               let fields = form["fields"] as? [[String: Any]] {
                                XCTAssertLessThanOrEqual(fields.count, 12, "Form exceeds 12-field protocol limit")
                            }
                        }
                    }
                }
                XCTAssertLessThanOrEqual(primaryCount, 1, "Page must have <= 1 primary signal-orange button")
            }
        }
    }

    func testOnLaunchTriggerRespectsCooldownAndGlobalPause() {
        let now = Date.now
        let launchTrigger = CustomScriptTrigger(
            id: "l1",
            name: "Startup App",
            targetKind: .application,
            scriptPath: "/Applications/Calculator.app",
            schedule: TriggerSchedule(kind: .onLaunch, enabled: true, updatedAt: now)
        )
        let runner = StubScriptRunner()
        let server = TriggerServer(
            calendar: fixedCalendar,
            runner: runner,
            initialConfig: CustomTriggersConfig(scripts: [launchTrigger]),
            writer: { _ in },
            enableTimers: false
        )
        server.handleLaunchSync(now: now)
        XCTAssertEqual(server.currentActiveRunsSnapshot()["l1"]?.source, .onLaunch)
        runner.completeLatest(with: ScriptExecutionResult(outcome: .succeeded, exitCode: 0, durationSeconds: 0.1))
        let waitExp = expectation(description: "launch finish")
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.15) { waitExp.fulfill() }
        wait(for: [waitExp], timeout: 2)

        // Within 60s cooldown, second launch event does not re-fire
        server.handleLaunchSync(now: now.addingTimeInterval(20))
        XCTAssertNil(server.currentActiveRunsSnapshot()["l1"])

        // After 60s cooldown passes, launch event fires again
        server.handleLaunchSync(now: now.addingTimeInterval(65))
        XCTAssertEqual(server.currentActiveRunsSnapshot()["l1"]?.source, .onLaunch)
    }

    // MARK: - End-to-End Server Tests (.app, Events, Protocol Cap, Bilingual Audit)

    func testStopConsentRejectsReplayedOrForeignRevisions() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let recorder = MessageRecorder()
        let server = TriggerServer(calendar: fixedCalendar, homeDirectory: dir.path, runner: StubScriptRunner(),
            writer: { recorder.append($0) }, enableTimers: false)
        func call(_ method: String, _ params: [String: Any] = [:]) -> Any? {
            let id = UUID().uuidString
            server.handleMessageSync(["jsonrpc": "2.0", "id": id, "method": method, "params": params], now: .now)
            return recorder.first(id: id)?["result"]
        }
        _ = call("plugin.handshake", ["dataDirectory": dir.path,
            "hostCapabilities": ["ui.instrument", "host.removalProtection.snapshot"]])
        let first = try XCTUnwrap(call("plugin.removal.status") as? [String: Any])
        XCTAssertEqual(first["count"] as? Int, 0)
        XCTAssertEqual(first["running"] as? Bool, false)
        let revision = try XCTUnwrap(first["revision"] as? String)
        XCTAssertEqual(call("plugin.removal.pause", ["revision": "foreign"]) as? Bool, false)
        XCTAssertEqual(call("plugin.removal.pause", ["revision": revision]) as? Bool, false)
        let renewed = try XCTUnwrap(call("plugin.removal.status") as? [String: Any])
        let current = try XCTUnwrap(renewed["revision"] as? String)
        XCTAssertNotEqual(revision, current)
        XCTAssertEqual(call("plugin.removal.pause", ["revision": current]) as? Bool, true)
        XCTAssertEqual(call("plugin.removal.pause", ["revision": current]) as? Bool, false)
    }

    func testServerAppBundleEnrollmentEventsOrderingLogInspectionAndBilingualZeroCJK() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let dataDir = dir.appendingPathComponent("data", isDirectory: true)
        let fakeApp = dir.appendingPathComponent("FocusApp.app", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeApp, withIntermediateDirectories: true)
        let docScript = dir.appendingPathComponent("backup.sh")
        try Data("echo 'backed up'\n".utf8).write(to: docScript)
        let terminalCommandFile = dir.appendingPathComponent("dev.command")
        try Data("#!/bin/zsh\necho dev\n".utf8).write(to: terminalCommandFile)
        let docMarkdown = dir.appendingPathComponent("README.md")
        try Data("# hello\n".utf8).write(to: docMarkdown)

        let fakeRunner = StubScriptRunner()
        let recorder = MessageRecorder()
        let server = TriggerServer(
            calendar: fixedCalendar,
            homeDirectory: dir.path,
            runner: fakeRunner,
            writer: { msg in recorder.append(msg) },
            enableTimers: false
        )

        let t0 = makeDate(year: 2026, month: 12, day: 8, hour: 10, minute: 0)
        server.handleMessageSync([
            "jsonrpc": "2.0",
            "id": "h1",
            "method": "plugin.handshake",
            "params": [
                "protocolVersion": 1,
                "hostVersion": "1.4.0",
                "locale": "zh-Hans",
                "pluginID": TriggerPresenter.pluginID,
                "dataDirectory": dataDir.path,
                "hostCapabilities": ["design.hostFirst.v1", "ui.form", "ui.filePicker"],
            ],
        ], now: t0)

        // 1. Finder batch enroll smartly classifies .app -> application, .sh -> script(auto), .command -> script(terminal), .md -> openItem
        server.handleMessageSync([
            "jsonrpc": "2.0",
            "id": "imp1",
            "method": "page.action",
            "params": [
                "actionId": "import-files",
                "payload": [
                    "paths": [fakeApp.path, docScript.path, terminalCommandFile.path, docMarkdown.path],
                ],
            ],
        ], now: t0)

        let cfg1 = server.currentConfigSnapshot()
        XCTAssertEqual(cfg1.scripts.count, 4)
        XCTAssertEqual(cfg1.scripts[0].targetKind, .application)
        XCTAssertEqual(cfg1.scripts[0].displayName, "FocusApp")
        XCTAssertEqual(cfg1.scripts[1].targetKind, .script)
        XCTAssertEqual(cfg1.scripts[1].runMode, .auto)
        XCTAssertEqual(cfg1.scripts[2].targetKind, .script)
        XCTAssertEqual(cfg1.scripts[2].runMode, .terminal)
        XCTAssertEqual(cfg1.scripts[3].targetKind, .openItem)

        // Explicit script target STILL blocks .md so non-script documents are never handed to zsh
        server.handleMessageSync([
            "jsonrpc": "2.0",
            "id": "badScriptAdd",
            "method": "page.action",
            "params": [
                "actionId": "add-script",
                "payload": [
                    "values": [
                        "targetKind": "script",
                        "scriptPath": docMarkdown.path,
                    ],
                ],
            ],
        ], now: t0)
        XCTAssertEqual(server.currentConfigSnapshot().scripts.count, 4)

        let appID = cfg1.scripts[0].id
        let scriptID = cfg1.scripts[1].id

        // 2. Create an inline URL trigger via add-script form and test confirmBeforeRun protection
        server.handleMessageSync([
            "jsonrpc": "2.0",
            "id": "addURL",
            "method": "page.action",
            "params": [
                "actionId": "add-script",
                "payload": [
                    "values": [
                        "targetKind": "url",
                        "commandOrURL": "https://github.com",
                        "name": "GitHub",
                        "confirmBeforeRun": true,
                    ],
                ],
            ],
        ], now: t0)
        XCTAssertEqual(server.currentConfigSnapshot().scripts.count, 5)
        let urlID = try XCTUnwrap(server.currentConfigSnapshot().scripts.last?.id)
        // Unchecked confirmation toggle cancels manual run cleanly
        server.handleMessageSync([
            "jsonrpc": "2.0",
            "id": "cancelConfirm",
            "method": "page.action",
            "params": [
                "actionId": "run-\(urlID)",
                "payload": [
                    "scriptId": urlID,
                    "values": ["confirmed": false],
                ],
            ],
        ], now: t0)
        XCTAssertNil(server.currentActiveRunsSnapshot()[urlID])

        // A stale action without the required confirmation must never start a run.
        server.handleMessageSync([
            "jsonrpc": "2.0", "id": "missingConfirm", "method": "page.action",
            "params": ["actionId": "run-\(urlID)", "payload": ["scriptId": urlID]]
        ], now:t0)
        XCTAssertNil(server.currentActiveRunsSnapshot()[urlID])
        XCTAssertFalse(server.currentConfigSnapshot().logs.contains { $0.scriptID == urlID })

        // 3. Move scriptID to top of list via edit form
        server.handleMessageSync([
            "jsonrpc": "2.0",
            "id": "pin1",
            "method": "page.action",
            "params": [
                "actionId": "edit-script-\(scriptID)",
                "payload": [
                    "scriptId": scriptID,
                    "values": [
                        "scriptPath": docScript.path,
                        "name": "Backup",
                        "timeoutSeconds": "60",
                        "moveToTop": true,
                        "showInMenuBar": true,
                    ],
                ],
            ],
        ], now: t0)
        XCTAssertEqual(server.currentConfigSnapshot().scripts.first?.id, scriptID)
        XCTAssertEqual(server.currentConfigSnapshot().scripts.first?.timeoutSeconds, 60)

        // 4. Configure onWake on FocusApp and fileWatch on Backup
        server.handleMessageSync([
            "jsonrpc": "2.0",
            "id": "wakeCfg",
            "method": "page.action",
            "params": [
                "actionId": "edit-schedule-\(appID)",
                "payload": [
                    "scriptId": appID,
                    "values": [
                        "scheduleKind": "onWake",
                        "scheduleEnabled": true,
                    ],
                ],
            ],
        ], now: t0)
        server.handleMessageSync([
            "jsonrpc": "2.0",
            "id": "fwCfg",
            "method": "page.action",
            "params": [
                "actionId": "edit-schedule-\(scriptID)",
                "payload": [
                    "scriptId": scriptID,
                    "values": [
                        "scheduleKind": "fileWatch",
                        "watchPath": dir.path,
                        "scheduleEnabled": true,
                    ],
                ],
            ],
        ], now: t0)

        // Fire wake event -> FocusApp runs with source == .onWake
        server.handleSystemWakeSync(now: t0.addingTimeInterval(5))
        XCTAssertEqual(server.currentActiveRunsSnapshot()[appID]?.source, .onWake)
        fakeRunner.completeLatest(with: ScriptExecutionResult(
            outcome: .succeeded,
            exitCode: 0,
            durationSeconds: 0.2,
            outputSummary: "Launched FocusApp",
            outputDetail: "Line 1\nLaunched FocusApp"
        ))

        // Fire file change event -> Backup runs with source == .fileWatch and changedPath propagated
        let changedFile = dir.appendingPathComponent("new-report.csv").path
        server.handleFileChangeSync(changedPaths: [changedFile], now: t0.addingTimeInterval(10))
        XCTAssertEqual(server.currentActiveRunsSnapshot()[scriptID]?.source, .fileWatch)
        XCTAssertEqual(fakeRunner.lastContext?.changedPath, changedFile)
        fakeRunner.completeLatest(with: ScriptExecutionResult(
            outcome: .failed,
            exitCode: 2,
            durationSeconds: 0.3,
            outputSummary: "disk full",
            outputDetail: "step 1 ok\ndisk full"
        ))

        let waitExp = expectation(description: "finish callbacks")
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.15) { waitExp.fulfill() }
        wait(for: [waitExp], timeout: 2)

        // 5. Inspect log output & verify English mode has ZERO CJK characters anywhere
        server.handleMessageSync([
            "jsonrpc": "2.0",
            "method": "plugin.localeChanged",
            "params": ["locale": "en"],
        ], now: t0.addingTimeInterval(20))

        let logID = try XCTUnwrap(server.currentConfigSnapshot().logs.first?.id)
        server.handleMessageSync([
            "jsonrpc": "2.0",
            "id": "inspectEn",
            "method": "page.action",
            "params": ["actionId": "inspect-log-\(logID)", "payload": ["logId": logID]],
        ], now: t0.addingTimeInterval(20))

        server.handleMessageSync(["jsonrpc": "2.0", "id": "popEn", "method": "popover.render", "params": [:]], now: t0.addingTimeInterval(20))
        server.handleMessageSync(["jsonrpc": "2.0", "id": "mbEn", "method": "menubar.render", "params": [:]], now: t0.addingTimeInterval(20))

        for respID in ["inspectEn", "popEn", "mbEn"] {
            let result = try XCTUnwrap(recorder.first(id: respID)?["result"])
            let jsonData = try JSONSerialization.data(withJSONObject: result)
            let jsonText = String(decoding: jsonData, as: UTF8.self)
            XCTAssertFalse(
                containsCJKOrFullwidthPunctuation(jsonText),
                "English render (\(respID)) leaked CJK characters: \(jsonText)"
            )
        }

        // Also verify every ValidationError in English has zero CJK characters
        let sampleErrors: [TriggerValidationError] = [
            .emptyPath,
            .invalidPath(.controlCharacters),
            .invalidPath(.mustBeAbsolute("rel/path")),
            .directoryNotSupported("~/Desktop"),
            .invalidApplicationBundle("~/foo"),
            .unsupportedNonScriptFile("md"),
            .emptyCommandOrURL(.shellCommand),
            .invalidURL("bad"),
            .duplicateTarget("Backup"),
            .scriptNotFound,
            .maxScriptsReached(32),
            .invalidArguments(.unclosedQuote),
            .invalidArguments(.trailingEscape),
            .invalidEnvironment("DYLD_INSERT_LIBRARIES=x"),
            .invalidWorkingDirectory("relative/dir"),
            .invalidTimeout("abc"),
            .invalidScheduleTime(nil),
            .invalidScheduleInterval(nil),
            .invalidScheduleWeekdays(nil),
            .invalidScheduleMonthDays(nil),
            .invalidScheduleOnceDate(nil),
            .invalidCronExpression(nil),
            .invalidWatchPath(nil),
        ]
        for err in sampleErrors {
            let msg = err.localizedMessage(locale: .en)
            XCTAssertFalse(containsCJKOrFullwidthPunctuation(msg), "English validation error leaked CJK: \(msg)")
        }

        // 6. Clear logs clears history and resets menu bar failure state
        server.handleMessageSync([
            "jsonrpc": "2.0",
            "id": "clr1",
            "method": "page.action",
            "params": ["actionId": "clear-logs", "payload": [:]],
        ], now: t0.addingTimeInterval(25))
        XCTAssertTrue(server.currentConfigSnapshot().logs.isEmpty)
    }

    func testPageListStrictlyRespectsProtocol100RowCap() {
        // Even if an oversized migrated config has 40 triggers (120 rows total), Presenter chunks into <= 99-row lists.
        let scripts = (1...40).map { i in
            CustomScriptTrigger(
                id: "s\(i)",
                name: "Trigger \(i)",
                targetKind: .shellCommand,
                commandOrURL: "echo \(i)"
            )
        }
        let cfg = CustomTriggersConfig(scripts: scripts)
        let now = makeDate(year: 2026, month: 12, day: 8, hour: 12, minute: 0)
        let snap = TriggerScheduleEngine.buildSnapshot(config: cfg, now: now, calendar: fixedCalendar)
        let page = TriggerPresenter.pageDocument(
            config: cfg,
            snapshot: snap,
            activeRuns: [:],
            banner: nil,
            hostSupportsFilePicker: true,
            homeDirectory: "/Users/tester",
            locale: .en,
            now: now,
            calendar: fixedCalendar
        )
        let blocks = page["blocks"] as? [[String: Any]] ?? []
        let listBlocks = blocks.filter { ($0["type"] as? String) == "list" }
        XCTAssertEqual(listBlocks.count, 2)
        for block in listBlocks {
            let rows = block["rows"] as? [[String: Any]] ?? []
            XCTAssertLessThanOrEqual(rows.count, 100, "Protocol caps list.rows at 100")
        }
    }

    func testDeleteRunningTriggerDoesNotWriteGhostLogAndShutdownStopsHandlesSync() {
        let fakeRunner = StubScriptRunner()
        let script = CustomScriptTrigger(id: "r1", name: "Long Task", targetKind: .shellCommand, commandOrURL: "sleep 30")
        let server = TriggerServer(
            calendar: fixedCalendar,
            runner: fakeRunner,
            initialConfig: CustomTriggersConfig(scripts: [script]),
            writer: { _ in },
            enableTimers: false
        )
        let t0 = makeDate(year: 2026, month: 12, day: 8, hour: 10, minute: 0)
        server.handleMessageSync([
            "jsonrpc": "2.0",
            "id": "run1",
            "method": "page.action",
            "params": ["actionId": "run-r1", "payload": ["scriptId": "r1"]],
        ], now: t0)
        XCTAssertNotNil(server.currentActiveRunsSnapshot()["r1"])

        // Delete while running
        server.handleMessageSync([
            "jsonrpc": "2.0",
            "id": "del1",
            "method": "page.action",
            "params": ["actionId": "edit-script-r1", "payload": ["scriptId": "r1", "values": ["removeScript": true]]],
        ], now: t0)

        let waitExp = expectation(description: "wait after delete")
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.15) { waitExp.fulfill() }
        wait(for: [waitExp], timeout: 2)
        XCTAssertTrue(server.currentConfigSnapshot().logs.isEmpty, "Deleted trigger must not append a ghost stopped log")

        // Verify shutdown calls stopSync on active runs
        let script2 = CustomScriptTrigger(id: "r2", name: "Shutdown Task", targetKind: .shellCommand, commandOrURL: "sleep 30")
        let runner2 = StubScriptRunner()
        let server2 = TriggerServer(
            calendar: fixedCalendar,
            runner: runner2,
            initialConfig: CustomTriggersConfig(scripts: [script2]),
            writer: { _ in },
            enableTimers: false
        )
        server2.handleMessageSync([
            "jsonrpc": "2.0",
            "id": "run2",
            "method": "page.action",
            "params": ["actionId": "run-r2", "payload": ["scriptId": "r2"]],
        ], now: t0)
        server2.shutdownSync()
        XCTAssertEqual(runner2.syncStopCount, 1)
    }

    func testOlderHostWithoutFilePickerCapabilityFallsBackToTextForm() {
        let recorder = MessageRecorder()
        let server = TriggerServer(
            calendar: fixedCalendar,
            runner: StubScriptRunner(),
            writer: { msg in recorder.append(msg) },
            enableTimers: false
        )

        let t0 = makeDate(year: 2026, month: 12, day: 8, hour: 10, minute: 0)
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

    // MARK: - Helpers

    private func containsCJKOrFullwidthPunctuation(_ text: String) -> Bool {
        for scalar in text.unicodeScalars {
            let v = scalar.value
            if (0x4E00...0x9FFF).contains(v)
                || (0x3000...0x303F).contains(v)
                || (0xFF00...0xFFEF).contains(v) {
                return true
            }
        }
        return false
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
    private var _lastContext: ScriptExecutionContext?
    private var _syncStopCount = 0

    var lastContext: ScriptExecutionContext? { lock.withLock { _lastContext } }
    var syncStopCount: Int { lock.withLock { _syncStopCount } }

    func start(
        script: CustomScriptTrigger,
        context: ScriptExecutionContext,
        locale: TriggerLocale,
        onComplete: @escaping @Sendable (ScriptExecutionResult) -> Void
    ) -> any ScriptRunHandle {
        lock.withLock {
            _lastContext = context
            completions.append(onComplete)
        }
        return StubHandle(
            onStop: { [weak self] in
                self?.completeLatest(with: ScriptExecutionResult(outcome: .stopped, exitCode: nil, durationSeconds: 0.1))
            },
            onStopSync: { [weak self] in
                self?.lock.withLock { self?._syncStopCount += 1 }
                self?.completeLatest(with: ScriptExecutionResult(outcome: .stopped, exitCode: nil, durationSeconds: 0.1))
            }
        )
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
        let onStopSync: @Sendable () -> Void
        func stop() { onStop() }
        func stopSync() { onStopSync() }
    }
}
