import Darwin
import Foundation
import SSHMonCore
import SSHMonShared
import SSHMonSSHMac

/// netd's lifecycle (P2-11 patches F, F.1, F.2). The App registers, talks and
/// asks; it never signals a process. launchd owns netd in managed mode, the
/// stdin pipe of the App's child in "with App" mode, and netd itself decides
/// when a replaced executable can restart.
extension MeshDaemonController {
    /// Recovery attempts while netd is unreachable: now, then 1, 2, 5, 10 and
    /// every 30 seconds.
    static let recoveryBackoff: [Duration] = [.zero, .seconds(1), .seconds(2), .seconds(5), .seconds(10), .seconds(30)]

    @discardableResult
    func performEnsureDaemonRunningIfNeeded(silent: Bool = false) async -> Bool {
        guard !isDemo, !isShuttingDown else { return isDemo }
        if usesInProcessEngine {
            switch await probeDaemonStatus(timeout: 2) {
            case .success(let reachable):
                applyStatus(reachable)
                return true
            case .failure(let error):
                if !silent {
                    setBanner(cleanLabel(error.localizedDescription), isError: true, source: .daemonLifecycle)
                }
                return false
            }
        }
        #if SSHMON_MAS
        runMode = .attachOnly
        return await attachToRunningDaemon(silent: silent, unavailableMessage: AppLanguageStore.shared.tr("连接服务不可用"))
        #else
        var mode = resolveRunMode()
        // A child launched before the user approved background running keeps
        // its sessions: it stays until idle, then launchd's netd takes over.
        if mode == .managed, let child = spawnedDaemon, !(await retireIdleChild(child)) {
            mode = .withApp
        }
        runMode = mode
        switch mode {
        case .attachOnly: return await attachToRunningDaemon(silent: silent, unavailableMessage: nil)
        case .managed: return await ensureManagedDaemon(silent: silent)
        case .withApp: return await ensureChildDaemon(silent: silent)
        }
        #endif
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
    private func attachToRunningDaemon(silent: Bool, unavailableMessage: String?) async -> Bool {
        switch await probeDaemonStatus(timeout: 1.2) {
        case .success(let reachable):
            guard !isShuttingDown else { return false }
            adoptDaemon(reachable)
            return true
        case .failure(let error):
            guard !presentIncompatibleNetd(error), !silent else { return false }
            setBanner(unavailableMessage ?? cleanLabel(error.localizedDescription), isError: true, source: .daemonLifecycle)
            return false
        }
    }

    /// An incompatible netd answered: show who must update and keep it.
    func presentIncompatibleNetd(_ error: any Error) -> Bool {
        guard let failure = error as? AirTTYConnError, failure.code == .upgradeRequired else { return false }
        switch failure.upgrade?.target {
        case .app:
            lifecycleNotice = .appUpdateRequired
        case .localNetd:
            lifecycleNotice = .restartPending(sessions: nil, featuresLimited: true)
        case .peerNetd, nil:
            return false
        }
        return true
    }

    func adoptDaemon(_ reachable: MeshDaemonStatus) {
        lifecycleNotice = nil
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

    /// Keeps one controller-owned task retrying the ensure with bounded backoff
    /// until netd answers, the link comes back, or the App quits. `step` 0
    /// tries at once; 1 waits for the first backoff interval.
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

    /// Detaches UI observers and assertions. A managed netd and its PTYs
    /// survive the App by default; `stopBackgroundDaemon` (⌥⌘Q) asks it to
    /// exit over the socket. The App's own child exits with the App: its pipe
    /// closes here, and in any case when the App process ends.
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
            // The App is quitting: a netd that cannot be reached has nothing to stop.
            NSLog("AirTTY: netd shutdown request failed: %@", String(describing: error))
        }
    }
}

