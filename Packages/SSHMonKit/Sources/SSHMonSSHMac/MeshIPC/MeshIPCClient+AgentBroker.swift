#if os(macOS)
import Foundation
import SSHMonCore

/// Authenticated local daemon control client contract for AirTTY Agent Protocol v1.
public protocol AgentBrokerIPCClientProtocol: Sendable {
    func agentBrokerStatus(timeout: TimeInterval) async throws -> AgentBrokerStatus
    func agentPendingApprovals(
        sessionID: String?,
        workspaceID: String?,
        timeout: TimeInterval
    ) async throws -> [CanonicalApprovalEnvelope]
    func resolveAgentApproval(
        _ decision: AgentApprovalResolveRequest,
        timeout: TimeInterval
    ) async throws -> CanonicalApprovalEnvelope
    func agentEvents(
        sinceSeq: Int64,
        limit: Int,
        sessionID: String?,
        timeout: TimeInterval
    ) async throws -> AgentEventsResponse
    func agentAudit(
        limit: Int,
        status: CanonicalApprovalStatus?,
        timeout: TimeInterval
    ) async throws -> AgentAuditResponse
    func agentSessionEnv(
        _ request: AgentSessionEnvRequest,
        timeout: TimeInterval
    ) async throws -> AgentSessionEnvResponse
}

public extension AgentBrokerIPCClientProtocol {
    func agentBrokerStatus() async throws -> AgentBrokerStatus {
        try await agentBrokerStatus(timeout: 3)
    }

    func agentPendingApprovals(
        sessionID: String? = nil,
        workspaceID: String? = nil
    ) async throws -> [CanonicalApprovalEnvelope] {
        try await agentPendingApprovals(sessionID: sessionID, workspaceID: workspaceID, timeout: 3)
    }

    func resolveAgentApproval(
        _ decision: AgentApprovalResolveRequest
    ) async throws -> CanonicalApprovalEnvelope {
        try await resolveAgentApproval(decision, timeout: 5)
    }

    func agentEvents(
        sinceSeq: Int64 = 0,
        limit: Int = 100,
        sessionID: String? = nil
    ) async throws -> AgentEventsResponse {
        try await agentEvents(sinceSeq: sinceSeq, limit: limit, sessionID: sessionID, timeout: 3)
    }

    func agentAudit(
        limit: Int = 100,
        status: CanonicalApprovalStatus? = nil
    ) async throws -> AgentAuditResponse {
        try await agentAudit(limit: limit, status: status, timeout: 3)
    }

    func agentSessionEnv(
        _ request: AgentSessionEnvRequest
    ) async throws -> AgentSessionEnvResponse {
        try await agentSessionEnv(request, timeout: 2)
    }
}

public enum AgentBrokerControlPath {
    public static func pendingApprovals(sessionID: String?, workspaceID: String?) -> String {
        var items: [URLQueryItem] = []
        if let sid = sessionID?.trimmingCharacters(in: .whitespacesAndNewlines), !sid.isEmpty {
            items.append(URLQueryItem(name: "sessionId", value: sid))
        }
        if let wid = workspaceID?.trimmingCharacters(in: .whitespacesAndNewlines), !wid.isEmpty {
            items.append(URLQueryItem(name: "workspaceId", value: wid))
        }
        return makePath("/v1/agent/approvals/pending", queryItems: items)
    }

    public static func events(sinceSeq: Int64, limit: Int, sessionID: String?) -> String {
        var items: [URLQueryItem] = [
            URLQueryItem(name: "sinceSeq", value: String(max(0, sinceSeq))),
            URLQueryItem(name: "limit", value: String(max(1, limit)))
        ]
        if let sid = sessionID?.trimmingCharacters(in: .whitespacesAndNewlines), !sid.isEmpty {
            items.append(URLQueryItem(name: "sessionId", value: sid))
        }
        return makePath("/v1/agent/events", queryItems: items)
    }

    public static func audit(limit: Int, status: CanonicalApprovalStatus?) -> String {
        var items: [URLQueryItem] = [
            URLQueryItem(name: "limit", value: String(max(1, limit)))
        ]
        if let status {
            items.append(URLQueryItem(name: "status", value: status.rawValue))
        }
        return makePath("/v1/agent/audit", queryItems: items)
    }

    private static func makePath(_ base: String, queryItems: [URLQueryItem]) -> String {
        guard !queryItems.isEmpty else { return base }
        var components = URLComponents()
        components.path = base
        components.queryItems = queryItems
        // URLComponents leaves literal '+' unencoded in query values, which Go's url.Values decodes as space.
        return components.percentEncodedQuery
            .map { "\(base)?\($0.replacingOccurrences(of: "+", with: "%2B"))" } ?? base
    }
}

extension MeshIPCClient: AgentBrokerIPCClientProtocol {
    public func agentBrokerStatus(timeout: TimeInterval = 3) async throws -> AgentBrokerStatus {
        try await request(
            method: "GET",
            path: "/v1/agent/status",
            body: Optional<EmptyBody>.none,
            timeout: timeout
        )
    }

    public func agentPendingApprovals(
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

    public func resolveAgentApproval(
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

    public func agentEvents(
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

    public func agentAudit(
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

    public func agentSessionEnv(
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
#endif
