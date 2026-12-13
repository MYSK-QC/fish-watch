import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

enum PhotoSendSmoke {
    static func run() throws {
        let settings = EndpointSettings(baseURL: "https://fish.example.invalid/home/v1/",
                                        token: "synthetic-access", model: "ake")
        let client = ChatClient(settings: settings)
        let cap = client.makeOutgoingPhotoCapabilitiesRequest()
        precondition(cap?.url?.absoluteString == "https://fish.example.invalid/home/v1/fishwatch/capabilities?model=ake")
        precondition(cap?.value(forHTTPHeaderField: "Authorization") == "Bearer synthetic-access")
        let flag = Data(#"{"outgoing_image":true}"#.utf8)
        precondition(ChatClient.decodeOutgoingPhotoCapability(flag, status: 200))
        precondition(!ChatClient.decodeOutgoingPhotoCapability(flag, status: 404))
        precondition(!ChatClient.decodeOutgoingPhotoCapability(Data("{}".utf8), status: 200))
        precondition(ChatClient.outgoingPhotoAvailability(Data(#"{"outgoing_image":false}"#.utf8), status: 200) == .notSupported)
        precondition(ChatClient.outgoingPhotoAvailability(Data(), status: 401) == .accessDenied)
        precondition(ChatClient.outgoingPhotoAvailability(flag, status: 307) == .redirected)
        precondition(ChatClient.outgoingPhotoAvailability(Data(), status: 429) == .rateLimited)
        precondition(ChatClient.outgoingPhotoAvailability(Data(), status: 503) == .serverUnavailable)
        precondition(ChatClient.outgoingPhotoAvailability(Data("{}".utf8), status: 200) == .incompatible)
        precondition(OutgoingPhotoAvailability.timedOut.isTemporary)
        precondition(OutgoingPhotoAvailability.offline.isTemporary)
        precondition(OutgoingPhotoAvailability.serverUnavailable.isTemporary)
        precondition(!OutgoingPhotoAvailability.notSupported.isTemporary)
        precondition(!OutgoingPhotoAvailability.accessDenied.isTemporary)
        precondition(!OutgoingPhotoAvailability.redirected.isTemporary)
        precondition(!OutgoingPhotoAvailability.rateLimited.isTemporary)
        let other = ChatClient(settings: EndpointSettings(baseURL: "https://fish.example.invalid",
                                                          token: "synthetic-access", model: "unlinked"))
        precondition(other.makeOutgoingPhotoCapabilitiesRequest() == nil)
        let insecure = ChatClient(settings: EndpointSettings(baseURL: "http://fish.example.invalid",
                                                             token: "synthetic-access", model: "ake"))
        precondition(insecure.makeOutgoingPhotoCapabilitiesRequest() == nil)

        let id = UUID(), thread = UUID(), wrong = UUID()
        var chat = Conversation(name: "fixture")
        chat.sharedThreadID = thread
        let staged = chat.stagePhoto(caption: " 试图 ", id: id)!
        precondition(staged.role == .user && staged.outgoingPhotoCaption == "试图")
        precondition(chat.stagePhoto(caption: "重复", id: UUID()) == nil)
        precondition((try? client.makeRequest(history: [], pending: staged)) == nil)
        var emptyChat = Conversation(name: "empty")
        precondition(emptyChat.stagePhoto(caption: " ", id: wrong)?.text == "[图片]")
        precondition(OutgoingPhoto.caption(String(repeating: "图", count: 334)) == nil)

        // Synthetic JPEG envelope for HTTP/persistence contract tests; real JPEG encoding is tested separately.
        let jpeg = Data([0xff, 0xd8, 0x01, 0xff, 0xd9])
        let req = try client.makeOutgoingPhotoRequest(pending: staged, jpeg: jpeg, threadID: thread)
        precondition(req.url?.path == "/home/v1/fishwatch/image-messages")
        precondition(req.httpMethod == "POST" && req.timeoutInterval == 30)
        precondition(req.value(forHTTPHeaderField: "Authorization") == "Bearer synthetic-access")
        precondition(req.value(forHTTPHeaderField: "Content-Type") == "application/json")
        let body = try JSONSerialization.jsonObject(with: req.httpBody!) as! [String: Any]
        precondition(body["client_msg_id"] as? String == id.uuidString.lowercased())
        precondition(body["fishwatch_thread"] as? String == thread.uuidString.lowercased())
        precondition(body["model"] as? String == "ake" && body["caption"] as? String == "试图" && body["messages"] == nil)
        let image = body["image"] as! [String: String]
        precondition(image == ["mime_type": "image/jpeg", "data_base64": jpeg.base64EncodedString()])
        // Base64 slashes must not double the payload size at the configured byte limit.
        var slashHeavy = Data([0xff, 0xd8])
        slashHeavy.append(Data(repeating: 0xff, count: OutgoingPhoto.maxBytes - 4))
        slashHeavy.append(contentsOf: [0xff, 0xd9])
        let maxRequest = try client.makeOutgoingPhotoRequest(pending: staged, jpeg: slashHeavy, threadID: thread)
        precondition(maxRequest.httpBody!.count < 1_100_000)
        precondition((try? client.makeOutgoingPhotoRequest(pending: staged, jpeg: Data([1, 2]), threadID: thread)) == nil)
        precondition((try? client.makeOutgoingPhotoRequest(pending: staged,
                          jpeg: Data(repeating: 0, count: OutgoingPhoto.maxBytes + 1), threadID: thread)) == nil)

        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("FishWatchPhotoSmoke-" + UUID().uuidString)
        let disk = PhotoOutbox(directory: folder)
        defer { try? FileManager.default.removeItem(at: folder) }
        try disk.put(jpeg, id: id)
        try disk.put(jpeg, id: wrong)
        precondition(disk.get(id) == jpeg)
        let restored = try JSONDecoder().decode(Conversation.self, from: JSONEncoder().encode(chat))
        precondition(restored.pendingMessage?.id == id && restored.pendingMessage?.outgoingPhotoCaption == "试图")
        let retry = try client.makeOutgoingPhotoRequest(pending: restored.pendingMessage!, jpeg: disk.get(id)!, threadID: thread)
        let retryBody = try JSONSerialization.jsonObject(with: retry.httpBody!) as! NSDictionary
        precondition(retryBody.isEqual(to: body))
        disk.prune(keeping: [id], now: Date().addingTimeInterval(90_000))
        precondition(disk.get(id) == jpeg && disk.get(wrong) == nil)

        let receiptData = Data("{\"thread_id\":\"\(thread)\",\"message_id\":\"\(id)\",\"at_ms\":1800000000000}".utf8)
        precondition((try? ChatClient.decodeOutgoingPhotoReceipt(receiptData, status: 200, pending: id, threadID: thread)) == nil)
        precondition((try? ChatClient.decodeOutgoingPhotoReceipt(receiptData, status: 202, pending: wrong, threadID: thread)) == nil)
        precondition((try? ChatClient.decodeOutgoingPhotoReceipt(receiptData, status: 202, pending: id, threadID: wrong)) == nil)
        precondition((try? ChatClient.decodeOutgoingPhotoReceipt(Data(), status: 404, pending: id, threadID: nil)) == nil)
        let receipt = try ChatClient.decodeOutgoingPhotoReceipt(receiptData, status: 202, pending: id, threadID: thread)
        let accepted = chat.accept(receipt)
        precondition(accepted && chat.pendingMessage == nil && chat.isAwaitingReply)
        let duplicate = chat.accept(receipt)
        precondition(!duplicate && chat.messages.count == 1 && chat.historyCursor == nil)

        let texOnly = HistoryMessage(id: id, cursor: 3, role: .user, text: "错误的文本回执", atMS: 1,
                                     proactive: false, asyncSend: true)
        var lostReceipt = restored
        lostReceipt.mergeHistory(HistoryPage(threadID: thread, messages: [texOnly], hasMore: false))
        precondition(lostReceipt.pendingMessage?.id == id && lostReceipt.messages.isEmpty)
        let metadata = ImageAttachment(thumb: .init(bytes: 140, width: 30, height: 30),
                                       detail: .init(bytes: 500, width: 100, height: 100))
        let authoritative = HistoryMessage(id: id, cursor: 4, role: .user, text: "试图", atMS: 1800000000000,
                                           proactive: false, image: metadata, asyncSend: true)
        let reply = HistoryMessage(id: UUID(), cursor: 5, role: .assistant, text: "收到了", atMS: 1800000000001,
                                   proactive: false, replyTo: id)
        let page = HistoryPage(threadID: thread, messages: [authoritative, reply], hasMore: false)
        var otherDevice = Conversation(name: "fresh")
        for _ in 0..<2 {
            for state in [0, 1, 2] {
                switch state {
                case 0: chat.mergeHistory(page)
                case 1: lostReceipt.mergeHistory(page)
                default: otherDevice.mergeHistory(page)
                }
            }
        }
        for state in [chat, lostReceipt, otherDevice] {
            precondition(state.messages.count == 2 && state.messages.first?.image == metadata)
            precondition(state.pendingMessage == nil && !state.isAwaitingReply && state.historyCursor == 5)
        }
        print("outgoing photo request, durable retry, history and reply smoke passed")
    }
}
