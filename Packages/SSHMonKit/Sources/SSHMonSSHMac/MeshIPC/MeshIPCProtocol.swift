#if os(macOS)
import Foundation
import SSHMonCore

public enum MeshIPCError: Error, LocalizedError, Equatable, Sendable {
    case daemonUnavailable
    case socketPermissionDenied
    case invalidSocketPath
    case peerUIDMismatch
    case timedOut
    case malformedHTTPResponse
    case responseTooLarge
    case apiError(statusCode: Int, message: String)
    case totpRequired(statusCode: Int, message: String)
    case decodingFailed(String)
    /// `POST /v1/restart` refused: the live sessions are not the confirmed ones.
    case sessionsChanged

    public var isTOTPRequired: Bool {
        if case .totpRequired = self {
            return true
        }
        return false
    }

    public var errorDescription: String? {
        switch self {
        case .daemonUnavailable:
            return "本地组网守护进程（sshmon-netd）尚未就绪。"
        case .socketPermissionDenied:
            return "无权访问本地组网控制通道。"
        case .invalidSocketPath:
            return "本地组网控制套接字路径无效。"
        case .peerUIDMismatch:
            return "本地组网守护进程身份校验未通过，已拒绝通信。"
        case .timedOut:
            return "与组网守护进程通信超时。"
        case .malformedHTTPResponse:
            return "组网守护进程返回了无效的响应格式。"
        case .responseTooLarge:
            return "组网守护进程响应超出安全大小限制。"
        case .apiError(_, let message), .totpRequired(_, let message):
            return message
        case .decodingFailed(let detail):
            return "无法解析组网数据：\(detail)"
        case .sessionsChanged:
            return "本机会话已变化，未执行重启。"
        }
    }
}

/// Verified readiness snapshot returned from a single `GET /v1/status` response:
/// `status` (decoded body) and `instanceID` (`AirTTY-Instance` header) come from
/// the same negotiated response.
public struct MeshDaemonReadiness: Sendable, Equatable {
    public let status: MeshDaemonStatus
    public let instanceID: String

    public init(status: MeshDaemonStatus, instanceID: String) {
        self.status = status
        self.instanceID = instanceID
    }
}

/// High-level IPC failure classification used by the macOS netd lifecycle coordinator.
public enum MeshIPCFailure: Error, LocalizedError, Equatable, Hashable, Sendable {
    case transient
    case timedOut
    case peerRejected
    case fatal

    public var ipcError: MeshIPCError? {
        switch self {
        case .transient: return .daemonUnavailable
        case .timedOut: return .timedOut
        case .peerRejected: return .peerUIDMismatch
        case .fatal: return nil
        }
    }

    public var errorDescription: String? { ipcError?.errorDescription }
}

/// A fresh, process-bound control hello. No cached negotiation, status
/// inference or transport failure can authorize an incompatible restart.
public protocol MeshIPCPeerVerifying: Sendable {
    func verifyIncompatiblePeer(pid: Int32, timeout: TimeInterval) async throws -> Bool
}


