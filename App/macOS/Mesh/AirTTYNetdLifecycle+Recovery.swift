import Darwin
import Foundation
import SSHMonCore
import SSHMonShared
import SSHMonSSHMac

extension AirTTYNetdLifecycle {
    struct ProbeOrigin: Equatable, Sendable {
        let sequence: UInt64
        #if !SSHMON_MAS
        let socket: AirTTYControlSocketIdentity?
        #endif
    }

    struct ReadinessObservation {
        let origin: ProbeOrigin
        let status: MeshDaemonStatus
        let instanceID: String
    }

    struct UpgradeObservation {
        let origin: ProbeOrigin
        let error: AirTTYConnError
    }

    enum ProbeOutcome {
        case ready(ReadinessObservation)
        case incompatible(UpgradeObservation)
        case retryable(any Error)
        case fatal(any Error)
        case cancelled
    }

    // MARK: - Duration & Deadline Helpers

    static func durationSeconds(_ duration: Duration) -> TimeInterval {
        let parts = duration.components
        return Double(parts.seconds) + Double(parts.attoseconds) / 1e18
    }

    static func remainingSeconds(until deadline: ContinuousClock.Instant) -> TimeInterval {
        let remaining = ContinuousClock.now.duration(to: deadline)
        guard remaining > .zero else { return 0 }
        return durationSeconds(remaining)
    }

    // MARK: - Single Readiness Probe

    // A cached incompatibility and its fresh hello are one observation.
    // Never issue a new sequence on behalf of an obsolete response.
    func probeReadiness(
        until deadline: ContinuousClock.Instant,
        capSeconds: TimeInterval = AirTTYNetdLifecycle.singleProbeTimeoutSeconds
    ) async -> ProbeOutcome {
        guard !state.isShuttingDown, !Task.isCancelled else { return .cancelled }
        nextProbeSequence &+= 1
        #if SSHMON_MAS
        let origin = ProbeOrigin(sequence: nextProbeSequence)
        #else
        let origin = ProbeOrigin(sequence: nextProbeSequence, socket: AirTTYControlSocketIdentity(path: config.controlSocketPath))
        #endif
        let client = config.client
        var renegotiated = false
        while true {
            let limit = min(deadline, .now + .seconds(capSeconds))
            let timeout = Self.remainingSeconds(until: limit)
            guard timeout > 0 else { return .retryable(MeshIPCError.timedOut) }
            do {
                if renegotiated {
                    try await runBoundedAsync(until: limit) {
                        try await client.renegotiateControl(timeout: timeout)
                    }
                    if let invalid = invalidation(of: origin) { return invalid }
                }
                let remaining = Self.remainingSeconds(until: limit)
                let result = try await runBoundedAsync(until: limit) {
                    try await client.readiness(timeout: remaining)
                }
                if let invalid = invalidation(of: origin) { return invalid }
                return .ready(ReadinessObservation(origin: origin, status: result.status, instanceID: result.instanceID))
            } catch {
                if let invalid = invalidation(of: origin) { return invalid }
                guard let failure = error as? AirTTYConnError, failure.code == .upgradeRequired else {
                    return classifyProbeError(error)
                }
                switch failure.upgrade?.target {
                case .localNetd where !renegotiated:
                    renegotiated = true
                    continue
                case .localNetd, .app:
                    return .incompatible(UpgradeObservation(origin: origin, error: failure))
                case .peerNetd, .server, nil:
                    return .fatal(failure)
                }
            }
        }
    }

    private func invalidation(of origin: ProbeOrigin) -> ProbeOutcome? {
        guard !state.isShuttingDown, !Task.isCancelled,
              origin.sequence > lastCommittedProbeSequence else { return .cancelled }
        #if !SSHMON_MAS
        if origin.socket != AirTTYControlSocketIdentity(path: config.controlSocketPath) {
            return .retryable(MeshIPCError.daemonUnavailable)
        }
        #endif
        return nil
    }

    private func accept(_ origin: ProbeOrigin) -> Bool {
        guard invalidation(of: origin) == nil else { return false }
        lastCommittedProbeSequence = origin.sequence
        return true
    }

