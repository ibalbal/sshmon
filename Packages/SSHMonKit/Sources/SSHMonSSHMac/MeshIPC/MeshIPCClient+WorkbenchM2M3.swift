#if os(macOS)
import Foundation
import SSHMonCore

/// Encodes local control-socket query paths for `/v1/worktrees/*` and `/v1/diff/*`.
public enum WorkbenchControlPath {
    public static func worktrees(repo: String) -> String {
        makePath("/v1/worktrees", queryItems: [URLQueryItem(name: "repo", value: repo)])
    }

    public static func diffSummary(repo: String, baseRef: String? = nil, staged: Bool = false) -> String {
        var items = [URLQueryItem(name: "repo", value: repo)]
        if let base = baseRef?.trimmingCharacters(in: .whitespacesAndNewlines), !base.isEmpty {
            items.append(URLQueryItem(name: "base", value: base))
        }
        if staged {
            items.append(URLQueryItem(name: "staged", value: "true"))
        }
        return makePath("/v1/diff/summary", queryItems: items)
    }

    public static func diffPatch(
        repo: String,
        file: String,
        baseRef: String? = nil,
        staged: Bool = false,
        maxBytes: Int? = nil
    ) -> String {
        var items = [
            URLQueryItem(name: "repo", value: repo),
            URLQueryItem(name: "file", value: file)
        ]
        if let base = baseRef?.trimmingCharacters(in: .whitespacesAndNewlines), !base.isEmpty {
            items.append(URLQueryItem(name: "base", value: base))
        }
        if staged {
            items.append(URLQueryItem(name: "staged", value: "true"))
        }
        if let maxBytes, maxBytes > 0 {
            items.append(URLQueryItem(name: "maxBytes", value: String(maxBytes)))
        }
        return makePath("/v1/diff/patch", queryItems: items)
    }

    public static func diffComments(
        workspaceID: String,
        file: String? = nil,
        status: DiffCommentStatus? = nil
    ) -> String {
        var items = [URLQueryItem(name: "ws", value: workspaceID)]
        if let file, !file.isEmpty {
            items.append(URLQueryItem(name: "file", value: file))
        }
        if let status {
            items.append(URLQueryItem(name: "status", value: status.rawValue))
        }
        return makePath("/v1/diff/comments", queryItems: items)
    }

    private static func makePath(_ base: String, queryItems: [URLQueryItem]) -> String {
        guard !queryItems.isEmpty else { return base }
        var components = URLComponents()
        components.path = base
        components.queryItems = queryItems
        // URLComponents leaves literal '+' and ';' unencoded; Go net/url decodes '+' as space
        // and drops any query pair containing raw ';' (since Go 1.17).
        return components.percentEncodedQuery.map {
            let encoded = $0
                .replacingOccurrences(of: "+", with: "%2B")
                .replacingOccurrences(of: ";", with: "%3B")
            return "\(base)?\(encoded)"
        } ?? base
    }
}

// MARK: - MeshIPCClient M2/M3 Workbench Endpoints

public extension MeshIPCClient {
    func listWorktrees(repo: String, timeout: TimeInterval = 10) async throws -> WorkbenchWorktreeListResponse {
        try await request(
            method: "GET",
            path: WorkbenchControlPath.worktrees(repo: repo),
            body: Optional<EmptyBody>.none,
            timeout: timeout
        )
    }

    func createWorktree(
        _ payload: WorkbenchCreateWorktreeRequest,
        timeout: TimeInterval = 120
    ) async throws -> WorkbenchCreateWorktreeResponse {
        try await request(method: "POST", path: "/v1/worktrees/create", body: payload, timeout: timeout)
    }

    func sleepWorktree(
        _ payload: WorkbenchSleepWorktreeRequest,
        timeout: TimeInterval = 10
    ) async throws -> WorkbenchSleepWorktreeResponse {
        try await request(method: "POST", path: "/v1/worktrees/sleep", body: payload, timeout: timeout)
    }

