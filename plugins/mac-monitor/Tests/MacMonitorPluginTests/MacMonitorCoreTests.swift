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
    #expect(obj["version"] as? String == "2.2.10")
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

// MARK: - Silent One-Click Optimization, Safety Guardrails & Bilingual Tests

private final class MockOptimizationRunner: OptimizationCommandRunning, @unchecked Sendable {
    private let lock = NSLock()
    var calls: [(executable: String, arguments: [String])] = []
    var receivedCancellation = false
    var shouldSucceed: @Sendable (String, [String]) -> Bool = { _, _ in true }

    func runCommand(
        executable: String,
        arguments: [String],
        timeoutSeconds: Double,
        cancellation: CommandCancellation?
    ) -> Bool {
        lock.withLock {
            calls.append((executable, arguments))
            if cancellation != nil {
                receivedCancellation = true
            }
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

    // 1. Stale inactive .savedState -> MUST be planned & removed (all interior files old too)
    let staleApp = savedDir.appendingPathComponent("com.example.stale.savedState", isDirectory: true)
    try fm.createDirectory(at: staleApp, withIntermediateDirectories: true)
    let stalePlist = staleApp.appendingPathComponent("windows.plist")
    try Data(repeating: 0x41, count: 4096).write(to: stalePlist)
    try fm.setAttributes([.modificationDate: oldDate], ofItemAtPath: stalePlist.path)
    try fm.setAttributes([.modificationDate: oldDate], ofItemAtPath: staleApp.path)

    // 1b. .savedState whose folder mtime is old BUT interior windows.plist is recent -> MUST be preserved!
    let staleFolderFreshChild = savedDir.appendingPathComponent("com.example.freshchild.savedState", isDirectory: true)
    try fm.createDirectory(at: staleFolderFreshChild, withIntermediateDirectories: true)
    let freshChildPlist = staleFolderFreshChild.appendingPathComponent("windows.plist")
    try Data(repeating: 0x44, count: 4096).write(to: freshChildPlist)
    try fm.setAttributes([.modificationDate: recentDate], ofItemAtPath: freshChildPlist.path)
    try fm.setAttributes([.modificationDate: oldDate], ofItemAtPath: staleFolderFreshChild.path)

    // 2. Old .savedState belonging to currently running app -> MUST be preserved
    let runningApp = savedDir.appendingPathComponent("com.example.active.savedState", isDirectory: true)
    try fm.createDirectory(at: runningApp, withIntermediateDirectories: true)
    let runningPlist = runningApp.appendingPathComponent("windows.plist")
    try Data(repeating: 0x42, count: 4096).write(to: runningPlist)
    try fm.setAttributes([.modificationDate: oldDate], ofItemAtPath: runningPlist.path)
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
    #expect(savedPlan.totalBytes >= 4096)

    let savedResult = SafeDirectorySweeper.execute(plan: savedPlan, allowedBaseDirectory: savedDir)
    #expect(savedResult.removedCount == 1)
    #expect(savedResult.reclaimedBytes >= 4096)
    #expect(!fm.fileExists(atPath: staleApp.path))
    #expect(fm.fileExists(atPath: staleFolderFreshChild.path))
    #expect(fm.fileExists(atPath: runningApp.path))
    #expect(fm.fileExists(atPath: freshApp.path))
    #expect(fm.fileExists(atPath: secretFile.path))

    // Diagnostic reports tests
    let oldIPS = diagDir.appendingPathComponent("app-2026-01-01.ips")
    let recentCrash = diagDir.appendingPathComponent("app-recent.crash")
    let unrelatedTxt = diagDir.appendingPathComponent("notes.txt")
    try Data(repeating: 0x55, count: 4096).write(to: oldIPS)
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
    #expect(diagResult.reclaimedBytes >= 4096)
    #expect(!fm.fileExists(atPath: oldIPS.path))
    #expect(fm.fileExists(atPath: recentCrash.path))
    #expect(fm.fileExists(atPath: unrelatedTxt.path))

    // Rotated user logs (.log.1 & dated) should be matched while unrelated files stay untouched
    let logsDir = root.appendingPathComponent("Logs", isDirectory: true)
    let subLogDir = logsDir.appendingPathComponent("AppA/nested", isDirectory: true)
    try fm.createDirectory(at: subLogDir, withIntermediateDirectories: true)
    let rotatedLog = subLogDir.appendingPathComponent("worker.log.1")
    let datedLog = subLogDir.appendingPathComponent("worker.log.2026-01-01")
    let nonLog = subLogDir.appendingPathComponent("state.json")
    try Data(repeating: 0x61, count: 4096).write(to: rotatedLog)
    try Data(repeating: 0x62, count: 4096).write(to: datedLog)
    try Data("{}".utf8).write(to: nonLog)
    try fm.setAttributes([.modificationDate: oldDate], ofItemAtPath: rotatedLog.path)
    try fm.setAttributes([.modificationDate: oldDate], ofItemAtPath: datedLog.path)
    try fm.setAttributes([.modificationDate: oldDate], ofItemAtPath: nonLog.path)

    let logPlan = SafeDirectorySweeper.planGeneralUserLogsCleanup(logsDirectory: logsDir, now: now, minAgeDays: 7)
    let logRes = SafeDirectorySweeper.execute(plan: logPlan, allowedBaseDirectory: logsDir)
    #expect(logRes.removedCount == 2)
    #expect(!fm.fileExists(atPath: rotatedLog.path))
    #expect(!fm.fileExists(atPath: datedLog.path))
    #expect(fm.fileExists(atPath: nonLog.path))
}

@Test("Browser, Electron, dev, and AI artifact sweepers protect running apps, nested active caches, hardlinks, and completed models")
func deepCacheSweepersProtectUserData() throws {
    let fakeHome = try makeIsolatedTempDir("deep-caches")
    defer { try? FileManager.default.removeItem(at: fakeHome) }
    let fm = FileManager.default
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let oldTime = now.addingTimeInterval(-3600) // 1 hour ago (> 60s grace)
    let twoDaysAgo = now.addingTimeInterval(-2 * 86_400) // 2 days ago (< 7d build cache cutoff)
    let veryOldTime = now.addingTimeInterval(-25 * 86_400) // 25 days ago
    let recentWriteTime = now.addingTimeInterval(-10) // 10s ago (< 60s grace -> MUST skip)

    // 1. Running Chrome -> MUST be skipped completely and reported in skippedRunningAppNames
    let chromeCacheData = fakeHome.appendingPathComponent("Library/Caches/Google/Chrome/Default/Cache/Cache_Data", isDirectory: true)
    try fm.createDirectory(at: chromeCacheData, withIntermediateDirectories: true)
    let chromeBlob = chromeCacheData.appendingPathComponent("f_00001")
    try Data(repeating: 0xAA, count: 16_384).write(to: chromeBlob)
    try fm.setAttributes([.modificationDate: veryOldTime], ofItemAtPath: chromeBlob.path)

    // 2. Inactive Electron app (Cherry Studio) with nested Code Cache/js (old dir mtime, one fresh + one old file)
    //    AND sensitive Cookies + Local Storage (MUST NEVER touch logins!)
    let cherryDir = fakeHome.appendingPathComponent("Library/Application Support/Cherry Studio", isDirectory: true)
    let cherryGPU = cherryDir.appendingPathComponent("GPUCache", isDirectory: true)
    let cherryCodeJS = cherryDir.appendingPathComponent("Code Cache/js", isDirectory: true)
    let cherryStorage = cherryDir.appendingPathComponent("Local Storage", isDirectory: true)
    try fm.createDirectory(at: cherryGPU, withIntermediateDirectories: true)
    try fm.createDirectory(at: cherryCodeJS, withIntermediateDirectories: true)
    try fm.createDirectory(at: cherryStorage, withIntermediateDirectories: true)
    let gpuEntry = cherryGPU.appendingPathComponent("data_0")
    let oldJS = cherryCodeJS.appendingPathComponent("old.bin")
    let freshJS = cherryCodeJS.appendingPathComponent("fresh.bin")
    let cookiesFile = cherryDir.appendingPathComponent("Cookies")
    let localStorageFile = cherryStorage.appendingPathComponent("auth.ldb")
    try Data(repeating: 0xCC, count: 8_192).write(to: gpuEntry)
    try Data(repeating: 0xCD, count: 4_096).write(to: oldJS)
    try Data(repeating: 0xCE, count: 4_096).write(to: freshJS)
    try Data("session-cookie".utf8).write(to: cookiesFile)
    try Data("auth-token".utf8).write(to: localStorageFile)
    try fm.setAttributes([.modificationDate: oldTime], ofItemAtPath: gpuEntry.path)
    try fm.setAttributes([.modificationDate: oldTime], ofItemAtPath: oldJS.path)
    try fm.setAttributes([.modificationDate: recentWriteTime], ofItemAtPath: freshJS.path)
    try fm.setAttributes([.modificationDate: veryOldTime], ofItemAtPath: cherryCodeJS.path) // old parent dir mtime!
    try fm.setAttributes([.modificationDate: oldTime], ofItemAtPath: cookiesFile.path)
    try fm.setAttributes([.modificationDate: oldTime], ofItemAtPath: localStorageFile.path)

    // 3. Running Cursor -> MUST be skipped
    let cursorGPU = fakeHome.appendingPathComponent("Library/Application Support/Cursor/GPUCache", isDirectory: true)
    try fm.createDirectory(at: cursorGPU, withIntermediateDirectories: true)
    let cursorBlob = cursorGPU.appendingPathComponent("data_0")
    try Data(repeating: 0xC1, count: 8_192).write(to: cursorBlob)
    try fm.setAttributes([.modificationDate: veryOldTime], ofItemAtPath: cursorBlob.path)

    let browserPlan = SafeDirectorySweeper.planBrowserAndElectronCacheCleanup(
        homeDirectory: fakeHome,
        now: now,
        runningBundleIDs: ["com.google.chrome", "com.todesktop.230313mzl4w4u92"]
    )
    #expect(browserPlan.skippedRunningAppNames == ["Chrome", "Cursor"])
    let browserRes = SafeDirectorySweeper.execute(plan: browserPlan)
    #expect(browserRes.removedCount == 2)
    #expect(browserRes.reclaimedBytes == 8_192 + 4_096)
    // Running apps untouched
    #expect(fm.fileExists(atPath: chromeBlob.path))
    #expect(fm.fileExists(atPath: cursorBlob.path))
    // Inactive Cherry Studio stale cache removed, fresh nested file & logins untouched!
    #expect(fm.fileExists(atPath: cherryGPU.path))
    #expect(!fm.fileExists(atPath: gpuEntry.path))
    #expect(!fm.fileExists(atPath: oldJS.path))
    #expect(fm.fileExists(atPath: freshJS.path))
    #expect(fm.fileExists(atPath: cookiesFile.path))
    #expect(fm.fileExists(atPath: localStorageFile.path))

    // 4. Developer caches:
    //    (a) Homebrew download archive (removed) vs Homebrew/api metadata (preserved)
    let brewDir = fakeHome.appendingPathComponent("Library/Caches/Homebrew", isDirectory: true)
    let brewAPIDir = brewDir.appendingPathComponent("api", isDirectory: true)
    try fm.createDirectory(at: brewAPIDir, withIntermediateDirectories: true)
    let bottle = brewDir.appendingPathComponent("foo.bottle.tar.gz")
    let brewAPI = brewAPIDir.appendingPathComponent("formula.jws.json")
    try Data(repeating: 0xDD, count: 32_768).write(to: bottle)
    try Data(repeating: 0xD1, count: 8_192).write(to: brewAPI)
    try fm.setAttributes([.modificationDate: oldTime], ofItemAtPath: bottle.path)
    try fm.setAttributes([.modificationDate: veryOldTime], ofItemAtPath: brewAPI.path)

    //    (b) Xcode DerivedData:
    //        - OldApp: both dir and all interior files are 25d old -> REMOVED
    //        - ActiveOldRoot: top-level dir mtime is 25d old, BUT nested Build/Intermediates.noindex/unit.o is 2d old -> PRESERVED!
    let staleDD = fakeHome.appendingPathComponent("Library/Developer/Xcode/DerivedData/OldApp-abc", isDirectory: true)
    let activeOldRootDD = fakeHome.appendingPathComponent("Library/Developer/Xcode/DerivedData/ActiveApp-xyz", isDirectory: true)
    let activeNestedBuild = activeOldRootDD.appendingPathComponent("Build/Intermediates.noindex", isDirectory: true)
    try fm.createDirectory(at: staleDD, withIntermediateDirectories: true)
    try fm.createDirectory(at: activeNestedBuild, withIntermediateDirectories: true)
    let staleObj = staleDD.appendingPathComponent("Build.o")
    let activeObj = activeNestedBuild.appendingPathComponent("unit.o")
    try Data(repeating: 0xEE, count: 12_288).write(to: staleObj)
    try Data(repeating: 0xFF, count: 12_288).write(to: activeObj)
    try fm.setAttributes([.modificationDate: veryOldTime], ofItemAtPath: staleObj.path)
    try fm.setAttributes([.modificationDate: veryOldTime], ofItemAtPath: staleDD.path)
    try fm.setAttributes([.modificationDate: twoDaysAgo], ofItemAtPath: activeObj.path)
    try fm.setAttributes([.modificationDate: veryOldTime], ofItemAtPath: activeOldRootDD.path)

    //    (c) Nested `.npm/_cacache/content-v2`: old parent dir mtime, 1 fresh file (2d) + 1 stale file (25d)
    let npmContent = fakeHome.appendingPathComponent(".npm/_cacache/content-v2/sha512/aa", isDirectory: true)
    try fm.createDirectory(at: npmContent, withIntermediateDirectories: true)
    let npmFresh = npmContent.appendingPathComponent("fresh_pkg")
    let npmStale = npmContent.appendingPathComponent("stale_pkg")
    try Data(repeating: 0x12, count: 4_096).write(to: npmFresh)
    try Data(repeating: 0x13, count: 4_096).write(to: npmStale)
    try fm.setAttributes([.modificationDate: twoDaysAgo], ofItemAtPath: npmFresh.path)
    try fm.setAttributes([.modificationDate: veryOldTime], ofItemAtPath: npmStale.path)
    try fm.setAttributes([.modificationDate: veryOldTime], ofItemAtPath: fakeHome.appendingPathComponent(".npm/_cacache/content-v2").path)

    //    (d) Active `go-build/0a` shard (recent dir mtime) containing stale file + fresh file
    let goShard = fakeHome.appendingPathComponent("Library/Caches/go-build/0a", isDirectory: true)
    try fm.createDirectory(at: goShard, withIntermediateDirectories: true)
    let goStale = goShard.appendingPathComponent("old-a")
    let goFresh = goShard.appendingPathComponent("new-a")
    try Data(repeating: 0x21, count: 4_096).write(to: goStale)
    try Data(repeating: 0x22, count: 4_096).write(to: goFresh)
    try fm.setAttributes([.modificationDate: veryOldTime], ofItemAtPath: goStale.path)
    try fm.setAttributes([.modificationDate: twoDaysAgo], ofItemAtPath: goFresh.path)

    //    (e) Hardlinked cache file (linkCount == 2): removed from cache without harming external link, reports 0 reclaimed bytes
    let externalProjectFile = fakeHome.appendingPathComponent("MyProject/node_modules/shared.bin")
    try fm.createDirectory(at: externalProjectFile.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(repeating: 0x77, count: 16_384).write(to: externalProjectFile)
    let pnpmCache = fakeHome.appendingPathComponent("Library/Caches/pnpm/hardlinked.bin")
    try fm.createDirectory(at: pnpmCache.deletingLastPathComponent(), withIntermediateDirectories: true)
    try fm.linkItem(at: externalProjectFile, to: pnpmCache)
    try fm.setAttributes([.modificationDate: veryOldTime], ofItemAtPath: pnpmCache.path)

    let devPlan = SafeDirectorySweeper.planDeveloperToolCacheCleanup(homeDirectory: fakeHome, now: now, derivedDataMinAgeDays: 14)
    let devRes = SafeDirectorySweeper.execute(plan: devPlan)
    #expect(devRes.removedCount == 5) // bottle + staleDD + npmStale + goStale + hardlinked pnpm file
    // Hardlinked file MUST contribute 0 bytes to reclaimedBytes!
    #expect(devRes.reclaimedBytes == 32_768 + 12_288 + 4_096 + 4_096)
    #expect(!fm.fileExists(atPath: bottle.path))
    #expect(fm.fileExists(atPath: brewAPI.path))
    #expect(!fm.fileExists(atPath: staleDD.path))
    #expect(fm.fileExists(atPath: activeOldRootDD.path))
    #expect(fm.fileExists(atPath: activeObj.path))
    #expect(!fm.fileExists(atPath: npmStale.path))
    #expect(fm.fileExists(atPath: npmFresh.path))
    #expect(!fm.fileExists(atPath: goStale.path))
    #expect(fm.fileExists(atPath: goFresh.path))
    #expect(!fm.fileExists(atPath: pnpmCache.path))
    #expect(fm.fileExists(atPath: externalProjectFile.path))

    // 5. AI model download partials: clean >24h `.incomplete` & `-partial`, NEVER touch active partials or completed weights
    let hfBlobs = fakeHome.appendingPathComponent(".cache/huggingface/hub/models--qwen--test/blobs", isDirectory: true)
    let ollamaBlobs = fakeHome.appendingPathComponent(".ollama/models/blobs", isDirectory: true)
    try fm.createDirectory(at: hfBlobs, withIntermediateDirectories: true)
    try fm.createDirectory(at: ollamaBlobs, withIntermediateDirectories: true)
    let staleHFPartial = hfBlobs.appendingPathComponent("abc123.incomplete")
    let activeHFPartial = hfBlobs.appendingPathComponent("def456.incomplete")
    let completedHFWeight = hfBlobs.appendingPathComponent("sha256-completed-model")
    let staleOllamaPartial = ollamaBlobs.appendingPathComponent("sha256-aaa-partial-0")
    let completedOllamaWeight = ollamaBlobs.appendingPathComponent("sha256-bbb")
    try Data(repeating: 0x91, count: 8_192).write(to: staleHFPartial)
    try Data(repeating: 0x92, count: 8_192).write(to: activeHFPartial)
    try Data(repeating: 0x93, count: 8_192).write(to: completedHFWeight)
    try Data(repeating: 0x94, count: 8_192).write(to: staleOllamaPartial)
    try Data(repeating: 0x95, count: 8_192).write(to: completedOllamaWeight)
    try fm.setAttributes([.modificationDate: twoDaysAgo], ofItemAtPath: staleHFPartial.path)
    try fm.setAttributes([.modificationDate: oldTime], ofItemAtPath: activeHFPartial.path)
    try fm.setAttributes([.modificationDate: veryOldTime], ofItemAtPath: completedHFWeight.path)
    try fm.setAttributes([.modificationDate: twoDaysAgo], ofItemAtPath: staleOllamaPartial.path)
    try fm.setAttributes([.modificationDate: veryOldTime], ofItemAtPath: completedOllamaWeight.path)

    let aiPlan = SafeDirectorySweeper.planAIToolArtifactsCleanup(homeDirectory: fakeHome, now: now, minAgeHours: 24)
    let aiRes = SafeDirectorySweeper.execute(plan: aiPlan)
    #expect(aiRes.removedCount == 2)
    #expect(aiRes.reclaimedBytes == 16_384)
    #expect(!fm.fileExists(atPath: staleHFPartial.path))
    #expect(!fm.fileExists(atPath: staleOllamaPartial.path))
    #expect(fm.fileExists(atPath: activeHFPartial.path))
    #expect(fm.fileExists(atPath: completedHFWeight.path))
    #expect(fm.fileExists(atPath: completedOllamaWeight.path))
}

@Test("SystemOptimizationCoordinator runs honest passwordless pipeline, throttles weekly lsregister, reports breakdowns, and persists history")
func optimizationCoordinatorPipelineAndPersistence() throws {
    let root = try makeIsolatedTempDir("coord")
    defer { try? FileManager.default.removeItem(at: root) }

    let fakeHome = root.appendingPathComponent("Home", isDirectory: true)
    let brewDir = fakeHome.appendingPathComponent("Library/Caches/Homebrew", isDirectory: true)
    let chromeCache = fakeHome.appendingPathComponent("Library/Caches/Google/Chrome/Default/Cache/Cache_Data", isDirectory: true)
    let savedDir = fakeHome.appendingPathComponent("Library/Saved Application State", isDirectory: true)
    let diagDir = fakeHome.appendingPathComponent("Library/Logs/DiagnosticReports", isDirectory: true)
    let logsDir = fakeHome.appendingPathComponent("Library/Logs", isDirectory: true)
    let dataDir = root.appendingPathComponent("PluginData", isDirectory: true)
    try FileManager.default.createDirectory(at: brewDir, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: chromeCache, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: savedDir, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: diagDir, withIntermediateDirectories: true)

    let oldBottle = brewDir.appendingPathComponent("demo.bottle.tar.gz")
    let oldIPS = diagDir.appendingPathComponent("stale.ips")
    let chromeFile = chromeCache.appendingPathComponent("f_001")
    try Data(repeating: 0x22, count: 65_536).write(to: oldBottle)
    try Data(repeating: 0x33, count: 8_192).write(to: oldIPS)
    try Data(repeating: 0x44, count: 16_384).write(to: chromeFile)
    try FileManager.default.setAttributes(
        [.modificationDate: Date.now.addingTimeInterval(-30 * 86_400)],
        ofItemAtPath: oldBottle.path
    )
    try FileManager.default.setAttributes(
        [.modificationDate: Date.now.addingTimeInterval(-30 * 86_400)],
        ofItemAtPath: oldIPS.path
    )
    try FileManager.default.setAttributes(
        [.modificationDate: Date.now.addingTimeInterval(-30 * 86_400)],
        ofItemAtPath: chromeFile.path
    )

    let runner = MockOptimizationRunner()
    let coordinator = SystemOptimizationCoordinator(
        commandRunner: runner,
        runningAppsProvider: MockRunningAppsProvider(ids: ["com.apple.finder", "com.google.chrome"]),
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

    let tRun1 = Date.now
    let start = coordinator.startIfEligible(
        now: tRun1,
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
    #expect(summary.skippedRunningAppNames == ["Chrome"])
    #expect(summary.didCompactLaunchServices == true)
    #expect(summary.breakdowns.count == 6)
    #expect(summary.breakdowns.first { $0.kind == .developerToolCaches }?.reclaimedBytes == 65_536)
    #expect(summary.breakdowns.first { $0.kind == .staleLogsAndStates }?.reclaimedBytes == 8_192)
    // Chrome was running so its cache MUST remain untouched
    #expect(FileManager.default.fileExists(atPath: chromeFile.path))
    let fractions = box.lock.withLock { box.observedFractions }
    #expect(fractions.count >= 4)
    #expect((fractions.last ?? 0) > (fractions.first ?? 1))

    // Strictly passwordless & zero placebo commands: ONLY weekly lsregister -gc (with CommandCancellation!)
    let calls = runner.recordedCalls()
    #expect(calls.count == 1)
    #expect(calls[0].executable.hasSuffix("/lsregister") && calls[0].arguments == ["-gc"])
    #expect(runner.receivedCancellation == true)
    #expect(calls.allSatisfy {
        !$0.executable.contains("osascript") &&
        !$0.executable.contains("sudo") &&
        !$0.executable.contains("purge") &&
        !$0.executable.contains("killall") &&
        !$0.executable.contains("dscacheutil") &&
        !$0.executable.contains("qlmanage")
    })

    // Cooldown prevents immediate double-tap AND records visible cooldownNotice
    let second = coordinator.startIfEligible(now: Date.now, locale: .zhHans, onStateChange: { _ in }, onCompleted: { _ in })
    if case .coolingDown = second {
        #expect(coordinator.currentState(now: .now).activeCooldownNotice(now: .now) != nil)
    } else {
        Issue.record("Expected coolingDown, got \(second)")
    }

    // History persists across coordinator restart, and a second run within 7 days skips lsregister -gc (4 steps only!)
    let reloadedStore = OptimizationHistoryStore(dataDirectory: dataDir)
    #expect(reloadedStore.currentRecord().totalRuns == 1)
    #expect(reloadedStore.currentRecord().lifetimeReclaimedBytes == 65_536 + 8_192)
    #expect(reloadedStore.currentRecord().lastLaunchServicesGCAt != nil)

    let runner2 = MockOptimizationRunner()
    let coordinator2 = SystemOptimizationCoordinator(
        commandRunner: runner2,
        runningAppsProvider: MockRunningAppsProvider(ids: ["com.apple.finder"]),
        homeDirectory: fakeHome,
        savedStateDirectory: savedDir,
        diagnosticReportsDirectory: diagDir,
        userLogsDirectory: logsDir,
        cooldownSeconds: 10.0,
        minStepDurationSeconds: 0
    )
    coordinator2.configureDataDirectory(dataDir.path)
    // Persisted cooldown also applies right after restart
    let immediateAfterRestart = coordinator2.startIfEligible(now: Date.now, locale: .zhHans, onStateChange: { _ in }, onCompleted: { _ in })
    if case .coolingDown = immediateAfterRestart {
        #expect(true)
    } else {
        Issue.record("Expected persisted cooldown after restart, got \(immediateAfterRestart)")
    }

    // Running 1 hour later succeeds and skips weekly lsregister -gc (4 steps, 0 shell commands!)
    let done2 = DispatchSemaphore(value: 0)
    final class Box2: @unchecked Sendable { var summary: OptimizationSummary? }
    let box2 = Box2()
    let run2Outcome = coordinator2.startIfEligible(
        now: Date.now.addingTimeInterval(3600),
        locale: .en,
        onStateChange: { _ in },
        onCompleted: {
            box2.summary = $0
            done2.signal()
        }
    )
    #expect(run2Outcome == .started)
    #expect(done2.wait(timeout: .now() + 5.0) == .success)
    let summary2 = try #require(box2.summary)
    #expect(summary2.totalSteps == 5)
    #expect(summary2.succeededSteps == 5)
    #expect(summary2.didCompactLaunchServices == false)
    #expect(runner2.recordedCalls().isEmpty)
}

@Test("SystemOptimizationCoordinator fails closed on browser caches and saved states when running app inspection fails")
func optimizationCoordinatorFailsClosed() throws {
    let root = try makeIsolatedTempDir("failclosed")
    defer { try? FileManager.default.removeItem(at: root) }

    let fakeHome = root.appendingPathComponent("Home", isDirectory: true)
    let chromeCache = fakeHome.appendingPathComponent("Library/Caches/Google/Chrome/Default/Cache/Cache_Data", isDirectory: true)
    let savedDir = fakeHome.appendingPathComponent("Library/Saved Application State", isDirectory: true)
    let diagDir = fakeHome.appendingPathComponent("Library/Logs/DiagnosticReports", isDirectory: true)
    let logsDir = fakeHome.appendingPathComponent("Library/Logs", isDirectory: true)
    try FileManager.default.createDirectory(at: chromeCache, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: savedDir, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: diagDir, withIntermediateDirectories: true)

    let chromeFile = chromeCache.appendingPathComponent("f_001")
    try Data(repeating: 0xAA, count: 4096).write(to: chromeFile)
    try FileManager.default.setAttributes(
        [.modificationDate: Date.now.addingTimeInterval(-60 * 86_400)],
        ofItemAtPath: chromeFile.path
    )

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
    // aiUpdaterResiduals, browserAndElectronCaches, aiToolArtifacts, and staleLogsAndStates fail closed when running app inspection returns nil
    #expect(summary.succeededSteps == 2)
    #expect(summary.totalSteps == 6)
    #expect(FileManager.default.fileExists(atPath: stale.path))
    #expect(FileManager.default.fileExists(atPath: chromeFile.path))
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

    // Trigger optimize-now -> returns immediately with compact left-icon + right-operation row (ZERO long progress bar!)
    server.handleMessageSync([
        "id": "a1",
        "method": "page.action",
        "params": ["actionId": "optimize-now"],
    ], now: t0)
    let actionDoc = try #require(captured.all().first { ($0["id"] as? String) == "a1" }?["result"] as? [String: Any])
    let actionBlocks = try #require(actionDoc["blocks"] as? [[String: Any]])
    let runningBlock = try #require(actionBlocks.first { ($0["id"] as? String) == "opt-status" })
    #expect(runningBlock["type"] as? String == "list")
    #expect(runningBlock["layout"] as? String == "compact")
    #expect(runningBlock["progress"] == nil)
    let runningRows = try #require(runningBlock["rows"] as? [[String: Any]])
    let runningRow = try #require(runningRows.first)
    #expect(runningRow["symbol"] as? String == "arrow.triangle.2.circlepath")
    #expect(runningRow["badgeTone"] as? String == "accent")
    #expect(runningRow["progress"] == nil)

    // Wait briefly for async mock optimization to finish
    let deadline = Date.now.addingTimeInterval(3.0)
    while coordinator.currentState(now: .now).isRunning && Date.now < deadline {
        Thread.sleep(forTimeInterval: 0.02)
    }

    // Completed compact row shows checkmark + freed space readout (still zero long progress bar!)
    server.handleMessageSync(["id": "p1", "method": "page.render", "params": [:]], now: .now)
    let page1 = try #require(captured.all().first { ($0["id"] as? String) == "p1" }?["result"] as? [String: Any])
    let blocks1 = try #require(page1["blocks"] as? [[String: Any]])
    let doneBlock = try #require(blocks1.first { ($0["id"] as? String) == "opt-status" })
    #expect(doneBlock["type"] as? String == "list")
    #expect(doneBlock["progress"] == nil)
    let doneRow = try #require((doneBlock["rows"] as? [[String: Any]])?.first)
    #expect(doneRow["symbol"] as? String == "checkmark.circle")
    #expect(doneRow["badgeTone"] as? String == "success")
    #expect((doneRow["title"] as? String)?.contains("2 MB") == true)

    // Menu bar immediately shows the 3s green completion pulse
    server.handleMessageSync(["id": "mb1", "method": "menubar.render", "params": [:]], now: .now)
    let mb1 = try #require(captured.all().first { ($0["id"] as? String) == "mb1" }?["result"] as? [String: Any])
    #expect(mb1["symbol"] as? String == "checkmark.circle")
    #expect(mb1["gaugeFraction"] as? Double == 1.0)
    #expect((mb1["standardText"] as? String)?.contains("2 MB") == true)

    // Live switch to English via plugin.localeChanged -> compact status & actions switch immediately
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
    let enDoneBlock = try #require(enBlocks.first { ($0["id"] as? String) == "opt-status" })
    let enDoneRow = try #require((enDoneBlock["rows"] as? [[String: Any]])?.first)
    #expect((enDoneRow["title"] as? String)?.contains("Freed 2 MB") == true)

    // Dismiss hides status immediately
    server.handleMessageSync([
        "id": "a2",
        "method": "page.action",
        "params": ["actionId": "optimize-dismiss"],
    ], now: .now)
    let dismissedDoc = try #require(captured.all().first { ($0["id"] as? String) == "a2" }?["result"] as? [String: Any])
    let dismissedBlocks = try #require(dismissedDoc["blocks"] as? [[String: Any]])
    #expect(dismissedBlocks.contains { ($0["id"] as? String) == "opt-status" } == false)
}

@Test("Optimization UI shows transparent breakdown, honest clean status, running-app hint, and visible cooldown feedback")
func optimizationUIHonestAndTransparentPresentation() throws {
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    // 1. Breakdown + skipped running apps rendered clearly in zh-Hans and en (compact list, zero progress bar)
    let richSummary = OptimizationSummary(
        completedAt: t0,
        succeededSteps: 5,
        totalSteps: 5,
        reclaimedBytes: 524_288_000,
        removedItems: 42,
        durationSeconds: 1.3,
        totalRuns: 3,
        lifetimeReclaimedBytes: 1_610_612_736,
        breakdowns: [
            OptimizationCategoryBreakdown(kind: .aiUpdaterResiduals, reclaimedBytes: 419_430_400, removedItems: 30),
            OptimizationCategoryBreakdown(kind: .browserAndElectronCaches, reclaimedBytes: 104_857_600, removedItems: 12, skippedRunningApps: 2),
        ],
        skippedRunningAppNames: ["Chrome", "Cursor"],
        didCompactLaunchServices: false
    )
    let richState = OptimizationUIState(phase: .finished(summary: richSummary, dismissed: false), totalRuns: 3, lifetimeReclaimedBytes: 1_610_612_736)
    let zhBlock = try #require(MacMonitorPresenter.optimizationCalloutBlock(state: richState, now: t0, compact: false, locale: .zhHans))
    #expect(zhBlock["type"] as? String == "list")
    #expect(zhBlock["progress"] == nil)
    let zhRow = try #require((zhBlock["rows"] as? [[String: Any]])?.first)
    let zhSub = try #require(zhRow["subtitle"] as? String)
    #expect(zhSub.contains("更新残包"))
    #expect(zhSub.contains("应用缓存"))
    #expect(zhSub.contains("跳过 2 个运行中应用"))

    let enBlock = try #require(MacMonitorPresenter.optimizationCalloutBlock(state: richState, now: t0, compact: false, locale: .en))
    let enRow = try #require((enBlock["rows"] as? [[String: Any]])?.first)
    let enSub = try #require(enRow["subtitle"] as? String)
    #expect(enSub.contains("Updaters "))
    #expect(enSub.contains("Apps "))
    #expect(enSub.contains("2 running skipped"))

    // 2. Honest 0-byte completion with NO placebo DNS/QuickLook claim
    let cleanSummary = OptimizationSummary(
        completedAt: t0,
        succeededSteps: 5,
        totalSteps: 5,
        reclaimedBytes: 0,
        removedItems: 0,
        durationSeconds: 0.4,
        totalRuns: 2,
        lifetimeReclaimedBytes: 524_288_000,
        breakdowns: [],
        skippedRunningAppNames: [],
        didCompactLaunchServices: false
    )
    let cleanState = OptimizationUIState(phase: .finished(summary: cleanSummary, dismissed: false))
    let cleanBlockZH = try #require(MacMonitorPresenter.optimizationCalloutBlock(state: cleanState, now: t0, compact: false, locale: .zhHans))
    let cleanRowZH = try #require((cleanBlockZH["rows"] as? [[String: Any]])?.first)
    #expect(cleanRowZH["title"] as? String == "当前环境已很干净")
    #expect((cleanRowZH["subtitle"] as? String)?.contains("DNS") == false)

    // 3. 0-byte completion when running apps were skipped gives actionable quit hint
    let skippedOnlySummary = OptimizationSummary(
        completedAt: t0,
        succeededSteps: 5,
        totalSteps: 5,
        reclaimedBytes: 0,
        removedItems: 0,
        durationSeconds: 0.4,
        totalRuns: 2,
        lifetimeReclaimedBytes: 0,
        skippedRunningAppNames: ["Chrome", "Cursor"]
    )
    let skippedOnlyState = OptimizationUIState(phase: .finished(summary: skippedOnlySummary, dismissed: false))
    let skippedBlock = try #require(MacMonitorPresenter.optimizationCalloutBlock(state: skippedOnlyState, now: t0, compact: false, locale: .zhHans))
    let skippedRow = try #require((skippedBlock["rows"] as? [[String: Any]])?.first)
    #expect(skippedRow["title"] as? String == "暂无可安全清理项")
    #expect((skippedRow["subtitle"] as? String)?.contains("Chrome、Cursor") == true)

    // 4. Dismissed banner + active cooldown notice -> shows transient cooldown callout instead of dead silence
    let cooldownState = OptimizationUIState(
        phase: .finished(summary: cleanSummary, dismissed: true),
        cooldownNotice: OptimizationCooldownNotice(remainingSeconds: 6, expiresAt: t0.addingTimeInterval(3.5))
    )
    let cooldownBlock = try #require(MacMonitorPresenter.optimizationCalloutBlock(state: cooldownState, now: t0.addingTimeInterval(1.0), compact: false, locale: .zhHans))
    #expect(cooldownBlock["type"] as? String == "callout")
    #expect(cooldownBlock["title"] as? String == "刚刚已完成优化")
    #expect((cooldownBlock["message"] as? String)?.contains("6") == true)
    // Expires automatically after notice TTL
    #expect(MacMonitorPresenter.optimizationCalloutBlock(state: cooldownState, now: t0.addingTimeInterval(4.0), compact: false, locale: .zhHans) == nil)
}

@Test("Optimizer measures APFS allocated bytes on sparse files, treats uv/swiftpm units atomically, and cancels in-flight commands")
func optimizationSparseAtomicUnitsAndCancellation() throws {
    let fakeHome = try makeIsolatedTempDir("sparse-atomic-cancel")
    defer { try? FileManager.default.removeItem(at: fakeHome) }
    let fm = FileManager.default
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let veryOld = now.addingTimeInterval(-30 * 86_400)
    let recent = now.addingTimeInterval(-2 * 86_400)

    // 1. Sparse file (16 MB logical, 0 allocated blocks via ftruncate) MUST NOT report 16 MB freed
    let pipDir = fakeHome.appendingPathComponent("Library/Caches/pip/http-v2", isDirectory: true)
    try fm.createDirectory(at: pipDir, withIntermediateDirectories: true)
    let sparseFile = pipDir.appendingPathComponent("sparse.cache")
    let fd = open(sparseFile.path, O_CREAT | O_RDWR | O_TRUNC, 0o644)
    #expect(fd >= 0)
    if fd >= 0 {
        #expect(ftruncate(fd, 16 * 1_048_576) == 0)
        close(fd)
    }
    try fm.setAttributes([.modificationDate: veryOld], ofItemAtPath: sparseFile.path)

    // 2. uv/archive-v0 atomic units: active unit (old dir mtime, recent interior file) preserved; fully stale unit removed
    let uvActiveUnit = fakeHome.appendingPathComponent("Library/Caches/uv/archive-v0/active-hash", isDirectory: true)
    let uvStaleUnit = fakeHome.appendingPathComponent("Library/Caches/uv/archive-v0/stale-hash", isDirectory: true)
    let uvWheels = fakeHome.appendingPathComponent("Library/Caches/uv/wheels-v5/pypi/demo", isDirectory: true)
    try fm.createDirectory(at: uvActiveUnit, withIntermediateDirectories: true)
    try fm.createDirectory(at: uvStaleUnit, withIntermediateDirectories: true)
    try fm.createDirectory(at: uvWheels, withIntermediateDirectories: true)
    let uvActiveInner = uvActiveUnit.appendingPathComponent("pkg.py")
    let uvStaleInner = uvStaleUnit.appendingPathComponent("old.py")
    let uvStaleWheel = uvWheels.appendingPathComponent("old.rkyv")
    try Data(repeating: 0x11, count: 4096).write(to: uvActiveInner)
    try Data(repeating: 0x22, count: 4096).write(to: uvStaleInner)
    try Data(repeating: 0x33, count: 4096).write(to: uvStaleWheel)
    try fm.setAttributes([.modificationDate: recent], ofItemAtPath: uvActiveInner.path)
    try fm.setAttributes([.modificationDate: veryOld], ofItemAtPath: uvActiveUnit.path)
    try fm.setAttributes([.modificationDate: veryOld], ofItemAtPath: uvStaleInner.path)
    try fm.setAttributes([.modificationDate: veryOld], ofItemAtPath: uvStaleUnit.path)
    try fm.setAttributes([.modificationDate: veryOld], ofItemAtPath: uvStaleWheel.path)

    // 3. SwiftPM atomic git repo: old repo root with 1 fresh object -> preserved intact (never partially gutted)
    let swiftPMRepo = fakeHome.appendingPathComponent("Library/Caches/org.swift.swiftpm/repositories/repo-active/objects", isDirectory: true)
    try fm.createDirectory(at: swiftPMRepo, withIntermediateDirectories: true)
    let freshGitObj = swiftPMRepo.appendingPathComponent("pack-fresh")
    let staleGitObj = swiftPMRepo.appendingPathComponent("pack-old")
    try Data(repeating: 0x44, count: 4096).write(to: freshGitObj)
    try Data(repeating: 0x45, count: 4096).write(to: staleGitObj)
    try fm.setAttributes([.modificationDate: recent], ofItemAtPath: freshGitObj.path)
    try fm.setAttributes([.modificationDate: veryOld], ofItemAtPath: staleGitObj.path)
    try fm.setAttributes([.modificationDate: veryOld], ofItemAtPath: swiftPMRepo.deletingLastPathComponent().path)

    let devPlan = SafeDirectorySweeper.planDeveloperToolCacheCleanup(homeDirectory: fakeHome, now: now)
    let devRes = SafeDirectorySweeper.execute(plan: devPlan)
    #expect(devRes.removedCount == 3) // sparseFile + uvStaleUnit + uvStaleWheel
    #expect(devRes.reclaimedBytes < 1_048_576) // Sparse 16 MB file MUST report 0 allocated bytes!
    #expect(devRes.reclaimedBytes == 4096 + 4096)
    #expect(!fm.fileExists(atPath: sparseFile.path))
    #expect(!fm.fileExists(atPath: uvStaleUnit.path))
    #expect(!fm.fileExists(atPath: uvStaleWheel.path))
    #expect(fm.fileExists(atPath: uvActiveUnit.path))
    #expect(fm.fileExists(atPath: uvActiveInner.path))
    #expect(fm.fileExists(atPath: freshGitObj.path))
    #expect(fm.fileExists(atPath: staleGitObj.path))

    // 4. Cooperative cancellation propagates to CommandCancellation and aborts without firing onCompleted
    final class BlockingRunner: OptimizationCommandRunning, @unchecked Sendable {
        let entered = DispatchSemaphore(value: 0)
        let lock = NSLock()
        var sawCancelledToken = false

        func runCommand(
            executable: String,
            arguments: [String],
            timeoutSeconds: Double,
            cancellation: CommandCancellation?
        ) -> Bool {
            entered.signal()
            let deadline = Date.now.addingTimeInterval(2.0)
            while Date.now < deadline {
                if cancellation?.isCancelled == true {
                    lock.withLock { sawCancelledToken = true }
                    return false
                }
                Thread.sleep(forTimeInterval: 0.01)
            }
            return true
        }
    }

    let emptyDir = fakeHome.appendingPathComponent("EmptyCancel", isDirectory: true)
    try fm.createDirectory(at: emptyDir, withIntermediateDirectories: true)
    let blockingRunner = BlockingRunner()
    let cancelCoord = SystemOptimizationCoordinator(
        commandRunner: blockingRunner,
        runningAppsProvider: MockRunningAppsProvider(ids: []),
        homeDirectory: emptyDir,
        savedStateDirectory: emptyDir,
        diagnosticReportsDirectory: emptyDir,
        userLogsDirectory: emptyDir,
        cooldownSeconds: 0,
        minStepDurationSeconds: 0
    )

    final class FlagBox: @unchecked Sendable {
        let lock = NSLock()
        var completed = false
    }
    let flag = FlagBox()
    let startOutcome = cancelCoord.startIfEligible(
        now: .now,
        locale: .zhHans,
        onStateChange: { _ in },
        onCompleted: { _ in flag.lock.withLock { flag.completed = true } }
    )
    #expect(startOutcome == .started)
    #expect(blockingRunner.entered.wait(timeout: .now() + 2.0) == .success)
    cancelCoord.cancel()

    let waitDeadline = Date.now.addingTimeInterval(2.0)
    while cancelCoord.currentState(now: .now).isRunning && Date.now < waitDeadline {
        Thread.sleep(forTimeInterval: 0.01)
    }
    #expect(blockingRunner.lock.withLock { blockingRunner.sawCancelledToken } == true)
    #expect(cancelCoord.currentState(now: .now).phase == .idle)
    #expect(flag.lock.withLock { flag.completed } == false)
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

    // 1. Toggle Keep Awake ON -> page subtitle + anchored headerAction + popover filled icon (keeping Optimize primary) + menu bar tooltip
    server.handleMessageSync(["id": "ka1", "method": "page.action", "params": ["actionId": "toggle-keep-awake"]], now: t0)
    let pageAwake = try #require(captured.all().first { ($0["id"] as? String) == "ka1" }?["result"] as? [String: Any])
    #expect((pageAwake["subtitle"] as? String)?.contains("屏幕常亮中") == true)
    let blocksAwake = try #require(pageAwake["blocks"] as? [[String: Any]])
    #expect(blocksAwake.contains { ($0["type"] as? String) == "actions" } == false, "v2.8.1 Principle 4: zero floating actions blocks on main page")

    // Visual spec check: at most 1 primary button on entire main page, and Keep Awake is anchored in `headerActions`
    let headerActions = try #require(pageAwake["headerActions"] as? [[String: Any]])
    #expect(headerActions.count == 2)
    let kaBtn = try #require(headerActions.first { ($0["id"] as? String) == "toggle-keep-awake" })
    #expect(kaBtn["systemImage"] as? String == "cup.and.saucer.fill")
    #expect((kaBtn["title"] as? String)?.contains("常亮中") == true)
    #expect(kaBtn["style"] as? String == "secondary")
    let allPagePrimaryCount = headerActions.filter { ($0["style"] as? String) == "primary" }.count
    #expect(allPagePrimaryCount == 1)

    // Popover shows filled `cup.and.saucer.fill` Keep Awake keycap while Optimize remains permanently anchored as single `primary`
    server.handleMessageSync(["id": "pop1", "method": "popover.render", "params": [:]], now: t0.addingTimeInterval(0.05))
    let pop1 = try #require(captured.all().first { ($0["id"] as? String) == "pop1" }?["result"] as? [String: Any])
    let popBlocks = try #require(pop1["blocks"] as? [[String: Any]])
    let popActionBar = try #require(popBlocks.first { ($0["id"] as? String) == "pop-actions" })
    let popButtons = try #require(popActionBar["items"] as? [[String: Any]])
    let popAwake = try #require(popButtons.first { ($0["id"] as? String) == "toggle-keep-awake" })
    #expect(popAwake["style"] as? String == "secondary")
    #expect(popAwake["systemImage"] as? String == "cup.and.saucer.fill")
    #expect(popAwake["title"] as? String == "常亮中")
    let popOpt = try #require(popButtons.first { ($0["id"] as? String) == "optimize-now" })
    #expect(popOpt["style"] as? String == "primary")
    let popExtOff = try #require(popButtons.first { ($0["id"] as? String) == "toggle-external-display" })
    #expect(popExtOff["title"] as? String == "关外屏")

    // Menu bar tooltip reflects active Keep Awake
    server.handleMessageSync(["id": "mb1", "method": "menubar.render", "params": [:]], now: t0.addingTimeInterval(600))
    let mb1 = try #require(captured.all().first { ($0["id"] as? String) == "mb1" }?["result"] as? [String: Any])
    #expect((mb1["tooltip"] as? String)?.contains("屏幕常亮：已开启（持续 10m）") == true)

    // 2. Toggle External Display OFF -> shows restore callout & flips anchored peripherals row action to "开启外接屏"
    server.handleMessageSync(["id": "ext1", "method": "page.action", "params": ["actionId": "toggle-external-display"]], now: t0.addingTimeInterval(1))
    let pageExtOff = try #require(captured.all().first { ($0["id"] as? String) == "ext1" }?["result"] as? [String: Any])
    let extOffBlocks = try #require(pageExtOff["blocks"] as? [[String: Any]])
    #expect(extOffBlocks.contains { ($0["id"] as? String) == "page-ext-display-off" } == true)
    let extOffPeriphRows = try #require(extOffBlocks.first { ($0["id"] as? String) == "page-peripherals" }?["rows"] as? [[String: Any]])
    let extOffRow = try #require(extOffPeriphRows.first { ($0["id"] as? String) == "periph-external-display" })
    #expect((extOffRow["action"] as? [String: Any])?["title"] as? String == "开启外接屏")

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
                        // v2.8.1 Principle 4: zero floating `actions` blocks anywhere on the main page!
                        #expect(pageBlocks.contains { ($0["type"] as? String) == "actions" } == false)
                        let primaryCount = headerActions.filter { ($0["style"] as? String) == "primary" }.count
                        #expect(primaryCount <= 1)

                        let periphRows = (pageBlocks.first { ($0["id"] as? String) == "page-peripherals" }?["rows"] as? [[String: Any]]) ?? []
                        let hasExtRow = periphRows.contains { (($0["action"] as? [String: Any])?["id"] as? String) == "toggle-external-display" }
                        #expect(hasExtRow == disp.hasAnyExternalDisplay)

                        let hasKeepAwake = headerActions.contains { ($0["id"] as? String) == "toggle-keep-awake" }
                            || periphRows.contains { (($0["action"] as? [String: Any])?["id"] as? String) == "toggle-keep-awake" }
                        #expect(hasKeepAwake == true, "Keep Awake must stay accessible in headerActions or page-peripherals")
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

    // Expanded shows tree-grouped list (2 group headers: AI Apps + CLIs, 15 indented item rows, plus 2 anchored footer rows = 19)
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
    #expect(blocksPendingExpanded.contains { ($0["id"] as? String) == "page-updates-controls" } == false)
    let expandedList = try #require(blocksPendingExpanded.first { ($0["id"] as? String) == "page-updates" })
    let expandedRows = try #require(expandedList["rows"] as? [[String: Any]])
    #expect(expandedRows.count == 19)
    #expect(expandedRows.contains { ($0["id"] as? String) == "env-group-ai-apps" && ($0["indentLevel"] as? Int) == 0 })
    #expect(expandedRows.contains { ($0["id"] as? String) == "env-group-cli" && ($0["indentLevel"] as? Int) == 0 })
    #expect(expandedRows.filter { ($0["indentLevel"] as? Int) == 1 }.count == 15)
    #expect(expandedRows.contains { ($0["id"] as? String) == "env-recheck-row" })
    #expect(expandedRows.contains { ($0["id"] as? String) == "env-collapse-row" })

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

    // 4b. An unsigned / ad-hoc installed app has no publisher identity to pin, and
    // `codesign --verify` alone is satisfied by any self-signed bundle — so the swap
    // must require either a verified checksum or a Gatekeeper-approved bundle.
    let unsignedInstalled = try makeApp("UnsignedInstalled")
    let unsignedStaged = try makeApp("UnsignedStaged")
    let unsignedRefusal = AtomicAppBundleInstaller.atomicReplaceApp(
        stagedAppURL: unsignedStaged,
        targetAppURL: unsignedInstalled,
        expectedBundleID: "com.example.ai",
        verifyCodesign: false,
        teamIdentifierProvider: { _ in nil },
        digestVerified: false
    )
    if case let .failed(reason) = unsignedRefusal {
        #expect(reason.contains("发布方"))
    } else {
        Issue.record("Expected refusal for an unsigned app without a verified digest, got \(unsignedRefusal)")
    }
    // A pinned checksum that already verified is a valid substitute for a Team ID.
    let digestAllowed = AtomicAppBundleInstaller.atomicReplaceApp(
        stagedAppURL: unsignedStaged,
        targetAppURL: unsignedInstalled,
        expectedBundleID: "com.example.ai",
        verifyCodesign: false,
        teamIdentifierProvider: { _ in nil },
        digestVerified: true
    )
    #expect(digestAllowed == .installed)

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

@Test("DisplayPower never falsely reports external display disabled when active, mirrored, re-ID'd, or alongside ghost CGS slots")
func displayPowerRejectsFalseDisabledStatesWhenExternalIsActive() throws {
    let extIOPath = "IOService:/AppleARMPE/arm-io/dispext0@28000000/IOMobileFramebufferShim"
    let ghostIOPath = "IOService:/AppleARMPE/arm-io/dispext1@0/IOMobileFramebufferShim"

    let builtin = RawDisplayDescriptor(
        id: 1, isBuiltin: true, isActive: true, isOnline: true, isMain: true,
        vendorID: 0x0610, modelID: 0xA050, physicalWidthMM: 345, physicalHeightMM: 223,
        hasNonZeroUUID: true
    )

    // Case 1: Active external monitor + stale cached CGS ghost slot with same vendor/model & non-zero UUID
    //         -> MUST report 1 active, 0 disabled (NEVER stuck on "开启外接屏"!)
    let activeExt = RawDisplayDescriptor(
        id: 3, isBuiltin: false, isActive: true, isOnline: true,
        vendorID: 25001, modelID: 12300, physicalWidthMM: 598, physicalHeightMM: 340,
        hasNonZeroUUID: true, transportType: 1, ioLocation: extIOPath, productName: "Mi Monitor"
    )
    let staleGhostSlot = RawDisplayDescriptor(
        id: 2, isBuiltin: false, isActive: false, isOnline: false,
        vendorID: 25001, modelID: 12300, physicalWidthMM: 0, physicalHeightMM: 0,
        hasNonZeroUUID: true, transportType: 1, ioLocation: ghostIOPath, productName: "Old Cached"
    )
    let sig1 = PhysicalExternalDisplaySignature(vendorID: 25001, productID: 12300, productName: "Mi Monitor", transport: "DP", ioPath: extIOPath)
    let topoGhost = DisplayPowerControllerLogic.classifyDisplays(
        rawDisplays: [builtin, activeExt, staleGhostSlot],
        onlineIDs: [1, 3],
        trackedDisabledIDs: [],
        hardwareSignaturesAvailable: true,
        hardwareSignatures: [sig1]
    )
    #expect(topoGhost.activeExternalIDs == [3])
    #expect(topoGhost.inactiveExternalIDs.isEmpty)
    #expect(topoGhost.disabledExternalDisplayCountOverride == nil)
    #expect(topoGhost.unmatchedHardwareExternalCount == 0)

    // Case 2: Mirror Mode (active external monitor has isMirrorSlave == true) -> MUST consume signature & report 0 disabled!
    let mirroredExt = RawDisplayDescriptor(
        id: 3, isBuiltin: false, isActive: true, isOnline: true, isMirrorSlave: true,
        vendorID: 25001, modelID: 12300, physicalWidthMM: 598, physicalHeightMM: 340,
        hasNonZeroUUID: true, transportType: 1, ioLocation: extIOPath, productName: "Mi Monitor"
    )
    let topoMirror = DisplayPowerControllerLogic.classifyDisplays(
        rawDisplays: [builtin, mirroredExt],
        onlineIDs: [1, 3],
        trackedDisabledIDs: [],
        hardwareSignaturesAvailable: true,
        hardwareSignatures: [sig1]
    )
    #expect(topoMirror.activeExternalIDs == [3])
    #expect(topoMirror.inactiveExternalIDs.isEmpty)
    #expect(topoMirror.disabledExternalDisplayCountOverride == nil)

    // Case 3: EDID LegacyManufacturerID differs from CGDisplayVendorNumber, matched by exact ioPath -> 1 active, 0 disabled!
    let mismatchedSig = PhysicalExternalDisplaySignature(vendorID: 99999, productID: 88888, productName: "LG HDR", transport: "HDMI", ioPath: extIOPath)
    let topoIOPath = DisplayPowerControllerLogic.classifyDisplays(
        rawDisplays: [builtin, activeExt],
        onlineIDs: [1, 3],
        trackedDisabledIDs: [],
        hardwareSignaturesAvailable: true,
        hardwareSignatures: [mismatchedSig]
    )
    #expect(topoIOPath.activeExternalIDs == [3])
    #expect(topoIOPath.inactiveExternalIDs.isEmpty)
    #expect(topoIOPath.disabledExternalDisplayCountOverride == nil)

    // Case 4: Persisted stale displayID=2 when monitor woke/replugged under NEW displayID=4 -> auto-prunes stale ID & flips back to "关闭外接屏"!
    let dataDir = try makeIsolatedTempDir("display-reid")
    defer { try? FileManager.default.removeItem(at: dataDir) }

    final class ReIDBackend: DisplayHardwareBackend, @unchecked Sendable {
        let lock = NSLock()
        var currentPhase = 0 // 0=active id 2, 1=disabled id 2, 2=woke on new id 4
        func currentBootTimeSeconds() -> Int64 { 1_750_000_000 }
        func sleepDisplaysNow() -> Bool { true }
        func inspectTopology(trackedDisabledIDs: Set<CGDirectDisplayID>) -> DisplayTopologySnapshot {
            let phase = lock.withLock { currentPhase }
            switch phase {
            case 0:
                return DisplayTopologySnapshot(allOnlineIDs: [1, 2], hasBuiltinActive: true, activeExternalIDs: [2], inactiveExternalIDs: [], externalNames: ["Dell"], hardwareSignaturesAvailable: true, unmatchedHardwareExternalCount: 0)
            case 1:
                return DisplayTopologySnapshot(allOnlineIDs: [1], hasBuiltinActive: true, activeExternalIDs: [], inactiveExternalIDs: Array(trackedDisabledIDs), externalNames: ["Dell"], hardwareSignaturesAvailable: true, unmatchedHardwareExternalCount: 1)
            default:
                return DisplayTopologySnapshot(allOnlineIDs: [1, 4], hasBuiltinActive: true, activeExternalIDs: [4], inactiveExternalIDs: Array(trackedDisabledIDs), externalNames: ["Dell"], hardwareSignaturesAvailable: true, unmatchedHardwareExternalCount: 0)
            }
        }
        func setDisplaysEnabled(_ displayIDs: [CGDirectDisplayID], enabled: Bool) -> [CGDirectDisplayID] {
            lock.withLock { currentPhase = enabled ? 2 : 1 }
            return displayIDs
        }
    }

    let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    let reIDBackend = ReIDBackend()
    let ctrl = LiveDisplayPowerController(backend: reIDBackend, disableGraceSeconds: 2.0, enableGraceSeconds: 2.0)
    ctrl.configureDataDirectory(dataDir.path)
    let offRes = ctrl.toggleOrSleepExternalDisplay(now: t0)
    #expect(offRes.mode == "external_disabled")
    #expect(ctrl.currentState(now: t0.addingTimeInterval(0.5)).externalDisplaySessionDisabled == true)

    // User replugs monitor -> macOS assigns NEW CGDirectDisplayID=4 while persisted tracked ID was 2
    reIDBackend.lock.withLock { reIDBackend.currentPhase = 2 }
    let healed = ctrl.currentState(now: t0.addingTimeInterval(3.0))
    #expect(healed.externalDisplaySessionDisabled == false)
    #expect(healed.disabledExternalDisplayCount == 0)
    #expect(healed.activeExternalDisplayCount == 1)

    // Case 5: Post-enable grace window prevents immediate snap-back to "开启外接屏" while WindowServer wakes monitor asynchronously
    final class SlowWakeBackend: DisplayHardwareBackend, @unchecked Sendable {
        let lock = NSLock()
        var awake = false
        func currentBootTimeSeconds() -> Int64 { 1_750_000_000 }
        func sleepDisplaysNow() -> Bool { true }
        func inspectTopology(trackedDisabledIDs: Set<CGDirectDisplayID>) -> DisplayTopologySnapshot {
            let isAwake = lock.withLock { awake }
            if isAwake {
                return DisplayTopologySnapshot(allOnlineIDs: [1, 2], hasBuiltinActive: true, activeExternalIDs: [2], inactiveExternalIDs: [], externalNames: ["Dell"], hardwareSignaturesAvailable: true, unmatchedHardwareExternalCount: 0)
            }
            return DisplayTopologySnapshot(allOnlineIDs: [1], hasBuiltinActive: true, activeExternalIDs: [], inactiveExternalIDs: [2], externalNames: ["Dell"], disabledExternalDisplayCountOverride: 1, hardwareSignaturesAvailable: true, unmatchedHardwareExternalCount: 1)
        }
        func setDisplaysEnabled(_ displayIDs: [CGDirectDisplayID], enabled: Bool) -> [CGDirectDisplayID] {
            // Simulate WindowServer returning .success before isActive flips to 1!
            return displayIDs
        }
    }
    let slowWake = SlowWakeBackend()
    let ctrl2 = LiveDisplayPowerController(backend: slowWake, disableGraceSeconds: 2.0, enableGraceSeconds: 2.0)
    #expect(ctrl2.currentState(now: t0).externalDisplaySessionDisabled == true)
    let wakeRes = ctrl2.toggleOrSleepExternalDisplay(now: t0)
    #expect(wakeRes.mode == "external_enabled")
    // 0.1s later (WindowServer still waking!) -> grace window prevents snap-back to disabled!
    let immediatelyAfterEnable = ctrl2.currentState(now: t0.addingTimeInterval(0.1))
    #expect(immediatelyAfterEnable.externalDisplaySessionDisabled == false)
    #expect(immediatelyAfterEnable.hasAnyExternalDisplay == true)
}

@Test("Tier-1 AI junk cleaner reclaims updater zips, new-arch AI caches, MCP _npx, and old browser/CLI versions while protecting runtimes and live DBs")
func tier1AIUpdaterAndMultiVersionCleanupAndRuntimeProtection() throws {
    let fakeHome = try makeIsolatedTempDir("tier1-ai-junk")
    defer { try? FileManager.default.removeItem(at: fakeHome) }
    let fm = FileManager.default
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let tenDaysAgo = now.addingTimeInterval(-10 * 86_400)
    let sixHoursAgo = now.addingTimeInterval(-6 * 3_600)

    // 1. Updater residuals: generic *-updater (>48h cleaned, <48h preserved!), *.ShipIt, BundleMigration, electron
    let dsUpdater = fakeHome.appendingPathComponent("Library/Caches/@deepseek-aidsh-desktop-updater", isDirectory: true)
    let dsPending = dsUpdater.appendingPathComponent("pending", isDirectory: true)
    let shipItFresh = fakeHome.appendingPathComponent("Library/Caches/com.anysphere.sand.ShipIt/update.today", isDirectory: true)
    let shipItStale = fakeHome.appendingPathComponent("Library/Caches/com.anysphere.sand.ShipIt/update.old", isDirectory: true)
    let workbuddyMig = fakeHome.appendingPathComponent("Library/Caches/com.tencent.workbuddy.mac.BundleMigration/backups/v1", isDirectory: true)
    let electronCache = fakeHome.appendingPathComponent("Library/Caches/electron/abc", isDirectory: true)
    for d in [dsPending, shipItFresh, shipItStale, workbuddyMig, electronCache] {
        try fm.createDirectory(at: d, withIntermediateDirectories: true)
    }
    let dsZip1 = dsUpdater.appendingPathComponent("update.zip")
    let dsZip2 = dsPending.appendingPathComponent("update.zip")
    let freshShipFile = shipItFresh.appendingPathComponent("App.app")
    let staleShipFile = shipItStale.appendingPathComponent("App.app")
    let migFile = workbuddyMig.appendingPathComponent("backup.bin")
    let electronZip = electronCache.appendingPathComponent("electron-v30.zip")
    for f in [dsZip1, dsZip2, freshShipFile, staleShipFile, migFile, electronZip] {
        try Data(repeating: 0xAA, count: 8192).write(to: f)
    }
    for f in [dsZip1, dsZip2, staleShipFile, shipItStale, migFile, workbuddyMig, electronZip] {
        try fm.setAttributes([.modificationDate: tenDaysAgo], ofItemAtPath: f.path)
    }
    try fm.setAttributes([.modificationDate: sixHoursAgo], ofItemAtPath: freshShipFile.path)
    try fm.setAttributes([.modificationDate: sixHoursAgo], ofItemAtPath: shipItFresh.path)

    let updaterPlan = SafeDirectorySweeper.planAIUpdaterResidualsCleanup(homeDirectory: fakeHome, now: now, runningBundleIDs: [])
    let updaterRes = SafeDirectorySweeper.execute(plan: updaterPlan)
    #expect(updaterRes.removedCount == 5) // dsZip1, dsZip2, shipItStale, workbuddyMig, electronZip
    #expect(!fm.fileExists(atPath: dsZip1.path))
    #expect(!fm.fileExists(atPath: dsZip2.path))
    #expect(!fm.fileExists(atPath: shipItStale.path))
    #expect(fm.fileExists(atPath: freshShipFile.path)) // Today's pending ShipIt update MUST stay!
    #expect(!fm.fileExists(atPath: workbuddyMig.path))
    #expect(!fm.fileExists(atPath: electronZip.path))

    // 2. New-arch AI caches: ego lite, Codex Partitions, GraphiteDawnCache, Antigravity Partitions (preserving Cookies!)
    let egoCache = fakeHome.appendingPathComponent("Library/Caches/Citro Labs/ego lite/Profile 1/Cache/Cache_Data", isDirectory: true)
    let codexPartCache = fakeHome.appendingPathComponent("Library/Caches/Codex/Default/Partitions/p1/Cache/Cache_Data", isDirectory: true)
    let agPartCache = fakeHome.appendingPathComponent("Library/Application Support/Antigravity/Partitions/p1/Cache/Cache_Data", isDirectory: true)
    let agPartCookies = fakeHome.appendingPathComponent("Library/Application Support/Antigravity/Partitions/p1/Cookies")
    let agGraphite = fakeHome.appendingPathComponent("Library/Application Support/Antigravity/GraphiteDawnCache", isDirectory: true)
    for d in [egoCache, codexPartCache, agPartCache, agGraphite] {
        try fm.createDirectory(at: d, withIntermediateDirectories: true)
    }
    let egoBlob = egoCache.appendingPathComponent("f1")
    let codexPartBlob = codexPartCache.appendingPathComponent("f2")
    let agPartBlob = agPartCache.appendingPathComponent("f3")
    let agGraphiteBlob = agGraphite.appendingPathComponent("shader.bin")
    for f in [egoBlob, codexPartBlob, agPartBlob, agGraphiteBlob, agPartCookies] {
        try Data(repeating: 0xBB, count: 4096).write(to: f)
        try fm.setAttributes([.modificationDate: tenDaysAgo], ofItemAtPath: f.path)
    }
    let browserRes = SafeDirectorySweeper.execute(
        plan: SafeDirectorySweeper.planBrowserAndElectronCacheCleanup(homeDirectory: fakeHome, now: now, runningBundleIDs: [])
    )
    #expect(browserRes.removedCount == 4)
    #expect(!fm.fileExists(atPath: egoBlob.path))
    #expect(!fm.fileExists(atPath: codexPartBlob.path))
    #expect(!fm.fileExists(atPath: agPartBlob.path))
    #expect(!fm.fileExists(atPath: agGraphiteBlob.path))
    #expect(fm.fileExists(atPath: agPartCookies.path)) // Partition Cookies NEVER touched!

    // 3. Agent temps, MCP _npx, Playwright multi-version dedup, Claude old binaries + STRICT runtime/DB protection!
    let codexTmp = fakeHome.appendingPathComponent(".codex/.tmp/stale.tmp")
    let codexRuntime = fakeHome.appendingPathComponent(".cache/codex-runtimes/codex-primary-runtime/bin")
    let zcodeTools = fakeHome.appendingPathComponent(".zcode/preinstalled-tools/node")
    let zcodePatcher = fakeHome.appendingPathComponent(".zcode/patcher-backups/app.asar.4.1.2.clean")
    let codexDB = fakeHome.appendingPathComponent(".codex/logs_2.sqlite")
    let npxOld = fakeHome.appendingPathComponent(".npm/_npx/deadbeef/pkg.js")
    let pwOld = fakeHome.appendingPathComponent("Library/Caches/ms-playwright/chromium-1148/chrome")
    let pwNew = fakeHome.appendingPathComponent("Library/Caches/ms-playwright/chromium-1161/chrome")
    let claudeOld = fakeHome.appendingPathComponent(".local/share/claude/versions/1.0.10")
    let claudeNew = fakeHome.appendingPathComponent(".local/share/claude/versions/1.0.20")
    for f in [codexTmp, codexRuntime, zcodeTools, zcodePatcher, codexDB, npxOld, pwOld, pwNew, claudeOld, claudeNew] {
        try fm.createDirectory(at: f.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 0xCC, count: 4096).write(to: f)
        try fm.setAttributes([.modificationDate: tenDaysAgo], ofItemAtPath: f.path)
    }
    try fm.setAttributes([.modificationDate: tenDaysAgo], ofItemAtPath: npxOld.deletingLastPathComponent().path)
    try fm.setAttributes([.modificationDate: tenDaysAgo], ofItemAtPath: pwOld.deletingLastPathComponent().path)
    try fm.setAttributes([.modificationDate: tenDaysAgo], ofItemAtPath: pwNew.deletingLastPathComponent().path)

    let aiRes = SafeDirectorySweeper.execute(
        plan: SafeDirectorySweeper.planAIToolArtifactsCleanup(homeDirectory: fakeHome, now: now, runningBundleIDs: [])
    )
    #expect(aiRes.removedCount == 4) // codexTmp, npxOld dir, pwOld dir, claudeOld binary
    #expect(!fm.fileExists(atPath: codexTmp.path))
    #expect(!fm.fileExists(atPath: npxOld.path))
    #expect(!fm.fileExists(atPath: pwOld.path))
    #expect(fm.fileExists(atPath: pwNew.path)) // Newest Playwright MUST stay!
    #expect(!fm.fileExists(atPath: claudeOld.path))
    #expect(fm.fileExists(atPath: claudeNew.path)) // Newest Claude binary MUST stay!
    // Protected runtimes, patcher backups & SQLite DB MUST NEVER be touched by Tier-1!
    #expect(fm.fileExists(atPath: codexRuntime.path))
    #expect(fm.fileExists(atPath: zcodeTools.path))
    #expect(fm.fileExists(atPath: zcodePatcher.path))
    #expect(fm.fileExists(atPath: codexDB.path))
}

@Test("Tier-2 AIStorageGovernance scans bloat accurately, protects active sessions/running apps, defaults to Trash, and wires native form actions")
func tier2AIStorageGovernanceScanTrashRevealAndServerFlow() throws {
    let fakeHome = try makeIsolatedTempDir("tier2-ai-storage")
    defer { try? FileManager.default.removeItem(at: fakeHome) }
    let fm = FileManager.default
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let fortyDaysAgo = now.addingTimeInterval(-40 * 86_400)
    let twoDaysAgo = now.addingTimeInterval(-2 * 86_400)
    let tenMinsAgo = now.addingTimeInterval(-600)

    // 1. Codex sessions: 1 old rollout (40d) + 1 fresh rollout (2d)
    let codexSessionDir = fakeHome.appendingPathComponent(".codex/sessions/2026/10", isDirectory: true)
    try fm.createDirectory(at: codexSessionDir, withIntermediateDirectories: true)
    let oldRollout = codexSessionDir.appendingPathComponent("old.jsonl")
    let freshRollout = codexSessionDir.appendingPathComponent("fresh.jsonl")
    try Data(repeating: 0x11, count: 16_384).write(to: oldRollout)
    try Data(repeating: 0x22, count: 8_192).write(to: freshRollout)
    try fm.setAttributes([.modificationDate: fortyDaysAgo], ofItemAtPath: oldRollout.path)
    try fm.setAttributes([.modificationDate: twoDaysAgo], ofItemAtPath: freshRollout.path)

    // 2. Antigravity brain: 1 old conversation .system_generated (40d) + 1 active conversation (<1h -> MUST NEVER be cleaned!)
    let agOldSysGen = fakeHome.appendingPathComponent(".gemini/antigravity/brain/conv-old/.system_generated", isDirectory: true)
    let agLiveSysGen = fakeHome.appendingPathComponent(".gemini/antigravity/brain/conv-live/.system_generated", isDirectory: true)
    try fm.createDirectory(at: agOldSysGen, withIntermediateDirectories: true)
    try fm.createDirectory(at: agLiveSysGen, withIntermediateDirectories: true)
    let agOldPng = agOldSysGen.appendingPathComponent("shot.png")
    let agLivePng = agLiveSysGen.appendingPathComponent("live.png")
    try Data(repeating: 0x33, count: 12_288).write(to: agOldPng)
    try Data(repeating: 0x44, count: 12_288).write(to: agLivePng)
    try fm.setAttributes([.modificationDate: fortyDaysAgo], ofItemAtPath: agOldPng.path)
    try fm.setAttributes([.modificationDate: fortyDaysAgo], ofItemAtPath: agOldSysGen.deletingLastPathComponent().path)
    try fm.setAttributes([.modificationDate: tenMinsAgo], ofItemAtPath: agLivePng.path)
    try fm.setAttributes([.modificationDate: tenMinsAgo], ofItemAtPath: agLiveSysGen.deletingLastPathComponent().path)

    // 3. Orphan Cursor workspace vs alive Cursor workspace
    let aliveProject = fakeHome.appendingPathComponent("Projects/AliveApp", isDirectory: true)
    try fm.createDirectory(at: aliveProject, withIntermediateDirectories: true)
    let wsRoot = fakeHome.appendingPathComponent("Library/Application Support/Cursor/User/workspaceStorage", isDirectory: true)
    let orphanWS = wsRoot.appendingPathComponent("deadhash", isDirectory: true)
    let aliveWS = wsRoot.appendingPathComponent("alivehash", isDirectory: true)
    try fm.createDirectory(at: orphanWS, withIntermediateDirectories: true)
    try fm.createDirectory(at: aliveWS, withIntermediateDirectories: true)
    try Data("{\"folder\": \"file://\(fakeHome.path)/Projects/DeletedApp\"}".utf8).write(to: orphanWS.appendingPathComponent("workspace.json"))
    try Data(repeating: 0x55, count: 16_384).write(to: orphanWS.appendingPathComponent("state.vscdb"))
    try Data("{\"folder\": \"file://\(aliveProject.path)\"}".utf8).write(to: aliveWS.appendingPathComponent("workspace.json"))
    try Data(repeating: 0x66, count: 16_384).write(to: aliveWS.appendingPathComponent("state.vscdb"))

    // 4. Read-only SQLite DB advisory (never cleanable, revealOnly)
    let threadDB = fakeHome.appendingPathComponent(".codex/thread_history_1.sqlite")
    try Data(repeating: 0x77, count: 120 * 1_024).write(to: threadDB) // tested with small threshold below? Note DB min is 100MB in scan; check HF model instead!
    let hfModel = fakeHome.appendingPathComponent(".cache/huggingface/hub/models--qwen--demo/blobs/w.bin")
    try fm.createDirectory(at: hfModel.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(repeating: 0x88, count: 32_768).write(to: hfModel)
    try fm.setAttributes([.modificationDate: fortyDaysAgo], ofItemAtPath: hfModel.path)

    let scanned = AIStorageScanner.scan(homeDirectory: fakeHome, now: now, minItemBytes: 4096, minModelBytes: 16_384)
    let codexItem = try #require(scanned.first { $0.id == "codex-sessions" })
    #expect(codexItem.bytesOlderThan7Days == 16_384)
    #expect(codexItem.bytesOlderThan30Days == 16_384)
    #expect(codexItem.bytes == 16_384 + 8_192)
    #expect(scanned.contains { $0.id == "antigravity-generated" })
    #expect(scanned.contains { $0.id == "orphan-workspaces-cursor" })
    #expect(scanned.contains { $0.id == "hf-model-models--qwen--demo" })

    // Running Codex blocks Codex session cleanup safely!
    let blockedOutcome = AIStorageScanner.executeClean(
        item: codexItem,
        homeDirectory: fakeHome,
        retention: .keep7Days,
        deleteMode: .trash,
        now: now,
        runningBundleIDs: ["com.openai.codex"]
    )
    #expect(blockedOutcome.succeeded == false)
    #expect(blockedOutcome.blockedByRunningApp == "Codex")
    #expect(fm.fileExists(atPath: oldRollout.path))

    // When Codex is closed, retention=.keep7Days + deleteMode=.trash moves ONLY oldRollout to Trash (via injectable handler) and preserves freshRollout!
    final class TrashBox: @unchecked Sendable {
        let lock = NSLock()
        var trashedPaths: [String] = []
    }
    let trashBox = TrashBox()
    let trashHandler: @Sendable (URL) throws -> Void = { url in
        trashBox.lock.withLock { trashBox.trashedPaths.append(url.path) }
        try FileManager.default.removeItem(at: url)
    }
    let cleanOutcome = AIStorageScanner.executeClean(
        item: codexItem,
        homeDirectory: fakeHome,
        retention: .keep7Days,
        deleteMode: .trash,
        now: now,
        runningBundleIDs: [],
        trashHandler: trashHandler
    )
    #expect(cleanOutcome.succeeded == true)
    #expect(cleanOutcome.removedItems == 1)
    #expect(cleanOutcome.reclaimedBytes == 16_384)
    #expect(!fm.fileExists(atPath: oldRollout.path))
    #expect(fm.fileExists(atPath: freshRollout.path))
    #expect(trashBox.lock.withLock { trashBox.trashedPaths.count } == 1)

    // Antigravity cleanup removes old .system_generated and NEVER touches <1h live conversation!
    let agItem = try #require(scanned.first { $0.id == "antigravity-generated" })
    let agOutcome = AIStorageScanner.executeClean(
        item: agItem,
        homeDirectory: fakeHome,
        retention: .all,
        deleteMode: .trash,
        now: now,
        runningBundleIDs: [],
        trashHandler: trashHandler
    )
    #expect(agOutcome.removedItems == 1)
    #expect(!fm.fileExists(atPath: agOldSysGen.path))
    #expect(fm.fileExists(atPath: agLivePng.path))

    // Orphan workspace cleanup removes deadhash and preserves alivehash!
    let orphanItem = try #require(scanned.first { $0.id == "orphan-workspaces-cursor" })
    let orphanOutcome = AIStorageScanner.executeClean(
        item: orphanItem,
        homeDirectory: fakeHome,
        retention: .all,
        deleteMode: .permanent,
        now: now,
        runningBundleIDs: []
    )
    #expect(orphanOutcome.removedItems == 1)
    #expect(!fm.fileExists(atPath: orphanWS.path))
    #expect(fm.fileExists(atPath: aliveWS.path))

    // Presenter emits native confirmation form defaulting to Trash (`"trash"`) for cleanable items
    let uiBlocks = MacMonitorPresenter.aiStorageGovernanceBlocks(
        state: AIStorageGovernanceUIState(items: [codexItem]),
        expanded: false,
        supportsFormAction: true,
        locale: .zhHans,
        now: now
    )
    let listBlock = try #require(uiBlocks.first { ($0["id"] as? String) == "page-ai-storage" })
    let row0 = try #require((listBlock["rows"] as? [[String: Any]])?.first)
    let action0 = try #require(row0["action"] as? [String: Any])
    #expect(action0["id"] as? String == "ai-storage-clean::codex-sessions")
    let form = try #require(action0["form"] as? [String: Any])
    let fields = try #require(form["fields"] as? [[String: Any]])
    let deleteField = try #require(fields.first { ($0["key"] as? String) == "deleteMode" })
    #expect(deleteField["defaultValue"] as? String == "trash")

}

@Test("Popover honours the one-screen rules: three-row cards, one primary action, proportional bars read in the same direction")
func popoverOneScreenRules() throws {
    let t0 = Date(timeIntervalSince1970: 9_000_000)
    let snapshot = makeFixtureSnapshot(now: t0)
    let popover = MacMonitorPresenter.popoverDocument(
        snapshot: snapshot, options: MonitorOptions(), locale: .zhHans,
        optimization: .idle, updates: .empty, displayPower: .initial, now: t0
    )
    let blocks = try #require(popover["blocks"] as? [[String: Any]])
    let metrics = try #require(blocks.first { ($0["id"] as? String) == "pop-metrics" })
    let items = try #require(metrics["items"] as? [[String: Any]])

    // 每张卡只允许「标签行 / 大号读数 / 一条比例图形」三段；细节文本留在主页面。
    for item in items {
        #expect(item["detail"] == nil, "\(item["id"] as? String ?? "?") 又多出一行 detail，弹层会重新长高")
    }

    // 两条比例轨道必须同向：都表示"已用"。之前磁盘按可用量填充，
    // 同一页一个读"用了多少"一个读"还剩多少"，没有任何标注能区分。
    let mem = try #require(items.first { ($0["id"] as? String) == "pm-mem" })
    let disk = try #require(items.first { ($0["id"] as? String) == "pm-disk" })
    #expect(mem["progress"] as? Double == snapshot.memory.usedFraction)
    #expect(disk["progress"] as? Double == snapshot.disks.first?.usedFraction)

    // 全页恰好一个 primary，且始终固定在「一键优化」上；常亮开启通过实心图标 + 文案表达，不抢主按钮位导致橙色跳位。
    let actions = try #require(blocks.first { ($0["id"] as? String) == "pop-actions" })
    let actionItems = try #require(actions["items"] as? [[String: Any]])
    #expect(actionItems.filter { ($0["style"] as? String) == "primary" }.count == 1)
    #expect(actionItems.first { ($0["id"] as? String) == "optimize-now" }?["style"] as? String == "primary")

    let awakeOn = DisplayPowerState(keepAwakeEnabled: true, keepAwakeAssertionActive: true)
    let awakePopover = MacMonitorPresenter.popoverDocument(
        snapshot: snapshot, options: MonitorOptions(), locale: .zhHans,
        optimization: .idle, updates: .empty, displayPower: awakeOn, now: t0
    )
    let awakeActions = try #require((awakePopover["blocks"] as? [[String: Any]])?
        .first { ($0["id"] as? String) == "pop-actions" }?["items"] as? [[String: Any]])
    #expect(awakeActions.filter { ($0["style"] as? String) == "primary" }.count == 1)
    #expect(awakeActions.first { ($0["id"] as? String) == "optimize-now" }?["style"] as? String == "primary")
    #expect(awakeActions.first { ($0["id"] as? String) == "toggle-keep-awake" }?["style"] as? String == "secondary")

    // 示波线必须归一化到 0...1 且保留共享对数刻度（不再把 0.4 的闲时曲线强拉到 1.0 满格）。
    let hero = try #require(blocks.first { $0["id"] as? String == "pop-hero" })
    if let trace = hero["sparkline"] as? [Double] {
        #expect(trace.allSatisfy { $0 >= 0 && $0 <= 1 })
        #expect(trace == snapshot.history.netRx)
    }
}

// MARK: - Host v2.0.0+ Redesign & host.schedule Tests

private final class SpyScheduleUpdater: EnvironmentUpdating, @unchecked Sendable {
    private let lock = NSLock()
    var checkCount = 0
    var due = true

    func configureDataDirectory(_ path: String?) {}
    func currentState(now: Date) -> EnvironmentUpdateUIState { .empty }
    func triggerCheck(
        now: Date,
        silentAutoUpdateAfterCheck: Bool,
        onStateChange: @escaping @Sendable (EnvironmentUpdateUIState) -> Void,
        onSilentCompleted: @escaping @Sendable (EnvironmentUpdateSummary) -> Void
    ) -> Bool {
        lock.withLock { checkCount += 1 }
        return true
    }
    func triggerUpdateAll(
        now: Date,
        silent: Bool,
        onStateChange: @escaping @Sendable (EnvironmentUpdateUIState) -> Void,
        onCompleted: @escaping @Sendable (EnvironmentUpdateSummary) -> Void
    ) -> Bool { false }
    func triggerUpdateItem(
        itemID: String,
        now: Date,
        onStateChange: @escaping @Sendable (EnvironmentUpdateUIState) -> Void,
        onCompleted: @escaping @Sendable (EnvironmentUpdateSummary) -> Void
    ) -> Bool { false }
    func shouldRunScheduledCheck(now: Date, intervalHours: Double) -> Bool {
        lock.withLock { due }
    }
    func dismissBanner() {}
    func cancel() {}
}

private final class SpyAIStorageGovernor: AIStorageGoverning, @unchecked Sendable {
    private let lock = NSLock()
    var forcedRefreshCount = 0

    func currentState(now: Date) -> AIStorageGovernanceUIState { .empty }
    func refreshIfNeeded(
        now: Date,
        force: Bool,
        onStateChange: @escaping @Sendable (AIStorageGovernanceUIState) -> Void
    ) {
        if force {
            lock.withLock { forcedRefreshCount += 1 }
            onStateChange(.empty)
        }
    }
    func cleanItem(
        itemID: String,
        retention: AIStorageRetentionPolicy,
        deleteMode: AIStorageDeleteMode,
        now: Date,
        onStateChange: @escaping @Sendable (AIStorageGovernanceUIState) -> Void
    ) {}
    func revealItem(
        itemID: String,
        now: Date,
        onStateChange: @escaping @Sendable (AIStorageGovernanceUIState) -> Void
    ) {}
    func dismissNotice() {}
    func cancel() {}
}

@Test("Main page uses streamlined v2.0.0 visual vocabulary: laptop battery ring, fan fallback segments, unified disk usedFraction, and indentLevel trees")
func mainPageStreamlinedV2VisualVocabularyAndTreeLists() throws {
    let t0 = Date(timeIntervalSince1970: 9_100_000)
    let base = makeFixtureSnapshot(now: t0)

    // 1. Laptop snapshot: 6th card renders as 12-tick precision ring (`showsValue: true`) with explicit unit `%`
    let laptopPower = PowerSnapshot(
        hasBattery: true,
        batteryPercent: 76,
        isCharging: false,
        isPluggedIn: false,
        timeRemainingMinutes: 215,
        cycleCount: 84,
        healthPercent: 95,
        condition: "正常",
        batteryTempCelsius: 31.2,
        adapterWatts: nil,
        systemPowerWatts: 13.4,
        batteryPowerWatts: 13.4
    )
    let extraDisk = DiskSnapshot(
        name: "AI Models SSD",
        mountPath: "/Volumes/AI-SSD",
        totalBytes: 2_000_000_000_000,
        availableBytes: 600_000_000_000,
        purgeableBytes: 0,
        isExternal: true,
        smartStatus: .verified
    )
    let laptopSnapshot = MacSystemSnapshot(
        timestamp: t0,
        hardware: base.hardware,
        cpu: base.cpu,
        memory: base.memory,
        gpu: base.gpu,
        network: base.network,
        diskIO: base.diskIO,
        disks: [base.disks[0], extraDisk],
        power: laptopPower,
        sensors: base.sensors,
        bluetoothDevices: base.bluetoothDevices,
        topProcesses: base.topProcesses,
        processCollectedAt: t0,
        processAlerts: [],
        zombieCount: 0,
        zombieParents: [],
        history: base.history
    )

    let mixedStorage = AIStorageGovernanceUIState(items: [
        AIStorageGovernanceItem(
            id: "codex-sessions",
            category: .codexSessions,
            titleZh: "Codex 会话日志",
            titleEn: "Codex Sessions",
            detailZh: "14 个会话文件",
            detailEn: "14 session files",
            symbol: "doc.text",
            bytes: 3_000_000_000,
            itemCount: 14,
            rootPath: "/tmp/codex",
            actionMode: .cleanableWithAgeFilter
        ),
        AIStorageGovernanceItem(
            id: "db-bloat-antigravity",
            category: .databaseBloat,
            titleZh: "Antigravity 状态库",
            titleEn: "Antigravity State DB",
            detailZh: "只读预警 · 请在应用内管理",
            detailEn: "Read-only advisory",
            symbol: "cylinder.split.1x2",
            bytes: 1_500_000_000,
            itemCount: 1,
            rootPath: "/tmp/ag.vscdb",
            actionMode: .revealOnly
        ),
    ])

    let laptopDoc = MacMonitorPresenter.pageDocument(
        snapshot: laptopSnapshot,
        options: MonitorOptions(),
        supportsBarsBlock: true,
        supportsFormAction: true,
        locale: .zhHans,
        aiStorage: mixedStorage,
        now: t0
    )
    let blocks = try #require(laptopDoc["blocks"] as? [[String: Any]])
    let metrics = try #require(blocks.first { ($0["id"] as? String) == "page-metrics" })
    let items = try #require(metrics["items"] as? [[String: Any]])
    #expect(items.count == 6)
    // Every primary card must carry an SF Symbol
    #expect(items.allSatisfy { ($0["symbol"] as? String)?.isEmpty == false })

    let powerCard = try #require(items.first { ($0["id"] as? String) == "m-power" })
    #expect(powerCard["unit"] as? String == "%")
    let powerVisual = try #require(powerCard["visual"] as? [String: Any])
    #expect(powerVisual["form"] as? String == "ring")
    #expect(powerVisual["showsValue"] as? Bool == true)

    let diskCard = try #require(items.first { ($0["id"] as? String) == "m-disk" })
    #expect(diskCard["progress"] as? Double == base.disks[0].usedFraction)
    #expect((diskCard["visual"] as? [String: Any])?["form"] as? String == "segments")
    #expect(diskCard["unit"] as? String == "TB")

    // AI Storage mixed cleanable + advisory emits 2-group indentLevel tree and zero dangling action bar
    let storageBlock = try #require(blocks.first { ($0["id"] as? String) == "page-ai-storage" })
    #expect(blocks.contains { ($0["id"] as? String) == "page-ai-storage-controls" } == false)
    let storageRows = try #require(storageBlock["rows"] as? [[String: Any]])
    #expect(storageRows.count == 4)
    #expect(storageRows[0]["id"] as? String == "ai-storage-group-cleanable")
    #expect(storageRows[0]["indentLevel"] as? Int == 0)
    #expect(storageRows[1]["indentLevel"] as? Int == 1)
    #expect((storageRows[1]["progress"] as? Double) != nil)
    #expect(storageRows[2]["id"] as? String == "ai-storage-group-advisory")
    #expect(storageRows[3]["indentLevel"] as? Int == 1)

    // Peripherals with both extra volume + Bluetooth emits 2-group indentLevel tree with unified usedFraction
    let periphBlock = try #require(blocks.first { ($0["id"] as? String) == "page-peripherals" })
    let periphRows = try #require(periphBlock["rows"] as? [[String: Any]])
    #expect(periphRows.contains { ($0["id"] as? String) == "periph-group-disks" && ($0["indentLevel"] as? Int) == 0 })
    #expect(periphRows.contains { ($0["id"] as? String) == "periph-group-bt" && ($0["indentLevel"] as? Int) == 0 })
    let extDiskRow = try #require(periphRows.first { ($0["id"] as? String) == "disk-/Volumes/AI-SSD" })
    #expect(extDiskRow["indentLevel"] as? Int == 1)
    #expect(extDiskRow["progress"] as? Double == extraDisk.usedFraction)

    // 2. Desktop fan-only fallback (no battery, no systemPowerWatts, fan present) -> `m-fan` with 12-segment LED + `unit: "RPM"`
    let fanOnlySnapshot = MacSystemSnapshot(
        timestamp: t0,
        hardware: base.hardware,
        cpu: base.cpu,
        memory: base.memory,
        gpu: base.gpu,
        network: base.network,
        diskIO: base.diskIO,
        disks: base.disks,
        power: .empty,
        sensors: base.sensors,
        bluetoothDevices: [],
        topProcesses: base.topProcesses,
        processCollectedAt: t0,
        processAlerts: [],
        zombieCount: 0,
        zombieParents: [],
        history: base.history
    )
    let fanDoc = MacMonitorPresenter.pageDocument(snapshot: fanOnlySnapshot, options: MonitorOptions(), now: t0)
    let fanBlocks = try #require(fanDoc["blocks"] as? [[String: Any]])
    let fanItems = try #require(fanBlocks.first { ($0["id"] as? String) == "page-metrics" }?["items"] as? [[String: Any]])
    let fanCard = try #require(fanItems.first { ($0["id"] as? String) == "m-fan" })
    #expect(fanCard["unit"] as? String == "RPM")
    #expect((fanCard["visual"] as? [String: Any])?["form"] as? String == "segments")
    #expect((fanCard["visual"] as? [String: Any])?["segments"] as? Int == 12)
    #expect(fanBlocks.contains { ($0["id"] as? String) == "page-peripherals" } == false)
}

@Test("Server registers host.schedule tasks on v2.0.0+ hosts, dispatches plugin.scheduleFired, and skips on legacy hosts")
func hostScheduleRegistrationAndDispatchWithLegacyFallback() throws {
    let t0 = Date(timeIntervalSince1970: 9_200_000)
    let snapshot = makeFixtureSnapshot(now: t0)

    // 1. Host v2.0.0+ advertising `host.schedule`
    let captured = CapturedMessages()
    let spyUpdater = SpyScheduleUpdater()
    let spyStorage = SpyAIStorageGovernor()
    let server = MacMonitorServer(
        collector: MockCollector(snapshot: snapshot),
        updater: spyUpdater,
        aiStorage: spyStorage,
        writer: { captured.append($0) },
        enableTimer: false
    )

    server.handleMessageSync([
        "id": "hs1",
        "method": "plugin.handshake",
        "params": [
            "hostVersion": "2.0.0",
            "hostCapabilities": ["ui.bars", "ui.form", "ui.visual", "host.schedule"],
            "options": ["updateCheckHours": 4],
        ],
    ], now: t0)

    let scheduleSets = captured.all().filter { ($0["method"] as? String) == "host.schedule.set" }
    #expect(scheduleSets.count == 2)
    let updSet = try #require(scheduleSets.first { (($0["params"] as? [String: Any])?["id"] as? String) == "ai-env-update-check" })
    #expect((updSet["params"] as? [String: Any])?["kind"] as? String == "interval")
    #expect((updSet["params"] as? [String: Any])?["everySeconds"] as? Int == 14_400)
    let storageSet = try #require(scheduleSets.first { (($0["params"] as? [String: Any])?["id"] as? String) == "ai-storage-rescan" })
    #expect((storageSet["params"] as? [String: Any])?["everySeconds"] as? Int == 1_800)

    // Host JSON-RPC response to `host.schedule.set` must be silently ignored (zero error frame)
    server.handleMessageSync([
        "jsonrpc": "2.0",
        "id": updSet["id"] as Any,
        "result": ["id": "ai-env-update-check", "nextFireAt": "2026-12-09T14:00:00Z"],
    ], now: t0.addingTimeInterval(0.1))
    #expect(captured.all().contains { $0["error"] != nil } == false)

    // Changing `updateCheckHours` re-syncs only `ai-env-update-check`
    server.handleMessageSync([
        "method": "plugin.optionsChanged",
        "params": ["updateCheckHours": 12],
    ], now: t0.addingTimeInterval(0.2))
    let updatedSets = captured.all().filter { ($0["method"] as? String) == "host.schedule.set" }
    #expect(updatedSets.count == 3)
    #expect((updatedSets.last?["params"] as? [String: Any])?["everySeconds"] as? Int == 43_200)

    // Dispatching `plugin.scheduleFired` triggers updater check & AI storage forced rescan + page invalidation
    server.handleMessageSync([
        "method": "plugin.scheduleFired",
        "params": ["id": "ai-env-update-check", "scheduledFor": "2026-12-09T14:00:00Z", "lateBySeconds": 5],
    ], now: t0.addingTimeInterval(1.0))
    #expect(spyUpdater.checkCount == 1)

    let invBefore = captured.all().filter { ($0["method"] as? String) == "host.ui.invalidate" }.count
    server.handleMessageSync([
        "method": "plugin.scheduleFired",
        "params": ["id": "ai-storage-rescan", "scheduledFor": "2026-12-09T14:30:00Z", "lateBySeconds": 0],
    ], now: t0.addingTimeInterval(2.0))
    #expect(spyStorage.forcedRefreshCount == 1)
    let invAfter = captured.all().filter { ($0["method"] as? String) == "host.ui.invalidate" }.count
    #expect(invAfter == invBefore + 1)

    // 2. Legacy host without `host.schedule` capability must NOT emit `host.schedule.set`
    let legacyCaptured = CapturedMessages()
    let legacyServer = MacMonitorServer(
        collector: MockCollector(snapshot: snapshot),
        writer: { legacyCaptured.append($0) },
        enableTimer: false
    )
    legacyServer.handleMessageSync([
        "id": "hs-legacy",
        "method": "plugin.handshake",
        "params": [
            "hostVersion": "1.3.8",
            "hostCapabilities": ["ui.bars", "ui.bentoMetrics"],
        ],
    ], now: t0)
    #expect(legacyCaptured.all().contains { ($0["method"] as? String) == "host.schedule.set" } == false)
}

// MARK: - Host v2.7.0 CancellationError Protection (Invalidate Coalescing & Quantized Menu Bar Dedupe)

private final class BurstSpyOptimizer: SystemOptimizing, @unchecked Sendable {
    private let lock = NSLock()
    private var state: OptimizationUIState = .idle
    private var savedOnStateChange: (@Sendable (OptimizationUIState) -> Void)?
    private var savedOnCompleted: (@Sendable (OptimizationSummary) -> Void)?

    func configureDataDirectory(_ path: String?) {}
    func currentState(now: Date) -> OptimizationUIState { lock.withLock { state } }
    func dismissBanner() { lock.withLock { state = .idle } }
    func cancel() {}

    func startIfEligible(
        now: Date,
        locale: MonitorLocale,
        onStateChange: @escaping @Sendable (OptimizationUIState) -> Void,
        onCompleted: @escaping @Sendable (OptimizationSummary) -> Void
    ) -> OptimizationStartOutcome {
        lock.withLock {
            state = OptimizationUIState(
                phase: .running(
                    stepIndex: 1, totalSteps: 6, currentStep: .aiUpdaterResiduals,
                    progressFraction: 0.08, reclaimedBytesSoFar: 0, removedItemsSoFar: 0, startedAt: now
                )
            )
            savedOnStateChange = onStateChange
            savedOnCompleted = onCompleted
        }
        return .started
    }

    func fireProgressBurst(count: Int, now: Date) {
        let cb = lock.withLock { savedOnStateChange }
        for i in 1...count {
            let frac = min(0.95, 0.10 + Double(i) * 0.04)
            let s = OptimizationUIState(
                phase: .running(
                    stepIndex: min(6, 1 + i / 4), totalSteps: 6, currentStep: .aiToolArtifacts,
                    progressFraction: frac, reclaimedBytesSoFar: UInt64(i) * 2_000_000,
                    removedItemsSoFar: i, startedAt: now
                )
            )
            lock.withLock { state = s }
            cb?(s)
        }
    }

    func finishBurst(now: Date) {
        let (cb, done) = lock.withLock { (savedOnStateChange, savedOnCompleted) }
        let summary = OptimizationSummary(
            completedAt: now, succeededSteps: 6, totalSteps: 6,
            reclaimedBytes: 40_000_000, removedItems: 20, durationSeconds: 0.5,
            totalRuns: 1, lifetimeReclaimedBytes: 40_000_000
        )
        let finalState = OptimizationUIState(phase: .finished(summary: summary, dismissed: false))
        lock.withLock { state = finalState }
        cb?(finalState)
        done?(summary)
    }
}

private final class ScanningPhaseAIStorageSpy: AIStorageGoverning, @unchecked Sendable {
    func currentState(now: Date) -> AIStorageGovernanceUIState { .empty }
    func refreshIfNeeded(
        now: Date,
        force: Bool,
        onStateChange: @escaping @Sendable (AIStorageGovernanceUIState) -> Void
    ) {
        // Simulates real coordinator: emits `isScanning: true` first, then final `!isScanning` result
        onStateChange(AIStorageGovernanceUIState(items: [], isScanning: true))
        onStateChange(AIStorageGovernanceUIState(items: [], isScanning: false, lastScannedAt: now))
    }
    func cleanItem(itemID: String, retention: AIStorageRetentionPolicy, deleteMode: AIStorageDeleteMode, now: Date, onStateChange: @escaping @Sendable (AIStorageGovernanceUIState) -> Void) {}
    func revealItem(itemID: String, now: Date, onStateChange: @escaping @Sendable (AIStorageGovernanceUIState) -> Void) {}
    func dismissNotice() {}
    func cancel() {}
}

@Test("Server coalesces rapid optimize-now invalidation bursts, skips scanning-start empty redraws, and avoids render stalls")
func coalescesInvalidateStormDuringOptimizationAndAvoidsRenderStalls() throws {
    let t0 = Date(timeIntervalSince1970: 9_300_000)
    let snapshot = makeFixtureSnapshot(now: t0)
    let collector = MockCollector(snapshot: snapshot)
    let burstOptimizer = BurstSpyOptimizer()
    let storageSpy = ScanningPhaseAIStorageSpy()
    let captured = CapturedMessages()

    final class TimestampRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var stamps: [Date] = []
        func record() { lock.withLock { stamps.append(.now) } }
        func count() -> Int { lock.withLock { stamps.count } }
        func slice(from idx: Int) -> [Date] { lock.withLock { Array(stamps.dropFirst(idx)) } }
    }
    let invStamps = TimestampRecorder()

    let server = MacMonitorServer(
        collector: collector,
        optimizer: burstOptimizer,
        displayPower: MockDisplayPowerController(state: .initial),
        aiStorage: storageSpy,
        writer: { msg in
            captured.append(msg)
            if (msg["method"] as? String) == "host.ui.invalidate" {
                invStamps.record()
            }
        },
        enableTimer: false,
        coalesceInvalidates: true,
        minUIInvalidateSpacing: 0.20
    )

    server.handleMessageSync([
        "id": "hs",
        "method": "plugin.handshake",
        "params": ["hostVersion": "2.7.0", "hostCapabilities": ["ui.bars", "ui.form", "ui.visual", "host.schedule"]],
    ], now: t0)
    Thread.sleep(forTimeInterval: 0.05)

    // 1. Trigger optimize-now: page.action replies immediately, and 20 rapid progress callbacks coalesce instead of bursting 20 invalidates!
    let invStartIndex = invStamps.count()
    server.handleMessageSync(["id": "act1", "method": "page.action", "params": ["actionId": "optimize-now"]], now: t0)

    // While running, `page.render` MUST reuse cache even when processAge is stale (zero `/bin/ps` stall!)
    collector.simulatedProcessAge = 15.0
    let procBefore = collector.processCount
    let fastBefore = collector.fastCount
    server.handleMessageSync(["id": "pr-run", "method": "page.render", "params": [:]], now: t0.addingTimeInterval(0.05))
    #expect(collector.processCount == procBefore)
    #expect(collector.fastCount == fastBefore)

    // Fire 20 rapid progress callbacks + immediate completion burst back-to-back
    burstOptimizer.fireProgressBurst(count: 20, now: t0.addingTimeInterval(0.06))
    burstOptimizer.finishBurst(now: t0.addingTimeInterval(0.08))

    // Wait for trailing coalesced flush (spacing is 200ms)
    Thread.sleep(forTimeInterval: 0.35)
    let actionInvalidates = invStamps.slice(from: invStartIndex)
    #expect(actionInvalidates.count >= 1, "final coalesced invalidation must still be delivered")
    #expect(actionInvalidates.count <= 2, "20 rapid callbacks + completion must coalesce instead of flooding Host v2.7.0 (got \(actionInvalidates.count))")
    for idx in 1..<actionInvalidates.count {
        let gap = actionInvalidates[idx].timeIntervalSince(actionInvalidates[idx - 1])
        #expect(gap >= 0.15, "back-to-back invalidates (\(gap)s) would trigger Swift.CancellationError on Host v2.7.0")
    }

    // 2. `aiStorage.refreshIfNeeded` emitting `isScanning: true` then `false` must only trigger ONE page invalidate
    let syncCaptured = CapturedMessages()
    let syncServer = MacMonitorServer(
        collector: MockCollector(snapshot: snapshot),
        displayPower: MockDisplayPowerController(state: .initial),
        aiStorage: storageSpy,
        writer: { syncCaptured.append($0) },
        enableTimer: false,
        coalesceInvalidates: false
    )
    let beforeScan = syncCaptured.all().filter { ($0["method"] as? String) == "host.ui.invalidate" }.count
    syncServer.handleMessageSync([
        "method": "plugin.scheduleFired",
        "params": ["id": "ai-storage-rescan"],
    ], now: t0)
    let afterScan = syncCaptured.all().filter { ($0["method"] as? String) == "host.ui.invalidate" }.count
    #expect(afterScan - beforeScan == 1, "isScanning=true must not trigger a phantom duplicate page invalidate")
}

@Test("Menu bar deduplication quantizes gaugeFraction jitter while pushing immediately on locale change")
func menuBarDedupeQuantizesGaugeAndSyncsLocale() throws {
    let t0 = Date(timeIntervalSince1970: 9_400_000)
    let base = makeFixtureSnapshot(now: t0)
    func snapshotWithCPU(_ cpuPct: Double) -> MacSystemSnapshot {
        let cpu = CPUSnapshot(
            usagePercent: cpuPct,
            perCoreUsage: base.cpu.perCoreUsage,
            load1: base.cpu.load1,
            load5: base.cpu.load5,
            load15: base.cpu.load15,
            logicalCores: base.cpu.logicalCores,
            tiers: base.cpu.tiers,
            thermalState: base.cpu.thermalState
        )
        return MacSystemSnapshot(
            timestamp: t0, hardware: base.hardware, cpu: cpu, memory: base.memory, gpu: base.gpu,
            network: base.network, diskIO: base.diskIO, disks: base.disks, power: base.power,
            sensors: base.sensors, bluetoothDevices: base.bluetoothDevices, topProcesses: base.topProcesses,
            processCollectedAt: t0, processAlerts: [], zombieCount: 0, zombieParents: [], history: base.history
        )
    }

    let collector = MockCollector(snapshot: snapshotWithCPU(12.11))
    let captured = CapturedMessages()
    let server = MacMonitorServer(
        collector: collector,
        displayPower: MockDisplayPowerController(state: .initial),
        writer: { captured.append($0) },
        enableTimer: false
    )

    server.handleMessageSync(["id": "h1", "method": "plugin.handshake", "params": ["locale": "zh-Hans"]], now: t0)
    let pushesAfterHandshake = captured.all().filter { ($0["method"] as? String) == "host.menubar.push" }.count
    #expect(pushesAfterHandshake == 1)

    // Tiny float jitter (12.11% -> 12.39%) rounds to same 12% -> MUST NOT re-push menu bar!
    collector.snapshotTemplate = snapshotWithCPU(12.39)
    server.refreshAndPush(now: t0.addingTimeInterval(3.0), forceProcesses: false, forceInvalidate: false)
    let pushesAfterJitter = captured.all().filter { ($0["method"] as? String) == "host.menubar.push" }.count
    #expect(pushesAfterJitter == pushesAfterHandshake, "sub-percent float jitter should be deduplicated")

    // Real 1%+ change (12.39% -> 15.2%) -> MUST push!
    collector.snapshotTemplate = snapshotWithCPU(15.2)
    server.refreshAndPush(now: t0.addingTimeInterval(6.0), forceProcesses: false, forceInvalidate: false)
    let pushesAfterDelta = captured.all().filter { ($0["method"] as? String) == "host.menubar.push" }.count
    #expect(pushesAfterDelta == pushesAfterHandshake + 1)

    // Locale switch -> MUST force push & update signature
    server.handleMessageSync(["method": "plugin.localeChanged", "params": ["locale": "en"]], now: t0.addingTimeInterval(7.0))
    let pushesAfterLocale = captured.all().filter { ($0["method"] as? String) == "host.menubar.push" }.count
    #expect(pushesAfterLocale == pushesAfterDelta + 1)
}

@Test("Host v2.7.1 upgrades: ui.activityState running/done, shared log sparklines, honest single-display sleep label, CJK badge width, and exact AI storage group totals")
func hostV271ActivityStateAndPolishInvariants() throws {
    let t0 = Date(timeIntervalSince1970: 9_500_000)
    let snapshot = makeFixtureSnapshot(now: t0)
    let opts = MonitorOptions()

    // 1. Native v2.7.1 `state: "running" | "done"` on optimization row, popover hero, update hero, storage row, and update rows
    let runOpt = OptimizationUIState(
        phase: .running(stepIndex: 2, totalSteps: 6, currentStep: .aiToolArtifacts, progressFraction: 0.4, reclaimedBytesSoFar: 4_000_000, removedItemsSoFar: 3, startedAt: t0)
    )
    let doneOpt = OptimizationUIState(
        phase: .finished(summary: OptimizationSummary(
            completedAt: t0, succeededSteps: 6, totalSteps: 6, reclaimedBytes: 25_000_000,
            removedItems: 12, durationSeconds: 1.1, totalRuns: 2, lifetimeReclaimedBytes: 50_000_000
        ), dismissed: false)
    )
    let runOptBlock = try #require(MacMonitorPresenter.optimizationCalloutBlock(state: runOpt, now: t0, compact: false, locale: .zhHans))
    #expect(((runOptBlock["rows"] as? [[String: Any]])?.first)?["state"] as? String == "running")
    let doneOptBlock = try #require(MacMonitorPresenter.optimizationCalloutBlock(state: doneOpt, now: t0, compact: false, locale: .zhHans))
    #expect(((doneOptBlock["rows"] as? [[String: Any]])?.first)?["state"] as? String == "done")

    let runPop = MacMonitorPresenter.popoverDocument(snapshot: snapshot, options: opts, locale: .zhHans, optimization: runOpt, now: t0)
    let runPopHero = try #require((runPop["blocks"] as? [[String: Any]])?.first { ($0["id"] as? String) == "pop-hero" })
    #expect(runPopHero["state"] as? String == "running")
    let donePop = MacMonitorPresenter.popoverDocument(snapshot: snapshot, options: opts, locale: .zhHans, optimization: doneOpt, now: t0)
    let donePopHero = try #require((donePop["blocks"] as? [[String: Any]])?.first { ($0["id"] as? String) == "pop-hero" })
    #expect(donePopHero["state"] as? String == "done")

    let updChecking = EnvironmentUpdateUIState(phase: .checking(progressFraction: 0.35, detail: "npm"), items: [], lastCheckedAt: nil)
    let updBanner = try #require(MacMonitorPresenter.updateBannerBlock(state: updChecking, now: t0, compact: false, locale: .zhHans))
    #expect(updBanner["state"] as? String == "running")
    let updDoneState = EnvironmentUpdateUIState(
        phase: .finished(summary: EnvironmentUpdateSummary(
            completedAt: t0, updatedCount: 1, deferredCount: 0, failedCount: 0, totalAttempted: 1,
            durationSeconds: 1.0, wasSilent: false, updatedNames: ["Cursor"]
        ), dismissed: false),
        items: [
            EnvironmentSoftwareItem(id: "cursor", name: "Cursor", kind: .aiApp, sourceLabel: "AI 应用", installedVersion: "2.0", latestVersion: "2.0", status: .updated),
            EnvironmentSoftwareItem(id: "codex", name: "codex", kind: .cli, sourceLabel: "npm", installedVersion: "1.0", latestVersion: "1.1", status: .updating),
        ],
        lastCheckedAt: t0
    )
    let updDoneBanner = try #require(MacMonitorPresenter.updateBannerBlock(state: updDoneState, now: t0, compact: false, locale: .zhHans))
    #expect(updDoneBanner["state"] as? String == "done")
    let expandedUpd = MacMonitorPresenter.environmentUpdatesBlocks(state: updDoneState, options: opts, expanded: true, locale: .zhHans)
    let updListBlock = try #require(expandedUpd.blocks.first { ($0["id"] as? String) == "page-updates" })
    let updRows = try #require(updListBlock["rows"] as? [[String: Any]])
    #expect(updRows.first { ($0["id"] as? String) == "env-cursor" }?["state"] as? String == "done")
    #expect(updRows.first { ($0["id"] as? String) == "env-codex" }?["state"] as? String == "running")

    // 2. Shared log rate normalization: idle 3 KB/s stays calm (<0.5), 10 MB/s hits 1.0, RX & TX share scale
    let idlePair = TelemetryAlgorithms.normalizeLogRatePair(primary: [3_072, 2_048, 4_096], secondary: [1_024, 2_048, 1_536], floor: 65_536)
    #expect((idlePair.primary.max() ?? 1.0) < 0.50, "idle 3-4 KB/s must not stretch to 1.0 full height")
    #expect((idlePair.primary.max() ?? 0.0) > 0.25, "idle 3-4 KB/s should still remain visibly above zero")
    #expect((idlePair.secondary.max() ?? 1.0) < (idlePair.primary.max() ?? 0.0))

    let activePair = TelemetryAlgorithms.normalizeLogRatePair(primary: [51_200, 10_485_760], secondary: [51_200, 102_400], floor: 65_536)
    #expect(abs(activePair.primary[1] - 1.0) < 0.001)
    #expect(activePair.primary[0] > 0.35 && activePair.primary[0] < 0.55)
    #expect(activePair.secondary[1] < activePair.primary[1])

    // 3. Single-display desktop (no built-in display, 1 external monitor) labels sleep action honestly as "息屏" / "关闭屏幕"
    let singleDesktop = DisplayPowerState(hasBuiltinDisplay: false, activeExternalDisplayCount: 1, externalDisplayNames: ["Studio Display"])
    let popDesktop = MacMonitorPresenter.popoverDocument(snapshot: snapshot, options: opts, locale: .zhHans, displayPower: singleDesktop, now: t0)
    let popDesktopAct = try #require((popDesktop["blocks"] as? [[String: Any]])?.first { ($0["id"] as? String) == "pop-actions" }?["items"] as? [[String: Any]])
    #expect(popDesktopAct.first { ($0["id"] as? String) == "toggle-external-display" }?["title"] as? String == "息屏")
    let pageDesktop = MacMonitorPresenter.pageDocument(snapshot: snapshot, options: opts, locale: .zhHans, displayPower: singleDesktop, now: t0)
    let pageDesktopPeriphRows = try #require((pageDesktop["blocks"] as? [[String: Any]])?.first { ($0["id"] as? String) == "page-peripherals" }?["rows"] as? [[String: Any]])
    let pageDesktopExtRow = try #require(pageDesktopPeriphRows.first { ($0["id"] as? String) == "periph-external-display" })
    #expect((pageDesktopExtRow["action"] as? [String: Any])?["title"] as? String == "关闭屏幕")

    // 4. CJK-aware display-width truncation prevents wide Chinese BT names from crushing the card label
    #expect(MacMonitorPresenter.truncateDisplayWidth("小米蓝牙语音遥控器", maxUnits: 12) == "小米蓝牙语音…")
    #expect(MacMonitorPresenter.truncateDisplayWidth("AirPods Pro", maxUnits: 12) == "AirPods Pro")

    // 5. Collapsed AI storage governance shows full group totals reconciling with section total, plus `state: "running"` while cleaning
    let manyStorageItems: [AIStorageGovernanceItem] = (1...6).map { i in
        AIStorageGovernanceItem(
            id: "clean-\(i)", category: .codexSessions, titleZh: "可清 \(i)", titleEn: "Clean \(i)",
            detailZh: "详情", detailEn: "Detail", symbol: "doc.text",
            bytes: 1_073_741_824, itemCount: 1, rootPath: "/tmp/c\(i)", actionMode: .cleanableWithAgeFilter
        )
    } + [
        AIStorageGovernanceItem(
            id: "adv-1", category: .databaseBloat, titleZh: "只读库", titleEn: "Advisory DB",
            detailZh: "只读", detailEn: "Read-only", symbol: "cylinder.split.1x2",
            bytes: 536_870_912, itemCount: 1, rootPath: "/tmp/a1", actionMode: .revealOnly
        ),
    ]
    let storageState = AIStorageGovernanceUIState(items: manyStorageItems, isCleaningItemID: "clean-1")
    let storageBlocks = MacMonitorPresenter.aiStorageGovernanceBlocks(state: storageState, expanded: false, supportsFormAction: true, locale: .zhHans, now: t0)
    let storageRows = try #require((storageBlocks.first { ($0["id"] as? String) == "page-ai-storage" })?["rows"] as? [[String: Any]])
    let cleanGroup = try #require(storageRows.first { ($0["id"] as? String) == "ai-storage-group-cleanable" })
    let advGroup = try #require(storageRows.first { ($0["id"] as? String) == "ai-storage-group-advisory" })
    #expect(cleanGroup["value"] as? String == "6.00 GB", "collapsed group header must show full 6 GB cleanable total")
    #expect(advGroup["value"] as? String == "512 MB", "advisory group must stay visible even when top-5 are all cleanable")
    let cleaningRow = try #require(storageRows.first { ($0["id"] as? String) == "ai-storage-clean-1" })
    #expect(cleaningRow["state"] as? String == "running")
}

@Test("Holistic v2.2.8 upgrade: 4-layer main page order, single idle header action, local AI runtimes, AI footprint, adaptive popover 4th card, AC battery drain alert, ModelScope advisory, and silent piggyback update check")
func holisticLayoutLocalAIAndAdaptivePopoverInvariants() throws {
    let t0 = Date(timeIntervalSince1970: 9_600_000)
    let base = makeFixtureSnapshot(now: t0)
    let opts = MonitorOptions()

    // 1. Ollama `/api/ps` parsing + local AI runtime detection + AI process footprint
    let ollamaJSON = Data(#"{"models":[{"name":"qwen2.5:14b","size":9000000000,"size_vram":9000000000},{"name":"nomic-embed-text","size":274000000,"size_vram":274000000}]}"#.utf8)
    let parsedModels = TelemetryAlgorithms.parseOllamaPSResponse(ollamaJSON)
    #expect(parsedModels.count == 2)
    #expect(parsedModels[0].name == "qwen2.5:14b")
    #expect(parsedModels[0].vramBytes == 9_000_000_000)

    let sampleProcs: [ProcessSnapshot] = [
        ProcessSnapshot(pid: 10, ppid: 1, state: "S", name: "ollama", command: "/opt/homebrew/bin/ollama", cpuPercent: 12.0, memoryPercent: 2.0, rssBytes: 400_000_000),
        ProcessSnapshot(pid: 11, ppid: 1, state: "S", name: "Cursor", command: "/Applications/Cursor.app/Contents/MacOS/Cursor", cpuPercent: 18.0, memoryPercent: 8.0, rssBytes: 1_500_000_000),
        ProcessSnapshot(pid: 12, ppid: 11, state: "S", name: "Cursor Helper (Renderer)", command: "/Applications/Cursor.app/Contents/Frameworks/Cursor Helper (Renderer).app/Contents/MacOS/Cursor Helper (Renderer)", cpuPercent: 24.0, memoryPercent: 12.0, rssBytes: 2_500_000_000),
        ProcessSnapshot(pid: 13, ppid: 1, state: "S", name: "LM Studio", command: "/Applications/LM Studio.app/Contents/MacOS/LM Studio", cpuPercent: 3.0, memoryPercent: 5.0, rssBytes: 1_200_000_000),
        ProcessSnapshot(pid: 14, ppid: 1, state: "S", name: "OrbStack", command: "/Applications/OrbStack.app/Contents/MacOS/OrbStack", cpuPercent: 4.0, memoryPercent: 10.0, rssBytes: 3_000_000_000),
        ProcessSnapshot(pid: 15, ppid: 1, state: "S", name: "Safari", command: "/Applications/Safari.app/Contents/MacOS/Safari", cpuPercent: 5.0, memoryPercent: 4.0, rssBytes: 800_000_000),
    ]
    let runtimes = TelemetryAlgorithms.detectLocalAIRuntimes(from: sampleProcs, ollamaModels: parsedModels)
    #expect(runtimes.map(\.id) == ["ollama", "orbstack", "lm-studio"])
    #expect(runtimes[0].loadedModels.count == 2)
    #expect(runtimes[0].effectiveMemoryBytes == 9_274_000_000)

    let footprint = TelemetryAlgorithms.computeAIProcessFootprint(from: sampleProcs)
    // Ollama + Cursor (aggregated) + LM Studio = 3 AI tools (Safari & OrbStack excluded from AI tools total)
    #expect(footprint.appCount == 3)
    #expect(footprint.totalRSSBytes == 5_600_000_000)
    #expect(abs(footprint.totalCPUPercent - 57.0) < 0.01)

    // 2. Plugged-in battery drain detection + Layer 1 alert + 4-layer main page ordering
    let drainingLaptopPower = PowerSnapshot(
        hasBattery: true, batteryPercent: 62, isCharging: false, isPluggedIn: true,
        timeRemainingMinutes: nil, cycleCount: 80, healthPercent: 96, condition: "正常",
        batteryTempCelsius: 36.0, adapterWatts: 30, systemPowerWatts: 46.0, batteryPowerWatts: 16.0
    )
    #expect(drainingLaptopPower.isPluggedInDraining == true)
    #expect(abs((drainingLaptopPower.pluggedInDrainWatts ?? 0) - 16.0) < 0.01)

    let highMemSnapshot = MemorySnapshot(
        usedBytes: 14_000_000_000, totalBytes: 16_000_000_000, usedFraction: 0.875,
        swapUsedBytes: 2_000_000_000, swapTotalBytes: 4_000_000_000,
        pressureLabel: "偏高", pressureLevel: 2
    )
    let richSnap = MacSystemSnapshot(
        timestamp: t0,
        hardware: base.hardware,
        cpu: base.cpu,
        memory: highMemSnapshot,
        gpu: base.gpu,
        network: base.network,
        diskIO: base.diskIO,
        disks: base.disks,
        power: drainingLaptopPower,
        sensors: base.sensors,
        bluetoothDevices: base.bluetoothDevices,
        topProcesses: TelemetryAlgorithms.aggregateProcessesByApp(sampleProcs, sortBy: "cpu", limit: 6),
        processCollectedAt: t0,
        processAlerts: [],
        zombieCount: 0,
        zombieParents: [],
        history: base.history,
        localAIRuntimes: runtimes,
        aiProcessFootprint: footprint
    )

    let primaryAlert = try #require(MacMonitorPresenter.evaluatePrimaryAlert(snapshot: richSnap, options: opts, locale: .zhHans))
    #expect(primaryAlert.id == "alert-power-drain")

    let storageState = AIStorageGovernanceUIState(items: [
        AIStorageGovernanceItem(
            id: "codex-sessions", category: .codexSessions, titleZh: "Codex 会话", titleEn: "Codex Sessions",
            detailZh: "10 个文件", detailEn: "10 files", symbol: "doc.text",
            bytes: 1_073_741_824, itemCount: 10, rootPath: "/tmp/codex", actionMode: .cleanableWithAgeFilter
        ),
    ])
    let page = MacMonitorPresenter.pageDocument(
        snapshot: richSnap,
        options: opts,
        supportsBarsBlock: true,
        locale: .zhHans,
        updates: .empty,
        aiStorage: storageState,
        now: t0
    )

    // Steady-state headerActions anchors `[optimize-now (primary), toggle-keep-awake (secondary)]` (zero floating quick-controls bar)
    let headerActions = try #require(page["headerActions"] as? [[String: Any]])
    #expect(headerActions.count == 2)
    #expect(headerActions[0]["id"] as? String == "optimize-now")
    #expect(headerActions[0]["style"] as? String == "primary")
    #expect(headerActions[1]["id"] as? String == "toggle-keep-awake")
    #expect(headerActions[1]["style"] as? String == "secondary")

    // Verify strict 4-layer progressive block order with zero floating action strips:
    // Layer 1 (alerts) -> Layer 2 (metrics -> local-ai -> processes) -> Layer 3 (ai-storage -> updates) -> Layer 4 (cpu-cores -> peripherals)
    let blockIDs = try #require(page["blocks"] as? [[String: Any]]).compactMap { $0["id"] as? String }
    #expect(!blockIDs.contains("page-quick-controls"))
    #expect(!blockIDs.contains("page-processes-controls"))
    let idxAlert = try #require(blockIDs.firstIndex(of: "alert-power-drain"))
    let idxMetrics = try #require(blockIDs.firstIndex(of: "page-metrics"))
    let idxLocalAI = try #require(blockIDs.firstIndex(of: "page-local-ai"))
    let idxProcs = try #require(blockIDs.firstIndex(of: "page-processes"))
    let idxStorage = try #require(blockIDs.firstIndex(of: "page-ai-storage"))
    let idxUpdates = try #require(blockIDs.firstIndex(of: "page-updates"))
    let idxBars = try #require(blockIDs.firstIndex(of: "page-cpu-cores"))
    let idxPeriph = try #require(blockIDs.firstIndex(of: "page-peripherals"))
    #expect(idxAlert < idxMetrics)
    #expect(idxMetrics < idxLocalAI)
    #expect(idxLocalAI < idxProcs)
    #expect(idxProcs < idxStorage)
    #expect(idxStorage < idxUpdates)
    #expect(idxUpdates < idxBars)
    #expect(idxBars < idxPeriph)

    // Processes title includes AI tools total footprint & anchored footer row nudges memory sort on pressure >= 2
    let procsBlock = try #require((page["blocks"] as? [[String: Any]])?[idxProcs])
    #expect((procsBlock["title"] as? String)?.contains("AI 工具") == true)
    let procRows = try #require(procsBlock["rows"] as? [[String: Any]])
    let sortRow = try #require(procRows.first { ($0["id"] as? String) == "proc-toggle-sort" })
    let sortAction = try #require(sortRow["action"] as? [String: Any])
    #expect(sortAction["id"] as? String == "toggle-sort")
    #expect(sortAction["style"] as? String == "secondary")
    #expect((sortAction["title"] as? String)?.contains("内存") == true)

    // Unchecked updates row lives in Layer 3 with direct `check-updates` entry
    let updBlock = try #require((page["blocks"] as? [[String: Any]])?[idxUpdates])
    let updFirstRow = try #require((updBlock["rows"] as? [[String: Any]])?.first)
    #expect(updFirstRow["id"] as? String == "env-summary-unchecked")
    #expect((updFirstRow["action"] as? [String: Any])?["id"] as? String == "check-updates")

    // Laptop m-power card reflects plugged-in draining state
    let metricItems = try #require(((page["blocks"] as? [[String: Any]])?[idxMetrics])?["items"] as? [[String: Any]])
    let powerCard = try #require(metricItems.first { ($0["id"] as? String) == "m-power" })
    #expect(powerCard["badge"] as? String == "耗电中")
    #expect(powerCard["badgeTone"] as? String == "warning")

    // 3. Adaptive 380pt popover 4th Bento card across laptop, urgent low BT, and zero-BT desktop
    let popLaptop = MacMonitorPresenter.popoverDocument(snapshot: richSnap, options: opts, locale: .zhHans, now: t0)
    let popLaptopMetrics = try #require((popLaptop["blocks"] as? [[String: Any]])?.first { ($0["id"] as? String) == "pop-metrics" }?["items"] as? [[String: Any]])
    #expect(popLaptopMetrics[3]["id"] as? String == "pm-power")
    #expect(popLaptopMetrics[3]["badge"] as? String == "耗电中")

    let lowBTLaptop = MacSystemSnapshot(
        timestamp: t0, hardware: base.hardware, cpu: base.cpu, memory: base.memory, gpu: base.gpu,
        network: base.network, diskIO: base.diskIO, disks: base.disks, power: drainingLaptopPower,
        sensors: base.sensors,
        bluetoothDevices: [BluetoothDeviceSnapshot(name: "AirPods Pro", typeLabel: "耳机", batteryPercent: 18, batteryDetail: nil, rssi: -60)],
        topProcesses: base.topProcesses, history: base.history
    )
    let popLowBT = MacMonitorPresenter.popoverDocument(snapshot: lowBTLaptop, options: opts, locale: .zhHans, now: t0)
    let popLowBTMetrics = try #require((popLowBT["blocks"] as? [[String: Any]])?.first { ($0["id"] as? String) == "pop-metrics" }?["items"] as? [[String: Any]])
    #expect(popLowBTMetrics[3]["id"] as? String == "pm-bt", "urgent <=25% Bluetooth battery must override laptop battery card")

    let zeroBTDesktop = MacSystemSnapshot(
        timestamp: t0, hardware: base.hardware, cpu: base.cpu, memory: base.memory, gpu: base.gpu,
        network: base.network, diskIO: base.diskIO, disks: base.disks, power: base.power,
        sensors: base.sensors, bluetoothDevices: [], topProcesses: base.topProcesses, history: base.history
    )
    let popZeroBT = MacMonitorPresenter.popoverDocument(snapshot: zeroBTDesktop, options: opts, locale: .zhHans, now: t0)
    let popZeroBTMetrics = try #require((popZeroBT["blocks"] as? [[String: Any]])?.first { ($0["id"] as? String) == "pop-metrics" }?["items"] as? [[String: Any]])
    #expect(popZeroBTMetrics[3]["id"] as? String == "pm-power", "desktop with 0 BT devices shows live watts instead of '蓝牙 0 台'")
    #expect(popZeroBTMetrics[3]["value"] as? String == "4.8 W")

    // 4. ModelScope local model cache scanned as strictly read-only advisory
    let tmpHome = FileManager.default.temporaryDirectory.appendingPathComponent("mac-monitor-ms-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: tmpHome) }
    let msDir = tmpHome.appendingPathComponent(".cache/modelscope/hub/Qwen", isDirectory: true)
    try FileManager.default.createDirectory(at: msDir, withIntermediateDirectories: true)
    try Data(count: 256 * 1024).write(to: msDir.appendingPathComponent("model.safetensors"))
    let msItems = AIStorageScanner.scan(homeDirectory: tmpHome, now: t0, minItemBytes: 1024, minModelBytes: 64 * 1024)
    let msItem = try #require(msItems.first { $0.id == "modelscope-models-store" })
    #expect(msItem.actionMode == .revealOnly)

    // 5. Silent background piggyback update check updates items without switching phase to `.checking`
    final class StubScanner: EnvironmentScanning, @unchecked Sendable {
        var calls = 0
        var itemsToReturn: [EnvironmentSoftwareItem] = [
            EnvironmentSoftwareItem(id: "claude", name: "Claude", kind: .aiApp, sourceLabel: "AI 应用", installedVersion: "1.0", latestVersion: "1.1", status: .updateAvailable),
        ]
        func scanEnvironment(onProgress: @escaping @Sendable (Double, String) -> Void) -> [EnvironmentSoftwareItem] {
            calls += 1
            onProgress(0.5, "checking")
            return itemsToReturn
        }
    }
    let stubScanner = StubScanner()
    let coord = EnvironmentUpdateCoordinator(scanner: stubScanner, minStepDurationSeconds: 0)
    let sem = DispatchSemaphore(value: 0)
    final class StateBox: @unchecked Sendable { var state: EnvironmentUpdateUIState? }
    let box = StateBox()
    let started = coord.triggerSilentBackgroundCheck(now: t0, minAgeSeconds: 1800) { st in
        box.state = st
        sem.signal()
    }
    #expect(started == true)
    #expect(coord.currentState(now: t0).phase == .idle, "silent piggyback check must NOT enter `.checking` phase")
    #expect(sem.wait(timeout: .now() + 2.0) == .success)
    #expect(box.state?.pendingUpdateCount == 1)
    #expect(coord.currentState(now: t0).phase == .idle)
    // Immediate repeat within minAgeSeconds is rejected
    let skipped = coord.triggerSilentBackgroundCheck(now: Date.now, minAgeSeconds: 1800) { _ in }
    #expect(skipped == false)
}

@Test("Host v2.8.0 UI primitives: mirror raw network trace, unified memory composition, wash rows, stable app IDs, arc270 split dial, auto disk segments, skyline raw CPU bars, and compact JSON float quantization")
func hostV280ChartsCompositionWashAndQuantization() throws {
    let t0 = Date(timeIntervalSince1970: 9_700_000)
    let base = makeFixtureSnapshot(now: t0)
    let opts = MonitorOptions()

    let richHistory = TelemetryHistorySnapshot(
        netRx: [0.1, 0.4, 0.7],
        netTx: [0.05, 0.15, 0.2],
        cpu: [0.2, 0.35, 0.5],
        gpu: [0.1, 0.25, 0.3],
        powerWatts: [0.2, 0.4, 0.6],
        rawNetRxBytesPerSec: [500_000, 2_200_000, 4_800_000],
        rawNetTxBytesPerSec: [120_000, 480_000, 900_000],
        rawCPUPercent: [20.123456, 35.6789, 50.1111],
        rawGPUPercent: [10.0, 25.4, 30.8],
        rawPowerWatts: [12.345, 24.678, 31.222],
        sampleSpanSeconds: 185
    )
    let memWithBreakdown = MemorySnapshot(
        usedBytes: 22_000_000_000, totalBytes: 36_000_000_000, usedFraction: 22.0 / 36.0,
        appBytes: 12_000_000_000, wiredBytes: 6_000_000_000, compressedBytes: 4_000_000_000,
        cachedBytes: 5_000_000_000, swapUsedBytes: 1_500_000_000, swapTotalBytes: 4_000_000_000,
        pressureLabel: "正常", pressureLevel: 1
    )
    let cursorA = ProcessSnapshot(pid: 1001, ppid: 1, state: "S", name: "Cursor", command: "/Applications/Cursor.app/Contents/MacOS/Cursor", cpuPercent: 28.0, memoryPercent: 10.0, rssBytes: 3_000_000_000, processCount: 6)
    let cursorB = ProcessSnapshot(pid: 9999, ppid: 1, state: "S", name: "Cursor", command: "/Applications/Cursor.app/Contents/Frameworks/Cursor Helper.app/Contents/MacOS/Cursor Helper", cpuPercent: 32.0, memoryPercent: 10.0, rssBytes: 3_000_000_000, processCount: 6)
    let snap = MacSystemSnapshot(
        timestamp: t0,
        hardware: base.hardware,
        cpu: base.cpu,
        memory: memWithBreakdown,
        gpu: base.gpu,
        network: base.network,
        diskIO: base.diskIO,
        disks: base.disks,
        power: base.power,
        sensors: base.sensors,
        bluetoothDevices: base.bluetoothDevices,
        topProcesses: [cursorA],
        processCollectedAt: t0,
        history: richHistory,
        localAIRuntimes: [LocalAIRuntimeSnapshot(id: "ollama", name: "Ollama", symbol: "cpu", port: 11434, rssBytes: 4_000_000_000)],
        aiProcessFootprint: AIProcessFootprint(appCount: 2, totalRSSBytes: 7_000_000_000, totalCPUPercent: 30.0)
    )

    // 1. Stable row ID survives helper PID changes for multi-process `.app` bundles
    #expect(MacMonitorPresenter.stableProcessRowID(prefix: "proc", proc: cursorA) == "proc-app-cursor")
    #expect(MacMonitorPresenter.stableProcessRowID(prefix: "proc", proc: cursorB) == "proc-app-cursor")

    // 2. Host v2.8.0 pageDocument emits mirror raw net trace, raw CPU/GPU/power scales, auto disk segments, composition, wash rows, and skyline raw CPU bars
    let page280 = MacMonitorPresenter.pageDocument(
        snapshot: snap, options: opts, hostCapabilities: .v280, locale: .zhHans, now: t0
    )
    let blocks280 = try #require(page280["blocks"] as? [[String: Any]])
    let ids280 = blocks280.compactMap { $0["id"] as? String }
    let idxMetrics = try #require(ids280.firstIndex(of: "page-metrics"))
    let idxComp = try #require(ids280.firstIndex(of: "page-memory-composition"))
    let idxLocalAI = try #require(ids280.firstIndex(of: "page-local-ai"))
    #expect(idxComp == idxMetrics + 1 && idxComp < idxLocalAI)

    let compBlock = blocks280[idxComp]
    #expect(compBlock["type"] as? String == "composition")
    let compSegs = try #require(compBlock["segments"] as? [[String: Any]])
    #expect(compSegs.count == 5)
    #expect(compSegs.map { $0["series"] as? String } == ["series1", "series2", "series3", "series4", "series5"])

    let metricItems = try #require(blocks280[idxMetrics]["items"] as? [[String: Any]])
    let netCard = try #require(metricItems.first { ($0["id"] as? String) == "m-net" })
    let netVisual = try #require(netCard["visual"] as? [String: Any])
    #expect(netVisual["traceLayout"] as? String == "mirror")
    #expect(netVisual["curveStyle"] as? String == "smooth")
    #expect(netVisual["interactiveProbe"] as? Bool == true)
    let netScale = try #require(netVisual["scale"] as? [String: Any])
    #expect(netScale["mode"] as? String == "raw")
    #expect(netScale["unit"] as? String == "MB/s")
    #expect(netScale["labels"] as? [String] == ["-3m", "现在"])

    let cpuCard = try #require(metricItems.first { ($0["id"] as? String) == "m-cpu" })
    let cpuVisual = try #require(cpuCard["visual"] as? [String: Any])
    #expect((cpuVisual["scale"] as? [String: Any])?["mode"] as? String == "raw")
    #expect(cpuVisual["showBenchmark"] as? Bool == true)

    let diskCard = try #require(metricItems.first { ($0["id"] as? String) == "m-disk" })
    #expect((diskCard["visual"] as? [String: Any])?["segments"] as? String == "auto")
    #expect((diskCard["visual"] as? [String: Any])?["thermalGradient"] as? Bool == true)

    let procBlock = try #require(blocks280.first { ($0["id"] as? String) == "page-processes" })
    let firstProcRow = try #require((procBlock["rows"] as? [[String: Any]])?.first)
    #expect(firstProcRow["id"] as? String == "proc-app-cursor")
    #expect((firstProcRow["visual"] as? [String: Any])?["form"] as? String == "wash")

    let localAIRow = try #require((blocks280[idxLocalAI]["rows"] as? [[String: Any]])?.first)
    #expect((localAIRow["visual"] as? [String: Any])?["form"] as? String == "wash")

    let barsBlock = try #require(blocks280.first { ($0["id"] as? String) == "page-cpu-cores" })
    #expect((barsBlock["visual"] as? [String: Any])?["barStyle"] as? String == "skyline")
    #expect((barsBlock["visual"] as? [String: Any])?["thermalGradient"] as? Bool == true)
    #expect((barsBlock["scale"] as? [String: Any])?["mode"] as? String == "raw")
    let barItems = try #require(barsBlock["items"] as? [[String: Any]])
    #expect(barItems.contains { ($0["highlight"] as? Bool) == true })

    // 3. Compact JSON quantization: zero IEEE-754 floating-point trailing garbage in serialized payload
    let jsonData = try JSONSerialization.data(withJSONObject: page280, options: [])
    let jsonStr = String(decoding: jsonData, as: UTF8.self)
    #expect(!jsonStr.contains("0000000000"))
    #expect(!jsonStr.contains("9999999999"))

    // 4. Laptop battery card on v2.8.0 adopts 270° arc + split layout
    let laptopSnap = MacSystemSnapshot(
        timestamp: t0, hardware: base.hardware, cpu: base.cpu, memory: memWithBreakdown, gpu: base.gpu,
        network: base.network, diskIO: base.diskIO, disks: base.disks,
        power: PowerSnapshot(hasBattery: true, batteryPercent: 80, isCharging: false, isPluggedIn: false, timeRemainingMinutes: 200, cycleCount: 50, healthPercent: 98, condition: "正常", batteryTempCelsius: 30, adapterWatts: nil, systemPowerWatts: 12, batteryPowerWatts: 12),
        sensors: base.sensors, bluetoothDevices: [], topProcesses: [cursorA], history: richHistory
    )
    let laptopPage = MacMonitorPresenter.pageDocument(snapshot: laptopSnap, options: opts, hostCapabilities: .v280, locale: .zhHans, now: t0)
    let laptopMetrics = try #require((laptopPage["blocks"] as? [[String: Any]])?.first { ($0["id"] as? String) == "page-metrics" }?["items"] as? [[String: Any]])
    let laptopPower = try #require(laptopMetrics.first { ($0["id"] as? String) == "m-power" })
    #expect((laptopPower["visual"] as? [String: Any])?["dialStyle"] as? String == "arc270")
    #expect((laptopPower["visual"] as? [String: Any])?["cardLayout"] as? String == "split")

    // 5. Popover on v2.8.0 uses mirror raw trace, auto disk segments, and wash rows; legacy host falls back cleanly
    let pop280 = MacMonitorPresenter.popoverDocument(snapshot: snap, options: opts, hostCapabilities: .v280, now: t0)
    let pop280Blocks = try #require(pop280["blocks"] as? [[String: Any]])
    let popHero = try #require(pop280Blocks.first { ($0["id"] as? String) == "pop-hero" })
    #expect((popHero["visual"] as? [String: Any])?["traceLayout"] as? String == "mirror")
    let popProcs = try #require(pop280Blocks.first { ($0["id"] as? String) == "pop-procs" })
    let popFirstProc = try #require((popProcs["rows"] as? [[String: Any]])?.first)
    #expect((popFirstProc["visual"] as? [String: Any])?["form"] as? String == "wash")

    let pageLegacy = MacMonitorPresenter.pageDocument(snapshot: snap, options: opts, hostCapabilities: .legacy, locale: .zhHans, now: t0)
    let legacyIDs = try #require(pageLegacy["blocks"] as? [[String: Any]]).compactMap { $0["id"] as? String }
    #expect(!legacyIDs.contains("page-memory-composition"))
}

@Test("Server fixes & performance: toggle-sort preserves localAIRuntimes/footprint, menu bar dedupes secondaryGaugeFraction, targeted invalidates, display-sleep backoff, and v2.7.1+ host.schedule.list missedSlots")
func serverV280FixesTargetedInvalidatesAndScheduleMissedSlots() throws {
    let t0 = Date(timeIntervalSince1970: 9_800_000)
    let base = makeFixtureSnapshot(now: t0)

    final class PerfMockCollector: TelemetryCollecting, @unchecked Sendable {
        private let lock = NSLock()
        var snapshot: MacSystemSnapshot
        var asleep = false
        var lastContext: TelemetryCollectionContext?

        init(snapshot: MacSystemSnapshot) { self.snapshot = snapshot }
        var hasLiveDeltaSample: Bool { true }
        func collect(mode: TelemetryCollectionMode, processSort: String) -> MacSystemSnapshot {
            lock.withLock { snapshot }
        }
        func collect(mode: TelemetryCollectionMode, processSort: String, context: TelemetryCollectionContext) -> MacSystemSnapshot {
            lock.withLock {
                lastContext = context
                return snapshot
            }
        }
        func processSnapshotAge(now: Date) -> TimeInterval { 1.0 }
        func sortCachedProcesses(sortBy: String, limit: Int) -> [ProcessSnapshot] {
            lock.withLock { snapshot.topProcesses }
        }
        func isDisplayAsleep() -> Bool { lock.withLock { asleep } }
    }

    let richSnap = MacSystemSnapshot(
        timestamp: t0, hardware: base.hardware, cpu: base.cpu, memory: base.memory, gpu: base.gpu,
        network: base.network, diskIO: base.diskIO, disks: base.disks, power: base.power,
        sensors: base.sensors, bluetoothDevices: base.bluetoothDevices, topProcesses: base.topProcesses,
        processCollectedAt: t0, history: base.history,
        localAIRuntimes: [LocalAIRuntimeSnapshot(id: "ollama", name: "Ollama", symbol: "cpu", port: 11434, rssBytes: 4_000_000_000)],
        aiProcessFootprint: AIProcessFootprint(appCount: 1, totalRSSBytes: 4_000_000_000, totalCPUPercent: 15.0)
    )
    let collector = PerfMockCollector(snapshot: richSnap)
    let spyUpdater = SpyScheduleUpdater()
    let spyStorage = SpyAIStorageGovernor()
    let captured = CapturedMessages()

    let server = MacMonitorServer(
        collector: collector,
        updater: spyUpdater,
        displayPower: MockDisplayPowerController(state: .initial),
        aiStorage: spyStorage,
        writer: { captured.append($0) },
        enableTimer: false
    )

    // 1. Handshake with v2.8.0 + `ui.activityState` + `host.schedule` queries `host.schedule.list` first (never wipes bookkeeping)
    server.handleMessageSync([
        "id": "hs1",
        "method": "plugin.handshake",
        "params": [
            "hostVersion": "2.8.0",
            "hostCapabilities": ["ui.bars", "ui.form", "ui.visual", "ui.activityState", "ui.chartStyles", "ui.chartRawScale", "ui.composition", "ui.mirrorTrace", "host.schedule"],
        ],
    ], now: t0)
    let listReq = try #require(captured.all().first { ($0["method"] as? String) == "host.schedule.list" })
    #expect(captured.all().contains { ($0["method"] as? String) == "host.schedule.set" } == false)

    // Reply with existing update-check (missedSlots: 2) and missing ai-storage-rescan
    server.handleMessageSync([
        "jsonrpc": "2.0",
        "id": listReq["id"] as Any,
        "result": [
            "items": [
                ["id": "ai-env-update-check", "kind": "interval", "nextFireAt": "2026-12-11T18:00:00Z", "lastFiredAt": "2026-12-11T06:00:00Z", "missedSlots": 2],
            ],
        ],
    ], now: t0.addingTimeInterval(0.1))
    #expect(spyUpdater.checkCount == 1, "missedSlots > 0 must trigger catch-up update check")
    let postSets = captured.all().filter { ($0["method"] as? String) == "host.schedule.set" }
    #expect(postSets.count == 1)
    #expect((postSets[0]["params"] as? [String: Any])?["id"] as? String == "ai-storage-rescan")

    // 2. `toggle-sort` preserves `page-local-ai` and AI footprint in immediate action reply (fixes blink bug)
    server.handleMessageSync([
        "id": "act-sort",
        "method": "page.action",
        "params": ["actionId": "toggle-sort"],
    ], now: t0.addingTimeInterval(1.0))
    let sortReply = try #require(captured.all().first { ($0["id"] as? String) == "act-sort" }?["result"] as? [String: Any])
    let sortBlocks = try #require(sortReply["blocks"] as? [[String: Any]])
    #expect(sortBlocks.contains { ($0["id"] as? String) == "page-local-ai" })
    let sortProcs = try #require(sortBlocks.first { ($0["id"] as? String) == "page-processes" })
    #expect((sortProcs["title"] as? String)?.contains("AI 工具") == true)

    // 3. Menu bar dedupe tracks `secondaryGaugeFraction` (network dual-arc: CPU outer + Memory inner)
    let pushesBefore = captured.all().filter { ($0["method"] as? String) == "host.menubar.push" }.count
    let higherMem = MemorySnapshot(
        usedBytes: 14_000_000_000, totalBytes: 16_000_000_000, usedFraction: 0.88,
        pressureLabel: "正常", pressureLevel: 1
    )
    collector.snapshot = MacSystemSnapshot(
        timestamp: t0.addingTimeInterval(3.0), hardware: base.hardware, cpu: base.cpu, memory: higherMem,
        gpu: base.gpu, network: base.network, diskIO: base.diskIO, disks: base.disks, power: base.power,
        sensors: base.sensors, bluetoothDevices: base.bluetoothDevices, topProcesses: base.topProcesses,
        processCollectedAt: t0, history: base.history
    )
    server.refreshAndPush(now: t0.addingTimeInterval(3.0), forceProcesses: false, forceInvalidate: false)
    let pushesAfter = captured.all().filter { ($0["method"] as? String) == "host.menubar.push" }
    #expect(pushesAfter.count == pushesBefore + 1, "secondaryGaugeFraction change must trigger menu bar push")
    let latestMB = try #require(pushesAfter.last?["params"] as? [String: Any])
    #expect(abs((latestMB["secondaryGaugeFraction"] as? Double ?? 0) - 0.88) < 0.01)

    // 4. Targeted invalidation: popover-only view emits `target: "popover"` (not `"all"`)
    server.handleMessageSync(["id": "pop-only", "method": "popover.render", "params": [:]], now: t0.addingTimeInterval(30.0))
    let invCountBefore = captured.all().filter { ($0["method"] as? String) == "host.ui.invalidate" }.count
    server.refreshAndPush(now: t0.addingTimeInterval(35.0), forceProcesses: false, forceInvalidate: false)
    let invAfterPop = captured.all().filter { ($0["method"] as? String) == "host.ui.invalidate" }
    #expect(invAfterPop.count == invCountBefore + 1)
    #expect((invAfterPop.last?["params"] as? [String: Any])?["target"] as? String == "popover")

    // 5. Display-asleep suppresses UI invalidations & passes idle context
    collector.asleep = true
    let invBeforeSleep = captured.all().filter { ($0["method"] as? String) == "host.ui.invalidate" }.count
    server.refreshAndPush(now: t0.addingTimeInterval(38.0), forceProcesses: false, forceInvalidate: false)
    let invAfterSleep = captured.all().filter { ($0["method"] as? String) == "host.ui.invalidate" }.count
    #expect(invAfterSleep == invBeforeSleep, "display-asleep must skip host.ui.invalidate")
    #expect(collector.lastContext?.isUIActive == false)
}

@Test("Host v2.8.1 audit polish: display topology TTL cache, cold-start em-dash unknowns, Row 2 weight parity, coherent polarity, deduped memory detail, aligned lists, and wash peripherals")
func v281AuditPolishTopologyCacheColdStartParityAndPolarity() throws {
    let t0 = Date(timeIntervalSince1970: 9_900_000)
    let base = makeFixtureSnapshot(now: t0)
    let opts = MonitorOptions()

    // 1. LiveDisplayPowerController topology cache hits within TTL, expires after TTL, and clears on invalidate/toggle
    final class CountingDisplayBackend: DisplayHardwareBackend, @unchecked Sendable {
        private let lock = NSLock()
        var inspectCalls = 0
        var topology = DisplayTopologySnapshot(
            allOnlineIDs: [1, 42],
            hasBuiltinActive: true,
            activeExternalIDs: [42],
            inactiveExternalIDs: [],
            externalNames: ["Studio Display"],
            mainDisplayID: 1
        )
        func inspectTopology(trackedDisabledIDs: Set<CGDirectDisplayID>) -> DisplayTopologySnapshot {
            lock.withLock {
                inspectCalls += 1
                return topology
            }
        }
        func setDisplaysEnabled(_ ids: [CGDirectDisplayID], enabled: Bool) -> [CGDirectDisplayID] { ids }
        func sleepDisplaysNow() -> Bool { true }
        func currentBootTimeSeconds() -> Int64 { 1_700_000_000 }
    }
    let countingBackend = CountingDisplayBackend()
    let cachedCtrl = LiveDisplayPowerController(backend: countingBackend, topologyCacheTTL: 3.0)
    _ = cachedCtrl.currentState(now: t0)
    _ = cachedCtrl.currentState(now: t0.addingTimeInterval(0.5))
    _ = cachedCtrl.currentState(now: t0.addingTimeInterval(2.9))
    #expect(countingBackend.inspectCalls == 1, "repeated renders within 3s TTL must reuse cached topology")

    // Advancing past 3s TTL refreshes topology once
    _ = cachedCtrl.currentState(now: t0.addingTimeInterval(3.1))
    #expect(countingBackend.inspectCalls == 2)

    // Explicit `invalidateTopologyCache()` forces immediate re-probe on next call
    cachedCtrl.invalidateTopologyCache()
    _ = cachedCtrl.currentState(now: t0.addingTimeInterval(3.2))
    #expect(countingBackend.inspectCalls == 3)

    // Toggling external display immediately invalidates cache and bypasses cache during grace window
    _ = cachedCtrl.toggleOrSleepExternalDisplay(now: t0.addingTimeInterval(3.3))
    #expect(countingBackend.inspectCalls == 4)
    _ = cachedCtrl.currentState(now: t0.addingTimeInterval(3.5))
    #expect(countingBackend.inspectCalls == 5, "grace window must bypass topology cache to track WindowServer teardown")
    cachedCtrl.shutdown()

    // 2. Cold-start `!hasLiveDelta` outputs `"—"` (zero fake `0%` / `0 KB/s`) across Menu Bar, Popover, and Main Page
    let coldSnap = MacSystemSnapshot(
        timestamp: t0,
        hasLiveDelta: false,
        hardware: base.hardware,
        cpu: CPUSnapshot(usagePercent: 0, perCoreUsage: [], load1: 1.2, load5: 1.1, load15: 1.0, logicalCores: 10),
        memory: base.memory,
        gpu: base.gpu,
        network: NetworkSnapshot(interfaceName: "en0", interfaceDisplayName: "Wi-Fi", ipAddress: "192.168.1.10", rxBytesPerSec: 0, txBytesPerSec: 0),
        diskIO: .zero,
        disks: base.disks,
        power: base.power,
        sensors: base.sensors,
        bluetoothDevices: base.bluetoothDevices,
        topProcesses: [],
        history: .empty
    )
    let coldMB = MacMonitorPresenter.menuBarPayload(snapshot: coldSnap, options: opts, locale: .zhHans, now: t0)
    #expect(coldMB["compactText"] as? String == "—")
    #expect(coldMB["standardText"] as? String == "↓— ↑—")
    #expect(coldMB["gaugeFraction"] == nil)

    let coldPop = MacMonitorPresenter.popoverDocument(snapshot: coldSnap, options: opts, hostCapabilities: .v280, now: t0)
    let coldPopBlocks = try #require(coldPop["blocks"] as? [[String: Any]])
    let coldPopHero = try #require(coldPopBlocks.first { ($0["id"] as? String) == "pop-hero" })
    #expect(coldPopHero["value"] as? String == "—")
    #expect(coldPopHero["unit"] == nil)
    #expect(coldPopHero["sparkline"] == nil)
    let coldPopCPU = try #require((coldPopBlocks.first { ($0["id"] as? String) == "pop-metrics" }?["items"] as? [[String: Any]])?.first { ($0["id"] as? String) == "pm-cpu" })
    #expect(coldPopCPU["value"] as? String == "—")
    #expect(coldPopCPU["progress"] == nil)

    let coldPage = MacMonitorPresenter.pageDocument(snapshot: coldSnap, options: opts, hostCapabilities: .v280, locale: .zhHans, now: t0)
    let coldPageMetrics = try #require((coldPage["blocks"] as? [[String: Any]])?.first { ($0["id"] as? String) == "page-metrics" }?["items"] as? [[String: Any]])
    let coldNet = try #require(coldPageMetrics.first { ($0["id"] as? String) == "m-net" })
    #expect(coldNet["value"] as? String == "—")
    #expect(coldNet["sparkline"] == nil)
    let coldCPU = try #require(coldPageMetrics.first { ($0["id"] as? String) == "m-cpu" })
    #expect(coldCPU["value"] as? String == "—")
    #expect(coldCPU["sparkline"] == nil)

    // 3. v2.8.1 Row 2 weight parity, coherent polarity, deduped memory detail, aligned lists, and wash peripherals
    let richHistory = TelemetryHistorySnapshot(
        netRx: [0.1, 0.5, 0.8], netTx: [0.05, 0.2, 0.3], cpu: [0.2, 0.4, 0.5], gpu: [0.1, 0.2, 0.3],
        powerWatts: [0.2, 0.3, 0.4],
        rawNetRxBytesPerSec: [500_000, 1_500_000, 3_000_000],
        rawNetTxBytesPerSec: [100_000, 400_000, 800_000],
        rawCPUPercent: [20, 40, 50],
        rawGPUPercent: [10, 20, 30],
        rawPowerWatts: [18.0, 24.0, 30.0],
        sampleSpanSeconds: 180
    )
    let warnMem = MemorySnapshot(
        usedBytes: 13_500_000_000, totalBytes: 16_000_000_000, usedFraction: 0.84,
        appBytes: 7_000_000_000, wiredBytes: 3_500_000_000, compressedBytes: 3_000_000_000,
        cachedBytes: 1_500_000_000, swapUsedBytes: 1_200_000_000, swapTotalBytes: 2_000_000_000,
        pressureLabel: "偏高", pressureLevel: 2
    )
    let auditSnap = MacSystemSnapshot(
        timestamp: t0,
        hardware: base.hardware,
        cpu: base.cpu,
        memory: warnMem,
        gpu: base.gpu,
        network: base.network,
        diskIO: base.diskIO,
        disks: base.disks,
        power: base.power, // desktop with systemPowerWatts: 4.8
        sensors: base.sensors,
        bluetoothDevices: [BluetoothDeviceSnapshot(name: "Magic Mouse", typeLabel: "鼠标", batteryPercent: 20, batteryDetail: nil, rssi: -55)],
        topProcesses: base.topProcesses,
        processCollectedAt: t0,
        zombieCount: 2,
        zombieParents: [ZombieParentSnapshot(pid: 88, name: "zsh", count: 2)],
        history: richHistory,
        localAIRuntimes: [LocalAIRuntimeSnapshot(id: "ollama", name: "Ollama", symbol: "cpu", port: 11434, rssBytes: 4_000_000_000, cpuPercent: 14.5)],
        aiProcessFootprint: AIProcessFootprint(appCount: 1, totalRSSBytes: 4_000_000_000, totalCPUPercent: 14.5)
    )

    let page281 = MacMonitorPresenter.pageDocument(snapshot: auditSnap, options: opts, hostCapabilities: .v280, locale: .zhHans, now: t0)
    let blocks281 = try #require(page281["blocks"] as? [[String: Any]])
    #expect(blocks281.contains { ($0["type"] as? String) == "actions" } == false)

    let metrics281 = try #require(blocks281.first { ($0["id"] as? String) == "page-metrics" }?["items"] as? [[String: Any]])
    // Desktop m-power on v2.8.0+ uses compact segments (no tall 46pt sparkline stretching Row 2!)
    let desktopPower = try #require(metrics281.first { ($0["id"] as? String) == "m-power" })
    #expect(desktopPower["sparkline"] == nil)
    #expect((desktopPower["visual"] as? [String: Any])?["form"] as? String == "segments")
    #expect((desktopPower["visual"] as? [String: Any])?["segments"] as? String == "auto")
    #expect((desktopPower["progress"] as? Double) != nil)

    // Memory pressure 2 has coherent `warning` polarity AND omits duplicate Swap from `m-mem.detail` when composition renders
    let mem281 = try #require(metrics281.first { ($0["id"] as? String) == "m-mem" })
    #expect(mem281["tone"] as? String == "warning")
    #expect(mem281["badgeTone"] as? String == "warning")
    #expect((mem281["detail"] as? String)?.contains("Swap") == false)

    // Local AI keeps single aligned right column (no `secondaryValue`) and folds CPU into `subtitle`
    let localAIRow = try #require((blocks281.first { ($0["id"] as? String) == "page-local-ai" }?["rows"] as? [[String: Any]])?.first)
    #expect(localAIRow["secondaryValue"] == nil)
    #expect((localAIRow["subtitle"] as? String)?.contains("CPU 15%") == true)

    // Zombie row aligns `secondaryValue: "Z 状态"` and stays quiet (no badge) when count < 5
    let procRows281 = try #require(blocks281.first { ($0["id"] as? String) == "page-processes" }?["rows"] as? [[String: Any]])
    let zombieRow = try #require(procRows281.first { ($0["id"] as? String) == "proc-zombies" })
    #expect(zombieRow["secondaryValue"] as? String == "Z 状态")
    #expect(zombieRow["badge"] == nil)

    // Peripherals Bluetooth row adopts `wash` on v2.8.0+
    let periphRows281 = try #require(blocks281.first { ($0["id"] as? String) == "page-peripherals" }?["rows"] as? [[String: Any]])
    let btRow281 = try #require(periphRows281.first { ($0["id"] as? String) == "bt-Magic Mouse" })
    #expect((btRow281["visual"] as? [String: Any])?["form"] as? String == "wash")

    // Popover: 28pt `pop-hero` omits bottom `scale.labels`, `pm-mem` & `pm-bt` have coherent warning polarity,
    // and zero-BT desktop `pm-power` has `track` + `progress` matching `pm-disk` height!
    let pop281 = MacMonitorPresenter.popoverDocument(snapshot: auditSnap, options: opts, hostCapabilities: .v280, now: t0)
    let pop281Blocks = try #require(pop281["blocks"] as? [[String: Any]])
    let pop281Hero = try #require(pop281Blocks.first { ($0["id"] as? String) == "pop-hero" })
    let pop281Scale = try #require((pop281Hero["visual"] as? [String: Any])?["scale"] as? [String: Any])
    #expect(pop281Scale["labels"] == nil, "28pt popover waveform must omit cramped bottom time labels")
    let pop281Metrics = try #require(pop281Blocks.first { ($0["id"] as? String) == "pop-metrics" }?["items"] as? [[String: Any]])
    let popMem281 = try #require(pop281Metrics.first { ($0["id"] as? String) == "pm-mem" })
    #expect(popMem281["tone"] as? String == "warning")
    let popBT281 = try #require(pop281Metrics.first { ($0["id"] as? String) == "pm-bt" })
    #expect(popBT281["tone"] as? String == "warning")

    let zeroBTDesktopSnap = MacSystemSnapshot(
        timestamp: t0, hardware: base.hardware, cpu: base.cpu, memory: base.memory, gpu: base.gpu,
        network: base.network, diskIO: base.diskIO, disks: base.disks, power: base.power,
        sensors: base.sensors, bluetoothDevices: [], topProcesses: base.topProcesses, history: richHistory
    )
    let popDesktop281 = MacMonitorPresenter.popoverDocument(snapshot: zeroBTDesktopSnap, options: opts, hostCapabilities: .v280, now: t0)
    let popDesktopMetrics = try #require((popDesktop281["blocks"] as? [[String: Any]])?.first { ($0["id"] as? String) == "pop-metrics" }?["items"] as? [[String: Any]])
    let popDesktopPower = try #require(popDesktopMetrics.first { ($0["id"] as? String) == "pm-power" })
    #expect((popDesktopPower["visual"] as? [String: Any])?["form"] as? String == "track")
    #expect((popDesktopPower["progress"] as? Double) != nil)

    // AI Storage expand row copy deduplication ("其余 N 项..." + "展开全部")
    let sevenStorageItems: [AIStorageGovernanceItem] = (1...7).map { i in
        AIStorageGovernanceItem(
            id: "s-\(i)", category: .codexSessions, titleZh: "项 \(i)", titleEn: "Item \(i)",
            detailZh: "详情", detailEn: "Detail", symbol: "doc.text",
            bytes: 100_000_000, itemCount: 1, rootPath: "/tmp/s\(i)", actionMode: .cleanableWhole
        )
    }
    let stBlocks = MacMonitorPresenter.aiStorageGovernanceBlocks(
        state: AIStorageGovernanceUIState(items: sevenStorageItems),
        expanded: false, supportsFormAction: true, supportsWashRows: true, locale: .zhHans, now: t0
    )
    let stRows = try #require((stBlocks.first { ($0["id"] as? String) == "page-ai-storage" })?["rows"] as? [[String: Any]])
    let expandRow = try #require(stRows.first { ($0["id"] as? String) == "ai-storage-toggle-expand" })
    #expect((expandRow["title"] as? String)?.contains("其余 2 项") == true)
    #expect((expandRow["action"] as? [String: Any])?["title"] as? String == "展开全部")
}
