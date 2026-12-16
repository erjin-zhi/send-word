import XCTest
@testable import RelayCore

final class AgentSessionReaderTests: XCTestCase {
    private var root: URL!
    private let session = UUID().uuidString.lowercased()
    private let other = UUID().uuidString.lowercased()
    private let since = Date(timeIntervalSince1970: 1_767_225_600)

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: root)
    }

    private func file(_ path: String, initial: String = "") throws -> URL {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(initial.utf8).write(to: url)
        return url
    }

    private func append(_ text: String, to url: URL) throws {
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(text.utf8))
    }

    private func meta(_ id: String, project: String) -> String {
        #"{"type":"session_meta","payload":{"id":"\#(id)","cwd":"/projects/\#(project)","thread_source":"user"}}"# + "\n"
    }

    private func done(_ id: String, timestamp: String = "2026-01-01T00:00:05.000Z") -> String {
        #"{"timestamp":"\#(timestamp)","type":"event_msg","payload":{"type":"task_complete","turn_id":"\#(id)","last_agent_message":"结果 ✅\n第二行"}}"# + "\n"
    }

    private func claude(_ id: String, message: String) -> String {
        #"{"type":"assistant","sessionId":"\#(id)","uuid":"\#(message)","timestamp":"2026-01-01T00:00:06Z","message":{"role":"assistant","stop_reason":"end_turn","content":[{"type":"text","text":"已完成"}]}}"# + "\n"
    }

    func testFollowsExistingAndNewSessionsWithoutReplayingOrMixing() throws {
        let path = "2025/12/31/rollout-2025-12-31T23-59-00-\(session).jsonl"
        let first = try file(path, initial: meta(session, project: "甲") + done("history"))
        var reader = AgentSessionReader(source: .codex, root: root, since: since)
        XCTAssertTrue(try reader.scan().isEmpty)
        try append(String(done("a").dropLast()), to: first)
        XCTAssertTrue(try reader.scan().isEmpty, "只处理已经落盘的完整行")
        let second = try file("2026/01/01/rollout-2026-01-01T00-00-01-\(other).jsonl",
                              initial: meta(other, project: "乙") + done("b") + done("b"))
        let replies = try reader.scan()
        XCTAssertEqual(replies.map(\.messageID), ["b"])
        XCTAssertEqual(replies.first?.project, "乙")
        try append("\n" + done("a") + done("c"), to: first)
        try append(done("old", timestamp: "2025-12-31T23:59:59Z"), to: second)
        let updated = try reader.scan()
        XCTAssertEqual(updated.map(\.messageID), ["a", "c"])
        XCTAssertEqual(updated.compactMap(\.project), ["甲", "甲"])
        XCTAssertTrue(try reader.scan().isEmpty)
        var restarted = AgentSessionReader(source: .codex, root: root, since: since)
        XCTAssertTrue(try restarted.scan().isEmpty, "重启不补发")
        try append(done("d"), to: first)
        XCTAssertEqual(try restarted.scan().map(\.messageID), ["d"])
    }

    func testLargeToolOutputBrokenLineAndReplacement() throws {
        var reader = AgentSessionReader(source: .codex, root: root, since: since)
        _ = try reader.scan()
        let path = "2026/01/01/rollout-2026-01-01T00-00-01-\(session).jsonl"
        let url = try file(path, initial: meta(session, project: "项目") + String(repeating: "x", count: 1_100_000))
        XCTAssertTrue(try reader.scan().isEmpty)
        try append(done("fake") + "bad json\n" + done("ok"), to: url)
        XCTAssertEqual(try reader.scan().map(\.messageID), ["ok"])
        let changed = meta(session, project: "新项目") + done("ok") + done("after-replace")
        try Data(changed.utf8).write(to: url, options: .atomic)
        let replies = try reader.scan()
        XCTAssertEqual(replies.map(\.messageID), ["after-replace"])
        XCTAssertEqual(replies.first?.project, "新项目")
    }

    func testStartedHalfwayThroughFirstLineAndLongHistoryRewrite() throws {
        let path = "2026/01/01/rollout-2026-01-01T00-00-01-\(session).jsonl"
        let header = meta(session, project: "示例")
        let file = try file(path, initial: String(header.prefix(12)))
        var reader = AgentSessionReader(source: .codex, root: root, since: since)
        XCTAssertTrue(try reader.scan().isEmpty)
        let lines = (0..<516).map { done("turn-\($0)") }.joined()
        try append(String(header.dropFirst(12)) + lines, to: file)
        XCTAssertEqual(try reader.scan().count, 516)
        try Data((header + lines + done("fresh")).utf8).write(to: file, options: .atomic)
        XCTAssertEqual(try reader.scan().map(\.messageID), ["fresh"])
    }

    func testManualPreviewShowsHistoryButNeverAdvancesOrReplaysIt() throws {
        let path = "2026/01/01/rollout-2026-01-01T00-00-01-\(session).jsonl"
        let history = String(repeating: "x", count: 1_500_000) + "\n"
        let file = try file(path, initial: meta(session, project: "demo") + history + done("preview"))
        var reader = AgentSessionReader(source: .codex, root: root, since: since)
        XCTAssertTrue(try reader.scan().isEmpty)
        let preview = try XCTUnwrap(reader.preview())
        XCTAssertEqual(preview.project, "demo")
        XCTAssertEqual(preview.messageID, "preview")
        XCTAssertTrue(try reader.scan().isEmpty)
        try append(done("new"), to: file)
        XCTAssertEqual(try reader.preview()?.messageID, "new")
        XCTAssertEqual(try reader.scan().map(\.messageID), ["new"])
    }

    func testClaudeRejectsCopiedParentWrongIDAndNestedOrLinkedFiles() throws {
        var reader = AgentSessionReader(source: .claudeCode, root: root, since: since)
        _ = try reader.scan()
        let parent = claude(other, message: "other") + claude(String(session.suffix(6)), message: "short")
        let url = try file("project/\(session).jsonl", initial: parent + claude(session, message: "own"))
        let nested = try file("project/\(session)/subagents/\(other).jsonl", initial: claude(other, message: "sub"))
        try FileManager.default.createSymbolicLink(at: url.deletingLastPathComponent().appendingPathComponent("\(other).jsonl"), withDestinationURL: nested)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("alias"), withDestinationURL: nested.deletingLastPathComponent())
        XCTAssertEqual(try reader.scan().map(\.messageID), ["own"])
        try append(claude(session, message: "own2"), to: url)
        XCTAssertEqual(try reader.scan().map(\.messageID), ["own2"])
    }

    func testAgentRoutingIsOptInAndDoesNotInheritAppRules() throws {
        let hook = Webhook(name: "A", url: "https://example.com")
        var config = try JSONDecoder().decode(RelayConfig.self, from: Data(#"{"forwardingEnabled":true}"#.utf8))
        config.webhooks = [hook]
        config.defaultRule = DefaultRule(enabled: true, webhookIDs: [hook.id])
        XCTAssertEqual(config.targets(for: "com.example").count, 1)
        XCTAssertFalse(config[agent: .codex].enabled)
        XCTAssertTrue(config.targets(for: .codex).isEmpty)
        config[agent: .codex].enabled = true
        XCTAssertTrue(config.targets(for: .codex).isEmpty)
        config[agent: .codex].webhookIDs = [hook.id, hook.id]
        config = try JSONDecoder().decode(RelayConfig.self, from: JSONEncoder().encode(config))
        XCTAssertEqual(config.targets(for: .codex), [hook])
        XCTAssertTrue(config.targets(for: .claudeCode).isEmpty)
        config.forwardingEnabled = false
        XCTAssertTrue(config.targets(for: .codex).isEmpty)
        config.forwardingEnabled = true
        config.webhooks[0].enabled = false
        XCTAssertTrue(config.targets(for: .codex).isEmpty)
        config.webhooks[0].enabled = true
        config[agent: .codex].enabled = false
        XCTAssertTrue(config.targets(for: .codex).isEmpty)
        XCTAssertThrowsError(try AgentGrant.save(.codex, folder: root))
    }

    func testAgentTemplateEscapesOneLineJSONAndReusesBody() throws {
        let sample = AgentReply.sampleRecord()
        let reply = try XCTUnwrap(sample.agentReply)
        XCTAssertEqual(sample.body, reply.text)
        XCTAssertEqual(sample.title, "示例项目 · 示例模型 · 1 分 23 秒")
        let template = #"{"raw":"{{回复 JSONL}}","text":"{{agentReply}}","title":"{{title}}"}"#
        let rendered = try TemplateRenderer.render(template, with: sample)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: rendered.body) as? [String: String])
        XCTAssertEqual(json["raw"], reply.rawJSONL)
        XCTAssertEqual(json["text"], reply.text)
        XCTAssertNoThrow(try JSONSerialization.jsonObject(with: Data(reply.rawJSONL.utf8)))
        XCTAssertNotNil(TemplateRenderer.sample(for: template).agentReply)
        XCTAssertNil(TemplateRenderer.sample(for: "{{body}}").agentReply)
        XCTAssertNil(WebhookSender.sampleRecord().value(for: .agentJSONL))
        for t in BuiltinTemplates.all {
            let body = try TemplateRenderer.render(t.body, with: sample)
            let text = String(decoding: body.body, as: UTF8.self)
            XCTAssertFalse(text.contains("last_agent_message"))
            XCTAssertTrue(text.contains("已修复登录页"))
        }
    }

    func testMonitorWakesForChangesInNewDirectoryAndStopsOnCancel() async throws {
        let ready = expectation(description: "监听启动")
        let received = expectation(description: "收到新增回复")
        let folder = try XCTUnwrap(root)
        let task = Task {
            await AgentMonitor.run(source: .codex, folder: folder) { status, replies in
                XCTAssertEqual(status, .watching)
                if replies.isEmpty { ready.fulfill() }
                else {
                    XCTAssertEqual(replies.map(\.messageID), ["live"])
                    received.fulfill()
                }
            }
        }
        defer { task.cancel() }
        await fulfillment(of: [ready], timeout: 5)
        let now = ISO8601DateFormatter()
        now.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let timestamp = now.string(from: Date().addingTimeInterval(1))
        _ = try file("2026/01/01/rollout-2026-01-01T00-00-00-\(session).jsonl",
                     initial: meta(session, project: "demo") + done("live", timestamp: timestamp))
        await fulfillment(of: [received], timeout: 6)
        task.cancel()
        await task.value
    }
}
