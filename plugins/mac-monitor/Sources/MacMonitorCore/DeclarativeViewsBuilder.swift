import Foundation

// MARK: - Plugin Options & Native Declarative Document Builder

public struct MonitorOptions: Sendable, Equatable {
    public var menuBarMetric: String = "network" // network | cpu | cpu_gpu | disk | power | bluetooth
    public var refreshSeconds: Double = 3.0
    public var processSort: String = "cpu" // cpu | memory
    public var runawayProcessAlert: Bool = true
    public var lowBatteryAlert: Bool = true
    public var lowDiskAlert: Bool = true

    public init() {}

    public mutating func apply(raw: [String: Any]) {
        if let v = raw["menuBarMetric"] as? String, !v.isEmpty { menuBarMetric = v }
        if let v = raw["refreshSeconds"] as? String, let sec = Double(v) {
            refreshSeconds = min(30, max(1.5, sec))
        } else if let v = raw["refreshSeconds"] as? NSNumber {
            refreshSeconds = min(30, max(1.5, v.doubleValue))
        }
        if let v = raw["processSort"] as? String, v == "cpu" || v == "memory" {
            processSort = v
        }
        if let v = raw["runawayProcessAlert"] as? Bool { runawayProcessAlert = v }
        if let v = raw["lowBatteryAlert"] as? Bool { lowBatteryAlert = v }
        if let v = raw["lowDiskAlert"] as? Bool { lowDiskAlert = v }
    }
}

public enum MacMonitorPresenter {
    public static let pluginID = "com.aibro.plugin.mac-monitor"
    public static let pluginName = "Mac 状态监控"
    public static let pluginVersion = "1.4.0"

    // MARK: Formatting Helpers

    public static func formatRate(_ bytesPerSec: Double, compact: Bool = false) -> String {
        let clamped = max(0, bytesPerSec)
        if clamped >= 1_048_576 {
            let mb = clamped / 1_048_576.0
            let oneDec = String(format: "%.1f", mb)
            if mb >= 100 || oneDec == "100.0" {
                return String(format: "%.0f", mb) + (compact ? "M" : " MB/s")
            }
            if mb >= 10 || oneDec == "10.0" {
                return String(format: "%.0f", mb) + (compact ? "M" : " MB/s")
            }
            return oneDec + (compact ? "M" : " MB/s")
        }
        if clamped >= 1_024 {
            let kb = clamped / 1_024.0
            if kb >= 999.5 {
                return (compact ? "1.0M" : "1.0 MB/s")
            }
            return String(format: "%.0f", kb) + (compact ? "K" : " KB/s")
        }
        return compact ? "0K" : "0 KB/s"
    }

    public static func formatBytes(_ bytes: UInt64) -> String {
        let gb = Double(bytes) / 1_073_741_824.0
        if gb >= 1000 {
            return String(format: "%.2f TB", gb / 1024.0)
        }
        if gb >= 10 {
            return String(format: "%.1f GB", gb)
        }
        if gb >= 1 {
            return String(format: "%.2f GB", gb)
        }
        let mb = Double(bytes) / 1_048_576.0
        return String(format: "%.0f MB", mb)
    }

    /// Decimal (base-1000) byte formatting matching macOS Finder & Storage Settings for disk volumes.
    public static func formatDiskBytes(_ bytes: UInt64) -> String {
        let tb = Double(bytes) / 1_000_000_000_000.0
        if tb >= 1.0 {
            return String(format: "%.2f TB", tb)
        }
        let gb = Double(bytes) / 1_000_000_000.0
        if gb >= 10 {
            return String(format: "%.1f GB", gb)
        }
        if gb >= 1 {
            return String(format: "%.2f GB", gb)
        }
        let mb = Double(bytes) / 1_000_000.0
        return String(format: "%.0f MB", mb)
    }

    public static func formatWatts(_ watts: Double) -> String {
        if watts >= 100 {
            return String(format: "%.0f W", watts)
        }
        return String(format: "%.1f W", watts)
    }

    public static func formatRPM(_ rpm: Double) -> String {
        let rounded = Int(max(0, rpm).rounded())
        if rounded >= 1_000 {
            return String(format: "%d,%03d", rounded / 1_000, rounded % 1_000)
        }
        return "\(rounded)"
    }

    public static func formatTemp(_ celsius: Double) -> String {
        "\(Int(celsius.rounded()))℃"
    }

    public static func tempTone(_ celsius: Double) -> String {
        if celsius >= 88 { return "critical" }
        if celsius >= 72 { return "warning" }
        return "neutral"
    }

    public static func bluetoothSymbol(typeLabel: String, name: String) -> String {
        let lower = name.lowercased()
        switch typeLabel {
        case "鼠标": return "computermouse"
        case "键盘": return "keyboard"
        case "触控板": return "rectangle.and.hand.point.up.left"
        case "遥控器": return "av.remote"
        case "耳机", "耳机/音箱":
            return lower.contains("音箱") || lower.contains("speaker") ? "hifispeaker" : "headphones"
        case "音箱": return "hifispeaker"
        case "手柄": return "gamecontroller"
        default: return "dot.radiowaves.left.and.right"
        }
    }

    public static func loadTone(percent: Double) -> String {
        if percent >= 85 { return "critical" }
        if percent >= 65 { return "warning" }
        return "success"
    }

    public static func batteryTone(percent: Int) -> String {
        if percent <= 15 { return "critical" }
        if percent <= 30 { return "warning" }
        return "success"
    }

    public static func diskTone(_ disk: DiskSnapshot) -> String {
        if disk.smartStatus == .failing || disk.isCriticalLowSpace { return "critical" }
        if disk.isWarningLowSpace { return "warning" }
        return "accent"
    }

    // MARK: Objective Highest-Priority Alert (No Subjective Health Score)

    public struct ActiveAlert: Sendable, Equatable {
        public let id: String
        public let title: String
        public let message: String
        public let tone: String // warning | critical
        public let badgeText: String
        public let dedupeKey: String
        public let cooldownSeconds: Int
    }

