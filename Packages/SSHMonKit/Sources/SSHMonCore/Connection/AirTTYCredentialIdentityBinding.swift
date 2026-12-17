import Foundation

// MARK: - Immutable Auth Identity Snapshot (P2-11-interface B.10.2, B.12, B.16; P2-09-R2 §5.3)

/// Non-secret authentication declaration of one SSH endpoint (target or hop): method, expected public key,
/// keyRef, full certificate fingerprints and local identity sources. Any change is a new authentication identity.
public struct AirTTYEndpointAuthDeclaration: Hashable, Sendable {
    public let authMethod: String
    public let privateKeyPath: String?
    public let identityFiles: [String]?
    public let certificatePath: String?
    public let identityAgent: String?
    public let externalKeys: [AirTTYExternalKeySpec]?
    public let inlineIdentity: AirTTYInlineIdentity?

    public init(target: AirTTYConnectionTarget) {
        authMethod = target.authMethod
        privateKeyPath = target.privateKeyPath
        identityFiles = target.identityFiles
        certificatePath = target.certificatePath
        identityAgent = target.identityAgent
        externalKeys = target.externalKeys
        inlineIdentity = target.inlineIdentity
    }

    public init(hop: AirTTYConnectionHop) {
        authMethod = hop.authMethod
        privateKeyPath = hop.privateKeyPath
        identityFiles = hop.identityFiles
        certificatePath = hop.certificatePath
        identityAgent = hop.identityAgent
        externalKeys = hop.externalKeys
        inlineIdentity = hop.inlineIdentity
    }
}

/// Immutable identity of one ordered jump hop bound to a platform credential source.
public struct AirTTYCredentialHopBinding: Hashable, Sendable, Equatable {
    public let id: String
    public let host: String
    public let port: Int
    public let username: String
    public let credentialRef: AirTTYCredentialRef?
    public let declaration: AirTTYEndpointAuthDeclaration

    public init(hop: AirTTYConnectionHop) {
        id = hop.id
        host = hop.host
        port = hop.port
        username = hop.username
        credentialRef = hop.credentialRef
        declaration = AirTTYEndpointAuthDeclaration(hop: hop)
    }
}

/// Immutable auth identity snapshot captured from a target when a platform credential source is created.
/// Prevents a stale session or late confirmation from reading or overwriting another identity's secrets after
/// the server or jump record is edited, re-addressed, re-keyed, deleted, or the account changes.
public struct AirTTYCredentialIdentityBinding: Hashable, Sendable, Equatable {
    var superseded = false
    var actionID: UUID?
    let dynamicHostSSHPort: Int?
    let engine: AirTTYEnginePreference
    public let accountScope: String
    public let accountGeneration: UInt64
    public let serverID: String
    public let credentialRef: AirTTYCredentialRef?
    public let local: Bool
    public let host: String
    public let port: Int
    public let username: String
    public let sshConfigAlias: String?
    public let peerNodeID: String?
    public let peerService: AirTTYPeerService?
    public let declaration: AirTTYEndpointAuthDeclaration
    public let jumpHops: [AirTTYCredentialHopBinding]
    public private(set) var configurationRevision: UInt64
    public let targetAuthRevision: UInt64
    public let hopAuthRevisions: [String: UInt64]
    public private(set) var targetMutationRevision: UInt64
    public private(set) var hopMutationRevisions: [String: UInt64]
    /// Immutable persisted credential revision of the target record (iOS Keychain revision key), if any. Only the
    /// registry's controlled migration replacement derives a binding with a revision filled in (B.21 K9-9).
    public internal(set) var targetCredentialRevision: String?
    /// Immutable persisted credential revisions of each hop keyed by hop id.
    public internal(set) var hopCredentialRevisions: [String: String]

    /// Populated only on the read copy under the registry lock. Storage-only
    /// first saves do not change the issued authentication snapshot.
    public internal(set) var verifiedFields: [String: String] = [:]

