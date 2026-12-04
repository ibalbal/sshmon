import Foundation
import SSHMonCore
import SSHMonSSHMac

/// Routes all macOS Mesh `/v1/*` control requests directly to the embedded Go Mesh daemon
/// via `InProcessSSHClient.meshControl(method:path:body:)` — zero `sshmon-netd` subprocesses.
struct InProcessMeshIPCClient: MeshIPCClientProtocol, Sendable {
    private let explicitBackend: (any SSHInProcessCoreBackend)?

    init(backend: (any SSHInProcessCoreBackend)? = nil) {
        self.explicitBackend = backend
    }

    // MARK: - MeshIPCClientProtocol

    func status(timeout: TimeInterval = 5) async throws -> MeshDaemonStatus {
        try await request(method: "GET", path: "/v1/status", body: Optional<EmptyBody>.none, timeout: timeout)
    }

    func shutdown(timeout: TimeInterval = 2) async throws {
        // In-process embedded Mesh daemon shares the app lifecycle; never terminate the host app.
    }

    func login(
        serverURL: String,
        username: String,
        password: String,
        deviceName: String,
        timeout: TimeInterval = 20
    ) async throws -> MeshDaemonStatus {
        try await loginWithTOTP(
            serverURL: serverURL,
            username: username,
            password: password,
            totpCode: nil,
            deviceName: deviceName,
            timeout: timeout
        )
    }

    func loginWithTOTP(
        serverURL: String,
        username: String,
        password: String,
        totpCode: String?,
        deviceName: String,
        timeout: TimeInterval = 20
    ) async throws -> MeshDaemonStatus {
        let cleanCode = totpCode?.trimmingCharacters(in: .whitespacesAndNewlines)
        let payload = MeshDaemonAuthRequest(
            serverUrl: serverURL,
            username: username,
            password: password,
            totpCode: (cleanCode?.isEmpty == false) ? cleanCode : nil,
            deviceName: deviceName
        )
        return try await request(method: "POST", path: "/v1/auth/login", body: payload, timeout: timeout)
    }

    func register(
        serverURL: String,
        username: String,
        password: String,
        deviceName: String,
        timeout: TimeInterval = 20
    ) async throws -> MeshDaemonStatus {
        let payload = MeshDaemonAuthRequest(
            serverUrl: serverURL,
            username: username,
            password: password,
            deviceName: deviceName
        )
        return try await request(method: "POST", path: "/v1/auth/register", body: payload, timeout: timeout)
    }

    func logout(timeout: TimeInterval = 10) async throws -> MeshDaemonStatus {
        try await request(method: "POST", path: "/v1/auth/logout", body: EmptyBody(), timeout: timeout)
    }

    func updateSelfPolicy(_ policy: MeshNodeSelfPolicy, timeout: TimeInterval = 15) async throws -> MeshDaemonStatus {
        try await request(method: "PUT", path: "/v1/self-policy", body: policy, timeout: timeout)
    }

    func createShare(_ createRequest: MeshCreateShareRequest, timeout: TimeInterval = 15) async throws -> MeshShareCodeInfo {
        try await request(method: "POST", path: "/v1/shares", body: createRequest, timeout: timeout)
    }

    func revokeShare(shareID: String, timeout: TimeInterval = 15) async throws {
        let _: MeshOKResponse = try await request(
            method: "POST",
            path: "/v1/shares/revoke",
            body: MeshRevokeShareRequest(shareId: shareID),
            timeout: timeout
        )
    }

    func revokeGrant(grantID: String, timeout: TimeInterval = 15) async throws {
        let _: MeshOKResponse = try await request(
            method: "POST",
            path: "/v1/grants/revoke",
            body: MeshRevokeGrantRequest(grantId: grantID),
            timeout: timeout
        )
    }

    func redeemShare(serverURL: String, code: String, timeout: TimeInterval = 20) async throws -> MeshShareGrantInfo {
        let payload = MeshRedeemShareIPCRequest(serverUrl: serverURL, code: code)
        return try await request(method: "POST", path: "/v1/shares/redeem", body: payload, timeout: timeout)
    }

