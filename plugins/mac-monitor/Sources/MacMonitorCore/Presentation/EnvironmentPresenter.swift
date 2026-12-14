import Foundation

public enum EnvironmentPage: String, Sendable {
    case system, tools, storage, progress, advanced
}

struct EnvironmentRenderContext {
    let snapshot: MacSystemSnapshot
    let options: MonitorOptions
    let locale: MonitorLocale
    let capabilities: HostUICapabilities
    let optimization: OptimizationUIState
    let updates: EnvironmentUpdateUIState
    let displayPower: DisplayPowerState
    let storage: AIStorageGovernanceUIState
    let autopilot: AutopilotUIState
    let isUnloadingOllamaModels: Bool
    let isReclaimingOrphanMCPs: Bool
    let page: EnvironmentPage
    let plan: [OptimizationStepKind]
    let compact: Bool
    let now: Date
}

extension MacMonitorPresenter {
    private typealias Wire = [String: Any]

    /// Unified Host v3.0.1+ (`ui.instrument`) renderer for both the 380pt Menu Bar Popover (`compact: true`)
    /// and the 980+pt Main Window (`compact: false`), built around the AI Environment identity:
    /// - Tab 1 (`system`): AI Workstation compute/memory/network-proxy telemetry + Local AI Runtimes & MCP + High-usage apps
    /// - Tab 2 (`tools`): In-place AI Apps & CLI updates (`update-all` / `update-item`) + Local Models + MCP Topology
    /// - Tab 3 (`storage`): Decimal disk volumes + Tier-1 Stateless Cache Cleanup + Tier-2 AI Storage Governance (`visibleWhen`)
    /// - Review (`progress`): Honest two-step Tier-1 cleanup review, live `motion` execution, and breakdown summary
    static func environmentDocument(_ ctx: EnvironmentRenderContext) -> [String: Any] {
        let t = ctx.locale.text
        let effectivePage: EnvironmentPage = ctx.page == .advanced ? .system : ctx.page
        let showProgress = effectivePage == .progress
        let tabPrefix = ctx.compact ? "pop-env-" : "environment-"
        let progressActionID = tabPrefix + EnvironmentPage.progress.rawValue
        let systemActionID = tabPrefix + EnvironmentPage.system.rawValue

        let toolsTabTitle: String = if ctx.updates.pendingUpdateCount > 0 {
            t("工具 · \(ctx.updates.pendingUpdateCount)", "Tools · \(ctx.updates.pendingUpdateCount)")
        } else {
            t("工具与模型", "Tools & Models")
        }
        let locations: [(EnvironmentPage, String)] = [
            (.system, t("本机状态", "System")),
            (.tools, toolsTabTitle),
            (.storage, t("空间", "Storage")),
        ]
        let tabs: [Wire] = locations.map { locPage, label in
            [
                "id": tabPrefix + locPage.rawValue,
                "title": label,
                "style": locPage == effectivePage ? "primary" : "quiet",
            ]
        }

        var doc: Wire = [
            "title": localizedPluginName(ctx.locale),
            "refreshedAt": formatISO8601(ctx.snapshot.timestamp),
        ]

        if !ctx.compact {
            doc["subtitle"] = hardwareSubtitle(
                snapshot: ctx.snapshot,
                displayPower: ctx.displayPower,
                autopilot: ctx.autopilot,
                locale: ctx.locale
            )
            doc["headerActions"] = environmentHeaderActions(
                ctx: ctx,
                showProgress: showProgress,
                systemActionID: systemActionID,
                progressActionID: progressActionID
            )
        }

        if showProgress {
            var blocks = progressBlocks(
                ctx.optimization,
                ctx.plan,
                locale: ctx.locale,
                compact: ctx.compact,
                backActionID: systemActionID,
                now: ctx.now
            )
            if let updBanner = updateBannerBlock(state: ctx.updates, now: ctx.now, compact: ctx.compact, locale: ctx.locale) {
                blocks.append(updBanner)
            }
            doc["blocks"] = blocks
            return doc
        }

        var blocks: [Wire] = [
            [
                "type": "actions",
                "id": ctx.compact ? "env-pop-tabs" : "env-tabs",
                "items": tabs,
            ],
        ]

        switch effectivePage {
        case .system:
            if ctx.compact {
                blocks.append(contentsOf: compactSystemBlocks(ctx: ctx, progressActionID: progressActionID))
            } else {
                blocks.append(contentsOf: mainSystemBlocks(ctx: ctx))
            }
        case .tools:
            blocks.append(contentsOf: toolsAndModelsBlocks(ctx: ctx))
        case .storage:
            blocks.append(contentsOf: storageGovernanceTabBlocks(ctx: ctx, progressActionID: progressActionID))
        case .progress, .advanced:
            break
        }

        doc["blocks"] = blocks
        return doc
    }

    // MARK: - Header & Hardware Strip Helpers

    private static func environmentHeaderActions(
        ctx: EnvironmentRenderContext,
        showProgress: Bool,
        systemActionID: String,
        progressActionID: String
    ) -> [Wire] {
        let t = ctx.locale.text
        if showProgress {
            return [[
                "id": systemActionID,
                "title": t("返回环境", "Back to system"),
                "systemImage": "chevron.left",
                "style": "secondary",
            ]]
        }

        let inspectTitle: String = switch ctx.optimization.phase {
        case .running: t("查看进度", "View progress")
        case .finished(_, false): t("查看清理结果", "Review results")
        default: t("清理与优化…", "Cleanup…")
        }
        let inspectAction: Wire = [
            "id": progressActionID,
            "title": inspectTitle,
            "systemImage": ctx.optimization.isRunning ? "arrow.triangle.2.circlepath" : "sparkles",
            "style": "secondary",
        ]

        if ctx.updates.pendingUpdateCount > 0 || ctx.updates.isUpdating {
            let updateAction: Wire = [
                "id": "update-all",
                "title": ctx.updates.isUpdating
                    ? t("更新中…", "Updating…")
                    : t("一键更新 (\(ctx.updates.pendingUpdateCount))", "Update (\(ctx.updates.pendingUpdateCount))"),
                "systemImage": ctx.updates.isUpdating ? "arrow.triangle.2.circlepath" : "arrow.down.circle",
                "style": ctx.updates.isUpdating ? "secondary" : "primary",
            ]
            return [updateAction, inspectAction]
        }

        let awake = keepAwakeActionDescriptor(displayPower: ctx.displayPower, compact: false, locale: ctx.locale, now: ctx.now)
        let awakeAction: Wire = [
            "id": "toggle-keep-awake",
            "title": awake.title,
            "systemImage": awake.symbol,
            "style": awake.style,
        ]
        return [inspectAction, awakeAction]
    }

    private static func compactHardwareSpecStrip(_ ctx: EnvironmentRenderContext) -> String {
        let t = ctx.locale.text
        let ramGB = Double(ctx.snapshot.memory.totalBytes) / 1_073_741_824.0
        let ramText: String = if ctx.snapshot.memory.totalBytes > 0 && abs(ramGB - ramGB.rounded()) < 0.05 {
            "\(Int(ramGB.rounded())) GB"
        } else {
            formatBytes(ctx.snapshot.memory.totalBytes)
        }
        var parts = [ctx.snapshot.hardware.chipName, ramText]
        if ctx.displayPower.keepAwakeEnabled {
            if let pauseReason = ctx.displayPower.keepAwakePauseReason {
                parts.append(pauseReason.localizedLabel(ctx.locale))
            } else {
                parts.append(t("常亮中", "Awake"))
            }
        } else if ctx.displayPower.autoKeepAwakeActive || ctx.autopilot.smartKeepAwakeActive {
            parts.append(t("智能防休眠", "Smart Awake"))
        } else if ctx.snapshot.hardware.uptimeSeconds > 0 {
            parts.append(t(
                "已运行 \(localizedUptime(ctx.snapshot.hardware.uptimeSeconds, ctx.locale))",
                "Up \(localizedUptime(ctx.snapshot.hardware.uptimeSeconds, ctx.locale))"
            ))
        }
        return parts.joined(separator: " · ")
    }

    // MARK: - 380pt Popover Tab 1: AI Workstation Glance (Strict <= 7 blocks total)

    private static func compactSystemBlocks(ctx: EnvironmentRenderContext, progressActionID: String) -> [Wire] {
        var blocks: [Wire] = []

        // Slot A (0..1): Single highest-priority callout — External Display Recovery > AI Doctor Causal Insight > Hardware Alert
        if let callout = compactTopPriorityCallout(ctx: ctx) {
            blocks.append(callout)
        }

        // Slot B (0..1): Single live operation banner (Update OR Optimization)
        if let updBanner = updateBannerBlock(state: ctx.updates, now: ctx.now, compact: true, locale: ctx.locale) {
            blocks.append(updBanner)
        } else if let optBanner = optimizationCalloutBlock(state: ctx.optimization, now: ctx.now, compact: true, locale: ctx.locale) {
            blocks.append(optBanner)
        }

        // Slot C (1): 2x3 High-Density AI Workstation Bento Grid (with compact machine spec strip as section title)
        blocks.append([
            "type": "metrics",
            "id": "pop-metrics",
            "title": compactHardwareSpecStrip(ctx),
            "style": "bento",
            "items": compactBentoMetricCards(ctx: ctx),
        ])

        // Slot D (1): AI Environment Pulse — Local AI Runtimes, MCP Topology, Pending Toolchain Updates, AI Storage
        blocks.append(compactAIEnvironmentPulseBlock(ctx: ctx))

        // Slot E (1): Top 4 App-Grouped Processes (Memory + % CPU, AI Tools footprint in title, inline sort toggle)
        blocks.append(compactProcessesListBlock(ctx: ctx))

        // Slot F (1): Equal-Width Quick Actions Bar (Keep Awake / External Display or Update / Cleanup Review)
        blocks.append(compactQuickActionsBlock(ctx: ctx, progressActionID: progressActionID))

        return blocks
    }

