import Foundation

/// All prototype scenes required for ACC-00-H (covering all 6 required surfaces
/// plus critical security sub-states: own vs guest confirmation, offline vs impactChanged removal).
enum RemoteAccessPrototypeScene: String, CaseIterable, Sendable {
    case confirmationOwn = "confirmation-own"
    case confirmationGuest = "confirmation-guest"
    case interactionUnavailable = "interaction-unavailable"
    case shareRevocation = "share-revocation"
    case deviceRemoval = "device-removal"
    case deviceRemovalChanged = "device-removal-changed"
    case metricsOnboarding = "metrics-onboarding"
    case menuBarRoster = "menubar-roster"

    /// Canonical mapping of which §4.4 frozen privacy disclosures each scene renders on BOTH macOS and iPhone.
    var displayedPrivacyDisclosures: [RemoteAccessPrivacyDisclosureID] {
        switch self {
        case .confirmationOwn:
            [.fullOSShell]
        case .confirmationGuest:
            [.fullOSShell, .relayAddressHiding]
        case .interactionUnavailable:
            []
        case .shareRevocation:
            [.relayAddressHiding, .serverSourceIP, .irreversibleExecutionAndHostTrust]
        case .deviceRemoval, .deviceRemovalChanged:
            [.persistentDeviceLinkability, .irreversibleExecutionAndHostTrust]
        case .metricsOnboarding:
            []
        case .menuBarRoster:
            [.relayAddressHiding]
        }
    }
}

/// The 5 frozen privacy boundary disclosures from `ACC-00-interface.md §4.4`.
enum RemoteAccessPrivacyDisclosureID: Int, CaseIterable, Identifiable, Sendable {
    case relayAddressHiding = 1
    case serverSourceIP = 2
    case persistentDeviceLinkability = 3
    case fullOSShell = 4
    case irreversibleExecutionAndHostTrust = 5

    var id: Int { rawValue }
}

/// Wire capability IDs frozen in `ACC-00-interface.md §2.2`.
enum RemoteAccessPrototypeCapability: String, CaseIterable, Identifiable, Sendable {
    case metricsLive = "metrics.live"
    case terminalObserve = "terminal.observe"
    case terminalOperate = "terminal.operate"
    case terminalManage = "terminal.manage"
    case filesSFTP = "files.sftp"
    case hostSSH = "host.ssh"
    case portForward = "port.forward"
    case lanAccess = "lan.access"
    case agentApprove = "agent.approve"

    var id: String { rawValue }

    var symbolName: String {
        switch self {
        case .metricsLive: "gauge.with.dots.needle.33percent"
        case .terminalObserve: "eye"
        case .terminalOperate: "terminal"
        case .terminalManage: "rectangle.stack"
        case .filesSFTP: "folder"
        case .hostSSH: "network"
        case .portForward: "arrow.left.arrow.right"
        case .lanAccess: "point.3.connected.trianglepath.dotted"
        case .agentApprove: "checkmark.shield"
        }
    }
}

enum RemoteAccessPrincipalRole: Equatable, Sendable {
    case ownAccount
    case externalGuest
}

struct RemoteAccessLANRule: Equatable, Sendable {
    let cidr: String
    let ports: [Int]
    let excludesHostInterfaces: Bool
}

struct RemoteAccessSessionTarget: Equatable, Sendable {
    let sessionID: String
    let shellGeneration: Int
    let shellName: String
}

enum RemoteAccessResourceScope: Equatable, Sendable {
    case singleSession(RemoteAccessSessionTarget)
    case hostAccess(
        session: RemoteAccessSessionTarget?,
        forwardedPorts: [Int],
        lanRules: [RemoteAccessLANRule]
    )

    var isSingleSession: Bool {
        if case .singleSession = self { return true }
        return false
    }
}

/// Work ownership table from `ACC-00-interface.md §2.1 & D7/D8/D9`.
enum RemoteAccessWorkOwnership: Equatable, Sendable {
    case localHostExisting
    case ownDeviceRemoteCreated
    case guestCreatedHostedShell

    var terminatesOnDisconnect: Bool {
        self == .guestCreatedHostedShell
    }
}

