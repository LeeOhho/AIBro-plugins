import AIBroDomain
import Foundation
import SQLite3

extension UsageMonitor {
    /// zCode `model_usage` 的 decode 速度 只采用可证明的行：`status='completed'`、
    /// 模型请求本身落的首 token 时刻；没有首次 token 的 row 不做降级平均。
    /// 按完成时间维护 60 秒回看水位，处理在途行到完成态的迁移；行 ID 幂等去重。
    private func collectZCodeSpeed(_ reader: UsageReadOnlySQLite, file: URL) throws -> [UsageSpeedRow] {
        let watermarkID = "speed-watermark|zcode|" + file.path
        let lookBack: Double = 60_000
        let saved = try database.read(Double.self, table: "usage_settings", id: watermarkID)
        guard try !reader.columns("model_usage").isEmpty else { return [] }
        let statement = try reader.prepare("""
            SELECT id,model_id,session_id,started_at,first_token_at,completed_at,output_tokens
            FROM model_usage
            WHERE status='completed' AND output_tokens>0 AND completed_at IS NOT NULL AND completed_at>?
            AND query_source IN ('main_turn','subagent')
            """)
        defer { sqlite3_finalize(statement) }
        let beginMs = Int64(max(0, (saved ?? 0) - lookBack))
        sqlite3_bind_int64(statement, 1, beginMs)
        var rows: [UsageSpeedRow] = []
        var newest: Double = saved ?? 0
        let sessionIdColumnIndex: Int32 = 2
        while true {
            let code = sqlite3_step(statement)
            if code == SQLITE_DONE { break }
            guard code == SQLITE_ROW else { throw UsageReadError.incompatible }
            let completedMs = sqlite3_column_int64(statement, 5)
            let firstTokenMs = sqlite3_column_int64(statement, 4)
            let startedMs = sqlite3_column_int64(statement, 3)
            let outputTokens = sqlite3_column_int64(statement, 6)
            guard completedMs > 0, firstTokenMs > 0, firstTokenMs < completedMs, outputTokens > 0 else { continue }
            let model: String
            if sqlite3_column_type(statement, 1) != SQLITE_NULL, let pointer = sqlite3_column_text(statement, 1) {
                model = String(cString: pointer)
            } else { model = "未标注模型" }
            var session: String?
            if sqlite3_column_type(statement, sessionIdColumnIndex) != SQLITE_NULL, let pointer = sqlite3_column_text(statement, sessionIdColumnIndex) {
                session = usageHash(String(cString: pointer))
            }
            let idPointer = sqlite3_column_text(statement, 0)
            let id = idPointer.map { String(cString: $0) } ?? "row-\(completedMs)-\(outputTokens)"
            rows.append(UsageSpeedRow(
                id: usageHash("zcode-speed|" + id), source: .zcode,
                date: Date(timeIntervalSince1970: Double(completedMs) / 1_000), model: String(model.prefix(160)), session: session,
                outputTokens: outputTokens, decodeMilliseconds: completedMs - firstTokenMs,
                firstTokenMilliseconds: max(0, firstTokenMs - startedMs)))
            newest = max(newest, Double(completedMs))
        }
        if newest > (saved ?? 0) { try database.save(newest, table: "usage_settings", id: watermarkID) }
        return rows
    }

