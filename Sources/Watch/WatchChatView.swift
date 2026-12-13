import Foundation
import ImageIO
import PhotosUI
import UniformTypeIdentifiers
import SwiftUI

@main
struct FishWatchWatchApp: App {
    @WKApplicationDelegateAdaptor(FishPushDelegate.self) private var pushDelegate
    var body: some Scene {
        WindowGroup { WatchConversationList() }
    }
}

@MainActor
private struct WatchConversationList: View {
    @ObservedObject private var link = PhoneLink.shared
    @ObservedObject private var push = PushLink.shared
    @State private var showPush = false
    @StateObject private var chats = WatchChats()
    @State private var path: [UUID] = []
    @State private var notificationRefresh: UInt = 0
    @Environment(\.scenePhase) private var scenePhase

    private struct InboxRefresh: Equatable {
        let active: Bool
        let routes: [WatchSelection]
        let notificationRefresh: UInt
        let awaitingReply: Bool
    }

    private var awaitingReply: Bool {
        link.conversations.contains { chats.threads[$0.id]?.isAwaitingReply == true && isSyncTarget($0) }
    }

    private struct PushRouteTask: Equatable {
        let ready: Bool
        let destination: PushDestination?
        let routes: [PushNavigationPolicy.Route]
    }

    private var readyForPush: Bool { scenePhase == .active && !showPush }

    private var pushRoutes: [PushNavigationPolicy.Route] {
        link.conversations.compactMap { conversation in
            guard let id = chats.pushThreadID(for: conversation) else { return nil }
            return .init(conversationID: conversation.id,
                         destination: PushDestination(threadID: id, model: conversation.endpoint.model))
        }
    }

