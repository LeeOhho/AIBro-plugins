import Foundation

// MARK: - Pure, Deterministic Telemetry Algorithms & Parsers

public enum TelemetryAlgorithms {
    // Disk critical threshold: >= 90% used AND < 30 GB available.
    // Avoids false alarms on large SSDs (e.g. a 2 TB drive at 90% still has 200 GB free).
    public static let diskCriticalUsedFraction: Double = 0.90
    public static let diskCriticalFreeBytes: UInt64 = 30_000_000_000

    // Longest sampling gap that still describes live throughput. A bigger gap means
    // this process was not scheduled across it — lid-close sleep, a host restart or a
    // stalled queue. Dividing such a counter delta by the gap would publish a nonsense
    // rate, so rate collectors rebase their baseline and keep the previous reading.
    public static let maxSamplingGapSeconds: TimeInterval = 15

    public static let noiseInterfacePrefixes: [String] = [
        "lo", "awdl", "llw", "bridge", "gif", "stf", "xhc", "anpi", "ap",
    ]
    public static let tunnelInterfacePrefixes: [String] = [
        "utun", "tun", "ipsec", "ppp",
    ]

    // MARK: 1. Apple Silicon Parked-Core Aware CPU Calculation

    /// Computes per-core and tick-weighted total CPU usage across two `host_processor_info` snapshots.
    ///
    /// On Apple Silicon, parked efficiency/performance cores stop accumulating idle ticks.
    /// Dividing `busy / (busy + idle)` over raw deltas misreports a mostly-sleeping core as 90-100% busy.
    /// Flooring each core's denominator to the wall-clock window (`elapsedSeconds * ticksPerSecond`)
    /// accounts for parked time as idle, and computing total usage as `sum(busy) / sum(window)`
    /// prevents a briefly woken core from inflating the system total.
    public static func computeParkedAwareCPUUsage(
        previousCores: [CPUCoreTicks],
        currentCores: [CPUCoreTicks],
        elapsedSeconds: Double,
        ticksPerSecond: Double = 100.0
    ) -> (totalPercent: Double, perCorePercent: [Double])? {
        guard !previousCores.isEmpty,
              previousCores.count == currentCores.count,
              elapsedSeconds > 0,
              ticksPerSecond > 0 else {
            return nil
        }

        let wallTicks = elapsedSeconds * ticksPerSecond
        var perCore: [Double] = []
        perCore.reserveCapacity(currentCores.count)
        var busySum: Double = 0
        var windowSum: Double = 0

        for idx in 0..<currentCores.count {
            let prev = previousCores[idx]
            let cur = currentCores[idx]
            let dUser = u32TickDelta(cur.user, prev.user)
            let dSys = u32TickDelta(cur.system, prev.system)
            let dIdle = u32TickDelta(cur.idle, prev.idle)
            let dNice = u32TickDelta(cur.nice, prev.nice)

            let busy = Double(dUser + dSys + dNice)
            let rawTotal = busy + Double(dIdle)
            let window = max(rawTotal, wallTicks)
            let pct = window > 0 ? min(100.0, max(0.0, (busy / window) * 100.0)) : 0.0
            perCore.append(pct)
            busySum += busy
            windowSum += window
        }

        guard windowSum > 0 else { return nil }
        let total = min(100.0, max(0.0, (busySum / windowSum) * 100.0))
        return (total, perCore)
    }

    /// Computes delta for Mach 32-bit `natural_t` CPU tick counters.
    public static func u32TickDelta(_ current: UInt64, _ previous: UInt64) -> UInt64 {
        if current >= previous { return current - previous }
        // Natural 32-bit wrap-around only if previous was near UInt32.max
        let wrapped = (UInt64(UInt32.max) - previous) + current + 1
        // Guard against unexpected counter reset
        return wrapped <= 100_000 ? wrapped : 0
    }

    // MARK: 2. 64-Bit Counter Delta & Tunnel-Aware Network Totals

    /// Computes delta for 64-bit byte counters (`if_data64`, `IOBlockStorageDriver`).
    /// On interface/device reset (`current < previous`), returns 0 instead of synthesizing a multi-GB spike.
    public static func u64CounterDelta(_ current: UInt64, _ previous: UInt64) -> UInt64 {
        guard current >= previous else { return 0 }
        return current - previous
    }

    public static func isNoiseInterface(_ name: String) -> Bool {
        let lower = name.lowercased()
        return noiseInterfacePrefixes.contains { lower.hasPrefix($0) }
    }

    public static func isTunnelInterface(_ name: String) -> Bool {
        let lower = name.lowercased()
        return tunnelInterfacePrefixes.contains { lower.hasPrefix($0) }
    }

    /// Selects primary interface and computes de-duplicated RX/TX totals.
    /// When the default route is a VPN/TUN interface (`utun*`), tunnel and physical carrier counters
    /// overlap; we keep both visible in `interfaces`, but report the routed tunnel's rate as the total
    /// instead of double-counting traffic.
    public static func summarizeNetwork(
        interfaces: [NetworkInterfaceRate],
        defaultRouteInterface: String?,
        proxy: ProxySnapshot,
        interfaceDisplayNames: [String: String] = [:]
    ) -> NetworkSnapshot {
        // Filter out idle, IP-less secondary ports (e.g. unplugged Thunderbolt ports) unless default route
        let meaningful = interfaces.filter { iface in
            iface.isDefaultRoute || iface.ipAddress != nil || (iface.rxBytesPerSec + iface.txBytesPerSec) > 0
        }
        let candidates = meaningful.isEmpty ? interfaces : meaningful

        let sorted = candidates.sorted { lhs, rhs in
            let lhsDefaultTunnel = lhs.isDefaultRoute && lhs.isTunnel
            let rhsDefaultTunnel = rhs.isDefaultRoute && rhs.isTunnel
            if lhsDefaultTunnel != rhsDefaultTunnel { return lhsDefaultTunnel }
            if lhs.isDefaultRoute != rhs.isDefaultRoute {
                let lhsTotal = lhs.rxBytesPerSec + lhs.txBytesPerSec
                let rhsTotal = rhs.rxBytesPerSec + rhs.txBytesPerSec
                if lhsTotal == rhsTotal { return lhs.isDefaultRoute }
            }
            let lhsActivity = lhs.rxBytesPerSec + lhs.txBytesPerSec
            let rhsActivity = rhs.rxBytesPerSec + rhs.txBytesPerSec
            if lhsActivity != rhsActivity { return lhsActivity > rhsActivity }
            return lhs.name < rhs.name
        }

        // Preserve default route interface in the top 3 even when idle
        var visible = Array(sorted.prefix(3))
        if let defName = defaultRouteInterface,
           !visible.contains(where: { $0.name == defName }),
           let defItem = sorted.first(where: { $0.name == defName }) {
            if visible.count == 3 {
                visible[2] = defItem
            } else {
                visible.append(defItem)
            }
        }

        // Determine totals without double-counting tunnel + carrier
        let totalRx: Double
        let totalTx: Double
        let primary: NetworkInterfaceRate?

        if let routedTunnel = visible.first(where: { $0.isDefaultRoute && $0.isTunnel }) {
            totalRx = routedTunnel.rxBytesPerSec
            totalTx = routedTunnel.txBytesPerSec
            primary = routedTunnel
        } else {
            let physicalOnly = visible.filter { !$0.isTunnel }
            totalRx = physicalOnly.reduce(0) { $0 + $1.rxBytesPerSec }
            totalTx = physicalOnly.reduce(0) { $0 + $1.txBytesPerSec }
            primary = physicalOnly.first(where: { $0.isDefaultRoute })
                ?? physicalOnly.first
                ?? visible.first
        }

        let resolvedName = primary?.name ?? defaultRouteInterface ?? "en0"
        let displayName = localizeNetworkPortName(
            interfaceDisplayNames[resolvedName],
            bsdName: resolvedName,
            isTunnel: primary?.isTunnel ?? false
        )

        return NetworkSnapshot(
            interfaceName: resolvedName,
            interfaceDisplayName: displayName,
            ipAddress: primary?.ipAddress,
            rxBytesPerSec: totalRx,
            txBytesPerSec: totalTx,
            isTunnel: primary?.isTunnel ?? false,
            proxy: proxy,
            interfaces: visible
        )
    }

