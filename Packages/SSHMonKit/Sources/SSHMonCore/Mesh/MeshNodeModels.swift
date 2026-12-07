import Foundation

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

/// Default TCP port of macOS Remote Login (`sshd`) used by the `HOST_SSH` Mesh tunnel.
public enum MeshHostSSHPort {
    public static let defaultPort = 22

    /// Mirrors Go `proto.EffectiveHostSSHPort`: `0` (absent) or out-of-range values resolve to `22`.
    public static func effective(_ raw: Int) -> Int {
        (1...65_535).contains(raw) ? raw : defaultPort
    }

    public static func isValid(_ raw: Int) -> Bool {
        (1...65_535).contains(raw)
    }

    /// Accepts only `^[A-Za-z0-9._][A-Za-z0-9._-]{0,63}$` (no leading `-`, whitespace or control characters).
    public static func sanitizedUser(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= 64, trimmed == raw, let first = trimmed.unicodeScalars.first else { return nil }
        let allowedFirst = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._")
        let allowedRest = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-")
        guard allowedFirst.contains(first),
              trimmed.unicodeScalars.allSatisfy({ allowedRest.contains($0) }) else { return nil }
        return trimmed
    }
}

public struct MeshNodeSelfPolicy: Codable, Equatable, Sendable {
    public var allowHostMetrics: Bool
    public var allowHostPTY: Bool
    public var actAsConnector: Bool
    public var subnetPolicy: MeshSubnetPolicy
    /// Sandbox-compliant `HOST_SSH` tunnel: trusted peers reach this Mac's own loopback `sshd`.
    public var allowHostSSH: Bool
    /// Local Remote Login port (`0` = default `22`).
    public var hostSSHPort: Int
    /// Advisory short login name auto-populated by the engine when `allowHostSSH` is on (unsigned, never ACL).
    public var hostSSHUser: String
    /// Explicit zero-SSHD localhost port forwarding (`STREAM_LOCAL_PORT`, strictly isolated from `SUBNET_TCP`).
    public var allowLocalForwards: Bool
    /// Explicit loopback ports (`127.0.0.1:<port>`) permitted when `allowLocalForwards` is enabled.
    public var localForwardPorts: [Int]
    public var allowReadOnlyTriageAgent: Bool

    public init(allowHostMetrics: Bool = true,
                allowHostPTY: Bool = false,
                actAsConnector: Bool = false,
                subnetPolicy: MeshSubnetPolicy = MeshSubnetPolicy(),
                allowHostSSH: Bool = false,
                hostSSHPort: Int = 0,
                hostSSHUser: String = "",
                allowLocalForwards: Bool = false,
                localForwardPorts: [Int] = [],
                allowReadOnlyTriageAgent: Bool = false) {
        self.allowHostMetrics = allowHostMetrics
        self.allowHostPTY = allowHostPTY
        self.actAsConnector = actAsConnector
        self.subnetPolicy = subnetPolicy
        self.allowHostSSH = allowHostSSH
        self.hostSSHPort = hostSSHPort
        self.hostSSHUser = hostSSHUser
        self.allowLocalForwards = allowLocalForwards
        self.localForwardPorts = MeshLocalForwardPorts.sanitize(localForwardPorts)
        self.allowReadOnlyTriageAgent = allowReadOnlyTriageAgent
    }

    public var effectiveHostSSHPort: Int { MeshHostSSHPort.effective(hostSSHPort) }

