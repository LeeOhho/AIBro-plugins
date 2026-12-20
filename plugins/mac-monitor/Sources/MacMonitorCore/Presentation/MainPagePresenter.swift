import CryptoKit
import Foundation

extension MacMonitorPresenter {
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
        autopilot: AutopilotUIState = .empty,
        updatesExpanded: Bool = false,
        aiStorageExpanded: Bool = false,
        isUnloadingOllamaModels: Bool = false,
        failedModelUnload: String? = nil,
        isReclaimingOrphanMCPs: Bool = false,
        environmentPage: EnvironmentPage = .system,
        plan: [OptimizationStepKind] = [],
        now: Date = .now
    ) -> [String: Any] {
        let caps = hostCapabilities ?? HostUICapabilities(
            supportsBarsBlock: supportsBarsBlock,
            supportsFormAction: supportsFormAction
        )
        if caps.supportsInstruments {
            return environmentDocument(EnvironmentRenderContext(
                snapshot: snapshot,
                options: options,
                locale: locale,
                capabilities: caps,
                optimization: optimization,
                updates: updates,
                displayPower: displayPower,
                storage: aiStorage,
                autopilot: autopilot,
                isUnloadingOllamaModels: isUnloadingOllamaModels,
                failedModelUnload: failedModelUnload,
                isReclaimingOrphanMCPs: isReclaimingOrphanMCPs,
                page: environmentPage,
                plan: plan,
                compact: false,
                now: now
            ))
        }

        let effectiveFormAction = caps.supportsFormAction
        var blocks = mainLayer1Notices(
            snapshot: snapshot,
            options: options,
            locale: locale,
            optimization: optimization,
            updates: updates,
            displayPower: displayPower,
            now: now
        )

        // ━━━ Layer 2: Live Compute & Process Cockpit ━━━
        let memComposition = caps.supportsComposition ? memoryCompositionBlock(snapshot: snapshot, locale: locale) : nil
        let primaryCards = buildPrimaryTelemetryCards(
            snapshot: snapshot,
            caps: caps,
            locale: locale,
            hasMemoryComposition: memComposition != nil
        )

        let updatesSection = environmentUpdatesBlocks(
            state: updates,
            options: options,
            doctor: snapshot.doctor,
            autopilot: autopilot,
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

        // 2c. Conditional Local AI Runtimes (Ollama loaded models / LM Studio / llama.cpp / MLX / Docker / OrbStack + MCP)
        if let localAIBlock = localAIRuntimesBlock(
            snapshot: snapshot,
            supportsWashRows: caps.supportsChartStyles,
            isUnloadingOllamaModels: isUnloadingOllamaModels,
            isReclaimingOrphanMCPs: isReclaimingOrphanMCPs,
            locale: locale
        ) {
            blocks.append(localAIBlock)
        }

        // 2d. Compact App-Grouped High-Usage Processes List immediately below telemetry cockpit for direct diagnosis
        blocks.append(buildMainProcessesBlock(
            snapshot: snapshot,
            options: options,
            caps: caps,
            locale: locale,
            limit: 6
        ))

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
        if let barsBlock = buildPerCoreCPUBarsBlock(snapshot: snapshot, caps: caps, locale: locale) {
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

        let subtitle = hardwareSubtitle(
            snapshot: snapshot,
            displayPower: displayPower,
            autopilot: autopilot,
            locale: locale
        )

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
            "subtitle": subtitle,
            "headerActions": headerActions,
            "blocks": blocks,
            "refreshedAt": formatISO8601(snapshot.timestamp),
        ]
    }

    // MARK: - Shared Main Window Section Builders (Reused by Legacy & v3.0.1+ Instrument Tabs)

    internal static func hardwareSubtitle(
        snapshot: MacSystemSnapshot,
        displayPower: DisplayPowerState,
        autopilot: AutopilotUIState,
        locale: MonitorLocale
    ) -> String {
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
        } else if displayPower.autoKeepAwakeActive || autopilot.smartKeepAwakeActive {
            subtitleParts.append(locale.text("智能防休眠中", "Smart Awake"))
        } else if snapshot.hardware.uptimeSeconds > 0 {
            subtitleParts.append(locale.text(
                "已运行 \(localizedUptime(snapshot.hardware.uptimeSeconds, locale))",
                "Up \(localizedUptime(snapshot.hardware.uptimeSeconds, locale))"
            ))
        }
        return subtitleParts.joined(separator: " · ")
    }

    internal static func mainLayer1Notices(
        snapshot: MacSystemSnapshot,
        options: MonitorOptions,
        locale: MonitorLocale,
        optimization: OptimizationUIState,
        updates: EnvironmentUpdateUIState,
        displayPower: DisplayPowerState,
        now: Date
    ) -> [[String: Any]] {
        let thermalStr = localizedThermal(snapshot.cpu.thermalState, locale)
        var blocks: [[String: Any]] = []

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

        for insight in EnvironmentInsightEngine.synthesizeInsights(snapshot: snapshot, locale: locale).prefix(3) {
            blocks.append(insight.toCalloutBlock())
        }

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
        return blocks
    }

    internal static func buildPrimaryTelemetryCards(
        snapshot: MacSystemSnapshot,
        caps: HostUICapabilities,
        locale: MonitorLocale,
        hasMemoryComposition: Bool
    ) -> [[String: Any]] {
        let effectiveBarsBlock = caps.supportsBarsBlock
        let cpuInt = Int(snapshot.cpu.usagePercent.rounded())
        let gpuInt = snapshot.gpu.deviceUtilization.map { Int($0.rounded()) }
        let memInt = Int((snapshot.memory.usedFraction * 100).rounded())
        let portName = localizedNetworkPort(snapshot.network.interfaceDisplayName, locale)
        let loadPrefix = locale.text("负载", "Load")
        let coreDetail = [
            localizedTopology(snapshot.cpu, locale),
            String(format: "%@ %.2f", loadPrefix, snapshot.cpu.load1),
        ].joined(separator: " · ")
        let gpuDetailParts: [String] = [
            snapshot.gpu.rendererUtilization.map { locale.text("渲染 \(Int($0.rounded()))%", "Render \(Int($0.rounded()))%") },
            snapshot.gpu.inUseMemoryBytes.map { locale.text("显存 \(formatBytes($0))", "VRAM \(formatBytes($0))") },
        ].compactMap { $0 }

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
            "badge": snapshot.doctor.systemProxyPortDead ? locale.text("代理离线", "Proxy Off") : portName,
            "badgeTone": snapshot.doctor.systemProxyPortDead ? "critical" : "neutral",
            "value": hasLiveDelta ? pageRxFormatted.value : "—",
            "detail": netDetailParts.joined(separator: " · "),
            "tone": snapshot.doctor.systemProxyPortDead ? "critical" : (hasLiveDelta ? "accent" : "neutral"),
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
        if hasLiveDelta { cpuCard["unit"] = "%" }
        if let cpuTemp = snapshot.sensors.cpuTempCelsius {
            cpuCard["badge"] = formatTemp(cpuTemp)
            cpuCard["badgeTone"] = tempTone(cpuTemp)
        }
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
        if gpuInt != nil { gpuCard["unit"] = "%" }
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

        let memBadgeTone = snapshot.memory.pressureLevel >= 4 ? "critical" : (snapshot.memory.pressureLevel >= 2 ? "warning" : "neutral")
        let pressureStr = localizedPressure(snapshot.memory.pressureLevel, locale)
        var memDetailParts = ["\(formatBytes(snapshot.memory.usedBytes)) / \(formatBytes(snapshot.memory.totalBytes))"]
        if snapshot.aiProcessFootprint.totalRSSBytes >= 256 * 1_048_576 {
            memDetailParts.append("AI \(formatBytes(snapshot.aiProcessFootprint.totalRSSBytes))")
        } else if !hasMemoryComposition {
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
            "label": locale.text("统一内存", "Memory"),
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
            if !avail.unit.isEmpty { diskCard["unit"] = avail.unit }
            primaryCards.append(diskCard)
        }

        primaryCards.append(primarySixthCard(snapshot: snapshot, caps: caps, locale: locale))
        return primaryCards
    }

    internal static func buildMainProcessesBlock(
        snapshot: MacSystemSnapshot,
        options: MonitorOptions,
        caps: HostUICapabilities,
        locale: MonitorLocale,
        limit: Int
    ) -> [String: Any] {
        let runawayByPID = Dictionary(uniqueKeysWithValues: snapshot.processAlerts.map { ($0.pid, $0) })
        let topPageProcs = Array(snapshot.topProcesses.prefix(limit))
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
        return [
            "type": "list",
            "id": "page-processes",
            "title": procTitleParts.joined(separator: " · "),
            "layout": "compact",
            "rows": procRows,
        ]
    }

    internal static func buildPerCoreCPUBarsBlock(
        snapshot: MacSystemSnapshot,
        caps: HostUICapabilities,
        locale: MonitorLocale
    ) -> [String: Any]? {
        guard caps.supportsBarsBlock, !snapshot.cpu.perCoreUsage.isEmpty else { return nil }
        let cpuInt = Int(snapshot.cpu.usagePercent.rounded())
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
        return barsBlock
    }

    /// Adaptive 6th Bento card on the main page:
    /// - Laptop: 12-tick precision battery dial (`ring` + `showsValue: true`) + system power & remaining time / health
    /// - Desktop with live power: total system watts (`sparkline` + `unit: "W"`) + fan RPM badge & thermal state
    /// - Desktop with fan only: fan RPM (`segments: 12` + `unit: "RPM"`)
    /// - Fallback: thermal & load pure `readout`
    internal static func primarySixthCard(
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


    /// Produces a stable row ID for process lists so multi-process `.app` bundles (whose lead Renderer PID
    /// swaps frequently) keep identical IDs across ticks, enabling Host v2.8.0's `230ms` in-place damped transitions.
    public static func stableProcessRowID(prefix: String, proc: ProcessSnapshot) -> String {
        if let bundle = TelemetryAlgorithms.outerBundlePath(proc.command) {
            // Never include an installation path in a UI document.
            let token = SHA256.hash(data: Data(bundle.utf8)).prefix(12).map { String(format:"%02x",$0) }.joined()
            return "\(prefix)-app-\(token)"
        }
        if proc.processCount > 1 || TelemetryAlgorithms.extractAppBundleName(fromCommand: proc.command) != nil {
            let slug = proc.name.lowercased().replacingOccurrences(of: " ", with: "-")
            return "\(prefix)-app-\(slug)"
        }
        return "\(prefix)-\(proc.name)-\(proc.pid)"
    }

    /// Host v2.8.0 `type: "composition"` stacked bar for Apple Silicon Unified Memory breakdown
    /// (App / Wired+VRAM / Compressed / Cached / Available) with bidirectional hover-linked legend.
    internal static func memoryCompositionBlock(snapshot: MacSystemSnapshot, locale: MonitorLocale) -> [String: Any]? {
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

    /// Conditional Layer 2 list showing running local AI inference runtimes, gateways, dev container engines,
    /// and live MCP server process topology (with one-click Ollama VRAM unload & orphan MCP reclamation).
    /// Returns `nil` when none are running so idle pages stay completely noise-free.
    internal static func localAIRuntimesBlock(
        snapshot: MacSystemSnapshot,
        supportsWashRows: Bool = false,
        isUnloadingOllamaModels: Bool = false,
        isReclaimingOrphanMCPs: Bool = false,
        locale: MonitorLocale
    ) -> [String: Any]? {
        let mcp = snapshot.mcpTopology
        guard !snapshot.localAIRuntimes.isEmpty || mcp.activeCount > 0 || mcp.orphanCount > 0 else {
            return nil
        }
        let visible = Array(snapshot.localAIRuntimes.prefix(6))
        let runtimeMem = snapshot.localAIRuntimes.reduce(UInt64(0)) { $0 &+ $1.effectiveMemoryBytes }
        let totalMem = runtimeMem &+ mcp.totalRSSBytes
        let totalRAM = max(UInt64(1), snapshot.memory.totalBytes)

        var rows: [[String: Any]] = visible.map { rt in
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
                if rt.idleSeconds >= 300 && rt.cpuPercent < 2.0 {
                    subtitleParts.append(locale.text("闲置 \(Int(rt.idleSeconds) / 60)m", "Idle \(Int(rt.idleSeconds) / 60)m"))
                }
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
            if rt.id == "ollama" && isUnloadingOllamaModels {
                row["symbol"] = "arrow.triangle.2.circlepath"
                row["state"] = "running"
                row["badge"] = locale.text("释放中", "Freeing")
                row["badgeTone"] = "accent"
            } else if !rt.loadedModels.isEmpty {
                row["badge"] = locale.text("\(rt.loadedModels.count) 模型", "\(rt.loadedModels.count) loaded")
                row["badgeTone"] = "accent"
                if rt.supportsModelUnload {
                    row["action"] = [
                        "id": "unload-ollama-models",
                        "title": locale.text("释放显存", "Free VRAM"),
                        "style": "quiet",
                    ]
                }
            } else if let port = rt.port {
                row["badge"] = ":\(port)"
                row["badgeTone"] = "neutral"
            }
            return row
        }

        if mcp.activeCount > 0 {
            let activeInstances = mcp.servers.filter { !$0.isOrphan }
            let activeBytes = mcp.totalRSSBytes >= mcp.orphanRSSBytes ? mcp.totalRSSBytes - mcp.orphanRSSBytes : 0
            var seenHosts: Set<String> = []
            var hostList: [String] = []
            for inst in activeInstances {
                if let h = inst.hostAppName, !h.isEmpty, seenHosts.insert(h).inserted {
                    hostList.append(h)
                }
            }
            let serverPreview = activeInstances.prefix(3).map(\.serverName).joined(separator: ", ")
            let hostPrefix = hostList.prefix(2).joined(separator: " / ")
            let sub = [hostPrefix, serverPreview].filter { !$0.isEmpty }.joined(separator: " · ")
            let frac = min(1.0, max(0.03, Double(activeBytes) / Double(totalRAM)))
            rows.append([
                "id": "local-ai-mcp-active",
                "symbol": "point.3.connected.trianglepath.dotted",
                "title": locale.text("活跃 MCP 服务 · \(mcp.activeCount) 个", "Active MCP Servers · \(mcp.activeCount)"),
                "subtitle": sub,
                "value": formatBytes(activeBytes),
                "progress": TelemetryAlgorithms.quantizeNumberForJSON(frac, decimals: 3),
                "visual": ["form": supportsWashRows ? "wash" : "track"],
            ])
        }

        if mcp.orphanCount > 0 {
            let orphanInstances = mcp.servers.filter(\.isOrphan)
            let orphanNames = orphanInstances.prefix(3).map(\.serverName).joined(separator: ", ")
            let more = orphanInstances.count > 3 ? locale.text(" 等", "…") : ""
            let frac = min(1.0, max(0.03, Double(mcp.orphanRSSBytes) / Double(totalRAM)))
            var orphanRow: [String: Any] = [
                "id": "local-ai-mcp-orphans",
                "symbol": isReclaimingOrphanMCPs ? "arrow.triangle.2.circlepath" : "exclamationmark.arrow.triangle.2.circlepath",
                "title": locale.text("孤儿 MCP 进程 · \(mcp.orphanCount) 个", "Orphan MCPs · \(mcp.orphanCount)"),
                "subtitle": locale.text("宿主已退出 · \(orphanNames)\(more)", "Host exited · \(orphanNames)\(more)"),
                "value": formatBytes(mcp.orphanRSSBytes),
                "badge": isReclaimingOrphanMCPs ? locale.text("回收中", "Reclaiming") : locale.text("孤儿", "Orphan"),
                "badgeTone": isReclaimingOrphanMCPs ? "accent" : "warning",
                "progress": TelemetryAlgorithms.quantizeNumberForJSON(frac, decimals: 3),
                "visual": ["form": supportsWashRows ? "wash" : "track"],
            ]
            if isReclaimingOrphanMCPs {
                orphanRow["state"] = "running"
            } else {
                orphanRow["action"] = [
                    "id": "reclaim-orphan-mcp",
                    "title": locale.text("回收", "Reclaim"),
                    "style": "secondary",
                ]
            }
            rows.append(orphanRow)
        }

        let nonWeightRuntimeIDs: Set<String> = [
            "orbstack", "docker", "podman", "lima", "apple-container", "magpie", "litellm",
        ]
        var titleParts = [
            totalMem >= 1_048_576
                ? locale.text("本地 AI 运行时 · 共占 \(formatBytes(totalMem))", "Local AI Runtimes · \(formatBytes(totalMem))")
                : locale.text("本地 AI 运行时", "Local AI Runtimes"),
        ]
        if snapshot.localAIRuntimes.contains(where: { !nonWeightRuntimeIDs.contains($0.id) }) && snapshot.memory.totalBytes > 0 {
            titleParts.append(TelemetryAlgorithms.recommendedLocalModelTier(
                totalMemoryBytes: snapshot.memory.totalBytes,
                locale: locale
            ))
        }
        return [
            "type": "list",
            "id": "page-local-ai",
            "title": titleParts.joined(separator: " · "),
            "layout": "compact",
            "rows": rows,
        ]
    }

    /// Compact list for hardware display/power controls, additional mounted volumes (`disks.dropFirst()`),
    /// and connected Bluetooth peripherals — anchoring external display and fallback Keep Awake controls
    /// cleanly inside rows instead of floating action strips (v2.8.1 Principle 4).
    internal static func peripheralsListBlock(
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
