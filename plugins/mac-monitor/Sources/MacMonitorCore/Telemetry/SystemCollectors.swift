import CoreFoundation
import CoreGraphics
import Darwin
import Foundation
import IOKit
import IOKit.ps
import SystemConfiguration

// MARK: - Native Tiered Zero-Root Collector (Pure Read-Only)

public enum TelemetryCollectionMode: Sendable {
    /// Zero-subprocess fast tick (CPU, Memory/Swap, GPU, 64-bit Network/Proxy, Disk I/O, Power/SMC, Disk capacity).
    case fast
    /// Fast metrics + bounded `ps` process table, runaway watcher, and zombie summary.
    case withProcesses
}

public struct TelemetryCollectionContext: Sendable, Equatable {
    public let isUIActive: Bool
    public let menuBarMetric: String

    public static let activeDefault = TelemetryCollectionContext(isUIActive: true, menuBarMetric: "network")

    public init(isUIActive: Bool = true, menuBarMetric: String = "network") {
        self.isUIActive = isUIActive
        self.menuBarMetric = menuBarMetric
    }
}

/// Built outside the collector lock exactly once per process snapshot.
struct ProcessSummary: Sendable {
    private let byMemory: [ProcessSnapshot]
    private let cpuLeaders: [ProcessSnapshot]
    let footprint: AIProcessFootprint
    let runtimes: [LocalAIRuntimeSnapshot]
    let hasOllamaRunning: Bool
    let ollamaCPU: Double
    let endpoints: [(id: String, port: Int)]

    init(_ allProcs: [ProcessSnapshot]) {
        byMemory = TelemetryAlgorithms.aggregateProcessesByApp(allProcs, sortBy: "memory", limit: allProcs.count)
        cpuLeaders = TelemetryAlgorithms.rankApplications(byMemory, sortBy: "cpu", limit: 8)
        footprint = TelemetryAlgorithms.footprintOfApplications(byMemory)
        runtimes = TelemetryAlgorithms.detectLocalAIRuntimes(from: allProcs)
        let ollamaProcs = allProcs.filter { proc in
            let lowerName = proc.name.lowercased()
            let lowerCmd = proc.command.lowercased()
            return lowerName == "ollama" || lowerCmd.contains("/ollama.app/") || lowerCmd.hasSuffix("/ollama")
        }
        hasOllamaRunning = !ollamaProcs.isEmpty
        ollamaCPU = ollamaProcs.reduce(0.0) { $0 + $1.cpuPercent }
        var activeOpenAIEndpoints: [(id: String, port: Int)] = []
        for proc in allProcs {
            let ln = proc.name.lowercased()
            let lc = proc.command.lowercased()
            if (ln == "lm studio" || ln == "lms" || lc.contains("lm studio.app")), !activeOpenAIEndpoints.contains(where: { $0.id == "lm-studio" }) {
                activeOpenAIEndpoints.append(("lm-studio", 1234))
            } else if (ln == "llama-server" || ln == "llama-cli"), !activeOpenAIEndpoints.contains(where: { $0.id == "llama-cpp" }) {
                activeOpenAIEndpoints.append(("llama-cpp", 8080))
            } else if (ln.contains("mlx_lm") || ln.contains("mlx-lm") || lc.contains("mlx_lm")), !activeOpenAIEndpoints.contains(where: { $0.id == "mlx-server" }) {
                activeOpenAIEndpoints.append(("mlx-server", 8080))
            } else if (ln == "jan" || lc.contains("/jan.app/")), !activeOpenAIEndpoints.contains(where: { $0.id == "jan" }) {
                activeOpenAIEndpoints.append(("jan", 1337))
            }
        }
        endpoints = activeOpenAIEndpoints
    }

    func top(sortBy: String, limit: Int = 8) -> [ProcessSnapshot] {
        if sortBy == "memory" { return Array(byMemory.prefix(max(0, limit))) }
        if limit <= 8 { return Array(cpuLeaders.prefix(max(0, limit))) }
        return TelemetryAlgorithms.rankApplications(byMemory, sortBy: sortBy, limit: limit)
    }
}

public final class MacTelemetryCollector: @unchecked Sendable {
    private let lock = NSLock()
    private let scStore: SCDynamicStore?
    private let smcClient = AppleSMCClient()
    private let interfaceDisplayNames: [String: String]

    // CPU ticks per core for Apple Silicon parked-core aware delta
    private var prevCoreTicks: [CPUCoreTicks] = []
    private var prevCPUTimestamp: Date?
    private var cachedCPUUsagePercent: Double = 0
    private var cachedPerCoreUsage: [Double] = []
    private var hasMeasuredLiveDelta = false
    private let ticksPerSecond: Double

    // Static CPU core topology (supports 2-tier P+E, M5 S+P, and 3-tier M6 S+P+E)
    private let logicalCores: Int
    private let coreTiers: [CPUCoreTier]

    // 64-bit network counters per interface
    private var prevNetCounters: [String: (rx: UInt64, tx: UInt64)] = [:]
    private var prevNetTimestamp: Date?
    private var cachedNetwork: NetworkSnapshot = NetworkSnapshot(
        interfaceName: "en0",
        ipAddress: nil,
        rxBytesPerSec: 0,
        txBytesPerSec: 0
    )

    // 64-bit disk I/O counters across IOBlockStorageDriver
    private var prevDiskReadBytes: UInt64 = 0
    private var prevDiskWriteBytes: UInt64 = 0
    private var prevDiskIOTimestamp: Date?
    private var cachedDiskIO: DiskIOSnapshot = .zero

    // 180-sample chronological ring buffers (~9 min at 3s active cadence) for legacy 60-pt + v2.8.0 raw-scale charts
    private var netRxHistory = TelemetryRingBuffer(capacity: 180)
    private var netTxHistory = TelemetryRingBuffer(capacity: 180)
    private var cpuHistory = TelemetryRingBuffer(capacity: 180)
    private var gpuHistory = TelemetryRingBuffer(capacity: 180)
    private var diskReadHistory = TelemetryRingBuffer(capacity: 180)
    private var diskWriteHistory = TelemetryRingBuffer(capacity: 180)
    private var powerWattsHistory = TelemetryRingBuffer(capacity: 180)
    private var historyTimestamps = TelemetryRingBuffer(capacity: 180)
    private var lastHistoryRecordedAt: Date = .distantPast

    // Cached process enrichment & sustained runaway process watcher (with async stale-while-revalidate guard)
    private let processWatcher = ProcessWatcher(cpuThreshold: 100.0, windowSeconds: 30.0)
    private var processSummary = ProcessSummary([])
    private var cachedProcessCollectedAt: Date?
    private var cachedProcessAlerts: [ProcessAlertSnapshot] = []
    private var cachedZombieCount: Int = 0
    private var cachedZombieParents: [ZombieParentSnapshot] = []
    private var isFetchingProcesses = false

    // Idle tiered caches: avoid repeating volume enumeration, IOPS BT scans, and SMC traps while UI is closed
    private var cachedDisks: [DiskSnapshot] = []
    private var lastDisksCollectAt: Date = .distantPast
    private var cachedBluetooth: [BluetoothDeviceSnapshot] = []
    private var lastBluetoothCollectAt: Date = .distantPast
    private var cachedSMCReading: (sensors: SensorThermalSnapshot, desktopWatts: Double?) = (.empty, nil)
    private var lastSMCCollectAt: Date = .distantPast
    private var hasKnownBattery: Bool = false

    // Slow async cache: Hardware model & display refresh rate (10 min TTL)
    private var cachedModelName: String
    private var cachedChipName: String
    private var cachedMaxRefreshRateHz: Int?
    private let osVersionString: String
    private var lastHardwareFetch: Date = .distantPast
    private var isFetchingHardware = false

    // Slow async cache: Disk SMART metadata (120s TTL)
    private struct DiskMetaCacheItem: Sendable {
        let isExternal: Bool?
        let smartStatus: DiskSmartStatus
    }
    private var cachedDiskMeta: [String: DiskMetaCacheItem] = [:]
    private var lastDiskMetaFetch: Date = .distantPast
    private var isFetchingDiskMeta = false

    // Slow async cache: Battery Condition / Maximum Capacity from SPPowerDataType (60s TTL, laptop only)
    private var cachedBatteryCondition: String?
    private var cachedBatteryMaxCapPercent: Int?
    private var cachedBatteryCycles: Int?
    private var lastPowerInfoFetch: Date = .distantPast
    private var isFetchingPowerInfo = false

