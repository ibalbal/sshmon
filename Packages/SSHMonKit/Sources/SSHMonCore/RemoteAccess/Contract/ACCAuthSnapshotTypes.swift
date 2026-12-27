import Foundation

// MARK: - Authoritative AuthSnapshot (`ACC-00-interface.md §2.4, §2.8 #1, §3.4, §4.1`)

/// Immutable resource binding frozen on a server-issued Grant (`§2.4, §3.4`).
public struct GrantResource: Codable, Hashable, Equatable, Sendable {
    public var kind: AccessResourceKind
    public var hostLocalHostID: LocalHostID
    public var hostNodeID: NodeID
    public var hostSessionID: String?
    public var shellGeneration: UInt64?

    public init(
        kind: AccessResourceKind,
        hostLocalHostID: LocalHostID,
        hostNodeID: NodeID,
        hostSessionID: String? = nil,
        shellGeneration: UInt64? = nil
    ) {
        self.kind = kind
        self.hostLocalHostID = hostLocalHostID
        self.hostNodeID = hostNodeID
        self.hostSessionID = hostSessionID
        self.shellGeneration = shellGeneration
    }

    public func validate() throws {
        switch kind {
        case .host:
            guard (hostSessionID == nil || hostSessionID == ""),
                  (shellGeneration == nil || shellGeneration == 0) else {
                throw ACCContractError.invalidValue(
                    field: "grantResource",
                    reason: "host grant resource must not set hostSessionId or shellGeneration"
                )
            }
        case .terminalSession:
            guard let hostSessionID, !ACCGoString.isBlank(hostSessionID) else {
                throw ACCContractError.invalidValue(
                    field: "grantResource.hostSessionId",
                    reason: "terminalSession grant resource requires hostSessionId"
                )
            }
            guard let shellGeneration, shellGeneration > 0 else {
                throw ACCContractError.invalidValue(
                    field: "grantResource.shellGeneration",
                    reason: "terminalSession grant resource requires shellGeneration > 0"
                )
            }
        }
    }

    private enum CodingKeys: String, CodingKey {
        case kind
        case hostLocalHostID = "hostLocalHostId"
        case hostNodeID = "hostNodeId"
        case hostSessionID = "hostSessionId"
        case shellGeneration
    }

    private static let allowedKeys: Set<String> = [
        "kind", "hostLocalHostId", "hostNodeId", "hostSessionId", "shellGeneration",
    ]

    public init(from decoder: Decoder) throws {
        let raw = try ACCStrictCoding.rejectUnknownKeys(in: decoder, allowed: Self.allowedKeys)
        try ACCStrictCoding.rejectNullKeys(in: raw)
        let container = try decoder.container(keyedBy: CodingKeys.self)
        kind = try container.decode(AccessResourceKind.self, forKey: .kind)
        hostLocalHostID = try container.decode(LocalHostID.self, forKey: .hostLocalHostID)
        hostNodeID = try container.decode(NodeID.self, forKey: .hostNodeID)
        hostSessionID = try container.decodeIfPresent(String.self, forKey: .hostSessionID)
        shellGeneration = try container.decodeIfPresent(UInt64.self, forKey: .shellGeneration)
        try validate()
    }
}

/// One authoritative peer entry in `AuthSnapshot` (`§2.8 #1, §3.4, §4.1`).
public struct AuthSnapshotPeer: Codable, Hashable, Equatable, Sendable {
    public var principal: MeshPrincipal
    public var nodeID: NodeID
    public var publicKeyFingerprint: SHA256Fingerprint
    public var approved: Bool
    public var online: Bool
    public var onlineSessionID: OnlineSessionID?
    public var privacyMode: PrivacyMode
    public var privacyRevision: UInt64
    public var routeEndpoints: [String]

    public init(
        principal: MeshPrincipal,
        nodeID: NodeID,
        publicKeyFingerprint: SHA256Fingerprint,
        approved: Bool,
        online: Bool,
        onlineSessionID: OnlineSessionID? = nil,
        privacyMode: PrivacyMode,
        privacyRevision: UInt64,
        routeEndpoints: [String]
    ) {
        self.principal = principal
        self.nodeID = nodeID
        self.publicKeyFingerprint = publicKeyFingerprint
        self.approved = approved
        self.online = online
        self.onlineSessionID = onlineSessionID
        self.privacyMode = privacyMode
        self.privacyRevision = privacyRevision
        self.routeEndpoints = routeEndpoints
    }

