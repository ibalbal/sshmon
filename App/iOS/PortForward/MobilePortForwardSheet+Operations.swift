import Foundation
import SSHMonCore
import SwiftUI

// MARK: - Port-Forward Sync, Collision Fallback & Persistence Operations

extension MobilePortForwardSheet {
    func statusColor(for status: SSHPortForwardStatus?, enabled: Bool) -> Color {
        guard enabled else { return MobilePalette.muted }
        switch status?.state {
        case .active: return MobilePalette.pulse
        case .error: return MobilePalette.coral
        default: return MobilePalette.amber
        }
    }

    func resolvedBoundPort(status: SSHPortForwardStatus?, fallback: Int) -> Int {
        if let addr = status?.boundAddress,
           let colon = addr.lastIndex(of: ":"),
           let parsed = Int(addr[addr.index(after: colon)...]),
           parsed > 0 {
            return parsed
        }
        return fallback
    }

    func loadSavedSSHRules() {
        guard !isZeroSSHDMesh,
              let data = UserDefaults.standard.data(forKey: rulesPersistenceKey),
              let saved = try? JSONDecoder().decode([SSHPortForwardRule].self, from: data) else { return }
        sshRules = saved
    }

    func persistSSHRules() {
        if let data = try? JSONEncoder().encode(sshRules) {
            UserDefaults.standard.set(data, forKey: rulesPersistenceKey)
        }
    }

    func refreshStatuses() async {
        if isZeroSSHDMesh {
            meshForwards = await MobileBridgeClient.shared.listMeshLocalForwards(peerID: peerNodeID)
            MobileLifecycleCoordinator.shared.setKeyedMeshDemand(key: meshDemandKey, active: !meshForwards.isEmpty)
        } else {
            sshStatuses = await MobileBridgeClient.shared.listSSHPortForwards(serverID: sshConfig.identifier)
            if !sshRules.isEmpty && sshStatuses.isEmpty {
                await syncSSHRules()
            } else if transport.requiresPeerNode {
                MobileLifecycleCoordinator.shared.setKeyedMeshDemand(key: meshDemandKey, active: sshRules.contains(where: \.enabled))
            }
        }
    }

    func quickForwardAndPreview(remotePort: Int) async {
        errorMessage = ""
        isSyncing = true
        defer { isSyncing = false }

        if isZeroSSHDMesh {
            guard let peerID = peerNodeID, !peerID.isEmpty else {
                errorMessage = "缺少组网节点 ID"
                return
            }
            if meshForwards.isEmpty {
                meshForwards = await MobileBridgeClient.shared.listMeshLocalForwards(peerID: peerID)
            }
            if let existing = meshForwards.first(where: { $0.peerNodeId == peerID && $0.remotePort == remotePort }),
               let url = URL(string: existing.localUrl) {
                MobileLifecycleCoordinator.shared.setKeyedMeshDemand(key: meshDemandKey, active: true)
                previewWebURL = IdentifiableWebURL(url: url)
                return
            }
            MobileLifecycleCoordinator.shared.setKeyedMeshDemand(key: meshDemandKey, active: true)
            do {
                let fwd: MobileMeshLocalForwardItem
                if let exact = try? await MobileBridgeClient.shared.startMeshLocalForward(
                    peerID: peerID, remotePort: remotePort, localPort: remotePort
                ) {
                    fwd = exact
                } else {
                    // Local port already occupied (e.g. another peer bound `:5173`): fall back to ephemeral port `0`
                    fwd = try await MobileBridgeClient.shared.startMeshLocalForward(
                        peerID: peerID, remotePort: remotePort, localPort: 0
                    )
                }
                meshForwards = await MobileBridgeClient.shared.listMeshLocalForwards(peerID: peerID)
                if let url = URL(string: fwd.localUrl) {
                    previewWebURL = IdentifiableWebURL(url: url)
                }
            } catch {
                errorMessage = error.localizedDescription
                MobileLifecycleCoordinator.shared.setKeyedMeshDemand(key: meshDemandKey, active: !meshForwards.isEmpty)
            }
            return
        }

        if !sshRules.contains(where: { $0.kind == .local && $0.targetPort == remotePort && $0.enabled }) {
            sshRules.append(SSHPortForwardRule(
                enabled: true, label: "Local :\(remotePort)", kind: .local,
                bindHost: "127.0.0.1", bindPort: remotePort, targetHost: "127.0.0.1", targetPort: remotePort
            ))
            persistSSHRules()
        }
        await syncSSHRules()
        guard errorMessage.isEmpty,
              let matchedRule = sshRules.first(where: { $0.kind == .local && $0.targetPort == remotePort && $0.enabled }) else {
            return
        }
        let status = sshStatuses.first(where: { $0.ruleId == matchedRule.id.uuidString })
        if let status, status.state == .error {
            errorMessage = status.error.isEmpty ? "端口转发监听失败" : status.error
            return
        }
        let boundPort = resolvedBoundPort(status: status, fallback: matchedRule.bindPort)
        if let url = URL(string: "http://127.0.0.1:\(boundPort)") {
            previewWebURL = IdentifiableWebURL(url: url)
        }
    }