public protocol MeshIPCClientProtocol: Sendable {
    func status(timeout: TimeInterval) async throws -> MeshDaemonStatus
    /// Verified control-plane readiness probe returning status and `AirTTY-Instance`
    /// from the same validated response within one call-wide deadline.
    func readiness(timeout: TimeInterval) async throws -> MeshDaemonReadiness
    func shutdown(timeout: TimeInterval) async throws
    /// "Restart now" (P2-11 patch F.3): netd restarts only if its live PTY
    /// sessions are exactly `confirmedSessions`, else throws `.sessionsChanged`.
    func restart(confirmedSessions: [String], timeout: TimeInterval) async throws
    /// Verified-peer restart: before every write (including the single allowed
    /// 428 `helloRequired` replay), queries `LOCAL_PEERPID` on the connected Unix
    /// socket and invokes `verifyingPeer`. Throws `MeshIPCFailure.peerRejected`
    /// without writing any bytes if the PID cannot be read or is rejected.
    func restart(
        confirmedSessions: [String],
        verifyingPeer: @escaping @Sendable (Int32) -> Bool,
        timeout: TimeInterval
    ) async throws
    /// Leaves a cached `upgradeRequired(localNetd)` and sends one hello (P2-11 A,
    /// `renegotiate()`). Called only after the App replaced the incompatible netd.
    func renegotiateControl(timeout: TimeInterval) async throws
    func login(serverURL: String, username: String, password: String, deviceName: String, timeout: TimeInterval) async throws -> MeshDaemonStatus
    func loginWithTOTP(serverURL: String, username: String, password: String, totpCode: String?, deviceName: String, timeout: TimeInterval) async throws -> MeshDaemonStatus
    func register(serverURL: String, username: String, password: String, deviceName: String, timeout: TimeInterval) async throws -> MeshDaemonStatus
    func logout(timeout: TimeInterval) async throws -> MeshDaemonStatus
    func updateSelfPolicy(_ policy: MeshNodeSelfPolicy, timeout: TimeInterval) async throws -> MeshDaemonStatus
    func createShare(_ createRequest: MeshCreateShareRequest, timeout: TimeInterval) async throws -> MeshShareCodeInfo
    func revokeShare(shareID: String, timeout: TimeInterval) async throws
    func revokeGrant(grantID: String, timeout: TimeInterval) async throws
    func redeemShare(serverURL: String, code: String, timeout: TimeInterval) async throws -> MeshShareGrantInfo
    func pingPeer(nodeID: String, timeout: TimeInterval) async throws -> MeshPeerRuntimeStatus
    func pingPeer(nodeID: String, preferCached: Bool, maxAgeMs: Int64?, timeout: TimeInterval) async throws -> MeshPeerRuntimeStatus
    func upgradePeerDirect(nodeID: String, timeout: TimeInterval) async throws -> MeshPeerRuntimeStatus
    func updateNetPreferences(_ prefs: MeshNetPreferences, timeout: TimeInterval) async throws -> MeshDaemonStatus
    func refreshPeers(timeout: TimeInterval) async throws -> MeshDaemonStatus
    func approveNode(nodeID: String, approved: Bool, timeout: TimeInterval) async throws -> MeshDaemonStatus
    func deletePeerNode(nodeID: String, timeout: TimeInterval) async throws -> MeshDaemonStatus
    func trustPeerKey(nodeID: String, timeout: TimeInterval) async throws -> MeshDaemonStatus
    func reportSnapshots(_ request: MeshSnapshotReportRequest, timeout: TimeInterval) async throws -> MeshSnapshotReportResponse
    func createWatchToken(timeout: TimeInterval) async throws -> MeshWatchTokenResponse
    /// `GET /v1/host-ssh/probe?port=<n>` — checks this Mac's own loopback Remote Login (`sshd`).
    func probeHostSSH(port: Int, timeout: TimeInterval) async throws -> MeshHostSSHProbeResult
    func listLocalForwards(peerNodeID: String?, timeout: TimeInterval) async throws -> [MeshLocalForwardStatus]
    func startLocalForward(_ request: MeshStartLocalForwardRequest, timeout: TimeInterval) async throws -> MeshLocalForwardsResponse
    func stopLocalForward(_ request: MeshStopLocalForwardRequest, timeout: TimeInterval) async throws -> [MeshLocalForwardStatus]
    func hibernateDaemon(timeout: TimeInterval) async throws -> MeshDaemonStatus
    func wakeDaemon(timeout: TimeInterval) async throws -> MeshDaemonStatus
}

public extension MeshIPCClientProtocol {
    func status() async throws -> MeshDaemonStatus {
        try await status(timeout: 5)
    }

    func shutdown(timeout: TimeInterval) async throws {}

    func shutdown() async throws {
        try await shutdown(timeout: 2)
    }

    func login(serverURL: String, username: String, password: String, deviceName: String) async throws -> MeshDaemonStatus {
        try await login(serverURL: serverURL, username: username, password: password, deviceName: deviceName, timeout: 20)
    }

    func loginWithTOTP(serverURL: String, username: String, password: String, totpCode: String?, deviceName: String, timeout: TimeInterval) async throws -> MeshDaemonStatus {
        try await login(serverURL: serverURL, username: username, password: password, deviceName: deviceName, timeout: timeout)
    }

    func loginWithTOTP(serverURL: String, username: String, password: String, totpCode: String?, deviceName: String) async throws -> MeshDaemonStatus {
        try await loginWithTOTP(serverURL: serverURL, username: username, password: password, totpCode: totpCode, deviceName: deviceName, timeout: 20)
    }

    func approveNode(nodeID: String, approved: Bool, timeout: TimeInterval) async throws -> MeshDaemonStatus {
        try await status(timeout: timeout)
    }

    func approveNode(nodeID: String, approved: Bool) async throws -> MeshDaemonStatus {
        try await approveNode(nodeID: nodeID, approved: approved, timeout: 15)
    }

    func deletePeerNode(nodeID: String, timeout: TimeInterval) async throws -> MeshDaemonStatus {
        throw MeshIPCError.apiError(statusCode: 404, message: "当前组网引擎版本不支持移除节点。")
    }

    func deletePeerNode(nodeID: String) async throws -> MeshDaemonStatus {
        try await deletePeerNode(nodeID: nodeID, timeout: 15)
    }

    func trustPeerKey(nodeID: String, timeout: TimeInterval) async throws -> MeshDaemonStatus {
        try await status(timeout: timeout)
    }

    func trustPeerKey(nodeID: String) async throws -> MeshDaemonStatus {
        try await trustPeerKey(nodeID: nodeID, timeout: 15)
    }

    func register(serverURL: String, username: String, password: String, deviceName: String) async throws -> MeshDaemonStatus {
        try await register(serverURL: serverURL, username: username, password: password, deviceName: deviceName, timeout: 20)
    }

    func logout() async throws -> MeshDaemonStatus {
        try await logout(timeout: 10)
    }

    func updateSelfPolicy(_ policy: MeshNodeSelfPolicy) async throws -> MeshDaemonStatus {
        try await updateSelfPolicy(policy, timeout: 15)
    }

