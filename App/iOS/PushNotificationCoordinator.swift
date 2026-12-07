import Foundation
import Observation
import SSHMonCore
import SSHMonShared
import UIKit
import UserNotifications

/// Canonical APNs notification category identifiers shared with `mesh/server/apns.go`.
public enum AirTTYNotificationCategory {
    public static let aiApproval = "AI_APPROVAL"
    public static let aiApprovalHighRisk = "AI_APPROVAL_HIGH_RISK"
    public static let autopilotSummary = "AUTOPILOT_SUMMARY"
    public static let aiApprovalDismiss = "AI_APPROVAL_DISMISS"
    public static let decisionGate = "DECISION_GATE"
    public static let aiopsTriage = "AIOPS_TRIAGE"
}

/// Canonical actionable notification button identifiers for AirTTY APNs categories.
public enum AirTTYNotificationAction {
    public static let approveOnce = "APPROVE_ONCE"
    public static let deny = "DENY"
    public static let quickReply = "QUICK_REPLY"
    public static let openInApp = "OPEN_IN_APP"
    public static let viewSummary = "VIEW_SUMMARY"
    public static let openSummaryAlias = "OPEN_SUMMARY"
    public static let openTerminal = "OPEN_TERMINAL"
    public static let viewDiagnostic = "VIEW_DIAGNOSTIC"
    public static let openGate = "OPEN_GATE"
    public static let viewAIOps = "VIEW_AIOPS"
}

