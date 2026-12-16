import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

@main
enum ChatFlowSmoke {
    static func asyncSendReceipt() throws {
        var chat = Conversation(name: "Async", endpoint: ConvoEndpoint(baseURL: "https://test.invalid", token: "fake", model: "ake"))
        let out = chat.stage("hello")!
        let thread = UUID()
        let client = ChatClient(settings: chat.endpoint.requestSettings)
        let asyncRequest = try client.makeRequest(history: [], pending: out, sync: true, threadID: thread, preferAsync: true)
        let legacyRequest = try client.makeRequest(history: [], pending: out, sync: false, preferAsync: true)
        precondition(asyncRequest.value(forHTTPHeaderField: "Prefer") == "respond-async")
        precondition(legacyRequest.value(forHTTPHeaderField: "Prefer") == nil)

        let data = try JSONSerialization.data(withJSONObject: ["thread_id": thread.uuidString,
            "message_id": out.id.uuidString, "at_ms": 1700000000000])
        let result = try ChatClient.decodeSubmission(data, status: 202, pending: out.id, threadID: thread, preferAsync: true)
        guard case .accepted(let receipt) = result else { fatalError("Expected receipt") }
        precondition((try? ChatClient.decodeSubmission(data, status: 202, pending: UUID(),
                                                       threadID: thread, preferAsync: true)) == nil)
        precondition((try? ChatClient.decodeSubmission(data, status: 202, pending: out.id,
                                                       threadID: UUID(), preferAsync: true)) == nil)
        precondition(chat.replyStatusText(for: out.id) == nil)
        precondition(chat.accept(receipt))
        precondition(chat.replyStatusText(for: out.id) == "已发出，等回复")
        precondition(!chat.accept(receipt))
        precondition(chat.pendingMessage == nil && chat.timeline.map(\.id) == [out.id] && chat.isAwaitingReply)
        var reopened = try JSONDecoder().decode(Conversation.self, from: JSONEncoder().encode(chat))
        precondition(reopened.isAwaitingReply && reopened.pendingMessage == nil)
        precondition(reopened.replyStatusText(for: out.id) == "已发出，等回复")
        precondition(reopened.stage("follow-up") != nil)
        precondition(reopened.replyStatusText(for: reopened.pendingMessage!.id) == nil)
        let sent = HistoryMessage(id: out.id, cursor: 1, role: .user, text: "hello", atMS: 1700000000000,
                                  proactive: false, asyncSend: true)
        let reply = HistoryMessage(id: UUID(), cursor: 2, role: .assistant, text: "later",
                                   atMS: 1700000120000, proactive: false, replyTo: out.id)
        reopened.mergeHistory(HistoryPage(threadID: thread, messages: [sent, reply], hasMore: false))
        precondition(reopened.messages.map(\.id) == [out.id, reply.id] && !reopened.isAwaitingReply)
        precondition(reopened.pendingMessage?.text == "follow-up")
        precondition(reopened.replyStatusText(for: out.id) == nil)

        var lostAck = Conversation(name: "Lost ACK", endpoint: chat.endpoint)
        let awaiting = lostAck.stage("hello")!
        let row = HistoryMessage(id: awaiting.id, cursor: 1, role: .user, text: "hello", atMS: 1700000000000,
                                 proactive: false, asyncSend: true)
        lostAck.mergeHistory(HistoryPage(threadID: thread, messages: [row], hasMore: false))
        precondition(lostAck.pendingMessage == nil && lostAck.isAwaitingReply)
        let fetch = client.makeHistoryRequest(after: 1, threadID: thread, awaiting: [awaiting.id])!
        precondition(fetch.url?.query?.contains("awaiting=" + awaiting.id.uuidString.lowercased()) == true)
        lostAck.mergeHistory(HistoryPage(threadID: thread, messages: [], hasMore: false,
            replyStatuses: [ReplyStatus(id: awaiting.id, state: "unconfirmed")]))
        precondition(!lostAck.isAwaitingReply && lostAck.replyIssue(for: awaiting.id) != nil)
        precondition(lostAck.messages.count == 1 && lostAck.pendingMessage == nil)
        precondition(lostAck.replyStatusText(for: awaiting.id) == "回复未确认，消息已发出")
        let late = HistoryMessage(id: UUID(), cursor: 2, role: .assistant, text: "finally",
                                  atMS: 1700000009000, proactive: false, replyTo: awaiting.id)
        lostAck.mergeHistory(HistoryPage(threadID: thread, messages: [late], hasMore: false))
        precondition(lostAck.replyStatusText(for: awaiting.id) == nil)

        let old = Data(#"{"choices":[{"message":{"content":"legacy reply"}}]}"#.utf8)
        let legacy = try ChatClient.decodeSubmission(old, status: 200, pending: out.id, threadID: nil, preferAsync: true)
        guard case .completed(let answer) = legacy, answer.text == "legacy reply" else { fatalError("Legacy reply lost") }
    }

    static func labContract() throws {
        let base = "http://127.0.0.1:19100/v1"
        let token = String(repeating: "x", count: 32)
        let client = ChatClient(settings: EndpointSettings(baseURL: base, token: token, model: "dsh-lab"))
        let pending = ChatMessage(role: .user, text: "异步测试", id: UUID(uuidString: "DEADBEEF-0000-4000-8000-000000000012")!)
        let thread = UUID(uuidString: "DEADBEEF-0000-4000-8000-000000000001")!
        let history = [ChatMessage(role: .assistant, text: "must not leave the device")]
        precondition(!client.supportsPush && client.makeInboxRequest(after: 0) == nil)
        precondition(client.makeOutgoingPhotoCapabilitiesRequest() == nil)
        precondition(client.serviceRequest("push-registration") == nil)
        precondition(client.makeImageRequest(id: pending.id, variant: .thumb) == nil)
        precondition(client.makeVoiceRequest(id: pending.id) == nil)
        for (url, key) in [(base + "?x=1", token), (base + "#frag", token), (base + "/", token),
                           ("https://test.invalid/v1", token), ("http://127.0.0.1:19101/v1", token),
                           (base, ""), (base, token + "\n")] {
            let invalid = ChatClient(settings: EndpointSettings(baseURL: url, token: key, model: "dsh-lab"))
            precondition(invalid.inboxRouteKey == nil)
            precondition((try? invalid.makeRequest(history: history, pending: pending, sync: true, preferAsync: true)) == nil)
        }
        #if FISHWATCH_DSH_LAB
        let fixtureData = try Data(contentsOf: URL(fileURLWithPath: "tests/fixtures/dsh-lab.json"))
        let fixture = try JSONSerialization.jsonObject(with: fixtureData) as! [String: Any]
        let request = try client.makeRequest(history: history, pending: pending, sync: true, threadID: thread, preferAsync: true)
        let payload = try JSONSerialization.jsonObject(with: request.httpBody!) as! NSDictionary
        precondition(payload.isEqual(fixture["body"] as! NSDictionary))
        let origin = "http://127.0.0.1:19100"
        precondition(request.url?.absoluteString == origin + (fixture["path"] as! String))
        precondition(request.httpMethod == (fixture["method"] as! String))
        precondition(request.value(forHTTPHeaderField: "Authorization") == "Bearer " + token)
        precondition(request.value(forHTTPHeaderField: "Prefer") == (fixture["prefer"] as! String))
        let pull = client.makeHistoryRequest(after: 0, threadID: thread, awaiting: [pending.id])
        precondition(pull?.url?.absoluteString == origin + (fixture["history"] as! String))
        precondition(pull?.value(forHTTPHeaderField: "Authorization") == "Bearer " + token)
        let initial = try client.makeRequest(history: history, pending: pending, sync: true, preferAsync: true)
        let initialPayload = try JSONSerialization.jsonObject(with: initial.httpBody!) as! [String: Any]
        precondition(initialPayload["fishwatch_thread"] == nil && initialPayload["fishwatch_sync"] as? Bool == true)
        precondition((try? client.makeRequest(history: history, pending: pending, sync: false, preferAsync: true)) == nil)
        precondition((try? client.makeRequest(history: history, pending: pending, sync: true, preferAsync: false)) == nil)
        precondition((try? client.makeRequest(history: [], pending: history[0], sync: true, preferAsync: true)) == nil)
        precondition(client.labSendError(sync: true, text: String(repeating: "🐟", count: 8000)) == nil)
        precondition(client.labSendError(sync: true, text: String(repeating: "🐟", count: 8001)) != nil)
        #else
        precondition(client.inboxRouteKey == nil)
        precondition(client.makeHistoryRequest(after: 0, threadID: thread) == nil)
        precondition((try? client.makeRequest(history: history, pending: pending, sync: true, preferAsync: true)) == nil)
        #endif
    }

    static func main() throws {
        try labContract()
        try PhotoSendSmoke.run()
        try GatewayTransitionSmoke.run()
        try asyncSendReceipt()
        let suite = "fishwatch-smoke-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        var su = Conversation(name: "Su", endpoint: ConvoEndpoint(baseURL: "https://first.invalid/v1/", token: "synthetic", model: "su"))
        let ake = Conversation(name: "Ake", endpoint: ConvoEndpoint(baseURL: "https://first.invalid/v1", token: "synthetic", model: "ake"))
        let old = try JSONEncoder().encode([su])
        defaults.set(old, forKey: ConvoStore.key)
        precondition(ConvoStore.load(from: defaults).first?.pendingMessage == nil)
        precondition(su.canChangeEndpoint)

        let pending = su.stage("  synthetic message  ")!
        precondition(pending.text == "synthetic message")
        precondition(!su.canChangeEndpoint && su.timeline.count == 1 && su.messages.isEmpty)
        precondition(su.stage("should not duplicate") == nil)
        ConvoStore.save([su, ake], to: defaults)
        let restored = ConvoStore.load(from: defaults)
        precondition(restored.first?.pendingMessage?.id == pending.id)
        precondition(restored.last?.timeline.isEmpty == true)

        let client = ChatClient(settings: su.endpoint.requestSettings)
        let first = try client.makeRequest(history: su.messages, pending: pending)
        let retry = try client.makeRequest(history: restored[0].messages, pending: restored[0].pendingMessage!)
        let firstBody = try JSONSerialization.jsonObject(with: first.httpBody!) as! [String: Any]
        let retryBody = try JSONSerialization.jsonObject(with: retry.httpBody!) as! [String: Any]
        precondition(first.url?.absoluteString == "https://first.invalid/v1/chat/completions")
        precondition(first.timeoutInterval == 300)
        precondition(firstBody["client_msg_id"] as? String == pending.id.uuidString)
        precondition(retryBody["client_msg_id"] as? String == pending.id.uuidString)
        precondition((retryBody["messages"] as? [[String: String]])?.count == 1)

        let before = WatchSelection(su)
        before.save(to: defaults)
        precondition(WatchSelection.load(from: defaults) == before)
        var changed = su
        changed.endpoint.baseURL = "https://second.invalid/v1"
        precondition(WatchSelection(changed).historyKey != before.historyKey)
        changed = su
        changed.name = "Renamed"
        precondition(WatchSelection(changed).historyKey == before.historyKey)
        precondition(WatchSelection(ake).historyKey != before.historyKey)
        WatchSelection.none.save(to: defaults)
        precondition(WatchSelection.load(from: defaults).historyKey == nil)

        let firstKey = before.historyKey!
        let secondKey = WatchSelection(ake).historyKey!
        var watchThreads = [firstKey: su, secondKey: ake]
        precondition(watchThreads[firstKey]!.complete(pending.id, reply: "synthetic reply"))
        precondition(watchThreads[firstKey]!.timeline.count == 2 && watchThreads[secondKey]!.timeline.isEmpty)
        precondition(!watchThreads[firstKey]!.complete(pending.id, reply: "duplicate reply"))

        precondition(!su.complete(UUID(), reply: "wrong reply"))
        precondition(su.complete(pending.id, reply: "right reply"))
        precondition(su.timeline.count == 2 && su.pendingMessage == nil && !su.canChangeEndpoint)
        let request = client.makeInboxRequest(after: 7)!
        precondition(request.url?.absoluteString == "https://first.invalid/v1/inbox?model=su&after=7")
        precondition(request.value(forHTTPHeaderField: "Authorization") == "Bearer synthetic")
        precondition(ChatClient(settings: EndpointSettings(baseURL: "http://external.invalid", token: "x", model: "su")).makeInboxRequest(after: 0) == nil)
        let leadClient = ChatClient(settings: EndpointSettings(baseURL: "https://first.invalid", token: "x", model: "lead"))
        let leadPending = ChatMessage(role: .user, text: "运维回执测试")
        let leadSend = try leadClient.makeRequest(history: [], pending: leadPending, sync: true, preferAsync: true)
        precondition(leadSend.value(forHTTPHeaderField: "Prefer") == "respond-async")
        let leadBody = try JSONSerialization.jsonObject(with: leadSend.httpBody!) as! [String: Any]
        precondition(leadBody["model"] as? String == "lead" && leadBody["fishwatch_sync"] as? Bool == true)
        precondition(leadClient.makeHistoryRequest(after: 0, threadID: nil)?.url?.query?.contains("model=lead") == true)
        let unmappedModel = ChatClient(settings: EndpointSettings(baseURL: "https://first.invalid", token: "x", model: "other"))
        precondition(unmappedModel.makeHistoryRequest(after: 0, threadID: nil) == nil)
        let unmappedSend = try unmappedModel.makeRequest(history: [], pending: leadPending, sync: true, preferAsync: true)
        precondition(unmappedSend.value(forHTTPHeaderField: "Prefer") == nil)
        let incomingID = UUID()
        let older = su.messages.map(\.at).min()!.timeIntervalSince1970 * 1_000 - 1_000
        let event = ProactiveInboxMessage(id: incomingID, cursor: 21, text: "A note she sent first", atMS: older)
        let nextPending = su.stage("Reply while syncing")!
        su.mergeInbox([event, event])
        precondition(su.inboxCursor == 21 && su.pendingMessage?.id == nextPending.id)
        precondition(su.messages.filter { $0.id == incomingID }.count == 1)
        precondition(su.messages.last?.role == .assistant && ake.messages.isEmpty)
        let restoredInbox = try JSONDecoder().decode(Conversation.self, from: JSONEncoder().encode(su))
        precondition(restoredInbox.inboxCursor == 21 && restoredInbox.messages.first?.id == incomingID)
        precondition(su.complete(nextPending.id, reply: "test reply"))
        precondition(su.messages.contains { $0.id == incomingID })
        var phone = Conversation(name: "Test", endpoint: su.endpoint)
        var watch = Conversation(name: "Test", endpoint: su.endpoint)
        let out = phone.stage("同步测试")!
        let threadID = UUID()
        let assistantID = UUID()
        let reply = HistoryMessage(id: assistantID, cursor: 3, role: .assistant, text: "reply", atMS: 1700000001000, proactive: false)
        let proactive = HistoryMessage(id: incomingID, cursor: 1, role: .assistant, text: "proactive", atMS: 1700000000000, proactive: true)
        let sent = HistoryMessage(id: out.id, cursor: 2, role: .user, text: out.text, atMS: reply.atMS, proactive: false)
        precondition(phone.complete(out.id, result: ChatReply(text: reply.text, shared: SharedReply(threadID: threadID, reply: reply))))
        precondition(phone.historyCursor == nil)
        let page = HistoryPage(threadID: threadID, messages: [proactive, sent, reply], hasMore: false)
        phone.mergeHistory(page)
        watch.mergeHistory(page)
        watch.mergeHistory(page)
        precondition(phone.messages == watch.messages)
        precondition(watch.messages.map(\.id) == [incomingID, out.id, assistantID])
        precondition(watch.historyCursor == 3 && watch.sharedThreadID == threadID)
        watch.mergeHistory(HistoryPage(threadID: UUID(), messages: [], hasMore: false))
        precondition(watch.sharedThreadID == threadID)
        let syncRequest = try client.makeRequest(history: [], pending: out, sync: true, threadID: threadID)
        let body = try JSONSerialization.jsonObject(with: syncRequest.httpBody!) as! [String: Any]
        precondition(body["fishwatch_sync"] as? Bool == true)
        precondition(body["fishwatch_thread"] as? String == threadID.uuidString)
        precondition(client.makeHistoryRequest(after: 3, threadID: threadID)?.url?.path == "/v1/history")
        let voiceJSON = """
        {"id":"\(UUID().uuidString)","cursor":4,"role":"assistant","text":"语音文字","at_ms":1700000001000,"proactive":true,"voice":{"format":"wav","bytes":3244,"duration_ms":100}}
        """
        let voice = try JSONDecoder().decode(HistoryMessage.self, from: Data(voiceJSON.utf8))
        precondition(voice.local.voice?.durationMS == 100 && voice.local.text == "语音文字")
        watch.mergeHistory(HistoryPage(threadID: threadID, messages: [voice], hasMore: false))
        precondition(watch.messages.last?.voice?.bytes == 3244)
        let voiceReq = client.makeVoiceRequest(id: voice.id)
        precondition(voiceReq?.url?.path == "/v1/voice")
        precondition(voiceReq?.value(forHTTPHeaderField: "Authorization") == "Bearer synthetic")
        let pictureID = UUID()
        let pictureJSON = """
        {"id":"\(pictureID.uuidString)","cursor":5,"role":"assistant","text":"[图片]","at_ms":1700000002000,"proactive":true,"image":{"thumb":{"bytes":1234,"width":320,"height":240},"detail":{"bytes":24680,"width":1440,"height":1080}}}
        """
        let picture = try JSONDecoder().decode(HistoryMessage.self, from: Data(pictureJSON.utf8))
        precondition(picture.local.image?.thumb.width == 320)
        watch.mergeInbox([ProactiveInboxMessage(id: pictureID, cursor: 22, text: "[图片]", atMS: picture.atMS)])
        precondition(watch.messages.last?.image == nil)
        watch.mergeHistory(HistoryPage(threadID: threadID, messages: [picture], hasMore: false))
        precondition(watch.messages.filter { $0.id == pictureID }.count == 1)
        let watchReopened = try JSONDecoder().decode(Conversation.self, from: JSONEncoder().encode(watch))
        precondition(watchReopened.messages.last?.image?.detail.width == 1440)
        let badPicture = pictureJSON.replacingOccurrences(of: "\"width\":320", with: "\"width\":99999")
        let invalid = try JSONDecoder().decode(HistoryMessage.self, from: Data(badPicture.utf8))
        precondition(invalid.local.image == nil)
        let detail = client.makeImageRequest(id: pictureID, variant: .detail)
        precondition(detail?.url?.path == "/v1/image")
        precondition(detail?.url?.query?.contains("variant=detail") == true)
        precondition(detail?.value(forHTTPHeaderField: "Authorization") == "Bearer synthetic")
        precondition(ChatClient(settings: EndpointSettings(baseURL: "http://example.invalid", token: "x", model: "ake")).makeImageRequest(id: pictureID, variant: .thumb) == nil)
        precondition(PushRegistrationPolicy.action(permission: .undecided, active: true, hasRoute: true) == .requestPermission)
        precondition(PushRegistrationPolicy.action(permission: .undecided, active: false, hasRoute: true) == .deferUntilReady)
        precondition(PushRegistrationPolicy.action(permission: .undecided, active: true, hasRoute: false) == .deferUntilReady)
        precondition(PushRegistrationPolicy.action(permission: .allowed, active: true, hasRoute: true) == .register)
        precondition(PushRegistrationPolicy.action(permission: .blocked, active: true, hasRoute: true) == .blocked)
        let watchPush = PushDestination(threadID: threadID, model: "ake")
        let watchRoute = PushNavigationPolicy.Route(conversationID: ake.id, destination: watchPush)
        let sameThreadWrongModel = PushNavigationPolicy.Route(
            conversationID: su.id, destination: PushDestination(threadID: threadID, model: "su"))
        let sameModelWrongThread = PushNavigationPolicy.Route(
            conversationID: su.id, destination: PushDestination(threadID: UUID(), model: "ake"))
        let ambiguousRoute = PushNavigationPolicy.Route(conversationID: su.id, destination: watchPush)
        precondition(PushNavigationPolicy.target(for: watchPush, routes: [watchRoute], ready: false) == nil)
        precondition(PushNavigationPolicy.target(for: nil, routes: [watchRoute], ready: true) == nil)
        precondition(PushNavigationPolicy.target(for: watchPush, routes: [], ready: true) == nil)
        precondition(PushNavigationPolicy.target(for: watchPush, routes: [sameThreadWrongModel, sameModelWrongThread], ready: true) == nil)
        precondition(PushNavigationPolicy.target(for: watchPush, routes: [sameThreadWrongModel, watchRoute], ready: true) == ake.id)
        precondition(PushNavigationPolicy.target(for: watchPush, routes: [watchRoute, ambiguousRoute], ready: true) == nil)
        print("FishWatch chat, notification routing, and registration smoke checks passed")
    }
}
