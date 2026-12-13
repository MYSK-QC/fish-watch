import SwiftUI
import PhotosUI
import ImageIO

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
    }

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
                    ChatView(convo: binding(for: snapshot), sendingIDs: $sendingIDs, syncEnabled: isSyncTarget(snapshot)) {
                        notificationRefresh &+= 1
                    }
                }
            }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button { showPush = true } label: { Image(systemName: "bell") }
                        .accessibilityLabel("消息通知")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        conversations.append(Conversation(name: "新对话"))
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
                               notificationRefresh: notificationRefresh)) {
                guard scenePhase == .active else { return }
                while !Task.isCancelled {
                    await refreshMessages()
                    let activeRoutes = conversations.filter { $0.sharedThreadID != nil && isSyncTarget($0) }
                    await push.sync(activeRoutes.map { $0.endpoint.requestSettings })
                    do { try await Task.sleep(for: .seconds(25)) } catch { return }
                }
            }
            .onAppear { PhoneLink.shared.start() }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active { PhoneLink.shared.flushConversations(); push.start() }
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
                var pageCount = 0
                var pageLimit = 5
                while pageCount < pageLimit {
                    pageCount += 1
                    guard !Task.isCancelled else { return }
                    let page = try await client.fetchHistory(after: cursor, threadID: targetThread)
                    let legacy = page == nil && targetThread == nil
                        ? try await client.fetchInbox(after: target.inboxCursor ?? 0) : []
                    guard !Task.isCancelled, let index = conversations.firstIndex(where: {
                        $0.id == target.id && $0.endpoint == target.endpoint && isSyncTarget($0)
                    }) else { break }
                    let previous = conversations[index]
                    var next = previous
                    if let page {
                        next.mergeHistory(page)
                        if next.sharedThreadID == page.threadID && previous.needsHistoryRebuild(page) {
                            pageLimit = 20
                            cursor = 0
                        }
                    } else if legacy.count > 0 {
                        next.mergeInbox(legacy)
                    }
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
    @Binding var sendingIDs: Set<UUID>
    let syncEnabled: Bool
    let refreshHistory: () -> Void
    @State private var photo: PhotosPickerItem?
    @State private var sendingImage = false
    @State private var confirmDiscard = false
    private var busy: Bool { sendingIDs.contains(convo.id) }
    @State private var errorText: String?
    @State private var showSettings = false
    @State private var expandedTimes: Set<UUID> = []
    @State private var expandedBubbles: Set<UUID> = []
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

    var body: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        ForEach(convo.timeline) { message in
                            bubble(message).id(message.id)
                        }
                        if busy { Text(sendingImage ? "发图中…" : "她正在打字…").font(.footnote).foregroundStyle(.secondary) }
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
            HStack(spacing: 8) {
                PhotosPicker(selection: $photo, matching: .images) {
                    Image(systemName: "photo")
                }
                .accessibilityLabel("发送图片")
                .disabled(busy || convo.pendingMessage != nil || !syncEnabled)
                .onChange(of: photo) { _, item in
                    if let item { Task { await sendImage(item) } }
                }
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
        .onDisappear { voicePlayback.stop() }
        .onChange(of: audioPhase) { _, phase in
            if phase == .background { voicePlayback.stop() }
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("设置") { showSettings = true }.disabled(busy)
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

    private func sendImage(_ item: PhotosPickerItem) async {
        defer { photo = nil }
        guard !busy, syncEnabled, convo.pendingMessage == nil else { return }
        let id = convo.id
        let client = ChatClient(settings: convo.endpoint.requestSettings)
        let caption = draft
        sendingIDs.insert(id)
        sendingImage = true
        errorText = nil
        defer {
            sendingIDs.remove(id)
            sendingImage = false
        }
        do {
            guard let data = try await item.loadTransferable(type: Data.self) else {
                throw ChatError(message: "无法读取图片")
            }
            let jpeg = try await Task.detached(priority: .userInitiated) { try Self.compressPhoto(data) }.value
            try await client.sendImage(jpeg, caption: caption)
            if draft == caption { draft = "" }
            refreshHistory()
        } catch {
            errorText = (error as? ChatError)?.message ?? "发图失败，请重试"
        }
    }

    private nonisolated static func compressPhoto(_ data: Data) throws -> Data {
        // 直接读取带方向校正的缩略图，避免解码整张原图。
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 1600
        ]
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            throw ChatError(message: "无法读取图片")
        }
        let image = UIImage(cgImage: thumbnail)
        for quality in stride(from: 90, through: 10, by: -10) {
            if let jpeg = image.jpegData(compressionQuality: CGFloat(quality) / 100), jpeg.count <= 700 * 1024 {
                return jpeg
            }
        }
        throw ChatError(message: "图片太大，请换一张")
    }

    private func bubble(_ message: ChatMessage) -> some View {
        let expanded = expandedTimes.contains(message.id)
        let formatter = expanded ? Self.fullTimeFormatter : Self.shortTimeFormatter
        HStack {
            if message.role == .user { Spacer(minLength: 40) }
            VStack(alignment: message.role == .user ? .trailing : .leading, spacing: 2) {
                Group {
                    if message.voice?.valid == true {
                        VoiceMessageButton(playback: voicePlayback, message: message, settings: convo.endpoint.requestSettings)
                    } else if message.text.count > 240 || message.text.filter(\.isNewline).count >= 8 {
                        let isExpanded = expandedBubbles.contains(message.id)
                        VStack(alignment: .trailing, spacing: 4) {
                            Text(message.text)
                                .lineLimit(isExpanded ? nil : 6)
                            Button(isExpanded ? "收起" : "展开") {
                                if isExpanded {
                                    expandedBubbles.remove(message.id)
                                } else {
                                    expandedBubbles.insert(message.id)
                                }
                            }
                            .font(.caption)
                            .buttonStyle(.plain)
                        }
                    } else {
                        Text(message.text)
                    }
                }
                .padding(10)
                .background(message.role == .user ? Color.accentColor.opacity(0.85) : Color(.secondarySystemBackground))
                .foregroundStyle(message.role == .user ? .white : .primary)
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))

                Button {
                    inputFocused = false
                    if expanded {
                        expandedTimes.remove(message.id)
                    } else {
                        expandedTimes.insert(message.id)
                    }
                } label: {
                    Text(formatter.string(from: message.at))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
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
            let reply = try await ChatClient(settings: settings).send(history: history, pending: pending,
                                                                  sync: syncEnabled, threadID: convo.sharedThreadID)
            guard convo.id == conversationID, convo.endpoint.requestSettings == settings else { return }
            convo.complete(pending.id, result: reply)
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
