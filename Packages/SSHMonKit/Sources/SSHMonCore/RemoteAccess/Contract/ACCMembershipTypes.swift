import Foundation

// MARK: - Membership Store Schema & Lifecycle Enums (`ACC-00-interface.md §1.2, §1.4`)

/// Frozen single-writer membership manifest schema version (`§1.2`).
public let accMembershipStoreSchemaVersion = 1

/// Persistent device lifecycle state machine (`§1.2`).
public enum DeviceIdentityState: String, Codable, CaseIterable, Hashable, Equatable, Sendable {
    case provisioning
    case registered
    case removing
    case removed
}

/// Crash-recoverable outbox operation kind (`§1.2`).
public enum PendingOpKind: String, Codable, CaseIterable, Hashable, Equatable, Sendable {
    case register
    case remove
    case revokeRefresh
}

/// Explicit coordinator token permission domain (`§1.4`).
public enum AuthSessionScope: String, Codable, CaseIterable, Hashable, Equatable, Sendable {
    case unboundAuthSession = "UnboundAuthSession"
    case pendingApprovalDeviceSession = "PendingApprovalDeviceSession"
    case approvedDeviceSession = "ApprovedDeviceSession"
}

// MARK: - DesiredOnline

/// Records which `MeshPrincipal` should attempt to go online after startup (`§1.2`).
public struct DesiredOnline: Codable, Hashable, Equatable, Sendable {
    public var principal: MeshPrincipal
    public var serverURL: String
    public var revision: UInt64

    public init(principal: MeshPrincipal, serverURL: String, revision: UInt64) {
        self.principal = principal
        self.serverURL = serverURL
        self.revision = revision
    }

    public func validate() throws {
        try principal.validate()
        _ = try normalizeServerURL(serverURL)
        guard revision > 0 else {
            throw ACCContractError.invalidValue(field: "desiredOnline.revision", reason: "must be > 0")
        }
    }

    private enum CodingKeys: String, CodingKey {
        case principal
        case serverURL = "serverUrl"
        case revision
    }

    public init(from decoder: Decoder) throws {
        _ = try ACCStrictCoding.rejectUnknownKeys(in: decoder, allowed: ["principal", "serverUrl", "revision"])
        let container = try decoder.container(keyedBy: CodingKeys.self)
        principal = try container.decode(MeshPrincipal.self, forKey: .principal)
        serverURL = try container.decode(String.self, forKey: .serverURL)
        revision = try container.decode(UInt64.self, forKey: .revision)
        try validate()
    }
}

// MARK: - DeviceIdentityRecord

/// Non-secret metadata for one per-principal device identity (`§1.2`).
/// Secret credentials are never persisted in the manifest; they are referenced strictly via `credRef`.
public struct DeviceIdentityRecord: Codable, Hashable, Equatable, Sendable {
    public var principal: MeshPrincipal
    public var serverURL: String
    public var nodeID: NodeID
    public var keyRef: String
    public var publicKeyFingerprint: SHA256Fingerprint
    public var deviceName: String
    public var deviceGen: UInt64
    public var state: DeviceIdentityState
    public var credRef: CredRef?
    public var credRevision: UInt64
    public var refreshFamilyID: RefreshFamilyID?
    public var createdAt: ACCTimestamp

    public init(
        principal: MeshPrincipal,
        serverURL: String,
        nodeID: NodeID,
        keyRef: String,
        publicKeyFingerprint: SHA256Fingerprint,
        deviceName: String,
        deviceGen: UInt64,
        state: DeviceIdentityState,
        credRef: CredRef? = nil,
        credRevision: UInt64,
        refreshFamilyID: RefreshFamilyID? = nil,
        createdAt: ACCTimestamp
    ) {
        self.principal = principal
        self.serverURL = serverURL
        self.nodeID = nodeID
        self.keyRef = keyRef
        self.publicKeyFingerprint = publicKeyFingerprint
        self.deviceName = deviceName
        self.deviceGen = deviceGen
        self.state = state
        self.credRef = credRef
        self.credRevision = credRevision
        self.refreshFamilyID = refreshFamilyID
        self.createdAt = createdAt
    }

