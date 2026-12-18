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

    func hasPendingOperation(for serverID: UUID) -> Bool { operations[serverID] != nil }

    /// Serialize revocation with listener updates, including any already queued sync.
    func disconnect(service: any ConnectionService, serverID: UUID, evict: Bool) -> Task<[AirTTYForwardStatus], Error> {
        discardEphemeral(serverID: serverID)
        return submit(for: serverID) {
            if evict { try await service.evictIdle(serverID: serverID.uuidString) }
            return try await service.syncForwards(
                serverID: serverID.uuidString, target: nil, rules: [], interactive: true,
                credentialSource: nil, mayAuthenticate: false, requestContext: .init(source: .background)
            )
        }
    }

    func sync(
        service: any ConnectionService, serverID: UUID, target: AirTTYConnectionTarget?,
        rules: [SSHPortForwardRule], interactive: Bool,
        credentialSource: (any AirTTYCredentialSource)?, mayAuthenticate: Bool = true,
        requestContext: AirTTYConnectionRequestContext
    ) -> Task<[AirTTYForwardStatus], Error> {
        let specs = rules.map(\.connectionSpec)
        return submit(for: serverID) {
            try await service.syncForwards(
                serverID: serverID.uuidString, target: target, rules: specs, interactive: interactive,
                credentialSource: credentialSource, mayAuthenticate: mayAuthenticate, requestContext: requestContext
            )
        }
    }

    /// Keep this in the same queue as successful edits. Enabled rules without a
    /// target revoke admission while existing streams finish on the old route.
    func failReplacement(
        service: any ConnectionService, serverID: UUID, rules: [SSHPortForwardRule], planningError: Error
    ) async {
        let specs = rules.map(\.connectionSpec)
        let task = submit(for: serverID) { [weak self] in
            do {
                _ = try await service.syncForwards(
                    serverID: serverID.uuidString, target: nil, rules: specs, interactive: false,
                    credentialSource: nil, mayAuthenticate: false, requestContext: .init(source: .background)
                )
            } catch let error as AirTTYConnError where error.code == .invalidRequest {
                // netd reports the missing target after draining the route.
            }
            let message = SSHOutputSanitizer.clean(planningError.localizedDescription)
            self?.statuses[serverID] = specs.map {
                AirTTYForwardStatus(ruleID: $0.id, state: $0.enabled ? .error : .stopped, error: $0.enabled ? message : "")
            }
            throw planningError
        }
        _ = await task.result
    }

    func refresh(service: any ConnectionService, for serverID: UUID) async {
        let task = submit(for: serverID) { try await service.forwardStatuses(serverID: serverID.uuidString) }
        _ = await task.result
    }

    private func submit(
        for serverID: UUID,
        _ request: @escaping @MainActor @Sendable () async throws -> [AirTTYForwardStatus]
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
