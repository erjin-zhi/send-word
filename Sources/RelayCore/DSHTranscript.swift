import Foundation

/// 同一个 DSH 文件按事件顺序解析。每一步都可能有文字，只有成功结束的最后一步可转发。
struct DSHTranscript {
    private typealias Object = [String: Any]
    private struct Answer {
        let id: String
        let text: String
        let model: String?
        let json: String
    }
    private struct Turn {
        let number: Int
        let started: Int
        var answer: Answer?
        var prompt: String?
        var tools = 0
        var tokens: Int? = 0
    }

    // 部分旧会话的头部没有标记种子历史，读取器据此丢弃同一批中的旧回复。
    private(set) var seedGeneration = 0
    private var seeded = false
    private var sessionID: String?
    private var project: String?
    private var title: String?
    private var turn: Turn?

    mutating func consume(_ line: Data) -> AgentReply? {
        guard !line.isEmpty, let row = try? JSONSerialization.jsonObject(with: line) as? Object,
              let type = row["type"] as? String else {
            turn = nil
            return nil
        }
        if type == "session" {
            turn = nil
            sessionID = nil
            title = nil
            project = nil
            guard row["delegationDepth"] as? Int == 0, let id = string(row["id"]) else { return nil }
            sessionID = id
            seeded = row["isSeeded"] as? Bool == true
            if let cwd = string(row["cwd"]), cwd != "/" { project = (cwd as NSString).lastPathComponent }
            return nil
        }
        if type == "session/end-seed" {
            seedGeneration += 1
            seeded = false
            turn = nil
            title = nil
            return nil
        }
        guard let sessionID, !seeded else { return nil }
        let data = row["data"] as? Object ?? [:]
        let number = data["turn"] as? Int
        let time = row["time"] as? Int
        switch type {
        case "session/title":
            // fallback 通常是问题原文，只有用户显式选择问题字段时才发送。
            if (data["source"] as? Object)?["kind"] as? String != "fallback" {
                title = string(data["title"])
            }
        case "turn/start":
            turn = nil
            if let number, let time, time >= 0 { turn = Turn(number: number, started: time) }
        case "user/message":
            // 用户指令、工具结果和运行环境等也会用这个事件名。实际用户消息通常没有 turn 字段。
            guard number == nil || number == turn?.number, data["role"] as? String == "user",
                  (data["source"] as? Object)?["kind"] as? String == "user",
                  let blocks = data["content"] as? [Object] else { return nil }
            let prompt = string(texts(blocks).joined(separator: "\n"))
            turn?.answer = nil
            turn?.prompt = prompt
        case "step/start", "tool/call", "tool/result", "assistant/attempt":
            guard number == turn?.number else { return nil }
            turn?.answer = nil
            if type == "tool/call" { turn?.tools += 1 }
        case "assistant/message":
            guard var current = turn, number == current.number else { return nil }
            let tokens = tokenCount(data["usage"] as? Object)
            current.tokens = sum(current.tokens, tokens)
            current.answer = answer(row, data: data, number: current.number, tokens: tokens)
            turn = current
        case "turn/end":
            defer { turn = nil }
            guard let turn, number == turn.number, let time, time >= turn.started,
                  (data["reason"] as? Object)?["kind"] as? String == "completed",
                  let answer = turn.answer else { return nil }
            return AgentReply(
                source: .dsh, sessionID: sessionID, messageID: answer.id,
                date: Date(timeIntervalSince1970: Double(time) / 1000), text: answer.text,
                project: project, model: answer.model, durationMS: time - turn.started,
                rawJSONL: answer.json, turnTokens: turn.tokens, sessionTitle: title,
                toolCount: turn.tools, prompt: turn.prompt
            )
        default: break
        }
        return nil
    }

    private func answer(_ row: Object, data: Object, number: Int, tokens: Int?) -> Answer? {
        guard let message = data["message"] as? Object, message["role"] as? String == "assistant",
              let source = message["source"] as? Object, source["kind"] as? String == "model",
              let id = string(message["id"]), let blocks = message["content"] as? [Object],
              blocks.allSatisfy({ ["text", "reasoning"].contains($0["type"] as? String) })
        else { return nil }
        let visible = texts(blocks)
        guard !visible.isEmpty else { return nil }

        // 原记录的 stream、source.replayState 和 content 均可能含有推理或工具参数。
        let model = string(source["model"])
        var safeSource = ["kind": "model"]
        safeSource["model"] = model
        let safeMessage: Object = [
            "id": id, "role": "assistant", "source": safeSource,
            "content": visible.map { ["type": "text", "text": $0] }
        ]
        var safeData: Object = ["turn": number, "message": safeMessage]
        if let step = data["step"] as? Int { safeData["step"] = step }
        if let tokens { safeData["usage"] = ["totalTokens": tokens] }
        var safe: Object = ["type": "assistant/message", "data": safeData]
        for key in ["seq", "time"] { if let value = row[key] as? Int { safe[key] = value } }
        return Answer(id: id, text: visible.joined(separator: "\n"), model: model, json: NotificationRecord.describe(safe))
    }

    private func texts(_ blocks: [Object]) -> [String] {
        blocks.compactMap { $0["type"] as? String == "text" ? string($0["text"]) : nil }
    }

    private func string(_ value: Any?) -> String? {
        guard let text = value as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return text
    }

    private func tokenCount(_ usage: Object?) -> Int? {
        guard let usage else { return nil }
        if let total = usage["totalTokens"] as? Int { return total >= 0 ? total : nil }
        // 旧格式没有 totalTokens。按新版的口径计入读写缓存，不重复累加推理用量。
        let tokens = sum(usage["inputTokens"] as? Int, usage["outputTokens"] as? Int)
        return sum(sum(tokens, usage["cacheReadTokens"] as? Int ?? 0), usage["cacheWriteTokens"] as? Int ?? 0)
    }

    private func sum(_ lhs: Int?, _ rhs: Int?) -> Int? {
        guard let lhs, let rhs, lhs >= 0, rhs >= 0, lhs <= Int.max - rhs else { return nil }
        return lhs + rhs
    }
}
