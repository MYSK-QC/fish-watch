import Foundation
import SwiftUI

@main
struct FishWatchWatchApp: App {
    var body: some Scene {
        WindowGroup { WatchConversationList() }
    }
}

@MainActor
private struct WatchConversationList: View {
    @ObservedObject private var link = PhoneLink.shared
    @StateObject private var chats = WatchChats()
    @State private var path: [UUID] = []
    @Environment(\.scenePhase) private var scenePhase

    private struct InboxRefresh: Equatable {
        let active: Bool
        let conversations: [WatchConversation]
    }


    var body: some View {
        NavigationStack(path: $path) {
            List {
                if link.conversations.isEmpty {
                    Text(link.conversations.isEmpty ? "等待手机同步：先打开一次 iPhone 端" : "")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                ForEach(link.conversations) { conversation in
                    NavigationLink(value: conversation.id) {
                        WatchConversationRow(
                            conversation: conversation,
                            localMessage: chats.threads[conversation.id]?.timeline.last
                        )
                    }
                }
            }
            .navigationTitle("鱼信")
            .navigationDestination(for: UUID.self) { id in
                if let conversation = link.conversations.first(where: { $0.id == id }) {
                    WatchChatView(conversation: conversation, chats: chats)
                }
            }
            .onAppear { link.start(); link.requestSync() }
            .task(id: InboxRefresh(active: scenePhase == .active, conversations: link.conversations)) {
                guard scenePhase == .active else { return }
                let conversations = link.conversations
                guard conversations.contains(where: {
                    ChatClient(settings: $0.endpoint.requestSettings).inboxRouteKey != nil
                }) else { return }
                while !Task.isCancelled {
                    await chats.refreshInbox(conversations)
                    do { try await Task.sleep(for: .seconds(25)) } catch { return }
                }
            }
            .onChange(of: link.conversations, initial: true) { _, conversations in
                let ids = Set(conversations.map(\.id))
                path.removeAll { !ids.contains($0) }
                for conversation in conversations {
                    chats.load(conversation)
                }
            }
        }
    }
}

private struct WatchConversationRow: View {
    let conversation: WatchConversation
    let localMessage: ChatMessage?

    private static let clockFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "HH:mm"
        return formatter
    }()

    private var latestLocalMessage: ChatMessage? {
        guard let localMessage else { return nil }
        guard let phoneDate = conversation.lastMessageAt else { return localMessage }
        return localMessage.at >= phoneDate ? localMessage : nil
    }

    var body: some View {
        HStack(spacing: 7) {
            Text(conversation.name.first.map { String($0) } ?? "鱼")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.white)
                .frame(width: 28, height: 28)
                .background(
                    LinearGradient(colors: [.indigo, .blue], startPoint: .topLeading, endPoint: .bottomTrailing),
                    in: Circle()
                )
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Text(conversation.name)
                        .font(.footnote.weight(.semibold))
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if let date = latestLocalMessage?.at ?? conversation.lastMessageAt {
                        Text(Self.clockFormatter.string(from: date))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .fixedSize()
                    }
                }
                Text((latestLocalMessage?.text ?? conversation.lastMessage ?? "还没聊过")
                    .components(separatedBy: .newlines).joined(separator: " "))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

@MainActor
private struct WatchChatView: View {
    let conversation: WatchConversation
    @ObservedObject var chats: WatchChats

    private var id: UUID { conversation.id }
    private var thread: Conversation? { chats.threads[id] }
    private var busy: Bool { chats.sending.contains(id) }
    private var ready: Bool { conversation.endpoint.requestSettings.isReady }
    private var draft: Binding<String> {
        Binding(get: { chats.drafts[id] ?? "" }, set: { chats.drafts[id] = $0 })
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 6) {
                    ForEach(thread?.timeline ?? []) { message in
                        bubble(message)
                    }
                    Color.clear.frame(height: 1).id("bottom")
                }
                .padding(.horizontal, 4)
                .padding(.vertical, 3)
            }
            .onAppear {
                chats.load(conversation)
                proxy.scrollTo("bottom", anchor: .bottom)
            }
            .onChange(of: thread?.timeline.last?.id) { _, _ in
                proxy.scrollTo("bottom", anchor: .bottom)
            }
        }
        .navigationTitle(conversation.name)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            composer
        }
    }

    private func bubble(_ message: ChatMessage) -> some View {
        let own = message.role == .user
        return HStack(spacing: 0) {
            if own { Spacer(minLength: 20) }
            Text(message.text)
                .font(.system(size: 13))
                .foregroundStyle(own ? Color.white : Color.primary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(own ? Color.blue : Color.gray.opacity(0.3), in: RoundedRectangle(cornerRadius: 10))
            if !own { Spacer(minLength: 20) }
        }
        .frame(maxWidth: .infinity)
    }

    private var composer: some View {
        VStack(spacing: 4) {
            if busy {
                Text("正在发送…").font(.caption2).foregroundStyle(.secondary)
            } else if !ready {
                Text("请在 iPhone 上配置接口").font(.caption2).foregroundStyle(.secondary)
            } else if thread?.pendingMessage != nil {
                VStack(spacing: 2) {
                    Text(chats.errors[id] ?? "消息待确认")
                        .font(.caption2)
                        .foregroundStyle(.red)
                        .lineLimit(2)
                    Button("重试") { Task { await chats.send(conversation, retry: true) } }
                        .font(.caption2)
                }
            }
            HStack(spacing: 4) {
                TextField("说点什么", text: draft)
                    .font(.footnote)
                    .disabled(!ready)
                Button {
                    Task { await chats.send(conversation) }
                } label: {
                    Image(systemName: "paperplane.fill")
                        .font(.footnote)
                }
                .accessibilityLabel("发送")
                .disabled(!ready || busy || thread?.pendingMessage != nil
                          || draft.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(.horizontal, 4)
        .padding(.vertical, 3)
        .background(.regularMaterial)
    }
}