    func wakeWorktree(
        _ payload: WorkbenchWakeWorktreeRequest,
        timeout: TimeInterval = 10
    ) async throws -> WorkbenchWakeWorktreeResponse {
        try await request(method: "POST", path: "/v1/worktrees/wake", body: payload, timeout: timeout)
    }

    func closeWorktree(
        _ payload: WorkbenchCloseWorktreeRequest,
        timeout: TimeInterval = 120
    ) async throws -> WorkbenchCloseWorktreeResponse {
        try await request(method: "POST", path: "/v1/worktrees/close", body: payload, timeout: timeout)
    }

    func checkWorktreeConfig(
        repoRoot: String,
        timeout: TimeInterval = 10
    ) async throws -> WorkbenchCheckConfigResponse {
        try await request(
            method: "POST",
            path: "/v1/worktrees/check-config",
            body: WorkbenchCheckConfigRequest(repoRoot: repoRoot),
            timeout: timeout
        )
    }

    func trustWorktreeConfig(
        _ payload: WorkbenchTrustConfigRequest,
        timeout: TimeInterval = 10
    ) async throws -> WorkbenchTrustConfigResponse {
        try await request(method: "POST", path: "/v1/worktrees/trust-config", body: payload, timeout: timeout)
    }

    func planAutopilot(
        _ payload: WorkbenchAutopilotPlanRequest,
        timeout: TimeInterval = 15
    ) async throws -> WorkbenchAutopilotPlanResponse {
        try await request(method: "POST", path: "/v1/autopilot/plan", body: payload, timeout: timeout)
    }

    func validateAutopilotPlan(
        _ plan: WorkbenchAutopilotRunPlan,
        timeout: TimeInterval = 10
    ) async throws -> WorkbenchAutopilotValidateResponse {
        try await request(
            method: "POST",
            path: "/v1/autopilot/validate",
            body: WorkbenchAutopilotValidateRequest(plan: plan),
            timeout: timeout
        )
    }

    func diffSummary(
        repo: String,
        baseRef: String? = nil,
        staged: Bool = false,
        timeout: TimeInterval = 15
    ) async throws -> WorkbenchDiffSummaryResponse {
        try await request(
            method: "GET",
            path: WorkbenchControlPath.diffSummary(repo: repo, baseRef: baseRef, staged: staged),
            body: Optional<EmptyBody>.none,
            timeout: timeout
        )
    }

    func diffPatch(
        repo: String,
        file: String,
        baseRef: String? = nil,
        staged: Bool = false,
        maxBytes: Int? = nil,
        timeout: TimeInterval = 15
    ) async throws -> WorkbenchDiffPatchResponse {
        try await request(
            method: "GET",
            path: WorkbenchControlPath.diffPatch(
                repo: repo, file: file, baseRef: baseRef, staged: staged, maxBytes: maxBytes
            ),
            body: Optional<EmptyBody>.none,
            timeout: timeout
        )
    }

    func listDiffComments(
        workspaceID: String,
        file: String? = nil,
        status: DiffCommentStatus? = nil,
        timeout: TimeInterval = 10
    ) async throws -> WorkbenchDiffCommentsResponse {
        try await request(
            method: "GET",
            path: WorkbenchControlPath.diffComments(workspaceID: workspaceID, file: file, status: status),
            body: Optional<EmptyBody>.none,
            timeout: timeout
        )
    }

    func addDiffComment(
        _ payload: WorkbenchAddDiffCommentRequest,
        timeout: TimeInterval = 10
    ) async throws -> WorkbenchAddDiffCommentResponse {
        try await request(method: "POST", path: "/v1/diff/comments", body: payload, timeout: timeout)
    }

    func replyToDiffComment(
        _ payload: WorkbenchReplyDiffCommentRequest,
        timeout: TimeInterval = 10
    ) async throws -> WorkbenchReplyDiffCommentResponse {
        try await request(method: "POST", path: "/v1/diff/reply", body: payload, timeout: timeout)
    }
}
#endif
