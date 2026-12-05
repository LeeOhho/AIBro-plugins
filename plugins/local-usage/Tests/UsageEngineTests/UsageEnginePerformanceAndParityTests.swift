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
}
