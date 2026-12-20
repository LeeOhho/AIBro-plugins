import Foundation

// MARK: - Plugin Options & Native Declarative Document Builder

public struct MonitorOptions: Sendable, Equatable {
    public var menuBarMetric: String = "network" // network | cpu | cpu_gpu | disk | power | bluetooth
    public var refreshSeconds: Double = 3.0
    public var processSort: String = "cpu" // cpu | memory
    public var runawayProcessAlert: Bool = true
    public var lowBatteryAlert: Bool = true
    public var lowDiskAlert: Bool = true
    public var silentAutoUpdate: Bool = false
    public var autopilotEnabled: Bool = true
    public var updateCheckHours: Double = 6.0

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
        if let v = raw["silentAutoUpdate"] as? Bool { silentAutoUpdate = v }
        if let v = raw["autopilotEnabled"] as? Bool { autopilotEnabled = v }
        if let v = raw["updateCheckHours"] as? String, let hrs = Double(v) {
            updateCheckHours = min(72, max(1, hrs))
        } else if let v = raw["updateCheckHours"] as? NSNumber {
            updateCheckHours = min(72, max(1, v.doubleValue))
        }
    }
}

public enum MacMonitorPresenter {
    public static let pluginID = "com.aibro.plugin.mac-monitor"
    public static let pluginName = "AI 环境"
    public static let pluginVersion = "2.9.1"

    internal static func formatISO8601(_ date: Date) -> String {
        date.formatted(.iso8601)
    }

    /// Conservative horizontal width estimate (pt) matching AI Bro Host's `AIBroButtonStyle` / `PluginDeclarativeActionBar`
    /// so layout tests deterministically guard against multi-line button wrapping in 380pt popovers (336pt safe)
    /// and 758pt min-width main windows (514pt safe).
    public static func estimatedActionBarWidth(items: [[String: Any]], compact: Bool) -> Double {
        guard !items.isEmpty else { return 0 }
        let hasSlidingPrimary = items.filter { ($0["style"] as? String) == "primary" }.count == 1 && items.count >= 2
        let charWidthCJK: Double = (compact && hasSlidingPrimary) ? 12.0 : 13.0
        let charWidthASCII: Double = (compact && hasSlidingPrimary) ? 7.0 : 7.5
        let horizPad: Double = compact ? 16.0 : 20.0
        let iconAllowance: Double = (compact && hasSlidingPrimary) ? 19.0 : 20.0
        let interItemGap: Double = 6.0

        var total: Double = 0
        for (idx, item) in items.enumerated() {
            let title = item["title"] as? String ?? ""
            let hasIcon = !((item["systemImage"] as? String) ?? "").isEmpty
            let textW = title.unicodeScalars.reduce(0.0) { acc, scalar in
                acc + (scalar.isASCII ? charWidthASCII : charWidthCJK)
            }
            total += horizPad + (hasIcon ? iconAllowance : 0) + textW
            if idx > 0 { total += interItemGap }
        }
        return total
    }

    // MARK: Formatting & Localization Helpers