    // Slow async cache: Bluetooth accessories from `pmset -g accps` (15s TTL) & `SPBluetoothDataType` (60s TTL)
    private struct SPBluetoothItem: Sendable {
        let name: String
        let typeLabel: String
        let batteryPercent: Int?
        let batteryDetail: String?
        let rssi: Int?
        let isHIDBLE: Bool
    }
    private var cachedPmsetBatteries: [String: Int] = [:]
    private var cachedPmsetUnnamedBatteries: [Int] = []
    private var lastPmsetFetch: Date = .distantPast
    private var isFetchingPmset = false

    private var cachedSPBluetooth: [SPBluetoothItem] = []
    private var lastSPBluetoothFetch: Date = .distantPast
    private var isFetchingSPBluetooth = false

    // Slow async cache: Local Ollama loaded models via loopback `127.0.0.1:11434/api/ps` (15s TTL, only when `ollama` is running)
    private var cachedOllamaModels: [LocalAIModelSnapshot] = []
    private var lastOllamaFetch: Date = .distantPast
    private var isFetchingOllama = false
    private var lastOllamaActiveAt: Date = .now

    // Slow async cache: OpenAI-compatible local inference endpoints (`:1234` LM Studio, `:8080` llama.cpp/MLX, `:1337` Jan)
    private var cachedExtraRuntimeModels: [String: [LocalAIModelSnapshot]] = [:]
    private var lastExtraModelsFetch: Date = .distantPast
    private var isFetchingExtraModels = false

    // MCP process topology & orphan age tracker
    private var cachedMCPTopology: MCPTopologySnapshot = .empty
    private var orphanMCPFirstSeenByPID: [Int32: Date] = [:]

    // Slow async cache: Local AI Environment Doctor (20s TTL, zero external network, zero API key reads)
    private var cachedDoctor: LocalDoctorSnapshot = .healthy
    private var lastDoctorFetch: Date = .distantPast
    private var isFetchingDoctor = false

    public init() {
        scStore = SCDynamicStoreCreate(nil, "com.aibro.plugin.mac-monitor" as CFString, nil, nil)
        interfaceDisplayNames = Self.readNetworkInterfaceDisplayNames()
        let clk = sysconf(_SC_CLK_TCK)
        ticksPerSecond = clk > 0 ? Double(clk) : 100.0
        logicalCores = max(1, ProcessInfo.processInfo.processorCount)
        coreTiers = Self.readCoreTiers()

        let osVer = ProcessInfo.processInfo.operatingSystemVersion
        if osVer.patchVersion > 0 {
            osVersionString = "macOS \(osVer.majorVersion).\(osVer.minorVersion).\(osVer.patchVersion)"
        } else {
            osVersionString = "macOS \(osVer.majorVersion).\(osVer.minorVersion)"
        }
        cachedModelName = Self.sysctlString("hw.model") ?? "Mac"
        cachedChipName = Self.sysctlString("machdep.cpu.brand_string") ?? "Apple Silicon"

        // Prime initial fast deltas (zero subprocesses)
        _ = collectCPU(now: .now)
        _ = collectNetwork(now: .now)
        _ = collectDiskIO(now: .now)

        // Kick off slow async caches without blocking startup
        triggerHardwareRefreshIfNeeded(force: true)
        triggerPmsetRefreshIfNeeded(force: true)
        triggerSPBluetoothRefreshIfNeeded(force: true)
        triggerDiskMetaRefreshIfNeeded(mounts: ["/"], force: true)
    }

    public func processSnapshotAge(now: Date = .now) -> TimeInterval {
        lock.withLock {
            guard let collected = cachedProcessCollectedAt else { return .infinity }
            return max(0, now.timeIntervalSince(collected))
        }
    }

    public var hasLiveDeltaSample: Bool {
        lock.withLock { hasMeasuredLiveDelta }
    }

    /// Forces background refresh of slow-tier metadata caches (Bluetooth, SMART, power health) on explicit `forceRefresh`.
    public func triggerSlowCacheRefresh() {
        let disks = collectDisksFast()
        lock.withLock {
            cachedDisks = disks
            lastDisksCollectAt = .now
            lastBluetoothCollectAt = .distantPast
            lastSMCCollectAt = .distantPast
            lastDoctorFetch = .distantPast
            lastOllamaFetch = .distantPast
            lastExtraModelsFetch = .distantPast
        }
        triggerPmsetRefreshIfNeeded(force: true)
        triggerSPBluetoothRefreshIfNeeded(force: true)
        triggerDiskMetaRefreshIfNeeded(mounts: disks.map(\.mountPath), force: true)
        triggerPowerInfoRefreshIfNeeded(force: true)
    }

    public func currentOrphanMCPFirstSeenSnapshot() -> [Int32: Date] {
        lock.withLock { orphanMCPFirstSeenByPID }
    }

    public func isDisplayAsleep() -> Bool {
        CGDisplayIsAsleep(CGMainDisplayID()) != 0
    }

