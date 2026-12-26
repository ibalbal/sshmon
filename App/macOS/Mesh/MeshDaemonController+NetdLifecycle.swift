import Darwin
import Foundation
import SSHMonCore
import SSHMonShared
import SSHMonSSHMac

/// Outcome of a single serialized netd ensure / restart attempt.
/// Carrying typed `NetdLifecycleFeedback` in the return value ensures a
/// `silent: false` caller coalescing onto an in-flight `silent: true` ensure
/// still surfaces the exact failure or refusal instead of failing silently.
enum EnsureDaemonOutcome: Equatable, Sendable {
    case ready
    case failed(feedback: NetdLifecycleFeedback?)

    static func daemonError(_ content: NetdLifecycleFeedback.Content) -> Self {
        .failed(feedback: NetdLifecycleFeedback(kind: .daemonError, content: content))
    }

    static func staleBundleGuidance() -> Self {
        .failed(feedback: NetdLifecycleFeedback(kind: .staleBundleGuidance, content: .staleBundleGuidance))
    }

    static func refused(_ content: NetdLifecycleFeedback.Content) -> Self {
        .failed(feedback: NetdLifecycleFeedback(kind: .restartRefused, content: content))
    }
}

/// netd's lifecycle (P2-11 patches F, F.1, F.2). The App registers, talks and
/// asks; it never signals a process. launchd owns netd in managed mode, the
/// stdin pipe of the App's child in "with App" mode, and netd itself decides
/// when a replaced executable can restart.
extension MeshDaemonController {
    static let recoveryBackoff: [Duration] = [.zero, .seconds(1), .seconds(2), .seconds(5), .seconds(10), .seconds(30)]

    func performEnsureDaemonRunningIfNeeded() async -> EnsureDaemonOutcome {
        guard !isDemo, !isShuttingDown else { return isDemo ? .ready : .failed(feedback: nil) }
        if usesInProcessEngine {
            switch await probeDaemonStatus(timeout: 2) {
            case .success(let reachable):
                adoptDaemon(reachable)
                return .ready
            case .failure(let error):
                guard !presentIncompatibleNetd(error), !isShuttingDown else { return .failed(feedback: nil) }
                return .daemonError(Self.daemonErrorContent(for: error))
            }
        }
        #if SSHMON_MAS
        runMode = .attachOnly
        return await attachToRunningDaemon(unavailableContent: .daemonFailure(.connectionServiceUnavailable))
        #else
        var mode = resolveRunMode()
        // A child launched before the user approved background running keeps
        // its sessions: it stays until idle, then launchd's netd takes over.
        if mode == .managed, let child = spawnedDaemon, !(await retireIdleChild(child)) {
            mode = .withApp
        }
        runMode = mode
        switch mode {
        case .attachOnly: return await attachToRunningDaemon(unavailableContent: nil)
        case .managed: return await ensureManagedDaemon()
        case .withApp: return await ensureChildDaemon()
        }
        #endif
    }

    /// Single owner mapping an ensure/restart outcome into visible UI feedback.
    /// Guarantees that whenever `!silent && !isShuttingDown`, returning `false`
    /// leaves either `lifecycleNotice != nil` or `daemonLifecycleFeedback != nil`.
    @discardableResult
    func applyEnsureOutcome(_ outcome: EnsureDaemonOutcome, silent: Bool) -> Bool {
        switch outcome {
        case .ready:
            return true
        case .failed(let feedback):
            if let feedback, feedback.kind == .restartRefused {
                if !isShuttingDown {
                    setDaemonLifecycleFeedback(feedback.kind, content: feedback.content)
                }
                return false
            }
            guard !silent, !isShuttingDown else { return false }
            if let feedback, !feedback.message.isEmpty {
                setDaemonLifecycleFeedback(feedback.kind, content: feedback.content)
            } else if lifecycleNotice == nil && daemonLifecycleFeedback == nil {
                setDaemonLifecycleFeedback(.daemonError, content: .serviceTemporarilyUnavailable)
            }
            return false
        }
    }

    nonisolated static func daemonErrorContent(for error: any Error) -> NetdLifecycleFeedback.Content {
        .daemonFailure(.from(error))
    }

    /// One status probe. A cached `upgradeRequired(localNetd)` may belong to a
    /// netd that has since restarted itself, so it is checked with a new hello.
    func probeDaemonStatus(timeout: TimeInterval) async -> Result<MeshDaemonStatus, any Error> {
        do {
            return .success(try await client.status(timeout: timeout))
        } catch let failure as AirTTYConnError where failure.code == .upgradeRequired && failure.upgrade?.target == .localNetd {
            do {
                try await client.renegotiateControl(timeout: timeout)
                return .success(try await client.status(timeout: timeout))
            } catch {
                return .failure(error)
            }
        } catch {
            return .failure(error)
        }
    }

