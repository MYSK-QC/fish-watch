import SwiftUI

@main
struct FishWatchApp: App {
    var body: some Scene {
        WindowGroup {
            ContentView()
        }
    }
}

struct ContentView: View {
    @State private var settings = EndpointSettings.load(from: .standard)
    @State private var messages: [ChatMessage] = []
    @State private var draft = ""
    @State private var busy = false
    @State private var errorText: String?
    @State private var showSettings = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 8) {
                            ForEach(messages) { message in
                                bubble(message).id(message.id)
                            }
                            if busy { Text("她正在打字…").font(.footnote).foregroundStyle(.secondary) }
                        }
                        .padding()
                    }
                    .onChange(of: messages.count) { _, _ in
                        if let last = messages.last { withAnimation { proxy.scrollTo(last.id, anchor: .bottom) } }
                    }
                }
                if let errorText {
                    Text(errorText).font(.footnote).foregroundStyle(.red).padding(.horizontal)
                }
                HStack(spacing: 8) {
                    TextField("说点什么…", text: $draft, axis: .vertical)
                        .textFieldStyle(.roundedBorder)
                        .lineLimit(1...4)
                    Button {
                        Task { await send() }
                    } label: {
                        Image(systemName: "paperplane.fill")
                    }
                    .disabled(busy || draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                .padding()
            }
            .navigationTitle(settings.model)
            .toolbar {
                Button("设置") { showSettings = true }
            }
            .sheet(isPresented: $showSettings) {
                NavigationStack { SettingsView(settings: $settings) }
            }
            .onChange(of: settings) { _, value in
                value.save(to: .standard)
                PhoneLink.shared.publish(value)
            }
            .onAppear {
                PhoneLink.shared.start()
            }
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
        messages.append(ChatMessage(role: .user, text: text))
        busy = true
        defer { busy = false }
        do {
            let reply = try await ChatClient(settings: settings).send(messages)
            messages.append(ChatMessage(role: .assistant, text: reply))
        } catch {
            errorText = error.localizedDescription
        }
    }
}

struct SettingsView: View {
    @Binding var settings: EndpointSettings
    @Environment(\.dismiss) private var dismiss
    @State private var base = ""
    @State private var token = ""
    @State private var model = ""

    var body: some View {
        Form {
            Section("接口") {
                TextField("https://…/v1", text: $base)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                SecureField("令牌（可留空）", text: $token)
                TextField("模型名（su / ake）", text: $model)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            }
            Section {
                Button("保存并返回") {
                    settings = EndpointSettings(baseURL: base.trimmingCharacters(in: .whitespaces), token: token, model: model.isEmpty ? "ake" : model)
                    dismiss()
                }
                Text("地址填到 /v1 为止，模型名决定找哪条鱼。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .navigationTitle("设置")
        .toolbar {
            Button("保存") {
                settings = EndpointSettings(baseURL: base.trimmingCharacters(in: .whitespaces), token: token, model: model.isEmpty ? "ake" : model)
                dismiss()
            }
        }
        .onAppear {
            base = settings.baseURL
            token = settings.token
            model = settings.model
        }
    }
}

