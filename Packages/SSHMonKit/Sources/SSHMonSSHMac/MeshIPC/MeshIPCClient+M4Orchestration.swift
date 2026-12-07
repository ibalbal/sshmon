#if os(macOS)
import Foundation
import SSHMonCore

/// Encodes local control-socket query paths for M4 orchestration endpoints,
/// explicitly percent-encoding `+` -> `%2B` and `;` -> `%3B` for Go `net/url` parity.
public enum OrchestrationControlPath {
    public static func scoreNodes(requireGpu: Bool = false) -> String {
        requireGpu
            ? makePath("/v1/nodes/score", queryItems: [URLQueryItem(name: "gpu", value: "true")])
            : "/v1/nodes/score"
    }

    public static func runs(status: DAGRunStatus? = nil, runID: String? = nil) -> String {
        var items: [URLQueryItem] = []
        if let status {
            items.append(URLQueryItem(name: "status", value: status.rawValue))
        }
        if let trimmed = runID?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty {
            items.append(URLQueryItem(name: "runId", value: trimmed))
        }
        return makePath("/v1/runs", queryItems: items)
    }

    public static func aiopsBots(nodeID: String? = nil) -> String {
        guard let trimmed = nodeID?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return "/v1/aiops/bots"
        }
        return makePath("/v1/aiops/bots", queryItems: [URLQueryItem(name: "nodeId", value: trimmed)])
    }

    public static func makePath(_ base: String, queryItems: [URLQueryItem]) -> String {
        guard !queryItems.isEmpty else { return base }
        var components = URLComponents()
        components.path = base
        components.queryItems = queryItems
        // URLComponents leaves literal '+' and ';' unencoded; Go net/url decodes '+' as space
        // and rejects/drops query pairs containing raw ';' (Go 1.17+).
        return components.percentEncodedQuery.map {
            let encoded = $0
                .replacingOccurrences(of: "+", with: "%2B")
                .replacingOccurrences(of: ";", with: "%3B")
            return "\(base)?\(encoded)"
        } ?? base
    }
}

// MARK: - MeshIPCClient M4 Orchestration Endpoints

public extension MeshIPCClient {
    func scoreNodes(
        _ payload: M4ScoreNodesRequest,
        timeout: TimeInterval = 10
    ) async throws -> M4ScoreNodesResponse {
        try await request(method: "POST", path: "/v1/nodes/score", body: payload, timeout: timeout)
    }

    func scoreNodesQuery(
        requireGpu: Bool = false,
        timeout: TimeInterval = 10
    ) async throws -> M4ScoreNodesResponse {
        try await request(
            method: "GET",
            path: OrchestrationControlPath.scoreNodes(requireGpu: requireGpu),
            body: Optional<EmptyBody>.none,
            timeout: timeout
        )
    }

    func listRuns(
        status: DAGRunStatus? = nil,
        runID: String? = nil,
        timeout: TimeInterval = 10
    ) async throws -> M4ListRunsResponse {
        try await request(
            method: "GET",
            path: OrchestrationControlPath.runs(status: status, runID: runID),
            body: Optional<EmptyBody>.none,
            timeout: timeout
        )
    }

    func createRun(
        _ payload: M4CreateRunRequest,
        timeout: TimeInterval = 15
    ) async throws -> M4RunResponse {
        try await request(method: "POST", path: "/v1/runs", body: payload, timeout: timeout)
    }

    func cancelRun(
        runID: String,
        timeout: TimeInterval = 10
    ) async throws -> M4RunResponse {
        try await request(
            method: "POST",
            path: "/v1/runs/cancel",
            body: M4CancelRunRequest(runId: runID),
            timeout: timeout
        )
    }

    func dispatchNode(
        _ payload: M4DispatchNodeRequest,
        timeout: TimeInterval = 15
    ) async throws -> M4DispatchNodeResponse {
        try await request(method: "POST", path: "/v1/runs/dispatch", body: payload, timeout: timeout)
    }

    func completeDispatchedNode(
        _ payload: M4CompleteDispatchedNodeRequest,
        timeout: TimeInterval = 15
    ) async throws -> M4DispatchNodeResponse {
        try await request(method: "POST", path: "/v1/runs/dispatch/done", body: payload, timeout: timeout)
    }

    func askDecisionGate(
        _ payload: M4AskDecisionGateRequest,
        timeout: TimeInterval = 10
    ) async throws -> M4DecisionGateResponse {
        try await request(method: "POST", path: "/v1/gates/ask", body: payload, timeout: timeout)
    }

    func resolveDecisionGate(
        _ payload: M4ResolveDecisionGateRequest,
        timeout: TimeInterval = 10
    ) async throws -> M4DecisionGateResponse {
        try await request(method: "POST", path: "/v1/gates/resolve", body: payload, timeout: timeout)
    }

    func handoffWorktree(
        _ payload: M4HandoffWorktreeRequest,
        timeout: TimeInterval = 60
    ) async throws -> M4HandoffWorktreeResponse {
        try await request(method: "POST", path: "/v1/worktrees/handoff", body: payload, timeout: timeout)
    }

    func listAIOpsBots(
        nodeID: String? = nil,
        timeout: TimeInterval = 10
    ) async throws -> M4ListAIOpsBotsResponse {
        try await request(
            method: "GET",
            path: OrchestrationControlPath.aiopsBots(nodeID: nodeID),
            body: Optional<EmptyBody>.none,
            timeout: timeout
        )
    }

    func saveAIOpsBot(
        _ bot: AIOpsBotConfig,
        timeout: TimeInterval = 10
    ) async throws -> M4SaveAIOpsBotResponse {
        try await request(
            method: "POST",
            path: "/v1/aiops/bots",
            body: M4SaveAIOpsBotRequest(bot: bot),
            timeout: timeout
        )
    }

    func triggerAIOpsTriage(
        _ payload: M4TriggerAIOpsTriageRequest,
        timeout: TimeInterval = 95
    ) async throws -> M4TriggerAIOpsTriageResponse {
        try await request(method: "POST", path: "/v1/aiops/triage", body: payload, timeout: timeout)
    }
}
#endif