    func pingPeer(nodeID: String, timeout: TimeInterval = 15) async throws -> MeshPeerRuntimeStatus {
        try await pingPeer(nodeID: nodeID, preferCached: false, maxAgeMs: nil, timeout: timeout)
    }

    func pingPeer(
        nodeID: String,
        preferCached: Bool,
        maxAgeMs: Int64? = nil,
        timeout: TimeInterval = 15
    ) async throws -> MeshPeerRuntimeStatus {
        let payload = MeshPingPeerRequest(
            nodeId: nodeID,
            preferCached: preferCached ? true : nil,
            maxAgeMs: preferCached ? maxAgeMs : nil
        )
        return try await request(method: "POST", path: "/v1/peers/ping", body: payload, timeout: timeout)
    }

    func upgradePeerDirect(nodeID: String, timeout: TimeInterval = 10) async throws -> MeshPeerRuntimeStatus {
        try await request(method: "POST", path: "/v1/peers/upgrade", body: MeshPingPeerRequest(nodeId: nodeID), timeout: timeout)
    }

    func updateNetPreferences(_ prefs: MeshNetPreferences, timeout: TimeInterval = 10) async throws -> MeshDaemonStatus {
        try await request(method: "PUT", path: "/v1/net-prefs", body: prefs, timeout: timeout)
    }

    func notifyNetworkChanged(timeout: TimeInterval = 5) async throws {
        let _: MeshOKResponse = try await request(method: "POST", path: "/v1/network-changed", body: EmptyBody(), timeout: timeout)
    }

    func refreshPeers(timeout: TimeInterval = 15) async throws -> MeshDaemonStatus {
        try await request(method: "POST", path: "/v1/peers/refresh", body: EmptyBody(), timeout: timeout)
    }

    func approveNode(nodeID: String, approved: Bool, timeout: TimeInterval = 15) async throws -> MeshDaemonStatus {
        let payload = MeshApproveNodeRequest(nodeId: nodeID, approved: approved)
        return try await request(method: "POST", path: "/v1/nodes/approve", body: payload, timeout: timeout)
    }

    func deletePeerNode(nodeID: String, timeout: TimeInterval = 15) async throws -> MeshDaemonStatus {
        let payload = MeshDeleteNodeRequest(nodeId: nodeID)
        return try await request(method: "POST", path: "/v1/nodes/delete", body: payload, timeout: timeout)
    }

    func trustPeerKey(nodeID: String, timeout: TimeInterval = 15) async throws -> MeshDaemonStatus {
        let payload = MeshTrustPeerKeyRequest(nodeId: nodeID)
        return try await request(method: "POST", path: "/v1/peers/trust-key", body: payload, timeout: timeout)
    }

    func reportSnapshots(_ requestPayload: MeshSnapshotReportRequest, timeout: TimeInterval = 10) async throws -> MeshSnapshotReportResponse {
        try await request(method: "POST", path: "/v1/snapshots/report", body: requestPayload, timeout: timeout)
    }

    func createWatchToken(timeout: TimeInterval = 15) async throws -> MeshWatchTokenResponse {
        try await request(method: "POST", path: "/v1/watch/token", body: EmptyBody(), timeout: timeout)
    }

    func probeHostSSH(port: Int = MeshHostSSHPort.defaultPort, timeout: TimeInterval = 5) async throws -> MeshHostSSHProbeResult {
        try await request(method: "GET", path: MeshHostSSHProbeResult.probePath(port: port), body: Optional<EmptyBody>.none, timeout: timeout)
    }

    func listLocalForwards(peerNodeID: String? = nil, timeout: TimeInterval = 10) async throws -> [MeshLocalForwardStatus] {
        let trimmed = peerNodeID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let path: String
        if trimmed.isEmpty {
            path = "/v1/forwards"
        } else {
            let encoded = trimmed.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? trimmed
            path = "/v1/forwards?peer=\(encoded)"
        }
        let res: MeshLocalForwardsResponse = try await request(method: "GET", path: path, body: Optional<EmptyBody>.none, timeout: timeout)
        return res.forwards
    }

