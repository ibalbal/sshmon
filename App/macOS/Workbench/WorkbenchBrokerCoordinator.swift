import Foundation
import Observation
import SSHMonCore
import SSHMonSSHMac

/// Syncs the macOS Workbench with the daemon's authoritative `agent.Broker` over `c.sock`.
/// Go `PolicyEngine` remains authoritative for silent auto-approvals (`#80`).
@MainActor
@Observable
final class WorkbenchBrokerCoordinator {
    struct ResolvedNodeTarget: Equatable, Sendable { let id: UUID; let title: String }

    var brokerStatus: AgentBrokerStatus?
    var auditEntries: [CanonicalApprovalEnvelope] = []
    var isConnected = false
    var isLoadingAudit = false
    var lastError: String?
    var lastEventSeq: Int64 = 0

    @ObservationIgnored private let client: any AgentBrokerIPCClientProtocol
    @ObservationIgnored private weak var state: WorkbenchAppState?
    @ObservationIgnored private let isDemo: Bool
    @ObservationIgnored private let isAuditPresented: @MainActor () -> Bool
    @ObservationIgnored private let pollInterval: Duration
    @ObservationIgnored private let nodeResolver: @MainActor (String?) -> ResolvedNodeTarget
    @ObservationIgnored private let pollBox = CoordinatorPollBox()
    @ObservationIgnored private var resolvingApprovalIDs: Set<String> = []
    @ObservationIgnored private var lastAuditSignature: String?
    @ObservationIgnored private var hasAttemptedInitialAuditLoad = false
    @ObservationIgnored private var statusError: String?
    @ObservationIgnored private var auditError: String?

    init(
        client: any AgentBrokerIPCClientProtocol,
        state: WorkbenchAppState,
        isDemo: Bool,
        isAuditPresented: @escaping @MainActor () -> Bool,
        pollInterval: Duration = .milliseconds(1200),
        nodeResolver: @escaping @MainActor (String?) -> ResolvedNodeTarget = { _ in
            ResolvedNodeTarget(id: WorkbenchNodeItem.localMacNodeID, title: "This Mac")
        }
    ) {
        self.client = client; self.state = state; self.isDemo = isDemo
        self.isAuditPresented = isAuditPresented
        self.pollInterval = pollInterval; self.nodeResolver = nodeResolver
    }

    deinit { pollBox.cancelAll() }

    var isPolling: Bool { pollBox.isActive }

    func start() {
        guard !isDemo, !pollBox.isActive else { return }
        let generation = pollBox.nextGeneration(), interval = pollInterval
        let task = Task { [weak self] in
            defer { self?.pollBox.clearIfGeneration(generation) }
            while !Task.isCancelled {
                guard let self else { return }
                await self.refreshNow()
                guard !Task.isCancelled else { return }
                do { try await Task.sleep(for: interval) } catch { return }
            }
        }
        pollBox.install(task, generation: generation)
    }

    func stop() { pollBox.cancelAll() }

    func refreshNow() async {
        guard !isDemo, !Task.isCancelled else { return }
        do {
            let status = try await client.agentBrokerStatus(timeout: 2.0)
            guard !Task.isCancelled else { return }
            let pending = try await client.agentPendingApprovals(sessionID: nil, workspaceID: nil, timeout: 2.0)
            guard !Task.isCancelled else { return }
            let eventsResp = try await client.agentEvents(sinceSeq: lastEventSeq, limit: 100, sessionID: nil, timeout: 2.0)
            guard !Task.isCancelled, let state else { return }

            if brokerStatus != status { brokerStatus = status }
            if !isConnected { isConnected = true }
            statusError = nil
            if !state.brokerConnected { state.brokerConnected = true }
            if !state.isBrokerAuthoritative { state.isBrokerAuthoritative = true }
            let nextAutoApprovedCount = Int(min(status.autoApprovedCount, UInt64(Int.max)))
            if state.autoApprovedCount != nextAutoApprovedCount {
                state.autoApprovedCount = nextAutoApprovedCount
            }

            reconcilePendingApprovals(pending, into: state)
            applyEvents(eventsResp, into: state)

            let sig = "\(status.autoApprovedCount):\(status.approvedCount ?? 0):\(status.deniedCount ?? 0):\(status.expiredCount ?? 0)"
            if isAuditPresented() || sig != lastAuditSignature {
                lastAuditSignature = sig
                await refreshAudit(limit: 100, showLoadingIndicator: !hasAttemptedInitialAuditLoad)
            } else {
                syncPublishedError()
            }
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled else { return }
            if isConnected { isConnected = false }
            if state?.brokerConnected == true { state?.brokerConnected = false }
            if case MeshIPCError.daemonUnavailable = error {
                statusError = nil
                auditError = nil
                syncPublishedError()
                if lastEventSeq != 0 { lastEventSeq = 0 }
                lastAuditSignature = nil
                hasAttemptedInitialAuditLoad = false
            } else {
                statusError = error.localizedDescription
                syncPublishedError()
            }
        }
    }

