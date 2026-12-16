import Foundation

private protocol AgentReading {
    var hadReadErrors: Bool { get }
    mutating func scan() throws -> [AgentReply]
    mutating func preview() throws -> AgentReply?
}

extension OpenCodeReader: AgentReading {
    var hadReadErrors: Bool { false }
}
extension CursorReader: AgentReading {}

/// 监听和手动预览使用相同的来源选择，避免数据库或压缩记录被当成普通 JSONL。
struct AgentSessionReader {
    private var reader: any AgentReading
    var hadReadErrors: Bool { reader.hadReadErrors }

    init(source: AgentSource, root: URL, since: Date = Date()) {
        switch source {
        case .openCode: reader = OpenCodeReader(root: root, since: since)
        case .cursor: reader = CursorReader(root: root, since: since)
        case .codex, .claudeCode, .pi, .dsh:
            reader = TranscriptFileReader(source: source, root: root, since: since)
        }
    }

    mutating func scan() throws -> [AgentReply] { try reader.scan() }
    mutating func preview() throws -> AgentReply? { try reader.preview() }
}


/// 每个来源一个读取器，在后台串行使用。首次扫描只记文件末尾，之后按文件分别续读。
private struct TranscriptFileReader: AgentReading {
    let source: AgentSource
    let root: URL
    let since: Date
    private var cursors: [URL: Cursor] = [:]
    private var initialized = false
    // 只保留已接收轮次的标识，文件重写也不会重放之前的回复。
    private var seen: [String: Set<String>] = [:]
    private(set) var hadReadErrors = false

    init(source: AgentSource, root: URL, since: Date = Date()) {
        self.source = source
        self.root = root.resolvingSymlinksInPath()
        self.since = since
    }

    mutating func scan() throws -> [AgentReply] {
        let files = try sessionFiles()
        var replies: [AgentReply] = []
        for file in files {
            try Task.checkCancellation()
            var cursor: Cursor
            if let previous = cursors[file.url], previous.identity.isEqual(file.identity),
               previous.offset <= file.size {
                if previous.offset == file.size { continue }
                cursor = previous
            } else {
                // 初次连接只记下文件大小。后续新文件或重写的文件还要校验每条消息的完成时间。
                let offset = !initialized || file.modified < since ? file.size : 0
                cursor = Cursor(identity: file.identity, offset: offset)
            }
            if cursor.offset < file.size {
                do {
                    for reply in try cursor.read(file, source: source) where reply.date >= since {
                        if seen[file.sessionID, default: []].insert(reply.messageID).inserted {
                            replies.append(reply)
                        }
                    }
                } catch {
                    try Task.checkCancellation()
                    // 文件可能刚被工具移走；失败时保留原偏移量，不影响其他会话。
                    if !Self.disappeared(error) { hadReadErrors = true }
                    continue
                }
            }
            cursors[file.url] = cursor
        }
        if !hadReadErrors {
            let live = Set(files.map(\.url))
            cursors = cursors.filter { live.contains($0.key) }
        }
        initialized = true
        return replies.sorted { $0.date < $1.date }
    }

    /// 用户主动预览时才读取历史，最多检查 32 个文件。压缩流需从首帧恢复上下文。
    /// 不更新任何监听位置，也不进入转发队列。
    mutating func preview() throws -> AgentReply? {
        let files = try sessionFiles().sorted { $0.modified > $1.modified }
        var latest: AgentReply?
        for file in files.prefix(32) {
            try Task.checkCancellation()
            if let latest, file.modified < latest.date { break }
            let offset = source == .dsh ? 0 : max(0, file.size - AgentLineBuffer.limit)
            var cursor = Cursor(identity: file.identity, offset: offset)
            guard let replies = try? cursor.read(file, source: source) else { continue }
            for reply in replies where reply.date >= (latest?.date ?? .distantPast) {
                latest = reply
            }
        }
        return latest
    }

    private struct SessionFile {
        let url: URL
        let identity: NSCopying & NSObjectProtocol & NSSecureCoding
        let sessionID: String
        let size: Int
        let modified: Date
    }

    private static func disappeared(_ error: Error) -> Bool {
        (error as? CocoaError)?.code == .fileReadNoSuchFile || (error as? POSIXError)?.code == .ENOENT
    }

    private static let keys: Set<URLResourceKey> = [
        .isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey,
        .fileSizeKey, .fileResourceIdentifierKey, .contentModificationDateKey,
    ]

    private var directoryDepth: Int {
        switch source {
        case .codex: return 3  // 年 / 月 / 日
        case .dsh: return 2    // 项目 / session-UUID
        default: return 1     // 项目
        }
    }

