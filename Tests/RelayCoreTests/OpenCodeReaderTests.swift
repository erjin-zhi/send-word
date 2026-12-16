import XCTest
import SQLite3
@testable import RelayCore

final class OpenCodeReaderTests: XCTestCase {
    func testBaselinePreviewAndDelayedMessagesWithEqualTimes() throws {
        let db = try Fixture()
        try db.reply("a", completed: 3_000)
        var reader = OpenCodeReader(root: db.root, since: Date(timeIntervalSince1970: 2))
        XCTAssertEqual(try reader.preview()?.messageID, "a")
        XCTAssertTrue(try reader.scan().isEmpty)
        try db.reply("old", completed: 1_999)
        try db.reply("b", completed: 3_000)
        try db.reply("c", completed: 3_000)
        try db.reply("late", completed: 2_999)
        XCTAssertEqual(try reader.preview()?.messageID, "c")
        XCTAssertEqual(try reader.scan().map(\.messageID), ["late", "b", "c"])
        try db.run("UPDATE message SET time_updated = 100000")
        XCTAssertTrue(try reader.scan().isEmpty)
        XCTAssertEqual(try reader.preview()?.messageID, "c")
    }

    func testLiveWALInPlaceCompletionAndVisibleTurnDetails() throws {
        let db = try Fixture(wal: true)
        var reader = OpenCodeReader(root: db.root, since: .distantPast)
        try db.reply("step", finish: "tool-calls")
        try db.run("""
            INSERT INTO part VALUES ('tool', 'step', 'main', '{"type":"tool","input":"工具参数"}');
            INSERT INTO part VALUES ('hidden', 'u', 'main', '{"type":"text","text":"内部指令","synthetic":true}');
            INSERT INTO message VALUES ('answer', 'main', 1800, 9000,
                '{"role":"assistant","parentID":"u","time":{"created":1800},"modelID":"demo","tokens":{"input":12}}');
            INSERT INTO part VALUES ('text2', 'answer', 'main', '{"type":"text","text":"第二段"}');
            INSERT INTO part VALUES ('thought', 'answer', 'main', '{"type":"reasoning","text":"内部推理"}');
            INSERT INTO part VALUES ('skip', 'answer', 'main', '{"type":"text","text":"忽略","ignored":true}');
            INSERT INTO part VALUES ('foreign', 'answer', 'child', '{"type":"text","text":"其他会话"}');
            """)
        XCTAssertNil(try reader.preview())
        XCTAssertTrue(try reader.scan().isEmpty)
        try db.run("""
            INSERT INTO part VALUES ('text1', 'answer', 'main', '{"type":"text","text":"第一段"}');
            UPDATE message SET data = json_set(data, '$.finish','stop', '$.time.completed',3456) WHERE id='answer';
            """)
        let replies = try reader.scan()
        XCTAssertEqual(replies.count, 1)
        let reply = try XCTUnwrap(replies.first)
        XCTAssertEqual(reply.source, .openCode)
        XCTAssertEqual(reply.messageID, "answer")
        XCTAssertEqual(reply.sessionID, "main")
        XCTAssertEqual(reply.date.timeIntervalSince1970, 3.456, accuracy: 0.0001)
        XCTAssertEqual(reply.durationMS, 2456)
        XCTAssertEqual(reply.project, "demo-project")
        XCTAssertEqual(reply.model, "demo")
        XCTAssertEqual(reply.sessionTitle, "示例")
        XCTAssertEqual(reply.prompt, "示例提问")
        XCTAssertEqual(reply.toolCount, 1)
        XCTAssertNil(reply.turnTokens)
        XCTAssertEqual(reply.text, "第一段\n第二段")
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(reply.rawJSONL.utf8)) as? [String: Any])
        XCTAssertEqual(Set(json.keys), ["role", "completed", "text"])
        XCTAssertEqual(json["text"] as? String, reply.text)
        XCTAssertFalse(reply.rawJSONL.contains("\n"))
        XCTAssertTrue(try reader.scan().isEmpty)
    }

    func testSkipsChildMessagesErrorsCompactionsMalformedDataAndHiddenText() throws {
        let db = try Fixture()
        var reader = OpenCodeReader(root: db.root, since: .distantPast)
        XCTAssertTrue(try reader.scan().isEmpty)
        try db.reply("child-reply", session: "child", parent: "child-user")
        try db.reply("bad-parent", parent: "child-user")
        try db.reply("cut", finish: "length")
        try db.reply("error", extra: #","error":{"name":"abort"}"#)
        try db.reply("summary", extra: #","summary":true"#)
        try db.reply("internal", extra: #","agent":"compaction""#)
        try db.reply("title", extra: #","mode":"title""#)
        try db.reply("synthetic", extra: #","synthetic":true"#)
        try db.reply("hidden")
        try db.run("""
            UPDATE part SET data='{"type":"text","text":"不可见","synthetic":true}' WHERE message_id='hidden';
            INSERT INTO part VALUES ('broken','hidden','main','{');
            INSERT INTO message VALUES ('broken','main',2000,2000,'{');
            """)
        XCTAssertTrue(try reader.scan().isEmpty)
        XCTAssertNil(try reader.preview())
        try db.reply("visible")
        XCTAssertEqual(try reader.scan().map(\.messageID), ["visible"])
    }

    func testReopensReplacedDatabaseWithoutReplayingOrCreatingSidecars() throws {
        let db = try Fixture()
        var reader = OpenCodeReader(root: db.root, since: .distantPast)
        XCTAssertTrue(try reader.scan().isEmpty)
        try db.reply("a")
        XCTAssertEqual(try reader.scan().map(\.messageID), ["a"])
        let replacement = try Fixture()
        try replacement.reply("a")
        try replacement.reply("b")
        try Data(contentsOf: replacement.url).write(to: db.url, options: .atomic)
        XCTAssertEqual(try reader.scan().map(\.messageID), ["b"])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: db.root.path), ["opencode.db"])
    }
}

private final class Fixture {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("OpenCode #\(UUID())")
    var url: URL { root.appendingPathComponent("opencode.db") }
    private var db: OpaquePointer?

    init(wal: Bool = false) throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        guard sqlite3_open(url.path, &db) == SQLITE_OK else { throw CocoaError(.fileWriteUnknown) }
        if wal { try run("PRAGMA journal_mode=WAL; PRAGMA wal_autocheckpoint=0;") }
        try run("""
            CREATE TABLE session(id TEXT PRIMARY KEY, parent_id TEXT, directory TEXT, title TEXT);
            CREATE TABLE message(id TEXT PRIMARY KEY, session_id TEXT, time_created INTEGER, time_updated INTEGER, data TEXT);
            CREATE TABLE part(id TEXT PRIMARY KEY, message_id TEXT, session_id TEXT, data TEXT);
            INSERT INTO session VALUES ('main',NULL,'/test/demo-project','示例'), ('child','main','/tmp','内部任务');
            INSERT INTO message VALUES ('u','main',1000,9000,'{"role":"user"}'), ('child-user','child',1000,9000,'{"role":"user"}');
            INSERT INTO part VALUES ('prompt','u','main','{"type":"text","text":"示例提问"}');
            """)
    }

    deinit {
        sqlite3_close(db)
        try? FileManager.default.removeItem(at: root)
    }

    func reply(_ id: String, completed: Int = 3000, session: String = "main", parent: String = "u",
               finish: String = "stop", extra: String = "") throws {
        try run("""
            INSERT INTO message VALUES ('\(id)','\(session)',1200,9000,
                '{"role":"assistant","parentID":"\(parent)","finish":"\(finish)","time":{"completed":\(completed)}\(extra)}');
            INSERT INTO part VALUES ('text-\(id)','\(id)','\(session)','{"type":"text","text":"示例回答"}');
            """)
    }

    func run(_ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw CocoaError(.fileWriteUnknown) }
    }
}
