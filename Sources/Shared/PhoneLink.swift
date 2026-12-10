import Combine
import Foundation
import WatchConnectivity

/// Syncs the configured conversations, not their messages or the currently open chat.
final class PhoneLink: NSObject, WCSessionDelegate, ObservableObject {
    static let shared = PhoneLink()
    #if os(watchOS)
    @Published private(set) var catalog = WatchCatalog.load()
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
    func publishCatalog() {
        guard WCSession.isSupported(), WCSession.default.activationState == .activated else { return }
        do {
            let context = try WatchCatalog(ConvoStore.load()).context()
            try WCSession.default.updateApplicationContext(context)
        } catch {
            // The catalog can be regenerated from disk on activation or foregrounding.
            NSLog("FishWatch could not sync the watch catalog.")
        }
    }

    func sessionDidBecomeInactive(_ session: WCSession) {}
    func sessionDidDeactivate(_ session: WCSession) { session.activate() }
    #endif

    func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState, error: Error?) {
        guard activationState == .activated else { return }
        #if os(iOS)
        DispatchQueue.main.async { self.publishCatalog() }
        #elseif os(watchOS)
        apply(session.receivedApplicationContext)
        #endif
    }

    func session(_ session: WCSession, didReceiveApplicationContext applicationContext: [String: Any]) {
        #if os(watchOS)
        apply(applicationContext)
        #endif
    }

    #if os(watchOS)
    private func apply(_ context: [String: Any]) {
        DispatchQueue.main.async {
            if let catalog = WatchCatalog.receive(context) { self.catalog = catalog }
        }
    }
    #endif
}
