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
    @Published private(set) var status = "配置对话后自动连接通知"
    private var enabled = false
    private var sceneActive = false
    private var authorizationTask: Task<Void, Never>?
    private var lastDeviceAttempt: Date?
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
    }

    func setSceneActive(_ active: Bool) {
        sceneActive = active
        if active { refreshAuthorization() }
    }

    func enable() { refreshAuthorization(manualRetry: true) }

    private func refreshAuthorization(manualRetry: Bool = false) {
        guard sceneActive, authorizationTask == nil else { return }
        guard !routes.isEmpty else {
            status = "配置对话后自动连接通知"
            return
        }
        authorizationTask = Task {
            await updateAuthorization(manualRetry: manualRetry)
            authorizationTask = nil
        }
    }

    private func updateAuthorization(manualRetry: Bool) async {
        let center = UNUserNotificationCenter.current()
        let original = (await center.notificationSettings()).authorizationStatus
        let permission: PushPermission
        switch original {
        case .notDetermined: permission = .undecided
        case .authorized, .provisional: permission = .allowed
        default: permission = .blocked
        }
        let action = PushRegistrationPolicy.action(
            permission: permission, active: sceneActive, hasRoute: !routes.isEmpty
        )
        if action == .deferUntilReady { return }
        if action == .requestPermission {
            do {
                _ = try await center.requestAuthorization(options: [.alert, .sound])
            } catch {
                status = "通知权限暂未确认"
                return
            }
        }
        let current = (await center.notificationSettings()).authorizationStatus
        enabled = current == .authorized || current == .provisional
        guard enabled else {
            status = current == .denied ? "通知已关闭，请在系统设置开启" : "通知权限暂未确认"
            if !registered.isEmpty { await syncRegistrations() }
            return
        }
        if token != nil {
            if manualRetry { lastAttempt.removeAll() }
            await syncRegistrations()
            return
        }
        if !manualRetry, let lastDeviceAttempt, Date().timeIntervalSince(lastDeviceAttempt) < 60 { return }
        lastDeviceAttempt = Date()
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
        Task { await syncRegistrations() }
    }

    func registrationFailed() {
        status = "设备推送注册失败，请检查签名或网络"
    }

    func sync(_ endpoints: [EndpointSettings]) async {
        let wasReady = !routes.isEmpty
        routes = Array(Set(endpoints.filter {
            ChatClient(settings: $0).inboxRouteKey != nil
        }))
        if !routes.isEmpty && (!wasReady || (enabled && token == nil)) {
            refreshAuthorization()
        }
        await syncRegistrations()
    }

    private func syncRegistrations() async {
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
