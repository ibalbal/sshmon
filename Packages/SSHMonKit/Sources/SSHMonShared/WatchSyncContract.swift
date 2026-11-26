import Foundation

public enum WatchPhoneAuthState: String, Codable, Equatable, Sendable {
    case authenticated
    case localOnly
    case unauthenticated
}

public struct WatchSyncPayload: Equatable, Sendable {
    public var serverURL: String?
    public var rejectedServerURL: String?
    public var watchToken: String?
    public var catalog: WatchCatalog?
    public var syncedAt: Date?
    public var contextSyncedAt: Date?
    public var explicitClear: Bool
    public var authState: WatchPhoneAuthState?

    public init(
        serverURL: String? = nil,
        rejectedServerURL: String? = nil,
        watchToken: String? = nil,
        catalog: WatchCatalog? = nil,
        syncedAt: Date? = nil,
        contextSyncedAt: Date? = nil,
        explicitClear: Bool = false,
        authState: WatchPhoneAuthState? = nil
    ) {
        self.serverURL = serverURL
        self.rejectedServerURL = rejectedServerURL
        self.watchToken = watchToken
        self.catalog = catalog
        self.syncedAt = syncedAt
        self.contextSyncedAt = contextSyncedAt
        self.explicitClear = explicitClear
        self.authState = authState
    }

    public var hasMeaningfulContent: Bool {
        explicitClear || authState != nil || serverURL != nil || rejectedServerURL != nil || watchToken != nil || catalog != nil
    }

    /// Only true when the user explicitly logged out on iPhone (`explicitClear == true`).
    /// Prevents 0-host accounts or transient token/URL issues from silently wiping Watch pairing state.
    public var isExplicitClear: Bool {
        explicitClear
    }
}

/// Shared wire contract between SSHMonIOS WCSession push/reply and SSHMonWatch L1/L2 sync.
public enum WatchSyncContract {
    public static let serverURLKey = "serverURL"
    public static let watchTokenKey = "watchToken"
    public static let catalogDataKey = "catalogData"
    public static let syncedAtKey = "syncedAt"
    public static let contextSyncedAtKey = "contextSyncedAt"
    public static let explicitClearKey = "explicitClear"
    public static let authStateKey = "authState"
    public static let actionKey = "action"
    public static let requestSyncAction = "requestSync"
    public static let widgetL1FreshnessInterval: TimeInterval = 12 * 60
    public static let watchForegroundCheckInterval: TimeInterval = 60.0
    public static var watchForegroundRefreshThreshold: TimeInterval { widgetL1FreshnessInterval / 2.0 }
    public static let requestTimeoutSeconds: TimeInterval = 6.0
    public static let wcSessionMaximumCatalogBytes: Int = 52_000
    public static let wcReplyMaximumBytes: Int = 48 * 1024
    public static let backgroundContextMinInterval: TimeInterval = 15.0

    public static var requestSyncMessage: [String: String] {
        [actionKey: requestSyncAction]
    }

    public static func isValidWatchToken(_ token: String) -> Bool {
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        return (16...256).contains(trimmed.utf8.count) && trimmed.utf8.allSatisfy { (33...126).contains($0) }
    }

    public static func makePayloadDictionary(
        serverURL: String,
        watchToken: String,
        catalog: WatchCatalog,
        explicitClear: Bool = false,
        authState: WatchPhoneAuthState? = nil,
        syncedAt: Date = Date()
    ) -> [String: Any]? {
        guard let catalogData = try? catalog.encodedForWCSession() else { return nil }
        var dict: [String: Any] = [
            serverURLKey: serverURL.trimmingCharacters(in: .whitespacesAndNewlines),
            watchTokenKey: watchToken.trimmingCharacters(in: .whitespacesAndNewlines),
            catalogDataKey: catalogData,
            syncedAtKey: syncedAt.timeIntervalSince1970 * 1000.0,
            explicitClearKey: explicitClear,
        ]
        if let authState {
            dict[authStateKey] = authState.rawValue
        }
        return dict
    }

