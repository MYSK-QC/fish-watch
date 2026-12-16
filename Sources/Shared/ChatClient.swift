import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

struct ChatError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

struct ProactiveInboxMessage: Decodable {
    let id: UUID
    let cursor: Int
    let text: String
    let atMS: Double

    enum CodingKeys: String, CodingKey {
        case id = "msg_id", cursor, text, atMS = "at_ms"
    }
}

struct HistoryMessage: Decodable {
    let id: UUID
    let cursor: Int
    let role: ChatMessage.Role
    let text: String
    let atMS: Double
    let proactive: Bool
    var voice: VoiceAttachment? = nil
    var image: ImageAttachment? = nil
    var asyncSend: Bool? = nil
    var replyTo: UUID? = nil

    enum CodingKeys: String, CodingKey {
        case id, cursor, role, text, proactive, voice, image, atMS = "at_ms", asyncSend = "async_send", replyTo = "reply_to"
    }

    var local: ChatMessage {
        ChatMessage(role: role, text: text, at: Date(timeIntervalSince1970: atMS / 1000), id: id, voice: voice, image: role == .user || proactive ? image : nil)
    }
}

struct HistoryPage: Decodable {
    let threadID: UUID
    let messages: [HistoryMessage]
    let hasMore: Bool
    var replyStatuses: [ReplyStatus]? = nil
    enum CodingKeys: String, CodingKey {
        case threadID = "thread_id", messages, hasMore = "has_more", replyStatuses = "reply_statuses"
    }
}

struct ReplyStatus: Decodable {
    let id: UUID
    let state: String
}

struct MessageReceipt: Decodable {
    let threadID: UUID
    let messageID: UUID
    let atMS: Double
    enum CodingKeys: String, CodingKey { case threadID = "thread_id", messageID = "message_id", atMS = "at_ms" }
}

enum ChatSubmission {
    case accepted(MessageReceipt)
    case completed(ChatReply)
}

struct SharedReply: Decodable {
    let threadID: UUID
    let reply: HistoryMessage
    enum CodingKeys: String, CodingKey { case threadID = "thread_id", reply }
}

struct ChatReply {
    let text: String
    let shared: SharedReply?
}

struct ChatClient {
    var settings: EndpointSettings

    // Reserved, opt-in text route. Never silently fall back to OpenAI-style full-history
    // submission for an invalid or disabled lab. Physical devices have their own loopback.
    private var isLab: Bool { settings.model == "dsh-lab" }

    private var validLabEndpoint: Bool {
        #if FISHWATCH_DSH_LAB && (targetEnvironment(simulator) || os(macOS) || os(Linux))
        return isLab && settings.baseURL == "http://127.0.0.1:19100/v1"
            && (32...128).contains(settings.token.utf8.count)
            && settings.token.utf8.allSatisfy { byte in
                (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte)
                    || byte == 45 || byte == 95
            }
        #else
        return false
        #endif
    }

    // Run before staging as well as at the transport boundary: a configuration error
    // must not clear the draft or leave an unsent message locking endpoint settings.
    func labSendError(sync: Bool, text: String) -> String? {
        guard isLab else { return nil }
        guard validLabEndpoint else { return "独立测试仅限已启用的模拟器，请核对测试地址和令牌。" }
        guard sync else { return "请打开原来的独立测试会话，不能从重复会话发送。" }
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, text.utf16.count <= 16_000 else { return "请发送非空短文本（最多 16000 个 UTF-16 单元）。" }
        return nil
    }

    var supportsPush: Bool { !isLab && inboxRouteKey != nil }

    private var chatTransport: URLSession {
        isLab ? GatewayNoRedirectTransport.session : URLSession.shared
    }

