import SwiftUI
import UniformTypeIdentifiers
import RelayCore

enum SettingsPage: String, CaseIterable, Identifiable {
    case webhooks, notifications, agents, recent, templates, general, updates, about

    var id: String { rawValue }

    var title: String {
        switch self {
        case .webhooks: return "WebHook"
        case .notifications: return "系统通知"
        case .agents: return "Agent 回复"
        case .recent: return "最近通知"
        case .templates: return "常用模板"
        case .general: return "通用"
        case .updates: return "软件更新"
        case .about: return "关于"
        }
    }

    var icon: String {
        switch self {
        case .webhooks: return "link"
        case .notifications: return "app.badge"
        case .agents: return "text.bubble"
        case .recent: return "clock"
        case .templates: return "doc.text"
        case .general: return "gearshape"
        case .updates: return "arrow.down.circle"
        case .about: return "info.circle"
        }
    }

    /// 侧边栏分组。转发部分按使用顺序排：先有发送目标，再选来源。
    enum Group: String, CaseIterable, Identifiable {
        case forwarding, records, other
        var id: String { rawValue }
        var title: String {
            switch self {
            case .forwarding: return "转发"
            case .records: return "记录"
            case .other: return "其他"
            }
        }
    }

    var group: Group {
        switch self {
        case .webhooks, .notifications, .agents: return .forwarding
        case .recent: return .records
        case .templates, .general, .updates, .about: return .other
        }
    }

    static func pages(in group: Group) -> [SettingsPage] {
        allCases.filter { $0.group == group }
    }

    /// 兼容旧的页面标识（截图脚本里还写着 rules、access）。
    static func from(identifier: String) -> SettingsPage? {
        if let page = SettingsPage(rawValue: identifier) { return page }
        switch identifier {
        case "rules", "access": return .notifications
        default: return nil
        }
    }
}

/// 设置窗口里的页面跳转：比如从「最近通知」跳到某个 App 的规则。
final class SettingsNavigation: ObservableObject {
    @Published var page: SettingsPage? = .notifications
    /// 需要定位并高亮的规则（小写 Bundle ID）。
    @Published var focusRule: String?

    func showRule(_ bundleID: String) {
        focusRule = bundleID.lowercased()
        page = .notifications
    }
}

struct SettingsView: View {
    @EnvironmentObject private var engine: RelayEngine
    @StateObject private var nav = SettingsNavigation()

    var body: some View {
        NavigationSplitView {
            List(selection: $nav.page) {
                ForEach(SettingsPage.Group.allCases) { group in
                    Section(group.title) {
                        ForEach(SettingsPage.pages(in: group)) { page in
                            Label(page.title, systemImage: page.icon).tag(page)
                        }
                    }
                }
            }
            .listStyle(.sidebar)
            .navigationSplitViewColumnWidth(min: 170, ideal: 190, max: 260)
        } detail: {
            Group {
                if ProcessInfo.processInfo.environment["SEND_WORD_PERF_BLANK"] == "1" {
                    // 测量用：右侧放空白，得到侧边栏切换本身的开销。
                    Color.clear
                } else {
                switch nav.page ?? .notifications {
                case .webhooks: WebhooksView()
                case .notifications: NotificationsView()
                case .agents: AgentRepliesView()
                case .templates: TemplatesView()
                case .recent: RecentView()
                case .general: GeneralSettingsView()
                case .updates: UpdatesView()
                case .about: AboutView()
                }
                }
            }
            .environmentObject(nav)
        }
        .onAppear {
            // 还没有发送目标时先引导去建 WebHook；读不到通知时停在系统通知页。
            if engine.config.webhooks.isEmpty { nav.page = .webhooks }
            else if case .denied = engine.access, !engine.hasActiveAgent { nav.page = .notifications }
        }
        .background(TitlebarBlockerHider())
        .onReceive(NotificationCenter.default.publisher(for: .selectSettingsPage)) { n in
            if let raw = n.object as? String, let page = SettingsPage.from(identifier: raw) { nav.page = page }
        }
    }
}

/// 隐藏 AppKit 压在标题栏分栏线上的 5.5pt 点击阻挡视图：它在真实合成时会盖住侧边栏边缘，
/// 让详情标题栏的底色比下面的分栏线向左多出几像素。
private struct TitlebarBlockerHider: NSViewRepresentable {
    func makeNSView(context: Context) -> HiderView { HiderView() }
    func updateNSView(_ nsView: HiderView, context: Context) { nsView.hideBlockers() }

