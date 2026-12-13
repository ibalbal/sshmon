#if os(macOS)
import Darwin
import Foundation
import SSHMonCore
import SSHMonShared

public struct MeshIPCClient: MeshIPCClientProtocol, Sendable {
    public static let maximumResponseBytes = 4 * 1_024 * 1_024
    public let socketPath: String
    private let negotiator = AirTTYControlNegotiator { status, failure in
        MeshIPCError.apiError(statusCode: status, message: String(SSHOutputSanitizer.clean(failure.message).prefix(512)))
    }
    private let connectionProvider: (@Sendable (TimeInterval) throws -> Int32)?

    public static func defaultSocketPath() -> String {
        DaemonSocketPathResolver.resolvePath()
    }

    public init(socketPath: String = MeshIPCClient.defaultSocketPath()) {
        self.socketPath = socketPath
        self.connectionProvider = nil
    }

    public init(socketPath: String = "/tmp/sm-mesh-test/control.sock",
                connectionProvider: @escaping @Sendable (TimeInterval) throws -> Int32) {
        self.socketPath = socketPath
        self.connectionProvider = connectionProvider
    }

    // MARK: - Contract Endpoints

    public func status(timeout: TimeInterval = 5) async throws -> MeshDaemonStatus {
        try await request(method: "GET", path: "/v1/status", body: Optional<EmptyBody>.none, timeout: timeout)
    }

    @discardableResult
    public func renegotiate(timeout: TimeInterval = 5) async throws -> AirTTYControlHello {
        do {
            return try await negotiator.renegotiate(
                client: AirTTYHTTPClient(transport: makeTransport(timeout: timeout)),
                timeout: timeout
            )
        } catch let error as AirTTYSocketError {
            throw Self.meshSocketError(error)
        } catch let error as AirTTYHTTPError {
            if case .responseTooLarge = error { throw MeshIPCError.responseTooLarge }
            throw MeshIPCError.malformedHTTPResponse
        }
    }

    public func shutdown(timeout: TimeInterval = 2) async throws {
        let _: MeshOKResponse = try await request(method: "POST", path: "/v1/shutdown", body: EmptyBody(), timeout: timeout)
    }

    public static func executablePath(forPID pid: pid_t) -> String? {
        guard pid > 1 else { return nil }
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        return buffer.withUnsafeBufferPointer { ptr in
            String(decoding: UnsafeRawBufferPointer(ptr).prefix(Int(length)), as: UTF8.self)
        }
    }

    public static func isSSHMonNetdProcess(pid: pid_t) -> Bool {
        guard pid > 1, pid != getpid(), let path = executablePath(forPID: pid) else { return false }
        let lastComponent = (path as NSString).lastPathComponent
        return lastComponent.hasPrefix("sshmon-netd") || lastComponent.hasPrefix("airtty-netd")
    }

    /// Queries the kernel (`LOCAL_PEERPID` + `getpeereid`) for the PID of the same-UID
    /// `sshmon-netd` process listening on `socketPath`, even when the daemon predates `/v1/shutdown`.
    public static func resolveListeningDaemonPID(socketPath: String) -> pid_t? {
        guard let pid = UnixSocketTransport.listeningPeerPID(socketPath: socketPath),
              isSSHMonNetdProcess(pid: pid) else { return nil }
        return pid
    }

    public func login(serverURL: String, username: String, password: String, deviceName: String, timeout: TimeInterval = 20) async throws -> MeshDaemonStatus {
        try await loginWithTOTP(serverURL: serverURL, username: username, password: password, totpCode: nil, deviceName: deviceName, timeout: timeout)
    }

