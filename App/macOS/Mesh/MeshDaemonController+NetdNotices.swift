import Foundation
import SSHMonCore
import SSHMonSSHMac

/// The netd notices, independent lifecycle feedback, operation banner API,
/// and verified restart actions (P2-11 patches F.1–F.3).
extension MeshDaemonController {
    /// The notices to show, netd's own first: an update waiting to restart
    /// stays visible while background running awaits approval.
    var netdNotices: [NetdNotice] {
        let netd = lifecycleNotice ?? status.pendingRestart.map {
            NetdNotice.restartPending(sessions: $0.sessions, featuresLimited: false)
        }
        return [netd, backgroundNotice].compactMap { $0 }
    }

    /// Account / peer operation banner (non-lifecycle), scoped to Settings and
    /// Account sheets so it never leaks into Workbench or 2FA chrome and never
    /// overwrites unresolved daemon lifecycle feedback.
    var operationBannerMessage: String { operationBanner?.message ?? "" }
    var operationBannerIsError: Bool { operationBanner?.isError ?? false }

    func setOperationBanner(_ text: String, isError: Bool) {
        operationBanner = text.isEmpty ? nil : OperationBanner(message: text, isError: isError)
    }

    func setDaemonLifecycleFeedback(_ kind: NetdLifecycleFeedback.Kind, content: NetdLifecycleFeedback.Content) {
        daemonLifecycleFeedback = NetdLifecycleFeedback(kind: kind, content: content)
    }

    func clearOperationBanner() {
        operationBanner = nil
    }

    func clearDaemonLifecycleFeedback() {
        daemonLifecycleFeedback = nil
    }

    func action(for notice: NetdNotice) -> NetdNoticeAction? {
        notice.action(in: runMode, ownsChild: spawnedDaemon != nil)
    }

    /// Local sessions that quitting the App ends: those of its own child.
    /// A managed netd keeps its sessions when the App quits.
    var sessionsEndingOnQuit: Int {
        runMode == .withApp && spawnedDaemon != nil ? status.activePTYCount : 0
    }

    /// Captures an immutable restart target at the moment the confirmation
    /// dialog opens. Destructive managed restarts require a positive kernel
    /// LaunchAgent job identity; an unverified managed job refuses preparation
    /// immediately rather than authorizing `kickstart -k` on uncertain identity.
    func prepareRestartConfirmation(for notice: NetdNotice) async -> NetdRestartConfirmationPreparation {
        guard case .restartNetd = action(for: notice),
              netdNotices.contains(notice) else {
            return .refused(.restartRefusedStateChanged)
        }
        if case .restartPending(let sessions?, _) = notice {
            return .ready(NetdRestartConfirmationTarget(notice: notice, identity: .netdSessions(sessions)))
        }
        switch runMode {
        case .managed:
            #if !SSHMON_MAS
            let epoch = daemonInstanceEpoch
            let socketIdentity = AirTTYControlSocketIdentity(path: controlSocketPath)
            let jobState = await launchAgentController.currentJobState()
            guard !isShuttingDown, runMode == .managed,
                  daemonInstanceEpoch == epoch,
                  netdNotices.contains(notice) else {
                return .refused(.restartRefusedStateChanged)
            }
            switch jobState {
            case .running(let job):
                guard AirTTYControlSocketIdentity(path: controlSocketPath) == socketIdentity else {
                    return .refused(.restartRefusedStateChanged)
                }
                return .ready(NetdRestartConfirmationTarget(
                    notice: notice,
                    identity: .managedRunning(epoch: epoch, job: job, socketIdentity: socketIdentity)
                ))
            case .stopped:
                guard socketIdentity == nil, AirTTYControlSocketIdentity(path: controlSocketPath) == nil else {
                    return .refused(.restartRefusedUnverifiedInstance)
                }
                return .ready(NetdRestartConfirmationTarget(
                    notice: notice,
                    identity: .managedStopped(epoch: epoch)
                ))
            case .indeterminate:
                return .refused(.restartRefusedUnverifiedInstance)
            }
            #else
            return .refused(.restartRefusedStateChanged)
            #endif
        case .withApp:
            guard let child = spawnedDaemon else { return .refused(.restartRefusedStateChanged) }
            return .ready(NetdRestartConfirmationTarget(
                notice: notice,
                identity: .ownedChild(epoch: daemonInstanceEpoch, childID: ObjectIdentifier(child))
            ))
        case .attachOnly, nil:
            return .refused(.restartRefusedStateChanged)
        }
    }

