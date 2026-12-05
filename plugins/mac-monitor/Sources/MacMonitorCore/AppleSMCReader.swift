import Foundation
import IOKit

/// Read-only IOKit client for AppleSMC (zero root, zero subprocesses, strictly read-only).
/// Discovers CPU/GPU temperature keys and fan count once at initialization, then reads live
/// temperatures, fan RPMs, and desktop system wattage in < 1 ms per tick.
public final class AppleSMCClient: @unchecked Sendable {
    private static let smcParamSize = 80
    private static let cmdReadBytes: UInt8 = 5
    private static let cmdGetKeyFromIndex: UInt8 = 8
    private static let cmdReadKeyInfo: UInt8 = 9

    private static let typeFloat: UInt32 = 0x666C7420 // "flt "
    private static let typeSP78: UInt32 = 0x73703738  // "sp78"
    private static let typeFPE2: UInt32 = 0x66706532  // "fpe2"
    private static let typeUI8: UInt32 = 0x75693820   // "ui8 "
    private static let typeUI16: UInt32 = 0x75693136  // "ui16"
    private static let typeUI32: UInt32 = 0x75693332  // "ui32"

    private let lock = NSLock()
    private var discovered = false
    private var hasTCMb = false
    private var cpuTempKeys: [String] = []
    private var gpuTempKeys: [String] = []
    private var fanCount: Int = 0

    public init() {}

    public func readTelemetry() -> (sensors: SensorThermalSnapshot, desktopWatts: Double?) {
        withConnection { conn in
            ensureDiscovered(conn: conn)

            let (useTCMb, cpuKeys, gpuKeys, fansNum) = lock.withLock {
                (hasTCMb, cpuTempKeys, gpuTempKeys, fanCount)
            }

            // CPU temperature: prefer Apple Silicon package sensor TCMb when valid, else average of Tp/Te/TC0* sensors.
            var cpuTemp: Double?
            if useTCMb, let v = Self.readDoubleKey(conn: conn, key: "TCMb"), (15.0...115.0).contains(v) {
                cpuTemp = v
            }
            if cpuTemp == nil, !cpuKeys.isEmpty {
                let vals = cpuKeys.compactMap { Self.readDoubleKey(conn: conn, key: $0) }
                    .filter { (15.0...115.0).contains($0) }
                if !vals.isEmpty {
                    cpuTemp = vals.reduce(0, +) / Double(vals.count)
                }
            }

            // GPU temperature: average of Tg* die sensors (Apple Silicon) or TG0* (Intel).
            var gpuTemp: Double?
            if !gpuKeys.isEmpty {
                let vals = gpuKeys.compactMap { Self.readDoubleKey(conn: conn, key: $0) }
                    .filter { (15.0...115.0).contains($0) }
                if !vals.isEmpty {
                    gpuTemp = vals.reduce(0, +) / Double(vals.count)
                }
            }

            // Fans: F0Ac (actual RPM), F0Mn (min), F0Mx (max)
            var fans: [FanSnapshot] = []
            if fansNum > 0 {
                for idx in 0..<min(4, fansNum) {
                    if let actual = Self.readDoubleKey(conn: conn, key: "F\(idx)Ac"), actual >= 0 {
                        let minRPM = Self.readDoubleKey(conn: conn, key: "F\(idx)Mn") ?? 0
                        let maxRPM = Self.readDoubleKey(conn: conn, key: "F\(idx)Mx") ?? 0
                        fans.append(FanSnapshot(index: idx, actualRPM: actual, minRPM: minRPM, maxRPM: maxRPM))
                    }
                }
            }

            let watts = AppleSMCReader.resolveDesktopWatts { key in
                Self.readDoubleKey(conn: conn, key: key)
            }

            return (
                SensorThermalSnapshot(cpuTempCelsius: cpuTemp, gpuTempCelsius: gpuTemp, fans: fans),
                watts
            )
        } ?? (.empty, nil)
    }

