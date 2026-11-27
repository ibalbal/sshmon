import Foundation
import XCTest
@testable import SSHMonCore

final class SSHConfigImporterTests: XCTestCase {
    func testParseGlobalDefaultsMultiHostEqualsQuotesCommentsAndWildcards() {
        let config = """
        # Global defaults at top
        Host *
            User default-ops
            Port 2222
            IdentityFile ~/.ssh/id_ed25519
            ProxyJump bastion.corp
            ConnectTimeout 15

        # Multi-host block with = syntax and inline comment
        Host web-1 web-2
            HostName=%h.prod.internal # inline comment
            User = deploy
            Port = 2200

        # Quoted IdentityFile with spaces & explicit ProxyJump none
        Host db-primary
            HostName 10.20.0.50
            IdentityFile "~/.ssh/prod db key.pem"
            ProxyJump none
            ConnectTimeout=45

        # Specific wildcard with negation
        Host *.staging !skip.staging
            User staging-bot
            Port 2244

        Host api.staging
            HostName 10.30.0.10

        Host skip.staging
            HostName 10.30.0.11

        # Match block must not leak into previous host
        Match host *.staging exec "true"
            User leaked-user
            Port 9999

        # Wildcard-only host must be excluded from output list
        Host *.wildcard-only
            User ignored
        """

        let entries = SSHConfigImporter.parse(config)
        XCTAssertEqual(entries.map(\.alias), ["web-1", "web-2", "db-primary", "api.staging", "skip.staging"])
        XCTAssertTrue(entries.allSatisfy { !$0.usesWildcard })

        let web1 = entries[0]
        XCTAssertEqual(web1.hostName, "web-1.prod.internal")
        XCTAssertEqual(web1.username, "deploy")
        XCTAssertEqual(web1.port, 2200)
        XCTAssertEqual(web1.identityFile, "~/.ssh/id_ed25519")
        XCTAssertEqual(web1.proxyJump, "bastion.corp")
        XCTAssertEqual(web1.connectTimeout, 15)

        let web2 = entries[1]
        XCTAssertEqual(web2.hostName, "web-2.prod.internal")
        XCTAssertEqual(web2.username, "deploy")
        XCTAssertEqual(web2.port, 2200)

        let db = entries[2]
        XCTAssertEqual(db.hostName, "10.20.0.50")
        XCTAssertEqual(db.username, "default-ops")
        XCTAssertEqual(db.port, 2222)
        XCTAssertEqual(db.identityFile, "~/.ssh/prod db key.pem")
        XCTAssertNil(db.proxyJump)
        XCTAssertEqual(db.connectTimeout, 45)

        let apiStaging = entries[3]
        XCTAssertEqual(apiStaging.hostName, "10.30.0.10")
        XCTAssertEqual(apiStaging.username, "staging-bot")
        XCTAssertEqual(apiStaging.port, 2244)

        let skipStaging = entries[4]
        XCTAssertEqual(skipStaging.username, "default-ops")
        XCTAssertEqual(skipStaging.port, 2222)
    }

    func testParseBottomHostStarDefaultsMergedWithPerHostOverrides() {
        let config = """
        Host edge-gw
            HostName 203.0.113.10
            User root

        Host *
            User fallback
            Port 2022
            IdentityFile '~/keys/shared_ed25519'
        """

        let entries = SSHConfigImporter.parse(config)
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(entries[0].alias, "edge-gw")
        XCTAssertEqual(entries[0].hostName, "203.0.113.10")
        XCTAssertEqual(entries[0].username, "root")
        XCTAssertEqual(entries[0].port, 2022)
        XCTAssertEqual(entries[0].identityFile, "~/keys/shared_ed25519")
    }

