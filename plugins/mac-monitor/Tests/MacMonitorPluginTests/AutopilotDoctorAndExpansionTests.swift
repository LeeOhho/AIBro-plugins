import Foundation
import SQLite3
import Testing
@testable import MacMonitorCore

// MARK: - Helpers for Isolated Temporary File Trees

private func makeAutopilotTempDir(_ label: String) throws -> URL {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("aibro-mac-monitor-\(label)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

private func writeSizedFile(_ url: URL, sizeBytes: Int, modifiedAt: Date) throws {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    let data = Data(repeating: 0x5A, count: max(1, sizeBytes))
    try data.write(to: url)
    try FileManager.default.setAttributes([.modificationDate: modifiedAt], ofItemAtPath: url.path)
}

private final class MutableBundleProvider: RunningAppBundleProviding, @unchecked Sendable {
    private let lock = NSLock()
    private var bundles: Set<String>
    init(_ bundles: Set<String> = []) { self.bundles = bundles }
    func set(_ newBundles: Set<String>) { lock.withLock { bundles = newBundles } }
    func activeBundleIdentifiers() -> Set<String>? { lock.withLock { bundles } }
}

private final class SpyDisplayPower: DisplayPowerControlling, @unchecked Sendable {
    private let lock = NSLock()
    var state = DisplayPowerState.initial
    var autoCalls: [Bool] = []

    func currentState(now: Date) -> DisplayPowerState {
        lock.withLock { state }
    }

    func toggleKeepAwake(now: Date) -> DisplayPowerActionResult {
        lock.withLock {
            state.keepAwakeEnabled.toggle()
            state.keepAwakeAssertionActive = state.keepAwakeEnabled
            state.autoKeepAwakeActive = false
            return DisplayPowerActionResult(success: true, mode: "toggle", messageZh: "ok", messageEn: "ok")
        }
    }

    func setAutoWorkloadKeepAwake(_ active: Bool, power: PowerSnapshot, thermal: ThermalPressureLevel, now: Date) {
        lock.withLock {
            autoCalls.append(active)
            guard !state.keepAwakeEnabled else { return }
            let safePower = !power.hasBattery || power.isPluggedIn || (power.batteryPercent ?? 100) > 35
            let ok = active && safePower && thermal != .critical
            state.autoKeepAwakeActive = ok
            state.keepAwakeAssertionActive = ok
        }
    }

    func evaluateSafetyGuards(power: PowerSnapshot, thermal: ThermalPressureLevel, now: Date) {}
    func toggleOrSleepExternalDisplay(now: Date) -> DisplayPowerActionResult {
        DisplayPowerActionResult(success: true, mode: "noop", messageZh: "", messageEn: "")
    }
    func shutdown() {}
}

// MARK: - 1. Unified AIEcosystemCatalog & Rust Cargo Toolchain Expansion

@Test("AIEcosystemCatalog covers 45+ AI desktop apps, standalone CLIs, and Cargo crates.io version parsers")
func ecosystemCatalogAndCargoParsers() {
    #expect(AIEcosystemCatalog.desktopApps.count >= 45)
    #expect(AIEcosystemCatalog.matchDesktopApp(bundleID: "com.yetone.magpie", appFileName: "Magpie")?.displayName == "Magpie")
    #expect(AIEcosystemCatalog.matchDesktopApp(bundleID: "dev.zed.Zed", appFileName: "Zed")?.displayName == "Zed")
    #expect(AIEcosystemCatalog.matchDesktopApp(bundleID: "dev.warp.Warp-Stable", appFileName: "Warp")?.displayName == "Warp")
    #expect(AIEcosystemCatalog.matchDesktopApp(bundleID: "com.deepseek.chat", appFileName: "DeepSeek")?.displayName == "DeepSeek")
    #expect(AIEcosystemCatalog.matchDesktopApp(bundleID: "com.goodsnooze.MacWhisper", appFileName: "MacWhisper")?.displayName == "MacWhisper")
    #expect(AIEcosystemCatalog.matchDesktopApp(bundleID: "org.comfy.comfyui", appFileName: "ComfyUI")?.displayName == "ComfyUI")

    let standaloneBinaries = Set(AIEcosystemCatalog.standaloneCLIs.map(\.binary))
    #expect(standaloneBinaries.contains("claude"))
    #expect(standaloneBinaries.contains("codex"))
    #expect(standaloneBinaries.contains("opencode"))
    #expect(standaloneBinaries.contains("magpie"))
    #expect(standaloneBinaries.contains("mo")) // Mole CLI binary (`tw93/Mole`)

    let cargoList = """
    magpie v0.4.2:
        magpie
    ripgrep v14.1.1 (/Users/dev/src/rg):
        rg
    cargo-nextest v0.9.85:
        cargo-nextest
    """
    let parsedCrates = Dictionary(uniqueKeysWithValues: EnvironmentUpdateAlgorithms.parseCargoInstallList(cargoList))
    #expect(parsedCrates["magpie"] == "0.4.2")
    // Path-installed local dev crates (`(...)`) should not be overwritten from crates.io
    #expect(parsedCrates["ripgrep"] == nil)
    #expect(parsedCrates["cargo-nextest"] == "0.9.85")

    let cratesJSON = Data(#"{"crate":{"id":"magpie","max_stable_version":"0.5.0","newest_version":"0.5.1-beta.1"}}"#.utf8)
    #expect(EnvironmentUpdateAlgorithms.parseCratesIOLatestVersion(cratesJSON) == "0.5.0")
}

// MARK: - 2. MCP Process Graph, 17 Local AI Runtimes & OpenAI /v1/models Parsing

@Test("ProcessAndMCPAnalyzer collapses wrapper->worker MCP trees, attributes hosts, tracks ppid==1 orphans, and parses /v1/models")
func mcpProcessGraphAndMultiEngineRuntimes() {
    let t0 = Date(timeIntervalSince1970: 1_765_000_000)
    var orphanTracker: [Int32: Date] = [9001: t0.addingTimeInterval(-720)] // 12m old orphan

    let processes: [ProcessSnapshot] = [
        // Host AI IDE (Cursor PID 500)
        ProcessSnapshot(
            pid: 500, ppid: 1, name: "Cursor",
            command: "/Applications/Cursor.app/Contents/MacOS/Cursor",
            cpuPercent: 8.5, memoryPercent: 3.0, rssBytes: 900 * 1_048_576
        ),
        // Active MCP wrapper (`npx`) under Cursor -> worker (`node`) under wrapper: must collapse to 1 logical server!
        ProcessSnapshot(
            pid: 610, ppid: 500, name: "node",
            command: "/opt/homebrew/bin/node /opt/homebrew/bin/npx -y @upstash/context7-mcp@1.0.6",
            cpuPercent: 0.1, memoryPercent: 0.2, rssBytes: 45 * 1_048_576
        ),
        ProcessSnapshot(
            pid: 611, ppid: 610, name: "node",
            command: "/opt/homebrew/bin/node /Users/dev/.npm/_npx/abc/node_modules/@upstash/context7-mcp/dist/index.js",
            cpuPercent: 1.4, memoryPercent: 0.4, rssBytes: 110 * 1_048_576
        ),
        // Orphaned MCP server (`ppid == 1`, parent IDE already exited 12m ago)
        ProcessSnapshot(
            pid: 9001, ppid: 1, name: "node",
            command: "/opt/homebrew/bin/node /Users/dev/.npm/_npx/xyz/node_modules/@playwright/mcp/cli.js",
            cpuPercent: 0.0, memoryPercent: 0.8, rssBytes: 240 * 1_048_576
        ),
        // Local AI runtimes: Magpie gateway + MLX server
        ProcessSnapshot(
            pid: 700, ppid: 1, name: "magpie",
            command: "/Users/dev/.cargo/bin/magpie serve --port 3425",
            cpuPercent: 2.2, memoryPercent: 0.3, rssBytes: 55 * 1_048_576
        ),
        ProcessSnapshot(
            pid: 710, ppid: 1, name: "python3.12",
            command: "/opt/homebrew/bin/python3.12 -m mlx_lm.server --model mlx-community/Qwen2.5-14B",
            cpuPercent: 42.0, memoryPercent: 25.0, rssBytes: 9_200 * 1_048_576
        ),
    ]

    let topo = ProcessAndMCPAnalyzer.analyzeMCPTopology(
        processes: processes,
        orphanFirstSeenByPID: &orphanTracker,
        now: t0
    )
    #expect(topo.activeCount == 1)
    #expect(topo.orphanCount == 1)
    let activeMCP = topo.servers.first { !$0.isOrphan }
    #expect(activeMCP?.serverName == "context7-mcp")
    #expect(activeMCP?.hostAppName == "Cursor")
    #expect(activeMCP?.processCount == 2)
    #expect(activeMCP?.rssBytes == (45 + 110) * 1_048_576)

    let orphanMCP = topo.servers.first { $0.isOrphan }
    #expect(orphanMCP?.pid == 9001)
    #expect(orphanMCP?.serverName == "playwright-mcp")
    #expect(orphanMCP?.orphanDurationSeconds == 720)

    // Verify `/v1/models` filters out unloaded LM Studio catalog models while keeping loaded models
    let openAIJSON = Data("""
    {
      "data": [
        {"id": "qwen2.5-coder-14b-instruct", "state": "loaded", "size": 9126805504},
        {"id": "llama-3.2-70b-instruct", "state": "not-loaded", "size": 42000000000}
      ]
    }
    """.utf8)
    let models = ProcessAndMCPAnalyzer.parseOpenAIModelsResponse(openAIJSON)
    #expect(models.count == 1)
    #expect(models.first?.name == "qwen2.5-coder-14b-instruct")

    let runtimes = TelemetryAlgorithms.detectLocalAIRuntimes(
        from: processes,
        extraModelsByRuntimeID: ["mlx-server": models]
    )
    let runtimeIDs = Set(runtimes.map { $0.id })
    #expect(runtimeIDs.contains("magpie"))
    #expect(runtimeIDs.contains("mlx-server"))
    #expect(runtimes.first { $0.id == "mlx-server" }?.loadedModels.first?.name == "qwen2.5-coder-14b-instruct")

    // Verify Apple Silicon Unified Memory model-tier advisor
    let tier36 = TelemetryAlgorithms.recommendedLocalModelTier(totalMemoryBytes: 36 * 1_073_741_824, locale: .zhHans)
    #expect(tier36.contains("32B"))
}

// MARK: - 3. Zero-Secret LocalDoctorProbe, Causal Insights & 4-Layer UI Rules

@Test("LocalDoctorProbe detects dead proxy/gateway, broken MCP binary, syntax corruption, and CLI shadowing without leaking secrets")
func localDoctorAndCausalInsightEngine() throws {
    let fakeHome = try makeAutopilotTempDir("doctor")
    defer { try? FileManager.default.removeItem(at: fakeHome) }
    let fm = FileManager.default

    // 1. Create two `claude` executables in separate PATH dirs to trigger CLI shadowing detection
    let binA = fakeHome.appendingPathComponent("binA", isDirectory: true)
    let binB = fakeHome.appendingPathComponent("binB", isDirectory: true)
    try fm.createDirectory(at: binA, withIntermediateDirectories: true)
    try fm.createDirectory(at: binB, withIntermediateDirectories: true)
    for dir in [binA, binB] {
        let exe = dir.appendingPathComponent("claude")
        try Data("#!/bin/sh\necho 1.0\n".utf8).write(to: exe)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: exe.path)
    }

    // 2. Claude Code config with a secret key (MUST NEVER LEAK), a dead local Magpie gateway `:3425`, and a broken MCP binary
    let secretSentinel = "sk-ant-SUPER-SECRET-NEVER-READ-998877"
    let claudeDir = fakeHome.appendingPathComponent(".claude", isDirectory: true)
    try fm.createDirectory(at: claudeDir, withIntermediateDirectories: true)
    let claudeSettings = """
    {
      "env": {
        "ANTHROPIC_AUTH_TOKEN": "\(secretSentinel)",
        "ANTHROPIC_BASE_URL": "http://127.0.0.1:3425"
      },
      "mcpServers": {
        "ghost-server": {
          "command": "/nonexistent/path/to/ghost-mcp",
          "args": ["--stdio"]
        }
      }
    }
    """
    try Data(claudeSettings.utf8).write(to: claudeDir.appendingPathComponent("settings.json"))

    // 3. Corrupted Cursor MCP JSON file
    let cursorDir = fakeHome.appendingPathComponent(".cursor", isDirectory: true)
    try fm.createDirectory(at: cursorDir, withIntermediateDirectories: true)
    try Data("{ invalid json trailing comma,,, ".utf8).write(to: cursorDir.appendingPathComponent("mcp.json"))

    let proxy = ProxySnapshot(
        enabled: true,
        kind: "HTTP",
        host: "127.0.0.1:17890",
        isTunnel: false
    )

    let doc = LocalDoctorProbe.inspect(
        homeDirectory: fakeHome,
        proxy: proxy,
        hasActiveLocalAIRuntime: true,
        environment: [
            "HTTP_PROXY": "http://127.0.0.1:17890",
            "NO_PROXY": "corp.internal",
        ],
        searchDirectories: [binA.path, binB.path],
        portChecker: { _ in false } // Both :17890 proxy and :3425 Magpie are offline
    )

    #expect(doc.systemProxyPortDead == true)
    #expect(doc.systemProxyPort == 17890)
    #expect(doc.deadLocalGateways.contains { $0.port == 3425 && $0.gatewayName == "Magpie" })
    #expect(doc.corruptedConfigFiles.contains { $0.agentName == "Cursor" })
    #expect(doc.brokenMCPCommands.contains { $0.serverName == "ghost-server" })
    #expect(doc.noProxyLoopbackHijack == true)
    #expect(doc.shadowedCLIs.contains { $0.binary == "claude" })

    // Build high-pressure snapshot with idle Ollama VRAM + orphan MCP to verify causal synthesis & UI rendering
    let snap = MacSystemSnapshot(
        timestamp: Date(timeIntervalSince1970: 1_765_000_100),
        hardware: HardwareSnapshot(chipName: "Apple M3 Max", osVersion: "macOS 15.3", uptimeSeconds: 7200),
        cpu: CPUSnapshot(usagePercent: 18, load1: 2.1, load5: 1.9, load15: 1.7, logicalCores: 14, thermalState: .nominal),
        memory: MemorySnapshot(
            usedBytes: 33 * 1_073_741_824,
            totalBytes: 36 * 1_073_741_824,
            usedFraction: 0.92,
            appBytes: 18 * 1_073_741_824,
            wiredBytes: 10 * 1_073_741_824,
            compressedBytes: 5 * 1_073_741_824,
            cachedBytes: 1 * 1_073_741_824,
            swapUsedBytes: 2 * 1_073_741_824,
            pressureLabel: "偏高",
            pressureLevel: 2
        ),
        gpu: GPUSnapshot(
            modelName: "Apple M3 Max",
            deviceUtilization: 4,
            rendererUtilization: 2,
            tilerUtilization: 1,
            inUseMemoryBytes: 8 * 1_073_741_824,
            allocatedMemoryBytes: 9 * 1_073_741_824
        ),
        network: NetworkSnapshot(
            interfaceName: "en0",
            interfaceDisplayName: "Wi-Fi",
            ipAddress: "192.168.1.10",
            rxBytesPerSec: 12_000,
            txBytesPerSec: 4_000,
            proxy: proxy
        ),
        disks: [DiskSnapshot(
            name: "Macintosh HD",
            mountPath: "/",
            totalBytes: 1_000_000_000_000,
            availableBytes: 350_000_000_000,
            purgeableBytes: 10_000_000_000,
            isExternal: false,
            smartStatus: .verified
        )],
        bluetoothDevices: [],
        topProcesses: [],
        localAIRuntimes: [
            LocalAIRuntimeSnapshot(
                id: "ollama",
                name: "Ollama",
                symbol: "cpu",
                port: 11434,
                rssBytes: 8 * 1_073_741_824,
                cpuPercent: 0.1,
                loadedModels: [LocalAIModelSnapshot(name: "qwen2.5:14b", sizeBytes: 9 * 1_073_741_824, vramBytes: 9 * 1_073_741_824)],
                idleSeconds: 900,
                supportsModelUnload: true
            ),
        ],
        mcpTopology: MCPTopologySnapshot(servers: [
            MCPServerInstanceSnapshot(pid: 9001, serverName: "playwright-mcp", hostAppName: nil, rssBytes: 220 * 1_048_576, isOrphan: true, orphanDurationSeconds: 800),
            MCPServerInstanceSnapshot(pid: 9002, serverName: "context7-mcp", hostAppName: "Cursor", rssBytes: 85 * 1_048_576, isOrphan: false),
        ]),
        doctor: doc
    )

    let insights = EnvironmentInsightEngine.synthesizeInsights(snapshot: snap, locale: .zhHans)
    #expect(insights.contains { $0.id == "insight-dead-proxy" })
    #expect(insights.contains { $0.id == "insight-mem-idle-vram" && $0.actionID == "unload-ollama-models" })

    let page = MacMonitorPresenter.pageDocument(
        snapshot: snap,
        options: MonitorOptions(),
        hostCapabilities: .v280,
        locale: .zhHans
    )
    let pageJSON = String(decoding: try JSONSerialization.data(withJSONObject: page), as: UTF8.self)
    // Strict zero-secret guarantee: secret token must NEVER appear anywhere in serialized output!
    #expect(!pageJSON.contains(secretSentinel))

    let blocks = try #require(page["blocks"] as? [[String: Any]])
    // Strict v2.8.1 Principle 4: zero standalone floating `actions` blocks on main page
    #expect(blocks.filter { ($0["type"] as? String) == "actions" }.isEmpty)

    // Coherent polarity on `m-net` when proxy is dead (`tone == "critical"` + `badgeTone == "critical"`)
    let metrics = try #require(blocks.first { ($0["id"] as? String) == "page-metrics" })
    let items = try #require(metrics["items"] as? [[String: Any]])
    let netCard = try #require(items.first { ($0["id"] as? String) == "m-net" })
    #expect(netCard["badge"] as? String == "代理离线")
    #expect(netCard["tone"] as? String == "critical")
    #expect(netCard["badgeTone"] as? String == "critical")

    // Layer 3 `page-local-ai` includes Ollama `[释放显存]`, active MCP row, and orphan MCP `[回收]`
    let localAI = try #require(blocks.first { ($0["id"] as? String) == "page-local-ai" })
    let aiRows = try #require(localAI["rows"] as? [[String: Any]])
    let ollamaRow = try #require(aiRows.first { ($0["id"] as? String) == "local-ai-ollama" })
    #expect((ollamaRow["action"] as? [String: Any])?["id"] as? String == "unload-ollama-models")
    #expect(aiRows.contains { ($0["id"] as? String) == "local-ai-mcp-active" })
    let orphanRow = try #require(aiRows.first { ($0["id"] as? String) == "local-ai-mcp-orphans" })
    #expect((orphanRow["action"] as? [String: Any])?["id"] as? String == "reclaim-orphan-mcp")
}

// MARK: - 4. Multi-Version IDE Extensions, Per-Model Ollama, Duplicate Models, Mole Scanners & Whitelist

@Test("Expanded hygiene cleans stale AI IDE extension versions, parses Ollama manifests, flags duplicate models, runs Mole scanners safely, and persists whitelist")
func expandedHygieneStorageAndWhitelist() throws {
    let fakeHome = try makeAutopilotTempDir("hygiene")
    defer { try? FileManager.default.removeItem(at: fakeHome) }
    let now = Date(timeIntervalSince1970: 1_765_000_000)
    let tenDaysAgo = now.addingTimeInterval(-10 * 86_400)
    let fortyDaysAgo = now.addingTimeInterval(-40 * 86_400)
    let tenMinsAgo = now.addingTimeInterval(-600)

    // A. Multi-version AI IDE extensions in `~/.cursor/extensions`:
    let extRoot = fakeHome.appendingPathComponent(".cursor/extensions", isDirectory: true)
    try writeSizedFile(extRoot.appendingPathComponent("anysphere.cursorpyright-1.0.7/package.json"), sizeBytes: 40_000, modifiedAt: tenDaysAgo)
    try writeSizedFile(extRoot.appendingPathComponent("anysphere.cursorpyright-1.0.8/package.json"), sizeBytes: 40_000, modifiedAt: tenDaysAgo)
    try writeSizedFile(extRoot.appendingPathComponent("anysphere.cursorpyright-1.0.9/package.json"), sizeBytes: 40_000, modifiedAt: tenDaysAgo)
    let extManifest = #"[{"identifier":{"id":"anysphere.cursorpyright"},"version":"1.0.8","relativeLocation":"anysphere.cursorpyright-1.0.8"}]"#
    try Data(extManifest.utf8).write(to: extRoot.appendingPathComponent("extensions.json"))

    let planWhileRunning = SafeDirectorySweeper.planAIToolArtifactsCleanup(
        homeDirectory: fakeHome,
        now: now,
        runningBundleIDs: ["com.todesktop.230313mzl4w4u92"]
    )
    #expect(planWhileRunning.targets.isEmpty)

    let planClosed = SafeDirectorySweeper.planAIToolArtifactsCleanup(
        homeDirectory: fakeHome,
        now: now,
        runningBundleIDs: []
    )
    let targetNames = Set(planClosed.targets.map { $0.url.lastPathComponent })
    #expect(targetNames.contains("anysphere.cursorpyright-1.0.7"))
    #expect(!targetNames.contains("anysphere.cursorpyright-1.0.8"))
    #expect(!targetNames.contains("anysphere.cursorpyright-1.0.9"))

    // B. Per-Model Ollama Manifest + Cross-Store HuggingFace Duplicate Model Detection
    let blobDigest = "sha256:1111222233334444"
    let blobFile = fakeHome.appendingPathComponent(".ollama/models/blobs/sha256-1111222233334444")
    try writeSizedFile(blobFile, sizeBytes: 300_000, modifiedAt: tenDaysAgo)
    let manifestFile = fakeHome.appendingPathComponent(".ollama/models/manifests/registry.ollama.ai/library/qwen2.5-coder/7b")
    try FileManager.default.createDirectory(at: manifestFile.deletingLastPathComponent(), withIntermediateDirectories: true)
    let manifestJSON = """
    {"schemaVersion":2,"config":{"digest":"\(blobDigest)","size":1024},"layers":[{"digest":"\(blobDigest)","size":300000}]}
    """
    try Data(manifestJSON.utf8).write(to: manifestFile)

    let hfDupFile = fakeHome.appendingPathComponent(".cache/huggingface/hub/models--Qwen--Qwen2.5-Coder-7B-Instruct-GGUF/blobs/weight.bin")
    try writeSizedFile(hfDupFile, sizeBytes: 320_000, modifiedAt: tenDaysAgo)

    // C. Claude Code sessions (`~/.claude/projects`): 1 old file + 1 active (<1h) file
    let oldSession = fakeHome.appendingPathComponent(".claude/projects/projA/old.jsonl")
    let activeSession = fakeHome.appendingPathComponent(".claude/projects/projA/active.jsonl")
    try writeSizedFile(oldSession, sizeBytes: 80_000, modifiedAt: tenDaysAgo)
    try writeSizedFile(activeSession, sizeBytes: 80_000, modifiedAt: tenMinsAgo)

    // D. Stale AI installer in non-TCC `~/Library/Caches/Homebrew/downloads` (>= 7d) + verify TCC `~/Downloads` is NEVER scanned
    let staleDMG = fakeHome.appendingPathComponent("Library/Caches/Homebrew/downloads/abc123--Cursor-darwin-arm64-0.48.dmg")
    try writeSizedFile(staleDMG, sizeBytes: 90_000, modifiedAt: tenDaysAgo)
    let tccDownloadsDMG = fakeHome.appendingPathComponent("Downloads/Cursor-tcc-must-never-touch.dmg")
    try writeSizedFile(tccDownloadsDMG, sizeBytes: 90_000, modifiedAt: tenDaysAgo)

    // E. Cold project (`>= 30d` untouched) vs active project (`< 30d`)
    let coldProj = fakeHome.appendingPathComponent("Projects/old-agent", isDirectory: true)
    try writeSizedFile(coldProj.appendingPathComponent("package.json"), sizeBytes: 200, modifiedAt: fortyDaysAgo)
    try writeSizedFile(coldProj.appendingPathComponent("node_modules/pkg/index.js"), sizeBytes: 90 * 1_048_576, modifiedAt: fortyDaysAgo)
    try FileManager.default.setAttributes([.modificationDate: fortyDaysAgo], ofItemAtPath: coldProj.path)

    let hotProj = fakeHome.appendingPathComponent("Projects/active-agent", isDirectory: true)
    try writeSizedFile(hotProj.appendingPathComponent("package.json"), sizeBytes: 200, modifiedAt: tenMinsAgo)
    try writeSizedFile(hotProj.appendingPathComponent("node_modules/pkg/index.js"), sizeBytes: 90 * 1_048_576, modifiedAt: fortyDaysAgo)

    let scanned = AIStorageScanner.scan(
        homeDirectory: fakeHome,
        now: now,
        minItemBytes: 50_000,
        minModelBytes: 100_000
    )

    let ollamaItem = try #require(scanned.first { $0.id == "ollama-model-qwen2.5-coder:7b" })
    #expect(!scanned.contains { $0.id == "ollama-models-store" })
    #expect(ollamaItem.isDuplicateModel == true)
    let hfItem = try #require(scanned.first { $0.id.hasPrefix("hf-model-") })
    #expect(hfItem.isDuplicateModel == true)

    final class TagBox: @unchecked Sendable { var removedTag: String? }
    let tagBox = TagBox()
    let ollamaClean = AIStorageScanner.executeClean(
        item: ollamaItem,
        homeDirectory: fakeHome,
        retention: .all,
        deleteMode: .permanent,
        now: now,
        runningBundleIDs: [],
        ollamaModelRemover: { tag in tagBox.removedTag = tag; return true }
    )
    #expect(ollamaClean.succeeded == true)
    #expect(tagBox.removedTag == "qwen2.5-coder:7b")

    let claudeItem = try #require(scanned.first { $0.id == "claude-code-sessions" })
    _ = AIStorageScanner.executeClean(
        item: claudeItem,
        homeDirectory: fakeHome,
        retention: .all,
        deleteMode: .trash,
        now: now,
        runningBundleIDs: [],
        trashHandler: { url in
            try FileManager.default.removeItem(at: url)
        }
    )
    #expect(FileManager.default.fileExists(atPath: activeSession.path) == true)
    #expect(FileManager.default.fileExists(atPath: oldSession.path) == false)

    let dmgItem = try #require(scanned.first { $0.category == .staleInstaller })
    #expect(!scanned.contains { $0.rootPath.contains("tcc-must-never-touch") })
    let dmgClean = AIStorageScanner.executeClean(
        item: dmgItem,
        homeDirectory: fakeHome,
        retention: .all,
        deleteMode: .permanent,
        now: now,
        runningBundleIDs: []
    )
    #expect(dmgClean.succeeded == true)
    #expect(FileManager.default.fileExists(atPath: staleDMG.path) == false)

    let coldItems = scanned.filter { $0.category == .coldProjectArtifact }
    #expect(coldItems.count == 1)
    #expect(coldItems.first?.titleZh.contains("old-agent") == true)

    // F. Uninstalled app orphan false-positive protection when shared CLI binary (`cursor-agent`) exists!
    try writeSizedFile(fakeHome.appendingPathComponent("Library/Application Support/Cursor/blob.bin"), sizeBytes: 90_000, modifiedAt: tenDaysAgo)
    try FileManager.default.setAttributes([.modificationDate: tenDaysAgo], ofItemAtPath: fakeHome.appendingPathComponent("Library/Application Support/Cursor").path)
    let cliDir = fakeHome.appendingPathComponent("mock-bin", isDirectory: true)
    try FileManager.default.createDirectory(at: cliDir, withIntermediateDirectories: true)
    let cursorCLI = cliDir.appendingPathComponent("cursor-agent")
    try Data("#!/bin/sh\n".utf8).write(to: cursorCLI)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: cursorCLI.path)

    let protectedOrphans = AIStorageScanner.scanUninstalledAppOrphans(
        homeDirectory: fakeHome,
        now: now,
        minItemBytes: 50_000,
        includeSystemAppRoots: false,
        cliSearchDirectories: [cliDir.path],
        activeBundleIDsOverride: [],
        isCancelled: nil
    )
    #expect(!protectedOrphans.contains { $0.owningAppName == "Cursor" })

    try FileManager.default.removeItem(at: cursorCLI)
    let detectedOrphans = AIStorageScanner.scanUninstalledAppOrphans(
        homeDirectory: fakeHome,
        now: now,
        minItemBytes: 50_000,
        includeSystemAppRoots: false,
        cliSearchDirectories: [cliDir.path],
        activeBundleIDsOverride: [],
        isCancelled: nil
    )
    #expect(detectedOrphans.contains { $0.owningAppName == "Cursor" })

    // G. Persistent Whitelist (`IgnoredItemsStore`)
    let dataDir = fakeHome.appendingPathComponent("plugin-data", isDirectory: true)
    let store1 = IgnoredItemsStore()
    store1.configureDataDirectory(dataDir.path)
    store1.ignore(hfItem.id)
    #expect(store1.ignoredIDs().contains(hfItem.id))

    let store2 = IgnoredItemsStore()
    store2.configureDataDirectory(dataDir.path)
    #expect(store2.ignoredIDs().contains(hfItem.id))
    store2.resetAll()
    #expect(store2.ignoredIDs().isEmpty)
}

// MARK: - 5. Phase 4 Autopilot Loop, Instant-Load Inventory & Deferred-Quit Silent Upgrades

@Test("Instant-load inventory persists across restarts, deferred apps auto-upgrade on quit, and AutopilotCoordinator manages Smart Keep-Awake & idle hygiene")
func autopilotAndInstantToolchainInventory() throws {
    let tempDir = try makeAutopilotTempDir("autopilot")
    defer { try? FileManager.default.removeItem(at: tempDir) }
    let dataDir = tempDir.appendingPathComponent("data", isDirectory: true)
    let fakeHome = tempDir.appendingPathComponent("home", isDirectory: true)
    try FileManager.default.createDirectory(at: dataDir, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: fakeHome, withIntermediateDirectories: true)

    final class MockEnvScanner: EnvironmentScanning, @unchecked Sendable {
        var items: [EnvironmentSoftwareItem]
        init(items: [EnvironmentSoftwareItem]) { self.items = items }
        func scanEnvironment(onProgress: @escaping @Sendable (Double, String) -> Void) -> [EnvironmentSoftwareItem] { items }
    }
    final class MockEnvUpdater: EnvironmentItemUpdating, @unchecked Sendable {
        var runningIDs: Set<String> = ["com.todesktop.230313mzl4w4u92"]
        func update(item: EnvironmentSoftwareItem, silent: Bool) -> AtomicAppBundleInstaller.InstallResult {
            if let bid = item.bundleIdentifier, runningIDs.contains(bid) {
                return .deferredRunning
            }
            return .installed
        }
        func verifyInstalledVersion(for item: EnvironmentSoftwareItem) -> String? { item.latestVersion }
    }

    let cursorItem = EnvironmentSoftwareItem(
        id: "app-cursor",
        name: "Cursor",
        kind: .aiApp,
        sourceLabel: "AI App",
        installedVersion: "0.47.0",
        latestVersion: "0.48.0",
        bundleIdentifier: "com.todesktop.230313mzl4w4u92",
        updateSource: .homebrewCask(token: "cursor"),
        status: .updateAvailable,
        isRunning: true,
        silentAutoUpdateEligible: true
    )
    let mockScanner = MockEnvScanner(items: [cursorItem])
    let mockUpdater = MockEnvUpdater()
    let coord1 = EnvironmentUpdateCoordinator(scanner: mockScanner, itemUpdater: mockUpdater, minStepDurationSeconds: 0)
    coord1.configureDataDirectory(dataDir.path)

    let checkDone = DispatchSemaphore(value: 0)
    _ = coord1.triggerCheck(
        silentAutoUpdateAfterCheck: true,
        onStateChange: { _ in },
        onSilentCompleted: { _ in checkDone.signal() }
    )
    #expect(checkDone.wait(timeout: .now() + 3.0) == .success)
    #expect(coord1.currentState().items.first?.status == .deferredRunning)

    // Fresh coordinator instance loads cached inventory in 0ms on startup!
    let coord2 = EnvironmentUpdateCoordinator(scanner: mockScanner, itemUpdater: mockUpdater, minStepDurationSeconds: 0)
    coord2.configureDataDirectory(dataDir.path)
    #expect(coord2.currentState().items.count == 1)
    #expect(coord2.currentState().items.first?.name == "Cursor")

    // User quits Cursor -> `retryDeferredSilentUpdatesIfExited` upgrades it automatically!
    mockUpdater.runningIDs.removeAll()
    let retryDone = DispatchSemaphore(value: 0)
    let startedRetry = coord2.retryDeferredSilentUpdatesIfExited(
        activeBundleIDs: [],
        onStateChange: { _ in },
        onCompleted: { _ in retryDone.signal() }
    )
    #expect(startedRetry == true)
    #expect(retryDone.wait(timeout: .now() + 3.0) == .success)
    #expect(coord2.currentState().items.first?.status == .updated)
    #expect(coord2.currentState().items.first?.installedVersion == "0.48.0")

    // 2. AutopilotCoordinator: Smart Keep-Awake (2-tick activate, 3-tick release) + Idle Auto-Hygiene
    let staleNPX = fakeHome.appendingPathComponent(".npm/_npx/deadbeef/index.js")
    let tenDaysAgo = Date.now.addingTimeInterval(-10 * 86_400)
    try writeSizedFile(staleNPX, sizeBytes: 120_000, modifiedAt: tenDaysAgo)
    try FileManager.default.setAttributes([.modificationDate: tenDaysAgo], ofItemAtPath: staleNPX.deletingLastPathComponent().path)

    let bundles = MutableBundleProvider([])
    let spyPower = SpyDisplayPower()
    let autopilot = AutopilotCoordinator(
        homeDirectory: fakeHome,
        runningAppsProvider: bundles,
        orphanReclaimer: { _, _ in (1, 150 * 1_048_576) },
        minAutoHygieneBytes: 50_000,
        autoHygieneIntervalSeconds: 60,
        orphanMinAgeSeconds: 600
    )
    autopilot.configureDataDirectory(dataDir.path)

    func makeSnap(inferenceCPU: Double, sysCPU: Double) -> MacSystemSnapshot {
        MacSystemSnapshot(
            timestamp: .now,
            cpu: CPUSnapshot(usagePercent: sysCPU, load1: 1, load5: 1, load15: 1, logicalCores: 12, thermalState: .nominal),
            memory: MemorySnapshot(usedBytes: 8_000_000_000, totalBytes: 16_000_000_000, usedFraction: 0.5, pressureLabel: "正常", pressureLevel: 1),
            gpu: GPUSnapshot(modelName: "Apple M3", deviceUtilization: 10, rendererUtilization: nil, tilerUtilization: nil, inUseMemoryBytes: nil, allocatedMemoryBytes: nil),
            network: NetworkSnapshot(interfaceName: "en0", interfaceDisplayName: "Wi-Fi", ipAddress: "10.0.0.2", rxBytesPerSec: 0, txBytesPerSec: 0),
            disks: [],
            power: PowerSnapshot(
                hasBattery: true,
                batteryPercent: 90,
                isCharging: true,
                isPluggedIn: true,
                timeRemainingMinutes: nil,
                cycleCount: nil,
                healthPercent: 98,
                condition: "正常",
                batteryTempCelsius: nil,
                adapterWatts: 70,
                systemPowerWatts: 18,
                batteryPowerWatts: nil
            ),
            bluetoothDevices: [],
            topProcesses: [],
            localAIRuntimes: inferenceCPU > 0 ? [
                LocalAIRuntimeSnapshot(id: "ollama", name: "Ollama", symbol: "cpu", rssBytes: 4_000_000_000, cpuPercent: inferenceCPU),
            ] : []
        )
    }

    autopilot.evaluateWorkloadKeepAwake(snapshot: makeSnap(inferenceCPU: 60, sysCPU: 50), autopilotEnabled: true, displayPower: spyPower)
    #expect(spyPower.currentState(now: .now).autoKeepAwakeActive == false)
    autopilot.evaluateWorkloadKeepAwake(snapshot: makeSnap(inferenceCPU: 60, sysCPU: 50), autopilotEnabled: true, displayPower: spyPower)
    #expect(spyPower.currentState(now: .now).autoKeepAwakeActive == true)

    autopilot.evaluateWorkloadKeepAwake(snapshot: makeSnap(inferenceCPU: 0, sysCPU: 5), autopilotEnabled: true, displayPower: spyPower)
    autopilot.evaluateWorkloadKeepAwake(snapshot: makeSnap(inferenceCPU: 0, sysCPU: 5), autopilotEnabled: true, displayPower: spyPower)
    #expect(spyPower.currentState(now: .now).autoKeepAwakeActive == true)
    autopilot.evaluateWorkloadKeepAwake(snapshot: makeSnap(inferenceCPU: 0, sysCPU: 5), autopilotEnabled: true, displayPower: spyPower)
    #expect(spyPower.currentState(now: .now).autoKeepAwakeActive == false)

    let hygieneDone = DispatchSemaphore(value: 0)
    autopilot.runIdleAutoHygieneIfEligible(
        snapshot: makeSnap(inferenceCPU: 0, sysCPU: 8),
        autopilotEnabled: true,
        optimizerBusy: false
    ) { _, _ in
        hygieneDone.signal()
    }
    #expect(hygieneDone.wait(timeout: .now() + 3.0) == .success)
    #expect(FileManager.default.fileExists(atPath: staleNPX.path) == false)
    #expect(autopilot.currentState().autoCleanRuns == 1)
    #expect(autopilot.currentState().autoReclaimedBytes >= 100_000)

    // Regression test for clean/below-threshold idle hygiene probe (when combinedBytes < minAutoHygieneBytes):
    // must NEVER re-enter `AutopilotCoordinator.lock` or block subsequent `currentState()` / `page.render` calls!
    let cleanHome = tempDir.appendingPathComponent("clean-home", isDirectory: true)
    try FileManager.default.createDirectory(at: cleanHome, withIntermediateDirectories: true)
    let cleanAutopilot = AutopilotCoordinator(
        homeDirectory: cleanHome,
        runningAppsProvider: bundles,
        minAutoHygieneBytes: 256 * 1_048_576,
        autoHygieneIntervalSeconds: 60
    )
    cleanAutopilot.configureDataDirectory(dataDir.path.appending("-clean"))
    cleanAutopilot.runIdleAutoHygieneIfEligible(
        snapshot: makeSnap(inferenceCPU: 0, sysCPU: 5),
        autopilotEnabled: true,
        optimizerBusy: false
    ) { _, _ in }
    // Wait briefly for async below-threshold probe to finish, then verify `currentState()` returns immediately with updated `lastAutoCleanAt`
    var recordedProbeTimestamp = false
    for _ in 0..<30 {
        if cleanAutopilot.currentState().lastAutoCleanAt != nil {
            recordedProbeTimestamp = true
            break
        }
        Thread.sleep(forTimeInterval: 0.02)
    }
    #expect(recordedProbeTimestamp == true)
    #expect(cleanAutopilot.currentState().autoCleanRuns == 0)
}

@Test("LocalDoctorProbe ignores disabled TOML/JSON MCPs, resolves Codex computer-use relative paths, parses multi-line TOML & JSONC, and skips inactive provider profiles")
func localDoctorZeroFalsePositivesOnRealWorldConfigs() throws {
    let fakeHome = try makeAutopilotTempDir("doctor-no-fp")
    defer { try? FileManager.default.removeItem(at: fakeHome) }
    let fm = FileManager.default

    let binDir = fakeHome.appendingPathComponent("bin", isDirectory: true)
    try fm.createDirectory(at: binDir, withIntermediateDirectories: true)
    let npxExe = binDir.appendingPathComponent("npx")
    try Data("#!/bin/sh\nexit 0\n".utf8).write(to: npxExe)
    try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: npxExe.path)

    // 1. Real-world Codex `~/.codex/config.toml`:
    //    - `computer-use` with relative path `./Codex Computer Use.app/...` and `enabled = false` AFTER `command`
    //    - `computer-use-active` with relative path `./Codex Computer Use.app/...` and `enabled = true`, binary living in `~/.codex/computer-use-active/`
    //    - multi-line `args = [\n ... \n]`, multi-line `"""..."""` developer_instructions, quoted project keys, `.env` sub-table
    //    - inactive `[model_providers.ollama]` (`127.0.0.1:11434`) while `model_provider = "openai"`
    //    - on-demand HTTP MCP `figma` (`http://127.0.0.1:3845/mcp`) when Figma is closed
    let codexDir = fakeHome.appendingPathComponent(".codex", isDirectory: true)
    let activeAppBinDir = codexDir
        .appendingPathComponent("computer-use-active/Codex Computer Use.app/Contents/SharedSupport/SkyComputerUseClient.app/Contents/MacOS", isDirectory: true)
    try fm.createDirectory(at: activeAppBinDir, withIntermediateDirectories: true)
    let skyClient = activeAppBinDir.appendingPathComponent("SkyComputerUseClient")
    try Data("#!/bin/sh\nexit 0\n".utf8).write(to: skyClient)
    try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: skyClient.path)

    let codexTOML = """
    model = "gpt-5.4"
    model_provider = "openai"
    developer_instructions = \"\"\"
    Always run unit tests first.
    Keep changes focused.
    \"\"\"

    [projects."/Users/demo/Desktop/work/app=v2"]
    trust_level = "trusted"

    [model_providers.ollama]
    name = "Ollama"
    base_url = "http://127.0.0.1:11434/v1"

    [mcp_servers.computer-use]
    command = "./Codex Computer Use.app/Contents/SharedSupport/SkyComputerUseClient.app/Contents/MacOS/SkyComputerUseClient"
    enabled = false

    [mcp_servers.computer-use-active]
    command = "./Codex Computer Use.app/Contents/SharedSupport/SkyComputerUseClient.app/Contents/MacOS/SkyComputerUseClient"
    enabled = true

    [mcp_servers.playwright]
    command = "npx"
    args = [
      "-y",
      "@playwright/mcp@latest",
      "--headless",
    ]

    [mcp_servers.playwright.env]
    command = "/nonexistent/env/var/must/not/override/server/command"
    url = "http://127.0.0.1:19999"

    [mcp_servers.figma]
    url = "http://127.0.0.1:3845/mcp"
    """
    try Data(codexTOML.utf8).write(to: codexDir.appendingPathComponent("config.toml"))

    // 2. OpenCode `~/.config/opencode/opencode.json` with JSONC comments, trailing commas, direct `"mcp"` map, and `enabled: false`
    let openCodeDir = fakeHome.appendingPathComponent(".config/opencode", isDirectory: true)
    try fm.createDirectory(at: openCodeDir, withIntermediateDirectories: true)
    let openCodeJSONC = """
    {
      // OpenCode supports JSONC comments & trailing commas
      "$schema": "https://opencode.ai/config.json",
      "mcp": {
        "disabled-broken": {
          "type": "local",
          "command": ["/definitely/missing/binary"],
          "enabled": false,
        },
        "active-npx": {
          "type": "local",
          "command": ["npx", "-y", "some-mcp"],
          "enabled": true,
        },
      },
    }
    """
    try Data(openCodeJSONC.utf8).write(to: openCodeDir.appendingPathComponent("opencode.json"))

    // 3. Claude Code `~/.claude.json` with `disabledMcpServers` array, `${CLAUDE_PLUGIN_ROOT}` variable, and workspace-relative `.venv/bin/python`
    let claudeGlobalJSON = """
    {
      "disabledMcpServers": ["toggled-off-server"],
      "mcpServers": {
        "toggled-off-server": {
          "command": "/deleted/nvm/node/v18/bin/npx"
        },
        "plugin-templated": {
          "command": "${CLAUDE_PLUGIN_ROOT}/bin/mcp-helper"
        },
        "workspace-relative": {
          "command": ".venv/bin/python"
        }
      }
    }
    """
    try Data(claudeGlobalJSON.utf8).write(to: fakeHome.appendingPathComponent(".claude.json"))

    let proxyOff = ProxySnapshot(enabled: false, kind: "None", host: "", isTunnel: false)
    let doc = LocalDoctorProbe.inspect(
        homeDirectory: fakeHome,
        proxy: proxyOff,
        hasActiveLocalAIRuntime: false,
        environment: ["HTTP_PROXY": "http://127.0.0.1:7890"], // No active local AI runtime -> must NOT warn NO_PROXY
        searchDirectories: [binDir.path],
        portChecker: { _ in false }
    )

    #expect(doc.corruptedConfigFiles.isEmpty)
    #expect(doc.brokenMCPCommands.isEmpty)
    #expect(doc.deadLocalGateways.isEmpty)
    #expect(doc.noProxyLoopbackHijack == false)
    // Active MCPs: computer-use-active (1) + playwright (1) + figma (1) + active-npx (1) + plugin-templated (1) + workspace-relative (1) = 6
    #expect(doc.configuredMCPCount == 6)

    // Verify explicit `cwd` pointing to a directory where the relative binary is genuinely missing DOES report broken MCP
    let explicitBrokenTOML = """
    [mcp_servers.broken-explicit-cwd]
    command = "./missing-client"
    cwd = "\(codexDir.path)"
    enabled = true
    """
    try Data(explicitBrokenTOML.utf8).write(to: codexDir.appendingPathComponent("config.toml"))
    let docBroken = LocalDoctorProbe.inspect(
        homeDirectory: fakeHome,
        proxy: proxyOff,
        hasActiveLocalAIRuntime: false,
        environment: [:],
        searchDirectories: [binDir.path],
        portChecker: { _ in false }
    )
    #expect(docBroken.brokenMCPCommands.count == 1)
    #expect(docBroken.brokenMCPCommands.first?.serverName == "broken-explicit-cwd")
}

