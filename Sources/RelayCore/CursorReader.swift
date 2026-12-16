import Foundation
import CryptoKit

/// Cursor 的正文和完成标记位于不同行，且都没有时间戳。
struct CursorReader {
    private let root: URL
    private let since: Date
    private var connected = false
    private var positions: [String: Position] = [:]
    private var seen: Set<String> = []
    private(set) var hadReadErrors = false

    init(root: URL, since: Date) {
        self.root = root.resolvingSymlinksInPath()
        self.since = since
    }

    mutating func scan() throws -> [AgentReply] {
        var replies: [AgentReply] = []
        let files = try transcripts()
        for file in files {
            try Task.checkCancellation()
            let previous = positions[file.id]
            if let previous, previous.offset == file.size { continue }
            do {
                let handle = try AgentFileIO.openReadOnly(file.url)
                defer { try? handle.close() }
                var position = previous ?? Position()
                // 同路径可能被整个替换。只在旧位置的文件尾仍吻合时续读，
                // 否则无法区分新回复和重写的历史，重新建立基线。
                let continuous = try file.size >= position.offset && position.matches(handle)
                let live = connected && continuous && file.modified >= since
                // 启动或重建基线时只解析尾部，保留已写入正文但尚未写入完成标记的轮次。
                if !live { position = try Position.tail(of: file, handle: handle) }
                let batch = try position.read(handle, file: file)
                try position.checkpoint(handle)
                positions[file.id] = position
                for reply in batch where seen.insert(reply.messageID).inserted && live {
                    replies.append(reply)
                }
            } catch {
                try Task.checkCancellation()
                if (error as? POSIXError)?.code != .ENOENT { hadReadErrors = true }
            }
        }
        connected = true
        return replies.sorted { $0.date < $1.date }
    }

    mutating func preview() throws -> AgentReply? {
        for file in try transcripts().sorted(by: { $0.modified > $1.modified }).prefix(32) {
            try Task.checkCancellation()
            guard let handle = try? AgentFileIO.openReadOnly(file.url) else { continue }
            defer { try? handle.close() }
            guard var position = try? Position.tail(of: file, handle: handle) else { continue }
            if let last = try? position.read(handle, file: file).last { return last }
        }
        return nil
    }

    private struct Transcript {
        let url: URL
        let id: String
        let size: Int
        let modified: Date
    }

