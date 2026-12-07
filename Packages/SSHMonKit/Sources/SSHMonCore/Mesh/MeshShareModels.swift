import Foundation
import SSHMonShared

public struct MeshCreateShareRequest: Codable, Equatable, Sendable {
    public var nodeId: String
    public var note: String
    public var allowHostMetrics: Bool
    public var allowHostPTY: Bool
    public var subnetPolicy: MeshSubnetPolicy
    public var maxUses: Int
    public var maxSessions: Int
    public var expiresInSeconds: Int64
    /// Grants the redeemer the `HOST_SSH` tunnel (still gated by this node's own `selfPolicy.allowHostSSH`).
    public var allowHostSSH: Bool
    /// `0` = follow this node's configured port; `1...65535` pins the grant to that port.
    public var hostSSHPort: Int
    public var allowLocalForwards: Bool
    public var localForwardPorts: [Int]

    public init(nodeId: String,
                note: String = "",
                allowHostMetrics: Bool = true,
                allowHostPTY: Bool = false,
                subnetPolicy: MeshSubnetPolicy = MeshSubnetPolicy(),
                maxUses: Int = 1,
                maxSessions: Int = 0,
                expiresInSeconds: Int64 = 86_400,
                allowHostSSH: Bool = false,
                hostSSHPort: Int = 0,
                allowLocalForwards: Bool = false,
                localForwardPorts: [Int] = []) {
        self.nodeId = nodeId
        self.note = note
        self.allowHostMetrics = allowHostMetrics
        self.allowHostPTY = allowHostPTY
        self.subnetPolicy = subnetPolicy
        self.maxUses = maxUses
        self.maxSessions = maxSessions
        self.expiresInSeconds = expiresInSeconds
        self.allowHostSSH = allowHostSSH
        self.hostSSHPort = hostSSHPort
        self.allowLocalForwards = allowLocalForwards
        self.localForwardPorts = MeshLocalForwardPorts.sanitize(localForwardPorts)
    }

    enum CodingKeys: String, CodingKey {
        case nodeId, note, allowHostMetrics, allowHostPTY, subnetPolicy, maxUses, maxSessions, expiresInSeconds
        case allowHostSSH, hostSSHPort, allowLocalForwards, localForwardPorts
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(nodeId, forKey: .nodeId)
        try c.encode(note, forKey: .note)
        try c.encode(allowHostMetrics, forKey: .allowHostMetrics)
        try c.encode(allowHostPTY, forKey: .allowHostPTY)
        try c.encode(subnetPolicy, forKey: .subnetPolicy)
        try c.encode(maxUses, forKey: .maxUses)
        try c.encode(maxSessions, forKey: .maxSessions)
        try c.encode(expiresInSeconds, forKey: .expiresInSeconds)
        try c.encode(allowHostSSH, forKey: .allowHostSSH)
        if hostSSHPort != 0 {
            try c.encode(hostSSHPort, forKey: .hostSSHPort)
        }
        try c.encode(allowLocalForwards, forKey: .allowLocalForwards)
        let cleanPorts = MeshLocalForwardPorts.sanitize(localForwardPorts)
        if !cleanPorts.isEmpty {
            try c.encode(cleanPorts, forKey: .localForwardPorts)
        }
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        nodeId = try c.decodeIfPresent(String.self, forKey: .nodeId) ?? ""
        note = try c.decodeIfPresent(String.self, forKey: .note) ?? ""
        allowHostMetrics = try c.decodeIfPresent(Bool.self, forKey: .allowHostMetrics) ?? false
        allowHostPTY = try c.decodeIfPresent(Bool.self, forKey: .allowHostPTY) ?? false
        subnetPolicy = try c.decodeIfPresent(MeshSubnetPolicy.self, forKey: .subnetPolicy) ?? MeshSubnetPolicy()
        maxUses = try c.decodeIfPresent(Int.self, forKey: .maxUses) ?? 1
        maxSessions = try c.decodeIfPresent(Int.self, forKey: .maxSessions) ?? 0
        expiresInSeconds = try c.decodeIfPresent(Int64.self, forKey: .expiresInSeconds) ?? 86_400
        allowHostSSH = try c.decodeIfPresent(Bool.self, forKey: .allowHostSSH) ?? false
        hostSSHPort = try c.decodeIfPresent(Int.self, forKey: .hostSSHPort) ?? 0
        allowLocalForwards = try c.decodeIfPresent(Bool.self, forKey: .allowLocalForwards) ?? false
        localForwardPorts = MeshLocalForwardPorts.sanitize(
            try c.decodeIfPresent([Int].self, forKey: .localForwardPorts) ?? []
        )
    }
}

