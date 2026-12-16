import AttendanceArchiveReader
import Darwin
import Foundation
import OSLog

struct ArchiveScan: Codable {
    var examined: Int
    var events: [ScreenLogEvent]
    var indexed: Bool
}

/// Isolate the system archive query from the resident ledger owner, in its inherited sandbox.
public enum ShortArchiveWorker {
    public static let argument = "--attendance-archive-window"
    static let maxEvents = 16_384
    static let maxBytes = 2 * 1024 * 1024

    static func isResolvedSource(_ name: String) -> Bool {
        !name.isEmpty && !name.hasPrefix("<") && name != "unknown" && name != "(null)"
    }

    static func isResolvedMessage(_ text: String, format: String) -> Bool {
        !text.isEmpty && !format.isEmpty && !text.localizedCaseInsensitiveContains("<decode:")
            && !text.localizedCaseInsensitiveContains("<compose failure")
            && !text.hasPrefix("<missing") && !format.hasPrefix("<missing")
    }

    /// The worker never starts a server or touches the ledger. A failed or incomplete reply is
    /// retried by the resident process using its original, unrestricted category query.
    public static func run(arguments: [String]) -> Int32 {
        guard arguments.count == 2, let lo = Double(arguments[0]), let hi = Double(arguments[1]),
              lo.isFinite && hi.isFinite, hi > lo, hi - lo <= 20 * 60 else { return 64 }
        do {
            let since = Date(timeIntervalSinceReferenceDate: lo), until = Date(timeIntervalSinceReferenceDate: hi)
            var scan = ArchiveScan(examined: 0, events: [], indexed: true)
            let complete = AttendanceReadArchive(since, until, MacOSScreenLogBackfiller.ArchiveFilter.categoryNames) { row in
                let process = row.process
                guard isResolvedSource(process) else { return false }
                scan.examined += 1
                var resolved = true
                func message() -> String {
                    let text = row.composedMessage
                    resolved = isResolvedMessage(text, format: row.formatString)
                    return text
                }
                if let event = MacOSScreenLogBackfiller.archiveEvent(date: row.date, process: process,
                                                                     category: row.category, message: message()) {
                    scan.events.append(event)
                }
                return resolved && scan.events.count <= maxEvents
            }
            guard complete else { return 1 }
            let data = try JSONEncoder().encode(scan)
            guard data.count <= maxBytes else { return 1 }
            try FileHandle.standardOutput.write(contentsOf: data)
            return 0
        } catch { return 1 }
    }

    static func collect(executable: URL, since: Date, until: Date) -> ArchiveScan? {
        let args = [executable.path, argument,
                    String(since.timeIntervalSinceReferenceDate), String(until.timeIntervalSinceReferenceDate)]
        let environment = ProcessInfo.processInfo.environment
        let allowed = ["HOME", "TMPDIR", "CFFIXED_USER_HOME", "LANG", "LC_ALL", "LC_MESSAGES", "LC_TIME", "TZ"]
        let entries: [String] = allowed.compactMap { key in
            guard let value = environment[key] else { return nil }
            return "\(key)=\(value)"
        }
        guard let reply = AttendanceWorkerPipe.read(
            args, environment: entries + ["PATH=/usr/bin:/bin:/usr/sbin:/sbin"],
            maxBytes: maxBytes, timeout: .seconds(10), beforeReap: logDiskUsage
        ), reply.succeeded else { return nil }
        return validated(reply.data, since: since, until: until)
    }

    private static func logDiskUsage(_ pid: pid_t) {
        var usage = rusage_info_v2()
        let logger = Logger(subsystem: "com.aibro.plugin.attendance", category: "backfill")
        if logger.isEnabled(type: .info) {
            let rc = withUnsafeMutablePointer(to: &usage) { p in
                p.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V2, $0) }
            }
            if rc == 0 {
                logger.info("archive child pid=\(pid) readBytes=\(usage.ri_diskio_bytesread) writeBytes=\(usage.ri_diskio_byteswritten)")
            }
        }
    }

    static func validated(_ data: Data, since: Date, until: Date) -> ArchiveScan? {
        guard data.count <= maxBytes, let scan = try? JSONDecoder().decode(ArchiveScan.self, from: data),
              scan.indexed, scan.examined >= scan.events.count, scan.events.count <= maxEvents else { return nil }
        var previous = since
        for event in scan.events {
            guard event.date >= previous, event.date <= until else { return nil }
            previous = event.date
        }
        return scan
    }
}
