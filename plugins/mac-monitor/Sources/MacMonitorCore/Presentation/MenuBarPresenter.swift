import Foundation

extension MacMonitorPresenter {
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
        var output = statusReading(snapshot: snapshot, options: options, locale: locale, optimization: optimization,
                                   updates: updates, displayPower: displayPower, now: now)
        let count = updates.items.filter(\.canOneClickUpdate).count
        output["sidebarText"] = count > 0 ? locale.text("\(count) 项更新", count == 1 ? "1 update" : "\(count) updates") : ""
        output["sidebarAttention"] = false
        return output
    }

    private static func statusReading(snapshot: MacSystemSnapshot, options: MonitorOptions, locale: MonitorLocale,
                                      optimization: OptimizationUIState, updates: EnvironmentUpdateUIState,
                                      displayPower: DisplayPowerState, now: Date) -> [String: Any] {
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

}
