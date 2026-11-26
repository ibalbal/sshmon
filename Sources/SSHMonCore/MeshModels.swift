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

// MARK: - Policies & Core Structs

public struct MeshSubnetPolicy: Codable, Equatable, Sendable {
    public var mode: MeshSubnetMode
    public var allowedRules: [String]

    public init(mode: MeshSubnetMode = .none, allowedRules: [String] = []) {
        self.mode = mode
        self.allowedRules = allowedRules
    }

    enum CodingKeys: String, CodingKey {
        case mode
        case allowedRules
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        mode = try c.decodeIfPresent(MeshSubnetMode.self, forKey: .mode) ?? .none
        allowedRules = try c.decodeIfPresent([String].self, forKey: .allowedRules) ?? []
    }

    /// Parses comma/newline separated rules while preserving port lists like `10.0.0.0/24:80,443`.
    public static func parseRules(_ raw: String) -> [String] {
        var result: [String] = []
        let lines = raw.components(separatedBy: CharacterSet(charactersIn: "\r\n;"))
        for line in lines {
            let parts = line.split(separator: ",", omittingEmptySubsequences: true)
            for part in parts {
                let token = part.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !token.isEmpty else { continue }
                let isPortContinuation = token.allSatisfy { $0.isNumber || $0 == "-" || $0 == "*" }
                if isPortContinuation, let previous = result.last, previous.contains(":") {
                    result[result.count - 1] = previous + "," + token
                } else {
                    result.append(token)
                }
            }
        }
        return result
    }

    public static func formatRules(_ rules: [String]) -> String {
        rules.joined(separator: ", ")
    }
}

public struct MeshNodeSelfPolicy: Codable, Equatable, Sendable {
    public var allowHostMetrics: Bool
    public var allowHostPTY: Bool
    public var actAsConnector: Bool
    public var subnetPolicy: MeshSubnetPolicy

    public init(allowHostMetrics: Bool = true,
                allowHostPTY: Bool = false,
                actAsConnector: Bool = false,
                subnetPolicy: MeshSubnetPolicy = MeshSubnetPolicy()) {
        self.allowHostMetrics = allowHostMetrics
        self.allowHostPTY = allowHostPTY
        self.actAsConnector = actAsConnector
        self.subnetPolicy = subnetPolicy
    }

    enum CodingKeys: String, CodingKey {
        case allowHostMetrics
        case allowHostPTY
        case actAsConnector
        case subnetPolicy
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        allowHostMetrics = try c.decodeIfPresent(Bool.self, forKey: .allowHostMetrics) ?? false
        allowHostPTY = try c.decodeIfPresent(Bool.self, forKey: .allowHostPTY) ?? false
        actAsConnector = try c.decodeIfPresent(Bool.self, forKey: .actAsConnector) ?? false
        subnetPolicy = try c.decodeIfPresent(MeshSubnetPolicy.self, forKey: .subnetPolicy) ?? MeshSubnetPolicy()
    }
}

public struct MeshCandidateEndpoint: Codable, Equatable, Sendable {
    public var addr: String
    public var kind: String
    public var stride: Int

    public init(addr: String, kind: String, stride: Int = 0) {
        self.addr = addr
        self.kind = kind
        self.stride = stride
    }

    enum CodingKeys: String, CodingKey {
        case addr, kind, stride
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        addr = try c.decodeIfPresent(String.self, forKey: .addr) ?? ""
        kind = try c.decodeIfPresent(String.self, forKey: .kind) ?? ""
        stride = try c.decodeIfPresent(Int.self, forKey: .stride) ?? 0
    }
}

public struct MeshUserInfo: Identifiable, Codable, Equatable, Sendable {
    public var id: String
    public var username: String
    public var role: String
    public var disabled: Bool
    public var maxNodes: Int
    public var relayKbpsCap: Int
    public var totpEnabled: Bool
    public var requireNodeApproval: Bool
    public var createdAt: Date

    public init(id: String,
                username: String,
                role: String = "user",
                disabled: Bool = false,
                maxNodes: Int = 20,
                relayKbpsCap: Int = 4096,
                totpEnabled: Bool = false,
                requireNodeApproval: Bool = false,
                createdAt: Date = Date()) {
        self.id = id
        self.username = username
        self.role = role
        self.disabled = disabled
        self.maxNodes = maxNodes
        self.relayKbpsCap = relayKbpsCap
        self.totpEnabled = totpEnabled
        self.requireNodeApproval = requireNodeApproval
        self.createdAt = createdAt
    }

