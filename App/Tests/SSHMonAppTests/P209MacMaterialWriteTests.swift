import Foundation
import SSHMonSSHMac
import XCTest
@testable import SSHMonApp
@testable import SSHMonCore

/// K9-6: exercise AppModel writes against an issued credential snapshot. Each test owns
/// its Keychain substitute and P-256 manager, including the noninteractive path.
@MainActor
final class P209MacMaterialWriteTests: XCTestCase {
    private let store = RW1MacSecretStore()
    private let service = FakeConnectionService()
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let suiteName = "com.sshmon.material.\(UUID().uuidString)"
    private let pem = "-----BEGIN OPENSSH PRIVATE KEY-----\nfixture\n-----END OPENSSH PRIVATE KEY-----\n"
    private var model: AppModel!

    override func setUp() async throws {
        let restore = SSHIdentityRegistry.shared.makeRestorer()
        let jumps = SSHJumpChannelRegistry.shared.allChannels()
        addTeardownBlock {
            restore()
            SSHJumpChannelRegistry.shared.replaceAll(jumps)
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let storage = SSHMaterialStorage(
            interactive: store, silent: store,
            enclave: SecureEnclaveKeyManager(provider: SoftwareP256EnclaveTestProvider())
        )
        model = AppModel(isDemo: false, sharedDirectory: directory, autoLaunchMeshDaemon: false,
                         customDefaults: try XCTUnwrap(UserDefaults(suiteName: suiteName)), initialServers: [],
                         connectionService: service, sshMaterialStorage: storage)
        service.fakeMaintenance.scriptKeygenResults([.success(.init(
            publicKey: "ssh-ed25519 fixture", privateKeyPEM: pem, privateKeyPath: "",
            publicKeyPath: "", fingerprint: "fixture", comment: "fixture"
        ))])
    }

    override func tearDown() async throws {
        await model?.shutdown()
        model = nil
        UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: directory)
    }

    private func checkRetirement(
        _ server: ServerDefinition, through jump: SSHJumpChannel? = nil, write: () async throws -> Void
    ) async throws {
        var host = server
        var chain: [SSHJumpChannel] = []
        if let jump {
            let leaf = SSHJumpChannel(name: "leaf", host: "leaf.example", username: "ops", parentJumpChannelID: jump.id)
            chain = [jump, leaf]
            model.jumpChannels = chain
            host.jumpChannelID = leaf.id
        }
        let other = ServerDefinition(host: "other.example", username: "ops", usesSSHConfig: false)
        model.servers = [host, other]
        let registry = model.credentialBindingRegistry
        let unrelated = try other.sshConfiguration().connectionTarget { _ in .init() }
        let untouched = registry.snapshot(for: unrelated)
        let target = try host.sshConfiguration(jumpChain: chain).connectionTarget { _ in .init() }
        let before = registry.snapshot(for: target)
        let source = AirTTYBoundCredentialSource(snapshot: before, registry: registry) { _, _, _ in nil }
        let retired = RW1Box<Set<String>>([])
        let observer = registry.addRetirementObserver { ids in retired.mutate { $0.formUnion(ids) } }
        defer { registry.removeRetirementObserver(observer) }
        func probe() async throws {
            _ = try await service.maintenance.test(target, interactive: false, credentialSource: source,
                                                   requestContext: .init(source: .foreground))
        }
        try await probe()
        try await probe()
        XCTAssertEqual(service.fakeMaintenance.testCalls.map(\.target.credentialRevision),
                       [before.revisions.target, before.revisions.target])
        try await write()
        XCTAssertTrue(registry.isCurrent(untouched, target: unrelated))
        XCTAssertEqual(retired.value, [before.configVersion])
        XCTAssertFalse(registry.isCurrent(before, target: target))
        let after = registry.snapshot(for: target)
        XCTAssertTrue(registry.isCurrent(after, target: target))
        XCTAssertNotEqual(after.configVersion, before.configVersion)
        if let jump {
            let id = jump.id.uuidString.lowercased()
            XCTAssertNotNil(before.revisions.hops[id])
            XCTAssertNotEqual(before.revisions.hops[id], after.revisions.hops[id])
            XCTAssertEqual(before.revisions.target, after.revisions.target)
        } else {
            XCTAssertNotNil(before.revisions.target)
            XCTAssertNotEqual(before.revisions.target, after.revisions.target)
        }
        do {
            try await probe()
            XCTFail("Retired source opened a new probe")
        } catch let error as AirTTYConnError {
            XCTAssertEqual(error.authRequiredReason, .configChanged)
        }
        XCTAssertEqual(service.fakeMaintenance.testCalls.count, 2)
    }

    private func server() -> ServerDefinition {
        ServerDefinition(host: "host.example", username: "ops", usesSSHConfig: false)
    }

