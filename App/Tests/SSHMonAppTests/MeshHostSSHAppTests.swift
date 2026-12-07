import AppKit
import Foundation
import XCTest
@testable import SSHMonApp
@testable import SSHMonCore
@testable import SSHMonSSHMac

final class MeshHostSSHAppTests: XCTestCase {

    // MARK: - Touch ID Gating & Policy Rules for allowHostSSH / hostSSHPort

    @MainActor
    func testAllowHostSSHAndPortChangesRequireOwnerAuthWhileDisableIsInstant() async throws {
        let suiteName = "com.sshmon.tests.hostssh.policy.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("sm-hostssh-app-\(UUID().uuidString.prefix(8))", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let stub = HostSSHStubMeshIPCClient()
        let authBox = HostSSHAuthBox(approved: false)
        let controller = MeshDaemonController(
            isDemo: false,
            autoLaunchDaemon: false,
            customSocketPath: tempDir.appendingPathComponent("ctrl.sock").path,
            customStateDirectory: tempDir.appendingPathComponent("state", isDirectory: true),
            ipcClient: stub,
            defaults: defaults,
            ownerAuthenticator: { reason in
                try authBox.authenticate(reason: reason)
            }
        )
        defer { controller.shutdown() }

        await controller.refreshStatusSilently()
        XCTAssertFalse(controller.status.selfPolicy.allowHostSSH)
        XCTAssertEqual(controller.policyRefreshToken, 0)

        // 1. Enabling allowHostSSH while auth is denied keeps it off & increments refresh token
        var enablePolicy = controller.status.selfPolicy
        enablePolicy.allowHostSSH = true
        await controller.updateSelfPolicy(enablePolicy)
        XCTAssertEqual(authBox.prompts.count, 1)
        XCTAssertTrue(authBox.prompts[0].contains("本机 SSH"))
        XCTAssertFalse(controller.status.selfPolicy.allowHostSSH)
        XCTAssertEqual(stub.policyPutCount, 0)
        XCTAssertEqual(controller.policyRefreshToken, 1)

        // 2. Auth cancellation also blocks & increments refresh token
        authBox.nextError = NSError(domain: "LAError", code: -2)
        await controller.updateSelfPolicy(enablePolicy)
        XCTAssertEqual(authBox.prompts.count, 2)
        XCTAssertFalse(controller.status.selfPolicy.allowHostSSH)
        XCTAssertEqual(stub.policyPutCount, 0)
        XCTAssertEqual(controller.policyRefreshToken, 2)

        // 3. Approving enables allowHostSSH
        authBox.nextError = nil
        authBox.approved = true
        await controller.updateSelfPolicy(enablePolicy)
        XCTAssertEqual(authBox.prompts.count, 3)
        XCTAssertTrue(controller.status.selfPolicy.allowHostSSH)
        XCTAssertEqual(stub.policyPutCount, 1)

        // 4. Setting explicit 22 when effective port is already 22 (0 -> 22) does NOT re-prompt
        var explicitDefaultPort = controller.status.selfPolicy
        explicitDefaultPort.hostSSHPort = 22
        await controller.updateSelfPolicy(explicitDefaultPort)
        XCTAssertEqual(authBox.prompts.count, 3)
        XCTAssertEqual(stub.policyPutCount, 2)

        // 5. Changing port while enabled (22 -> 2222) requires Touch ID; denial keeps 22
        authBox.approved = false
        var portChange = controller.status.selfPolicy
        portChange.hostSSHPort = 2222
        await controller.updateSelfPolicy(portChange)
        XCTAssertEqual(authBox.prompts.count, 4)
        XCTAssertTrue(authBox.prompts[3].contains("端口"))
        XCTAssertEqual(controller.status.selfPolicy.effectiveHostSSHPort, 22)
        XCTAssertEqual(controller.policyRefreshToken, 3)

        // 6. Approving port change updates port to 2222
        authBox.approved = true
        await controller.updateSelfPolicy(portChange)
        XCTAssertEqual(authBox.prompts.count, 5)
        XCTAssertEqual(controller.status.selfPolicy.effectiveHostSSHPort, 2222)
        XCTAssertEqual(stub.policyPutCount, 3)

        // 7. Invalid out-of-range port is rejected locally with zero auth/IPC calls
        var invalidPort = controller.status.selfPolicy
        invalidPort.hostSSHPort = 70_000
        await controller.updateSelfPolicy(invalidPort)
        XCTAssertEqual(authBox.prompts.count, 5)
        XCTAssertEqual(stub.policyPutCount, 3)
        XCTAssertTrue(controller.bannerIsError)

        // 8. Disabling allowHostSSH (true -> false) is an instant kill-switch without Touch ID
        authBox.approved = false
        var disablePolicy = controller.status.selfPolicy
        disablePolicy.allowHostSSH = false
        await controller.updateSelfPolicy(disablePolicy)
        XCTAssertEqual(authBox.prompts.count, 5)
        XCTAssertFalse(controller.status.selfPolicy.allowHostSSH)
        XCTAssertEqual(stub.policyPutCount, 4)
    }