    public init(
        target: AirTTYConnectionTarget,
        accountScope: String = AirTTYCredentialBindingRegistry.localAccountScope,
        accountGeneration: UInt64 = 0,
        configurationRevision: UInt64 = 0,
        targetAuthRevision: UInt64 = 0,
        hopAuthRevisions: [String: UInt64] = [:],
        targetMutationRevision: UInt64? = nil,
        hopMutationRevisions: [String: UInt64]? = nil,
        targetCredentialRevision: String? = nil,
        hopCredentialRevisions: [String: String] = [:]
    ) {
        dynamicHostSSHPort = target.dynamicHostSSHPort
        engine = target.engine
        self.accountScope = accountScope
        self.accountGeneration = accountGeneration
        serverID = target.serverID
        credentialRef = target.credentialRef
        local = target.local
        host = target.host
        port = target.port
        username = target.username
        sshConfigAlias = target.sshConfigAlias
        peerNodeID = target.peerNodeID
        peerService = target.peerService
        declaration = AirTTYEndpointAuthDeclaration(target: target)
        jumpHops = (target.jumpChain ?? []).map(AirTTYCredentialHopBinding.init(hop:))
        self.configurationRevision = configurationRevision
        self.targetAuthRevision = targetAuthRevision
        self.hopAuthRevisions = hopAuthRevisions
        self.targetMutationRevision = targetMutationRevision ?? targetAuthRevision
        self.hopMutationRevisions = hopMutationRevisions ?? hopAuthRevisions
        self.targetCredentialRevision = targetCredentialRevision
        self.hopCredentialRevisions = hopCredentialRevisions
    }

    /// Exact identity match: record ID, address, user, peer, alias, credential source, auth declaration, ordered hops.
    public func matchesTarget(_ target: AirTTYConnectionTarget) -> Bool {
        guard !superseded, target.serverID == serverID, target.engine == engine, target.dynamicHostSSHPort == dynamicHostSSHPort,
              target.local == local,
              target.host == host,
              target.port == port,
              target.username == username,
              target.sshConfigAlias == sshConfigAlias,
              target.peerNodeID == peerNodeID,
              target.peerService == peerService,
              target.credentialRef == credentialRef,
              AirTTYEndpointAuthDeclaration(target: target) == declaration else {
            return false
        }
        return (target.jumpChain ?? []).map(AirTTYCredentialHopBinding.init(hop:)) == jumpHops
    }

    /// Key identifying one immutable snapshot. The global configuration counter and non-identity mutation
    /// counters are excluded so renaming or editing an unrelated record never changes this `configVersion`.
    var snapshotKey: Self {
        var key = self
        key.configurationRevision = 0
        key.targetMutationRevision = 0
        key.hopMutationRevisions = [:]
        return key
    }
}

/// K1 `credentialRevision` values one authorization snapshot declares (B.21 K1-1/2): the target's and each
/// client-declared hop's (keyed by hop id). Canonical lowercase random UUID v4, never derived from material.
///
/// Saved records take the revision the platform registry maintains for them (stable across `connectionTarget()`
/// calls, rotated by the K1-2 change table); a temporary authorization action (QuickConnect, one-off tool, unsaved
/// draft) generates its own once. Go-resolved ProxyJump hops (`sshconfig:<alias>`) are not client declarations:
/// Swift never issues, rewrites or requires a revision for them.
public struct AirTTYSourceRevisions: Hashable, Sendable {
    public static let goResolvedHopPrefix = "sshconfig:"

    public let target: String?
    public let hops: [String: String]

    public init(target: String?, hops: [String: String]) {
        self.target = target
        self.hops = hops
    }

    /// One temporary authorization action: a fresh revision for the target and every client-declared hop not in
    /// `known` (saved hops keep their registry revision).
    public static func fresh(hopIDs: [String], known: [String: String] = [:]) -> Self {
        var hops: [String: String] = [:]
        for id in hopIDs where !isGoResolvedHop(id) {
            hops[id] = known[id] ?? generate()
        }
        return Self(target: generate(), hops: hops)
    }

    /// Random RFC 4122 version 4 (Foundation `UUID()`), canonical lowercase.
    static func generate() -> String { UUID().uuidString.lowercased() }

    public static func isGoResolvedHop(_ id: String) -> Bool { id.hasPrefix(goResolvedHopPrefix) }

    /// The target as a business request declares it. Go-resolved hops are left exactly as received.
    public func declare(_ target: AirTTYConnectionTarget) -> AirTTYConnectionTarget {
        var declared = target
        if let revision = self.target { declared.credentialRevision = revision }
        declared.jumpChain = target.jumpChain?.map { hop in
            guard !Self.isGoResolvedHop(hop.id), let revision = hops[hop.id] else { return hop }
            var hop = hop
            hop.credentialRevision = revision
            return hop
        }
        return declared
    }

