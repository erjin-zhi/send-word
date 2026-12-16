import Foundation
import SQLite3

/// OpenCode 将一轮中的多次模型调用分别存入 message，正文块另存于 part。
struct OpenCodeReader {
    private let database: URL
    private let since: Date
    private var previous: Stamp?
    private var seen: [String: Set<String>] = [:]

    init(root: URL, since: Date) {
        // SQLite 的 NOFOLLOW 也检查上级目录，需要展开系统的 /var 等别名。
        if let path = realpath(root.path, nil) {
            defer { free(path) }
            database = URL(fileURLWithPath: String(cString: path)).appendingPathComponent("opencode.db")
        } else {
            database = root.appendingPathComponent("opencode.db")
        }
        self.since = since
    }

    mutating func scan() throws -> [AgentReply] {
        let stamp = try Stamp(database)
        guard stamp != previous else { return [] }
        let baseline = previous == nil
        let replies = try read(stamp, preview: false)
        for reply in replies { seen[reply.sessionID, default: []].insert(reply.messageID) }
        previous = stamp
        return baseline ? [] : replies.reversed()
    }

    mutating func preview() throws -> AgentReply? {
        try read(Stamp(database), preview: true).first
    }

    /// 每次变化都重新打开，兼容重启和数据库替换。忽略读取本身可能引起的 -shm 事件。
    private struct Stamp: Equatable {
        struct File: Equatable {
            let inode: ino_t
            let size: off_t
            let seconds: Int
            let nanoseconds: Int

            init?(_ path: String) throws {
                var info = stat()
                guard lstat(path, &info) == 0 else {
                    if errno == ENOENT { return nil }
                    throw CocoaError(.fileReadNoPermission)
                }
                guard info.st_mode & S_IFMT == S_IFREG else { throw CocoaError(.fileReadNoPermission) }
                inode = info.st_ino
                size = info.st_size
                seconds = info.st_mtimespec.tv_sec
                nanoseconds = info.st_mtimespec.tv_nsec
            }
        }

        let main: File
        let wal: File?
        var activeWAL: Bool { (wal?.size ?? 0) > 0 }

        init(_ url: URL) throws {
            guard let file = try File(url.path) else { throw CocoaError(.fileReadNoSuchFile) }
            main = file
            wal = try File(url.path + "-wal")
            // 缺少共享内存时不能让 SQLite 自行创建，等写入端准备好再读。
            if activeWAL, try File(url.path + "-shm") == nil { throw CocoaError(.fileReadNoPermission) }
        }
    }

    private func read(_ stamp: Stamp, preview: Bool) throws -> [AgentReply] {
        let uri = database.absoluteString + (stamp.activeWAL ? "?mode=ro" : "?mode=ro&immutable=1")
        var connection: OpaquePointer?
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX | SQLITE_OPEN_URI | SQLITE_OPEN_NOFOLLOW
        guard sqlite3_open_v2(uri, &connection, flags, nil) == SQLITE_OK, let db = connection else {
            sqlite3_close(connection)
            throw CocoaError(.fileReadNoPermission)
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 300)
        let rows = try prepare(db, Self.messages)
        defer { sqlite3_finalize(rows) }
        let parts = try prepare(db, Self.parts)
        defer { sqlite3_finalize(parts) }
        sqlite3_bind_double(rows, 1, preview ? 0 : since.timeIntervalSince1970 * 1000)
        var replies: [AgentReply] = []
        while try next(rows) {
            try Task.checkCancellation()
            guard let session = string(rows, 0), let id = string(rows, 1),
                  preview || seen[session]?.contains(id) != true else { continue }
            let completed = sqlite3_column_int64(rows, 2)
            let started = sqlite3_column_int64(rows, 3)
            // 参数取自同一条查询的当前行，不在 SQL 中拼接会话、消息标识。
            sqlite3_reset(parts)
            for index: Int32 in [0, 1, 2, 3, 4] {
                sqlite3_bind_value(parts, index + 1, sqlite3_column_value(rows, index))
            }
            var answer: [String] = [], prompt: [String] = []
            var toolCount = 0
            while try next(parts) {
                switch string(parts, 0) {
                case "tool": toolCount += 1
                case "text":
                    guard let text = string(parts, 2) else { continue }
                    if string(parts, 1) == id { answer.append(text) } else { prompt.append(text) }
                default: break
                }
            }
            guard !answer.isEmpty else { continue }
            let text = answer.joined(separator: "\n")
            let project = string(rows, 5).flatMap { $0 == "/" ? nil : ($0 as NSString).lastPathComponent }
            let raw = NotificationRecord.describe(["role": "assistant", "text": text, "completed": completed] as [String: Any])
            var reply = AgentReply(
                source: .openCode, sessionID: session, messageID: id,
                date: Date(timeIntervalSince1970: Double(completed) / 1000), text: text,
                project: project, model: string(rows, 6),
                durationMS: started > 0 && started <= completed ? Int(completed - started) : nil,
                rawJSONL: raw
            )
            reply.sessionTitle = string(rows, 7)
            reply.prompt = prompt.isEmpty ? nil : prompt.joined(separator: "\n")
            reply.toolCount = toolCount
            replies.append(reply)
            if preview { break }
        }
        return replies
    }

