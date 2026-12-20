import Foundation
import Testing
@testable import MacMonitorCore

private typealias Wire = [String: Any]

@Test("AI 环境只显示读数、单项更新、选中模型和受限构建缓存")
func usesMeasuredValuesAndSeparatesReviewFromCleanup() throws {
    let runtime = LocalAIRuntimeSnapshot(
        id: "ollama",
        name: "Ollama",
        symbol: "cpu",
        rssBytes: 5_000_000_000,
        loadedModels: [.init(name: "Qwen 3 · 8B", sizeBytes: 5_200_000_000, vramBytes: 3_100_000_000)],
        supportsModelUnload: true
    )
    let now = Date()
    let samples = TelemetryHistorySnapshot(
        netRx: [0.11,0.15,0.17,0.36,0.27,0.25,0.24,0.19,0.22,0.24,0.65,0.80,0.42,0.37,0.46,0.62],
        netTx: [0.03,0.06,0.04,0.12,0.10,0.13,0.12,0.08,0.10,0.11,0.17,0.14,0.10,0.12,0.11,0.14],
        cpu: [0.13,0.16,0.24,0.19,0.17,0.26,0.47,0.31,0.24,0.18,0.25,0.21,0.17,0.19,0.31,0.24],
        gpu: [0.05,0.07,0.09,0.08,0.14,0.11,0.07,0.08,0.08,0.09,0.07,0.10,0.12,0.13,0.10,0.08],
        diskRead:[0.20,0.65,0.40,0.30],diskWrite:[0.05,0.15,0.10,0.08],powerWatts:[0.18,0.22,0.20,0.19],
        rawNetRxBytesPerSec: [134,546,245,123,663,834,253,245,279,264],
        rawNetTxBytesPerSec: [67,345,113,16,456,423,98,248,178,39],
        rawCPUPercent: [22,21,23,13,11,43,21,13,13,16], rawGPUPercent:[17,9,5,11,17,20,18,13,6,9],
        sampledAt: (0..<10).map { now.timeIntervalSince1970 - Double(9 - $0) * 3 })
    let apps = [("WindowServer",512,18.2),("Google Chrome",1249,12.7),("Xcode",986,6.1),
                ("Codex",724,4.2),("Finder",146,1.5),("Mail",51,0.8)]
    let processes = apps.enumerated().map { index, app in
        ProcessSnapshot(pid:Int32(101+index),ppid:1,state:"S",name:app.0,cpuPercent:app.2,
                        memoryPercent:Double(app.1)/163.84,rssBytes:UInt64(app.1)*1_048_576)
    }
    let snap = makeFixtureSnapshot(runtimes:[runtime], processes:processes, history:samples)
    let versions = [("Codex CLI", "0.128.0"), ("Claude Code", "2.1.8"), ("Node.js", "24.0.0"), ("Python", "3.13.7"), ("Homebrew", "5.0.2")]
    var tools = versions.map {
        EnvironmentSoftwareItem(id: $0.0.lowercased().replacingOccurrences(of: " ", with: "-"), name: $0.0, kind: .cli, sourceLabel: "CLI", installedVersion: $0.1)
    }
    // Mark one item pending update so in-place update sorting & actions are verified on BOTH Popover & Main Window
    tools[1] = EnvironmentSoftwareItem(
        id: "claude-code",
        name: "Claude Code",
        kind: .cli,
        sourceLabel: "CLI",
        installedVersion: "2.1.8",
        latestVersion: "2.2.0",
        updateSource:.npmGlobal(package:"fixture", npmExecutable:"/fixture/npm", binDir:"/fixture"),
        status: .updateAvailable
    )
    let updates = EnvironmentUpdateUIState(phase: .idle, items: tools, lastCheckedAt: .now)
    let cleanable = ["Codex", "Xcode", "SwiftPM"].enumerated().map { i, name in
        AIStorageGovernanceItem(
            id: "build-cache-" + name.lowercased(),
            category: .buildCache,
            titleZh: name,
            titleEn: name,
            detailZh: "构建缓存",
            detailEn: "Build cache",
            symbol: "folder",
            bytes: UInt64(1_400_000_000 / (i + 1)),
            itemCount: 3,
            rootPath: "/fixture/" + name,
            actionMode: .cleanableWithAgeFilter
        )
    }
    let storage = AIStorageGovernanceUIState(items: cleanable, lastScannedAt: .now, ignoredCount: 2)
    let caps = HostUICapabilities.from(
        hostCapabilities: ["ui.instrument", "ui.form", "ui.bars", "ui.chartStyles", "ui.chartRawScale", "ui.composition", "ui.mirrorTrace", "ui.activityState", "ui.instrument.threeColumns"],
        hostVersion: "3.5.0"
    )
    #expect(caps.supportsInstruments)
    #expect(!HostUICapabilities.from(hostCapabilities: [], hostVersion: "3.0.1").supportsInstruments)

    for locale in [MonitorLocale.zhHans,.en] {
        let suffix = locale == .en ? "-en" : ""
        for (name, page) in [("env",EnvironmentPage.system),("env-tools",.tools),("env-storage",.storage)] {
            for compact in [false,true] {
                let doc = compact
                    ? MacMonitorPresenter.popoverDocument(snapshot:snap,options:MonitorOptions(),locale:locale,
                        updates:updates,hostCapabilities:caps,environmentPage:page,aiStorage:storage)
                    : MacMonitorPresenter.pageDocument(snapshot:snap,options:MonitorOptions(),hostCapabilities:caps,
                        locale:locale,updates:updates,aiStorage:storage,environmentPage:page)
                let modern = HostUICapabilities.from(hostCapabilities: ["ui.instrument","ui.form","ui.bars","ui.chartStyles",
                    "ui.chartRawScale","ui.composition","ui.mirrorTrace","ui.activityState","ui.instrument.threeColumns",
                    "ui.instrument.sortColumns"], hostVersion: "3.6.0")
                let candidate = compact
                    ? MacMonitorPresenter.popoverDocument(snapshot:snap,options:MonitorOptions(),locale:locale,
                        updates:updates,hostCapabilities:modern,environmentPage:page,aiStorage:storage)
                    : MacMonitorPresenter.pageDocument(snapshot:snap,options:MonitorOptions(),hostCapabilities:modern,
                        locale:locale,updates:updates,aiStorage:storage,environmentPage:page)
                let text36 = String(describing:candidate)
                #expect(!text36.contains("environment-storage"))
                #expect(!text36.contains("pop-env-storage"))
                #expect(!compact || !text36.contains("clean-build-cache"))
                let menu = MacMonitorPresenter.menuBarPayload(snapshot:snap, options:MonitorOptions(),locale:locale,updates:updates)
                #expect(menu["sidebarText"] as? String == locale.text("1 项更新","1 update"))
                try capture(name + (compact ? "-mini" : "") + suffix, candidate)
                let blocks = try #require(doc["blocks"] as? [Wire])
                let ids = blocks.compactMap { $0["id"] as? String }
                let tabs = try #require(blocks.first?["items"] as? [Wire])
                #expect(tabs.count == 3)
                #expect(tabs[1]["title"] as? String == locale.text("工具 · 1","Tools · 1"))
                #expect(doc["headerActions"] == nil && doc["subtitle"] == nil)
                let text = String(describing:doc)
                for id in ["check-updates","update-all","optimize-now","keep-awake","toggle-sort","environment-progress",
                            "ai-storage-clean","reclaim-orphan-mcp","page-cpu-cores","pop-quick-actions","deleteMode"] {
                    #expect(!text.contains(id))
                }
                func items(_ id: String) throws -> [Wire] {
                    let panel = try #require(blocks.first { $0["id"] as? String == id }?["panel"] as? Wire)
                    return try #require(panel["items"] as? [Wire])
                }
                if page == .system {
                    let meters = try #require(blocks.first { $0["type"] as? String == "metrics" }?["items"] as? [Wire])
                    let machine = try #require(blocks[1]["panel"] as? Wire)
                    #expect((machine["title"] as? String)?.contains(snap.hardware.chipName) == true)
                    #expect(meters.allSatisfy { ($0["detail"] as? String)?.isEmpty == false })
                    #expect(meters.count == 6)
                    let expectedIDs = compact ? ["pm-cpu","pm-gpu","pm-mem","pm-disk","pm-net","pm-power"]
                        : ["m-cpu","m-gpu","m-mem","m-disk","m-net","m-power"]
                    #expect(meters.compactMap { $0["id"] as? String } == expectedIDs)
                    for index in [2, 3] {
                        let visual = try #require(meters[index]["visual"] as? Wire)
                        #expect(visual["form"] as? String == "ring")
                        #expect(meters[index]["progress"] != nil)
                    }
                    #expect(meters[2]["badge"] != nil)
                    #expect(meters[5]["progress"] == nil)
                    if compact {
                        let expected = ["env-pop-tabs","machine","pop-metrics"] + (snap.topProcesses.isEmpty ? [] : ["pop-processes"])
                        #expect(ids == expected)
                    } else {
                        #expect(ids.contains("page-memory-composition"))
                        #expect(ids.contains("page-processes") == !snap.topProcesses.isEmpty)
                    }
                    if !snap.topProcesses.isEmpty {
                        let key = compact ? "pop-processes" : "page-processes"
                        let table = try #require(blocks.first { $0["id"] as? String == key }?["panel"] as? Wire)
                        #expect(table["columnTitles"] as? [String] == [locale.text("高占用应用","Top Apps"), locale.text("内存","Memory"), "CPU"])
                        let rows = try items(key)
                        #expect(rows.count == 5)
                        #expect(rows.compactMap { $0["systemImage"] as? String } ==
                            ["display","globe","chevron.left.forwardslash.chevron.right","terminal","folder"])
                        #expect(rows.compactMap { $0["title"] as? String } == snap.topProcesses.prefix(5).map(\.name))
                        #expect(rows.allSatisfy { $0["value"] != nil && $0["status"] != nil && $0["action"] == nil })
                        let old = HostUICapabilities.from(hostCapabilities: ["ui.instrument","ui.chartStyles"], hostVersion: "3.4.5")
                        let legacy = compact
                            ? MacMonitorPresenter.popoverDocument(snapshot:snap,options:MonitorOptions(),locale:locale,
                                updates:updates,hostCapabilities:old,environmentPage:page,aiStorage:storage)
                            : MacMonitorPresenter.pageDocument(snapshot:snap,options:MonitorOptions(),hostCapabilities:old,
                                locale:locale,updates:updates,aiStorage:storage,environmentPage:page)
                        let legacyBlocks = try #require(legacy["blocks"] as? [Wire])
                        let list = try #require(legacyBlocks.first { $0["id"] as? String == key }?["rows"] as? [Wire])
                        #expect(list.compactMap { $0["title"] as? String } == snap.topProcesses.prefix(5).map(\.name))
                        #expect(list.allSatisfy { $0["value"] != nil && $0["secondaryValue"] != nil && $0["action"] == nil })
                    }
                } else if page == .tools {
                    let rows = try items("tools")
                    #expect(rows.count == versions.count)
                    #expect(rows[0]["subtitle"] as? String == "2.1.8 → 2.2.0")
                    let updates = try #require(rows[0]["actions"] as? [Wire])
                    #expect(updates.count == 1)
                    #expect(updates[0]["id"] as? String == "update-item")
                    #expect(updates[0]["style"] as? String == "primary")
                    #expect(rows.compactMap { $0["systemImage"] as? String } == ["sun.max.fill","terminal","cube","curlybraces","chevron.left.forwardslash.chevron.right"])
                    #expect(updates[0]["payload"] as? String == "claude-code")
                    #expect(rows[1]["actions"] == nil)
                    let models = try items("models")
                    let release = try #require((models.first?["actions"] as? [Wire])?.first)
                    #expect(release["id"] as? String == "unload-model")
                    let form = try #require(release["form"] as? Wire)
                    #expect((form["subtitle"] as? String)?.contains("Qwen 3 · 8B") == true)
                    try capture("env-release"+suffix,form)
                } else {
                    let volumes = try items("volumes")
                    let volume = try #require(volumes.first)
                    let disk = snap.disks[0]
                    let free = MacMonitorPresenter.formatDiskBytes(disk.availableBytes)
                    let used = MacMonitorPresenter.formatDiskBytes(disk.usedBytes)
                    let total = MacMonitorPresenter.formatDiskBytes(disk.totalBytes)
                    #expect(volume["value"] as? String == locale.text("\(free) 可用", "\(free) free"))
                    #expect(volume["subtitle"] as? String == locale.text("\(used) 已用", "\(used) used"))
                    #expect(volume["badge"] as? String == locale.text("共 \(total)", "Total \(total)"))
                    #expect(volume["progress"] as? NSDecimalNumber == TelemetryAlgorithms.quantizeNumberForJSON(disk.usedFraction, decimals:3))
                    let caches = try items("build-caches")
                    #expect(caches.count == cleanable.count)
                    #expect(caches.first?["detail"] as? String == MacMonitorPresenter.formatDiskBytes(cleanable[0].bytes))
                    #expect(caches.first?["subtitle"] == nil)
                    let action = try #require((caches.first?["actions"] as? [Wire])?.first)
                    #expect(action["id"] as? String == "clean-build-cache")
                    let form = try #require(action["form"] as? Wire)
                    #expect((form["fields"] as? [Wire])?.isEmpty == true)
                    #expect(form["destructiveSubmit"] as? Bool == true)
                    #expect((form["title"] as? String)?.contains("Codex") == true)
                    #expect((form["subtitle"] as? String)?.contains(MacMonitorPresenter.formatDiskBytes(cleanable[0].bytes)) == true)
                    try capture("env-clean"+suffix,form)
                }
            }
        }
    }
}

