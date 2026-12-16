import SwiftUI

/// 关于：版本、仓库地址和反馈入口。
struct AboutView: View {
    static let repository = URL(string: "https://github.com/erjin-zhi/send-word")!

    var body: some View {
        Form {
            Section {
                HStack(spacing: 14) {
                    Image(nsImage: NSApp.applicationIconImage)
                        .resizable()
                        .frame(width: 64, height: 64)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("捎信 SendWord").font(.title2.weight(.semibold))
                        Text("把 Mac 系统通知和 AI 工具的回复转发到 WebHook。")
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 6)
                LabeledContent("版本", value: AppUpdater.shared.currentVersion)
            }

            Section {
                LinkRow(title: "源代码", url: Self.repository)
                LinkRow(title: "版本说明", url: Self.repository.appending(path: "releases"))
                LinkRow(title: "反馈问题", url: Self.repository.appending(path: "issues"))
            } header: {
                Text("GitHub")
            } footer: {
                Text("遇到问题时，请附上 macOS 版本、应用版本和页面上的提示。")
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .navigationTitle("关于")
    }
}

/// 一行链接：左边说明，右边是可点的地址，也可以右键复制。
private struct LinkRow: View {
    let title: String
    let url: URL

    var body: some View {
        LabeledContent(title) {
            Link(destination: url) {
                Text(url.absoluteString.replacingOccurrences(of: "https://", with: ""))
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .help(url.absoluteString)
            .contextMenu {
                Button("复制链接") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(url.absoluteString, forType: .string)
                }
            }
        }
    }
}
