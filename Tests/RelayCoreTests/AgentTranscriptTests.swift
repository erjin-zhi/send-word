import XCTest
@testable import RelayCore

final class AgentTranscriptTests: XCTestCase {
    private let meta = #"{"type":"session_meta","payload":{"id":"session","source":"vscode","thread_source":"user","cwd":"/tmp/demo/"}}"#
    private let context = #"{"type":"turn_context","payload":{"turn_id":"turn","model":"demo-model","cwd":"/tmp/other"}}"#
    private let done = #"{"timestamp":"2026-01-01T00:00:00.123Z","type":"event_msg","payload":{"type":"task_complete","turn_id":"turn","root_turn_id":"turn","last_agent_message":"完成。\n  保留缩进 ✅","duration_ms":1234}}"#

    func testPromptAndToolCountAreLimitedToTheMatchingTurn() throws {
        var codex = AgentTranscript(source: .codex)
        for line in [
            meta,
            #"{"type":"event_msg","payload":{"type":"task_started","turn_id":"turn"}}"#,
            #"{"type":"event_msg","payload":{"type":"item_completed","turn_id":"turn","thread_id":"session","item":{"type":"UserMessage","content":[{"type":"text","text":"问题"}]}}}"#,
            #"{"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"text","text":"环境信息"}]}}"#,
            #"{"type":"response_item","payload":{"type":"custom_tool_call","input":"PRIVATE"}}"#
        ] { _ = codex.consume(Data(line.utf8)) }
        let first = try XCTUnwrap(codex.consume(Data(done.utf8)))
        XCTAssertEqual(first.prompt, "问题")
        XCTAssertEqual(first.toolCount, 1)
        XCTAssertNil(codex.consume(Data(done.utf8))?.prompt)

        var claude = AgentTranscript(source: .claudeCode)
        for line in [
            #"{"type":"custom-title","sessionId":"session","customTitle":"会话"}"#,
            #"{"type":"user","sessionId":"session","turnOrigin":"user","message":{"role":"user","content":"提问"}}"#,
            #"{"type":"assistant","sessionId":"session","message":{"role":"assistant","stop_reason":"tool_use","content":[{"type":"tool_use"}]}}"#,
            #"{"type":"user","sessionId":"session","message":{"role":"user","content":[{"type":"tool_result","text":"PRIVATE"}]}}"#
        ] { _ = claude.consume(Data(line.utf8)) }
        let second = try XCTUnwrap(claude.consume(claudeLine()))
        XCTAssertEqual(second.sessionTitle, "会话")
        XCTAssertEqual(second.prompt, "提问")
        XCTAssertEqual(second.toolCount, 1)
        XCTAssertNil(claude.consume(claudeLine())?.prompt)
    }

    func testCodexUsesOnlyTheCompletedEvent() throws {
        var transcript = AgentTranscript(source: .codex)
        for line in [
            meta,
            #"{"type":"event_msg","payload":{"type":"task_started","turn_id":"turn"}}"#,
            context,
            #"{"type":"event_msg","payload":{"type":"agent_message","message":"进度"}}"#,
            #"{"type":"response_item","payload":{"type":"agent_message","content":[{"type":"text","text":"内部通信"}]}}"#,
            #"{"type":"response_item","payload":{"type":"message","role":"assistant","phase":"final_answer","content":[{"type":"output_text","text":"另一份回答"}]}}"#
        ] {
            XCTAssertNil(transcript.consume(Data(line.utf8)))
        }
        let reply = try XCTUnwrap(transcript.consume(Data(done.utf8)))
        XCTAssertEqual(reply.source, .codex)
        XCTAssertEqual(reply.sessionID, "session")
        XCTAssertEqual(reply.messageID, "turn")
        XCTAssertEqual(reply.date.timeIntervalSince1970, 1_767_225_600.123, accuracy: 0.0001)
        XCTAssertEqual(reply.text, "完成。\n  保留缩进 ✅")
        XCTAssertEqual(reply.project, "other")
        XCTAssertEqual(reply.model, "demo-model")
        XCTAssertEqual(reply.durationMS, 1234)
        XCTAssertEqual(reply.rawJSONL, done)
    }

