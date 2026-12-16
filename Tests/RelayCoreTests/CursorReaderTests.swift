import XCTest
@testable import RelayCore

final class CursorReaderTests: XCTestCase {
    private var root: URL!
    private let session = UUID().uuidString.lowercased()
    private let question = #"{"role":"user","message":{"content":[{"type":"text","text":"<context>private</context>\n<user_query>\n进度如何？\n</user_query>"}]}}"# + "\n"
    private let answer = #"{"role":"assistant","message":{"content":[{"type":"text","text":"第一行"},{"type":"text","text":"第二行"}]}}"# + "\n"
    private let done = #"{"type":"turn_ended","status":"success"}"# + "\n"

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: root)
    }

    private func create(_ contents: String, id: String? = nil) throws -> URL {
        let name = id ?? session
        let file = root.appendingPathComponent("private-project/agent-transcripts/\(name)/\(name).jsonl")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(contents.utf8).write(to: file)
        return file
    }

    private func append(_ contents: String, to file: URL) throws {
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(contents.utf8))
    }

    func testFollowsOnlySuccessfulNewTurnsAcrossWritesAndPreview() throws {
        let file = try create(question + answer + done)
        var reader = CursorReader(root: root, since: .distantPast)
        XCTAssertTrue(try reader.scan().isEmpty)
        XCTAssertEqual(try reader.preview()?.prompt, "进度如何？")
        XCTAssertTrue(try reader.scan().isEmpty)
        try append(question + answer + String(answer.prefix(14)), to: file)
        XCTAssertTrue(try reader.scan().isEmpty)
        try append(String(answer.dropFirst(14)) + String(done.dropLast()), to: file)
        XCTAssertTrue(try reader.scan().isEmpty)
        try append("\n" + question + answer + done + done, to: file)
        let replies = try reader.scan()
        XCTAssertEqual(replies.map(\.text), ["第一行\n第二行", "第一行\n第二行"])
        XCTAssertEqual(Set(replies.map(\.messageID)).count, 2)
        XCTAssertEqual(try reader.preview()?.messageID, replies.last?.messageID)
        for reply in replies {
            XCTAssertEqual(reply.sessionID, session)
            XCTAssertEqual(reply.source, .cursor)
            XCTAssertEqual(reply.prompt, "进度如何？")
            XCTAssertNil(reply.project)
            XCTAssertEqual(reply.rawJSONL, String(answer.dropLast()))
        }
        XCTAssertTrue(try reader.scan().isEmpty)
    }

    func testDropsFailedMalformedAndToolDataAndIsolatesSessions() throws {
        var reader = CursorReader(root: root, since: .distantPast)
        _ = try reader.scan()
        let failed = #"{"type":"turn_ended","status":"cancelled"}"# + "\n"
        let other = UUID().uuidString
        let mixed = #"{"role":"assistant","message":{"content":[{"type":"thinking","text":"private"},{"type":"text","text":"公开"}],"other":"private"}}"# + "\n"
        let unknown = #"{"role":"user","message":{"content":[{"type":"text","text":"private"}]}}"# + "\n"
        let large = String(repeating: "x", count: 1_100_000) + "\n"
        let file = try create(answer + failed + done + answer + "bad\n" + done + answer + large + done + question + answer)
        _ = try create(done + unknown + mixed + done, id: other)
        let replies = try reader.scan()
        XCTAssertEqual(replies.map(\.text), ["公开"])
        let reply = try XCTUnwrap(replies.first)
        XCTAssertNil(reply.prompt)
        XCTAssertFalse(reply.rawJSONL.contains("private"))
        XCTAssertNoThrow(try JSONSerialization.jsonObject(with: Data(reply.rawJSONL.utf8)))
        try append(done, to: file)
        XCTAssertEqual(try reader.scan().map(\.prompt), ["进度如何？"])
    }

    func testRewriteAndTruncationCannotReplayOlderTurns() throws {
        let original = question + answer + done
        let file = try create(original)
        var reader = CursorReader(root: root, since: .distantPast)
        _ = try reader.scan()
        try Data((original + original).utf8).write(to: file, options: .atomic)
        XCTAssertEqual(try reader.scan().count, 1)
        try Data().write(to: file)
        XCTAssertTrue(try reader.scan().isEmpty)
        try Data((original + original).utf8).write(to: file)
        XCTAssertTrue(try reader.scan().isEmpty)
        let rewritten = String(repeating: "x", count: 1_200_000) + "\n" + original
        try Data(rewritten.utf8).write(to: file, options: .atomic)
        XCTAssertTrue(try reader.scan().isEmpty)
        XCTAssertEqual(try reader.preview()?.text, "第一行\n第二行")
        try append(original, to: file)
        XCTAssertEqual(try reader.scan().count, 1)
    }

    func testConnectsMidTurnAndContinuesAfterFileGetsShorter() throws {
        let file = try create(question + answer + done + question + answer)
        var reader = CursorReader(root: root, since: .distantPast)
        XCTAssertTrue(try reader.scan().isEmpty)
        try append(done, to: file)
        let first = try reader.scan()
        XCTAssertEqual(first.map(\.prompt), ["进度如何？"])
        XCTAssertEqual(first.map(\.text), ["第一行\n第二行"])

        try Data(question.utf8).write(to: file, options: .atomic)
        XCTAssertTrue(try reader.scan().isEmpty)
        try append(answer.replacingOccurrences(of: "第一行", with: "新回复") + done, to: file)
        XCTAssertEqual(try reader.scan().map(\.text), ["新回复\n第二行"])
    }

    func testSkipsStaleFilesWrongNamesAndSymlinks() throws {
        var reader = CursorReader(root: root, since: Date(timeIntervalSince1970: 1_000))
        _ = try reader.scan()
        let file = try create(answer + done)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 500)], ofItemAtPath: file.path)
        let directory = file.deletingLastPathComponent()
        _ = try create(answer + done, id: "unrelated")
        try Data((answer + done).utf8).write(to: directory.appendingPathComponent("\(UUID().uuidString).jsonl"))
        let other = UUID().uuidString
        let alias = directory.deletingLastPathComponent().appendingPathComponent(other)
        try FileManager.default.createDirectory(at: alias, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: alias.appendingPathComponent("\(other).jsonl"), withDestinationURL: file)
        XCTAssertTrue(try reader.scan().isEmpty)
        try append(answer + done, to: file)
        XCTAssertEqual(try reader.scan().map(\.sessionID), [session])
    }
}
