import Darwin
import Foundation

// MARK: - MCP Server Process Graph, Orphan Reclamation, Multi-Engine Runtime Probes & VRAM Unload

public enum ProcessAndMCPAnalyzer {
    /// Analyzes a full `ps` process table (`pid`, `ppid`, `command`) to discover running MCP Server subtrees,
    /// attribute each MCP server to its parent AI IDE/CLI host, collapse wrapper->worker (`npx` -> `node`) pairs
    /// into one logical instance, and pinpoint orphaned MCP processes (`ppid <= 1`) left behind after IDE exit.
    public static func analyzeMCPTopology(
        processes: [ProcessSnapshot],
        orphanFirstSeenByPID: inout [Int32: Date],
        now: Date = .now
    ) -> MCPTopologySnapshot {
        guard !processes.isEmpty else {
            orphanFirstSeenByPID.removeAll()
            return .empty
        }

        let byPID = Dictionary(uniqueKeysWithValues: processes.map { ($0.pid, $0) })

        // Step 1: Identify every candidate MCP server process
        var mcpNamesByPID: [Int32: String] = [:]
        for proc in processes where proc.pid > 100 && !proc.state.uppercased().hasPrefix("Z") {
            if let serverName = extractMCPServerName(name: proc.name, command: proc.command) {
                mcpNamesByPID[proc.pid] = serverName
            }
        }
        guard !mcpNamesByPID.isEmpty else {
            orphanFirstSeenByPID.removeAll()
            return .empty
        }

        // Step 2: Collapse child MCP processes into their topmost MCP ancestor (`npx @playwright/mcp` -> `node cli.js`)
        func rootMCPPID(for pid: Int32) -> Int32 {
            var current = pid
            var visited: Set<Int32> = [pid]
            for _ in 0..<8 {
                guard let proc = byPID[current], proc.ppid > 1 else { break }
                if visited.contains(proc.ppid) { break }
                visited.insert(proc.ppid)
                if mcpNamesByPID[proc.ppid] != nil {
                    current = proc.ppid
                } else {
                    break
                }
            }
            return current
        }

        struct GroupAcc {
            let rootPID: Int32
            var serverName: String
            var rssBytes: UInt64 = 0
            var cpuPercent: Double = 0
            var processCount: Int = 0
        }

        var groups: [Int32: GroupAcc] = [:]
        for (pid, name) in mcpNamesByPID {
            guard let proc = byPID[pid] else { continue }
            let root = rootMCPPID(for: pid)
            let rootName = mcpNamesByPID[root] ?? name
            var acc = groups[root] ?? GroupAcc(rootPID: root, serverName: rootName)
            // Prefer more specific child binary name if root was just generic `mcp`
            if acc.serverName == "mcp" && name != "mcp" {
                acc.serverName = name
            }
            acc.rssBytes &+= proc.rssBytes
            acc.cpuPercent += proc.cpuPercent
            acc.processCount += 1
            groups[root] = acc
        }

        // Step 3: Walk `ppid` ancestors above `rootPID` to resolve owning AI host or classify as `ppid == 1` orphan
        var currentOrphanPIDs: Set<Int32> = []
        var instances: [MCPServerInstanceSnapshot] = []

        for acc in groups.values {
            guard let rootProc = byPID[acc.rootPID] else { continue }
            let hostName = resolveOwningHostName(startingAbove: rootProc, byPID: byPID)
            let isOrphan = rootProc.ppid <= 1 && hostName == nil

            let orphanDuration: TimeInterval
            if isOrphan {
                currentOrphanPIDs.insert(acc.rootPID)
                let firstSeen = orphanFirstSeenByPID[acc.rootPID] ?? now
                orphanFirstSeenByPID[acc.rootPID] = firstSeen
                orphanDuration = max(0, now.timeIntervalSince(firstSeen))
            } else {
                orphanDuration = 0
            }

            instances.append(MCPServerInstanceSnapshot(
                pid: acc.rootPID,
                serverName: acc.serverName,
                hostAppName: hostName,
                rssBytes: acc.rssBytes,
                cpuPercent: acc.cpuPercent,
                processCount: acc.processCount,
                isOrphan: isOrphan,
                orphanDurationSeconds: orphanDuration
            ))
        }

        // Prune exited/adopted PIDs from orphan tracker
        orphanFirstSeenByPID = orphanFirstSeenByPID.filter { currentOrphanPIDs.contains($0.key) }

        let sorted = instances.sorted { lhs, rhs in
            if lhs.isOrphan != rhs.isOrphan { return lhs.isOrphan && !rhs.isOrphan }
            if lhs.rssBytes != rhs.rssBytes { return lhs.rssBytes > rhs.rssBytes }
            return lhs.serverName < rhs.serverName
        }
        return MCPTopologySnapshot(servers: sorted)
    }

