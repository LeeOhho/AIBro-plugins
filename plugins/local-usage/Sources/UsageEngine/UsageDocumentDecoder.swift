import AIBroDomain
import Foundation

enum UsageDocumentDecoder {
    static func entries(_ document: Any, source: UsageSource, cursor: inout UsageLogCursor) throws -> [[String: Any]] {
        if let object = document as? [String: Any] {
            if let session = UsageValue.string(object["sessionId"] ?? object["id"]) { cursor.session = usageHash(session) }
            if let project = UsageValue.project((object["directories"] as? [String])?.first ?? object["cwd"]) { cursor.project = project }
            switch source {
            case .amp: return try amp(object, cursor: &cursor)
            case .opencode: return [object]
            case .gemini, .qwen: return object["messages"] as? [[String: Any]] ?? object["history"] as? [[String: Any]] ?? []
            default: throw UsageReadError.incompatible
            }
        }
        if [.cline, .roo].contains(source), let entries = document as? [[String: Any]] { return entries }
        throw UsageReadError.incompatible
    }

    /// Adapt thread ledgers into accounting-only entries. Ledger events win over mirrored message usage.
    private static func amp(_ object: [String: Any], cursor: inout UsageLogCursor) throws -> [[String: Any]] {
        let messages = object["messages"] as? [[String: Any]] ?? []
        var entries: [[String: Any]] = []
        let candidate = UsageValue.at(object, "usageLedger.events") as? [[String: Any]]
        let ledger = candidate?.isEmpty == false ? candidate : nil
        var messageTimes: [Int: Any] = [:]
        if let ledger {
            for (index, event) in ledger.enumerated() {
                let time = event["timestamp"]
                if let to = event["toMessageId"] as? Int, let time { messageTimes[to] = time }
                if let from = event["fromMessageId"] as? Int, let time, messageTimes[from] == nil { messageTimes[from] = time }
                guard let tokens = event["tokens"] as? [String: Any] else { continue }
                var usage = tokens
                if let to = event["toMessageId"] as? Int, messages.indices.contains(to), let detail = messages[to]["usage"] as? [String: Any] {
                    usage["cacheReadInputTokens"] = detail["cacheReadInputTokens"]
                    usage["cacheCreationInputTokens"] = detail["cacheCreationInputTokens"]
                }
                entries.append(["type": "amp_usage", "id": "ledger-\(index)", "timestamp": time ?? NSNull(),
                    "model": event["model"] ?? "未标注模型", "usage": usage])
            }
        }
        for (index, message) in messages.enumerated() {
            let time = message["timestamp"] ?? messageTimes[index] ?? object["created"] ?? NSNull()
            let identity = UsageValue.string(message["id"]) ?? String(index)
            entries.append(["type": "amp_message", "id": identity, "timestamp": time, "role": message["role"] ?? ""])
            if ledger == nil, let usage = message["usage"] as? [String: Any] {
                entries.append(["type": "amp_usage", "id": "message-\(identity)", "timestamp": time,
                    "model": usage["model"] ?? message["model"] ?? "未标注模型", "usage": usage])
            }
        }
        return entries
    }

    static func kiro(_ data: Data) throws -> UsageDecoded {
        var result = UsageDecoded()
        guard let line = String(data: data, encoding: .utf8), line.contains("GetUsageLimitsCommand") else { return result }
        guard line.count >= 24, let brace = line.firstIndex(of: "{"),
              let object = try JSONSerialization.jsonObject(with: Data(line[brace...].utf8)) as? [String: Any],
              object["commandName"] as? String == "GetUsageLimitsCommand",
              let output = object["output"] as? [String: Any] else { return result }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX"); formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        formatter.isLenient = false
        guard let date = formatter.date(from: String(line.prefix(23))) else { throw UsageReadError.incompatible }
        let breakdowns = output["usageBreakdownList"] as? [[String: Any]] ?? output["usageBreakdowns"] as? [[String: Any]] ?? []
        var periods: [String: Double] = [:]
        for entry in breakdowns {
            let resource = (entry["resourceType"] as? String ?? entry["type"] as? String ?? "").uppercased()
            let unit = (entry["unit"] as? String ?? "").uppercased()
            guard resource == "CREDIT", unit == "INVOCATIONS" else { continue }
            let values = ["currentUsageWithPrecision", "currentUsage", "freeTrialInfo.currentUsageWithPrecision",
                          "freeTrialInfo.currentUsage", "freeTrialUsage.currentUsage"].compactMap { UsageValue.at(entry, $0) as? NSNumber }
            guard let cumulative = values.map(\.doubleValue).filter({ $0.isFinite && $0 >= 0 }).max(),
                  let period = UsageValue.string(entry["nextDateReset"] ?? entry["resetDate"] ?? output["nextDateReset"] ?? output["resetDate"]) else {
                throw UsageReadError.incompatible
            }
            periods[period] = max(periods[period] ?? 0, cumulative)
        }
        for (period, cumulative) in periods {
            result.credits.append(UsageCredit(id: usageHash("\(period)|\(date.timeIntervalSince1970)|\(cumulative)"),
                date: date, period: period, cumulative: cumulative))
        }
        return result
    }
}

