import AppKit
import SwiftUI
import RelayCore

struct AgentRepliesView: View {
    @EnvironmentObject private var engine: RelayEngine

    var body: some View {
        Form {
            Section {
                Text("选择要读取的工具。在「最近通知」查看该工具所有项目的新回复，点开一条可以测试发送。")
                    .fixedSize(horizontal: false, vertical: true)
            } footer: {
                Text("未选 WebHook 时仅在本机显示。选好目标后，{{body}} 会发送完整回复，{{title}} 可包含项目、模型和耗时。请只选择可信的目标。")
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
            }

            ForwardingPausedBanner()

            ForEach(AgentSource.allCases) { source in
                AgentSourceSection(source: source)
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Agent 回复")
    }
}

private struct AgentSourceSection: View {
    @EnvironmentObject private var engine: RelayEngine
    let source: AgentSource
    @State private var confirmRevoke = false
    @State private var errorMessage: String?
    @State private var preview: AgentReply?
    @State private var loadingPreview = false

    private var rule: Binding<AgentRule> {
        Binding(
            get: { engine.config[agent: source] },
            set: { engine.config[agent: source] = $0 }
        )
    }

    private var status: AgentStatus { engine.agentStatus[source] ?? .unauthorized }

    var body: some View {
        Section {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text(source == .dsh ? "DSH · DeepSeek Harness" : source.name).font(.headline)
                    if status == .unauthorized {
                        Text(source.directoryHint).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
                    } else {
                        statusLabel.font(.callout)
                    }
                }
                Spacer()
                if status == .watching {
                    Button("预览最近回复") { loadingPreview = true }
                        .help("从近期会话中读取一条完整回复，仅在本机预览，不会转发")
                        .disabled(loadingPreview)
                }
                if status == .unauthorized {
                    Button("授权并开启…") { pickFolder() }
                } else {
                    Toggle("读取 \(source.name) 新回复", isOn: rule.enabled)
                        .labelsHidden()
                        .toggleStyle(.switch)
                }
            }

            if status != .unauthorized {
                HStack {
                    Label(source.directoryHint, systemImage: "folder")
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                    Spacer()
                    Button("撤销授权…", role: .destructive) { confirmRevoke = true }
                        .buttonStyle(.link)
                }
                LabeledContent("转发到") {
                    WebhookPicker(selection: rule.webhookIDs)
                        .frame(maxWidth: 260)
                }
                if let app = engine.duplicateSystemApp(for: source) {
                    Label("「系统通知」也在转发 \(app) 的通知，同一轮回复可能会收到两条提醒。", systemImage: "exclamationmark.bubble")
                        .font(.callout)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if case .failed(let message) = status {
                HStack {
                    Text(message).foregroundStyle(.red).textSelection(.enabled)
                    Spacer()
                    Button("重新授权…") { pickFolder() }
                }
            }
        }
        .confirmationDialog("撤销 \(source.name) 的文件夹授权？", isPresented: $confirmRevoke) {
            Button("撤销授权", role: .destructive) { engine.revokeAgent(source) }
        } message: {
            Text("捎信将停止读取和转发 \(source.name) 的新回复。")
        }
        .sheet(item: $preview) { AgentReplyDetailView(reply: $0).environmentObject(engine) }
        .onChange(of: status) { _, new in
            if new != .watching { loadingPreview = false; preview = nil }
        }
        .task(id: loadingPreview) {
            guard loadingPreview else { return }
            defer { loadingPreview = false }
            do {
                let reply = try await engine.previewAgent(source)
                guard !Task.isCancelled else { return }
                if let reply { preview = reply }
                else { errorMessage = "近期会话中没有找到成功结束的主会话回复。请确认工具在本机保存了会话记录。" }
            } catch {
                if !Task.isCancelled { errorMessage = error.localizedDescription }
            }
        }
        .alert("\(source.name) 会话", isPresented: Binding(
            get: { errorMessage != nil },
            set: { if !$0 { errorMessage = nil } }
        )) {
            Button("好", role: .cancel) {}
        } message: {
            Text(errorMessage ?? "")
        }
    }

    @ViewBuilder private var statusLabel: some View {
        switch status {
        case .unauthorized:
            Label("未授权", systemImage: "lock").foregroundStyle(.secondary)
        case .paused:
            Label("已暂停读取", systemImage: "pause.circle").foregroundStyle(.secondary)
        case .connecting:
            Label("正在连接会话文件夹", systemImage: "clock").foregroundStyle(.secondary)
        case .watching:
            Label("正在接收新回复", systemImage: "checkmark.circle").foregroundStyle(.green)
        case .failed:
            Label("读取失败", systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
        }
    }

    private func pickFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = false
        panel.showsHiddenFiles = true
        panel.directoryURL = source.defaultDirectory
        panel.message = source == .openCode
            ? "请选择 \(source.directoryHint)。捎信会读取 opencode.db 及其 SQLite 辅助文件。"
            : "请选择 \(source.name) 的会话文件夹 \(source.directoryHint)。授权后将开始读取新回复。"
        panel.prompt = "授权并开启"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try engine.authorizeAgent(source, folder: url)
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

extension RelayEngine {
    /// 同一工具的桌面 App 也会发系统通知；两边都在转发时，同一轮回复会到两次。
    /// 返回正在被系统通知规则转发的同名 App，没有时返回 nil。
    func duplicateSystemApp(for source: AgentSource) -> String? {
        guard !config.targets(for: source).isEmpty, let keyword = source.appKeyword else { return nil }
        var apps = knownApps
        for rule in config.appRules { apps[rule.bundleID] = rule.appName }
        for (bundleID, name) in apps where name.lowercased().contains(keyword) || bundleID.lowercased().contains(keyword) {
            if !config.targets(for: bundleID).isEmpty { return name }
        }
        return nil
    }
}

private extension AgentSource {
    /// 用来认出同一工具桌面 App 的名称片段。Pi、DSH 没有桌面 App，名字太短也容易误判。
    var appKeyword: String? {
        switch self {
        case .codex: return "codex"
        case .claudeCode: return "claude"
        case .openCode: return "opencode"
        case .cursor: return "cursor"
        case .dsh, .pi: return nil
        }
    }
}
