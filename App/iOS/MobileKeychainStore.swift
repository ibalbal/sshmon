import Foundation
import LocalAuthentication
import Security
import SSHMonCore
import SSHMonShared

public protocol MobileKeychainBackend: Sendable {
    func copyMatching(_ query: [String: Any], result: UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus
    func update(_ query: [String: Any], attributes: [String: Any]) -> OSStatus
    func add(_ query: [String: Any]) -> OSStatus
    func delete(_ query: [String: Any]) -> OSStatus
}

private struct SystemMobileKeychainBackend: MobileKeychainBackend {
    func copyMatching(_ query: [String: Any], result: UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus {
        SecItemCopyMatching(query as CFDictionary, result)
    }

    func update(_ query: [String: Any], attributes: [String: Any]) -> OSStatus {
        SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
    }

    func add(_ query: [String: Any]) -> OSStatus {
        SecItemAdd(query as CFDictionary, nil)
    }

    func delete(_ query: [String: Any]) -> OSStatus {
        SecItemDelete(query as CFDictionary)
    }
}

/// Strict iOS Keychain store for all sensitive tokens, SSH passwords, PEM private keys, and passphrases.
/// Secrets are NEVER written to UserDefaults or uploaded to sshmon-server.
public struct MobileKeychainStore: Sendable {
    public static let shared = MobileKeychainStore(service: BrandConstants.iosSecretsKeychainService)
    public let service: String
    let backend: any MobileKeychainBackend

    public init(service: String, backend: (any MobileKeychainBackend)? = nil) {
        self.service = service
        self.backend = backend ?? SystemMobileKeychainBackend()
    }

    private static let authSessionKey = "mesh.auth.bundle.v1"
    private static let deviceMachineIDKey = "mesh.device.machine-id.v1"

    // MARK: - Raw Keychain Operations

    // Use a fresh context for each unattended query, including metadata probes.
    func copyMatching(_ query: [String: Any], silent: Bool = true, result: UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus {
        var query = query
        if silent {
            let context = LAContext()
            context.interactionNotAllowed = true
            query[kSecUseAuthenticationContext as String] = context
        }
        return backend.copyMatching(query, result: result)
    }

    public var isAvailable: Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrSynchronizable as String: false,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var attributes: CFTypeRef?
        let status = copyMatching(query, result: &attributes)
        return status == errSecSuccess || status == errSecItemNotFound
    }

    public func readData(account: String) -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: false,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        let status = copyMatching(query, result: &item)
        guard status == errSecSuccess, let data = item as? Data else { return nil }
        return data
    }

    public func readString(account: String) -> String? {
        guard let data = readData(account: account) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    public func saveData(_ data: Data, account: String, genericAttribute: Data? = nil) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: false,
        ]
        var values: [String: Any] = [kSecValueData as String: data]
        if let genericAttribute {
            values[kSecAttrGeneric as String] = genericAttribute
        }
        let status = backend.update(query, attributes: values)
        if status == errSecItemNotFound {
            var addQuery = query.merging(values) { _, value in value }
            addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            let addStatus = backend.add(addQuery)
            guard addStatus == errSecSuccess else { throw KeychainStoreError.osStatus(addStatus) }
        } else if status != errSecSuccess {
            throw KeychainStoreError.osStatus(status)
        }
    }

    public func saveString(_ secret: String, account: String, genericAttribute: Data? = nil) throws {
        if secret.isEmpty {
            delete(account: account)
            return
        }
        try saveData(Data(secret.utf8), account: account, genericAttribute: genericAttribute)
    }

    func itemQuery(account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: false,
        ]
    }

    public func delete(account: String) {
        _ = backend.delete(itemQuery(account: account))
    }

    /// Non-secret existence check using `kSecReturnAttributes` only (never reads secret data).
    public func hasItem(account: String) -> Bool {
        var query = itemQuery(account: account)
        query[kSecReturnAttributes as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        return copyMatching(query, result: &item) == errSecSuccess
    }

    /// Complete SSH material of ONE immutable credential revision (or of an editor draft). Value type only:
    /// never stored in long-lived tasks, fakes or errors.
    public struct StoredSSHSecrets: Sendable, Equatable {
        public var password: String = ""
        public var privateKeyPEM: String = ""
        public var passphrase: String = ""

        public init(password: String = "", privateKeyPEM: String = "", passphrase: String = "") {
            self.password = password
            self.privateKeyPEM = privateKeyPEM
            self.passphrase = passphrase
        }

        public var isEmpty: Bool {
            password.isEmpty && privateKeyPEM.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && passphrase.isEmpty
        }
    }

    public func readAuthBundleData() -> Data? {
        readData(account: Self.authSessionKey)
    }

    public func saveAuthBundleData(_ data: Data) throws {
        try saveData(data, account: Self.authSessionKey)
    }

    public func clearAuthBundle() {
        delete(account: Self.authSessionKey)
    }

    // MARK: - Stable Hardware-Bound Device Identity (Survives App Reinstall)

    public static func normalizedDeviceMachineID(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty, trimmed.utf8.count <= 128 else { return nil }
        guard !trimmed.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) else {
            return nil
        }
        let compact = trimmed.replacingOccurrences(of: "-", with: "")
        guard !compact.isEmpty else { return nil }
        if compact.allSatisfy({ $0 == "0" }) || compact.allSatisfy({ $0 == "f" }) {
            return nil
        }
        if ["unknown", "none", "null", "default"].contains(compact) {
            return nil
        }
        return trimmed
    }

    /// Reads the Keychain-persisted stable device ID (survives uninstall/reinstall on iOS)
    /// or seeds one from `seedProvider` (e.g. `UIDevice.current.identifierForVendor`) / fresh UUID.
    public func readOrCreateDeviceMachineID(seedProvider: () -> String? = { nil }) -> String {
        if let existing = Self.normalizedDeviceMachineID(readString(account: Self.deviceMachineIDKey)) {
            return existing
        }
        let resolved = Self.normalizedDeviceMachineID(seedProvider()) ?? UUID().uuidString.lowercased()
        try? saveString(resolved, account: Self.deviceMachineIDKey)
        return resolved
    }

    public enum KeychainStoreError: Error, LocalizedError {
        case osStatus(OSStatus)
        public var errorDescription: String? {
            switch self {
            case .osStatus(let code):
                return "iOS 钥匙串写入失败（状态码 \(code)）。"
            }
        }
    }
}
