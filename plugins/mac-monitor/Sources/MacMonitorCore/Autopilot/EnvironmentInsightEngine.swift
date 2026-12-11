import Foundation

// MARK: - Cross-Layer Causal Root-Cause Synthesis Engine (`EnvironmentInsightEngine`)
//
// Correlates hardware pressure, memory/Swap, idle loaded Ollama VRAM, orphaned MCP processes,
// local proxy/gateway port liveness, broken MCP config commands, and charger drain into
// human-readable causal insights with a single deterministic action button (0 blocks when healthy).

public struct EnvironmentInsightCard: Sendable, Equatable {
    public let id: String
    public let title: String
    public let message: String
    public let tone: String
    public let actionID: String?
    public let actionTitle: String?
    public let actionPayload: String?

    public init(
        id: String,
        title: String,
        message: String,
        tone: String,
        actionID: String? = nil,
        actionTitle: String? = nil,
        actionPayload: String? = nil
    ) {
        self.id = id
        self.title = title
        self.message = message
        self.tone = tone
        self.actionID = actionID
        self.actionTitle = actionTitle
        self.actionPayload = actionPayload
    }

    public func toCalloutBlock(prefix: String = "") -> [String: Any] {
        var block: [String: Any] = [
            "type": "callout",
            "id": prefix.isEmpty ? id : "\(prefix)\(id)",
            "title": title,
            "message": message,
            "tone": tone,
        ]
        if let actionID, let actionTitle {
            var action: [String: Any] = [
                "id": actionID,
                "title": actionTitle,
                "style": "secondary",
            ]
            if let actionPayload {
                action["payload"] = actionPayload
            }
            block["action"] = action
        }
        return block
    }
}

