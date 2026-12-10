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

    func testInProcessSSHClientActionsPromptBridgeAndHostTrustReset() async throws {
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

        // Reset bridged trust and remove the app's plain and hashed known_hosts entries.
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
        try await AirTTYHostCredentialMaintenance.shared.resetHostTrust(configuration: config, includeUserKnownHosts: false)
        XCTAssertEqual(mock.lastActionPayload("resetKnownHost")?["host"] as? String, "10.0.0.42")
        XCTAssertEqual(mock.lastActionPayload("resetKnownHost")?["port"] as? Int, 2222)
        let remaining = try String(contentsOf: khURL, encoding: .utf8)
        XCTAssertFalse(remaining.contains("AAAAC3NzaPlain"))
        XCTAssertFalse(remaining.contains("AAAAC3NzaHashed"))
        XCTAssertTrue(remaining.contains("@revoked [10.0.0.42]:2222 ssh-ed25519 AAAAC3NzaRevoked"))
        XCTAssertTrue(remaining.contains("@cert-authority [10.0.0.42]:2222 ssh-ed25519 AAAAC3NzaAuthority"))
        XCTAssertTrue(remaining.contains("keep.example.com"))
    }

}

final class MockInProcessCoreBackend: SSHInProcessCoreBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var actions: [String: [String: Any]] = [:]
    private var _enableMockPrompts = false
    private var deliveredPrompts = false
    private var promptResponses: [String: [String: Any]] = [:]

    var enableMockPrompts: Bool {
        get { lock.withLock { _enableMockPrompts } }
        set { lock.withLock { _enableMockPrompts = newValue } }
    }

    var promptResponseCount: Int { lock.withLock { promptResponses.count } }

    func lastActionPayload(_ action: String) -> [String: Any]? { lock.withLock { actions[action] } }
    func promptResponse(for id: String) -> [String: Any]? { lock.withLock { promptResponses[id] } }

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

    func startCollector(requestJSON: String) -> Int64 { -1 }
    func pollCollector(handle: Int64, timeoutMs: Int32) -> String { #"{"state":"stopped"}"# }
    func setCollectorDetail(handle: Int64, detailActive: Bool) -> Bool { false }
    func stopCollector(handle: Int64) {}

    func execScript(requestJSON: String) -> String {
        #"{"ok":true,"stdout":"inproc-exec-ok","stderr":"","exitCode":0,"error":""}"#
    }

    func openSFTPFD(requestJSON: String) throws -> Int32 {
        throw InProcessSSHError.backendUnavailable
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
