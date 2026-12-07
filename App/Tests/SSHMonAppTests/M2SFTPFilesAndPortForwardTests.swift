import Darwin
import Foundation
import XCTest
@testable import SSHMonApp
@testable import SSHMonCore
@testable import SSHMonSSHMac

final class M2SFTPFilesAndPortForwardTests: XCTestCase {
    private final class ForwardStubMeshIPCClient: MeshIPCClientProtocol, @unchecked Sendable {
        let lock = NSLock()
        var receivedRequests: [MeshStartLocalForwardRequest] = []
        var receivedStopRequests: [MeshStopLocalForwardRequest] = []
        var nextResponse: MeshLocalForwardsResponse?
        var nextError: Error?

        func status(timeout: TimeInterval) async throws -> MeshDaemonStatus {
            MeshDaemonStatus(running: true, loggedIn: true, serverUrl: "https://mesh.example", signalConnected: true, selfNodeId: "self-1")
        }
        func login(serverURL: String, username: String, password: String, deviceName: String, timeout: TimeInterval) async throws -> MeshDaemonStatus { try await status(timeout: timeout) }
        func register(serverURL: String, username: String, password: String, deviceName: String, timeout: TimeInterval) async throws -> MeshDaemonStatus { try await status(timeout: timeout) }
        func logout(timeout: TimeInterval) async throws -> MeshDaemonStatus { try await status(timeout: timeout) }
        func updateSelfPolicy(_ policy: MeshNodeSelfPolicy, timeout: TimeInterval) async throws -> MeshDaemonStatus { try await status(timeout: timeout) }
        func createShare(_ createRequest: MeshCreateShareRequest, timeout: TimeInterval) async throws -> MeshShareCodeInfo {
            MeshShareCodeInfo(id: "s", code: "AT-0000-0000", shareUrl: "airtty://share/AT-0000-0000", nodeId: createRequest.nodeId)
        }
        func revokeShare(shareID: String, timeout: TimeInterval) async throws {}
        func revokeGrant(grantID: String, timeout: TimeInterval) async throws {}
        func redeemShare(serverURL: String, code: String, timeout: TimeInterval) async throws -> MeshShareGrantInfo {
            MeshShareGrantInfo(id: "g", code: code, nodeId: "node-g")
        }
        func pingPeer(nodeID: String, timeout: TimeInterval) async throws -> MeshPeerRuntimeStatus {
            MeshPeerRuntimeStatus(node: MeshNodeInfo(id: nodeID, name: "Peer", online: true), linkType: .direct, rttMillis: 5)
        }
        func refreshPeers(timeout: TimeInterval) async throws -> MeshDaemonStatus { try await status(timeout: timeout) }
        func reportSnapshots(_ request: MeshSnapshotReportRequest, timeout: TimeInterval) async throws -> MeshSnapshotReportResponse {
            MeshSnapshotReportResponse(ok: true, nextIntervalSeconds: 15)
        }
        func createWatchToken(timeout: TimeInterval) async throws -> MeshWatchTokenResponse {
            MeshWatchTokenResponse(token: "t", createdAt: "2026-12-07T00:00:00Z")
        }
        func startLocalForward(_ request: MeshStartLocalForwardRequest, timeout: TimeInterval) async throws -> MeshLocalForwardsResponse {
            lock.withLock { receivedRequests.append(request) }
            if let err = lock.withLock({ nextError }) {
                throw err
            }
            if let resp = lock.withLock({ nextResponse }) {
                return resp
            }
            return MeshLocalForwardsResponse(ok: false, forward: nil, forwards: [])
        }
        func stopLocalForward(_ request: MeshStopLocalForwardRequest, timeout: TimeInterval) async throws -> [MeshLocalForwardStatus] {
            lock.withLock { receivedStopRequests.append(request) }
            return []
        }
    }