    /// Without lifecycle ownership the App only attaches to the netd that answers.
    private func attachToRunningDaemon(unavailableContent: NetdLifecycleFeedback.Content?) async -> EnsureDaemonOutcome {
        switch await probeDaemonStatus(timeout: 1.2) {
        case .success(let reachable):
            guard !isShuttingDown else { return .failed(feedback: nil) }
            adoptDaemon(reachable)
            return .ready
        case .failure(let error):
            guard !presentIncompatibleNetd(error), !isShuttingDown else { return .failed(feedback: nil) }
            return .daemonError(unavailableContent ?? Self.daemonErrorContent(for: error))
        }
    }

    /// An incompatible netd answered: show who must update and keep it.
    func presentIncompatibleNetd(_ error: any Error) -> Bool {
        guard let failure = error as? AirTTYConnError, failure.code == .upgradeRequired else { return false }
        switch failure.upgrade?.target {
        case .app:
            recordLifecycleNotice(.appUpdateRequired)
        case .localNetd:
            recordLifecycleNotice(.restartPending(sessions: nil, featuresLimited: true))
        case .peerNetd, nil:
            return false
        }
        return true
    }

    /// Records an authoritative lifecycle notice while respecting feedback
    /// lifetime: generic daemon errors are superseded by the notice, whereas
    /// duplicate-bundle guidance survives repeated observations of the same
    /// incompatible-netd notice until recovery or explicit dismissal.
    func recordLifecycleNotice(_ notice: NetdNotice) {
        lifecycleNotice = notice
        if let feedback = daemonLifecycleFeedback {
            switch feedback.kind {
            case .daemonError:
                daemonLifecycleFeedback = nil
            case .staleBundleGuidance:
                if notice != .restartPending(sessions: nil, featuresLimited: true) {
                    daemonLifecycleFeedback = nil
                }
            case .restartRefused:
                break
            }
        }
    }

    func adoptDaemon(_ reachable: MeshDaemonStatus) {
        daemonInstanceEpoch &+= 1
        lifecycleNotice = nil
        daemonLifecycleFeedback = nil
        applyStatus(reachable)
    }

    /// The App's child just ended its last session. If the user approved
    /// background running meanwhile, the ensure's run-mode decision hands netd
    /// to launchd now.
    func ensureAfterChildBecameIdle() {
        guard runMode == .withApp, spawnedDaemon != nil, !isShuttingDown else { return }
        Task { @MainActor [weak self] in
            _ = await self?.ensureDaemonRunningIfNeeded(silent: true)
        }
    }

    // MARK: - Recovery

    func scheduleDaemonRecovery(from step: Int) {
        guard !isDemo, !isShuttingDown, !usesInProcessEngine, daemonRecoveryTask == nil else { return }
        let wait = recoveryDelay
        daemonRecoveryTask = Task { @MainActor [weak self] in
            var step = step
            while !Task.isCancelled {
                let pause = Self.recoveryBackoff[min(step, Self.recoveryBackoff.count - 1)]
                if pause > .zero {
                    do { try await wait(pause) } catch { break }
                }
                guard let self, !self.isShuttingDown, !Task.isCancelled else { break }
                if await self.ensureDaemonRunningIfNeeded(silent: false) { break }
                step += 1
            }
            if !Task.isCancelled { self?.daemonRecoveryTask = nil }
        }
    }

    func cancelDaemonRecovery() {
        daemonRecoveryTask?.cancel()
        daemonRecoveryTask = nil
    }

    // MARK: - Shutdown

    func shutdown(stopBackgroundDaemon: Bool = false) async {
        guard !isShuttingDown else { return }
        isShuttingDown = true
        stopObservingDaemonLink()
        cancelDaemonRecovery()
        cancelTOTPChallenge()
        inFlightLifecycleTask?.cancel()
        cancelSnapshotSyncTasks()
        releaseSleepAssertion()

        if let child = spawnedDaemon {
            spawnedDaemon = nil
            child.releaseParentPipe()
            if stopBackgroundDaemon { _ = await child.exit(before: .now + startupTimeout) }
            return
        }
        guard stopBackgroundDaemon, !isDemo, !usesInProcessEngine, runMode == .managed else { return }
        do {
            try await client.shutdown(timeout: 2)
        } catch {
            NSLog("AirTTY: netd shutdown request failed: %@", String(describing: error))
        }
    }
}

