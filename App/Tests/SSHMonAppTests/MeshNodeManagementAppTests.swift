import AppKit
import Foundation
import XCTest
@testable import SSHMonApp
@testable import SSHMonCore
@testable import SSHMonSSHMac

final class MeshNodeManagementAppTests: XCTestCase {

    // MARK: - InProcessMeshIPCClient Node Approve & Delete Dispatch

    func testInProcessMeshIPCClientDispatchesDeletePeerNodeAndApproveNode() async throws {
        let backend = NodeMgmtMockInProcessBackend()
        let client = InProcessMeshIPCClient(backend: backend)

        let approved = try await client.approveNode(nodeID: "node-pending-1", approved: true, timeout: 10)
        XCTAssertEqual(backend.calls.last?.method, "POST")
        XCTAssertEqual(backend.calls.last?.path, "/v1/nodes/approve")
        XCTAssertEqual(backend.calls.last?.bodyNodeID, "node-pending-1")
        XCTAssertEqual(backend.calls.last?.bodyApproved, true)
        XCTAssertTrue(approved.running)

        let deleted = try await client.deletePeerNode(nodeID: "node-stale-2", timeout: 10)
        XCTAssertEqual(backend.calls.last?.method, "POST")
        XCTAssertEqual(backend.calls.last?.path, "/v1/nodes/delete")
        XCTAssertEqual(backend.calls.last?.bodyNodeID, "node-stale-2")
        XCTAssertTrue(deleted.running)
    }

    // MARK: - MeshDaemonController Approve, Delete & Stale Local Ghost Removal

    @MainActor
    func testMeshDaemonControllerApproveDeleteAndSelfNodeProtection() async throws {
        let suiteName = "com.sshmon.tests.nodemgmt.ctrl.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("sm-nodemgmt-\(UUID().uuidString.prefix(8))", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let localHost = ProcessInfo.processInfo.hostName
        let stub = NodeMgmtStubMeshIPCClient(
            status: MeshDaemonStatus(
                running: true,
                loggedIn: true,
                serverUrl: "https://api.sshmon.com",
                signalConnected: true,
                selfNodeId: "node-this-mac",
                peers: [
                    MeshPeerRuntimeStatus(
                        node: MeshNodeInfo(
                            id: "node-pending-mac",
                            name: "MacBook Pro",
                            hostname: "mbp-remote.local",
                            osType: "darwin",
                            pendingApproval: true,
                            online: true,
                            allowHostMetrics: true,
                            allowHostPTY: true
                        ),
                        linkType: .disconnected
                    ),
                    MeshPeerRuntimeStatus(
                        node: MeshNodeInfo(
                            id: "node-stale-local",
                            name: MeshDaemonController.defaultDeviceName(),
                            hostname: localHost,
                            osType: "darwin",
                            pendingApproval: false,
                            online: false,
                            allowHostMetrics: true
                        ),
                        linkType: .disconnected
                    ),
                ]
            )
        )

        let controller = MeshDaemonController(
            isDemo: false,
            autoLaunchDaemon: false,
            customSocketPath: tempDir.appendingPathComponent("ctrl.sock").path,
            customStateDirectory: tempDir.appendingPathComponent("state", isDirectory: true),
            ipcClient: stub,
            defaults: defaults
        )
        defer { controller.shutdown() }

        var deletedCallbacks: [String] = []
        controller.onPeerDeleted = { deletedCallbacks.append($0) }

        await controller.refreshStatusSilently()
        XCTAssertEqual(controller.remotePeers.map(\.node.id), ["node-pending-mac"])
        XCTAssertEqual(controller.staleLocalPeers.map(\.node.id), ["node-stale-local"])

        // 1. Self node cannot be deleted
        let selfDeleted = await controller.deletePeerNode(nodeID: "node-this-mac")
        XCTAssertFalse(selfDeleted)
        XCTAssertTrue(controller.bannerIsError)
        XCTAssertTrue(stub.deletedNodeIDs.isEmpty)

        // 2. Approve pending node
        await controller.approvePeerNode(nodeID: "node-pending-mac", approved: true)
        XCTAssertEqual(stub.approvedCalls.count, 1)
        XCTAssertEqual(stub.approvedCalls.first?.nodeID, "node-pending-mac")
        XCTAssertEqual(stub.approvedCalls.first?.approved, true)
        XCTAssertEqual(controller.peer(for: "node-pending-mac")?.node.pendingApproval, false)

        // 3. Delete stale local ghost actually calls POST /v1/nodes/delete on server
        let staleDeleted = await controller.deletePeerNode(nodeID: "node-stale-local")
        XCTAssertTrue(staleDeleted)
        XCTAssertEqual(stub.deletedNodeIDs, ["node-stale-local"])
        XCTAssertEqual(deletedCallbacks, ["node-stale-local"])
        XCTAssertTrue(controller.staleLocalPeers.isEmpty)
        XCTAssertFalse(controller.bannerIsError)

        // 4. Delete remote peer node
        let remoteDeleted = await controller.deletePeerNode(nodeID: "node-pending-mac")
        XCTAssertTrue(remoteDeleted)
        XCTAssertEqual(stub.deletedNodeIDs, ["node-stale-local", "node-pending-mac"])
        XCTAssertTrue(controller.remotePeers.isEmpty)
    }

