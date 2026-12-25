import Foundation
import os
import SwiftTerm

/// Coordinates checkpoint write-eligibility (§4.1, §13.9.1), account lifecycle binding (B2),
/// unified coordinator serialization (B3), persistent save status settlement (§13.8.1, B6),
/// and permanent revocation (B7).
/// Periodic timers, inter-slice capture, and explicit/detach save orchestration live in
/// `TerminalSessionCheckpointScheduler.swift`.
final class TerminalSessionCheckpointController: @unchecked Sendable {
    static let quietDelay: Duration = .seconds(2)
    static let continuousDelay: Duration = .seconds(30)

    struct CaptureInputs: Sendable {
        let title: String
        let workingDirectory: String?
        let size: TerminalSize
        let parsedOffset: UInt64
        let parsedShellGeneration: UInt64?
        let resetParserOnRestore: Bool
        let controlLease: String?
    }

    let sessionID: UUID
    let controllerID = UUID()
    let parserQueue: DispatchQueue
    let queueKey: DispatchSpecificKey<Void>
    let stateGuard: TerminalStateGuard
    let checkpoints: TerminalCheckpointStore
    let checkpointing: TerminalCheckpointContext?
    let scope: TerminalSessionScope
    let hostingResolver: any TerminalHostingResolver
    let scheduler: any TerminalSessionScheduling
    let dateProvider: @Sendable () -> Date
    let serializeStateOverride: (@Sendable () throws -> Data)?
    private let startsInHistoryOnly: Bool

    // Leaf lock guarding ONLY the active timer token (never nested with `coordinator.lock`).
    let timerLock = OSAllocatedUnfairLock<(any TerminalSessionTimerToken)?>(initialState: nil)
    let afterCommitBeforeSettleLock = OSAllocatedUnfairLock<(@Sendable () async -> Void)?>(initialState: nil)

    // Strictly confined to `parserQueue`.
    var currentEligibility: TerminalCheckpointEligibility
    var lastSavedAt: Date?
    var lastFailure: TerminalCheckpointFailure?
    private var lastCommittedSaveOrder: UInt64 = 0
    private var lastAttemptSaveOrder: UInt64 = 0
    /// Lease in the newest checkpoint this controller has committed. Parser queue only.
    var committedControlLease: String?
    /// Lease captured for a save, keyed by permit order, so overlapping saves settle out of order. Parser queue only.
    var capturedLeaseByOrder: [UInt64: CapturedControlLease] = [:]

    /// Lease represented by the newest already-captured save in flight, or `committedControlLease` when idle.
    /// Keeps `dirtySequence` aligned with control-lease changes so an explicit/end save cannot coalesce onto a stale capture.
    var latestCapturedOrCommittedControlLease: String? {
        for batch in saves.active.reversed() {
            if checkpoints.authority.isCurrent(batch.permit),
               let captured = capturedLeaseByOrder[batch.permit.grant.order] {
                return captured.value
            }
        }
        return committedControlLease
    }

    let saves = CheckpointSaveQueue()
    var lastCapturedDirtySequence: UInt64 = 0
    var firstDirtyAt: ContinuousClock.Instant?
    var lastDirtyAt: ContinuousClock.Instant?
    var scheduledTimerTarget: ContinuousClock.Instant?
    var dirtyPeriod: TerminalCheckpointAuthority.DirtyPeriod?
    var periodicDue = false
    var onPeriodicCapture: (@Sendable () -> Void)?

    init(
        sessionID: UUID,
        parserQueue: DispatchQueue,
        queueKey: DispatchSpecificKey<Void>,
        stateGuard: TerminalStateGuard,
        checkpoints: TerminalCheckpointStore,
        checkpointing: TerminalCheckpointContext?,
        scope: TerminalSessionScope,
        hostingResolver: any TerminalHostingResolver,
        restorationMode: TerminalRestorationMode,
        scheduler: any TerminalSessionScheduling,
        dateProvider: @escaping @Sendable () -> Date,
        serializeStateOverride: (@Sendable () throws -> Data)?
    ) {
        self.sessionID = sessionID
        self.parserQueue = parserQueue
        self.queueKey = queueKey
        self.stateGuard = stateGuard
        self.checkpoints = checkpoints
        self.checkpointing = checkpointing
        self.scope = scope
        self.hostingResolver = hostingResolver
        self.scheduler = scheduler
        self.dateProvider = dateProvider
        self.serializeStateOverride = serializeStateOverride

        let historyOnly = (restorationMode == .historyOnly)
        self.startsInHistoryOnly = historyOnly
        let bindingValid = scope.access != nil && scope.isLive
        self.currentEligibility = (!historyOnly && bindingValid && (checkpointing?.allowsPersistence ?? false))
            ? .pending
            : .disabled
    }

