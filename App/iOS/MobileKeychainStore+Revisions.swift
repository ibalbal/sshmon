import Foundation
import Security
import SSHMonCore

/// Immutable credential revisions (P2-09 R2 §5.4). Every item is addressed by
/// `(accountScope, recordKind, recordID, credentialRevision, field)` and is only ever ADDED, never updated in
/// place; a revision becomes visible solely through the committed configuration manifest.
extension MobileKeychainStore {
    public enum CredentialField: String, Codable, CaseIterable, Sendable {
        case password, privateKey, passphrase
    }

    /// Temporary or structural Keychain failure. Never converted into a persistent "unavailable" marker.
    public enum RevisionError: Error, Equatable, LocalizedError {
        /// Device locked / interaction not allowed / other transient status: retry after unlock.
        case unavailable(OSStatus)
        /// A revision key already exists: revisions are immutable, a fresh revision ID is required.
        case revisionExists
        /// The manifest expects a field that the revision does not hold.
        case incomplete(CredentialField)

        public var errorDescription: String? {
            switch self {
            case .unavailable(let status): "钥匙串暂时不可读（状态码 \(status)），请解锁设备后重试。"
            case .revisionExists: "凭据修订已存在，已拒绝覆盖。"
            case .incomplete(let field): "凭据修订缺少字段 \(field.rawValue)，已拒绝使用。"
            }
        }
    }

    public struct RevisionKey: Hashable, Sendable {
        public let scope: String
        public let reference: AirTTYCredentialRef
        public let revision: String

        public init(scope: String, reference: AirTTYCredentialRef, revision: String) {
            self.scope = scope
            self.reference = reference
            self.revision = revision
        }

        static let prefix = "rev/"

        /// `rev/<scope>/<kind>/<id>/<revision>/`: every field item of this revision lives under it.
        var base: String { "\(Self.prefix)\(scope)/\(Self.recordPath(reference))/\(revision)/" }

        func account(_ field: CredentialField) -> String { base + field.rawValue }

        /// The revision base of a well-formed revision item of `scope`; `nil` for any other account (another
        /// account scope, a legacy fixed key, or a malformed name — none of which a scoped GC may touch).
        static func base(ofAccount account: String, scope: String) -> String? {
            let scoped = "\(prefix)\(scope)/"
            guard account.hasPrefix(scoped) else { return nil }
            let parts = account.dropFirst(scoped.count).split(separator: "/", omittingEmptySubsequences: false)
            guard parts.count == 4, ["server", "jump"].contains(parts[0]), UUID(uuidString: String(parts[1])) != nil,
                  !parts[2].isEmpty, CredentialField(rawValue: String(parts[3])) != nil else { return nil }
            return "\(scoped)\(parts[0])/\(parts[1])/\(parts[2])/"
        }

        static func recordPath(_ reference: AirTTYCredentialRef) -> String {
            switch reference {
            case .server(let id): "server/\(id.uuidString.lowercased())"
            case .jump(let id): "jump/\(id.uuidString.lowercased())"
            }
        }
    }

    // MARK: Revisioned items

    /// Adds one field of a fresh revision (`SecItemAdd` only). An existing key is a hard error, never overwritten.
    func addRevisionField(_ value: String, key: RevisionKey, field: CredentialField) throws {
        var query = itemQuery(account: key.account(field))
        query[kSecValueData as String] = Data(value.utf8)
        query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let status = backend.add(query)
        if status == errSecDuplicateItem { throw RevisionError.revisionExists }
        guard status == errSecSuccess else { throw KeychainStoreError.osStatus(status) }
    }

    /// Attribute-only existence check (never returns secret data).
    func revisionFieldExists(key: RevisionKey, field: CredentialField) throws -> Bool {
        try attributeExists(account: key.account(field))
    }

    /// Reads one field of one revision. `nil` only for `errSecItemNotFound`; any other status throws.
    func readRevisionField(key: RevisionKey, field: CredentialField, silent: Bool) throws -> String? {
        try readStrict(account: key.account(field), silent: silent)
    }

    func deleteRevision(_ key: RevisionKey) {
        for field in CredentialField.allCases { delete(account: key.account(field)) }
    }

    // MARK: Pre-revision (legacy) items

    static func legacyAccount(_ reference: AirTTYCredentialRef, field: CredentialField) -> String {
        switch field {
        case .password: reference.passwordAccount
        case .passphrase: reference.passphraseAccount
        case .privateKey:
            switch reference {
            case .server(let id): "server.\(id.uuidString.lowercased()).privateKey"
            case .jump(let id): "jump.\(id.uuidString.lowercased()).privateKey"
            }
        }
    }

    /// Legacy material is read only during an authorized authentication or an explicit edit (R2 §5.5).
    func readLegacyField(_ reference: AirTTYCredentialRef, field: CredentialField, silent: Bool = true) throws -> String? {
        try readStrict(account: Self.legacyAccount(reference, field: field), silent: silent)
    }

    func legacyFieldExists(_ reference: AirTTYCredentialRef, field: CredentialField) throws -> Bool {
        try attributeExists(account: Self.legacyAccount(reference, field: field))
    }

    /// Attribute-only read of the non-secret public key a pre-revision build stored in `kSecAttrGeneric`.
    /// Never reads the PEM and never writes anything back.
    func legacyPublicKeyAttribute(_ reference: AirTTYCredentialRef) -> String? {
        var query = itemQuery(account: Self.legacyAccount(reference, field: .privateKey))
        query[kSecReturnAttributes as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard copyMatching(query, result: &item) == errSecSuccess,
              let data = (item as? [String: Any])?[kSecAttrGeneric as String] as? Data,
              let line = String(data: data, encoding: .utf8) else { return nil }
        return AirTTYOpenSSHPublicKey.normalizedPublicKeyLine(from: line)
    }

    func deleteLegacy(_ reference: AirTTYCredentialRef) {
        for field in CredentialField.allCases { delete(account: Self.legacyAccount(reference, field: field)) }
    }

    // MARK: Enumeration for lazy GC (attribute-only)

    func allAccounts() throws -> [String] {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrSynchronizable as String: false,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll,
        ]
        var items: CFTypeRef?
        let status = copyMatching(query, result: &items)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess else { throw RevisionError.unavailable(status) }
        let list = items as? [[String: Any]] ?? (items as? [String: Any]).map { [$0] } ?? []
        return list.compactMap { $0[kSecAttrAccount as String] as? String }
    }

    // MARK: Strict primitives

    private func attributeExists(account: String) throws -> Bool {
        var query = itemQuery(account: account)
        query[kSecReturnAttributes as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = copyMatching(query, result: &item)
        if status == errSecItemNotFound { return false }
        guard status == errSecSuccess else { throw RevisionError.unavailable(status) }
        return true
    }

    private func readStrict(account: String, silent: Bool) throws -> String? {
        var query = itemQuery(account: account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = copyMatching(query, silent: silent, result: &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = item as? Data else { throw RevisionError.unavailable(status) }
        return String(data: data, encoding: .utf8)
    }
}