    // MARK: - Local SSHD Probe & Share Creation

    @MainActor
    func testProbeHostSSHAndHostSSHOnlyShareCreation() async throws {
        let suiteName = "com.sshmon.tests.hostssh.share.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("sm-hostssh-share-\(UUID().uuidString.prefix(8))", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let stub = HostSSHStubMeshIPCClient()
        stub.probeResult = MeshHostSSHProbeResult(reachable: false, port: 2222, banner: "", error: "connection refused")

        let controller = MeshDaemonController(
            isDemo: false,
            autoLaunchDaemon: false,
            customSocketPath: tempDir.appendingPathComponent("ctrl.sock").path,
            customStateDirectory: tempDir.appendingPathComponent("state", isDirectory: true),
            ipcClient: stub,
            defaults: defaults,
            ownerAuthenticator: { _ in true }
        )
        defer { controller.shutdown() }

        await controller.refreshStatusSilently()
        let unreachable = await controller.probeHostSSH(port: 2222)
        XCTAssertEqual(unreachable?.reachable, false)
        XCTAssertEqual(stub.lastProbedPort, 2222)
        XCTAssertEqual(controller.hostSSHProbe?.reachable, false)

        stub.probeResult = MeshHostSSHProbeResult(reachable: true, port: 22, banner: "SSH-2.0-OpenSSH_9.8", error: "")
        let reachable = await controller.probeHostSSH(port: 22)
        XCTAssertEqual(reachable?.reachable, true)
        XCTAssertEqual(reachable?.banner, "SSH-2.0-OpenSSH_9.8")

        // Empty capability set is rejected without calling IPC
        await controller.createShare(
            note: "empty",
            allowHostMetrics: false,
            allowHostPTY: false,
            allowHostSSH: false,
            subnetPolicy: MeshSubnetPolicy(mode: .none),
            maxUses: 1,
            expiresInSeconds: 3_600
        )
        XCTAssertTrue(stub.createdShares.isEmpty)
        XCTAssertTrue(controller.bannerIsError)

        // allowHostSSH-only share is permitted and forwarded over IPC
        await controller.createShare(
            note: "sandbox-ssh-only",
            allowHostMetrics: false,
            allowHostPTY: false,
            allowHostSSH: true,
            subnetPolicy: MeshSubnetPolicy(mode: .none),
            maxUses: 1,
            expiresInSeconds: 3_600
        )
        XCTAssertEqual(stub.createdShares.count, 1)
        XCTAssertEqual(stub.createdShares[0].allowHostSSH, true)
        XCTAssertEqual(stub.createdShares[0].allowHostPTY, false)
        XCTAssertEqual(stub.createdShares[0].allowHostMetrics, false)
    }

    // MARK: - InProcessMeshIPCClient Probe Dispatch

    func testInProcessMeshIPCClientDispatchesHostSSHProbe() async throws {
        let mockBackend = HostSSHMockInProcessBackend()
        let client = InProcessMeshIPCClient(backend: mockBackend)
        let result = try await client.probeHostSSH(port: 2222, timeout: 5)
        XCTAssertEqual(mockBackend.lastMethod, "GET")
        XCTAssertEqual(mockBackend.lastPath, "/v1/host-ssh/probe?port=2222")
        XCTAssertTrue(result.reachable)
        XCTAssertEqual(result.port, 2222)
        XCTAssertEqual(result.banner, "SSH-2.0-OpenSSH_9.9")
    }

