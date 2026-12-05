import AIBroDomain
import Foundation

enum UsageSourcePaths {
    static func roots(_ source: UsageSource, home: URL) throws -> [URL] {
        let paths: [String]
        switch source {
        case .codex: paths = [".codex/sessions", ".codex/archived_sessions"]
        case .zcode: paths = [".zcode/cli/db"]
        case .openclaw: paths = [".openclaw/agents"]
        case .pi: paths = [".pi/agent/sessions"]
        case .antigravity: paths = [".gemini/antigravity/conversations", ".gemini/antigravity-cli/conversations"]
        case .claudeCode: paths = [".claude/projects", ".claude/transcripts", "Library/Application Support/Claude/local-agent-mode-sessions"]
        case .grok: paths = [".grok/sessions"]
        case .copilot: paths = [".copilot/session-state"]
        case .craftAgent: paths = [".craft-agent/workspaces"]
        case .gemini: paths = [".gemini/tmp"]
        case .qwen: paths = [".qwen/tmp"]
        case .kimi: paths = [".kimi-code/sessions", ".kimi/sessions"]
        case .omp: paths = [".omp/agent/sessions", ".omp/profiles", ".local/share/omp/sessions", ".local/share/omp/profiles"]
        case .opencode: paths = [".local/share/opencode"]
        case .amp: paths = [".local/share/amp/threads"]
        case .alma: paths = ["Library/Application Support/alma"]
        case .droid: paths = [".factory/sessions"]
        case .dsh: paths = [".dsh/sessions"]
        case .trae: paths = ["Library/Caches/trae-cli/sessions"]
        case .hermes: paths = [".hermes"]
        case .mimocode: paths = [".local/share/mimocode"]
        case .dimagent: paths = [".dimcode/v2"]
        case .cline: paths = [".cline"]
        case .roo: paths = []
        case .workbuddy: paths = [".workbuddy-ai/projects", ".workbuddy/projects"]
        case .cindy: paths = ["Library/Application Support/CindyGlobal", "Library/Application Support/Cindy"]
        case .kiro: paths = ["Library/Application Support/Kiro/logs"]
        case .qoder: paths = ["Library/Application Support/Qoder/SharedClientCache/cache/db"]
        case .qoderCn: paths = ["Library/Application Support/QoderCN/SharedClientCache/cache/db"]
        case .mcode: paths = [".minimax/v2/sqlite", ".mavis/v2/sqlite", ".minimax-code/v2/sqlite"]
        }
        var roots = paths.map { home.appendingPathComponent($0) }
        if source == .claudeCode || source == .openclaw {
            try UsageDatabase.checkPath(home)
            let names = try FileManager.default.contentsOfDirectory(atPath: home.path)
            if !names.isEmpty {
                let prefix = source == .claudeCode ? ".claude-" : ".openclaw-"
                for name in names.prefix(20_000) where name.hasPrefix(prefix) {
                    roots.append(home.appendingPathComponent(name).appendingPathComponent(source == .claudeCode ? "projects" : "agents"))
                }
            }
        }
        if source == .mcode {
            // MiniMax 新版 CLI 可重定位家目录（MINIMAX_DATA_DIR/MAVIS_DATA_DIR/MCODE_HOME），
            // 也可能生成 ~/.minimax-<profile> 分配置；各家的 v2/sqlite 一并扫描，
            // 逐字节或逐行一致的副本账本由 rowid + session 事件身份自然去重，不重复计数。
            let environment = ProcessInfo.processInfo.environment
            for key in ["MINIMAX_DATA_DIR", "MAVIS_DATA_DIR", "MCODE_HOME"] {
                if let base = environment[key], !base.isEmpty {
                    roots.append(URL(fileURLWithPath: base).appendingPathComponent("v2/sqlite"))
                }
            }
            try UsageDatabase.checkPath(home)
            if let names = try? FileManager.default.contentsOfDirectory(atPath: home.path) {
                for name in names.prefix(20_000) where name.hasPrefix(".minimax-") {
                    roots.append(home.appendingPathComponent(name).appendingPathComponent("v2/sqlite"))
                }
            }
        }
        if source == .cline || source == .roo {
            let storage = source == .cline ? "saoudrizwan.claude-dev" : "rooveterinaryinc.roo-cline"
            for host in ["Code", "Code - Insiders", "VSCodium", "Cursor", "Windsurf", "Antigravity", "Kiro", "Trae", "Trae CN", "Void", "PearAI", "Positron"] {
                roots.append(home.appendingPathComponent("Library/Application Support/\(host)/User/globalStorage/\(storage)"))
            }
        }
        // 同一路径只保留一次（默认目录与重定位目录可能重合）。
        var seen = Set<String>()
        return roots.filter { seen.insert($0.standardizedFileURL.path).inserted }
    }

    static func accepts(_ file: URL, source: UsageSource) -> Bool {
        let name = file.lastPathComponent, parts = file.pathComponents, ext = file.pathExtension
        switch source {
        case .codex, .pi, .omp, .claudeCode, .workbuddy: return ext == "jsonl"
        case .craftAgent: return ext == "jsonl" && parts.contains(".pi-sessions")
        case .openclaw: return ext == "jsonl" && parts.contains("sessions")
        case .gemini, .qwen: return ["jsonl", "json"].contains(ext) && parts.contains("chats")
        case .grok: return name == "updates.jsonl" || name == "events.jsonl"
        case .copilot: return name == "events.jsonl"
        case .kimi: return name == "wire.jsonl"
        case .droid: return ext == "jsonl"
        case .dsh: return UsageDSHFormat.version(file) != nil
        case .trae: return name == "traces.jsonl" || name == "events.jsonl"
        case .cline, .roo: return name == "ui_messages.json" && parts.contains("tasks")
        case .amp: return name.hasPrefix("T-") && ext == "json"
        case .opencode: return name == "opencode.db" || (ext == "json" && parts.contains("message"))
        case .zcode: return name == "db.sqlite"
        case .mimocode: return name == "mimocode.db"
        case .alma: return name == "chat_threads.db"
        case .hermes: return name == "state.db"
        case .dimagent: return name == "dimcode.sqlite"
        case .mcode: return name == "runtime-state.sqlite"
        case .cindy: return name.hasPrefix("cindy-") && ext == "db"
        case .kiro: return name == "q-client.log" || name.hasPrefix("q-client.log.")
        case .qoder: return name == "local.db" && parts.contains("SharedClientCache") && parts.contains("Qoder") && !parts.contains("QoderCN")
        case .qoderCn: return name == "local.db" && parts.contains("SharedClientCache") && parts.contains("QoderCN")
        case .antigravity: return ext == "db" || ext == "pb"
        }
    }

    static func sessionIdentity(_ file: URL, source: UsageSource) -> String {
        switch source {
        case .grok, .copilot, .dsh, .trae, .cline, .roo:
            return usageHash(file.deletingLastPathComponent().lastPathComponent)
        case .kimi:
            let parts = file.pathComponents
            if let index = parts.lastIndex(of: "agents"), index > 0 { return usageHash(parts[index - 1]) }
            return usageHash(file.deletingLastPathComponent().lastPathComponent)
        default: return usageHash(file.deletingPathExtension().lastPathComponent)
        }
    }
}
