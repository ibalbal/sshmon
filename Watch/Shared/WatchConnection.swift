import Foundation
import Security
import SSHMonShared

enum WatchDataChannel: String, Codable, CaseIterable, Identifiable, Sendable {
    case iphoneBluetooth
    case cloudServer
    case cached

    var id: String { rawValue }

    var title: String {
        switch self {
        case .iphoneBluetooth: "iPhone 蓝牙直推"
        case .cloudServer: "云端聚合直连"
        case .cached: "本地快照"
        }
    }

    var summaryLabel: String {
        switch self {
        case .iphoneBluetooth: "iPhone 蓝牙同步"
        case .cloudServer: "云端多机聚合"
        case .cached: "本地快照"
        }
    }

    var badgeTitle: String {
        switch self {
        case .iphoneBluetooth: "iPhone 蓝牙"
        case .cloudServer: "云端聚合"
        case .cached: "本地快照"
        }
    }
}

private final class NoRedirects: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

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

enum WatchConnection {
    static let unifiedCacheFilename = "watch-unified-snapshots-v2.json"

    private static let serverURLKey = "watch.server.url.v2"
    private static let pairedKey = "watch.phone.paired.v2"
    private static let disconnectedAtKey = "watch.phone.disconnectedAt.v2"
    private static let lastPhonePushAtKey = "watch.phone.lastPushAt.v2"
    private static let lastPhonePayloadSyncedAtKey = "watch.phone.lastPayloadSyncedAt.v2"
    private static let lastPhonePayloadHadCatalogKey = "watch.phone.lastPayloadHadCatalog.v2"
    private static let lastCacheUpdatedAtKey = "watch.cache.updatedAt.v2"
    private static let savedChannelKey = "watch.cache.channel.v2"
    private static let selectedHostKey = "watch.selected-host.v2"
    private static let legacyMigratedKey = "watch.legacy-migrated.v2"

    static var group: String? {
        guard let value = Bundle.main.object(forInfoDictionaryKey: "WatchAppGroup") as? String,
              !value.isEmpty, !value.contains("$(") else { return nil }
        return value
    }

