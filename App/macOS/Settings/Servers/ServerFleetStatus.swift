import Foundation
import SSHMonCore

/// Shared status and filter predicates for the Settings server fleet sidebar and list.
@MainActor
enum ServerFleetStatus {
    static func isOnline(_ server: ServerDefinition, in model: AppModel) -> Bool {
        let state = model.states[server.id]
        if state?.isMonitoring == true { return true }
        if model.isDemo,
           state?.snapshot == nil,
           state?.connecting != true,
           state?.hostKeyChanged != true,
           let demo = DemoServerProfile.resolve(for: server, demoMaximum: model.demoMaximum) {
            return demo.online
        }
        return false
    }

    static func isAttention(_ server: ServerDefinition, in model: AppModel) -> Bool {
        let state = model.states[server.id]
        if state?.hostKeyChanged == true || !(state?.alertMessage.isEmpty ?? true) {
            return true
        }
        let cpu = utilization(server, memory: false, in: model) ?? 0
        let memory = utilization(server, memory: true, in: model) ?? 0
        return cpu >= model.services.options.cpuThreshold || memory >= model.services.options.memoryThreshold
    }

    static func utilization(_ server: ServerDefinition, memory: Bool, in model: AppModel) -> Double? {
        guard isOnline(server, in: model) else { return nil }
        let snapshot = model.states[server.id]?.snapshot
        let demo = model.isDemo && snapshot == nil ? DemoServerProfile.resolve(for: server, demoMaximum: model.demoMaximum) : nil
        let value = memory ? (snapshot?.memory?.usedPercent ?? demo?.memory) : (snapshot?.cpu?.overallPercent ?? demo?.cpu)
        return value.flatMap { $0.isFinite ? $0 : nil }
    }

    static func isOffline(_ server: ServerDefinition, in model: AppModel) -> Bool {
        !isOnline(server, in: model) && model.states[server.id]?.connecting != true
    }

    static func onlineCount(in model: AppModel) -> Int {
        model.servers.filter { isOnline($0, in: model) }.count
    }

    static func attentionCount(in model: AppModel) -> Int {
        model.servers.filter { isAttention($0, in: model) }.count
    }

    static func offlineCount(in model: AppModel) -> Int {
        model.servers.filter { isOffline($0, in: model) }.count
    }

    static func isSelectedServerOnline(in model: AppModel) -> Bool {
        if model.isMonitoring { return true }
        if let selected = model.selectedServer { return isOnline(selected, in: model) }
        return false
    }
}