    /// Runs `/bin/ps` off the JSON-RPC response thread (stale-while-revalidate) so `popover.render` and
    /// `page.render` return in < 8ms without blocking on `fork/exec`.
    public func triggerProcessRefreshAsync(
        minAgeSeconds: TimeInterval = 5.0,
        onCompleted: @escaping @Sendable () -> Void
    ) {
        let shouldStart: Bool = lock.withLock {
            if isFetchingProcesses { return false }
            if let collected = cachedProcessCollectedAt,
               Date.now.timeIntervalSince(collected) < max(0, minAgeSeconds) {
                return false
            }
            isFetchingProcesses = true
            return true
        }
        guard shouldStart else { return }

        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self else { return }
            self.refreshProcessTable(now: .now)
            self.lock.withLock { self.isFetchingProcesses = false }
            onCompleted()
        }
    }

    public func collect(mode: TelemetryCollectionMode, processSort: String) -> MacSystemSnapshot {
        collect(mode: mode, processSort: processSort, context: .activeDefault)
    }

    public func collect(
        mode: TelemetryCollectionMode,
        processSort: String,
        context: TelemetryCollectionContext
    ) -> MacSystemSnapshot {
        let now = Date.now

        // 1. Sample CPU FIRST before any subprocess work to avoid self-load inflation (Mole #1237).
        let cpu = collectCPU(now: now)
        let memory = collectMemory()
        let gpu = collectGPU()
        let network = collectNetwork(now: now)
        let diskIO = context.isUIActive ? collectDiskIO(now: now) : lock.withLock { cachedDiskIO }

        let (prevDisks, prevDiskAt, prevBT, prevBTAt, prevSMC, prevSMCAt, knownBattery) = lock.withLock {
            (cachedDisks, lastDisksCollectAt, cachedBluetooth, lastBluetoothCollectAt, cachedSMCReading, lastSMCCollectAt, hasKnownBattery)
        }

        let diskTTL: TimeInterval = (context.isUIActive || context.menuBarMetric == "disk") ? 2.0 : 60.0
        let needFreshDisks = prevDisks.isEmpty || now.timeIntervalSince(prevDiskAt) >= diskTTL
        let disks: [DiskSnapshot]
        if needFreshDisks {
            let fresh = collectDisksFast()
            lock.withLock {
                cachedDisks = fresh
                lastDisksCollectAt = now
            }
            disks = fresh
        } else {
            disks = prevDisks
        }

        let smcTTL: TimeInterval = (context.isUIActive || context.menuBarMetric == "power" || knownBattery) ? 1.5 : 30.0
        let needFreshSMC = now.timeIntervalSince(prevSMCAt) >= smcTTL
        let smcReading: (sensors: SensorThermalSnapshot, desktopWatts: Double?)
        if needFreshSMC {
            let fresh = smcClient.readTelemetry()
            lock.withLock {
                cachedSMCReading = fresh
                lastSMCCollectAt = now
            }
            smcReading = fresh
        } else {
            smcReading = prevSMC
        }

        let power = collectPower(smcDesktopWatts: smcReading.desktopWatts)
        if power.hasBattery != knownBattery {
            lock.withLock { hasKnownBattery = power.hasBattery }
        }
        let hardware = collectHardware(now: now)

        // 2. Schedule non-blocking background slow-tier refreshes as TTLs expire.
        triggerHardwareRefreshIfNeeded(force: false)
        if context.isUIActive || context.menuBarMetric == "bluetooth" {
            triggerPmsetRefreshIfNeeded(force: false)
            triggerSPBluetoothRefreshIfNeeded(force: false)
        }
        if needFreshDisks {
            triggerDiskMetaRefreshIfNeeded(mounts: disks.map(\.mountPath), force: false)
        }
        if power.hasBattery {
            triggerPowerInfoRefreshIfNeeded(force: false)
        }

        let btTTL: TimeInterval = (context.isUIActive || context.menuBarMetric == "bluetooth") ? 2.5 : 30.0
        let needFreshBT = prevBTAt == .distantPast || now.timeIntervalSince(prevBTAt) >= btTTL
        let bluetooth: [BluetoothDeviceSnapshot]
        if needFreshBT {
            let fresh = collectBluetoothDevices()
            lock.withLock {
                cachedBluetooth = fresh
                lastBluetoothCollectAt = now
            }
            bluetooth = fresh
        } else {
            bluetooth = prevBT
        }

        // 3. Process tier: refresh only when requested (`withProcesses`), else serve cached process enrichment.
        if mode == .withProcesses {
            refreshProcessTable(now: now)
        }

        let history = recordAndBuildHistory(
            now: now,
            cpuPercent: cpu.usagePercent,
            gpuPercent: gpu.deviceUtilization,
            netRxBytesPerSec: network.rxBytesPerSec,
            netTxBytesPerSec: network.txBytesPerSec,
            diskReadBytesPerSec: diskIO.readBytesPerSec,
            diskWriteBytesPerSec: diskIO.writeBytesPerSec,
            systemPowerWatts: power.systemPowerWatts
        )

        let (summary, topProcs, procTime, alerts, zombieCount, zombieParents, ollamaModels, extraModels, mcpTopology, cachedDoc, ollamaLastActive) = lock.withLock {
            (
                processSummary,
                processSummary.top(sortBy: processSort),
                cachedProcessCollectedAt,
                cachedProcessAlerts,
                cachedZombieCount,
                cachedZombieParents,
                cachedOllamaModels,
                cachedExtraRuntimeModels,
                cachedMCPTopology,
                cachedDoctor,
                lastOllamaActiveAt
            )
        }

        let hasOllamaRunning = summary.hasOllamaRunning
        let ollamaCPU = summary.ollamaCPU
        var effectiveOllamaIdleSeconds: TimeInterval = 0
        if hasOllamaRunning {
            if ollamaCPU >= 3.0 || ollamaModels.isEmpty {
                lock.withLock { lastOllamaActiveAt = now }
                effectiveOllamaIdleSeconds = 0
            } else {
                effectiveOllamaIdleSeconds = max(0, now.timeIntervalSince(ollamaLastActive))
            }
            triggerOllamaPSRefreshIfNeeded(force: false)
        } else if !ollamaModels.isEmpty {
            lock.withLock { cachedOllamaModels = [] }
        }
        let effectiveOllamaModels = hasOllamaRunning ? ollamaModels : []

        // Probe OpenAI-compatible loaded models when LM Studio / llama.cpp / MLX / Jan are running
        let activeOpenAIEndpoints = summary.endpoints
        if !activeOpenAIEndpoints.isEmpty {
            triggerExtraRuntimeModelsRefreshIfNeeded(endpoints: activeOpenAIEndpoints, force: false)
        } else if !extraModels.isEmpty {
            lock.withLock { cachedExtraRuntimeModels = [:] }
        }

        let localAIRuntimes = TelemetryAlgorithms.runtimeDetails(
            summary.runtimes,
            ollamaModels: effectiveOllamaModels,
            extraModelsByRuntimeID: extraModels,
            ollamaIdleSeconds: effectiveOllamaIdleSeconds
        )
        let aiProcessFootprint = summary.footprint

        // Instant (<0.2ms) live loopback check for active system proxy port + background 20s config/MCP Doctor refresh
        var effectiveDoctor = cachedDoc
        if context.isUIActive {
            if network.proxy.enabled && !network.proxy.isTunnel,
               let proxyPort = LocalDoctorProbe.extractLoopbackPort(fromHostPort: network.proxy.host) {
                let proxyDead = !LocalDoctorProbe.isLoopbackPortListening(proxyPort, timeoutMs: 25)
                if proxyDead != effectiveDoctor.systemProxyPortDead || effectiveDoctor.systemProxyPort != proxyPort {
                    effectiveDoctor = LocalDoctorSnapshot(
                        systemProxyPortDead: proxyDead,
                        systemProxyPort: proxyPort,
                        deadLocalGateways: effectiveDoctor.deadLocalGateways,
                        corruptedConfigFiles: effectiveDoctor.corruptedConfigFiles,
                        brokenMCPCommands: effectiveDoctor.brokenMCPCommands,
                        noProxyLoopbackHijack: effectiveDoctor.noProxyLoopbackHijack,
                        shadowedCLIs: effectiveDoctor.shadowedCLIs,
                        configuredAgentCount: effectiveDoctor.configuredAgentCount,
                        configuredMCPCount: effectiveDoctor.configuredMCPCount
                    )
                }
            } else if effectiveDoctor.systemProxyPortDead {
                effectiveDoctor = LocalDoctorSnapshot(
                    systemProxyPortDead: false,
                    systemProxyPort: nil,
                    deadLocalGateways: effectiveDoctor.deadLocalGateways,
                    corruptedConfigFiles: effectiveDoctor.corruptedConfigFiles,
                    brokenMCPCommands: effectiveDoctor.brokenMCPCommands,
                    noProxyLoopbackHijack: effectiveDoctor.noProxyLoopbackHijack,
                    shadowedCLIs: effectiveDoctor.shadowedCLIs,
                    configuredAgentCount: effectiveDoctor.configuredAgentCount,
                    configuredMCPCount: effectiveDoctor.configuredMCPCount
                )
            }
            triggerDoctorRefreshIfNeeded(proxy: network.proxy, hasActiveLocalAI: !localAIRuntimes.isEmpty, force: false)
        }

        let measuredLiveDelta = lock.withLock { hasMeasuredLiveDelta }
        return MacSystemSnapshot(
            timestamp: now,
            hasLiveDelta: measuredLiveDelta,
            hardware: hardware,
            cpu: cpu,
            memory: memory,
            gpu: gpu,
            network: network,
            diskIO: diskIO,
            disks: disks,
            power: power,
            sensors: smcReading.sensors,
            bluetoothDevices: bluetooth,
            topProcesses: topProcs,
            processCollectedAt: procTime,
            processAlerts: alerts,
            zombieCount: zombieCount,
            zombieParents: zombieParents,
            history: history,
            localAIRuntimes: localAIRuntimes,
            aiProcessFootprint: aiProcessFootprint,
            mcpTopology: mcpTopology,
            doctor: effectiveDoctor
        )
    }

    private func recordAndBuildHistory(
        now: Date,
        cpuPercent: Double,
        gpuPercent: Double?,
        netRxBytesPerSec: Double,
        netTxBytesPerSec: Double,
        diskReadBytesPerSec: Double,
        diskWriteBytesPerSec: Double,
        systemPowerWatts: Double?
    ) -> TelemetryHistorySnapshot {
        lock.withLock {
            if hasMeasuredLiveDelta && now.timeIntervalSince(lastHistoryRecordedAt) >= 0.6 {
                netRxHistory.append(netRxBytesPerSec)
                netTxHistory.append(netTxBytesPerSec)
                cpuHistory.append(cpuPercent)
                gpuHistory.append(gpuPercent ?? 0)
                diskReadHistory.append(diskReadBytesPerSec)
                diskWriteHistory.append(diskWriteBytesPerSec)
                if let watts = systemPowerWatts, watts.isFinite, watts >= 0 {
                    powerWattsHistory.append(watts)
                }
                historyTimestamps.append(now.timeIntervalSince1970)
                lastHistoryRecordedAt = now
            }

            let rawNetRx = netRxHistory.values()
            let rawNetTx = netTxHistory.values()
            let rawCPU = cpuHistory.values()
            let rawGPU = gpuHistory.values()
            let rawDiskR = diskReadHistory.values()
            let rawDiskW = diskWriteHistory.values()
            let rawWatts = powerWattsHistory.values()
            let tsValues = historyTimestamps.values()
            let spanSeconds: TimeInterval = (tsValues.count >= 2)
                ? max(0, (tsValues.last ?? 0) - (tsValues.first ?? 0))
                : 0

            // Legacy 60-point normalized series (kept for Host < 2.8.0 compatibility)
            let netPair = TelemetryAlgorithms.normalizeLogRatePair(
                primary: Array(rawNetRx.suffix(60)),
                secondary: Array(rawNetTx.suffix(60)),
                floor: 65_536.0 // 64 KB/s log floor: calm idle baseline without stretching 3 KB/s noise to 1.0
            )
            let diskPair = TelemetryAlgorithms.normalizeRatePair(
                primary: Array(rawDiskR.suffix(60)),
                secondary: Array(rawDiskW.suffix(60)),
                floor: 1_048_576.0 // 1 MB/s floor keeps idle metadata flushes calm near baseline
            )
            return TelemetryHistorySnapshot(
                netRx: netPair.primary,
                netTx: netPair.secondary,
                cpu: TelemetryAlgorithms.normalizePercentSeries(Array(rawCPU.suffix(60))),
                gpu: TelemetryAlgorithms.normalizePercentSeries(Array(rawGPU.suffix(60))),
                diskRead: diskPair.primary,
                diskWrite: diskPair.secondary,
                powerWatts: TelemetryAlgorithms.normalizePeakSeries(Array(rawWatts.suffix(60)), floor: 25.0),
                rawNetRxBytesPerSec: rawNetRx,
                rawNetTxBytesPerSec: rawNetTx,
                rawCPUPercent: rawCPU,
                rawGPUPercent: rawGPU,
                rawPowerWatts: rawWatts,
                sampleSpanSeconds: spanSeconds
            )
        }
    }

    /// Re-sorts cached processes immediately (e.g. when toggling CPU/memory sort) without unnecessary I/O.
    public func sortCachedProcesses(sortBy: String, limit: Int = 8) -> [ProcessSnapshot] {
        lock.withLock {
            processSummary.top(sortBy: sortBy, limit: limit)
        }
    }

    // MARK: 1. CPU (Mach host_processor_info — Apple Silicon Parked-Core Aware, 0 subprocesses)

    private func collectCPU(now: Date) -> CPUSnapshot {
        var cpuCount: natural_t = 0
        var cpuInfo: processor_info_array_t?
        var numCpuInfo: mach_msg_type_number_t = 0
        var usagePercent: Double = 0
        var perCore: [Double] = []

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
            let stride = Int(CPU_STATE_MAX)
            var currentCores: [CPUCoreTicks] = []
            currentCores.reserveCapacity(Int(cpuCount))
            for core in 0..<Int(cpuCount) {
                let base = core * stride
                // Convert natural_t stored in integer_t as unsigned 32-bit to avoid sign-extension after long uptime
                let user = UInt64(UInt32(bitPattern: info[base + Int(CPU_STATE_USER)]))
                let system = UInt64(UInt32(bitPattern: info[base + Int(CPU_STATE_SYSTEM)]))
                let idle = UInt64(UInt32(bitPattern: info[base + Int(CPU_STATE_IDLE)]))
                let nice = UInt64(UInt32(bitPattern: info[base + Int(CPU_STATE_NICE)]))
                currentCores.append(CPUCoreTicks(user: user, system: system, idle: idle, nice: nice))
            }

            lock.withLock {
                if let prevTime = prevCPUTimestamp, !prevCoreTicks.isEmpty {
                    let elapsed = now.timeIntervalSince(prevTime)
                    if elapsed < 0.6 {
                        usagePercent = cachedCPUUsagePercent
                        perCore = cachedPerCoreUsage
                    } else if elapsed > TelemetryAlgorithms.maxSamplingGapSeconds {
                        // Slept or stalled: rebase ticks and keep the last reading.
                        usagePercent = cachedCPUUsagePercent
                        perCore = cachedPerCoreUsage
                        prevCoreTicks = currentCores
                        prevCPUTimestamp = now
                    } else if let result = TelemetryAlgorithms.computeParkedAwareCPUUsage(
                        previousCores: prevCoreTicks,
                        currentCores: currentCores,
                        elapsedSeconds: elapsed,
                        ticksPerSecond: ticksPerSecond
                    ) {
                        usagePercent = result.totalPercent
                        perCore = result.perCorePercent
                        cachedCPUUsagePercent = usagePercent
                        cachedPerCoreUsage = perCore
                        hasMeasuredLiveDelta = true
                        prevCoreTicks = currentCores
                        prevCPUTimestamp = now
                    }
                } else {
                    prevCoreTicks = currentCores
                    prevCPUTimestamp = now
                }
            }
        }

        var loads = [Double](repeating: 0, count: 3)
        _ = getloadavg(&loads, 3)
        let thermal = ThermalPressureLevel.from(ProcessInfo.processInfo.thermalState)

        return CPUSnapshot(
            usagePercent: usagePercent,
            perCoreUsage: perCore,
            load1: loads[0],
            load5: loads[1],
            load15: loads[2],
            logicalCores: logicalCores,
            tiers: coreTiers,
            thermalState: thermal
        )
    }

    private static func readCoreTiers() -> [CPUCoreTier] {
        let levelCount = sysctlInt("hw.nperflevels") ?? 2
        guard levelCount > 0 && levelCount <= 8 else { return [] }
        var tiers: [CPUCoreTier] = []
        for idx in 0..<levelCount {
            let count = sysctlInt("hw.perflevel\(idx).logicalcpu")
                ?? sysctlInt("hw.perflevel\(idx).physicalcpu")
                ?? 0
            guard count > 0 else { continue }
            let rawName = sysctlString("hw.perflevel\(idx).name") ?? (idx == 0 ? "Performance" : "Efficiency")
            let code = TelemetryAlgorithms.shortCode(forPerfLevelName: rawName, index: idx)
            tiers.append(CPUCoreTier(name: rawName, shortCode: code, count: count))
        }
        return tiers
    }

    // MARK: 2. Memory + Swap + Breakdown (Mach host_statistics64 + sysctl vm.swapusage — 0 subprocesses)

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
        var appBytes: UInt64 = 0
        var wiredBytes: UInt64 = 0
        var compressedBytes: UInt64 = 0
        var cachedBytes: UInt64 = 0

        if kr == KERN_SUCCESS {
            var pageSize: vm_size_t = 0
            host_page_size(mach_host_self(), &pageSize)
            let pSize = UInt64(pageSize > 0 ? pageSize : 16_384)

            // Matches macOS Activity Monitor: App = internal - purgeable, plus Wired + Compressed
            let internalPages = UInt64(vmStats.internal_page_count)
            let purgeable = UInt64(vmStats.purgeable_count)
            let appPages = internalPages >= purgeable ? internalPages - purgeable : internalPages
            let wiredPages = UInt64(vmStats.wire_count)
            let compressedPages = UInt64(vmStats.compressor_page_count)
            let externalPages = UInt64(vmStats.external_page_count)

            appBytes = appPages * pSize
            wiredBytes = wiredPages * pSize
            compressedBytes = compressedPages * pSize
            cachedBytes = (externalPages + purgeable) * pSize
            usedBytes = min(total, appBytes + wiredBytes + compressedBytes)
        }

        var swapUsed: UInt64 = 0
        var swapTotal: UInt64 = 0
        var swap = xsw_usage()
        var swapSize = MemoryLayout<xsw_usage>.size
        if sysctlbyname("vm.swapusage", &swap, &swapSize, nil, 0) == 0 {
            swapUsed = swap.xsu_used
            swapTotal = swap.xsu_total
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
            appBytes: appBytes,
            wiredBytes: wiredBytes,
            compressedBytes: compressedBytes,
            cachedBytes: cachedBytes,
            swapUsedBytes: swapUsed,
            swapTotalBytes: swapTotal,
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

    // MARK: 4. 64-Bit Network Speed + Default Route + System Proxy / VPN (0 subprocesses)

    private func collectNetwork(now: Date) -> NetworkSnapshot {
        let defaultInterface = readPrimaryNetworkInterface()
        let counters = read64BitInterfaceCounters(defaultRouteInterface: defaultInterface)
        let ipv4ByInterface = readInterfaceIPv4Addresses()

        let activeTunnelForProxy: String? = {
            if let def = defaultInterface, TelemetryAlgorithms.isTunnelInterface(def), counters[def] != nil {
                return def
            }
            return nil
        }()
        let proxy = readSystemProxy(activeTunnelInterface: activeTunnelForProxy)

        return lock.withLock {
            if let prevTime = prevNetTimestamp {
                let elapsed = now.timeIntervalSince(prevTime)
                if elapsed < 0.6 {
                    return cachedNetwork
                }
                if elapsed > TelemetryAlgorithms.maxSamplingGapSeconds {
                    // Rebase counters across the gap; never divide hours of traffic by it.
                    prevNetCounters = counters
                    prevNetTimestamp = now
                    return cachedNetwork
                }

                var rates: [NetworkInterfaceRate] = []
                rates.reserveCapacity(counters.count)
                for (name, cur) in counters {
                    let prev = prevNetCounters[name]
                    let dRx = prev.map { TelemetryAlgorithms.u64CounterDelta(cur.rx, $0.rx) } ?? 0
                    let dTx = prev.map { TelemetryAlgorithms.u64CounterDelta(cur.tx, $0.tx) } ?? 0
                    rates.append(NetworkInterfaceRate(
                        name: name,
                        ipAddress: ipv4ByInterface[name],
                        rxBytesPerSec: Double(dRx) / elapsed,
                        txBytesPerSec: Double(dTx) / elapsed,
                        isDefaultRoute: name == defaultInterface,
                        isTunnel: TelemetryAlgorithms.isTunnelInterface(name)
                    ))
                }

                prevNetCounters = counters
                prevNetTimestamp = now

                let snap = TelemetryAlgorithms.summarizeNetwork(
                    interfaces: rates,
                    defaultRouteInterface: defaultInterface,
                    proxy: proxy,
                    interfaceDisplayNames: interfaceDisplayNames
                )
                cachedNetwork = snap
                return snap
            }

            let initialRates: [NetworkInterfaceRate] = counters.keys.map { name in
                NetworkInterfaceRate(
                    name: name,
                    ipAddress: ipv4ByInterface[name],
                    rxBytesPerSec: 0,
                    txBytesPerSec: 0,
                    isDefaultRoute: name == defaultInterface,
                    isTunnel: TelemetryAlgorithms.isTunnelInterface(name)
                )
            }
            prevNetCounters = counters
            prevNetTimestamp = now
            let snap = TelemetryAlgorithms.summarizeNetwork(
                interfaces: initialRates,
                defaultRouteInterface: defaultInterface,
                proxy: proxy,
                interfaceDisplayNames: interfaceDisplayNames
            )
            cachedNetwork = snap
            return snap
        }
    }

    private static func readNetworkInterfaceDisplayNames() -> [String: String] {
        guard let list = SCNetworkInterfaceCopyAll() as? [SCNetworkInterface] else { return [:] }
        var map: [String: String] = [:]
        for iface in list {
            if let bsd = SCNetworkInterfaceGetBSDName(iface) as String?,
               let name = SCNetworkInterfaceGetLocalizedDisplayName(iface) as String?,
               !bsd.isEmpty, !name.isEmpty {
                map[bsd] = name
            }
        }
        return map
    }

    /// Reads 64-bit `if_data64` byte counters via `sysctl(NET_RT_IFLIST2)` — immune to 32-bit wrap-around.
    private func read64BitInterfaceCounters(defaultRouteInterface: String?) -> [String: (rx: UInt64, tx: UInt64)] {
        var mib: [Int32] = [CTL_NET, PF_ROUTE, 0, 0, NET_RT_IFLIST2, 0]
        var len: Int = 0
        guard sysctl(&mib, UInt32(mib.count), nil, &len, nil, 0) == 0, len > 0 else {
            return [:]
        }
        var buffer = [UInt8](repeating: 0, count: len)
        guard sysctl(&mib, UInt32(mib.count), &buffer, &len, nil, 0) == 0 else {
            return [:]
        }

        var result: [String: (rx: UInt64, tx: UInt64)] = [:]
        var nameBuf = [CChar](repeating: 0, count: Int(IFNAMSIZ) + 1)

        buffer.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            while offset + MemoryLayout<if_msghdr>.size <= len {
                let hdr = base.load(fromByteOffset: offset, as: if_msghdr.self)
                let msgLen = Int(hdr.ifm_msglen)
                guard msgLen > 0, offset + msgLen <= len else { break }

                if Int32(hdr.ifm_type) == RTM_IFINFO2,
                   offset + MemoryLayout<if_msghdr2>.size <= len {
                    let hdr2 = base.load(fromByteOffset: offset, as: if_msghdr2.self)
                    let flags = hdr2.ifm_flags
                    if (flags & IFF_UP) != 0, (flags & IFF_RUNNING) != 0 {
                        nameBuf[0] = 0
                        if if_indextoname(UInt32(hdr2.ifm_index), &nameBuf) != nil {
                            let name = String(decoding: nameBuf.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }, as: UTF8.self)
                            let keep = (!TelemetryAlgorithms.isNoiseInterface(name) && !TelemetryAlgorithms.isTunnelInterface(name))
                                || name == defaultRouteInterface
                            if keep {
                                result[name] = (
                                    rx: hdr2.ifm_data.ifi_ibytes,
                                    tx: hdr2.ifm_data.ifi_obytes
                                )
                            }
                        }
                    }
                }
                offset += msgLen
            }
        }
        return result
    }

    private func readInterfaceIPv4Addresses() -> [String: String] {
        var ifaddrPtr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddrPtr) == 0, let firstAddr = ifaddrPtr else { return [:] }
        defer { freeifaddrs(firstAddr) }

        var result: [String: String] = [:]
        var cursor: UnsafeMutablePointer<ifaddrs>? = firstAddr
        while let addr = cursor {
            defer { cursor = addr.pointee.ifa_next }
            guard let sa = addr.pointee.ifa_addr, Int32(sa.pointee.sa_family) == AF_INET else { continue }
            let name = String(cString: addr.pointee.ifa_name)
            var hostBuf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(sa, socklen_t(sa.pointee.sa_len), &hostBuf, socklen_t(hostBuf.count), nil, 0, NI_NUMERICHOST) == 0 {
                let ip = String(decoding: hostBuf.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }, as: UTF8.self)
                if !ip.hasPrefix("127.") && !ip.hasPrefix("169.254.") {
                    result[name] = ip
                }
            }
        }
        return result
    }

    private func readPrimaryNetworkInterface() -> String? {
        guard let store = scStore else { return nil }
        if let ipv4 = SCDynamicStoreCopyValue(store, "State:/Network/Global/IPv4" as CFString) as? [String: Any],
           let primary = ipv4["PrimaryInterface"] as? String, !primary.isEmpty {
            return primary
        }
        if let ipv6 = SCDynamicStoreCopyValue(store, "State:/Network/Global/IPv6" as CFString) as? [String: Any],
           let primary = ipv6["PrimaryInterface"] as? String, !primary.isEmpty {
            return primary
        }
        return nil
    }

    private func readSystemProxy(activeTunnelInterface: String?) -> ProxySnapshot {
        let dict = SCDynamicStoreCopyProxies(scStore) as? [String: Any]
        return TelemetryAlgorithms.parseSystemProxyDictionary(dict, activeTunnelInterface: activeTunnelInterface)
    }

    // MARK: 5. Disk Real-Time I/O (IOKit IOBlockStorageDriver — 0 subprocesses)

    private func collectDiskIO(now: Date) -> DiskIOSnapshot {
        var iterator: io_iterator_t = 0
        guard let matching = IOServiceMatching("IOBlockStorageDriver"),
              IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) == KERN_SUCCESS else {
            return lock.withLock { cachedDiskIO }
        }
        defer { IOObjectRelease(iterator) }

        var totalRead: UInt64 = 0
        var totalWrite: UInt64 = 0
        var service = IOIteratorNext(iterator)
        while service != 0 {
            defer {
                IOObjectRelease(service)
                service = IOIteratorNext(iterator)
            }
            var propsRef: Unmanaged<CFMutableDictionary>?
            guard IORegistryEntryCreateCFProperties(service, &propsRef, kCFAllocatorDefault, 0) == KERN_SUCCESS,
                  let dict = propsRef?.takeRetainedValue() as? [String: Any],
                  let stats = dict["Statistics"] as? [String: Any] else {
                continue
            }
            if let r = (stats["Bytes (Read)"] as? NSNumber)?.uint64Value {
                totalRead &+= r
            }
            if let w = (stats["Bytes (Write)"] as? NSNumber)?.uint64Value {
                totalWrite &+= w
            }
        }

        return lock.withLock {
            if let prevTime = prevDiskIOTimestamp {
                let elapsed = now.timeIntervalSince(prevTime)
                if elapsed < 0.6 {
                    return cachedDiskIO
                }
                if elapsed > TelemetryAlgorithms.maxSamplingGapSeconds {
                    prevDiskReadBytes = totalRead
                    prevDiskWriteBytes = totalWrite
                    prevDiskIOTimestamp = now
                    return cachedDiskIO
                }
                let dRead = TelemetryAlgorithms.u64CounterDelta(totalRead, prevDiskReadBytes)
                let dWrite = TelemetryAlgorithms.u64CounterDelta(totalWrite, prevDiskWriteBytes)
                prevDiskReadBytes = totalRead
                prevDiskWriteBytes = totalWrite
                prevDiskIOTimestamp = now
                let snap = DiskIOSnapshot(
                    readBytesPerSec: Double(dRead) / elapsed,
                    writeBytesPerSec: Double(dWrite) / elapsed
                )
                cachedDiskIO = snap
                return snap
            }
            prevDiskReadBytes = totalRead
            prevDiskWriteBytes = totalWrite
            prevDiskIOTimestamp = now
            return cachedDiskIO
        }
    }

    // MARK: 6. Disk Volumes (APFS Important Usage + Purgeable + Cached SMART — Zero TCC)

    private func collectDisksFast() -> [DiskSnapshot] {
        let metaSnapshot = lock.withLock { cachedDiskMeta }
        var results: [DiskSnapshot] = []
        if let rootDisk = readVolume(at: URL(fileURLWithPath: "/"), fallbackName: "Macintosh HD", meta: metaSnapshot["/"]) {
            results.append(rootDisk)
        }

        let skippedVolumeNames: Set<String> = [
            "Recovery", "Preboot", "VM", "Update", "xART", "Hardware", "iSCPreboot", "Macintosh HD - Data",
        ]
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
                if let vol = readVolume(at: url, fallbackName: url.lastPathComponent, meta: metaSnapshot[url.path]),
                   !skippedVolumeNames.contains(vol.name),
                   vol.totalBytes >= 1_000_000_000 {
                    if !results.contains(where: { $0.name == vol.name && $0.totalBytes == vol.totalBytes }) {
                        results.append(vol)
                    }
                }
            }
        }
        return results
    }

    private func readVolume(at url: URL, fallbackName: String, meta: DiskMetaCacheItem?) -> DiskSnapshot? {
        guard let values = try? url.resourceValues(forKeys: [
            .volumeNameKey,
            .volumeTotalCapacityKey,
            .volumeAvailableCapacityForImportantUsageKey,
            .volumeAvailableCapacityKey,
            .volumeIsInternalKey,
        ]) else {
            return nil
        }
        guard let totalInt = values.volumeTotalCapacity, totalInt > 0 else { return nil }
        let totalBytes = UInt64(totalInt)

        let importantAvail: UInt64? = values.volumeAvailableCapacityForImportantUsage.flatMap { $0 >= 0 ? UInt64($0) : nil }
        let plainAvail: UInt64? = values.volumeAvailableCapacity.flatMap { $0 >= 0 ? UInt64($0) : nil }
        let available = min(totalBytes, importantAvail ?? plainAvail ?? 0)

        // APFS purgeable space = difference between Finder/important available and raw statfs available (zero TCC!)
        let purgeable: UInt64
        if let imp = importantAvail, let plain = plainAvail, imp > plain {
            let diff = imp - plain
            purgeable = diff >= 100_000_000 ? diff : 0 // Hide sub-100MB noise
        } else {
            purgeable = 0
        }

        let isExternal: Bool = meta?.isExternal ?? !(values.volumeIsInternal ?? (url.path == "/"))
        let name = values.volumeName?.trimmingCharacters(in: .whitespacesAndNewlines)
        return DiskSnapshot(
            name: (name?.isEmpty == false) ? name! : fallbackName,
            mountPath: url.path,
            totalBytes: totalBytes,
            availableBytes: available,
            purgeableBytes: purgeable,
            isExternal: isExternal,
            smartStatus: meta?.smartStatus ?? .unknown
        )
    }

    private func triggerDiskMetaRefreshIfNeeded(mounts: [String], force: Bool) {
        guard !mounts.isEmpty else { return }
        let shouldStart = lock.withLock { () -> Bool in
            if isFetchingDiskMeta { return false }
            if !force && Date.now.timeIntervalSince(lastDiskMetaFetch) < 300 { return false }
            isFetchingDiskMeta = true
            return true
        }
        guard shouldStart else { return }

        DispatchQueue.global(qos: .utility).async { [weak self] in
            var updated: [String: DiskMetaCacheItem] = [:]
            for mount in mounts.prefix(4) {
                if let data = BoundedCommandRunner.run(
                    executable: "/usr/sbin/diskutil",
                    arguments: ["info", "-plist", mount],
                    timeoutSeconds: 2.5
                ) {
                    let parsed = TelemetryAlgorithms.parseDiskutilPlist(data)
                    updated[mount] = DiskMetaCacheItem(
                        isExternal: parsed.isExternal,
                        smartStatus: parsed.smartStatus
                    )
                }
            }
            self?.lock.withLock {
                if !updated.isEmpty {
                    self?.cachedDiskMeta = updated
                }
                self?.lastDiskMetaFetch = Date.now
                self?.isFetchingDiskMeta = false
            }
        }
    }

    // MARK: 7. Mac Power / Battery / Desktop SMC Watts (IOKit — 0 subprocesses)

    private func collectPower(smcDesktopWatts: Double?) -> PowerSnapshot {
        let (sysCond, sysMaxCap, sysCycles) = lock.withLock { (cachedBatteryCondition, cachedBatteryMaxCapPercent, cachedBatteryCycles) }

        guard let batteryDict = readFirstIOServiceProperties(className: "AppleSmartBattery") else {
            return PowerSnapshot(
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
                systemPowerWatts: smcDesktopWatts,
                batteryPowerWatts: nil
            )
        }

        // macOS 27 keeps battery gauge temperature under AppleSmartBatteryPack child when missing at top level.
        var packTemp: Double?
        if batteryDict["Temperature"] == nil,
           let packDict = readFirstIOServiceProperties(className: "AppleSmartBatteryPack"),
           let rawT = (packDict["Temperature"] as? NSNumber)?.doubleValue,
           rawT > 0 {
            let c = rawT >= 1000 ? rawT / 100.0 : rawT
            if c > 0 && c < 100 { packTemp = c }
        }

        let installed = (batteryDict["BatteryInstalled"] as? Bool)
            ?? ((batteryDict["BatteryInstalled"] as? NSNumber)?.boolValue ?? false)

        return TelemetryAlgorithms.parseAppleSmartBatteryProperties(
            batteryDict,
            packTempCelsius: packTemp,
            smcDesktopWatts: installed ? nil : smcDesktopWatts,
            systemCondition: sysCond,
            systemMaxCapacityPercent: sysMaxCap,
            systemCycleCount: sysCycles
        )
    }

    private func triggerPowerInfoRefreshIfNeeded(force: Bool) {
        let shouldStart = lock.withLock { () -> Bool in
            if isFetchingPowerInfo { return false }
            if !force && Date.now.timeIntervalSince(lastPowerInfoFetch) < 600 { return false }
            isFetchingPowerInfo = true
            return true
        }
        guard shouldStart else { return }

        DispatchQueue.global(qos: .utility).async { [weak self] in
            let parsed: (condition: String?, maxCapacityPercent: Int?, cycleCount: Int?)
            if let data = BoundedCommandRunner.run(
                executable: "/usr/sbin/system_profiler",
                arguments: ["-json", "SPPowerDataType"],
                timeoutSeconds: 3.0
            ) {
                parsed = TelemetryAlgorithms.parseSPPowerJSON(data)
            } else {
                parsed = (nil, nil, nil)
            }
            self?.lock.withLock {
                if let c = parsed.condition { self?.cachedBatteryCondition = c }
                if let m = parsed.maxCapacityPercent { self?.cachedBatteryMaxCapPercent = m }
                if let cy = parsed.cycleCount { self?.cachedBatteryCycles = cy }
                self?.lastPowerInfoFetch = Date.now
                self?.isFetchingPowerInfo = false
            }
        }
    }

    private func readFirstIOServiceProperties(className: String) -> [String: Any]? {
        guard let matching = IOServiceMatching(className) else { return nil }
        let service = IOServiceGetMatchingService(kIOMainPortDefault, matching)
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }

        var propsRef: Unmanaged<CFMutableDictionary>?
        guard IORegistryEntryCreateCFProperties(service, &propsRef, kCFAllocatorDefault, 0) == KERN_SUCCESS,
              let dict = propsRef?.takeRetainedValue() as? [String: Any] else {
            return nil
        }
        return dict
    }

    // MARK: 8. Hardware Info, Cached Refresh Rate & Uptime

    private func collectHardware(now: Date) -> HardwareSnapshot {
        let (model, chip, maxHz) = lock.withLock { (cachedModelName, cachedChipName, cachedMaxRefreshRateHz) }
        let uptime = Self.readUptimeSeconds(now: now)
        return HardwareSnapshot(
            modelName: model,
            chipName: chip,
            osVersion: osVersionString,
            refreshRateHz: maxHz,
            uptimeSeconds: uptime
        )
    }

    private static func readUptimeSeconds(now: Date) -> UInt64 {
        var boottime = timeval()
        var size = MemoryLayout<timeval>.size
        guard sysctlbyname("kern.boottime", &boottime, &size, nil, 0) == 0, boottime.tv_sec > 0 else {
            return 0
        }
        let elapsed = now.timeIntervalSince1970 - Double(boottime.tv_sec)
        return elapsed > 0 ? UInt64(elapsed) : 0
    }

    private static func readMaxDisplayRefreshRateHz() -> Int? {
        var displayCount: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &displayCount) == .success, displayCount > 0 else {
            return nil
        }
        var displays = [CGDirectDisplayID](repeating: 0, count: Int(displayCount))
        guard CGGetActiveDisplayList(displayCount, &displays, &displayCount) == .success else {
            return nil
        }
        var maxHz = 0
        for id in displays {
            if let mode = CGDisplayCopyDisplayMode(id) {
                let hz = Int(mode.refreshRate.rounded())
                if hz > maxHz && hz < 500 {
                    maxHz = hz
                }
            }
        }
        return maxHz > 0 ? maxHz : nil
    }

    private func triggerHardwareRefreshIfNeeded(force: Bool) {
        let shouldStart = lock.withLock { () -> Bool in
            if isFetchingHardware { return false }
            if !force && Date.now.timeIntervalSince(lastHardwareFetch) < 600 { return false }
            isFetchingHardware = true
            return true
        }
        guard shouldStart else { return }

        DispatchQueue.global(qos: .utility).async { [weak self] in
            var machineName: String?
            var chipType: String?
            if let data = BoundedCommandRunner.run(
                executable: "/usr/sbin/system_profiler",
                arguments: ["-json", "SPHardwareDataType"],
                timeoutSeconds: 3.0
            ),
               let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let items = root["SPHardwareDataType"] as? [[String: Any]],
               let first = items.first {
                machineName = first["machine_name"] as? String
                chipType = (first["chip_type"] as? String) ?? (first["cpu_type"] as? String)
            }
            let maxHz = Self.readMaxDisplayRefreshRateHz()
            self?.lock.withLock {
                if let name = machineName, !name.isEmpty { self?.cachedModelName = name }
                if let chip = chipType, !chip.isEmpty { self?.cachedChipName = chip }
                self?.cachedMaxRefreshRateHz = maxHz
                self?.lastHardwareFetch = Date.now
                self?.isFetchingHardware = false
            }
        }
    }

    // MARK: 9. Connected Bluetooth Devices & Live Batteries (Async Cached `pmset` + `SPBluetooth` + Live IOKit)

    private func collectBluetoothDevices() -> [BluetoothDeviceSnapshot] {
        var (powerBatteries, unnamedBatteries) = lock.withLock { (cachedPmsetBatteries, cachedPmsetUnnamedBatteries) }

        // Live IOKit power sources (zero subprocesses) for any external accessory exposed there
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
        var matchedNames: Set<String> = []
        var resolvedPercentByIndex: [Int: Int] = [:]

        for (idx, item) in spItems.enumerated() {
            if let livePct = powerBatteries[item.name] {
                resolvedPercentByIndex[idx] = livePct
                matchedNames.insert(item.name)
            } else if let spPct = item.batteryPercent {
                resolvedPercentByIndex[idx] = spPct
            }
        }

        // Pair unnamed BLE accessory batteries from `pmset -g accps` (macOS drops pure CJK names like
        // "小米蓝牙语音遥控器" in pmset output) with unmatched connected HID BLE devices (preferring non-ASCII names).
        if !unnamedBatteries.isEmpty {
            let candidateIndices = spItems.enumerated()
                .filter { idx, item in
                    resolvedPercentByIndex[idx] == nil && item.isHIDBLE
                }
                .sorted { lhs, rhs in
                    let lNonASCII = lhs.element.name.unicodeScalars.contains { !$0.isASCII }
                    let rNonASCII = rhs.element.name.unicodeScalars.contains { !$0.isASCII }
                    if lNonASCII != rNonASCII { return lNonASCII }
                    return lhs.offset < rhs.offset
                }
                .map(\.offset)

            for (idx, pct) in zip(candidateIndices, unnamedBatteries) {
                resolvedPercentByIndex[idx] = pct
            }
            unnamedBatteries = Array(unnamedBatteries.dropFirst(min(candidateIndices.count, unnamedBatteries.count)))
        }

        var merged: [BluetoothDeviceSnapshot] = []
        for (idx, item) in spItems.enumerated() {
            merged.append(BluetoothDeviceSnapshot(
                name: item.name,
                typeLabel: item.typeLabel,
                batteryPercent: resolvedPercentByIndex[idx],
                batteryDetail: item.batteryDetail,
                rssi: item.rssi
            ))
        }

        for (name, pct) in powerBatteries where !matchedNames.contains(name) {
            merged.append(BluetoothDeviceSnapshot(
                name: name,
                typeLabel: Self.inferBluetoothTypeFromName(name) ?? "蓝牙外设",
                batteryPercent: pct,
                batteryDetail: nil,
                rssi: nil
            ))
        }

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

    private func triggerPmsetRefreshIfNeeded(force: Bool) {
        let shouldStart = lock.withLock { () -> Bool in
            if isFetchingPmset { return false }
            if !force && Date.now.timeIntervalSince(lastPmsetFetch) < 60 { return false }
            isFetchingPmset = true
            return true
        }
        guard shouldStart else { return }

        DispatchQueue.global(qos: .utility).async { [weak self] in
            let parsed: (named: [String: Int], unnamed: [Int])?
            if let text = BoundedCommandRunner.runText(
                executable: "/usr/bin/pmset",
                arguments: ["-g", "accps"],
                timeoutSeconds: 1.5
            ) {
                parsed = TelemetryAlgorithms.parsePmsetAccpsDetailed(text)
            } else {
                parsed = nil
            }
            self?.lock.withLock {
                if let parsed {
                    self?.cachedPmsetBatteries = parsed.named
                    self?.cachedPmsetUnnamedBatteries = parsed.unnamed
                }
                self?.lastPmsetFetch = Date.now
                self?.isFetchingPmset = false
            }
        }
    }

    private func triggerSPBluetoothRefreshIfNeeded(force: Bool) {
        let shouldStart = lock.withLock { () -> Bool in
            if isFetchingSPBluetooth { return false }
            if !force && Date.now.timeIntervalSince(lastSPBluetoothFetch) < 180 { return false }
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
        guard let data = BoundedCommandRunner.run(
            executable: "/usr/sbin/system_profiler",
            arguments: ["-json", "SPBluetoothDataType"],
            timeoutSeconds: 4.0
        ),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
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
                    let typeLabel = localizedBluetoothType(minor, deviceName: name)
                    let services = (props["device_services"] as? String) ?? ""
                    let isHIDBLE = services.contains("HID") && services.contains("BLE")
                    let rssi = (props["device_rssi"] as? String).flatMap(Int.init)
                        ?? (props["device_rssi"] as? NSNumber)?.intValue

                    let mainPct = TelemetryAlgorithms.parsePercent(props["device_batteryLevelMain"])
                    let leftPct = TelemetryAlgorithms.parsePercent(props["device_batteryLevelLeft"])
                    let rightPct = TelemetryAlgorithms.parsePercent(props["device_batteryLevelRight"])
                    let casePct = TelemetryAlgorithms.parsePercent(props["device_batteryLevelCase"])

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
                        rssi: rssi,
                        isHIDBLE: isHIDBLE
                    ))
                }
            }
        }
        return items
    }

    private static func localizedBluetoothType(_ raw: String, deviceName: String) -> String {
        switch raw.lowercased() {
        case "keyboard": "键盘"
        case "mouse": "鼠标"
        case "trackpad": "触控板"
        case "headphones", "headset": "耳机/音箱"
        case "speaker", "loudspeaker": "音箱"
        case "gamepad", "joystick": "手柄"
        case "":
            inferBluetoothTypeFromName(deviceName) ?? "蓝牙设备"
        default: raw
        }
    }

    private static func inferBluetoothTypeFromName(_ name: String) -> String? {
        let lower = name.lowercased()
        if name.contains("遥控") || lower.contains("remote") { return "遥控器" }
        if name.contains("键盘") || lower.contains("keyboard") { return "键盘" }
        if name.contains("鼠标") || lower.contains("mouse") { return "鼠标" }
        if name.contains("音箱") || lower.contains("speaker") { return "音箱" }
        if name.contains("耳机") || lower.contains("airpods") || lower.contains("headphone") { return "耳机" }
        return nil
    }

    // MARK: 10. Process Tier (`ps` with `LC_ALL=C` + Sustained Runaway Watcher + Zombie Summary)

    private func refreshProcessTable(now: Date) {
        guard let text = BoundedCommandRunner.runText(
            executable: "/bin/ps",
            arguments: ["-Aeo", "pid=,ppid=,state=,pcpu=,pmem=,rss=,comm="],
            timeoutSeconds: 2.0
        ) else {
            return
        }
        let parsed = TelemetryAlgorithms.parseProcessTable(text, selfPID: getpid())
        guard !parsed.isEmpty else { return }

        let (zombieCount, zombieParents) = TelemetryAlgorithms.summarizeZombies(processes: parsed, limit: 3)

        // Enrich script/MCP runtime PIDs (`node`, `python*`, `uv*`, `npx`, `bun`, `deno`, `*mcp*`) with full `args=`
        // so `ProcessAndMCPAnalyzer` sees MCP package arguments without disturbing `.app` path parsing above.
        let candidatePIDs = parsed.compactMap { proc -> Int32? in
            let ln = proc.name.lowercased()
            if ln == "node" || ln.hasPrefix("python") || ln == "uv" || ln == "uvx"
                || ln == "npx" || ln == "npm" || ln == "bun" || ln == "deno"
                || ln.contains("mcp") {
                return proc.pid
            }
            return nil
        }
        var argsByPID: [Int32: String] = [:]
        if !candidatePIDs.isEmpty {
            let pidCSV = candidatePIDs.prefix(160).map(String.init).joined(separator: ",")
            if let argsText = BoundedCommandRunner.runText(
                executable: "/bin/ps",
                arguments: ["-p", pidCSV, "-o", "pid=,args="],
                timeoutSeconds: 1.5
            ) {
                for rawLine in argsText.split(whereSeparator: \.isNewline) {
                    let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
                    let cols = trimmed.split(maxSplits: 1, omittingEmptySubsequences: true, whereSeparator: \.isWhitespace)
                    if cols.count == 2, let pid = Int32(cols[0]) {
                        argsByPID[pid] = String(cols[1])
                    }
                }
            }
        }
        let enrichedForMCP: [ProcessSnapshot] = argsByPID.isEmpty ? parsed : parsed.map { p in
            guard let fullArgs = argsByPID[p.pid] else { return p }
            return ProcessSnapshot(
                pid: p.pid,
                ppid: p.ppid,
                state: p.state,
                name: p.name,
                command: fullArgs,
                cpuPercent: p.cpuPercent,
                memoryPercent: p.memoryPercent,
                rssBytes: p.rssBytes,
                processCount: p.processCount
            )
        }

        let summary = ProcessSummary(parsed)
        lock.withLock {
            let alerts = processWatcher.update(now: now, processes: parsed)
            let mcp = ProcessAndMCPAnalyzer.analyzeMCPTopology(
                processes: enrichedForMCP,
                orphanFirstSeenByPID: &orphanMCPFirstSeenByPID,
                now: now
            )
            processSummary = summary
            cachedProcessCollectedAt = now
            cachedProcessAlerts = alerts
            cachedZombieCount = zombieCount
            cachedZombieParents = zombieParents
            cachedMCPTopology = mcp
        }
    }

    private func triggerOllamaPSRefreshIfNeeded(force: Bool) {
        let shouldStart = lock.withLock { () -> Bool in
            if isFetchingOllama { return false }
            if !force && Date.now.timeIntervalSince(lastOllamaFetch) < 15.0 { return false }
            isFetchingOllama = true
            return true
        }
        guard shouldStart else { return }

        DispatchQueue.global(qos: .utility).async { [weak self] in
            var parsed: [LocalAIModelSnapshot] = []
            if let url = URL(string: "http://127.0.0.1:11434/api/ps") {
                var request = URLRequest(url: url)
                request.httpMethod = "GET"
                request.timeoutInterval = 0.6
                let cfg = URLSessionConfiguration.ephemeral
                cfg.timeoutIntervalForRequest = 0.6
                cfg.timeoutIntervalForResource = 1.0
                cfg.connectionProxyDictionary = [:] // Strictly loopback, never route 127.0.0.1 through system proxy
                let session = URLSession(configuration: cfg)
                let sem = DispatchSemaphore(value: 0)
                final class Box: @unchecked Sendable { var data: Data? }
                let box = Box()
                session.dataTask(with: request) { data, response, _ in
                    if let http = response as? HTTPURLResponse, http.statusCode == 200 {
                        box.data = data
                    }
                    sem.signal()
                }.resume()
                _ = sem.wait(timeout: .now() + 0.8)
                session.invalidateAndCancel()
                if let data = box.data {
                    parsed = TelemetryAlgorithms.parseOllamaPSResponse(data)
                }
            }
            self?.lock.withLock {
                self?.cachedOllamaModels = parsed
                self?.lastOllamaFetch = Date.now
                self?.isFetchingOllama = false
            }
        }
    }

    private func triggerExtraRuntimeModelsRefreshIfNeeded(endpoints: [(id: String, port: Int)], force: Bool) {
        let shouldStart = lock.withLock { () -> Bool in
            if isFetchingExtraModels { return false }
            if !force && Date.now.timeIntervalSince(lastExtraModelsFetch) < 15.0 { return false }
            isFetchingExtraModels = true
            return true
        }
        guard shouldStart else { return }

        DispatchQueue.global(qos: .utility).async { [weak self] in
            var map: [String: [LocalAIModelSnapshot]] = [:]
            let cfg = URLSessionConfiguration.ephemeral
            cfg.timeoutIntervalForRequest = 0.5
            cfg.timeoutIntervalForResource = 0.8
            cfg.connectionProxyDictionary = [:]
            let session = URLSession(configuration: cfg)
            defer { session.invalidateAndCancel() }

            for ep in endpoints {
                guard LocalDoctorProbe.isLoopbackPortListening(ep.port, timeoutMs: 20),
                      let url = URL(string: "http://127.0.0.1:\(ep.port)/v1/models") else {
                    continue
                }
                let sem = DispatchSemaphore(value: 0)
                final class Box: @unchecked Sendable { var data: Data? }
                let box = Box()
                session.dataTask(with: url) { data, resp, _ in
                    if let http = resp as? HTTPURLResponse, http.statusCode == 200 {
                        box.data = data
                    }
                    sem.signal()
                }.resume()
                _ = sem.wait(timeout: .now() + 0.6)
                if let data = box.data {
                    let models = ProcessAndMCPAnalyzer.parseOpenAIModelsResponse(data)
                    if !models.isEmpty {
                        map[ep.id] = models
                    }
                }
            }

            self?.lock.withLock {
                self?.cachedExtraRuntimeModels = map
                self?.lastExtraModelsFetch = Date.now
                self?.isFetchingExtraModels = false
            }
        }
    }

    private func triggerDoctorRefreshIfNeeded(proxy: ProxySnapshot, hasActiveLocalAI: Bool, force: Bool) {
        let shouldStart = lock.withLock { () -> Bool in
            if isFetchingDoctor { return false }
            if !force && Date.now.timeIntervalSince(lastDoctorFetch) < 20.0 { return false }
            isFetchingDoctor = true
            return true
        }
        guard shouldStart else { return }

        DispatchQueue.global(qos: .utility).async { [weak self] in
            let doc = LocalDoctorProbe.inspect(
                proxy: proxy,
                hasActiveLocalAIRuntime: hasActiveLocalAI
            )
            self?.lock.withLock {
                self?.cachedDoctor = doc
                self?.lastDoctorFetch = Date.now
                self?.isFetchingDoctor = false
            }
        }
    }

    // MARK: - Sysctl Helpers

    private static func sysctlInt(_ name: String) -> Int? {
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        guard sysctlbyname(name, &value, &size, nil, 0) == 0 else { return nil }
        return Int(value)
    }

    private static func sysctlString(_ name: String) -> String? {
        var size: Int = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 1 else { return nil }
        var buf = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &buf, &size, nil, 0) == 0 else { return nil }
        let str = String(decoding: buf.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return str.isEmpty ? nil : str
    }
}
