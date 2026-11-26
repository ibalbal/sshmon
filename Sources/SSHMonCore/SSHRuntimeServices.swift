import Foundation
import Darwin

/// Manages the app-scoped known_hosts store so jump/target HostKeyAlias hashes
/// do not pollute ~/.ssh/known_hosts, and supports explicit trust reset after OS reinstalls.
public enum SSHKnownHostsStore {
    public static var defaultKnownHostsURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true).appendingPathComponent("Library/Application Support", isDirectory: true)
        return base.appendingPathComponent("SSHMon", isDirectory: true).appendingPathComponent("known_hosts")
    }

    public static func ensurePrepared(at url: URL = defaultKnownHostsURL) {
        let directory = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        if !FileManager.default.fileExists(atPath: url.path) {
            FileManager.default.createFile(atPath: url.path, contents: Data(), attributes: [.posixPermissions: 0o600])
        } else {
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        }
    }

    /// OpenSSH checks every file in order and writes newly accepted keys to the first file.
    public static func optionValue(appFile: URL = defaultKnownHostsURL, includeUserDefault: Bool = true) -> String {
        let escaped = appFile.path.replacingOccurrences(of: "\"", with: "\\\"")
        return includeUserDefault ? "\"\(escaped)\" ~/.ssh/known_hosts" : "\"\(escaped)\""
    }

    /// Removes stored host keys for this endpoint after explicit user confirmation.
    /// The next connection will prompt to verify the new SHA256 fingerprint.
    public static func resetHostTrust(for configuration: SSHConnectionConfiguration,
                                      appFile: URL = defaultKnownHostsURL,
                                      includeUserKnownHosts: Bool = true) throws {
        var targets: [String] = []
        if let alias = SSHArguments.hostKeyAlias(configuration) {
            targets.append(alias)
        }
        let host = configuration.host.trimmingCharacters(in: .whitespacesAndNewlines)
        if !host.isEmpty {
            targets.append(host)
            let port = configuration.port ?? 22
            targets.append("[\(host)]:\(port)")
        }

        try removeEntries(targets: targets, in: appFile)

        if includeUserKnownHosts {
            let userKnownHosts = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
                .appendingPathComponent(".ssh/known_hosts")
            if FileManager.default.fileExists(atPath: userKnownHosts.path) {
                // Only remove the exact requested host/alias entries.
                try? removeEntries(targets: targets, in: userKnownHosts)
            }
        }
    }

    static func removeEntries(targets: [String], in fileURL: URL) throws {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return }
        let values = try? fileURL.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey])
        guard values?.isSymbolicLink != true else { return }

        for target in Set(targets) where !target.isEmpty && !target.hasPrefix("-") {
            let keygen = Process()
            keygen.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-keygen")
            keygen.arguments = ["-R", target, "-f", fileURL.path]
            keygen.standardInput = FileHandle.nullDevice
            keygen.standardOutput = FileHandle.nullDevice
            keygen.standardError = FileHandle.nullDevice
            keygen.environment = ["PATH": "/usr/bin:/bin", "LC_ALL": "C"]
            try? keygen.run()
            keygen.waitUntilExit()
        }
        // ssh-keygen -R leaves a .old backup file next to the target; remove only our appFile backup.
        if fileURL.lastPathComponent == "known_hosts" && fileURL.path.contains("/SSHMon/") {
            let backup = URL(fileURLWithPath: fileURL.path + ".old")
            try? FileManager.default.removeItem(at: backup)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
        }
    }
}

/// Cleans up orphaned temporary auth/mux directories and detached ControlMaster processes
/// left behind if the app was previously Force Quit or crashed.
public enum SSHOrphanSweeper {
    public static let ownerFileName = "owner.json"

    public struct OwnerRecord: Codable, Equatable, Sendable {
        public var appPID: Int32
        public var sshPID: Int32
        public var createdAt: Double

