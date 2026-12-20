import Foundation

// MARK: - Telemetry Snapshot Models

public enum ThermalPressureLevel: String, Sendable, Equatable {
    case nominal
    case fair
    case serious
    case critical

    public var label: String {
        switch self {
        case .nominal: "正常"
        case .fair: "温热"
        case .serious: "较热"
        case .critical: "过热限频"
        }
    }

    public var tone: String {
        switch self {
        case .nominal: "neutral"
        case .fair: "neutral"
        case .serious: "warning"
        case .critical: "critical"
        }
    }

    public static func from(_ state: ProcessInfo.ThermalState) -> ThermalPressureLevel {
        switch state {
        case .nominal: .nominal
        case .fair: .fair
        case .serious: .serious
        case .critical: .critical
        @unknown default: .nominal
        }
    }
}

public struct CPUCoreTier: Sendable, Equatable {
    public let name: String
    public let shortCode: String
    public let count: Int

    public init(name: String, shortCode: String, count: Int) {
        self.name = name
        self.shortCode = shortCode
        self.count = count
    }
}

public struct CPUCoreTicks: Sendable, Equatable {
    public let user: UInt64
    public let system: UInt64
    public let idle: UInt64
    public let nice: UInt64

    public init(user: UInt64, system: UInt64, idle: UInt64, nice: UInt64) {
        self.user = user
        self.system = system
        self.idle = idle
        self.nice = nice
    }
}

public struct CPUSnapshot: Sendable, Equatable {
    public let usagePercent: Double
    public let perCoreUsage: [Double]
    public let load1: Double
    public let load5: Double
    public let load15: Double
    public let logicalCores: Int
    public let tiers: [CPUCoreTier]
    public let thermalState: ThermalPressureLevel

    public init(
        usagePercent: Double,
        perCoreUsage: [Double] = [],
        load1: Double,
        load5: Double,
        load15: Double,
        logicalCores: Int,
        tiers: [CPUCoreTier] = [],
        thermalState: ThermalPressureLevel = .nominal
    ) {
        self.usagePercent = usagePercent
        self.perCoreUsage = perCoreUsage
        self.load1 = load1
        self.load5 = load5
        self.load15 = load15
        self.logicalCores = logicalCores
        self.tiers = tiers
        self.thermalState = thermalState
    }

    public var topologySummary: String {
        let tierSum = tiers.reduce(0) { $0 + $1.count }
        if !tiers.isEmpty && tierSum == logicalCores {
            let parts = tiers.map { "\($0.count)\($0.shortCode)" }.joined(separator: "+")
            return "\(logicalCores) 核 (\(parts))"
        }
        return "\(logicalCores) 核"
    }
}

public struct MemorySnapshot: Sendable, Equatable {
    public let usedBytes: UInt64
    public let totalBytes: UInt64
    public let usedFraction: Double
    public let appBytes: UInt64
    public let wiredBytes: UInt64
    public let compressedBytes: UInt64
    public let cachedBytes: UInt64
    public let swapUsedBytes: UInt64
    public let swapTotalBytes: UInt64
    public let pressureLabel: String
    public let pressureLevel: Int // 1 normal, 2 warn, 4 critical

    public init(
        usedBytes: UInt64,
        totalBytes: UInt64,
        usedFraction: Double,
        appBytes: UInt64 = 0,
        wiredBytes: UInt64 = 0,
        compressedBytes: UInt64 = 0,
        cachedBytes: UInt64 = 0,
        swapUsedBytes: UInt64 = 0,
        swapTotalBytes: UInt64 = 0,
        pressureLabel: String,
        pressureLevel: Int
    ) {
        self.usedBytes = usedBytes
        self.totalBytes = totalBytes
        self.usedFraction = usedFraction
        self.appBytes = appBytes
        self.wiredBytes = wiredBytes
        self.compressedBytes = compressedBytes
        self.cachedBytes = cachedBytes
        self.swapUsedBytes = swapUsedBytes
        self.swapTotalBytes = swapTotalBytes
        self.pressureLabel = pressureLabel
        self.pressureLevel = pressureLevel
    }

