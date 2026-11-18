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
    /// HTTP is deliberately limited to private LAN addresses. Public endpoints require TLS.
    public static func url(from address: String) throws -> URL {
        guard var parts = URLComponents(string: address.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = parts.scheme?.lowercased(), let host = parts.host?.lowercased(), !host.isEmpty,
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              parts.port.map({ (1...65535).contains($0) }) ?? true,
              scheme == "https" || (scheme == "http" && isLocalHost(host)),
              parts.path.isEmpty || parts.path == "/" || parts.path == WatchCatalog.path
        else { throw WatchTransportError.invalidAddress }
        parts.scheme = scheme
        parts.path = WatchCatalog.path
        guard let url = parts.url else { throw WatchTransportError.invalidAddress }
        return url
    }

    public static func normalizedBaseURL(from address: String) throws -> String {
        let endpoint = try url(from: address)
        guard var parts = URLComponents(url: endpoint, resolvingAgainstBaseURL: false) else {
            throw WatchTransportError.invalidAddress
        }
        parts.path = ""
        guard let normalized = parts.url?.absoluteString, !normalized.isEmpty else {
            throw WatchTransportError.invalidAddress
        }
        return normalized
    }

    public static func displayHost(from address: String) -> String {
        guard let parts = URLComponents(string: address.trimmingCharacters(in: .whitespacesAndNewlines)),
              let host = parts.host, !host.isEmpty else { return "" }
        if let port = parts.port { return "\(host):\(port)" }
        return host
    }

    private static func isLocalHost(_ host: String) -> Bool {
        if host.hasSuffix(".local"), host.count > 6 { return true }
        let pieces = host.split(separator: ".", omittingEmptySubsequences: false)
        guard pieces.count == 4 else { return false }
        let bytes = pieces.compactMap { part -> Int? in
            guard !part.isEmpty, part.allSatisfy({ $0.isASCII && $0.isNumber }), let number = Int(part),
                  (0...255).contains(number), String(number) == part else { return nil }
            return number
        }
        guard bytes.count == 4 else { return false }
        return bytes[0] == 10 || (bytes[0] == 172 && (16...31).contains(bytes[1])) ||
            (bytes[0] == 192 && bytes[1] == 168)
    }
}

public struct WatchSyncPayload: Equatable, Sendable {
    public var serverURL: String?
    public var watchToken: String?
    public var catalog: WatchCatalog?
    public var syncedAt: Date?

    public init(serverURL: String? = nil, watchToken: String? = nil, catalog: WatchCatalog? = nil, syncedAt: Date? = nil) {
        self.serverURL = serverURL
        self.watchToken = watchToken
        self.catalog = catalog
        self.syncedAt = syncedAt
    }

    public var hasMeaningfulContent: Bool {
        serverURL != nil || watchToken != nil || catalog != nil
    }

    public var isExplicitClear: Bool {
        let serverCleared = serverURL == ""
        let tokenCleared = watchToken == ""
        let hasNoHosts = catalog == nil || (catalog?.hosts.isEmpty == true)
        if serverCleared && (watchToken == nil || tokenCleared) && hasNoHosts { return true }
        if tokenCleared && serverURL == nil && hasNoHosts { return true }
        return false
    }
}

/// Shared wire contract between SSHMonIOS WCSession push/reply and SSHMonWatch L1/L2 sync.
public enum WatchSyncContract {
    public static let serverURLKey = "serverURL"
    public static let watchTokenKey = "watchToken"
    public static let catalogDataKey = "catalogData"
    public static let syncedAtKey = "syncedAt"
    public static let actionKey = "action"
    public static let requestSyncAction = "requestSync"
    public static let widgetL1FreshnessInterval: TimeInterval = 12 * 60
    public static let requestTimeoutSeconds: TimeInterval = 2.5

    public static var requestSyncMessage: [String: String] {
        [actionKey: requestSyncAction]
    }

    public static func isValidWatchToken(_ token: String) -> Bool {
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        return (16...256).contains(trimmed.utf8.count) && trimmed.utf8.allSatisfy { (33...126).contains($0) }
    }

    public static func parse(_ dictionary: [String: Any]) -> WatchSyncPayload {
        var payload = WatchSyncPayload()

        if let rawServer = dictionary[serverURLKey] as? String {
            let trimmed = rawServer.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                payload.serverURL = ""
            } else if let normalized = try? WatchEndpoint.normalizedBaseURL(from: trimmed) {
                payload.serverURL = normalized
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
