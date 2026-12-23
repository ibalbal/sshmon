import SSHMonShared
import Foundation
import Observation

@Observable
@MainActor
public final class AlertStore {
    private static let readIDsDefaultsKey = "ios.alerts.readEventIDs.v1"

    public var alertRules: MobileAlertRulesConfig = MobileAlertRulesConfig()
    public private(set) var alertEvents: [MobileAlertEventItem] = []
    public private(set) var readEventIDs: Set<String> = []
    public private(set) var isSavingRules: Bool = false
    public var alertFeedbackMessage: String = ""

    let defaults: AirTTYPreferences

    public init(defaults: AirTTYPreferences) {
        self.defaults = defaults
        if let saved = defaults.array(forKey: Self.readIDsDefaultsKey) as? [String] {
            readEventIDs = Set(saved)
        }
    }

    public var triggeredAlertCount: Int {
        alertEvents.filter { $0.isTriggered && !readEventIDs.contains($0.id) }.count
    }

    public func isRead(_ id: String) -> Bool {
        readEventIDs.contains(id)
    }

    public func markAsRead(_ id: String) {
        guard !readEventIDs.contains(id) else { return }
        readEventIDs.insert(id)
        persistReadIDs()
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
                if !readEventIDs.contains(Self.demoHistoricalReadEventID) {
                    readEventIDs.insert(Self.demoHistoricalReadEventID)
                }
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

    private func persistReadIDs() {
        let trimmed = Array(readEventIDs.prefix(200))
        defaults.set(trimmed, forKey: Self.readIDsDefaultsKey)
    }

    public static let demoHistoricalReadEventID = "demo-alert-earlier-mysql-disk"

    public static func demoAlertEvents(now: Date = Date()) -> [MobileAlertEventItem] {
        let ids = FleetStore.demoIDs
        func ms(_ delta: TimeInterval) -> Int64 {
            Int64(now.addingTimeInterval(delta).timeIntervalSince1970 * 1000)
        }
        return [
            // 今天
            MobileAlertEventItem(
                id: "demo-alert-today-prod-cpu",
                hostID: ids[0].uuidString, hostName: "prod-01",
                metric: "cpu", kind: "triggered", value: 94, threshold: 90,
                message: "CPU 94%（阈值 90%）", sampledAt: ms(-120)
            ),
            MobileAlertEventItem(
                id: "demo-alert-today-staging-offline",
                hostID: ids[5].uuidString, hostName: "staging",
                metric: "offline", kind: "triggered", value: nil, threshold: 120,
                message: "离线 5 分钟", sampledAt: ms(-300)
            ),
            MobileAlertEventItem(
                id: "demo-alert-today-worker-recovered",
                hostID: ids[2].uuidString, hostName: "worker-01",
                metric: "memory", kind: "recovered", value: 61, threshold: 90,
                message: "内存已恢复 · 61%", sampledAt: ms(-10_200)
            ),
            // 更早
            MobileAlertEventItem(
                id: "demo-alert-earlier-mysql-recovered",
                hostID: ids[1].uuidString, hostName: "mysql-01",
                metric: "disk", kind: "recovered", value: 40, threshold: 90,
                message: "磁盘已恢复 · 40%", sampledAt: ms(-86_400)
            ),
            MobileAlertEventItem(
                id: demoHistoricalReadEventID,
                hostID: ids[1].uuidString, hostName: "mysql-01",
                metric: "disk", kind: "triggered", value: 91, threshold: 90,
                message: "磁盘 91%（阈值 90%）", sampledAt: ms(-90_000)
            ),
            MobileAlertEventItem(
                id: "demo-alert-earlier-edge-offline",
                hostID: ids[3].uuidString, hostName: "edge-gw",
                metric: "offline", kind: "recovered", value: nil, threshold: 120,
                message: "离线 3 分钟，已恢复", sampledAt: ms(-3 * 86_400)
            ),
        ]
    }

    #if DEBUG
    public func configureForPreview(
        events: [MobileAlertEventItem],
        rules: MobileAlertRulesConfig = MobileAlertRulesConfig(offlineSeconds: 120),
        readIDs: Set<String> = []
    ) {
        self.alertEvents = events
        self.alertRules = rules
        self.readEventIDs = readIDs
    }
    #endif
}
