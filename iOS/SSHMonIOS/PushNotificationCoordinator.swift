import Foundation
import UIKit
import UserNotifications

public struct DeepLinkAlertPayload: Equatable, Sendable, Identifiable {
    public var id: UUID = UUID()
    public var hostID: UUID
    public var hostName: String
    public var metric: String
    public var kind: String
    public var receivedAt: Date = Date()
}

@MainActor
public final class PushNotificationCoordinator: NSObject, ObservableObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    public static let shared = PushNotificationCoordinator()

    @Published public private(set) var authorizationStatus: UNAuthorizationStatus = .notDetermined
    @Published public private(set) var timeSensitiveEnabled: Bool = false
    @Published public private(set) var deviceTokenHex: String = ""
    @Published public private(set) var tokenUploadedToServer: Bool = false
    @Published public private(set) var lastPushError: String = ""

    public var onDeepLinkReceived: (@MainActor (DeepLinkAlertPayload) -> Void)?
    public var onDeviceTokenReady: (@MainActor (String) async -> Void)?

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
        WatchSyncCoordinator.shared.activate()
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