    public var swapUsedFraction: Double {
        guard swapTotalBytes > 0 else { return 0 }
        return min(1, max(0, Double(swapUsedBytes) / Double(swapTotalBytes)))
    }
}

public struct GPUSnapshot: Sendable, Equatable {
    public let modelName: String
    public let deviceUtilization: Double? // 0...100
    public let rendererUtilization: Double?
    public let tilerUtilization: Double?
    public let inUseMemoryBytes: UInt64?
    public let allocatedMemoryBytes: UInt64?

    public init(
        modelName: String,
        deviceUtilization: Double?,
        rendererUtilization: Double?,
        tilerUtilization: Double?,
        inUseMemoryBytes: UInt64?,
        allocatedMemoryBytes: UInt64?
    ) {
        self.modelName = modelName
        self.deviceUtilization = deviceUtilization
        self.rendererUtilization = rendererUtilization
        self.tilerUtilization = tilerUtilization
        self.inUseMemoryBytes = inUseMemoryBytes
        self.allocatedMemoryBytes = allocatedMemoryBytes
    }
}

public struct ProxySnapshot: Sendable, Equatable {
    public let enabled: Bool
    public let kind: String // HTTP | HTTPS | SOCKS | PAC | TUN
    public let host: String
    public let isTunnel: Bool

    public static let direct = ProxySnapshot(enabled: false, kind: "", host: "", isTunnel: false)

    public init(enabled: Bool, kind: String, host: String, isTunnel: Bool) {
        self.enabled = enabled
        self.kind = kind
        self.host = host
        self.isTunnel = isTunnel
    }

    public var shortLabel: String {
        guard enabled else { return "直连" }
        if isTunnel {
            return host.isEmpty ? "VPN 隧道" : "VPN (\(host))"
        }
        if host.isEmpty {
            return "代理 \(kind)"
        }
        return "代理 \(kind) \(host)"
    }
}

public struct NetworkInterfaceRate: Sendable, Equatable {
    public let name: String
    public let ipAddress: String?
    public let rxBytesPerSec: Double
    public let txBytesPerSec: Double
    public let isDefaultRoute: Bool
    public let isTunnel: Bool

    public init(
        name: String,
        ipAddress: String?,
        rxBytesPerSec: Double,
        txBytesPerSec: Double,
        isDefaultRoute: Bool,
        isTunnel: Bool
    ) {
        self.name = name
        self.ipAddress = ipAddress
        self.rxBytesPerSec = rxBytesPerSec
        self.txBytesPerSec = txBytesPerSec
        self.isDefaultRoute = isDefaultRoute
        self.isTunnel = isTunnel
    }
}

public struct NetworkSnapshot: Sendable, Equatable {
    public let interfaceName: String
    public let interfaceDisplayName: String
    public let ipAddress: String?
    public let rxBytesPerSec: Double
    public let txBytesPerSec: Double
    public let isTunnel: Bool
    public let proxy: ProxySnapshot
    public let interfaces: [NetworkInterfaceRate]

    public init(
        interfaceName: String,
        interfaceDisplayName: String? = nil,
        ipAddress: String?,
        rxBytesPerSec: Double,
        txBytesPerSec: Double,
        isTunnel: Bool = false,
        proxy: ProxySnapshot = .direct,
        interfaces: [NetworkInterfaceRate] = []
    ) {
        self.interfaceName = interfaceName
        self.interfaceDisplayName = interfaceDisplayName ?? interfaceName
        self.ipAddress = ipAddress
        self.rxBytesPerSec = rxBytesPerSec
        self.txBytesPerSec = txBytesPerSec
        self.isTunnel = isTunnel
        self.proxy = proxy
        self.interfaces = interfaces
    }
}

public struct FanSnapshot: Sendable, Equatable {
    public let index: Int
    public let actualRPM: Double
    public let minRPM: Double
    public let maxRPM: Double

    public init(index: Int, actualRPM: Double, minRPM: Double, maxRPM: Double) {
        self.index = index
        self.actualRPM = actualRPM
        self.minRPM = minRPM
        self.maxRPM = maxRPM
    }

    public var speedFraction: Double {
        guard maxRPM > 0 else { return 0 }
        return min(1.0, max(0.0, actualRPM / maxRPM))
    }