    enum CodingKeys: String, CodingKey {
        case id, username, role, disabled, maxNodes, relayKbpsCap, totpEnabled, requireNodeApproval, createdAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        username = try c.decodeIfPresent(String.self, forKey: .username) ?? ""
        role = try c.decodeIfPresent(String.self, forKey: .role) ?? "user"
        disabled = try c.decodeIfPresent(Bool.self, forKey: .disabled) ?? false
        maxNodes = try c.decodeIfPresent(Int.self, forKey: .maxNodes) ?? 0
        relayKbpsCap = try c.decodeIfPresent(Int.self, forKey: .relayKbpsCap) ?? 0
        totpEnabled = try c.decodeIfPresent(Bool.self, forKey: .totpEnabled) ?? false
        requireNodeApproval = try c.decodeIfPresent(Bool.self, forKey: .requireNodeApproval) ?? false
        createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date(timeIntervalSince1970: 0)
    }
}

public struct MeshNodeInfo: Identifiable, Codable, Equatable, Sendable {
    public var id: String
    public var ownerUserId: String
    public var ownerUsername: String
    public var name: String
    public var hostname: String
    public var osType: String
    public var version: String
    public var publicKey: String
    public var keyFingerprint: String
    public var keyVerified: Bool
    public var pendingApproval: Bool
    public var natType: MeshNATType
    public var online: Bool
    public var endpoints: [MeshCandidateEndpoint]
    public var lanSubnets: [String]
    public var allowHostMetrics: Bool
    public var allowHostPTY: Bool
    public var actAsConnector: Bool
    public var subnetPolicy: MeshSubnetPolicy
    public var isSharedWithMe: Bool
    public var grantId: String?
    public var grantTicket: String?
    public var lastSeenAt: Date
    public var createdAt: Date

    public init(id: String,
                ownerUserId: String = "",
                ownerUsername: String = "",
                name: String,
                hostname: String = "",
                osType: String = "darwin",
                version: String = "0.7.6",
                publicKey: String = "",
                keyFingerprint: String = "",
                keyVerified: Bool = false,
                pendingApproval: Bool = false,
                natType: MeshNATType = .unknown,
                online: Bool = false,
                endpoints: [MeshCandidateEndpoint] = [],
                lanSubnets: [String] = [],
                allowHostMetrics: Bool = true,
                allowHostPTY: Bool = false,
                actAsConnector: Bool = false,
                subnetPolicy: MeshSubnetPolicy = MeshSubnetPolicy(),
                isSharedWithMe: Bool = false,
                grantId: String? = nil,
                grantTicket: String? = nil,
                lastSeenAt: Date = Date(),
                createdAt: Date = Date()) {
        self.id = id
        self.ownerUserId = ownerUserId
        self.ownerUsername = ownerUsername
        self.name = name
        self.hostname = hostname
        self.osType = osType
        self.version = version
        self.publicKey = publicKey
        self.keyFingerprint = keyFingerprint
        self.keyVerified = keyVerified
        self.pendingApproval = pendingApproval
        self.natType = natType
        self.online = online
        self.endpoints = endpoints
        self.lanSubnets = lanSubnets
        self.allowHostMetrics = allowHostMetrics
        self.allowHostPTY = allowHostPTY
        self.actAsConnector = actAsConnector
        self.subnetPolicy = subnetPolicy
        self.isSharedWithMe = isSharedWithMe
        self.grantId = grantId
        self.grantTicket = grantTicket
        self.lastSeenAt = lastSeenAt
        self.createdAt = createdAt
    }

