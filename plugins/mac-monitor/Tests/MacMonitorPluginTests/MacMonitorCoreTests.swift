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

private final class MockCollector: TelemetryCollecting, @unchecked Sendable {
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
            return snapshotTemplate.topProcesses
        }
    }
}

private func makeFixtureSnapshot(now: Date = .now) -> MacSystemSnapshot {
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
        topProcesses: [
            ProcessSnapshot(pid: 101, ppid: 1, state: "S", name: "WindowServer", cpuPercent: 18.2, memoryPercent: 3.1, rssBytes: 536_870_912),
        ],
        processCollectedAt: now,
        processAlerts: [],
        zombieCount: 0,
        zombieParents: [],
        history: TelemetryHistorySnapshot(
            netRx: [0.10, 0.45, 0.80, 0.62],
            netTx: [0.05, 0.12, 0.18, 0.14],
            cpu: [0.15, 0.20, 0.30, 0.24],
            gpu: [0.05, 0.10, 0.12, 0.08],
            diskRead: [0.20, 0.65, 0.40, 0.30],
            diskWrite: [0.05, 0.15, 0.10, 0.08],
            powerWatts: [0.18, 0.22, 0.20, 0.19]
        )
    )
}

private final class CapturedMessages: @unchecked Sendable {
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
    #expect(jsonText.contains("代理 SOCKS"))
    #expect(jsonText.contains("127.0.0.1:17890"))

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
    #expect(obj["version"] as? String == "2.1.1")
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

    // Sparklines, badges & icons emitted on main page metrics, details grid, and popover 2x2 bento grid
    let metricsBlock = try #require(newBlocks.first { ($0["id"] as? String) == "page-metrics" })
    #expect(metricsBlock["style"] as? String == "bento")
    let metricItems = try #require(metricsBlock["items"] as? [[String: Any]])
    #expect(metricItems.count == 6)
    let netMetric = try #require(metricItems.first { ($0["id"] as? String) == "m-net" })
    #expect(netMetric["badge"] as? String == "Wi-Fi")
    #expect((netMetric["sparkline"] as? [Double])?.count == 4)
    #expect((netMetric["sparklineSecondary"] as? [Double])?.count == 4)
    let cpuMetric = try #require(metricItems.first { ($0["id"] as? String) == "m-cpu" })
    #expect(cpuMetric["badge"] as? String == "53°C")
    // Dedicated `page-cpu-cores` bars block is shown, so `m-cpu` avoids duplicate inline miniBars.
    #expect(cpuMetric["miniBars"] == nil)
    #expect((cpuMetric["sparkline"] as? [Double])?.count == 4)
    let diskMetric = try #require(metricItems.first { ($0["id"] as? String) == "m-disk" })
    #expect(diskMetric["progress"] as? Double == fixture.disks.first?.freeFraction)
    let fanMetric = try #require(metricItems.first { ($0["id"] as? String) == "m-fan" })
    #expect(fanMetric["value"] as? String == "1,000 RPM")
    #expect(fanMetric["badge"] as? String == "20%")

    // Details grid (3x2 small cards) includes Disk I/O dual sparkline and desktop power sparkline
    let detailsGrid = try #require(newBlocks.first { ($0["id"] as? String) == "page-details-grid" })
    #expect(detailsGrid["type"] as? String == "metrics")
    let detailItems = try #require(detailsGrid["items"] as? [[String: Any]])
    #expect(detailItems.count == 6)
    let diskIOCard = try #require(detailItems.first { ($0["id"] as? String) == "d-disk-io" })
    #expect((diskIOCard["sparkline"] as? [Double])?.count == 4)
    #expect((diskIOCard["sparklineSecondary"] as? [Double])?.count == 4)
    let powerCard = try #require(detailItems.first { ($0["id"] as? String) == "d-power-thermal" })
    #expect((powerCard["sparkline"] as? [Double])?.count == 4)

    // Bluetooth renders as multi-column small-card grid, not a full-width list
    let btGrid = try #require(newBlocks.first { ($0["id"] as? String) == "page-bluetooth-grid" })
    #expect(btGrid["type"] as? String == "metrics")

    // Only one compact list (top processes) and zero full-width progress bars on process rows
    let listBlocks = newBlocks.filter { ($0["type"] as? String) == "list" }
    #expect(listBlocks.count == 1)
    #expect(listBlocks[0]["id"] as? String == "page-processes")
    let procRows = try #require(listBlocks[0]["rows"] as? [[String: Any]])
    #expect(procRows.allSatisfy { $0["progress"] == nil })

    // Popover uses crisp 2x2 small-card bento grid (<= 4 cards, no full-width hero strip) + compact bluetooth & process rows
    let popDoc = try #require(newCaptured.all().first { ($0["id"] as? String) == "pop1" }?["result"] as? [String: Any])
    let popBlocks = try #require(popDoc["blocks"] as? [[String: Any]])
    #expect(popBlocks.contains { ($0["type"] as? String) == "hero" } == false)
    let popMetrics = try #require(popBlocks.first { ($0["id"] as? String) == "pop-metrics" })
    #expect(popMetrics["style"] as? String == "bento")
    let popMetricItems = try #require(popMetrics["items"] as? [[String: Any]])
    #expect(popMetricItems.count == 4)
    let popNet = try #require(popMetricItems.first { ($0["id"] as? String) == "pm-net" })
    #expect(popNet["badge"] as? String == "Wi-Fi")
    #expect((popNet["sparkline"] as? [Double])?.count == 4)
    #expect((popNet["sparklineSecondary"] as? [Double])?.count == 4)
    let popCPU = try #require(popMetricItems.first { ($0["id"] as? String) == "pm-cpu" })
    #expect((popCPU["miniBars"] as? [Double])?.count == 12)
    let popBT = try #require(popBlocks.first { ($0["id"] as? String) == "pop-bt" })
    #expect(popBT["layout"] as? String == "compact")
    let popProcs = try #require(popBlocks.first { ($0["id"] as? String) == "pop-procs" })
    #expect(popProcs["layout"] as? String == "compact")
    let popProcRows = try #require(popProcs["rows"] as? [[String: Any]])
    #expect(popProcRows.allSatisfy { $0["subtitle"] == nil && $0["secondaryValue"] != nil })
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

// MARK: - Silent One-Click Optimization, Safety Guardrails & Bilingual Tests

private final class MockOptimizationRunner: OptimizationCommandRunning, @unchecked Sendable {
    private let lock = NSLock()
    var calls: [(executable: String, arguments: [String])] = []
    var shouldSucceed: @Sendable (String, [String]) -> Bool = { _, _ in true }

    func runCommand(executable: String, arguments: [String], timeoutSeconds: Double) -> Bool {
        lock.withLock {
            calls.append((executable, arguments))
        }
        return shouldSucceed(executable, arguments)
    }

