import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

enum OutgoingPhoto {
    static let maxBytes = 768 * 1024
    static let maxPixel = 1440
    static let maxCaptionBytes = 1000

    static func caption(_ value: String) -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.utf8.count <= maxCaptionBytes ? trimmed : nil
    }

    static func validJPEG(_ data: Data) -> Bool {
        data.count >= 4 && data.count <= maxBytes && data.starts(with: [0xff, 0xd8])
            && data.suffix(2).elementsEqual([0xff, 0xd9])
    }
}

enum OutgoingPhotoAvailability: Equatable {
    case available, notConfigured, notSupported, accessDenied, timedOut, offline
    case redirected, incompatible, rateLimited, serverUnavailable

    var isTemporary: Bool {
        switch self {
        case .timedOut, .offline, .serverUnavailable: return true
        default: return false
        }
    }
}

extension ChatClient {
    func makeOutgoingPhotoCapabilitiesRequest() -> URLRequest? {
        serviceRequest("fishwatch/capabilities", query: [URLQueryItem(name: "model", value: settings.model)])
    }

    func makeOutgoingPhotoRequest(pending: ChatMessage, jpeg: Data, threadID: UUID?) throws -> URLRequest {
        guard var request = serviceRequest("fishwatch/image-messages") else {
            throw ChatError(message: "这个会话未接入可发图的共享网关。")
        }
        guard pending.role == .user, let caption = pending.outgoingPhotoCaption,
              OutgoingPhoto.caption(caption) == caption, OutgoingPhoto.validJPEG(jpeg) else {
            throw ChatError(message: "这张照片无法发送，请重新选择。")
        }
        struct Payload: Encodable {
            let model: String
            let client_msg_id: String
            let fishwatch_thread: String?
            let caption: String
            let image: Image
            struct Image: Encodable {
                let mime_type = "image/jpeg"
                let data_base64: String
            }
        }
        request.httpMethod = "POST"
        request.timeoutInterval = 30
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        request.httpBody = try encoder.encode(Payload(
            model: settings.model, client_msg_id: pending.id.uuidString.lowercased(),
            fishwatch_thread: threadID?.uuidString.lowercased(), caption: caption,
            image: .init(data_base64: jpeg.base64EncodedString())
        ))
        return request
    }

    static func outgoingPhotoAvailability(_ data: Data, status: Int) -> OutgoingPhotoAvailability {
        struct Capability: Decodable { let outgoing_image: Bool }
        switch status {
        case 200:
            guard let payload = try? JSONDecoder().decode(Capability.self, from: data) else { return .incompatible }
            return payload.outgoing_image ? .available : .notSupported
        case 300...399: return .redirected
        case 401, 403: return .accessDenied
        case 404, 405, 501: return .notSupported
        case 429: return .rateLimited
        case 500...599: return .serverUnavailable
        default: return .incompatible
        }
    }

    static func decodeOutgoingPhotoCapability(_ data: Data, status: Int) -> Bool {
        outgoingPhotoAvailability(data, status: status) == .available
    }

    func checkOutgoingPhotoAvailability() async -> OutgoingPhotoAvailability {
        guard let request = makeOutgoingPhotoCapabilitiesRequest() else { return .notConfigured }
        do {
            let (data, response) = try await GatewayNoRedirectTransport.session.data(for: request)
            return Self.outgoingPhotoAvailability(data, status: (response as? HTTPURLResponse)?.statusCode ?? 0)
        } catch let error as URLError where error.code == .timedOut {
            return .timedOut
        } catch {
            return .offline
        }
    }

    func canSendOutgoingPhoto() async -> Bool {
        let result = await checkOutgoingPhotoAvailability()
        return !Task.isCancelled && result == .available
    }

    func submitOutgoingPhoto(pending: ChatMessage, jpeg: Data, threadID: UUID?) async throws -> MessageReceipt {
        let request = try makeOutgoingPhotoRequest(pending: pending, jpeg: jpeg, threadID: threadID)
        let (data, response) = try await GatewayNoRedirectTransport.session.data(for: request)
        return try Self.decodeOutgoingPhotoReceipt(data, status: (response as? HTTPURLResponse)?.statusCode ?? 0,
                                                   pending: pending.id, threadID: threadID)
    }

    static func decodeOutgoingPhotoReceipt(_ data: Data, status: Int, pending: UUID,
                                           threadID: UUID?) throws -> MessageReceipt {
        switch status {
        case 202:
            guard let receipt = try? JSONDecoder().decode(MessageReceipt.self, from: data),
                  receipt.messageID == pending, receipt.atMS.isFinite, receipt.atMS > 0,
                  threadID == nil || receipt.threadID == threadID else {
                throw ChatError(message: "图片回执不匹配，未确认发送。")
            }
            return receipt
        case 400, 415, 422: throw ChatError(message: "网关不接受这张图片，请换一张再试。")
        case 401: throw ChatError(message: "网关令牌无效，图片未确认发送。")
        case 403, 404, 405, 501: throw ChatError(message: "网关尚未为这个机器人开通发图。")
        case 409: throw ChatError(message: "会话或消息不匹配，请先确认聊天记录，不要重复发送。")
        case 413: throw ChatError(message: "图片超过网关大小限制。")
        case 429: throw ChatError(message: "发图太频繁，稍后可以重试。")
        default: throw ChatError(message: "图片未确认发送，可以重试。")
        }
    }
}

final class GatewayNoRedirectTransport: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        return URLSession(configuration: config, delegate: GatewayNoRedirectTransport(), delegateQueue: nil)
    }()

    // An upload and its bearer must not be forwarded to another URL.
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
