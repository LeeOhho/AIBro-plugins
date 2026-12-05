import CoreFoundation
import Darwin
import Foundation
import IOKit
import IOKit.ps

// MARK: - Telemetry Snapshot Models

struct CPUSnapshot: Sendable {
    let usagePercent: Double
    let load1: Double
    let load5: Double
    let load15: Double
    let logicalCores: Int
    let pCores: Int
    let eCores: Int
}

struct MemorySnapshot: Sendable {
    let usedBytes: UInt64
    let totalBytes: UInt64
    let usedFraction: Double
    let pressureLabel: String
    let pressureLevel: Int // 1 normal, 2 warn, 4 critical
}

struct GPUSnapshot: Sendable {
    let modelName: String
    let deviceUtilization: Double? // 0...100
    let rendererUtilization: Double?
    let tilerUtilization: Double?
    let inUseMemoryBytes: UInt64?
    let allocatedMemoryBytes: UInt64?
}

struct NetworkSnapshot: Sendable {
    let interfaceName: String
    let ipAddress: String?
    let rxBytesPerSec: Double
    let txBytesPerSec: Double
}

struct DiskSnapshot: Sendable {
    let name: String
    let mountPath: String
    let totalBytes: UInt64
    let availableBytes: UInt64
    var usedBytes: UInt64 { totalBytes >= availableBytes ? totalBytes - availableBytes : 0 }
    var usedFraction: Double { totalBytes > 0 ? min(1, max(0, Double(usedBytes) / Double(totalBytes))) : 0 }
    var freeFraction: Double { 1.0 - usedFraction }
}

struct BluetoothDeviceSnapshot: Sendable {
    let name: String
    let typeLabel: String
    let batteryPercent: Int?
    let batteryDetail: String?
    let rssi: Int?
}

struct ProcessSnapshot: Sendable {
    let pid: Int32
    let name: String
    let cpuPercent: Double
    let memoryPercent: Double
    let rssBytes: UInt64
}

struct MacSystemSnapshot: Sendable {
    let timestamp: Date
    let cpu: CPUSnapshot
    let memory: MemorySnapshot
    let gpu: GPUSnapshot
    let network: NetworkSnapshot
    let disks: [DiskSnapshot]
    let bluetoothDevices: [BluetoothDeviceSnapshot]
    let topProcesses: [ProcessSnapshot]
}

// MARK: - Native Low-Overhead Collector (Zero Root, Zero Cleanup)

final class MacTelemetryCollector: @unchecked Sendable {
    private let lock = NSLock()

    // Previous Mach CPU ticks for delta calculation
    private var prevCPUUser: UInt64 = 0
    private var prevCPUSystem: UInt64 = 0
    private var prevCPUIdle: UInt64 = 0
    private var prevCPUNice: UInt64 = 0
    private var prevCPUTimestamp: Date?
    private var cachedCPUUsagePercent: Double = 0

    // Previous network byte counters per physical interface
    private var prevNetCounters: [String: (rx: UInt64, tx: UInt64)] = [:]
    private var prevNetTimestamp: Date?
    private var cachedNetwork: NetworkSnapshot = NetworkSnapshot(interfaceName: "en0", ipAddress: nil, rxBytesPerSec: 0, txBytesPerSec: 0)

    // Cached SPBluetooth metadata (refreshed asynchronously every 30s so polling stays < 20ms)
    private struct SPBluetoothItem: Sendable {
        let name: String
        let typeLabel: String
        let batteryPercent: Int?
        let batteryDetail: String?
        let rssi: Int?
    }
    private var cachedSPBluetooth: [SPBluetoothItem] = []
    private var lastSPBluetoothFetch: Date = .distantPast
    private var isFetchingSPBluetooth = false

    // Static CPU core topology
    private let logicalCores: Int
    private let pCores: Int
    private let eCores: Int

    init() {
        logicalCores = max(1, ProcessInfo.processInfo.processorCount)
        pCores = Self.sysctlInt("hw.perflevel0.physicalcpu") ?? 0
        eCores = Self.sysctlInt("hw.perflevel1.physicalcpu") ?? 0
        // Prime initial CPU and network counters so first live render has clean deltas.
        _ = collectCPU()
        _ = collectNetwork(now: .now)
        triggerSPBluetoothRefreshIfNeeded(force: true)
    }

