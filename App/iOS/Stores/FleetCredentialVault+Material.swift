import Foundation
import SSHMonCore

extension FleetCredentialVault {
    /// Immutable value captured by credential sources: descriptors only, never material.
    public struct ReadContext: Sendable {
        let keychain: MobileKeychainStore
        let scope: String
        let materials: [String: FleetCredentialMaterial]
        let legacyRecords: Set<String>
    }

    public var readContext: ReadContext {
        ReadContext(keychain: keychain, scope: scope, materials: manifest.materials, legacyRecords: manifest.legacyRecords)
    }

    // MARK: Reads

    /// Reads requested fields of exactly `revision` (or the legacy fixed keys of an unmigrated record when
    /// `revision == nil`). Never mixes fields from different revisions or records.
    public static func readMaterial(
        _ context: ReadContext, reference: AirTTYCredentialRef, revision: String?,
        fields: Set<MobileKeychainStore.CredentialField>? = nil, silent: Bool = false
    ) throws -> MobileKeychainStore.StoredSSHSecrets? {
        let key = FleetConfigurationManifest.recordKey(reference)
        if let revision {
            guard let descriptor = context.materials[key], descriptor.authenticationRevision == revision else { return nil }
            let revisionKey = MobileKeychainStore.RevisionKey(scope: context.scope, reference: reference, revision: descriptor.revision)
            var secrets = MobileKeychainStore.StoredSSHSecrets()
            for field in descriptor.fields where fields?.contains(field) ?? true {
                guard let value = try context.keychain.readRevisionField(key: revisionKey, field: field, silent: silent) else {
                    throw MobileKeychainStore.RevisionError.incomplete(field)
                }
                Self.assign(value, field: field, to: &secrets)
            }
            return secrets
        }
        guard context.legacyRecords.contains(key) else { return nil }
        var secrets = MobileKeychainStore.StoredSSHSecrets()
        for field in MobileKeychainStore.CredentialField.allCases where fields?.contains(field) ?? true {
            if let value = try context.keychain.readLegacyField(reference, field: field, silent: silent) {
                Self.assign(value, field: field, to: &secrets)
            }
        }
        return secrets
    }

    /// Current committed material of a record, for an explicit edit / save only.
    public func currentMaterial(for reference: AirTTYCredentialRef) throws -> MobileKeychainStore.StoredSSHSecrets? {
        try Self.readMaterial(readContext, reference: reference, revision: manifest.authenticationRevision(for: reference))
    }

    /// Non-secret inline key metadata for rendering, target construction and planning: manifest descriptors, or
    /// for unmigrated legacy records an attribute-only Keychain lookup. Never reads PEM, never writes back.
    public func inlineKeyMetadata(for reference: AirTTYCredentialRef) -> (hasPrivateKey: Bool, publicKey: String?, keyType: String?) {
        if let descriptor = manifest.material(for: reference) {
            return (descriptor.fields.contains(.privateKey), descriptor.publicKey, descriptor.keyType)
        }
        guard manifest.isLegacy(reference) else { return (false, nil, nil) }
        if let line = keychain.legacyPublicKeyAttribute(reference) {
            return (true, line, try? AirTTYOpenSSHPublicKey.parsePublicKey(line).algorithm)
        }
        return ((try? keychain.legacyFieldExists(reference, field: .privateKey)) ?? true, nil, nil)
    }

    static func descriptor(for material: MobileKeychainStore.StoredSSHSecrets, revision: String) throws -> FleetCredentialMaterial {
        let fields = fieldValues(material).map(\.0)
        var publicKey: String?
        var keyType: String?
        let pem = material.privateKeyPEM.trimmingCharacters(in: .whitespacesAndNewlines)
        if !pem.isEmpty {
            let line: String
            do {
                line = try AirTTYLegacyEncryptedPEM.publicKeyLine(
                    fromPEM: pem, passphrase: material.passphrase.isEmpty ? nil : material.passphrase
                )
            } catch {
                throw Failure.publicKeyUnavailable
            }
            guard let parsed = try? AirTTYOpenSSHPublicKey.parsePublicKey(line) else { throw Failure.publicKeyUnavailable }
            publicKey = parsed.authorizedKeyLine
            keyType = parsed.algorithm
        }
        return FleetCredentialMaterial(revision: revision, fields: fields, publicKey: publicKey, keyType: keyType)
    }

    static func fieldValues(_ material: MobileKeychainStore.StoredSSHSecrets) -> [(MobileKeychainStore.CredentialField, String)] {
        var values: [(MobileKeychainStore.CredentialField, String)] = []
        if !material.password.isEmpty { values.append((.password, material.password)) }
        if !material.privateKeyPEM.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            values.append((.privateKey, material.privateKeyPEM))
            if !material.passphrase.isEmpty { values.append((.passphrase, material.passphrase)) }
        }
        return values
    }

    private static func assign(_ value: String, field: MobileKeychainStore.CredentialField, to secrets: inout MobileKeychainStore.StoredSSHSecrets) {
        switch field {
        case .password: secrets.password = value
        case .privateKey: secrets.privateKeyPEM = value
        case .passphrase: secrets.passphrase = value
        }
    }
}
