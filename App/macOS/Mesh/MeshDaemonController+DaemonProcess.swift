import Darwin
import Foundation
import IOKit.pwr_mgt
import SSHMonCore
import SSHMonShared
import SSHMonSSHMac

extension MeshDaemonController {
    // MARK: - Serialized Lifecycle Coordination

    /// Serializes all daemon start, stop, and hot-upgrade sequences across `await`
    /// suspension points so concurrent callers cannot race `stopExistingDaemonForUpgrade`
    /// against `DetachedDaemonSpawner.spawn` or unlink a freshly bound `c.sock`.
    func runExclusiveLifecycleOperation(
        coalesceWithExisting: Bool = false,
        _ operation: @escaping @MainActor () async -> Bool
    ) async -> Bool {
        if coalesceWithExisting, let existing = inFlightLifecycleTask {
            return await existing.value
        }
        while let existing = inFlightLifecycleTask {
            _ = await existing.value
        }
        guard !isShuttingDown else { return false }
        let opID = UUID()
        // Clear inside the task body before it completes so MainActor waiters never spin on a finished task.
        let task = Task<Bool, Never> { @MainActor [weak self] in
            defer { self?.clearInFlightLifecycleTask(id: opID) }
            return await operation()
        }
        inFlightLifecycleTask = task
        inFlightLifecycleTaskID = opID
        let result = await task.value
        clearInFlightLifecycleTask(id: opID)
        return result
    }

    // MARK: - Daemon Process & Log Management

    @discardableResult
    func ensureDaemonRunningIfNeeded(silent: Bool = false) async -> Bool {
        guard !isDemo, !isShuttingDown else { return isDemo }
        return await runExclusiveLifecycleOperation(coalesceWithExisting: true) { [self] in
            await performEnsureDaemonRunningIfNeeded(silent: silent)
        }
    }

    @discardableResult
    func performEnsureDaemonRunningIfNeeded(silent: Bool = false) async -> Bool {
        guard !isDemo, !isShuttingDown else { return isDemo }
        if usesInProcessEngine {
            launchAgentController.recordLaunchMode(.inProcess)
            if !SSHInProcessCoreRegistry.shared.isAvailable {
                guard autoLaunchDaemon,
                      MacInProcessCoreBridge.bootstrapIfNeeded(stateDirectory: stateDirectory) else {
                    if !silent {
                        setBanner(InProcessSSHError.backendUnavailable.localizedDescription, isError: true, source: .daemonLifecycle)
                    }
                    return false
                }
            }
            if case .success(let reachable) = await probeDaemonStatus(timeout: 2) {
                applyStatus(reachable)
            }
            return true
        }
        let probe = await probeDaemonStatus(timeout: 1.2)
        if case .success(let reachable) = probe {
            guard !isShuttingDown else { return false }
            let expectedNetdURL = netdURLProvider?() ?? SSHAppSupport.netdURL()
            let detectedReason = await evaluateUpgradeReason(for: reachable, expectedNetdURL: expectedNetdURL)
            guard !isShuttingDown else { return false }
            let upgradeReason = detectedReason ?? preservedBridgeUpgradeReason(for: reachable)
            if let upgradeReason {
                if reachable.activePTYCount > 0 {
                    recordPendingDaemonUpgrade(
                        activePTYCount: reachable.activePTYCount,
                        runningPID: reachable.pid,
                        runningVersion: reachable.version,
                        reason: upgradeReason,
                        silent: silent
                    )
                    if spawnedDaemon == nil { launchAgentController.recordLaunchMode(.reattachedExisting) }
                    applyStatus(reachable)
                    return true
                }
                pendingDaemonUpgrade = nil
                guard await stopExistingDaemonForUpgrade(reportedPID: reachable.pid) else { return false }
            } else {
                pendingDaemonUpgrade = nil
                if spawnedDaemon == nil { launchAgentController.recordLaunchMode(.reattachedExisting) }
                applyStatus(reachable)
                return true
            }
        }
        guard !isShuttingDown else { return false }
        guard autoLaunchDaemon else {
            if !silent, case .failure(let error) = probe {
                setBanner(cleanLabel(error.localizedDescription), isError: true, source: .daemonLifecycle)
            }
            return false
        }
        #if SSHMON_MAS
        if !silent {
            setBanner(InProcessSSHError.backendUnavailable.localizedDescription, isError: true, source: .daemonLifecycle)
        }
        return false
        #else
        return await startOrRecoverDaemon(silent: silent)
        #endif
    }