    func createShare(_ createRequest: MeshCreateShareRequest) async throws -> MeshShareCodeInfo {
        try await createShare(createRequest, timeout: 15)
    }

    func revokeShare(shareID: String) async throws {
        try await revokeShare(shareID: shareID, timeout: 15)
    }

    func revokeGrant(grantID: String) async throws {
        try await revokeGrant(grantID: grantID, timeout: 15)
    }

    func redeemShare(serverURL: String, code: String) async throws -> MeshShareGrantInfo {
        try await redeemShare(serverURL: serverURL, code: code, timeout: 20)
    }

    func pingPeer(nodeID: String) async throws -> MeshPeerRuntimeStatus {
        try await pingPeer(nodeID: nodeID, timeout: 15)
    }

    func pingPeer(nodeID: String, preferCached: Bool, maxAgeMs: Int64?, timeout: TimeInterval) async throws -> MeshPeerRuntimeStatus {
        _ = (preferCached, maxAgeMs)
        return try await pingPeer(nodeID: nodeID, timeout: timeout)
    }

    func pingPeer(nodeID: String, preferCached: Bool, maxAgeMs: Int64? = nil) async throws -> MeshPeerRuntimeStatus {
        try await pingPeer(nodeID: nodeID, preferCached: preferCached, maxAgeMs: maxAgeMs, timeout: 15)
    }

    func upgradePeerDirect(nodeID: String, timeout: TimeInterval) async throws -> MeshPeerRuntimeStatus {
        try await pingPeer(nodeID: nodeID, timeout: timeout)
    }

    func upgradePeerDirect(nodeID: String) async throws -> MeshPeerRuntimeStatus {
        try await upgradePeerDirect(nodeID: nodeID, timeout: 10)
    }

    func updateNetPreferences(_ prefs: MeshNetPreferences, timeout: TimeInterval) async throws -> MeshDaemonStatus {
        try await status(timeout: timeout)
    }

    func updateNetPreferences(_ prefs: MeshNetPreferences) async throws -> MeshDaemonStatus {
        try await updateNetPreferences(prefs, timeout: 10)
    }

    func refreshPeers() async throws -> MeshDaemonStatus {
        try await refreshPeers(timeout: 15)
    }

    func reportSnapshots(_ request: MeshSnapshotReportRequest) async throws -> MeshSnapshotReportResponse {
        try await reportSnapshots(request, timeout: 10)
    }

    func createWatchToken() async throws -> MeshWatchTokenResponse {
        try await createWatchToken(timeout: 15)
    }

    /// Older daemons without the endpoint surface a clear unavailable error instead of guessing.
    func probeHostSSH(port: Int, timeout: TimeInterval) async throws -> MeshHostSSHProbeResult {
        throw MeshIPCError.apiError(statusCode: 404, message: "当前组网引擎版本不支持本机 SSH 探测。")
    }

    func probeHostSSH(port: Int = MeshHostSSHPort.defaultPort) async throws -> MeshHostSSHProbeResult {
        try await probeHostSSH(port: port, timeout: 5)
    }

    func listLocalForwards(peerNodeID: String? = nil, timeout: TimeInterval) async throws -> [MeshLocalForwardStatus] {
        _ = peerNodeID
        let st = try await status(timeout: timeout)
        return st.localForwards
    }

    func listLocalForwards(peerNodeID: String? = nil) async throws -> [MeshLocalForwardStatus] {
        try await listLocalForwards(peerNodeID: peerNodeID, timeout: 10)
    }

    func startLocalForward(_ request: MeshStartLocalForwardRequest, timeout: TimeInterval) async throws -> MeshLocalForwardsResponse {
        _ = (request, timeout)
        throw MeshIPCError.apiError(statusCode: 404, message: "当前组网引擎版本不支持本地端口转发。")
    }

    func startLocalForward(_ request: MeshStartLocalForwardRequest) async throws -> MeshLocalForwardsResponse {
        try await startLocalForward(request, timeout: 15)
    }

    func stopLocalForward(_ request: MeshStopLocalForwardRequest, timeout: TimeInterval) async throws -> [MeshLocalForwardStatus] {
        _ = (request, timeout)
        throw MeshIPCError.apiError(statusCode: 404, message: "当前组网引擎版本不支持本地端口转发。")
    }

    func stopLocalForward(_ request: MeshStopLocalForwardRequest) async throws -> [MeshLocalForwardStatus] {
        try await stopLocalForward(request, timeout: 10)
    }

    func hibernateDaemon(timeout: TimeInterval) async throws -> MeshDaemonStatus {
        try await status(timeout: timeout)
    }

    func hibernateDaemon() async throws -> MeshDaemonStatus {
        try await hibernateDaemon(timeout: 10)
    }

    func wakeDaemon(timeout: TimeInterval) async throws -> MeshDaemonStatus {
        try await status(timeout: timeout)
    }

    func wakeDaemon() async throws -> MeshDaemonStatus {
        try await wakeDaemon(timeout: 15)
    }
}
#endif
