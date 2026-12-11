import Foundation
import Security
import SSHMonCore
import SSHMonShared

/// Strict iOS Keychain store for all sensitive tokens, SSH passwords, PEM private keys, and passphrases.
/// Secrets are NEVER written to UserDefaults or uploaded to sshmon-server.
public struct MobileKeychainStore: AirTTYCredentialStore {
    public static let shared = MobileKeychainStore(service: BrandConstants.iosSecretsKeychainService)
    public let service: String

    public init(service: String) {
        self.service = service
    }

    private static let authSessionKey = "mesh.auth.bundle.v1"
    private static let deviceMachineIDKey = "mesh.device.machine-id.v1"

    // MARK: - Raw Keychain Operations

    public var isAvailable: Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrSynchronizable as String: false,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var attributes: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &attributes)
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
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data else { return nil }
        return data
    }

    public func readString(account: String) -> String? {
        guard let data = readData(account: account) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    public func saveData(_ data: Data, account: String) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: false,
        ]
        let values = [kSecValueData as String: data]
        let status = SecItemUpdate(query as CFDictionary, values as CFDictionary)
        if status == errSecItemNotFound {
            var addQuery = query.merging(values) { _, value in value }
            addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
            guard addStatus == errSecSuccess else { throw KeychainStoreError.osStatus(addStatus) }
        } else if status != errSecSuccess {
            throw KeychainStoreError.osStatus(status)
        }
    }

    public func saveString(_ secret: String, account: String) throws {
        if secret.isEmpty {
            delete(account: account)
            return
        }
        try saveData(Data(secret.utf8), account: account)
    }

    private func itemQuery(account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: false,
        ]
    }

    public func delete(account: String) {
        SecItemDelete(itemQuery(account: account) as CFDictionary)
    }

    // MARK: - Typed Secret Helpers

    public struct StoredSSHSecrets: Sendable, Equatable {
        public var password: String = ""
        public var privateKeyPEM: String = ""
        public var passphrase: String = ""

        public init(password: String = "", privateKeyPEM: String = "", passphrase: String = "") {
            self.password = password
            self.privateKeyPEM = privateKeyPEM
            self.passphrase = passphrase
        }
    }

    public func save(password: String, for reference: AirTTYCredentialRef) throws {
        try saveData(Data(password.utf8), account: reference.passwordAccount)
    }

    func readPassword(for reference: AirTTYCredentialRef) -> String? {
        readString(account: reference.passwordAccount)
    }

    func deletePassword(for reference: AirTTYCredentialRef) throws {
        let status = SecItemDelete(itemQuery(account: reference.passwordAccount) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw KeychainStoreError.osStatus(status) }
    }

    func readServerKeyMaterial(serverID: UUID) -> StoredSSHSecrets {
        let prefix = "server.\(serverID.uuidString.lowercased())"
        return StoredSSHSecrets(
            privateKeyPEM: readString(account: "\(prefix).privateKey") ?? "",
            passphrase: readString(account: "\(prefix).passphrase") ?? ""
        )
    }

    func saveServerKeyMaterial(privateKeyPEM: String, passphrase: String, serverID: UUID) throws {
        let prefix = "server.\(serverID.uuidString.lowercased())"
        try saveString(privateKeyPEM, account: "\(prefix).privateKey")
        try saveString(passphrase, account: "\(prefix).passphrase")
    }

    public func deleteServerSecrets(serverID: UUID) {
        let prefix = "server.\(serverID.uuidString.lowercased())"
        delete(account: "\(prefix).password")
        delete(account: "\(prefix).privateKey")
        delete(account: "\(prefix).passphrase")
    }

    public func readJumpSecrets(jumpID: UUID) -> StoredSSHSecrets {
        let prefix = "jump.\(jumpID.uuidString.lowercased())"
        return StoredSSHSecrets(
            password: readPassword(for: .jump(jumpID)) ?? "",
            privateKeyPEM: readString(account: "\(prefix).privateKey") ?? "",
            passphrase: readString(account: "\(prefix).passphrase") ?? ""
        )
    }

    public func saveJumpSecrets(_ secrets: StoredSSHSecrets, jumpID: UUID) throws {
        let prefix = "jump.\(jumpID.uuidString.lowercased())"
        if secrets.password.isEmpty {
            try deletePassword(for: .jump(jumpID))
        } else {
            try save(password: secrets.password, for: .jump(jumpID))
        }
        try saveString(secrets.privateKeyPEM, account: "\(prefix).privateKey")
        try saveString(secrets.passphrase, account: "\(prefix).passphrase")
    }

    public func deleteJumpSecrets(jumpID: UUID) {
        let prefix = "jump.\(jumpID.uuidString.lowercased())"
        delete(account: "\(prefix).password")
        delete(account: "\(prefix).privateKey")
        delete(account: "\(prefix).passphrase")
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
