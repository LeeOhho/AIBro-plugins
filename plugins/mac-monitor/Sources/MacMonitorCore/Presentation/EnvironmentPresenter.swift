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
    let failedModelUnload: String?
    let isReclaimingOrphanMCPs: Bool
    let page: EnvironmentPage
    let plan: [OptimizationStepKind]
    let compact: Bool
    let now: Date
}

extension MacMonitorPresenter {
    private typealias Wire = [String: Any]

    /// A single navigation level in both surfaces. The host places the period control in the title bar.
    static func environmentDocument(_ ctx: EnvironmentRenderContext) -> [String:Any] {
        let t = ctx.locale.text
        let modern = ctx.capabilities.supportsSortableColumns
        let active: EnvironmentPage = modern
            ? (ctx.page == .tools && !ctx.compact ? .tools : .system)
            : ([.system, .tools, .storage].contains(ctx.page) ? ctx.page : .system)
        let prefix = ctx.compact ? "pop-env-" : "environment-"
        let count = ctx.updates.items.filter(\.canOneClickUpdate).count
        let tools = t("工具", "Tools") + (count > 0 ? " · \(count)" : "")
        var pages: [(EnvironmentPage, String)] = [(.system,t("本机状态","System")), (.tools,tools)]
        if !modern { pages.append((.storage,t("空间","Storage"))) }
        let tabs: [Wire] = pages.map { page, title in
            ["id":prefix + page.rawValue, "title":title, "style":active == page ? "primary" : "quiet"]
        }
        var blocks: [Wire] = modern && ctx.compact ? [] : [["type":"actions", "id":ctx.compact ? "env-pop-tabs" : "env-tabs", "items":tabs]]
        switch active {
        case .tools: blocks += toolBlocks(ctx)
        case .storage: blocks += storageBlocks(ctx)
        default:
            blocks += systemBlocks(ctx)
            if modern && !ctx.compact {
                blocks += storageBlocks(ctx, includeVolumes: false)
            } else if modern && count > 0 {
                let title = t("\(count) 项工具更新", "\(count) tool update" + (count == 1 ? "" : "s"))
                let open: Wire = ["id":"environment-tools","title":title,"openInWindow":true,"style":"quiet"]
                blocks.append(panel("updates","rows","",[["id":"update-summary","title":title,
                    "subtitle":ctx.updates.items.filter(\.canOneClickUpdate).prefix(3).map(\.name).joined(separator:", "),
                    "systemImage":"arrow.down.circle","action":open]]))
            }
        }
        var doc: Wire = ["title":localizedPluginName(ctx.locale), "refreshedAt":formatISO8601(ctx.snapshot.timestamp), "blocks":blocks]
        if modern && ctx.compact { doc["alignPageOnOpen"] = true }
        return doc
    }

    private static func panel(_ id: String, _ layout: String, _ title: String, _ items: [Wire]) -> Wire {
        var body: Wire = ["layout":layout, "items":items]
        if !title.isEmpty { body["title"] = title }
        return ["type":"instrument", "id":id, "panel":body]
    }

    private static func note(_ id: String, _ title: String, tone: String = "neutral") -> Wire {
        ["type":"instrument", "id":id, "panel":["layout":"note","title":title,"tone":tone]]
    }