    private func syncPublishedError() {
        let next = statusError ?? auditError
        if lastError != next { lastError = next }
        if state?.brokerLastError != next { state?.brokerLastError = next }
    }

    func refreshAudit(limit: Int = 100, showLoadingIndicator: Bool = true) async {
        guard !isDemo, !Task.isCancelled else { return }
        if showLoadingIndicator && !isLoadingAudit { isLoadingAudit = true }
        defer {
            hasAttemptedInitialAuditLoad = true
            if showLoadingIndicator && isLoadingAudit { isLoadingAudit = false }
        }
        do {
            let resp = try await client.agentAudit(limit: limit, status: nil, timeout: 2.5)
            guard !Task.isCancelled, let state else { return }
            if auditEntries != resp.entries { auditEntries = resp.entries }
            if state.auditEntries != resp.entries { state.auditEntries = resp.entries }
            if !state.isBrokerAuthoritative { state.isBrokerAuthoritative = true }
            let nextAutoApprovedCount = Int(min(resp.autoApprovedCount, UInt64(Int.max)))
            if state.autoApprovedCount != nextAutoApprovedCount {
                state.autoApprovedCount = nextAutoApprovedCount
            }
            auditError = nil
            syncPublishedError()
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled else { return }
            if case MeshIPCError.daemonUnavailable = error { return }
            auditError = error.localizedDescription
            syncPublishedError()
        }
    }

    /// Forwards operator approval decision to `POST /v1/agent/approvals/resolve` (N8: Tier C never widens to workspace).
    @discardableResult
    func resolve(approval: WorkbenchPendingApproval, decision: WorkbenchApprovalDecision) async -> Bool {
        guard !isDemo, !approval.id.hasPrefix("probe-") else { return true }
        let safe: WorkbenchApprovalDecision = (decision == .allowWorkspace && !approval.allowsWorkspaceGrant) ? .allowOnce : decision
        let (allow, scope): (Bool, CanonicalApprovalScope) = switch safe {
        case .allowOnce: (true, .once); case .allowWorkspace: (true, .workspace); case .deny: (false, .once)
        }
        let payload = AgentApprovalResolveRequest(
            approvalId: approval.id, allow: allow, scope: scope,
            reason: allow ? "approved from macOS Workbench" : "denied from macOS Workbench",
            source: .userMac, decidedAtUnixMs: Int64(Date().timeIntervalSince1970 * 1000)
        )
        resolvingApprovalIDs.insert(approval.id)
        do {
            _ = try await client.resolveAgentApproval(payload, timeout: 5.0)
            state?.pendingApprovals.removeAll { $0.id == approval.id }
            lastError = nil; state?.brokerLastError = nil
            resolvingApprovalIDs.remove(approval.id)
            await refreshAudit(limit: 100)
            return true
        } catch let MeshIPCError.apiError(code, _) where code == 404 || code == 409 || code == 410 {
            state?.pendingApprovals.removeAll { $0.id == approval.id }
            lastError = nil; state?.brokerLastError = nil
            resolvingApprovalIDs.remove(approval.id)
            await refreshNow()
            return true
        } catch {
            let resolveErr = error.localizedDescription
            resolvingApprovalIDs.remove(approval.id)
            await refreshNow()
            lastError = resolveErr; state?.brokerLastError = resolveErr
            return false
        }
    }

    func fetchSessionEnv(sessionID: UUID, workspaceRoot: String?, timeout: TimeInterval = 0.25) async -> [String: String] {
        guard !isDemo, brokerStatus?.enabled != false else { return [:] }
        let req = AgentSessionEnvRequest(sessionId: sessionID.uuidString, workspaceRoot: workspaceRoot)
        return (try? await client.agentSessionEnv(req, timeout: timeout).env) ?? [:]
    }

    // MARK: - Canonical Mapping

    private func reconcilePendingApprovals(_ envelopes: [CanonicalApprovalEnvelope], into state: WorkbenchAppState) {
        let mapped = envelopes.compactMap { env -> WorkbenchPendingApproval? in
            guard !resolvingApprovalIDs.contains(env.approvalId) else { return nil }
            let target = nodeResolver(env.nodeId)
            let preview = [env.commandPreviewRedacted, env.targetPath.map { "\(env.toolName) \($0)" }]
                .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .first { !$0.isEmpty } ?? env.toolName
            return WorkbenchPendingApproval(
                id: env.approvalId, requester: Self.requester(for: env.sessionId, in: state),
                nodeID: target.id, nodeTitle: target.title,
                agentKind: Self.mapAgentKind(env.agentKind) ?? .other,
                toolName: env.toolName, commandPreview: preview,
                targetPath: env.targetPath?.isEmpty == false ? env.targetPath : nil,
                riskTier: Self.mapPolicyTier(env.policyTier), createdAt: env.createdAt, expiresAt: env.expiresAt
            )
        }
        if state.pendingApprovals != mapped { state.pendingApprovals = mapped }
    }

