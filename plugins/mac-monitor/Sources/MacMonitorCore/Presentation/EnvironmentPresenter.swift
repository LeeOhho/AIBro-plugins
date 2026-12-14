import Foundation

public enum EnvironmentPage: String, Sendable {
    case system, tools, storage, progress, advanced
}

extension MacMonitorPresenter {
    private typealias Wire = [String: Any]

    static func environmentDocument(_ snapshot: MacSystemSnapshot, _ locale: MonitorLocale,
                                    _ optimization: OptimizationUIState, _ updates: EnvironmentUpdateUIState,
                                    _ storage: AIStorageGovernanceUIState, _ page: EnvironmentPage,
                                    plan: [OptimizationStepKind], compact: Bool, notices: [[String: Any]], now: Date) -> [String: Any] {
        let t = locale.text
        let title = localizedPluginName(locale)
        let effectivePage: EnvironmentPage = (compact && page == .advanced) ? .system : page
        let locations: [(EnvironmentPage,String)] = [(.system,t("本机状态","System")), (.tools,t("工具与模型","Tools & models")),
                                                     (.storage,t("空间","Storage"))]
        let tabs: [Wire] = locations.map { ["id": "environment-"+$0.0.rawValue, "title": $0.1, "style": $0.0 == effectivePage ? "primary" : "quiet"] }
        let inspect: String
        switch optimization.phase {
        case .running: inspect = t("查看进度", "View progress")
        case .finished(_, false): inspect = t("查看清理结果", "Review results")
        default: inspect = t("清理与优化…", "Review cleanup…")
        }
        let link: Wire = ["id":"environment-progress", "title":inspect,
                          "systemImage":"sparkles", "style":"secondary"]
        let more: Wire = ["id":"environment-advanced","title":t("详细监控与管理","Detailed monitoring"),"systemImage":"ellipsis.circle","style":"quiet"]
        let disk: Wire = ["id":"environment-storage","title":t("查看空间","Inspect storage")]
        let scanned = storage.lastScannedAt != nil || !storage.items.isEmpty
        let available = storage.isScanning ? t("扫描中…","Scanning…") :
            scanned ? formatBytes(storage.cleanableBytes) : t("尚未扫描","Not scanned")
        var blocks = [Wire]()
        var doc: Wire = ["title": title, "refreshedAt": formatISO8601(snapshot.timestamp)]
        let showProgress = page == .progress
        func add(_ mode: String, _ id: String, _ rows: [Wire], title: String? = nil, subtitle: String? = nil,
                 tone: String? = nil, actions: [Wire] = []) {
            var body: Wire = ["layout":mode, "items":rows]
            body["title"] = title
            body["subtitle"] = subtitle
            body["tone"] = tone
            if !actions.isEmpty { body["actions"] = actions }
            if blocks.isEmpty && !compact && !showProgress {
                body["choices"] = tabs
                body["tabs"] = true
            }
            blocks.append(["type":"instrument","id":id,"panel":body])
        }
        if !compact {
            doc["headerActions"] = showProgress ?
                [["id":"environment-system","title":t("返回环境","Back to system"),"systemImage":"chevron.left","style":"secondary"]] : [link]
        }
        if showProgress {
            blocks = progressBlocks(optimization, plan, locale: locale, compact: compact, now: now)
            blocks += notices.filter { ($0["id"] as? String) != "opt-status" }
        } else {
            if compact {
                blocks.append(["type": "actions", "id": "env-pop-tabs", "items": tabs])
            }
            if effectivePage == .system {
                add("meters", "system-readings", environmentMeters(snapshot, locale))
                if compact {
                    blocks += notices
                    add("rows", "system-health", quickHealth(snapshot, locale))
                    let runtimes = environmentRuntimes(snapshot, locale, models: false)
                    if !runtimes.isEmpty {
                        add("rows", "local-runtimes", runtimes, title:t("本地运行时","Local runtimes"))
                    }
                    let cleanup = scanned || storage.isScanning ? t("可清理 ","Cleanable ") + available : t("本机存储","Local storage")
                    add("note", "quick-optimize", [], title:cleanup, actions:[link])
                } else {
                    blocks += notices
                    // Mach reports per-core loads by logical index. perflevel counts alone
                    // don't establish which logical ID belongs to a given performance cluster.
                    let cores = snapshot.cpu.perCoreUsage.prefix(128).enumerated().map { i, percent -> Wire in
                        ["id":"core-\(i)", "title":"C\(i+1)", "value":"\(Int(percent.rounded()))%",
                         "progress":min(1,max(0,percent/100))]
                    }
                    if snapshot.hasLiveDelta && !cores.isEmpty {
                        let pressure = snapshot.memory.pressureLevel
                        add("segments", "cpu-cores", cores, title:t("核心负载","Core load"),
                            subtitle:t("内存压力 · ","Memory pressure · ")+localizedPressure(pressure, locale),
                            tone:pressure == 4 ? "critical" : pressure == 2 ? "warning" : "success")
                    }
                    let runtimes = environmentRuntimes(snapshot, locale, models: false)
                    if !runtimes.isEmpty {
                        add("rows", "local-runtimes", runtimes, title:t("本地运行时","Local runtimes"), actions:[more])
                    }
                    add("note", "space", [], title:t("AI 工具可清理空间 · ","AI tool cleanup · ")+available, actions:[disk])
                    if runtimes.isEmpty {
                        blocks.append(["type":"actions","id":"management","items":[more]])
                    }
                }
            } else if effectivePage == .tools {
                let check: Wire = ["id":"check-updates","title":t("检查更新","Check updates"),"style":"quiet","systemImage":"arrow.clockwise"]
                let tools = updates.items.prefix(128).enumerated().map { i, item -> Wire in
                    var row: Wire = ["id":"tool-\(i)","title":item.name,"subtitle":item.installedVersion]
                    let (description,tone): (String,String) = switch item.status {
                    case .upToDate: (t("已就绪","Ready"),"success")
                    case .updated: (t("已更新","Updated"),"success")
                    case .updateAvailable: (t("可更新","Available"),"accent")
                    case .updating: (t("更新中","Updating"),"accent")
                    case .deferredRunning: (t("退出后更新","Quit to update"),"warning")
                    case .failed: (t("检查失败","Failed"),"critical")
                    }
                    row["status"] = description
                    row["tone"] = tone
                    if item.status.isPendingUpdate {
                        if !compact { row["action"] = more }
                        if let v = item.latestVersion { row["subtitle"] = item.installedVersion + " → " + v }
                    }
                    return row
                }
                if tools.isEmpty {
                    add("note","check-tools",[],title:updates.isBusy ? t("正在检查…","Checking…") : t("暂无工具清单","No tools listed"),actions:updates.isBusy ? [] : [check])
                } else {
                    add("rows","tools",tools,title:t("开发工具","Developer tools"), actions:updates.isBusy ? [] : [check])
                }
                let models = environmentRuntimes(snapshot, locale, models: true)
                if models.isEmpty {
                    add("note","empty-models",[],title:t("暂无正在运行的本地模型","No local models running"),actions:compact ? [] : [more])
                } else {
                    add("rows","models",models,title:t("本地模型","Local models"),actions:compact ? [] : [more])
                }
                blocks += notices
            } else {
                let volumes = snapshot.disks.prefix(32).enumerated().map { i, volume -> Wire in
                    ["id":"volume-\(i)","title":volume.name,
                     "value":formatBytes(volume.usedBytes)+" / "+formatBytes(volume.totalBytes),
                     "progress":volume.usedFraction,"tone":volume.isCriticalLowSpace ? "critical" : "accent"]
                }
                if !volumes.isEmpty { add("storage","volumes",volumes,title:t("储存空间","Storage")) }
                let rescan: Wire = ["id":"rescan-ai-storage","title":scanned ? t("重新扫描","Rescan") : t("扫描空间","Scan storage"),"style":"quiet"]
                let clean = storage.items.filter { $0.actionMode != .revealOnly }.prefix(128).enumerated().map { i, item -> Wire in
                    var row: Wire = ["id":"candidate-\(i)","title":item.localizedTitle(locale),
                                     "subtitle":item.localizedDetail(locale),"value":formatBytes(item.bytes)]
                    if storage.isCleaningItemID == nil && !storage.isScanning {
                        row["action"] = ["id":"ai-storage-clean::"+item.id,"title":t("清理","Clean"),"form":aiStorageCleanupFormSpec(for:item,locale:locale)] as Wire
                    }
                    return row
                }
                let busy = storage.isScanning || storage.isCleaningItemID != nil
                if !clean.isEmpty {
                    add("rows","candidates",clean,title:t("可清理项目","Cleanup candidates"),actions:busy ? [] : [rescan])
                } else {
                    let empty = scanned ? t("暂无可清理项目","No cleanup candidates") : t("尚未扫描 AI 工具文件","AI tool files have not been scanned")
                    let activity = storage.isScanning ? t("扫描中…","Scanning…") : t("正在清理…","Cleaning…")
                    add("note","empty-candidates",[],title:busy ? activity : empty,actions:busy ? [] : [rescan])
                }
                let manual = storage.items.filter { $0.actionMode == .revealOnly }.prefix(128).enumerated().map { i, item -> Wire in
                    ["id":"review-\(i)", "title":item.localizedTitle(locale), "subtitle":item.localizedDetail(locale),
                     "value":formatBytes(item.bytes),"action":["id":"ai-storage-reveal::"+item.id, "title":t("在访达中显示","Show in Finder"),"style":"quiet"]]
                }
                if !manual.isEmpty { add("rows","manual",manual,title:t("仅查看文件","Inspect in Finder")) }
                if let note = storage.activeNotice(now:now) {
                    add("note","storage-notice",[],title:t(note.messageZh,note.messageEn),tone:note.tone)
                }
                if !compact {
                    add("note","storage-detail",[],title:clean.isEmpty ? nil : t("选择项目可查看清理范围和保留天数。","Review the target and retention before cleaning."),actions:[more])
                }
                blocks += notices
            }
        }
        doc["blocks"] = blocks
        return doc
    }

