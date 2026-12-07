import Darwin
import Foundation
import IOKit.pwr_mgt
import SSHMonCore
import SSHMonShared
import SSHMonSSHMac

extension MeshDaemonController {
    // MARK: - Daemon Process & Log Management

    @discardableResult
    func ensureDaemonRunningIfNeeded(silent: Bool = false) async -> Bool {
        guard !isDemo, !isShuttingDown else { return isDemo }
        if usesInProcessEngine {
            launchAgentController.recordLaunchMode(.inProcess)
            if !SSHInProcessCoreRegistry.shared.isAvailable {
                guard autoLaunchDaemon,
                      MacInProcessCoreBridge.bootstrapIfNeeded(stateDirectory: stateDirectory) else {
                    if !silent {
                        setBanner(InProcessSSHError.backendUnavailable.localizedDescription, isError: true)
                    }
                    return false
                }
            }
            if let reachable = try? await client.status(timeout: 2.0) {
                applyStatus(reachable)
            }
            return true
        }
        if let reachable = try? await client.status(timeout: 1.2) {
            let expectedNetdURL = netdURLProvider?() ?? SSHAppSupport.netdURL()
            if let upgradeReason = evaluateUpgradeReason(for: reachable, expectedNetdURL: expectedNetdURL) {
                if reachable.activePTYCount > 0 {
                    recordPendingDaemonUpgrade(
                        activePTYCount: reachable.activePTYCount,
                        runningPID: reachable.pid,
                        runningVersion: reachable.version,
                        reason: upgradeReason,
                        silent: silent
                    )
                    launchAgentController.recordLaunchMode(.reattachedExisting)
                    applyStatus(reachable)
                    return true
                }
                pendingDaemonUpgrade = nil
                await stopExistingDaemonForUpgrade(reportedPID: reachable.pid)
            } else {
                pendingDaemonUpgrade = nil
                launchAgentController.recordLaunchMode(.reattachedExisting)
                applyStatus(reachable)
                return true
            }
        }
        guard autoLaunchDaemon else {
            if !silent {
                setBanner(MeshIPCError.daemonUnavailable.localizedDescription, isError: true)
            }
            return false
        }
        #if SSHMON_MAS
        if !silent {
            setBanner(InProcessSSHError.backendUnavailable.localizedDescription, isError: true)
        }
        return false
        #else
        if await tryStartViaLaunchAgentIfEligible() {
            return true
        }
        guard let netdURL = netdURLProvider?() ?? SSHAppSupport.netdURL() else {
            if !silent {
                setBanner("未找到组网组件 sshmon-netd，请通过 scripts/build-app.sh 编译完整应用包。", isError: true)
            }
            return false
        }
        var logStartOffset: UInt64?
        if spawnedDaemon?.isRunning != true {
            do {
                try prepareDirectories()
                let (logHandle, startOffset) = try openDaemonLogFileHandle()
                defer { try? logHandle.close() }
                logStartOffset = startOffset
                let args = [
                    "daemon",
                    "--state-dir", stateDirectory.path,
                    "--control-socket", controlSocketPath
                ]
                var env = ProcessInfo.processInfo.environment
                for key in Array(env.keys) where key.hasPrefix("LC_") {
                    env.removeValue(forKey: key)
                }
                if env["LANG"] == nil {
                    env["LANG"] = "en_US.UTF-8"
                }
                let handle = try DetachedDaemonSpawner.spawn(
                    executableURL: netdURL,
                    arguments: args,
                    environment: env,
                    stderrFileDescriptor: logHandle.fileDescriptor
                )
                spawnedDaemon = handle
                launchedBinarySHA256 = Self.binarySHA256(at: netdURL)
                launchAgentController.recordLaunchMode(.detachedSetsid)
            } catch {
                if !silent {
                    setBanner("无法启动本地组网守护进程：\(cleanLabel(error.localizedDescription))", isError: true)
                }
                return false
            }
        }

        for _ in 0..<25 {
            if isShuttingDown { return false }
            if let readyStatus = try? await client.status(timeout: 1.0) {
                pendingDaemonUpgrade = nil
                applyStatus(readyStatus)
                return true
            }
            if let handle = spawnedDaemon, !handle.isRunning {
                break
            }
            try? await Task.sleep(for: .milliseconds(80))
        }
        if !silent {
            var detail = ""
            if let logStartOffset,
               let snippet = readDaemonLogSnippet(fromOffset: logStartOffset, maxBytes: 512),
               !snippet.isEmpty {
                detail = "（" + snippet + "）"
            } else if let handle = spawnedDaemon, let exitCode = handle.terminationStatus {
                detail = "（进程退出码 \(exitCode)，请重新通过 scripts/build-app.sh 或最新 Xcode 工程编译签名）"
            }
            setBanner("本地组网守护进程启动失败\(detail)", isError: true)
        }
        return false
        #endif
    }

