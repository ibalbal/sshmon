import Foundation
import SSHMonCore
import SSHMonShared
import SSHMonSSHMac

extension AirTTYNetdLifecycle {
    // MARK: - Execution of a verified restart (§5.1)

    @discardableResult
    func restartNetd(confirmed target: NetdRestartConfirmationTarget) async -> Bool {
        guard !config.isDemo, !state.isShuttingDown else { return false }
        let outcome = await withCheckedContinuation { continuation in
            enqueueOperation(.userRestart(target, continuation))
        }
        return applyAvailabilityOutcome(outcome, silent: false)
    }

    func executeUserRestart(confirmed target: NetdRestartConfirmationTarget) async -> AvailabilityOutcome {
        guard !state.isShuttingDown else { return .cancelled }
        guard notices(for: config.currentStatus()).contains(target.notice) else {
            return .refused(.restartRefusedStateChanged)
        }

        #if SSHMON_MAS
        return .refused(.restartRefusedStateChanged)
        #else
        let deadline = ContinuousClock.now + config.startupTimeout

        switch target.identity {
        case .managedSessions(let sessions, let expectedEpoch, let expectedInstanceID, let expectedJob):
            return await executeManagedSessionRestart(
                notice: target.notice,
                sessions: sessions,
                expectedEpoch: expectedEpoch,
                expectedInstanceID: expectedInstanceID,
                expectedJob: expectedJob,
                until: deadline
            )

        case .managedRunning(let expectedEpoch, let expectedJob, let expectedSocket):
            return await executeManagedForcedRestart(
                notice: target.notice,
                expectedEpoch: expectedEpoch,
                expectedJob: expectedJob,
                expectedSocket: expectedSocket,
                until: deadline
            )

        case .ownedChild(let expectedEpoch, let expectedChildID, let expectedSocket):
            return await executeOwnedChildForcedRestart(
                notice: target.notice,
                expectedEpoch: expectedEpoch,
                expectedChildID: expectedChildID,
                expectedSocket: expectedSocket,
                until: deadline
            )

        case .ownedChildSessions(let sessions, let expectedEpoch, let expectedInstanceID, let expectedChildID):
            return await executeOwnedChildSessionRestart(
                sessions: sessions,
                expectedEpoch: expectedEpoch,
                expectedInstanceID: expectedInstanceID,
                expectedChildID: expectedChildID,
                until: deadline
            )
        }
        #endif
    }

    #if !SSHMON_MAS
    // MARK: - Responsive Session-Confirmed Restarts

    private enum SessionRestartSendOutcome {
        case accepted
        case failed(AvailabilityOutcome)
    }

    private func sendSessionConfirmedRestart(
        sessions: [String],
        verifyingPeer: @escaping @Sendable (Int32) -> Bool,
        until deadline: ContinuousClock.Instant
    ) async -> SessionRestartSendOutcome {
        let remaining = Self.remainingSeconds(until: deadline)
        guard remaining > 0 else {
            return .failed(.daemonError(.unableToRestartService(.daemonStartupDeadline), retryableForRecovery: false))
        }
        do {
            try await config.client.restart(
                confirmedSessions: sessions,
                verifyingPeer: verifyingPeer,
                timeout: min(5, remaining)
            )
            guard !state.isShuttingDown else { return .failed(.cancelled) }
            if state.feedback?.kind == .restartRefused || state.feedback?.kind == .daemonError {
                snapshot.feedback = nil
            }
            return .accepted
        } catch MeshIPCError.sessionsChanged {
            return .failed(.refused(.restartRefusedSessionsChanged))
        } catch is CancellationError {
            return .failed(
                (Task.isCancelled || state.isShuttingDown)
                    ? .cancelled
                    : .daemonError(.unableToRestartService(.ipcError(.timedOut)), retryableForRecovery: false)
            )
        } catch {
            if MeshIPCClient.classify(error) == .peerRejected {
                return .failed(.refused(.restartRefusedStateChanged))
            }
            if presentIncompatibleNetd(error) {
                return .failed(.failed(feedback: nil, retryableForRecovery: false))
            }
            return .failed(.daemonError(.unableToRestartService(.from(error)), retryableForRecovery: false))
        }
    }