    private static func quickHealth(_ s: MacSystemSnapshot, _ l: MonitorLocale) -> [Wire] {
        let t = l.text
        let pressure = s.memory.pressureLevel
        var rows: [Wire] = [
            ["id":"pressure", "title":t("内存压力","Memory pressure"), "systemImage":"memorychip",
             "status":localizedPressure(pressure,l), "tone":pressure == 4 ? "critical" : pressure == 2 ? "warning" : "neutral"]
        ]
        let rate = s.network
        if s.hasLiveDelta {
            rows.append(["id":"network", "title":t("网络","Network"), "systemImage":"network",
                         "subtitle":"↑ " + formatRate(rate.txBytesPerSec), "value":"↓ " + formatRate(rate.rxBytesPerSec)])
        } else {
            rows.append(["id":"network", "title":t("网络","Network"), "systemImage":"network",
                         "status":t("采样中…","Sampling…")])
        }
        if let disk = s.disks.first(where: { $0.mountPath == "/" }) ?? s.disks.first(where: { !$0.isExternal }),
           disk.totalBytes > 0 {
            rows.append(["id":"disk", "title":t("磁盘可用","Free space"), "systemImage":"internaldrive",
                         "subtitle":t("共 ","Total ") + formatDiskBytes(disk.totalBytes),
                         "value":formatDiskBytes(disk.availableBytes)])
        }
        if s.power.hasBattery, let percent = s.power.batteryPercent {
            rows.append(["id":"power", "title":t("电池","Battery"),
                         "systemImage":batterySymbol(percent:percent, isCharging:s.power.isCharging),
                         "subtitle":localizedBatteryState(s.power,l), "value":"\(percent)%"])
        }
        return rows
    }

