import AIBroDomain
import Darwin
import Foundation

extension UsageMonitor {
    func collectCompressedLog(_ file: URL, source: UsageSource) throws -> UsageReadBatch {
        guard source == .dsh else { throw UsageReadError.incompatible }
        let fingerprint = try usageFingerprint(file)
        // v3：只为「速度明细一次性补齐」的重放碰撞换键；行内幂等，既有计量不落第二份。
        let key = usageHash("compressed-v3|" + source.rawValue + file.path)
        var cursor = try database.readCursor(key) ?? UsageLogCursor()
        if cursor.signature == fingerprint, cursor.offset == 0 { return UsageReadBatch(incomplete: cursor.incomplete) }
        if cursor.boundaryHash != fingerprint {
            cursor = UsageLogCursor()
            cursor.boundaryHash = fingerprint
            cursor.generation = UUID().uuidString
            cursor.session = UsageSourcePaths.sessionIdentity(file, source: source)
        }
        let data = try UsageZstandard.decode(file)
        guard cursor.offset <= data.count else { throw UsageReadError.incompatible }
        let start = Int(cursor.offset)
        var end = min(data.count, start + 8 * 1_024 * 1_024)
        // The decompressed input already has a hard 32 MiB bound. Complete the
        // boundary record; decodeLines projects oversized bodies before decoding.
        if end < data.count { end = data[end...].firstIndex(of: 10).map { $0 + 1 } ?? data.count }
        var decoded = UsageDecoded()
        let consumed = try decodeLines(data.subdata(in: start..<end), source: source, cursor: &cursor, result: &decoded)
        cursor.offset += UInt64(consumed)
        let finished = cursor.offset == data.count
        if finished { cursor.offset = 0; cursor.signature = fingerprint }
        try database.commit(decoded.records, cursor: cursor, id: key, replace: true, activities: decoded.activities, speed: decoded.speed,
                            sweep: finished && !cursor.incomplete)
        return UsageReadBatch(bytes: data.count, incomplete: cursor.incomplete || consumed < end - start,
                             pending: !finished && end < data.count, didRead: true)
    }
}

/// Explicitly enabled DSH only. No shell, PTY, network, output files, or Node runtime.
enum UsageZstandard {
    static func decode(_ file: URL) throws -> Data {
        try UsageDatabase.checkPath(file)
        guard let executable = ["/opt/homebrew/bin/zstd", "/usr/local/bin/zstd"]
            .first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else { throw UsageReadError.compression }
        let input = try UsageDatabase.inputHandle(file)
        defer { try? input.close() }
        let pipe = Pipe(), process = Process()
        process.executableURL = URL(fileURLWithPath: executable).resolvingSymlinksInPath()
        process.arguments = ["--decompress", "--stdout", "--quiet"]
        process.environment = ["PATH": "/usr/bin:/bin", "LC_ALL": "C"]
        process.standardInput = input
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        try pipe.fileHandleForWriting.close()
        let descriptor = pipe.fileHandleForReading.fileDescriptor
        _ = fcntl(descriptor, F_SETFL, O_NONBLOCK)
        defer {
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            process.waitUntilExit()
            try? pipe.fileHandleForReading.close()
        }
        let deadline = DispatchTime.now().uptimeNanoseconds + 3_000_000_000
        var output = Data(), buffer = [UInt8](repeating: 0, count: 65_536)
        while true {
            try Task.checkCancellation()
            guard DispatchTime.now().uptimeNanoseconds < deadline else { throw UsageReadError.budget }
            let count = buffer.withUnsafeMutableBytes { Darwin.read(descriptor, $0.baseAddress, $0.count) }
            if count == 0 { break }
            if count > 0 {
                guard output.count + count <= 32 * 1_024 * 1_024 else { throw UsageReadError.budget }
                output.append(contentsOf: buffer.prefix(count))
            } else {
                guard errno == EAGAIN || errno == EINTR else { throw UsageReadError.incompatible }
                var event = pollfd(fd: descriptor, events: Int16(POLLIN | POLLHUP), revents: 0)
                _ = poll(&event, 1, 20)
            }
        }
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw UsageReadError.incompatible }
        return output
    }
}