    private func executeManagedSessionRestart(
        notice: NetdNotice,
        sessions: [String],
        expectedEpoch: UInt64,
        expectedInstanceID: String,
        expectedJob: DaemonLaunchAgentJobIdentity,
        until deadline: ContinuousClock.Instant
    ) async -> AvailabilityOutcome {
        guard isManagedEligible else {
            return .refused(.restartRefusedUnverifiedInstance)
        }
        guard state.runMode == .managed,
              instanceEpoch == expectedEpoch,
              state.activeInstanceID == expectedInstanceID,
              state.ownership == .managedLaunchAgent(expectedJob) else {
            return .refused(.restartRefusedStateChanged)
        }

        let currentJobState = await boundedCurrentJobState(until: deadline)
        guard !state.isShuttingDown else { return .cancelled }
        guard state.runMode == .managed,
              instanceEpoch == expectedEpoch,
              state.activeInstanceID == expectedInstanceID,
              state.ownership == .managedLaunchAgent(expectedJob),
              notices(for: config.currentStatus()).contains(notice) else {
            return .refused(.restartRefusedStateChanged)
        }
        switch currentJobState {
        case .running(let liveJob) where liveJob == expectedJob:
            break
        case .indeterminate:
            return .refused(.restartRefusedUnverifiedInstance)
        case .running, .starting, .stopped, .missing, .spawnFailed:
            return .refused(.restartRefusedStateChanged)
        }

        if case .failed(let outcome) = await sendSessionConfirmedRestart(
            sessions: sessions,
            verifyingPeer: { [agent = config.launchAgentController] peerPID in
                agent.matchesPeer(peerPID, expected: expectedJob)
            },
            until: deadline
        ) {
            return outcome
        }

        snapshot.responder = nil
        snapshot.phase = .checking
        return await waitForNewInstanceReadiness(
            previousInstanceID: expectedInstanceID,
            until: deadline
        )
    }

    private func executeOwnedChildSessionRestart(
        sessions: [String],
        expectedEpoch: UInt64,
        expectedInstanceID: String,
        expectedChildID: ObjectIdentifier,
        until deadline: ContinuousClock.Instant
    ) async -> AvailabilityOutcome {
        guard state.runMode == .withApp,
              instanceEpoch == expectedEpoch,
              state.activeInstanceID == expectedInstanceID,
              let child = ownedChild,
              ObjectIdentifier(child) == expectedChildID,
              case .ownedChild(let ownedPID) = state.ownership,
              ownedPID == child.pid,
              child.isRunning else {
            return .refused(.restartRefusedStateChanged)
        }

        expectedControlledExitChildID = expectedChildID
        defer {
            if expectedControlledExitChildID == expectedChildID {
                expectedControlledExitChildID = nil
            }
        }

        if case .failed(let outcome) = await sendSessionConfirmedRestart(
            sessions: sessions,
            verifyingPeer: { peerPID in child.matchesUnreapedPeer(pid: peerPID) },
            until: deadline
        ) {
            return outcome
        }

        let exited = await child.exit(before: deadline)
        guard !state.isShuttingDown else { return .cancelled }
        guard exited != nil || !child.isRunning else {
            recordLifecycleNotice(.unresponsive)
            snapshot.phase = .blocked(reason: .unresponsive)
            return .failed(feedback: nil, retryableForRecovery: true)
        }

        return await finishExitedOwnedChildRestart(child, until: deadline)
    }

    private func waitForNewInstanceReadiness(
        previousInstanceID: String,
        until deadline: ContinuousClock.Instant
    ) async -> AvailabilityOutcome {
        while !state.isShuttingDown && !Task.isCancelled {
            guard Self.remainingSeconds(until: deadline) > 0 else {
                recordLifecycleNotice(.unresponsive)
                snapshot.phase = .blocked(reason: .unresponsive)
                return .failed(feedback: nil, retryableForRecovery: true)
            }

            switch await waitForReadiness(observing: nil, until: deadline) {
            case .ready(let readiness):
                guard !state.isShuttingDown else { return .cancelled }
                if !readiness.instanceID.isEmpty && readiness.instanceID != previousInstanceID {
                    return await commit(readiness, knownJobBefore: nil, until: deadline) == nil ? .cancelled : .ready
                }
            case .incompatible(let error):
                guard !state.isShuttingDown else { return .cancelled }
                return await applyIncompatibleUpgrade(error, until: deadline)
            case .fatal(let error):
                guard !state.isShuttingDown else { return .cancelled }
                let detail = NetdDiagnosticDetail.from(error)
                snapshot.phase = .blocked(reason: .transportError(detail))
                return .daemonError(.unableToRestartService(detail), retryableForRecovery: false)
            case .childExited, .deadline:
                guard !state.isShuttingDown else { return .cancelled }
                recordLifecycleNotice(.unresponsive)
                snapshot.phase = .blocked(reason: .unresponsive)
                return .failed(feedback: nil, retryableForRecovery: true)
            case .cancelled:
                return .cancelled
            }

            let remainingMs = Int64(Self.remainingSeconds(until: deadline) * 1000)
            guard remainingMs > 0 else {
                recordLifecycleNotice(.unresponsive)
                snapshot.phase = .blocked(reason: .unresponsive)
                return .failed(feedback: nil, retryableForRecovery: true)
            }
            let sleepTarget = min(deadline, ContinuousClock.now + .milliseconds(min(100, remainingMs)))
            do {
                try await ContinuousClock().sleep(until: sleepTarget)
            } catch {
                return .cancelled
            }
        }
        return .cancelled
    }