    private func identityServer(enclave: Bool = false) -> ServerDefinition {
        var profile = SSHIdentityProfile(name: "fixture", username: "ops", authentication: .privateKey)
        profile.privateKeyPath = enclave ? SSHIdentityProfile.secureEnclavePrivateKeyPath(for: profile.id)
            : SSHIdentityProfile.keychainPrivateKeyPath(for: profile.id)
        model.identities = [profile]
        model.persistIdentities()
        var host = server()
        host.authentication = .privateKey
        host.identityID = profile.id
        host.privateKeyPath = profile.privateKeyPath
        return host
    }

    private func keyJump(enclave: Bool = false) -> SSHJumpChannel {
        var jump = SSHJumpChannel(name: "jump", host: "jump.example", username: "ops", authentication: .privateKey)
        jump.identityFile = enclave ? SSHJumpChannel.secureEnclavePrivateKeyPath(for: jump.id)
            : SSHJumpChannel.keychainPrivateKeyPath(for: jump.id)
        return jump
    }

    private func published(_ owner: AirTTYMaterialOwner) -> CredentialRevisionStore {
        CredentialRevisionStore(store, fields: model.materialFields(owner))
    }

    private func checkEnclave(_ pair: AirTTYGeneratedKeyPair, uri: String, owner: AirTTYMaterialOwner) throws {
        let store = published(owner)
        XCTAssertEqual(pair.privateKeyPath, uri)
        XCTAssertNotNil(try store.read(reference: SecureEnclaveKeyManager.tokenReference(forKeyURI: uri)))
        XCTAssertEqual(try store.read(reference: SecureEnclaveKeyManager.publicKeyReference(forKeyURI: uri)), pair.publicKey)
    }

    func testServerEd25519ReplacementRetiresSnapshot() async throws {
        var host = server()
        host.authentication = .privateKey
        host.privateKeyPath = ServerDefinition.keychainPrivateKeyPath(for: host.id)
        try await checkRetirement(host) {
            let key = try await model.generateEd25519SSHKey(for: host)
            XCTAssertEqual(key.privateKeyPath, host.privateKeyPath)
            XCTAssertTrue(try published(.server(host.id)).readSSHPrivateKey(for: host.id) == pem)
        }
    }

    func testServerSecureEnclaveReplacementRetiresSnapshot() async throws {
        var host = server()
        host.authentication = .privateKey
        host.privateKeyPath = ServerDefinition.secureEnclavePrivateKeyPath(for: host.id)
        try await checkRetirement(host) {
            try checkEnclave(model.generateSecureEnclaveSSHKey(for: host.id), uri: host.privateKeyPath, owner: .server(host.id))
        }
    }

    func testProfileEd25519ReplacementRetiresSnapshot() async throws {
        let host = identityServer()
        let id = try XCTUnwrap(host.identityID)
        try await checkRetirement(host) {
            let key = try await model.generateEd25519KeyForIdentity(identityID: id)
            XCTAssertEqual(key.privateKeyPath, host.privateKeyPath)
            XCTAssertTrue(try published(.identityProfile(id)).readIdentityPrivateKey(for: id) == pem)
        }
    }

    func testProfileSecureEnclaveReplacementRetiresSnapshot() async throws {
        let host = identityServer(enclave: true)
        let id = try XCTUnwrap(host.identityID)
        try await checkRetirement(host) {
            try checkEnclave(model.generateSecureEnclaveKeyForIdentity(identityID: id), uri: host.privateKeyPath, owner: .identityProfile(id))
        }
    }

    func testJumpEd25519ReplacementRetiresDependentSnapshot() async throws {
        let jump = keyJump()
        try await checkRetirement(server(), through: jump) {
            let key = try await model.generateEd25519KeyForJumpChannel(channelID: jump.id)
            XCTAssertEqual(key.privateKeyPath, jump.identityFile)
            XCTAssertTrue(try published(.jump(jump.id)).readJumpPrivateKey(for: jump.id) == pem)
        }
    }

    func testJumpSecureEnclaveReplacementRetiresDependentSnapshot() async throws {
        let jump = keyJump(enclave: true)
        try await checkRetirement(server(), through: jump) {
            try checkEnclave(model.generateSecureEnclaveKeyForJumpChannel(channelID: jump.id), uri: jump.identityFile, owner: .jump(jump.id))
        }
    }

    func testJumpPasswordRetiresDependentSnapshot() async throws {
        let jump = SSHJumpChannel(name: "jump", host: "jump.example", username: "ops")
        try await checkRetirement(server(), through: jump) {
            try model.saveJumpChannel(jump, password: "replacement", passphrase: nil)
            XCTAssertTrue(try published(.jump(jump.id)).readPassword(for: .jump(jump.id)) == "replacement")
        }
    }