    private static func compactTopPriorityCallout(ctx: EnvironmentRenderContext) -> Wire? {
        let t = ctx.locale.text
        if ctx.displayPower.externalDisplaySessionDisabled {
            return [
                "type": "callout",
                "id": "pop-ext-display-off",
                "title": t("外接屏已关闭", "External Display Off"),
                "message": t("供电与扩展坞保持连接，随时可恢复输出。", "Power & dock remain connected. Click to restore."),
                "tone": "accent",
                "action": [
                    "id": "toggle-external-display",
                    "title": t("开启", "Enable"),
                    "style": "secondary",
                ],
            ]
        }

        let insights = EnvironmentInsightEngine.synthesizeInsights(snapshot: ctx.snapshot, locale: ctx.locale)
        if let criticalInsight = insights.first(where: { $0.tone == "critical" }) {
            return criticalInsight.toCalloutBlock(prefix: "pop-")
        }

        if let alert = evaluatePrimaryAlert(snapshot: ctx.snapshot, options: ctx.options, locale: ctx.locale),
           alert.tone == "critical" {
            return [
                "type": "callout",
                "id": "pop-\(alert.id)",
                "title": alert.title,
                "message": alert.message,
                "tone": alert.tone,
            ]
        }

        if let warningInsight = insights.first {
            return warningInsight.toCalloutBlock(prefix: "pop-")
        }

        if let alert = evaluatePrimaryAlert(snapshot: ctx.snapshot, options: ctx.options, locale: ctx.locale) {
            return [
                "type": "callout",
                "id": "pop-\(alert.id)",
                "title": alert.title,
                "message": alert.message,
                "tone": alert.tone,
            ]
        }

        return nil
    }

    /// 2x3 AI Workstation Bento Cards for the 380pt Menu Bar Popover:
    /// - Row 1 (visual height parity): `CPU` (`miniBars` + `°C`) | `GPU` (`sparkline` + `°C` + VRAM)
    /// - Row 2 (visual height parity): `统一内存` (`track` + pressure + AI RAM) | `可用空间` (decimal `segments` + R/W or AI cleanable)
    /// - Row 3 (visual height parity): `网络` (dual-track `sparkline` + proxy health) | `电池 / 功耗` (`arc270` dial or power trace)
    private static func compactBentoMetricCards(ctx: EnvironmentRenderContext) -> [Wire] {
        let s = ctx.snapshot
        let l = ctx.locale
        let t = l.text
        let caps = ctx.capabilities
        let hasLiveDelta = s.hasLiveDelta

        // 1. CPU Card (`miniBars` per-core skyline + temperature badge + compact cores & load1)
        let cpuInt = Int(s.cpu.usagePercent.rounded())
        var cpuCard: Wire = [
            "id": "pm-cpu",
            "label": "CPU",
            "symbol": "cpu",
            "value": hasLiveDelta ? "\(cpuInt)%" : "—",
            "detail": hasLiveDelta
                ? String(format: "%d%@ · %@ %.2f", s.cpu.logicalCores, t("核", "C"), t("负载", "Load"), s.cpu.load1)
                : t("采样中…", "Sampling…"),
            "tone": hasLiveDelta ? loadTone(percent: s.cpu.usagePercent) : "neutral",
        ]
        if hasLiveDelta {
            cpuCard["unit"] = "%"
            if s.cpu.perCoreUsage.count >= 2 {
                cpuCard["miniBars"] = TelemetryAlgorithms.quantizeSeriesForJSON(
                    s.cpu.perCoreUsage.prefix(16).map { min(1.0, max(0.0, $0 / 100.0)) },
                    decimals: 3,
                    maxPoints: 16
                )
            } else {
                cpuCard["progress"] = TelemetryAlgorithms.quantizeNumberForJSON(min(1, max(0, s.cpu.usagePercent / 100.0)), decimals: 3)
                cpuCard["visual"] = ["form": "track"]
            }
        } else {
            cpuCard["visual"] = ["form": "readout"]
        }
        if let cpuTemp = s.sensors.cpuTempCelsius {
            cpuCard["badge"] = formatTemp(cpuTemp)
            cpuCard["badgeTone"] = tempTone(cpuTemp)
        }

        // 2. GPU Card (live `sparkline` + temperature badge + VRAM / render / chip detail)
        let gpuInt = s.gpu.deviceUtilization.map { Int($0.rounded()) }
        let gpuDetail: String = if let vram = s.gpu.inUseMemoryBytes, vram >= 32 * 1_048_576 {
            t("显存 \(formatBytes(vram))", "VRAM \(formatBytes(vram))")
        } else if let render = s.gpu.rendererUtilization {
            t("渲染 \(Int(render.rounded()))%", "Render \(Int(render.rounded()))%")
        } else {
            s.gpu.modelName
        }
        var gpuCard: Wire = [
            "id": "pm-gpu",
            "label": "GPU",
            "symbol": "cpu.fill",
            "value": gpuInt.map { "\($0)%" } ?? t("空闲", "Idle"),
            "detail": gpuDetail,
            "tone": s.gpu.deviceUtilization.map { loadTone(percent: $0) } ?? "neutral",
        ]
        if gpuInt != nil { gpuCard["unit"] = "%" }
        if let gpuTemp = s.sensors.gpuTempCelsius {
            gpuCard["badge"] = formatTemp(gpuTemp)
            gpuCard["badgeTone"] = tempTone(gpuTemp)
        }
        if caps.supportsChartRawScale && caps.supportsChartStyles && s.history.rawGPUPercent.count >= 2 {
            gpuCard["sparkline"] = TelemetryAlgorithms.quantizeSeriesForJSON(s.history.rawGPUPercent, decimals: 1, maxPoints: 60)
            gpuCard["visual"] = [
                "curveStyle": "smooth",
                "series": "series3",
                "interactiveProbe": true,
                "scale": ["mode": "raw", "unit": "%", "min": 0, "max": 100] as Wire,
            ] as Wire
        } else if s.history.gpu.count >= 2 {
            gpuCard["sparkline"] = TelemetryAlgorithms.quantizeSeriesForJSON(s.history.gpu, decimals: 3, maxPoints: 40)
        } else if let gpuUtil = s.gpu.deviceUtilization {
            gpuCard["progress"] = TelemetryAlgorithms.quantizeNumberForJSON(min(1, max(0, gpuUtil / 100.0)), decimals: 3)
            gpuCard["visual"] = ["form": "track"]
        } else {
            gpuCard["visual"] = ["form": "readout"]
        }

        // 3. Unified Memory Card (coherent pressure polarity + AI memory share or Swap in detail)
        let memInt = Int((s.memory.usedFraction * 100).rounded())
        let memTone = s.memory.pressureLevel >= 4 ? "critical" : (s.memory.pressureLevel >= 2 ? "warning" : "neutral")
        let memRatioCompact = "\(compactGigabytes(s.memory.usedBytes))/\(compactGigabytes(s.memory.totalBytes))G"
        let memDetail: String = if s.aiProcessFootprint.totalRSSBytes >= 256 * 1_048_576 {
            "\(memRatioCompact) · AI \(formatBytes(s.aiProcessFootprint.totalRSSBytes))"
        } else if s.memory.swapUsedBytes >= 64 * 1_048_576 {
            "\(memRatioCompact) · Swap \(formatBytes(s.memory.swapUsedBytes))"
        } else {
            "\(formatBytes(s.memory.usedBytes)) / \(formatBytes(s.memory.totalBytes))"
        }
        var memCard: Wire = [
            "id": "pm-mem",
            "label": t("统一内存", "Memory"),
            "symbol": "memorychip",
            "value": "\(memInt)%",
            "unit": "%",
            "detail": memDetail,
            "progress": TelemetryAlgorithms.quantizeNumberForJSON(s.memory.usedFraction, decimals: 3),
            "visual": ["form": "track"],
            "tone": memTone,
        ]
        if s.memory.pressureLevel >= 2 {
            let pressureStr = localizedPressure(s.memory.pressureLevel, l)
            memCard["badge"] = t("压力\(pressureStr)", pressureStr)
            memCard["badgeTone"] = memTone
        }

        // 4. Free Disk Space Card (decimal `formatDiskBytes` + LED segments + live R/W or AI cleanable)
        let diskVisual: Wire = caps.supportsChartStyles
            ? ["form": "segments", "segments": "auto", "thermalGradient": true]
            : ["form": "segments", "segments": 16]
        var diskCard: Wire = [
            "id": "pm-disk",
            "label": t("可用空间", "Free Space"),
            "symbol": "internaldrive",
            "visual": diskVisual,
            "tone": s.disks.first.map { diskTone($0) } ?? "neutral",
        ]
        if let rootDisk = s.disks.first(where: { $0.mountPath == "/" }) ?? s.disks.first {
            let avail = formatDiskBytesWithUnit(rootDisk.availableBytes)
            let usedPct = Int((rootDisk.usedFraction * 100).rounded())
            diskCard["value"] = avail.value
            if !avail.unit.isEmpty { diskCard["unit"] = avail.unit }
            diskCard["badge"] = rootDisk.smartStatus == .failing ? "SMART" : "\(usedPct)% \(t("已用", "used"))"
            diskCard["badgeTone"] = rootDisk.smartStatus == .failing ? "critical" : "neutral"
            diskCard["progress"] = TelemetryAlgorithms.quantizeNumberForJSON(rootDisk.usedFraction, decimals: 3)

            let ioActive = (s.diskIO.readBytesPerSec + s.diskIO.writeBytesPerSec) >= 102_400
            if ioActive {
                diskCard["detail"] = t(
                    "读 \(formatRate(s.diskIO.readBytesPerSec, compact: true)) · 写 \(formatRate(s.diskIO.writeBytesPerSec, compact: true))",
                    "R \(formatRate(s.diskIO.readBytesPerSec, compact: true)) · W \(formatRate(s.diskIO.writeBytesPerSec, compact: true))"
                )
            } else if ctx.storage.cleanableBytes >= 100 * 1_048_576 {
                diskCard["detail"] = t(
                    "AI 可治 \(formatBytes(ctx.storage.cleanableBytes))",
                    "AI cleanable \(formatBytes(ctx.storage.cleanableBytes))"
                )
            } else {
                diskCard["detail"] = t("共 \(formatDiskBytes(rootDisk.totalBytes))", "Total \(formatDiskBytes(rootDisk.totalBytes))")
            }
        } else {
            diskCard["value"] = "—"
            diskCard["visual"] = ["form": "readout"]
        }

        // 5. Network & AI Proxy Card (dual-track waveform + live proxy liveness)
        let rxFormatted = formatRateWithUnit(s.network.rxBytesPerSec)
        let portName = localizedNetworkPort(s.network.interfaceDisplayName, l)
        let netBadge: String
        let netBadgeTone: String
        if s.doctor.systemProxyPortDead {
            netBadge = t("代理离线", "Proxy Off")
            netBadgeTone = "critical"
        } else if s.network.proxy.enabled {
            netBadge = localizedProxyCompact(s.network.proxy, l)
            netBadgeTone = "neutral"
        } else {
            netBadge = portName
            netBadgeTone = "neutral"
        }
        let netDetailSecondary = s.network.proxy.enabled ? portName : t("直连", "Direct")
        let netDetail = hasLiveDelta
            ? "↑ \(formatRate(s.network.txBytesPerSec, compact: true)) · \(netDetailSecondary)"
            : t("采样中…", "Sampling…")
        var netCard: Wire = [
            "id": "pm-net",
            "label": t("网络", "Network"),
            "symbol": "network",
            "badge": netBadge,
            "badgeTone": netBadgeTone,
            "value": hasLiveDelta ? rxFormatted.value : "—",
            "detail": netDetail,
            "tone": s.doctor.systemProxyPortDead ? "critical" : "neutral",
        ]
        if hasLiveDelta && !rxFormatted.unit.isEmpty { netCard["unit"] = rxFormatted.unit }
        if !hasLiveDelta {
            netCard["visual"] = ["form": "readout"]
        } else if caps.supportsMirrorTrace && caps.supportsChartRawScale && s.history.rawNetRxBytesPerSec.count >= 2 {
            let scaled = TelemetryAlgorithms.scaleRawNetworkRatePair(
                rxBytesPerSec: s.history.rawNetRxBytesPerSec,
                txBytesPerSec: s.history.rawNetTxBytesPerSec,
                maxPoints: 60
            )
            netCard["sparkline"] = TelemetryAlgorithms.quantizeSeriesForJSON(scaled.rx, decimals: scaled.decimals, maxPoints: 60)
            if scaled.tx.count >= 2 {
                netCard["sparklineSecondary"] = TelemetryAlgorithms.quantizeSeriesForJSON(scaled.tx, decimals: scaled.decimals, maxPoints: 60)
            }
            netCard["visual"] = [
                "traceLayout": "mirror",
                "curveStyle": "smooth",
                "series": "series1",
                "secondarySeries": "series2",
                "interactiveProbe": true,
                "scale": [
                    "mode": "raw",
                    "unit": scaled.unit,
                    "min": 0,
                    "max": TelemetryAlgorithms.quantizeNumberForJSON(scaled.ceiling, decimals: scaled.decimals),
                ] as Wire,
            ] as Wire
        } else {
            let rxTrace = networkSparklineTrace(s.history.netRx)
            if rxTrace.count >= 2 {
                netCard["sparkline"] = TelemetryAlgorithms.quantizeSeriesForJSON(rxTrace, decimals: 3, maxPoints: 40)
                let txTrace = networkSparklineTrace(s.history.netTx)
                if txTrace.count >= 2 {
                    netCard["sparklineSecondary"] = TelemetryAlgorithms.quantizeSeriesForJSON(txTrace, decimals: 3, maxPoints: 40)
                }
            } else {
                // Keep Row 3 height parity (`track` alongside `pm-power`) during the brief single-sample warm-up tick.
                let logFraction = min(1.0, max(0.02, log1p(max(0, s.network.rxBytesPerSec)) / log1p(10_485_760.0)))
                netCard["progress"] = TelemetryAlgorithms.quantizeNumberForJSON(logFraction, decimals: 3)
                netCard["visual"] = ["form": "track"]
            }
        }

        // 6. Endurance / Workstation Power Card (Laptop `arc270` battery dial or Desktop system watts trace)
        let powerCard = compactPowerCard(snapshot: s, caps: caps, locale: l)

        return [cpuCard, gpuCard, memCard, diskCard, netCard, powerCard]
    }

