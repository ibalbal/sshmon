import Foundation
import SSHMonCore
import SSHMonShared
import SSHMonSSHMac

extension AirTTYNetdLifecycle {
    // MARK: - Verified User Restart Preparation (§5.1)

    func prepareRestartConfirmation(for notice: NetdNotice) async -> NetdRestartConfirmationPreparation {
        guard !state.isShuttingDown else {
            return .refused(.restartRefusedStateChanged)
        }
        let currentStatus = config.currentStatus()
        guard case .restartNetd = action(for: notice),
              notices(for: currentStatus).contains(notice) else {
            return .refused(.restartRefusedStateChanged)
        }

        if case .restartPending(let sessions?, _) = notice {
            return await prepareSessionRestartConfirmation(for: notice, sessions: sessions)
        }

        switch state.runMode {
        case .managed:
            #if !SSHMON_MAS
            guard isManagedEligible else {
                return .refused(.restartRefusedUnverifiedInstance)
            }
            let epoch = instanceEpoch
            let socketIdentity = AirTTYControlSocketIdentity(path: config.controlSocketPath)
            let jobState = await boundedCurrentJobState(until: .now + .seconds(3))
            guard !state.isShuttingDown,
                  state.runMode == .managed,
                  instanceEpoch == epoch,
                  notices(for: config.currentStatus()).contains(notice) else {
                return .refused(.restartRefusedStateChanged)
            }
            switch jobState {
            case .running(let job):
                if notice != .unresponsive,
                   !(await provesIncompatiblePeer(job.pid, until: .now + .seconds(3))) {
                    return .refused(.restartRefusedUnverifiedInstance)
                }
                guard !state.isShuttingDown, instanceEpoch == epoch,
                      notices(for: config.currentStatus()).contains(notice),
                      AirTTYControlSocketIdentity(path: config.controlSocketPath) == socketIdentity else {
                    return .refused(.restartRefusedStateChanged)
                }
                return .ready(NetdRestartConfirmationTarget(
                    notice: notice,
                    identity: .managedRunning(epoch: epoch, job: job, socketIdentity: socketIdentity)
                ))
            case .stopped:
                return (socketIdentity == nil && AirTTYControlSocketIdentity(path: config.controlSocketPath) == nil)
                    ? .refused(.restartRefusedStateChanged)
                    : .refused(.restartRefusedUnverifiedInstance)
            case .starting, .missing, .spawnFailed, .indeterminate:
                return .refused(.restartRefusedUnverifiedInstance)
            }
            #else
            return .refused(.restartRefusedStateChanged)
            #endif

        case .withApp:
            #if !SSHMON_MAS
            guard let child = ownedChild, child.isRunning else {
                return .refused(.restartRefusedStateChanged)
            }
            if case .external = state.ownership {
                return .refused(.restartRefusedUnverifiedInstance)
            }
            if case .managedLaunchAgent = state.ownership {
                return .refused(.restartRefusedStateChanged)
            }
            let socket = AirTTYControlSocketIdentity(path: config.controlSocketPath)
            let epoch = instanceEpoch
            if notice != .unresponsive,
               !(await provesIncompatiblePeer(child.pid, until: .now + .seconds(3))) {
                return .refused(.restartRefusedUnverifiedInstance)
            }
            guard !state.isShuttingDown, instanceEpoch == epoch, child === ownedChild, child.isRunning,
                  notices(for: config.currentStatus()).contains(notice),
                  AirTTYControlSocketIdentity(path: config.controlSocketPath) == socket else {
                return .refused(.restartRefusedStateChanged)
            }
            return .ready(NetdRestartConfirmationTarget(
                notice: notice,
                identity: .ownedChild(
                    epoch: instanceEpoch,
                    childID: ObjectIdentifier(child),
                    socketIdentity: AirTTYControlSocketIdentity(path: config.controlSocketPath)
                )
            ))
            #else
            return .refused(.restartRefusedStateChanged)
            #endif

        case .attachOnly, nil:
            return .refused(.restartRefusedStateChanged)
        }
    }

    private func prepareSessionRestartConfirmation(
        for notice: NetdNotice,
        sessions: [String]
    ) async -> NetdRestartConfirmationPreparation {
        switch state.runMode {
        case .managed:
            #if !SSHMON_MAS
            guard isManagedEligible else {
                return .refused(.restartRefusedUnverifiedInstance)
            }
            guard case .managedLaunchAgent(let expectedJob) = state.ownership,
                  let instanceID = state.activeInstanceID, !instanceID.isEmpty else {
                return .refused(.restartRefusedUnverifiedInstance)
            }
            let epoch = instanceEpoch
            let jobState = await boundedCurrentJobState(until: .now + .seconds(3))
            guard !state.isShuttingDown,
                  state.runMode == .managed,
                  instanceEpoch == epoch,
                  state.activeInstanceID == instanceID,
                  state.ownership == .managedLaunchAgent(expectedJob),
                  notices(for: config.currentStatus()).contains(notice) else {
                return .refused(.restartRefusedStateChanged)
            }
            switch jobState {
            case .running(let liveJob) where liveJob == expectedJob:
                return .ready(NetdRestartConfirmationTarget(
                    notice: notice,
                    identity: .managedSessions(
                        sessions: sessions,
                        epoch: epoch,
                        instanceID: instanceID,
                        job: expectedJob
                    )
                ))
            case .indeterminate:
                return .refused(.restartRefusedUnverifiedInstance)
            case .running, .starting, .stopped, .missing, .spawnFailed:
                return .refused(.restartRefusedStateChanged)
            }
            #else
            return .refused(.restartRefusedStateChanged)
            #endif

        case .withApp:
            guard let child = ownedChild, child.isRunning else {
                return .refused(.restartRefusedStateChanged)
            }
            guard case .ownedChild(let ownedPID) = state.ownership,
                  ownedPID == child.pid,
                  let instanceID = state.activeInstanceID, !instanceID.isEmpty else {
                return .refused(.restartRefusedUnverifiedInstance)
            }
            return .ready(NetdRestartConfirmationTarget(
                notice: notice,
                identity: .ownedChildSessions(
                    sessions: sessions,
                    epoch: instanceEpoch,
                    instanceID: instanceID,
                    childID: ObjectIdentifier(child)
                )
            ))

        case .attachOnly, nil:
            return .refused(.restartRefusedStateChanged)
        }
    }
}
