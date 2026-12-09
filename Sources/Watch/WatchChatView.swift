import SwiftUI

@main
struct FishWatchWatchApp: App {
    var body: some Scene {
        WindowGroup {
            NavigationStack { WatchChatView() }
        }
    }
}

struct WatchChatView: View {
    @State private var savedSelection = WatchSelection.load()
    @State private var threads: [WatchSelection.HistoryKey: Conversation] = [:]
    @State private var sending: Set<WatchSelection.HistoryKey> = []
    @State private var errors: [WatchSelection.HistoryKey: String] = [:]
    @State private var drafts: [WatchSelection.HistoryKey: String] = [:]
    @ObservedObject private var link = PhoneLink.shared

    private var selection: WatchSelection { link.incoming ?? savedSelection }
    private var key: WatchSelection.HistoryKey? { selection.historyKey }
    private var currentThread: Conversation? { key.flatMap { threads[$0] } }
    private var busy: Bool { key.map { sending.contains($0) } ?? false }
    private var errorText: String? { key.flatMap { errors[$0] } }

    var body: some View {
        ScrollViewReader { proxy in
            List {
                if key == nil {
                    Text("请先在 iPhone 上打开已配置接口的对话。").font(.footnote)
                }
                ForEach(currentThread?.timeline ?? []) { message in
                    Text(message.text)
                        .font(.footnote)
                        .foregroundStyle(message.role == .user ? .blue : .primary)
                        .listRowBackground(Color.clear)
                        .id(message.id)
                }
                if busy {
                    Text("她正在打字…").font(.footnote).foregroundStyle(.secondary)
                }
            }
            .onChange(of: currentThread?.timeline.last?.id) { _, id in
                if let id { proxy.scrollTo(id, anchor: .bottom) }
            }
        }
        .navigationTitle(selection.name.isEmpty ? "鱼信" : selection.name)
        .safeAreaInset(edge: .bottom) {
            VStack(spacing: 4) {
                if let errorText {
                    Text(errorText).font(.caption2).foregroundStyle(.red).lineLimit(2)
                }
                if currentThread?.pendingMessage != nil, !busy {
                    Button("重试待确认消息") {
                        guard let key else { return }
                        Task { await send(for: key, retry: true) }
                    }
                        .font(.footnote)
                }
                HStack(spacing: 6) {
                    TextField("说点什么", text: draftBinding(for: key))
                        .textFieldStyle(.plain)
                    Button {
                        guard let key else { return }
                        Task { await send(for: key) }
                    } label: {
                        Image(systemName: "paperplane.fill")
                    }
                    .disabled(key == nil || busy || currentThread?.pendingMessage != nil
                              || (key.flatMap { drafts[$0] } ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .padding(.horizontal, 6)
            .padding(.bottom, 4)
        }
        .onAppear {
            savedSelection = WatchSelection.load()
            link.start()
        }
    }

    private func draftBinding(for key: WatchSelection.HistoryKey?) -> Binding<String> {
        Binding(
            get: { key.flatMap { drafts[$0] } ?? "" },
            set: { if let key { drafts[key] = $0 } }
        )
    }

    @MainActor
    private func send(for key: WatchSelection.HistoryKey, retry: Bool = false) async {
        guard key == self.key, !sending.contains(key) else { return }
        var thread = threads[key] ?? Conversation(name: selection.name)
        let pending: ChatMessage
        if retry {
            guard let existing = thread.pendingMessage else { return }
            pending = existing
        } else {
            guard let staged = thread.stage(drafts[key] ?? "") else { return }
            pending = staged
            drafts[key] = nil
        }
        threads[key] = thread
        errors[key] = nil
        sending.insert(key)
        defer { sending.remove(key) }
        do {
            let reply = try await ChatClient(settings: key.endpoint).send(history: thread.messages, pending: pending)
            if thread.complete(pending.id, reply: reply) { threads[key] = thread }
        } catch {
            errors[key] = error.localizedDescription
        }
    }
}