    /// Restarts netd for an immutable confirmation `target` captured when the
    /// dialog opened. With the sessions netd reported, netd itself checks them
    /// atomically (`POST /v1/restart`); otherwise target ownership, instance
    /// epoch, and positive runtime identity are re-verified inside
    /// `runExclusiveLifecycleOperation` immediately before execution.
    @discardableResult
    func restartNetd(confirmed target: NetdRestartConfirmationTarget) async -> Bool {
        guard !isDemo, !isShuttingDown else { return false }
        if case .netdSessions(let sessions) = target.identity {
            guard netdNotices.contains(target.notice) else {
                setDaemonLifecycleFeedback(.restartRefused, content: .restartRefusedStateChanged)
                return false
            }
            return await restartThroughNetd(confirming: sessions)
        }
        let outcome = await runExclusiveLifecycleOperation { [self] in
            guard !isShuttingDown else { return .failed(feedback: nil) }
            guard netdNotices.contains(target.notice) else {
                return .refused(.restartRefusedStateChanged)
            }
            switch target.identity {
            case .netdSessions:
                return .refused(.restartRefusedStateChanged)
            #if !SSHMON_MAS
            case .managedRunning(let expectedEpoch, let expectedJob, let expectedSocket):
                let currentJobState = await launchAgentController.currentJobState()
                let currentSocket = AirTTYControlSocketIdentity(path: controlSocketPath)
                guard runMode == .managed,
                      daemonInstanceEpoch == expectedEpoch,
                      currentJobState == .running(expectedJob),
                      currentSocket == expectedSocket else {
                    return .refused(.restartRefusedStateChanged)
                }
                let wasManagedIncompatibleRestart = (target.notice == .restartPending(sessions: nil, featuresLimited: true))
                daemonInstanceEpoch &+= 1
                return await finishManagedRestart(
                    result: await launchAgentController.restartDetailed(),
                    wasManagedIncompatibleRestart: wasManagedIncompatibleRestart
                )
            case .managedStopped(let expectedEpoch):
                let currentJobState = await launchAgentController.currentJobState()
                let currentSocket = AirTTYControlSocketIdentity(path: controlSocketPath)
                guard runMode == .managed,
                      daemonInstanceEpoch == expectedEpoch,
                      currentJobState == .stopped,
                      currentSocket == nil else {
                    return .refused(.restartRefusedStateChanged)
                }
                let wasManagedIncompatibleRestart = (target.notice == .restartPending(sessions: nil, featuresLimited: true))
                daemonInstanceEpoch &+= 1
                // Confirmed stopped job uses non-destructive start (no `-k`).
                return await finishManagedRestart(
                    result: await launchAgentController.startDetailed(),
                    wasManagedIncompatibleRestart: wasManagedIncompatibleRestart
                )
            #endif
            case .ownedChild(let expectedEpoch, let expectedChildID):
                #if SSHMON_MAS
                return .refused(.restartRefusedStateChanged)
                #else
                guard runMode == .withApp,
                      daemonInstanceEpoch == expectedEpoch,
                      let child = spawnedDaemon,
                      ObjectIdentifier(child) == expectedChildID else {
                    return .refused(.restartRefusedStateChanged)
                }
                spawnedDaemon = nil
                spawnedDaemonServed = false
                daemonInstanceEpoch &+= 1
                child.releaseParentPipe()
                guard await child.exit(before: .now + startupTimeout) != nil else {
                    recordLifecycleNotice(.lockedByAnotherProcess)
                    return .failed(feedback: nil)
                }
                lifecycleNotice = nil
                if daemonLifecycleFeedback?.kind == .restartRefused {
                    daemonLifecycleFeedback = nil
                }
                // Return ownership selection to the authoritative run-mode decision
                // so a background-approval grant made while the child was running
                // hands off cleanly to launchd instead of launching another child.
                return await performEnsureDaemonRunningIfNeeded()
                #endif
            }
        }
        return applyEnsureOutcome(outcome, silent: false)
    }

    #if !SSHMON_MAS
    private func finishManagedRestart(
        result: DaemonLaunchAgentKickstartResult,
        wasManagedIncompatibleRestart: Bool
    ) async -> EnsureDaemonOutcome {
        switch result {
        case .started:
            lifecycleNotice = nil
            if daemonLifecycleFeedback?.kind == .restartRefused {
                daemonLifecycleFeedback = nil
            }
            let ensured = await awaitManagedDaemonReadiness()
            if case .failed(nil) = ensured,
               wasManagedIncompatibleRestart,
               lifecycleNotice == .restartPending(sessions: nil, featuresLimited: true) {
                return .staleBundleGuidance()
            }
            return ensured
        case .fallbackToApp(let status, let reason):
            guard !isShuttingDown else { return .failed(feedback: nil) }
            lifecycleNotice = nil
            runMode = applyLaunchAgentFallbackStatus(status, errorDetail: reason)
            return await ensureChildDaemon()
        case .failed(let failure):
            return .daemonError(.unableToRestartService(failure))
        case .cancelled:
            return .failed(feedback: nil)
        }
    }
    #endif

    /// netd restarts (exit 76) only if its sessions are still the confirmed
    /// ones. launchd starts it again; the App relaunches its own child when
    /// it sees the exit.
    private func restartThroughNetd(confirming sessions: [String]) async -> Bool {
        do {
            try await client.restart(confirmedSessions: sessions, timeout: 5)
        } catch MeshIPCError.sessionsChanged {
            setDaemonLifecycleFeedback(.restartRefused, content: .restartRefusedSessionsChanged)
            return false
        } catch {
            if !presentIncompatibleNetd(error) {
                setDaemonLifecycleFeedback(.daemonError, content: .unableToRestartService(.from(error)))
            }
            return false
        }
        if daemonLifecycleFeedback?.kind == .restartRefused || daemonLifecycleFeedback?.kind == .daemonError {
            daemonLifecycleFeedback = nil
        }
        return true
    }

    func openLoginItemsSettings() {
        launchAgentController.openLoginItemsSettings()
    }

    /// "Retry" on a failed registration: the next ensure registers again.
    @discardableResult
    func retryBackgroundRegistration() async -> Bool {
        await ensureDaemonRunningIfNeeded(silent: false)
    }
}
