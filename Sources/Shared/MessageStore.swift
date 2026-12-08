import Foundation

/// 聊天记录本地保存：按模型名分开，重启 App 还在。
enum MessageStore {
    static func key(for model: String) -> String { "chat.history.\(model)" }

    static func load(model: String, from defaults: UserDefaults = .standard) -> [ChatMessage] {
        guard let data = defaults.data(forKey: key(for: model)),
              let rows = try? JSONDecoder().decode([ChatMessage].self, from: data) else { return [] }
        return rows
    }

    static func save(_ messages: [ChatMessage], model: String, to defaults: UserDefaults = .standard) {
        guard let data = try? JSONEncoder().encode(Array(messages.suffix(200))) else { return }
        defaults.set(data, forKey: key(for: model))
    }
}
