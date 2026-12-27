import Darwin
import Foundation
import Observation
import SSHMonCore
import SSHMonShared
import SSHMonSSHMac

/// Sole application-level owner of macOS netd lifecycle, availability recovery,
/// background registration repair, with-App → managed handoff, and verified
/// user restarts (NETD-login design §2–5).
///
/// External consumers read only `state` (or projections on `MeshDaemonController`).
@MainActor
@Observable
final class AirTTYNetdLifecycle {
    static let singleProbeTimeoutSeconds: TimeInterval = 1.2
    static let recoveryBackoff: [Duration] = [
        .zero, .seconds(1), .seconds(2), .seconds(5), .seconds(10), .seconds(30)
    ]

    /// The single read-only lifecycle snapshot exposed to observers and projections.
    var state: State { snapshot }
    var snapshot = State()

    @ObservationIgnored let config: Configuration
    private var activeChild: SpawnedDaemonHandle?
    @ObservationIgnored var ownedChildServed = false
    @ObservationIgnored var instanceEpoch: UInt64 = 0
    @ObservationIgnored var nextProbeSequence: UInt64 = 0
    @ObservationIgnored var lastCommittedProbeSequence: UInt64 = 0
    @ObservationIgnored private var nextOpID: UInt64 = 0
    @ObservationIgnored private var operationQueue: [QueuedOperation] = []
    @ObservationIgnored private var isProcessingQueue = false
    @ObservationIgnored private var activeOperationTask: Task<Void, Never>?
    @ObservationIgnored private var currentAvailabilityRound: AvailabilityRound?
    @ObservationIgnored var reconciliation: Task<Void, Never>?
    @ObservationIgnored var inFlightSystemMutation: Task<Void, Never>?
    @ObservationIgnored var recoveryTask: Task<Void, Never>?
    @ObservationIgnored var statusRefreshTask: Task<Bool, Never>?
    @ObservationIgnored var pendingStatusRefresh: PendingStatusRefresh?
    @ObservationIgnored var bootstrappedEpoch: String?
    @ObservationIgnored var linkDownGraceTask: Task<Void, Never>?
    private var authenticationSubmissionCount = 0

    // Activation & handoff opportunity state (held in memory only, never persisted).
    @ObservationIgnored private var lastObservedAgentStatus: DaemonLaunchAgentStatus?

    @discardableResult
    func recordAuthorization(_ status: DaemonLaunchAgentStatus) -> Bool {
        guard status != .unknown else { return false }
        let previous = lastObservedAgentStatus
        lastObservedAgentStatus = status
        return previous.map { $0 != status } ?? (status == .enabled)
    }
    @ObservationIgnored var registrationAttemptedInCycle = false
    @ObservationIgnored var kickstartAttemptedInCycle = false
    @ObservationIgnored var managedActivationExhausted = false
    @ObservationIgnored var withAppLaunchExhausted = false
    enum Handoff: Equatable {
        case idle
        case pending(DaemonLaunchAgentJobIdentity)
        case waitingForIdle
        case attempted
    }
    @ObservationIgnored var handoff: Handoff = .idle
    @ObservationIgnored var expectedControlledExitChildID: ObjectIdentifier?

    init(configuration: Configuration) {
        self.config = configuration
    }

    deinit {
        reconciliation?.cancel()
        activeOperationTask?.cancel()
        recoveryTask?.cancel()
        statusRefreshTask?.cancel()
        linkDownGraceTask?.cancel()
    }

    var ownedChild: SpawnedDaemonHandle? {
        return activeChild
    }

    var isManagedEligible: Bool {
        #if SSHMON_MAS
        return false
        #else
        guard !config.isDemo,
              !config.usesInProcessEngine,
              config.autoLaunchDaemon,
              !config.usesCustomPaths,
              !config.dataRoot.isOverridden else {
            return false
        }
        return config.launchAgentController.isPlistBundled
        #endif
    }

    var isAuthenticationSubmissionActive: Bool {
        authenticationSubmissionCount > 0
    }

    // MARK: - Frozen Controller Entry Points

