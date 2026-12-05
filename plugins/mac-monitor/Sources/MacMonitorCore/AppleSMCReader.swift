import Foundation
import IOKit

/// Read-only IOKit client for AppleSMC (used on batteryless Apple Silicon desktop Macs
/// as fallback when `AppleSmartBattery.PowerTelemetryData.SystemPowerIn` is unavailable).
public enum AppleSMCReader {
    private static let smcParamSize = 80
    private static let cmdReadKeyInfo: UInt8 = 9
    private static let cmdReadBytes: UInt8 = 5
    private static let floatTypeFourCC: UInt32 = 0x666C7420 // "flt "

    public static func readDesktopSystemWatts() -> Double? {
        guard let matching = IOServiceMatching("AppleSMC") else { return nil }
        let service = IOServiceGetMatchingService(kIOMainPortDefault, matching)
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }

        var conn: io_connect_t = 0
        guard IOServiceOpen(service, mach_task_self_, 0, &conn) == KERN_SUCCESS else {
            return nil
        }
        defer { IOServiceClose(conn) }

        return resolveDesktopWatts { key in
            readFloatKey(conn: conn, key: key)
        }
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

    private static func readFloatKey(conn: io_connect_t, key: String) -> Double? {
        guard let fourCC = encodeFourCC(key) else { return nil }
        var input = [UInt8](repeating: 0, count: smcParamSize)
        writeUInt32LE(fourCC, to: &input, offset: 0)
        input[42] = cmdReadKeyInfo

        guard let infoOut = callSMC(conn: conn, input: input) else { return nil }
        let dataSize = readUInt32LE(infoOut, offset: 28)
        let dataType = readUInt32LE(infoOut, offset: 32)
        guard infoOut[40] == 0, dataType == floatTypeFourCC, dataSize == 4 else {
            return nil
        }

        writeUInt32LE(dataSize, to: &input, offset: 28)
        input[42] = cmdReadBytes
        guard let valueOut = callSMC(conn: conn, input: input), valueOut[40] == 0 else {
            return nil
        }
        let bits = readUInt32LE(valueOut, offset: 48)
        let value = Double(Float(bitPattern: bits))
        return value.isFinite ? value : nil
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