    deinit {
        let token = timerLock.withLock { current -> (any TerminalSessionTimerToken)? in
            defer { current = nil }
            return current
        }
        token?.cancel()
        checkpoints.coordinator.unregisterController(id: controllerID)
    }

    var currentStatus: TerminalCheckpointStatus {
        TerminalCheckpointStatus(eligibility: currentEligibility, lastSavedAt: lastSavedAt, failure: lastFailure)
    }

    func installPeriodicCaptureHandler(_ handler: @escaping @Sendable () -> Void) {
        onPeriodicCapture = handler
    }

    func activateRegistration(onAccountInvalidated: @escaping @Sendable () -> Void) {
        let alreadyInvalidated = checkpoints.coordinator.registerController(
            id: controllerID,
            history: startsInHistoryOnly, scope: scope,
            onAccountInvalidated: { [weak self] in
                self?.scope.seal()
                self?.handleExternalAccountInvalidation(onAccountInvalidated)
            }
        )
        if alreadyInvalidated {
            scope.seal()
            handleExternalAccountInvalidation(onAccountInvalidated)
        }
    }

    func setAfterCommitBeforeSettleHookForTesting(_ hook: (@Sendable () async -> Void)?) {
        afterCommitBeforeSettleLock.withLock { $0 = hook }
    }

    func canPublishRestore(_ token: CheckpointGrant) -> Bool {
        checkpoints.authority.lock.withLock { checkpoints.authority.validLocked(token) }
    }

    func didRestoreCheckpoint(
        _ checkpoint: TerminalCheckpoint,
        isHistoryOnly: Bool,
        into state: inout TerminalSessionState
    ) {
        let isManaged = checkpoint.ptySessionID.map { !$0.isEmpty } ?? false
        let snap = checkpoints.controllerSnapshot(id: controllerID)
        let pendingAllowed = !isHistoryOnly && isManaged && (checkpointing?.allowsPersistence ?? false)
            && !snap.isForgotten && snap.accountValid
        currentEligibility = pendingAllowed ? .pending : .disabled
        lastSavedAt = checkpoint.savedAt
        lastFailure = nil
        let hosted = checkpoint.ptySessionID?.isEmpty == false
        committedControlLease = hosted ? checkpoint.controlLease : nil
        state.checkpoint = currentStatus
    }

    @discardableResult
    func handleAttached(
        _ info: AirTTYTerminalAttachedInfo,
        isReplaced: Bool,
        snapshotChanged: Bool,
        isEnded: Bool,
        into state: inout TerminalSessionState
    ) -> TerminalHosting {
        if isReplaced { committedControlLease = nil }
        let hosting = hostingResolver.hosting(for: info)
        let previous = checkpoints.controllerSnapshot(id: controllerID)
        let binding = attach(info, hosting: hosting, replaced: isReplaced)
        currentEligibility = binding != nil && checkpointing?.allowsPersistence == true ? .enabled : .disabled
        if binding?.serial != previous.bindingSerial {
            clearDirtySchedulingState()
            cancelTimerOnly()
            lastFailure = nil
            discardInvalidPending()
        }
        state.checkpoint = currentStatus
        if snapshotChanged || isReplaced || (previous.hasAttachedOnce && binding?.serial != previous.bindingSerial) {
            markDirty(isEnded: isEnded)
        }
        return hosting
    }

    // The coordinator's registration holds the one live F0 binding. A parser-inferred
    // reset is not evidence of a host-authorized migration.
    private func attach(_ info: AirTTYTerminalAttachedInfo, hosting: TerminalHosting,
                        replaced: Bool) -> CheckpointBinding? {
        let coordinator = checkpoints.coordinator
        let authority = checkpoints.authority
        return coordinator.lock.withLock {
            guard var entry = coordinator.controllers[controllerID],
                  !entry.history, !entry.shutdown, !entry.forgotten,
                  let access = entry.access, let context = checkpointing, authority.isCurrent(access) else { return nil }
            let first = !entry.attached
            entry.attached = true
            defer { coordinator.controllers[controllerID] = entry }
            guard info.accessScope == .owner else {
                if let current = entry.binding { authority.end(current) }
                entry.binding = nil
                return nil
            }
            let pty = hosting == .inProcess ? nil : info.ptySessionID
            let required = scope.target
            if first, info.replacedSession, entry.binding == nil, case .explicit(let original) = required {
                entry.binding = authority.bind(access, session: sessionID, hosting: hosting,
                                               pty: original, target: required, scope: .owner)
            }
            if let current = entry.binding {
                if first || replaced || current.identity != CheckpointIdentity(context: context, session: sessionID,
                        hosting: hosting, pty: pty, target: .unspecified) {
                    entry.binding = authority.attached(current, hosting: hosting, pty: pty,
                                                       scope: info.accessScope, replacedSession: info.replacedSession)
                } else if !authority.isCurrent(current) {
                    return nil
                }
            } else if !replaced || (first && required == .unspecified) {
                entry.binding = authority.bind(access, session: sessionID, hosting: hosting, pty: pty,
                                               target: required, scope: info.accessScope)
            }
            return entry.binding
        }
    }

