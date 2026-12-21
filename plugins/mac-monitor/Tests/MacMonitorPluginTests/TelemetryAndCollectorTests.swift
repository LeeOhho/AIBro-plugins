import CoreGraphics
import Foundation
import Testing
@testable import MacMonitorCore

// MARK: - CPU Parked-Core Algorithm Tests

@Test("Apple Silicon parked cores are not inflated to 100% busy")
func parkedCoreCPUUsageDoesNotInflate() {
    // 2 active P-cores + 2 parked E-cores over a 3.0s window (300 ticks @ 100 Hz)
    let prev = [
        CPUCoreTicks(user: 1000, system: 200, idle: 5000, nice: 0),
        CPUCoreTicks(user: 1000, system: 200, idle: 5000, nice: 0),
        CPUCoreTicks(user: 500, system: 100, idle: 8000, nice: 0), // parked E-core
        CPUCoreTicks(user: 500, system: 100, idle: 8000, nice: 0), // parked E-core
    ]
    let cur = [
        CPUCoreTicks(user: 1120, system: 230, idle: 5150, nice: 0), // 150 busy + 150 idle = 50%
        CPUCoreTicks(user: 1090, system: 200, idle: 5210, nice: 0), // 90 busy + 210 idle = 30%
        CPUCoreTicks(user: 509, system: 100, idle: 8000, nice: 0),  // 9 busy, 0 idle ticks (parked!) -> 9/300 = 3%
        CPUCoreTicks(user: 500, system: 100, idle: 8000, nice: 0),  // 0 busy, 0 idle ticks (parked!) -> 0%
    ]

    let result = TelemetryAlgorithms.computeParkedAwareCPUUsage(
        previousCores: prev,
        currentCores: cur,
        elapsedSeconds: 3.0,
        ticksPerSecond: 100.0
    )

    #expect(result != nil)
    if let res = result {
        #expect(abs(res.perCorePercent[0] - 50.0) < 0.01)
        #expect(abs(res.perCorePercent[1] - 30.0) < 0.01)
        #expect(abs(res.perCorePercent[2] - 3.0) < 0.01)
        #expect(abs(res.perCorePercent[3] - 0.0) < 0.01)
        // Total = (150 + 90 + 9 + 0) / (4 * 300) = 249 / 1200 = 20.75%
        #expect(abs(res.totalPercent - 20.75) < 0.01)
    }
}

@Test("Dynamic CPU tier topology formats M1-M4, M5, and 3-tier M6 cleanly")
func cpuTierTopologyFormatting() {
    let m6 = CPUSnapshot(
        usagePercent: 18,
        load1: 1.5, load5: 1.2, load15: 1.0,
        logicalCores: 12,
        tiers: [
            CPUCoreTier(name: "Super", shortCode: TelemetryAlgorithms.shortCode(forPerfLevelName: "Super", index: 0), count: 2),
            CPUCoreTier(name: "Performance", shortCode: TelemetryAlgorithms.shortCode(forPerfLevelName: "Performance", index: 1), count: 4),
            CPUCoreTier(name: "Efficiency", shortCode: TelemetryAlgorithms.shortCode(forPerfLevelName: "Efficiency", index: 2), count: 6),
        ]
    )
    #expect(m6.topologySummary == "12 核 (2S+4P+6E)")

    let m5 = CPUSnapshot(
        usagePercent: 18,
        load1: 1.0, load5: 1.0, load15: 1.0,
        logicalCores: 18,
        tiers: [
            CPUCoreTier(name: "Super", shortCode: TelemetryAlgorithms.shortCode(forPerfLevelName: "Super", index: 0), count: 6),
            CPUCoreTier(name: "Performance", shortCode: TelemetryAlgorithms.shortCode(forPerfLevelName: "Performance", index: 1), count: 12),
        ]
    )
    #expect(m5.topologySummary == "18 核 (6S+12P)")
}

// MARK: - 64-Bit Network, Tunnel Dedupe & Proxy Tests

@Test("64-bit counter delta returns zero on interface counter reset instead of spiking")
func u64CounterResetSafe() {
    #expect(TelemetryAlgorithms.u64CounterDelta(5_000_000_000, 4_500_000_000) == 500_000_000)
    #expect(TelemetryAlgorithms.u64CounterDelta(128, 9_000_000_000) == 0)
}

@Test("Routed VPN tunnel traffic is not double-counted with physical carrier")
func vpnTunnelDoesNotDoubleCount() {
    let rates = [
        NetworkInterfaceRate(name: "en1", ipAddress: "192.168.1.10", rxBytesPerSec: 10_000_000, txBytesPerSec: 2_000_000, isDefaultRoute: false, isTunnel: false),
        NetworkInterfaceRate(name: "utun4", ipAddress: "198.18.0.1", rxBytesPerSec: 9_800_000, txBytesPerSec: 1_900_000, isDefaultRoute: true, isTunnel: true),
    ]
    let proxy = TelemetryAlgorithms.parseSystemProxyDictionary(nil, activeTunnelInterface: "utun4")
    let snap = TelemetryAlgorithms.summarizeNetwork(interfaces: rates, defaultRouteInterface: "utun4", proxy: proxy)

    #expect(snap.interfaceName == "utun4")
    #expect(snap.isTunnel == true)
    #expect(snap.rxBytesPerSec == 9_800_000)
    #expect(snap.txBytesPerSec == 1_900_000)
    #expect(snap.proxy.enabled == true)
    #expect(snap.proxy.isTunnel == true)
    #expect(snap.proxy.shortLabel == "VPN (utun4)")
}

@Test("System proxy dictionary distinguishes explicit SOCKS/HTTP proxy from VPN tunnel")
func systemProxyClassification() {
    let scDict: [String: Any] = [
        "HTTPEnable": 1,
        "HTTPProxy": "127.0.0.1",
        "HTTPPort": 17890,
        "SOCKSEnable": 1,
        "SOCKSProxy": "127.0.0.1",
        "SOCKSPort": 17890,
    ]
    let proxy = TelemetryAlgorithms.parseSystemProxyDictionary(scDict, activeTunnelInterface: "utun4")
    #expect(proxy.enabled == true)
    #expect(proxy.isTunnel == false)
    #expect(proxy.kind == "SOCKS")
    #expect(proxy.host == "127.0.0.1:17890")
    #expect(proxy.shortLabel == "代理 SOCKS 127.0.0.1:17890")

    let direct = TelemetryAlgorithms.parseSystemProxyDictionary(["HTTPEnable": 0], activeTunnelInterface: nil)
    #expect(direct.enabled == false)
    #expect(direct.shortLabel == "直连")
}

// MARK: - Disk Threshold & SMART Parsing Tests

@Test("Disk critical threshold requires BOTH >=90% used AND <30GB free")
func diskCriticalDualCondition() {
    // 2 TB SSD at 91% used still has 180 GB free -> NOT critical
    #expect(TelemetryAlgorithms.isDiskCriticallyLow(usedFraction: 0.91, availableBytes: 180_000_000_000) == false)
    // 512 GB SSD at 95% used with 25 GB free -> critical
    #expect(TelemetryAlgorithms.isDiskCriticallyLow(usedFraction: 0.95, availableBytes: 25_000_000_000) == true)
    // Small volume at 80% used with 20 GB free -> NOT critical
    #expect(TelemetryAlgorithms.isDiskCriticallyLow(usedFraction: 0.80, availableBytes: 20_000_000_000) == false)
}