    func recordedCalls() -> [(executable: String, arguments: [String])] {
        lock.withLock { calls }
    }
}

private struct MockRunningAppsProvider: RunningAppBundleProviding {
    let ids: Set<String>?
    func activeBundleIdentifiers() -> Set<String>? { ids }
}

private func makeIsolatedTempDir(_ name: String) throws -> URL {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("mac-monitor-tests-\(name)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

@Test("SafeDirectorySweeper respects age cutoffs, active apps, extension whitelist, and blocks symlink escapes")
func safeDirectorySweeperGuardrails() throws {
    let root = try makeIsolatedTempDir("sweeper")
    defer { try? FileManager.default.removeItem(at: root) }

    let savedDir = root.appendingPathComponent("Saved Application State", isDirectory: true)
    let diagDir = root.appendingPathComponent("DiagnosticReports", isDirectory: true)
    let outsideDir = root.appendingPathComponent("OutsideSecret", isDirectory: true)
    let fm = FileManager.default
    try fm.createDirectory(at: savedDir, withIntermediateDirectories: true)
    try fm.createDirectory(at: diagDir, withIntermediateDirectories: true)
    try fm.createDirectory(at: outsideDir, withIntermediateDirectories: true)

    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let oldDate = now.addingTimeInterval(-45 * 86_400)
    let recentDate = now.addingTimeInterval(-5 * 86_400)

    // 1. Stale inactive .savedState -> MUST be planned & removed
    let staleApp = savedDir.appendingPathComponent("com.example.stale.savedState", isDirectory: true)
    try fm.createDirectory(at: staleApp, withIntermediateDirectories: true)
    try Data(repeating: 0x41, count: 4096).write(to: staleApp.appendingPathComponent("windows.plist"))
    try fm.setAttributes([.modificationDate: oldDate], ofItemAtPath: staleApp.path)

    // 2. Old .savedState belonging to currently running app -> MUST be preserved
    let runningApp = savedDir.appendingPathComponent("com.example.active.savedState", isDirectory: true)
    try fm.createDirectory(at: runningApp, withIntermediateDirectories: true)
    try Data(repeating: 0x42, count: 2048).write(to: runningApp.appendingPathComponent("windows.plist"))
    try fm.setAttributes([.modificationDate: oldDate], ofItemAtPath: runningApp.path)

    // 3. Recent inactive .savedState -> MUST be preserved
    let freshApp = savedDir.appendingPathComponent("com.example.recent.savedState", isDirectory: true)
    try fm.createDirectory(at: freshApp, withIntermediateDirectories: true)
    try fm.setAttributes([.modificationDate: recentDate], ofItemAtPath: freshApp.path)

    // 4. Symlink pointing outside base dir -> MUST NEVER be followed or removed
    let secretFile = outsideDir.appendingPathComponent("important.txt")
    try Data("keep".utf8).write(to: secretFile)
    let escapeLink = savedDir.appendingPathComponent("com.evil.escape.savedState")
    try fm.createSymbolicLink(at: escapeLink, withDestinationURL: outsideDir)

    let savedPlan = SafeDirectorySweeper.planSavedStateCleanup(
        baseDirectory: savedDir,
        now: now,
        minAgeDays: 30,
        runningBundleIDs: ["com.example.active"]
    )
    #expect(savedPlan.targets.count == 1)
    #expect(savedPlan.targets[0].url.lastPathComponent == "com.example.stale.savedState")
    #expect(savedPlan.totalBytes == 4096)

    let savedResult = SafeDirectorySweeper.execute(plan: savedPlan, allowedBaseDirectory: savedDir)
    #expect(savedResult.removedCount == 1)
    #expect(savedResult.reclaimedBytes == 4096)
    #expect(!fm.fileExists(atPath: staleApp.path))
    #expect(fm.fileExists(atPath: runningApp.path))
    #expect(fm.fileExists(atPath: freshApp.path))
    #expect(fm.fileExists(atPath: secretFile.path))

    // Diagnostic reports tests
    let oldIPS = diagDir.appendingPathComponent("app-2026-01-01.ips")
    let recentCrash = diagDir.appendingPathComponent("app-recent.crash")
    let unrelatedTxt = diagDir.appendingPathComponent("notes.txt")
    try Data(repeating: 0x55, count: 3072).write(to: oldIPS)
    try Data(repeating: 0x56, count: 1024).write(to: recentCrash)
    try Data(repeating: 0x57, count: 1024).write(to: unrelatedTxt)
    try fm.setAttributes([.modificationDate: oldDate], ofItemAtPath: oldIPS.path)
    try fm.setAttributes([.modificationDate: recentDate], ofItemAtPath: recentCrash.path)
    try fm.setAttributes([.modificationDate: oldDate], ofItemAtPath: unrelatedTxt.path)

    let diagPlan = SafeDirectorySweeper.planDiagnosticReportsCleanup(baseDirectory: diagDir, now: now, minAgeDays: 14)
    #expect(diagPlan.targets.count == 1)
    #expect(diagPlan.targets[0].url.lastPathComponent == "app-2026-01-01.ips")

    let diagResult = SafeDirectorySweeper.execute(plan: diagPlan, allowedBaseDirectory: diagDir)
    #expect(diagResult.removedCount == 1)
    #expect(diagResult.reclaimedBytes == 3072)
    #expect(!fm.fileExists(atPath: oldIPS.path))
    #expect(fm.fileExists(atPath: recentCrash.path))
    #expect(fm.fileExists(atPath: unrelatedTxt.path))
}

@Test("Browser, Electron, and dev cache sweepers reclaim stateless caches while strictly preserving logins, active writes, and recent DerivedData")
func deepCacheSweepersProtectUserData() throws {
    let fakeHome = try makeIsolatedTempDir("deep-caches")
    defer { try? FileManager.default.removeItem(at: fakeHome) }
    let fm = FileManager.default
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let oldTime = now.addingTimeInterval(-3600) // 1 hour ago (> 60s grace)
    let veryOldTime = now.addingTimeInterval(-25 * 86_400) // 25 days ago
    let recentWriteTime = now.addingTimeInterval(-10) // 10s ago (< 60s grace -> MUST skip)

    // 1. Chrome Cache + Code Cache (under ~/Library/Caches/Google/Chrome/Default)
    let chromeCacheData = fakeHome.appendingPathComponent("Library/Caches/Google/Chrome/Default/Cache/Cache_Data", isDirectory: true)
    try fm.createDirectory(at: chromeCacheData, withIntermediateDirectories: true)
    let oldBlob = chromeCacheData.appendingPathComponent("f_00001")
    let activeBlob = chromeCacheData.appendingPathComponent("f_active")
    try Data(repeating: 0xAA, count: 16_384).write(to: oldBlob)
    try Data(repeating: 0xBB, count: 4_096).write(to: activeBlob)
    try fm.setAttributes([.modificationDate: oldTime], ofItemAtPath: oldBlob.path)
    try fm.setAttributes([.modificationDate: recentWriteTime], ofItemAtPath: activeBlob.path)

    // 2. Electron app (Cursor) with GPUCache AND sensitive Cookies + Local Storage (MUST NEVER touch logins!)
    let cursorDir = fakeHome.appendingPathComponent("Library/Application Support/Cursor", isDirectory: true)
    let cursorGPU = cursorDir.appendingPathComponent("GPUCache", isDirectory: true)
    let cursorStorage = cursorDir.appendingPathComponent("Local Storage", isDirectory: true)
    try fm.createDirectory(at: cursorGPU, withIntermediateDirectories: true)
    try fm.createDirectory(at: cursorStorage, withIntermediateDirectories: true)
    let gpuEntry = cursorGPU.appendingPathComponent("data_0")
    let cookiesFile = cursorDir.appendingPathComponent("Cookies")
    let localStorageFile = cursorStorage.appendingPathComponent("auth.ldb")
    try Data(repeating: 0xCC, count: 8_192).write(to: gpuEntry)
    try Data("session-cookie".utf8).write(to: cookiesFile)
    try Data("auth-token".utf8).write(to: localStorageFile)
    try fm.setAttributes([.modificationDate: oldTime], ofItemAtPath: gpuEntry.path)
    try fm.setAttributes([.modificationDate: oldTime], ofItemAtPath: cookiesFile.path)
    try fm.setAttributes([.modificationDate: oldTime], ofItemAtPath: localStorageFile.path)

    let browserPlan = SafeDirectorySweeper.planBrowserAndElectronCacheCleanup(homeDirectory: fakeHome, now: now)
    let browserRes = SafeDirectorySweeper.execute(plan: browserPlan)
    #expect(browserRes.removedCount == 2)
    #expect(browserRes.reclaimedBytes == 16_384 + 8_192)
    // Leaf cache dirs kept intact, active write & logins untouched!
    #expect(fm.fileExists(atPath: chromeCacheData.path))
    #expect(fm.fileExists(atPath: cursorGPU.path))
    #expect(!fm.fileExists(atPath: oldBlob.path))
    #expect(fm.fileExists(atPath: activeBlob.path))
    #expect(!fm.fileExists(atPath: gpuEntry.path))
    #expect(fm.fileExists(atPath: cookiesFile.path))
    #expect(fm.fileExists(atPath: localStorageFile.path))

    // 3. Developer caches: Homebrew + DerivedData (stale vs active)
    let brewDir = fakeHome.appendingPathComponent("Library/Caches/Homebrew", isDirectory: true)
    let staleDD = fakeHome.appendingPathComponent("Library/Developer/Xcode/DerivedData/OldApp-abc", isDirectory: true)
    let activeDD = fakeHome.appendingPathComponent("Library/Developer/Xcode/DerivedData/ActiveApp-xyz", isDirectory: true)
    try fm.createDirectory(at: brewDir, withIntermediateDirectories: true)
    try fm.createDirectory(at: staleDD, withIntermediateDirectories: true)
    try fm.createDirectory(at: activeDD, withIntermediateDirectories: true)
    let bottle = brewDir.appendingPathComponent("foo.bottle.tar.gz")
    try Data(repeating: 0xDD, count: 32_768).write(to: bottle)
    try Data(repeating: 0xEE, count: 12_288).write(to: staleDD.appendingPathComponent("Build.o"))
    try Data(repeating: 0xFF, count: 12_288).write(to: activeDD.appendingPathComponent("Build.o"))
    try fm.setAttributes([.modificationDate: oldTime], ofItemAtPath: bottle.path)
    try fm.setAttributes([.modificationDate: veryOldTime], ofItemAtPath: staleDD.path)
    try fm.setAttributes([.modificationDate: oldTime], ofItemAtPath: activeDD.path)

    let devPlan = SafeDirectorySweeper.planDeveloperToolCacheCleanup(homeDirectory: fakeHome, now: now, derivedDataMinAgeDays: 14)
    let devRes = SafeDirectorySweeper.execute(plan: devPlan)
    #expect(devRes.removedCount == 2)
    #expect(devRes.reclaimedBytes == 32_768 + 12_288)
    #expect(!fm.fileExists(atPath: bottle.path))
    #expect(!fm.fileExists(atPath: staleDD.path))
    #expect(fm.fileExists(atPath: activeDD.path))
}

@Test("SystemOptimizationCoordinator runs fixed 6-step passwordless pipeline with live progress, persists history, and enforces cooldown")
func optimizationCoordinatorPipelineAndPersistence() throws {
    let root = try makeIsolatedTempDir("coord")
    defer { try? FileManager.default.removeItem(at: root) }

    let fakeHome = root.appendingPathComponent("Home", isDirectory: true)
    let brewDir = fakeHome.appendingPathComponent("Library/Caches/Homebrew", isDirectory: true)
    let savedDir = fakeHome.appendingPathComponent("Library/Saved Application State", isDirectory: true)
    let diagDir = fakeHome.appendingPathComponent("Library/Logs/DiagnosticReports", isDirectory: true)
    let logsDir = fakeHome.appendingPathComponent("Library/Logs", isDirectory: true)
    let dataDir = root.appendingPathComponent("PluginData", isDirectory: true)
    try FileManager.default.createDirectory(at: brewDir, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: savedDir, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: diagDir, withIntermediateDirectories: true)

    let oldBottle = brewDir.appendingPathComponent("demo.bottle.tar.gz")
    let oldIPS = diagDir.appendingPathComponent("stale.ips")
    try Data(repeating: 0x22, count: 65_536).write(to: oldBottle)
    try Data(repeating: 0x33, count: 8_192).write(to: oldIPS)
    try FileManager.default.setAttributes(
        [.modificationDate: Date.now.addingTimeInterval(-30 * 86_400)],
        ofItemAtPath: oldBottle.path
    )
    try FileManager.default.setAttributes(
        [.modificationDate: Date.now.addingTimeInterval(-30 * 86_400)],
        ofItemAtPath: oldIPS.path
    )

    let runner = MockOptimizationRunner()
    let coordinator = SystemOptimizationCoordinator(
        commandRunner: runner,
        runningAppsProvider: MockRunningAppsProvider(ids: ["com.apple.finder"]),
        homeDirectory: fakeHome,
        savedStateDirectory: savedDir,
        diagnosticReportsDirectory: diagDir,
        userLogsDirectory: logsDir,
        cooldownSeconds: 10.0,
        minStepDurationSeconds: 0
    )
    coordinator.configureDataDirectory(dataDir.path)

    let done = DispatchSemaphore(value: 0)
    final class SummaryBox: @unchecked Sendable {
        let lock = NSLock()
        var summary: OptimizationSummary?
        var observedFractions: [Double] = []
    }
    let box = SummaryBox()

    let start = coordinator.startIfEligible(
        now: .now,
        locale: .zhHans,
        onStateChange: { state in
            box.lock.withLock {
                if case let .running(_, _, _, frac, _, _, _) = state.phase {
                    box.observedFractions.append(frac)
                }
            }
        },
        onCompleted: { summary in
            box.lock.withLock { box.summary = summary }
            done.signal()
        }
    )
    #expect(start == .started)
    #expect(done.wait(timeout: .now() + 5.0) == .success)

    let summary = try #require(box.lock.withLock { box.summary })
    #expect(summary.succeededSteps == 6)
    #expect(summary.totalSteps == 6)
    #expect(summary.reclaimedBytes == 65_536 + 8_192)
    #expect(summary.totalRuns == 1)
    let fractions = box.lock.withLock { box.observedFractions }
    #expect(fractions.count >= 5)
    #expect((fractions.last ?? 0) > (fractions.first ?? 1))

    // Strictly passwordless: ZERO osascript, sudo, purge, or killall calls!
    let calls = runner.recordedCalls()
    #expect(calls.count == 4)
    #expect(calls[0].executable == "/usr/bin/dscacheutil" && calls[0].arguments == ["-flushcache"])
    #expect(calls[1].executable == "/usr/bin/qlmanage" && calls[1].arguments == ["-r"])
    #expect(calls[2].executable == "/usr/bin/qlmanage" && calls[2].arguments == ["-r", "cache"])
    #expect(calls[3].executable.hasSuffix("/lsregister") && calls[3].arguments == ["-gc"])
    #expect(calls.allSatisfy {
        !$0.executable.contains("osascript") &&
        !$0.executable.contains("sudo") &&
        !$0.executable.contains("purge") &&
        !$0.executable.contains("killall")
    })

    // Cooldown prevents immediate double-tap
    let second = coordinator.startIfEligible(now: .now, locale: .zhHans, onStateChange: { _ in }, onCompleted: { _ in })
    if case .coolingDown = second {
        #expect(true)
    } else {
        Issue.record("Expected coolingDown, got \(second)")
    }

    // History persists across coordinator restart
    let reloadedStore = OptimizationHistoryStore(dataDirectory: dataDir)
    #expect(reloadedStore.currentRecord().totalRuns == 1)
    #expect(reloadedStore.currentRecord().lifetimeReclaimedBytes == 65_536 + 8_192)
}

@Test("SystemOptimizationCoordinator fails closed on saved states when running app inspection fails")
func optimizationCoordinatorFailsClosed() throws {
    let root = try makeIsolatedTempDir("failclosed")
    defer { try? FileManager.default.removeItem(at: root) }

    let fakeHome = root.appendingPathComponent("Home", isDirectory: true)
    let savedDir = fakeHome.appendingPathComponent("Library/Saved Application State", isDirectory: true)
    let diagDir = fakeHome.appendingPathComponent("Library/Logs/DiagnosticReports", isDirectory: true)
    let logsDir = fakeHome.appendingPathComponent("Library/Logs", isDirectory: true)
    try FileManager.default.createDirectory(at: savedDir, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: diagDir, withIntermediateDirectories: true)

    let stale = savedDir.appendingPathComponent("com.example.old.savedState", isDirectory: true)
    try FileManager.default.createDirectory(at: stale, withIntermediateDirectories: true)
    try FileManager.default.setAttributes(
        [.modificationDate: Date.now.addingTimeInterval(-60 * 86_400)],
        ofItemAtPath: stale.path
    )

    let coordinator = SystemOptimizationCoordinator(
        commandRunner: MockOptimizationRunner(),
        runningAppsProvider: MockRunningAppsProvider(ids: nil),
        homeDirectory: fakeHome,
        savedStateDirectory: savedDir,
        diagnosticReportsDirectory: diagDir,
        userLogsDirectory: logsDir,
        cooldownSeconds: 0,
        minStepDurationSeconds: 0
    )

    let done = DispatchSemaphore(value: 0)
    final class Box: @unchecked Sendable { var summary: OptimizationSummary? }
    let box = Box()

    _ = coordinator.startIfEligible(
        now: .now,
        locale: .en,
        onStateChange: { _ in },
        onCompleted: {
            box.summary = $0
            done.signal()
        }
    )
    #expect(done.wait(timeout: .now() + 5.0) == .success)
    let summary = try #require(box.summary)
    #expect(summary.succeededSteps == 5)
    #expect(summary.totalSteps == 6)
    #expect(FileManager.default.fileExists(atPath: stale.path))
}

@Test("Server renders animated 16-segment LED hero sweep, green completion lock-in, menu bar pulse, and live bilingual switch")
func serverOneClickOptimizeAndBilingual() throws {
    let root = try makeIsolatedTempDir("server-opt")
    defer { try? FileManager.default.removeItem(at: root) }
    let fakeHome = root.appendingPathComponent("Home", isDirectory: true)
    let brewDir = fakeHome.appendingPathComponent("Library/Caches/Homebrew", isDirectory: true)
    let emptyDir = fakeHome.appendingPathComponent("Empty", isDirectory: true)
    try FileManager.default.createDirectory(at: brewDir, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: emptyDir, withIntermediateDirectories: true)

    let cachedArchive = brewDir.appendingPathComponent("pkg.tar.gz")
    try Data(repeating: 0x11, count: 2_097_152).write(to: cachedArchive) // 2 MB
    try FileManager.default.setAttributes(
        [.modificationDate: Date.now.addingTimeInterval(-3600)],
        ofItemAtPath: cachedArchive.path
    )

    let t0 = Date.now
    let mockCollector = MockCollector(snapshot: makeFixtureSnapshot(now: t0))
    let coordinator = SystemOptimizationCoordinator(
        commandRunner: MockOptimizationRunner(),
        runningAppsProvider: MockRunningAppsProvider(ids: []),
        homeDirectory: fakeHome,
        savedStateDirectory: emptyDir,
        diagnosticReportsDirectory: emptyDir,
        userLogsDirectory: emptyDir,
        cooldownSeconds: 0,
        minStepDurationSeconds: 0
    )
    let captured = CapturedMessages()
    let server = MacMonitorServer(
        collector: mockCollector,
        optimizer: coordinator,
        writer: { captured.append($0) },
        enableTimer: false
    )

    // Handshake in zh-Hans
    server.handleMessageSync([
        "id": "h1",
        "method": "plugin.handshake",
        "params": ["hostVersion": "1.2.9", "locale": "zh-Hans", "dataDirectory": root.path],
    ], now: t0)

    // Idle page has single primary 1-click Optimize action (no form popup!)
    server.handleMessageSync(["id": "p0", "method": "page.render", "params": [:]], now: t0)
    let page0 = try #require(captured.all().first { ($0["id"] as? String) == "p0" }?["result"] as? [String: Any])
    let headerActions0 = try #require(page0["headerActions"] as? [[String: Any]])
    let optAction = try #require(headerActions0.first { ($0["id"] as? String) == "optimize-now" })
    #expect(optAction["title"] as? String == "一键优化")
    #expect(optAction["style"] as? String == "primary")
    #expect(optAction["form"] == nil)

    // Trigger optimize-now -> returns immediately with animated hero LED progress panel
    server.handleMessageSync([
        "id": "a1",
        "method": "page.action",
        "params": ["actionId": "optimize-now"],
    ], now: t0)
    let actionDoc = try #require(captured.all().first { ($0["id"] as? String) == "a1" }?["result"] as? [String: Any])
    let actionBlocks = try #require(actionDoc["blocks"] as? [[String: Any]])
    let runningHero = try #require(actionBlocks.first { ($0["id"] as? String) == "opt-status" })
    #expect(runningHero["type"] as? String == "hero")
    #expect(runningHero["tone"] as? String == "accent")
    #expect((runningHero["progress"] as? Double) != nil)

    // Wait briefly for async mock optimization to finish
    let deadline = Date.now.addingTimeInterval(3.0)
    while coordinator.currentState(now: .now).isRunning && Date.now < deadline {
        Thread.sleep(forTimeInterval: 0.02)
    }

    // Completed hero panel locks in at progress 1.0 in Swiss Instrument Green with freed space readout
    server.handleMessageSync(["id": "p1", "method": "page.render", "params": [:]], now: .now)
    let page1 = try #require(captured.all().first { ($0["id"] as? String) == "p1" }?["result"] as? [String: Any])
    let blocks1 = try #require(page1["blocks"] as? [[String: Any]])
    let doneHero = try #require(blocks1.first { ($0["id"] as? String) == "opt-status" })
    #expect(doneHero["type"] as? String == "hero")
    #expect(doneHero["tone"] as? String == "success")
    #expect(doneHero["progress"] as? Double == 1.0)
    #expect((doneHero["value"] as? String)?.contains("2 MB") == true)

    // Menu bar immediately shows the 3s green completion pulse
    server.handleMessageSync(["id": "mb1", "method": "menubar.render", "params": [:]], now: .now)
    let mb1 = try #require(captured.all().first { ($0["id"] as? String) == "mb1" }?["result"] as? [String: Any])
    #expect(mb1["symbol"] as? String == "checkmark.circle")
    #expect(mb1["gaugeFraction"] as? Double == 1.0)
    #expect((mb1["standardText"] as? String)?.contains("2 MB") == true)

    // Live switch to English via plugin.localeChanged -> hero & actions switch immediately
    server.handleMessageSync([
        "method": "plugin.localeChanged",
        "params": ["locale": "en"],
    ], now: .now)
    server.handleMessageSync(["id": "p_en", "method": "page.render", "params": [:]], now: .now)
    let pageEN = try #require(captured.all().first { ($0["id"] as? String) == "p_en" }?["result"] as? [String: Any])
    #expect(pageEN["title"] as? String == "AI Environment")
    let enActions = try #require(pageEN["headerActions"] as? [[String: Any]])
    #expect(enActions.count <= 2)
    #expect(enActions.first { ($0["id"] as? String) == "optimize-now" }?["title"] as? String == "Optimize")
    let enBlocks = try #require(pageEN["blocks"] as? [[String: Any]])
    let enHero = try #require(enBlocks.first { ($0["id"] as? String) == "opt-status" })
    #expect((enHero["value"] as? String)?.contains("Freed 2 MB") == true)

    // Dismiss hides hero immediately
    server.handleMessageSync([
        "id": "a2",
        "method": "page.action",
        "params": ["actionId": "optimize-dismiss"],
    ], now: .now)
    let dismissedDoc = try #require(captured.all().first { ($0["id"] as? String) == "a2" }?["result"] as? [String: Any])
    let dismissedBlocks = try #require(dismissedDoc["blocks"] as? [[String: Any]])
    #expect(dismissedBlocks.contains { ($0["id"] as? String) == "opt-status" } == false)
}

// MARK: - AI Software & CLI Update Parser, Crypto Installer & Coordinator Tests

@Test("EnvironmentUpdateAlgorithms compares SemVer/CalVer, protects stable channel from betas, and sorts Mole-style")
func environmentUpdateVersionAndSortingAlgorithms() {
    // SemVer & CalVer comparison
    #expect(EnvironmentUpdateAlgorithms.isUpdateAvailable(installed: "26.1123.101703", candidate: "26.1201.41126") == true)
    #expect(EnvironmentUpdateAlgorithms.isUpdateAvailable(installed: "26.1201.41126", candidate: "26.1123.101703") == false)
    #expect(EnvironmentUpdateAlgorithms.isUpdateAvailable(installed: "v2.3.2", candidate: "2.4.5") == true)
    #expect(EnvironmentUpdateAlgorithms.isUpdateAvailable(installed: "4.1.2,102", candidate: "4.1.2") == false)
    #expect(EnvironmentUpdateAlgorithms.isUpdateAvailable(installed: "2.0.0-beta.1", candidate: "2.0.0") == true)

    // Mole stable-channel protection: stable installs never get nagged by prerelease/beta/rc/nightly
    #expect(EnvironmentUpdateAlgorithms.isUpdateAvailable(installed: "2.4.5", candidate: "2.5.0-beta.1") == false)
    #expect(EnvironmentUpdateAlgorithms.isUpdateAvailable(installed: "2.4.5", candidate: "2.5.0-rc.2") == false)
    #expect(EnvironmentUpdateAlgorithms.isUpdateAvailable(installed: "2.4.5", candidate: "2.5.0-nightly.3") == false)

    // Mole sorting: updating -> updateAvailable (AI Apps before CLIs) -> deferredRunning -> failed -> updated -> upToDate
    let items = [
        EnvironmentSoftwareItem(id: "cli-latest", name: "gh", kind: .cli, sourceLabel: "Homebrew", installedVersion: "2.89.0", status: .upToDate),
        EnvironmentSoftwareItem(id: "cli-done", name: "uv", kind: .cli, sourceLabel: "CLI", installedVersion: "0.13.13", status: .updated),
        EnvironmentSoftwareItem(id: "cli-upd", name: "opencode", kind: .cli, sourceLabel: "CLI", installedVersion: "2.4.3", latestVersion: "2.4.5", status: .updateAvailable),
        EnvironmentSoftwareItem(id: "app-upd", name: "ChatGPT", kind: .aiApp, sourceLabel: "AI 应用", installedVersion: "26.1123", latestVersion: "26.1201", status: .updateAvailable),
        EnvironmentSoftwareItem(id: "app-def", name: "OpenCode", kind: .aiApp, sourceLabel: "AI 应用", installedVersion: "2.3.2", latestVersion: "2.4.5", status: .deferredRunning),
        EnvironmentSoftwareItem(id: "cli-fail", name: "bad-cli", kind: .cli, sourceLabel: "npm", installedVersion: "1.0.0", latestVersion: "1.1.0", status: .failed("timeout")),
        EnvironmentSoftwareItem(id: "app-now", name: "ZCode", kind: .aiApp, sourceLabel: "AI 应用", installedVersion: "4.1.2", latestVersion: "4.2.0", status: .updating),
    ]
    let sorted = EnvironmentUpdateAlgorithms.sortItems(items)
    #expect(sorted.map(\.id) == ["app-now", "app-upd", "cli-upd", "app-def", "cli-fail", "cli-done", "cli-latest"])
}

@Test("AIDesktopAppCatalog strictly matches AI desktop apps and excludes non-AI apps")
func aiDesktopAppCatalogStrictFiltering() {
    #expect(AIDesktopAppCatalog.match(bundleID: "com.openai.codex", appFileName: "ChatGPT.app")?.displayName == "ChatGPT")
    #expect(AIDesktopAppCatalog.match(bundleID: "dev.zcode.app", appFileName: "ZCode.app")?.displayName == "ZCode")
    #expect(AIDesktopAppCatalog.match(bundleID: "com.google.antigravity", appFileName: "Antigravity.app")?.displayName == "Antigravity")
    #expect(AIDesktopAppCatalog.match(bundleID: "ai.opencode.desktop", appFileName: "OpenCode.app")?.displayName == "OpenCode")
    #expect(AIDesktopAppCatalog.match(bundleID: "com.minimax.agent.cn.inside", appFileName: "MiniMax Inside Code.app")?.displayName == "MiniMax Inside Code")
    #expect(AIDesktopAppCatalog.match(bundleID: "com.anthropic.claudefordesktop", appFileName: "Claude.app")?.displayName == "Claude")
    #expect(AIDesktopAppCatalog.match(bundleID: "com.todesktop.230313mzl4w4u92", appFileName: "Cursor.app")?.displayName == "Cursor")

    // Strictly excludes non-AI desktop software
    #expect(AIDesktopAppCatalog.match(bundleID: "com.google.Chrome", appFileName: "Google Chrome.app") == nil)
    #expect(AIDesktopAppCatalog.match(bundleID: "com.tencent.qq", appFileName: "QQ.app") == nil)
    #expect(AIDesktopAppCatalog.match(bundleID: "com.tencent.xinWeChat", appFileName: "WeChat.app") == nil)
    #expect(AIDesktopAppCatalog.match(bundleID: "com.apple.Safari", appFileName: "Safari.app") == nil)
}

@Test("Official feed parsers handle Cask arm64, Electron app-update/latest-mac, Sparkle XML, Homebrew, npm, bun, uv, pipx, PyPI, and GitHub")
func officialFeedAndCLIParsers() throws {
    // 1. Homebrew Cask JSON with arm64 variation
    let caskJSON = """
    {
      "version": "26.1201.41126,170000",
      "url": "https://cdn.example.com/app-x64.zip",
      "sha256": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
      "variations": {
        "arm64_sequoia": {
          "version": "26.1201.41126",
          "url": "https://cdn.example.com/app-arm64.zip",
          "sha256": "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
        }
      }
    }
    """.data(using: .utf8)!
    let caskRel = try #require(EnvironmentUpdateAlgorithms.parseHomebrewCaskJSON(caskJSON, preferArm64: true))
    #expect(caskRel.version == "26.1201.41126")
    #expect(caskRel.downloadURL == "https://cdn.example.com/app-arm64.zip")
    #expect(caskRel.sha256 == "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb")

    // 2. Electron app-update.yml rejects dev localhost, accepts HTTPS generic & GitHub
    let devLocalhostYML = "provider: generic\nurl: http://localhost:8081\n"
    #expect(EnvironmentUpdateAlgorithms.parseElectronAppUpdateConfig(devLocalhostYML) == nil)
    let prodElectronYML = "provider: generic\nurl: https://releases.example.com/desktop\nchannel: inside\n"
    #expect(EnvironmentUpdateAlgorithms.parseElectronAppUpdateConfig(prodElectronYML) == "https://releases.example.com/desktop/inside-mac.yml")
    let ghElectronYML = "provider: github\nowner: anomalyco\nrepo: opencode\n"
    #expect(EnvironmentUpdateAlgorithms.parseElectronAppUpdateConfig(ghElectronYML) == "https://github.com/anomalyco/opencode/releases/latest/download/latest-mac.yml")

    // 3. Electron latest-mac.yml prefers arm64 .zip and parses Base64 SHA-512
    let latestMacYML = """
    version: 2.4.5
    files:
      - url: OpenCode-2.4.5-x64.zip
        sha512: X64HASH==
      - url: OpenCode-2.4.5-arm64.zip
        sha512: ARM64HASH==
    """
    let electronRel = try #require(EnvironmentUpdateAlgorithms.parseElectronMacYML(latestMacYML, baseURL: "https://cdn.example.com/releases/latest-mac.yml"))
    #expect(electronRel.version == "2.4.5")
    #expect(electronRel.downloadURL == "https://cdn.example.com/releases/OpenCode-2.4.5-arm64.zip")
    #expect(electronRel.sha512Base64 == "ARM64HASH==")

    // 4. Sparkle XML appcast
    let sparkleXML = """
    <rss><channel>
      <item><enclosure url="https://cdn.example.com/App-1.0.zip" sparkle:shortVersionString="1.0.0"/></item>
      <item><enclosure url="https://cdn.example.com/App-1.2.zip" sparkle:shortVersionString="1.2.0"/></item>
    </channel></rss>
    """
    let sparkleRel = try #require(EnvironmentUpdateAlgorithms.parseSparkleAppcastXML(sparkleXML))
    #expect(sparkleRel.version == "1.2.0")
    #expect(sparkleRel.downloadURL == "https://cdn.example.com/App-1.2.zip")

    // 5. Homebrew outdated JSON resilient against leading API download banner & pinned formulae
    let brewOutdated = """
    ==> Downloading Homebrew API data
    {"formulae": [
      {"name": "gh", "installed_versions": ["2.88.0"], "current_version": "2.89.0", "pinned": false},
      {"name": "pinned-cli", "installed_versions": ["1.0.0"], "current_version": "2.0.0", "pinned": true}
    ]}
    """.data(using: .utf8)!
    let brewParsed = EnvironmentUpdateAlgorithms.parseHomebrewOutdatedFormulaeJSON(brewOutdated)
    #expect(brewParsed.count == 1)
    #expect(brewParsed[0].name == "gh" && brewParsed[0].latest == "2.89.0")

    // 6. npm global list skips core npm & corepack
    let npmList = """
    {"dependencies": {
      "npm": {"version": "11.0.0"},
      "corepack": {"version": "0.31.0"},
      "@larksuite/cli": {"version": "1.0.99"},
      "@anthropic-ai/claude-code": {"version": "2.1.337"}
    }}
    """.data(using: .utf8)!
    let npmPkgs = EnvironmentUpdateAlgorithms.parseNpmGlobalListJSON(npmList)
    #expect(npmPkgs.map(\.package) == ["@anthropic-ai/claude-code", "@larksuite/cli"])

    let npmOutdated = """
    {"@larksuite/cli": {"current": "1.0.99", "latest": "1.0.100"}}
    """.data(using: .utf8)!
    let npmOutMap = EnvironmentUpdateAlgorithms.parseNpmOutdatedJSON(npmOutdated)
    #expect(npmOutMap["@larksuite/cli"]?.latest == "1.0.100")

    // 7. bun global package.json, uv tool list, pipx list, PyPI, GitHub, CLI --version
    let bunPkg = #"{"dependencies": {"@openai/codex": "^0.10.2", "opencode-ai": "~2.4.0"}}"#.data(using: .utf8)!
    let bunPkgs = EnvironmentUpdateAlgorithms.parseBunGlobalPackageJSON(bunPkg)
    #expect(bunPkgs.count == 2)
    #expect(bunPkgs[0].package == "@openai/codex" && bunPkgs[0].version == "0.10.2")

    let uvList = "google-colab-cli v0.8.0\n- colab\n"
    let uvTools = EnvironmentUpdateAlgorithms.parseUvToolList(uvList)
    #expect(uvTools.count == 1 && uvTools[0].package == "google-colab-cli" && uvTools[0].version == "0.8.0")

    let pipxJSON = #"{"venvs": {"aider-chat": {"metadata": {"main_package": {"package_version": "0.85.0"}}}}}"#.data(using: .utf8)!
    let pipxTools = EnvironmentUpdateAlgorithms.parsePipxListJSON(pipxJSON)
    #expect(pipxTools.count == 1 && pipxTools[0].package == "aider-chat" && pipxTools[0].version == "0.85.0")

    #expect(EnvironmentUpdateAlgorithms.parsePyPILatestVersion(#"{"info": {"version": "0.8.1"}}"#.data(using: .utf8)!) == "0.8.1")
    #expect(EnvironmentUpdateAlgorithms.parseGitHubReleaseTag(#"{"tag_name": "v0.13.13"}"#.data(using: .utf8)!) == "0.13.13")
    #expect(EnvironmentUpdateAlgorithms.extractVersionToken(from: "uv 0.13.10 (abc123 2026-11-01)") == "0.13.10")
}

@Test("AtomicAppBundleInstaller verifies SHA-256/SHA-512, rejects bundle ID mismatch, and swaps atomically")
func atomicAppBundleInstallerCryptoAndSwap() throws {
    let root = try makeIsolatedTempDir("installer")
    defer { try? FileManager.default.removeItem(at: root) }
    let fm = FileManager.default

    // Hash checks (SHA-256 of "hello" = 2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824)
    let sampleFile = root.appendingPathComponent("payload.bin")
    try Data("hello".utf8).write(to: sampleFile)
    #expect(AtomicAppBundleInstaller.verifySHA256(fileURL: sampleFile, expectedHex: "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824") == true)
    #expect(AtomicAppBundleInstaller.verifySHA256(fileURL: sampleFile, expectedHex: "0000000000000000000000000000000000000000000000000000000000000000") == false)
    // Base64 SHA-512 of "hello"
    #expect(AtomicAppBundleInstaller.verifySHA512Base64(fileURL: sampleFile, expectedBase64: "m3HSJL1i83hdltRq0+o9czGb+8KJDKra4t/3JRlnPKcjI8PZm6XBHXx6zG4UuMXaDEZjR1wuXDre9G9zvN7AQw==") == true)
    #expect(AtomicAppBundleInstaller.verifySHA512Base64(fileURL: sampleFile, expectedBase64: "00000000000000000000000000000000000000000000000000000000000000000000000000000000000000==") == false)

    func createDummyApp(at dir: URL, name: String, bundleID: String, version: String) throws -> URL {
        let appURL = dir.appendingPathComponent("\(name).app", isDirectory: true)
        let contents = appURL.appendingPathComponent("Contents", isDirectory: true)
        try fm.createDirectory(at: contents, withIntermediateDirectories: true)
        let plist: [String: Any] = ["CFBundleIdentifier": bundleID, "CFBundleShortVersionString": version]
        let plistData = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try plistData.write(to: contents.appendingPathComponent("Info.plist"))
        return appURL
    }

    let appsDir = root.appendingPathComponent("Apps", isDirectory: true)
    let stageDir = root.appendingPathComponent("Stage", isDirectory: true)
    try fm.createDirectory(at: appsDir, withIntermediateDirectories: true)
    try fm.createDirectory(at: stageDir, withIntermediateDirectories: true)

    let targetApp = try createDummyApp(at: appsDir, name: "ChatGPT", bundleID: "com.openai.codex", version: "1.0.0")
    let wrongBundleApp = try createDummyApp(at: stageDir, name: "Wrong", bundleID: "com.evil.spoof", version: "2.0.0")
    let validStagedApp = try createDummyApp(at: stageDir, name: "ChatGPT", bundleID: "com.openai.codex", version: "2.0.0")

    // Rejects mismatched Bundle ID
    let mismatchRes = AtomicAppBundleInstaller.atomicReplaceApp(
        stagedAppURL: wrongBundleApp,
        targetAppURL: targetApp,
        expectedBundleID: "com.openai.codex",
        verifyCodesign: false
    )
    if case .failed = mismatchRes {
        #expect(true)
    } else {
        Issue.record("Expected bundle ID mismatch failure, got \(mismatchRes)")
    }

    // Atomic replacement succeeds and updates Info.plist cleanly
    let okRes = AtomicAppBundleInstaller.atomicReplaceApp(
        stagedAppURL: validStagedApp,
        targetAppURL: targetApp,
        expectedBundleID: "com.openai.codex",
        verifyCodesign: false
    )
    #expect(okRes == .installed)
    let updatedData = try Data(contentsOf: targetApp.appendingPathComponent("Contents/Info.plist"))
    let updatedPlist = try #require(PropertyListSerialization.propertyList(from: updatedData, options: [], format: nil) as? [String: Any])
    #expect(updatedPlist["CFBundleShortVersionString"] as? String == "2.0.0")
}

private struct MockEnvScanner: EnvironmentScanning {
    let items: [EnvironmentSoftwareItem]
    func scanEnvironment(onProgress: @escaping @Sendable (Double, String) -> Void) -> [EnvironmentSoftwareItem] {
        onProgress(0.5, "mock scanning")
        return items
    }
}

private final class MockEnvItemUpdater: EnvironmentItemUpdating, @unchecked Sendable {
    private let lock = NSLock()
    var behavior: @Sendable (EnvironmentSoftwareItem, Bool) -> AtomicAppBundleInstaller.InstallResult
    var calls: [(id: String, silent: Bool)] = []

