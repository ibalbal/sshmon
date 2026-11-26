import Foundation
import Security
import SSHMonShared

enum WatchCredential {
    private static let service = "com.sshmon.watch.bridge"
    private static let unifiedAccount = "unified.watchToken.v2"
    private static let legacyAccounts = ["mac", "server"]

    private static var configuredAccessGroup: String? {
        guard let group = Bundle.main.object(forInfoDictionaryKey: "WatchKeychainGroup") as? String,
              !group.isEmpty, !group.contains("$(") else { return nil }
        return group
    }

    private static func query(account: String = unifiedAccount, includeAccessGroup: Bool = true) -> [String: Any] {
        var fields: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        if includeAccessGroup, let group = configuredAccessGroup {
            fields[kSecAttrAccessGroup as String] = group
        }
        return fields
    }

    private static func isAccessGroupFallbackStatus(_ status: OSStatus) -> Bool {
        status == errSecMissingEntitlement || status == errSecParam
    }

    static var hasToken: Bool { !read().isEmpty }

    static func read() -> String {
        if let value = readAccount(unifiedAccount, includeAccessGroup: true) {
            return value
        }
        if configuredAccessGroup != nil, let fallback = readAccount(unifiedAccount, includeAccessGroup: false) {
            return fallback
        }
        return ""
    }

    private static func readAccount(_ account: String, includeAccessGroup: Bool) -> String? {
        var fields = query(account: account, includeAccessGroup: includeAccessGroup)
        fields[kSecReturnData as String] = true
        fields[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(fields as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data,
              let text = String(data: data, encoding: .utf8), !text.isEmpty else {
            return nil
        }
        return text
    }

    static func save(_ value: String) throws {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            try delete()
            return
        }
        guard WatchSyncContract.isValidWatchToken(trimmed) else {
            throw CredentialError.invalidToken
        }
        if try saveAccount(trimmed, includeAccessGroup: true) {
            return
        }
        if configuredAccessGroup != nil, try saveAccount(trimmed, includeAccessGroup: false) {
            return
        }
        throw CredentialError.save
    }

    private static func saveAccount(_ value: String, includeAccessGroup: Bool) throws -> Bool {
        let attributes: [String: Any] = [
            kSecValueData as String: Data(value.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        let baseQuery = query(account: unifiedAccount, includeAccessGroup: includeAccessGroup)
        let status = SecItemUpdate(baseQuery as CFDictionary, attributes as CFDictionary)
        if status == errSecSuccess {
            return true
        }
        if isAccessGroupFallbackStatus(status) {
            return false
        }
        if status == errSecItemNotFound {
            var fields = baseQuery
            fields.merge(attributes) { _, new in new }
            var addStatus = SecItemAdd(fields as CFDictionary, nil)
            if addStatus == errSecDuplicateItem {
                _ = SecItemDelete(baseQuery as CFDictionary)
                addStatus = SecItemAdd(fields as CFDictionary, nil)
            }
            if addStatus == errSecSuccess { return true }
            if isAccessGroupFallbackStatus(addStatus) { return false }
        }
        throw CredentialError.save
    }

    static func delete() throws {
        for account in [unifiedAccount] + legacyAccounts {
            for includeGroup in [true, false] {
                let status = SecItemDelete(query(account: account, includeAccessGroup: includeGroup) as CFDictionary)
                if status != errSecSuccess
                    && status != errSecItemNotFound
                    && !isAccessGroupFallbackStatus(status) {
                    throw CredentialError.save
                }
            }
        }
    }

    enum CredentialError: Error, LocalizedError {
        case save, invalidToken
        var errorDescription: String? {
            switch self {
            case .save: "无法更新安全存储，请稍后重试。"
            case .invalidToken: "同步令牌格式无效，请在 iPhone 重新登录同步。"
            }
        }
    }
}
