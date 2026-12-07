import Darwin
import Foundation

/// Low-level POSIX PTY transport (`forkpty` w/ real `TIOCSCTTY`, `IUTF8`, and `SIGPIPE` reset)
/// plus zombie-free asynchronous child reaping.
/// Enforces N10 by preserving user proxy environment variables strictly untouched.
enum LocalPTYProcessTransport {
    private static let preservedProxyKeys: Set<String> = [
        "HTTP_PROXY", "HTTPS_PROXY", "NO_PROXY", "ALL_PROXY",
        "http_proxy", "https_proxy", "no_proxy", "all_proxy"
    ]

    static let reapQueue = DispatchQueue(
        label: "com.airtty.local-pty.reap",
        qos: .utility,
        attributes: .concurrent
    )

    /// Builds child environment preserving user's native proxy settings strictly untouched (N10).
    static func buildEnvironment(
        base: [String: String],
        additionalEnv: [String: String] = [:]
    ) -> [String: String] {
        var env: [String: String] = [:]
        for (key, value) in base {
            if preservedProxyKeys.contains(key) { env[key] = value; continue }
            if key == "TERM" || key.hasPrefix("LC_") { continue }
            if key == "LANG", !isUTF8Locale(value) { continue }
            env[key] = value
        }
        for (key, value) in additionalEnv {
            guard !preservedProxyKeys.contains(key),
                  !key.isEmpty, !key.contains("="),
                  !key.contains("\0"), !value.contains("\0") else { continue }
            env[key] = value
        }
        if env["LANG"] == nil { env["LANG"] = "en_US.UTF-8" }
        if env["COLORTERM"] == nil { env["COLORTERM"] = "truecolor" }
        env["TERM"] = "xterm-256color"
        return env
    }

