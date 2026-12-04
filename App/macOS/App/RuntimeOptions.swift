import AppKit
import Observation
import ServiceManagement
import UserNotifications

struct TerminalNotificationPayload: Equatable, Sendable {
    enum Kind: String, Codable, Equatable, Sendable {
        case waitingApproval
        case taskCompleted
        case osc777
    }

    let kind: Kind
    let hostID: UUID
    let tabID: UUID?
    let paneID: UUID?
    let hostName: String
    let title: String
    let body: String
}

/// System permissions are requested only by an explicit settings action.
@MainActor
@Observable
final class RuntimeOptions: NSObject, UNUserNotificationCenterDelegate {
    private(set) var notificationsEnabled = false
    private(set) var terminalNotificationsEnabled = true
    private(set) var notificationMessage = "通知默认关闭。仅在 Mac 收到新鲜样本时判断阈值。"
    private(set) var notificationBusy = false
    private(set) var launchAtLogin = false
    private(set) var loginMessage = "尚未检查登录启动状态。"
    private(set) var loginBusy = false
    private(set) var cpuThreshold: Double = 85
    private(set) var memoryThreshold: Double = 90
    private(set) var diskThreshold: Double = 90
    private(set) var consecutiveSamples: Int = 5
    private(set) var cooldownSeconds: Double = 300
    private(set) var sshBypassTUNEnabled: Bool = true
    @ObservationIgnored var policyDidChange: (() -> Void)?
    @ObservationIgnored var onSelectHostNotification: ((UUID) -> Void)?
    @ObservationIgnored var onSelectTerminalNotification: ((UUID, UUID?, UUID?) -> Void)?
    @ObservationIgnored var terminalNotificationSinkForTesting: ((TerminalNotificationPayload) -> Void)?
    let isDemo: Bool
    @ObservationIgnored private let defaults = UserDefaults.standard
    nonisolated static let sshBypassTUNKey = "network.sshBypassTun.v1"
    nonisolated static let terminalNotificationsKey = "terminal.notifications.enabled.v1"
    nonisolated private static var canUseUserNotificationCenter: Bool {
        Bundle.main.bundlePath.hasSuffix(".app")
    }

