import Foundation
import XCTest
@testable import SSHMonCore
@testable import SSHMonSSHMac

final class MeshNodeManagementIPCTests: XCTestCase {

    func testDeleteAndApproveNodeRequestJSONEncoding() throws {
        let deleteReq = MeshDeleteNodeRequest(nodeId: "node-dup-123")
        let deleteData = try MeshJSON.makeEncoder().encode(deleteReq)
        let deleteObj = try XCTUnwrap(JSONSerialization.jsonObject(with: deleteData) as? [String: Any])
        XCTAssertEqual(deleteObj["nodeId"] as? String, "node-dup-123")
        XCTAssertEqual(deleteObj.count, 1)
        XCTAssertEqual(try MeshJSON.makeDecoder().decode(MeshDeleteNodeRequest.self, from: deleteData), deleteReq)

        let approveReq = MeshApproveNodeRequest(nodeId: "node-pending-456", approved: true)
        let approveData = try MeshJSON.makeEncoder().encode(approveReq)
        let approveObj = try XCTUnwrap(JSONSerialization.jsonObject(with: approveData) as? [String: Any])
        XCTAssertEqual(approveObj["nodeId"] as? String, "node-pending-456")
        XCTAssertEqual(approveObj["approved"] as? Bool, true)
    }

    func testMeshIPCClientDeletePeerNodeAndApproveNodeDispatchOverSocket() async throws {
        final class RequestState: @unchecked Sendable {
            private let lock = NSLock()
            var peers: [MeshPeerRuntimeStatus] = [
                MeshPeerRuntimeStatus(
                    node: MeshNodeInfo(id: "node-pending-1", name: "New Mac", pendingApproval: true, online: true)
                ),
                MeshPeerRuntimeStatus(
                    node: MeshNodeInfo(id: "node-dup-1", name: "Old Duplicate Mac", pendingApproval: false, online: false)
                ),
            ]
            var calls: [(method: String, path: String)] = []

            func snapshotStatus() -> MeshDaemonStatus {
                MeshDaemonStatus(
                    running: true,
                    loggedIn: true,
                    serverUrl: "https://api.sshmon.com",
                    signalConnected: true,
                    selfNodeId: "node-self-mac",
                    peers: peers
                )
            }

            func record(_ method: String, _ path: String) {
                lock.withLock { calls.append((method, path)) }
            }

            func approve(nodeID: String, approved: Bool) -> MeshDaemonStatus {
                lock.withLock {
                    if let idx = peers.firstIndex(where: { $0.node.id == nodeID }) {
                        peers[idx].node.pendingApproval = !approved
                    }
                    return snapshotStatus()
                }
            }

            func delete(nodeID: String) -> MeshDaemonStatus {
                lock.withLock {
                    peers.removeAll { $0.node.id == nodeID }
                    return snapshotStatus()
                }
            }
        }

        let state = RequestState()
        let mockServer = MockUnixSocketPairServer { method, path, body in
            state.record(method, path)
            if method == "POST", path == "/v1/nodes/approve" {
                let req = try! MeshJSON.makeDecoder().decode(MeshApproveNodeRequest.self, from: body)
                let updated = state.approve(nodeID: req.nodeId, approved: req.approved)
                return .json(statusCode: 200, body: try! MeshJSON.makeEncoder().encode(updated))
            }
            if method == "POST", path == "/v1/nodes/delete" {
                let req = try! MeshJSON.makeDecoder().decode(MeshDeleteNodeRequest.self, from: body)
                if req.nodeId == "node-self-mac" {
                    return .json(statusCode: 400, body: Data(#"{"error":"cannot delete self node"}"#.utf8))
                }
                if req.nodeId == "node-forbidden" {
                    return .json(statusCode: 403, body: Data(#"{"error":"forbidden"}"#.utf8))
                }
                let updated = state.delete(nodeID: req.nodeId)
                return .json(statusCode: 200, body: try! MeshJSON.makeEncoder().encode(updated))
            }
            return .json(statusCode: 404, body: Data(#"{"error":"not found"}"#.utf8))
        }

        let concrete = MeshIPCClient(connectionProvider: { _ in try mockServer.connectClientFD() })
        let protocolClient: any MeshIPCClientProtocol = concrete

        // 1. Approve pending peer
        let approved = try await protocolClient.approveNode(nodeID: "node-pending-1", approved: true)
        XCTAssertEqual(approved.peers.first(where: { $0.node.id == "node-pending-1" })?.node.pendingApproval, false)

        // 2. Delete duplicate peer via existential protocol dispatch (must hit concrete POST /v1/nodes/delete)
        let afterDelete = try await protocolClient.deletePeerNode(nodeID: "node-dup-1")
        XCTAssertFalse(afterDelete.peers.contains { $0.node.id == "node-dup-1" })
        XCTAssertEqual(afterDelete.peers.map(\.node.id), ["node-pending-1"])

        // 3. Server 400 / 403 errors propagate cleanly
        do {
            _ = try await concrete.deletePeerNode(nodeID: "node-self-mac", timeout: 5)
            XCTFail("Expected HTTP 400 apiError")
        } catch let MeshIPCError.apiError(statusCode, message) {
            XCTAssertEqual(statusCode, 400)
            XCTAssertEqual(message, "cannot delete self node")
        }

        do {
            _ = try await concrete.deletePeerNode(nodeID: "node-forbidden", timeout: 5)
            XCTFail("Expected HTTP 403 apiError")
        } catch let MeshIPCError.apiError(statusCode, message) {
            XCTAssertEqual(statusCode, 403)
            XCTAssertEqual(message, "forbidden")
        }

        // 4. Protocol default fallback returns clear 404 API error for older clients without deletePeerNode
        let legacyStub = LegacyNoDeleteIPCStub()
        do {
            _ = try await legacyStub.deletePeerNode(nodeID: "node-any")
            XCTFail("Expected 404 apiError from default protocol implementation")
        } catch let MeshIPCError.apiError(statusCode, message) {
            XCTAssertEqual(statusCode, 404)
            XCTAssertFalse(message.isEmpty)
        }
    }
}

private struct LegacyNoDeleteIPCStub: MeshIPCClientProtocol {
    func readiness(timeout: TimeInterval) async throws -> MeshDaemonReadiness {
        MeshDaemonReadiness(status: try await status(timeout: timeout), instanceID: "legacy-stub")
    }
    func restart(confirmedSessions: [String], verifyingPeer: @escaping @Sendable (Int32) -> Bool, timeout: TimeInterval) async throws {
        throw MeshIPCFailure.peerRejected
    }
    func renegotiateControl(timeout: TimeInterval) async throws {}
    func restart(confirmedSessions: [String], timeout: TimeInterval) async throws { throw MeshIPCError.daemonUnavailable }
    func status(timeout: TimeInterval) async throws -> MeshDaemonStatus { MeshDaemonStatus() }
    func login(serverURL: String, username: String, password: String, deviceName: String, timeout: TimeInterval) async throws -> MeshDaemonStatus { MeshDaemonStatus() }
    func register(serverURL: String, username: String, password: String, deviceName: String, timeout: TimeInterval) async throws -> MeshDaemonStatus { MeshDaemonStatus() }
    func logout(timeout: TimeInterval) async throws -> MeshDaemonStatus { MeshDaemonStatus() }
    func updateSelfPolicy(_ policy: MeshNodeSelfPolicy, timeout: TimeInterval) async throws -> MeshDaemonStatus { MeshDaemonStatus() }
    func createShare(_ createRequest: MeshCreateShareRequest, timeout: TimeInterval) async throws -> MeshShareCodeInfo {
        MeshShareCodeInfo(id: "s", code: "AT-0000-0000", shareUrl: "", nodeId: createRequest.nodeId)
    }
    func revokeShare(shareID: String, timeout: TimeInterval) async throws {}
    func revokeGrant(grantID: String, timeout: TimeInterval) async throws {}
    func redeemShare(serverURL: String, code: String, timeout: TimeInterval) async throws -> MeshShareGrantInfo {
        MeshShareGrantInfo(id: "g", code: code, nodeId: "n")
    }
    func pingPeer(nodeID: String, timeout: TimeInterval) async throws -> MeshPeerRuntimeStatus {
        MeshPeerRuntimeStatus(node: MeshNodeInfo(id: nodeID, name: "Peer"))
    }
    func refreshPeers(timeout: TimeInterval) async throws -> MeshDaemonStatus { MeshDaemonStatus() }
    func reportSnapshots(_ request: MeshSnapshotReportRequest, timeout: TimeInterval) async throws -> MeshSnapshotReportResponse {
        MeshSnapshotReportResponse(ok: true, nextIntervalSeconds: 15)
    }
    func createWatchToken(timeout: TimeInterval) async throws -> MeshWatchTokenResponse {
        MeshWatchTokenResponse(token: "t", createdAt: "2026-12-01T00:00:00Z")
    }
}
