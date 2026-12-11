import Foundation
import Observation
import SSHMonCore

@MainActor
@Observable
final class AirTTYPortForwardStore {
    private struct Operation {
        let id: UUID
        let task: Task<[AirTTYForwardStatus], Error>
    }

    private(set) var statuses: [UUID: [AirTTYForwardStatus]] = [:]
    private(set) var errors: [UUID: String] = [:]
    @ObservationIgnored private var operations: [UUID: Operation] = [:]
    @ObservationIgnored private var ephemeral: [UUID: [UUID: [SSHPortForwardRule]]] = [:]

    func rules(for server: ServerDefinition) -> [SSHPortForwardRule] {
        server.portForwards + ephemeralRules(for: server.id)
    }

    func ephemeralRules(for serverID: UUID) -> [SSHPortForwardRule] {
        (ephemeral[serverID] ?? [:]).values.flatMap { $0 }
    }

    func add(_ rule: SSHPortForwardRule, serverID: UUID, owner: UUID) {
        ephemeral[serverID, default: [:]][owner, default: []].append(rule)
    }

    func remove(_ rule: SSHPortForwardRule, serverID: UUID, owner: UUID) {
        ephemeral[serverID]?[owner]?.removeAll { $0.id == rule.id }
    }

    func remove(owner: UUID, serverID: UUID) -> Bool {
        ephemeral[serverID]?.removeValue(forKey: owner)?.isEmpty == false
    }

    func discardEphemeral(serverID: UUID) {
        ephemeral.removeValue(forKey: serverID)
    }

    func sync(
        service: any ConnectionService, serverID: UUID, target: AirTTYTarget?,
        rules: [SSHPortForwardRule], interactive: Bool, requestContext: AirTTYConnectionRequestContext
    ) -> Task<[AirTTYForwardStatus], Error> {
        let specs = rules.map(\.connectionSpec)
        return submit(for: serverID) {
            try await service.syncForwards(
                serverID: serverID.uuidString, target: target, rules: specs,
                sessionID: nil, interactive: interactive, requestContext: requestContext
            )
        }
    }

    func refresh(service: any ConnectionService, for serverID: UUID) async {
        let task = submit(for: serverID) { try await service.forwardStatuses(serverID: serverID.uuidString) }
        _ = await task.result
    }

    private func submit(
        for serverID: UUID,
        _ request: @escaping @Sendable () async throws -> [AirTTYForwardStatus]
    ) -> Task<[AirTTYForwardStatus], Error> {
        let previous = operations[serverID]?.task
        let id = UUID()
        let task = Task { @MainActor [weak self] in
            _ = await previous?.result
            defer {
                if self?.operations[serverID]?.id == id { self?.operations.removeValue(forKey: serverID) }
            }
            do {
                let statuses = try await request()
                self?.statuses[serverID] = statuses
                self?.errors.removeValue(forKey: serverID)
                return statuses
            } catch {
                self?.errors[serverID] = SSHOutputSanitizer.clean(
                    (error as? AirTTYConnError)?.connectionPresentationMessage ?? error.localizedDescription
                )
                throw error
            }
        }
        operations[serverID] = Operation(id: id, task: task)
        return task
    }
}

private extension SSHPortForwardRule {
    var connectionSpec: ForwardSpec {
        let wireKind: AirTTYForwardKind = switch kind {
        case .local: .local
        case .remote: .remote
        case .dynamicSOCKS5: .dynamicSOCKS5
        case .localUnix: .localUnix
        case .remoteUnix: .remoteUnix
        }
        return ForwardSpec(
            id: id.uuidString, enabled: enabled, label: label, kind: wireKind,
            bindHost: bindHost, bindPort: bindPort, targetHost: targetHost, targetPort: targetPort,
            bindSocketPath: bindSocketPath.isEmpty ? nil : bindSocketPath,
            targetSocketPath: targetSocketPath.isEmpty ? nil : targetSocketPath
        )
    }
}
