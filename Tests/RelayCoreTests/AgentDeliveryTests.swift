import XCTest
import Combine
@testable import RelayCore

final class AgentDeliveryTests: XCTestCase {
    private let robot = "https://qyapi.weixin.qq.com/cgi-bin/webhook/send"

    private func send(_ text: String, template: String, url: String, agent: Bool = true) async -> DeliveryResult {
        var record = WebhookSender.sampleRecord()
        record.body = text
        if agent {
            record.agentReply = AgentReply(
                source: .codex, sessionID: "session", messageID: "turn", date: Date(),
                text: text, project: nil, model: nil, durationMS: nil, rawJSONL: "{}"
            )
        }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AgentDeliveryStub.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let webhook = Webhook(name: "测试", url: url, template: template)
        return await WebhookSender.send(record, to: webhook, session: session)
    }

    func testSplitWeComAgentReplyPreservesCharactersAndTemplate() async throws {
        for (type, limit) in [("text", 2_000), ("markdown", 4_000)] {
            let template = #"{"msgtype":"\#(type)","\#(type)":{"content":"{{title}}\n{{body}}","extra":true}}"#
            let first = String(repeating: "甲", count: limit / 4) + "\r\n"
            let text = first + String(repeating: "👨‍👩‍👧‍👦\"中文\\", count: 300)
            let result = await send(text, template: template, url: robot + "?key=success")
            XCTAssertTrue(result.ok)
            XCTAssertGreaterThan(result.partCount, 2)
            XCTAssertEqual(result.requests.count, result.partCount)
            XCTAssertEqual(result.summary, "成功（共 \(result.partCount) 段）")
            XCTAssertEqual(result.request?.body, result.requests.last?.body)
            var parts: [String] = []
            for (index, request) in result.requests.enumerated() {
                let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(request.body.utf8)) as? [String: Any])
                XCTAssertEqual(json["msgtype"] as? String, type)
                let payload = try XCTUnwrap(json[type] as? [String: Any])
                XCTAssertEqual(payload["extra"] as? Bool, true)
                let content = try XCTUnwrap(payload["content"] as? String)
                let prefix = "[\(index + 1)/\(result.partCount)]\n"
                XCTAssertTrue(content.hasPrefix(prefix))
                XCTAssertLessThanOrEqual(content.utf8.count, limit)
                parts.append(String(content.dropFirst(prefix.count)))
            }
            XCTAssertEqual(parts.first, "测试通知\n" + first)
            XCTAssertEqual(parts.flatMap { Array($0) }, Array("测试通知\n" + text))
        }
    }

    func testOnlyLongAgentRepliesToWeComAreSplit() async {
        let template = #"{"msgtype":"text","text":{"content":"{{body}}"}}"#
        let short = String(repeating: "😀", count: 500)
        let long = short + "新"
        let endpoint = robot + "?key=success"
        for (text, url, agent) in [(short, endpoint, true), (long, endpoint, false),
                                   (long, "https://example.com/cgi-bin/webhook/send", true),
                                   (long, "https://qyapi.weixin.qq.com/another", true)] {
            let result = await send(text, template: template, url: url, agent: agent)
            XCTAssertTrue(result.ok)
            XCTAssertEqual(result.requests.count, 1)
            XCTAssertEqual(result.request?.body, template.replacingOccurrences(of: "{{body}}", with: text))
        }
        let split = await send(long, template: template, url: endpoint)
        XCTAssertEqual(split.requests.count, 2)
    }

    func testStopsOnFirstFailedPart() async {
        let text = String(repeating: "长回复", count: 2_000)
        for key in ["platform", "http", "transport"] {
            let result = await send(text, template: BuiltinTemplates.wecomMarkdown.body, url: robot + "?key=" + key)
            XCTAssertFalse(result.ok)
            XCTAssertGreaterThan(result.partCount, 2)
            XCTAssertEqual(result.requests.count, 2)
            XCTAssertTrue(result.summary.contains("第 2/\(result.partCount) 段"))
            switch key {
            case "platform": XCTAssertTrue(result.summary.contains("93000"))
            case "http": XCTAssertEqual(result.statusCode, 503)
            default: XCTAssertNil(result.statusCode)
            }
        }
    }

    func testOversizedSingleCharacterFailsBeforeFirstRequest() async {
        let text = "a" + String(repeating: "\u{0301}", count: 2_100)
        let result = await send(text, template: BuiltinTemplates.wecomText.body, url: robot + "?key=success")
        XCTAssertFalse(result.ok)
        XCTAssertTrue(result.requests.isEmpty)
    }

    @MainActor
    func testEngineKeepsLocalRecordsAndSkipsPausedOrReroutedReplies() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AgentDeliveryStub.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let hook = Webhook(name: "测试", url: robot, template: BuiltinTemplates.wecomMarkdown.body)
        var rules = RelayConfig(webhooks: [hook], defaultRule: DefaultRule(enabled: true, webhookIDs: [hook.id]))
        rules[agent: .codex].enabled = true
        let engine = RelayEngine(store: NotificationStore(path: ":memory:"), pollInterval: 1,
                                 session: session, config: rules, saveConfig: { _ in })
        func sample(_ id: String, date: Date) -> AgentReply {
            AgentReply(source: .codex, sessionID: "s", messageID: id, date: date,
                       text: id, project: "demo", model: nil, durationMS: nil, rawJSONL: "{}")
        }
        let past = Date().addingTimeInterval(-10)
        engine.receive(sample("local", date: past))
        engine.config[agent: .codex].webhookIDs = [hook.id]
        engine.config.forwardingEnabled = false
        engine.receive(sample("paused", date: Date()))
        engine.config.forwardingEnabled = true
        engine.receive(sample("delayed", date: past))
        let beforeChange = Date()
        try await Task.sleep(for: .milliseconds(2))
        engine.config.webhooks[0].url = robot + "?key=changed"
        engine.receive(sample("old-url", date: beforeChange))
        let finished = expectation(description: "仅当前目标收到新回复")
        let token = engine.$log.dropFirst().sink { _ in finished.fulfill() }
        engine.receive(sample("fresh", date: Date().addingTimeInterval(1)))
        await fulfillment(of: [finished], timeout: 2)
        token.cancel()
        XCTAssertEqual(engine.recent.map(\.recID), [-5, -4, -3, -2, -1])
        XCTAssertEqual(engine.log.map(\.record.body), ["fresh"])
        XCTAssertEqual(engine.log.first?.result.request?.url, robot + "?key=changed")
        XCTAssertEqual(engine.forwardedCount, 1)
        engine.removeWebhook(hook.id)
        XCTAssertTrue(engine.config[agent: .codex].webhookIDs.isEmpty)
    }

    @MainActor
    func testPausingCancelsAnInFlightMultipartReply() async {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [SuspendedAgentStub.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let hook = Webhook(name: "测试", url: robot, template: BuiltinTemplates.wecomText.body)
        var rules = RelayConfig(webhooks: [hook])
        rules[agent: .codex].enabled = true
        rules[agent: .codex].webhookIDs = [hook.id]
        let engine = RelayEngine(store: NotificationStore(path: ":memory:"), pollInterval: 1,
                                 session: session, config: rules, saveConfig: { _ in })
        let started = expectation(description: "第一段请求已发出")
        let finished = expectation(description: "停止发送")
        SuspendedAgentStub.started = { started.fulfill() }
        defer { SuspendedAgentStub.started = nil }
        let token = engine.$log.dropFirst().sink { _ in finished.fulfill() }
        engine.receive(AgentReply(source: .codex, sessionID: "session", messageID: "turn", date: Date(),
                                  text: String(repeating: "长回复", count: 900), project: nil, model: nil,
                                  durationMS: nil, rawJSONL: "{}"))
        await fulfillment(of: [started], timeout: 2)
        engine.config.forwardingEnabled = false
        await fulfillment(of: [finished], timeout: 2)
        token.cancel()
        XCTAssertEqual(engine.log.first?.result.requests.count, 1)
        XCTAssertGreaterThan(engine.log.first?.result.partCount ?? 0, 1)
        XCTAssertEqual(engine.forwardedCount, 0)
    }
}

private final class SuspendedAgentStub: URLProtocol {
    nonisolated(unsafe) static var started: (() -> Void)?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() { Self.started?() }
    override func stopLoading() {}
}

/// 所有请求只进这个拦截器。根据第二段的实际请求内容模拟三种失败。
private final class AgentDeliveryStub: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        var body = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 4096)
            while true {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count <= 0 { break }
                body.append(contentsOf: buffer.prefix(count))
            }
        }
        let url = request.url!
        let failure = String(decoding: body, as: UTF8.self).contains("[2/") ? url.query : nil
        if failure == "key=transport" {
            client?.urlProtocol(self, didFailWithError: URLError(.timedOut))
            return
        }
        let status = failure == "key=http" ? 503 : 200
        let reply = failure == "key=platform" ? #"{"errcode":93000}"# : #"{"errcode":0}"#
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(reply.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
