import Foundation

public enum TerminalSessionKey: Hashable, Sendable {
    case hosted(accountID: String, hostNodeID: String, ptySessionID: String)
    case direct(sessionID: UUID)

    public func hosting(localNodeID: String) -> TerminalHosting {
        switch self {
        case .direct: return .inProcess
        case .hosted(_, let node, _):
            return node == localNodeID ? .localDaemon : .peerDaemon(nodeID: node)
        }
    }
}

public enum TerminalSessionLiveness: Sendable, Equatable {
    case live
    case ended(exitCode: Int32?)
    case unknownOffline
}

public enum TerminalSessionCallerRole: Sendable, Equatable { case owner, guest }
public enum TerminalSessionGroup: Sendable, Hashable { case active, lastScreen }

public enum TerminalSessionAction: Hashable, Sendable {
    case attach, focus, viewHistory, reconnectNew, rename
    /// Host management operation followed by local history removal.
    case terminate
    /// Close the local tab and remove history, leaving the hosted process alone.
    case forgetHistory
    case detach, closeDisplay, retryRemoval, revokeShare
}

/// Only verified nodes belong in hostLists. A guest list is scoped by the host to
/// the caller's own sessions. Absence from it is never proof of exit.
public enum TerminalHostListResult: Sendable {
    case listed(TerminalSessionCallerRole, [AirTTYPTYSessionInfo], requestedAt: ContinuousClock.Instant)
    case unreachable(TerminalSessionCallerRole)

    var role: TerminalSessionCallerRole {
        switch self {
        case .listed(let role, _, _), .unreachable(let role): role
        }
    }
}

public struct TerminalCheckpointRef: Equatable, Sendable {
    public let key: TerminalSessionKey
    /// Local file identity, independent of the PTY identity for hosted sessions.
    public let sessionID: UUID
    public let serverID: String?
    public let title: String
    public let savedAt: Date

    public init(key: TerminalSessionKey, sessionID: UUID, serverID: String?, title: String, savedAt: Date) {
        self.key = key
        self.sessionID = sessionID
        self.serverID = serverID
        self.title = title
        self.savedAt = savedAt
    }

    public init(_ checkpoint: TerminalCheckpoint) {
        let key: TerminalSessionKey
        if let pty = checkpoint.ptySessionID {
            key = .hosted(accountID: checkpoint.accountID, hostNodeID: checkpoint.hostNodeID, ptySessionID: pty)
        } else {
            key = .direct(sessionID: checkpoint.sessionID)
        }
        self.init(key: key, sessionID: checkpoint.sessionID, serverID: checkpoint.serverID,
                  title: checkpoint.title, savedAt: checkpoint.savedAt)
    }
}

public struct TerminalOpenTabRef: Equatable, Sendable {
    public let windowID: String?
    public let tabID: TerminalTabID
    public let paneID: TerminalPaneID?

    public init(windowID: String? = nil, tabID: TerminalTabID, paneID: TerminalPaneID? = nil) {
        self.windowID = windowID
        self.tabID = tabID
        self.paneID = paneID
    }
}

public struct TerminalOpenTab: Sendable {
    public enum State: Equatable, Sendable {
        case attached, history, failed, disconnected
        case exited(exitCode: Int32?)
    }

    /// Capture once at the platform's attached notification. Route and output
    /// changes can publish the same attachment again without starting a new one.
    public struct Attachment: Sendable, Equatable {
        private let identity: TerminalAttachmentIdentity
        private let instant: ContinuousClock.Instant

        @MainActor public init?(observing core: TerminalSessionCore, previous: Self?) {
            guard case .attached = core.state.link, let identity = core.currentAttachmentIdentity else { return nil }
            if let previous, previous.identity == identity {
                self = previous
            } else {
                self.identity = identity
                instant = .now
            }
        }

        @MainActor public func attachedAt(in core: TerminalSessionCore) -> ContinuousClock.Instant? {
            guard case .attached = core.state.link, identity == core.currentAttachmentIdentity else { return nil }
            return instant
        }
    }

    public let key: TerminalSessionKey
    public let ref: TerminalOpenTabRef
    public let state: State
    public let attachedAt: ContinuousClock.Instant?
    public let serverID: String?
    /// True when this open display is an ephemeral host-owner watch tab for a guest's shared PTY.
    public let isSharedGuestWatch: Bool

    public init(key: TerminalSessionKey, ref: TerminalOpenTabRef, state: State,
                attachedAt: ContinuousClock.Instant?, serverID: String? = nil,
                isSharedGuestWatch: Bool = false) {
        self.key = key
        self.ref = ref
        self.state = state
        self.attachedAt = state == .attached ? attachedAt : nil
        self.serverID = serverID
        self.isSharedGuestWatch = isSharedGuestWatch
    }
}

public struct TerminalSessionDenial: Equatable, Sendable {
    public let reason: String
    public init(reason: String) { self.reason = reason }
}

public struct TerminalRemovalFailure: Equatable, Sendable {
    public let hostExitConfirmed: Bool
    public init(hostExitConfirmed: Bool) { self.hostExitConfirmed = hostExitConfirmed }
}

public struct TerminalSessionRow: Identifiable, Sendable, Equatable {
    public let id: TerminalSessionKey
    public let callerRole: TerminalSessionCallerRole
    public let hostInfo: AirTTYPTYSessionInfo?
    public let serverID: String?
    public let checkpoint: TerminalCheckpointRef?
    public let openTab: TerminalOpenTabRef?
    public let liveness: TerminalSessionLiveness
    public let lastDenial: TerminalSessionDenial?
    public let removalFailure: TerminalRemovalFailure?
    public let actions: Set<TerminalSessionAction>
}

/// The platform supplies a single account snapshot, including account-scoped direct UUIDs.
public struct TerminalSessionDirectoryInput: Sendable {
    public let accountID: String
    public let localNodeID: String
    public let hostLists: [String: TerminalHostListResult]
    public let denials: [TerminalSessionKey: TerminalSessionDenial]
    public let openTabs: [TerminalOpenTab]
    public let checkpoints: [TerminalCheckpointRef]
    public let pendingRemovals: [TerminalSessionKey: TerminalRemovalFailure]

    public init(accountID: String, localNodeID: String, hostLists: [String: TerminalHostListResult],
                denials: [TerminalSessionKey: TerminalSessionDenial], openTabs: [TerminalOpenTab],
                checkpoints: [TerminalCheckpointRef], pendingRemovals: [TerminalSessionKey: TerminalRemovalFailure]) {
        self.accountID = accountID
        self.localNodeID = localNodeID
        self.hostLists = hostLists
        self.denials = denials
        self.openTabs = openTabs
        self.checkpoints = checkpoints
        self.pendingRemovals = pendingRemovals
    }
}