    func testCodexSupportsFollowingFromEOFWithoutBorrowingPreviousContext() throws {
        var transcript = AgentTranscript(source: .codex)
        XCTAssertNil(transcript.consume(Data(done.utf8)), "缺少会话元数据时无法排除子会话")
        _ = transcript.consume(Data(meta.utf8))
        let fresh = try XCTUnwrap(transcript.consume(Data(done.utf8)))
        XCTAssertEqual(fresh.project, "demo")
        XCTAssertNil(fresh.model)
        _ = transcript.consume(Data(context.utf8))
        let next = #"{"type":"event_msg","payload":{"type":"task_complete","turn_id":"next","last_agent_message":"另一轮","completed_at":1767225601}}"#
        let reply = try XCTUnwrap(transcript.consume(Data(next.utf8)))
        XCTAssertEqual(reply.messageID, "next")
        XCTAssertEqual(reply.date.timeIntervalSince1970, 1_767_225_601)
        XCTAssertEqual(reply.text, "另一轮")
        XCTAssertNil(reply.model)
        XCTAssertNil(reply.durationMS)
        XCTAssertEqual(reply.project, "demo")
    }

    func testCodexTurnUsageUsesLastTotalAndOnlyMatchingTurn() throws {
        var transcript = AgentTranscript(source: .codex)
        _ = transcript.consume(Data(meta.utf8))
        let usage = #"{"type":"token_usage_record","payload":{"thread_id":"session","turn_id":"turn","model":"sample","turn_token_usage":{"total_tokens":121},"thread_token_usage":{"total_tokens":9000}}}"#
        _ = transcript.consume(Data(usage.utf8))
        _ = transcript.consume(Data(usage.replacingOccurrences(of: "121", with: "320").utf8))
        let result = try XCTUnwrap(transcript.consume(Data(done.utf8)))
        XCTAssertEqual(result.model, "sample")
        XCTAssertEqual(result.turnTokens, 320)
        XCTAssertEqual(result.record(recID: -1).value(for: .agentTokens), "320")
        for key in ["session", "turn"] {
            _ = transcript.consume(Data(usage.replacingOccurrences(of: "\"\(key)\"", with: "\"wrong\"").utf8))
            let unmatched = try XCTUnwrap(transcript.consume(Data(done.utf8)))
            XCTAssertNil(unmatched.turnTokens)
            XCTAssertNil(unmatched.model)
        }
    }

    func testCodexRejectsSubagentsAndReviewsEvenWithCopiedHistory() {
        for marker in [
            #""source":{"subagent":{"thread_spawn":{}}}"#,
            #""thread_source":"subagent""#,
            #""thread_source":"guardian_review""#,
            #""parent_thread_id":"parent""#,
            #""agent_path":"/root/child""#
        ] {
            var transcript = AgentTranscript(source: .codex)
            let child = #"{"type":"session_meta","payload":{"id":"child",\#(marker)}}"#
            _ = transcript.consume(Data(child.utf8))
            _ = transcript.consume(Data(context.utf8))
            XCTAssertNil(transcript.consume(Data(done.utf8)), marker)
        }
    }

    func testCodexRejectsEmptyFailedIncompleteAndNestedCompletions() {
        var transcript = AgentTranscript(source: .codex)
        _ = transcript.consume(Data(meta.utf8))
        for payload in [
            #""turn_id":"turn","last_agent_message":" \n ""#,
            #""turn_id":"turn","last_agent_message":null"#,
            #""turn_id":"turn","last_agent_message":"错误","error":{"message":"失败"}"#,
            #""turn_id":"child","root_turn_id":"parent","last_agent_message":"内部消息""#,
            #""last_agent_message":"没有轮次""#
        ] {
            let line = #"{"timestamp":"2026-01-01T00:00:00Z","type":"event_msg","payload":{"type":"task_complete",\#(payload)}}"#
            XCTAssertNil(transcript.consume(Data(line.utf8)))
        }
        XCTAssertNil(transcript.consume(Data(done.utf8.dropLast())))
    }