    private static func compactPowerCard(snapshot s: MacSystemSnapshot, caps: HostUICapabilities, locale l: MonitorLocale) -> Wire {
        let t = l.text
        let p = s.power
        let thermalStr = localizedThermal(s.cpu.thermalState, l)

        if p.hasBattery, let pct = p.batteryPercent {
            let badgeText: String
            let badgeTone: String
            if p.isPluggedInDraining {
                badgeText = t("耗电中", "Draining")
                badgeTone = "warning"
            } else if p.isCharging {
                badgeText = t("充电中", "Charging")
                badgeTone = "success"
            } else if let rem = p.timeRemainingMinutes, !p.isPluggedIn {
                let dur = localizedDurationMinutes(rem, l)
                badgeText = t("余 \(dur)", "\(dur) left")
                badgeTone = batteryTone(percent: pct)
            } else {
                badgeText = localizedBatteryState(p, l)
                badgeTone = batteryTone(percent: pct)
            }

            var detailParts: [String] = []
            if let drainW = p.pluggedInDrainWatts {
                detailParts.append(t("净耗 \(formatWatts(drainW))", "Net -\(formatWatts(drainW))"))
            } else if let watts = p.systemPowerWatts {
                detailParts.append(formatWatts(watts))
            }
            if let health = p.healthPercent {
                detailParts.append(t("健康 \(health)%", "Health \(health)%"))
            } else if let cycles = p.cycleCount {
                detailParts.append(t("\(cycles) 次循环", "\(cycles) cycles"))
            }
            if detailParts.isEmpty {
                detailParts.append(t("温控\(thermalStr)", "Thermal \(thermalStr)"))
            }

            let cardTone: String = if pct <= 15 && !p.isCharging {
                "critical"
            } else if p.isPluggedInDraining || (!p.isCharging && pct <= 25) {
                "warning"
            } else {
                "neutral"
            }
            let ringVisual: Wire = caps.supportsChartStyles
                ? ["form": "ring", "dialStyle": "arc270", "cardLayout": "split", "showTicks": true, "showsValue": true]
                : ["form": "ring", "showsValue": true]

            return [
                "id": "pm-power",
                "label": t("电池", "Battery"),
                "symbol": batterySymbol(percent: pct, isCharging: p.isCharging),
                "badge": badgeText,
                "badgeTone": badgeTone,
                "value": "\(pct)%",
                "unit": "%",
                "detail": detailParts.joined(separator: " · "),
                "progress": TelemetryAlgorithms.quantizeNumberForJSON(Double(pct) / 100.0, decimals: 3),
                "visual": ringVisual,
                "tone": cardTone,
            ]
        }

        if let watts = p.systemPowerWatts {
            let w = formatWattsWithUnit(watts)
            let powerDetail: String = if let fan = s.sensors.fans.first, fan.maxRPM > 0 {
                t("风扇 \(fan.speedPercent)% · 温控\(thermalStr)", "Fan \(fan.speedPercent)% · Thermal \(thermalStr)")
            } else {
                t("外接电源 · 温控\(thermalStr)", "AC Power · Thermal \(thermalStr)")
            }
            var card: Wire = [
                "id": "pm-power",
                "label": t("整机功耗", "Power"),
                "symbol": "bolt",
                "value": w.value,
                "detail": powerDetail,
                "tone": s.cpu.thermalState == .nominal ? "neutral" : s.cpu.thermalState.tone,
            ]
            if !w.unit.isEmpty { card["unit"] = w.unit }
            if let fan = s.sensors.fans.first, fan.actualRPM > 0 {
                card["badge"] = "\(formatRPM(fan.actualRPM)) RPM"
                card["badgeTone"] = fan.speedPercent >= 75 ? "warning" : "neutral"
            } else if s.cpu.thermalState != .nominal {
                card["badge"] = thermalStr
                card["badgeTone"] = s.cpu.thermalState.tone
            }
            if s.history.powerWatts.count >= 2 {
                card["sparkline"] = TelemetryAlgorithms.quantizeSeriesForJSON(s.history.powerWatts, decimals: 3, maxPoints: 40)
            } else {
                card["progress"] = TelemetryAlgorithms.quantizeNumberForJSON(min(1.0, max(0.0, watts / 100.0)), decimals: 3)
                card["visual"] = ["form": "track"]
            }
            return card
        }

        return [
            "id": "pm-power",
            "label": t("温控", "Thermal"),
            "symbol": "thermometer.medium",
            "value": thermalStr,
            "detail": String(format: "%@ %.2f / %.2f", t("负载", "Load"), s.cpu.load1, s.cpu.load5),
            "tone": s.cpu.thermalState == .nominal ? "neutral" : s.cpu.thermalState.tone,
            "visual": ["form": "readout"],
        ]
    }