    func collect(processSort: String) -> MacSystemSnapshot {
        let now = Date.now
        triggerSPBluetoothRefreshIfNeeded(force: false)
        return MacSystemSnapshot(
            timestamp: now,
            cpu: collectCPU(),
            memory: collectMemory(),
            gpu: collectGPU(),
            network: collectNetwork(now: now),
            disks: collectDisks(),
            bluetoothDevices: collectBluetoothDevices(),
            topProcesses: collectTopProcesses(sortBy: processSort, limit: 8)
        )
    }

    // MARK: 1. CPU (Mach host_processor_info — 0 subprocesses)

    private func collectCPU() -> CPUSnapshot {
        var cpuCount: natural_t = 0
        var cpuInfo: processor_info_array_t?
        var numCpuInfo: mach_msg_type_number_t = 0
        var usagePercent: Double = 0

        let kr = host_processor_info(
            mach_host_self(),
            PROCESSOR_CPU_LOAD_INFO,
            &cpuCount,
            &cpuInfo,
            &numCpuInfo
        )
        if kr == KERN_SUCCESS, let info = cpuInfo {
            defer {
                let byteSize = vm_size_t(numCpuInfo) * vm_size_t(MemoryLayout<integer_t>.stride)
                vm_deallocate(mach_task_self_, vm_address_t(bitPattern: info), byteSize)
            }
            var user: UInt64 = 0
            var system: UInt64 = 0
            var idle: UInt64 = 0
            var nice: UInt64 = 0
            let stride = Int(CPU_STATE_MAX)
            for core in 0..<Int(cpuCount) {
                let base = core * stride
                user += UInt64(bitPattern: Int64(info[base + Int(CPU_STATE_USER)]))
                system += UInt64(bitPattern: Int64(info[base + Int(CPU_STATE_SYSTEM)]))
                idle += UInt64(bitPattern: Int64(info[base + Int(CPU_STATE_IDLE)]))
                nice += UInt64(bitPattern: Int64(info[base + Int(CPU_STATE_NICE)]))
            }
            lock.withLock {
                let now = Date.now
                if let prevTime = prevCPUTimestamp {
                    let elapsed = now.timeIntervalSince(prevTime)
                    if elapsed < 0.75 {
                        usagePercent = cachedCPUUsagePercent
                    } else {
                        let dUser = user >= prevCPUUser ? user - prevCPUUser : 0
                        let dSys = system >= prevCPUSystem ? system - prevCPUSystem : 0
                        let dIdle = idle >= prevCPUIdle ? idle - prevCPUIdle : 0
                        let dNice = nice >= prevCPUNice ? nice - prevCPUNice : 0
                        let total = dUser + dSys + dIdle + dNice
                        if total > 0 {
                            usagePercent = min(100, max(0, Double(dUser + dSys + dNice) / Double(total) * 100.0))
                        }
                        cachedCPUUsagePercent = usagePercent
                        prevCPUUser = user
                        prevCPUSystem = system
                        prevCPUIdle = idle
                        prevCPUNice = nice
                        prevCPUTimestamp = now
                    }
                } else {
                    prevCPUUser = user
                    prevCPUSystem = system
                    prevCPUIdle = idle
                    prevCPUNice = nice
                    prevCPUTimestamp = now
                }
            }
        }

        var loads = [Double](repeating: 0, count: 3)
        _ = getloadavg(&loads, 3)

        return CPUSnapshot(
            usagePercent: usagePercent,
            load1: loads[0],
            load5: loads[1],
            load15: loads[2],
            logicalCores: logicalCores,
            pCores: pCores,
            eCores: eCores
        )
    }

    // MARK: 2. Memory (Mach host_statistics64 + kern.memorystatus_vm_pressure_level)

