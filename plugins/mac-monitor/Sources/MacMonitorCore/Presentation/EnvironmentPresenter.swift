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
        let active: EnvironmentPage = [.system, .tools, .storage].contains(ctx.page) ? ctx.page : .system
        let prefix = ctx.compact ? "pop-env-" : "environment-"
        let count = ctx.updates.items.filter(\.canOneClickUpdate).count
        let tools = t("工具", "Tools") + (count > 0 ? " · \(count)" : "")
        let pages: [(EnvironmentPage, String)] = [(.system,t("本机状态","System")), (.tools,tools), (.storage,t("空间","Storage"))]
        let tabs: [Wire] = pages.map { page, title in
            ["id":prefix + page.rawValue, "title":title, "style":active == page ? "primary" : "quiet"]
        }
        var blocks: [Wire] = [["type":"actions", "id":ctx.compact ? "env-pop-tabs" : "env-tabs", "items":tabs]]
        switch active {
        case .tools: blocks += toolBlocks(ctx)
        case .storage: blocks += storageBlocks(ctx)
        default: blocks += systemBlocks(ctx)
        }
        return ["title":localizedPluginName(ctx.locale), "refreshedAt":formatISO8601(ctx.snapshot.timestamp), "blocks":blocks]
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
        let summary = [snap.hardware.chipName,
                       snap.memory.totalBytes > 0 ? formatBytes(snap.memory.totalBytes) : "",
                       snap.hardware.osVersion,
                       snap.hardware.uptimeSeconds > 0
                           ? t("已运行 ", "Up ") + localizedUptime(snap.hardware.uptimeSeconds, ctx.locale) : ""]
            .filter { !$0.isEmpty }.joined(separator: " · ")
        let composition = ctx.capabilities.supportsComposition && !ctx.compact
            ? memoryCompositionBlock(snapshot:snap, locale:ctx.locale) : nil
        let cards = buildPrimaryTelemetryCards(snapshot:snap, caps:ctx.capabilities, locale:ctx.locale,
                                               hasMemoryComposition:composition != nil)
        var meters: [String:Wire] = [:]
        for card in cards {
            if let key = card["id"] as? String { meters[key] = card }
        }
        // Local IPs and proxy topology do not belong in a network speed reading.
        meters["m-net"]?["detail"] = snap.hasLiveDelta ? "↑ " + formatRate(snap.network.txBytesPerSec) : "↑ —"
        let cores = snap.cpu.logicalCores
        meters["m-cpu"]?["detail"] = t("\(cores) 核 · 负载 ", "\(cores) cores · Load ") + String(format:"%.2f",snap.cpu.load1)
        meters["m-mem"]?["detail"] = "\(formatBytes(snap.memory.usedBytes)) / \(formatBytes(snap.memory.totalBytes))"
        if let disk = snap.disks.first {
            meters["m-disk"]?["detail"] = t("共 ", "Total ") + formatDiskBytes(disk.totalBytes)
        }
        var power: Wire = ["id":"m-power","label":t("整机功耗", ctx.compact ? "Power" : "System Power"), "symbol":"bolt", "value":"—"]
        if let watts = snap.power.systemPowerWatts {
            let reading = formatWattsWithUnit(watts)
            power["value"] = reading.value
            power["unit"] = reading.unit
        }
        let thermal = localizedThermal(snap.cpu.thermalState, ctx.locale)
        let fan = snap.sensors.fans.first.map { t("风扇 ","Fan ") + "\($0.speedPercent)% · " } ?? ""
        if let reading = snap.sensors.fans.first {
            power["badge"] = formatRPM(reading.actualRPM) + " RPM"
            if reading.maxRPM > 0 {
                power["progress"] = reading.speedFraction
                power["visual"] = ["form":"segments", "segments":30] as Wire
            }
        }
        power["detail"] = fan + t("温控", "Thermal ") + thermal
        power["tone"] = snap.cpu.thermalState == .nominal ? "neutral" : snap.cpu.thermalState.tone
        meters["m-power"] = power
        let keys = ctx.compact ? ["cpu","gpu","mem","disk","net","power"] : ["net","cpu","gpu","mem","disk","power"]
        let items = keys.compactMap { key -> Wire? in
            guard var card = meters["m-" + key] else { return nil }
            if ctx.compact {
                card["id"] = "pm-" + key
            }
            return card
        }
        var blocks: [Wire] = summary.isEmpty ? [] : [note("machine",summary)]
        blocks.append(["type":"metrics","id":ctx.compact ? "pop-metrics" : "page-metrics", "style":"bento","items":items])
        if let composition { blocks.append(composition) }
        let rows: [Wire] = snap.topProcesses.prefix(5).map { proc in
            ["id":stableProcessRowID(prefix:"proc",proc:proc), "title":proc.name, "symbol":processSymbol(for:proc.name),
             "secondaryValue":"CPU  " + String(format:"%.1f%%", proc.cpuPercent), "value":formatBytes(proc.rssBytes)]
        }
        if !rows.isEmpty {
            blocks.append(["type":"list","layout":"compact","id":ctx.compact ? "pop-processes" : "page-processes","title":t("高占用应用","Top Apps"),"rows":rows])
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
            let icon = item.kind == .cli ? "terminal" : "app"
            var row: Wire = ["id":"tool-" + item.id, "title":item.name, "subtitle":version, "systemImage":icon]
            switch item.status {
            case .updating: row["status"] = t("更新中…","Updating…")
            case .deferredRunning: row["status"] = t("请先退出","Quit first")
            case .failed: row["status"] = t("更新失败","Update failed"); row["tone"] = "warning"
            case .updated: row["status"] = t("已更新","Updated")
            default: break
            }
            if item.canRetryOrUpdate && !ctx.updates.isBusy {
                row["actions"] = [["id":"update-item","payload":item.id,"title":t("更新","Update")]]
            }
            return row
        }
        if tools.isEmpty {
            let title = ctx.updates.isBusy || ctx.updates.lastCheckedAt == nil
                ? t("正在检查工具…","Checking tools…") : t("未发现工具","No tools found")
            blocks.append(note("tools",title))
        } else { blocks.append(panel("tools","commands","",tools)) }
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
            if !models.isEmpty { blocks.append(panel("models","commands",t("本地模型","Local models"),models)) }
        }
        return blocks
    }

    private static func storageBlocks(_ ctx: EnvironmentRenderContext) -> [Wire] {
        let t = ctx.locale.text
        var blocks = [Wire]()
        let volumes: [Wire] = ctx.snapshot.disks.prefix(32).map { vol in
            ["id":"volume-\(vol.mountPath)","title":vol.name,
             "subtitle":t("可用 \(formatDiskBytes(vol.availableBytes))","\(formatDiskBytes(vol.availableBytes)) free"),
             "value":"\(formatDiskBytes(vol.usedBytes)) / \(formatDiskBytes(vol.totalBytes))",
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
                "submitTitle":title, "fields":[]
            ]
            let action: Wire = ["id":"clean-build-cache","title":title, "form":form,
                                "payload":["cache":item.id, "bytes":String(item.bytes), "count":item.itemCount,
                                           "confirmation":item.cacheConfirmationID ?? ""]]
            var row: Wire = ["id":item.id,"title":name,"systemImage":"folder","subtitle":amount]
            if ctx.storage.isCleaningItemID == item.id { row["status"] = t("正在清理…","Cleaning…") }
            else if ctx.storage.isCleaningItemID == nil && !ctx.storage.isScanning { row["actions"] = [action] }
            return row
        }
        if !caches.isEmpty { blocks.append(panel("build-caches","commands",t("构建缓存","Build caches"),caches)) }
        else if ctx.storage.isScanning { blocks.append(note("scanning",t("正在读取缓存…","Reading caches…"))) }
        else if volumes.isEmpty { blocks.append(note("empty-storage",t("暂无空间数据","No storage data yet"))) }
        return blocks
    }
}