    /// Signature AI-Environment Pulse Block in the 380pt Popover:
    /// Surfaces live Local AI Runtimes (+ Ollama Free VRAM), MCP Topology (+ Reclaim Orphans),
    /// Pending AI Toolchain Updates (+ One-Click Update), and AI Storage Governance shortcut.
    private static func compactAIEnvironmentPulseBlock(ctx: EnvironmentRenderContext) -> Wire {
        let s = ctx.snapshot
        let t = ctx.locale.text
        let totalRAM = max(UInt64(1), s.memory.totalBytes)
        let washForm = ctx.capabilities.supportsChartStyles ? "wash" : "track"
        var rows: [Wire] = []

        // 1. Local AI Runtimes (up to 2 highest-signal rows)
        for rt in s.localAIRuntimes.prefix(2) {
            let memBytes = rt.effectiveMemoryBytes
            let frac = min(1.0, max(0.04, Double(memBytes) / Double(totalRAM)))
            let subtitle: String
            if !rt.loadedModels.isEmpty {
                let firstModel = rt.loadedModels[0]
                let extra = rt.loadedModels.count > 1 ? t(" 等 \(rt.loadedModels.count) 个模型", " +\(rt.loadedModels.count - 1)") : ""
                subtitle = t("已加载 \(firstModel.name)\(extra)", "Loaded \(firstModel.name)\(extra)")
            } else if let port = rt.port {
                subtitle = t("本地服务运行中 · :\(port)", "Running · :\(port)")
            } else {
                subtitle = t("本地运行时活跃", "Local runtime active")
            }

            var row: Wire = [
                "id": "pop-ai-\(rt.id)",
                "symbol": (rt.id == "ollama" && ctx.isUnloadingOllamaModels) ? "arrow.triangle.2.circlepath" : rt.symbol,
                "title": rt.name,
                "subtitle": subtitle,
                "value": formatBytes(memBytes),
                "progress": TelemetryAlgorithms.quantizeNumberForJSON(frac, decimals: 3),
                "visual": ["form": washForm],
            ]
            if rt.id == "ollama" && ctx.isUnloadingOllamaModels {
                row["state"] = "running"
                row["badge"] = t("释放中", "Freeing")
                row["badgeTone"] = "accent"
            } else if !rt.loadedModels.isEmpty {
                if rt.supportsModelUnload {
                    row["action"] = [
                        "id": "unload-ollama-models",
                        "title": t("释放显存", "Free VRAM"),
                        "style": "quiet",
                    ]
                } else {
                    row["badge"] = t("\(rt.loadedModels.count) 模型", "\(rt.loadedModels.count) loaded")
                    row["badgeTone"] = "accent"
                }
            }
            rows.append(row)
        }

        // 2. Orphan MCPs (actionable leak recovery!) & Active MCPs
        let mcp = s.mcpTopology
        if mcp.orphanCount > 0 && rows.count < 4 {
            let frac = min(1.0, max(0.04, Double(mcp.orphanRSSBytes) / Double(totalRAM)))
            let names = mcp.servers.filter(\.isOrphan).prefix(2).map(\.serverName).joined(separator: ", ")
            var orphanRow: Wire = [
                "id": "pop-ai-mcp-orphans",
                "symbol": ctx.isReclaimingOrphanMCPs ? "arrow.triangle.2.circlepath" : "exclamationmark.arrow.triangle.2.circlepath",
                "title": t("孤儿 MCP · \(mcp.orphanCount) 个", "Orphan MCPs · \(mcp.orphanCount)"),
                "subtitle": t("宿主已退出 · \(names)", "Host exited · \(names)"),
                "value": formatBytes(mcp.orphanRSSBytes),
                "badge": ctx.isReclaimingOrphanMCPs ? t("回收中", "Reclaiming") : t("待回收", "Orphan"),
                "badgeTone": ctx.isReclaimingOrphanMCPs ? "accent" : "warning",
                "progress": TelemetryAlgorithms.quantizeNumberForJSON(frac, decimals: 3),
                "visual": ["form": washForm],
            ]
            if ctx.isReclaimingOrphanMCPs {
                orphanRow["state"] = "running"
            } else {
                orphanRow["action"] = [
                    "id": "reclaim-orphan-mcp",
                    "title": t("回收", "Reclaim"),
                    "style": "secondary",
                ]
            }
            rows.append(orphanRow)
        }

        if mcp.activeCount > 0 && rows.count < 4 {
            let activeBytes = mcp.totalRSSBytes >= mcp.orphanRSSBytes ? mcp.totalRSSBytes - mcp.orphanRSSBytes : 0
            let frac = min(1.0, max(0.04, Double(activeBytes) / Double(totalRAM)))
            let servers = mcp.servers.filter { !$0.isOrphan }.prefix(3).map(\.serverName).joined(separator: ", ")
            rows.append([
                "id": "pop-ai-mcp-active",
                "symbol": "point.3.connected.trianglepath.dotted",
                "title": t("活跃 MCP · \(mcp.activeCount) 个", "Active MCPs · \(mcp.activeCount)"),
                "subtitle": servers,
                "value": formatBytes(activeBytes),
                "progress": TelemetryAlgorithms.quantizeNumberForJSON(frac, decimals: 3),
                "visual": ["form": washForm],
            ])
        }

        // 3. Pending AI Toolchain Updates (direct in-place update or jump to Tools tab)
        if ctx.updates.pendingUpdateCount > 0 && !ctx.updates.isUpdating && rows.count < 4 {
            let names = ctx.updates.pendingItems.prefix(2).map(\.name).joined(separator: t("、", ", "))
            let more = ctx.updates.pendingUpdateCount > 2 ? t(" 等", "…") : ""
            rows.append([
                "id": "pop-ai-updates",
                "symbol": "arrow.down.circle",
                "title": t("AI 工具更新", "AI Tool Updates"),
                "subtitle": "\(names)\(more)",
                "badge": t("\(ctx.updates.pendingUpdateCount) 项", "\(ctx.updates.pendingUpdateCount)"),
                "badgeTone": "accent",
                "visual": ["form": "readout"],
                "action": [
                    "id": "update-all",
                    "title": t("更新", "Update"),
                    "style": "quiet",
                ],
            ])
        }

        // 4. AI Storage Governance shortcut when substantial Tier-2 cleanable bytes exist
        if ctx.storage.cleanableBytes >= 100 * 1_048_576 && rows.count < 4 {
            let topCleanable = ctx.storage.items.first { $0.actionMode != .revealOnly }
            rows.append([
                "id": "pop-ai-storage-hint",
                "symbol": "folder.badge.gearshape",
                "title": t("AI 空间可治理", "AI Storage Cleanup"),
                "subtitle": topCleanable?.localizedTitle(ctx.locale) ?? t("会话与缓存由你决定", "Reviewable sessions & caches"),
                "value": formatBytes(ctx.storage.cleanableBytes),
                "visual": ["form": "readout"],
                "action": [
                    "id": "pop-env-storage",
                    "title": t("查看", "Inspect"),
                    "style": "quiet",
                ],
            ])
        }

        // 5. Calm Ready Fallback when zero runtimes/MCPs/updates/large caches are active
        if rows.isEmpty {
            let trackedCount = ctx.updates.items.count
            let titleText: String = if trackedCount > 0 {
                t("已追踪 \(trackedCount) 项 AI 工具 · 全部最新", "\(trackedCount) AI tools tracked · Up to date")
            } else {
                t("AI 运行环境已就绪", "AI Environment Ready")
            }
            let subText: String = if s.doctor.configuredAgentCount > 0 {
                t(
                    "\(s.doctor.configuredAgentCount) 个 AI 客户端配置正常 · 无常驻模型",
                    "\(s.doctor.configuredAgentCount) AI clients healthy · No resident models"
                )
            } else {
                t("当前无常驻本地推理模型或孤儿 MCP", "No resident local models or orphan MCPs")
            }
            rows.append([
                "id": "pop-ai-ready",
                "symbol": "sparkles",
                "title": titleText,
                "subtitle": subText,
                "visual": ["form": "readout"],
                "action": [
                    "id": "pop-env-tools",
                    "title": t("工具", "Tools"),
                    "style": "quiet",
                ],
            ])
        }

        let runtimeMem = s.localAIRuntimes.reduce(UInt64(0)) { $0 &+ $1.effectiveMemoryBytes }
        let totalAIMem = runtimeMem &+ mcp.totalRSSBytes
        let sectionTitle: String = if totalAIMem >= 1_048_576 {
            t("AI 运行环境 · 共占 \(formatBytes(totalAIMem))", "AI Runtime · \(formatBytes(totalAIMem))")
        } else if s.memory.totalBytes > 0 {
            t(
                "AI 运行环境 · \(TelemetryAlgorithms.recommendedLocalModelTier(totalMemoryBytes: s.memory.totalBytes, locale: ctx.locale))",
                "AI Runtime · \(TelemetryAlgorithms.recommendedLocalModelTier(totalMemoryBytes: s.memory.totalBytes, locale: ctx.locale))"
            )
        } else {
            t("AI 运行环境", "AI Runtime")
        }

        return [
            "type": "list",
            "id": "pop-ai-env",
            "title": sectionTitle,
            "layout": "compact",
            "rows": rows,
        ]
    }

