import Foundation
import XCTest
@testable import SSHMonCore

final class SSHIdentityAndProbeTests: XCTestCase {
    override func tearDown() {
        SSHIdentityRegistry.shared.reset()
        super.tearDown()
    }

    func testIdentityProfileRequiresNonEmptyNameAndValidatesFields() throws {
        var profile = SSHIdentityProfile(
            name: "   ",
            username: "ubuntu",
            authentication: .password,
            hasSavedPassword: true
        )
        XCTAssertEqual(profile.validationMessage, "请输入身份凭证名称。")

        profile.name = "生产通用密钥"
        profile.authentication = .privateKey
        profile.privateKeyPath = ""
        XCTAssertEqual(profile.validationMessage, "请选择或生成 SSH 私钥。")

        let keyID = UUID()
        profile.id = keyID
        profile.privateKeyPath = SSHIdentityProfile.keychainPrivateKeyPath(for: keyID)
        profile.publicKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAITestKey ops@prod"
        profile.fingerprint = "SHA256:AbCdEf123456"
        XCTAssertNil(profile.validationMessage)
        XCTAssertTrue(profile.usesKeychainPrivateKey)
        XCTAssertEqual(profile.sshAuthenticationMethod, .privateKey)

        profile.username = "-baduser"
        XCTAssertEqual(profile.validationMessage, "默认登录用户名格式无效。")
        profile.username = "ubuntu"
        XCTAssertNil(profile.validationMessage)

        let encoded = try JSONEncoder().encode(profile)
        let decoded = try JSONDecoder().decode(SSHIdentityProfile.self, from: encoded)
        XCTAssertEqual(decoded, profile)
    }

    func testLegacyServerAndJumpChannelJSONDecodeWithoutIdentityID() throws {
        let legacyServerJSON = """
        {
          "id": "11111111-2222-3333-4444-555555555555",
          "name": "legacy-node",
          "host": "10.0.1.9",
          "port": 22,
          "username": "root",
          "authentication": "password",
          "usesSSHConfig": false
        }
        """
        let server = try JSONDecoder().decode(ServerDefinition.self, from: Data(legacyServerJSON.utf8))
        XCTAssertNil(server.identityID)
        XCTAssertNil(server.validationMessage)

        let legacyJumpJSON = """
        {
          "id": "66666666-7777-8888-9999-aaaaaaaaaaaa",
          "name": "corp-bastion",
          "host": "bastion.example.invalid",
          "port": 2222,
          "username": "relay",
          "authentication": "privateKey",
          "identityFile": "~/.ssh/id_ed25519"
        }
        """
        let jump = try JSONDecoder().decode(SSHJumpChannel.self, from: Data(legacyJumpJSON.utf8))
        XCTAssertNil(jump.identityID)
        XCTAssertNil(jump.privateKeyBookmarkBase64)
        XCTAssertNil(jump.validationMessage)
    }

    func testConfigurationArchiveBackwardCompatibleWithMissingIdentitiesAndRoundTripsIdentities() throws {
        let legacyArchiveJSON = """
        {
          "schemaVersion": 1,
          "app": "SSH Mon",
          "exportedAt": "2026-11-27T06:00:00Z",
          "jumpChannels": [
            {
              "id": "11111111-1111-1111-1111-111111111111",
              "name": "Bastion",
              "host": "jump.example.invalid",
              "port": 2222,
              "username": "ops",
              "authentication": "password",
              "identityFile": ""
            }
          ],
          "servers": [
            {
              "id": "22222222-2222-2222-2222-222222222222",
              "name": "App-01",
              "host": "10.0.0.12",
              "port": 22,
              "username": "ubuntu",
              "authentication": "password",
              "privateKeyPath": "",
              "usesSSHConfig": false,
              "connectionTimeoutSeconds": 30,
              "jumpChannelID": "11111111-1111-1111-1111-111111111111"
            }
          ],
          "defaultPanelPreferences": {},
          "dockPreferences": {}
        }
        """
        let decodedLegacy = try SSHMonConfigurationArchive.decode(from: Data(legacyArchiveJSON.utf8))
        XCTAssertEqual(decodedLegacy.identities, [])
        XCTAssertEqual(decodedLegacy.jumpChannels.count, 1)
        XCTAssertEqual(decodedLegacy.servers.count, 1)

        // New archive with reusable SSHIdentityProfile + bound server & jump channel
        let identityID = UUID()
        let identity = SSHIdentityProfile(
            id: identityID,
            name: "核心生产密钥",
            username: "deploy",
            authentication: .privateKey,
            privateKeyPath: SSHIdentityProfile.keychainPrivateKeyPath(for: identityID),
            publicKey: "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAITest deploy@corp",
            fingerprint: "SHA256:ProdKeyFP"
        )
        let jump = SSHJumpChannel(
            name: "Prod Jump",
            host: "203.0.113.10",
            port: 2222,
            username: "",
            authentication: .privateKey,
            identityFile: identity.privateKeyPath,
            identityID: identity.id
        )
        let server = ServerDefinition(
            name: "db-internal",
            host: "10.10.0.5",
            port: 22,
            username: "",
            authentication: .privateKey,
            privateKeyPath: "",
            usesSSHConfig: false,
            jumpChannelID: jump.id,
            identityID: identity.id
        )
        let archive = SSHMonConfigurationArchive(
            identities: [identity],
            jumpChannels: [jump],
            servers: [server],
            defaultPanelPreferences: PanelPreferences(),
            dockPreferences: MonitorDockPreferences()
        )
        let archiveData = try archive.encoded()
        let roundTripped = try SSHMonConfigurationArchive.decode(from: archiveData)
        XCTAssertEqual(roundTripped.identities.count, 1)
        XCTAssertEqual(roundTripped.identities.first?.name, "核心生产密钥")
        XCTAssertEqual(roundTripped.servers.first?.identityID, identity.id)
        XCTAssertEqual(roundTripped.jumpChannels.first?.identityID, identity.id)
    }

