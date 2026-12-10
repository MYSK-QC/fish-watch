import Combine
import Foundation

@MainActor
final class WatchChats: ObservableObject {
    @Published private(set) var threads: [UUID: Conversation] = [:]
    @Published private(set) var sending: Set<UUID> = []
    @Published private(set) var errors: [UUID: String] = [:]
    @Published var drafts: [UUID: String] = [:]

    func load(_ conversation: WatchConversation) {
        guard threads[conversation.id] == nil else { return }
        if let data = UserDefaults.standard.data(forKey: storageKey(for: conversation.id)),
           let cached = try? JSONDecoder().decode(Conversation.self, from: data),
           cached.id == conversation.id {
            threads[conversation.id] = cached
        } else {
            var thread = Conversation(name: conversation.name)
            thread.id = conversation.id
            threads[conversation.id] = thread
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
            if thread.complete(pending.id, reply: reply) { save(thread) }
        } catch {
            errors[id] = error.localizedDescription
        }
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