    private static func compactProcessesListBlock(ctx: EnvironmentRenderContext) -> Wire {
        let s = ctx.snapshot
        let t = ctx.locale.text
        let sort = ctx.options.processSort
        let runawayPIDs = Set(s.processAlerts.map(\.pid))
        let topProcs = Array(s.topProcesses.prefix(4))
        let peakCPU = max(100.0, topProcs.map(\.cpuPercent).max() ?? 100.0)
        let peakRSS = max(Double(s.memory.totalBytes) * 0.25, Double(topProcs.map(\.rssBytes).max() ?? 1))
        let washForm = ctx.capabilities.supportsChartStyles ? "wash" : "track"

        var rows: [Wire] = topProcs.map { proc in
            let cpuStr = String(format: "%.1f%%", proc.cpuPercent)
            let memStr = formatBytes(proc.rssBytes)
            let primaryValue = sort == "memory" ? memStr : cpuStr
            let secondaryValue = sort == "memory" ? cpuStr : memStr
            let fraction: Double = sort == "memory"
                ? min(1.0, max(0.03, Double(proc.rssBytes) / max(1.0, peakRSS)))
                : min(1.0, max(0.03, proc.cpuPercent / peakCPU))
            var row: Wire = [
                "id": stableProcessRowID(prefix: "pproc", proc: proc),
                "symbol": processSymbol(for: proc.name),
                "title": proc.name,
                "secondaryValue": secondaryValue,
                "value": primaryValue,
                "progress": TelemetryAlgorithms.quantizeNumberForJSON(fraction, decimals: 3),
                "visual": ["form": washForm],
            ]
            if runawayPIDs.contains(proc.pid) {
                row["badge"] = t("持续高载", "High CPU")
                row["badgeTone"] = "critical"
            }
            return row
        }

        if topProcs.isEmpty {
            rows.append([
                "id": "pproc-sampling",
                "symbol": "arrow.triangle.2.circlepath",
                "state": "running",
                "title": t("正在读取进程列表…", "Reading processes…"),
                "visual": ["form": "readout"],
            ])
        } else {
            let nudgeMemory = sort != "memory" && s.memory.pressureLevel >= 2
            rows.append([
                "id": "pproc-toggle-sort",
                "symbol": "arrow.up.arrow.down",
                "title": sort == "memory"
                    ? t("当前按内存排序", "Sorted by Memory")
                    : (nudgeMemory ? t("内存压力偏高 · 建议按内存", "High pressure · Sort by RAM") : t("当前按 CPU 排序", "Sorted by CPU")),
                "visual": ["form": "readout"],
                "action": [
                    "id": "toggle-sort",
                    "title": sort == "memory" ? t("按 CPU", "By CPU") : t("按内存", "By RAM"),
                    "style": nudgeMemory ? "secondary" : "quiet",
                ],
            ])
        }

        var titleParts = [
            sort == "memory" ? t("高内存应用", "Top Memory") : t("高占用应用", "Top Apps"),
        ]
        let aiFP = s.aiProcessFootprint
        if aiFP.appCount > 0 && (aiFP.totalRSSBytes >= 50 * 1_048_576 || aiFP.totalCPUPercent >= 5.0) {
            titleParts.append(t("AI 工具 \(formatBytes(aiFP.totalRSSBytes))", "AI \(formatBytes(aiFP.totalRSSBytes))"))
        }
        if s.zombieCount > 0 {
            titleParts.append(localizedZombieCount(s.zombieCount, ctx.locale))
        }

        return [
            "type": "list",
            "id": "pop-processes",
            "title": titleParts.joined(separator: " · "),
            "layout": "compact",
            "rows": rows,
        ]
    }

    private static func compactQuickActionsBlock(ctx: EnvironmentRenderContext, progressActionID: String) -> Wire {
        let t = ctx.locale.text
        var items: [Wire] = []
        let hasExternal = ctx.displayPower.hasAnyExternalDisplay

        let awake = keepAwakeActionDescriptor(displayPower: ctx.displayPower, compact: true, locale: ctx.locale, now: ctx.now)
        items.append([
            "id": "toggle-keep-awake",
            "title": awake.title,
            "systemImage": awake.symbol,
            "style": awake.style,
        ])

        if hasExternal {
            let extDisabled = ctx.displayPower.externalDisplaySessionDisabled
            let extTitle: String = if extDisabled {
                t("开外屏", "Display On")
            } else if ctx.displayPower.supportsSessionExternalToggle {
                t("关外屏", "Display Off")
            } else {
                t("息屏", "Sleep")
            }
            items.append([
                "id": "toggle-external-display",
                "title": extTitle,
                "systemImage": extDisabled ? "display" : (ctx.displayPower.supportsSessionExternalToggle ? "display" : "moon.zzz"),
                "style": "secondary",
            ])
        }

        let cleanupTitle: String = switch ctx.optimization.phase {
        case .running: t("查看进度", "Progress")
        case .finished(_, false): t("查看结果", "Results")
        default: t("清理优化", "Cleanup")
        }
        items.append([
            "id": progressActionID,
            "title": cleanupTitle,
            "systemImage": ctx.optimization.isRunning ? "arrow.triangle.2.circlepath" : "sparkles",
            "style": "secondary",
        ])

        return [
            "type": "actions",
            "id": "pop-quick-actions",
            "items": items,
        ]
    }

    // MARK: - 980+pt Main Window Tab 1: Full Widescreen AI Workstation Workbench

    private static func mainSystemBlocks(ctx: EnvironmentRenderContext) -> [Wire] {
        var blocks: [Wire] = []

        // 1. Objective Hardware Alerts, AI Doctor Causal Insights, Live Banners & External Display Recovery
        blocks.append(contentsOf: mainLayer1Notices(
            snapshot: ctx.snapshot,
            options: ctx.options,
            locale: ctx.locale,
            optimization: ctx.optimization,
            updates: ctx.updates,
            displayPower: ctx.displayPower,
            now: ctx.now
        ))

        // 2. Full 3x2 Widescreen Bento Telemetry Cockpit (Row 1 live waveforms, Row 2 compact gauges)
        let memComposition = ctx.capabilities.supportsComposition
            ? memoryCompositionBlock(snapshot: ctx.snapshot, locale: ctx.locale)
            : nil
        let primaryCards = buildPrimaryTelemetryCards(
            snapshot: ctx.snapshot,
            caps: ctx.capabilities,
            locale: ctx.locale,
            hasMemoryComposition: memComposition != nil
        )
        blocks.append([
            "type": "metrics",
            "id": "page-metrics",
            "style": "bento",
            "items": primaryCards,
        ])

        // 3. Unified Memory Breakdown (`type: "composition"`)
        if let memComposition {
            blocks.append(memComposition)
        }

        // 4. Local AI Runtimes & MCP Topology (with Ollama Free VRAM & Orphan MCP Reclaim)
        if let localAIBlock = localAIRuntimesBlock(
            snapshot: ctx.snapshot,
            supportsWashRows: ctx.capabilities.supportsChartStyles,
            isUnloadingOllamaModels: ctx.isUnloadingOllamaModels,
            isReclaimingOrphanMCPs: ctx.isReclaimingOrphanMCPs,
            locale: ctx.locale
        ) {
            blocks.append(localAIBlock)
        }

        // 5. High-Usage Apps (Top 8 apps with AI tools footprint, zombie count, and sort toggle)
        blocks.append(buildMainProcessesBlock(
            snapshot: ctx.snapshot,
            options: ctx.options,
            caps: ctx.capabilities,
            locale: ctx.locale,
            limit: 8
        ))

        // 6. Per-Core CPU Load (`type: "bars"`, genuine per-core CPU load tones)
        if let barsBlock = buildPerCoreCPUBarsBlock(snapshot: ctx.snapshot, caps: ctx.capabilities, locale: ctx.locale) {
            blocks.append(barsBlock)
        }

        // 7. Display & Peripherals (External Display, fallback Keep Awake when Update occupies header slot, extra disks, Bluetooth)
        let hasHeaderUpdateAction = ctx.updates.pendingUpdateCount > 0 || ctx.updates.isUpdating
        if let peripheralsBlock = peripheralsListBlock(
            snapshot: ctx.snapshot,
            displayPower: ctx.displayPower,
            showKeepAwakeRow: hasHeaderUpdateAction,
            supportsWashRows: ctx.capabilities.supportsChartStyles,
            locale: ctx.locale,
            now: ctx.now
        ) {
            blocks.append(peripheralsBlock)
        }

        return blocks
    }