    // MARK: - Stale Auto-Synced Server Cleanup on Delete & Server Disappearance

    @MainActor
    func testAppModelCleansStaleAutoSyncedPeerServersOnDeleteAndDisappearanceWhileSignalConnected() async throws {
        _ = NSApplication.shared
        let suiteName = "com.sshmon.tests.nodemgmt.sync.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("sm-nodemgmt-sync-\(UUID().uuidString.prefix(8))", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let peerDirect = MeshNodeInfo(
            id: "node-remote-direct",
            name: "Linux Build Box",
            hostname: "build-01",
            osType: "linux",
            online: true,
            allowHostMetrics: true,
            allowHostPTY: true
        )
        let peerHostSSH = MeshNodeInfo(
            id: "node-remote-mas",
            name: "MAS Mac mini",
            hostname: "mini-mas.local",
            osType: "darwin",
            online: true,
            allowHostMetrics: true,
            allowHostPTY: false,
            allowHostSSH: true,
            hostSSHPort: 22,
            hostSSHUser: "ops"
        )
        let manualSubnetServer = ServerDefinition(
            name: "LAN Postgres",
            host: "192.168.10.42",
            port: 22,
            username: "postgres",
            authentication: .password,
            usesSSHConfig: false,
            peerNodeID: "node-remote-direct",
            isPeerSelfHost: false
        )

        let stub = NodeMgmtStubMeshIPCClient(
            status: MeshDaemonStatus(
                running: true,
                loggedIn: true,
                serverUrl: "https://api.sshmon.com",
                signalConnected: true,
                selfNodeId: "node-this-mac",
                peers: [
                    MeshPeerRuntimeStatus(node: peerDirect, linkType: .direct, rttMillis: 6),
                    MeshPeerRuntimeStatus(node: peerHostSSH, linkType: .relay, rttMillis: 19),
                ]
            )
        )
        let mesh = MeshDaemonController(
            isDemo: false,
            autoLaunchDaemon: false,
            customSocketPath: tempDir.appendingPathComponent("ctrl.sock").path,
            customStateDirectory: tempDir.appendingPathComponent("state", isDirectory: true),
            ipcClient: stub,
            defaults: defaults
        )
        let model = AppModel(
            isDemo: false,
            sharedDirectory: tempDir.appendingPathComponent("shared", isDirectory: true),
            autoLaunchMeshDaemon: false,
            customDefaults: defaults,
            customMeshController: mesh,
            initialServers: [manualSubnetServer]
        )
        defer { Task { await model.shutdown() } }

        await mesh.refreshStatusSilently()
        XCTAssertTrue(model.servers.contains { $0.peerNodeID == "node-remote-direct" && $0.isPeerSelfHost })
        XCTAssertTrue(model.servers.contains { $0.peerNodeID == "node-remote-mas" && $0.usesPeerHostSSH })
        XCTAssertTrue(model.servers.contains { $0.id == manualSubnetServer.id })

