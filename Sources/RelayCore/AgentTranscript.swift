import Foundation

/// 一个文件对应一个解析器。只接受明确结束的回复，绝不缓存上一条可见文本。
struct AgentTranscript {
    private typealias Object = [String: Any]

    private let source: AgentSource
    private var pi = PiTranscript()
    private var session: (id: String, project: String?)?
    private var turn: (id: String, project: String?, model: String?)?
    private var usage: (id: String, model: String?, tokens: Int?)?
    private var activity: (id: String, prompt: String?, tools: Int)?
    private var claudeTitle: (session: String, value: String)?

    init(source: AgentSource) {
        self.source = source
    }

    mutating func consume(_ line: Data) -> AgentReply? {
        if source == .pi { return pi.consume(line) }
        guard let row = try? JSONSerialization.jsonObject(with: line) as? Object else {
            activity = nil
            return nil
        }
        switch source {
        case .codex: return codex(row, line: line)
        case .claudeCode: return claude(row, line: line)
        default: return nil
        }
    }

    private mutating func codex(_ row: Object, line: Data) -> AgentReply? {
        let payload = row["payload"] as? Object ?? [:]
        switch row["type"] as? String {
        case "session_meta":
            session = nil
            turn = nil
            usage = nil
            activity = nil
            // Codex 会把子 Agent 和自动审核的记录放在与主会话相同的目录。
            guard let id = string(payload["id"]),
                  (string(payload["thread_source"]) ?? "user") == "user",
                  !(payload["source"] is Object), string(payload["source"]) != "subagent",
                  string(payload["parent_thread_id"]) == nil, string(payload["agent_path"]) == nil
            else { return nil }
            session = (id, project(payload["cwd"]))
        case "turn_context":
            turn = string(payload["turn_id"]).map { ($0, project(payload["cwd"]), string(payload["model"])) }
        case "response_item":
            if let type = payload["type"] as? String, type == "function_call" || type == "custom_tool_call" {
                activity?.tools += 1
            }
        case "token_usage_record":
            // 只使用当前会话、当前轮次的累计用量，不能把每次响应的累计值再相加。
            guard let session, string(payload["thread_id"]) == session.id,
                  let id = string(payload["turn_id"]) else { return nil }
            let tokens = (payload["turn_token_usage"] as? Object)?["total_tokens"] as? Int
            usage = (id, string(payload["model"]), tokens)
        case "event_msg":
            switch payload["type"] as? String {
            case "task_started", "turn_aborted":
                turn = nil
                usage = nil
                activity = nil
                if payload["type"] as? String == "task_started", let id = string(payload["turn_id"]) {
                    activity = (id, nil, 0)
                }
            case "item_completed":
                // response_item.role=user 还会包含运行环境和项目指令，只认显式用户输入。
                if let session, string(payload["thread_id"]) == session.id,
                   string(payload["turn_id"]) == activity?.id,
                   let item = payload["item"] as? Object, item["type"] as? String == "UserMessage" {
                    let prompt = userText(item["content"])
                    activity?.prompt = prompt
                }
            case "task_complete":
                defer { turn = nil; usage = nil; activity = nil }
                guard let session, let id = string(payload["turn_id"]),
                      (string(payload["root_turn_id"]) ?? id) == id,
                      payload["error"] == nil || payload["error"] is NSNull,
                      let text = string(payload["last_agent_message"]),
                      let date = timestamp(row) ?? (payload["completed_at"] as? Double).map(Date.init(timeIntervalSince1970:)),
                      let raw = String(data: line, encoding: .utf8)
                else { return nil }
                // 从文件尾部开始跟读时可能没读过这一轮的上下文。
                let context = turn?.id == id ? turn : nil
                let totals = usage?.id == id ? usage : nil
                let details = activity?.id == id ? activity : nil
                let duration = (payload["duration_ms"] as? Int).flatMap { $0 >= 0 ? $0 : nil }
                return AgentReply(
                    source: source, sessionID: session.id, messageID: id, date: date, text: text,
                    project: context?.project ?? session.project, model: totals?.model ?? context?.model,
                    durationMS: duration, rawJSONL: raw, turnTokens: totals?.tokens,
                    toolCount: details?.tools, prompt: details?.prompt
                )
            default: break
            }
        default: break
        }
        return nil
    }

