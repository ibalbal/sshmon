import AppKit
import Darwin
import SwiftUI
import SwiftTerm
import XCTest
@testable import SSHMonApp
@testable import SSHMonCore
@testable import SSHMonSSHMac

final class MeshAppTests: XCTestCase {

    @MainActor
    func testDemoMeshControllerPopulatesDirectAndRelayPeers() async throws {
        _ = NSApplication.shared
        let model = AppModel(isDemo: true)
        defer { Task { await model.shutdown() } }

        let mesh = model.meshController
        XCTAssertTrue(mesh.status.running)
        XCTAssertTrue(mesh.status.loggedIn)
        XCTAssertTrue(mesh.status.signalConnected)
        XCTAssertEqual(mesh.status.peers.count, 2)

        let directPeer = try XCTUnwrap(mesh.status.peers.first { $0.linkType == .direct })
        let relayPeer = try XCTUnwrap(mesh.status.peers.first { $0.linkType == .relay })

        XCTAssertEqual(MeshDaemonController.linkBadgeText(for: directPeer), "🟢 P2P 直连 · 5ms")
        XCTAssertEqual(MeshDaemonController.linkBadgeText(for: relayPeer), "🟡 加密中继 · 29ms")
        XCTAssertEqual(mesh.onlinePeerCount, 2)
    }