    final class HiderView: NSView {
        /// 只用来改标题栏容器里的视图，不参与点击命中。
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            // 标题栏容器和阻挡视图是窗口出齐后才建好的，多补几次。
            for delay in [0.0, 0.2, 0.6] {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in self?.hideBlockers() }
            }
        }

        func hideBlockers() {
            guard let frame = window?.contentView?.superview else { return }
            Self.walk(frame)
        }

        private static func walk(_ view: NSView) {
            if String(describing: type(of: view)).contains("TitlebarContainerBlockingView") {
                view.isHidden = true
            }
            for sub in view.subviews { walk(sub) }
        }
    }
}

// MARK: - 系统通知

/// 系统通知这一来源：授权、App 规则都在同一页，和「Agent 回复」页一一对应。
struct NotificationsView: View {
    @EnvironmentObject private var engine: RelayEngine
    @EnvironmentObject private var nav: SettingsNavigation
    @State private var showingPicker = false
    @State private var highlighted: String?

    var body: some View {
        ScrollViewReader { proxy in
        Form {
            AccessHeaderSections()

            ForwardingPausedBanner()

            Section {
                Toggle("转发未单独配置的 App", isOn: $engine.config.defaultRule.enabled)
                LabeledContent("转发到") {
                    WebhookPicker(selection: $engine.config.defaultRule.webhookIDs)
                }
                .disabled(!engine.config.defaultRule.enabled)
            } header: {
                Text("默认规则")
            } footer: {
                Text("没有添加规则的 App，按这里的设置处理。").foregroundStyle(.secondary)
            }

            Section {
                if engine.config.appRules.isEmpty {
                    Text("还没有 App 规则。点右上角「添加 App」挑选要转发的 App。")
                        .foregroundStyle(.secondary)
                }
                ForEach(engine.config.appRules) { rule in
                    RuleRow(rule: ruleBinding(rule.id), highlighted: highlighted == rule.bundleID.lowercased())
                        .id(rule.bundleID.lowercased())
                }
            } header: {
                HStack {
                    Text("App 规则")
                    Spacer()
                    Button("添加 App…", systemImage: "plus") { showingPicker = true }
                }
            } footer: {
                Text("已添加的 App 只按自己的规则转发；关闭开关即暂停这个 App 的转发。").foregroundStyle(.secondary)
            }

            AccessDetailsSection()
        }
        .formStyle(.grouped)
        .onAppear { focus(proxy) }
        .onChange(of: nav.focusRule) { _, _ in focus(proxy) }
        }
        .navigationTitle("系统通知")
        .sheet(isPresented: $showingPicker) {
            AppPickerSheet().environmentObject(engine)
        }
    }

    /// 滚动到要定位的规则并闪一下。
    private func focus(_ proxy: ScrollViewProxy) {
        guard let id = nav.focusRule else { return }
        nav.focusRule = nil
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            withAnimation(.snappy) { proxy.scrollTo(id, anchor: .center) }
            withAnimation(.easeOut(duration: 0.25)) { highlighted = id }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) {
                withAnimation(.easeOut(duration: 0.6)) { if highlighted == id { highlighted = nil } }
            }
        }
    }

    private func ruleBinding(_ id: UUID) -> Binding<AppRule> {
        Binding(
            get: { engine.config.appRules.first { $0.id == id } ?? AppRule(bundleID: "", appName: "") },
            set: { new in
                if let i = engine.config.appRules.firstIndex(where: { $0.id == id }) { engine.config.appRules[i] = new }
            }
        )
    }
}

struct RuleRow: View {
    @EnvironmentObject private var engine: RelayEngine
    @Binding var rule: AppRule
    var highlighted = false

    var body: some View {
        HStack(spacing: 10) {
            Toggle("", isOn: $rule.enabled)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
            AppIcon(bundleID: rule.bundleID)
            VStack(alignment: .leading, spacing: 2) {
                Text(rule.appName)
                Text(rule.bundleID).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            WebhookPicker(selection: $rule.webhookIDs)
                .frame(maxWidth: 220)
            Button {
                let id = rule.id
                engine.config.appRules.removeAll { $0.id == id }
            } label: {
                Image(systemName: "trash")
            }
            .buttonStyle(.borderless)
            .help("删除这条规则")
        }
        .opacity(rule.enabled ? 1 : 0.55)
        .listRowBackground(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.accentColor.opacity(highlighted ? 0.22 : 0))
        )
    }
}

/// 多选 WebHook。
struct WebhookPicker: View {
    @EnvironmentObject private var engine: RelayEngine
    @Binding var selection: [UUID]
    @State private var creating = false