    // MARK: - Tab 2: Tools & Models (True In-Place Updates + Local Models + MCP Topology)

    private static func toolsAndModelsBlocks(ctx: EnvironmentRenderContext) -> [Wire] {
        let t = ctx.locale.text
        var blocks: [Wire] = []

        if let updBanner = updateBannerBlock(state: ctx.updates, now: ctx.now, compact: ctx.compact, locale: ctx.locale) {
            blocks.append(updBanner)
        }

        // Main Window surfaces toolchain-specific Doctor warnings (broken MCP / dead gateway / shadowed CLI) directly here too
        if !ctx.compact {
            let doc = ctx.snapshot.doctor
            if let shadowed = doc.shadowedCLIs.first {
                blocks.append([
                    "type": "callout",
                    "id": "tools-doctor-shadowed",
                    "title": t("检测到同名 CLI 路径冲突（\(shadowed.binary)）", "Shadowed CLI Binary (\(shadowed.binary))"),
                    "message": t(
                        "当前生效 \(shadowed.primaryPath)，另存在 \(shadowed.shadowedPath)，升级后版本可能不一致。",
                        "Active \(shadowed.primaryPath) shadows \(shadowed.shadowedPath); updates may mismatch."
                    ),
                    "tone": "warning",
                ])
            }
        }

        // Panel 1: Installed AI Apps & CLIs (sorted pending-first, quiet up-to-date baseline, direct per-row Update/Retry)
        let sortedTools = EnvironmentUpdateAlgorithms.sortItems(ctx.updates.items)
        let checkAction: Wire = [
            "id": "check-updates",
            "title": t("检查更新", "Check"),
            "style": "quiet",
            "systemImage": "arrow.clockwise",
        ]
        var toolPanelActions: [Wire] = []
        if !ctx.updates.isBusy {
            // In compact Popover (no headerActions), expose `update-all` as the single primary action here;
            // in Main Window, `headerActions` already anchors the primary `update-all` button (strictly <= 1 primary/page).
            if ctx.compact && ctx.updates.pendingUpdateCount > 0 {
                toolPanelActions.append([
                    "id": "update-all",
                    "title": t("一键更新 (\(ctx.updates.pendingUpdateCount))", "Update All (\(ctx.updates.pendingUpdateCount))"),
                    "style": "primary",
                    "systemImage": "arrow.down.circle",
                ])
            }
            toolPanelActions.append(checkAction)
        }

        let toolRows: [Wire] = sortedTools.prefix(128).map { item in
            var row: Wire = [
                "id": "tool-\(item.id)",
                "title": item.name,
                "subtitle": item.installedVersion,
            ]
            switch item.status {
            case .upToDate:
                // Quiet Baseline (Direction A Principle 3): up-to-date tools stay neutral with NO green badge wall.
                row["tone"] = "neutral"
            case .updated:
                row["status"] = t("已更新", "Updated")
                row["tone"] = "success"
            case .updateAvailable:
                if let latest = item.latestVersion, !latest.isEmpty {
                    row["subtitle"] = "\(item.installedVersion) → \(latest)"
                }
                row["status"] = t("可更新", "Available")
                row["tone"] = "accent"
                if !ctx.updates.isBusy {
                    row["action"] = [
                        "id": "update-item",
                        "payload": item.id,
                        "title": t("更新", "Update"),
                        "style": "secondary",
                    ]
                }
            case .updating:
                if let latest = item.latestVersion, !latest.isEmpty {
                    row["subtitle"] = "\(item.installedVersion) → \(latest)"
                }
                row["status"] = t("更新中", "Updating")
                row["tone"] = "accent"
            case .deferredRunning:
                if let latest = item.latestVersion, !latest.isEmpty {
                    row["subtitle"] = "\(item.installedVersion) → \(latest)"
                }
                row["status"] = t("退出后更新", "Quit to update")
                row["tone"] = "warning"
                if !ctx.updates.isBusy {
                    row["action"] = [
                        "id": "update-item",
                        "payload": item.id,
                        "title": t("重试", "Retry"),
                        "style": "quiet",
                    ]
                }
            case .failed:
                row["status"] = t("失败", "Failed")
                row["tone"] = "critical"
                if !ctx.updates.isBusy {
                    row["action"] = [
                        "id": "update-item",
                        "payload": item.id,
                        "title": t("重试", "Retry"),
                        "style": "quiet",
                    ]
                }
            }
            return row
        }

        let autoTag = ctx.options.silentAutoUpdate ? t("静默更新开", "Auto On") : t("手动更新", "Manual")
        if toolRows.isEmpty {
            blocks.append(instrumentPanel(
                id: "tools",
                layout: "note",
                title: ctx.updates.isBusy ? t("正在扫描已安装 AI 工具与 CLI…", "Scanning installed AI tools & CLIs…") : t("尚未检查 AI 工具清单", "AI tools not checked yet"),
                subtitle: autoTag,
                items: [],
                actions: ctx.updates.isBusy ? [] : [checkAction]
            ))
        } else {
            let toolsSubtitle = ctx.updates.pendingUpdateCount > 0
                ? t("\(ctx.updates.pendingUpdateCount) 项待更新 · 共 \(sortedTools.count) 项 · \(autoTag)", "\(ctx.updates.pendingUpdateCount) pending · \(sortedTools.count) tracked · \(autoTag)")
                : t("已追踪 \(sortedTools.count) 项 · 全部最新 · \(autoTag)", "\(sortedTools.count) tracked · Up to date · \(autoTag)")
            blocks.append(instrumentPanel(
                id: "tools",
                layout: "rows",
                title: t("AI 工具与 CLI", "AI Tools & CLIs"),
                subtitle: toolsSubtitle,
                items: toolRows,
                actions: toolPanelActions
            ))
        }

        // Panel 2: Local AI Models & Runtimes (with stable IDs, VRAM unload action, and recommended model tier)
        let tierSubtitle = ctx.snapshot.memory.totalBytes > 0
            ? TelemetryAlgorithms.recommendedLocalModelTier(totalMemoryBytes: ctx.snapshot.memory.totalBytes, locale: ctx.locale)
            : nil
        var modelRows: [Wire] = []
        for rt in ctx.snapshot.localAIRuntimes.prefix(32) {
            if !rt.loadedModels.isEmpty {
                for model in rt.loadedModels.prefix(16) {
                    let size = model.vramBytes > 0 ? model.vramBytes : model.sizeBytes
                    var row: Wire = [
                        "id": "model-\(rt.id)-\(model.name)",
                        "title": model.name,
                        "subtitle": "\(rt.name) · \(formatBytes(size))",
                        "status": (rt.id == "ollama" && ctx.isUnloadingOllamaModels) ? t("释放中", "Freeing") : t("已加载", "Loaded"),
                        "tone": "accent",
                    ]
                    if rt.supportsModelUnload && !ctx.isUnloadingOllamaModels {
                        row["action"] = [
                            "id": "unload-ollama-models",
                            "title": t("释放显存", "Free VRAM"),
                            "style": "quiet",
                        ]
                    }
                    modelRows.append(row)
                }
            } else {
                let detail = rt.port.map { ":\($0) · \(formatBytes(rt.rssBytes))" } ?? formatBytes(rt.rssBytes)
                modelRows.append([
                    "id": "runtime-\(rt.id)",
                    "title": rt.name,
                    "subtitle": detail,
                    "status": t("运行中", "Running"),
                    "tone": "neutral",
                ])
            }
        }

        if modelRows.isEmpty {
            blocks.append(instrumentPanel(
                id: "empty-models",
                layout: "note",
                title: t("暂无运行中的本地模型", "No local models running"),
                subtitle: tierSubtitle,
                items: []
            ))
        } else {
            blocks.append(instrumentPanel(
                id: "models",
                layout: "rows",
                title: t("本地模型与运行时", "Local Models & Runtimes"),
                subtitle: tierSubtitle,
                items: modelRows
            ))
        }

        // Panel 3 (Conditional): Live MCP Server Topology (Active & Orphan with Reclaim)
        let mcp = ctx.snapshot.mcpTopology
        if mcp.activeCount > 0 || mcp.orphanCount > 0 {
            var mcpRows: [Wire] = []
            if mcp.orphanCount > 0 {
                let names = mcp.servers.filter(\.isOrphan).prefix(3).map(\.serverName).joined(separator: ", ")
                var row: Wire = [
                    "id": "mcp-orphans",
                    "title": t("孤儿 MCP 进程 · \(mcp.orphanCount) 个", "Orphan MCPs · \(mcp.orphanCount)"),
                    "subtitle": t("宿主已退出 · \(names)", "Host exited · \(names)"),
                    "value": formatBytes(mcp.orphanRSSBytes),
                    "status": ctx.isReclaimingOrphanMCPs ? t("回收中", "Reclaiming") : t("可回收", "Orphan"),
                    "tone": ctx.isReclaimingOrphanMCPs ? "accent" : "warning",
                ]
                if !ctx.isReclaimingOrphanMCPs {
                    row["action"] = [
                        "id": "reclaim-orphan-mcp",
                        "title": t("回收", "Reclaim"),
                        "style": "secondary",
                    ]
                }
                mcpRows.append(row)
            }
            if mcp.activeCount > 0 {
                let activeBytes = mcp.totalRSSBytes >= mcp.orphanRSSBytes ? mcp.totalRSSBytes - mcp.orphanRSSBytes : 0
                let activeInstances = mcp.servers.filter { !$0.isOrphan }
                let names = activeInstances.prefix(4).map(\.serverName).joined(separator: ", ")
                mcpRows.append([
                    "id": "mcp-active",
                    "title": t("活跃 MCP 服务 · \(mcp.activeCount) 个", "Active MCP Servers · \(mcp.activeCount)"),
                    "subtitle": names,
                    "value": formatBytes(activeBytes),
                    "tone": "neutral",
                ])
            }
            blocks.append(instrumentPanel(
                id: "mcp-topology",
                layout: "rows",
                title: t("MCP 服务拓扑", "MCP Topology"),
                items: mcpRows
            ))
        }

        return blocks
    }

