import Foundation
import SSHMonCore
import SSHMonSSHMac

extension InProcessMeshIPCClient: AgentBrokerIPCClientProtocol {
    func agentBrokerStatus(timeout: TimeInterval = 3) async throws -> AgentBrokerStatus {
        try await request(
            method: "GET",
            path: "/v1/agent/status",
            body: Optional<EmptyBody>.none,
            timeout: timeout
        )
    }

    func agentPendingApprovals(
        sessionID: String? = nil,
        workspaceID: String? = nil,
        timeout: TimeInterval = 3
    ) async throws -> [CanonicalApprovalEnvelope] {
        let path = AgentBrokerControlPath.pendingApprovals(sessionID: sessionID, workspaceID: workspaceID)
        let res: AgentPendingApprovalsResponse = try await request(
            method: "GET",
            path: path,
            body: Optional<EmptyBody>.none,
            timeout: timeout
        )
        return res.approvals
    }

    func resolveAgentApproval(
        _ decision: AgentApprovalResolveRequest,
        timeout: TimeInterval = 5
    ) async throws -> CanonicalApprovalEnvelope {
        try await request(
            method: "POST",
            path: "/v1/agent/approvals/resolve",
            body: decision,
            timeout: timeout
        )
    }

    func agentEvents(
        sinceSeq: Int64 = 0,
        limit: Int = 100,
        sessionID: String? = nil,
        timeout: TimeInterval = 3
    ) async throws -> AgentEventsResponse {
        let path = AgentBrokerControlPath.events(sinceSeq: sinceSeq, limit: limit, sessionID: sessionID)
        return try await request(
            method: "GET",
            path: path,
            body: Optional<EmptyBody>.none,
            timeout: timeout
        )
    }

    func agentAudit(
        limit: Int = 100,
        status: CanonicalApprovalStatus? = nil,
        timeout: TimeInterval = 3
    ) async throws -> AgentAuditResponse {
        let path = AgentBrokerControlPath.audit(limit: limit, status: status)
        return try await request(
            method: "GET",
            path: path,
            body: Optional<EmptyBody>.none,
            timeout: timeout
        )
    }

    func agentSessionEnv(
        _ envRequest: AgentSessionEnvRequest,
        timeout: TimeInterval = 2
    ) async throws -> AgentSessionEnvResponse {
        try await request(
            method: "POST",
            path: "/v1/agent/session-env",
            body: envRequest,
            timeout: timeout
        )
    }
}