@Test("Diskutil plist parser extracts Internal and SMARTStatus accurately")
func diskutilPlistParsing() throws {
    let plist: [String: Any] = [
        "Internal": true,
        "SMARTStatus": "Failing",
        "ParentWholeDisk": "disk0",
    ]
    let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
    let parsed = TelemetryAlgorithms.parseDiskutilPlist(data)
    #expect(parsed.isExternal == false)
    #expect(parsed.smartStatus == .failing)
    #expect(parsed.baseDevice == "disk0")
}

// MARK: - Power, Battery & Desktop SMC Tests

@Test("AppleSmartBattery parser handles Apple Silicon desktop PowerTelemetryData and SMC fallback")
func desktopPowerParsing() {
    let desktopDict: [String: Any] = [
        "BatteryInstalled": false,
        "MaxCapacity": 0,
        "CycleCount": 0,
        "PowerTelemetryData": [
            "SystemPowerIn": 4772,
            "SystemVoltageIn": 12672,
            "SystemCurrentIn": 376,
        ],
    ]
    let power = TelemetryAlgorithms.parseAppleSmartBatteryProperties(desktopDict)
    #expect(power.hasBattery == false)
    #expect(power.batteryPercent == nil)
    #expect(power.systemPowerWatts != nil)
    #expect(abs((power.systemPowerWatts ?? 0) - 4.772) < 0.001)

    // SMC fallback when PowerTelemetryData lacks SystemPowerIn
    let smcWatts = AppleSMCReader.resolveDesktopWatts { key in
        switch key {
        case "PSTR": nil
        case "VD0R": 12.0
        case "ID0R": 2.5
        default: nil
        }
    }
    #expect(smcWatts == 30.0)
}

@Test("AppleSmartBattery parser handles MacBook health, temperature, and adapter power")
func laptopBatteryParsing() {
    let laptopDict: [String: Any] = [
        "BatteryInstalled": true,
        "IsCharging": false,
        "ExternalConnected": false,
        "CurrentCapacity": 76,
        "MaxCapacity": 100, // Apple Silicon reports 100 here; must NOT use as health!
        "DesignCapacity": 6000,
        "AppleRawMaxCapacity": 5520, // 92% health
        "CycleCount": 148,
        "TimeRemaining": 245,
        "Temperature": 3180, // 31.8°C
        "Voltage": 11500,
        "InstantAmperage": -1200, // discharging 13.8W
        "AdapterDetails": ["Watts": 70],
    ]
    let power = TelemetryAlgorithms.parseAppleSmartBatteryProperties(laptopDict)
    #expect(power.hasBattery == true)
    #expect(power.batteryPercent == 76)
    #expect(power.healthPercent == 92)
    #expect(power.cycleCount == 148)
    #expect(power.timeRemainingMinutes == 245)
    #expect(abs((power.batteryTempCelsius ?? 0) - 31.8) < 0.01)
    #expect(power.adapterWatts == 70)
    #expect(abs((power.batteryPowerWatts ?? 0) - 13.8) < 0.01)
}

// MARK: - Process Parser, Zombie Attribution & Sustained ProcessWatcher Tests

@Test("Strict ps parser handles Darwin states and attributes zombies to parents")
func processParserAndZombies() {
    let sample = """
      100     1 S    12.5  1.2  204800 /Applications/Safari.app/Contents/MacOS/Safari
      200   100 Z     0.0  0.0       0 <defunct>
      201   100 Z+    0.0  0.0       0 <defunct>
      300     1 ?    42.0  3.4  512000 /usr/local/bin/node
      999   300 R     0.1  0.1    1024 /bin/ps
    """
    let parsed = TelemetryAlgorithms.parseProcessTable(sample, selfPID: 555)
    #expect(parsed.count == 4)
    #expect(parsed[0].name == "Safari")
    #expect(parsed[3].name == "node")

    let (zCount, zParents) = TelemetryAlgorithms.summarizeZombies(processes: parsed, limit: 3)
    #expect(zCount == 2)
    #expect(zParents.count == 1)
    #expect(zParents[0].pid == 100)
    #expect(zParents[0].name == "Safari")
    #expect(zParents[0].count == 2)
}

@Test("ProcessWatcher ignores brief spikes and triggers only on sustained high CPU")
func processWatcherSustainedWindow() {
    let watcher = ProcessWatcher(cpuThreshold: 100.0, windowSeconds: 30.0)
    let t0 = Date(timeIntervalSince1970: 1_000)
    let hotProc = ProcessSnapshot(pid: 42, ppid: 1, state: "R", name: "clang", command: "/usr/bin/clang", cpuPercent: 145.0, memoryPercent: 2.0, rssBytes: 100_000_000)

    // t=0s: starts tracking, no alert yet
    #expect(watcher.update(now: t0, processes: [hotProc]).isEmpty)
    // t=20s: still under 30s window, no alert
    #expect(watcher.update(now: t0.addingTimeInterval(20), processes: [hotProc]).isEmpty)
    // t=31s: sustained past 30s -> triggers!
    let alerts = watcher.update(now: t0.addingTimeInterval(31), processes: [hotProc])
    #expect(alerts.count == 1)
    #expect(alerts[0].pid == 42)
    #expect(alerts[0].sustainedSeconds == 31)

    // Drops below threshold -> clears immediately
    let coolProc = ProcessSnapshot(pid: 42, ppid: 1, state: "S", name: "clang", command: "/usr/bin/clang", cpuPercent: 12.0, memoryPercent: 2.0, rssBytes: 100_000_000)
    #expect(watcher.update(now: t0.addingTimeInterval(35), processes: [coolProc]).isEmpty)
}

// MARK: - Server Anti-Double-Collection & Host Contract Verification

final class MockCollector: TelemetryCollecting, @unchecked Sendable {
    private let lock = NSLock()
    var fastCount = 0
    var processCount = 0
    var sortCachedCount = 0
    var simulatedProcessAge: TimeInterval = 0
    var hasLiveDeltaSample: Bool = true
    var snapshotTemplate: MacSystemSnapshot

    init(snapshot: MacSystemSnapshot) {
        self.snapshotTemplate = snapshot
    }

    func collect(mode: TelemetryCollectionMode, processSort: String) -> MacSystemSnapshot {
        lock.withLock {
            switch mode {
            case .fast: fastCount += 1
            case .withProcesses:
                processCount += 1
                simulatedProcessAge = 0
            }
            return snapshotTemplate
        }
    }

    func processSnapshotAge(now: Date) -> TimeInterval {
        lock.withLock { simulatedProcessAge }
    }

    func sortCachedProcesses(sortBy: String, limit: Int) -> [ProcessSnapshot] {
        lock.withLock {
            sortCachedCount += 1
            return ProcessSummary(snapshotTemplate.topProcesses).top(sortBy: sortBy, limit: limit)
        }
    }
}

