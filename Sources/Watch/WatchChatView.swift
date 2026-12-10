import SwiftUI

private let chatGreen = Color(red: 0.07, green: 0.51, blue: 0.27)
private let chatCard = Color(white: 0.16)

@main
struct FishWatchWatchApp: App {
    var body: some Scene {
        WindowGroup { WatchInboxView() }
    }
}

struct WatchInboxView: View {
    @ObservedObject private var link = PhoneLink.shared
    @State private var path: [UUID] = []
    @State private var threads: [WatchSelection.HistoryKey: Conversation] = [:]
    @State private var sending: Set<WatchSelection.HistoryKey> = []
    @State private var unread: Set<UUID> = []
    @State private var errors: [WatchSelection.HistoryKey: String] = [:]
    @State private var drafts: [WatchSelection.HistoryKey: String] = [:]

    var body: some View {
        NavigationStack(path: $path) {
            ScrollView {
                LazyVStack(spacing: 5) {
                    if link.catalog.entries.isEmpty {
                        Text("先在 iPhone 上配置对话，再打开鱼信同步。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .padding(8)
                    }
                    ForEach(link.catalog.entries, id: \.conversationID) { entry in
                        if let id = entry.conversationID, let key = entry.historyKey {
                            NavigationLink(value: id) {
                                inboxRow(name: entry.name, last: threads[key]?.timeline.last,
                                         isUnread: unread.contains(id))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .padding(.horizontal, 3)
                .padding(.bottom, 4)
            }
            .navigationTitle("鱼信")
            .navigationDestination(for: UUID.self) { id in
                if let entry = link.catalog.selection(for: id), let key = entry.historyKey {
                    WatchConversationView(
                        name: entry.name, messages: threads[key]?.timeline ?? [],
                        busy: sending.contains(key), pending: threads[key]?.pendingMessage != nil,
                        error: errors[key], draft: draftBinding(for: key),
                        send: { retry in Task { await send(for: entry, retry: retry) } },
                        markUnread: {
                            unread.insert(id)
                            path.removeAll()
                        }
                    )
                    .id(key)
                } else {
                    Text("此对话已移除").font(.footnote)
                }
            }
            .onAppear { link.start() }
            .onChange(of: path) { _, newPath in
                if let id = newPath.last { unread.remove(id) }
            }
            .onChange(of: link.catalog) { _, catalog in
                if let id = path.last, catalog.selection(for: id) == nil { path.removeAll() }
                let keys = Set(catalog.entries.compactMap(\.historyKey))
                threads = threads.filter { keys.contains($0.key) }
                errors = errors.filter { keys.contains($0.key) }
                drafts = drafts.filter { keys.contains($0.key) }
                unread.formIntersection(catalog.entries.compactMap(\.conversationID))
            }
        }
    }

    private func inboxRow(name: String, last: ChatMessage?, isUnread: Bool) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 4) {
                if isUnread {
                    Circle().fill(.green).frame(width: 5, height: 5)
                        .accessibilityLabel("未读")
                }
                Text(name).font(.headline).lineLimit(1)
                Spacer(minLength: 2)
                if let last {
                    Text(previewTime(last.at))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Text(last?.text.replacingOccurrences(of: "\n", with: " ") ?? "还没聊过")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        .background(chatCard, in: RoundedRectangle(cornerRadius: 13))
        .contentShape(RoundedRectangle(cornerRadius: 13))
    }

    private func previewTime(_ date: Date) -> String {
        let time = date.formatted(date: .omitted, time: .shortened)
        if Calendar.current.isDateInToday(date) { return time }
        if Calendar.current.isDateInYesterday(date) { return "昨天 " + time }
        return date.formatted(date: .abbreviated, time: .omitted)
    }

    private func draftBinding(for key: WatchSelection.HistoryKey) -> Binding<String> {
        Binding(get: { drafts[key] ?? "" }, set: { drafts[key] = $0 })
    }

    @MainActor
    private func send(for entry: WatchSelection, retry: Bool) async {
        guard let key = entry.historyKey, !sending.contains(key),
              link.catalog.selection(for: key.conversationID)?.historyKey == key else { return }

        var thread = threads[key] ?? Conversation(name: entry.name)
        let message: ChatMessage
        if retry {
            guard let pending = thread.pendingMessage else { return }
            message = pending
        } else {
            guard let staged = thread.stage(drafts[key] ?? "") else { return }
            message = staged
            drafts[key] = nil
        }
        threads[key] = thread
        errors[key] = nil
        sending.insert(key)
        defer { sending.remove(key) }

        do {
            let reply = try await ChatClient(settings: key.endpoint).send(history: thread.messages, pending: message)
            guard var current = threads[key], current.complete(message.id, reply: reply) else { return }
            threads[key] = current
            if path.last != key.conversationID { unread.insert(key.conversationID) }
        } catch {
            if threads[key]?.pendingMessage?.id == message.id { errors[key] = error.localizedDescription }
        }
    }
}

private struct WatchConversationView: View {
    let name: String
    let messages: [ChatMessage]
    let busy: Bool
    let pending: Bool
    let error: String?
    @Binding var draft: String
    let send: (Bool) -> Void
    let markUnread: () -> Void
    @State private var panel: Panel?

    private enum Panel: String, Identifiable {
        case reply, actions
        var id: Self { self }
    }

    var body: some View {
        VStack(spacing: 3) {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 7) {
                        if messages.isEmpty {
                            Text("还没聊过").font(.footnote).foregroundStyle(.secondary)
                        }
                        ForEach(messages) { message in
                            bubble(message)
                        }
                        if busy {
                            Text("她正在打字…").font(.caption2).foregroundStyle(.secondary)
                        }
                        Color.clear.frame(height: 1).id("bottom")
                    }
                    .padding(.horizontal, 4)
                    .padding(.vertical, 4)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipped()
                .onChange(of: messages.last?.id, initial: true) { _, _ in
                    proxy.scrollTo("bottom", anchor: .bottom)
                }
            }

            // The composer owns layout space; the ScrollView never draws behind it.
            VStack(spacing: 3) {
                if let error {
                    Text(error).font(.caption2).foregroundStyle(.red).lineLimit(2)
                        .accessibilityLabel(error)
                }
                HStack(spacing: 5) {
                    Button {
                        if pending { send(true) } else { panel = .reply }
                    } label: {
                        Label(pending && !busy ? "重试" : "回复",
                              systemImage: pending && !busy ? "arrow.clockwise" : "text.bubble")
                            .font(.footnote.weight(.semibold))
                            .lineLimit(1)
                            .frame(maxWidth: .infinity, minHeight: 44)
                            .background(chatGreen.opacity(busy ? 0.45 : 1), in: Capsule())
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(busy)

                    Button { panel = .actions } label: {
                        Image(systemName: "ellipsis")
                            .frame(width: 44, height: 44)
                            .background(chatCard, in: Circle())
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("更多操作")
                }
            }
            .padding(.horizontal, 3)
            .padding(.bottom, 3)
        }
        .navigationTitle(name)
        .sheet(item: $panel) { item in
            switch item {
            case .reply:
                ScrollView {
                    VStack(spacing: 8) {
                        TextField("文字或听写", text: $draft)
                        Button {
                            panel = nil
                            send(false)
                        } label: {
                            Label("发送", systemImage: "paperplane.fill")
                        }
                        .tint(chatGreen)
                        .disabled(busy || pending || draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
            case .actions:
                VStack {
                    Button {
                        panel = nil
                        markUnread()
                    } label: {
                        Label("标为未读", systemImage: "envelope.badge")
                    }
                    .tint(chatGreen)
                    Button("返回") { panel = nil }
                }
            }
        }
    }

    private func bubble(_ message: ChatMessage) -> some View {
        let isOutgoing = message.role == .user
        return HStack(spacing: 0) {
            if isOutgoing { Spacer(minLength: 18) }
            Text(message.text)
                .font(.footnote)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .foregroundStyle(.white)
                .background(isOutgoing ? chatGreen : chatCard, in: RoundedRectangle(cornerRadius: 9))
                .accessibilityLabel((isOutgoing ? "我：" : "\(name)：") + message.text)
            if !isOutgoing { Spacer(minLength: 18) }
        }
    }
}
