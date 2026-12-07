import Foundation
import Observation
import SSHMonCore
import SSHMonSSHMac

/// Syncs the macOS Workbench with the daemon's authoritative `agent.Broker` over `c.sock`.
/// Go `PolicyEngine` remains authoritative for silent auto-approvals (`#80`).
@MainActor
@Observable
final class WorkbenchBrokerCoordinator {
    struct ResolvedNodeTarget: Equatable, Sendable {
        let id: UUID
        let title: String
    }

    var brokerStatus: AgentBrokerStatus?
    var auditEntries: [CanonicalApprovalEnvelope] = []
    var isConnected = false
    var isLoadingAudit = false
    var lastError: String?
    var lastEventSeq: Int64 = 0

    @ObservationIgnored private let client: any AgentBrokerIPCClientProtocol
    @ObservationIgnored private unowned let state: WorkbenchState
    @ObservationIgnored private let isDemo: Bool
    @ObservationIgnored private let pollInterval: Duration
    @ObservationIgnored private let nodeResolver: @MainActor (String?) -> ResolvedNodeTarget
    @ObservationIgnored private var pollTask: Task<Void, Never>?
    @ObservationIgnored private var resolvingApprovalIDs: Set<String> = []
    @ObservationIgnored private var lastAuditSignature: String?

    init(
        client: any AgentBrokerIPCClientProtocol,
        state: WorkbenchState,
        isDemo: Bool,
        pollInterval: Duration = .milliseconds(1200),
        nodeResolver: @escaping @MainActor (String?) -> ResolvedNodeTarget = { _ in
            ResolvedNodeTarget(id: WorkbenchNodeItem.localMacNodeID, title: "This Mac")
        }
    ) {
        self.client = client
        self.state = state
        self.isDemo = isDemo
        self.pollInterval = pollInterval
        self.nodeResolver = nodeResolver
    }

    var isPolling: Bool { pollTask != nil }

    func start() {
        guard !isDemo, pollTask == nil else { return }
        pollTask = Task { [weak self] in
            guard let self else { return }
            await self.refreshNow()
            while !Task.isCancelled {
                do { try await Task.sleep(for: self.pollInterval) } catch { break }
                guard !Task.isCancelled else { break }
                await self.refreshNow()
            }
            self.pollTask = nil
        }
    }

    func stop() {
        pollTask?.cancel()
        pollTask = nil
    }

    func refreshNow() async {
        guard !isDemo else { return }
        do {
            let status = try await client.agentBrokerStatus(timeout: 2.0)
            let pending = try await client.agentPendingApprovals(sessionID: nil, workspaceID: nil, timeout: 2.0)
            let eventsResp = try await client.agentEvents(sinceSeq: lastEventSeq, limit: 100, sessionID: nil, timeout: 2.0)

            brokerStatus = status; isConnected = true; lastError = nil
            state.brokerConnected = true; state.brokerLastError = nil
            state.isBrokerAuthoritative = true
            state.autoApprovedCount = Int(min(status.autoApprovedCount, UInt64(Int.max)))

            reconcilePendingApprovals(pending)
            applyEvents(eventsResp)

            let sig = "\(status.autoApprovedCount):\(status.approvedCount ?? 0):\(status.deniedCount ?? 0):\(status.expiredCount ?? 0)"
            if state.auditSheetPresented || sig != lastAuditSignature {
                lastAuditSignature = sig
                await refreshAudit(limit: 100)
            }
        } catch is CancellationError {
            return
        } catch {
            isConnected = false
            state.brokerConnected = false
            let msg: String? = if case MeshIPCError.daemonUnavailable = error { nil } else { error.localizedDescription }
            lastError = msg
            state.brokerLastError = msg
        }
    }

    func refreshAudit(limit: Int = 100) async {
        guard !isDemo else { return }
        isLoadingAudit = true
        defer { isLoadingAudit = false }
        do {
            let resp = try await client.agentAudit(limit: limit, status: nil, timeout: 2.5)
            auditEntries = resp.entries
            state.auditEntries = resp.entries
            state.isBrokerAuthoritative = true
            state.autoApprovedCount = Int(min(resp.autoApprovedCount, UInt64(Int.max)))
            lastError = nil
            state.brokerLastError = nil
        } catch is CancellationError {
            return
        } catch {
            if case MeshIPCError.daemonUnavailable = error { return }
            lastError = error.localizedDescription
            state.brokerLastError = error.localizedDescription
        }
    }

    /// Forwards operator approval decision to `POST /v1/agent/approvals/resolve` (N8: Tier C never widens to workspace).
    @discardableResult
    func resolve(approval: WorkbenchPendingApproval, decision: WorkbenchApprovalDecision) async -> Bool {
        guard !isDemo, !approval.id.hasPrefix("probe-") else { return true }
        let safe: WorkbenchApprovalDecision = (decision == .allowWorkspace && !approval.allowsWorkspaceGrant) ? .allowOnce : decision
        let (allow, scope): (Bool, CanonicalApprovalScope) = switch safe {
        case .allowOnce: (true, .once)
        case .allowWorkspace: (true, .workspace)
        case .deny: (false, .once)
        }
        let payload = AgentApprovalResolveRequest(
            approvalId: approval.id, allow: allow, scope: scope,
            reason: allow ? "approved from macOS Workbench" : "denied from macOS Workbench",
            source: .userMac,
            decidedAtUnixMs: Int64(Date().timeIntervalSince1970 * 1000)
        )
        resolvingApprovalIDs.insert(approval.id)
        defer { resolvingApprovalIDs.remove(approval.id) }
        do {
            _ = try await client.resolveAgentApproval(payload, timeout: 5.0)
            lastError = nil; state.brokerLastError = nil
            await refreshAudit(limit: 100)
            return true
        } catch let MeshIPCError.apiError(code, _) where code == 404 || code == 409 || code == 410 {
            lastError = nil; state.brokerLastError = nil
            await refreshNow()
            return true
        } catch {
            lastError = error.localizedDescription
            state.brokerLastError = error.localizedDescription
            await refreshNow()
            return false
        }
    }

