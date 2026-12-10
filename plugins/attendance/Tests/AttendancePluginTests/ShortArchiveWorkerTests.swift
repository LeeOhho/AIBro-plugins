import AttendanceArchiveReader
import Darwin
import Foundation
import Testing
@testable import AttendanceCore

@Suite("Short archive queries")
struct ShortArchiveWorkerTests {
    let lo = Date(timeIntervalSinceReferenceDate: 800000000.125)

    @Test("Both system predicates accept exactly the same case-sensitive categories")
    func sameCandidates() {
        let keys = MacOSScreenLogBackfiller.ArchiveFilter.categoryNames
        let basic = MacOSScreenLogBackfiller.ArchiveFilter.categories.predicate
        let indexed = AttendanceCatalogPredicate(keys)
        for name in keys + ["standard", "displaystate", "DISPLAYSTATE", "", "other"] {
            let row = ["category": name]
            #expect(indexed.evaluate(with: row) == keys.contains(name))
            #expect(basic.evaluate(with: row) == indexed.evaluate(with: row))
        }
    }

    @Test("A verified reply preserves all signals, subsecond precision and ordering at equal dates")
    func roundTrip() throws {
        let signals: [ScreenLogSignal] = [.desktopExternalDisplay(on: true), .physicalDisplay(displayID: 7, on: false),
            .powerDisplay(on: true), .systemDisplayOff(off: false), .screenLock(locked: true), .screenSaver(active: false)]
        let hi = Date(timeIntervalSinceReferenceDate: lo.timeIntervalSinceReferenceDate.nextUp)
        let events = signals.enumerated().map { ScreenLogEvent(date: $0.offset == 0 ? lo : hi, signal: $0.element) }
        let reply = try JSONEncoder().encode(ArchiveScan(examined: 82, events: events, indexed: true))
        #expect(ShortArchiveWorker.validated(reply, since: lo, until: hi)?.events == events)
        let empty = try JSONEncoder().encode(ArchiveScan(examined: 0, events: [], indexed: true))
        #expect(ShortArchiveWorker.validated(empty, since: lo, until: hi)?.events == [])
    }

    @Test("Partial, oversized, out-of-order, out-of-window or inconsistent worker replies require a retry")
    func rejectsIncompleteResults() throws {
        let hi = lo.addingTimeInterval(1)
        func value(_ dates: [Date], examined: Int = 7, indexed: Bool = true) throws -> ArchiveScan? {
            let scan = ArchiveScan(examined: examined, events: dates.map { ScreenLogEvent(date: $0, signal: .screenLock(locked: true)) }, indexed: indexed)
            return ShortArchiveWorker.validated(try JSONEncoder().encode(scan), since: lo, until: hi)
        }
        #expect(try value([hi, lo]) == nil)
        #expect(try value([lo.addingTimeInterval(-0.001)]) == nil)
        #expect(try value([hi.addingTimeInterval(0.001)]) == nil)
        #expect(try value([lo], examined: 0) == nil)
        #expect(try value([], indexed: false) == nil)
        #expect(ShortArchiveWorker.validated(Data("{".utf8), since: lo, until: hi) == nil)
        #expect(ShortArchiveWorker.validated(Data(count: ShortArchiveWorker.maxBytes + 1), since: lo, until: hi) == nil)
    }

    @Test("A live worker inherits the supervised plugin group and sees only stdio and the intended environment")
    func supervisedSpawn() throws {
        let scratch = ProcessInfo.processInfo.environment["AIBRO_TEST_SCRATCH_ROOT"]
            .map { URL(fileURLWithPath: $0, isDirectory: true) } ?? FileManager.default.temporaryDirectory
        let root = scratch.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let originalFD = open("/dev/null", O_RDONLY)
        try #require(originalFD >= 0)
        defer { close(originalFD) }
        // F_DUPFD intentionally leaves this descriptor inheritable unless the launcher closes it.
        let inheritedFD = fcntl(originalFD, F_DUPFD, 180)
        try #require(inheritedFD >= 0)
        defer { close(inheritedFD) }
        let url = root.appendingPathComponent("worker")
        let script = """
        #!/bin/sh
        [ "$#" = "3" ] && [ "$1" = "--attendance-archive-window" ] || exit 2
        [ "$2" = "800000000.125" ] && [ "$3" = "800000001.125" ] || exit 2
        [ "$(/bin/ps -o pgid= -p "$$")" = "$(/bin/ps -o pgid= -p "$PPID")" ] || exit 3
        [ -z "${AIBRO_TEST_SCRATCH_ROOT-}" ] || exit 4
        [ ! -e /dev/fd/\(inheritedFD) ] || exit 5
        printf '%s' '{"indexed":true,"examined":0,"events":[]}'
        """
        try Data(script.utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        #expect(ShortArchiveWorker.collect(executable: url, since: lo, until: lo.addingTimeInterval(1))?.events == [])
    }

    @Test("An empty category list is never accepted as an authoritative scan")
    func invalidQuery() {
        #expect(!AttendanceReadArchive(lo, lo.addingTimeInterval(1), []) { _ in true })
    }

    @Test("Unavailable worker and symbol decoding failures stay distinguishable from an empty window")
    func failures() {
        #expect(ShortArchiveWorker.collect(executable: URL(fileURLWithPath: "/usr/bin/false"), since: lo, until: lo.addingTimeInterval(1)) == nil)
        #expect(!ShortArchiveWorker.isResolvedSource("<unknown>"))
        #expect(!ShortArchiveWorker.isResolvedMessage("<decode: missing data>", format: "%@"))
        #expect(!ShortArchiveWorker.isResolvedMessage("unrendered", format: ""))
        #expect(ShortArchiveWorker.isResolvedMessage("Display is turned off", format: "Display is turned %@"))
        for args in [[], ["nan","0"], ["0","inf"], ["4","4"], ["0","1200.001"]] {
            #expect(ShortArchiveWorker.run(arguments: args) != 0)
        }
    }
}
