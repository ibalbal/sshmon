import Foundation

/// Transport shared by the Mac publisher and the watch. Never contains SSH configuration.
public struct WatchCatalog: Codable, Equatable, Sendable {
    public var schemaVersion: Int = 1
    public var generatedAt: Date
    public var hosts: [HostSnapshot]
    public static let maximumBytes = 4_194_304
    public static let path = "/v1/snapshots"

    public init(hosts: [HostSnapshot], generatedAt: Date = Date()) {
        self.generatedAt = generatedAt
        self.hosts = hosts
    }

    public var isValid: Bool {
        schemaVersion == 1 && generatedAt.timeIntervalSince1970.isFinite &&
        hosts.count <= 128 && Set(hosts.map(\.hostID)).count == hosts.count && hosts.allSatisfy(\.isValid)
    }

    public func encoded() throws -> Data {
        guard isValid else { throw WatchTransportError.invalidData }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        let data = try encoder.encode(self)
        guard data.count <= Self.maximumBytes else { throw WatchTransportError.invalidData }
        return data
    }

    /// Deduplicates hosts, caps at 128 machines, and progressively trims history curves so the
    /// encoded payload always fits safely inside Apple WatchConnectivity's ~65 KB message/context ceiling.
    public func encodedForWCSession(maxBytes: Int = WatchSyncContract.wcSessionMaximumCatalogBytes) throws -> Data {
        let safeGeneratedAt = generatedAt.timeIntervalSince1970.isFinite ? generatedAt : Date()
        var seen = Set<UUID>()
        var uniqueHosts: [HostSnapshot] = []
        uniqueHosts.reserveCapacity(min(hosts.count, 128))
        for host in hosts where host.isValid {
            if seen.insert(host.hostID).inserted {
                uniqueHosts.append(host)
                if uniqueHosts.count >= 128 { break }
            }
        }

        for pointCap in [30, 15, 6, 0] {
            let trimmed = WatchCatalog(
                hosts: uniqueHosts.map { $0.trimmingHistory(maxPoints: pointCap) },
                generatedAt: safeGeneratedAt
            )
            if let data = try? trimmed.encoded(), data.count <= maxBytes {
                return data
            }
        }

        for hostCap in [96, 64, 32, 16, 0] {
            let trimmed = WatchCatalog(
                hosts: Array(uniqueHosts.prefix(hostCap)).map { $0.trimmingHistory(maxPoints: 0) },
                generatedAt: safeGeneratedAt
            )
            if let data = try? trimmed.encoded(), data.count <= maxBytes {
                return data
            }
        }
        throw WatchTransportError.invalidData
    }

    public static func decode(_ data: Data) throws -> WatchCatalog {
        guard data.count <= maximumBytes else { throw WatchTransportError.invalidData }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        let value = try decoder.decode(Self.self, from: data)
        guard value.isValid else { throw WatchTransportError.invalidData }
        return value
    }
}

public enum WatchTransportError: Error, LocalizedError {
    case invalidAddress, invalidData, unauthorized, serverUnavailable
    public var errorDescription: String? {
        switch self {
        case .invalidAddress: return "云端服务地址无效，请在 iPhone 端检查同步配置。"
        case .invalidData: return "收到的监控数据无效，请更新 iPhone 与手表 App 后重试。"
        case .unauthorized: return "云端访问令牌已失效，请在 iPhone 打开 SSH Mon 重新同步。"
        case .serverUnavailable: return "暂时无法连接云端聚合服务，已保留本地快照。"
        }
    }
}

public enum WatchEndpoint {
    /// HTTP is deliberately limited to loopback, mDNS, private LAN, and Tailscale/CGNAT addresses.
    /// Public endpoints require TLS. Clean reverse-proxy base paths (e.g. `https://example.com/sshmon`) are preserved.
    public static func url(from address: String) throws -> URL {
        let basePrefix = try validatedBaseComponents(from: address)
        var parts = basePrefix
        let prefixPath = parts.path
        parts.path = prefixPath.isEmpty ? WatchCatalog.path : (prefixPath + WatchCatalog.path)
        guard let url = parts.url else { throw WatchTransportError.invalidAddress }
        return url
    }

