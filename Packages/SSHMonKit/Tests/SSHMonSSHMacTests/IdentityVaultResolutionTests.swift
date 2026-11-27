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
        let payloadA = NativeSSHConnectionPayload.from(configuration: cfgA, credentialStore: store)
        XCTAssertEqual(payloadA.username, "ubuntu")
        XCTAssertEqual(payloadA.authMethod, "privateKey")
        XCTAssertNil(payloadA.privateKeyPath)
        XCTAssertTrue(payloadA.privateKeyPEM?.contains("IDENTITY_PEM") == true)
        XCTAssertEqual(payloadA.passphrase, "identity-passphrase-789")
        XCTAssertEqual(payloadA.jump?.username, "relay")
        XCTAssertEqual(payloadA.jump?.authMethod, "password")
        XCTAssertEqual(payloadA.jump?.password, "bastion-password-456")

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
        let payloadB = NativeSSHConnectionPayload.from(configuration: cfgB, credentialStore: store)
        XCTAssertEqual(payloadB.username, "ec2-user")
        XCTAssertEqual(payloadB.authMethod, "privateKey")
        XCTAssertTrue(payloadB.privateKeyPEM?.contains("IDENTITY_PEM") == true)
    }

    func testSSHAuthenticationBrokerUsesIdentityPasswordAndFallsBackToLegacyReferenceWhenNil() throws {
        let store = InMemoryIdentityTestStore()
        let identityID = UUID()
        let pwIdentity = SSHIdentityProfile(
            id: identityID,
            name: "Shared Root",
            username: "root",
            authentication: .password,
            hasSavedPassword: true
        )
        SSHIdentityRegistry.shared.replaceAll([pwIdentity])
        try store.saveIdentityPassword("shared-root-secret", for: identityID)

        let serverWithIdentity = ServerDefinition(
            host: "10.0.2.10",
            port: 22,
            username: "",
            authentication: .password,
            usesSSHConfig: false,
            identityID: identityID
        )
        let brokerWithIdentity = SSHAuthenticationBroker(
            configuration: serverWithIdentity.sshConfiguration(),
            store: store,
            interaction: { _ in .cancel }
        )
        let reply1 = brokerWithIdentity.handle(.init(token: "t1", prompt: "root@10.0.2.10's password: ", hint: nil))
        XCTAssertEqual(reply1.value, "shared-root-secret")

        // Legacy server without identityID continues to read v2:<sha256> reference untouched
        let legacyServer = ServerDefinition(
            host: "10.0.2.99",
            port: 22,
            username: "legacy",
            authentication: .password,
            usesSSHConfig: false
        )
        let legacyConfig = legacyServer.sshConfiguration()
        let legacyRef = SSHCredentialReference.make(legacyConfig, prompt: "legacy@10.0.2.99's password: ")
        try store.save("legacy-only-secret", reference: legacyRef)

        let legacyBroker = SSHAuthenticationBroker(
            configuration: legacyConfig,
            store: store,
            interaction: { _ in .cancel }
        )
        let replyLegacy = legacyBroker.handle(.init(token: "t2", prompt: "legacy@10.0.2.99's password: ", hint: nil))
        XCTAssertEqual(replyLegacy.value, "legacy-only-secret")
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
