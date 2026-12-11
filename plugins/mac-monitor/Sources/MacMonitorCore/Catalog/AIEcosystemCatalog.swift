import Foundation

// MARK: - Unified AI Ecosystem Knowledge Catalog (Single Source of Truth)
//
// Centralizes all curated AI desktop apps (45+), AI & Agent CLIs (30+), local inference/gateway runtimes,
// agent configuration/MCP paths, cache roots, orphan-leftover rules, and installer keywords so every
// subsystem (Telemetry, Doctor, Toolchain Updater, Tier-1 Hygiene, Tier-2 Storage & Model Governance)
// shares one consistent, zero-duplication registry.

public struct AIDesktopAppDescriptor: Sendable, Equatable {
    public let id: String
    public let displayName: String
    public let bundleIDs: Set<String>
    public let appNames: Set<String>
    public let homebrewCaskToken: String?
    public let preferAppUpdateYMLFirst: Bool
    public let fallbackSparkleURL: String?
    public let appSupportFolders: [String]
    public let exclusiveOrphanPaths: [String]
    public let sharedWithCLIBinaries: [String]
    public let launchAgentPrefixes: [String]
    public let vscodeExtensionsRelativePath: String?
    public let workspaceStorageAppFolder: String?
    public let installerKeywords: [String]

    public init(
        id: String? = nil,
        displayName: String,
        bundleIDs: Set<String>,
        appNames: Set<String>,
        homebrewCaskToken: String? = nil,
        preferAppUpdateYMLFirst: Bool = false,
        fallbackSparkleURL: String? = nil,
        appSupportFolders: [String] = [],
        exclusiveOrphanPaths: [String] = [],
        sharedWithCLIBinaries: [String] = [],
        launchAgentPrefixes: [String] = [],
        vscodeExtensionsRelativePath: String? = nil,
        workspaceStorageAppFolder: String? = nil,
        installerKeywords: [String] = []
    ) {
        let slug = id ?? displayName.lowercased().replacingOccurrences(of: " ", with: "-")
        self.id = slug
        self.displayName = displayName
        self.bundleIDs = Set(bundleIDs.map { $0.lowercased() })
        self.appNames = Set(appNames.map { $0.lowercased() })
        self.homebrewCaskToken = homebrewCaskToken
        self.preferAppUpdateYMLFirst = preferAppUpdateYMLFirst
        self.fallbackSparkleURL = fallbackSparkleURL
        self.appSupportFolders = appSupportFolders
        self.exclusiveOrphanPaths = exclusiveOrphanPaths
        self.sharedWithCLIBinaries = sharedWithCLIBinaries.map { $0.lowercased() }
        self.launchAgentPrefixes = launchAgentPrefixes.map { $0.lowercased() }
        self.vscodeExtensionsRelativePath = vscodeExtensionsRelativePath
        self.workspaceStorageAppFolder = workspaceStorageAppFolder
        self.installerKeywords = installerKeywords.map { $0.lowercased() }
    }
}

public struct StandaloneCLIDescriptor: Sendable, Equatable {
    public let name: String
    public let binary: String
    public let versionArgs: [String]
    public let upgradeArgs: [String]
    public let githubRepo: String?
    public let npmPackage: String?
    public let crateName: String?
    public let isAICLI: Bool

    public init(
        name: String,
        binary: String,
        versionArgs: [String] = ["--version"],
        upgradeArgs: [String] = ["upgrade"],
        githubRepo: String? = nil,
        npmPackage: String? = nil,
        crateName: String? = nil,
        isAICLI: Bool = true
    ) {
        self.name = name
        self.binary = binary
        self.versionArgs = versionArgs
        self.upgradeArgs = upgradeArgs
        self.githubRepo = githubRepo
        self.npmPackage = npmPackage
        self.crateName = crateName
        self.isAICLI = isAICLI
    }
}

public struct AgentConfigTargetSpec: Sendable, Equatable {
    public let id: String
    public let agentName: String
    public let relativePath: String
    public let format: Format
    public let hasMCPServers: Bool

    public enum Format: String, Sendable, Equatable {
        case json
        case toml
    }

    public init(
        id: String,
        agentName: String,
        relativePath: String,
        format: Format,
        hasMCPServers: Bool = true
    ) {
        self.id = id
        self.agentName = agentName
        self.relativePath = relativePath
        self.format = format
        self.hasMCPServers = hasMCPServers
    }
}

public enum AIEcosystemCatalog {
    // MARK: 1. 45+ Curated AI Desktop Applications