    private func classifyProbeError(_ error: any Error) -> ProbeOutcome {
        if error is CancellationError {
            return (Task.isCancelled || state.isShuttingDown) ? .cancelled : .retryable(MeshIPCError.timedOut)
        }
        switch MeshIPCClient.classify(error) {
        case .transient, .timedOut:
            return .retryable(error)
        case .peerRejected, .fatal, nil:
            return .fatal(error)
        }
    }

    func runBoundedAsync<T: Sendable>(
        until deadline: ContinuousClock.Instant,
        operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        try Task.checkCancellation()
        guard ContinuousClock.now < deadline else { throw MeshIPCError.timedOut }
        let (stream, sender) = AsyncStream<Result<T, any Error>>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let worker = Task {
            defer { sender.finish() }
            do { sender.yield(.success(try await operation())) }
            catch { sender.yield(.failure(error)) }
        }
        defer { worker.cancel() }
        return try await waitForResult(stream, until: deadline, timeout: MeshIPCError.timedOut).get()
    }

    /// Only the subscription joins this scope. An uncancellable system API
    /// must not keep an expired caller alive.
    func waitForResult<T: Sendable>(
        _ stream: AsyncStream<Result<T, any Error>>,
        until deadline: ContinuousClock.Instant, timeout: any Error
    ) async -> Result<T, any Error> {
        await withTaskGroup(of: Result<T, any Error>.self) { group in
            group.addTask {
                var iterator = stream.makeAsyncIterator()
                return await iterator.next() ?? .failure(CancellationError())
            }
            group.addTask {
                do {
                    try await ContinuousClock().sleep(until: deadline)
                    return .failure(timeout)
                } catch { return .failure(error) }
            }
            defer { group.cancelAll() }
            return await group.next() ?? .failure(CancellationError())
        }
    }

    // MARK: - Single Status Refresh (Link Up / Revision)

    func readDaemonStatusOnce() async -> Bool {
        guard !state.isShuttingDown, !Task.isCancelled else { return false }
        let deadline = ContinuousClock.now + .seconds(3)
        switch await probeReadiness(until: deadline, capSeconds: 3) {
        case .ready(let readiness):
            guard !state.isShuttingDown, !Task.isCancelled else { return false }
            let knownJob: DaemonLaunchAgentJobIdentity? = if case .managedLaunchAgent(let id) = state.ownership {
                id
            } else {
                nil
            }
            return await commit(readiness, knownJobBefore: knownJob, until: deadline) != nil
        case .incompatible(let error):
            guard !state.isShuttingDown, !Task.isCancelled else { return false }
            if case .cancelled = await applyIncompatibleUpgrade(error, until: deadline) { return false }
            config.markDaemonUnreachable()
            return false
        case .cancelled:
            return false
        case .fatal, .retryable:
            guard !state.isShuttingDown, !Task.isCancelled else { return false }
            config.markDaemonUnreachable()
            return false
        }
    }

    // MARK: - Ownership Proof & Status Adoption (§3)

    private func verifyOwnership(
        of readiness: ReadinessObservation,
        knownJobBefore: DaemonLaunchAgentJobIdentity?,
        until deadline: ContinuousClock.Instant
    ) async -> NetdServiceOwnership {
        if config.usesInProcessEngine {
            return .external
        }
        let pid = readiness.status.pid
        if pid > 0, let child = ownedChild, child.matchesUnreapedPeer(pid: Int32(exactly: pid) ?? -1) {
            return .ownedChild(pid: child.pid)
        }
        #if !SSHMON_MAS
        if pid > 0, isManagedEligible {
            // Proving persistence must never consume the business deadline.
            let proofLimit = min(deadline, ContinuousClock.now + .milliseconds(300))
            let jobAfter = await boundedCurrentJobState(until: proofLimit)
            guard case .running(let afterID) = jobAfter, Int(afterID.pid) == pid else {
                return .external
            }
            if knownJobBefore == afterID {
                return .managedLaunchAgent(afterID)
            }
            if Self.remainingSeconds(until: proofLimit) > 0,
               case .ready(let confirmed) = await probeReadiness(until: proofLimit),
               confirmed.instanceID == readiness.instanceID,
               confirmed.status.pid == pid {
                let jobConfirm = await boundedCurrentJobState(until: proofLimit)
                if case .running(let confirmedID) = jobConfirm, confirmedID == afterID {
                    return .managedLaunchAgent(afterID)
                }
            }
        }
        #endif
        return .external
    }

