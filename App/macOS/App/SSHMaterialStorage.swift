import SSHMonShared
import Foundation
import os
import SSHMonCore
import SSHMonSSHMac

/// Process composition is the only path to a persistent Mac credential client.
/// Models without an application host share nothing with the process stores.
@MainActor
struct MacAppStorage {
    let root: AirTTYDataRoot
    let materials: SSHMaterialStorage
    let appearance: AppAppearanceStore

    private init(root: AirTTYDataRoot, materials: SSHMaterialStorage, appearance: AppAppearanceStore) {
        self.root = root
        self.materials = materials
        self.appearance = appearance
    }

    static func process() -> Self {
        let root = AirTTYDataRoot.process
        let materials = SSHMaterialStorage(
            interactive: CredentialsStore(service: root.macCredentialService),
            silent: CredentialsStore(service: root.macCredentialService, allowInteraction: false)
        )
        return Self(root: root, materials: materials, appearance: .shared)
    }

    static func memory() -> Self { memory(defaults: AirTTYPreferences()) }

    static func memory(defaults: AirTTYPreferences) -> Self {
        let store = MemoryCredentials()
        return memory(defaults: defaults, materials: .init(interactive: store, silent: store))
    }

    static func memory(defaults: AirTTYPreferences, materials: SSHMaterialStorage) -> Self {
        Self(root: .memory(defaults: defaults), materials: materials, appearance: AppAppearanceStore(defaults: defaults))
    }
}

private final class MemoryCredentials: CredentialsStoring, CredentialsPublicKeyMetadataProviding {
    private struct Entry: Sendable {
        let secret: String
        let metadata: String?
    }
    private let entries = OSAllocatedUnfairLock(initialState: [String: Entry]())

    func read(reference: String) -> String? { entries.withLock { $0[reference]?.secret } }
    func readPublicKeyMetadata(reference: String) -> String? { entries.withLock { $0[reference]?.metadata } }
    func save(_ secret: String, reference: String) {
        save(secret, reference: reference, publicKeyMetadata: nil)
    }
    func save(_ secret: String, reference: String, publicKeyMetadata: String?) {
        let entry = Entry(secret: secret, metadata: publicKeyMetadata)
        entries.withLock { $0[reference] = entry }
    }
    func delete(reference: String) { entries.withLock { $0[reference] = nil } }
    func delete(prefix: String) {
        entries.withLock { records in
            for key in records.keys where key.hasPrefix(prefix) { records[key] = nil }
        }
    }
}

/// Interactive and background clients address the same material namespace.
struct SSHMaterialStorage {
    let interactive: any CredentialsStoring
    let silent: any CredentialsStoring
    let enclave: SecureEnclaveKeyManager

    init(
        interactive: any CredentialsStoring,
        silent: any CredentialsStoring,
        enclave: SecureEnclaveKeyManager = .shared
    ) {
        self.interactive = interactive
        self.silent = silent
        self.enclave = enclave
    }
}

/// The original revision stays fixed across asynchronous key generation. The sheet
/// supplies its current binding so that even a switch away and back cancels the write.
@MainActor
struct SSHKeyWriteEditor {
    let original: AirTTYMacEditorBinding
    let current: () -> AirTTYMacEditorBinding?
    let renew: (AirTTYMacEditorBinding) -> Void

    func validate(_ owner: AirTTYMaterialOwner, in registry: AirTTYCredentialBindingRegistry) throws {
        guard current()?.id == original.id, AirTTYMaterialOwner(original.reference) == owner else {
            throw AirTTYConnError.authRequired(.configChanged, message: "凭据已更改，请重新打开编辑器。")
        }
        try original.validate(in: registry)
    }
}

extension AppModel {
    func enclaveStore(for uri: String, interactive: Bool) -> CredentialRevisionStore? {
        guard !isDemo, let url = URL(string: uri), let id = UUID(uuidString: url.lastPathComponent) else { return nil }
        let owner: AirTTYMaterialOwner
        switch url.host?.lowercased() {
        case "server": owner = .server(id)
        case "jump": owner = .jump(id)
        case "identity": owner = .identityProfile(id)
        default: return nil
        }
        return CredentialRevisionStore(interactive ? sshMaterialStorage.interactive : sshMaterialStorage.silent,
                                       fields: materialFields(owner))
    }

