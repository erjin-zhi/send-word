import Foundation
import Darwin

enum AgentFileIO {
    /// 目录枚举和打开之间可能发生替换。拒绝路径中的符号链接及非普通文件。
    static func openReadOnly(_ url: URL) throws -> FileHandle {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            close(fd)
            throw CocoaError(.fileReadUnknown)
        }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }
}

/// 只在换行处提交完整记录。过长的行跳至下一个换行，由解析器决定如何丢弃待处理消息。
struct AgentLineBuffer {
    static let limit = 1024 * 1024
    var pending = Data()
    var skipping = false

    mutating func append(_ data: Data, consume: (Data) -> Void) {
        var start = data.startIndex
        while start < data.endIndex {
            let end = data[start...].firstIndex(of: 10) ?? data.endIndex
            if !skipping && pending.count + (end - start) <= Self.limit {
                pending.append(data[start..<end])
            } else {
                skipping = true
                pending.removeAll()
            }
            if end < data.endIndex {
                if pending.last == 13 { pending.removeLast() }
                consume(pending)
                pending.removeAll()
                skipping = false
            }
            start = end + 1
        }
    }
}
