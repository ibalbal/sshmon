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
            usesSSHConfig: false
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
            privateKeyBookmarkBase64: bookmarkData.base64EncodedString()
        )
        let bmPayload = NativeSSHConnectionPayload.from(configuration: bookmarkConfig, credentialStore: store)
        XCTAssertEqual(bmPayload.privateKeyPEM, bookmarkPEM)
        XCTAssertNil(bmPayload.privateKeyPath)

        try store.deleteSSHPrivateKey(for: serverID)
        XCTAssertNil(try store.readSSHPrivateKey(for: serverID))
    }

    // MARK: - 2. InProcessSSHClient Actions

    func testInProcessSSHClientActions() async throws {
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

        // Test and deploy with configured credentials.
        let tempDir = URL(fileURLWithPath: "/tmp/sm-inproc-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        var config = SSHConnectionConfiguration(
            identifier: "srv-inproc-1",
            host: "10.0.0.42",
            username: "ops",
            port: 2222,
            authentication: .password,
            usesSSHConfig: false
        )
        config.knownHostsPath = tempDir.appendingPathComponent("known_hosts").path
        config.passwordOverride = "configured-password"
        let report = try await client.testConnection(configuration: config, timeout: 10)
        XCTAssertTrue(report.ok)
        let configuredPayload = mock.lastActionPayload("testSSH")?["connection"] as? [String: Any]
        XCTAssertEqual(configuredPayload?["password"] as? String, "configured-password")

        let deploy = try await client.deployPublicKey(configuration: config, publicKey: key.publicKey)
        XCTAssertTrue(deploy.ok)
        XCTAssertTrue(deploy.alreadyInstalled)
    }
}

final class MockInProcessCoreBackend: SSHInProcessCoreBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var actions: [String: [String: Any]] = [:]
    func lastActionPayload(_ action: String) -> [String: Any]? { lock.withLock { actions[action] } }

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
        case "meshControl":
            return #"{"ok":true,"statusCode":200,"body":"{\"loggedIn\":false}","error":""}"#
        case "testSSH":
            return #"{"ok":true,"tcpConnectMs":8,"jumpConnectMs":0,"sshHandshakeMs":16,"totalMs":35,"serverVersion":"SSH-2.0-OpenSSH_9.7","hostKeyAlgorithm":"ssh-ed25519","hostKeyFingerprint":"SHA256:MockFP","availableAuthMethods":["password","keyboard-interactive"],"authenticated":true,"remoteSystemSummary":"Linux 6.8","failedStage":"","error":"","stages":[]}"#
        case "deploySSHKey":
            return #"{"ok":true,"alreadyInstalled":true,"fingerprint":"SHA256:InProcKeyFP","message":"公钥已存在"}"#
        default:
            return #"{"ok":false,"error":"unknown action"}"#
        }
    }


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
    func read(reference: String) throws -> String? { lock.withLock { storage[reference] } }
    func save(_ secret: String, reference: String) throws { lock.withLock { storage[reference] = secret } }
    func delete(reference: String) throws { lock.withLock { _ = storage.removeValue(forKey: reference) } }
    func delete(prefix: String) throws { lock.withLock { storage = storage.filter { !$0.key.hasPrefix(prefix) } } }
}
