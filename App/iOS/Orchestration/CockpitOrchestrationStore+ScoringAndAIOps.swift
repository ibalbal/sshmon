import CryptoKit
import Foundation
import SSHMonCore
import SSHMonShared

/// Weighted `NodeDispatchScore` recomputation, `HandoffSuggestion` evaluation, and fail-closed
/// Ed25519 AIOps remediation approval/bracketed-paste helpers for `CockpitOrchestrationStore`.
@MainActor
public extension CockpitOrchestrationStore {
    /// Recomputes `NodeDispatchScore` for every host and updates proactive `HandoffSuggestion`.
    func recomputeNodeScores(
        hosts: [HostSnapshot],
        localServers: [ServerDefinition],
        peers: [MeshPeerRuntimeStatus],
        isDemoMode: Bool,
        batteryPercent: Int? = nil,
        onACPower: Bool = true,
        activeMinutes: Int = 0
    ) {
        var hostIDByNodeID: [String: UUID] = [:]
        var inputs: [NodeScoreInput] = []
        inputs.reserveCapacity(hosts.count)

        for host in hosts {
            let server = localServers.first(where: { $0.id == host.hostID })
            let peer = matchedPeer(for: host, server: server, peers: peers)
            let input = Self.makeScoreInput(host: host, server: server, peer: peer, isDemoMode: isDemoMode)
            hostIDByNodeID[input.nodeId] = host.hostID
            inputs.append(input)
        }

        let ranked = NodeDispatchScorer.rank(inputs, requireGpu: requireGpuScoring)
        rankedNodeScores = ranked
        var byUUID: [UUID: NodeScoreResult] = [:]
        byUUID.reserveCapacity(ranked.count)
        for item in ranked {
            if let uuid = hostIDByNodeID[item.nodeId] {
                byUUID[uuid] = item
            }
        }
        nodeScoresByHostID = byUUID

        if let current = selectedScoreSheet, let refreshed = byUUID[current.hostID] {
            selectedScoreSheet = NodeScoreSheetSelection(
                hostID: current.hostID,
                hostName: current.hostName,
                result: refreshed,
                requireGpu: requireGpuScoring
            )
        }

        let effectiveActive = (isDemoMode && activeMinutes == 0 && activeDAGRunCount > 0) ? 34 : activeMinutes
        handoffSuggestion = HandoffSuggestionEvaluator.evaluate(
            batteryPercent: batteryPercent,
            onACPower: onACPower,
            activeMinutes: effectiveActive,
            candidates: ranked,
            preserveOrderOnScoreTie: true
        )
    }

    /// Builds a fail-closed Tier C approval item for an AIOps fix command (never auto-executes).
    func makeApprovalItemForAIOpsFix(
        card: AIOpsDiagnosticCard,
        suggestion: AIOpsFixSuggestion,
        nonce: String = ""
    ) -> CockpitApprovalItem {
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        return CockpitApprovalItem(
            id: "aiops-\(card.id.prefix(12))-\(abs(suggestion.command.hashValue) % 100_000)",
            sessionID: "",
            nodeID: card.nodeId,
            nodeName: card.nodeId.isEmpty ? "This Mac" : card.nodeId,
            agentKind: .other,
            toolName: "aiops_remediation",
            commandPreviewRedacted: suggestion.command,
            riskLevel: suggestion.riskLevel == .low ? .medium : suggestion.riskLevel,
            policyTier: .tierCEscalate,
            nonce: nonce,
            status: .pending,
            createdAtUnixMs: nowMs,
            expiresAtUnixMs: nowMs + 300_000
        )
    }

    /// Requires explicit Ed25519 signature verification before pasting a suggested fix into a
    /// connected terminal via bracketed-paste (never sends Enter / zero silent execution).
    @discardableResult
    func signAndPasteAIOpsFix(
        card: AIOpsDiagnosticCard,
        suggestion: AIOpsFixSuggestion,
        to session: MobileTerminalSessionController?,
        authBundle: MobileAuthBundle?,
        deviceNodeID: String,
        privateKey: Curve25519.Signing.PrivateKey? = nil,
        stateDirectory: URL = MobileBridgeClient.defaultStateDirectoryURL()
    ) async -> Bool {
        guard suggestion.requiresEd25519Approval else {
            lastError = String(localized: "安全策略拒绝：缺少 Ed25519 审批标记。")
            return false
        }
        let command = suggestion.command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !command.isEmpty else { return false }

        let isAuthenticated = authBundle != nil
        let actor = deviceNodeID.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveActor = !actor.isEmpty
            ? actor
            : (isAuthenticated ? "" : MobileKeychainStore.shared.readOrCreateDeviceMachineID())
        do {
            _ = try ApprovalDecisionSigner.signDecision(
                approvalID: "aiops-\(card.id)",
                allow: true,
                requestedScope: .once,
                policyTier: .tierCEscalate,
                riskLevel: .high,
                nonce: UUID().uuidString.lowercased(),
                actorDeviceID: effectiveActor,
                reason: "aiops-bracketed-paste",
                privateKey: privateKey,
                requireRegisteredIdentity: isAuthenticated,
                stateDirectory: stateDirectory
            )
        } catch {
            lastError = error.localizedDescription
            return false
        }

        let delivered = await MobileDiffTerminalBridge.deliver(command, to: session)
        if delivered {
            lastError = ""
            showTransientFeedback(String(localized: "已签名并粘贴到终端（未自动回车，请核对后执行）。"))
            return true
        }
        lastError = String(localized: "未检测到支持括号粘贴的已连接终端，请先打开目标节点终端。")
        return false
    }

    private func matchedPeer(
        for host: HostSnapshot,
        server: ServerDefinition?,
        peers: [MeshPeerRuntimeStatus]
    ) -> MeshPeerRuntimeStatus? {
        if let pid = server?.peerNodeID, !pid.isEmpty {
            return peers.first(where: { $0.node.id == pid })
        }
        return peers.first(where: { DeterministicNodeUUID.uuid(forNodeID: $0.node.id) == host.hostID })
    }
}