    /// Every readiness path commits the very same observation it began with.
    /// A replacement socket, newer business response, or shutdown revokes it.
    @discardableResult
    func commit(
        _ readiness: ReadinessObservation, knownJobBefore: DaemonLaunchAgentJobIdentity?,
        until deadline: ContinuousClock.Instant
    ) async -> NetdServiceOwnership? {
        guard invalidation(of: readiness.origin) == nil else { return nil }
        let ownership = await verifyOwnership(of: readiness, knownJobBefore: knownJobBefore, until: deadline)
        guard accept(readiness.origin) else { return nil }
        if state.activeInstanceID != readiness.instanceID {
            instanceEpoch &+= 1
        }
        snapshot.responder = Responder(
            origin: readiness.origin, instanceID: readiness.instanceID, pid: readiness.status.pid, ownership: ownership
        )
        switch ownership {
        case .managedLaunchAgent:
            snapshot.backgroundNotice = nil
            resetActivationOpportunities()
            handoff = .idle
        case .ownedChild:
            ownedChildServed = true
            withAppLaunchExhausted = false
        case .external:
            break
        }
        snapshot.runMode = state.responder?.mode
        snapshot.lifecycleNotice = nil
        snapshot.feedback = nil
        snapshot.phase = .ready
        config.applyAdoptedStatus(readiness.status)
        return ownership
    }

    func resetActivationOpportunities() {
        registrationAttemptedInCycle = false
        kickstartAttemptedInCycle = false
        managedActivationExhausted = false
        withAppLaunchExhausted = false
    }

    // MARK: - Unified Availability Round Entry (§4.1–4.2)

    func executeAvailabilityRound(_ round: AvailabilityRound) async -> AvailabilityOutcome {
        // Invalidation belongs to an observation. The round and its waiters
        // survive a newer status until their original deadline.
        while !Task.isCancelled && !state.isShuttingDown {
            let revision = lastCommittedProbeSequence
            let result = await evaluateAvailability(until: round.deadline)
            guard case .cancelled = result, !Task.isCancelled, !state.isShuttingDown else { return result }
            guard ContinuousClock.now < round.deadline else {
                return .daemonError(.serviceStartFailed(.daemonStartupDeadline), retryableForRecovery: true)
            }
            // A newer verified response is sufficient. A business reply has
            // no instance proof, so obtain one without replaying the write.
            guard lastCommittedProbeSequence != revision, state.isReady, let responder = state.responder,
                  responder.origin.sequence == lastCommittedProbeSequence,
                  config.currentStatus().running else { continue }
            #if !SSHMON_MAS
            guard responder.origin.socket == AirTTYControlSocketIdentity(path: config.controlSocketPath) else {
                continue
            }
            #endif
            return .ready
        }
        return .cancelled
    }

    func evaluateAvailability(until deadline: ContinuousClock.Instant) async -> AvailabilityOutcome {
        guard !config.isDemo else { return .ready }
        guard !state.isShuttingDown else { return .cancelled }

        if !state.isReady {
            snapshot.phase = .checking
        }

        let knownJobBefore: DaemonLaunchAgentJobIdentity? = if case .managedLaunchAgent(let id) = state.ownership {
            id
        } else {
            nil
        }

        let initialError: any Error
        switch await probeReadiness(until: deadline) {
        case .ready(let readiness):
            guard !state.isShuttingDown else { return .cancelled }
            guard let ownership = await commit(readiness, knownJobBefore: knownJobBefore, until: deadline) else {
                return .cancelled
            }
            if isManagedEligible, ownership == .external, reconciliation == nil {
                reconciliation = Task { [weak self] in
                    guard let self else { return }
                    defer { self.reconciliation = nil }
                    await self.reconcileBackgroundStatusForLiveService(ownership: ownership, until: deadline)
                }
            }
            return .ready
        case .incompatible(let error):
            guard !state.isShuttingDown else { return .cancelled }
            return await applyIncompatibleUpgrade(error, until: deadline)
        case .fatal(let error):
            guard !state.isShuttingDown else { return .cancelled }
            let detail = NetdDiagnosticDetail.from(error)
            snapshot.phase = .blocked(reason: .transportError(detail))
            return .daemonError(.daemonFailure(detail), retryableForRecovery: false)
        case .cancelled:
            return .cancelled
        case .retryable(let error):
            initialError = error
        }

        if config.usesInProcessEngine {
            let detail = NetdDiagnosticDetail.from(initialError)
            snapshot.phase = .blocked(reason: .transportError(detail))
            return .daemonError(.daemonFailure(detail), retryableForRecovery: false)
        }

        #if SSHMON_MAS
        snapshot.runMode = .attachOnly
        snapshot.phase = .blocked(reason: .transportError(.connectionServiceUnavailable))
        return .daemonError(.daemonFailure(.connectionServiceUnavailable), retryableForRecovery: false)
        #else
        guard config.autoLaunchDaemon else {
            snapshot.runMode = .attachOnly
            let detail = NetdDiagnosticDetail.from(initialError)
            snapshot.phase = .blocked(reason: .transportError(detail))
            return .daemonError(.daemonFailure(detail), retryableForRecovery: true)
        }

        guard isManagedEligible else {
            snapshot.backgroundNotice = nil
            snapshot.runMode = .withApp
            return await resolveWithAppDaemon(until: deadline)
        }

        if let child = ownedChild, child.isRunning {
            snapshot.runMode = .withApp
            return await observeOwnedChildReadiness(child, logStartOffset: nil, until: deadline)
        }

        return await resolveManagedEligibleDaemon(until: deadline)
        #endif
    }

