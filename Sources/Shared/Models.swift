import Foundation

struct VoiceAttachment: Codable, Equatable {
    let format: String
    let bytes: Int
    let durationMS: Int?
    enum CodingKeys: String, CodingKey { case format, bytes, durationMS = "duration_ms" }
    var valid: Bool { ["wav", "mp3"].contains(format) && bytes > 0 && bytes <= 1_048_576 }
}

struct ChatMessage: Identifiable, Codable, Equatable {
    enum Role: String, Codable { case user, assistant }
    let id: UUID
    let role: Role
    var text: String
    var at: Date
    var voice: VoiceAttachment?

    init(role: Role, text: String, at: Date = Date(), id: UUID = UUID(), voice: VoiceAttachment? = nil) {
        self.id = id
        self.role = role
        self.text = text
        self.at = at
        self.voice = voice?.valid == true ? voice : nil
    }
}

struct EndpointSettings: Codable, Hashable {
    var baseURL: String = ""
    var token: String = ""
    var model: String = "ake"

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
