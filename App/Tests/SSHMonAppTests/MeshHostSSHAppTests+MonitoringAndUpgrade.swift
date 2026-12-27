import SSHMonTestSupport
import SSHMonShared
import AppKit
import Foundation
import XCTest
@testable import SSHMonApp
@testable import SSHMonCore
@testable import SSHMonSSHMac

extension MeshHostSSHAppTests {

    // MARK: - HOST_SSH engine and route intent must reach netd unchanged

    @MainActor
    func testHostSSHServerPreservesExplicitEngineAndUsesSSHForAllBusinesses() async throws {
        _ = NSApplication.shared

        let directPeerServer = ServerDefinition(
            name: "Direct Mac",
            host: "peer.local",
            port: 22,
            username: "",
            authentication: .agent,
            usesSSHConfig: false,
            peerNodeID: "node-direct-01",
            isPeerSelfHost: true
        )
        let hostSSHServer = ServerDefinition(
            name: "MAS Remote Mac",
            host: ServerDefinition.hostSSHPlaceholderHost,
            port: 2222,
            username: "alice",
            authentication: .password,
            usesSSHConfig: false,
            peerNodeID: "node-mas-mac-42",
            isPeerSelfHost: false,
            enginePreference: .sshcore,
            peerRouteMode: .hostSSH
        )
        let hostSSHMissingUserServer = ServerDefinition(
            name: "MAS No-User Mac",
            host: ServerDefinition.hostSSHPlaceholderHost,
            port: 22,
            username: "",
            authentication: .password,
            usesSSHConfig: false,
            peerNodeID: "node-mas-mac-43",
            isPeerSelfHost: false,
            enginePreference: .sshcore,
            peerRouteMode: .hostSSH
        )
        let subnetPeerServer = ServerDefinition(
            name: "LAN Linux via Connector",
            host: "192.168.10.50",
            port: 22,
            username: "ubuntu",
            authentication: .password,
            usesSSHConfig: false,
            peerNodeID: "node-connector-01",
            isPeerSelfHost: false,
            enginePreference: .sshcore,
            peerRouteMode: .subnet
        )
        let plainSSHServer = ServerDefinition(
            name: "Plain Linux",
            host: "10.0.0.10",
            port: 22,
            username: "root",
            authentication: .password,
            usesSSHConfig: false
        )

        // 1. Monitoring routing predicate & validation rules
        XCTAssertTrue(ConnectionController.usesPeerMetricsMonitoring(for: directPeerServer))
        XCTAssertFalse(ConnectionController.usesPeerMetricsMonitoring(for: hostSSHServer))
        XCTAssertFalse(ConnectionController.usesPeerMetricsMonitoring(for: hostSSHMissingUserServer))
        XCTAssertFalse(ConnectionController.usesPeerMetricsMonitoring(for: subnetPeerServer))
        XCTAssertFalse(ConnectionController.usesPeerMetricsMonitoring(for: plainSSHServer))
        XCTAssertNotNil(ConnectionController.monitoringValidationMessage(for: hostSSHMissingUserServer))
        XCTAssertNotNil(hostSSHMissingUserServer.validationMessage,
                        "SSH terminal/SFTP validation still requires a username for HOST_SSH")

        let hostSSHRoute = AirTTYRoute(
            kind: .meshDirect, engine: .sshcore, rttMs: 7, peerService: .hostSSH, observedAt: Date()
        )
        let connectionService = FakeConnectionService(defaultRoute: hostSSHRoute)
        var monitorHandles = connectionService.openedMonitorHandles.makeAsyncIterator()
        let (snapshots, mailbox) = AsyncStream<LinuxMetricsSnapshot>.makeStream()
        var samples = snapshots.makeAsyncIterator()
        let hostState = HostState(server: hostSSHServer, isDemo: false, defaults: .init())
        hostState.useSavedCredentials = false
        hostState.snapshotDidChange = { _, snapshot in mailbox.yield(snapshot) }
        let controller = ConnectionController(model: hostState, service: connectionService)
        controller.connect()
        let openedHandle = await monitorHandles.next()
        let handle = try XCTUnwrap(openedHandle)
        XCTAssertNil(hostState.liveRTTMillis)
        await connectionService.emitRouteUpdate(hostSSHRoute, forSession: handle.sessionID)
        try await waitForAirTTYTerminalState("monitor session route") { hostState.monitorSession?.route == hostSSHRoute }
        handle.emitLine("SM2\t" + #"{"kind":"basic","sequence":0,"uptime":120.5,"bootID":"macos-peer-boot","hostname":"studio-mas","operatingSystem":"macOS 15.7","coreCount":12,"cpuPercent":24.5,"memory":["MemTotal: 16777216 kB","MemAvailable: 8388608 kB"]}"#)
        let firstSample = await samples.next()

        XCTAssertTrue(hostState.isMonitoring, hostState.diagnostic)
        XCTAssertEqual(hostState.connectionMessage, "监控中")
        XCTAssertEqual(hostState.liveRTTMillis, 7)
        XCTAssertEqual(firstSample?.host?.operatingSystem, "macOS 15.7")
        XCTAssertEqual(try XCTUnwrap(firstSample?.cpu?.overallPercent), 24.5, accuracy: 0.01)

        let request = try XCTUnwrap(connectionService.openedMonitorRequests.first)
        XCTAssertEqual(request.target.peerService, .hostSSH)
        XCTAssertEqual(request.target.engine, .sshcore)
        XCTAssertEqual(request.target.peerNodeID, "node-mas-mac-42")
        XCTAssertNotNil(request.options.basicScript)
        XCTAssertNotNil(request.options.slowScript)
        XCTAssertEqual(request.target.host, ServerDefinition.hostSSHPlaceholderHost)
        await controller.shutdown()

        let noUserState = HostState(server: hostSSHMissingUserServer, isDemo: false, defaults: .init())
        let noUserController = ConnectionController(model: noUserState, service: connectionService)
        noUserController.connect()
        XCTAssertFalse(noUserState.diagnostic.isEmpty)
        XCTAssertNil(noUserState.connectionTask)
        await noUserController.shutdown()

        // As in the App, both channels share the live registry for this saved record.
        let registry = AirTTYCredentialBindingRegistry()
        registry.syncSnapshot(servers: [hostSSHServer], jumps: [])
        observeSharedPresentation(ConnectionClient(transport: LocalScriptedPresentationTransport()),
                                  credentialStore: nil, bindingRegistry: registry)

        let terminalSession = SSHTerminalSession(
            server: hostSSHServer, isDemo: false,
            useSavedCredentials: { false }, connectionService: connectionService,
            appearanceStore: makeTestAppearanceStore()
        )
        terminalSession.persistentSessionMode = .off
        defer { terminalSession.stop() }
        XCTAssertFalse(terminalSession.isPeerDirect, "HOST_SSH terminal must NOT route as zero-SSHD PEER_PTY")
        _ = try await openAirTTYTestTerminal(terminalSession, using: connectionService, route: hostSSHRoute)
        let target = try XCTUnwrap(connectionService.openedPTYRequests.first?.target)
        XCTAssertEqual(connectionService.openedPTYRequests.count, 1)
        XCTAssertEqual(target.peerService, .hostSSH)
        XCTAssertEqual(target.peerNodeID, "node-mas-mac-42")
        XCTAssertEqual(target.username, "alice")
        XCTAssertEqual(target.port, 2222)

        // SFTP submits the same SSH intent rather than the peer metrics target.
        let unavailable = AirTTYConnError(code: .daemonUnavailable, message: "test connection ended", stage: .channel)
        connectionService.scriptErrors([unavailable], for: .openSFTP)
        let sftpSession = SSHSFTPSession(
            defaults: .init(),
            server: hostSSHServer, isDemo: false, connectionService: connectionService, useSavedCredentials: { false }
        )
        defer { sftpSession.stop() }
        XCTAssertFalse(sftpSession.isPeerDirect)
        sftpSession.activate()
        await sftpSession.connectTask?.value
        let sftpTarget = try XCTUnwrap(connectionService.openedSFTPRequests.first?.target)
        XCTAssertTrue(AirTTYSourceRevisions.isCanonical(target.credentialRevision))
        XCTAssertEqual(sftpTarget, target)
    }

    @MainActor
    func testMonitorTerminalErrorsRetainOfflineSnapshotWithoutReopening() async throws {
        let server = ServerDefinition(host: "127.0.0.1", username: "fixture", usesSSHConfig: false)
        let failures = [
            AirTTYConnError(code: .policyDenied, message: "grant revoked", stage: .channel, reason: .revoked),
            AirTTYConnError(code: .daemonRejected, message: "peer UID mismatch", stage: .channel),
        ]
        let (samples, mailbox) = AsyncStream<LinuxMetricsSnapshot>.makeStream()
        var observedSamples = samples.makeAsyncIterator()

        for failure in failures {
            let service = FakeConnectionService()
            let state = HostState(server: server, isDemo: false, defaults: .init())
            state.useSavedCredentials = false
            state.snapshotDidChange = { _, snapshot in mailbox.yield(snapshot) }
            let controller = ConnectionController(model: state, service: service)
            var handles = service.openedMonitorHandles.makeAsyncIterator()
            controller.connect(automatic: true)
            let openedHandle = await handles.next()
            let handle = try XCTUnwrap(openedHandle)
            handle.emitLine("SM2\t" + #"{"kind":"basic","sequence":0,"uptime":10,"bootID":"fixture","hostname":"fixture","cpuPercent":12}"#)
            let sample = await observedSamples.next()
            XCTAssertEqual(sample?.host?.hostname, "fixture")
            XCTAssertTrue(state.isMonitoring)
            XCTAssertFalse(state.isStale(at: Date()))

            handle.finishLines(throwing: failure)
            await state.connectionTask?.value

            XCTAssertEqual(state.snapshot?.host?.hostname, "fixture")
            XCTAssertFalse(state.isMonitoring)
            XCTAssertTrue(state.isStale(at: Date()))
            XCTAssertEqual(state.streamDenial, failure.code == .policyDenied ? failure : nil)
            XCTAssertEqual(state.diagnostic, failure.connectionPresentationMessage)
            XCTAssertEqual(service.openedMonitorRequests.count, 1)
            XCTAssertEqual(service.openedMonitorRequests.first?.interactive, false)
            await controller.shutdown()
        }
    }

    // MARK: - Peer Upgrade Transition: HOST_SSH -> Direct PEER_PTY

    @MainActor
    func testPeerUpgradeFromHostSSHToDirectPeerSelfMigratesInPlaceWithoutDuplicates() async throws {
        _ = NSApplication.shared
        let defaults = AirTTYPreferences()

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("sm-hostssh-upgrade-\(UUID().uuidString.prefix(8))", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let masNode = MeshNodeInfo(
            id: "node-upgrading-mac",
            name: "Studio Mac",
            osType: "darwin",
            online: true,
            allowHostMetrics: true,
            allowHostPTY: false,
            allowHostSSH: true,
            hostSSHPort: 2222,
            hostSSHUser: "alice"
        )
        let stub = UpgradeSyncStubMeshIPCClient(
            status: MeshDaemonStatus(
                running: true,
                loggedIn: true,
                serverUrl: "https://api.sshmon.com",
                signalConnected: true,
                selfNodeId: "node-this-mac",
                peers: [MeshPeerRuntimeStatus(node: masNode, route: AirTTYRoute(kind: .meshDirect, engine: .netd, rttMs: 4, peerService: .peer, observedAt: .now))]
            )
        )
        let mesh = MeshDaemonController(
            isDemo: false,
            autoLaunchDaemon: false,
            dataRoot: AirTTYDataRoot.process.paths,
            customSocketPath: tempDir.appendingPathComponent("ctrl.sock").path,
            customStateDirectory: tempDir.appendingPathComponent("state", isDirectory: true),
            ipcClient: stub,
            defaults: defaults,
            ownerAuthenticator: { _ in true }
        )
        let model = AppModel(
            isDemo: false,
            autoLaunchMeshDaemon: false,
            storage: .memory(defaults: defaults),
            customMeshController: mesh,
            initialServers: []
        )
        defer { Task { await model.shutdown() } }

        // 1. Initial sync creates a single HOST_SSH entry and omits it from cloud scalar snapshots (avoiding duplicates)
        await mesh.refreshStatusSilently()
        model.reconcileMeshPeerServers()

        let initialEntries = model.servers.filter { $0.peerNodeID == "node-upgrading-mac" }
        XCTAssertEqual(initialEntries.count, 1)
        let initial = try XCTUnwrap(initialEntries.first)
        XCTAssertTrue(initial.usesPeerHostSSH)
        XCTAssertFalse(initial.isPeerSelfHost)
        XCTAssertEqual(initial.username, "alice")
        XCTAssertEqual(initial.port, 2222)
        XCTAssertTrue(model.collectScalarHostSnapshots().isEmpty,
                      "HOST_SSH Mesh peers report their own metrics and must not be duplicated in cloud snapshots")

        // Customize display name, select server, and prepare idle HOST_SSH terminal/SFTP sessions
        if let idx = model.servers.firstIndex(where: { $0.id == initial.id }) {
            model.servers[idx].name = "My Studio Direct"
        }
        model.selectServer(initial.id)
        let idleTerminal = try XCTUnwrap(model.terminalSession(for: initial.id))
        let idleSFTP = try XCTUnwrap(model.sftpSession(for: initial.id))
        XCTAssertFalse(idleTerminal.isPeerDirect)
        XCTAssertFalse(idleSFTP.isPeerDirect)

        // 2. Peer upgrades to Direct Developer ID (`allowHostPTY == true`) -> migrates in-place cleanly!
        var directNode = masNode
        directNode.allowHostPTY = true
        stub.setPeers([MeshPeerRuntimeStatus(node: directNode, route: AirTTYRoute(kind: .meshDirect, engine: .netd, rttMs: 3, peerService: .peer, observedAt: .now))])
        await mesh.refreshStatusSilently()
        model.reconcileMeshPeerServers()

        let afterUpgrade = model.servers.filter { $0.peerNodeID == "node-upgrading-mac" }
        XCTAssertEqual(afterUpgrade.count, 1, "Upgrading HOST_SSH peer to Direct must not leave a duplicate entry")
        let upgraded = try XCTUnwrap(afterUpgrade.first)
        XCTAssertEqual(upgraded.id, initial.id, "In-place upgrade must preserve server UUID, selection, and history")
        XCTAssertEqual(model.selectedID, upgraded.id)
        XCTAssertEqual(upgraded.name, "My Studio Direct", "In-place upgrade must preserve custom display name")
        XCTAssertTrue(upgraded.isPeerSelfHost)
        XCTAssertFalse(upgraded.usesPeerHostSSH)
        XCTAssertEqual(upgraded.peerRouteMode, .subnet)
        XCTAssertEqual(upgraded.host, "peer.local")
        XCTAssertEqual(upgraded.port, 22)
        XCTAssertEqual(upgraded.username, "")
        XCTAssertEqual(upgraded.authentication, .agent)
        XCTAssertEqual(model.states[upgraded.id]?.server, upgraded)
        XCTAssertFalse(model.states[upgraded.id]?.isMonitoring ?? true, "Upgrade sync must never auto-start monitoring")

        // Idle HOST_SSH sessions were discarded so Terminal & SFTP now open directly via zero-SSHD PEER_PTY / PEER_SFTP
        let upgradedTerminal = try XCTUnwrap(model.terminalSession(for: upgraded.id))
        let upgradedSFTP = try XCTUnwrap(model.sftpSession(for: upgraded.id))
        XCTAssertTrue(upgradedTerminal.isPeerDirect)
        XCTAssertTrue(upgradedSFTP.isPeerDirect)

        // 3. Explicitly adding a secondary HOST_SSH entry later allocates a fresh UUID without clobbering the upgraded peerSelf entry
        model.addOrSelectPeerHostSSHServer(directNode)
        try await waitForAirTTYTerminalState("server update finishes") { !model.isUpdatingServers }
        model.reconcileMeshPeerServers()

        let dualEntries = model.servers.filter { $0.peerNodeID == "node-upgrading-mac" }
        XCTAssertEqual(dualEntries.count, 2)
        XCTAssertEqual(dualEntries.filter(\.isPeerSelfHost).count, 1)
        XCTAssertEqual(dualEntries.filter(\.usesPeerHostSSH).count, 1)
        XCTAssertNotEqual(dualEntries[0].id, dualEntries[1].id)
    }

    // MARK: - Retired Apple Watch Copy & Complete iPhone/iPad Bilingual Catalog

    func testLocalizableCatalogRetiresAppleWatchCopyAndCoversCrossDeviceIPhoneIPadEntries() throws {
        let testFileURL = URL(fileURLWithPath: #filePath)
        let repoRoot = testFileURL
            .deletingLastPathComponent() // SSHMonAppTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // App
            .deletingLastPathComponent() // repo root
        let catalogURL = repoRoot.appendingPathComponent("App/macOS/Resources/Localizable.xcstrings")
        let rawText = try String(contentsOf: catalogURL, encoding: .utf8)
        XCTAssertFalse(rawText.localizedCaseInsensitiveContains("Apple Watch"),
                       "macOS Localizable.xcstrings must not retain retired Apple Watch copy")
        XCTAssertFalse(rawText.contains("手表"),
                       "macOS Localizable.xcstrings must not retain retired Watch Chinese copy")

        let data = try Data(contentsOf: catalogURL)
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let strings = try XCTUnwrap(root["strings"] as? [String: [String: Any]])

        let requiredCrossDeviceKeys = [
            "iPhone / iPad 跨设备云端同步",
            "云端内存实时汇聚本机与组网节点脱敏摘要，iPhone 与 iPad 零配置即开即看。",
            "登录后即可将本机已配置服务器的脱敏监控摘要自动汇聚至 iPhone 与 iPad",
            "管理 iPhone / iPad 跨设备云端同步、登录自启与脱敏配置归档",
            "管理 iPhone / iPad 跨设备云端同步、系统登录自启与脱敏拓扑备份。",
            "自动区分本机与远端设备，脱敏监控摘要可实时汇聚至 iPhone 与 iPad。",
            "仅上传 CPU / 内存 / 磁盘 / 网速脱敏读数；SSH 地址、账号密码与私钥严格保留在本机钥匙串，iPhone 与 iPad 登录同一账号即可自动同步，无需手动配置端口与令牌。",
        ]
        for key in requiredCrossDeviceKeys {
            let entry = try XCTUnwrap(strings[key], "Missing cross-device Localizable.xcstrings key: \(key)")
            let locs = try XCTUnwrap(entry["localizations"] as? [String: [String: Any]])
            let en = ((locs["en"]?["stringUnit"] as? [String: Any])?["value"] as? String) ?? ""
            let zh = ((locs["zh-Hans"]?["stringUnit"] as? [String: Any])?["value"] as? String) ?? ""
            XCTAssertFalse(en.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, "Empty en translation for \(key)")
            XCTAssertFalse(zh.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, "Empty zh-Hans translation for \(key)")
        }
    }
}

// MARK: - Test Doubles

private final class UpgradeSyncStubMeshIPCClient: MeshIPCClientProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private var currentStatus: MeshDaemonStatus

    init(status: MeshDaemonStatus) { self.currentStatus = status }

    func setPeers(_ peers: [MeshPeerRuntimeStatus]) {
        lock.withLock { currentStatus.peers = peers }
    }

    func renegotiateControl(timeout: TimeInterval) async throws {}
    func readiness(timeout: TimeInterval) async throws -> MeshDaemonReadiness {
        MeshDaemonReadiness(status: lock.withLock { currentStatus }, instanceID: "upgrade-sync-stub-instance")
    }
    func restart(confirmedSessions: [String], timeout: TimeInterval) async throws { throw MeshIPCError.daemonUnavailable }
    func restart(confirmedSessions: [String], verifyingPeer: @escaping @Sendable (Int32) -> Bool, timeout: TimeInterval) async throws {
        throw MeshIPCError.daemonUnavailable
    }
    func status(timeout: TimeInterval) async throws -> MeshDaemonStatus { lock.withLock { currentStatus } }
    func login(serverURL: String, username: String, password: String, deviceName: String, timeout: TimeInterval) async throws -> MeshDaemonStatus { lock.withLock { currentStatus } }
    func register(serverURL: String, username: String, password: String, deviceName: String, timeout: TimeInterval) async throws -> MeshDaemonStatus { lock.withLock { currentStatus } }
    func logout(timeout: TimeInterval) async throws -> MeshDaemonStatus { lock.withLock { currentStatus } }
    func updateSelfPolicy(_ policy: MeshNodeSelfPolicy, timeout: TimeInterval) async throws -> MeshDaemonStatus { lock.withLock { currentStatus } }
    func createShare(_ createRequest: MeshCreateShareRequest, timeout: TimeInterval) async throws -> MeshShareCodeInfo {
        MeshShareCodeInfo(id: "s1", code: "AT-UPGR-1234", shareUrl: "airtty://share/AT-UPGR-1234", nodeId: createRequest.nodeId)
    }
    func revokeShare(shareID: String, timeout: TimeInterval) async throws {}
    func revokeGrant(grantID: String, timeout: TimeInterval) async throws {}
    func redeemShare(serverURL: String, code: String, timeout: TimeInterval) async throws -> MeshShareGrantInfo {
        MeshShareGrantInfo(id: "g1", code: code, nodeId: "node-g")
    }
    func pingPeer(nodeID: String, timeout: TimeInterval) async throws -> MeshPeerRuntimeStatus {
        MeshPeerRuntimeStatus(node: MeshNodeInfo(id: nodeID, name: "Peer", online: true), route: AirTTYRoute(kind: .meshDirect, engine: .netd, rttMs: 3, peerService: .peer, observedAt: .now))
    }
    func refreshPeers(timeout: TimeInterval) async throws -> MeshDaemonStatus { lock.withLock { currentStatus } }
    func reportSnapshots(_ request: MeshSnapshotReportRequest, timeout: TimeInterval) async throws -> MeshSnapshotReportResponse {
        MeshSnapshotReportResponse(ok: true, nextIntervalSeconds: 15)
    }
    func createWatchToken(timeout: TimeInterval) async throws -> MeshWatchTokenResponse {
        MeshWatchTokenResponse(token: "smw_unused", createdAt: "2026-12-01T00:00:00Z")
    }
}