    /// Extracts a clean MCP server identifier if `command` represents an actual MCP server process.
    /// Rejects main IDE / browser / renderer bundles that merely pass `--mcp-config` flags to themselves.
    public static func extractMCPServerName(name: String, command: String) -> String? {
        let lowerName = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let lowerCmd = command.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lowerCmd.isEmpty else { return nil }

        // Exclude AI Bro's own plugins & main Electron/AppKit app binaries / GPU / Renderer helpers
        if lowerCmd.contains("aibro-plugin-") || lowerName.hasPrefix("aibro") {
            return nil
        }
        if let appBundle = TelemetryAlgorithms.extractAppBundleName(fromCommand: command)?.lowercased() {
            // Processes living inside `Foo.app/Contents/...` are IDE/App binaries unless running node/python on an external MCP script
            if !lowerName.hasPrefix("node") && !lowerName.hasPrefix("python") && !lowerName.hasPrefix("bun") && !lowerName.hasPrefix("deno") {
                return nil
            }
            if lowerCmd.contains("--type=renderer")
                || lowerCmd.contains("--type=gpu-process")
                || lowerCmd.contains("--type=utility")
                || lowerCmd.contains("extensionhost") {
                return nil
            }
            _ = appBundle
        }

        // Check tokens in command line for explicit MCP package/script names
        let tokens = command.split(whereSeparator: \.isWhitespace).map(String.init)
        for rawTok in tokens {
            if rawTok.hasPrefix("-") { continue }
            let clean = rawTok.trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
            let lower = clean.lowercased()

            // 1. `@modelcontextprotocol/server-filesystem` or `@playwright/mcp`
            if lower.contains("@modelcontextprotocol/") {
                let tail = clean.components(separatedBy: "@modelcontextprotocol/").last ?? clean
                let stripped = stripPackageVersionSuffix(tail)
                    .replacingOccurrences(of: "server-", with: "")
                return stripped.isEmpty ? "mcp-server" : stripped
            }
            if lower.hasPrefix("@"), lower.contains("/"), lower.contains("mcp") {
                let parts = clean.split(separator: "/")
                if parts.count >= 2 {
                    let scope = String(parts[0].dropFirst())
                    let pkg = stripPackageVersionSuffix(String(parts[1]))
                    return pkg == "mcp" ? "\(scope)-mcp" : pkg
                }
            }
            if lower.contains("node_modules/@"), lower.contains("mcp") {
                let segs = clean.split(separator: "/").map(String.init)
                if let nmIdx = segs.lastIndex(where: { $0.lowercased() == "node_modules" }),
                   nmIdx + 2 < segs.count,
                   segs[nmIdx + 1].hasPrefix("@") {
                    let scope = String(segs[nmIdx + 1].dropFirst())
                    let pkg = stripPackageVersionSuffix(segs[nmIdx + 2])
                    if scope.lowercased().contains("mcp") || pkg.lowercased().contains("mcp") {
                        return pkg.lowercased() == "mcp" ? "\(scope)-mcp" : pkg
                    }
                }
            }

            // 2. Binary / script basename containing `-mcp`, `_mcp`, `mcp-`, `mcp_`
            let base = ((clean as NSString).lastPathComponent as NSString).deletingPathExtension
            let baseLower = base.lowercased()
            if baseLower == "index" || baseLower == "cli" || baseLower == "main" || baseLower == "server" {
                // Inspect parent folder name (e.g. `.../node_modules/playwright-mcp/dist/cli.js`)
                if lower.contains("mcp") {
                    for seg in clean.split(separator: "/").reversed().dropFirst() {
                        let s = String(seg)
                        let sl = s.lowercased()
                        if sl == "dist" || sl == "build" || sl == "bin" || sl == "src" || sl == "lib" { continue }
                        if sl.contains("mcp") {
                            return stripPackageVersionSuffix(s)
                        }
                    }
                }
                continue
            }
            if baseLower.hasSuffix("-mcp")
                || baseLower.hasSuffix("_mcp")
                || baseLower.hasPrefix("mcp-server-")
                || baseLower.hasPrefix("mcp_server_")
                || baseLower == "mcp-server" {
                return stripPackageVersionSuffix(base)
            }
        }

        return nil
    }