/// Deterministic reference epoch (`2026-12-26T10:00:00Z`) for reproducible snapshots and tests.
enum RemoteAccessPrototypeClock {
    static let referenceNow = Date(timeIntervalSince1970: 1_798_279_200)
}

/// Structured request item backing Surface 1 (`ACC-00-interface.md §2.7`).
struct RemoteAccessConfirmationRequest: Identifiable, Equatable, Sendable {
    let requestID: String
    let authoritativePrincipalName: String
    let principalRole: RemoteAccessPrincipalRole
    let authoritativeAccountHandle: String
    let peerNodeIDShort: String
    let displayHintDeviceName: String
    let isOwnApprovedDevice: Bool
    let isCrossAccountRelayOnly: Bool
    let requireConfirmEachTime: Bool
    let capabilities: [RemoteAccessPrototypeCapability]
    let resourceScope: RemoteAccessResourceScope
    let workOwnership: RemoteAccessWorkOwnership
    let createdAt: Date
    let deadline: Date
    let localOSUser: String

    var id: String { requestID }

    var allowsAlwaysAllow: Bool { isOwnApprovedDevice && !requireConfirmEachTime }
    var requiresFullShellDisclosure: Bool { capabilities.contains(.terminalOperate) }

    /// Derived privacy disclosures required by this request across both Mac host and iPhone client.
    var requiredPrivacyDisclosures: [RemoteAccessPrivacyDisclosureID] {
        var result: [RemoteAccessPrivacyDisclosureID] = []
        if requiresFullShellDisclosure { result.append(.fullOSShell) }
        if isCrossAccountRelayOnly { result.append(.relayAddressHiding) }
        return result
    }

    func remainingSeconds(at now: Date) -> Int {
        max(0, Int(ceil(deadline.timeIntervalSince(now))))
    }

    func isExpired(at now: Date) -> Bool {
        now >= deadline
    }

    func countdownFraction(at now: Date) -> Double {
        let total = max(1.0, deadline.timeIntervalSince(createdAt))
        let remaining = max(0.0, deadline.timeIntervalSince(now))
        return min(1.0, max(0.0, remaining / total))
    }

    static func ownDevice(createdAtAnchor: Date = RemoteAccessPrototypeClock.referenceNow) -> Self {
        let created = createdAtAnchor.addingTimeInterval(-18) // 42s remaining at referenceNow
        return Self(
            requestID: "ar-550e8400-e29b-41d4-a716-446655440001",
            authoritativePrincipalName: "Lin Yuan",
            principalRole: .ownAccount,
            authoritativeAccountHandle: "lin@airtty.example",
            peerNodeIDShort: "nd-2233…eeff",
            displayHintDeviceName: "iPhone 17 Pro",
            isOwnApprovedDevice: true,
            isCrossAccountRelayOnly: false,
            requireConfirmEachTime: false,
            capabilities: [.terminalOperate, .portForward, .lanAccess],
            resourceScope: .hostAccess(
                session: RemoteAccessSessionTarget(sessionID: "mpty-ep7-4b1c", shellGeneration: 3, shellName: "zsh"),
                forwardedPorts: [5432, 8080],
                lanRules: [RemoteAccessLANRule(cidr: "10.20.0.0/24", ports: [443], excludesHostInterfaces: true)]
            ),
            workOwnership: .localHostExisting,
            createdAt: created,
            deadline: created.addingTimeInterval(60),
            localOSUser: "y"
        )
    }

    static func guestSingleSession(createdAtAnchor: Date = RemoteAccessPrototypeClock.referenceNow) -> Self {
        let created = createdAtAnchor.addingTimeInterval(-11) // 49s remaining at referenceNow
        return Self(
            requestID: "ar-550e8400-e29b-41d4-a716-446655440009",
            authoritativePrincipalName: "Chen Ming",
            principalRole: .externalGuest,
            authoritativeAccountHandle: "chen@partner.example",
            peerNodeIDShort: "nd-1122…eeff",
            displayHintDeviceName: "Chen's MacBook Air",
            isOwnApprovedDevice: false,
            isCrossAccountRelayOnly: true,
            requireConfirmEachTime: true,
            capabilities: [.terminalOperate],
            resourceScope: .singleSession(
                RemoteAccessSessionTarget(sessionID: "mpty-ep7-4b1c", shellGeneration: 3, shellName: "zsh")
            ),
            workOwnership: .localHostExisting,
            createdAt: created,
            deadline: created.addingTimeInterval(60),
            localOSUser: "y"
        )
    }

