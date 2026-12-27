import Foundation
import SSHMonCore
import SSHMonShared
import SSHMonSSHMac

#if !SSHMON_MAS
extension AirTTYNetdLifecycle {
    // MARK: - Bounded Launchd Queries & Exclusive System Mutations (§4.1 #5)

    func boundedCurrentAgentStatus(until deadline: ContinuousClock.Instant) async -> DaemonLaunchAgentStatus {
        guard Self.remainingSeconds(until: deadline) > 0 else { return .unknown }
        let controller = config.launchAgentController
        do {
            return try await runBoundedAsync(until: deadline) { @MainActor in
                await controller.currentStatus()
            }
        } catch {
            return .unknown
        }
    }

    func boundedCurrentJobState(until deadline: ContinuousClock.Instant) async -> DaemonLaunchAgentJobState {
        guard Self.remainingSeconds(until: deadline) > 0 else { return .indeterminate }
        let controller = config.launchAgentController
        do {
            return try await runBoundedAsync(until: deadline) { @MainActor in
                await controller.currentJobState()
            }
        } catch {
            return .indeterminate
        }
    }

    /// Runs a single mutating launchd call (`register` or `kickstart`) while holding
    /// exclusive ownership even if waiters hit `deadline`. Never overlaps two system
    /// mutations; if a previous mutation is still running past `deadline`, returns timeout.
    func performExclusiveSystemMutation(
        until deadline: ContinuousClock.Instant,
        operation: @escaping @MainActor () async throws -> Void
    ) async -> Result<Void, any Error> {
        guard !state.isShuttingDown, !Task.isCancelled else { return .failure(CancellationError()) }
        guard inFlightSystemMutation == nil, ContinuousClock.now < deadline else {
            return .failure(AirTTYDaemonStartupError.deadline)
        }

        let (stream, continuation) = AsyncStream<Result<Void, any Error>>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let mutationTask = Task { @MainActor [weak self] in
            let outcome: Result<Void, any Error>
            do {
                guard let self, !self.state.isShuttingDown, ContinuousClock.now < deadline else {
                    throw AirTTYDaemonStartupError.deadline
                }
                try await operation()
                outcome = .success(())
            } catch {
                outcome = .failure(error)
            }
            self?.inFlightSystemMutation = nil
            continuation.yield(outcome)
            continuation.finish()
            // A caller that timed out has left. Refresh facts, never resume its intent.
            if ContinuousClock.now >= deadline, let self, !self.state.isShuttingDown {
                self.applicationDidBecomeActive()
            }
        }
        inFlightSystemMutation = mutationTask
        return await waitForResult(stream, until: deadline, timeout: AirTTYDaemonStartupError.deadline)
    }

