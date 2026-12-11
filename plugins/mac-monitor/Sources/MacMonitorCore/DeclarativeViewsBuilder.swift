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
    public static let pluginVersion = "2.2.10"

    private static func formatISO8601(_ date: Date) -> String {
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

    // MARK: Optimization Live Compact Status Row (Left Icon + Right Active Operation — Zero Progress Bar Line)

    public static func optimizationCalloutBlock(
        state: OptimizationUIState,
        now: Date,
        compact: Bool,
        locale: MonitorLocale
    ) -> [String: Any]? {
        guard state.shouldShowBanner(now: now, compact: compact) else { return nil }
        let blockID = compact ? "pop-opt-status" : "opt-status"

        func cooldownNoticeBlock(_ notice: OptimizationCooldownNotice) -> [String: Any] {
            [
                "type": "callout",
                "id": blockID,
                "title": locale.text("刚刚已完成优化", "Recently Optimized"),
                "message": locale.text(
                    "请 \(notice.remainingSeconds) 秒后再试，避免重复扫盘。",
                    "Retry in \(notice.remainingSeconds)s to avoid redundant scans."
                ),
                "tone": "neutral",
            ]
        }

        switch state.phase {
        case .idle:
            if let notice = state.activeCooldownNotice(now: now) {
                return cooldownNoticeBlock(notice)
            }
            return nil

        case let .running(stepIndex, totalSteps, currentStep, _, reclaimedBytesSoFar, removedItemsSoFar, _):
            let opTitle = currentStep.localizedTitle(locale)
            let rightValue: String = if reclaimedBytesSoFar >= 1_024 {
                locale.text("已释放 \(formatBytes(reclaimedBytesSoFar))", "Freed \(formatBytes(reclaimedBytesSoFar))")
            } else {
                "\(stepIndex)/\(totalSteps)"
            }
            var row: [String: Any] = [
                "id": "\(blockID)-row",
                "symbol": "arrow.triangle.2.circlepath",
                "state": "running",
                "title": opTitle,
                "value": rightValue,
                "badge": locale.text("优化中", "Running"),
                "badgeTone": "accent",
            ]
            if !compact {
                let countPart = removedItemsSoFar > 0
                    ? locale.text(" · 已清理 \(removedItemsSoFar) 项", " · \(removedItemsSoFar) items")
                    : ""
                row["subtitle"] = locale.text(
                    "步骤 \(stepIndex)/\(totalSteps)\(countPart)",
                    "Step \(stepIndex)/\(totalSteps)\(countPart)"
                )
            }
            return [
                "type": "list",
                "id": blockID,
                "layout": "compact",
                "rows": [row],
            ]

        case let .finished(summary, dismissed):
            let ttl: TimeInterval = compact ? 10.0 : 25.0
            let age = now.timeIntervalSince(summary.completedAt)
            let finishedVisible = !dismissed && age >= -1.0 && age <= ttl
            guard finishedVisible else {
                if let notice = state.activeCooldownNotice(now: now) {
                    return cooldownNoticeBlock(notice)
                }
                return nil
            }

            let allOK = summary.succeededSteps == summary.totalSteps
            let hasFreed = summary.reclaimedBytes >= 1_024
            let hasRemoved = summary.removedItems > 0

            let title: String = if hasFreed {
                locale.text(
                    "优化完成 · 已释放 \(formatBytes(summary.reclaimedBytes))",
                    "Optimized · Freed \(formatBytes(summary.reclaimedBytes))"
                )
            } else if hasRemoved {
                locale.text(
                    "优化完成 · 清理 \(summary.removedItems) 项",
                    "Optimized · Cleaned \(summary.removedItems) items"
                )
            } else if summary.skippedRunningApps > 0 {
                locale.text("暂无可安全清理项", "Nothing Safe to Free")
            } else {
                locale.text("当前环境已很干净", "Already Clean")
            }

            let elapsed = String(format: "%.1fs", summary.durationSeconds)
            let categoryParts: [String] = summary.breakdowns
                .filter { $0.reclaimedBytes >= 1_024 }
                .sorted { $0.reclaimedBytes > $1.reclaimedBytes }
                .prefix(compact ? 2 : 3)
                .map { "\($0.kind.localizedShortCategory(locale)) \(formatBytes($0.reclaimedBytes))" }

            var subParts: [String] = []
            if !categoryParts.isEmpty {
                subParts.append(contentsOf: categoryParts)
                if summary.skippedRunningApps > 0 {
                    subParts.append(locale.text(
                        "跳过 \(summary.skippedRunningApps) 个运行中应用",
                        "\(summary.skippedRunningApps) running skipped"
                    ))
                }
            } else if hasRemoved {
                subParts.append(locale.text(
                    "清理 \(summary.removedItems) 项过期缓存与日志",
                    "Cleaned \(summary.removedItems) stale cache & log items"
                ))
                if summary.skippedRunningApps > 0 {
                    subParts.append(locale.text(
                        "跳过 \(summary.skippedRunningApps) 个运行中应用",
                        "\(summary.skippedRunningApps) running skipped"
                    ))
                }
            } else if summary.skippedRunningApps > 0 {
                if compact {
                    subParts.append(locale.text(
                        "已跳过 \(summary.skippedRunningApps) 个运行中应用，退出后再试",
                        "Skipped \(summary.skippedRunningApps) running apps"
                    ))
                } else {
                    let topNames = summary.skippedRunningAppNames.prefix(3).joined(separator: locale.text("、", ", "))
                    let more = summary.skippedRunningApps > 3 ? locale.text(" 等", "…") : ""
                    let namePart = topNames.isEmpty ? "" : locale.text("（\(topNames)\(more)）", " (\(topNames)\(more))")
                    subParts.append(locale.text(
                        "已保护 \(summary.skippedRunningApps) 个运行中应用\(namePart)，退出后再优化可释放更多",
                        "Protected \(summary.skippedRunningApps) running apps\(namePart) — quit them to free more"
                    ))
                }
            } else if summary.didCompactLaunchServices {
                subParts.append(locale.text(
                    "无过期缓存或残片 · 已整理关联库",
                    "No stale caches · Compacted LaunchServices"
                ))
            } else {
                subParts.append(locale.text(
                    "无过期缓存、AI 残片或陈旧日志",
                    "No stale caches, AI partials, or old logs"
                ))
            }
            subParts.append(elapsed)
            if !compact && hasFreed && summary.totalRuns > 1 && summary.lifetimeReclaimedBytes >= 1_048_576 {
                subParts.append(locale.text(
                    "累计 \(formatBytes(summary.lifetimeReclaimedBytes))",
                    "Total \(formatBytes(summary.lifetimeReclaimedBytes))"
                ))
            }

            var row: [String: Any] = [
                "id": "\(blockID)-row",
                "symbol": allOK ? "checkmark.circle" : "exclamationmark.triangle",
                "title": title,
                "subtitle": subParts.joined(separator: " · "),
                "badge": allOK ? locale.text("完成", "Done") : locale.text("部分跳过", "Partial"),
                "badgeTone": allOK ? "success" : "warning",
            ]
            if allOK {
                row["state"] = "done"
            }
            if !compact {
                row["action"] = [
                    "id": "optimize-dismiss",
                    "title": locale.text("完成", "Done"),
                    "style": "quiet",
                ]
            }
            return [
                "type": "list",
                "id": blockID,
                "layout": "compact",
                "rows": [row],
            ]
        }
    }

    // MARK: Tier-2 AI Storage Governance Section (User-Decided Cleanup with Trash Default + Finder Reveal)

    public static func aiStorageGovernanceBlocks(
        state: AIStorageGovernanceUIState,
        expanded: Bool,
        supportsFormAction: Bool,
        supportsWashRows: Bool = false,
        locale: MonitorLocale,
        now: Date
    ) -> [[String: Any]] {
        var blocks: [[String: Any]] = []

        if let notice = state.activeNotice(now: now) {
            blocks.append([
                "type": "callout",
                "id": "page-ai-storage-notice",
                "title": locale.text(notice.titleZh, notice.titleEn),
                "message": locale.text(notice.messageZh, notice.messageEn),
                "tone": notice.tone,
                "action": [
                    "id": "ai-storage-dismiss",
                    "title": locale.text("知道了", "Dismiss"),
                    "style": "quiet",
                ],
            ])
        }

        guard !state.items.isEmpty else {
            return blocks
        }

        let allCleanable = state.items.filter { $0.actionMode != .revealOnly }
        let allAdvisory = state.items.filter { $0.actionMode == .revealOnly }
        let useTreeGrouping = !allCleanable.isEmpty && !allAdvisory.isEmpty

        let visibleItems: [AIStorageGovernanceItem]
        if expanded {
            visibleItems = Array(state.items.prefix(20))
        } else if useTreeGrouping && state.items.count > 5 {
            var top = Array(state.items.prefix(5))
            // Guarantee both groups remain visible even when collapsed if top-5 happens to be single-category.
            if !top.contains(where: { $0.actionMode != .revealOnly }), let firstClean = allCleanable.first {
                top[top.count - 1] = firstClean
            } else if !top.contains(where: { $0.actionMode == .revealOnly }), let firstAdv = allAdvisory.first {
                top[top.count - 1] = firstAdv
            }
            visibleItems = top
        } else {
            visibleItems = Array(state.items.prefix(5))
        }
        let totalReferenceBytes = max(UInt64(1), state.totalBytes)

        func makeStorageRow(_ item: AIStorageGovernanceItem, indentLevel: Int) -> [String: Any] {
            let isCleaning = state.isCleaningItemID == item.id
            let share = min(1.0, max(0.04, Double(item.bytes) / Double(totalReferenceBytes)))
            var row: [String: Any] = [
                "id": "ai-storage-\(item.id)",
                "symbol": isCleaning ? "arrow.triangle.2.circlepath" : item.symbol,
                "title": item.localizedTitle(locale),
                "subtitle": item.localizedDetail(locale),
                "value": formatBytes(item.bytes),
                "progress": TelemetryAlgorithms.quantizeNumberForJSON(share, decimals: 3),
                "visual": ["form": supportsWashRows ? "wash" : "track"],
            ]
            if indentLevel > 0 {
                row["indentLevel"] = indentLevel
            }
            if isCleaning {
                row["state"] = "running"
                row["badge"] = locale.text("处理中", "Cleaning")
                row["badgeTone"] = "accent"
            } else if item.bytes >= 1_073_741_824 {
                row["badge"] = locale.text("超大", "Large")
                row["badgeTone"] = "warning"
            }

            if !isCleaning {
                switch item.actionMode {
                case .revealOnly:
                    row["action"] = [
                        "id": "ai-storage-reveal::\(item.id)",
                        "title": locale.text("访达", "Reveal"),
                        "style": "quiet",
                    ]

                case .cleanableWithAgeFilter, .cleanableWhole:
                    var action: [String: Any] = [
                        "id": "ai-storage-clean::\(item.id)",
                        "title": locale.text("清理", "Clean"),
                        "style": "secondary",
                    ]
                    if supportsFormAction {
                        action["form"] = aiStorageCleanupFormSpec(for: item, locale: locale)
                    }
                    row["action"] = action
                }
            }
            return row
        }

        let cleanableItems = visibleItems.filter { $0.actionMode != .revealOnly }
        let advisoryItems = visibleItems.filter { $0.actionMode == .revealOnly }

        var rows: [[String: Any]] = []
        if useTreeGrouping {
            let allCleanableBytes = allCleanable.reduce(UInt64(0)) { $0 + $1.bytes }
            let cleanCountLabel = cleanableItems.count < allCleanable.count
                ? locale.text("显示 \(cleanableItems.count)/\(allCleanable.count) 项", "\(cleanableItems.count)/\(allCleanable.count) shown")
                : locale.text("\(allCleanable.count) 项", "\(allCleanable.count) items")
            rows.append([
                "id": "ai-storage-group-cleanable",
                "symbol": "trash",
                "title": locale.text("可安全清理（默认废纸篓）", "Safe to Clean (Trash Default)"),
                "secondaryValue": cleanCountLabel,
                "value": formatBytes(allCleanableBytes),
                "indentLevel": 0,
                "visual": ["form": "readout"],
            ])
            rows.append(contentsOf: cleanableItems.map { makeStorageRow($0, indentLevel: 1) })

            let allAdvisoryBytes = allAdvisory.reduce(UInt64(0)) { $0 + $1.bytes }
            let advisoryCountLabel = advisoryItems.count < allAdvisory.count
                ? locale.text("显示 \(advisoryItems.count)/\(allAdvisory.count) 项", "\(advisoryItems.count)/\(allAdvisory.count) shown")
                : locale.text("\(allAdvisory.count) 项", "\(allAdvisory.count) items")
            rows.append([
                "id": "ai-storage-group-advisory",
                "symbol": "exclamationmark.triangle",
                "title": locale.text("只读大库预警", "Read-Only Advisories"),
                "secondaryValue": advisoryCountLabel,
                "value": formatBytes(allAdvisoryBytes),
                "indentLevel": 0,
                "visual": ["form": "readout"],
            ])
            rows.append(contentsOf: advisoryItems.map { makeStorageRow($0, indentLevel: 1) })
        } else {
            rows = visibleItems.map { makeStorageRow($0, indentLevel: 0) }
        }

        let hasOverflow = state.items.count > 5
        if hasOverflow {
            let remaining = max(0, state.items.count - visibleItems.count)
            rows.append([
                "id": "ai-storage-toggle-expand",
                "symbol": expanded ? "chevron.up" : "chevron.down",
                "title": expanded
                    ? locale.text("已显示全部 \(visibleItems.count) 项占用", "Showing all \(visibleItems.count) items")
                    : locale.text("其余 \(remaining) 项 AI 空间占用（共 \(state.items.count) 项）", "\(remaining) more items (\(state.items.count) total)"),
                "indentLevel": 0,
                "visual": ["form": "readout"],
                "action": [
                    "id": "toggle-ai-storage-expand",
                    "title": expanded ? locale.text("收起", "Collapse") : locale.text("展开全部", "Show All"),
                    "style": "quiet",
                ],
            ])
        }

        let sectionTitle = locale.text(
            "AI 空间治理 · 共 \(formatBytes(state.totalBytes))（由你决定）",
            "AI Storage · \(formatBytes(state.totalBytes)) (Review)"
        )
        blocks.append([
            "type": "list",
            "id": "page-ai-storage",
            "title": sectionTitle,
            "layout": "compact",
            "rows": rows,
        ])

        return blocks
    }

    private static func aiStorageCleanupFormSpec(
        for item: AIStorageGovernanceItem,
        locale: MonitorLocale
    ) -> [String: Any] {
        var fields: [[String: Any]] = []

        if item.actionMode == .cleanableWithAgeFilter {
            let label7d = item.bytesOlderThan7Days >= 1_024
                ? locale.text(
                    "保留最近 7 天（约释放 \(formatBytes(item.bytesOlderThan7Days))）",
                    "Keep last 7 days (~\(formatBytes(item.bytesOlderThan7Days)))"
                )
                : locale.text("保留最近 7 天（当前无可删旧项）", "Keep last 7 days (0 B stale)")
            let label30d = item.bytesOlderThan30Days >= 1_024
                ? locale.text(
                    "保留最近 30 天（约释放 \(formatBytes(item.bytesOlderThan30Days))）",
                    "Keep last 30 days (~\(formatBytes(item.bytesOlderThan30Days)))"
                )
                : locale.text("保留最近 30 天（当前无可删旧项）", "Keep last 30 days (0 B stale)")
            let labelAll = locale.text(
                "全部清理（约释放 \(formatBytes(item.bytes))）",
                "Clean all (~\(formatBytes(item.bytes)))"
            )
            fields.append([
                "key": "retention",
                "label": locale.text("清理范围", "Retention Scope"),
                "kind": "choice",
                "defaultValue": item.bytesOlderThan7Days >= 1_024 ? "7d" : "all",
                "choices": [
                    ["value": "7d", "label": label7d],
                    ["value": "30d", "label": label30d],
                    ["value": "all", "label": labelAll],
                ],
            ])
        }

        fields.append([
            "key": "deleteMode",
            "label": locale.text("删除方式", "Delete Mode"),
            "kind": "choice",
            "defaultValue": "trash",
            "choices": [
                [
                    "value": "trash",
                    "label": locale.text("移至废纸篓（推荐，可随时撤销）", "Move to Trash (Recommended, Reversible)"),
                ],
                [
                    "value": "permanent",
                    "label": locale.text("永久删除（立即释放磁盘空间）", "Delete Permanently (Free Disk Immediately)"),
                ],
            ],
        ])

        let ownerHint: String = if let owner = item.owningAppName, !item.blockingBundleIDs.isEmpty {
            locale.text(" · 若 \(owner) 正在运行将自动阻止以防冲突", " · Auto-blocked if \(owner) is running")
        } else {
            ""
        }

        return [
            "title": locale.text("清理 · \(item.titleZh)", "Clean · \(item.titleEn)"),
            "subtitle": locale.text(
                "当前占用 \(formatBytes(item.bytes))（\(item.detailZh)）\(ownerHint)",
                "Using \(formatBytes(item.bytes)) (\(item.detailEn))\(ownerHint)"
            ),
            "submitTitle": locale.text("确认清理", "Confirm Clean"),
            "fields": fields,
        ]
    }

    // MARK: AI Software & CLI Update Live Progress Hero & Mole-Style List Blocks

    public static func updateBannerBlock(
        state: EnvironmentUpdateUIState,
        now: Date,
        compact: Bool,
        locale: MonitorLocale
    ) -> [String: Any]? {
        guard state.shouldShowBanner(now: now, compact: compact) else { return nil }
        let blockID = compact ? "pop-update-status" : "update-status"

        switch state.phase {
        case .idle:
            return nil

        case let .checking(progressFraction, detail):
            let clamped = min(0.95, max(0.08, progressFraction))
            let pct = Int((clamped * 100).rounded())
            return [
                "type": "hero",
                "id": blockID,
                "title": locale.text("检查 AI 环境更新", "Checking AI Environment"),
                "value": "\(pct)%",
                "unit": "%",
                "subtitle": EnvironmentUpdateAlgorithms.localizedCheckDetail(detail, locale: locale),
                "progress": clamped,
                "visual": ["form": "track"],
                "state": "running",
                "tone": "accent",
            ]

        case let .updating(stepIndex, totalSteps, currentName, progressFraction, updatedSoFar, _):
            let clamped = min(0.96, max(0.06, progressFraction))
            let pct = Int((min(0.99, max(0.06, progressFraction)) * 100).rounded())
            let title = locale.text(
                "正在更新 · \(stepIndex)/\(totalSteps)（\(pct)%）",
                "Updating · \(stepIndex)/\(totalSteps) (\(pct)%)"
            )
            var block: [String: Any] = [
                "type": "hero",
                "id": blockID,
                "title": title,
                "subtitle": locale.text("正在更新 \(currentName)…", "Updating \(currentName)…"),
                "progress": clamped,
                "visual": ["form": "track"],
                "state": "running",
                "tone": "accent",
            ]
            if updatedSoFar > 0 {
                block["value"] = locale.text("已更新 \(updatedSoFar)/\(totalSteps)", "Updated \(updatedSoFar)/\(totalSteps)")
            } else {
                block["value"] = "\(pct)%"
                block["unit"] = "%"
            }
            return block

        case let .finished(summary, dismissed):
            guard !dismissed else { return nil }
            let allOK = summary.failedCount == 0 && summary.deferredCount == 0
            let title = allOK
                ? locale.text("更新完成 · \(summary.updatedCount)/\(summary.totalAttempted)", "Updated · \(summary.updatedCount)/\(summary.totalAttempted)")
                : locale.text("更新完成 · 部分待处理", "Update Finished · Partial")
            let value: String = if summary.updatedCount > 0 {
                locale.text("已更新 \(summary.updatedCount) 项", "Updated \(summary.updatedCount)")
            } else if summary.deferredCount > 0 {
                locale.text("\(summary.deferredCount) 项待退出应用", "\(summary.deferredCount) Awaiting Quit")
            } else {
                locale.text("未完成更新", "Update Failed")
            }
            var subParts: [String] = []
            if !summary.updatedNames.isEmpty {
                let preview = summary.updatedNames.prefix(3).joined(separator: locale.text("、", ", "))
                let suffix = summary.updatedNames.count > 3 ? locale.text(" 等", "…") : ""
                subParts.append("\(preview)\(suffix)")
            }
            if summary.deferredCount > 0 {
                subParts.append(locale.text("\(summary.deferredCount) 个运行中应用已跳过", "\(summary.deferredCount) running app skipped"))
            }
            if summary.failedCount > 0 {
                subParts.append(locale.text("\(summary.failedCount) 项失败", "\(summary.failedCount) failed"))
            }
            subParts.append(String(format: "%.1fs", summary.durationSeconds))
            var block: [String: Any] = [
                "type": "hero",
                "id": blockID,
                "title": title,
                "value": value,
                "subtitle": subParts.joined(separator: " · "),
                "visual": ["form": "readout"],
                "tone": allOK ? "success" : (summary.updatedCount > 0 ? "warning" : "critical"),
            ]
            if allOK {
                block["state"] = "done"
            }
            if !compact {
                block["actions"] = [
                    [
                        "id": "update-dismiss",
                        "title": locale.text("完成", "Done"),
                        "style": "quiet",
                    ],
                ]
            }
            return block
        }
    }

    /// Builds compact Main Page AI Software & CLI update blocks without burying hardware telemetry:
    /// - Collapsed + actionable updates exist: renders ONLY a single compact 1-row callout (~52pt) listing
    ///   pending item names with a "查看明细 / Details" button — NEVER dumps a 15-row list above telemetry!
    /// - Collapsed + all up to date: renders a single quiet 1-row summary card at the very bottom of the page.
    /// - Expanded (user clicked "查看明细 / 展开"): renders the full Mole-sorted list with per-item Update/Retry
    ///   buttons and a clean 2-button "收起列表 / 重新检查" control bar.
    public static func environmentUpdatesBlocks(
        state: EnvironmentUpdateUIState,
        options: MonitorOptions,
        expanded: Bool,
        locale: MonitorLocale
    ) -> (aboveFold: Bool, blocks: [[String: Any]]) {
        let autoTag = options.silentAutoUpdate
            ? locale.text("静默更新开", "Auto On")
            : locale.text("手动更新", "Manual")

        // Case 0: Inventory not yet checked (startup or offline) -> quiet 1-row card with direct Check entry
        // so manual re-checking always lives inside the AI Apps & CLIs section instead of cluttering headerActions.
        if state.items.isEmpty {
            var emptyRow: [String: Any] = [
                "id": "env-summary-unchecked",
                "symbol": state.isBusy ? "arrow.triangle.2.circlepath" : "arrow.down.circle",
                "title": locale.text("AI 软件与 CLI 更新", "AI Apps & CLI Updates"),
                "subtitle": state.isBusy
                    ? locale.text("正在检查已安装 AI 应用与 CLI…", "Checking installed AI apps & CLIs…")
                    : locale.text("后台定期自动检查 · \(autoTag)", "Periodic background checks · \(autoTag)"),
            ]
            if state.isBusy {
                emptyRow["state"] = "running"
            } else {
                emptyRow["action"] = [
                    "id": "check-updates",
                    "title": locale.text("检查更新", "Check"),
                    "style": "quiet",
                ]
            }
            return (false, [[
                "type": "list",
                "id": "page-updates",
                "layout": "compact",
                "rows": [emptyRow],
            ]])
        }

        let sorted = EnvironmentUpdateAlgorithms.sortItems(state.items)
        let actionable = sorted.filter { item in
            switch item.status {
            case .updating, .updateAvailable, .deferredRunning, .failed:
                return true
            case .updated, .upToDate:
                return false
            }
        }
        let hasActionable = !actionable.isEmpty

        // Case 1: Collapsed + actionable updates -> single compact callout (~52pt tall) in Layer 3 maintenance section
        if hasActionable && !expanded {
            let previewNames = actionable.prefix(4).map(\.name).joined(separator: locale.text("、", ", "))
            let more = actionable.count > 4 ? locale.text(" 等", "…") : ""
            let callout: [String: Any] = [
                "type": "callout",
                "id": "page-updates-summary",
                "title": locale.text(
                    "\(actionable.count) 项 AI 软件与 CLI 可更新（\(autoTag)）",
                    "\(actionable.count) AI App & CLI Updates (\(autoTag))"
                ),
                "message": "\(previewNames)\(more)",
                "tone": "accent",
                "action": [
                    "id": "toggle-updates-expand",
                    "title": locale.text("查看明细", "Details"),
                    "style": "quiet",
                ],
            ]
            return (true, [callout])
        }

        // Case 2: Collapsed + all up to date -> ultra-compact 1-row card in Layer 3 (~48pt tall)
        if !hasActionable && !expanded {
            var summaryRow: [String: Any] = [
                "id": "env-summary-all-latest",
                "symbol": state.isBusy ? "arrow.triangle.2.circlepath" : "checkmark.circle",
                "title": locale.text("AI 软件与 CLI · 全部最新", "AI Apps & CLIs · All Up to Date"),
                "subtitle": locale.text(
                    "\(state.aiAppCount) 个 AI 应用 · \(state.cliCount) 个 CLI · \(autoTag)",
                    "\(state.aiAppCount) AI apps · \(state.cliCount) CLIs · \(autoTag)"
                ),
                "action": [
                    "id": "toggle-updates-expand",
                    "title": locale.text("展开", "Details"),
                    "style": "quiet",
                ],
            ]
            if state.isBusy {
                summaryRow["state"] = "running"
            }
            return (false, [[
                "type": "list",
                "id": "page-updates",
                "layout": "compact",
                "rows": [summaryRow],
            ]])
        }

        // Case 3: Expanded by explicit user click -> tree-grouped list (AI Apps / CLIs) + Collapse / Re-check strip
        let visible = Array(sorted.prefix(24))
        func makeUpdateRow(_ item: EnvironmentSoftwareItem, indentLevel: Int) -> [String: Any] {
            let symbol: String = switch item.status {
            case .updated: "checkmark.circle"
            case .updating: "arrow.triangle.2.circlepath"
            case .failed: "exclamationmark.triangle"
            default: item.kind == .aiApp ? "app.badge" : "terminal"
            }

            let sourceText = item.kind == .aiApp ? locale.text("AI 应用", "AI App") : item.sourceLabel
            var subtitleParts = [sourceText]
            if item.isRunning && item.status.isPendingUpdate {
                subtitleParts.append(locale.text("运行中", "Running"))
            }

            var row: [String: Any] = [
                "id": "env-\(item.id)",
                "symbol": symbol,
                "title": item.name,
                "subtitle": subtitleParts.joined(separator: " · "),
            ]
            if indentLevel > 0 {
                row["indentLevel"] = indentLevel
            }

            switch item.status {
            case .updating:
                row["state"] = "running"
                row["secondaryValue"] = item.installedVersion
                row["value"] = item.latestVersion.map { "→ \($0)" } ?? locale.text("更新中…", "Updating…")
                row["badge"] = locale.text("更新中", "Updating")
                row["badgeTone"] = "accent"

            case .updateAvailable:
                row["secondaryValue"] = item.installedVersion
                row["value"] = item.latestVersion.map { "→ \($0)" } ?? item.installedVersion
                if item.canOneClickUpdate && !state.isBusy {
                    row["action"] = [
                        "id": "update-item",
                        "title": locale.text("更新", "Update"),
                        "style": "quiet",
                        "payload": item.id,
                    ]
                }

            case .deferredRunning:
                row["secondaryValue"] = item.installedVersion
                row["value"] = item.latestVersion.map { "→ \($0)" } ?? item.installedVersion
                row["badge"] = locale.text("待退出", "In Use")
                row["badgeTone"] = "warning"
                if item.canOneClickUpdate && !state.isBusy {
                    row["action"] = [
                        "id": "update-item",
                        "title": locale.text("更新", "Update"),
                        "style": "quiet",
                        "payload": item.id,
                    ]
                }

            case let .failed(reason):
                let localizedReason = EnvironmentUpdateAlgorithms.localizedFailureReason(reason, locale: locale)
                row["subtitle"] = "\(sourceText) · \(localizedReason)"
                row["secondaryValue"] = item.installedVersion
                row["value"] = item.latestVersion.map { "→ \($0)" } ?? item.installedVersion
                row["badge"] = locale.text("失败", "Failed")
                row["badgeTone"] = "critical"
                if item.canRetryOrUpdate && !state.isBusy {
                    row["action"] = [
                        "id": "update-item",
                        "title": locale.text("重试", "Retry"),
                        "style": "quiet",
                        "payload": item.id,
                    ]
                }

            case .updated:
                row["state"] = "done"
                row["value"] = item.installedVersion
                row["badge"] = locale.text("已更新", "Updated")
                row["badgeTone"] = "success"

            case .upToDate:
                row["value"] = item.installedVersion
            }

            return row
        }

        let aiAppItems = visible.filter { $0.kind == .aiApp }
        let cliItems = visible.filter { $0.kind == .cli }
        let useUpdateTree = !aiAppItems.isEmpty && !cliItems.isEmpty

        var rows: [[String: Any]] = []
        if useUpdateTree {
            let pendingApps = aiAppItems.filter(\.status.isPendingUpdate).count
            var appGroup: [String: Any] = [
                "id": "env-group-ai-apps",
                "symbol": "app.badge",
                "title": locale.text("AI 桌面应用", "AI Desktop Apps"),
                "value": locale.text("\(aiAppItems.count) 项", "\(aiAppItems.count)"),
                "indentLevel": 0,
            ]
            if pendingApps > 0 {
                appGroup["badge"] = locale.text("\(pendingApps) 可更新", "\(pendingApps) due")
                appGroup["badgeTone"] = "accent"
            }
            rows.append(appGroup)
            rows.append(contentsOf: aiAppItems.map { makeUpdateRow($0, indentLevel: 1) })

            let pendingCLIs = cliItems.filter(\.status.isPendingUpdate).count
            var cliGroup: [String: Any] = [
                "id": "env-group-cli",
                "symbol": "terminal",
                "title": locale.text("AI 与开发 CLI", "AI & Dev CLIs"),
                "value": locale.text("\(cliItems.count) 项", "\(cliItems.count)"),
                "indentLevel": 0,
            ]
            if pendingCLIs > 0 {
                cliGroup["badge"] = locale.text("\(pendingCLIs) 可更新", "\(pendingCLIs) due")
                cliGroup["badgeTone"] = "accent"
            }
            rows.append(cliGroup)
            rows.append(contentsOf: cliItems.map { makeUpdateRow($0, indentLevel: 1) })
        } else {
            rows = visible.map { makeUpdateRow($0, indentLevel: 0) }
        }

        let pending = state.pendingUpdateCount
        let title: String = if pending > 0 {
            locale.text(
                "AI 软件与 CLI 更新 · \(pending) 项可更新（\(autoTag)）",
                "AI Apps & CLIs · \(pending) available (\(autoTag))"
            )
        } else {
            locale.text(
                "AI 软件与 CLI · \(state.aiAppCount) 应用 / \(state.cliCount) CLI（\(autoTag)）",
                "AI Apps & CLIs · \(state.aiAppCount) apps / \(state.cliCount) CLIs (\(autoTag))"
            )
        }

        // Anchor Re-check and Collapse cleanly inside `page-updates` (v2.8.1 Principle 4: zero floating action bars).
        var recheckRow: [String: Any] = [
            "id": "env-recheck-row",
            "symbol": state.isBusy ? "arrow.triangle.2.circlepath" : "arrow.clockwise",
            "title": locale.text("检查 AI 软件与 CLI 更新", "Check AI App & CLI Updates"),
            "indentLevel": 0,
            "visual": ["form": "readout"],
        ]
        if state.isBusy {
            recheckRow["state"] = "running"
            recheckRow["badge"] = locale.text("检查中", "Checking")
            recheckRow["badgeTone"] = "accent"
        } else {
            recheckRow["action"] = [
                "id": "check-updates",
                "title": locale.text("重新检查", "Re-check"),
                "style": "quiet",
            ]
        }
        rows.append(recheckRow)
        rows.append([
            "id": "env-collapse-row",
            "symbol": "chevron.up",
            "title": locale.text("已展开全部 \(visible.count) 项清单", "Showing \(visible.count) items"),
            "indentLevel": 0,
            "visual": ["form": "readout"],
            "action": [
                "id": "toggle-updates-expand",
                "title": locale.text("收起", "Collapse"),
                "style": "quiet",
            ],
        ])

        let resultBlocks: [[String: Any]] = [
            [
                "type": "list",
                "id": "page-updates",
                "title": title,
                "layout": "compact",
                "rows": rows,
            ],
        ]

        // Even when expanded, place below core telemetry when no pending items, or right below metrics when inspecting pending updates.
        return (hasActionable, resultBlocks)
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

    // MARK: 1. Menu Bar Payload (`menubar.render` & `host.menubar.push`)

    public static func menuBarPayload(
        snapshot: MacSystemSnapshot,
        options: MonitorOptions,
        locale: MonitorLocale = .zhHans,
        optimization: OptimizationUIState = .idle,
        updates: EnvironmentUpdateUIState = .empty,
        displayPower: DisplayPowerState = .initial,
        now: Date = .now
    ) -> [String: Any] {
        // Live update sweep & 3-second green aha-moment pulse in the macOS menu bar
        if updates.shouldShowMenuBarPulse(now: now) {
            switch updates.phase {
            case let .updating(stepIndex, totalSteps, currentName, progressFraction, _, _):
                let pct = Int((min(0.99, max(0.06, progressFraction)) * 100).rounded())
                return [
                    "pluginID": pluginID,
                    "pluginName": localizedPluginName(locale),
                    "symbol": "arrow.down.circle",
                    "compactText": "\(pct)%",
                    "standardText": locale.text("更新 \(stepIndex)/\(totalSteps)", "Upd \(stepIndex)/\(totalSteps)"),
                    "detailedText": locale.text("正在更新 \(currentName)", "Updating \(currentName)"),
                    "gaugeFraction": min(0.96, max(0.06, progressFraction)),
                    "tone": "healthy",
                    "tooltip": "\(localizedPluginName(locale))\n\(locale.text("正在更新", "Updating")) \(currentName) (\(stepIndex)/\(totalSteps))",
                    "needsAttention": false,
                ]
            case let .finished(summary, dismissed) where !dismissed && summary.updatedCount > 0:
                return [
                    "pluginID": pluginID,
                    "pluginName": localizedPluginName(locale),
                    "symbol": "checkmark.circle",
                    "compactText": "+\(summary.updatedCount)",
                    "standardText": locale.text("已更新 \(summary.updatedCount) 项", "Updated \(summary.updatedCount)"),
                    "detailedText": locale.text("AI 环境已更新 \(summary.updatedCount) 项", "AI Env updated \(summary.updatedCount) items"),
                    "gaugeFraction": 1.0,
                    "tone": summary.failedCount == 0 ? "healthy" : "warning",
                    "tooltip": locale.text("已完成 \(summary.updatedCount) 项软件/CLI 更新", "Updated \(summary.updatedCount) AI apps/CLIs"),
                    "needsAttention": false,
                ]
            default:
                break
            }
        }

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
                    "tone": "healthy",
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
                    "compactText": hasFreed ? compactFreed : locale.text("已干净", "Clean"),
                    "standardText": hasFreed
                        ? locale.text("释放 \(freedStr)", "Freed \(freedStr)")
                        : locale.text("环境干净", "Clean"),
                    "detailedText": hasFreed
                        ? locale.text("优化完成 · 释放 \(freedStr)", "Optimized · Freed \(freedStr)")
                        : locale.text("检查完成 · 环境干净", "Checked · Clean"),
                    "gaugeFraction": 1.0,
                    "tone": summary.succeededSteps == summary.totalSteps ? "healthy" : "warning",
                    "tooltip": hasFreed
                        ? locale.text("优化完成：已释放 \(freedStr)", "Optimization complete: freed \(freedStr)")
                        : locale.text("检查完成：当前无过期缓存需要清理", "Check complete: no stale caches to clean"),
                    "needsAttention": false,
                ]

            default:
                break
            }
        }

        let hasLiveDelta = snapshot.hasLiveDelta
        let rxShort = hasLiveDelta ? formatRate(snapshot.network.rxBytesPerSec, compact: true) : "—"
        let txShort = hasLiveDelta ? formatRate(snapshot.network.txBytesPerSec, compact: true) : "—"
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
        var tone = "neutral"
        var needsAttention = primaryAlert?.tone == "critical"

        switch options.menuBarMetric {
        case "cpu":
            symbol = "cpu"
            if hasLiveDelta {
                compactText = "\(cpuInt)%"
                standardText = "CPU \(cpuInt)%"
                detailedText = locale.text("CPU \(cpuInt)% · 内存 \(memInt)%", "CPU \(cpuInt)% · RAM \(memInt)%")
                gaugeFraction = min(1, max(0, snapshot.cpu.usagePercent / 100.0))
                tone = cpuInt >= 85 ? "critical" : (cpuInt >= 65 ? "warning" : "neutral")
                needsAttention = needsAttention || cpuInt >= 85
            } else {
                compactText = "—"
                standardText = "CPU —"
                detailedText = locale.text("CPU — · 内存 \(memInt)%", "CPU — · RAM \(memInt)%")
                tone = "neutral"
            }
            secondaryFraction = snapshot.memory.usedFraction

        case "cpu_gpu":
            symbol = "cpu"
            let gpuStr = gpuInt.map { "\($0)%" } ?? "—"
            if hasLiveDelta {
                compactText = "C\(cpuInt) G\(gpuInt.map(String.init) ?? "-")"
                standardText = "CPU \(cpuInt)% GPU \(gpuStr)"
                detailedText = locale.text(
                    "CPU \(cpuInt)% · GPU \(gpuStr) · 内存 \(memInt)%",
                    "CPU \(cpuInt)% · GPU \(gpuStr) · RAM \(memInt)%"
                )
                let peak = max(snapshot.cpu.usagePercent, snapshot.gpu.deviceUtilization ?? 0)
                gaugeFraction = min(1, max(0, peak / 100.0))
                tone = peak >= 85 ? "critical" : (peak >= 65 ? "warning" : "neutral")
                needsAttention = needsAttention || peak >= 85
            } else {
                compactText = "C- G\(gpuInt.map(String.init) ?? "-")"
                standardText = "CPU — GPU \(gpuStr)"
                detailedText = locale.text(
                    "CPU — · GPU \(gpuStr) · 内存 \(memInt)%",
                    "CPU — · GPU \(gpuStr) · RAM \(memInt)%"
                )
                tone = "neutral"
            }
            secondaryFraction = snapshot.gpu.deviceUtilization.map { min(1, max(0, $0 / 100.0)) }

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
                    : (disk.isWarningLowSpace ? "warning" : "neutral")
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
                    : (pct <= 25 && !snapshot.power.isCharging ? "warning" : "neutral")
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
                    : (snapshot.cpu.thermalState == .serious ? "warning" : "neutral")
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
                tone = pct <= 15 ? "critical" : (pct <= 25 ? "warning" : "neutral")
                needsAttention = needsAttention || pct <= 20
            } else {
                compactText = "—"
                standardText = locale.text("蓝牙无电量", "No BT")
                detailedText = locale.text("未检测到带电量的已连接蓝牙设备", "No Bluetooth battery devices connected")
                tone = "neutral"
            }

        default: // "network"
            symbol = "arrow.up.arrow.down"
            if hasLiveDelta {
                compactText = "↓\(rxShort)"
                standardText = "↓\(rxShort) ↑\(txShort)"
                detailedText = "↓\(rxShort) ↑\(txShort) · CPU \(cpuInt)%"
                gaugeFraction = min(1, max(0, snapshot.cpu.usagePercent / 100.0))
                tone = cpuInt >= 85 ? "warning" : "neutral"
            } else {
                compactText = "—"
                standardText = "↓— ↑—"
                detailedText = "↓— ↑— · CPU —"
                tone = "neutral"
            }
            secondaryFraction = snapshot.memory.usedFraction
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
        if displayPower.keepAwakeEnabled {
            if let pauseReason = displayPower.keepAwakePauseReason {
                tooltipLines.append(locale.text(
                    "屏幕常亮：\(pauseReason.localizedLabel(locale))",
                    "Keep Awake: \(pauseReason.localizedLabel(locale))"
                ))
            } else if let dur = displayPower.formattedAwakeDuration(now: now, locale: locale) {
                tooltipLines.append(locale.text(
                    "屏幕常亮：已开启（持续 \(dur)）",
                    "Keep Awake: Active (\(dur))"
                ))
            } else {
                tooltipLines.append(locale.text("屏幕常亮：已开启", "Keep Awake: Active"))
            }
        }
        if displayPower.externalDisplaySessionDisabled {
            tooltipLines.append(locale.text("外接显示器：已关闭视频输出", "External Display: Video Off"))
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
        updates: EnvironmentUpdateUIState = .empty,
        displayPower: DisplayPowerState = .initial,
        hostCapabilities: HostUICapabilities = .legacy,
        now: Date = .now
    ) -> [String: Any] {
        let cpuInt = Int(snapshot.cpu.usagePercent.rounded())
        let memInt = Int((snapshot.memory.usedFraction * 100).rounded())
        let portName = localizedNetworkPort(snapshot.network.interfaceDisplayName, locale)

        var blocks: [[String: Any]] = []

        // Determine whether the single `pop-hero` slot is morphing for an active update/optimization.
        // Strictly <= 1 `hero` per popover, and zero duplicate `pop-opt-status` when `pop-hero` is already morphed.
        let updateHeroActive = updates.shouldShowBanner(now: now, compact: true)
        let optHeroActive: Bool = switch optimization.phase {
        case .running:
            true
        case let .finished(summary, dismissed) where !dismissed:
            {
                let age = now.timeIntervalSince(summary.completedAt)
                return age >= -1.0 && age <= 10.0
            }()
        default:
            false
        }

        // Top compact alert slot (at most 1 concise callout; never duplicates morphed `pop-hero`)
        if !updateHeroActive && !optHeroActive, let notice = optimization.activeCooldownNotice(now: now) {
            blocks.append([
                "type": "callout",
                "id": "pop-opt-status",
                "title": locale.text("刚刚已完成优化", "Recently Optimized"),
                "message": locale.text(
                    "请 \(notice.remainingSeconds) 秒后再试，避免重复扫盘。",
                    "Retry in \(notice.remainingSeconds)s to avoid redundant scans."
                ),
                "tone": "neutral",
            ])
        } else if let alert = evaluatePrimaryAlert(snapshot: snapshot, options: options, locale: locale) {
            blocks.append([
                "type": "callout",
                "id": "pop-\(alert.id)",
                "title": alert.title,
                "message": alert.message,
                "tone": alert.tone,
            ])
        } else if displayPower.externalDisplaySessionDisabled {
            blocks.append([
                "type": "callout",
                "id": "pop-ext-display-off",
                "title": locale.text("外接屏已关闭", "External Display Off"),
                "message": locale.text("供电与扩展坞保持连接", "Power & dock connected"),
                "tone": "accent",
                "action": [
                    "id": "toggle-external-display",
                    "title": locale.text("开启", "Enable"),
                    "style": "secondary",
                ],
            ])
        } else if !updateHeroActive && !optHeroActive && updates.pendingUpdateCount > 0 {
            let names = updates.pendingItems.prefix(3).map(\.name).joined(separator: locale.text("、", ", "))
            let more = updates.pendingUpdateCount > 3 ? locale.text(" 等", "…") : ""
            blocks.append([
                "type": "callout",
                "id": "pop-updates-hint",
                "title": locale.text("\(updates.pendingUpdateCount) 项 AI 更新", "\(updates.pendingUpdateCount) AI Updates"),
                "message": "\(names)\(more)",
                "tone": "accent",
                "action": [
                    "id": "update-all",
                    "title": locale.text("更新", "Update"),
                    "style": "secondary",
                ],
            ])
        }

        // Block 1: Single Morphing Hero (`id: "pop-hero"` stable across idle network / updating / optimizing)
        let hasLiveDelta = snapshot.hasLiveDelta
        let rxFormatted = formatRateWithUnit(snapshot.network.rxBytesPerSec)
        var netDetailParts = [hasLiveDelta ? "↑ \(formatRate(snapshot.network.txBytesPerSec, compact: true))" : "↑ —"]
        if snapshot.network.proxy.enabled {
            netDetailParts.append(localizedProxyCompact(snapshot.network.proxy, locale))
        }
        var popHero: [String: Any] = [
            "type": "hero",
            "id": "pop-hero",
            "title": locale.text("下行网速 · \(portName)", "Download · \(portName)"),
            "value": hasLiveDelta ? rxFormatted.value : "—",
            "subtitle": netDetailParts.joined(separator: " · "),
            "tone": hasLiveDelta ? "accent" : "neutral",
        ]
        if hasLiveDelta && !rxFormatted.unit.isEmpty {
            popHero["unit"] = rxFormatted.unit
        }

        if updateHeroActive, var updHero = updateBannerBlock(state: updates, now: now, compact: true, locale: locale) {
            updHero["id"] = "pop-hero"
            popHero = updHero
        } else if optHeroActive {
            switch optimization.phase {
            case let .running(stepIndex, totalSteps, currentStep, progressFraction, reclaimedBytesSoFar, _, _):
                popHero["title"] = locale.text(
                    "优化中 · \(stepIndex)/\(totalSteps)",
                    "Optimizing · \(stepIndex)/\(totalSteps)"
                )
                if reclaimedBytesSoFar >= 1_024 {
                    let freed = formatBytesWithUnit(reclaimedBytesSoFar)
                    popHero["value"] = freed.value
                    if !freed.unit.isEmpty { popHero["unit"] = freed.unit } else { popHero.removeValue(forKey: "unit") }
                } else {
                    let pct = Int((min(1, max(0, progressFraction)) * 100).rounded())
                    popHero["value"] = "\(pct)%"
                    popHero["unit"] = "%"
                }
                // Pure optical readout + native Host v2.7.1 `state: "running"` spinner — zero long progress bar
                popHero["visual"] = ["form": "readout"]
                popHero["state"] = "running"
                popHero["subtitle"] = currentStep.localizedTitle(locale)
                popHero["tone"] = "accent"

            case let .finished(summary, _):
                let allOK = summary.succeededSteps == summary.totalSteps
                let hasFreed = summary.reclaimedBytes >= 1_024
                let elapsed = String(format: "%.1fs", summary.durationSeconds)
                popHero["title"] = hasFreed
                    ? locale.text("优化完成", "Optimized")
                    : locale.text("检查完成", "Checked")
                if hasFreed {
                    let freed = formatBytesWithUnit(summary.reclaimedBytes)
                    popHero["value"] = freed.value
                    if !freed.unit.isEmpty { popHero["unit"] = freed.unit } else { popHero.removeValue(forKey: "unit") }
                } else if summary.removedItems > 0 {
                    let unit = locale.text("项", "items")
                    popHero["value"] = "\(summary.removedItems) \(unit)"
                    popHero["unit"] = unit
                } else {
                    popHero["value"] = locale.text("环境已干净", "Clean")
                    popHero.removeValue(forKey: "unit")
                }
                popHero["visual"] = ["form": "readout"]
                if allOK {
                    popHero["state"] = "done"
                }
                let categoryParts = summary.breakdowns
                    .filter { $0.reclaimedBytes >= 1_024 }
                    .sorted { $0.reclaimedBytes > $1.reclaimedBytes }
                    .prefix(2)
                    .map { "\($0.kind.localizedShortCategory(locale)) \(formatBytes($0.reclaimedBytes))" }
                if !categoryParts.isEmpty {
                    popHero["subtitle"] = "\(categoryParts.joined(separator: " · ")) · \(elapsed)"
                } else if hasFreed {
                    popHero["subtitle"] = locale.text(
                        "已安全释放 · 未触碰个人文件 · \(elapsed)",
                        "Safely freed · personal files untouched · \(elapsed)"
                    )
                } else if summary.skippedRunningApps > 0 {
                    popHero["subtitle"] = locale.text(
                        "已跳过 \(summary.skippedRunningApps) 个运行中应用 · \(elapsed)",
                        "Skipped \(summary.skippedRunningApps) running apps · \(elapsed)"
                    )
                } else {
                    popHero["subtitle"] = locale.text(
                        "无过期缓存或 AI 残片 · \(elapsed)",
                        "No stale caches or AI partials · \(elapsed)"
                    )
                }
                popHero["tone"] = allOK ? "success" : "warning"

            case .idle:
                break
            }
        } else if !hasLiveDelta {
            popHero["visual"] = ["form": "readout"]
        } else if hostCapabilities.supportsMirrorTrace && hostCapabilities.supportsChartRawScale && snapshot.history.rawNetRxBytesPerSec.count >= 2 {
            let scaled = TelemetryAlgorithms.scaleRawNetworkRatePair(
                rxBytesPerSec: snapshot.history.rawNetRxBytesPerSec,
                txBytesPerSec: snapshot.history.rawNetTxBytesPerSec,
                maxPoints: 60
            )
            popHero["sparkline"] = TelemetryAlgorithms.quantizeSeriesForJSON(scaled.rx, decimals: scaled.decimals, maxPoints: 60)
            if scaled.tx.count >= 2 {
                popHero["sparklineSecondary"] = TelemetryAlgorithms.quantizeSeriesForJSON(scaled.tx, decimals: scaled.decimals, maxPoints: 60)
            }
            // Omit bottom time-anchor labels on the 28pt popover waveform to keep the mirror trace uncrowded
            // (full time anchors remain on the main page's 46pt `m-net` card).
            let scaleObj: [String: Any] = [
                "mode": "raw",
                "unit": scaled.unit,
                "min": 0,
                "max": TelemetryAlgorithms.quantizeNumberForJSON(scaled.ceiling, decimals: scaled.decimals),
            ]
            popHero["visual"] = [
                "traceLayout": "mirror",
                "curveStyle": "smooth",
                "series": "series1",
                "secondarySeries": "series2",
                "interactiveProbe": true,
                "scale": scaleObj,
            ]
        } else {
            let rxTrace = networkSparklineTrace(snapshot.history.netRx)
            if rxTrace.count >= 2 {
                popHero["sparkline"] = TelemetryAlgorithms.quantizeSeriesForJSON(rxTrace, decimals: 3, maxPoints: 36)
                let txTrace = networkSparklineTrace(snapshot.history.netTx)
                if txTrace.count >= 2 {
                    popHero["sparklineSecondary"] = TelemetryAlgorithms.quantizeSeriesForJSON(txTrace, decimals: 3, maxPoints: 36)
                }
            }
        }
        blocks.append(popHero)

        // Block 2: 2x2 Bento Grid (strictly 3-row cards: header / optical readout / single visual; zero `detail`)
        var popCPUCard: [String: Any] = [
            "id": "pm-cpu",
            "label": "CPU",
            "symbol": "cpu",
            "value": hasLiveDelta ? "\(cpuInt)%" : "—",
            "tone": hasLiveDelta ? loadTone(percent: snapshot.cpu.usagePercent) : "neutral",
        ]
        if hasLiveDelta {
            popCPUCard["unit"] = "%"
            popCPUCard["progress"] = TelemetryAlgorithms.quantizeNumberForJSON(min(1, max(0, snapshot.cpu.usagePercent / 100.0)), decimals: 3)
            popCPUCard["visual"] = ["form": "track"]
        } else {
            popCPUCard["visual"] = ["form": "readout"]
        }
        if let cpuTemp = snapshot.sensors.cpuTempCelsius {
            popCPUCard["badge"] = formatTemp(cpuTemp)
            popCPUCard["badgeTone"] = tempTone(cpuTemp)
        }

        // Coherent polarity (v2.8.1 Principle 3): pressure 2 warning aligns badge + card tone cleanly; pressure 4 critical.
        let memBadgeTone = snapshot.memory.pressureLevel >= 4 ? "critical"
            : (snapshot.memory.pressureLevel >= 2 ? "warning" : "neutral")
        let pressureStr = localizedPressure(snapshot.memory.pressureLevel, locale)
        var popMemCard: [String: Any] = [
            "id": "pm-mem",
            "label": locale.text("内存", "Memory"),
            "symbol": "memorychip",
            "value": "\(memInt)%",
            "unit": "%",
            "progress": snapshot.memory.usedFraction,
            "visual": ["form": "track"],
            "tone": memBadgeTone,
        ]
        if snapshot.memory.pressureLevel >= 2 {
            popMemCard["badge"] = locale.text("压力\(pressureStr)", pressureStr)
            popMemCard["badgeTone"] = memBadgeTone
        }

        // Disk capacity uses adaptive LED segments with thermal gradient on Host v2.8.0+ (16-segment fallback on <2.8.0).
        let popDiskVisual: [String: Any] = hostCapabilities.supportsChartStyles
            ? ["form": "segments", "segments": "auto", "thermalGradient": true]
            : ["form": "segments", "segments": 16]
        var popDiskCard: [String: Any] = [
            "id": "pm-disk",
            "label": locale.text("可用空间", "Free space"),
            "symbol": "internaldrive",
            "progress": snapshot.disks.first?.usedFraction ?? 0,
            "visual": popDiskVisual,
            "tone": snapshot.disks.first.map { diskTone($0) } ?? "neutral",
        ]
        if let rootDisk = snapshot.disks.first {
            let avail = formatDiskBytesWithUnit(rootDisk.availableBytes)
            popDiskCard["value"] = avail.value
            if !avail.unit.isEmpty { popDiskCard["unit"] = avail.unit }
            popDiskCard["badge"] = "\(Int((rootDisk.usedFraction * 100).rounded()))% \(locale.text("已用", "used"))"
            popDiskCard["badgeTone"] = "neutral"
        } else {
            popDiskCard["value"] = "—"
            popDiskCard["visual"] = ["form": "readout"]
            popDiskCard.removeValue(forKey: "progress")
        }

        // Adaptive 4th Bento card: urgent low BT (<=25%) > laptop battery > desktop BT battery > desktop watts > fallback
        let popFourthCard = popoverFourthCard(snapshot: snapshot, locale: locale)

        let metricItems: [[String: Any]] = [popCPUCard, popMemCard, popDiskCard, popFourthCard]

        blocks.append([
            "type": "metrics",
            "id": "pop-metrics",
            "style": "bento",
            "items": metricItems,
        ])

        // Block 3: Top 2 App-Grouped Processes (compact single-line rows with smart SF Symbols + subtle 2pt relative track)
        let runawayPIDs = Set(snapshot.processAlerts.map(\.pid))
        let topPopProcs = Array(snapshot.topProcesses.prefix(2))
        let popPeakCPU = max(100.0, topPopProcs.map(\.cpuPercent).max() ?? 100.0)
        let popPeakRSS = max(Double(snapshot.memory.totalBytes) * 0.25, Double(topPopProcs.map(\.rssBytes).max() ?? 1))
        let procRows: [[String: Any]] = topPopProcs.map { proc in
            let cpuStr = String(format: "%.1f%%", proc.cpuPercent)
            let memStr = formatBytes(proc.rssBytes)
            let isRunaway = runawayPIDs.contains(proc.pid)
            let primaryValue = options.processSort == "memory" ? memStr : cpuStr
            let secondaryValue = options.processSort == "memory" ? cpuStr : memStr
            let fraction: Double = options.processSort == "memory"
                ? min(1.0, max(0.03, Double(proc.rssBytes) / max(1.0, popPeakRSS)))
                : min(1.0, max(0.03, proc.cpuPercent / popPeakCPU))
            var row: [String: Any] = [
                "id": stableProcessRowID(prefix: "pproc", proc: proc),
                "symbol": processSymbol(for: proc.name),
                "title": proc.name,
                "secondaryValue": secondaryValue,
                "value": primaryValue,
                "progress": TelemetryAlgorithms.quantizeNumberForJSON(fraction, decimals: 3),
                "visual": ["form": hostCapabilities.supportsChartStyles ? "wash" : "track"],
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

        // Block 4: Compact Single-Line Hardware Control Bar (strictly <= 3 buttons, <= 295pt inside 336pt safe budget!)
        // Keep `[一键优化]` permanently anchored as the single Signal Orange `primary` button across both canvases;
        // active Keep Awake indicates state via filled `cup.and.saucer.fill` + "常亮中" without stealing the primary accent.
        var popActions: [[String: Any]] = []
        let hasRealExternal = displayPower.hasAnyExternalDisplay

        let awakeTitle: String
        let awakeSymbol: String
        let awakeStyle: String
        if displayPower.keepAwakeEnabled {
            if displayPower.keepAwakePauseReason != nil {
                awakeTitle = locale.text("常亮暂停", "Paused")
                awakeSymbol = "cup.and.saucer"
                awakeStyle = "quiet"
            } else {
                awakeTitle = locale.text("常亮中", "Awake On")
                awakeSymbol = "cup.and.saucer.fill"
                awakeStyle = "secondary"
            }
        } else {
            awakeTitle = hasRealExternal
                ? locale.text("屏幕常亮", "Awake")
                : locale.text("屏幕常亮", "Keep Awake")
            awakeSymbol = "cup.and.saucer"
            awakeStyle = "secondary"
        }
        popActions.append([
            "id": "toggle-keep-awake",
            "title": awakeTitle,
            "systemImage": awakeSymbol,
            "style": awakeStyle,
        ])

        if hasRealExternal {
            let extDisabled = displayPower.externalDisplaySessionDisabled
            let popExtTitle: String = if extDisabled {
                locale.text("开外屏", "Display On")
            } else if displayPower.supportsSessionExternalToggle {
                locale.text("关外屏", "Display Off")
            } else {
                locale.text("息屏", "Sleep")
            }
            popActions.append([
                "id": "toggle-external-display",
                "title": popExtTitle,
                "systemImage": extDisabled ? "display" : (displayPower.supportsSessionExternalToggle ? "display" : "moon.zzz"),
                "style": "secondary",
            ])
        }

        popActions.append([
            "id": "optimize-now",
            "title": optimization.isRunning
                ? locale.text("优化中…", "Working…")
                : locale.text("一键优化", "Optimize"),
            "systemImage": optimization.isRunning ? "arrow.triangle.2.circlepath" : "wrench.and.screwdriver",
            "style": optimization.isRunning ? "secondary" : "primary",
        ])

        blocks.append([
            "type": "actions",
            "id": "pop-actions",
            "items": popActions,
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
        supportsFormAction: Bool = true,
        hostCapabilities: HostUICapabilities? = nil,
        locale: MonitorLocale = .zhHans,
        optimization: OptimizationUIState = .idle,
        updates: EnvironmentUpdateUIState = .empty,
        displayPower: DisplayPowerState = .initial,
        aiStorage: AIStorageGovernanceUIState = .empty,
        updatesExpanded: Bool = false,
        aiStorageExpanded: Bool = false,
        now: Date = .now
    ) -> [String: Any] {
        let caps = hostCapabilities ?? HostUICapabilities(
            supportsBarsBlock: supportsBarsBlock,
            supportsFormAction: supportsFormAction
        )
        let effectiveBarsBlock = caps.supportsBarsBlock
        let effectiveFormAction = caps.supportsFormAction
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

        // ━━━ Layer 1: Urgent Objective Alerts, Active Operations & Quick Controls ━━━
        // 1a. Objective Alert Callouts ALWAYS come first so critical anomalies are never buried below controls.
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
        if options.lowBatteryAlert, snapshot.power.isPluggedInDraining {
            let drainText = snapshot.power.pluggedInDrainWatts.map { formatWatts($0) }
            let drainPhrase = drainText.map { locale.text("（电池净耗 \($0)）", " (net -\($0))") } ?? ""
            blocks.append([
                "type": "callout",
                "id": "alert-power-drain",
                "title": locale.text("插电仍在使用电池", "Battery Draining on AC"),
                "message": locale.text(
                    "当前整机功耗高于充电器输出\(drainPhrase)，建议换用更高功率电源适配器。",
                    "System draw exceeds adapter power\(drainPhrase); consider a higher-wattage charger."
                ),
                "tone": "warning",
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

        // 1b. Live Update or Optimization status strip (strictly <= 1 `hero` per page) + external display recovery callout
        if let updBanner = updateBannerBlock(state: updates, now: now, compact: false, locale: locale) {
            blocks.append(updBanner)
        } else if let optBanner = optimizationCalloutBlock(state: optimization, now: now, compact: false, locale: locale) {
            blocks.append(optBanner)
        }
        if displayPower.externalDisplaySessionDisabled {
            blocks.append([
                "type": "callout",
                "id": "page-ext-display-off",
                "title": locale.text("外接显示器已关闭", "External Display Disabled"),
                "message": locale.text(
                    "已关闭外接屏视频输出，USB-C 供电与扩展坞保持连接；随时可点击恢复，重新拔插或重启也会自动恢复。",
                    "External video is disabled while USB-C power & dock remain connected. Click to restore anytime."
                ),
                "tone": "accent",
                "action": [
                    "id": "toggle-external-display",
                    "title": locale.text("开启外接屏", "Enable"),
                    "style": "secondary",
                ],
            ])
        }

        // ━━━ Layer 2: Live Compute & Process Cockpit ━━━
        // Hardware controls are anchored directly into `headerActions` (Keep Awake) and `page-peripherals`
        // (External Display + Keep Awake fallback when updates occupy header slot 2), eliminating floating bars.
        // 2a. Streamlined 3x2 Primary Bento Cockpit (Row 1 = 3 live 46pt waveforms, Row 2 = 3 compact gauges)
        let hasLiveDelta = snapshot.hasLiveDelta
        let pageRxFormatted = formatRateWithUnit(snapshot.network.rxBytesPerSec)
        var netDetailParts = [hasLiveDelta ? "↑ \(formatRate(snapshot.network.txBytesPerSec, compact: true))" : "↑ —"]
        if snapshot.network.proxy.enabled {
            netDetailParts.append(localizedProxyCompact(snapshot.network.proxy, locale))
        }
        if let ip = snapshot.network.ipAddress, !ip.isEmpty {
            netDetailParts.append(ip)
        } else if !snapshot.network.proxy.enabled {
            netDetailParts.append(locale.text("直连", "Direct"))
        }
        var netCard: [String: Any] = [
            "id": "m-net",
            "label": locale.text("下行网速", "Download"),
            "symbol": "network",
            "badge": portName,
            "badgeTone": "neutral",
            "value": hasLiveDelta ? pageRxFormatted.value : "—",
            "detail": netDetailParts.joined(separator: " · "),
            "tone": hasLiveDelta ? "accent" : "neutral",
        ]
        if hasLiveDelta && !pageRxFormatted.unit.isEmpty {
            netCard["unit"] = pageRxFormatted.unit
        }
        let timeAnchors = TelemetryAlgorithms.historyTimeAnchorLabels(
            spanSeconds: snapshot.history.sampleSpanSeconds,
            locale: locale
        )

        if !hasLiveDelta {
            netCard["visual"] = ["form": "readout"]
        } else if caps.supportsMirrorTrace && caps.supportsChartRawScale && snapshot.history.rawNetRxBytesPerSec.count >= 2 {
            let scaled = TelemetryAlgorithms.scaleRawNetworkRatePair(
                rxBytesPerSec: snapshot.history.rawNetRxBytesPerSec,
                txBytesPerSec: snapshot.history.rawNetTxBytesPerSec,
                maxPoints: 120
            )
            netCard["sparkline"] = TelemetryAlgorithms.quantizeSeriesForJSON(scaled.rx, decimals: scaled.decimals, maxPoints: 120)
            if scaled.tx.count >= 2 {
                netCard["sparklineSecondary"] = TelemetryAlgorithms.quantizeSeriesForJSON(scaled.tx, decimals: scaled.decimals, maxPoints: 120)
            }
            var scaleObj: [String: Any] = [
                "mode": "raw",
                "unit": scaled.unit,
                "min": 0,
                "max": TelemetryAlgorithms.quantizeNumberForJSON(scaled.ceiling, decimals: scaled.decimals),
            ]
            if let timeAnchors { scaleObj["labels"] = timeAnchors }
            netCard["visual"] = [
                "traceLayout": "mirror",
                "curveStyle": "smooth",
                "series": "series1",
                "secondarySeries": "series2",
                "showGrid": true,
                "interactiveProbe": true,
                "scale": scaleObj,
            ]
        } else {
            let pageRxTrace = networkSparklineTrace(snapshot.history.netRx)
            if pageRxTrace.count >= 2 {
                netCard["sparkline"] = TelemetryAlgorithms.quantizeSeriesForJSON(pageRxTrace, decimals: 3, maxPoints: 60)
                let pageTxTrace = networkSparklineTrace(snapshot.history.netTx)
                if pageTxTrace.count >= 2 {
                    netCard["sparklineSecondary"] = TelemetryAlgorithms.quantizeSeriesForJSON(pageTxTrace, decimals: 3, maxPoints: 60)
                }
            } else {
                // Keep Row 1 height parity (`track` alongside `m-cpu` & `m-gpu`) during the brief single-sample warm-up tick.
                let logFraction = min(1.0, max(0.02, log1p(max(0, snapshot.network.rxBytesPerSec)) / log1p(10_485_760.0)))
                netCard["progress"] = TelemetryAlgorithms.quantizeNumberForJSON(logFraction, decimals: 3)
                netCard["visual"] = ["form": "track"]
            }
        }

        var cpuCard: [String: Any] = [
            "id": "m-cpu",
            "label": locale.text("CPU", "CPU"),
            "symbol": "cpu",
            "value": hasLiveDelta ? "\(cpuInt)%" : "—",
            "detail": coreDetail,
            "tone": hasLiveDelta ? loadTone(percent: snapshot.cpu.usagePercent) : "neutral",
        ]
        if hasLiveDelta {
            cpuCard["unit"] = "%"
        }
        if let cpuTemp = snapshot.sensors.cpuTempCelsius {
            cpuCard["badge"] = formatTemp(cpuTemp)
            cpuCard["badgeTone"] = tempTone(cpuTemp)
        }
        // Emit strictly the single highest-priority visual channel (`miniBars > sparkline > progress`),
        // and omit inline miniBars when the dedicated full-width per-core `bars` block is shown.
        if !hasLiveDelta {
            cpuCard["visual"] = ["form": "readout"]
        } else if !effectiveBarsBlock, !snapshot.cpu.perCoreUsage.isEmpty {
            cpuCard["miniBars"] = TelemetryAlgorithms.quantizeSeriesForJSON(
                snapshot.cpu.perCoreUsage.prefix(24).map { min(1.0, max(0.0, $0 / 100.0)) },
                decimals: 3,
                maxPoints: 24
            )
        } else if caps.supportsChartRawScale && caps.supportsChartStyles && snapshot.history.rawCPUPercent.count >= 2 {
            let rawSlice = Array(snapshot.history.rawCPUPercent.suffix(120))
            let avgCPU = rawSlice.reduce(0, +) / Double(max(1, rawSlice.count))
            cpuCard["sparkline"] = TelemetryAlgorithms.quantizeSeriesForJSON(rawSlice, decimals: 1, maxPoints: 120)
            var scaleObj: [String: Any] = [
                "mode": "raw",
                "unit": "%",
                "min": 0,
                "max": 100,
                "benchmark": TelemetryAlgorithms.quantizeNumberForJSON(avgCPU, decimals: 1),
                "benchmarkLabel": locale.text("均值", "Avg"),
            ]
            if let timeAnchors { scaleObj["labels"] = timeAnchors }
            cpuCard["visual"] = [
                "curveStyle": "smooth",
                "series": "series1",
                "showGrid": true,
                "showBenchmark": true,
                "interactiveProbe": true,
                "scale": scaleObj,
            ]
        } else if snapshot.history.cpu.count >= 2 {
            cpuCard["sparkline"] = TelemetryAlgorithms.quantizeSeriesForJSON(snapshot.history.cpu, decimals: 3, maxPoints: 60)
        } else {
            cpuCard["progress"] = TelemetryAlgorithms.quantizeNumberForJSON(min(1, max(0, snapshot.cpu.usagePercent / 100.0)), decimals: 3)
            cpuCard["visual"] = ["form": "track"]
        }

        var gpuCard: [String: Any] = [
            "id": "m-gpu",
            "label": locale.text("GPU", "GPU"),
            "symbol": "cpu.fill",
            "value": gpuInt.map { "\($0)%" } ?? locale.text("空闲", "Idle"),
            "detail": gpuDetailParts.isEmpty ? snapshot.gpu.modelName : gpuDetailParts.joined(separator: " · "),
            "tone": snapshot.gpu.deviceUtilization.map { loadTone(percent: $0) } ?? "neutral",
        ]
        if gpuInt != nil {
            gpuCard["unit"] = "%"
        }
        if let gpuTemp = snapshot.sensors.gpuTempCelsius {
            gpuCard["badge"] = formatTemp(gpuTemp)
            gpuCard["badgeTone"] = tempTone(gpuTemp)
        }
        if caps.supportsChartRawScale && caps.supportsChartStyles && snapshot.history.rawGPUPercent.count >= 2 {
            gpuCard["sparkline"] = TelemetryAlgorithms.quantizeSeriesForJSON(snapshot.history.rawGPUPercent, decimals: 1, maxPoints: 120)
            var scaleObj: [String: Any] = [
                "mode": "raw",
                "unit": "%",
                "min": 0,
                "max": 100,
            ]
            if let timeAnchors { scaleObj["labels"] = timeAnchors }
            gpuCard["visual"] = [
                "curveStyle": "smooth",
                "series": "series3",
                "showGrid": true,
                "interactiveProbe": true,
                "scale": scaleObj,
            ]
        } else if snapshot.history.gpu.count >= 2 {
            gpuCard["sparkline"] = TelemetryAlgorithms.quantizeSeriesForJSON(snapshot.history.gpu, decimals: 3, maxPoints: 60)
        } else if let gpuUtil = snapshot.gpu.deviceUtilization {
            gpuCard["progress"] = min(1, max(0, gpuUtil / 100.0))
            gpuCard["visual"] = ["form": "track"]
        } else {
            gpuCard["visual"] = ["form": "readout"]
        }

        // Pre-compute unified memory composition so `m-mem.detail` avoids duplicating Swap / Compressed below it.
        let memComposition = caps.supportsComposition ? memoryCompositionBlock(snapshot: snapshot, locale: locale) : nil

        // Memory card: coherent polarity (`warning` on pressure 2, `critical` on pressure 4) + non-redundant detail.
        let memBadgeTone = snapshot.memory.pressureLevel >= 4 ? "critical" : (snapshot.memory.pressureLevel >= 2 ? "warning" : "neutral")
        let pressureStr = localizedPressure(snapshot.memory.pressureLevel, locale)
        var memDetailParts = ["\(formatBytes(snapshot.memory.usedBytes)) / \(formatBytes(snapshot.memory.totalBytes))"]
        if memComposition == nil {
            if snapshot.memory.swapUsedBytes > 0 {
                memDetailParts.append("Swap \(formatBytes(snapshot.memory.swapUsedBytes))")
            } else if snapshot.memory.compressedBytes >= 536_870_912 {
                memDetailParts.append(locale.text(
                    "压缩 \(formatBytes(snapshot.memory.compressedBytes))",
                    "Compressed \(formatBytes(snapshot.memory.compressedBytes))"
                ))
            } else if snapshot.memory.cachedBytes > 0 {
                memDetailParts.append(locale.text(
                    "缓存 \(formatBytes(snapshot.memory.cachedBytes))",
                    "Cached \(formatBytes(snapshot.memory.cachedBytes))"
                ))
            }
        }
        var memCard: [String: Any] = [
            "id": "m-mem",
            "label": locale.text("内存", "Memory"),
            "symbol": "memorychip",
            "value": "\(memInt)%",
            "unit": "%",
            "detail": memDetailParts.joined(separator: " · "),
            "progress": TelemetryAlgorithms.quantizeNumberForJSON(snapshot.memory.usedFraction, decimals: 3),
            "visual": ["form": "track"],
            "tone": memBadgeTone,
        ]
        if snapshot.memory.pressureLevel >= 2 {
            memCard["badge"] = locale.text("压力\(pressureStr)", pressureStr)
            memCard["badgeTone"] = memBadgeTone
        }

        var primaryCards: [[String: Any]] = [netCard, cpuCard, gpuCard, memCard]

        // Disk card: unified `usedFraction` + 16-segment LED bar + optical GB/TB unit + absorbs Disk I/O & SMART status.
        if let rootDisk = snapshot.disks.first {
            let avail = formatDiskBytesWithUnit(rootDisk.availableBytes)
            let usedPct = Int((rootDisk.usedFraction * 100).rounded())
            var diskDetailParts: [String] = [
                locale.text("共 \(formatDiskBytes(rootDisk.totalBytes))", "Total \(formatDiskBytes(rootDisk.totalBytes))"),
            ]
            let ioActive = (snapshot.diskIO.readBytesPerSec + snapshot.diskIO.writeBytesPerSec) >= 102_400
            if rootDisk.smartStatus == .failing {
                diskDetailParts.append(locale.text("SMART 异常", "SMART Failing"))
            } else if ioActive {
                diskDetailParts.append(locale.text(
                    "读 \(formatRate(snapshot.diskIO.readBytesPerSec, compact: true)) / 写 \(formatRate(snapshot.diskIO.writeBytesPerSec, compact: true))",
                    "R \(formatRate(snapshot.diskIO.readBytesPerSec, compact: true)) / W \(formatRate(snapshot.diskIO.writeBytesPerSec, compact: true))"
                ))
            } else if rootDisk.purgeableBytes >= 1_000_000_000 {
                diskDetailParts.append(locale.text(
                    "可清除 \(formatDiskBytes(rootDisk.purgeableBytes))",
                    "Purgeable \(formatDiskBytes(rootDisk.purgeableBytes))"
                ))
            }
            if rootDisk.smartStatus == .verified, let smartLabel = localizedSmart(rootDisk.smartStatus, locale) {
                diskDetailParts.append(smartLabel)
            }
            let pageDiskVisual: [String: Any] = caps.supportsChartStyles
                ? ["form": "segments", "segments": "auto", "thermalGradient": true]
                : ["form": "segments", "segments": 16]
            var diskCard: [String: Any] = [
                "id": "m-disk",
                "label": locale.text("可用空间", "Free Space"),
                "symbol": "internaldrive",
                "badge": "\(usedPct)% \(locale.text("已用", "used"))",
                "badgeTone": rootDisk.smartStatus == .failing ? "critical" : "neutral",
                "value": avail.value,
                "detail": diskDetailParts.joined(separator: " · "),
                "progress": TelemetryAlgorithms.quantizeNumberForJSON(rootDisk.usedFraction, decimals: 3),
                "visual": pageDiskVisual,
                "tone": diskTone(rootDisk),
            ]
            if !avail.unit.isEmpty {
                diskCard["unit"] = avail.unit
            }
            primaryCards.append(diskCard)
        }

        primaryCards.append(primarySixthCard(snapshot: snapshot, caps: caps, locale: locale))

        let updatesSection = environmentUpdatesBlocks(
            state: updates,
            options: options,
            expanded: updatesExpanded,
            locale: locale
        )

        blocks.append([
            "type": "metrics",
            "id": "page-metrics",
            "style": "bento",
            "items": primaryCards,
        ])

        // 2b. Host v2.8.0+ Unified Memory Composition Bar (`type: "composition"` with hover-linked legend)
        if let memComposition {
            blocks.append(memComposition)
        }

        // 2c. Conditional Local AI Runtimes (Ollama loaded models / LM Studio / llama.cpp / MLX / Docker / OrbStack)
        if let localAIBlock = localAIRuntimesBlock(snapshot: snapshot, supportsWashRows: caps.supportsChartStyles, locale: locale) {
            blocks.append(localAIBlock)
        }

        // 2d. Compact App-Grouped High-Usage Processes List immediately below telemetry cockpit for direct diagnosis
        let runawayByPID = Dictionary(uniqueKeysWithValues: snapshot.processAlerts.map { ($0.pid, $0) })
        let topPageProcs = Array(snapshot.topProcesses.prefix(6))
        let pagePeakCPU = max(100.0, topPageProcs.map(\.cpuPercent).max() ?? 100.0)
        let pagePeakRSS = max(Double(snapshot.memory.totalBytes) * 0.25, Double(topPageProcs.map(\.rssBytes).max() ?? 1))
        var procRows: [[String: Any]] = topPageProcs.map { proc in
            let runaway = runawayByPID[proc.pid]
            let cpuStr = String(format: "%.1f%%", proc.cpuPercent)
            let memStr = formatBytes(proc.rssBytes)
            let secondaryValue = options.processSort == "memory" ? cpuStr : memStr
            let primaryValue = options.processSort == "memory" ? memStr : cpuStr
            let subtitleText = proc.processCount > 1
                ? locale.text("\(proc.processCount) 个进程", "\(proc.processCount) procs")
                : "PID \(proc.pid)"
            let fraction: Double = options.processSort == "memory"
                ? min(1.0, max(0.03, Double(proc.rssBytes) / max(1.0, pagePeakRSS)))
                : min(1.0, max(0.03, proc.cpuPercent / pagePeakCPU))
            var row: [String: Any] = [
                "id": stableProcessRowID(prefix: "proc", proc: proc),
                "symbol": processSymbol(for: proc.name),
                "title": proc.name,
                "subtitle": subtitleText,
                "secondaryValue": secondaryValue,
                "value": primaryValue,
                "progress": TelemetryAlgorithms.quantizeNumberForJSON(fraction, decimals: 3),
                "visual": ["form": caps.supportsChartStyles ? "wash" : "track"],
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
            var zombieRow: [String: Any] = [
                "id": "proc-zombies",
                "symbol": "exclamationmark.triangle",
                "title": locale.text("僵尸进程", "Zombie Processes"),
                "subtitle": parentsText.isEmpty
                    ? locale.text("未回收子进程", "Unreaped child processes")
                    : locale.text("父进程 \(parentsText)", "Parent \(parentsText)"),
                "secondaryValue": locale.text("Z 状态", "State Z"),
                "value": locale.text("\(snapshot.zombieCount) 个", "\(snapshot.zombieCount)"),
                "visual": ["form": "readout"],
            ]
            if snapshot.zombieCount >= 5 {
                zombieRow["badge"] = locale.text("偏多", "High")
                zombieRow["badgeTone"] = "warning"
            }
            procRows.append(zombieRow)
        }

        // Anchor sort toggle cleanly inside `page-processes` footer row (v2.8.1 Principle 4: zero floating action bar).
        let nudgeMemorySort = options.processSort != "memory" && snapshot.memory.pressureLevel >= 2
        let sortRowTitle: String = if options.processSort == "memory" {
            locale.text("当前按内存排序", "Sorted by Memory")
        } else if nudgeMemorySort {
            locale.text("内存压力偏高，建议按内存排查", "High memory pressure · inspect by memory")
        } else {
            locale.text("当前按 CPU 排序", "Sorted by CPU")
        }
        procRows.append([
            "id": "proc-toggle-sort",
            "symbol": "arrow.up.arrow.down",
            "title": sortRowTitle,
            "visual": ["form": "readout"],
            "action": [
                "id": "toggle-sort",
                "title": options.processSort == "memory"
                    ? locale.text("按 CPU", "By CPU")
                    : locale.text("按内存", "By Memory"),
                "style": nudgeMemorySort ? "secondary" : "quiet",
            ],
        ])

        var procTitleParts = [
            options.processSort == "memory"
                ? locale.text("高内存应用", "Top Memory Apps")
                : locale.text("高占用应用", "Top Apps"),
        ]
        let aiFP = snapshot.aiProcessFootprint
        if aiFP.appCount > 0 && (aiFP.totalRSSBytes >= 50 * 1_048_576 || aiFP.totalCPUPercent >= 1.0) {
            if aiFP.totalCPUPercent >= 10.0 && options.processSort != "memory" {
                procTitleParts.append(locale.text(
                    "AI 工具 \(Int(aiFP.totalCPUPercent.rounded()))% · \(formatBytes(aiFP.totalRSSBytes))",
                    "AI Tools \(Int(aiFP.totalCPUPercent.rounded()))% · \(formatBytes(aiFP.totalRSSBytes))"
                ))
            } else {
                procTitleParts.append(locale.text(
                    "AI 工具 \(formatBytes(aiFP.totalRSSBytes))",
                    "AI Tools \(formatBytes(aiFP.totalRSSBytes))"
                ))
            }
        }
        blocks.append([
            "type": "list",
            "id": "page-processes",
            "title": procTitleParts.joined(separator: " · "),
            "layout": "compact",
            "rows": procRows,
        ])

        // ━━━ Layer 3: AI Environment Maintenance & Governance (Storage + AI Software & CLIs) ━━━
        let aiStorageBlocks = aiStorageGovernanceBlocks(
            state: aiStorage,
            expanded: aiStorageExpanded,
            supportsFormAction: effectiveFormAction,
            supportsWashRows: caps.supportsChartStyles,
            locale: locale,
            now: now
        )
        if !aiStorageBlocks.isEmpty {
            blocks.append(contentsOf: aiStorageBlocks)
        }

        if !updatesSection.blocks.isEmpty {
            blocks.append(contentsOf: updatesSection.blocks)
        }

        // ━━━ Layer 4: Deep Hardware Micro-View & Peripherals (Per-Core VU Matrix + Extra Volumes / BT) ━━━
        if effectiveBarsBlock, !snapshot.cpu.perCoreUsage.isEmpty {
            let coreSlice = Array(snapshot.cpu.perCoreUsage.prefix(32))
            let peakCorePct = coreSlice.max() ?? 0
            let hottestIndex = peakCorePct >= 25.0 ? coreSlice.firstIndex(of: peakCorePct) : nil
            let coreItems: [[String: Any]] = coreSlice.enumerated().map { idx, pct in
                let rounded = Int(pct.rounded())
                var item: [String: Any] = [
                    "id": "core-\(idx)",
                    "label": "C\(idx + 1)",
                    "fraction": TelemetryAlgorithms.quantizeNumberForJSON(min(1.0, max(0.0, pct / 100.0)), decimals: 3),
                    "valueText": "\(rounded)%",
                    "tone": loadTone(percent: pct),
                ]
                if caps.supportsChartStyles && caps.supportsChartRawScale {
                    item["value"] = TelemetryAlgorithms.quantizeNumberForJSON(min(100.0, max(0.0, pct)), decimals: 1)
                    if idx == hottestIndex {
                        item["highlight"] = true
                    }
                }
                return item
            }
            var barsBlock: [String: Any] = [
                "type": "bars",
                "id": "page-cpu-cores",
                "title": locale.text("CPU 各核心负载", "Per-Core CPU Load"),
                "subtitle": locale.text(
                    "\(localizedTopology(snapshot.cpu, locale)) · 平均 \(cpuInt)%",
                    "\(localizedTopology(snapshot.cpu, locale)) · Avg \(cpuInt)%"
                ),
                "items": coreItems,
            ]
            if caps.supportsChartStyles && caps.supportsChartRawScale {
                barsBlock["visual"] = [
                    "barStyle": "skyline",
                    "thermalGradient": true,
                    "showBenchmark": true,
                    "interactiveProbe": true,
                    "series": "series1",
                ]
                barsBlock["scale"] = [
                    "mode": "raw",
                    "unit": "%",
                    "min": 0,
                    "max": 100,
                    "benchmark": TelemetryAlgorithms.quantizeNumberForJSON(snapshot.cpu.usagePercent, decimals: 1),
                    "benchmarkLabel": locale.text("均值", "Avg"),
                ]
            }
            blocks.append(barsBlock)
        }

        let hasHeaderUpdateAction = updates.pendingUpdateCount > 0 || updates.isUpdating
        if let peripheralsBlock = peripheralsListBlock(
            snapshot: snapshot,
            displayPower: displayPower,
            showKeepAwakeRow: hasHeaderUpdateAction,
            supportsWashRows: caps.supportsChartStyles,
            locale: locale,
            now: now
        ) {
            blocks.append(peripheralsBlock)
        }

        // Concise Hardware Subtitle (max 4 scannable facts + live keep-awake indicator)
        var subtitleParts = [
            snapshot.hardware.chipName,
            formatBytes(snapshot.memory.totalBytes),
            snapshot.hardware.osVersion,
        ]
        if displayPower.keepAwakeEnabled {
            if let pauseReason = displayPower.keepAwakePauseReason {
                subtitleParts.append(pauseReason.localizedLabel(locale))
            } else {
                subtitleParts.append(locale.text("屏幕常亮中", "Keep Awake On"))
            }
        } else if snapshot.hardware.uptimeSeconds > 0 {
            subtitleParts.append(locale.text(
                "已运行 \(localizedUptime(snapshot.hardware.uptimeSeconds, locale))",
                "Up \(localizedUptime(snapshot.hardware.uptimeSeconds, locale))"
            ))
        }

        // Anchored `headerActions` (strictly <= 2 buttons, <= 275pt across zh-Hans & en):
        // - Pending updates: `[一键更新 (N) (primary)]` + `[一键优化 (secondary)]` (Keep Awake docks into `page-peripherals`).
        // - Steady state: `[一键优化 (primary)]` + `[屏幕常亮 (secondary)]` (zero floating quick-controls bar below header!).
        var headerActions: [[String: Any]] = []
        if hasHeaderUpdateAction {
            headerActions.append([
                "id": "update-all",
                "title": updates.isUpdating
                    ? locale.text("更新中…", "Updating…")
                    : locale.text("一键更新 (\(updates.pendingUpdateCount))", "Update (\(updates.pendingUpdateCount))"),
                "systemImage": updates.isUpdating ? "arrow.triangle.2.circlepath" : "arrow.down.circle",
                "style": updates.isUpdating ? "secondary" : "primary",
            ])
            headerActions.append([
                "id": "optimize-now",
                "title": optimization.isRunning
                    ? locale.text("优化中…", "Optimizing…")
                    : locale.text("一键优化", "Optimize"),
                "systemImage": optimization.isRunning ? "arrow.triangle.2.circlepath" : "wrench.and.screwdriver",
                "style": "secondary",
            ])
        } else {
            headerActions.append([
                "id": "optimize-now",
                "title": optimization.isRunning
                    ? locale.text("优化中…", "Optimizing…")
                    : locale.text("一键优化", "Optimize"),
                "systemImage": optimization.isRunning ? "arrow.triangle.2.circlepath" : "wrench.and.screwdriver",
                "style": optimization.isRunning ? "secondary" : "primary",
            ])
            let headerAwakeTitle: String
            let headerAwakeSymbol: String
            let headerAwakeStyle: String
            if displayPower.keepAwakeEnabled {
                if displayPower.keepAwakePauseReason != nil {
                    headerAwakeTitle = locale.text("常亮暂停", "Awake Paused")
                    headerAwakeSymbol = "cup.and.saucer"
                    headerAwakeStyle = "quiet"
                } else if let dur = displayPower.formattedAwakeDuration(now: now, locale: locale) {
                    headerAwakeTitle = locale.text("常亮中 · \(dur)", "Awake · \(dur)")
                    headerAwakeSymbol = "cup.and.saucer.fill"
                    headerAwakeStyle = "secondary"
                } else {
                    headerAwakeTitle = locale.text("常亮中", "Awake On")
                    headerAwakeSymbol = "cup.and.saucer.fill"
                    headerAwakeStyle = "secondary"
                }
            } else {
                headerAwakeTitle = locale.text("屏幕常亮", "Keep Awake")
                headerAwakeSymbol = "cup.and.saucer"
                headerAwakeStyle = "secondary"
            }
            headerActions.append([
                "id": "toggle-keep-awake",
                "title": headerAwakeTitle,
                "systemImage": headerAwakeSymbol,
                "style": headerAwakeStyle,
            ])
        }

        return [
            "title": localizedPluginName(locale),
            "subtitle": subtitleParts.joined(separator: " · "),
            "headerActions": headerActions,
            "blocks": blocks,
            "refreshedAt": formatISO8601(snapshot.timestamp),
        ]
    }

    /// Adaptive 6th Bento card on the main page:
    /// - Laptop: 12-tick precision battery dial (`ring` + `showsValue: true`) + system power & remaining time / health
    /// - Desktop with live power: total system watts (`sparkline` + `unit: "W"`) + fan RPM badge & thermal state
    /// - Desktop with fan only: fan RPM (`segments: 12` + `unit: "RPM"`)
    /// - Fallback: thermal & load pure `readout`
    private static func primarySixthCard(
        snapshot: MacSystemSnapshot,
        caps: HostUICapabilities,
        locale: MonitorLocale
    ) -> [String: Any] {
        let p = snapshot.power
        let thermalStr = localizedThermal(snapshot.cpu.thermalState, locale)
        let loadPrefix = locale.text("负载", "Load")

        if p.hasBattery, let pct = p.batteryPercent {
            let batState = localizedBatteryState(p, locale)
            var details: [String] = []
            if let watts = p.systemPowerWatts {
                details.append(locale.text("整机 \(formatWatts(watts))", "Sys \(formatWatts(watts))"))
            }
            if let drainW = p.pluggedInDrainWatts {
                details.append(locale.text("净耗 \(formatWatts(drainW))", "Net -\(formatWatts(drainW))"))
            } else if let rem = p.timeRemainingMinutes {
                let dur = localizedDurationMinutes(rem, locale)
                details.append(p.isCharging
                    ? locale.text("\(dur)充满", "\(dur) to full")
                    : locale.text("余 \(dur)", "\(dur) left"))
            } else if let health = p.healthPercent {
                details.append(locale.text("健康 \(health)%", "Health \(health)%"))
            }
            if details.isEmpty {
                details.append(locale.text("温控\(thermalStr)", "Thermal \(thermalStr)"))
            }
            let badgeTone: String = if p.isPluggedInDraining {
                "warning"
            } else if p.isCharging {
                "success"
            } else {
                batteryTone(percent: pct)
            }
            let ringVisual: [String: Any] = caps.supportsChartStyles
                ? ["form": "ring", "dialStyle": "arc270", "cardLayout": "split", "showTicks": true, "showsValue": true]
                : ["form": "ring", "showsValue": true]
            let batteryCardTone: String = if pct <= 15 && !p.isCharging {
                "critical"
            } else if p.isPluggedInDraining || (!p.isCharging && pct <= 25) {
                "warning"
            } else {
                "neutral"
            }
            return [
                "id": "m-power",
                "label": locale.text("电池", "Battery"),
                "symbol": batterySymbol(percent: pct, isCharging: p.isCharging),
                "badge": batState,
                "badgeTone": badgeTone,
                "value": "\(pct)%",
                "unit": "%",
                "progress": Double(pct) / 100.0,
                "visual": ringVisual,
                "detail": details.joined(separator: " · "),
                "tone": batteryCardTone,
            ]
        }

        if let watts = p.systemPowerWatts {
            let w = formatWattsWithUnit(watts)
            var card: [String: Any] = [
                "id": "m-power",
                "label": locale.text("整机功耗", "System Power"),
                "symbol": "bolt",
                "value": w.value,
                "tone": snapshot.cpu.thermalState == .nominal ? "neutral" : snapshot.cpu.thermalState.tone,
            ]
            if !w.unit.isEmpty {
                card["unit"] = w.unit
            }
            if let fan = snapshot.sensors.fans.first {
                card["badge"] = "\(formatRPM(fan.actualRPM)) RPM"
                card["badgeTone"] = fan.speedPercent >= 75 ? "warning" : "neutral"
                card["detail"] = locale.text(
                    "风扇 \(fan.speedPercent)% · 温控\(thermalStr)",
                    "Fan \(fan.speedPercent)% · Thermal \(thermalStr)"
                )
            } else {
                if snapshot.cpu.thermalState != .nominal {
                    card["badge"] = thermalStr
                    card["badgeTone"] = snapshot.cpu.thermalState.tone
                }
                card["detail"] = String(
                    format: "%@ %.2f / %.2f · %@",
                    loadPrefix,
                    snapshot.cpu.load1,
                    snapshot.cpu.load5,
                    locale.text("温控\(thermalStr)", "Thermal \(thermalStr)")
                )
            }
            // Row Weight Parity (v2.8.1 Principle 2): Row 2 (`m-mem`, `m-disk`, `m-power`) keeps compact ~82–90pt gauges
            // on v2.8.0+ instead of a 46pt sparkline that would leave ~40pt dead whitespace under `m-mem` and `m-disk`.
            if caps.supportsChartStyles {
                card["progress"] = TelemetryAlgorithms.quantizeNumberForJSON(min(1.0, max(0.0, watts / 100.0)), decimals: 3)
                card["visual"] = ["form": "segments", "segments": "auto", "thermalGradient": true]
            } else if snapshot.history.powerWatts.count >= 2 {
                card["sparkline"] = TelemetryAlgorithms.quantizeSeriesForJSON(snapshot.history.powerWatts, decimals: 3, maxPoints: 60)
            } else {
                card["visual"] = ["form": "readout"]
            }
            return card
        }

        if let fan = snapshot.sensors.fans.first {
            let detail = fan.maxRPM > 0
                ? locale.text("上限 \(formatRPM(fan.maxRPM)) RPM · 温控\(thermalStr)", "Max \(formatRPM(fan.maxRPM)) RPM · Thermal \(thermalStr)")
                : locale.text("自动调节 · 温控\(thermalStr)", "Auto · Thermal \(thermalStr)")
            return [
                "id": "m-fan",
                "label": locale.text("风扇", "Fan"),
                "symbol": "fan",
                "badge": "\(fan.speedPercent)%",
                "badgeTone": fan.speedPercent >= 75 ? "warning" : "neutral",
                "value": "\(formatRPM(fan.actualRPM)) RPM",
                "unit": "RPM",
                "detail": detail,
                "progress": fan.speedFraction,
                "visual": ["form": "segments", "segments": 12],
                "tone": fan.speedPercent >= 75 ? "warning" : "neutral",
            ]
        }

        return [
            "id": "m-power",
            "label": locale.text("温控与负载", "Thermals"),
            "symbol": "thermometer.medium",
            "value": thermalStr,
            "visual": ["form": "readout"],
            "detail": locale.text(
                String(format: "外接电源 · 负载 %.2f / %.2f", snapshot.cpu.load1, snapshot.cpu.load5),
                String(format: "AC Power · Load %.2f / %.2f", snapshot.cpu.load1, snapshot.cpu.load5)
            ),
            "tone": snapshot.cpu.thermalState == .nominal ? "neutral" : snapshot.cpu.thermalState.tone,
        ]
    }

    /// Adaptive 4th Bento card for the 380pt menu bar popover (strictly 3-row card, zero `detail`):
    /// 1. Urgent low-battery Bluetooth device (<= 25%) always surfaces immediately
    /// 2. Laptop (`hasBattery`): Mac battery percentage + live state / remaining time / wattage
    /// 3. Desktop with battery-reporting Bluetooth device: lowest-battery peripheral with CJK-truncated badge
    /// 4. Desktop with live power watts: total system power (`W`) + fan RPM badge (avoids useless "蓝牙 0 台")
    /// 5. Fallback: connected Bluetooth device count if any, else thermal readout
    private static func popoverFourthCard(snapshot: MacSystemSnapshot, locale: MonitorLocale) -> [String: Any] {
        let batteryDevices = snapshot.bluetoothDevices.filter { $0.batteryPercent != nil }
        let lowestBattery = batteryDevices.min { ($0.batteryPercent ?? 100) < ($1.batteryPercent ?? 100) }

        func makeBTBatteryCard(_ dev: BluetoothDeviceSnapshot, pct: Int) -> [String: Any] {
            let shortName = truncateDisplayWidth(dev.name, maxUnits: 12)
            let btTone = batteryTone(percent: pct)
            return [
                "id": "pm-bt",
                "label": locale.text("蓝牙", "Bluetooth"),
                "symbol": bluetoothSymbol(typeLabel: dev.typeLabel, name: dev.name),
                "badge": batteryDevices.count > 1 ? "\(shortName) +\(batteryDevices.count - 1)" : shortName,
                "badgeTone": btTone,
                "value": "\(pct)%",
                "unit": "%",
                "progress": Double(pct) / 100.0,
                "visual": ["form": "track"],
                "tone": btTone,
            ]
        }

        // 1. Urgent low Bluetooth battery (<= 25%) takes priority on both laptop and desktop
        if let dev = lowestBattery, let pct = dev.batteryPercent, pct <= 25 {
            return makeBTBatteryCard(dev, pct: pct)
        }

        // 2. Laptop: show Mac battery level & charging/draining/remaining badge
        let p = snapshot.power
        if p.hasBattery, let pct = p.batteryPercent {
            let badgeText: String
            let badgeTone: String
            if p.isPluggedInDraining {
                badgeText = locale.text("耗电中", "Draining")
                badgeTone = "warning"
            } else if p.isCharging {
                badgeText = locale.text("充电中", "Charging")
                badgeTone = "success"
            } else if let rem = p.timeRemainingMinutes, !p.isPluggedIn {
                let dur = localizedDurationMinutes(rem, locale)
                badgeText = locale.text("余 \(dur)", "\(dur) left")
                badgeTone = batteryTone(percent: pct)
            } else if let watts = p.systemPowerWatts {
                badgeText = formatWatts(watts)
                badgeTone = "neutral"
            } else {
                badgeText = localizedBatteryState(p, locale)
                badgeTone = batteryTone(percent: pct)
            }
            let laptopTone: String = if pct <= 15 && !p.isCharging {
                "critical"
            } else if p.isPluggedInDraining || (!p.isCharging && pct <= 25) {
                "warning"
            } else {
                "neutral"
            }
            return [
                "id": "pm-power",
                "label": locale.text("电池", "Battery"),
                "symbol": batterySymbol(percent: pct, isCharging: p.isCharging),
                "badge": badgeText,
                "badgeTone": badgeTone,
                "value": "\(pct)%",
                "unit": "%",
                "progress": Double(pct) / 100.0,
                "visual": ["form": "track"],
                "tone": laptopTone,
            ]
        }

        // 3. Desktop with battery-reporting Bluetooth device
        if let dev = lowestBattery, let pct = dev.batteryPercent {
            return makeBTBatteryCard(dev, pct: pct)
        }

        // 4. Desktop without battery-reporting Bluetooth: show live System Power (W) with compact track for Row 2 parity with `pm-disk`
        if let watts = p.systemPowerWatts {
            let w = formatWattsWithUnit(watts)
            var card: [String: Any] = [
                "id": "pm-power",
                "label": locale.text("整机功耗", "Power"),
                "symbol": "bolt",
                "value": w.value,
                "progress": TelemetryAlgorithms.quantizeNumberForJSON(min(1.0, max(0.0, watts / 100.0)), decimals: 3),
                "visual": ["form": "track"],
                "tone": snapshot.cpu.thermalState == .nominal ? "neutral" : snapshot.cpu.thermalState.tone,
            ]
            if !w.unit.isEmpty {
                card["unit"] = w.unit
            }
            if let fan = snapshot.sensors.fans.first {
                card["badge"] = "\(formatRPM(fan.actualRPM)) RPM"
                card["badgeTone"] = fan.speedPercent >= 75 ? "warning" : "neutral"
            } else if snapshot.cpu.thermalState != .nominal {
                card["badge"] = localizedThermal(snapshot.cpu.thermalState, locale)
                card["badgeTone"] = snapshot.cpu.thermalState.tone
            }
            return card
        }

        // 5. Fallback: connected Bluetooth count if present, otherwise thermal readout
        if !snapshot.bluetoothDevices.isEmpty {
            let devUnit = locale.text("台", "dev")
            return [
                "id": "pm-bt",
                "label": locale.text("蓝牙", "Bluetooth"),
                "symbol": "dot.radiowaves.left.and.right",
                "value": "\(snapshot.bluetoothDevices.count) \(devUnit)",
                "unit": devUnit,
                "tone": "neutral",
                "visual": ["form": "readout"],
            ]
        }

        return [
            "id": "pm-power",
            "label": locale.text("温控", "Thermal"),
            "symbol": "thermometer.medium",
            "value": localizedThermal(snapshot.cpu.thermalState, locale),
            "tone": snapshot.cpu.thermalState == .nominal ? "neutral" : snapshot.cpu.thermalState.tone,
            "visual": ["form": "readout"],
        ]
    }

    /// Produces a stable row ID for process lists so multi-process `.app` bundles (whose lead Renderer PID
    /// swaps frequently) keep identical IDs across ticks, enabling Host v2.8.0's `230ms` in-place damped transitions.
    public static func stableProcessRowID(prefix: String, proc: ProcessSnapshot) -> String {
        if proc.processCount > 1 || TelemetryAlgorithms.extractAppBundleName(fromCommand: proc.command) != nil {
            let slug = proc.name.lowercased().replacingOccurrences(of: " ", with: "-")
            return "\(prefix)-app-\(slug)"
        }
        return "\(prefix)-\(proc.name)-\(proc.pid)"
    }

    /// Host v2.8.0 `type: "composition"` stacked bar for Apple Silicon Unified Memory breakdown
    /// (App / Wired+VRAM / Compressed / Cached / Available) with bidirectional hover-linked legend.
    private static func memoryCompositionBlock(snapshot: MacSystemSnapshot, locale: MonitorLocale) -> [String: Any]? {
        let mem = snapshot.memory
        guard mem.totalBytes > 0 else { return nil }
        let accounted = mem.appBytes &+ mem.wiredBytes &+ mem.compressedBytes
        guard accounted > 0 else { return nil }

        let usedPlusCached = min(mem.totalBytes, accounted &+ mem.cachedBytes)
        let freeBytes = mem.totalBytes >= usedPlusCached ? mem.totalBytes - usedPlusCached : 0
        let gbDivisor = 1_073_741_824.0

        var segments: [[String: Any]] = []
        func appendSegment(id: String, labelZh: String, labelEn: String, detailZh: String, detailEn: String, bytes: UInt64, series: String) {
            guard bytes >= 32 * 1_048_576 else { return } // Ignore tiny <32 MB noise slices
            segments.append([
                "id": id,
                "label": locale.text(labelZh, labelEn),
                "value": TelemetryAlgorithms.quantizeNumberForJSON(Double(bytes) / gbDivisor, decimals: 2),
                "valueText": formatBytes(bytes),
                "detail": locale.text(detailZh, detailEn),
                "series": series,
            ])
        }

        appendSegment(
            id: "mem-app",
            labelZh: "活跃应用", labelEn: "App",
            detailZh: "应用进程常驻内存", detailEn: "Active application memory",
            bytes: mem.appBytes, series: "series1"
        )
        appendSegment(
            id: "mem-wired",
            labelZh: "联动与显存", labelEn: "Wired",
            detailZh: "内核与共享显存不可换出页", detailEn: "Kernel & shared GPU wired memory",
            bytes: mem.wiredBytes, series: "series2"
        )
        appendSegment(
            id: "mem-compressed",
            labelZh: "压缩内存", labelEn: "Compressed",
            detailZh: "已压缩驻留内存", detailEn: "Compressed resident pages",
            bytes: mem.compressedBytes, series: "series3"
        )
        appendSegment(
            id: "mem-cached",
            labelZh: "文件缓存", labelEn: "Cached",
            detailZh: "系统可即时回收的缓存", detailEn: "Reclaimable file cache",
            bytes: mem.cachedBytes, series: "series4"
        )
        appendSegment(
            id: "mem-free",
            labelZh: "空闲", labelEn: "Free",
            detailZh: "立即可用物理内存", detailEn: "Immediately free RAM",
            bytes: freeBytes, series: "series5"
        )
        guard segments.count >= 2 else { return nil }

        let pressureStr = localizedPressure(mem.pressureLevel, locale)
        var subParts = [locale.text("内存压力\(pressureStr)", "Pressure \(pressureStr)")]
        if mem.swapUsedBytes > 0 {
            subParts.append("Swap \(formatBytes(mem.swapUsedBytes))")
        }
        return [
            "type": "composition",
            "id": "page-memory-composition",
            "title": locale.text("统一内存构成", "Unified Memory Breakdown"),
            "subtitle": subParts.joined(separator: " · "),
            "totalText": "\(formatBytes(mem.usedBytes)) / \(formatBytes(mem.totalBytes))",
            "segments": segments,
        ]
    }

    /// Conditional Layer 2 list showing running local AI inference runtimes & dev container engines
    /// (Ollama loaded models/VRAM, LM Studio, llama.cpp, MLX, vLLM, ComfyUI, OrbStack, Docker).
    /// Returns `nil` when none are running so idle pages stay completely noise-free.
    private static func localAIRuntimesBlock(
        snapshot: MacSystemSnapshot,
        supportsWashRows: Bool = false,
        locale: MonitorLocale
    ) -> [String: Any]? {
        guard !snapshot.localAIRuntimes.isEmpty else { return nil }
        let visible = Array(snapshot.localAIRuntimes.prefix(6))
        let totalMem = snapshot.localAIRuntimes.reduce(UInt64(0)) { $0 &+ $1.effectiveMemoryBytes }
        let totalRAM = max(UInt64(1), snapshot.memory.totalBytes)

        let rows: [[String: Any]] = visible.map { rt in
            let memBytes = rt.effectiveMemoryBytes
            let fraction = min(1.0, max(0.03, Double(memBytes) / Double(totalRAM)))
            var subtitleParts: [String] = []
            if !rt.loadedModels.isEmpty {
                let modelPreview = rt.loadedModels.prefix(2).map { model -> String in
                    let mBytes = model.vramBytes > 0 ? model.vramBytes : model.sizeBytes
                    return mBytes >= 1_048_576 ? "\(model.name) (\(formatBytes(mBytes)))" : model.name
                }.joined(separator: " · ")
                let more = rt.loadedModels.count > 2 ? locale.text(" 等", "…") : ""
                subtitleParts.append(locale.text("已加载 \(modelPreview)\(more)", "Loaded \(modelPreview)\(more)"))
            } else if rt.id == "ollama" {
                subtitleParts.append(locale.text("服务运行中 · 未加载模型", "Service ready · no model loaded"))
            } else if rt.processCount > 1 {
                subtitleParts.append(locale.text("\(rt.processCount) 个进程", "\(rt.processCount) procs"))
            } else {
                subtitleParts.append(locale.text("运行中", "Running"))
            }
            // Fold active CPU % into subtitle so every row maintains one strictly aligned right-hand memory column.
            if rt.cpuPercent >= 1.0 {
                subtitleParts.append("CPU \(Int(rt.cpuPercent.rounded()))%")
            }

            var row: [String: Any] = [
                "id": "local-ai-\(rt.id)",
                "symbol": rt.symbol,
                "title": rt.name,
                "subtitle": subtitleParts.joined(separator: " · "),
                "value": formatBytes(memBytes),
                "progress": TelemetryAlgorithms.quantizeNumberForJSON(fraction, decimals: 3),
                "visual": ["form": supportsWashRows ? "wash" : "track"],
            ]
            if !rt.loadedModels.isEmpty {
                row["badge"] = locale.text("\(rt.loadedModels.count) 模型", "\(rt.loadedModels.count) loaded")
                row["badgeTone"] = "accent"
            } else if let port = rt.port {
                row["badge"] = ":\(port)"
                row["badgeTone"] = "neutral"
            }
            return row
        }

        let title = totalMem >= 1_048_576
            ? locale.text("本地 AI 运行时 · 共占 \(formatBytes(totalMem))", "Local AI Runtimes · \(formatBytes(totalMem))")
            : locale.text("本地 AI 运行时", "Local AI Runtimes")
        return [
            "type": "list",
            "id": "page-local-ai",
            "title": title,
            "layout": "compact",
            "rows": rows,
        ]
    }

    /// Compact list for hardware display/power controls, additional mounted volumes (`disks.dropFirst()`),
    /// and connected Bluetooth peripherals — anchoring external display and fallback Keep Awake controls
    /// cleanly inside rows instead of floating action strips (v2.8.1 Principle 4).
    private static func peripheralsListBlock(
        snapshot: MacSystemSnapshot,
        displayPower: DisplayPowerState,
        showKeepAwakeRow: Bool,
        supportsWashRows: Bool = false,
        locale: MonitorLocale,
        now: Date
    ) -> [String: Any]? {
        let extraDisks = Array(snapshot.disks.dropFirst().prefix(5))
        let btDevices = Array(snapshot.bluetoothDevices.prefix(6))
        let hasDisplayControls = displayPower.hasAnyExternalDisplay || showKeepAwakeRow
        guard hasDisplayControls || !extraDisks.isEmpty || !btDevices.isEmpty else { return nil }

        let sectionCount = (hasDisplayControls ? 1 : 0) + (!extraDisks.isEmpty ? 1 : 0) + (!btDevices.isEmpty ? 1 : 0)
        let useTree = sectionCount >= 2
        var rows: [[String: Any]] = []

        func makeDisplayControlRows(indentLevel: Int) -> [[String: Any]] {
            var controlRows: [[String: Any]] = []
            if showKeepAwakeRow {
                let awakeValue: String
                let awakeSub: String
                let awakeSymbol: String
                if displayPower.keepAwakeEnabled {
                    if let reason = displayPower.keepAwakePauseReason {
                        awakeValue = locale.text("已暂停", "Paused")
                        awakeSub = reason.localizedLabel(locale)
                        awakeSymbol = "cup.and.saucer"
                    } else if let dur = displayPower.formattedAwakeDuration(now: now, locale: locale) {
                        awakeValue = locale.text("常亮中", "On")
                        awakeSub = locale.text("已持续 \(dur)", "Active for \(dur)")
                        awakeSymbol = "cup.and.saucer.fill"
                    } else {
                        awakeValue = locale.text("常亮中", "On")
                        awakeSub = locale.text("低电量或过热时自动保护暂停", "Auto-pauses on low battery or high heat")
                        awakeSymbol = "cup.and.saucer.fill"
                    }
                } else {
                    awakeValue = locale.text("关闭", "Off")
                    awakeSub = locale.text("防止长时间任务息屏（带安全保护）", "Prevent display sleep during long AI runs")
                    awakeSymbol = "cup.and.saucer"
                }
                var row: [String: Any] = [
                    "id": "periph-keep-awake",
                    "symbol": awakeSymbol,
                    "title": locale.text("屏幕常亮", "Keep Screen Awake"),
                    "subtitle": awakeSub,
                    "value": awakeValue,
                    "visual": ["form": "readout"],
                    "action": [
                        "id": "toggle-keep-awake",
                        "title": displayPower.keepAwakeEnabled ? locale.text("关闭", "Disable") : locale.text("开启", "Enable"),
                        "style": "secondary",
                    ],
                ]
                if indentLevel > 0 { row["indentLevel"] = indentLevel }
                controlRows.append(row)
            }

            if displayPower.hasAnyExternalDisplay {
                let extDisabled = displayPower.externalDisplaySessionDisabled
                let namesPreview = displayPower.externalDisplayNames.prefix(2).joined(separator: " · ")
                let subtitle: String
                if extDisabled {
                    subtitle = namesPreview.isEmpty
                        ? locale.text("视频输出已关闭 · 供电与扩展坞保持连接", "Video off · USB-C power & dock connected")
                        : locale.text("\(namesPreview) · 视频输出已关闭", "\(namesPreview) · Video off")
                } else if displayPower.supportsSessionExternalToggle {
                    subtitle = namesPreview.isEmpty
                        ? locale.text("可单独关闭外接屏视频输出，保留供电与扩展坞", "Toggle external video while keeping power & dock")
                        : locale.text("\(namesPreview) · 可单独开关视频输出", "\(namesPreview) · Session video toggle")
                } else {
                    subtitle = namesPreview.isEmpty
                        ? locale.text("单屏模式 · 熄屏后移动鼠标或按键唤醒", "Single display · move mouse or press key to wake")
                        : locale.text("\(namesPreview) · 熄屏后按键唤醒", "\(namesPreview) · Move mouse or key to wake")
                }
                let actionTitle: String = if extDisabled {
                    locale.text("开启外接屏", "Display On")
                } else if displayPower.supportsSessionExternalToggle {
                    locale.text("关闭外接屏", "Display Off")
                } else {
                    locale.text("关闭屏幕", "Sleep Display")
                }
                let statusValue: String = if extDisabled {
                    locale.text("已关闭", "Off")
                } else if displayPower.activeExternalDisplayCount > 1 {
                    locale.text("\(displayPower.activeExternalDisplayCount) 台活跃", "\(displayPower.activeExternalDisplayCount) active")
                } else {
                    locale.text("已连接", "Active")
                }
                var row: [String: Any] = [
                    "id": "periph-external-display",
                    "symbol": extDisabled ? "display" : (displayPower.supportsSessionExternalToggle ? "display" : "moon.zzz"),
                    "title": locale.text("外接显示器", "External Display"),
                    "subtitle": subtitle,
                    "value": statusValue,
                    "visual": ["form": "readout"],
                    "action": [
                        "id": "toggle-external-display",
                        "title": actionTitle,
                        "style": "secondary",
                    ],
                ]
                if extDisabled {
                    row["badge"] = locale.text("仅供电", "Power Only")
                    row["badgeTone"] = "accent"
                }
                if indentLevel > 0 { row["indentLevel"] = indentLevel }
                controlRows.append(row)
            }
            return controlRows
        }

        func makeDiskRow(_ disk: DiskSnapshot, indentLevel: Int) -> [String: Any] {
            let usedPct = Int((disk.usedFraction * 100).rounded())
            var subParts = [
                disk.isExternal ? locale.text("外置卷", "External") : locale.text("内置卷", "Internal"),
                locale.text("共 \(formatDiskBytes(disk.totalBytes))", "Total \(formatDiskBytes(disk.totalBytes))"),
            ]
            if let smartLabel = localizedSmart(disk.smartStatus, locale) {
                subParts.append(smartLabel)
            }
            var row: [String: Any] = [
                "id": "disk-\(disk.mountPath)",
                "symbol": disk.isExternal ? "externaldrive" : "internaldrive",
                "title": disk.name,
                "subtitle": subParts.joined(separator: " · "),
                "secondaryValue": "\(usedPct)%",
                "value": locale.text("余 \(formatDiskBytes(disk.availableBytes))", "\(formatDiskBytes(disk.availableBytes)) free"),
                "progress": disk.usedFraction,
                "visual": ["form": supportsWashRows ? "wash" : "track"],
            ]
            if indentLevel > 0 { row["indentLevel"] = indentLevel }
            let tone = diskTone(disk)
            if tone != "neutral" {
                row["badge"] = disk.smartStatus == .failing
                    ? locale.text("SMART 异常", "SMART")
                    : locale.text("空间紧张", "Low")
                row["badgeTone"] = tone
            }
            return row
        }

        func makeBluetoothRow(_ dev: BluetoothDeviceSnapshot, indentLevel: Int) -> [String: Any] {
            let btType = localizedBluetoothType(dev.typeLabel, locale)
            var subParts = [btType]
            if let detail = localizedBluetoothBatteryDetail(dev.batteryDetail, locale) {
                subParts.append(detail)
            }
            if let rssi = dev.rssi {
                subParts.append("\(rssi) dBm")
            }
            var row: [String: Any] = [
                "id": "bt-\(dev.name)",
                "symbol": bluetoothSymbol(typeLabel: dev.typeLabel, name: dev.name),
                "title": dev.name,
                "subtitle": subParts.joined(separator: " · "),
            ]
            if indentLevel > 0 { row["indentLevel"] = indentLevel }
            if let pct = dev.batteryPercent {
                row["value"] = "\(pct)%"
                row["progress"] = TelemetryAlgorithms.quantizeNumberForJSON(Double(pct) / 100.0, decimals: 2)
                row["visual"] = ["form": supportsWashRows ? "wash" : "track"]
                if pct <= 30 {
                    row["badge"] = pct <= 15 ? locale.text("电量告急", "Critical") : locale.text("电量偏低", "Low")
                    row["badgeTone"] = batteryTone(percent: pct)
                }
            } else {
                row["value"] = locale.text("已连接", "Connected")
                row["visual"] = ["form": "readout"]
            }
            return row
        }

        if useTree {
            if hasDisplayControls {
                let dRows = makeDisplayControlRows(indentLevel: 1)
                rows.append([
                    "id": "periph-group-display",
                    "symbol": "display",
                    "title": locale.text("显示与电源", "Display & Power"),
                    "value": locale.text("\(dRows.count) 项", "\(dRows.count)"),
                    "indentLevel": 0,
                    "visual": ["form": "readout"],
                ])
                rows.append(contentsOf: dRows)
            }
            if !extraDisks.isEmpty {
                rows.append([
                    "id": "periph-group-disks",
                    "symbol": "externaldrive",
                    "title": locale.text("扩展磁盘卷", "Additional Volumes"),
                    "value": locale.text("\(extraDisks.count) 卷", "\(extraDisks.count)"),
                    "indentLevel": 0,
                    "visual": ["form": "readout"],
                ])
                rows.append(contentsOf: extraDisks.map { makeDiskRow($0, indentLevel: 1) })
            }
            if !btDevices.isEmpty {
                rows.append([
                    "id": "periph-group-bt",
                    "symbol": "dot.radiowaves.left.and.right",
                    "title": locale.text("蓝牙外设", "Bluetooth Peripherals"),
                    "value": locale.text("\(btDevices.count) 台", "\(btDevices.count)"),
                    "indentLevel": 0,
                    "visual": ["form": "readout"],
                ])
                rows.append(contentsOf: btDevices.map { makeBluetoothRow($0, indentLevel: 1) })
            }
        } else if hasDisplayControls {
            rows = makeDisplayControlRows(indentLevel: 0)
        } else if !extraDisks.isEmpty {
            rows = extraDisks.map { makeDiskRow($0, indentLevel: 0) }
        } else {
            rows = btDevices.map { makeBluetoothRow($0, indentLevel: 0) }
        }

        let title: String = if useTree {
            hasDisplayControls
                ? locale.text("显示与外设", "Display & Peripherals")
                : locale.text("外设与扩展卷", "Peripherals & Volumes")
        } else if hasDisplayControls {
            locale.text("显示与电源控制", "Display & Power")
        } else if !extraDisks.isEmpty {
            locale.text("扩展磁盘卷", "Additional Volumes")
        } else {
            locale.text("蓝牙外设", "Bluetooth Peripherals")
        }

        return [
            "type": "list",
            "id": "page-peripherals",
            "title": title,
            "layout": "compact",
            "rows": rows,
        ]
    }
}
