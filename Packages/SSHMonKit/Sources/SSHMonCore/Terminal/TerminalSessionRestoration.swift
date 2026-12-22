import Foundation
import os

/// Cold restoration & initial transport startup decision table for `TerminalSessionCore`
/// (P2-00 §6.3, §13.9.2, Card §2.2, §4.2, §8; B4 revocation re-verification, B5 weak-self lifecycle).
extension TerminalSessionCore {
    private struct RestorationContext: Sendable {
        let sessionID: UUID
        let checkpoint: TerminalCheckpoint
        let restorationMode: TerminalRestorationMode
        let openingIntent: AirTTYTerminalOpenIntent
        let checkpoints: TerminalCheckpointStore
        let driver: TerminalSessionParserDriver
        let cancelledFlag: OSAllocatedUnfairLock<Bool>
    }

    func beginStartFlow() {
        let checkpoint = pendingRestoringCheckpoint
        pendingRestoringCheckpoint = nil

        guard let checkpoint else {
            if restorationMode == .historyOnly {
                rejectStartSynchronously(error: Self.restoreInvalidError("History-only restore requires a checkpoint"))
                return
            }
            guard let permit = scope.initial, scope.isLive else {
                rejectStartSynchronously(error: Self.restoreDeniedError("Invalid or expired terminal target"))
                return
            }
            launchUniqueTransport(intent: openingIntent, permit: permit)
            return
        }

        // Validate ownership synchronously before launching async work.
        guard let token = scope.restore, scope.isLive else {
            rejectStartSynchronously(error: Self.restoreDeniedError("Checkpoint ownership or authorization mismatch"))
            return
        }

        driver.beginRestorePreparation()
        isRestoring = true
        let ctx = RestorationContext(
            sessionID: id,
            checkpoint: checkpoint,
            restorationMode: restorationMode,
            openingIntent: openingIntent,
            checkpoints: checkpoints,
            driver: driver,
            cancelledFlag: restoreCancelledLock
        )
        let task = Task { @MainActor [weak self] in
            await Self.runColdRestoration(core: { [weak self] in self }, context: ctx, token: token)
            self?.isRestoring = false
            self?.restoreTaskLock.withLock { $0 = nil }
        }
        restoreTaskLock.withLock { $0 = task }
    }

    func cancelPendingRestore() {
        restoreCancelledLock.withLock { $0 = true }
    }

    func waitForRestoreTask() async {
        if let task = restoreTaskLock.withLock({ $0 }) {
            await task.value
        }
    }

    private var isRestoreCancelled: Bool {
        restoreCancelledLock.withLock { $0 } || isDetaching || isEnded || isForgotten
    }

    /// Runs cold restoration WITHOUT holding a strong reference to `TerminalSessionCore` across
    /// any suspension point (B5), and re-verifies `token` after every async hop before displaying
    /// or launching transport (B4).
    private static func runColdRestoration(
        core getCore: @escaping @MainActor () -> TerminalSessionCore?,
        context: RestorationContext,
        token: CheckpointGrant
    ) async {
        let isCancelled: @MainActor () -> Bool = {
            guard !Task.isCancelled, !context.cancelledFlag.withLock({ $0 }), let core = getCore() else {
                return true
            }
            return core.isRestoreCancelled
        }
        guard !isCancelled() else { return }

        let cancelledFlag = context.cancelledFlag
        let isHistoryOnly = (context.restorationMode == .historyOnly)
        let result = await context.driver.restoreCheckpoint(
            context.checkpoint,
            restoreToken: token,
            isHistoryOnly: isHistoryOnly,
            isCancelled: { cancelledFlag.withLock { $0 } }
        )

        switch result {
        case .cancelled:
            guard !isCancelled() else { return }
            if !context.driver.checkpointController.canPublishRestore(token) {
                getCore()?.restoreRejected = true
                let error = Self.restoreDeniedError("Checkpoint account or session authorization revoked")
                await context.driver.finishRestoreRejected(error: error)
            }
            return

        case .corruptState:
            let fallback = context.checkpoint.ptySessionID.map {
                AirTTYTerminalOpenIntent.restore(.init(ptySessionID: $0, resumeOffset: 0))
            } ?? context.openingIntent
            do {
                let permit = try await context.checkpoints.removeCorrupt(token, fallback: fallback)
                guard !isCancelled() else { return }
                guard !isHistoryOnly, let permit, let core = getCore() else {
                    getCore()?.restoreRejected = true
                    await context.driver.finishRestoreRejected(error: Self.restoreInvalidError("Corrupt checkpoint"))
                    return
                }
                core.stateGuard.authorizeRenderAccess()
                core.driver.finishRestorePreparation()
                core.driver.releaseRestoreConfigurationGate()
                core.launchUniqueTransport(intent: fallback, permit: permit)
            } catch {
                getCore()?.restoreRejected = true
                await context.driver.finishRestoreRejected(error: Self.restoreDeniedError("Checkpoint cleanup rejected"))
            }

        case .restored(_, let ptySessionID, let streamOffset, _, let historyOnly):
            guard !isCancelled(), getCore()?.scope.isLive == true else { return }
            if historyOnly { return }

            guard let ptySessionID, !ptySessionID.isEmpty else {
                await context.driver.finishUnmanagedRestore()
                return
            }

            guard let core = getCore(), !core.isRestoreCancelled, !Task.isCancelled else { return }
            core.driver.finishRestorePreparation()
            let restoreIntent = AirTTYTerminalOpenIntent.restore(
                AirTTYPTYResume(
                    ptySessionID: ptySessionID,
                    resumeOffset: streamOffset,
                    attachIntent: .observe,
                    controlLease: nil
                )
            )
            let authority = context.checkpoints.authority
            let permit = authority.lock.withLock { () -> AirTTYTerminalStartPermit? in
                guard token.consumed, token.fence == authority.fences[token.binding.identity, default: 0],
                      (authority.slots[context.sessionID]?.version ?? 0) == token.slot else { return nil }
                return authority.startLocked(token.binding, intent: restoreIntent)
            }
            guard let permit else {
                core.rejectStartSynchronously(error: Self.restoreDeniedError("Restore expired"))
                return
            }
            core.launchUniqueTransport(intent: restoreIntent, permit: permit)
        }
    }

