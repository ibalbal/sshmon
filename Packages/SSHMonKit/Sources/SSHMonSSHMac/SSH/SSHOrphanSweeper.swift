#if os(macOS)
import Darwin
import Foundation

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
        stagingRootDirectory: URL? = nil,
        additionalStagingRoots: [URL] = []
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

        let defaultTempURL = FileManager.default.temporaryDirectory
        let defaultTempPath = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true).standardizedFileURL.path
        let primaryStagingRoot: URL
        if let stagingRootDirectory {
            primaryStagingRoot = stagingRootDirectory
        } else if tempDirectory.standardizedFileURL.path == defaultTempPath {
            primaryStagingRoot = defaultTempURL
        } else {
            primaryStagingRoot = tempDirectory
        }
        var seenRoots: Set<String> = [primaryStagingRoot.standardizedFileURL.path]
        sweepStagingDirectories(in: primaryStagingRoot, currentPID: currentPID)
        for extraRoot in additionalStagingRoots {
            let key = extraRoot.standardizedFileURL.path
            if seenRoots.insert(key).inserted {
                sweepStagingDirectories(in: extraRoot, currentPID: currentPID)
            }
        }
    }

    public static func sweepStagingDirectories(
        in stagingRoot: URL = FileManager.default.temporaryDirectory,
        currentPID: pid_t = getpid()
    ) {
        let fm = FileManager.default
        let myUID = getuid()
        let now = Date()
        let parentNames = ["airtty-ql-\(myUID)", "airtty-edit-\(myUID)", "sm-ql-\(myUID)", "sm-edit-\(myUID)"]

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
#endif