    public static func localizeNetworkPortName(_ rawDisplayName: String?, bsdName: String, isTunnel: Bool) -> String {
        if isTunnel { return "VPN" }
        guard let raw = rawDisplayName?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return bsdName
        }
        let lower = raw.lowercased()
        if lower.contains("wi-fi") || lower.contains("wifi") || lower.contains("airport") {
            return "Wi-Fi"
        }
        if lower == "ethernet" || lower.hasPrefix("ethernet") || lower.contains("lan") {
            return "以太网"
        }
        if lower.contains("thunderbolt") {
            return "雷雳网桥"
        }
        if lower.contains("usb") {
            return "USB 网络"
        }
        return raw
    }

    // MARK: 3. System Proxy & VPN Tunnel Classification

    /// Parses `SCDynamicStoreCopyProxies` dictionary into a `ProxySnapshot`.
    /// Distinguishes explicit HTTP/HTTPS/SOCKS/PAC proxies from routed VPN tunnels
    /// so iCloud Private Relay or VPN tunnels are never mislabeled as an HTTP proxy.
    public static func parseSystemProxyDictionary(
        _ dict: [String: Any]?,
        activeTunnelInterface: String?
    ) -> ProxySnapshot {
        if let dict {
            if isEnabledFlag(dict["SOCKSEnable"]) {
                let host = joinHostPort(dict["SOCKSProxy"] as? String, dict["SOCKSPort"])
                return ProxySnapshot(enabled: true, kind: "SOCKS", host: host, isTunnel: false)
            }
            if isEnabledFlag(dict["HTTPSEnable"]) {
                let host = joinHostPort(dict["HTTPSProxy"] as? String, dict["HTTPSPort"])
                return ProxySnapshot(enabled: true, kind: "HTTPS", host: host, isTunnel: false)
            }
            if isEnabledFlag(dict["HTTPEnable"]) {
                let host = joinHostPort(dict["HTTPProxy"] as? String, dict["HTTPPort"])
                return ProxySnapshot(enabled: true, kind: "HTTP", host: host, isTunnel: false)
            }
            if isEnabledFlag(dict["ProxyAutoConfigEnable"]) {
                let pacRaw = (dict["ProxyAutoConfigURLString"] as? String) ?? ""
                let pacHost = URL(string: pacRaw)?.host ?? ""
                return ProxySnapshot(enabled: true, kind: "PAC", host: pacHost, isTunnel: false)
            }
        }

        if let tun = activeTunnelInterface, !tun.isEmpty {
            return ProxySnapshot(enabled: true, kind: "TUN", host: tun, isTunnel: true)
        }
        return .direct
    }

    private static func isEnabledFlag(_ raw: Any?) -> Bool {
        if let num = raw as? NSNumber { return num.intValue != 0 }
        if let str = raw as? String { return str == "1" || str.lowercased() == "true" }
        return false
    }

    private static func joinHostPort(_ host: String?, _ portRaw: Any?) -> String {
        let trimmedHost = (host ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedHost.isEmpty else { return "" }
        if let portNum = portRaw as? NSNumber, portNum.intValue > 0 {
            return "\(trimmedHost):\(portNum.intValue)"
        }
        if let portStr = portRaw as? String, let portInt = Int(portStr.trimmingCharacters(in: .whitespacesAndNewlines)), portInt > 0 {
            return "\(trimmedHost):\(portInt)"
        }
        return trimmedHost
    }

    // MARK: 4. Disk Critical Threshold & Plist Parsing

    public static func isDiskCriticallyLow(usedFraction: Double, availableBytes: UInt64) -> Bool {
        usedFraction >= diskCriticalUsedFraction && availableBytes < diskCriticalFreeBytes
    }

    public static func normalizeSmartStatus(_ raw: String?) -> DiskSmartStatus {
        switch (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "verified": .verified
        case "failing", "failed": .failing
        case "not supported", "unsupported": .unsupported
        default: .unknown
        }
    }

    public static func parseDiskutilPlist(_ data: Data) -> (isExternal: Bool?, smartStatus: DiskSmartStatus, baseDevice: String?) {
        guard let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any] else {
            return (nil, .unknown, nil)
        }
        let isInternal = plist["Internal"] as? Bool
        let smartRaw = plist["SMARTStatus"] as? String
        let parentWhole = plist["ParentWholeDisk"] as? String
        return (isInternal.map { !$0 }, normalizeSmartStatus(smartRaw), parentWhole)
    }

    // MARK: 5. Battery & Power Dictionary Parsing (`AppleSmartBattery` / `SPPowerDataType`)

    /// Parses raw `IORegistryEntryCreateCFProperties` dictionary from `AppleSmartBattery`.
    /// Handles both MacBooks (with battery) and Apple Silicon desktop Macs (`BatteryInstalled = false`,
    /// reading `PowerTelemetryData["SystemPowerIn"]`).
    public static func parseAppleSmartBatteryProperties(
        _ dict: [String: Any],
        packTempCelsius: Double? = nil,
        smcDesktopWatts: Double? = nil,
        systemCondition: String? = nil,
        systemMaxCapacityPercent: Int? = nil,
        systemCycleCount: Int? = nil
    ) -> PowerSnapshot {
        let installed = (dict["BatteryInstalled"] as? Bool)
            ?? ((dict["BatteryInstalled"] as? NSNumber)?.boolValue ?? false)
        let isCharging = (dict["IsCharging"] as? Bool)
            ?? ((dict["IsCharging"] as? NSNumber)?.boolValue ?? false)
        let externalConnected = (dict["ExternalConnected"] as? Bool)
            ?? ((dict["ExternalConnected"] as? NSNumber)?.boolValue ?? !installed)

        let currentCap = (dict["CurrentCapacity"] as? NSNumber)?.intValue
        let maxCap = (dict["MaxCapacity"] as? NSNumber)?.intValue
        var batteryPercent: Int?
        if installed, let cur = currentCap {
            if let maxC = maxCap, maxC > 0 && maxC != 100 {
                batteryPercent = min(100, max(0, Int(round(Double(cur) / Double(maxC) * 100.0))))
            } else {
                batteryPercent = min(100, max(0, cur))
            }
        }

        let rawTimeRem = (dict["TimeRemaining"] as? NSNumber)?.intValue
        let timeRemainingMinutes: Int? = if installed, let t = rawTimeRem, t > 0 && t < 6000 {
            t
        } else {
            nil
        }

        let rawCycle = (dict["CycleCount"] as? NSNumber)?.intValue
        let cycleCount: Int? = {
            guard installed else { return nil }
            if let c = rawCycle, c > 0 { return c }
            if let sc = systemCycleCount, sc > 0 { return sc }
            return nil
        }()

        // Health percent: prefer Apple's SPPowerDataType Maximum Capacity when available;
        // otherwise compute AppleRawMaxCapacity / DesignCapacity (never MaxCapacity, which is 100 on Apple Silicon).
        let designCap = (dict["DesignCapacity"] as? NSNumber)?.intValue ?? 0
        let rawMaxCap = (dict["AppleRawMaxCapacity"] as? NSNumber)?.intValue ?? 0
        let nominalCap = (dict["NominalChargeCapacity"] as? NSNumber)?.intValue ?? 0
        let computedHealth: Int? = {
            guard installed, designCap > 0 else { return nil }
            let cap = rawMaxCap > 0 ? rawMaxCap : nominalCap
            guard cap > 0 else { return nil }
            return min(100, max(0, Int(round(Double(cap) * 100.0 / Double(designCap)))))
        }()
        let healthPercent = (systemMaxCapacityPercent ?? 0) > 0 ? systemMaxCapacityPercent : computedHealth

        // Temperature: AppleSmartBattery reports centi-degrees Celsius (e.g. 3120 -> 31.2°C).
        var batteryTemp: Double? = packTempCelsius
        if batteryTemp == nil, let tempRaw = (dict["Temperature"] as? NSNumber)?.doubleValue, tempRaw > 0 {
            let celsius = tempRaw >= 1000 ? (tempRaw / 100.0) : tempRaw
            if celsius > 0 && celsius < 100 {
                batteryTemp = celsius
            }
        }

        // Adapter wattage from normalized AdapterDetails
        var adapterWatts: Double?
        if let adapter = dict["AdapterDetails"] as? [String: Any],
           let watts = (adapter["Watts"] as? NSNumber)?.doubleValue,
           watts > 0 {
            adapterWatts = watts
        }

        // System power & battery power from PowerTelemetryData or top-level keys
        let telemetry = dict["PowerTelemetryData"] as? [String: Any]
        var systemPowerWatts: Double?
        if let sysMW = (telemetry?["SystemPowerIn"] as? NSNumber)?.doubleValue
            ?? (dict["SystemPowerIn"] as? NSNumber)?.doubleValue
            ?? (telemetry?["SystemLoad"] as? NSNumber)?.doubleValue,
           sysMW > 0 && sysMW < 1_000_000 {
            systemPowerWatts = sysMW / 1000.0
        } else if let vIn = (telemetry?["SystemVoltageIn"] as? NSNumber)?.doubleValue,
                  let iIn = (telemetry?["SystemCurrentIn"] as? NSNumber)?.doubleValue,
                  vIn > 0 && iIn > 0 {
            let watts = (vIn * iIn) / 1_000_000.0
            if watts > 0 && watts < 1000 {
                systemPowerWatts = watts
            }
        }
        if !installed, (systemPowerWatts == nil || systemPowerWatts == 0),
           let smcW = smcDesktopWatts, smcW > 0 && smcW < 1000 {
            systemPowerWatts = smcW
        }

        var batteryPowerWatts: Double?
        if installed {
            if let bpMW = signedDouble(telemetry?["BatteryPower"]) ?? signedDouble(dict["BatteryPower"]),
               bpMW > -200_000 && bpMW < 200_000, bpMW != 0 {
                batteryPowerWatts = bpMW / 1000.0
            } else if let voltageMV = (dict["AppleRawBatteryVoltage"] as? NSNumber)?.doubleValue
                        ?? (dict["Voltage"] as? NSNumber)?.doubleValue,
                      let amperageMA = signedDouble(dict["InstantAmperage"]) ?? signedDouble(dict["Amperage"]),
                      voltageMV > 0 && amperageMA != 0 {
                // Negative amperage = discharging -> report positive batteryPowerWatts for discharge
                let watts = -(voltageMV * amperageMA) / 1_000_000.0
                if watts > -200 && watts < 200 {
                    batteryPowerWatts = watts
                }
            }
        }

        return PowerSnapshot(
            hasBattery: installed,
            batteryPercent: batteryPercent,
            isCharging: isCharging,
            isPluggedIn: externalConnected,
            timeRemainingMinutes: timeRemainingMinutes,
            cycleCount: cycleCount,
            healthPercent: healthPercent,
            condition: systemCondition,
            batteryTempCelsius: batteryTemp,
            adapterWatts: adapterWatts,
            systemPowerWatts: systemPowerWatts,
            batteryPowerWatts: batteryPowerWatts
        )
    }

    private static func signedDouble(_ raw: Any?) -> Double? {
        guard let num = raw as? NSNumber else { return nil }
        let signed = num.int64Value
        return Double(signed)
    }

    /// Parses `system_profiler SPPowerDataType -json` for macOS-reported Battery Condition & Maximum Capacity.
    public static func parseSPPowerJSON(_ data: Data) -> (condition: String?, maxCapacityPercent: Int?, cycleCount: Int?) {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let items = root["SPPowerDataType"] as? [[String: Any]] else {
            return (nil, nil, nil)
        }
        for item in items {
            guard let healthInfo = item["sppower_battery_health_info"] as? [String: Any] else { continue }
            let rawCond = healthInfo["sppower_battery_health"] as? String
            let condition = rawCond.map(localizedBatteryCondition)
            let cycles = (healthInfo["sppower_battery_cycle_count"] as? NSNumber)?.intValue
                ?? (healthInfo["sppower_battery_cycle_count"] as? String).flatMap(Int.init)
            let maxCapStr = healthInfo["sppower_battery_health_maximum_capacity"] as? String
            let maxCap = parsePercent(maxCapStr)
            return (condition, maxCap, cycles)
        }
        return (nil, nil, nil)
    }

    public static func localizedBatteryCondition(_ raw: String) -> String {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "good", "normal": "正常"
        case "fair", "replace soon": "一般"
        case "poor", "service recommended", "replace now", "check battery": "建议维修"
        default: raw
        }
    }

    public static func parsePercent(_ value: Any?) -> Int? {
        if let num = value as? NSNumber {
            return min(100, max(0, num.intValue))
        }
        if let str = value as? String {
            let digits = str.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "%", with: "")
            if let v = Int(digits) { return min(100, max(0, v)) }
        }
        return nil
    }

    // MARK: 6. Strict `ps` Parsing & Zombie Attribution

    /// Parses output from `/bin/ps -Aeo pid=,ppid=,state=,pcpu=,pmem=,rss=,comm=`.
    public static func parseProcessTable(_ text: String, selfPID: Int32) -> [ProcessSnapshot] {
        var list: [ProcessSnapshot] = []
        list.reserveCapacity(128)
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { continue }
            let parts = trimmed.split(maxSplits: 6, omittingEmptySubsequences: true, whereSeparator: \.isWhitespace)
            guard parts.count == 7,
                  let pid = Int32(parts[0]),
                  let ppid = Int32(parts[1]),
                  pid > 0, ppid >= 0, pid != selfPID,
                  isValidProcessState(String(parts[2])),
                  let cpu = Double(parts[3]),
                  let mem = Double(parts[4]),
                  let rssKB = UInt64(parts[5]) else {
                continue
            }
            let command = String(parts[6]).trimmingCharacters(in: .whitespacesAndNewlines)
            let shortName = command.split(separator: "/").last.map(String.init) ?? command
            if shortName == "ps" || shortName.isEmpty { continue }
            list.append(ProcessSnapshot(
                pid: pid,
                ppid: ppid,
                state: String(parts[2]),
                name: shortName,
                command: command,
                cpuPercent: cpu,
                memoryPercent: mem,
                rssBytes: rssKB * 1024
            ))
        }
        return list
    }

    public static func isValidProcessState(_ state: String) -> Bool {
        guard let first = state.first else { return false }
        let validLead: Set<Character> = ["?", "D", "I", "R", "S", "T", "U", "W", "Z"]
        return validLead.contains(first)
    }

    public static func summarizeZombies(processes: [ProcessSnapshot], limit: Int = 3) -> (count: Int, parents: [ZombieParentSnapshot]) {
        var zombieCount = 0
        var byParent: [Int32: Int] = [:]
        var namesByPID: [Int32: String]?

        for proc in processes {
            guard proc.state.hasPrefix("Z") else { continue }
            zombieCount += 1
            guard proc.ppid > 0 else { continue }
            if namesByPID == nil {
                var index: [Int32: String] = [:]
                index.reserveCapacity(processes.count)
                for p in processes { index[p.pid] = p.name }
                namesByPID = index
            }
            byParent[proc.ppid, default: 0] += 1
        }

        let parents = byParent.map { ppid, count in
            ZombieParentSnapshot(pid: ppid, name: namesByPID?[ppid] ?? "PID \(ppid)", count: count)
        }
        .sorted { lhs, rhs in
            if lhs.count != rhs.count { return lhs.count > rhs.count }
            if lhs.name != rhs.name { return lhs.name < rhs.name }
            return lhs.pid < rhs.pid
        }
        return (zombieCount, Array(parents.prefix(max(0, limit))))
    }

    /// Extracts the outermost `.app` bundle name from a macOS executable path so multi-process
    /// apps (e.g. `Antigravity Helper (Renderer)`, `QQ Helper`, `Google Chrome Helper`) aggregate
    /// under their parent application name (`Antigravity`, `QQ`, `Google Chrome`).
    /// Falls back to stripping `" Helper"` / `" Helper (...)"` suffixes if only a process basename is available.
    public static func extractAppBundleName(fromCommand command: String) -> String? {
        if let range = command.range(of: ".app/") {
            let beforeDotApp = command[..<range.lowerBound]
            if let lastSlash = beforeDotApp.lastIndex(of: "/") {
                let name = String(beforeDotApp[beforeDotApp.index(after: lastSlash)...])
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !name.isEmpty { return name }
            } else {
                let trimmed = String(beforeDotApp).trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { return trimmed }
            }
        }
        let baseName = command.split(separator: "/").last.map(String.init) ?? command
        if let helperRange = baseName.range(of: " Helper (") {
            let prefix = String(baseName[..<helperRange.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !prefix.isEmpty { return prefix }
        } else if baseName.hasSuffix(" Helper") {
            let prefix = String(baseName.dropLast(" Helper".count)).trimmingCharacters(in: .whitespacesAndNewlines)
            if !prefix.isEmpty { return prefix }
        }
        return nil
    }

    /// Keep helpers with the outer bundle. Matching only its title conflates
    /// independently installed applications. Do not resolve symlinks or touch disk.
    static func outerBundlePath(_ command: String) -> String? {
        guard command.hasPrefix("/"), let boundary = command.range(of: ".app/") else { return nil }
        return String(command[..<boundary.upperBound].dropLast())
    }

    /// Aggregates processes belonging to the same `.app` bundle (summing CPU, memory%, and RSS)
    /// while preserving standalone daemons/CLIs individually, then sorts and returns top `limit`.
    public static func aggregateProcessesByApp(
        _ processes: [ProcessSnapshot],
        sortBy: String,
        limit: Int
    ) -> [ProcessSnapshot] {
        struct Bucket {
            var displayName: String
            var leadPID: Int32
            var leadPPID: Int32
            var leadState: String
            var leadCommand: String
            var leadCPU: Double
            var totalCPU: Double
            var totalMemPercent: Double
            var totalRSS: UInt64
            var count: Int
        }

        var buckets: [String: Bucket] = [:]
        var standalone: [ProcessSnapshot] = []
        standalone.reserveCapacity(processes.count)

        for proc in processes {
            if let appName = extractAppBundleName(fromCommand: proc.command) {
                let key = outerBundlePath(proc.command) ?? "name:" + appName.lowercased()
                if var existing = buckets[key] {
                    existing.totalCPU += proc.cpuPercent
                    existing.totalMemPercent += proc.memoryPercent
                    existing.totalRSS &+= proc.rssBytes
                    existing.count += 1
                    if proc.cpuPercent > existing.leadCPU {
                        existing.leadCPU = proc.cpuPercent
                        existing.leadPID = proc.pid
                        existing.leadPPID = proc.ppid
                        existing.leadState = proc.state
                        existing.leadCommand = proc.command
                    }
                    buckets[key] = existing
                } else {
                    buckets[key] = Bucket(
                        displayName: appName,
                        leadPID: proc.pid,
                        leadPPID: proc.ppid,
                        leadState: proc.state,
                        leadCommand: proc.command,
                        leadCPU: proc.cpuPercent,
                        totalCPU: proc.cpuPercent,
                        totalMemPercent: proc.memoryPercent,
                        totalRSS: proc.rssBytes,
                        count: 1
                    )
                }
            } else {
                standalone.append(proc)
            }
        }

        var combined = standalone
        combined.reserveCapacity(standalone.count + buckets.count)
        for bucket in buckets.values {
            combined.append(ProcessSnapshot(
                pid: bucket.leadPID,
                ppid: bucket.leadPPID,
                state: bucket.leadState,
                name: bucket.displayName,
                command: bucket.leadCommand,
                cpuPercent: bucket.totalCPU,
                memoryPercent: bucket.totalMemPercent,
                rssBytes: bucket.totalRSS,
                processCount: bucket.count
            ))
        }

        return rankApplications(combined, sortBy: sortBy, limit: limit)
    }

    static func rankApplications(_ combined: [ProcessSnapshot], sortBy: String, limit: Int) -> [ProcessSnapshot] {
        let sorted: [ProcessSnapshot]
        if sortBy == "memory" {
            sorted = combined.sorted { lhs, rhs in
                if lhs.rssBytes != rhs.rssBytes { return lhs.rssBytes > rhs.rssBytes }
                if lhs.cpuPercent != rhs.cpuPercent { return lhs.cpuPercent > rhs.cpuPercent }
                return lhs.pid < rhs.pid
            }
        } else {
            sorted = combined.sorted { lhs, rhs in
                if lhs.cpuPercent != rhs.cpuPercent { return lhs.cpuPercent > rhs.cpuPercent }
                if lhs.rssBytes != rhs.rssBytes { return lhs.rssBytes > rhs.rssBytes }
                return lhs.pid < rhs.pid
            }
        }
        return Array(sorted.prefix(max(0, limit)))
    }

    // MARK: 7. Bluetooth `pmset -g accps` Parser

    public static func parsePmsetAccps(_ text: String) -> [String: Int] {
        parsePmsetAccpsDetailed(text).named
    }

    /// Parses `/usr/bin/pmset -g accps`, returning both named accessory batteries AND unnamed
    /// BLE accessory battery lines (e.g. ` - (id=53810058)\t87%;` emitted when macOS strips CJK
    /// names like `小米蓝牙语音遥控器`). Always excludes `InternalBattery*`.
    public static func parsePmsetAccpsDetailed(_ text: String) -> (named: [String: Int], unnamed: [Int]) {
        var named: [String: Int] = [:]
        var unnamed: [Int] = []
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
            guard !name.hasPrefix("InternalBattery") else { continue }
            let valuePart = String(line[line.index(after: tabIdx)...])
            guard let pctIdx = valuePart.firstIndex(of: "%") else { continue }
            let numStr = String(valuePart[..<pctIdx]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard let rawPct = Int(numStr) else { continue }
            let pct = min(100, max(0, rawPct))
            if name.isEmpty {
                // Only treat as BLE accessory when line has `(id=...)` and is not InternalBattery
                if rawHeader.contains("(id=") {
                    unnamed.append(pct)
                }
            } else {
                named[name] = pct
            }
        }
        return (named, unnamed)
    }

    // MARK: 8. Tier Label Normalization

    public static func shortCode(forPerfLevelName name: String, index: Int) -> String {
        let lower = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower.contains("super") { return "S" }
        if lower.contains("perf") { return "P" }
        if lower.contains("eff") { return "E" }
        return index == 0 ? "P" : "E"
    }

    // MARK: 9. Formatting Helpers

    public static func formatUptime(_ seconds: UInt64) -> String {
        let days = seconds / 86_400
        let hours = (seconds % 86_400) / 3_600
        let mins = (seconds % 3_600) / 60
        if days > 0 {
            return "\(days) 天 \(hours) 小时"
        }
        if hours > 0 {
            return "\(hours) 小时 \(mins) 分"
        }
        return "\(max(1, mins)) 分钟"
    }

    public static func formatDurationMinutes(_ minutes: Int) -> String {
        let h = minutes / 60
        let m = minutes % 60
        if h > 0 {
            return "\(h) 小时 \(m) 分"
        }
        return "\(m) 分钟"
    }

    // MARK: 10. Sparkline Normalization & Host Capability Gating

    /// Normalizes a fixed-scale percentage series (`0...100`) to `0.0...1.0`.
    public static func normalizePercentSeries(_ values: [Double]) -> [Double] {
        values.map { raw in
            guard raw.isFinite else { return 0 }
            return min(1.0, max(0.0, raw / 100.0))
        }
    }

    /// Normalizes a pair of rate series (e.g. RX + TX) against their shared window peak
    /// with a minimum noise floor so tiny idle pings do not appear as full-scale spikes.
    public static func normalizeRatePair(
        primary: [Double],
        secondary: [Double],
        floor: Double
    ) -> (primary: [Double], secondary: [Double]) {
        let peakPrimary = primary.filter(\.isFinite).max() ?? 0
        let peakSecondary = secondary.filter(\.isFinite).max() ?? 0
        let scale = max(floor, max(peakPrimary, peakSecondary))
        guard scale > 0 else {
            return (primary.map { _ in 0 }, secondary.map { _ in 0 })
        }
        let normP = primary.map { v -> Double in
            guard v.isFinite else { return 0 }
            return min(1.0, max(0.0, v / scale))
        }
        let normS = secondary.map { v -> Double in
            guard v.isFinite else { return 0 }
            return min(1.0, max(0.0, v / scale))
        }
        return (normP, normS)
    }

    /// Log-compressed shared-scale normalization for multi-decade throughput (e.g. KB/s ↔ MB/s network RX/TX):
    /// preserves a visible calm baseline for low traffic (never flattened to zero AND never falsely stretched
    /// to 1.0 full height during idle 3 KB/s noise) while keeping RX and TX on the exact same vertical scale.
    public static func normalizeLogRatePair(
        primary: [Double],
        secondary: [Double],
        floor: Double = 65_536.0,
        unitDivisor: Double = 1_024.0
    ) -> (primary: [Double], secondary: [Double]) {
        let div = max(1.0, unitDivisor)
        let peakPrimary = primary.filter { $0.isFinite && $0 > 0 }.max() ?? 0
        let peakSecondary = secondary.filter { $0.isFinite && $0 > 0 }.max() ?? 0
        let refPeak = max(floor, max(peakPrimary, peakSecondary))
        let denom = log1p(refPeak / div)
        guard denom > 0 else {
            return (primary.map { _ in 0 }, secondary.map { _ in 0 })
        }
        let normP = primary.map { v -> Double in
            guard v.isFinite && v > 0 else { return 0 }
            return min(1.0, max(0.0, log1p(v / div) / denom))
        }
        let normS = secondary.map { v -> Double in
            guard v.isFinite && v > 0 else { return 0 }
            return min(1.0, max(0.0, log1p(v / div) / denom))
        }
        return (normP, normS)
    }

    /// Normalizes a single unbounded metric series (e.g. system wattage) against its peak with a floor.
    public static func normalizePeakSeries(_ values: [Double], floor: Double) -> [Double] {
        let peak = values.filter(\.isFinite).max() ?? 0
        let scale = max(floor, peak)
        guard scale > 0 else { return values.map { _ in 0 } }
        return values.map { v in
            guard v.isFinite else { return 0 }
            return min(1.0, max(0.0, v / scale))
        }
    }

    /// Checks whether the connected AI Bro host supports declarative `type: "bars"` blocks
    /// (introduced in AI Bro v1.2.2 alongside lossy block decoding).
    /// Non-SemVer dev strings (e.g. `"dev"`) are treated as compatible.
    public static func hostSupportsBarsBlock(hostVersion: String?) -> Bool {
        guard let raw = hostVersion?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return false
        }
        let clean = raw.hasPrefix("v") || raw.hasPrefix("V") ? String(raw.dropFirst()) : raw
        let core = clean.split(separator: "-", maxSplits: 1).first.map(String.init) ?? clean
        let parts = core.split(separator: ".").compactMap { Int($0) }
        guard parts.count >= 2 else {
            // Non-SemVer development builds (e.g. "dev") run latest host code.
            return true
        }
        let major = parts[0]
        let minor = parts[1]
        let patch = parts.count >= 3 ? parts[2] : 0
        // Legacy pre-1.0 date versions (e.g. 2026.12.5) predate v1.2.2.
        if major >= 2000 { return false }
        if major != 1 { return major > 1 }
        if minor != 2 { return minor > 2 }
        return patch >= 2
    }

    // MARK: 9. Local AI Runtimes & AI Tool Process Footprint

    /// Parses JSON response from Ollama's local loopback `GET http://127.0.0.1:11434/api/ps`.
    public static func parseOllamaPSResponse(_ data: Data) -> [LocalAIModelSnapshot] {
        verifiedOllamaModels(data) ?? []
    }

    // A missing list cannot confirm that the requested model stopped.
    static func verifiedOllamaModels(_ data: Data?) -> [LocalAIModelSnapshot]? {
        guard let data, let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              root["error"] == nil, let models = root["models"] as? [[String: Any]] else { return nil }
        func bytes(_ raw: Any?) -> UInt64 {
            guard let n = raw as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
                  let value = UInt64(exactly: n) else { return 0 }
            return value
        }
        var out: [LocalAIModelSnapshot] = []
        out.reserveCapacity(models.count)
        for item in models {
            guard let rawName = (item["name"] as? String) ?? (item["model"] as? String) else { return nil }
            let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty, name.utf8.count <= 512, !name.hasPrefix("-"),
                  name.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
            let size = bytes(item["size"])
            let vram = bytes(item["size_vram"])
            out.append(LocalAIModelSnapshot(name: name, sizeBytes: size, vramBytes: vram))
        }
        return out.sorted { lhs, rhs in
            let lMem = lhs.vramBytes > 0 ? lhs.vramBytes : lhs.sizeBytes
            let rMem = rhs.vramBytes > 0 ? rhs.vramBytes : rhs.sizeBytes
            if lMem != rMem { return lMem > rMem }
            return lhs.name < rhs.name
        }
    }

    /// Detects running local AI inference runtimes and dev container engines from the process table.
    /// Aggregates helper/worker processes per runtime and returns an empty list when none are active.
    public static func detectLocalAIRuntimes(
        from processes: [ProcessSnapshot],
        ollamaModels: [LocalAIModelSnapshot] = [],
        extraModelsByRuntimeID: [String: [LocalAIModelSnapshot]] = [:],
        ollamaIdleSeconds: TimeInterval = 0
    ) -> [LocalAIRuntimeSnapshot] {
        struct RuntimeMeta {
            let id: String
            let name: String
            let symbol: String
            let port: Int?
        }
        struct Acc {
            let meta: RuntimeMeta
            var rssBytes: UInt64 = 0
            var cpuPercent: Double = 0
            var processCount: Int = 0
        }

        var buckets: [String: Acc] = [:]

        func classify(_ proc: ProcessSnapshot) -> RuntimeMeta? {
            let lowerName = proc.name.lowercased()
            let lowerCmd = proc.command.lowercased()
            let appName = extractAppBundleName(fromCommand: proc.command)?.lowercased()

            if lowerName == "ollama" || appName == "ollama" || lowerCmd.hasSuffix("/ollama") {
                return RuntimeMeta(id: "ollama", name: "Ollama", symbol: "cpu", port: 11434)
            }
            if lowerName == "lm studio" || lowerName == "lms" || appName == "lm studio" {
                return RuntimeMeta(id: "lm-studio", name: "LM Studio", symbol: "cpu", port: 1234)
            }
            if lowerName == "magpie" || appName == "magpie" || lowerCmd.hasSuffix("/magpie") {
                return RuntimeMeta(id: "magpie", name: "Magpie Gateway", symbol: "arrow.triangle.branch", port: 3425)
            }
            if lowerName == "litellm" || lowerCmd.hasSuffix("/litellm") {
                return RuntimeMeta(id: "litellm", name: "LiteLLM", symbol: "arrow.triangle.branch", port: 4000)
            }
            if lowerName == "llama-server" || lowerName == "llama-cli" || lowerName == "llama-mtmd-cli" {
                return RuntimeMeta(id: "llama-cpp", name: "llama.cpp", symbol: "terminal", port: 8080)
            }
            if lowerName.contains("mlx_lm") || lowerName.contains("mlx-lm") || lowerName.contains("mlx_vlm") || lowerCmd.contains("mlx_lm") {
                return RuntimeMeta(id: "mlx-server", name: "MLX Server", symbol: "sparkles", port: 8080)
            }
            if lowerName == "jan" || appName == "jan" {
                return RuntimeMeta(id: "jan", name: "Jan", symbol: "cpu", port: 1337)
            }
            if lowerName == "vllm" || lowerName == "sglang" || lowerCmd.hasSuffix("/vllm") || lowerCmd.hasSuffix("/sglang") {
                return RuntimeMeta(id: "vllm", name: lowerName == "sglang" ? "SGLang" : "vLLM", symbol: "bolt.horizontal.circle", port: 8000)
            }
            if lowerName == "exo" || lowerCmd.hasSuffix("/exo") {
                return RuntimeMeta(id: "exo", name: "Exo Cluster", symbol: "point.3.connected.trianglepath.dotted", port: 52415)
            }
            if lowerName == "local-ai" || lowerName == "localai" || lowerCmd.hasSuffix("/local-ai") {
                return RuntimeMeta(id: "localai", name: "LocalAI", symbol: "cpu", port: 8080)
            }
            if lowerName == "comfyui" || appName == "comfyui" || lowerCmd.contains("/comfyui.app/") {
                return RuntimeMeta(id: "comfyui", name: "ComfyUI", symbol: "photo.on.rectangle", port: 8188)
            }
            if lowerName == "whisper-server" || lowerName == "whisper-cli" || appName == "macwhisper" || appName == "superwhisper" {
                let display = appName == "macwhisper" ? "MacWhisper" : (appName == "superwhisper" ? "Superwhisper" : "Whisper")
                return RuntimeMeta(id: "whisper", name: display, symbol: "waveform", port: nil)
            }
            if lowerName == "orbstack" || lowerName.hasPrefix("orbstack-") || appName == "orbstack" {
                return RuntimeMeta(id: "orbstack", name: "OrbStack", symbol: "shippingbox", port: nil)
            }
            if lowerName == "com.docker.backend" || lowerName == "com.docker.virtualization"
                || lowerName == "docker desktop" || lowerName == "dockerd" || lowerName == "colima"
                || appName == "docker" || appName == "docker desktop" {
                return RuntimeMeta(id: "docker", name: "Docker", symbol: "shippingbox", port: nil)
            }
            if lowerName == "podman" || lowerName == "gvproxy" || lowerName.hasPrefix("podman-") {
                return RuntimeMeta(id: "podman", name: "Podman", symbol: "shippingbox", port: nil)
            }
            if lowerName == "limactl" || lowerName.hasPrefix("lima-") {
                return RuntimeMeta(id: "lima", name: "Lima", symbol: "shippingbox", port: nil)
            }
            if lowerName == "container-apiserver" || lowerName == "container-runtime-linux" {
                return RuntimeMeta(id: "apple-container", name: "Apple Container", symbol: "shippingbox", port: nil)
            }
            return nil
        }

        for proc in processes {
            guard let meta = classify(proc) else { continue }
            var acc = buckets[meta.id] ?? Acc(meta: meta)
            acc.rssBytes &+= proc.rssBytes
            acc.cpuPercent += proc.cpuPercent
            acc.processCount += max(1, proc.processCount)
            buckets[meta.id] = acc
        }

        let runtimes = buckets.values.map { acc in
            LocalAIRuntimeSnapshot(id: acc.meta.id, name: acc.meta.name, symbol: acc.meta.symbol,
                port: acc.meta.port, rssBytes: acc.rssBytes, cpuPercent: acc.cpuPercent,
                processCount: acc.processCount, loadedModels: [], idleSeconds: 0, supportsModelUnload: false)
        }
        return runtimeDetails(runtimes, ollamaModels: ollamaModels,
                              extraModelsByRuntimeID: extraModelsByRuntimeID, ollamaIdleSeconds: ollamaIdleSeconds)
    }

    /// Model residency and idle duration are live even when the process sample is unchanged.
    static func runtimeDetails(
        _ runtimes: [LocalAIRuntimeSnapshot],
        ollamaModels: [LocalAIModelSnapshot],
        extraModelsByRuntimeID: [String: [LocalAIModelSnapshot]],
        ollamaIdleSeconds: TimeInterval
    ) -> [LocalAIRuntimeSnapshot] {
        runtimes.map { app in
            let models = app.id == "ollama" ? ollamaModels : (extraModelsByRuntimeID[app.id] ?? [])
            guard !models.isEmpty else { return app }
            return LocalAIRuntimeSnapshot(
                id: app.id, name: app.name, symbol: app.symbol, port: app.port, rssBytes: app.rssBytes,
                cpuPercent: app.cpuPercent, processCount: app.processCount, loadedModels: models,
                idleSeconds: app.id == "ollama" ? ollamaIdleSeconds : 0, supportsModelUnload: app.id == "ollama"
            )
        }
        .sorted { lhs, rhs in
            if lhs.loadedModels.isEmpty != rhs.loadedModels.isEmpty {
                return !lhs.loadedModels.isEmpty
            }
            if lhs.effectiveMemoryBytes != rhs.effectiveMemoryBytes {
                return lhs.effectiveMemoryBytes > rhs.effectiveMemoryBytes
            }
            return lhs.name < rhs.name
        }
    }

    /// Estimates comfortable Apple Silicon local LLM quantization capacity based on physical Unified Memory.
    public static func recommendedLocalModelTier(totalMemoryBytes: UInt64, locale: MonitorLocale) -> String {
        let gb = Double(totalMemoryBytes) / 1_073_741_824.0
        if gb >= 120 { return locale.text("本地承载 ≤ 120B Q4", "Local fit ≤ 120B Q4") }
        if gb >= 60 { return locale.text("本地承载 ≤ 70B Q4", "Local fit ≤ 70B Q4") }
        if gb >= 32 { return locale.text("本地承载 ≤ 32B Q4", "Local fit ≤ 32B Q4") }
        if gb >= 22 { return locale.text("本地承载 ≤ 14B Q4", "Local fit ≤ 14B Q4") }
        if gb >= 14 { return locale.text("本地承载 ≤ 8B Q4", "Local fit ≤ 8B Q4") }
        return locale.text("本地承载 ≤ 4B Q4", "Local fit ≤ 4B Q4")
    }

    private static var knownAIToolNames: Set<String> {
        AIEcosystemCatalog.knownAIToolProcessNames
    }

    /// Returns true if an aggregated or standalone process belongs to a curated AI desktop app, CLI, or local LLM runtime.
    public static func isAIToolProcess(name: String, command: String) -> Bool {
        let lowerName = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if knownAIToolNames.contains(lowerName) {
            return true
        }
        if let appName = extractAppBundleName(fromCommand: command)?.lowercased(),
           knownAIToolNames.contains(appName) {
            return true
        }
        let base = (command.split(separator: "/").last.map(String.init) ?? "").lowercased()
        return !base.isEmpty && knownAIToolNames.contains(base)
    }

    /// Computes total memory and CPU footprint of all running AI desktop apps, CLIs, and local LLM servers.
    public static func computeAIProcessFootprint(from processes: [ProcessSnapshot]) -> AIProcessFootprint {
        guard !processes.isEmpty else { return .empty }
        return footprintOfApplications(aggregateProcessesByApp(processes, sortBy: "memory", limit: processes.count))
    }

    static func footprintOfApplications(_ aggregated: [ProcessSnapshot]) -> AIProcessFootprint {
        var appCount = 0
        var totalRSS: UInt64 = 0
        var totalCPU: Double = 0
        for proc in aggregated where isAIToolProcess(name: proc.name, command: proc.command) {
            appCount += 1
            totalRSS &+= proc.rssBytes
            totalCPU += proc.cpuPercent
        }
        return AIProcessFootprint(
            appCount: appCount,
            totalRSSBytes: totalRSS,
            totalCPUPercent: totalCPU
        )
    }

    // MARK: 10. Host v2.8.0 Raw-Scale Charts & Compact JSON Float Quantization

    /// Quantizes finite doubles to fixed decimal places as `NSDecimalNumber` so `JSONSerialization`
    /// emits compact exact decimals (`14.2` instead of `14.199999999999999`), slashing JSON-RPC frame sizes ~40–60%.
    /// Bridges seamlessly back to `[Double]` via `NSNumber` in Swift.
    public static func quantizeSeriesForJSON(
        _ values: [Double],
        decimals: Int = 2,
        maxPoints: Int = 180
    ) -> [NSDecimalNumber] {
        guard !values.isEmpty else { return [] }
        let slice = values.count > maxPoints ? Array(values.suffix(maxPoints)) : values
        let clampedDecimals = min(4, max(0, decimals))
        let factor = pow(10.0, Double(clampedDecimals))
        return slice.map { quantizeNumberForJSON($0, decimals: clampedDecimals, factor: factor) }
    }

    public static func quantizeNumberForJSON(
        _ value: Double,
        decimals: Int = 2,
        factor: Double? = nil
    ) -> NSDecimalNumber {
        guard value.isFinite else { return NSDecimalNumber.zero }
        let clampedDecimals = min(4, max(0, decimals))
        let mult = factor ?? pow(10.0, Double(clampedDecimals))
        let scaled = (value * mult).rounded()
        if abs(scaled) >= Double(UInt64.max / 2) {
            return NSDecimalNumber(value: (scaled / mult))
        }
        let isNegative = scaled < 0
        let mantissa = UInt64(abs(scaled))
        if mantissa == 0 {
            return NSDecimalNumber.zero
        }
        return NSDecimalNumber(mantissa: mantissa, exponent: Int16(-clampedDecimals), isNegative: isNegative)
    }

    /// Converts paired RX / TX raw byte-per-second series into a shared human-readable physical unit
    /// (`KB/s` or `MB/s`) with a calm floor ceiling for Host v2.8.0 `ui.mirrorTrace` + `ui.chartRawScale`.
    public static func scaleRawNetworkRatePair(
        rxBytesPerSec: [Double],
        txBytesPerSec: [Double],
        maxPoints: Int = 120
    ) -> (rx: [Double], tx: [Double], unit: String, ceiling: Double, decimals: Int) {
        let rxSlice = rxBytesPerSec.count > maxPoints ? Array(rxBytesPerSec.suffix(maxPoints)) : rxBytesPerSec
        let txSlice = txBytesPerSec.count > maxPoints ? Array(txBytesPerSec.suffix(maxPoints)) : txBytesPerSec
        let peakRx = rxSlice.filter(\.isFinite).max() ?? 0
        let peakTx = txSlice.filter(\.isFinite).max() ?? 0
        let peakBytes = max(peakRx, peakTx)

        if peakBytes >= 1_048_576.0 {
            let divisor = 1_048_576.0
            let rxScaled = rxSlice.map { $0.isFinite ? max(0, $0 / divisor) : 0 }
            let txScaled = txSlice.map { $0.isFinite ? max(0, $0 / divisor) : 0 }
            let peakMB = peakBytes / divisor
            let ceiling = max(1.0, (peakMB * 1.15 * 10.0).rounded(.up) / 10.0)
            return (rxScaled, txScaled, "MB/s", ceiling, 2)
        } else {
            let divisor = 1_024.0
            let rxScaled = rxSlice.map { $0.isFinite ? max(0, $0 / divisor) : 0 }
            let txScaled = txSlice.map { $0.isFinite ? max(0, $0 / divisor) : 0 }
            let peakKB = peakBytes / divisor
            // Calm 64 KB/s floor keeps idle 3 KB/s noise gentle while preserving real KB/s probe readings.
            let ceiling = max(64.0, (peakKB * 1.15).rounded(.up))
            return (rxScaled, txScaled, "KB/s", ceiling, 1)
        }
    }

    /// Formats a compact 2-point X-axis time span anchor for Host v2.8.0 `scale.labels` (e.g. `["-3m", "现在"]`).
    public static func historyTimeAnchorLabels(spanSeconds: TimeInterval, locale: MonitorLocale) -> [String]? {
        guard spanSeconds >= 10 else { return nil }
        let startLabel: String
        if spanSeconds >= 120 {
            let mins = Int((spanSeconds / 60.0).rounded())
            startLabel = "-\(mins)m"
        } else {
            let secs = Int(spanSeconds.rounded())
            startLabel = "-\(secs)s"
        }
        return [startLabel, locale.text("现在", "Now")]
    }
}

