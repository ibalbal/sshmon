import Foundation

enum CheckpointTarget: Equatable, Sendable {
    case unspecified, invalid, explicit(String)

    init(_ value: String?) {
        guard let value else { self = .unspecified; return }
        self = value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? .invalid : .explicit(value)
    }
}

struct CheckpointIdentity: Hashable, Sendable {
    enum Host: Hashable, Sendable {
        case managed(String)
        case inProcess
    }

    let account: String
    let session: UUID
    let node: String
    let host: Host

    init?(context: TerminalCheckpointContext, session: UUID, hosting: TerminalHosting,
          pty: String?, target: CheckpointTarget) {
        guard context.canRestoreExistingCheckpoint else { return nil }
        self.init(account: context.accountID, node: context.hostNodeID, session: session,
                  hosting: hosting, pty: pty, target: target)
    }

    init?(account: String, node: String, session: UUID, hosting: TerminalHosting,
          pty: String?, target: CheckpointTarget) {
        guard !account.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !node.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, target != .invalid else { return nil }
        self.account = account
        self.node = node
        self.session = session
        switch hosting {
        case .unknown: return nil
        case .inProcess:
            guard pty == nil, target == .unspecified else { return nil }
            host = .inProcess
        case .peerDaemon, .localDaemon:
            if case .peerDaemon(let peer) = hosting, peer != node { return nil }
            guard case let .explicit(id) = CheckpointTarget(pty),
                  target == .unspecified || target == .explicit(id) else { return nil }
            host = .managed(id)
        }
    }

    func matches(_ intent: AirTTYTerminalOpenIntent) -> Bool {
        switch (host, intent) {
        case (.managed(let id), .restore(let resume)): id == resume.ptySessionID
        case (.inProcess, .new): true
        default: false
        }
    }
}

/// The directory transaction supplies a unique committed file version, including for identical bytes.
struct CheckpointFile: Equatable, Sendable {
    let identity: CheckpointIdentity
    let version: UUID
}

public struct CheckpointLogin: Equatable, Sendable {
    let issuer: UUID
    let account: String
    let epoch: UInt64
}

public struct AirTTYCheckpointAccess: Sendable {
    var login: CheckpointLogin { context.login }
    let context: TerminalCheckpointContext
}

struct CheckpointBinding: Equatable, Sendable {
    let login: CheckpointLogin
    let identity: CheckpointIdentity
    let serial: UInt64
}

enum CheckpointOperation: Sendable, Equatable {
    case save, remove, forget, corrupt(AirTTYTerminalOpenIntent), publish, display
    case start(AirTTYTerminalOpenIntent)
}

/// Mutated only under the issuing authority's lock. Copies of a permit share consumption.
final class CheckpointGrant: @unchecked Sendable {
    let binding: CheckpointBinding
    let fence: UInt64
    let slot: UInt64
    let expected: CheckpointFile?
    let operation: CheckpointOperation
    let order: UInt64
    var consumed = false

    init(_ binding: CheckpointBinding, fence: UInt64, slot: UInt64, expected: CheckpointFile?,
         operation: CheckpointOperation, order: UInt64) {
        self.binding = binding
        self.fence = fence
        self.slot = slot
        self.expected = expected
        self.operation = operation
        self.order = order
    }
}

public struct AirTTYCheckpointSavePermit: Sendable {
    let grant: CheckpointGrant
}

public struct AirTTYCheckpointRemovalPermit: Sendable {
    let grant: CheckpointGrant
    let request: CheckpointRemovalRequest
}

struct CheckpointRemovalRequest: Equatable, Sendable {
    let binding: CheckpointBinding
    let operation: CheckpointOperation
    let original: CheckpointFile?
    let slot: UInt64
    let unreadable: CheckpointPhysicalVersion?
    let exitCode: Int32?
    let serial: UInt64

    var failure: TerminalForgetOutcome { .removalFailed(hostExitConfirmed: exitCode != nil) }
}

enum CheckpointForgetDecision {
    case attempt(AirTTYCheckpointRemovalPermit)
    case finished(TerminalForgetOutcome)
}

struct CheckpointEviction: Sendable {
    let issuer: UUID
    let file: CheckpointFile
    let slot: UInt64
    let fence: UInt64
    let order: UInt64
}

struct CheckpointCleanup: Sendable, Equatable {
    let login: CheckpointLogin
    let order: UInt64
}

/// Connection-only bindings carry no archive rights, even when tied to a verified login.
struct CheckpointConnection: Sendable, Equatable {
    let issuer: UUID
    let login: CheckpointLogin?
    let serial: UInt64
    let intent: AirTTYTerminalOpenIntent
}

public struct AirTTYTerminalStartPermit: Sendable {
    enum Source: Sendable {
        case archive(CheckpointGrant)
        case connection(CheckpointConnection, order: UInt64)
    }

    let authority: TerminalCheckpointAuthority
    let source: Source
    var lifetime: CheckpointConnection?

    func whileLive(_ install: () -> Void = {}) -> Bool {
        authority.lock.withLock {
            if let lifetime, authority.connections[lifetime.serial]?.binding != lifetime { return false }
            switch source {
            case .connection(let connection, _):
                guard authority.connections[connection.serial]?.binding == connection else { return false }
            case .archive(let grant):
                guard authority.liveLocked(grant.binding.login) else { return false }
            }
            guard !authority.exhausted else { return false }
            install()
            return true
        }
    }

    static func standalone(_ intent: AirTTYTerminalOpenIntent) -> Self? {
        let authority = TerminalCheckpointAuthority.standalone()
        return authority.connection(login: nil, intent: intent).flatMap(authority.issueStart)
    }

    package func commit(_ intent: AirTTYTerminalOpenIntent, enterOpening: () -> Void) -> AirTTYTerminalStartResult {
        authority.commitStart(self, intent: intent, enterOpening: enterOpening)
    }
}

public enum AirTTYTerminalStartResult: Sendable, Equatable {
    case started, alreadyStarted, revoked
}

extension TerminalCheckpointAuthority {
    /// Server ownership comes from the verified binding, never from caller-supplied bytes.
    func permitsSave(_ permit: AirTTYCheckpointSavePermit, serverID: String?) -> Bool {
        lock.withLock {
            let grant = permit.grant
            return grant.operation == .save && validLocked(grant)
                && sessions[grant.binding.serial]?.context.serverID == serverID
        }
    }

    /// End the bindings themselves, including those that have not saved for the first time.
    /// Existing grants, dirty periods and future requests all depend on sessionLocked.
    func revokeWrites(for login: CheckpointLogin, serverID: String) throws {
        try lock.withLock {
            guard liveLocked(login), let order = nextLocked() else { throw TerminalCheckpointStoreError.staleWrite }
            for session in sessions.values where session.binding.login == login && session.context.serverID == serverID {
                endLocked(session.binding, at: order)
            }
        }
    }
}