    /// Builds a lightweight reply or must-deliver event dictionary without `catalogData`,
    /// guaranteed under 48 KB so `WCSession.sendMessage` reply handlers never hit `WCErrorCodePayloadTooLarge`.
    /// When iOS simultaneously updates `applicationContext`, `contextSyncedAt` carries the exact millisecond
    /// timestamp written to that context so watchOS can match it without polling.
    public static func makeReplyDictionary(
        serverURL: String,
        watchToken: String,
        explicitClear: Bool = false,
        authState: WatchPhoneAuthState? = nil,
        syncedAt: Date = Date(),
        contextSyncedAt: Date? = nil
    ) -> [String: Any] {
        var dict: [String: Any] = [
            serverURLKey: serverURL.trimmingCharacters(in: .whitespacesAndNewlines),
            watchTokenKey: watchToken.trimmingCharacters(in: .whitespacesAndNewlines),
            syncedAtKey: syncedAt.timeIntervalSince1970 * 1000.0,
            explicitClearKey: explicitClear,
        ]
        if let contextSyncedAt, contextSyncedAt.timeIntervalSince1970.isFinite, contextSyncedAt.timeIntervalSince1970 > 0 {
            dict[contextSyncedAtKey] = contextSyncedAt.timeIntervalSince1970 * 1000.0
        }
        if let authState {
            dict[authStateKey] = authState.rawValue
        }
        let encodedBytes = serializedSizeBytes(dict)
        assert(encodedBytes < wcReplyMaximumBytes, "WatchSyncContract reply payload (\(encodedBytes) B) must be < 48 KB")
        return dict
    }

    public static func serializedSizeBytes(_ dictionary: [String: Any]) -> Int {
        if let data = try? PropertyListSerialization.data(fromPropertyList: dictionary, format: .binary, options: 0) {
            return data.count
        }
        return 0
    }

    public static func parse(_ dictionary: [String: Any]) -> WatchSyncPayload {
        var payload = WatchSyncPayload()

        if let flag = dictionary[explicitClearKey] as? Bool {
            payload.explicitClear = flag
        } else if let num = dictionary[explicitClearKey] as? NSNumber {
            payload.explicitClear = num.boolValue
        }

        if let rawAuth = dictionary[authStateKey] as? String,
           let state = WatchPhoneAuthState(rawValue: rawAuth) {
            payload.authState = state
        }

        if let rawServer = dictionary[serverURLKey] as? String {
            let trimmed = rawServer.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                payload.serverURL = ""
            } else if let normalized = try? WatchEndpoint.normalizedBaseURL(from: trimmed) {
                payload.serverURL = normalized
            } else {
                payload.rejectedServerURL = trimmed
            }
        }