    @discardableResult
    func applyIncompatibleUpgrade(
        _ observation: UpgradeObservation,
        until deadline: ContinuousClock.Instant
    ) async -> AvailabilityOutcome {
        var mode: NetdRunMode = .attachOnly
        #if !SSHMON_MAS
        if observation.error.upgrade?.target == .localNetd {
            if let child = ownedChild, child.isRunning {
                mode = .withApp
            } else if isManagedEligible, await boundedCurrentAgentStatus(until: deadline) == .enabled {
                mode = .managed
            }
        }
        #endif
        guard accept(observation.origin) else { return .cancelled }
        if observation.error.upgrade?.target == .localNetd { snapshot.runMode = mode }
        _ = presentIncompatibleNetd(observation.error)
        return .failed(feedback: nil, retryableForRecovery: false)
    }

    // MARK: - Recovery Backoff & Link Down Ordering (§4.4)

    func handleDaemonLinkDown() {
        guard !config.isDemo, !state.isShuttingDown, !config.usesInProcessEngine else { return }
        #if !SSHMON_MAS
        if let child = ownedChild, child.isRunning, ownedChildServed {
            guard linkDownGraceTask == nil else { return }
            linkDownGraceTask = Task { @MainActor [weak self, child] in
                defer { self?.linkDownGraceTask = nil }
                _ = await child.exit(before: .now + .milliseconds(350))
                guard let self, !self.state.isShuttingDown, !Task.isCancelled else { return }
                guard self.ownedChild === child, child.isRunning else { return }
                self.scheduleRecovery(from: 1)
            }
            return
        }
        #endif
        if state.isHandoffInProgress { return }
        scheduleRecovery(from: 1)
    }

    func scheduleRecovery(from step: Int) {
        guard !config.isDemo, !state.isShuttingDown, !config.usesInProcessEngine, recoveryTask == nil else { return }
        let wait = config.recoveryDelay
        recoveryTask = Task { @MainActor [weak self] in
            var step = step
            while !Task.isCancelled {
                let pause = Self.recoveryBackoff[min(step, Self.recoveryBackoff.count - 1)]
                if pause > .zero {
                    do { try await wait(pause) } catch { break }
                }
                guard let self, !self.state.isShuttingDown, !Task.isCancelled else { break }
                let round = self.obtainAvailabilityRound()
                let outcome = await self.awaitAvailabilityRound(round)
                guard !self.state.isShuttingDown, !Task.isCancelled else { break }
                switch outcome {
                case .ready, .cancelled:
                    break
                case .failed(_, let retryable):
                    _ = self.applyAvailabilityOutcome(outcome, silent: false)
                    if !retryable { break }
                    step += 1
                    continue
                }
                break
            }
            if !Task.isCancelled, let self {
                self.recoveryTask = nil
            }
        }
    }

    func cancelDaemonRecovery() {
        recoveryTask?.cancel()
        recoveryTask = nil
    }
}