    public static let desktopApps: [AIDesktopAppDescriptor] = [
        // ── Core AI Assistants & Gateways ──
        AIDesktopAppDescriptor(
            id: "chatgpt",
            displayName: "ChatGPT",
            bundleIDs: ["com.openai.codex"],
            appNames: ["chatgpt"],
            homebrewCaskToken: "chatgpt",
            fallbackSparkleURL: "https://persistent.oaistatic.com/codex-app-prod/appcast.xml",
            appSupportFolders: ["ChatGPT"],
            exclusiveOrphanPaths: ["Library/Application Support/ChatGPT", "Library/Caches/com.openai.codex"],
            launchAgentPrefixes: ["com.openai.chatgpt"],
            installerKeywords: ["chatgpt"]
        ),
        AIDesktopAppDescriptor(
            id: "chatgpt-classic",
            displayName: "ChatGPT Classic",
            bundleIDs: ["com.openai.chat"],
            appNames: ["chatgpt classic"],
            homebrewCaskToken: "chatgpt-classic",
            appSupportFolders: ["com.openai.chat"],
            exclusiveOrphanPaths: ["Library/Application Support/com.openai.chat", "Library/Caches/com.openai.chat"],
            installerKeywords: ["chatgpt"]
        ),
        AIDesktopAppDescriptor(
            id: "codex",
            displayName: "Codex",
            bundleIDs: ["com.openai.codex.desktop"],
            appNames: ["codex"],
            homebrewCaskToken: "codex-app",
            fallbackSparkleURL: "https://persistent.oaistatic.com/codex-app-prod/appcast.xml",
            appSupportFolders: ["Codex"],
            exclusiveOrphanPaths: ["Library/Application Support/Codex", "Library/Caches/Codex"],
            sharedWithCLIBinaries: ["codex"],
            installerKeywords: ["codex"]
        ),
        AIDesktopAppDescriptor(
            id: "claude",
            displayName: "Claude",
            bundleIDs: ["com.anthropic.claudefordesktop"],
            appNames: ["claude"],
            homebrewCaskToken: "claude",
            appSupportFolders: ["Claude"],
            exclusiveOrphanPaths: ["Library/Application Support/Claude", "Library/Caches/com.anthropic.claudefordesktop", "Library/Logs/Claude"],
            sharedWithCLIBinaries: ["claude"],
            launchAgentPrefixes: ["com.anthropic.claude"],
            installerKeywords: ["claude"]
        ),
        AIDesktopAppDescriptor(
            id: "magpie",
            displayName: "Magpie",
            bundleIDs: ["ai.usemagpie.app", "com.yetone.magpie", "ai.usemagpie.magpie"],
            appNames: ["magpie"],
            homebrewCaskToken: "magpie-app",
            appSupportFolders: ["Magpie", "ai.usemagpie.app"],
            exclusiveOrphanPaths: ["Library/Application Support/Magpie"],
            sharedWithCLIBinaries: ["magpie"],
            launchAgentPrefixes: ["ai.usemagpie", "com.yetone.magpie"],
            installerKeywords: ["magpie"]
        ),

        // ── AI Coding IDEs & Agent Terminals ──
        AIDesktopAppDescriptor(
            id: "cursor",
            displayName: "Cursor",
            bundleIDs: ["com.todesktop.230313mzl4w4u92"],
            appNames: ["cursor"],
            homebrewCaskToken: "cursor",
            preferAppUpdateYMLFirst: true,
            appSupportFolders: ["Cursor"],
            exclusiveOrphanPaths: ["Library/Application Support/Cursor", ".cursor"],
            sharedWithCLIBinaries: ["cursor-agent"],
            vscodeExtensionsRelativePath: ".cursor/extensions",
            workspaceStorageAppFolder: "Cursor",
            installerKeywords: ["cursor"]
        ),
        AIDesktopAppDescriptor(
            id: "windsurf",
            displayName: "Windsurf",
            bundleIDs: ["com.exafunction.windsurf"],
            appNames: ["windsurf"],
            homebrewCaskToken: "windsurf",
            preferAppUpdateYMLFirst: true,
            appSupportFolders: ["Windsurf"],
            exclusiveOrphanPaths: ["Library/Application Support/Windsurf", ".windsurf", ".codeium/windsurf"],
            vscodeExtensionsRelativePath: ".windsurf/extensions",
            workspaceStorageAppFolder: "Windsurf",
            installerKeywords: ["windsurf"]
        ),
        AIDesktopAppDescriptor(
            id: "antigravity",
            displayName: "Antigravity",
            bundleIDs: ["com.google.antigravity"],
            appNames: ["antigravity"],
            homebrewCaskToken: "antigravity",
            appSupportFolders: ["Antigravity"],
            exclusiveOrphanPaths: ["Library/Application Support/Antigravity", "Library/Caches/com.google.antigravity"],
            sharedWithCLIBinaries: ["agy", "gemini"],
            vscodeExtensionsRelativePath: ".antigravity/extensions",
            workspaceStorageAppFolder: "Antigravity",
            installerKeywords: ["antigravity"]
        ),
        AIDesktopAppDescriptor(
            id: "zed",
            displayName: "Zed",
            bundleIDs: ["dev.zed.zed", "dev.zed.zed-preview"],
            appNames: ["zed", "zed preview"],
            homebrewCaskToken: "zed",
            appSupportFolders: ["Zed"],
            exclusiveOrphanPaths: ["Library/Application Support/Zed", "Library/Caches/Zed"],
            sharedWithCLIBinaries: ["zed"],
            installerKeywords: ["zed"]
        ),
        AIDesktopAppDescriptor(
            id: "warp",
            displayName: "Warp",
            bundleIDs: ["dev.warp.warp-stable", "dev.warp.warp-preview"],
            appNames: ["warp", "warp preview"],
            homebrewCaskToken: "warp",
            appSupportFolders: ["dev.warp.Warp-Stable"],
            exclusiveOrphanPaths: ["Library/Application Support/dev.warp.Warp-Stable", "Library/Caches/dev.warp.Warp-Stable"],
            installerKeywords: ["warp"]
        ),
        AIDesktopAppDescriptor(
            id: "trae",
            displayName: "Trae",
            bundleIDs: ["com.trae.app", "cn.trae.app"],
            appNames: ["trae", "trae cn"],
            homebrewCaskToken: "trae",
            appSupportFolders: ["Trae", "Trae CN"],
            exclusiveOrphanPaths: ["Library/Application Support/Trae", "Library/Application Support/Trae CN", ".trae", ".trae-cn"],
            vscodeExtensionsRelativePath: ".trae/extensions",
            workspaceStorageAppFolder: "Trae",
            installerKeywords: ["trae"]
        ),
        AIDesktopAppDescriptor(
            id: "kiro",
            displayName: "Kiro",
            bundleIDs: ["dev.kiro.desktop", "com.aws.kiro"],
            appNames: ["kiro"],
            homebrewCaskToken: "kiro",
            appSupportFolders: ["Kiro"],
            exclusiveOrphanPaths: ["Library/Application Support/Kiro", ".kiro"],
            sharedWithCLIBinaries: ["kiro-cli", "kiro"],
            vscodeExtensionsRelativePath: ".kiro/extensions",
            workspaceStorageAppFolder: "Kiro",
            installerKeywords: ["kiro"]
        ),
        AIDesktopAppDescriptor(
            id: "qoder",
            displayName: "Qoder",
            bundleIDs: ["com.qoder.ide", "com.alibaba.qoder"],
            appNames: ["qoder"],
            homebrewCaskToken: "qoder",
            preferAppUpdateYMLFirst: true,
            appSupportFolders: ["Qoder"],
            exclusiveOrphanPaths: ["Library/Application Support/Qoder", ".qoder"],
            sharedWithCLIBinaries: ["qodercli"],
            vscodeExtensionsRelativePath: ".qoder/extensions",
            workspaceStorageAppFolder: "Qoder",
            installerKeywords: ["qoder"]
        ),
        AIDesktopAppDescriptor(
            id: "codebuddy",
            displayName: "CodeBuddy",
            bundleIDs: ["com.tencent.codebuddy"],
            appNames: ["codebuddy", "codebuddy ide"],
            homebrewCaskToken: nil,
            preferAppUpdateYMLFirst: true,
            appSupportFolders: ["CodeBuddy", "CodeBuddy IDE"],
            exclusiveOrphanPaths: ["Library/Application Support/CodeBuddy", "Library/Application Support/CodeBuddy IDE"],
            workspaceStorageAppFolder: "CodeBuddy",
            installerKeywords: ["codebuddy"]
        ),
        AIDesktopAppDescriptor(
            id: "zcode",
            displayName: "ZCode",
            bundleIDs: ["dev.zcode.app"],
            appNames: ["zcode"],
            homebrewCaskToken: "zcode",
            appSupportFolders: ["ZCode"],
            exclusiveOrphanPaths: ["Library/Application Support/ZCode", ".zcode"],
            installerKeywords: ["zcode"]
        ),
        AIDesktopAppDescriptor(
            id: "opencode",
            displayName: "OpenCode",
            bundleIDs: ["ai.opencode.desktop"],
            appNames: ["opencode"],
            homebrewCaskToken: "opencode-desktop",
            preferAppUpdateYMLFirst: true,
            appSupportFolders: ["OpenCode", "ai.opencode.desktop"],
            exclusiveOrphanPaths: ["Library/Application Support/OpenCode", "Library/Application Support/ai.opencode.desktop"],
            sharedWithCLIBinaries: ["opencode"],
            installerKeywords: ["opencode"]
        ),
        AIDesktopAppDescriptor(
            id: "minimax-inside-code",
            displayName: "MiniMax Inside Code",
            bundleIDs: ["com.minimax.agent.cn.inside", "com.minimax.agent"],
            appNames: ["minimax inside code", "minimax agent"],
            homebrewCaskToken: nil,
            preferAppUpdateYMLFirst: true,
            appSupportFolders: ["MiniMax", "MiniMax Inside Code"],
            exclusiveOrphanPaths: ["Library/Application Support/MiniMax", "Library/Application Support/MiniMax Inside Code"],
            installerKeywords: ["minimax"]
        ),
        AIDesktopAppDescriptor(
            id: "void",
            displayName: "Void",
            bundleIDs: ["com.voideditor.void"],
            appNames: ["void"],
            homebrewCaskToken: "void",
            appSupportFolders: ["Void"],
            exclusiveOrphanPaths: ["Library/Application Support/Void", ".void-editor"],
            vscodeExtensionsRelativePath: ".void-editor/extensions",
            workspaceStorageAppFolder: "Void",
            installerKeywords: ["void"]
        ),
        AIDesktopAppDescriptor(
            id: "pearai",
            displayName: "PearAI",
            bundleIDs: ["com.pearai.pearai"],
            appNames: ["pearai"],
            homebrewCaskToken: "pearai",
            appSupportFolders: ["PearAI"],
            exclusiveOrphanPaths: ["Library/Application Support/PearAI", ".pearai"],
            workspaceStorageAppFolder: "PearAI",
            installerKeywords: ["pearai"]
        ),

        // ── AI-Native Browsers ──
        AIDesktopAppDescriptor(
            id: "dia",
            displayName: "Dia",
            bundleIDs: ["company.thebrowser.dia"],
            appNames: ["dia"],
            homebrewCaskToken: "dia",
            appSupportFolders: ["Dia"],
            exclusiveOrphanPaths: ["Library/Application Support/Dia", "Library/Caches/company.thebrowser.dia"],
            installerKeywords: ["dia"]
        ),
        AIDesktopAppDescriptor(
            id: "comet",
            displayName: "Comet",
            bundleIDs: ["ai.perplexity.comet"],
            appNames: ["comet"],
            homebrewCaskToken: "perplexity-comet",
            appSupportFolders: ["Comet"],
            exclusiveOrphanPaths: ["Library/Application Support/Comet", "Library/Caches/ai.perplexity.comet"],
            installerKeywords: ["comet"]
        ),
        AIDesktopAppDescriptor(
            id: "chatgpt-atlas",
            displayName: "ChatGPT Atlas",
            bundleIDs: ["com.openai.atlas"],
            appNames: ["chatgpt atlas", "atlas"],
            homebrewCaskToken: "chatgpt-atlas",
            appSupportFolders: ["ChatGPT Atlas"],
            exclusiveOrphanPaths: ["Library/Application Support/ChatGPT Atlas", "Library/Caches/com.openai.atlas"],
            installerKeywords: ["chatgpt-atlas", "atlas"]
        ),
        AIDesktopAppDescriptor(
            id: "ego-lite",
            displayName: "ego lite",
            bundleIDs: ["com.citrolabs.ego.lite"],
            appNames: ["ego lite"],
            homebrewCaskToken: nil,
            preferAppUpdateYMLFirst: true,
            appSupportFolders: ["ego lite"],
            exclusiveOrphanPaths: ["Library/Application Support/ego lite", "Library/Caches/Citro Labs/ego lite"],
            installerKeywords: ["ego-lite", "ego_lite"]
        ),

        // ── Multi-Model AI Chat & Knowledge Clients ──
        AIDesktopAppDescriptor(
            id: "cherry-studio",
            displayName: "Cherry Studio",
            bundleIDs: ["com.kangfenmao.cherrystudio"],
            appNames: ["cherry studio"],
            homebrewCaskToken: "cherry-studio",
            appSupportFolders: ["CherryStudio", "Cherry Studio"],
            exclusiveOrphanPaths: ["Library/Application Support/CherryStudio", "Library/Application Support/Cherry Studio"],
            installerKeywords: ["cherry-studio", "cherrystudio"]
        ),
        AIDesktopAppDescriptor(
            id: "chatwise",
            displayName: "ChatWise",
            bundleIDs: ["app.chatwise"],
            appNames: ["chatwise"],
            homebrewCaskToken: "chatwise",
            preferAppUpdateYMLFirst: true,
            appSupportFolders: ["ChatWise", "app.chatwise"],
            exclusiveOrphanPaths: ["Library/Application Support/ChatWise", "Library/Application Support/app.chatwise"],
            installerKeywords: ["chatwise"]
        ),
        AIDesktopAppDescriptor(
            id: "chatbox",
            displayName: "Chatbox",
            bundleIDs: ["xyz.chatboxapp.app", "xyz.chatboxapp.ce"],
            appNames: ["chatbox", "chatbox ce"],
            homebrewCaskToken: "chatbox",
            preferAppUpdateYMLFirst: true,
            appSupportFolders: ["xyz.chatboxapp.app", "Chatbox"],
            exclusiveOrphanPaths: ["Library/Application Support/xyz.chatboxapp.app", "Library/Application Support/Chatbox"],
            installerKeywords: ["chatbox"]
        ),
        AIDesktopAppDescriptor(
            id: "lobechat",
            displayName: "LobeChat",
            bundleIDs: ["com.lobehub.lobechat.desktop", "com.lobehub.chat"],
            appNames: ["lobechat", "lobe chat"],
            homebrewCaskToken: "lobechat",
            preferAppUpdateYMLFirst: true,
            appSupportFolders: ["LobeChat"],
            exclusiveOrphanPaths: ["Library/Application Support/LobeChat"],
            installerKeywords: ["lobechat"]
        ),
        AIDesktopAppDescriptor(
            id: "msty",
            displayName: "Msty",
            bundleIDs: ["app.msty.app"],
            appNames: ["msty"],
            homebrewCaskToken: "msty",
            preferAppUpdateYMLFirst: true,
            appSupportFolders: ["Msty"],
            exclusiveOrphanPaths: ["Library/Application Support/Msty"],
            installerKeywords: ["msty"]
        ),
        AIDesktopAppDescriptor(
            id: "anythingllm",
            displayName: "AnythingLLM",
            bundleIDs: ["com.anythingllm"],
            appNames: ["anythingllm"],
            homebrewCaskToken: "anythingllm",
            preferAppUpdateYMLFirst: true,
            appSupportFolders: ["AnythingLLM", "anythingllm-desktop"],
            exclusiveOrphanPaths: ["Library/Application Support/AnythingLLM", "Library/Application Support/anythingllm-desktop"],
            installerKeywords: ["anythingllm"]
        ),
        AIDesktopAppDescriptor(
            id: "deepseek",
            displayName: "DeepSeek",
            bundleIDs: ["com.deepseek.chat", "com.deepseek.desktop"],
            appNames: ["deepseek"],
            homebrewCaskToken: "deepseek",
            appSupportFolders: ["DeepSeek"],
            exclusiveOrphanPaths: ["Library/Application Support/DeepSeek"],
            installerKeywords: ["deepseek"]
        ),
        AIDesktopAppDescriptor(
            id: "kimi",
            displayName: "Kimi",
            bundleIDs: ["com.moonshot.kimi", "cn.moonshot.kimi"],
            appNames: ["kimi"],
            homebrewCaskToken: "kimi",
            appSupportFolders: ["Kimi"],
            exclusiveOrphanPaths: ["Library/Application Support/Kimi"],
            installerKeywords: ["kimi"]
        ),
        AIDesktopAppDescriptor(
            id: "doubao",
            displayName: "Doubao",
            bundleIDs: ["com.bytedance.doubao", "com.volcengine.doubao"],
            appNames: ["doubao", "豆包"],
            homebrewCaskToken: "doubao",
            appSupportFolders: ["Doubao"],
            exclusiveOrphanPaths: ["Library/Application Support/Doubao"],
            installerKeywords: ["doubao"]
        ),
        AIDesktopAppDescriptor(
            id: "yuanbao",
            displayName: "Yuanbao",
            bundleIDs: ["com.tencent.yuanbao"],
            appNames: ["yuanbao", "腾讯元宝", "元宝"],
            homebrewCaskToken: "tencent-yuanbao",
            appSupportFolders: ["Yuanbao", "com.tencent.yuanbao"],
            exclusiveOrphanPaths: ["Library/Application Support/com.tencent.yuanbao"],
            installerKeywords: ["yuanbao"]
        ),
        AIDesktopAppDescriptor(
            id: "perplexity",
            displayName: "Perplexity",
            bundleIDs: ["ai.perplexity.mac"],
            appNames: ["perplexity"],
            homebrewCaskToken: "perplexity",
            appSupportFolders: ["Perplexity", "ai.perplexity.mac"],
            exclusiveOrphanPaths: ["Library/Application Support/ai.perplexity.mac"],
            installerKeywords: ["perplexity"]
        ),
        AIDesktopAppDescriptor(
            id: "poe",
            displayName: "Poe",
            bundleIDs: ["com.quora.poe.electron", "com.poe.mac"],
            appNames: ["poe"],
            homebrewCaskToken: "poe",
            preferAppUpdateYMLFirst: true,
            appSupportFolders: ["Poe", "poe-electron"],
            exclusiveOrphanPaths: ["Library/Application Support/poe-electron"],
            installerKeywords: ["poe"]
        ),

        // ── AI Voice & Transcription Desktop Apps ──
        AIDesktopAppDescriptor(
            id: "macwhisper",
            displayName: "MacWhisper",
            bundleIDs: ["com.goodsnooze.macwhisper"],
            appNames: ["macwhisper"],
            homebrewCaskToken: "macwhisper",
            appSupportFolders: ["MacWhisper"],
            exclusiveOrphanPaths: ["Library/Application Support/MacWhisper"],
            installerKeywords: ["macwhisper"]
        ),
        AIDesktopAppDescriptor(
            id: "superwhisper",
            displayName: "Superwhisper",
            bundleIDs: ["com.superduper.superwhisper"],
            appNames: ["superwhisper"],
            homebrewCaskToken: "superwhisper",
            appSupportFolders: ["superwhisper"],
            exclusiveOrphanPaths: ["Library/Application Support/superwhisper"],
            installerKeywords: ["superwhisper"]
        ),
        AIDesktopAppDescriptor(
            id: "wispr-flow",
            displayName: "Wispr Flow",
            bundleIDs: ["com.wispr.flow", "ai.wispr.flow"],
            appNames: ["wispr flow"],
            homebrewCaskToken: "wispr-flow",
            appSupportFolders: ["Wispr Flow"],
            exclusiveOrphanPaths: ["Library/Application Support/Wispr Flow"],
            installerKeywords: ["wispr"]
        ),

        // ── Local LLM & Multimodal Creative Desktop Engines ──
        AIDesktopAppDescriptor(
            id: "ollama",
            displayName: "Ollama",
            bundleIDs: ["com.electron.ollama"],
            appNames: ["ollama"],
            homebrewCaskToken: "ollama-app",
            appSupportFolders: ["Ollama"],
            exclusiveOrphanPaths: ["Library/Application Support/Ollama"],
            sharedWithCLIBinaries: ["ollama"],
            launchAgentPrefixes: ["com.ollama"],
            installerKeywords: ["ollama"]
        ),
        AIDesktopAppDescriptor(
            id: "lm-studio",
            displayName: "LM Studio",
            bundleIDs: ["ai.elementlabs.lmstudio"],
            appNames: ["lm studio"],
            homebrewCaskToken: "lm-studio",
            appSupportFolders: ["LM Studio"],
            exclusiveOrphanPaths: ["Library/Application Support/LM Studio", ".lmstudio", ".cache/lm-studio"],
            sharedWithCLIBinaries: ["lms"],
            installerKeywords: ["lm-studio", "lmstudio"]
        ),
        AIDesktopAppDescriptor(
            id: "jan",
            displayName: "Jan",
            bundleIDs: ["jan.ai.app"],
            appNames: ["jan"],
            homebrewCaskToken: "jan",
            appSupportFolders: ["Jan"],
            exclusiveOrphanPaths: ["Library/Application Support/Jan", "jan"],
            installerKeywords: ["jan"]
        ),
        AIDesktopAppDescriptor(
            id: "gpt4all",
            displayName: "GPT4All",
            bundleIDs: ["com.nomic.gpt4all", "io.gpt4all"],
            appNames: ["gpt4all"],
            homebrewCaskToken: "gpt4all",
            appSupportFolders: ["nomic.ai/GPT4All", "GPT4All"],
            exclusiveOrphanPaths: ["Library/Application Support/nomic.ai/GPT4All"],
            installerKeywords: ["gpt4all"]
        ),
        AIDesktopAppDescriptor(
            id: "draw-things",
            displayName: "Draw Things",
            bundleIDs: ["com.liuliu.draw-things"],
            appNames: ["draw things"],
            homebrewCaskToken: "draw-things",
            appSupportFolders: ["Draw Things"],
            exclusiveOrphanPaths: ["Library/Containers/com.liuliu.draw-things/Data/Documents/Models"],
            installerKeywords: ["drawthings", "draw-things"]
        ),
        AIDesktopAppDescriptor(
            id: "diffusionbee",
            displayName: "DiffusionBee",
            bundleIDs: ["com.diffusionbee.diffusionbee"],
            appNames: ["diffusionbee"],
            homebrewCaskToken: "diffusionbee",
            appSupportFolders: ["DiffusionBee"],
            exclusiveOrphanPaths: [".diffusionbee", "Library/Application Support/DiffusionBee"],
            installerKeywords: ["diffusionbee"]
        ),
        AIDesktopAppDescriptor(
            id: "comfyui",
            displayName: "ComfyUI",
            bundleIDs: ["org.comfy.comfyui", "com.comfyorg.comfyui"],
            appNames: ["comfyui"],
            homebrewCaskToken: "comfyui",
            preferAppUpdateYMLFirst: true,
            appSupportFolders: ["ComfyUI"],
            exclusiveOrphanPaths: ["Library/Application Support/ComfyUI"],
            installerKeywords: ["comfyui"]
        ),
        AIDesktopAppDescriptor(
            id: "pinokio",
            displayName: "Pinokio",
            bundleIDs: ["computer.pinokio", "com.pinokio.app"],
            appNames: ["pinokio"],
            homebrewCaskToken: "pinokio",
            preferAppUpdateYMLFirst: true,
            appSupportFolders: ["Pinokio"],
            exclusiveOrphanPaths: ["pinokio", "Library/Application Support/Pinokio"],
            installerKeywords: ["pinokio"]
        ),
    ]

