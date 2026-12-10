import Darwin
import Foundation
import XCTest
@testable import SSHMonCore
@testable import SSHMonSSHMac

final class HybridSSHEngineTests: XCTestCase {
    // MARK: - 1. SSHEngineMode & ServerDefinition Legacy Compatibility

    func testServerDefinitionLegacyDecodingPreservesSystemOpenSSHForSSHConfigAgentOnly() throws {
        // Legacy host using ~/.ssh/config + .agent + no privateKeyPath/jump/peer -> .systemOpenSSH
        let legacyAliasJSON = """
        {
          "id": "11111111-1111-1111-1111-111111111111",
          "name": "corp-alias",
          "host": "prod-bastion",
          "authentication": "agent",
          "usesSSHConfig": true
        }
        """
        let legacyAlias = try JSONDecoder().decode(ServerDefinition.self, from: Data(legacyAliasJSON.utf8))
        XCTAssertEqual(legacyAlias.sshEngineMode, .systemOpenSSH)
        XCTAssertEqual(legacyAlias.portForwards, [])

        // Legacy direct password host (no sshEngineMode field) -> .native
        let legacyPasswordJSON = """
        {
          "id": "22222222-2222-2222-2222-222222222222",
          "name": "direct-pw",
          "host": "10.0.0.10",
          "username": "ubuntu",
          "authentication": "password",
          "usesSSHConfig": false
        }
        """
        let legacyPassword = try JSONDecoder().decode(ServerDefinition.self, from: Data(legacyPasswordJSON.utf8))
        XCTAssertEqual(legacyPassword.sshEngineMode, .native)

        // Legacy private key host -> .native
        let legacyKeyJSON = """
        {
          "id": "33333333-3333-3333-3333-333333333333",
          "host": "10.0.0.11",
          "username": "deploy",
          "authentication": "privateKey",
          "privateKeyPath": "~/.ssh/id_ed25519",
          "usesSSHConfig": true
        }
        """
        let legacyKey = try JSONDecoder().decode(ServerDefinition.self, from: Data(legacyKeyJSON.utf8))
        XCTAssertEqual(legacyKey.sshEngineMode, .native)

        // Legacy jump-channel host with agent + usesSSHConfig=true -> .native
        let legacyJumpJSON = """
        {
          "id": "44444444-4444-4444-4444-444444444444",
          "host": "10.1.0.5",
          "username": "ops",
          "authentication": "agent",
          "usesSSHConfig": true,
          "jumpChannelID": "55555555-5555-5555-5555-555555555555"
        }
        """
        let legacyJump = try JSONDecoder().decode(ServerDefinition.self, from: Data(legacyJumpJSON.utf8))
        XCTAssertEqual(legacyJump.sshEngineMode, .native)

        // Explicit sshEngineMode always wins even on ssh-config + agent hosts
        let explicitNativeJSON = """
        {
          "id": "66666666-6666-6666-6666-666666666666",
          "host": "prod-bastion",
          "authentication": "agent",
          "usesSSHConfig": true,
          "sshEngineMode": "native"
        }
        """
        let explicitNative = try JSONDecoder().decode(ServerDefinition.self, from: Data(explicitNativeJSON.utf8))
        XCTAssertEqual(explicitNative.sshEngineMode, .native)

        // Round-trip ServerDefinition with portForwards and sshConfiguration propagation
        let rule = SSHPortForwardRule(
            label: "Postgres",
            kind: .local,
            bindHost: "127.0.0.1",
            bindPort: 5432,
            targetHost: "127.0.0.1",
            targetPort: 5432
        )
        let def = ServerDefinition(
            name: "db-01",
            host: "10.0.0.20",
            port: 2222,
            username: "postgres",
            authentication: .password,
            usesSSHConfig: false,
            sshEngineMode: .native,
            portForwards: [rule]
        )
        let roundTripped = try JSONDecoder().decode(ServerDefinition.self, from: JSONEncoder().encode(def))
        XCTAssertEqual(roundTripped, def)
        let sshConfig = roundTripped.sshConfiguration()
        XCTAssertEqual(sshConfig.engineMode, .native)
        XCTAssertEqual(sshConfig.portForwards, [rule])
        XCTAssertEqual(SSHEngineMode.native.displayName, "内建原生引擎")
        XCTAssertEqual(SSHEngineMode.systemOpenSSH.displayName, "系统 OpenSSH")
        XCTAssertFalse(SSHEngineMode.native.subtitle.isEmpty)
        XCTAssertFalse(SSHEngineMode.systemOpenSSH.subtitle.isEmpty)
    }