    public var speedPercent: Int {
        Int((speedFraction * 100.0).rounded())
    }
}

public struct SensorThermalSnapshot: Sendable, Equatable {
    public let cpuTempCelsius: Double?
    public let gpuTempCelsius: Double?
    public let fans: [FanSnapshot]

    public static let empty = SensorThermalSnapshot(cpuTempCelsius: nil, gpuTempCelsius: nil, fans: [])

    public init(cpuTempCelsius: Double?, gpuTempCelsius: Double?, fans: [FanSnapshot] = []) {
        self.cpuTempCelsius = cpuTempCelsius
        self.gpuTempCelsius = gpuTempCelsius
        self.fans = fans
    }
}

public struct DiskIOSnapshot: Sendable, Equatable {
    public let readBytesPerSec: Double
    public let writeBytesPerSec: Double

    public static let zero = DiskIOSnapshot(readBytesPerSec: 0, writeBytesPerSec: 0)

    public init(readBytesPerSec: Double, writeBytesPerSec: Double) {
        self.readBytesPerSec = readBytesPerSec
        self.writeBytesPerSec = writeBytesPerSec
    }
}

public enum DiskSmartStatus: String, Sendable, Equatable {
    case verified
    case failing
    case unsupported
    case unknown

    public var label: String? {
        switch self {
        case .verified: "SMART 正常"
        case .failing: "SMART 异常"
        case .unsupported: nil
        case .unknown: nil
        }
    }
}

public struct DiskSnapshot: Sendable, Equatable {
    public let name: String
    public let mountPath: String
    public let totalBytes: UInt64
    public let availableBytes: UInt64
    public let purgeableBytes: UInt64
    public let isExternal: Bool
    public let smartStatus: DiskSmartStatus

    public init(
        name: String,
        mountPath: String,
        totalBytes: UInt64,
        availableBytes: UInt64,
        purgeableBytes: UInt64 = 0,
        isExternal: Bool = false,
        smartStatus: DiskSmartStatus = .unknown
    ) {
        self.name = name
        self.mountPath = mountPath
        self.totalBytes = totalBytes
        self.availableBytes = availableBytes
        self.purgeableBytes = purgeableBytes
        self.isExternal = isExternal
        self.smartStatus = smartStatus
    }

    public var usedBytes: UInt64 { totalBytes >= availableBytes ? totalBytes - availableBytes : 0 }
    public var usedFraction: Double { totalBytes > 0 ? min(1, max(0, Double(usedBytes) / Double(totalBytes))) : 0 }
    public var freeFraction: Double { 1.0 - usedFraction }
    public var isCriticalLowSpace: Bool {
        TelemetryAlgorithms.isDiskCriticallyLow(usedFraction: usedFraction, availableBytes: availableBytes)
    }
    public var isWarningLowSpace: Bool {
        !isCriticalLowSpace && usedFraction >= 0.85 && availableBytes < 60_000_000_000
    }
}

public struct PowerSnapshot: Sendable, Equatable {
    public let hasBattery: Bool
    public let batteryPercent: Int?
    public let isCharging: Bool
    public let isPluggedIn: Bool
    public let timeRemainingMinutes: Int?
    public let cycleCount: Int?
    public let healthPercent: Int?
    public let condition: String?
    public let batteryTempCelsius: Double?
    public let adapterWatts: Double?
    public let systemPowerWatts: Double?
    public let batteryPowerWatts: Double? // positive = discharging, negative = charging

    public static let empty = PowerSnapshot(
        hasBattery: false,
        batteryPercent: nil,
        isCharging: false,
        isPluggedIn: true,
        timeRemainingMinutes: nil,
        cycleCount: nil,
        healthPercent: nil,
        condition: nil,
        batteryTempCelsius: nil,
        adapterWatts: nil,
        systemPowerWatts: nil,
        batteryPowerWatts: nil
    )

