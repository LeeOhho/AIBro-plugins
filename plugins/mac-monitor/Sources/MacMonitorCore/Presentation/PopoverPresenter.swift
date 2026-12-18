import Foundation

extension MacMonitorPresenter {
    // MARK: 2. Menu Bar Popover Document (`popover.render` — Compact 380pt 2-Column Bento Cards)

    public static func popoverDocument(
        snapshot: MacSystemSnapshot,
        options: MonitorOptions,
        locale: MonitorLocale = .zhHans,
        optimization: OptimizationUIState = .idle,
        updates: EnvironmentUpdateUIState = .empty,
        displayPower: DisplayPowerState = .initial,
        hostCapabilities: HostUICapabilities = .legacy,
        environmentPage: EnvironmentPage = .system,
        aiStorage: AIStorageGovernanceUIState = .empty,
        autopilot: AutopilotUIState = .empty,
        isUnloadingOllamaModels: Bool = false,
        failedModelUnload: String? = nil,
        isReclaimingOrphanMCPs: Bool = false,
        plan: [OptimizationStepKind] = [],
        now: Date = .now
    ) -> [String: Any] {
        if hostCapabilities.supportsInstruments {
            return environmentDocument(EnvironmentRenderContext(
                snapshot: snapshot,
                options: options,
                locale: locale,
                capabilities: hostCapabilities,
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
                compact: true,
                now: now
            ))
        }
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


    /// Adaptive 4th Bento card for the 380pt menu bar popover (strictly 3-row card, zero `detail`):
    /// 1. Urgent low-battery Bluetooth device (<= 25%) always surfaces immediately
    /// 2. Laptop (`hasBattery`): Mac battery percentage + live state / remaining time / wattage
    /// 3. Desktop with battery-reporting Bluetooth device: lowest-battery peripheral with CJK-truncated badge
    /// 4. Desktop with live power watts: total system power (`W`) + fan RPM badge (avoids useless "蓝牙 0 台")
    /// 5. Fallback: connected Bluetooth device count if any, else thermal readout
    internal static func popoverFourthCard(snapshot: MacSystemSnapshot, locale: MonitorLocale) -> [String: Any] {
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

}
