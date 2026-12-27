import Darwin
import Foundation
import SSHMonCore
import SSHMonShared
import SSHMonSSHMac

#if !SSHMON_MAS
extension AirTTYNetdLifecycle {
    // MARK: - With-App Child Launch & Observation (§4.3)

    func resolveWithAppDaemon(until deadline: ContinuousClock.Instant) async -> AvailabilityOutcome {
        guard !state.isShuttingDown else { return .cancelled }

        if let existing = ownedChild, existing.isRunning {
            return await observeOwnedChildReadiness(existing, logStartOffset: nil, until: deadline)
        }

        // Pre-spawn verification: avoid launching if a compatible service just answered.
        if isManagedEligible {
            switch await probeReadiness(until: deadline) {
            case .ready(let readiness):
                return await commit(readiness, knownJobBefore: nil, until: deadline) == nil ? .cancelled : .ready
            case .incompatible(let error):
                return await applyIncompatibleUpgrade(error, until: deadline)
            case .fatal(let error):
                let detail = NetdDiagnosticDetail.from(error)
                snapshot.phase = .blocked(reason: .transportError(detail))
                return .daemonError(.daemonFailure(detail), retryableForRecovery: false)
            case .cancelled:
                return .cancelled
            case .retryable:
                break
            }
        }

        if withAppLaunchExhausted {
            return .failed(feedback: state.feedback, retryableForRecovery: false)
        }

        guard Self.remainingSeconds(until: deadline) > 0 else {
            recordLifecycleNotice(.unresponsive)
            snapshot.phase = .blocked(reason: .unresponsive)
            return .failed(feedback: nil, retryableForRecovery: true)
        }

        snapshot.runMode = .withApp
        snapshot.phase = .starting

        switch launchOwnedChild(until: deadline) {
        case .launched(let child, let logStartOffset):
            return await observeOwnedChildReadiness(child, logStartOffset: logStartOffset, until: deadline)
        case .missingComponent:
            withAppLaunchExhausted = true
            snapshot.phase = .blocked(reason: .missingComponent)
            return .daemonError(.missingNetdComponent, retryableForRecovery: false)
        case .failed(let detail):
            withAppLaunchExhausted = true
            snapshot.phase = .blocked(reason: .launchFailed(detail))
            return .daemonError(.unableToLaunchChildDaemon(detail), retryableForRecovery: false)
        }
    }

    func observeOwnedChildReadiness(
        _ child: SpawnedDaemonHandle,
        logStartOffset: UInt64?,
        until deadline: ContinuousClock.Instant
    ) async -> AvailabilityOutcome {
        // While this round waits, it owns exit recovery. The detached observer
        // still reaps the handle but cannot also start a second recovery.
        let wasServing = ownedChildServed
        let childID = ObjectIdentifier(child)
        expectedControlledExitChildID = childID
        defer {
            if expectedControlledExitChildID == childID { expectedControlledExitChildID = nil }
        }
        switch await waitForReadiness(observing: child, until: deadline) {
        case .ready(let readiness):
            return await commit(readiness, knownJobBefore: nil, until: deadline) == nil ? .cancelled : .ready

        case .incompatible(let error):
            return await applyIncompatibleUpgrade(error, until: deadline)

        case .fatal(let error):
            let detail = NetdDiagnosticDetail.from(error)
            snapshot.phase = .blocked(reason: .transportError(detail))
            return .daemonError(.daemonFailure(detail), retryableForRecovery: false)

        case .childExited(let exit):
            if clearOwnedChildIfMatching(child) { instanceEpoch &+= 1 }
            if wasServing {
                snapshot.responder = nil
                snapshot.phase = .checking
                if exit != .binaryReplaced {
                    let wait = config.recoveryDelay
                    let delay = Self.recoveryBackoff[1]
                    do {
                        try await runBoundedAsync(until: deadline) { try await wait(delay) }
                    } catch is CancellationError {
                        return .cancelled
                    } catch {
                        scheduleRecovery(from: 1)
                        return .daemonError(.serviceStartFailed(.daemonStartupDeadline), retryableForRecovery: true)
                    }
                }
                guard !state.isShuttingDown, !Task.isCancelled else { return .cancelled }
                return await evaluateAvailability(until: deadline)
            }
            if exit == .stateDirectoryLocked {
                return await handleChildLockConflict(until: deadline)
            }
            if exit == .binaryReplaced {
                return await awaitManagedReadiness(knownJobBefore: nil, until: deadline)
            }
            withAppLaunchExhausted = true
            let cause = NetdDiagnosticDetail.from(AirTTYDaemonStartupError.exited(exit))
            let snippet = logStartOffset.flatMap {
                MeshDaemonController.readDaemonLogSnippet(
                    at: config.daemonLogURL,
                    fromOffset: $0,
                    maxBytes: 512
                )
            }
            let nonEmptySnippet = snippet?.isEmpty == false ? snippet : nil
            snapshot.phase = .blocked(reason: .launchFailed(cause))
            return .daemonError(
                .childDaemonStartFailed(cause: cause, logSnippet: nonEmptySnippet),
                retryableForRecovery: false
            )

        case .deadline:
            recordLifecycleNotice(.unresponsive)
            snapshot.phase = .blocked(reason: .unresponsive)
            return .failed(feedback: nil, retryableForRecovery: true)

        case .cancelled:
            return .cancelled
        }
    }