    nonisolated static func preferredSSHBypassTUNEnabled(defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: sshBypassTUNKey) as? Bool ?? true
    }

    nonisolated static func preferredTerminalNotificationsEnabled(defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: terminalNotificationsKey) as? Bool ?? true
    }

    init(isDemo: Bool) {
        self.isDemo = isDemo
        super.init()
        guard !isDemo else { notificationMessage = "DEMO 不发送通知，也不更改系统设置。"; loginMessage = "DEMO 不更改登录启动。"; return }
        notificationsEnabled = defaults.bool(forKey: "alerts.enabled.v1")
        terminalNotificationsEnabled = Self.preferredTerminalNotificationsEnabled(defaults: defaults)
        cpuThreshold = min(100, max(1, defaults.object(forKey: "alerts.cpu.v1") as? Double ?? 85))
        memoryThreshold = min(100, max(1, defaults.object(forKey: "alerts.memory.v1") as? Double ?? 90))
        diskThreshold = min(100, max(50, defaults.object(forKey: "alerts.disk.v1") as? Double ?? 90))
        consecutiveSamples = min(60, max(2, defaults.object(forKey: "alerts.samples.v1") as? Int ?? 5))
        cooldownSeconds = min(3600, max(60, defaults.object(forKey: "alerts.cooldown.v1") as? Double ?? 300))
        sshBypassTUNEnabled = Self.preferredSSHBypassTUNEnabled(defaults: defaults)
        if Self.canUseUserNotificationCenter {
            UNUserNotificationCenter.current().delegate = self
        }
        refreshLoginStatus()
        if Self.canUseUserNotificationCenter {
            Task { await refreshNotificationStatus() }
        }
    }

    func setCPUThreshold(_ value: Double) { guard !isDemo else { return }; cpuThreshold = min(100, max(1, value)); defaults.set(cpuThreshold, forKey: "alerts.cpu.v1"); policyDidChange?() }
    func setMemoryThreshold(_ value: Double) { guard !isDemo else { return }; memoryThreshold = min(100, max(1, value)); defaults.set(memoryThreshold, forKey: "alerts.memory.v1"); policyDidChange?() }
    func setDiskThreshold(_ value: Double) { guard !isDemo else { return }; diskThreshold = min(100, max(50, value)); defaults.set(diskThreshold, forKey: "alerts.disk.v1"); policyDidChange?() }
    func setConsecutiveSamples(_ value: Int) { guard !isDemo else { return }; consecutiveSamples = min(60, max(2, value)); defaults.set(consecutiveSamples, forKey: "alerts.samples.v1"); policyDidChange?() }
    func setCooldown(_ value: Double) { guard !isDemo else { return }; cooldownSeconds = min(3600, max(60, value)); defaults.set(cooldownSeconds, forKey: "alerts.cooldown.v1"); policyDidChange?() }
    func setSSHBypassTUNEnabled(_ enabled: Bool) {
        guard !isDemo else { return }
        sshBypassTUNEnabled = enabled
        defaults.set(enabled, forKey: Self.sshBypassTUNKey)
    }

    func setTerminalNotificationsEnabled(_ enabled: Bool) {
        terminalNotificationsEnabled = enabled
        if !isDemo {
            defaults.set(enabled, forKey: Self.terminalNotificationsKey)
        }
    }

    func setNotificationsEnabled(_ enabled: Bool) {
        guard !isDemo, !notificationBusy else { return }
        if !enabled {
            notificationsEnabled = false; defaults.set(false, forKey: "alerts.enabled.v1")
            notificationMessage = "通知已关闭；面板内仍可查看阈值状态。"
            if Self.canUseUserNotificationCenter {
                UNUserNotificationCenter.current().removeAllPendingNotificationRequests()
            }
            policyDidChange?(); return
        }
        guard Self.canUseUserNotificationCenter else { return }
        notificationBusy = true
        Task {
            defer { notificationBusy = false }
            do {
                let allowed = try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
                notificationsEnabled = allowed
                defaults.set(allowed, forKey: "alerts.enabled.v1")
                notificationMessage = allowed ? "已开启异常与恢复通知。断线或 App 退出期间不会产生告警。" : "系统未允许通知。请在系统设置 → 通知中检查权限。"
                policyDidChange?()
            } catch {
                notificationsEnabled = false
                defaults.set(false, forKey: "alerts.enabled.v1")
                notificationMessage = "无法申请通知权限：\(cleanLabel(error.localizedDescription))"
            }
        }
    }

    func refreshNotificationStatus() async {
        guard !isDemo, Self.canUseUserNotificationCenter else { return }
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        guard !notificationBusy else { return }
        if settings.authorizationStatus == .denied {
            notificationsEnabled = false; defaults.set(false, forKey: "alerts.enabled.v1")
            notificationMessage = "系统已关闭通知权限。请在系统设置 → 通知中重新允许。"
        } else if settings.authorizationStatus == .notDetermined {
            notificationsEnabled = false; defaults.set(false, forKey: "alerts.enabled.v1")
            notificationMessage = "尚未申请系统通知权限。主动开启上方开关后才会申请。"
        } else if notificationsEnabled {
            notificationMessage = "异常与恢复通知已开启；仅对新鲜样本判断。"
        }
    }

    func deliverNotification(hostID: UUID, hostName: String, title: String, body: String) async {
        guard notificationsEnabled, !isDemo, Self.canUseUserNotificationCenter else { return }
        let content = UNMutableNotificationContent()
        content.title = "\(cleanLabel(hostName)) · \(title)"
        content.body = body; content.sound = .default
        content.userInfo = ["hostID": hostID.uuidString]
        do {
            try await UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "sshmon.\(hostID).\(UUID())", content: content, trigger: nil))
        } catch { notificationMessage = "通知未能发送：\(cleanLabel(error.localizedDescription))" }
    }

    func deliverTerminalNotification(_ payload: TerminalNotificationPayload) async {
        guard terminalNotificationsEnabled else { return }
        terminalNotificationSinkForTesting?(payload)
        guard !isDemo, Self.canUseUserNotificationCenter else { return }

        let center = UNUserNotificationCenter.current()
        let settings = await center.notificationSettings()
        if settings.authorizationStatus == .notDetermined && notificationsEnabled {
            _ = try? await center.requestAuthorization(options: [.alert, .sound])
        } else if settings.authorizationStatus != .authorized && settings.authorizationStatus != .provisional {
            return
        }

        let content = UNMutableNotificationContent()
        content.title = "\(cleanLabel(payload.hostName)) · \(cleanLabel(payload.title))"
        content.body = cleanLabel(payload.body)
        content.sound = .default
        var info: [String: String] = [
            "hostID": payload.hostID.uuidString,
            "kind": payload.kind.rawValue
        ]
        if let tabID = payload.tabID {
            info["tabID"] = tabID.uuidString
        }
        if let paneID = payload.paneID {
            info["paneID"] = paneID.uuidString
        }
        content.userInfo = info
        let reqID = "sshmon.term.\(payload.kind.rawValue).\(payload.paneID ?? payload.hostID).\(UUID().uuidString.prefix(8))"
        try? await center.add(UNNotificationRequest(identifier: reqID, content: content, trigger: nil))
    }

    func handleNotificationUserInfo(_ userInfo: [AnyHashable: Any]) {
        let resolvedHostID: UUID? = {
            if let uuid = userInfo["hostID"] as? UUID { return uuid }
            if let raw = userInfo["hostID"] as? String { return UUID(uuidString: raw) }
            return nil
        }()
        guard let hostID = resolvedHostID else { return }

        let tabID: UUID? = {
            if let uuid = userInfo["tabID"] as? UUID { return uuid }
            if let raw = userInfo["tabID"] as? String { return UUID(uuidString: raw) }
            return nil
        }()
        let paneID: UUID? = {
            if let uuid = userInfo["paneID"] as? UUID { return uuid }
            if let raw = userInfo["paneID"] as? String { return UUID(uuidString: raw) }
            return nil
        }()

        if tabID != nil || paneID != nil || userInfo["kind"] != nil {
            if let onSelectTerminalNotification {
                onSelectTerminalNotification(hostID, tabID, paneID)
                return
            }
        }
        onSelectHostNotification?(hostID)
    }

    func refreshLoginStatus() {
        guard !isDemo else { return }
        switch SMAppService.mainApp.status {
        case .enabled: launchAtLogin = true; loginMessage = "已允许登录时启动此 App。"
        case .requiresApproval: launchAtLogin = false; loginMessage = "已注册，等待系统设置 → 通用 → 登录项批准。"
        case .notRegistered: launchAtLogin = false; loginMessage = "登录启动未注册。"
        case .notFound: launchAtLogin = false; loginMessage = "系统未找到可注册的 App；请从完整 App 包运行。"
        @unknown default: launchAtLogin = false; loginMessage = "系统返回未知登录启动状态。"
        }
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        guard !isDemo, !loginBusy else { return }
        loginBusy = true
        Task {
            defer { loginBusy = false }
            do {
                if enabled { try SMAppService.mainApp.register() }
                else { try await SMAppService.mainApp.unregister() }
                refreshLoginStatus()
            } catch {
                refreshLoginStatus()
                loginMessage += " 操作失败：\(cleanLabel(error.localizedDescription))"
            }
        }
    }
    func openLoginSettings() { guard !isDemo else { return }; SMAppService.openSystemSettingsLoginItems() }
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions { [.banner, .sound] }
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        guard response.actionIdentifier != UNNotificationDismissActionIdentifier else { return }
        var stringInfo: [String: String] = [:]
        for (k, v) in response.notification.request.content.userInfo {
            if let ks = k as? String, let vs = v as? String {
                stringInfo[ks] = vs
            }
        }
        await MainActor.run {
            self.handleNotificationUserInfo(stringInfo)
        }
    }
}