    func startLocalForward(_ forwardRequest: MeshStartLocalForwardRequest, timeout: TimeInterval = 15) async throws -> MeshLocalForwardsResponse {
        try await request(method: "POST", path: "/v1/forwards/start", body: forwardRequest, timeout: timeout)
    }

    func stopLocalForward(_ stopRequest: MeshStopLocalForwardRequest, timeout: TimeInterval = 10) async throws -> [MeshLocalForwardStatus] {
        let res: MeshLocalForwardsResponse = try await request(method: "POST", path: "/v1/forwards/stop", body: stopRequest, timeout: timeout)
        return res.forwards
    }

    func hibernateDaemon(timeout: TimeInterval = 10) async throws -> MeshDaemonStatus {
        let res: MeshHibernateStateResponse = try await request(method: "POST", path: "/v1/hibernate", body: EmptyBody(), timeout: timeout)
        return res.status
    }

    func wakeDaemon(timeout: TimeInterval = 15) async throws -> MeshDaemonStatus {
        let res: MeshHibernateStateResponse = try await request(method: "POST", path: "/v1/wake", body: EmptyBody(), timeout: timeout)
        return res.status
    }

    // MARK: - In-Process Dispatch

    private struct EmptyBody: Encodable {}

    private struct ControlErrorPayload: Decodable {
        var error: String?
        var totpRequired: Bool?
    }

    private func request<Body: Encodable, Response: Decodable & Sendable>(
        method: String,
        path: String,
        body: Body?,
        timeout: TimeInterval
    ) async throws -> Response {
        _ = timeout
        let client: InProcessSSHClient
        if let explicitBackend {
            client = InProcessSSHClient(backend: explicitBackend)
        } else {
            do {
                client = try InProcessSSHClient.current()
            } catch {
                throw MeshIPCError.daemonUnavailable
            }
        }

        let bodyString: String?
        if let body {
            let encoded = try MeshJSON.makeEncoder().encode(body)
            bodyString = String(decoding: encoded, as: UTF8.self)
        } else {
            bodyString = nil
        }

        let response: InProcessMeshControlResponse
        do {
            response = try await client.meshControl(method: method, path: path, body: bodyString)
        } catch InProcessSSHError.backendUnavailable {
            throw MeshIPCError.daemonUnavailable
        } catch {
            throw MeshIPCError.apiError(statusCode: 500, message: SSHOutputSanitizer.clean(error.localizedDescription))
        }

        let bodyData = Data(response.body.utf8)
        if (200..<300).contains(response.statusCode) {
            do {
                return try MeshJSON.makeDecoder().decode(Response.self, from: bodyData)
            } catch {
                throw MeshIPCError.decodingFailed(SSHOutputSanitizer.clean(error.localizedDescription))
            }
        }

        let statusCode = response.statusCode > 0 ? response.statusCode : 500
        if let payload = try? JSONDecoder().decode(ControlErrorPayload.self, from: bodyData) {
            let cleanedError = SSHOutputSanitizer.clean(payload.error ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if response.totpRequired || payload.totpRequired == true {
                let message = cleanedError.isEmpty
                    ? "该账号已开启两步验证，请输入 6 位动态验证码。"
                    : String(cleanedError.prefix(512))
                throw MeshTOTPChallengeError(statusCode: statusCode, message: message)
            }
            if !cleanedError.isEmpty {
                throw MeshIPCError.apiError(
                    statusCode: statusCode,
                    message: String(cleanedError.prefix(512))
                )
            }
        }
        let fallback = response.error.isEmpty
            ? response.body.trimmingCharacters(in: .whitespacesAndNewlines)
            : response.error
        if response.totpRequired {
            let cleanedFallback = SSHOutputSanitizer.clean(fallback).trimmingCharacters(in: .whitespacesAndNewlines)
            let message = cleanedFallback.isEmpty
                ? "该账号已开启两步验证，请输入 6 位动态验证码。"
                : String(cleanedFallback.prefix(512))
            throw MeshTOTPChallengeError(statusCode: statusCode, message: message)
        }
        throw MeshIPCError.apiError(
            statusCode: statusCode,
            message: fallback.isEmpty ? "请求失败（HTTP \(statusCode)）" : String(SSHOutputSanitizer.clean(fallback).prefix(512))
        )
    }
}