    @MainActor
    func testAllowHostPTYRequiresDeviceOwnerAuthenticationBeforeUpdatingPolicy() async throws {
        let tempDir = URL(fileURLWithPath: "/tmp/sm-appmesh-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let sockPath = tempDir.appendingPathComponent("ctrl.sock").path

        let policyRecorder = PolicyStateRecorder()
        let ipcServer = AppMockUnixSocketPairServer { method, path, body in
            if method == "GET" && path == "/v1/status" {
                let st = MeshDaemonStatus(
                    running: true,
                    loggedIn: true,
                    serverUrl: "https://mesh.sshmon.app",
                    signalConnected: true,
                    selfNodeId: "node-local",
                    selfPolicy: policyRecorder.current
                )
                return try! MeshJSON.makeEncoder().encode(st)
            }
            if method == "PUT" && path == "/v1/self-policy" {
                let updated = try! MeshJSON.makeDecoder().decode(MeshNodeSelfPolicy.self, from: body)
                policyRecorder.record(updated)
                let st = MeshDaemonStatus(
                    running: true,
                    loggedIn: true,
                    serverUrl: "https://mesh.sshmon.app",
                    signalConnected: true,
                    selfNodeId: "node-local",
                    selfPolicy: updated
                )
                return try! MeshJSON.makeEncoder().encode(st)
            }
            return Data(#"{"ok":true}"#.utf8)
        }

        let authTracker = AuthPromptTracker(shouldApprove: false)
        let suiteName = "com.sshmon.tests.mesh.\(UUID().uuidString)"
        let testDefaults = UserDefaults(suiteName: suiteName)!
        defer { testDefaults.removePersistentDomain(forName: suiteName) }

        let customClient = MeshIPCClient(socketPath: sockPath, connectionProvider: { _ in try ipcServer.connectClientFD() })
        let controller = MeshDaemonController(
            isDemo: false,
            autoLaunchDaemon: false,
            customSocketPath: sockPath,
            customStateDirectory: tempDir.appendingPathComponent("state", isDirectory: true),
            ipcClient: customClient,
            defaults: testDefaults,
            ownerAuthenticator: { reason in
                authTracker.record(reason)
            }
        )
        defer { controller.shutdown() }

        await controller.refreshStatusSilently()
        XCTAssertFalse(controller.status.selfPolicy.allowHostPTY)

        // 1. Rejected Touch ID / password -> PUT /v1/self-policy must NOT be called
        var attemptPTY = controller.status.selfPolicy
        attemptPTY.allowHostPTY = true
        await controller.updateSelfPolicy(attemptPTY)

        XCTAssertEqual(authTracker.prompts.count, 1)
        XCTAssertTrue(authTracker.prompts[0].contains("开启本机直连终端授信"))
        XCTAssertEqual(policyRecorder.putCount, 0)
        XCTAssertFalse(controller.status.selfPolicy.allowHostPTY)

        // 2. Approved Touch ID / password -> PUT /v1/self-policy succeeds
        authTracker.setApproval(true)
        await controller.updateSelfPolicy(attemptPTY)

        XCTAssertEqual(authTracker.prompts.count, 2)
        XCTAssertEqual(policyRecorder.putCount, 1)
        XCTAssertTrue(controller.status.selfPolicy.allowHostPTY)

        // 3. Turning OFF allowHostPTY does not prompt Touch ID again
        attemptPTY.allowHostPTY = false
        await controller.updateSelfPolicy(attemptPTY)
        XCTAssertEqual(authTracker.prompts.count, 2)
        XCTAssertEqual(policyRecorder.putCount, 2)
        XCTAssertFalse(controller.status.selfPolicy.allowHostPTY)

        // 4. Enabling actAsConnector (Subnet Gateway) ALSO requires Touch ID / owner authentication!
        authTracker.setApproval(false)
        var attemptConnector = controller.status.selfPolicy
        attemptConnector.actAsConnector = true
        attemptConnector.subnetPolicy.mode = .lanAuto
        await controller.updateSelfPolicy(attemptConnector)
        XCTAssertEqual(authTracker.prompts.count, 3)
        XCTAssertFalse(controller.status.selfPolicy.actAsConnector)

        authTracker.setApproval(true)
        await controller.updateSelfPolicy(attemptConnector)
        XCTAssertEqual(authTracker.prompts.count, 4)
        XCTAssertTrue(controller.status.selfPolicy.actAsConnector)
    }

    @MainActor
    func testOneClickPeerSelfAndSubnetChannelAndDeepLinkAndArchiveRoundTrip() async throws {
        _ = NSApplication.shared
        let model = AppModel(isDemo: true)

        let peerNode = try XCTUnwrap(model.meshController.status.peers.first?.node)
        let initialCount = model.servers.count

        // 1-click add peer self host
        model.addOrSelectPeerSelfServer(peerNode)
        for _ in 0..<40 {
            if !model.isUpdatingServers && model.servers.count == initialCount + 1 { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(model.servers.count, initialCount + 1)
        let addedSelf = try XCTUnwrap(model.servers.first { $0.peerNodeID == peerNode.id && $0.isPeerSelfHost })
        XCTAssertEqual(addedSelf.host, "peer.local")
        XCTAssertNil(addedSelf.validationMessage)

        // Clicking again selects existing rather than duplicating
        model.addOrSelectPeerSelfServer(peerNode)
        XCTAssertEqual(model.servers.count, initialCount + 1)
        XCTAssertEqual(model.selectedID, addedSelf.id)

        // Preselect peer as subnet connector for adding internal server
        model.beginAddingServerViaPeer("peer-demo-relay")
        XCTAssertNil(model.selectedID)
        XCTAssertEqual(model.settingsRoute, .connection)
        XCTAssertEqual(model.pendingPeerNodeIDForNewServer, "peer-demo-relay")

        // Deep link sshmon://share/<code>?server=...
        let shareURL = try XCTUnwrap(URL(string: "sshmon://share/SM-7K9P-3M2W?server=https://mesh.sshmon.app"))
        let parsed = try XCTUnwrap(MeshShareLinkParser.parse(shareURL))
        model.handleMeshShareLink(parsed)
        XCTAssertEqual(model.settingsRoute, .mesh)
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertTrue(model.meshController.status.receivedGrants.contains { $0.code == "SM-7K9P-3M2W" })

        // Config Archive export/import preserves distinct peerNodeIDs at overlapping internal IPs
        let subnetA = ServerDefinition(
            name: "lan-a-db",
            host: "192.168.1.50",
            port: 22,
            username: "postgres",
            authentication: .password,
            usesSSHConfig: false,
            peerNodeID: "peer-a",
            isPeerSelfHost: false
        )
        let subnetB = ServerDefinition(
            name: "lan-b-db",
            host: "192.168.1.50",
            port: 22,
            username: "postgres",
            authentication: .password,
            usesSSHConfig: false,
            peerNodeID: "peer-b",
            isPeerSelfHost: false
        )
        let archive = SSHMonConfigurationArchive(
            jumpChannels: [],
            servers: [addedSelf, subnetA, subnetB],
            defaultPanelPreferences: model.defaultPanelPreferences,
            dockPreferences: model.dockPreferences
        )
        let archiveData = try archive.encoded()
        let freshModel = AppModel(isDemo: true)
        let imported = try freshModel.importConfigurationData(archiveData)
        XCTAssertEqual(imported.addedServers, 3)

        let secondImport = try freshModel.importConfigurationData(archiveData)
        XCTAssertEqual(secondImport.addedServers, 0)

        await model.shutdown()
        await freshModel.shutdown()
    }

    @MainActor
    func testPeerSelfDirectTerminalLaunchesNetdAttachPTYInSwiftTerm() async throws {
        _ = NSApplication.shared
        let tempDir = URL(fileURLWithPath: "/tmp/sm-pty-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let mockNetd = tempDir.appendingPathComponent("sshmon-netd")
        let script = """
        #!/bin/sh
        if [ "$1" != "attach-pty" ] || [ "$2" != "--control-socket" ] || [ "$4" != "--peer" ]; then
          printf 'BAD_ARGS:%s\\r\\n' "$*"
          exit 3
        fi
        printf 'MESH_DIRECT_PTY_READY:%s\\r\\n' "$5"
        IFS= read -r line
        printf 'PEER_ECHO:%s\\r\\n' "$line"
        """
        try Data(script.utf8).write(to: mockNetd)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: mockNetd.path)

        let peerServer = ServerDefinition(
            name: "Studio Mac",
            host: "peer.local",
            port: 22,
            username: "",
            authentication: .agent,
            usesSSHConfig: false,
            peerNodeID: "node-studio-99",
            isPeerSelfHost: true
        )
        let sockPath = tempDir.appendingPathComponent("control.sock").path
        let session = SSHTerminalSession(
            server: peerServer,
            isDemo: false,
            presenter: AuthenticationPresenter(),
            netdURLProvider: { mockNetd },
            meshControlSocketProvider: { sockPath },
            ensureMeshDaemonReady: { true }
        )
        defer { session.stop() }

        XCTAssertTrue(session.isPeerDirect)
        XCTAssertEqual(session.userLabel, "组网直连")

        session.start()
        for _ in 0..<80 {
            if session.status == .connected && terminalText(session.terminal).contains("MESH_DIRECT_PTY_READY:node-studio-99") {
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }

        XCTAssertEqual(session.status, .connected)
        XCTAssertEqual(session.statusText, "直连终端")
        XCTAssertTrue(terminalText(session.terminal).contains("MESH_DIRECT_PTY_READY:node-studio-99"))

        session.terminal.send(source: session.terminal, data: Array("hello-mesh\r".utf8)[...])
        for _ in 0..<80 {
            if terminalText(session.terminal).contains("PEER_ECHO:hello-mesh") {
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertTrue(terminalText(session.terminal).contains("PEER_ECHO:hello-mesh"))
    }

    @MainActor
    func testPeerSelfDirectSFTPSessionLaunchesNetdAttachSFTPAndBrowsesDirectory() async throws {
        let sftpCandidates = ["/usr/libexec/sftp-server", "/usr/lib/openssh/sftp-server", "/usr/lib/ssh/sftp-server"]
        guard let sftpServerPath = sftpCandidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            throw XCTSkip("Local sftp-server binary not present on this host")
        }

        let tempDir = URL(fileURLWithPath: "/tmp/sm-sftp-peer-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let remoteSandbox = tempDir.appendingPathComponent("remote-home", isDirectory: true)
        try FileManager.default.createDirectory(at: remoteSandbox, withIntermediateDirectories: true)
        try Data("hello-peer-sftp".utf8).write(to: remoteSandbox.appendingPathComponent("readme.txt"))

        let mockNetd = tempDir.appendingPathComponent("sshmon-netd")
        let script = """
        #!/bin/sh
        if [ "$1" != "attach-sftp" ] || [ "$2" != "--control-socket" ] || [ "$4" != "--peer" ] || [ "$5" != "node-studio-99" ]; then
          printf 'BAD_SFTP_ARGS:%s\\n' "$*" >&2
          exit 3
        fi
        cd "\(remoteSandbox.path)" || exit 4
        exec "\(sftpServerPath)"
        """
        try Data(script.utf8).write(to: mockNetd)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: mockNetd.path)

        let peerServer = ServerDefinition(
            name: "Studio Mac",
            host: "peer.local",
            port: 22,
            username: "",
            authentication: .agent,
            usesSSHConfig: false,
            peerNodeID: "node-studio-99",
            isPeerSelfHost: true
        )
        let sockPath = tempDir.appendingPathComponent("control.sock").path
        let sftpSession = SSHSFTPSession(
            server: peerServer,
            isDemo: false,
            presenter: AuthenticationPresenter(),
            netdURLProvider: { mockNetd },
            meshControlSocketProvider: { sockPath },
            ensureMeshDaemonReady: { true }
        )
        defer { sftpSession.stop() }

        XCTAssertTrue(sftpSession.isPeerDirect)
        sftpSession.activate()

        for _ in 0..<80 {
            if sftpSession.status == .connected && !sftpSession.isLoadingDirectory && !sftpSession.entries.isEmpty {
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }

        XCTAssertEqual(sftpSession.status, .connected)
        XCTAssertEqual(sftpSession.statusText, "直连 SFTP 已连接")
        XCTAssertTrue(sftpSession.entries.contains { $0.name == "readme.txt" })

        let created = await sftpSession.createFolder(named: "mesh-uploads")
        XCTAssertTrue(created)
        XCTAssertTrue(sftpSession.entries.contains { $0.name == "mesh-uploads" })

        // Verify stale local sshmon-netd returning HTTP 404 on /v1/bridge/sftp triggers automatic daemon upgrade & retry
        let upgradedMarker = tempDir.appendingPathComponent("daemon-upgraded.flag")
        let staleAwareNetd = tempDir.appendingPathComponent("sshmon-netd-upgrade")
        let upgradeScript = """
        #!/bin/sh
        if [ ! -f "\(upgradedMarker.path)" ]; then
          printf 'sshmon-netd attach-sftp: bridge failed (HTTP 404): 404 page not found\\n' >&2
          exit 1
        fi
        cd "\(remoteSandbox.path)" || exit 4
        exec "\(sftpServerPath)"
        """
        try Data(upgradeScript.utf8).write(to: staleAwareNetd)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: staleAwareNetd.path)

        var restartCalls = 0
        let recoverySession = SSHSFTPSession(
            server: peerServer,
            isDemo: false,
            presenter: AuthenticationPresenter(),
            netdURLProvider: { staleAwareNetd },
            meshControlSocketProvider: { sockPath },
            ensureMeshDaemonReady: { true },
            restartMeshDaemon: {
                restartCalls += 1
                try? Data("0.7.1".utf8).write(to: upgradedMarker)
                return true
            }
        )
        defer { recoverySession.stop() }

        recoverySession.activate()
        for _ in 0..<80 {
            if recoverySession.status == .connected && !recoverySession.isLoadingDirectory && !recoverySession.entries.isEmpty {
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(restartCalls, 1, "HTTP 404 from stale local sshmon-netd must auto-restart daemon once and retry")
        XCTAssertEqual(recoverySession.status, .connected)
        XCTAssertTrue(recoverySession.entries.contains { $0.name == "readme.txt" })
    }

    @MainActor
    func testSettingsViewRendersMeshCenterAndPeerRoutesCleanly() async throws {
        _ = NSApplication.shared
        let model = AppModel(isDemo: true)
        let rect = NSRect(x: 0, y: 0, width: 1040, height: 780)
        let window = NSWindow(contentRect: rect, styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }

        model.settingsRoute = .mesh
        let hosting = NSHostingView(rootView: SettingsView(model: model))
        hosting.frame = rect
        window.contentView = hosting
        hosting.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(hosting.fittingSize.width, 0)

        model.beginAddingServerViaPeer("peer-demo-direct")
        hosting.layoutSubtreeIfNeeded()

        await model.shutdown()
    }

    @MainActor
    func testNetdBinaryLookupAndIdleSleepConnectorToggle() throws {
        let tempDir = URL(fileURLWithPath: "/tmp/sm-netd-lookup-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let missing = tempDir.appendingPathComponent("missing/sshmon-netd")
        let fallbackExec = tempDir.appendingPathComponent(".build/mesh/sshmon-netd")
        try FileManager.default.createDirectory(at: fallbackExec.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: fallbackExec)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fallbackExec.path)

        XCTAssertEqual(SSHAppSupport.netdURL(candidates: [missing, fallbackExec]), fallbackExec)
        XCTAssertNil(SSHAppSupport.netdURL(candidates: [missing]))

        let mesh = MeshDaemonController(isDemo: true)
        XCTAssertTrue(mesh.sleepAssertionActive)
        mesh.setPreventSleepWhenConnector(false)
        XCTAssertFalse(mesh.sleepAssertionActive)
        mesh.setPreventSleepWhenConnector(true)
        XCTAssertTrue(mesh.sleepAssertionActive)
        mesh.shutdown()
    }

    @MainActor
    func testPlanAAdaptiveSyncLoopAdjustsInterval15sTo3sAndPersistsToggle() async throws {
        let suiteName = "com.sshmon.tests.planA.adaptive.\(UUID().uuidString)"
        let testDefaults = UserDefaults(suiteName: suiteName)!
        defer { testDefaults.removePersistentDomain(forName: suiteName) }

        let tempDir = URL(fileURLWithPath: "/tmp/sm-plana-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // Server returns: 15s (idle) -> 3s (active viewer) -> 1s (clamped to 2s) -> 120s (clamped to 60s)
        let mockIPC = MockSnapshotMeshIPCClient(
            statusToReturn: MeshDaemonStatus(
                running: true,
                loggedIn: true,
                serverUrl: "https://mesh.sshmon.app",
                signalConnected: true,
                selfNodeId: "node-mac-plan-a"
            ),
            scriptedIntervals: [15, 3, 1, 120]
        )
        let sleepRecorder = SleepIntervalRecorder()

        let controller = MeshDaemonController(
            isDemo: false,
            autoLaunchDaemon: false,
            customSocketPath: tempDir.appendingPathComponent("ctrl.sock").path,
            customStateDirectory: tempDir.appendingPathComponent("state", isDirectory: true),
            ipcClient: mockIPC,
            defaults: testDefaults,
            snapshotDebounceDuration: .milliseconds(20),
            syncSleepHandler: { seconds in
                sleepRecorder.record(seconds)
                try await Task.sleep(for: .milliseconds(25))
            }
        )
        defer { controller.shutdown() }

        // Default toggle state is true
        XCTAssertTrue(controller.cloudSnapshotSyncEnabled)

        let sampleHostID = UUID().uuidString
        controller.snapshotCollector = {
            [
                MeshScalarHostSnapshot(
                    hostID: sampleHostID,
                    name: "edge-api",
                    status: "connected",
                    sampledAt: 1_731_945_598_000,
                    cpuPercent: 31.2,
                    memoryPercent: 48.5
                )
            ]
        }

        // Bring status to loggedIn == true, which starts Plan A sync loop
        await controller.refreshStatusSilently()

        for _ in 0..<80 {
            if sleepRecorder.values.count >= 4 { break }
            try await Task.sleep(for: .milliseconds(20))
        }

        XCTAssertGreaterThanOrEqual(mockIPC.reports.count, 4)
        XCTAssertEqual(Array(sleepRecorder.values.prefix(4)), [15, 3, 2, 60])
        XCTAssertEqual(controller.syncedHostCount, 1)
        XCTAssertNotNil(controller.lastSnapshotSyncAt)
        XCTAssertEqual(controller.snapshotSyncError, "")
        XCTAssertEqual(mockIPC.reports.first?.sourceNodeId, "node-mac-plan-a")
        XCTAssertEqual(mockIPC.reports.first?.hosts.first?.hostID, sampleHostID)

        // Turning toggle OFF persists to UserDefaults("mesh.sync-snapshots.v1") and halts loop
        controller.cloudSnapshotSyncEnabled = false
        XCTAssertEqual(testDefaults.object(forKey: "mesh.sync-snapshots.v1") as? Bool, false)
        XCTAssertFalse(controller.isSnapshotSyncActive)
        let countAfterDisable = mockIPC.reports.count
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(mockIPC.reports.count, countAfterDisable)
    }

    @MainActor
    func testAppModelPrivacyRedactionAndImmediateDebouncedPushOnStateChange() async throws {
        _ = NSApplication.shared
        let suiteName = "com.sshmon.tests.planA.privacy.\(UUID().uuidString)"
        let testDefaults = UserDefaults(suiteName: suiteName)!
        defer { testDefaults.removePersistentDomain(forName: suiteName) }

        let tempDir = URL(fileURLWithPath: "/tmp/sm-privacy-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let sshServer = ServerDefinition(
            id: UUID(uuidString: "AAAAAAAA-1111-2222-3333-BBBBBBBBBBBB")!,
            name: "Prod Core DB",
            host: "198.51.100.77",
            port: 22022,
            username: "topsecret_ssh_user",
            authentication: .privateKey,
            privateKeyPath: "/Users/ops/.ssh/id_ed25519_ultra_secret",
            usesSSHConfig: false
        )
        let unnamedSSHServer = ServerDefinition(
            id: UUID(uuidString: "CCCCCCCC-1111-2222-3333-DDDDDDDDDDDD")!,
            name: "",
            host: "10.99.88.55",
            port: 22,
            username: "internal_admin",
            authentication: .password,
            usesSSHConfig: false
        )
        let peerSelfServer = ServerDefinition(
            id: UUID(uuidString: "EEEEEEEE-1111-2222-3333-FFFFFFFFFFFF")!,
            name: "Peer Mac Node",
            host: "peer.local",
            port: 22,
            username: "",
            authentication: .agent,
            usesSSHConfig: false,
            peerNodeID: "node-remote-peer",
            isPeerSelfHost: true
        )
        testDefaults.set(try JSONEncoder().encode([sshServer, unnamedSSHServer, peerSelfServer]), forKey: "servers.v1")
        testDefaults.set(false, forKey: "strip.visible.v1")

        let mockIPC = MockSnapshotMeshIPCClient(
            statusToReturn: MeshDaemonStatus(
                running: true,
                loggedIn: true,
                serverUrl: "https://mesh.sshmon.app",
                signalConnected: true,
                selfNodeId: "node-mac-main"
            ),
            scriptedIntervals: [15, 3, 3]
        )
        // Use real Task.sleep(for: .seconds(15)) (no custom syncSleepHandler!) to prove early wakeup on disconnect
        // Note: AppModel uses isDemo: true in unbundled xctest so UNUserNotificationCenter.current() is skipped,
        // while customMeshController uses isDemo: false to exercise the real Plan A sync loop end-to-end.
        let controller = MeshDaemonController(
            isDemo: false,
            autoLaunchDaemon: false,
            customSocketPath: tempDir.appendingPathComponent("ctrl.sock").path,
            customStateDirectory: tempDir.appendingPathComponent("state", isDirectory: true),
            ipcClient: mockIPC,
            defaults: testDefaults,
            snapshotDebounceDuration: .milliseconds(35)
        )
        let model = AppModel(
            isDemo: true,
            sharedDirectory: tempDir.appendingPathComponent("shared", isDirectory: true),
            autoLaunchMeshDaemon: false,
            customDefaults: testDefaults,
            customMeshController: controller,
            initialServers: [sshServer, unnamedSSHServer, peerSelfServer]
        )

        // Start logged-in session -> triggers initial disconnected snapshot report
        await controller.refreshStatusSilently()
        for _ in 0..<60 {
            if mockIPC.reports.count >= 1 { break }
            try await Task.sleep(for: .milliseconds(15))
        }
        XCTAssertGreaterThanOrEqual(mockIPC.reports.count, 1)

        // Feed live metrics containing sensitive container & process names into sshServer
        let sampledDate = Date(timeIntervalSince1970: 1_731_945_600.0)
        let state = try XCTUnwrap(model.states[sshServer.id])
        let richSnapshot = LinuxMetricsSnapshot(
            receivedAt: sampledDate,
            serverUptime: 86_400,
            sequence: 1,
            host: LinuxHostInfo(hostname: "internal-secret-hostname", operatingSystem: "Ubuntu 24.04", kernel: "6.8", coreCount: 16),
            cpu: LinuxCPUUsage(overallPercent: 44.5, perCore: [:], loadAverages: [1.2, 1.0, 0.8]),
            memory: LinuxMemoryUsage(totalBytes: 10_000, availableBytes: 3_500, usedBytes: 6_500, swapTotalBytes: 0, swapUsedBytes: 0, cachedBytes: 1_000),
            networks: [
                LinuxNetworkInterface(
                    name: "eth0",
                    receivedBytes: 100_000,
                    transmittedBytes: 50_000,
                    receiveBytesPerSecond: 1_250_000,
                    transmitBytesPerSecond: 320_000,
                    receiveErrors: 0,
                    transmitErrors: 0,
                    receiveDrops: 0,
                    transmitDrops: 0,
                    addresses: ["198.51.100.77"],
                    isVirtual: false
                )
            ],
            disks: [],
            volumes: [
                LinuxVolumeUsage(filesystem: "/dev/nvme0n1p1", mountPoint: "/", totalBytes: 1_000, usedBytes: 580, availableBytes: 420, capacityPercent: 58.0)
            ],
            temperatures: [
                LinuxTemperature(id: "cpu-0", device: "coretemp", label: "Package", celsius: 57.5, isCPUCandidate: true)
            ],
            processes: [
                LinuxProcessUsage(pid: 101, startTimeTicks: 1, name: "postgres --password=leaked_db_pass", cpuPercent: 12.0, residentBytes: 1024, state: "R")
            ],
            containers: [
                LinuxContainerUsage(id: "c1", name: "secret-billing-vault", state: "running", status: "Up", cpuPercent: 4.0, memoryBytes: 512, memoryLimitBytes: 1024, memoryPercent: 50.0)
            ],
            modules: [
                "cpu": LinuxModuleStatus(.available, sampledAt: sampledDate),
                "memory": LinuxModuleStatus(.available, sampledAt: sampledDate),
                "network": LinuxModuleStatus(.available, sampledAt: sampledDate),
                "volumes": LinuxModuleStatus(.available, sampledAt: sampledDate),
                "temperatures": LinuxModuleStatus(.available, sampledAt: sampledDate),
                "processes": LinuxModuleStatus(.available, sampledAt: sampledDate),
                "containers": LinuxModuleStatus(.available, sampledAt: sampledDate)
            ]
        )

        let countBeforeConnect = mockIPC.reports.count
        state.apply(richSnapshot)

        // Wait for immediate debounced push (must arrive in << 15s!)
        for _ in 0..<60 {
            if mockIPC.reports.count > countBeforeConnect { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertGreaterThan(mockIPC.reports.count, countBeforeConnect)
        XCTAssertEqual(controller.currentSnapshotSyncIntervalSeconds, 3)

        let connectedReport = try XCTUnwrap(mockIPC.reports.last)
        // Pure-SSH servers (2) are covered; peer-self node is skipped so netd isn't duplicated
        XCTAssertEqual(connectedReport.hosts.count, 2)
        let reportedProd = try XCTUnwrap(connectedReport.hosts.first { $0.hostID == sshServer.id.uuidString })
        XCTAssertEqual(reportedProd.name, "Prod Core DB")
        XCTAssertEqual(reportedProd.status, "connected")
        XCTAssertEqual(reportedProd.sampledAt, 1_731_945_600_000)
        XCTAssertEqual(try XCTUnwrap(reportedProd.cpuPercent), 44.5, accuracy: 0.01)
        XCTAssertEqual(try XCTUnwrap(reportedProd.memoryPercent), 65.0, accuracy: 0.01)
        XCTAssertEqual(try XCTUnwrap(reportedProd.diskPercent), 58.0, accuracy: 0.01)
        XCTAssertEqual(try XCTUnwrap(reportedProd.temperatureCelsius), 57.5, accuracy: 0.01)
        XCTAssertEqual(try XCTUnwrap(reportedProd.receiveBytesPerSecond), 1_250_000, accuracy: 0.1)
        XCTAssertEqual(try XCTUnwrap(reportedProd.sendBytesPerSecond), 320_000, accuracy: 0.1)

        // Blank-name SSH server must NOT fall back to exposing its IP address in `name`
        let reportedUnnamed = try XCTUnwrap(connectedReport.hosts.first { $0.hostID == unnamedSSHServer.id.uuidString })
        XCTAssertEqual(reportedUnnamed.name, "服务器 CCCCCC")

        // Strict wire-level privacy redaction check
        let wireJSON = String(decoding: try MeshJSON.makeEncoder().encode(connectedReport), as: UTF8.self)
        for secret in [
            "198.51.100.77",
            "22022",
            "topsecret_ssh_user",
            "id_ed25519_ultra_secret",
            "10.99.88.55",
            "internal_admin",
            "internal-secret-hostname",
            "leaked_db_pass",
            "secret-billing-vault"
        ] {
            XCTAssertFalse(wireJSON.contains(secret), "Wire payload MUST NOT leak \(secret)")
        }

        // Now trigger disconnect while loop is sleeping -> must push disconnected state immediately!
        let countBeforeDisconnect = mockIPC.reports.count
        state.invalidateConnection()
        for _ in 0..<60 {
            if mockIPC.reports.count > countBeforeDisconnect { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertGreaterThan(mockIPC.reports.count, countBeforeDisconnect)
        let disconnectedReport = try XCTUnwrap(mockIPC.reports.last)
        let afterDisconnect = try XCTUnwrap(disconnectedReport.hosts.first { $0.hostID == sshServer.id.uuidString })
        XCTAssertEqual(afterDisconnect.status, "disconnected")

        await model.shutdown()
    }

    @MainActor
    func testCrossDeviceSettingsPageRendersCloudSyncCardAndWatchBridgeStaysDisabled() async throws {
        _ = NSApplication.shared
        let model = AppModel(isDemo: true)
        defer { Task { await model.shutdown() } }

        // Legacy WatchBridgeServer never opens port 18765
        model.watchBridge.start()
        XCTAssertFalse(model.watchBridge.enabled)

        XCTAssertEqual(GlobalSettingsPage.watch.rawValue, "跨端与系统")
        XCTAssertEqual(GlobalSettingsPage.watch.pageTitle, "跨端协同与系统")

        let rect = NSRect(x: 0, y: 0, width: 1040, height: 780)
        let window = NSWindow(contentRect: rect, styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }

        model.showGlobalSettings(page: .watch)
        let hosting = NSHostingView(rootView: SettingsView(model: model))
        hosting.frame = rect
        window.contentView = hosting
        hosting.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(hosting.fittingSize.width, 0)

        // Also render logged-out state cleanly
        await model.meshController.logout()
        hosting.layoutSubtreeIfNeeded()
    }

    @MainActor
    private func terminalText(_ terminal: TerminalView) -> String {
        String(decoding: terminal.getTerminal().getBufferAsData(), as: UTF8.self)
    }
}

private final class PolicyStateRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var policy = MeshNodeSelfPolicy(allowHostMetrics: true, allowHostPTY: false, actAsConnector: false)
    private var puts = 0

    var current: MeshNodeSelfPolicy {
        lock.lock(); defer { lock.unlock() }
        return policy
    }

    var putCount: Int {
        lock.lock(); defer { lock.unlock() }
        return puts
    }

    func record(_ next: MeshNodeSelfPolicy) {
        lock.lock()
        policy = next
        puts += 1
        lock.unlock()
    }
}

private final class AuthPromptTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var approve: Bool
    private(set) var prompts: [String] = []

    init(shouldApprove: Bool) {
        self.approve = shouldApprove
    }

    func setApproval(_ value: Bool) {
        lock.lock(); approve = value; lock.unlock()
    }

    func record(_ reason: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        prompts.append(reason)
        return approve
    }
}

private final class AppMockUnixSocketPairServer: @unchecked Sendable {
    private let handler: @Sendable (String, String, Data) -> Data

    init(handler: @escaping @Sendable (String, String, Data) -> Data) {
        self.handler = handler
    }

    func connectClientFD() throws -> Int32 {
        var pair: [Int32] = [-1, -1]
        guard Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else {
            throw MeshIPCError.daemonUnavailable
        }
        let clientFD = pair[0]
        let serverFD = pair[1]
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            self.serve(serverFD)
            Darwin.close(serverFD)
        }
        return clientFD
    }

    private func serve(_ fd: Int32) {
        var yes: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
        var raw = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        let sep = Data("\r\n\r\n".utf8)
        var expected: Int?

        while true {
            let n = buf.withUnsafeMutableBytes { Darwin.recv(fd, $0.baseAddress!, $0.count, 0) }
            if n <= 0 { break }
            raw.append(contentsOf: buf[0..<n])
            if expected == nil, let range = raw.range(of: sep) {
                let headerStr = String(decoding: raw[..<range.lowerBound], as: UTF8.self)
                var cl = 0
                for line in headerStr.components(separatedBy: "\r\n") where line.lowercased().hasPrefix("content-length:") {
                    cl = Int(line.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)) ?? 0
                }
                expected = range.upperBound + cl
            }
            if let expected, raw.count >= expected { break }
        }
        guard let range = raw.range(of: sep) else { return }
        let firstLine = String(decoding: raw[..<range.lowerBound], as: UTF8.self).components(separatedBy: "\r\n").first ?? ""
        let parts = firstLine.split(separator: " ")
        guard parts.count >= 2 else { return }
        let payload = handler(String(parts[0]), String(parts[1]), Data(raw[range.upperBound...]))
        let header = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(payload.count)\r\nConnection: close\r\n\r\n"
        let out = Data(header.utf8) + payload
        _ = out.withUnsafeBytes { Darwin.send(fd, ptr_base($0), $0.count, 0) }
    }

    private func ptr_base(_ raw: UnsafeRawBufferPointer) -> UnsafeRawPointer {
        raw.baseAddress!
    }
}

private final class SleepIntervalRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [Int] = []

    var values: [Int] {
        lock.lock(); defer { lock.unlock() }
        return recorded
    }

    func record(_ seconds: Int) {
        lock.lock()
        recorded.append(seconds)
        lock.unlock()
    }
}

private final class MockSnapshotMeshIPCClient: MeshIPCClientProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private var currentStatus: MeshDaemonStatus
    private var intervals: [Int]
    private var storedReports: [MeshSnapshotReportRequest] = []

    init(statusToReturn: MeshDaemonStatus, scriptedIntervals: [Int]) {
        self.currentStatus = statusToReturn
        self.intervals = scriptedIntervals
    }

    var reports: [MeshSnapshotReportRequest] {
        lock.withLock { storedReports }
    }

    func status(timeout: TimeInterval) async throws -> MeshDaemonStatus {
        lock.withLock { currentStatus }
    }

    func login(serverURL: String, username: String, password: String, deviceName: String, timeout: TimeInterval) async throws -> MeshDaemonStatus {
        lock.withLock {
            currentStatus.loggedIn = true
            currentStatus.serverUrl = serverURL
            return currentStatus
        }
    }

    func register(serverURL: String, username: String, password: String, deviceName: String, timeout: TimeInterval) async throws -> MeshDaemonStatus {
        try await login(serverURL: serverURL, username: username, password: password, deviceName: deviceName, timeout: timeout)
    }

    func logout(timeout: TimeInterval) async throws -> MeshDaemonStatus {
        lock.withLock {
            currentStatus.loggedIn = false
            return currentStatus
        }
    }

    func updateSelfPolicy(_ policy: MeshNodeSelfPolicy, timeout: TimeInterval) async throws -> MeshDaemonStatus {
        lock.withLock {
            currentStatus.selfPolicy = policy
            return currentStatus
        }
    }

    func createShare(_ createRequest: MeshCreateShareRequest, timeout: TimeInterval) async throws -> MeshShareCodeInfo {
        MeshShareCodeInfo(id: "s1", code: "SM-TEST-0001", shareUrl: "sshmon://share/SM-TEST-0001", nodeId: createRequest.nodeId)
    }

    func revokeShare(shareID: String, timeout: TimeInterval) async throws {}
    func revokeGrant(grantID: String, timeout: TimeInterval) async throws {}

    func redeemShare(serverURL: String, code: String, timeout: TimeInterval) async throws -> MeshShareGrantInfo {
        MeshShareGrantInfo(id: "g1", code: code, nodeId: "node-shared")
    }

    func pingPeer(nodeID: String, timeout: TimeInterval) async throws -> MeshPeerRuntimeStatus {
        MeshPeerRuntimeStatus(node: MeshNodeInfo(id: nodeID, name: "Peer", online: true), linkType: .direct, rttMillis: 5)
    }

    func refreshPeers(timeout: TimeInterval) async throws -> MeshDaemonStatus {
        lock.withLock { currentStatus }
    }

    func reportSnapshots(_ request: MeshSnapshotReportRequest, timeout: TimeInterval) async throws -> MeshSnapshotReportResponse {
        let next = lock.withLock {
            storedReports.append(request)
            return intervals.isEmpty ? 15 : intervals.removeFirst()
        }
        return MeshSnapshotReportResponse(ok: true, nextIntervalSeconds: next)
    }

    func createWatchToken(timeout: TimeInterval) async throws -> MeshWatchTokenResponse {
        MeshWatchTokenResponse(
            token: "smw_fedcba9876543210fedcba9876543210fedcba9876543210",
            createdAt: "2026-11-18T15:55:57Z"
        )
    }
}
