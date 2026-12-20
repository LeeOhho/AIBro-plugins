import AttendanceArchiveReader
import CryptoKit
import Foundation
import OSLog

// Qualification for the normal executable, separate from SwiftPM's sandboxed test runner.
// Both readers use the existing user context. Neither log text nor a source name is printed.
struct VerificationError: Error { let message: String }
func require(_ test: Bool, _ message: String) throws {
    guard test else { throw VerificationError(message: message) }
}

final class Rows {
    var count = 0, first: Date?, digest = SHA256()
    func add(_ date: Date, _ process: String, _ category: String, _ format: String, _ message: String) {
        if count == 0 { first = date }
        var stamp = date.timeIntervalSinceReferenceDate.bitPattern.littleEndian
        withUnsafeBytes(of: &stamp) { digest.update(bufferPointer: $0) }
        for field in [process, category, format, message] {
            let data = Data(field.utf8)
            var length = UInt64(data.count).littleEndian
            withUnsafeBytes(of: &length) { digest.update(bufferPointer: $0) }
            digest.update(data: data)
        }
        count += 1
    }
}

func reference(_ lo: Date, _ hi: Date, _ categories: [String]) throws -> Rows {
    let rows = Rows(), store = try OSLogStore.local()
    let entries = try store.getEntries(at: store.position(date: lo.addingTimeInterval(-1)), matching: NSPredicate(format: "category IN %@", categories))
    for case let row as OSLogEntryLog in entries {
        if row.date > hi { break }
        if row.date >= lo { rows.add(row.date, row.process, row.category, row.formatString, row.composedMessage) }
    }
    return rows
}

@discardableResult
func compare(_ lo: Date, _ hi: Date, _ categories: [String]) throws -> Rows {
    let baseline = try reference(lo, hi, categories), candidate = Rows()
    let complete = AttendanceReadArchive(lo, hi, categories) { row in
        candidate.add(row.date, row.process, row.category, row.formatString, row.composedMessage)
        return true
    }
    try require(complete, "indexed read incomplete")
    try require(baseline.count == candidate.count && baseline.digest.finalize() == candidate.digest.finalize(),
                "rows differ from the public reference (public=\(baseline.count), indexed=\(candidate.count), exact=\(lo == hi))")
    return candidate
}

func verify() throws {
    guard AttendanceArchiveReaderAvailable() else {
        print("Optional archive reader not enabled for this system build.")
        return
    }
    let category = "ArchiveTest" + UUID().uuidString, start = Date().addingTimeInterval(-1)
    Logger(subsystem: "com.aibro.test.attendance.archive", category: category).notice("attendance reader test")
    // Logging is asynchronous. Establish that the public store contains the synthetic
    // notice before the one-shot comparison. Never retry a mismatching indexed read.
    // Capture the upper bound only after the asynchronous entry has become visible.
    // The log's converted timestamp can be slightly later than the return of notice().
    let deadline = DispatchTime.now() + .seconds(10)
    var end = Date()
    while try reference(start, end, [category]).count == 0 {
        try require(DispatchTime.now() < deadline, "fresh test row missing in public store")
        Thread.sleep(forTimeInterval: 0.05)
        end = Date()
    }
    let sample = try compare(start, end, [category])
    guard sample.count == 1, let date = sample.first else { throw VerificationError(message: "fresh test row missing") }
    try require(try compare(date, date, [category]).count == 1, "inclusive date boundary missed")
    var visited = 0
    let accepted = AttendanceReadArchive(start, end, [category]) { _ in visited += 1; return false }
    try require(!accepted && visited == 1, "partial scan was accepted or no row was visited")
    print("Archive integration passed for a fresh notice, an exact timestamp and an incomplete visit.")
    if let window = ProcessInfo.processInfo.environment["ATTENDANCE_VERIFY_LOG_WINDOW"] {
        let fields = window.split(separator: ",", omittingEmptySubsequences: false)
        guard fields.count == 2, let s = Double(fields[0]), let e = Double(fields[1]), s.isFinite, e.isFinite,
              e >= s, e - s <= 1200 else { throw VerificationError(message: "expected two Unix timestamps at most 1200 seconds apart") }
        let rows = try compare(Date(timeIntervalSince1970: s), Date(timeIntervalSince1970: e),
                               ["displayState","systemLoad","sleepWake","DisplayState","Standard"])
        print("Archive integration passed for the requested window (\(rows.count) rows).")
    }
}
do { try verify() }
catch { fputs("Archive integration failed: \(error)\n", stderr); exit(1) }
