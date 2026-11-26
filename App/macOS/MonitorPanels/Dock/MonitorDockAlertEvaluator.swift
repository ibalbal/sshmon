import Foundation
import SSHMonCore

@MainActor
struct MonitorDockAlertEvaluator {
    static func isHostAlert(state: HostState, isDemo: Bool = false, at date: Date) -> Bool {
        let stale = !isDemo && !state.isDemo && state.isMonitoring && state.isStale(at: date)
        return !state.alertMessage.isEmpty || stale
    }

    static func staleHostIDs(
        servers: [ServerDefinition],
        states: [UUID: HostState],
        isDemo: Bool,
        at date: Date
    ) -> Set<UUID> {
        guard !isDemo else { return [] }
        var ids = Set<UUID>()
        for server in servers {
            if let state = states[server.id], !state.isDemo, state.isMonitoring, state.isStale(at: date) {
                ids.insert(server.id)
            }
        }
        return ids
    }

    static func alertCount(
        servers: [ServerDefinition],
        states: [UUID: HostState],
        isDemo: Bool,
        at date: Date
    ) -> Int {
        servers.reduce(into: 0) { count, server in
            guard let state = states[server.id] else { return }
            if isHostAlert(state: state, isDemo: isDemo, at: date) {
                count += 1
            }
        }
    }
}
