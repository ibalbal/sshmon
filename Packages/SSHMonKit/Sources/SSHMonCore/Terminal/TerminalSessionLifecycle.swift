import Foundation

/// Explicit session teardown (`detach`, `close(expecting:)`, `forget(_:)`) and settlement logic
/// for `TerminalSessionCore` (P2-00 §3, §6.2, §13.8.2, Card §7, User Ruling D).
struct FailedCheckpointRemoval: Sendable {
    let permit: AirTTYCheckpointRemovalPermit
    let target: TerminalAttachmentIdentity?
}

extension TerminalSessionCore {
    @MainActor
    final class CloseSettlementBox {
        let target: AttachmentIdentityStamp?
        private var outcome: TerminalCloseOutcome?
        private var waiters: [CheckedContinuation<TerminalCloseOutcome, Never>] = []

        init(target: AttachmentIdentityStamp? = nil) {
            self.target = target
        }

        func settle(_ value: TerminalCloseOutcome) {
            guard outcome == nil else { return }
            outcome = value
            let pending = waiters
            waiters.removeAll()
            for waiter in pending { waiter.resume(returning: value) }
        }

        func wait() async -> TerminalCloseOutcome {
            if let outcome { return outcome }
            return await withCheckedContinuation { waiters.append($0) }
        }
    }

    @MainActor
    final class DetachSettlementBox {
        private var done = false
        private var waiters: [CheckedContinuation<Void, Never>] = []

        func settle() {
            guard !done else { return }
            done = true
            let pending = waiters
            waiters.removeAll()
            for waiter in pending { waiter.resume() }
        }

        func wait() async {
            if done { return }
            await withCheckedContinuation { waiters.append($0) }
        }
    }

    public func detach() async {
        await detachInternal(saveFinalCheckpoint: true)
    }

    func detachInternal(saveFinalCheckpoint: Bool) async {
        if let existing = activeDetachBox {
            await existing.wait()
            return
        }
        if isEnded { return }

        let box = DetachSettlementBox()
        activeDetachBox = box
        defer {
            activeDetachBox = nil
            box.settle()
        }

        invalidateControlRequest()
        isDetaching = true
        pendingRestoringCheckpoint = nil
        deferredStart.clearPending()
        if isRestoring {
            cancelPendingRestore()
            await waitForRestoreTask()
            if !hasLaunchedTransport {
                if !isEnded {
                    await endWithoutStart()
                }
                return
            }
        }

        if state.isHistoryOnly || restorationMode == .historyOnly {
            if !isEnded {
                await endWithoutStart()
            }
            return
        }

        if !hasStarted || !hasLaunchedTransport {
            await endWithoutStart()
            if !hasStarted {
                await transport.detach()
            }
            return
        }

        if driver.beginDetaching() {
            await driver.writer.detachOnce().value
        }
        await waitUntilEnded()
        if let task = readerTaskLock.withLock({ $0 }) {
            await task.value
        }
        if saveFinalCheckpoint && !isForgotten && !protocolErrorFlag.withLock({ $0 }) {
            await driver.commitFinalDetachCheckpoint()
        }
    }

    @discardableResult
    public func close(expecting expected: TerminalAttachmentIdentity) async -> TerminalCloseOutcome {
        guard matchesCurrentAttachment(expected) else { return .targetChanged }
        return await closeInternal(target: expected.stamp)
    }

    private var hasConfirmedHostExit: Bool {
        if case .confirmedHostExit = terminalCloseOutcome { return true }
        return false
    }

    /// True while a started `.deferredAttach` session has a preparing or staged start permit
    /// awaiting foreground `attachIfDeferred()` (including corrupt-checkpoint fallback and
    /// no-checkpoint deferred starts where `state.link` is not `.restored`).
    public var isAwaitingDeferredAttach: Bool {
        _ = state
        guard restorationMode == .deferredAttach,
              scope.isLive,
              hasStarted,
              !hasLaunchedTransport,
              !isEnded,
              !isDetaching,
              !isForgotten,
              !restoreRejected else {
            return false
        }
        return isRestoring || deferredStart.pending != nil
    }