    init(behavior: @escaping @Sendable (EnvironmentSoftwareItem, Bool) -> AtomicAppBundleInstaller.InstallResult) {
        self.behavior = behavior
    }

    func update(item: EnvironmentSoftwareItem, silent: Bool) -> AtomicAppBundleInstaller.InstallResult {
        lock.withLock { calls.append((item.id, silent)) }
        return behavior(item, silent)
    }

    func recordedCalls() -> [(id: String, silent: Bool)] {
        lock.withLock { calls }
    }
}

@Test("EnvironmentUpdateCoordinator runs silent auto-update deferring running AI apps, supports one-click update & failed retry")
func environmentUpdateCoordinatorSilentAndManualFlows() throws {
    let root = try makeIsolatedTempDir("env-coord")
    defer { try? FileManager.default.removeItem(at: root) }

    let items = [
        EnvironmentSoftwareItem(
            id: "app-chatgpt",
            name: "ChatGPT",
            kind: .aiApp,
            sourceLabel: "AI 应用",
            installedVersion: "26.1123",
            latestVersion: "26.1201",
            bundleIdentifier: "com.openai.codex",
            installPath: "/Applications/ChatGPT.app",
            updateSource: .directArchive(url: "https://example.com/chatgpt.zip", sha256: nil, sha512Base64: nil),
            status: .updateAvailable,
            isRunning: true
        ),
        EnvironmentSoftwareItem(
            id: "cli-opencode",
            name: "opencode",
            kind: .cli,
            sourceLabel: "CLI",
            installedVersion: "2.4.3",
            latestVersion: "2.4.5",
            updateSource: .standaloneCLI(executablePath: "/usr/local/bin/opencode", upgradeArgs: ["upgrade"], extraPathDir: nil),
            status: .updateAvailable
        ),
        EnvironmentSoftwareItem(
            id: "cli-flaky",
            name: "flaky-cli",
            kind: .cli,
            sourceLabel: "npm",
            installedVersion: "1.0.0",
            latestVersion: "1.1.0",
            updateSource: .npmGlobal(package: "flaky-cli", npmExecutable: "/usr/local/bin/npm", binDir: "/usr/local/bin"),
            status: .updateAvailable
        ),
    ]

    let attemptLock = NSLock()
    final class FlakyCounter: @unchecked Sendable { var flakyAttempts = 0 }
    let counter = FlakyCounter()

    let itemUpdater = MockEnvItemUpdater { item, silent in
        if item.id == "app-chatgpt" {
            return silent ? .deferredRunning : .installed
        }
        if item.id == "cli-flaky" {
            let n = attemptLock.withLock { () -> Int in
                counter.flakyAttempts += 1
                return counter.flakyAttempts
            }
            return n == 1 ? .failed("network blip") : .installed
        }
        return .installed
    }

    let coordinator = EnvironmentUpdateCoordinator(
        scanner: MockEnvScanner(items: items),
        itemUpdater: itemUpdater,
        minStepDurationSeconds: 0
    )
    coordinator.configureDataDirectory(root.path)

    // 1. Scheduled check + silent auto-update -> updates opencode, defers running ChatGPT, fails flaky-cli once
    let silentDone = DispatchSemaphore(value: 0)
    final class SummaryBox: @unchecked Sendable { var summary: EnvironmentUpdateSummary? }
    let silentBox = SummaryBox()

    let started = coordinator.triggerCheck(
        now: .now,
        silentAutoUpdateAfterCheck: true,
        onStateChange: { _ in },
        onSilentCompleted: { summary in
            silentBox.summary = summary
            silentDone.signal()
        }
    )
    #expect(started == true)
    #expect(silentDone.wait(timeout: .now() + 5.0) == .success)

    let silentSummary = try #require(silentBox.summary)
    #expect(silentSummary.wasSilent == true)
    #expect(silentSummary.updatedCount == 1)
    #expect(silentSummary.deferredCount == 1)
    #expect(silentSummary.failedCount == 1)
    #expect(silentSummary.updatedNames == ["opencode"])

    let stateAfterSilent = coordinator.currentState(now: .now)
    #expect(stateAfterSilent.items.first { $0.id == "app-chatgpt" }?.status == .deferredRunning)
    #expect(stateAfterSilent.items.first { $0.id == "cli-opencode" }?.status == .updated)
    // Mole-style ordering: deferred/failed stay above completed items
    let idxDeferred = try #require(stateAfterSilent.items.firstIndex { $0.id == "app-chatgpt" })
    let idxCompleted = try #require(stateAfterSilent.items.firstIndex { $0.id == "cli-opencode" })
    #expect(idxDeferred < idxCompleted)

    // 2. Single-item retry on `.failed` item MUST succeed!
    let retryDone = DispatchSemaphore(value: 0)
    let retryBox = SummaryBox()
    let retried = coordinator.triggerUpdateItem(
        itemID: "cli-flaky",
        now: .now,
        onStateChange: { _ in },
        onCompleted: { summary in
            retryBox.summary = summary
            retryDone.signal()
        }
    )
    #expect(retried == true)
    #expect(retryDone.wait(timeout: .now() + 5.0) == .success)
    #expect(retryBox.summary?.updatedCount == 1)
    #expect(coordinator.currentState(now: .now).items.first { $0.id == "cli-flaky" }?.status == .updated)

    // 3. Manual one-click update-all updates the remaining deferred ChatGPT app
    let manualDone = DispatchSemaphore(value: 0)
    let manualBox = SummaryBox()
    let manualStarted = coordinator.triggerUpdateAll(
        now: .now,
        silent: false,
        onStateChange: { _ in },
        onCompleted: { summary in
            manualBox.summary = summary
            manualDone.signal()
        }
    )
    #expect(manualStarted == true)
    #expect(manualDone.wait(timeout: .now() + 5.0) == .success)
    #expect(manualBox.summary?.updatedCount == 1)
    #expect(coordinator.currentState(now: .now).pendingUpdateCount == 0)
}

// MARK: - Keep Screen Awake & External Display Off Tests

private final class MockDisplayPowerController: DisplayPowerControlling, @unchecked Sendable {
    private let lock = NSLock()
    var state: DisplayPowerState
    var shutdownCalled = false
    var externalActionCalls = 0