    enum CodingKeys: String, CodingKey {
        case allowHostMetrics
        case allowHostPTY
        case actAsConnector
        case subnetPolicy
        case allowHostSSH
        case hostSSHPort
        case hostSSHUser
        case allowLocalForwards
        case localForwardPorts
        case allowReadOnlyTriageAgent
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        allowHostMetrics = try c.decodeIfPresent(Bool.self, forKey: .allowHostMetrics) ?? false
        allowHostPTY = try c.decodeIfPresent(Bool.self, forKey: .allowHostPTY) ?? false
        actAsConnector = try c.decodeIfPresent(Bool.self, forKey: .actAsConnector) ?? false
        subnetPolicy = try c.decodeIfPresent(MeshSubnetPolicy.self, forKey: .subnetPolicy) ?? MeshSubnetPolicy()
        allowHostSSH = try c.decodeIfPresent(Bool.self, forKey: .allowHostSSH) ?? false
        hostSSHPort = try c.decodeIfPresent(Int.self, forKey: .hostSSHPort) ?? 0
        hostSSHUser = try c.decodeIfPresent(String.self, forKey: .hostSSHUser) ?? ""
        allowLocalForwards = try c.decodeIfPresent(Bool.self, forKey: .allowLocalForwards) ?? false
        localForwardPorts = MeshLocalForwardPorts.sanitize(
            try c.decodeIfPresent([Int].self, forKey: .localForwardPorts) ?? []
        )
        allowReadOnlyTriageAgent = try c.decodeIfPresent(Bool.self, forKey: .allowReadOnlyTriageAgent) ?? false
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(allowHostMetrics, forKey: .allowHostMetrics)
        try c.encode(allowHostPTY, forKey: .allowHostPTY)
        try c.encode(actAsConnector, forKey: .actAsConnector)
        try c.encode(subnetPolicy, forKey: .subnetPolicy)
        try c.encode(allowHostSSH, forKey: .allowHostSSH)
        // Mirrors Go `json:"hostSSHPort,omitempty"`.
        if hostSSHPort != 0 {
            try c.encode(hostSSHPort, forKey: .hostSSHPort)
        }
        if !hostSSHUser.isEmpty {
            try c.encode(hostSSHUser, forKey: .hostSSHUser)
        }
        try c.encode(allowLocalForwards, forKey: .allowLocalForwards)
        let cleanPorts = MeshLocalForwardPorts.sanitize(localForwardPorts)
        if !cleanPorts.isEmpty {
            try c.encode(cleanPorts, forKey: .localForwardPorts)
        }
        if allowReadOnlyTriageAgent { try c.encode(true, forKey: .allowReadOnlyTriageAgent) }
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
    public var homeRelayId: String
    public var online: Bool
    public var endpoints: [MeshCandidateEndpoint]
    public var lanSubnets: [String]
    public var allowHostMetrics: Bool
    public var allowHostPTY: Bool
    public var actAsConnector: Bool
    public var subnetPolicy: MeshSubnetPolicy
    /// Peer advertises the sandbox-compliant `HOST_SSH` tunnel to its own loopback `sshd`.
    public var allowHostSSH: Bool
    /// Peer's advertised Remote Login port (`0` = default `22`).
    public var hostSSHPort: Int
    /// Optional advisory macOS short login name for prefilling the SSH username (never trusted for auth).
    public var hostSSHUser: String
    /// Peer exposes selected localhost ports via `STREAM_LOCAL_PORT`.
    public var allowLocalForwards: Bool
    public var localForwardPorts: [Int]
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
                homeRelayId: String = "",
                online: Bool = false,
                endpoints: [MeshCandidateEndpoint] = [],
                lanSubnets: [String] = [],
                allowHostMetrics: Bool = true,
                allowHostPTY: Bool = false,
                actAsConnector: Bool = false,
                subnetPolicy: MeshSubnetPolicy = MeshSubnetPolicy(),
                allowHostSSH: Bool = false,
                hostSSHPort: Int = 0,
                hostSSHUser: String = "",
                allowLocalForwards: Bool = false,
                localForwardPorts: [Int] = [],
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
        self.homeRelayId = homeRelayId
        self.online = online
        self.endpoints = endpoints
        self.lanSubnets = lanSubnets
        self.allowHostMetrics = allowHostMetrics
        self.allowHostPTY = allowHostPTY
        self.actAsConnector = actAsConnector
        self.subnetPolicy = subnetPolicy
        self.allowHostSSH = allowHostSSH
        self.hostSSHPort = hostSSHPort
        self.hostSSHUser = hostSSHUser
        self.allowLocalForwards = allowLocalForwards
        self.localForwardPorts = MeshLocalForwardPorts.sanitize(localForwardPorts)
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
        case homeRelayId
        case online
        case endpoints
        case lanSubnets
        case allowHostMetrics
        case allowHostPTY
        case actAsConnector
        case subnetPolicy
        case allowHostSSH
        case hostSSHPort
        case hostSSHUser
        case allowLocalForwards
        case localForwardPorts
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
        homeRelayId = try c.decodeIfPresent(String.self, forKey: .homeRelayId) ?? ""
        online = try c.decodeIfPresent(Bool.self, forKey: .online) ?? false
        endpoints = try c.decodeIfPresent([MeshCandidateEndpoint].self, forKey: .endpoints) ?? []
        lanSubnets = try c.decodeIfPresent([String].self, forKey: .lanSubnets) ?? []
        allowHostMetrics = try c.decodeIfPresent(Bool.self, forKey: .allowHostMetrics) ?? false
        allowHostPTY = try c.decodeIfPresent(Bool.self, forKey: .allowHostPTY) ?? false
        actAsConnector = try c.decodeIfPresent(Bool.self, forKey: .actAsConnector) ?? false
        subnetPolicy = try c.decodeIfPresent(MeshSubnetPolicy.self, forKey: .subnetPolicy) ?? MeshSubnetPolicy()
        allowHostSSH = try c.decodeIfPresent(Bool.self, forKey: .allowHostSSH) ?? false
        hostSSHPort = try c.decodeIfPresent(Int.self, forKey: .hostSSHPort) ?? 0
        hostSSHUser = try c.decodeIfPresent(String.self, forKey: .hostSSHUser) ?? ""
        allowLocalForwards = try c.decodeIfPresent(Bool.self, forKey: .allowLocalForwards) ?? false
        localForwardPorts = MeshLocalForwardPorts.sanitize(
            try c.decodeIfPresent([Int].self, forKey: .localForwardPorts) ?? []
        )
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

