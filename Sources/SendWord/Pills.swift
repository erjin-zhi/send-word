import SwiftUI
import RelayCore

/// 小圆角标签：在表格里标出来源和发送状态，颜色比文字更容易扫到。
struct TagPill: View {
    let text: String
    let color: Color

    var body: some View {
        Text(text)
            .font(.caption2.weight(.medium))
            .lineLimit(1)
            .padding(.horizontal, 6)
            .padding(.vertical, 1)
            .foregroundStyle(color)
            .background(Capsule().fill(color.opacity(0.15)))
            .overlay(Capsule().strokeBorder(color.opacity(0.25), lineWidth: 0.5))
    }
}

extension Color {
    /// 中性标签色：系统语义色，深色模式下也清楚。
    static let secondaryTag = Color(nsColor: .secondaryLabelColor)
}

extension AgentSource {
    /// 每种工具固定一种颜色，列表里扫一眼就能分开。
    var accentColor: Color {
        switch self {
        case .codex: return .purple
        case .claudeCode: return .orange
        case .dsh: return .blue
        case .pi: return .pink
        case .openCode: return .teal
        case .cursor: return .indigo
        }
    }
}

/// 一条记录的来源：系统通知或某个 AI 工具。
struct RecordSourcePill: View {
    let record: NotificationRecord

    var body: some View {
        if let source = record.agentReply?.source {
            TagPill(text: source.name, color: source.accentColor)
        } else {
            TagPill(text: "系统", color: .secondaryTag)
        }
    }
}

/// 一条记录的发送结果，以本次运行里的转发记录为准。
enum RecordDeliveryState {
    /// 按当前规则没有要发往的 WebHook（包括总开关关闭、规则关闭）。
    case notConfigured
    /// 有目标，但这次运行里没有发出记录：连接前或暂停期间的通知、正在发送、或已被日志淘汰。
    case noRecord
    case sent
    case partial(ok: Int, total: Int)
    case failed(count: Int)

    var text: String {
        switch self {
        case .notConfigured: return "不转发"
        case .noRecord: return "未发送"
        case .sent: return "已转发"
        case .partial(let ok, let total): return "\(ok)/\(total) 成功"
        case .failed: return "失败"
        }
    }

    var help: String {
        switch self {
        case .notConfigured: return "按当前规则不会转发这条通知，点开详情可以手动发送"
        case .noRecord: return "有转发目标，但这次运行里没有发送记录（连接前或暂停期间的通知不会补发）。点开详情可以手动发送"
        case .sent: return "已成功发到所有目标"
        case .partial: return "部分目标发送失败，点开详情查看"
        case .failed: return "发送失败，点开详情重试"
        }
    }

    var color: Color {
        switch self {
        case .notConfigured, .noRecord: return .secondaryTag
        case .sent: return .green
        case .partial: return .orange
        case .failed: return .red
        }
    }
}

struct RecordStatusPill: View {
    let state: RecordDeliveryState

    var body: some View {
        TagPill(text: state.text, color: state.color).help(state.help)
    }
}

extension RelayEngine {
    /// 这条记录按当前配置会发往哪些 WebHook。
    func targets(for record: NotificationRecord) -> [Webhook] {
        if let source = record.agentReply?.source { return config.targets(for: source) }
        return config.targets(for: record.bundleID)
    }

    /// 本次运行里这条记录的发送结果。
    func deliveryState(for record: NotificationRecord) -> RecordDeliveryState {
        // 每个目标只看最近一次结果：手动重试成功，状态也能从「失败」改回来。
        var latest: [UUID: DeliveryLogEntry] = [:]
        for entry in log where entry.record.recID == record.recID && entry.trigger != .test {
            if latest[entry.result.webhookID] == nil { latest[entry.result.webhookID] = entry }
        }
        guard !latest.isEmpty else {
            return targets(for: record).isEmpty ? .notConfigured : .noRecord
        }
        let ok = latest.values.filter(\.result.ok).count
        if ok == latest.count { return .sent }
        if ok == 0 { return .failed(count: latest.count) }
        return .partial(ok: ok, total: latest.count)
    }

    /// 这条记录最近一次发往某个 WebHook 的结果。
    func lastResult(for record: NotificationRecord, webhook id: UUID) -> DeliveryResult? {
        log.first { $0.record.recID == record.recID && $0.result.webhookID == id }?.result
    }

    /// 这条回复（包括预览）最近一次手动发送的结果；自动转发的那条不算。
    func lastManualResult(for reply: AgentReply) -> DeliveryResult? {
        log.first {
            $0.record.notificationID == reply.messageID
                && $0.record.agentReply?.source == reply.source
                && $0.trigger != .rule
        }?.result
    }
}

extension NotificationRecord {
    /// 通知里有值的字段，详情页按固定顺序展示。
    var presentFields: [(String, String)] {
        NotificationField.allCases.compactMap { field in
            guard let value = value(for: field), !value.isEmpty else { return nil }
            return (field.label, value)
        }
    }
}

/// 总开关关闭时，在两个来源页顶部提示，并可以直接恢复。
struct ForwardingPausedBanner: View {
    @EnvironmentObject private var engine: RelayEngine

    var body: some View {
        if !engine.config.forwardingEnabled {
            Section {
                HStack {
                    Label("转发已暂停，系统通知和 Agent 回复都只在本机记录。", systemImage: "pause.circle.fill")
                        .foregroundStyle(.orange)
                    Spacer()
                    Button("恢复转发") { engine.config.forwardingEnabled = true }
                }
            }
        }
    }
}

/// 转发记录的来源标签：自动转发显示来源；手动发送和测试消息单独标出。
struct DeliverySourcePill: View {
    let entry: DeliveryLogEntry

    var body: some View {
        switch entry.trigger {
        case .test: TagPill(text: "测试", color: .blue)
        case .manual: TagPill(text: "手动", color: .blue)
        case .rule: RecordSourcePill(record: entry.record)
        }
    }
}

extension DeliveryResult {
    /// 结果标签上的短文字：成功 200 / 失败 404 / 失败。
    var shortLabel: String {
        let code = statusCode.map { " \($0)" } ?? ""
        return (ok ? "成功" : "失败") + code
    }
}