    init(state: DisplayPowerState) {
        self.state = state
    }

    func currentState(now: Date) -> DisplayPowerState {
        lock.withLock { state }
    }

    func toggleKeepAwake(now: Date) -> DisplayPowerActionResult {
        lock.withLock {
            if state.keepAwakeEnabled {
                state.keepAwakeEnabled = false
                state.keepAwakeAssertionActive = false
                state.keepAwakeStartedAt = nil
                state.keepAwakePauseReason = nil
                return DisplayPowerActionResult(success: true, mode: "keep_awake_off", messageZh: "已关闭屏幕常亮", messageEn: "Keep Awake disabled")
            } else {
                state.keepAwakeEnabled = true
                state.keepAwakeAssertionActive = true
                state.keepAwakeStartedAt = now
                state.keepAwakePauseReason = nil
                return DisplayPowerActionResult(success: true, mode: "keep_awake_on", messageZh: "已开启屏幕常亮", messageEn: "Keep Awake enabled")
            }
        }
    }

    func evaluateSafetyGuards(power: PowerSnapshot, thermal: ThermalPressureLevel, now: Date) {
        lock.withLock {
            guard state.keepAwakeEnabled else { return }
            let lowBattery = power.hasBattery && !power.isPluggedIn && (power.batteryPercent ?? 100) <= 20
            if lowBattery {
                state.keepAwakeAssertionActive = false
                state.keepAwakePauseReason = .lowBattery
            } else if thermal == .critical {
                state.keepAwakeAssertionActive = false
                state.keepAwakePauseReason = .criticalThermal
            } else if state.keepAwakePauseReason != nil {
                state.keepAwakeAssertionActive = true
                state.keepAwakePauseReason = nil
            }
        }
    }