    public func validate() throws {
        try principal.validate()
        _ = try normalizeServerURL(serverURL)
        guard !ACCGoString.isBlank(keyRef) else {
            throw ACCContractError.invalidValue(field: "identity.keyRef", reason: "is required")
        }
        guard !ACCGoString.isBlank(deviceName) else {
            throw ACCContractError.invalidValue(field: "identity.deviceName", reason: "is required")
        }
        guard deviceGen > 0 else {
            throw ACCContractError.invalidValue(field: "identity.deviceGen", reason: "must be > 0")
        }
        if state == .removed, credRef != nil || refreshFamilyID != nil {
            throw ACCContractError.invalidValue(
                field: "identity.state",
                reason: "removed device identity must not retain credRef or refreshFamilyId"
            )
        }
        try ACCTimestampValidation.requireNonZero(createdAt, field: "identity.createdAt")
    }

    private enum CodingKeys: String, CodingKey {
        case principal
        case serverURL = "serverUrl"
        case nodeID = "nodeId"
        case keyRef
        case publicKeyFingerprint
        case deviceName
        case deviceGen
        case state
        case credRef
        case credRevision
        case refreshFamilyID = "refreshFamilyId"
        case createdAt
    }

    private static let allowedKeys: Set<String> = [
        "principal", "serverUrl", "nodeId", "keyRef", "publicKeyFingerprint",
        "deviceName", "deviceGen", "state", "credRef", "credRevision",
        "refreshFamilyId", "createdAt",
    ]

    public init(from decoder: Decoder) throws {
        let raw = try ACCStrictCoding.rejectUnknownKeys(in: decoder, allowed: Self.allowedKeys)
        try ACCStrictCoding.rejectNullKeys(in: raw)
        let container = try decoder.container(keyedBy: CodingKeys.self)
        principal = try container.decode(MeshPrincipal.self, forKey: .principal)
        serverURL = try container.decode(String.self, forKey: .serverURL)
        nodeID = try container.decode(NodeID.self, forKey: .nodeID)
        keyRef = try container.decode(String.self, forKey: .keyRef)
        publicKeyFingerprint = try container.decode(SHA256Fingerprint.self, forKey: .publicKeyFingerprint)
        deviceName = try container.decode(String.self, forKey: .deviceName)
        deviceGen = try container.decode(UInt64.self, forKey: .deviceGen)
        state = try container.decode(DeviceIdentityState.self, forKey: .state)
        credRef = try container.decodeIfPresent(CredRef.self, forKey: .credRef)
        credRevision = try container.decode(UInt64.self, forKey: .credRevision)
        refreshFamilyID = try container.decodeIfPresent(RefreshFamilyID.self, forKey: .refreshFamilyID)
        createdAt = try container.decode(ACCTimestamp.self, forKey: .createdAt)
        try validate()
    }
}

// MARK: - PendingMembershipOp

/// Atomic outbox entry for crash-safe register/remove/revokeRefresh operations (`§1.2`).
public struct PendingMembershipOp: Codable, Hashable, Equatable, Sendable {
    public var operationID: OperationID
    public var kind: PendingOpKind
    public var principal: MeshPrincipal
    public var nodeID: NodeID
    public var refreshFamilyID: RefreshFamilyID?
    public var credRef: CredRef?
    public var createdAt: ACCTimestamp

    public init(
        operationID: OperationID,
        kind: PendingOpKind,
        principal: MeshPrincipal,
        nodeID: NodeID,
        refreshFamilyID: RefreshFamilyID? = nil,
        credRef: CredRef? = nil,
        createdAt: ACCTimestamp
    ) {
        self.operationID = operationID
        self.kind = kind
        self.principal = principal
        self.nodeID = nodeID
        self.refreshFamilyID = refreshFamilyID
        self.credRef = credRef
        self.createdAt = createdAt
    }

    public func validate() throws {
        try principal.validate()
        if kind == .revokeRefresh {
            guard refreshFamilyID != nil else {
                throw ACCContractError.invalidValue(
                    field: "pendingOp.refreshFamilyId",
                    reason: "revokeRefresh requires valid refreshFamilyId"
                )
            }
            guard credRef != nil else {
                throw ACCContractError.invalidValue(
                    field: "pendingOp.credRef",
                    reason: "revokeRefresh requires valid credRef"
                )
            }
        }
        try ACCTimestampValidation.requireNonZero(createdAt, field: "pendingOp.createdAt")
    }

    private enum CodingKeys: String, CodingKey {
        case operationID = "operationId"
        case kind
        case principal
        case nodeID = "nodeId"
        case refreshFamilyID = "refreshFamilyId"
        case credRef
        case createdAt
    }