public struct MeshShareCodeInfo: Identifiable, Codable, Equatable, Sendable {
    public var id: String
    public var code: String
    public var shareUrl: String
    public var nodeId: String
    public var nodeName: String
    public var ownerUserId: String
    public var ownerUsername: String
    public var note: String
    public var allowHostMetrics: Bool
    public var allowHostPTY: Bool
    public var subnetPolicy: MeshSubnetPolicy
    public var allowHostSSH: Bool
    public var hostSSHPort: Int
    public var allowLocalForwards: Bool
    public var localForwardPorts: [Int]
    public var maxUses: Int
    public var usedCount: Int
    public var maxSessions: Int
    public var expiresAt: Date?
    public var revokedAt: Date?
    public var createdAt: Date

    public init(id: String,
                code: String,
                shareUrl: String,
                nodeId: String,
                nodeName: String = "",
                ownerUserId: String = "",
                ownerUsername: String = "",
                note: String = "",
                allowHostMetrics: Bool = true,
                allowHostPTY: Bool = false,
                subnetPolicy: MeshSubnetPolicy = MeshSubnetPolicy(),
                allowHostSSH: Bool = false,
                hostSSHPort: Int = 0,
                allowLocalForwards: Bool = false,
                localForwardPorts: [Int] = [],
                maxUses: Int = 0,
                usedCount: Int = 0,
                maxSessions: Int = 0,
                expiresAt: Date? = nil,
                revokedAt: Date? = nil,
                createdAt: Date = Date()) {
        self.id = id
        self.code = code
        self.shareUrl = shareUrl
        self.nodeId = nodeId
        self.nodeName = nodeName
        self.ownerUserId = ownerUserId
        self.ownerUsername = ownerUsername
        self.note = note
        self.allowHostMetrics = allowHostMetrics
        self.allowHostPTY = allowHostPTY
        self.subnetPolicy = subnetPolicy
        self.allowHostSSH = allowHostSSH
        self.hostSSHPort = hostSSHPort
        self.allowLocalForwards = allowLocalForwards
        self.localForwardPorts = MeshLocalForwardPorts.sanitize(localForwardPorts)
        self.maxUses = maxUses
        self.usedCount = usedCount
        self.maxSessions = maxSessions
        self.expiresAt = expiresAt
        self.revokedAt = revokedAt
        self.createdAt = createdAt
    }

    enum CodingKeys: String, CodingKey {
        case id, code, shareUrl, nodeId, nodeName, ownerUserId, ownerUsername, note
        case allowHostMetrics, allowHostPTY, subnetPolicy, allowHostSSH, hostSSHPort
        case allowLocalForwards, localForwardPorts, maxUses, usedCount, maxSessions
        case expiresAt, revokedAt, createdAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        code = try c.decodeIfPresent(String.self, forKey: .code) ?? ""
        shareUrl = try c.decodeIfPresent(String.self, forKey: .shareUrl) ?? ""
        nodeId = try c.decodeIfPresent(String.self, forKey: .nodeId) ?? ""
        nodeName = try c.decodeIfPresent(String.self, forKey: .nodeName) ?? ""
        ownerUserId = try c.decodeIfPresent(String.self, forKey: .ownerUserId) ?? ""
        ownerUsername = try c.decodeIfPresent(String.self, forKey: .ownerUsername) ?? ""
        note = try c.decodeIfPresent(String.self, forKey: .note) ?? ""
        allowHostMetrics = try c.decodeIfPresent(Bool.self, forKey: .allowHostMetrics) ?? false
        allowHostPTY = try c.decodeIfPresent(Bool.self, forKey: .allowHostPTY) ?? false
        subnetPolicy = try c.decodeIfPresent(MeshSubnetPolicy.self, forKey: .subnetPolicy) ?? MeshSubnetPolicy()
        allowHostSSH = try c.decodeIfPresent(Bool.self, forKey: .allowHostSSH) ?? false
        hostSSHPort = try c.decodeIfPresent(Int.self, forKey: .hostSSHPort) ?? 0
        allowLocalForwards = try c.decodeIfPresent(Bool.self, forKey: .allowLocalForwards) ?? false
        localForwardPorts = MeshLocalForwardPorts.sanitize(
            try c.decodeIfPresent([Int].self, forKey: .localForwardPorts) ?? []
        )
        maxUses = try c.decodeIfPresent(Int.self, forKey: .maxUses) ?? 0
        usedCount = try c.decodeIfPresent(Int.self, forKey: .usedCount) ?? 0
        maxSessions = try c.decodeIfPresent(Int.self, forKey: .maxSessions) ?? 0
        expiresAt = try c.decodeIfPresent(Date.self, forKey: .expiresAt)
        revokedAt = try c.decodeIfPresent(Date.self, forKey: .revokedAt)
        createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date(timeIntervalSince1970: 0)
    }
}