    private func applyEvents(_ response: AgentEventsResponse, into state: WorkbenchAppState) {
        if response.nextSeq != lastEventSeq {
            lastEventSeq = response.nextSeq
        }
        guard !response.events.isEmpty else { return }
        var touched = false
        for event in response.events {
            // Events name the pane; the sidebar item and any bot are bound to its tab. A
            // Bot's own run and a pane outside every local tab have no tab to update.
            guard let paneID = Self.requester(for: event.sessionId, in: state).paneID,
                  let tabID = state.localTab(containingPane: paneID)?.id else { continue }
            let mappedTurn = Self.mapTurnState(event.turnState)
            if let live = state.localPTYSessions[paneID], live.turnState != mappedTurn {
                live.turnState = mappedTurn; touched = true
            }
            if let idx = state.localSessions.firstIndex(where: { $0.id == tabID }),
               state.localSessions[idx].turnState != mappedTurn {
                let cur = state.localSessions[idx]
                state.localSessions[idx] = WorkbenchSessionItem(
                    id: cur.id, nodeID: cur.nodeID, title: cur.title, directory: cur.directory,
                    statusText: cur.statusText, isConnected: cur.isConnected, isDetached: cur.isDetached,
                    hasUnreadOutput: cur.hasUnreadOutput,
                    launchCommand: cur.launchCommand,
                    agentKind: cur.agentKind ?? Self.mapAgentKind(event.agentKind),
                    turnState: mappedTurn, pendingApproval: cur.pendingApproval,
                    hasCompletedUnreadTask: cur.hasCompletedUnreadTask,
                    isOffline: cur.isOffline,
                    isDemoPreview: cur.isDemoPreview
                )
                touched = true
            }
            state.botStore?.syncBrokerEvent(event, sessionID: tabID)
        }
        if touched { state.localPTYRevision &+= 1 }
    }

    /// The broker names a requester by the `AIRTTY_SESSION_ID` it was given: a pane's UUID,
    /// or a Bot's own UUID for its CLI runs. This string boundary is where the kind is decided.
    static func requester(for rawSessionID: String, in state: WorkbenchAppState) -> WorkbenchAgentRequester {
        let id = stableUUID(for: rawSessionID)
        if state.botStore?.bot(id: id) != nil { return .bot(id) }
        return .pane(TerminalPaneID(id))
    }

    static func stableUUID(for rawSessionID: String) -> UUID {
        if let parsed = UUID(uuidString: rawSessionID) { return parsed }
        var h1: UInt64 = 0xcbf29ce484222325, h2: UInt64 = 0x84222325cbf29ce4
        for byte in rawSessionID.utf8 {
            h1 = (h1 ^ UInt64(byte)) &* 0x100000001b3; h2 = (h2 ^ UInt64(byte &+ 0x5a)) &* 0x100000001b3
        }
        var b = [UInt8](repeating: 0, count: 16)
        for i in 0..<8 { b[i] = UInt8((h1 >> (56 - i * 8)) & 0xff); b[8 + i] = UInt8((h2 >> (56 - i * 8)) & 0xff) }
        b[6] = (b[6] & 0x0f) | 0x40; b[8] = (b[8] & 0x3f) | 0x80
        return UUID(uuid: (b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7], b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15]))
    }

    private static func mapPolicyTier(_ t: CanonicalPolicyTier) -> WorkbenchRiskTier {
        switch t { case .tierAAuto: .tierA; case .tierBAsk: .tierB; case .tierCEscalate: .tierC }
    }
    private static func mapAgentKind(_ k: CanonicalAgentKind) -> WorkbenchAgentKind? {
        switch k {
        case .none: nil; case .claude: .claude; case .codex: .codex
        case .gemini: .gemini; case .agy: .agy; case .opencode: .opencode; case .other: .other
        }
    }
    private static func mapTurnState(_ s: CanonicalTurnState) -> WorkbenchTurnState {
        switch s {
        case .none, .idle: .idle; case .thinking, .toolRunning: .working
        case .waitingApproval: .waitingApproval; case .waitingInput: .waitingInput
        case .turnDone: .completed; case .error: .failed
        }
    }
}

private final class CoordinatorPollBox: @unchecked Sendable {
    private let lock = NSLock()
    private var generation: UInt64 = 0
    private var task: Task<Void, Never>?

    var isActive: Bool { lock.withLock { task != nil } }
    func nextGeneration() -> UInt64 { lock.withLock { generation &+= 1; return generation } }
    func install(_ next: Task<Void, Never>, generation gen: UInt64) {
        let cancel: Task<Void, Never>? = lock.withLock {
            guard generation == gen else { return next }
            let old = task; task = next; return old
        }
        cancel?.cancel()
    }
    func clearIfGeneration(_ gen: UInt64) { lock.withLock { if generation == gen { task = nil } } }
    func cancelAll() {
        let old: Task<Void, Never>? = lock.withLock { generation &+= 1; let t = task; task = nil; return t }
        old?.cancel()
    }
}
