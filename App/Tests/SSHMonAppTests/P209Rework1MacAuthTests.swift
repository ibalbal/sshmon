import Foundation
import SSHMonSSHMac
import SSHMonTestSupport
import XCTest
@testable import SSHMonApp
@testable import SSHMonCore

/// P2-09 rework 1 · checkpoint 2 (B.21 K9-6 / K9-8) through the real macOS callers: identity-profile material
/// writes rotate the bound records' revisions, and a remembered prompt password is bound to the snapshot of the
/// operation that issued the prompt. Secrets live in in-memory stores; the real Keychain is never touched.
@MainActor
final class P209Rework1MacAuthTests: XCTestCase {
    private var suiteName = ""
    private var defaults: UserDefaults!
    private var sharedDirectory: URL!

    override func setUp() async throws {
        let restore = SSHIdentityRegistry.shared.makeRestorer()
        addTeardownBlock { restore() }
        suiteName = "com.sshmon.tests.rw1-mac-auth.\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        sharedDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("rw1-mac-auth-\(UUID().uuidString.prefix(8))", isDirectory: true)
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: sharedDirectory)
    }

    /// A model with one record bound to a saved identity profile, and the record's current snapshot.
    private func boundModel(
        authentication: AuthenticationMethod, store: RW1MacSecretStore
    ) throws -> (AppModel, SSHIdentityProfile, AirTTYConnectionTarget, AirTTYAuthSnapshot, RW1Box<Set<String>>) {
        let model = AppModel(
            isDemo: false, sharedDirectory: sharedDirectory, autoLaunchMeshDaemon: false,
            customDefaults: defaults, initialServers: []
        )
        let profile = try model.saveIdentity(
            SSHIdentityProfile(name: "rw1-profile-\(UUID().uuidString.prefix(6))", username: "ops", authentication: authentication),
            password: authentication == .password ? "pw-original" : nil,
            privateKeyPEM: authentication == .privateKey ? Self.pem("original") : nil,
            credentialStore: store
        )
        // Bound exactly as `syncBoundTargets` projects the profile, so later saves change material only.
        let server = ServerDefinition(
            name: "rw1-bound", host: "192.0.2.71", port: 22, username: "ops", authentication: authentication,
            privateKeyPath: profile.privateKeyPath, usesSSHConfig: false, identityID: profile.id
        )
        model.servers = [server]
        let target = try server.sshConfiguration(useSavedCredentials: true).connectionTarget()
        let snapshot = model.credentialBindingRegistry.snapshot(for: target)
        XCTAssertTrue(model.credentialBindingRegistry.isCurrent(snapshot, target: target))
        let retired = RW1Box<Set<String>>([])
        model.credentialBindingRegistry.addRetirementObserver { versions in retired.mutate { $0.formUnion(versions) } }
        return (model, profile, target, snapshot, retired)
    }

    private static func pem(_ tag: String) -> String {
        "-----BEGIN OPENSSH PRIVATE KEY-----\nrw1-\(tag)\n-----END OPENSSH PRIVATE KEY-----"
    }

    // MARK: - K9-6 (P1-8): profile material writes retire every bound snapshot

    func testK96_ProfilePasswordReplaceRetiresBoundSnapshot() throws {
        let store = RW1MacSecretStore()
        let (model, profile, target, snapshot, retired) = try boundModel(authentication: .password, store: store)
        try model.saveIdentity(profile, password: "pw-replaced", credentialStore: store)
        XCTAssertFalse(model.credentialBindingRegistry.isCurrent(snapshot, target: target), "password replace retires")
        XCTAssertTrue(retired.value.contains(snapshot.configVersion))
    }

    func testK96_ProfileSecretClearRetiresBoundSnapshot() throws {
        let store = RW1MacSecretStore()
        let (model, profile, target, snapshot, retired) = try boundModel(authentication: .password, store: store)
        model.clearIdentitySavedSecrets(profile, credentialStore: store)
        XCTAssertFalse(model.credentialBindingRegistry.isCurrent(snapshot, target: target), "clearing secrets retires")
        XCTAssertTrue(retired.value.contains(snapshot.configVersion))
    }

    func testK96_ProfileSameURIKeyReplaceRetiresBoundSnapshot() throws {
        let store = RW1MacSecretStore()
        let (model, profile, target, snapshot, retired) = try boundModel(authentication: .privateKey, store: store)
        let current = try XCTUnwrap(model.identities.first { $0.id == profile.id })
        try model.saveIdentity(current, privateKeyPEM: Self.pem("replaced"), credentialStore: store)
        XCTAssertEqual(
            model.identities.first { $0.id == profile.id }?.privateKeyPath, current.privateKeyPath,
            "precondition: the key URI is unchanged (same-URI replace)"
        )
        XCTAssertFalse(model.credentialBindingRegistry.isCurrent(snapshot, target: target), "same-URI key replace retires")
        XCTAssertTrue(retired.value.contains(snapshot.configVersion))
    }

    func testK96_UnpublishedProfileWriteKeepsCommittedRevision() throws {
        let store = RW1MacSecretStore()
        let (model, profile, target, snapshot, _) = try boundModel(authentication: .privateKey, store: store)
        let current = try XCTUnwrap(model.identities.first { $0.id == profile.id })
        store.failPassphraseWrites = true
        // The key is written, then the passphrase write fails: the operation throws after changing material.
        XCTAssertThrowsError(
            try model.saveIdentity(current, passphrase: "pp", privateKeyPEM: Self.pem("half"), credentialStore: store)
        )
        XCTAssertTrue(model.credentialBindingRegistry.isCurrent(snapshot, target: target))
        XCTAssertEqual(model.identities.first?.credentialFields, current.credentialFields)
        let view = CredentialRevisionStore(store, fields: try XCTUnwrap(current.credentialFields))
        XCTAssertEqual(try view.readIdentityPrivateKey(for: profile.id)?.trimmingCharacters(in: .whitespacesAndNewlines),
                       Self.pem("original").trimmingCharacters(in: .whitespacesAndNewlines))
    }

    // MARK: - K9-8: the prompt is bound to the issuing operation's snapshot

    func testK98_PromptAfterSameURIReplaceDoesNotOverwriteNewPassword() async throws {
        let server = ServerDefinition(
            name: "rw1-prompt", host: "192.0.2.72", port: 22, username: "ops", authentication: .password,
            usesSSHConfig: false
        )
        let reference = AirTTYCredentialRef.server(server.id)
        let registry = AirTTYCredentialBindingRegistry()
        registry.syncSnapshot(servers: [server], jumps: [])
        let store = InMemoryTagCredentialStore()
        let transport = LocalScriptedPresentationTransport()
        let client = ConnectionClient(transport: transport)
        let presentation = AirTTYConnectionPresentation.shared
        observeSharedPresentation(client, credentialStore: store, bindingRegistry: registry)
        let target = try server.sshConfiguration(useSavedCredentials: true).connectionTarget()
        let snapshot = registry.snapshot(for: target)
        let request = AirTTYProviderRequest(
            epoch: "epoch", target: target, snapshot: snapshot,
            context: .init(source: .foreground, owner: server.id), interactive: true,
            isCurrent: { registry.isCurrent(snapshot, target: target) },
            read: { _, _ in .missing }, accepted: { _, _ in }
        )
        XCTAssertTrue(request.valid)
        try registry.performServerMutation(server) { try store.save(password: "tag:replaced", for: reference) }
        XCTAssertFalse(request.valid, "The retired operation can no longer present a password prompt")
        let transaction = try XCTUnwrap(AirTTYPasswordSaveTransaction(
            password: "tag:typed", reference: reference, target: target, jumpHop: nil, snapshot: snapshot
        ))
        presentation.resolvePasswordSave(transaction, .confirmed)
        XCTAssertEqual(store.tag(for: reference), "tag:replaced", "A prompt of the retired operation never saves")
        await transport.stop()
    }
}

/// In-memory `CredentialsStoring` with an injectable passphrase-write failure (partial writes).
final class RW1MacSecretStore: CredentialsStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: String] = [:]
    var afterSave: ((String) throws -> Void)?
    var failPassphraseWrites = false
    func read(reference: String) throws -> String? { lock.withLock { values[reference] } }
    func save(_ secret: String, reference: String) throws {
        if failPassphraseWrites, reference.localizedCaseInsensitiveContains("passphrase") {
            throw CocoaError(.fileWriteUnknown)
        }
        lock.withLock { values[reference] = secret }
        try afterSave?(secret)
    }
    func delete(reference: String) throws { _ = lock.withLock { values.removeValue(forKey: reference) } }
    func delete(prefix: String) throws { lock.withLock { values = values.filter { !$0.key.hasPrefix(prefix) } } }
}

final class RW1Box<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value { lock.withLock { stored } }
    func mutate(_ body: (inout Value) -> Void) { lock.withLock { body(&stored) } }
}
