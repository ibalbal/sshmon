import Foundation

// MARK: - Checkpoint Context & Persistence Policy (P2-00 §6.2, §13.9.1)

/// Verified account/host ownership context and persistence policy supplied by the platform layer.
public struct TerminalCheckpointContext: Sendable, Equatable {
    let login: CheckpointLogin
    public var accountID: String { login.account }
    public let hostNodeID: String
    public let serverID: String?
    public let policy: Policy

    public enum Policy: Sendable, Equatable {
        case persist
        case doNotPersist(Reason)

        public enum Reason: Sendable, Equatable {
            case unverifiedAccount
            case guestOfShare
            case sensitive
        }
    }

    public init(login: CheckpointLogin, hostNodeID: String, serverID: String? = nil, policy: Policy) {
        self.login = login
        self.hostNodeID = hostNodeID
        self.serverID = serverID
        self.policy = policy
    }

    var hasVerifiedIdentity: Bool {
        !accountID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !hostNodeID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && policy != .doNotPersist(.unverifiedAccount)
    }

    var canRestoreExistingCheckpoint: Bool {
        hasVerifiedIdentity && policy != .doNotPersist(.guestOfShare)
    }

    var allowsPersistence: Bool {
        hasVerifiedIdentity && policy == .persist
    }
}

// MARK: - Persistent Save Status (P2-00 §13.8.1, User Ruling A)

public enum TerminalCheckpointEligibility: Sendable, Equatable {
    case pending
    case enabled
    case disabled
}

public enum TerminalCheckpointFailure: Sendable, Equatable {
    case encoding
    case capacityExceeded
    case io
}

public struct TerminalCheckpointStatus: Sendable, Equatable {
    public let eligibility: TerminalCheckpointEligibility
    public let lastSavedAt: Date?
    public let failure: TerminalCheckpointFailure?

    public init(
        eligibility: TerminalCheckpointEligibility = .pending,
        lastSavedAt: Date? = nil,
        failure: TerminalCheckpointFailure? = nil
    ) {
        self.eligibility = eligibility
        self.lastSavedAt = lastSavedAt
        self.failure = failure
    }
}

// MARK: - Forget Mode & Outcome (P2-00 §13.8.2, User Ruling D, P2-0506-confirm-target)

public enum TerminalForgetMode: Sendable, Equatable {
    case historyOnly
    case terminating(expecting: TerminalAttachmentIdentity)
}

public enum TerminalForgetOutcome: Sendable, Equatable {
    case forgotten
    case denied(reason: String)
    case terminationUnconfirmed(error: AirTTYConnError?)
    case removalFailed(hostExitConfirmed: Bool)
    case targetChanged
}

// MARK: - Hosting & Cold Restoration Mode (P2-00 §13.9, User Ruling B)

public enum TerminalHosting: Sendable, Equatable {
    case localDaemon
    case peerDaemon(nodeID: String)
    case inProcess
    case unknown
}

public protocol TerminalHostingResolver: Sendable {
    func hosting(for attachment: AirTTYTerminalAttachedInfo) -> TerminalHosting
}

public enum TerminalRestorationMode: Sendable, Equatable {
    case automatic
    case deferredAttach
    case historyOnly
}

// MARK: - Store Errors (P2-00 §6.2, §9.1)

public enum TerminalCheckpointStoreError: Error, Sendable, Equatable {
    case capacityExceeded
    case staleWrite
    case invalidCheckpoint
}

// MARK: - Internal Coordination Contracts (Store <-> Driver <-> Core)

struct TerminalCheckpointControllerSnapshot: Sendable, Equatable {
    let isEligible: Bool
    let hasAttachedOnce: Bool
    let bindingSerial: UInt64
    let isForgotten: Bool
    let isHistoryOnly: Bool
    let isShutdown: Bool
    let accountValid: Bool
}

enum TerminalCheckpointCommitOutcome: Sendable, Equatable {
    case committed(savedAt: Date)
    case stale
    case failed(TerminalCheckpointFailure)
}

enum TerminalRestoreExecutionResult: Sendable {
    case restored(
        savedAt: Date,
        ptySessionID: String?,
        streamOffset: UInt64,
        shellGeneration: UInt64?,
        isHistoryOnly: Bool
    )
    case corruptState
    case cancelled
}