    public static func normalizedBaseURL(from address: String) throws -> String {
        let parts = try validatedBaseComponents(from: address)
        guard let normalized = parts.url?.absoluteString, !normalized.isEmpty else {
            throw WatchTransportError.invalidAddress
        }
        return normalized
    }

    private static func validatedBaseComponents(from address: String) throws -> URLComponents {
        guard var parts = URLComponents(string: address.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = parts.scheme?.lowercased(), let host = parts.host?.lowercased(), !host.isEmpty,
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              parts.port.map({ (1...65535).contains($0) }) ?? true,
              scheme == "https" || (scheme == "http" && isLocalHost(host))
        else { throw WatchTransportError.invalidAddress }

        var cleanPath = parts.path
        while cleanPath.count > 1 && cleanPath.hasSuffix("/") {
            cleanPath.removeLast()
        }
        if cleanPath == "/" {
            cleanPath = ""
        }
        if cleanPath == WatchCatalog.path {
            cleanPath = ""
        } else if cleanPath.hasSuffix(WatchCatalog.path) {
            cleanPath = String(cleanPath.dropLast(WatchCatalog.path.count))
        }
        if !cleanPath.isEmpty {
            let segments = cleanPath.split(separator: "/", omittingEmptySubsequences: false).dropFirst()
            guard !segments.isEmpty,
                  segments.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains("\\") }) else {
                throw WatchTransportError.invalidAddress
            }
        }

        parts.scheme = scheme
        parts.host = host
        parts.path = cleanPath
        return parts
    }

    public static func displayHost(from address: String) -> String {
        guard let parts = URLComponents(string: address.trimmingCharacters(in: .whitespacesAndNewlines)),
              let host = parts.host, !host.isEmpty else { return "" }
        if let port = parts.port { return "\(host):\(port)" }
        return host
    }

    private static func isLocalHost(_ host: String) -> Bool {
        if host == "localhost" || host == "127.0.0.1" || host == "::1" || host == "[::1]" { return true }
        if host.hasSuffix(".local"), host.count > 6 { return true }
        if host.hasSuffix(".localhost"), host.count > 10 { return true }
        let pieces = host.split(separator: ".", omittingEmptySubsequences: false)
        guard pieces.count == 4 else { return false }
        let bytes = pieces.compactMap { part -> Int? in
            guard !part.isEmpty, part.allSatisfy({ $0.isASCII && $0.isNumber }), let number = Int(part),
                  (0...255).contains(number), String(number) == part else { return nil }
            return number
        }
        guard bytes.count == 4 else { return false }
        return bytes[0] == 10 ||
            (bytes[0] == 172 && (16...31).contains(bytes[1])) ||
            (bytes[0] == 192 && bytes[1] == 168) ||
            (bytes[0] == 100 && (64...127).contains(bytes[1]))
    }
}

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

/// Unified WatchConnectivity state machine shared by iOS and watchOS `WatchLink` singletons.
public enum WatchLinkState: String, Codable, Equatable, Sendable {
    case inactive
    case notPaired
    case appNotInstalled
    case backgroundOnly
    case reachable

    public var iosSummary: String {
        switch self {
        case .inactive: return "等待连接"
        case .notPaired: return "未配对手表"
        case .appNotInstalled: return "未安装手表应用"
        case .backgroundOnly: return "后台上下文同步"
        case .reachable: return "蓝牙直连可达"
        }
    }

    public var watchSummary: String {
        switch self {
        case .inactive: return "等待连接"
        case .notPaired: return "未配对 iPhone"
        case .appNotInstalled: return "等待安装手机端 SSH Mon"
        case .backgroundOnly: return "待机"
        case .reachable: return "iPhone 蓝牙可达"
        }
    }
}

