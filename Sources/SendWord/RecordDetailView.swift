import SwiftUI
import RelayCore

/// 点开「最近通知」里的一条记录：完整内容，并可以直接往任意 WebHook 发一次，用来测试通道。
struct RecordDetailView: View {
    let record: NotificationRecord
    @EnvironmentObject private var engine: RelayEngine
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section("概要") {
                    LabeledContent("时间", value: record.date?.formatted(date: .abbreviated, time: .standard) ?? "未知")
                    LabeledContent("来源") { RecordSourcePill(record: record) }
                    if record.agentReply == nil {
                        LabeledContent("App", value: record.appName)
                        LabeledContent("Bundle ID", value: record.bundleID)
                    }
                    LabeledContent("状态") { RecordStatusPill(state: engine.deliveryState(for: record)) }
                }

                if let reply = record.agentReply {
                    AgentReplySections(reply: reply)
                } else {
                    Section("原始通知") {
                        ForEach(record.presentFields, id: \.0) { label, value in
                            LabeledContent(label) {
                                Text(value).textSelection(.enabled).multilineTextAlignment(.trailing)
                            }
                        }
                    }
                }

                Section {
                    let hooks = engine.config.webhooks.filter(\.enabled)
                    if hooks.isEmpty {
                        Text("还没有可用的 WebHook。到「WebHook」页添加一个，再来这里测试。")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(hooks) { hook in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(hook.name)
                                Text(hook.url)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                            Spacer()
                            if let result = engine.lastResult(for: record, webhook: hook.id) {
                                Text(result.summary)
                                    .font(.callout)
                                    .foregroundStyle(result.ok ? .green : .red)
                                    .lineLimit(1)
                                    .help(result.summary)
                            }
                            Button(engine.lastResult(for: record, webhook: hook.id) == nil ? "发送" : "重发") {
                                engine.deliver(record, to: hook, manual: true)
                            }
                            .disabled(hook.url.isEmpty)
                        }
                    }
                } header: {
                    Text("发送测试")
                } footer: {
                    Text("会用这条记录的内容和该 WebHook 的模板实际发送一次，接收方会收到消息。")
                        .foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)

            HStack {
                Spacer()
                Button("完成") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
            .padding()
        }
        .frame(minWidth: 560, idealWidth: 620, minHeight: 520, idealHeight: 680)
    }
}
