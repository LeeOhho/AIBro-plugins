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
        let pipe = Pipe(), fd = pipe.fileHandleForReading.fileDescriptor
        let args = [executable.path, argument,
                    String(since.timeIntervalSinceReferenceDate), String(until.timeIntervalSinceReferenceDate)]
        guard let pid = spawn(args, stdout: pipe.fileHandleForWriting.fileDescriptor) else { return nil }
        try? pipe.fileHandleForWriting.close()
        var reaped = false
        defer {
            if !reaped {
                _ = Darwin.kill(pid, SIGKILL)
                var status: Int32 = 0
                while waitpid(pid, &status, 0) == -1 && errno == EINTR {}
            }
        }
        let deadline = DispatchTime.now() + .seconds(10)
        var watch = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        var buffer = [UInt8](repeating: 0, count: 16 * 1024), reply = Data()
        while true {
            let now = DispatchTime.now()
            guard now < deadline else { return nil }
            let remaining = Int32((deadline.uptimeNanoseconds - now.uptimeNanoseconds) / 1_000_000 + 1)
            let ready = poll(&watch, 1, remaining)
            if ready < 0 && errno == EINTR { continue }
            guard ready > 0 else { return nil }
            let n = Darwin.read(fd, &buffer, buffer.count)
            if n < 0 && errno == EINTR { continue }
            guard n >= 0, n <= maxBytes - reply.count else { return nil }
            if n == 0 { break }
            reply.append(contentsOf: buffer.prefix(n))
        }
        // EOF is not success. Observe the terminal status before reaping so disk I/O includes
        // worker startup and teardown, even though its lifetime is shorter than the UI sampler.
        var info = siginfo_t()
        while true {
            let rc = waitid(P_PID, id_t(pid), &info, WEXITED | WNOHANG | WNOWAIT)
            if rc == -1 && errno == EINTR { continue }
            guard rc == 0 else { reaped = errno == ECHILD; return nil }
            if info.si_pid == pid { break }
            guard DispatchTime.now() < deadline else { return nil }
            usleep(1_000)
        }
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
        var status: Int32 = 0, waited: pid_t
        repeat { waited = waitpid(pid, &status, 0) } while waited == -1 && errno == EINTR
        reaped = waited == pid || (waited == -1 && errno == ECHILD)
        guard waited == pid, status == 0 else { return nil }
        return validated(reply, since: since, until: until)
    }

    private static func spawn(_ arguments: [String], stdout: Int32) -> pid_t? {
        var actions: posix_spawn_file_actions_t?, attributes: posix_spawnattr_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else { return nil }
        defer { posix_spawn_file_actions_destroy(&actions) }
        guard posix_spawnattr_init(&attributes) == 0 else { return nil }
        defer { posix_spawnattr_destroy(&attributes) }
        // Inherit the resident plugin's group atomically. Foundation.Process creates a new
        // group on macOS, which would escape the host's group kill during deactivation.
        guard posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT)) == 0,
              posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0) == 0,
              posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0) == 0,
              posix_spawn_file_actions_adddup2(&actions, stdout, STDOUT_FILENO) == 0 else { return nil }
        let environment = ProcessInfo.processInfo.environment
        let allowed = ["HOME", "TMPDIR", "CFFIXED_USER_HOME", "LANG", "LC_ALL", "LC_MESSAGES", "LC_TIME", "TZ"]
        let entries: [String] = allowed.compactMap { key in
            guard let value = environment[key] else { return nil }
            return "\(key)=\(value)"
        }
        var env = (entries + ["PATH=/usr/bin:/bin:/usr/sbin:/sbin"]).map { strdup($0) }
        var argv = arguments.map { strdup($0) }
        defer { for pointer in argv + env { free(pointer) } }
        guard !argv.contains(where: { $0 == nil }), !env.contains(where: { $0 == nil }) else { return nil }
        argv.append(nil)
        env.append(nil)
        var pid: pid_t = 0
        return posix_spawn(&pid, arguments[0], &actions, &attributes, &argv, &env) == 0 ? pid : nil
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
