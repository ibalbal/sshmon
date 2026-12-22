import Foundation

/// Explicit session teardown (`detach`, `close`, `forget(terminating:)`) and settlement logic
/// for `TerminalSessionCore` (P2-00 §3, §6.2, §13.8.2, Card §7, User Ruling D).
extension TerminalSessionCore {
    @MainActor
    final class CloseSettlementBox {
        private var outcome: TerminalCloseOutcome?
        private var waiters: [CheckedContinuation<TerminalCloseOutcome, Never>] = []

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

    public func close() async {
        _ = await closeInternal()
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

    private func beginForget(_ outcome: TerminalCloseOutcome?) -> AirTTYCheckpointRemovalPermit? {
        let authority = checkpoints.authority
        guard !restoreRejected, scope.isLive else { return nil }
        let coordinator = checkpoints.coordinator
        let version = scope.unreadable
        return coordinator.lock.withLock {
            let id = driver.checkpointController.controllerID
            guard let binding = coordinator.controllers[id]?.binding else { return nil }
            coordinator.controllers[id]?.forgotten = true
            guard case .attempt(let permit) = authority.forget(binding, outcome: outcome, unreadable: version) else { return nil }
            return permit
        }
    }

    private func finishForget(_ permit: AirTTYCheckpointRemovalPermit?) async -> Bool {
        guard let permit else { return false }
        do {
            try await checkpoints.remove(sessionID: id, using: permit)
            failedRemoval = nil
            return true
        } catch {
            failedRemoval = permit
            return false
        }
    }

    @discardableResult
    public func forget(terminating: Bool) async -> TerminalForgetOutcome {
        if let (mode, task) = pendingForget, terminating == mode { return await task.value }
        let permit = terminating || failedRemoval != nil ? nil : beginForget(nil)
        if !terminating { isForgotten = true }
        let task = Task { await performForget(terminating: terminating, permit: permit) }
        pendingForget = (terminating, task)
        defer { pendingForget = nil }
        return await task.value
    }

    private func performForget(terminating: Bool, permit: AirTTYCheckpointRemovalPermit?) async -> TerminalForgetOutcome {
        if let failedRemoval {
            if failedRemoval.request.unreadable != nil {
                do { try await checkpoints.rescanForRemoval() }
                catch { return failedRemoval.request.failure }
            }
            let retry = checkpoints.authority.retry(failedRemoval)
            return await finishForget(retry) ? .forgotten : failedRemoval.request.failure
        }
        if !terminating {
            pendingRestoringCheckpoint = nil
            deferredStart.clearPending()
            await driver.revokePersistenceAndPublish()
            if isRestoring {
                cancelPendingRestore()
                await waitForRestoreTask()
            }
            let removed = await finishForget(permit)
            if !isEnded {
                if hasStarted && hasLaunchedTransport && !state.isHistoryOnly && restorationMode != .historyOnly {
                    await detachInternal(saveFinalCheckpoint: false)
                } else {
                    isDetaching = true
                    await endWithoutStart()
                }
            }
            return removed ? .forgotten : .removalFailed(hostExitConfirmed: hasConfirmedHostExit)
        }

        // terminating == true (§13.8.2, User Ruling D): only `.confirmedHostExit` deletes checkpoint
        // and clears deferred startup state. Unconfirmed / denied outcomes keep deferred permit & Core live.
        let outcome = await closeInternal()
        switch outcome {
        case .confirmedHostExit:
            pendingRestoringCheckpoint = nil
            deferredStart.clearPending()
            let permit = beginForget(outcome)
            isForgotten = true
            await driver.revokePersistenceAndPublish()
            let removed = await finishForget(permit)
            return removed ? .forgotten : .removalFailed(hostExitConfirmed: true)
        case .denied(let reason):
            return .denied(reason: reason)
        case .attachmentEndedWithoutConfirmedExit(let error):
            return .terminationUnconfirmed(error: error)
        }
    }

    func closeInternal() async -> TerminalCloseOutcome {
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
        let box = CloseSettlementBox()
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
        next.scroll = stateGuard.scrollState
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