        // 1. Disconnected signal must NOT prematurely purge synced servers
        stub.setStatus(MeshDaemonStatus(
            running: true,
            loggedIn: true,
            serverUrl: "https://api.sshmon.com",
            signalConnected: false,
            selfNodeId: "node-this-mac",
            peers: []
        ))
        await mesh.refreshStatusSilently()
        XCTAssertTrue(model.servers.contains { $0.peerNodeID == "node-remote-direct" && $0.isPeerSelfHost })
        XCTAssertTrue(model.servers.contains { $0.peerNodeID == "node-remote-mas" && $0.usesPeerHostSSH })

        // Restore live connected peers
        stub.setStatus(MeshDaemonStatus(
            running: true,
            loggedIn: true,
            serverUrl: "https://api.sshmon.com",
            signalConnected: true,
            selfNodeId: "node-this-mac",
            peers: [
                MeshPeerRuntimeStatus(node: peerDirect, linkType: .direct, rttMillis: 6),
                MeshPeerRuntimeStatus(node: peerHostSSH, linkType: .relay, rttMillis: 19),
            ]
        ))
        await mesh.refreshStatusSilently()

        // 2. Explicit deletePeerNode immediately removes the auto-synced entry (and preserves manual subnet server)
        let deleted = await mesh.deletePeerNode(nodeID: "node-remote-direct")
        XCTAssertTrue(deleted)
        XCTAssertFalse(model.servers.contains { $0.peerNodeID == "node-remote-direct" && $0.isPeerSelfHost })
        XCTAssertTrue(model.servers.contains { $0.peerNodeID == "node-remote-mas" && $0.usesPeerHostSSH })
        XCTAssertTrue(model.servers.contains { $0.id == manualSubnetServer.id }, "Manual LAN subnet server must not be deleted")