    public var effectiveHostSSHPort: Int { MeshHostSSHPort.effective(hostSSHPort) }

    /// Advisory login name safe for prefilling an SSH username (`nil` unless `allowHostSSH` and well-formed).
    public var sanitizedHostSSHUser: String? {
        guard allowHostSSH else { return nil }
        return MeshHostSSHPort.sanitizedUser(hostSSHUser)
    }

    /// Approved peer reachable through the `HOST_SSH` Mesh tunnel (full terminal / SFTP via its own `sshd`).
    public var canUseHostSSH: Bool {
        allowHostSSH && !pendingApproval
    }

    /// Approved peer advertising zero-SSHD localhost port forwards (`STREAM_LOCAL_PORT`).
    public var canUseLocalForwards: Bool {
        allowLocalForwards && !localForwardPorts.isEmpty && !pendingApproval
    }

    /// Peer is worth listing as a connectable server (monitoring, zero-SSHD PTY, or `HOST_SSH`).
    public var offersHostAccess: Bool {
        allowHostMetrics || allowHostPTY || allowHostSSH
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
    /// Optional Unix timestamp in milliseconds when `rttMillis` was last refreshed by Disco/QUIC.
    public var rttUpdatedAt: Int64?
    public var remoteAddr: String?
    public var lastError: String?
    public var keyConflict: Bool

    public init(node: MeshNodeInfo,
                linkType: MeshLinkType = .disconnected,
                rttMillis: Int64 = 0,
                rttUpdatedAt: Int64? = nil,
                remoteAddr: String? = nil,
                lastError: String? = nil,
                keyConflict: Bool = false) {
        self.node = node
        self.linkType = linkType
        self.rttMillis = rttMillis
        self.rttUpdatedAt = rttUpdatedAt
        self.remoteAddr = remoteAddr
        self.lastError = lastError
        self.keyConflict = keyConflict
    }

    enum CodingKeys: String, CodingKey {
        case node, linkType, rttMillis, rttUpdatedAt, remoteAddr, lastError, keyConflict
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        node = try c.decode(MeshNodeInfo.self, forKey: .node)
        linkType = try c.decodeIfPresent(MeshLinkType.self, forKey: .linkType) ?? .disconnected
        rttMillis = try c.decodeIfPresent(Int64.self, forKey: .rttMillis) ?? 0
        rttUpdatedAt = try c.decodeIfPresent(Int64.self, forKey: .rttUpdatedAt)
        remoteAddr = try c.decodeIfPresent(String.self, forKey: .remoteAddr)
        lastError = try c.decodeIfPresent(String.self, forKey: .lastError)
        keyConflict = try c.decodeIfPresent(Bool.self, forKey: .keyConflict) ?? false
    }
}
