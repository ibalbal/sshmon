import Foundation

public struct AirTTYProtocolHandshake: Codable, Sendable, Equatable {
    public var protocolVersion: String
    public var minProtocolVersion: String
    public var clientKind: String?
    public var clientVersion: String?
    public var capabilities: [String]?

    public static let credentialSplitCapability = "conn.credentialSplit"
    public static let credentialProviderCapability = "conn.credentialProvider"
    public static let baseline = ["pty.hosted", "pty.sessions", "pty.shellGeneration",
                                  "pty.inputDropped", "pty.replayFrom", "events.ptySession",
                                  "pty.replayUntil", "pty.outputGeneration", "pty.outputSize",
                                  "pty.resumeIntent", "pty.closeRequest",
                                  credentialSplitCapability, credentialProviderCapability]
    public static let local = Self(protocolVersion: "2.0", minProtocolVersion: "2.0", capabilities: baseline)
}

public struct AirTTYControlHello: Codable, Sendable, Equatable {
    public var `protocol`: AirTTYProtocolHandshake
    public var instanceId: String
}

public enum AirTTYCompatResult: String, Codable, Sendable {
    case compatible, degraded
    case upgradeRequired = "upgrade_required"
}

extension AirTTYProtocolHandshake {
    private static func parse(_ raw: String) -> (Int, Int, Int)? {
        let parts = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: ".", omittingEmptySubsequences: false)
        guard (2...3).contains(parts.count),
              parts.allSatisfy({ !$0.isEmpty && $0.utf8.allSatisfy { (48...57).contains($0) } }),
              let major = Int(parts[0]), let minor = Int(parts[1]),
              let patch = Int(parts.count == 3 ? parts[2] : "0") else { return nil }
        return (major, minor, patch)
    }

    public func evaluate(_ remote: Self) -> AirTTYCompatResult {
        guard let current = Self.parse(protocolVersion), let minimum = Self.parse(minProtocolVersion),
              let other = Self.parse(remote.protocolVersion), let floor = Self.parse(remote.minProtocolVersion),
              minimum <= current, floor <= other, other >= minimum, current >= floor,
              current.0 == other.0 else { return .upgradeRequired }
        return current.1 == other.1 ? .compatible : .degraded
    }
}
