import AIBroDomain
@testable import UsageEngine
import Foundation
import SQLite3
import XCTest

final class UsageEnginePerformanceAndParityTests: XCTestCase {
    private func makeTempRoot(_ name: String) throws -> URL {
        let packageRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let dir = packageRoot
            .appendingPathComponent(".build/test-scratch/\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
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

        let monitor = try UsageMonitor(storageURL: root.appendingPathComponent("usage.sqlite3"), toolHome: home)
        for src in UsageSource.allCases where src != .antigravity { _ = try await monitor.setEnabled(false, source: src) }

        let first = try await monitor.collect()
        XCTAssertTrue(first.pendingSources.isEmpty, "260 rows across 2 DBs should drain in a single collect round")
        XCTAssertEqual(first.summary(days: 7).tokens.total, 260 * 155)

        // Update trailing row & append 5 more rows in db1 (streaming growth + new rows)
        try writeAntiGravityDB(db1, prefix: "conv1", count: 255, output: 40, ownTimestamp: true)
        let updated = try await monitor.collect()
        XCTAssertTrue(updated.pendingSources.isEmpty)
        // Only the last 4 rechecked rows (246..249) + 5 new rows (250..254) get output=40 (+20 each on 4 rows, +175 on 5 new rows)
        XCTAssertGreaterThanOrEqual(updated.summary(days: 7).tokens.total, 260 * 155 + 5 * 175)
        await monitor.stopDiscovery()
    }

    // MARK: - Directory Pruning (Hermes tools/node_modules) & Horizon Fast-Skip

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

        let monitor = try UsageMonitor(storageURL: root.appendingPathComponent("usage.sqlite3"), toolHome: home)
        for src in UsageSource.allCases where src != .hermes { _ = try await monitor.setEnabled(false, source: src) }
        let snap = try await monitor.collect()
        let status = try XCTUnwrap(snap.sources.first { $0.source == .hermes })
        XCTAssertEqual(status.pending, false)
        XCTAssertEqual(status.incomplete, false)
        XCTAssertEqual(snap.summary(days: 7).tokens.total, 180)
        await monitor.stopDiscovery()
    }

