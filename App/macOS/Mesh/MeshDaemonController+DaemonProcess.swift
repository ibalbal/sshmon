import Darwin
import Foundation
import IOKit.pwr_mgt
import SSHMonCore
import SSHMonSSHMac

extension MeshDaemonController {
    // MARK: - Daemon Process & Log Management

    @discardableResult
    func ensureDaemonRunningIfNeeded(silent: Bool = false) async -> Bool {
        guard !isDemo, !isShuttingDown else { return isDemo }
        if usesInProcessEngine {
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
            let runningBinaryMismatchesBundle: Bool = {
                guard Bundle.main.bundlePath.hasSuffix(".app"),
                      let expectedPath = expectedNetdURL?.resolvingSymlinksInPath().path else {
                    return false
                }
                let runningPID = MeshIPCClient.resolveListeningDaemonPID(socketPath: controlSocketPath)
                    ?? (reachable.pid > 1 ? pid_t(reachable.pid) : nil)
                guard let runningPID,
                      let actualRawPath = MeshIPCClient.executablePath(forPID: runningPID) else {
                    return false
                }
                let actualPath = URL(fileURLWithPath: actualRawPath).resolvingSymlinksInPath().path
                return actualPath != expectedPath
            }()
            let requiresUpgrade = autoLaunchDaemon
                && !usesInjectedIPCClient
                && expectedNetdURL != nil
                && (!MeshDaemonStatus.isVersionCompatible(reachable.version) || runningBinaryMismatchesBundle)
            if !requiresUpgrade {
                applyStatus(reachable)
                return true
            }
            await stopExistingDaemonForUpgrade(reportedPID: reachable.pid)
        }
        guard autoLaunchDaemon else {
            if !silent {
                setBanner(MeshIPCError.daemonUnavailable.localizedDescription, isError: true)
            }
            return false
        }
        guard let netdURL = netdURLProvider?() ?? SSHAppSupport.netdURL() else {
            if !silent {
                setBanner("未找到组网组件 sshmon-netd，请通过 scripts/build-app.sh 编译完整应用包。", isError: true)
            }
            return false
        }
        var logStartOffset: UInt64?
        if daemonProcess?.isRunning != true {
            do {
                try prepareDirectories()
                let (logHandle, startOffset) = try openDaemonLogFileHandle()
                defer { try? logHandle.close() }
                logStartOffset = startOffset
                let proc = Process()
                proc.executableURL = netdURL
                proc.arguments = [
                    "daemon",
                    "--state-dir", stateDirectory.path,
                    "--control-socket", controlSocketPath,
                    "--watch-ppid", "\(getpid())"
                ]
                var env = ProcessInfo.processInfo.environment
                for key in Array(env.keys) where key.hasPrefix("LC_") {
                    env.removeValue(forKey: key)
                }
                if env["LANG"] == nil {
                    env["LANG"] = "en_US.UTF-8"
                }
                proc.environment = env
                proc.standardInput = FileHandle.nullDevice
                proc.standardOutput = FileHandle.nullDevice
                proc.standardError = logHandle
                try proc.run()
                daemonProcess = proc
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
                applyStatus(readyStatus)
                return true
            }
            if let proc = daemonProcess, !proc.isRunning {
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
            } else if let proc = daemonProcess, !proc.isRunning {
                detail = "（进程退出码 \(proc.terminationStatus)，请重新通过 scripts/build-app.sh 或最新 Xcode 工程编译签名）"
            }
            setBanner("本地组网守护进程启动失败\(detail)", isError: true)
        }
        return false
    }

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

    @discardableResult
    func restartDaemonForBridgeUpgrade() async -> Bool {
        guard !isDemo, !isShuttingDown else { return isDemo }
        if usesInProcessEngine {
            return await ensureDaemonRunningIfNeeded(silent: true)
        }
        await stopExistingDaemonForUpgrade(reportedPID: status.pid)
        return await ensureDaemonRunningIfNeeded(silent: true)
    }

    func stopExistingDaemonForUpgrade(reportedPID: Int) async {
        guard !usesInProcessEngine else { return }
        let socketPath = controlSocketPath
        let kernelPID = MeshIPCClient.resolveListeningDaemonPID(socketPath: socketPath)
        let candidatePID: pid_t? = {
            if let kernelPID { return kernelPID }
            let raw = pid_t(reportedPID)
            return MeshIPCClient.isSSHMonNetdProcess(pid: raw) ? raw : nil
        }()

        if let proc = daemonProcess {
            daemonProcess = nil
            if proc.isRunning {
                proc.terminate()
            }
        }

        try? await client.shutdown(timeout: 0.6)

        if let pid = candidatePID {
            _ = Darwin.kill(pid, SIGTERM)
            for _ in 0..<20 {
                if Darwin.kill(pid, 0) != 0 { break }
                try? await Task.sleep(for: .milliseconds(35))
            }
            if Darwin.kill(pid, 0) == 0 {
                _ = Darwin.kill(pid, SIGKILL)
                for _ in 0..<10 {
                    if Darwin.kill(pid, 0) != 0 { break }
                    try? await Task.sleep(for: .milliseconds(25))
                }
            }
        }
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
        }
    }

    func shutdown() {
        guard !isShuttingDown else { return }
        isShuttingDown = true
        cancelTOTPChallenge()
        pollTask?.cancel()
        pollTask = nil
        cancelSnapshotSyncTasks()
        releaseSleepAssertion()
        guard let proc = daemonProcess else { return }
        daemonProcess = nil
        if proc.isRunning {
            proc.terminate()
            DispatchQueue.global(qos: .utility).async {
                let deadline = Date().addingTimeInterval(0.8)
                while proc.isRunning && Date() < deadline {
                    Thread.sleep(forTimeInterval: 0.03)
                }
                if proc.isRunning {
                    _ = Darwin.kill(proc.processIdentifier, SIGKILL)
                }
            }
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
            let reason = "SSH Mon 组网内网入口保持在线" as CFString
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