        public init(appPID: Int32, sshPID: Int32 = 0, createdAt: Double = Date().timeIntervalSince1970) {
            self.appPID = appPID
            self.sshPID = sshPID
            self.createdAt = createdAt
        }
    }

    public static func writeOwnerRecord(
        in directory: URL,
        appPID: pid_t = getpid(),
        sshPID: pid_t = 0
    ) {
        let myUID = getuid()
        var dirStat = stat()
        guard lstat(directory.path, &dirStat) == 0,
              (dirStat.st_mode & S_IFMT) == S_IFDIR,
              dirStat.st_uid == myUID else {
            return
        }

        let record = OwnerRecord(appPID: appPID, sshPID: sshPID, createdAt: Date().timeIntervalSince1970)
        guard let data = try? JSONEncoder().encode(record) else { return }

        let targetURL = directory.appendingPathComponent(ownerFileName, isDirectory: false)
        let tempURL = directory.appendingPathComponent(".\(ownerFileName).tmp.\(UUID().uuidString)", isDirectory: false)
        let fd = Darwin.open(tempURL.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, mode_t(0o600))
        guard fd >= 0 else { return }

        var wroteAll = true
        _ = Darwin.fchmod(fd, mode_t(0o600))
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            while offset < raw.count {
                let written = Darwin.write(fd, base.advanced(by: offset), raw.count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    wroteAll = false
                    break
                }
                offset += written
            }
        }
        Darwin.close(fd)

