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
        let cpu = state?.snapshot?.cpu?.overallPercent
            ?? (model.isDemo ? DemoServerProfile.resolve(for: server, demoMaximum: model.demoMaximum)?.cpu : nil)
        if let cpu, cpu >= model.services.options.cpuThreshold {
            return true
        }
        return false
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