    var body: some View {
        Menu(summary) {
            if engine.config.webhooks.isEmpty {
                Text("还没有 WebHook")
            }
            ForEach(engine.config.webhooks) { w in
                Toggle(w.enabled ? w.name : "\(w.name)（已停用）", isOn: Binding(
                    get: { selection.contains(w.id) },
                    set: { on in
                        if on { if !selection.contains(w.id) { selection.append(w.id) } }
                        else { selection.removeAll { $0 == w.id } }
                    }
                ))
            }
            Divider()
            Button("新建 WebHook…") { creating = true }
        }
        .fixedSize(horizontal: false, vertical: true)
        .sheet(isPresented: $creating) {
            NewWebhookSheet { hook in
                engine.config.webhooks.append(hook)
                if !selection.contains(hook.id) { selection.append(hook.id) }
            }
        }
    }

    private var summary: String {
        let names = selection.compactMap { id in engine.config.webhooks.first { $0.id == id }?.name }
        return names.isEmpty ? "未选择 WebHook" : names.joined(separator: "、")
    }
}

/// 在选目标的地方直接新建 WebHook，不用先跳到「WebHook」页。
private struct NewWebhookSheet: View {
    var onCreate: (Webhook) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var url = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Form {
                TextField("名称", text: $name, prompt: Text("比如：企业微信"))
                TextField("地址", text: $url, prompt: Text("https://…"))
                if !url.isEmpty, !urlIsValid {
                    Label("地址需要以 http:// 或 https:// 开头", systemImage: "exclamationmark.circle")
                        .font(.callout)
                        .foregroundStyle(.orange)
                }
                Text("添加后会自动选中，消息模板可以稍后在「WebHook」页调整。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .formStyle(.grouped)

            HStack {
                Spacer()
                Button("取消", role: .cancel) { dismiss() }
                Button("添加") {
                    let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
                    var hook = Webhook(name: trimmedName.isEmpty ? "WebHook" : trimmedName, url: trimmedURL)
                    if let suggested = BuiltinTemplates.suggested(forURL: hook.url) { hook.template = suggested.body }
                    onCreate(hook)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!urlIsValid)
            }
            .padding()
        }
        .frame(width: 440)
    }

    private var trimmedURL: String {
        url.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var urlIsValid: Bool {
        guard let url = URL(string: trimmedURL), let scheme = url.scheme?.lowercased(), url.host != nil else { return false }
        return scheme == "http" || scheme == "https"
    }
}

struct AppIcon: View {
    let bundleID: String

    var body: some View {
        if let icon = AppNameResolver.shared.icon(for: bundleID) {
            Image(nsImage: icon).resizable().frame(width: 24, height: 24)
        } else {
            Image(systemName: "app.dashed").frame(width: 24, height: 24).foregroundStyle(.secondary)
        }
    }
}

// MARK: - 最近通知

struct RecentView: View {
    @EnvironmentObject private var engine: RelayEngine
    @EnvironmentObject private var nav: SettingsNavigation
    @State private var selectedLog: DeliveryLogEntry.ID?
    @State private var selectedRecord: NotificationRecord.ID?
    /// 两个表格共用一个 sheet；同一层叠两个 .sheet 会互相抢占。
    @State private var sheet: ActiveSheet?

    private enum ActiveSheet: Identifiable {
        case log(DeliveryLogEntry)
        case record(NotificationRecord)

        var id: String {
            switch self {
            case .log(let entry): return "log-\(entry.id)"
            case .record(let record): return "record-\(record.recID)"
            }
        }
    }

