import Foundation

struct PushDestination: Equatable, Sendable {
    let threadID: UUID
    let model: String
}

enum PushNavigationPolicy {
    struct Route: Equatable {
        let conversationID: UUID
        let destination: PushDestination
    }

    // A notification cannot create a conversation or guess which account owns it.
    // An unknown route can become ready when inbox sync finishes.
    static func target(for destination: PushDestination?, routes: [Route], ready: Bool) -> UUID? {
        guard ready, let destination else { return nil }
        let matches = Set(routes.filter { $0.destination == destination }.map(\.conversationID))
        return matches.count == 1 ? matches.first : nil
    }
}
