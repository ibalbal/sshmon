import Foundation

// MARK: - Validation & JSON Coding Helpers

public enum MeshNodeIDValidator {
    private static let allowedScalars = CharacterSet(
        charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._:-"
    )

    public static func isValid(_ raw: String) -> Bool {
        guard !raw.isEmpty, raw.utf8.count <= 128, !raw.hasPrefix("-") else { return false }
        return raw.unicodeScalars.allSatisfy { allowedScalars.contains($0) }
    }
}

public enum MeshJSON {
    public static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { dec in
            let container = try dec.singleValueContainer()
            if let seconds = try? container.decode(Double.self) {
                return Date(timeIntervalSince1970: seconds)
            }
            let text = try container.decode(String.self)
            if let parsed = parseRFC3339(text) {
                return parsed
            }
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Invalid RFC3339 timestamp: \(text)"
            )
        }
        return decoder
    }

    public static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .custom { date, enc in
            var container = enc.singleValueContainer()
            try container.encode(formatRFC3339(date))
        }
        return encoder
    }

    public static func parseRFC3339(_ text: String) -> Date? {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: text) { return date }

        let standard = ISO8601DateFormatter()
        standard.formatOptions = [.withInternetDateTime]
        return standard.date(from: text)
    }

    public static func formatRFC3339(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }
}

// MARK: - Protocol Enums

public enum MeshNATType: String, Codable, CaseIterable, Equatable, Sendable {
    case unknown = "unknown"
    case publicOrIPv6 = "public_or_ipv6"
    case easyCone = "easy_cone"
    case sequentialSymmetric = "sequential_symmetric"
    case hardSymmetric = "hard_symmetric"

    public init(from decoder: Decoder) throws {
        let raw = (try? decoder.singleValueContainer().decode(String.self)) ?? ""
        self = Self(rawValue: raw) ?? .unknown
    }

    public var displayTitle: String {
        switch self {
        case .unknown: return "待探测"
        case .publicOrIPv6: return "公网 / IPv6 直通"
        case .easyCone: return "锥形 NAT（易穿透）"
        case .sequentialSymmetric: return "顺序对称 NAT"
        case .hardSymmetric: return "严格对称 NAT（中继保底）"
        }
    }
}

public enum MeshSubnetMode: String, Codable, CaseIterable, Equatable, Sendable {
    case none = "none"
    case lanAuto = "lan_auto"
    case customList = "custom_list"

    public init(from decoder: Decoder) throws {
        let raw = (try? decoder.singleValueContainer().decode(String.self)) ?? ""
        self = Self(rawValue: raw) ?? .none
    }

    public var displayTitle: String {
        switch self {
        case .none: return "不允许访问其他内网机器"
        case .lanAuto: return "允许本机所在局域网段"
        case .customList: return "仅允许指定网段或 IP(:端口)"
        }
    }
}

public enum MeshLinkType: String, Codable, CaseIterable, Equatable, Sendable {
    case disconnected = "disconnected"
    case direct = "direct"
    case relay = "relay"

    public init(from decoder: Decoder) throws {
        let raw = (try? decoder.singleValueContainer().decode(String.self)) ?? ""
        self = Self(rawValue: raw) ?? .disconnected
    }
}
