import Foundation

// MARK: - Formatting & Native Declarative Document Builder

struct MonitorOptions: Sendable {
    var menuBarMetric: String = "network" // network | cpu | cpu_gpu | disk | bluetooth
    var refreshSeconds: Double = 3.0
    var processSort: String = "cpu" // cpu | memory
    var lowBatteryAlert: Bool = true
    var lowDiskAlert: Bool = true

    mutating func apply(raw: [String: Any]) {
        if let v = raw["menuBarMetric"] as? String, !v.isEmpty { menuBarMetric = v }
        if let v = raw["refreshSeconds"] as? String, let sec = Double(v) {
            refreshSeconds = min(30, max(1.5, sec))
        } else if let v = raw["refreshSeconds"] as? NSNumber {
            refreshSeconds = min(30, max(1.5, v.doubleValue))
        }
        if let v = raw["processSort"] as? String, v == "cpu" || v == "memory" {
            processSort = v
        }
        if let v = raw["lowBatteryAlert"] as? Bool { lowBatteryAlert = v }
        if let v = raw["lowDiskAlert"] as? Bool { lowDiskAlert = v }
    }
}

enum MacMonitorPresenter {
    static let pluginID = "com.aibro.plugin.mac-monitor"
    static let pluginName = "Mac 状态监控"

    static func formatRate(_ bytesPerSec: Double, compact: Bool = false) -> String {
        let clamped = max(0, bytesPerSec)
        if clamped >= 1_048_576 {
            let mb = clamped / 1_048_576.0
            let fmt = mb >= 100 ? "%.0f" : "%.1f"
            return String(format: fmt, mb) + (compact ? "M" : " MB/s")
        }
        if clamped >= 1_024 {
            let kb = clamped / 1_024.0
            return String(format: "%.0f", kb) + (compact ? "K" : " KB/s")
        }
        return compact ? "0K" : "0 KB/s"
    }