    public func validate() throws {
        try principal.validate()
        guard privacyRevision > 0 else {
            throw ACCContractError.invalidValue(field: "peer.privacyRevision", reason: "must be > 0")
        }
        if online {
            guard onlineSessionID != nil else {
                throw ACCContractError.invalidValue(field: "peer.onlineSessionId", reason: "online peer requires valid onlineSessionId")
            }
        } else {
            guard onlineSessionID == nil else {
                throw ACCContractError.invalidValue(field: "peer.onlineSessionId", reason: "offline peer must not carry onlineSessionId")
            }
            guard routeEndpoints.isEmpty else {
                throw ACCContractError.invalidValue(field: "peer.routeEndpoints", reason: "offline peer must not carry routeEndpoints")
            }
        }
        if privacyMode == .relayOnly && !routeEndpoints.isEmpty {
            throw ACCContractError.invalidValue(field: "peer.routeEndpoints", reason: "relayOnly peer must not carry routeEndpoints")
        }
        for (index, endpoint) in routeEndpoints.enumerated() where !ACCNetworkValidation.isValidAddrPort(endpoint) {
            throw ACCContractError.invalidValue(field: "peer.routeEndpoints[\(index)]", reason: "invalid addr:port \"\(endpoint)\"")
        }
    }

    private enum CodingKeys: String, CodingKey {
        case principal
        case nodeID = "nodeId"
        case publicKeyFingerprint
        case approved
        case online
        case onlineSessionID = "onlineSessionId"
        case privacyMode
        case privacyRevision
        case routeEndpoints
    }

    private static let allowedKeys: Set<String> = [
        "principal", "nodeId", "publicKeyFingerprint", "approved", "online",
        "onlineSessionId", "privacyMode", "privacyRevision", "routeEndpoints",
    ]

    public init(from decoder: Decoder) throws {
        let raw = try ACCStrictCoding.rejectUnknownKeys(in: decoder, allowed: Self.allowedKeys)
        try ACCStrictCoding.rejectNullKeys(in: raw)
        let container = try decoder.container(keyedBy: CodingKeys.self)
        principal = try container.decode(MeshPrincipal.self, forKey: .principal)
        nodeID = try container.decode(NodeID.self, forKey: .nodeID)
        publicKeyFingerprint = try container.decode(SHA256Fingerprint.self, forKey: .publicKeyFingerprint)
        approved = try container.decode(Bool.self, forKey: .approved)
        online = try container.decode(Bool.self, forKey: .online)
        onlineSessionID = try container.decodeIfPresent(OnlineSessionID.self, forKey: .onlineSessionID)
        privacyMode = try container.decode(PrivacyMode.self, forKey: .privacyMode)
        privacyRevision = try container.decode(UInt64.self, forKey: .privacyRevision)
        routeEndpoints = try container.decode([String].self, forKey: .routeEndpoints)
        try validate()
    }
}

/// One authoritative share grant entry in `AuthSnapshot` (`§2.8 #1, §3.4`).
public struct AuthSnapshotGrant: Codable, Hashable, Equatable, Sendable {
    public var shareID: ShareID
    public var grantID: GrantID
    public var granteePrincipal: MeshPrincipal
    public var resource: GrantResource
    public var capabilities: [RemoteCapability]
    public var allowedPorts: [UInt16]?
    public var allowedCIDRs: [String]?
    public var maxConcurrentAccess: Int
    public var requireConfirmEachTime: Bool
    public var crossAccountRelayOnly: Bool
    public var grantExpiresAt: ACCTimestamp

    public init(
        shareID: ShareID,
        grantID: GrantID,
        granteePrincipal: MeshPrincipal,
        resource: GrantResource,
        capabilities: [RemoteCapability],
        allowedPorts: [UInt16]? = nil,
        allowedCIDRs: [String]? = nil,
        maxConcurrentAccess: Int,
        requireConfirmEachTime: Bool,
        crossAccountRelayOnly: Bool,
        grantExpiresAt: ACCTimestamp
    ) {
        self.shareID = shareID
        self.grantID = grantID
        self.granteePrincipal = granteePrincipal
        self.resource = resource
        self.capabilities = capabilities
        self.allowedPorts = allowedPorts
        self.allowedCIDRs = allowedCIDRs
        self.maxConcurrentAccess = maxConcurrentAccess
        self.requireConfirmEachTime = requireConfirmEachTime
        self.crossAccountRelayOnly = crossAccountRelayOnly
        self.grantExpiresAt = grantExpiresAt
    }

