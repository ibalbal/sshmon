import Foundation
import os
import SwiftTerm

/// Dual-deadline monotonic scheduling (2 s quiet / 30 s continuous), inter-slice snapshot capture,
/// bounded explicit save coalescing, and driver integration for `TerminalSessionCheckpointController`.
extension TerminalSessionCheckpointController {
    func scheduleDirtyOnParserQueue() {
        let period = currentBinding.flatMap(checkpoints.authority.dirtyPeriod)
        if dirtyPeriod != period { firstDirtyAt = nil }
        dirtyPeriod = period
        guard period != nil else {
            clearDirtySchedulingState()
            cancelTimerOnly()
            return
        }
        let now = scheduler.now
        if firstDirtyAt == nil { firstDirtyAt = now }
        lastDirtyAt = now
        if !periodicDue { armTimerIfNeeded() }
    }

    func runPeriodicCapture(driver: TerminalSessionParserDriver) {
        drainInbox(driver)
        guard !driver.isEnded, let period = dirtyPeriod else { return }
        // Deadlines are dirty-state notifications. Do not admit a periodic save
        // behind another write until its disk result has been accounted for.
        if !saves.active.isEmpty {
            periodicDue = true
            return
        }
        periodicDue = false
        guard let permit = checkpoints.authority.issuePeriodicSave(period) else {
            clearDirtySchedulingState()
            return
        }
        capture(CheckpointSaveBatch(permit), driver: driver)
    }

    func captureCheckpoint(
        inputs: CaptureInputs,
        context: TerminalCheckpointContext,
        target: CheckpointIdentity.Host
    ) -> TerminalCheckpoint? {
        let opaqueState: Data
        do {
            opaqueState = try serializeStateOverride?() ?? stateGuard.serializeState()
        } catch {
            return nil
        }
        guard !opaqueState.isEmpty else { return nil }
        let (ptyID, shellGen): (String?, UInt64?) = switch target {
        case .managed(let id): (id, inputs.parsedShellGeneration)
        case .inProcess: (nil, nil)
        }
        let checkpoint = TerminalCheckpoint(
            sessionID: sessionID,
            ptySessionID: ptyID,
            streamOffset: inputs.parsedOffset,
            shellGeneration: shellGen,
            accountID: context.accountID,
            hostNodeID: context.hostNodeID,
            serverID: context.serverID,
            cols: inputs.size.cols,
            rows: inputs.size.rows,
            state: opaqueState,
            title: inputs.title,
            workingDirectory: inputs.workingDirectory,
            savedAt: dateProvider(),
            controlLease: ptyID == nil ? nil : inputs.controlLease,
            resetParserOnRestore: inputs.resetParserOnRestore
        )
        // `capture()` appends the batch before this call, on the parser queue.
        if let order = saves.active.last?.permit.grant.order {
            capturedLeaseByOrder[order] = CapturedControlLease(value: checkpoint.controlLease)
        }
        return checkpoint
    }

    func markCapturedClean() {
        lastCapturedDirtySequence = dirtySequence
        firstDirtyAt = nil
        lastDirtyAt = nil
        dirtyPeriod = nil
        periodicDue = false
        cancelTimerOnly()
    }

    func armTimerIfNeeded() {
        guard currentEligibility == .enabled,
              dirtySequence != lastCapturedDirtySequence,
              let firstDirty = firstDirtyAt,
              let lastDirty = lastDirtyAt else {
            cancelTimerOnly()
            return
        }
        let target = min(lastDirty + Self.quietDelay, firstDirty + Self.continuousDelay)
        if let existing = scheduledTimerTarget, existing == target, hasActiveTimer { return }
        armTimer(for: target)
    }

    func armTimer(for target: ContinuousClock.Instant) {
        cancelTimerOnly()
        let now = scheduler.now
        scheduledTimerTarget = target
        let token = scheduler.scheduleOneShot(
            on: parserQueue,
            after: target > now ? (target - now) : .zero
        ) { [weak self] in
            guard let strongSelf = self else { return }
            strongSelf.runOnParserQueue { strongSelf.handleTimerFired() }
        }
        let snap = checkpoints.controllerSnapshot(id: controllerID)
        if snap.isShutdown || snap.isForgotten || snap.isHistoryOnly || !snap.accountValid {
            scheduledTimerTarget = nil
            token.cancel()
            return
        }
        let previous = timerLock.withLock { current -> (any TerminalSessionTimerToken)? in
            defer { current = token }
            return current
        }
        previous?.cancel()
    }