    private func collectMemory() -> MemorySnapshot {
        let total = ProcessInfo.processInfo.physicalMemory
        var vmStats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.stride / MemoryLayout<integer_t>.stride)
        let kr = withUnsafeMutablePointer(to: &vmStats) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                host_statistics64(mach_host_self(), HOST_VM_INFO64, intPtr, &count)
            }
        }

        var usedBytes: UInt64 = 0
        if kr == KERN_SUCCESS {
            var pageSize: vm_size_t = 0
            host_page_size(mach_host_self(), &pageSize)
            let pSize = UInt64(pageSize > 0 ? pageSize : 16_384)
            // Matches macOS Activity Monitor: App (internal - purgeable) + Wired + Compressed
            let internalPages = UInt64(vmStats.internal_page_count)
            let purgeable = UInt64(vmStats.purgeable_count)
            let appPages = internalPages >= purgeable ? internalPages - purgeable : internalPages
            let wired = UInt64(vmStats.wire_count)
            let compressed = UInt64(vmStats.compressor_page_count)
            usedBytes = min(total, (appPages + wired + compressed) * pSize)
        }

        let pressureLevel = Self.sysctlInt("kern.memorystatus_vm_pressure_level") ?? 1
        let pressureLabel: String = switch pressureLevel {
        case 4: "紧张"
        case 2: "偏高"
        default: "正常"
        }
        let fraction = total > 0 ? min(1, max(0, Double(usedBytes) / Double(total))) : 0
        return MemorySnapshot(
            usedBytes: usedBytes,
            totalBytes: total,
            usedFraction: fraction,
            pressureLabel: pressureLabel,
            pressureLevel: pressureLevel
        )
    }

    // MARK: 3. GPU (Zero-Root IOKit IOAccelerator PerformanceStatistics)

    private func collectGPU() -> GPUSnapshot {
        var iterator: io_iterator_t = 0
        guard let matching = IOServiceMatching("IOAccelerator"),
              IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) == KERN_SUCCESS else {
            return GPUSnapshot(
                modelName: "Apple GPU",
                deviceUtilization: nil,
                rendererUtilization: nil,
                tilerUtilization: nil,
                inUseMemoryBytes: nil,
                allocatedMemoryBytes: nil
            )
        }
        defer { IOObjectRelease(iterator) }

        var modelName = "Apple GPU"
        var deviceUtil: Double?
        var rendererUtil: Double?
        var tilerUtil: Double?
        var inUseMem: UInt64?
        var allocMem: UInt64?

        var service = IOIteratorNext(iterator)
        while service != 0 {
            defer {
                IOObjectRelease(service)
                service = IOIteratorNext(iterator)
            }
            var propsRef: Unmanaged<CFMutableDictionary>?
            guard IORegistryEntryCreateCFProperties(service, &propsRef, kCFAllocatorDefault, 0) == KERN_SUCCESS,
                  let dict = propsRef?.takeRetainedValue() as? [String: Any] else {
                continue
            }
            if let model = dict["model"] as? String, !model.isEmpty {
                modelName = model
            }
            if let stats = dict["PerformanceStatistics"] as? [String: Any] {
                if let dev = (stats["Device Utilization %"] as? NSNumber)?.doubleValue {
                    deviceUtil = max(deviceUtil ?? 0, dev)
                }
                if let ren = (stats["Renderer Utilization %"] as? NSNumber)?.doubleValue {
                    rendererUtil = max(rendererUtil ?? 0, ren)
                }
                if let til = (stats["Tiler Utilization %"] as? NSNumber)?.doubleValue {
                    tilerUtil = max(tilerUtil ?? 0, til)
                }
                if let mem = (stats["In use system memory"] as? NSNumber)?.uint64Value {
                    inUseMem = max(inUseMem ?? 0, mem)
                }
                if let alloc = (stats["Alloc system memory"] as? NSNumber)?.uint64Value {
                    allocMem = max(allocMem ?? 0, alloc)
                }
            }
        }

        return GPUSnapshot(
            modelName: modelName,
            deviceUtilization: deviceUtil,
            rendererUtilization: rendererUtil,
            tilerUtilization: tilerUtil,
            inUseMemoryBytes: inUseMem,
            allocatedMemoryBytes: allocMem
        )
    }

    // MARK: 4. Network Speed (Darwin getifaddrs AF_LINK delta — 0 subprocesses)

    private static let noisePrefixes = ["lo", "awdl", "llw", "bridge", "gif", "stf", "xhc", "anpi", "ap", "utun", "ipsec"]

    private func collectNetwork(now: Date) -> NetworkSnapshot {
        var ifaddrPtr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddrPtr) == 0, let firstAddr = ifaddrPtr else {
            return NetworkSnapshot(interfaceName: "en0", ipAddress: nil, rxBytesPerSec: 0, txBytesPerSec: 0)
        }
        defer { freeifaddrs(firstAddr) }

        var currentCounters: [String: (rx: UInt64, tx: UInt64)] = [:]
        var ipv4ByInterface: [String: String] = [:]

        var cursor: UnsafeMutablePointer<ifaddrs>? = firstAddr
        while let addr = cursor {
            defer { cursor = addr.pointee.ifa_next }
            let name = String(cString: addr.pointee.ifa_name)
            guard !Self.noisePrefixes.contains(where: { name.hasPrefix($0) }) else { continue }
            let flags = Int32(addr.pointee.ifa_flags)
            guard (flags & IFF_UP) != 0, (flags & IFF_RUNNING) != 0 else { continue }

            guard let sa = addr.pointee.ifa_addr else { continue }
            let family = Int32(sa.pointee.sa_family)
            if family == AF_LINK, let dataPtr = addr.pointee.ifa_data {
                let ifData = dataPtr.assumingMemoryBound(to: if_data.self).pointee
                currentCounters[name] = (rx: UInt64(ifData.ifi_ibytes), tx: UInt64(ifData.ifi_obytes))
            } else if family == AF_INET {
                var hostBuf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(sa, socklen_t(sa.pointee.sa_len), &hostBuf, socklen_t(hostBuf.count), nil, 0, NI_NUMERICHOST) == 0 {
                    let ip = String(decoding: hostBuf.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }, as: UTF8.self)
                    if !ip.hasPrefix("127.") && !ip.hasPrefix("169.254.") {
                        ipv4ByInterface[name] = ip
                    }
                }
            }
        }

        return lock.withLock {
            if let prevTime = prevNetTimestamp {
                let elapsed = now.timeIntervalSince(prevTime)
                if elapsed < 0.75 {
                    return cachedNetwork
                }
                var totalRx: Double = 0
                var totalTx: Double = 0
                var primaryName = ipv4ByInterface.keys.sorted().first ?? currentCounters.keys.sorted().first ?? "en0"
                var bestActivity: Double = -1

                for (name, cur) in currentCounters {
                    guard let prev = prevNetCounters[name] else { continue }
                    let dRx = Self.u32CounterDelta(cur.rx, prev.rx)
                    let dTx = Self.u32CounterDelta(cur.tx, prev.tx)
                    let rxRate = Double(dRx) / elapsed
                    let txRate = Double(dTx) / elapsed
                    totalRx += rxRate
                    totalTx += txRate
                    let activity = rxRate + txRate + (ipv4ByInterface[name] != nil ? 1.0 : 0.0)
                    if activity > bestActivity {
                        bestActivity = activity
                        primaryName = name
                    }
                }

                prevNetCounters = currentCounters
                prevNetTimestamp = now
                let snap = NetworkSnapshot(
                    interfaceName: primaryName,
                    ipAddress: ipv4ByInterface[primaryName],
                    rxBytesPerSec: totalRx,
                    txBytesPerSec: totalTx
                )
                cachedNetwork = snap
                return snap
            }

            let primaryName = ipv4ByInterface.keys.sorted().first ?? currentCounters.keys.sorted().first ?? "en0"
            prevNetCounters = currentCounters
            prevNetTimestamp = now
            let snap = NetworkSnapshot(
                interfaceName: primaryName,
                ipAddress: ipv4ByInterface[primaryName],
                rxBytesPerSec: 0,
                txBytesPerSec: 0
            )
            cachedNetwork = snap
            return snap
        }
    }

    private static func u32CounterDelta(_ cur: UInt64, _ prev: UInt64) -> UInt64 {
        if cur >= prev { return cur - prev }
        // Wrapped around 2^32
        return (UInt64(UInt32.max) - prev) + cur + 1
    }

    // MARK: 5. Disk Storage (APFS Important Usage Capacity matching Finder)

    private func collectDisks() -> [DiskSnapshot] {
        var results: [DiskSnapshot] = []
        if let rootDisk = readVolume(at: URL(fileURLWithPath: "/"), fallbackName: "Macintosh HD") {
            results.append(rootDisk)
        }

        let skippedVolumeNames: Set<String> = ["Recovery", "Preboot", "VM", "Update", "xART", "Hardware", "iSCPreboot", "Macintosh HD - Data"]
        let volumesDir = URL(fileURLWithPath: "/Volumes", isDirectory: true)
        if let entries = try? FileManager.default.contentsOfDirectory(
            at: volumesDir,
            includingPropertiesForKeys: [.isVolumeKey, .isSymbolicLinkKey, .volumeIsReadOnlyKey, .volumeIsBrowsableKey],
            options: [.skipsHiddenFiles]
        ) {
            for url in entries {
                guard !skippedVolumeNames.contains(url.lastPathComponent),
                      let vals = try? url.resourceValues(forKeys: [.isSymbolicLinkKey, .volumeIsReadOnlyKey, .volumeIsBrowsableKey]),
                      vals.isSymbolicLink != true,
                      vals.volumeIsReadOnly != true,
                      vals.volumeIsBrowsable != false else {
                    continue
                }
                if let vol = readVolume(at: url, fallbackName: url.lastPathComponent),
                   !skippedVolumeNames.contains(vol.name) {
                    if !results.contains(where: { $0.name == vol.name && $0.totalBytes == vol.totalBytes }) {
                        results.append(vol)
                    }
                }
            }
        }
        return results
    }

    private func readVolume(at url: URL, fallbackName: String) -> DiskSnapshot? {
        guard let values = try? url.resourceValues(forKeys: [
            .volumeNameKey,
            .volumeTotalCapacityKey,
            .volumeAvailableCapacityForImportantUsageKey,
            .volumeAvailableCapacityKey,
        ]) else {
            return nil
        }
        guard let totalInt = values.volumeTotalCapacity, totalInt > 0 else { return nil }
        let available: UInt64
        if let important = values.volumeAvailableCapacityForImportantUsage, important >= 0 {
            available = UInt64(important)
        } else if let plain = values.volumeAvailableCapacity, plain >= 0 {
            available = UInt64(plain)
        } else {
            available = 0
        }
        let name = values.volumeName?.trimmingCharacters(in: .whitespacesAndNewlines)
        return DiskSnapshot(
            name: (name?.isEmpty == false) ? name! : fallbackName,
            mountPath: url.path,
            totalBytes: UInt64(totalInt),
            availableBytes: min(UInt64(totalInt), available)
        )
    }

    // MARK: 6. Connected Bluetooth Devices & Live Battery (`pmset -g accps` + Cached SPBluetoothDataType)

    private func collectBluetoothDevices() -> [BluetoothDeviceSnapshot] {
        var powerBatteries = Self.readAccessoryBatteriesFromPmset()

        // Also inspect standard IOKit power sources for any USB/Bluetooth peripherals reported there.
        if let blob = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
           let list = IOPSCopyPowerSourcesList(blob)?.takeRetainedValue() as? [CFTypeRef] {
            for ps in list {
                guard let desc = IOPSGetPowerSourceDescription(blob, ps)?.takeUnretainedValue() as? [String: Any] else {
                    continue
                }
                let transport = (desc[kIOPSTransportTypeKey as String] as? String)?.lowercased() ?? ""
                let type = (desc[kIOPSTypeKey as String] as? String)?.lowercased() ?? ""
                let rawName = (desc[kIOPSNameKey as String] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if transport == "internal" || type == "internalbattery" || rawName.isEmpty || rawName.hasPrefix("InternalBattery") {
                    continue
                }
                if let current = (desc[kIOPSCurrentCapacityKey as String] as? NSNumber)?.intValue {
                    let maxCap = (desc[kIOPSMaxCapacityKey as String] as? NSNumber)?.intValue ?? 100
                    let pct = maxCap > 0 ? min(100, max(0, Int(round(Double(current) / Double(maxCap) * 100.0)))) : min(100, max(0, current))
                    if powerBatteries[rawName] == nil {
                        powerBatteries[rawName] = pct
                    }
                }
            }
        }

        let spItems = lock.withLock { cachedSPBluetooth }
        var merged: [BluetoothDeviceSnapshot] = []
        var matchedNames: Set<String> = []

        for item in spItems {
            let livePct = powerBatteries[item.name] ?? item.batteryPercent
            if powerBatteries[item.name] != nil {
                matchedNames.insert(item.name)
            }
            merged.append(BluetoothDeviceSnapshot(
                name: item.name,
                typeLabel: item.typeLabel,
                batteryPercent: livePct,
                batteryDetail: item.batteryDetail,
                rssi: item.rssi
            ))
        }

        // Include any live accessory power sources not yet present in cached SPBluetooth output.
        for (name, pct) in powerBatteries where !matchedNames.contains(name) {
            merged.append(BluetoothDeviceSnapshot(
                name: name,
                typeLabel: "蓝牙外设",
                batteryPercent: pct,
                batteryDetail: nil,
                rssi: nil
            ))
        }

        // Sort: devices with battery first (lowest battery first so warnings are top), then other connected devices.
        return merged.sorted { lhs, rhs in
            switch (lhs.batteryPercent, rhs.batteryPercent) {
            case let (l?, r?):
                if l != r { return l < r }
                return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            case (_?, nil):
                return true
            case (nil, _?):
                return false
            case (nil, nil):
                return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            }
        }
    }

    /// Reads real-time BLE / Bluetooth accessory batteries from `/usr/bin/pmset -g accps` (< 5ms).
    /// Example line: ` -Mi DMMS2 (id=53811157)\t83%; `
    private static func readAccessoryBatteriesFromPmset() -> [String: Int] {
        let proc = Process()
        let out = Pipe()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
        proc.arguments = ["-g", "accps"]
        proc.standardOutput = out
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
            let data = out.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()
            guard proc.terminationStatus == 0 else { return [:] }
            let text = String(decoding: data, as: UTF8.self)
            var result: [String: Int] = [:]
            for rawLine in text.split(whereSeparator: \.isNewline) {
                let line = String(rawLine)
                guard let dashIdx = line.firstIndex(of: "-"),
                      let tabIdx = line.firstIndex(of: "\t"),
                      dashIdx < tabIdx else {
                    continue
                }
                let rawHeader = String(line[line.index(after: dashIdx)..<tabIdx])
                let name: String
                if let idRange = rawHeader.range(of: " (id=") {
                    name = String(rawHeader[..<idRange.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
                } else {
                    name = rawHeader.trimmingCharacters(in: .whitespacesAndNewlines)
                }
                // Skip unnamed internal battery lines such as ` - (id=53810058)\t87%; discharging present: true`
                guard !name.isEmpty, !name.hasPrefix("InternalBattery") else { continue }
                let valuePart = String(line[line.index(after: tabIdx)...])
                if let pctIdx = valuePart.firstIndex(of: "%") {
                    let numStr = String(valuePart[..<pctIdx]).trimmingCharacters(in: .whitespacesAndNewlines)
                    if let pct = Int(numStr) {
                        result[name] = min(100, max(0, pct))
                    }
                }
            }
            return result
        } catch {
            return [:]
        }
    }

    private func triggerSPBluetoothRefreshIfNeeded(force: Bool) {
        let shouldStart: Bool = lock.withLock {
            if isFetchingSPBluetooth { return false }
            if !force && Date.now.timeIntervalSince(lastSPBluetoothFetch) < 30 {
                return false
            }
            isFetchingSPBluetooth = true
            return true
        }
        guard shouldStart else { return }

        DispatchQueue.global(qos: .utility).async { [weak self] in
            let parsed = Self.fetchSPBluetoothConnected()
            self?.lock.withLock {
                if let parsed {
                    self?.cachedSPBluetooth = parsed
                }
                self?.lastSPBluetoothFetch = Date.now
                self?.isFetchingSPBluetooth = false
            }
        }
    }

    private static func fetchSPBluetoothConnected() -> [SPBluetoothItem]? {
        let proc = Process()
        let out = Pipe()
        proc.executableURL = URL(fileURLWithPath: "/usr/sbin/system_profiler")
        proc.arguments = ["-json", "SPBluetoothDataType"]
        proc.standardOutput = out
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
            let data = out.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()
            guard proc.terminationStatus == 0,
                  let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let entries = root["SPBluetoothDataType"] as? [[String: Any]] else {
                return nil
            }
            var items: [SPBluetoothItem] = []
            for entry in entries {
                guard let connectedList = entry["device_connected"] as? [[String: Any]] else { continue }
                for deviceWrapper in connectedList {
                    for (name, rawProps) in deviceWrapper {
                        guard let props = rawProps as? [String: Any] else { continue }
                        let minor = (props["device_minorType"] as? String) ?? ""
                        let typeLabel = localizedBluetoothType(minor)
                        let rssi = (props["device_rssi"] as? String).flatMap(Int.init)
                            ?? (props["device_rssi"] as? NSNumber)?.intValue

                        let mainPct = parsePercent(props["device_batteryLevelMain"])
                        let leftPct = parsePercent(props["device_batteryLevelLeft"])
                        let rightPct = parsePercent(props["device_batteryLevelRight"])
                        let casePct = parsePercent(props["device_batteryLevelCase"])

                        var detailParts: [String] = []
                        if let l = leftPct { detailParts.append("左 \(l)%") }
                        if let r = rightPct { detailParts.append("右 \(r)%") }
                        if let c = casePct { detailParts.append("盒 \(c)%") }

                        let effectivePct = mainPct ?? [leftPct, rightPct].compactMap { $0 }.min()
                        items.append(SPBluetoothItem(
                            name: name,
                            typeLabel: typeLabel,
                            batteryPercent: effectivePct,
                            batteryDetail: detailParts.isEmpty ? nil : detailParts.joined(separator: " · "),
                            rssi: rssi
                        ))
                    }
                }
            }
            return items
        } catch {
            return nil
        }
    }

    private static func parsePercent(_ value: Any?) -> Int? {
        if let num = value as? NSNumber {
            return min(100, max(0, num.intValue))
        }
        if let str = value as? String {
            let digits = str.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "%", with: "")
            if let v = Int(digits) { return min(100, max(0, v)) }
        }
        return nil
    }

    private static func localizedBluetoothType(_ raw: String) -> String {
        switch raw.lowercased() {
        case "keyboard": "键盘"
        case "mouse": "鼠标"
        case "trackpad": "触控板"
        case "headphones", "headset": "耳机/音箱"
        case "speaker", "loudspeaker": "音箱"
        case "gamepad", "joystick": "手柄"
        case "": "蓝牙设备"
        default: raw
        }
    }

    // MARK: 7. Top Processes (`ps -Aceo pid=,pcpu=,pmem=,rss=,comm=`)

    private func collectTopProcesses(sortBy: String, limit: Int) -> [ProcessSnapshot] {
        let proc = Process()
        let out = Pipe()
        proc.executableURL = URL(fileURLWithPath: "/bin/ps")
        proc.arguments = ["-Aceo", "pid=,pcpu=,pmem=,rss=,comm="]
        proc.standardOutput = out
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
            let data = out.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()
            guard proc.terminationStatus == 0 else { return [] }
            let selfPID = getpid()
            let text = String(decoding: data, as: UTF8.self)
            var list: [ProcessSnapshot] = []
            list.reserveCapacity(128)
            for rawLine in text.split(whereSeparator: \.isNewline) {
                let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
                guard !trimmed.isEmpty else { continue }
                let parts = trimmed.split(maxSplits: 4, omittingEmptySubsequences: true, whereSeparator: \.isWhitespace)
                guard parts.count == 5,
                      let pid = Int32(parts[0]),
                      pid != selfPID,
                      let cpu = Double(parts[1]),
                      let mem = Double(parts[2]),
                      let rssKB = UInt64(parts[3]) else {
                    continue
                }
                let rawName = String(parts[4]).trimmingCharacters(in: .whitespacesAndNewlines)
                let shortName = rawName.split(separator: "/").last.map(String.init) ?? rawName
                if shortName == "ps" || shortName.isEmpty { continue }
                list.append(ProcessSnapshot(
                    pid: pid,
                    name: shortName,
                    cpuPercent: cpu,
                    memoryPercent: mem,
                    rssBytes: rssKB * 1024
                ))
            }

            if sortBy == "memory" {
                list.sort { lhs, rhs in
                    if lhs.rssBytes != rhs.rssBytes { return lhs.rssBytes > rhs.rssBytes }
                    return lhs.cpuPercent > rhs.cpuPercent
                }
            } else {
                list.sort { lhs, rhs in
                    if lhs.cpuPercent != rhs.cpuPercent { return lhs.cpuPercent > rhs.cpuPercent }
                    return lhs.rssBytes > rhs.rssBytes
                }
            }
            return Array(list.prefix(limit))
        } catch {
            return []
        }
    }

    private static func sysctlInt(_ name: String) -> Int? {
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        guard sysctlbyname(name, &value, &size, nil, 0) == 0 else { return nil }
        return Int(value)
    }
}
