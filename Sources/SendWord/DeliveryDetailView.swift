import SwiftUI
import AppKit
import RelayCore

/// 一条转发记录的详情：原始通知、发给 WebHook 的请求原文、平台返回的内容。
struct DeliveryDetailView: View {
    let entry: DeliveryLogEntry
    @EnvironmentObject private var engine: RelayEngine
    @Environment(\.dismiss) private var dismiss
    @State private var selectedPart = 0

    private var request: SentRequest? {
        let requests = entry.result.requests
        return requests.indices.contains(selectedPart) ? requests[selectedPart] : nil
    }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section("概要") {
                    LabeledContent("时间", value: entry.time.formatted(date: .abbreviated, time: .standard))
                    LabeledContent("转发到", value: entry.result.webhookName)
                    LabeledContent("结果") {
                        Text(entry.result.summary).foregroundStyle(entry.result.ok ? .green : .red)
                    }
                    if let d = entry.result.duration {
                        LabeledContent("耗时", value: "\(Int((d * 1000).rounded())) ms")
                    }
                    if let req = request {
                        LabeledContent("调试") {
                            CopyButton(title: entry.result.partCount > 1 ? "复制所选段 cURL" : "复制 cURL", text: req.curlCommand)
                                .help("复制成 curl 命令，在终端里重发同样的请求")
                        }
                    }
                    if let hook = engine.config.webhooks.first(where: { $0.id == entry.result.webhookID }) {
                        LabeledContent("重试") {
                            Button("重新发送") { engine.deliver(entry.record, to: hook, manual: true) }
                                .help("用同样的通知内容和「\(hook.name)」当前的模板再发一次")
                                .disabled(!hook.enabled)
                        }
                    }
                }

                Section {
                    if let req = request {
                        if entry.result.partCount > 1 {
                            Picker("分段请求", selection: $selectedPart) {
                                ForEach(entry.result.requests.indices, id: \.self) { index in
                                    Text("第 \(index + 1) / \(entry.result.partCount) 段").tag(index)
                                }
                            }
                        }
                        LabeledContent("地址") {
                            Text("\(req.method) \(req.url)")
                                .font(.callout.monospaced())
                                .textSelection(.enabled)
                                .lineLimit(2)
                                .truncationMode(.middle)
                        }
                        LabeledContent("Content-Type", value: req.contentType)
                        CodeBlock(text: req.body)
                    } else {
                        Text("请求没有发出：\(entry.result.error ?? "未知原因")").foregroundStyle(.secondary)
                    }
                } header: {
                    HStack {
                        Text("发送内容")
                        Spacer()
                        if let body = request?.body {
                            CopyButton(text: body).id(selectedPart)
                        }
                    }
                }

                if entry.result.request != nil {
                    Section {
                        LabeledContent("HTTP 状态", value: entry.result.statusCode.map(String.init) ?? "无")
                        if let text = entry.result.responseBody, !text.isEmpty {
                            CodeBlock(text: text)
                        } else {
                            Text("没有返回内容").foregroundStyle(.secondary)
                        }
                    } header: {
                        HStack {
                            Text(entry.result.partCount > 1 ? "平台返回（第 \(entry.result.requests.count) 段）" : "平台返回")
                            Spacer()
                            if let text = entry.result.responseBody, !text.isEmpty {
                                CopyButton(text: text)
                            }
                        }
                    }
                }

                if let reply = entry.record.agentReply {
                    AgentReplySections(reply: reply)
                } else {
                    Section("原始通知") {
                        ForEach(entry.record.presentFields, id: \.0) { label, value in
                            LabeledContent(label) {
                                Text(value).textSelection(.enabled).multilineTextAlignment(.trailing)
                            }
                        }
                    }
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
        .frame(minWidth: 560, idealWidth: 600, minHeight: 640, idealHeight: 720)
        .onAppear {
            // 分段发送时默认看最后一段：它的返回决定了整次发送的结果。
            if entry.result.partCount > 1 { selectedPart = entry.result.requests.count - 1 }
        }
    }

}