    func testExpandTildeAndServerDefinitionConversion() throws {
        XCTAssertEqual(SSHConfigImporter.expandTilde("~", homeDirectory: "/Users/alice"), "/Users/alice")
        XCTAssertEqual(SSHConfigImporter.expandTilde("~/.ssh/id_ed25519", homeDirectory: "/Users/alice/"), "/Users/alice/.ssh/id_ed25519")
        XCTAssertEqual(SSHConfigImporter.expandTilde("/etc/ssh/key", homeDirectory: "/Users/alice"), "/etc/ssh/key")

        let keyEntry = ImportedSSHHostEntry(
            alias: "prod-app",
            hostName: "10.0.1.5",
            port: 2222,
            username: "ubuntu",
            identityFile: "~/.ssh/prod_key",
            proxyJump: "bastion",
            connectTimeout: 20
        )
        let keyServer = SSHConfigImporter.makeServerDefinition(from: keyEntry)
        XCTAssertEqual(keyServer.name, "prod-app")
        XCTAssertEqual(keyServer.host, "10.0.1.5")
        XCTAssertEqual(keyServer.port, 2222)
        XCTAssertEqual(keyServer.username, "ubuntu")
        XCTAssertEqual(keyServer.authentication, .privateKey)
        XCTAssertEqual(keyServer.privateKeyPath, "~/.ssh/prod_key")
        XCTAssertFalse(keyServer.usesSSHConfig)
        XCTAssertEqual(keyServer.connectionTimeoutSeconds, 20)
        XCTAssertEqual(keyServer.sshEngineMode, .native)
        XCTAssertNil(keyServer.validationMessage)

        let pwEntry = ImportedSSHHostEntry(alias: "legacy-box", hostName: "10.0.2.8", port: 22, username: "ops", connectTimeout: 2)
        let pwServer = SSHConfigImporter.makeServerDefinition(from: pwEntry)
        XCTAssertEqual(pwServer.authentication, .password)
        XCTAssertEqual(pwServer.privateKeyPath, "")
        XCTAssertEqual(pwServer.connectionTimeoutSeconds, 5)
        XCTAssertEqual(pwServer.sshEngineMode, .native)
        XCTAssertNil(pwServer.validationMessage)
    }

    func testKeychainPrivateKeyPathAndBookmarkBackwardCompatibleCodable() throws {
        let serverID = try XCTUnwrap(UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE"))
        let kcPath = ServerDefinition.keychainPrivateKeyPath(for: serverID)
        XCTAssertEqual(kcPath, "keychain://server/aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee")

        let server = ServerDefinition(
            id: serverID,
            name: "sandbox-host",
            host: "10.0.0.77",
            username: "deploy",
            authentication: .privateKey,
            privateKeyPath: kcPath,
            usesSSHConfig: false,
            sshEngineMode: .native,
            privateKeyBookmarkBase64: "Ym9va21hcms="
        )
        XCTAssertTrue(server.usesKeychainPrivateKey)
        XCTAssertNil(server.validationMessage)

        let encoded = try JSONEncoder().encode(server)
        let decoded = try JSONDecoder().decode(ServerDefinition.self, from: encoded)
        XCTAssertEqual(decoded, server)
        XCTAssertEqual(decoded.privateKeyBookmarkBase64, "Ym9va21hcms=")

        let sshConfig = decoded.sshConfiguration()
        XCTAssertEqual(sshConfig.identityFile, kcPath)
        XCTAssertEqual(sshConfig.privateKeyBookmarkBase64, "Ym9va21hcms=")
        XCTAssertNoThrow(try SSHConfigurationValidator.validate(sshConfig))

        // Legacy JSON without privateKeyBookmarkBase64 still decodes cleanly
        let legacyJSON = #"{"id":"11111111-1111-1111-1111-111111111111","host":"10.0.0.1","username":"ops","authentication":"password","usesSSHConfig":false}"#
        let legacy = try JSONDecoder().decode(ServerDefinition.self, from: Data(legacyJSON.utf8))
        XCTAssertNil(legacy.privateKeyBookmarkBase64)
        XCTAssertFalse(legacy.usesKeychainPrivateKey)

        // Bookmark-only privateKey server passes validation
        let bookmarkOnly = ServerDefinition(
            name: "bm-only",
            host: "10.0.0.88",
            username: "ops",
            authentication: .privateKey,
            privateKeyPath: "",
            usesSSHConfig: false,
            privateKeyBookmarkBase64: "Ym9va21hcms="
        )
        XCTAssertNil(bookmarkOnly.validationMessage)
        XCTAssertNoThrow(try SSHConfigurationValidator.validate(bookmarkOnly.sshConfiguration()))
    }
}