    static func formatBytes(_ bytes: UInt64) -> String {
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

    static func loadTone(percent: Double) -> String {
        if percent >= 85 { return "critical" }
        if percent >= 65 { return "warning" }
        return "success"
    }

    static func batteryTone(percent: Int) -> String {
        if percent <= 15 { return "critical" }
        if percent <= 30 { return "warning" }
        return "success"
    }

    // MARK: 1. Menu Bar Payload

    static func menuBarPayload(snapshot: MacSystemSnapshot, options: MonitorOptions) -> [String: Any] {
        let rxShort = formatRate(snapshot.network.rxBytesPerSec, compact: true)
        let txShort = formatRate(snapshot.network.txBytesPerSec, compact: true)
        let cpuInt = Int(snapshot.cpu.usagePercent.rounded())
        let gpuInt = snapshot.gpu.deviceUtilization.map { Int($0.rounded()) }
        let memInt = Int((snapshot.memory.usedFraction * 100).rounded())
        let rootDisk = snapshot.disks.first
        let lowestBT = snapshot.bluetoothDevices.first(where: { $0.batteryPercent != nil })

        var symbol = "cpu"
        var compactText = ""
        var standardText = ""
        var detailedText = ""
        var gaugeFraction: Double?
        var secondaryFraction: Double?
        var tone = "healthy"
        var needsAttention = false

        switch options.menuBarMetric {
        case "cpu":
            symbol = "cpu"
            compactText = "\(cpuInt)%"
            standardText = "CPU \(cpuInt)%"
            detailedText = "CPU \(cpuInt)% · 内存 \(memInt)%"
            gaugeFraction = min(1, max(0, snapshot.cpu.usagePercent / 100.0))
            secondaryFraction = snapshot.memory.usedFraction
            tone = cpuInt >= 85 ? "critical" : (cpuInt >= 65 ? "warning" : "healthy")
            needsAttention = cpuInt >= 85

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
            needsAttention = peak >= 85

        case "disk":
            symbol = "internaldrive"
            if let disk = rootDisk {
                let avail = formatBytes(disk.availableBytes)
                let usedPct = Int((disk.usedFraction * 100).rounded())
                compactText = avail.replacingOccurrences(of: " ", with: "")
                standardText = "余 \(avail)"
                detailedText = "\(disk.name) 余 \(avail) · 已用 \(usedPct)%"
                gaugeFraction = disk.freeFraction
                tone = disk.freeFraction < 0.10 ? "critical" : (disk.freeFraction < 0.20 ? "warning" : "healthy")
                needsAttention = disk.freeFraction < 0.10
            } else {
                compactText = "—"
                standardText = "存储 —"
                detailedText = "存储信息暂不可用"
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
                needsAttention = pct <= 20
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
            needsAttention = false
        }

        var tooltipLines = [
            "Mac 状态监控",
            "网速：↓ \(formatRate(snapshot.network.rxBytesPerSec)) · ↑ \(formatRate(snapshot.network.txBytesPerSec)) (\(snapshot.network.interfaceName))",
            "CPU：\(cpuInt)% · 内存：\(formatBytes(snapshot.memory.usedBytes))/\(formatBytes(snapshot.memory.totalBytes)) (\(snapshot.memory.pressureLabel))",
            "GPU：\(snapshot.gpu.modelName) \(gpuInt.map { "\($0)%" } ?? "空闲")",
        ]
        if let disk = rootDisk {
            tooltipLines.append("存储：剩余 \(formatBytes(disk.availableBytes)) / \(formatBytes(disk.totalBytes))")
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

    // MARK: 2. Menu Bar Popover Document (Compact 380pt)

    static func popoverDocument(snapshot: MacSystemSnapshot, options: MonitorOptions) -> [String: Any] {
        let cpuInt = Int(snapshot.cpu.usagePercent.rounded())
        let gpuInt = snapshot.gpu.deviceUtilization.map { Int($0.rounded()) }
        let memInt = Int((snapshot.memory.usedFraction * 100).rounded())

        var blocks: [[String: Any]] = []

        // Block 1: Live Network Speed Hero
        let netSub = [snapshot.network.interfaceName, snapshot.network.ipAddress]
            .compactMap { $0 }
            .joined(separator: " · ")
        blocks.append([
            "type": "hero",
            "id": "pop-network",
            "title": "实时网速",
            "value": "↓ \(formatRate(snapshot.network.rxBytesPerSec))  ↑ \(formatRate(snapshot.network.txBytesPerSec))",
            "subtitle": netSub.isEmpty ? nil : netSub,
            "tone": "accent",
            "actions": [
                [
                    "id": "toggle-sort",
                    "title": options.processSort == "memory" ? "进程：内存" : "进程：CPU",
                    "style": "quiet",
                ],
            ],
        ].compactMapValues { $0 })

        // Block 2: 2x2 Hardware Metrics (CPU, GPU, Memory, Disk)
        var metricItems: [[String: Any]] = [
            [
                "id": "pm-cpu",
                "label": "CPU",
                "value": "\(cpuInt)%",
                "detail": String(format: "Load %.2f", snapshot.cpu.load1),
                "progress": min(1, max(0, snapshot.cpu.usagePercent / 100.0)),
                "tone": loadTone(percent: snapshot.cpu.usagePercent),
            ],
            [
                "id": "pm-gpu",
                "label": "GPU",
                "value": gpuInt.map { "\($0)%" } ?? "空闲",
                "detail": snapshot.gpu.inUseMemoryBytes.map { "显存 \(formatBytes($0))" } ?? snapshot.gpu.modelName,
                "progress": (snapshot.gpu.deviceUtilization ?? 0) / 100.0,
                "tone": loadTone(percent: snapshot.gpu.deviceUtilization ?? 0),
            ],
            [
                "id": "pm-mem",
                "label": "内存",
                "value": "\(memInt)%",
                "detail": "\(formatBytes(snapshot.memory.usedBytes)) · \(snapshot.memory.pressureLabel)",
                "progress": snapshot.memory.usedFraction,
                "tone": snapshot.memory.pressureLevel >= 4 ? "critical" : (snapshot.memory.pressureLevel >= 2 ? "warning" : "success"),
            ],
        ]
        if let rootDisk = snapshot.disks.first {
            metricItems.append([
                "id": "pm-disk",
                "label": "系统存储",
                "value": "余 \(formatBytes(rootDisk.availableBytes))",
                "detail": "已用 \(Int((rootDisk.usedFraction * 100).rounded()))%",
                "progress": rootDisk.usedFraction,
                "tone": rootDisk.freeFraction < 0.10 ? "critical" : (rootDisk.freeFraction < 0.20 ? "warning" : "accent"),
            ])
        }
        blocks.append([
            "type": "metrics",
            "id": "pop-metrics",
            "items": metricItems,
        ])

        // Block 3: Connected Bluetooth Devices (with live battery)
        let btWithBattery = snapshot.bluetoothDevices.filter { $0.batteryPercent != nil }
        let btDisplay = btWithBattery.isEmpty ? Array(snapshot.bluetoothDevices.prefix(3)) : Array(btWithBattery.prefix(4))
        if !btDisplay.isEmpty {
            let btRows: [[String: Any]] = btDisplay.map { dev in
                var row: [String: Any] = [
                    "id": "pbt-\(dev.name)",
                    "title": dev.name,
                    "badge": dev.typeLabel,
                    "badgeTone": dev.batteryPercent.map(batteryTone) ?? "neutral",
                    "value": dev.batteryPercent.map { "\($0)%" } ?? "已连接",
                ]
                if let detail = dev.batteryDetail { row["subtitle"] = detail }
                if let pct = dev.batteryPercent { row["progress"] = Double(pct) / 100.0 }
                return row
            }
            blocks.append([
                "type": "list",
                "id": "pop-bt",
                "title": "蓝牙外设电量",
                "rows": btRows,
            ])
        }

        // Block 4: Top 4 High-Usage Processes
        let procRows: [[String: Any]] = snapshot.topProcesses.prefix(4).map { proc in
            let primaryValue = options.processSort == "memory"
                ? formatBytes(proc.rssBytes)
                : String(format: "%.1f%%", proc.cpuPercent)
            let subtitle = options.processSort == "memory"
                ? String(format: "PID %d · CPU %.1f%%", proc.pid, proc.cpuPercent)
                : "PID \(proc.pid) · 内存 \(formatBytes(proc.rssBytes))"
            return [
                "id": "pproc-\(proc.pid)",
                "title": proc.name,
                "subtitle": subtitle,
                "value": primaryValue,
                "badgeTone": proc.cpuPercent >= 80 ? "warning" : "neutral",
            ]
        }
        blocks.append([
            "type": "list",
            "id": "pop-procs",
            "title": options.processSort == "memory" ? "高内存进程" : "高 CPU 进程",
            "rows": procRows,
        ])

        return [
            "title": pluginName,
            "badge": "CPU \(cpuInt)%",
            "badgeTone": loadTone(percent: snapshot.cpu.usagePercent),
            "blocks": blocks,
        ]
    }

    // MARK: 3. Full Sidebar Page Document (`page.render`)

    static func pageDocument(snapshot: MacSystemSnapshot, options: MonitorOptions) -> [String: Any] {
        let cpuInt = Int(snapshot.cpu.usagePercent.rounded())
        let gpuInt = snapshot.gpu.deviceUtilization.map { Int($0.rounded()) }
        let memInt = Int((snapshot.memory.usedFraction * 100).rounded())
        let coreDetail: String = if snapshot.cpu.pCores > 0 && snapshot.cpu.eCores > 0 && (snapshot.cpu.pCores + snapshot.cpu.eCores) == snapshot.cpu.logicalCores {
            "\(snapshot.cpu.logicalCores) 核 (\(snapshot.cpu.pCores)P+\(snapshot.cpu.eCores)E) · Load \(String(format: "%.2f", snapshot.cpu.load1))"
        } else {
            "\(snapshot.cpu.logicalCores) 核 · Load \(String(format: "%.2f", snapshot.cpu.load1))"
        }

        let gpuDetailParts: [String] = [
            snapshot.gpu.modelName,
            snapshot.gpu.rendererUtilization.map { "渲染 \(Int($0.rounded()))%" },
            snapshot.gpu.inUseMemoryBytes.map { "显存 \(formatBytes($0))" },
        ].compactMap { $0 }

        var blocks: [[String: Any]] = []

        // Alert Callouts (if disk < 10% or any BT device <= 15%)
        if let rootDisk = snapshot.disks.first, rootDisk.freeFraction < 0.10 {
            blocks.append([
                "type": "callout",
                "id": "alert-disk",
                "title": "系统盘剩余空间不足",
                "message": "\(rootDisk.name) 仅剩 \(formatBytes(rootDisk.availableBytes))（占比 \(Int((rootDisk.freeFraction * 100).rounded()))%）。",
                "tone": "critical",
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

        // Block 1: 6-Card Real-Time Telemetry Grid (3x2)
        var cards: [[String: Any]] = [
            [
                "id": "m-net",
                "label": "实时网速",
                "value": "↓ \(formatRate(snapshot.network.rxBytesPerSec))",
                "detail": "↑ \(formatRate(snapshot.network.txBytesPerSec)) · \(snapshot.network.interfaceName)" + (snapshot.network.ipAddress.map { " (\($0))" } ?? ""),
                "tone": "accent",
            ],
            [
                "id": "m-cpu",
                "label": "CPU 占用",
                "value": "\(cpuInt)%",
                "detail": coreDetail,
                "progress": min(1, max(0, snapshot.cpu.usagePercent / 100.0)),
                "tone": loadTone(percent: snapshot.cpu.usagePercent),
            ],
            [
                "id": "m-gpu",
                "label": "GPU 占用",
                "value": gpuInt.map { "\($0)%" } ?? "空闲",
                "detail": gpuDetailParts.joined(separator: " · "),
                "progress": (snapshot.gpu.deviceUtilization ?? 0) / 100.0,
                "tone": loadTone(percent: snapshot.gpu.deviceUtilization ?? 0),
            ],
            [
                "id": "m-mem",
                "label": "内存使用",
                "value": "\(formatBytes(snapshot.memory.usedBytes)) / \(formatBytes(snapshot.memory.totalBytes))",
                "detail": "占用 \(memInt)% · 内存压力：\(snapshot.memory.pressureLabel)",
                "progress": snapshot.memory.usedFraction,
                "tone": snapshot.memory.pressureLevel >= 4 ? "critical" : (snapshot.memory.pressureLevel >= 2 ? "warning" : "success"),
            ],
        ]

        if let rootDisk = snapshot.disks.first {
            cards.append([
                "id": "m-disk",
                "label": "系统存储",
                "value": "余 \(formatBytes(rootDisk.availableBytes))",
                "detail": "已用 \(formatBytes(rootDisk.usedBytes)) / \(formatBytes(rootDisk.totalBytes))",
                "progress": rootDisk.usedFraction,
                "tone": rootDisk.freeFraction < 0.10 ? "critical" : (rootDisk.freeFraction < 0.20 ? "warning" : "accent"),
            ])
        }

        let btBatteryList = snapshot.bluetoothDevices.filter { $0.batteryPercent != nil }
        if let lowest = btBatteryList.first, let pct = lowest.batteryPercent {
            cards.append([
                "id": "m-bt",
                "label": "蓝牙外设电量",
                "value": "\(pct)%",
                "detail": "\(lowest.name) · 共 \(snapshot.bluetoothDevices.count) 台已连接",
                "progress": Double(pct) / 100.0,
                "tone": batteryTone(percent: pct),
            ])
        } else {
            cards.append([
                "id": "m-bt",
                "label": "蓝牙设备",
                "value": "\(snapshot.bluetoothDevices.count) 台已连",
                "detail": snapshot.bluetoothDevices.first?.name ?? "无已连接蓝牙外设",
                "tone": "neutral",
            ])
        }

        blocks.append([
            "type": "metrics",
            "id": "page-metrics",
            "items": cards,
        ])

        // Block 2: Disk Volumes List
        let diskRows: [[String: Any]] = snapshot.disks.map { disk in
            let usedPct = Int((disk.usedFraction * 100).rounded())
            return [
                "id": "disk-\(disk.mountPath)",
                "title": disk.name,
                "subtitle": "\(disk.mountPath) · 已用 \(formatBytes(disk.usedBytes)) / \(formatBytes(disk.totalBytes))",
                "value": "余 \(formatBytes(disk.availableBytes))",
                "badge": "\(usedPct)%",
                "badgeTone": disk.freeFraction < 0.10 ? "critical" : (disk.freeFraction < 0.20 ? "warning" : "accent"),
                "progress": disk.usedFraction,
            ]
        }
        blocks.append([
            "type": "list",
            "id": "page-disks",
            "title": "磁盘存储",
            "rows": diskRows,
        ])

        // Block 3: Connected Bluetooth Devices List
        if !snapshot.bluetoothDevices.isEmpty {
            let btRows: [[String: Any]] = snapshot.bluetoothDevices.map { dev in
                var subParts: [String] = []
                if let detail = dev.batteryDetail { subParts.append(detail) }
                if let rssi = dev.rssi { subParts.append("信号 \(rssi) dBm") }
                var row: [String: Any] = [
                    "id": "bt-\(dev.name)",
                    "title": dev.name,
                    "badge": dev.typeLabel,
                    "badgeTone": dev.batteryPercent.map(batteryTone) ?? "neutral",
                    "value": dev.batteryPercent.map { "\($0)%" } ?? "已连接",
                ]
                if !subParts.isEmpty { row["subtitle"] = subParts.joined(separator: " · ") }
                if let pct = dev.batteryPercent { row["progress"] = Double(pct) / 100.0 }
                return row
            }
            blocks.append([
                "type": "list",
                "id": "page-bluetooth",
                "title": "已连接蓝牙设备（\(snapshot.bluetoothDevices.count)）",
                "rows": btRows,
            ])
        }

        // Block 4: Top High-Usage Processes
        let maxCPU = max(100.0, snapshot.topProcesses.map(\.cpuPercent).max() ?? 100.0)
        let maxRSS = max(1.0, Double(snapshot.topProcesses.map(\.rssBytes).max() ?? 1))
        let procRows: [[String: Any]] = snapshot.topProcesses.map { proc in
            let progress = options.processSort == "memory"
                ? min(1.0, Double(proc.rssBytes) / maxRSS)
                : min(1.0, proc.cpuPercent / maxCPU)
            let tone = proc.cpuPercent >= 100 ? "critical" : (proc.cpuPercent >= 50 ? "warning" : "accent")
            return [
                "id": "proc-\(proc.pid)",
                "title": proc.name,
                "subtitle": String(format: "PID %d · CPU %.1f%% · 内存 %@ (%.1f%%)", proc.pid, proc.cpuPercent, formatBytes(proc.rssBytes), proc.memoryPercent),
                "value": options.processSort == "memory" ? formatBytes(proc.rssBytes) : String(format: "%.1f%%", proc.cpuPercent),
                "badge": options.processSort == "memory" ? String(format: "%.0f%% CPU", proc.cpuPercent) : formatBytes(proc.rssBytes),
                "badgeTone": tone,
                "progress": progress,
            ]
        }
        blocks.append([
            "type": "list",
            "id": "page-processes",
            "title": options.processSort == "memory" ? "高占用进程（按内存排序）" : "高占用进程（按 CPU 排序）",
            "rows": procRows,
        ])

        let iso = ISO8601DateFormatter()
        return [
            "title": "本机监控",
            "subtitle": "\(snapshot.gpu.modelName) · 实时采集（每 \(Int(options.refreshSeconds)) 秒）",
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
}
