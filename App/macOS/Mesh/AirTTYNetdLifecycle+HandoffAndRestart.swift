import Foundation
import SSHMonCore
import SSHMonShared
import SSHMonSSHMac

extension AirTTYNetdLifecycle {
    // MARK: - Background Registration Reconciliation & App Activation (§4.1 #2, §4.3, §5.1–5.2)

    func reconcileBackgroundStatusForLiveService(
        ownership: NetdServiceOwnership,
        until deadline: ContinuousClock.Instant
    ) async {
        #if !SSHMON_MAS
        guard isManagedEligible, !state.isShuttingDown else { return }
        switch ownership {
        case .managedLaunchAgent:
            return
        case .ownedChild, .external:
            guard state.backgroundNotice == nil && !managedActivationExhausted else { return }
            let agentStatus = await boundedCurrentAgentStatus(until: deadline)
            recordAuthorization(agentStatus)
            if agentStatus == .requiresApproval {
                snapshot.backgroundNotice = .needsBackgroundApproval
            } else if (agentStatus == .notRegistered || agentStatus == .notFound) && !registrationAttemptedInCycle {
                registrationAttemptedInCycle = true
                let registerResult = await performExclusiveSystemMutation(until: deadline) {
                    try await self.config.launchAgentController.register()
                }
                let after = await boundedCurrentAgentStatus(until: deadline)
                recordAuthorization(after)
                if after == .requiresApproval {
                    snapshot.backgroundNotice = .needsBackgroundApproval
                } else if case .failure(let error) = registerResult, !(error is AirTTYDaemonStartupError), after != .enabled {
                    snapshot.backgroundNotice = .backgroundUnavailable(reason: .from(error))
                }
            }
        }
        #endif
    }

    func executeApplicationDidBecomeActive() async {
        guard !config.isDemo, !state.isShuttingDown else { return }
        #if !SSHMON_MAS
        if case .blocked(reason: .incompatibleLocalNetd) = state.phase {
            let deadline = ContinuousClock.now + config.startupTimeout
            if case .ready(let readiness) = await probeReadiness(until: deadline) {
                await commit(readiness, knownJobBefore: nil, until: deadline)
                return
            }
        }

        guard isManagedEligible else { return }
        let deadline = ContinuousClock.now + config.startupTimeout
        let agentStatus = await boundedCurrentAgentStatus(until: deadline)
        guard !state.isShuttingDown else { return }

        let authorizationChanged = recordAuthorization(agentStatus)
        if authorizationChanged {
            resetActivationOpportunities()
            handoff = .idle
        }

        if agentStatus == .requiresApproval {
            snapshot.backgroundNotice = .needsBackgroundApproval
            return
        }

        guard agentStatus == .enabled else { return }

        if let child = ownedChild, child.isRunning, ownedChildServed {
            guard handoff != .attempted, handoff != .waitingForIdle else { return }
            await prepareManagedCandidateForHandoff(until: deadline)
            return
        }

        if authorizationChanged, !state.isReady {
            let round = AvailabilityRound(id: 0, deadline: deadline)
            _ = await executeAvailabilityRound(round)
        }
        #endif
    }

    func executeRetryBackground() async -> AvailabilityOutcome {
        guard !config.isDemo, !state.isShuttingDown else { return .cancelled }
        let deadline = ContinuousClock.now + config.startupTimeout
        resetActivationOpportunities()
        handoff = .idle

        #if !SSHMON_MAS
        guard isManagedEligible else {
            let round = AvailabilityRound(id: 0, deadline: deadline)
            return await executeAvailabilityRound(round)
        }

        if let child = ownedChild, child.isRunning, ownedChildServed {
            var agentStatus = await boundedCurrentAgentStatus(until: deadline)
            recordAuthorization(agentStatus)

            if agentStatus == .notRegistered || agentStatus == .notFound {
                registrationAttemptedInCycle = true
                let registerResult = await performExclusiveSystemMutation(until: deadline) {
                    try await self.config.launchAgentController.register()
                }
                agentStatus = await boundedCurrentAgentStatus(until: deadline)
                recordAuthorization(agentStatus)
                if case .failure(let error) = registerResult {
                    if agentStatus == .requiresApproval {
                        snapshot.backgroundNotice = .needsBackgroundApproval
                    } else if !(error is AirTTYDaemonStartupError), agentStatus != .enabled {
                        snapshot.backgroundNotice = .backgroundUnavailable(reason: .from(error))
                    }
                    return .ready
                }
            }

            switch agentStatus {
            case .requiresApproval:
                snapshot.backgroundNotice = .needsBackgroundApproval
                return .ready
            case .notRegistered, .notFound, .unsupportedInSandbox:
                snapshot.backgroundNotice = .backgroundUnavailable(reason: .loginItemNotEnabled)
                return .ready
            case .unknown:
                return .ready
            case .enabled:
                await prepareManagedCandidateForHandoff(until: deadline)
                return .ready
            }
        }
        #endif

        let round = AvailabilityRound(id: 0, deadline: deadline)
        return await executeAvailabilityRound(round)
    }

    // MARK: - With-App → Managed Handoff (§5.2)

    func schedulePendingHandoffIfEligible() {
        #if !SSHMON_MAS
        guard !config.isDemo,
              !state.isShuttingDown,
              isManagedEligible,
              state.runMode == .withApp,
              let child = ownedChild,
              child.isRunning,
              ownedChildServed,
              case .ownedChild = state.ownership,
              !isAuthenticationSubmissionActive,
              case .pending = handoff,
              config.currentStatus().activePTYCount == 0 else { return }
        enqueueOperation(.handoffToManaged)
        #endif
    }