    public init(
        hasBattery: Bool,
        batteryPercent: Int?,
        isCharging: Bool,
        isPluggedIn: Bool,
        timeRemainingMinutes: Int?,
        cycleCount: Int?,
        healthPercent: Int?,
        condition: String?,
        batteryTempCelsius: Double?,
        adapterWatts: Double?,
        systemPowerWatts: Double?,
        batteryPowerWatts: Double?
    ) {
        self.hasBattery = hasBattery
        self.batteryPercent = batteryPercent
        self.isCharging = isCharging
        self.isPluggedIn = isPluggedIn
        self.timeRemainingMinutes = timeRemainingMinutes
        self.cycleCount = cycleCount
        self.healthPercent = healthPercent
        self.condition = condition
        self.batteryTempCelsius = batteryTempCelsius
        self.adapterWatts = adapterWatts
        self.systemPowerWatts = systemPowerWatts
        self.batteryPowerWatts = batteryPowerWatts
    }

    public var isServiceRecommended: Bool {
        guard let raw = condition?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !raw.isEmpty else {
            return false
        }
        return raw == "建议维修"
            || raw == "service"
            || raw == "service recommended"
            || raw == "poor"
            || raw == "replace now"
            || raw == "check battery"
    }

    public var batteryStateLabel: String {
        guard hasBattery else { return "外接电源" }
        if isCharging { return "充电中" }
        if isPluggedInDraining { return "耗电中" }
        if isPluggedIn {
            if let pct = batteryPercent, pct >= 99 { return "已充满" }
            return "电源供电"
        }
        return "使用电池"
    }

    /// True when a laptop is connected to AC power yet still draining the battery under heavy load
    /// (e.g. an under-wattage charger while running local LLMs or builds).
    public var isPluggedInDraining: Bool {
        guard hasBattery, isPluggedIn, !isCharging else { return false }
        if let bp = batteryPowerWatts, bp >= 3.0 {
            return true
        }
        if let sys = systemPowerWatts, let adapter = adapterWatts, adapter > 0, sys >= adapter + 3.0 {
            return true
        }
        return false
    }

    /// Net battery discharge rate in watts while plugged into an insufficient adapter.
    public var pluggedInDrainWatts: Double? {
        guard isPluggedInDraining else { return nil }
        if let bp = batteryPowerWatts, bp >= 3.0 {
            return bp
        }
        if let sys = systemPowerWatts, let adapter = adapterWatts, adapter > 0, sys > adapter {
            return sys - adapter
        }
        return nil
    }
}

public struct HardwareSnapshot: Sendable, Equatable {
    public let modelName: String
    public let chipName: String
    public let osVersion: String
    public let refreshRateHz: Int?
    public let uptimeSeconds: UInt64

    public init(
        modelName: String = "Mac",
        chipName: String = "Apple Silicon",
        osVersion: String = "macOS",
        refreshRateHz: Int? = nil,
        uptimeSeconds: UInt64 = 0
    ) {
        self.modelName = modelName
        self.chipName = chipName
        self.osVersion = osVersion
        self.refreshRateHz = refreshRateHz
        self.uptimeSeconds = uptimeSeconds
    }
}

public struct BluetoothDeviceSnapshot: Sendable, Equatable {
    public let name: String
    public let typeLabel: String
    public let batteryPercent: Int?
    public let batteryDetail: String?
    public let rssi: Int?

    public init(name: String, typeLabel: String, batteryPercent: Int?, batteryDetail: String?, rssi: Int?) {
        self.name = name
        self.typeLabel = typeLabel
        self.batteryPercent = batteryPercent
        self.batteryDetail = batteryDetail
        self.rssi = rssi
    }
}

public struct ProcessSnapshot: Sendable, Equatable {
    public let pid: Int32
    public let ppid: Int32
    public let state: String
    public let name: String
    public let command: String
    public let cpuPercent: Double
    public let memoryPercent: Double
    public let rssBytes: UInt64
    public let processCount: Int

    public init(
        pid: Int32,
        ppid: Int32 = 0,
        state: String = "S",
        name: String,
        command: String = "",
        cpuPercent: Double,
        memoryPercent: Double,
        rssBytes: UInt64,
        processCount: Int = 1
    ) {
        self.pid = pid
        self.ppid = ppid
        self.state = state
        self.name = name
        self.command = command.isEmpty ? name : command
        self.cpuPercent = cpuPercent
        self.memoryPercent = memoryPercent
        self.rssBytes = rssBytes
        self.processCount = max(1, processCount)
    }
}

