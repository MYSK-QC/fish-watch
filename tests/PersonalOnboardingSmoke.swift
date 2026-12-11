import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

enum PersonalOnboardingSmoke {
    static func run() throws {
        let base = PersonalGateway("https://EXAMPLE.test:443/prefix/v1/")!
        precondition(!base.pairingEnabled)
        precondition(PersonalGateway("https://example.test", pairingEnabled: true)?.pairingEnabled == true)
        precondition(base.baseURL.absoluteString == "https://example.test/prefix/v1")
        precondition(PersonalGateway("https://example.test/prefix")?.baseURL == base.baseURL)
        for invalid in ["", "$(FISHWATCH_PERSONAL_GATEWAY_URL)", "http://example.test",
                        "https://user@example.test", "https://example.test/prefix?token=x",
                        "https://example.test/#fragment", "https://example.test/%2e%2e/v1"] {
            precondition(PersonalGateway(invalid) == nil, invalid)
        }

        let same = ConvoEndpoint(baseURL: "https://example.test/prefix", token: "synthetic-owner", model: "new.bot")
        var previous = Conversation(name: "旧名称", endpoint: same, messages: [ChatMessage(role: .user, text: "fixture")])
        previous.sharedThreadID = UUID()
        previous.historyCursor = 13
        previous.awaitingReplyIDs = [UUID()]
        previous.localCredentialTag = "fixture"
        _ = previous.stage("待确认")
        let different = Conversation(name: "其他网关", endpoint: ConvoEndpoint(
            baseURL: "https://example.test/sibling", token: "synthetic-other", model: "new.bot"))
        let otherToken = Conversation(name: "同网关另一令牌", endpoint: ConvoEndpoint(
            baseURL: base.baseURL.absoluteString, token: "synthetic-second", model: "lead"))
        precondition(base.previouslyUsedToken(in: [previous, different], legacy: EndpointSettings()) == "synthetic-owner")
        precondition(base.previouslyUsedToken(in: [different], legacy: EndpointSettings()) == nil)
        precondition(base.previouslyUsedToken(in: [previous, otherToken], legacy: EndpointSettings()) == nil)
        precondition(base.previouslyUsedToken(in: [], legacy: same.requestSettings) == "synthetic-owner")

        let foundData = Data(#"{"id":"new.bot","label":"新机器人","shared_history":true}"#.utf8)
        let bot = try PersonalGateway.decodeBot(foundData, status: 200, id: "new.bot")
        precondition(base.existingConversation(for: bot, in: [different, previous]) == previous)
        precondition(base.existingConversation(for: bot, in: [different]) == nil)
        let new = base.conversation(for: bot, token: "synthetic-owner")
        precondition(new.id != previous.id && new.name == "新机器人" && new.endpoint.model == "new.bot")
        let watchData = try JSONEncoder().encode(WatchConversation(new))
        let watch = try JSONDecoder().decode(WatchConversation.self, from: watchData)
        precondition(watch.id == new.id && watch.endpoint.requestSettings.directorySharedHistory == true)
        precondition(ChatClient(settings: watch.endpoint.requestSettings).inboxRouteKey != nil)
        let legacyGeneric = try JSONDecoder().decode(ConvoEndpoint.self, from: Data(
            #"{"baseURL":"https://example.test/prefix/v1","token":"synthetic-owner","model":"new.bot"}"#.utf8))
        precondition(legacyGeneric.directorySharedHistory == nil)
        precondition(ChatClient(settings: legacyGeneric.requestSettings).inboxRouteKey == nil)

        let request = try base.lookupRequest(botID: " 123456 ", token: "synthetic-owner")
        precondition(request.url?.absoluteString == "https://example.test/prefix/v1/fishwatch/bots?id=123456")
        precondition(request.value(forHTTPHeaderField: "Authorization") == "Bearer synthetic-owner")
        precondition(request.httpBody == nil)
        let pair = try base.pairingRequest(code: "ABC-123")
        precondition(pair.httpMethod == "POST" && pair.url?.absoluteString == "https://example.test/prefix/v1/fishwatch/pair")
        precondition(pair.value(forHTTPHeaderField: "Authorization") == nil)
        precondition(pair.httpBody == Data(#"{"code":"ABC-123"}"#.utf8))
        let issued = try PersonalGateway.decodePairing(Data(#"{"token":"synthetic-issued"}"#.utf8), status: 200)
        precondition(issued == "synthetic-issued")
        precondition((try? PersonalGateway.decodePairing(Data(), status: 410)) == nil)
        precondition((try? PersonalGateway.decodeBot(foundData, status: 200, id: "wrong")) == nil)
        precondition((try? PersonalGateway.decodeBot(foundData, status: 401, id: "new.bot")) == nil)
        precondition((try? PersonalGateway.decodeBot(foundData, status: 404, id: "new.bot")) == nil)
        precondition((try? base.lookupRequest(botID: "ake&next=x", token: "synthetic-owner")) == nil)
        precondition((try? base.lookupRequest(botID: "ake", token: "one\ntwo")) == nil)

        let suite = "fishwatch.personal.smoke.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        precondition(ConvoStore.seedIfNeeded(from: defaults, seedPlaceholders: false).isEmpty)
        ConvoStore.save([previous], to: defaults)
        precondition(ConvoStore.seedIfNeeded(from: defaults, seedPlaceholders: false) == [previous])
        print("personal onboarding smoke passed")
    }
}