    /// Politely terminates confirmed current-user orphaned MCP processes (`ppid == 1`), re-verifying live `/bin/ps`
    /// ownership and `ppid == 1` immediately before sending `SIGTERM` (zero `SIGKILL`, zero non-orphan risk).
    public static func reclaimOrphanMCPProcesses(
        candidatePIDs: Set<Int32>? = nil,
        minOrphanAgeSeconds: TimeInterval = 0,
        orphanFirstSeenByPID: [Int32: Date] = [:],
        now: Date = .now,
        signalSender: (Int32, Int32) -> Int32 = { Darwin.kill($0, $1) }
    ) -> (reclaimedCount: Int, reclaimedBytes: UInt64, reclaimedNames: [String]) {
        let currentUID = Darwin.getuid()
        guard let psData = BoundedCommandRunner.run(
            executable: "/bin/ps",
            arguments: ["-axo", "uid=,pid=,ppid=,rss=,comm=,args="],
            timeoutSeconds: 3.0
        ) else {
            return (0, 0, [])
        }
        let text = String(decoding: psData, as: UTF8.self)
        var count = 0
        var bytes: UInt64 = 0
        var names: [String] = []

        for rawLine in text.split(whereSeparator: \.isNewline) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { continue }
            let cols = trimmed.split(maxSplits: 5, omittingEmptySubsequences: true, whereSeparator: \.isWhitespace)
            guard cols.count >= 5,
                  let uid = uid_t(cols[0]), uid == currentUID,
                  let pid = Int32(cols[1]), pid > 100,
                  let ppid = Int32(cols[2]), ppid == 1,
                  let rssKB = UInt64(cols[3]) else {
                continue
            }
            if let filter = candidatePIDs, !filter.contains(pid) {
                continue
            }
            if minOrphanAgeSeconds > 0 {
                guard let firstSeen = orphanFirstSeenByPID[pid],
                      now.timeIntervalSince(firstSeen) >= minOrphanAgeSeconds else {
                    continue
                }
            }
            let comm = String(cols[4])
            let args = cols.count >= 6 ? String(cols[5]) : comm
            guard let serverName = extractMCPServerName(name: comm, command: args) else {
                continue
            }
            if signalSender(pid, SIGTERM) == 0 {
                count += 1
                bytes &+= rssKB * 1_024
                if !names.contains(serverName) {
                    names.append(serverName)
                }
            }
        }
        return (count, bytes, names)
    }

    // MARK: OpenAI-Compatible Local Inference Endpoint Parser (`/v1/models` for LM Studio / llama.cpp / MLX / Jan)

    public static func parseOpenAIModelsResponse(_ data: Data) -> [LocalAIModelSnapshot] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let list = root["data"] as? [[String: Any]] else {
            return []
        }
        var out: [LocalAIModelSnapshot] = []
        for item in list {
            guard let id = (item["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !id.isEmpty else {
                continue
            }
            // LM Studio optionally attaches `state: "loaded" | "not-loaded"` — keep only loaded when state is present!
            if let state = (item["state"] as? String)?.lowercased(), state != "loaded" {
                continue
            }
            // Ignore embedding/catalog entries if `loaded` boolean is explicitly false
            if let loaded = item["loaded"] as? Bool, !loaded {
                continue
            }
            let size = (item["size"] as? NSNumber)?.uint64Value ?? 0
            out.append(LocalAIModelSnapshot(name: id, sizeBytes: size, vramBytes: size))
        }
        return Array(out.prefix(6))
    }

    /// Politely unloads resident models from Ollama Unified Memory by sending `keep_alive: 0` to loopback `:11434`.
    public static func unloadOllamaModels(modelNames: [String]) -> (unloadedCount: Int, failedNames: [String]) {
        let targets = modelNames.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        guard !targets.isEmpty,
              let generateURL = URL(string: "http://127.0.0.1:11434/api/generate") else {
            return (0, targets)
        }

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 4.0
        config.timeoutIntervalForResource = 5.0
        config.connectionProxyDictionary = [:] // Strictly direct loopback — never route through system proxy!
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }

        var unloaded = 0
        var failed: [String] = []

        for model in targets {
            var req = URLRequest(url: generateURL)
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try? JSONSerialization.data(withJSONObject: [
                "model": model,
                "keep_alive": 0,
                "prompt": "",
                "stream": false,
            ])

            let sem = DispatchSemaphore(value: 0)
            final class OKBox: @unchecked Sendable { var ok = false }
            let box = OKBox()
            session.dataTask(with: req) { _, resp, err in
                if err == nil, let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) {
                    box.ok = true
                }
                sem.signal()
            }.resume()
            _ = sem.wait(timeout: .now() + 4.5)

            if box.ok {
                unloaded += 1
            } else {
                // Fallback to `ollama stop <model>` CLI if available
                let searchDirs = CLIPathResolver.enrichedSearchDirectories()
                if let ollamaBin = CLIPathResolver.findExecutable("ollama", in: searchDirs),
                   BoundedCommandRunner.run(executable: ollamaBin, arguments: ["stop", model], timeoutSeconds: 4.0) != nil {
                    unloaded += 1
                } else {
                    failed.append(model)
                }
            }
        }
        return (unloaded, failed)
    }

    // MARK: Private Ancestor & String Helpers

    private static func resolveOwningHostName(
        startingAbove proc: ProcessSnapshot,
        byPID: [Int32: ProcessSnapshot]
    ) -> String? {
        var curPPID = proc.ppid
        var visited: Set<Int32> = [proc.pid]
        for _ in 0..<12 {
            guard curPPID > 1, !visited.contains(curPPID) else { break }
            visited.insert(curPPID)
            guard let parent = byPID[curPPID] else { break }

            if let appName = TelemetryAlgorithms.extractAppBundleName(fromCommand: parent.command) {
                return appName
            }
            let lower = parent.name.lowercased()
            let cmdBase = ((parent.command.split(separator: " ").first.map(String.init) ?? parent.name) as NSString)
                .lastPathComponent.lowercased()
            for candidate in [lower, cmdBase] {
                if candidate == "claude" { return "Claude Code" }
                if candidate == "codex" { return "Codex" }
                if candidate == "gemini" { return "Gemini CLI" }
                if candidate == "opencode" { return "OpenCode" }
                if candidate == "magpie" { return "Magpie" }
                if candidate == "goose" { return "Goose" }
                if candidate == "cursor-agent" || candidate == "cursor" { return "Cursor" }
                if candidate == "zed" { return "Zed" }
                if candidate == "agy" || candidate == "antigravity" { return "Antigravity" }
            }
            curPPID = parent.ppid
        }
        return nil
    }

    private static func stripPackageVersionSuffix(_ raw: String) -> String {
        // Strip trailing `@1.2.3` or `@latest`
        if let atIdx = raw.lastIndex(of: "@"), atIdx != raw.startIndex {
            return String(raw[..<atIdx])
        }
        return raw
    }
}