    static func queuedSecondary(createdAtAnchor: Date = RemoteAccessPrototypeClock.referenceNow) -> Self {
        let created = createdAtAnchor.addingTimeInterval(-5)
        return Self(
            requestID: "ar-550e8400-e29b-41d4-a716-446655440012",
            authoritativePrincipalName: "Lin Yuan",
            principalRole: .ownAccount,
            authoritativeAccountHandle: "lin@airtty.example",
            peerNodeIDShort: "nd-3344…ccdd",
            displayHintDeviceName: "iPad Pro",
            isOwnApprovedDevice: true,
            isCrossAccountRelayOnly: false,
            requireConfirmEachTime: false,
            capabilities: [.filesSFTP],
            resourceScope: .hostAccess(session: nil, forwardedPorts: [], lanRules: []),
            workOwnership: .localHostExisting,
            createdAt: created,
            deadline: created.addingTimeInterval(60),
            localOSUser: "y"
        )
    }
}

/// Devices list item backing Surface 2's real "Back to Devices" destination.
struct RemoteAccessDeviceRosterEntry: Identifiable, Equatable, Sendable {
    enum Availability: Equatable, Sendable {
        case lockedAskRequired
        case readyAlwaysAllow
        case readyLanDirect(rttMs: Int)
    }

    let id: String
    let name: String
    let availability: Availability

    static let previewDevices: [Self] = [
        Self(id: "nd-studio-mac", name: "Studio MacBook Pro", availability: .lockedAskRequired),
        Self(id: "nd-lab-mini", name: "Mac mini Lab", availability: .readyAlwaysAllow),
        Self(id: "nd-build-box", name: "Build Server", availability: .readyLanDirect(rttMs: 6)),
    ]
}

/// Orthogonal revocation dimensions (`ACC-00-interface.md §2.8 #1, #4`).
enum RemoteAccessRevocationScope: Equatable, Sendable {
    case singleRecipient
    case wholeShare

    var canOwnerReinstate: Bool { self == .singleRecipient }
}

enum RemoteAccessRevocationReceipt: Equatable, Sendable {
    case submittedAwaitingDevice(leaseExpiresAt: Date)
    case confirmedDisconnected(confirmedAt: String, closedAccessCount: Int, terminatedGuestShellCount: Int)

    func leaseRemainingSeconds(at now: Date) -> Int? {
        guard case .submittedAwaitingDevice(let expiresAt) = self else { return nil }
        return max(0, Int(ceil(expiresAt.timeIntervalSince(now))))
    }

    func isLeaseElapsedWithoutReceipt(at now: Date) -> Bool {
        guard case .submittedAwaitingDevice(let expiresAt) = self else { return false }
        return now >= expiresAt
    }
}

struct RemoteAccessShareRevocationItem: Identifiable, Equatable, Sendable {
    enum ShareKind: Equatable, Sendable { case singleSession, hostWide }

    let id: String
    let shareKind: ShareKind
    let shareCodeName: String
    let granteePrincipalName: String
    let granteeHandle: String
    let capabilities: [RemoteAccessPrototypeCapability]
    let crossAccountRelayOnly: Bool
    let scope: RemoteAccessRevocationScope
    let receipt: RemoteAccessRevocationReceipt

    /// Built with immutable `leaseExpiresAt` anchored to `anchorNow` (never reconstructed as clock ticks).
    static func previewItems(anchorNow: Date = RemoteAccessPrototypeClock.referenceNow) -> [Self] {
        [
            Self(
                id: "sh-550e8400-0077",
                shareKind: .singleSession,
                shareCodeName: "frontend-debug",
                granteePrincipalName: "Chen Ming",
                granteeHandle: "chen@partner.example",
                capabilities: [.terminalObserve],
                crossAccountRelayOnly: true,
                scope: .singleRecipient,
                receipt: .submittedAwaitingDevice(leaseExpiresAt: anchorNow.addingTimeInterval(86))
            ),
            Self(
                id: "sh-550e8400-0088",
                shareKind: .hostWide,
                shareCodeName: "build-runner",
                granteePrincipalName: "Zhou Qing",
                granteeHandle: "zhou@partner.example",
                capabilities: [.terminalManage, .terminalOperate, .filesSFTP],
                crossAccountRelayOnly: true,
                scope: .wholeShare,
                receipt: .confirmedDisconnected(confirmedAt: "10:14:22", closedAccessCount: 1, terminatedGuestShellCount: 1)
            ),
        ]
    }
}

