import Foundation

// MARK: - Expanded Tier-2 AI Storage, Per-Model Ollama & Mole-Inspired Hygiene Scanners

extension AIStorageScanner {
    // MARK: 1. Expanded AI Agent Sessions, Extension Tasks & Media Outputs

    internal static func scanExpandedAgentSessionsAndOutputs(
        homeDirectory: URL,
        now: Date,
        minItemBytes: UInt64,
        isCancelled: (() -> Bool)?
    ) -> [AIStorageGovernanceItem] {
        var items: [AIStorageGovernanceItem] = []

        // (a) Claude Code historical project transcripts (`~/.claude/projects`) — protects `memory/` & 1h active sessions
        if isCancelled?() == true { return items }
        let claudeProjects = homeDirectory.appendingPathComponent(".claude/projects", isDirectory: true)
        if let canonical = SafeDirectorySweeper.verifiedCanonicalDirectory(claudeProjects) {
            let plan = SessionActivityResolver.planUnits(
                category: .claudeSessions,
                canonicalRoot: canonical,
                homeDirectory: homeDirectory,
                now: now,
                isCancelled: isCancelled
            )
            if plan.totalBytes >= minItemBytes {
                items.append(AIStorageGovernanceItem(
                    id: "claude-code-sessions",
                    category: .claudeSessions,
                    titleZh: "Claude Code 会话日志",
                    titleEn: "Claude Code Transcripts",
                    detailZh: "\(plan.totalUnitCount) 个会话 · 按最后活跃计算（保护 memory 与近期对话）",
                    detailEn: "\(plan.totalUnitCount) sessions · by last activity (memory & <1h protected)",
                    symbol: "terminal",
                    bytes: plan.totalBytes,
                    itemCount: plan.totalUnitCount,
                    rootPath: canonical.path,
                    actionMode: .cleanableWithAgeFilter,
                    owningAppName: "Claude Code",
                    bytesOlderThan7Days: plan.bytesOlderThan7Days,
                    bytesOlderThan30Days: plan.bytesOlderThan30Days,
                    largestSingleFileBytes: plan.largestFileBytes,
                    newestModifiedAt: plan.newestActivityAt
                ))
            }
        }

        // (b) OpenCode session & diff snapshots (`~/.local/share/opencode/storage`)
        if isCancelled?() == true { return items }
        let opencodeStorage = homeDirectory.appendingPathComponent(".local/share/opencode/storage", isDirectory: true)
        if let canonical = SafeDirectorySweeper.verifiedCanonicalDirectory(opencodeStorage) {
            let plan = SessionActivityResolver.planUnits(
                category: .opencodeSessions,
                canonicalRoot: canonical,
                homeDirectory: homeDirectory,
                now: now,
                isCancelled: isCancelled
            )
            if plan.totalBytes >= minItemBytes {
                items.append(AIStorageGovernanceItem(
                    id: "opencode-sessions",
                    category: .opencodeSessions,
                    titleZh: "OpenCode 历史会话快照",
                    titleEn: "OpenCode Session Storage",
                    detailZh: "\(plan.totalUnitCount) 个会话 · 按最后活跃时间计算",
                    detailEn: "\(plan.totalUnitCount) sessions · by last activity",
                    symbol: "chevron.left.forwardslash.chevron.right",
                    bytes: plan.totalBytes,
                    itemCount: plan.totalUnitCount,
                    rootPath: canonical.path,
                    actionMode: .cleanableWithAgeFilter,
                    owningAppName: "OpenCode",
                    bytesOlderThan7Days: plan.bytesOlderThan7Days,
                    bytesOlderThan30Days: plan.bytesOlderThan30Days,
                    largestSingleFileBytes: plan.largestFileBytes,
                    newestModifiedAt: plan.newestActivityAt
                ))
            }
        }

        // (c) Cline / Roo Code extension task histories inside AI IDEs
        let extensionTaskSpecs: [(id: String, agent: String, extFolder: String)] = [
            ("cline", "Cline", "saoudrizwan.claude-dev"),
            ("roo-code", "Roo Code", "rooveterinaryinc.roo-cline"),
        ]
        for ide in AIEcosystemCatalog.workspaceStorageTargets {
            for spec in extensionTaskSpecs {
                if isCancelled?() == true { return items }
                let tasksDir = homeDirectory.appendingPathComponent(
                    "Library/Application Support/\(ide.folder)/User/globalStorage/\(spec.extFolder)/tasks",
                    isDirectory: true
                )
                guard let canonical = SafeDirectorySweeper.verifiedCanonicalDirectory(tasksDir) else { continue }
                let plan = SessionActivityResolver.planUnits(
                    category: .agentExtensionTasks,
                    canonicalRoot: canonical,
                    homeDirectory: homeDirectory,
                    now: now,
                    isCancelled: isCancelled
                )
                guard plan.totalBytes >= minItemBytes else { continue }
                items.append(AIStorageGovernanceItem(
                    id: "agent-tasks-\(ide.id)-\(spec.id)",
                    category: .agentExtensionTasks,
                    titleZh: "\(ide.name) · \(spec.agent) 任务归档",
                    titleEn: "\(ide.name) · \(spec.agent) Task History",
                    detailZh: "\(plan.totalUnitCount) 个任务会话 · 按最后活跃时间计算",
                    detailEn: "\(plan.totalUnitCount) task sessions · by last activity",
                    symbol: "list.bullet.rectangle",
                    bytes: plan.totalBytes,
                    itemCount: plan.totalUnitCount,
                    rootPath: canonical.path,
                    actionMode: .cleanableWithAgeFilter,
                    owningAppName: ide.name,
                    blockingBundleIDs: ide.bundleIDs,
                    bytesOlderThan7Days: plan.bytesOlderThan7Days,
                    bytesOlderThan30Days: plan.bytesOlderThan30Days,
                    largestSingleFileBytes: plan.largestFileBytes,
                    newestModifiedAt: plan.newestActivityAt
                ))
            }
        }

        // (d) ComfyUI generated media outputs (strictly non-TCC paths; never touch `~/Documents` to avoid TCC prompts)
        for (idx, rel) in ["Library/Application Support/ComfyUI/output", "ComfyUI/output"].enumerated() {
            if isCancelled?() == true { return items }
            let outDir = homeDirectory.appendingPathComponent(rel, isDirectory: true)
            guard let canonical = SafeDirectorySweeper.verifiedCanonicalDirectory(outDir) else { continue }
            let plan = SessionActivityResolver.planUnits(
                category: .comfyuiOutputs,
                canonicalRoot: canonical,
                homeDirectory: homeDirectory,
                now: now,
                isCancelled: isCancelled
            )
            guard plan.totalBytes >= minItemBytes else { continue }
            items.append(AIStorageGovernanceItem(
                id: idx == 0 ? "comfyui-app-outputs" : "comfyui-outputs",
                category: .comfyuiOutputs,
                titleZh: "ComfyUI 生成媒体产物",
                titleEn: "ComfyUI Generated Media",
                detailZh: "\(plan.totalUnitCount) 个图像与视频生成结果",
                detailEn: "\(plan.totalUnitCount) generated image & video files",
                symbol: "sparkles.rectangle.stack",
                bytes: plan.totalBytes,
                itemCount: plan.totalUnitCount,
                rootPath: canonical.path,
                actionMode: .cleanableWithAgeFilter,
                owningAppName: "ComfyUI",
                blockingBundleIDs: ["org.comfy.comfyui", "com.comfy.comfyui"],
                bytesOlderThan7Days: plan.bytesOlderThan7Days,
                bytesOlderThan30Days: plan.bytesOlderThan30Days,
                largestSingleFileBytes: plan.largestFileBytes,
                newestModifiedAt: plan.newestActivityAt
            ))
        }

        // (e) Claude Desktop Computer-Use VM bundles (`~/Library/Application Support/Claude/vm_bundles` -> revealOnly)
        if isCancelled?() == true { return items }
        let vmBundles = homeDirectory.appendingPathComponent("Library/Application Support/Claude/vm_bundles", isDirectory: true)
        if let canonical = SafeDirectorySweeper.verifiedCanonicalDirectory(vmBundles) {
            let stats = collectRegularFileStats(in: canonical, now: now, isCancelled: isCancelled)
            if stats.totalBytes >= max(minItemBytes, 100 * 1_048_576) {
                items.append(AIStorageGovernanceItem(
                    id: "claude-vm-bundles",
                    category: .databaseBloat,
                    titleZh: "Claude Computer-Use 虚拟机镜像",
                    titleEn: "Claude Computer-Use VM Bundles",
                    detailZh: "沙箱虚拟机镜像 · 仅提供访达定位",
                    detailEn: "Sandbox VM bundles · reveal in Finder only",
                    symbol: "desktopcomputer",
                    bytes: stats.totalBytes,
                    itemCount: stats.fileCount,
                    rootPath: canonical.path,
                    actionMode: .revealOnly,
                    owningAppName: "Claude",
                    newestModifiedAt: stats.newestModifiedAt
                ))
            }
        }

        return items
    }