#if !SSHMON_MAS
extension MeshDaemonController {
    /// The one run-mode decision. The plist runs netd on the user's default
    /// data root, so launchd can own netd only for a controller on that root:
    /// no custom paths and no `AIRTTY_DATA_ROOT` (a test host always has one).
    /// Any other root runs netd with the App and never asks launchd anything.
    /// Until the user approves the agent, or when registering it fails (shown,
    /// with a retry), the App runs netd itself.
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
            backgroundNotice = .backgroundUnavailable(reason: cleanLabel(error.localizedDescription))
            return .withApp
        }
        switch agent {
        case .enabled:
            backgroundNotice = nil
            return .managed
        case .requiresApproval:
            backgroundNotice = .needsBackgroundApproval
            return .withApp
        case .notRegistered, .notFound, .unsupportedInSandbox, .unknown:
            backgroundNotice = .backgroundUnavailable(reason: "登录项未能启用")
            return .withApp
        }
    }

    /// Ends the App's idle child so launchd's netd can take the state
    /// directory: a restart confirming no session, which netd refuses (and the
    /// child stays) if a session exists or is starting. False keeps the child.
    private func retireIdleChild(_ child: SpawnedDaemonHandle) async -> Bool {
        do {
            try await client.restart(confirmedSessions: [], timeout: 2)
        } catch MeshIPCError.sessionsChanged {
            return false
        } catch {
            // Not confirmed idle, so it keeps its sessions; the next ensure asks again.
            NSLog("AirTTY: the idle netd child did not confirm its restart: %@", String(describing: error))
            return false
        }
        if spawnedDaemon === child { spawnedDaemon = nil }
        // A child still exiting at the deadline holds the lock; launchd's
        // netd then waits for it, and the managed ensure reports the outcome.
        _ = await child.exit(before: .now + startupTimeout)
        return true
    }

    /// launchd starts netd if it is not running (`kickstart` without `-k`),
    /// then the App talks to it.
    private func ensureManagedDaemon(silent: Bool) async -> Bool {
        guard await launchAgentController.start() else {
            if !silent {
                setBanner("无法启动后台服务：\(launchAgentController.lastError ?? "")", isError: true, source: .daemonLifecycle)
            }
            return false
        }
        let failure: any Error
        switch await probeDaemonStatus(timeout: 1.2) {
        case .success(let reachable):
            guard !isShuttingDown else { return false }
            adoptDaemon(reachable)
            return true
        case .failure(let error):
            failure = error
        }
        guard !presentIncompatibleNetd(failure), !isShuttingDown else { return false }
        let failedSocket = AirTTYControlSocketIdentity(path: controlSocketPath)
        do {
            // The wait watches the socket's directory, which may not exist
            // before the agent's netd first runs.
            try prepareDirectories()
            let ready = try await waitForDaemonReadiness(observing: nil, replacing: failedSocket, until: .now + startupTimeout)
            guard !isShuttingDown else { return false }
            adoptDaemon(ready)
            return true
        } catch AirTTYDaemonStartupError.deadline {
            lifecycleNotice = .unresponsive
            return false
        } catch {
            guard !isShuttingDown, !presentIncompatibleNetd(error), !silent else { return false }
            setBanner("后台服务启动失败（\(cleanLabel(error.localizedDescription))）", isError: true, source: .daemonLifecycle)
            return false
        }
    }

    /// Uses the netd that answers; launches the App's own child only when none does.
    private func ensureChildDaemon(silent: Bool) async -> Bool {
        let failure: any Error
        switch await probeDaemonStatus(timeout: 1.2) {
        case .success(let reachable):
            guard !isShuttingDown else { return false }
            if spawnedDaemon?.isRunning == true { spawnedDaemonServed = true }
            adoptDaemon(reachable)
            return true
        case .failure(let error):
            failure = error
        }
        guard !presentIncompatibleNetd(failure), !isShuttingDown else { return false }
        let previousSocket = AirTTYControlSocketIdentity(path: controlSocketPath)
        var logStartOffset: UInt64?
        let child: SpawnedDaemonHandle
        if let starting = spawnedDaemon, starting.isRunning {
            child = starting
        } else {
            guard let launched = launchChildDaemon(silent: silent) else { return false }
            (child, logStartOffset) = launched
        }
        do {
            let ready = try await waitForDaemonReadiness(observing: child, replacing: previousSocket, until: .now + startupTimeout)
            guard !isShuttingDown else { return false }
            if spawnedDaemon === child { spawnedDaemonServed = true }
            adoptDaemon(ready)
            return true
        } catch AirTTYDaemonStartupError.exited(let exit) where exit == .stateDirectoryLocked {
            lifecycleNotice = .lockedByAnotherProcess
            return false
        } catch AirTTYDaemonStartupError.deadline {
            lifecycleNotice = .unresponsive
            return false
        } catch {
            guard !isShuttingDown, !presentIncompatibleNetd(error), !silent else { return false }
            var detail = cleanLabel(error.localizedDescription)
            if let logStartOffset, let log = readDaemonLogSnippet(fromOffset: logStartOffset, maxBytes: 512), !log.isEmpty {
                detail += " · " + log
            }
            setBanner("本地组网守护进程启动失败（\(detail)）", isError: true, source: .daemonLifecycle)
            return false
        }
    }

    private func launchChildDaemon(silent: Bool) -> (SpawnedDaemonHandle, UInt64)? {
        guard let netdURL = netdURLProvider?() ?? SSHAppSupport.netdURL() else {
            if !silent {
                setBanner("未找到组网组件 sshmon-netd，请通过 scripts/build-app.sh 编译完整应用包。", isError: true, source: .daemonLifecycle)
            }
            return nil
        }
        var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("LC_") }
        if environment["LANG"] == nil { environment["LANG"] = "en_US.UTF-8" }
        // netd gives up on the lock well before the App's startup deadline,
        // so a held lock is reported as such (exit 75), not as silence.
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
            observeExit(of: child)
            return (child, startOffset)
        } catch {
            if !silent {
                setBanner("无法启动本地组网守护进程：\(cleanLabel(error.localizedDescription))", isError: true, source: .daemonLifecycle)
            }
            return nil
        }
    }

    /// The child's exit is this App's own event. A netd that restarted for a
    /// replaced executable (76) is launched again at once; one that crashed
    /// after serving, after the first backoff interval. A child that never
    /// served is reported by the ensure that launched it.
    private func observeExit(of child: SpawnedDaemonHandle) {
        Task { @MainActor [weak self] in
            var events = child.exitEvents().makeAsyncIterator()
            guard let exit = await events.next(), let self, self.spawnedDaemon === child else { return }
            let served = self.spawnedDaemonServed
            self.spawnedDaemon = nil
            self.spawnedDaemonServed = false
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
    /// The child's exit, or nil if it is still running at `deadline`.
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