    private static func systemBlocks(_ ctx: EnvironmentRenderContext) -> [Wire] {
        let t = ctx.locale.text, snap = ctx.snapshot
        let facts = [snap.hardware.chipName,
                       snap.memory.totalBytes > 0 ? formatBytes(snap.memory.totalBytes) : "",
                       snap.hardware.osVersion,
                       snap.hardware.uptimeSeconds > 0
                           ? t("已运行 ", "Up ") + localizedUptime(snap.hardware.uptimeSeconds, ctx.locale) : ""]
            .filter { !$0.isEmpty }
        var composition = ctx.capabilities.supportsComposition && !ctx.compact
            ? memoryCompositionBlock(snapshot:snap, locale:ctx.locale) : nil
        if composition != nil {
            composition?["totalText"] = formatBytes(snap.memory.totalBytes)
            composition?["title"] = t("统一内存构成", "Memory")
        }
        let cards = buildPrimaryTelemetryCards(snapshot:snap, caps:ctx.capabilities, locale:ctx.locale,
                                               hasMemoryComposition:composition != nil)
        var meters: [String:Wire] = [:]
        for card in cards {
            if let key = card["id"] as? String { meters[key] = card }
        }
        // Local IPs and proxy topology do not belong in a network speed reading.
        meters["m-net"]?["detail"] = snap.hasLiveDelta ? "↑ " + formatRate(snap.network.txBytesPerSec) : "↑ —"
        let modern = ctx.capabilities.supportsSortableColumns
        let cores = snap.cpu.logicalCores
        meters["m-cpu"]?["detail"] = t("\(cores) 核 · 负载 ", "\(cores) cores · Load ") + String(format:"%.2f",snap.cpu.load1)
        meters["m-mem"]?["detail"] = "\(formatBytes(snap.memory.usedBytes)) / \(formatBytes(snap.memory.totalBytes))"
        if snap.memory.totalBytes > 0 {
            let pressure = localizedPressure(snap.memory.pressureLevel, ctx.locale)
            meters["m-mem"]?["badge"] = t("压力\(pressure)", pressure)
        } else {
            meters["m-mem"]?["value"] = "—"
            meters["m-mem"]?["progress"] = nil
            meters["m-mem"]?["detail"] = nil
        }
        if let disk = snap.disks.first {
            meters["m-disk"]?["detail"] = t("共 ", "Total ") + formatDiskBytes(disk.totalBytes)
        }
        if modern {
            let hist = snap.history
            let now = snap.timestamp.timeIntervalSince1970
            let count = hist.sampledAt.reversed().prefix { $0 <= now && $0 > now - 30 }.count
            func series(_ key: String, _ raw: [Double], fallback: String) {
                let values = Array(raw.suffix(count))
                meters[key]?["progress"] = nil
                meters[key]?["miniBars"] = nil
                meters[key]?["sparkline"] = values.count >= 2
                    ? TelemetryAlgorithms.quantizeSeriesForJSON(values,decimals:1,maxPoints:60) : nil
                meters[key]?["detail"] = values.max().map {
                    t("近 30 秒峰值 ", "30s peak ") + "\(Int($0.rounded()))%"
                } ?? fallback
            }
            series("m-cpu",hist.rawCPUPercent,fallback:t("\(cores) 核","\(cores) cores"))
            if snap.gpu.deviceUtilization != nil { series("m-gpu",hist.rawGPUPercent,fallback:snap.gpu.modelName) }
            else { meters["m-gpu"] = nil }
            if let disk = snap.disks.first, disk.totalBytes > 0, disk.availableBytes <= disk.totalBytes {
                let free = Double(disk.availableBytes) / Double(disk.totalBytes)
                meters["m-disk"]?["progress"] = TelemetryAlgorithms.quantizeNumberForJSON(free,decimals:3)
                meters["m-disk"]?["badge"] = ctx.compact ? nil : disk.name
                let used = formatDiskBytes(disk.totalBytes - disk.availableBytes)
                let total = formatDiskBytes(disk.totalBytes)
                meters["m-disk"]?["detail"] = (ctx.compact ? "" : t("其他占用 \(used) · ","\(used) used · ")) + t("共 ","Total ") + total
            } else { meters["m-disk"] = nil }
            meters["m-net"]?["badge"] = t("近 30 秒","Last 30s")
            meters["m-net"]?["badgeTone"] = nil
            meters["m-net"]?["tone"] = "neutral"
            let rates = TelemetryAlgorithms.normalizeRatePair(
                primary: Array(hist.rawNetRxBytesPerSec.suffix(count)),
                secondary: Array(hist.rawNetTxBytesPerSec.suffix(count)), floor: 1)
            meters["m-net"]?["sparkline"] = snap.hasLiveDelta && rates.primary.count >= 2 ? rates.primary : nil
            meters["m-net"]?["sparklineSecondary"] = snap.hasLiveDelta && rates.secondary.count >= 2 ? rates.secondary : nil
        }
        var power: Wire = ["id":"m-power","label":t("整机功耗", ctx.compact ? "Power" : "System Power"), "symbol":"bolt", "value":"—"]
        if let watts = snap.power.systemPowerWatts {
            let reading = formatWattsWithUnit(watts)
            power["value"] = reading.value
            power["unit"] = reading.unit
        }
        let thermal = localizedThermal(snap.cpu.thermalState, ctx.locale)
        var thermalDetails = [t("温控", "Thermal ") + thermal]
        if let reading = snap.sensors.fans.first {
            power["badge"] = formatRPM(reading.actualRPM) + " RPM"
            let percent = reading.maxRPM > 0 ? " \(reading.speedPercent)%" : ""
            thermalDetails.insert(t("风扇", "Fan") + percent, at: 0)
        }
        power["detail"] = thermalDetails.joined(separator: "\n")
        power["tone"] = snap.cpu.thermalState == .nominal ? "neutral" : snap.cpu.thermalState.tone
        if !modern || snap.power.systemPowerWatts != nil || !snap.sensors.fans.isEmpty {
            meters["m-power"] = power
        } else { meters["m-power"] = nil }
        let sensors = [("cpu", "series1"), ("gpu", "series5"), ("mem", "series5"),
                       ("disk", "series3"), ("net", "series2"), ("power", "series4")]
        let items = sensors.compactMap { key, series -> Wire? in
            guard var card = meters["m-" + key] else { return nil }
            var visual: Wire = ["series": series]
            if key == "mem" || key == "disk" {
                visual["form"] = card["progress"] == nil ? "readout" : "ring"
                visual["dialStyle"] = "ring360"
                visual["showTicks"] = false
            } else if key == "power" {
                visual["form"] = "readout"
            } else {
                visual["showGrid"] = false
                if modern && key != "net" { visual["scale"] = ["mode":"raw","min":0,"max":100,"unit":"%"] as Wire }
                if modern && card["sparkline"] == nil { visual["form"] = "readout" }
                if key == "net" { visual["secondarySeries"] = "series1" }
            }
            card["visual"] = visual
            if ctx.compact {
                card["id"] = "pm-" + key
            }
            return card
        }
        var blocks: [Wire] = []
        if let first = facts.first {
            if ctx.capabilities.supportsThreeColumns {
                var body: Wire = ["layout":"note", "title":first]
                if !ctx.compact { body["systemImage"] = "laptopcomputer" }
                if facts.count > 1 { body["subtitle"] = "·  " + facts.dropFirst().joined(separator: "  ·  ") }
                blocks.append(["type":"instrument","id":"machine","panel":body])
            } else {
                blocks.append(note("machine", facts.joined(separator: " · ")))
            }
        }
        blocks.append(["type":"metrics","id":ctx.compact ? "pop-metrics" : "page-metrics", "style":"bento","items":items])
        if let composition { blocks.append(composition) }
        let processes = snap.topProcesses.filter {
            !modern || (ctx.options.processSort == "memory" ? $0.rssBytes > 0 : $0.cpuPercent.isFinite && $0.cpuPercent >= 0)
        }.prefix(5)
        if !processes.isEmpty {
            let id = ctx.compact ? "pop-processes" : "page-processes"
            let title = t("高占用应用", "Top Apps")
            let columns = ctx.capabilities.supportsThreeColumns
            let rows: [Wire] = processes.map { proc in
                let cpu = proc.cpuPercent.isFinite && proc.cpuPercent >= 0 ? String(format:"%.1f%%", proc.cpuPercent) : "—"
                let memory = formatBytes(proc.rssBytes)
                var item: Wire = ["id":stableProcessRowID(prefix:"proc",proc:proc), "title":proc.name]
                item[columns ? "systemImage" : "symbol"] = processSymbol(for:proc.name)
                item["value"] = columns ? cpu : memory
                item[columns ? "status" : "secondaryValue"] = columns ? memory : "CPU  " + cpu
                return item
            }
            if columns {
                var body: Wire = ["layout":"rows", "columnTitles":[title, t("内存","Memory"), "CPU"], "items":rows]
                if modern {
                    body["columnActions"] = ["memory","cpu"].map { column in
                        ["id":"rank-"+column,"title":column == "cpu" ? "CPU" : t("内存","Memory"),
                         "style":ctx.options.processSort == column ? "primary" : "quiet"]
                    }
                }
                blocks.append(["type":"instrument", "id":id, "panel":body])
            } else {
                blocks.append(["type":"list","layout":"compact","id":id,"title":title,"rows":rows])
            }
        }
        return blocks
    }