    // Each transition consumes one registration, one ordinary start or one
    // corroborating observation. Re-enter with fresh IPC and system facts.
    func resolveManagedEligibleDaemon(until deadline: ContinuousClock.Instant) async -> AvailabilityOutcome {
        var priorFailureRuns: Int?
        var reason: NetdDiagnosticDetail = .loginItemNotEnabled
        var serviceNotFound = false
        let controller = config.launchAgentController
        var firstObservation = true
        var pendingActivation: DaemonLaunchAgentJobState?
        while !state.isShuttingDown && !Task.isCancelled {
            guard ContinuousClock.now < deadline else { return markUnresponsive() }
            if let observed = pendingActivation {
                // A successful request and a scheduled job are both provisional.
                // Re-enter the same decision table on the next system observation.
                let nextObservation = min(deadline, .now + .seconds(Self.singleProbeTimeoutSeconds))
                let event = await waitForReadiness(observing: nil, until: nextObservation)
                if case .deadline = event, nextObservation < deadline {
                    pendingActivation = nil
                } else {
                    let observedJob: DaemonLaunchAgentJobIdentity? = if case .running(let id) = observed { id } else { nil }
                    return await finishWaitReadiness(event, knownJobBefore: observedJob, until: deadline,
                                                     onTimeout: { markUnresponsive() })
                }
            } else if !firstObservation {
                switch await probeReadiness(until: deadline) {
                case .retryable: break
                case .ready(let readiness):
                    return await commit(readiness, knownJobBefore: nil, until: deadline) == nil ? .cancelled : .ready
                case .incompatible(let error):
                    return await applyIncompatibleUpgrade(error, until: deadline)
                case .fatal(let error):
                    let detail = NetdDiagnosticDetail.from(error)
                    snapshot.phase = .blocked(reason: .transportError(detail))
                    return .daemonError(.daemonFailure(detail), retryableForRecovery: false)
                case .cancelled: return .cancelled
                }
            }
            let status = await boundedCurrentAgentStatus(until: deadline)
            guard !state.isShuttingDown, !Task.isCancelled else { return .cancelled }
            guard status != .unknown, inFlightSystemMutation == nil else {
                return await waitReadOnlyUntilDeadline(reason: .daemonStartupDeadline, until: deadline)
            }
            let changed = recordAuthorization(status)
            if firstObservation, changed {
                resetActivationOpportunities()
                handoff = .idle
            }
            firstObservation = false
            if status == .requiresApproval { snapshot.backgroundNotice = .needsBackgroundApproval }
            let needsRegistration = status == .notRegistered || status == .notFound
            let job = await boundedCurrentJobState(until: deadline)
            guard !state.isShuttingDown, !Task.isCancelled else { return .cancelled }

            // An unknown job cannot authorize another process, even after error 113.
            switch job {
            case .running:
                priorFailureRuns = nil
                snapshot.runMode = .managed
                pendingActivation = job
                continue
            case .starting:
                priorFailureRuns = nil
                snapshot.runMode = .managed
                snapshot.phase = .starting
                pendingActivation = job
                continue
            case .indeterminate:
                return await waitReadOnlyUntilDeadline(reason: .daemonStartupDeadline, until: deadline)
            case .spawnFailed(let runs, let code):
                guard code != 0, code != 76 else {
                    priorFailureRuns = nil
                    pendingActivation = job
                    continue
                }
                if let previous = priorFailureRuns {
                    guard runs >= previous else {
                        return await waitReadOnlyUntilDeadline(reason: .daemonStartupDeadline, until: deadline)
                    }
                    reason = .launchAgentJobExitCode(code)
                } else {
                    priorFailureRuns = runs
                    do { try await ContinuousClock().sleep(until: min(.now + .milliseconds(150), deadline)) }
                    catch { return .cancelled }
                    continue
                }
            case .missing, .stopped: priorFailureRuns = nil
            }

            if !registrationAttemptedInCycle && (needsRegistration ||
                (status == .enabled && (job == .missing || serviceNotFound))) {
                registrationAttemptedInCycle = true
                let result = await performExclusiveSystemMutation(until: deadline) {
                    try await controller.register()
                }
                if case .failure(let error) = result {
                    if error is AirTTYDaemonStartupError { return markUnresponsive() }
                    reason = .from(error)
                }
                priorFailureRuns = nil
                continue
            }
            if status == .enabled, job == .stopped, !managedActivationExhausted {
                guard !kickstartAttemptedInCycle else {
                    if !serviceNotFound {
                        pendingActivation = job
                        continue
                    }
                    return await useChildAfterInactiveJob(status: status, reason: reason, until: deadline)
                }
                kickstartAttemptedInCycle = true
                snapshot.runMode = .managed
                snapshot.phase = .starting
                instanceEpoch &+= 1
                let result = await performExclusiveSystemMutation(until: deadline) {
                    try await controller.kickstart(restarting: false)
                }
                guard !state.isShuttingDown, !Task.isCancelled else { return .cancelled }
                switch result {
                case .success:
                    pendingActivation = job
                    continue
                case .failure(let error) where error is AirTTYDaemonStartupError:
                    return markUnresponsive()
                case .failure(let error as AirTTYLaunchAgentStartError) where error.isServiceNotFound:
                    serviceNotFound = true
                    reason = .from(error)
                    continue
                case .failure(let error):
                    let detail = NetdDiagnosticDetail.from(error)
                    snapshot.phase = .blocked(reason: .launchFailed(detail))
                    return .daemonError(.unableToStartService(detail), retryableForRecovery: false)
                }
            }
            return await useChildAfterInactiveJob(status: status, reason: reason, until: deadline)
        }
        return .cancelled
    }

    private func useChildAfterInactiveJob(
        status: DaemonLaunchAgentStatus, reason: NetdDiagnosticDetail, until deadline: ContinuousClock.Instant
    ) async -> AvailabilityOutcome {
        managedActivationExhausted = true
        snapshot.backgroundNotice = status == .requiresApproval
            ? .needsBackgroundApproval : .backgroundUnavailable(reason: reason)
        snapshot.runMode = .withApp
        return await resolveWithAppDaemon(until: deadline)
    }

    private func markUnresponsive() -> AvailabilityOutcome {
        recordLifecycleNotice(.unresponsive)
        snapshot.phase = .blocked(reason: .unresponsive)
        return .failed(feedback: nil, retryableForRecovery: true)
    }

    private func waitReadOnlyUntilDeadline(
        reason: NetdDiagnosticDetail,
        until deadline: ContinuousClock.Instant
    ) async -> AvailabilityOutcome {
        await finishWaitReadiness(
            await waitForReadiness(observing: nil, until: deadline),
            knownJobBefore: nil,
            until: deadline,
            onTimeout: {
                snapshot.phase = .blocked(reason: .transportError(reason))
                return .daemonError(.serviceStartFailed(reason), retryableForRecovery: true)
            }
        )
    }

    func awaitManagedReadiness(
        knownJobBefore: DaemonLaunchAgentJobIdentity?,
        until deadline: ContinuousClock.Instant
    ) async -> AvailabilityOutcome {
        await finishWaitReadiness(
            await waitForReadiness(observing: nil, until: deadline),
            knownJobBefore: knownJobBefore,
            until: deadline,
            onTimeout: { markUnresponsive() }
        )
    }

    private func finishWaitReadiness(
        _ outcome: WaitReadinessOutcome,
        knownJobBefore: DaemonLaunchAgentJobIdentity?,
        until deadline: ContinuousClock.Instant,
        onTimeout: () -> AvailabilityOutcome
    ) async -> AvailabilityOutcome {
        switch outcome {
        case .ready(let readiness):
            return await commit(readiness, knownJobBefore: knownJobBefore, until: deadline) == nil ? .cancelled : .ready
        case .incompatible(let error):
            return await applyIncompatibleUpgrade(error, until: deadline)
        case .fatal(let error):
            let detail = NetdDiagnosticDetail.from(error)
            snapshot.phase = .blocked(reason: .transportError(detail))
            return .daemonError(.daemonFailure(detail), retryableForRecovery: false)
        case .cancelled:
            return .cancelled
        case .childExited, .deadline:
            return onTimeout()
        }
    }
}
#endif