    private func handleChildLockConflict(until deadline: ContinuousClock.Instant) async -> AvailabilityOutcome {
        switch await probeReadiness(until: deadline) {
        case .ready(let readiness):
            return await commit(readiness, knownJobBefore: nil, until: deadline) == nil ? .cancelled : .ready
        case .incompatible(let error):
            return await applyIncompatibleUpgrade(error, until: deadline)
        case .fatal(let error):
            let detail = NetdDiagnosticDetail.from(error)
            snapshot.phase = .blocked(reason: .transportError(detail))
            return .daemonError(.daemonFailure(detail), retryableForRecovery: false)
        case .cancelled:
            return .cancelled
        case .retryable:
            recordLifecycleNotice(.lockedByAnotherProcess)
            snapshot.phase = .blocked(reason: .lockedByAnotherProcess)
            return .failed(feedback: nil, retryableForRecovery: false)
        }
    }

    private enum ChildSpawnResult {
        case launched(SpawnedDaemonHandle, UInt64)
        case missingComponent
        case failed(NetdDiagnosticDetail)
    }

    private func launchOwnedChild(until deadline: ContinuousClock.Instant) -> ChildSpawnResult {
        guard let netdURL = config.netdURLProvider?() ?? SSHAppSupport.netdURL() else {
            return .missingComponent
        }
        var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("LC_") }
        if environment["LANG"] == nil { environment["LANG"] = "en_US.UTF-8" }
        let remainingMs = max(1, Int64(Self.remainingSeconds(until: deadline) * 1000))
        let lockWaitMilliseconds = max(1, remainingMs / 2)
        do {
            try MeshDaemonController.prepareDirectories(
                stateDirectory: config.stateDirectory,
                controlSocketPath: config.controlSocketPath
            )
            let (logHandle, startOffset) = try MeshDaemonController.openDaemonLogFileHandle(
                stateDirectory: config.stateDirectory,
                controlSocketPath: config.controlSocketPath,
                daemonLogURL: config.daemonLogURL,
                daemonRotatedLogURL: config.daemonRotatedLogURL
            )
            let child = try NetdChildSpawner.spawn(
                executableURL: netdURL,
                arguments: [
                    "daemon",
                    "--state-dir", config.stateDirectory.path,
                    "--control-socket", config.controlSocketPath,
                    "--lock-wait", "\(lockWaitMilliseconds)ms",
                    "--exit-with-parent",
                ],
                environment: environment,
                stderrFileDescriptor: logHandle.fileDescriptor
            )
            setOwnedChild(child)
            ownedChildServed = false
            instanceEpoch &+= 1
            observeExit(of: child)
            return .launched(child, startOffset)
        } catch {
            return .failed(.from(error))
        }
    }

    private func observeExit(of child: SpawnedDaemonHandle) {
        let childID = ObjectIdentifier(child)
        Task { @MainActor [weak self] in
            var events = child.exitEvents().makeAsyncIterator()
            guard let exit = await events.next(), let self else { return }
            let wasControlled = (self.expectedControlledExitChildID == childID)
            if wasControlled {
                self.expectedControlledExitChildID = nil
            }
            let wasServed = self.ownedChildServed
            guard self.clearOwnedChildIfMatching(child) else { return }
            self.ownedChildServed = false
            self.instanceEpoch &+= 1
            guard !self.state.isShuttingDown, !wasControlled else { return }
            if exit == .binaryReplaced {
                self.scheduleRecovery(from: 0)
            } else if wasServed {
                self.scheduleRecovery(from: 1)
            }
        }
    }
}
#endif
