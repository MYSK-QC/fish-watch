import PhotosUI
import SwiftUI
import UIKit

@main
struct FishWatchApp: App {
    @UIApplicationDelegateAdaptor(FishPushDelegate.self) private var pushDelegate
    var body: some Scene {
        WindowGroup {
            ConversationListView()
        }
    }
}

@MainActor
struct ConversationListView: View {
    @ObservedObject private var push = PushLink.shared
    @State private var path: [UUID] = []
    @State private var showPush = false
    @State private var notificationRefresh: UInt = 0
    @State private var conversations: [Conversation] = ConvoStore.seedIfNeeded() 
    @Environment(\.scenePhase) private var scenePhase
    @State private var sendingIDs: Set<UUID> = []
    @State private var syncErrors: [UUID: String] = [:]

    private struct SyncTask: Equatable {
        let active: Bool
        let selections: [WatchSelection]
        let notificationRefresh: UInt
        let awaitingReply: Bool
    }

    private var awaitingReply: Bool { conversations.contains { $0.isAwaitingReply && isSyncTarget($0) } }

    private struct PushRoute: Equatable {
        let id: UUID
        let destination: PushDestination

        init?(_ convo: Conversation) {
            guard let threadID = convo.sharedThreadID else { return nil }
            id = convo.id
            destination = PushDestination(threadID: threadID, model: convo.endpoint.model)
        }
    }

    private struct PushRouteTask: Equatable {
        let active: Bool
        let destination: PushDestination?
        let routes: [PushRoute]
    }

    private func isSyncTarget(_ convo: Conversation) -> Bool {
        guard let key = ChatClient(settings: convo.endpoint.requestSettings).inboxRouteKey else { return false }
        return conversations.first { ChatClient(settings: $0.endpoint.requestSettings).inboxRouteKey == key }?.id == convo.id
    }