    private func rejectStartSynchronously(error: AirTTYConnError) {
        driver.beginRestorePreparation()
        isRestoring = true
        restoreRejected = true
        let driver = self.driver
        let task = Task { @MainActor [weak self] in
            await driver.finishRestoreRejected(error: error)
            self?.isRestoring = false
            self?.restoreTaskLock.withLock { $0 = nil }
        }
        restoreTaskLock.withLock { $0 = task }
    }

    private func launchUniqueTransport(
        intent: AirTTYTerminalOpenIntent,
        permit: AirTTYTerminalStartPermit
    ) {
        guard !hasLaunchedTransport, !isDetaching, !isEnded, !isForgotten else { return }
        hasLaunchedTransport = true
        var permit = permit
        permit.lifetime = scope.connection
        let (transport, coalescer, driver) = (self.transport, self.coalescer, self.driver)
        let revokedError = Self.restoreDeniedError("Terminal start revoked")
        let onStartRevoked: @Sendable () async -> Void = { [weak self, driver] in
            await MainActor.run { [weak self] in self?.restoreRejected = true }
            await driver.finishRestoreRejected(error: revokedError)
        }
        let task = Task.detached(priority: .userInitiated) { [permit] in
            await TerminalSessionTransportWriter.runEventReader(
                transport: transport,
                openingIntent: intent,
                coalescer: coalescer,
                driver: driver,
                permit: permit,
                onStartRevoked: onStartRevoked
            )
        }
        readerTaskLock.withLock { $0 = task }
    }

    static func restoreDeniedError(_ message: String) -> AirTTYConnError {
        AirTTYConnError(
            code: .policyDenied,
            message: message,
            retryable: false,
            stage: .auth,
            reason: .notPermitted
        )
    }

    private static func restoreInvalidError(_ message: String) -> AirTTYConnError {
        AirTTYConnError(
            code: .invalidRequest,
            message: message,
            retryable: false,
            stage: .channel
        )
    }
}