    // MARK: 2. Curated AI & Agent CLI Packages & Standalone Self-Updating Binaries

    public static let curatedAICLIPackageNames: Set<String> = [
        "claude", "claude-code", "@anthropic-ai/claude-code",
        "codex", "@openai/codex",
        "opencode", "opencode-ai",
        "gemini", "gemini-cli", "@google/gemini-cli",
        "magpie", "yetone/magpie",
        "mole", "mo",
        "aider", "aider-chat",
        "ollama", "lms", "llm", "goose", "goose-ai", "block-goose",
        "cline", "roo",
        "qwen-code", "@qwen-code/qwen-code",
        "amp", "@sourcegraph/amp",
        "kiro", "kiro-cli", "qodercli", "cursor-agent",
        "openclaw", "claw",
        "crush", "@charmland/crush",
        "mlx-lm", "mlx_lm", "vllm", "sglang", "litellm",
        "huggingface-hub", "hf", "huggingface-cli", "modelscope",
        "fabric", "fabric-ai", "repomix", "yek",
        "claude-code-router", "@musistudio/claude-code-router", "ccr",
        "uv",
    ]

    public static let standaloneCLIs: [StandaloneCLIDescriptor] = [
        StandaloneCLIDescriptor(name: "claude", binary: "claude", versionArgs: ["--version"], upgradeArgs: ["update"], npmPackage: "@anthropic-ai/claude-code", isAICLI: true),
        StandaloneCLIDescriptor(name: "codex", binary: "codex", versionArgs: ["--version"], upgradeArgs: ["--upgrade"], githubRepo: "openai/codex", npmPackage: "@openai/codex", isAICLI: true),
        StandaloneCLIDescriptor(name: "opencode", binary: "opencode", versionArgs: ["--version"], upgradeArgs: ["upgrade"], githubRepo: "anomalyco/opencode", isAICLI: true),
        StandaloneCLIDescriptor(name: "magpie", binary: "magpie", versionArgs: ["--version"], upgradeArgs: ["upgrade"], githubRepo: "yetone/magpie-releases", isAICLI: true),
        StandaloneCLIDescriptor(name: "mole", binary: "mo", versionArgs: ["--version"], upgradeArgs: ["update"], githubRepo: "tw93/Mole", isAICLI: true),
        StandaloneCLIDescriptor(name: "goose", binary: "goose", versionArgs: ["--version"], upgradeArgs: ["update"], githubRepo: "block/goose", isAICLI: true),
        StandaloneCLIDescriptor(name: "uv", binary: "uv", versionArgs: ["--version"], upgradeArgs: ["self", "update"], githubRepo: "astral-sh/uv", isAICLI: true),
        StandaloneCLIDescriptor(name: "ollama", binary: "ollama", versionArgs: ["--version"], upgradeArgs: [], githubRepo: "ollama/ollama", isAICLI: true),
        StandaloneCLIDescriptor(name: "bun", binary: "bun", versionArgs: ["--version"], upgradeArgs: ["upgrade"], githubRepo: "oven-sh/bun", isAICLI: false),
        StandaloneCLIDescriptor(name: "deno", binary: "deno", versionArgs: ["--version"], upgradeArgs: ["upgrade"], githubRepo: "denoland/deno", isAICLI: false),
    ]

