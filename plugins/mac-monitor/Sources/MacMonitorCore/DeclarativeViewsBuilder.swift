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
    public static let pluginName = "本机监控"
    public static let pluginVersion = "1.7.0"

    // MARK: Formatting & Localization Helpers

    public static func localizedPluginName(_ locale: MonitorLocale) -> String {
        locale.text("本机监控", "Mac Monitor")
    }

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
                return compact ? "1.0M" : "1.0 MB/s"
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
        if mb >= 1 {
            return String(format: "%.0f MB", mb)
        }
        let kb = Double(bytes) / 1_024.0
        if kb >= 1 {
            return String(format: "%.0f KB", kb)
        }
        return "0 MB"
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
        "\(Int(celsius.rounded()))°C"
    }

    public static func tempTone(_ celsius: Double) -> String {
        if celsius >= 88 { return "critical" }
        if celsius >= 72 { return "warning" }
        return "neutral"
    }

    public static func localizedThermal(_ state: ThermalPressureLevel, _ locale: MonitorLocale) -> String {
        switch state {
        case .nominal: locale.text("正常", "Nominal")
        case .fair: locale.text("微热", "Fair")
        case .serious: locale.text("偏热", "Serious")
        case .critical: locale.text("过热", "Critical")
        }
    }

    public static func localizedPressure(_ level: Int, _ locale: MonitorLocale) -> String {
        switch level {
        case 4: locale.text("紧张", "Critical")
        case 2: locale.text("偏高", "High")
        default: locale.text("正常", "Normal")
        }
    }

    public static func localizedBatteryState(_ power: PowerSnapshot, _ locale: MonitorLocale) -> String {
        guard power.hasBattery else { return locale.text("外接电源", "AC Power") }
        if power.isCharging { return locale.text("充电中", "Charging") }
        if power.isPluggedIn {
            return (power.batteryPercent ?? 0) >= 99
                ? locale.text("已充满", "Full")
                : locale.text("外接电源", "AC Power")
        }
        return locale.text("使用电池", "On Battery")
    }

    public static func localizedNetworkPort(_ displayName: String, _ locale: MonitorLocale) -> String {
        guard locale.isEnglish else { return displayName }
        switch displayName {
        case "以太网": return "Ethernet"
        case "雷雳网桥": return "Thunderbolt"
        case "USB 网络": return "USB LAN"
        default: return displayName
        }
    }

    public static func localizedProxyShort(_ proxy: ProxySnapshot, _ locale: MonitorLocale) -> String {
        guard proxy.enabled else { return locale.text("直连", "Direct") }
        if proxy.isTunnel {
            return proxy.host.isEmpty ? "VPN" : "VPN (\(proxy.host))"
        }
        return proxy.host.isEmpty
            ? locale.text("代理 \(proxy.kind)", "Proxy \(proxy.kind)")
            : locale.text("代理 \(proxy.kind) \(proxy.host)", "\(proxy.kind) \(proxy.host)")
    }

    public static func localizedSmart(_ status: DiskSmartStatus, _ locale: MonitorLocale) -> String? {
        switch status {
        case .verified: locale.text("SMART 正常", "SMART OK")
        case .failing: locale.text("SMART 异常", "SMART Failing")
        case .unsupported, .unknown: nil
        }
    }

    public static func localizedBluetoothType(_ typeLabel: String, _ locale: MonitorLocale) -> String {
        guard locale.isEnglish else { return typeLabel }
        switch typeLabel {
        case "鼠标": return "Mouse"
        case "键盘": return "Keyboard"
        case "触控板": return "Trackpad"
        case "遥控器": return "Remote"
        case "耳机": return "Headphones"
        case "耳机/音箱": return "Audio"
        case "音箱": return "Speaker"
        case "手柄": return "Gamepad"
        case "蓝牙设备", "蓝牙外设": return "Bluetooth"
        default: return typeLabel
        }
    }

    public static func localizedBluetoothBatteryDetail(_ detail: String?, _ locale: MonitorLocale) -> String? {
        guard let detail, !detail.isEmpty else { return nil }
        guard locale.isEnglish else { return detail }
        return detail
            .replacingOccurrences(of: "左 ", with: "L ")
            .replacingOccurrences(of: "右 ", with: "R ")
            .replacingOccurrences(of: "盒 ", with: "Case ")
    }

    public static func localizedBatteryCondition(_ condition: String?, _ locale: MonitorLocale) -> String? {
        guard let condition, !condition.isEmpty else { return nil }
        guard locale.isEnglish else { return condition }
        switch condition {
        case "正常": return "Normal"
        case "一般": return "Fair"
        case "建议维修": return "Service"
        default: return condition
        }
    }

    public static func localizedZombieCount(_ count: Int, _ locale: MonitorLocale) -> String {
        locale.text("\(count) 僵尸", count == 1 ? "1 zombie" : "\(count) zombies")
    }

    public static func localizedTopology(_ cpu: CPUSnapshot, _ locale: MonitorLocale) -> String {
        guard locale.isEnglish else { return cpu.topologySummary }
        guard !cpu.tiers.isEmpty else { return "\(cpu.logicalCores) cores" }
        let parts = cpu.tiers.map { "\($0.count)\($0.shortCode)" }.joined(separator: "+")
        return "\(cpu.logicalCores)c (\(parts))"
    }

    public static func localizedUptime(_ seconds: UInt64, _ locale: MonitorLocale) -> String {
        guard locale.isEnglish else { return TelemetryAlgorithms.formatUptime(seconds) }
        let days = seconds / 86_400
        let hours = (seconds % 86_400) / 3_600
        let mins = (seconds % 3_600) / 60
        if days > 0 { return "\(days)d \(hours)h" }
        if hours > 0 { return "\(hours)h \(mins)m" }
        return "\(max(1, mins))m"
    }

    public static func localizedDurationMinutes(_ minutes: Int, _ locale: MonitorLocale) -> String {
        guard locale.isEnglish else { return TelemetryAlgorithms.formatDurationMinutes(minutes) }
        let h = minutes / 60
        let m = minutes % 60
        return h > 0 ? "\(h)h \(m)m" : "\(m)m"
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
        return "neutral"
    }

    // MARK: Optimization Live Telemetry & Aha-Moment Hero Panel (16-Segment LED Sweep + Rolling Counter)

    public static func optimizationCalloutBlock(
        state: OptimizationUIState,
        now: Date,
        compact: Bool,
        locale: MonitorLocale
    ) -> [String: Any]? {
        guard state.shouldShowBanner(now: now, compact: compact) else { return nil }
        let blockID = compact ? "pop-opt-status" : "opt-status"

        switch state.phase {
        case .idle:
            return nil

        case let .running(stepIndex, totalSteps, currentStep, progressFraction, reclaimedBytesSoFar, removedItemsSoFar, _):
            let pct = Int((min(0.99, max(0.05, progressFraction)) * 100).rounded())
            let title = locale.text(
                "正在优化 · \(stepIndex)/\(totalSteps)（\(pct)%）",
                "Optimizing · \(stepIndex)/\(totalSteps) (\(pct)%)"
            )
            let value: String = if reclaimedBytesSoFar >= 1_024 {
                locale.text(
                    "已释放 \(formatBytes(reclaimedBytesSoFar))",
                    "Freed \(formatBytes(reclaimedBytesSoFar))"
                )
            } else {
                "\(pct)%"
            }
            let countPart = removedItemsSoFar > 0
                ? locale.text(" · 已清理 \(removedItemsSoFar) 项", " · \(removedItemsSoFar) items")
                : ""
            return [
                "type": "hero",
                "id": blockID,
                "title": title,
                "value": value,
                "subtitle": "\(currentStep.localizedTitle(locale))\(countPart)",
                "progress": min(0.96, max(0.06, progressFraction)),
                "tone": "accent",
            ]

        case let .finished(summary, dismissed):
            guard !dismissed else { return nil }
            let allOK = summary.succeededSteps == summary.totalSteps
            let title = allOK
                ? locale.text("优化完成 · \(summary.succeededSteps)/\(summary.totalSteps)", "Optimized · \(summary.succeededSteps)/\(summary.totalSteps)")
                : locale.text("优化完成 · 部分跳过", "Optimized · Partial")
            let value: String = if summary.reclaimedBytes >= 1_024 {
                locale.text(
                    "已释放 \(formatBytes(summary.reclaimedBytes))",
                    "Freed \(formatBytes(summary.reclaimedBytes))"
                )
            } else {
                locale.text("系统状态已焕新", "System Refreshed")
            }
            let elapsed = String(format: "%.1fs", summary.durationSeconds)
            var subParts: [String] = []
            if summary.removedItems > 0 {
                subParts.append(locale.text(
                    "清理 \(summary.removedItems) 项缓存与日志",
                    "Cleaned \(summary.removedItems) cache & log items"
                ))
            } else {
                subParts.append(locale.text(
                    "DNS、预览与关联库已刷新",
                    "DNS, QuickLook & LaunchServices refreshed"
                ))
            }
            subParts.append(elapsed)
            if !compact && summary.totalRuns > 1 && summary.lifetimeReclaimedBytes >= 1_048_576 {
                subParts.append(locale.text(
                    "累计释放 \(formatBytes(summary.lifetimeReclaimedBytes))",
                    "Total \(formatBytes(summary.lifetimeReclaimedBytes))"
                ))
            }
            var block: [String: Any] = [
                "type": "hero",
                "id": blockID,
                "title": title,
                "value": value,
                "subtitle": subParts.joined(separator: " · "),
                "progress": 1.0,
                "tone": allOK ? "success" : "warning",
            ]
            if !compact {
                block["actions"] = [
                    [
                        "id": "optimize-dismiss",
                        "title": locale.text("完成", "Done"),
                        "style": "quiet",
                    ],
                ]
            }
            return block
        }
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

    public static func evaluatePrimaryAlert(
        snapshot: MacSystemSnapshot,
        options: MonitorOptions,
        locale: MonitorLocale = .zhHans
    ) -> ActiveAlert? {
        if options.lowDiskAlert, let failing = snapshot.disks.first(where: { $0.smartStatus == .failing }) {
            return ActiveAlert(
                id: "alert-smart",
                title: locale.text("磁盘 SMART 状态异常", "Disk SMART Failure"),
                message: locale.text(
                    "\(failing.name)（\(failing.mountPath)）报告 SMART 故障，请尽快备份重要数据。",
                    "\(failing.name) (\(failing.mountPath)) reports a SMART failure. Back up important data immediately."
                ),
                tone: "critical",
                badgeText: "SMART",
                dedupeKey: "disk-smart-\(failing.mountPath)",
                cooldownSeconds: 3600
            )
        }

        if options.lowDiskAlert, let rootDisk = snapshot.disks.first, rootDisk.isCriticalLowSpace {
            let usedPct = Int((rootDisk.usedFraction * 100).rounded())
            return ActiveAlert(
                id: "alert-disk",
                title: locale.text("系统盘剩余空间严重不足", "Critically Low Disk Space"),
                message: locale.text(
                    "\(rootDisk.name) 仅剩 \(formatDiskBytes(rootDisk.availableBytes))（已用 \(usedPct)%），可能影响系统更新与虚拟内存交换。",
                    "\(rootDisk.name) has only \(formatDiskBytes(rootDisk.availableBytes)) free (\(usedPct)% used)."
                ),
                tone: "critical",
                badgeText: locale.text("空间低", "Disk"),
                dedupeKey: "disk-low-\(rootDisk.mountPath)",
                cooldownSeconds: 3600
            )
        }

        if options.runawayProcessAlert, let runaway = snapshot.processAlerts.first {
            return ActiveAlert(
                id: "alert-runaway-\(runaway.pid)",
                title: locale.text("检测到持续高 CPU 进程", "Sustained High CPU Process"),
                message: locale.text(
                    String(format: "%@ (PID %d) 已持续 %d 秒占用 %.0f%% CPU。", runaway.name, runaway.pid, runaway.sustainedSeconds, runaway.cpuPercent),
                    String(format: "%@ (PID %d) held %.0f%% CPU for %ds.", runaway.name, runaway.pid, runaway.cpuPercent, runaway.sustainedSeconds)
                ),
                tone: "warning",
                badgeText: locale.text("高载", "CPU"),
                dedupeKey: "runaway-\(runaway.pid)-\(runaway.name)",
                cooldownSeconds: 900
            )
        }

        if snapshot.cpu.thermalState == .critical {
            return ActiveAlert(
                id: "alert-thermal",
                title: locale.text("系统处于过热限频状态", "Thermal Throttling Active"),
                message: locale.text(
                    "macOS 热压力达到过热级别，当前可能正在降低性能以控制温度。",
                    "macOS thermal pressure is critical; performance may be throttled."
                ),
                tone: "critical",
                badgeText: locale.text("过热", "Hot"),
                dedupeKey: "thermal-critical",
                cooldownSeconds: 1800
            )
        }

        if options.lowBatteryAlert,
           let lowBT = snapshot.bluetoothDevices.first(where: { ($0.batteryPercent ?? 100) < 20 }),
           let pct = lowBT.batteryPercent {
            let btType = localizedBluetoothType(lowBT.typeLabel, locale)
            return ActiveAlert(
                id: "alert-bt",
                title: locale.text("蓝牙设备电量低", "Low Bluetooth Battery"),
                message: locale.text(
                    "\(lowBT.name)（\(btType)）当前电量仅剩 \(pct)%，请及时充电。",
                    "\(lowBT.name) (\(btType)) is at \(pct)% battery."
                ),
                tone: pct <= 10 ? "critical" : "warning",
                badgeText: locale.text("低电", "Low"),
                dedupeKey: "bt-low-\(lowBT.name)",
                cooldownSeconds: 1800
            )
        }

        return nil
    }

    // MARK: 1. Menu Bar Payload (`menubar.render` & `host.menubar.push`)

    public static func menuBarPayload(
        snapshot: MacSystemSnapshot,
        options: MonitorOptions,
        locale: MonitorLocale = .zhHans,
        optimization: OptimizationUIState = .idle,
        now: Date = .now
    ) -> [String: Any] {
        // Live cleanup sweep & 3-second green aha-moment pulse in the macOS menu bar
        if optimization.shouldShowMenuBarPulse(now: now) {
            switch optimization.phase {
            case let .running(stepIndex, totalSteps, currentStep, progressFraction, reclaimedBytesSoFar, _, _):
                let pct = Int((min(0.99, max(0.05, progressFraction)) * 100).rounded())
                let freedPart = reclaimedBytesSoFar >= 1_048_576
                    ? " · \(formatBytes(reclaimedBytesSoFar))"
                    : ""
                return [
                    "pluginID": pluginID,
                    "pluginName": localizedPluginName(locale),
                    "symbol": "arrow.triangle.2.circlepath",
                    "compactText": "\(pct)%",
                    "standardText": locale.text("优化 \(pct)%", "Opt \(pct)%"),
                    "detailedText": locale.text(
                        "优化 \(stepIndex)/\(totalSteps)\(freedPart)",
                        "Opt \(stepIndex)/\(totalSteps)\(freedPart)"
                    ),
                    "gaugeFraction": min(0.96, max(0.06, progressFraction)),
                    "tone": "accent",
                    "tooltip": "\(localizedPluginName(locale))\n\(currentStep.localizedTitle(locale)) (\(pct)%)",
                    "needsAttention": false,
                ]

            case let .finished(summary, dismissed) where !dismissed:
                let hasFreed = summary.reclaimedBytes >= 1_024
                let freedStr = formatBytes(summary.reclaimedBytes)
                let compactFreed = freedStr.replacingOccurrences(of: " ", with: "")
                return [
                    "pluginID": pluginID,
                    "pluginName": localizedPluginName(locale),
                    "symbol": "checkmark.circle",
                    "compactText": hasFreed ? compactFreed : locale.text("已优化", "Done"),
                    "standardText": hasFreed
                        ? locale.text("释放 \(freedStr)", "Freed \(freedStr)")
                        : locale.text("已优化", "Optimized"),
                    "detailedText": hasFreed
                        ? locale.text("优化完成 · 释放 \(freedStr)", "Optimized · Freed \(freedStr)")
                        : locale.text("优化完成 · \(summary.succeededSteps)/\(summary.totalSteps)", "Optimized · \(summary.succeededSteps)/\(summary.totalSteps)"),
                    "gaugeFraction": 1.0,
                    "tone": summary.succeededSteps == summary.totalSteps ? "healthy" : "warning",
                    "tooltip": hasFreed
                        ? locale.text("优化完成：已释放 \(freedStr)", "Optimization complete: freed \(freedStr)")
                        : locale.text("优化完成：系统缓存与索引已刷新", "Optimization complete: caches & indexes refreshed"),
                    "needsAttention": false,
                ]

            default:
                break
            }
        }

        let rxShort = formatRate(snapshot.network.rxBytesPerSec, compact: true)
        let txShort = formatRate(snapshot.network.txBytesPerSec, compact: true)
        let cpuInt = Int(snapshot.cpu.usagePercent.rounded())
        let gpuInt = snapshot.gpu.deviceUtilization.map { Int($0.rounded()) }
        let memInt = Int((snapshot.memory.usedFraction * 100).rounded())
        let rootDisk = snapshot.disks.first
        let lowestBT = snapshot.bluetoothDevices.first(where: { $0.batteryPercent != nil })
        let primaryAlert = evaluatePrimaryAlert(snapshot: snapshot, options: options, locale: locale)
        let thermalStr = localizedThermal(snapshot.cpu.thermalState, locale)
        let portName = localizedNetworkPort(snapshot.network.interfaceDisplayName, locale)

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
            detailedText = locale.text("CPU \(cpuInt)% · 内存 \(memInt)%", "CPU \(cpuInt)% · RAM \(memInt)%")
            gaugeFraction = min(1, max(0, snapshot.cpu.usagePercent / 100.0))
            secondaryFraction = snapshot.memory.usedFraction
            tone = cpuInt >= 85 ? "critical" : (cpuInt >= 65 ? "warning" : "healthy")
            needsAttention = needsAttention || cpuInt >= 85

        case "cpu_gpu":
            symbol = "cpu"
            let gpuStr = gpuInt.map { "\($0)%" } ?? "—"
            compactText = "C\(cpuInt) G\(gpuInt.map(String.init) ?? "-")"
            standardText = "CPU \(cpuInt)% GPU \(gpuStr)"
            detailedText = locale.text(
                "CPU \(cpuInt)% · GPU \(gpuStr) · 内存 \(memInt)%",
                "CPU \(cpuInt)% · GPU \(gpuStr) · RAM \(memInt)%"
            )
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
                standardText = locale.text("余 \(avail)", "\(avail) free")
                detailedText = locale.text(
                    "\(disk.name) 余 \(avail) · 已用 \(usedPct)%",
                    "\(disk.name) \(avail) free · \(usedPct)% used"
                )
                gaugeFraction = disk.freeFraction
                tone = disk.isCriticalLowSpace || disk.smartStatus == .failing ? "critical"
                    : (disk.isWarningLowSpace ? "warning" : "healthy")
                needsAttention = needsAttention || disk.isCriticalLowSpace || disk.smartStatus == .failing
            } else {
                compactText = "—"
                standardText = locale.text("存储 —", "Disk —")
                detailedText = locale.text("存储信息暂不可用", "Storage unavailable")
                tone = "neutral"
            }

        case "power":
            let batState = localizedBatteryState(snapshot.power, locale)
            if snapshot.power.hasBattery, let pct = snapshot.power.batteryPercent {
                symbol = snapshot.power.isCharging ? "battery.100percent.bolt" : "battery.100"
                compactText = "\(pct)%"
                if let watts = snapshot.power.systemPowerWatts {
                    standardText = "\(pct)% · \(formatWatts(watts))"
                } else {
                    standardText = "\(pct)% \(batState)"
                }
                var detailParts = [locale.text("电池 \(pct)%（\(batState)）", "Battery \(pct)% (\(batState))")]
                if let watts = snapshot.power.systemPowerWatts {
                    detailParts.append(locale.text("整机 \(formatWatts(watts))", "System \(formatWatts(watts))"))
                }
                if let health = snapshot.power.healthPercent {
                    detailParts.append(locale.text("健康 \(health)%", "Health \(health)%"))
                }
                detailedText = detailParts.joined(separator: " · ")
                gaugeFraction = Double(pct) / 100.0
                tone = pct <= 15 && !snapshot.power.isCharging ? "critical"
                    : (pct <= 25 && !snapshot.power.isCharging ? "warning" : "healthy")
                needsAttention = needsAttention || (pct <= 15 && !snapshot.power.isCharging)
            } else if let watts = snapshot.power.systemPowerWatts {
                symbol = "bolt.fill"
                let shortW = formatWatts(watts).replacingOccurrences(of: " ", with: "")
                compactText = shortW
                standardText = locale.text("功耗 \(formatWatts(watts))", "Power \(formatWatts(watts))")
                detailedText = locale.text(
                    "整机 \(formatWatts(watts)) · CPU \(cpuInt)% · 温控\(thermalStr)",
                    "System \(formatWatts(watts)) · CPU \(cpuInt)% · Thermal \(thermalStr)"
                )
                gaugeFraction = min(1, max(0, watts / 100.0))
                tone = snapshot.cpu.thermalState == .critical ? "critical"
                    : (snapshot.cpu.thermalState == .serious ? "warning" : "healthy")
            } else {
                symbol = "bolt"
                compactText = "AC"
                standardText = locale.text("外接电源", "AC Power")
                detailedText = locale.text("外接电源 · 温控\(thermalStr)", "AC Power · Thermal \(thermalStr)")
                tone = "neutral"
            }

        case "bluetooth":
            symbol = "battery.100"
            if let bt = lowestBT, let pct = bt.batteryPercent {
                let btType = localizedBluetoothType(bt.typeLabel, locale)
                compactText = "\(pct)%"
                standardText = "\(bt.name) \(pct)%"
                detailedText = "\(bt.name) \(pct)% (\(btType))"
                gaugeFraction = Double(pct) / 100.0
                tone = pct <= 15 ? "critical" : (pct <= 25 ? "warning" : "healthy")
                needsAttention = needsAttention || pct <= 20
            } else {
                compactText = locale.text("无外设", "None")
                standardText = locale.text("蓝牙无电量", "No BT")
                detailedText = locale.text("未检测到带电量的已连接蓝牙设备", "No Bluetooth battery devices connected")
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

        let proxyBit = snapshot.network.proxy.enabled ? " · \(localizedProxyShort(snapshot.network.proxy, locale))" : ""
        let pressureStr = localizedPressure(snapshot.memory.pressureLevel, locale)
        var tooltipLines = [
            "\(snapshot.hardware.modelName) · \(snapshot.hardware.chipName)",
            locale.text(
                "网速：↓ \(formatRate(snapshot.network.rxBytesPerSec)) · ↑ \(formatRate(snapshot.network.txBytesPerSec)) (\(portName)\(proxyBit))",
                "Network: ↓ \(formatRate(snapshot.network.rxBytesPerSec)) · ↑ \(formatRate(snapshot.network.txBytesPerSec)) (\(portName)\(proxyBit))"
            ),
            locale.text(
                "CPU：\(cpuInt)% (\(localizedTopology(snapshot.cpu, locale)))"
                    + (snapshot.sensors.cpuTempCelsius.map { " · \(formatTemp($0))" } ?? "")
                    + " · 温控：\(thermalStr)",
                "CPU: \(cpuInt)% (\(localizedTopology(snapshot.cpu, locale)))"
                    + (snapshot.sensors.cpuTempCelsius.map { " · \(formatTemp($0))" } ?? "")
                    + " · Thermal: \(thermalStr)"
            ),
            locale.text(
                "内存：\(formatBytes(snapshot.memory.usedBytes))/\(formatBytes(snapshot.memory.totalBytes)) (\(pressureStr))"
                    + (snapshot.memory.swapUsedBytes > 0 ? " · Swap \(formatBytes(snapshot.memory.swapUsedBytes))" : ""),
                "Memory: \(formatBytes(snapshot.memory.usedBytes))/\(formatBytes(snapshot.memory.totalBytes)) (\(pressureStr))"
                    + (snapshot.memory.swapUsedBytes > 0 ? " · Swap \(formatBytes(snapshot.memory.swapUsedBytes))" : "")
            ),
            locale.text(
                "GPU：\(snapshot.gpu.modelName) \(gpuInt.map { "\($0)%" } ?? "空闲")"
                    + (snapshot.sensors.gpuTempCelsius.map { " · \(formatTemp($0))" } ?? ""),
                "GPU: \(snapshot.gpu.modelName) \(gpuInt.map { "\($0)%" } ?? "Idle")"
                    + (snapshot.sensors.gpuTempCelsius.map { " · \(formatTemp($0))" } ?? "")
            ),
        ]
        if let fan = snapshot.sensors.fans.first {
            tooltipLines.append(locale.text(
                "风扇：\(formatRPM(fan.actualRPM)) RPM（转速 \(fan.speedPercent)%）",
                "Fan: \(formatRPM(fan.actualRPM)) RPM (\(fan.speedPercent)%)"
            ))
        }
        if let disk = rootDisk {
            tooltipLines.append(locale.text(
                "存储：剩余 \(formatDiskBytes(disk.availableBytes)) / \(formatDiskBytes(disk.totalBytes)) · 读 \(formatRate(snapshot.diskIO.readBytesPerSec)) / 写 \(formatRate(snapshot.diskIO.writeBytesPerSec))",
                "Storage: \(formatDiskBytes(disk.availableBytes)) free / \(formatDiskBytes(disk.totalBytes)) · R \(formatRate(snapshot.diskIO.readBytesPerSec)) / W \(formatRate(snapshot.diskIO.writeBytesPerSec))"
            ))
        }
        if snapshot.power.hasBattery, let pct = snapshot.power.batteryPercent {
            let batState = localizedBatteryState(snapshot.power, locale)
            var line = locale.text("电池：\(pct)%（\(batState)）", "Battery: \(pct)% (\(batState))")
            if let watts = snapshot.power.systemPowerWatts {
                line += locale.text(" · 整机 \(formatWatts(watts))", " · System \(formatWatts(watts))")
            }
            tooltipLines.append(line)
        } else if let watts = snapshot.power.systemPowerWatts {
            tooltipLines.append(locale.text("功耗：整机 \(formatWatts(watts))", "Power: System \(formatWatts(watts))"))
        }
        if let bt = lowestBT, let pct = bt.batteryPercent {
            tooltipLines.append(locale.text("蓝牙：\(bt.name) \(pct)%", "Bluetooth: \(bt.name) \(pct)%"))
        }

        var result: [String: Any] = [
            "pluginID": pluginID,
            "pluginName": localizedPluginName(locale),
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

    public static func popoverDocument(
        snapshot: MacSystemSnapshot,
        options: MonitorOptions,
        locale: MonitorLocale = .zhHans,
        optimization: OptimizationUIState = .idle,
        now: Date = .now
    ) -> [String: Any] {
        let cpuInt = Int(snapshot.cpu.usagePercent.rounded())
        let gpuInt = snapshot.gpu.deviceUtilization.map { Int($0.rounded()) }
        let memInt = Int((snapshot.memory.usedFraction * 100).rounded())
        let portName = localizedNetworkPort(snapshot.network.interfaceDisplayName, locale)

        var blocks: [[String: Any]] = []

        // Optimization live progress / transient result banner (auto-hides after 8s)
        if let optBanner = optimizationCalloutBlock(state: optimization, now: now, compact: true, locale: locale) {
            blocks.append(optBanner)
        } else if let alert = evaluatePrimaryAlert(snapshot: snapshot, options: options, locale: locale) {
            blocks.append([
                "type": "callout",
                "id": "pop-\(alert.id)",
                "title": alert.title,
                "message": alert.message,
                "tone": alert.tone,
            ])
        }

        // Block 1: 2x2 Core Bento Small-Card Grid (Network, CPU, GPU, Memory) — strictly <= 4 cards for 380pt popover
        var netDetailParts = ["↑ \(formatRate(snapshot.network.txBytesPerSec, compact: true))"]
        if snapshot.network.proxy.enabled {
            netDetailParts.append(snapshot.network.proxy.isTunnel ? "VPN" : snapshot.network.proxy.kind)
        }
        var popNetCard: [String: Any] = [
            "id": "pm-net",
            "label": locale.text("网络", "Network"),
            "symbol": "network",
            "badge": portName,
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

        let coresStr = locale.text("\(snapshot.cpu.logicalCores) 核", "\(snapshot.cpu.logicalCores) cores")
        let loadPrefix = locale.text("负载", "Load")
        var popCPUCard: [String: Any] = [
            "id": "pm-cpu",
            "label": "CPU",
            "symbol": "cpu",
            "value": "\(cpuInt)%",
            "detail": String(format: "%@ · %@ %.2f", coresStr, loadPrefix, snapshot.cpu.load1),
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

        let gpuVramStr = snapshot.gpu.inUseMemoryBytes.map { locale.text("显存 \(formatBytes($0))", "VRAM \(formatBytes($0))") }
        var popGPUCard: [String: Any] = [
            "id": "pm-gpu",
            "label": "GPU",
            "symbol": "cpu.fill",
            "value": gpuInt.map { "\($0)%" } ?? locale.text("空闲", "Idle"),
            "detail": gpuVramStr ?? snapshot.gpu.modelName,
            "tone": snapshot.gpu.deviceUtilization.map { loadTone(percent: $0) } ?? "neutral",
        ]
        if let gpuUtil = snapshot.gpu.deviceUtilization {
            popGPUCard["progress"] = min(1, max(0, gpuUtil / 100.0))
        }
        if let gpuTemp = snapshot.sensors.gpuTempCelsius {
            popGPUCard["badge"] = formatTemp(gpuTemp)
            popGPUCard["badgeTone"] = tempTone(gpuTemp)
        }
        if snapshot.history.gpu.count >= 2 {
            popGPUCard["sparkline"] = snapshot.history.gpu
        }

        let memTone = snapshot.memory.pressureLevel >= 4 ? "critical" : (snapshot.memory.pressureLevel >= 2 ? "warning" : "success")
        let pressureStr = localizedPressure(snapshot.memory.pressureLevel, locale)
        let memDetail = snapshot.memory.swapUsedBytes > 0
            ? "\(formatBytes(snapshot.memory.usedBytes)) · Swap \(formatBytes(snapshot.memory.swapUsedBytes))"
            : "\(formatBytes(snapshot.memory.usedBytes)) / \(formatBytes(snapshot.memory.totalBytes))"
        var popMemCard: [String: Any] = [
            "id": "pm-mem",
            "label": locale.text("内存", "Memory"),
            "symbol": "memorychip",
            "value": "\(memInt)%",
            "detail": memDetail,
            "progress": snapshot.memory.usedFraction,
            "tone": memTone,
        ]
        if snapshot.memory.pressureLevel >= 2 {
            popMemCard["badge"] = locale.text("压力\(pressureStr)", pressureStr)
            popMemCard["badgeTone"] = memTone
        }

        let metricItems: [[String: Any]] = [popNetCard, popCPUCard, popGPUCard, popMemCard]

        blocks.append([
            "type": "metrics",
            "id": "pop-metrics",
            "style": "bento",
            "items": metricItems,
        ])

        // Block 2: Compact Single-Line Bluetooth Battery Strip
        let btWithBattery = snapshot.bluetoothDevices.filter { $0.batteryPercent != nil }
        let btDisplay = btWithBattery.isEmpty ? Array(snapshot.bluetoothDevices.prefix(2)) : Array(btWithBattery.prefix(3))
        if !btDisplay.isEmpty {
            let btRows: [[String: Any]] = btDisplay.map { dev in
                [
                    "id": "pbt-\(dev.name)",
                    "symbol": bluetoothSymbol(typeLabel: dev.typeLabel, name: dev.name),
                    "title": dev.name,
                    "badge": localizedBluetoothBatteryDetail(dev.batteryDetail, locale) ?? localizedBluetoothType(dev.typeLabel, locale),
                    "badgeTone": dev.batteryPercent.map(batteryTone) ?? "neutral",
                    "value": dev.batteryPercent.map { "\($0)%" } ?? locale.text("已连接", "Connected"),
                ]
            }
            blocks.append([
                "type": "list",
                "id": "pop-bt",
                "layout": "compact",
                "rows": btRows,
            ])
        }

        // Block 3: Top 4 App-Grouped Processes (compact single-line rows, zero duplicate secondary/badge echo)
        let runawayPIDs = Set(snapshot.processAlerts.map(\.pid))
        let procRows: [[String: Any]] = snapshot.topProcesses.prefix(4).map { proc in
            let cpuStr = String(format: "%.1f%%", proc.cpuPercent)
            let memStr = formatBytes(proc.rssBytes)
            let isRunaway = runawayPIDs.contains(proc.pid)
            let primaryValue = options.processSort == "memory" ? memStr : cpuStr
            let secondaryValue = options.processSort == "memory" ? cpuStr : memStr
            var row: [String: Any] = [
                "id": "pproc-\(proc.name)-\(proc.pid)",
                "title": proc.name,
                "secondaryValue": secondaryValue,
                "value": primaryValue,
            ]
            if isRunaway {
                row["badge"] = locale.text("持续高载", "High CPU")
                row["badgeTone"] = "critical"
            }
            return row
        }
        let procTitleBase = options.processSort == "memory"
            ? locale.text("高内存应用", "Top Memory")
            : locale.text("高占用应用", "Top Apps")
        let procTitle = snapshot.zombieCount > 0
            ? "\(procTitleBase) · \(localizedZombieCount(snapshot.zombieCount, locale))"
            : procTitleBase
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
                    "id": "optimize-now",
                    "title": optimization.isRunning
                        ? locale.text("优化中…", "Optimizing…")
                        : locale.text("一键优化", "Optimize"),
                    "systemImage": optimization.isRunning ? "arrow.triangle.2.circlepath" : "wrench.and.screwdriver",
                    "style": "secondary",
                ],
                [
                    "id": "toggle-sort",
                    "title": options.processSort == "memory"
                        ? locale.text("按 CPU", "By CPU")
                        : locale.text("按内存", "By Memory"),
                    "systemImage": "arrow.up.arrow.down",
                    "style": "quiet",
                ],
            ],
        ])

        return [
            "title": localizedPluginName(locale),
            "blocks": blocks,
        ]
    }

    // MARK: 3. Full Sidebar Page Document (`page.render` — Multi-Column Bento Small-Card Dashboard)

    public static func pageDocument(
        snapshot: MacSystemSnapshot,
        options: MonitorOptions,
        supportsBarsBlock: Bool = false,
        locale: MonitorLocale = .zhHans,
        optimization: OptimizationUIState = .idle,
        now: Date = .now
    ) -> [String: Any] {
        let cpuInt = Int(snapshot.cpu.usagePercent.rounded())
        let gpuInt = snapshot.gpu.deviceUtilization.map { Int($0.rounded()) }
        let memInt = Int((snapshot.memory.usedFraction * 100).rounded())
        let portName = localizedNetworkPort(snapshot.network.interfaceDisplayName, locale)
        let thermalStr = localizedThermal(snapshot.cpu.thermalState, locale)

        let loadPrefix = locale.text("负载", "Load")
        let coreDetail = [
            localizedTopology(snapshot.cpu, locale),
            String(format: "%@ %.2f", loadPrefix, snapshot.cpu.load1),
        ].joined(separator: " · ")
        let gpuDetailParts: [String] = [
            snapshot.gpu.rendererUtilization.map { locale.text("渲染 \(Int($0.rounded()))%", "Render \(Int($0.rounded()))%") },
            snapshot.gpu.inUseMemoryBytes.map { locale.text("显存 \(formatBytes($0))", "VRAM \(formatBytes($0))") },
        ].compactMap { $0 }

        var blocks: [[String: Any]] = []

        // One-Click Optimization progress / concise completion callout (only when active/recent)
        if let optBanner = optimizationCalloutBlock(state: optimization, now: now, compact: false, locale: locale) {
            blocks.append(optBanner)
        }

        // Objective Alert Callouts (only when real warning/critical thresholds are breached)
        for failing in snapshot.disks where failing.smartStatus == .failing {
            blocks.append([
                "type": "callout",
                "id": "alert-smart-\(failing.mountPath)",
                "title": locale.text("磁盘 SMART 异常", "Disk SMART Failure"),
                "message": locale.text(
                    "\(failing.name)（\(failing.mountPath)）检测到 SMART 故障，请立即备份重要文件。",
                    "\(failing.name) (\(failing.mountPath)) detected a SMART failure. Back up important data now."
                ),
                "tone": "critical",
            ])
        }
        if let rootDisk = snapshot.disks.first, rootDisk.isCriticalLowSpace {
            let usedPct = Int((rootDisk.usedFraction * 100).rounded())
            blocks.append([
                "type": "callout",
                "id": "alert-disk",
                "title": locale.text("系统盘剩余空间不足", "Low Disk Space"),
                "message": locale.text(
                    "\(rootDisk.name) 仅剩 \(formatDiskBytes(rootDisk.availableBytes))（已用 \(usedPct)%）。",
                    "\(rootDisk.name) has only \(formatDiskBytes(rootDisk.availableBytes)) free (\(usedPct)% used)."
                ),
                "tone": "critical",
            ])
        }
        if options.runawayProcessAlert, let runaway = snapshot.processAlerts.first {
            blocks.append([
                "type": "callout",
                "id": "alert-runaway-\(runaway.pid)",
                "title": locale.text("检测到持续高 CPU 进程", "Sustained High CPU Process"),
                "message": locale.text(
                    String(format: "%@ (PID %d) 已连续 %d 秒保持 %.0f%% CPU 占用。", runaway.name, runaway.pid, runaway.sustainedSeconds, runaway.cpuPercent),
                    String(format: "%@ (PID %d) held %.0f%% CPU for %ds.", runaway.name, runaway.pid, runaway.cpuPercent, runaway.sustainedSeconds)
                ),
                "tone": "warning",
            ])
        }
        if snapshot.cpu.thermalState == .serious || snapshot.cpu.thermalState == .critical {
            blocks.append([
                "type": "callout",
                "id": "alert-thermal",
                "title": locale.text("系统热压力：\(thermalStr)", "Thermal Pressure: \(thermalStr)"),
                "message": snapshot.cpu.thermalState == .critical
                    ? locale.text("当前处于过热限频状态，建议排查高占用进程或改善散热。", "Thermal throttling active; check high-CPU apps or cooling.")
                    : locale.text("系统发热偏高，持续高负载可能触发降频。", "Elevated thermals; sustained load may throttle performance."),
                "tone": snapshot.cpu.thermalState == .critical ? "critical" : "warning",
            ])
        }
        if let lowBT = snapshot.bluetoothDevices.first(where: { ($0.batteryPercent ?? 100) <= 15 }),
           let pct = lowBT.batteryPercent {
            let btType = localizedBluetoothType(lowBT.typeLabel, locale)
            blocks.append([
                "type": "callout",
                "id": "alert-bt",
                "title": locale.text("蓝牙设备电量过低", "Low Bluetooth Battery"),
                "message": locale.text(
                    "\(lowBT.name)（\(btType)）当前电量仅剩 \(pct)%，请及时充电。",
                    "\(lowBT.name) (\(btType)) is down to \(pct)% battery."
                ),
                "tone": "warning",
            ])
        }

        // Block 1: 3x2 Primary Real-Time Bento Grid (6 Small Cards)
        var netDetailParts = ["↑ \(formatRate(snapshot.network.txBytesPerSec))"]
        if snapshot.network.proxy.enabled {
            netDetailParts.append(snapshot.network.proxy.isTunnel ? "VPN" : snapshot.network.proxy.kind)
        }
        var netCard: [String: Any] = [
            "id": "m-net",
            "label": locale.text("实时网速", "Network"),
            "symbol": "network",
            "badge": portName,
            "badgeTone": "neutral",
            "value": "↓ \(formatRate(snapshot.network.rxBytesPerSec))",
            "detail": netDetailParts.joined(separator: " · "),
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
            "label": locale.text("CPU", "CPU"),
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
        // Only draw inline miniBars when the dedicated full-width per-core `bars` block is unavailable.
        if !supportsBarsBlock, !snapshot.cpu.perCoreUsage.isEmpty {
            cpuCard["miniBars"] = snapshot.cpu.perCoreUsage.prefix(24).map { min(1.0, max(0.0, $0 / 100.0)) }
        }
        if snapshot.history.cpu.count >= 2 {
            cpuCard["sparkline"] = snapshot.history.cpu
        }

        var gpuCard: [String: Any] = [
            "id": "m-gpu",
            "label": locale.text("GPU", "GPU"),
            "symbol": "cpu.fill",
            "value": gpuInt.map { "\($0)%" } ?? locale.text("空闲", "Idle"),
            "detail": gpuDetailParts.isEmpty ? snapshot.gpu.modelName : gpuDetailParts.joined(separator: " · "),
            "tone": snapshot.gpu.deviceUtilization.map { loadTone(percent: $0) } ?? "neutral",
        ]
        if let gpuUtil = snapshot.gpu.deviceUtilization {
            gpuCard["progress"] = min(1, max(0, gpuUtil / 100.0))
        }
        if let gpuTemp = snapshot.sensors.gpuTempCelsius {
            gpuCard["badge"] = formatTemp(gpuTemp)
            gpuCard["badgeTone"] = tempTone(gpuTemp)
        }
        if snapshot.history.gpu.count >= 2 {
            gpuCard["sparkline"] = snapshot.history.gpu
        }

        let memTone = snapshot.memory.pressureLevel >= 4 ? "critical" : (snapshot.memory.pressureLevel >= 2 ? "warning" : "success")
        let pressureStr = localizedPressure(snapshot.memory.pressureLevel, locale)
        var memCard: [String: Any] = [
            "id": "m-mem",
            "label": locale.text("内存", "Memory"),
            "symbol": "memorychip",
            "value": "\(formatBytes(snapshot.memory.usedBytes)) / \(formatBytes(snapshot.memory.totalBytes))",
            "detail": snapshot.memory.swapUsedBytes > 0
                ? locale.text("已用 \(memInt)% · Swap \(formatBytes(snapshot.memory.swapUsedBytes))", "\(memInt)% used · Swap \(formatBytes(snapshot.memory.swapUsedBytes))")
                : locale.text("已用 \(memInt)%", "\(memInt)% used"),
            "progress": snapshot.memory.usedFraction,
            "tone": memTone,
        ]
        if snapshot.memory.pressureLevel >= 2 {
            memCard["badge"] = locale.text("压力\(pressureStr)", pressureStr)
            memCard["badgeTone"] = memTone
        }

        var primaryCards: [[String: Any]] = [netCard, cpuCard, gpuCard, memCard]

        if let rootDisk = snapshot.disks.first {
            var diskDetailParts: [String] = []
            if rootDisk.purgeableBytes > 0 {
                diskDetailParts.append(locale.text(
                    "可清除 \(formatDiskBytes(rootDisk.purgeableBytes))",
                    "Purgeable \(formatDiskBytes(rootDisk.purgeableBytes))"
                ))
            }
            if rootDisk.smartStatus == .failing {
                diskDetailParts.append(locale.text("SMART 异常", "SMART Failing"))
            }
            if diskDetailParts.isEmpty {
                diskDetailParts.append(locale.text(
                    "已用 \(Int((rootDisk.usedFraction * 100).rounded()))%",
                    "\(Int((rootDisk.usedFraction * 100).rounded()))% used"
                ))
            }
            primaryCards.append([
                "id": "m-disk",
                "label": locale.text("可用空间", "Free Space"),
                "symbol": "internaldrive",
                "badge": formatDiskBytes(rootDisk.totalBytes),
                "badgeTone": "neutral",
                "value": formatDiskBytes(rootDisk.availableBytes),
                "detail": diskDetailParts.joined(separator: " · "),
                "progress": rootDisk.freeFraction,
                "tone": diskTone(rootDisk),
            ])
        }

        primaryCards.append(primarySixthCard(snapshot: snapshot, locale: locale))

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
                "title": locale.text("CPU 各核心负载", "Per-Core CPU Load"),
                "subtitle": locale.text(
                    "\(localizedTopology(snapshot.cpu, locale)) · 平均 \(cpuInt)%",
                    "\(localizedTopology(snapshot.cpu, locale)) · Avg \(cpuInt)%"
                ),
                "items": coreItems,
            ])
        }

        // Block 3: 3x2 System Details Bento Grid
        let totalMemDouble = max(1.0, Double(snapshot.memory.totalBytes))
        let appWiredBytes = snapshot.memory.appBytes + snapshot.memory.wiredBytes
        let memAppWiredCard: [String: Any] = [
            "id": "d-mem-app",
            "label": locale.text("应用与联动", "App & Wired"),
            "symbol": "square.stack.3d.up",
            "value": formatBytes(appWiredBytes),
            "detail": locale.text(
                "应用 \(formatBytes(snapshot.memory.appBytes)) · 联动 \(formatBytes(snapshot.memory.wiredBytes))",
                "App \(formatBytes(snapshot.memory.appBytes)) · Wired \(formatBytes(snapshot.memory.wiredBytes))"
            ),
            "progress": min(1.0, Double(appWiredBytes) / totalMemDouble),
            "tone": "neutral",
        ]

        let memCompressedCard: [String: Any] = [
            "id": "d-mem-comp",
            "label": locale.text("压缩内存", "Compressed"),
            "symbol": "archivebox",
            "value": formatBytes(snapshot.memory.compressedBytes),
            "detail": locale.text(
                "文件缓存 \(formatBytes(snapshot.memory.cachedBytes))",
                "Cached \(formatBytes(snapshot.memory.cachedBytes))"
            ),
            "progress": min(1.0, Double(snapshot.memory.compressedBytes) / totalMemDouble),
            "tone": Double(snapshot.memory.compressedBytes) / totalMemDouble >= 0.35 ? "warning" : "neutral",
        ]

        let swapTone = snapshot.memory.swapUsedBytes >= 8 * 1_073_741_824 ? "warning" : "neutral"
        let swapPct = Int((snapshot.memory.swapUsedFraction * 100).rounded())
        var swapCard: [String: Any] = [
            "id": "d-swap",
            "label": "Swap",
            "symbol": "arrow.left.arrow.right",
            "value": snapshot.memory.swapUsedBytes > 0 ? formatBytes(snapshot.memory.swapUsedBytes) : "0 MB",
            "detail": snapshot.memory.swapTotalBytes > 0
                ? locale.text("总额 \(formatBytes(snapshot.memory.swapTotalBytes))", "Total \(formatBytes(snapshot.memory.swapTotalBytes))")
                : locale.text("未分配交换空间", "No swap allocated"),
            "tone": swapTone,
        ]
        if snapshot.memory.swapTotalBytes > 0 {
            swapCard["badge"] = "\(swapPct)%"
            swapCard["badgeTone"] = swapTone
            swapCard["progress"] = snapshot.memory.swapUsedFraction
        }

        let rootSmartLabel = snapshot.disks.first.flatMap { localizedSmart($0.smartStatus, locale) }
            ?? locale.text("内置卷", "Internal")
        var diskIOCard: [String: Any] = [
            "id": "d-disk-io",
            "label": locale.text("磁盘读写", "Disk I/O"),
            "symbol": "internaldrive",
            "badge": rootSmartLabel,
            "badgeTone": snapshot.disks.first?.smartStatus == .failing ? "critical" : "neutral",
            "value": locale.text("读 \(formatRate(snapshot.diskIO.readBytesPerSec))", "R \(formatRate(snapshot.diskIO.readBytesPerSec))"),
            "detail": locale.text("写 \(formatRate(snapshot.diskIO.writeBytesPerSec))", "W \(formatRate(snapshot.diskIO.writeBytesPerSec))"),
            "tone": "neutral",
        ]
        if snapshot.history.diskRead.count >= 2 {
            diskIOCard["sparkline"] = snapshot.history.diskRead
            if snapshot.history.diskWrite.count >= 2 {
                diskIOCard["sparklineSecondary"] = snapshot.history.diskWrite
            }
        }

        let proxyValue: String = if !snapshot.network.proxy.enabled {
            locale.text("直连", "Direct")
        } else if snapshot.network.proxy.isTunnel {
            locale.text("VPN 隧道", "VPN Tunnel")
        } else {
            locale.text("代理 \(snapshot.network.proxy.kind)", "Proxy \(snapshot.network.proxy.kind)")
        }
        var proxyDetails: [String] = []
        if snapshot.network.proxy.enabled && !snapshot.network.proxy.host.isEmpty {
            proxyDetails.append(snapshot.network.proxy.host)
        }
        if let ip = snapshot.network.ipAddress, !ip.isEmpty {
            proxyDetails.append(ip)
        }
        var proxyCard: [String: Any] = [
            "id": "d-net-proxy",
            "label": locale.text("网络与代理", "Proxy"),
            "symbol": "globe",
            "badge": portName,
            "badgeTone": "neutral",
            "value": proxyValue,
            "tone": snapshot.network.proxy.enabled ? "accent" : "neutral",
        ]
        if !proxyDetails.isEmpty {
            proxyCard["detail"] = proxyDetails.joined(separator: " · ")
        }

        let thermalOrPowerCard = secondaryPowerOrThermalCard(snapshot: snapshot, locale: locale)

        blocks.append([
            "type": "metrics",
            "id": "page-details-grid",
            "style": "bento",
            "items": [memAppWiredCard, memCompressedCard, swapCard, diskIOCard, proxyCard, thermalOrPowerCard],
        ])

        // Block 4: Multi-Volume Disk Small-Card Grid (only when multiple disks are mounted)
        if snapshot.disks.count > 1 {
            let diskCards: [[String: Any]] = snapshot.disks.prefix(6).map { disk in
                let usedPct = Int((disk.usedFraction * 100).rounded())
                var subParts = [locale.text(
                    "已用 \(usedPct)% / \(formatDiskBytes(disk.totalBytes))",
                    "\(usedPct)% used / \(formatDiskBytes(disk.totalBytes))"
                )]
                if disk.purgeableBytes > 0 {
                    subParts.append(locale.text(
                        "可清除 \(formatDiskBytes(disk.purgeableBytes))",
                        "Purgeable \(formatDiskBytes(disk.purgeableBytes))"
                    ))
                }
                if let smartLabel = localizedSmart(disk.smartStatus, locale) {
                    subParts.append(smartLabel)
                }
                return [
                    "id": "disk-\(disk.mountPath)",
                    "label": disk.name,
                    "symbol": disk.isExternal ? "externaldrive" : "internaldrive",
                    "badge": disk.isExternal ? locale.text("外置", "External") : locale.text("内置", "Internal"),
                    "badgeTone": "neutral",
                    "value": locale.text("余 \(formatDiskBytes(disk.availableBytes))", "\(formatDiskBytes(disk.availableBytes)) free"),
                    "detail": subParts.joined(separator: " · "),
                    "progress": disk.freeFraction,
                    "tone": diskTone(disk),
                ]
            }
            blocks.append([
                "type": "metrics",
                "id": "page-disks-grid",
                "title": locale.text("磁盘卷", "Volumes"),
                "style": "bento",
                "items": diskCards,
            ])
        }

        // Block 5: Connected Bluetooth Devices as Multi-Column Small Cards
        if !snapshot.bluetoothDevices.isEmpty {
            let btCards: [[String: Any]] = snapshot.bluetoothDevices.prefix(6).map { dev in
                let btType = localizedBluetoothType(dev.typeLabel, locale)
                var detailParts: [String] = []
                if let detail = localizedBluetoothBatteryDetail(dev.batteryDetail, locale) {
                    detailParts.append(detail)
                }
                if let rssi = dev.rssi { detailParts.append("\(rssi) dBm") }
                var card: [String: Any] = [
                    "id": "bt-\(dev.name)",
                    "label": dev.name,
                    "symbol": bluetoothSymbol(typeLabel: dev.typeLabel, name: dev.name),
                    "badge": btType,
                    "badgeTone": "neutral",
                    "value": dev.batteryPercent.map { "\($0)%" } ?? locale.text("已连接", "Connected"),
                    "tone": dev.batteryPercent.map(batteryTone) ?? "neutral",
                ]
                if !detailParts.isEmpty {
                    card["detail"] = detailParts.joined(separator: " · ")
                }
                if let pct = dev.batteryPercent {
                    card["progress"] = Double(pct) / 100.0
                }
                return card
            }
            blocks.append([
                "type": "metrics",
                "id": "page-bluetooth-grid",
                "title": locale.text("蓝牙外设", "Bluetooth"),
                "style": "bento",
                "items": btCards,
            ])
        }

        // Block 6: Compact App-Grouped High-Usage Processes List (zero metric echo across subtitle/badge/value)
        let runawayByPID = Dictionary(uniqueKeysWithValues: snapshot.processAlerts.map { ($0.pid, $0) })
        var procRows: [[String: Any]] = snapshot.topProcesses.prefix(6).map { proc in
            let runaway = runawayByPID[proc.pid]
            let cpuStr = String(format: "%.1f%%", proc.cpuPercent)
            let memStr = formatBytes(proc.rssBytes)
            let secondaryValue = options.processSort == "memory" ? cpuStr : memStr
            let primaryValue = options.processSort == "memory" ? memStr : cpuStr
            let subtitleText = proc.processCount > 1
                ? locale.text("\(proc.processCount) 个进程", "\(proc.processCount) procs")
                : "PID \(proc.pid)"
            var row: [String: Any] = [
                "id": "proc-\(proc.name)-\(proc.pid)",
                "title": proc.name,
                "subtitle": subtitleText,
                "secondaryValue": secondaryValue,
                "value": primaryValue,
            ]
            if let alert = runaway {
                row["badge"] = locale.text("高载 \(alert.sustainedSeconds)s", "High \(alert.sustainedSeconds)s")
                row["badgeTone"] = "critical"
            }
            return row
        }

        if snapshot.zombieCount > 0 {
            let parentsText = snapshot.zombieParents
                .map { "\($0.name) (PID \($0.pid)) ×\($0.count)" }
                .joined(separator: " · ")
            procRows.append([
                "id": "proc-zombies",
                "title": locale.text("僵尸进程", "Zombie Processes"),
                "subtitle": parentsText.isEmpty
                    ? locale.text("未回收子进程", "Unreaped child processes")
                    : locale.text("父进程 \(parentsText)", "Parent \(parentsText)"),
                "value": locale.text("\(snapshot.zombieCount) 个", "\(snapshot.zombieCount)"),
                "badge": locale.text("Z 状态", "State Z"),
                "badgeTone": snapshot.zombieCount >= 5 ? "warning" : "neutral",
            ])
        }

        let procTitleBase = options.processSort == "memory"
            ? locale.text("高占用应用（按内存）", "Top Apps (Memory)")
            : locale.text("高占用应用（按 CPU）", "Top Apps (CPU)")
        let procTitle = snapshot.zombieCount > 0
            ? "\(procTitleBase) · \(localizedZombieCount(snapshot.zombieCount, locale))"
            : procTitleBase
        blocks.append([
            "type": "list",
            "id": "page-processes",
            "title": procTitle,
            "layout": "compact",
            "rows": procRows,
        ])

        // Concise Hardware Subtitle (max 4 scannable facts)
        var subtitleParts = [
            snapshot.hardware.chipName,
            formatBytes(snapshot.memory.totalBytes),
            snapshot.hardware.osVersion,
        ]
        if snapshot.hardware.uptimeSeconds > 0 {
            subtitleParts.append(locale.text(
                "已运行 \(localizedUptime(snapshot.hardware.uptimeSeconds, locale))",
                "Up \(localizedUptime(snapshot.hardware.uptimeSeconds, locale))"
            ))
        }

        let iso = ISO8601DateFormatter()
        return [
            "title": locale.text("本机监控", "Mac Monitor"),
            "subtitle": subtitleParts.joined(separator: " · "),
            "headerActions": [
                [
                    "id": "optimize-now",
                    "title": optimization.isRunning
                        ? locale.text("优化中…", "Optimizing…")
                        : locale.text("一键优化", "Optimize"),
                    "systemImage": optimization.isRunning ? "arrow.triangle.2.circlepath" : "wrench.and.screwdriver",
                    "style": optimization.isRunning ? "secondary" : "primary",
                ],
                [
                    "id": "toggle-sort",
                    "title": options.processSort == "memory"
                        ? locale.text("按 CPU", "By CPU")
                        : locale.text("按内存", "By Memory"),
                    "systemImage": "arrow.up.arrow.down",
                    "style": "secondary",
                ],
            ],
            "blocks": blocks,
            "refreshedAt": iso.string(from: snapshot.timestamp),
        ]
    }

    private static func primarySixthCard(snapshot: MacSystemSnapshot, locale: MonitorLocale) -> [String: Any] {
        if let fan = snapshot.sensors.fans.first, !snapshot.power.hasBattery {
            let detail = fan.maxRPM > 0
                ? locale.text("上限 \(formatRPM(fan.maxRPM)) RPM", "Max \(formatRPM(fan.maxRPM)) RPM")
                : locale.text("自动调节", "Auto")
            return [
                "id": "m-fan",
                "label": locale.text("风扇", "Fan"),
                "symbol": "fan",
                "badge": "\(fan.speedPercent)%",
                "badgeTone": fan.speedPercent >= 75 ? "warning" : "neutral",
                "value": "\(formatRPM(fan.actualRPM)) RPM",
                "detail": detail,
                "progress": fan.speedFraction,
                "tone": fan.speedPercent >= 75 ? "warning" : "neutral",
            ]
        }
        return powerOrBluetoothSummaryCard(snapshot: snapshot, locale: locale)
    }

    private static func secondaryPowerOrThermalCard(snapshot: MacSystemSnapshot, locale: MonitorLocale) -> [String: Any] {
        let p = snapshot.power
        let thermalStr = localizedThermal(snapshot.cpu.thermalState, locale)
        let loadPrefix = locale.text("负载", "Load")
        if p.hasBattery {
            var details: [String] = []
            if let cycles = p.cycleCount {
                details.append(locale.text("循环 \(cycles) 次", "\(cycles) cycles"))
            }
            if let temp = p.batteryTempCelsius {
                details.append(String(format: "%.1f°C", temp))
            }
            if let fan = snapshot.sensors.fans.first {
                details.append(locale.text("风扇 \(formatRPM(fan.actualRPM)) RPM", "Fan \(formatRPM(fan.actualRPM)) RPM"))
            }
            if let adapter = p.adapterWatts {
                details.append(locale.text(String(format: "适配器 %.0f W", adapter), String(format: "Adapter %.0f W", adapter)))
            }
            let condLabel = localizedBatteryCondition(p.condition, locale)
            var card: [String: Any] = [
                "id": "d-battery-health",
                "label": locale.text("电池健康", "Battery Health"),
                "symbol": "battery.100",
                "value": p.healthPercent.map { "\($0)%" } ?? (condLabel ?? thermalStr),
                "detail": details.isEmpty ? locale.text("温控\(thermalStr)", "Thermal \(thermalStr)") : details.joined(separator: " · "),
                "tone": p.condition == "建议维修" ? "critical" : (snapshot.cpu.thermalState == .nominal ? "neutral" : snapshot.cpu.thermalState.tone),
            ]
            if snapshot.cpu.thermalState != .nominal {
                card["badge"] = locale.text("温控\(thermalStr)", thermalStr)
                card["badgeTone"] = snapshot.cpu.thermalState.tone
            }
            if let health = p.healthPercent {
                card["progress"] = Double(health) / 100.0
            }
            return card
        }
        if let watts = p.systemPowerWatts {
            var card: [String: Any] = [
                "id": "d-power-thermal",
                "label": locale.text("整机功耗", "System Power"),
                "symbol": "bolt.fill",
                "value": formatWatts(watts),
                "detail": String(format: "%@ %.2f / %.2f / %.2f", loadPrefix, snapshot.cpu.load1, snapshot.cpu.load5, snapshot.cpu.load15),
                "tone": snapshot.cpu.thermalState == .nominal ? "neutral" : snapshot.cpu.thermalState.tone,
            ]
            if snapshot.cpu.thermalState != .nominal {
                card["badge"] = locale.text("温控\(thermalStr)", thermalStr)
                card["badgeTone"] = snapshot.cpu.thermalState.tone
            }
            if snapshot.history.powerWatts.count >= 2 {
                card["sparkline"] = snapshot.history.powerWatts
            }
            return card
        }
        return [
            "id": "d-thermal-load",
            "label": locale.text("温控与负载", "Thermals"),
            "symbol": "thermometer.medium",
            "value": thermalStr,
            "detail": String(
                format: "%@ %.2f / %.2f / %.2f",
                loadPrefix,
                snapshot.cpu.load1,
                snapshot.cpu.load5,
                snapshot.cpu.load15
            ),
            "tone": snapshot.cpu.thermalState == .nominal ? "neutral" : snapshot.cpu.thermalState.tone,
        ]
    }

    private static func powerOrBluetoothSummaryCard(snapshot: MacSystemSnapshot, locale: MonitorLocale) -> [String: Any] {
        let p = snapshot.power
        let thermalStr = localizedThermal(snapshot.cpu.thermalState, locale)
        if p.hasBattery, let pct = p.batteryPercent {
            let batState = localizedBatteryState(p, locale)
            var details: [String] = []
            if let watts = p.systemPowerWatts {
                details.append(locale.text("整机 \(formatWatts(watts))", "Sys \(formatWatts(watts))"))
            }
            if let rem = p.timeRemainingMinutes {
                let dur = localizedDurationMinutes(rem, locale)
                details.append(p.isCharging
                    ? locale.text("\(dur)充满", "\(dur) to full")
                    : locale.text("余 \(dur)", "\(dur) left"))
            }
            var card: [String: Any] = [
                "id": "m-power",
                "label": locale.text("电池", "Battery"),
                "symbol": p.isCharging ? "battery.100percent.bolt" : "battery.100",
                "badge": batState,
                "badgeTone": p.isCharging ? "accent" : batteryTone(percent: pct),
                "value": "\(pct)%",
                "progress": Double(pct) / 100.0,
                "tone": p.isCharging ? "accent" : batteryTone(percent: pct),
            ]
            if !details.isEmpty {
                card["detail"] = details.joined(separator: " · ")
            }
            return card
        }
        if let watts = p.systemPowerWatts {
            var card: [String: Any] = [
                "id": "m-power",
                "label": locale.text("整机功耗", "System Power"),
                "symbol": "bolt.fill",
                "value": formatWatts(watts),
                "detail": locale.text("温控\(thermalStr)", "Thermal \(thermalStr)"),
                "tone": snapshot.cpu.thermalState == .nominal ? "neutral" : snapshot.cpu.thermalState.tone,
            ]
            if snapshot.cpu.thermalState != .nominal {
                card["badge"] = thermalStr
                card["badgeTone"] = snapshot.cpu.thermalState.tone
            }
            if snapshot.history.powerWatts.count >= 2 {
                card["sparkline"] = snapshot.history.powerWatts
            }
            return card
        }
        let btBatteryList = snapshot.bluetoothDevices.filter { $0.batteryPercent != nil }
        if let lowest = btBatteryList.first, let pct = lowest.batteryPercent {
            return [
                "id": "m-bt",
                "label": locale.text("蓝牙外设电量", "Bluetooth Battery"),
                "symbol": bluetoothSymbol(typeLabel: lowest.typeLabel, name: lowest.name),
                "value": "\(pct)%",
                "detail": locale.text(
                    "\(lowest.name) · 共 \(snapshot.bluetoothDevices.count) 台已连接",
                    "\(lowest.name) · \(snapshot.bluetoothDevices.count) connected"
                ),
                "progress": Double(pct) / 100.0,
                "tone": batteryTone(percent: pct),
            ]
        }
        return [
            "id": "m-bt",
            "label": locale.text("蓝牙设备", "Bluetooth"),
            "symbol": "dot.radiowaves.left.and.right",
            "value": locale.text("\(snapshot.bluetoothDevices.count) 台已连", "\(snapshot.bluetoothDevices.count) connected"),
            "detail": snapshot.bluetoothDevices.first?.name ?? locale.text("无已连接蓝牙外设", "No Bluetooth devices"),
            "tone": "neutral",
        ]
    }
}
