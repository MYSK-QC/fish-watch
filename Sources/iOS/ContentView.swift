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

    var body: some View {
        NavigationStack {
            List {
                ForEach($conversations) { $convo in
                    NavigationLink {
                        ChatView(convo: $convo)
                    } label: {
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
                }
            }
            .navigationTitle("鱼信")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        conversations.append(Conversation(name: "新对话"))
                    } label: {
                        Image(systemName: "plus")
                    }
                }
            }
            .onChange(of: conversations) { _, value in
                ConvoStore.save(value)
            }
            .onAppear {
                PhoneLink.shared.start()
                publishToWatch()
            }
            .onChange(of: conversations.count) { _, _ in
                publishToWatch()
            }
        }
    }
    private func publishToWatch() {
        guard let first = conversations.first else { return }
        var endpoint = EndpointSettings()
        endpoint.baseURL = first.endpoint.baseURL
        endpoint.token = first.endpoint.token
        endpoint.model = first.endpoint.model
        endpoint.save(to: .standard)
        PhoneLink.shared.publish(endpoint)
    }
}

struct ChatView: View {
    @Binding var convo: Conversation
    @State private var draft = ""
    @State private var busy = false
    @State private var errorText: String?
    @State private var showSettings = false
    @FocusState private var inputFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        ForEach(convo.messages) { message in
                            bubble(message).id(message.id)
                        }
                        if busy { Text("她正在打字…").font(.footnote).foregroundStyle(.secondary) }
                    }
                    .padding()
                }
                .scrollDismissesKeyboard(.interactively)
                .onTapGesture { inputFocused = false }
                .onChange(of: convo.messages.count) { _, _ in
                    if let last = convo.messages.last {
                        withAnimation { proxy.scrollTo(last.id, anchor: .bottom) }
                    }
                }
            }
            if let errorText {
                Text(errorText).font(.footnote).foregroundStyle(.red).padding(.horizontal)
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
                .disabled(busy || draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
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

    private func send() async {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        draft = ""
        errorText = nil
        convo.messages.append(ChatMessage(role: .user, text: text))
        busy = true
        defer { busy = false }
        do {
            var endpoint = EndpointSettings()
            endpoint.baseURL = convo.endpoint.baseURL
            endpoint.token = convo.endpoint.token
            endpoint.model = convo.endpoint.model
            let reply = try await ChatClient(settings: endpoint).send(convo.messages)
            convo.messages.append(ChatMessage(role: .assistant, text: reply))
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
            Section {
                Button("保存并返回") {
                    convo.name = name.isEmpty ? convo.name : name
                    convo.endpoint.baseURL = base.trimmingCharacters(in: .whitespaces)
                    convo.endpoint.token = token
                    convo.endpoint.model = model.isEmpty ? convo.endpoint.model : model
                    dismiss()
                }
                Text("每个对话可以填不同的地址和模型；地址填到 /v1 为止。")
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