    func testProbeReportJumpAuthAndJumpForwardStageClassification() throws {
        let jumpAuthFailJSON = """
        {
          "ok": false,
          "tcpConnectMs": 12,
          "jumpConnectMs": 19,
          "totalMs": 31,
          "failedStage": "jumpAuth",
          "error": "Authentication failed: password rejected",
          "stages": [
            {"name": "tcp", "label": "TCP 连接", "status": "ok", "durationMs": 12, "detail": "已连接到跳板机 203.0.113.10:2222"},
            {"name": "jumpAuth", "label": "跳板机认证", "status": "failed", "durationMs": 19, "detail": "Authentication failed"}
          ]
        }
        """
        let jumpAuthReport = try JSONDecoder().decode(SSHConnectionProbeReport.self, from: Data(jumpAuthFailJSON.utf8))
        XCTAssertFalse(jumpAuthReport.ok)
        XCTAssertEqual(jumpAuthReport.failedStageKind, .jumpAuth)
        XCTAssertEqual(jumpAuthReport.jumpAuthStage?.status, "failed")
        XCTAssertEqual(jumpAuthReport.jumpAuthDurationMs, 19)
        XCTAssertTrue(jumpAuthReport.stages[1].isJumpStage)

        let jumpFwdFailJSON = """
        {
          "ok": false,
          "tcpConnectMs": 10,
          "jumpConnectMs": 45,
          "totalMs": 55,
          "failedStage": "jumpForward",
          "error": "connect 10.0.0.99:22: connection refused",
          "stages": [
            {"name": "tcp", "label": "TCP 连接", "status": "ok", "durationMs": 10, "detail": "已连接到跳板机"},
            {"name": "jumpAuth", "label": "跳板机认证", "status": "ok", "durationMs": 15, "detail": "relay@bastion 认证通过"},
            {"name": "jumpForward", "label": "内网隧道转发", "status": "failed", "durationMs": 30, "detail": "经跳板机转发至 10.0.0.99:22 失败"}
          ]
        }
        """
        let jumpFwdReport = try JSONDecoder().decode(SSHConnectionProbeReport.self, from: Data(jumpFwdFailJSON.utf8))
        XCTAssertFalse(jumpFwdReport.ok)
        XCTAssertEqual(jumpFwdReport.failedStageKind, .jumpForward)
        XCTAssertEqual(jumpFwdReport.jumpAuthStage?.status, "ok")
        XCTAssertEqual(jumpFwdReport.jumpForwardStage?.status, "failed")
        XCTAssertEqual(jumpFwdReport.jumpForwardDurationMs, 30)
    }

    func testConnectionStringParserHandlesUserHostPortAndSSHCLI() {
        XCTAssertEqual(
            SSHConnectionStringParser.parseIfComposite("ops@bastion.example.com:2222"),
            SSHParsedEndpoint(host: "bastion.example.com", port: 2222, username: "ops")
        )
        XCTAssertEqual(
            SSHConnectionStringParser.parseIfComposite("ubuntu@[2001:db8::5]:2200"),
            SSHParsedEndpoint(host: "2001:db8::5", port: 2200, username: "ubuntu")
        )
        XCTAssertEqual(
            SSHConnectionStringParser.parseIfComposite("ssh -p 22022 -i ~/.ssh/prod_ed25519 root@192.168.10.8"),
            SSHParsedEndpoint(host: "192.168.10.8", port: 22022, username: "root", identityFile: "~/.ssh/prod_ed25519")
        )
        XCTAssertNil(SSHConnectionStringParser.parseIfComposite("192.168.10.8"))
    }
}