    private static let allowedKeys: Set<String> = [
        "operationId", "kind", "principal", "nodeId", "refreshFamilyId", "credRef", "createdAt",
    ]

    public init(from decoder: Decoder) throws {
        let raw = try ACCStrictCoding.rejectUnknownKeys(in: decoder, allowed: Self.allowedKeys)
        try ACCStrictCoding.rejectNullKeys(in: raw)
        let container = try decoder.container(keyedBy: CodingKeys.self)
        operationID = try container.decode(OperationID.self, forKey: .operationID)
        kind = try container.decode(PendingOpKind.self, forKey: .kind)
        principal = try container.decode(MeshPrincipal.self, forKey: .principal)
        nodeID = try container.decode(NodeID.self, forKey: .nodeID)
        refreshFamilyID = try container.decodeIfPresent(RefreshFamilyID.self, forKey: .refreshFamilyID)
        credRef = try container.decodeIfPresent(CredRef.self, forKey: .credRef)
        createdAt = try container.decode(ACCTimestamp.self, forKey: .createdAt)
        try validate()
    }
}

// MARK: - MembershipStoreSnapshot

/// Single-writer atomic manifest committed by `MembershipSupervisor` (`§1.2`).
public struct MembershipStoreSnapshot: Codable, Hashable, Equatable, Sendable {
    public static let schemaVersion = accMembershipStoreSchemaVersion

    public var schemaVersion: Int
    public var localHostID: LocalHostID
    public var desiredOnline: DesiredOnline?
    public var identities: [DeviceIdentityRecord]
    public var pendingOps: [PendingMembershipOp]
    public var obsoleteCredRefs: [CredRef]

    public init(
        schemaVersion: Int = accMembershipStoreSchemaVersion,
        localHostID: LocalHostID,
        desiredOnline: DesiredOnline?,
        identities: [DeviceIdentityRecord],
        pendingOps: [PendingMembershipOp],
        obsoleteCredRefs: [CredRef]
    ) {
        self.schemaVersion = schemaVersion
        self.localHostID = localHostID
        self.desiredOnline = desiredOnline
        self.identities = identities
        self.pendingOps = pendingOps
        self.obsoleteCredRefs = obsoleteCredRefs
    }