    public static func evaluatePrimaryAlert(snapshot: MacSystemSnapshot, options: MonitorOptions) -> ActiveAlert? {
        if options.lowDiskAlert, let failing = snapshot.disks.first(where: { $0.smartStatus == .failing }) {
            return ActiveAlert(
                id: "alert-smart",
                title: "磁盘 SMART 状态异常",
                message: "\(failing.name)（\(failing.mountPath)）报告 SMART 故障，请尽快备份重要数据。",
                tone: "critical",
                badgeText: "SMART",
                dedupeKey: "disk-smart-\(failing.mountPath)",
                cooldownSeconds: 3600
            )
        }

        if options.lowDiskAlert, let rootDisk = snapshot.disks.first, rootDisk.isCriticalLowSpace {
            return ActiveAlert(
                id: "alert-disk",
                title: "系统盘剩余空间严重不足",
                message: "\(rootDisk.name) 仅剩 \(formatDiskBytes(rootDisk.availableBytes))（已用 \(Int((rootDisk.usedFraction * 100).rounded()))%），可能影响系统更新与虚拟内存交换。",
                tone: "critical",
                badgeText: "空间低",
                dedupeKey: "disk-low-\(rootDisk.mountPath)",
                cooldownSeconds: 3600
            )
        }

        if options.runawayProcessAlert, let runaway = snapshot.processAlerts.first {
            return ActiveAlert(
                id: "alert-runaway-\(runaway.pid)",
                title: "检测到持续高 CPU 进程",
                message: String(
                    format: "%@ (PID %d) 已持续 %d 秒占用 %.0f%% CPU，请关注是否存在异常循环。",
                    runaway.name,
                    runaway.pid,
                    runaway.sustainedSeconds,
                    runaway.cpuPercent
                ),
                tone: "warning",
                badgeText: "高载",
                dedupeKey: "runaway-\(runaway.pid)-\(runaway.name)",
                cooldownSeconds: 900
            )
        }

        if snapshot.cpu.thermalState == .critical {
            return ActiveAlert(
                id: "alert-thermal",
                title: "系统处于过热限频状态",
                message: "macOS 热压力达到过热级别，当前可能正在降低性能以控制温度。",
                tone: "critical",
                badgeText: "过热",
                dedupeKey: "thermal-critical",
                cooldownSeconds: 1800
            )
        }

        if options.lowBatteryAlert,
           let lowBT = snapshot.bluetoothDevices.first(where: { ($0.batteryPercent ?? 100) < 20 }),
           let pct = lowBT.batteryPercent {
            return ActiveAlert(
                id: "alert-bt",
                title: "蓝牙设备电量低",
                message: "\(lowBT.name)（\(lowBT.typeLabel)）当前电量仅剩 \(pct)%，请及时充电。",
                tone: pct <= 10 ? "critical" : "warning",
                badgeText: "低电",
                dedupeKey: "bt-low-\(lowBT.name)",
                cooldownSeconds: 1800
            )
        }

        return nil
    }

    // MARK: 1. Menu Bar Payload (`menubar.render` & `host.menubar.push`)

    public static func menuBarPayload(snapshot: MacSystemSnapshot, options: MonitorOptions) -> [String: Any] {
        let rxShort = formatRate(snapshot.network.rxBytesPerSec, compact: true)
        let txShort = formatRate(snapshot.network.txBytesPerSec, compact: true)
        let cpuInt = Int(snapshot.cpu.usagePercent.rounded())
        let gpuInt = snapshot.gpu.deviceUtilization.map { Int($0.rounded()) }
        let memInt = Int((snapshot.memory.usedFraction * 100).rounded())
        let rootDisk = snapshot.disks.first
        let lowestBT = snapshot.bluetoothDevices.first(where: { $0.batteryPercent != nil })
        let primaryAlert = evaluatePrimaryAlert(snapshot: snapshot, options: options)

        var symbol = "cpu"
        var compactText = ""
        var standardText = ""
        var detailedText = ""
        var gaugeFraction: Double?
        var secondaryFraction: Double?
        var tone = "healthy"
        var needsAttention = primaryAlert?.tone == "critical"

        switch options.menuBarMetric {
        case "cpu":
            symbol = "cpu"
            compactText = "\(cpuInt)%"
            standardText = "CPU \(cpuInt)%"
            detailedText = "CPU \(cpuInt)% · 内存 \(memInt)%"
            gaugeFraction = min(1, max(0, snapshot.cpu.usagePercent / 100.0))
            secondaryFraction = snapshot.memory.usedFraction
            tone = cpuInt >= 85 ? "critical" : (cpuInt >= 65 ? "warning" : "healthy")
            needsAttention = needsAttention || cpuInt >= 85

        case "cpu_gpu":
            symbol = "cpu"
            let gpuStr = gpuInt.map { "\($0)%" } ?? "—"
            compactText = "C\(cpuInt) G\(gpuInt.map(String.init) ?? "-")"
            standardText = "CPU \(cpuInt)% GPU \(gpuStr)"
            detailedText = "CPU \(cpuInt)% · GPU \(gpuStr) · 内存 \(memInt)%"
            let peak = max(snapshot.cpu.usagePercent, snapshot.gpu.deviceUtilization ?? 0)
            gaugeFraction = min(1, max(0, peak / 100.0))
            secondaryFraction = snapshot.gpu.deviceUtilization.map { min(1, max(0, $0 / 100.0)) }
            tone = peak >= 85 ? "critical" : (peak >= 65 ? "warning" : "healthy")
            needsAttention = needsAttention || peak >= 85

        case "disk":
            symbol = "internaldrive"
            if let disk = rootDisk {
                let avail = formatDiskBytes(disk.availableBytes)
                let usedPct = Int((disk.usedFraction * 100).rounded())
                compactText = avail.replacingOccurrences(of: " ", with: "")
                standardText = "余 \(avail)"
                detailedText = "\(disk.name) 余 \(avail) · 已用 \(usedPct)%"
                gaugeFraction = disk.freeFraction
                tone = disk.isCriticalLowSpace || disk.smartStatus == .failing ? "critical"
                    : (disk.isWarningLowSpace ? "warning" : "healthy")
                needsAttention = needsAttention || disk.isCriticalLowSpace || disk.smartStatus == .failing
            } else {
                compactText = "—"
                standardText = "存储 —"
                detailedText = "存储信息暂不可用"
                tone = "neutral"
            }

        case "power":
            if snapshot.power.hasBattery, let pct = snapshot.power.batteryPercent {
                symbol = snapshot.power.isCharging ? "battery.100percent.bolt" : "battery.100"
                compactText = "\(pct)%"
                if let watts = snapshot.power.systemPowerWatts {
                    standardText = "\(pct)% · \(formatWatts(watts))"
                } else {
                    standardText = "\(pct)% \(snapshot.power.batteryStateLabel)"
                }
                var detailParts = ["电池 \(pct)%（\(snapshot.power.batteryStateLabel)）"]
                if let watts = snapshot.power.systemPowerWatts { detailParts.append("整机 \(formatWatts(watts))") }
                if let health = snapshot.power.healthPercent { detailParts.append("健康 \(health)%") }
                detailedText = detailParts.joined(separator: " · ")
                gaugeFraction = Double(pct) / 100.0
                tone = pct <= 15 && !snapshot.power.isCharging ? "critical"
                    : (pct <= 25 && !snapshot.power.isCharging ? "warning" : "healthy")
                needsAttention = needsAttention || (pct <= 15 && !snapshot.power.isCharging)
            } else if let watts = snapshot.power.systemPowerWatts {
                symbol = "bolt.fill"
                let shortW = formatWatts(watts).replacingOccurrences(of: " ", with: "")
                compactText = shortW
                standardText = "功耗 \(formatWatts(watts))"
                detailedText = "整机 \(formatWatts(watts)) · CPU \(cpuInt)% · 温控\(snapshot.cpu.thermalState.label)"
                gaugeFraction = min(1, max(0, watts / 100.0))
                tone = snapshot.cpu.thermalState == .critical ? "critical"
                    : (snapshot.cpu.thermalState == .serious ? "warning" : "healthy")
            } else {
                symbol = "bolt"
                compactText = "AC"
                standardText = "外接电源"
                detailedText = "外接电源 · 温控\(snapshot.cpu.thermalState.label)"
                tone = "neutral"
            }

        case "bluetooth":
            symbol = "battery.100"
            if let bt = lowestBT, let pct = bt.batteryPercent {
                compactText = "\(pct)%"
                standardText = "\(bt.name) \(pct)%"
                detailedText = "\(bt.name) \(pct)% (\(bt.typeLabel))"
                gaugeFraction = Double(pct) / 100.0
                tone = pct <= 15 ? "critical" : (pct <= 25 ? "warning" : "healthy")
                needsAttention = needsAttention || pct <= 20
            } else {
                compactText = "无外设"
                standardText = "蓝牙无电量"
                detailedText = "未检测到带电量的已连接蓝牙设备"
                tone = "neutral"
            }

        default: // "network"
            symbol = "arrow.up.arrow.down"
            compactText = "↓\(rxShort)"
            standardText = "↓\(rxShort) ↑\(txShort)"
            detailedText = "↓\(rxShort) ↑\(txShort) · CPU \(cpuInt)%"
            gaugeFraction = min(1, max(0, snapshot.cpu.usagePercent / 100.0))
            tone = cpuInt >= 85 ? "warning" : "healthy"
        }

        var tooltipLines = [
            "\(snapshot.hardware.modelName) · \(snapshot.hardware.chipName)",
            "网速：↓ \(formatRate(snapshot.network.rxBytesPerSec)) · ↑ \(formatRate(snapshot.network.txBytesPerSec)) (\(snapshot.network.interfaceDisplayName)\(snapshot.network.proxy.enabled ? " · \(snapshot.network.proxy.shortLabel)" : ""))",
            "CPU：\(cpuInt)% (\(snapshot.cpu.topologySummary))"
                + (snapshot.sensors.cpuTempCelsius.map { " · \(formatTemp($0))" } ?? "")
                + " · 温控：\(snapshot.cpu.thermalState.label)",
            "内存：\(formatBytes(snapshot.memory.usedBytes))/\(formatBytes(snapshot.memory.totalBytes)) (\(snapshot.memory.pressureLabel))"
                + (snapshot.memory.swapUsedBytes > 0 ? " · Swap \(formatBytes(snapshot.memory.swapUsedBytes))" : ""),
            "GPU：\(snapshot.gpu.modelName) \(gpuInt.map { "\($0)%" } ?? "空闲")"
                + (snapshot.sensors.gpuTempCelsius.map { " · \(formatTemp($0))" } ?? ""),
        ]
        if let fan = snapshot.sensors.fans.first {
            tooltipLines.append("风扇：\(formatRPM(fan.actualRPM)) RPM（转速 \(fan.speedPercent)%）")
        }
        if let disk = rootDisk {
            tooltipLines.append(
                "存储：剩余 \(formatDiskBytes(disk.availableBytes)) / \(formatDiskBytes(disk.totalBytes)) · 读 \(formatRate(snapshot.diskIO.readBytesPerSec)) / 写 \(formatRate(snapshot.diskIO.writeBytesPerSec))"
            )
        }
        if snapshot.power.hasBattery, let pct = snapshot.power.batteryPercent {
            var line = "电池：\(pct)%（\(snapshot.power.batteryStateLabel)）"
            if let watts = snapshot.power.systemPowerWatts { line += " · 整机 \(formatWatts(watts))" }
            tooltipLines.append(line)
        } else if let watts = snapshot.power.systemPowerWatts {
            tooltipLines.append("功耗：整机 \(formatWatts(watts))")
        }
        if let bt = lowestBT, let pct = bt.batteryPercent {
            tooltipLines.append("蓝牙：\(bt.name) \(pct)%")
        }

        var result: [String: Any] = [
            "pluginID": pluginID,
            "pluginName": pluginName,
            "symbol": symbol,
            "compactText": compactText,
            "standardText": standardText,
            "detailedText": detailedText,
            "tone": tone,
            "tooltip": tooltipLines.joined(separator: "\n"),
            "needsAttention": needsAttention,
        ]
        if let gaugeFraction { result["gaugeFraction"] = gaugeFraction }
        if let secondaryFraction { result["secondaryGaugeFraction"] = secondaryFraction }
        return result
    }

