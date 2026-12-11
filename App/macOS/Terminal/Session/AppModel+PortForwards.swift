import Foundation
import SSHMonCore
import SSHMonSSHMac

extension AppModel {
    func portForwardStatuses(for serverID: UUID) -> [AirTTYForwardStatus] {
        portForwards.statuses[serverID] ?? []
    }

    func refreshPortForwardStatuses(for serverID: UUID) async {
        guard !isShuttingDown, let connectionService else { return }
        await portForwards.refresh(service: connectionService, for: serverID)
    }

    @discardableResult
    func syncPortForwards(
        for server: ServerDefinition, source: AirTTYPromptPresenter.Source
    ) async throws -> [AirTTYForwardStatus] {
        let service = try requireConnectionService()
        let rules = portForwards.rules(for: server)
        let target: AirTTYTarget?
        if rules.contains(where: \.enabled) {
            let configuration = try maintenanceConfiguration(
                for: server, useSavedCredentials: states[server.id]?.useSavedCredentials ?? true, interactive: true
            )
            requestConnectionNetworkAccess(for: configuration)
            target = try configuration.connectionTarget(peerNodeID: server.isPeerSelfHost ? server.peerNodeID : nil)
        } else {
            target = nil
        }
        do {
            return try await portForwards.sync(
                service: service, serverID: server.id, target: target, rules: rules,
                interactive: true, requestContext: .init(source: source)
            ).value
        } catch let error as AirTTYConnError {
            if source == .foreground {
                AirTTYConnectionPresentation.shared.reportOpenFailure(error, host: server.host, username: server.username)
            }
            throw error
        }
    }

    func existingActiveBoundLocalPort(for serverID: UUID, remotePort: Int) -> Int? {
        guard let server = states[serverID]?.server else { return nil }
        let statuses = portForwardStatuses(for: serverID)
        for rule in portForwards.rules(for: server) where rule.enabled && rule.kind == .local && rule.targetPort == remotePort {
            let host = rule.targetHost.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard ["127.0.0.1", "localhost", "::1"].contains(host),
                  let status = statuses.first(where: { $0.ruleID == rule.id.uuidString && $0.state == .active }),
                  let port = Self.parsePortFromBoundAddress(status.boundAddress) else { continue }
            return port
        }
        return nil
    }

    func establishEphemeralLocalPortForward(for serverID: UUID, ownerSessionID: UUID, remotePort: Int) async throws -> Int {
        guard (1...65_535).contains(remotePort) else {
            throw SSHError.invalidConfiguration("无效的远端端口：\(remotePort)")
        }
        if let port = existingActiveBoundLocalPort(for: serverID, remotePort: remotePort) { return port }
        guard let server = states[serverID]?.server else {
            throw SSHError.invalidConfiguration("未找到目标服务器配置")
        }
        let rule = SSHPortForwardRule(
            label: "终端一键转发 :\(remotePort)", bindPort: 0, targetPort: remotePort
        )
        portForwards.add(rule, serverID: serverID, owner: ownerSessionID)
        do {
            let statuses = try await syncPortForwards(for: server, source: .foreground)
            guard let status = statuses.first(where: { $0.ruleID == rule.id.uuidString }),
                  status.state == .active, let port = Self.parsePortFromBoundAddress(status.boundAddress) else {
                let message = statuses.first(where: { $0.ruleID == rule.id.uuidString })?.error ?? ""
                throw SSHError.invalidConfiguration(message.isEmpty ? "本地端口转发启动失败" : message)
            }
            return port
        } catch {
            portForwards.remove(rule, serverID: serverID, owner: ownerSessionID)
            throw error
        }
    }

    @discardableResult
    func cleanupEphemeralLocalPortForwards(for serverID: UUID, ownerSessionID: UUID) -> Task<Void, Never>? {
        guard portForwards.remove(owner: ownerSessionID, serverID: serverID),
              !isShuttingDown, let state = states[serverID] else { return nil }
        let generation = state.connectionGeneration
        return Task { [weak self, weak state] in
            guard let self, !self.isShuttingDown, let state, state.connectionGeneration == generation else { return }
            let server = state.server
            do {
                try await self.syncPortForwards(for: server, source: .background)
            } catch {
                self.states[serverID]?.diagnostic = SSHOutputSanitizer.clean(error.localizedDescription)
            }
        }
    }

    private static func parsePortFromBoundAddress(_ address: String) -> Int? {
        guard let suffix = address.split(separator: ":").last,
              let port = Int(suffix), (1...65_535).contains(port) else { return nil }
        return port
    }
}
