import Foundation
import Testing
@testable import MacMonitorCore

@Test("Host v3.0.4 unified AI Environment experience: Mole-density AI popover, widescreen main workbench, in-place updates, decimal disk parity, and visibleWhen form")
func usesMeasuredValuesAndSeparatesReviewFromCleanup() throws {
    let runtime = LocalAIRuntimeSnapshot(
        id: "ollama",
        name: "Ollama",
        symbol: "cpu",
        rssBytes: 5_000_000_000,
        loadedModels: [.init(name: "Qwen 3 · 8B", sizeBytes: 5_200_000_000, vramBytes: 3_100_000_000)],
        supportsModelUnload: true
    )
    let snap = makeFixtureSnapshot(runtimes: [runtime])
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
        status: .updateAvailable
    )
    let updates = EnvironmentUpdateUIState(phase: .idle, items: tools, lastCheckedAt: .now)
    let cleanable = ["Codex", "Xcode", "SwiftPM"].enumerated().map { i, name in
        AIStorageGovernanceItem(
            id: name.lowercased(),
            category: i == 0 ? .codexArtifacts : .coldProjectArtifact,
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
        hostCapabilities: ["ui.instrument", "ui.form", "ui.bars", "ui.chartStyles", "ui.chartRawScale", "ui.composition", "ui.mirrorTrace", "ui.activityState"],
        hostVersion: "3.0.4"
    )
    #expect(caps.supportsInstruments)
    #expect(!HostUICapabilities.from(hostCapabilities: [], hostVersion: "3.0.1").supportsInstruments)

    let phase = OptimizationPhase.running(
        stepIndex: 2,
        totalSteps: 6,
        currentStep: .browserAndElectronCaches,
        progressFraction: 0.323,
        reclaimedBytesSoFar: 123_456,
        removedItemsSoFar: 8,
        startedAt: .now
    )

    for locale in [MonitorLocale.zhHans, .en] {
        let suffix = locale == .en ? "-en" : ""

        // 1. 380pt Popover Tab 1: Mole-density 2x3 AI Bento + AI Runtime Pulse + Top Processes + Quick Controls (<= 8 blocks!)
        let mini = MacMonitorPresenter.popoverDocument(
            snapshot: snap,
            options: MonitorOptions(),
            locale: locale,
            updates: updates,
            hostCapabilities: caps,
            aiStorage: storage
        )
        try capture("env-mini" + suffix, mini)
        let popBlocks = try #require(mini["blocks"] as? [[String: Any]])
        #expect(popBlocks.count <= 8)
        #expect(popBlocks.first?["id"] as? String == "env-pop-tabs")
        let popMetrics = try #require(popBlocks.first { $0["id"] as? String == "pop-metrics" })
        #expect(popMetrics["style"] as? String == "bento")
        let popCards = try #require(popMetrics["items"] as? [[String: Any]])
        #expect(popCards.count == 6)
        #expect(popCards.map { $0["id"] as? String } == ["pm-cpu", "pm-gpu", "pm-mem", "pm-disk", "pm-net", "pm-power"])
        // Decimal disk formatting in Tab 1
        let popDiskCard = try #require(popCards.first { $0["id"] as? String == "pm-disk" })
        #expect(popDiskCard["value"] as? String == MacMonitorPresenter.formatDiskBytes(snap.disks[0].availableBytes))
        // AI Runtime pulse surfaces Ollama + Free VRAM + pending updates
        let popAIEnv = try #require(popBlocks.first { $0["id"] as? String == "pop-ai-env" })
        let popAIRows = try #require(popAIEnv["rows"] as? [[String: Any]])
        #expect(popAIRows.contains { ($0["id"] as? String) == "pop-ai-ollama" && (($0["action"] as? [String: Any])?["id"] as? String) == "unload-ollama-models" })
        #expect(popBlocks.contains { $0["id"] as? String == "pop-processes" })
        #expect(popBlocks.contains { $0["id"] as? String == "pop-quick-actions" })
        // Safe review separation: clicking cleanup in popover enters `pop-env-progress`, never fires `optimize-now` directly
        #expect(!String(describing: mini).contains("optimize-now"))

        // 2. 380pt Popover Tab 2 (`tools`): sorted pending-first, in-place `update-all` & per-row `update-item`, quiet up-to-date baseline
        let miniTools = MacMonitorPresenter.popoverDocument(
            snapshot: snap,
            options: MonitorOptions(),
            locale: locale,
            updates: updates,
            hostCapabilities: caps,
            environmentPage: .tools
        )
        let miniToolsBlocks = try #require(miniTools["blocks"] as? [[String: Any]])
        #expect(miniToolsBlocks.count <= 8)
        let miniToolsPanel = try #require(miniToolsBlocks.first { $0["id"] as? String == "tools" }?["panel"] as? [String: Any])
        let miniToolsActions = try #require(miniToolsPanel["actions"] as? [[String: Any]])
        #expect(miniToolsActions.contains { ($0["id"] as? String) == "update-all" && ($0["style"] as? String) == "primary" })
        let miniToolRows = try #require(miniToolsPanel["items"] as? [[String: Any]])
        #expect(miniToolRows.first?["id"] as? String == "tool-claude-code")
        #expect((miniToolRows.first?["action"] as? [String: Any])?["id"] as? String == "update-item")
        #expect((miniToolRows.first?["action"] as? [String: Any])?["payload"] as? String == "claude-code")
        // Up-to-date tools stay quiet neutral (no green "已就绪" badge wall)
        let upToDateRow = try #require(miniToolRows.first { ($0["id"] as? String) == "tool-codex-cli" })
        #expect(upToDateRow["tone"] as? String == "neutral")
        #expect(upToDateRow["status"] == nil)

        // 3. 380pt Popover Tab 3 (`storage`): decimal volumes, separate Tier-1 note, Tier-2 candidates with `visibleWhen` & whitelist restore
        let miniStorage = MacMonitorPresenter.popoverDocument(
            snapshot: snap,
            options: MonitorOptions(),
            locale: locale,
            hostCapabilities: caps,
            environmentPage: .storage,
            aiStorage: storage
        )
        let miniStorageBlocks = try #require(miniStorage["blocks"] as? [[String: Any]])
        #expect(miniStorageBlocks.count <= 8)
        let volPanel = try #require(miniStorageBlocks.first { $0["id"] as? String == "volumes" }?["panel"] as? [String: Any])
        let volItems = try #require(volPanel["items"] as? [[String: Any]])
        let rootVol = try #require(volItems.first)
        #expect(rootVol["value"] as? String == "\(MacMonitorPresenter.formatDiskBytes(snap.disks[0].usedBytes)) / \(MacMonitorPresenter.formatDiskBytes(snap.disks[0].totalBytes))")
        #expect(rootVol["tone"] as? String == "neutral")
        #expect(miniStorageBlocks.contains { $0["id"] as? String == "tier1-cleanup" })
        let candPanel = try #require(miniStorageBlocks.first { $0["id"] as? String == "candidates" }?["panel"] as? [String: Any])
        let candActions = try #require(candPanel["actions"] as? [[String: Any]])
        #expect(candActions.contains { ($0["id"] as? String) == "ai-storage-reset-ignored" })
        let candRows = try #require(candPanel["items"] as? [[String: Any]])
        #expect(candRows.first?["id"] as? String == "candidate-codex")
        let formSpec = try #require((candRows.first?["action"] as? [String: Any])?["form"] as? [String: Any])
        let formFields = try #require(formSpec["fields"] as? [[String: Any]])
        #expect(formFields.first?["key"] as? String == "deleteMode")
        let retentionField = try #require(formFields.first { ($0["key"] as? String) == "retention" })
        let visibleWhen = try #require(retentionField["visibleWhen"] as? [String: [String]])
        #expect(visibleWhen["deleteMode"] == ["trash", "permanent"])

        // 4. 980+pt Main Window across all tabs
        for (name, section, running) in [
            ("env", EnvironmentPage.system, false),
            ("env-tools", .tools, false),
            ("env-storage", .storage, false),
            ("env-start", .progress, false),
            ("env-progress", .progress, true),
        ] {
            let doc = MacMonitorPresenter.pageDocument(
                snapshot: snap,
                options: MonitorOptions(),
                hostCapabilities: caps,
                locale: locale,
                optimization: running ? OptimizationUIState(phase: phase) : .idle,
                updates: updates,
                aiStorage: storage,
                environmentPage: section,
                plan: OptimizationStepKind.allCases
            )
            let blocks = try #require(doc["blocks"] as? [[String: Any]])
            let actions = try #require(doc["headerActions"] as? [[String: Any]])
            #expect(!actions.contains { $0["id"] as? String == "optimize-now" })
            #expect((doc["subtitle"] as? String)?.isEmpty == false)

            if section == .system {
                #expect(blocks.first?["id"] as? String == "env-tabs")
                #expect(blocks.contains { $0["id"] as? String == "page-metrics" })
                #expect(blocks.contains { $0["id"] as? String == "page-memory-composition" })
                #expect(blocks.contains { $0["id"] as? String == "page-local-ai" })
                #expect(blocks.contains { $0["id"] as? String == "page-processes" })
                #expect(blocks.contains { $0["id"] as? String == "page-cpu-cores" })
                #expect(actions.contains { $0["id"] as? String == "environment-progress" })
            }
            if section == .tools {
                let toolsPanel = try #require(blocks.first { $0["id"] as? String == "tools" }?["panel"] as? [String: Any])
                let toolItems = try #require(toolsPanel["items"] as? [[String: Any]])
                #expect(toolItems.count == versions.count)
                #expect(toolItems.first?["id"] as? String == "tool-claude-code")
                #expect((toolItems.first?["action"] as? [String: Any])?["id"] as? String == "update-item")
                // Main window keeps update-all in headerActions (no duplicate primary button in tools panel)
                let panelActs = toolsPanel["actions"] as? [[String: Any]] ?? []
                #expect(!panelActs.contains { ($0["style"] as? String) == "primary" })
            }
            if section == .storage {
                let list = try #require(blocks.first { $0["id"] as? String == "candidates" }?["panel"] as? [String: Any])
                let rows = try #require(list["items"] as? [[String: Any]])
                #expect(rows.count == cleanable.count)
                #expect((rows.first?["action"] as? [String: Any])?["form"] != nil)
            }
            if running {
                let heroPanel = try #require(blocks.first?["panel"] as? [String: Any])
                let items = try #require(heroPanel["items"] as? [[String: Any]])
                #expect(items.first?["progress"] as? Double == 0.323)
                #expect(heroPanel["actions"] == nil)
            }
            try capture(name + suffix, doc)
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
    #expect(worstPopBlocks.contains { ($0["id"] as? String) == "pop-ext-display-off" })
    #expect(worstPopBlocks.contains { ($0["id"] as? String) == "pop-update-status" })
    #expect(worstPopBlocks.contains { ($0["id"] as? String) == "pop-metrics" })
}

private func capture(_ key: String, _ document: [String: Any]) throws {
    let bytes = try JSONSerialization.data(withJSONObject: document)
    #expect(bytes.count < 4_194_304)
    guard let path = ProcessInfo.processInfo.environment["AIBRO_REVIEW_DIR"] else { return }
    let root = URL(fileURLWithPath: path, isDirectory: true)
    try bytes.write(to: root.appendingPathComponent(key + ".json"), options: .atomic)
}

@Test func reviewsRealPlanAndReportsFailuresEvenWithNoSpaceReleased() throws {
    let now = Date()
    let caps = HostUICapabilities.from(hostCapabilities: ["ui.instrument", "ui.form"], hostVersion: nil)
    let snap = makeFixtureSnapshot(runtimes: [])
    let summary = OptimizationSummary(
        completedAt: now,
        succeededSteps: 1,
        totalSteps: 2,
        reclaimedBytes: 0,
        removedItems: 0,
        durationSeconds: 2,
        totalRuns: 1,
        lifetimeReclaimedBytes: 0,
        breakdowns: [
            .init(kind: .browserAndElectronCaches, skippedRunningApps: 1),
            .init(kind: .developerToolCaches, succeeded: false),
        ],
        skippedRunningAppNames: ["Example"]
    )
    for locale in [MonitorLocale.zhHans, .en] {
        let suffix = locale == .en ? "-en" : ""
        let plan = Array(OptimizationStepKind.allCases.dropLast())
        func mini(_ state: OptimizationUIState, _ steps: [OptimizationStepKind]) -> [String: Any] {
            MacMonitorPresenter.popoverDocument(
                snapshot: snap,
                options: MonitorOptions(),
                locale: locale,
                optimization: state,
                hostCapabilities: caps,
                environmentPage: .progress,
                plan: steps,
                now: now
            )
        }
        let ready = mini(.idle, plan)
        let start = String(describing: ready)
        #expect(!start.contains("motion"))
        #expect(!start.contains("LaunchServices"))
        #expect(start.contains("optimize-now") && start.contains("pop-env-system"))
        #expect(start.contains(locale.text("无法撤销", "cannot be undone")))
        #expect(plan.allSatisfy { start.contains($0.localizedTitle(locale)) })
        #expect(!String(describing: mini(.idle, [])).contains("optimize-now"))
        let cooldown = OptimizationUIState(phase: .idle, cooldownNotice: .init(remainingSeconds: 20, expiresAt: now.addingTimeInterval(20)))
        #expect(!String(describing: mini(cooldown, plan)).contains("optimize-now"))
        try capture("env-start-mini" + suffix, ready)
        let running = OptimizationUIState(phase: .running(
            stepIndex: 2,
            totalSteps: plan.count,
            currentStep: plan[1],
            progressFraction: 0.323,
            reclaimedBytesSoFar: 123_456,
            removedItemsSoFar: 8,
            startedAt: now
        ))
        try capture("env-progress-mini" + suffix, mini(running, plan))
        let state = OptimizationUIState(phase: .finished(summary: summary, dismissed: false))
        let result = mini(state, plan)
        let end = String(describing: result)
        #expect(!end.contains("optimize-now") && !end.contains("motion") && !end.contains("cleanup-actions-start"))
        #expect(end.contains("optimize-dismiss") && end.contains(locale.text("已跳过 1", "Skipped 1")))
        #expect(end.contains("1/2") && end.contains("warning"))
        #expect(end.contains(locale.text("1/2 项未完成", "1/2 steps incomplete")))
        #expect(end.contains(locale.text("未删除文件", "No files deleted")) && !end.contains("0 MB"))
        #expect(end.contains("minus.circle") && end.contains("exclamationmark.circle"))
        let noFiles = OptimizationSummary(
            completedAt: now,
            succeededSteps: 1,
            totalSteps: 1,
            reclaimedBytes: 0,
            removedItems: 0,
            durationSeconds: 1,
            totalRuns: 2,
            lifetimeReclaimedBytes: 0,
            breakdowns: [.init(kind: .developerToolCaches)]
        )
        let nothing = mini(.init(phase: .finished(summary: noFiles, dismissed: false)), plan)
        #expect(String(describing: nothing).contains(locale.text("无需清理", "Nothing to clean")))
        #expect(!String(describing: nothing).contains("checkmark.circle"))
        let removed = OptimizationSummary(
            completedAt: now,
            succeededSteps: 1,
            totalSteps: 1,
            reclaimedBytes: 0,
            removedItems: 1,
            durationSeconds: 1,
            totalRuns: 3,
            lifetimeReclaimedBytes: 0,
            breakdowns: [.init(kind: .developerToolCaches, removedItems: 1)]
        )
        let one = mini(.init(phase: .finished(summary: removed, dismissed: false)), plan)
        #expect(String(describing: one).contains(locale.text("已移除 1 项", "Removed 1 item")))
        #expect(!String(describing: one).contains(locale.text("已释放 0", "Reclaimed 0")))
        try capture("env-result-mini" + suffix, result)
        let full = MacMonitorPresenter.pageDocument(
            snapshot: snap,
            options: MonitorOptions(),
            hostCapabilities: caps,
            locale: locale,
            optimization: state,
            environmentPage: .progress,
            plan: plan,
            now: now
        )
        #expect(!String(describing: full).contains("opt-status"))
        try capture("env-result" + suffix, full)
        let empty = MacMonitorPresenter.pageDocument(
            snapshot: snap,
            options: MonitorOptions(),
            hostCapabilities: caps,
            locale: locale,
            environmentPage: .storage,
            now: now
        )
        #expect(String(describing: empty).contains(locale.text("尚未扫描", "not been scanned")))
        try capture("env-unscanned" + suffix, empty)
    }
}