    private func sessionID(for file: URL) -> String? {
        if source == .dsh {
            guard ["session.v4.jsonl.zstd", "session.jsonl.zstd"].contains(file.lastPathComponent) else { return nil }
            let folder = file.deletingLastPathComponent().lastPathComponent
            guard folder.hasPrefix("session-"), UUID(uuidString: String(folder.dropFirst(8))) != nil else { return nil }
            return folder.lowercased()
        }
        guard file.pathExtension == "jsonl" else { return nil }
        let name = file.deletingPathExtension().lastPathComponent
        if source == .pi {
            // Pi 允许自定义会话 ID。仍须与首行声明的 id 严格一致。
            guard let separator = name.firstIndex(of: "_"), name.prefix(upTo: separator).contains("T") else { return nil }
            let id = String(name[name.index(after: separator)...])
            return id.isEmpty ? nil : id.lowercased()
        }
        if source == .codex && !name.hasPrefix("rollout-") { return nil }
        let id = source == .codex ? String(name.suffix(36)) : name
        return UUID(uuidString: id) != nil ? id.lowercased() : nil
    }

    /// 只枚举各自布局中存放主会话的目录，避免进入子代理与附件目录。
    private mutating func sessionFiles() throws -> [SessionFile] {
        hadReadErrors = false
        var files: [SessionFile] = []
        func list(_ directory: URL, depth: Int) throws {
            let items = try FileManager.default.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: Array(Self.keys), options: .skipsHiddenFiles
            )
            for item in items {
                guard let info = try? item.resourceValues(forKeys: Self.keys), info.isSymbolicLink == false else { continue }
                if depth < directoryDepth {
                    guard info.isDirectory == true else { continue }
                    if source == .codex {
                        let name = item.lastPathComponent
                        guard name.count == (depth == 0 ? 4 : 2), name.allSatisfy(\.isNumber) else { continue }
                    }
                    do { try list(item, depth: depth + 1) }
                    catch { if !Self.disappeared(error) { hadReadErrors = true } }
                } else if info.isRegularFile == true {
                    guard let id = sessionID(for: item), let size = info.fileSize,
                          let identity = info.fileResourceIdentifier, let modified = info.contentModificationDate
                    else { continue }
                    files.append(SessionFile(url: item, identity: identity, sessionID: id, size: size, modified: modified))
                }
            }
        }
        try list(root, depth: 0)
        return files
    }

    private struct Cursor {
        let identity: NSCopying & NSObjectProtocol & NSSecureCoding
        var offset: Int
        var transcript: AgentTranscript?
        var lines = AgentLineBuffer()
        var compressed: DSHFrameReader?

        mutating func read(_ file: SessionFile, source: AgentSource) throws -> [AgentReply] {
            let size = file.size
            let handle = try AgentFileIO.openReadOnly(file.url)
            defer { try? handle.close() }
            if source == .dsh {
                var frames = compressed ?? DSHFrameReader()
                let replies = try frames.read(handle, through: size, ignoringThrough: offset)
                compressed = frames
                offset = size
                return replies.filter { $0.sessionID.lowercased() == file.sessionID }
            }
            if transcript == nil {
                transcript = AgentTranscript(source: source)
                if source == .codex || source == .pi, offset > 0 {
                    // 已经在进行的会话只补读首行，确认是主会话及其项目。
                    var header = Data()
                    while header.count < min(offset, AgentLineBuffer.limit) {
                        let count = min(32 * 1024, min(offset, AgentLineBuffer.limit) - header.count)
                        guard let data = try handle.read(upToCount: count), !data.isEmpty else { break }
                        if let newline = data.firstIndex(of: 10) {
                            header.append(data.prefix(upTo: newline))
                            _ = transcript?.consume(header)
                            header.removeAll()
                            break
                        }
                        header.append(data)
                    }
                    // 监听启动时可能刚好只写了半行 session_meta。
                    if header.count == offset { lines.pending = header }
                }
                if offset > 0, lines.pending.isEmpty {
                    try handle.seek(toOffset: UInt64(offset - 1))
                    lines.skipping = try handle.read(upToCount: 1)?.first != 10
                }
            }
            try handle.seek(toOffset: UInt64(offset))
            var replies: [AgentReply] = []
            while offset < size {
                try Task.checkCancellation()
                guard let chunk = try handle.read(upToCount: min(size - offset, 64 * 1024)), !chunk.isEmpty else { break }
                offset += chunk.count
                lines.append(chunk) { line in
                    if let reply = transcript?.consume(line),
                       reply.sessionID.lowercased() == file.sessionID { replies.append(reply) }
                }
            }
            return replies
        }
    }
}
