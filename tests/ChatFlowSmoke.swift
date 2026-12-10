import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

@main
enum ChatFlowSmoke {
    static func main() throws {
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
        precondition(ChatClient(settings: EndpointSettings(baseURL: "https://first.invalid", token: "x", model: "lead")).makeInboxRequest(after: 0) == nil)
        let incomingID = UUID()
        let event = ProactiveInboxMessage(id: incomingID, cursor: 21, text: "A note she sent first", atMS: 1700000000000)
        let nextPending = su.stage("Reply while syncing")!
        su.mergeInbox([event, event])
        precondition(su.inboxCursor == 21 && su.pendingMessage?.id == nextPending.id)
        precondition(su.messages.filter { $0.id == incomingID }.count == 1)
        precondition(su.messages.last?.role == .assistant && ake.messages.isEmpty)
        let restoredInbox = try JSONDecoder().decode(Conversation.self, from: JSONEncoder().encode(su))
        precondition(restoredInbox.inboxCursor == 21 && restoredInbox.messages.last?.id == incomingID)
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
        print("FishWatch chat smoke checks passed")
    }
}