    func toggleOrSleepExternalDisplay(now: Date) -> DisplayPowerActionResult {
        lock.withLock {
            externalActionCalls += 1
            if state.supportsSessionExternalToggle {
                if state.externalDisplaySessionDisabled {
                    state.activeExternalDisplayCount = 1
                    state.disabledExternalDisplayCount = 0
                    return DisplayPowerActionResult(success: true, mode: "external_enabled", messageZh: "已开启外接显示器", messageEn: "External display enabled")
                } else {
                    state.activeExternalDisplayCount = 0
                    state.disabledExternalDisplayCount = 1
                    return DisplayPowerActionResult(success: true, mode: "external_disabled", messageZh: "已关闭外接显示器", messageEn: "External display disabled")
                }
            } else if state.hasAnyExternalDisplay {
                return DisplayPowerActionResult(success: true, mode: "display_sleep", messageZh: "已熄灭外接显示器", messageEn: "External display slept")
            }
            return DisplayPowerActionResult(success: false, mode: "no_external", messageZh: "未检测到外接显示器", messageEn: "No external display")
        }
    }

    func shutdown() {
        lock.withLock {
            shutdownCalled = true
            state.keepAwakeEnabled = false
            state.keepAwakeAssertionActive = false
        }
    }
}

@Test("Server toggles Keep Screen Awake, External Display Off, respects Mole safety guards, and releases assertion on shutdown")
func serverKeepAwakeAndExternalDisplayFlows() throws {
    let t0 = Date(timeIntervalSince1970: 5_000_000)
    let mockCollector = MockCollector(snapshot: makeFixtureSnapshot(now: t0))
    let mockDisplay = MockDisplayPowerController(
        state: DisplayPowerState(
            hasBuiltinDisplay: true,
            activeExternalDisplayCount: 1,
            disabledExternalDisplayCount: 0
        )
    )
    let captured = CapturedMessages()
    let server = MacMonitorServer(
        collector: mockCollector,
        displayPower: mockDisplay,
        writer: { captured.append($0) },
        enableTimer: false
    )

    server.handleMessageSync(["id": "h1", "method": "plugin.handshake", "params": ["hostVersion": "1.3.7", "locale": "zh-Hans"]], now: t0)

    // 1. Toggle Keep Awake ON -> page subtitle + quick controls + popover Signal Orange keycap + menu bar tooltip update
    server.handleMessageSync(["id": "ka1", "method": "page.action", "params": ["actionId": "toggle-keep-awake"]], now: t0)
    let pageAwake = try #require(captured.all().first { ($0["id"] as? String) == "ka1" }?["result"] as? [String: Any])
    #expect((pageAwake["subtitle"] as? String)?.contains("屏幕常亮中") == true)
    let blocksAwake = try #require(pageAwake["blocks"] as? [[String: Any]])
    let quickBar = try #require(blocksAwake.first { ($0["id"] as? String) == "page-quick-controls" })
    let quickItems = try #require(quickBar["items"] as? [[String: Any]])
    let kaBtn = try #require(quickItems.first { ($0["id"] as? String) == "toggle-keep-awake" })
    #expect(kaBtn["systemImage"] as? String == "cup.and.saucer.fill")
    #expect((kaBtn["title"] as? String)?.contains("常亮中") == true)

    // Visual spec check: at most 1 primary button on entire main page
    let headerActions = try #require(pageAwake["headerActions"] as? [[String: Any]])
    #expect(headerActions.count <= 2)
    let allPagePrimaryCount = headerActions.filter { ($0["style"] as? String) == "primary" }.count
        + quickItems.filter { ($0["style"] as? String) == "primary" }.count
    #expect(allPagePrimaryCount <= 1)

    // Popover shows lit Signal Orange primary Keep Awake keycap + external display off keycap
    server.handleMessageSync(["id": "pop1", "method": "popover.render", "params": [:]], now: t0.addingTimeInterval(0.05))
    let pop1 = try #require(captured.all().first { ($0["id"] as? String) == "pop1" }?["result"] as? [String: Any])
    let popBlocks = try #require(pop1["blocks"] as? [[String: Any]])
    let popActionBar = try #require(popBlocks.first { ($0["id"] as? String) == "pop-actions" })
    let popButtons = try #require(popActionBar["items"] as? [[String: Any]])
    let popAwake = try #require(popButtons.first { ($0["id"] as? String) == "toggle-keep-awake" })
    #expect(popAwake["style"] as? String == "primary")
    #expect(popAwake["title"] as? String == "常亮中")
    let popExtOff = try #require(popButtons.first { ($0["id"] as? String) == "toggle-external-display" })
    #expect(popExtOff["title"] as? String == "关外屏")

    // Menu bar tooltip reflects active Keep Awake
    server.handleMessageSync(["id": "mb1", "method": "menubar.render", "params": [:]], now: t0.addingTimeInterval(600))
    let mb1 = try #require(captured.all().first { ($0["id"] as? String) == "mb1" }?["result"] as? [String: Any])
    #expect((mb1["tooltip"] as? String)?.contains("屏幕常亮：已开启（持续 10m）") == true)

    // 2. Toggle External Display OFF -> shows restore callout & flips button to "开启外接屏"
    server.handleMessageSync(["id": "ext1", "method": "page.action", "params": ["actionId": "toggle-external-display"]], now: t0.addingTimeInterval(1))
    let pageExtOff = try #require(captured.all().first { ($0["id"] as? String) == "ext1" }?["result"] as? [String: Any])
    let extOffBlocks = try #require(pageExtOff["blocks"] as? [[String: Any]])
    #expect(extOffBlocks.contains { ($0["id"] as? String) == "page-ext-display-off" } == true)
    let extOffQuick = try #require(extOffBlocks.first { ($0["id"] as? String) == "page-quick-controls" }?["items"] as? [[String: Any]])
    #expect(extOffQuick.first { ($0["id"] as? String) == "toggle-external-display" }?["title"] as? String == "开启外接屏")

    // 3. Toggle External Display back ON -> clears restore callout
    server.handleMessageSync(["id": "ext2", "method": "page.action", "params": ["actionId": "toggle-external-display"]], now: t0.addingTimeInterval(2))
    let pageExtOn = try #require(captured.all().first { ($0["id"] as? String) == "ext2" }?["result"] as? [String: Any])
    let extOnBlocks = try #require(pageExtOn["blocks"] as? [[String: Any]])
    #expect(extOnBlocks.contains { ($0["id"] as? String) == "page-ext-display-off" } == false)

    // 4. Mole battery safety guard pauses Keep Awake on <=20% unplugged battery
    let lowBatteryPower = PowerSnapshot(
        hasBattery: true,
        batteryPercent: 18,
        isCharging: false,
        isPluggedIn: false,
        timeRemainingMinutes: 30,
        cycleCount: 100,
        healthPercent: 90,
        condition: "正常",
        batteryTempCelsius: 30,
        adapterWatts: nil,
        systemPowerWatts: 12,
        batteryPowerWatts: 12
    )
    mockDisplay.evaluateSafetyGuards(power: lowBatteryPower, thermal: .nominal, now: t0.addingTimeInterval(3))
    #expect(mockDisplay.currentState(now: t0).keepAwakePauseReason == .lowBattery)
    #expect(mockDisplay.currentState(now: t0).keepAwakeAssertionActive == false)

    // 5. Plugin shutdown cleanly releases Keep Awake assertion
    server.handleMessageSync(["method": "plugin.shutdown", "params": [:]], now: t0.addingTimeInterval(4))
    #expect(mockDisplay.shutdownCalled == true)
    #expect(mockDisplay.currentState(now: t0).keepAwakeEnabled == false)
}

@Test("Physical external display filter strictly rejects built-in, mirror, virtual dummy, AirPlay, and Sidecar displays")
func physicalExternalDisplayStrictFilter() {
    let realMiMonitor = PhysicalExternalDisplaySignature(
        vendorID: 25_001,
        productID: 12_300,
        productName: "Mi Monitor",
        transport: "DP"
    )

    // Real physical DP external monitor -> accepted
    #expect(DisplayPowerControllerLogic.isRealPhysicalExternalDisplay(
        isBuiltin: false,
        isMirrorSlave: false,
        vendorID: 25_001,
        modelID: 12_300,
        physicalWidthMM: 598,
        physicalHeightMM: 340,
        hardwareSignaturesAvailable: true,
        hardwareSignatures: [realMiMonitor]
    ) == true)

    // Built-in MacBook display -> rejected
    #expect(DisplayPowerControllerLogic.isRealPhysicalExternalDisplay(
        isBuiltin: true,
        isMirrorSlave: false,
        vendorID: 1552,
        modelID: 41_000,
        physicalWidthMM: 302,
        physicalHeightMM: 196,
        hardwareSignaturesAvailable: false,
        hardwareSignatures: []
    ) == false)

    // Virtual / headless dummy vendor ('unkn' = 0x756e6b6e) -> rejected
    #expect(DisplayPowerControllerLogic.isRealPhysicalExternalDisplay(
        isBuiltin: false,
        isMirrorSlave: false,
        vendorID: DisplayPowerControllerLogic.virtualUnknownVendorID,
        modelID: 1,
        physicalWidthMM: 500,
        physicalHeightMM: 300,
        hardwareSignaturesAvailable: false,
        hardwareSignatures: []
    ) == false)

    // Zero physical panel size (virtual framebuffer) -> rejected
    #expect(DisplayPowerControllerLogic.isRealPhysicalExternalDisplay(
        isBuiltin: false,
        isMirrorSlave: false,
        vendorID: 25_001,
        modelID: 12_300,
        physicalWidthMM: 0,
        physicalHeightMM: 0,
        hardwareSignaturesAvailable: true,
        hardwareSignatures: [realMiMonitor]
    ) == false)

    // Sidecar / AirPlay display absent from physical DP/HDMI IOMobileFramebuffer table -> rejected
    #expect(DisplayPowerControllerLogic.isRealPhysicalExternalDisplay(
        isBuiltin: false,
        isMirrorSlave: false,
        vendorID: 1552,
        modelID: 99_999,
        physicalWidthMM: 250,
        physicalHeightMM: 180,
        hardwareSignaturesAvailable: true,
        hardwareSignatures: []
    ) == false)

    // Transport classifier accepts physical external wire transports and rejects virtual/embedded transports
    #expect(DisplayPowerControllerLogic.isPhysicalExternalTransport(upstream: "DP", downstream: "DP") == true)
    #expect(DisplayPowerControllerLogic.isPhysicalExternalTransport(upstream: "DP", downstream: "HDMI") == true)
    #expect(DisplayPowerControllerLogic.isPhysicalExternalTransport(upstream: "eDP", downstream: "eDP") == false)
    #expect(DisplayPowerControllerLogic.isPhysicalExternalTransport(upstream: "Virtual", downstream: "AirPlay") == false)
}

