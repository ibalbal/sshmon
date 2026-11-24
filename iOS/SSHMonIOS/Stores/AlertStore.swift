import Foundation

@MainActor
public final class AlertStore: ObservableObject {
    @Published public var alertRules: MobileAlertRulesConfig = MobileAlertRulesConfig()
    @Published public private(set) var alertEvents: [MobileAlertEventItem] = []
    @Published public private(set) var isSavingRules: Bool = false
    @Published public var alertFeedbackMessage: String = ""

    public init() {}

    public var triggeredAlertCount: Int {
        alertEvents.filter(\.isTriggered).count
    }

    public func clearEvents() {
        alertEvents = []
    }

    public func refreshAlertsData(
        authBundle: MobileAuthBundle?,
        isDemoMode: Bool,
        apiClient: MobileServerAPIClient
    ) async {
        guard let bundle = authBundle else {
            if isDemoMode {
                alertEvents = Self.demoAlertEvents()
            }
            return
        }
        if let rules = try? await apiClient.fetchAlertRules(serverURL: bundle.serverUrl, accessToken: bundle.accessToken) {
            alertRules = rules
        }
        if let events = try? await apiClient.fetchAlertEvents(serverURL: bundle.serverUrl, accessToken: bundle.accessToken) {
            alertEvents = events
        }
    }

    public func saveAlertRules(
        authBundle: MobileAuthBundle?,
        apiClient: MobileServerAPIClient
    ) async {
        guard let bundle = authBundle else {
            alertFeedbackMessage = "请先在「设置」页登录组网云端服务器。"
            return
        }
        isSavingRules = true
        defer { isSavingRules = false }
        do {
            let saved = try await apiClient.updateAlertRules(
                serverURL: bundle.serverUrl,
                accessToken: bundle.accessToken,
                rules: alertRules
            )
            alertRules = saved
            alertFeedbackMessage = "告警规则已保存并实时生效。"
        } catch {
            alertFeedbackMessage = "保存失败：\(error.localizedDescription)"
        }
    }

    public static func demoAlertEvents() -> [MobileAlertEventItem] {
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let ids = FleetStore.demoIDs
        return [
            MobileAlertEventItem(
                hostID: ids[0].uuidString, hostName: "hk-prod-api-01",
                metric: "cpu", kind: "triggered", value: 92.4, threshold: 90,
                message: "CPU 连续 3 次采样达到 92.4%（阈值 90%）", sampledAt: nowMs - 45_000
            ),
            MobileAlertEventItem(
                hostID: ids[3].uuidString, hostName: "tok-edge-gateway",
                metric: "offline", kind: "triggered", value: nil, threshold: 30,
                message: "组网节点已断开连接超过 30 秒", sampledAt: nowMs - 180_000
            ),
            MobileAlertEventItem(
                hostID: ids[1].uuidString, hostName: "sg-core-db-primary",
                metric: "cpu", kind: "recovered", value: 34.2, threshold: 85,
                message: "CPU 已回落至恢复水位 34.2%", sampledAt: nowMs - 920_000
            ),
        ]
    }
}
