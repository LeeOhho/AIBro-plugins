import Foundation
import Testing
@testable import AttendanceCore

struct ArchiveEquivalenceTests {
    private static let window = ProcessInfo.processInfo.environment["ATTENDANCE_VERIFY_LOG_WINDOW"]

    @Test("The constrained runner retries an unavailable worker using the complete public query",
          .enabled(if: window != nil))
    func publicRetry() throws {
        let fields = try #require(Self.window).split(separator: ",", omittingEmptySubsequences: false)
        try #require(fields.count == 2)
        let start = try #require(Double(fields[0])), end = try #require(Double(fields[1]))
        try #require(start.isFinite && end.isFinite && end > start && end - start <= 1200)
        let lo = Date(timeIntervalSince1970: start), hi = Date(timeIntervalSince1970: end)
        let reference = try MacOSScreenLogBackfiller.scanArchive(since: lo, until: hi, plan: .sources)
        let fallback = MacOSScreenLogBackfiller(workerExecutable: URL(fileURLWithPath: "/usr/bin/false"))
        let actual = fallback.readOSLogEvents(since: lo, until: hi)
        #expect(actual == reference.events)
    }
}