    // MARK: 2. Menu Bar Popover Document (`popover.render` — Compact 380pt 2-Column Bento Cards)

    public static func popoverDocument(snapshot: MacSystemSnapshot, options: MonitorOptions) -> [String: Any] {
        let cpuInt = Int(snapshot.cpu.usagePercent.rounded())
        let gpuInt = snapshot.gpu.deviceUtilization.map { Int($0.rounded()) }
        let memInt = Int((snapshot.memory.usedFraction * 100).rounded())

        var blocks: [[String: Any]] = []

        // Optional single top alert callout (only when a real abnormal condition is active)
        if let alert = evaluatePrimaryAlert(snapshot: snapshot, options: options) {
            blocks.append([
                "type": "callout",
                "id": "pop-\(alert.id)",
                "title": alert.title,
                "message": alert.message,
                "tone": alert.tone,
            ])
        }

        // Block 1: 2x3 Core Bento Small-Card Grid (Network, CPU, GPU, Memory, Storage, Fan/Power)
        var netDetailParts = ["↑ \(formatRate(snapshot.network.txBytesPerSec, compact: true))"]
        if snapshot.network.proxy.enabled {
            netDetailParts.append(snapshot.network.proxy.isTunnel ? "VPN" : snapshot.network.proxy.kind)
        } else {
            netDetailParts.append(snapshot.network.interfaceDisplayName)
        }
        var popNetCard: [String: Any] = [
            "id": "pm-net",
            "label": "网络",
            "symbol": "network",
            "badge": snapshot.network.interfaceDisplayName,
            "badgeTone": "neutral",
            "value": "↓ \(formatRate(snapshot.network.rxBytesPerSec))",
            "detail": netDetailParts.joined(separator: " · "),
            "tone": "accent",
        ]
        if snapshot.history.netRx.count >= 2 {
            popNetCard["sparkline"] = snapshot.history.netRx
            if snapshot.history.netTx.count >= 2 {
                popNetCard["sparklineSecondary"] = snapshot.history.netTx
            }
        }

        let cpuTempStr = snapshot.sensors.cpuTempCelsius.map(formatTemp)
        let cpuDetail = cpuTempStr.map { "\($0) · \(snapshot.cpu.logicalCores) 核" }
            ?? String(format: "Load %.2f · %d 核", snapshot.cpu.load1, snapshot.cpu.logicalCores)
        var popCPUCard: [String: Any] = [
            "id": "pm-cpu",
            "label": "CPU",
            "symbol": "cpu",
            "value": "\(cpuInt)%",
            "detail": cpuDetail,
            "progress": min(1, max(0, snapshot.cpu.usagePercent / 100.0)),
            "tone": loadTone(percent: snapshot.cpu.usagePercent),
        ]
        if let cpuTemp = snapshot.sensors.cpuTempCelsius {
            popCPUCard["badge"] = formatTemp(cpuTemp)
            popCPUCard["badgeTone"] = tempTone(cpuTemp)
        }
        if !snapshot.cpu.perCoreUsage.isEmpty {
            popCPUCard["miniBars"] = snapshot.cpu.perCoreUsage.prefix(24).map { min(1.0, max(0.0, $0 / 100.0)) }
        }
        if snapshot.history.cpu.count >= 2 {
            popCPUCard["sparkline"] = snapshot.history.cpu
        }

        let gpuTempStr = snapshot.sensors.gpuTempCelsius.map(formatTemp)
        let gpuVramStr = snapshot.gpu.inUseMemoryBytes.map { "显存 \(formatBytes($0))" }
        let gpuDetail = [gpuTempStr, gpuVramStr ?? snapshot.gpu.modelName].compactMap { $0 }.joined(separator: " · ")
        var popGPUCard: [String: Any] = [
            "id": "pm-gpu",
            "label": "GPU",
            "symbol": "cpu.fill",
            "value": gpuInt.map { "\($0)%" } ?? "空闲",
            "detail": gpuDetail,
            "progress": (snapshot.gpu.deviceUtilization ?? 0) / 100.0,
            "tone": loadTone(percent: snapshot.gpu.deviceUtilization ?? 0),
        ]
        if let gpuTemp = snapshot.sensors.gpuTempCelsius {
            popGPUCard["badge"] = formatTemp(gpuTemp)
            popGPUCard["badgeTone"] = tempTone(gpuTemp)
        }
        if snapshot.history.gpu.count >= 2 {
            popGPUCard["sparkline"] = snapshot.history.gpu
        }

        let memTone = snapshot.memory.pressureLevel >= 4 ? "critical" : (snapshot.memory.pressureLevel >= 2 ? "warning" : "success")
        let memDetail = snapshot.memory.swapUsedBytes > 0
            ? "\(formatBytes(snapshot.memory.usedBytes)) · Swap \(formatBytes(snapshot.memory.swapUsedBytes))"
            : "\(formatBytes(snapshot.memory.usedBytes)) / \(formatBytes(snapshot.memory.totalBytes))"
        let popMemCard: [String: Any] = [
            "id": "pm-mem",
            "label": "内存",
            "symbol": "memorychip",
            "badge": "压力\(snapshot.memory.pressureLabel)",
            "badgeTone": memTone,
            "value": "\(memInt)%",
            "detail": memDetail,
            "progress": snapshot.memory.usedFraction,
            "tone": memTone,
        ]

        var metricItems: [[String: Any]] = [popNetCard, popCPUCard, popGPUCard, popMemCard]

        if let rootDisk = snapshot.disks.first {
            let ioText = (snapshot.diskIO.readBytesPerSec + snapshot.diskIO.writeBytesPerSec) >= 102_400
                ? "读 \(formatRate(snapshot.diskIO.readBytesPerSec, compact: true)) · 写 \(formatRate(snapshot.diskIO.writeBytesPerSec, compact: true))"
                : "已用 \(Int((rootDisk.usedFraction * 100).rounded()))%"
            metricItems.append([
                "id": "pm-disk",
                "label": "可用空间",
                "symbol": "internaldrive",
                "badge": formatDiskBytes(rootDisk.totalBytes),
                "badgeTone": "neutral",
                "value": formatDiskBytes(rootDisk.availableBytes),
                "detail": ioText,
                "progress": rootDisk.usedFraction,
                "tone": diskTone(rootDisk),
            ])
        }

        metricItems.append(compactPowerOrFanMetricCard(snapshot: snapshot))

        blocks.append([
            "type": "metrics",
            "id": "pop-metrics",
            "style": "bento",
            "items": metricItems,
        ])

        // Block 2: Compact Single-Line Bluetooth Battery Strip (shows all battery accessories including CJK remotes cleanly)
        let btWithBattery = snapshot.bluetoothDevices.filter { $0.batteryPercent != nil }
        let btDisplay = btWithBattery.isEmpty ? Array(snapshot.bluetoothDevices.prefix(3)) : Array(btWithBattery.prefix(4))
        if !btDisplay.isEmpty {
            let btRows: [[String: Any]] = btDisplay.map { dev in
                [
                    "id": "pbt-\(dev.name)",
                    "symbol": bluetoothSymbol(typeLabel: dev.typeLabel, name: dev.name),
                    "title": dev.name,
                    "badge": dev.batteryDetail ?? dev.typeLabel,
                    "badgeTone": dev.batteryPercent.map(batteryTone) ?? "neutral",
                    "value": dev.batteryPercent.map { "\($0)%" } ?? "已连接",
                ]
            }
            blocks.append([
                "type": "list",
                "id": "pop-bt",
                "layout": "compact",
                "rows": btRows,
            ])
        }

        // Block 3: Top 5 App-Grouped Processes (compact single-line rows so everything fits without scrolling)
        let runawayPIDs = Set(snapshot.processAlerts.map(\.pid))
        let procRows: [[String: Any]] = snapshot.topProcesses.prefix(5).map { proc in
            let cpuStr = String(format: "%.1f%%", proc.cpuPercent)
            let memStr = formatBytes(proc.rssBytes)
            let isRunaway = runawayPIDs.contains(proc.pid)
            let primaryValue = options.processSort == "memory" ? memStr : cpuStr
            let secondaryValue = options.processSort == "memory" ? cpuStr : memStr
            return [
                "id": "pproc-\(proc.name)-\(proc.pid)",
                "title": proc.name,
                "badge": isRunaway ? "持续高载" : secondaryValue,
                "badgeTone": isRunaway ? "critical" : (proc.cpuPercent >= 80 ? "warning" : "neutral"),
                "secondaryValue": secondaryValue,
                "value": primaryValue,
            ]
        }
        let procTitleBase = options.processSort == "memory" ? "高内存应用" : "高占用应用"
        let procTitle = snapshot.zombieCount > 0 ? "\(procTitleBase) · \(snapshot.zombieCount) 僵尸" : procTitleBase
        blocks.append([
            "type": "list",
            "id": "pop-procs",
            "title": procTitle,
            "layout": "compact",
            "rows": procRows,
        ])

        blocks.append([
            "type": "actions",
            "id": "pop-actions",
            "items": [
                [
                    "id": "toggle-sort",
                    "title": options.processSort == "memory" ? "按 CPU 排序" : "按内存排序",
                    "systemImage": "arrow.up.arrow.down",
                    "style": "quiet",
                ],
            ],
        ])

        return [
            "title": pluginName,
            "badge": cpuTempStr.map { "CPU \(cpuInt)% · \($0)" } ?? "CPU \(cpuInt)%",
            "badgeTone": loadTone(percent: snapshot.cpu.usagePercent),
            "blocks": blocks,
        ]
    }