    func probeDaemonStatus(timeout: TimeInterval) async -> Result<MeshDaemonStatus, any Error> {
        do {
            return .success(try await client.status(timeout: timeout))
        } catch {
            return .failure(error)
        }
    }

    #if !SSHMON_MAS
    private func startOrRecoverDaemon(silent: Bool) async -> Bool {
        let deadline = ContinuousClock.now + Self.daemonStartupTimeout
        var logStartOffset: UInt64?
        do {
            if let handle = spawnedDaemon, handle.isRunning {
                do {
                    let ready = try await waitForDaemonReadiness(observing: handle, until: deadline)
                    return finishDaemonStartup(ready)
                } catch AirTTYDaemonStartupError.exited {
                    // A down link can precede process exit. Replace only the old
                    // owned process in this operation, even without another down.
                }
            }

            guard !isShuttingDown else { return false }
            try prepareDirectories()
            let previousSocket = AirTTYControlSocketIdentity(path: controlSocketPath)
            if usesDefaultDaemonPaths, !usesInjectedIPCClient, launchAgentController.isPlistBundled {
                do {
                    let ready = try await waitForDaemonReadiness(
                        observing: nil, replacing: previousSocket, starting: launchAgentController, until: deadline
                    )
                    launchAgentController.recordLaunchMode(.launchAgent)
                    return finishDaemonStartup(ready)
                } catch AirTTYDaemonStartupError.launchAgentUnavailable {
                    // Registration or kickstart was declined. Detached startup
                    // still uses the same absolute deadline.
                }
            }
            guard let netdURL = netdURLProvider?() ?? SSHAppSupport.netdURL() else {
                if !silent {
                    setBanner("未找到组网组件 sshmon-netd，请通过 scripts/build-app.sh 编译完整应用包。", isError: true, source: .daemonLifecycle)
                }
                return false
            }
            let binaryHash = await Self.cachedBinarySHA256(at: netdURL)
            guard !isShuttingDown else { return false }
            do {
                let (logHandle, startOffset) = try openDaemonLogFileHandle()
                defer { try? logHandle.close() }
                logStartOffset = startOffset
                spawnedDaemon = try spawnDaemon(netdURL, logHandle: logHandle)
            } catch {
                if !silent {
                    setBanner("无法启动本地组网守护进程：\(cleanLabel(error.localizedDescription))", isError: true, source: .daemonLifecycle)
                }
                return false
            }
            launchedBinarySHA256 = binaryHash
            launchAgentController.recordLaunchMode(.detachedSetsid)
            let ready = try await waitForDaemonReadiness(observing: spawnedDaemon, replacing: previousSocket, until: deadline)
            return finishDaemonStartup(ready)
        } catch {
            guard !isShuttingDown, !silent else { return false }
            var detail = cleanLabel(error.localizedDescription)
            if let logStartOffset, let log = readDaemonLogSnippet(fromOffset: logStartOffset, maxBytes: 512), !log.isEmpty {
                detail += " · " + log
            }
            setBanner("本地组网守护进程启动失败（\(detail)）", isError: true, source: .daemonLifecycle)
            return false
        }
    }