    private static func environmentMeters(_ s: MacSystemSnapshot, _ l: MonitorLocale) -> [Wire] {
        func meter(_ id: String, _ title: String, _ n: Double?, _ unit: String, _ detail: String) -> Wire {
            var item: Wire = ["id":id,"title":title,"subtitle":detail, "value":"—", "tone":id == "cpu" ? "accent" : "neutral"]
            if let n, n.isFinite {
                item["value"] = String(format:"%.0f",n)
                item["unit"] = unit
                item["progress"] = min(1,max(0,n/100))
            }
            return item
        }
        let temp = s.sensors.cpuTempCelsius ?? s.sensors.gpuTempCelsius
        return [
            meter("cpu","CPU",s.hasLiveDelta ? s.cpu.usagePercent : nil,"%",s.hasLiveDelta ? localizedTopology(s.cpu,l) : l.text("采样中…","Sampling…")),
            meter("gpu","GPU",s.gpu.deviceUtilization,"%",s.gpu.deviceUtilization == nil ? l.text("暂无读数","Unavailable") : l.text("图形处理器","Graphics")),
            meter("ram",l.text("内存","Memory"),s.memory.usedFraction*100,"%",formatBytes(s.memory.usedBytes)+" / "+formatBytes(s.memory.totalBytes)),
            meter("temperature",l.text("温度","Thermal"),temp,"°C",localizedThermal(s.cpu.thermalState,l))
        ]
    }