    private static func compactPowerOrFanMetricCard(snapshot: MacSystemSnapshot) -> [String: Any] {
        let p = snapshot.power
        if p.hasBattery, let pct = p.batteryPercent {
            var details: [String] = []
            if let watts = p.systemPowerWatts { details.append("整机 \(formatWatts(watts))") }
            if let health = p.healthPercent { details.append("健康 \(health)%") }
            if details.isEmpty { details.append(p.batteryStateLabel) }
            return [
                "id": "pm-power",
                "label": "本机电池",
                "symbol": p.isCharging ? "battery.100percent.bolt" : "battery.100",
                "badge": p.batteryStateLabel,
                "badgeTone": p.isCharging ? "accent" : batteryTone(percent: pct),
                "value": "\(pct)%",
                "detail": details.joined(separator: " · "),
                "progress": Double(pct) / 100.0,
                "tone": p.isCharging ? "accent" : batteryTone(percent: pct),
            ]
        }
        if let fan = snapshot.sensors.fans.first {
            var detailParts: [String] = []
            if let watts = p.systemPowerWatts { detailParts.append("整机 \(formatWatts(watts))") }
            detailParts.append("转速 \(fan.speedPercent)%")
            var card: [String: Any] = [
                "id": "pm-fan-power",
                "label": "风扇与功耗",
                "symbol": "fan",
                "badge": "转速 \(fan.speedPercent)%",
                "badgeTone": fan.speedPercent >= 75 ? "warning" : "neutral",
                "value": "\(formatRPM(fan.actualRPM)) RPM",
                "detail": detailParts.joined(separator: " · "),
                "progress": fan.speedFraction,
                "tone": fan.speedPercent >= 75 ? "warning" : "accent",
            ]
            if snapshot.history.powerWatts.count >= 2 {
                card["sparkline"] = snapshot.history.powerWatts
            }
            return card
        }
        if let watts = p.systemPowerWatts {
            var card: [String: Any] = [
                "id": "pm-power",
                "label": "整机功耗",
                "symbol": "bolt.fill",
                "badge": "温控\(snapshot.cpu.thermalState.label)",
                "badgeTone": snapshot.cpu.thermalState.tone,
                "value": formatWatts(watts),
                "detail": "温控\(snapshot.cpu.thermalState.label) · \(snapshot.network.proxy.enabled ? (snapshot.network.proxy.isTunnel ? "VPN" : snapshot.network.proxy.kind) : "直连")",
                "tone": snapshot.cpu.thermalState == .nominal ? "accent" : snapshot.cpu.thermalState.tone,
            ]
            if snapshot.history.powerWatts.count >= 2 {
                card["sparkline"] = snapshot.history.powerWatts
            }
            return card
        }
        return [
            "id": "pm-net-proxy",
            "label": "网络代理",
            "symbol": "globe",
            "value": snapshot.network.proxy.enabled ? (snapshot.network.proxy.isTunnel ? "VPN" : snapshot.network.proxy.kind) : "直连",
            "detail": snapshot.network.ipAddress ?? snapshot.network.interfaceDisplayName,
            "tone": snapshot.network.proxy.enabled ? "accent" : "neutral",
        ]
    }

