import Foundation
import SSHMonCore
import SSHMonSSHMac

/// The netd notices the App shows and the actions behind them (P2-11
/// patches F.1–F.3). The controller is their one owner.
extension MeshDaemonController {
    /// The notices to show, netd's own first: an update waiting to restart
    /// stays visible while background running awaits approval.
    var netdNotices: [NetdNotice] {
        let netd = lifecycleNotice ?? status.pendingRestart.map {
            NetdNotice.restartPending(sessions: $0.sessions, featuresLimited: false)
        }
        return [netd, backgroundNotice].compactMap { $0 }
    }

    func action(for notice: NetdNotice) -> NetdNoticeAction? {
        notice.action(in: runMode, ownsChild: spawnedDaemon != nil)
    }

    /// Local sessions that quitting the App ends: those of its own child.
    /// A managed netd keeps its sessions when the App quits.
    var sessionsEndingOnQuit: Int {
        runMode == .withApp && spawnedDaemon != nil ? status.activePTYCount : 0
    }

    /// Restarts netd after the user confirmed `notice`, as bound when the
    /// confirmation opened. With the sessions netd reported, netd itself
    /// checks them and restarts in one step (`POST /v1/restart`); otherwise
    /// netd does not answer, and launchd (`kickstart -k`) or the App's pipe
    /// stops it, for which the confirmation named no count.
    @discardableResult
    func restartNetd(confirmed notice: NetdNotice) async -> Bool {
        guard !isDemo, !isShuttingDown else { return false }
        guard case .restartNetd = action(for: notice) else {
            setBanner("后台服务状态已变化，未执行重启。", isError: false, source: .daemonLifecycle)
            return false
        }
        if case .restartPending(let sessions?, _) = notice {
            return await restartThroughNetd(confirming: sessions)
        }
        guard netdNotices.contains(notice) else {
            setBanner("后台服务状态已变化，未执行重启。", isError: false, source: .daemonLifecycle)
            return false
        }
        return await runExclusiveLifecycleOperation { [self] in
            guard !isShuttingDown else { return false }
            switch runMode {
            case .managed:
                guard await launchAgentController.restart() else {
                    setBanner("无法重启后台服务：\(launchAgentController.lastError ?? "")", isError: true, source: .daemonLifecycle)
                    return false
                }
            case .withApp:
                guard let child = spawnedDaemon else { return false }
                spawnedDaemon = nil
                child.releaseParentPipe()
                guard await child.exit(before: .now + startupTimeout) != nil else {
                    lifecycleNotice = .lockedByAnotherProcess
                    return false
                }
            case .attachOnly, nil:
                return false
            }
            lifecycleNotice = nil
            return await performEnsureDaemonRunningIfNeeded(silent: false)
        }
    }

    /// netd restarts (exit 76) only if its sessions are still the confirmed
    /// ones. launchd starts it again; the App relaunches its own child when
    /// it sees the exit.
    private func restartThroughNetd(confirming sessions: [String]) async -> Bool {
        do {
            try await client.restart(confirmedSessions: sessions, timeout: 5)
        } catch MeshIPCError.sessionsChanged {
            setBanner("本机会话已变化，未执行重启。", isError: false, source: .daemonLifecycle)
            return false
        } catch {
            setBanner("无法重启后台服务：\(cleanLabel(error.localizedDescription))", isError: true, source: .daemonLifecycle)
            return false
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