    // MARK: 2. Per-Model Ollama Manifests, Expanded Model Stores & Cross-Store Duplicate Detection

    internal static func scanExpandedLocalModels(
        homeDirectory: URL,
        now: Date,
        minModelBytes: UInt64,
        isCancelled: (() -> Bool)?
    ) -> [AIStorageGovernanceItem] {
        // Parse per-model Ollama manifests first so we never double-count `~/.ollama/models/blobs`.
        let ollamaModels = scanPerModelOllamaManifests(
            homeDirectory: homeDirectory,
            now: now,
            minModelBytes: minModelBytes,
            isCancelled: isCancelled
        )

        var models = scanBaseLocalModels(
            homeDirectory: homeDirectory,
            now: now,
            minModelBytes: minModelBytes,
            includeFallbackOllamaAggregate: ollamaModels.isEmpty,
            isCancelled: isCancelled
        )
        models.append(contentsOf: ollamaModels)

        // Whisper / MacWhisper / Superwhisper local speech models
        let voiceStores: [(id: String, titleZh: String, titleEn: String, rel: String, app: String?, bundles: [String])] = [
            ("whisper-cache-models", "Whisper 语音识别模型", "Whisper Speech Models", ".cache/whisper", nil, []),
            ("macwhisper-models", "MacWhisper 本地语音模型", "MacWhisper Speech Models", "Library/Application Support/MacWhisper/models", "MacWhisper", ["com.goodsnooze.macwhisper"]),
            ("superwhisper-models", "Superwhisper 本地语音模型", "Superwhisper Speech Models", "Library/Application Support/superwhisper/models", "Superwhisper", ["com.superduper.superwhisper"]),
            ("pytorch-hub-checkpoints", "PyTorch Hub 预训练权重", "PyTorch Hub Checkpoints", ".cache/torch/hub/checkpoints", nil, []),
            ("gpt4all-models", "GPT4All 本地模型库", "GPT4All Local Models", "Library/Application Support/nomic.ai/GPT4All", "GPT4All", ["io.gpt4all", "nomic.ai.gpt4all"]),
        ]
        for store in voiceStores {
            if isCancelled?() == true { return models }
            let dir = homeDirectory.appendingPathComponent(store.rel, isDirectory: true)
            guard let canonical = SafeDirectorySweeper.verifiedCanonicalDirectory(dir) else { continue }
            let stats = collectRegularFileStats(in: canonical, now: now, isCancelled: isCancelled)
            guard stats.totalBytes >= minModelBytes else { continue }
            models.append(AIStorageGovernanceItem(
                id: store.id,
                category: .localModel,
                titleZh: store.titleZh,
                titleEn: store.titleEn,
                detailZh: "\(stats.fileCount) 个模型权重文件",
                detailEn: "\(stats.fileCount) model weight files",
                symbol: "waveform",
                bytes: stats.totalBytes,
                itemCount: stats.fileCount,
                rootPath: canonical.path,
                actionMode: .cleanableWhole,
                owningAppName: store.app,
                blockingBundleIDs: store.bundles,
                newestModifiedAt: stats.newestModifiedAt,
                modelIdentifier: store.id
            ))
        }

        // Jan per-model directories (`~/jan/models/<model>`)
        let janRoot = homeDirectory.appendingPathComponent("jan/models", isDirectory: true)
        if let canonicalJan = SafeDirectorySweeper.verifiedCanonicalDirectory(janRoot),
           let entries = try? FileManager.default.contentsOfDirectory(
               at: canonicalJan,
               includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
               options: [.skipsSubdirectoryDescendants]
           ) {
            for entry in entries {
                if isCancelled?() == true { return models }
                guard let canonicalModel = SafeDirectorySweeper.verifiedCanonicalDirectory(entry) else { continue }
                let stats = collectRegularFileStats(in: canonicalModel, now: now, isCancelled: isCancelled)
                guard stats.totalBytes >= minModelBytes else { continue }
                let name = entry.lastPathComponent
                models.append(AIStorageGovernanceItem(
                    id: "jan-model-\(name)",
                    category: .localModel,
                    titleZh: "Jan 模型 · \(name)",
                    titleEn: "Jan Model · \(name)",
                    detailZh: "Jan 本地大模型权重",
                    detailEn: "Jan local LLM weights",
                    symbol: "cpu",
                    bytes: stats.totalBytes,
                    itemCount: stats.fileCount,
                    rootPath: canonicalModel.path,
                    actionMode: .cleanableWhole,
                    owningAppName: "Jan",
                    blockingBundleIDs: ["jan.ai.app", "ai.jan.jan"],
                    newestModifiedAt: stats.newestModifiedAt,
                    modelIdentifier: name
                ))
            }
        }

        // Draw Things container models (revealOnly so sandboxed container index stays consistent)
        let drawThingsDir = homeDirectory.appendingPathComponent(
            "Library/Containers/com.liuliu.draw-things/Data/Documents/Models",
            isDirectory: true
        )
        if let canonicalDT = SafeDirectorySweeper.verifiedCanonicalDirectory(drawThingsDir) {
            let stats = collectRegularFileStats(in: canonicalDT, now: now, isCancelled: isCancelled)
            if stats.totalBytes >= minModelBytes {
                models.append(AIStorageGovernanceItem(
                    id: "draw-things-models",
                    category: .localModel,
                    titleZh: "Draw Things 图像生成模型",
                    titleEn: "Draw Things Diffusion Models",
                    detailZh: "\(stats.fileCount) 个扩散模型文件 · 建议在应用内或访达管理",
                    detailEn: "\(stats.fileCount) diffusion model files · inspect in Finder",
                    symbol: "paintbrush.pointed",
                    bytes: stats.totalBytes,
                    itemCount: stats.fileCount,
                    rootPath: canonicalDT.path,
                    actionMode: .revealOnly,
                    owningAppName: "Draw Things",
                    newestModifiedAt: stats.newestModifiedAt
                ))
            }
        }

        annotateDuplicateModels(&models, homeDirectory: homeDirectory)
        return models
    }