    // MARK: 3. Full Sidebar Page Document (`page.render` — Multi-Column Bento Small-Card Dashboard)

    public static func pageDocument(
        snapshot: MacSystemSnapshot,
        options: MonitorOptions,
        supportsBarsBlock: Bool = false
    ) -> [String: Any] {
        let cpuInt = Int(snapshot.cpu.usagePercent.rounded())
        let gpuInt = snapshot.gpu.deviceUtilization.map { Int($0.rounded()) }
        let memInt = Int((snapshot.memory.usedFraction * 100).rounded())

        let cpuTempStr = snapshot.sensors.cpuTempCelsius.map(formatTemp)
        let coreDetail = [snapshot.cpu.topologySummary, cpuTempStr ?? String(format: "Load %.2f", snapshot.cpu.load1)]
            .joined(separator: " · ")
        let gpuDetailParts: [String] = [
            snapshot.sensors.gpuTempCelsius.map(formatTemp),
            snapshot.gpu.rendererUtilization.map { "渲染 \(Int($0.rounded()))%" },
            snapshot.gpu.inUseMemoryBytes.map { "显存 \(formatBytes($0))" },
        ].compactMap { $0 }

        var blocks: [[String: Any]] = []

        // Objective Alert Callouts (only when real warning/critical thresholds are breached)
        for failing in snapshot.disks where failing.smartStatus == .failing {
            blocks.append([
                "type": "callout",
                "id": "alert-smart-\(failing.mountPath)",
                "title": "磁盘 SMART 异常",
                "message": "\(failing.name)（\(failing.mountPath)）检测到 SMART 故障，请立即备份重要文件。",
                "tone": "critical",
            ])
        }
        if let rootDisk = snapshot.disks.first, rootDisk.isCriticalLowSpace {
            blocks.append([
                "type": "callout",
                "id": "alert-disk",
                "title": "系统盘剩余空间不足",
                "message": "\(rootDisk.name) 仅剩 \(formatDiskBytes(rootDisk.availableBytes))（已用 \(Int((rootDisk.usedFraction * 100).rounded()))%）。",
                "tone": "critical",
            ])
        }
        if options.runawayProcessAlert, let runaway = snapshot.processAlerts.first {
            blocks.append([
                "type": "callout",
                "id": "alert-runaway-\(runaway.pid)",
                "title": "检测到持续高 CPU 进程",
                "message": String(
                    format: "%@ (PID %d) 已连续 %d 秒保持 %.0f%% CPU 占用。",
                    runaway.name,
                    runaway.pid,
                    runaway.sustainedSeconds,
                    runaway.cpuPercent
                ),
                "tone": "warning",
            ])
        }
        if snapshot.cpu.thermalState == .serious || snapshot.cpu.thermalState == .critical {
            blocks.append([
                "type": "callout",
                "id": "alert-thermal",
                "title": "系统热压力：\(snapshot.cpu.thermalState.label)",
                "message": snapshot.cpu.thermalState == .critical
                    ? "当前处于过热限频状态，建议排查高占用进程或改善散热。"
                    : "系统发热偏高，持续高负载可能触发降频。",
                "tone": snapshot.cpu.thermalState == .critical ? "critical" : "warning",
            ])
        }
        if let lowBT = snapshot.bluetoothDevices.first(where: { ($0.batteryPercent ?? 100) <= 15 }),
           let pct = lowBT.batteryPercent {
            blocks.append([
                "type": "callout",
                "id": "alert-bt",
                "title": "蓝牙设备电量过低",
                "message": "\(lowBT.name)（\(lowBT.typeLabel)）当前电量仅剩 \(pct)%，请及时充电。",
                "tone": "warning",
            ])
        }

        // Block 1: 3x2 Primary Real-Time Bento Grid (6 Small Cards)
        let netDetail = "↑ \(formatRate(snapshot.network.txBytesPerSec)) · \(snapshot.network.interfaceDisplayName)"
        var netCard: [String: Any] = [
            "id": "m-net",
            "label": "实时网速",
            "symbol": "network",
            "badge": snapshot.network.interfaceDisplayName,
            "badgeTone": "neutral",
            "value": "↓ \(formatRate(snapshot.network.rxBytesPerSec))",
            "detail": netDetail,
            "tone": "accent",
        ]
        if snapshot.history.netRx.count >= 2 {
            netCard["sparkline"] = snapshot.history.netRx
            if snapshot.history.netTx.count >= 2 {
                netCard["sparklineSecondary"] = snapshot.history.netTx
            }
        }

        var cpuCard: [String: Any] = [
            "id": "m-cpu",
            "label": "CPU 占用",
            "symbol": "cpu",
            "value": "\(cpuInt)%",
            "detail": coreDetail,
            "progress": min(1, max(0, snapshot.cpu.usagePercent / 100.0)),
            "tone": loadTone(percent: snapshot.cpu.usagePercent),
        ]
        if let cpuTemp = snapshot.sensors.cpuTempCelsius {
            cpuCard["badge"] = formatTemp(cpuTemp)
            cpuCard["badgeTone"] = tempTone(cpuTemp)
        }
        if !snapshot.cpu.perCoreUsage.isEmpty {
            cpuCard["miniBars"] = snapshot.cpu.perCoreUsage.prefix(24).map { min(1.0, max(0.0, $0 / 100.0)) }
        }
        if snapshot.history.cpu.count >= 2 {
            cpuCard["sparkline"] = snapshot.history.cpu
        }

        var gpuCard: [String: Any] = [
            "id": "m-gpu",
            "label": "GPU 占用",
            "symbol": "cpu.fill",
            "value": gpuInt.map { "\($0)%" } ?? "空闲",
            "detail": gpuDetailParts.isEmpty ? snapshot.gpu.modelName : gpuDetailParts.joined(separator: " · "),
            "progress": (snapshot.gpu.deviceUtilization ?? 0) / 100.0,
            "tone": loadTone(percent: snapshot.gpu.deviceUtilization ?? 0),
        ]
        if let gpuTemp = snapshot.sensors.gpuTempCelsius {
            gpuCard["badge"] = formatTemp(gpuTemp)
            gpuCard["badgeTone"] = tempTone(gpuTemp)
        }
        if snapshot.history.gpu.count >= 2 {
            gpuCard["sparkline"] = snapshot.history.gpu
        }

        let memTone = snapshot.memory.pressureLevel >= 4 ? "critical" : (snapshot.memory.pressureLevel >= 2 ? "warning" : "success")
        let memCard: [String: Any] = [
            "id": "m-mem",
            "label": "物理内存",
            "symbol": "memorychip",
            "badge": "压力\(snapshot.memory.pressureLabel)",
            "badgeTone": memTone,
            "value": "\(formatBytes(snapshot.memory.usedBytes)) / \(formatBytes(snapshot.memory.totalBytes))",
            "detail": "占用 \(memInt)% · 压力\(snapshot.memory.pressureLabel)",
            "progress": snapshot.memory.usedFraction,
            "tone": memTone,
        ]

        var primaryCards: [[String: Any]] = [netCard, cpuCard, gpuCard, memCard]

        if let rootDisk = snapshot.disks.first {
            var diskDetailParts: [String] = []
            if rootDisk.purgeableBytes > 0 {
                diskDetailParts.append("可清除 \(formatDiskBytes(rootDisk.purgeableBytes))")
            }
            if let smartLabel = rootDisk.smartStatus.label {
                diskDetailParts.append(smartLabel)
            }
            if diskDetailParts.isEmpty {
                diskDetailParts.append("共 \(formatDiskBytes(rootDisk.totalBytes))")
            }
            primaryCards.append([
                "id": "m-disk",
                "label": "可用空间",
                "symbol": "internaldrive",
                "badge": formatDiskBytes(rootDisk.totalBytes),
                "badgeTone": "neutral",
                "value": formatDiskBytes(rootDisk.availableBytes),
                "detail": diskDetailParts.joined(separator: " · "),
                "progress": rootDisk.usedFraction,
                "tone": diskTone(rootDisk),
            ])
        }

        primaryCards.append(primarySixthCard(snapshot: snapshot))

        blocks.append([
            "type": "metrics",
            "id": "page-metrics",
            "style": "bento",
            "items": primaryCards,
        ])

        // Block 2: Per-Core CPU Utilization Matrix (AI Bro v1.2.2+ `type: "bars"`)
        if supportsBarsBlock, !snapshot.cpu.perCoreUsage.isEmpty {
            let coreItems: [[String: Any]] = snapshot.cpu.perCoreUsage.prefix(32).enumerated().map { idx, pct in
                let rounded = Int(pct.rounded())
                return [
                    "id": "core-\(idx)",
                    "label": "C\(idx + 1)",
                    "fraction": min(1.0, max(0.0, pct / 100.0)),
                    "valueText": "\(rounded)%",
                    "tone": loadTone(percent: pct),
                ]
            }
            blocks.append([
                "type": "bars",
                "id": "page-cpu-cores",
                "title": "CPU 各核心负载",
                "subtitle": "\(snapshot.cpu.topologySummary) · 平均 \(cpuInt)%",
                "items": coreItems,
            ])
        }

        // Block 3: 3x2 System Details Bento Grid (Memory breakdown, Swap, Disk I/O sparkline, Proxy/VPN, Power/Thermal)
        let totalMemDouble = max(1.0, Double(snapshot.memory.totalBytes))
        let appWiredBytes = snapshot.memory.appBytes + snapshot.memory.wiredBytes
        let memAppWiredCard: [String: Any] = [
            "id": "d-mem-app",
            "label": "应用与联动内存",
            "symbol": "square.stack.3d.up",
            "value": formatBytes(appWiredBytes),
            "detail": "应用 \(formatBytes(snapshot.memory.appBytes)) · 联动 \(formatBytes(snapshot.memory.wiredBytes))",
            "progress": min(1.0, Double(appWiredBytes) / totalMemDouble),
            "tone": "accent",
        ]

        let memCompressedCard: [String: Any] = [
            "id": "d-mem-comp",
            "label": "压缩与文件缓存",
            "symbol": "archivebox",
            "value": formatBytes(snapshot.memory.compressedBytes),
            "detail": "压缩 \(formatBytes(snapshot.memory.compressedBytes)) · 缓存 \(formatBytes(snapshot.memory.cachedBytes))",
            "progress": min(1.0, Double(snapshot.memory.compressedBytes) / totalMemDouble),
            "tone": Double(snapshot.memory.compressedBytes) / totalMemDouble >= 0.35 ? "warning" : "neutral",
        ]

        let swapTone = snapshot.memory.swapUsedBytes >= 8 * 1_073_741_824 ? "warning" : "accent"
        let swapCard: [String: Any] = [
            "id": "d-swap",
            "label": "虚拟内存 Swap",
            "symbol": "arrow.left.arrow.right",
            "badge": snapshot.memory.swapTotalBytes > 0 ? "\(Int((snapshot.memory.swapUsedFraction * 100).rounded()))%" : nil,
            "badgeTone": swapTone,
            "value": snapshot.memory.swapUsedBytes > 0 ? formatBytes(snapshot.memory.swapUsedBytes) : "0 MB",
            "detail": snapshot.memory.swapTotalBytes > 0
                ? "总量 \(formatBytes(snapshot.memory.swapTotalBytes)) · 占 \(Int((snapshot.memory.swapUsedFraction * 100).rounded()))%"
                : "未占用加密交换空间",
            "progress": snapshot.memory.swapTotalBytes > 0 ? snapshot.memory.swapUsedFraction : 0,
            "tone": snapshot.memory.swapUsedBytes > 0 ? swapTone : "neutral",
        ].compactMapValues { $0 }

        let rootSmartLabel = snapshot.disks.first?.smartStatus.label ?? "内置卷"
        var diskIOCard: [String: Any] = [
            "id": "d-disk-io",
            "label": "磁盘实时读写",
            "symbol": "internaldrive",
            "badge": rootSmartLabel,
            "badgeTone": snapshot.disks.first?.smartStatus == .failing ? "critical" : "neutral",
            "value": "读 \(formatRate(snapshot.diskIO.readBytesPerSec))",
            "detail": "写 \(formatRate(snapshot.diskIO.writeBytesPerSec)) · \(rootSmartLabel)",
            "tone": "accent",
        ]
        if snapshot.history.diskRead.count >= 2 {
            diskIOCard["sparkline"] = snapshot.history.diskRead
            if snapshot.history.diskWrite.count >= 2 {
                diskIOCard["sparklineSecondary"] = snapshot.history.diskWrite
            }
        }

        let proxyValue: String = if !snapshot.network.proxy.enabled {
            "直连"
        } else if snapshot.network.proxy.isTunnel {
            "VPN 隧道"
        } else {
            "代理 \(snapshot.network.proxy.kind)"
        }
        var proxyDetails: [String] = []
        if snapshot.network.proxy.enabled && !snapshot.network.proxy.host.isEmpty {
            proxyDetails.append(snapshot.network.proxy.host)
        }
        proxyDetails.append(snapshot.network.interfaceDisplayName + (snapshot.network.ipAddress.map { " (\($0))" } ?? ""))
        let proxyCard: [String: Any] = [
            "id": "d-net-proxy",
            "label": "网络与代理",
            "symbol": "globe",
            "badge": snapshot.network.interfaceDisplayName,
            "badgeTone": "neutral",
            "value": proxyValue,
            "detail": proxyDetails.joined(separator: " · "),
            "tone": snapshot.network.proxy.enabled ? "accent" : "neutral",
        ]

        let thermalOrPowerCard = secondaryPowerOrThermalCard(snapshot: snapshot)

        blocks.append([
            "type": "metrics",
            "id": "page-details-grid",
            "style": "bento",
            "items": [memAppWiredCard, memCompressedCard, swapCard, diskIOCard, proxyCard, thermalOrPowerCard],
        ])

        // Block 4: Multi-Volume Disk Small-Card Grid (only when multiple disks/external drives are mounted)
        if snapshot.disks.count > 1 {
            let diskCards: [[String: Any]] = snapshot.disks.prefix(6).map { disk in
                let usedPct = Int((disk.usedFraction * 100).rounded())
                var subParts = ["已用 \(usedPct)% / \(formatDiskBytes(disk.totalBytes))"]
                if disk.purgeableBytes > 0 { subParts.append("可清除 \(formatDiskBytes(disk.purgeableBytes))") }
                if let smartLabel = disk.smartStatus.label { subParts.append(smartLabel) }
                return [
                    "id": "disk-\(disk.mountPath)",
                    "label": disk.name,
                    "symbol": disk.isExternal ? "externaldrive" : "internaldrive",
                    "badge": disk.isExternal ? "外置" : "内置",
                    "badgeTone": "neutral",
                    "value": "余 \(formatDiskBytes(disk.availableBytes))",
                    "detail": subParts.joined(separator: " · "),
                    "progress": disk.usedFraction,
                    "tone": diskTone(disk),
                ]
            }
            blocks.append([
                "type": "metrics",
                "id": "page-disks-grid",
                "title": "磁盘卷",
                "style": "bento",
                "items": diskCards,
            ])
        }

        // Block 5: Connected Bluetooth Devices as Multi-Column Small Cards
        if !snapshot.bluetoothDevices.isEmpty {
            let btCards: [[String: Any]] = snapshot.bluetoothDevices.prefix(6).map { dev in
                var detailParts: [String] = [dev.typeLabel]
                if let detail = dev.batteryDetail { detailParts.append(detail) }
                if let rssi = dev.rssi { detailParts.append("\(rssi) dBm") }
                var card: [String: Any] = [
                    "id": "bt-\(dev.name)",
                    "label": dev.name,
                    "symbol": bluetoothSymbol(typeLabel: dev.typeLabel, name: dev.name),
                    "badge": dev.typeLabel,
                    "badgeTone": "neutral",
                    "value": dev.batteryPercent.map { "\($0)%" } ?? "已连接",
                    "detail": detailParts.joined(separator: " · "),
                    "tone": dev.batteryPercent.map(batteryTone) ?? "neutral",
                ]
                if let pct = dev.batteryPercent {
                    card["progress"] = Double(pct) / 100.0
                }
                return card
            }
            blocks.append([
                "type": "metrics",
                "id": "page-bluetooth-grid",
                "title": "已连接蓝牙外设",
                "style": "bento",
                "items": btCards,
            ])
        }

        // Block 6: Compact App-Grouped High-Usage Processes List (Top 6, zero full-width progress bars)
        let runawayByPID = Dictionary(uniqueKeysWithValues: snapshot.processAlerts.map { ($0.pid, $0) })
        var procRows: [[String: Any]] = snapshot.topProcesses.prefix(6).map { proc in
            let runaway = runawayByPID[proc.pid]
            let tone = runaway != nil ? "critical" : (proc.cpuPercent >= 100 ? "critical" : (proc.cpuPercent >= 50 ? "warning" : "accent"))
            let cpuStr = String(format: "%.1f%%", proc.cpuPercent)
            let memStr = formatBytes(proc.rssBytes)
            let secondaryValue = options.processSort == "memory" ? cpuStr : memStr
            let primaryValue = options.processSort == "memory" ? memStr : cpuStr
            let countTag = proc.processCount > 1 ? " · \(proc.processCount) 个进程" : " · PID \(proc.pid)"
            let badgeText: String = if let alert = runaway {
                "持续高载 \(alert.sustainedSeconds)s"
            } else if options.processSort == "memory" {
                String(format: "%.0f%% CPU", proc.cpuPercent)
            } else {
                memStr
            }
            return [
                "id": "proc-\(proc.name)-\(proc.pid)",
                "title": proc.name,
                "subtitle": String(format: "CPU %.1f%% · 内存 %@ (%.1f%%)%@", proc.cpuPercent, memStr, proc.memoryPercent, countTag),
                "secondaryValue": secondaryValue,
                "value": primaryValue,
                "badge": badgeText,
                "badgeTone": tone,
            ]
        }

        if snapshot.zombieCount > 0 {
            let parentsText = snapshot.zombieParents
                .map { "\($0.name) (PID \($0.pid)) ×\($0.count)" }
                .joined(separator: " · ")
            procRows.append([
                "id": "proc-zombies",
                "title": "僵尸进程（Zombie）",
                "subtitle": parentsText.isEmpty ? "存在未回收子进程" : "父进程：\(parentsText)",
                "value": "\(snapshot.zombieCount) 个",
                "badge": "Z 状态",
                "badgeTone": snapshot.zombieCount >= 5 ? "warning" : "neutral",
            ])
        }

        let procTitleBase = options.processSort == "memory" ? "高占用应用（按内存排序）" : "高占用应用（按 CPU 排序）"
        let procTitle = snapshot.zombieCount > 0 ? "\(procTitleBase) · \(snapshot.zombieCount) 个僵尸进程" : procTitleBase
        blocks.append([
            "type": "list",
            "id": "page-processes",
            "title": procTitle,
            "layout": "compact",
            "rows": procRows,
        ])

        // Rich Hardware Subtitle
        var subtitleParts = [
            snapshot.hardware.modelName,
            snapshot.hardware.chipName,
            snapshot.hardware.osVersion,
        ]
        if let hz = snapshot.hardware.refreshRateHz {
            subtitleParts.append("\(hz)Hz")
        }
        if snapshot.hardware.uptimeSeconds > 0 {
            subtitleParts.append("已运行 \(TelemetryAlgorithms.formatUptime(snapshot.hardware.uptimeSeconds))")
        }
        subtitleParts.append("每 \(Int(options.refreshSeconds)) 秒")

        let iso = ISO8601DateFormatter()
        return [
            "title": "本机监控",
            "subtitle": subtitleParts.joined(separator: " · "),
            "headerActions": [
                [
                    "id": "toggle-sort",
                    "title": options.processSort == "memory" ? "切换按 CPU 排序" : "切换按内存排序",
                    "systemImage": "arrow.up.arrow.down",
                    "style": "secondary",
                ],
            ],
            "blocks": blocks,
            "refreshedAt": iso.string(from: snapshot.timestamp),
        ]
    }

