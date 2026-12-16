import XCTest
@testable import RelayCore

final class DSHTranscriptTests: XCTestCase {
    private let session = #"{"type":"session","version":4,"id":"demo","cwd":"/tmp/example","isSeeded":false,"delegationDepth":0}"#
    private let start = #"{"type":"turn/start","time":1700000000000,"data":{"turn":1}}"#
    private let end = #"{"type":"turn/end","time":1700000001234,"data":{"turn":1,"reason":{"kind":"completed"}}}"#
    private let answer = #"{"type":"assistant/message","data":{"turn":1,"message":{"role":"assistant","id":"a","source":{"kind":"model"},"content":[{"type":"text","text":"OK"}]}}}"#

    private func consume(_ input: [String], with parser: inout DSHTranscript) -> [AgentReply] {
        input.compactMap { parser.consume(Data($0.utf8)) }
    }

    func testOnlyCompletedFinalStepAndVisibleJSONL() throws {
        var parser = DSHTranscript()
        let beforeEnd = [
            session, start,
            #"{"type":"user/message","data":{"role":"user","source":{"kind":"user"},"content":[{"type":"image","url":"PRIVATE"},{"type":"text","text":"检查配置"}]}}"#,
            #"{"type":"user/message","data":{"role":"user","source":{"kind":"runtime-context"},"content":[{"type":"text","text":"PRIVATE"}]}}"#,
            #"{"type":"session/title","data":{"source":{"kind":"provider"},"title":"配置检查"}}"#,
            #"{"type":"assistant/message","data":{"turn":1,"step":1,"usage":{"totalTokens":21},"message":{"role":"assistant","id":"pre","source":{"kind":"model"},"content":[{"type":"text","text":"检查中"},{"type":"tool-call","arguments":"PRIVATE"}]}}}"#,
            #"{"type":"tool/call","data":{"turn":1,"arguments":"PRIVATE"}}"#,
            #"{"type":"tool/call","data":{"turn":2}}"#,
            #"{"type":"step/start","data":{"turn":1,"step":2}}"#,
            #"{"type":"assistant/message","time":1700000001000,"seq":8,"data":{"turn":1,"step":2,"usage":{"totalTokens":30,"inputTokens":27},"message":{"role":"assistant","id":"final","source":{"kind":"model","model":"demo-model","replayState":{"internal":"PRIVATE"}},"content":[{"type":"reasoning","text":"PRIVATE"},{"type":"text","text":"首行","extra":"PRIVATE"},{"type":"text","text":"末行"}]},"stream":[{"chunk":"PRIVATE"}]}}"#,
            #"{"type":"step/end","data":{"turn":1,"step":2}}"#,
            #"{"type":"workspace/changes","data":{"turn":1}}"#
        ]
        XCTAssertTrue(consume(beforeEnd, with: &parser).isEmpty)
        let reply = try XCTUnwrap(parser.consume(Data(end.utf8)))
        XCTAssertNil(parser.consume(Data(end.utf8)))
        XCTAssertEqual(reply.source, .dsh)
        XCTAssertEqual(reply.sessionID, "demo")
        XCTAssertEqual(reply.messageID, "final")
        XCTAssertEqual(reply.text, "首行\n末行")
        XCTAssertEqual(reply.prompt, "检查配置")
        XCTAssertEqual(reply.sessionTitle, "配置检查")
        XCTAssertEqual(reply.project, "example")
        XCTAssertEqual(reply.model, "demo-model")
        XCTAssertEqual(reply.date.timeIntervalSince1970, 1700000001.234, accuracy: 0.0001)
        XCTAssertEqual(reply.durationMS, 1_234)
        XCTAssertEqual(reply.toolCount, 1)
        XCTAssertEqual(reply.turnTokens, 51)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(reply.rawJSONL.utf8)) as? [String: Any])
        XCTAssertEqual(json["type"] as? String, "assistant/message")
        XCTAssertTrue(reply.rawJSONL.contains("末行"))
        for key in ["PRIVATE", "reasoning", "检查配置", "stream", "replayState", "tool-call", "检查中"] {
            XCTAssertFalse(reply.rawJSONL.contains(key))
        }
    }

    func testVersionZeroUsageAndPromptPrivacy() throws {
        var parser = DSHTranscript()
        let replies = consume([
            #"{"type":"session","version":0,"id":"old","delegationDepth":0}"#, start,
            #"{"type":"user/message","data":{"role":"user","source":{"kind":"agent-instructions"},"content":[{"type":"text","text":"PRIVATE"}]}}"#,
            #"{"type":"session/title","data":{"source":{"kind":"fallback"},"title":"PRIVATE"}}"#,
            #"{"type":"assistant/message","data":{"turn":1,"usage":{"inputTokens":10,"outputTokens":20,"reasoningTokens":10,"cacheReadTokens":5},"message":{"role":"assistant","id":"a","source":{"kind":"model"},"content":[{"type":"text","text":"OK"}]}}}"#,
            end
        ], with: &parser)
        let reply = try XCTUnwrap(replies.first)
        XCTAssertEqual(reply.turnTokens, 35)
        XCTAssertEqual(reply.sessionID, "old")
        XCTAssertEqual(reply.toolCount, 0)
        XCTAssertNil(reply.prompt)
        XCTAssertNil(reply.sessionTitle)
    }

    func testChildAndSeedHistoryAreSkipped() {
        var parser = DSHTranscript()
        let child = #"{"type":"session","id":"side","delegationDepth":1}"#
        let seeded = #"{"type":"session","id":"copy","delegationDepth":0,"isSeeded":true}"#
        let barrier = #"{"type":"session/end-seed","data":{}}"#
        XCTAssertTrue(consume([child, barrier, start, answer, end, seeded, start, answer, end], with: &parser).isEmpty)
        XCTAssertEqual(parser.seedGeneration, 1)
        let replies = consume([barrier, start, answer, end], with: &parser)
        XCTAssertEqual(parser.seedGeneration, 2)
        XCTAssertEqual(replies.map(\.sessionID), ["copy"])
        XCTAssertNil(replies.first?.turnTokens)
    }

    func testIncompleteOrMismatchedTurnsCannotReuseText() {
        for interruption in [
            "", "{invalid",
            #"{"type":"turn/start","time":1700000001000,"data":{"turn":2}}"#,
            #"{"type":"turn/end","time":1700000001000,"data":{"turn":2,"reason":{"kind":"completed"}}}"#,
            #"{"type":"step/start","data":{"turn":1,"step":2}}"#,
            #"{"type":"tool/call","data":{"turn":1}}"#,
            #"{"type":"assistant/message","data":{"turn":1,"message":{"role":"assistant","id":"b","source":{"kind":"model"},"content":[{"type":"reasoning","text":"PRIVATE"}]}}}"#,
            #"{"type":"assistant/message","data":{"turn":1,"message":{"role":"assistant","id":"b","source":{"kind":"model"},"content":[{"type":"text","text":"检查中"},{"type":"tool-call","arguments":"PRIVATE"}]}}}"#,
            end.replacingOccurrences(of: "completed", with: "aborted"),
            end.replacingOccurrences(of: "completed", with: "interrupted"),
            end.replacingOccurrences(of: "completed", with: "error")
        ] {
            var parser = DSHTranscript()
            XCTAssertTrue(consume([session, start, answer, interruption, end], with: &parser).isEmpty, interruption)
        }
    }
}
