import Foundation
import Testing
@testable import MacMonitorCore

@Test func usesMeasuredValuesAndSeparatesReviewFromCleanup() throws {
    let runtime = LocalAIRuntimeSnapshot(id:"ollama", name:"Ollama", symbol:"cpu", rssBytes:5_000_000_000,
        loadedModels:[.init(name:"Qwen 3 · 8B", sizeBytes:5_200_000_000, vramBytes:3_100_000_000)])
    let snap = makeFixtureSnapshot(runtimes:[runtime])
    let versions = [("Codex CLI","0.128.0"),("Claude Code","2.1.8"),("Node.js","24.0.0"),("Python","3.13.7"),("Homebrew","5.0.2")]
    let tools = versions.map { EnvironmentSoftwareItem(id:$0.0, name:$0.0, kind:.cli, sourceLabel:"CLI", installedVersion:$0.1) }
    let updates = EnvironmentUpdateUIState(phase:.idle, items:tools, lastCheckedAt:.now)
    let cleanable = ["Codex", "Xcode", "SwiftPM"].enumerated().map { i, name in
        AIStorageGovernanceItem(id:name, category: i == 0 ? .codexArtifacts : .coldProjectArtifact,
            titleZh:name, titleEn:name, detailZh:"构建缓存", detailEn:"Build cache", symbol:"folder",
            bytes:UInt64(1_400_000_000/(i+1)), itemCount:3, rootPath:"/fixture/"+name, actionMode:.cleanableWithAgeFilter)
    }
    let storage = AIStorageGovernanceUIState(items:cleanable,lastScannedAt:.now)
    let caps = HostUICapabilities.from(hostCapabilities: ["ui.instrument","ui.form"], hostVersion: nil)
    #expect(caps.supportsInstruments)
    #expect(!HostUICapabilities.from(hostCapabilities: [], hostVersion: "3.0.1").supportsInstruments)
    let phase = OptimizationPhase.running(stepIndex: 2, totalSteps: 6, currentStep: .browserAndElectronCaches,
        progressFraction: 0.323, reclaimedBytesSoFar: 123456, removedItemsSoFar: 8, startedAt: .now)
    for locale in [MonitorLocale.zhHans,.en] {
        let suffix = locale == .en ? "-en" : ""
        let mini = MacMonitorPresenter.popoverDocument(snapshot:snap, options:MonitorOptions(), locale:locale, hostCapabilities:caps)
        try capture("env-mini"+suffix,mini)
        let blocks = try #require(mini["blocks"] as? [[String:Any]])
        let health = try #require(blocks.first { $0["id"] as? String == "system-health" }?["panel"] as? [String:Any])
        let rows = try #require(health["items"] as? [[String:Any]])
        #expect(rows.contains { $0["id"] as? String == "pressure" })
        #expect(rows.contains { $0["id"] as? String == "disk" })
        let network = try #require(rows.first { $0["id"] as? String == "network" })
        if snap.hasLiveDelta {
            #expect(network["value"] as? String == "↓ " + MacMonitorPresenter.formatRate(snap.network.rxBytesPerSec))
            #expect(network["subtitle"] as? String == "↑ " + MacMonitorPresenter.formatRate(snap.network.txBytesPerSec))
        }
        #expect(blocks.contains { $0["id"] as? String == "local-runtimes" })
        #expect(blocks.first?["id"] as? String == "env-pop-tabs")
        #expect(!String(describing:mini).contains("optimize-now"))
        let miniTools = MacMonitorPresenter.popoverDocument(snapshot:snap, options:MonitorOptions(), locale:locale,
            updates:updates, hostCapabilities:caps, environmentPage:.tools)
        let miniToolsBlocks = try #require(miniTools["blocks"] as? [[String:Any]])
        #expect(miniToolsBlocks.contains { $0["id"] as? String == "tools" })
        let miniStorage = MacMonitorPresenter.popoverDocument(snapshot:snap, options:MonitorOptions(), locale:locale,
            hostCapabilities:caps, environmentPage:.storage, aiStorage:storage)
        let miniStorageBlocks = try #require(miniStorage["blocks"] as? [[String:Any]])
        #expect(miniStorageBlocks.contains { $0["id"] as? String == "candidates" })
        for (name, section, running) in [("env", EnvironmentPage.system, false),("env-tools",.tools,false),
                                      ("env-storage",.storage,false),("env-start",.progress,false),("env-progress",.progress,true)] {
            let doc = MacMonitorPresenter.pageDocument(snapshot:snap, options:MonitorOptions(), hostCapabilities:caps, locale:locale,
                optimization:running ? OptimizationUIState(phase:phase) : .idle, updates:updates, aiStorage:storage,
                environmentPage:section, plan:OptimizationStepKind.allCases)
            let blocks = try #require(doc["blocks"] as? [[String:Any]])
            let panel = try #require(blocks.first?["panel"] as? [String:Any])
            let items = try #require(panel["items"] as? [[String:Any]])
            let actions = try #require(doc["headerActions"] as? [[String:Any]])
            #expect(!actions.contains { $0["id"] as? String == "optimize-now" })
            if section == .system {
                #expect(panel["layout"] as? String == "meters")
                #expect(items.count == 4)
                #expect(actions.first?["id"] as? String == "environment-progress")
            }
            if section == .tools {
                #expect(items.count == versions.count)
                #expect(items.first?["subtitle"] as? String == versions.first?.1)
            }
            if section == .storage {
                let list = try #require(blocks[1]["panel"] as? [String:Any])
                let rows = try #require(list["items"] as? [[String:Any]])
                #expect(rows.count == cleanable.count)
                #expect((rows.first?["action"] as? [String:Any])?["form"] != nil)
            }
            if running {
                #expect(items.first?["progress"] as? Double == 0.323)
                #expect(panel["actions"] == nil)
            }
            try capture(name+suffix,doc)
        }
    }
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
    let caps = HostUICapabilities.from(hostCapabilities:["ui.instrument","ui.form"], hostVersion:nil)
    let snap = makeFixtureSnapshot(runtimes:[])
    let summary = OptimizationSummary(completedAt:now, succeededSteps:1, totalSteps:2, reclaimedBytes:0,
        removedItems:0, durationSeconds:2, totalRuns:1, lifetimeReclaimedBytes:0,
        breakdowns:[.init(kind:.browserAndElectronCaches, skippedRunningApps:1), .init(kind:.developerToolCaches, succeeded:false)],
        skippedRunningAppNames:["Example"])
    for locale in [MonitorLocale.zhHans,.en] {
        let suffix = locale == .en ? "-en" : ""
        let plan = Array(OptimizationStepKind.allCases.dropLast())
        func mini(_ state: OptimizationUIState, _ steps: [OptimizationStepKind]) -> [String:Any] {
            MacMonitorPresenter.popoverDocument(snapshot:snap, options:MonitorOptions(),locale:locale,
                optimization:state,hostCapabilities:caps,environmentPage:.progress,plan:steps,now:now)
        }
        let ready = mini(.idle,plan)
        let start = String(describing: ready)
        #expect(!start.contains("motion"))
        #expect(!start.contains("LaunchServices"))
        #expect(start.contains("optimize-now") && start.contains("environment-system"))
        #expect(start.contains(locale.text("无法撤销","cannot be undone")))
        #expect(plan.allSatisfy { start.contains($0.localizedTitle(locale)) })
        #expect(!String(describing:mini(.idle,[])).contains("optimize-now"))
        let cooldown = OptimizationUIState(phase:.idle,cooldownNotice:.init(remainingSeconds:20,expiresAt:now.addingTimeInterval(20)))
        #expect(!String(describing:mini(cooldown,plan)).contains("optimize-now"))
        try capture("env-start-mini"+suffix,ready)
        let running = OptimizationUIState(phase:.running(stepIndex:2,totalSteps:plan.count,currentStep:plan[1],progressFraction:0.323,
            reclaimedBytesSoFar:123456,removedItemsSoFar:8,startedAt:now))
        try capture("env-progress-mini"+suffix,mini(running,plan))
        let state = OptimizationUIState(phase:.finished(summary:summary, dismissed:false))
        let result = mini(state,plan)
        let end = String(describing:result)
        #expect(!end.contains("optimize-now") && !end.contains("motion") && !end.contains("cleanup-actions-start"))
        #expect(end.contains("optimize-dismiss") && end.contains(locale.text("已跳过 1","Skipped 1")))
        #expect(end.contains("1/2") && end.contains("warning"))
        #expect(end.contains(locale.text("1/2 项未完成","1/2 steps incomplete")))
        #expect(end.contains(locale.text("未删除文件","No files deleted")) && !end.contains("0 MB"))
        #expect(end.contains("minus.circle") && end.contains("exclamationmark.circle"))
        let noFiles = OptimizationSummary(completedAt:now,succeededSteps:1,totalSteps:1,reclaimedBytes:0,removedItems:0,
            durationSeconds:1,totalRuns:2,lifetimeReclaimedBytes:0,breakdowns:[.init(kind:.developerToolCaches)])
        let nothing = mini(.init(phase:.finished(summary:noFiles,dismissed:false)),plan)
        #expect(String(describing:nothing).contains(locale.text("无需清理","Nothing to clean")))
        #expect(!String(describing:nothing).contains("checkmark.circle"))
        let removed = OptimizationSummary(completedAt:now,succeededSteps:1,totalSteps:1,reclaimedBytes:0,removedItems:1,
            durationSeconds:1,totalRuns:3,lifetimeReclaimedBytes:0,breakdowns:[.init(kind:.developerToolCaches,removedItems:1)])
        let one = mini(.init(phase:.finished(summary:removed,dismissed:false)),plan)
        #expect(String(describing:one).contains(locale.text("已移除 1 项","Removed 1 item")))
        #expect(!String(describing:one).contains(locale.text("已释放 0","Reclaimed 0")))
        try capture("env-result-mini"+suffix,result)
        let full = MacMonitorPresenter.pageDocument(snapshot:snap,options:MonitorOptions(),hostCapabilities:caps,locale:locale,
            optimization:state,environmentPage:.progress, plan:plan, now:now)
        #expect(!String(describing:full).contains("opt-status"))
        try capture("env-result"+suffix,full)
        let empty = MacMonitorPresenter.pageDocument(snapshot:snap,options:MonitorOptions(),hostCapabilities:caps,locale:locale,
            environmentPage:.storage,now:now)
        #expect(String(describing:empty).contains(locale.text("尚未扫描","not been scanned")))
        try capture("env-unscanned"+suffix,empty)
    }
}