    private static func primarySixthCard(snapshot: MacSystemSnapshot) -> [String: Any] {
        if let fan = snapshot.sensors.fans.first, !snapshot.power.hasBattery {
            let detail = fan.maxRPM > 0
                ? "转速 \(fan.speedPercent)% · 上限 \(formatRPM(fan.maxRPM)) RPM"
                : "由系统自动调节"
            return [
                "id": "m-fan",
                "label": "风扇转速",
                "symbol": "fan",
                "badge": "转速 \(fan.speedPercent)%",
                "badgeTone": fan.speedPercent >= 75 ? "warning" : "neutral",
                "value": "\(formatRPM(fan.actualRPM)) RPM",
                "detail": detail,
                "progress": fan.speedFraction,
                "tone": fan.speedPercent >= 75 ? "warning" : "accent",
            ]
        }
        return powerOrBluetoothSummaryCard(snapshot: snapshot)
    }

    private static func secondaryPowerOrThermalCard(snapshot: MacSystemSnapshot) -> [String: Any] {
        let p = snapshot.power
        if p.hasBattery {
            var details: [String] = []
            if let cycles = p.cycleCount { details.append("循环 \(cycles) 次") }
            if let temp = p.batteryTempCelsius { details.append(String(format: "%.1f℃", temp)) }
            if let fan = snapshot.sensors.fans.first { details.append("风扇 \(formatRPM(fan.actualRPM)) RPM") }
            if let adapter = p.adapterWatts { details.append(String(format: "适配器 %.0fW", adapter)) }
            var card: [String: Any] = [
                "id": "d-battery-health",
                "label": "电池健康与散热",
                "symbol": "battery.100",
                "badge": "温控\(snapshot.cpu.thermalState.label)",
                "badgeTone": snapshot.cpu.thermalState.tone,
                "value": p.healthPercent.map { "健康 \($0)%" } ?? (p.condition ?? "温控\(snapshot.cpu.thermalState.label)"),
                "detail": details.isEmpty ? "温控\(snapshot.cpu.thermalState.label)" : details.joined(separator: " · "),
                "tone": p.condition == "建议维修" ? "critical" : snapshot.cpu.thermalState.tone,
            ]
            if let health = p.healthPercent {
                card["progress"] = Double(health) / 100.0
            }
            return card
        }
        if let watts = p.systemPowerWatts {
            var card: [String: Any] = [
                "id": "d-power-thermal",
                "label": "整机功耗与温控",
                "symbol": "bolt.fill",
                "badge": "温控\(snapshot.cpu.thermalState.label)",
                "badgeTone": snapshot.cpu.thermalState.tone,
                "value": formatWatts(watts),
                "detail": String(format: "Load %.2f / %.2f / %.2f · 温控%@", snapshot.cpu.load1, snapshot.cpu.load5, snapshot.cpu.load15, snapshot.cpu.thermalState.label),
                "tone": snapshot.cpu.thermalState == .nominal ? "accent" : snapshot.cpu.thermalState.tone,
            ]
            if snapshot.history.powerWatts.count >= 2 {
                card["sparkline"] = snapshot.history.powerWatts
            }
            return card
        }
        return [
            "id": "d-thermal-load",
            "label": "温控与系统负载",
            "symbol": "thermometer.medium",
            "badge": "温控\(snapshot.cpu.thermalState.label)",
            "badgeTone": snapshot.cpu.thermalState.tone,
            "value": "温控\(snapshot.cpu.thermalState.label)",
            "detail": String(
                format: "Load %.2f / %.2f / %.2f · %@",
                snapshot.cpu.load1,
                snapshot.cpu.load5,
                snapshot.cpu.load15,
                TelemetryAlgorithms.formatUptime(snapshot.hardware.uptimeSeconds)
            ),
            "tone": snapshot.cpu.thermalState.tone,
        ]
    }

