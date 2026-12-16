import Foundation

public struct DeliveryResult: Sendable {
    public let webhookID: UUID
    public let webhookName: String
    public let statusCode: Int?
    public let error: String?
    /// 按发送顺序保存实际请求。某一段失败后，不再发送剩余部分。
    public let requests: [SentRequest]
    public let partCount: Int
    public var request: SentRequest? { requests.last }
    /// 最后一次请求的平台返回原文（过长时截断）。
    public var responseBody: String?
    /// 从发出请求到收到响应的耗时。
    public var duration: TimeInterval?

    public var ok: Bool { error == nil && (statusCode.map { (200..<300).contains($0) } ?? false) }

    public var summary: String {
        if partCount > 1 {
            if ok { return "成功（共 \(partCount) 段）" }
            let reason = error ?? statusCode.map { "HTTP \($0)" } ?? "未知原因"
            return "失败（第 \(requests.count)/\(partCount) 段）：\(reason)"
        }
        if let error { return "失败：\(error)" }
        if let statusCode { return ok ? "成功（HTTP \(statusCode)）" : "失败（HTTP \(statusCode)）" }
        return "未知结果"
    }
}

/// 发给 WebHook 的请求内容。
public struct SentRequest: Sendable {
    public let url: String
    public let method: String
    public let contentType: String
    public let body: String

    /// 等价的 curl 命令，复制到终端就能重发同样的请求，方便调试。
    public var curlCommand: String {
        """
        curl -X \(method) \(Self.shellQuote(url)) \\
          -H \(Self.shellQuote("Content-Type: \(contentType)")) \\
          --data-raw \(Self.shellQuote(body))
        """
    }

    /// 用单引号包起来；内容里的单引号写成 `'\''`。
    static func shellQuote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

/// 按 WebHook 的模板生成消息并 POST 出去。
public enum WebhookSender {
    public static func send(_ record: NotificationRecord, to webhook: Webhook, session: URLSession = .shared) async -> DeliveryResult {
        var sent: [SentRequest] = []
        var partCount = 0
        func result(_ status: Int?, _ error: String?, response: Data? = nil, duration: TimeInterval? = nil) -> DeliveryResult {
            DeliveryResult(
                webhookID: webhook.id, webhookName: webhook.name, statusCode: status, error: error,
                requests: sent, partCount: partCount, responseBody: response.map(responseText), duration: duration
            )
        }
        guard let url = webhook.destinationURL,
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https"
        else { return result(nil, "WebHook 地址无效") }

        let message: RenderedMessage
        let bodies: [Data]
        do {
            message = try TemplateRenderer.render(webhook.template, with: record, destination: url)
            if record.agentReply != nil, message.isJSON, url.isWeComRobot {
                bodies = try weComBodies(message.body)
            } else {
                bodies = [message.body]
            }
        } catch {
            return result(nil, "\(error)")
        }

        partCount = bodies.count
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.httpMethod = "POST"
        request.setValue(message.contentType, forHTTPHeaderField: "Content-Type")
        let start = Date()
        for body in bodies {
            if Task.isCancelled {
                return result(nil, "已取消发送", duration: Date().timeIntervalSince(start))
            }
            request.httpBody = body
            sent.append(SentRequest(
                url: url.absoluteString, method: "POST", contentType: message.contentType,
                body: String(decoding: body, as: UTF8.self)
            ))
            do {
                let (data, response) = try await session.data(for: request)
                let status = (response as? HTTPURLResponse)?.statusCode
                let error = platformError(in: data)
                if let status, (200..<300).contains(status), error == nil, sent.count < partCount { continue }
                return result(status, error, response: data, duration: Date().timeIntervalSince(start))
            } catch {
                return result(nil, error.localizedDescription, duration: Date().timeIntervalSince(start))
            }
        }
        return result(nil, "没有可发送的消息")
    }

    /// 按最终渲染出的内容计量，连同模板标题和分段编号一起控制字节数。
    private static func weComBodies(_ data: Data) throws -> [Data] {
        guard var json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = json["msgtype"] as? String, ["text", "markdown", "markdown_v2"].contains(type),
              var payload = json[type] as? [String: Any], let content = payload["content"] as? String
        else { return [data] }
        let limit = type == "text" ? 2_000 : 4_000
        let bytes = content.utf8.count
        guard bytes > limit else { return [data] }

        // 分段编号也计入字节预算。
        let budget = limit - "[\(bytes)/\(bytes)]\n".utf8.count
        let parts = try type == "markdown_v2"
            ? WeComMarkdownChunks.split(content, budget: budget)
            : WeComMarkdownChunks.plainSplit(content, budget: budget)
        return try parts.enumerated().map { index, part in
            payload["content"] = "[\(index + 1)/\(parts.count)]\n\(part)"
            json[type] = payload
            return try JSONSerialization.data(withJSONObject: json, options: [.withoutEscapingSlashes])
        }
    }

    /// 返回内容转成文字，最多保留 8 KB。
    static func responseText(_ data: Data) -> String {
        let limit = 8 * 1024
        let text = String(decoding: data.prefix(limit), as: UTF8.self)
        return data.count > limit ? text + "\n…（共 \(data.count) 字节，已截断）" : text
    }

    /// 企业微信、钉钉、飞书出错时 HTTP 状态仍是 200，错误放在返回的 JSON 里。
    /// 企业微信/钉钉：`{"errcode": 93000, "errmsg": "..."}`；飞书：`{"code": 19021, "msg": "..."}`。
    public static func platformError(in data: Data) -> String? {
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        for (codeKey, msgKey) in [("errcode", "errmsg"), ("code", "msg"), ("StatusCode", "StatusMessage")] {
            if let code = (obj[codeKey] as? NSNumber)?.intValue, code != 0 {
                let msg = obj[msgKey] as? String ?? ""
                return "平台返回错误 \(code)\(msg.isEmpty ? "" : "：\(msg)")"
            }
        }
        return nil
    }

    /// “测试”按钮和模板预览用的示例通知。
    public static func sampleRecord() -> NotificationRecord {
        NotificationRecord(
            recID: 0, bundleID: "com.oie0um.notify-relay", appName: "捎信",
            title: "测试通知", subtitle: "副标题示例", body: "这是一条来自捎信的测试消息", date: Date(),
            notificationID: UUID().uuidString, threadID: "thread-demo", category: "DEMO",
            interruptionLevel: .active, sound: "default", badge: 1, sender: "张三"
        )
    }
}
