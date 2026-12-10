import Combine
import Foundation
import UserNotifications
#if os(iOS)
import UIKit
#elseif os(watchOS)
import WatchKit
#endif

struct PushDestination: Equatable, Sendable {
    var threadID: UUID
    var model: String
}

@MainActor
final class PushLink: NSObject, ObservableObject, UNUserNotificationCenterDelegate {
    static let shared = PushLink()
    @Published var destination: PushDestination?
    @Published private(set) var status = "开启通知"
    private var enabled = false
    private var token: String?
    private var routes: [EndpointSettings] = []
    private var lastAttempt: [EndpointSettings: Date] = [:]
    private var registered: Set<EndpointSettings> = []
    private var registeredTokens: [EndpointSettings: String] = [:]
    private let installation: UUID = {
        let key = "push.installation.id.v1"
        if let text = UserDefaults.standard.string(forKey: key), let id = UUID(uuidString: text) { return id }
        let id = UUID()
        UserDefaults.standard.set(id.uuidString, forKey: key)
        return id
    }()

    func start() {
        UNUserNotificationCenter.current().delegate = self
        Task { await updateAuthorization(requestIfNeeded: false) }
    }

    func enable() {
        Task { await updateAuthorization(requestIfNeeded: true) }
    }

    private func updateAuthorization(requestIfNeeded: Bool) async {
        let center = UNUserNotificationCenter.current()
        let before = await center.notificationSettings()
        if requestIfNeeded && before.authorizationStatus == .notDetermined {
            _ = try? await center.requestAuthorization(options: [.alert, .sound])
        }
        let permission = (await center.notificationSettings()).authorizationStatus
        enabled = permission == .authorized || permission == .provisional
        guard enabled else {
            status = permission == .denied ? "通知已关闭，请在系统设置开启" : "开启通知"
            if !registered.isEmpty { await sync(routes) }
            return
        }
        status = "正在连接通知…"
        #if os(iOS)
        UIApplication.shared.registerForRemoteNotifications()
        #elseif os(watchOS)
        WKApplication.shared().registerForRemoteNotifications()
        #endif
    }

    func receivedDeviceToken(_ data: Data) {
        let value = data.map { String(format: "%02x", $0) }.joined()
        if token != value { lastAttempt.removeAll() }
        token = value
        Task { await sync(routes) }
    }

    func registrationFailed() {
        status = "设备推送注册失败，请检查签名或网络"
    }

    func sync(_ endpoints: [EndpointSettings]) async {
        routes = Array(Set(endpoints))
        let current = routes
        #if os(iOS)
        let platform = "ios"
        #elseif os(watchOS)
        let platform = "watchos"
        #endif
        let wanted = enabled ? Set(current) : []
        if enabled && token == nil { return }
        for old in registered.subtracting(wanted) {
            if (try? await ChatClient(settings: old).registerPush(nil, platform: platform, installation: installation)) != nil {
                registered.remove(old)
                registeredTokens[old] = nil
            }
        }
        guard enabled, let token else { return }
        for route in current {
            guard !Task.isCancelled else { return }
            if registeredTokens[route] == token { status = "通知已连接"; continue }
            if let last = lastAttempt[route], Date().timeIntervalSince(last) < 120 { continue }
            lastAttempt[route] = Date()
            do {
                try await ChatClient(settings: route).registerPush(token, platform: platform, installation: installation)
                registered.insert(route)
                registeredTokens[route] = token
                status = "通知已连接"
            } catch {
                if registered.isEmpty { status = "网关尚未接通通知" }
            }
        }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                           willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .sound]
    }

    #if os(iOS)
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                           didReceive response: UNNotificationResponse,
                                           withCompletionHandler completionHandler: @escaping @Sendable () -> Void) {
        // Copy plain values out of the response before leaving the delegate queue.
        let destination: PushDestination?
        if response.actionIdentifier == UNNotificationDefaultActionIdentifier,
           let fields = response.notification.request.content.userInfo["fishwatch"] as? [String: String],
           let rawID = fields["thread_id"], let id = UUID(uuidString: rawID),
           let model = fields["model"], !model.isEmpty {
            destination = PushDestination(threadID: id, model: model)
        } else {
            destination = nil
        }

        // The system's completion may perform UIKit snapshot/state restoration.
        // Never return it from the Swift cooperative executor or the delegate queue.
        DispatchQueue.main.async {
            completionHandler()
            if let destination { self.destination = destination }
        }
    }
    #elseif os(watchOS)
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                           didReceive response: UNNotificationResponse) async {
        guard let fields = response.notification.request.content.userInfo["fishwatch"] as? [String: String],
              let rawID = fields["thread_id"], let id = UUID(uuidString: rawID),
              let model = fields["model"] else { return }
        await MainActor.run { self.destination = PushDestination(threadID: id, model: model) }
    }
    #endif
}

#if os(iOS)
@MainActor
final class FishPushDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions:
                     [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        PushLink.shared.start()
        return true
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        PushLink.shared.receivedDeviceToken(deviceToken)
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        PushLink.shared.registrationFailed()
    }
}
#elseif os(watchOS)
final class FishPushDelegate: NSObject, WKApplicationDelegate {
    func applicationDidFinishLaunching() { Task { @MainActor in PushLink.shared.start() } }
    func didRegisterForRemoteNotifications(withDeviceToken deviceToken: Data) {
        Task { @MainActor in PushLink.shared.receivedDeviceToken(deviceToken) }
    }
    func didFailToRegisterForRemoteNotificationsWithError(_ error: Error) {
        Task { @MainActor in PushLink.shared.registrationFailed() }
    }
}
#endif
