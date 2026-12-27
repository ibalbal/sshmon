#if os(macOS)
import Darwin
import Foundation
import SSHMonCore
import SSHMonShared

public struct MeshIPCClient: MeshIPCClientProtocol, MeshIPCPeerVerifying, Sendable {
    public static let maximumResponseBytes = 4 * 1_024 * 1_024
    public let socketPath: String
    /// The state directory of the netd behind `socketPath`.
    public let stateDirectory: String?
    private let negotiator = makeNegotiator()
    private static func makeNegotiator() -> AirTTYControlNegotiator {
        AirTTYControlNegotiator { _, failure in
            AirTTYConnError(
                code: failure.code,
                message: String(SSHOutputSanitizer.clean(failure.message).prefix(512)),
                stage: .channel
            )
        }
    }
    private let connectionProvider: (@Sendable (TimeInterval) throws -> Int32)?

    public init(socketPath: String, stateDirectory: String?) {
        self.socketPath = socketPath
        self.stateDirectory = stateDirectory
        self.connectionProvider = nil
    }

    public init(socketPath: String = "/tmp/sm-mesh-test/control.sock",
                connectionProvider: @escaping @Sendable (TimeInterval) throws -> Int32) {
        self.socketPath = socketPath
        self.stateDirectory = nil
        self.connectionProvider = connectionProvider
    }

    // MARK: - Contract Endpoints

    public func status(timeout: TimeInterval = 5) async throws -> MeshDaemonStatus {
        try await readiness(timeout: timeout).status
    }

    public func readiness(timeout: TimeInterval = 5) async throws -> MeshDaemonReadiness {
        let (status, instanceID): (MeshDaemonStatus, String) = try await requestWithInstance(
            method: "GET",
            path: "/v1/status",
            body: Optional<EmptyBody>.none,
            timeout: timeout
        )
        return MeshDaemonReadiness(status: status, instanceID: instanceID)
    }

    @discardableResult
    public func renegotiate(timeout: TimeInterval = 5) async throws -> AirTTYControlHello {
        try await negotiate(using: negotiator, over: makeTransport(timeout: timeout), timeout: timeout)
    }

    private struct ProcessBoundTransport: ConnectionTransport {
        let base: UnixSocketTransport
        let pid: Int32

        func connect() async throws -> FileDescriptorStream {
            let stream = try await base.connect()
            guard stream.peerProcessID() == pid else {
                stream.close()
                throw MeshIPCFailure.peerRejected
            }
            return stream
        }
    }

    public func verifyIncompatiblePeer(pid: Int32, timeout: TimeInterval) async throws -> Bool {
        guard pid > 0 else { throw MeshIPCFailure.peerRejected }
        let transport = ProcessBoundTransport(base: makeTransport(timeout: timeout), pid: pid)
        do {
            _ = try await negotiate(using: Self.makeNegotiator(), over: transport, timeout: timeout)
            return false
        } catch let error as AirTTYConnError where error.code == .upgradeRequired {
            return error.upgrade?.target == .localNetd
        }
    }

    private func negotiate(
        using negotiator: AirTTYControlNegotiator, over transport: any ConnectionTransport, timeout: TimeInterval
    ) async throws -> AirTTYControlHello {
        let controller = try Self.makeRequestController(timeout: timeout)
        controller.start()
        defer { controller.finish() }
        return try await withTaskCancellationHandler {
            do {
                let hello = try await negotiator.renegotiate(
                    client: AirTTYHTTPClient(transport: transport),
                    timeout: timeout,
                    requestController: controller
                )
                try controller.checkState()
                return hello
            } catch {
                throw Self.mapTransportError(controller.mapError(error))
            }
        } onCancel: {
            controller.cancel()
        }
    }

    public func renegotiateControl(timeout: TimeInterval) async throws {
        try await renegotiate(timeout: timeout)
    }

    public func shutdown(timeout: TimeInterval = 2) async throws {
        let _: MeshOKResponse = try await request(method: "POST", path: "/v1/shutdown", body: EmptyBody(), timeout: timeout)
    }

    public func restart(confirmedSessions: [String], timeout: TimeInterval = 5) async throws {
        let _: MeshOKResponse = try await request(
            method: "POST", path: "/v1/restart", body: MeshRestartRequest(confirmedSessions: confirmedSessions), timeout: timeout
        )
    }

    public func restart(
        confirmedSessions: [String],
        verifyingPeer: @escaping @Sendable (Int32) -> Bool,
        timeout: TimeInterval = 5
    ) async throws {
        let _: (MeshOKResponse, String) = try await requestWithInstance(
            method: "POST",
            path: "/v1/restart",
            body: MeshRestartRequest(confirmedSessions: confirmedSessions),
            timeout: timeout,
            beforeSocketWrite: { socket in
                guard let pid = socket.peerProcessID(), verifyingPeer(pid) else {
                    throw MeshIPCFailure.peerRejected
                }
            }
        )
    }

