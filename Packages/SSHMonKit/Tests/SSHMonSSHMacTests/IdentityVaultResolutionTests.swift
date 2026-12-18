import Foundation
import XCTest
@testable import SSHMonCore
@testable import SSHMonSSHMac

final class IdentityVaultResolutionTests: XCTestCase {
    private static let validEd25519Pub =
        "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAABAgMEBQYHCAkKCwwNDg8QERITFBUWFxgZGhscHR4f"
    private static let validFIDO2Pub =
        "sk-ssh-ed25519@openssh.com AAAAGnNrLXNzaC1lZDI1NTE5QG9wZW5zc2guY29tAAAAIAABAgMEBQYHCAkKCwwNDg8QERITFBUWFxgZGhscHR4fAAAABHNzaDo="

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
            publicKey: Self.validEd25519Pub,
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
        let targetA = try cfgA.connectionTarget(credentialStore: store)
        let credsA = AirTTYMacCredentials.resolveCredentials(for: cfgA, credentialStore: store)
        XCTAssertEqual(targetA.username, "ubuntu")
        XCTAssertEqual(targetA.authMethod, "privateKey")
        XCTAssertNil(targetA.privateKeyPath)
        XCTAssertEqual(
            targetA.inlineIdentity,
            AirTTYInlineIdentity(
                kind: .privateKey, keyType: "ssh-ed25519", publicKey: Self.validEd25519Pub, hasCertificate: false
            )
        )
        XCTAssertTrue(credsA?.privateKeyPEM?.contains("IDENTITY_PEM") == true)
        XCTAssertEqual(credsA?.passphrase, "identity-passphrase-789")
        let hopA = try XCTUnwrap(targetA.jumpChain?.first)
        XCTAssertEqual(hopA.username, "relay")
        XCTAssertEqual(hopA.authMethod, "password")
        XCTAssertEqual(hopA.id, jump.id.uuidString.lowercased())
        XCTAssertNil(credsA?.password)
        let hopCredentials = AirTTYMacCredentials.resolveCredentials(for: cfgA, hopID: hopA.id, credentialStore: store)
        XCTAssertEqual(hopCredentials?.password, "bastion-password-456")
        XCTAssertNil(hopCredentials?.privateKeyPEM)
        XCTAssertNil(AirTTYMacCredentials.resolveCredentials(for: cfgA, hopID: "other", credentialStore: store))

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
        let targetB = try cfgB.connectionTarget(credentialStore: store)
        let credsB = AirTTYMacCredentials.resolveCredentials(for: cfgB, credentialStore: store)
        XCTAssertEqual(targetB.username, "ec2-user")
        XCTAssertEqual(targetB.authMethod, "privateKey")
        XCTAssertEqual(
            targetB.inlineIdentity,
            AirTTYInlineIdentity(
                kind: .privateKey, keyType: "ssh-ed25519", publicKey: Self.validEd25519Pub, hasCertificate: false
            )
        )
        XCTAssertTrue(credsB?.privateKeyPEM?.contains("IDENTITY_PEM") == true)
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
            AirTTYMacCredentials.resolveEndpointCredentials(for: server.sshConfiguration(), credentialStore: store)?.passphrase,
            "server-passphrase"
        )
        XCTAssertEqual(
            AirTTYMacCredentials.resolveEndpointCredentials(for: jump.configuration(), credentialStore: store)?.passphrase,
            "jump-passphrase"
        )
        XCTAssertNil(AirTTYMacCredentials.resolveEndpointCredentials(
            for: server.sshConfiguration(useSavedCredentials: false), credentialStore: store
        )?.passphrase)

        try store.deleteSavedCredentials(for: serverRef)
        XCTAssertNil(try store.readPassword(for: serverRef))
        XCTAssertNil(try store.readPassphrase(for: serverRef))
        XCTAssertEqual(try store.readPassphrase(for: jumpRef), "jump-passphrase")
    }

    func testConnectionTargetReadsZeroSecretsAndSplitsExternalKeyAndInlineCertificates() throws {
        let forbiddenStore = FailOnReadCredentialStore()
        let keyID = UUID()
        let seID = UUID()
        let keyIdentity = SSHIdentityProfile(
            id: keyID,
            name: "FIDO2 Inline",
            username: "ops",
            authentication: .privateKey,
            privateKeyPath: SSHIdentityProfile.keychainPrivateKeyPath(for: keyID),
            publicKey: Self.validFIDO2Pub
        )
        let seIdentity = SSHIdentityProfile(
            id: seID,
            name: "SE Key",
            username: "ops",
            authentication: .privateKey,
            privateKeyPath: SSHIdentityProfile.secureEnclavePrivateKeyPath(for: seID),
            publicKey: "ecdsa-sha2-nistp256 AAAATest se"
        )
        SSHIdentityRegistry.shared.replaceAll([keyIdentity, seIdentity])

        // 1. Keychain identity + inline cert override: connectionTarget must touch ZERO Keychain reads!
        let server = ServerDefinition(
            name: "fido-host",
            host: "192.0.2.30",
            port: 22,
            username: "ops",
            authentication: .privateKey,
            usesSSHConfig: false,
            identityID: keyID
        )
        var config = server.sshConfiguration()
        config.certificatePEMOverride = "ssh-ed25519-cert-v01@openssh.com AAAACert"
        let target = try config.connectionTarget(credentialStore: forbiddenStore)
        XCTAssertEqual(forbiddenStore.readCount, 0)
        XCTAssertNil(target.privateKeyPath)
        XCTAssertNil(target.certificatePath)
        XCTAssertEqual(
            target.inlineIdentity,
            AirTTYInlineIdentity(
                kind: .privateKey,
                keyType: "sk-ssh-ed25519@openssh.com",
                publicKey: Self.validFIDO2Pub,
                hasCertificate: true
            )
        )

        // 2. Secure Enclave key + cert override: target.externalKeys has ONLY keyRef + publicKey,
        //    and resolveCredentials puts cert into externalKeyCertificates[keyRef] (not certificatePEM).
        let seServer = ServerDefinition(
            name: "se-host",
            host: "192.0.2.31",
            port: 22,
            username: "ops",
            authentication: .privateKey,
            usesSSHConfig: false,
            identityID: seID
        )
        var seConfig = seServer.sshConfiguration()
        seConfig.certificatePEMOverride = "ecdsa-sha2-nistp256-cert-v01@openssh.com AAAASECert"
        let seTarget = try seConfig.connectionTarget(credentialStore: forbiddenStore)
        XCTAssertEqual(forbiddenStore.readCount, 0)
        XCTAssertNil(seTarget.inlineIdentity)
        let seURI = SSHIdentityProfile.secureEnclavePrivateKeyPath(for: seID).lowercased()
        XCTAssertEqual(seTarget.externalKeys, [AirTTYExternalKeySpec(keyRef: seURI, publicKey: "ecdsa-sha2-nistp256 AAAATest se")])

        let seCreds = AirTTYMacCredentials.resolveCredentials(for: seConfig, credentialStore: InMemoryIdentityTestStore())
        XCTAssertNil(seCreds?.certificatePEM)
        XCTAssertNil(seCreds?.privateKeyPEM)
        XCTAssertEqual(seCreds?.externalKeyCertificates?[seURI], "ecdsa-sha2-nistp256-cert-v01@openssh.com AAAASECert")

        // 3. Local & direct-peer targets must always resolve nil credentials.
        XCTAssertNil(AirTTYMacCredentials.resolveCredentials(for: seConfig, local: true, credentialStore: InMemoryIdentityTestStore()))
        XCTAssertNil(AirTTYMacCredentials.resolveCredentials(for: seConfig, peerNodeID: "peer-node-1", credentialStore: InMemoryIdentityTestStore()))
    }

}

private final class FailOnReadCredentialStore: CredentialsStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var _readCount = 0
    var readCount: Int { lock.withLock { _readCount } }

    func read(reference: String) throws -> String? {
        lock.withLock { _readCount += 1 }
        XCTFail("connectionTarget must never read secret reference \(reference)")
        return nil
    }

    func save(_ secret: String, reference: String) throws {}
    func delete(reference: String) throws {}
    func delete(prefix: String) throws {}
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
