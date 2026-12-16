import Foundation
import CoreServices

public enum AgentStatus: Equatable, Sendable {
    case unauthorized
    case paused
    case connecting
    case watching
    case failed(String)
}

/// 与通知数据库授权分开保存。只在这一来源启用期间持有只读书签。
enum AgentGrant {
    enum GrantError: LocalizedError {
        case wrongDirectory(AgentSource)
        case denied

        var errorDescription: String? {
            switch self {
            case .wrongDirectory(let source): return "请选择 \(source.directoryHint) 文件夹。"
            case .denied: return "无法读取会话文件夹，请重新授权。"
            }
        }
    }

    private static func key(_ source: AgentSource) -> String { "agentFolder.\(source.rawValue)" }

    static func hasGrant(_ source: AgentSource) -> Bool {
        UserDefaults.standard.data(forKey: key(source)) != nil
    }

    static func clear(_ source: AgentSource) {
        UserDefaults.standard.removeObject(forKey: key(source))
    }

    static func save(_ source: AgentSource, folder: URL) throws {
        guard folder.standardizedFileURL.path == source.defaultDirectory.standardizedFileURL.path,
              (try? folder.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
        else { throw GrantError.wrongDirectory(source) }
        let data = try folder.bookmarkData(
            options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess],
            includingResourceValuesForKeys: nil, relativeTo: nil
        )
        UserDefaults.standard.set(data, forKey: key(source))
    }

    static func start(_ source: AgentSource) throws -> URL {
        guard let data = UserDefaults.standard.data(forKey: key(source)) else { throw GrantError.denied }
        var stale = false
        let folder = try URL(resolvingBookmarkData: data, options: [.withSecurityScope, .withoutUI],
                             relativeTo: nil, bookmarkDataIsStale: &stale)
        guard folder.standardizedFileURL.path == source.defaultDirectory.standardizedFileURL.path,
              folder.startAccessingSecurityScopedResource() else { throw GrantError.denied }
        if stale { try? save(source, folder: folder) }
        return folder
    }
}

/// 文件系统事件只负责唤醒。即使事件被合并或遗漏，仍以各文件上次的读取位置为准。
private final class DirectoryChanges {
    private final class Signal {
        let continuation: AsyncStream<Void>.Continuation
        init(_ continuation: AsyncStream<Void>.Continuation) { self.continuation = continuation }
    }
    private var stream: FSEventStreamRef?

    init(root: URL, signal: AsyncStream<Void>.Continuation) {
        let box = Signal(signal)
        defer { withExtendedLifetime(box) {} }
        var context = FSEventStreamContext(
            version: 0, info: Unmanaged.passUnretained(box).toOpaque(),
            retain: { pointer in
                guard let pointer else { return nil }
                return UnsafeRawPointer(Unmanaged<Signal>.fromOpaque(pointer).retain().toOpaque())
            },
            release: { pointer in
                if let pointer { Unmanaged<Signal>.fromOpaque(pointer).release() }
            }, copyDescription: nil
        )
        guard let stream = FSEventStreamCreate(nil, { _, info, _, _, _, _ in
            guard let info else { return }
            Unmanaged<Signal>.fromOpaque(info).takeUnretainedValue().continuation.yield()
        }, &context, [root.path] as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.6,
            FSEventStreamCreateFlags(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagNoDefer))
        else { return }
        FSEventStreamSetDispatchQueue(stream, .global(qos: .utility))
        if FSEventStreamStart(stream) {
            self.stream = stream
        } else {
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
        }
    }

    var active: Bool { stream != nil }

    deinit {
        if let stream {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
        }
    }
}

enum AgentMonitor {
    static func run(source: AgentSource, folder: URL,
                    update: @escaping @MainActor @Sendable (AgentStatus, [AgentReply]) -> Void) async {
        var reader = AgentSessionReader(source: source, root: folder)
        let (events, signal) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let changes = DirectoryChanges(root: folder, signal: signal)
        let interval = changes.active ? 30 : 3
        let timer = Task {
            while !Task.isCancelled {
                try await Task.sleep(for: .seconds(interval))
                signal.yield()
            }
        }
        defer {
            timer.cancel()
            signal.finish()
            withExtendedLifetime(changes) {}
        }
        signal.yield()
        for await _ in events {
            if Task.isCancelled { break }
            do {
                let replies = try reader.scan()
                let status: AgentStatus = reader.hadReadErrors
                    ? .failed("部分会话无法读取，其他会话仍在接收。请检查文件夹与授权。")
                    : .watching
                await update(status, replies)
            } catch {
                await update(.failed("无法读取 \(source.directoryHint)，请检查文件夹与授权。"), [])
            }
        }
    }
}