    // MARK: - Forced Restarts (Unresponsive / Incompatible Old Local netd)

    private enum ForcedRestartProbeCheck {
        case confirmed
        case stop(AvailabilityOutcome)
    }

    func provesIncompatiblePeer(_ pid: Int32, until deadline: ContinuousClock.Instant) async -> Bool {
        guard let verifier = config.client as? any MeshIPCPeerVerifying else { return false }
        let limit = min(deadline, .now + .seconds(Self.singleProbeTimeoutSeconds))
        let timeout = Self.remainingSeconds(until: limit)
        do {
            return try await runBoundedAsync(until: limit) {
                try await verifier.verifyIncompatiblePeer(pid: pid, timeout: timeout)
            }
        } catch {
            // Includes a changed peer, a timeout and an unsupported protocol.
            // None proves an old process is still answering.
            return false
        }
    }

    private func verifyStillNeedsForcedRestart(
        for notice: NetdNotice,
        knownJobBefore: DaemonLaunchAgentJobIdentity?,
        until deadline: ContinuousClock.Instant
    ) async -> ForcedRestartProbeCheck {
        if notice == .restartPending(sessions: nil, featuresLimited: true) {
            guard let pid = knownJobBefore?.pid ?? ownedChild?.pid,
                  await provesIncompatiblePeer(pid, until: deadline) else {
                return .stop(.refused(.restartRefusedUnverifiedInstance))
            }
            return .confirmed
        }
        guard notice == .unresponsive else { return .stop(.refused(.restartRefusedStateChanged)) }
        let remaining = Self.remainingSeconds(until: deadline)
        guard remaining > 0 else { return .stop(.refused(.restartRefusedUnverifiedInstance)) }
        switch await probeReadiness(until: deadline, capSeconds: min(Self.singleProbeTimeoutSeconds, remaining / 3)) {
        case .ready(let readiness):
            await commit(readiness, knownJobBefore: knownJobBefore, until: deadline)
            return .stop(.refused(.restartRefusedStateChanged))
        case .incompatible(let error):
            await applyIncompatibleUpgrade(error, until: deadline)
            return .stop(.refused(.restartRefusedStateChanged))
        case .retryable:
            return .confirmed
        case .fatal:
            return .stop(.refused(.restartRefusedUnverifiedInstance))
        case .cancelled:
            return .stop(.cancelled)
        }
    }

    private struct RestartAborted: Error {
        let outcome: AvailabilityOutcome
    }

