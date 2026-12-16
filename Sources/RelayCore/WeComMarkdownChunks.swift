import Foundation

/// budget 已扣除分段编号。每条消息会独立解析 Markdown，因此跨段时要重建块的上下文。
enum WeComMarkdownChunks {
    static func plainSplit(_ content: String, budget: Int) throws -> [String] {
        var output = Output(budget: budget)
        try output.appendPlain(content[...])
        output.flush()
        return output.parts
    }

    /// 保留每行末尾的原始换行，包括作为单个 Character 的 CRLF。
    static func lines(in content: String) -> [Substring] {
        var lines: [Substring] = []
        var start = content.startIndex
        for i in content.indices where content[i].isNewline {
            let end = content.index(after: i)
            lines.append(content[start..<end])
            start = end
        }
        if start < content.endIndex { lines.append(content[start...]) }
        return lines
    }

    static func split(_ content: String, budget: Int) throws -> [String] {
        let lines = lines(in: content)
        var output = Output(budget: budget)
        var plain = content.startIndex
        var i = 0
        while i < lines.count {
            let rows: Range<Int>
            let end: Int
            if let fence = Fence(lines[i]) {
                guard let close = lines[(i + 1)...].firstIndex(where: fence.isEnd)
                else { break } // 未闭合的围栏按原文切分。
                rows = (i + 1)..<close
                end = close + 1
            } else if lines[i].contains("|"), i + 1 < lines.count, isDivider(lines[i + 1]) {
                end = lines[(i + 2)...].firstIndex { !$0.contains("|") } ?? lines.count
                rows = (i + 2)..<end
            } else {
                i += 1
                continue
            }
            try output.appendPlain(content[plain..<lines[i].startIndex])
            try output.appendBlock(lines[i..<end], rows: rows)
            plain = lines[end - 1].endIndex
            i = end
        }
        try output.appendPlain(content[plain...])
        output.flush()
        // 两个大块之间的空行可能刚好单独占一段，避免只发送一个编号。
        if plain != content.startIndex { output.parts.removeAll { $0.allSatisfy(\.isWhitespace) } }
        return output.parts
    }

    private static func unquoted(_ line: Substring) -> (text: Substring, depth: Int) {
        var text = line.drop(while: \.isWhitespace)
        var depth = 0
        while text.first == ">" {
            depth += 1
            text = text.dropFirst().drop(while: \.isWhitespace)
        }
        return (text, depth)
    }

    struct Fence {
        let marker: Substring
        let depth: Int

        init?(_ line: Substring) {
            let (text, depth) = unquoted(line)
            guard let char = text.first, char == "`" || char == "~" else { return nil }
            marker = text.prefix { $0 == char }
            guard marker.count >= 3 else { return nil }
            if char == "`", text[marker.endIndex...].contains(char) { return nil }
            self.depth = depth
        }

        func isEnd(_ line: Substring) -> Bool {
            let (text, depth) = unquoted(line)
            return depth == self.depth && text.hasPrefix(marker)
                && text.drop(while: { $0 == marker.first }).allSatisfy(\.isWhitespace)
        }
    }

    private static func isDivider(_ line: Substring) -> Bool {
        guard line.contains("|") else { return false }
        let cells = unquoted(line).text.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: "|")
        return !cells.isEmpty && cells.allSatisfy {
            let cell = $0.trimmingCharacters(in: .whitespaces)
            return cell.contains("-") && cell.allSatisfy { $0 == "-" || $0 == ":" }
        }
    }

    private struct Output {
        let budget: Int
        var parts: [String] = []
        var pending = ""

        mutating func flush() {
            if !pending.isEmpty { parts.append(pending) }
            pending = ""
        }

        /// 普通内容按完整字素切分，优先在后半段的换行处断开。
        mutating func appendPlain(_ text: Substring) throws {
            var start = text.startIndex
            while start < text.endIndex {
                var end = start
                var size = pending.utf8.count
                var newline = size >= budget / 2 && pending.last?.isNewline == true ? start : nil
                while end < text.endIndex {
                    let character = text[end]
                    size += character.utf8.count
                    if size > budget { break }
                    text.formIndex(after: &end)
                    if character.isNewline, size >= budget / 2 { newline = end }
                }
                if end == start && pending.isEmpty { throw OversizedCharacter() }
                if end != text.endIndex, let newline { end = newline }
                pending += text[start..<end]
                if end != text.endIndex { flush() }
                start = end
            }
        }

        mutating func appendBlock(_ block: ArraySlice<Substring>, rows: Range<Int>) throws {
            let header = block[..<rows.lowerBound].joined()
            let footer = block[rows.upperBound...].joined()
            let available = budget - header.utf8.count - footer.utf8.count
            let body = block[rows]
            let total = body.reduce(0) { $0 + $1.utf8.count }
            // 表头过长时，重复表头可能让几千个字节的原文产生数百条消息。
            // 跨段时至少留四分之一给正文。单行也放不下时，保留原文优先。
            guard total <= available || (available >= budget / 4 && body.allSatisfy({ $0.utf8.count <= available })) else {
                try appendPlain(block.joined()[...])
                return
            }
            let needed = total <= available ? total : (body.first?.utf8.count ?? 0)
            if pending.utf8.count + needed > available { flush() }
            pending += header
            for row in body {
                if pending.utf8.count + row.utf8.count + footer.utf8.count > budget {
                    pending += footer
                    flush()
                    pending += header
                }
                pending += row
            }
            pending += footer
        }
    }

    private struct OversizedCharacter: Error, CustomStringConvertible {
        var description: String { "消息中有单个字符超过企业微信分段长度，无法发送" }
    }
}