    var body: some View {
        VSplitView {
            Table(engine.recent, selection: $selectedRecord) {
                TableColumn("时间") { r in TimeCell(date: r.date) }
                    .width(66)
                TableColumn("来源") { r in RecordSourcePill(record: r) }
                    .width(min: 52, ideal: 68)
                TableColumn("App") { r in Text(r.appName).lineLimit(1) }
                    .width(min: 56, ideal: 84)
                TableColumn("内容") { r in
                    VStack(alignment: .leading, spacing: 1) {
                        if let title = r.title { Text(title).lineLimit(1) }
                        if let body = r.body {
                            Text(body).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                }
                TableColumn("状态") { r in RecordStatusPill(state: engine.deliveryState(for: r)) }
                    .width(min: 56, ideal: 64)
                TableColumn("") { r in
                    if r.agentReply != nil {
                        Button("查看回复") { sheet = .record(r) }
                            .buttonStyle(.link)
                    } else if engine.config.rule(for: r.bundleID) == nil {
                        Button("添加规则") {
                            engine.addRule(bundleID: r.bundleID, appName: r.appName)
                            nav.showRule(r.bundleID)
                        }
                        .buttonStyle(.link)
                        .help("为 \(r.appName) 添加转发规则")
                    } else {
                        Button {
                            nav.showRule(r.bundleID)
                        } label: {
                            Label("已配置", systemImage: "chevron.right")
                                .labelStyle(TrailingIconLabelStyle())
                        }
                        .buttonStyle(.link)
                        .help("查看或修改 \(r.appName) 的转发规则")
                    }
                }
                .width(80)
                TableColumn("") { r in
                    Button { sheet = .record(r) } label: { Image(systemName: "info.circle") }
                        .buttonStyle(.borderless)
                        .help("查看详情并测试发送")
                }
                .width(24)
            }
            .contextMenu(forSelectionType: NotificationRecord.ID.self) { ids in
                if let record = record(ids) {
                    Button("查看详情") { sheet = .record(record) }
                    if record.agentReply != nil {
                        Button("设置 Agent 回复") { nav.page = .agents }
                    } else if engine.config.rule(for: record.bundleID) == nil {
                        Button("添加系统通知规则") {
                            engine.addRule(bundleID: record.bundleID, appName: record.appName)
                            nav.showRule(record.bundleID)
                        }
                    } else {
                        Button("设置系统通知规则") { nav.showRule(record.bundleID) }
                    }
                }
            } primaryAction: { ids in
                if let record = record(ids) { sheet = .record(record) }
            }
            .overlay {
                if engine.recent.isEmpty {
                    Text(engine.access == .ok || engine.hasActiveAgent ? "还没有通知" : "授权读取通知或开启 Agent 回复后，这里会显示新消息").foregroundStyle(.secondary)
                }
            }
            .frame(minHeight: 200)

            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Text("转发记录").font(.headline)
                    Spacer()
                    Text("双击一条记录查看发送内容").font(.caption).foregroundStyle(.secondary)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                Table(engine.log, selection: $selectedLog) {
                    TableColumn("时间") { e in TimeCell(date: e.time) }
                        .width(66)
                    TableColumn("来源") { e in DeliverySourcePill(entry: e) }
                        .width(min: 52, ideal: 68)
                    TableColumn("App") { e in Text(e.appName).lineLimit(1) }
                        .width(min: 56, ideal: 84)
                    TableColumn("内容") { e in Text(e.title).lineLimit(1).foregroundStyle(.secondary) }
                    TableColumn("转发到") { e in Text(e.result.webhookName).lineLimit(1) }
                        .width(min: 56, ideal: 90)
                    TableColumn("结果") { e in
                        TagPill(text: e.result.shortLabel, color: e.result.ok ? .green : .red)
                            .help(e.result.summary)
                    }
                    .width(min: 60, ideal: 72)
                    TableColumn("") { e in
                        Button { sheet = .log(e) } label: { Image(systemName: "info.circle") }
                            .buttonStyle(.borderless)
                            .help("查看发送内容")
                    }
                    .width(24)
                }
                .contextMenu(forSelectionType: DeliveryLogEntry.ID.self) { ids in
                    if let e = entry(ids) { Button("查看发送内容") { sheet = .log(e) } }
                } primaryAction: { ids in
                    if let e = entry(ids) { sheet = .log(e) }
                }
                .overlay {
                    if engine.log.isEmpty { Text("还没有转发记录").foregroundStyle(.secondary) }
                }
            }
            .frame(minHeight: 160)
        }
        .sheet(item: $sheet) { active in
            switch active {
            case .log(let entry): DeliveryDetailView(entry: entry).environmentObject(engine)
            case .record(let record): RecordDetailView(record: record).environmentObject(engine)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .showFirstDeliveryDetail)) { _ in
            if let entry = engine.log.first { sheet = .log(entry) }
        }
        .onReceive(NotificationCenter.default.publisher(for: .showFirstRecordDetail)) { _ in
            if let record = engine.recent.first { sheet = .record(record) }
        }
        .navigationTitle("最近通知")
    }

    private func entry(_ ids: Set<DeliveryLogEntry.ID>) -> DeliveryLogEntry? {
        guard let id = ids.first else { return nil }
        return engine.log.first { $0.id == id }
    }

    private func record(_ ids: Set<NotificationRecord.ID>) -> NotificationRecord? {
        guard let id = ids.first else { return nil }
        return engine.recent.first { $0.id == id }
    }
}

/// 时间列：数字等宽并靠右，“9:55:04”和“10:17:39”的冒号能对齐。
struct TimeCell: View {
    let date: Date?

    var body: some View {
        Text(date.map { $0.formatted(date: .omitted, time: .standard) } ?? "")
            .monospacedDigit()
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .trailing)
    }
}

/// 文字在前、图标在后的标签，用于“已配置 ›”这类链接。
struct TrailingIconLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 2) {
            configuration.title
            configuration.icon.font(.caption2.weight(.semibold))
        }
    }
}