    private func ensureDiscovered(conn: io_connect_t) {
        let already = lock.withLock { discovered }
        guard !already else { return }

        var foundTCMb = false
        var foundCPU: [String] = []
        var foundGPU: [String] = []
        let detectedFans = Int((Self.readDoubleKey(conn: conn, key: "FNum") ?? 0).rounded())

        if let totalKeysRaw = Self.readUInt32Key(conn: conn, key: "#KEY"), totalKeysRaw > 0, totalKeysRaw <= 8192 {
            for idx in 0..<totalKeysRaw {
                guard let ks = Self.readKeyName(conn: conn, index: idx) else { continue }
                if ks == "TCMb" {
                    foundTCMb = true
                } else if ks.hasPrefix("Tp") || ks.hasPrefix("Te") || ks == "TC0P" || ks == "TC0E" || ks == "TC0F" {
                    if foundCPU.count < 12 { foundCPU.append(ks) }
                } else if ks.hasPrefix("Tg") || ks == "TG0P" || ks == "TG0D" {
                    if foundGPU.count < 12 { foundGPU.append(ks) }
                }
            }
        }

        lock.withLock {
            discovered = true
            hasTCMb = foundTCMb
            cpuTempKeys = foundCPU
            gpuTempKeys = foundGPU
            fanCount = max(0, min(4, detectedFans))
        }
    }

    private func withConnection<T>(_ body: (io_connect_t) -> T) -> T? {
        guard let matching = IOServiceMatching("AppleSMC") else { return nil }
        let service = IOServiceGetMatchingService(kIOMainPortDefault, matching)
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }

