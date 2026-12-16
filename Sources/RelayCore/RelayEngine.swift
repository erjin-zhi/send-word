import Foundation
import Combine

public enum AccessStatus: Equatable, Sendable {
    case unknown
    case ok
    case denied(String)
}

/// 一次发送是怎么触发的。
public enum DeliveryTrigger: Sendable {
    /// 按规则自动转发。
    case rule
    /// 用户在记录或详情里手动发送、重发。
    case manual
    /// WebHook 页的测试消息（示例数据）。
    case test
}

public struct DeliveryLogEntry: Identifiable, Sendable {
    public let id = UUID()
    public let time: Date
    public let appName: String
    public let title: String
    public let result: DeliveryResult
    /// 被转发的那条通知（只存在内存里，不写入磁盘）。
    public let record: NotificationRecord
    public var trigger: DeliveryTrigger = .rule
}

/// 转发引擎：定时检查通知数据库，发现新通知就按规则转发。
@MainActor
public final class RelayEngine: ObservableObject {
    @Published public var config: RelayConfig {
        didSet {
            guard config != oldValue else { return }
            do { try saveConfig(config) } catch { lastError = "保存配置失败：\(error.localizedDescription)" }
            updateAgents(from: oldValue)
        }
    }
    @Published public private(set) var access: AccessStatus = .unknown
    @Published public private(set) var agentStatus: [AgentSource: AgentStatus] = [:]
    public var hasActiveAgent: Bool { agentStatus.values.contains { $0 == .watching || $0 == .connecting } }
    @Published public private(set) var recent: [NotificationRecord] = []
    @Published public private(set) var log: [DeliveryLogEntry] = []
    /// 系统里登记过通知的 App（Bundle ID → 显示名）。
    @Published public private(set) var knownApps: [String: String] = [:]
    /// 每个 App 在系统通知里现有的条数和最近时间，键是小写 Bundle ID。
    @Published public private(set) var appActivity: [String: AppActivity] = [:]
    @Published public private(set) var forwardedCount = 0
    @Published public var lastError: String?
    /// 授权和读取过程的记录，显示在“系统通知 → 技术细节”里。
    @Published public private(set) var diagnostics: [String] = []

    private let store: NotificationStore
    private var lastRecID: Int64?
    private var timer: Timer?
    private var lastOpenAttempt = Date.distantPast
    private let pollInterval: TimeInterval
    private let session: URLSession
    private let saveConfig: (RelayConfig) throws -> Void
    private var agentTasks: [AgentSource: Task<Void, Never>] = [:]
    private var agentDeliveries: [UUID: (source: AgentSource, webhook: UUID, task: Task<Void, Never>, manual: Bool)] = [:]
    private var agentForwardingSince: [AgentSource: [UUID: Date]] = [:]
    private var nextAgentID: Int64 = -1

    public convenience init(store: NotificationStore = NotificationStore(), pollInterval: TimeInterval = 1.0, session: URLSession = .shared) {
        self.init(store: store, pollInterval: pollInterval, session: session, config: ConfigStore.load(), saveConfig: ConfigStore.save)
        note(RealHome.isSandboxed ? "运行在沙盒中" : "未使用沙盒")
        note(FolderGrant.restore())
    }

    init(store: NotificationStore, pollInterval: TimeInterval, session: URLSession, config: RelayConfig,
         saveConfig: @escaping (RelayConfig) throws -> Void) {
        self.store = store
        self.pollInterval = pollInterval
        self.session = session
        self.config = config
        self.saveConfig = saveConfig
    }

    public func note(_ text: String) {
        let line = "\(Date().formatted(date: .omitted, time: .standard))  \(text)"
        diagnostics.append(line)
        if diagnostics.count > 40 { diagnostics.removeFirst(diagnostics.count - 40) }
        debugLog(text)
        Self.appendToLogFile(line)
    }