    @MainActor
    func testExternalEditDefaultStagingRootLivesInsideTemporaryDirectoryWith0700AndRejectsSymlink() throws {
        let sessionID = UUID()
        let manager = SFTPExternalEditManager(sessionID: sessionID)
        let tempRoot = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().path
        let resolvedRoot = manager.rootBaseDirectoryURL.resolvingSymlinksInPath().path

        XCTAssertEqual(manager.rootBaseDirectoryURL.lastPathComponent, "airtty-edit-\(getuid())")
        XCTAssertFalse(manager.rootBaseDirectoryURL.path.hasPrefix("/tmp/sm-edit-"))
        XCTAssertTrue(
            LocalWorkspaceFileProvider.isPath(resolvedRoot, insideCanonicalRoot: tempRoot),
            "Staging root \(resolvedRoot) must remain inside temporaryDirectory \(tempRoot)"
        )

        let prepared = try manager.prepareSessionStagingDirectory()
        defer { manager.stopAll() }
        var st = Darwin.stat()
        XCTAssertEqual(Darwin.lstat(manager.rootBaseDirectoryURL.path, &st), 0)
        XCTAssertEqual(st.st_mode & S_IFMT, S_IFDIR)
        XCTAssertEqual(st.st_mode & 0o777, 0o700)
        XCTAssertEqual(Darwin.lstat(prepared.path, &st), 0)
        XCTAssertEqual(st.st_mode & 0o777, 0o700)

        // Verify symlink planted at staging root is rejected.
        let sandbox = FileManager.default.temporaryDirectory
            .appendingPathComponent("airtty-symlink-stage-\(UUID().uuidString)", isDirectory: true)
        let decoy = sandbox.appendingPathComponent("decoy", isDirectory: true)
        try FileManager.default.createDirectory(at: decoy, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: sandbox) }