    /// Classifies an IPC error for lifecycle retry/stop decisions.
    /// Returns `nil` for `CancellationError` (handled separately from failures).
    /// Only `ENOENT`, `ECONNREFUSED`, and EOF/`ECONNRESET` before response headers
    /// classify as `.transient`.
    public static func classify(_ e: Error) -> MeshIPCFailure? {
        if e is CancellationError { return nil }
        if let failure = e as? MeshIPCFailure { return failure }
        if let ipcError = e as? MeshIPCError {
            switch ipcError {
            case .daemonUnavailable:
                return .transient
            case .timedOut:
                return .timedOut
            case .socketPermissionDenied,
                 .invalidSocketPath,
                 .peerUIDMismatch,
                 .malformedHTTPResponse,
                 .responseTooLarge,
                 .apiError,
                 .totpRequired,
                 .decodingFailed,
                 .sessionsChanged:
                return .fatal
            }
        }
        if e is AirTTYConnError {
            return .fatal
        }
        if let socketError = e as? AirTTYSocketError {
            switch socketError {
            case .unavailable: return .transient
            case .timedOut: return .timedOut
            case .invalidSocketPath, .permissionDenied, .peerUIDMismatch: return .fatal
            }
        }
        if let posixSocket = e as? AirTTYPOSIXSocketError {
            switch posixSocket.errno {
            case ENOENT, ECONNREFUSED: return .transient
            case EAGAIN, ETIMEDOUT: return .timedOut
            default: return .fatal
            }
        }
        if e is AirTTYHTTPPreHeaderFailure {
            return .transient
        }
        if let posix = e as? POSIXError {
            switch posix.code {
            case .ENOENT, .ECONNREFUSED: return .transient
            case .EAGAIN, .ETIMEDOUT: return .timedOut
            default: return .fatal
            }
        }
        return .fatal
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
        return UnixSocketTransport(socketPath: socketPath, stateDirectory: stateDirectory)
    }

    func request<Body: Encodable, Response: Decodable & Sendable>(
        method: String,
        path: String,
        body: Body?,
        timeout: TimeInterval
    ) async throws -> Response {
        try await requestWithInstance(method: method, path: path, body: body, timeout: timeout).0
    }

    private static func makeRequestController(timeout: TimeInterval) throws -> AirTTYRequestController {
        try Task.checkCancellation()
        guard !timeout.isNaN, timeout > 0 else { throw MeshIPCError.timedOut }
        let bounded = min(timeout, 365 * 24 * 3600)
        let deadline = ContinuousClock.now + .seconds(bounded)
        return AirTTYRequestController(deadline: deadline)
    }

    private func requestWithInstance<Body: Encodable, Response: Decodable & Sendable>(
        method: String,
        path: String,
        body: Body?,
        timeout: TimeInterval,
        beforeSocketWrite: AirTTYSocketWriteGate? = nil
    ) async throws -> (Response, String) {
        let controller = try Self.makeRequestController(timeout: timeout)
        let bodyData = try body.map { try MeshJSON.makeEncoder().encode($0) }
        let transport = makeTransport(timeout: timeout)
        controller.start()
        defer { controller.finish() }
        return try await withTaskCancellationHandler {
            do {
                let statusCode: Int
                let instanceID: String?
                let responseBody: Data
                do {
                    let response = try await negotiator.open(
                        client: AirTTYHTTPClient(transport: transport),
                        method: method,
                        path: path,
                        body: bodyData,
                        timeout: timeout,
                        maximumWireBytes: Self.maximumResponseBytes,
                        requestController: controller,
                        beforeSocketWrite: beforeSocketWrite
                    )
                    defer { response.close() }
                    statusCode = response.statusCode
                    instanceID = response.headers["airtty-instance"]
                    responseBody = try await response.readBody(maxBytes: Self.maximumResponseBytes)
                }
                try controller.checkState()
                let decoded: Response = try Self.decodeResponse(statusCode: statusCode, body: responseBody)
                guard let instanceID, !instanceID.isEmpty else {
                    throw AirTTYConnError(code: .internal, message: "Missing AirTTY-Instance", retryable: false, stage: .channel)
                }
                try controller.checkState()
                return (decoded, instanceID)
            } catch {
                throw Self.mapTransportError(controller.mapError(error))
            }
        } onCancel: {
            controller.cancel()
        }
    }

    private static func mapTransportError(_ error: any Error) -> any Error {
        switch error {
        case is CancellationError, is MeshIPCFailure, is MeshIPCError, is AirTTYConnError:
            return error
        case is AirTTYHTTPPreHeaderFailure:
            return MeshIPCError.daemonUnavailable
        case let posix as AirTTYPOSIXSocketError:
            switch posix.errno {
            case ENOENT, ECONNREFUSED:
                return MeshIPCError.daemonUnavailable
            case EAGAIN, ETIMEDOUT:
                return MeshIPCError.timedOut
            case EACCES, EPERM:
                return MeshIPCError.socketPermissionDenied
            default:
                return POSIXError(POSIXErrorCode(rawValue: posix.errno) ?? .EIO)
            }
        case let socketError as AirTTYSocketError:
            return meshSocketError(socketError)
        case let httpError as AirTTYHTTPError:
            if case .responseTooLarge = httpError { return MeshIPCError.responseTooLarge }
            return MeshIPCError.malformedHTTPResponse
        case let decodingError as DecodingError:
            return MeshIPCError.decodingFailed(SSHOutputSanitizer.clean(decodingError.localizedDescription))
        default:
            return error
        }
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
                if statusCode == 409, apiErr.code == "sessionsChanged" { throw MeshIPCError.sessionsChanged }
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
