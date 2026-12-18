#if os(macOS)
import SSHMonCore
import SSHMonShared
import Foundation
import Security
import LocalAuthentication

/// Passwords and key passphrases are persisted only through Keychain, never UserDefaults.
public protocol CredentialsStoring: Sendable {
    func read(reference: String) throws -> String?
    func save(_ secret: String, reference: String) throws
    func delete(reference: String) throws
    func delete(prefix: String) throws
}

/// Optional non-secret Keychain attribute reader/writer (`kSecReturnAttributes` ONLY — never reads secret data).
public protocol CredentialsPublicKeyMetadataProviding: Sendable {
    func readPublicKeyMetadata(reference: String) -> String?
    func save(_ secret: String, reference: String, publicKeyMetadata: String?) throws
}

public final class CredentialsStore: CredentialsStoring, CredentialsPublicKeyMetadataProviding, AirTTYCredentialStore, @unchecked Sendable {
    private let service: String
    private let allowInteraction: Bool
    public init(service: String = BrandConstants.macCredentialsKeychainService, allowInteraction: Bool = true) {
        self.service = service; self.allowInteraction = allowInteraction
    }

    public var isAvailable: Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrSynchronizable as String: false,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecUseAuthenticationUI as String: kSecUseAuthenticationUIFail,
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        return status == errSecSuccess || status == errSecItemNotFound
    }

    public func read(reference: String) throws -> String? {
        let query = readQuery(reference: reference)
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = item as? Data else { throw CredentialsError.keychain(status) }
        return String(data: data, encoding: .utf8)
    }

    /// Query-scoped only: automatic recovery must not change the process-wide
    /// Keychain UI setting and accidentally break a simultaneous manual login.
    func readQuery(reference: String) -> [String: Any] {
        var query = base(reference)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        if !allowInteraction {
            let context = LAContext()
            context.interactionNotAllowed = true
            // Some restricted/headless sessions cannot retain LAContext state.
            // Do not attach a context that reports interaction as permitted.
            if context.interactionNotAllowed {
                query[kSecUseAuthenticationContext as String] = context
            } else {
                // Public query-scoped fallback on a system that cannot retain
                // LAContext state. Requires errSecInteractionNotAllowed instead
                // of UI; actual desktop authorization remains an integration test.
                // https://developer.apple.com/documentation/security/ksecuseauthenticationuifail
                query[kSecUseAuthenticationUI as String] = kSecUseAuthenticationUIFail
            }
        }
        return query
    }

    public func save(_ secret: String, reference: String) throws {
        try save(secret, reference: reference, publicKeyMetadata: nil)
    }

    public func save(_ secret: String, reference: String, publicKeyMetadata: String?) throws {
        let query = base(reference)
        let data = Data(secret.utf8)
        let metaData = AirTTYOpenSSHPublicKey.normalizedPublicKeyLine(from: publicKeyMetadata).map { Data($0.utf8) }
        var updates: [String: Any] = [kSecValueData as String: data]
        if let metaData {
            updates[kSecAttrGeneric as String] = metaData
        }
        // Revision accounts are insert-only, even if a retry collides with an unpublished write.
        let status = reference.contains(".revision.") ? errSecItemNotFound :
            SecItemUpdate(query as CFDictionary, updates as CFDictionary)
        if status == errSecItemNotFound {
            var insertion = query
            insertion[kSecValueData as String] = data
            if let metaData {
                insertion[kSecAttrGeneric as String] = metaData
            }
            insertion[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            let addStatus = SecItemAdd(insertion as CFDictionary, nil)
            guard addStatus == errSecSuccess else { throw CredentialsError.keychain(addStatus) }
        } else if status != errSecSuccess { throw CredentialsError.keychain(status) }
    }

    /// Reads ONLY non-secret public key metadata stored in `kSecAttrGeneric` (`kSecReturnAttributes` only, never `kSecReturnData`).
    public func readPublicKeyMetadata(reference: String) -> String? {
        var query = base(reference)
        query[kSecReturnAttributes as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        query[kSecUseAuthenticationUI as String] = kSecUseAuthenticationUIFail
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess,
              let dict = item as? [String: Any],
              let generic = dict[kSecAttrGeneric as String] as? Data,
              let raw = String(data: generic, encoding: .utf8) else {
            return nil
        }
        return AirTTYOpenSSHPublicKey.normalizedPublicKeyLine(from: raw)
    }

    public func delete(reference: String) throws {
        let status = SecItemDelete(base(reference) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw CredentialsError.keychain(status) }
    }

    public func delete(prefix: String) throws {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                   kSecAttrService as String: service,
                                   kSecReturnAttributes as String: true,
                                   kSecMatchLimit as String: kSecMatchLimitAll]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return }
        guard status == errSecSuccess else { throw CredentialsError.keychain(status) }
        for item in result as? [[String: Any]] ?? [] {
            if let account = item[kSecAttrAccount as String] as? String, account.hasPrefix(prefix) {
                try delete(reference: account)
            }
        }
    }

    private func base(_ reference: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
         kSecAttrAccount as String: reference, kSecAttrSynchronizable as String: false]
    }
}

public enum CredentialsError: Error, LocalizedError, Sendable {
    case keychain(OSStatus)
    public var errorDescription: String? { "钥匙串不可用或访问被拒绝；凭据没有保存。" }
}
#endif