    public static func localizedPluginName(_ locale: MonitorLocale) -> String {
        locale.text("AI 环境", "AI Environment")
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
        return bytes == 0 ? "0 MB" : "\(bytes) B"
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

    /// Splits a space-delimited formatted value (e.g. `"14.8 MB/s"`) into `(value, unit)` so Host v2.0.0+
    /// applies optical value/unit baseline alignment and smooth `.numericText()` rolling on the numeric part.
    public static func splitFormattedValue(_ formatted: String) -> (value: String, unit: String) {
        if let spaceIdx = formatted.lastIndex(of: " ") {
            let suffix = String(formatted[formatted.index(after: spaceIdx)...])
            if !suffix.isEmpty && suffix.count <= 12 {
                return (formatted, suffix)
            }
        }
        return (formatted, "")
    }

    public static func formatRateWithUnit(_ bytesPerSec: Double) -> (value: String, unit: String) {
        splitFormattedValue(formatRate(bytesPerSec, compact: false))
    }

    public static func formatBytesWithUnit(_ bytes: UInt64) -> (value: String, unit: String) {
        splitFormattedValue(formatBytes(bytes))
    }

    public static func formatDiskBytesWithUnit(_ bytes: UInt64) -> (value: String, unit: String) {
        splitFormattedValue(formatDiskBytes(bytes))
    }

    public static func formatWattsWithUnit(_ watts: Double) -> (value: String, unit: String) {
        splitFormattedValue(formatWatts(watts))
    }

    public static func batterySymbol(percent: Int, isCharging: Bool) -> String {
        if isCharging { return "battery.100percent.bolt" }
        if percent >= 85 { return "battery.100" }
        if percent >= 60 { return "battery.75" }
        if percent >= 35 { return "battery.50" }
        if percent >= 15 { return "battery.25" }
        return "battery.0"
    }

    /// Maps top app/process names to crisp monochrome SF Symbols (macOS 14+ built-in symbols only).
    public static func processSymbol(for appName: String) -> String {
        let lower = appName.lowercased()
        // Exact names precede "code" and system-process fallbacks.
        switch lower {
        case "windowserver": return "display"
        case "xcode": return "chevron.left.forwardslash.chevron.right"
        case "codex": return "terminal"
        case "finder": return "folder"
        default: break
        }
        if lower.contains("cursor") || lower.contains("antigravity") || lower.contains("windsurf")
            || lower.contains("zed") || lower.contains("xcode") || lower.contains("code")
            || lower.contains("idea") || lower.contains("pycharm") || lower.contains("webstorm")
            || lower.contains("goland") || lower.contains("codex") || lower.contains("claude")
            || lower.contains("chatgpt") || lower.contains("ollama") || lower.contains("lm studio") {
            return "sparkles"
        }
        if lower.contains("chrome") || lower.contains("safari") || lower.contains("firefox")
            || lower.contains("arc") || lower.contains("brave") || lower.contains("edge")
            || lower.contains("ego") || lower.contains("dia") || lower.contains("comet")
            || lower.contains("atlas") || lower.contains("opera") {
            return "globe"
        }
        if lower.contains("terminal") || lower.contains("iterm") || lower.contains("warp")
            || lower.contains("ghostty") || lower.contains("kitty") || lower.contains("alacritty")
            || lower.contains("wezterm") || lower.contains("tmux") || lower.contains("zsh")
            || lower.contains("python") || lower.contains("node") || lower.contains("swift")
            || lower.contains("cargo") || lower.contains("docker") || lower.contains("orbstack") {
            return "terminal"
        }
        if lower.contains("windowserver") || lower.contains("kernel") || lower.contains("mds")
            || lower.contains("spotlight") || lower.contains("coreaudio") || lower.contains("finder") {
            return "gearshape"
        }
        if lower.contains("wechat") || lower.contains("slack") || lower.contains("discord")
            || lower.contains("feishu") || lower.contains("lark") || lower.contains("telegram")
            || lower.contains("mail") || lower.contains("messages") {
            return "bubble.left"
        }
        return "app"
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
        if power.isPluggedInDraining { return locale.text("耗电中", "Draining") }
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

    /// Concise proxy tag that preserves port visibility while leaving room for LAN IP co-display
    /// (e.g. `127.0.0.1:7897` -> `SOCKS :7897`, `utun4` -> `VPN`).
    public static func localizedProxyCompact(_ proxy: ProxySnapshot, _ locale: MonitorLocale) -> String {
        guard proxy.enabled else { return locale.text("直连", "Direct") }
        if proxy.isTunnel {
            return "VPN"
        }
        let host = proxy.host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty else { return proxy.kind }
        for loopbackPrefix in ["127.0.0.1:", "localhost:", "[::1]:", "0.0.0.0:"] {
            if host.lowercased().hasPrefix(loopbackPrefix) {
                let port = String(host.dropFirst(loopbackPrefix.count))
                if !port.isEmpty {
                    return "\(proxy.kind) :\(port)"
                }
            }
        }
        return "\(proxy.kind) \(host)"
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
        return "neutral"
    }

    /// 网络吞吐天生跨 3 个数量级（KB/s ↔ MB/s）。宿主的示波线是按传入值线性归一化的，
    /// 直接把字节速率丢进去，闲时几十 KB 的抖动会被 MB 级尖峰压成一条贴轴直线，
    /// 整个读数区看起来像一个空块。这里做 log1p 压缩：始终保留可见基线与尖峰的对比。
    public static func logScaledSparkline(_ values: [Double], window: Int = 40) -> [Double] {
        let recent = values.suffix(window).map { max(0, $0) }
        guard recent.count >= 2 else { return [] }
        let compressed = recent.map { log1p($0) }
        guard let peak = compressed.max(), peak > 0 else { return Array(repeating: 0, count: recent.count) }
        return compressed.map { $0 / peak }
    }

    /// Truncates a label by visual column width (ASCII = 1 unit, CJK/wide = 2 units) so narrow badges
    /// in 380pt popovers never crush the card title on the left.
    public static func truncateDisplayWidth(_ text: String, maxUnits: Int) -> String {
        guard maxUnits > 0 else { return "" }
        var totalUnits = 0
        for ch in text {
            totalUnits += ch.unicodeScalars.allSatisfy(\.isASCII) ? 1 : 2
        }
        guard totalUnits > maxUnits else { return text }
        var used = 0
        var out = ""
        for ch in text {
            let w = ch.unicodeScalars.allSatisfy(\.isASCII) ? 1 : 2
            if used + w > maxUnits { break }
            out.append(ch)
            used += w
        }
        return "\(out)…"
    }

    /// Passes through already-normalized (`0...1`) shared-scale log traces from `SystemCollectors` without
    /// re-stretching idle noise to `1.0`; if raw unnormalized byte rates (`> 1.0`) are passed directly,
    /// applies `logScaledSparkline`.
    public static func networkSparklineTrace(_ values: [Double], window: Int = 40) -> [Double] {
        let recent = values.suffix(window).map { $0.isFinite ? max(0, $0) : 0 }
        guard recent.count >= 2 else { return [] }
        if (recent.max() ?? 0) > 1.0001 {
            return logScaledSparkline(recent, window: window)
        }
        return recent.map { min(1.0, max(0.0, $0)) }
    }

    public static func batteryTone(percent: Int) -> String {
        if percent <= 15 { return "critical" }
        if percent <= 30 { return "warning" }
        return "neutral"
    }

    public static func diskTone(_ disk: DiskSnapshot) -> String {
        if disk.smartStatus == .failing || disk.isCriticalLowSpace { return "critical" }
        if disk.isWarningLowSpace { return "warning" }
        return "neutral"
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

        if snapshot.doctor.systemProxyPortDead, let deadPort = snapshot.doctor.systemProxyPort {
            return ActiveAlert(
                id: "alert-dead-proxy",
                title: locale.text("本地代理端口已离线", "Local Proxy Port Offline"),
                message: locale.text(
                    "系统代理指向 127.0.0.1:\(deadPort)，但当前无进程监听，AI 工具将无法联网。",
                    "System proxy points to 127.0.0.1:\(deadPort) with no listener; AI requests will fail."
                ),
                tone: "critical",
                badgeText: locale.text("断流", "Proxy"),
                dedupeKey: "dead-proxy-\(deadPort)",
                cooldownSeconds: 900
            )
        }

        if options.lowBatteryAlert, snapshot.power.isPluggedInDraining {
            let drainWatts = snapshot.power.pluggedInDrainWatts.map { formatWatts($0) }
            let drainPhrase = drainWatts.map { locale.text("（电池净耗 \($0)）", " (net -\($0) from battery)") } ?? ""
            return ActiveAlert(
                id: "alert-power-drain",
                title: locale.text("插电仍在使用电池", "Battery Draining on AC"),
                message: locale.text(
                    "当前整机功耗高于充电器输出\(drainPhrase)，建议换用更高功率电源适配器。",
                    "System draw exceeds adapter output\(drainPhrase); consider a higher-wattage charger."
                ),
                tone: "warning",
                badgeText: locale.text("耗电", "Drain"),
                dedupeKey: "power-drain",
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

}