    func fetchSessionEnv(sessionID: UUID, workspaceRoot: String?) async -> [String: String] {
        guard !isDemo, brokerStatus?.enabled == true else { return [:] }
        let req = AgentSessionEnvRequest(sessionId: sessionID.uuidString, workspaceRoot: workspaceRoot)
        return (try? await client.agentSessionEnv(req, timeout: 0.35).env) ?? [:]
    }

    // MARK: - Canonical Mapping

    private func reconcilePendingApprovals(_ envelopes: [CanonicalApprovalEnvelope]) {
        let mapped = envelopes.compactMap { env -> WorkbenchPendingApproval? in
            guard !resolvingApprovalIDs.contains(env.approvalId) else { return nil }
            let target = nodeResolver(env.nodeId)
            let preview = [env.commandPreviewRedacted, env.targetPath.map { "\(env.toolName) \($0)" }]
                .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .first { !$0.isEmpty } ?? env.toolName
            return WorkbenchPendingApproval(
                id: env.approvalId,
                sessionID: Self.stableUUID(for: env.sessionId),
                nodeID: target.id, nodeTitle: target.title,
                agentKind: Self.mapAgentKind(env.agentKind) ?? .other,
                toolName: env.toolName, commandPreview: preview,
                targetPath: env.targetPath?.isEmpty == false ? env.targetPath : nil,
                riskTier: Self.mapPolicyTier(env.policyTier),
                createdAt: env.createdAt, expiresAt: env.expiresAt
            )
        }
        if state.pendingApprovals != mapped { state.pendingApprovals = mapped }
    }

    private func applyEvents(_ response: AgentEventsResponse) {
        if response.nextSeq > lastEventSeq { lastEventSeq = response.nextSeq }
        guard !response.events.isEmpty else { return }
        var touched = false
        for event in response.events {
            let sid = Self.stableUUID(for: event.sessionId)
            let mappedTurn = Self.mapTurnState(event.turnState)
            if let live = state.localPTYSessions[sid], live.turnState != mappedTurn {
                live.turnState = mappedTurn; touched = true
            }
            if let idx = state.localSessions.firstIndex(where: { $0.id == sid }) {
                let cur = state.localSessions[idx]
                if cur.turnState != mappedTurn {
                    state.localSessions[idx] = WorkbenchSessionItem(
                        id: cur.id, nodeID: cur.nodeID, title: cur.title, directory: cur.directory,
                        statusText: cur.statusText, isConnected: cur.isConnected, isDetached: cur.isDetached,
                        hasUnreadOutput: cur.hasUnreadOutput, isLocalScaffold: cur.isLocalScaffold,
                        launchCommand: cur.launchCommand,
                        agentKind: cur.agentKind ?? Self.mapAgentKind(event.agentKind),
                        turnState: mappedTurn, pendingApproval: cur.pendingApproval
                    )
                    touched = true
                }
            }
        }
        if touched { state.localPTYRevision &+= 1 }
    }

    static func stableUUID(for rawSessionID: String) -> UUID {
        if let parsed = UUID(uuidString: rawSessionID) { return parsed }
        var h1: UInt64 = 0xcbf29ce484222325, h2: UInt64 = 0x84222325cbf29ce4
        for byte in rawSessionID.utf8 {
            h1 = (h1 ^ UInt64(byte)) &* 0x100000001b3
            h2 = (h2 ^ UInt64(byte &+ 0x5a)) &* 0x100000001b3
        }
        var b = [UInt8](repeating: 0, count: 16)
        for i in 0..<8 {
            b[i] = UInt8((h1 >> (56 - i * 8)) & 0xff)
            b[8 + i] = UInt8((h2 >> (56 - i * 8)) & 0xff)
        }
        b[6] = (b[6] & 0x0f) | 0x40; b[8] = (b[8] & 0x3f) | 0x80
        return UUID(uuid: (b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7], b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15]))
    }

    private static func mapPolicyTier(_ tier: CanonicalPolicyTier) -> WorkbenchRiskTier {
        switch tier { case .tierAAuto: .tierA; case .tierBAsk: .tierB; case .tierCEscalate: .tierC }
    }
    private static func mapAgentKind(_ kind: CanonicalAgentKind) -> WorkbenchAgentKind? {
        switch kind {
        case .none: nil; case .claude: .claude; case .codex: .codex
        case .gemini: .gemini; case .agy: .agy; case .opencode: .opencode; case .other: .other
        }
    }
    private static func mapTurnState(_ state: CanonicalTurnState) -> WorkbenchTurnState {
        switch state {
        case .none, .idle: .idle; case .thinking, .toolRunning: .working
        case .waitingApproval: .waitingApproval; case .waitingInput: .waitingInput
        case .turnDone: .completed; case .error: .failed
        }
    }
}
