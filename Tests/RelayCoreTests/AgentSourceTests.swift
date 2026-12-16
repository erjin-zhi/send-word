import Foundation
import XCTest
import libzstd
@testable import RelayCore

final class AgentSourceTests: XCTestCase {
    private var root: URL!
    private let session = UUID().uuidString.lowercased()
    private let since = Date(timeIntervalSince1970: 1_767_225_600)

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: root)
    }

    private func file(_ path: String, data: Data = Data()) throws -> URL {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
        return url
    }

    private func append(_ data: Data, to url: URL) throws {
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: data)
    }

    private func frame(_ text: String) throws -> Data {
        let data = Data(text.utf8)
        var compressed = Data(count: ZSTD_compressBound(data.count))
        let size = compressed.withUnsafeMutableBytes { output in
            data.withUnsafeBytes { input in
                ZSTD_compress(output.baseAddress, output.count, input.baseAddress, input.count, 1)
            }
        }
        guard ZSTD_isError(size) == 0 else { throw CocoaError(.fileWriteUnknown) }
        return compressed.prefix(size)
    }

    private var header: String {
        #"{"type":"session","version":4,"id":"session-\#(session)","cwd":"/tmp/project","delegationDepth":0}"# + "\n"
    }

    private func turn(_ number: Int, padding: String = "") -> String {
        [
            #"{"type":"turn/start","time":1767225600000,"data":{"turn":\#(number)}}"#,
            #"{"type":"assistant/message","data":{"turn":\#(number),"message":{"role":"assistant","content":[{"type":"text","text":"完成 \#(number)"},{"type":"reasoning","text":"\#(padding)"}],"source":{"kind":"model"},"id":"msg-\#(number)"}}}"#,
            #"{"type":"turn/end","time":1767225600123,"data":{"turn":\#(number),"reason":{"kind":"completed"}}}"#
        ].joined(separator: "\n") + "\n"
    }

    func testDSHReassemblesSplitRecordsAndFramesAndIgnoresHistory() throws {
        let initial = try frame(header + turn(1))
        let url = try file("project/session-\(session)/session.v4.jsonl.zstd", data: initial)
        var reader = AgentSessionReader(source: .dsh, root: root, since: since)
        XCTAssertTrue(try reader.scan().isEmpty)
        XCTAssertEqual(try reader.preview()?.text, "完成 1")
        // 同一 JSONL 记录可跨帧，帧本身也可能只写入了一部分。
        let text = turn(2)
        try append(frame(String(text.prefix(112))), to: url)
        XCTAssertTrue(try reader.scan().isEmpty)
        let frame2 = try frame(String(text.dropFirst(112)))
        try append(frame2.dropLast(2), to: url)
        XCTAssertTrue(try reader.scan().isEmpty)
        XCTAssertFalse(reader.hadReadErrors)
        let big = try frame(turn(3, padding: String(repeating: "x", count: 400_000)))
        try append(frame2.suffix(2) + big, to: url)
        XCTAssertEqual(try reader.preview()?.text, "完成 3")
        let results = try reader.scan()
        XCTAssertEqual(Set(results.map(\.text)), ["完成 2", "完成 3"])
        XCTAssertTrue(results.allSatisfy { !$0.rawJSONL.contains("reasoning") })
        XCTAssertTrue(try reader.scan().isEmpty)
        try append(frame(turn(4)), to: url)
        XCTAssertEqual(try reader.scan().map(\.text), ["完成 4"])
    }

    func testDSHLegacySeedCopiesInvalidFramesAndOtherSessions() throws {
        var reader = AgentSessionReader(source: .dsh, root: root, since: since)
        _ = try reader.scan()
        let seeded = try frame(header.replacingOccurrences(of: "\"version\":4", with: "\"version\":0") + turn(1))
        let live = try frame("{\"type\":\"session/end-seed\"}\n" + turn(2))
        _ = try file("project/session-\(session)/session.jsonl.zstd", data: seeded + live)
        _ = try file("project/session-\(UUID())/session.v4.jsonl.zstd", data: frame(header + turn(3)))
        _ = try file("project/session-\(UUID())/session.v4.jsonl.zstd", data: Data("not a frame".utf8))
        XCTAssertEqual(try reader.scan().map(\.text), ["完成 2"])
        XCTAssertTrue(reader.hadReadErrors)
        XCTAssertEqual(try reader.preview()?.text, "完成 2")
    }

    private var piHeader: String {
        #"{"type":"session","version":3,"id":"\#(session)","timestamp":"2026-01-01T00:00:00Z","cwd":"/work/example"}"# + "\n"
    }
    private let piAnswer = #"{"type":"message","id":"a","parentId":"t","timestamp":"2026-01-01T00:00:04.123Z","message":{"role":"assistant","content":[{"type":"thinking","thinking":"PRIVATE"},{"type":"text","text":"结果","signature":"PRIVATE"},{"type":"text","text":"第二行"}],"model":"demo","usage":{"totalTokens":90},"stopReason":"stop","timestamp":1767225604123}}"#

    func testPiBranchesToolsPrivacyAndNewFile() throws {
        var reader = AgentSessionReader(source: .pi, root: root, since: since)
        XCTAssertTrue(try reader.scan().isEmpty)
        let lines = [
            #"{"type":"session_info","id":"name","name":"演示会话"}"#,
            #"{"type":"message","id":"u","timestamp":"2026-01-01T00:00:01Z","message":{"role":"user","content":[{"type":"text","text":"演示提问"}]}}"#,
            #"{"type":"message","id":"pre","parentId":"u","message":{"role":"assistant","stopReason":"toolUse","content":[{"type":"text","text":"过程"},{"type":"toolCall","arguments":"PRIVATE"}],"usage":{"totalTokens":40}}}"#,
            #"{"type":"message","id":"t","parentId":"pre","message":{"role":"toolResult","content":[{"type":"text","text":"PRIVATE"}]}}"#,
            piAnswer
        ]
        let url = try file("project/2026-01-01T00-00-00-000Z_\(session).jsonl",
                           data: Data((piHeader + lines.joined(separator: "\n")).utf8))
        XCTAssertTrue(try reader.scan().isEmpty)
        try append(Data("\n".utf8), to: url)
        let reply = try XCTUnwrap(reader.scan().first)
        XCTAssertEqual(reply.source, .pi)
        XCTAssertEqual(reply.project, "example")
        XCTAssertEqual(reply.sessionTitle, "演示会话")
        XCTAssertEqual(reply.prompt, "演示提问")
        XCTAssertEqual(reply.toolCount, 1)
        XCTAssertEqual(reply.turnTokens, 130)
        XCTAssertEqual(reply.durationMS, 3_123)
        XCTAssertEqual(reply.model, "demo")
        XCTAssertEqual(reply.text, "结果\n第二行")
        XCTAssertFalse(reply.rawJSONL.contains("PRIVATE"))
        XCTAssertEqual(try reader.preview(), reply)
        try append(Data((piAnswer + "\n").utf8), to: url)
        XCTAssertTrue(try reader.scan().isEmpty)
    }

    func testPiRejectsWrongFileOrUnfinishedTurnsAndDoesNotBorrowBranchContext() throws {
        var reader = AgentSessionReader(source: .pi, root: root, since: since)
        let url = try file("p/2026-01-01T00-00-00-000Z_\(session).jsonl", data: Data(piHeader.utf8))
        _ = try reader.scan()
        let copied = Data((piHeader + piAnswer + "\n").utf8)
        _ = try file("p/2026-01-01T00-00-00-000Z_\(UUID()).jsonl", data: copied)
        _ = try file("p/subagents/2026-01-01T00-00-00-000Z_\(session).jsonl", data: copied)
        for stop in ["toolUse", "error", "aborted", "length"] {
            try append(Data((piAnswer.replacingOccurrences(of: "\"stop\"", with: "\"\(stop)\"") + "\n").utf8), to: url)
        }
        XCTAssertTrue(try reader.scan().isEmpty)
        let user = #"{"type":"message","id":"otherBranch","message":{"role":"user","content":"PRIVATE"}}"#
        try append(Data((user + "\n" + piAnswer + "\n").utf8), to: url)
        let result = try XCTUnwrap(reader.scan().first)
        XCTAssertNil(result.prompt)
        XCTAssertNil(result.turnTokens)
        XCTAssertNil(result.toolCount)
        XCTAssertEqual(result.project, "example")
    }

    func testEachSourceRoutesIndependentlyAndPrivateFieldsAreExplicit() throws {
        let hooks = AgentSource.allCases.map { Webhook(name: $0.name, url: "https://example.com") }
        var config = RelayConfig(webhooks: hooks, defaultRule: DefaultRule(enabled: true, webhookIDs: hooks.map(\.id)))
        XCTAssertEqual(AgentSource.allCases.count, 6)
        for (source, hook) in zip(AgentSource.allCases, hooks) {
            XCTAssertTrue(config.targets(for: source).isEmpty)
            config[agent: source].enabled = true
            config[agent: source].webhookIDs = [hook.id]
        }
        let restored = try JSONDecoder().decode(RelayConfig.self, from: JSONEncoder().encode(config))
        for (source, hook) in zip(AgentSource.allCases, hooks) { XCTAssertEqual(restored.targets(for: source), [hook]) }
        let sample = AgentReply.sampleRecord()
        let fields = try TemplateRenderer.render("{{本轮提问}} {{会话标题}} {{agentToolCount}}", with: sample)
        XCTAssertEqual(String(decoding: fields.body, as: UTF8.self), "修复登录页的布局问题 登录页布局 8")
        for template in BuiltinTemplates.all {
            XCTAssertTrue(TemplateRenderer.fields(in: template.body).isDisjoint(with: [.agentPrompt, .agentSessionTitle, .agentJSONL]))
        }
    }
}
