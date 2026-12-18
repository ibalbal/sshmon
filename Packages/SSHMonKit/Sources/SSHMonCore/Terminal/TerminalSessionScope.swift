import Foundation
import os
import SwiftTerm

/// Credentials are captured before plugins, parser hooks or asynchronous work can run.
final class TerminalSessionScope: Sendable {
    let authority: TerminalCheckpointAuthority
    let access: AirTTYCheckpointAccess?
    let target: CheckpointTarget
    let binding: CheckpointBinding?
    let restore: CheckpointGrant?
    let connection: CheckpointConnection?
    let unreadable: CheckpointPhysicalVersion?
    let initial: AirTTYTerminalStartPermit?
    let guardState: TerminalStateGuard

    init(id: UUID, store: TerminalCheckpointStore, context: TerminalCheckpointContext?,
         guardState: TerminalStateGuard,
         intent: AirTTYTerminalOpenIntent = .new, checkpoint: TerminalCheckpoint? = nil,
         read: AirTTYCheckpointRead? = nil) {
        self.guardState = guardState
        let authority = store.authority
        self.authority = authority
        let login = context?.login
        let access = context.flatMap(authority.access)
        self.access = access
        let target: CheckpointTarget = if case .restore(let resume) = intent {
            CheckpointTarget(resume.ptySessionID)
        } else { .unspecified }
        self.target = target
        if case .explicit = target, authority.lock.withLock({ authority.slots[id] == nil }) {
            unreadable = CheckpointPhysicalVersion(store.coordinator.fileURL(for: id))
        } else { unreadable = nil }
        let connection = authority.connection(login: login, intent: intent)
        self.connection = connection
        var binding: CheckpointBinding?
        var grant: CheckpointGrant?
        if let checkpoint {
            guardState.suspendRenderAccess()
            if let access, checkpoint.sessionID == id, checkpoint.accountID == access.context.accountID,
               checkpoint.hostNodeID == access.context.hostNodeID,
               let owner = authority.bind(access, session: id,
                    hosting: checkpoint.ptySessionID == nil ? .inProcess : .localDaemon,
                    pty: checkpoint.ptySessionID, target: target, scope: nil) {
                if let read, read.authority === authority, read.value == checkpoint {
                    grant = read.restorationGrant(for: owner)
                }
                #if DEBUG
                // Internal parser fixtures may supply an in-memory snapshot without a directory read.
                if read == nil {
                    grant = authority.lock.withLock {
                        let file = authority.slots[id]?.file
                        guard file == nil || file?.identity == owner.identity else { return nil }
                        return authority.grantLocked(owner, .publish)
                    }
                }
                #endif
                if grant != nil { binding = owner }
                else { authority.discardUnpublished(owner) }
            }
        } else if let access, case .explicit(let pty) = target {
            binding = authority.bind(access, session: id, hosting: .localDaemon,
                                     pty: pty, target: target, scope: nil)
        }
        self.binding = binding
        restore = grant
        if checkpoint != nil { initial = nil }
        else if let binding { initial = authority.issueStart(binding, intent: intent) }
        else { initial = connection.flatMap(authority.issueStart) }
    }

    var isLive: Bool { connection.map(authority.isCurrent) ?? false }

    func seal() {
        guardState.revokeRenderAccess()
        if let connection {
            let stop = authority.lock.withLock { authority.attachmentStops.removeValue(forKey: connection.serial) }
            stop?()
        }
    }

    func end() {
        if let connection { authority.end(connection) }
        if let binding { authority.discardUnpublished(binding) }
        seal()
    }
}

extension TerminalCheckpointAuthority {
    func discardUnpublished(_ binding: CheckpointBinding) {
        lock.withLock {
            sessions[binding.serial] = nil
            slots[binding.identity.session]?.displayed.remove(binding.serial)
        }
    }

    func stopSaving(_ binding: CheckpointBinding) {
        lock.withLock {
            guard sessionLocked(binding)?.owner == true, let order = nextLocked() else { return }
            sessions[binding.serial]?.owner = false
            fences[binding.identity] = order
        }
    }
}

extension TerminalSessionCore {
    package var checkpointAccess: AirTTYCheckpointAccess? { scope.access }
}

final class TerminalSyntheticTrace: Sendable {
    struct Sample: Sendable {
        var before: UInt64
        var beforeGeneration: UInt64?
        var after: UInt64
        var afterGeneration: UInt64?
    }
    let value = OSAllocatedUnfairLock<Sample?>(initialState: nil)
    func begin(_ offset: UInt64, _ generation: UInt64?) {
        value.withLock {
            if $0 == nil { $0 = Sample(before: offset, beforeGeneration: generation, after: 0) }
        }
    }
    func end(_ offset: UInt64, _ generation: UInt64?) {
        value.withLock { $0?.after = offset; $0?.afterGeneration = generation }
    }
}

extension TerminalSessionCore {
    public func selectedText() async -> String? {
        guard canRead else { return nil }
        let value = await driver.selectedText()
        return canRead ? value : nil
    }

    var canRead: Bool {
        guard scope.isLive, !restoreRejected, !isForgotten else { return false }
        if case .restored = state.link { return true }
        return !isRestoring
    }

    public func search(_ query: TerminalSearchQuery?) async -> TerminalSearchSummary {
        guard canRead else { return .init(matchCount: 0, truncated: false) }
        searchGeneration &+= 1
        let generation = searchGeneration
        driver.recordSearchGeneration(generation)
        let value = await driver.search(query, generation: generation)
        return canRead ? value : .init(matchCount: 0, truncated: false)
    }

    public func screenText(range: TerminalTextRange) async -> String {
        guard canRead else { return "" }
        let value = await driver.screenText(range: range)
        return canRead ? value : ""
    }

}

extension TerminalSessionParserDriver {
    func publishRevocation() {
        inputGate.beginRestorePreparation()
        let hooks = currentHooks()
        DispatchQueue.main.async { hooks?.onRevoked?() }
    }
}
