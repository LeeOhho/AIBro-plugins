import Foundation
import Testing
@testable import AttendanceCore

/// Disposable stand-in for the two installed files. Nothing is read from the user's home.
struct SQLFixture {
    typealias Wire = [String: Any]

    static func history() throws -> Wire {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/panlong-ready.json")
        let frame = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? Wire)
        return try #require(frame["history"] as? Wire)
    }

    static func line(_ history: Wire, ticket: String = "7") throws -> Data {
        let frame: Wire = ["kind": "history", "status": "ready", "ticket": ticket, "history": history]
        return try JSONSerialization.data(withJSONObject: frame) + Data([10])
    }

    let home: URL
    var python: URL { home.appendingPathComponent("Library/Application Support/PanlongCLI/runtime/python-venv/bin/python") }
    var adapter: URL { home.appendingPathComponent("Library/Application Support/PanlongSessionRefresh/AIBro/panel.py") }
    var hold: URL { home.appendingPathComponent("hold") }
    var calls: String { (try? String(contentsOf: home.appendingPathComponent("calls"), encoding: .utf8)) ?? "" }
    var reader: PanlongSQLReader { .init(home: home) }

    init() throws {
        let scratch = ProcessInfo.processInfo.environment["AIBRO_TEST_SCRATCH_ROOT"]
            .map { URL(fileURLWithPath: $0, isDirectory: true) } ?? FileManager.default.temporaryDirectory
        home = scratch.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    }

    func install() throws {
        for url in [python, adapter] {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        }
        // The script emulates the interpreter and treats the test adapter as plain NDJSON.
        let script = #"""
        #!/bin/sh
        [ "$#" = 5 ] && [ "$1" = -B ] && [ "$2" = -E ] && [ "$3" = -s ] || exit 2
        [ "$4" = "$HOME/Library/Application Support/PanlongSessionRefresh/AIBro/panel.py" ] || exit 3
        [ "$PLAYWRIGHT_BROWSERS_PATH" = "$HOME/Library/Application Support/PanlongCLI/runtime/ms-playwright" ] || exit 4
        [ -z "$AIBRO_TEST_SCRATCH_ROOT" ] && [ -z "$AIBRO_PLUGIN_DATA_DIR" ] || exit 5
        [ "$(/bin/ps -o pgid= -p "$$")" = "$(/bin/ps -o pgid= -p "$PPID")" ] || exit 6
        printf '%s\n' "$5" >> "$HOME/calls"
        printf '{"kind":"history","ticket":"%s","status":"loading","scanned":42,"oldest":null}\n' "${5##*:}"
        while [ -f "$HOME/hold" ]; do /bin/sleep 0.02; done
        /usr/bin/sed "s/TEST_TICKET/${5##*:}/g" "$4"
        """#
        try Data(script.utf8).write(to: python)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: python.path)
        var history = try Self.history()
        history["sql"] = "PRIVATE-SENTINEL"
        try Self.line(history, ticket: "TEST_TICKET").write(to: adapter)
    }
}

@Suite("Panlong daily SQL count")
struct PanlongSQLTests {
    let request = PanlongSQLReader.Request(now: ISO8601DateFormatter().date(from: "2026-02-03T04:00:00Z")!, ticket: 7)

    @Test("Only today's successful executions count, even if other days and submissions have different totals")
    func handoff() throws {
        let sample = try SQLFixture.history()
        #expect(sample["submitted"] as? Int == 4)
        #expect(sample["success"] as? Int == 3)
        let data = try SQLFixture.line(sample)
        #expect(PanlongSQLReader.decode(data, for: request) == .ready(count: 1, time: "12:00"))
        let midnight = ISO8601DateFormatter().date(from: "2026-01-31T16:00:00Z")!
        #expect(PanlongSQLReader.dayKey(midnight.addingTimeInterval(-1)) == "2026-01-31")
        #expect(PanlongSQLReader.dayKey(midnight) == "2026-02-01")
        #expect(PanlongSQLReader.decode(data, for: .init(now: midnight, ticket: 7)) == .failed(.incomplete))
        let empty: SQLFixture.Wire = [
            "month": "2026-02", "through": "2026-02-01", "checked": "2026-02-01 00:00:00",
            "submitted": 0, "success": 0, "active": 0, "engines": [], "records": [],
            "days": [["date": "2026-02-01", "count": 0]],
        ]
        let first = try SQLFixture.line(empty)
        #expect(PanlongSQLReader.decode(first, for: .init(now: midnight, ticket: 7)) == .ready(count: 0, time: "00:00"))
    }

    @Test("A verified zero is distinct from partial coverage, duplicate IDs and inconsistent totals")
    func reconciliation() throws {
        var zero = try SQLFixture.history()
        zero["through"] = "2026-02-02"
        zero["checked"] = "2026-02-02 23:59:59"
        zero["days"] = Array(try #require(zero["days"] as? [SQLFixture.Wire]).prefix(2))
        zero["records"] = Array(try #require(zero["records"] as? [SQLFixture.Wire]).suffix(2))
        zero["engines"] = [["name": "presto", "count": 2]]
        zero["submitted"] = 3
        zero["success"] = 2
        zero["active"] = 1
        let earlier = PanlongSQLReader.Request(now: ISO8601DateFormatter().date(from: "2026-02-02T15:59:59Z")!, ticket: 7)
        let data = try SQLFixture.line(zero)
        #expect(PanlongSQLReader.decode(data, for: earlier) == .ready(count: 0, time: "23:59"))
        #expect(PanlongSQLReader.decode(data, for: request) == .failed(.incomplete))

        let sample = try SQLFixture.history()
        var records = try #require(sample["records"] as? [SQLFixture.Wire])
        records[1]["id"] = records[2]["id"]
        let changes: [String: Any] = [
            "month": "2026-01", "through": "2026-02-02", "checked": "2026-02-03 25:01:00",
            "days": [["date": "2026-02-03", "count": 1]], "records": records,
            "engines": [["name": "presto", "count": 3]], "active": 1, "submitted": 2, "success": 4,
        ]
        for (key, bad) in changes {
            var changed = sample
            changed[key] = bad
            let badFrame = try SQLFixture.line(changed)
            #expect(PanlongSQLReader.decode(badFrame, for: request) == .failed(.incomplete), "\(key)")
        }
    }

    @Test("Only a complete, current, terminal frame is accepted")
    func frames() throws {
        let sample = try SQLFixture.history()
        let good = try SQLFixture.line(sample)
        let loading = Data(#"{"kind":"history","ticket":"7","status":"loading","scanned":550,"oldest":null}"#.utf8) + Data([10])
        let wrong = try SQLFixture.line(sample, ticket: "8")
        for data in [Data(), loading, wrong, good.dropLast(), good + good, good + Data("bad\n".utf8)] {
            #expect(PanlongSQLReader.decode(data, for: request) == .failed(.incomplete))
        }
        #expect(PanlongSQLReader.decode(loading + wrong + good, for: request) == .ready(count: 1, time: "12:00"))
        for code in ["busy", "needs_login", "owner_unconfirmed", "forbidden", "network", "history_changed", "PRIVATE-SENTINEL"] {
            let frame: SQLFixture.Wire = ["kind":"history", "ticket":"7", "status":"failed", "error_code":code]
            let data = try JSONSerialization.data(withJSONObject: frame) + Data([10])
            #expect(PanlongSQLReader.decode(data, for: request) == .failed(.init(code: code)))
        }
    }

    @Test("Real bounded pipe handles fragmented replies and never publishes a partial or failed count")
    func helper() throws {
        let fixture = try SQLFixture()
        defer { try? FileManager.default.removeItem(at: fixture.home) }
        #expect(!fixture.reader.isPresent)
        #expect(fixture.reader.read(request) { false } == .failed(.component))
        try fixture.install()
        #expect(fixture.reader.isPresent)
        var large = try SQLFixture.history()
        let n = 2_600
        large["days"] = [["date":"2026-02-01","count":0], ["date":"2026-02-02","count":0], ["date":"2026-02-03","count":n]]
        large["engines"] = [["name":"spark","count":n]]
        large["records"] = (0..<n).map { ["id": String($0), "time":"2026-02-03 10:30:00", "engine":"spark", "sql":"PRIVATE-SENTINEL"] }
        large["success"] = n
        large["active"] = 1
        large["submitted"] = n + 3
        try SQLFixture.line(large, ticket: "TEST_TICKET").write(to: fixture.adapter)
        #expect(fixture.reader.read(request) { false } == .ready(count: n, time: "12:00"))
        #expect(fixture.calls == "history:2026-02:7\n")
        try Data().write(to: fixture.adapter)
        #expect(fixture.reader.read(request) { false } == .failed(.incomplete))
        #expect(AttendanceWorkerPipe.read(["/bin/echo", "12345"], environment: [], maxBytes: 3, timeout: .seconds(1)) == nil)
        #expect(AttendanceWorkerPipe.read(["/bin/sleep", "5"], environment: [], maxBytes: 3, timeout: .milliseconds(30)) == nil)
    }

    @Test("Unsuccessful exit rejects even a complete count but preserves a known actionable error")
    func childFailure() throws {
        let fixture = try SQLFixture()
        defer { try? FileManager.default.removeItem(at: fixture.home) }
        try fixture.install()
        let script = try String(contentsOf: fixture.python, encoding: .utf8) + "\nexit 1\n"
        try Data(script.utf8).write(to: fixture.python)
        #expect(fixture.reader.read(request) { false } == .failed(.incomplete))
        let failed = #"{"kind":"history","ticket":"TEST_TICKET","status":"failed","error_code":"busy"}"#
        try Data((failed + "\n").utf8).write(to: fixture.adapter)
        #expect(fixture.reader.read(request) { false } == .failed(.busy))
    }
}