    enum CodingKeys: String, CodingKey {
        case id
        case ownerUserId
        case ownerUsername
        case name
        case hostname
        case osType
        case version
        case publicKey
        case keyFingerprint
        case keyVerified
        case pendingApproval
        case natType
        case online
        case endpoints
        case lanSubnets
        case allowHostMetrics
        case allowHostPTY
        case actAsConnector
        case subnetPolicy
        case isSharedWithMe
        case grantId
        case grantTicket
        case lastSeenAt
        case createdAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        ownerUserId = try c.decodeIfPresent(String.self, forKey: .ownerUserId) ?? ""
        ownerUsername = try c.decodeIfPresent(String.self, forKey: .ownerUsername) ?? ""
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        hostname = try c.decodeIfPresent(String.self, forKey: .hostname) ?? ""
        osType = try c.decodeIfPresent(String.self, forKey: .osType) ?? ""
        version = try c.decodeIfPresent(String.self, forKey: .version) ?? ""
        publicKey = try c.decodeIfPresent(String.self, forKey: .publicKey) ?? ""
        keyFingerprint = try c.decodeIfPresent(String.self, forKey: .keyFingerprint) ?? ""
        keyVerified = try c.decodeIfPresent(Bool.self, forKey: .keyVerified) ?? false
        pendingApproval = try c.decodeIfPresent(Bool.self, forKey: .pendingApproval) ?? false
        natType = try c.decodeIfPresent(MeshNATType.self, forKey: .natType) ?? .unknown
        online = try c.decodeIfPresent(Bool.self, forKey: .online) ?? false
        endpoints = try c.decodeIfPresent([MeshCandidateEndpoint].self, forKey: .endpoints) ?? []
        lanSubnets = try c.decodeIfPresent([String].self, forKey: .lanSubnets) ?? []
        allowHostMetrics = try c.decodeIfPresent(Bool.self, forKey: .allowHostMetrics) ?? false
        allowHostPTY = try c.decodeIfPresent(Bool.self, forKey: .allowHostPTY) ?? false
        actAsConnector = try c.decodeIfPresent(Bool.self, forKey: .actAsConnector) ?? false
        subnetPolicy = try c.decodeIfPresent(MeshSubnetPolicy.self, forKey: .subnetPolicy) ?? MeshSubnetPolicy()
        isSharedWithMe = try c.decodeIfPresent(Bool.self, forKey: .isSharedWithMe) ?? false
        grantId = try c.decodeIfPresent(String.self, forKey: .grantId)
        grantTicket = try c.decodeIfPresent(String.self, forKey: .grantTicket)
        lastSeenAt = try c.decodeIfPresent(Date.self, forKey: .lastSeenAt) ?? Date(timeIntervalSince1970: 0)
        createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date(timeIntervalSince1970: 0)
    }

    public var displayName: String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        let hostTrimmed = hostname.trimmingCharacters(in: .whitespacesAndNewlines)
        return hostTrimmed.isEmpty ? id : hostTrimmed
    }

    public var canActAsSubnetEntry: Bool {
        !pendingApproval && subnetPolicy.mode != .none && (actAsConnector || isSharedWithMe)
    }
}

public struct MeshPeerRuntimeStatus: Identifiable, Codable, Equatable, Sendable {
    public var id: String { node.id }
    public var node: MeshNodeInfo
    public var linkType: MeshLinkType
    public var rttMillis: Int64
    public var remoteAddr: String?
    public var lastError: String?
    public var keyConflict: Bool

    public init(node: MeshNodeInfo,
                linkType: MeshLinkType = .disconnected,
                rttMillis: Int64 = 0,
                remoteAddr: String? = nil,
                lastError: String? = nil,
                keyConflict: Bool = false) {
        self.node = node
        self.linkType = linkType
        self.rttMillis = rttMillis
        self.remoteAddr = remoteAddr
        self.lastError = lastError
        self.keyConflict = keyConflict
    }

    enum CodingKeys: String, CodingKey {
        case node, linkType, rttMillis, remoteAddr, lastError, keyConflict
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        node = try c.decode(MeshNodeInfo.self, forKey: .node)
        linkType = try c.decodeIfPresent(MeshLinkType.self, forKey: .linkType) ?? .disconnected
        rttMillis = try c.decodeIfPresent(Int64.self, forKey: .rttMillis) ?? 0
        remoteAddr = try c.decodeIfPresent(String.self, forKey: .remoteAddr)
        lastError = try c.decodeIfPresent(String.self, forKey: .lastError)
        keyConflict = try c.decodeIfPresent(Bool.self, forKey: .keyConflict) ?? false
    }
}