    private func executeManagedForcedRestart(
        notice: NetdNotice,
        expectedEpoch: UInt64,
        expectedJob: DaemonLaunchAgentJobIdentity,
        expectedSocket: AirTTYControlSocketIdentity?,
        until deadline: ContinuousClock.Instant
    ) async -> AvailabilityOutcome {
        guard isManagedEligible else { return .refused(.restartRefusedUnverifiedInstance) }
        let result = await performExclusiveSystemMutation(until: deadline) { [self] in
            let job = await boundedCurrentJobState(until: deadline)
            guard case .running(expectedJob) = job else {
                throw RestartAborted(outcome: .refused(job == .indeterminate
                    ? .restartRefusedUnverifiedInstance : .restartRefusedStateChanged))
            }
            if case .stop(let outcome) = await verifyStillNeedsForcedRestart(
                for: notice, knownJobBefore: expectedJob, until: deadline
            ) {
                throw RestartAborted(outcome: outcome)
            }
            guard !state.isShuttingDown, ContinuousClock.now < deadline,
                  state.runMode == .managed, instanceEpoch == expectedEpoch,
                  notices(for: config.currentStatus()).contains(notice),
                  AirTTYControlSocketIdentity(path: config.controlSocketPath) == expectedSocket else {
                throw RestartAborted(outcome: .refused(.restartRefusedStateChanged))
            }
            instanceEpoch &+= 1
            try await config.launchAgentController.kickstart(restarting: true)
        }
        guard !state.isShuttingDown else { return .cancelled }
        switch result {
        case .failure(let failure as RestartAborted):
            return failure.outcome
        case .failure(let error):
            if error is CancellationError { return .cancelled }
            if await boundedCurrentAgentStatus(until: deadline) == .requiresApproval {
                return await resolveManagedEligibleDaemon(until: deadline)
            }
            return .daemonError(.unableToRestartService(.from(error)), retryableForRecovery: false)
        case .success:
            snapshot.responder = nil
            snapshot.phase = .starting
            snapshot.lifecycleNotice = nil
            let outcome = await awaitManagedReadiness(knownJobBefore: nil, until: deadline)
            if case .failed(nil, _) = outcome,
               notice == .restartPending(sessions: nil, featuresLimited: true),
               state.lifecycleNotice == notice { return .staleBundleGuidance() }
            return outcome
        }
    }

    private func executeOwnedChildForcedRestart(
        notice: NetdNotice,
        expectedEpoch: UInt64,
        expectedChildID: ObjectIdentifier,
        expectedSocket: AirTTYControlSocketIdentity?,
        until deadline: ContinuousClock.Instant
    ) async -> AvailabilityOutcome {
        guard state.runMode == .withApp,
              instanceEpoch == expectedEpoch,
              let child = ownedChild,
              ObjectIdentifier(child) == expectedChildID,
              child.isRunning,
              AirTTYControlSocketIdentity(path: config.controlSocketPath) == expectedSocket else {
            return .refused(.restartRefusedStateChanged)
        }

        if case .stop(let outcome) = await verifyStillNeedsForcedRestart(
            for: notice,
            knownJobBefore: nil,
            until: deadline
        ) {
            return outcome
        }

        guard !state.isShuttingDown else { return .cancelled }
        guard ContinuousClock.now < deadline, state.runMode == .withApp,
              instanceEpoch == expectedEpoch,
              let liveChild = ownedChild,
              liveChild === child,
              ObjectIdentifier(liveChild) == expectedChildID,
              liveChild.isRunning,
              notices(for: config.currentStatus()).contains(notice),
              AirTTYControlSocketIdentity(path: config.controlSocketPath) == expectedSocket else {
            return .refused(.restartRefusedStateChanged)
        }

        expectedControlledExitChildID = expectedChildID
        defer {
            if expectedControlledExitChildID == expectedChildID {
                expectedControlledExitChildID = nil
            }
        }

        liveChild.releaseParentPipe()
        let exited = await liveChild.exit(before: deadline)
        guard !state.isShuttingDown else { return .cancelled }
        guard exited != nil || !liveChild.isRunning else {
            recordLifecycleNotice(.lockedByAnotherProcess)
            snapshot.phase = .blocked(reason: .lockedByAnotherProcess)
            return .failed(feedback: nil, retryableForRecovery: false)
        }

        return await finishExitedOwnedChildRestart(liveChild, until: deadline)
    }

    private func finishExitedOwnedChildRestart(
        _ child: SpawnedDaemonHandle,
        until deadline: ContinuousClock.Instant
    ) async -> AvailabilityOutcome {
        if clearOwnedChildIfMatching(child) {
            ownedChildServed = false
            instanceEpoch &+= 1
        }
        snapshot.responder = nil
        snapshot.phase = .checking
        snapshot.lifecycleNotice = nil
        if state.feedback?.kind == .restartRefused {
            snapshot.feedback = nil
        }
        resetActivationOpportunities()

        guard Self.remainingSeconds(until: deadline) > 0 else {
            recordLifecycleNotice(.unresponsive)
            snapshot.phase = .blocked(reason: .unresponsive)
            return .failed(feedback: nil, retryableForRecovery: true)
        }
        return await executeAvailabilityRound(AvailabilityRound(id: 0, deadline: deadline))
    }
    #endif
}