    // MARK: - 2. SSHPortForwardRule Validation & CLI Summary

    func testPortForwardRuleValidationAndCLISummary() throws {
        let localRule = SSHPortForwardRule(
            label: "DB",
            kind: .local,
            bindHost: "127.0.0.1",
            bindPort: 5432,
            targetHost: "127.0.0.1",
            targetPort: 5432
        )
        XCTAssertNil(localRule.validationMessage)
        XCTAssertEqual(localRule.cliSummary, "-L 127.0.0.1:5432 -> 127.0.0.1:5432")

        let remoteRule = SSHPortForwardRule(
            label: "Webhook",
            kind: .remote,
            bindHost: "0.0.0.0",
            bindPort: 8443,
            targetHost: "::1",
            targetPort: 3000
        )
        XCTAssertNil(remoteRule.validationMessage)
        XCTAssertEqual(remoteRule.cliSummary, "-R 0.0.0.0:8443 -> [::1]:3000")

        let socksRule = SSHPortForwardRule(
            label: "SOCKS",
            kind: .dynamicSOCKS5,
            bindHost: "127.0.0.1",
            bindPort: 1080,
            targetHost: "",
            targetPort: 0
        )
        XCTAssertNil(socksRule.validationMessage)
        XCTAssertEqual(socksRule.cliSummary, "-D 127.0.0.1:1080")

        // Validation rejects invalid ports and unsafe hosts
        var badPort = localRule
        badPort.bindPort = 70_000
        XCTAssertNotNil(badPort.validationMessage)

        var badTargetPort = localRule
        badTargetPort.targetPort = 0
        XCTAssertNotNil(badTargetPort.validationMessage)

        var badHost = localRule
        badHost.bindHost = "-evil"
        XCTAssertNotNil(badHost.validationMessage)

        var missingTargetHost = remoteRule
        missingTargetHost.targetHost = "   "
        XCTAssertNotNil(missingTargetHost.validationMessage)

        // Resilient status decoding
        let statusJSON = #"{"ruleId":"r-1","state":"active","boundAddress":"127.0.0.1:5432","activeConnections":3}"#
        let status = try JSONDecoder().decode(SSHPortForwardStatus.self, from: Data(statusJSON.utf8))
        XCTAssertEqual(status.ruleId, "r-1")
        XCTAssertEqual(status.state, .active)
        XCTAssertEqual(status.boundAddress, "127.0.0.1:5432")
        XCTAssertEqual(status.activeConnections, 3)
        XCTAssertEqual(status.error, "")
    }

    // MARK: - 3. Probe Report & Keygen / Deploy JSON Decoding