    func collectLedger(_ file: URL, source: UsageSource, deadline: UInt64 = DispatchTime.now().uptimeNanoseconds + 2_000_000_000) throws -> UsageReadBatch {
        try UsageDatabase.checkPath(file)
        var fingerprint = ""
        var maxModified: Double = 0
        for suffix in ["", "-wal", "-shm"] {
            let part = URL(fileURLWithPath: file.path + suffix)
            try UsageDatabase.checkPath(part, allowMissing: !suffix.isEmpty)
            if FileManager.default.fileExists(atPath: part.path), suffix != "-shm" {
                let info = try FileManager.default.attributesOfItem(atPath: part.path)
                let mod = (info[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
                maxModified = max(maxModified, mod)
                fingerprint += "\(info[.systemFileNumber] ?? 0)|\(info[.size] ?? 0)|\(mod)"
            }
        }
        let key = usageHash("ledger-v2|" + source.rawValue + file.path)
        var cursor = try database.readCursor(key) ?? UsageLogCursor()
        let fileInfo = try FileManager.default.attributesOfItem(atPath: file.path)
        let identity = "\(fileInfo[.systemNumber] ?? 0)|\(fileInfo[.systemFileNumber] ?? 0)"
        let size = (fileInfo[.size] as? NSNumber)?.uint64Value ?? 0
        if let previous = cursor.ledgerIdentity, previous != identity || size < (cursor.ledgerSize ?? 0) {
            cursor = UsageLogCursor()
        }
        if source == .mcode, cursor.layer != "mcode-message-model-v1" {
            cursor = UsageLogCursor(); cursor.layer = "mcode-message-model-v1"
        }
        // v2 层：在模型字段合同上叠加 zCode 速度明细；一次性重放补齐历史、行内幂等不双计。
        if source == .zcode, cursor.layer != "zcode-message-model-v2" {
            cursor = UsageLogCursor(); cursor.layer = "zcode-message-model-v2"
        }
        cursor.ledgerIdentity = identity; cursor.ledgerSize = size
        if cursor.signature == fingerprint, cursor.offset == 0 { return UsageReadBatch(incomplete: cursor.incomplete) }
        if let horizonCutoff = horizonFastSkipCutoff(), maxModified > 0, maxModified < horizonCutoff, !cursor.incomplete {
            cursor.offset = 0; cursor.signature = fingerprint; cursor.boundaryHash = ""
            try database.commit([], cursor: cursor, id: key, replace: true)
            return UsageReadBatch(incomplete: false, pending: false, didRead: false)
        }
        if DispatchTime.now().uptimeNanoseconds >= deadline {
            return UsageReadBatch(incomplete: cursor.incomplete, pending: true, didRead: false)
        }
        let queryDeadline = max(deadline, DispatchTime.now().uptimeNanoseconds + 600_000_000)
        let reader = try UsageReadOnlySQLite(file: file, deadline: queryDeadline)
        let incremental: Bool
        let sql: String
        let statement: OpaquePointer
        do {
            incremental = try [.zcode, .opencode, .mimocode].contains(source) && reader.columns("message").contains("time_updated")
            if cursor.offset == 0 {
                cursor.boundaryHash = fingerprint
                if !incremental { cursor.incomplete = false }
            }
            sql = try UsageLedgerSchema.query(source, reader: reader, incremental: incremental)
            let pageLimit = 8_000
            statement = try reader.prepare(sql + (incremental ? " LIMIT \(pageLimit + 1)" : " LIMIT \(pageLimit + 1) OFFSET ?"))
        } catch UsageReadError.interrupted {
            return UsageReadBatch(incomplete: cursor.incomplete, pending: true, didRead: false)
        }
        defer { sqlite3_finalize(statement) }
        let pageLimit = 8_000
        let cindyFormatter: DateFormatter? = source == .cindy ? {
            let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX")
            f.dateFormat = "yyyy-MM-dd"; f.isLenient = false
            return f
        }() : nil

        var records: [UsageRecord] = []
        var activities: [UsageActivity] = []
        var totalBytes = 0
        var finished = false

        // Drain pages continuously up to the slice deadline instead of stopping at 1,000 rows per RPC round.
        while true {
            try Task.checkCancellation()
            sqlite3_reset(statement)
            sqlite3_clear_bindings(statement)
            if incremental {
                sqlite3_bind_double(statement, 1, cursor.modified)
                sqlite3_bind_double(statement, 2, cursor.modified)
                sqlite3_bind_int64(statement, 3, Int64(cursor.offset))
            } else {
                sqlite3_bind_int64(statement, 1, Int64(cursor.offset))
            }
            var pageRows = 0
            var pageFinished = true
            var interrupted = false
            while true {
                try Task.checkCancellation()
                let code = sqlite3_step(statement)
                if code == SQLITE_DONE { break }
                if code == SQLITE_INTERRUPT {
                    pageFinished = false
                    interrupted = true
                    break
                }
                guard code == SQLITE_ROW else { throw UsageReadError.incompatible }
                if pageRows == pageLimit { pageFinished = false; break }
                pageRows += 1
                if incremental {
                    cursor.modified = sqlite3_column_double(statement, 7)
                    cursor.offset = UInt64(sqlite3_column_int64(statement, 8))
                }
                do {
                    func text(_ column: Int32) -> String? {
                        guard sqlite3_column_type(statement, column) != SQLITE_NULL else { return nil }
                        return database.text(statement, column)
                    }
                    guard let identifier = text(0), let stamp = text(1) else { throw UsageReadError.incompatible }
                    let timestamp: Date
                    if let cindyFormatter {
                        guard let date = cindyFormatter.date(from: stamp) else { throw UsageReadError.incompatible }
                        timestamp = date
                    } else if let number = Double(stamp) { timestamp = try UsageValue.date(number, scale: source == .hermes ? 1 : nil) }
                    else { timestamp = try UsageValue.date(stamp) }
                    let rawModel = text(2) ?? "未标注模型"
                    let model: String
                    if source == .cindy { model = "\(text(6) ?? "") / \(rawModel)" }
                    else if [.qoder, .qoderCn].contains(source) { model = UsageLedgerSchema.qoderModel(rawModel) }
                    else { model = rawModel }
                    let project = [.qoder, .qoderCn].contains(source) ? UsageLedgerSchema.qoderProject(text(4)) : UsageValue.project(text(4))
                    let session = text(5).map(usageHash)
                    let role = text(6)
                    let namespace: String
                    if [.hermes, .alma, .mcode, .qoder, .qoderCn].contains(source) { namespace = session ?? usageHash(file.path) }
                    else { namespace = source == .cindy ? file.lastPathComponent : "" }
                    let id = usageHash(source == .zcode ? identifier : source.rawValue + "|" + namespace + "|" + identifier)
                    if let session, let role, let activityRole = UsageActivity.Role(rawValue: role), [.user, .assistant].contains(activityRole) {
                        activities.append(UsageActivity(source: source, id: id, session: session, project: project, date: timestamp, role: activityRole))
                    }
                    guard role == nil || role == "assistant" || source == .cindy else { continue }
                    guard let raw = text(3) else { continue }
                    totalBytes += raw.utf8.count
                    guard let usage = try JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any] else { throw UsageReadError.incompatible }
                    let tokens = try UsageLedgerSchema.tokens(usage, source: source)
                    guard tokens.total > 0 else { continue }
                    records.append(UsageRecord(source: source, eventID: id, date: timestamp, model: String(model.prefix(160)),
                        tokens: tokens, project: project, session: session))
                } catch { cursor.incomplete = true }
            }
            if !incremental { cursor.offset += UInt64(pageRows) }
            if pageFinished {
                finished = true
                break
            }
            if interrupted || DispatchTime.now().uptimeNanoseconds >= deadline || records.count + activities.count >= 16_000 {
                break
            }
        }
        if finished {
            cursor.offset = 0; cursor.signature = cursor.boundaryHash; cursor.boundaryHash = ""
            if incremental { cursor.modified = max(0, cursor.modified - 1) }
        }
        var speedRows: [UsageSpeedRow] = []
        if source == .zcode, finished {
            // 速度样本与账本同事务、同一许可边界独立成表；`model_usage` 由 zCode 自行维护，
            // 只读取 `status='completed'`、证明输出与首 token 时刻的行；仍在运行或降级的请求不计入。
            do {
                speedRows = try collectZCodeSpeed(reader, file: file)
            } catch UsageReadError.interrupted {
                finished = false
            } catch { cursor.incomplete = true }
        }
        try database.commit(records, cursor: cursor, id: key, replace: true, activities: activities, speed: speedRows)
        return UsageReadBatch(bytes: totalBytes, incomplete: cursor.incomplete, pending: !finished, didRead: true)
    }
}

enum UsageLedgerSchema {
    /// Qoder 的路由层（auto/ultimate/performance/efficient/lite）是计费档位而非具体模型，
    /// 命名空间为 `qoder-<tier>`，避免与任何具体模型名相撞；具体 model_key 原样保留；缺失回退 qoder-agent。
    private static let qoderRoutingTiers: Set<String> = ["auto", "ultimate", "performance", "efficient", "lite"]
    static func qoderModel(_ raw: String) -> String {
        let key = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty, key != "未标注模型" else { return "qoder-agent" }
        return qoderRoutingTiers.contains(key.lowercased()) ? "qoder-" + key.lowercased() : key
    }