/// Cross-platform WatchConnectivity diagnostics snapshot shared by iOS and watchOS settings pages.
public struct WatchLinkDiagnostics: Equatable, Sendable {
    public enum Platform: String, Codable, Equatable, Sendable {
        case ios
        case watch
    }

    public enum ActivationState: String, Codable, Equatable, Sendable {
        case notSupported
        case notActivated
        case inactive
        case activated

        public var label: String {
            switch self {
            case .notSupported: return "不支持 (notSupported)"
            case .notActivated: return "未激活 (notActivated)"
            case .inactive: return "非活跃 (inactive)"
            case .activated: return "已激活 (activated)"
            }
        }

        public var shortLabel: String {
            switch self {
            case .notSupported: return "不支持"
            case .notActivated: return "未激活"
            case .inactive: return "非活跃"
            case .activated: return "已激活"
            }
        }
    }

    public struct RecordedError: Equatable, Sendable {
        public var domain: String
        public var code: Int
        public var message: String
        public var recordedAt: Date

        public init(domain: String, code: Int, message: String, recordedAt: Date = Date()) {
            self.domain = domain
            self.code = code
            self.message = message
            self.recordedAt = recordedAt
        }

        public init(error: any Error, recordedAt: Date = Date()) {
            let nsError = error as NSError
            self.domain = nsError.domain
            self.code = nsError.code
            self.message = nsError.localizedDescription
            self.recordedAt = recordedAt
        }

        public var summary: String {
            "\(domain) (\(code)): \(message)"
        }
    }

    public var platform: Platform
    public var activationState: ActivationState
    public var isPaired: Bool?
    public var isWatchAppInstalled: Bool?
    public var isCompanionAppInstalled: Bool?
    public var isReachable: Bool
    public var isComplicationEnabled: Bool?
    public var bundleID: String
    public var companionBundleID: String?
    public var outstandingUserInfoTransfers: Int
    public var lastContextSentAt: Date?
    public var lastContextReceivedAt: Date?
    public var lastUserInfoSentAt: Date?
    public var lastUserInfoReceivedAt: Date?
    public var lastComplicationSentAt: Date?
    public var lastMessageSentAt: Date?
    public var lastMessageReceivedAt: Date?
    public var lastError: RecordedError?

    public init(
        platform: Platform,
        activationState: ActivationState = .notActivated,
        isPaired: Bool? = nil,
        isWatchAppInstalled: Bool? = nil,
        isCompanionAppInstalled: Bool? = nil,
        isReachable: Bool = false,
        isComplicationEnabled: Bool? = nil,
        bundleID: String = "",
        companionBundleID: String? = nil,
        outstandingUserInfoTransfers: Int = 0,
        lastContextSentAt: Date? = nil,
        lastContextReceivedAt: Date? = nil,
        lastUserInfoSentAt: Date? = nil,
        lastUserInfoReceivedAt: Date? = nil,
        lastComplicationSentAt: Date? = nil,
        lastMessageSentAt: Date? = nil,
        lastMessageReceivedAt: Date? = nil,
        lastError: RecordedError? = nil
    ) {
        self.platform = platform
        self.activationState = activationState
        self.isPaired = isPaired
        self.isWatchAppInstalled = isWatchAppInstalled
        self.isCompanionAppInstalled = isCompanionAppInstalled
        self.isReachable = isReachable
        self.isComplicationEnabled = isComplicationEnabled
        self.bundleID = bundleID
        self.companionBundleID = companionBundleID
        self.outstandingUserInfoTransfers = outstandingUserInfoTransfers
        self.lastContextSentAt = lastContextSentAt
        self.lastContextReceivedAt = lastContextReceivedAt
        self.lastUserInfoSentAt = lastUserInfoSentAt
        self.lastUserInfoReceivedAt = lastUserInfoReceivedAt
        self.lastComplicationSentAt = lastComplicationSentAt
        self.lastMessageSentAt = lastMessageSentAt
        self.lastMessageReceivedAt = lastMessageReceivedAt
        self.lastError = lastError
    }

