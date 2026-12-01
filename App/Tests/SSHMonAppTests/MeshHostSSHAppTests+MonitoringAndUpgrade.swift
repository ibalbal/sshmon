import AppKit
import Foundation
import XCTest
@testable import SSHMonApp
@testable import SSHMonCore
@testable import SSHMonSSHMac

extension MeshHostSSHAppTests {

    // MARK: - HOST_SSH Monitoring Routes to PEER_METRICS While Terminal & SFTP Stay on HOST_SSH

    @MainActor
    func testHostSSHServerRoutesMonitoringToPeerMetricsWhileKeepingTerminalAndSFTPOnHostSSH() async throws {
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
            sshEngineMode: .native,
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
            sshEngineMode: .native,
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
            sshEngineMode: .native,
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
        XCTAssertTrue(ConnectionController.usesPeerMetricsMonitoring(for: hostSSHServer))
        XCTAssertTrue(ConnectionController.usesPeerMetricsMonitoring(for: hostSSHMissingUserServer))
        XCTAssertFalse(ConnectionController.usesPeerMetricsMonitoring(for: subnetPeerServer))
        XCTAssertFalse(ConnectionController.usesPeerMetricsMonitoring(for: plainSSHServer))
        XCTAssertNil(ConnectionController.monitoringValidationMessage(for: hostSSHMissingUserServer),
                     "PEER_METRICS monitoring on HOST_SSH nodes must not require an SSH username")
        XCTAssertNotNil(hostSSHMissingUserServer.validationMessage,
                        "SSH terminal/SFTP validation still requires a username for HOST_SSH")

        // 2. End-to-end ConnectionController monitoring on HOST_SSH uses PEER_METRICS (mesh_peer), NEVER Linux /proc script
        let previousBackend = SSHInProcessCoreRegistry.shared.backend
        defer { SSHInProcessCoreRegistry.shared.backend = previousBackend }
        let auditBackend = HostSSHRouteAuditBackend()
        SSHInProcessCoreRegistry.shared.backend = auditBackend

        let hostState = HostState(server: hostSSHServer, isDemo: false)
        hostState.ensureMeshDaemonReady = { true }
        let presenter = AuthenticationPresenter()
        let controller = ConnectionController(model: hostState, presenter: presenter)
        defer { Task { await controller.shutdown() } }

        controller.connect()
        for _ in 0..<100 {
            if hostState.isMonitoring && hostState.snapshot != nil { break }
            try await Task.sleep(for: .milliseconds(20))
        }

        XCTAssertTrue(hostState.isMonitoring, "HOST_SSH monitoring should stream live macOS PEER_METRICS; diag=\(hostState.diagnostic)")
        XCTAssertEqual(hostState.connectionMessage, "组网直连 · 实时")
        XCTAssertEqual(hostState.snapshot?.host?.operatingSystem, "macOS 15.7")
        XCTAssertEqual(try XCTUnwrap(hostState.snapshot?.cpu?.overallPercent), 24.5, accuracy: 0.01)

        let collectorReq = try XCTUnwrap(auditBackend.lastCollectorRequest)
        XCTAssertEqual(collectorReq["transport"] as? String, "mesh_peer")
        XCTAssertEqual(collectorReq["peerNodeId"] as? String, "node-mas-mac-42")
        XCTAssertEqual(collectorReq["isPeerSelfHost"] as? Bool, true)
        XCTAssertNil(collectorReq["basicScript"], "HOST_SSH monitoring must NEVER send Linux /proc RemoteCollectorScript")
        XCTAssertNil(collectorReq["connection"], "HOST_SSH monitoring must NOT dial SSH")

        await controller.shutdown()

        // 3. Monitoring also works on a HOST_SSH server even before SSH username is configured
        let noUserState = HostState(server: hostSSHMissingUserServer, isDemo: false)
        noUserState.ensureMeshDaemonReady = { true }
        let noUserController = ConnectionController(model: noUserState, presenter: presenter)
        defer { Task { await noUserController.shutdown() } }

        noUserController.connect()
        for _ in 0..<100 {
            if noUserState.isMonitoring && noUserState.snapshot != nil { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(noUserState.isMonitoring)
        XCTAssertEqual(auditBackend.lastCollectorRequest?["peerNodeId"] as? String, "node-mas-mac-43")
        await noUserController.shutdown()

        // 4. Interactive terminal on the SAME HOST_SSH server stays on mesh_host_ssh (NOT PEER_PTY)
        let terminalSession = SSHTerminalSession(
            server: hostSSHServer,
            isDemo: false,
            presenter: presenter,
            netdURLProvider: { nil },
            meshControlSocketProvider: { nil },
            ensureMeshDaemonReady: { true }
        )
        defer { terminalSession.stop() }
        XCTAssertFalse(terminalSession.isPeerDirect, "HOST_SSH terminal must NOT route as zero-SSHD PEER_PTY")
        terminalSession.start()
        for _ in 0..<100 {
            if auditBackend.lastTerminalRequest != nil { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let terminalReq = try XCTUnwrap(auditBackend.lastTerminalRequest)
        XCTAssertEqual(terminalReq["transport"] as? String, "mesh_host_ssh")
        XCTAssertEqual(terminalReq["peerNodeId"] as? String, "node-mas-mac-42")
        XCTAssertEqual(terminalReq["isPeerSelfHost"] as? Bool, false)
        let terminalConn = try XCTUnwrap(terminalReq["connection"] as? [String: Any])
        XCTAssertEqual(terminalConn["peerRoute"] as? String, NativeSSHConnectionPayload.hostSSHPeerRoute)
        XCTAssertEqual(terminalConn["username"] as? String, "alice")
        XCTAssertEqual(terminalConn["port"] as? Int, 2222)

        // 5. SFTP on the SAME HOST_SSH server stays on mesh_host_ssh (NOT PEER_SFTP)
        let sftpSession = SSHSFTPSession(
            server: hostSSHServer,
            isDemo: false,
            presenter: presenter,
            netdURLProvider: { nil },
            meshControlSocketProvider: { nil },
            ensureMeshDaemonReady: { true }
        )
        defer { sftpSession.stop() }
        XCTAssertFalse(sftpSession.isPeerDirect, "HOST_SSH SFTP must NOT route as zero-SSHD PEER_SFTP")
        sftpSession.activate()
        for _ in 0..<100 {
            if auditBackend.lastSFTPRequest != nil { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let sftpReq = try XCTUnwrap(auditBackend.lastSFTPRequest)
        XCTAssertEqual(sftpReq["transport"] as? String, "mesh_host_ssh")
        XCTAssertEqual(sftpReq["peerNodeId"] as? String, "node-mas-mac-42")
        XCTAssertEqual(sftpReq["isPeerSelfHost"] as? Bool, false)
        let sftpConn = try XCTUnwrap(sftpReq["connection"] as? [String: Any])
        XCTAssertEqual(sftpConn["peerRoute"] as? String, NativeSSHConnectionPayload.hostSSHPeerRoute)
        XCTAssertEqual(sftpConn["username"] as? String, "alice")
        XCTAssertEqual(sftpConn["port"] as? Int, 2222)
    }

    #if !SSHMON_MAS
    @MainActor
    func testHostSSHServerExternalNetdFallbackRoutesMonitoringToStreamMetrics() async throws {
        _ = NSApplication.shared
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("sm-hostssh-netd-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let sockPath = tempDir.appendingPathComponent("control.sock").path
        let mockNetd = tempDir.appendingPathComponent("sshmon-netd")
        let script = """
        #!/bin/sh
        if [ "$1" != "stream-metrics" ] || [ "$2" != "--control-socket" ] || [ "$4" != "--peer" ] || [ "$5" != "node-mas-ext-7" ]; then
          printf 'BAD_ARGS:%s\\n' "$*" >&2
          exit 3
        fi
        printf 'SM2\\t{"kind":"basic","sequence":0,"uptime":88.0,"bootID":"ext-mac","hostname":"studio-ext","operatingSystem":"macOS 15.6","coreCount":12,"cpuPercent":19.25,"memory":["MemTotal: 16777216 kB","MemAvailable: 8388608 kB"]}\\n'
        sleep 2
        """
        try Data(script.utf8).write(to: mockNetd)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: mockNetd.path)

        let previousBackend = SSHInProcessCoreRegistry.shared.backend
        SSHInProcessCoreRegistry.shared.backend = nil
        defer { SSHInProcessCoreRegistry.shared.backend = previousBackend }

        let hostSSHServer = ServerDefinition(
            name: "External Netd MAS Mac",
            host: ServerDefinition.hostSSHPlaceholderHost,
            port: 22,
            username: "alice",
            authentication: .password,
            usesSSHConfig: false,
            peerNodeID: "node-mas-ext-7",
            isPeerSelfHost: false,
            sshEngineMode: .native,
            peerRouteMode: .hostSSH
        )
        let hostState = HostState(server: hostSSHServer, isDemo: false)
        hostState.netdURLProvider = { mockNetd }
        hostState.meshControlSocketProvider = { sockPath }
        hostState.ensureMeshDaemonReady = { true }

        let controller = ConnectionController(model: hostState, presenter: AuthenticationPresenter())
        defer { Task { await controller.shutdown() } }

        controller.connect()
        for _ in 0..<100 {
            if hostState.isMonitoring && hostState.snapshot != nil { break }
            try await Task.sleep(for: .milliseconds(25))
        }

        XCTAssertTrue(hostState.isMonitoring, "External netd fallback for HOST_SSH must stream PEER_METRICS; diag=\(hostState.diagnostic)")
        XCTAssertEqual(hostState.connectionMessage, "组网直连 · 实时")
        XCTAssertEqual(hostState.snapshot?.host?.operatingSystem, "macOS 15.6")
        XCTAssertEqual(try XCTUnwrap(hostState.snapshot?.cpu?.overallPercent), 19.25, accuracy: 0.01)
        await controller.shutdown()
    }
    #endif

    // MARK: - Peer Upgrade Transition: HOST_SSH -> Direct PEER_PTY

    @MainActor
    func testPeerUpgradeFromHostSSHToDirectPeerSelfMigratesInPlaceWithoutDuplicates() async throws {
        _ = NSApplication.shared
        let suiteName = "com.sshmon.tests.hostssh.upgrade.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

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
                peers: [MeshPeerRuntimeStatus(node: masNode, linkType: .direct, rttMillis: 4)]
            )
        )
        let mesh = MeshDaemonController(
            isDemo: false,
            autoLaunchDaemon: false,
            customSocketPath: tempDir.appendingPathComponent("ctrl.sock").path,
            customStateDirectory: tempDir.appendingPathComponent("state", isDirectory: true),
            ipcClient: stub,
            defaults: defaults,
            ownerAuthenticator: { _ in true }
        )
        let model = AppModel(
            isDemo: false,
            sharedDirectory: tempDir.appendingPathComponent("shared", isDirectory: true),
            autoLaunchMeshDaemon: false,
            customDefaults: defaults,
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
        stub.setPeers([MeshPeerRuntimeStatus(node: directNode, linkType: .direct, rttMillis: 3)])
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
        for _ in 0..<50 where model.isUpdatingServers {
            try await Task.sleep(for: .milliseconds(10))
        }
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

private final class HostSSHRouteAuditBackend: SSHInProcessCoreBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var collectorPayloads: [[String: Any]] = []
    private var terminalPayloads: [[String: Any]] = []
    private var sftpPayloads: [[String: Any]] = []
    private var emittedFirstFrameByHandle: Set<Int64> = []
    private var stoppedHandles: Set<Int64> = []
    private var nextHandle: Int64 = 100

    var lastCollectorRequest: [String: Any]? { lock.withLock { collectorPayloads.last } }
    var lastTerminalRequest: [String: Any]? { lock.withLock { terminalPayloads.last } }
    var lastSFTPRequest: [String: Any]? { lock.withLock { sftpPayloads.last } }

    func initialize(stateDirectory: String) throws {}
    func meshCall(requestJSON: String) -> String { #"{"ok":true,"statusCode":200,"body":{}}"# }
    func respondPrompt(promptID: String, approved: Bool) -> Bool { true }

    func startCollector(requestJSON: String) -> Int64 {
        let obj = (try? JSONSerialization.jsonObject(with: Data(requestJSON.utf8)) as? [String: Any]) ?? [:]
        return lock.withLock {
            collectorPayloads.append(obj)
            nextHandle += 1
            return nextHandle
        }
    }

    func pollCollector(handle: Int64, timeoutMs: Int32) -> String {
        let (isStopped, shouldEmit) = lock.withLock { () -> (Bool, Bool) in
            if stoppedHandles.contains(handle) { return (true, false) }
            if emittedFirstFrameByHandle.insert(handle).inserted { return (false, true) }
            return (false, false)
        }
        if isStopped {
            return #"{"state":"stopped"}"#
        }
        if shouldEmit {
            let line = "SM2\t" + #"{"kind":"basic","sequence":0,"uptime":120.5,"bootID":"macos-peer-boot","hostname":"studio-mas","operatingSystem":"macOS 15.7","coreCount":12,"cpuPercent":24.5,"memory":["MemTotal: 16777216 kB","MemAvailable: 8388608 kB"]}"#
            let resp: [String: Any] = ["state": "streaming", "lines": [line]]
            if let data = try? JSONSerialization.data(withJSONObject: resp) {
                return String(decoding: data, as: UTF8.self)
            }
        }
        Thread.sleep(forTimeInterval: 0.02)
        return #"{"state":"streaming","lines":[]}"#
    }

    func setCollectorDetail(handle: Int64, detailActive: Bool) -> Bool { true }

    func stopCollector(handle: Int64) {
        lock.withLock { _ = stoppedHandles.insert(handle) }
    }

    func execScript(requestJSON: String) -> String { #"{"ok":false,"error":"unused"}"# }

    func openTerminal(requestJSON: String) -> Int64 {
        let obj = (try? JSONSerialization.jsonObject(with: Data(requestJSON.utf8)) as? [String: Any]) ?? [:]
        lock.withLock { terminalPayloads.append(obj) }
        return 0
    }

    func readTerminal(handle: Int64, timeoutMs: Int32) -> InProcessTerminalReadEvent { .timeout }
    func writeTerminal(handle: Int64, data: [UInt8]) -> Int32 { 0 }
    func resizeTerminal(handle: Int64, cols: Int32, rows: Int32) -> Int32 { 0 }
    func closeTerminal(handle: Int64) {}

    func openSFTPFD(requestJSON: String) throws -> Int32 {
        let obj = (try? JSONSerialization.jsonObject(with: Data(requestJSON.utf8)) as? [String: Any]) ?? [:]
        lock.withLock { sftpPayloads.append(obj) }
        throw InProcessSSHError.bridgeError("audit-recorded")
    }
}

private final class UpgradeSyncStubMeshIPCClient: MeshIPCClientProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private var currentStatus: MeshDaemonStatus

    init(status: MeshDaemonStatus) { self.currentStatus = status }

    func setPeers(_ peers: [MeshPeerRuntimeStatus]) {
        lock.withLock { currentStatus.peers = peers }
    }

    func status(timeout: TimeInterval) async throws -> MeshDaemonStatus { lock.withLock { currentStatus } }
    func login(serverURL: String, username: String, password: String, deviceName: String, timeout: TimeInterval) async throws -> MeshDaemonStatus { lock.withLock { currentStatus } }
    func register(serverURL: String, username: String, password: String, deviceName: String, timeout: TimeInterval) async throws -> MeshDaemonStatus { lock.withLock { currentStatus } }
    func logout(timeout: TimeInterval) async throws -> MeshDaemonStatus { lock.withLock { currentStatus } }
    func updateSelfPolicy(_ policy: MeshNodeSelfPolicy, timeout: TimeInterval) async throws -> MeshDaemonStatus { lock.withLock { currentStatus } }
    func createShare(_ createRequest: MeshCreateShareRequest, timeout: TimeInterval) async throws -> MeshShareCodeInfo {
        MeshShareCodeInfo(id: "s1", code: "SM-UPGR-1234", shareUrl: "sshmon://share/SM-UPGR-1234", nodeId: createRequest.nodeId)
    }
    func revokeShare(shareID: String, timeout: TimeInterval) async throws {}
    func revokeGrant(grantID: String, timeout: TimeInterval) async throws {}
    func redeemShare(serverURL: String, code: String, timeout: TimeInterval) async throws -> MeshShareGrantInfo {
        MeshShareGrantInfo(id: "g1", code: code, nodeId: "node-g")
    }
    func pingPeer(nodeID: String, timeout: TimeInterval) async throws -> MeshPeerRuntimeStatus {
        MeshPeerRuntimeStatus(node: MeshNodeInfo(id: nodeID, name: "Peer", online: true), linkType: .direct, rttMillis: 3)
    }
    func refreshPeers(timeout: TimeInterval) async throws -> MeshDaemonStatus { lock.withLock { currentStatus } }
    func reportSnapshots(_ request: MeshSnapshotReportRequest, timeout: TimeInterval) async throws -> MeshSnapshotReportResponse {
        MeshSnapshotReportResponse(ok: true, nextIntervalSeconds: 15)
    }
    func createWatchToken(timeout: TimeInterval) async throws -> MeshWatchTokenResponse {
        MeshWatchTokenResponse(token: "smw_unused", createdAt: "2026-12-01T00:00:00Z")
    }
}
