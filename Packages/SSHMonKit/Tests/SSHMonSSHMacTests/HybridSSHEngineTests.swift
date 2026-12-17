import Darwin
import Foundation
import XCTest
@testable import SSHMonCore
@testable import SSHMonSSHMac

final class HybridSSHEngineTests: XCTestCase {
    // MARK: - 1. Server engine preference

    func testServerDefinitionDefaultsToAutomaticEngine() throws {
        let json = """
        {
          "id": "11111111-1111-1111-1111-111111111111",
          "name": "corp-alias",
          "host": "prod-bastion",
          "authentication": "agent",
          "usesSSHConfig": true
        }
        """
        let server = try JSONDecoder().decode(ServerDefinition.self, from: Data(json.utf8))
        XCTAssertEqual(server.enginePreference, .auto)
        XCTAssertEqual(server.portForwards, [])
        let target = try server.sshConfiguration().connectionTarget { _ in AirTTYTargetIdentityMetadata() }
        XCTAssertEqual(target.engine, .auto)
        XCTAssertEqual(target.sshConfigAlias, "prod-bastion")
    }

    func testServerEnginePreferenceRoundTripsThroughTheTarget() throws {
        let rule = SSHPortForwardRule(
            label: "Postgres",
            kind: .local,
            bindHost: "127.0.0.1",
            bindPort: 5432,
            targetHost: "127.0.0.1",
            targetPort: 5432
        )
        for engine in [AirTTYEnginePreference.sshcore, .openssh] {
            let server = ServerDefinition(
                name: "db-01",
                host: "10.0.0.20",
                port: 2222,
                username: "postgres",
                authentication: .password,
                usesSSHConfig: false,
                enginePreference: engine,
                portForwards: [rule]
            )
            let decoded = try JSONDecoder().decode(ServerDefinition.self, from: JSONEncoder().encode(server))
            XCTAssertEqual(decoded, server)
            let configuration = decoded.sshConfiguration()
            XCTAssertEqual(configuration.enginePreference, engine)
            XCTAssertEqual(configuration.portForwards, [rule])
            let target = try configuration.connectionTarget { _ in AirTTYTargetIdentityMetadata() }
            XCTAssertEqual(target.engine, engine)
            XCTAssertEqual(target.bypassOverride, .inherit)
        }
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


    }

    // MARK: - 3. Keygen and Deploy JSON Decoding

    func testKeygenAndDeployDecoding() throws {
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

    // MARK: - 4. One-Time Code Request Safety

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

}
