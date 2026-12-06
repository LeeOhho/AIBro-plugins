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
    public static let pluginVersion = "1.6.0"

    // MARK: Formatting & Localization Helpers

    public static func localizedPluginName(_ locale: MonitorLocale) -> String {
        locale.text("Mac 状态监控", "Mac Monitor")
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
        "\(Int(celsius.rounded()))℃"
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
        return "accent"
    }

    // MARK: Optimization Status Banner (Ultra-Minimal Single-Line Progress / Result)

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

        case let .running(stepIndex, totalSteps, currentStep, _):
            let title = compact
                ? locale.text("优化中 (\(stepIndex)/\(totalSteps))", "Optimizing (\(stepIndex)/\(totalSteps))")
                : locale.text("正在优化（\(stepIndex)/\(totalSteps)）", "Optimizing (\(stepIndex)/\(totalSteps))")
            return [
                "type": "callout",
                "id": blockID,
                "title": title,
                "message": currentStep.localizedTitle(locale),
                "tone": "accent",
            ]

        case let .finished(summary, dismissed):
            guard !dismissed else { return nil }
            let allOK = summary.succeededSteps == summary.totalSteps
            let title = allOK
                ? locale.text("已完成优化", "Optimization Complete")
                : locale.text("优化完成（部分跳过）", "Optimized (Some Skipped)")
            let elapsed = String(format: "%.1fs", summary.durationSeconds)
            var parts: [String] = []
            if summary.reclaimedBytes >= 1024 {
                parts.append(locale.text(
                    "释放磁盘 \(formatBytes(summary.reclaimedBytes))",
                    "Freed \(formatBytes(summary.reclaimedBytes)) disk"
                ))
            }
            if summary.reclaimedMemoryBytes >= 1_048_576 {
                parts.append(locale.text(
                    "回收内存 \(formatBytes(summary.reclaimedMemoryBytes))",
                    "Reclaimed \(formatBytes(summary.reclaimedMemoryBytes)) RAM"
                ))
            } else if !summary.memoryPurgeAuthorized {
                parts.append(locale.text("内存回收未授权", "RAM purge cancelled"))
            }
            if parts.isEmpty {
                parts.append(locale.text(
                    "\(summary.succeededSteps)/\(summary.totalSteps) 项已刷新",
                    "\(summary.succeededSteps)/\(summary.totalSteps) tasks refreshed"
                ))
            }
            parts.append(elapsed)
            if !compact && summary.totalRuns > 1 {
                parts.append(locale.text("累计 \(summary.totalRuns) 次", "\(summary.totalRuns) runs"))
            }
            let message = parts.joined(separator: " · ")
            var block: [String: Any] = [
                "type": "callout",
                "id": blockID,
                "title": title,
                "message": message,
                "tone": allOK ? "success" : "warning",
            ]
            if !compact {
                block["action"] = [
                    "id": "optimize-dismiss",
                    "title": locale.text("关闭", "Dismiss"),
                    "style": "quiet",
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
        locale: MonitorLocale = .zhHans
    ) -> [String: Any] {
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

        // Block 1: 2x3 Core Bento Small-Card Grid (Network, CPU, GPU, Memory, Storage, Fan/Power)
        var netDetailParts = ["↑ \(formatRate(snapshot.network.txBytesPerSec, compact: true))"]
        if snapshot.network.proxy.enabled {
            netDetailParts.append(snapshot.network.proxy.isTunnel ? "VPN" : snapshot.network.proxy.kind)
        } else {
            netDetailParts.append(portName)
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

        let cpuTempStr = snapshot.sensors.cpuTempCelsius.map(formatTemp)
        let coresStr = locale.text("\(snapshot.cpu.logicalCores) 核", "\(snapshot.cpu.logicalCores) cores")
        let cpuDetail = cpuTempStr.map { "\($0) · \(coresStr)" }
            ?? String(format: "Load %.2f · %@", snapshot.cpu.load1, coresStr)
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
        let gpuVramStr = snapshot.gpu.inUseMemoryBytes.map { locale.text("显存 \(formatBytes($0))", "VRAM \(formatBytes($0))") }
        let gpuDetail = [gpuTempStr, gpuVramStr ?? snapshot.gpu.modelName].compactMap { $0 }.joined(separator: " · ")
        var popGPUCard: [String: Any] = [
            "id": "pm-gpu",
            "label": "GPU",
            "symbol": "cpu.fill",
            "value": gpuInt.map { "\($0)%" } ?? locale.text("空闲", "Idle"),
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
        let pressureStr = localizedPressure(snapshot.memory.pressureLevel, locale)
        let memDetail = snapshot.memory.swapUsedBytes > 0
            ? "\(formatBytes(snapshot.memory.usedBytes)) · Swap \(formatBytes(snapshot.memory.swapUsedBytes))"
            : "\(formatBytes(snapshot.memory.usedBytes)) / \(formatBytes(snapshot.memory.totalBytes))"
        let popMemCard: [String: Any] = [
            "id": "pm-mem",
            "label": locale.text("内存", "Memory"),
            "symbol": "memorychip",
            "badge": locale.text("压力\(pressureStr)", pressureStr),
            "badgeTone": memTone,
            "value": "\(memInt)%",
            "detail": memDetail,
            "progress": snapshot.memory.usedFraction,
            "tone": memTone,
        ]

        var metricItems: [[String: Any]] = [popNetCard, popCPUCard, popGPUCard, popMemCard]

        if let rootDisk = snapshot.disks.first {
            let ioText = (snapshot.diskIO.readBytesPerSec + snapshot.diskIO.writeBytesPerSec) >= 102_400
                ? locale.text(
                    "读 \(formatRate(snapshot.diskIO.readBytesPerSec, compact: true)) · 写 \(formatRate(snapshot.diskIO.writeBytesPerSec, compact: true))",
                    "R \(formatRate(snapshot.diskIO.readBytesPerSec, compact: true)) · W \(formatRate(snapshot.diskIO.writeBytesPerSec, compact: true))"
                )
                : locale.text(
                    "已用 \(Int((rootDisk.usedFraction * 100).rounded()))%",
                    "\(Int((rootDisk.usedFraction * 100).rounded()))% used"
                )
            metricItems.append([
                "id": "pm-disk",
                "label": locale.text("可用空间", "Free Space"),
                "symbol": "internaldrive",
                "badge": formatDiskBytes(rootDisk.totalBytes),
                "badgeTone": "neutral",
                "value": formatDiskBytes(rootDisk.availableBytes),
                "detail": ioText,
                "progress": rootDisk.usedFraction,
                "tone": diskTone(rootDisk),
            ])
        }

        metricItems.append(compactPowerOrFanMetricCard(snapshot: snapshot, locale: locale))

        blocks.append([
            "type": "metrics",
            "id": "pop-metrics",
            "style": "bento",
            "items": metricItems,
        ])

        // Block 2: Compact Single-Line Bluetooth Battery Strip
        let btWithBattery = snapshot.bluetoothDevices.filter { $0.batteryPercent != nil }
        let btDisplay = btWithBattery.isEmpty ? Array(snapshot.bluetoothDevices.prefix(3)) : Array(btWithBattery.prefix(4))
        if !btDisplay.isEmpty {
            let btRows: [[String: Any]] = btDisplay.map { dev in
                [
                    "id": "pbt-\(dev.name)",
                    "symbol": bluetoothSymbol(typeLabel: dev.typeLabel, name: dev.name),
                    "title": dev.name,
                    "badge": dev.batteryDetail ?? localizedBluetoothType(dev.typeLabel, locale),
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

        // Block 3: Top 5 App-Grouped Processes (compact single-line rows)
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
                "badge": isRunaway ? locale.text("持续高载", "High CPU") : secondaryValue,
                "badgeTone": isRunaway ? "critical" : (proc.cpuPercent >= 80 ? "warning" : "neutral"),
                "secondaryValue": secondaryValue,
                "value": primaryValue,
            ]
        }
        let procTitleBase = options.processSort == "memory"
            ? locale.text("高内存应用", "Top Memory Apps")
            : locale.text("高占用应用", "Top Apps")
        let procTitle = snapshot.zombieCount > 0
            ? locale.text("\(procTitleBase) · \(snapshot.zombieCount) 僵尸", "\(procTitleBase) · \(snapshot.zombieCount) zombie")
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
                        ? locale.text("按 CPU 排序", "Sort by CPU")
                        : locale.text("按内存排序", "Sort by Memory"),
                    "systemImage": "arrow.up.arrow.down",
                    "style": "quiet",
                ],
            ],
        ])

        return [
            "title": localizedPluginName(locale),
            "badge": cpuTempStr.map { "CPU \(cpuInt)% · \($0)" } ?? "CPU \(cpuInt)%",
            "badgeTone": loadTone(percent: snapshot.cpu.usagePercent),
            "blocks": blocks,
        ]
    }

    private static func compactPowerOrFanMetricCard(snapshot: MacSystemSnapshot, locale: MonitorLocale) -> [String: Any] {
        let p = snapshot.power
        let thermalStr = localizedThermal(snapshot.cpu.thermalState, locale)
        if p.hasBattery, let pct = p.batteryPercent {
            let batState = localizedBatteryState(p, locale)
            var details: [String] = []
            if let watts = p.systemPowerWatts {
                details.append(locale.text("整机 \(formatWatts(watts))", "Sys \(formatWatts(watts))"))
            }
            if let health = p.healthPercent {
                details.append(locale.text("健康 \(health)%", "Health \(health)%"))
            }
            if details.isEmpty { details.append(batState) }
            return [
                "id": "pm-power",
                "label": locale.text("本机电池", "Battery"),
                "symbol": p.isCharging ? "battery.100percent.bolt" : "battery.100",
                "badge": batState,
                "badgeTone": p.isCharging ? "accent" : batteryTone(percent: pct),
                "value": "\(pct)%",
                "detail": details.joined(separator: " · "),
                "progress": Double(pct) / 100.0,
                "tone": p.isCharging ? "accent" : batteryTone(percent: pct),
            ]
        }
        if let fan = snapshot.sensors.fans.first {
            var detailParts: [String] = []
            if let watts = p.systemPowerWatts {
                detailParts.append(locale.text("整机 \(formatWatts(watts))", "Sys \(formatWatts(watts))"))
            }
            detailParts.append(locale.text("转速 \(fan.speedPercent)%", "Speed \(fan.speedPercent)%"))
            var card: [String: Any] = [
                "id": "pm-fan-power",
                "label": locale.text("风扇与功耗", "Fan & Power"),
                "symbol": "fan",
                "badge": locale.text("转速 \(fan.speedPercent)%", "\(fan.speedPercent)%"),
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
            let netMode = snapshot.network.proxy.enabled
                ? (snapshot.network.proxy.isTunnel ? "VPN" : snapshot.network.proxy.kind)
                : locale.text("直连", "Direct")
            var card: [String: Any] = [
                "id": "pm-power",
                "label": locale.text("整机功耗", "System Power"),
                "symbol": "bolt.fill",
                "badge": locale.text("温控\(thermalStr)", thermalStr),
                "badgeTone": snapshot.cpu.thermalState.tone,
                "value": formatWatts(watts),
                "detail": locale.text("温控\(thermalStr) · \(netMode)", "Thermal \(thermalStr) · \(netMode)"),
                "tone": snapshot.cpu.thermalState == .nominal ? "accent" : snapshot.cpu.thermalState.tone,
            ]
            if snapshot.history.powerWatts.count >= 2 {
                card["sparkline"] = snapshot.history.powerWatts
            }
            return card
        }
        return [
            "id": "pm-net-proxy",
            "label": locale.text("网络代理", "Proxy"),
            "symbol": "globe",
            "value": snapshot.network.proxy.enabled
                ? (snapshot.network.proxy.isTunnel ? "VPN" : snapshot.network.proxy.kind)
                : locale.text("直连", "Direct"),
            "detail": snapshot.network.ipAddress ?? localizedNetworkPort(snapshot.network.interfaceDisplayName, locale),
            "tone": snapshot.network.proxy.enabled ? "accent" : "neutral",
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

        let cpuTempStr = snapshot.sensors.cpuTempCelsius.map(formatTemp)
        let coreDetail = [
            localizedTopology(snapshot.cpu, locale),
            cpuTempStr ?? String(format: "Load %.2f", snapshot.cpu.load1),
        ].joined(separator: " · ")
        let gpuDetailParts: [String] = [
            snapshot.sensors.gpuTempCelsius.map(formatTemp),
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
        let netDetail = "↑ \(formatRate(snapshot.network.txBytesPerSec)) · \(portName)"
        var netCard: [String: Any] = [
            "id": "m-net",
            "label": locale.text("实时网速", "Network"),
            "symbol": "network",
            "badge": portName,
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
            "label": locale.text("CPU 占用", "CPU Load"),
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
            "label": locale.text("GPU 占用", "GPU Load"),
            "symbol": "cpu.fill",
            "value": gpuInt.map { "\($0)%" } ?? locale.text("空闲", "Idle"),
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
        let pressureStr = localizedPressure(snapshot.memory.pressureLevel, locale)
        let memCard: [String: Any] = [
            "id": "m-mem",
            "label": locale.text("物理内存", "Memory"),
            "symbol": "memorychip",
            "badge": locale.text("压力\(pressureStr)", pressureStr),
            "badgeTone": memTone,
            "value": "\(formatBytes(snapshot.memory.usedBytes)) / \(formatBytes(snapshot.memory.totalBytes))",
            "detail": locale.text("占用 \(memInt)% · 压力\(pressureStr)", "\(memInt)% used · Pressure \(pressureStr)"),
            "progress": snapshot.memory.usedFraction,
            "tone": memTone,
        ]

        var primaryCards: [[String: Any]] = [netCard, cpuCard, gpuCard, memCard]

        if let rootDisk = snapshot.disks.first {
            var diskDetailParts: [String] = []
            if rootDisk.purgeableBytes > 0 {
                diskDetailParts.append(locale.text(
                    "可清除 \(formatDiskBytes(rootDisk.purgeableBytes))",
                    "Purgeable \(formatDiskBytes(rootDisk.purgeableBytes))"
                ))
            }
            if let smartLabel = localizedSmart(rootDisk.smartStatus, locale) {
                diskDetailParts.append(smartLabel)
            }
            if diskDetailParts.isEmpty {
                diskDetailParts.append(locale.text(
                    "共 \(formatDiskBytes(rootDisk.totalBytes))",
                    "Total \(formatDiskBytes(rootDisk.totalBytes))"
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
                "progress": rootDisk.usedFraction,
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
            "label": locale.text("应用与联动内存", "App & Wired Memory"),
            "symbol": "square.stack.3d.up",
            "value": formatBytes(appWiredBytes),
            "detail": locale.text(
                "应用 \(formatBytes(snapshot.memory.appBytes)) · 联动 \(formatBytes(snapshot.memory.wiredBytes))",
                "App \(formatBytes(snapshot.memory.appBytes)) · Wired \(formatBytes(snapshot.memory.wiredBytes))"
            ),
            "progress": min(1.0, Double(appWiredBytes) / totalMemDouble),
            "tone": "accent",
        ]

        let memCompressedCard: [String: Any] = [
            "id": "d-mem-comp",
            "label": locale.text("压缩与文件缓存", "Compressed & Cache"),
            "symbol": "archivebox",
            "value": formatBytes(snapshot.memory.compressedBytes),
            "detail": locale.text(
                "压缩 \(formatBytes(snapshot.memory.compressedBytes)) · 缓存 \(formatBytes(snapshot.memory.cachedBytes))",
                "Compressed \(formatBytes(snapshot.memory.compressedBytes)) · Cached \(formatBytes(snapshot.memory.cachedBytes))"
            ),
            "progress": min(1.0, Double(snapshot.memory.compressedBytes) / totalMemDouble),
            "tone": Double(snapshot.memory.compressedBytes) / totalMemDouble >= 0.35 ? "warning" : "neutral",
        ]

        let swapTone = snapshot.memory.swapUsedBytes >= 8 * 1_073_741_824 ? "warning" : "accent"
        let swapPct = Int((snapshot.memory.swapUsedFraction * 100).rounded())
        let swapCard: [String: Any] = [
            "id": "d-swap",
            "label": locale.text("虚拟内存 Swap", "Swap Memory"),
            "symbol": "arrow.left.arrow.right",
            "badge": snapshot.memory.swapTotalBytes > 0 ? "\(swapPct)%" : nil,
            "badgeTone": swapTone,
            "value": snapshot.memory.swapUsedBytes > 0 ? formatBytes(snapshot.memory.swapUsedBytes) : "0 MB",
            "detail": snapshot.memory.swapTotalBytes > 0
                ? locale.text("总量 \(formatBytes(snapshot.memory.swapTotalBytes)) · 占 \(swapPct)%", "Total \(formatBytes(snapshot.memory.swapTotalBytes)) · \(swapPct)%")
                : locale.text("未占用加密交换空间", "No swap allocated"),
            "progress": snapshot.memory.swapTotalBytes > 0 ? snapshot.memory.swapUsedFraction : 0,
            "tone": snapshot.memory.swapUsedBytes > 0 ? swapTone : "neutral",
        ].compactMapValues { $0 }

        let rootSmartLabel = snapshot.disks.first.flatMap { localizedSmart($0.smartStatus, locale) }
            ?? locale.text("内置卷", "Internal")
        var diskIOCard: [String: Any] = [
            "id": "d-disk-io",
            "label": locale.text("磁盘实时读写", "Disk I/O"),
            "symbol": "internaldrive",
            "badge": rootSmartLabel,
            "badgeTone": snapshot.disks.first?.smartStatus == .failing ? "critical" : "neutral",
            "value": locale.text("读 \(formatRate(snapshot.diskIO.readBytesPerSec))", "R \(formatRate(snapshot.diskIO.readBytesPerSec))"),
            "detail": locale.text(
                "写 \(formatRate(snapshot.diskIO.writeBytesPerSec)) · \(rootSmartLabel)",
                "W \(formatRate(snapshot.diskIO.writeBytesPerSec)) · \(rootSmartLabel)"
            ),
            "tone": "accent",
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
        proxyDetails.append(portName + (snapshot.network.ipAddress.map { " (\($0))" } ?? ""))
        let proxyCard: [String: Any] = [
            "id": "d-net-proxy",
            "label": locale.text("网络与代理", "Network & Proxy"),
            "symbol": "globe",
            "badge": portName,
            "badgeTone": "neutral",
            "value": proxyValue,
            "detail": proxyDetails.joined(separator: " · "),
            "tone": snapshot.network.proxy.enabled ? "accent" : "neutral",
        ]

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
                    "progress": disk.usedFraction,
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
                var detailParts: [String] = [btType]
                if let detail = dev.batteryDetail { detailParts.append(detail) }
                if let rssi = dev.rssi { detailParts.append("\(rssi) dBm") }
                var card: [String: Any] = [
                    "id": "bt-\(dev.name)",
                    "label": dev.name,
                    "symbol": bluetoothSymbol(typeLabel: dev.typeLabel, name: dev.name),
                    "badge": btType,
                    "badgeTone": "neutral",
                    "value": dev.batteryPercent.map { "\($0)%" } ?? locale.text("已连接", "Connected"),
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
                "title": locale.text("已连接蓝牙外设", "Bluetooth Devices"),
                "style": "bento",
                "items": btCards,
            ])
        }

        // Block 6: Compact App-Grouped High-Usage Processes List
        let runawayByPID = Dictionary(uniqueKeysWithValues: snapshot.processAlerts.map { ($0.pid, $0) })
        var procRows: [[String: Any]] = snapshot.topProcesses.prefix(6).map { proc in
            let runaway = runawayByPID[proc.pid]
            let tone = runaway != nil ? "critical" : (proc.cpuPercent >= 100 ? "critical" : (proc.cpuPercent >= 50 ? "warning" : "accent"))
            let cpuStr = String(format: "%.1f%%", proc.cpuPercent)
            let memStr = formatBytes(proc.rssBytes)
            let secondaryValue = options.processSort == "memory" ? cpuStr : memStr
            let primaryValue = options.processSort == "memory" ? memStr : cpuStr
            let countTag = proc.processCount > 1
                ? locale.text(" · \(proc.processCount) 个进程", " · \(proc.processCount) procs")
                : " · PID \(proc.pid)"
            let badgeText: String = if let alert = runaway {
                locale.text("持续高载 \(alert.sustainedSeconds)s", "High \(alert.sustainedSeconds)s")
            } else if options.processSort == "memory" {
                String(format: "%.0f%% CPU", proc.cpuPercent)
            } else {
                memStr
            }
            return [
                "id": "proc-\(proc.name)-\(proc.pid)",
                "title": proc.name,
                "subtitle": locale.text(
                    String(format: "CPU %.1f%% · 内存 %@ (%.1f%%)%@", proc.cpuPercent, memStr, proc.memoryPercent, countTag),
                    String(format: "CPU %.1f%% · RAM %@ (%.1f%%)%@", proc.cpuPercent, memStr, proc.memoryPercent, countTag)
                ),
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
                "title": locale.text("僵尸进程（Zombie）", "Zombie Processes"),
                "subtitle": parentsText.isEmpty
                    ? locale.text("存在未回收子进程", "Unreaped child processes")
                    : locale.text("父进程：\(parentsText)", "Parent: \(parentsText)"),
                "value": locale.text("\(snapshot.zombieCount) 个", "\(snapshot.zombieCount)"),
                "badge": locale.text("Z 状态", "State Z"),
                "badgeTone": snapshot.zombieCount >= 5 ? "warning" : "neutral",
            ])
        }

        let procTitleBase = options.processSort == "memory"
            ? locale.text("高占用应用（按内存排序）", "Top Apps (by Memory)")
            : locale.text("高占用应用（按 CPU 排序）", "Top Apps (by CPU)")
        let procTitle = snapshot.zombieCount > 0
            ? locale.text("\(procTitleBase) · \(snapshot.zombieCount) 个僵尸进程", "\(procTitleBase) · \(snapshot.zombieCount) zombies")
            : procTitleBase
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
            subtitleParts.append(locale.text(
                "已运行 \(localizedUptime(snapshot.hardware.uptimeSeconds, locale))",
                "Up \(localizedUptime(snapshot.hardware.uptimeSeconds, locale))"
            ))
        }
        subtitleParts.append(locale.text("每 \(Int(options.refreshSeconds)) 秒", "Every \(Int(options.refreshSeconds))s"))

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
                        ? locale.text("按 CPU 排序", "Sort by CPU")
                        : locale.text("按内存排序", "Sort by Memory"),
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
                ? locale.text("转速 \(fan.speedPercent)% · 上限 \(formatRPM(fan.maxRPM)) RPM", "Speed \(fan.speedPercent)% · Max \(formatRPM(fan.maxRPM)) RPM")
                : locale.text("由系统自动调节", "Auto controlled")
            return [
                "id": "m-fan",
                "label": locale.text("风扇转速", "Fan Speed"),
                "symbol": "fan",
                "badge": locale.text("转速 \(fan.speedPercent)%", "\(fan.speedPercent)%"),
                "badgeTone": fan.speedPercent >= 75 ? "warning" : "neutral",
                "value": "\(formatRPM(fan.actualRPM)) RPM",
                "detail": detail,
                "progress": fan.speedFraction,
                "tone": fan.speedPercent >= 75 ? "warning" : "accent",
            ]
        }
        return powerOrBluetoothSummaryCard(snapshot: snapshot, locale: locale)
    }

    private static func secondaryPowerOrThermalCard(snapshot: MacSystemSnapshot, locale: MonitorLocale) -> [String: Any] {
        let p = snapshot.power
        let thermalStr = localizedThermal(snapshot.cpu.thermalState, locale)
        if p.hasBattery {
            var details: [String] = []
            if let cycles = p.cycleCount {
                details.append(locale.text("循环 \(cycles) 次", "\(cycles) cycles"))
            }
            if let temp = p.batteryTempCelsius {
                details.append(String(format: "%.1f℃", temp))
            }
            if let fan = snapshot.sensors.fans.first {
                details.append(locale.text("风扇 \(formatRPM(fan.actualRPM)) RPM", "Fan \(formatRPM(fan.actualRPM)) RPM"))
            }
            if let adapter = p.adapterWatts {
                details.append(locale.text(String(format: "适配器 %.0fW", adapter), String(format: "Adapter %.0fW", adapter)))
            }
            var card: [String: Any] = [
                "id": "d-battery-health",
                "label": locale.text("电池健康与散热", "Battery & Thermals"),
                "symbol": "battery.100",
                "badge": locale.text("温控\(thermalStr)", thermalStr),
                "badgeTone": snapshot.cpu.thermalState.tone,
                "value": p.healthPercent.map { locale.text("健康 \($0)%", "Health \($0)%") }
                    ?? (p.condition ?? locale.text("温控\(thermalStr)", "Thermal \(thermalStr)")),
                "detail": details.isEmpty ? locale.text("温控\(thermalStr)", "Thermal \(thermalStr)") : details.joined(separator: " · "),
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
                "label": locale.text("整机功耗与温控", "Power & Thermals"),
                "symbol": "bolt.fill",
                "badge": locale.text("温控\(thermalStr)", thermalStr),
                "badgeTone": snapshot.cpu.thermalState.tone,
                "value": formatWatts(watts),
                "detail": locale.text(
                    String(format: "Load %.2f / %.2f / %.2f · 温控%@", snapshot.cpu.load1, snapshot.cpu.load5, snapshot.cpu.load15, thermalStr),
                    String(format: "Load %.2f / %.2f / %.2f · %@", snapshot.cpu.load1, snapshot.cpu.load5, snapshot.cpu.load15, thermalStr)
                ),
                "tone": snapshot.cpu.thermalState == .nominal ? "accent" : snapshot.cpu.thermalState.tone,
            ]
            if snapshot.history.powerWatts.count >= 2 {
                card["sparkline"] = snapshot.history.powerWatts
            }
            return card
        }
        return [
            "id": "d-thermal-load",
            "label": locale.text("温控与系统负载", "Thermals & Load"),
            "symbol": "thermometer.medium",
            "badge": locale.text("温控\(thermalStr)", thermalStr),
            "badgeTone": snapshot.cpu.thermalState.tone,
            "value": locale.text("温控\(thermalStr)", thermalStr),
            "detail": String(
                format: "Load %.2f / %.2f / %.2f · %@",
                snapshot.cpu.load1,
                snapshot.cpu.load5,
                snapshot.cpu.load15,
                localizedUptime(snapshot.hardware.uptimeSeconds, locale)
            ),
            "tone": snapshot.cpu.thermalState.tone,
        ]
    }

    private static func powerOrBluetoothSummaryCard(snapshot: MacSystemSnapshot, locale: MonitorLocale) -> [String: Any] {
        let p = snapshot.power
        let thermalStr = localizedThermal(snapshot.cpu.thermalState, locale)
        if p.hasBattery, let pct = p.batteryPercent {
            let batState = localizedBatteryState(p, locale)
            var details: [String] = [batState]
            if let watts = p.systemPowerWatts {
                details.append(locale.text("整机 \(formatWatts(watts))", "Sys \(formatWatts(watts))"))
            }
            if let rem = p.timeRemainingMinutes {
                let dur = localizedDurationMinutes(rem, locale)
                details.append(p.isCharging
                    ? locale.text("\(dur)充满", "\(dur) to full")
                    : locale.text("余\(dur)", "\(dur) left"))
            }
            return [
                "id": "m-power",
                "label": locale.text("本机电池", "Battery"),
                "symbol": p.isCharging ? "battery.100percent.bolt" : "battery.100",
                "badge": batState,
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
                "label": locale.text("整机功耗", "System Power"),
                "symbol": "bolt.fill",
                "badge": locale.text("温控\(thermalStr)", thermalStr),
                "badgeTone": snapshot.cpu.thermalState.tone,
                "value": formatWatts(watts),
                "detail": locale.text("整机实时功耗 · 温控\(thermalStr)", "System draw · Thermal \(thermalStr)"),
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