struct RemoteAccessInvalidatedShare: Identifiable, Equatable, Sendable {
    enum ScopeKind: Equatable, Sendable { case singleSession, hostWide }
    let id: String
    let name: String
    let scopeKind: ScopeKind
    let recipientCount: Int
}

struct RemoteAccessAffectedSession: Identifiable, Equatable, Sendable {
    enum Kind: Equatable, Sendable { case remotePTYAttach, sftp }
    let id: String
    let kind: Kind
    let detail: String
    let isNewlyAdded: Bool
}

/// Structured retained-local-work note carried on `RemoteAccessRemovalPlanTarget` and formatted in view.
enum RemoteAccessRetainedLocalWorkNote: Equatable, Sendable {
    case standardLocalWorkPreserved
    case localSessionsExplicitlyPreserved(localSessionCount: Int)
}

/// Immutable removal plan target mirroring `NetdRestartConfirmationTarget` (`ACC-00-interface.md §2.8 #5`).
struct RemoteAccessRemovalPlanTarget: Equatable, Sendable {
    let planVersion: String
    let nodeID: String
    let deviceName: String
    let publicKeyFingerprint: String
    let invalidatedShares: [RemoteAccessInvalidatedShare]
    let activeRecipientCount: Int
    let activeAccessCount: Int
    let affectedActiveSessions: [RemoteAccessAffectedSession]
    let retainedLocalWorkNote: RemoteAccessRetainedLocalWorkNote
    let unknownRealtimeFlag: Bool

    func canConfirmRemoval(acknowledgedUnknown: Bool, impactChanged: Bool) -> Bool {
        if impactChanged { return false }
        if unknownRealtimeFlag && !acknowledgedUnknown { return false }
        return true
    }

    static func initialOffline() -> Self {
        Self(
            planVersion: "pv-9f4e2a8c",
            nodeID: "nd-8f91a2b3c4d5e6f708192a3b4c5d6e7f",
            deviceName: "Studio MacBook Pro",
            publicKeyFingerprint: "sha256:fedcba9876543210fedcba9876543210fedcba9876543210fedcba9876543210",
            invalidatedShares: [
                RemoteAccessInvalidatedShare(id: "sh-1", name: "frontend-debug", scopeKind: .singleSession, recipientCount: 2),
                RemoteAccessInvalidatedShare(id: "sh-2", name: "build-metrics", scopeKind: .hostWide, recipientCount: 1),
            ],
            activeRecipientCount: 3,
            activeAccessCount: 1,
            affectedActiveSessions: [
                RemoteAccessAffectedSession(id: "mpty-ep7-4b1c", kind: .remotePTYAttach, detail: "zsh", isNewlyAdded: false),
                RemoteAccessAffectedSession(id: "sftp-01", kind: .sftp, detail: "/srv/deploy", isNewlyAdded: false),
            ],
            retainedLocalWorkNote: .standardLocalWorkPreserved,
            unknownRealtimeFlag: true
        )
    }

    static func refreshedAfterImpactChange() -> Self {
        Self(
            planVersion: "pv-a1c309b1",
            nodeID: "nd-8f91a2b3c4d5e6f708192a3b4c5d6e7f",
            deviceName: "Studio MacBook Pro",
            publicKeyFingerprint: "sha256:fedcba9876543210fedcba9876543210fedcba9876543210fedcba9876543210",
            invalidatedShares: [
                RemoteAccessInvalidatedShare(id: "sh-1", name: "frontend-debug", scopeKind: .singleSession, recipientCount: 2),
                RemoteAccessInvalidatedShare(id: "sh-2", name: "build-metrics", scopeKind: .hostWide, recipientCount: 1),
            ],
            activeRecipientCount: 3,
            activeAccessCount: 2,
            affectedActiveSessions: [
                RemoteAccessAffectedSession(id: "mpty-ep7-4b1c", kind: .remotePTYAttach, detail: "zsh", isNewlyAdded: false),
                RemoteAccessAffectedSession(id: "mpty-ep7-9d04", kind: .remotePTYAttach, detail: "ssh prod-db", isNewlyAdded: true),
                RemoteAccessAffectedSession(id: "sftp-01", kind: .sftp, detail: "/srv/deploy", isNewlyAdded: false),
            ],
            retainedLocalWorkNote: .localSessionsExplicitlyPreserved(localSessionCount: 2),
            unknownRealtimeFlag: false
        )
    }
}