    private var isUnattachedDeferredSession: Bool {
        restorationMode == .deferredAttach && !hasLaunchedTransport && !isEnded && !isDetaching
    }

    static func initialHostedPTYSessionID(
        checkpoint: TerminalCheckpoint?,
        intent: AirTTYTerminalOpenIntent,
        isAuthorized: Bool
    ) -> String? {
        guard isAuthorized else { return nil }
        if let checkpoint {
            guard case .explicit(let id) = CheckpointTarget(checkpoint.ptySessionID) else { return nil }
            return id
        }
        guard case .restore(let resume) = intent,
              case .explicit(let id) = CheckpointTarget(resume.ptySessionID) else {
            return nil
        }
        return id
    }

    /// Current live attachment and shell identity, available to both controllers and observers.
    public var currentAttachmentIdentity: TerminalAttachmentIdentity? {
        guard canRead, !isDetaching, !isEnded,
              let stamp = driver.inputGate.currentAdmissionSnapshot().captureAttachmentIdentity(from: publishedInputStamp) else {
            return nil
        }
        return TerminalAttachmentIdentity(
            sessionID: id,
            attachmentID: stamp.sessionID,
            generation: stamp.generation,
            stamp: stamp
        )
    }

    func matchesCurrentAttachment(_ expected: TerminalAttachmentIdentity) -> Bool {
        guard expected.sessionID == id, canRead, !isEnded else { return false }
        let snapshot = driver.inputGate.currentAdmissionSnapshot()
        if let activeCloseBox {
            guard activeCloseBox.target == expected.stamp else { return false }
            return isDetaching
                ? snapshot.currentAttachmentStamp == expected.stamp
                : snapshot.matchesAttachmentIdentity(expected.stamp)
        }
        guard !isDetaching else { return false }
        return snapshot.matchesAttachmentIdentity(expected.stamp)
    }

    private enum ForgetPreparation {
        case remove(AirTTYCheckpointRemovalPermit)
        case noCheckpoint
        case rejected
    }

    private func beginForget(_ outcome: TerminalCloseOutcome?) -> ForgetPreparation {
        let authority = checkpoints.authority
        guard !restoreRejected, scope.isLive else { return .rejected }
        let coordinator = checkpoints.coordinator
        let version = scope.unreadable
        return coordinator.lock.withLock {
            let controllerID = driver.checkpointController.controllerID
            guard var entry = coordinator.controllers[controllerID] else { return .rejected }
            if let binding = entry.binding {
                entry.forgotten = true
                coordinator.controllers[controllerID] = entry
                guard case .attempt(let permit) = authority.forget(binding, outcome: outcome, unreadable: version) else {
                    return .rejected
                }
                return .remove(permit)
            }
            // No checkpoint binding exists for this controller: treat as no checkpoint to remove
            // when this Core never had checkpoint access (e.g., unlogged-in direct session or
            // guest/unverified policy), or when authority holds no committed slot for this session
            // (including logged-in new sessions whose connection failed before first attach).
            // Cores whose session ID already has a committed slot (e.g. stale pre-start Core)
            // remain rejected.
            let hasNoCheckpointToRemove: Bool
            if entry.access == nil {
                hasNoCheckpointToRemove = true
            } else if !hasInitialRestoreCheckpoint && version == nil, let access = entry.access {
                hasNoCheckpointToRemove = authority.lock.withLock {
                    authority.liveLocked(access.login) && authority.slots[self.id]?.file == nil
                }
            } else {
                hasNoCheckpointToRemove = false
            }
            guard hasNoCheckpointToRemove else { return .rejected }
            entry.forgotten = true
            coordinator.controllers[controllerID] = entry
            return .noCheckpoint
        }
    }

    private func settleForget(
        _ preparation: ForgetPreparation,
        target: TerminalAttachmentIdentity? = nil
    ) async -> Bool {
        switch preparation {
        case .remove(let permit):
            return await finishForget(permit, target: target)
        case .noCheckpoint:
            return true
        case .rejected:
            return false
        }
    }

