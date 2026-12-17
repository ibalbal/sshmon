#if os(macOS)
import Foundation
import SSHMonCore

public extension CredentialsStoring {
    func save(password: String, for reference: AirTTYCredentialRef) throws {
        try save(password, reference: reference.passwordAccount)
    }

    func readPassword(for reference: AirTTYCredentialRef) throws -> String? {
        try read(reference: reference.passwordAccount)
    }

    func deletePassword(for reference: AirTTYCredentialRef) throws {
        try delete(reference: reference.passwordAccount)
    }

    func saveIdentityPrivateKey(_ pem: String, for identityID: UUID) throws {
        let ref = CredentialsStore.identityPrivateKeyReference(for: identityID)
        if let metaStore = self as? any CredentialsPublicKeyMetadataProviding {
            try metaStore.save(pem, reference: ref, publicKeyMetadata: AirTTYOpenSSHPublicKey.extractPublicKeyLine(fromPEM: pem))
        } else {
            try save(pem, reference: ref)
        }
    }

    func readIdentityPrivateKey(for identityID: UUID) throws -> String? {
        try read(reference: CredentialsStore.identityPrivateKeyReference(for: identityID))
    }

    func deleteIdentityPrivateKey(for identityID: UUID) throws {
        try delete(reference: CredentialsStore.identityPrivateKeyReference(for: identityID))
    }

    func saveIdentityPassword(_ password: String, for identityID: UUID) throws {
        try save(password, reference: CredentialsStore.identityPasswordReference(for: identityID))
    }

    func readIdentityPassword(for identityID: UUID) throws -> String? {
        try read(reference: CredentialsStore.identityPasswordReference(for: identityID))
    }

    func deleteIdentityPassword(for identityID: UUID) throws {
        try delete(reference: CredentialsStore.identityPasswordReference(for: identityID))
    }

    func saveIdentityPassphrase(_ passphrase: String, for identityID: UUID) throws {
        try save(passphrase, reference: CredentialsStore.identityPassphraseReference(for: identityID))
    }

    func readIdentityPassphrase(for identityID: UUID) throws -> String? {
        try read(reference: CredentialsStore.identityPassphraseReference(for: identityID))
    }

    func deleteIdentityPassphrase(for identityID: UUID) throws {
        try delete(reference: CredentialsStore.identityPassphraseReference(for: identityID))
    }

    func deleteAllIdentitySecrets(for identityID: UUID) throws {
        try deleteIdentityPrivateKey(for: identityID)
        try deleteIdentityPassword(for: identityID)
        try deleteIdentityPassphrase(for: identityID)
        let seURI = SSHIdentityProfile.secureEnclavePrivateKeyPath(for: identityID)
        try? SecureEnclaveKeyManager.shared.deleteKey(keyURI: seURI, credentialStore: self)
    }

    func saveJumpPrivateKey(_ pem: String, for channelID: UUID) throws {
        let ref = CredentialsStore.jumpPrivateKeyReference(for: channelID)
        if let metaStore = self as? any CredentialsPublicKeyMetadataProviding {
            try metaStore.save(pem, reference: ref, publicKeyMetadata: AirTTYOpenSSHPublicKey.extractPublicKeyLine(fromPEM: pem))
        } else {
            try save(pem, reference: ref)
        }
    }

    func readJumpPrivateKey(for channelID: UUID) throws -> String? {
        try read(reference: CredentialsStore.jumpPrivateKeyReference(for: channelID))
    }

    func deleteJumpPrivateKey(for channelID: UUID) throws {
        try delete(reference: CredentialsStore.jumpPrivateKeyReference(for: channelID))
    }

    func save(passphrase: String, for reference: AirTTYCredentialRef) throws {
        try save(passphrase, reference: reference.passphraseAccount)
    }

    func readPassphrase(for reference: AirTTYCredentialRef) throws -> String? {
        try read(reference: reference.passphraseAccount)
    }

    func deleteSavedCredentials(for reference: AirTTYCredentialRef) throws {
        try deletePassword(for: reference)
        try delete(reference: reference.passphraseAccount)
    }
}

public extension CredentialsStore {
    static func identityPrivateKeyReference(for identityID: UUID) -> String {
        "sshkey:identity:\(identityID.uuidString.lowercased())"
    }

    static func identityPasswordReference(for identityID: UUID) -> String {
        "identity:password:\(identityID.uuidString.lowercased())"
    }

    static func identityPassphraseReference(for identityID: UUID) -> String {
        "identity:passphrase:\(identityID.uuidString.lowercased())"
    }

    static func jumpPrivateKeyReference(for channelID: UUID) -> String {
        "sshkey:jump:\(channelID.uuidString.lowercased())"
    }

    static func identityID(fromKeychainPrivateKeyPath path: String) -> UUID? {
        let prefix = "keychain://identity/"
        guard path.lowercased().hasPrefix(prefix) else { return nil }
        let suffix = String(path.dropFirst(prefix.count))
            .trimmingCharacters(in: CharacterSet(charactersIn: "/").union(.whitespacesAndNewlines))
        return UUID(uuidString: suffix)
    }

    static func jumpChannelID(fromKeychainPrivateKeyPath path: String) -> UUID? {
        let prefix = "keychain://jump/"
        guard path.lowercased().hasPrefix(prefix) else { return nil }
        let suffix = String(path.dropFirst(prefix.count))
            .trimmingCharacters(in: CharacterSet(charactersIn: "/").union(.whitespacesAndNewlines))
        return UUID(uuidString: suffix)
    }

    static func resolveIdentityOrKeychainPEM(
        for configuration: SSHConnectionConfiguration,
        credentialStore: (any CredentialsStoring)?
    ) -> String? {
        try? resolveIdentityOrKeychainPEM(for: configuration, credentialStore: credentialStore, bookmarks: .system)
    }

    internal static func resolveIdentityOrKeychainPEM(
        for configuration: SSHConnectionConfiguration,
        credentialStore: (any CredentialsStoring)?,
        bookmarks: CredentialBookmarkResolver
    ) throws -> String? {
        if let override = configuration.privateKeyPEMOverride, !override.isEmpty {
            return override
        }

        if let store = configuration.revisionStore(credentialStore) {
            if let identityID = configuration.identityID,
               let pem = try? store.readIdentityPrivateKey(for: identityID),
               !pem.isEmpty {
                return pem
            }

            if let rawPath = configuration.identityFile {
                if let pathIdentityID = identityID(fromKeychainPrivateKeyPath: rawPath),
                   let pem = try? store.readIdentityPrivateKey(for: pathIdentityID),
                   !pem.isEmpty {
                    return pem
                }
                if let channelID = jumpChannelID(fromKeychainPrivateKeyPath: rawPath),
                   let pem = try? store.readJumpPrivateKey(for: channelID),
                   !pem.isEmpty {
                    return pem
                }
            }
        }

        return try resolvePrivateKeyPEM(for: configuration, credentialStore: credentialStore, bookmarks: bookmarks)
    }
}
#endif