    func makeRequest(history: [ChatMessage], pending: ChatMessage, sync: Bool = false, threadID: UUID? = nil,
                     preferAsync: Bool = false) throws -> URLRequest {
        guard pending.outgoingPhotoCaption == nil else { throw ChatError(message: "图片必须从发图入口发送。") }
        if let reason = labSendError(sync: sync, text: pending.text) {
            throw ChatError(message: reason)
        }
        if isLab {
            guard preferAsync, pending.role == .user, pending.voice == nil, pending.image == nil else {
                throw ChatError(message: "独立测试仅支持异步文字消息。")
            }
        }
        guard var base = URLComponents(string: settings.baseURL),
              let scheme = base.scheme?.lowercased(), ["https", "http"].contains(scheme),
              let host = base.host, !host.isEmpty, base.user == nil, base.password == nil else {
            throw ChatError(message: "请填写有效的 HTTP 或 HTTPS 接口地址")
        }
        while base.percentEncodedPath.hasSuffix("/") { base.percentEncodedPath.removeLast() }
        if !base.percentEncodedPath.hasSuffix("/v1") { base.percentEncodedPath += "/v1" }
        base.percentEncodedPath += "/chat/completions"
        base.fragment = nil
        guard let url = base.url else { throw ChatError(message: "接口地址无效") }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if !settings.token.isEmpty {
            request.setValue("Bearer \(settings.token)", forHTTPHeaderField: "Authorization")
        }
        request.timeoutInterval = 300

        let outgoing = isLab ? [pending] : history + [pending]
        var payload: [String: Any] = [
            "model": settings.model,
            "client_msg_id": pending.id.uuidString,
            "messages": outgoing.map { ["role": $0.role.rawValue, "content": $0.text] },
        ]
        if isLab { payload["stream"] = false }
        if sync && inboxRouteKey != nil {
            payload["fishwatch_sync"] = true
            if let threadID { payload["fishwatch_thread"] = threadID.uuidString }
            if preferAsync { request.setValue("respond-async", forHTTPHeaderField: "Prefer") }
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)
        return request
    }

    private var inboxBase: URLComponents? {
        guard ["su", "ake", "lead"].contains(settings.model) || validLabEndpoint,
              !settings.token.isEmpty,
              var base = URLComponents(string: settings.baseURL),
              let scheme = base.scheme?.lowercased(),
              let host = base.host?.lowercased(), !host.isEmpty,
              base.user == nil, base.password == nil,
              scheme == "https" || (scheme == "http" && ["localhost", "127.0.0.1", "::1"].contains(host))
        else { return nil }
        base.scheme = scheme
        base.host = host
        if base.port == (scheme == "https" ? 443 : 80) { base.port = nil }
        while base.percentEncodedPath.hasSuffix("/") { base.percentEncodedPath.removeLast() }
        if !base.percentEncodedPath.hasSuffix("/v1") { base.percentEncodedPath += "/v1" }
        base.percentEncodedPath += "/inbox"
        base.fragment = nil
        base.query = nil
        return base
    }

    var inboxRouteKey: String? {
        guard let base = inboxBase?.string else { return nil }
        return base + "#" + settings.model
    }

    func makeInboxRequest(after: Int) -> URLRequest? {
        guard !isLab, var url = inboxBase else { return nil }
        url.queryItems = [URLQueryItem(name: "model", value: settings.model),
                          URLQueryItem(name: "after", value: String(max(0, after)))]
        guard let resolved = url.url else { return nil }
        var request = URLRequest(url: resolved, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 12)
        request.setValue("Bearer \(settings.token)", forHTTPHeaderField: "Authorization")
        return request
    }

    func fetchInbox(after: Int) async throws -> [ProactiveInboxMessage] {
        guard let request = makeInboxRequest(after: after) else { return [] }
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { return [] }
        struct InboxPage: Decodable { let messages: [ProactiveInboxMessage] }
        return try JSONDecoder().decode(InboxPage.self, from: data).messages
    }