    static var sharedContainerURL: URL? {
        guard let group else { return nil }
        return FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group)
    }

    static var isAppGroupAvailable: Bool {
        sharedContainerURL != nil
    }

    static var defaults: UserDefaults {
        if let group, sharedContainerURL != nil, let sharedDefaults = UserDefaults(suiteName: group) {
            return sharedDefaults
        }
        return .standard
    }

    private static var containerRootURL: URL? {
        if let shared = sharedContainerURL {
            return shared
        }
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)
            .first?
            .appendingPathComponent("SSHMonWatchCache", isDirectory: true)
    }

    static var cacheURL: URL? {
        containerRootURL?.appendingPathComponent(unifiedCacheFilename)
    }

    private static func legacyCacheURLs(_ rawSource: String) -> [URL] {
        let filename = "watch-\(rawSource)-snapshots-v1.json"
        var urls: [URL] = []
        if let root = containerRootURL {
            urls.append(root.appendingPathComponent(filename))
        }
        if sharedContainerURL == nil,
           let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first {
            let fallback = caches.appendingPathComponent(filename)
            if !urls.contains(fallback) {
                urls.append(fallback)
            }
        }
        return urls
    }

    static var serverURL: String {
        defaults.string(forKey: serverURLKey) ?? ""
    }

    static func setServerURL(_ raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            defaults.removeObject(forKey: serverURLKey)
        } else if let normalized = try? WatchEndpoint.normalizedBaseURL(from: trimmed) {
            defaults.set(normalized, forKey: serverURLKey)
        }
    }

    static var isPaired: Bool {
        defaults.bool(forKey: pairedKey)
    }

    static func setPaired(_ value: Bool) {
        defaults.set(value, forKey: pairedKey)
        if value {
            defaults.removeObject(forKey: disconnectedAtKey)
        }
    }

    static var disconnectedAt: Date? {
        let seconds = defaults.double(forKey: disconnectedAtKey)
        return seconds > 0 ? Date(timeIntervalSince1970: seconds) : nil
    }

    static var lastPhonePushAt: Date? {
        let seconds = defaults.double(forKey: lastPhonePushAtKey)
        return seconds > 0 ? Date(timeIntervalSince1970: seconds) : nil
    }

    static var lastPhonePayloadSyncedAt: Date? {
        let seconds = defaults.double(forKey: lastPhonePayloadSyncedAtKey)
        return seconds > 0 ? Date(timeIntervalSince1970: seconds) : nil
    }

    static func setLastPhonePayloadSyncedAt(_ date: Date?, hadCatalog: Bool = true) {
        if let date, date.timeIntervalSince1970.isFinite, date.timeIntervalSince1970 > 0 {
            defaults.set(date.timeIntervalSince1970, forKey: lastPhonePayloadSyncedAtKey)
            defaults.set(hadCatalog, forKey: lastPhonePayloadHadCatalogKey)
        } else {
            defaults.removeObject(forKey: lastPhonePayloadSyncedAtKey)
            defaults.removeObject(forKey: lastPhonePayloadHadCatalogKey)
        }
    }

    static var lastPhonePayloadHadCatalog: Bool {
        defaults.bool(forKey: lastPhonePayloadHadCatalogKey)
    }

    static var lastCacheUpdatedAt: Date? {
        let seconds = defaults.double(forKey: lastCacheUpdatedAtKey)
        return seconds > 0 ? Date(timeIntervalSince1970: seconds) : nil
    }

    static var savedChannel: WatchDataChannel {
        defaults.string(forKey: savedChannelKey).flatMap(WatchDataChannel.init(rawValue:)) ?? .cached
    }

    static var selectedWidgetHostID: UUID? {
        migrateLegacyIfNeeded()
        guard let raw = defaults.string(forKey: selectedHostKey) else { return nil }
        return UUID(uuidString: raw)
    }

    static func setSelectedWidgetHostID(_ id: UUID?) {
        if let id {
            defaults.set(id.uuidString, forKey: selectedHostKey)
        } else {
            defaults.removeObject(forKey: selectedHostKey)
        }
    }

    static var isConfigured: Bool {
        migrateLegacyIfNeeded()
        return isPaired || (!serverURL.isEmpty && WatchCredential.hasToken) || cached() != nil
    }

    @discardableResult
    private static func writeAtomically(_ data: Data, to url: URL) -> Bool {
        let dir = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        do {
            try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            return true
        } catch {
            do {
                try data.write(to: url, options: [.atomic])
                return true
            } catch {
                return false
            }
        }
    }

    static func migrateLegacyIfNeeded() {
        let store = defaults
        guard !store.bool(forKey: legacyMigratedKey) else { return }

        let preferredLegacy = store.string(forKey: "watch.source.v1") ?? "server"
        let legacyOrder = preferredLegacy == "mac" ? ["mac", "server"] : ["server", "mac"]

        if store.string(forKey: selectedHostKey) == nil {
            for source in legacyOrder {
                if let saved = store.string(forKey: "watch.\(source).selected-host.v1"),
                   UUID(uuidString: saved) != nil {
                    store.set(saved, forKey: selectedHostKey)
                    break
                }
            }
        }

        guard let unifiedURL = cacheURL else { return }
        let dir = unifiedURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        if FileManager.default.fileExists(atPath: unifiedURL.path) {
            removeLegacyCacheFiles()
            store.set(true, forKey: legacyMigratedKey)
            return
        }

        var foundValidLegacy = false
        var migratedWriteSucceeded = false
        outerLoop: for source in legacyOrder {
            for url in legacyCacheURLs(source) {
                if let catalog = readCatalog(at: url),
                   let data = try? catalog.encoded() {
                    foundValidLegacy = true
                    if writeAtomically(data, to: unifiedURL) {
                        let effectiveAt = WatchSyncContract.effectiveCacheTimestamp(
                            syncedAt: nil,
                            catalogGeneratedAt: catalog.generatedAt
                        )
                        store.set(effectiveAt.timeIntervalSince1970, forKey: lastCacheUpdatedAtKey)
                        store.set(WatchDataChannel.cached.rawValue, forKey: savedChannelKey)
                        migratedWriteSucceeded = true
                    }
                    break outerLoop
                }
            }
        }

        if foundValidLegacy {
            guard migratedWriteSucceeded else { return }
            removeLegacyCacheFiles()
            store.set(true, forKey: legacyMigratedKey)
        } else {
            store.set(true, forKey: legacyMigratedKey)
        }
    }

    private static func removeLegacyCacheFiles() {
        for source in ["mac", "server"] {
            for url in legacyCacheURLs(source) {
                try? FileManager.default.removeItem(at: url)
            }
        }
    }

    private static func readCatalog(at url: URL) -> WatchCatalog? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: WatchCatalog.maximumBytes + 1) else { return nil }
        return try? WatchCatalog.decode(data)
    }

    static func cached() -> WatchCatalog? {
        migrateLegacyIfNeeded()
        guard let url = cacheURL else { return nil }
        return readCatalog(at: url)
    }

    @discardableResult
    static func save(
        _ catalog: WatchCatalog,
        channel: WatchDataChannel,
        syncedAt: Date? = nil,
        receivedAt: Date = Date()
    ) -> Bool {
        migrateLegacyIfNeeded()
        guard let url = cacheURL, let data = try? catalog.encoded() else { return false }
        guard writeAtomically(data, to: url) else { return false }

        let store = defaults
        let effectiveAt = WatchSyncContract.effectiveCacheTimestamp(
            syncedAt: syncedAt,
            catalogGeneratedAt: catalog.generatedAt,
            receivedAt: receivedAt
        )
        store.set(effectiveAt.timeIntervalSince1970, forKey: lastCacheUpdatedAtKey)
        store.set(channel.rawValue, forKey: savedChannelKey)
        if channel == .iphoneBluetooth {
            store.set(effectiveAt.timeIntervalSince1970, forKey: lastPhonePushAtKey)
            setPaired(true)
        }
        return true
    }

    static func clearAll(markDisconnected: Bool = false) {
        if let url = cacheURL {
            try? FileManager.default.removeItem(at: url)
        }
        removeLegacyCacheFiles()
        let store = defaults
        let keysToRemove = [
            serverURLKey, pairedKey, lastPhonePushAtKey, lastPhonePayloadSyncedAtKey,
            lastPhonePayloadHadCatalogKey,
            lastCacheUpdatedAtKey, savedChannelKey, selectedHostKey,
            "watch.source.v1", "watch.mac.address.v1", "watch.server.address.v1",
            "watch.mac.selected-host.v1", "watch.server.selected-host.v1"
        ]
        for key in keysToRemove {
            store.removeObject(forKey: key)
        }
        store.set(true, forKey: legacyMigratedKey)
        if markDisconnected {
            store.set(Date().timeIntervalSince1970, forKey: disconnectedAtKey)
        }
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
        return try WatchCatalog.decode(data)
    }
}
