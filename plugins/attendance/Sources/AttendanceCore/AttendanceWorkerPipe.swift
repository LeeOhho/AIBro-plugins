import Darwin
import Foundation

/// Local workers share the plugin process group. Only their bounded stdout is read.
enum AttendanceWorkerPipe {
    static func read(
        _ arguments: [String], environment: [String], maxBytes: Int, timeout: DispatchTimeInterval,
        cancelled: () -> Bool = { false }, beforeReap: (pid_t) -> Void = { _ in }
    ) -> (data: Data, succeeded: Bool)? {
        let pipe = Pipe(), fd = pipe.fileHandleForReading.fileDescriptor
        guard !arguments.isEmpty, !cancelled(),
              let pid = spawn(arguments, environment: environment, stdout: pipe.fileHandleForWriting.fileDescriptor)
        else { return nil }
        try? pipe.fileHandleForWriting.close()
        var reaped = false
        defer {
            if !reaped {
                _ = Darwin.kill(pid, SIGKILL)
                var status: Int32 = 0
                while waitpid(pid, &status, 0) == -1 && errno == EINTR {}
            }
        }
        let deadline = DispatchTime.now() + timeout
        var watch = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        var buffer = [UInt8](repeating: 0, count: 16 * 1024), reply = Data()
        while true {
            let now = DispatchTime.now()
            guard now < deadline, !cancelled() else { return nil }
            let remaining = Int32((deadline.uptimeNanoseconds - now.uptimeNanoseconds) / 1_000_000 + 1)
            let ready = poll(&watch, 1, min(remaining, 250))
            if ready == 0 || (ready < 0 && errno == EINTR) { continue }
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
            guard DispatchTime.now() < deadline, !cancelled() else { return nil }
            usleep(1_000)
        }
        beforeReap(pid)
        var status: Int32 = 0, waited: pid_t
        repeat { waited = waitpid(pid, &status, 0) } while waited == -1 && errno == EINTR
        reaped = waited == pid || (waited == -1 && errno == ECHILD)
        guard waited == pid else { return nil }
        return (reply, status == 0)
    }

    private static func spawn(_ arguments: [String], environment: [String], stdout: Int32) -> pid_t? {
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
        var env = environment.map { strdup($0) }
        var argv = arguments.map { strdup($0) }
        defer { for pointer in argv + env { free(pointer) } }
        guard !argv.contains(where: { $0 == nil }), !env.contains(where: { $0 == nil }) else { return nil }
        argv.append(nil)
        env.append(nil)
        var pid: pid_t = 0
        return posix_spawn(&pid, arguments[0], &actions, &attributes, &argv, &env) == 0 ? pid : nil
    }
}