    public func validate() throws {
        guard schemaVersion == Self.schemaVersion else {
            throw ACCContractError.invalidValue(
                field: "schemaVersion",
                reason: "unsupported membership schemaVersion \(schemaVersion)"
            )
        }
        try desiredOnline?.validate()

        var seenNodes: Set<NodeID> = []
        var seenActivePrincipals: Set<MeshPrincipal> = []
        var activeCreds: Set<CredRef> = []
        var activeRefreshFamilies: Set<RefreshFamilyID> = []

        for (index, identity) in identities.enumerated() {
            try identity.validate()
            guard seenNodes.insert(identity.nodeID).inserted else {
                throw ACCContractError.invalidValue(
                    field: "identities[\(index)].nodeId",
                    reason: "duplicate identity nodeId \(identity.nodeID.rawValue)"
                )
            }
            if identity.state != .removed {
                guard seenActivePrincipals.insert(identity.principal).inserted else {
                    throw ACCContractError.invalidValue(
                        field: "identities[\(index)].principal",
                        reason: "duplicate active identity for principal \(identity.principal.userID)"
                    )
                }
            }
            if let credRef = identity.credRef {
                guard activeCreds.insert(credRef).inserted else {
                    throw ACCContractError.invalidValue(
                        field: "identities[\(index)].credRef",
                        reason: "duplicate active credRef \(credRef.rawValue)"
                    )
                }
            }
            if let refreshFamilyID = identity.refreshFamilyID {
                guard activeRefreshFamilies.insert(refreshFamilyID).inserted else {
                    throw ACCContractError.invalidValue(
                        field: "identities[\(index)].refreshFamilyId",
                        reason: "duplicate active refreshFamilyId \(refreshFamilyID.rawValue)"
                    )
                }
            }
        }

        var seenObsolete: Set<CredRef> = []
        for (index, ref) in obsoleteCredRefs.enumerated() {
            guard !activeCreds.contains(ref) else {
                throw ACCContractError.invalidValue(
                    field: "obsoleteCredRefs[\(index)]",
                    reason: "active credRef \(ref.rawValue) cannot be obsolete"
                )
            }
            guard seenObsolete.insert(ref).inserted else {
                throw ACCContractError.invalidValue(
                    field: "obsoleteCredRefs[\(index)]",
                    reason: "duplicate obsoleteCredRef \(ref.rawValue)"
                )
            }
        }

        var seenOps: Set<OperationID> = []
        var revokeByCred: [CredRef: PendingMembershipOp] = [:]
        var revokeByRefresh: [RefreshFamilyID: PendingMembershipOp] = [:]

        for (index, op) in pendingOps.enumerated() {
            try op.validate()
            guard seenOps.insert(op.operationID).inserted else {
                throw ACCContractError.invalidValue(
                    field: "pendingOps[\(index)].operationId",
                    reason: "duplicate pendingOp operationId \(op.operationID.rawValue)"
                )
            }
            if op.kind == .revokeRefresh, let credRef = op.credRef, let refreshFamilyID = op.refreshFamilyID {
                guard !activeCreds.contains(credRef) else {
                    throw ACCContractError.invalidValue(
                        field: "pendingOps[\(index)].credRef",
                        reason: "revokeRefresh credRef \(credRef.rawValue) collides with active identity credRef"
                    )
                }
                guard !activeRefreshFamilies.contains(refreshFamilyID) else {
                    throw ACCContractError.invalidValue(
                        field: "pendingOps[\(index)].refreshFamilyId",
                        reason: "revokeRefresh refreshFamilyId \(refreshFamilyID.rawValue) collides with active identity refreshFamilyId"
                    )
                }
                guard seenObsolete.contains(credRef) else {
                    throw ACCContractError.invalidValue(
                        field: "pendingOps[\(index)].credRef",
                        reason: "revokeRefresh credRef \(credRef.rawValue) must be tracked in obsoleteCredRefs"
                    )
                }
                if let prev = revokeByCred[credRef] {
                    guard prev.refreshFamilyID == refreshFamilyID, prev.principal == op.principal, prev.nodeID == op.nodeID else {
                        throw ACCContractError.invalidValue(
                            field: "pendingOps[\(index)]",
                            reason: "conflicting revokeRefresh for credRef \(credRef.rawValue)"
                        )
                    }
                } else {
                    revokeByCred[credRef] = op
                }
                if let prev = revokeByRefresh[refreshFamilyID] {
                    guard prev.credRef == credRef, prev.principal == op.principal, prev.nodeID == op.nodeID else {
                        throw ACCContractError.invalidValue(
                            field: "pendingOps[\(index)]",
                            reason: "conflicting revokeRefresh for refreshFamilyId \(refreshFamilyID.rawValue)"
                        )
                    }
                } else {
                    revokeByRefresh[refreshFamilyID] = op
                }
            }
        }
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion
        case localHostID = "localHostId"
        case desiredOnline
        case identities
        case pendingOps
        case obsoleteCredRefs
    }

    private static let allowedKeys: Set<String> = [
        "schemaVersion", "localHostId", "desiredOnline",
        "identities", "pendingOps", "obsoleteCredRefs",
    ]

    public init(from decoder: Decoder) throws {
        let raw = try ACCStrictCoding.rejectUnknownKeys(in: decoder, allowed: Self.allowedKeys)
        try ACCStrictCoding.rejectNullKeys(in: raw, except: ["desiredOnline"])
        let container = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try container.decode(Int.self, forKey: .schemaVersion)
        localHostID = try container.decode(LocalHostID.self, forKey: .localHostID)
        desiredOnline = try container.decodeIfPresent(DesiredOnline.self, forKey: .desiredOnline)
        identities = try container.decode([DeviceIdentityRecord].self, forKey: .identities)
        pendingOps = try container.decode([PendingMembershipOp].self, forKey: .pendingOps)
        obsoleteCredRefs = try container.decode([CredRef].self, forKey: .obsoleteCredRefs)
        try validate()
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(schemaVersion, forKey: .schemaVersion)
        try container.encode(localHostID, forKey: .localHostID)
        // Must serialize explicit JSON `null` when logged out (matches Go `*DesiredOnline` without `omitempty`).
        try container.encode(desiredOnline, forKey: .desiredOnline)
        try container.encode(identities, forKey: .identities)
        try container.encode(pendingOps, forKey: .pendingOps)
        try container.encode(obsoleteCredRefs, forKey: .obsoleteCredRefs)
    }
}
