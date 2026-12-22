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

    /// Strips complete ANSI CSI/OSC/DCS/ESC sequences (incl. `ESC[200~`/`ESC[201~` & 8-bit `0x9B` CSI)
    /// and fails closed (`nil`) on any embedded newline (`\r`/`\n`), C0/DEL/C1 control scalar,
    /// `U+2028`/`U+2029` line separator, bidi override/isolate, or empty result.
    nonisolated static func sanitizeAIOpsFixCommand(_ raw: String) -> String? {
        let scalars = Array(raw.unicodeScalars)
        var cleaned: [Unicode.Scalar] = []
        cleaned.reserveCapacity(scalars.count)
        var i = 0
        while i < scalars.count {
            let v = scalars[i].value
            if v == 0x1B {
                i += 1
                guard i < scalars.count else { break }
                let next = scalars[i].value
                if next == 0x5B { // CSI: ESC [ params intermediates final
                    i += 1
                    while i < scalars.count && !(0x40...0x7E).contains(scalars[i].value) { i += 1 }
                    if i < scalars.count { i += 1 }
                } else if next == 0x5D || next == 0x50 || next == 0x58 || next == 0x5E || next == 0x5F {
                    // OSC / DCS / SOS / PM / APC terminated by BEL or ST (ESC \)
                    i += 1
                    while i < scalars.count {
                        let c = scalars[i].value
                        if c == 0x07 { i += 1; break }
                        if c == 0x1B, i + 1 < scalars.count, scalars[i + 1].value == 0x5C { i += 2; break }
                        i += 1
                    }
                } else if (0x20...0x7E).contains(next) {
                    i += 1
                }
                continue
            }
            if v == 0x9B { // 8-bit CSI
                i += 1
                while i < scalars.count && !(0x40...0x7E).contains(scalars[i].value) { i += 1 }
                if i < scalars.count { i += 1 }
                continue
            }
            if v == 0x9D { // 8-bit OSC
                i += 1
                while i < scalars.count {
                    let c = scalars[i].value
                    if c == 0x07 || c == 0x9C { i += 1; break }
                    if c == 0x1B, i + 1 < scalars.count, scalars[i + 1].value == 0x5C { i += 2; break }
                    i += 1
                }
                continue
            }
            cleaned.append(scalars[i])
            i += 1
        }
        for s in cleaned {
            let v = s.value
            if v < 0x20 || v == 0x7F || (0x80...0x9F).contains(v)
                || v == 0x2028 || v == 0x2029
                || (0x202A...0x202E).contains(v) || (0x2066...0x2069).contains(v) || v == 0xFEFF {
                return nil
            }
        }
        let result = String(String.UnicodeScalarView(cleaned)).trimmingCharacters(in: .whitespaces)
        return result.isEmpty ? nil : result
    }

    /// Builds a fail-closed Tier C approval item for an AIOps fix command (never auto-executes).
    func makeApprovalItemForAIOpsFix(
        card: AIOpsDiagnosticCard,
        suggestion: AIOpsFixSuggestion,
        nonce: String = ""
    ) -> CockpitApprovalItem {
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let suffix = suggestion.command.hashValue.magnitude % 100_000
        let safeCommand = Self.sanitizeAIOpsFixCommand(suggestion.command)
            ?? String(localized: "[已拦截含换行或非法控制字符的命令]")
        return CockpitApprovalItem(
            id: "aiops-\(card.id.prefix(12))-\(suffix)",
            sessionID: "",
            nodeID: card.nodeId,
            nodeName: card.nodeId.isEmpty ? "This Mac" : card.nodeId,
            agentKind: .other,
            toolName: "aiops_remediation",
            commandPreviewRedacted: safeCommand,
            riskLevel: suggestion.riskLevel == .low ? .medium : suggestion.riskLevel,
            policyTier: .tierCEscalate,
            nonce: nonce,
            status: .pending,
            createdAtUnixMs: nowMs,
            expiresAtUnixMs: nowMs + 300_000
        )
    }

    /// Exact node-endpoint predicate shared by session discovery and `signAndPasteAIOpsFix`:
    /// matches `peerNodeID` strictly and excludes `.subnet` gateways and jump chains whose endpoint is another host.
    internal static func sessionMatchesAIOpsNode(
        _ session: any MobileTerminalSessionDriving,
        nodeID rawNodeID: String
    ) -> Bool {
        let targetNodeID = rawNodeID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !targetNodeID.isEmpty else { return false }
        return session.peerNodeID == targetNodeID
            && session.target.peerService != .subnet
            && session.target.jumpChain?.isEmpty != false
    }

    /// Resolves a connected, writable terminal session for an AIOps card strictly by exact `peerNodeID`.
    /// Never matches by mutable tab title and excludes `.subnet` gateways / jump chains whose endpoint is another host.
    internal static func matchingConnectedSession<S: MobileTerminalSessionDriving>(
        forNodeID rawNodeID: String,
        in sessions: [S]
    ) -> S? {
        sessions.first { sess in
            sess.isConnectedAndControlConfirmed
                && sess.writeTarget != nil
                && !sess.isPTYInputLocked
                && sessionMatchesAIOpsNode(sess, nodeID: rawNodeID)
        }
    }

    /// Requires explicit Ed25519 signature verification before pasting a suggested fix into a
    /// connected terminal via `TerminalSessionCore.deliver` (never sends Enter / zero silent execution).
    /// Callers MUST pass the `writeTarget` captured when confirmation opened.
    @discardableResult
    internal func signAndPasteAIOpsFix(
        card: AIOpsDiagnosticCard,
        suggestion: AIOpsFixSuggestion,
        to session: (any MobileTerminalSessionDriving)?,
        writeTarget: TerminalWriteTarget,
        authBundle: MobileAuthBundle?,
        deviceNodeID: String,
        privateKey: Curve25519.Signing.PrivateKey? = nil,
        stateDirectory: URL = MobileBridgeClient.defaultStateDirectoryURL()
    ) async -> Bool {
        guard suggestion.requiresEd25519Approval else {
            lastError = String(localized: "安全策略拒绝：缺少 Ed25519 审批标记。")
            return false
        }
        guard let command = Self.sanitizeAIOpsFixCommand(suggestion.command) else {
            lastError = String(localized: "安全策略拒绝：建议命令包含多行换行或非法控制字符。")
            return false
        }

        guard let session, Self.sessionMatchesAIOpsNode(session, nodeID: card.nodeId) else {
            lastError = String(localized: "该节点没有已连接的终端")
            return false
        }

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

        if session.isPTYInputLocked {
            lastError = String(localized: "当前共享会话或旁观态已锁定终端输入，无法粘贴命令。")
            return false
        }
        let deliveryResult = await MobileDiffTerminalBridge.deliverResult(command, to: session, target: writeTarget)
        switch deliveryResult {
        case .written(let bytes) where bytes > 0:
            lastError = ""
            showTransientFeedback(String(localized: "已签名并发送到终端通道（未自动回车，请核对后执行）。"))
            return true
        case .written:
            lastError = String(localized: "命令为空，未发送到终端。")
            return false
        case .rejected(.staleGeneration), .rejected(.wrongSession):
            lastError = String(localized: "会话已变化，未执行")
            return false
        case .rejected(.notAttached):
            if case .attached = session.state.link {
                lastError = String(localized: "会话已变化，未执行")
            } else {
                lastError = String(localized: "该节点没有已连接的终端")
            }
            return false
        case .rejected(.bracketedPasteRequired):
            lastError = String(localized: "目标终端未开启括号粘贴模式，已取消粘贴。")
            return false
        case .rejected(.notWritable):
            lastError = String(localized: "当前终端无写入权限，无法粘贴命令。")
            return false
        case .rejected(.queueFull):
            lastError = String(localized: "终端输入缓冲已满，请稍后重试。")
            return false
        case .rejected:
            lastError = String(localized: "该节点没有已连接的终端")
            return false
        case .indeterminate(let error):
            lastError = String(localized: "发送结果未确认（\(error.localizedDescription)），请先检查终端状态。")
            return false
        }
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
