import Foundation
import Observation
import UIKit
import UserNotifications

@MainActor
@Observable
public final class PushNotificationCoordinator: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    public static let shared = PushNotificationCoordinator()

    public private(set) var authorizationStatus: UNAuthorizationStatus = .notDetermined
    public private(set) var timeSensitiveEnabled: Bool = false
    public private(set) var deviceTokenHex: String = ""
    public private(set) var tokenUploadedToServer: Bool = false
    public private(set) var lastPushError: String = ""

    @ObservationIgnored public var onDeepLinkReceived: (@MainActor (DeepLinkAlertPayload) -> Void)?
    @ObservationIgnored public var onTerminalSessionDeepLink: (@MainActor (UUID) -> Void)?
    @ObservationIgnored public var onDeviceTokenReady: (@MainActor (String) async -> Void)?

    public func configure() {
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        Task { await refreshAuthorizationStatus() }
    }

    public func refreshAuthorizationStatus() async {
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        authorizationStatus = settings.authorizationStatus
        if #available(iOS 15.0, *) {
            timeSensitiveEnabled = settings.timeSensitiveSetting == .enabled
        }
    }

    public func requestPermissionAndRegister() async {
        do {
            let granted = try await UNUserNotificationCenter.current().requestAuthorization(
                options: [.alert, .sound, .badge, .providesAppNotificationSettings]
            )
            await refreshAuthorizationStatus()
            if granted {
                UIApplication.shared.registerForRemoteNotifications()
                lastPushError = ""
            } else {
                lastPushError = "通知权限未开启，请在系统设置中允许 SSH Mon 推送告警。"
            }
        } catch {
            lastPushError = error.localizedDescription
        }
    }

    public func markTokenUploaded(_ ok: Bool, error: String = "") {
        tokenUploadedToServer = ok
        if !error.isEmpty {
            lastPushError = error
        } else if ok {
            lastPushError = ""
        }
    }

    // MARK: - UIApplicationDelegate

    public func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        configure()
        return true
    }

    nonisolated public func application(
        _ application: UIApplication,
        didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data
    ) {
        let hex = deviceToken.map { String(format: "%02x", $0) }.joined()
        Task { @MainActor in
            let coordinator = PushNotificationCoordinator.shared
            coordinator.deviceTokenHex = hex
            await coordinator.onDeviceTokenReady?(hex)
        }
    }

    nonisolated public func application(
        _ application: UIApplication,
        didFailToRegisterForRemoteNotificationsWithError error: any Error
    ) {
        let msg = error.localizedDescription
        Task { @MainActor in
            PushNotificationCoordinator.shared.lastPushError = "APNs 注册未完成：\(msg)"
        }
    }

    // MARK: - UNUserNotificationCenterDelegate

    nonisolated public func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .list, .sound, .badge])
    }

    nonisolated public func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let userInfo = response.notification.request.content.userInfo
        if let termIDStr = userInfo["terminalSessionID"] as? String,
           let termUUID = UUID(uuidString: termIDStr) {
            Task { @MainActor in
                PushNotificationCoordinator.shared.onTerminalSessionDeepLink?(termUUID)
            }
            completionHandler()
            return
        }
        let hostIDStr = (userInfo["hostID"] as? String) ?? (userInfo["hostId"] as? String) ?? ""
        let hostName = (userInfo["hostName"] as? String) ?? "告警主机"
        let metric = (userInfo["metric"] as? String) ?? "cpu"
        let kind = (userInfo["kind"] as? String) ?? "triggered"

        if let hostUUID = UUID(uuidString: hostIDStr) {
            let payload = DeepLinkAlertPayload(
                hostID: hostUUID,
                hostName: hostName,
                metric: metric,
                kind: kind
            )
            Task { @MainActor in
                PushNotificationCoordinator.shared.onDeepLinkReceived?(payload)
            }
        }
        completionHandler()
    }
}
