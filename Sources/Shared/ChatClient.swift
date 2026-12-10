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

struct ChatClient {
    var settings: EndpointSettings

    func makeRequest(history: [ChatMessage], pending: ChatMessage) throws -> URLRequest {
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
        request.timeoutInterval = 90

        let payload: [String: Any] = [
            "model": settings.model,
            "client_msg_id": pending.id.uuidString,
            "messages": (history + [pending]).map { ["role": $0.role.rawValue, "content": $0.text] },
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)
        return request
    }

    private var inboxBase: URLComponents? {
        guard ["su", "ake"].contains(settings.model),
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
        guard var url = inboxBase else { return nil }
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

    func send(history: [ChatMessage], pending: ChatMessage) async throws -> String {
        let request = try makeRequest(history: history, pending: pending)
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw ChatError(message: "没有响应") }
        guard http.statusCode == 200 else {
            let text = String(data: data, encoding: .utf8) ?? ""
            throw ChatError(message: "接口返回 \(http.statusCode)：\(text.prefix(80))")
        }

        struct Reply: Decodable {
            struct Choice: Decodable {
                struct Message: Decodable { let content: String }
                let message: Message
            }
            let choices: [Choice]
        }
        let reply = try JSONDecoder().decode(Reply.self, from: data)
        guard let text = reply.choices.first?.message.content, !text.isEmpty else {
            throw ChatError(message: "她没说话")
        }
        return text
    }
}
