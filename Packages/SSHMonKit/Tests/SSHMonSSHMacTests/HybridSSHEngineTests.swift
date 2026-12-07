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

    // MARK: - 5. NativeSSHClient + PromptBridge Over Mock Unix Socket

    func testNativeSSHClientEndpointsAndPromptBridgeLifecycle() async throws {
        let state = NativeMockDaemonState()
        let server = MockUnixSocketPairServer { method, path, body in
            if method == "POST" && path == "/v1/ssh/keygen" {
                return .json(statusCode: 200, body: Data(#"{"publicKey":"ssh-ed25519 AAAATest user@sshmon","privateKeyPEM":"PEM","privateKeyPath":"/tmp/id_ed25519","publicKeyPath":"/tmp/id_ed25519.pub","fingerprint":"SHA256:KeyFP","comment":"user@sshmon"}"#.utf8))
            }
            if method == "POST" && path == "/v1/ssh/rtt" {
                return .json(statusCode: 200, body: Data(#"{"ok":true,"serverId":"srv-1","rttMs":17,"error":""}"#.utf8))
            }
            if method == "POST" && path == "/v1/ssh/forwards/sync" {
                return .json(statusCode: 200, body: Data(#"{"ok":true,"serverId":"srv-1","statuses":[{"ruleId":"r-1","state":"active","boundAddress":"127.0.0.1:5432","activeConnections":1,"error":""}]}"#.utf8))
            }
            if method == "GET" && path.hasPrefix("/v1/ssh/forwards/status?serverId=") {
                return .json(statusCode: 200, body: Data(#"{"ok":true,"serverId":"srv-1","statuses":[{"ruleId":"r-1","state":"active","boundAddress":"127.0.0.1:5432","activeConnections":2,"error":""}]}"#.utf8))
            }
            if method == "POST" && path == "/v1/ssh/disconnect" {
                return .json(statusCode: 200, body: Data(#"{"ok":true}"#.utf8))
            }
            if method == "GET" && path.hasPrefix("/v1/ssh/prompts/poll") {
                if state.takePromptDelivery() {
                    let payload = """
                    {"prompts":[
                      {"promptId":"p-host","sessionId":"s-1","kind":"hostKeyUnknown","host":"10.0.0.9","port":22,"username":"ops","algorithm":"ssh-ed25519","fingerprint":"SHA256:HostFP","title":"首次连接","instruction":"","promptText":"确认指纹","echo":false},
                      {"promptId":"p-pw","sessionId":"s-1","kind":"password","host":"10.0.0.9","port":22,"username":"ops","algorithm":"","fingerprint":"","title":"","instruction":"","promptText":"Password:","echo":false},
                      {"promptId":"p-otp","sessionId":"s-1","kind":"oneTimeCode","host":"10.0.0.9","port":22,"username":"ops","algorithm":"","fingerprint":"","title":"2FA","instruction":"Authenticator","promptText":"Code:","echo":true}
                    ]}
                    """
                    return .json(statusCode: 200, body: Data(payload.utf8))
                }
                return .json(statusCode: 200, body: Data(#"{"prompts":[]}"#.utf8))
            }
            if method == "POST" && path == "/v1/ssh/prompts/respond" {
                if let resp = try? JSONDecoder().decode(NativeSSHPromptRespondRequest.self, from: body) {
                    state.recordResponse(resp)
                }
                return .json(statusCode: 200, body: Data(#"{"ok":true}"#.utf8))
            }
            if method == "POST" && path == "/v1/ssh/test" {
                let deadline = Date().addingTimeInterval(2)
                while state.responseCount < 3 && Date() < deadline {
                    Thread.sleep(forTimeInterval: 0.01)
                }
                return .json(statusCode: 200, body: Data(#"{"ok":true,"tcpConnectMs":10,"jumpConnectMs":0,"sshHandshakeMs":20,"totalMs":50,"serverVersion":"SSH-2.0-OpenSSH_9.6","hostKeyAlgorithm":"ssh-ed25519","hostKeyFingerprint":"SHA256:HostFP","availableAuthMethods":["password","keyboard-interactive"],"authenticated":true,"remoteSystemSummary":"Linux 6.8","failedStage":"","error":"","stages":[]}"#.utf8))
            }
            return .json(statusCode: 404, body: Data(#"{"error":"not found"}"#.utf8))
        }

        let client = NativeSSHClient(connectionProvider: { _ in try server.connectClientFD() })
        let key = try await client.generateEd25519Key(comment: "user@sshmon")
        XCTAssertEqual(key.fingerprint, "SHA256:KeyFP")

        let rtt = try await client.measureRTT(serverID: "srv-1")
        XCTAssertTrue(rtt.ok)
        XCTAssertEqual(rtt.rttMs, 17)

        let synced = try await client.syncPortForwards(
            serverID: "srv-1",
            rules: [SSHPortForwardRule(bindPort: 5432, targetPort: 5432)]
        )
        XCTAssertEqual(synced.first?.state, .active)

        let listed = try await client.listPortForwards(serverID: "srv-1")
        XCTAssertEqual(listed.first?.activeConnections, 2)

        try await client.disconnect(serverID: "srv-1")

        // Test connection with PromptBridge handling hostKeyUnknown + password (remembered) + oneTimeCode (never remembered)
        let store = InMemoryHybridCredentials()
        var config = SSHConnectionConfiguration(
            identifier: "srv-prompt-1",
            host: "10.0.0.9",
            username: "ops",
            port: 22,
            authentication: .password,
            usesSSHConfig: false,
            engineMode: .native
        )
        config.knownHostsPath = "/tmp/sm-hybrid-known-hosts-\(UUID().uuidString.prefix(8))"
        defer { if let path = config.knownHostsPath { try? FileManager.default.removeItem(atPath: path) } }

        let report = try await client.testConnection(
            configuration: config,
            credentialStore: store,
            interaction: { req in
                switch req.kind {
                case .hostTrust:
                    return .approveHost
                case .password:
                    return .provide("hunter2-secret", remember: true)
                case .oneTimeCode:
                    return .provide("654321", remember: true)
                default:
                    return .cancel
                }
            },
            timeout: 10
        )
        XCTAssertTrue(report.ok)
        XCTAssertEqual(state.responseCount, 3)
        let responses = state.allResponses
        XCTAssertEqual(responses["p-host"]?.accepted, true)
        XCTAssertEqual(responses["p-pw"]?.secret, "hunter2-secret")
        XCTAssertEqual(responses["p-pw"]?.remember, true)
        XCTAssertEqual(responses["p-otp"]?.secret, "654321")
        XCTAssertEqual(responses["p-otp"]?.remember, false, "OTP codes must never be marked rememberable")

        // Verify password was saved in Keychain store under OpenSSH-compatible reference, and OTP was NOT saved
        let savedPayload = NativeSSHConnectionPayload.from(configuration: config, credentialStore: store)
        XCTAssertEqual(savedPayload.password, "hunter2-secret")
        XCTAssertEqual(store.count, 1)
    }

    // MARK: - 6. Native Monitor Runner, Exec Runner & Terminal Launcher

    func testNativeSSHMonitorExecAndTerminalLauncherKeepSecretsOutOfArgv() async throws {
        let tempDir = URL(fileURLWithPath: "/tmp/sm-nat-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let socketPath = tempDir.appendingPathComponent("control.sock").path
        let mockServer = MockUnixSocketPairServer { method, path, _ in
            if method == "POST" && path == "/v1/ssh/ticket" {
                return .json(statusCode: 200, body: Data(#"{"ticket":"tok-ephemeral-12345","expiresAt":"2030-01-01T00:00:00Z"}"#.utf8))
            }
            if method == "GET" && path.hasPrefix("/v1/ssh/prompts/poll") {
                return .json(statusCode: 200, body: Data(#"{"prompts":[]}"#.utf8))
            }
            return .json(statusCode: 200, body: Data(#"{"ok":true}"#.utf8))
        }
        let client = NativeSSHClient(socketPath: socketPath, connectionProvider: { _ in try mockServer.connectClientFD() })

        let mockNetd = tempDir.appendingPathComponent("sshmon-netd")
        let tab = "\t"
        let script = """
        #!/bin/sh
        if [ "$1" = "ssh-monitor" ] && [ "$2" = "--control-socket" ] && [ "$4" = "--ticket" ] && [ "$5" = "tok-ephemeral-12345" ]; then
          cat <<'EOF'
        SM2\(tab){"kind":"basic","bootID":"boot-nat-1","uptime":50.0,"sequence":1,"hostname":"native-box","operatingSystem":"Ubuntu 24.04","kernel":"Linux 6.8","coreCount":4,"cpuPercent":12.5,"load":"0.40 0.30 0.20","memory":["MemTotal: 8388608 kB","MemAvailable: 4194304 kB"],"network":["eth0: 100 1 0 0 0 0 0 0 200 2 0 0 0 0 0 0"]}
        EOF
          exit 0
        fi
        if [ "$1" = "ssh-exec" ] && [ "$4" = "--ticket" ] && [ "$5" = "tok-ephemeral-12345" ]; then
          printf 'native-exec-ok\\n'
          exit 0
        fi
        echo "unexpected args: $@" >&2
        exit 2
        """
        try Data(script.utf8).write(to: mockNetd)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: mockNetd.path)

        var config = SSHConnectionConfiguration(
            identifier: "srv-native-run",
            host: "10.0.0.50",
            username: "deploy",
            port: 22,
            authentication: .password,
            usesSSHConfig: false,
            meshControlSocket: socketPath,
            netdURL: mockNetd,
            engineMode: .native,
            passwordOverride: "super-secret-password-not-in-argv"
        )
        config.knownHostsPath = tempDir.appendingPathComponent("known_hosts").path

        let snapBox = NativeSnapshotBox()
        let monitorRunner = try NativeSSHMonitorRunner(
            configuration: config,
            netdURL: mockNetd,
            controlSocket: socketPath,
            credentialStore: InMemoryHybridCredentials(),
            detailInitiallyActive: true,
            onFirstFrame: { snapBox.markFirst() },
            onSnapshot: { snapBox.record($0) },
            interaction: { _ in .cancel },
            clientOverride: client
        )
        let monTicket = try await monitorRunner.prepareTicket()
        let monResult = try monitorRunner.execute(ticket: monTicket)
        XCTAssertEqual(monResult.exitCode, 0)
        XCTAssertEqual(snapBox.firstCount, 1)
        XCTAssertEqual(snapBox.latestHostname, "native-box")

        let execRunner = try NativeSSHExecRunner(
            configuration: config,
            netdURL: mockNetd,
            controlSocket: socketPath,
            script: "uname -a",
            timeout: 10,
            credentialStore: InMemoryHybridCredentials(),
            interaction: { _ in .cancel },
            clientOverride: client
        )
        let execTicket = try await execRunner.prepareTicket()
        let execResult = try execRunner.execute(ticket: execTicket)
        XCTAssertEqual(execResult.exitCode, 0)
        XCTAssertEqual(execResult.standardOutput.trimmingCharacters(in: .whitespacesAndNewlines), "native-exec-ok")

        let launched = try await NativeSSHTerminalLauncher.prepare(
            configuration: config,
            netdURL: mockNetd,
            controlSocket: socketPath,
            cols: 100,
            rows: 30,
            credentialStore: InMemoryHybridCredentials(),
            interaction: { _ in .cancel },
            clientOverride: client
        )
        defer { launched.handle.cancel() }
        XCTAssertEqual(launched.executablePath, mockNetd.path)
        XCTAssertEqual(launched.arguments, ["ssh-pty", "--control-socket", socketPath, "--ticket", "tok-ephemeral-12345"])
        XCTAssertFalse(launched.arguments.joined(separator: " ").contains("super-secret-password-not-in-argv"))
        XCTAssertEqual(launched.environment["TERM"], "xterm-256color")
        XCTAssertEqual(launched.environment["SSH_ASKPASS_REQUIRE"], "never")
    }

    func testMeshIPCClientRejectsPeerClosedOrShutdownSocketWithoutSIGPIPE() async {
        // Case 1: peer closed before client calls setsockopt(SO_NOSIGPIPE) -> EINVAL on Darwin;
        // client must fail cleanly instead of sending and raising SIGPIPE (13).
        let peerClosedClient = NativeSSHClient(connectionProvider: { _ in
            var pair: [Int32] = [-1, -1]
            guard Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else {
                throw MeshIPCError.daemonUnavailable
            }
            Darwin.close(pair[1])
            return pair[0]
        })
        do {
            _ = try await peerClosedClient.pollPrompts(sessionID: "closed-peer", timeoutMs: 200)
            XCTFail("Expected daemonUnavailable on peer-closed socketpair")
        } catch MeshIPCError.daemonUnavailable {
            // Expected
        } catch {
            XCTFail("Unexpected error on peer-closed socketpair: \(error)")
        }

        // Case 2: socket already shut down before client calls setsockopt(SO_NOSIGPIPE) -> EINVAL on Darwin.
        let shutdownClient = NativeSSHClient(connectionProvider: { _ in
            var pair: [Int32] = [-1, -1]
            guard Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else {
                throw MeshIPCError.daemonUnavailable
            }
            _ = Darwin.shutdown(pair[0], SHUT_RDWR)
            Darwin.close(pair[1])
            return pair[0]
        })
        do {
            _ = try await shutdownClient.pollPrompts(sessionID: "shutdown-sock", timeoutMs: 200)
            XCTFail("Expected daemonUnavailable on shut-down socketpair")
        } catch MeshIPCError.daemonUnavailable {
            // Expected
        } catch {
            XCTFail("Unexpected error on shut-down socketpair: \(error)")
        }
    }
}

private final class NativeSnapshotBox: @unchecked Sendable {
    private let lock = NSLock()
    private var first = 0
    private var hostname: String?
    func markFirst() { lock.withLock { first += 1 } }
    func record(_ snap: LinuxMetricsSnapshot) { lock.withLock { hostname = snap.host?.hostname } }
    var firstCount: Int { lock.withLock { first } }
    var latestHostname: String? { lock.withLock { hostname } }
}

private final class InMemoryHybridCredentials: CredentialsStoring, @unchecked Sendable {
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

private final class NativeMockDaemonState: @unchecked Sendable {
    private let lock = NSLock()
    private var delivered = false
    private var responses: [String: NativeSSHPromptRespondRequest] = [:]

    func takePromptDelivery() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if delivered { return false }
        delivered = true
        return true
    }

    func recordResponse(_ req: NativeSSHPromptRespondRequest) {
        lock.lock()
        responses[req.promptId] = req
        lock.unlock()
    }

    var responseCount: Int {
        lock.lock(); defer { lock.unlock() }
        return responses.count
    }

    var allResponses: [String: NativeSSHPromptRespondRequest] {
        lock.lock(); defer { lock.unlock() }
        return responses
    }
}