func makeFixtureSnapshot(now: Date = .now, runtimes: [LocalAIRuntimeSnapshot] = [],
                         processes: [ProcessSnapshot]? = nil, history: TelemetryHistorySnapshot? = nil) -> MacSystemSnapshot {
    MacSystemSnapshot(
        timestamp: now,
        hardware: HardwareSnapshot(modelName: "Mac mini", chipName: "Apple M6", osVersion: "macOS 27.0.1", refreshRateHz: 120, uptimeSeconds: 90_000),
        cpu: CPUSnapshot(
            usagePercent: 24.0,
            perCoreUsage: [42.0, 38.0, 28.0, 22.0, 18.0, 15.0, 12.0, 10.0, 8.0, 6.0, 5.0, 4.0],
            load1: 1.85, load5: 1.60, load15: 1.40,
            logicalCores: 12,
            tiers: [
                CPUCoreTier(name: "Super", shortCode: "S", count: 2),
                CPUCoreTier(name: "Performance", shortCode: "P", count: 4),
                CPUCoreTier(name: "Efficiency", shortCode: "E", count: 6),
            ],
            thermalState: .nominal
        ),
        memory: MemorySnapshot(
            usedBytes: 10_000_000_000,
            totalBytes: 17_179_869_184,
            usedFraction: 0.58,
            appBytes: 5_000_000_000,
            wiredBytes: 2_500_000_000,
            compressedBytes: 2_500_000_000,
            cachedBytes: 4_000_000_000,
            swapUsedBytes: 2_147_483_648,
            swapTotalBytes: 4_294_967_296,
            pressureLabel: "正常",
            pressureLevel: 1
        ),
        gpu: GPUSnapshot(modelName: "Apple M6", deviceUtilization: 8.0, rendererUtilization: 6.0, tilerUtilization: 2.0, inUseMemoryBytes: 536_870_912, allocatedMemoryBytes: 1_073_741_824),
        network: NetworkSnapshot(
            interfaceName: "en1",
            interfaceDisplayName: "Wi-Fi",
            ipAddress: "192.168.31.10",
            rxBytesPerSec: 2_500_000,
            txBytesPerSec: 400_000,
            isTunnel: false,
            proxy: ProxySnapshot(enabled: true, kind: "SOCKS", host: "127.0.0.1:17890", isTunnel: false),
            interfaces: [
                NetworkInterfaceRate(name: "en1", ipAddress: "192.168.31.10", rxBytesPerSec: 2_500_000, txBytesPerSec: 400_000, isDefaultRoute: true, isTunnel: false),
            ]
        ),
        diskIO: DiskIOSnapshot(readBytesPerSec: 12_000_000, writeBytesPerSec: 3_500_000),
        disks: [
            DiskSnapshot(name: "Macintosh HD", mountPath: "/", totalBytes: 2_000_000_000_000, availableBytes: 1_750_000_000_000, purgeableBytes: 45_000_000_000, isExternal: false, smartStatus: .verified),
        ],
        power: PowerSnapshot(hasBattery: false, batteryPercent: nil, isCharging: false, isPluggedIn: true, timeRemainingMinutes: nil, cycleCount: nil, healthPercent: nil, condition: nil, batteryTempCelsius: nil, adapterWatts: nil, systemPowerWatts: 4.8, batteryPowerWatts: nil),
        sensors: SensorThermalSnapshot(
            cpuTempCelsius: 53.2,
            gpuTempCelsius: 43.8,
            fans: [FanSnapshot(index: 0, actualRPM: 1000, minRPM: 1000, maxRPM: 4900)]
        ),
        bluetoothDevices: [
            BluetoothDeviceSnapshot(name: "Mi DMMS2", typeLabel: "鼠标", batteryPercent: 82, batteryDetail: nil, rssi: -55),
        ],
        topProcesses: processes ?? [
            ProcessSnapshot(pid: 101, ppid: 1, state: "S", name: "WindowServer", cpuPercent: 18.2, memoryPercent: 3.1, rssBytes: 536_870_912),
        ],
        processCollectedAt: now,
        processAlerts: [],
        zombieCount: 0,
        zombieParents: [],
        history: history ?? TelemetryHistorySnapshot(
            netRx: [0.10, 0.45, 0.80, 0.62],
            netTx: [0.05, 0.12, 0.18, 0.14],
            cpu: [0.15, 0.20, 0.30, 0.24],
            gpu: [0.05, 0.10, 0.12, 0.08],
            diskRead: [0.20, 0.65, 0.40, 0.30],
            diskWrite: [0.05, 0.15, 0.10, 0.08],
            powerWatts: [0.18, 0.22, 0.20, 0.19]
        ),
        localAIRuntimes: runtimes
    )
}

final class CapturedMessages: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [[String: Any]] = []

    func append(_ obj: [String: Any]) {
        lock.withLock { items.append(obj) }
    }

    func all() -> [[String: Any]] {
        lock.withLock { items }
    }
}