    internal static func scanPerModelOllamaManifests(
        homeDirectory: URL,
        now: Date,
        minModelBytes: UInt64,
        isCancelled: (() -> Bool)?
    ) -> [AIStorageGovernanceItem] {
        let manifestsRoot = homeDirectory.appendingPathComponent(".ollama/models/manifests", isDirectory: true)
        let blobsRoot = homeDirectory.appendingPathComponent(".ollama/models/blobs", isDirectory: true)
        guard let canonicalManifests = SafeDirectorySweeper.verifiedCanonicalDirectory(manifestsRoot),
              let canonicalBlobs = SafeDirectorySweeper.verifiedCanonicalDirectory(blobsRoot),
              let enumerator = FileManager.default.enumerator(
                  at: canonicalManifests,
                  includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey],
                  options: []
              ) else {
            return []
        }

        var items: [AIStorageGovernanceItem] = []
        let prefixPath = canonicalManifests.path.hasSuffix("/") ? canonicalManifests.path : canonicalManifests.path + "/"

        for case let manifestURL as URL in enumerator {
            if isCancelled?() == true { return items }
            guard let vals = try? manifestURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey]),
                  vals.isSymbolicLink != true,
                  vals.isRegularFile == true else {
                continue
            }
            let canonicalManifest = manifestURL.resolvingSymlinksInPath().standardizedFileURL
            guard canonicalManifest.path.hasPrefix(prefixPath) else { continue }
            let relPath = String(canonicalManifest.path.dropFirst(prefixPath.count))
            let parts = relPath.split(separator: "/").map(String.init)
            guard parts.count >= 3,
                  let tag = formatOllamaModelTag(manifestPathComponents: parts),
                  let digests = parseOllamaManifestDigests(at: canonicalManifest),
                  !digests.isEmpty else {
                continue
            }

            var modelBytes: UInt64 = 0
            var layerCount = 0
            var newest = vals.contentModificationDate
            for digest in digests {
                let blobName = digest.replacingOccurrences(of: ":", with: "-")
                let blobURL = canonicalBlobs.appendingPathComponent(blobName, isDirectory: false)
                guard let bVals = try? blobURL.resourceValues(forKeys: SafeDirectorySweeper.fileSizeResourceKeys),
                      bVals.isSymbolicLink != true,
                      bVals.isRegularFile == true else {
                    continue
                }
                modelBytes &+= SafeDirectorySweeper.reclaimableRegularFileBytes(values: bVals)
                layerCount += 1
                if let m = bVals.contentModificationDate, newest == nil || m > newest! {
                    newest = m
                }
            }
            guard modelBytes >= minModelBytes else { continue }
            let days = newest.map { max(0, Int(now.timeIntervalSince($0) / 86_400)) } ?? 0
            items.append(AIStorageGovernanceItem(
                id: "ollama-model-\(tag)",
                category: .ollamaModel,
                titleZh: "Ollama · \(tag)",
                titleEn: "Ollama · \(tag)",
                detailZh: days > 0 ? "Ollama 模型 · \(days) 天前拉取（通过 Ollama 安全卸载）" : "Ollama 模型（通过 Ollama 安全卸载）",
                detailEn: days > 0 ? "Ollama model · pulled \(days)d ago (safe API removal)" : "Ollama model (safe API removal)",
                symbol: "cpu",
                bytes: modelBytes,
                itemCount: max(1, layerCount),
                rootPath: canonicalManifest.path,
                actionMode: .cleanableWhole,
                owningAppName: "Ollama",
                newestModifiedAt: newest,
                modelIdentifier: tag
            ))
        }
        return items
    }

    internal static func formatOllamaModelTag(manifestPathComponents parts: [String]) -> String? {
        // Standard Ollama layout: `registry.ollama.ai/library/qwen2.5/14b` -> `qwen2.5:14b`
        // Custom namespace: `registry.ollama.ai/user/model/tag` -> `user/model:tag`
        // Third-party registry: `hf.co/org/repo/tag` -> `hf.co/org/repo:tag`
        guard parts.count >= 3 else { return nil }
        let registry = parts[0]
        let tag = parts.last!
        let middle = Array(parts.dropFirst().dropLast())
        guard !middle.isEmpty, !tag.isEmpty else { return nil }
        if registry == "registry.ollama.ai" {
            if middle.count == 2 && middle[0] == "library" {
                return "\(middle[1]):\(tag)"
            }
            return "\(middle.joined(separator: "/")):\(tag)"
        }
        return "\(registry)/\(middle.joined(separator: "/")):\(tag)"
    }

    internal static func parseOllamaManifestDigests(at url: URL) -> Set<String>? {
        guard let data = try? Data(contentsOf: url),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        var digests: Set<String> = []
        if let config = json["config"] as? [String: Any],
           let d = config["digest"] as? String,
           d.hasPrefix("sha256:") {
            digests.insert(d)
        }
        if let layers = json["layers"] as? [[String: Any]] {
            for layer in layers {
                if let d = layer["digest"] as? String, d.hasPrefix("sha256:") {
                    digests.insert(d)
                }
            }
        }
        return digests
    }

    public static func removeOllamaModel(tag: String) -> Bool {
        let trimmed = tag.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("-") else { return false }

        // 1. Prefer official local loopback Ollama HTTP API (`DELETE http://127.0.0.1:11434/api/delete`)
        // so Ollama safely decrements shared blob references without orphan layers.
        if let body = try? JSONSerialization.data(withJSONObject: ["name": trimmed]) {
            let okBox = LockedResultFlag()
            let sem = DispatchSemaphore(value: 0)
            var req = URLRequest(url: URL(string: "http://127.0.0.1:11434/api/delete")!)
            req.httpMethod = "DELETE"
            req.timeoutInterval = 3.0
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = body
            let cfg = URLSessionConfiguration.ephemeral
            cfg.timeoutIntervalForRequest = 3.0
            cfg.timeoutIntervalForResource = 3.0
            cfg.connectionProxyDictionary = [:]
            let session = URLSession(configuration: cfg)
            session.dataTask(with: req) { _, response, error in
                if error == nil, let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) {
                    okBox.setTrue()
                }
                sem.signal()
            }.resume()
            _ = sem.wait(timeout: .now() + 3.5)
            session.finishTasksAndInvalidate()
            if okBox.value { return true }
        }

        // 2. Fallback to `ollama rm <tag>` CLI when daemon is offline or CLI manages local store directly.
        let searchDirs = CLIPathResolver.enrichedSearchDirectories()
        if let ollamaBin = CLIPathResolver.findExecutable("ollama", in: searchDirs),
           BoundedCommandRunner.run(executable: ollamaBin, arguments: ["rm", trimmed], timeoutSeconds: 8.0) != nil {
            return true
        }
        return false
    }

    /// Normalizes model identifiers like `Qwen/Qwen2.5-Coder-7B-Instruct-GGUF` and `qwen2.5-coder:7b`
    /// into a canonical signature (`qwen2.5-coder::7b`) to flag duplicate weights across Ollama/HF/LM Studio/ModelScope.
    internal static func normalizedModelSignature(_ rawIdentifier: String) -> String? {
        let lastSegment = rawIdentifier
            .lowercased()
            .split(separator: "/")
            .last
            .map(String.init) ?? rawIdentifier.lowercased()
        let cleaned = lastSegment
            .replacingOccurrences(of: ":", with: "-")
            .replacingOccurrences(of: "_", with: "-")

        let tokens = cleaned.split(separator: "-").map(String.init)
        guard !tokens.isEmpty else { return nil }

        let noiseWords: Set<String> = [
            "instruct", "chat", "gguf", "mlx", "awq", "gptq", "fp16", "bf16", "fp8",
            "4bit", "8bit", "q4", "q5", "q6", "q8", "k", "m", "s", "l", "0", "1", "hf", "it",
        ]
        var paramToken: String?
        var familyTokens: [String] = []

        for token in tokens {
            if paramToken == nil,
               token.range(of: #"^\d+(\.\d+)?b$"#, options: .regularExpression) != nil {
                paramToken = token
                continue
            }
            if token.range(of: #"^q[2-8]"#, options: .regularExpression) != nil { continue }
            if noiseWords.contains(token) { continue }
            familyTokens.append(token)
        }

        guard let size = paramToken, !familyTokens.isEmpty else { return nil }
        let family = familyTokens.joined(separator: "").replacingOccurrences(of: ".", with: "")
        return "\(family)::\(size)"
    }

    private static func annotateDuplicateModels(_ items: inout [AIStorageGovernanceItem], homeDirectory: URL) {
        func storeKind(for id: String) -> String {
            if id.hasPrefix("ollama-") { return "ollama" }
            if id.hasPrefix("hf-") { return "hf" }
            if id.hasPrefix("lmstudio-") { return "lmstudio" }
            if id.hasPrefix("jan-") { return "jan" }
            if id.hasPrefix("modelscope-") { return "modelscope" }
            return id
        }

        var storesBySignature: [String: Set<String>] = [:]
        for item in items {
            guard let ident = item.modelIdentifier,
                  let sig = normalizedModelSignature(ident) else {
                continue
            }
            storesBySignature[sig, default: []].insert(storeKind(for: item.id))
        }

        // Also inspect ModelScope child directory names (even though ModelScope itself stays `.revealOnly`)
        let msRoot = homeDirectory.appendingPathComponent(".cache/modelscope/hub", isDirectory: true)
        if let canonicalMS = SafeDirectorySweeper.verifiedCanonicalDirectory(msRoot),
           let orgs = try? FileManager.default.contentsOfDirectory(at: canonicalMS, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsSubdirectoryDescendants]) {
            for org in orgs {
                if let sig = normalizedModelSignature(org.lastPathComponent) {
                    storesBySignature[sig, default: []].insert("modelscope")
                }
                if let repos = try? FileManager.default.contentsOfDirectory(at: org, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsSubdirectoryDescendants]) {
                    for repo in repos {
                        if let sig = normalizedModelSignature(repo.lastPathComponent) {
                            storesBySignature[sig, default: []].insert("modelscope")
                        }
                    }
                }
            }
        }

        let duplicateSignatures = Set(storesBySignature.compactMap { $0.value.count >= 2 ? $0.key : nil })
        guard !duplicateSignatures.isEmpty else { return }

        for idx in items.indices {
            guard let ident = items[idx].modelIdentifier,
                  let sig = normalizedModelSignature(ident),
                  duplicateSignatures.contains(sig) else {
                continue
            }
            items[idx].isDuplicateModel = true
            if !items[idx].detailZh.contains("跨软件重复") {
                items[idx].detailZh = "跨软件重复模型 · " + items[idx].detailZh
            }
            if !items[idx].detailEn.lowercased().contains("duplicate across") {
                items[idx].detailEn = "Duplicate across stores · " + items[idx].detailEn
            }
        }
    }

    // MARK: 3. Mole-Inspired Hygiene Scanners (Uninstalled AI App Orphans, Stale Installers & Cold Project Artifacts)

    internal struct InstalledDesktopAppsIndex {
        var appBaseNames: Set<String> = []
        var bundleIDs: Set<String> = []
    }

    internal static func buildInstalledDesktopAppsIndex(
        homeDirectory: URL,
        includeSystemAppRoots: Bool = true
    ) -> InstalledDesktopAppsIndex {
        var index = InstalledDesktopAppsIndex()
        var appRoots: [URL] = [
            homeDirectory.appendingPathComponent("Applications", isDirectory: true),
        ]
        if includeSystemAppRoots {
            appRoots.insert(URL(fileURLWithPath: "/System/Applications", isDirectory: true), at: 0)
            appRoots.insert(URL(fileURLWithPath: "/Applications", isDirectory: true), at: 0)
        }
        let fm = FileManager.default

        func indexAppBundle(_ url: URL) {
            guard url.pathExtension.lowercased() == "app" else { return }
            index.appBaseNames.insert(url.deletingPathExtension().lastPathComponent.lowercased())
            let plistURL = url.appendingPathComponent("Contents/Info.plist", isDirectory: false)
            if let dict = NSDictionary(contentsOf: plistURL),
               let bid = (dict["CFBundleIdentifier"] as? String)?.lowercased(),
               !bid.isEmpty {
                index.bundleIDs.insert(bid)
            }
        }

        for root in appRoots {
            guard let entries = try? fm.contentsOfDirectory(
                at: root,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            ) else {
                continue
            }
            for entry in entries {
                if entry.pathExtension.lowercased() == "app" {
                    indexAppBundle(entry)
                } else if entry.pathExtension.isEmpty,
                          let subEntries = try? fm.contentsOfDirectory(
                              at: entry,
                              includingPropertiesForKeys: [.isDirectoryKey],
                              options: [.skipsHiddenFiles]
                          ) {
                    for sub in subEntries where sub.pathExtension.lowercased() == "app" {
                        indexAppBundle(sub)
                    }
                }
            }
        }
        return index
    }

    internal static func isDesktopAppCurrentlyInstalledOrShared(
        _ desc: AIDesktopAppDescriptor,
        homeDirectory: URL,
        includeSystemAppRoots: Bool = true,
        cliSearchDirectories: [String]? = nil,
        precomputedAppsIndex: InstalledDesktopAppsIndex? = nil
    ) -> Bool {
        // 1. Protect any directory shared with a still-installed standalone CLI (`~/.cursor` + `cursor-agent`, etc.)
        let resolvedCLIDirs = cliSearchDirectories ?? CLIPathResolver.enrichedSearchDirectories(homeDirectory: homeDirectory)
        for cliBin in desc.sharedWithCLIBinaries {
            if CLIPathResolver.findExecutable(cliBin, in: resolvedCLIDirs) != nil {
                return true
            }
        }

        // 2. Match against single-pass installed `.app` index
        let appIndex = precomputedAppsIndex ?? buildInstalledDesktopAppsIndex(
            homeDirectory: homeDirectory,
            includeSystemAppRoots: includeSystemAppRoots
        )
        if !desc.appNames.isDisjoint(with: appIndex.appBaseNames) {
            return true
        }
        if !desc.bundleIDs.isDisjoint(with: appIndex.bundleIDs) {
            return true
        }
        return false
    }

    internal static func scanUninstalledAppOrphans(
        homeDirectory: URL,
        now: Date,
        minItemBytes: UInt64,
        includeSystemAppRoots: Bool = true,
        cliSearchDirectories: [String]? = nil,
        activeBundleIDsOverride: Set<String>? = nil,
        isCancelled: (() -> Bool)?
    ) -> [AIStorageGovernanceItem] {
        var items: [AIStorageGovernanceItem] = []
        guard let activeBundles = activeBundleIDsOverride ?? ProcessBundleIdentifierProvider().activeBundleIdentifiers() else {
            return items
        }
        let activeLower = Set(activeBundles.map { $0.lowercased() })
        let resolvedCLIDirs = cliSearchDirectories ?? CLIPathResolver.enrichedSearchDirectories(homeDirectory: homeDirectory)
        var lazyAppsIndex: InstalledDesktopAppsIndex?

        for desc in AIEcosystemCatalog.desktopApps where !desc.exclusiveOrphanPaths.isEmpty {
            if isCancelled?() == true { return items }
            if !desc.bundleIDs.isDisjoint(with: activeLower) { continue }

            // Fast stat pre-filter: skip `/Applications` lookup completely unless at least one candidate orphan directory exists!
            let existingCandidates: [(idx: Int, url: URL)] = desc.exclusiveOrphanPaths.enumerated().compactMap { idx, relPath in
                let candidate = homeDirectory.appendingPathComponent(relPath, isDirectory: true)
                guard let canonical = SafeDirectorySweeper.verifiedCanonicalDirectory(candidate) else { return nil }
                return (idx, canonical)
            }
            guard !existingCandidates.isEmpty else { continue }

            if lazyAppsIndex == nil {
                lazyAppsIndex = buildInstalledDesktopAppsIndex(
                    homeDirectory: homeDirectory,
                    includeSystemAppRoots: includeSystemAppRoots
                )
            }
            if isDesktopAppCurrentlyInstalledOrShared(
                desc,
                homeDirectory: homeDirectory,
                includeSystemAppRoots: includeSystemAppRoots,
                cliSearchDirectories: resolvedCLIDirs,
                precomputedAppsIndex: lazyAppsIndex
            ) {
                continue
            }

            for (idx, canonical) in existingCandidates {
                if isCancelled?() == true { return items }
                let stats = collectRegularFileStats(in: canonical, now: now, isCancelled: isCancelled)
                guard stats.totalBytes >= minItemBytes else { continue }
                // Extra safety: require orphan directory untouched for >= 3 days so mid-reinstall apps are never flagged
                if let newest = stats.newestModifiedAt, now.timeIntervalSince(newest) < 3.0 * 86_400.0 {
                    continue
                }
                let suffix = idx == 0 ? "" : "-\(idx)"
                items.append(AIStorageGovernanceItem(
                    id: "uninstalled-orphan-\(desc.id)\(suffix)",
                    category: .uninstalledAppOrphan,
                    titleZh: "\(desc.displayName) 已卸载应用残留",
                    titleEn: "\(desc.displayName) Uninstalled App Leftovers",
                    detailZh: "未检测到 \(desc.displayName).app · \(canonical.lastPathComponent) 残留可移至废纸篓",
                    detailEn: "\(desc.displayName).app not installed · leftover \(canonical.lastPathComponent)",
                    symbol: "trash.square",
                    bytes: stats.totalBytes,
                    itemCount: stats.fileCount,
                    rootPath: canonical.path,
                    actionMode: .cleanableWhole,
                    owningAppName: desc.displayName,
                    blockingBundleIDs: Array(desc.bundleIDs),
                    newestModifiedAt: stats.newestModifiedAt
                ))
            }
        }
        return items
    }

    internal static func scanStaleDownloadInstallers(
        homeDirectory: URL,
        now: Date,
        minItemBytes: UInt64,
        staleDays: Int = 7,
        isCancelled: (() -> Bool)?
    ) -> [AIStorageGovernanceItem] {
        // Strictly scan non-TCC `~/Library/Caches/Homebrew/downloads` (never `~/Downloads`, which triggers macOS TCC prompts
        // and blocks background threads when the host app lacks `NSDownloadsFolderUsageDescription`).
        let brewDownloadsDir = homeDirectory.appendingPathComponent("Library/Caches/Homebrew/downloads", isDirectory: true)
        guard let canonicalDownloads = SafeDirectorySweeper.verifiedCanonicalDirectory(brewDownloadsDir),
              let entries = try? FileManager.default.contentsOfDirectory(
                  at: canonicalDownloads,
                  includingPropertiesForKeys: Array(SafeDirectorySweeper.fileSizeResourceKeys),
                  options: [.skipsSubdirectoryDescendants, .skipsHiddenFiles]
              ) else {
            return []
        }

        let cutoff = now.addingTimeInterval(-Double(max(1, staleDays)) * 86_400.0)
        var items: [AIStorageGovernanceItem] = []

        for entry in entries {
            if isCancelled?() == true { return items }
            let name = entry.lastPathComponent
            let lower = name.lowercased()
            let ext = entry.pathExtension.lowercased()
            let isInstallerArchive = ext == "dmg" || ext == "pkg" || ext == "zip" || lower.hasSuffix(".tar.gz") || lower.hasSuffix(".tbz")
            guard isInstallerArchive else { continue }

            let matchesKnownToken = AIEcosystemCatalog.knownInstallerTokens.contains { token in
                lower.contains(token)
            }
            guard matchesKnownToken else { continue }

            guard let vals = try? entry.resourceValues(forKeys: SafeDirectorySweeper.fileSizeResourceKeys),
                  vals.isSymbolicLink != true,
                  vals.isRegularFile == true,
                  let modified = vals.contentModificationDate,
                  modified < cutoff else {
                continue
            }
            let bytes = SafeDirectorySweeper.reclaimableRegularFileBytes(values: vals)
            guard bytes >= minItemBytes else { continue }
            let canonicalFile = entry.resolvingSymlinksInPath().standardizedFileURL
            guard SafeDirectorySweeper.isStrictlyInside(canonicalFile, base: canonicalDownloads) else { continue }

            let displayName = name.components(separatedBy: "--").last ?? name
            let days = max(1, Int(now.timeIntervalSince(modified) / 86_400))
            let fileHex = deterministicFNV1aHex(canonicalFile.path)
            items.append(AIStorageGovernanceItem(
                id: "stale-installer-\(displayName.lowercased())-\(fileHex)",
                category: .staleInstaller,
                titleZh: "过期安装包缓存 · \(displayName)",
                titleEn: "Stale Cached Installer · \(displayName)",
                detailZh: "Homebrew 下载缓存 \(days) 天前的安装包 · 可移至废纸篓",
                detailEn: "Cached installer (\(days)d old) · safe to Trash",
                symbol: "arrow.down.doc",
                bytes: bytes,
                itemCount: 1,
                rootPath: canonicalFile.path,
                actionMode: .cleanableWhole,
                newestModifiedAt: modified
            ))
        }
        return items
    }

    internal static func scanColdProjectArtifacts(
        homeDirectory: URL,
        now: Date,
        minItemBytes: UInt64,
        coldDays: Int = 30,
        isCancelled: (() -> Bool)?
    ) -> [AIStorageGovernanceItem] {
        // Strictly non-TCC developer workspace roots (never `~/Desktop` or `~/Documents` to guarantee zero TCC prompts)
        let workspaceRoots = [
            "Developer", "Projects", "Code", "workspace", "work", "GitHub", "Repos",
        ]
        let artifactRules: [(dirName: String, markers: [String], labelZh: String, labelEn: String)] = [
            (".venv", ["pyproject.toml", "requirements.txt", "uv.lock", "Pipfile"], "Python 虚拟环境", "Python virtualenv"),
            ("venv", ["pyproject.toml", "requirements.txt", "uv.lock", "Pipfile"], "Python 虚拟环境", "Python virtualenv"),
            ("node_modules", ["package.json"], "Node 依赖目录", "Node dependencies"),
            ("target", ["Cargo.toml"], "Rust 编译产物", "Rust build target"),
            (".build", ["Package.swift"], "Swift 编译产物", "Swift build directory"),
        ]

        let coldCutoff = now.addingTimeInterval(-Double(max(7, coldDays)) * 86_400.0)
        let thresholdBytes = max(minItemBytes, 80 * 1_048_576)
        let fm = FileManager.default
        var seenProjects: Set<String> = []
        var items: [AIStorageGovernanceItem] = []

        func inspectCandidateProject(_ projectDir: URL, allowedBase: URL) {
            guard let canonicalProject = SafeDirectorySweeper.verifiedCanonicalDirectory(projectDir),
                  SafeDirectorySweeper.isStrictlyInside(canonicalProject, base: allowedBase),
                  seenProjects.insert(canonicalProject.path).inserted else {
                return
            }

            // Never flag a project whose root or top-level source indicators were modified within `coldDays`
            if let pVals = try? canonicalProject.resourceValues(forKeys: [.contentModificationDateKey]),
               let pMod = pVals.contentModificationDate,
               pMod >= coldCutoff {
                return
            }
            for probe in [".git/HEAD", ".git/index", "package.json", "pyproject.toml", "Cargo.toml", "Package.swift", "src", "Sources"] {
                let probeURL = canonicalProject.appendingPathComponent(probe)
                if let vals = try? probeURL.resourceValues(forKeys: [.contentModificationDateKey]),
                   let m = vals.contentModificationDate,
                   m >= coldCutoff {
                    return
                }
            }
            if hasRecentProjectSourceActivity(in: canonicalProject, since: coldCutoff, isCancelled: isCancelled) {
                return
            }

            for rule in artifactRules {
                if isCancelled?() == true { return }
                let hasMarker = rule.markers.contains { marker in
                    fm.fileExists(atPath: canonicalProject.appendingPathComponent(marker).path)
                }
                guard hasMarker else { continue }
                let artifactURL = canonicalProject.appendingPathComponent(rule.dirName, isDirectory: true)
                guard let canonicalArtifact = SafeDirectorySweeper.verifiedCanonicalDirectory(artifactURL),
                      SafeDirectorySweeper.isStrictlyInside(canonicalArtifact, base: canonicalProject) else {
                    continue
                }
                let stats = collectRegularFileStats(in: canonicalArtifact, now: now, isCancelled: isCancelled)
                guard stats.totalBytes >= thresholdBytes else { continue }
                if let newest = stats.newestModifiedAt, newest >= coldCutoff {
                    continue
                }
                let projectName = canonicalProject.lastPathComponent
                let days = stats.newestModifiedAt.map { max(coldDays, Int(now.timeIntervalSince($0) / 86_400)) } ?? coldDays
                let slug = "\(projectName)-\(rule.dirName)".lowercased().replacingOccurrences(of: "/", with: "-")
                let pathHex = deterministicFNV1aHex(canonicalArtifact.path)
                items.append(AIStorageGovernanceItem(
                    id: "cold-artifact-\(slug)-\(pathHex)",
                    category: .coldProjectArtifact,
                    titleZh: "闲置项目依赖 · \(projectName)/\(rule.dirName)",
                    titleEn: "Cold Project · \(projectName)/\(rule.dirName)",
                    detailZh: "\(rule.labelZh) · 项目已 \(days) 天未改动（随时可重装重建）",
                    detailEn: "\(rule.labelEn) · untouched for \(days)d (recreatable)",
                    symbol: "archivebox.circle",
                    bytes: stats.totalBytes,
                    itemCount: stats.fileCount,
                    rootPath: canonicalArtifact.path,
                    actionMode: .cleanableWhole,
                    newestModifiedAt: stats.newestModifiedAt
                ))
            }
        }

        for relRoot in workspaceRoots {
            if isCancelled?() == true { return items }
            let rootURL = homeDirectory.appendingPathComponent(relRoot, isDirectory: true)
            guard let canonicalRoot = SafeDirectorySweeper.verifiedCanonicalDirectory(rootURL),
                  let level1 = try? fm.contentsOfDirectory(
                      at: canonicalRoot,
                      includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                      options: [.skipsSubdirectoryDescendants, .skipsHiddenFiles]
                  ) else {
                continue
            }
            for dir1 in level1 {
                if isCancelled?() == true { return items }
                guard let v1 = try? dir1.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                      v1.isSymbolicLink != true,
                      v1.isDirectory == true else {
                    continue
                }
                inspectCandidateProject(dir1, allowedBase: canonicalRoot)

                // Depth 2 (e.g. `~/Developer/client/my-agent-app`)
                if let level2 = try? fm.contentsOfDirectory(
                    at: dir1,
                    includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                    options: [.skipsSubdirectoryDescendants, .skipsHiddenFiles]
                ) {
                    let skipContainerNames: Set<String> = ["node_modules", "venv", "target", "Pods", "DerivedData"]
                    if skipContainerNames.contains(dir1.lastPathComponent) { continue }
                    for dir2 in level2 {
                        if isCancelled?() == true { return items }
                        guard let v2 = try? dir2.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                              v2.isSymbolicLink != true,
                              v2.isDirectory == true else {
                            continue
                        }
                        inspectCandidateProject(dir2, allowedBase: canonicalRoot)
                    }
                }
            }
        }
        return items
    }

    /// Bounded check across non-artifact source files so editing a nested file (e.g. `src/components/Button.tsx`,
    /// which does not update `src/` or project root `mtime` on APFS) still marks the project as recently active.
    private static func hasRecentProjectSourceActivity(
        in projectRoot: URL,
        since coldCutoff: Date,
        isCancelled: (() -> Bool)?
    ) -> Bool {
        let excludedDirs: Set<String> = [
            "node_modules", ".venv", "venv", "target", ".build", ".git", "Pods", "DerivedData", "dist", "build", ".next",
        ]
        guard let enumerator = FileManager.default.enumerator(
            at: projectRoot,
            includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey],
            options: []
        ) else {
            return false
        }
        var checkedFiles = 0
        for case let entry as URL in enumerator {
            if isCancelled?() == true { return true }
            let name = entry.lastPathComponent
            if name == ".DS_Store" { continue }
            guard let vals = try? entry.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey]) else {
                continue
            }
            if vals.isSymbolicLink == true {
                enumerator.skipDescendants()
                continue
            }
            if vals.isDirectory == true {
                if excludedDirs.contains(name) {
                    enumerator.skipDescendants()
                }
                continue
            }
            guard vals.isRegularFile == true else { continue }
            checkedFiles += 1
            if let mod = vals.contentModificationDate, mod >= coldCutoff {
                return true
            }
            if checkedFiles >= 2_500 {
                break
            }
        }
        return false
    }

    /// Deterministic 32-bit FNV-1a hex suffix so row IDs & `IgnoredItemsStore` whitelist keys stay 100% stable across restarts.
    internal static func deterministicFNV1aHex(_ text: String) -> String {
        var hash: UInt32 = 0x811C_9DC5
        for byte in text.utf8 {
            hash ^= UInt32(byte)
            hash &*= 0x0100_0193
        }
        return String(format: "%08x", hash)
    }
}

private final class LockedResultFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var ok = false
    func setTrue() { lock.withLock { ok = true } }
    var value: Bool { lock.withLock { ok } }
}
