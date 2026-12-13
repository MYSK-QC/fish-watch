import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

enum GatewayTransitionSmoke {
    static func run() throws {
        let old = "https://old.example.invalid/v1"
        let new = "https://new.example.invalid:8443/v1"
        let move = GatewayTransition(source: old + "/", destination: "HTTPS://new.example.invalid:8443")!
        precondition(move.destination == new && move.source == old)
        precondition(GatewayTransition(source: nil, destination: "${UNEXPANDED}") == nil)
        precondition(GatewayTransition(source: old, destination: "http://new.example.invalid") == nil)
        precondition(GatewayTransition(source: old, destination: "https://login:password@new.example.invalid") == nil)
        precondition(GatewayTransition(source: old, destination: new + "?q=x") == nil)
        let thread = UUID()
        let anchor = ChatMessage(role: .assistant, text: "synthetic history")
        var chat = Conversation(name: "test", endpoint: ConvoEndpoint(baseURL: old, token: "fake", model: "ake"), messages: [anchor])
        chat.sharedThreadID = thread
        chat.historyCursor = 43
        let probe = move.makeProbe(for: chat)
        let query = URLComponents(url: probe!.url!, resolvingAgainstBaseURL: false)!.queryItems!
        precondition(probe?.url?.host == "new.example.invalid" && probe?.url?.port == 8443)
        precondition(probe?.url?.path == "/v1/history" && probe?.httpMethod == "GET" && probe?.httpBody == nil)
        precondition(query.first { $0.name == "after" }?.value == "42")
        precondition(query.first { $0.name == "thread" }?.value == thread.uuidString)
        precondition(probe?.value(forHTTPHeaderField: "Authorization") == "Bearer fake")

        func page(_ thread: UUID, cursor: Int?, id: UUID? = nil) throws -> Data {
            var rows: [[String: Any]] = []
            if let cursor { rows = [["id":(id ?? anchor.id).uuidString,"cursor":cursor,"role":"assistant",
                                     "text":"synthetic history","at_ms":1700000000000,"proactive":false]] }
            return try JSONSerialization.data(withJSONObject: ["thread_id":thread.uuidString, "messages":rows, "has_more":false])
        }
        let success = try page(thread, cursor: 43)
        let endpoint = try move.verifiedEndpoint(for: chat, response: success, status: 200)
        precondition(endpoint == ConvoEndpoint(baseURL: new, token: "fake", model: "ake"))
        var switched = chat
        switched.endpoint = endpoint
        precondition(switched.id == chat.id && switched.messages == chat.messages
                     && switched.historyCursor == 43 && switched.sharedThreadID == thread)
        precondition(move.candidate(for: switched) == nil)
        let wrongThread = try page(UUID(), cursor: 43)
        let lostAnchor = try page(thread, cursor: nil)
        let movedAnchor = try page(thread, cursor: 44)
        let differentRow = try page(thread, cursor: 43, id: UUID())
        for failure in [wrongThread, lostAnchor, movedAnchor, differentRow] {
            precondition((try? move.verifiedEndpoint(for: chat, response: failure, status: 200)) == nil)
        }
        precondition((try? move.verifiedEndpoint(for: chat, response: success, status: 401)) == nil)
        var other = chat
        other.endpoint.baseURL = "https://unrelated.example.invalid"
        precondition(move.makeProbe(for: other) == nil)
        var inFlight = chat
        let staged = inFlight.stage("pending")
        precondition(staged != nil && move.makeProbe(for: inFlight) == nil)
        inFlight.pendingMessage = nil
        inFlight.awaitingReplyIDs = [UUID()]
        precondition(move.makeProbe(for: inFlight) == nil)
        let newOnly = GatewayTransition(source: nil, destination: new)
        precondition(newOnly?.makeProbe(for: chat) == nil)
        print("Gateway switch preserves thread, cursor and history; rejects unrelated credentials or mismatched state")
    }
}