@Test("Server decouples Main Window and Popover tabs (environment-* vs pop-env-*), maps legacy advanced to system, and caps popover blocks <= 8 under worst-case alerts")
func serverDecouplesMainAndPopoverTabsAndCapsPopoverBlocks() throws {
    let t0 = Date(timeIntervalSince1970: 9_800_000)
    let base = makeFixtureSnapshot(
        now: t0,
        runtimes: [
            LocalAIRuntimeSnapshot(
                id: "ollama",
                name: "Ollama",
                symbol: "cpu",
                rssBytes: 6_000_000_000,
                loadedModels: [.init(name: "Qwen 3 · 8B", sizeBytes: 5_200_000_000, vramBytes: 5_200_000_000)],
                supportsModelUnload: true
            ),
        ]
    )
    let worstCaseSnap = MacSystemSnapshot(
        timestamp: t0,
        hasLiveDelta: true,
        hardware: base.hardware,
        cpu: CPUSnapshot(usagePercent: 88, perCoreUsage: [92, 85, 90, 82, 60, 55, 40, 38], load1: 5.2, load5: 4.1, load15: 3.3, logicalCores: 8, tiers: base.cpu.tiers, thermalState: .serious),
        memory: MemorySnapshot(usedBytes: 14_500_000_000, totalBytes: 16_000_000_000, usedFraction: 0.906, appBytes: 8_000_000_000, wiredBytes: 4_000_000_000, compressedBytes: 2_500_000_000, cachedBytes: 1_000_000_000, swapUsedBytes: 2_100_000_000, swapTotalBytes: 4_000_000_000, pressureLabel: "偏高", pressureLevel: 2),
        gpu: base.gpu,
        network: base.network,
        diskIO: DiskIOSnapshot(readBytesPerSec: 18_000_000, writeBytesPerSec: 6_000_000),
        disks: base.disks,
        power: base.power,
        sensors: base.sensors,
        bluetoothDevices: base.bluetoothDevices,
        topProcesses: base.topProcesses,
        processCollectedAt: t0,
        processAlerts: [ProcessAlertSnapshot(pid: 999, name: "Runaway", cpuPercent: 180, threshold: 90, sustainedSeconds: 45)],
        zombieCount: 2,
        zombieParents: [],
        history: base.history,
        localAIRuntimes: base.localAIRuntimes,
        aiProcessFootprint: AIProcessFootprint(appCount: 3, totalRSSBytes: 4_800_000_000, totalCPUPercent: 42),
        mcpTopology: MCPTopologySnapshot(servers: [
            MCPServerInstanceSnapshot(pid: 501, serverName: "github", hostAppName: "Claude", rssBytes: 120_000_000, isOrphan: false),
            MCPServerInstanceSnapshot(pid: 502, serverName: "playwright", hostAppName: nil, rssBytes: 420_000_000, isOrphan: true, orphanDurationSeconds: 900),
        ]),
        doctor: LocalDoctorSnapshot(systemProxyPortDead: true, systemProxyPort: 7890)
    )

    let captured = CapturedMessages()
    let server = MacMonitorServer(
        collector: MockCollector(snapshot: worstCaseSnap),
        writer: { captured.append($0) },
        enableTimer: false
    )
    server.handleMessageSync([
        "id": "h1",
        "method": "plugin.handshake",
        "params": [
            "hostVersion": "3.0.4",
            "hostCapabilities": ["ui.instrument", "ui.form", "ui.bars", "ui.chartStyles", "ui.chartRawScale", "ui.composition", "ui.mirrorTrace", "ui.activityState"],
            "locale": "zh-Hans",
        ],
    ], now: t0)

    // Switch Popover to `tools` -> Main Window MUST stay on `system`
    server.handleMessageSync(["id": "a1", "method": "page.action", "params": ["actionId": "pop-env-tools"]], now: t0.addingTimeInterval(1))
    let mainAfterPopSwitch = try #require(captured.all().last { ($0["id"] as? String) == "a1" }?["result"] as? [String: Any])
    let mainBlocks1 = try #require(mainAfterPopSwitch["blocks"] as? [[String: Any]])
    #expect(mainBlocks1.contains { ($0["id"] as? String) == "page-metrics" })

    server.handleMessageSync(["id": "p1", "method": "popover.render", "params": [:]], now: t0.addingTimeInterval(2))
    let popToolsDoc = try #require(captured.all().last { ($0["id"] as? String) == "p1" }?["result"] as? [String: Any])
    let popToolsBlocks = try #require(popToolsDoc["blocks"] as? [[String: Any]])
    #expect(popToolsBlocks.contains { ($0["id"] as? String) == "tools" })
    #expect(popToolsBlocks.count <= 8)

    // Switch Main Window to `storage` -> Popover MUST stay on `tools`
    server.handleMessageSync(["id": "a2", "method": "page.action", "params": ["actionId": "environment-storage"]], now: t0.addingTimeInterval(3))
    let mainStorageDoc = try #require(captured.all().last { ($0["id"] as? String) == "a2" }?["result"] as? [String: Any])
    let mainStorageBlocks = try #require(mainStorageDoc["blocks"] as? [[String: Any]])
    #expect(mainStorageBlocks.contains { ($0["id"] as? String) == "volumes" })

    server.handleMessageSync(["id": "p2", "method": "popover.render", "params": [:]], now: t0.addingTimeInterval(4))
    let popStillTools = try #require(captured.all().last { ($0["id"] as? String) == "p2" }?["result"] as? [String: Any])
    let popStillToolsBlocks = try #require(popStillTools["blocks"] as? [[String: Any]])
    #expect(popStillToolsBlocks.contains { ($0["id"] as? String) == "tools" })

    // Legacy `environment-advanced` cleanly aliases to `.system`
    server.handleMessageSync(["id": "a3", "method": "page.action", "params": ["actionId": "environment-advanced"]], now: t0.addingTimeInterval(5))
    let mainLegacyAdvanced = try #require(captured.all().last { ($0["id"] as? String) == "a3" }?["result"] as? [String: Any])
    let mainLegacyBlocks = try #require(mainLegacyAdvanced["blocks"] as? [[String: Any]])
    #expect(mainLegacyBlocks.contains { ($0["id"] as? String) == "page-metrics" })

    // Worst-case Popover Tab 1 (dead proxy + runaway + active update banner + Ollama + Orphan MCP) STILL strictly <= 8 blocks!
    let worstPopDoc = MacMonitorPresenter.popoverDocument(
        snapshot: worstCaseSnap,
        options: MonitorOptions(),
        locale: .zhHans,
        optimization: .idle,
        updates: EnvironmentUpdateUIState(
            phase: .updating(stepIndex: 1, totalSteps: 2, currentName: "Claude Code", progressFraction: 0.5, updatedSoFar: 0, wasSilent: false),
            items: [],
            lastCheckedAt: t0
        ),
        displayPower: DisplayPowerState(
            keepAwakeEnabled: true,
            keepAwakeAssertionActive: true,
            autoKeepAwakeActive: false,
            keepAwakeStartedAt: t0.addingTimeInterval(-600),
            keepAwakePauseReason: nil,
            hasBuiltinDisplay: true,
            activeExternalDisplayCount: 0,
            disabledExternalDisplayCount: 1,
            externalDisplayNames: ["Studio Display"]
        ),
        hostCapabilities: HostUICapabilities.from(
            hostCapabilities: ["ui.instrument", "ui.form", "ui.chartStyles", "ui.chartRawScale", "ui.mirrorTrace", "ui.activityState"],
            hostVersion: "3.0.4"
        ),
        environmentPage: .system,
        now: t0
    )
    let worstPopBlocks = try #require(worstPopDoc["blocks"] as? [[String: Any]])
    #expect(worstPopBlocks.count <= 8)
    #expect(worstPopBlocks.count == 4)
    let top = try #require(worstPopBlocks.last?["rows"] as? [[String:Any]])
    #expect(top.compactMap { $0["title"] as? String } == worstCaseSnap.topProcesses.prefix(5).map(\.name))
    #expect(worstPopBlocks.contains { ($0["id"] as? String) == "machine" })
    #expect(worstPopBlocks.contains { ($0["id"] as? String) == "pop-metrics" })
}