struct AgentReplyDetailView: View {
    let reply: AgentReply
    @EnvironmentObject private var engine: RelayEngine
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            Form {
                AgentReplySections(reply: reply)
                Section {
                    Menu("发送到…") {
                        if engine.config.webhooks.filter(\.enabled).isEmpty {
                            Text("还没有可用的 WebHook")
                        }
                        ForEach(engine.config.webhooks.filter(\.enabled)) { hook in
                            Button(hook.name) { engine.send(reply, to: hook) }
                        }
                    }
                    .disabled(engine.config.webhooks.filter(\.enabled).isEmpty)
                    if let result = engine.lastManualResult(for: reply) {
                        LabeledContent("最近一次测试", value: "\(result.webhookName)：\(result.summary)")
                            .foregroundStyle(result.ok ? .green : .red)
                    }
                } header: {
                    Text("测试发送")
                } footer: {
                    Text("用这条回复的完整内容和该 WebHook 的模板实际发送一次，用来确认通道是否通畅。")
                        .foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)
            HStack {
                Spacer()
                Button("完成") { dismiss() }.keyboardShortcut(.defaultAction)
            }
            .padding()
        }
        .frame(minWidth: 540, idealWidth: 620, minHeight: 460, idealHeight: 600)
    }
}

struct AgentReplySections: View {
    let reply: AgentReply
    @State private var showPrompt = false
    @State private var showJSONL = false

    var body: some View {
        Section(reply.source.name) {
            LabeledContent(reply.source == .cursor ? "文件修改时间" : "完成时间", value: reply.date.formatted(date: .abbreviated, time: .standard))
            if let title = reply.sessionTitle { LabeledContent("会话标题", value: title).textSelection(.enabled) }
            if let project = reply.project { LabeledContent("项目", value: project) }
            if let model = reply.model { LabeledContent("模型", value: model) }
            if let duration = reply.duration { LabeledContent("本轮耗时", value: duration) }
            if let tokens = reply.turnTokens { LabeledContent("本轮 Token 数", value: tokens.formatted()) }
            if let count = reply.toolCount { LabeledContent("工具调用次数", value: count.formatted()) }
            LabeledContent("会话 ID", value: reply.sessionID).textSelection(.enabled)
        }
        if let prompt = reply.prompt {
            Section {
                DisclosureGroup(isExpanded: $showPrompt) {
                    Text(verbatim: prompt).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                } label: {
                    HStack {
                        Text("本轮提问")
                        Spacer()
                    }
                    .clickToToggle($showPrompt)
                }
            }
        }
        Section {
            Text(verbatim: reply.text).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        } header: {
            HStack {
                Text("完整回复")
                Spacer()
                CopyButton(text: reply.text)
            }
        }
        Section {
            DisclosureGroup(isExpanded: $showJSONL) {
                CodeBlock(text: reply.rawJSONL)
                CopyButton(title: "复制 JSONL", text: reply.rawJSONL)
            } label: {
                HStack {
                    Text("回复 JSONL")
                    Spacer()
                }
                .clickToToggle($showJSONL)
            }
        }
    }
}

/// 等宽显示的原文，和实际发送/收到的内容一字不差，长行自动换行。
private struct CodeBlock: View {
    let text: String

    var body: some View {
        ScrollView(.vertical) {
            Text(text)
                .font(.callout.monospaced())
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8)
        }
        .frame(minHeight: 44, maxHeight: 240)
        .fixedSize(horizontal: false, vertical: true)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
    }
}

/// 把原文复制到剪贴板。
private struct CopyButton: View {
    var title = "复制"
    let text: String
    @State private var copied = false

    var body: some View {
        Button(copied ? "已复制" : title, systemImage: copied ? "checkmark" : "doc.on.doc") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
            copied = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copied = false }
        }
        .buttonStyle(.borderless)
        .controlSize(.small)
        .help("复制原文")
    }
}