    func markDirty(isEnded: Bool) {
        guard dirtySequence < UInt64.max else {
            revokePersistencePermanently()
            return
        }
        saves.inbox.withLock { inbox in
            inbox.version += 1
            inbox.pending?.version = inbox.version
        }
        guard !isEnded, currentEligibility == .enabled else { return }
        scheduleDirtyOnParserQueue()
    }

    func enterHistoryOnlyMode() {
        invalidatePersistence(forgotten: false, historyOnly: true, shutdown: false)
    }

    func revokePersistencePermanently() {
        invalidatePersistence(forgotten: true, historyOnly: false, shutdown: false)
    }

    func cancelTimers(permanently: Bool) {
        if permanently {
            checkpoints.invalidateController(id: controllerID, forgotten: false, historyOnly: false, shutdown: true)
        }
        cancelTimerTokenOnly()
        if permanently { parserQueue.async { [saves] in saves.invalidate() } }
        if DispatchQueue.getSpecific(key: queueKey) != nil {
            scheduledTimerTarget = nil
            periodicDue = false
            if permanently { dirtyPeriod = nil }
        }
    }

    func applyRevocationOnParserQueue(into state: inout TerminalSessionState) -> [CheckpointSaveWaiter] {
        currentEligibility = .disabled
        lastFailure = nil
        clearDirtySchedulingState()
        cancelTimerOnly()
        state.checkpoint = currentStatus
        return saves.withdraw()
    }

    /// Settles a commit/encoding outcome on `parserQueue` while maintaining separate watermarks for
    /// highest committed disk write (`lastSavedAt`) and latest save attempt (`lastFailure`) (B6).
    @discardableResult
    func applyOutcome(
        _ outcome: TerminalCheckpointCommitOutcome,
        permit: AirTTYCheckpointSavePermit,
        into state: inout TerminalSessionState
    ) -> Bool {
        let captured = capturedLeaseByOrder.removeValue(forKey: permit.grant.order)
        let snap = checkpoints.controllerSnapshot(id: controllerID)
        guard !snap.isForgotten, !snap.isHistoryOnly, !snap.isShutdown, snap.accountValid else {
            return false
        }

        let previous = state.checkpoint
        let order = permit.grant.order
        let current = currentEligibility == .enabled && snap.bindingSerial == permit.grant.binding.serial
        if case .committed(let date) = outcome, order > lastCommittedSaveOrder {
            lastCommittedSaveOrder = order
            lastSavedAt = date
            if let captured {
                committedControlLease = captured.value
                let reference = latestCapturedOrCommittedControlLease
                let desired = TerminalCheckpoint.durableControlLease(
                    link: state.link, role: state.controlRole, control: state.controlState,
                    committed: reference
                )
                if desired != reference {
                    let ended = if case .ended = state.link { true } else { false }
                    markDirty(isEnded: ended)
                }
            }
        }
        if current, order > lastAttemptSaveOrder {
            switch outcome {
            case .committed: lastFailure = nil
            case .failed(let failure):
                let authority = checkpoints.authority
                let grant = permit.grant
                guard authority.lock.withLock({
                    authority.sessionLocked(grant.binding) != nil &&
                    (authority.fences[grant.binding.identity] ?? 0) == grant.fence
                }) else { return false }
                lastFailure = failure
            case .stale: return false
            }
            lastAttemptSaveOrder = order
        }
        state.checkpoint = currentStatus
        return state.checkpoint != previous
    }

    // MARK: - Internal Helpers

    private func invalidatePersistence(forgotten: Bool, historyOnly: Bool, shutdown: Bool) {
        checkpoints.invalidateController(
            id: controllerID,
            forgotten: forgotten,
            historyOnly: historyOnly,
            shutdown: shutdown
        )
        cancelTimerTokenOnly()
    }

    private func handleExternalAccountInvalidation(_ callback: @escaping @Sendable () -> Void) {
        cancelTimerTokenOnly()
        parserQueue.async {
            callback()
        }
    }

    func clearDirtySchedulingState() {
        firstDirtyAt = nil
        lastDirtyAt = nil
        scheduledTimerTarget = nil
        dirtyPeriod = nil
        periodicDue = false
    }

    struct CapturedControlLease: Equatable {
        var value: String?
    }

    func cancelTimerTokenOnly() {
        let old = timerLock.withLock { current -> (any TerminalSessionTimerToken)? in
            defer { current = nil }
            return current
        }
        old?.cancel()
    }
}
