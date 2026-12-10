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
    var pendingMessage: ChatMessage?

    init(name: String, endpoint: ConvoEndpoint = ConvoEndpoint(), messages: [ChatMessage] = []) {
        self.id = UUID()
        self.name = name
        self.endpoint = endpoint
        self.messages = messages
    }

    var timeline: [ChatMessage] {
        messages + (pendingMessage.map { [$0] } ?? [])
    }

    var canChangeEndpoint: Bool { messages.isEmpty && pendingMessage == nil }

    mutating func stage(_ text: String) -> ChatMessage? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard pendingMessage == nil, !trimmed.isEmpty else { return nil }
        let message = ChatMessage(role: .user, text: trimmed)
        pendingMessage = message
        return message
    }

    @discardableResult
    mutating func complete(_ userMessageID: UUID, reply: String) -> Bool {
        guard let pendingMessage, pendingMessage.id == userMessageID else { return false }
        messages.append(pendingMessage)
        messages.append(ChatMessage(role: .assistant, text: reply))
        self.pendingMessage = nil
        return true
    }

    var subtitle: String {
        messages.last?.text.replacingOccurrences(of: "\n", with: " ") ?? "还没聊过"
    }
}

extension ConvoEndpoint {
    var requestSettings: EndpointSettings {
        EndpointSettings(baseURL: baseURL, token: token, model: model)
    }
}

struct WatchSelection: Codable, Equatable {
    let conversationID: UUID?
    let name: String
    let endpoint: EndpointSettings

    static let none = WatchSelection(conversationID: nil, name: "", endpoint: EndpointSettings())
    static let storageKey = "watch.selection.v1"

    init(conversationID: UUID?, name: String, endpoint: EndpointSettings) {
        self.conversationID = conversationID
        self.name = name
        self.endpoint = endpoint
    }

    init(_ conversation: Conversation) {
        self.init(conversationID: conversation.id, name: conversation.name,
                  endpoint: conversation.endpoint.requestSettings)
    }

    struct HistoryKey: Hashable {
        let conversationID: UUID
        let endpoint: EndpointSettings
    }

    var historyKey: HistoryKey? {
        guard let conversationID, endpoint.isReady else { return nil }
        return HistoryKey(conversationID: conversationID, endpoint: endpoint)
    }

    static func load(from defaults: UserDefaults = .standard) -> WatchSelection {
        guard let data = defaults.data(forKey: storageKey),
              let selection = try? JSONDecoder().decode(WatchSelection.self, from: data) else { return .none }
        return selection
    }

    func save(to defaults: UserDefaults = .standard) {
        if let data = try? JSONEncoder().encode(self) { defaults.set(data, forKey: Self.storageKey) }
    }
}

/// Latest phone configuration. Contains routes only, never transcripts or pending messages.
struct WatchCatalog: Codable, Equatable {
    let entries: [WatchSelection]
    static let empty = WatchCatalog([])
    static let contextKey = "conversations.v1"
    static let storageKey = "watch.catalog.v1"

    init(_ conversations: [Conversation]) {
        self.init(entries: conversations.map { WatchSelection($0) })
    }

    private init(entries: [WatchSelection]) {
        var seen = Set<UUID>()
        self.entries = entries.filter { entry in
            guard let id = entry.conversationID, entry.historyKey != nil else { return false }
            return seen.insert(id).inserted
        }
    }

    func selection(for id: UUID) -> WatchSelection? {
        entries.first { $0.conversationID == id }
    }

    func context() throws -> [String: Any] {
        let encoder = JSONEncoder()
        return [
            Self.contextKey: try encoder.encode(self),
            // An older Watch still expects the single-selection key.
            "selection": try encoder.encode(entries.first ?? .none),
        ]
    }

    static func load(from defaults: UserDefaults = .standard) -> WatchCatalog {
        if let data = defaults.data(forKey: storageKey),
           let catalog = try? JSONDecoder().decode(Self.self, from: data) {
            return WatchCatalog(entries: catalog.entries)
        }
        return WatchCatalog(entries: [WatchSelection.load(from: defaults)])
    }

    /// Persists the last full catalog so a paired iPhone isn't needed when switching.
    static func receive(_ context: [String: Any], in defaults: UserDefaults = .standard) -> WatchCatalog? {
        if let data = context[contextKey] as? Data {
            guard let catalog = try? JSONDecoder().decode(Self.self, from: data) else { return nil }
            defaults.set(data, forKey: storageKey)
            defaults.removeObject(forKey: WatchSelection.storageKey)
            return WatchCatalog(entries: catalog.entries)
        }

        // Allow an older iPhone to bootstrap an empty Watch until the first full sync.
        guard defaults.data(forKey: storageKey) == nil,
              let data = context["selection"] as? Data,
              let selection = try? JSONDecoder().decode(WatchSelection.self, from: data) else { return nil }
        selection.save(to: defaults)
        return WatchCatalog(entries: [selection])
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