    private static func environmentRuntimes(_ s: MacSystemSnapshot, _ l: MonitorLocale, models: Bool) -> [Wire] {
        var items = [Wire]()
        for runtime in s.localAIRuntimes.prefix(64) {
            for model in runtime.loadedModels.prefix(models ? 32 : 1) where items.count < 126 {
                items.append(["id":"runtime-\(items.count)","title":models ? model.name : runtime.name+" · "+model.name,
                              "subtitle":(models ? runtime.name : l.text("本地模型","Local model"))+" · "+formatBytes(model.sizeBytes),
                              "status":l.text("运行中","Active"),"tone":"success"])
            }
            if runtime.loadedModels.isEmpty && !models && items.count < 126 {
                items.append(["id":"runtime-\(items.count)","title":runtime.name,"subtitle":formatBytes(runtime.rssBytes),
                              "status":l.text("运行中","Active"),"tone":"success"])
            }
        }
        return items
    }

    private static func progressBlocks(_ state: OptimizationUIState, _ plan: [OptimizationStepKind],
                                       locale: MonitorLocale, compact: Bool, now: Date) -> [Wire] {
        let t = locale.text
        let back: Wire = ["id":"environment-system","title":t("返回环境","Back to system"),"style":"secondary"]
        let done: Wire = ["id":"optimize-dismiss","title":t("完成","Done"),"style":"secondary"]
        func actions(_ list: [Wire]) -> Wire {
            ["type":"actions", "id":"cleanup-actions", "items":list]
        }
        func list(_ title: String, _ rows: [Wire]) -> Wire {
            ["type":"instrument", "id":"steps", "panel":["layout":"rows","title":title,"items":rows] as Wire]
        }
        func message(_ title: String, _ body: String, _ tone: String) -> Wire {
            ["type":"callout", "id":"cleanup-notice", "title":title, "message":body, "tone":tone]
        }
        switch state.phase {
        case let .running(index, count, current, progress, reclaimed, _, _):
            let item: Wire = ["id":"operation","title":current.localizedTitle(locale),
                "subtitle":"\(index) / \(count) · " + t("已释放 ","Reclaimed ") + formatBytes(reclaimed),
                "progress":min(1,max(0,progress)),"tone":"accent","selected":true]
            let hero: Wire = ["type":"instrument","id":"optimization","panel":["layout":"motion","items":[item]] as Wire]
            let rows: [Wire] = plan.enumerated().map { i, step in
                var row: Wire = ["id":step.rawValue,"title":step.localizedTitle(locale)]
                if current == step {
                    row["status"] = t("进行中","Running")
                    row["tone"] = "accent"
                } else {
                    row["status"] = i < index - 1 ? t("已处理","Processed") : t("等待执行","Pending")
                }
                return row
            }
            var result = [hero]
            if !rows.isEmpty { result.append(list(t("执行步骤","Steps"), rows)) }
            if compact { result.append(actions([back])) }
            return result
        case let .finished(result, false):
            let failed = result.totalSteps == 0 || result.succeededSteps < result.totalSteps
            let skipped = result.skippedRunningApps
            let unchanged = result.reclaimedBytes == 0 && result.removedItems == 0 && !result.didCompactLaunchServices
            let title: String
            if failed {
                title = result.succeededSteps == 0 ? t("清理未完成","Cleanup incomplete") : t("部分项目未完成","Partially complete")
            } else if skipped > 0 {
                title = t("已跳过运行中的应用","Running apps skipped")
            } else {
                title = unchanged ? t("未发现需要清理的文件","Nothing to clean") : t("清理完成","Cleanup complete")
            }
            var detail: String
            if result.reclaimedBytes > 0 {
                detail = t("已释放 ","Reclaimed ") + formatBytes(result.reclaimedBytes)
            } else if result.removedItems > 0 {
                let count = result.removedItems
                detail = t("已移除 \(count) 项",count == 1 ? "Removed 1 item" : "Removed \(count) items")
            } else {
                detail = result.didCompactLaunchServices ? t("已整理应用注册信息","App registrations compacted") : t("未删除文件","No files deleted")
            }
            if failed && result.totalSteps > 0 {
                let missed = result.totalSteps - result.succeededSteps
                detail += t(" · \(missed)/\(result.totalSteps) 项未完成"," · \(missed)/\(result.totalSteps) steps incomplete")
            }
            if skipped > 0 {
                let apps = skipped == 1 ? "1 running app" : "\(skipped) running apps"
                detail += t("。已跳过 \(skipped) 个运行中的应用，退出后可重新检查。",". Skipped \(apps). Quit and check again.")
            } else if failed { detail += t("。可稍后重试。",". Try again later.") }
            var blocks = [message(title, detail, failed ? "warning" : (unchanged || skipped > 0 ? "neutral" : "success"))]
            let rows: [Wire] = result.breakdowns.map { outcome in
                let empty = outcome.reclaimedBytes == 0 && outcome.removedItems == 0
                let symbol: String, status: String
                if !outcome.succeeded {
                    symbol = "exclamationmark.circle"
                    status = t("未完成","Incomplete")
                } else if outcome.kind == .launchServices {
                    symbol = "checkmark.circle"
                    status = t("已处理","Processed")
                } else if empty {
                    symbol = "minus.circle"
                    status = outcome.skippedRunningApps > 0 ? t("已跳过","Skipped") : t("无需清理","Nothing to clean")
                } else {
                    symbol = "checkmark.circle"
                    status = outcome.reclaimedBytes > 0 ? formatBytes(outcome.reclaimedBytes)
                        : t("已移除 \(outcome.removedItems) 项","\(outcome.removedItems) removed")
                }
                var row: Wire = ["id":outcome.kind.rawValue,"title":outcome.kind.localizedShortCategory(locale),
                                 "systemImage":symbol,"status":status,"tone":outcome.succeeded ? "neutral" : "warning"]
                if outcome.skippedRunningApps > 0 && !empty {
                    row["subtitle"] = t("另有运行中的应用已跳过","Skipped running apps")
                } else if !outcome.succeeded && outcome.reclaimedBytes > 0 {
                    row["subtitle"] = t("已释放 ","Reclaimed ") + formatBytes(outcome.reclaimedBytes)
                }
                return row
            }
            if !rows.isEmpty { blocks.append(list(t("清理明细","Cleanup details"), rows)) }
            return blocks + [actions([done])]
        default: break
        }
        if let cooldown = state.activeCooldownNotice(now: now) {
            return [message(t("刚刚清理过","Recently cleaned"),
                            t("请在 \(cooldown.remainingSeconds) 秒后重试","Retry in \(cooldown.remainingSeconds)s"),"neutral"),actions([done])]
        }
        guard !plan.isEmpty else {
            return [message(t("暂无清理项目","Nothing to clean"), t("稍后再试。","Try again later."),"neutral"), actions([back])]
        }
        let steps: [Wire] = plan.map { ["id":$0.rawValue,"title":$0.localizedTitle(locale)] }
        let review = list(t("清理范围","Cleanup scope"), steps)
        let warning = message(t("确认删除","Confirm removal"),
            t("将直接删除以上范围内的文件，跳过运行中的应用。此操作无法撤销。",
              "Files in these categories will be permanently deleted. Running apps are skipped. This cannot be undone."),"warning")
        let start: Wire = ["id":"optimize-now","title":t("开始清理","Start cleanup"),"style":"primary","systemImage":"play"]
        return [review, warning, actions(compact ? [back,start] : [start])]
    }
}