// MARK: - Fixed-Capacity Chronological Ring Buffer

public struct TelemetryRingBuffer: Sendable, Equatable {
    private var storage: [Double]
    private var writeIndex: Int = 0
    private var count: Int = 0
    public let capacity: Int

    public init(capacity: Int = 60) {
        let cap = max(2, capacity)
        self.capacity = cap
        self.storage = Array(repeating: 0, count: cap)
    }

    public mutating func append(_ value: Double) {
        let safe = value.isFinite ? max(0, value) : 0
        storage[writeIndex] = safe
        writeIndex = (writeIndex + 1) % capacity
        if count < capacity {
            count += 1
        }
    }

    /// Returns stored values in chronological order (oldest -> newest).
    public func values() -> [Double] {
        guard count > 0 else { return [] }
        if count < capacity {
            return Array(storage[0..<count])
        }
        var out: [Double] = []
        out.reserveCapacity(capacity)
        out.append(contentsOf: storage[writeIndex..<capacity])
        out.append(contentsOf: storage[0..<writeIndex])
        return out
    }
}

// MARK: - Sustained Runaway Process Watcher

/// Tracks processes by `(pid, ppid, command)` across samples and only raises an alert
/// when a process stays at or above `cpuThreshold` continuously for at least `windowSeconds`.
public final class ProcessWatcher: @unchecked Sendable {
    private struct Identity: Hashable {
        let pid: Int32
        let ppid: Int32
        let command: String
    }