@Test("All popover and main-page states fit strictly single-line with zero button wrapping across zh-Hans and en, hide external display when absent, and keep telemetry above updates")
func exhaustiveLayoutMatrixAndAntiBloat() throws {
    let t0 = Date(timeIntervalSince1970: 6_000_000)
    let snap = makeFixtureSnapshot(now: t0)
    let opts = MonitorOptions()

    // Build a realistic 15-item environment (7 pending updates + 8 up-to-date)
    let manyItems: [EnvironmentSoftwareItem] = (1...7).map { idx in
        EnvironmentSoftwareItem(
            id: "pending-\(idx)",
            name: idx == 1 ? "ChatGPT" : "cli-tool-\(idx)",
            kind: idx <= 2 ? .aiApp : .cli,
            sourceLabel: idx <= 2 ? "AI 应用" : "npm",
            installedVersion: "1.0.\(idx)",
            latestVersion: "1.1.\(idx)",
            updateSource: .homebrewFormula(name: "tool-\(idx)"),
            status: .updateAvailable
        )
    } + (1...8).map { idx in
        EnvironmentSoftwareItem(
            id: "latest-\(idx)",
            name: "up-to-date-\(idx)",
            kind: idx <= 4 ? .aiApp : .cli,
            sourceLabel: idx <= 4 ? "AI 应用" : "npm",
            installedVersion: "2.0.\(idx)",
            latestVersion: "2.0.\(idx)",
            status: .upToDate
        )
    }
    let allUpToDateItems = manyItems.map { item -> EnvironmentSoftwareItem in
        var copy = item
        copy.status = .upToDate
        return copy
    }

    let displayCases: [DisplayPowerState] = [
        // MacBook without any external monitor
        DisplayPowerState(keepAwakeEnabled: false, hasBuiltinDisplay: true, activeExternalDisplayCount: 0),
        DisplayPowerState(keepAwakeEnabled: true, keepAwakeAssertionActive: true, keepAwakeStartedAt: t0.addingTimeInterval(-720), hasBuiltinDisplay: true, activeExternalDisplayCount: 0),
        // Mac mini with real physical external monitor
        DisplayPowerState(keepAwakeEnabled: false, hasBuiltinDisplay: false, activeExternalDisplayCount: 1, externalDisplayNames: ["Mi Monitor"]),
        DisplayPowerState(keepAwakeEnabled: true, keepAwakeAssertionActive: true, keepAwakeStartedAt: t0.addingTimeInterval(-720), hasBuiltinDisplay: false, activeExternalDisplayCount: 1, externalDisplayNames: ["Mi Monitor"]),
        DisplayPowerState(keepAwakeEnabled: true, keepAwakeAssertionActive: false, keepAwakePauseReason: .lowBattery, hasBuiltinDisplay: true, activeExternalDisplayCount: 1),
        // MacBook with session-disabled external monitor
        DisplayPowerState(keepAwakeEnabled: false, hasBuiltinDisplay: true, activeExternalDisplayCount: 0, disabledExternalDisplayCount: 1),
    ]
    let optCases: [OptimizationUIState] = [
        .idle,
        OptimizationUIState(phase: .running(stepIndex: 3, totalSteps: 6, currentStep: .browserAndElectronCaches, progressFraction: 0.5, reclaimedBytesSoFar: 5_000_000, removedItemsSoFar: 12, startedAt: t0), totalRuns: 1, lifetimeReclaimedBytes: 5_000_000),
    ]
    let updateCases: [EnvironmentUpdateUIState] = [
        .empty,
        EnvironmentUpdateUIState(phase: .idle, items: manyItems, lastCheckedAt: t0),
        EnvironmentUpdateUIState(phase: .idle, items: allUpToDateItems, lastCheckedAt: t0),
    ]

    for locale in [MonitorLocale.zhHans, MonitorLocale.en] {
        for disp in displayCases {
            for opt in optCases {
                for upd in updateCases {
                    // 1. Verify 380pt Popover (336pt safe inner width with scrollbar)
                    let pop = MacMonitorPresenter.popoverDocument(
                        snapshot: snap,
                        options: opts,
                        locale: locale,
                        optimization: opt,
                        updates: upd,
                        displayPower: disp,
                        now: t0
                    )
                    let popBlocks = try #require(pop["blocks"] as? [[String: Any]])
                    for block in popBlocks where (block["type"] as? String) == "actions" {
                        let items = try #require(block["items"] as? [[String: Any]])
                        #expect(items.count <= 3)
                        let estWidth = MacMonitorPresenter.estimatedActionBarWidth(items: items, compact: true)
                        #expect(estWidth <= 315.0, "Popover action bar overflowed (\(estWidth)pt) for locale=\(locale) items=\(items.map { $0["title"] ?? "" })")
                        let hasExtBtn = items.contains { ($0["id"] as? String) == "toggle-external-display" }
                        #expect(hasExtBtn == disp.hasAnyExternalDisplay)
                    }

                    // 2. Verify Main Page at min width 758pt (514pt safe inner width)
                    for expanded in [false, true] {
                        let page = MacMonitorPresenter.pageDocument(
                            snapshot: snap,
                            options: opts,
                            supportsBarsBlock: true,
                            locale: locale,
                            optimization: opt,
                            updates: upd,
                            displayPower: disp,
                            updatesExpanded: expanded,
                            now: t0
                        )
                        let headerActions = try #require(page["headerActions"] as? [[String: Any]])
                        #expect(headerActions.count <= 2)
                        let headerW = MacMonitorPresenter.estimatedActionBarWidth(items: headerActions, compact: false)
                        #expect(headerW <= 275.0, "Header actions too wide (\(headerW)pt) for locale=\(locale)")

                        let pageBlocks = try #require(page["blocks"] as? [[String: Any]])
                        var primaryCount = headerActions.filter { ($0["style"] as? String) == "primary" }.count
                        for block in pageBlocks where (block["type"] as? String) == "actions" {
                            let items = try #require(block["items"] as? [[String: Any]])
                            #expect(items.count <= 3)
                            let estWidth = MacMonitorPresenter.estimatedActionBarWidth(items: items, compact: false)
                            #expect(estWidth <= 460.0, "Page action bar too wide (\(estWidth)pt) for locale=\(locale)")
                            primaryCount += items.filter { ($0["style"] as? String) == "primary" }.count
                            if (block["id"] as? String) == "page-quick-controls" {
                                let hasExtBtn = items.contains { ($0["id"] as? String) == "toggle-external-display" }
                                #expect(hasExtBtn == disp.hasAnyExternalDisplay)
                            }
                        }
                        #expect(primaryCount <= 1)
                    }
                }
            }
        }
    }

    // 3. Anti-bloat verification: collapsed page NEVER dumps 15-row update list above telemetry!
    let collapsedWithPending = MacMonitorPresenter.pageDocument(
        snapshot: snap,
        options: opts,
        supportsBarsBlock: true,
        locale: .zhHans,
        updates: EnvironmentUpdateUIState(phase: .idle, items: manyItems, lastCheckedAt: t0),
        updatesExpanded: false,
        now: t0
    )
    let blocksPendingCollapsed = try #require(collapsedWithPending["blocks"] as? [[String: Any]])
    #expect(blocksPendingCollapsed.contains { ($0["id"] as? String) == "page-updates-summary" } == true)
    #expect(blocksPendingCollapsed.contains { ($0["id"] as? String) == "page-updates" } == false)

    // Expanded shows full list + collapse/re-check bar
    let expandedWithPending = MacMonitorPresenter.pageDocument(
        snapshot: snap,
        options: opts,
        supportsBarsBlock: true,
        locale: .zhHans,
        updates: EnvironmentUpdateUIState(phase: .idle, items: manyItems, lastCheckedAt: t0),
        updatesExpanded: true,
        now: t0
    )
    let blocksPendingExpanded = try #require(expandedWithPending["blocks"] as? [[String: Any]])
    let expandedList = try #require(blocksPendingExpanded.first { ($0["id"] as? String) == "page-updates" })
    #expect((expandedList["rows"] as? [[String: Any]])?.count == 15)

    // All up-to-date collapsed renders ONE quiet summary row at the very bottom (after page-processes)
    let collapsedAllLatest = MacMonitorPresenter.pageDocument(
        snapshot: snap,
        options: opts,
        supportsBarsBlock: true,
        locale: .zhHans,
        updates: EnvironmentUpdateUIState(phase: .idle, items: allUpToDateItems, lastCheckedAt: t0),
        updatesExpanded: false,
        now: t0
    )
    let blocksAllLatest = try #require(collapsedAllLatest["blocks"] as? [[String: Any]])
    let procIdx = try #require(blocksAllLatest.firstIndex { ($0["id"] as? String) == "page-processes" })
    let updIdx = try #require(blocksAllLatest.firstIndex { ($0["id"] as? String) == "page-updates" })
    #expect(updIdx > procIdx)
    #expect((blocksAllLatest[updIdx]["rows"] as? [[String: Any]])?.count == 1)
}

// MARK: - Regression Tests for v2.1.0 Fixes (External Display Recovery, Updater Security, Direction A, Persistence)

private final class MockDisplayHardwareBackend: DisplayHardwareBackend, @unchecked Sendable {
    private let lock = NSLock()
    var topology: DisplayTopologySnapshot
    var bootTimeSeconds: Int64
    var onSetEnabled: (@Sendable ([CGDirectDisplayID], Bool) -> [CGDirectDisplayID])?
    var setEnabledCalls: [(ids: [CGDirectDisplayID], enabled: Bool)] = []
    var sleepCalls = 0

    init(topology: DisplayTopologySnapshot, bootTimeSeconds: Int64 = 1_700_000_000) {
        self.topology = topology
        self.bootTimeSeconds = bootTimeSeconds
    }

    func inspectTopology(trackedDisabledIDs: Set<CGDirectDisplayID>) -> DisplayTopologySnapshot {
        lock.withLock { topology }
    }

    func setDisplaysEnabled(_ displayIDs: [CGDirectDisplayID], enabled: Bool) -> [CGDirectDisplayID] {
        let handler: (@Sendable ([CGDirectDisplayID], Bool) -> [CGDirectDisplayID])? = lock.withLock {
            setEnabledCalls.append((displayIDs, enabled))
            return onSetEnabled
        }
        return handler?(displayIDs, enabled) ?? displayIDs
    }

    func sleepDisplaysNow() -> Bool {
        lock.withLock { sleepCalls += 1 }
        return true
    }

    func currentBootTimeSeconds() -> Int64 {
        lock.withLock { bootTimeSeconds }
    }
}