    private static func powerOrBluetoothSummaryCard(snapshot: MacSystemSnapshot) -> [String: Any] {
        let p = snapshot.power
        if p.hasBattery, let pct = p.batteryPercent {
            var details: [String] = [p.batteryStateLabel]
            if let watts = p.systemPowerWatts { details.append("整机 \(formatWatts(watts))") }
            if let rem = p.timeRemainingMinutes {
                details.append(p.isCharging ? "\(TelemetryAlgorithms.formatDurationMinutes(rem))充满" : "余\(TelemetryAlgorithms.formatDurationMinutes(rem))")
            }
            return [
                "id": "m-power",
                "label": "本机电池",
                "symbol": p.isCharging ? "battery.100percent.bolt" : "battery.100",
                "badge": p.batteryStateLabel,
                "badgeTone": p.isCharging ? "accent" : batteryTone(percent: pct),
                "value": "\(pct)%",
                "detail": details.joined(separator: " · "),
                "progress": Double(pct) / 100.0,
                "tone": p.isCharging ? "accent" : batteryTone(percent: pct),
            ]
        }
        if let watts = p.systemPowerWatts {
            var card: [String: Any] = [
                "id": "m-power",
                "label": "整机功耗",
                "symbol": "bolt.fill",
                "badge": "温控\(snapshot.cpu.thermalState.label)",
                "badgeTone": snapshot.cpu.thermalState.tone,
                "value": formatWatts(watts),
                "detail": "整机实时功耗 · 温控\(snapshot.cpu.thermalState.label)",
                "tone": snapshot.cpu.thermalState == .nominal ? "accent" : snapshot.cpu.thermalState.tone,
            ]
            if snapshot.history.powerWatts.count >= 2 {
                card["sparkline"] = snapshot.history.powerWatts
            }
            return card
        }
        let btBatteryList = snapshot.bluetoothDevices.filter { $0.batteryPercent != nil }
        if let lowest = btBatteryList.first, let pct = lowest.batteryPercent {
            return [
                "id": "m-bt",
                "label": "蓝牙外设电量",
                "symbol": bluetoothSymbol(typeLabel: lowest.typeLabel, name: lowest.name),
                "value": "\(pct)%",
                "detail": "\(lowest.name) · 共 \(snapshot.bluetoothDevices.count) 台已连接",
                "progress": Double(pct) / 100.0,
                "tone": batteryTone(percent: pct),
            ]
        }
        return [
            "id": "m-bt",
            "label": "蓝牙设备",
            "symbol": "dot.radiowaves.left.and.right",
            "value": "\(snapshot.bluetoothDevices.count) 台已连",
            "detail": snapshot.bluetoothDevices.first?.name ?? "无已连接蓝牙外设",
            "tone": "neutral",
        ]
    }
}
