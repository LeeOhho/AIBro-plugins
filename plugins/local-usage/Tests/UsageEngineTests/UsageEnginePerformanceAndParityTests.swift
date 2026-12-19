import AIBroDomain
@testable import UsageEngine
import Foundation
import SQLite3
import libzstd
import XCTest

final class UsageEnginePerformanceAndParityTests: XCTestCase {
    private func makeTempRoot(_ name: String) throws -> URL {
        // test-plugin.sh points AIBRO_TEST_SCRATCH_ROOT at the isolated build cache so the plugin
        // sources collect no artifacts; a bare `swift test` falls back to the ignored .build/.
        let configured = ProcessInfo.processInfo.environment["AIBRO_TEST_SCRATCH_ROOT"]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let base: URL
        if let configured, !configured.isEmpty {
            base = URL(fileURLWithPath: configured, isDirectory: true)
        } else {
            base = URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .appendingPathComponent(".build/test-scratch", isDirectory: true)
        }
        let dir = base.appendingPathComponent("\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    // MARK: - Local civil time and linked breakdown

    func testOriginalMagnitudeSelectsTheSameUnitForEveryTokenReadout() {
        let fixtures: [(Int64, String, String?)] = [
            (0, "0", nil), (999, "999", nil), (1_000, "1k", "k"), (1_005, "1.01k", "k"),
            (9_999, "10k", "k"), (10_000, "10k", "k"), (155_570, "156k", "k"),
            (556_320, "556k", "k"), (999_999, "999k", "k"), (1_000_000, "1M", "M"),
            (14_264_228, "14.3M", "M"), (13_707_908, "13.7M", "M"),
            (99_990_000, "100M", "M"), (999_999_999, "999M", "M"),
            (1_000_000_000, "1B", "B"), (12_340_000_000, "12.3B", "B"),
            (.max, "9223372037B", "B")
        ]
        for (count, label, unit) in fixtures {
            XCTAssertEqual(UsageDeclarativePresenter.formatCompactTokens(count), label)
            let split = UsageDeclarativePresenter.formatCompactTokensWithUnit(count)
            XCTAssertEqual(split.value, label)
            XCTAssertEqual(split.unit, unit)
        }
    }

    func testInstrumentProjectionUsesSealedRollupsAndNeverInventsReadings() throws {
        let root = try makeTempRoot("probe")
        defer { try? FileManager.default.removeItem(at: root) }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "Asia/Shanghai"))
        let today = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 12, day: 10)))
        let now = today.addingTimeInterval(13 * 3600 + 200)
        let db = try UsageDatabase(url: root.appendingPathComponent("test.db"), clock: { now })
        func put(_ source: UsageSource, _ hour: Int, _ quarter: Int, _ model: String, _ amount: Int) throws {
            let ts = today.timeIntervalSince1970 + Double(hour * 3600 + quarter * 900)
            try db.execute("INSERT INTO usage_model_rollups VALUES(?,?,?,?,?,0,0,0,0,1)",
                           [source.rawValue, String(ts), model, String(amount), "0"])
        }
        try put(.codex, -24 * 88 + 2, 0, "older", 9)
        try put(.codex, -24, 0, "one", 5)
        try put(.codex, -24 + 13, 0, "one", 7)
        try put(.codex, -1, 3, "one", 100)
        try put(.codex, 0, 0, "one", 8)
        try put(.droid, 0, 1, "one", 4)
        try put(.droid, 0, 3, "two", 3)
        try put(.codex, 13, 0, "one", 2)
        try put(.cindy, 0, 0, "excluded", 1000)
        let summary = try db.dashboardSummary(window: .hours24, now: now, calendar: calendar, probeDay: today)
        XCTAssertEqual(summary.totalTokens.total, 17)
        let data = try XCTUnwrap(summary.probe?.payload(summary, locale: "zh-Hans"))
        let points = try XCTUnwrap(data["points"] as? [[String: Any]])
        XCTAssertEqual(points.count, 24)
        XCTAssertEqual(points[0]["value"] as? Int64, 15)
        XCTAssertEqual(points[0]["previous"] as? Int64, 5)
        XCTAssertEqual(points[0]["samples"] as? [Int64], [8, 4, 0, 3])
        XCTAssertNil(points[1]["previous"])
        XCTAssertNil(points[13]["previous"])
        XCTAssertEqual(points[14]["available"] as? Bool, false)
        let hierarchical = UsageHostCapabilities.resolve(
            hostCapabilities: ["ui.linkedProbe", "ui.linkedProbe.compactHierarchy"], hostVersion: "3.4.2")
        let legacyProbe = UsageHostCapabilities.resolve(hostCapabilities: ["ui.linkedProbe"], hostVersion: "3.4.2")
        func lastProbe(_ document: [String: Any]) throws -> [String: Any] {
            try XCTUnwrap((document["blocks"] as? [[String: Any]])?.last?["probe"] as? [String: Any])
        }
        let tree = try lastProbe(UsageDeclarativePresenter.popoverDocument(summary: summary, capabilities: hierarchical))
        XCTAssertEqual(tree["compactHierarchy"] as? Bool, true)
        XCTAssertEqual(tree["breakdownTitle"] as? String, "AGENT / 模型")
        let flat = try lastProbe(UsageDeclarativePresenter.popoverDocument(summary: summary, capabilities: legacyProbe))
        XCTAssertNil(flat["compactHierarchy"])
        XCTAssertEqual(flat["breakdownTitle"] as? String, "用量构成")
        let dimensions = try XCTUnwrap(tree["dimensions"] as? [[String: Any]])
        let tools = try XCTUnwrap(dimensions[0]["members"] as? [[String: String]])
        let models = try XCTUnwrap(dimensions[1]["members"] as? [[String: String]])
        var amounts: [String: [String: Int64]] = [:]
        for line in try XCTUnwrap(tree["series"] as? [[String: Any]]) {
            let tool = try XCTUnwrap(tools[try XCTUnwrap(line["row"] as? Int)]["id"])
            let model = try XCTUnwrap(models[try XCTUnwrap(line["column"] as? Int)]["title"])
            let values = try XCTUnwrap(line["values"] as? [Int64])
            amounts[tool, default: [:]][model] = values.reduce(0, +)
        }
        XCTAssertEqual(amounts, [UsageSource.codex.rawValue: ["one": 10], UsageSource.droid.rawValue: ["one": 4, "two": 3]])
        let scanning = UsageScanVisualState.scanning(progress: 0.16, currentSource: nil, completedSources: 0, totalSources: 30)
        let active = UsageDeclarativePresenter.pageDocument(summary: summary, scanState: scanning)
        let status = try XCTUnwrap((active["blocks"] as? [[String: Any]])?.first)
        XCTAssertEqual(status["type"] as? String, "linkedProbe")
        XCTAssertNil(active["headerActions"])
        let strip = UsageDeclarativePresenter.menuBarPayload(summary: summary, options: .init(), scanState: scanning)
        let idle = UsageDeclarativePresenter.menuBarPayload(summary: summary, options: .init())
        XCTAssertEqual(strip as NSDictionary, idle as NSDictionary)
        XCTAssertFalse(String(describing: strip).contains("来源"))
        let dates = try XCTUnwrap(data["dates"] as? [[String: Any]])
        XCTAssertEqual(dates.count, 90)
        let first = try XCTUnwrap(dates.first?["id"] as? String)
        XCTAssertEqual(UsageDashboardSummary.selectedDay(actionID: first, now: now, calendar: calendar),
                       calendar.date(byAdding: .day, value: -89, to: today))
        XCTAssertNil(UsageDashboardSummary.selectedDay(actionID: "date.1", now: now, calendar: calendar))
        let yesterday = try db.dashboardSummary(window: .hours24, now: now, calendar: calendar,
                                                probeDay: today.addingTimeInterval(-86400))
        XCTAssertEqual(yesterday.totalTokens.total, 112)
        XCTAssertEqual(yesterday.trendBuckets.last?.totalTokens, 100)
        let older = try db.dashboardSummary(window: .hours24, now: now, calendar: calendar, probeDay: today.addingTimeInterval(-88 * 86400))
        XCTAssertEqual(older.totalTokens.total, 9)
        let legacy = try db.dashboardSummary(window: .hours24, now: now, calendar: calendar)
        XCTAssertNil(legacy.probe)
        XCTAssertEqual(legacy.trendBuckets.first?.start, now.addingTimeInterval(-86400))
        for window in UsageDashboardWindow.allCases {
            let item = try db.dashboardSummary(window: window, now: now, calendar: calendar, probeDay: today)
            let doc = UsageDeclarativePresenter.pageDocument(summary: item, locale: "en")
            let pop = UsageDeclarativePresenter.popoverDocument(summary: item, locale: "en")
            XCTAssertTrue(JSONSerialization.isValidJSONObject(doc))
            let block = try XCTUnwrap((doc["blocks"] as? [[String: Any]])?.last)
            XCTAssertEqual(block["type"] as? String, "linkedProbe")
            let payload = try XCTUnwrap(block["probe"] as? [String: Any])
            let compact = try XCTUnwrap((pop["blocks"] as? [[String: Any]])?.last?["probe"] as? [String: Any])
            XCTAssertEqual(payload as NSDictionary, compact as NSDictionary)
            var page = try lastProbe(UsageDeclarativePresenter.pageDocument(summary: item, locale: "en", capabilities: hierarchical))
            XCTAssertEqual(page.removeValue(forKey: "compactHierarchy") as? Bool, true)
            XCTAssertEqual(page as NSDictionary, payload as NSDictionary)
            var nested = try lastProbe(UsageDeclarativePresenter.popoverDocument(summary: item, locale: "en", capabilities: hierarchical))
            XCTAssertEqual(nested.removeValue(forKey: "compactHierarchy") as? Bool, true)
            XCTAssertEqual(nested["breakdownTitle"] as? String, "AGENT / MODEL")
            nested["breakdownTitle"] = payload["breakdownTitle"]
            XCTAssertEqual(nested as NSDictionary, payload as NSDictionary)
            if window == .days90 { XCTAssertNil(payload["comparisonTitle"]) }
            let lines = try XCTUnwrap(payload["series"] as? [[String: Any]])
            for i in item.trendBuckets.indices {
                let total = lines.compactMap { ($0["values"] as? [Int64])?[i] }.reduce(0, +)
                XCTAssertEqual(total, item.trendBuckets[i].totalTokens)
            }
        }
        for i in 0..<80 { try put(.codex, 0, 1, "model\n\(i)", 1) }
        let many = try db.dashboardSummary(window: .hours24, now: now, calendar: calendar, probeDay: today)
        let detail = try XCTUnwrap(many.probe?.payload(many, locale: "en"))
        let dims = try XCTUnwrap(detail["dimensions"] as? [[String: Any]])
        let names = try XCTUnwrap(dims[1]["members"] as? [[String: String]])
        XCTAssertEqual(names.count, 64)
        XCTAssertEqual(names.last?["title"], "Other models")
        let cells = try XCTUnwrap(detail["series"] as? [[String: Any]])
        XCTAssertEqual(cells.compactMap { ($0["values"] as? [Int64])?.first }.reduce(0, +), 95)
    }

    func testInstrumentHandlesMissingAndRepeatedLocalHours() throws {
        let root = try makeTempRoot("dst")
        defer { try? FileManager.default.removeItem(at: root) }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "America/Los_Angeles"))
        let db = try UsageDatabase(url: root.appendingPathComponent("test.db"))
        for (month, day, count) in [(3, 8, 23), (11, 1, 25)] {
            let start = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: month, day: day)))
            let summary = try db.dashboardSummary(window: .hours24, now: start.addingTimeInterval(100_000),
                                                  calendar: calendar, probeDay: start)
            let data = try XCTUnwrap(summary.probe?.payload(summary, locale: "en"))
            let points = try XCTUnwrap(data["points"] as? [[String: Any]])
            XCTAssertEqual(points.count, count)
            XCTAssertEqual(Set(points.compactMap { $0["id"] as? String }).count, count)
            XCTAssertEqual(Set(points.compactMap { $0["title"] as? String }).count, count)
            XCTAssertNil(data["comparisonTitle"])
        }
    }

    // MARK: - Codex Metadata Fast-Reject & Parser Correctness

    func testCodexReorderedEscapedFieldsAndPayloadProjection() throws {
        let data = Data(#"{"payload":{"message":"PRIVATE } ] \" BODY","type":"token_count","info":{"total_token_usage":{"input_tokens":42,"output_tokens":2}}},"timestamp":"2026-09-05T12:00:00.123Z","ty\u0070e":"event_msg"}"#.utf8)
        let result = try XCTUnwrap(UsageCodexMetadata.decode(data))
        XCTAssertEqual(result["type"] as? String, "event_msg")
        let payload = try XCTUnwrap(result["payload"] as? [String: Any])
        XCTAssertEqual(payload["type"] as? String, "token_count")
        XCTAssertNil(payload["message"])
        XCTAssertNotNil(payload["info"])
        let projected = try JSONSerialization.data(withJSONObject: result)
        XCTAssertNil(projected.range(of: Data("PRIVATE".utf8)))
    }

    func testCodexFastRejectDoesNotFalseMatchInsideStringValues() throws {
        let line = Data(#"{"note":"\"type\":\"response_item\"","timestamp":"2026-10-06T12:00:00Z","type":"token_usage_record","payload":{"response_id":"resp-1","usage":{"input_tokens":10,"output_tokens":5}}}"#.utf8)
        let result = try XCTUnwrap(UsageCodexMetadata.decode(line))
        XCTAssertEqual(result["type"] as? String, "token_usage_record")
    }

    func testCodexIrrelevantBodiesAndTruncatedPrefixes() throws {
        XCTAssertNil(try UsageCodexMetadata.decode(Data(#"{"type":"response_item","payload":{"body":"#.utf8)))
        XCTAssertNil(try UsageCodexMetadata.decode(Data(#"{"timestamp":"2026-10-06T12:00:00.123Z","type":"response_item","payload":{"type":"function_call_output","output":"huge"}}"#.utf8)))
        XCTAssertNil(try UsageCodexMetadata.decode(Data(#"{"timestamp":"2026-10-06T12:00:00.123Z","type":"event_msg","payload":{"type":"agent_reasoning","text":"long"}}"#.utf8)))

        let body = String(repeating: "x", count: 2 * 1_024 * 1_024)
        let object = try XCTUnwrap(UsageCodexMetadata.decode(Data("""
            {"type":"event_msg","payload":{"type":"user_message","message":"\(body)"}}
            """.utf8)))
        XCTAssertEqual((object["payload"] as? [String: Any])?.count, 1)

        XCTAssertTrue(UsageCodexMetadata.ignores(Data(#"{"type":"compacted","payload":{"replacement_history":["#.utf8)))
        XCTAssertTrue(UsageCodexMetadata.ignores(Data(#"{"type":"event_msg","payload":{"type":"patch_apply_end","stdout":"#.utf8)))
        XCTAssertFalse(UsageCodexMetadata.ignores(Data(#"{"type":"event_msg","payload":{"type":"token_count","info":"#.utf8)))
        XCTAssertFalse(UsageCodexMetadata.ignores(Data(#"{"type":"event_msg","payload":{"type":"user_message","message":"#.utf8)))
        XCTAssertFalse(UsageCodexMetadata.ignores(Data(#"{"type":"session_meta","payload":{"#.utf8)))
        XCTAssertFalse(UsageCodexMetadata.ignores(Data(#"{"timestamp":"2026-09-05"#.utf8)))
    }

    func testCodexRequiredMetadataRejectsMalformedOrOversizedValues() {
        for raw in [
            #"{"type":"event_msg","payload":{"type":"token_count","info":[}}"#,
            #"{"type":"event_msg","payload":{"type":"token_count","info":"unfinished}}"#,
        ] {
            XCTAssertThrowsError(try UsageCodexMetadata.decode(Data(raw.utf8)))
        }
        let model = String(repeating: "x", count: 1_048_577)
        XCTAssertThrowsError(try UsageCodexMetadata.decode(Data("""
            {"type":"turn_context","payload":{"model":"\(model)"}}
            """.utf8)))
    }

    func testFastISO8601DateMatchesFoundationPrecisionAndRejectsInvalidDates() throws {
        let whole = try UsageLogParser.date("2026-09-05T12:00:00Z")
        let fractional = try UsageLogParser.date("2026-09-05T12:00:00.123Z")
        let local = try UsageLogParser.date("2026-09-05T20:00:00+08:00")
        let negativeOffset = try UsageLogParser.date("2026-09-05T07:00:00-05:00")
        XCTAssertEqual(fractional.timeIntervalSince(whole), 0.123, accuracy: 0.000_001)
        XCTAssertEqual(local, whole)
        XCTAssertEqual(negativeOffset, whole)
        XCTAssertNil(UsageLogParser.parseISO8601Fast("2026-02-30T12:00:00Z"))
        XCTAssertThrowsError(try UsageLogParser.date("2026-13-01T12:00:00Z"))
        XCTAssertThrowsError(try UsageLogParser.date("not-a-date"))
        XCTAssertThrowsError(try UsageLogParser.date(NSNull()))
    }

    func testFastUsageHashMatchesSHA256Hex() {
        // SHA256("hello") = 2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824
        XCTAssertEqual(usageHash("hello"), "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824")
        XCTAssertEqual(usageHashData(Data("hello".utf8)), "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824")
    }

    // MARK: - AntiGravity Incremental High-Water Mark & Single-Pass Drain

    private func varint(_ input: UInt64) -> Data {
        var value = input, bytes = Data()
        repeat {
            let next = UInt8(value & 127); value >>= 7
            bytes.append(next | (value == 0 ? 0 : 128))
        } while value != 0
        return bytes
    }
    private func pbScalar(_ field: UInt64, _ value: UInt64) -> Data { varint(field * 8) + varint(value) }
    private func pbBytes(_ field: UInt64, _ value: Data) -> Data { varint(field * 8 + 2) + varint(UInt64(value.count)) + value }

    private func makeAntiGravityBlob(id: String, ownTimestamp: Bool = true, output: UInt64 = 20, now: UInt64) -> Data {
        let usage = pbScalar(2, 100) + pbScalar(3, output) + pbScalar(5, 30) + pbScalar(9, 5) + pbBytes(11, Data(id.utf8))
        let time = ownTimestamp ? pbBytes(9, pbBytes(4, pbScalar(1, now))) : Data()
        return pbBytes(1, pbBytes(4, usage) + time + pbBytes(19, Data("model-slug".utf8)) + pbBytes(21, Data("模型原名".utf8)))
    }

    private func writeAntiGravityDB(_ file: URL, prefix: String, count: Int, output: UInt64 = 20, ownTimestamp: Bool = true) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(file.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        XCTAssertEqual(sqlite3_exec(db, "CREATE TABLE IF NOT EXISTS gen_metadata(idx INTEGER PRIMARY KEY,data BLOB); CREATE TABLE IF NOT EXISTS steps(idx INTEGER PRIMARY KEY,metadata BLOB,data TEXT)", nil, nil, nil), SQLITE_OK)
        let now = UInt64(Date.now.timeIntervalSince1970)
        var stmt: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(db, "INSERT OR REPLACE INTO gen_metadata VALUES(?,?)", -1, &stmt, nil), SQLITE_OK)
        defer { sqlite3_finalize(stmt) }
        var stepStmt: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(db, "INSERT OR REPLACE INTO steps VALUES(?,?,?)", -1, &stepStmt, nil), SQLITE_OK)
        defer { sqlite3_finalize(stepStmt) }

        for i in 0..<count {
            let id = "\(prefix)-resp-\(i)"
            let blob = makeAntiGravityBlob(id: id, ownTimestamp: ownTimestamp, output: output, now: now)
            sqlite3_reset(stmt)
            sqlite3_bind_int(stmt, 1, Int32(i))
            _ = blob.withUnsafeBytes { sqlite3_bind_blob(stmt, 2, $0.baseAddress, Int32(blob.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self)) }
            XCTAssertEqual(sqlite3_step(stmt), SQLITE_DONE)

            if !ownTimestamp {
                let stepMeta = pbBytes(1, pbScalar(1, now)) + pbBytes(9, pbBytes(11, Data(id.utf8)))
                sqlite3_reset(stepStmt)
                sqlite3_bind_int(stepStmt, 1, Int32(i))
                _ = stepMeta.withUnsafeBytes { sqlite3_bind_blob(stepStmt, 2, $0.baseAddress, Int32(stepMeta.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self)) }
                sqlite3_bind_text(stepStmt, 3, "PRIVATE-BODY", -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
                XCTAssertEqual(sqlite3_step(stepStmt), SQLITE_DONE)
            }
        }
    }

    func testAntiGravityDrainsLargeDBInOneRoundAndSupportsIncrementalUpdatesAndStepFallback() async throws {
        let root = try makeTempRoot("ag"); defer { try? FileManager.default.removeItem(at: root) }
        let home = root.appendingPathComponent("home", isDirectory: true)
        let db1 = home.appendingPathComponent(".gemini/antigravity/conversations/conv1.db")
        let db2 = home.appendingPathComponent(".gemini/antigravity/conversations/conv2.db")
        try writeAntiGravityDB(db1, prefix: "conv1", count: 250, output: 20, ownTimestamp: true)
        try writeAntiGravityDB(db2, prefix: "conv2", count: 10, output: 20, ownTimestamp: false) // forces lazy steps fallback

        let monitor = try UsageMonitor(storageURL: root.appendingPathComponent("usage.sqlite3"), toolHome: home, environment: [:])
        for src in UsageSource.allCases where src != .antigravity { _ = try await monitor.setEnabled(false, source: src) }

        let first = try await monitor.collect()
        XCTAssertTrue(first.pendingSources.isEmpty, "260 rows across 2 DBs should drain in a single collect round")
        // input(100) + cacheRead(30) + output(20, which already includes thinking=5 per AntiGravity/Magpie contract) = 150
        XCTAssertEqual(first.summary(days: 7).tokens.total, 260 * 150)

        // Update trailing row & append 5 more rows in db1 (streaming growth + new rows)
        try writeAntiGravityDB(db1, prefix: "conv1", count: 255, output: 40, ownTimestamp: true)
        let updated = try await monitor.collect()
        XCTAssertTrue(updated.pendingSources.isEmpty)
        XCTAssertGreaterThanOrEqual(updated.summary(days: 7).tokens.total, 260 * 150 + 5 * 170)
        await monitor.stopDiscovery()
    }

    // MARK: - Directory pruning and historical file coverage

    func testHermesPrunesBundledToolsSymlinksAndReadsStateDB() async throws {
        let root = try makeTempRoot("hermes"); defer { try? FileManager.default.removeItem(at: root) }
        let home = root.appendingPathComponent("home", isDirectory: true)
        let hermesDir = home.appendingPathComponent(".hermes", isDirectory: true)
        let toolsBin = hermesDir.appendingPathComponent("tools/node-26/bin", isDirectory: true)
        try FileManager.default.createDirectory(at: toolsBin, withIntermediateDirectories: true)
        // Symlink inside tools/ must NOT pollute hermes discovery or mark incomplete!
        try FileManager.default.createSymbolicLink(atPath: toolsBin.appendingPathComponent("npx").path, withDestinationPath: "../lib/npx")

        let stateDB = hermesDir.appendingPathComponent("state.db")
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(stateDB.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        let now = Date.now.timeIntervalSince1970
        XCTAssertEqual(sqlite3_exec(db, """
            CREATE TABLE sessions(id TEXT, started_at REAL, model TEXT, input_tokens INTEGER, output_tokens INTEGER, cache_read_tokens INTEGER, reasoning_tokens INTEGER);
            CREATE TABLE messages(session_id TEXT, timestamp REAL, role TEXT);
            INSERT INTO sessions VALUES('s1', \(now), 'claude-sonnet', 100, 50, 20, 10);
            """, nil, nil, nil), SQLITE_OK)

        let monitor = try UsageMonitor(storageURL: root.appendingPathComponent("usage.sqlite3"), toolHome: home, environment: [:])
        for src in UsageSource.allCases where src != .hermes { _ = try await monitor.setEnabled(false, source: src) }
        let snap = try await monitor.collect()
        let status = try XCTUnwrap(snap.sources.first { $0.source == .hermes })
        XCTAssertEqual(status.pending, false)
        XCTAssertEqual(status.incomplete, false)
        XCTAssertEqual(snap.summary(days: 7).tokens.total, 180)
        await monitor.stopDiscovery()
    }

    func testOldCorruptLogIsReportedAndCanRecoverWhenRepaired() async throws {
        let root = try makeTempRoot("horizon"); defer { try? FileManager.default.removeItem(at: root) }
        let home = root.appendingPathComponent("home", isDirectory: true)
        let dir = home.appendingPathComponent(".pi/agent/sessions", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let ancientFile = dir.appendingPathComponent("ancient.jsonl")
        let recentFile = dir.appendingPathComponent("recent.jsonl")
        let nowISO = ISO8601DateFormatter().string(from: Date.now)
        // A malformed old file is relevant to all-time coverage and must not be silently skipped.
        try Data("NOT-JSON-ANCIENT-FILE\n".utf8).write(to: ancientFile)
        try FileManager.default.setAttributes([.modificationDate: Date.now.addingTimeInterval(-120 * 86_400)], ofItemAtPath: ancientFile.path)

        let recentContent = """
            {"type":"session","id":"recent-1"}
            {"type":"message","id":"m1","timestamp":"\(nowISO)","message":{"role":"assistant","model":"test-m","usage":{"input":100,"output":25}}}
            """ + "\n"
        try Data(recentContent.utf8).write(to: recentFile)

        let monitor = try UsageMonitor(storageURL: root.appendingPathComponent("usage.sqlite3"), toolHome: home, environment: [:])
        for src in UsageSource.allCases where src != .pi { _ = try await monitor.setEnabled(false, source: src) }
        let snap = try await monitor.collect()
        let piStatus = try XCTUnwrap(snap.sources.first { $0.source == .pi })
        XCTAssertEqual(piStatus.incomplete, true, "Do not report complete coverage for a malformed historical log")
        XCTAssertEqual(snap.summary(days: 7).tokens.total, 125)

        // Now rewrite ancientFile with valid recent usage (which updates its mtime to now) -> must be read!
        let revived = """
            {"type":"session","id":"revived-1"}
            {"type":"message","id":"m2","timestamp":"\(nowISO)","message":{"role":"assistant","model":"test-m","usage":{"input":40,"output":10}}}
            """ + "\n"
        try Data(revived.utf8).write(to: ancientFile)
        let snap2 = try await monitor.collect()
        XCTAssertEqual(snap2.summary(days: 7).tokens.total, 175)
        XCTAssertEqual(snap2.sources.first { $0.source == .pi }?.incomplete, false)
        await monitor.stopDiscovery()
    }

    func testAllTimeRollsForwardWithoutLosingOrDuplicatingBuckets() throws {
        let root = try makeTempRoot("lifetime")
        defer { try? FileManager.default.removeItem(at: root) }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "Asia/Shanghai"))
        let start = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 11, day: 18)))
        var now = start.addingTimeInterval(12 * 3600)
        let url = root.appendingPathComponent("usage.sqlite3")
        let db = try UsageDatabase(url: url, clock: { now })
        func record(_ key: String, _ age: Int, _ value: Int64, _ source: UsageSource = .pi) -> UsageRecord {
            UsageRecord(source: source, eventID: key, date: start.addingTimeInterval(-Double(age) * 86400),
                        model: "model", tokens: UsageTokens(input: value - 1, output: 1), project: "private")
        }
        let records = [record("new", 0, 2), record("six", 6, 4), record("seven", 7, 8),
                       record("twenty-nine", 29, 16), record("thirty", 30, 32), record("old", 400, 64),
                       record("other", 400, 128, .codex)]
        try db.commit(records, cursor: UsageLogCursor(), id: "first")
        for source in [UsageSource.pi, .codex] { try db.sealHistory(source: source) }
        func read(_ period: UsageDashboardWindow, source: UsageSource? = nil) throws -> UsageDashboardSummary {
            try db.dashboardSummary(window: period, sourceFilter: source, now: now, calendar: calendar, probeDay: now)
        }
        XCTAssertEqual(try read(.hours24).totalTokens.total, 2)
        XCTAssertEqual(try read(.days7).totalTokens.total, 6)
        XCTAssertEqual(try read(.days30).totalTokens.total, 30)
        XCTAssertEqual(try read(.days90).totalTokens.total, 62)
        XCTAssertEqual(try read(.allTime, source: .pi).totalTokens.total, 126)
        XCTAssertEqual(try read(.allTime).totalTokens.total, 254)
        XCTAssertEqual(try read(.allTime).trendUnit, .weekOfYear)
        XCTAssertEqual(try db.scalar("SELECT COUNT(*) FROM usage_token_archive"), 2)
        // A duplicate, a late record sharing an archived bucket, then another scan.
        let late = record("late", 400, 256)
        for _ in 0..<2 {
            try db.commit([records[5], late], cursor: UsageLogCursor(), id: "copy")
            try db.sealHistory(source: .pi)
            try db.maintain(force: true)
            XCTAssertEqual(try read(.allTime).totalTokens.total, 510)
        }
        now = start.addingTimeInterval(12 * 365 * 86400)
        try db.maintain(force: true)
        XCTAssertEqual(try db.scalar("SELECT COUNT(*) FROM usage_events"), 0)
        XCTAssertEqual(try db.scalar("SELECT COUNT(*) FROM usage_rollups"), 0)
        XCTAssertEqual(try db.scalar("SELECT COUNT(*) FROM usage_model_rollups"), 0)
        XCTAssertEqual(try read(.days90).totalTokens.total, 0)
        let all = try read(.allTime)
        XCTAssertEqual(all.trendUnit, .year)
        XCTAssertEqual(all.totalTokens.total, 510)
        XCTAssertEqual(all.totalRequests, 8)
        XCTAssertEqual(all.trendBuckets.map(\.totalTokens).reduce(0,+), 510)
        XCTAssertLessThanOrEqual(all.trendBuckets.count, 120)
        XCTAssertNil(all.previousPeriodTotalTokens)
        XCTAssertTrue(all.probe?.previous.isEmpty == true)
        XCTAssertFalse(all.hasProjects)
        let again = try UsageDatabase(url: url, clock: { now })
        XCTAssertEqual(try again.dashboardSummary(window: .allTime, now: now).totalTokens.total, 510)
    }

    func testLateDashboardReadsNeverRewindMenuOrRetagHeatmapWithNewerRevision() async throws {
        let root = try makeTempRoot("late-dashboard")
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("usage.sqlite3")
        let now = Date.now
        let db = try UsageDatabase(url: url)
        let reader = try UsageDashboardReader(storageURL: url)
        let old = try await reader.dashboardSummary(window: .days7, now: now)
        let oldMap = try await reader.heatmapSnapshot(days: 7, source: nil, now: now)
        XCTAssertEqual(oldMap.revision, old.dataRevision)
        XCTAssertEqual(oldMap.days.reduce(0) { $0 + $1.totalTokens }, 0)
        var state = UsageDashboardReadState()
        let start = state.epoch
        XCTAssertTrue(state.accept(old.dataRevision, epoch: start))
        let record = UsageRecord(source: .pi, eventID: "new", date: now, model: "mock",
                                 tokens: UsageTokens(input: 9, output: 2))
        try db.commit([record], cursor: UsageLogCursor(), id: "fresh")
        let fresh = try await reader.dashboardSummary(window: .days7, now: now)
        let latest = try await reader.heatmapSnapshot(days: 7, source: nil, now: now)
        XCTAssertEqual(latest.revision, fresh.dataRevision)
        XCTAssertGreaterThan(latest.revision, oldMap.revision)
        XCTAssertEqual(latest.days.reduce(0) { $0 + $1.totalTokens }, 11)
        XCTAssertTrue(state.accept(latest.revision, epoch: start))
        XCTAssertFalse(state.accept(oldMap.revision, epoch: start))
        XCTAssertFalse(state.canPublish(old, window: .days7))
        XCTAssertFalse(state.canPublish(fresh, window: .hours24))
        XCTAssertTrue(state.canPublish(fresh, window: .days7))
        state.invalidate()
        XCTAssertFalse(state.accept(latest.revision, epoch: start))
        XCTAssertFalse(state.canPublish(fresh, window: .days7))
    }

    func testLegacyEOFBackfillDisabledSourceReindexAndMissingHistory() async throws {
        let root = try makeTempRoot("upgrade")
        defer { try? FileManager.default.removeItem(at: root) }
        let home = root.appendingPathComponent("home")
        let dir = home.appendingPathComponent(".pi/agent/sessions")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("old.jsonl")
        let date = Date.now.addingTimeInterval(-420 * 86400)
        let log = """
            {"type":"session","id":"s"}
            {"type":"message","id":"m","timestamp":"\(ISO8601DateFormatter().string(from: date))","message":{"role":"assistant","model":"test","usage":{"input":130,"output":7}}}
            """ + "\n"
        try Data(log.utf8).write(to: file)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: file.path)
        let url = root.appendingPathComponent("usage.sqlite3")
        let cursorID = usageCursorID(file, source: .pi)
        do {
            let old = try UsageDatabase(url: url)
            for source in UsageSource.allCases {
                var status = UsageSourceStatus(source: source)
                status.enabled = false
                try old.save(status, table: "usage_config", id: source.rawValue)
            }
            var cursor = UsageLogCursor()
            cursor.offset = UInt64(log.utf8.count)
            try old.save(cursor, table: "usage_cursors", id: cursorID)
            try old.execute("DROP TABLE usage_token_archive") // v1.4 database layout
        }
        let monitor = try UsageMonitor(storageURL: url, toolHome: home, environment: [:])
        let state = try await monitor.collect()
        XCTAssertTrue(state.sources.allSatisfy { !$0.enabled })
        let upgraded = try UsageDatabase(url: url)
        XCTAssertNil(try upgraded.readCursor(cursorID))
        let reader = try UsageDashboardReader(storageURL: url)
        func check(_ expected: Int64) async throws {
            let result = try await reader.dashboardSummary(window: .allTime)
            XCTAssertEqual(result.totalTokens.total, expected)
            let recent = try await reader.dashboardSummary(window: .days90)
            XCTAssertEqual(recent.totalTokens.total, 0)
        }
        try await check(0)
        _ = try await monitor.setEnabled(true, source: .pi)
        _ = try await monitor.collect()
        try await check(137)
        XCTAssertNotNil(try upgraded.readCursor(cursorID))
        _ = try await monitor.reindex()
        _ = try await monitor.collect()
        try await check(137)
        try FileManager.default.removeItem(at: file)
        _ = try await monitor.reindex()
        let missing = try await monitor.collect()
        try await check(137)
        XCTAssertTrue(missing.sources.first(where: { $0.source == .pi })?.historyNotice?.contains("保留原汇总") == true)
        await monitor.stopDiscovery()
    }

    // MARK: - Large Multi-File Codex Drain in Single Collect

    func testZCodeSpeedCheckpointCannotAdvancePastAnAbortedCommit() async throws {
        let root = try makeTempRoot("speed-retry"); defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source.sqlite")
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(source.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        let t = Int64(Date.now.timeIntervalSince1970 * 1000) - 600_000
        XCTAssertEqual(sqlite3_exec(db, """
            CREATE TABLE message(id TEXT PRIMARY KEY, session_id TEXT, time_created INTEGER, time_updated INTEGER, data TEXT);
            CREATE TABLE model_usage(id TEXT, model_id TEXT, session_id TEXT, started_at INTEGER, first_token_at INTEGER,
                completed_at INTEGER, output_tokens INTEGER, status TEXT, query_source TEXT);
            INSERT INTO model_usage VALUES('a','A','s',\(t),\(t+10),\(t+100),42,'completed','main_turn');
            INSERT INTO model_usage VALUES('b','B','s',\(t+400000),\(t+400010),\(t+400100),10,'completed','subagent');
            """, nil, nil, nil), SQLITE_OK)
        let dest = root.appendingPathComponent("usage.sqlite3")
        let monitor = try UsageMonitor(storageURL: dest, toolHome: root, environment: [:])
        let control = try UsageDatabase(url: dest)
        try control.execute("CREATE TRIGGER nope BEFORE INSERT ON usage_speed BEGIN SELECT RAISE(ABORT,'fixture'); END")
        do {
            _ = try await monitor.collectLedger(source, source: .zcode)
            XCTFail("The injected transaction failure was swallowed")
        } catch { XCTAssertTrue(error is UsageDatabaseError || error is UsageReadError) }
        XCTAssertEqual(try control.scalar("SELECT COUNT(*) FROM usage_speed"), 0)
        try control.execute("DROP TRIGGER nope")
        _ = try await monitor.collectLedger(source, source: .zcode)
        XCTAssertEqual(try control.scalar("SELECT COUNT(*) FROM usage_speed"), 2)
    }

    func testSpeedOwnershipAndInvalidReplaysKeepTheLastVerifiedSample() throws {
        let root = try makeTempRoot("speed-rewrite"); defer { try? FileManager.default.removeItem(at: root) }
        let now = Date()
        let db = try UsageDatabase(url: root.appendingPathComponent("usage.sqlite3"), clock: { now })
        let meter = UsageSpeedRow(id: "shared", source: .dsh, date: now, model: "A",
                                  outputTokens: 41, decodeMilliseconds: 500)
        let initial = try db.currentDataRevision()
        let first = UsageLogCursor(generation: "one")
        let second = UsageLogCursor(generation: "two")
        try db.commit([], cursor: first, id: "A", speed: [meter], sweep: true)
        let saved = try db.currentDataRevision()
        XCTAssertGreaterThan(saved, initial)
        try db.commit([], cursor: first, id: "B", speed: [meter], sweep: true)
        try db.commit([], cursor: second, id: "A", sweep: true)
        XCTAssertEqual(try db.scalar("SELECT COUNT(*) FROM usage_speed"), 1)
        try db.commit([], cursor: second, id: "B", sweep: true)
        XCTAssertEqual(try db.scalar("SELECT COUNT(*) FROM usage_speed"), 0)
        XCTAssertGreaterThan(try db.currentDataRevision(), saved)

        let good = UsageRecord(source: .dsh, eventID: "old", date: now, model: "A",
                               tokens: UsageTokens(input: 1, output: 3), project: nil)
        let invalid = UsageRecord(source: .dsh, eventID: "new", date: now.addingTimeInterval(7 * 86_400), model: "A",
                                  tokens: UsageTokens(input: 2, output: 4), project: nil)
        try db.commit([good], cursor: first, id: "A", speed: [meter], sweep: true)
        try db.commit([invalid], cursor: second, id: "A", sweep: true)
        XCTAssertEqual(try db.scalar("SELECT COUNT(*) FROM usage_events WHERE id='old'"), 1)
        XCTAssertEqual(try db.scalar("SELECT COUNT(*) FROM usage_speed"), 1)
        try db.commit([], cursor: second, id: "A", sweep: true)
        XCTAssertEqual(try db.scalar("SELECT COUNT(*) FROM usage_events"), 0)
        XCTAssertEqual(try db.scalar("SELECT COUNT(*) FROM usage_speed"), 0)
    }

    func testReadDescriptorLosesAuthorityWhenPathIsReplaced() throws {
        let root = try makeTempRoot("log-rotate"); defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("sample.jsonl")
        try Data("first".utf8).write(to: url)
        let version = try UsageFileVersion(url)
        let opened = try UsageDatabase.inputHandle(url)
        defer { try? opened.close() }
        XCTAssertEqual(try UsageFileVersion(opened), version)
        try Data("other".utf8).write(to: url, options: .atomic)
        XCTAssertNotEqual(try UsageFileVersion(url), version)
        XCTAssertNotEqual(try UsageFileVersion(url).identity, try UsageFileVersion(opened).identity)
    }

    func testSameLengthRewriteAwayFromTheTailReconcilesAndKeepsPartialLines() async throws {
        let root = try makeTempRoot("rewrite"); defer { try? FileManager.default.removeItem(at: root) }
        let home = root.appendingPathComponent("home")
        let sessions = home.appendingPathComponent(".codex/sessions/2026/12/05")
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        let file = sessions.appendingPathComponent("rollout-1.jsonl")
        let timestamp = ISO8601DateFormatter().string(from: Date.now.addingTimeInterval(-45))
        func event(_ n: Int) -> String {
            #"{"timestamp":"\#(timestamp)","type":"token_usage_record","payload":{"response_id":"r-\#(n)","usage":{"input_tokens":\#(n),"output_tokens":12}}}"#
        }
        let head = #"{"timestamp":"\#(timestamp)","type":"session_meta","payload":{"id":"session-one"}}"#
        let tail = #"{"timestamp":"\#(timestamp)","type":"response_item","payload":{"type":"function_call_output","output":"\#(String(repeating: "z", count: 512))"}}"#
        func rewrite(_ n: Int, partial: String = "") throws {
            let data = Data("\(head)\n\(event(n))\n\(tail)\n\(partial)".utf8)
            if !FileManager.default.fileExists(atPath: file.path) { try data.write(to: file) }
            let handle = try FileHandle(forWritingTo: file)
            defer { try? handle.close() }
            try handle.write(contentsOf: data)
            try handle.truncate(atOffset: UInt64(data.count))
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_787_000_000)],
                                                 ofItemAtPath: file.path)
        }
        try rewrite(100)
        let db = root.appendingPathComponent("usage.sqlite3")
        let monitor = try UsageMonitor(storageURL: db, toolHome: home, environment: [:])
        for src in UsageSource.allCases where src != .codex { _ = try await monitor.setEnabled(false, source: src) }
        func total() async throws -> Int64 {
            let snapshot = try await monitor.collect()
            return snapshot.summary(days: 7).tokens.total
        }
        let original = try await total()
        XCTAssertEqual(original, 112)
        try rewrite(200)
        let corrected = try await total()
        XCTAssertEqual(corrected, 212)
        let fragment = event(300)
        try rewrite(200, partial: String(fragment.dropLast(4)))
        let partial = try await total()
        XCTAssertEqual(partial, 212)
        let writer = try FileHandle(forWritingTo: file)
        _ = try writer.seekToEnd()
        try writer.write(contentsOf: Data((String(fragment.suffix(4)) + "\n").utf8))
        try writer.close()
        let combined = try await total()
        XCTAssertEqual(combined, 524)
        await monitor.stopDiscovery()
        let reopened = try UsageMonitor(storageURL: db, toolHome: home, environment: [:])
        let stable = try await reopened.collect()
        XCTAssertEqual(stable.summary(days: 7).tokens.total, 524)
        await reopened.stopDiscovery()
    }

    func testInvalidCalendarTimestampsCannotFallThroughToANormalizedDay() {
        XCTAssertThrowsError(try UsageLogParser.date("2026-02-30T12:00:00Z"))
        XCTAssertThrowsError(try UsageLogParser.date("2026-02-28T12:00:00Zbad"))
        XCTAssertThrowsError(try UsageLogParser.date("2026-02-28T12:00:00+05:61"))
    }

    func testLargeMultiFileCodexDrainsRapidlyInOnePass() async throws {
        let root = try makeTempRoot("codex-bulk"); defer { try? FileManager.default.removeItem(at: root) }
        let home = root.appendingPathComponent("home", isDirectory: true)
        let sessions = home.appendingPathComponent(".codex/sessions/2026/12/05", isDirectory: true)
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)

        let nowISO = ISO8601DateFormatter().string(from: Date.now)
        let noisyLine = Data("{\"timestamp\":\"\(nowISO)\",\"type\":\"response_item\",\"payload\":{\"type\":\"function_call_output\",\"output\":\"\(String(repeating: "A", count: 4096))\"}}\n".utf8)

        // Generate 8 files totaling ~35 MB of noisy Codex rollout lines + exact usage events
        for f in 0..<8 {
            var buf = Data()
            buf.reserveCapacity(4_500_000)
            buf.append(Data("{\"timestamp\":\"\(nowISO)\",\"type\":\"session_meta\",\"payload\":{\"id\":\"thread-\(f)\",\"cwd\":\"/tmp/p\"}}\n".utf8))
            buf.append(Data("{\"timestamp\":\"\(nowISO)\",\"type\":\"turn_context\",\"payload\":{\"model\":\"gpt-5\"}}\n".utf8))
            for _ in 0..<1000 { buf.append(noisyLine) }
            buf.append(Data("{\"timestamp\":\"\(nowISO)\",\"type\":\"token_usage_record\",\"payload\":{\"response_id\":\"r-\(f)\",\"usage\":{\"input_tokens\":1000,\"cached_input_tokens\":800,\"output_tokens\":200,\"reasoning_output_tokens\":50}}}\n".utf8))
            try buf.write(to: sessions.appendingPathComponent("rollout-\(f).jsonl"))
        }

        let dbURL = root.appendingPathComponent("usage.sqlite3")
        let monitor = try UsageMonitor(storageURL: dbURL, toolHome: home, environment: [:])
        for src in UsageSource.allCases where src != .codex { _ = try await monitor.setEnabled(false, source: src) }

        let t0 = DispatchTime.now().uptimeNanoseconds
        let snap = try await monitor.collect()
        let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1_000_000.0
        XCTAssertTrue(snap.pendingSources.isEmpty, "35 MB across 8 Codex files must finish in 1 single collect round")
        XCTAssertEqual(snap.summary(days: 7).tokens.total, 8 * 1200)
        XCTAssertLessThan(elapsedMs, 2_000, "35 MB Codex parallel scan should complete well under 2s (took \(elapsedMs)ms)")
        await monitor.stopDiscovery()

        // Verify persisted replay headers + cursors make restart near-instant!
        let restarted = try UsageMonitor(storageURL: dbURL, toolHome: home, environment: [:])
        let t1 = DispatchTime.now().uptimeNanoseconds
        let snap2 = try await restarted.collect()
        let restartMs = Double(DispatchTime.now().uptimeNanoseconds - t1) / 1_000_000.0
        XCTAssertTrue(snap2.pendingSources.isEmpty)
        XCTAssertEqual(snap2.summary(days: 7).tokens.total, 8 * 1200)
        XCTAssertLessThan(restartMs, 500, "Restart warm check should hit persisted replay header cache")
        await restarted.stopDiscovery()
    }

    // MARK: - Factory / Droid Cached Token Semantics & Companion Updates

    func testDroidFactoryCachedSessionsAndCompanionUpdates() async throws {
        let root = try makeTempRoot("droid-factory"); defer { try? FileManager.default.removeItem(at: root) }
        let home = root.appendingPathComponent("home", isDirectory: true)
        let projectDir = home.appendingPathComponent(".factory/sessions/-Users-dev-work-AIBro", isDirectory: true)
        try FileManager.default.createDirectory(at: projectDir, withIntermediateDirectories: true)

        let nowISO = ISO8601DateFormatter().string(from: Date.now)
        let longTitle = String(repeating: "T", count: 700)

        // Session 1: Anthropic-style Factory tokenUsage where cacheReadTokens >> inputTokens,
        // cacheCreationTokens > 0, thinkingTokens <= outputTokens, and session_start cwd > byte 512.
        let s1Jsonl = projectDir.appendingPathComponent("sess-1.jsonl")
        let s1Settings = projectDir.appendingPathComponent("sess-1.settings.json")
        let s1Log = """
            {"type":"session_start","id":"sess-1","title":"\(longTitle)","cwd":"/Users/dev/work/AIBro"}
            {"type":"message","id":"m1","timestamp":"\(nowISO)","message":{"role":"user","content":"hi"}}
            {"type":"message","id":"m2","timestamp":"\(nowISO)","message":{"role":"assistant","content":"ok"}}
            """ + "\n"
        try Data(s1Log.utf8).write(to: s1Jsonl)
        let s1Meta = """
            {
              "model": "claude-opus-5-5",
              "tokenUsage": {
                "inputTokens": 42,
                "outputTokens": 14867,
                "cacheCreationTokens": 181478,
                "cacheReadTokens": 1878468,
                "thinkingTokens": 10411
              }
            }
            """
        try Data(s1Meta.utf8).write(to: s1Settings)

        // Session 2: provider where thinkingTokens > outputTokens (must fall back gracefully instead of dropping!)
        let s2Jsonl = projectDir.appendingPathComponent("sess-2.jsonl")
        let s2Settings = projectDir.appendingPathComponent("sess-2.settings.json")
        let s2Log = """
            {"type":"session_start","id":"sess-2","title":"short","cwd":"/Users/dev/work/AIBro"}
            {"type":"message","id":"m3","timestamp":"\(nowISO)","message":{"role":"assistant","content":"ok"}}
            """ + "\n"
        try Data(s2Log.utf8).write(to: s2Jsonl)
        let s2Meta = """
            {
              "model": "reasoning-ext",
              "tokenUsage": {
                "inputTokens": 100,
                "outputTokens": 200,
                "cacheCreationTokens": 50,
                "cacheReadTokens": 500,
                "thinkingTokens": 350
              }
            }
            """
        try Data(s2Meta.utf8).write(to: s2Settings)

        let dbURL = root.appendingPathComponent("usage.sqlite3")
        let monitor = try UsageMonitor(storageURL: dbURL, toolHome: home, environment: [:])
        for src in UsageSource.allCases where src != .droid { _ = try await monitor.setEnabled(false, source: src) }

        let snap = try await monitor.collect()
        let droidStatus = try XCTUnwrap(snap.sources.first { $0.source == .droid })
        XCTAssertEqual(droidStatus.incomplete, false, "Cached Factory sessions must not fail with UsageReadError.incompatible")
        XCTAssertEqual(droidStatus.pending, false)

        let summary = snap.summary(days: 7)
        // Session 1: input = 42 + 181478 + 1878468 = 2059988, output = 14867, reasoning = 10411
        // Session 2: input = 100 + 50 + 500 = 650, output = 200 + 350 = 550, reasoning = 350
        XCTAssertEqual(summary.tokens.input, 2_059_988 + 650)
        XCTAssertEqual(summary.tokens.output, 14_867 + 550)
        XCTAssertEqual(summary.tokens.cacheRead, 1_878_468 + 500)
        XCTAssertEqual(summary.tokens.cacheWrite, 181_478 + 50)
        XCTAssertEqual(summary.tokens.reasoning, 10_411 + 350)

        XCTAssertTrue(
            snap.records.contains { $0.source == .droid && ($0.project?.hasPrefix("AIBro") == true) },
            "Long session_start title must not hide cwd project attribution"
        )

        // Now update ONLY sess-1.settings.json (leaving sess-1.jsonl untouched) -> must update live!
        let s1MetaUpdated = """
            {
              "model": "claude-opus-5-5",
              "tokenUsage": {
                "inputTokens": 50,
                "outputTokens": 15000,
                "cacheCreationTokens": 190000,
                "cacheReadTokens": 2000000,
                "thinkingTokens": 10500
              }
            }
            """
        try Data(s1MetaUpdated.utf8).write(to: s1Settings)
        try FileManager.default.setAttributes([.modificationDate: Date.now.addingTimeInterval(2)], ofItemAtPath: s1Settings.path)

        let snap2 = try await monitor.collect()
        let summary2 = snap2.summary(days: 7)
        // Session 1 updated: input = 50 + 190000 + 2000000 = 2190050, output = 15000
        XCTAssertEqual(summary2.tokens.input, 2_190_050 + 650)
        XCTAssertEqual(summary2.tokens.output, 15_000 + 550)
        XCTAssertEqual(summary2.tokens.cacheRead, 2_000_000 + 500)
        XCTAssertEqual(summary2.tokens.cacheWrite, 190_000 + 50)

        await monitor.stopDiscovery()
    }

    // MARK: - Rolling 24h Window, Magpie Model Breakdown & Grouped Menu Bar Popover (v1.1.3)

    func testRolling24hDashboardAndDeclarativePresenter() async throws {
        let root = try makeTempRoot("dashboard-24h"); defer { try? FileManager.default.removeItem(at: root) }
        let home = root.appendingPathComponent("home", isDirectory: true)
        let droidDir = home.appendingPathComponent(".factory/sessions/-Users-dev-work-AIBro", isDirectory: true)
        let codexDir = home.appendingPathComponent(".codex/sessions/2026/12/06", isDirectory: true)
        try FileManager.default.createDirectory(at: droidDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: codexDir, withIntermediateDirectories: true)

        let now = Date.now
        let iso = ISO8601DateFormatter()
        let t2hAgo = iso.string(from: now.addingTimeInterval(-2 * 3_600))
        let t20hAgo = iso.string(from: now.addingTimeInterval(-20 * 3_600))
        let t27hAgo = iso.string(from: now.addingTimeInterval(-27 * 3_600))

        // Droid session 1 (2h ago -> inside 24h): kimi-k3
        try Data("""
            {"type":"session_start","id":"d1","cwd":"/Users/dev/work/AIBro"}
            {"type":"message","id":"m1","timestamp":"\(t2hAgo)","message":{"role":"assistant","content":"ok"}}
            """.utf8 + Data([10])).write(to: droidDir.appendingPathComponent("d1.jsonl"))
        try Data("""
            {"model":"kimi-k3","tokenUsage":{"inputTokens":10000,"outputTokens":5000,"cacheCreationTokens":40000,"cacheReadTokens":950000,"thinkingTokens":1000}}
            """.utf8).write(to: droidDir.appendingPathComponent("d1.settings.json"))

        // Droid session 2 (20h ago -> STILL inside rolling 24h even if yesterday!): claude-opus-5-5
        try Data("""
            {"type":"session_start","id":"d2","cwd":"/Users/dev/work/AIBro"}
            {"type":"message","id":"m2","timestamp":"\(t20hAgo)","message":{"role":"assistant","content":"ok"}}
            """.utf8 + Data([10])).write(to: droidDir.appendingPathComponent("d2.jsonl"))
        try Data("""
            {"model":"claude-opus-5-5","tokenUsage":{"inputTokens":2000,"outputTokens":3000,"cacheCreationTokens":8000,"cacheReadTokens":190000,"thinkingTokens":500}}
            """.utf8).write(to: droidDir.appendingPathComponent("d2.settings.json"))

        // Droid session 3 (27h ago -> EXCLUDED from rolling 24h, INCLUDED in 7d!)
        try Data("""
            {"type":"session_start","id":"d3","cwd":"/Users/dev/work/AIBro"}
            {"type":"message","id":"m3","timestamp":"\(t27hAgo)","message":{"role":"assistant","content":"ok"}}
            """.utf8 + Data([10])).write(to: droidDir.appendingPathComponent("d3.jsonl"))
        try Data("""
            {"model":"old-model","tokenUsage":{"inputTokens":50000,"outputTokens":1000,"cacheCreationTokens":0,"cacheReadTokens":0,"thinkingTokens":0}}
            """.utf8).write(to: droidDir.appendingPathComponent("d3.settings.json"))

        // Codex session (2h ago -> inside 24h with speed telemetry!)
        try Data("""
            {"timestamp":"\(t2hAgo)","type":"session_meta","payload":{"id":"cx1","cwd":"/Users/dev/work/AIBro"}}
            {"timestamp":"\(t2hAgo)","type":"turn_context","payload":{"model":"gpt-6.2-sol"}}
            {"timestamp":"\(t2hAgo)","type":"token_usage_record","payload":{"response_id":"r1","turn_id":"t1","usage":{"input_tokens":500000,"cached_input_tokens":450000,"output_tokens":2000,"reasoning_output_tokens":400}}}
            {"timestamp":"\(t2hAgo)","type":"event_msg","payload":{"type":"task_complete","turn_id":"t1","duration_ms":25000,"time_to_first_token_ms":5000}}
            """.utf8 + Data([10])).write(to: codexDir.appendingPathComponent("rollout-cx1.jsonl"))

        let dbURL = root.appendingPathComponent("usage.sqlite3")
        let monitor = try UsageMonitor(storageURL: dbURL, toolHome: home, environment: [:])
        for src in UsageSource.allCases where src != .droid && src != .codex {
            _ = try await monitor.setEnabled(false, source: src)
        }
        _ = try await monitor.collect()

        // 1. Verify rolling 24h includes 2h-ago and 20h-ago, excludes 27h-ago
        let dash24 = try await monitor.dashboardSummary(window: .hours24, now: now)
        XCTAssertEqual(dash24.window, .hours24)
        XCTAssertEqual(dash24.trendBuckets.count, 24)
        XCTAssertEqual(dash24.models.map(\.model), ["kimi-k3", "gpt-6.2-sol", "claude-opus-5-5"])
        XCTAssertFalse(dash24.models.contains { $0.model == "old-model" }, "27h-old event must be excluded from rolling 24h")
        // Verify exact totals: kimi (1_000_000 + 5_000) + codex (500_000 + 2_000) + claude (200_000 + 3_000) = 1_710_000
        XCTAssertEqual(dash24.totalTokens.total, 1_710_000)
        XCTAssertEqual(dash24.trendBuckets.reduce(0) { $0 + $1.totalTokens }, dash24.totalTokens.total)

        // 2. Verify 7d includes the 27h-ago session too
        let dash7 = try await monitor.dashboardSummary(window: .days7, now: now)
        XCTAssertEqual(dash7.trendBuckets.count, 7)
        XCTAssertTrue(dash7.models.contains { $0.model == "old-model" })
        XCTAssertEqual(dash7.totalTokens.total, 1_710_000 + 51_000)

        // 3. Verify minimalist page document (zero headerActions, no incomplete warning banner, no cost estimation, default 24h primary)
        let page = UsageDeclarativePresenter.pageDocument(summary: dash24, locale: "zh-Hans")
        XCTAssertEqual(page["title"] as? String, "AI 用量")
        let headerActions = try XCTUnwrap(page["headerActions"] as? [[String: Any]])
        XCTAssertTrue(headerActions.isEmpty, "Minimalist page must not clutter toolbar with custom settings/source buttons")
        let pageBlocks = try XCTUnwrap(page["blocks"] as? [[String: Any]])
        XCTAssertFalse(pageBlocks.contains { ($0["id"] as? String) == "page-incomplete" })
        let actionsBlock = try XCTUnwrap(pageBlocks.first { ($0["id"] as? String) == "usage-window-actions" })
        let actionItems = try XCTUnwrap(actionsBlock["items"] as? [[String: Any]])
        XCTAssertEqual(actionItems.first?["id"] as? String, "window.24h")
        XCTAssertEqual(actionItems.first?["style"] as? String, "primary")

        let modelBlock = try XCTUnwrap(pageBlocks.first { ($0["id"] as? String) == "page-magpie-models" })
        let modelRows = try XCTUnwrap(modelBlock["rows"] as? [[String: Any]])
        XCTAssertEqual(modelRows.count, 3)
        XCTAssertEqual(modelRows[0]["title"] as? String, "kimi-k3")
        XCTAssertNil(modelRows[0]["symbol"])
        XCTAssertEqual(modelRows[0]["progress"] as? Double, 1.0)
        // Verify ZERO cost estimation anywhere in serialized JSON
        let pageData = try JSONSerialization.data(withJSONObject: page)
        let pageJSON = String(decoding: pageData, as: UTF8.self)
        XCTAssertFalse(pageJSON.contains("$"), "Must never estimate or display currency costs")

        // 4. Verify grouped Tool -> Nested Model popover layout (Host v1.3.0+ native indentLevel tree)
        let popover = UsageDeclarativePresenter.popoverDocument(summary: dash24, locale: "zh-Hans")
        XCTAssertNil(popover["badge"])
        let popBlocks = try XCTUnwrap(popover["blocks"] as? [[String: Any]])
        let hierarchyBlock = try XCTUnwrap(popBlocks.first { ($0["id"] as? String) == "pop-tool-model-hierarchy" })
        let popRows = try XCTUnwrap(hierarchyBlock["rows"] as? [[String: Any]])
        // Expected order: Droid (1.208M) -> kimi-k3, claude-opus-5-5 -> Codex (502K) -> gpt-6.2-sol
        let titles = popRows.compactMap { $0["title"] as? String }
        XCTAssertEqual(titles, [
            "Droid",
            "├ kimi-k3",
            "└ claude-opus-5-5",
            "Codex",
            "└ gpt-6.2-sol",
        ])
        XCTAssertNil(popRows[0]["indentLevel"])
        XCTAssertEqual(popRows[1]["indentLevel"] as? Int, 1)
        XCTAssertEqual(popRows[2]["indentLevel"] as? Int, 1)
        XCTAssertNil(popRows[3]["indentLevel"])
        XCTAssertEqual(popRows[4]["indentLevel"] as? Int, 1)
        XCTAssertEqual(popRows[0]["symbol"] as? String, "gearshape.2")
        XCTAssertNil(popRows[1]["symbol"])
        XCTAssertEqual(popRows[3]["symbol"] as? String, "terminal.fill")
        XCTAssertNil(popRows[4]["symbol"])

        // Verify legacy host (< 1.3.0) graceful arrow fallback and hostVersion detection
        XCTAssertTrue(UsageDeclarativePresenter.supportsHierarchicalListRows(hostVersion: nil))
        XCTAssertTrue(UsageDeclarativePresenter.supportsHierarchicalListRows(hostVersion: "1.3.0"))
        XCTAssertTrue(UsageDeclarativePresenter.supportsHierarchicalListRows(hostVersion: "1.3.2-dev"))
        XCTAssertTrue(UsageDeclarativePresenter.supportsHierarchicalListRows(hostVersion: "2.0.0"))
        XCTAssertFalse(UsageDeclarativePresenter.supportsHierarchicalListRows(hostVersion: "1.2.9"))
        XCTAssertFalse(UsageDeclarativePresenter.supportsHierarchicalListRows(hostVersion: "1.2.4"))
        let legacyPopover = UsageDeclarativePresenter.popoverDocument(
            summary: dash24,
            locale: "zh-Hans",
            supportsRowIndent: false
        )
        let legacyBlocks = try XCTUnwrap(legacyPopover["blocks"] as? [[String: Any]])
        let legacyHierarchy = try XCTUnwrap(legacyBlocks.first { ($0["id"] as? String) == "pop-tool-model-hierarchy" })
        let legacyRows = try XCTUnwrap(legacyHierarchy["rows"] as? [[String: Any]])
        XCTAssertEqual(legacyRows.compactMap { $0["title"] as? String }, [
            "Droid",
            "├ kimi-k3",
            "└ claude-opus-5-5",
            "Codex",
            "└ gpt-6.2-sol",
        ])

        // 5. Verify English locale & menu bar payload (halfwidth punctuation, zero CJK leaks)
        let menuBarEn = UsageDeclarativePresenter.menuBarPayload(summary: dash24, options: LocalUsageOptions(), locale: "en")
        XCTAssertEqual(menuBarEn["pluginName"] as? String, "AI Usage")
        XCTAssertEqual(menuBarEn["standardText"] as? String, "24h 1.71M")
        let tipEn = try XCTUnwrap(menuBarEn["tooltip"] as? String)
        XCTAssertTrue(tipEn.contains("AI Usage (Last 24h):"))
        XCTAssertFalse(tipEn.contains("（"))

        await monitor.stopDiscovery()
    }

    // MARK: - Magpie Collector Alignment Tests

    func testAntiGravityMagpieStepsSpeedCacheWriteModelNormalizationAndInsiders() async throws {
        let root = try makeTempRoot("ag-magpie"); defer { try? FileManager.default.removeItem(at: root) }
        let home = root.appendingPathComponent("home", isDirectory: true)
        let stableDB = home.appendingPathComponent(".gemini/antigravity/conversations/c1.db")
        let insidersDB = home.appendingPathComponent(".gemini/antigravity-insiders/conversations/c1.db")
        try FileManager.default.createDirectory(at: stableDB.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: insidersDB.deletingLastPathComponent(), withIntermediateDirectories: true)

        let now = Date.now
        let t0 = UInt64(now.timeIntervalSince1970) - 60

        func writeDB(_ path: URL, modelF19: String, modelF21: String, includeStepsOnly: Bool) throws {
            var db: OpaquePointer?
            XCTAssertEqual(sqlite3_open(path.path, &db), SQLITE_OK)
            defer { sqlite3_close(db) }
            XCTAssertEqual(sqlite3_exec(db, """
                CREATE TABLE gen_metadata(idx INTEGER PRIMARY KEY, data BLOB);
                CREATE TABLE steps(idx INTEGER PRIMARY KEY, metadata BLOB);
                """, nil, nil, nil), SQLITE_OK)
            // gen 0: model only (no usage in gen_metadata to verify steps-primary!)
            let genBlob = pbBytes(1, pbBytes(19, Data(modelF19.utf8)) + pbBytes(21, Data(modelF21.utf8)))
            var stmt: OpaquePointer?
            XCTAssertEqual(sqlite3_prepare_v2(db, "INSERT INTO gen_metadata VALUES(0,?)", -1, &stmt, nil), SQLITE_OK)
            _ = genBlob.withUnsafeBytes { sqlite3_bind_blob(stmt, 1, $0.baseAddress, Int32(genBlob.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self)) }
            XCTAssertEqual(sqlite3_step(stmt), SQLITE_DONE)
            sqlite3_finalize(stmt)

            // Multi-step response sharing "resp-shared":
            // step 1: began=t0, first=t0+2s, ended=t0+4s, partial output=100
            let u1 = pbScalar(2, 1000) + pbScalar(3, 100) + pbScalar(4, 200) + pbScalar(5, 3000) + pbScalar(9, 40) + pbBytes(11, Data("resp-shared".utf8))
            let s1 = pbBytes(1, pbScalar(1, t0)) + pbBytes(6, pbScalar(1, t0 + 2)) + pbBytes(7, pbScalar(1, t0 + 4)) + pbBytes(9, u1)
            // step 2: later step of same "resp-shared": ended=t0+7s, final output=500 (includes thinking=150), cacheWrite=200
            let u2 = pbScalar(2, 1000) + pbScalar(3, 500) + pbScalar(4, 200) + pbScalar(5, 3000) + pbScalar(9, 150) + pbBytes(11, Data("resp-shared".utf8))
            let s2 = pbBytes(1, pbScalar(1, t0 + 3)) + pbBytes(7, pbScalar(1, t0 + 7)) + pbBytes(9, u2) + pbBytes(20, pbScalar(3, 0))

            var stStmt: OpaquePointer?
            XCTAssertEqual(sqlite3_prepare_v2(db, "INSERT INTO steps VALUES(?,?)", -1, &stStmt, nil), SQLITE_OK)
            defer { sqlite3_finalize(stStmt) }
            for (idx, blob) in [(1, s1), (2, s2)] {
                sqlite3_reset(stStmt)
                sqlite3_bind_int(stStmt, 1, Int32(idx))
                _ = blob.withUnsafeBytes { sqlite3_bind_blob(stStmt, 2, $0.baseAddress, Int32(blob.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self)) }
                XCTAssertEqual(sqlite3_step(stStmt), SQLITE_DONE)
            }

            if includeStepsOnly {
                // Compaction step with no gen_metadata usage and no viewable_at/ended_at (untimed)
                let u3 = pbScalar(2, 400) + pbScalar(3, 100) + pbScalar(5, 5000) + pbBytes(11, Data("resp-compact".utf8))
                let s3 = pbBytes(1, pbScalar(1, t0 + 10)) + pbBytes(9, u3)
                sqlite3_reset(stStmt)
                sqlite3_bind_int(stStmt, 1, 3)
                _ = s3.withUnsafeBytes { sqlite3_bind_blob(stStmt, 2, $0.baseAddress, Int32(s3.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self)) }
                XCTAssertEqual(sqlite3_step(stStmt), SQLITE_DONE)
            }
        }

        // Stable uses deployment suffix `gemini-3.8-flash-n` -> normalized to `gemini-3.8-flash`
        try writeDB(stableDB, modelF19: "gemini-3.8-flash-n", modelF21: "Gemini 3.8 Flash (High)", includeStepsOnly: true)
        // Insiders shares the same `resp-shared` ID, must stay distinct!
        try writeDB(insidersDB, modelF19: "gemini-4-neon", modelF21: "Gemini 4 Neon (XHigh)", includeStepsOnly: false)

        let monitor = try UsageMonitor(storageURL: root.appendingPathComponent("usage.sqlite3"), toolHome: home, environment: [:])
        for src in UsageSource.allCases where src != .antigravity { _ = try await monitor.setEnabled(false, source: src) }
        let snap = try await monitor.collect()
        let status = try XCTUnwrap(snap.sources.first { $0.source == .antigravity })
        XCTAssertEqual(status.incomplete, false)

        let dash = try await monitor.dashboardSummary(window: .hours24, now: now)
        // Stable: resp-shared (in=1000+3000+200=4200, out=500 -> 4700) + resp-compact (in=5400, out=100 -> 5500) = 10200
        // Insiders: resp-shared (4700) -> grand total = 14900
        XCTAssertEqual(dash.totalTokens.total, 14_900)
        XCTAssertEqual(dash.totalTokens.cacheWrite, 400)
        XCTAssertEqual(dash.models.map(\.model), ["gemini-3.8-flash", "gemini-4-neon"])

        // Merged multi-step speed: began=t0, first=t0+2s (TTFT=2000ms), ended=t0+7s (total=7000ms, decode=5000ms), output=500 => 100 tok/s
        let flash = try XCTUnwrap(dash.models.first { $0.model == "gemini-3.8-flash" })
        let flashSpeed = try XCTUnwrap(flash.speed)
        XCTAssertEqual(flashSpeed.samples, 1)
        XCTAssertEqual(flashSpeed.outputTokens, 500)
        XCTAssertEqual(flashSpeed.decodeMilliseconds, 5_000)
        XCTAssertEqual(flashSpeed.ttftSumMilliseconds, 2_000)
        XCTAssertEqual(Int((flashSpeed.tokensPerSecond ?? 0).rounded()), 100)

        await monitor.stopDiscovery()
    }

    func testOpenCodeV2SchemaCompactionInheritanceSpeedAndMigration() async throws {
        let root = try makeTempRoot("opencode-v2"); defer { try? FileManager.default.removeItem(at: root) }
        let home = root.appendingPathComponent("home", isDirectory: true)
        let ocDir = home.appendingPathComponent(".local/share/opencode", isDirectory: true)
        try FileManager.default.createDirectory(at: ocDir, withIntermediateDirectories: true)
        let dbFile = ocDir.appendingPathComponent("opencode.db")

        let nowMs = Int64(Date.now.timeIntervalSince1970 * 1_000) - 30_000
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(dbFile.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        let sql = """
            CREATE TABLE kv(key TEXT PRIMARY KEY, value TEXT);
            CREATE TABLE session(id TEXT PRIMARY KEY, directory TEXT, time_created INTEGER, time_updated INTEGER);
            CREATE TABLE message(id TEXT PRIMARY KEY, session_id TEXT, time_created INTEGER, time_updated INTEGER, data TEXT);
            CREATE TABLE session_v2(id TEXT PRIMARY KEY, parent_id TEXT, directory TEXT, title TEXT, time_created INTEGER, time_updated INTEGER);
            CREATE TABLE session_message(id TEXT PRIMARY KEY, session_id TEXT, type TEXT, seq INTEGER, time_created INTEGER, time_updated INTEGER, data TEXT);
            INSERT INTO kv VALUES('migration.v1-v2', '{"phase":"completed"}');
            INSERT INTO session VALUES('s1', '/work/legacy', \(nowMs), \(nowMs));
            INSERT INTO message VALUES('m-old', 's1', \(nowMs), \(nowMs), '{"role":"assistant","modelID":"should-ignore-migrated","tokens":{"input":99999,"output":1}}');
            INSERT INTO session_v2 VALUES('s1', NULL, '/work/repo', 'v2 session', \(nowMs), \(nowMs + 5000));
            INSERT INTO session_message VALUES('m1', 's1', 'user', 1, \(nowMs), \(nowMs), '{"time":{"created":\(nowMs)}}');
            INSERT INTO session_message VALUES('m2', 's1', 'assistant', 2, \(nowMs + 1000), \(nowMs + 4000), '{"model":{"id":"gemini-3.8-flash","providerID":"opencode"},"tokens":{"input":1000,"output":200,"reasoning":100,"cache":{"read":500,"write":50}},"time":{"created":\(nowMs + 1000),"firstToken":\(nowMs + 2000),"completed":\(nowMs + 4000)}}');
            INSERT INTO session_message VALUES('m3', 's1', 'compaction', 3, \(nowMs + 5000), \(nowMs + 5000), '{"tokens":{"input":400,"output":0,"reasoning":50,"cache":{"read":100,"write":0}},"time":{"created":\(nowMs + 5000)}}');
            """
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)

        let monitor = try UsageMonitor(storageURL: root.appendingPathComponent("usage.sqlite3"), toolHome: home, environment: [:])
        for src in UsageSource.allCases where src != .opencode { _ = try await monitor.setEnabled(false, source: src) }
        let snap = try await monitor.collect()
        let status = try XCTUnwrap(snap.sources.first { $0.source == .opencode })
        XCTAssertEqual(status.incomplete, false)

        let dash = try await monitor.dashboardSummary(window: .hours24, now: Date.now)
        // m2: input(1000+500+50=1550) + output(200+100=300) = 1850
        // m3 compaction inherits "gemini-3.8-flash": input(400+100=500) + output(0+50=50) = 550
        // Total = 2400; legacy m-old ignored because migration.v1-v2 is completed!
        XCTAssertEqual(dash.totalTokens.total, 2_400)
        XCTAssertEqual(dash.models.map(\.model), ["gemini-3.8-flash"])
        XCTAssertEqual(dash.models[0].requests, 2)
        let speed = try XCTUnwrap(dash.models[0].speed)
        XCTAssertEqual(speed.samples, 1)
        XCTAssertEqual(speed.outputTokens, 300)
        XCTAssertEqual(speed.decodeMilliseconds, 2_000)
        XCTAssertEqual(speed.ttftSumMilliseconds, 1_000)
        await monitor.stopDiscovery()
    }

    func testZCodeForkDeduplicationAndAdaptiveReasoningAndMiniMaxSymlinkDedup() async throws {
        let root = try makeTempRoot("zcode-mcode"); defer { try? FileManager.default.removeItem(at: root) }
        let home = root.appendingPathComponent("home", isDirectory: true)
        let zcDir = home.appendingPathComponent(".zcode/cli/db", isDirectory: true)
        let mmDir = home.appendingPathComponent(".minimax/v2/sqlite", isDirectory: true)
        try FileManager.default.createDirectory(at: zcDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: mmDir, withIntermediateDirectories: true)
        // Symlink alias `~/.mavis -> ~/.minimax` must NOT mark mcode incomplete!
        try FileManager.default.createSymbolicLink(
            atPath: home.appendingPathComponent(".mavis").path,
            withDestinationPath: home.appendingPathComponent(".minimax").path
        )

        let nowMs = Int64(Date.now.timeIntervalSince1970 * 1_000) - 20_000
        var zdb: OpaquePointer?
        XCTAssertEqual(sqlite3_open(zcDir.appendingPathComponent("db.sqlite").path, &zdb), SQLITE_OK)
        defer { sqlite3_close(zdb) }
        XCTAssertEqual(sqlite3_exec(zdb, """
            CREATE TABLE message(id TEXT PRIMARY KEY, session_id TEXT, time_created INTEGER, time_updated INTEGER, data TEXT);
            INSERT INTO message VALUES('orig-1', 's1', \(nowMs), \(nowMs), '{"role":"assistant","modelId":"glm-5","tokens":{"input":1000,"output":200,"reasoning":50,"cache":{"read":400,"write":0}}}');
            INSERT INTO message VALUES('fork-1', 's2', \(nowMs), \(nowMs), '{"role":"assistant","modelId":"glm-5","tokens":{"input":1000,"output":200,"reasoning":50,"cache":{"read":400,"write":0}},"metadata":{"forkOrigin":{"sessionId":"s1","messageId":"orig-1"}}}');
            INSERT INTO message VALUES('reas-gt-out', 's1', \(nowMs + 1000), \(nowMs + 1000), '{"role":"assistant","model":{"id":"glm-5"},"tokens":{"input":500,"output":10,"reasoning":80,"cache":{"read":100,"write":0}}}');
            """, nil, nil, nil), SQLITE_OK)

        var mdb: OpaquePointer?
        XCTAssertEqual(sqlite3_open(mmDir.appendingPathComponent("runtime-state.sqlite").path, &mdb), SQLITE_OK)
        defer { sqlite3_close(mdb) }
        XCTAssertEqual(sqlite3_exec(mdb, """
            CREATE TABLE local_runtime_sessions(session_id TEXT PRIMARY KEY, project_workspace_dir TEXT, workspace_dir TEXT);
            CREATE TABLE local_runtime_token_usage(id INTEGER PRIMARY KEY, session_id TEXT, model TEXT, ts INTEGER, input_tokens INTEGER, output_tokens INTEGER, reasoning_tokens INTEGER, cache_read_tokens INTEGER, cache_write_tokens INTEGER);
            INSERT INTO local_runtime_token_usage VALUES(1, 'ms1', 'MiniMax-M2', \(nowMs), 300, 100, 0, 200, 0);
            """, nil, nil, nil), SQLITE_OK)

        let monitor = try UsageMonitor(storageURL: root.appendingPathComponent("usage.sqlite3"), toolHome: home, environment: [:])
        for src in UsageSource.allCases where src != .zcode && src != .mcode { _ = try await monitor.setEnabled(false, source: src) }
        let snap = try await monitor.collect()

        let zcStatus = try XCTUnwrap(snap.sources.first { $0.source == .zcode })
        let mmStatus = try XCTUnwrap(snap.sources.first { $0.source == .mcode })
        XCTAssertEqual(zcStatus.incomplete, false, "zCode adaptive reasoning + forkOrigin dedup must be complete")
        XCTAssertEqual(mmStatus.incomplete, false, "MiniMax ~/.mavis symlink alias must not mark incomplete")

        let dash = try await monitor.dashboardSummary(window: .hours24, now: Date.now)
        // orig-1: in=1000, out=200 => 1200 (fork-1 excluded!)
        // reas-gt-out: in=500, out=10+80=90 => 590 (model.id fallback -> glm-5)
        // mcode: in=300+200=500, out=100 => 600
        let zcTool = try XCTUnwrap(dash.tools.first { $0.source == .zcode })
        XCTAssertEqual(zcTool.tokens.total, 1_790)
        XCTAssertEqual(zcTool.requests, 2)
        let mmTool = try XCTUnwrap(dash.tools.first { $0.source == .mcode })
        XCTAssertEqual(mmTool.tokens.total, 600)
        await monitor.stopDiscovery()
    }

    func testDroidMagpieLastTimeForkSkipCustomModelAndPiCompactionSpeed() async throws {
        let root = try makeTempRoot("droid-pi-magpie"); defer { try? FileManager.default.removeItem(at: root) }
        let home = root.appendingPathComponent("home", isDirectory: true)
        let factoryRoot = home.appendingPathComponent(".factory", isDirectory: true)
        let droidDir = factoryRoot.appendingPathComponent("sessions/-work-proj", isDirectory: true)
        let piDir = home.appendingPathComponent(".pi/agent/sessions", isDirectory: true)
        try FileManager.default.createDirectory(at: droidDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: piDir, withIntermediateDirectories: true)

        // Global Factory settings.json with JSONC comment + customModels mapping
        try Data("""
            {
              // Custom relay entry
              "customModels": [
                {"id": "custom:Kimi-K3-[Relay]-0", "model": "kimi-k3-resolved"}
              ]
            }
            """.utf8).write(to: factoryRoot.appendingPathComponent("settings.json"))

        let now = Date.now
        let iso = ISO8601DateFormatter()
        let oldTime = iso.string(from: now.addingTimeInterval(-3 * 86_400))
        let recentTime = iso.string(from: now.addingTimeInterval(-1_800))

        // Forked Droid session: copied message from 3 days ago + real message 30m ago -> must show in 24h!
        try Data("""
            {"type":"session_start","id":"fork-sess","cwd":"/work/old","lastCwd":"/work/current","forkedAtMessageId":"copied-1"}
            {"type":"message","id":"copied-1","timestamp":"\(oldTime)","message":{"role":"user"}}
            {"type":"message","id":"real-1","timestamp":"\(recentTime)","message":{"role":"assistant"}}
            """.utf8 + Data([10])).write(to: droidDir.appendingPathComponent("fork-sess.jsonl"))
        try Data("""
            {"model":"custom:Kimi-K3-[Relay]-0","tokenUsage":{"inputTokens":1000,"outputTokens":400,"cacheCreationTokens":100,"cacheReadTokens":2000,"thinkingTokens":150}}
            """.utf8).write(to: droidDir.appendingPathComponent("fork-sess.settings.json"))

        // Pi/OMP session with model_change, compaction usage, and assistant message with ttft + duration
        try Data("""
            {"type":"session","id":"pi-s1","cwd":"/work/pi"}
            {"type":"model_change","model":"relay/deepseek-v4"}
            {"type":"message","id":"pm1","timestamp":"\(recentTime)","message":{"role":"assistant","model":"deepseek-v4","usage":{"input":500,"output":250,"cacheRead":100,"cacheWrite":0},"duration":6000,"ttft":1000}}
            {"type":"compaction","id":"pc1","timestamp":"\(recentTime)","usage":{"input":300,"output":50,"cacheRead":0,"cacheWrite":0}}
            """.utf8 + Data([10])).write(to: piDir.appendingPathComponent("pi-s1.jsonl"))

        let monitor = try UsageMonitor(storageURL: root.appendingPathComponent("usage.sqlite3"), toolHome: home, environment: [:])
        for src in UsageSource.allCases where src != .droid && src != .pi { _ = try await monitor.setEnabled(false, source: src) }
        let snap = try await monitor.collect()
        XCTAssertEqual(snap.sources.first { $0.source == .droid }?.incomplete, false)
        XCTAssertEqual(snap.sources.first { $0.source == .pi }?.incomplete, false)

        let dash = try await monitor.dashboardSummary(window: .hours24, now: now)
        let droidModel = try XCTUnwrap(dash.models.first { $0.model == "kimi-k3-resolved" })
        // Droid: in=1000+2000+100=3100, out=400 (includes thinking=150) => 3500
        XCTAssertEqual(droidModel.tokens.total, 3_500)
        XCTAssertTrue(snap.records.contains { $0.source == .droid && ($0.project?.hasPrefix("current") == true) })

        let piModel = try XCTUnwrap(dash.models.first { $0.model == "deepseek-v4" })
        // Pi: pm1(600+250=850) + pc1 compaction(300+50=350) = 1200
        XCTAssertEqual(piModel.tokens.total, 1_200)
        XCTAssertEqual(piModel.requests, 2)
        let piSpeed = try XCTUnwrap(piModel.speed)
        XCTAssertEqual(piSpeed.samples, 1)
        XCTAssertEqual(piSpeed.decodeMilliseconds, 5_000)
        XCTAssertEqual(piSpeed.ttftSumMilliseconds, 1_000)
        await monitor.stopDiscovery()
    }

    // MARK: - v1.2.0 Direction A Visual Contract, One-Screen Popover, 3-State Hero & Tool Drill-Down

    func testVisualContractOneScreenPopoverThreeStateHeroAndToolFilter() async throws {
        let root = try makeTempRoot("v120-visual"); defer { try? FileManager.default.removeItem(at: root) }
        let home = root.appendingPathComponent("home", isDirectory: true)
        let droidDir = home.appendingPathComponent(".factory/sessions/-Users-dev-work-AIBro", isDirectory: true)
        let codexDir = home.appendingPathComponent(".codex/sessions/2026/12/09", isDirectory: true)
        let piDir = home.appendingPathComponent(".pi/agent/sessions", isDirectory: true)
        try FileManager.default.createDirectory(at: droidDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: codexDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: piDir, withIntermediateDirectories: true)

        let now = Date.now
        let iso = ISO8601DateFormatter()
        let t1h = iso.string(from: now.addingTimeInterval(-3_600))
        let t3h = iso.string(from: now.addingTimeInterval(-3 * 3_600))
        let t6h = iso.string(from: now.addingTimeInterval(-6 * 3_600))
        let t30h = iso.string(from: now.addingTimeInterval(-30 * 3_600)) // preceding 24h baseline!

        // Preceding 24h baseline (30h ago) -> 1_000_000 tokens so period-over-period delta is computed factually
        try Data("""
            {"type":"session_start","id":"d-prev","cwd":"/Users/dev/work/AIBro"}
            {"type":"message","id":"mp1","timestamp":"\(t30h)","message":{"role":"assistant","content":"ok"}}
            """.utf8 + Data([10])).write(to: droidDir.appendingPathComponent("d-prev.jsonl"))
        try Data("""
            {"model":"kimi-k3","tokenUsage":{"inputTokens":50000,"outputTokens":50000,"cacheCreationTokens":0,"cacheReadTokens":900000,"thinkingTokens":10000}}
            """.utf8).write(to: droidDir.appendingPathComponent("d-prev.settings.json"))

        // Tool 1: Droid (3 models inside 24h to test <=6 row cap & Top-6 main page)
        for (idx, (model, cacheRead, out)) in [
            ("claude-opus-4-5-20251101", 1_500_000, 30_000),
            ("claude-sonnet-4-5", 600_000, 20_000),
            ("kimi-k3", 200_000, 10_000),
        ].enumerated() {
            try Data("""
                {"type":"session_start","id":"d-\(idx)","cwd":"/Users/dev/work/AIBro"}
                {"type":"message","id":"md-\(idx)","timestamp":"\(t1h)","message":{"role":"assistant","content":"ok"}}
                """.utf8 + Data([10])).write(to: droidDir.appendingPathComponent("d-\(idx).jsonl"))
            try Data("""
                {"model":"\(model)","tokenUsage":{"inputTokens":20000,"outputTokens":\(out),"cacheCreationTokens":40000,"cacheReadTokens":\(cacheRead),"thinkingTokens":5000}}
                """.utf8).write(to: droidDir.appendingPathComponent("d-\(idx).settings.json"))
        }

        // Tool 2: Codex (2 timed speed samples in different hours so speedTrend has >= 2 points)
        try Data("""
            {"timestamp":"\(t3h)","type":"session_meta","payload":{"id":"cx-a","cwd":"/Users/dev/work/AIBro"}}
            {"timestamp":"\(t3h)","type":"turn_context","payload":{"model":"gpt-5.3-codex"}}
            {"timestamp":"\(t3h)","type":"token_usage_record","payload":{"response_id":"ra1","turn_id":"ta1","usage":{"input_tokens":400000,"cached_input_tokens":340000,"output_tokens":3000,"reasoning_output_tokens":500}}}
            {"timestamp":"\(t3h)","type":"event_msg","payload":{"type":"task_complete","turn_id":"ta1","duration_ms":60000,"time_to_first_token_ms":10000}}
            {"timestamp":"\(t6h)","type":"token_usage_record","payload":{"response_id":"ra2","turn_id":"ta2","usage":{"input_tokens":200000,"cached_input_tokens":160000,"output_tokens":2000,"reasoning_output_tokens":400}}}
            {"timestamp":"\(t6h)","type":"event_msg","payload":{"type":"task_complete","turn_id":"ta2","duration_ms":30000,"time_to_first_token_ms":5000}}
            """.utf8 + Data([10])).write(to: codexDir.appendingPathComponent("rollout-cx-a.jsonl"))

        // Tool 3: Pi (4 additional models so total models = 8 > 6 to test collapsible Top-6!)
        for (idx, model) in ["gemini-3.8-pro", "gemini-3.8-flash", "deepseek-v4", "o4-mini"].enumerated() {
            try Data("""
                {"type":"session","id":"pi-\(idx)","cwd":"/work/pi"}
                {"type":"message","id":"pm-\(idx)","timestamp":"\(t1h)","message":{"role":"assistant","model":"\(model)","usage":{"input":10000,"output":2000,"cacheRead":8000,"cacheWrite":0},"duration":4000,"ttft":1000}}
                """.utf8 + Data([10])).write(to: piDir.appendingPathComponent("pi-\(idx).jsonl"))
        }

        let dbURL = root.appendingPathComponent("usage.sqlite3")
        let monitor = try UsageMonitor(storageURL: dbURL, toolHome: home, environment: [:])
        for src in UsageSource.allCases where src != .droid && src != .codex && src != .pi {
            _ = try await monitor.setEnabled(false, source: src)
        }
        _ = try await monitor.collect()

        let summary = try await monitor.dashboardSummary(window: .hours24, now: now)
        XCTAssertEqual(summary.previousPeriodTotalTokens, 1_000_000, "Preceding 24h baseline must be computed accurately")
        XCTAssertGreaterThanOrEqual(summary.speedTrend.count, 2, "Multiple timed speed buckets must populate speedTrend")
        XCTAssertEqual(summary.models.count, 8)
        XCTAssertEqual(summary.tools.count, 3)

        let allowedTones: Set<String> = ["neutral", "accent", "success", "warning", "critical"]
        let allowedVisualForms: Set<String> = ["track", "segments", "ring", "readout", "wash"]

        func assertDocumentContract(_ doc: [String: Any], label: String) throws {
            let blocks = try XCTUnwrap(doc["blocks"] as? [[String: Any]])
            let heroBlocks = blocks.filter { ($0["type"] as? String) == "hero" }
            XCTAssertLessThanOrEqual(heroBlocks.count, 1, "\(label): at most 1 hero per document")

            var primaryActionCount = 0
            for block in blocks {
                if let tone = block["tone"] as? String {
                    XCTAssertTrue(allowedTones.contains(tone), "\(label): invalid block tone '\(tone)'")
                }
                if let visual = block["visual"] as? [String: Any], let form = visual["form"] as? String {
                    XCTAssertTrue(allowedVisualForms.contains(form), "\(label): invalid visual.form '\(form)'")
                }
                if let unit = block["unit"] as? String, let val = block["value"] as? String {
                    XCTAssertTrue(val.hasSuffix(unit), "\(label): hero value '\(val)' must end with unit '\(unit)'")
                }
                if let items = block["items"] as? [[String: Any]] {
                    for item in items {
                        if (block["type"] as? String) == "actions", (item["style"] as? String) == "primary" {
                            primaryActionCount += 1
                        }
                        if let tone = item["tone"] as? String {
                            XCTAssertTrue(allowedTones.contains(tone), "\(label): invalid item tone '\(tone)'")
                        }
                        if let badgeTone = item["badgeTone"] as? String {
                            XCTAssertTrue(allowedTones.contains(badgeTone), "\(label): invalid badgeTone '\(badgeTone)'")
                        }
                        if let visual = item["visual"] as? [String: Any], let form = visual["form"] as? String {
                            XCTAssertTrue(allowedVisualForms.contains(form), "\(label): invalid item visual.form '\(form)'")
                        }
                        if let unit = item["unit"] as? String, let val = item["value"] as? String {
                            XCTAssertTrue(val.hasSuffix(unit), "\(label): card value '\(val)' must end with unit '\(unit)'")
                        }
                    }
                }
                if let rows = block["rows"] as? [[String: Any]] {
                    for row in rows {
                        if let bt = row["badgeTone"] as? String {
                            XCTAssertTrue(allowedTones.contains(bt), "\(label): invalid row badgeTone '\(bt)'")
                        }
                        if let action = row["action"] as? [String: Any], (action["style"] as? String) == "primary" {
                            primaryActionCount += 1
                        }
                    }
                }
            }
            XCTAssertEqual(primaryActionCount, 1, "\(label): must have strictly 1 primary action")
            let rawJSON = String(decoding: try JSONSerialization.data(withJSONObject: doc), as: UTF8.self)
            XCTAssertFalse(rawJSON.contains("$"), "\(label): must never estimate currency costs")
        }

        // 1. Popover one-screen rules
        let popover = UsageDeclarativePresenter.popoverDocument(summary: summary, locale: "zh-Hans")
        try assertDocumentContract(popover, label: "popover.idle")
        let popBlocks = try XCTUnwrap(popover["blocks"] as? [[String: Any]])
        XCTAssertEqual(popBlocks.map { $0["id"] as? String }, [
            "pop-window-actions",
            "pop-hero-24h",
            "pop-kpis",
            "pop-tool-model-hierarchy",
        ])
        let popActions = try XCTUnwrap(popBlocks[0]["items"] as? [[String: Any]])
        XCTAssertEqual(popActions.count, 5)
        XCTAssertEqual(popActions.compactMap { $0["id"] as? String }, ["menu.today", "menu.7d", "menu.30d", "menu.90d", "menu.all"])
        let popHero = popBlocks[1]
        XCTAssertTrue((popHero["title"] as? String)?.contains("+") == true, "Idle hero title must include factual period delta")
        let spark = try XCTUnwrap(popHero["sparkline"] as? [Double])
        XCTAssertEqual(spark.count, 24)
        let heroVisual = try XCTUnwrap(popHero["visual"] as? [String: Any])
        XCTAssertEqual(heroVisual["curveStyle"] as? String, "smooth")
        XCTAssertEqual(heroVisual["interactiveProbe"] as? Bool, true)
        let heroScale = try XCTUnwrap(heroVisual["scale"] as? [String: Any])
        XCTAssertEqual(heroScale["mode"] as? String, "raw")
        XCTAssertNotNil(heroScale["unit"] as? String)
        XCTAssertEqual((heroScale["labels"] as? [String])?.count, 24)

        // Legacy (< v2.8) popover retains 0...1 dual-track log1p sparkline fallback
        let legacyPopover = UsageDeclarativePresenter.popoverDocument(summary: summary, locale: "zh-Hans", capabilities: .legacyV27)
        let legacyHero = try XCTUnwrap((legacyPopover["blocks"] as? [[String: Any]])?.first { ($0["id"] as? String) == "pop-hero-24h" })
        let legacySpark = try XCTUnwrap(legacyHero["sparkline"] as? [Double])
        XCTAssertTrue(legacySpark.allSatisfy { $0 >= 0 && $0 <= 1 })
        XCTAssertEqual(legacySpark.max() ?? 0, 1.0, accuracy: 0.0001)
        let legacySpark2 = try XCTUnwrap(legacyHero["sparklineSecondary"] as? [Double])
        XCTAssertEqual(legacySpark2.count, legacySpark.count)
        XCTAssertEqual(legacySpark2.max() ?? 0, 1.0, accuracy: 0.0001)

        let popKPIItems = try XCTUnwrap(popBlocks[2]["items"] as? [[String: Any]])
        XCTAssertEqual(popKPIItems.count, 2)
        for card in popKPIItems {
            XCTAssertNil(card["detail"], "Popover compact 3-row cards must omit detail to stay within one screen")
            XCTAssertNotNil(card["symbol"])
            XCTAssertEqual((card["visual"] as? [String: Any])?["form"] as? String, "readout", "Both popover KPI cards must use symmetric readout form for v2.8.1 Row Weight Parity")
            XCTAssertNil(card["progress"], "Symmetric readout popover KPI cards must omit progress tracks")
        }
        let popRows = try XCTUnwrap(popBlocks[3]["rows"] as? [[String: Any]])
        XCTAssertLessThanOrEqual(popRows.count, 5, "Popover collapsed hierarchy must stay <= 5 rows for constant one-screen height across periods")
        for row in popRows {
            let rowID = (row["id"] as? String) ?? ""
            if rowID.hasPrefix("tool-"), !rowID.contains("-model::"), !rowID.hasSuffix("-more") {
                XCTAssertEqual((row["visual"] as? [String: Any])?["form"] as? String, "wash", "Parent Agent tool rows must carry wash proportion bands for visual separation")
                XCTAssertNotNil(row["progress"])
            }
            if (row["indentLevel"] as? Int) == 1 {
                XCTAssertNil(row["subtitle"], "Popover child rows must stay single-line (secondary metric in secondaryValue)")
                XCTAssertNil(row["progress"], "Popover child rows must omit progress/wash bars to avoid narrow smudges")
                XCTAssertEqual((row["visual"] as? [String: Any])?["form"] as? String, "readout")
                let childTitle = (row["title"] as? String) ?? ""
                XCTAssertTrue(childTitle.hasPrefix("├ ") || childTitle.hasPrefix("└ "), "Child model rows must carry explicit tree branch connector: '\(childTitle)'")
            }
        }
        let overflowRow = try XCTUnwrap(popRows.first(where: { ($0["id"] as? String) == "tools-overflow" }))
        XCTAssertEqual(overflowRow["symbol"] as? String, "square.stack.3d.up", "tools-overflow must carry an SF Symbol so left text aligns with tool rows")
        XCTAssertEqual((overflowRow["action"] as? [String: Any])?["id"] as? String, "popover.toggleExpand", "tools-overflow must be clickable to expand all tools")

        // Expanded popover reveals all tools + models + bottom Collapse control
        let popExpanded = UsageDeclarativePresenter.popoverDocument(summary: summary, locale: "zh-Hans", popoverExpanded: true)
        try assertDocumentContract(popExpanded, label: "popover.expanded")
        let popExpandedRows = try XCTUnwrap(((popExpanded["blocks"] as? [[String: Any]])?.first { ($0["id"] as? String) == "pop-tool-model-hierarchy" })?["rows"] as? [[String: Any]])
        XCTAssertGreaterThan(popExpandedRows.count, popRows.count, "Expanded popover must show remaining tools and models")
        XCTAssertEqual(popExpandedRows.last?["id"] as? String, "popover-tools-collapse")
        XCTAssertEqual((popExpandedRows.last?["action"] as? [String: Any])?["id"] as? String, "popover.toggleExpand")

        // 2. Three-state in-place morphing (same block ID `pop-hero` & `card-total`)
        let scanningState = UsageScanVisualState.scanning(progress: 0.62, currentSource: "Codex", completedSources: 18, totalSources: 30)
        let popScan = UsageDeclarativePresenter.popoverDocument(summary: summary, locale: "zh-Hans", scanState: scanningState)
        try assertDocumentContract(popScan, label: "popover.scanning")
        let popScanHero = try XCTUnwrap((popScan["blocks"] as? [[String: Any]])?.first { ($0["id"] as? String) == "pop-hero-24h" })
        XCTAssertEqual((popScanHero["visual"] as? [String: Any])?["form"] as? String, "segments")
        XCTAssertEqual((popScanHero["visual"] as? [String: Any])?["segments"] as? String, "auto")
        XCTAssertEqual(popScanHero["tone"] as? String, "accent")

        let doneState = UsageScanVisualState.completed(addedTokens: 42_000, totalSources: 30)
        let popDone = UsageDeclarativePresenter.popoverDocument(summary: summary, locale: "zh-Hans", scanState: doneState)
        try assertDocumentContract(popDone, label: "popover.done")
        let popDoneHero = try XCTUnwrap((popDone["blocks"] as? [[String: Any]])?.first { ($0["id"] as? String) == "pop-hero-24h" })
        XCTAssertEqual(popDoneHero["tone"] as? String, "success")
        XCTAssertEqual(popDoneHero["progress"] as? Double, 1.0)

        // 3. Main Page: no duplicate sparkline on card-total, collapsible Top-6 models, click-to-focus tool drill-down
        let page = UsageDeclarativePresenter.pageDocument(summary: summary, locale: "zh-Hans", modelsExpanded: false)
        try assertDocumentContract(page, label: "page.idle")
        let pageBlocks = try XCTUnwrap(page["blocks"] as? [[String: Any]])
        let kpis = try XCTUnwrap(pageBlocks.first { ($0["id"] as? String) == "page-bento-kpis" }?["items"] as? [[String: Any]])
        XCTAssertNil(kpis[0]["sparkline"], "Main page card-total must not duplicate page-trend-bars with another token sparkline")
        XCTAssertEqual((kpis[0]["visual"] as? [String: Any])?["form"] as? String, "readout")
        XCTAssertEqual((kpis[1]["visual"] as? [String: Any])?["form"] as? String, "ring")
        XCTAssertEqual((kpis[1]["visual"] as? [String: Any])?["dialStyle"] as? String, "arc270")
        XCTAssertEqual((kpis[1]["visual"] as? [String: Any])?["cardLayout"] as? String, "split")
        XCTAssertNil(kpis[2]["sparkline"], "Main page card-speed must omit tall sparkline to maintain v2.8.1 KPI Row Weight Parity")
        XCTAssertEqual((kpis[2]["visual"] as? [String: Any])?["form"] as? String, "readout")

        let modelRowsCollapsed = try XCTUnwrap(pageBlocks.first { ($0["id"] as? String) == "page-magpie-models" }?["rows"] as? [[String: Any]])
        XCTAssertEqual(modelRowsCollapsed.count, 7, "8 models collapsed should show Top 6 + 1 expand toggle row")
        XCTAssertEqual(modelRowsCollapsed.last?["id"] as? String, "models-toggle-expand")

        let pageExpanded = UsageDeclarativePresenter.pageDocument(summary: summary, locale: "zh-Hans", modelsExpanded: true)
        let modelRowsExpanded = try XCTUnwrap((pageExpanded["blocks"] as? [[String: Any]])?.first { ($0["id"] as? String) == "page-magpie-models" }?["rows"] as? [[String: Any]])
        XCTAssertEqual(modelRowsExpanded.count, 9, "Expanded should show all 8 models + 1 collapse toggle row")

        // 4. Single-tool focus drill-down keeps all tools switchable while filtering models & totals
        let codexFocused = try await monitor.dashboardSummary(window: .hours24, source: .codex, now: now)
        XCTAssertEqual(codexFocused.sourceFilter, .codex)
        XCTAssertEqual(codexFocused.models.map(\.model), ["gpt-5.3-codex"])
        XCTAssertEqual(codexFocused.tools.count, 3, "Tool list must keep all window tools visible for instant focus switching")
        XCTAssertGreaterThan(codexFocused.allToolsGrandTotal, codexFocused.totalTokens.total)

        let focusedPage = UsageDeclarativePresenter.pageDocument(summary: codexFocused, locale: "en")
        try assertDocumentContract(focusedPage, label: "page.focused.en")
        let focusedBlocks = try XCTUnwrap(focusedPage["blocks"] as? [[String: Any]])
        let filterCallout = try XCTUnwrap(focusedBlocks.first { ($0["id"] as? String) == "page-tool-filter" })
        XCTAssertEqual((filterCallout["action"] as? [String: Any])?["id"] as? String, "filter.clear")
        let focusedKPIs = try XCTUnwrap(focusedBlocks.first { ($0["id"] as? String) == "page-bento-kpis" }?["items"] as? [[String: Any]])
        let focusedTotalDetail = try XCTUnwrap(focusedKPIs[0]["detail"] as? String)
        XCTAssertFalse(focusedTotalDetail.contains("of total"), "Focused card-total detail must not repeat share already shown in badge")

        // 5. Menu bar smart model shortening & scanning pulse
        XCTAssertEqual(UsageDeclarativePresenter.shortModelName("claude-opus-4-5-20251101"), "opus-4-5")
        let topModelMenu = UsageDeclarativePresenter.menuBarPayload(
            summary: summary,
            options: LocalUsageOptions(menuBarMetric: "top_model"),
            locale: "en"
        )
        XCTAssertEqual(topModelMenu["symbol"] as? String, "chart.bar")
        XCTAssertTrue((topModelMenu["standardText"] as? String)?.hasPrefix("opus-4-5 ") == true)
        let scanMenu = UsageDeclarativePresenter.menuBarPayload(
            summary: summary,
            options: LocalUsageOptions(),
            locale: "zh-Hans",
            scanState: scanningState
        )
        XCTAssertEqual(scanMenu["symbol"] as? String, "arrow.triangle.2.circlepath")
        XCTAssertEqual(scanMenu["compactText"] as? String, "62%")

        // 6. Adaptive right-card fallback (no speed -> reasoning -> active scope, never dead "—")
        let reasoningOnlySummary = UsageDashboardSummary(
            window: .hours24,
            generatedAt: now,
            dataRevision: 1,
            totalTokens: UsageTokens(input: 100_000, output: 10_000, cacheRead: 80_000, cacheWrite: 5_000, reasoning: 4_000),
            totalRequests: 12,
            overallSpeed: nil,
            trendBuckets: summary.trendBuckets,
            models: summary.models,
            tools: summary.tools,
            sources: summary.sources,
            roots: []
        )
        let popReasoning = UsageDeclarativePresenter.popoverDocument(summary: reasoningOnlySummary, locale: "zh-Hans")
        let popReasoningCards = try XCTUnwrap((popReasoning["blocks"] as? [[String: Any]])?.first { ($0["id"] as? String) == "pop-kpis" }?["items"] as? [[String: Any]])
        XCTAssertEqual(popReasoningCards[1]["label"] as? String, "推理输出")
        XCTAssertNotEqual(popReasoningCards[1]["value"] as? String, "—")

        let noTimingNoReasoning = UsageDashboardSummary(
            window: .hours24,
            generatedAt: now,
            dataRevision: 1,
            totalTokens: UsageTokens(input: 100_000, output: 10_000, cacheRead: 50_000, cacheWrite: 0, reasoning: nil),
            totalRequests: 12,
            overallSpeed: nil,
            trendBuckets: summary.trendBuckets,
            models: summary.models,
            tools: summary.tools,
            sources: summary.sources,
            roots: []
        )
        let popActive = UsageDeclarativePresenter.popoverDocument(summary: noTimingNoReasoning, locale: "en")
        let popActiveCards = try XCTUnwrap((popActive["blocks"] as? [[String: Any]])?.first { ($0["id"] as? String) == "pop-kpis" }?["items"] as? [[String: Any]])
        XCTAssertEqual(popActiveCards[1]["label"] as? String, "Active")
        XCTAssertEqual(popActiveCards[1]["value"] as? String, "3 tools")
        XCTAssertEqual(popActiveCards[1]["unit"] as? String, "tools")

        await monitor.stopDiscovery()
    }

    // MARK: - v1.2.2 Host v2.7.1 Alignment (ui.activityState, Equal 60m Buckets, Index, Projects & Tail Accounting)

    func testHostV271ActivityStatePopoverBudgetEqual60mBucketsSpeedIndexAndProjects() async throws {
        let root = try makeTempRoot("v122-v271"); defer { try? FileManager.default.removeItem(at: root) }
        let home = root.appendingPathComponent("home", isDirectory: true)
        let codexDir = home.appendingPathComponent(".codex/sessions/2026/12/10", isDirectory: true)
        let piDir = home.appendingPathComponent(".pi/agent/sessions", isDirectory: true)
        try FileManager.default.createDirectory(at: codexDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: piDir, withIntermediateDirectories: true)

        // Pick a timestamp at :05 past the hour to prove rolling 24h uses equal 60m slices (no bar #0 >60m inflation).
        let baseNow = Date(timeIntervalSince1970: floor(Date.now.timeIntervalSince1970 / 3_600.0) * 3_600.0 + 300.0)
        let iso = ISO8601DateFormatter()
        let tOldestEdge = iso.string(from: baseNow.addingTimeInterval(-23 * 3_600 - 3_000)) // 23h50m ago -> must land in bucket 0
        let tRecentEdge = iso.string(from: baseNow.addingTimeInterval(-120))              // 2m ago -> must land in bucket 23
        let tMid = iso.string(from: baseNow.addingTimeInterval(-4 * 3_600))               // 4h ago -> timed speed sample

        // Codex sessions in project "AIBro"
        try Data("""
            {"timestamp":"\(tOldestEdge)","type":"session_meta","payload":{"id":"cx-edge","cwd":"/Users/dev/work/AIBro"}}
            {"timestamp":"\(tOldestEdge)","type":"turn_context","payload":{"model":"gpt-5.3-codex"}}
            {"timestamp":"\(tOldestEdge)","type":"token_usage_record","payload":{"response_id":"r-edge-0","turn_id":"t-edge-0","usage":{"input_tokens":120000,"cached_input_tokens":100000,"output_tokens":1000,"reasoning_output_tokens":200}}}
            {"timestamp":"\(tOldestEdge)","type":"event_msg","payload":{"type":"task_complete","turn_id":"t-edge-0","duration_ms":25000,"time_to_first_token_ms":5000}}
            {"timestamp":"\(tMid)","type":"token_usage_record","payload":{"response_id":"r-mid","turn_id":"t-mid","usage":{"input_tokens":80000,"cached_input_tokens":60000,"output_tokens":2000,"reasoning_output_tokens":300}}}
            {"timestamp":"\(tMid)","type":"event_msg","payload":{"type":"task_complete","turn_id":"t-mid","duration_ms":35000,"time_to_first_token_ms":5000}}
            {"timestamp":"\(tRecentEdge)","type":"token_usage_record","payload":{"response_id":"r-edge-23","turn_id":"t-edge-23","usage":{"input_tokens":50000,"cached_input_tokens":40000,"output_tokens":500,"reasoning_output_tokens":100}}}
            """.utf8 + Data([10])).write(to: codexDir.appendingPathComponent("rollout-v122.jsonl"))

        // Pi sessions in a second project "OmniLab" with 22 distinct models (total 23 models > 20)
        for i in 0..<22 {
            try Data("""
                {"type":"session","id":"pi-many-\(i)","cwd":"/Users/dev/work/OmniLab"}
                {"type":"message","id":"pm-many-\(i)","timestamp":"\(tRecentEdge)","message":{"role":"assistant","model":"bench-model-\(String(format: "%02d", i))","usage":{"input":2000,"output":500,"cacheRead":1000,"cacheWrite":0},"duration":5000,"ttft":1000}}
                """.utf8 + Data([10])).write(to: piDir.appendingPathComponent("pi-many-\(i).jsonl"))
        }

        let dbURL = root.appendingPathComponent("usage.sqlite3")
        let monitor = try UsageMonitor(storageURL: dbURL, toolHome: home, environment: [:])
        for src in UsageSource.allCases where src != .codex && src != .pi {
            _ = try await monitor.setEnabled(false, source: src)
        }
        _ = try await monitor.collect()

        // 1. Verify `usage_speed_time` SQLite index exists on usage_speed(ts)
        var rawDB: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(dbURL.path, &rawDB, SQLITE_OPEN_READONLY, nil), SQLITE_OK)
        defer { sqlite3_close(rawDB) }
        var idxStmt: OpaquePointer?
        XCTAssertEqual(
            sqlite3_prepare_v2(rawDB, "SELECT name FROM sqlite_master WHERE type='index' AND name='usage_speed_time'", -1, &idxStmt, nil),
            SQLITE_OK
        )
        defer { sqlite3_finalize(idxStmt) }
        XCTAssertEqual(sqlite3_step(idxStmt), SQLITE_ROW, "usage_speed_time index must be created automatically")

        // 2. Verify equal 60-minute rolling 24h buckets & exact sum conservation
        let summaryDefault = try await monitor.dashboardSummary(window: .hours24, includeProjects: false, now: baseNow)
        XCTAssertTrue(summaryDefault.projects.isEmpty, "includeProjects: false must skip project breakdown query")
        XCTAssertTrue(summaryDefault.hasProjects, "O(1) project attribution probe must detect recorded projects")
        XCTAssertEqual(summaryDefault.trendBuckets.count, 24)
        for idx in 0..<23 {
            let gap = summaryDefault.trendBuckets[idx + 1].start.timeIntervalSince(summaryDefault.trendBuckets[idx].start)
            XCTAssertEqual(gap, 3_600, accuracy: 0.001, "All 24 rolling buckets must be equal 60-minute windows")
        }
        XCTAssertGreaterThan(summaryDefault.trendBuckets[0].totalTokens, 0, "Event 23h50m ago must land in bucket 0")
        XCTAssertGreaterThan(summaryDefault.trendBuckets[23].totalTokens, 0, "Event 2m ago must land in bucket 23")
        XCTAssertEqual(
            summaryDefault.trendBuckets.reduce(0) { $0 + $1.totalTokens },
            summaryDefault.totalTokens.total,
            "24 rolling buckets must conserve total tokens strictly"
        )
        XCTAssertNotNil(summaryDefault.overallSpeed)
        XCTAssertGreaterThanOrEqual(summaryDefault.speedTrend.count, 2)

        // 3. Verify Host v2.7.1 `ui.activityState` (`state: running / done`), popover height-budget readout card, & menuBar `.completed` healthy tone
        let scanState = UsageScanVisualState.scanning(progress: 0.55, currentSource: "Codex", completedSources: 12, totalSources: 30)
        let doneState = UsageScanVisualState.completed(addedTokens: 18_000, totalSources: 30)

        let popIdle = UsageDeclarativePresenter.popoverDocument(summary: summaryDefault, locale: "zh-Hans")
        let popIdleBlocks = try XCTUnwrap(popIdle["blocks"] as? [[String: Any]])
        let popIdleHero = try XCTUnwrap(popIdleBlocks.first { ($0["id"] as? String) == "pop-hero-24h" })
        XCTAssertNil(popIdleHero["state"], "Idle hero omits state for zero host overhead")
        let popIdleCards = try XCTUnwrap(popIdleBlocks.first { ($0["id"] as? String) == "pop-kpis" }?["items"] as? [[String: Any]])
        let popSpeedCard = try XCTUnwrap(popIdleCards.first { ($0["id"] as? String) == "pop-speed" })
        XCTAssertNil(popSpeedCard["sparkline"], "380pt popover speed card must omit sparkline to fit v2.7.1 §5.1 one-screen budget")
        XCTAssertEqual((popSpeedCard["visual"] as? [String: Any])?["form"] as? String, "readout")

        let popScan = UsageDeclarativePresenter.popoverDocument(summary: summaryDefault, locale: "zh-Hans", scanState: scanState)
        let popScanHero = try XCTUnwrap((popScan["blocks"] as? [[String: Any]])?.first { ($0["id"] as? String) == "pop-hero-24h" })
        XCTAssertEqual(popScanHero["state"] as? String, "running")

        let popDone = UsageDeclarativePresenter.popoverDocument(summary: summaryDefault, locale: "zh-Hans", scanState: doneState)
        let popDoneHero = try XCTUnwrap((popDone["blocks"] as? [[String: Any]])?.first { ($0["id"] as? String) == "pop-hero-24h" })
        XCTAssertEqual(popDoneHero["state"] as? String, "done")

        let pageScan = UsageDeclarativePresenter.pageDocument(summary: summaryDefault, locale: "zh-Hans", scanState: scanState)
        let pageScanCard = try XCTUnwrap(
            ((pageScan["blocks"] as? [[String: Any]])?.first { ($0["id"] as? String) == "page-bento-kpis" }?["items"] as? [[String: Any]])?.first
        )
        XCTAssertEqual(pageScanCard["state"] as? String, "running")

        let pageDone = UsageDeclarativePresenter.pageDocument(summary: summaryDefault, locale: "zh-Hans", scanState: doneState)
        let pageDoneCard = try XCTUnwrap(
            ((pageDone["blocks"] as? [[String: Any]])?.first { ($0["id"] as? String) == "page-bento-kpis" }?["items"] as? [[String: Any]])?.first
        )
        XCTAssertEqual(pageDoneCard["state"] as? String, "done")

        let doneMenu = UsageDeclarativePresenter.menuBarPayload(summary: summaryDefault, options: LocalUsageOptions(), locale: "zh-Hans", scanState: doneState)
        XCTAssertEqual(doneMenu["symbol"] as? String, "checkmark.circle")
        XCTAssertEqual(doneMenu["tone"] as? String, "healthy", "Must emit canonical v1 'healthy' for v2.2.0–v2.7.1+ compatibility")
        XCTAssertEqual(doneMenu["gaugeFraction"] as? Double, 1.0)
        let idleMenuA = UsageDeclarativePresenter.menuBarPayload(summary: summaryDefault, options: LocalUsageOptions(), locale: "zh-Hans")
        let idleMenuB = UsageDeclarativePresenter.menuBarPayload(summary: summaryDefault, options: LocalUsageOptions(), locale: "zh-Hans")
        XCTAssertEqual(UsageDeclarativePresenter.menuBarSignature(for: idleMenuA), UsageDeclarativePresenter.menuBarSignature(for: idleMenuB))
        XCTAssertNotEqual(UsageDeclarativePresenter.menuBarSignature(for: idleMenuA), UsageDeclarativePresenter.menuBarSignature(for: doneMenu))

        // 4. Verify honest >20 models expand copy & closed-accounting overflow row
        XCTAssertEqual(summaryDefault.models.count, 23)
        let pageCollapsed = UsageDeclarativePresenter.pageDocument(summary: summaryDefault, locale: "zh-Hans", modelsExpanded: false)
        let collapsedRows = try XCTUnwrap((pageCollapsed["blocks"] as? [[String: Any]])?.first { ($0["id"] as? String) == "page-magpie-models" }?["rows"] as? [[String: Any]])
        XCTAssertEqual(collapsedRows.count, 7)
        let expandTitle = try XCTUnwrap(collapsedRows.last?["title"] as? String)
        XCTAssertTrue(expandTitle.contains("20") && expandTitle.contains("23"), "Expand copy must disclose Top-20 cap when >20 models: got '\(expandTitle)'")

        let pageExpanded = UsageDeclarativePresenter.pageDocument(summary: summaryDefault, locale: "zh-Hans", modelsExpanded: true)
        let expandedRows = try XCTUnwrap((pageExpanded["blocks"] as? [[String: Any]])?.first { ($0["id"] as? String) == "page-magpie-models" }?["rows"] as? [[String: Any]])
        XCTAssertEqual(expandedRows.count, 22, "20 visible models + 1 tail-overflow accounting row + 1 collapse toggle row")
        XCTAssertEqual(expandedRows[20]["id"] as? String, "models-tail-overflow")
        XCTAssertEqual(expandedRows[21]["id"] as? String, "models-toggle-expand")

        // 5. Verify focused-tool main page subtitle does not mix global tool count with filtered model count
        let codexSummary = try await monitor.dashboardSummary(window: .hours24, source: .codex, includeProjects: false, now: baseNow)
        let focusedPage = UsageDeclarativePresenter.pageDocument(summary: codexSummary, locale: "en")
        let focusedSubtitle = try XCTUnwrap(focusedPage["subtitle"] as? String)
        XCTAssertTrue(focusedSubtitle.contains("Codex"), "Focused subtitle must name active tool: '\(focusedSubtitle)'")
        XCTAssertFalse(focusedSubtitle.contains("2 tools"), "Focused subtitle must not mix global tool count with focused models")

        // 6. Verify lightweight Projects distribution switch inside stable `page-tools-hierarchy` block
        let pageToolsMode = UsageDeclarativePresenter.pageDocument(summary: summaryDefault, locale: "zh-Hans", distributionMode: .tools)
        let toolsBlock = try XCTUnwrap((pageToolsMode["blocks"] as? [[String: Any]])?.first { ($0["id"] as? String) == "page-tools-hierarchy" })
        let toolsRows = try XCTUnwrap(toolsBlock["rows"] as? [[String: Any]])
        let toProjectsSwitch = try XCTUnwrap(toolsRows.first { ($0["id"] as? String) == "distribution-switch" })
        XCTAssertEqual((toProjectsSwitch["action"] as? [String: Any])?["id"] as? String, "distribution.projects")
        XCTAssertEqual((toProjectsSwitch["action"] as? [String: Any])?["style"] as? String, "quiet")

        let summaryWithProjects = try await monitor.dashboardSummary(window: .hours24, includeProjects: true, now: baseNow)
        XCTAssertEqual(summaryWithProjects.projects.count, 2)
        let pageProjectsMode = UsageDeclarativePresenter.pageDocument(summary: summaryWithProjects, locale: "zh-Hans", distributionMode: .projects)
        let projectsBlock = try XCTUnwrap((pageProjectsMode["blocks"] as? [[String: Any]])?.first { ($0["id"] as? String) == "page-tools-hierarchy" })
        let projectRows = try XCTUnwrap(projectsBlock["rows"] as? [[String: Any]])
        XCTAssertTrue(projectRows.contains { ($0["title"] as? String)?.hasPrefix("AIBro") == true })
        XCTAssertTrue(projectRows.contains { ($0["title"] as? String)?.hasPrefix("OmniLab") == true })
        let toToolsSwitch = try XCTUnwrap(projectRows.first { ($0["id"] as? String) == "distribution-switch" })
        XCTAssertEqual((toToolsSwitch["action"] as? [String: Any])?["id"] as? String, "distribution.tools")
        XCTAssertEqual((toToolsSwitch["action"] as? [String: Any])?["style"] as? String, "quiet")

        // 7. Verify visual width truncation helper protects narrow popover badges
        XCTAssertEqual(UsageDeclarativePresenter.truncateDisplayWidth("读 12.4M", maxUnits: 10), "读 12.4M")
        XCTAssertTrue(UsageDeclarativePresenter.truncateDisplayWidth("读取 123.4M 缓存", maxUnits: 10).hasSuffix("…"))

        await monitor.stopDiscovery()
    }

    // MARK: - v1.2.3 WAL Read-Only Non-Blocking Reader & Fast 30d Bucketing

    func testWALReadOnlyReaderStaysNonBlockingDuringHeavyCollectAndParity30d() async throws {
        let root = try makeTempRoot("wal-reader-30d"); defer { try? FileManager.default.removeItem(at: root) }
        let home = root.appendingPathComponent("home", isDirectory: true)
        let codexDir = home.appendingPathComponent(".codex/sessions/2026/12/10", isDirectory: true)
        let piDir = home.appendingPathComponent(".pi/agent/sessions", isDirectory: true)
        try FileManager.default.createDirectory(at: codexDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: piDir, withIntermediateDirectories: true)

        let now = Date.now
        let iso = ISO8601DateFormatter()

        // Seed initial Pi sessions spanning 25 days (both recent detail and multi-day rollup + speed rows)
        for dayOffset in [0, 3, 10, 18, 25] {
            let ts = iso.string(from: now.addingTimeInterval(-Double(dayOffset) * 86_400 - 1_800))
            var lines = "{\"type\":\"session\",\"id\":\"pi-d\(dayOffset)\",\"cwd\":\"/Users/dev/work/AIBro\"}\n"
            for seq in 0..<20 {
                lines += "{\"type\":\"message\",\"id\":\"m-\(dayOffset)-\(seq)\",\"timestamp\":\"\(ts)\",\"message\":{\"role\":\"assistant\",\"model\":\"claude-sonnet-4-5\",\"usage\":{\"input\":5000,\"output\":1000,\"cacheRead\":3000,\"cacheWrite\":0},\"duration\":12000,\"ttft\":2000}}\n"
            }
            try Data(lines.utf8).write(to: piDir.appendingPathComponent("pi-d\(dayOffset).jsonl"))
        }

        let dbURL = root.appendingPathComponent("usage.sqlite3")
        let monitor = try UsageMonitor(storageURL: dbURL, toolHome: home, environment: [:])
        for src in UsageSource.allCases where src != .codex && src != .pi {
            _ = try await monitor.setEnabled(false, source: src)
        }
        _ = try await monitor.collect()

        // Open independent WAL read-only reader on the same DB
        let reader = try UsageDashboardReader(storageURL: dbURL)

        // Verify exact bit-for-bit parity between UsageMonitor and UsageDashboardReader across all 3 windows
        for win in UsageDashboardWindow.allCases {
            let fromMonitor = try await monitor.dashboardSummary(window: win, includeProjects: true, now: now)
            let fromReader = try await reader.dashboardSummary(window: win, includeProjects: true, now: now)
            XCTAssertEqual(fromReader.totalTokens, fromMonitor.totalTokens, "Parity mismatch on \(win.rawValue)")
            XCTAssertEqual(fromReader.trendBuckets, fromMonitor.trendBuckets, "Bucket parity mismatch on \(win.rawValue)")
            XCTAssertEqual(fromReader.models, fromMonitor.models, "Model parity mismatch on \(win.rawValue)")
            XCTAssertEqual(fromReader.tools, fromMonitor.tools, "Tool parity mismatch on \(win.rawValue)")
            XCTAssertEqual(fromReader.projects, fromMonitor.projects, "Project parity mismatch on \(win.rawValue)")
            XCTAssertEqual(fromReader.overallSpeed, fromMonitor.overallSpeed, "Speed parity mismatch on \(win.rawValue)")
            XCTAssertEqual(fromReader.speedTrend, fromMonitor.speedTrend, "SpeedTrend parity mismatch on \(win.rawValue)")
            XCTAssertEqual(fromReader.previousPeriodTotalTokens, fromMonitor.previousPeriodTotalTokens)
        }

        // Now drop 6 heavy noisy Codex files (~24 MB) on disk so `monitor.collect()` actively scans & writes WAL,
        // and concurrently hammer `reader.dashboardSummary(window: .days30)` to prove zero SQLITE_BUSY / blocking!
        let nowISO = iso.string(from: now.addingTimeInterval(-300))
        let noisyLine = Data("{\"timestamp\":\"\(nowISO)\",\"type\":\"response_item\",\"payload\":{\"type\":\"function_call_output\",\"output\":\"\(String(repeating: "B", count: 4096))\"}}\n".utf8)
        for f in 0..<6 {
            var buf = Data()
            buf.reserveCapacity(4_200_000)
            buf.append(Data("{\"timestamp\":\"\(nowISO)\",\"type\":\"session_meta\",\"payload\":{\"id\":\"wal-cx-\(f)\",\"cwd\":\"/Users/dev/work/AIBro\"}}\n".utf8))
            buf.append(Data("{\"timestamp\":\"\(nowISO)\",\"type\":\"turn_context\",\"payload\":{\"model\":\"gpt-5.3-codex\"}}\n".utf8))
            for _ in 0..<950 { buf.append(noisyLine) }
            buf.append(Data("{\"timestamp\":\"\(nowISO)\",\"type\":\"token_usage_record\",\"payload\":{\"response_id\":\"wr-\(f)\",\"usage\":{\"input_tokens\":50000,\"cached_input_tokens\":40000,\"output_tokens\":2000,\"reasoning_output_tokens\":300}}}\n".utf8))
            try buf.write(to: codexDir.appendingPathComponent("rollout-wal-\(f).jsonl"))
        }

        let collectTask = Task { try await monitor.collect(scheduled: false) }
        var maxReadMs: Double = 0
        for _ in 0..<6 {
            let t0 = DispatchTime.now().uptimeNanoseconds
            let summary30 = try await reader.dashboardSummary(window: .days30, now: now)
            let readMs = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1_000_000.0
            maxReadMs = max(maxReadMs, readMs)
            XCTAssertGreaterThan(summary30.totalTokens.total, 0)
            XCTAssertEqual(summary30.trendBuckets.count, 30)
            XCTAssertEqual(summary30.trendBuckets.reduce(0) { $0 + $1.totalTokens }, summary30.totalTokens.total)
        }
        _ = try await collectTask.value
        XCTAssertLessThan(maxReadMs, 150.0, "WAL read-only 30d query during concurrent collect must stay fast (max=\(maxReadMs)ms)")

        // Post-collect read on the SAME read-only connection must immediately see the committed Codex tokens!
        let postCollect30 = try await reader.dashboardSummary(window: .days30, now: now)
        XCTAssertTrue(postCollect30.tools.contains { $0.source == .codex }, "WAL reader must immediately see newly committed WAL writes")

        await monitor.stopDiscovery()
    }

    // MARK: - v1.3.0 Host v2.8.0 Charts, 90d Window, 91d Heatmap, Composition, Fast-Path & Legacy Fallback

    func testHostV28ChartStylesRawScaleCompositionHeatmapAndLegacyFallback() async throws {
        // 1. Verify zero-allocation formatInteger edge cases
        XCTAssertEqual(UsageDeclarativePresenter.formatInteger(0), "0")
        XCTAssertEqual(UsageDeclarativePresenter.formatInteger(7), "7")
        XCTAssertEqual(UsageDeclarativePresenter.formatInteger(999), "999")
        XCTAssertEqual(UsageDeclarativePresenter.formatInteger(1_000), "1,000")
        XCTAssertEqual(UsageDeclarativePresenter.formatInteger(12_345), "12,345")
        XCTAssertEqual(UsageDeclarativePresenter.formatInteger(1_234_567_890), "1,234,567,890")

        let root = try makeTempRoot("v130-v28"); defer { try? FileManager.default.removeItem(at: root) }
        let home = root.appendingPathComponent("home", isDirectory: true)
        let codexDir = home.appendingPathComponent(".codex/sessions/2026/12/11", isDirectory: true)
        let piDir = home.appendingPathComponent(".pi/agent/sessions", isDirectory: true)
        try FileManager.default.createDirectory(at: codexDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: piDir, withIntermediateDirectories: true)

        let now = Date.now
        let iso = ISO8601DateFormatter()

        // Seed sessions across 0, 5, 20, 45, 75 days ago so 90d window and 91d heatmap have rich multi-month data!
        for (idx, dayOffset) in [0, 5, 20, 45, 75].enumerated() {
            let ts = iso.string(from: now.addingTimeInterval(-Double(dayOffset) * 86_400 - 1_800))
            let scale = (idx + 1) * 100_000
            let lines = """
            {"type":"session","id":"pi-90d-\(dayOffset)","cwd":"/Users/dev/work/AIBro"}
            {"type":"message","id":"m90-\(dayOffset)-1","timestamp":"\(ts)","message":{"role":"assistant","model":"claude-sonnet-4-5","usage":{"input":\(scale),"output":\(scale / 10),"cacheRead":\(scale * 4 / 5),"cacheWrite":\(scale / 20)},"duration":12000,"ttft":1500}}
            """
            try Data((lines + "\n").utf8).write(to: piDir.appendingPathComponent("pi-90d-\(dayOffset).jsonl"))
        }

        // Seed Codex with reasoning tokens + speed samples in last 24h
        let t2h = iso.string(from: now.addingTimeInterval(-2 * 3_600))
        let t5h = iso.string(from: now.addingTimeInterval(-5 * 3_600))
        try Data("""
            {"timestamp":"\(t2h)","type":"session_meta","payload":{"id":"cx-v28","cwd":"/Users/dev/work/AIBro"}}
            {"timestamp":"\(t2h)","type":"turn_context","payload":{"model":"gpt-5.3-codex"}}
            {"timestamp":"\(t2h)","type":"token_usage_record","payload":{"response_id":"rv28-1","turn_id":"tv28-1","usage":{"input_tokens":500000,"cached_input_tokens":420000,"output_tokens":4000,"reasoning_output_tokens":1200}}}
            {"timestamp":"\(t2h)","type":"event_msg","payload":{"type":"task_complete","turn_id":"tv28-1","duration_ms":50000,"time_to_first_token_ms":5000}}
            {"timestamp":"\(t5h)","type":"token_usage_record","payload":{"response_id":"rv28-2","turn_id":"tv28-2","usage":{"input_tokens":300000,"cached_input_tokens":240000,"output_tokens":3000,"reasoning_output_tokens":800}}}
            {"timestamp":"\(t5h)","type":"event_msg","payload":{"type":"task_complete","turn_id":"tv28-2","duration_ms":40000,"time_to_first_token_ms":4000}}
            """.utf8 + Data([10])).write(to: codexDir.appendingPathComponent("rollout-v28.jsonl"))

        let dbURL = root.appendingPathComponent("usage.sqlite3")
        let monitor = try UsageMonitor(storageURL: dbURL, toolHome: home, environment: [:])
        for src in UsageSource.allCases where src != .codex && src != .pi {
            _ = try await monitor.setEnabled(false, source: src)
        }
        _ = try await monitor.collect()

        let reader = try UsageDashboardReader(storageURL: dbURL)

        // 2. Verify 90d window + 91d heatmap exact parity between UsageMonitor and UsageDashboardReader
        let summary90Monitor = try await monitor.dashboardSummary(window: .days90, includeProjects: true, now: now)
        let summary90Reader = try await reader.dashboardSummary(window: .days90, includeProjects: true, now: now)
        XCTAssertEqual(summary90Reader.trendBuckets.count, 90)
        XCTAssertEqual(summary90Reader.totalTokens, summary90Monitor.totalTokens)
        XCTAssertEqual(summary90Reader.trendBuckets, summary90Monitor.trendBuckets)
        XCTAssertEqual(summary90Reader.speedTrendPoints, summary90Monitor.speedTrendPoints)
        XCTAssertNil(summary90Reader.previousPeriodTotalTokens, "90d window skips nonexistent 180d baseline query")
        XCTAssertEqual(summary90Reader.trendBuckets.reduce(0) { $0 + $1.totalTokens }, summary90Reader.totalTokens.total)

        let heatmapMonitor = try await monitor.dailyHeatmap(days: 91, now: now)
        let heatmapReader = try await reader.dailyHeatmap(days: 91, now: now)
        XCTAssertEqual(heatmapReader.count, 91)
        XCTAssertEqual(heatmapReader, heatmapMonitor)
        let activeHeatmapDays = heatmapReader.filter { $0.totalTokens > 0 }
        XCTAssertGreaterThanOrEqual(activeHeatmapDays.count, 4)
        XCTAssertTrue(heatmapReader.allSatisfy { (0...4).contains($0.level) })
        XCTAssertTrue(activeHeatmapDays.contains { $0.level == 4 }, "Peak day must reach heatmap intensity level 4")

        // Verify currentDataRevision() returns positive revision matching summary
        let liveRev = try await reader.currentDataRevision()
        XCTAssertEqual(liveRev, summary90Reader.dataRevision)

        // 3. Verify full Host v2.8.0 Main Page document structure
        let pageV28 = UsageDeclarativePresenter.pageDocument(
            summary: summary90Reader,
            locale: "zh-Hans",
            heatmapDays: heatmapReader,
            capabilities: .v28Full
        )
        let blocksV28 = try XCTUnwrap(pageV28["blocks"] as? [[String: Any]])
        XCTAssertEqual(blocksV28.map { $0["id"] as? String }, [
            "usage-window-actions",
            "page-bento-kpis",
            "page-trend-bars-90d",
            "page-token-composition-90d",
            "page-activity-heatmap",
            "page-magpie-models",
            "page-tools-hierarchy",
        ])

        // 3a. Verify 90d raw-scale skyline bars + short non-truncating valueText + benchmark
        let barsBlock = try XCTUnwrap(blocksV28.first { ($0["id"] as? String) == "page-trend-bars-90d" })
        let barItems = try XCTUnwrap(barsBlock["items"] as? [[String: Any]])
        XCTAssertEqual(barItems.count, 90)
        for bar in barItems {
            let vt = (bar["valueText"] as? String) ?? ""
            XCTAssertLessThanOrEqual(vt.count, 8, "Bar valueText must stay compact to prevent footer truncation: '\(vt)'")
            XCTAssertNotNil(bar["value"] as? Double)
        }
        let barVisual = try XCTUnwrap(barsBlock["visual"] as? [String: Any])
        XCTAssertEqual(barVisual["barStyle"] as? String, "skyline")
        XCTAssertEqual(barVisual["showBenchmark"] as? Bool, true)
        XCTAssertEqual(barVisual["interactiveProbe"] as? Bool, true)
        let barScale = try XCTUnwrap(barsBlock["scale"] as? [String: Any])
        XCTAssertEqual(barScale["mode"] as? String, "raw")
        XCTAssertEqual(barScale["unit"] as? String, "tok")
        XCTAssertEqual(barItems.compactMap { $0["value"] as? Double }, summary90Reader.trendBuckets.map { Double($0.totalTokens) })
        XCTAssertEqual((barScale["labels"] as? [String])?.count, 90)
        XCTAssertNotNil(barScale["benchmark"] as? Double)

        // 3b. Verify Token Composition sums strictly to total tokens with series1...series5
        // On Host v2.8.1+ (`supportsFiveColumnComposition == true`), all 5 non-zero segments emit independently;
        // on Host v2.8.0 (`supportsFiveColumnComposition == false`), output + reasoning merge to <= 4 segments.
        let compBlock = try XCTUnwrap(blocksV28.first { ($0["id"] as? String) == "page-token-composition-90d" })
        XCTAssertEqual(compBlock["type"] as? String, "composition")
        let segments = try XCTUnwrap(compBlock["segments"] as? [[String: Any]])
        XCTAssertEqual(segments.count, 5, "v2.8.1+ must emit all 5 non-zero token composition segments independently")
        let segmentSum = segments.reduce(0.0) { $0 + (($1["value"] as? Double) ?? 0) }
        XCTAssertEqual(segmentSum, Double(summary90Reader.totalTokens.total), accuracy: 1.0, "Composition segments must sum strictly to total tokens")
        XCTAssertTrue(segments.allSatisfy { ($0["series"] as? String)?.hasPrefix("series") == true })

        let capsV280 = UsageHostCapabilities.resolve(
            hostCapabilities: ["ui.bars", "ui.chartStyles", "ui.chartRawScale", "ui.composition", "ui.heatmap"],
            hostVersion: "2.8.0"
        )
        XCTAssertFalse(capsV280.supportsFiveColumnComposition)
        let capsV281 = UsageHostCapabilities.resolve(
            hostCapabilities: ["ui.bars", "ui.chartStyles", "ui.chartRawScale", "ui.composition", "ui.heatmap"],
            hostVersion: "2.8.1"
        )
        XCTAssertTrue(capsV281.supportsFiveColumnComposition)
        let pageV280 = UsageDeclarativePresenter.pageDocument(
            summary: summary90Reader,
            locale: "zh-Hans",
            heatmapDays: heatmapReader,
            capabilities: capsV280
        )
        let compV280 = try XCTUnwrap((pageV280["blocks"] as? [[String: Any]])?.first { ($0["id"] as? String) == "page-token-composition-90d" })
        XCTAssertEqual((compV280["segments"] as? [[String: Any]])?.count, 4, "v2.8.0 must merge output + reasoning into 4 columns")

        // 3c. Verify 91-day Activity Heatmap block appears on 30d/90d and is omitted on 24h/7d
        let hmBlock = try XCTUnwrap(blocksV28.first { ($0["id"] as? String) == "page-activity-heatmap" })
        XCTAssertEqual(hmBlock["type"] as? String, "heatmap")
        XCTAssertEqual(hmBlock["columns"] as? Int, 13)
        XCTAssertEqual(hmBlock["rows"] as? Int, 7)
        let hmCells = try XCTUnwrap(hmBlock["cells"] as? [[String: Any]])
        XCTAssertEqual(hmCells.count, 91)
        let hmSubtitle = try XCTUnwrap(hmBlock["subtitle"] as? String)
        let hmSummary = try XCTUnwrap(hmBlock["summary"] as? String)
        XCTAssertFalse(hmSubtitle.contains(hmSummary), "Heatmap subtitle must not duplicate summary legend text")
        XCTAssertTrue(hmSubtitle.contains("活跃日均"), "Heatmap subtitle should surface active-day average")

        let summary24ForHeatmap = try await reader.dashboardSummary(window: .hours24, now: now)
        let page24V28 = UsageDeclarativePresenter.pageDocument(
            summary: summary24ForHeatmap,
            locale: "zh-Hans",
            heatmapDays: heatmapReader,
            capabilities: .v28Full
        )
        let blocks24V28 = try XCTUnwrap(page24V28["blocks"] as? [[String: Any]])
        XCTAssertFalse(blocks24V28.contains { ($0["id"] as? String) == "page-activity-heatmap" }, "24h window must omit 13-week heatmap to keep payload compact and focused")

        let summary30ForLabels = try await reader.dashboardSummary(window: .days30, now: now)
        XCTAssertTrue(summary30ForLabels.trendBuckets.allSatisfy { $0.label.contains("/") }, "30d X-axis labels must use unified M/d format matching 7d & 90d")
        let page30V28 = UsageDeclarativePresenter.pageDocument(
            summary: summary30ForLabels,
            locale: "zh-Hans",
            heatmapDays: heatmapReader,
            capabilities: .v28Full
        )
        XCTAssertTrue(((page30V28["blocks"] as? [[String: Any]]) ?? []).contains { ($0["id"] as? String) == "page-activity-heatmap" }, "30d window must include 13-week heatmap")

        // 3d. Verify card-speed Row Weight Parity readout + peak detail + wash list rows + semantic model IDs
        let kpisV28 = try XCTUnwrap(blocksV28.first { ($0["id"] as? String) == "page-bento-kpis" }?["items"] as? [[String: Any]])
        let speedVisual = try XCTUnwrap(kpisV28[2]["visual"] as? [String: Any])
        XCTAssertEqual(speedVisual["form"] as? String, "readout")
        XCTAssertNil(kpisV28[2]["sparkline"], "card-speed must omit tall sparkline so all 3 KPI cards keep equal natural height")
        let speedDetail = try XCTUnwrap(kpisV28[2]["detail"] as? String)
        XCTAssertTrue(speedDetail.contains("次计时"), "card-speed detail should display timed sample count: '\(speedDetail)'")
        let modelRowsV28 = try XCTUnwrap(blocksV28.first { ($0["id"] as? String) == "page-magpie-models" }?["rows"] as? [[String: Any]])
        XCTAssertTrue((modelRowsV28[0]["id"] as? String)?.hasPrefix("model::") == true)
        XCTAssertEqual((modelRowsV28[0]["visual"] as? [String: Any])?["form"] as? String, "wash")

        // 3e. Verify v1.3.1 helpers: consistent unit formatting, hostAutoRefreshesPopoverAfterAction,
        // focused empty-state filter.clear recovery, and >5 collapsible tool list
        XCTAssertEqual(UsageDeclarativePresenter.formatCompactTokens(3_000_000_000), "3B")
        XCTAssertEqual(UsageDeclarativePresenter.formatCompactTokens(5_840_000_000), "5.84B")
        XCTAssertTrue(UsageDeclarativePresenter.hostAutoRefreshesPopoverAfterAction(hostVersion: "2.8.1"))
        XCTAssertTrue(UsageDeclarativePresenter.hostAutoRefreshesPopoverAfterAction(hostVersion: "2.7.3"))
        XCTAssertFalse(UsageDeclarativePresenter.hostAutoRefreshesPopoverAfterAction(hostVersion: "2.7.2"))
        XCTAssertFalse(UsageDeclarativePresenter.hostAutoRefreshesPopoverAfterAction(hostVersion: nil))

        let focusedEmptySummary = UsageDashboardSummary(
            window: .hours24,
            sourceFilter: .claudeCode,
            generatedAt: now,
            dataRevision: 1,
            totalTokens: UsageTokens(input: 0, output: 0, cacheRead: 0, cacheWrite: 0),
            allToolsGrandTotal: summary24ForHeatmap.totalTokens.total,
            totalRequests: 0,
            overallSpeed: nil,
            trendBuckets: summary24ForHeatmap.trendBuckets,
            models: [],
            tools: summary24ForHeatmap.tools,
            sources: summary24ForHeatmap.sources,
            roots: []
        )
        let focusedEmptyPage = UsageDeclarativePresenter.pageDocument(summary: focusedEmptySummary, locale: "zh-Hans")
        let emptyBlock = try XCTUnwrap((focusedEmptyPage["blocks"] as? [[String: Any]])?.first { ($0["id"] as? String) == "page-empty" })
        XCTAssertEqual((emptyBlock["action"] as? [String: Any])?["id"] as? String, "filter.clear", "Focused empty state must provide filter.clear recovery action")

        let syntheticTools: [UsageToolGroupRow] = [
            .codex, .claudeCode, .zcode, .gemini, .pi, .opencode, .kiro
        ].enumerated().map { idx, src in
            UsageToolGroupRow(
                source: src,
                tokens: UsageTokens(input: Int64(7 - idx) * 100_000, output: 10_000, cacheRead: 50_000, cacheWrite: 0),
                requests: 10,
                models: []
            )
        }
        let manyToolsSummary = UsageDashboardSummary(
            window: .days90,
            sourceFilter: .kiro,
            generatedAt: now,
            dataRevision: 1,
            totalTokens: UsageTokens(input: 2_800_000, output: 70_000, cacheRead: 350_000, cacheWrite: 0),
            allToolsGrandTotal: 3_220_000,
            totalRequests: 70,
            overallSpeed: nil,
            trendBuckets: summary90Reader.trendBuckets,
            models: summary90Reader.models,
            tools: syntheticTools,
            hasProjects: true,
            sources: summary90Reader.sources,
            roots: []
        )
        let collapsedToolsPage = UsageDeclarativePresenter.pageDocument(
            summary: manyToolsSummary,
            locale: "zh-Hans",
            toolsExpanded: false
        )
        let collapsedToolRows = try XCTUnwrap((collapsedToolsPage["blocks"] as? [[String: Any]])?.first { ($0["id"] as? String) == "page-tools-hierarchy" }?["rows"] as? [[String: Any]])
        XCTAssertEqual(collapsedToolRows.count, 7, "7 tools collapsed = 5 tool rows (including focused #7) + 1 toggle + 1 projects switch")
        XCTAssertTrue(collapsedToolRows.contains { ($0["id"] as? String) == "tool-summary-kiro" }, "Focused tool ranked >5 must remain visible when collapsed")
        XCTAssertTrue(collapsedToolRows.contains { ($0["id"] as? String) == "tools-toggle-expand" })
        let expandedToolsPage = UsageDeclarativePresenter.pageDocument(
            summary: manyToolsSummary,
            locale: "zh-Hans",
            toolsExpanded: true
        )
        let expandedToolRows = try XCTUnwrap((expandedToolsPage["blocks"] as? [[String: Any]])?.first { ($0["id"] as? String) == "page-tools-hierarchy" }?["rows"] as? [[String: Any]])
        XCTAssertEqual(expandedToolRows.count, 9, "7 tools expanded = 7 tool rows + 1 collapse toggle + 1 projects switch")

        // 4. Verify menu bar `decode_speed` mode & concentric dual-arc `secondaryGaugeFraction`
        let summary24 = try await reader.dashboardSummary(window: .hours24, now: now)
        let speedMenu = UsageDeclarativePresenter.menuBarPayload(
            summary: summary24,
            options: LocalUsageOptions(menuBarMetric: "decode_speed"),
            locale: "en"
        )
        XCTAssertTrue((speedMenu["compactText"] as? String)?.hasSuffix("t/s") == true)
        XCTAssertTrue((speedMenu["standardText"] as? String)?.contains("tok/s") == true)
        XCTAssertTrue((speedMenu["tooltip"] as? String)?.contains("tok/s") == true)

        // 5. Verify clean legacy (< v2.8.0) graceful fallback
        let pageLegacy = UsageDeclarativePresenter.pageDocument(
            summary: summary90Reader,
            locale: "zh-Hans",
            heatmapDays: heatmapReader,
            capabilities: .legacyV27
        )
        let blocksLegacy = try XCTUnwrap(pageLegacy["blocks"] as? [[String: Any]])
        XCTAssertFalse(blocksLegacy.contains { ($0["type"] as? String) == "composition" })
        XCTAssertFalse(blocksLegacy.contains { ($0["type"] as? String) == "heatmap" })
        let kpisLegacy = try XCTUnwrap(blocksLegacy.first { ($0["id"] as? String) == "page-bento-kpis" }?["items"] as? [[String: Any]])
        XCTAssertEqual((kpisLegacy[1]["visual"] as? [String: Any])?["form"] as? String, "track")
        XCTAssertNil(kpisLegacy[2]["sparkline"], "Legacy card-speed also stays readout for KPI row height parity")
        XCTAssertEqual((kpisLegacy[2]["visual"] as? [String: Any])?["form"] as? String, "readout")
        let modelRowsLegacy = try XCTUnwrap(blocksLegacy.first { ($0["id"] as? String) == "page-magpie-models" }?["rows"] as? [[String: Any]])
        XCTAssertNil(modelRowsLegacy[0]["visual"], "Legacy host must not receive v2.8 wash visual override")

        await monitor.stopDiscovery()
    }
}


extension UsageEnginePerformanceAndParityTests {
    private func compressed(_ bytes: Data) throws -> Data {
        var output = Data(count: ZSTD_compressBound(bytes.count))
        let count = bytes.withUnsafeBytes { buffer in
            output.withUnsafeMutableBytes { target in
                ZSTD_compress(target.baseAddress, target.count, buffer.baseAddress, buffer.count, 1)
            }
        }
        guard ZSTD_isError(count) == 0 else { throw UsageReadError.incompatible }
        return output.prefix(count)
    }

    func testDSHCompressedHistoryIsLocalBoundedAndIndependentOfBrokenFiles() async throws {
        let root = try makeTempRoot("compressed")
        defer { try? FileManager.default.removeItem(at:root) }
        let folder = root.appendingPathComponent(".dsh/sessions/good")
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
        let file = folder.appendingPathComponent("session.jsonl.zstd")
        let date = Int(Date.now.timeIntervalSince1970) - 60
        let data = Data("""
        {"type":"session","id":"fixture","timestamp":\(date)}
        {"type":"assistant/message","seq":8,"timestamp":\(date),"data":{"usage":{"inputTokens":110,"outputTokens":23},"message":{"source":{"model":"test"}}}}
        """.utf8)
        let frame = try compressed(data)
        try frame.write(to:file)
        XCTAssertEqual(try UsageZstandard.decode(file),data)
        let monitor = try UsageMonitor(storageURL:root.appendingPathComponent("d.db"),toolHome:root,environment:[:])
        let one = try await monitor.collect()
        XCTAssertEqual(one.records.filter { $0.source == .dsh }.map(\.tokens.total),[133])
        XCTAssertFalse(one.sources.contains { $0.source == .dsh && $0.incomplete == true })
        let bad = root.appendingPathComponent(".dsh/sessions/bad/session.jsonl.zstd")
        try FileManager.default.createDirectory(at:bad.deletingLastPathComponent(),withIntermediateDirectories:true)
        try frame.dropLast().write(to:bad)
        XCTAssertThrowsError(try UsageZstandard.decode(bad))
        let partial = try await monitor.collect()
        XCTAssertTrue(partial.sources.contains { $0.source == .dsh && $0.incomplete == true })
        XCTAssertEqual(partial.records.filter { $0.source == .dsh }.map(\.tokens.total),[133])
        try Data().write(to:bad)
        XCTAssertThrowsError(try UsageZstandard.decode(bad))
        // A concatenation can cross both the decoder's output buffer and the 32 MiB cap.
        let plain = Data(repeating:0x61,count:1_048_576)
        let repeated = try compressed(plain)
        try (repeated + frame).write(to:bad)
        XCTAssertEqual(try UsageZstandard.decode(bad),plain + data)
        try Array(repeating:repeated,count:33).reduce(Data(),+).write(to:bad)
        XCTAssertThrowsError(try UsageZstandard.decode(bad)) { error in
            guard case UsageReadError.budget = error else { return XCTFail("expected a bounded decode") }
        }
    }

    func testWorkBuddyReasoningMustReconcileWithTheReportedTotal() throws {
        func output(_ o:Int, _ t:Int, _ total:Int?, _ second:Int? = nil) throws -> Int64? {
            var usage: [String:Any] = ["inputTokens":100,"outputTokens":o,"reasoningTokens":t]
            usage["totalTokens"] = total
            var raw = [String:Any]()
            raw["total_tokens"] = second
            let object: [String:Any] = ["type":"function_call","id":"m","timestamp":Date.now.timeIntervalSince1970,
                "providerData":["usage":usage,"rawUsage":raw]]
            var cursor = UsageLogCursor()
            return try UsageAdditionalLogs.decode(object,source:.workbuddy,cursor:&cursor).records.first?.tokens.output
        }
        XCTAssertEqual(try output(2,9,111,111),11)
        XCTAssertEqual(try output(9,2,111),11)
        XCTAssertEqual(try output(9,2,109),9)
        XCTAssertEqual(try output(9,2,nil),9)
        XCTAssertEqual(try output(9,2,111,109),9)
        XCTAssertThrowsError(try output(2,9,nil))
        XCTAssertThrowsError(try output(2,9,111,102))
    }

    func testWorkBuddyUpgradeVerifiesTheArchiveBeforeChangingOldTotals() async throws {
        for missing in [false,true] {
            let root = try makeTempRoot("sealed-workbuddy")
            defer { try? FileManager.default.removeItem(at:root) }
            let file = root.appendingPathComponent(".workbuddy/projects/test/history.jsonl")
            try FileManager.default.createDirectory(at:file.deletingLastPathComponent(),withIntermediateDirectories:true)
            let url = root.appendingPathComponent("work.db")
            let date = Int(Date.now.timeIntervalSince1970) - 36 * 86_400
            func line(_ id:String, _ o:Int, _ total:Int) -> String {
                #"{"type":"message","status":"completed","id":"\#(id)","timestamp":\#(date),"providerData":{"usage":{"inputTokens":100,"outputTokens":\#(o),"reasoningTokens":8,"totalTokens":\#(total)}}}"# + "\n"
            }
            // Seed a sealed event using the old decoder's inclusive output interpretation.
            try Data(line("known",16,116).utf8).write(to:file)
            do {
                let before = try UsageMonitor(storageURL:url,toolHome:root,environment:[:])
                _ = try await before.collect()
            }
            do {
                let db = try UsageDatabase(url:url)
                XCTAssertEqual(try db.scalar("SELECT COUNT(*) FROM usage_archived_ids WHERE source='workbuddy'"),1)
                try db.execute("DELETE FROM usage_settings WHERE id='workbuddy-totals-v2'")
            }
            let upgraded = try UsageMonitor(storageURL:url,toolHome:root,environment:[:])
            _ = try await upgraded.setEnabled(false,source:.workbuddy)
            if missing { try FileManager.default.removeItem(at:file) }
            else { try Data((line("known",16,124)+line("lost",2,110)).utf8).write(to:file) }
            _ = try await upgraded.collect()
            let db = try UsageDatabase(url:url)
            let total = "SELECT COALESCE(SUM(input+output),0) FROM usage_model_rollups WHERE source='workbuddy'"
            XCTAssertEqual(try db.scalar(total),116)
            _ = try await upgraded.setEnabled(true,source:.workbuddy)
            for _ in 0..<2 {
                let check = try await upgraded.collect()
                XCTAssertTrue(check.pendingSources.isEmpty)
                XCTAssertEqual(try db.scalar(total),missing ? 116 : 234)
                XCTAssertEqual(try db.scalar("SELECT COUNT(*) FROM usage_archived_ids WHERE source='workbuddy'"),missing ? 1 : 2)
            }
        }
    }

    func testCheckpointedAntiGravityCLIWithoutWALSidecarsIsReadable() async throws {
        let root = try makeTempRoot("cli")
        defer { try? FileManager.default.removeItem(at:root) }
        let path = root.appendingPathComponent(".gemini/antigravity-cli/conversations")
        try FileManager.default.createDirectory(at:path,withIntermediateDirectories:true)
        let file = path.appendingPathComponent("closed #1.db")
        let seed = root.appendingPathComponent("seed.db")
        var connection: OpaquePointer?
        XCTAssertEqual(sqlite3_open(seed.path,&connection),SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(connection,"PRAGMA journal_mode=WAL; CREATE TABLE gen_metadata(idx INTEGER,data BLOB); CREATE TABLE steps(idx INTEGER,metadata BLOB);",nil,nil,nil),SQLITE_OK)
        XCTAssertEqual(sqlite3_wal_checkpoint_v2(connection,nil,SQLITE_CHECKPOINT_TRUNCATE,nil,nil),SQLITE_OK)
        XCTAssertEqual(sqlite3_close(connection),SQLITE_OK)
        // macOS may keep empty WAL companions on close. Only the checkpointed main file is the fixture.
        try FileManager.default.copyItem(at:seed,to:file)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath:path.path),[file.lastPathComponent])
        let monitor = try UsageMonitor(storageURL:root.appendingPathComponent("cli.db"),toolHome:root,environment:[:])
        let scan = try await monitor.collect()
        XCTAssertFalse(scan.sources.contains { $0.source == .antigravity && $0.incomplete == true })
        XCTAssertTrue(scan.records.isEmpty)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath:path.path),[file.lastPathComponent])
    }
}
