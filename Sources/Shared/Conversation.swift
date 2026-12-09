import Foundation

struct ConvoEndpoint: Codable, Equatable {
    var baseURL: String = ""
    var token: String = ""
    var model: String = "ake"
}

struct Conversation: Identifiable, Codable, Equatable {
    var id: UUID
    var name: String
    var endpoint: ConvoEndpoint
    var messages: [ChatMessage]

    init(name: String, endpoint: ConvoEndpoint = ConvoEndpoint(), messages: [ChatMessage] = []) {
        self.id = UUID()
        self.name = name
        self.endpoint = endpoint
        self.messages = messages
    }

    var subtitle: String {
        messages.last?.text.replacingOccurrences(of: "\n", with: " ") ?? "还没聊过"
    }
}

enum ConvoStore {
    static let key = "conversations.v1"

    static func load(from defaults: UserDefaults = .standard) -> [Conversation] {
        guard let data = defaults.data(forKey: key),
              let rows = try? JSONDecoder().decode([Conversation].self, from: data) else { return [] }
        return rows
    }

    static func save(_ conversations: [Conversation], to defaults: UserDefaults = .standard) {
        guard let data = try? JSONEncoder().encode(conversations) else { return }
        defaults.set(data, forKey: key)
    }

    static func seedIfNeeded(from defaults: UserDefaults = .standard) -> [Conversation] {
        let existing = load(from: defaults)
        if !existing.isEmpty { return existing }
        let old = EndpointSettings.load(from: defaults)
        let base = old.baseURL.isEmpty ? "" : old.baseURL
        let seeded = [
            Conversation(name: "溯", endpoint: ConvoEndpoint(baseURL: base, token: old.token, model: "su")),
            Conversation(name: "阿壳", endpoint: ConvoEndpoint(baseURL: base, token: old.token, model: "ake")),
        ]
        save(seeded, to: defaults)
        return seeded
    }
}
