import Foundation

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

        // Upgrade from the old phone-selected chat, then use a full cached catalog.
        let legacy = try JSONEncoder().encode(before)
        precondition(WatchCatalog.receive(["selection": legacy], in: defaults)?.entries == [before])
        let unconfigured = Conversation(name: "No endpoint")
        let lead = Conversation(name: "Lead", endpoint: ConvoEndpoint(baseURL: "https://other.invalid/v1", model: "lead"))
        let catalog = WatchCatalog([su, ake, lead, unconfigured, su])
        let context = try catalog.context()
        let catalogData = context[WatchCatalog.contextKey] as! Data
        precondition(!String(decoding: catalogData, as: UTF8.self).contains("synthetic message"))
        precondition(!String(decoding: catalogData, as: UTF8.self).contains("pendingMessage"))
        precondition(WatchCatalog.receive(context, in: defaults) == catalog)
        let watchAfterReopen = WatchCatalog.load(from: defaults)
        precondition(watchAfterReopen.entries.compactMap(\.conversationID) == [su.id, ake.id, lead.id])
        let onWatch = watchAfterReopen.selection(for: ake.id)!
        let fromWatch = try ChatClient(settings: onWatch.endpoint).makeRequest(history: [], pending: pending)
        let watchBody = try JSONSerialization.jsonObject(with: fromWatch.httpBody!) as! [String: Any]
        precondition(watchBody["model"] as? String == "ake")
        precondition(WatchCatalog.receive(["selection": legacy], in: defaults) == nil)
        precondition(WatchCatalog.receive([WatchCatalog.contextKey: Data([0xff])], in: defaults) == nil)
        precondition(WatchCatalog.load(from: defaults) == catalog)
        let deletingCurrent = WatchCatalog([su, lead])
        let afterDeletion = try deletingCurrent.context()
        precondition(WatchCatalog.receive(afterDeletion, in: defaults)?.selection(for: ake.id) == nil)
        let deletingAll = try WatchCatalog.empty.context()
        precondition(WatchCatalog.receive(deletingAll, in: defaults) == .empty)
        precondition(WatchCatalog.load(from: defaults) == .empty)

        let firstKey = before.historyKey!
        let secondKey = WatchSelection(ake).historyKey!
        var watchThreads = [firstKey: su, secondKey: ake]
        precondition(watchThreads[firstKey]!.complete(pending.id, reply: "synthetic reply"))
        precondition(watchThreads[firstKey]!.timeline.count == 2 && watchThreads[secondKey]!.timeline.isEmpty)
        precondition(!watchThreads[firstKey]!.complete(pending.id, reply: "duplicate reply"))

        precondition(!su.complete(UUID(), reply: "wrong reply"))
        precondition(su.complete(pending.id, reply: "right reply"))
        precondition(su.timeline.count == 2 && su.pendingMessage == nil && !su.canChangeEndpoint)
        print("FishWatch chat smoke checks passed")
    }
}