    func testHorizonFastSkipSkipsAncientFilesAndResumesWhenAppended() async throws {
        let root = try makeTempRoot("horizon"); defer { try? FileManager.default.removeItem(at: root) }
        let home = root.appendingPathComponent("home", isDirectory: true)
        let dir = home.appendingPathComponent(".pi/agent/sessions", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let ancientFile = dir.appendingPathComponent("ancient.jsonl")
        let recentFile = dir.appendingPathComponent("recent.jsonl")
        let nowISO = ISO8601DateFormatter().string(from: Date.now)
        // Put intentionally malformed JSON in ancient file to prove horizon fast-skip didn't even open/parse it!
        try Data("NOT-JSON-ANCIENT-FILE\n".utf8).write(to: ancientFile)
        try FileManager.default.setAttributes([.modificationDate: Date.now.addingTimeInterval(-120 * 86_400)], ofItemAtPath: ancientFile.path)

        let recentContent = """
            {"type":"session","id":"recent-1"}
            {"type":"message","id":"m1","timestamp":"\(nowISO)","message":{"role":"assistant","model":"test-m","usage":{"input":100,"output":25}}}
            """ + "\n"
        try Data(recentContent.utf8).write(to: recentFile)

        let monitor = try UsageMonitor(storageURL: root.appendingPathComponent("usage.sqlite3"), toolHome: home)
        for src in UsageSource.allCases where src != .pi { _ = try await monitor.setEnabled(false, source: src) }
        let snap = try await monitor.collect()
        let piStatus = try XCTUnwrap(snap.sources.first { $0.source == .pi })
        XCTAssertEqual(piStatus.incomplete, false, "Ancient file (>94d mtime) should be fast-skipped without parsing")
        XCTAssertEqual(snap.summary(days: 7).tokens.total, 125)

        // Now rewrite ancientFile with valid recent usage (which updates its mtime to now) -> must be read!
        let revived = """
            {"type":"session","id":"revived-1"}
            {"type":"message","id":"m2","timestamp":"\(nowISO)","message":{"role":"assistant","model":"test-m","usage":{"input":40,"output":10}}}
            """ + "\n"
        try Data(revived.utf8).write(to: ancientFile)
        let snap2 = try await monitor.collect()
        XCTAssertEqual(snap2.summary(days: 7).tokens.total, 175)
        await monitor.stopDiscovery()
    }

    // MARK: - Large Multi-File Codex Drain in Single Collect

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
        let monitor = try UsageMonitor(storageURL: dbURL, toolHome: home)
        for src in UsageSource.allCases where src != .codex { _ = try await monitor.setEnabled(false, source: src) }

        let t0 = DispatchTime.now().uptimeNanoseconds
        let snap = try await monitor.collect()
        let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1_000_000.0
        XCTAssertTrue(snap.pendingSources.isEmpty, "35 MB across 8 Codex files must finish in 1 single collect round")
        XCTAssertEqual(snap.summary(days: 7).tokens.total, 8 * 1200)
        XCTAssertLessThan(elapsedMs, 2_000, "35 MB Codex parallel scan should complete well under 2s (took \(elapsedMs)ms)")
        await monitor.stopDiscovery()

        // Verify persisted replay headers + cursors make restart near-instant!
        let restarted = try UsageMonitor(storageURL: dbURL, toolHome: home)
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
        let monitor = try UsageMonitor(storageURL: dbURL, toolHome: home)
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
        let monitor = try UsageMonitor(storageURL: dbURL, toolHome: home)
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

        // 3. Verify Magpie page document (no cost estimation, default 24h primary, model bars + telemetry)
        let page = UsageDeclarativePresenter.pageDocument(summary: dash24, mode: .overview, locale: "zh-Hans")
        XCTAssertEqual(page["title"] as? String, "AI用量")
        let pageBlocks = try XCTUnwrap(page["blocks"] as? [[String: Any]])
        let actionsBlock = try XCTUnwrap(pageBlocks.first { ($0["id"] as? String) == "usage-window-actions" })
        let actionItems = try XCTUnwrap(actionsBlock["items"] as? [[String: Any]])
        XCTAssertEqual(actionItems.first?["id"] as? String, "window.24h")
        XCTAssertEqual(actionItems.first?["style"] as? String, "primary")

        let modelBlock = try XCTUnwrap(pageBlocks.first { ($0["id"] as? String) == "page-magpie-models" })
        let modelRows = try XCTUnwrap(modelBlock["rows"] as? [[String: Any]])
        XCTAssertEqual(modelRows.count, 3)
        XCTAssertEqual(modelRows[0]["title"] as? String, "kimi-k3")
        XCTAssertEqual(modelRows[0]["symbol"] as? String, "app.fill")
        XCTAssertEqual(modelRows[0]["progress"] as? Double, 1.0)
        // Verify ZERO cost estimation anywhere in serialized JSON
        let pageData = try JSONSerialization.data(withJSONObject: page)
        let pageJSON = String(decoding: pageData, as: UTF8.self)
        XCTAssertFalse(pageJSON.contains("$"), "Must never estimate or display currency costs")

        // 4. Verify Image-3 grouped Tool -> Nested Model popover layout
        let popover = UsageDeclarativePresenter.popoverDocument(summary: dash24, locale: "zh-Hans")
        let popBlocks = try XCTUnwrap(popover["blocks"] as? [[String: Any]])
        let hierarchyBlock = try XCTUnwrap(popBlocks.first { ($0["id"] as? String) == "pop-tool-model-hierarchy" })
        let popRows = try XCTUnwrap(hierarchyBlock["rows"] as? [[String: Any]])
        // Expected order: DROID (1.208M) -> kimi-k3, claude-opus-5-5 -> CODEX (502K) -> gpt-6.2-sol
        let titles = popRows.compactMap { $0["title"] as? String }
        XCTAssertEqual(titles, [
            "DROID",
            "    • kimi-k3",
            "    • claude-opus-5-5",
            "CODEX",
            "    • gpt-6.2-sol",
        ])
        XCTAssertEqual(popRows[0]["symbol"] as? String, "gearshape.2")
        XCTAssertEqual(popRows[3]["symbol"] as? String, "terminal.fill")

        // 5. Verify English locale & menu bar payload
        let menuBarEn = UsageDeclarativePresenter.menuBarPayload(summary: dash24, options: LocalUsageOptions(), locale: "en")
        XCTAssertEqual(menuBarEn["pluginName"] as? String, "AI Usage")
        XCTAssertEqual(menuBarEn["standardText"] as? String, "24h 1.7M")

        await monitor.stopDiscovery()
    }
}