        let symlinkRoot = SFTPExternalEditManager.defaultRootBaseDirectoryURL(temporaryDirectory: sandbox)
        try FileManager.default.createSymbolicLink(at: symlinkRoot, withDestinationURL: decoy)
        let attackerManager = SFTPExternalEditManager(sessionID: UUID(), rootBaseDirectoryURL: symlinkRoot)
        XCTAssertThrowsError(try attackerManager.prepareSessionStagingDirectory())
    }

    func testOrphanSweeperCleansDeadAirttyEditStagingDirectories() throws {
        let sandbox = FileManager.default.temporaryDirectory
            .appendingPathComponent("airtty-sweep-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: sandbox, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: sandbox) }

        let editParent = sandbox.appendingPathComponent("airtty-edit-\(getuid())", isDirectory: true)
        let deadSession = try SFTPSecureStaging.ensureSecureDirectoryChain(root: editParent, components: [UUID().uuidString])
        SSHOrphanSweeper.writeOwnerRecord(in: deadSession, appPID: 999_999)
        let liveSession = try SFTPSecureStaging.ensureSecureDirectoryChain(root: editParent, components: [UUID().uuidString])
        SSHOrphanSweeper.writeOwnerRecord(in: liveSession, appPID: getpid())

        SSHOrphanSweeper.sweepStagingDirectories(in: sandbox, currentPID: getpid())
        XCTAssertFalse(FileManager.default.fileExists(atPath: deadSession.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: liveSession.path))

        // Verify additionalStagingRoots sweeps extra roots only when explicitly requested (MAS hygiene).
        let extraRoot = sandbox.appendingPathComponent("extra-legacy", isDirectory: true)
        try FileManager.default.createDirectory(at: extraRoot, withIntermediateDirectories: true)
        let extraParent = extraRoot.appendingPathComponent("sm-edit-\(getuid())", isDirectory: true)
        let extraDead = try SFTPSecureStaging.ensureSecureDirectoryChain(root: extraParent, components: [UUID().uuidString])
        SSHOrphanSweeper.writeOwnerRecord(in: extraDead, appPID: 999_999)
        let isolatedTemp = sandbox.appendingPathComponent("isolated-temp", isDirectory: true)
        try FileManager.default.createDirectory(at: isolatedTemp, withIntermediateDirectories: true)
        SSHOrphanSweeper.sweep(in: isolatedTemp, currentPID: getpid())
        XCTAssertTrue(FileManager.default.fileExists(atPath: extraDead.path), "Extra root must not be swept unless passed")
        SSHOrphanSweeper.sweep(in: isolatedTemp, currentPID: getpid(), additionalStagingRoots: [extraRoot])
        XCTAssertFalse(FileManager.default.fileExists(atPath: extraDead.path))
    }

    @MainActor
    func testSFTPSessionsKeyedByWorkspaceWhilePreservingHostSingletonForwarding() async throws {
        let model = AppModel(isDemo: true)
        let hostID = try XCTUnwrap(model.servers.first?.id)
        let wsA = UUID()
        let wsB = UUID()

        let defaultSession = try XCTUnwrap(model.sftpSession(for: hostID))
        XCTAssertTrue(defaultSession === model.sftpSession(for: .host(hostID)))
        XCTAssertEqual(defaultSession.sessionKey, .host(hostID))

        let sessionA = try XCTUnwrap(
            model.sftpSession(for: hostID, workspaceID: wsA, rootAnchorPath: "/home/deploy/app", isLockedToRoot: true)
        )
        let sessionB = try XCTUnwrap(
            model.sftpSession(for: hostID, workspaceID: wsB, rootAnchorPath: "/var/log", isLockedToRoot: false)
        )
        XCTAssertFalse(sessionA === defaultSession)
        XCTAssertFalse(sessionA === sessionB)
        XCTAssertEqual(model.existingSFTPSessions(forHost: hostID).count, 3)

        // Independent paths & root-lock enforcement
        sessionA.activate()
        sessionA.navigate(to: "/home/deploy/app")
        XCTAssertEqual(sessionA.currentPath, "/home/deploy/app")
        XCTAssertFalse(sessionA.canGoUp, "Locked workspace session cannot go above its rootAnchorPath")
        sessionA.navigate(to: "/etc")
        XCTAssertEqual(sessionA.currentPath, "/home/deploy/app", "Locked workspace session must block navigation outside rootAnchorPath")

        sessionB.activate()
        sessionB.navigate(to: "/var/log")
        XCTAssertEqual(sessionB.currentPath, "/var/log")
        XCTAssertTrue(sessionB.canGoUp)

        XCTAssertEqual(sessionA.initialDirectoryCandidate(explicit: nil, detectedHome: "/home/deploy"), "/home/deploy/app")
        XCTAssertEqual(sessionA.initialDirectoryCandidate(explicit: "/etc", detectedHome: "/home/deploy"), "/home/deploy/app")

        // Per-tab `.workspace(hostID:, workspaceID:, sessionID:)` is cleaned up when tab is removed.
        let tab = try XCTUnwrap(model.createAdditionalTerminalSession(for: hostID))
        let tabKey = SFTPSessionKey.workspace(hostID: hostID, workspaceID: wsA, sessionID: tab.id)
        _ = try XCTUnwrap(model.sftpSession(for: tabKey))
        XCTAssertNotNil(model.existingSFTPSession(for: tabKey))
        model.removeIdleDuplicateSessionIfUnused(tab.id)
        XCTAssertNil(model.existingSFTPSession(for: tabKey), "Closing a terminal tab must release its scoped SFTP session")

        // Discarding one workspace leaves sibling & host default alive.
        model.discardSFTPSession(for: .workspace(hostID: hostID, workspaceID: wsA))
        XCTAssertNil(model.existingSFTPSession(for: hostID, workspaceID: wsA))
        XCTAssertNotNil(model.existingSFTPSession(for: hostID, workspaceID: wsB))
        XCTAssertNotNil(model.existingSFTPSession(for: hostID))

        // Discarding host removes all remaining SFTP sessions for that host.
        model.discardTerminal(for: hostID)
        XCTAssertTrue(model.existingSFTPSessions(forHost: hostID).isEmpty)
        await model.shutdown()
    }

    @MainActor
    func testStartMeshDirectPortForwardRoutesViaActiveDaemonIPCAndHandlesErrors() async throws {
        let stub = ForwardStubMeshIPCClient()
        let fwd = MeshLocalForwardStatus(
            id: "fwd-1",
            peerNodeId: "node-worker-1",
            localPort: 41_234,
            remotePort: 8_080,
            bindAddr: "127.0.0.1:41234",
            localUrl: "http://127.0.0.1:41234",
            activeConnections: 0,
            linkType: .direct
        )
        stub.nextResponse = MeshLocalForwardsResponse(ok: true, forward: fwd, forwards: [fwd])

        let suiteName = "airtty.test.directfwd.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let mesh = MeshDaemonController(
            isDemo: false,
            autoLaunchDaemon: false,
            ipcClient: stub,
            defaults: defaults
        )
        let model = AppModel(
            isDemo: false,
            autoLaunchMeshDaemon: false,
            customDefaults: defaults,
            customMeshController: mesh,
            initialServers: []
        )

        // 1. Routes through active IPC client (detached airtty-netd path) without requiring InProcessSSHClient.
        let localPort = try await model.startMeshDirectPortForward(peerNodeID: "node-worker-1", remotePort: 8_080)
        XCTAssertEqual(localPort, 41_234)
        XCTAssertEqual(
            stub.lock.withLock { stub.receivedRequests },
            [MeshStartLocalForwardRequest(peerNodeId: "node-worker-1", remotePort: 8_080, localPort: 0)]
        )
        XCTAssertEqual(mesh.status.localForwards, [fwd])

        // 2. Rejects invalid peer / port before calling IPC.
        do {
            _ = try await model.startMeshDirectPortForward(peerNodeID: "  ", remotePort: 8_080)
            XCTFail("Expected invalidConfiguration for empty peerNodeID")
        } catch SSHError.invalidConfiguration {}
        do {
            _ = try await model.startMeshDirectPortForward(peerNodeID: "node-worker-1", remotePort: 0)
            XCTFail("Expected invalidConfiguration for port 0")
        } catch SSHError.invalidConfiguration {}
        XCTAssertEqual(stub.lock.withLock { stub.receivedRequests.count }, 1)

        // 3. Clean error when IPC returns ok: false / invalid port or daemonUnavailable.
        stub.nextResponse = MeshLocalForwardsResponse(ok: false, forward: nil, forwards: [])
        do {
            _ = try await model.startMeshDirectPortForward(peerNodeID: "node-worker-1", remotePort: 9_000)
            XCTFail("Expected failure when ok == false")
        } catch SSHError.invalidConfiguration {}

        stub.nextError = MeshIPCError.daemonUnavailable
        do {
            _ = try await model.startMeshDirectPortForward(peerNodeID: "node-worker-1", remotePort: 9_000)
            XCTFail("Expected failure when daemonUnavailable")
        } catch SSHError.invalidConfiguration {}

        // 4. End-to-end establish + reuse + cleanup for isPeerSelfHost tracks & stops ephemeral Mesh forward,
        //    and surfaces errors instead of falling through to SSH peer.local:22!
        let peerServer = ServerDefinition(
            id: UUID(),
            name: "peer-worker",
            host: "peer.local",
            port: 22,
            username: "",
            peerNodeID: "node-worker-1",
            isPeerSelfHost: true
        )
        let peerModel = AppModel(
            isDemo: false,
            autoLaunchMeshDaemon: false,
            customDefaults: defaults,
            customMeshController: mesh,
            initialServers: [peerServer]
        )
        let ownerTabID = UUID()
        stub.lock.withLock {
            stub.nextError = nil
            stub.nextResponse = MeshLocalForwardsResponse(ok: true, forward: fwd, forwards: [fwd])
            stub.receivedRequests.removeAll()
            stub.receivedStopRequests.removeAll()
        }
        let firstPort = try await peerModel.establishEphemeralLocalPortForward(
            for: peerServer.id,
            ownerSessionID: ownerTabID,
            remotePort: 8_080
        )
        XCTAssertEqual(firstPort, 41_234)
        let reusedPort = try await peerModel.establishEphemeralLocalPortForward(
            for: peerServer.id,
            ownerSessionID: ownerTabID,
            remotePort: 8_080
        )
        XCTAssertEqual(reusedPort, 41_234)
        XCTAssertEqual(stub.lock.withLock { stub.receivedRequests.count }, 1, "Tracked ephemeral Mesh forward should be reused")

        peerModel.cleanupEphemeralLocalPortForwards(for: peerServer.id, ownerSessionID: ownerTabID)
        let deadline = Date().addingTimeInterval(2.0)
        while stub.lock.withLock({ stub.receivedStopRequests.isEmpty }) && Date() < deadline {
            try await Task.sleep(for: .milliseconds(15))
        }
        XCTAssertEqual(
            stub.lock.withLock { stub.receivedStopRequests },
            [MeshStopLocalForwardRequest(id: "fwd-1", localPort: 41_234)]
        )

        stub.lock.withLock { stub.nextError = MeshIPCError.daemonUnavailable }
        do {
            _ = try await peerModel.establishEphemeralLocalPortForward(
                for: peerServer.id,
                ownerSessionID: ownerTabID,
                remotePort: 9_999
            )
            XCTFail("Expected SSHError.invalidConfiguration instead of falling through to SSH peer.local:22")
        } catch SSHError.invalidConfiguration {}

        await peerModel.shutdown()
        await model.shutdown()
    }
}
