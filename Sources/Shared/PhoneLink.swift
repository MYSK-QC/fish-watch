import Combine
import Foundation
import WatchConnectivity

/// Transfers the selected conversation's settings, not its chat history.
final class PhoneLink: NSObject, WCSessionDelegate, ObservableObject {
    static let shared = PhoneLink()
    @Published private(set) var incoming: WatchSelection?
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
        flushSelection()
    }

    @MainActor
    private func flushSelection() {
        guard WCSession.isSupported(), WCSession.default.activationState == .activated,
              let data = try? JSONEncoder().encode(WatchSelection.load()) else { return }
        do {
            try WCSession.default.updateApplicationContext(["selection": data])
        } catch {
            // The latest selection remains saved; activation or selecting the chat again retries it.
            NSLog("FishWatch could not sync the watch selection.")
        }
    }

    func sessionDidBecomeInactive(_ session: WCSession) {}
    func sessionDidDeactivate(_ session: WCSession) { session.activate() }
    #endif

    func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState, error: Error?) {
        guard activationState == .activated else { return }
        #if os(iOS)
        DispatchQueue.main.async { self.flushSelection() }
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
        guard let data = context["selection"] as? Data,
              let value = try? JSONDecoder().decode(WatchSelection.self, from: data) else { return }
        DispatchQueue.main.async {
            value.save()
            self.incoming = value
        }
    }
    #endif
}