public struct MeshCreateShareRequest: Codable, Equatable, Sendable {
    public var nodeId: String
    public var note: String
    public var allowHostMetrics: Bool
    public var allowHostPTY: Bool
    public var subnetPolicy: MeshSubnetPolicy
    public var maxUses: Int
    public var maxSessions: Int
    public var expiresInSeconds: Int64

    public init(nodeId: String,
                note: String = "",
                allowHostMetrics: Bool = true,
                allowHostPTY: Bool = false,
                subnetPolicy: MeshSubnetPolicy = MeshSubnetPolicy(),
                maxUses: Int = 1,
                maxSessions: Int = 0,
                expiresInSeconds: Int64 = 86_400) {
        self.nodeId = nodeId
        self.note = note
        self.allowHostMetrics = allowHostMetrics
        self.allowHostPTY = allowHostPTY
        self.subnetPolicy = subnetPolicy
        self.maxUses = maxUses
        self.maxSessions = maxSessions
        self.expiresInSeconds = expiresInSeconds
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
        self.maxUses = maxUses
        self.usedCount = usedCount
        self.maxSessions = maxSessions
        self.expiresAt = expiresAt
        self.revokedAt = revokedAt
        self.createdAt = createdAt
    }

    enum CodingKeys: String, CodingKey {
        case id, code, shareUrl, nodeId, nodeName, ownerUserId, ownerUsername, note
        case allowHostMetrics, allowHostPTY, subnetPolicy, maxUses, usedCount, maxSessions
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
        self.maxSessions = maxSessions
        self.usedSessions = usedSessions
        self.expiresAt = expiresAt
        self.revokedAt = revokedAt
        self.grantTicket = grantTicket
        self.createdAt = createdAt
    }

    enum CodingKeys: String, CodingKey {
        case id, shareCodeId, code, nodeId, nodeName, ownerUserId, ownerUsername
        case granteeUserId, granteeUsername, allowHostMetrics, allowHostPTY, subnetPolicy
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
        maxSessions = try c.decodeIfPresent(Int.self, forKey: .maxSessions) ?? 0
        usedSessions = try c.decodeIfPresent(Int.self, forKey: .usedSessions) ?? 0
        expiresAt = try c.decodeIfPresent(Date.self, forKey: .expiresAt)
        revokedAt = try c.decodeIfPresent(Date.self, forKey: .revokedAt)
        grantTicket = try c.decodeIfPresent(String.self, forKey: .grantTicket)
        createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date(timeIntervalSince1970: 0)
    }
}

public struct MeshNetPreferences: Codable, Equatable, Sendable {
    public var enablePortMap: Bool
    public var enablePublicStun: Bool
    public var directOnly: Bool
    public var bypassTun: Bool
    public var publicStunServers: [String]

    public init(enablePortMap: Bool = true,
                enablePublicStun: Bool = true,
                directOnly: Bool = false,
                bypassTun: Bool = true,
                publicStunServers: [String] = []) {
        self.enablePortMap = enablePortMap
        self.enablePublicStun = enablePublicStun
        self.directOnly = directOnly
        self.bypassTun = bypassTun
        self.publicStunServers = publicStunServers
    }

    enum CodingKeys: String, CodingKey {
        case enablePortMap, enablePublicStun, directOnly, bypassTun, publicStunServers
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enablePortMap = try c.decodeIfPresent(Bool.self, forKey: .enablePortMap) ?? true
        enablePublicStun = try c.decodeIfPresent(Bool.self, forKey: .enablePublicStun) ?? true
        directOnly = try c.decodeIfPresent(Bool.self, forKey: .directOnly) ?? false
        bypassTun = try c.decodeIfPresent(Bool.self, forKey: .bypassTun) ?? true
        publicStunServers = try c.decodeIfPresent([String].self, forKey: .publicStunServers) ?? []
    }
}

public struct MeshDaemonStatus: Codable, Equatable, Sendable {
    public static let minimumRequiredDaemonVersion = "0.7.9"

    public var running: Bool
    public var version: String
    public var pid: Int
    public var loggedIn: Bool
    public var serverUrl: String
    public var signalConnected: Bool
    public var selfNodeId: String
    public var selfPublicKey: String
    public var selfNatType: MeshNATType
    public var selfPolicy: MeshNodeSelfPolicy
    public var netPrefs: MeshNetPreferences
    public var portMapStatus: String
    public var udpRelayActive: Bool
    public var user: MeshUserInfo?
    public var peers: [MeshPeerRuntimeStatus]
    public var myShares: [MeshShareCodeInfo]
    public var receivedGrants: [MeshShareGrantInfo]