    var body: some View {
        NavigationStack(path: $path) {
            List {
                ForEach(conversations) { convo in
                    NavigationLink(value: convo.id) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(convo.name).font(.headline)
                            Text(syncErrors[convo.id] ?? convo.subtitle)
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
                await refreshMessages()
                PhoneLink.shared.flushConversations()
            }
            .navigationTitle("鱼信")
            .navigationDestination(for: UUID.self) { id in
                if let snapshot = conversations.first(where: { $0.id == id }) {
                    ChatView(convo: binding(for: snapshot), sendingIDs: $sendingIDs, syncEnabled: isSyncTarget(snapshot))
                }
            }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button { showPush = true } label: { Image(systemName: "bell") }
                        .accessibilityLabel("消息通知")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        let base = GatewayTransition.configured?.destination ?? ""
                        conversations.append(Conversation(name: "新对话", endpoint: ConvoEndpoint(baseURL: base)))
                        save()
                    } label: {
                        Image(systemName: "plus")
                    }
                }
            }
            .alert("消息通知", isPresented: $showPush) {
                Button("连接系统通知") { push.enable() }
                Button("关闭", role: .cancel) {}
            } message: {
                Text(push.status)
            }
            .task(id: PushRouteTask(active: scenePhase == .active, destination: push.destination,
                                    routes: conversations.compactMap(PushRoute.init))) { @MainActor in
                guard scenePhase == .active, let destination = push.destination else { return }
                await Task.yield()
                guard !Task.isCancelled, scenePhase == .active, push.destination == destination else { return }
                openPushedConversation(destination)
            }
            .task(id: SyncTask(active: scenePhase == .active, selections: conversations.map(WatchSelection.init),
                               notificationRefresh: notificationRefresh, awaitingReply: awaitingReply)) {
                guard scenePhase == .active else { return }
                while !Task.isCancelled {
                    await refreshMessages()
                    let activeRoutes = conversations.filter { $0.sharedThreadID != nil && isSyncTarget($0) }
                    await push.sync(activeRoutes.map { $0.endpoint.requestSettings })
                    do { try await Task.sleep(for: .seconds(awaitingReply ? 4 : 25)) } catch { return }
                }
            }
            .onAppear {
                PhoneLink.shared.start()
                let pendingPhotoIDs = Set(conversations.compactMap { conversation -> UUID? in
                    guard let pending = conversation.pendingMessage, pending.outgoingPhotoCaption != nil else { return nil }
                    return pending.id
                })
                PhotoOutbox.local.prune(keeping: pendingPhotoIDs)
            }
            .onChange(of: scenePhase, initial: true) { _, phase in
                push.setSceneActive(phase == .active)
                if phase == .active { PhoneLink.shared.flushConversations() }
            }
        }
    }

    private func openPushedConversation(_ destination: PushDestination) {
        guard let target = conversations.compactMap(PushRoute.init).first(where: { $0.destination == destination }) else { return }
        push.destination = nil
        if path != [target.id] { path = [target.id] }
        notificationRefresh &+= 1
    }

    private func refreshMessages() async {
        let targets = conversations.filter(isSyncTarget)
        for target in targets {
            let client = ChatClient(settings: target.endpoint.requestSettings)
            var targetThread = target.sharedThreadID
            var cursor = target.historyCursor ?? 0
            do {
                for _ in 0..<5 {
                    guard !Task.isCancelled else { return }
                    let page = try await client.fetchHistory(after: cursor, threadID: targetThread,
                                                              awaiting: target.awaitingReplyIDs ?? [])
                    let legacy = page == nil && targetThread == nil
                        ? try await client.fetchInbox(after: target.inboxCursor ?? 0) : []
                    guard !Task.isCancelled, let index = conversations.firstIndex(where: {
                        $0.id == target.id && $0.endpoint == target.endpoint && isSyncTarget($0)
                    }) else { break }
                    let previous = conversations[index]
                    var next = previous
                    if let page { next.mergeHistory(page) } else if legacy.count > 0 { next.mergeInbox(legacy) }
                    if next != previous { conversations[index] = next; save() }
                    syncErrors[target.id] = nil
                    guard page?.hasMore == true, let nextCursor = next.historyCursor, nextCursor > cursor else { break }
                    cursor = nextCursor
                    targetThread = next.sharedThreadID
                }
            } catch {
                if !Task.isCancelled && conversations.contains(where: { $0.id == target.id && $0.endpoint == target.endpoint }) {
                    syncErrors[target.id] = error.localizedDescription
                }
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

@MainActor
struct ChatView: View {
    @StateObject private var voicePlayback = VoicePlayback()
    @Environment(\.scenePhase) private var audioPhase
    @Binding var convo: Conversation
    @State private var draft = ""
    @State private var photoSelection: PhotosPickerItem?
    @State private var photoDraft: PhotoPickerPayload?
    @State private var photoEnabledFor: EndpointSettings?
    @State private var loadingPhoto = false
    @Binding var sendingIDs: Set<UUID>
    let syncEnabled: Bool
    @State private var confirmDiscard = false
    private var busy: Bool { sendingIDs.contains(convo.id) }
    @State private var errorText: String?
    @State private var showSettings = false
    @State private var expandedTimes: Set<UUID> = []
    @State private var expandedMessages: Set<UUID> = []
    @FocusState private var inputFocused: Bool

    private static let shortTimeFormatter = makeTimeFormatter("HH:mm")
    private static let fullTimeFormatter = makeTimeFormatter("yyyy-MM-dd HH:mm")

    private static func makeTimeFormatter(_ format: String) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = .autoupdatingCurrent
        formatter.timeZone = .autoupdatingCurrent
        formatter.dateFormat = format
        return formatter
    }

    private var photoTarget: EndpointSettings? {
        syncEnabled ? convo.endpoint.requestSettings : nil
    }

    private var canChoosePhoto: Bool {
        guard let target = photoTarget else { return false }
        return photoEnabledFor == target
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        ForEach(convo.timeline) { message in
                            bubble(message).id(message.id)
                        }
                        if busy && convo.pendingMessage != nil {
                            Text("发送中…").font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                    .padding()
                }
                .scrollDismissesKeyboard(.interactively)
                .onTapGesture { inputFocused = false }
                .onChange(of: convo.timeline.last?.id, initial: true) { _, _ in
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
            composer
        }
        .task(id: photoTarget) { await checkPhotoCapability() }
        .task(id: photoSelection) {
            if let selection = photoSelection { await loadPhoto(selection) }
        }
        .onChange(of: convo.endpoint.requestSettings) { _, _ in
            clearPhotoDraft()
        }
        .navigationTitle(convo.name)
        .onDisappear { voicePlayback.stop() }
        .onChange(of: audioPhase) { _, phase in
            if phase == .background { voicePlayback.stop() }
        }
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
                let discarded = convo.pendingMessage
                convo.pendingMessage = nil
                if let discarded, discarded.outgoingPhotoCaption != nil {
                    PhotoOutbox.local.remove(discarded.id)
                }
                errorText = nil
            }
        } message: {
            Text("服务端可能已经收到了这条消息。建议先重试，避免重复发送。")
        }
    }

    private var composer: some View {
        VStack(alignment: .leading, spacing: 8) {
            if loadingPhoto {
                ProgressView("正在读取照片…").font(.footnote)
            } else if let photoDraft, let preview = UIImage(data: photoDraft.jpeg) {
                HStack(spacing: 8) {
                    Image(uiImage: preview)
                        .resizable().scaledToFit()
                        .frame(width: 62, height: 54)
                        .accessibilityHidden(true)
                    Text("待发送照片").font(.footnote)
                    Button { clearPhotoDraft() } label: { Image(systemName: "xmark.circle.fill") }
                        .accessibilityLabel("移除待发送照片")
                }
            }
            HStack(spacing: 8) {
                if canChoosePhoto {
                    PhotosPicker(selection: $photoSelection, matching: .images, preferredItemEncoding: .current) {
                        Image(systemName: "photo")
                    }
                    .accessibilityLabel("选择一张照片")
                    .disabled(busy || loadingPhoto || convo.pendingMessage != nil)
                }
                TextField(photoDraft == nil ? "说点什么…" : "添加说明（可选）", text: $draft, axis: .vertical)
                    .textFieldStyle(.roundedBorder)
                    .lineLimit(1...4)
                    .focused($inputFocused)
                Button {
                    inputFocused = false
                    Task { await send() }
                } label: {
                    Image(systemName: "paperplane.fill")
                }
                .accessibilityLabel("发送")
                .disabled(busy || loadingPhoto || convo.pendingMessage != nil || !convo.endpoint.requestSettings.isReady
                          || (photoDraft == nil && draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty))
            }
        }
        .padding()
    }

    private func clearPhotoDraft() {
        photoSelection = nil
        photoDraft = nil
        loadingPhoto = false
    }

    private func checkPhotoCapability() async {
        guard let target = photoTarget else { photoEnabledFor = nil; return }
        let supported = await ChatClient(settings: target).canSendOutgoingPhoto()
        guard !Task.isCancelled, photoTarget == target else { return }
        photoEnabledFor = supported ? target : nil
    }

    private func loadPhoto(_ selection: PhotosPickerItem) async {
        guard let target = photoTarget, photoEnabledFor == target else { clearPhotoDraft(); return }
        photoDraft = nil
        loadingPhoto = true
        errorText = nil
        let result: Result<PhotoPickerPayload?, Error>
        do { result = .success(try await selection.loadTransferable(type: PhotoPickerPayload.self)) }
        catch { result = .failure(error) }
        guard !Task.isCancelled, photoSelection == selection, photoTarget == target else { return }
        loadingPhoto = false
        switch result {
        case .success(.some(let prepared)): photoDraft = prepared
        case .failure(let error):
            errorText = (error as? ChatError)?.errorDescription ?? "照片读取失败，请重新选择。"
        case .success(.none): errorText = "这张照片暂时无法读取，请重新选择。"
        }
        photoSelection = nil
    }

    private func bubble(_ message: ChatMessage) -> some View {
        let issue = message.role == .user ? convo.replyStatusText(for: message.id) : nil
        return HStack {
            if message.role == .user { Spacer(minLength: 40) }
            VStack(alignment: message.role == .user ? .trailing : .leading, spacing: 2) {
                Group {
                    if let image = message.image, image.valid {
                        VStack(alignment: .leading, spacing: 4) {
                            FishImageBubble(message: message, image: image, settings: convo.endpoint.requestSettings)
                                .id(convo.endpoint.requestSettings)
                            if let issue { Text(issue).font(.caption).opacity(0.8) }
                        }
                    } else if message.voice?.valid == true {
                        VoiceMessageButton(playback: voicePlayback, message: message, settings: convo.endpoint.requestSettings)
                    } else {
                        VStack(alignment: .leading, spacing: 4) {
                            if let caption = message.outgoingPhotoCaption {
                                Label("图片", systemImage: "photo")
                                if !caption.isEmpty { Text(caption) }
                            } else {
                                plainMessage(message)
                            }
                            if let issue { Text(issue).font(.caption).opacity(0.8) }
                        }
                    }
                }
                    .padding(10)
                    .background(message.role == .user ? Color.accentColor.opacity(0.85) : Color(.secondarySystemBackground))
                    .foregroundStyle(message.role == .user ? .white : .primary)
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                Button {
                    inputFocused = false
                    if expandedTimes.contains(message.id) { expandedTimes.remove(message.id) }
                    else { expandedTimes.insert(message.id) }
                } label: {
                    Text((expandedTimes.contains(message.id) ? Self.fullTimeFormatter : Self.shortTimeFormatter).string(from: message.at))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityHint("切换完整日期")
            }
            if message.role == .assistant { Spacer(minLength: 40) }
        }
    }

    @ViewBuilder
    private func plainMessage(_ message: ChatMessage) -> some View {
        if message.text.count > 240 || message.text.filter(\.isNewline).count >= 8 {
            let expanded = expandedMessages.contains(message.id)
            Text(message.text).lineLimit(expanded ? nil : 6)
            Button(expanded ? "收起" : "展开") {
                if expanded { expandedMessages.remove(message.id) }
                else { expandedMessages.insert(message.id) }
            }
            .font(.caption)
            .buttonStyle(.plain)
        } else {
            Text(message.text)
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
        let text = retry ? (convo.pendingMessage?.text ?? "") : draft.trimmingCharacters(in: .whitespacesAndNewlines)
        if let reason = ChatClient(settings: settings).labSendError(sync: syncEnabled, text: text) {
            errorText = reason
            return
        }
        let pending: ChatMessage
        if retry {
            guard let existing = convo.pendingMessage else { return }
            pending = existing
        } else if let photoDraft {
            guard canChoosePhoto else {
                errorText = "此会话暂时不能发图，请先移除照片或重进会话。"
                return
            }
            guard let caption = OutgoingPhoto.caption(draft) else {
                errorText = "图片说明太长，请缩短后发送。"
                return
            }
            let id = UUID()
            do { try PhotoOutbox.local.put(photoDraft.jpeg, id: id) }
            catch {
                errorText = "无法在本机保留待发送照片，请稍后再试。"
                return
            }
            guard let staged = convo.stagePhoto(caption: caption, id: id) else {
                PhotoOutbox.local.remove(id)
                return
            }
            pending = staged
            clearPhotoDraft()
            draft = ""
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
            let result = try await submit(pending, history: history, settings: settings, threadID: convo.sharedThreadID)
            guard convo.id == conversationID, convo.endpoint.requestSettings == settings else { return }
            switch result {
            case .accepted(let receipt): convo.accept(receipt)
            case .completed(let reply): convo.complete(pending.id, result: reply)
            }
        } catch {
            if convo.id == conversationID, convo.endpoint.requestSettings == settings,
               convo.pendingMessage?.id == pending.id {
                if pending.outgoingPhotoCaption != nil, !(error is ChatError) {
                    errorText = "网络未确认图片是否收到，可以重试。"
                } else {
                    errorText = error.localizedDescription
                }
            }
        }
    }

    private func submit(_ pending: ChatMessage, history: [ChatMessage], settings: EndpointSettings,
                        threadID: UUID?) async throws -> ChatSubmission {
        let client = ChatClient(settings: settings)
        if pending.outgoingPhotoCaption != nil {
            guard syncEnabled else { throw ChatError(message: "这个会话不能同步发图，请先核对会话。") }
            guard let jpeg = PhotoOutbox.local.get(pending.id) else {
                throw ChatError(message: "本机找不到待发照片。先确认聊天记录，再放弃并重新选择。")
            }
            return .accepted(try await client.submitOutgoingPhoto(pending: pending, jpeg: jpeg, threadID: threadID))
        }
        return try await client.submit(history: history, pending: pending, sync: syncEnabled, threadID: threadID)
    }
}

struct ConversationSettingsView: View {
    @Binding var convo: Conversation
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var base = ""
    @State private var token = ""
    @State private var model = ""
    @State private var showGatewayMove = false
    @State private var movingGateway = false
    @State private var gatewayMoveError: String?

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
            .disabled(!convo.canChangeEndpoint || movingGateway)
            if let transition = GatewayTransition.configured, transition.candidate(for: convo) != nil {
                Section("自用网关") {
                    Button(movingGateway ? "正在核对原会话…" : "切换到新服务器") { showGatewayMove = true }
                        .disabled(movingGateway)
                }
            }
            if let gatewayMoveError {
                Section { Text(gatewayMoveError).font(.footnote).foregroundStyle(.red) }
            }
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
                .disabled(movingGateway)
                Text(convo.canChangeEndpoint
                     ? "每个对话可以填不同的地址和模型；地址填到 /v1 为止。"
                     : "已有记录的会话不会随默认地址变化。可用时，使用自用网关的切换入口保留记录。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .navigationTitle("对话设置")
        .interactiveDismissDisabled(movingGateway)
        .confirmationDialog("切换当前会话的服务器？", isPresented: $showGatewayMove, titleVisibility: .visible) {
            Button("验证并切换") {
                guard let transition = GatewayTransition.configured else { return }
                Task { await moveGateway(through: transition) }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将用当前令牌核对新服务器上的原会话与发图权限。验证失败就保留旧地址，聊天记录不会被删除。")
        }
        .onAppear {
            name = convo.name
            base = convo.endpoint.baseURL
            token = convo.endpoint.token
            model = convo.endpoint.model
        }
    }

    @MainActor
    private func moveGateway(through transition: GatewayTransition) async {
        guard !movingGateway else { return }
        movingGateway = true
        gatewayMoveError = nil
        defer { movingGateway = false }
        let before = convo
        do {
            let endpoint = try await transition.verify(before)
            guard !Task.isCancelled, convo.id == before.id, convo.endpoint == before.endpoint,
                  convo.sharedThreadID == before.sharedThreadID, convo.historyCursor == before.historyCursor,
                  transition.candidate(for: convo) != nil else {
                gatewayMoveError = "会话刚有变化，已保留旧地址。请稍后重试。"
                return
            }
            var updated = convo
            updated.endpoint = endpoint
            convo = updated
            base = endpoint.baseURL
        } catch {
            gatewayMoveError = (error as? ChatError)?.errorDescription
                ?? "新服务器暂未连通，已保留旧地址和聊天记录。"
        }
    }
}