        // 3. Peer disappearing from server peers while signalConnected == true removes stale HOST_SSH entry
        stub.setStatus(MeshDaemonStatus(
            running: true,
            loggedIn: true,
            serverUrl: "https://api.sshmon.com",
            signalConnected: true,
            selfNodeId: "node-this-mac",
            peers: []
        ))
        await mesh.refreshStatusSilently()
        XCTAssertFalse(model.servers.contains { $0.peerNodeID == "node-remote-mas" && $0.usesPeerHostSSH })
        XCTAssertTrue(model.servers.contains { $0.id == manualSubnetServer.id })
    }

    // MARK: - Self-Node Attach-PTY Guard

    @MainActor
    func testTerminalConnectionDriverBlocksSelfNodeAttachPTYWithoutSpawningNetd() async throws {
        _ = NSApplication.shared
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("sm-self-guard-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let sentinel = tempDir.appendingPathComponent("netd-was-spawned.flag")
        let mockNetd = tempDir.appendingPathComponent("sshmon-netd")
        let script = """
        #!/bin/sh
        touch "\(sentinel.path)"
        exit 0
        """
        try Data(script.utf8).write(to: mockNetd)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: mockNetd.path)

        let previousBackend = SSHInProcessCoreRegistry.shared.backend
        SSHInProcessCoreRegistry.shared.backend = nil
        defer { SSHInProcessCoreRegistry.shared.backend = previousBackend }

        let selfServer = ServerDefinition(
            name: "Self Mac",
            host: "peer.local",
            port: 22,
            username: "",
            authentication: .agent,
            usesSSHConfig: false,
            peerNodeID: "node-self-123",
            isPeerSelfHost: true
        )
        let session = SSHTerminalSession(
            server: selfServer,
            isDemo: false,
            presenter: AuthenticationPresenter(),
            netdURLProvider: { mockNetd },
            meshControlSocketProvider: { tempDir.appendingPathComponent("ctrl.sock").path },
            ensureMeshDaemonReady: { true },
            selfMeshNodeIDProvider: { "node-self-123" }
        )
        defer { session.stop() }

        session.start()
        for _ in 0..<60 where session.status == .connecting {
            try await Task.sleep(for: .milliseconds(20))
        }

        XCTAssertEqual(session.status, .failed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: sentinel.path), "sshmon-netd attach-pty must NEVER be spawned for selfNodeId")
        let lowerMessage = session.message.lowercased()
        XCTAssertTrue(
            (session.message.contains("本机节点") && session.message.contains("本地 PTY"))
                || session.message.contains("无需经远端组网隧道回环")
                || session.message.contains("本机自身")
                || lowerMessage.contains("local pty")
                || lowerMessage.contains("local machine"),
            "Unexpected self-node guard message: \(session.message)"
        )
        XCTAssertTrue(SSHTerminalSession.shouldAbortAutoReconnect(for: session.message))
        XCTAssertTrue(SSHTerminalSession.shouldAbortAutoReconnect(for: "无法通过组网隧道连接本机自身，请从其他设备连接本机。"))
        XCTAssertTrue(SSHTerminalSession.shouldAbortAutoReconnect(for: "unknown peer"))
    }

    // MARK: - Bilingual Catalog Coverage (macOS + iOS)

    func testMacOSAndIOSLocalizableCatalogsContainBilingualNodeManagementEntries() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // SSHMonAppTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // App
            .deletingLastPathComponent() // repo root

        func assertKeys(_ requiredKeys: [String], in relativePath: String) throws {
            let url = repoRoot.appendingPathComponent(relativePath)
            let data = try Data(contentsOf: url)
            let root = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            let strings = try XCTUnwrap(root["strings"] as? [String: [String: Any]])
            for key in requiredKeys {
                let entry = try XCTUnwrap(strings[key], "Missing key \(key) in \(relativePath)")
                let locs = try XCTUnwrap(entry["localizations"] as? [String: [String: Any]], "Missing localizations for \(key)")
                let en = ((locs["en"]?["stringUnit"] as? [String: Any])?["value"] as? String) ?? ""
                let zh = ((locs["zh-Hans"]?["stringUnit"] as? [String: Any])?["value"] as? String) ?? ""
                XCTAssertFalse(en.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, "Empty en for \(key) in \(relativePath)")
                XCTAssertFalse(zh.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, "Empty zh-Hans for \(key) in \(relativePath)")
            }
        }

        try assertKeys([
            "批准入网",
            "移除节点",
            "正在移除节点…",
            "确认移除此节点？",
            "已从账号中永久移除该节点。",
            "无法移除当前本机节点。",
            "当前组网引擎版本不支持移除节点。",
            "无法通过组网隧道连接本机自身，请从其他设备连接本机。",
        ], in: "App/macOS/Resources/Localizable.xcstrings")

        try assertKeys([
            "批准入网",
            "移除节点",
            "确认移除此节点？",
            "组网设备节点",
            "管理组网设备",
            "待审批设备",
            "已批准该设备接入组网。",
            "已从账号中永久移除该节点。",
            "无法移除当前本机节点。",
        ], in: "App/iOS/Resources/Localizable.xcstrings")
    }
}

// MARK: - Test Doubles