    public func validate() throws {
        try granteePrincipal.validate()
        try resource.validate()
        guard !capabilities.isEmpty else {
            throw ACCContractError.invalidValue(field: "grant.capabilities", reason: "requires at least one capability")
        }
        guard maxConcurrentAccess >= 0 else {
            throw ACCContractError.invalidValue(field: "grant.maxConcurrentAccess", reason: "must be >= 0")
        }
        try ACCTimestampValidation.requireNonZero(grantExpiresAt, field: "grant.grantExpiresAt")
        var seenCaps: Set<RemoteCapability> = []
        var needPorts = false
        var needCIDRs = false
        for cap in capabilities {
            guard seenCaps.insert(cap).inserted else {
                throw ACCContractError.invalidValue(field: "grant.capabilities", reason: "duplicate grant capability \"\(cap.rawValue)\"")
            }
            if resource.kind == .terminalSession && !cap.allowedInSingleSessionShare {
                throw ACCContractError.invalidValue(
                    field: "grant.capabilities",
                    reason: "capability \"\(cap.rawValue)\" is forbidden in single-session grant"
                )
            }
            if cap == .portForward {
                needPorts = true
            } else if cap == .lanAccess {
                needPorts = true
                needCIDRs = true
            }
        }
        for (index, port) in (allowedPorts ?? []).enumerated() where port == 0 {
            throw ACCContractError.invalidValue(field: "grant.allowedPorts[\(index)]", reason: "must be 1..65535")
        }
        for (index, cidr) in (allowedCIDRs ?? []).enumerated() where !ACCNetworkValidation.isValidCIDR(cidr) {
            throw ACCContractError.invalidValue(field: "grant.allowedCidrs[\(index)]", reason: "invalid CIDR \"\(cidr)\"")
        }
        if needPorts && (allowedPorts?.isEmpty ?? true) {
            throw ACCContractError.invalidValue(field: "grant.allowedPorts", reason: "port.forward or lan.access requires allowedPorts")
        }
        if needCIDRs && (allowedCIDRs?.isEmpty ?? true) {
            throw ACCContractError.invalidValue(field: "grant.allowedCidrs", reason: "lan.access requires allowedCidrs")
        }
    }

    private enum CodingKeys: String, CodingKey {
        case shareID = "shareId"
        case grantID = "grantId"
        case granteePrincipal
        case resource
        case capabilities
        case allowedPorts
        case allowedCIDRs = "allowedCidrs"
        case maxConcurrentAccess
        case requireConfirmEachTime
        case crossAccountRelayOnly
        case grantExpiresAt
    }

    private static let allowedKeys: Set<String> = [
        "shareId", "grantId", "granteePrincipal", "resource", "capabilities",
        "allowedPorts", "allowedCidrs", "maxConcurrentAccess",
        "requireConfirmEachTime", "crossAccountRelayOnly", "grantExpiresAt",
    ]

    public init(from decoder: Decoder) throws {
        let raw = try ACCStrictCoding.rejectUnknownKeys(in: decoder, allowed: Self.allowedKeys)
        try ACCStrictCoding.rejectNullKeys(in: raw)
        let container = try decoder.container(keyedBy: CodingKeys.self)
        shareID = try container.decode(ShareID.self, forKey: .shareID)
        grantID = try container.decode(GrantID.self, forKey: .grantID)
        granteePrincipal = try container.decode(MeshPrincipal.self, forKey: .granteePrincipal)
        resource = try container.decode(GrantResource.self, forKey: .resource)
        capabilities = try container.decode([RemoteCapability].self, forKey: .capabilities)
        allowedPorts = try container.decodeIfPresent([UInt16].self, forKey: .allowedPorts)
        allowedCIDRs = try container.decodeIfPresent([String].self, forKey: .allowedCIDRs)
        maxConcurrentAccess = try container.decode(Int.self, forKey: .maxConcurrentAccess)
        requireConfirmEachTime = try container.decode(Bool.self, forKey: .requireConfirmEachTime)
        crossAccountRelayOnly = try container.decode(Bool.self, forKey: .crossAccountRelayOnly)
        grantExpiresAt = try container.decode(ACCTimestamp.self, forKey: .grantExpiresAt)
        try validate()
    }
}

/// Trusted local viewer identity and privacy context for D17 / Relay-Only validation (`§4.1`).
public struct AuthSnapshotViewer: Hashable, Equatable, Sendable {
    public var principal: MeshPrincipal
    public var privacyMode: PrivacyMode

    public init(principal: MeshPrincipal, privacyMode: PrivacyMode) {
        self.principal = principal
        self.privacyMode = privacyMode
    }

    public func validate() throws {
        try principal.validate()
    }
}

/// Whole-snapshot authorization projection bound to one `OnlineSessionID` and 120s lease (`§2.8 #1, §3.4`).
public struct AuthSnapshot: Codable, Hashable, Equatable, Sendable {
    public var onlineSessionID: OnlineSessionID
    public var authRevision: UInt64
    public var leaseExpiresAt: ACCTimestamp
    public var peers: [AuthSnapshotPeer]
    public var grants: [AuthSnapshotGrant]