    public init(running: Bool = false,
                version: String = "",
                pid: Int = 0,
                loggedIn: Bool = false,
                serverUrl: String = "",
                signalConnected: Bool = false,
                selfNodeId: String = "",
                selfPublicKey: String = "",
                selfNatType: MeshNATType = .unknown,
                selfPolicy: MeshNodeSelfPolicy = MeshNodeSelfPolicy(),
                netPrefs: MeshNetPreferences = MeshNetPreferences(),
                portMapStatus: String = "",
                udpRelayActive: Bool = false,
                user: MeshUserInfo? = nil,
                peers: [MeshPeerRuntimeStatus] = [],
                myShares: [MeshShareCodeInfo] = [],
                receivedGrants: [MeshShareGrantInfo] = []) {
        self.running = running
        self.version = version
        self.pid = pid
        self.loggedIn = loggedIn
        self.serverUrl = serverUrl
        self.signalConnected = signalConnected
        self.selfNodeId = selfNodeId
        self.selfPublicKey = selfPublicKey
        self.selfNatType = selfNatType
        self.selfPolicy = selfPolicy
        self.netPrefs = netPrefs
        self.portMapStatus = portMapStatus
        self.udpRelayActive = udpRelayActive
        self.user = user
        self.peers = peers
        self.myShares = myShares
        self.receivedGrants = receivedGrants
    }

    public static func isVersionCompatible(
        _ actual: String,
        minimum: String = minimumRequiredDaemonVersion
    ) -> Bool {
        let actualParts = parseVersionComponents(actual)
        let minimumParts = parseVersionComponents(minimum)
        guard !actualParts.isEmpty else { return false }
        let count = max(actualParts.count, minimumParts.count)
        for index in 0..<count {
            let lhs = index < actualParts.count ? actualParts[index] : 0
            let rhs = index < minimumParts.count ? minimumParts[index] : 0
            if lhs != rhs {
                return lhs > rhs
            }
        }
        return true
    }

    private static func parseVersionComponents(_ raw: String) -> [Int] {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("v") || trimmed.hasPrefix("V") {
            trimmed.removeFirst()
        }
        if let dash = trimmed.firstIndex(of: "-") {
            trimmed = String(trimmed[..<dash])
        }
        guard !trimmed.isEmpty else { return [] }
        let tokens = trimmed.split(separator: ".", omittingEmptySubsequences: false)
        var out: [Int] = []
        out.reserveCapacity(tokens.count)
        for token in tokens {
            guard let num = Int(token), num >= 0 else { return [] }
            out.append(num)
        }
        return out
    }

    enum CodingKeys: String, CodingKey {
        case running, version, pid, loggedIn, serverUrl, signalConnected
        case selfNodeId, selfPublicKey, selfNatType, selfPolicy
        case netPrefs, portMapStatus, udpRelayActive
        case user, peers, myShares, receivedGrants
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        running = try c.decodeIfPresent(Bool.self, forKey: .running) ?? false
        version = try c.decodeIfPresent(String.self, forKey: .version) ?? ""
        pid = try c.decodeIfPresent(Int.self, forKey: .pid) ?? 0
        loggedIn = try c.decodeIfPresent(Bool.self, forKey: .loggedIn) ?? false
        serverUrl = try c.decodeIfPresent(String.self, forKey: .serverUrl) ?? ""
        signalConnected = try c.decodeIfPresent(Bool.self, forKey: .signalConnected) ?? false
        selfNodeId = try c.decodeIfPresent(String.self, forKey: .selfNodeId) ?? ""
        selfPublicKey = try c.decodeIfPresent(String.self, forKey: .selfPublicKey) ?? ""
        selfNatType = try c.decodeIfPresent(MeshNATType.self, forKey: .selfNatType) ?? .unknown
        selfPolicy = try c.decodeIfPresent(MeshNodeSelfPolicy.self, forKey: .selfPolicy) ?? MeshNodeSelfPolicy()
        netPrefs = try c.decodeIfPresent(MeshNetPreferences.self, forKey: .netPrefs) ?? MeshNetPreferences()
        portMapStatus = try c.decodeIfPresent(String.self, forKey: .portMapStatus) ?? ""
        udpRelayActive = try c.decodeIfPresent(Bool.self, forKey: .udpRelayActive) ?? false
        user = try c.decodeIfPresent(MeshUserInfo.self, forKey: .user)
        peers = try c.decodeIfPresent([MeshPeerRuntimeStatus].self, forKey: .peers) ?? []
        myShares = try c.decodeIfPresent([MeshShareCodeInfo].self, forKey: .myShares) ?? []
        receivedGrants = try c.decodeIfPresent([MeshShareGrantInfo].self, forKey: .receivedGrants) ?? []
    }
}