    static func resolveLoginShell(environment: [String: String]) -> String {
        let candidates = [
            environment["SHELL"]?.trimmingCharacters(in: .whitespacesAndNewlines),
            "/bin/zsh", "/bin/bash", "/bin/sh"
        ].compactMap { $0 }.filter { !$0.isEmpty }
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) } ?? "/bin/sh"
    }

    static func resolveArgv(shellPath: String, command: String?) -> [String] {
        if let cmd = command?.trimmingCharacters(in: .whitespacesAndNewlines), !cmd.isEmpty {
            return [shellPath, "-l", "-i", "-c", cmd]
        }
        return [shellPath, "-l"]
    }

    static func resolveWorkingDirectory(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let expanded: String
        if trimmed.isEmpty || trimmed == "~" {
            expanded = NSHomeDirectory()
        } else if trimmed.hasPrefix("~/") {
            expanded = (NSHomeDirectory() as NSString).appendingPathComponent(String(trimmed.dropFirst(2)))
        } else {
            expanded = (trimmed as NSString).expandingTildeInPath
        }
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: expanded, isDirectory: &isDir), isDir.boolValue {
            return expanded
        }
        return NSHomeDirectory()
    }

    private static func isUTF8Locale(_ value: String) -> Bool {
        let upper = value.uppercased()
        return upper.contains("UTF-8") || upper.contains("UTF8")
    }

    static func decodeWaitStatus(_ raw: Int32) -> Int32 {
        let sig = raw & 0x7f
        return sig == 0 ? ((raw >> 8) & 0xff) : (128 + sig)
    }

    #if !SSHMON_MAS
    /// Spawns child via `forkpty` (`openpty` + `fork` + `login_tty` / `TIOCSCTTY`) so `/dev/tty`,
    /// `Ctrl-C` (`SIGINT`), `SIGWINCH`, and zsh/TUI job control work reliably on macOS 15+.
    static func openAndSpawn(
        cols: UInt16,
        rows: UInt16,
        directory: String,
        command: String?,
        additionalEnv: [String: String],
        ioQueue: DispatchQueue
    ) throws -> LocalPTYChildHandle {
        let baseEnv = ProcessInfo.processInfo.environment
        let env = buildEnvironment(base: baseEnv, additionalEnv: additionalEnv)
        let shellPath = resolveLoginShell(environment: baseEnv)
        let argv = resolveArgv(shellPath: shellPath, command: command)
        let workDir = resolveWorkingDirectory(directory)
        return try forkAndExec(
            executablePath: shellPath, argv: argv, environment: env,
            workingDirectory: workDir, cols: cols, rows: rows, ioQueue: ioQueue
        )
    }

    static func forkAndExec(
        executablePath: String,
        argv: [String],
        environment: [String: String],
        workingDirectory: String,
        cols: UInt16,
        rows: UInt16,
        ioQueue: DispatchQueue
    ) throws -> LocalPTYChildHandle {
        guard let cExec = strdup(executablePath) else { throw POSIXError(.ENOMEM) }
        defer { free(cExec) }
        guard let cDir = strdup(workingDirectory) else { throw POSIXError(.ENOMEM) }
        defer { free(cDir) }
        guard let cArgs = allocCStringArray(argv) else { throw POSIXError(.ENOMEM) }
        defer { freeCStringArray(cArgs, count: argv.count) }
        let envStrings = environment.map { "\($0.key)=\($0.value)" }
        guard let cEnv = allocCStringArray(envStrings) else { throw POSIXError(.ENOMEM) }
        defer { freeCStringArray(cEnv, count: envStrings.count) }

        var ws = winsize(ws_row: rows, ws_col: cols, ws_xpixel: 0, ws_ypixel: 0)
        var emptyMask = sigset_t()
        sigemptyset(&emptyMask)
        var defaultAction = sigaction()
        sigemptyset(&defaultAction.sa_mask)
        defaultAction.sa_flags = 0
        let maxFD = min(max(Int32(256), Darwin.getdtablesize()), Int32(16_384))

        var masterFD: Int32 = -1
        let pid = Darwin.forkpty(&masterFD, nil, nil, &ws)
        if pid < 0 {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        if pid == 0 {
            // Strictly async-signal-safe syscalls between forkpty and execve.
            var tio = termios()
            if tcgetattr(STDIN_FILENO, &tio) == 0 {
                tio.c_iflag |= tcflag_t(IUTF8)
                _ = tcsetattr(STDIN_FILENO, TCSANOW, &tio)
            }
            var mask = emptyMask
            _ = sigprocmask(SIG_SETMASK, &mask, nil)
            var sa = defaultAction
            _ = sigaction(SIGPIPE, &sa, nil)
            _ = sigaction(SIGINT, &sa, nil)
            _ = sigaction(SIGQUIT, &sa, nil)
            _ = sigaction(SIGTSTP, &sa, nil)
            _ = sigaction(SIGTTIN, &sa, nil)
            _ = sigaction(SIGTTOU, &sa, nil)
            _ = sigaction(SIGHUP, &sa, nil)
            _ = sigaction(SIGTERM, &sa, nil)
            var fd: Int32 = 3
            while fd < maxFD {
                _ = Darwin.close(fd)
                fd += 1
            }
            _ = Darwin.chdir(cDir)
            _ = Darwin.execve(cExec, cArgs, cEnv)
            Darwin._exit(127)
        }

        _ = fcntl(masterFD, F_SETFD, FD_CLOEXEC)
        let flags = fcntl(masterFD, F_GETFL)
        if flags >= 0 { _ = fcntl(masterFD, F_SETFL, flags | O_NONBLOCK) }
        var masterTio = termios()
        if tcgetattr(masterFD, &masterTio) == 0 {
            masterTio.c_iflag |= tcflag_t(IUTF8)
            _ = tcsetattr(masterFD, TCSANOW, &masterTio)
        }
        let box = PTYMasterDescriptorBox(fd: masterFD, ioQueue: ioQueue)
        return LocalPTYChildHandle(pid: pid, box: box, ioQueue: ioQueue)
    }

    static func terminateAndReapAsync(pid: pid_t) {
        guard pid > 0 else { return }
        if Darwin.kill(-pid, SIGHUP) != 0 && errno == ESRCH { _ = Darwin.kill(pid, SIGHUP) }
        if Darwin.kill(-pid, SIGTERM) != 0 && errno == ESRCH { _ = Darwin.kill(pid, SIGTERM) }
        reapQueue.async {
            var rawStatus: Int32 = 0
            for _ in 0..<30 {
                let rc = Darwin.waitpid(pid, &rawStatus, WNOHANG)
                if rc == pid || (rc == -1 && errno == ECHILD) { return }
                if rc == -1 && errno == EINTR { continue }
                Thread.sleep(forTimeInterval: 0.02)
            }
            if Darwin.kill(-pid, SIGKILL) != 0 && errno == ESRCH { _ = Darwin.kill(pid, SIGKILL) }
            while true {
                let rc = Darwin.waitpid(pid, &rawStatus, 0)
                if rc == pid || (rc == -1 && errno == ECHILD) { return }
                if rc == -1 && errno == EINTR { continue }
                return
            }
        }
    }

    private static func allocCStringArray(_ strings: [String]) -> UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>? {
        let ptr = UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>.allocate(capacity: strings.count + 1)
        for (idx, item) in strings.enumerated() {
            guard let dup = strdup(item) else {
                for prev in 0..<idx { free(ptr[prev]) }
                ptr.deallocate()
                return nil
            }
            ptr[idx] = dup
        }
        ptr[strings.count] = nil
        return ptr
    }

    private static func freeCStringArray(_ ptr: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>, count: Int) {
        for idx in 0..<count { free(ptr[idx]) }
        ptr.deallocate()
    }
    #endif
}