    private struct Track {
        var proc: ProcessSnapshot
        var firstAbove: Date?
        var triggeredAt: Date?
    }

    public let cpuThreshold: Double
    public let windowSeconds: TimeInterval
    private var tracks: [Identity: Track] = [:]

    public init(cpuThreshold: Double = 100.0, windowSeconds: TimeInterval = 30.0) {
        self.cpuThreshold = cpuThreshold
        self.windowSeconds = windowSeconds
    }

    public func update(now: Date, processes: [ProcessSnapshot]) -> [ProcessAlertSnapshot] {
        var seen: Set<Identity> = []
        seen.reserveCapacity(processes.count)

        for proc in processes where proc.pid > 0 {
            let key = Identity(pid: proc.pid, ppid: proc.ppid, command: proc.command)
            seen.insert(key)

            var track = tracks[key] ?? Track(proc: proc, firstAbove: nil, triggeredAt: nil)
            track.proc = proc

            if proc.cpuPercent >= cpuThreshold {
                if track.firstAbove == nil {
                    track.firstAbove = now
                }
                if let first = track.firstAbove, now.timeIntervalSince(first) >= windowSeconds {
                    if track.triggeredAt == nil {
                        track.triggeredAt = now
                    }
                }
            } else {
                track.firstAbove = nil
                track.triggeredAt = nil
            }
            tracks[key] = track
        }

        tracks = tracks.filter { seen.contains($0.key) }
        return activeAlerts(now: now)
    }

    public func activeAlerts(now: Date) -> [ProcessAlertSnapshot] {
        tracks.values
            .compactMap { track -> ProcessAlertSnapshot? in
                guard let first = track.firstAbove, track.triggeredAt != nil else { return nil }
                let sustained = max(Int(windowSeconds), Int(now.timeIntervalSince(first).rounded()))
                return ProcessAlertSnapshot(
                    pid: track.proc.pid,
                    name: track.proc.name,
                    cpuPercent: track.proc.cpuPercent,
                    threshold: cpuThreshold,
                    sustainedSeconds: sustained
                )
            }
            .sorted { lhs, rhs in
                if lhs.cpuPercent != rhs.cpuPercent { return lhs.cpuPercent > rhs.cpuPercent }
                return lhs.pid < rhs.pid
            }
    }
}
