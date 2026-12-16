import Foundation
import libzstd

/// DSH 在同一文件中连续追加 Zstandard 帧。帧边界和 JSONL 行边界不一定重合。
/// 保留最后一个已校验帧的解析状态，写到一半的帧下次从该帧开头重读。
struct DSHFrameReader {
    private var offset = 0
    private var lines = AgentLineBuffer()
    private var transcript = DSHTranscript()

    mutating func read(_ handle: FileHandle, through size: Int, ignoringThrough baseline: Int) throws -> [AgentReply] {
        try handle.seek(toOffset: UInt64(offset))
        guard let decoder = ZSTD_createDStream() else { throw CocoaError(.fileReadUnknown) }
        defer { ZSTD_freeDStream(decoder) }
        guard ZSTD_isError(ZSTD_initDStream(decoder)) == 0 else { throw CocoaError(.fileReadCorruptFile) }
        var output = Data(count: ZSTD_DStreamOutSize())
        var position = offset
        var replies: [AgentReply] = []
        var frameReplies: [AgentReply] = []
        var working = self

        while position < size {
            try Task.checkCancellation()
            let count = min(size - position, 128 * 1024)
            guard let chunk = try handle.read(upToCount: count), !chunk.isEmpty else { break }
            try chunk.withUnsafeBytes { bytes in
                var input = ZSTD_inBuffer(src: bytes.baseAddress, size: bytes.count, pos: 0)
                while input.pos < input.size {
                    try Task.checkCancellation()
                    let before = input.pos
                    let (remaining, written) = output.withUnsafeMutableBytes { destination in
                        var buffer = ZSTD_outBuffer(dst: destination.baseAddress, size: destination.count, pos: 0)
                        let result = ZSTD_decompressStream(decoder, &buffer, &input)
                        return (result, buffer.pos)
                    }
                    guard ZSTD_isError(remaining) == 0, input.pos > before || written > 0 else {
                        throw CocoaError(.fileReadCorruptFile)
                    }
                    working.lines.append(output.prefix(written)) { line in
                        let seed = working.transcript.seedGeneration
                        if let reply = working.transcript.consume(line) { frameReplies.append(reply) }
                        if seed != working.transcript.seedGeneration { frameReplies.removeAll() }
                    }
                    if remaining == 0 {
                        if working.transcript.seedGeneration != transcript.seedGeneration { replies.removeAll() }
                        working.offset = position + input.pos
                        if working.offset > baseline { replies.append(contentsOf: frameReplies) }
                        frameReplies.removeAll()
                        self = working
                    }
                }
            }
            position += chunk.count
        }
        return replies
    }
}