#if !SSHMON_MAS
extension MeshDaemonController {
    private func resolveRunMode() -> NetdRunMode {
        guard autoLaunchDaemon else { return .attachOnly }
        guard !usesCustomPaths, !dataRoot.isOverridden, launchAgentController.isPlistBundled else {
            backgroundNotice = nil
            return .withApp
        }
        let agent: DaemonLaunchAgentStatus
        do {
            agent = try launchAgentController.ensureRegistered()
        } catch {
            backgroundNotice = .backgroundUnavailable(reason: .from(error))
            return .withApp
        }
        return applyLaunchAgentFallbackStatus(agent, errorDetail: nil)
    }

    func applyLaunchAgentFallbackStatus(
        _ agent: DaemonLaunchAgentStatus,
        errorDetail: NetdDiagnosticDetail?
    ) -> NetdRunMode {
        switch agent {
        case .enabled:
            backgroundNotice = nil
            return .managed
        case .requiresApproval:
            backgroundNotice = .needsBackgroundApproval
            return .withApp
        case .notRegistered, .notFound, .unsupportedInSandbox, .unknown:
            let resolved: NetdDiagnosticDetail = switch errorDetail {
            case .external(let raw) where raw.isEmpty:
                .loginItemNotEnabled
            case let detail?:
                detail
            case nil:
                .loginItemNotEnabled
            }
            backgroundNotice = .backgroundUnavailable(reason: resolved)
            return .withApp
        }
    }

    private func retireIdleChild(_ child: SpawnedDaemonHandle) async -> Bool {
        do {
            try await client.restart(confirmedSessions: [], timeout: 2)
        } catch MeshIPCError.sessionsChanged {
            return false
        } catch {
            NSLog("AirTTY: the idle netd child did not confirm its restart: %@", String(describing: error))
            return false
        }
        if spawnedDaemon === child {
            spawnedDaemon = nil
            spawnedDaemonServed = false
            daemonInstanceEpoch &+= 1
        }
        _ = await child.exit(before: .now + startupTimeout)
        return true
    }

    /// launchd starts netd if it is not running (`kickstart` without `-k`),
    /// then the App talks to it. Advancing `daemonInstanceEpoch` before any
    /// launchd start or recovery invalidates prior managed restart
    /// confirmations even if a replacement daemon fails compatibility checks.
    private func ensureManagedDaemon() async -> EnsureDaemonOutcome {
        daemonInstanceEpoch &+= 1
        switch await launchAgentController.startDetailed() {
        case .started:
            return await awaitManagedDaemonReadiness()
        case .fallbackToApp(let status, let reason):
            guard !isShuttingDown else { return .failed(feedback: nil) }
            runMode = applyLaunchAgentFallbackStatus(status, errorDetail: reason)
            return await ensureChildDaemon()
        case .failed(let failure):
            return .daemonError(.unableToStartService(failure))
        case .cancelled:
            return .failed(feedback: nil)
        }
    }

    /// Probes the managed netd and, if unreachable, waits until a replacement
    /// control socket appears before `startupTimeout`. Capturing the baseline
    /// socket identity BEFORE the probe ensures a replacement published while
    /// the failing probe was in flight is recognized immediately rather than
    /// waiting for a third socket.
    func awaitManagedDaemonReadiness() async -> EnsureDaemonOutcome {
        let socketBeforeProbe = AirTTYControlSocketIdentity(path: controlSocketPath)
        let failure: any Error
        switch await probeDaemonStatus(timeout: 1.2) {
        case .success(let reachable):
            guard !isShuttingDown else { return .failed(feedback: nil) }
            adoptDaemon(reachable)
            return .ready
        case .failure(let error):
            failure = error
        }
        guard !presentIncompatibleNetd(failure), !isShuttingDown else { return .failed(feedback: nil) }
        do {
            try prepareDirectories()
            let ready = try await waitForDaemonReadiness(observing: nil, replacing: socketBeforeProbe, until: .now + startupTimeout)
            guard !isShuttingDown else { return .failed(feedback: nil) }
            adoptDaemon(ready)
            return .ready
        } catch AirTTYDaemonStartupError.deadline {
            recordLifecycleNotice(.unresponsive)
            return .failed(feedback: nil)
        } catch {
            guard !isShuttingDown, !presentIncompatibleNetd(error) else { return .failed(feedback: nil) }
            return .daemonError(.serviceStartFailed(.from(error)))
        }
    }

    private enum ChildLaunchOutcome {
        case launched(SpawnedDaemonHandle, UInt64)
        case failed(NetdLifecycleFeedback.Content)
    }