    public init(
        onlineSessionID: OnlineSessionID,
        authRevision: UInt64,
        leaseExpiresAt: ACCTimestamp,
        peers: [AuthSnapshotPeer],
        grants: [AuthSnapshotGrant]
    ) {
        self.onlineSessionID = onlineSessionID
        self.authRevision = authRevision
        self.leaseExpiresAt = leaseExpiresAt
        self.peers = peers
        self.grants = grants
    }

    public func validate() throws {
        guard authRevision > 0 else {
            throw ACCContractError.invalidValue(field: "authSnapshot.authRevision", reason: "must be > 0")
        }
        try ACCTimestampValidation.requireNonZero(leaseExpiresAt, field: "authSnapshot.leaseExpiresAt")
        struct PeerKey: Hashable {
            let principal: MeshPrincipal
            let nodeID: NodeID
        }
        var seenPeers: Set<PeerKey> = []
        for peer in peers {
            try peer.validate()
            guard seenPeers.insert(PeerKey(principal: peer.principal, nodeID: peer.nodeID)).inserted else {
                throw ACCContractError.invalidValue(
                    field: "authSnapshot.peers",
                    reason: "duplicate peer entry (\(peer.principal.userID), \(peer.nodeID.rawValue))"
                )
            }
        }
        var seenGrants: Set<GrantID> = []
        var relayOnlyPrincipals: Set<MeshPrincipal> = []
        for grant in grants {
            try grant.validate()
            guard seenGrants.insert(grant.grantID).inserted else {
                throw ACCContractError.invalidValue(
                    field: "authSnapshot.grants",
                    reason: "duplicate grantId \(grant.grantID.rawValue)"
                )
            }
            if grant.crossAccountRelayOnly {
                relayOnlyPrincipals.insert(grant.granteePrincipal)
            }
        }
        for (index, peer) in peers.enumerated() {
            if relayOnlyPrincipals.contains(peer.principal) && !peer.routeEndpoints.isEmpty {
                throw ACCContractError.invalidValue(
                    field: "authSnapshot.peers[\(index)].routeEndpoints",
                    reason: "cross-account relay-only peer \(peer.nodeID.rawValue) must have empty routeEndpoints"
                )
            }
        }
    }

    /// Enforces trusted viewer-derived D17 cross-account relay-only and viewer `relayOnly` invariants (`§4.1`).
    public func validate(for viewer: AuthSnapshotViewer) throws {
        try viewer.validate()
        try validate()
        for (index, grant) in grants.enumerated() {
            if grant.granteePrincipal != viewer.principal && !grant.crossAccountRelayOnly {
                throw ACCContractError.invalidValue(
                    field: "authSnapshot.grants[\(index)].crossAccountRelayOnly",
                    reason: "cross-account grant \(grant.grantID.rawValue) must set crossAccountRelayOnly=true"
                )
            }
        }
        for (index, peer) in peers.enumerated() {
            if viewer.privacyMode == .relayOnly && !peer.routeEndpoints.isEmpty {
                throw ACCContractError.invalidValue(
                    field: "authSnapshot.peers[\(index)].routeEndpoints",
                    reason: "viewer in relayOnly mode forbids routeEndpoints on peer \(peer.nodeID.rawValue)"
                )
            }
            if peer.principal != viewer.principal && !peer.routeEndpoints.isEmpty {
                throw ACCContractError.invalidValue(
                    field: "authSnapshot.peers[\(index)].routeEndpoints",
                    reason: "cross-account peer \(peer.nodeID.rawValue) must have empty routeEndpoints (D17)"
                )
            }
        }
    }

    private enum CodingKeys: String, CodingKey {
        case onlineSessionID = "onlineSessionId"
        case authRevision
        case leaseExpiresAt
        case peers
        case grants
    }

    private static let allowedKeys: Set<String> = [
        "onlineSessionId", "authRevision", "leaseExpiresAt", "peers", "grants",
    ]

    public init(from decoder: Decoder) throws {
        let raw = try ACCStrictCoding.rejectUnknownKeys(in: decoder, allowed: Self.allowedKeys)
        try ACCStrictCoding.rejectNullKeys(in: raw)
        let container = try decoder.container(keyedBy: CodingKeys.self)
        onlineSessionID = try container.decode(OnlineSessionID.self, forKey: .onlineSessionID)
        authRevision = try container.decode(UInt64.self, forKey: .authRevision)
        leaseExpiresAt = try container.decode(ACCTimestamp.self, forKey: .leaseExpiresAt)
        peers = try container.decode([AuthSnapshotPeer].self, forKey: .peers)
        grants = try container.decode([AuthSnapshotGrant].self, forKey: .grants)
        try validate()
    }
}
