import Combine
import Foundation
import WatchConnectivity

final class PhoneLink: NSObject, WCSessionDelegate, ObservableObject {
    static let shared = PhoneLink()
    #if os(watchOS)
    private static let conversationsKey = "watch.conversations.v1"
    @Published private(set) var conversations: [WatchConversation] = {
        guard let data = UserDefaults.standard.data(forKey: PhoneLink.conversationsKey),
              let rows = try? JSONDecoder().decode([WatchConversation].self, from: data) else { return [] }
        return rows
    }()
    #endif
    private var started = false

    @MainActor
    func start() {
        guard WCSession.isSupported(), !started else { return }
        started = true
        let session = WCSession.default
        session.delegate = self
        session.activate()
    }

    #if os(iOS)
    @MainActor
    func publish(_ selection: WatchSelection) {
        selection.save()
        flushConversations()
    }

    @MainActor
    func flushConversations() {
        guard WCSession.isSupported(), WCSession.default.activationState == .activated,
              let list = try? JSONEncoder().encode(ConvoStore.load().map { WatchConversation($0) }),
              let selection = try? JSONEncoder().encode(WatchSelection.load()) else { return }
        do {
            try WCSession.default.updateApplicationContext(["conversations": list, "selection": selection])
        } catch {
            NSLog("FishWatch could not sync watch conversations.")
        }
    }

    func sessionDidBecomeInactive(_ session: WCSession) {}
    func sessionDidDeactivate(_ session: WCSession) { session.activate() }
    #endif

    func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState, error: Error?) {
        guard activationState == .activated else { return }
        #if os(iOS)
        DispatchQueue.main.async { self.flushConversations() }
        #elseif os(watchOS)
        apply(session.receivedApplicationContext)
        #endif
    }

    func session(_ session: WCSession, didReceiveMessage message: [String: Any], replyHandler: (([String: Any]) -> Void)? = nil) {
        #if os(iOS)
        if message["request"] as? String == "sync" {
            DispatchQueue.main.async { self.flushConversations() }
            replyHandler?(["ok": true])
        }
        #endif
    }

    #if os(watchOS)
    func requestSync() {
        guard WCSession.isSupported(), WCSession.default.activationState == .activated else { return }
        if WCSession.default.isReachable {
            WCSession.default.sendMessage(["request": "sync"], replyHandler: nil)
        }
    }
    #endif

    func session(_ session: WCSession, didReceiveApplicationContext applicationContext: [String: Any]) {
        #if os(watchOS)
        apply(applicationContext)
        #endif
    }

    #if os(watchOS)
    private func apply(_ context: [String: Any]) {
        guard let data = context["conversations"] as? Data,
              let rows = try? JSONDecoder().decode([WatchConversation].self, from: data) else { return }
        DispatchQueue.main.async {
            UserDefaults.standard.set(data, forKey: Self.conversationsKey)
            self.conversations = rows
        }
    }
    #endif
}
