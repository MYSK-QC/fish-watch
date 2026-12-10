import SwiftUI

@main
struct FishWatchApp: App {
    var body: some Scene {
        WindowGroup {
            ConversationListView()
        }
    }
}

struct ConversationListView: View {
    @State private var conversations: [Conversation] = ConvoStore.seedIfNeeded() 
    @Environment(\.scenePhase) private var scenePhase
    @State private var sendingIDs: Set<UUID> = []

    var body: some View {
        NavigationStack {
            List {
                ForEach(conversations) { convo in
                    NavigationLink(value: convo.id) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(convo.name).font(.headline)
                            Text(convo.subtitle)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                }
                .onDelete { indexSet in
                    conversations.remove(atOffsets: indexSet)
                    save()
                    if let selectedID = WatchSelection.load().conversationID,
                       !conversations.contains(where: { $0.id == selectedID }) {
                        PhoneLink.shared.publish(.none)
                    }
                }
            }
            .refreshable {
                conversations = ConvoStore.load()
                PhoneLink.shared.flushConversations()
            }
            .navigationTitle("鱼信")
            .navigationDestination(for: UUID.self) { id in
                if let snapshot = conversations.first(where: { $0.id == id }) {
                    ChatView(convo: binding(for: snapshot), sendingIDs: $sendingIDs)
                }
            }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        conversations.append(Conversation(name: "新对话"))
                        save()
                    } label: {
                        Image(systemName: "plus")
                    }
                }
            }
            .onAppear { PhoneLink.shared.start() }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active { PhoneLink.shared.flushConversations() }
            }
        }
    }

    private func binding(for snapshot: Conversation) -> Binding<Conversation> {
        Binding(
            get: { conversations.first(where: { $0.id == snapshot.id }) ?? snapshot },
            set: { updated in
                guard updated.id == snapshot.id,
                      let index = conversations.firstIndex(where: { $0.id == snapshot.id }) else { return }
                conversations[index] = updated
                save()
            }
        )
    }

    private func save() { ConvoStore.save(conversations) }
}

struct ChatView: View {
    @Binding var convo: Conversation
    @State private var draft = ""
    @Binding var sendingIDs: Set<UUID>
    @State private var confirmDiscard = false
    private var busy: Bool { sendingIDs.contains(convo.id) }
    @State private var errorText: String?
    @State private var showSettings = false
    @FocusState private var inputFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        ForEach(convo.timeline) { message in
                            bubble(message).id(message.id)
                        }
                        if busy { Text("她正在打字…").font(.footnote).foregroundStyle(.secondary) }
                    }
                    .padding()
                }
                .scrollDismissesKeyboard(.interactively)
                .onTapGesture { inputFocused = false }
                .onChange(of: convo.timeline.last?.id) { _, _ in
                    if let last = convo.timeline.last {
                        withAnimation { proxy.scrollTo(last.id, anchor: .bottom) }
                    }
                }
            }
            if let errorText {
                Text(errorText).font(.footnote).foregroundStyle(.red).padding(.horizontal)
            }
            if convo.pendingMessage != nil, !busy {
                HStack {
                    Text("消息待确认").font(.footnote)
                    Button("重试") { Task { await send(retry: true) } }
                    Button("从本机放弃", role: .destructive) { confirmDiscard = true }
                }
                .padding(.horizontal)
            }
            HStack(spacing: 8) {
                TextField("说点什么…", text: $draft, axis: .vertical)
                    .textFieldStyle(.roundedBorder)
                    .lineLimit(1...4)
                    .focused($inputFocused)
                Button {
                    inputFocused = false
                    Task { await send() }
                } label: {
                    Image(systemName: "paperplane.fill")
                }
                .disabled(busy || convo.pendingMessage != nil || !convo.endpoint.requestSettings.isReady
                          || draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .padding()
        }
        .navigationTitle(convo.name)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("设置") { showSettings = true }
            }
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button("完成") { inputFocused = false }
            }
        }
        .sheet(isPresented: $showSettings) {
            NavigationStack { ConversationSettingsView(convo: $convo) }
        }
        .onAppear { publishToWatch() }
        .onChange(of: WatchSelection(convo)) { _, _ in publishToWatch() }
        .confirmationDialog("放弃本机待确认消息？", isPresented: $confirmDiscard, titleVisibility: .visible) {
            Button("放弃", role: .destructive) {
                guard !busy else { return }
                convo.pendingMessage = nil
                errorText = nil
            }
        } message: {
            Text("服务端可能已经收到了这条消息。建议先重试，避免重复发送。")
        }
    }

    private func bubble(_ message: ChatMessage) -> some View {
        HStack {
            if message.role == .user { Spacer(minLength: 40) }
            Text(message.text)
                .padding(10)
                .background(message.role == .user ? Color.accentColor.opacity(0.85) : Color(.secondarySystemBackground))
                .foregroundStyle(message.role == .user ? .white : .primary)
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            if message.role == .assistant { Spacer(minLength: 40) }
        }
    }

    @MainActor
    private func publishToWatch() {
        PhoneLink.shared.publish(WatchSelection(convo))
    }

    @MainActor
    private func send(retry: Bool = false) async {
        let conversationID = convo.id
        let settings = convo.endpoint.requestSettings
        guard settings.isReady, !sendingIDs.contains(conversationID) else { return }
        let pending: ChatMessage
        if retry {
            guard let existing = convo.pendingMessage else { return }
            pending = existing
        } else {
            guard let staged = convo.stage(draft) else { return }
            pending = staged
            draft = ""
        }
        errorText = nil
        let history = convo.messages
        sendingIDs.insert(conversationID)
        defer { sendingIDs.remove(conversationID) }
        do {
            let reply = try await ChatClient(settings: settings).send(history: history, pending: pending)
            guard convo.id == conversationID, convo.endpoint.requestSettings == settings else { return }
            convo.complete(pending.id, reply: reply)
        } catch {
            errorText = error.localizedDescription
        }
    }
}

struct ConversationSettingsView: View {
    @Binding var convo: Conversation
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var base = ""
    @State private var token = ""
    @State private var model = ""

    var body: some View {
        Form {
            Section("名称") {
                TextField("比如 溯 / 阿壳", text: $name)
            }
            Section("接口") {
                TextField("https://…/v1", text: $base)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                SecureField("令牌", text: $token)
                TextField("模型名（su / ake）", text: $model)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            }
            .disabled(!convo.canChangeEndpoint)
            Section {
                Button("保存并返回") {
                    convo.name = name.isEmpty ? convo.name : name
                    if convo.canChangeEndpoint {
                        convo.endpoint.baseURL = base.trimmingCharacters(in: .whitespacesAndNewlines)
                        convo.endpoint.token = token
                        let trimmedModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !trimmedModel.isEmpty { convo.endpoint.model = trimmedModel }
                    }
                    dismiss()
                }
                Text(convo.canChangeEndpoint
                     ? "每个对话可以填不同的地址和模型；地址填到 /v1 为止。"
                     : "已有聊天记录或待确认消息。更换接口、令牌或模型时，请返回列表新建对话。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .navigationTitle("对话设置")
        .onAppear {
            name = convo.name
            base = convo.endpoint.baseURL
            token = convo.endpoint.token
            model = convo.endpoint.model
        }
    }
}
