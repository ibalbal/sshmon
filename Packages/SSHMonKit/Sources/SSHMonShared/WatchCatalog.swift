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