/// Active remote access entry backing Surface 6 (Menu-Bar Roster).
struct RemoteAccessActiveEntry: Identifiable, Equatable, Sendable {
    enum TransportMethod: Equatable, Sendable {
        case lanDirect(rttMs: Int)
        case relayOnlyCrossAccount
    }

    let id: String
    let principalName: String
    let principalRole: RemoteAccessPrincipalRole
    let deviceName: String
    let method: TransportMethod
    let capabilities: [RemoteAccessPrototypeCapability]
    let resourceScope: RemoteAccessResourceScope
    let workOwnership: RemoteAccessWorkOwnership
    let connectedAt: Date

    func elapsedText(at now: Date) -> String {
        let total = max(0, Int(now.timeIntervalSince(connectedAt)))
        return String(format: "%02d:%02d", total / 60, total % 60)
    }

    static func previewRoster(anchorNow: Date = RemoteAccessPrototypeClock.referenceNow) -> [Self] {
        [
            Self(
                id: "ax-3e8a001122334455",
                principalName: "Lin Yuan",
                principalRole: .ownAccount,
                deviceName: "iPhone 17 Pro",
                method: .lanDirect(rttMs: 4),
                capabilities: [.terminalOperate, .metricsLive],
                resourceScope: .hostAccess(session: nil, forwardedPorts: [], lanRules: []),
                workOwnership: .localHostExisting,
                connectedAt: anchorNow.addingTimeInterval(-(14 * 60 + 28))
            ),
            Self(
                id: "ax-7c1d998877665544",
                principalName: "Chen Ming",
                principalRole: .externalGuest,
                deviceName: "Chen's MacBook Air",
                method: .relayOnlyCrossAccount,
                capabilities: [.terminalObserve],
                resourceScope: .singleSession(
                    RemoteAccessSessionTarget(sessionID: "mpty-ep7-4b1c", shellGeneration: 3, shellName: "zsh")
                ),
                workOwnership: .localHostExisting,
                connectedAt: anchorNow.addingTimeInterval(-(3 * 60 + 12))
            ),
        ]
    }
}

/// Structured audit-log & local-policy entries backing real Surface 6 drawers.
struct RemoteAccessAuditLogEntry: Identifiable, Equatable, Sendable {
    enum Outcome: Equatable, Sendable { case allowedOnce, denied, disconnected }
    let id: String
    let timestamp: String
    let principalName: String
    let capability: RemoteAccessPrototypeCapability
    let outcome: Outcome

    static let previewEntries: [Self] = [
        Self(id: "log-1", timestamp: "10:15:02", principalName: "Chen Ming", capability: .terminalObserve, outcome: .allowedOnce),
        Self(id: "log-2", timestamp: "10:03:32", principalName: "Lin Yuan", capability: .terminalOperate, outcome: .allowedOnce),
        Self(id: "log-3", timestamp: "09:41:18", principalName: "Zhou Qing", capability: .filesSFTP, outcome: .disconnected),
    ]
}

struct RemoteAccessLocalPolicyEntry: Identifiable, Equatable, Sendable {
    enum Tier: Equatable, Sendable { case allow, ask, deny }
    let id: RemoteAccessPrototypeCapability
    let tier: Tier

    static let previewPolicies: [Self] = [
        Self(id: .metricsLive, tier: .allow),
        Self(id: .terminalOperate, tier: .ask),
        Self(id: .filesSFTP, tier: .ask),
        Self(id: .hostSSH, tier: .deny),
        Self(id: .lanAccess, tier: .deny),
    ]
}