        guard wroteAll, Darwin.rename(tempURL.path, targetURL.path) == 0 else {
            _ = Darwin.unlink(tempURL.path)
            return
        }
    }

    static func recordOwner(directory: URL, sshPID: pid_t) {
        writeOwnerRecord(in: directory, appPID: getpid(), sshPID: sshPID)
    }

    public static func sweep(
        in tempDirectory: URL = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true),
        currentPID: pid_t = getpid(),
        stagingRootDirectory: URL? = nil
    ) {
        let fm = FileManager.default
        let myUID = getuid()
        if let items = try? fm.contentsOfDirectory(
            at: tempDirectory,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) {
            let now = Date()
            for item in items where item.lastPathComponent.hasPrefix("sm-")
                && !item.lastPathComponent.hasPrefix("sm-mesh-")
                && !item.lastPathComponent.hasPrefix("sm-ql-")
                && !item.lastPathComponent.hasPrefix("sm-edit-") {
                guard let values = try? item.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey]),
                      values.isSymbolicLink != true, values.isDirectory == true else { continue }
                var statInfo = stat()
                guard lstat(item.path, &statInfo) == 0, statInfo.st_uid == myUID else { continue }

                let ownerURL = item.appendingPathComponent(ownerFileName)
                if let data = try? Data(contentsOf: ownerURL),
                   let record = try? JSONDecoder().decode(OwnerRecord.self, from: data) {
                    if record.appPID == currentPID { continue }
                    if isProcessAlive(record.appPID) { continue }
                    // Previous app instance is gone; close any mux sockets and terminate orphaned ssh master.
                    for socketName in ["mux", "terminal"] {
                        let socketPath = item.appendingPathComponent(socketName).path
                        if fm.fileExists(atPath: socketPath) {
                            requestMuxExit(controlPath: socketPath)
                        }
                    }
                    terminateOrphanedSSHMaster(pid: record.sshPID, uid: myUID)
                    try? fm.removeItem(at: item)
                } else if let modified = values.contentModificationDate, now.timeIntervalSince(modified) > 12 * 3_600 {
                    // Stale unowned sm-* folder from >12h ago.
                    try? fm.removeItem(at: item)
                }
            }
        }

        let defaultTempPath = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true).standardizedFileURL.path
        if let stagingRootDirectory {
            sweepStagingDirectories(in: stagingRootDirectory, currentPID: currentPID)
        } else if tempDirectory.standardizedFileURL.path == defaultTempPath {
            sweepStagingDirectories(in: URL(fileURLWithPath: "/tmp", isDirectory: true), currentPID: currentPID)
        } else {
            sweepStagingDirectories(in: tempDirectory, currentPID: currentPID)
        }
    }

    public static func sweepStagingDirectories(
        in stagingRoot: URL = URL(fileURLWithPath: "/tmp", isDirectory: true),
        currentPID: pid_t = getpid()
    ) {
        let fm = FileManager.default
        let myUID = getuid()
        let now = Date()
        let parentNames = ["sm-ql-\(myUID)", "sm-edit-\(myUID)"]

        for parentName in parentNames {
            let parentURL = stagingRoot.appendingPathComponent(parentName, isDirectory: true)
            var parentStat = stat()
            guard lstat(parentURL.path, &parentStat) == 0,
                  (parentStat.st_mode & S_IFMT) == S_IFDIR,
                  parentStat.st_uid == myUID else {
                continue
            }

            if let children = try? fm.contentsOfDirectory(
                at: parentURL,
                includingPropertiesForKeys: [.contentModificationDateKey],
                options: []
            ) {
                for child in children {
                    var childStat = stat()
                    guard lstat(child.path, &childStat) == 0,
                          (childStat.st_mode & S_IFMT) == S_IFDIR,
                          childStat.st_uid == myUID else {
                        continue
                    }

                    let ownerURL = child.appendingPathComponent(ownerFileName, isDirectory: false)
                    var ownerStat = stat()
                    if lstat(ownerURL.path, &ownerStat) == 0,
                       (ownerStat.st_mode & S_IFMT) == S_IFREG,
                       ownerStat.st_uid == myUID,
                       let data = try? Data(contentsOf: ownerURL),
                       let record = try? JSONDecoder().decode(OwnerRecord.self, from: data) {
                        if record.appPID == currentPID || isProcessAlive(record.appPID) {
                            continue
                        }
                        try? fm.removeItem(at: child)
                    } else {
                        let modified = (try? child.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
                            ?? Date(timeIntervalSince1970: TimeInterval(childStat.st_mtimespec.tv_sec))
                        if now.timeIntervalSince(modified) > 12 * 3_600 {
                            try? fm.removeItem(at: child)
                        }
                    }
                }
            }

            _ = Darwin.rmdir(parentURL.path)
        }
    }

    private static func isProcessAlive(_ pid: pid_t) -> Bool {
        guard pid > 1 else { return false }
        if Darwin.kill(pid, 0) == 0 { return true }
        return errno == EPERM
    }

    private static func requestMuxExit(controlPath: String) {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        proc.arguments = ["-F", "/dev/null", "-o", "BatchMode=yes", "-S", controlPath, "-O", "exit", "localhost"]
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        proc.environment = ["PATH": "/usr/bin:/bin", "LC_ALL": "C"]
        try? proc.run()
        let deadline = Date().addingTimeInterval(0.3)
        while proc.isRunning && Date() < deadline { Thread.sleep(forTimeInterval: 0.02) }
        if proc.isRunning { proc.terminate() }
    }

    private static func terminateOrphanedSSHMaster(pid: pid_t, uid: uid_t) {
        guard pid > 1 else { return }
        var info = proc_bsdinfo()
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, Int32(MemoryLayout<proc_bsdinfo>.size)) == MemoryLayout<proc_bsdinfo>.size,
              info.pbi_uid == uid, info.pbi_ppid == 1 else { return }
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return }
        let nullIndex = buffer.firstIndex(of: 0) ?? buffer.endIndex
        let path = String(decoding: buffer[..<nullIndex].map(UInt8.init(bitPattern:)), as: UTF8.self)
        guard path == "/usr/bin/ssh" else { return }
        _ = Darwin.kill(pid, SIGTERM)
    }
}