@Test("LiveDisplayPowerController keeps re-enable option after fast offline teardown, async teardown, plugin restart, and partial unplug")
func liveDisplayPowerControllerExternalRecoveryRegression() throws {
    let dataDir = try makeIsolatedTempDir("display-recovery")
    defer { try? FileManager.default.removeItem(at: dataDir) }

    let builtinID: CGDirectDisplayID = 1
    let extID: CGDirectDisplayID = 2
    let t0 = Date(timeIntervalSince1970: 7_000_000)

    // Case 1: Fast offline teardown — `CGSConfigureDisplayEnabled(..., false)` immediately drops extID from CGGetOnlineDisplayList!
    let fastBackend = MockDisplayHardwareBackend(
        topology: DisplayTopologySnapshot(
            allOnlineIDs: [builtinID, extID],
            hasBuiltinActive: true,
            activeExternalIDs: [extID],
            inactiveExternalIDs: [],
            externalNames: ["Studio Display"],
            mainDisplayID: builtinID
        ),
        bootTimeSeconds: 1_700_000_100
    )
    fastBackend.onSetEnabled = { [weak fastBackend] ids, enabled in
        if !enabled {
            // Simulate real Apple Silicon WindowServer: disabled display disappears from CGGetOnlineDisplayList immediately!
            fastBackend?.topology = DisplayTopologySnapshot(
                allOnlineIDs: [builtinID],
                hasBuiltinActive: true,
                activeExternalIDs: [],
                inactiveExternalIDs: [],
                externalNames: [],
                mainDisplayID: builtinID
            )
        } else {
            fastBackend?.topology = DisplayTopologySnapshot(
                allOnlineIDs: [builtinID, extID],
                hasBuiltinActive: true,
                activeExternalIDs: [extID],
                inactiveExternalIDs: [],
                externalNames: ["Studio Display"],
                mainDisplayID: builtinID
            )
        }
        return ids
    }

    let controller = LiveDisplayPowerController(backend: fastBackend, disableGraceSeconds: 2.5)
    controller.configureDataDirectory(dataDir.path)

    let offRes = controller.toggleOrSleepExternalDisplay(now: t0)
    #expect(offRes.success == true)
    #expect(offRes.mode == "external_disabled")

    // Immediately after turning off (even though extID vanished from CGGetOnlineDisplayList), UI MUST still show restore option!
    let stateAfterOff = controller.currentState(now: t0.addingTimeInterval(0.01))
    #expect(stateAfterOff.hasAnyExternalDisplay == true)
    #expect(stateAfterOff.externalDisplaySessionDisabled == true)
    #expect(stateAfterOff.disabledExternalDisplayCount == 1)
    #expect(stateAfterOff.externalDisplayNames == ["Studio Display"])

    // Also stays intact well past the grace window while still offline!
    let stateLater = controller.currentState(now: t0.addingTimeInterval(60.0))
    #expect(stateLater.hasAnyExternalDisplay == true)
    #expect(stateLater.externalDisplaySessionDisabled == true)

    // Case 2: Plugin restarts on the SAME boot -> persisted state restores the "Enable External Display" control!
    let restartedController = LiveDisplayPowerController(backend: fastBackend, disableGraceSeconds: 2.5)
    restartedController.configureDataDirectory(dataDir.path)
    let stateAfterRestart = restartedController.currentState(now: t0.addingTimeInterval(65.0))
    #expect(stateAfterRestart.hasAnyExternalDisplay == true)
    #expect(stateAfterRestart.externalDisplaySessionDisabled == true)
    #expect(stateAfterRestart.externalDisplayNames == ["Studio Display"])

    // Clicking toggle re-enables the offline display ID without filtering it out via allOnlineIDs!
    let onRes = restartedController.toggleOrSleepExternalDisplay(now: t0.addingTimeInterval(70.0))
    #expect(onRes.success == true)
    #expect(onRes.mode == "external_enabled")
    let stateAfterOn = restartedController.currentState(now: t0.addingTimeInterval(71.0))
    #expect(stateAfterOn.externalDisplaySessionDisabled == false)
    #expect(stateAfterOn.activeExternalDisplayCount == 1)

    // Case 3: Async teardown — WindowServer still reports extID active for 200ms after disable returns.
    let asyncBackend = MockDisplayHardwareBackend(
        topology: DisplayTopologySnapshot(
            allOnlineIDs: [builtinID, extID],
            hasBuiltinActive: true,
            activeExternalIDs: [extID],
            inactiveExternalIDs: [],
            externalNames: ["Mi Monitor"],
            mainDisplayID: builtinID
        ),
        bootTimeSeconds: 1_700_000_100
    )
    let asyncController = LiveDisplayPowerController(backend: asyncBackend, disableGraceSeconds: 2.5)
    #expect(asyncController.toggleOrSleepExternalDisplay(now: t0).mode == "external_disabled")
    // 100ms later, backend still reports activeExternalIDs=[extID] -> grace window prevents wiping tracked ID!
    let stateDuringAsync = asyncController.currentState(now: t0.addingTimeInterval(0.1))
    #expect(stateDuringAsync.externalDisplaySessionDisabled == true)
    #expect(stateDuringAsync.activeExternalDisplayCount == 0)
    // If monitor genuinely stays active AFTER grace window (e.g. user re-enabled in System Settings), state auto-clears.
    let stateAfterExternalWake = asyncController.currentState(now: t0.addingTimeInterval(5.0))
    #expect(stateAfterExternalWake.externalDisplaySessionDisabled == false)
    #expect(stateAfterExternalWake.activeExternalDisplayCount == 1)

    // Case 4: After system reboot (bootTime changes), stale persisted disabled state is discarded cleanly.
    let rebootDir = try makeIsolatedTempDir("display-reboot")
    defer { try? FileManager.default.removeItem(at: rebootDir) }
    let preRebootController = LiveDisplayPowerController(backend: fastBackend, disableGraceSeconds: 2.5)
    preRebootController.configureDataDirectory(rebootDir.path)
    _ = preRebootController.toggleOrSleepExternalDisplay(now: t0)

    let postRebootBackend = MockDisplayHardwareBackend(
        topology: DisplayTopologySnapshot(
            allOnlineIDs: [builtinID],
            hasBuiltinActive: true,
            activeExternalIDs: [],
            inactiveExternalIDs: [],
            externalNames: [],
            mainDisplayID: builtinID
        ),
        bootTimeSeconds: 1_700_099_999 // Different boot!
    )
    let postRebootController = LiveDisplayPowerController(backend: postRebootBackend, disableGraceSeconds: 2.5)
    postRebootController.configureDataDirectory(rebootDir.path)
    #expect(postRebootController.currentState(now: t0.addingTimeInterval(100)).hasAnyExternalDisplay == false)

    // Case 5: If user physically unplugged the disabled display and clicks restore -> clears zombie state cleanly.
    let unpluggedBackend = MockDisplayHardwareBackend(
        topology: DisplayTopologySnapshot(
            allOnlineIDs: [builtinID, extID],
            hasBuiltinActive: true,
            activeExternalIDs: [extID],
            inactiveExternalIDs: [],
            externalNames: ["Dell"],
            mainDisplayID: builtinID
        )
    )
    unpluggedBackend.onSetEnabled = { [weak unpluggedBackend] ids, enabled in
        if !enabled {
            unpluggedBackend?.topology = DisplayTopologySnapshot(
                allOnlineIDs: [builtinID],
                hasBuiltinActive: true,
                activeExternalIDs: [],
                inactiveExternalIDs: [],
                externalNames: [],
                mainDisplayID: builtinID
            )
            return ids
        }
        return [] // Simulate unplugged monitor refusing re-enable
    }
    let unpluggedController = LiveDisplayPowerController(backend: unpluggedBackend, disableGraceSeconds: 2.5)
    #expect(unpluggedController.toggleOrSleepExternalDisplay(now: t0).mode == "external_disabled")
    let failedRestore = unpluggedController.toggleOrSleepExternalDisplay(now: t0.addingTimeInterval(10))
    #expect(failedRestore.success == false)
    #expect(failedRestore.mode == "restore_failed")
    #expect(unpluggedController.currentState(now: t0.addingTimeInterval(11)).hasAnyExternalDisplay == false)
}

@Test("Updater enforces AI-only silent auto-update scope, TeamID signing check, chronological Cask arm64 ranking, and HTTPS SSRF guard")
func updaterSecurityScopeAndParserHardening() throws {
    // 1. Silent auto-update guardrail: general system formulae & breaking major SemVer upgrades are excluded
    let postgres = EnvironmentSoftwareItem(
        id: "brew-postgresql",
        name: "postgresql",
        kind: .cli,
        sourceLabel: "Homebrew",
        installedVersion: "16.1",
        latestVersion: "17.0",
        updateSource: .homebrewFormula(name: "postgresql"),
        status: .updateAvailable,
        silentAutoUpdateEligible: EnvironmentUpdateAlgorithms.isCuratedAICLI("postgresql")
    )
    #expect(postgres.silentAutoUpdateEligible == false)
    #expect(postgres.canOneClickUpdate == true)
    #expect(postgres.canSilentAutoUpdate == false)

    let claudePatch = EnvironmentSoftwareItem(
        id: "npm-@anthropic-ai/claude-code",
        name: "@anthropic-ai/claude-code",
        kind: .cli,
        sourceLabel: "npm",
        installedVersion: "2.1.10",
        latestVersion: "2.1.12",
        updateSource: .npmGlobal(package: "@anthropic-ai/claude-code", npmExecutable: "/opt/homebrew/bin/npm", binDir: "/opt/homebrew/bin"),
        status: .updateAvailable,
        silentAutoUpdateEligible: EnvironmentUpdateAlgorithms.isCuratedAICLI("@anthropic-ai/claude-code")
    )
    #expect(claudePatch.canSilentAutoUpdate == true)

    let claudeMajorJump = EnvironmentSoftwareItem(
        id: "npm-claude-major",
        name: "@anthropic-ai/claude-code",
        kind: .cli,
        sourceLabel: "npm",
        installedVersion: "2.9.0",
        latestVersion: "3.0.0",
        updateSource: .npmGlobal(package: "@anthropic-ai/claude-code", npmExecutable: "/opt/homebrew/bin/npm", binDir: "/opt/homebrew/bin"),
        status: .updateAvailable,
        silentAutoUpdateEligible: true
    )
    #expect(claudeMajorJump.canOneClickUpdate == true)
    #expect(claudeMajorJump.canSilentAutoUpdate == false)

    // 2. Homebrew Cask JSON arm64 variation chooses newer macOS codename (tahoe > sequoia > sonoma > ventura), NOT alphabetical
    let caskJSON = """
    {
      "version": "1.0.0",
      "url": "https://cdn.example.com/x64.zip",
      "variations": {
        "arm64_ventura": { "version": "1.0.0", "url": "https://cdn.example.com/ventura.zip" },
        "arm64_sonoma": { "version": "1.1.0", "url": "https://cdn.example.com/sonoma.zip" },
        "arm64_sequoia": { "version": "1.2.0", "url": "https://cdn.example.com/sequoia.zip" },
        "arm64_tahoe": { "version": "1.3.0", "url": "https://cdn.example.com/tahoe.zip" }
      }
    }
    """.data(using: .utf8)!
    let parsedCask = try #require(EnvironmentUpdateAlgorithms.parseHomebrewCaskJSON(caskJSON, preferArm64: true))
    #expect(parsedCask.version == "1.3.0")
    #expect(parsedCask.downloadURL == "https://cdn.example.com/tahoe.zip")

    // 3. ChatGPT / ChatGPT Classic / Codex descriptors stay cleanly separated
    #expect(AIDesktopAppCatalog.match(bundleID: "com.openai.codex", appFileName: "ChatGPT.app")?.homebrewCaskToken == "chatgpt")
    #expect(AIDesktopAppCatalog.match(bundleID: "com.openai.chat", appFileName: "ChatGPT.app")?.homebrewCaskToken == "chatgpt-classic")
    #expect(AIDesktopAppCatalog.match(bundleID: "com.openai.codex.desktop", appFileName: "Codex.app")?.homebrewCaskToken == "codex-app")

    // 4. Codesign TeamIdentifier parser + atomicReplaceApp TeamID mismatch rejection
    let sampleCodesign = "Executable=/Applications/App.app/Contents/MacOS/App\nTeamIdentifier=ABCDE12345\n"
    #expect(EnvironmentUpdateAlgorithms.parseCodesignTeamIdentifier(sampleCodesign) == "ABCDE12345")
    #expect(EnvironmentUpdateAlgorithms.parseCodesignTeamIdentifier("TeamIdentifier=not set\n") == nil)

    let root = try makeIsolatedTempDir("teamid")
    defer { try? FileManager.default.removeItem(at: root) }
    let fm = FileManager.default
    func makeApp(_ name: String) throws -> URL {
        let app = root.appendingPathComponent("\(name).app", isDirectory: true)
        let contents = app.appendingPathComponent("Contents", isDirectory: true)
        try fm.createDirectory(at: contents, withIntermediateDirectories: true)
        let data = try PropertyListSerialization.data(
            fromPropertyList: ["CFBundleIdentifier": "com.example.ai", "CFBundleShortVersionString": "1.0.0"],
            format: .xml,
            options: 0
        )
        try data.write(to: contents.appendingPathComponent("Info.plist"))
        return app
    }
    let installedApp = try makeApp("Installed")
    let spoofedApp = try makeApp("Spoofed")
    let teamMismatch = AtomicAppBundleInstaller.atomicReplaceApp(
        stagedAppURL: spoofedApp,
        targetAppURL: installedApp,
        expectedBundleID: "com.example.ai",
        verifyCodesign: false,
        teamIdentifierProvider: { url in url == installedApp ? "LEGITTEAM1" : "EVILTEAM99" }
    )
    if case let .failed(reason) = teamMismatch {
        #expect(reason.contains("签名主体"))
        #expect(EnvironmentUpdateAlgorithms.localizedFailureReason(reason, locale: .en).contains("Team ID"))
    } else {
        Issue.record("Expected TeamIdentifier mismatch failure, got \(teamMismatch)")
    }

    // 5. HTTPS SSRF / downgrade URL validator & GitHub redirect tag parser
    #expect(BoundedHTTPSClient.isSafeExternalHTTPSURL(URL(string: "https://formulae.brew.sh/api/cask/chatgpt.json")!) == true)
    #expect(BoundedHTTPSClient.isSafeExternalHTTPSURL(URL(string: "http://formulae.brew.sh/api/cask/chatgpt.json")!) == false)
    #expect(BoundedHTTPSClient.isSafeExternalHTTPSURL(URL(string: "https://127.0.0.1/evil")!) == false)
    #expect(BoundedHTTPSClient.isSafeExternalHTTPSURL(URL(string: "https://[::1]/evil")!) == false)
    #expect(BoundedHTTPSClient.isSafeExternalHTTPSURL(URL(string: "https://192.168.1.5/evil")!) == false)
    #expect(BoundedHTTPSClient.isSafeExternalHTTPSURL(URL(string: "https://169.254.169.254/latest")!) == false)
    #expect(EnvironmentUpdateAlgorithms.parseGitHubRedirectLocationTag("https://github.com/astral-sh/uv/releases/tag/v0.14.2") == "0.14.2")
}