    /// Go's rule (`conn.ValidateCredentialRevisions`): canonical 36-character random UUID v4 with the RFC 4122
    /// variant, case-insensitive; no braces, no whitespace.
    public static func isCanonical(_ revision: String?) -> Bool {
        guard let revision, revision.utf8.count == 36 else { return false }
        let bytes = Array(revision.lowercased().utf8)
        for (index, byte) in bytes.enumerated() {
            switch index {
            case 8, 13, 18, 23:
                guard byte == UInt8(ascii: "-") else { return false }
            case 14:
                guard byte == UInt8(ascii: "4") else { return false }
            case 19:
                guard [UInt8(ascii: "8"), UInt8(ascii: "9"), UInt8(ascii: "a"), UInt8(ascii: "b")].contains(byte) else {
                    return false
                }
            default:
                guard (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte) || (UInt8(ascii: "a")...UInt8(ascii: "f")).contains(byte) else {
                    return false
                }
            }
        }
        return true
    }

    /// Endpoints of a business request whose revision is missing or not canonical (`"target"` or a hop id).
    /// Go-resolved hops are not client declarations and are never required.
    public static func violations(in target: AirTTYConnectionTarget) -> [String] {
        var violations: [String] = []
        if !isCanonical(target.credentialRevision) { violations.append("target") }
        for hop in target.jumpChain ?? [] where !isGoResolvedHop(hop.id) && !isCanonical(hop.credentialRevision) {
            violations.append(hop.id)
        }
        return violations
    }
}

/// One immutable platform authentication snapshot shared by every business channel (terminal, SFTP, monitor,
/// forwards, exec, test, deploy-key). `configVersion` is a random UUID — never derived from passwords, PEMs,
/// passphrases or their digests — and is sent as the top-level request `configVersion`.
public struct AirTTYAuthSnapshot: Hashable, Sendable {
    public let binding: AirTTYCredentialIdentityBinding
    public let configVersion: String
    public let publishSeq: UInt64
    /// The endpoint revisions every business request of this snapshot declares (K1).
    public let revisions: AirTTYSourceRevisions

    // Ownership is not part of authentication identity. Copies retain the same lease.
    var materialLease: (any Sendable)?

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.publishSeq == rhs.publishSeq && lhs.binding == rhs.binding && lhs.configVersion == rhs.configVersion && lhs.revisions == rhs.revisions
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(binding)
        hasher.combine(configVersion)
        hasher.combine(publishSeq)
        hasher.combine(revisions)
    }

    /// `revisions == nil` makes this snapshot its own temporary authorization action (fresh revisions).
    public init(binding: AirTTYCredentialIdentityBinding, configVersion: String, revisions: AirTTYSourceRevisions? = nil, publishSeq: UInt64 = 0) {
        self.publishSeq = publishSeq
        self.binding = binding
        self.configVersion = configVersion
        self.revisions = revisions ?? .fresh(hopIDs: binding.jumpHops.map(\.id))
    }

    /// A standalone snapshot for a temporary record (quick connect, one-off tool): its own random version and
    /// revisions; saved hops passed in `hopRevisions` keep their registry revision.
    public static func standalone(for target: AirTTYConnectionTarget, hopRevisions: [String: String] = [:]) -> Self {
        let binding = AirTTYCredentialIdentityBinding(target: target)
        return Self(
            binding: binding, configVersion: UUID().uuidString.lowercased(),
            revisions: .fresh(hopIDs: binding.jumpHops.map(\.id), known: hopRevisions)
        )
    }
}

public enum AirTTYVerifiedCredentialRead<Value> {
    case verified(Value?)
    case invalidated
}

public enum AirTTYVerifiedCredentialWrite: Equatable, Sendable {
    case written
    case discarded
}

/// Inline and bookmark providers can omit disk paths. Any paths actually sent must
/// come from this record's resolved configuration, including identity profiles.
struct AirTTYConfiguredIdentityPaths: Equatable {
    let key: String?
    let files: [String]
    let certificate: String?
    let agent: String?

    init(_ configuration: SSHConnectionConfiguration) {
        func expand(_ path: String) -> String { (path as NSString).expandingTildeInPath }
        let raw = configuration.identityFile
        key = raw?.lowercased().hasPrefix("se://") == true ? raw?.lowercased() : raw.map(expand)
        files = configuration.identityFiles.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && !$0.lowercased().hasPrefix("keychain://") && !$0.lowercased().hasPrefix("se://") }
            .map(expand)
        certificate = configuration.certificatePath.map(expand)
        agent = configuration.identityAgent?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func accepts(_ declaration: AirTTYEndpointAuthDeclaration) -> Bool {
        (declaration.identityFiles == nil || declaration.identityFiles == files) &&
        (declaration.privateKeyPath == nil || declaration.privateKeyPath == key) &&
        (declaration.certificatePath == nil || declaration.certificatePath == certificate) &&
        (declaration.identityAgent == nil || declaration.identityAgent == agent)
    }
}
