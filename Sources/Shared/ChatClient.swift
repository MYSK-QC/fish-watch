import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

struct ChatError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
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
