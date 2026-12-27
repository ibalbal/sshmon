import Foundation
@testable import SSHMonApp
@testable import SSHMonCore
@testable import SSHMonSSHMac

/// Configurable in-memory `MeshIPCClientProtocol` stub for policy/remediation tests.
final class PolicyStubMeshIPCClient: MeshIPCClientProtocol, @unchecked Sendable {
    var statusToReturn = MeshDaemonStatus(
        running: true,
        loggedIn: true,
        serverUrl: "https://mesh.sshmon.app",
        signalConnected: true,
        selfNodeId: "node-remediation"
    )
    var statusError: Error?
    var policyError: Error?

    func renegotiateControl(timeout: TimeInterval) async throws {}
    func readiness(timeout: TimeInterval) async throws -> MeshDaemonReadiness {
        MeshDaemonReadiness(status: try await status(timeout: timeout), instanceID: "policy-stub-instance")
    }
    func restart(confirmedSessions: [String], timeout: TimeInterval) async throws { throw MeshIPCError.daemonUnavailable }
    func restart(confirmedSessions: [String], verifyingPeer: @escaping @Sendable (Int32) -> Bool, timeout: TimeInterval) async throws {
        throw MeshIPCError.daemonUnavailable
    }
    func status(timeout: TimeInterval) async throws -> MeshDaemonStatus {
        if let statusError { throw statusError }
        return statusToReturn
    }

    func login(serverURL: String, username: String, password: String, deviceName: String, timeout: TimeInterval) async throws -> MeshDaemonStatus {
        statusToReturn
    }

    func register(serverURL: String, username: String, password: String, deviceName: String, timeout: TimeInterval) async throws -> MeshDaemonStatus {
        statusToReturn
    }

    func logout(timeout: TimeInterval) async throws -> MeshDaemonStatus { statusToReturn }

    func updateSelfPolicy(_ policy: MeshNodeSelfPolicy, timeout: TimeInterval) async throws -> MeshDaemonStatus {
        if let policyError { throw policyError }
        statusToReturn.selfPolicy = policy
        return statusToReturn
    }

    func createShare(_ createRequest: MeshCreateShareRequest, timeout: TimeInterval) async throws -> MeshShareCodeInfo {
        MeshShareCodeInfo(id: "s", code: "AT-0000-0000", shareUrl: "airtty://share/AT-0000-0000", nodeId: createRequest.nodeId)
    }

    func revokeShare(shareID: String, timeout: TimeInterval) async throws {}
    func revokeGrant(grantID: String, timeout: TimeInterval) async throws {}

    func redeemShare(serverURL: String, code: String, timeout: TimeInterval) async throws -> MeshShareGrantInfo {
        MeshShareGrantInfo(id: "g", code: code, nodeId: "node-g")
    }

    func pingPeer(nodeID: String, timeout: TimeInterval) async throws -> MeshPeerRuntimeStatus {
        MeshPeerRuntimeStatus(node: MeshNodeInfo(id: nodeID, name: "Peer", online: true), route: AirTTYRoute(kind: .meshDirect, engine: .netd, rttMs: 5, peerService: .peer, observedAt: .now))
    }

    func refreshPeers(timeout: TimeInterval) async throws -> MeshDaemonStatus { statusToReturn }

    func reportSnapshots(_ request: MeshSnapshotReportRequest, timeout: TimeInterval) async throws -> MeshSnapshotReportResponse {
        MeshSnapshotReportResponse(ok: true, nextIntervalSeconds: 15)
    }

    func createWatchToken(timeout: TimeInterval) async throws -> MeshWatchTokenResponse {
        MeshWatchTokenResponse(token: "smw_0000", createdAt: "2026-11-26T00:00:00Z")
    }
}
