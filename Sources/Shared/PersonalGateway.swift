import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

struct PersonalBot: Decodable, Equatable {
    let id: String
    let label: String
    let sharedHistory: Bool?

    enum CodingKeys: String, CodingKey {
        case id, label
        case sharedHistory = "shared_history"
    }
}

struct PersonalGateway {
    static let bundleKey = "FishWatchPersonalGatewayURL"
    static let pairingBundleKey = "FishWatchPersonalPairingEnabled"
    let baseURL: URL
    let pairingEnabled: Bool

    init?(_ raw: String, pairingEnabled: Bool = false) {
        guard var parts = URLComponents(string: raw.trimmingCharacters(in: .whitespacesAndNewlines)),
              parts.scheme?.lowercased() == "https",
              let host = parts.host?.lowercased(), !host.isEmpty,
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil
        else { return nil }
        let segments = (parts.percentEncodedPath.removingPercentEncoding ?? parts.path).split(separator: "/")
        guard !segments.contains("."), !segments.contains("..") else { return nil }
        parts.scheme = "https"
        parts.host = host
        if parts.port == 443 { parts.port = nil }
        while parts.percentEncodedPath.hasSuffix("/") { parts.percentEncodedPath.removeLast() }
        if !parts.percentEncodedPath.hasSuffix("/v1") { parts.percentEncodedPath += "/v1" }
        guard let url = parts.url else { return nil }
        baseURL = url
        self.pairingEnabled = pairingEnabled
    }

    static var configured: PersonalGateway? {
        guard let value = Bundle.main.object(forInfoDictionaryKey: bundleKey) as? String else { return nil }
        let enabled = (Bundle.main.object(forInfoDictionaryKey: pairingBundleKey) as? String) == "YES"
        return PersonalGateway(value, pairingEnabled: enabled)
    }

    private static func input(_ raw: String, count: ClosedRange<Int>, extra: String) -> String? {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard count.contains(value.utf8.count), value.utf8.allSatisfy({
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
                || extra.utf8.contains($0)
        }) else { return nil }
        return value
    }

    static func botID(_ raw: String) -> String? { input(raw, count: 1...64, extra: "_-.:") }
    static func pairingCode(_ raw: String) -> String? { input(raw, count: 6...64, extra: "-") }
    static func bearer(_ raw: String) -> String? {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return (1...4096).contains(value.utf8.count) && value.utf8.allSatisfy { (33...126).contains($0) }
            ? value : nil
    }

    func previouslyUsedToken(in conversations: [Conversation], legacy: EndpointSettings) -> String? {
        var tokens = Set<String>()
        for settings in conversations.map({ $0.endpoint.requestSettings }) + [legacy] {
            guard PersonalGateway(settings.baseURL)?.baseURL == baseURL,
                  let token = Self.bearer(settings.token) else { continue }
            tokens.insert(token)
        }
        // Never silently pick one role's credential when several were saved for this gateway.
        return tokens.count == 1 ? tokens.first : nil
    }

    func existingConversation(for bot: PersonalBot, in conversations: [Conversation]) -> Conversation? {
        conversations.first {
            $0.endpoint.model == bot.id && PersonalGateway($0.endpoint.baseURL)?.baseURL == baseURL
        }
    }

    func conversation(for bot: PersonalBot, token: String) -> Conversation {
        Conversation(name: bot.label, endpoint: ConvoEndpoint(baseURL: baseURL.absoluteString,
                     token: token, model: bot.id, directorySharedHistory: bot.sharedHistory == true ? true : nil))
    }

    func lookupRequest(botID: String, token: String) throws -> URLRequest {
        guard let id = Self.botID(botID) else { throw ChatError(message: "请输入有效的机器人 ID。") }
        guard let token = Self.bearer(token) else { throw ChatError(message: "请先连接鱼信网关。") }
        var request = try request(path: "bots", query: [URLQueryItem(name: "id", value: id)])
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        return request
    }

    func pairingRequest(code: String) throws -> URLRequest {
        guard let code = Self.pairingCode(code) else { throw ChatError(message: "请输入有效的一次性配对码。") }
        var request = try request(path: "pair")
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(["code": code])
        return request
    }

    func lookup(botID: String, token: String) async throws -> PersonalBot {
        let req = try lookupRequest(botID: botID, token: token)
        let (data, response) = try await PersonalGatewayTransport.session.data(for: req)
        return try Self.decodeBot(data, status: (response as? HTTPURLResponse)?.statusCode ?? 0, id: botID)
    }

    func pair(code: String) async throws -> String {
        guard pairingEnabled else { throw ChatError(message: "这个版本未启用配对，请使用已有令牌。") }
        let req = try pairingRequest(code: code)
        let (data, response) = try await PersonalGatewayTransport.session.data(for: req)
        return try Self.decodePairing(data, status: (response as? HTTPURLResponse)?.statusCode ?? 0)
    }

    static func decodeBot(_ data: Data, status: Int, id: String) throws -> PersonalBot {
        switch status {
        case 200:
            guard let bot = try? JSONDecoder().decode(PersonalBot.self, from: data),
                  bot.id == botID(id), !bot.label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  bot.label.count <= 80, !bot.label.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
            else { throw ChatError(message: "网关返回的机器人资料无效。") }
            return bot
        case 401, 403: throw ChatError(message: "网关令牌无效，请更换令牌。")
        case 404: throw ChatError(message: "没找到这个机器人，或网关还未开通 ID 查找。")
        case 429: throw ChatError(message: "查找太频繁，请稍后再试。")
        default: throw ChatError(message: "暂时无法查找机器人，请稍后再试。")
        }
    }

    static func decodePairing(_ data: Data, status: Int) throws -> String {
        struct Paired: Decodable { let token: String }
        switch status {
        case 200:
            guard let paired = try? JSONDecoder().decode(Paired.self, from: data),
                  bearer(paired.token) == paired.token
            else { throw ChatError(message: "网关返回的配对信息无效。") }
            return paired.token
        case 400, 401, 403, 410: throw ChatError(message: "配对码无效或已过期，请获取新码。")
        case 404, 405: throw ChatError(message: "网关尚未开通配对，可先使用已有令牌。")
        case 429: throw ChatError(message: "配对尝试太多，请稍后再试。")
        default: throw ChatError(message: "暂时无法配对，请稍后再试。")
        }
    }

    private func request(path: String, query: [URLQueryItem] = []) throws -> URLRequest {
        guard var components = URLComponents(url: baseURL.appendingPathComponent("fishwatch").appendingPathComponent(path),
                                             resolvingAgainstBaseURL: false) else {
            throw ChatError(message: "内置网关地址无效。")
        }
        components.queryItems = query.isEmpty ? nil : query
        guard let url = components.url else { throw ChatError(message: "内置网关地址无效。") }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 12)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        return request
    }
}

// New enrollment requests never forward a bearer or a pairing code through a redirect.
private final class PersonalGatewayTransport: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        return URLSession(configuration: config, delegate: PersonalGatewayTransport(), delegateQueue: nil)
    }()

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
