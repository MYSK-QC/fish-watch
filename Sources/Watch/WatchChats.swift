import Combine
import Foundation

@MainActor
final class WatchChats: ObservableObject {
    @Published private(set) var threads: [UUID: Conversation] = [:]
    @Published private(set) var sending: Set<UUID> = []
    @Published private(set) var errors: [UUID: String] = [:]
    @Published var drafts: [UUID: String] = [:]

    func load(_ conversation: WatchConversation) {
        let route = storedRoute(conversation.endpoint)
        if let current = threads[conversation.id], current.endpoint == route { return }
        if let data = UserDefaults.standard.data(forKey: storageKey(for: conversation.id)),
           var cached = try? JSONDecoder().decode(Conversation.self, from: data),
           cached.id == conversation.id,
           cached.endpoint.baseURL.isEmpty || cached.endpoint == route {
            cached.endpoint = route
            save(cached)
        } else {
            var thread = Conversation(name: conversation.name, endpoint: route)
            thread.id = conversation.id
            drafts[conversation.id] = nil
            errors[conversation.id] = nil
            save(thread)
        }
    }

    // A gateway route has a single inbox, even if a second UI conversation
    // points at it. The first matching conversation owns that inbox.
    func refreshInbox(_ conversations: [WatchConversation]) async {
        var seen = Set<String>()
        for conversation in conversations {
            guard !Task.isCancelled else { return }
            let client = ChatClient(settings: conversation.endpoint.requestSettings)
            guard let routeKey = client.inboxRouteKey, seen.insert(routeKey).inserted else { continue }
            load(conversation)
            let route = storedRoute(conversation.endpoint)
            guard let before = threads[conversation.id] else { continue }
            guard let rows = try? await client.fetchInbox(after: before.inboxCursor ?? 0),
                  !Task.isCancelled, !rows.isEmpty,
                  var current = threads[conversation.id], current.endpoint == route else { continue }
            current.mergeInbox(rows)
            if current != threads[conversation.id] { save(current) }
        }
    }

    func send(_ conversation: WatchConversation, retry: Bool = false) async {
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
            let reply = try await ChatClient(settings: settings).send(history: thread.messages, pending: pending)
            if var latest = threads[id], latest.endpoint == storedRoute(conversation.endpoint),
               latest.complete(pending.id, reply: reply) { save(latest) }
        } catch {
            if threads[id]?.endpoint == storedRoute(conversation.endpoint),
               threads[id]?.pendingMessage?.id == pending.id { errors[id] = error.localizedDescription }
        }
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