@Test("Session cleanup strictly honors last-activity across Codex SQLite/subagents/pinned, Claude memory & resumed companion dirs, MiniMax, OpenCode, and never defaults form to all")
func sessionCleanupHonorsLastActivityAndProtectsMultiFileResumedSessions() throws {
    let fakeHome = try makeAutopilotTempDir("session-last-activity")
    defer { try? FileManager.default.removeItem(at: fakeHome) }
    let fm = FileManager.default

    let now = Date(timeIntervalSince1970: 1_766_000_000)
    let twoDaysAgo = now.addingTimeInterval(-2.0 * 86_400.0)
    let twentyDaysAgo = now.addingTimeInterval(-20.0 * 86_400.0)
    let fortyFiveDaysAgo = now.addingTimeInterval(-45.0 * 86_400.0)

    func execSQL(_ dbURL: URL, _ sql: String) throws {
        var db: OpaquePointer?
        try #require(sqlite3_open(dbURL.path, &db) == SQLITE_OK)
        defer { sqlite3_close(db) }
        try #require(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK)
    }

    // 1. Codex `~/.codex/sessions/2026/10/25/...` (all sitting in a 45-day-old `YYYY/MM/DD` creation folder!):
    //    - `parentUUID`: file mtime = 2d ago (resumed!), spawned `childUUID` whose file mtime is still 20d ago
    //    - `dbTouchedUUID`: file mtime = 20d ago, BUT `state_5.sqlite` `updated_at` = 2d ago
    //    - `pinnedUUID`: file mtime = 45d ago, BUT `is_pinned = 1` in `state_5.sqlite`
    //    - `goalUUID`: file mtime = 45d ago, BUT `status = 'active'` in `goals_1.sqlite`
    //    - `trulyStaleUUID`: file mtime = 20d ago, no recent DB activity, unpinned -> ONLY item eligible for 7d cleanup!
    let parentUUID = "01a20000-0000-7000-8000-000000000001"
    let childUUID = "01a20000-0000-7000-8000-000000000002"
    let dbTouchedUUID = "01a20000-0000-7000-8000-000000000003"
    let pinnedUUID = "01a20000-0000-7000-8000-000000000004"
    let goalUUID = "01a20000-0000-7000-8000-000000000005"
    let trulyStaleUUID = "01a20000-0000-7000-8000-000000000006"

    let codexRoot = fakeHome.appendingPathComponent(".codex", isDirectory: true)
    let oldDateBucket = codexRoot.appendingPathComponent("sessions/2026/10/25", isDirectory: true)
    try fm.createDirectory(at: oldDateBucket, withIntermediateDirectories: true)

    func makeRollout(_ uuid: String, modifiedAt: Date) throws -> URL {
        let f = oldDateBucket.appendingPathComponent("rollout-2026-10-25T10-00-00-\(uuid).jsonl")
        try writeSizedFile(f, sizeBytes: 16_384, modifiedAt: modifiedAt)
        try fm.setAttributes([.creationDate: fortyFiveDaysAgo, .modificationDate: modifiedAt], ofItemAtPath: f.path)
        return f
    }

    let parentFile = try makeRollout(parentUUID, modifiedAt: twoDaysAgo)
    let childFile = try makeRollout(childUUID, modifiedAt: twentyDaysAgo)
    let dbTouchedFile = try makeRollout(dbTouchedUUID, modifiedAt: twentyDaysAgo)
    let pinnedFile = try makeRollout(pinnedUUID, modifiedAt: fortyFiveDaysAgo)
    let goalFile = try makeRollout(goalUUID, modifiedAt: fortyFiveDaysAgo)
    let staleFile = try makeRollout(trulyStaleUUID, modifiedAt: twentyDaysAgo)

    try execSQL(codexRoot.appendingPathComponent("state_5.sqlite"), """
        CREATE TABLE threads (
            id TEXT PRIMARY KEY,
            rollout_path TEXT NOT NULL,
            created_at INTEGER NOT NULL,
            updated_at INTEGER NOT NULL,
            recency_at INTEGER NOT NULL DEFAULT 0,
            is_pinned INTEGER NOT NULL DEFAULT 0
        );
        CREATE TABLE thread_spawn_edges (
            parent_thread_id TEXT NOT NULL,
            child_thread_id TEXT NOT NULL PRIMARY KEY,
            status TEXT NOT NULL
        );
        INSERT INTO threads VALUES ('\(parentUUID)', '\(parentFile.path)', \(Int(fortyFiveDaysAgo.timeIntervalSince1970)), \(Int(twoDaysAgo.timeIntervalSince1970)), 0, 0);
        INSERT INTO threads VALUES ('\(childUUID)', '\(childFile.path)', \(Int(fortyFiveDaysAgo.timeIntervalSince1970)), \(Int(twentyDaysAgo.timeIntervalSince1970)), 0, 0);
        INSERT INTO threads VALUES ('\(dbTouchedUUID)', '\(dbTouchedFile.path)', \(Int(fortyFiveDaysAgo.timeIntervalSince1970)), \(Int(twoDaysAgo.timeIntervalSince1970)), 0, 0);
        INSERT INTO threads VALUES ('\(pinnedUUID)', '\(pinnedFile.path)', \(Int(fortyFiveDaysAgo.timeIntervalSince1970)), \(Int(fortyFiveDaysAgo.timeIntervalSince1970)), 0, 1);
        INSERT INTO threads VALUES ('\(staleUUIDUpper(trulyStaleUUID))', '\(staleFile.path)', \(Int(fortyFiveDaysAgo.timeIntervalSince1970)), \(Int(twentyDaysAgo.timeIntervalSince1970)), 0, 0);
        INSERT INTO thread_spawn_edges VALUES ('\(parentUUID)', '\(childUUID)', 'complete');
    """)

    try execSQL(codexRoot.appendingPathComponent("goals_1.sqlite"), """
        CREATE TABLE thread_goals (
            thread_id TEXT PRIMARY KEY NOT NULL,
            status TEXT NOT NULL
        );
        INSERT INTO thread_goals VALUES ('\(goalUUID)', 'active');
    """)

    // 2. Claude Code `~/.claude/projects/demo/`:
    //    - `memory/MEMORY.md` (45d old) -> MUST NEVER BE COUNTED OR DELETED!
    //    - Resumed session `resumed.jsonl` (2d ago) + companion `resumed/subagents/early.txt` (20d ago) -> companion dir MUST NOT BE TORN!
    let claudeProj = fakeHome.appendingPathComponent(".claude/projects/-Users-demo", isDirectory: true)
    let claudeMemory = claudeProj.appendingPathComponent("memory/MEMORY.md")
    let claudeResumedJSONL = claudeProj.appendingPathComponent("1209c659-c89a-49ae-a3e8-040b0da92faa.jsonl")
    let claudeResumedSub = claudeProj.appendingPathComponent("1209c659-c89a-49ae-a3e8-040b0da92faa/subagents/early.txt")
    try writeSizedFile(claudeMemory, sizeBytes: 16_384, modifiedAt: fortyFiveDaysAgo)
    try writeSizedFile(claudeResumedJSONL, sizeBytes: 16_384, modifiedAt: twoDaysAgo)
    try writeSizedFile(claudeResumedSub, sizeBytes: 16_384, modifiedAt: twentyDaysAgo)

    // 3. MiniMax `~/.minimax/v2/sessions/2026/11/20/08-34-29-session_abc/`:
    //    `manifest.json` has creation mtime (20d ago), `messages.jsonl` has resumed mtime (2d ago) -> MUST KEEP BOTH!
    let mmSessionDir = fakeHome.appendingPathComponent(".minimax/v2/sessions/2026/11/20/08-34-29-session_abc", isDirectory: true)
    let mmManifest = mmSessionDir.appendingPathComponent("manifest.json")
    let mmMessages = mmSessionDir.appendingPathComponent("messages.jsonl")
    try writeSizedFile(mmManifest, sizeBytes: 16_384, modifiedAt: twentyDaysAgo)
    try writeSizedFile(mmMessages, sizeBytes: 16_384, modifiedAt: twoDaysAgo)

    // 4. OpenCode `~/.local/share/opencode/storage/`:
    //    `ses_active` has `msg_1.json` + `part_1.json` (20d ago) and `msg_2.json` (2d ago) -> MUST KEEP ALL OF `ses_active`!
    let ocRoot = fakeHome.appendingPathComponent(".local/share/opencode/storage", isDirectory: true)
    let ocSes = ocRoot.appendingPathComponent("session/proj/ses_active.json")
    let ocMsg1 = ocRoot.appendingPathComponent("message/ses_active/msg_1.json")
    let ocMsg2 = ocRoot.appendingPathComponent("message/ses_active/msg_2.json")
    let ocPart1 = ocRoot.appendingPathComponent("part/msg_1/part_1.json")
    try writeSizedFile(ocSes, sizeBytes: 8_192, modifiedAt: twentyDaysAgo)
    try writeSizedFile(ocMsg1, sizeBytes: 8_192, modifiedAt: twentyDaysAgo)
    try writeSizedFile(ocPart1, sizeBytes: 8_192, modifiedAt: twentyDaysAgo)
    try writeSizedFile(ocMsg2, sizeBytes: 8_192, modifiedAt: twoDaysAgo)

    // 5. Cold project check: root + package.json + node_modules are 45d old, BUT nested `src/deep/agent.ts` edited 2d ago -> NOT cold!
    let activeDeepProj = fakeHome.appendingPathComponent("Projects/deep-edited-agent", isDirectory: true)
    try writeSizedFile(activeDeepProj.appendingPathComponent("package.json"), sizeBytes: 256, modifiedAt: fortyFiveDaysAgo)
    try writeSizedFile(activeDeepProj.appendingPathComponent("node_modules/pkg/index.js"), sizeBytes: 90 * 1_048_576, modifiedAt: fortyFiveDaysAgo)
    try writeSizedFile(activeDeepProj.appendingPathComponent("src/deep/agent.ts"), sizeBytes: 512, modifiedAt: twoDaysAgo)
    try fm.setAttributes([.modificationDate: fortyFiveDaysAgo], ofItemAtPath: activeDeepProj.path)
    try fm.setAttributes([.modificationDate: fortyFiveDaysAgo], ofItemAtPath: activeDeepProj.appendingPathComponent("src").path)

    let scanned = AIStorageScanner.scan(homeDirectory: fakeHome, now: now, minItemBytes: 8_192, minModelBytes: 100_000)

    // Deep-edited project must NOT appear as a cold project artifact
    #expect(!scanned.contains { $0.category == .coldProjectArtifact })

    // Verify Codex scan: ONLY `trulyStaleUUID` (16_384 bytes, 20d ago) counts in `bytesOlderThan7Days`; `bytesOlderThan30Days` == 0 because pinned & goal threads are protected!
    let codexItem = try #require(scanned.first { $0.id == "codex-sessions" })
    #expect(codexItem.bytesOlderThan7Days == 16_384)
    #expect(codexItem.bytesOlderThan30Days == 0)

    // Execute 7-day cleanup on Codex, Claude, MiniMax, and OpenCode
    let trashDelete: @Sendable (URL) throws -> Void = { url in try FileManager.default.removeItem(at: url) }
    for id in ["codex-sessions", "claude-code-sessions", "minimax-sessions", "opencode-sessions"] {
        let item = try #require(scanned.first { $0.id == id })
        _ = AIStorageScanner.executeClean(
            item: item,
            homeDirectory: fakeHome,
            retention: .keep7Days,
            deleteMode: .trash,
            now: now,
            runningBundleIDs: [],
            trashHandler: trashDelete
        )
    }

    // Only `staleFile` was deleted; resumed parent, spawned child, DB-updated thread, pinned thread, and goal thread ALL survive!
    #expect(!fm.fileExists(atPath: staleFile.path))
    #expect(fm.fileExists(atPath: parentFile.path))
    #expect(fm.fileExists(atPath: childFile.path))
    #expect(fm.fileExists(atPath: dbTouchedFile.path))
    #expect(fm.fileExists(atPath: pinnedFile.path))
    #expect(fm.fileExists(atPath: goalFile.path))

    // Claude `memory/MEMORY.md` AND resumed session's 20-day-old companion `subagents/early.txt` BOTH survive!
    #expect(fm.fileExists(atPath: claudeMemory.path))
    #expect(fm.fileExists(atPath: claudeResumedJSONL.path))
    #expect(fm.fileExists(atPath: claudeResumedSub.path))

    // MiniMax resumed session's 20-day-old `manifest.json` survives intact alongside `messages.jsonl`!
    #expect(fm.fileExists(atPath: mmManifest.path))
    #expect(fm.fileExists(atPath: mmMessages.path))

    // OpenCode resumed session's 20-day-old `msg_1.json` and `part_1.json` survive intact!
    #expect(fm.fileExists(atPath: ocSes.path))
    #expect(fm.fileExists(atPath: ocMsg1.path))
    #expect(fm.fileExists(atPath: ocPart1.path))
    #expect(fm.fileExists(atPath: ocMsg2.path))

    // Even under explicit `retention: .all`, pinned Codex thread, active-goal Codex thread, and Claude `memory/MEMORY.md` NEVER get deleted!
    _ = AIStorageScanner.executeClean(
        item: codexItem,
        homeDirectory: fakeHome,
        retention: .all,
        deleteMode: .trash,
        now: now,
        runningBundleIDs: [],
        trashHandler: trashDelete
    )
    #expect(fm.fileExists(atPath: pinnedFile.path))
    #expect(fm.fileExists(atPath: goalFile.path))

    let claudeItem = try #require(scanned.first { $0.id == "claude-code-sessions" })
    _ = AIStorageScanner.executeClean(
        item: claudeItem,
        homeDirectory: fakeHome,
        retention: .all,
        deleteMode: .trash,
        now: now,
        runningBundleIDs: [],
        trashHandler: trashDelete
    )
    #expect(fm.fileExists(atPath: claudeMemory.path))

    // Verify form default retention NEVER auto-selects `"all"` even when `bytesOlderThan7Days == 0` and `bytesOlderThan30Days == 0`!
    let recentOnlyItem = try #require(scanned.first { $0.id == "minimax-sessions" })
    #expect(recentOnlyItem.bytesOlderThan7Days == 0)
    let formSpec = MacMonitorPresenter.aiStorageCleanupFormSpec(for: recentOnlyItem, locale: .zhHans)
    let fields = try #require(formSpec["fields"] as? [[String: Any]])
    let retentionField = try #require(fields.first { ($0["key"] as? String) == "retention" })
    #expect(retentionField["defaultValue"] as? String == "7d")
}

private func staleUUIDUpper(_ s: String) -> String { s.uppercased() }