@Test("Server eliminates double collection on host.ui.invalidate -> page.render and avoids subjective health score")
func serverAvoidsDoubleCollectionAndConformsToHostSchema() throws {
    let baseTime = Date(timeIntervalSince1970: 2_000_000)
    let mock = MockCollector(snapshot: makeFixtureSnapshot(now: baseTime))
    let captured = CapturedMessages()

    let server = MacMonitorServer(
        collector: mock,
        writer: { obj in captured.append(obj) },
        enableTimer: false
    )
    // Initial init runs 1 fast collect
    #expect(mock.fastCount == 1)
    #expect(mock.processCount == 0)

    // Handshake runs 1 push (fast because simulatedProcessAge == 0)
    server.handleMessageSync(["id": "1", "method": "plugin.handshake", "params": [:]], now: baseTime)
    let afterHandshakeFast = mock.fastCount
    let afterHandshakeProc = mock.processCount

    // Host immediately reacts to `host.ui.invalidate` and calls `page.render` 50ms later -> MUST hit cache!
    server.handleMessageSync(["id": "2", "method": "page.render", "params": [:]], now: baseTime.addingTimeInterval(0.05))
    #expect(mock.fastCount == afterHandshakeFast)
    #expect(mock.processCount == afterHandshakeProc)

    // Popover render immediately after also hits cache
    server.handleMessageSync(["id": "2b", "method": "popover.render", "params": [:]], now: baseTime.addingTimeInterval(0.06))
    #expect(mock.fastCount == afterHandshakeFast)
    #expect(mock.processCount == afterHandshakeProc)

    // Menu bar render with `power` option
    server.handleMessageSync(["id": "2c", "method": "menubar.render", "params": [:]], now: baseTime.addingTimeInterval(0.07))

    // Toggling sort with fresh process cache re-sorts in-memory with zero extra `ps` spawn
    server.handleMessageSync(["id": "3", "method": "page.action", "params": ["actionId": "toggle-sort"]], now: baseTime.addingTimeInterval(0.1))
    #expect(mock.processCount == afterHandshakeProc)
    #expect(mock.sortCachedCount == 1)

    let allMessages = captured.all()

    // Verify JSON output serialization and absence of any health score
    let pageReply = allMessages.first { ($0["id"] as? String) == "2" }?["result"] as? [String: Any]
    #expect(pageReply != nil)
    let serialized = try JSONSerialization.data(withJSONObject: pageReply ?? [:], options: [])
    let jsonText = String(decoding: serialized, as: UTF8.self)
    #expect(!jsonText.contains("健康度"))
    #expect(!jsonText.contains("健康评分"))
    #expect(jsonText.contains("Apple M6"))
    #expect(jsonText.contains("Swap"))
    #expect(jsonText.contains("SMART 正常"))
    #expect(jsonText.contains("SOCKS :17890"))
    #expect(jsonText.contains("192.168.31.10"))

    // Verify every block uses only host-supported PluginUIBlock types and valid tones
    let allowedBlockTypes: Set<String> = ["hero", "metrics", "bars", "list", "callout", "actions", "empty"]
    let allowedUITones: Set<String> = ["neutral", "accent", "success", "warning", "critical"]
    let pageBlocks = try #require(pageReply?["blocks"] as? [[String: Any]])
    #expect(pageBlocks.count <= 24)
    for block in pageBlocks {
        let bType = try #require(block["type"] as? String)
        #expect(allowedBlockTypes.contains(bType))
        if let items = block["items"] as? [[String: Any]] {
            #expect(items.count <= 8)
            for item in items {
                if let tone = item["tone"] as? String { #expect(allowedUITones.contains(tone)) }
            }
        }
        if let rows = block["rows"] as? [[String: Any]] {
            #expect(rows.count <= 100)
            for row in rows {
                if let tone = row["badgeTone"] as? String { #expect(allowedUITones.contains(tone)) }
            }
        }
    }

    // Verify popover document structure
    let popReply = try #require(allMessages.first { ($0["id"] as? String) == "2b" }?["result"] as? [String: Any])
    #expect(popReply["title"] as? String == "AI 环境")
    let popBlocks = try #require(popReply["blocks"] as? [[String: Any]])
    #expect(!popBlocks.isEmpty)
    for block in popBlocks {
        let bType = try #require(block["type"] as? String)
        #expect(allowedBlockTypes.contains(bType))
    }

    // Verify menubar payload tones match host PluginMenuBarTone enum
    let allowedMenuBarTones: Set<String> = ["neutral", "healthy", "warning", "critical"]
    let menuReply = try #require(allMessages.first { ($0["id"] as? String) == "2c" }?["result"] as? [String: Any])
    let mbTone = try #require(menuReply["tone"] as? String)
    #expect(allowedMenuBarTones.contains(mbTone))
    #expect((menuReply["compactText"] as? String)?.isEmpty == false)
    #expect((menuReply["standardText"] as? String)?.isEmpty == false)
}

@Test("Power menuBarMetric renders both desktop watts and laptop battery accurately")
func powerMenuBarMetricRendering() {
    var opts = MonitorOptions()
    opts.menuBarMetric = "power"

    let desktopSnap = makeFixtureSnapshot()
    let desktopPayload = MacMonitorPresenter.menuBarPayload(snapshot: desktopSnap, options: opts)
    #expect(desktopPayload["compactText"] as? String == "4.8W")
    #expect(desktopPayload["standardText"] as? String == "功耗 4.8 W")

    let laptopPower = PowerSnapshot(
        hasBattery: true,
        batteryPercent: 78,
        isCharging: true,
        isPluggedIn: true,
        timeRemainingMinutes: 45,
        cycleCount: 120,
        healthPercent: 95,
        condition: "正常",
        batteryTempCelsius: 32.4,
        adapterWatts: 70,
        systemPowerWatts: 22.5,
        batteryPowerWatts: -18.0
    )
    let laptopSnap = MacSystemSnapshot(
        timestamp: desktopSnap.timestamp,
        hardware: desktopSnap.hardware,
        cpu: desktopSnap.cpu,
        memory: desktopSnap.memory,
        gpu: desktopSnap.gpu,
        network: desktopSnap.network,
        diskIO: desktopSnap.diskIO,
        disks: desktopSnap.disks,
        power: laptopPower,
        bluetoothDevices: desktopSnap.bluetoothDevices,
        topProcesses: desktopSnap.topProcesses
    )
    let laptopPayload = MacMonitorPresenter.menuBarPayload(snapshot: laptopSnap, options: opts)
    #expect(laptopPayload["compactText"] as? String == "78%")
    #expect(laptopPayload["standardText"] as? String == "78% · 22.5 W")
    #expect(laptopPayload["symbol"] as? String == "battery.100percent.bolt")
}

@Test("Idle background tick skips process collection when runawayProcessAlert is disabled")
func idleBackgroundTickSkipsProcessesWhenAlertDisabled() {
    let t0 = Date(timeIntervalSince1970: 3_000_000)
    let mock = MockCollector(snapshot: makeFixtureSnapshot(now: t0))
    mock.simulatedProcessAge = 30.0
    let server = MacMonitorServer(collector: mock, writer: { _ in }, enableTimer: false)

    server.handleMessageSync([
        "id": "1",
        "method": "plugin.handshake",
        "params": ["options": ["runawayProcessAlert": false]],
    ], now: t0)
    #expect(mock.processCount == 0)

    server.refreshAndPush(now: t0.addingTimeInterval(15), forceProcesses: false)
    #expect(mock.processCount == 0)
}

@Test("manifest.json is valid JSON with updated v2.0.0 AI Environment schema")
func manifestJSONValid() throws {
    let manifestURL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent("manifest.json")
    let data = try Data(contentsOf: manifestURL)
    let obj = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    #expect(obj["id"] as? String == "com.aibro.plugin.mac-monitor")
    #expect(obj["name"] as? String == "AI 环境")
    #expect(obj["nameEn"] as? String == "AI Environment")
    #expect(obj["version"] as? String == "2.9.2")
    #expect(obj["version"] as? String == MacMonitorPresenter.pluginVersion)
    #expect(obj["minHostVersion"] as? String == "1.1.0")
    #expect(obj["schemaVersion"] as? Int == 1)
    #expect(obj["icon"] as? String == "cpu")
    #expect((obj["summaryEn"] as? String)?.isEmpty == false)
    let slots = try #require(obj["slots"] as? [String: Any])
    let sidebar = try #require(slots["sidebarPage"] as? [String: Any])
    #expect(sidebar["title"] as? String == "AI 环境")
    #expect(sidebar["titleEn"] as? String == "AI Env")
    let perms = try #require(obj["permissions"] as? [[String: Any]])
    let permKinds = Set(perms.compactMap { $0["kind"] as? String })
    #expect(permKinds.contains("system.telemetry"))
    #expect(permKinds.contains("network.aiSoftwareUpdates"))
    #expect(permKinds.contains("system.maintenance"))
    #expect(permKinds.contains("host.notifications"))
    let options = try #require(obj["optionsSchema"] as? [[String: Any]])
    // Strict visual-spec zero-config discipline: <= 2 high-value options
    #expect(options.count <= 2)
    let keys = Set(options.compactMap { $0["key"] as? String })
    #expect(keys.contains("silentAutoUpdate"))
    #expect(keys.contains("menuBarMetric"))
    let silentOpt = try #require(options.first { ($0["key"] as? String) == "silentAutoUpdate" })
    #expect(silentOpt["defaultValue"] as? Bool == false)
}

// MARK: - Ring Buffer, Sparkline Normalization & v1.2.2 Bars Gating Tests

@Test("TelemetryRingBuffer preserves chronological order across wrap-around")
func ringBufferChronologicalWrap() {
    var ring = TelemetryRingBuffer(capacity: 4)
    #expect(ring.values().isEmpty)
    ring.append(1)
    ring.append(2)
    #expect(ring.values() == [1, 2])
    ring.append(3)
    ring.append(4)
    ring.append(5)
    ring.append(6)
    #expect(ring.values() == [3, 4, 5, 6])
}

@Test("Sparkline rate normalization applies shared peak and quiet noise floor")
func sparklineNormalizationFloorAndPeak() {
    // Below 64 KB/s floor -> small values stay low instead of falsely hitting 1.0
    let quiet = TelemetryAlgorithms.normalizeRatePair(primary: [1_024, 2_048], secondary: [512, 1_024], floor: 65_536)
    #expect(quiet.primary[1] < 0.05)
    #expect(quiet.secondary[1] < 0.02)

    // Above floor -> shared peak scales both primary and secondary cleanly to 0...1
    let active = TelemetryAlgorithms.normalizeRatePair(primary: [500_000, 1_000_000], secondary: [250_000, 500_000], floor: 65_536)
    #expect(abs(active.primary[0] - 0.5) < 0.001)
    #expect(abs(active.primary[1] - 1.0) < 0.001)
    #expect(abs(active.secondary[1] - 0.5) < 0.001)
}

@Test("Host version gate enables type=bars strictly on AI Bro >= 1.2.2 or dev builds")
func hostSupportsBarsVersionGate() {
    #expect(TelemetryAlgorithms.hostSupportsBarsBlock(hostVersion: nil) == false)
    #expect(TelemetryAlgorithms.hostSupportsBarsBlock(hostVersion: "") == false)
    #expect(TelemetryAlgorithms.hostSupportsBarsBlock(hostVersion: "1.1.0") == false)
    #expect(TelemetryAlgorithms.hostSupportsBarsBlock(hostVersion: "1.2.0") == false)
    #expect(TelemetryAlgorithms.hostSupportsBarsBlock(hostVersion: "1.2.1") == false)
    #expect(TelemetryAlgorithms.hostSupportsBarsBlock(hostVersion: "2026.12.5") == false)

    #expect(TelemetryAlgorithms.hostSupportsBarsBlock(hostVersion: "1.2.2") == true)
    #expect(TelemetryAlgorithms.hostSupportsBarsBlock(hostVersion: "v1.2.2") == true)
    #expect(TelemetryAlgorithms.hostSupportsBarsBlock(hostVersion: "1.2.3") == true)
    #expect(TelemetryAlgorithms.hostSupportsBarsBlock(hostVersion: "1.3.0") == true)
    #expect(TelemetryAlgorithms.hostSupportsBarsBlock(hostVersion: "2.0.0") == true)
    #expect(TelemetryAlgorithms.hostSupportsBarsBlock(hostVersion: "dev") == true)
}

@Test("Server gates bars block by hostVersion while always emitting safe sparklines")
func serverEmitsSparklinesAndGatesBarsByHostVersion() throws {
    let t0 = Date(timeIntervalSince1970: 4_000_000)

    // Case 1: Older host v1.2.1 -> sparklines present, NO `bars` block
    let oldMock = MockCollector(snapshot: makeFixtureSnapshot(now: t0))
    let oldCaptured = CapturedMessages()
    let oldServer = MacMonitorServer(collector: oldMock, writer: { oldCaptured.append($0) }, enableTimer: false)
    oldServer.handleMessageSync(["id": "h1", "method": "plugin.handshake", "params": ["hostVersion": "1.2.1"]], now: t0)
    oldServer.handleMessageSync(["id": "p1", "method": "page.render", "params": [:]], now: t0.addingTimeInterval(0.05))

    let oldPage = try #require(oldCaptured.all().first { ($0["id"] as? String) == "p1" }?["result"] as? [String: Any])
    let oldBlocks = try #require(oldPage["blocks"] as? [[String: Any]])
    #expect(oldBlocks.contains { ($0["type"] as? String) == "bars" } == false)

    // Case 2: AI Bro v1.2.2 -> sparklines present AND `page-cpu-cores` (`type: "bars"`) emitted with 12 cores
    let fixture = makeFixtureSnapshot(now: t0)
    let newMock = MockCollector(snapshot: fixture)
    let newCaptured = CapturedMessages()
    let newServer = MacMonitorServer(collector: newMock, writer: { newCaptured.append($0) }, enableTimer: false)
    newServer.handleMessageSync(["id": "h1", "method": "plugin.handshake", "params": ["hostVersion": "1.2.2"]], now: t0)
    newServer.handleMessageSync(["id": "p1", "method": "page.render", "params": [:]], now: t0.addingTimeInterval(0.05))
    newServer.handleMessageSync(["id": "pop1", "method": "popover.render", "params": [:]], now: t0.addingTimeInterval(0.06))

    let newPage = try #require(newCaptured.all().first { ($0["id"] as? String) == "p1" }?["result"] as? [String: Any])
    let newBlocks = try #require(newPage["blocks"] as? [[String: Any]])
    let barsBlock = try #require(newBlocks.first { ($0["type"] as? String) == "bars" })
    #expect(barsBlock["id"] as? String == "page-cpu-cores")
    let barItems = try #require(barsBlock["items"] as? [[String: Any]])
    #expect(barItems.count == 12)
    #expect(barItems[0]["label"] as? String == "C1")
    #expect(barItems[0]["valueText"] as? String == "42%")

    // Sparklines, optical units, badges & icons emitted on streamlined 6-card main page Bento and popover 2x2 grid
    let metricsBlock = try #require(newBlocks.first { ($0["id"] as? String) == "page-metrics" })
    #expect(metricsBlock["style"] as? String == "bento")
    let metricItems = try #require(metricsBlock["items"] as? [[String: Any]])
    #expect(metricItems.count == 6)
    let netMetric = try #require(metricItems.first { ($0["id"] as? String) == "m-net" })
    #expect(netMetric["badge"] as? String == "Wi-Fi")
    #expect((netMetric["unit"] as? String)?.isEmpty == false)
    #expect((netMetric["value"] as? String)?.hasPrefix("↓") == false)
    #expect((netMetric["sparkline"] as? [Double])?.count == 4)
    #expect((netMetric["sparklineSecondary"] as? [Double])?.count == 4)
    let cpuMetric = try #require(metricItems.first { ($0["id"] as? String) == "m-cpu" })
    #expect(cpuMetric["badge"] as? String == "53°C")
    // Dedicated `page-cpu-cores` bars block is shown, so `m-cpu` avoids duplicate inline miniBars.
    #expect(cpuMetric["miniBars"] == nil)
    #expect((cpuMetric["sparkline"] as? [Double])?.count == 4)
    let diskMetric = try #require(metricItems.first { ($0["id"] as? String) == "m-disk" })
    #expect(diskMetric["progress"] as? Double == fixture.disks.first?.usedFraction)
    #expect((diskMetric["visual"] as? [String: Any])?["form"] as? String == "segments")
    #expect(diskMetric["unit"] as? String == "TB")
    let powerMetric = try #require(metricItems.first { ($0["id"] as? String) == "m-power" })
    #expect(powerMetric["unit"] as? String == "W")
    #expect(powerMetric["badge"] as? String == "1,000 RPM")
    #expect((powerMetric["sparkline"] as? [Double])?.count == 4)

    // Streamlined main page removes redundant secondary Bento grids (`page-details-grid` / `page-disks-grid` / `page-bluetooth-grid`)
    #expect(newBlocks.first { ($0["id"] as? String) == "page-details-grid" } == nil)
    #expect(newBlocks.first { ($0["id"] as? String) == "page-disks-grid" } == nil)
    #expect(newBlocks.first { ($0["id"] as? String) == "page-bluetooth-grid" } == nil)

    // Compact lists: top processes (with smart SF Symbols + 2pt relative load tracks + anchored sort footer row) + peripherals (Bluetooth)
    let procsBlock = try #require(newBlocks.first { ($0["id"] as? String) == "page-processes" })
    let procRows = try #require(procsBlock["rows"] as? [[String: Any]])
    #expect(procRows.allSatisfy { ($0["symbol"] as? String)?.isEmpty == false })
    let procDataRows = procRows.filter { ($0["id"] as? String) != "proc-toggle-sort" && ($0["id"] as? String) != "proc-zombies" }
    #expect(!procDataRows.isEmpty)
    #expect(procDataRows.allSatisfy { ($0["progress"] as? Double) != nil && (($0["visual"] as? [String: Any])?["form"] as? String) == "track" })
    let sortFooterRow = try #require(procRows.first { ($0["id"] as? String) == "proc-toggle-sort" })
    #expect((sortFooterRow["action"] as? [String: Any])?["id"] as? String == "toggle-sort")
    let periphBlock = try #require(newBlocks.first { ($0["id"] as? String) == "page-peripherals" })
    #expect(periphBlock["type"] as? String == "list")
    #expect(periphBlock["layout"] as? String == "compact")

    // Popover: one morphing hero on top (with explicit unit), 2x2 bento grid with SF Symbols, compact process list with symbols + 2pt tracks.
    let popDoc = try #require(newCaptured.all().first { ($0["id"] as? String) == "pop1" }?["result"] as? [String: Any])
    let popBlocks = try #require(popDoc["blocks"] as? [[String: Any]])
    let popHeroes = popBlocks.filter { ($0["type"] as? String) == "hero" }
    #expect(popHeroes.count == 1)
    let popHero = try #require(popHeroes.first)
    #expect(popHero["id"] as? String == "pop-hero")
    #expect((popHero["unit"] as? String)?.isEmpty == false)
    #expect((popHero["value"] as? String)?.hasPrefix("↓") == false)
    #expect((popHero["sparkline"] as? [Double])?.count == 4)
    #expect((popHero["sparklineSecondary"] as? [Double])?.count == 4)
    let popMetrics = try #require(popBlocks.first { ($0["id"] as? String) == "pop-metrics" })
    #expect(popMetrics["style"] as? String == "bento")
    let popMetricItems = try #require(popMetrics["items"] as? [[String: Any]])
    #expect(popMetricItems.count == 4)
    #expect(popMetricItems.compactMap { $0["id"] as? String } == ["pm-cpu", "pm-mem", "pm-disk", "pm-bt"])
    let popCPU = try #require(popMetricItems.first { ($0["id"] as? String) == "pm-cpu" })
    // 弹层不再发 12 核微柱（弹层宽度下几乎等高，读不出数据），改用一条比例细轨。
    #expect(popCPU["miniBars"] == nil)
    #expect(popCPU["progress"] as? Double != nil)
    #expect(popCPU["symbol"] as? String == "cpu")
    let popDisk = try #require(popMetricItems.first { ($0["id"] as? String) == "pm-disk" })
    #expect((popDisk["visual"] as? [String: Any])?["form"] as? String == "segments")
    #expect(popDisk["unit"] as? String == "TB")
    let popBT = try #require(popMetricItems.first { ($0["id"] as? String) == "pm-bt" })
    #expect((popBT["visual"] as? [String: Any])?["form"] as? String == "track")
    #expect(popBlocks.first { ($0["id"] as? String) == "pop-bt" } == nil, "bluetooth is a card now, not a list")
    let popProcs = try #require(popBlocks.first { ($0["id"] as? String) == "pop-procs" })
    #expect(popProcs["layout"] as? String == "compact")
    let popProcRows = try #require(popProcs["rows"] as? [[String: Any]])
    #expect(popProcRows.allSatisfy { $0["subtitle"] == nil && $0["secondaryValue"] != nil && ($0["symbol"] as? String)?.isEmpty == false && ($0["progress"] as? Double) != nil })
}

@Test("Cleanup states morph one popover card in place and every emitted block keeps a legal tone/visual/unit vocabulary")
func popoverDiskCardMorphsAndVisualContract() throws {
    let t0 = Date(timeIntervalSince1970: 9_000_000)
    let snapshot = makeFixtureSnapshot(now: t0)
    let options = MonitorOptions()
    let segmentsForm = { (item: [String: Any]) in (item["visual"] as? [String: Any])?["form"] as? String }

    let runningState = OptimizationUIState(
        phase: .running(
            stepIndex: 2, totalSteps: 6, currentStep: .browserAndElectronCaches,
            progressFraction: 0.45, reclaimedBytesSoFar: 8_000_000, removedItemsSoFar: 4, startedAt: t0
        ),
        totalRuns: 1, lifetimeReclaimedBytes: 8_000_000
    )
    let finishedSummary = OptimizationSummary(
        completedAt: t0, succeededSteps: 5, totalSteps: 5, reclaimedBytes: 524_288_000,
        removedItems: 42, durationSeconds: 1.3, totalRuns: 3, lifetimeReclaimedBytes: 1_610_612_736,
        breakdowns: [], skippedRunningAppNames: [], didCompactLaunchServices: false
    )
    let finishedState = OptimizationUIState(
        phase: .finished(summary: finishedSummary, dismissed: false),
        totalRuns: 3, lifetimeReclaimedBytes: 1_610_612_736
    )

    func popoverItems(_ state: OptimizationUIState, locale: MonitorLocale = .zhHans) throws -> (blocks: [[String: Any]], items: [[String: Any]]) {
        let doc = MacMonitorPresenter.popoverDocument(
            snapshot: snapshot, options: options, locale: locale,
            optimization: state, updates: .empty, displayPower: .initial, now: t0
        )
        let blocks = try #require(doc["blocks"] as? [[String: Any]])
        let metrics = try #require(blocks.first { ($0["id"] as? String) == "pop-metrics" })
        return (blocks, try #require(metrics["items"] as? [[String: Any]]))
    }

    let idle = try popoverItems(.idle)
    let running = try popoverItems(runningState)
    let finished = try popoverItems(finishedState)

    // 1. 弹层保持 4 张 2x2 卡且 id 顺序三态完全一致 —— 宿主才能原地做数值滚动/分段填充，而不是整块重挂载
    let expectedIDs = ["pm-cpu", "pm-mem", "pm-disk", "pm-bt"]
    for (label, doc) in [("idle", idle), ("running", running), ("finished", finished)] {
        #expect(doc.items.count == 4, "\(label) should keep 4 cards")
        #expect(doc.items.compactMap { $0["id"] as? String } == expectedIDs, "\(label) card ids drifted")
    }

    // 2. 三态变形发生在顶部唯一 `pop-hero`：
    //    空闲态是下行网速 + 双对数示波线；优化进行中/刚完成时切为纯净光学 `readout`（无长进度条），
    //    且绝不额外重复渲染 `pop-opt-status`；超过 10s TTL 自动平滑回落到实时网速。
    let idleHero = try #require(idle.blocks.first { ($0["type"] as? String) == "hero" })
    let runHero = try #require(running.blocks.first { ($0["type"] as? String) == "hero" })
    let doneHero = try #require(finished.blocks.first { ($0["type"] as? String) == "hero" })
    for hero in [idleHero, runHero, doneHero] {
        #expect(hero["id"] as? String == "pop-hero")
    }
    #expect(running.blocks.contains { ($0["id"] as? String) == "pop-opt-status" } == false, "must not duplicate optimization status above morphed pop-hero")
    #expect(finished.blocks.contains { ($0["id"] as? String) == "pop-opt-status" } == false, "must not duplicate optimization status above morphed pop-hero")
    #expect(idleHero["progress"] == nil)
    #expect((idleHero["sparkline"] as? [Double])?.count ?? 0 >= 2)
    #expect((idleHero["unit"] as? String)?.isEmpty == false)
    #expect(runHero["progress"] == nil, "one-click optimization avoids long progress bar line")
    #expect(segmentsForm(runHero) == "readout")
    #expect(runHero["unit"] as? String == "MB")
    #expect(runHero["tone"] as? String == "accent")
    #expect(doneHero["progress"] == nil)
    #expect(doneHero["tone"] as? String == "success")
    #expect(segmentsForm(doneHero) == "readout")
    #expect(doneHero["unit"] as? String == "MB")

    // 超过 10s TTL 后 `pop-hero` 必须自动回落到实时网速，绝不卡死在“优化完成”态
    let expiredDoc = MacMonitorPresenter.popoverDocument(
        snapshot: snapshot, options: options, locale: .zhHans,
        optimization: finishedState, updates: .empty, displayPower: .initial,
        now: t0.addingTimeInterval(12.0)
    )
    let expiredBlocks = try #require(expiredDoc["blocks"] as? [[String: Any]])
    let expiredHero = try #require(expiredBlocks.first { ($0["id"] as? String) == "pop-hero" })
    #expect((expiredHero["sparkline"] as? [Double])?.count ?? 0 >= 2)
    #expect(expiredHero["tone"] as? String == "accent")

    // 更新进行中时同样只保留唯一 `pop-hero`（严格 heroCount == 1，不与 pop-update-status 撞车）
    let updatingPopDoc = MacMonitorPresenter.popoverDocument(
        snapshot: snapshot, options: options, locale: .zhHans,
        optimization: .idle,
        updates: EnvironmentUpdateUIState(
            phase: .updating(stepIndex: 1, totalSteps: 2, currentName: "Cursor", progressFraction: 0.4, updatedSoFar: 0, wasSilent: false),
            items: [],
            lastCheckedAt: t0
        ),
        displayPower: .initial, now: t0
    )
    let updatingPopBlocks = try #require(updatingPopDoc["blocks"] as? [[String: Any]])
    let updatingPopHeroes = updatingPopBlocks.filter { ($0["type"] as? String) == "hero" }
    #expect(updatingPopHeroes.count == 1)
    #expect(updatingPopHeroes.first?["id"] as? String == "pop-hero")
    #expect(updatingPopHeroes.first?["unit"] as? String == "%")

    // 磁盘卡在三态里形态恒定（16 段电平），只有数值随采样变化。
    for (label, doc) in [("idle", idle), ("running", running), ("finished", finished)] {
        let disk = try #require(doc.items.first { ($0["id"] as? String) == "pm-disk" })
        #expect(segmentsForm(disk) == "segments", "\(label) disk card lost its segments form")
        #expect((disk["visual"] as? [String: Any])?["segments"] as? Int == 16)
    }

    // 3. 视觉契约：tone 只用 5 个合法语义值、visual.form 只出现在白名单内、unit <= 12 字符、每文档 primary <= 1
    let legalTones: Set<String> = ["neutral", "accent", "success", "warning", "critical"]
    let legalForms: Set<String> = ["track", "segments", "ring", "readout"]
    let pageDoc = MacMonitorPresenter.pageDocument(
        snapshot: snapshot, options: options, locale: .zhHans,
        optimization: runningState, updates: .empty, displayPower: .initial,
        updatesExpanded: false, now: t0
    )
    let pageBlocks = try #require(pageDoc["blocks"] as? [[String: Any]])

    for (label, blocks) in [("popover", running.blocks), ("page", pageBlocks)] {
        var primaryCount = 0
        var heroCount = 0
        func inspect(_ item: [String: Any]) {
            if let tone = item["tone"] as? String {
                #expect(legalTones.contains(tone), "\(label) emitted illegal tone \(tone)")
            }
            if let badgeTone = item["badgeTone"] as? String {
                #expect(legalTones.contains(badgeTone), "\(label) emitted illegal badgeTone \(badgeTone)")
            }
            if let form = (item["visual"] as? [String: Any])?["form"] as? String {
                #expect(legalForms.contains(form), "\(label) emitted illegal visual.form \(form)")
            }
            if let unit = item["unit"] as? String {
                #expect(unit.count <= 12, "\(label) unit too long: \(unit)")
            }
            if (item["style"] as? String) == "primary" { primaryCount += 1 }
        }
        for block in blocks {
            if (block["type"] as? String) == "hero" { heroCount += 1 }
            if let tone = block["tone"] as? String {
                #expect(legalTones.contains(tone), "\(label) block emitted illegal tone \(tone)")
            }
            for key in ["items", "rows"] {
                for item in (block[key] as? [[String: Any]]) ?? [] { inspect(item) }
            }
            if let action = block["action"] as? [String: Any] { inspect(action) }
            inspect(block)
        }
        #expect(primaryCount <= 1, "\(label) emitted \(primaryCount) primary actions")
        #expect(heroCount <= 1, "\(label) emitted \(heroCount) hero blocks")
    }

    // 4. 页面磁盘卡同样声明分段形态，且显式单位可被光学拆分
    let pageMetrics = try #require(pageBlocks.first { ($0["id"] as? String) == "page-metrics" })
    let pageItems = try #require(pageMetrics["items"] as? [[String: Any]])
    let pageDisk = try #require(pageItems.first { ($0["id"] as? String) == "m-disk" })
    #expect(segmentsForm(pageDisk) == "segments")
    let pageCPU = try #require(pageItems.first { ($0["id"] as? String) == "m-cpu" })
    #expect(pageCPU["unit"] as? String == "%")
}

// MARK: - App Grouping, CJK BLE Battery & Friendly Network Port Tests

@Test("Processes inside nested .app helpers and spaced paths aggregate cleanly under outermost app name")
func appBundleProcessAggregation() {
    let psSample = """
      10     1 S     5.0  1.0  200000 /Applications/Antigravity.app/Contents/MacOS/Antigravity
      11    10 R    18.4  5.0 1500000 /Applications/Antigravity.app/Contents/Frameworks/Antigravity Helper (Renderer).app/Contents/MacOS/Antigravity Helper (Renderer)
      12    10 S     4.0  2.0  500000 /Applications/Antigravity.app/Contents/Frameworks/Antigravity Helper (GPU).app/Contents/MacOS/Antigravity Helper (GPU)
      15     1 S     8.2  1.4  229472 /Applications/Google Chrome.app/Contents/MacOS/Google Chrome
      16    15 R    34.6  3.0  501120 /Applications/Google Chrome.app/Contents/Frameworks/Google Chrome Framework.framework/Versions/158.0.8127.108/Helpers/Google Chrome Helper (Aperitif Renderer).app/Contents/MacOS/Google Chrome Helper (Aperitif Renderer)
      17     1 S     2.5  0.8  170000 /Applications/AI Pro.app/Contents/MacOS/AIBro
      20     1 R    30.0  4.0  900000 /System/Library/PrivateFrameworks/SkyLight.framework/Resources/WindowServer
    """
    let parsed = TelemetryAlgorithms.parseProcessTable(psSample, selfPID: 9999)
    #expect(parsed.count == 7)

    let byCPU = TelemetryAlgorithms.aggregateProcessesByApp(parsed, sortBy: "cpu", limit: 5)
    #expect(byCPU.count == 4)
    #expect(byCPU[0].name == "Google Chrome")
    #expect(byCPU[0].processCount == 2)
    #expect(abs(byCPU[0].cpuPercent - 42.8) < 0.01)
    #expect(byCPU[1].name == "WindowServer")
    #expect(byCPU[2].name == "Antigravity")
    #expect(byCPU[2].processCount == 3)
    #expect(abs(byCPU[2].cpuPercent - 27.4) < 0.01)
    #expect(byCPU[2].rssBytes == 2_200_000 * 1024)
    #expect(byCPU[3].name == "AI Pro")

    let byMem = TelemetryAlgorithms.aggregateProcessesByApp(parsed, sortBy: "memory", limit: 5)
    #expect(byMem[0].name == "Antigravity")

    // Basename helper fallback when no .app/ path is present
    #expect(TelemetryAlgorithms.extractAppBundleName(fromCommand: "Antigravity Helper (Renderer)") == "Antigravity")
    #expect(TelemetryAlgorithms.extractAppBundleName(fromCommand: "Google Chrome Helper") == "Google Chrome")
    #expect(TelemetryAlgorithms.extractAppBundleName(fromCommand: "/usr/sbin/bluetoothd") == nil)
}

@Test("pmset accps detailed parser preserves unnamed CJK BLE accessory batteries while skipping InternalBattery")
func pmsetDetailedPreservesUnnamedBLE() {
    let sample = """
    Now drawing from 'AC Power'
     -InternalBattery-0 (id=1234)\t95%; charging
     -Mi DMMS2 (id=53811168)\t79%; 
     -Bluetooth Keyboard (id=53811169)\t84%; 
     - (id=53810058)\t87%; discharging present: true
    """
    let parsed = TelemetryAlgorithms.parsePmsetAccpsDetailed(sample)
    #expect(parsed.named["Mi DMMS2"] == 79)
    #expect(parsed.named["Bluetooth Keyboard"] == 84)
    #expect(parsed.named["InternalBattery-0"] == nil)
    #expect(parsed.unnamed == [87])
}

@Test("Network port display names localize cleanly")
func networkPortDisplayNames() {
    #expect(TelemetryAlgorithms.localizeNetworkPortName("Wi-Fi", bsdName: "en1", isTunnel: false) == "Wi-Fi")
    #expect(TelemetryAlgorithms.localizeNetworkPortName("Ethernet", bsdName: "en0", isTunnel: false) == "以太网")
    #expect(TelemetryAlgorithms.localizeNetworkPortName(nil, bsdName: "utun4", isTunnel: true) == "VPN")
}

@Test("App Management TCC denial detection recognizes EPERM and Cocoa write permission errors under /Applications")
func appManagementPermissionDeniedDetection() {
    let appURL = URL(fileURLWithPath: "/Applications/Cursor.app", isDirectory: true)
    let tempURL = URL(fileURLWithPath: "/tmp/Cursor.app", isDirectory: true)
    let posixEperm = NSError(domain: NSPOSIXErrorDomain, code: Int(EPERM))
    let cocoaNoPerm = NSError(domain: NSCocoaErrorDomain, code: NSFileWriteNoPermissionError)
    let wrapped = NSError(domain: NSCocoaErrorDomain, code: NSFileWriteUnknownError, userInfo: [NSUnderlyingErrorKey: posixEperm])
    let enoent = NSError(domain: NSPOSIXErrorDomain, code: Int(ENOENT))

    #expect(AtomicAppBundleInstaller.isAppManagementPermissionDenied(posixEperm, targetAppURL: appURL))
    #expect(AtomicAppBundleInstaller.isAppManagementPermissionDenied(cocoaNoPerm, targetAppURL: appURL))
    #expect(AtomicAppBundleInstaller.isAppManagementPermissionDenied(wrapped, targetAppURL: appURL))
    #expect(!AtomicAppBundleInstaller.isAppManagementPermissionDenied(enoent, targetAppURL: appURL))
    #expect(!AtomicAppBundleInstaller.isAppManagementPermissionDenied(posixEperm, targetAppURL: tempURL))
}

@Test("Invalid model sizes cannot become huge unsigned memory values")
func ollamaTelemetryRequiresMeasuredMemory() {
    let data = Data(#"{"models":[{"name":"example","size":-1,"size_vram":-2},{"name":"tiny","size":true,"size_vram":8}]}"#.utf8)
    let models = TelemetryAlgorithms.parseOllamaPSResponse(data)
    #expect(models.first { $0.name == "example" }?.sizeBytes == 0)
    #expect(models.first { $0.name == "example" }?.vramBytes == 0)
    #expect(models.first { $0.name == "tiny" }?.sizeBytes == 0)
    #expect(models.first { $0.name == "tiny" }?.vramBytes == 8)
}

@Test("Model release must be observed, and earlier reads cannot overwrite newer state")
func modelReleaseRequiresFreshInventory() throws {
    let present = Data(#"{"models":[{"name":"small"}]}"#.utf8)
    let gone = Data(#"{"models":[]}"#.utf8)
    for after in [present, Data("{}".utf8), nil, Data(#"{"models":[{}]}"#.utf8), gone] {
        var reads: [Data?] = [present, after]
        var sent = [String]()
        let result = ProcessAndMCPAnalyzer.unloadVerified(["small", "small"],
            read: { reads.removeFirst() }, stop: { sent.append($0); return true })
        #expect(sent == ["small"])
        #expect(result.unloadedCount == (after == gone ? 1 : 0))
    }
    let stale = ProcessAndMCPAnalyzer.unloadVerified(["unknown"], read: { present },
        stop: { _ in Issue.record("Stale model was stopped"); return true })
    #expect(stale.failedNames == ["unknown"])
    let invalid = URLRequest(url: try #require(URL(string: "https://example.invalid/api/ps")))
    #expect(LocalRuntimeRequest.send(invalid, seconds: 0.1) == nil)
    var state = ModelProbeState()
    let initial = state.start(force: false)
    let first = try #require(initial)
    let duplicate = state.start(force: false)
    #expect(duplicate == nil)
    state = ModelProbeState()
    let replacement = state.start(force: false)
    let next = try #require(replacement)
    let staleAccepted = state.finish(first)
    let freshAccepted = state.finish(next)
    let throttled = state.start(force: false)
    #expect(!staleAccepted)
    #expect(freshAccepted)
    #expect(throttled == nil)
}

@Test func distinctApplicationPathsCannotStealTheTopSpot() throws {
    let text = """
    41 1 S 4.0 0.1 16384 /Applications/A/Editor.app/Contents/MacOS/Editor
    42 1 S 5.0 0.2 16384 /Applications/B/Editor.app/Contents/MacOS/Editor
    43 1 S 7.0 0.1 25600 /Applications/Console.app/Contents/MacOS/Console
    44 1 S 2.0 0.1 4096 /Applications/A/Editor.app/Contents/Frameworks/Helper.app/Contents/MacOS/Helper
    """
    let samples = TelemetryAlgorithms.parseProcessTable(text,selfPID:9999)
    for sort in ["cpu","memory"] {
        let rows = TelemetryAlgorithms.aggregateProcessesByApp(samples,sortBy:sort,limit:5)
        #expect(rows.map(\.name) == ["Console","Editor","Editor"])
        let ids = rows.map { MacMonitorPresenter.stableProcessRowID(prefix:"proc",proc:$0) }
        #expect(Set(ids).count == 3)
        #expect(ids.allSatisfy { !$0.contains("/") })
        #expect(rows.map(\.processCount) == [1,2,1])
        #expect(rows.map(\.cpuPercent) == [7,6,5])
        #expect(rows.map { $0.rssBytes / 1_048_576 } == [25,20,16])
        #expect(TelemetryAlgorithms.aggregateProcessesByApp(samples,sortBy:sort,limit:1).first?.name == "Console")
    }
}