    // MARK: 3. Cross-Agent Configuration & MCP Targets (Read-Only Doctor Inspection — Never Reads API Keys)

    public static let agentConfigTargets: [AgentConfigTargetSpec] = [
        AgentConfigTargetSpec(id: "claude-code-settings", agentName: "Claude Code", relativePath: ".claude/settings.json", format: .json, hasMCPServers: true),
        AgentConfigTargetSpec(id: "claude-code-global", agentName: "Claude Code", relativePath: ".claude.json", format: .json, hasMCPServers: true),
        AgentConfigTargetSpec(id: "claude-desktop", agentName: "Claude Desktop", relativePath: "Library/Application Support/Claude/claude_desktop_config.json", format: .json, hasMCPServers: true),
        AgentConfigTargetSpec(id: "codex-config", agentName: "Codex", relativePath: ".codex/config.toml", format: .toml, hasMCPServers: true),
        AgentConfigTargetSpec(id: "gemini-settings", agentName: "Gemini CLI", relativePath: ".gemini/settings.json", format: .json, hasMCPServers: true),
        AgentConfigTargetSpec(id: "antigravity-mcp", agentName: "Antigravity", relativePath: ".gemini/antigravity/mcp_config.json", format: .json, hasMCPServers: true),
        AgentConfigTargetSpec(id: "cursor-mcp", agentName: "Cursor", relativePath: ".cursor/mcp.json", format: .json, hasMCPServers: true),
        AgentConfigTargetSpec(id: "windsurf-mcp", agentName: "Windsurf", relativePath: ".codeium/windsurf/mcp_config.json", format: .json, hasMCPServers: true),
        AgentConfigTargetSpec(id: "opencode-json", agentName: "OpenCode", relativePath: ".config/opencode/opencode.json", format: .json, hasMCPServers: true),
        AgentConfigTargetSpec(id: "magpie-toml", agentName: "Magpie", relativePath: ".config/magpie/config.toml", format: .toml, hasMCPServers: true),
    ]