public struct MeshShareGrantInfo: Identifiable, Codable, Equatable, Sendable {
    public var id: String
    public var shareCodeId: String
    public var code: String
    public var nodeId: String
    public var nodeName: String
    public var ownerUserId: String
    public var ownerUsername: String
    public var granteeUserId: String
    public var granteeUsername: String
    public var allowHostMetrics: Bool
    public var allowHostPTY: Bool
    public var subnetPolicy: MeshSubnetPolicy
    public var allowHostSSH: Bool
    public var hostSSHPort: Int
    public var allowLocalForwards: Bool
    public var localForwardPorts: [Int]
    public var maxSessions: Int
    public var usedSessions: Int
    public var expiresAt: Date?
    public var revokedAt: Date?
    public var grantTicket: String?
    public var createdAt: Date

    public init(id: String,
                shareCodeId: String = "",
                code: String = "",
                nodeId: String,
                nodeName: String = "",
                ownerUserId: String = "",
                ownerUsername: String = "",
                granteeUserId: String = "",
                granteeUsername: String = "",
                allowHostMetrics: Bool = true,
                allowHostPTY: Bool = false,
                subnetPolicy: MeshSubnetPolicy = MeshSubnetPolicy(),
                allowHostSSH: Bool = false,
                hostSSHPort: Int = 0,
                allowLocalForwards: Bool = false,
                localForwardPorts: [Int] = [],
                maxSessions: Int = 0,
                usedSessions: Int = 0,
                expiresAt: Date? = nil,
                revokedAt: Date? = nil,
                grantTicket: String? = nil,
                createdAt: Date = Date()) {
        self.id = id
        self.shareCodeId = shareCodeId
        self.code = code
        self.nodeId = nodeId
        self.nodeName = nodeName
        self.ownerUserId = ownerUserId
        self.ownerUsername = ownerUsername
        self.granteeUserId = granteeUserId
        self.granteeUsername = granteeUsername
        self.allowHostMetrics = allowHostMetrics
        self.allowHostPTY = allowHostPTY
        self.subnetPolicy = subnetPolicy
        self.allowHostSSH = allowHostSSH
        self.hostSSHPort = hostSSHPort
        self.allowLocalForwards = allowLocalForwards
        self.localForwardPorts = MeshLocalForwardPorts.sanitize(localForwardPorts)
        self.maxSessions = maxSessions
        self.usedSessions = usedSessions
        self.expiresAt = expiresAt
        self.revokedAt = revokedAt
        self.grantTicket = grantTicket
        self.createdAt = createdAt
    }

    enum CodingKeys: String, CodingKey {
        case id, shareCodeId, code, nodeId, nodeName, ownerUserId, ownerUsername
        case granteeUserId, granteeUsername, allowHostMetrics, allowHostPTY, subnetPolicy, allowHostSSH, hostSSHPort
        case allowLocalForwards, localForwardPorts
        case maxSessions, usedSessions, expiresAt, revokedAt, grantTicket, createdAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        shareCodeId = try c.decodeIfPresent(String.self, forKey: .shareCodeId) ?? ""
        code = try c.decodeIfPresent(String.self, forKey: .code) ?? ""
        nodeId = try c.decodeIfPresent(String.self, forKey: .nodeId) ?? ""
        nodeName = try c.decodeIfPresent(String.self, forKey: .nodeName) ?? ""
        ownerUserId = try c.decodeIfPresent(String.self, forKey: .ownerUserId) ?? ""
        ownerUsername = try c.decodeIfPresent(String.self, forKey: .ownerUsername) ?? ""
        granteeUserId = try c.decodeIfPresent(String.self, forKey: .granteeUserId) ?? ""
        granteeUsername = try c.decodeIfPresent(String.self, forKey: .granteeUsername) ?? ""
        allowHostMetrics = try c.decodeIfPresent(Bool.self, forKey: .allowHostMetrics) ?? false
        allowHostPTY = try c.decodeIfPresent(Bool.self, forKey: .allowHostPTY) ?? false
        subnetPolicy = try c.decodeIfPresent(MeshSubnetPolicy.self, forKey: .subnetPolicy) ?? MeshSubnetPolicy()
        allowHostSSH = try c.decodeIfPresent(Bool.self, forKey: .allowHostSSH) ?? false
        hostSSHPort = try c.decodeIfPresent(Int.self, forKey: .hostSSHPort) ?? 0
        allowLocalForwards = try c.decodeIfPresent(Bool.self, forKey: .allowLocalForwards) ?? false
        localForwardPorts = MeshLocalForwardPorts.sanitize(
            try c.decodeIfPresent([Int].self, forKey: .localForwardPorts) ?? []
        )
        maxSessions = try c.decodeIfPresent(Int.self, forKey: .maxSessions) ?? 0
        usedSessions = try c.decodeIfPresent(Int.self, forKey: .usedSessions) ?? 0
        expiresAt = try c.decodeIfPresent(Date.self, forKey: .expiresAt)
        revokedAt = try c.decodeIfPresent(Date.self, forKey: .revokedAt)
        grantTicket = try c.decodeIfPresent(String.self, forKey: .grantTicket)
        createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date(timeIntervalSince1970: 0)
    }
}