@Test("Protocol, Direction A tone/hero discipline, hostCapabilities gating, processSort persistence, and 7-day build cache protection")
func protocolVisualSpecPersistenceAndBuildCacheSafety() throws {
    let t0 = Date(timeIntervalSince1970: 8_000_000)
    let snap = makeFixtureSnapshot(now: t0)
    let opts = MonitorOptions()
    let allowedMenuBarTones: Set<String> = ["neutral", "healthy", "warning", "critical"]

    // 1. Menu bar tones strictly match PluginMenuBarTone across idle, updating, and optimizing phases
    let runningUpdate = EnvironmentUpdateUIState(
        phase: .updating(stepIndex: 1, totalSteps: 2, currentName: "ChatGPT", progressFraction: 0.4, updatedSoFar: 0, wasSilent: false),
        items: [],
        lastCheckedAt: t0
    )
    let runningOpt = OptimizationUIState(
        phase: .running(stepIndex: 2, totalSteps: 6, currentStep: .browserAndElectronCaches, progressFraction: 0.35, reclaimedBytesSoFar: 0, removedItemsSoFar: 0, startedAt: t0)
    )
    for (optState, updState) in [(OptimizationUIState.idle, EnvironmentUpdateUIState.empty), (.idle, runningUpdate), (runningOpt, .empty)] {
        let mb = MacMonitorPresenter.menuBarPayload(snapshot: snap, options: opts, locale: .en, optimization: optState, updates: updState, now: t0)
        let tone = try #require(mb["tone"] as? String)
        #expect(allowedMenuBarTones.contains(tone), "Invalid menuBar tone: \(tone)")
    }

    // 2. Main page NEVER emits more than 1 hero block even when both update & optimization finished recently
    let doneUpd = EnvironmentUpdateUIState(
        phase: .finished(
            summary: EnvironmentUpdateSummary(completedAt: t0, updatedCount: 1, deferredCount: 0, failedCount: 0, totalAttempted: 1, durationSeconds: 2.0, wasSilent: false, updatedNames: ["ChatGPT", "uv"]),
            dismissed: false
        ),
        items: [],
        lastCheckedAt: t0
    )
    let doneOpt = OptimizationUIState(
        phase: .finished(
            summary: OptimizationSummary(completedAt: t0, succeededSteps: 6, totalSteps: 6, reclaimedBytes: 2_000_000, removedItems: 5, durationSeconds: 1.2, totalRuns: 1, lifetimeReclaimedBytes: 2_000_000),
            dismissed: false
        )
    )
    let pageEN = MacMonitorPresenter.pageDocument(
        snapshot: snap,
        options: opts,
        supportsBarsBlock: true,
        locale: .en,
        optimization: doneOpt,
        updates: doneUpd,
        now: t0
    )
    let pageBlocks = try #require(pageEN["blocks"] as? [[String: Any]])
    let heroBlocks = pageBlocks.filter { ($0["type"] as? String) == "hero" }
    #expect(heroBlocks.count == 1)
    // English list joiner uses ", " instead of Chinese "、"
    let heroSub = try #require(heroBlocks[0]["subtitle"] as? String)
    #expect(heroSub.contains("ChatGPT, uv"))
    #expect(!heroSub.contains("、"))

    // 3. Server respects `hostCapabilities` (`ui.bars`) and persists `processSort` across restarts
    let dataDir = try makeIsolatedTempDir("server-prefs")
    defer { try? FileManager.default.removeItem(at: dataDir) }

    let captured1 = CapturedMessages()
    let server1 = MacMonitorServer(collector: MockCollector(snapshot: snap), writer: { captured1.append($0) }, enableTimer: false)
    server1.handleMessageSync([
        "id": "h1",
        "method": "plugin.handshake",
        "params": [
            "hostVersion": "1.1.0",
            "hostCapabilities": ["ui.bars", "ui.bentoMetrics"],
            "dataDirectory": dataDir.path,
        ],
    ], now: t0)
    server1.handleMessageSync(["id": "p1", "method": "page.render", "params": [:]], now: t0.addingTimeInterval(0.05))
    let p1 = try #require(captured1.all().first { ($0["id"] as? String) == "p1" }?["result"] as? [String: Any])
    let p1Blocks = try #require(p1["blocks"] as? [[String: Any]])
    #expect(p1Blocks.contains { ($0["type"] as? String) == "bars" } == true)

    // Toggle sort to memory -> persisted in dataDirectory/ui-prefs.json
    server1.handleMessageSync(["id": "s1", "method": "page.action", "params": ["actionId": "toggle-sort"]], now: t0.addingTimeInterval(0.1))

    let captured2 = CapturedMessages()
    let server2 = MacMonitorServer(collector: MockCollector(snapshot: snap), writer: { captured2.append($0) }, enableTimer: false)
    server2.handleMessageSync([
        "id": "h2",
        "method": "plugin.handshake",
        "params": [
            "hostVersion": "1.4.0",
            "hostCapabilities": ["ui.bentoMetrics"], // explicitly without ui.bars
            "dataDirectory": dataDir.path,
        ],
    ], now: t0.addingTimeInterval(1.0))
    server2.handleMessageSync(["id": "p2", "method": "page.render", "params": [:]], now: t0.addingTimeInterval(1.05))
    let p2 = try #require(captured2.all().first { ($0["id"] as? String) == "p2" }?["result"] as? [String: Any])
    let p2Blocks = try #require(p2["blocks"] as? [[String: Any]])
    #expect(p2Blocks.contains { ($0["type"] as? String) == "bars" } == false)
    let procsBlock = try #require(p2Blocks.first { ($0["id"] as? String) == "page-processes" })
    #expect((procsBlock["title"] as? String)?.contains("内存") == true)

    // 4. Build cache 7-day protection: hot go-build cache (2h old) stays warm; stale cache (10d old) is reclaimed
    let fakeHome = try makeIsolatedTempDir("dev-cache-age")
    defer { try? FileManager.default.removeItem(at: fakeHome) }
    let fm = FileManager.default
    let goCache = fakeHome.appendingPathComponent("Library/Caches/go-build", isDirectory: true)
    try fm.createDirectory(at: goCache, withIntermediateDirectories: true)
    let hotObj = goCache.appendingPathComponent("hot.a")
    let staleObj = goCache.appendingPathComponent("stale.a")
    try Data(repeating: 0x01, count: 4096).write(to: hotObj)
    try Data(repeating: 0x02, count: 8192).write(to: staleObj)
    try fm.setAttributes([.modificationDate: t0.addingTimeInterval(-7200)], ofItemAtPath: hotObj.path)
    try fm.setAttributes([.modificationDate: t0.addingTimeInterval(-10 * 86_400)], ofItemAtPath: staleObj.path)

    let devPlan = SafeDirectorySweeper.planDeveloperToolCacheCleanup(homeDirectory: fakeHome, now: t0)
    let devRes = SafeDirectorySweeper.execute(plan: devPlan)
    #expect(devRes.removedCount == 1)
    #expect(devRes.reclaimedBytes == 8192)
    #expect(fm.fileExists(atPath: hotObj.path))
    #expect(!fm.fileExists(atPath: staleObj.path))
}

@Test("Zero-state display discovery finds external monitors disabled before plugin upgrade with zero false positives on unused pipes")
func zeroStateDisabledExternalDisplayDiscovery() {
    let builtin = RawDisplayDescriptor(
        id: 1,
        isBuiltin: true,
        isActive: true,
        isOnline: true,
        isMain: true,
        vendorID: 1552,
        modelID: 41_000,
        physicalWidthMM: 302,
        physicalHeightMM: 196,
        hasNonZeroUUID: true,
        ioLocation: "IOService:/AppleARMPE/disp0/IOMobileFramebufferShim",
        productName: "Color LCD"
    )
    let studioSig = PhysicalExternalDisplaySignature(
        vendorID: 1552,
        productID: 44_001,
        productName: "Studio Display",
        transport: "DP"
    )

    // Case 1: Disabled on v2.0.1 (no persisted trackedDisabledIDs!), left CGGetOnlineDisplayList,
    // physicalSize dropped to (0, 0), but CoreDisplay still has VendorID/UUID + IOMobileFramebuffer signature.
    let disabledWithInfo = RawDisplayDescriptor(
        id: 2,
        isBuiltin: false,
        isActive: false,
        isOnline: false,
        vendorID: 1552,
        modelID: 44_001,
        physicalWidthMM: 0,
        physicalHeightMM: 0,
        hasNonZeroUUID: true,
        transportType: 1,
        ioLocation: "IOService:/AppleARMPE/dispext0/IOMobileFramebufferShim",
        productName: "Studio Display"
    )
    let topo1 = DisplayPowerControllerLogic.classifyDisplays(
        rawDisplays: [builtin, disabledWithInfo],
        onlineIDs: [1],
        trackedDisabledIDs: [],
        hardwareSignaturesAvailable: true,
        hardwareSignatures: [studioSig]
    )
    #expect(topo1.activeExternalIDs.isEmpty)
    #expect(topo1.inactiveExternalIDs == [2])
    #expect(topo1.externalNames == ["Studio Display"])

    // Case 2: WindowServer zeroed out VendorID & UUID on the disabled CGS slot (id=2) and there is another
    // empty dispext pipe (id=3), while IOMobileFramebuffer still reports 1 physically wired DP monitor!
    let zeroedExtPipe1 = RawDisplayDescriptor(
        id: 2,
        isBuiltin: false,
        isActive: false,
        isOnline: false,
        vendorID: 0,
        modelID: 0,
        physicalWidthMM: 0,
        physicalHeightMM: 0,
        hasNonZeroUUID: false,
        transportType: 0,
        ioLocation: "IOService:/AppleARMPE/dispext0@28000000/IOMobileFramebufferShim"
    )
    let zeroedExtPipe2 = RawDisplayDescriptor(
        id: 3,
        isBuiltin: false,
        isActive: false,
        isOnline: false,
        vendorID: 0,
        modelID: 0,
        physicalWidthMM: 0,
        physicalHeightMM: 0,
        hasNonZeroUUID: false,
        transportType: 0,
        ioLocation: "IOService:/AppleARMPE/dispext1@0/IOMobileFramebufferShim"
    )
    let topo2 = DisplayPowerControllerLogic.classifyDisplays(
        rawDisplays: [builtin, zeroedExtPipe1, zeroedExtPipe2],
        onlineIDs: [1],
        trackedDisabledIDs: [],
        hardwareSignaturesAvailable: true,
        hardwareSignatures: [studioSig]
    )
    #expect(topo2.activeExternalIDs.isEmpty)
    #expect(topo2.inactiveExternalIDs == [2, 3])
    #expect(topo2.disabledExternalDisplayCountOverride == 1)
    #expect(topo2.externalNames == ["Studio Display"])

    // Verify LiveDisplayPowerController exposes exact count=1, shows "Enable External Display", and restores via candidates!
    let zeroStateBackend = MockDisplayHardwareBackend(topology: topo2)
    zeroStateBackend.onSetEnabled = { [weak zeroStateBackend] ids, enabled in
        guard enabled else { return ids }
        // Only pipe 2 actually wakes; pipe 3 is empty and returns failure.
        let woke = ids.filter { $0 == 2 }
        if !woke.isEmpty {
            zeroStateBackend?.topology = DisplayTopologySnapshot(
                allOnlineIDs: [1, 2],
                hasBuiltinActive: true,
                activeExternalIDs: [2],
                inactiveExternalIDs: [],
                externalNames: ["Studio Display"],
                mainDisplayID: 1
            )
        }
        return woke
    }
    let ctrl = LiveDisplayPowerController(backend: zeroStateBackend)
    let stBefore = ctrl.currentState(now: .now)
    #expect(stBefore.hasAnyExternalDisplay == true)
    #expect(stBefore.externalDisplaySessionDisabled == true)
    #expect(stBefore.disabledExternalDisplayCount == 1)
    let wakeRes = ctrl.toggleOrSleepExternalDisplay(now: .now)
    #expect(wakeRes.success == true)
    #expect(wakeRes.mode == "external_enabled")
    let stAfter = ctrl.currentState(now: .now)
    #expect(stAfter.externalDisplaySessionDisabled == false)
    #expect(stAfter.activeExternalDisplayCount == 1)

    // Case 3: MacBook with NO external monitor plugged in + 2 unused dispext pipes -> ZERO false positives!
    let topoUnplugged = DisplayPowerControllerLogic.classifyDisplays(
        rawDisplays: [builtin, zeroedExtPipe1, zeroedExtPipe2],
        onlineIDs: [1],
        trackedDisabledIDs: [],
        hardwareSignaturesAvailable: true,
        hardwareSignatures: []
    )
    #expect(topoUnplugged.activeExternalIDs.isEmpty)
    #expect(topoUnplugged.inactiveExternalIDs.isEmpty)
    #expect(topoUnplugged.disabledExternalDisplayCountOverride == nil)

    // Case 4: Virtual dummy & AirPlay inactive entries are strictly rejected even with non-zero UUID!
    let virtualInactive = RawDisplayDescriptor(
        id: 9,
        isBuiltin: false,
        isActive: false,
        isOnline: true,
        vendorID: 1234,
        modelID: 5678,
        physicalWidthMM: 500,
        physicalHeightMM: 300,
        isVirtualDevice: true,
        hasNonZeroUUID: true,
        ioLocation: "IOService:/virtual/dispext9"
    )
    let airplayInactive = RawDisplayDescriptor(
        id: 10,
        isBuiltin: false,
        isActive: false,
        isOnline: true,
        vendorID: 1552,
        modelID: 9999,
        physicalWidthMM: 500,
        physicalHeightMM: 300,
        isAirPlay: true,
        hasNonZeroUUID: true,
        ioLocation: "IOService:/airplay/dispext10"
    )
    let topoVirtual = DisplayPowerControllerLogic.classifyDisplays(
        rawDisplays: [builtin, virtualInactive, airplayInactive],
        onlineIDs: [1, 9, 10],
        trackedDisabledIDs: [],
        hardwareSignaturesAvailable: true,
        hardwareSignatures: []
    )
    #expect(topoVirtual.activeExternalIDs.isEmpty)
    #expect(topoVirtual.inactiveExternalIDs.isEmpty)
}