    func testJumpPassphraseRetiresDependentSnapshot() async throws {
        let jump = keyJump()
        try await checkRetirement(server(), through: jump) {
            try model.saveJumpChannel(jump, password: nil, passphrase: "replacement")
            XCTAssertTrue(try published(.jump(jump.id)).readPassphrase(for: .jump(jump.id)) == "replacement")
        }
    }

    func testForgetJumpCredentialsRetiresDependentSnapshot() async throws {
        let jump = keyJump()
        let ref = AirTTYCredentialRef.jump(jump.id)
        try store.save(password: "fixture", for: ref)
        try store.save(passphrase: "fixture", for: ref)
        try await checkRetirement(server(), through: jump) {
            let completion = try XCTUnwrap(model.forgetJumpChannelCredentials(jump))
            await completion.value
            XCTAssertNil(try store.readPassword(for: ref))
            XCTAssertNil(try store.readPassphrase(for: ref))
        }
    }

    func testProfileKeyFileImportRetiresSnapshot() async throws {
        let host = identityServer()
        let id = try XCTUnwrap(host.identityID)
        let url = directory.appendingPathComponent("key")
        try Data(pem.utf8).write(to: url)
        try await checkRetirement(host) {
            let key = try model.importLocalKeyFileForIdentity(url: url, copyIntoKeychain: true, identityID: id)
            XCTAssertEqual(key.privateKeyPath, host.privateKeyPath)
            XCTAssertTrue(try published(.identityProfile(id)).readIdentityPrivateKey(for: id) == pem)
        }
    }

    func testServerGenerationRenewsOnlyIssuingEditorAndRejectsStaleReplacement() async throws {
        let host = server()
        model.servers = [host]
        let registry = model.credentialBindingRegistry
        let ref = AirTTYCredentialRef.server(host.id)
        let stale = AirTTYMacEditorBinding(ref, in: registry)
        var active = AirTTYMacEditorBinding(ref, in: registry)
        let editor = SSHKeyWriteEditor(original: active, current: { active }, renew: { active = $0 })
        let key = try await model.generateEd25519SSHKey(for: host, editor: editor)
        try active.validate(in: registry)
        _ = try await model.deploySSHPublicKey(draft: host, publicKey: key.publicKey, password: "fixture", editor: active)
        let other = SSHKeyWriteEditor(original: stale, current: { stale }, renew: { _ in XCTFail() })
        XCTAssertThrowsError(try model.generateSecureEnclaveSSHKey(for: host.id, editor: other))
        XCTAssertNil(try store.read(reference: SecureEnclaveKeyManager.tokenReference(
            forKeyURI: ServerDefinition.secureEnclavePrivateKeyPath(for: host.id)
        )))
        try active.validate(in: registry)
    }

    func testJumpKeyGenerationRejectsRetiredSheetAndRenewsIssuer() async throws {
        let jump = keyJump(enclave: true)
        model.jumpChannels = [jump]
        let registry = model.credentialBindingRegistry
        let ref = AirTTYCredentialRef.jump(jump.id)
        var active = AirTTYMacEditorBinding(ref, in: registry)
        let retired = SSHKeyWriteEditor(original: active, current: { active }, renew: { _ in XCTFail() })
        active = AirTTYMacEditorBinding(ref, in: registry)
        do {
            _ = try await model.generateEd25519KeyForJumpChannel(channelID: jump.id, editor: retired)
            XCTFail("The sheet was reopened while the previous editor was still alive")
        } catch let error as AirTTYConnError {
            XCTAssertEqual(error.authRequiredReason, .configChanged)
        }
        XCTAssertNil(try store.readJumpPrivateKey(for: jump.id))
        let editor = SSHKeyWriteEditor(original: active, current: { active }, renew: { active = $0 })
        _ = try model.generateSecureEnclaveKeyForJumpChannel(channelID: jump.id, editor: editor)
        try active.validate(in: registry)
        XCTAssertThrowsError(try editor.original.validate(in: registry))
    }

    func testConfigImportsNewServerAndJumpIntoInjectedStorage() throws {
        let url = directory.appendingPathComponent("key")
        try Data(pem.utf8).write(to: url)
        let jump = ImportedSSHHostEntry(alias: "jump", hostName: "jump.example", username: "ops", identityFile: url.path)
        let host = ImportedSSHHostEntry(alias: "host", hostName: "host.example", username: "ops",
                                        identityFile: url.path, proxyJump: jump.alias)
        let result = model.importSSHConfigHosts([jump, host], selectedIDs: [host.id])
        XCTAssertEqual(result.keysImportedToKeychain, 2)
        let jumpID = try XCTUnwrap(model.jumpChannels.first?.id)
        let serverID = try XCTUnwrap(model.servers.first?.id)
        XCTAssertTrue(try published(.jump(jumpID)).readJumpPrivateKey(for: jumpID) == pem)
        XCTAssertTrue(try published(.server(serverID)).readSSHPrivateKey(for: serverID) == pem)
    }
}