public struct ProcessAlertSnapshot: Sendable, Equatable {
    public let pid: Int32
    public let name: String
    public let cpuPercent: Double
    public let threshold: Double
    public let sustainedSeconds: Int

    public init(pid: Int32, name: String, cpuPercent: Double, threshold: Double, sustainedSeconds: Int) {
        self.pid = pid
        self.name = name
        self.cpuPercent = cpuPercent
        self.threshold = threshold
        self.sustainedSeconds = sustainedSeconds
    }
}

public struct ZombieParentSnapshot: Sendable, Equatable {
    public let pid: Int32
    public let name: String
    public let count: Int

    public init(pid: Int32, name: String, count: Int) {
        self.pid = pid
        self.name = name
        self.count = count
    }
}

public struct HostUICapabilities: Sendable, Equatable {
    public let supportsBarsBlock: Bool
    public let supportsFormAction: Bool
    public let supportsChartStyles: Bool
    public let supportsChartRawScale: Bool
    public let supportsComposition: Bool
    public let supportsMirrorTrace: Bool
    public let supportsInstruments: Bool
    public let supportsThreeColumns: Bool
    public let supportsSortableColumns: Bool
    public let supportsActivityState: Bool

    public static let legacy = HostUICapabilities(
        supportsBarsBlock: false,
        supportsFormAction: false,
        supportsChartStyles: false,
        supportsChartRawScale: false,
        supportsComposition: false,
        supportsMirrorTrace: false,
        supportsActivityState: false
    )

    public static let v280 = HostUICapabilities(
        supportsBarsBlock: true,
        supportsFormAction: true,
        supportsChartStyles: true,
        supportsChartRawScale: true,
        supportsComposition: true,
        supportsMirrorTrace: true,
        supportsActivityState: true
    )

    public init(
        supportsBarsBlock: Bool = false,
        supportsFormAction: Bool = true,
        supportsChartStyles: Bool = false,
        supportsChartRawScale: Bool = false,
        supportsComposition: Bool = false,
        supportsMirrorTrace: Bool = false,
        supportsInstruments: Bool = false,
        supportsThreeColumns: Bool = false,
        supportsSortableColumns: Bool = false,
        supportsActivityState: Bool = false
    ) {
        self.supportsBarsBlock = supportsBarsBlock
        self.supportsFormAction = supportsFormAction
        self.supportsChartStyles = supportsChartStyles
        self.supportsChartRawScale = supportsChartRawScale
        self.supportsComposition = supportsComposition
        self.supportsMirrorTrace = supportsMirrorTrace
        self.supportsInstruments = supportsInstruments
        self.supportsThreeColumns = supportsThreeColumns
        self.supportsSortableColumns = supportsThreeColumns && supportsSortableColumns
        self.supportsActivityState = supportsActivityState
    }

    public static func from(hostCapabilities caps: Set<String>, hostVersion: String?) -> HostUICapabilities {
        let legacyBars = TelemetryAlgorithms.hostSupportsBarsBlock(hostVersion: hostVersion)
        let bars = caps.isEmpty ? legacyBars : caps.contains("ui.bars")
        let form = caps.isEmpty ? legacyBars : caps.contains("ui.form")
        return HostUICapabilities(
            supportsBarsBlock: bars,
            supportsFormAction: form,
            supportsChartStyles: caps.contains("ui.chartStyles"),
            supportsChartRawScale: caps.contains("ui.chartRawScale"),
            supportsComposition: caps.contains("ui.composition"),
            supportsMirrorTrace: caps.contains("ui.mirrorTrace"),
            supportsInstruments: caps.contains("ui.instrument"),
            supportsThreeColumns: caps.contains("ui.instrument.threeColumns"),
            supportsSortableColumns: caps.contains("ui.instrument.sortColumns"),
            supportsActivityState: caps.contains("ui.activityState")
        )
    }
}