    /// 沿用历史日志目录，诊断记录同时写到 `~/Library/Logs/notify-relay/diagnostics.log`（沙盒里在 App 容器内）。
    public static var logFileURL: URL {
        FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Logs/notify-relay/diagnostics.log")
    }

    private static func appendToLogFile(_ line: String) {
        let url = logFileURL
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        f.timeZone = .current
        let data = Data((f.string(from: Date()) + " " + line + "\n").utf8)
        if let h = try? FileHandle(forWritingTo: url) {
            h.seekToEndOfFile(); h.write(data); try? h.close()
        } else {
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: url)
        }
    }

    /// 用户在选择窗口里选中了文件夹。
    public func grantFolder(_ url: URL) {
        do {
            try FolderGrant.save(url)
            note("已保存文件夹授权：\(url.path)")
        } catch {
            note("\(error)")
            lastError = "\(error)"
            return
        }
        retryAccess()
        if access == .ok { note("通过文件夹授权读到了通知数据库") }
        else if case .denied(let m) = access { note("文件夹已授权，但仍然读不到：\(m)") }
    }

    public var databasePath: String { store.path }

    public func start() {
        guard timer == nil else { return }
        poll()
        let t = Timer(timeInterval: pollInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
        for source in AgentSource.allCases { refreshAgent(source) }
    }

    public func stop() {
        timer?.invalidate()
        timer = nil
        for source in AgentSource.allCases { refreshAgent(source) }
        for delivery in agentDeliveries.values { delivery.task.cancel() }
    }

    public func authorizeAgent(_ source: AgentSource, folder: URL) throws {
        try AgentGrant.save(source, folder: folder)
        if config[agent: source].enabled {
            refreshAgent(source)
        } else {
            config[agent: source].enabled = true
        }
    }

    public func revokeAgent(_ source: AgentSource) {
        AgentGrant.clear(source)
        config[agent: source] = AgentRule()
        refreshAgent(source)
    }

    /// 手动预览和转发分离：预览本身不写进「最近通知」，也不记到转发记录；在详情里手动发送时才写转发记录。
    public func previewAgent(_ source: AgentSource) async throws -> AgentReply? {
        guard agentStatus[source] == .watching else { return nil }
        let folder = try AgentGrant.start(source)
        defer { folder.stopAccessingSecurityScopedResource() }
        let task = Task.detached(priority: .userInitiated) {
            var reader = AgentSessionReader(source: source, root: folder)
            return try reader.preview()
        }
        let reply = try await withTaskCancellationHandler {
            try await task.value
        } onCancel: { task.cancel() }
        return agentStatus[source] == .watching ? reply : nil
    }

    /// 暂停或更换地址时停止后续分段。重新启用的目标只接收此后完成的回复。
    private func updateAgents(from oldValue: RelayConfig) {
        for source in AgentSource.allCases {
            if config[agent: source].enabled != oldValue[agent: source].enabled {
                refreshAgent(source)
            }
            let previous = oldValue.targets(for: source)
            let current = config.targets(for: source)
            for hook in previous where !current.contains(where: { $0.id == hook.id && $0.url == hook.url }) {
                // 用户手动发送的测试不因配置变化中断。
                for delivery in agentDeliveries.values where delivery.source == source && delivery.webhook == hook.id && !delivery.manual {
                    delivery.task.cancel()
                }
                agentForwardingSince[source]?[hook.id] = nil
            }
            for hook in current where !previous.contains(where: { $0.id == hook.id && $0.url == hook.url }) {
                agentForwardingSince[source, default: [:]][hook.id] = Date()
            }
        }
    }

    private func refreshAgent(_ source: AgentSource) {
        agentTasks.removeValue(forKey: source)?.cancel()
        guard AgentGrant.hasGrant(source) else { agentStatus[source] = .unauthorized; return }
        guard timer != nil, config[agent: source].enabled else { agentStatus[source] = .paused; return }
        do {
            let folder = try AgentGrant.start(source)
            agentStatus[source] = .connecting
            let update: @MainActor @Sendable (AgentStatus, [AgentReply]) -> Void = { [weak self] status, replies in
                guard let self, !Task.isCancelled else { return }
                if self.agentStatus[source] != status { self.agentStatus[source] = status }
                for reply in replies { self.receive(reply) }
            }
            agentTasks[source] = Task.detached(priority: .utility) {
                defer { folder.stopAccessingSecurityScopedResource() }
                await AgentMonitor.run(source: source, folder: folder, update: update)
            }
        } catch {
            agentStatus[source] = .failed("无法恢复会话文件夹授权，请重新授权。")
        }
    }

    func receive(_ reply: AgentReply) {
        let record = reply.record(recID: nextAgentID)
        nextAgentID -= 1
        remember(record)
        for webhook in config.targets(for: reply.source) {
            // 文件写入和监听有延时，暂停期间完成的回复在恢复后也不能补发。
            if let since = agentForwardingSince[reply.source]?[webhook.id], reply.date < since { continue }
            deliver(record, to: webhook)
        }
    }

    /// 截图用：把一条示例回复当成新收到的回复处理。只在 `SEND_WORD_SNAPSHOT` 模式下调用。
    @discardableResult
    public func receiveDemo(_ record: NotificationRecord) -> Bool {
        guard let reply = record.agentReply else { return false }
        receive(reply)
        return true
    }

    /// 把一条回复（或预览中的回复）实际发到某个 WebHook，用来测试通道。不会写进「最近通知」。
    public func send(_ reply: AgentReply, to webhook: Webhook) {
        let record = reply.record(recID: nextAgentID)
        nextAgentID -= 1
        deliver(record, to: webhook, manual: true)
    }

    /// 立即重试打开数据库（比如用户刚授权完）。
    public func retryAccess() {
        lastOpenAttempt = .distantPast
        poll()
    }

    private static let debug = ProcessInfo.processInfo.environment["SEND_WORD_DEBUG"] == "1"
    fileprivate func debugLog(_ message: @autoclosure () -> String) {
        guard Self.debug else { return }
        FileHandle.standardError.write(Data("[SendWord] \(message())\n".utf8))
    }

    func poll() {
        if !store.isOpen {
            // 打不开时每 5 秒重试一次，等用户去授权。
            guard Date().timeIntervalSince(lastOpenAttempt) >= 5 else { return }
            lastOpenAttempt = Date()
            do {
                try store.open()
                if access != .ok { note("已能读取通知数据库\(store.isSnapshotMode ? "（快照方式）" : "")") }
                access = .ok
                refreshKnownApps()
            } catch {
                let message = "\(error)"
                if access != .denied(message) { note("读取通知数据库失败：\(message)") }
                access = .denied(message)
                return
            }
        }
        do {
            if lastRecID == nil {
                // 第一次只记住当前位置，不把历史通知全发一遍。
                lastRecID = try store.maxRecordID()
                debugLog("opened \(store.path), starting after rec_id \(lastRecID!)")
                loadHistory()
                return
            }
            let rows = try store.records(after: lastRecID!)
            guard !rows.isEmpty else { return }
            lastRecID = rows.last!.recID
            debugLog("\(rows.count) new record(s), last rec_id \(lastRecID!)")
            for row in rows { handle(row) }
        } catch {
            debugLog("poll failed: \(error)")
            store.close()
            access = .denied("\(error)")
        }
    }

    /// 启动时把系统里最近的通知放进“最近通知”，只显示，不转发。
    private func loadHistory() {
        guard recent.isEmpty, let rows = try? store.latestRecords(limit: 50) else { return }
        recent = rows.reversed().compactMap { row in
            NotificationRecord.parse(
                recID: row.recID, bundleID: row.bundleID, appName: AppNameResolver.shared.name(for: row.bundleID),
                data: row.data, deliveredDate: row.deliveredDate
            )
        }
    }

    private func handle(_ row: RawRecord) {
        let name = AppNameResolver.shared.name(for: row.bundleID)
        guard let record = NotificationRecord.parse(
            recID: row.recID, bundleID: row.bundleID, appName: name,
            data: row.data, deliveredDate: row.deliveredDate
        ) else { debugLog("cannot parse rec_id \(row.recID)"); return }

        if knownApps[row.bundleID] == nil { knownApps[row.bundleID] = name }
        // 只记录系统是否显示过，不记录通知内容。
        let shown = row.presented.map { $0 ? "已显示" : "未显示" } ?? "未知"
        note("收到 \(name) 的通知（rec_id \(row.recID)）：系统\(shown)，样式 \(row.style.map(String.init) ?? "未知")")
        remember(record)
        for webhook in config.targets(for: record.bundleID) {
            deliver(record, to: webhook)
        }
    }

    private func remember(_ record: NotificationRecord) {
        recent.insert(record, at: 0)
        if recent.count > 100 { recent.removeLast(recent.count - 100) }
    }

    /// `manual` 为 true 时是用户手动测试或重发，不计入「已转发」条数。
    public func deliver(_ record: NotificationRecord, to webhook: Webhook, manual: Bool = false) {
        let session = self.session
        let id = UUID()
        let task = Task {
            defer { agentDeliveries[id] = nil }
            guard !Task.isCancelled else { return }
            let result = await WebhookSender.send(record, to: webhook, session: session)
            debugLog("\(record.appName) → \(webhook.name): \(result.summary)")
            if result.ok, !manual { forwardedCount += 1 }
            log.insert(DeliveryLogEntry(time: Date(), appName: record.appName, title: record.title ?? record.body ?? "", result: result, record: record, trigger: manual ? .manual : .rule), at: 0)
            if log.count > 200 { log.removeLast(log.count - 200) }
        }
        if let source = record.agentReply?.source {
            agentDeliveries[id] = (source, webhook.id, task, manual)
        }
    }

    /// 某个 WebHook 最近一次测试消息的结果。
    @Published public private(set) var testResults: [UUID: DeliveryResult] = [:]

    public func sendTest(to webhook: Webhook, agent: Bool? = nil) {
        let session = self.session
        Task {
            let sample = TemplateRenderer.sample(for: webhook.template, agent: agent, destination: webhook.destinationURL)
            let result = await WebhookSender.send(sample, to: webhook, session: session)
            testResults[webhook.id] = result
            log.insert(DeliveryLogEntry(time: Date(), appName: "测试消息", title: "测试通知", result: result, record: sample, trigger: .test), at: 0)
            if log.count > 200 { log.removeLast(log.count - 200) }
        }
    }

    public func refreshKnownApps() {
        guard store.isOpen, let ids = try? store.appIdentifiers() else { return }
        var apps: [String: String] = [:]
        for id in ids { apps[id] = AppNameResolver.shared.name(for: id) }
        knownApps = apps
        // 键统一用小写 Bundle ID。
        appActivity = Dictionary(((try? store.appActivity()) ?? [:]).map { ($0.key.lowercased(), $0.value) }, uniquingKeysWith: { a, _ in a })
    }

    // MARK: - 编辑配置的便捷方法

    public func addRule(bundleID: String, appName: String) {
        guard config.rule(for: bundleID) == nil else { return }
        config.appRules.append(AppRule(bundleID: bundleID, appName: appName, webhookIDs: config.defaultRule.webhookIDs))
    }

    public func removeWebhook(_ id: UUID) {
        var c = config
        c.webhooks.removeAll { $0.id == id }
        for i in c.appRules.indices { c.appRules[i].webhookIDs.removeAll { $0 == id } }
        for source in AgentSource.allCases where c[agent: source].webhookIDs.contains(id) {
            c[agent: source].webhookIDs.removeAll { $0 == id }
        }
        c.defaultRule.webhookIDs.removeAll { $0 == id }
        config = c
    }
}