    private func finishForget(
        _ permit: AirTTYCheckpointRemovalPermit?,
        target: TerminalAttachmentIdentity? = nil
    ) async -> Bool {
        guard let permit else { return false }
        do {
            try await checkpoints.remove(sessionID: id, using: permit)
            failedRemoval = nil
            return true
        } catch {
            failedRemoval = FailedCheckpointRemoval(permit: permit, target: target)
            return false
        }
    }

    @discardableResult
    public func forget(_ mode: TerminalForgetMode) async -> TerminalForgetOutcome {
        if let active = pendingForget, active.mode == mode { return await active.task.value }
        if case .terminating(let expected) = mode {
            if let failedRemoval {
                guard failedRemoval.target == expected else { return .targetChanged }
            } else {
                guard matchesCurrentAttachment(expected) else { return .targetChanged }
            }
        }
        let preparation: ForgetPreparation
        switch mode {
        case .historyOnly:
            preparation = (failedRemoval != nil) ? .rejected : beginForget(nil)
            isForgotten = true
        case .terminating:
            preparation = .rejected
        }
        let task = Task { await performForget(mode, preparation: preparation) }
        pendingForget = (mode, task)
        defer { if pendingForget?.task == task { pendingForget = nil } }
        return await task.value
    }

    private func performForget(
        _ mode: TerminalForgetMode,
        preparation: ForgetPreparation
    ) async -> TerminalForgetOutcome {
        if let failedRemoval {
            if case .terminating(let expected) = mode, failedRemoval.target != expected {
                return .targetChanged
            }
            if failedRemoval.permit.request.unreadable != nil {
                do { try await checkpoints.rescanForRemoval() }
                catch { return failedRemoval.permit.request.failure }
            }
            let retry = checkpoints.authority.retry(failedRemoval.permit)
            return await finishForget(retry, target: failedRemoval.target)
                ? .forgotten
                : failedRemoval.permit.request.failure
        }
        switch mode {
        case .historyOnly:
            pendingRestoringCheckpoint = nil
            deferredStart.clearPending()
            await driver.revokePersistenceAndPublish()
            if isRestoring {
                cancelPendingRestore()
                await waitForRestoreTask()
            }
            let removed = await settleForget(preparation)
            if !isEnded {
                if hasStarted && hasLaunchedTransport && !state.isHistoryOnly && restorationMode != .historyOnly {
                    await detachInternal(saveFinalCheckpoint: false)
                } else {
                    isDetaching = true
                    await endWithoutStart()
                }
            }
            return removed ? .forgotten : .removalFailed(hostExitConfirmed: hasConfirmedHostExit)

        case .terminating(let expected):
            // terminating (§13.8.2, User Ruling D): only `.confirmedHostExit` deletes checkpoint
            // and clears deferred startup state. Unconfirmed / denied / stale outcomes keep Core live.
            let outcome = await close(expecting: expected)
            switch outcome {
            case .confirmedHostExit:
                pendingRestoringCheckpoint = nil
                deferredStart.clearPending()
                let preparation = beginForget(outcome)
                isForgotten = true
                await driver.revokePersistenceAndPublish()
                let removed = await settleForget(preparation, target: expected)
                return removed ? .forgotten : .removalFailed(hostExitConfirmed: true)
            case .denied(let reason):
                return .denied(reason: reason)
            case .attachmentEndedWithoutConfirmedExit(let error):
                return .terminationUnconfirmed(error: error)
            case .targetChanged:
                return .targetChanged
            }
        }
    }