    /// 只接受 <项目>/agent-transcripts/<UUID>/<同名 UUID>.jsonl。
    private mutating func transcripts() throws -> [Transcript] {
        hadReadErrors = false
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey,
                                         .fileSizeKey, .contentModificationDateKey]
        var files: [Transcript] = []
        func list(_ directory: URL, depth: Int) throws {
            let items = try FileManager.default.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: Array(keys), options: .skipsHiddenFiles
            )
            for item in items {
                let name = item.lastPathComponent
                if depth == 1 && name != "agent-transcripts" { continue }
                if depth == 2 && UUID(uuidString: name) == nil { continue }
                guard let info = try? item.resourceValues(forKeys: keys), info.isSymbolicLink == false else { continue }
                if depth < 3 {
                    guard info.isDirectory == true else { continue }
                    do { try list(item, depth: depth + 1) }
                    catch { if (error as? CocoaError)?.code != .fileReadNoSuchFile { hadReadErrors = true } }
                } else if info.isRegularFile == true, name == directory.lastPathComponent + ".jsonl",
                          let size = info.fileSize, let date = info.contentModificationDate {
                    files.append(Transcript(url: item, id: directory.lastPathComponent.lowercased(),
                                            size: size, modified: date))
                }
            }
        }
        try list(root, depth: 0)
        return files
    }

    private struct Position {
        var offset = 0
        var anchor: SHA256.Digest?
        var lines = AgentLineBuffer()
        var turn = Turn()

        static func tail(of file: Transcript, handle: FileHandle) throws -> Position {
            var position = Position(offset: max(0, file.size - AgentLineBuffer.limit))
            if position.offset > 0 {
                try handle.seek(toOffset: UInt64(position.offset - 1))
                position.lines.skipping = try handle.read(upToCount: 1)?.first != 10
            }
            return position
        }

        func matches(_ handle: FileHandle) throws -> Bool {
            guard let anchor else { return true }
            return try digest(handle) == anchor
        }

        mutating func checkpoint(_ handle: FileHandle) throws {
            anchor = try digest(handle)
        }

        private func digest(_ handle: FileHandle) throws -> SHA256.Digest {
            let count = min(offset, 512)
            guard count > 0 else { return SHA256.hash(data: Data()) }
            try handle.seek(toOffset: UInt64(offset - count))
            let bytes = try handle.read(upToCount: count) ?? Data()
            guard bytes.count == count else { throw CocoaError(.fileReadUnknown) }
            return SHA256.hash(data: bytes)
        }

        mutating func read(_ handle: FileHandle, file: Transcript) throws -> [AgentReply] {
            var replies: [AgentReply] = []
            try handle.seek(toOffset: UInt64(offset))
            while offset < file.size {
                try Task.checkCancellation()
                guard let data = try handle.read(upToCount: min(64 * 1024, file.size - offset)), !data.isEmpty
                else { throw CocoaError(.fileReadUnknown) }
                var start = data.startIndex
                lines.append(data) { line in
                    // 用完成标记的字节位置生成稳定 ID，连续两轮相同的回答也应各收一次。
                    guard let end = data[start...].firstIndex(of: 10) else { return }
                    start = end + 1
                    if let reply = turn.consume(line, file: file, end: offset + start) {
                        replies.append(reply)
                    }
                }
                offset += data.count
            }
            return replies
        }
    }

    private struct Turn {
        private typealias Object = [String: Any]
        private var answer: (text: String, raw: String)?
        private var prompt: String?

        mutating func consume(_ line: Data, file: Transcript, end: Int) -> AgentReply? {
            guard let row = try? JSONSerialization.jsonObject(with: line) as? Object else {
                self = Turn()
                return nil
            }
            if row["type"] as? String == "turn_ended" {
                defer { self = Turn() }
                guard row["status"] as? String == "success", let answer else { return nil }
                // 文件截短再续写时相同位置可能产生不同的回复。
                let hash = SHA256.hash(data: Data(answer.text.utf8)).prefix(12)
                return AgentReply(
                    source: .cursor, sessionID: file.id, messageID: "\(file.id):\(end):\(Data(hash).base64EncodedString())",
                    date: file.modified, text: answer.text, project: nil, model: nil, durationMS: nil,
                    rawJSONL: answer.raw, prompt: prompt
                )
            }
            answer = nil
            let message = row["message"] as? Object ?? [:]
            let blocks = message["content"] as? [Object] ?? []
            let texts = blocks.compactMap { block -> String? in
                guard block["type"] as? String == "text", let text = block["text"] as? String,
                      !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
                return text
            }
            let text = texts.joined(separator: "\n")
            switch row["role"] as? String {
            case "user":
                // Cursor 会在问题前拼接编辑器上下文。只接受唯一明确的一段用户问题。
                let parts = text.components(separatedBy: "<user_query>")
                prompt = nil
                if parts.count == 2, let end = parts[1].range(of: "</user_query>") {
                    let query = parts[1][..<end.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
                    if !query.isEmpty { prompt = query }
                }
            case "assistant":
                guard !texts.isEmpty else { return nil }
                let plain = row.count == 2 && message.count == 1 && blocks.count == texts.count
                    && blocks.allSatisfy { $0.count == 2 }
                let raw = plain ? String(decoding: line, as: UTF8.self) : NotificationRecord.describe([
                    "role": "assistant", "message": ["content": texts.map { ["type": "text", "text": $0] }],
                ] as Object)
                answer = (text, raw)
            default: prompt = nil
            }
            return nil
        }
    }
}