    @discardableResult
    func requireDaemon(silent: Bool = false) async -> Bool {
        guard !config.isDemo else { return true }
        guard !state.isShuttingDown, !Task.isCancelled else { return false }

        let round = obtainAvailabilityRound()
        let outcome = await awaitAvailabilityRound(round)
        return applyAvailabilityOutcome(outcome, silent: silent)
    }

    func applicationDidBecomeActive() {
        guard !config.isDemo, !state.isShuttingDown else { return }
        enqueueOperation(.activeCheck)
    }

    func beginAuthenticationSubmission() {
        authenticationSubmissionCount += 1
    }

    func endAuthenticationSubmission() {
        guard authenticationSubmissionCount > 0 else {
            assertionFailure("endAuthenticationSubmission() called without a matching beginAuthenticationSubmission()")
            authenticationSubmissionCount = 0
            return
        }
        authenticationSubmissionCount -= 1
        if authenticationSubmissionCount == 0 {
            schedulePendingHandoffIfEligible()
        }
    }

    // MARK: - Feedback & Explicit User Actions

    func setFeedback(_ kind: NetdLifecycleFeedback.Kind, content: NetdLifecycleFeedback.Content) {
        guard !state.isShuttingDown else { return }
        snapshot.feedback = NetdLifecycleFeedback(kind: kind, content: content)
    }

    func clearFeedback() {
        snapshot.feedback = nil
    }

    func openLoginItemsSettings() {
        config.launchAgentController.openLoginItemsSettings()
    }

    @discardableResult
    func retryBackgroundRegistration() async -> Bool {
        guard !config.isDemo, !state.isShuttingDown else { return config.isDemo }
        let outcome = await withCheckedContinuation { continuation in
            enqueueOperation(.retryBackground(continuation))
        }
        return applyAvailabilityOutcome(outcome, silent: false)
    }

    func adoptStatusFromBusinessCall(_ reachable: MeshDaemonStatus) {
        guard !state.isShuttingDown else { return }
        nextProbeSequence &+= 1
        lastCommittedProbeSequence = nextProbeSequence
        // Business responses carry no instance ID. A different responder
        // invalidates the proof and requests a fresh, verified status.
        if let verified = state.responder, reachable.pid > 0, verified.pid != reachable.pid {
            instanceEpoch &+= 1
            snapshot.responder = nil
            snapshot.runMode = .attachOnly
            snapshot.phase = .checking
            _ = requestStatusRefresh()
        }
        if state.feedback?.kind == .daemonError { snapshot.feedback = nil }
        config.applyAdoptedStatus(reachable)
    }

    func observeActivePTYCount(previous: Int, current: Int) {
        guard !config.isDemo, !state.isShuttingDown, previous > 0, current == 0,
              case .ownedChild = state.ownership else { return }
        switch handoff {
        case .attempted: return
        case .pending: schedulePendingHandoffIfEligible()
        case .idle, .waitingForIdle:
            handoff = .idle
            applicationDidBecomeActive()
        }
    }

    // MARK: - Link & Status Refresh Coordination

    func handleLinkUpdate(
        link: AirTTYDaemonLink,
        linkChanged: Bool,
        statusRevisionChanged: Bool
    ) {
        guard !config.isDemo, !state.isShuttingDown else { return }
        switch link {
        case .down where linkChanged && !config.usesInProcessEngine:
            handleDaemonLinkDown()
        case .up(let epoch) where linkChanged:
            cancelDaemonRecovery()
            linkDownGraceTask?.cancel()
            linkDownGraceTask = nil
            _ = requestStatusRefresh(bootstrapEpoch: epoch)
        case .up(let epoch) where statusRevisionChanged:
            _ = requestStatusRefresh(bootstrapEpoch: epoch)
        default:
            break
        }
    }

    func stopObservingLinkState() {
        pendingStatusRefresh = nil
        bootstrappedEpoch = nil
        statusRefreshTask?.cancel()
        linkDownGraceTask?.cancel()
        linkDownGraceTask = nil
    }

    @discardableResult
    func refreshStatusSilently() async -> Bool {
        guard !config.isDemo, !state.isShuttingDown, !Task.isCancelled else { return false }
        return await requestStatusRefresh().value
    }