    /// Build a new revision without holding the registry lock during Keychain I/O.
    /// Only the issuing editor advances, and only after the write succeeds.
    func writeSSHMaterial<T>(
        for owner: AirTTYMaterialOwner, interactive: Bool = true, editor: SSHKeyWriteEditor? = nil,
        _ write: (any CredentialsStoring) throws -> T
    ) throws -> T {
        try editor?.validate(owner, in: credentialBindingRegistry)
        let draft = SSHMaterialDraft(store: interactive ? sshMaterialStorage.interactive : sshMaterialStorage.silent,
                                     original: materialFields(owner))
        let result = try write(draft)
        try editor?.validate(owner, in: credentialBindingRegistry)
        publishMaterial(draft, for: owner)
        if let editor {
            editor.renew(AirTTYMacEditorBinding(editor.original.reference, in: credentialBindingRegistry))
        }
        return result
    }

    func storeSSHPrivateKey(
        _ pem: String, for owner: AirTTYMaterialOwner, interactive: Bool = true, editor: SSHKeyWriteEditor? = nil
    ) throws {
        try writeSSHMaterial(for: owner, interactive: interactive, editor: editor) { store in
            switch owner {
            case .server(let id): try store.saveSSHPrivateKey(pem, for: id)
            case .jump(let id): try store.saveJumpPrivateKey(pem, for: id)
            case .identityProfile(let id): try store.saveIdentityPrivateKey(pem, for: id)
            }
        }
    }

    func storeSecureEnclaveKey(
        uri: String, comment: String, for owner: AirTTYMaterialOwner, editor: SSHKeyWriteEditor? = nil
    ) throws -> AirTTYGeneratedKeyPair {
        try writeSSHMaterial(for: owner, editor: editor) { store in
            try sshMaterialStorage.enclave.generateKey(keyURI: uri, comment: comment, credentialStore: store)
                .generatedKeyInfo.connectionKeyPair
        }
    }
}

/// A single editor transaction. Only the map is published with the record.
/// No write, including a failed multi-field write, changes a published key.
final class SSHMaterialDraft: CredentialsStoring, CredentialsPublicKeyMetadataProviding, @unchecked Sendable {
    let revision: String
    let store: any CredentialsStoring
    private let original: [String: String]
    private let lock = NSLock()
    private var changes: [String: String] = [:]
    var fields: [String: String] { lock.withLock { original.merging(changes) { _, next in next } } }

    /// An untouched record has no field map. An explicit deletion is a nonempty map with an empty value.
    var persistedFields: [String: String]? {
        let fields = self.fields
        return fields.isEmpty ? nil : fields
    }

    init(store: any CredentialsStoring, original: [String: String], revision: String = UUID().uuidString.lowercased()) {
        self.store = store
        self.original = original
        self.revision = revision
    }

    func read(reference: String) throws -> String? {
        try CredentialRevisionStore(store, fields: fields).read(reference: reference)
    }

    func readPublicKeyMetadata(reference: String) -> String? {
        CredentialRevisionStore(store, fields: fields).readPublicKeyMetadata(reference: reference)
    }

    func save(_ secret: String, reference: String) throws {
        try save(secret, reference: reference, publicKeyMetadata: nil)
    }

    func save(_ secret: String, reference: String, publicKeyMetadata: String?) throws {
        guard let key = CredentialRevisionStore.account(reference, revision: revision),
              original[reference] != revision else { throw CocoaError(.fileWriteFileExists) }
        try lock.withLock {
            guard changes[reference] != revision else { throw CocoaError(.fileWriteFileExists) }
            changes[reference] = revision
        }
        if let metadata = store as? any CredentialsPublicKeyMetadataProviding {
            try metadata.save(secret, reference: key, publicKeyMetadata: publicKeyMetadata)
        } else {
            try store.save(secret, reference: key)
        }
    }

    func delete(reference: String) throws { lock.withLock { changes[reference] = "" } }
    func delete(prefix: String) throws { throw CocoaError(.fileWriteNoPermission) }

    func collectAfterPublication() {
        for (field, value) in lock.withLock({ changes }) where original[field] != value {
            if let old = original[field] {
                if let key = CredentialRevisionStore.account(field, revision: old) {
                    CredentialRevisionStore.retire(key, in: store)
                }
            } else {
                CredentialRevisionStore.retire(field, in: store)
            }
        }
    }
}