    private mutating func claude(_ row: Object, line: Data) -> AgentReply? {
        guard row["isSidechain"] as? Bool != true, string(row["agentId"]) == nil,
              let sessionID = string(row["sessionId"]) else { return nil }
        let type = row["type"] as? String
        if type == "custom-title" || type == "ai-title" {
            let title = string(row[type == "custom-title" ? "customTitle" : "aiTitle"])
            claudeTitle = title.map { (sessionID, $0) }
            return nil
        }
        guard var message = row["message"] as? Object else { return nil }
        let blocks = message["content"] as? [Object] ?? []
        if type == "user" {
            if blocks.contains(where: { $0["type"] as? String == "tool_result" }) { return nil }
            if row["isMeta"] as? Bool == true { return nil }
            activity = nil
            if message["role"] as? String == "user", let origin = string(row["turnOrigin"]),
               origin == "user" || origin == "human" {
                activity = (sessionID, userText(message["content"]), 0)
            }
            return nil
        }
        guard type == "assistant", message["role"] as? String == "assistant" else { return nil }
        if activity?.id == sessionID {
            activity?.tools += blocks.filter { $0["type"] as? String == "tool_use" }.count
        }
        guard message["stop_reason"] as? String == "end_turn" else { return nil }
        defer { activity = nil }
        // 工具调用前的说明也可能是 text，API 错误也可能是 assistant。
        guard row["isApiErrorMessage"] as? Bool != true, row["isMeta"] as? Bool != true,
              let id = string(row["uuid"]),
              let date = timestamp(row),
              message["model"] as? String != "<synthetic>"
        else { return nil }

        let texts = blocks.compactMap { block in
            block["type"] as? String == "text" ? string(block["text"]) : nil
        }
        guard !texts.isEmpty else { return nil }
        var data = line
        if texts.count != blocks.count {
            // 多种内容混在同一行时，连 JSONL 字段也只能包含可见的回答块。
            var filtered = row
            message["content"] = texts.map { ["type": "text", "text": $0] }
            filtered["message"] = message
            guard let safe = try? JSONSerialization.data(withJSONObject: filtered, options: [.sortedKeys, .withoutEscapingSlashes])
            else { return nil }
            data = safe
        }
        guard let raw = String(data: data, encoding: .utf8) else { return nil }
        let details = activity?.id == sessionID ? activity : nil
        return AgentReply(
            source: source, sessionID: sessionID, messageID: id, date: date,
            text: texts.joined(separator: "\n"), project: project(row["cwd"]),
            model: string(message["model"]), durationMS: nil, rawJSONL: raw,
            sessionTitle: claudeTitle?.session == sessionID ? claudeTitle?.value : nil,
            toolCount: details?.tools, prompt: details?.prompt
        )
    }

    private func userText(_ content: Any?) -> String? {
        if let text = string(content) { return text }
        guard let blocks = content as? [Object] else { return nil }
        let texts = blocks.compactMap { $0["type"] as? String == "text" ? string($0["text"]) : nil }
        return string(texts.joined(separator: "\n"))
    }

    private func timestamp(_ row: Object) -> Date? {
        guard let value = row["timestamp"] as? String else { return nil }
        return (try? Date(value, strategy: .iso8601.time(includingFractionalSeconds: true)))
            ?? (try? Date(value, strategy: .iso8601))
    }

    private func string(_ value: Any?) -> String? {
        guard let text = value as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return text
    }

    private func project(_ cwd: Any?) -> String? {
        guard let path = string(cwd), path != "/" else { return nil }
        return (path as NSString).lastPathComponent
    }
}
