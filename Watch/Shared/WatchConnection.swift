import Foundation
import Security
import ServerMonitorShared

enum WatchSource: String, CaseIterable, Identifiable {
    case mac, server
    var id: String { rawValue }
    var title: String { self == .mac ? "Mac 共享" : "服务器直连" }
    var savedAddress: String { WatchConnection.defaults.string(forKey: "watch.\(rawValue).address.v1") ?? "" }
}

private final class NoRedirects: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

enum WatchCredential {
    private static func query(_ source: WatchSource) -> [String: Any] {
        var fields: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "local.servermonitor.watch.bridge", kSecAttrAccount as String: source.rawValue]
        if let group = Bundle.main.object(forInfoDictionaryKey: "WatchKeychainGroup") as? String,
           !group.isEmpty, !group.contains("$(") { fields[kSecAttrAccessGroup as String] = group }
        return fields
    }
    static func read(_ source: WatchSource) -> String {
        var fields = query(source)
        fields[kSecReturnData as String] = true
        fields[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(fields as CFDictionary, &item) == errSecSuccess, let data = item as? Data else { return "" }
        return String(data: data, encoding: .utf8) ?? ""
    }
    static func save(_ value: String, source: WatchSource) throws {
        let attributes: [String: Any] = [kSecValueData as String: Data(value.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
        let status = SecItemUpdate(query(source) as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var fields = query(source)
            fields.merge(attributes) { _, new in new }
            guard SecItemAdd(fields as CFDictionary, nil) == errSecSuccess else { throw CredentialError.save }
        } else if status != errSecSuccess { throw CredentialError.save }
    }
    static func delete(_ source: WatchSource) throws {
        let status = SecItemDelete(query(source) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw CredentialError.save }
    }
    enum CredentialError: Error, LocalizedError {
        case save
        var errorDescription: String? { "无法更新安全存储，请稍后重试。" }
    }
}

enum WatchConnection {
    static var group: String? {
        guard let value = Bundle.main.object(forInfoDictionaryKey: "WatchAppGroup") as? String,
              !value.isEmpty, !value.contains("$(") else { return nil }
        return value
    }
    static var defaults: UserDefaults { group.flatMap(UserDefaults.init(suiteName:)) ?? .standard }
    static func cacheURL(_ source: WatchSource) -> URL? {
        guard let group, let root = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group) else { return nil }
        return root.appendingPathComponent("watch-\(source.rawValue)-snapshots-v1.json")
    }
    static func cached(_ source: WatchSource) -> WatchCatalog? {
        guard let url = cacheURL(source), let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: WatchCatalog.maximumBytes + 1) else { return nil }
        return try? WatchCatalog.decode(data)
    }
    static func save(_ catalog: WatchCatalog, source: WatchSource) {
        guard let url = cacheURL(source), let data = try? catalog.encoded() else { return }
        try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
    static func clear(_ source: WatchSource) {
        if let url = cacheURL(source) { try? FileManager.default.removeItem(at: url) }
    }
}

enum WatchFetcher {
    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 10
        configuration.timeoutIntervalForResource = 15
        configuration.urlCache = nil
        return URLSession(configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
    }()
    static func fetch(address: String, token: String) async throws -> WatchCatalog {
        var request = URLRequest(url: try WatchEndpoint.url(from: address))
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse else { throw WatchTransportError.invalidData }
        guard http.statusCode != 401 else { throw WatchTransportError.unauthorized }
        guard http.statusCode == 200 else { throw WatchTransportError.serverUnavailable }
        guard response.expectedContentLength <= WatchCatalog.maximumBytes else { throw WatchTransportError.invalidData }
        var data = Data()
        for try await byte in bytes {
            try Task.checkCancellation()
            guard data.count < WatchCatalog.maximumBytes else { throw WatchTransportError.invalidData }
            data.append(byte)
        }
        let catalog = try WatchCatalog.decode(data)
        return catalog
    }
}