@MainActor
@Observable
public final class PushNotificationCoordinator: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    public static let shared = PushNotificationCoordinator()
    private static let maxQueuedRoutes = 16

    public private(set) var authorizationStatus: UNAuthorizationStatus = .notDetermined
    public private(set) var timeSensitiveEnabled: Bool = false
    public private(set) var deviceTokenHex: String = ""
    public private(set) var tokenUploadedToServer: Bool = false
    public private(set) var lastPushError: String = ""

    @ObservationIgnored public var onDeepLinkReceived: (@MainActor (DeepLinkAlertPayload) -> Void)?
    @ObservationIgnored public var onTerminalSessionDeepLink: (@MainActor (UUID) -> Void)?
    @ObservationIgnored public var onDeviceTokenReady: (@MainActor (String) async -> Void)?
    @ObservationIgnored public var onApprovalDismissed: (@MainActor (String) -> Void)?
    @ObservationIgnored public var onCockpitRouteReceived: (@MainActor (CockpitNotificationRoute) async -> Void)? {
        didSet {
            guard onCockpitRouteReceived != nil, !pendingCockpitRoutes.isEmpty else { return }
            startDrainPendingRoutesIfNeeded()
        }
    }
    @ObservationIgnored private var pendingCockpitRoutes: [CockpitNotificationRoute] = []
    @ObservationIgnored private var drainRoutesTask: Task<Void, Never>?

    /// Builds the 3 AirTTY actionable notification categories:
    /// - `AI_APPROVAL`: `APPROVE_ONCE` (`.authenticationRequired`), `DENY` (`.destructive`), `QUICK_REPLY` (text input).
    /// - `AI_APPROVAL_HIGH_RISK`: ONLY `OPEN_IN_APP` (`.foreground`) and `DENY` (`.destructive`) — ZERO `APPROVE_ONCE`!
    /// - `AUTOPILOT_SUMMARY`: `VIEW_SUMMARY` (`.foreground`), `OPEN_TERMINAL` (`.foreground`).
    public nonisolated static func buildNotificationCategories() -> Set<UNNotificationCategory> {
        let approveOnce = UNNotificationAction(
            identifier: AirTTYNotificationAction.approveOnce,
            title: String(localized: "允许本次"),
            options: [.authenticationRequired]
        )
        let deny = UNNotificationAction(
            identifier: AirTTYNotificationAction.deny,
            title: String(localized: "拒绝"),
            options: [.destructive]
        )
        let quickReply = UNTextInputNotificationAction(
            identifier: AirTTYNotificationAction.quickReply,
            title: String(localized: "回复"),
            options: [.authenticationRequired],
            textInputButtonTitle: String(localized: "发送"),
            textInputPlaceholder: String(localized: "输入补充说明或拒绝理由…")
        )
        let openInApp = UNNotificationAction(
            identifier: AirTTYNotificationAction.openInApp,
            title: String(localized: "App 内查看确认"),
            options: [.foreground]
        )
        let viewSummary = UNNotificationAction(
            identifier: AirTTYNotificationAction.viewSummary,
            title: String(localized: "查看摘要"),
            options: [.foreground]
        )
        let openTerminal = UNNotificationAction(
            identifier: AirTTYNotificationAction.openTerminal,
            title: String(localized: "打开终端"),
            options: [.foreground]
        )

        let tierB = UNNotificationCategory(identifier: AirTTYNotificationCategory.aiApproval, actions: [approveOnce, deny, quickReply], intentIdentifiers: [], options: [.customDismissAction])
        let tierCHighRisk = UNNotificationCategory(identifier: AirTTYNotificationCategory.aiApprovalHighRisk, actions: [openInApp, deny], intentIdentifiers: [], options: [.customDismissAction])
        let autopilotSummary = UNNotificationCategory(identifier: AirTTYNotificationCategory.autopilotSummary, actions: [viewSummary, openTerminal], intentIdentifiers: [], options: [])
        let viewDiagnostic = UNNotificationAction(identifier: AirTTYNotificationAction.viewDiagnostic, title: String(localized: "查看诊断报告"), options: [.foreground])
        let decisionGate = UNNotificationCategory(identifier: AirTTYNotificationCategory.decisionGate, actions: [openInApp], intentIdentifiers: [], options: [.customDismissAction])
        let aiopsTriage = UNNotificationCategory(identifier: AirTTYNotificationCategory.aiopsTriage, actions: [viewDiagnostic, openTerminal], intentIdentifiers: [], options: [])
        return [tierB, tierCHighRisk, autopilotSummary, decisionGate, aiopsTriage]
    }

    public func registerNotificationCategories() {
        UNUserNotificationCenter.current().setNotificationCategories(Self.buildNotificationCategories())
    }

    public func configure() {
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        registerNotificationCategories()
        Task { await refreshAuthorizationStatus() }
    }

    public func refreshAuthorizationStatus() async {
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        authorizationStatus = settings.authorizationStatus
        timeSensitiveEnabled = settings.timeSensitiveSetting == .enabled
    }

    public func requestPermissionAndRegister() async {
        do {
            registerNotificationCategories()
            let granted = try await UNUserNotificationCenter.current().requestAuthorization(
                options: [.alert, .sound, .badge, .providesAppNotificationSettings]
            )
            await refreshAuthorizationStatus()
            if granted {
                UIApplication.shared.registerForRemoteNotifications()
                lastPushError = ""
            } else {
                lastPushError = "通知权限未开启，请在系统设置中允许 \(BrandConstants.displayName) 推送告警与审批。"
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

    /// Parses actionable APNs / local notification `userInfo` into a `Sendable` route.
    public nonisolated static func parseNotificationRoute(
        categoryIdentifier: String,
        actionIdentifier: String,
        userInfo: [AnyHashable: Any],
        userText: String? = nil
    ) -> CockpitNotificationRoute? {
        func stringVal(_ keys: [String]) -> String? {
            for k in keys {
                if let raw = userInfo[k] as? String {
                    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty { return trimmed }
                }
            }
            return nil
        }
        func int64Val(_ keys: [String]) -> Int64? {
            for k in keys {
                if let n = userInfo[k] as? Int64 { return n }
                if let n = userInfo[k] as? Int { return Int64(n) }
                if let n = userInfo[k] as? Double, n.isFinite { return Int64(n) }
                if let s = userInfo[k] as? String, let n = Int64(s.trimmingCharacters(in: .whitespacesAndNewlines)) { return n }
            }
            return nil
        }

        func rawSafeID(_ keys: [String]) -> String? {
            for k in keys {
                if let raw = userInfo[k] as? String, !raw.isEmpty {
                    return MobileServerAPIClient.sanitizeGatePathID(raw) != nil ? raw : nil
                }
            }
            return nil
        }

        let approvalID = stringVal(["approvalID", "approvalId", "approval_id"])
        let gateID = rawSafeID(["gateID", "gateId", "gate_id"])
        let incidentID = rawSafeID(["triageID", "triageId", "triage_id", "cardID", "cardId", "card_id", "incidentID", "incidentId", "incident_id"])
        let runID = stringVal(["runID", "runId", "run_id"])
        let sessionID = stringVal(["sessionID", "sessionId", "session_id", "terminalSessionID"])
        let nodeID = stringVal(["nodeID", "nodeId", "node_id"])
        let nonce = stringVal(["nonce"])
        let riskLevel = stringVal(["riskLevel", "risk_level"])
            .map { $0.lowercased() }
            .flatMap(CanonicalRiskLevel.init(rawValue:))
        let policyTier = stringVal(["policyTier", "policy_tier"])
            .map { $0.lowercased() }
            .flatMap(CanonicalPolicyTier.init(rawValue:))
        let toolName = stringVal(["toolName", "tool_name"])
        let preview = stringVal(["commandPreviewRedacted", "commandPreview", "command_preview_redacted"])
        let expiresAt = int64Val(["expiresAtUnixMs", "expiresAtMs", "expiresAt", "expires_at_ms"])

        let apsDict = userInfo["aps"] as? [AnyHashable: Any]
        let apsCategory = (apsDict?["category"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedCat = categoryIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveCategory = !trimmedCat.isEmpty
            ? trimmedCat
            : (stringVal(["category"]) ?? ((apsCategory?.isEmpty == false) ? apsCategory! : ""))

        let isHighRiskCategory = effectiveCategory == AirTTYNotificationCategory.aiApprovalHighRisk
            || policyTier == .tierCEscalate
            || riskLevel == .high
            || riskLevel == .critical

        let isGateCategory = effectiveCategory == AirTTYNotificationCategory.decisionGate
        let isAIOpsCategory = effectiveCategory == AirTTYNotificationCategory.aiopsTriage
        let kind: CockpitNotificationRoute.Kind?
        switch actionIdentifier {
        case UNNotificationDismissActionIdentifier:
            return nil
        case AirTTYNotificationAction.approveOnce:
            if isGateCategory { kind = gateID != nil ? .openDecisionGate : nil; break }
            if isAIOpsCategory { kind = incidentID != nil ? .openAIOpsTriage : nil; break }
            guard approvalID != nil else { kind = sessionID != nil ? .openTerminal : nil; break }
            kind = isHighRiskCategory ? .openApprovalDetail : .quickApproveOnce
        case AirTTYNotificationAction.deny:
            guard !isGateCategory, !isAIOpsCategory else { return nil }
            guard approvalID != nil else { kind = sessionID != nil ? .openTerminal : nil; break }
            kind = .quickDeny
        case AirTTYNotificationAction.quickReply:
            guard !isGateCategory, !isAIOpsCategory else { return nil }
            guard approvalID != nil else { kind = sessionID != nil ? .openTerminal : nil; break }
            let reply = (userText ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            kind = reply.isEmpty ? .openApprovalDetail : .quickReply(reply)
        case AirTTYNotificationAction.openInApp:
            if isGateCategory || (approvalID == nil && gateID != nil) { kind = gateID != nil ? .openDecisionGate : nil }
            else if approvalID != nil { kind = .openApprovalDetail }
            else if isAIOpsCategory || incidentID != nil { kind = incidentID != nil ? .openAIOpsTriage : nil }
            else { kind = sessionID != nil ? .openTerminal : nil }
        case AirTTYNotificationAction.openGate:
            kind = gateID != nil ? .openDecisionGate : nil
        case AirTTYNotificationAction.viewDiagnostic, AirTTYNotificationAction.viewAIOps:
            kind = incidentID != nil ? .openAIOpsTriage : nil
        case AirTTYNotificationAction.viewSummary, AirTTYNotificationAction.openSummaryAlias:
            kind = .openAutopilotSummary
        case AirTTYNotificationAction.openTerminal:
            kind = .openTerminal
        default:
            if gateID != nil || effectiveCategory == AirTTYNotificationCategory.decisionGate {
                kind = gateID != nil ? .openDecisionGate : nil
            } else if incidentID != nil || effectiveCategory == AirTTYNotificationCategory.aiopsTriage {
                kind = incidentID != nil ? .openAIOpsTriage : nil
            } else if approvalID != nil
                || effectiveCategory == AirTTYNotificationCategory.aiApproval
                || effectiveCategory == AirTTYNotificationCategory.aiApprovalHighRisk {
                kind = approvalID != nil ? .openApprovalDetail : (sessionID != nil ? .openTerminal : nil)
            } else if runID != nil || effectiveCategory == AirTTYNotificationCategory.autopilotSummary {
                kind = .openAutopilotSummary
            } else if sessionID != nil {
                kind = .openTerminal
            } else {
                kind = nil
            }
        }

        guard let kind else { return nil }
        return CockpitNotificationRoute(
            kind: kind,
            category: effectiveCategory,
            approvalID: approvalID,
            gateID: gateID,
            incidentID: incidentID,
            runID: runID,
            sessionID: sessionID,
            nodeID: nodeID,
            nonce: nonce,
            riskLevel: riskLevel,
            policyTier: policyTier,
            toolName: toolName,
            commandPreviewRedacted: preview,
            expiresAtUnixMs: expiresAt
        )
    }

    public nonisolated static func parseDismissedApprovalID(from userInfo: [AnyHashable: Any]) -> String? {
        let apsCategory = ((userInfo["aps"] as? [AnyHashable: Any])?["category"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let topCategory = (userInfo["category"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let isDismissFlag = (userInfo["dismiss"] as? Bool) == true
        guard isDismissFlag
            || topCategory == AirTTYNotificationCategory.aiApprovalDismiss
            || apsCategory == AirTTYNotificationCategory.aiApprovalDismiss else {
            return nil
        }
        for key in ["approvalID", "approvalId", "approval_id"] {
            if let raw = userInfo[key] as? String {
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { return trimmed }
            }
        }
        return nil
    }

    func enqueuePendingRoute(_ route: CockpitNotificationRoute) {
        if pendingCockpitRoutes.count >= Self.maxQueuedRoutes {
            pendingCockpitRoutes.removeFirst(pendingCockpitRoutes.count - Self.maxQueuedRoutes + 1)
        }
        pendingCockpitRoutes.append(route)
    }

    #if DEBUG
    func queuedRouteCountForTesting() -> Int { pendingCockpitRoutes.count }
    func clearQueuedRoutesForTesting() {
        drainRoutesTask?.cancel()
        drainRoutesTask = nil
        pendingCockpitRoutes.removeAll()
    }
    #endif

    private func startDrainPendingRoutesIfNeeded() {
        guard drainRoutesTask == nil, onCockpitRouteReceived != nil else { return }
        drainRoutesTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.drainRoutesTask = nil }
            await self.withBackgroundTask(name: "com.airtty.ios.apns-drain") {
                while !Task.isCancelled, !self.pendingCockpitRoutes.isEmpty {
                    guard let handler = self.onCockpitRouteReceived else { break }
                    let next = self.pendingCockpitRoutes.removeFirst()
                    await handler(next)
                }
            }
        }
    }

    @MainActor
    private final class BGTaskBox {
        var id: UIBackgroundTaskIdentifier = .invalid
        func finish() {
            guard id != .invalid else { return }
            let token = id
            id = .invalid
            UIApplication.shared.endBackgroundTask(token)
        }
    }

    private func withBackgroundTask(name: String, operation: @MainActor () async -> Void) async {
        let box = BGTaskBox()
        box.id = UIApplication.shared.beginBackgroundTask(withName: name) {
            Task { @MainActor in box.finish() }
        }
        defer { box.finish() }
        await operation()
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

    public func application(
        _ application: UIApplication,
        didReceiveRemoteNotification userInfo: [AnyHashable: Any]
    ) async -> UIBackgroundFetchResult {
        guard let approvalID = Self.parseDismissedApprovalID(from: userInfo) else {
            return .noData
        }
        let center = UNUserNotificationCenter.current()
        let delivered = await center.deliveredNotifications()
        let matchingIDs = delivered.compactMap { notif -> String? in
            let info = notif.request.content.userInfo
            let candidate = (info["approvalID"] as? String)
                ?? (info["approvalId"] as? String)
                ?? (info["approval_id"] as? String)
            return candidate?.trimmingCharacters(in: .whitespacesAndNewlines) == approvalID
                ? notif.request.identifier
                : nil
        }
        if !matchingIDs.isEmpty {
            center.removeDeliveredNotifications(withIdentifiers: matchingIDs)
        }
        PushNotificationCoordinator.shared.onApprovalDismissed?(approvalID)
        return .newData
    }

    // MARK: - UNUserNotificationCenterDelegate

    nonisolated public func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .list, .sound, .badge]
    }

    nonisolated public func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async {
        let content = response.notification.request.content
        let userInfo = content.userInfo
        let userText = (response as? UNTextInputNotificationResponse)?.userText

        if let route = Self.parseNotificationRoute(
            categoryIdentifier: content.categoryIdentifier,
            actionIdentifier: response.actionIdentifier,
            userInfo: userInfo,
            userText: userText
        ) {
            let pendingDrain: Task<Void, Never>? = await MainActor.run {
                let coordinator = PushNotificationCoordinator.shared
                coordinator.enqueuePendingRoute(route)
                guard coordinator.onCockpitRouteReceived != nil else { return nil }
                coordinator.startDrainPendingRoutesIfNeeded()
                return coordinator.drainRoutesTask
            }
            await pendingDrain?.value
            return
        }

        if let termIDStr = userInfo["terminalSessionID"] as? String,
           let termUUID = UUID(uuidString: termIDStr) {
            await MainActor.run {
                PushNotificationCoordinator.shared.onTerminalSessionDeepLink?(termUUID)
            }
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
            await MainActor.run {
                PushNotificationCoordinator.shared.onDeepLinkReceived?(payload)
            }
        }
    }
}