    /// Uses the netd that answers; launches the App's own child only when none does.
    func ensureChildDaemon() async -> EnsureDaemonOutcome {
        let socketBeforeProbe = AirTTYControlSocketIdentity(path: controlSocketPath)
        let failure: any Error
        switch await probeDaemonStatus(timeout: 1.2) {
        case .success(let reachable):
            guard !isShuttingDown else { return .failed(feedback: nil) }
            if spawnedDaemon?.isRunning == true { spawnedDaemonServed = true }
            adoptDaemon(reachable)
            return .ready
        case .failure(let error):
            failure = error
        }
        guard !presentIncompatibleNetd(failure), !isShuttingDown else { return .failed(feedback: nil) }
        var logStartOffset: UInt64?
        let child: SpawnedDaemonHandle
        if let starting = spawnedDaemon, starting.isRunning {
            child = starting
        } else {
            switch launchChildDaemon() {
            case .launched(let launched, let offset):
                child = launched
                logStartOffset = offset
            case .failed(let content):
                return .daemonError(content)
            }
        }
        do {
            let ready = try await waitForDaemonReadiness(observing: child, replacing: socketBeforeProbe, until: .now + startupTimeout)
            guard !isShuttingDown else { return .failed(feedback: nil) }
            if spawnedDaemon === child { spawnedDaemonServed = true }
            adoptDaemon(ready)
            return .ready
        } catch AirTTYDaemonStartupError.exited(let exit) where exit == .stateDirectoryLocked {
            recordLifecycleNotice(.lockedByAnotherProcess)
            return .failed(feedback: nil)
        } catch AirTTYDaemonStartupError.deadline {
            recordLifecycleNotice(.unresponsive)
            return .failed(feedback: nil)
        } catch {
            guard !isShuttingDown, !presentIncompatibleNetd(error) else { return .failed(feedback: nil) }
            let snippet = logStartOffset.flatMap { readDaemonLogSnippet(fromOffset: $0, maxBytes: 512) }
            let nonEmptySnippet = snippet?.isEmpty == false ? snippet : nil
            return .daemonError(.childDaemonStartFailed(cause: .from(error), logSnippet: nonEmptySnippet))
        }
    }

    private func launchChildDaemon() -> ChildLaunchOutcome {
        guard let netdURL = netdURLProvider?() ?? SSHAppSupport.netdURL() else {
            return .failed(.missingNetdComponent)
        }
        var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("LC_") }
        if environment["LANG"] == nil { environment["LANG"] = "en_US.UTF-8" }
        let lockWait = startupTimeout / 2
        let lockWaitMilliseconds = lockWait.components.seconds * 1000 + lockWait.components.attoseconds / 1_000_000_000_000_000
        do {
            try prepareDirectories()
            let (logHandle, startOffset) = try openDaemonLogFileHandle()
            let child = try NetdChildSpawner.spawn(
                executableURL: netdURL,
                arguments: [
                    "daemon", "--state-dir", stateDirectory.path, "--control-socket", controlSocketPath,
                    "--lock-wait", "\(lockWaitMilliseconds)ms", "--exit-with-parent",
                ],
                environment: environment,
                stderrFileDescriptor: logHandle.fileDescriptor
            )
            spawnedDaemon = child
            spawnedDaemonServed = false
            daemonInstanceEpoch &+= 1
            observeExit(of: child)
            return .launched(child, startOffset)
        } catch {
            return .failed(.unableToLaunchChildDaemon(.from(error)))
        }
    }

    private func observeExit(of child: SpawnedDaemonHandle) {
        Task { @MainActor [weak self] in
            var events = child.exitEvents().makeAsyncIterator()
            guard let exit = await events.next(), let self, self.spawnedDaemon === child else { return }
            let served = self.spawnedDaemonServed
            self.spawnedDaemon = nil
            self.spawnedDaemonServed = false
            self.daemonInstanceEpoch &+= 1
            if exit == .binaryReplaced {
                self.scheduleDaemonRecovery(from: 0)
            } else if served {
                self.scheduleDaemonRecovery(from: 1)
            }
        }
    }
}
#endif

extension SpawnedDaemonHandle {
    func exit(before deadline: ContinuousClock.Instant) async -> AirTTYDaemonExit? {
        await withTaskGroup(of: AirTTYDaemonExit?.self) { group in
            group.addTask {
                var events = self.exitEvents().makeAsyncIterator()
                return await events.next()
            }
            group.addTask {
                do {
                    try await ContinuousClock().sleep(until: deadline)
                } catch {
                    return nil
                }
                return nil
            }
            defer { group.cancelAll() }
            return await group.next() ?? nil
        }
    }
}