// MARK: - Local IPC Envelopes

public struct MeshDaemonAuthRequest: Codable, Equatable, Sendable {
    public var serverUrl: String
    public var username: String
    public var password: String
    public var totpCode: String?
    public var deviceName: String

    public init(serverUrl: String, username: String, password: String, totpCode: String? = nil, deviceName: String) {
        self.serverUrl = serverUrl
        self.username = username
        self.password = password
        self.totpCode = totpCode
        self.deviceName = deviceName
    }
}

public struct MeshApproveNodeRequest: Codable, Equatable, Sendable {
    public var nodeId: String
    public var approved: Bool
    public init(nodeId: String, approved: Bool) {
        self.nodeId = nodeId
        self.approved = approved
    }
}

public struct MeshTrustPeerKeyRequest: Codable, Equatable, Sendable {
    public var nodeId: String
    public init(nodeId: String) { self.nodeId = nodeId }
}

public struct MeshRevokeShareRequest: Codable, Equatable, Sendable {
    public var shareId: String
    public init(shareId: String) { self.shareId = shareId }
}

public struct MeshRevokeGrantRequest: Codable, Equatable, Sendable {
    public var grantId: String
    public init(grantId: String) { self.grantId = grantId }
}

public struct MeshRedeemShareIPCRequest: Codable, Equatable, Sendable {
    public var serverUrl: String
    public var code: String
    public init(serverUrl: String, code: String) {
        self.serverUrl = serverUrl
        self.code = code
    }
}

public struct MeshPingPeerRequest: Codable, Equatable, Sendable {
    public var nodeId: String
    public init(nodeId: String) { self.nodeId = nodeId }
}

public struct MeshOKResponse: Codable, Equatable, Sendable {
    public var ok: Bool
    public init(ok: Bool) { self.ok = ok }
}

public struct MeshAPIErrorResponse: Codable, Equatable, Sendable {
    public var error: String
    public init(error: String) { self.error = error }
}

// MARK: - Cloud Scalar Snapshot Sync & Watch Token Envelopes

/// Desensitized scalar host telemetry reported to sshmon-server via sshmon-netd.
/// Never carries SSH addresses, ports, usernames, credentials, containers, or processes.
public struct MeshScalarHostSnapshot: Identifiable, Codable, Equatable, Sendable {
    private static let allowedStatuses: Set<String> = ["connected", "connecting", "disconnected", "error"]

    public var id: String { hostID }
    public var hostID: String
    public var name: String
    public var status: String
    /// Milliseconds since 1970, or nil (`null` in JSON) if never sampled.
    public var sampledAt: Int64?
    public var cpuPercent: Double?
    public var memoryPercent: Double?
    public var temperatureCelsius: Double?
    public var receiveBytesPerSecond: Double?
    public var sendBytesPerSecond: Double?
    public var diskPercent: Double?

    public init(hostID: String,
                name: String,
                status: String,
                sampledAt: Int64? = nil,
                cpuPercent: Double? = nil,
                memoryPercent: Double? = nil,
                temperatureCelsius: Double? = nil,
                receiveBytesPerSecond: Double? = nil,
                sendBytesPerSecond: Double? = nil,
                diskPercent: Double? = nil) {
        self.hostID = hostID.trimmingCharacters(in: .whitespacesAndNewlines)
        self.name = Self.sanitizeName(name)
        self.status = Self.normalizeStatus(status)
        self.sampledAt = sampledAt
        self.cpuPercent = Self.sanitizePercent(cpuPercent)
        self.memoryPercent = Self.sanitizePercent(memoryPercent)
        self.temperatureCelsius = Self.sanitizeTemperature(temperatureCelsius)
        self.receiveBytesPerSecond = Self.sanitizeRate(receiveBytesPerSecond)
        self.sendBytesPerSecond = Self.sanitizeRate(sendBytesPerSecond)
        self.diskPercent = Self.sanitizePercent(diskPercent)
    }

