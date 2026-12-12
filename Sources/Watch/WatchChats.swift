import Combine
import CryptoKit
import Foundation

@MainActor
final class WatchChats: ObservableObject {
    @Published private(set) var threads: [UUID: Conversation] = [:]
    @Published private(set) var sending: Set<UUID> = []
    @Published private(set) var errors: [UUID: String] = [:]
    @Published private(set) var syncErrors: [UUID: String] = [:]
    @Published var drafts: [UUID: String] = [:]

    func load(_ conversation: WatchConversation) {
        let route = storedRoute(conversation.endpoint)
        let tag = credentialTag(conversation.endpoint)
        if let current = threads[conversation.id], current.endpoint == route, current.localCredentialTag == tag { return }
        if let data = UserDefaults.standard.data(forKey: storageKey(for: conversation.id)),
           var cached = try? JSONDecoder().decode(Conversation.self, from: data),
           cached.id == conversation.id,
           (cached.localCredentialTag == nil || cached.localCredentialTag == tag),
           (cached.endpoint.baseURL.isEmpty || cached.endpoint == route) {
            cached.endpoint = route
            cached.localCredentialTag = tag
            save(cached)
        } else {
            var thread = Conversation(name: conversation.name, endpoint: route)
            thread.id = conversation.id
            thread.localCredentialTag = tag
            drafts[conversation.id] = nil
            errors[conversation.id] = nil
            save(thread)
        }
    }

    func pushThreadID(for conversation: WatchConversation) -> UUID? {
        guard let thread = threads[conversation.id],
              thread.endpoint == storedRoute(conversation.endpoint),
              thread.localCredentialTag == credentialTag(conversation.endpoint) else { return nil }
        return thread.sharedThreadID
    }

    func refreshInbox(_ conversations: [WatchConversation], stillCurrent: @MainActor (WatchConversation) -> Bool) async {
        var seen = Set<String>()
        for conversation in conversations {
            guard !Task.isCancelled else { return }
            let client = ChatClient(settings: conversation.endpoint.requestSettings)
            guard let routeKey = client.inboxRouteKey, seen.insert(routeKey).inserted else { continue }
            load(conversation)
            guard let before = threads[conversation.id] else { continue }
            var threadID = before.sharedThreadID
            var cursor = before.historyCursor ?? 0
            do {
                for _ in 0..<5 {
                    guard !Task.isCancelled else { return }
                    let page = try await client.fetchHistory(after: cursor, threadID: threadID,
                                                              awaiting: before.awaitingReplyIDs ?? [])
                    let legacy = page == nil && threadID == nil
                        ? try await client.fetchInbox(after: before.inboxCursor ?? 0) : []
                    guard !Task.isCancelled, stillCurrent(conversation),
                          var current = threads[conversation.id], current.endpoint == before.endpoint,
                          current.localCredentialTag == before.localCredentialTag else { break }
                    var rebuilt = false
                    if let page {
                        guard cursor == (current.historyCursor ?? 0),
                              threadID == current.sharedThreadID else { break }
                        rebuilt = current.needsHistoryRebuild(page, requestedAfter: cursor)
                        current.mergeHistory(page, requestedAfter: cursor)
                    } else if !legacy.isEmpty {
                        current.mergeInbox(legacy)
                    }
                    if current != threads[conversation.id] { save(current) }
                    syncErrors[conversation.id] = nil
                    guard page?.hasMore == true, let next = current.historyCursor,
                          next > (rebuilt ? 0 : cursor) else { break }
                    cursor = next
                    threadID = current.sharedThreadID
                }
            } catch {
                if !Task.isCancelled && stillCurrent(conversation) { syncErrors[conversation.id] = error.localizedDescription }
            }
        }
    }

    func send(_ conversation: WatchConversation, sync: Bool, retry: Bool = false) async {
        let id = conversation.id
        let settings = conversation.endpoint.requestSettings
        guard settings.isReady, !sending.contains(id) else { return }
        load(conversation)
        guard var thread = threads[id] else { return }

        let pending: ChatMessage
        if retry {
            guard let existing = thread.pendingMessage else { return }
            pending = existing
        } else {
            guard let staged = thread.stage(drafts[id] ?? "") else { return }
            pending = staged
            drafts[id] = nil
        }
        save(thread)
        errors[id] = nil
        sending.insert(id)
        defer { sending.remove(id) }

        do {
            let result = try await ChatClient(settings: settings).submit(history: thread.messages, pending: pending,
                                                                      sync: sync, threadID: thread.sharedThreadID)
            if var latest = threads[id], latest.endpoint == storedRoute(conversation.endpoint),
               latest.localCredentialTag == thread.localCredentialTag {
                switch result {
                case .accepted(let receipt):
                    if latest.accept(receipt) { save(latest) }
                case .completed(let reply):
                    if latest.complete(pending.id, result: reply) { save(latest) }
                }
            }
        } catch {
            if threads[id]?.endpoint == storedRoute(conversation.endpoint),
               threads[id]?.localCredentialTag == thread.localCredentialTag,
               threads[id]?.pendingMessage?.id == pending.id { errors[id] = error.localizedDescription }
        }
    }

    private func credentialTag(_ endpoint: ConvoEndpoint) -> String {
        SHA256.hash(data: Data(endpoint.token.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private func storedRoute(_ endpoint: ConvoEndpoint) -> ConvoEndpoint {
        // Keep only the destination, never duplicate the bearer in history.
        ConvoEndpoint(baseURL: endpoint.baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/")),
                      token: "", model: endpoint.model)
    }

    private func save(_ thread: Conversation) {
        threads[thread.id] = thread
        if let data = try? JSONEncoder().encode(thread) {
            UserDefaults.standard.set(data, forKey: storageKey(for: thread.id))
        }
    }

    private func storageKey(for id: UUID) -> String {
        "watch.history.v1.\(id.uuidString)"
    }
}