    // MARK: 4. Derived Lookups for Subsystems

    public static func matchDesktopApp(bundleID: String?, appFileName: String) -> AIDesktopAppDescriptor? {
        let bid = (bundleID ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let strippedName = appFileName
            .replacingOccurrences(of: ".app", with: "", options: [.caseInsensitive, .anchored, .backwards])
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        if !bid.isEmpty, let byID = desktopApps.first(where: { $0.bundleIDs.contains(bid) }) {
            return byID
        }
        return desktopApps.first(where: { $0.appNames.contains(strippedName) })
    }

    public static let knownAIToolProcessNames: Set<String> = {
        var names: Set<String> = [
            "claude", "codex", "gemini", "ollama", "llama-server", "llama-cli", "llama-mtmd-cli",
            "aider", "goose", "opencode", "lms", "vllm", "sglang", "litellm", "magpie",
            "mlx_lm", "mlx-lm", "mlx_vlm", "comfyui", "kiro-cli", "qodercli",
            "cursor-agent", "amp", "cline", "crush", "openclaw", "ccr",
            "whisper-cli", "whisper-server", "exo", "local-ai", "localai",
        ]
        for desc in desktopApps {
            names.insert(desc.displayName.lowercased())
            for appName in desc.appNames {
                names.insert(appName.lowercased())
            }
        }
        return names
    }()

    /// VS Code / Cursor-fork extension roots where stale older extension versions safely accumulate after upgrades.
    public static let ideExtensionRelativeRoots: [(appName: String, relativePath: String, bundleIDs: Set<String>)] = {
        var list: [(String, String, Set<String>)] = [
            ("VS Code", ".vscode/extensions", ["com.microsoft.vscode"]),
            ("VS Code Insiders", ".vscode-insiders/extensions", ["com.microsoft.vscodeinsiders"]),
        ]
        for app in desktopApps {
            if let extRel = app.vscodeExtensionsRelativePath {
                list.append((app.displayName, extRel, app.bundleIDs))
            }
        }
        return list
    }()

    /// Workspace storage roots for orphan deleted-project index detection.
    public static let workspaceStorageTargets: [(id: String, name: String, folder: String, bundleIDs: [String])] = {
        var list: [(String, String, String, [String])] = [
            ("vscode", "VS Code", "Code", ["com.microsoft.vscode"]),
        ]
        for app in desktopApps {
            if let wsFolder = app.workspaceStorageAppFolder {
                list.append((app.id, app.displayName, wsFolder, Array(app.bundleIDs)))
            }
        }
        return list
    }()

    /// Known installer filename prefixes/tokens for `~/Downloads` stale AI & developer installer detection.
    public static let knownInstallerTokens: Set<String> = {
        var tokens: Set<String> = [
            "orbstack", "docker", "vscode", "visualstudiocode", "iterm", "ghostty",
            "anaconda", "miniconda", "miniforge", "ngrok", "tailscale", "clash", "mihomo", "sing-box",
        ]
        for app in desktopApps {
            for kw in app.installerKeywords {
                tokens.insert(kw)
            }
        }
        return tokens
    }()
}