    public init(hostID: String,
                name: String,
                status: String,
                sampledDate: Date?,
                cpuPercent: Double? = nil,
                memoryPercent: Double? = nil,
                temperatureCelsius: Double? = nil,
                receiveBytesPerSecond: Double? = nil,
                sendBytesPerSecond: Double? = nil,
                diskPercent: Double? = nil) {
        self.init(
            hostID: hostID,
            name: name,
            status: status,
            sampledAt: Self.milliseconds(from: sampledDate),
            cpuPercent: cpuPercent,
            memoryPercent: memoryPercent,
            temperatureCelsius: temperatureCelsius,
            receiveBytesPerSecond: receiveBytesPerSecond,
            sendBytesPerSecond: sendBytesPerSecond,
            diskPercent: diskPercent
        )
    }

    public var sampledDate: Date? {
        sampledAt.map { Date(timeIntervalSince1970: Double($0) / 1_000.0) }
    }

    public static func milliseconds(from date: Date?) -> Int64? {
        guard let date else { return nil }
        let ms = date.timeIntervalSince1970 * 1_000.0
        guard ms.isFinite else { return nil }
        return Int64(ms.rounded())
    }

    enum CodingKeys: String, CodingKey {
        case hostID
        case name
        case status
        case sampledAt
        case cpuPercent
        case memoryPercent
        case temperatureCelsius
        case receiveBytesPerSecond
        case sendBytesPerSecond
        case diskPercent
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let rawHostID = try c.decode(String.self, forKey: .hostID)
        let rawName = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        let rawStatus = try c.decodeIfPresent(String.self, forKey: .status) ?? "disconnected"

        let parsedSampledAt: Int64?
        if (try? c.decodeNil(forKey: .sampledAt)) == true {
            parsedSampledAt = nil
        } else if let ms = try? c.decode(Int64.self, forKey: .sampledAt) {
            parsedSampledAt = ms
        } else if let msDouble = try? c.decode(Double.self, forKey: .sampledAt), msDouble.isFinite {
            parsedSampledAt = Int64(msDouble.rounded())
        } else {
            parsedSampledAt = nil
        }

        self.init(
            hostID: rawHostID,
            name: rawName,
            status: rawStatus,
            sampledAt: parsedSampledAt,
            cpuPercent: try c.decodeIfPresent(Double.self, forKey: .cpuPercent),
            memoryPercent: try c.decodeIfPresent(Double.self, forKey: .memoryPercent),
            temperatureCelsius: try c.decodeIfPresent(Double.self, forKey: .temperatureCelsius),
            receiveBytesPerSecond: try c.decodeIfPresent(Double.self, forKey: .receiveBytesPerSecond),
            sendBytesPerSecond: try c.decodeIfPresent(Double.self, forKey: .sendBytesPerSecond),
            diskPercent: try c.decodeIfPresent(Double.self, forKey: .diskPercent)
        )
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(hostID, forKey: .hostID)
        try c.encode(name, forKey: .name)
        try c.encode(status, forKey: .status)
        if let sampledAt {
            try c.encode(sampledAt, forKey: .sampledAt)
        } else {
            try c.encodeNil(forKey: .sampledAt)
        }
        try c.encodeIfPresent(cpuPercent, forKey: .cpuPercent)
        try c.encodeIfPresent(memoryPercent, forKey: .memoryPercent)
        try c.encodeIfPresent(temperatureCelsius, forKey: .temperatureCelsius)
        try c.encodeIfPresent(receiveBytesPerSecond, forKey: .receiveBytesPerSecond)
        try c.encodeIfPresent(sendBytesPerSecond, forKey: .sendBytesPerSecond)
        try c.encodeIfPresent(diskPercent, forKey: .diskPercent)
    }

