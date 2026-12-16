import Foundation

/// Pi 的消息以 parentId 形成分支。仅在父子链连续时沿用本轮的提问和累计用量。
struct PiTranscript {
    private typealias Object = [String: Any]

    private struct Turn {
        var lastID: String
        let prompt: String?
        let started: Date?
        var tools = 0
        var tokens: Int? = 0

        mutating func addUsage(_ message: Object) {
            guard let usage = message["usage"] as? Object, let count = usage["totalTokens"] as? Int,
                  let tokens, count >= 0, count <= Int.max - tokens else {
                self.tokens = nil
                return
            }
            self.tokens = tokens + count
        }
    }

    private var sessionID: String?
    private var project: String?
    private var title: String?
    private var turn: Turn?

    mutating func consume(_ line: Data) -> AgentReply? {
        guard let row = try? JSONSerialization.jsonObject(with: line) as? Object else {
            turn = nil
            return nil
        }
        if row["type"] as? String == "session" {
            self = PiTranscript()
            guard row["isSubagent"] as? Bool != true, row["agentId"] as? String == nil,
                  let id = string(row["id"]) else { return nil }
            sessionID = id
            if let cwd = string(row["cwd"]), cwd != "/" { project = (cwd as NSString).lastPathComponent }
            return nil
        }
        guard let sessionID, let id = string(row["id"]) else { return nil }
        if turn?.lastID != string(row["parentId"]) { turn = nil }
        turn?.lastID = id
        switch row["type"] as? String {
        case "session_info":
            title = string(row["name"])
            return nil
        case "message": break
        default: return nil
        }
        guard let message = row["message"] as? Object else { return nil }
        let blocks = message["content"] as? [Object] ?? []
        let texts = blocks.compactMap { $0["type"] as? String == "text" ? string($0["text"]) : nil }
        let date = timestamp(row, message)
        switch message["role"] as? String {
        case "user":
            let prompt = string(message["content"]) ?? string(texts.joined(separator: "\n"))
            turn = Turn(lastID: id, prompt: prompt, started: date)
            return nil
        case "assistant": break
        case "toolResult": return nil
        default:
            turn = nil
            return nil
        }
        turn?.addUsage(message)
        let stop = message["stopReason"] as? String
        if stop == "toolUse" {
            turn?.tools += blocks.filter { $0["type"] as? String == "toolCall" }.count
            return nil
        }
        defer { turn = nil }
        guard stop == "stop", let date, !texts.isEmpty, string(message["errorMessage"]) == nil,
              !blocks.contains(where: { $0["type"] as? String == "toolCall" }) else { return nil }
        let model = string(message["model"])
        // 仅保留可见文本，避免把思考块、签名、工具参数或其他扩展内容带进 JSONL。
        var visible: Object = [
            "role": "assistant", "content": texts.map { ["type": "text", "text": $0] }, "stopReason": "stop"
        ]
        visible["model"] = model
        var safe: Object = ["type": "message", "id": id, "message": visible]
        safe["timestamp"] = string(row["timestamp"])
        safe["parentId"] = string(row["parentId"])
        let duration = turn?.started.flatMap { start -> Int? in
            let milliseconds = date.timeIntervalSince(start) * 1000
            return milliseconds >= 0 && milliseconds < Double(Int.max) ? Int(milliseconds.rounded()) : nil
        }
        return AgentReply(
            source: .pi, sessionID: sessionID, messageID: id, date: date, text: texts.joined(separator: "\n"),
            project: project, model: model, durationMS: duration, rawJSONL: NotificationRecord.describe(safe),
            turnTokens: turn?.tokens, sessionTitle: title, toolCount: turn?.tools, prompt: turn?.prompt
        )
    }

    private func timestamp(_ row: Object, _ message: Object) -> Date? {
        if let value = string(row["timestamp"]),
           let date = (try? Date(value, strategy: .iso8601.time(includingFractionalSeconds: true)))
                ?? (try? Date(value, strategy: .iso8601)) {
            return date
        }
        guard let ms = message["timestamp"] as? Int, ms >= 0 else { return nil }
        return Date(timeIntervalSince1970: Double(ms) / 1000)
    }

    private func string(_ value: Any?) -> String? {
        guard let text = value as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return text
    }
}
