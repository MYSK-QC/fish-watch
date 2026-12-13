import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Optional self-use configuration. A standard build has neither address.
struct GatewayTransition: Equatable {
    let source: String?
    let destination: String

    static var configured: Self? {
        Self(source: Bundle.main.object(forInfoDictionaryKey: "FishWatchPreviousGatewayURL") as? String,
             destination: Bundle.main.object(forInfoDictionaryKey: "FishWatchPersonalGatewayURL") as? String)
    }

    init?(source: String?, destination: String?) {
        guard let destination, let target = Self.canonical(destination) else { return nil }
        self.destination = target
        self.source = source.flatMap { Self.canonical($0) }
    }

    static func canonical(_ value: String) -> String? {
        let value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var base = URLComponents(string: value), base.scheme?.lowercased() == "https",
              let host = base.host?.lowercased(), !host.isEmpty, base.user == nil, base.password == nil,
              base.query == nil, base.fragment == nil, !base.percentEncodedPath.contains("%"),
              !base.path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }) else { return nil }
        base.scheme = "https"
        base.host = host
        if base.port == 443 { base.port = nil }
        while base.path.hasSuffix("/") { base.path.removeLast() }
        if !base.path.hasSuffix("/v1") { base.path += "/v1" }
        return base.url?.absoluteString
    }

    /// Token reuse is only allowed for the explicitly configured pair of gateways.
    func candidate(for convo: Conversation) -> ConvoEndpoint? {
        guard let source, source != destination,
              Self.canonical(convo.endpoint.baseURL) == source,
              ["su", "ake", "lead"].contains(convo.endpoint.model), !convo.endpoint.token.isEmpty,
              convo.sharedThreadID != nil, convo.pendingMessage == nil, !convo.isAwaitingReply else { return nil }
        var endpoint = convo.endpoint
        endpoint.baseURL = destination
        return endpoint
    }

    func makeProbe(for convo: Conversation) -> URLRequest? {
        guard let endpoint = candidate(for: convo), let threadID = convo.sharedThreadID else { return nil }
        // Ask for a known local history anchor as well as the same thread identity.
        let cursor = convo.historyCursor ?? 0
        let requested = cursor > 0 ? cursor - 1 : 0
        return ChatClient(settings: endpoint.requestSettings).makeHistoryRequest(after: requested, threadID: threadID)
    }

    func verifiedEndpoint(for convo: Conversation, response: Data, status: Int) throws -> ConvoEndpoint {
        guard let endpoint = candidate(for: convo), status == 200,
              let page = try? JSONDecoder().decode(HistoryPage.self, from: response),
              page.threadID == convo.sharedThreadID else {
            throw ChatError(message: "新网关未确认是原会话，已保留旧地址和聊天记录。")
        }
        if let saved = convo.historyCursor, saved > 0 {
            guard page.messages.contains(where: { row in
                row.cursor == saved && convo.messages.contains { $0.id == row.id && $0.role == row.role }
            }) else {
                throw ChatError(message: "新网关的历史尚未对上，已保留旧地址和聊天记录。")
            }
        }
        return endpoint
    }

    func verify(_ convo: Conversation) async throws -> ConvoEndpoint {
        guard let request = makeProbe(for: convo) else {
            throw ChatError(message: "现在不能切换这个会话。请先等消息发送和回复结束。")
        }
        let (data, response) = try await GatewayNoRedirectTransport.session.data(for: request)
        let endpoint = try verifiedEndpoint(for: convo, response: data,
                                            status: (response as? HTTPURLResponse)?.statusCode ?? 0)
        guard !Task.isCancelled,
              await ChatClient(settings: endpoint.requestSettings).canSendOutgoingPhoto(),
              !Task.isCancelled else {
            throw ChatError(message: "新网关还没确认这个机器人能发图，旧地址未更改。")
        }
        return endpoint
    }
}
