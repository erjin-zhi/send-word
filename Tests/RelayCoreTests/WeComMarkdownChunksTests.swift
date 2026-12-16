import XCTest
@testable import RelayCore

final class WeComMarkdownChunksTests: XCTestCase {
    func testMovesWholeTableAndCodeToNextPart() throws {
        let intro = "变更如下\r\n"
        let table = "|项目|状态|\r\n|---|---|\r\n|前端|通过|\r\n"
        let code = "~~~sh\r\npwd\r\n~~~\r\n"
        let end = "已完成"
        let parts = try WeComMarkdownChunks.split(intro + table + code + end, budget: table.utf8.count)
        XCTAssertEqual(parts, [intro, table, code + end])
    }

    func testLongTableRepeatsHeaderAndNeverBreaksRows() throws {
        let header = "> 名称 | 结果\r\n> :--- | ---:\r\n"
        let row = "> 编译 | 通过\r\n"
        let budget = (header + row + row).utf8.count
        let parts = try WeComMarkdownChunks.split(header + String(repeating: row, count: 5), budget: budget)
        XCTAssertEqual(parts, [header + row + row, header + row + row, header + row])
    }

    func testLongFenceKeepsLanguageAndInnerShorterFences() throws {
        let header = "````markdown\n"
        let code = "```\nA | B\n- | -\n"
        let footer = "````"
        let budget = (header + code + footer).utf8.count
        let parts = try WeComMarkdownChunks.split(header + code + code + footer, budget: budget)
        XCTAssertEqual(parts, [header + code + footer, header + code + footer])
    }

    func testBlankLineBetweenTwoFullBlocksDoesNotProduceAnEmptyMessage() throws {
        let block = "```\na\n```\n"
        let parts = try WeComMarkdownChunks.split(block + "\n" + block, budget: block.utf8.count)
        XCTAssertEqual(parts, [block, block])
    }

    func testOversizedTableRowFallsBackWithoutLosingGraphemes() throws {
        let text = "A | B\r\n--- | ---\r\n1 | " + String(repeating: "👨‍👩‍👧‍👦", count: 5)
        let parts = try WeComMarkdownChunks.split(text, budget: 32)
        XCTAssertTrue(parts.allSatisfy { !$0.isEmpty && $0.utf8.count <= 32 })
        XCTAssertEqual(parts.flatMap { Array($0) }, Array(text))
        XCTAssertThrowsError(try WeComMarkdownChunks.split(text, budget: 20))
    }

    func testLargeHeaderDoesNotMultiplyMessagesForTinyRows() throws {
        let header = String(repeating: "a", count: 100) + "|B\n---|---\n"
        let text = header + String(repeating: "a|b\n", count: 100)
        let parts = try WeComMarkdownChunks.split(text, budget: header.utf8.count + 4)
        XCTAssertEqual(parts.joined(), text)
        XCTAssertLessThan(parts.count, 10)
    }

    func testOrdinaryParagraphsKeepExistingNewlinePreference() throws {
        let text = "12345\r\n" + String(repeating: "a", count: 17)
        let parts = try WeComMarkdownChunks.split(text, budget: 10)
        XCTAssertEqual(parts, ["12345\r\n", "aaaaaaaaaa", "aaaaaaa"])
        XCTAssertEqual(parts, try WeComMarkdownChunks.plainSplit(text, budget: 10))
    }
}
