#if !SSHMON_MAS
import Darwin
import Foundation

/// Spawns sshmon-netd as this App's child ("with App" mode, P2-11 patch F.1).
/// Its stdin is the read end of a pipe whose write end only the App holds;
/// with `--exit-with-parent` netd exits when that end closes. stdout goes to
/// `/dev/null`, stderr to the log, and every other descriptor is closed
/// (`POSIX_SPAWN_CLOEXEC_DEFAULT`). The child gets its own session so terminal
/// signals sent to the App's process group do not reach it.
enum NetdChildSpawner {
    static func spawn(
        executableURL: URL,
        arguments: [String],
        environment: [String: String],
        stderrFileDescriptor: Int32
    ) throws -> SpawnedDaemonHandle {
        var pipeEnds: [Int32] = [-1, -1]
        guard Darwin.pipe(&pipeEnds) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EMFILE)
        }
        let childEnd = pipeEnds[0]
        let parentEnd = FileHandle(fileDescriptor: pipeEnds[1], closeOnDealloc: true)
        defer { Darwin.close(childEnd) }
        // The App's end must not leak into processes it spawns later.
        guard Darwin.fcntl(pipeEnds[1], F_SETFD, FD_CLOEXEC) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EBADF)
        }

        var fileActions: posix_spawn_file_actions_t?
        let faInit = posix_spawn_file_actions_init(&fileActions)
        guard faInit == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: faInit) ?? .ENOMEM)
        }
        defer { posix_spawn_file_actions_destroy(&fileActions) }

        // Redirect stderr before stdin and stdout, so a log descriptor that is
        // 0 or 1 reaches fd 2 before it is replaced.
        let stderrActionRC = stderrFileDescriptor == STDERR_FILENO
            ? posix_spawn_file_actions_addinherit_np(&fileActions, STDERR_FILENO)
            : posix_spawn_file_actions_adddup2(&fileActions, stderrFileDescriptor, STDERR_FILENO)
        for rc in [
            stderrActionRC,
            posix_spawn_file_actions_adddup2(&fileActions, childEnd, STDIN_FILENO),
            posix_spawn_file_actions_addopen(&fileActions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0)
        ] where rc != 0 {
            throw POSIXError(POSIXErrorCode(rawValue: rc) ?? .EBADF)
        }

        var attr: posix_spawnattr_t?
        let attrInit = posix_spawnattr_init(&attr)
        guard attrInit == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: attrInit) ?? .ENOMEM)
        }
        defer { posix_spawnattr_destroy(&attr) }

        let flagRC = posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT))
        guard flagRC == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: flagRC) ?? .EINVAL)
        }

        let execPath = executableURL.path
        var cArgs: [UnsafeMutablePointer<CChar>?] = ([execPath] + arguments).map { strdup($0) }
        cArgs.append(nil)
        defer { cArgs.forEach { if let p = $0 { free(p) } } }

        var cEnv: [UnsafeMutablePointer<CChar>?] = environment.map { strdup("\($0.key)=\($0.value)") }
        cEnv.append(nil)
        defer { cEnv.forEach { if let p = $0 { free(p) } } }

        var childPID: pid_t = 0
        let rc = posix_spawn(&childPID, execPath, &fileActions, &attr, cArgs, cEnv)
        guard rc == 0, childPID > 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: rc) ?? .EIO)
        }
        return SpawnedDaemonHandle(pid: childPID, parentPipe: parentEnd)
    }
}
#endif
