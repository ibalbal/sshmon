import Darwin
import Foundation
import IOKit.pwr_mgt
import SSHMonCore
import SSHMonShared
import SSHMonSSHMac

extension MeshDaemonController {
    // MARK: - Serialized Lifecycle Coordination

    /// Serializes every netd ensure and restart across `await` suspension
    /// points, so two of them never launch, kickstart or restart at once.
    func runExclusiveLifecycleOperation(
        coalesceWithExisting: Bool = false,
        _ operation: @escaping @MainActor () async -> EnsureDaemonOutcome
    ) async -> EnsureDaemonOutcome {
        if coalesceWithExisting, let existing = inFlightLifecycleTask {
            return await existing.value
        }
        while let existing = inFlightLifecycleTask {
            _ = await existing.value
        }
        guard !isShuttingDown else { return .failed(feedback: nil) }
        let opID = UUID()
        // Clear inside the task body before it completes so MainActor waiters never spin on a finished task.
        let task = Task<EnsureDaemonOutcome, Never> { @MainActor [weak self] in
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
        let outcome = await runExclusiveLifecycleOperation(coalesceWithExisting: true) { [self] in
            await performEnsureDaemonRunningIfNeeded()
        }
        return applyEnsureOutcome(outcome, silent: silent)
    }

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

    // MARK: - Directories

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
