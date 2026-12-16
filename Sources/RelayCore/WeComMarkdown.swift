import Foundation

extension URL {
    var isWeComRobot: Bool {
        host?.lowercased() == "qyapi.weixin.qq.com" && path == "/cgi-bin/webhook/send"
    }
}

enum WeComMarkdown {
    static let sample = """
    已修复登录页的布局问题。

    | 设备 | 测试结果 |
    | --- | --- |
    | 手机 | 2 项通过 |
    | 平板 | 1 项通过 |

    - 登录按钮不再被键盘遮挡
    - 横屏时表单保持居中

    ```
    LoginTests
      3 passed, 0 failed
    ```
    """

    /// WebHook 保存的是模板副本。只适配未改过的旧内置格式，保留自定义 V1 的颜色和 @ 语法。
    static func agentTemplate(_ template: String, destination: URL?) -> String? {
        guard destination?.isWeComRobot == true,
              let json = try? JSONSerialization.jsonObject(with: Data(template.utf8)) as? [String: Any],
              let type = json["msgtype"] as? String,
              let payload = json[type] as? [String: Any], let content = payload["content"] as? String
        else { return nil }
        if type == "markdown_v2" { return template }
        guard type == "markdown", json.count == 2, payload.count == 1 else { return nil }
        switch content {
        case "**【{{appName}}】{{title|oneline}}**\n{{body}}":
            return BuiltinTemplates.wecomMarkdown.body
        case "### {{title}}\n{{body|quote}}\n<font color=\"comment\">{{appName}} · {{date|datetime}}</font>":
            // 0.1 系列的落款在部分企微卡片底部会被裁切。来源和时间移至标题下，正文独立成段。
            return #"""
            {
              "msgtype": "markdown_v2",
              "markdown_v2": {
                "content": "### {{title|oneline}}\n{{appName}} · {{date|datetime}}\n\n{{body}}"
              }
            }
            """#
        default:
            return nil
        }
    }

    /// 企微客户端无法读取 Mac 上的图片。只转发说明，不读取文件，也不改代码示例。
    static func formatImages(in text: String) -> String {
        guard text.contains("![") else { return text }
        var fence: WeComMarkdownChunks.Fence?
        var output = ""
        // 先跳过转义字符和行内代码。允许路径中有空格和一层括号，如 Screenshot (1).png。
        let tokens = #/\\.|(`++).*?\1|!\[(?<alt>[^\[\]]*)\]\((?<path>(?:[^()]++|\([^()]*\))*)\)/#
        for line in WeComMarkdownChunks.lines(in: text) {
            if let current = fence {
                if current.isEnd(line) { fence = nil }
            } else if let marker = WeComMarkdownChunks.Fence(line) {
                fence = marker
            } else if line.contains("![") {
                output += line.replacing(tokens) { match -> String in
                    guard let alt = match.alt, let path = match.path else { return String(match.0) }
                    let url = path.drop(while: { $0.isWhitespace || $0 == "<" }).prefix(8).lowercased()
                    if url.hasPrefix("https://") || url.hasPrefix("http://") { return String(match.0) }
                    let label = alt.trimmingCharacters(in: .whitespaces)
                    return "\(label)（未附图片）"
                }
                continue
            }
            output += line
        }
        return output
    }
}