    private func handleTimerFired() {
        scheduledTimerTarget = nil
        timerLock.withLock { $0 = nil }
        guard currentEligibility == .enabled,
              dirtySequence != lastCapturedDirtySequence,
              let firstDirty = firstDirtyAt,
              let lastDirty = lastDirtyAt else {
            return
        }
        let target = min(lastDirty + Self.quietDelay, firstDirty + Self.continuousDelay)
        if scheduler.now < target {
            armTimer(for: target)
            return
        }
        onPeriodicCapture?()
    }

    func cancelTimerOnly() {
        scheduledTimerTarget = nil
        cancelTimerTokenOnly()
    }

    /// Atomically fences older in-flight saves, closes this binding to future saves,
    /// and schedules the single terminal save on `parserQueue`.
    func enqueueFinalSave(
        driver: TerminalSessionParserDriver
    ) -> (permit: AirTTYCheckpointSavePermit, waiter: CheckpointSaveWaiter)? {
        guard let binding = currentBinding,
              let permit = checkpoints.authority.issueFinalSave(binding) else { return nil }
        let waiter = CheckpointSaveWaiter()
        let discarded = saves.inbox.withLock { inbox -> CheckpointSaveBatch? in
            let discarded = inbox.pending
            let next = CheckpointSaveBatch(permit, waiter: waiter)
            next.version = inbox.version
            inbox.pending = next
            #if DEBUG
            if discarded == nil { saves.count(.pending, 1) }
            #endif
            return discarded
        }
        discarded?.finish()
        drainInbox(driver)
        return (permit, waiter)
    }

    var hasActiveTimer: Bool {
        let hasToken = timerLock.withLock { $0 != nil }
        guard hasToken else { return false }
        let snap = checkpoints.controllerSnapshot(id: controllerID)
        return !snap.isShutdown && !snap.isForgotten && !snap.isHistoryOnly && snap.accountValid
    }

    private func runOnParserQueue(_ work: @escaping @Sendable () -> Void) {
        if DispatchQueue.getSpecific(key: queueKey) != nil {
            work()
        } else {
            parserQueue.sync(execute: work)
        }
    }
}

extension TerminalSessionParserDriver {
    /// Schedules a save when the lease that should be on disk differs from the newest captured or committed archive.
    func syncDurableControlLease(pendingLink: TerminalSessionState.Link? = nil) {
        let reference = checkpointController.latestCapturedOrCommittedControlLease
        let desired = TerminalCheckpoint.durableControlLease(
            link: pendingLink ?? state.link, role: state.controlRole, control: state.controlState,
            committed: reference
        )
        guard desired != reference else { return }
        checkpointController.markDirty(isEnded: isEnded)
    }

    func currentCaptureInputs() -> TerminalSessionCheckpointController.CaptureInputs {
        TerminalSessionCheckpointController.CaptureInputs(
            title: state.title,
            workingDirectory: state.workingDirectory,
            size: currentParsedSize,
            parsedOffset: parsedOffset,
            parsedShellGeneration: parsedShellGeneration,
            resetParserOnRestore: hasUncommittedSyntheticOutput,
            controlLease: TerminalCheckpoint.persistedControlLease(role: state.controlRole, control: state.controlState)
        )
    }

    func runPeriodicCheckpointCapture() {
        checkpointController.runPeriodicCapture(driver: self)
    }

    func beginRestorePreparation() {
        inputGate.beginRestorePreparation()
    }

    func finishRestorePreparation() {
        inputGate.finishRestorePreparation()
    }

    func saveCheckpointNow() async {
        await checkpointController.enqueueExplicitSave(driver: self).wait()
    }

    #if DEBUG
    func startSaveCheckpointTaskForBoundary() -> Task<Void, Never> {
        let waiter = checkpointController.enqueueExplicitSave(driver: self)
        return Task { await waiter.wait() }
    }
    #endif

    func enterHistoryOnlyMode() {
        inputGate.enterHistoryOnlyMode()
        writer.closeWithoutStart()
        checkpointController.enterHistoryOnlyMode()
        checkpointController.cancelTimers(permanently: true)
        parserQueue.async { [weak self] in
            self?.allowLiveProbes = false
            self?.probes.cancelProbeTimer()
        }
    }

    /// Permanently revokes checkpoint persistence and flushes `.disabled` / `failure == nil`
    /// to MainActor even when the session has already reached `.ended` (B7).
    func revokePersistenceAndPublish() async {
        checkpointController.revokePersistencePermanently()
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            parserQueue.async { [weak self] in
                guard let self else {
                    cont.resume()
                    return
                }
                let waiters = self.checkpointController.applyRevocationOnParserQueue(into: &self.state)
                self.flushImmediately { _ in
                    for waiter in waiters { waiter.finish() }
                    cont.resume()
                }
            }
        }
    }
}