private func capture(_ key: String, _ document: [String: Any]) throws {
    let bytes = try JSONSerialization.data(withJSONObject: document)
    #expect(bytes.count < 4_194_304)
    guard let path = ProcessInfo.processInfo.environment["AIBRO_REVIEW_DIR"] else { return }
    let root = URL(fileURLWithPath: path, isDirectory: true)
    try bytes.write(to: root.appendingPathComponent(key + ".json"), options: .atomic)
}

@Test("旧清理和诊断入口不可重放，未经确认或已过期的释放请求不会执行")
func retiredActionsAndStaleConfirmationsCannotRun() async throws {
    let runtimes = [LocalAIRuntimeSnapshot(id:"ollama",name:"Ollama",symbol:"cpu",rssBytes:4_000_000,
        loadedModels:[.init(name:"Small",sizeBytes:1_000_000,vramBytes:1_000_000),
                      .init(name:"Large",sizeBytes:3_000_000,vramBytes:3_000_000)], supportsModelUnload:true)]
    let calls = CapturedMessages(), outputs = CapturedMessages()
    let server = MacMonitorServer(collector:MockCollector(snapshot:makeFixtureSnapshot(runtimes:runtimes)),
        unloadModels:{ names in calls.append(["names":names]); return (0,names) },
        writer:{ outputs.append($0) }, enableTimer:false)
    server.handleMessageSync(["id":1,"method":"plugin.handshake","params":["hostVersion":"3.4.0","hostCapabilities":["ui.instrument","ui.form"]]])
    func action(_ id: String, _ payload:[String:Any] = [:]) {
        server.handleMessageSync(["id":id, "method":"page.action","params":["actionId":id,"payload":payload]])
    }
    for retired in ["environment-progress","unload-ollama-models","optimize-now","ai-storage-clean::test","update-all"] {
        action(retired)
        let response = try #require(outputs.all().last(where:{ $0["id"] as? String == retired }))
        if retired == "environment-progress" {
            // A legacy tab selection still maps to System.
            #expect(response["result"] != nil)
        } else {
            #expect(response["result"] == nil)
            #expect((response["error"] as? [String:Any])?["code"] as? Int == -32602)
        }
        server.handleMessageSync(["id":"check","method":"page.render","params":[:]])
        let doc = try #require(outputs.all().last(where:{ $0["id"] as? String == "check" })?["result"] as? [String:Any])
        #expect(!String(describing:doc).contains("optimize-now"))
    }
    action("unload-model",["model":"Small"])
    action("unload-model",["model":"Other","values":[:]])
    action("clean-build-cache",["cache":"build-cache-codex","values":[:]])
    #expect(calls.all().isEmpty)
    let failure = try #require(outputs.all().last(where:{ $0["id"] as? String == "clean-build-cache" })?["result"] as? [String:Any])
    #expect(failure["formError"] != nil)
    action("unload-model",["model":"Small","values":[:]])
    for _ in 0..<60 where calls.all().isEmpty { try await Task.sleep(for:.milliseconds(10)) }
    #expect(calls.all().count == 1)
    #expect(calls.all().first?["names"] as? [String] == ["Small"])
}