public struct TelemetryHistorySnapshot: Sendable, Equatable {
    public let netRx: [Double]
    public let netTx: [Double]
    public let cpu: [Double]
    public let gpu: [Double]
    public let diskRead: [Double]
    public let diskWrite: [Double]
    public let powerWatts: [Double]
    // Raw physical-unit series (up to 180 samples) for Host v2.8.0 `ui.chartRawScale` & `ui.mirrorTrace`
    public let rawNetRxBytesPerSec: [Double]
    public let rawNetTxBytesPerSec: [Double]
    public let rawCPUPercent: [Double]
    public let rawGPUPercent: [Double]
    public let rawPowerWatts: [Double]
    public let sampleSpanSeconds: TimeInterval
    public let sampledAt: [TimeInterval]

    public static let empty = TelemetryHistorySnapshot(
        netRx: [],
        netTx: [],
        cpu: [],
        gpu: [],
        diskRead: [],
        diskWrite: [],
        powerWatts: []
    )

    public init(
        netRx: [Double],
        netTx: [Double],
        cpu: [Double],
        gpu: [Double],
        diskRead: [Double] = [],
        diskWrite: [Double] = [],
        powerWatts: [Double],
        rawNetRxBytesPerSec: [Double] = [],
        rawNetTxBytesPerSec: [Double] = [],
        rawCPUPercent: [Double] = [],
        rawGPUPercent: [Double] = [],
        rawPowerWatts: [Double] = [],
        sampledAt: [TimeInterval] = [],
        sampleSpanSeconds: TimeInterval = 0
    ) {
        self.netRx = netRx
        self.netTx = netTx
        self.cpu = cpu
        self.gpu = gpu
        self.diskRead = diskRead
        self.diskWrite = diskWrite
        self.powerWatts = powerWatts
        self.rawNetRxBytesPerSec = rawNetRxBytesPerSec
        self.rawNetTxBytesPerSec = rawNetTxBytesPerSec
        self.rawCPUPercent = rawCPUPercent
        self.rawGPUPercent = rawGPUPercent
        self.rawPowerWatts = rawPowerWatts
        self.sampledAt = sampledAt
        self.sampleSpanSeconds = max(0, sampleSpanSeconds)
    }
}

public struct LocalAIModelSnapshot: Sendable, Equatable {
    public let name: String
    public let sizeBytes: UInt64
    public let vramBytes: UInt64

    public init(name: String, sizeBytes: UInt64, vramBytes: UInt64) {
        self.name = name
        self.sizeBytes = sizeBytes
        self.vramBytes = vramBytes
    }
}

public struct LocalAIRuntimeSnapshot: Sendable, Equatable {
    public let id: String
    public let name: String
    public let symbol: String
    public let port: Int?
    public let rssBytes: UInt64
    public let cpuPercent: Double
    public let processCount: Int
    public let loadedModels: [LocalAIModelSnapshot]
    public let idleSeconds: TimeInterval
    public let supportsModelUnload: Bool

    public init(
        id: String,
        name: String,
        symbol: String,
        port: Int? = nil,
        rssBytes: UInt64,
        cpuPercent: Double = 0,
        processCount: Int = 1,
        loadedModels: [LocalAIModelSnapshot] = [],
        idleSeconds: TimeInterval = 0,
        supportsModelUnload: Bool = false
    ) {
        self.id = id
        self.name = name
        self.symbol = symbol
        self.port = port
        self.rssBytes = rssBytes
        self.cpuPercent = cpuPercent
        self.processCount = max(1, processCount)
        self.loadedModels = loadedModels
        self.idleSeconds = max(0, idleSeconds)
        self.supportsModelUnload = supportsModelUnload
    }

    /// Total resident footprint accounting for VRAM reported by Ollama `/api/ps` when higher than host daemon RSS.
    public var effectiveMemoryBytes: UInt64 {
        let modelVRAM = loadedModels.reduce(UInt64(0)) { $0 &+ ($1.vramBytes > 0 ? $1.vramBytes : $1.sizeBytes) }
        return max(rssBytes, modelVRAM)
    }
}

public struct MCPServerInstanceSnapshot: Sendable, Equatable {
    public let pid: Int32
    public let serverName: String
    public let hostAppName: String?
    public let rssBytes: UInt64
    public let cpuPercent: Double
    public let processCount: Int
    public let isOrphan: Bool
    public let orphanDurationSeconds: TimeInterval

