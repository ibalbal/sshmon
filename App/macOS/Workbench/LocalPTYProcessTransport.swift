import Darwin
import Foundation

/// Low-level POSIX PTY transport (`openpty` + `posix_spawn`) for local `This Mac` sessions.
/// Enforces N10 by preserving user proxy environment variables untouched.
enum LocalPTYProcessTransport {
    private static let preservedProxyKeys: Set<String> = [
        "HTTP_PROXY", "HTTPS_PROXY", "NO_PROXY", "ALL_PROXY",
        "http_proxy", "https_proxy", "no_proxy", "all_proxy"
    ]

    /// Builds child environment preserving user's native proxy settings strictly untouched (N10).
    static func buildEnvironment(
        base: [String: String],
        additionalEnv: [String: String] = [:]
    ) -> [String: String] {
        var env: [String: String] = [:]
        for (key, value) in base {
            if preservedProxyKeys.contains(key) {
                env[key] = value
                continue
            }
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

    #if !SSHMON_MAS
    static func openAndSpawn(
        cols: UInt16,
        rows: UInt16,
        directory: String,
        command: String?,
        additionalEnv: [String: String]
    ) throws -> (pid: pid_t, box: PTYMasterDescriptorBox) {
        var ws = winsize(ws_row: rows, ws_col: cols, ws_xpixel: 0, ws_ypixel: 0)
        var masterFD: Int32 = -1
        var slaveFD: Int32 = -1
        var slaveName = [CChar](repeating: 0, count: Int(PATH_MAX))
        guard Darwin.openpty(&masterFD, &slaveFD, &slaveName, nil, &ws) == 0,
              masterFD >= 0, slaveFD >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { if slaveFD >= 0 { Darwin.close(slaveFD) } }
        _ = fcntl(masterFD, F_SETFD, FD_CLOEXEC)
        _ = fcntl(slaveFD, F_SETFD, FD_CLOEXEC)

        let slavePath = slaveName.withUnsafeBufferPointer { ptr in
            ptr.baseAddress.map { String(cString: $0) } ?? ""
        }
        guard !slavePath.isEmpty else {
            Darwin.close(masterFD)
            throw POSIXError(.ENOENT)
        }

        let baseEnv = ProcessInfo.processInfo.environment
        let env = buildEnvironment(base: baseEnv, additionalEnv: additionalEnv)
        let shellPath = resolveLoginShell(environment: baseEnv)
        let argv = resolveArgv(shellPath: shellPath, command: command)
        let workDir = resolveWorkingDirectory(directory)

        do {
            let pid = try spawn(
                executablePath: shellPath,
                argv: argv,
                environment: env,
                slavePath: slavePath,
                workingDirectory: workDir
            )
            let flags = fcntl(masterFD, F_GETFL)
            if flags >= 0 { _ = fcntl(masterFD, F_SETFL, flags | O_NONBLOCK) }
            let box = PTYMasterDescriptorBox(fd: masterFD)
            masterFD = -1
            return (pid, box)
        } catch {
            if masterFD >= 0 { Darwin.close(masterFD) }
            throw error
        }
    }

    private static func spawn(
        executablePath: String,
        argv: [String],
        environment: [String: String],
        slavePath: String,
        workingDirectory: String
    ) throws -> pid_t {
        var fa: posix_spawn_file_actions_t?
        let faInit = posix_spawn_file_actions_init(&fa)
        guard faInit == 0 else { throw POSIXError(POSIXErrorCode(rawValue: faInit) ?? .ENOMEM) }
        defer { posix_spawn_file_actions_destroy(&fa) }

        let chdirRC: Int32
        if #available(macOS 26.0, *) {
            chdirRC = posix_spawn_file_actions_addchdir(&fa, workingDirectory)
        } else {
            chdirRC = posix_spawn_file_actions_addchdir_np(&fa, workingDirectory)
        }
        for rc in [
            posix_spawn_file_actions_addopen(&fa, STDIN_FILENO, slavePath, O_RDWR, 0),
            posix_spawn_file_actions_adddup2(&fa, STDIN_FILENO, STDOUT_FILENO),
            posix_spawn_file_actions_adddup2(&fa, STDIN_FILENO, STDERR_FILENO),
            chdirRC
        ] where rc != 0 {
            throw POSIXError(POSIXErrorCode(rawValue: rc) ?? .EBADF)
        }

        var attr: posix_spawnattr_t?
        let attrInit = posix_spawnattr_init(&attr)
        guard attrInit == 0 else { throw POSIXError(POSIXErrorCode(rawValue: attrInit) ?? .ENOMEM) }
        defer { posix_spawnattr_destroy(&attr) }

        let flags = Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT)
        let flagRC = posix_spawnattr_setflags(&attr, flags)
        guard flagRC == 0 else { throw POSIXError(POSIXErrorCode(rawValue: flagRC) ?? .EINVAL) }

        var cArgs: [UnsafeMutablePointer<CChar>?] = argv.map { strdup($0) }
        cArgs.append(nil)
        defer { cArgs.forEach { if let p = $0 { free(p) } } }
        let envStrings = environment.map { "\($0.key)=\($0.value)" }
        var cEnv: [UnsafeMutablePointer<CChar>?] = envStrings.map { strdup($0) }
        cEnv.append(nil)
        defer { cEnv.forEach { if let p = $0 { free(p) } } }

        var childPID: pid_t = 0
        let rc = posix_spawn(&childPID, executablePath, &fa, &attr, cArgs, cEnv)
        guard rc == 0, childPID > 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: rc) ?? .EIO)
        }
        return childPID
    }
    #endif
}

final class PTYMasterDescriptorBox: @unchecked Sendable {
    private let lock = NSLock()
    private var fd: Int32

    init(fd: Int32) { self.fd = fd }

    var rawFD: Int32 { lock.withLock { fd } }

    func readAvailable() -> (bytes: [UInt8], eof: Bool) {
        let current = lock.withLock { fd }
        guard current >= 0 else { return ([], true) }
        var collected: [UInt8] = []
        var buf = [UInt8](repeating: 0, count: 16_384)
        while collected.count < 131_072 {
            let n = buf.withUnsafeMutableBytes { raw in Darwin.read(current, raw.baseAddress!, raw.count) }
            if n > 0 {
                collected.append(contentsOf: buf[0..<n])
                if n < buf.count { break }
            } else if n == 0 {
                return (collected, true)
            } else if errno == EINTR {
                continue
            } else if errno == EAGAIN || errno == EWOULDBLOCK {
                break
            } else {
                return (collected, true)
            }
        }
        return (collected, false)
    }

    func write(_ bytes: [UInt8]) {
        guard !bytes.isEmpty else { return }
        let current = lock.withLock { fd }
        guard current >= 0 else { return }
        bytes.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            while offset < raw.count {
                let n = Darwin.write(current, base.advanced(by: offset), raw.count - offset)
                if n > 0 { offset += n }
                else if n < 0 && errno == EINTR { continue }
                else if n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) { usleep(1_000) }
                else { break }
            }
        }
    }

    func resize(cols: UInt16, rows: UInt16) {
        let current = lock.withLock { fd }
        guard current >= 0 else { return }
        var ws = winsize(ws_row: rows, ws_col: cols, ws_xpixel: 0, ws_ypixel: 0)
        _ = ioctl(current, TIOCSWINSZ, &ws)
    }

    func closeOnce() {
        let closing = lock.withLock { () -> Int32 in
            let current = fd; fd = -1; return current
        }
        if closing >= 0 { Darwin.close(closing) }
    }
}