    // MARK: - Peer Sync, Sanitized Username Prefill & Explicit Host SSH Server Add

    @MainActor
    func testPeerSyncRoutesSandboxedHostSSHPeersAndSanitizesAdvisoryUsername() async throws {
        _ = NSApplication.shared
        let suiteName = "com.sshmon.tests.hostssh.sync.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("sm-hostssh-sync-\(UUID().uuidString.prefix(8))", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let stub = HostSSHStubMeshIPCClient()
        stub.statusToReturn = MeshDaemonStatus(
            running: true,
            loggedIn: true,
            serverUrl: "https://api.sshmon.com",
            signalConnected: true,
            selfNodeId: "node-this-mac",
            peers: [
                MeshPeerRuntimeStatus(
                    node: MeshNodeInfo(
                        id: "node-mas-remote",
                        name: "Studio MAS",
                        osType: "darwin",
                        online: true,
                        allowHostMetrics: true,
                        allowHostPTY: false,
                        allowHostSSH: true,
                        hostSSHPort: 2222,
                        hostSSHUser: "alice"
                    ),
                    linkType: .direct,
                    rttMillis: 4
                ),
                MeshPeerRuntimeStatus(
                    node: MeshNodeInfo(
                        id: "node-bad-user",
                        name: "Bad Advisory Mac",
                        osType: "darwin",
                        online: true,
                        allowHostMetrics: false,
                        allowHostPTY: false,
                        allowHostSSH: true,
                        hostSSHPort: 22,
                        hostSSHUser: "-oProxyCommand=evil"
                    ),
                    linkType: .relay,
                    rttMillis: 25
                ),
                MeshPeerRuntimeStatus(
                    node: MeshNodeInfo(
                        id: "node-direct-mac",
                        name: "Direct Dev Mac",
                        osType: "darwin",
                        online: true,
                        allowHostMetrics: true,
                        allowHostPTY: true,
                        allowHostSSH: true,
                        hostSSHPort: 22,
                        hostSSHUser: "bob"
                    ),
                    linkType: .direct,
                    rttMillis: 5
                ),
            ]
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

        await mesh.refreshStatusSilently()
        model.reconcileMeshPeerServers()

        // 1. MAS sandbox peer (allowHostPTY=false, allowHostSSH=true) syncs as HOST_SSH with sanitized user & port
        let masServer = try XCTUnwrap(model.servers.first { $0.peerNodeID == "node-mas-remote" })
        XCTAssertTrue(masServer.usesPeerHostSSH)
        XCTAssertFalse(masServer.isPeerSelfHost)
        XCTAssertEqual(masServer.host, ServerDefinition.hostSSHPlaceholderHost)
        XCTAssertEqual(masServer.port, 2222)
        XCTAssertEqual(masServer.username, "alice")
        XCTAssertNil(masServer.validationMessage)
        XCTAssertFalse(model.states[masServer.id]?.isMonitoring ?? true, "Silent sync must never auto-start monitoring")

        // 2. Malicious advisory hostSSHUser is stripped to empty string
        let badUserServer = try XCTUnwrap(model.servers.first { $0.peerNodeID == "node-bad-user" })
        XCTAssertTrue(badUserServer.usesPeerHostSSH)
        XCTAssertEqual(badUserServer.username, "")

        // 3. Direct peer (allowHostPTY=true) keeps zero-SSHD peer-self sync by default
        let directServer = try XCTUnwrap(model.servers.first { $0.peerNodeID == "node-direct-mac" })
        XCTAssertTrue(directServer.isPeerSelfHost)
        XCTAssertFalse(directServer.usesPeerHostSSH)

        // 4. Custom saved username is never overwritten by subsequent syncs
        if let idx = model.servers.firstIndex(where: { $0.id == masServer.id }) {
            model.servers[idx].username = "custom-admin"
        }
        model.reconcileMeshPeerServers()
        XCTAssertEqual(model.servers.first { $0.id == masServer.id }?.username, "custom-admin")
    }

    // MARK: - Edition Clarity, System Settings Link & Bilingual Catalog Coverage

    @MainActor
    func testEditionIndicatorAndRemoteLoginSettingsFallback() {
        #if SSHMON_MAS
        XCTAssertEqual(SSHMonEdition.current, .appStoreSandbox)
        XCTAssertFalse(SSHMonEdition.current.supportsHostPTY)
        XCTAssertEqual(SSHMonEdition.current.title, "App Store 沙盒版")
        #else
        XCTAssertEqual(SSHMonEdition.current, .developerIDDirect)
        XCTAssertTrue(SSHMonEdition.current.supportsHostPTY)
        XCTAssertEqual(SSHMonEdition.current.title, "Developer ID 完整版")
        #endif

        var attempted: [String] = []
        let openedFallback = RemoteLoginSettingsLink.open { url in
            attempted.append(url.absoluteString)
            return url.absoluteString.contains("com.apple.preferences.sharing")
        }
        XCTAssertTrue(openedFallback)
        XCTAssertEqual(attempted, [
            "x-apple.systempreferences:com.apple.Sharing-Settings.extension",
            "x-apple.systempreferences:com.apple.preferences.sharing",
        ])
    }

    func testLocalizableCatalogContainsCompleteBilingualHostSSHEntries() throws {
        let testFileURL = URL(fileURLWithPath: #filePath)
        let repoRoot = testFileURL
            .deletingLastPathComponent() // SSHMonAppTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // App
            .deletingLastPathComponent() // repo root
        let catalogURL = repoRoot.appendingPathComponent("App/macOS/Resources/Localizable.xcstrings")
        let data = try Data(contentsOf: catalogURL)
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let strings = try XCTUnwrap(root["strings"] as? [String: [String: Any]])

        let requiredKeys = [
            "App Store 沙盒版",
            "Developer ID 完整版",
            "当前版本",
            "本机 SSH 隧道（系统远程登录）",
            "允许经组网隧道连接本机 SSH（沙盒合规）",
            "本机 SSH 端口",
            "打开系统设置 · 远程登录",
            "包含本机 SSH（系统远程登录）",
            "本机 SSH",
            "本机 SSH 已开放",
            "经 SSH 连接",
            "本机 SSH 隧道",
            "本机 SSH（经组网隧道）",
            "开启经组网隧道连接本机 SSH 需要验证你的 Mac 管理员/登录身份",
            "修改本机 SSH 隧道端口需要验证你的 Mac 管理员/登录身份",
        ]
        for key in requiredKeys {
            let entry = try XCTUnwrap(strings[key], "Missing Localizable.xcstrings key: \(key)")
            let locs = try XCTUnwrap(entry["localizations"] as? [String: [String: Any]])
            let en = ((locs["en"]?["stringUnit"] as? [String: Any])?["value"] as? String) ?? ""
            let zh = ((locs["zh-Hans"]?["stringUnit"] as? [String: Any])?["value"] as? String) ?? ""
            XCTAssertFalse(en.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, "Empty en translation for \(key)")
            XCTAssertFalse(zh.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, "Empty zh-Hans translation for \(key)")
        }
    }
}

// MARK: - Test Doubles

private final class HostSSHAuthBox: @unchecked Sendable {
    private let lock = NSLock()
    var approved: Bool
    var nextError: Error?
    private var recorded: [String] = []

    init(approved: Bool) { self.approved = approved }

    var prompts: [String] { lock.withLock { recorded } }

    func authenticate(reason: String) throws -> Bool {
        let (ok, err): (Bool, Error?) = lock.withLock {
            recorded.append(reason)
            return (approved, nextError)
        }
        if let err { throw err }
        return ok
    }
}

private final class HostSSHStubMeshIPCClient: MeshIPCClientProtocol, @unchecked Sendable {
    private let lock = NSLock()
    var statusToReturn = MeshDaemonStatus(
        running: true,
        loggedIn: true,
        serverUrl: "https://api.sshmon.com",
        signalConnected: true,
        selfNodeId: "node-local-test"
    )
    var probeResult = MeshHostSSHProbeResult(reachable: true, port: 22, banner: "SSH-2.0-OpenSSH_9.8", error: "")
    private(set) var policyPutCount = 0
    private(set) var lastProbedPort: Int?
    private(set) var createdShares: [MeshCreateShareRequest] = []

    func status(timeout: TimeInterval) async throws -> MeshDaemonStatus { lock.withLock { statusToReturn } }
    func login(serverURL: String, username: String, password: String, deviceName: String, timeout: TimeInterval) async throws -> MeshDaemonStatus { lock.withLock { statusToReturn } }
    func register(serverURL: String, username: String, password: String, deviceName: String, timeout: TimeInterval) async throws -> MeshDaemonStatus { lock.withLock { statusToReturn } }
    func logout(timeout: TimeInterval) async throws -> MeshDaemonStatus { lock.withLock { statusToReturn } }

    func updateSelfPolicy(_ policy: MeshNodeSelfPolicy, timeout: TimeInterval) async throws -> MeshDaemonStatus {
        lock.withLock {
            policyPutCount += 1
            statusToReturn.selfPolicy = policy
            return statusToReturn
        }
    }

    func createShare(_ createRequest: MeshCreateShareRequest, timeout: TimeInterval) async throws -> MeshShareCodeInfo {
        lock.withLock {
            createdShares.append(createRequest)
            return MeshShareCodeInfo(
                id: "share-test-1",
                code: "AT-TEST-1234",
                shareUrl: "airtty://share/AT-TEST-1234",
                nodeId: createRequest.nodeId,
                allowHostMetrics: createRequest.allowHostMetrics,
                allowHostPTY: createRequest.allowHostPTY,
                subnetPolicy: createRequest.subnetPolicy,
                allowHostSSH: createRequest.allowHostSSH,
                hostSSHPort: createRequest.hostSSHPort
            )
        }
    }

    func revokeShare(shareID: String, timeout: TimeInterval) async throws {}
    func revokeGrant(grantID: String, timeout: TimeInterval) async throws {}
    func redeemShare(serverURL: String, code: String, timeout: TimeInterval) async throws -> MeshShareGrantInfo {
        MeshShareGrantInfo(id: "g-1", code: code, nodeId: "node-g")
    }
    func pingPeer(nodeID: String, timeout: TimeInterval) async throws -> MeshPeerRuntimeStatus {
        MeshPeerRuntimeStatus(node: MeshNodeInfo(id: nodeID, name: "Peer", online: true), linkType: .direct, rttMillis: 5)
    }
    func refreshPeers(timeout: TimeInterval) async throws -> MeshDaemonStatus { lock.withLock { statusToReturn } }
    func reportSnapshots(_ request: MeshSnapshotReportRequest, timeout: TimeInterval) async throws -> MeshSnapshotReportResponse {
        MeshSnapshotReportResponse(ok: true, nextIntervalSeconds: 15)
    }
    func createWatchToken(timeout: TimeInterval) async throws -> MeshWatchTokenResponse {
        MeshWatchTokenResponse(token: "smw_test", createdAt: "2026-11-30T00:00:00Z")
    }
    func probeHostSSH(port: Int, timeout: TimeInterval) async throws -> MeshHostSSHProbeResult {
        lock.withLock {
            lastProbedPort = port
            return probeResult
        }
    }
}

private final class HostSSHMockInProcessBackend: SSHInProcessCoreBackend, @unchecked Sendable {
    private let lock = NSLock()
    private(set) var lastMethod: String?
    private(set) var lastPath: String?

    func initialize(stateDirectory: String) throws {}

    func meshCall(requestJSON: String) -> String {
        if let data = requestJSON.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            lock.withLock {
                lastMethod = obj["method"] as? String
                lastPath = obj["path"] as? String
            }
        }
        return #"{"ok":true,"statusCode":200,"body":{"reachable":true,"port":2222,"banner":"SSH-2.0-OpenSSH_9.9","error":""}}"#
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
