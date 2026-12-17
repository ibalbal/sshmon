import Foundation
import SSHMonCore
import SwiftUI

extension MobilePortForwardSheet {
    func statusColor(for status: AirTTYForwardStatus?, enabled: Bool) -> Color {
        guard enabled else { return MobilePalette.muted }
        switch status?.state {
        case .active: return MobilePalette.pulse
        case .authRequired: return MobilePalette.amber
        case .error: return MobilePalette.coral
        default: return MobilePalette.secondary
        }
    }

    func previewURL(for status: AirTTYForwardStatus?) -> URL? {
        guard let status, status.state == .active,
              let port = status.boundAddress.split(separator: ":").last.flatMap({ Int($0) }),
              (1...65535).contains(port) else { return nil }
        return URL(string: "http://127.0.0.1:\(port)")
    }

    func refreshForwards() async {
        guard !isSyncing else { return }
        isSyncing = true
        errorMessage = ""
        defer { isSyncing = false }
        do {
            if let data = UserDefaults.standard.data(forKey: rulesPersistenceKey) {
                rules = try JSONDecoder().decode([SSHPortForwardRule].self, from: data)
            }
            let service = try MobileBridgeClient.connectionClient()
            statuses = try await service.forwardStatuses(serverID: target.serverID)
            updateMeshDemand()
            if statuses.isEmpty, rules.contains(where: \.enabled) {
                try await sync(rules, using: service, source: .background)
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func quickForwardAndPreview(remotePort: Int) async {
        let matching = rules.first { $0.kind == .local && $0.targetPort == remotePort && $0.enabled }
        if let matching, let url = previewURL(for: statuses.first(where: { $0.ruleID == matching.id.uuidString })) {
            previewWebURL = IdentifiableWebURL(url: url)
            return
        }
        let rule = matching ?? SSHPortForwardRule(label: "Local :\(remotePort)", bindPort: 0, targetPort: remotePort)
        let updated = matching == nil ? rules + [rule] : rules
        guard await applyRules(updated) else { return }
        let status = statuses.first { $0.ruleID == rule.id.uuidString }
        if let url = previewURL(for: status) {
            previewWebURL = IdentifiableWebURL(url: url)
        } else if let status, !status.error.isEmpty {
            errorMessage = status.error
        } else {
            errorMessage = "本机转发尚未就绪。"
        }
    }

    func addCustomForward() async {
        let rule = SSHPortForwardRule(
            label: newKind.usesBindSocket ? bindSocketPath : ":\(localPortInput)",
            kind: newKind, bindPort: newKind.usesBindSocket ? 0 : (Int(localPortInput) ?? -1),
            targetHost: remoteHostInput.trimmingCharacters(in: .whitespacesAndNewlines),
            targetPort: newKind == .dynamicSOCKS5 ? 0 : (Int(remotePortInput) ?? -1),
            bindSocketPath: newKind.usesBindSocket ? bindSocketPath.trimmingCharacters(in: .whitespacesAndNewlines) : "",
            targetSocketPath: newKind.usesTargetSocket ? targetSocketPath.trimmingCharacters(in: .whitespacesAndNewlines) : ""
        )
        if let validation = rule.validationMessage {
            errorMessage = validation
            return
        }
        _ = await applyRules(rules + [rule])
    }

    func removeRule(id: UUID) async {
        _ = await applyRules(rules.filter { $0.id != id })
    }

    private func applyRules(_ updated: [SSHPortForwardRule]) async -> Bool {
        guard !isSyncing else { return false }
        isSyncing = true
        errorMessage = ""
        defer { isSyncing = false }
        do {
            try await sync(updated, using: MobileBridgeClient.connectionClient(), source: .foreground)
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    func sync(
        _ updated: [SSHPortForwardRule], using service: any ConnectionService, source: AirTTYPromptPresenter.Source
    ) async throws {
        let data = try JSONEncoder().encode(updated)
        let hasEnabledRules = updated.contains(where: \.enabled)
        let context = AirTTYConnectionRequestContext(source: source, owner: promptOwner)
        do {
            // Declare the bound revision. Only a directed credential prompt may read Keychain material.
            statuses = try await service.syncForwards(
                serverID: target.serverID,
                target: hasEnabledRules ? target : nil,
                rules: updated.map(ForwardSpec.init(rule:)),
                interactive: true,
                credentialSource: hasEnabledRules ? credentialSource : nil,
                mayAuthenticate: true,
                requestContext: context
            )
        } catch let error as AirTTYConnError {
            if source == .foreground {
                AirTTYConnectionPresentation.shared.reportOpenFailure(
                    error, host: target.host, username: target.username, owner: promptOwner
                )
            }
            throw error
        }
        rules = updated
        UserDefaults.standard.set(data, forKey: rulesPersistenceKey)
        updateMeshDemand()
    }

    private func updateMeshDemand() {
        guard target.peerNodeID != nil else { return }
        let active = statuses.contains { $0.state == .active || $0.state == .reconnecting }
        MobileLifecycleCoordinator.shared.setKeyedMeshDemand(key: "portforward:\(target.serverID)", active: active)
    }
}