    private static func sanitizeName(_ raw: String) -> String {
        let filtered = raw.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }
        return String(String.UnicodeScalarView(filtered).prefix(128))
    }

    private static func normalizeStatus(_ raw: String) -> String {
        let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return allowedStatuses.contains(lower) ? lower : "disconnected"
    }

    private static func sanitizePercent(_ value: Double?) -> Double? {
        value.flatMap { $0.isFinite && (0...100).contains($0) ? $0 : nil }
    }

    private static func sanitizeTemperature(_ value: Double?) -> Double? {
        value.flatMap { $0.isFinite && (-100...250).contains($0) ? $0 : nil }
    }

    private static func sanitizeRate(_ value: Double?) -> Double? {
        value.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
    }
}

public struct MeshSnapshotReportRequest: Codable, Equatable, Sendable {
    public var sourceNodeId: String
    public var hosts: [MeshScalarHostSnapshot]

    public init(sourceNodeId: String, hosts: [MeshScalarHostSnapshot]) {
        self.sourceNodeId = sourceNodeId
        self.hosts = hosts
    }

    enum CodingKeys: String, CodingKey {
        case sourceNodeId
        case hosts
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        sourceNodeId = try c.decodeIfPresent(String.self, forKey: .sourceNodeId) ?? ""
        hosts = try c.decodeIfPresent([MeshScalarHostSnapshot].self, forKey: .hosts) ?? []
    }
}

public struct MeshSnapshotReportResponse: Codable, Equatable, Sendable {
    public static let minimumIntervalSeconds = 2
    public static let maximumIntervalSeconds = 60
    public static let defaultIntervalSeconds = 15

    public var ok: Bool
    public var nextIntervalSeconds: Int

    public init(ok: Bool = true, nextIntervalSeconds: Int = MeshSnapshotReportResponse.defaultIntervalSeconds) {
        self.ok = ok
        self.nextIntervalSeconds = nextIntervalSeconds
    }

    public var clampedNextIntervalSeconds: Int {
        Self.clampIntervalSeconds(nextIntervalSeconds)
    }

    public static func clampIntervalSeconds(_ raw: Int) -> Int {
        min(maximumIntervalSeconds, max(minimumIntervalSeconds, raw))
    }

    enum CodingKeys: String, CodingKey {
        case ok
        case nextIntervalSeconds
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ok = try c.decodeIfPresent(Bool.self, forKey: .ok) ?? false
        if let intVal = try? c.decodeIfPresent(Int.self, forKey: .nextIntervalSeconds) {
            nextIntervalSeconds = intVal
        } else if let doubleVal = try? c.decodeIfPresent(Double.self, forKey: .nextIntervalSeconds), doubleVal.isFinite {
            nextIntervalSeconds = Int(doubleVal.rounded())
        } else {
            nextIntervalSeconds = Self.defaultIntervalSeconds
        }
    }
}

public struct MeshWatchTokenResponse: Codable, Equatable, Sendable {
    public var token: String
    public var createdAt: String

    public init(token: String, createdAt: String) {
        self.token = token
        self.createdAt = createdAt
    }

    public var createdAtDate: Date? {
        MeshJSON.parseRFC3339(createdAt)
    }

    enum CodingKeys: String, CodingKey {
        case token
        case createdAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        token = try c.decodeIfPresent(String.self, forKey: .token) ?? ""
        if let str = try? c.decodeIfPresent(String.self, forKey: .createdAt) {
            createdAt = str
        } else if let seconds = try? c.decodeIfPresent(Double.self, forKey: .createdAt), seconds.isFinite {
            createdAt = MeshJSON.formatRFC3339(Date(timeIntervalSince1970: seconds))
        } else {
            createdAt = ""
        }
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
    private static let codeRegex = try! NSRegularExpression(pattern: #"^SM-[A-Z0-9]{4,8}(?:-[A-Z0-9]{4,8})+$"#)

    /// Parses either a raw share code (`SM-8K2P-9X4A`) or a `sshmon://share/SM-8K2P-9X4A?server=https://...` URL.
    public static func parse(_ input: String) -> MeshParsedShareLink? {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= 1_024 else { return nil }

        if trimmed.lowercased().hasPrefix("sshmon://") {
            guard let url = URL(string: trimmed) else { return nil }
            return parse(url)
        }

        guard let normalized = normalizeCode(trimmed) else { return nil }
        return MeshParsedShareLink(code: normalized, serverURL: nil)
    }

    public static func parse(_ url: URL) -> MeshParsedShareLink? {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme?.lowercased() == "sshmon",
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