    public init(
        pid: Int32,
        serverName: String,
        hostAppName: String?,
        rssBytes: UInt64,
        cpuPercent: Double = 0,
        processCount: Int = 1,
        isOrphan: Bool,
        orphanDurationSeconds: TimeInterval = 0
    ) {
        self.pid = pid
        self.serverName = serverName
        self.hostAppName = hostAppName
        self.rssBytes = rssBytes
        self.cpuPercent = cpuPercent
        self.processCount = max(1, processCount)
        self.isOrphan = isOrphan
        self.orphanDurationSeconds = max(0, orphanDurationSeconds)
    }
}

public struct MCPTopologySnapshot: Sendable, Equatable {
    public let servers: [MCPServerInstanceSnapshot]

    public static let empty = MCPTopologySnapshot(servers: [])

    public init(servers: [MCPServerInstanceSnapshot]) {
        self.servers = servers
    }

    public var activeCount: Int {
        servers.filter { !$0.isOrphan }.count
    }

    public var orphanCount: Int {
        servers.filter(\.isOrphan).count
    }

    public var totalRSSBytes: UInt64 {
        servers.reduce(0) { $0 &+ $1.rssBytes }
    }

    public var orphanRSSBytes: UInt64 {
        servers.filter(\.isOrphan).reduce(0) { $0 &+ $1.rssBytes }
    }

    public var orphanPIDs: [Int32] {
        servers.filter(\.isOrphan).map(\.pid)
    }
}

public struct DeadLocalGatewayFinding: Sendable, Equatable {
    public let agentName: String
    public let gatewayName: String
    public let port: Int

    public init(agentName: String, gatewayName: String, port: Int) {
        self.agentName = agentName
        self.gatewayName = gatewayName
        self.port = port
    }
}

public struct CorruptedConfigFinding: Sendable, Equatable {
    public let agentName: String
    public let relativePath: String

    public init(agentName: String, relativePath: String) {
        self.agentName = agentName
        self.relativePath = relativePath
    }
}

public struct BrokenMCPCommandFinding: Sendable, Equatable {
    public let agentName: String
    public let serverName: String
    public let missingCommand: String

    public init(agentName: String, serverName: String, missingCommand: String) {
        self.agentName = agentName
        self.serverName = serverName
        self.missingCommand = missingCommand
    }
}

public struct ShadowedCLIFinding: Sendable, Equatable {
    public let binary: String
    public let primaryPath: String
    public let shadowedPath: String

    public init(binary: String, primaryPath: String, shadowedPath: String) {
        self.binary = binary
        self.primaryPath = primaryPath
        self.shadowedPath = shadowedPath
    }
}

public struct LocalDoctorSnapshot: Sendable, Equatable {
    public let systemProxyPortDead: Bool
    public let systemProxyPort: Int?
    public let deadLocalGateways: [DeadLocalGatewayFinding]
    public let corruptedConfigFiles: [CorruptedConfigFinding]
    public let brokenMCPCommands: [BrokenMCPCommandFinding]
    public let noProxyLoopbackHijack: Bool
    public let shadowedCLIs: [ShadowedCLIFinding]
    public let configuredAgentCount: Int
    public let configuredMCPCount: Int

    public static let healthy = LocalDoctorSnapshot()

    public init(
        systemProxyPortDead: Bool = false,
        systemProxyPort: Int? = nil,
        deadLocalGateways: [DeadLocalGatewayFinding] = [],
        corruptedConfigFiles: [CorruptedConfigFinding] = [],
        brokenMCPCommands: [BrokenMCPCommandFinding] = [],
        noProxyLoopbackHijack: Bool = false,
        shadowedCLIs: [ShadowedCLIFinding] = [],
        configuredAgentCount: Int = 0,
        configuredMCPCount: Int = 0
    ) {
        self.systemProxyPortDead = systemProxyPortDead
        self.systemProxyPort = systemProxyPort
        self.deadLocalGateways = deadLocalGateways
        self.corruptedConfigFiles = corruptedConfigFiles
        self.brokenMCPCommands = brokenMCPCommands
        self.noProxyLoopbackHijack = noProxyLoopbackHijack
        self.shadowedCLIs = shadowedCLIs
        self.configuredAgentCount = configuredAgentCount
        self.configuredMCPCount = configuredMCPCount
    }