    #if !SSHMON_MAS
    private func tryStartViaLaunchAgentIfEligible() async -> Bool {
        guard usesDefaultDaemonPaths,
              !usesInjectedIPCClient,
              launchAgentController.isPlistBundled else {
            return false
        }
        let agentStatus = launchAgentController.ensureRegisteredIfBundled()
        guard agentStatus == .enabled else {
            return false
        }
        for _ in 0..<10 {
            if isShuttingDown { return false }
            if let readyStatus = try? await client.status(timeout: 0.5) {
                pendingDaemonUpgrade = nil
                launchAgentController.recordLaunchMode(.launchAgent)
                applyStatus(readyStatus)
                return true
            }
            try? await Task.sleep(for: .milliseconds(80))
        }
        return false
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

        let fd = Darwin.open(logPath, O_CREAT | O_WRONLY | O_APPEND | O_NOFOLLOW, mode_t(0o600))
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
        let fd = Darwin.open(daemonLogURL.path, O_RDONLY | O_NOFOLLOW)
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
        if usesInProcessEngine {
            return await ensureDaemonRunningIfNeeded(silent: true)
        }
        if !force, let latest = try? await client.status(timeout: 1.2), latest.activePTYCount > 0 {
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
        await stopExistingDaemonForUpgrade(reportedPID: status.pid)
        return await ensureDaemonRunningIfNeeded(silent: true)
    }

    func stopExistingDaemonForUpgrade(reportedPID: Int) async {
        guard !usesInProcessEngine else { return }
        let socketPath = controlSocketPath
        let kernelPID = usesInjectedIPCClient ? nil : MeshIPCClient.resolveListeningDaemonPID(socketPath: socketPath)
        let spawnedPID = spawnedDaemon?.isRunning == true ? spawnedDaemon?.pid : nil
        let candidatePID: pid_t? = {
            if let kernelPID { return kernelPID }
            if let spawnedPID { return spawnedPID }
            let raw = pid_t(reportedPID)
            return MeshIPCClient.isSSHMonNetdProcess(pid: raw) ? raw : nil
        }()

        let existingHandle = spawnedDaemon
        spawnedDaemon = nil
        if let existingHandle, existingHandle.isRunning {
            _ = Darwin.kill(existingHandle.pid, SIGTERM)
        }

        try? await client.shutdown(timeout: 0.6)

        if let pid = candidatePID {
            _ = Darwin.kill(pid, SIGTERM)
            for _ in 0..<20 {
                _ = existingHandle?.pollExitCode()
                if Darwin.kill(pid, 0) != 0 { break }
                try? await Task.sleep(for: .milliseconds(35))
            }
            if Darwin.kill(pid, 0) == 0 {
                _ = Darwin.kill(pid, SIGKILL)
                for _ in 0..<10 {
                    _ = existingHandle?.pollExitCode()
                    if Darwin.kill(pid, 0) != 0 { break }
                    try? await Task.sleep(for: .milliseconds(25))
                }
            }
        }
        existingHandle?.detach()
        launchedBinarySHA256 = nil
        try? FileManager.default.removeItem(atPath: socketPath)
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
    func shutdown(stopBackgroundDaemon: Bool = false) {
        guard !isShuttingDown else { return }
        isShuttingDown = true
        cancelTOTPChallenge()
        pollTask?.cancel()
        pollTask = nil
        cancelSnapshotSyncTasks()
        releaseSleepAssertion()

        let handle = spawnedDaemon
        spawnedDaemon = nil
        guard stopBackgroundDaemon, !isDemo, !usesInProcessEngine else {
            handle?.detach()
            return
        }

        let targetPID: pid_t? = {
            if let handle, handle.isRunning { return handle.pid }
            if !usesInjectedIPCClient,
               let listening = MeshIPCClient.resolveListeningDaemonPID(socketPath: controlSocketPath) {
                return listening
            }
            let reported = pid_t(status.pid)
            return MeshIPCClient.isSSHMonNetdProcess(pid: reported) ? reported : nil
        }()

        guard let pid = targetPID else {
            handle?.detach()
            return
        }
        _ = Darwin.kill(pid, SIGTERM)
        DispatchQueue.global(qos: .utility).async {
            let deadline = Date().addingTimeInterval(0.8)
            while Date() < deadline {
                if let handle, !handle.isRunning { break }
                if handle == nil, Darwin.kill(pid, 0) != 0 { break }
                Thread.sleep(forTimeInterval: 0.03)
            }
            let stillAlive = handle?.isRunning ?? (Darwin.kill(pid, 0) == 0)
            if stillAlive {
                _ = Darwin.kill(pid, SIGKILL)
                _ = handle?.pollExitCode()
            }
            handle?.detach()
        }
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
