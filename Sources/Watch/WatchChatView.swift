import SwiftUI

@main
struct FishWatchWatchApp: App {
    var body: some Scene {
        WindowGroup {
            WatchChatView()
        }
    }
}

struct WatchChatView: View {
    @State private var settings = EndpointSettings.load(from: .standard)
    @State private var messages: [ChatMessage] = []
    @State private var draft = ""
    @State private var busy = false
    @State private var errorText: String?
    @ObservedObject private var link = PhoneLink.shared

    var body: some View {
        ScrollViewReader { proxy in
            List {
                ForEach(messages) { message in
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
            .onChange(of: messages.count) { _, _ in
                if let last = messages.last { proxy.scrollTo(last.id, anchor: .bottom) }
            }
        }
        .safeAreaInset(edge: .bottom) {
            VStack(spacing: 4) {
                if let errorText {
                    Text(errorText).font(.caption2).foregroundStyle(.red).lineLimit(2)
                }
                HStack(spacing: 6) {
                    TextField("说点什么", text: $draft)
                        .textFieldStyle(.plain)
                    Button {
                        Task { await send() }
                    } label: {
                        Image(systemName: "paperplane.fill")
                    }
                    .disabled(busy || draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .padding(.horizontal, 6)
            .padding(.bottom, 4)
        }
        .onAppear {
            PhoneLink.shared.start()
            if settings.baseURL.isEmpty, let shared = link.incoming {
                settings = shared
                shared.save(to: .standard)
            }
        }
        .onChange(of: link.incoming) { _, value in
            if let value { settings = value; value.save(to: .standard) }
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