    // MARK: - Tab 3: Storage (Decimal Disk Parity + Clear Tier-1 vs Tier-2 Separation + `visibleWhen`)

    private static func storageGovernanceTabBlocks(ctx: EnvironmentRenderContext, progressActionID: String) -> [Wire] {
        let t = ctx.locale.text
        var blocks: [Wire] = []

        if let note = ctx.storage.activeNotice(now: ctx.now) {
            blocks.append([
                "type": "callout",
                "id": "storage-notice",
                "title": t(note.titleZh, note.titleEn),
                "message": t(note.messageZh, note.messageEn),
                "tone": note.tone,
                "action": [
                    "id": "ai-storage-dismiss",
                    "title": t("知道了", "Dismiss"),
                    "style": "quiet",
                ],
            ])
        }

        // Panel 1: Volumes (decimal `formatDiskBytes` matching Tab 1 & macOS Finder; quiet neutral tone when healthy)
        let volumes: [Wire] = ctx.snapshot.disks.prefix(32).map { vol in
            let volTone = vol.isCriticalLowSpace ? "critical" : (vol.isWarningLowSpace ? "warning" : "neutral")
            return [
                "id": "volume-\(vol.mountPath)",
                "title": vol.name,
                "subtitle": t("可用 \(formatDiskBytes(vol.availableBytes))", "\(formatDiskBytes(vol.availableBytes)) free"),
                "value": "\(formatDiskBytes(vol.usedBytes)) / \(formatDiskBytes(vol.totalBytes))",
                "progress": TelemetryAlgorithms.quantizeNumberForJSON(vol.usedFraction, decimals: 3),
                "tone": volTone,
            ]
        }
        if !volumes.isEmpty {
            blocks.append(instrumentPanel(
                id: "volumes",
                layout: "storage",
                title: t("储存空间", "Storage"),
                items: volumes
            ))
        }

        // Panel 2: Explicit Tier-1 Stateless Cache Cleanup (never conflated with Tier-2 cleanableBytes!)
        let tier1ButtonTitle: String = switch ctx.optimization.phase {
        case .running: t("查看进度", "View progress")
        case .finished(_, false): t("查看结果", "Review results")
        default: t("清理与优化…", "Review cleanup…")
        }
        let tier1Subtitle: String = if ctx.autopilot.autoReclaimedBytes >= 1_048_576 {
            t(
                "仅清理可重建缓存、过期日志与旧更新残包，不触碰对话与模型（自动护航累计已释 \(formatBytes(ctx.autopilot.autoReclaimedBytes))）",
                "Regenerable caches, stale logs & old updaters only — never touches chats or models (\(formatBytes(ctx.autopilot.autoReclaimedBytes)) freed by autopilot)"
            )
        } else {
            t(
                "仅清理可重建缓存、过期日志与旧更新残包，不触碰对话、模型与个人文件",
                "Regenerable caches, stale logs & old updaters only — never touches chats, models, or personal files"
            )
        }
        blocks.append(instrumentPanel(
            id: "tier1-cleanup",
            layout: "note",
            title: t("基础缓存清理", "Stateless Cache Cleanup"),
            subtitle: tier1Subtitle,
            items: [],
            actions: [[
                "id": progressActionID,
                "title": tier1ButtonTitle,
                "systemImage": ctx.optimization.isRunning ? "arrow.triangle.2.circlepath" : "sparkles",
                "style": "secondary",
            ]]
        ))

        // Panel 3: Tier-2 AI Storage Governance (User-Decided, Last-Activity Retention, Trash Default, `visibleWhen` Whitelist)
        let scanned = ctx.storage.lastScannedAt != nil || !ctx.storage.items.isEmpty
        let busy = ctx.storage.isScanning || ctx.storage.isCleaningItemID != nil
        var candidateActions: [Wire] = []
        if !busy {
            candidateActions.append([
                "id": "rescan-ai-storage",
                "title": scanned ? t("重新扫描", "Rescan") : t("扫描空间", "Scan"),
                "style": "quiet",
            ])
            if ctx.storage.ignoredCount > 0 {
                candidateActions.append([
                    "id": "ai-storage-reset-ignored",
                    "title": t("恢复 \(ctx.storage.ignoredCount) 项", "Restore (\(ctx.storage.ignoredCount))"),
                    "style": "quiet",
                ])
            }
        }

        let cleanableItems = ctx.storage.items.filter { $0.actionMode != .revealOnly }
        let cleanRows: [Wire] = cleanableItems.prefix(128).map { item in
            let isCleaning = ctx.storage.isCleaningItemID == item.id
            var row: Wire = [
                "id": "candidate-\(item.id)",
                "title": item.localizedTitle(ctx.locale),
                "subtitle": item.localizedDetail(ctx.locale),
                "value": formatBytes(item.bytes),
            ]
            if isCleaning {
                row["status"] = t("处理中", "Cleaning")
                row["tone"] = "accent"
            } else if item.isDuplicateModel {
                row["badge"] = t("跨库重复", "Duplicate")
                row["tone"] = "warning"
            }
            if !busy {
                var action: Wire = [
                    "id": "ai-storage-clean::\(item.id)",
                    "title": t("清理", "Clean"),
                    "style": "secondary",
                ]
                if ctx.capabilities.supportsFormAction {
                    action["form"] = aiStorageCleanupFormSpec(
                        for: item,
                        locale: ctx.locale,
                        supportsVisibleWhen: ctx.capabilities.supportsInstruments
                    )
                }
                row["action"] = action
            }
            return row
        }

        if !cleanRows.isEmpty {
            blocks.append(instrumentPanel(
                id: "candidates",
                layout: "rows",
                title: t("AI 空间治理", "AI Storage Governance"),
                subtitle: t(
                    "共 \(formatBytes(ctx.storage.cleanableBytes)) · 按最后活跃时间筛选，默认移至废纸篓",
                    "\(formatBytes(ctx.storage.cleanableBytes)) · Filtered by last activity, Trash default"
                ),
                items: cleanRows,
                actions: candidateActions
            ))
        } else {
            let emptyTitle = scanned ? t("暂无可清理的 AI 空间项目", "No AI cleanup candidates") : t("尚未扫描 AI 工具文件", "AI tool files have not been scanned")
            let activity = ctx.storage.isScanning ? t("正在扫描 AI 空间…", "Scanning AI storage…") : t("正在清理…", "Cleaning…")
            let emptySub = ctx.storage.ignoredCount > 0
                ? t("已白名单隐藏 \(ctx.storage.ignoredCount) 项", "\(ctx.storage.ignoredCount) whitelisted items hidden")
                : nil
            blocks.append(instrumentPanel(
                id: "empty-candidates",
                layout: "note",
                title: busy ? activity : emptyTitle,
                subtitle: emptySub,
                items: [],
                actions: candidateActions
            ))
        }

        // Panel 4 (Conditional): Read-Only Advisories (Reveal in Finder)
        let manualRows: [Wire] = ctx.storage.items.filter { $0.actionMode == .revealOnly }.prefix(128).map { item in
            [
                "id": "review-\(item.id)",
                "title": item.localizedTitle(ctx.locale),
                "subtitle": item.localizedDetail(ctx.locale),
                "value": formatBytes(item.bytes),
                "action": [
                    "id": "ai-storage-reveal::\(item.id)",
                    "title": t("访达", "Finder"),
                    "style": "quiet",
                ],
            ]
        }
        if !manualRows.isEmpty {
            blocks.append(instrumentPanel(
                id: "manual",
                layout: "rows",
                title: t("只读大库与模型文件", "Inspect in Finder"),
                items: manualRows
            ))
        }

        return blocks
    }

