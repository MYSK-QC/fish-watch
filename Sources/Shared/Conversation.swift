import Foundation

struct ConvoEndpoint: Codable, Equatable {
    var baseURL: String = "https://gw.suyi.asia:8443"
    var token: String = ""
    var model: String = "ake"
}

struct Conversation: Identifiable, Codable, Equatable {
    var id: UUID
    var name: String
    var endpoint: ConvoEndpoint
    var messages: [ChatMessage]
    var pendingMessage: ChatMessage?
    // Optional so existing local conversations decode without migration.
    var inboxCursor: Int?
    var sharedThreadID: UUID?
    var historyCursor: Int?
    var localCredentialTag: String?
    var awaitingReplyIDs: [UUID]?
    var replyIssues: [UUID: String]?

    var isAwaitingReply: Bool { !(awaitingReplyIDs ?? []).isEmpty }

    func replyIssue(for id: UUID) -> String? {
        switch replyIssues?[id] {
        case "failed": return "回复失败，消息已发出"
        case "unconfirmed": return "回复未确认，消息已发出"
        default: return nil
        }
    }

    private mutating func expectReply(_ id: UUID) {
        if awaitingReplyIDs == nil { awaitingReplyIDs = [] }
        if awaitingReplyIDs?.contains(id) == false { awaitingReplyIDs?.append(id) }
    }

    @discardableResult
    mutating func accept(_ receipt: MessageReceipt) -> Bool {
        guard let pendingMessage, pendingMessage.id == receipt.messageID,
              sharedThreadID == nil || sharedThreadID == receipt.threadID else { return false }
        sharedThreadID = receipt.threadID
        if !messages.contains(where: { $0.id == receipt.messageID }) {
            var sent = pendingMessage
            sent.at = Date(timeIntervalSince1970: receipt.atMS / 1000)
            messages.append(sent)
        }
        self.pendingMessage = nil
        expectReply(receipt.messageID)
        orderMessages()
        return true
    }

    func needsHistoryRebuild(_ page: HistoryPage) -> Bool {
        guard let historyCursor else { return false }
        return page.messages.contains { $0.cursor <= historyCursor }
    }

    mutating func mergeHistory(_ page: HistoryPage) {
        guard sharedThreadID == nil || sharedThreadID == page.threadID else { return }
        sharedThreadID = page.threadID
        // 游标回退说明服务器从头返回历史；重建本地列表，移除已清理的消息。
        if needsHistoryRebuild(page) {
            var seen = Set<UUID>()
            messages = page.messages.filter { seen.insert($0.id).inserted }.map { $0.local }
            if let pendingMessage, seen.contains(pendingMessage.id) { self.pendingMessage = nil }
            historyCursor = page.messages.map { $0.cursor }.max()
            orderMessages()
            return
        }
        for row in page.messages where row.cursor > (historyCursor ?? 0) {
            if let staged = pendingMessage, staged.id == row.id, staged.outgoingPhotoCaption != nil,
               row.role != .user || row.asyncSend != true || row.image?.valid != true {
                // A text echo is not proof that the gateway accepted this image.
                historyCursor = row.cursor
                continue
            }
            let incoming = row.local
            if let index = messages.firstIndex(where: { $0.id == row.id }) {
                // An older client may have stored just the fallback message from its inbox.
                if messages[index].role == incoming.role, let image = incoming.image {
                    messages[index].image = image
                }
            } else {
                messages.append(incoming)
            }
            if pendingMessage?.id == row.id {
                if row.asyncSend == true { expectReply(row.id) }
                pendingMessage = nil
            }
            if let replyTo = row.replyTo {
                awaitingReplyIDs?.removeAll { $0 == replyTo }
                replyIssues?[replyTo] = nil
            }
            historyCursor = row.cursor
        }
        for status in page.replyStatuses ?? [] where awaitingReplyIDs?.contains(status.id) == true {
            switch status.state {
            case "replied":
                awaitingReplyIDs?.removeAll { $0 == status.id }
            case "failed", "unconfirmed":
                awaitingReplyIDs?.removeAll { $0 == status.id }
                if replyIssues == nil { replyIssues = [:] }
                replyIssues?[status.id] = status.state
            default: break
            }
        }
        orderMessages()
    }

    private mutating func orderMessages() {
        // Keep the original order for equal timestamps (a sent text always precedes its reply).
        messages = messages.enumerated().sorted {
            $0.element.at == $1.element.at ? $0.offset < $1.offset : $0.element.at < $1.element.at
        }.map { $0.element }
        #if os(watchOS)
        // 手表只留最近 30 条；手机上保留完整历史。
        if messages.count > 30 { messages = Array(messages.suffix(30)) }
        #endif
    }

    @discardableResult
    mutating func complete(_ userMessageID: UUID, result: ChatReply) -> Bool {
        guard let shared = result.shared else { return complete(userMessageID, reply: result.text) }
        guard sharedThreadID == nil || sharedThreadID == shared.threadID else { return false }
        sharedThreadID = shared.threadID
        if let pendingMessage, pendingMessage.id == userMessageID {
            if !messages.contains(where: { $0.id == userMessageID }) {
                messages.append(ChatMessage(role: .user, text: pendingMessage.text, at: shared.reply.local.at,
                                            id: userMessageID))
            }
            self.pendingMessage = nil
        }
        if !messages.contains(where: { $0.id == shared.reply.id }) { messages.append(shared.reply.local) }
        // Never advance the pull cursor on POST: other device messages could precede this reply.
        orderMessages()
        return true
    }

    mutating func mergeInbox(_ rows: [ProactiveInboxMessage]) {
        for row in rows where row.cursor > (inboxCursor ?? 0) {
            if !messages.contains(where: { $0.id == row.id }) {
                messages.append(ChatMessage(role: .assistant, text: row.text,
                                            at: Date(timeIntervalSince1970: row.atMS / 1000), id: row.id))
            }
            inboxCursor = row.cursor
        }
        orderMessages()
    }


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

    mutating func stagePhoto(caption: String, id: UUID) -> ChatMessage? {
        guard pendingMessage == nil, let caption = OutgoingPhoto.caption(caption) else { return nil }
        var message = ChatMessage(role: .user, text: caption.isEmpty ? "[图片]" : caption, id: id)
        message.outgoingPhotoCaption = caption
        pendingMessage = message
        return message
    }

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
        orderMessages()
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
        #if os(iOS)
        if defaults === UserDefaults.standard {
            DispatchQueue.main.async { PhoneLink.shared.flushConversations() }
        }
        #endif
    }

    static func seedIfNeeded(from defaults: UserDefaults = .standard) -> [Conversation] {
        let existing = load(from: defaults)
        if !existing.isEmpty { return existing }
        let old = EndpointSettings.load(from: defaults)
        let base = old.baseURL.isEmpty ? ConvoEndpoint().baseURL : old.baseURL
        let seeded = [
            Conversation(name: "溯", endpoint: ConvoEndpoint(baseURL: base, token: old.token, model: "su")),
            Conversation(name: "阿壳", endpoint: ConvoEndpoint(baseURL: base, token: old.token, model: "ake")),
        ]
        save(seeded, to: defaults)
        return seeded
    }
}

struct WatchConversation: Identifiable, Codable, Equatable {
    let id: UUID
    let name: String
    let endpoint: ConvoEndpoint
    let lastMessage: String?
    let lastMessageAt: Date?

    init(_ conversation: Conversation) {
        id = conversation.id
        name = conversation.name
        endpoint = conversation.endpoint
        let last = conversation.pendingMessage ?? conversation.messages.last
        lastMessage = last?.text
        lastMessageAt = last?.at
    }
}