/// Prevents SSH handshake storms against jump hosts and enterprise bastions (OpenSSH MaxStartups / Fail2Ban)
/// when waking from sleep or reconnecting multiple servers simultaneously.
public actor SSHHandshakeLimiter {
    public static let shared = SSHHandshakeLimiter()

    private let maxGlobal: Int
    private let maxPerScope: Int
    private let minimumSpacing: TimeInterval
    private var activeGlobal = 0
    private var activeByScope: [String: Int] = [:]
    private var lastStartByScope: [String: ContinuousClock.Instant] = [:]
    private var waiters: [(id: UUID, scope: String, continuation: CheckedContinuation<Void, Never>)] = []

    public init(maxGlobal: Int = 3, maxPerScope: Int = 2, minimumSpacing: TimeInterval = 0.25) {
        self.maxGlobal = max(1, maxGlobal)
        self.maxPerScope = max(1, maxPerScope)
        self.minimumSpacing = max(0, minimumSpacing)
    }

    public func acquire(scope: String) async throws -> @Sendable () -> Void {
        try Task.checkCancellation()
        let waiterID = UUID()
        if !canEnterImmediately(scope: scope) {
            await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    waiters.append((id: waiterID, scope: scope, continuation: continuation))
                }
            } onCancel: {
                Task { await self.cancelWaiter(id: waiterID) }
            }
        } else {
            enter(scope: scope)
        }
        try Task.checkCancellation()

        // Enforce spacing between back-to-back handshakes in the same scope (e.g. same jump bastion).
        if minimumSpacing > 0, let previous = lastStartByScope[scope] {
            let elapsed = previous.duration(to: .now)
            let required = Duration.milliseconds(Int(minimumSpacing * 1000))
            if elapsed < required {
                do {
                    try await Task.sleep(for: required - elapsed)
                } catch {
                    release(scope: scope)
                    throw error
                }
            }
        }
        lastStartByScope[scope] = .now

        let released = OSAllocatedFlag()
        return {
            guard released.trySet() else { return }
            Task { await self.release(scope: scope) }
        }
    }

    private func canEnterImmediately(scope: String) -> Bool {
        waiters.isEmpty && activeGlobal < maxGlobal && (activeByScope[scope] ?? 0) < maxPerScope
    }

    private func enter(scope: String) {
        activeGlobal += 1
        activeByScope[scope, default: 0] += 1
    }

    private func cancelWaiter(id: UUID) {
        if let index = waiters.firstIndex(where: { $0.id == id }) {
            let removed = waiters.remove(at: index)
            removed.continuation.resume()
        }
    }

    private func release(scope: String) {
        activeGlobal = max(0, activeGlobal - 1)
        if let current = activeByScope[scope] {
            if current <= 1 { activeByScope.removeValue(forKey: scope) }
            else { activeByScope[scope] = current - 1 }
        }
        pumpWaiters()
    }

    private func pumpWaiters() {
        var index = 0
        while index < waiters.count && activeGlobal < maxGlobal {
            let candidate = waiters[index]
            if (activeByScope[candidate.scope] ?? 0) < maxPerScope {
                waiters.remove(at: index)
                enter(scope: candidate.scope)
                candidate.continuation.resume()
            } else {
                index += 1
            }
        }
    }
}

private final class OSAllocatedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    func trySet() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if flag { return false }
        flag = true
        return true
    }
}

// MARK: - Unbuffered POSIX Pipe Reader

/// Reads a single available chunk from a pipe without waiting to fill a multi-kilobyte
/// Foundation `FileHandle.read(upToCount:)` buffer and without Objective-C NSExceptions.
enum SSHStreamPipe {
    static func readChunk(from handle: FileHandle, maxBytes: Int = 16_384) -> Data? {
        let capacity = max(256, maxBytes)
        return withExtendedLifetime(handle) {
            let fd = handle.fileDescriptor
            guard fd >= 0 else { return nil }
            var buffer = Data(count: capacity)
            let readCount: Int = buffer.withUnsafeMutableBytes { raw in
                guard let base = raw.baseAddress else { return -1 }
                while true {
                    let count = Darwin.read(fd, base, raw.count)
                    if count < 0 && errno == EINTR { continue }
                    return count
                }
            }
            guard readCount > 0 else { return nil }
            buffer.count = readCount
            return buffer
        }
    }
}