        var conn: io_connect_t = 0
        guard IOServiceOpen(service, mach_task_self_, 0, &conn) == KERN_SUCCESS else {
            return nil
        }
        defer { IOServiceClose(conn) }
        return body(conn)
    }

    fileprivate static func readKeyName(conn: io_connect_t, index: UInt32) -> String? {
        var input = [UInt8](repeating: 0, count: smcParamSize)
        input[42] = cmdGetKeyFromIndex
        writeUInt32LE(index, to: &input, offset: 44)
        guard let out = callSMC(conn: conn, input: input), out[40] == 0 else { return nil }
        let fourCC = readUInt32LE(out, offset: 0)
        return decodeFourCC(fourCC)
    }

    fileprivate static func readUInt32Key(conn: io_connect_t, key: String) -> UInt32? {
        guard let (dataType, dataSize, bytes) = readRawKey(conn: conn, key: key),
              dataType == typeUI32, dataSize == 4 else {
            return nil
        }
        return (UInt32(bytes[0]) << 24)
            | (UInt32(bytes[1]) << 16)
            | (UInt32(bytes[2]) << 8)
            | UInt32(bytes[3])
    }

    fileprivate static func readDoubleKey(conn: io_connect_t, key: String) -> Double? {
        guard let (dataType, dataSize, bytes) = readRawKey(conn: conn, key: key) else { return nil }
        switch dataType {
        case typeFloat where dataSize == 4:
            let bits = readUInt32LE(bytes, offset: 0)
            let value = Double(Float(bitPattern: bits))
            return value.isFinite ? value : nil
        case typeSP78 where dataSize == 2:
            let raw = Int16(bitPattern: (UInt16(bytes[0]) << 8) | UInt16(bytes[1]))
            return Double(raw) / 256.0
        case typeFPE2 where dataSize == 2:
            let raw = (UInt16(bytes[0]) << 8) | UInt16(bytes[1])
            return Double(raw) / 4.0
        case typeUI8 where dataSize == 1:
            return Double(bytes[0])
        case typeUI16 where dataSize == 2:
            let raw = (UInt16(bytes[0]) << 8) | UInt16(bytes[1])
            return Double(raw)
        default:
            return nil
        }
    }

    private static func readRawKey(conn: io_connect_t, key: String) -> (UInt32, UInt32, [UInt8])? {
        guard let fourCC = encodeFourCC(key) else { return nil }
        var input = [UInt8](repeating: 0, count: smcParamSize)
        writeUInt32LE(fourCC, to: &input, offset: 0)
        input[42] = cmdReadKeyInfo

        guard let infoOut = callSMC(conn: conn, input: input), infoOut[40] == 0 else { return nil }
        let dataSize = readUInt32LE(infoOut, offset: 28)
        let dataType = readUInt32LE(infoOut, offset: 32)
        guard dataSize > 0, dataSize <= 32 else { return nil }

        writeUInt32LE(dataSize, to: &input, offset: 28)
        input[42] = cmdReadBytes
        guard let valueOut = callSMC(conn: conn, input: input), valueOut[40] == 0 else { return nil }
        let payload = Array(valueOut[48..<(48 + Int(dataSize))])
        return (dataType, dataSize, payload)
    }

    private static func callSMC(conn: io_connect_t, input: [UInt8]) -> [UInt8]? {
        var output = [UInt8](repeating: 0, count: smcParamSize)
        var outSize = smcParamSize
        let kr: kern_return_t = input.withUnsafeBytes { inBuf in
            output.withUnsafeMutableBytes { outBuf in
                guard let inBase = inBuf.baseAddress, let outBase = outBuf.baseAddress else {
                    return KERN_INVALID_ARGUMENT
                }
                return IOConnectCallStructMethod(
                    conn,
                    2, // kSMCHandleYPCEvent
                    inBase,
                    smcParamSize,
                    outBase,
                    &outSize
                )
            }
        }
        guard kr == KERN_SUCCESS, outSize == smcParamSize else { return nil }
        return output
    }

    private static func encodeFourCC(_ key: String) -> UInt32? {
        let bytes = Array(key.utf8)
        guard bytes.count == 4 else { return nil }
        return (UInt32(bytes[0]) << 24)
            | (UInt32(bytes[1]) << 16)
            | (UInt32(bytes[2]) << 8)
            | UInt32(bytes[3])
    }

    private static func decodeFourCC(_ value: UInt32) -> String? {
        let bytes: [UInt8] = [
            UInt8((value >> 24) & 0xFF),
            UInt8((value >> 16) & 0xFF),
            UInt8((value >> 8) & 0xFF),
            UInt8(value & 0xFF),
        ]
        guard bytes.allSatisfy({ $0 >= 0x20 && $0 <= 0x7E }) else { return nil }
        return String(decoding: bytes, as: UTF8.self)
    }

    private static func writeUInt32LE(_ value: UInt32, to buffer: inout [UInt8], offset: Int) {
        buffer[offset] = UInt8(value & 0xFF)
        buffer[offset + 1] = UInt8((value >> 8) & 0xFF)
        buffer[offset + 2] = UInt8((value >> 16) & 0xFF)
        buffer[offset + 3] = UInt8((value >> 24) & 0xFF)
    }

    private static func readUInt32LE(_ buffer: [UInt8], offset: Int) -> UInt32 {
        UInt32(buffer[offset])
            | (UInt32(buffer[offset + 1]) << 8)
            | (UInt32(buffer[offset + 2]) << 16)
            | (UInt32(buffer[offset + 3]) << 24)
    }
}

/// Static helper namespace preserved for unit tests and desktop wattage resolution.
public enum AppleSMCReader {
    public static func readDesktopSystemWatts() -> Double? {
        AppleSMCClient().readTelemetry().desktopWatts
    }

    /// Pure resolution rule matching AppleSMC desktop power keys (`PSTR`, fallback `VD0R * ID0R`).
    public static func resolveDesktopWatts(read: (String) -> Double?) -> Double? {
        if let watts = read("PSTR"), watts > 0, watts < 1000 {
            return watts
        }
        if let volts = read("VD0R"), let amps = read("ID0R"),
           volts > 0, amps > 0 {
            let watts = volts * amps
            if watts > 0, watts < 1000 {
                return watts
            }
        }
        return nil
    }
}
