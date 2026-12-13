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
        let locations: [(EnvironmentPage,String)] = [(.system,t("本机状态","System")), (.tools,t("工具与模型","Tools & models")),
                                                     (.storage,t("空间","Storage"))]
        let tabs: [Wire] = locations.map { ["id": "environment-"+$0.0.rawValue, "title": $0.1, "style": $0.0 == page ? "primary" : "quiet"] }
        let link: Wire = ["id": "environment-progress",
                          "title": optimization.isRunning ? t("查看进度","Progress") : t("一键优化","Optimize"),
                          "systemImage": "rocket", "style": compact ? "secondary" : "primary"]
        let more: Wire = ["id":"environment-advanced","title":t("详细监控与管理","Detailed monitoring"),"systemImage":"ellipsis.circle","style":"quiet"]
        let disk: Wire = ["id":"environment-storage","title":t("查看空间","Inspect storage")]
        let available = storage.lastScannedAt != nil || !storage.items.isEmpty ? formatBytes(storage.cleanableBytes)
            : (storage.isScanning ? t("扫描中…","Scanning…") : "—")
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
            if !compact { blocks += notices.filter { ($0["type"] as? String) == "callout" } }
        } else if compact || page == .system {
            add("meters", "system-readings", environmentMeters(snapshot, locale))
            if compact {
                add("note", "quick-optimize", [], title: t("可释放 ","Available ")+available, actions: [link])
            } else {
                blocks += notices
                // Mach reports per-core loads by logical index. perflevel counts alone
                // don't establish which logical ID belongs to a given performance cluster.
                let cores = snapshot.cpu.perCoreUsage.prefix(128).enumerated().map { i, percent -> Wire in
                    ["id":"core-\(i)", "title":"C\(i+1)", "value":"\(Int(percent.rounded()))%",
                     "progress":min(1,max(0,percent/100))]
                }
                if !cores.isEmpty {
                    let pressure = snapshot.memory.pressureLevel
                    add("segments", "cpu-cores", cores, title:t("核心负载","Core load"),
                        subtitle:t("压力","Pressure · ")+localizedPressure(pressure, locale),
                        tone:pressure == 4 ? "critical" : pressure == 2 ? "warning" : "success")
                }
                var runtimes = environmentRuntimes(snapshot, locale, models: false)
                runtimes.append(["id":"space", "title":t("可释放空间","Reclaimable"),
                                 "subtitle":t("可清理缓存与文件","Caches and removable files"),"value":available,"action":disk])
                add("rows", "local-runtimes", runtimes, title:t("本地运行时","Local runtimes"), actions:[more])
            }
        } else if page == .tools {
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
                    row["action"] = more
                    if let v = item.latestVersion { row["subtitle"] = item.installedVersion + " → " + v }
                }
                return row
            }
            if tools.isEmpty {
                add("note","check-tools",[],title:updates.isBusy ? t("正在检查…","Checking…") : t("暂无工具清单","No tools listed"),actions:[check])
            } else {
                add("rows","tools",tools,title:t("开发工具","Developer tools"), actions:updates.isBusy ? [] : [check])
            }
            let models = environmentRuntimes(snapshot, locale, models: true)
            if models.isEmpty {
                add("note","empty-models",[],title:t("暂无正在运行的本地模型","No local models running"),actions:[more])
            } else {
                add("rows","models",models,title:t("本地模型","Local models"),actions:[more])
            }
            blocks += notices
        } else {
            let volumes = snapshot.disks.prefix(32).enumerated().map { i, volume -> Wire in
                ["id":"volume-\(i)","title":volume.name,
                 "value":formatBytes(volume.usedBytes)+" / "+formatBytes(volume.totalBytes),
                 "progress":volume.usedFraction,"tone":volume.isCriticalLowSpace ? "critical" : "accent"]
            }
            if !volumes.isEmpty { add("storage","volumes",volumes,title:t("储存空间","Storage")) }
            let rescan: Wire = ["id":"rescan-ai-storage","title":t("重新扫描","Rescan"),"style":"quiet"]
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
                add("note","empty-candidates",[],title:busy ? t("扫描中…","Scanning…") : t("暂无可清理项目","No cleanup candidates"),actions:busy ? [] : [rescan])
            }
            if let note = storage.activeNotice(now:now) {
                add("note","storage-notice",[],title:t(note.messageZh,note.messageEn),tone:note.tone)
            }
            add("note","storage-detail",[],title:t("选择项目后可查看范围和保留天数。","Review the target and retention before cleaning."),actions:[more])
            blocks += notices
        }
        doc["blocks"] = blocks
        return doc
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
            meter("cpu","CPU",s.hasLiveDelta ? s.cpu.usagePercent : nil,"%",localizedTopology(s.cpu,l)),
            meter("gpu","GPU",s.gpu.deviceUtilization,"%",l.text("图形处理器","Graphics")),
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
        var steps = plan
        var fraction = 0.0
        var title = t("准备优化","Ready to optimize")
        var detail = t("将实际清理本机缓存、构建产物和过期日志","Removes local caches, build artifacts and stale logs")
        var tone = "neutral"
        var current: OptimizationStepKind?
        var breakdown = [OptimizationCategoryBreakdown]()
        var action: Wire? = ["id":"optimize-now","title":t("开始优化","Start optimization"),"style":"primary","systemImage":"play"]
        let done: Wire = ["id":"optimize-dismiss","title":t("完成","Done"),"style":"secondary"]
        switch state.phase {
        case .idle: break
        case let .running(index, count, step, progress, reclaimed, _, _):
            fraction = min(1,max(0,progress))
            title = step.localizedTitle(locale)
            detail = "\(index) / \(count) · " + t("已释放 ","Reclaimed ") + formatBytes(reclaimed)
            tone = "accent"
            current = step
            action = nil
        case let .finished(summary, dismissed) where !dismissed:
            fraction = 1
            let ok = summary.succeededSteps == summary.totalSteps && summary.totalSteps > 0
            title = ok ? t("优化完成","All done") : t("部分项目未完成","Partially complete")
            detail = "\(summary.succeededSteps) / \(summary.totalSteps) · " + t("已释放 ","Reclaimed ") + formatBytes(summary.reclaimedBytes)
            tone = ok ? "success" : "warning"
            breakdown = summary.breakdowns
            steps = breakdown.map(\.kind)
            action = done
        case .finished: break
        }
        if let cooldown = state.activeCooldownNotice(now: now), current == nil {
            detail = t("请在 \(cooldown.remainingSeconds) 秒后重试","Retry in \(cooldown.remainingSeconds)s")
            action = done
        }
        let item: Wire = ["id":"operation","title":title,"subtitle":detail,"progress":fraction,"tone":tone,"selected":state.isRunning]
        var hero: Wire = ["layout":"motion","items":[item]]
        if let action { hero["actions"] = [action] }
        var blocks: [Wire] = [["type":"instrument","id":"optimization","panel":hero]]
        if compact {
            if state.isRunning || fraction != 1 {
                blocks.append(["type":"instrument","id":"back","panel":["layout":"note","title":"",
                    "actions":[["id":"environment-system","title":t("返回环境","Back to system"),"style":"quiet"]]] as Wire])
            }
            return blocks
        }
        let rows: [Wire] = steps.enumerated().map { i, step in
            var row: Wire = ["id":step.rawValue,"title":step.localizedShortCategory(locale),
                             "subtitle":step.localizedTitle(locale), "systemImage":"circle",
                             "status":t("等待执行","Pending")]
            if let result = breakdown.first(where: { $0.kind == step }) {
                row["systemImage"] = result.succeeded ? "checkmark.circle" : "exclamationmark.circle"
                row["status"] = result.succeeded ? formatBytes(result.reclaimedBytes) : t("未完成","Incomplete")
                row["tone"] = result.succeeded ? "success" : "warning"
                if result.skippedRunningApps > 0 {
                    row["subtitle"] = t("跳过 \(result.skippedRunningApps) 个运行中的应用","Skipped \(result.skippedRunningApps) running apps")
                }
            } else if step == current {
                row["systemImage"] = "waveform.path"
                row["status"] = t("进行中","Running")
                row["tone"] = "accent"
            } else if let current, let k = steps.firstIndex(of: current), i < k {
                row["systemImage"] = "circle.dotted"
                row["status"] = t("已处理","Processed")
            }
            return row
        }
        if !rows.isEmpty {
            blocks.append(["type":"instrument","id":"steps","panel":["layout":"rows","title":t("执行步骤","Steps"),"items":rows] as Wire])
        }
        blocks.append(["type":"instrument","id":"scope","panel":["layout":"note","systemImage":"shield",
            "title":t("开始后将实际清理这台 Mac 上的文件，运行中的应用会跳过。","Starting removes files on this Mac. Running apps are skipped.")]])
        return blocks
    }
}