    #if !SSHMON_MAS
    private func prepareManagedCandidateForHandoff(until deadline: ContinuousClock.Instant) async {
        var jobState = await boundedCurrentJobState(until: deadline)
        guard !state.isShuttingDown else { return }

        if case .missing = jobState, !registrationAttemptedInCycle {
            registrationAttemptedInCycle = true
            _ = await performExclusiveSystemMutation(until: deadline) {
                try await self.config.launchAgentController.register()
            }
            jobState = await boundedCurrentJobState(until: deadline)
        }

        if case .stopped = jobState, !kickstartAttemptedInCycle {
            kickstartAttemptedInCycle = true
            _ = await performExclusiveSystemMutation(until: deadline) {
                try await self.config.launchAgentController.kickstart(restarting: false)
            }
            jobState = await boundedCurrentJobState(until: deadline)
        }

        switch jobState {
        case .running(let candidate) where candidate.pid != ownedChild?.pid:
            handoff = .pending(candidate)
            if config.currentStatus().activePTYCount == 0 && !isAuthenticationSubmissionActive {
                await executeHandoffToManaged(until: deadline)
            }
        case .spawnFailed(_, let code) where code != 0 && code != 76:
            snapshot.backgroundNotice = .backgroundUnavailable(reason: .launchAgentJobExitCode(code))
        default:
            break
        }
    }
    #endif

    func executeHandoffToManaged(until deadline: ContinuousClock.Instant) async {
        #if !SSHMON_MAS
        guard !state.isShuttingDown,
              isManagedEligible,
              state.runMode == .withApp,
              let child = ownedChild,
              child.isRunning,
              ownedChildServed,
              case .ownedChild(let childPID) = state.ownership,
              child.pid == childPID,
              case .pending(let candidateJob) = handoff else {
            return
        }
        guard !isAuthenticationSubmissionActive, config.currentStatus().activePTYCount == 0 else {
            return
        }

        let agentStatus = await boundedCurrentAgentStatus(until: deadline)
        recordAuthorization(agentStatus)
        guard agentStatus == .enabled else {
            if agentStatus == .requiresApproval {
                snapshot.backgroundNotice = .needsBackgroundApproval
            }
            handoff = .idle
            return
        }

        guard case .running(candidateJob) = await boundedCurrentJobState(until: deadline),
              ownedChild === child, child.isRunning else {
            handoff = .idle
            return
        }

        guard !state.isShuttingDown,
              !isAuthenticationSubmissionActive,
              config.currentStatus().activePTYCount == 0 else {
            return
        }

        // Leave part of this same operation for recovering the child when
        // the system candidate never answers after taking the lock.
        let now = ContinuousClock.now
        guard now < deadline else { return }
        let transferDeadline = now + now.duration(to: deadline) / 2
        snapshot.isHandoffInProgress = true
        handoff = .attempted
        let childID = ObjectIdentifier(child)
        expectedControlledExitChildID = childID
        defer {
            snapshot.isHandoffInProgress = false
            if expectedControlledExitChildID == childID {
                expectedControlledExitChildID = nil
            }
        }

        let restartTimeout = min(5, Self.remainingSeconds(until: transferDeadline))
        var responseUncertain = false
        do {
            try await config.client.restart(
                confirmedSessions: [],
                verifyingPeer: { peerPID in
                    child.matchesUnreapedPeer(pid: peerPID)
                },
                timeout: restartTimeout
            )
        } catch MeshIPCError.sessionsChanged {
            handoff = .waitingForIdle
            return
        } catch {
            switch MeshIPCClient.classify(error) {
            case .peerRejected:
                return
            case .transient, .timedOut:
                responseUncertain = true
            case .fatal, nil:
                return
            }
        }

        let exitWaitDeadline = responseUncertain ? min(transferDeadline, .now + .seconds(2)) : transferDeadline
        let exited = await child.exit(before: exitWaitDeadline)
        guard !state.isShuttingDown else { return }

        if exited == nil && child.isRunning {
            if case .ready(let stillChild) = await probeReadiness(until: deadline),
               child.matchesUnreapedPeer(pid: Int32(exactly: stillChild.status.pid) ?? -1) {
                await commit(stillChild, knownJobBefore: nil, until: deadline)
            }
            return
        }

        _ = clearOwnedChildIfMatching(child)
        ownedChildServed = false
        instanceEpoch &+= 1

        switch await waitForReadiness(observing: nil, until: transferDeadline) {
        case .ready(let readiness):
            await commit(readiness, knownJobBefore: candidateJob, until: deadline)
            return
        case .incompatible(let error):
            await applyIncompatibleUpgrade(error, until: deadline)
            return
        case .fatal(let error):
            let detail = NetdDiagnosticDetail.from(error)
            snapshot.phase = .blocked(reason: .transportError(detail))
            snapshot.feedback = NetdLifecycleFeedback(kind: .daemonError, content: .daemonFailure(detail))
            return
        case .cancelled:
            return
        case .childExited, .deadline:
            withAppLaunchExhausted = false
            let outcome = await resolveWithAppDaemon(until: deadline)
            _ = applyAvailabilityOutcome(outcome, silent: false)
        }
        #endif
    }
}
