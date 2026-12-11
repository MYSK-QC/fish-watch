import Foundation

struct VoiceAttachment: Codable, Equatable {
    let format: String
    let bytes: Int
    let durationMS: Int?
    enum CodingKeys: String, CodingKey { case format, bytes, durationMS = "duration_ms" }
    var valid: Bool { ["wav", "mp3"].contains(format) && bytes > 0 && bytes <= 1_048_576 }
}

struct ImageAttachment: Codable, Equatable {
    enum Variant: String { case thumb, detail }
    struct Asset: Codable, Equatable {
        let bytes: Int
        let width: Int
        let height: Int

        func valid(for variant: Variant) -> Bool {
            let cap = variant == .thumb ? 320 : 1440
            return bytes > 0 && bytes <= (variant == .thumb ? 131_072 : 1_572_864)
                && (1...cap).contains(width) && (1...cap).contains(height)
        }
    }

    let thumb: Asset
    let detail: Asset
    var valid: Bool { thumb.valid(for: .thumb) && detail.valid(for: .detail) }
}

struct ChatMessage: Identifiable, Codable, Equatable {
    enum Role: String, Codable { case user, assistant }
    let id: UUID
    let role: Role
    var text: String
    var at: Date
    var voice: VoiceAttachment?
    var image: ImageAttachment?
    // Only set for a locally staged photo (empty string means no caption).
    var outgoingPhotoCaption: String? = nil

    init(role: Role, text: String, at: Date = Date(), id: UUID = UUID(), voice: VoiceAttachment? = nil, image: ImageAttachment? = nil) {
        self.id = id
        self.role = role
        self.text = text
        self.at = at
        self.voice = voice?.valid == true ? voice : nil
        self.image = image?.valid == true ? image : nil
    }
}

struct EndpointSettings: Codable, Hashable {
    var baseURL: String = ""
    var token: String = ""
    var model: String = "ake"
    var directorySharedHistory: Bool? = nil

    var isReady: Bool { !baseURL.isEmpty }

    static let storageKey = "endpoint.settings"

    static func load(from defaults: UserDefaults) -> EndpointSettings {
        guard let data = defaults.data(forKey: storageKey),
              let value = try? JSONDecoder().decode(EndpointSettings.self, from: data) else {
            return EndpointSettings()
        }
        return value
    }

    func save(to defaults: UserDefaults) {
        if let data = try? JSONEncoder().encode(self) {
            defaults.set(data, forKey: EndpointSettings.storageKey)
        }
    }
}