    public var hasAnomalies: Bool {
        systemProxyPortDead
            || !deadLocalGateways.isEmpty
            || !corruptedConfigFiles.isEmpty
            || !brokenMCPCommands.isEmpty
            || noProxyLoopbackHijack
            || !shadowedCLIs.isEmpty
    }
}

public struct AIProcessFootprint: Sendable, Equatable {
    public let appCount: Int
    public let totalRSSBytes: UInt64
    public let totalCPUPercent: Double

    public static let empty = AIProcessFootprint(appCount: 0, totalRSSBytes: 0, totalCPUPercent: 0)

    public init(appCount: Int, totalRSSBytes: UInt64, totalCPUPercent: Double) {
        self.appCount = appCount
        self.totalRSSBytes = totalRSSBytes
        self.totalCPUPercent = totalCPUPercent
    }
}

public struct MacSystemSnapshot: Sendable, Equatable {
    public let timestamp: Date
    public let hasLiveDelta: Bool
    public let hardware: HardwareSnapshot
    public let cpu: CPUSnapshot
    public let memory: MemorySnapshot
    public let gpu: GPUSnapshot
    public let network: NetworkSnapshot
    public let diskIO: DiskIOSnapshot
    public let disks: [DiskSnapshot]
    public let power: PowerSnapshot
    public let sensors: SensorThermalSnapshot
    public let bluetoothDevices: [BluetoothDeviceSnapshot]
    public let topProcesses: [ProcessSnapshot]
    public let processCollectedAt: Date?
    public let processAlerts: [ProcessAlertSnapshot]
    public let zombieCount: Int
    public let zombieParents: [ZombieParentSnapshot]
    public let history: TelemetryHistorySnapshot
    public let localAIRuntimes: [LocalAIRuntimeSnapshot]
    public let aiProcessFootprint: AIProcessFootprint
    public let mcpTopology: MCPTopologySnapshot
    public let doctor: LocalDoctorSnapshot

    public init(
        timestamp: Date,
        hasLiveDelta: Bool = true,
        hardware: HardwareSnapshot = HardwareSnapshot(),
        cpu: CPUSnapshot,
        memory: MemorySnapshot,
        gpu: GPUSnapshot,
        network: NetworkSnapshot,
        diskIO: DiskIOSnapshot = .zero,
        disks: [DiskSnapshot],
        power: PowerSnapshot = .empty,
        sensors: SensorThermalSnapshot = .empty,
        bluetoothDevices: [BluetoothDeviceSnapshot],
        topProcesses: [ProcessSnapshot],
        processCollectedAt: Date? = nil,
        processAlerts: [ProcessAlertSnapshot] = [],
        zombieCount: Int = 0,
        zombieParents: [ZombieParentSnapshot] = [],
        history: TelemetryHistorySnapshot = .empty,
        localAIRuntimes: [LocalAIRuntimeSnapshot] = [],
        aiProcessFootprint: AIProcessFootprint = .empty,
        mcpTopology: MCPTopologySnapshot = .empty,
        doctor: LocalDoctorSnapshot = .healthy
    ) {
        self.timestamp = timestamp
        self.hasLiveDelta = hasLiveDelta
        self.hardware = hardware
        self.cpu = cpu
        self.memory = memory
        self.gpu = gpu
        self.network = network
        self.diskIO = diskIO
        self.disks = disks
        self.power = power
        self.sensors = sensors
        self.bluetoothDevices = bluetoothDevices
        self.topProcesses = topProcesses
        self.processCollectedAt = processCollectedAt
        self.processAlerts = processAlerts
        self.zombieCount = zombieCount
        self.zombieParents = zombieParents
        self.history = history
        self.localAIRuntimes = localAIRuntimes
        self.aiProcessFootprint = aiProcessFootprint
        self.mcpTopology = mcpTopology
        self.doctor = doctor
    }
}