/// Parser-queue cold restoration execution & rollback helpers for `TerminalSessionParserDriver`.
extension TerminalSessionParserDriver {
    func restoreCheckpoint(
        _ checkpoint: TerminalCheckpoint,
        restoreToken: CheckpointGrant,
        isHistoryOnly: Bool,
        isCancelled: @escaping @Sendable () -> Bool
    ) async -> TerminalRestoreExecutionResult {
        await withCheckedContinuation { cont in
            parserQueue.async { [weak self] in
                guard let self else { cont.resume(returning: .cancelled); return }
                let stillValid = {
                    !self.isEnded && !self.isDetaching && !isCancelled()
                        && self.checkpointController.canPublishRestore(restoreToken)
                }
                guard stillValid() else { cont.resume(returning: .cancelled); return }
                do { try self.stateGuard.restoreState(checkpoint.state) }
                catch { cont.resume(returning: .corruptState); return }
                if checkpoint.resetParserOnRestore { self.stateGuard.resetParserState() }
                self.hasUncommittedSyntheticOutput = false
                guard stillValid() else {
                    self.stateGuard.withLock { $0.resetToInitialState() }
                    _ = self.stateGuard.drainEvents()
                    cont.resume(returning: .cancelled)
                    return
                }
                let drained = self.stateGuard.drainEvents()
                if !drained.isEmpty {
                    self.processParseEvents(drained, origin: .restore, segmentShellGeneration: nil, consumedBytes: 0)
                }
                let restoredSize = self.stateGuard.readContent { TerminalSize(cols: max(2, $0.cols), rows: max(1, $0.rows)) }
                self.parsedOffset = checkpoint.streamOffset
                self.hasParsedOffset = true
                self.parsedShellGeneration = checkpoint.shellGeneration
                self.writableShellGeneration = nil
                self.currentPTYSessionID = checkpoint.ptySessionID
                self.currentParsedSize = restoredSize
                self.pendingRestoredBaseline = TerminalSessionRestoredBaseline(
                    ptySessionID: checkpoint.ptySessionID,
                    streamOffset: checkpoint.streamOffset,
                    shellGeneration: checkpoint.shellGeneration
                )
                self.probes.applyRestoredMetadata(
                    title: checkpoint.title,
                    workingDirectory: checkpoint.workingDirectory,
                    into: &self.state
                )
                self.probes.captureHintBaseline(into: &self.state)
                self.checkpointController.didRestoreCheckpoint(checkpoint, isHistoryOnly: isHistoryOnly, into: &self.state)
                self.state.isHistoryOnly = isHistoryOnly
                self.state.scroll = self.stateGuard.scrollState
                self.state.link = .restored(checkpointDate: checkpoint.savedAt)
                self.syncDec2026Timer()
                guard stillValid() else {
                    self.resetRestoredParserState()
                    cont.resume(returning: .cancelled)
                    return
                }
                self.pendingRestorePublishToken = restoreToken
                self.invokeBeforePublishRestoreHook()
                let result = TerminalRestoreExecutionResult.restored(
                    savedAt: checkpoint.savedAt,
                    ptySessionID: checkpoint.ptySessionID,
                    streamOffset: checkpoint.streamOffset,
                    shellGeneration: checkpoint.shellGeneration,
                    isHistoryOnly: isHistoryOnly
                )
                self.flushImmediately(restoreToken: restoreToken) { [weak self] applied in
                    guard let self else { cont.resume(returning: .cancelled); return }
                    if applied {
                        self.parserQueue.async { [weak self] in
                            self?.pendingRestorePublishToken = nil
                            self?.releaseRestoreConfigurationGateOnParserQueue()
                            cont.resume(returning: result)
                        }
                    } else {
                        self.parserQueue.async { [weak self] in
                            self?.resetRestoredParserState()
                            cont.resume(returning: .cancelled)
                        }
                    }
                }
            }
        }
    }

    func finishUnmanagedRestore() async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            parserQueue.async { [weak self] in
                guard let self else { cont.resume(); return }
                if self.isEnded { DispatchQueue.main.async { cont.resume() }; return }
                self.finishSession(exitCode: nil, error: nil, detachTransport: false) { cont.resume() }
            }
        }
    }

    func finishRestoreRejected(error: AirTTYConnError) async {
        inputGate.markEnded()
        checkpointController.cancelTimers(permanently: true)
        checkpointController.revokePersistencePermanently()
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            parserQueue.async { [weak self] in
                guard let self else { cont.resume(); return }
                if self.isEnded { DispatchQueue.main.async { cont.resume() }; return }
                self.isDetaching = true
                self.isEnded = true
                self.allowLiveProbes = false
                self.currentSessionID = nil
                self.probes.cancelAllTimers(permanently: true)
                self.writer.finish()
                self.resetRestoredParserState()
                self.state.link = .ended(exitCode: nil, error: error)
                let hooks = self.currentHooks()
                self.flushImmediately { _ in hooks?.onSessionEnded(nil, error); cont.resume() }
            }
        }
    }

    func resetRestoredParserState() {
        pendingRestorePublishToken = nil
        stateGuard.withLock { $0.resetToInitialState() }
        _ = stateGuard.drainEvents()
        parsedOffset = 0
        hasParsedOffset = false
        parsedShellGeneration = nil
        writableShellGeneration = nil
        currentPTYSessionID = nil
        ptyOutputIdentity.reset()
        pendingRestoredBaseline = nil
        hasUncommittedSyntheticOutput = false
        probes.applyRestoredMetadata(title: "", workingDirectory: nil, into: &state)
        state.isHistoryOnly = false
        state.checkpoint = TerminalCheckpointStatus(eligibility: .disabled, lastSavedAt: nil, failure: nil)
        state.scroll = stateGuard.scrollState
    }
}