    private static func formatTimestamp(_ date: Date?) -> String {
        guard let date else { return "—" }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }

    private static func formatBool(_ value: Bool?) -> String {
        guard let value else { return "—" }
        return value ? "是 (true)" : "否 (false)"
    }

    public func formattedReport() -> String {
        var lines: [String] = [
            "SSH Mon WatchLink Diagnostics (\(platform.rawValue))",
            "activationState: \(activationState.label)",
        ]
        if platform == .ios {
            lines.append("isPaired: \(Self.formatBool(isPaired))")
            lines.append("isWatchAppInstalled: \(Self.formatBool(isWatchAppInstalled))")
            lines.append("isComplicationEnabled: \(Self.formatBool(isComplicationEnabled))")
        } else {
            lines.append("isCompanionAppInstalled: \(Self.formatBool(isCompanionAppInstalled))")
        }
        lines.append("isReachable: \(Self.formatBool(isReachable))")
        lines.append("bundleID: \(bundleID.isEmpty ? "—" : bundleID)")
        if platform == .watch {
            let companion = (companionBundleID?.isEmpty == false) ? companionBundleID! : "—"
            lines.append("companionBundleID: \(companion)")
        }
        lines.append("outstandingUserInfoTransfers: \(outstandingUserInfoTransfers)")
        lines.append("lastContextSentAt: \(Self.formatTimestamp(lastContextSentAt))")
        lines.append("lastContextReceivedAt: \(Self.formatTimestamp(lastContextReceivedAt))")
        lines.append("lastUserInfoSentAt: \(Self.formatTimestamp(lastUserInfoSentAt))")
        lines.append("lastUserInfoReceivedAt: \(Self.formatTimestamp(lastUserInfoReceivedAt))")
        if platform == .ios {
            lines.append("lastComplicationSentAt: \(Self.formatTimestamp(lastComplicationSentAt))")
        }
        lines.append("lastMessageSentAt: \(Self.formatTimestamp(lastMessageSentAt))")
        lines.append("lastMessageReceivedAt: \(Self.formatTimestamp(lastMessageReceivedAt))")
        if let lastError {
            lines.append("lastWCError: \(lastError.summary) @ \(Self.formatTimestamp(lastError.recordedAt))")
        } else {
            lines.append("lastWCError: 无")
        }
        return lines.joined(separator: "\n")
    }
}

/// Bounded, single-request HTTP protocol for the opt-in LAN bridge.
public enum WatchBridgeRequest {
    public static let maximumHeaderBytes = 8_192
    public static func status(header: Data, token: String) -> Int {
        guard header.count <= maximumHeaderBytes, let text = String(data: header, encoding: .utf8),
              text.hasSuffix("\r\n\r\n") else { return 400 }
        let lines = text.components(separatedBy: "\r\n")
        guard let first = lines.first else { return 400 }
        let request = first.split(separator: " ")
        guard request.count == 3, request[2] == "HTTP/1.1" || request[2] == "HTTP/1.0" else { return 400 }
        guard request[0] == "GET" else { return 405 }
        guard request[1] == Substring(WatchCatalog.path) else { return 404 }
        let authorizations = lines.dropFirst().compactMap { line -> String? in
            guard let colon = line.firstIndex(of: ":"), line[..<colon].lowercased() == "authorization" else { return nil }
            return line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        guard authorizations.count == 1, token.count >= 32 else { return 401 }
        let expected = Array("Bearer \(token)".utf8), actual = Array(authorizations[0].utf8)
        guard expected.count == actual.count else { return 401 }
        var difference: UInt8 = 0
        for (a, b) in zip(expected, actual) { difference |= a ^ b }
        return difference == 0 ? 200 : 401
    }
}
