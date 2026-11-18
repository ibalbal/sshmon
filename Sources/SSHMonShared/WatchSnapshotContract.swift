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
        case .invalidAddress: return "请输入 HTTPS 地址，或局域网内 Mac 的 HTTP 地址。"
        case .invalidData: return "收到的监控数据无效，请更新 Mac 与手表 App 后重试。"
        case .unauthorized: return "访问令牌不正确，请与 Mac 上的令牌核对。"
        case .serverUnavailable: return "暂时无法读取监控数据，请确认 Mac 已开启手表共享。"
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