    private func isSyncTarget(_ convo: WatchConversation) -> Bool {
        guard let key = ChatClient(settings: convo.endpoint.requestSettings).inboxRouteKey else { return false }
        return link.conversations.first { ChatClient(settings: $0.endpoint.requestSettings).inboxRouteKey == key }?.id == convo.id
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
                    WatchChatView(conversation: conversation, chats: chats, syncEnabled: isSyncTarget(conversation))
                }
            }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button { showPush = true } label: { Image(systemName: "bell") }
                        .accessibilityLabel("消息通知")
                }
            }
            .alert("消息通知", isPresented: $showPush) {
                Button("连接手表推送") { push.enable() }
                Button("关闭", role: .cancel) {}
            } message: { Text(push.status) }
        }
        .onAppear { link.start(); link.requestSync() }
        .onChange(of: push.destination) { _, destination in
            if destination != nil && scenePhase == .active { notificationRefresh &+= 1 }
        }
        .task(id: PushRouteTask(ready: readyForPush, destination: push.destination, routes: pushRoutes)) { @MainActor in
            guard readyForPush, let destination = push.destination else { return }
            // Let the system finish restoring the scene before changing the stack.
            await Task.yield()
            guard !Task.isCancelled, push.destination == destination,
                  let id = PushNavigationPolicy.target(for: destination, routes: pushRoutes, ready: readyForPush) else { return }
            push.destination = nil
            if path != [id] { path = [id] }
        }
        .onChange(of: scenePhase, initial: true) { _, phase in
            push.setSceneActive(phase == .active)
        }
        .task(id: InboxRefresh(active: scenePhase == .active, routes: link.conversations.map {
            WatchSelection(conversationID: $0.id, name: $0.name, endpoint: $0.endpoint.requestSettings)
        }, notificationRefresh: notificationRefresh, awaitingReply: awaitingReply)) {
            guard scenePhase == .active else { return }
            guard link.conversations.contains(where: {
                ChatClient(settings: $0.endpoint.requestSettings).inboxRouteKey != nil
            }) else { return }
            while !Task.isCancelled {
                await chats.refreshInbox(link.conversations) { target in
                    link.conversations.contains { $0.id == target.id && $0.endpoint == target.endpoint }
                }
                let targets = link.conversations.filter {
                    chats.threads[$0.id]?.sharedThreadID != nil && isSyncTarget($0)
                }
                await push.sync(targets.map { $0.endpoint.requestSettings })
                do { try await Task.sleep(for: .seconds(awaitingReply ? 4 : 25)) } catch { return }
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
    @StateObject private var voicePlayback = VoicePlayback()
    @State private var photo: PhotosPickerItem?
    @State private var sendingPhoto = false
    @State private var photoError: String?
    @FocusState private var inputFocused: Bool
    @State private var fullScreenMessage: ChatMessage?
    @Environment(\.scenePhase) private var audioPhase
    let conversation: WatchConversation
    @ObservedObject var chats: WatchChats
    let syncEnabled: Bool

    private var id: UUID { conversation.id }
    private var thread: Conversation? { chats.threads[id] }
    private var busy: Bool { chats.sending.contains(id) }
    private var ready: Bool { conversation.endpoint.requestSettings.isReady }
    private var canCompose: Bool { ready && !busy && !sendingPhoto && thread?.pendingMessage == nil }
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
        .onDisappear { voicePlayback.stop() }
        .onChange(of: audioPhase) { _, phase in
            if phase == .background { voicePlayback.stop() }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            composer
        }
        .fullScreenCover(item: $fullScreenMessage) { message in
            VStack {
                ScrollView {
                    Text(message.text)
                        .font(.title3)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal)
                }
                Button("关闭") { fullScreenMessage = nil }
            }
        }
    }

    private func bubble(_ message: ChatMessage) -> some View {
        let own = message.role == .user
        let issue = thread?.replyIssue(for: message.id)
        return HStack(spacing: 0) {
            if own { Spacer(minLength: 20) }
            Group {
                if let image = message.image, image.valid {
                    VStack(alignment: .leading, spacing: 4) {
                        FishImageBubble(message: message, image: image, settings: conversation.endpoint.requestSettings)
                            .id(conversation.endpoint.requestSettings)
                        if !message.text.isEmpty && message.text != "[图片]" {
                            Text(message.text).font(.caption2)
                        }
                    }
                } else if message.voice?.valid == true {
                    VoiceMessageButton(playback: voicePlayback, message: message, settings: conversation.endpoint.requestSettings)
                } else {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(message.text)
                        if let issue { Text(issue).font(.caption2).opacity(0.8) }
                    }
                }
            }
                .font(.system(size: 13))
                .foregroundStyle(own ? Color.white : Color.primary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(own ? Color.blue : Color.gray.opacity(0.3), in: RoundedRectangle(cornerRadius: 10))
                .onTapGesture(count: 2) { fullScreenMessage = message }
            if !own { Spacer(minLength: 20) }
        }
        .frame(maxWidth: .infinity)
    }

    private var composer: some View {
        VStack(spacing: 4) {
            if sendingPhoto {
                Text("发图中…").font(.caption2).foregroundStyle(.secondary)
            } else if busy && thread?.pendingMessage != nil {
                Text("正在发送…").font(.caption2).foregroundStyle(.secondary)
            } else if !ready {
                Text("请在 iPhone 上配置接口").font(.caption2).foregroundStyle(.secondary)
            } else if thread?.pendingMessage != nil {
                VStack(spacing: 2) {
                    Text(chats.errors[id] ?? "消息待确认")
                        .font(.caption2)
                        .foregroundStyle(.red)
                        .lineLimit(2)
                    Button("重试") { Task { await chats.send(conversation, sync: syncEnabled, retry: true) } }
                        .font(.caption2)
                }
            }
            if let error = chats.syncErrors[id] {
                Text(error).font(.caption2).foregroundStyle(.secondary).lineLimit(2)
            }
            if let photoError {
                Text(photoError).font(.caption2).foregroundStyle(.red).lineLimit(2)
            }
            HStack(spacing: 8) {
                Button {
                    inputFocused = true
                } label: {
                    inputIcon("keyboard")
                }
                .buttonStyle(.plain)
                .accessibilityLabel("输入消息")
                .background {
                    TextField("说点什么", text: draft)
                        .focused($inputFocused)
                        .submitLabel(.done)
                        .onSubmit {
                            inputFocused = false
                            guard canCompose,
                                  !draft.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
                            Task { await chats.send(conversation, sync: syncEnabled) }
                        }
                        .frame(width: 0, height: 0)
                        .clipped()
                        .accessibilityHidden(true)
                }
                PhotosPicker(selection: $photo, matching: .images) {
                    inputIcon("photo")
                }
                .buttonStyle(.plain)
                .accessibilityLabel("发送照片")
                .disabled(!syncEnabled)
                .onChange(of: photo) { _, item in
                    guard let item, canCompose else { return }
                    sendingPhoto = true
                    photoError = nil
                    Task { await sendPhoto(item) }
                }
            }
            .disabled(!canCompose)
        }
        .padding(.horizontal, 4)
        .padding(.vertical, 3)
        .background(.regularMaterial)
    }

    private func inputIcon(_ name: String) -> some View {
        Image(systemName: name)
            .font(.system(size: 22))
            .foregroundStyle(Color.accentColor)
            .frame(width: 44, height: 44)
            .background(Color.accentColor.opacity(0.15), in: Circle())
    }

    private func sendPhoto(_ item: PhotosPickerItem) async {
        defer {
            photo = nil
            sendingPhoto = false
        }
        do {
            guard let data = try await item.loadTransferable(type: Data.self) else {
                throw ChatError(message: "无法读取照片")
            }
            let jpeg = try await Self.prepareJPEG(data)
            try await ChatClient(settings: conversation.endpoint.requestSettings).sendImage(jpeg, caption: "")
        } catch {
            photoError = (error as? ChatError)?.errorDescription ?? "发图失败，请重试"
            return
        }
        await chats.refreshInbox([conversation]) { target in
            PhoneLink.shared.conversations.contains { $0.id == target.id && $0.endpoint == target.endpoint }
        }
    }

    nonisolated private static func prepareJPEG(_ data: Data) async throws -> Data {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 1024
        ]
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            throw ChatError(message: "无法读取照片")
        }
        for quality in [0.85, 0.7, 0.55, 0.4, 0.25, 0.1] {
            let output = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(output, UTType.jpeg.identifier as CFString, 1, nil) else {
                break
            }
            CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
            guard CGImageDestinationFinalize(destination) else { break }
            if output.length <= 600 * 1024 { return output as Data }
        }
        throw ChatError(message: "照片压缩失败，请换一张")
    }
}