    func addCustomForward() async {
        errorMessage = ""
        guard let lPort = Int(localPortInput), (1...65535).contains(lPort) else {
            errorMessage = "请输入有效的本机端口 (1–65535)"
            return
        }
        let rPort = Int(remotePortInput) ?? lPort

        if isZeroSSHDMesh {
            guard let peerID = peerNodeID, !peerID.isEmpty else {
                errorMessage = "缺少组网节点 ID"
                return
            }
            isSyncing = true
            defer { isSyncing = false }
            MobileLifecycleCoordinator.shared.setKeyedMeshDemand(key: meshDemandKey, active: true)
            do {
                _ = try await MobileBridgeClient.shared.startMeshLocalForward(peerID: peerID, remotePort: rPort, localPort: lPort)
                meshForwards = await MobileBridgeClient.shared.listMeshLocalForwards(peerID: peerID)
            } catch {
                errorMessage = error.localizedDescription
                MobileLifecycleCoordinator.shared.setKeyedMeshDemand(key: meshDemandKey, active: !meshForwards.isEmpty)
            }
            return
        }

        let rule = SSHPortForwardRule(
            enabled: true,
            label: ":\(lPort)",
            kind: newKind,
            bindHost: "127.0.0.1",
            bindPort: lPort,
            targetHost: remoteHostInput.trimmingCharacters(in: .whitespacesAndNewlines),
            targetPort: rPort
        )
        if let validation = rule.validationMessage {
            errorMessage = validation
            return
        }
        sshRules.append(rule)
        persistSSHRules()
        await syncSSHRules()
    }

    func removeSSHRule(id: UUID) async {
        sshRules.removeAll { $0.id == id }
        persistSSHRules()
        await syncSSHRules()
    }

    func syncSSHRules() async {
        isSyncing = true
        defer { isSyncing = false }
        let hasActiveRules = sshRules.contains(where: \.enabled)
        if transport.requiresPeerNode && hasActiveRules {
            MobileLifecycleCoordinator.shared.setKeyedMeshDemand(key: meshDemandKey, active: true)
        }
        do {
            sshStatuses = try await MobileBridgeClient.shared.syncSSHPortForwards(
                serverID: sshConfig.identifier,
                sshConfig: sshConfig,
                rules: sshRules
            )
            if transport.requiresPeerNode && !hasActiveRules {
                MobileLifecycleCoordinator.shared.setKeyedMeshDemand(key: meshDemandKey, active: false)
            }
        } catch {
            errorMessage = error.localizedDescription
            if transport.requiresPeerNode {
                MobileLifecycleCoordinator.shared.setKeyedMeshDemand(key: meshDemandKey, active: sshStatuses.contains(where: { $0.state == .active }))
            }
        }
    }

    func stopMeshForward(_ item: MobileMeshLocalForwardItem) async {
        do {
            meshForwards = try await MobileBridgeClient.shared.stopMeshLocalForward(forwardID: item.id)
            MobileLifecycleCoordinator.shared.setKeyedMeshDemand(key: meshDemandKey, active: !meshForwards.isEmpty)
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
