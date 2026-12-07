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

    struct TrackedMeshForward: Equatable, Sendable {
        let ownerSessionID: UUID
        let serverID: UUID
        let peerNodeID: String
        let remotePort: Int
        let localPort: Int
        let forwardID: String
    }

    static let shared = EphemeralPortForwardRegistry()

    private var storage: [ObjectIdentifier: [UUID: [TrackedRule]]] = [:]
    private var meshStorage: [ObjectIdentifier: [UUID: [TrackedMeshForward]]] = [:]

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

    // MARK: - Ephemeral Mesh Direct Forwards

    func meshForwards(for serverID: UUID, model: AnyObject) -> [TrackedMeshForward] {
        meshStorage[ObjectIdentifier(model)]?[serverID] ?? []
    }

    func upsertMeshForward(_ forward: TrackedMeshForward, model: AnyObject) {
        let key = ObjectIdentifier(model)
        var byServer = meshStorage[key] ?? [:]
        var list = byServer[forward.serverID] ?? []
        list.removeAll {
            ($0.ownerSessionID == forward.ownerSessionID && $0.remotePort == forward.remotePort)
                || $0.localPort == forward.localPort
        }
        list.append(forward)
        byServer[forward.serverID] = list
        meshStorage[key] = byServer
    }

    func removeAllMeshForwards(ownerSessionID: UUID, for serverID: UUID, model: AnyObject) -> [TrackedMeshForward] {
        let key = ObjectIdentifier(model)
        guard var byServer = meshStorage[key], var list = byServer[serverID] else { return [] }
        let removed = list.filter { $0.ownerSessionID == ownerSessionID }
        guard !removed.isEmpty else { return [] }
        list.removeAll { $0.ownerSessionID == ownerSessionID }
        if list.isEmpty {
            byServer.removeValue(forKey: serverID)
        } else {
            byServer[serverID] = list
        }
        meshStorage[key] = byServer.isEmpty ? nil : byServer
        return removed
    }

    func clearServerMeshForwards(_ serverID: UUID, model: AnyObject) -> [TrackedMeshForward] {
        let key = ObjectIdentifier(model)
        guard var byServer = meshStorage[key], let removed = byServer.removeValue(forKey: serverID) else {
            return []
        }
        meshStorage[key] = byServer.isEmpty ? nil : byServer
        return removed
    }
}