    func testProbeReportAndKeygenDeployDecoding() throws {
        let reportJSON = """
        {
          "ok": true,
          "tcpConnectMs": 14,
          "jumpConnectMs": 0,
          "sshHandshakeMs": 42,
          "totalMs": 89,
          "serverVersion": "SSH-2.0-OpenSSH_9.6p1 Ubuntu-3ubuntu13",
          "hostKeyAlgorithm": "ssh-ed25519",
          "hostKeyFingerprint": "SHA256:AbCdEfGhIjKlMnOpQrStUvWxYz0123456789+/abcde",
          "availableAuthMethods": ["publickey", "keyboard-interactive", "password"],
          "authenticated": true,
          "remoteSystemSummary": "Linux 6.8.0-45-generic x86_64",
          "failedStage": "",
          "error": "",
          "stages": [
            {"name": "tcp", "label": "TCP 连接", "status": "ok", "durationMs": 14, "detail": "10.0.0.5:22"},
            {"name": "handshake", "label": "SSH 握手", "status": "ok", "durationMs": 42, "detail": "ssh-ed25519"},
            {"name": "auth", "label": "身份认证", "status": "ok", "durationMs": 19, "detail": "publickey"},
            {"name": "probe", "label": "远端探活", "status": "ok", "durationMs": 14, "detail": "Linux 6.8.0"}
          ]
        }
        """
        let report = try JSONDecoder().decode(SSHConnectionProbeReport.self, from: Data(reportJSON.utf8))
        XCTAssertTrue(report.ok)
        XCTAssertEqual(report.tcpConnectMs, 14)
        XCTAssertEqual(report.sshHandshakeMs, 42)
        XCTAssertEqual(report.totalMs, 89)
        XCTAssertEqual(report.hostKeyAlgorithm, "ssh-ed25519")
        XCTAssertEqual(report.availableAuthMethods, ["publickey", "keyboard-interactive", "password"])
        XCTAssertTrue(report.authenticated)
        XCTAssertEqual(report.stages.count, 4)
        XCTAssertEqual(report.stages.first?.id, "tcp")

        // Null Go slices decode safely as empty arrays
        let minimalFailJSON = #"{"ok":false,"failedStage":"tcp","error":"connection refused","availableAuthMethods":null,"stages":null}"#
        let failReport = try JSONDecoder().decode(SSHConnectionProbeReport.self, from: Data(minimalFailJSON.utf8))
        XCTAssertFalse(failReport.ok)
        XCTAssertEqual(failReport.failedStage, "tcp")
        XCTAssertEqual(failReport.availableAuthMethods, [])
        XCTAssertEqual(failReport.stages, [])

        // GeneratedSSHKeyInfo & SSHPublicKeyDeployResult
        let keyJSON = """
        {
          "publicKey": "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAITestKey user@mac",
          "privateKeyPEM": "-----BEGIN OPENSSH PRIVATE KEY-----\\nTEST\\n-----END OPENSSH PRIVATE KEY-----\\n",
          "privateKeyPath": "/Users/test/.ssh/id_ed25519_sshmon",
          "publicKeyPath": "/Users/test/.ssh/id_ed25519_sshmon.pub",
          "fingerprint": "SHA256:TestFingerprint123456",
          "comment": "user@mac"
        }
        """
        let keyInfo = try JSONDecoder().decode(GeneratedSSHKeyInfo.self, from: Data(keyJSON.utf8))
        XCTAssertTrue(keyInfo.publicKey.hasPrefix("ssh-ed25519 "))
        XCTAssertEqual(keyInfo.fingerprint, "SHA256:TestFingerprint123456")
        XCTAssertEqual(keyInfo.comment, "user@mac")

        let deployJSON = #"{"ok":true,"alreadyInstalled":true,"fingerprint":"SHA256:TestFingerprint123456","message":"公钥已存在"}"#
        let deployResult = try JSONDecoder().decode(SSHPublicKeyDeployResult.self, from: Data(deployJSON.utf8))
        XCTAssertTrue(deployResult.ok)
        XCTAssertTrue(deployResult.alreadyInstalled)
        XCTAssertEqual(deployResult.message, "公钥已存在")
    }

    // MARK: - 4. One-Time Code Request Safety & NativeSSHProtocol Wire Encoding

    func testOneTimeCodeRequestIsNeverRememberedAndNeverAutofilled() {
        let otp = SSHAuthenticationRequest(
            kind: .oneTimeCode,
            prompt: "Verification code:",
            target: "ops@10.0.0.5",
            promptTitle: "二次身份验证",
            instruction: "请输入 Authenticator 6 位验证码",
            promptText: "Verification code:",
            echo: true
        )
        XCTAssertFalse(otp.canRemember)
        XCTAssertTrue(otp.echo)
        XCTAssertEqual(otp.promptTitle, "二次身份验证")
        XCTAssertEqual(otp.instruction, "请输入 Authenticator 6 位验证码")
        let pwSubmission = PasswordSubmission(host: "10.0.0.5", username: "ops", password: "secret", remember: true)
        XCTAssertNil(pwSubmission.response(for: otp))
    }