    private func spawnDaemon(_ url: URL, logHandle: FileHandle) throws -> SpawnedDaemonHandle {
        var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("LC_") }
        if environment["LANG"] == nil { environment["LANG"] = "en_US.UTF-8" }
        return try DetachedDaemonSpawner.spawn(
            executableURL: url,
            arguments: ["daemon", "--state-dir", stateDirectory.path, "--control-socket", controlSocketPath],
            environment: environment,
            stderrFileDescriptor: logHandle.fileDescriptor
        )
    }

    private func finishDaemonStartup(_ status: MeshDaemonStatus) -> Bool {
        guard !isShuttingDown else { return false }
        pendingDaemonUpgrade = nil
        applyStatus(status)
        return true
    }
    #endif

    // MARK: - Daemon Log Files

    func openDaemonLogFileHandle() throws -> (handle: FileHandle, startOffset: UInt64) {
        try prepareDirectories()
        let logPath = daemonLogURL.path
        let rotatedPath = daemonRotatedLogURL.path
        var existingStat = stat()
        if Darwin.lstat(logPath, &existingStat) == 0 {
            guard (existingStat.st_mode & S_IFMT) == S_IFREG,
                  existingStat.st_uid == getuid() else {
                throw POSIXError(.ELOOP)
            }
            if Int64(existingStat.st_size) > Self.maxDaemonLogBytes {
                _ = Darwin.unlink(rotatedPath)
                if Darwin.rename(logPath, rotatedPath) == 0 {
                    _ = Darwin.chmod(rotatedPath, mode_t(0o600))
                }
            }
        } else if errno != ENOENT {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }

        let fd = Darwin.open(logPath, O_CREAT | O_WRONLY | O_APPEND | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
        guard fd >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EACCES)
        }
        var openedStat = stat()
        guard Darwin.fstat(fd, &openedStat) == 0,
              (openedStat.st_mode & S_IFMT) == S_IFREG,
              openedStat.st_uid == getuid() else {
            Darwin.close(fd)
            throw POSIXError(.ELOOP)
        }
        _ = Darwin.fchmod(fd, mode_t(0o600))
        let endPos = Darwin.lseek(fd, 0, SEEK_END)
        let startOffset = UInt64(max(0, endPos >= 0 ? endPos : openedStat.st_size))
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        return (handle, startOffset)
    }

    func readDaemonLogSnippet(fromOffset offset: UInt64, maxBytes: Int = 512) -> String? {
        guard maxBytes > 0 else { return nil }
        let fd = Darwin.open(daemonLogURL.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }
        var st = stat()
        guard Darwin.fstat(fd, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_uid == getuid() else {
            return nil
        }
        guard Darwin.lseek(fd, off_t(offset), SEEK_SET) >= 0 else { return nil }
        var buffer = [UInt8](repeating: 0, count: maxBytes)
        var collected = Data()
        while collected.count < maxBytes {
            let remaining = maxBytes - collected.count
            let bytesRead = buffer.withUnsafeMutableBytes { raw -> Int in
                Darwin.read(fd, raw.baseAddress!, min(remaining, raw.count))
            }
            if bytesRead > 0 {
                collected.append(contentsOf: buffer[0..<bytesRead])
            } else if bytesRead == -1 && errno == EINTR {
                continue
            } else {
                break
            }
        }
        guard !collected.isEmpty else { return nil }
        let decoded = String(decoding: collected.prefix(maxBytes), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return decoded.isEmpty ? nil : decoded
    }

    // MARK: - Stop, Upgrade & Directories

    @discardableResult
    func restartDaemonForBridgeUpgrade(force: Bool = false) async -> Bool {
        guard !isDemo, !isShuttingDown else { return isDemo }
        return await runExclusiveLifecycleOperation { [self] in
            guard !isShuttingDown else { return false }
            if usesInProcessEngine {
                return await performEnsureDaemonRunningIfNeeded(silent: true)
            }
            if !force, case .success(let latest) = await probeDaemonStatus(timeout: 1.2), latest.activePTYCount > 0 {
                recordPendingDaemonUpgrade(
                    activePTYCount: latest.activePTYCount,
                    runningPID: latest.pid,
                    runningVersion: latest.version,
                    reason: .bridgeUpgradeRequested,
                    silent: false
                )
                applyStatus(latest)
                return false
            }
            pendingDaemonUpgrade = nil
            guard await stopExistingDaemonForUpgrade(reportedPID: status.pid) else { return false }
            let succeeded = await performEnsureDaemonRunningIfNeeded(silent: true)
            lastUpgradeSucceeded = succeeded
            upgradeCompletionGeneration &+= 1
            return succeeded
        }
    }

    @discardableResult
    func stopExistingDaemonForUpgrade(reportedPID: Int) async -> Bool {
        guard !usesInProcessEngine else { return true }
        let owned = spawnedDaemon
        let target = daemonStopTarget(reportedPID: reportedPID)
        let launchAgentManaged = isDaemonManagedByLaunchAgent(matchingHandle: target === owned ? owned : nil)

        let stopped: Bool
        if let target {
            if let owned, owned !== target {
                async let ownedStopped = owned.stop(forceOnTimeout: true)
                let targetStopped = await target.stop(forceOnTimeout: !launchAgentManaged)
                stopped = await ownedStopped && targetStopped
            } else {
                stopped = await target.stop(forceOnTimeout: !launchAgentManaged)
            }
        } else {
            // The HTTP endpoint can stop an older daemon that has no reliably
            // identifiable PID. Recheck reachability in the serialized startup.
            do {
                try await client.shutdown(timeout: 0.6)
            } catch {
                if Task.isCancelled { return false }
            }
            stopped = true
        }

        guard stopped, !isShuttingDown else {
            if !isShuttingDown {
                setBanner("后台守护进程未在停止期限内退出。", isError: true, source: .daemonLifecycle)
            }
            return false
        }
        spawnedDaemon = nil
        launchedBinarySHA256 = nil
        return true
    }

    private func daemonStopTarget(reportedPID: Int) -> SpawnedDaemonHandle? {
        if !usesInjectedIPCClient,
           let listening = MeshIPCClient.resolveListeningDaemonPID(socketPath: controlSocketPath) {
            if let owned = spawnedDaemon, owned.pid == listening { return owned }
            return SpawnedDaemonHandle.observingExternal(pid: listening)
        }
        if let owned = spawnedDaemon, owned.isRunning { return owned }
        guard let reported = pid_t(exactly: reportedPID),
              MeshIPCClient.isSSHMonNetdProcess(pid: reported) else { return nil }
        return SpawnedDaemonHandle.observingExternal(pid: reported)
    }

    func isDaemonManagedByLaunchAgent(matchingHandle: SpawnedDaemonHandle?) -> Bool {
        matchingHandle == nil && (launchAgentController.lastLaunchMode == .launchAgent
            || (usesDefaultDaemonPaths && launchAgentController.status == .enabled))
    }

    func prepareDirectories() throws {
        let fm = FileManager.default
        try fm.createDirectory(at: stateDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: stateDirectory.path)

        let socketDir = URL(fileURLWithPath: controlSocketPath).deletingLastPathComponent()
        if fm.fileExists(atPath: socketDir.path) {
            var st = stat()
            guard lstat(socketDir.path, &st) == 0,
                  (st.st_mode & S_IFMT) == S_IFDIR,
                  st.st_uid == getuid() else {
                throw MeshIPCError.socketPermissionDenied
            }
            try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: socketDir.path)
        } else {
            try fm.createDirectory(at: socketDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: socketDir.path)
        }
    }

    /// Detaches UI polling/assertions by default (`stopBackgroundDaemon == false`) so
    /// `airtty-netd` and managed PTYs survive GUI quit. Pass `true` (e.g. `⌥⌘Q`) to
    /// send `SIGTERM` to the background daemon.
    func shutdown(stopBackgroundDaemon: Bool = false) async {
        guard !isShuttingDown else { return }
        isShuttingDown = true
        stopObservingDaemonLink()
        cancelTOTPChallenge()
        pollTask?.cancel()
        pollTask = nil
        inFlightLifecycleTask?.cancel()
        cancelSnapshotSyncTasks()
        releaseSleepAssertion()

        let owned = spawnedDaemon
        let target = stopBackgroundDaemon && !isDemo && !usesInProcessEngine
            ? daemonStopTarget(reportedPID: status.pid) : nil
        spawnedDaemon = nil
        guard let target else { return }
        // A LaunchAgent receives only SIGTERM. A signal exit would be treated
        // as a crash by launchd and could restart it as this App quits.
        let launchAgentManaged = isDaemonManagedByLaunchAgent(matchingHandle: target === owned ? owned : nil)
        await target.stop(forceOnTimeout: !launchAgentManaged)
    }

    // MARK: - Idle Sleep Prevention (IOPMAssertion)

    func setPreventSleepWhenConnector(_ enabled: Bool) {
        preventSleepWhenConnector = enabled
        if !isDemo {
            defaults.set(enabled, forKey: "mesh.prevent-sleep-connector.v1")
        }
        updateSleepAssertion()
    }

    func updateSleepAssertion() {
        if isDemo {
            sleepAssertionActive = preventSleepWhenConnector && status.selfPolicy.actAsConnector
            return
        }
        let shouldHold = !isShuttingDown && preventSleepWhenConnector && status.loggedIn && status.selfPolicy.actAsConnector
        if shouldHold && !sleepAssertionActive {
            var assertionID = IOPMAssertionID(0)
            let reason = "AirTTY 组网内网入口保持在线" as CFString
            let kr = IOPMAssertionCreateWithName(
                kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
                IOPMAssertionLevel(kIOPMAssertionLevelOn),
                reason,
                &assertionID
            )
            if kr == kIOReturnSuccess {
                sleepAssertionID = assertionID
                sleepAssertionActive = true
            }
        } else if !shouldHold && sleepAssertionActive {
            releaseSleepAssertion()
        }
    }

    func releaseSleepAssertion() {
        if !isDemo && sleepAssertionActive {
            IOPMAssertionRelease(sleepAssertionID)
        }
        sleepAssertionID = IOPMAssertionID(0)
        sleepAssertionActive = false
    }
}
