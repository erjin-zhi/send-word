import Foundation

/// Agent 是独立的本地来源，不复用 App 的 Bundle ID 或默认转发规则。
public enum AgentSource: String, CaseIterable, Codable, Hashable, Sendable, Identifiable {
    case codex, claudeCode, dsh, pi, openCode, cursor

    public var id: String { rawValue }
    public var name: String {
        switch self {
        case .codex: return "Codex"
        case .claudeCode: return "Claude Code"
        case .dsh: return "DSH"
        case .pi: return "Pi"
        case .openCode: return "OpenCode"
        case .cursor: return "Cursor"
        }
    }

    private var directory: String {
        switch self {
        case .codex: return ".codex/sessions"
        case .claudeCode: return ".claude/projects"
        case .dsh: return ".dsh/sessions"
        case .pi: return ".pi/agent/sessions"
        case .openCode: return ".local/share/opencode"
        case .cursor: return ".cursor/projects"
        }
    }
    public var directoryHint: String { "~/" + directory }
    public var defaultDirectory: URL { RealHome.url.appendingPathComponent(directory, isDirectory: true) }
}

public struct AgentReply: Hashable, Sendable, Identifiable {
    public let source: AgentSource
    public let sessionID: String
    public let messageID: String
    public var id: String { messageID }
    public let date: Date
    public let text: String
    public let project: String?
    public let model: String?
    public let durationMS: Int?
    /// 单条结束记录，不是会话文件。
    public let rawJSONL: String
    public internal(set) var turnTokens: Int?
    public internal(set) var sessionTitle: String?
    public internal(set) var toolCount: Int?
    public internal(set) var prompt: String?

    public var duration: String? {
        guard let durationMS, durationMS >= 0 else { return nil }
        let seconds = durationMS / 1000
        if seconds < 1 { return "不到 1 秒" }
        if seconds < 60 { return "\(seconds) 秒" }
        return "\(seconds / 60) 分 \(seconds % 60) 秒"
    }

    func record(recID: Int64) -> NotificationRecord {
        let title = [project, model, duration].compactMap { $0 }.joined(separator: " · ")
        var record = NotificationRecord(
            recID: recID, bundleID: "sendword.agent.\(source.rawValue)", appName: source.name,
            title: title.isEmpty ? "本轮回复" : title, body: text, date: date,
            notificationID: messageID, threadID: sessionID
        )
        record.agentReply = self
        return record
    }

    /// 预览及测试消息不读取本机对话。
    public static func sampleRecord() -> NotificationRecord {
        let text = "已修复登录页的布局问题。\n新增 3 个测试，全部通过。"
        let date = Date()
        let sample: [String: Any] = [
            "timestamp": NotificationRecord.dateFormatter.string(from: date),
            "type": "event_msg",
            "payload": ["type": "task_complete", "turn_id": "demo-turn", "duration_ms": 83000, "last_agent_message": text],
        ]
        return AgentReply(
            source: .codex, sessionID: "demo-session", messageID: "demo-turn", date: date, text: text,
            project: "示例项目", model: "示例模型", durationMS: 83000, rawJSONL: NotificationRecord.describe(sample),
            turnTokens: 3200, sessionTitle: "登录页布局", toolCount: 8, prompt: "修复登录页的布局问题"
        ).record(recID: 0)
    }
}