// MARK: - Share Code & Deep Link Parser

public struct MeshParsedShareLink: Equatable, Sendable {
    public let code: String
    public let serverURL: String?

    public init(code: String, serverURL: String? = nil) {
        self.code = code
        self.serverURL = serverURL
    }
}

public enum MeshShareLinkParser {
    private static let codeRegex = try! NSRegularExpression(
        pattern: "^\(NSRegularExpression.escapedPattern(for: BrandConstants.shareCodePrefix))[A-Z0-9]{4,8}(?:-[A-Z0-9]{4,8})+$"
    )

    /// Parses either a raw share code (`AT-8K2P-9X4A`) or an `airtty://share/AT-8K2P-9X4A?server=https://...` URL.
    public static func parse(_ input: String) -> MeshParsedShareLink? {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= 1_024 else { return nil }

        if trimmed.lowercased().hasPrefix(BrandConstants.urlSchemePrefix) {
            guard let url = URL(string: trimmed) else { return nil }
            return parse(url)
        }

        guard let normalized = normalizeCode(trimmed) else { return nil }
        return MeshParsedShareLink(code: normalized, serverURL: nil)
    }

    public static func parse(_ url: URL) -> MeshParsedShareLink? {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme?.lowercased() == BrandConstants.urlScheme,
              components.host?.lowercased() == "share",
              components.user == nil,
              components.password == nil,
              components.port == nil,
              components.fragment == nil else {
            return nil
        }

        let segments = components.path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        let rawCode: String
        if segments.count == 1 {
            rawCode = segments[0]
        } else if segments.isEmpty, let queryCode = components.queryItems?.first(where: { $0.name == "code" })?.value {
            rawCode = queryCode
        } else {
            return nil
        }

        guard let normalizedCode = normalizeCode(rawCode) else { return nil }

        var validatedServer: String?
        if let serverParam = components.queryItems?.first(where: { $0.name == "server" })?.value {
            let cleanServer = serverParam.trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleanServer.isEmpty {
                guard let valid = validateServerURL(cleanServer) else { return nil }
                validatedServer = valid
            }
        }
        return MeshParsedShareLink(code: normalizedCode, serverURL: validatedServer)
    }

    public static func normalizeCode(_ raw: String) -> String? {
        let upper = raw.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard upper.utf8.count <= 64 else { return nil }
        let range = NSRange(upper.startIndex..., in: upper)
        guard codeRegex.firstMatch(in: upper, range: range) != nil else { return nil }
        return upper
    }

    public static func isLoopbackOrLocalHost(_ rawHost: String) -> Bool {
        let lower = rawHost.trimmingCharacters(in: CharacterSet(charactersIn: "[] \t\r\n")).lowercased()
        return lower == "localhost"
            || lower == "127.0.0.1"
            || lower == "::1"
            || lower.hasSuffix(".localhost")
            || lower.hasSuffix(".local")
    }

    public static func validateServerURL(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= 512,
              let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              scheme == "https" || scheme == "http",
              let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil, components.fragment == nil else {
            return nil
        }
        if scheme == "http" && !isLoopbackOrLocalHost(host) {
            return nil
        }
        var normalized = trimmed
        while normalized.hasSuffix("/") {
            normalized.removeLast()
        }
        return normalized
    }
}