        if let rawToken = dictionary[watchTokenKey] as? String {
            let trimmed = rawToken.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                payload.watchToken = ""
            } else if isValidWatchToken(trimmed) {
                payload.watchToken = trimmed
            }
        }

        if let data = dictionary[catalogDataKey] as? Data, let decoded = try? WatchCatalog.decode(data) {
            payload.catalog = decoded
        } else if let base64 = dictionary[catalogDataKey] as? String,
                  let data = Data(base64Encoded: base64),
                  let decoded = try? WatchCatalog.decode(data) {
            payload.catalog = decoded
        }

        if let ms = millisecondsValue(dictionary[syncedAtKey]), ms.isFinite, ms > 0 {
            payload.syncedAt = Date(timeIntervalSince1970: ms / 1000.0)
        }

        if let ctxMs = millisecondsValue(dictionary[contextSyncedAtKey]), ctxMs.isFinite, ctxMs > 0 {
            payload.contextSyncedAt = Date(timeIntervalSince1970: ctxMs / 1000.0)
        }

        return payload
    }

    private static func millisecondsValue(_ raw: Any?) -> Double? {
        if let value = raw as? Double { return value }
        if let value = raw as? Int64 { return Double(value) }
        if let value = raw as? Int { return Double(value) }
        if let number = raw as? NSNumber { return number.doubleValue }
        return nil
    }

    public static func effectiveCacheTimestamp(syncedAt: Date?, catalogGeneratedAt: Date?, receivedAt: Date = Date()) -> Date {
        let candidate = syncedAt ?? catalogGeneratedAt ?? receivedAt
        let skew = candidate.timeIntervalSince(receivedAt)
        if !candidate.timeIntervalSince1970.isFinite || skew > 60 {
            return receivedAt
        }
        return min(receivedAt, candidate)
    }

    public static func isFreshWidgetCache(
        hasCatalog: Bool,
        updatedAt: Date?,
        now: Date = Date(),
        maximumAge: TimeInterval = widgetL1FreshnessInterval
    ) -> Bool {
        guard hasCatalog, let updatedAt, updatedAt.timeIntervalSince1970.isFinite else { return false }
        let age = now.timeIntervalSince(updatedAt)
        return age >= -60 && age <= maximumAge
    }

    /// Watch foreground periodic check (S2 / O3): only pull when cache is missing or older than half of `widgetL1FreshnessInterval`.
    public static func shouldRefreshInForeground(
        lastUpdatedAt: Date?,
        now: Date = Date(),
        threshold: TimeInterval = watchForegroundRefreshThreshold
    ) -> Bool {
        guard let lastUpdatedAt, lastUpdatedAt.timeIntervalSince1970.isFinite else { return true }
        let age = now.timeIntervalSince(lastUpdatedAt)
        return age < -60 || age >= threshold
    }

    /// Compares two millisecond-precision sync timestamps for `contextSyncedAt` matching.
    public static func timestampsMatch(_ lhs: Date?, _ rhs: Date?) -> Bool {
        guard let lhs, let rhs else { return false }
        return abs(lhs.timeIntervalSince(rhs)) <= 0.001
    }

    /// Parses plain "<uuid>" complication IDs as well as legacy "mac:<uuid>" and "server:<uuid>" IDs.
    public static func parseComplicationHostID(_ rawID: String) -> UUID? {
        let trimmed = rawID.trimmingCharacters(in: .whitespacesAndNewlines)
        if let uuid = UUID(uuidString: trimmed) {
            return uuid
        }
        let parts = trimmed.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2,
              parts[0] == "mac" || parts[0] == "server",
              let uuid = UUID(uuidString: String(parts[1])) else {
            return nil
        }
        return uuid
    }

    /// Monotonic deduplication & disconnect recovery gate shared by `WatchLink.ingest(_:)`.
    public static func evaluateIngest(
        _ payload: WatchSyncPayload,
        disconnectedAt: Date?,
        lastSyncedAt: Date?,
        lastSyncedHadCatalog: Bool,
        isConfigured: Bool
    ) -> WatchSyncIngestDecision {
        guard payload.hasMeaningfulContent else {
            return .ignoreEmpty
        }

        if let disconnectedAt {
            guard let incomingAt = payload.syncedAt, incomingAt > disconnectedAt else {
                return .ignoreBeforeDisconnect
            }
        }

        if let incomingAt = payload.syncedAt, let lastAt = lastSyncedAt {
            let delta = incomingAt.timeIntervalSince(lastAt)
            if delta < -0.001 {
                return .ignoreStaleTimestamp
            }
            if abs(delta) <= 0.001 {
                if payload.isExplicitClear {
                    return isConfigured ? .applyClear : .ignoreDuplicate
                }
                if isConfigured {
                    let upgradesMissingCatalog = (payload.catalog != nil) && !lastSyncedHadCatalog
                    if !upgradesMissingCatalog {
                        return .ignoreDuplicate
                    }
                }
            }
        }

        if payload.isExplicitClear {
            return .applyClear
        }
        if payload.authState == .unauthenticated {
            return .notifyUnauthenticated
        }
        return .applyState
    }
}

public enum WatchSyncIngestDecision: Equatable, Sendable {
    case ignoreEmpty
    case ignoreBeforeDisconnect
    case ignoreStaleTimestamp
    case ignoreDuplicate
    case notifyUnauthenticated
    case applyClear
    case applyState
}