    @discardableResult
    func requestStatusRefresh(bootstrapEpoch: String? = nil) -> Task<Bool, Never> {
        var pending = pendingStatusRefresh ?? PendingStatusRefresh()
        if let bootstrapEpoch { pending.bootstrapEpoch = bootstrapEpoch }
        pendingStatusRefresh = pending

        let previous = statusRefreshTask
        if let previous, !previous.isCancelled { return previous }
        let task = Task { @MainActor [weak self] in
            _ = await previous?.value
            defer { if !Task.isCancelled { self?.statusRefreshTask = nil } }
            var refreshed = false
            while let self, !self.state.isShuttingDown, !Task.isCancelled, let pending = self.pendingStatusRefresh {
                self.pendingStatusRefresh = nil
                refreshed = await self.readDaemonStatusOnce()
                guard !self.state.isShuttingDown, !Task.isCancelled else { break }
                if refreshed, let epoch = pending.bootstrapEpoch, epoch != self.bootstrappedEpoch {
                    self.bootstrappedEpoch = epoch
                    await self.config.finishLinkBootstrap(epoch)
                }
            }
            return refreshed
        }
        statusRefreshTask = task
        return task
    }

    // MARK: - Child Handle Management

    func setOwnedChild(_ child: SpawnedDaemonHandle?) {
        activeChild = child
        if child == nil {
            ownedChildServed = false
        }
    }

    func clearOwnedChildIfMatching(_ child: SpawnedDaemonHandle) -> Bool {
        guard activeChild === child else { return false }
        activeChild = nil
        ownedChildServed = false
        handoff = .idle
        return true
    }

    // MARK: - Serialized Operation Queue & Coalescing

    func obtainAvailabilityRound() -> AvailabilityRound {
        if let existing = currentAvailabilityRound, existing.result == nil {
            return existing
        }
        nextOpID &+= 1
        let round = AvailabilityRound(id: nextOpID, deadline: .now + config.startupTimeout)
        currentAvailabilityRound = round
        round.expiry = Task { [weak self, weak round] in
            guard let round else { return }
            do { try await ContinuousClock().sleep(until: round.deadline) }
            catch { return }
            guard let self, !self.state.isShuttingDown, round.result == nil else { return }
            self.finishAvailabilityRound(round, outcome: .daemonError(.daemonFailure(.daemonStartupDeadline)))
        }
        enqueueOperation(.availability(round))
        return round
    }

    func enqueueOperation(_ operation: QueuedOperation) {
        guard !state.isShuttingDown else {
            cancelQueuedOperation(operation)
            return
        }
        if case .activeCheck = operation,
           operationQueue.contains(where: { if case .activeCheck = $0 { return true }; return false }) {
            return
        }
        if case .handoffToManaged = operation,
           operationQueue.contains(where: { if case .handoffToManaged = $0 { return true }; return false }) {
            return
        }
        operationQueue.append(operation)
        guard !isProcessingQueue else { return }
        isProcessingQueue = true
        activeOperationTask = Task { @MainActor [weak self] in
            await self?.drainOperationQueue()
        }
    }

    private func drainOperationQueue() async {
        defer {
            isProcessingQueue = false
            activeOperationTask = nil
            if state.isShuttingDown {
                drainRemainingQueueOnShutdown()
            }
        }
        while !state.isShuttingDown, !operationQueue.isEmpty {
            let next = operationQueue.removeFirst()
            switch next {
            case .availability(let round):
                guard round.result == nil else { continue }
                // Once dequeued, the same absolute deadline is enforced by each
                // subscription. Let the active operation report its specific failure.
                round.expiry?.cancel()
                round.expiry = nil
                let outcome = await executeAvailabilityRound(round)
                finishAvailabilityRound(round, outcome: outcome)
            case .retryBackground(let continuation):
                let outcome = await executeRetryBackground()
                continuation.resume(returning: outcome)
            case .handoffToManaged:
                await executeHandoffToManaged(until: .now + config.startupTimeout)
            case .userRestart(let target, let continuation):
                let outcome = await executeUserRestart(confirmed: target)
                continuation.resume(returning: outcome)
            case .activeCheck:
                await executeApplicationDidBecomeActive()
            }
        }
    }