@Test("A ranking uses the whole sample, sticks to the requested column and shares both surfaces")
func eachMetricChoosesItsOwnLeaders() throws {
    let candidates = (1...14).map { n in
        ProcessSnapshot(pid:Int32(n),ppid:0,state:"S",name:"Example \(n)",cpuPercent:Double(14-n),
            memoryPercent:Double(n),rssBytes:UInt64(n)*1_048_576)
    }
    let ranked = ProcessSummary(candidates)
    let caps = HostUICapabilities.from(hostCapabilities:["ui.instrument","ui.instrument.threeColumns","ui.instrument.sortColumns","ui.form"], hostVersion:"3.6.0")
    for key in ["cpu","memory"] {
        var options = MonitorOptions()
        options.processSort = key
        let snap = makeFixtureSnapshot(processes: ranked.top(sortBy:key))
        let expected = key == "cpu" ? [1,2,3,4,5] : [14,13,12,11,10]
        for compact in [false,true] {
            let doc = compact
                ? MacMonitorPresenter.popoverDocument(snapshot:snap,options:options,locale:.zhHans,hostCapabilities:caps)
                : MacMonitorPresenter.pageDocument(snapshot:snap,options:options,hostCapabilities:caps,locale:.zhHans)
            let blocks = try #require(doc["blocks"] as? [Wire])
            let table = try #require(blocks.compactMap { $0["panel"] as? Wire }.first { $0["columnTitles"] != nil })
            let rows = try #require(table["items"] as? [Wire])
            #expect(rows.compactMap{ $0["title"] as? String } == expected.map { "Example \($0)" })
            let fields = try #require(table["columnActions"] as? [Wire])
            #expect(fields.compactMap{ $0["id"] as? String } == ["rank-memory","rank-cpu"])
            #expect(fields.filter { ($0["style"] as? String) == "primary" }.compactMap { $0["id"] as? String } == ["rank-"+key])
            #expect(!String(describing: doc).contains("env-storage"))
            let cards = try #require(blocks.first { $0["type"] as? String == "metrics" }?["items"] as? [Wire])
            let disk = try #require(cards.first { ($0["id"] as? String)?.hasSuffix("-disk") == true })
            #expect(disk["progress"] as? Double == 0.875)
            #expect(!String(describing: cards.first).contains("负载"))
        }
    }
}