    // time_updated 会因迁移而改变。用真实完成时间筛选，不能仅依靠递增时间戳去重。
    private static let messages = """
        SELECT m.session_id, m.id, json_extract(m.data, '$.time.completed') AS completed,
               u.time_created, u.id, coalesce(json_extract(m.data, '$.path.cwd'), s.directory),
               json_extract(m.data, '$.modelID'), s.title
        FROM message m
        JOIN session s ON s.id = m.session_id AND s.parent_id IS NULL
        JOIN message u ON u.session_id = m.session_id
            AND u.id = CASE WHEN json_valid(m.data) THEN json_extract(m.data, '$.parentID') END
        WHERE json_valid(m.data) AND json_valid(u.data)
          AND json_extract(u.data, '$.role') = 'user'
          AND json_extract(m.data, '$.role') = 'assistant'
          AND json_extract(m.data, '$.finish') = 'stop'
          AND json_extract(m.data, '$.error') IS NULL
          AND NOT coalesce(json_extract(m.data, '$.summary'), 0)
          AND NOT coalesce(json_extract(m.data, '$.synthetic'), 0)
          AND coalesce(json_extract(m.data, '$.agent'), '') NOT IN ('compaction','summary','title')
          AND coalesce(json_extract(m.data, '$.mode'), '') NOT IN ('compaction','summary','title')
          AND typeof(completed) = 'integer' AND completed >= ?1
        ORDER BY completed DESC, m.id DESC
        """

    // 仅收集本轮的工具数量，不读工具参数、结果和推理内容；中间调用的 text 不参与拼接。
    private static let parts = """
        SELECT json_extract(p.data, '$.type') AS kind, p.message_id,
               CASE WHEN json_extract(p.data, '$.type') = 'text' THEN json_extract(p.data, '$.text') END
        FROM message m JOIN part p ON p.session_id = m.session_id AND p.message_id = m.id
        WHERE m.session_id = ?1 AND json_valid(m.data) AND json_valid(p.data)
          AND NOT coalesce(json_extract(p.data, '$.synthetic'), 0)
          AND NOT coalesce(json_extract(p.data, '$.ignored'), 0)
          AND ((kind = 'text' AND m.id IN (?2, ?5))
            OR (kind = 'tool' AND m.time_created BETWEEN ?4 AND ?3
                AND json_extract(m.data, '$.role') = 'assistant' AND json_extract(m.data, '$.parentID') = ?5))
        ORDER BY p.id
        """

    private func prepare(_ db: OpaquePointer, _ sql: String) throws -> OpaquePointer {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement
        else { throw CocoaError(.fileReadCorruptFile) }
        return statement
    }

    private func next(_ statement: OpaquePointer) throws -> Bool {
        switch sqlite3_step(statement) {
        case SQLITE_ROW: return true
        case SQLITE_DONE: return false
        default: throw CocoaError(.fileReadUnknown)
        }
    }

    private func string(_ statement: OpaquePointer, _ index: Int32) -> String? {
        guard let bytes = sqlite3_column_text(statement, index) else { return nil }
        let text = String(decoding: UnsafeBufferPointer(start: bytes, count: Int(sqlite3_column_bytes(statement, index))), as: UTF8.self)
        return text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : text
    }
}