    private static func toolBlocks(_ ctx: EnvironmentRenderContext) -> [Wire] {
        let t = ctx.locale.text
        let entries = ctx.updates.items.sorted {
            if $0.status.sortRank != $1.status.sortRank { return $0.status.sortRank < $1.status.sortRank }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
        var blocks = [Wire]()
        let tools: [Wire] = entries.prefix(128).map { item in
            var version = item.installedVersion
            if let latest = item.latestVersion, !latest.isEmpty, latest != version,
               item.status.isPendingUpdate || item.canRetryOrUpdate || item.status == .updating {
                version += " → " + latest
            }
            let icon = switch item.name.lowercased() {
            case "claude", "claude code": "sun.max.fill"
            case "homebrew": "cube"
            case "node", "node.js": "curlybraces"
            case "python", "python3": "chevron.left.forwardslash.chevron.right"
            default: item.kind == .cli ? "terminal" : "app"
            }
            let isDuplicate = item.kind == .cli && entries.contains {
                $0.kind != item.kind && $0.name.caseInsensitiveCompare(item.name) == .orderedSame
            }
            let name = isDuplicate && !item.name.uppercased().hasSuffix(" CLI") ? item.name + " CLI" : item.name
            var row: Wire = ["id":"tool-" + item.id, "title":name, "subtitle":version, "systemImage":icon]
            switch item.status {
            case .updating: row["status"] = t("更新中…","Updating…")
            case .deferredRunning: row["status"] = t("请先退出","Quit first")
            case .failed: row["status"] = t("更新失败","Update failed"); row["tone"] = "warning"
            case .updated: row["status"] = t("已更新","Updated")
            default: break
            }
            if item.canRetryOrUpdate && !ctx.updates.isBusy {
                row["actions"] = [["id":"update-item","payload":item.id,"title":t("更新","Update"),"style":"primary"]]
            }
            return row
        }
        if tools.isEmpty {
            let title = ctx.updates.isBusy || ctx.updates.lastCheckedAt == nil
                ? t("正在检查工具…","Checking tools…") : t("未发现工具","No tools found")
            blocks.append(note("tools",title))
        } else { blocks.append(panel("tools","commands",t("AI 工具与 CLI", "AI tools and CLI"),tools)) }
        if let runtime = ctx.snapshot.localAIRuntimes.first(where: { $0.id == "ollama" && $0.supportsModelUnload }) {
            let models: [Wire] = runtime.loadedModels.prefix(128).enumerated().map { index, model in
                let amount = model.vramBytes > 0 ? formatBytes(model.vramBytes) : ""
                let title = t("释放显存","Free VRAM")
                let question = amount.isEmpty ? t("释放显存？","Free VRAM?") : t("释放 \(amount) 显存？","Free \(amount) of VRAM?")
                let message = t("\(model.name) 将停止运行，下次使用时重新加载。","\(model.name) will stop and reload on next use.")
                let form: Wire = ["title":question, "subtitle":message, "submitTitle":t("释放","Free"), "fields":[]]
                let action: Wire = ["id":"unload-model", "title":title, "payload":["model":model.name], "form":form]
                var row: Wire = ["id":"loaded-\(index)", "title":model.name, "systemImage":"cube",
                                 "subtitle":runtime.name + t(" · 已加载"," · Loaded") + (amount.isEmpty ? "" : " " + amount)]
                if ctx.isUnloadingOllamaModels { row["status"] = t("释放中…","Releasing…") }
                else {
                    if ctx.failedModelUnload == model.name {
                        row["status"] = t("释放失败","Release failed")
                        row["tone"] = "warning"
                    }
                    row["actions"] = [action]
                }
                return row
            }
            if !models.isEmpty { blocks.append(panel("models","commands",t("本地模型与运行时","Local models and runtimes"),models)) }
        }
        return blocks
    }

    private static func storageBlocks(_ ctx: EnvironmentRenderContext, includeVolumes: Bool = true) -> [Wire] {
        let t = ctx.locale.text
        var blocks = [Wire]()
        let volumes: [Wire] = ctx.snapshot.disks.prefix(includeVolumes ? 32 : 0).map { vol in
            let free = formatDiskBytesWithUnit(vol.availableBytes)
            let used = formatDiskBytes(vol.usedBytes)
            let total = formatDiskBytes(vol.totalBytes)
            return ["id":"volume-\(vol.mountPath)", "title":vol.name, "systemImage":"internaldrive",
                    "value":t("\(free.value) 可用", "\(free.value) free"),
                    "unit":t("\(free.unit) 可用", "\(free.unit) free"),
                    "subtitle":t("\(used) 已用", "\(used) used"), "badge": t("共 \(total)", "Total \(total)"),
                    "progress":TelemetryAlgorithms.quantizeNumberForJSON(vol.usedFraction, decimals:3),
                    "tone":vol.isCriticalLowSpace ? "critical" : (vol.isWarningLowSpace ? "warning":"neutral")]
        }
        if !volumes.isEmpty { blocks.append(panel("volumes","storage","",volumes)) }
        if let feedback = ctx.storage.activeNotice(now:ctx.now) {
            blocks.append(note("storage-result", t(feedback.titleZh,feedback.titleEn),tone:feedback.tone))
        }
        let caches: [Wire] = ctx.storage.items.filter { BuildCacheCatalog.accepts($0) }.map { item in
            let name = item.localizedTitle(ctx.locale)
            let amount = formatDiskBytes(item.bytes)
            let title = t("清理","Clean")
            let form: Wire = [
                "title":t("清理 \(name) 的构建缓存？","Clean \(name) build cache?"),
                "subtitle":t("将删除 \(amount) 缓存。下次构建可能会慢一些。","Removes \(amount) of cache. The next build may take longer."),
                "submitTitle":title, "fields":[], "destructiveSubmit":true
            ]
            let action: Wire = ["id":"clean-build-cache","title":title, "form":form,
                                "payload":["cache":item.id, "bytes":String(item.bytes), "count":item.itemCount,
                                           "confirmation":item.cacheConfirmationID ?? ""]]
            var row: Wire = ["id":item.id,"title":name,"systemImage":"folder","detail":amount]
            if ctx.storage.isCleaningItemID == item.id { row["status"] = t("正在清理…","Cleaning…") }
            else if ctx.storage.isCleaningItemID == nil && !ctx.storage.isScanning { row["actions"] = [action] }
            return row
        }
        if !caches.isEmpty { blocks.append(panel("build-caches","commands",t("构建缓存","Build caches"),caches)) }
        else if includeVolumes && ctx.storage.isScanning { blocks.append(note("scanning",t("正在读取缓存…","Reading caches…"))) }
        else if includeVolumes && volumes.isEmpty { blocks.append(note("empty-storage",t("暂无空间数据","No storage data yet"))) }
        return blocks
    }
}
