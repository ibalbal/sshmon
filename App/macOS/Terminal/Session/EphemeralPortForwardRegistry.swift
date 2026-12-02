import Foundation
import SSHMonCore

/// Tracks active 1-click ephemeral localhost port-forward rules per `(AppModel, serverID, ownerSessionID)`
/// so opening multiple localhost ports on the same server preserves all active tunnels in `syncPortForwards`,
/// and user-initiated session disconnect tears down only that session's ephemeral tunnels cleanly.
@MainActor
final class EphemeralPortForwardRegistry {
    struct TrackedRule: Equatable, Sendable {
        let ownerSessionID: UUID
        let serverID: UUID
        let rule: SSHPortForwardRule
    }

    static let shared = EphemeralPortForwardRegistry()

    private var storage: [ObjectIdentifier: [UUID: [TrackedRule]]] = [:]

    init() {}

    func rules(for serverID: UUID, model: AnyObject) -> [SSHPortForwardRule] {
        let key = ObjectIdentifier(model)
        return storage[key]?[serverID]?.map(\.rule) ?? []
    }

    func upsert(
        rule: SSHPortForwardRule,
        for serverID: UUID,
        ownerSessionID: UUID,
        model: AnyObject
    ) {
        let key = ObjectIdentifier(model)
        var byServer = storage[key] ?? [:]
        var list = byServer[serverID] ?? []
        list.removeAll {
            $0.rule.id == rule.id || ($0.ownerSessionID == ownerSessionID && $0.rule.targetPort == rule.targetPort)
        }
        list.append(TrackedRule(ownerSessionID: ownerSessionID, serverID: serverID, rule: rule))
        byServer[serverID] = list
        storage[key] = byServer
    }

    func remove(ruleID: UUID, for serverID: UUID, model: AnyObject) {
        let key = ObjectIdentifier(model)
        guard var byServer = storage[key], var list = byServer[serverID] else { return }
        list.removeAll { $0.rule.id == ruleID }
        if list.isEmpty {
            byServer.removeValue(forKey: serverID)
        } else {
            byServer[serverID] = list
        }
        storage[key] = byServer.isEmpty ? nil : byServer
    }

    @discardableResult
    func removeAll(ownerSessionID: UUID, for serverID: UUID, model: AnyObject) -> Bool {
        let key = ObjectIdentifier(model)
        guard var byServer = storage[key], var list = byServer[serverID] else { return false }
        let before = list.count
        list.removeAll { $0.ownerSessionID == ownerSessionID }
        guard list.count != before else { return false }
        if list.isEmpty {
            byServer.removeValue(forKey: serverID)
        } else {
            byServer[serverID] = list
        }
        storage[key] = byServer.isEmpty ? nil : byServer
        return true
    }

    func clearServer(_ serverID: UUID, model: AnyObject) {
        let key = ObjectIdentifier(model)
        guard var byServer = storage[key] else { return }
        byServer.removeValue(forKey: serverID)
        storage[key] = byServer.isEmpty ? nil : byServer
    }
}