    private func claudeLine(
        extra: String = "", stop: String = #""stop_reason":"end_turn","#,
        content: String = #"[{"type":"text","text":"完成\n第二行"}]"#
    ) -> Data {
        let line = #"{"type":"assistant","uuid":"reply","sessionId":"session","timestamp":"2026-01-01T08:00:00+08:00","cwd":"/tmp/demo",\#(extra)"message":{"role":"assistant","model":"demo-model",\#(stop)"content":\#(content)}}"#
        return Data(line.utf8)
    }

    func testClaudeUsesTheSessionOnTheReplyAndPreservesFinalLine() throws {
        var transcript = AgentTranscript(source: .claudeCode)
        _ = transcript.consume(Data(#"{"type":"queue-operation","sessionId":"original"}"#.utf8))
        let line = claudeLine(extra: #""isSidechain":false,"#)
        let reply = try XCTUnwrap(transcript.consume(line))
        XCTAssertEqual(reply.source, .claudeCode)
        XCTAssertEqual(reply.sessionID, "session")
        XCTAssertEqual(reply.messageID, "reply")
        XCTAssertEqual(reply.date.timeIntervalSince1970, 1_767_225_600)
        XCTAssertEqual(reply.text, "完成\n第二行")
        XCTAssertEqual(reply.project, "demo")
        XCTAssertEqual(reply.model, "demo-model")
        XCTAssertNil(reply.durationMS)
        XCTAssertEqual(Data(reply.rawJSONL.utf8), line)
    }

    func testClaudeStripsNonTextBlocksEvenFromJSONL() throws {
        var transcript = AgentTranscript(source: .claudeCode)
        let blocks = #"[{"type":"thinking","thinking":"内部推理"},{"type":"text","text":"第一段"},{"type":"tool_use","input":{"path":"工具参数"}},{"type":"text","text":"第二段"}]"#
        let reply = try XCTUnwrap(transcript.consume(claudeLine(content: blocks)))
        XCTAssertEqual(reply.text, "第一段\n第二段")
        for forbidden in ["thinking", "内部推理", "tool_use", "工具参数"] {
            XCTAssertFalse(reply.rawJSONL.contains(forbidden))
        }
        let data = Data(reply.rawJSONL.utf8)
        XCTAssertEqual(transcript.consume(data), reply, "过滤后的 JSONL 仍然是可解析的单行记录")
    }

    func testClaudeIgnoresPartialSyntheticToolAndSidechainRecords() {
        var transcript = AgentTranscript(source: .claudeCode)
        for reason in ["", #""stop_reason":null,"#, #""stop_reason":"tool_use","#,
                       #""stop_reason":"stop_sequence","#, #""stop_reason":"max_tokens","#] {
            XCTAssertNil(transcript.consume(claudeLine(stop: reason)))
        }
        for field in [#""isSidechain":true,"#, #""isApiErrorMessage":true,"#, #""agentId":"child","#, #""isMeta":true,"#] {
            XCTAssertNil(transcript.consume(claudeLine(extra: field)))
        }
        for content in [#"[]"#, #"[{"type":"text","text":"  "}]"#, #"[{"type":"tool_use","text":"工具参数"}]"#,
                        #"[{"type":"thinking","text":"内部推理"}]"#] {
            XCTAssertNil(transcript.consume(claudeLine(content: content)))
        }
        for (from, to) in [("demo-model", "<synthetic>"), ("2026-01-01", "日期"), ("uuid", "other"), ("assistant", "user")] {
            let line = String(decoding: claudeLine(), as: UTF8.self).replacingOccurrences(of: from, with: to)
            XCTAssertNil(transcript.consume(Data(line.utf8)))
        }
    }
}