private final class NodeMgmtStubMeshIPCClient: MeshIPCClientProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private var currentStatus: MeshDaemonStatus
    private(set) var deletedNodeIDs: [String] = []
    private(set) var approvedCalls: [(nodeID: String, approved: Bool)] = []

    init(status: MeshDaemonStatus) {
        self.currentStatus = status
    }

    func setStatus(_ next: MeshDaemonStatus) {
        lock.withLock { currentStatus = next }
    }

    func status(timeout: TimeInterval) async throws -> MeshDaemonStatus { lock.withLock { currentStatus } }
    func login(serverURL: String, username: String, password: String, deviceName: String, timeout: TimeInterval) async throws -> MeshDaemonStatus { lock.withLock { currentStatus } }
    func register(serverURL: String, username: String, password: String, deviceName: String, timeout: TimeInterval) async throws -> MeshDaemonStatus { lock.withLock { currentStatus } }
    func logout(timeout: TimeInterval) async throws -> MeshDaemonStatus { lock.withLock { currentStatus } }
    func updateSelfPolicy(_ policy: MeshNodeSelfPolicy, timeout: TimeInterval) async throws -> MeshDaemonStatus { lock.withLock { currentStatus } }
    func createShare(_ createRequest: MeshCreateShareRequest, timeout: TimeInterval) async throws -> MeshShareCodeInfo {
        MeshShareCodeInfo(id: "s", code: "AT-0000-0000", shareUrl: "", nodeId: createRequest.nodeId)
    }
    func revokeShare(shareID: String, timeout: TimeInterval) async throws {}
    func revokeGrant(grantID: String, timeout: TimeInterval) async throws {}
    func redeemShare(serverURL: String, code: String, timeout: TimeInterval) async throws -> MeshShareGrantInfo {
        MeshShareGrantInfo(id: "g", code: code, nodeId: "n")
    }
    func pingPeer(nodeID: String, timeout: TimeInterval) async throws -> MeshPeerRuntimeStatus {
        MeshPeerRuntimeStatus(node: MeshNodeInfo(id: nodeID, name: "Peer", online: true), linkType: .direct, rttMillis: 5)
    }
    func refreshPeers(timeout: TimeInterval) async throws -> MeshDaemonStatus { lock.withLock { currentStatus } }
    func approveNode(nodeID: String, approved: Bool, timeout: TimeInterval) async throws -> MeshDaemonStatus {
        lock.withLock {
            approvedCalls.append((nodeID, approved))
            if let idx = currentStatus.peers.firstIndex(where: { $0.node.id == nodeID }) {
                currentStatus.peers[idx].node.pendingApproval = !approved
            }
            return currentStatus
        }
    }
    func deletePeerNode(nodeID: String, timeout: TimeInterval) async throws -> MeshDaemonStatus {
        lock.withLock {
            deletedNodeIDs.append(nodeID)
            currentStatus.peers.removeAll { $0.node.id == nodeID }
            return currentStatus
        }
    }
    func reportSnapshots(_ request: MeshSnapshotReportRequest, timeout: TimeInterval) async throws -> MeshSnapshotReportResponse {
        MeshSnapshotReportResponse(ok: true, nextIntervalSeconds: 15)
    }
    func createWatchToken(timeout: TimeInterval) async throws -> MeshWatchTokenResponse {
        MeshWatchTokenResponse(token: "t", createdAt: "2026-12-01T00:00:00Z")
    }
}

private final class NodeMgmtMockInProcessBackend: SSHInProcessCoreBackend, @unchecked Sendable {
    struct RecordedCall {
        var method: String
        var path: String
        var bodyNodeID: String?
        var bodyApproved: Bool?
    }

    private let lock = NSLock()
    private var _calls: [RecordedCall] = []
    var calls: [RecordedCall] { lock.withLock { _calls } }

    func initialize(stateDirectory: String) throws {}
    func meshCall(requestJSON: String) -> String {
        if let data = requestJSON.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            let method = obj["method"] as? String ?? ""
            let path = obj["path"] as? String ?? ""
            var nodeID: String?
            var approved: Bool?
            if let bodyStr = obj["body"] as? String,
               let bodyData = bodyStr.data(using: .utf8),
               let bodyObj = try? JSONSerialization.jsonObject(with: bodyData) as? [String: Any] {
                nodeID = bodyObj["nodeId"] as? String
                approved = bodyObj["approved"] as? Bool
            }
            lock.withLock {
                _calls.append(RecordedCall(method: method, path: path, bodyNodeID: nodeID, bodyApproved: approved))
            }
        }
        return #"{"ok":true,"statusCode":200,"body":{"running":true,"loggedIn":true,"signalConnected":true,"selfNodeId":"node-inproc-mac","peers":[]}}"#
    }
    func respondPrompt(promptID: String, approved: Bool) -> Bool { true }
    func startCollector(requestJSON: String) -> Int64 { 0 }
    func pollCollector(handle: Int64, timeoutMs: Int32) -> String { #"{}"# }
    func setCollectorDetail(handle: Int64, detailActive: Bool) -> Bool { true }
    func stopCollector(handle: Int64) {}
    func execScript(requestJSON: String) -> String { #"{"ok":true}"# }
    func openTerminal(requestJSON: String) -> Int64 { 0 }
    func readTerminal(handle: Int64, timeoutMs: Int32) -> InProcessTerminalReadEvent { .timeout }
    func writeTerminal(handle: Int64, data: [UInt8]) -> Int32 { 0 }
    func resizeTerminal(handle: Int64, cols: Int32, rows: Int32) -> Int32 { 0 }
    func closeTerminal(handle: Int64) {}
    func openSFTPFD(requestJSON: String) throws -> Int32 { -1 }
}