    // MARK: - Cleanup Review & Execution (`progress`)

    private static func progressBlocks(
        _ state: OptimizationUIState,
        _ plan: [OptimizationStepKind],
        locale: MonitorLocale,
        compact: Bool,
        backActionID: String,
        now: Date
    ) -> [Wire] {
        let t = locale.text
        let back: Wire = ["id": backActionID, "title": t("返回环境", "Back to system"), "style": "secondary"]
        let done: Wire = ["id": "optimize-dismiss", "title": t("完成", "Done"), "style": "secondary"]
        func actions(_ list: [Wire]) -> Wire {
            ["type": "actions", "id": "cleanup-actions", "items": list]
        }
        func list(_ title: String, _ rows: [Wire]) -> Wire {
            ["type": "instrument", "id": "steps", "panel": ["layout": "rows", "title": title, "items": rows] as Wire]
        }
        func message(_ title: String, _ body: String, _ tone: String) -> Wire {
            ["type": "callout", "id": "cleanup-notice", "title": title, "message": body, "tone": tone]
        }

        switch state.phase {
        case let .running(index, count, current, progress, reclaimed, _, _):
            let item: Wire = [
                "id": "operation",
                "title": current.localizedTitle(locale),
                "subtitle": "\(index) / \(count) · " + t("已释放 ", "Reclaimed ") + formatBytes(reclaimed),
                "progress": min(1, max(0, progress)),
                "tone": "accent",
                "selected": true,
            ]
            let hero: Wire = ["type": "instrument", "id": "optimization", "panel": ["layout": "motion", "items": [item]] as Wire]
            let rows: [Wire] = plan.enumerated().map { i, step in
                var row: Wire = ["id": step.rawValue, "title": step.localizedTitle(locale)]
                if current == step {
                    row["status"] = t("进行中", "Running")
                    row["tone"] = "accent"
                } else {
                    row["status"] = i < index - 1 ? t("已处理", "Processed") : t("等待执行", "Pending")
                }
                return row
            }
            var result = [hero]
            if !rows.isEmpty { result.append(list(t("执行步骤", "Steps"), rows)) }
            if compact { result.append(actions([back])) }
            return result

        case let .finished(result, false):
            let failed = result.totalSteps == 0 || result.succeededSteps < result.totalSteps
            let skipped = result.skippedRunningApps
            let unchanged = result.reclaimedBytes == 0 && result.removedItems == 0 && !result.didCompactLaunchServices
            let title: String
            if failed {
                title = result.succeededSteps == 0 ? t("清理未完成", "Cleanup incomplete") : t("部分项目未完成", "Partially complete")
            } else if skipped > 0 {
                title = t("已跳过运行中的应用", "Running apps skipped")
            } else {
                title = unchanged ? t("未发现需要清理的文件", "Nothing to clean") : t("清理完成", "Cleanup complete")
            }
            var detail: String
            if result.reclaimedBytes > 0 {
                detail = t("已释放 ", "Reclaimed ") + formatBytes(result.reclaimedBytes)
            } else if result.removedItems > 0 {
                let count = result.removedItems
                detail = t("已移除 \(count) 项", count == 1 ? "Removed 1 item" : "Removed \(count) items")
            } else {
                detail = result.didCompactLaunchServices ? t("已整理应用注册信息", "App registrations compacted") : t("未删除文件", "No files deleted")
            }
            if failed && result.totalSteps > 0 {
                let missed = result.totalSteps - result.succeededSteps
                detail += t(" · \(missed)/\(result.totalSteps) 项未完成", " · \(missed)/\(result.totalSteps) steps incomplete")
            }
            if skipped > 0 {
                let apps = skipped == 1 ? "1 running app" : "\(skipped) running apps"
                detail += t("。已跳过 \(skipped) 个运行中的应用，退出后可重新检查。", ". Skipped \(apps). Quit and check again.")
            } else if failed {
                detail += t("。可稍后重试。", ". Try again later.")
            }
            var blocks = [message(title, detail, failed ? "warning" : (unchanged || skipped > 0 ? "neutral" : "success"))]
            let rows: [Wire] = result.breakdowns.map { outcome in
                let empty = outcome.reclaimedBytes == 0 && outcome.removedItems == 0
                let symbol: String, status: String
                if !outcome.succeeded {
                    symbol = "exclamationmark.circle"
                    status = t("未完成", "Incomplete")
                } else if outcome.kind == .launchServices {
                    symbol = "checkmark.circle"
                    status = t("已处理", "Processed")
                } else if empty {
                    symbol = "minus.circle"
                    status = outcome.skippedRunningApps > 0 ? t("已跳过", "Skipped") : t("无需清理", "Nothing to clean")
                } else {
                    symbol = "checkmark.circle"
                    status = outcome.reclaimedBytes > 0
                        ? formatBytes(outcome.reclaimedBytes)
                        : t("已移除 \(outcome.removedItems) 项", "\(outcome.removedItems) removed")
                }
                var row: Wire = [
                    "id": outcome.kind.rawValue,
                    "title": outcome.kind.localizedShortCategory(locale),
                    "systemImage": symbol,
                    "status": status,
                    "tone": outcome.succeeded ? "neutral" : "warning",
                ]
                if outcome.skippedRunningApps > 0 && !empty {
                    row["subtitle"] = t("另有运行中的应用已跳过", "Skipped running apps")
                } else if !outcome.succeeded && outcome.reclaimedBytes > 0 {
                    row["subtitle"] = t("已释放 ", "Reclaimed ") + formatBytes(outcome.reclaimedBytes)
                }
                return row
            }
            if !rows.isEmpty { blocks.append(list(t("清理明细", "Cleanup details"), rows)) }
            return blocks + [actions([done])]

        default:
            break
        }

        if let cooldown = state.activeCooldownNotice(now: now) {
            return [
                message(
                    t("刚刚清理过", "Recently cleaned"),
                    t("请在 \(cooldown.remainingSeconds) 秒后重试", "Retry in \(cooldown.remainingSeconds)s"),
                    "neutral"
                ),
                actions([done]),
            ]
        }
        guard !plan.isEmpty else {
            return [
                message(t("暂无清理项目", "Nothing to clean"), t("稍后再试。", "Try again later."), "neutral"),
                actions([back]),
            ]
        }

        let steps: [Wire] = plan.map { ["id": $0.rawValue, "title": $0.localizedTitle(locale)] }
        let review = list(t("清理范围", "Cleanup scope"), steps)
        let warning = message(
            t("确认清理", "Confirm cleanup"),
            t(
                "仅清理可重建缓存、过期日志与旧更新残包，不触碰对话记录、模型权重与个人文件；跳过运行中的应用，删除后无法撤销。",
                "Clears regenerable caches, stale logs, and old updaters only — never touches conversations, models, or personal files. Running apps are skipped. Removal cannot be undone."
            ),
            "warning"
        )
        let start: Wire = ["id": "optimize-now", "title": t("开始清理", "Start cleanup"), "style": "primary", "systemImage": "play"]
        return [review, warning, actions(compact ? [back, start] : [start])]
    }

    // MARK: - Small Shared Builders

    private static func instrumentPanel(
        id: String,
        layout: String,
        title: String? = nil,
        subtitle: String? = nil,
        tone: String? = nil,
        items: [Wire],
        actions: [Wire] = []
    ) -> Wire {
        var panel: Wire = ["layout": layout, "items": items]
        if let title { panel["title"] = title }
        if let subtitle { panel["subtitle"] = subtitle }
        if let tone { panel["tone"] = tone }
        if !actions.isEmpty { panel["actions"] = actions }
        return ["type": "instrument", "id": id, "panel": panel]
    }

    private static func compactGigabytes(_ bytes: UInt64) -> String {
        let gb = Double(bytes) / 1_073_741_824.0
        if abs(gb - gb.rounded()) < 0.05 {
            return "\(Int(gb.rounded()))"
        }
        return String(format: "%.1f", gb)
    }

    private static func keepAwakeActionDescriptor(
        displayPower: DisplayPowerState,
        compact: Bool,
        locale: MonitorLocale,
        now: Date
    ) -> (title: String, symbol: String, style: String) {
        let t = locale.text
        if displayPower.keepAwakeEnabled {
            if displayPower.keepAwakePauseReason != nil {
                return (compact ? t("常亮暂停", "Paused") : t("常亮暂停", "Awake Paused"), "cup.and.saucer", "quiet")
            }
            if !compact, let dur = displayPower.formattedAwakeDuration(now: now, locale: locale) {
                return (t("常亮中 · \(dur)", "Awake · \(dur)"), "cup.and.saucer.fill", "secondary")
            }
            return (t("常亮中", "Awake On"), "cup.and.saucer.fill", "secondary")
        }
        return (compact ? t("屏幕常亮", "Awake") : t("屏幕常亮", "Keep Awake"), "cup.and.saucer", "secondary")
    }
}