    func testNativeSSHConnectionPayloadEncodingAndCredentialResolution() throws {
        let store = InMemoryHybridCredentials()
        let jump = SSHJumpChannel(
            id: UUID(),
            name: "bastion",
            host: "jump.internal",
            port: 2200,
            username: "jumpuser",
            authentication: .password
        )
        var config = SSHConnectionConfiguration(
            identifier: "srv-hybrid-1",
            host: "10.20.0.5",
            username: "ubuntu",
            port: 2222,
            authentication: .privateKey,
            identityFile: "~/.ssh/id_ed25519",
            usesSSHConfig: false,
            useSavedCredentials: true,
            connectionTimeoutSeconds: 45,
            bypassTUN: true,
            engineMode: .native
        )
        config.jumpChannelID = jump.id
        config.jumpHost = jump
        config.knownHostsPath = "/tmp/test-known-hosts"

        // Save target passphrase + jump password using the same Keychain key scheme as OpenSSH
        let expandedKey = NSString(string: "~/.ssh/id_ed25519").expandingTildeInPath
        let targetPassphraseRef = SSHCredentialReference.make(config, prompt: "Enter passphrase for key '\(expandedKey)': ")
        try store.save("key-passphrase-123", reference: targetPassphraseRef)

        let jumpConfig = jump.configuration(useSavedCredentials: true, allowsInteraction: true, timeout: 45)
        let jumpPasswordRef = SSHCredentialReference.make(jumpConfig, prompt: "jumpuser@jump.internal's password: ")
        try store.save("jump-secret-456", reference: jumpPasswordRef)

        let payload = NativeSSHConnectionPayload.from(configuration: config, credentialStore: store)
        XCTAssertEqual(payload.serverId, "srv-hybrid-1")
        XCTAssertEqual(payload.host, "10.20.0.5")
        XCTAssertEqual(payload.port, 2222)
        XCTAssertEqual(payload.username, "ubuntu")
        XCTAssertEqual(payload.authMethod, "privateKey")
        XCTAssertEqual(payload.privateKeyPath, expandedKey)
        XCTAssertEqual(payload.passphrase, "key-passphrase-123")
        XCTAssertEqual(payload.knownHostsPath, "/tmp/test-known-hosts")
        XCTAssertEqual(payload.timeoutSeconds, 45)
        XCTAssertTrue(payload.bypassTUN)
        XCTAssertEqual(payload.jump?.host, "jump.internal")
        XCTAssertEqual(payload.jump?.port, 2200)
        XCTAssertEqual(payload.jump?.authMethod, "password")
        XCTAssertEqual(payload.jump?.password, "jump-secret-456")

        // Verify exact camelCase wire keys expected by mesh/sshcore
        let ticketReq = NativeSSHTicketRequest(
            kind: "monitor",
            connection: payload,
            script: "echo basic",
            basicScript: "echo basic",
            slowScript: "echo slow",
            detailInitiallyActive: true,
            cols: 120,
            rows: 40,
            term: "xterm-256color",
            promptSessionId: "sess-1"
        )
        let encoded = try MeshJSON.makeEncoder().encode(ticketReq)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertEqual(json["kind"] as? String, "monitor")
        XCTAssertEqual(json["basicScript"] as? String, "echo basic")
        XCTAssertEqual(json["slowScript"] as? String, "echo slow")
        XCTAssertEqual(json["detailInitiallyActive"] as? Bool, true)
        XCTAssertEqual(json["promptSessionId"] as? String, "sess-1")
        let connObj = try XCTUnwrap(json["connection"] as? [String: Any])
        XCTAssertEqual(connObj["serverId"] as? String, "srv-hybrid-1")
        XCTAssertEqual(connObj["authMethod"] as? String, "privateKey")
        XCTAssertEqual(connObj["bypassTUN"] as? Bool, true)

        // Ensure runtime-only overrides are NEVER encoded into SSHConnectionConfiguration JSON
        var secretConfig = config
        secretConfig.passwordOverride = "inline-secret-never-persisted"
        secretConfig.privateKeyPEMOverride = "-----BEGIN OPENSSH PRIVATE KEY-----"
        secretConfig.passphraseOverride = "inline-passphrase"
        let configJSON = String(decoding: try JSONEncoder().encode(secretConfig), as: UTF8.self)
        XCTAssertFalse(configJSON.contains("inline-secret-never-persisted"))
        XCTAssertFalse(configJSON.contains("BEGIN OPENSSH PRIVATE KEY"))
        XCTAssertFalse(configJSON.contains("inline-passphrase"))

        // Inline PEM override passes validator even without identityFile path
        var inlineOnly = SSHConnectionConfiguration(
            identifier: "inline-1",
            host: "10.0.0.5",
            username: "root",
            authentication: .privateKey,
            identityFile: nil,
            usesSSHConfig: false,
            privateKeyPEMOverride: "-----BEGIN OPENSSH PRIVATE KEY-----\nTEST\n-----END OPENSSH PRIVATE KEY-----\n"
        )
        XCTAssertNoThrow(try SSHConfigurationValidator.validate(inlineOnly))
        inlineOnly.privateKeyPEMOverride = nil
        XCTAssertThrowsError(try SSHConfigurationValidator.validate(inlineOnly))
    }
}

final class InMemoryHybridCredentials: CredentialsStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: String] = [:]

    var count: Int {
        lock.lock(); defer { lock.unlock() }
        return storage.count
    }

    func read(reference: String) throws -> String? {
        lock.lock(); defer { lock.unlock() }
        return storage[reference]
    }

    func save(_ secret: String, reference: String) throws {
        lock.lock(); defer { lock.unlock() }
        storage[reference] = secret
    }

    func delete(reference: String) throws {
        lock.lock(); defer { lock.unlock() }
        storage.removeValue(forKey: reference)
    }

    func delete(prefix: String) throws {
        lock.lock(); defer { lock.unlock() }
        storage = storage.filter { !$0.key.hasPrefix(prefix) }
    }
}
