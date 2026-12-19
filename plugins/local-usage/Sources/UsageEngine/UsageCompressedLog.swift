import AIBroDomain
import libzstd
import Foundation

extension UsageMonitor {
    func collectCompressedLog(_ file: URL, source: UsageSource) throws -> UsageReadBatch {
        guard source == .dsh else { throw UsageReadError.incompatible }
        let fingerprint = try usageFingerprint(file)
        let key = usageCursorID(file, source: source)
        var cursor = try database.readCursor(key) ?? UsageLogCursor()
        if cursor.signature == fingerprint, cursor.offset == 0 { return UsageReadBatch(incomplete: cursor.incomplete) }
        if cursor.boundaryHash != fingerprint {
            cursor = UsageLogCursor()
            cursor.boundaryHash = fingerprint
            cursor.generation = UUID().uuidString
            cursor.session = UsageSourcePaths.sessionIdentity(file, source: source)
        }
        var data = try UsageZstandard.decode(file)
        // The verified end of a complete frame closes the last record even without LF.
        if !data.isEmpty && data.last != 10 { data.append(10) }
        guard cursor.offset <= data.count else { throw UsageReadError.incompatible }
        let start = Int(cursor.offset)
        let slice = start == 0 ? data : data.subdata(in: start..<data.count)
        var decoded = UsageDecoded()
        let consumed = try decodeLines(slice, source: source, cursor: &cursor, result: &decoded)
        cursor.offset += UInt64(consumed)
        let finished = cursor.offset == data.count
        if finished { cursor.offset = 0; cursor.signature = fingerprint }
        try Task.checkCancellation()
        guard try fingerprint == usageFingerprint(file) else {
            return UsageReadBatch(pending: true)
        }
        try database.commit(decoded.records, cursor: cursor, id: key, replace: true, activities: decoded.activities, speed: decoded.speed,
                            sweep: finished && !cursor.incomplete)
        return UsageReadBatch(bytes: data.count, incomplete: cursor.incomplete || !finished,
                             pending: false, didRead: true)
    }
}

/// Decode only the bounded usage file opened by the collector. No shell, helper or output file.
enum UsageZstandard {
    static func decode(_ file: URL) throws -> Data {
        let input = try UsageDatabase.inputHandle(file)
        defer { try? input.close() }
        guard let stream = ZSTD_createDStream() else { throw UsageReadError.budget }
        defer { ZSTD_freeDStream(stream) }
        guard ZSTD_isError(ZSTD_initDStream(stream)) == 0,
              ZSTD_isError(ZSTD_DCtx_setParameter(stream, ZSTD_d_windowLogMax, 25)) == 0 else {
            throw UsageReadError.incompatible
        }

        let deadline = DispatchTime.now().uptimeNanoseconds + 3_000_000_000
        let limit = 32 * 1024 * 1024
        var result = Data()
        var buffer = [UInt8](repeating:0, count:65_536)
        var remaining = 1
        while let chunk = try input.read(upToCount:65_536), !chunk.isEmpty {
            try chunk.withUnsafeBytes { bytes in
                var source = ZSTD_inBuffer(src:bytes.baseAddress, size:bytes.count, pos:0)
                repeat {
                    try Task.checkCancellation()
                    guard DispatchTime.now().uptimeNanoseconds < deadline else { throw UsageReadError.budget }
                    let previous = source.pos
                    let produced = try buffer.withUnsafeMutableBytes { output in
                        var target = ZSTD_outBuffer(dst:output.baseAddress, size:output.count, pos:0)
                        remaining = ZSTD_decompressStream(stream, &target, &source)
                        guard ZSTD_isError(remaining) == 0, target.pos > 0 || source.pos > previous || source.pos == source.size else {
                            throw UsageReadError.incompatible
                        }
                        guard result.count + target.pos <= limit else { throw UsageReadError.budget }
                        result.append(output.bindMemory(to:UInt8.self).baseAddress!, count:target.pos)
                        return target.pos
                    }
                    if source.pos == source.size && (remaining == 0 || produced < buffer.count) { break }
                } while true
            }
        }
        guard remaining == 0 else { throw UsageReadError.incompatible }
        return result
    }
}
