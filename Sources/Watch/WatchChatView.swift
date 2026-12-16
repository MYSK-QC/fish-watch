import Foundation
import CoreGraphics
import ImageIO
import PhotosUI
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
    @State private var readingMessage: ChatMessage?
    @State private var photoSelection: PhotosPickerItem?
    @State private var photoDraft: PhotoPickerPayload?
    @State private var checkedPhotoCapability: PhotoCheck?
    @State private var photoAvailability: OutgoingPhotoAvailability?
    @State private var photoCheckAttempt = 0
    @State private var showPhotoStatus = false
    @State private var loadingPhoto = false
    @State private var photoError: String?
    @State private var confirmPhotoDiscard = false
    @FocusState private var inputFocused: Bool
    @Environment(\.scenePhase) private var audioPhase
    let conversation: WatchConversation
    @ObservedObject var chats: WatchChats
    let syncEnabled: Bool

    private var id: UUID { conversation.id }
    private var thread: Conversation? { chats.threads[id] }
    private var busy: Bool { chats.sending.contains(id) }
    private var ready: Bool { conversation.endpoint.requestSettings.isReady }
    private struct PhotoCheck: Equatable {
        let target: EndpointSettings?
        let attempt: Int
    }

    private var photoTarget: EndpointSettings? { syncEnabled && ready ? conversation.endpoint.requestSettings : nil }
    private var photoCheck: PhotoCheck { PhotoCheck(target: photoTarget, attempt: photoCheckAttempt) }
    private var canPickPhoto: Bool {
        photoTarget != nil && checkedPhotoCapability == photoCheck && photoAvailability == .available
    }
    private var canOpenPhotoPicker: Bool { canPickPhoto && thread?.sharedThreadID != nil }

    private var photoStatusText: String {
        guard ready else { return "请先在 iPhone 的鱼信里配置这个会话。" }
        guard syncEnabled else { return "这个会话不走共享记录。请在手表上打开和 iPhone 一样的原会话。" }
        guard checkedPhotoCapability == photoCheck, let photoAvailability else { return "正在确认网关能不能发图。" }
        switch photoAvailability {
        case .available:
            return thread?.sharedThreadID == nil ? "网关支持发图，但手表还没同步到共享会话。请打开 iPhone 上的鱼信，再重试。" : "这个会话可以发图。"
        case .notConfigured: return "当前配置没有可用的共享发图接口。"
        case .notSupported: return "网关没有为这个会话开放发图。"
        case .accessDenied: return "网关拒绝了手表的发图检查。请在 iPhone 核对这个会话的连接，再重试。"
        case .timedOut: return "手表检查发图时等不到网关回执。"
        case .offline: return "手表没有连上发图接口。可以靠近已联网的 iPhone 后重试。"
        case .redirected: return "发图接口要求跳转。为了保护令牌，鱼信没有跟过去。"
        case .incompatible: return "发图接口返回的内容无法识别。"
        case .rateLimited: return "发图检查太频繁，稍后再试。"
        case .serverUnavailable: return "发图接口暂时不可用，文字消息不受影响。"
        }
    }
    private var canCompose: Bool { ready && !busy && !loadingPhoto && thread?.pendingMessage == nil }
    private var photoPreview: CGImage? {
        guard let data = photoDraft?.jpeg,
              let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                       kCGImageSourceThumbnailMaxPixelSize: 100] as CFDictionary
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options)
    }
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
        .confirmationDialog("放弃这张待确认的照片？", isPresented: $confirmPhotoDiscard, titleVisibility: .visible) {
            Button("放弃照片", role: .destructive) {
                chats.discardPendingPhoto(id)
                chats.load(conversation)
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("如果服务器已经收到，不会删除服务器上的消息。")
        }
        .sheet(item: $readingMessage) { message in
            ScrollView {
                Text(message.text)
                    .font(.body)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal)
            }
        }
        .alert("手表发图", isPresented: $showPhotoStatus) {
            if photoTarget != nil {
                Button("重新检查") {
                    PhoneLink.shared.requestSync()
                    photoCheckAttempt &+= 1
                }
            }
            Button("关闭", role: .cancel) {}
        } message: {
            Text(photoStatusText)
        }
        .task(id: photoCheck) { await refreshPhotoCapability() }
        .task(id: photoSelection) {
            if let photoSelection { await preparePhoto(photoSelection) }
        }
        .onChange(of: conversation.endpoint.requestSettings) { _, _ in
            clearPhoto()
        }
    }

    private func bubble(_ message: ChatMessage) -> some View {
        let own = message.role == .user
        let issue = own ? thread?.replyStatusText(for: message.id) : nil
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
                        if let issue { Text(issue).font(.caption2).opacity(0.8) }
                    }
                } else if message.voice?.valid == true {
                    VoiceMessageButton(playback: voicePlayback, message: message, settings: conversation.endpoint.requestSettings)
                } else {
                    VStack(alignment: .leading, spacing: 2) {
                        if let caption = message.outgoingPhotoCaption {
                            Label("图片", systemImage: "photo")
                            if !caption.isEmpty { Text(caption) }
                        } else {
                            Text(message.text)
                                .onTapGesture(count: 2) { readingMessage = message }
                                .accessibilityAction(named: Text("查看全文")) { readingMessage = message }
                        }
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
            if !own { Spacer(minLength: 20) }
        }
        .frame(maxWidth: .infinity)
    }

    private var composer: some View {
        VStack(spacing: 4) {
            if busy && thread?.pendingMessage != nil {
                Text("正在发送…").font(.caption2).foregroundStyle(.secondary)
            } else if !ready {
                Text("请在 iPhone 上配置接口").font(.caption2).foregroundStyle(.secondary)
            } else if thread?.pendingMessage != nil {
                VStack(spacing: 2) {
                    Text(chats.errors[id] ?? "消息待确认")
                        .font(.caption2)
                        .foregroundStyle(.red)
                        .lineLimit(2)
                    HStack {
                        Button("重试") { Task { await chats.send(conversation, sync: syncEnabled, retry: true) } }
                            .font(.caption2)
                        if thread?.pendingMessage?.outgoingPhotoCaption != nil {
                            Button("放弃", role: .destructive) { confirmPhotoDiscard = true }
                                .font(.caption2)
                        }
                    }
                }
            }
            if let error = chats.syncErrors[id] {
                Text(error).font(.caption2).foregroundStyle(.secondary).lineLimit(2)
            }
            if let error = photoError ?? (thread?.pendingMessage == nil ? chats.errors[id] : nil) {
                Text(error).font(.caption2).foregroundStyle(.red).lineLimit(2)
            }
            if loadingPhoto {
                ProgressView("正在读取照片…").font(.caption2)
            } else if let photoPreview {
                HStack(spacing: 4) {
                    Image(decorative: photoPreview, scale: 1)
                        .resizable().scaledToFit().frame(width: 32, height: 26)
                        .accessibilityHidden(true)
                    Text("待发送照片").font(.caption2)
                    Button { clearPhoto() } label: { Image(systemName: "xmark.circle") }
                        .accessibilityLabel("取消照片")
                }
            }
            HStack(spacing: 4) {
                TextField(photoDraft == nil ? "说点什么" : "加说明", text: draft)
                    .font(.footnote)
                    .focused($inputFocused)
                    .submitLabel(.done)
                    .onSubmit { sendDraft() }
                    .accessibilityLabel("键盘输入")
                    .disabled(!canCompose)
                if canOpenPhotoPicker {
                    PhotosPicker(selection: $photoSelection, matching: .images, preferredItemEncoding: .current) {
                        Image(systemName: "photo")
                    }
                    .accessibilityLabel("选择照片")
                    .disabled(!canCompose)
                } else if ready {
                    Button { showPhotoStatus = true } label: {
                        Image(systemName: "info.circle").font(.footnote)
                    }
                    .accessibilityLabel("查看发图状态")
                }
                Button { sendDraft() } label: {
                    Image(systemName: "paperplane.fill").font(.footnote)
                }
                .accessibilityLabel("发送")
                .disabled(!canCompose || (photoDraft == nil
                          && draft.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty))
            }
        }
        .padding(.horizontal, 4)
        .padding(.vertical, 3)
        .background(.regularMaterial)
    }

    private func refreshPhotoCapability() async {
        let check = photoCheck
        guard let target = check.target else { return }
        let client = ChatClient(settings: target)
        var result = await client.checkOutgoingPhotoAvailability()
        guard !Task.isCancelled, check == photoCheck else { return }

        // Retry only transient failures and only once per check. Never retry a denial automatically.
        if result.isTemporary {
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
            guard !Task.isCancelled, check == photoCheck else { return }
            result = await client.checkOutgoingPhotoAvailability()
        }

        guard !Task.isCancelled, check == photoCheck else { return }
        photoAvailability = result
        checkedPhotoCapability = check
    }

    private func sendDraft() {
        guard canCompose else { return }
        let bytes = photoDraft?.jpeg
        if bytes != nil && !canOpenPhotoPicker {
            photoError = "当前会话未确认可以发图。"
            return
        }
        inputFocused = false
        photoError = nil
        if bytes != nil { clearPhoto() }
        Task { await chats.send(conversation, sync: syncEnabled, photo: bytes) }
    }

    private func clearPhoto() {
        photoSelection = nil
        photoDraft = nil
        loadingPhoto = false
    }

    private func preparePhoto(_ selection: PhotosPickerItem) async {
        guard canOpenPhotoPicker, let target = photoTarget else { clearPhoto(); return }
        loadingPhoto = true
        photoDraft = nil
        photoError = nil
        let result: Result<PhotoPickerPayload?, Error>
        do { result = .success(try await selection.loadTransferable(type: PhotoPickerPayload.self)) }
        catch { result = .failure(error) }
        guard !Task.isCancelled, target == photoTarget, selection == photoSelection else { return }
        loadingPhoto = false
        switch result {
        case .success(.some(let prepared)): photoDraft = prepared
        case .success(.none): photoError = "无法读取这张照片。"
        case .failure(let error): photoError = (error as? ChatError)?.errorDescription ?? "无法读取这张照片。"
        }
        photoSelection = nil
    }
}