    /// IDE 库项目列是 json_object('u', project_uri, 'n', project_name)：
    /// 优先使用 project_name（空串与 Qoder 的 “.” 哨兵都表示无项目），
    /// 否则按 file:// URI 解码头路径取目录名；两者都缺失时不猜。
    static func qoderProject(_ raw: String?) -> String? {
        guard let raw, let object = try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any] else { return nil }
        if let name = (object["n"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !name.isEmpty, name != "." {
            return UsageValue.project(name)
        }
        if let uri = object["u"] as? String, !uri.isEmpty {
            if uri.hasPrefix("file://"), let components = URLComponents(string: uri) {
                let path = components.path.removingPercentEncoding ?? components.path
                return UsageValue.project(path)
            }
            if !uri.hasPrefix("file://") { return UsageValue.project(uri) }
        }
        return nil
    }

    /// Every query selects only accounting and timing metadata; message bodies and credentials stay out.
    static func query(_ source: UsageSource, reader: UsageReadOnlySQLite, incremental: Bool = false) throws -> String {
        switch source {
        case .zcode, .opencode, .mimocode:
            let columns = try reader.columns("message")
            let session = columns.contains("session_id") ? "m.session_id" : "json_extract(m.data,'$.sessionID')"
            var exclusion = ""
            if source == .mimocode {
                let check = try reader.prepare("SELECT 1 FROM sqlite_master WHERE type='table' AND name='external_import'")
                defer { sqlite3_finalize(check) }
                if sqlite3_step(check) == SQLITE_ROW { exclusion = " WHERE NOT EXISTS(SELECT 1 FROM external_import e WHERE e.session_id=m.session_id)" }
            }
            if incremental { exclusion += (exclusion.isEmpty ? " WHERE " : " AND ") + "(m.time_updated>? OR (m.time_updated=? AND m.rowid>?))" }
            let watermark = incremental ? ",m.time_updated,m.rowid" : ""
            let ordering = incremental ? "m.time_updated,m.rowid" : "m.time_created,m.id"
            // Current zCode assistant records use modelId; older records used modelID.
            // Read the model from this response, never from the user's or session's current selection.
            let model = source == .zcode ? """
                COALESCE(CASE WHEN json_type(m.data,'$.modelId')='text' THEN NULLIF(TRIM(json_extract(m.data,'$.modelId')),'') END,
                         CASE WHEN json_type(m.data,'$.modelID')='text' THEN NULLIF(TRIM(json_extract(m.data,'$.modelID')),'') END)
                """ : "json_extract(m.data,'$.modelID')"
            // zCode has no required session join: path.root/cwd is present in assistant metadata.
            return """
                SELECT m.id,m.time_created,\(model),json_extract(m.data,'$.tokens'),
                COALESCE(json_extract(m.data,'$.path.root'),json_extract(m.data,'$.path.cwd')),
                \(session),json_extract(m.data,'$.role')\(watermark) FROM message m\(exclusion) ORDER BY \(ordering)
                """
        case .alma:
            return """
                SELECT u.rowid,u.timestamp,u.model,
                json_object('i',u.input_tokens,'o',u.output_tokens,'r',u.cached_input_tokens,'w',u.cache_write_input_tokens,'t',u.reasoning_tokens),
                w.name,u.thread_id,NULL FROM usage_records u
                LEFT JOIN chat_threads c ON c.id=u.thread_id LEFT JOIN workspaces w ON w.id=c.workspace_id ORDER BY u.rowid
                """
        case .dimagent:
            return """
                SELECT u.runId||'|'||u.providerId||'|'||u.modelId||'|'||u.createdAt||'|'||u.usage,u.createdAt,u.modelId,u.usage,
                s.cwd,u.sessionId,NULL FROM usage_ledger u LEFT JOIN sessions s ON s.sessionId=u.sessionId
                UNION ALL SELECT m.messageId,m.createdAt,NULL,NULL,s.cwd,m.sessionId,m.role
                FROM messages m LEFT JOIN sessions s ON s.sessionId=m.sessionId
                WHERE m.role IN ('user','assistant') AND m.messageId NOT LIKE 'msg_fork_%' ORDER BY 2,1
                """
        case .mcode:
            let model = try miniMaxModel(reader)
            return """
                SELECT t.rowid,t.ts,\(model),
                json_object('i',t.input_tokens,'o',t.output_tokens,'r',t.cache_read_tokens,'w',t.cache_write_tokens,'t',t.reasoning_tokens),
                COALESCE(s.project_workspace_dir,s.workspace_dir),t.session_id,NULL FROM local_runtime_token_usage t
                LEFT JOIN local_runtime_sessions s ON s.session_id=t.session_id ORDER BY t.rowid
                """
        case .hermes:
            return """
                SELECT id,started_at,model,json_object('i',input_tokens,'o',output_tokens,'r',cache_read_tokens,'t',reasoning_tokens),
                NULL,id,NULL FROM sessions
                UNION ALL SELECT 'message-'||rowid,timestamp,NULL,NULL,NULL,session_id,role FROM messages
                WHERE role IN ('user','assistant') ORDER BY 2,1
                """
        case .cindy:
            return """
                SELECT day||'|'||agent_kind||'|'||model,day,model,
                json_object('i',SUM(input_tokens),'o',SUM(output_tokens),'r',SUM(cache_read_tokens),'w',SUM(cache_create_tokens)),
                NULL,NULL,agent_kind FROM daily_model_usage WHERE agent_kind IN ('codex','pi')
                GROUP BY day,agent_kind,model ORDER BY day,agent_kind,model
                """
        case .qoder, .qoderCn:
            // 只选取计量与时间元数据；content / summary / tool_result / extra 正文永远不进入查询。
            // prompt_tokens 已含 cached_tokens；按 vibe-usage 合同 clamp 取小，防止漂移行把读取标成不完整。
            let messageModel = """
                CASE WHEN json_valid(cm.model_info) THEN COALESCE(
                    NULLIF(TRIM(json_extract(cm.model_info,'$.model_key')),''),NULLIF(TRIM(json_extract(cm.model_info,'$.modelKey')),'')) END
                """
            let tokensJSON = """
                CASE WHEN json_valid(cm.token_info) THEN json_object(
                    'i',json_extract(cm.token_info,'$.prompt_tokens'),
                    'o',json_extract(cm.token_info,'$.completion_tokens'),
                    'r',MIN(json_extract(cm.token_info,'$.cached_tokens'),json_extract(cm.token_info,'$.prompt_tokens'))) END
                """
            // 旧版 Qoder CN 没有 chat_session 表：退化为不带项目的读取，不猜项目名。
            guard try !reader.columns("chat_session").isEmpty else {
                return """
                    SELECT cm.id,cm.gmt_create,\(messageModel),\(tokensJSON),NULL,cm.session_id,cm.role
                    FROM chat_message cm WHERE cm.role IN ('user','assistant') ORDER BY cm.gmt_create,cm.id
                    """
            }
            let sessionModel = """
                CASE WHEN json_valid(cs.preferred_model_info) THEN COALESCE(
                    NULLIF(TRIM(json_extract(cs.preferred_model_info,'$.model_key')),''),NULLIF(TRIM(json_extract(cs.preferred_model_info,'$.modelKey')),'')) END
                """
            return """
                SELECT cm.id,cm.gmt_create,COALESCE(\(messageModel),\(sessionModel)),\(tokensJSON),
                json_object('u',cs.project_uri,'n',cs.project_name),cm.session_id,cm.role
                FROM chat_message cm LEFT JOIN chat_session cs ON cs.session_id=cm.session_id
                WHERE cm.role IN ('user','assistant') ORDER BY cm.gmt_create,cm.id
                """
        default: throw UsageReadError.incompatible
        }
    }

    private static func miniMaxModel(_ reader: UsageReadOnlySQLite) throws -> String {
        let explicit = "NULLIF(TRIM(t.model),'')"
        guard try reader.columns("local_runtime_token_usage").contains("turn_id"),
              try reader.columns("local_runtime_message_rows").isSuperset(of: ["session_id", "turn_id", "role", "data_json"]) else { return explicit }
        let json = "CASE WHEN json_valid(m.data_json) THEN m.data_json ELSE '{}' END"
        let model = "NULLIF(TRIM(json_extract(\(json),'$.context_usage_telemetry.model')),'')"
        // A turn can contain multiple calls and models. Match the accounting tuple, never the current session model.
        // The aggregate yields one value per ledger row; ambiguous metadata cannot multiply or relabel usage.
        return """
            COALESCE(\(explicit),(SELECT CASE WHEN COUNT(DISTINCT \(model))=1 THEN MIN(\(model)) END
            FROM local_runtime_message_rows m
            WHERE m.session_id=t.session_id AND m.turn_id=t.turn_id AND m.role='assistant'
            AND json_type(\(json),'$.context_usage_telemetry.model')='text'
            AND json_extract(\(json),'$.usage.input_tokens')=t.input_tokens
            AND json_extract(\(json),'$.usage.output_tokens')=t.output_tokens
            AND COALESCE(json_extract(\(json),'$.usage.cache_read'),0)=COALESCE(t.cache_read_tokens,0)
            AND COALESCE(json_extract(\(json),'$.usage.cache_write'),0)=COALESCE(t.cache_write_tokens,0)))
            """
    }

    static func tokens(_ usage: [String: Any], source: UsageSource) throws -> UsageTokens {
        switch source {
        case .zcode:
            return try UsageValue.tokens(usage, input: "input", output: "output", read: "cache.read", write: "cache.write",
                reasoning: "reasoning", inputIncludesCache: true)
        case .opencode, .mimocode:
            return try UsageValue.tokens(usage, input: "input", output: "output", read: "cache.read", write: "cache.write",
                reasoning: "reasoning", outputIncludesReasoning: false)
        case .dimagent:
            return try UsageValue.tokens(usage, input: "promptTokens", output: "completionTokens", read: "cacheReadTokens", inputIncludesCache: true)
        case .alma, .mcode, .hermes:
            return try UsageValue.tokens(usage, input: "i", output: "o", read: "r", write: "w", reasoning: "t", outputIncludesReasoning: false)
        case .cindy:
            return try UsageValue.tokens(usage, input: "i", output: "o", read: "r", write: "w")
        case .qoder, .qoderCn:
            return try UsageValue.tokens(usage, input: "i", output: "o", read: "r", inputIncludesCache: true)
        default: throw UsageReadError.incompatible
        }
    }
}