    func awaitAvailabilityRound(_ round: AvailabilityRound) async -> AvailabilityOutcome {
        let waiterID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<AvailabilityOutcome, Never>) in
                if let resolved = round.result {
                    continuation.resume(returning: resolved)
                } else if Task.isCancelled || state.isShuttingDown {
                    continuation.resume(returning: .cancelled)
                } else {
                    round.waiters[waiterID] = continuation
                }
            }
        } onCancel: {
            Task { @MainActor [weak self, round] in
                self?.cancelAvailabilityWaiter(waiterID, in: round)
            }
        }
    }

    private func cancelAvailabilityWaiter(_ waiterID: UUID, in round: AvailabilityRound) {
        guard let continuation = round.waiters.removeValue(forKey: waiterID) else { return }
        continuation.resume(returning: .cancelled)
    }

    private func finishAvailabilityRound(_ round: AvailabilityRound, outcome: AvailabilityOutcome) {
        if currentAvailabilityRound === round {
            currentAvailabilityRound = nil
        }
        guard round.result == nil else { return }
        round.expiry?.cancel()
        round.expiry = nil
        round.result = outcome
        let waiters = Array(round.waiters.values)
        round.waiters.removeAll()
        for continuation in waiters {
            continuation.resume(returning: outcome)
        }
    }

    private func drainRemainingQueueOnShutdown() {
        if let round = currentAvailabilityRound {
            finishAvailabilityRound(round, outcome: .cancelled)
        }
        let pending = operationQueue
        operationQueue.removeAll()
        for op in pending {
            cancelQueuedOperation(op)
        }
    }

    private func cancelQueuedOperation(_ operation: QueuedOperation) {
        switch operation {
        case .availability(let round):
            finishAvailabilityRound(round, outcome: .cancelled)
        case .retryBackground(let continuation), .userRestart(_, let continuation):
            continuation.resume(returning: .cancelled)
        case .handoffToManaged, .activeCheck:
            break
        }
    }

    @discardableResult
    func applyAvailabilityOutcome(_ outcome: AvailabilityOutcome, silent: Bool) -> Bool {
        switch outcome {
        case .ready:
            return true
        case .cancelled:
            return false
        case .failed(let feedback, _):
            if let feedback, feedback.kind == .restartRefused {
                if !state.isShuttingDown {
                    snapshot.feedback = feedback
                }
                return false
            }
            guard !silent, !state.isShuttingDown else { return false }
            if let feedback, !feedback.message.isEmpty {
                snapshot.feedback = feedback
            } else if state.lifecycleNotice == nil && state.feedback == nil {
                snapshot.feedback = NetdLifecycleFeedback(
                    kind: .daemonError,
                    content: .serviceTemporarilyUnavailable
                )
            }
            return false
        }
    }

    // MARK: - Shutdown (Terminal)

    func shutdown(stopBackgroundDaemon: Bool = false) async {
        guard !state.isShuttingDown else { return }
        snapshot.phase = .shuttingDown
        snapshot.isHandoffInProgress = false
        stopObservingLinkState()
        cancelDaemonRecovery()
        reconciliation?.cancel()
        activeOperationTask?.cancel()
        drainRemainingQueueOnShutdown()

        let previousRunMode = state.runMode
        if let child = activeChild {
            expectedControlledExitChildID = ObjectIdentifier(child)
            setOwnedChild(nil)
            child.releaseParentPipe()
            if stopBackgroundDaemon {
                _ = await child.exit(before: .now + config.startupTimeout)
            }
            snapshot.phase = .closed
            return
        }

        if stopBackgroundDaemon, !config.isDemo, !config.usesInProcessEngine, previousRunMode == .managed {
            do {
                try await config.client.shutdown(timeout: 2)
            } catch {
                NSLog("AirTTY: netd shutdown request failed: %@", String(describing: error))
            }
        }
        snapshot.phase = .closed
    }
}