    func closeInternal(target: AttachmentIdentityStamp? = nil) async -> TerminalCloseOutcome {
        // 1. Coalesce onto any active close box FIRST, even while detaching concurrently (B3, Structural #3).
        if let existing = activeCloseBox {
            return await existing.wait()
        }
        // 2. Already ended: return recorded terminal outcome without mutating lastCloseOutcome.
        if isEnded {
            return terminalCloseOutcome ?? .attachmentEndedWithoutConfirmedExit(error: nil)
        }
        // 3. Sessions without a live host attachment (history-only or awaiting deferred attach)
        // never send host close frames or end locally when termination is unconfirmed (§13.8.2, §13.9.2).
        if state.isHistoryOnly || restorationMode == .historyOnly || isUnattachedDeferredSession {
            return .attachmentEndedWithoutConfirmedExit(error: nil)
        }
        // 4. Cancel in-flight restore preparation before transport opens.
        if isRestoring {
            cancelPendingRestore()
            await waitForRestoreTask()
            if isEnded {
                return terminalCloseOutcome ?? .attachmentEndedWithoutConfirmedExit(error: nil)
            }
            if !hasLaunchedTransport {
                await endWithoutStart()
                let outcome: TerminalCloseOutcome = .attachmentEndedWithoutConfirmedExit(error: nil)
                terminalCloseOutcome = outcome
                return outcome
            }
        }
        // 5. Detaching without an active close box: wait for teardown, record outcome only if none recorded.
        if isDetaching {
            await waitUntilEnded()
            let outcome = terminalCloseOutcome ?? .attachmentEndedWithoutConfirmedExit(error: nil)
            if lastCloseOutcome == nil {
                lastCloseOutcome = outcome
                appendFeedbackEvent(.closeOutcome(outcome))
            }
            return outcome
        }
        // 6. Never started: end locally and forward close once.
        if !hasStarted || !hasLaunchedTransport {
            let box = CloseSettlementBox()
            activeCloseBox = box
            await endWithoutStart()
            if !hasStarted {
                await transport.close()
            }
            let outcome: TerminalCloseOutcome = .attachmentEndedWithoutConfirmedExit(error: nil)
            terminalCloseOutcome = outcome
            lastCloseOutcome = outcome
            appendFeedbackEvent(.closeOutcome(outcome))
            activeCloseBox = nil
            box.settle(outcome)
            return outcome
        }

        // 7. Normal active close: coalesce future callers on this box until host verdict settles.
        let box = CloseSettlementBox(target: target ?? driver.inputGate.currentAdmissionSnapshot().currentAttachmentStamp)
        activeCloseBox = box
        invalidateControlRequest()
        isClosePending = true
        driver.closeRequested.withLock { $0 = true }
        await transport.close()
        return await box.wait()
    }

    func waitUntilEnded() async {
        guard !isEnded else { return }
        await withCheckedContinuation { cont in
            if isEnded { cont.resume() } else { endedWaiters.append(cont) }
        }
    }

    private func endWithoutStart() async {
        deferredStart.clearPending()
        isEnded = true
        guard !(await driver.finishWithoutStart()) else { return }
        // A cancelled restore may reject its snapshot. Retain only the local end transition.
        var next = state
        next.link = .ended(exitCode: nil, error: nil)
        next.scroll = scrollForPublication(stateGuard.scrollState)
        applyDirectState(next)
    }

    func handleSessionEnded(exitCode: Int32?, error: AirTTYConnError?) {
        isEnded = true
        let endedOutcome: TerminalCloseOutcome = (exitCode != nil && error == nil)
            ? .confirmedHostExit(exitCode: exitCode!)
            : .attachmentEndedWithoutConfirmedExit(error: error)
        terminalCloseOutcome = endedOutcome
        if let box = activeCloseBox {
            activeCloseBox = nil
            isClosePending = false
            lastCloseOutcome = endedOutcome
            appendFeedbackEvent(.closeOutcome(endedOutcome))
            box.settle(endedOutcome)
        }
        let waiters = endedWaiters
        endedWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }
}

extension TerminalSessionParserDriver {
    func finishWithoutStart() async -> Bool {
        inputGate.closeWithoutStart()
        writer.closeWithoutStart()
        probes.cancelAllTimers(permanently: true)
        checkpointController.cancelTimers(permanently: true)
        return await withCheckedContinuation { continuation in
            parserQueue.async { [self] in
                isDetaching = true
                isEnded = true
                drainInputNotices()
                state.link = .ended(exitCode: nil, error: nil)
                flushImmediately { continuation.resume(returning: $0) }
            }
        }
    }
}
