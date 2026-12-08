import Foundation
import WatchConnectivity

/// iPhone ↔ Watch 的极简配置同步：iPhone 改了地址/令牌就推给手表。
final class PhoneLink: NSObject, WCSessionDelegate, ObservableObject {
    static let shared = PhoneLink()
    @Published var incoming: EndpointSettings?

    func start() {
        guard WCSession.isSupported() else { return }
        let session = WCSession.default
        session.delegate = self
        session.activate()
    }

    #if os(iOS)
    func publish(_ settings: EndpointSettings) {
        guard WCSession.isSupported(), WCSession.default.activationState == .activated else { return }
        guard let data = try? JSONEncoder().encode(settings) else { return }
        try? WCSession.default.updateApplicationContext(["settings": data])
    }

    func sessionDidBecomeInactive(_ session: WCSession) {}
    func sessionDidDeactivate(_ session: WCSession) { session.activate() }
    #endif

    func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState, error: Error?) {
        #if os(watchOS)
        apply(session.receivedApplicationContext)
        #endif
    }

    func session(_ session: WCSession, didReceiveApplicationContext applicationContext: [String: Any]) {
        apply(applicationContext)
    }

    private func apply(_ context: [String: Any]) {
        guard let data = context["settings"] as? Data,
              let value = try? JSONDecoder().decode(EndpointSettings.self, from: data) else { return }
        DispatchQueue.main.async { self.incoming = value }
    }
}
