import Foundation

struct ChatError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

struct ChatClient {
    var settings: EndpointSettings

    func send(_ messages: [ChatMessage]) async throws -> String {
        guard settings.isReady, let base = URL(string: settings.baseURL) else {
            throw ChatError(message: "还没填接口地址")
        }
        var url = base
        if !url.path.hasSuffix("/v1") { url.append(path: "v1") }
        url.append(path: "chat/completions")

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if !settings.token.isEmpty {
            request.setValue("Bearer \(settings.token)", forHTTPHeaderField: "Authorization")
        }
        request.timeoutInterval = 90

        let payload: [String: Any] = [
            "model": settings.model,
            "client_msg_id": UUID().uuidString,
            "messages": messages.map { ["role": $0.role.rawValue, "content": $0.text] },
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)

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