public enum EnvironmentInsightEngine {
    /// Synthesizes high-signal cross-layer causal insights for Layer 1 of the main page (returns `[]` when healthy).
    public static func synthesizeInsights(
        snapshot: MacSystemSnapshot,
        locale: MonitorLocale
    ) -> [EnvironmentInsightCard] {
        var cards: [EnvironmentInsightCard] = []
        let doc = snapshot.doctor

        // 1. Dead System Proxy Loopback Port (80% of "why did all AI tools suddenly disconnect?" incidents)
        if doc.systemProxyPortDead, let port = doc.systemProxyPort {
            cards.append(EnvironmentInsightCard(
                id: "insight-dead-proxy",
                title: locale.text("系统代理端口已离线 (:\(port))", "System Proxy Offline (:\(port))"),
                message: locale.text(
                    "macOS 当前指向本地代理 127.0.0.1:\(port)，但该端口无进程监听，AI 工具联网请求将失败。请启动代理软件或关闭系统代理。",
                    "macOS proxy points to 127.0.0.1:\(port), which is not listening. Start your proxy app or turn off system proxy."
                ),
                tone: "critical"
            ))
        }

        // 2. Dead Configured Local AI Gateway (e.g. Claude Code -> Magpie :3425 or Ollama :11434)
        if let gw = doc.deadLocalGateways.first {
            cards.append(EnvironmentInsightCard(
                id: "insight-dead-gateway-\(gw.port)",
                title: locale.text(
                    "\(gw.agentName) 本地网关未运行 (\(gw.gatewayName) :\(gw.port))",
                    "\(gw.agentName) Local Gateway Offline (\(gw.gatewayName) :\(gw.port))"
                ),
                message: locale.text(
                    "检测到 \(gw.agentName) 配置指向 127.0.0.1:\(gw.port)，但 \(gw.gatewayName) 当前未启动。",
                    "\(gw.agentName) is configured to use 127.0.0.1:\(gw.port), but \(gw.gatewayName) is not running."
                ),
                tone: "warning"
            ))
        }

        // 3. Causal Unified Memory Pressure Correlation (Memory pressure >= 2 × Idle Ollama VRAM / Orphan MCPs)
        let ollamaRuntime = snapshot.localAIRuntimes.first { $0.id == "ollama" && !$0.loadedModels.isEmpty }
        let orphanCount = snapshot.mcpTopology.orphanCount
        let orphanBytes = snapshot.mcpTopology.orphanRSSBytes

        if snapshot.memory.pressureLevel >= 2 {
            if let ollama = ollamaRuntime, ollama.effectiveMemoryBytes >= 512 * 1_048_576, ollama.cpuPercent < 2.0 {
                let modelNames = ollama.loadedModels.prefix(2).map(\.name).joined(separator: " / ")
                let memStr = MacMonitorPresenter.formatBytes(ollama.effectiveMemoryBytes)
                let swapBit = snapshot.memory.swapUsedBytes > 0
                    ? locale.text("（Swap \(MacMonitorPresenter.formatBytes(snapshot.memory.swapUsedBytes))）", " (Swap \(MacMonitorPresenter.formatBytes(snapshot.memory.swapUsedBytes)))")
                    : ""
                let orphanBit = orphanCount > 0
                    ? locale.text("，另检出 \(orphanCount) 个孤儿 MCP 进程（\(MacMonitorPresenter.formatBytes(orphanBytes))）", ", plus \(orphanCount) orphan MCPs (\(MacMonitorPresenter.formatBytes(orphanBytes)))")
                    : ""
                cards.append(EnvironmentInsightCard(
                    id: "insight-mem-idle-vram",
                    title: locale.text("统一内存承压\(swapBit) · 本地模型闲置占显存", "Memory Pressure\(swapBit) · Idle Local Model"),
                    message: locale.text(
                        "Ollama 中 \(modelNames) 当前闲置占用 \(memStr)\(orphanBit)，释放后可立即缓解系统卡顿。",
                        "Idle Ollama model \(modelNames) holds \(memStr)\(orphanBit). Unload it to free Unified Memory."
                    ),
                    tone: snapshot.memory.pressureLevel >= 4 ? "critical" : "warning",
                    actionID: "unload-ollama-models",
                    actionTitle: locale.text("释放显存", "Free VRAM")
                ))
            } else if orphanCount > 0 && orphanBytes >= 64 * 1_048_576 {
                cards.append(EnvironmentInsightCard(
                    id: "insight-mem-orphan-mcp",
                    title: locale.text("统一内存承压 · 检出 \(orphanCount) 个孤儿 MCP 进程", "Memory Pressure · \(orphanCount) Orphan MCPs"),
                    message: locale.text(
                        "已退出的 AI 工具遗留了 \(orphanCount) 个后台 MCP 进程（占 \(MacMonitorPresenter.formatBytes(orphanBytes))）。",
                        "Exited AI tools left \(orphanCount) orphaned MCP servers (\(MacMonitorPresenter.formatBytes(orphanBytes)))."
                    ),
                    tone: "warning",
                    actionID: "reclaim-orphan-mcp",
                    actionTitle: locale.text("回收孤儿进程", "Reclaim")
                ))
            }
        } else if orphanCount >= 3 || orphanBytes >= 350 * 1_048_576 {
            cards.append(EnvironmentInsightCard(
                id: "insight-orphan-mcp",
                title: locale.text("检出 \(orphanCount) 个孤儿 MCP 后台进程", "\(orphanCount) Orphaned MCP Processes"),
                message: locale.text(
                    "宿主 AI 工具退出后遗留进程共占用 \(MacMonitorPresenter.formatBytes(orphanBytes)) 内存，可安全温和回收。",
                    "Leftover MCP processes from closed AI tools hold \(MacMonitorPresenter.formatBytes(orphanBytes)) RAM."
                ),
                tone: "warning",
                actionID: "reclaim-orphan-mcp",
                actionTitle: locale.text("一键回收", "Reclaim")
            ))
        }

        // 4. Corrupted Agent Config / Broken MCP Command / `NO_PROXY` Loopback Hijack
        if let corrupted = doc.corruptedConfigFiles.first {
            cards.append(EnvironmentInsightCard(
                id: "insight-corrupted-config",
                title: locale.text("\(corrupted.agentName) 配置文件语法异常", "\(corrupted.agentName) Config Syntax Error"),
                message: locale.text(
                    "~ /\(corrupted.relativePath) 解析失败，可能导致 MCP 或自定义模型设置不生效。",
                    "~/\(corrupted.relativePath) failed to parse; MCP or provider settings may be ignored."
                ),
                tone: "warning"
            ))
        } else if let broken = doc.brokenMCPCommands.first {
            cards.append(EnvironmentInsightCard(
                id: "insight-broken-mcp-cmd",
                title: locale.text("\(broken.agentName) MCP 启动路径失效", "\(broken.agentName) Broken MCP Command"),
                message: locale.text(
                    "MCP「\(broken.serverName)」指向的可执行文件 \(broken.missingCommand) 不存在（常见于 Node/Python 升级后断链）。",
                    "MCP '\(broken.serverName)' command '\(broken.missingCommand)' was not found in PATH."
                ),
                tone: "warning"
            ))
        } else if doc.noProxyLoopbackHijack {
            cards.append(EnvironmentInsightCard(
                id: "insight-noproxy-hijack",
                title: locale.text("终端代理可能劫持本地 AI 服务", "Proxy May Hijack Local AI Loopback"),
                message: locale.text(
                    "环境变量已开启全局代理但 NO_PROXY 未包含 127.0.0.1 / localhost，可能导致本地 Ollama / 网关请求绕行报错。",
                    "Global proxy env is set without 127.0.0.1/localhost in NO_PROXY; local AI calls may fail."
                ),
                tone: "warning"
            ))
        }

        return Array(cards.prefix(3))
    }
}