    public func loginWithTOTP(serverURL: String, username: String, password: String, totpCode: String?, deviceName: String, timeout: TimeInterval = 20) async throws -> MeshDaemonStatus {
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

    public func register(serverURL: String, username: String, password: String, deviceName: String, timeout: TimeInterval = 20) async throws -> MeshDaemonStatus {
        let payload = MeshDaemonAuthRequest(serverUrl: serverURL, username: username, password: password, deviceName: deviceName)
        return try await request(method: "POST", path: "/v1/auth/register", body: payload, timeout: timeout)
    }

    public func logout(timeout: TimeInterval = 10) async throws -> MeshDaemonStatus {
        try await request(method: "POST", path: "/v1/auth/logout", body: EmptyBody(), timeout: timeout)
    }

    public func updateSelfPolicy(_ policy: MeshNodeSelfPolicy, timeout: TimeInterval = 15) async throws -> MeshDaemonStatus {
        try await request(method: "PUT", path: "/v1/self-policy", body: policy, timeout: timeout)
    }

    public func createShare(_ createRequest: MeshCreateShareRequest, timeout: TimeInterval = 15) async throws -> MeshShareCodeInfo {
        try await request(method: "POST", path: "/v1/shares", body: createRequest, timeout: timeout)
    }

    public func revokeShare(shareID: String, timeout: TimeInterval = 15) async throws {
        let _: MeshOKResponse = try await request(method: "POST", path: "/v1/shares/revoke", body: MeshRevokeShareRequest(shareId: shareID), timeout: timeout)
    }

    public func revokeGrant(grantID: String, timeout: TimeInterval = 15) async throws {
        let _: MeshOKResponse = try await request(method: "POST", path: "/v1/grants/revoke", body: MeshRevokeGrantRequest(grantId: grantID), timeout: timeout)
    }

    public func redeemShare(serverURL: String, code: String, timeout: TimeInterval = 20) async throws -> MeshShareGrantInfo {
        let payload = MeshRedeemShareIPCRequest(serverUrl: serverURL, code: code)
        return try await request(method: "POST", path: "/v1/shares/redeem", body: payload, timeout: timeout)
    }

    public func pingPeer(nodeID: String, timeout: TimeInterval = 15) async throws -> MeshPeerRuntimeStatus {
        try await pingPeer(nodeID: nodeID, preferCached: false, maxAgeMs: nil, timeout: timeout)
    }

    public func pingPeer(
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

    public func upgradePeerDirect(nodeID: String, timeout: TimeInterval = 10) async throws -> MeshPeerRuntimeStatus {
        try await request(method: "POST", path: "/v1/peers/upgrade", body: MeshPingPeerRequest(nodeId: nodeID), timeout: timeout)
    }

    public func updateNetPreferences(_ prefs: MeshNetPreferences, timeout: TimeInterval = 10) async throws -> MeshDaemonStatus {
        try await request(method: "PUT", path: "/v1/net-prefs", body: prefs, timeout: timeout)
    }

    public func refreshPeers(timeout: TimeInterval = 15) async throws -> MeshDaemonStatus {
        try await request(method: "POST", path: "/v1/peers/refresh", body: EmptyBody(), timeout: timeout)
    }

    public func approveNode(nodeID: String, approved: Bool, timeout: TimeInterval = 15) async throws -> MeshDaemonStatus {
        let payload = MeshApproveNodeRequest(nodeId: nodeID, approved: approved)
        return try await request(method: "POST", path: "/v1/nodes/approve", body: payload, timeout: timeout)
    }

    public func deletePeerNode(nodeID: String, timeout: TimeInterval = 15) async throws -> MeshDaemonStatus {
        let payload = MeshDeleteNodeRequest(nodeId: nodeID)
        return try await request(method: "POST", path: "/v1/nodes/delete", body: payload, timeout: timeout)
    }

    public func trustPeerKey(nodeID: String, timeout: TimeInterval = 15) async throws -> MeshDaemonStatus {
        let payload = MeshTrustPeerKeyRequest(nodeId: nodeID)
        return try await request(method: "POST", path: "/v1/peers/trust-key", body: payload, timeout: timeout)
    }

    public func reportSnapshots(_ reportRequest: MeshSnapshotReportRequest, timeout: TimeInterval = 10) async throws -> MeshSnapshotReportResponse {
        try await request(method: "POST", path: "/v1/snapshots/report", body: reportRequest, timeout: timeout)
    }

    public func createWatchToken(timeout: TimeInterval = 15) async throws -> MeshWatchTokenResponse {
        try await request(method: "POST", path: "/v1/watch/token", body: EmptyBody(), timeout: timeout)
    }

    public func probeHostSSH(port: Int = MeshHostSSHPort.defaultPort, timeout: TimeInterval = 5) async throws -> MeshHostSSHProbeResult {
        try await request(method: "GET", path: MeshHostSSHProbeResult.probePath(port: port), body: Optional<EmptyBody>.none, timeout: timeout)
    }

    public func listLocalForwards(peerNodeID: String? = nil, timeout: TimeInterval = 10) async throws -> [MeshLocalForwardStatus] {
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

    public func startLocalForward(_ forwardRequest: MeshStartLocalForwardRequest, timeout: TimeInterval = 15) async throws -> MeshLocalForwardsResponse {
        try await request(method: "POST", path: "/v1/forwards/start", body: forwardRequest, timeout: timeout)
    }

    public func stopLocalForward(_ stopRequest: MeshStopLocalForwardRequest, timeout: TimeInterval = 10) async throws -> [MeshLocalForwardStatus] {
        let res: MeshLocalForwardsResponse = try await request(method: "POST", path: "/v1/forwards/stop", body: stopRequest, timeout: timeout)
        return res.forwards
    }

    public func hibernateDaemon(timeout: TimeInterval = 10) async throws -> MeshDaemonStatus {
        let res: MeshHibernateStateResponse = try await request(method: "POST", path: "/v1/hibernate", body: EmptyBody(), timeout: timeout)
        return res.status
    }

    public func wakeDaemon(timeout: TimeInterval = 15) async throws -> MeshDaemonStatus {
        let res: MeshHibernateStateResponse = try await request(method: "POST", path: "/v1/wake", body: EmptyBody(), timeout: timeout)
        return res.status
    }

    // MARK: - HTTP-over-Unix-Socket Transport

    struct EmptyBody: Encodable {}

    private func makeTransport(timeout: TimeInterval) -> UnixSocketTransport {
        if let connectionProvider {
            return UnixSocketTransport(socketPath: socketPath) { try connectionProvider(timeout) }
        }
        return UnixSocketTransport(socketPath: socketPath)
    }

    func request<Body: Encodable, Response: Decodable & Sendable>(
        method: String,
        path: String,
        body: Body?,
        timeout: TimeInterval
    ) async throws -> Response {
        let bodyData = try body.map { try MeshJSON.makeEncoder().encode($0) }
        let transport = makeTransport(timeout: timeout)
        let response: AirTTYHTTPResponse
        let responseBody: Data
        do {
            response = try await negotiator.open(
                client: AirTTYHTTPClient(transport: transport),
                method: method, path: path, body: bodyData, timeout: timeout,
                maximumWireBytes: Self.maximumResponseBytes
            )
            defer { response.close() }
            responseBody = try await response.readBody(maxBytes: Self.maximumResponseBytes)
        } catch let error as AirTTYSocketError {
            throw Self.meshSocketError(error)
        } catch let error as AirTTYHTTPError {
            if case .responseTooLarge = error { throw MeshIPCError.responseTooLarge }
            throw MeshIPCError.malformedHTTPResponse
        }
        return try Self.decodeResponse(statusCode: response.statusCode, body: responseBody)
    }

    private static func meshSocketError(_ error: AirTTYSocketError) -> MeshIPCError {
        switch error {
        case .unavailable: .daemonUnavailable
        case .invalidSocketPath: .invalidSocketPath
        case .permissionDenied: .socketPermissionDenied
        case .peerUIDMismatch: .peerUIDMismatch
        case .timedOut: .timedOut
        }
    }

    private static func decodeResponse<Response: Decodable>(statusCode: Int, body: Data) throws -> Response {
        if (200..<300).contains(statusCode) {
            do {
                return try MeshJSON.makeDecoder().decode(Response.self, from: body)
            } catch {
                throw MeshIPCError.decodingFailed(SSHOutputSanitizer.clean(error.localizedDescription))
            }
        } else {
            if let apiErr = try? JSONDecoder().decode(MeshAPIErrorResponse.self, from: body) {
                let cleaned = String(SSHOutputSanitizer.clean(apiErr.error).prefix(512))
                if apiErr.totpRequired {
                    throw MeshIPCError.totpRequired(
                        statusCode: statusCode,
                        message: cleaned.isEmpty ? "请输入两步验证码" : cleaned
                    )
                }
                if !apiErr.error.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    throw MeshIPCError.apiError(
                        statusCode: statusCode,
                        message: cleaned
                    )
                }
            }
            let fallback = String(decoding: body.prefix(512), as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            throw MeshIPCError.apiError(
                statusCode: statusCode,
                message: fallback.isEmpty ? "请求失败（HTTP \(statusCode)）" : SSHOutputSanitizer.clean(fallback)
            )
        }
    }
}
#endif