    func serviceRequest(_ endpoint: String, query: [URLQueryItem] = []) -> URLRequest? {
        guard !isLab || endpoint == "history", var base = inboxBase else { return nil }
        base.percentEncodedPath = String(base.percentEncodedPath.dropLast("inbox".count)) + endpoint
        base.queryItems = query.isEmpty ? nil : query
        guard let url = base.url else { return nil }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 12)
        request.setValue("Bearer \(settings.token)", forHTTPHeaderField: "Authorization")
        return request
    }

    func makeVoiceRequest(id: UUID) -> URLRequest? {
        serviceRequest("voice", query: [
            URLQueryItem(name: "model", value: settings.model),
            URLQueryItem(name: "id", value: id.uuidString.lowercased()),
        ])
    }

    func makeImageRequest(id: UUID, variant: ImageAttachment.Variant) -> URLRequest? {
        serviceRequest("image", query: [
            URLQueryItem(name: "model", value: settings.model),
            URLQueryItem(name: "id", value: id.uuidString.lowercased()),
            URLQueryItem(name: "variant", value: variant.rawValue),
        ])
    }

    func makeHistoryRequest(after: Int, threadID: UUID?, awaiting: [UUID] = []) -> URLRequest? {
        var query = [URLQueryItem(name: "model", value: settings.model),
                     URLQueryItem(name: "after", value: String(max(0, after)))]
        if let threadID { query.append(URLQueryItem(name: "thread", value: threadID.uuidString)) }
        query += awaiting.prefix(24).map { URLQueryItem(name: "awaiting", value: $0.uuidString.lowercased()) }
        return serviceRequest("history", query: query)
    }

    func fetchHistory(after: Int, threadID: UUID?, awaiting: [UUID] = []) async throws -> HistoryPage? {
        guard let request = makeHistoryRequest(after: after, threadID: threadID, awaiting: awaiting) else { return nil }
        let (data, response) = try await chatTransport.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode
        if !isLab && (status == 404 || status == 405) { return nil }
        if status == 409 { throw ChatError(message: "网关会话已更换，请在手机上新建会话。") }
        guard status == 200 else { throw ChatError(message: "历史同步失败（\(status ?? 0)）") }
        return try JSONDecoder().decode(HistoryPage.self, from: data)
    }

    func registerPush(_ token: String?, platform: String, installation: UUID) async throws {
        guard var request = serviceRequest("push-registration") else { return }
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let payload: [String: Any] = ["token": token as Any? ?? NSNull(), "platform": platform,
                                      "installation": installation.uuidString.lowercased()]
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)
        let (_, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw ChatError(message: "网关未接通此设备的推送")
        }
    }

    func submit(history: [ChatMessage], pending: ChatMessage, sync: Bool = false, threadID: UUID? = nil) async throws -> ChatSubmission {
        let request = try makeRequest(history: history, pending: pending, sync: sync, threadID: threadID, preferAsync: true)
        let (data, response) = try await chatTransport.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw ChatError(message: "没有响应") }
        if isLab && http.statusCode == 200 {
            throw ChatError(message: "测试网关未返回异步回执，请先核对会话记录。")
        }
        return try Self.decodeSubmission(data, status: http.statusCode, pending: pending.id, threadID: threadID,
                                         preferAsync: request.value(forHTTPHeaderField: "Prefer") != nil)
    }

    static func decodeSubmission(_ data: Data, status: Int, pending: UUID, threadID: UUID?,
                                 preferAsync: Bool) throws -> ChatSubmission {
        if status == 202 && preferAsync {
            let receipt = try JSONDecoder().decode(MessageReceipt.self, from: data)
            guard receipt.messageID == pending, receipt.atMS.isFinite,
                  threadID == nil || threadID == receipt.threadID else { throw ChatError(message: "网关回执不匹配") }
            return .accepted(receipt)
        }
        guard status == 200 else {
            throw ChatError(message: "网关返回 \(status)，请先查看聊天是否已同步")
        }

        struct Reply: Decodable {
            struct Choice: Decodable {
                struct Message: Decodable { let content: String }
                let message: Message
            }
            let choices: [Choice]
            let fishwatch_history: SharedReply?
        }
        let reply = try JSONDecoder().decode(Reply.self, from: data)
        guard let text = reply.choices.first?.message.content, !text.isEmpty else {
            throw ChatError(message: "她没说话")
        }
        return .completed(ChatReply(text: text, shared: reply.fishwatch_history))
    }
}
