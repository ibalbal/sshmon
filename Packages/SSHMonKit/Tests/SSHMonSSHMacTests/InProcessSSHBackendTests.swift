import CryptoKit
import Darwin
import Foundation
import XCTest
@testable import SSHMonCore
@testable import SSHMonSSHMac

final class InProcessSSHBackendTests: XCTestCase {
    override func tearDown() {
        SSHInProcessCoreRegistry.shared.backend = nil
        super.tearDown()
    }

    // MARK: - 1. Keychain Key Vault, Security-Scoped Bookmark & Payload Wiring

    func testKeychainPrivateKeyVaultAndBookmarkResolutionInPayload() throws {
        let store = InMemoryInProcessCredentials()
        let serverID = UUID()
        let pem = "-----BEGIN OPENSSH PRIVATE KEY-----\nKEYCHAIN-SECRET-TEST\n-----END OPENSSH PRIVATE KEY-----\n"
        try store.saveSSHPrivateKey(pem, for: serverID)
        XCTAssertEqual(try store.readSSHPrivateKey(for: serverID), pem)

        let kcPath = ServerDefinition.keychainPrivateKeyPath(for: serverID)
        let config = SSHConnectionConfiguration(
            identifier: serverID.uuidString,
            host: "10.10.0.5",
            username: "deploy",
            port: 22,
            authentication: .privateKey,
            identityFile: kcPath,
            usesSSHConfig: false,
            engineMode: .native
        )
        XCTAssertNoThrow(try SSHArguments.validate(config))
        XCTAssertEqual(store.resolvePrivateKeyPEM(for: config), pem)

        let payload = NativeSSHConnectionPayload.from(configuration: config, credentialStore: store)
        XCTAssertEqual(payload.privateKeyPEM, pem)
        XCTAssertNil(payload.privateKeyPath, "keychain:// path must never be sent to Go as a filesystem path")

        // Bookmark fallback resolves PEM directly and clears privateKeyPath
        let tmpDir = URL(fileURLWithPath: "/tmp/sm-bm-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let keyURL = tmpDir.appendingPathComponent("id_bookmark")
        let bookmarkPEM = "-----BEGIN OPENSSH PRIVATE KEY-----\nBOOKMARK-KEY\n-----END OPENSSH PRIVATE KEY-----\n"
        try Data(bookmarkPEM.utf8).write(to: keyURL)
        let bookmarkData = try keyURL.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
        let bookmarkConfig = SSHConnectionConfiguration(
            identifier: "srv-bm",
            host: "10.10.0.6",
            username: "deploy",
            authentication: .privateKey,
            identityFile: keyURL.path,
            usesSSHConfig: false,
            engineMode: .native,
            privateKeyBookmarkBase64: bookmarkData.base64EncodedString()
        )
        let bmPayload = NativeSSHConnectionPayload.from(configuration: bookmarkConfig, credentialStore: store)
        XCTAssertEqual(bmPayload.privateKeyPEM, bookmarkPEM)
        XCTAssertNil(bmPayload.privateKeyPath)

        try store.deleteSSHPrivateKey(for: serverID)
        XCTAssertNil(try store.readSSHPrivateKey(for: serverID))
    }

    // MARK: - 2. InProcessSSHClient Actions & PromptBridge & Coordinator Exec/Reset

    func testInProcessSSHClientActionsPromptBridgeAndCoordinatorExecReset() async throws {
        let mock = MockInProcessCoreBackend()
        SSHInProcessCoreRegistry.shared.backend = mock
        XCTAssertTrue(SSHInProcessCoreRegistry.shared.isAvailable)

        let client = try InProcessSSHClient.current()

        // generateEd25519Key with savePath "" (Keychain-only)
        let key = try await client.generateEd25519Key(comment: "mas@sshmon")
        XCTAssertEqual(key.fingerprint, "SHA256:InProcKeyFP")
        XCTAssertEqual(mock.lastActionPayload("generateSSHKey")?["savePath"] as? String, "")

        // syncPortForwards & listPortForwards
        let rule = SSHPortForwardRule(label: "DB", kind: .local, bindHost: "127.0.0.1", bindPort: 5432, targetHost: "127.0.0.1", targetPort: 5432)
        let synced = try await client.syncPortForwards(serverID: "srv-1", rules: [rule])
        XCTAssertEqual(synced.first?.state, .active)
        let listed = try await client.listPortForwards(serverID: "srv-1")
        XCTAssertEqual(listed.first?.activeConnections, 4)

        // disconnect & meshControl
        try await client.disconnect(serverID: "srv-1")
        XCTAssertEqual(mock.lastActionPayload("disconnectSSH")?["serverId"] as? String, "srv-1")

        let ctrl = try await client.meshControl(method: "GET", path: "/v1/status")
        XCTAssertTrue(ctrl.ok)
        XCTAssertEqual(ctrl.statusCode, 200)

        // Verify InProcessMeshControlResponse decodes nested JSON object body (Go json.RawMessage shape)
        let nestedGoPayload = #"{"ok":true,"statusCode":200,"body":{"loggedIn":true,"serverUrl":"https://mesh.example.com","peers":[]},"error":""}"#
        let decodedNested = try MeshJSON.makeDecoder().decode(InProcessMeshControlResponse.self, from: Data(nestedGoPayload.utf8))
        XCTAssertTrue(decodedNested.ok)
        XCTAssertEqual(decodedNested.statusCode, 200)
        let decodedStatus = try MeshJSON.makeDecoder().decode(MeshDaemonStatus.self, from: Data(decodedNested.body.utf8))
        XCTAssertTrue(decodedStatus.loggedIn)
        XCTAssertEqual(decodedStatus.serverUrl, "https://mesh.example.com")

        // testConnection + deployPublicKey with PromptBridge (hostTrust + password + OTP)
        let store = InMemoryInProcessCredentials()
        let tempDir = URL(fileURLWithPath: "/tmp/sm-inproc-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let khURL = tempDir.appendingPathComponent("known_hosts")

        var config = SSHConnectionConfiguration(
            identifier: "srv-inproc-1",
            host: "10.0.0.42",
            username: "ops",
            port: 2222,
            authentication: .password,
            usesSSHConfig: false,
            engineMode: .native
        )
        config.knownHostsPath = khURL.path

        let report = try await {
            mock.enableMockPrompts = true
            return try await client.testConnection(
                configuration: config,
                credentialStore: store,
                interaction: { req in
                    switch req.kind {
                    case .hostTrust: return .approveHost
                    case .password: return .provide("top-secret-pw", remember: true)
                    case .oneTimeCode: return .provide("123456", remember: true)
                    default: return .cancel
                    }
                },
                timeout: 10
            )
        }()
        XCTAssertTrue(report.ok)
        XCTAssertEqual(mock.promptResponseCount, 3)
        XCTAssertEqual(mock.promptResponse(for: "ip-pw")?["remember"] as? Bool, true)
        XCTAssertEqual(mock.promptResponse(for: "ip-otp")?["remember"] as? Bool, false)
        XCTAssertEqual(store.count, 1)

        let deploy = try await client.deployPublicKey(configuration: config, publicKey: key.publicKey, credentialStore: store)
        XCTAssertTrue(deploy.ok)
        XCTAssertTrue(deploy.alreadyInstalled)

        // SSHCoordinator.run uses backend.execScript with ZERO helper executable!
        let missingHelper = tempDir.appendingPathComponent("nonexistent-askpass")
        let coordinator = SSHCoordinator(helperURL: missingHelper, credentialStore: store)
        let execResult = try await coordinator.run(configuration: config, script: "uname -a", timeout: 15) { _ in .cancel }
        XCTAssertEqual(execResult.exitCode, 0)
        XCTAssertEqual(execResult.standardOutput, "inproc-exec-ok")

        // SSHCoordinator.resetHostTrust calls resetKnownHost + pure-Swift known_hosts removal (plain + hashed |1|)
        let salt = Data("0123456789abcdef".utf8)
        let hashedMAC = HMAC<Insecure.SHA1>.authenticationCode(for: Data("[10.0.0.42]:2222".utf8), using: SymmetricKey(data: salt))
        let hashedHost = "|1|\(salt.base64EncodedString())|\(Data(hashedMAC).base64EncodedString())"
        let khSeed = """
        [10.0.0.42]:2222 ssh-ed25519 AAAAC3NzaPlain
        \(hashedHost) ssh-ed25519 AAAAC3NzaHashed
        @revoked [10.0.0.42]:2222 ssh-ed25519 AAAAC3NzaRevoked
        @cert-authority [10.0.0.42]:2222 ssh-ed25519 AAAAC3NzaAuthority
        keep.example.com ssh-ed25519 AAAAC3NzaKeep
        """
        try Data(khSeed.utf8).write(to: khURL)
        try await coordinator.resetHostTrust(configuration: config, includeUserKnownHosts: false)
        XCTAssertEqual(mock.lastActionPayload("resetKnownHost")?["host"] as? String, "10.0.0.42")
        XCTAssertEqual(mock.lastActionPayload("resetKnownHost")?["port"] as? Int, 2222)
        let remaining = try String(contentsOf: khURL, encoding: .utf8)
        XCTAssertFalse(remaining.contains("AAAAC3NzaPlain"))
        XCTAssertFalse(remaining.contains("AAAAC3NzaHashed"))
        XCTAssertTrue(remaining.contains("@revoked [10.0.0.42]:2222 ssh-ed25519 AAAAC3NzaRevoked"))
        XCTAssertTrue(remaining.contains("@cert-authority [10.0.0.42]:2222 ssh-ed25519 AAAAC3NzaAuthority"))
        XCTAssertTrue(remaining.contains("keep.example.com"))
    }

    // MARK: - 3. InProcessSSHMonitorRunner & Peer Self-Host Monitoring

    func testInProcessMonitorRunnerDecodesSM2AndForwardsSetDetailActive() async throws {
        let mock = MockInProcessCoreBackend()
        SSHInProcessCoreRegistry.shared.backend = mock

        let tempDir = URL(fileURLWithPath: "/tmp/sm-mon-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        var config = SSHConnectionConfiguration(
            identifier: "srv-mon-1",
            host: "10.0.0.60",
            username: "monitor",
            port: 22,
            authentication: .password,
            usesSSHConfig: false,
            engineMode: .native
        )
        config.knownHostsPath = tempDir.appendingPathComponent("known_hosts").path

        let tab = "\t"
        let basicFrame = #"SM2\#(tab){"kind":"basic","bootID":"boot-ip-1","uptime":99.0,"sequence":1,"hostname":"inproc-box","operatingSystem":"Debian 12","kernel":"Linux 6.6","coreCount":8,"cpuPercent":22.5,"load":"0.50 0.40 0.30","memory":["MemTotal: 16777216 kB","MemAvailable: 8388608 kB"],"network":["eth0: 100 1 0 0 0 0 0 0 200 2 0 0 0 0 0 0"]}"#
        mock.enqueueCollectorPoll(#"{"state":"streaming","lines":[\#(Self.jsonQuote(basicFrame))]}"#)
        mock.enqueueCollectorPoll(#"{"state":"stopped"}"#)

        let box = InProcessMonitorBox()
        let runnerBox = RunnerRefBox()
        let runner = try InProcessSSHMonitorRunner(
            configuration: config,
            backend: mock,
            credentialStore: InMemoryInProcessCredentials(),
            detailInitiallyActive: true,
            onFirstFrame: {
                box.markFirst()
                runnerBox.runner?.setDetailActive(false)
                runnerBox.runner?.setDetailActive(true)
            },
            onSnapshot: { box.record($0) },
            interaction: { _ in .cancel }
        )
        runnerBox.runner = runner
        let result = try runner.execute()
        XCTAssertEqual(result.exitCode, 0)
        XCTAssertEqual(box.firstCount, 1)
        XCTAssertEqual(box.latestHostname, "inproc-box")
        XCTAssertTrue(mock.stoppedCollectorHandles.contains(101))
        XCTAssertEqual(mock.collectorDetailEvents.map(\.1), [false, true])

        // Verify monitor collector explicitly requests bulk pool lane and avoids tight idle polling.
        let startReqData = try XCTUnwrap(mock.startCollectorRequests.first?.data(using: .utf8))
        let startReqObj = try XCTUnwrap(JSONSerialization.jsonObject(with: startReqData) as? [String: Any])
        let connObj = try XCTUnwrap(startReqObj["connection"] as? [String: Any])
        XCTAssertEqual(connObj["poolLane"] as? String, "bulk")
        XCTAssertEqual(mock.pollCollectorTimeouts.first, 1_500)

        // Also verify SSHCoordinator.monitorPeerSelfInProcess
        mock.enqueueCollectorPoll(#"{"state":"streaming","lines":[\#(Self.jsonQuote(basicFrame))]}"#)
        mock.enqueueCollectorPoll(#"{"state":"stopped"}"#)
        let peerBox = InProcessMonitorBox()
        let coordinator = SSHCoordinator(helperURL: tempDir.appendingPathComponent("missing"))
        let peerResult = try await coordinator.monitorPeerSelfInProcess(
            peerNodeID: "node-12345678",
            timeoutSeconds: 15,
            onFirstFrame: { peerBox.markFirst() },
            onSnapshot: { peerBox.record($0) }
        )
        XCTAssertEqual(peerResult.exitCode, 0)
        XCTAssertEqual(peerBox.firstCount, 1)
        XCTAssertEqual(peerBox.latestHostname, "inproc-box")
    }

    // MARK: - Helpers

    private static func jsonQuote(_ value: String) -> String {
        let encoded = (try? JSONEncoder().encode(value)) ?? Data("\"\"".utf8)
        return String(decoding: encoded, as: UTF8.self)
    }
}

final class MockInProcessCoreBackend: SSHInProcessCoreBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var actions: [String: [String: Any]] = [:]
    private var _enableMockPrompts = false
    private var deliveredPrompts = false
    private var promptResponses: [String: [String: Any]] = [:]
    private var collectorPolls: [String] = []
    private var _startCollectorRequests: [String] = []
    private var _pollCollectorTimeouts: [Int32] = []
    private var _stoppedCollectorHandles: [Int64] = []
    private var _collectorDetailEvents: [(Int64, Bool)] = []

    var onCollectorStarted: (@Sendable (Int64) -> Void)?
    var sftpProvider: (@Sendable (String) throws -> Int32)?
    var enableMockPrompts: Bool {
        get { lock.withLock { _enableMockPrompts } }
        set { lock.withLock { _enableMockPrompts = newValue } }
    }

    var startCollectorRequests: [String] { lock.withLock { _startCollectorRequests } }
    var pollCollectorTimeouts: [Int32] { lock.withLock { _pollCollectorTimeouts } }
    var stoppedCollectorHandles: [Int64] { lock.withLock { _stoppedCollectorHandles } }
    var collectorDetailEvents: [(Int64, Bool)] { lock.withLock { _collectorDetailEvents } }
    var promptResponseCount: Int { lock.withLock { promptResponses.count } }

    func lastActionPayload(_ action: String) -> [String: Any]? { lock.withLock { actions[action] } }
    func promptResponse(for id: String) -> [String: Any]? { lock.withLock { promptResponses[id] } }
    func enqueueCollectorPoll(_ json: String) { lock.withLock { collectorPolls.append(json) } }

    func initialize(stateDirectory: String) throws {}

    func meshCall(requestJSON: String) -> String {
        let obj = (try? JSONSerialization.jsonObject(with: Data(requestJSON.utf8)) as? [String: Any]) ?? [:]
        let action = obj["action"] as? String ?? ""
        lock.withLock { actions[action] = obj }

        switch action {
        case "generateSSHKey":
            return #"{"ok":true,"publicKey":"ssh-ed25519 AAAATest mas@sshmon","privateKeyPEM":"PEM-BODY","privateKeyPath":"","publicKeyPath":"","fingerprint":"SHA256:InProcKeyFP","comment":"mas@sshmon"}"#
        case "syncPortForwards":
            return #"{"ok":true,"serverId":"srv-1","statuses":[{"ruleId":"r-1","state":"active","boundAddress":"127.0.0.1:5432","activeConnections":1,"error":""}]}"#
        case "listPortForwards":
            return #"{"ok":true,"serverId":"srv-1","statuses":[{"ruleId":"r-1","state":"active","boundAddress":"127.0.0.1:5432","activeConnections":4,"error":""}]}"#
        case "disconnectSSH":
            return #"{"ok":true,"closed":true}"#
        case "resetKnownHost":
            return #"{"ok":true,"removed":true}"#
        case "meshControl":
            return #"{"ok":true,"statusCode":200,"body":"{\"loggedIn\":false}","error":""}"#
        case "pollSSHPrompts":
            let deliver = lock.withLock { () -> Bool in
                guard _enableMockPrompts, !deliveredPrompts else { return false }
                deliveredPrompts = true
                return true
            }
            if deliver {
                return """
                {"ok":true,"prompts":[
                  {"promptId":"ip-host","sessionId":"s-1","kind":"hostKeyUnknown","host":"10.0.0.42","port":2222,"username":"ops","algorithm":"ssh-ed25519","fingerprint":"SHA256:MockFP","title":"首次连接","instruction":"","promptText":"确认指纹","echo":false},
                  {"promptId":"ip-pw","sessionId":"s-1","kind":"password","host":"10.0.0.42","port":2222,"username":"ops","algorithm":"","fingerprint":"","title":"","instruction":"","promptText":"Password:","echo":false},
                  {"promptId":"ip-otp","sessionId":"s-1","kind":"oneTimeCode","host":"10.0.0.42","port":2222,"username":"ops","algorithm":"","fingerprint":"","title":"2FA","instruction":"OTP","promptText":"Code:","echo":true}
                ]}
                """
            }
            return #"{"ok":true,"prompts":[]}"#
        case "respondSSHPrompt":
            if let pid = obj["promptId"] as? String {
                lock.withLock { promptResponses[pid] = obj }
            }
            return #"{"ok":true}"#
        case "testSSH":
            let deadline = Date().addingTimeInterval(2)
            while promptResponseCount < 3 && Date() < deadline { Thread.sleep(forTimeInterval: 0.01) }
            return #"{"ok":true,"tcpConnectMs":8,"jumpConnectMs":0,"sshHandshakeMs":16,"totalMs":35,"serverVersion":"SSH-2.0-OpenSSH_9.7","hostKeyAlgorithm":"ssh-ed25519","hostKeyFingerprint":"SHA256:MockFP","availableAuthMethods":["password","keyboard-interactive"],"authenticated":true,"remoteSystemSummary":"Linux 6.8","failedStage":"","error":"","stages":[]}"#
        case "deploySSHKey":
            return #"{"ok":true,"alreadyInstalled":true,"fingerprint":"SHA256:InProcKeyFP","message":"公钥已存在"}"#
        default:
            return #"{"ok":false,"error":"unknown action"}"#
        }
    }

    func respondPrompt(promptID: String, approved: Bool) -> Bool { true }

    func startCollector(requestJSON: String) -> Int64 {
        lock.withLock { _startCollectorRequests.append(requestJSON) }
        let handle: Int64 = 101
        if let hook = onCollectorStarted {
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.02) { hook(handle) }
        }
        return handle
    }

    func pollCollector(handle: Int64, timeoutMs: Int32) -> String {
        lock.withLock { _pollCollectorTimeouts.append(timeoutMs) }
        let next = lock.withLock { () -> String? in
            guard !collectorPolls.isEmpty else { return nil }
            return collectorPolls.removeFirst()
        }
        if let next { return next }
        Thread.sleep(forTimeInterval: 0.03)
        return #"{"state":"stopped"}"#
    }

    func setCollectorDetail(handle: Int64, detailActive: Bool) -> Bool {
        lock.withLock { _collectorDetailEvents.append((handle, detailActive)) }
        return true
    }

    func stopCollector(handle: Int64) {
        lock.withLock { _stoppedCollectorHandles.append(handle) }
    }

    func execScript(requestJSON: String) -> String {
        #"{"ok":true,"stdout":"inproc-exec-ok","stderr":"","exitCode":0,"error":""}"#
    }

    func openSFTPFD(requestJSON: String) throws -> Int32 {
        guard let provider = sftpProvider else { throw InProcessSSHError.bridgeError("no sftp provider") }
        return try provider(requestJSON)
    }
}

final class InMemoryInProcessCredentials: CredentialsStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: String] = [:]
    var count: Int { lock.withLock { storage.count } }
    func read(reference: String) throws -> String? { lock.withLock { storage[reference] } }
    func save(_ secret: String, reference: String) throws { lock.withLock { storage[reference] = secret } }
    func delete(reference: String) throws { lock.withLock { _ = storage.removeValue(forKey: reference) } }
    func delete(prefix: String) throws { lock.withLock { storage = storage.filter { !$0.key.hasPrefix(prefix) } } }
}

private final class InProcessMonitorBox: @unchecked Sendable {
    private let lock = NSLock()
    private var first = 0
    private var hostname: String?
    func markFirst() { lock.withLock { first += 1 } }
    func record(_ snap: LinuxMetricsSnapshot) { lock.withLock { hostname = snap.host?.hostname } }
    var firstCount: Int { lock.withLock { first } }
    var latestHostname: String? { lock.withLock { hostname } }
}

private final class RunnerRefBox: @unchecked Sendable {
    private let lock = NSLock()
    private weak var _runner: InProcessSSHMonitorRunner?
    var runner: InProcessSSHMonitorRunner? {
        get { lock.withLock { _runner } }
        set { lock.withLock { _runner = newValue } }
    }
}