@Test("Each column is an explicit, repeatable request, and a popup uses the same ranking")
func rankChoiceGoesThroughRealActionAndPopover() throws {
    let sample = (1...14).map { n in
        ProcessSnapshot(pid:Int32(n),ppid:0,state:"S",name:"Sample \(n)",cpuPercent:Double(14-n),
            memoryPercent:Double(n),rssBytes:UInt64(n)*1_048_576)
    }
    let events = CapturedMessages()
    let server = MacMonitorServer(collector:MockCollector(snapshot:makeFixtureSnapshot(processes:sample)),
                                  writer:{events.append($0)},enableTimer:false)
    let now = Date()
    func rpc(_ method: String, _ params: Wire = [:]) -> Wire {
        let id = UUID().uuidString
        server.handleMessageSync(["id":id,"method":method,"params":params],now:now)
        return events.all().last { $0["id"] as? String == id } ?? [:]
    }
    _ = rpc("plugin.handshake",["hostVersion":"3.6.0","hostCapabilities":["ui.instrument","ui.instrument.threeColumns","ui.instrument.sortColumns"]])
    for key in ["memory","memory","cpu"] {
        for reply in [rpc("page.action",["actionId":"rank-"+key]), rpc("popover.render")] {
            let blocks = try #require((reply["result"] as? Wire)?["blocks"] as? [Wire])
            let table = try #require(blocks.compactMap { $0["panel"] as? Wire }.first { $0["columnActions"] != nil })
            let names = (table["items"] as? [Wire])?.compactMap { $0["title"] as? String }
            #expect(names == (key == "memory" ? [14,13,12,11,10] : [1,2,3,4,5]).map { "Sample \($0)" })
        }
    }
    #expect(rpc("page.action",["actionId":"toggle-sort"])["error"] != nil)
    _ = rpc("page.action",["actionId":"environment-tools"])
    #expect((rpc("popover.render")["result"] as? Wire)?["alignPageOnOpen"] as? Bool == true)
    #expect(!String(describing: rpc("page.render")).contains("columnActions"))
    #expect(String(describing: rpc("page.render",["fromPopover":true])).contains("columnActions"))
}
