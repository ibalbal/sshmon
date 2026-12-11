import Foundation
import XCTest
@testable import SSHMonCore
@testable import SSHMonSSHMac

final class IdentityVaultResolutionTests: XCTestCase {
    override func tearDown() {
        SSHIdentityRegistry.shared.reset()
        super.tearDown()
    }

    func testIdentityVaultResolvesKeychainPEMPassphraseAndPerHostUsernameOverride() throws {
        let store = InMemoryIdentityTestStore()
        let serverKeyID = UUID()
        let jumpPwID = UUID()

        let keyIdentity = SSHIdentityProfile(
            id: serverKeyID,
            name: "Prod Ed25519",
            username: "ubuntu",
            authentication: .privateKey,
            privateKeyPath: SSHIdentityProfile.keychainPrivateKeyPath(for: serverKeyID),
            publicKey: "ssh-ed25519 AAAATest prod",
            fingerprint: "SHA256:ProdFP",
            hasSavedPassphrase: true
        )
        let jumpIdentity = SSHIdentityProfile(
            id: jumpPwID,
            name: "Bastion Ops",
            username: "relay",
            authentication: .password,
            hasSavedPassword: true
        )
        SSHIdentityRegistry.shared.replaceAll([keyIdentity, jumpIdentity])

        try store.saveIdentityPrivateKey("-----BEGIN OPENSSH PRIVATE KEY-----\nIDENTITY_PEM\n-----END OPENSSH PRIVATE KEY-----\n", for: serverKeyID)
        try store.saveIdentityPassphrase("identity-passphrase-789", for: serverKeyID)
        try store.saveIdentityPassword("bastion-password-456", for: jumpPwID)

        let jump = SSHJumpChannel(
            name: "Corp Bastion",
            host: "203.0.113.5",
            port: 2222,
            username: "",
            authentication: .password,
            identityID: jumpPwID
        )
        // Server A inherits default username ("ubuntu") from keyIdentity
        let serverDefaultUser = ServerDefinition(
            name: "app-01",
            host: "10.0.0.11",
            port: 22,
            username: "",
            authentication: .agent,
            usesSSHConfig: false,
            jumpChannelID: jump.id,
            identityID: serverKeyID
        )
        let cfgA = serverDefaultUser.sshConfiguration(jumpHost: jump)
        let payloadA = try cfgA.connectionTarget {
            AirTTYConnectionCredentials.resolve(configuration: $0, credentialStore: store)
        }
        XCTAssertEqual(payloadA.username, "ubuntu")
        XCTAssertEqual(payloadA.authMethod, "privateKey")
        XCTAssertNil(payloadA.privateKeyPath)
        XCTAssertTrue(payloadA.privateKeyPEM?.contains("IDENTITY_PEM") == true)
        XCTAssertEqual(payloadA.passphrase, "identity-passphrase-789")
        XCTAssertEqual(payloadA.jumpChain?.first?.username, "relay")
        XCTAssertEqual(payloadA.jumpChain?.first?.authMethod, "password")
        XCTAssertEqual(payloadA.jumpChain?.first?.password, "bastion-password-456")

        // Server B overrides username ("ec2-user") while reusing the exact same SSH key identity
        let serverOverrideUser = ServerDefinition(
            name: "app-02",
            host: "10.0.0.12",
            port: 22,
            username: "ec2-user",
            authentication: .agent,
            usesSSHConfig: false,
            identityID: serverKeyID
        )
        let cfgB = serverOverrideUser.sshConfiguration()
        let payloadB = try cfgB.connectionTarget {
            AirTTYConnectionCredentials.resolve(configuration: $0, credentialStore: store)
        }
        XCTAssertEqual(payloadB.username, "ec2-user")
        XCTAssertEqual(payloadB.authMethod, "privateKey")
        XCTAssertTrue(payloadB.privateKeyPEM?.contains("IDENTITY_PEM") == true)
    }

    func testStandalonePassphraseIsOwnedAndRemovedWithOtherSavedCredentials() throws {
        let store = InMemoryIdentityTestStore()
        let server = ServerDefinition(host: "host.example", privateKeyPath: "/tmp/test-key")
        let jump = SSHJumpChannel(host: "host.example", username: "relay", identityFile: "/tmp/test-key")
        let serverRef = AirTTYCredentialRef.server(server.id)
        let jumpRef = AirTTYCredentialRef.jump(jump.id)

        try store.save(password: "server-password", for: serverRef)
        try store.save(passphrase: "server-passphrase", for: serverRef)
        try store.save(passphrase: "jump-passphrase", for: jumpRef)
        XCTAssertEqual(
            AirTTYConnectionCredentials.resolve(configuration: server.sshConfiguration(), credentialStore: store).passphrase,
            "server-passphrase"
        )
        XCTAssertEqual(
            AirTTYConnectionCredentials.resolve(configuration: jump.configuration(), credentialStore: store).passphrase,
            "jump-passphrase"
        )
        XCTAssertNil(AirTTYConnectionCredentials.resolve(
            configuration: server.sshConfiguration(useSavedCredentials: false), credentialStore: store
        ).passphrase)

        try store.deleteSavedCredentials(for: serverRef)
        XCTAssertNil(try store.readPassword(for: serverRef))
        XCTAssertNil(try store.readPassphrase(for: serverRef))
        XCTAssertEqual(try store.readPassphrase(for: jumpRef), "jump-passphrase")
    }

}

private final class InMemoryIdentityTestStore: CredentialsStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: String] = [:]

    func read(reference: String) throws -> String? {
        lock.lock(); defer { lock.unlock() }
        return values[reference]
    }

    func save(_ secret: String, reference: String) throws {
        lock.lock(); defer { lock.unlock() }
        values[reference] = secret
    }

    func delete(reference: String) throws {
        lock.lock(); defer { lock.unlock() }
        values.removeValue(forKey: reference)
    }

    func delete(prefix: String) throws {
        lock.lock(); defer { lock.unlock() }
        values = values.filter { !$0.key.hasPrefix(prefix) }
    }
}