extension UsageMonitor {
    nonisolated static func readUsageDocumentStatic(_ file: URL) throws -> Any {
        try JSONSerialization.jsonObject(with: readUsageDataStatic(file))
    }

    nonisolated static func readUsageDataStatic(_ file: URL) throws -> Data {
        try UsageDatabase.checkPath(file)
        let handle = try UsageDatabase.inputHandle(file, pathChecked: true)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: 32 * 1_024 * 1_024 + 1) ?? Data()
        guard data.count <= 32 * 1_024 * 1_024 else { throw UsageReadError.budget }
        return data
    }

    func readUsageDocument(_ file: URL) throws -> Any {
        try Self.readUsageDocumentStatic(file)
    }

    func readUsageData(_ file: URL) throws -> Data {
        try Self.readUsageDataStatic(file)
    }

    func collectDocument(_ file: URL, source: UsageSource, deadline: UInt64 = DispatchTime.now().uptimeNanoseconds + 2_000_000_000) throws -> UsageReadBatch {
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        let modified = (attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let fileFingerprint = "\(attributes[.systemFileNumber] ?? 0)|\(attributes[.size] ?? 0)|\(modified)"
        try UsageDatabase.checkPath(file)
        let fingerprint = fileFingerprint + (try companionFingerprint(file, source: source))
        let key = usageHash("document-v2|" + source.rawValue + file.path)
        var cursor = try database.readCursor(key) ?? UsageLogCursor()
        if cursor.signature == fingerprint, cursor.offset == 0 { return UsageReadBatch(incomplete: cursor.incomplete) }
        if let horizonCutoff = horizonFastSkipCutoff(), modified > 0, modified < horizonCutoff, !cursor.incomplete {
            cursor.offset = 0; cursor.signature = fingerprint; cursor.boundaryHash = ""
            try database.commit([], cursor: cursor, id: key, replace: true)
            return UsageReadBatch(incomplete: false, pending: false, didRead: false)
        }
        if cursor.boundaryHash != fingerprint {
            cursor = UsageLogCursor()
            cursor.session = UsageSourcePaths.sessionIdentity(file, source: source)
            cursor.generation = UUID().uuidString
            cursor.boundaryHash = fingerprint
        }
        try applyCompanion(file, source: source, cursor: &cursor)
        let data = try readUsageData(file)
        let entries = try UsageDocumentDecoder.entries(JSONSerialization.jsonObject(with: data), source: source, cursor: &cursor)
        var decoded = UsageDecoded()
        let start = Int(cursor.offset)
        guard start <= entries.count else { throw UsageReadError.incompatible }
        var end = start
        while end < entries.count {
            try Task.checkCancellation()
            if end > start && ((end - start) & 255) == 0 && DispatchTime.now().uptimeNanoseconds >= deadline { break }
            cursor.position = end
            do { decoded.merge(try UsageAdditionalLogs.decode(entries[end], source: source, cursor: &cursor)) }
            catch { cursor.incomplete = true }
            end += 1
        }
        let finished = end == entries.count
        cursor.offset = finished ? 0 : UInt64(end)
        if finished { cursor.signature = fingerprint }
        try database.commit(decoded.records, cursor: cursor, id: key, replace: true, activities: decoded.activities, speed: decoded.speed,
                            sweep: finished && !cursor.incomplete)
        return UsageReadBatch(bytes: data.count, incomplete: cursor.incomplete, pending: !finished, didRead: true)
    }

    func usageFingerprint(_ file: URL) throws -> String {
        try UsageDatabase.checkPath(file)
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        return "\(attributes[.systemFileNumber] ?? 0)|\(attributes[.size] ?? 0)|\((attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)"
    }

    nonisolated static func companionFilesStatic(_ file: URL, source: UsageSource) -> [URL] {
        let folder = file.deletingLastPathComponent()
        switch source {
        case .grok: return [folder.appendingPathComponent("summary.json")]
        case .trae: return [folder.appendingPathComponent("session.json"), folder.appendingPathComponent("traces.jsonl")]
        case .droid: return [file.deletingPathExtension().appendingPathExtension("settings.json")]
        case .cline:
            return [folder.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("state/taskHistory.json")]
        case .roo:
            return [folder.appendingPathComponent("history_item.json"), folder.deletingLastPathComponent().appendingPathComponent("_index.json")]
        default: return []
        }
    }

    func companionFingerprint(_ file: URL, source: UsageSource) throws -> String {
        try Self.companionFilesStatic(file, source: source).filter { FileManager.default.fileExists(atPath: $0.path) }
            .map { try usageFingerprint($0) }.joined(separator: "|")
    }

    func applyCompanion(_ file: URL, source: UsageSource, cursor: inout UsageLogCursor) throws {
        try Self.applyCompanionStatic(file, source: source, cursor: &cursor)
    }

    nonisolated static func applyCompanionStatic(_ file: URL, source: UsageSource, cursor: inout UsageLogCursor) throws {
        for companion in companionFilesStatic(file, source: source) where FileManager.default.fileExists(atPath: companion.path) {
            if companion.pathExtension == "jsonl" {
                let data = try readUsageDataStatic(companion)
                var categories = Set<String>()
                for raw in data.split(separator: 10) {
                    try Task.checkCancellation()
                    guard let entry = try? JSONSerialization.jsonObject(with: Data(raw)) as? [String: Any],
                          let tags = entry["tags"] as? [[String: Any]],
                          let category = tags.first(where: { $0["key"] as? String == "span.category" })?["value"] as? String,
                          tags.contains(where: { ($0["key"] as? String)?.hasPrefix("usage.") == true }) else { continue }
                    categories.insert(category)
                }
                cursor.traceCategory = !categories.isDisjoint(with: ["model.stream.eino", "model.generate"]) ? "primary" :
                    categories.contains("model.real_call") ? "model.real_call" : "model.call"
                continue
            }
            let document = try readUsageDocumentStatic(companion)
            let object: [String: Any]
            if let entries = document as? [[String: Any]] {
                object = entries.first { UsageValue.string($0["id"]) == file.deletingLastPathComponent().lastPathComponent } ?? [:]
            } else if let entry = document as? [String: Any] {
                if let tasks = entry["tasks"] as? [[String: Any]] {
                    object = tasks.first { UsageValue.string($0["id"]) == file.deletingLastPathComponent().lastPathComponent } ?? [:]
                } else { object = entry }
            } else { throw UsageReadError.incompatible }
            let metadata = object["metadata"] as? [String: Any] ?? [:]
            let project = UsageValue.at(object, "info.cwd") ?? UsageValue.at(object, "info.git_root_dir") ??
                metadata["cwd"] ?? object["cwdOnTaskInitialization"] ?? object["shadowGitConfigWorkTree"] ?? object["workspace"] ?? object["cwd"]
            if let project = UsageValue.project(project) { cursor.project = project }
            if let model = UsageValue.string(object["current_model_id"] ?? metadata["model_name"] ?? object["modelId"] ?? object["model"]) {
                cursor.model = String(model.prefix(160))
            }
        }
    }

    func appendDroidUsage(_ file: URL, cursor: UsageLogCursor, fileModified: Date? = nil, result: inout UsageDecoded) throws {
        try Self.appendDroidUsageStatic(file, cursor: cursor, fileModified: fileModified, result: &result)
    }

    /// Resolves Factory Droid custom model IDs (`custom:<id>`) aligned with Magpie's `droidModelName`:
    /// looks up `customModels[].model` in `<factoryRoot>/settings.json`, else strips `custom:` and trailing slot suffix.
    nonisolated static func resolveDroidModelName(_ raw: String, sessionFile: URL) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "droid" }
        guard trimmed.hasPrefix("custom:") else { return trimmed }

        // Locate `<factoryRoot>/settings.json` relative to the session file (`<factoryRoot>/sessions/...`)
        var dir = sessionFile.deletingLastPathComponent()
        var factoryRoot: URL?
        for _ in 0..<4 {
            if dir.lastPathComponent == "sessions" {
                factoryRoot = dir.deletingLastPathComponent()
                break
            }
            let parent = dir.deletingLastPathComponent()
            if parent.path == dir.path { break }
            dir = parent
        }
        if let factoryRoot {
            let globalSettings = factoryRoot.appendingPathComponent("settings.json")
            if FileManager.default.fileExists(atPath: globalSettings.path),
               let rawData = try? readUsageDataStatic(globalSettings),
               let jsonObj = (try? JSONSerialization.jsonObject(with: rawData) as? [String: Any])
                    ?? (try? JSONSerialization.jsonObject(with: stripJSONCComments(rawData)) as? [String: Any]),
               let customModels = jsonObj["customModels"] as? [[String: Any]] {
                for entry in customModels {
                    if let id = entry["id"] as? String, id == trimmed,
                       let model = (entry["model"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                       !model.isEmpty {
                        return model
                    }
                }
            }
        }

        let withoutPrefix = String(trimmed.dropFirst("custom:".count))
        if let regex = try? NSRegularExpression(pattern: #"(\-\[[^\]]*\])?\-\d+$"#) {
            let range = NSRange(withoutPrefix.startIndex..<withoutPrefix.endIndex, in: withoutPrefix)
            let stripped = regex.stringByReplacingMatches(in: withoutPrefix, range: range, withTemplate: "")
            if !stripped.isEmpty { return stripped }
        }
        return withoutPrefix.isEmpty ? trimmed : withoutPrefix
    }

    private nonisolated static func stripJSONCComments(_ data: Data) -> Data {
        guard let text = String(data: data, encoding: .utf8) else { return data }
        var out = ""
        out.reserveCapacity(text.count)
        let chars = Array(text)
        var i = 0
        var inString = false
        var escaped = false
        while i < chars.count {
            let c = chars[i]
            if inString {
                out.append(c)
                if escaped { escaped = false }
                else if c == "\\" { escaped = true }
                else if c == "\"" { inString = false }
                i += 1
                continue
            }
            if c == "\"" {
                inString = true
                out.append(c)
                i += 1
                continue
            }
            if c == "/" && i + 1 < chars.count && chars[i + 1] == "/" {
                i += 2
                while i < chars.count && chars[i] != "\n" { i += 1 }
                continue
            }
            if c == "/" && i + 1 < chars.count && chars[i + 1] == "*" {
                i += 2
                while i + 1 < chars.count && !(chars[i] == "*" && chars[i + 1] == "/") { i += 1 }
                i = min(chars.count, i + 2)
                continue
            }
            out.append(c)
            i += 1
        }
        return Data(out.utf8)
    }

    nonisolated static func appendDroidUsageStatic(_ file: URL, cursor: UsageLogCursor, fileModified: Date? = nil, result: inout UsageDecoded) throws {
        let settings = file.deletingPathExtension().appendingPathExtension("settings.json")
        guard FileManager.default.fileExists(atPath: settings.path) else { return }
        // Magpie `calls_droid.go`: attribute the session's running total to its last message timestamp (fallback file mtime),
        // so ongoing multi-day sessions show up in rolling 24h.
        guard let date = cursor.lastTime ?? cursor.firstTime ?? fileModified else { return }
        guard let object = try readUsageDocumentStatic(settings) as? [String: Any], let usage = object["tokenUsage"] as? [String: Any] else { return }
        let output = try UsageValue.count(usage, "outputTokens")
        let thinking = (usage["thinkingTokens"] == nil || usage["thinkingTokens"] is NSNull)
            ? nil
            : try UsageValue.count(usage, "thinkingTokens")
        let outputIncludesReasoning = (thinking ?? 0) <= output
        let tokens = try UsageValue.tokens(
            usage,
            input: "inputTokens",
            output: "outputTokens",
            read: "cacheReadTokens",
            write: "cacheCreationTokens",
            reasoning: "thinkingTokens",
            inputIncludesCache: false,
            outputIncludesReasoning: outputIncludesReasoning
        )
        if tokens.total > 0 {
            let rawModel = UsageValue.string(object["model"]) ?? cursor.model
            let resolvedModel = String(resolveDroidModelName(rawModel, sessionFile: file).prefix(160))
            let transcriptID = usageHash(file.deletingPathExtension().lastPathComponent)
            result.records.append(UsageRecord(source: .droid, eventID: usageHash(transcriptID + "|summary"), date: date,
                model: resolvedModel, tokens: tokens, project: cursor.project, session: cursor.session))
        }
    }
}
