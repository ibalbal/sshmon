import Darwin
import Foundation
import Observation
import ServiceManagement
import SSHMonShared

enum DaemonLaunchAgentStatus: String, Equatable, Sendable {
    case enabled
    case requiresApproval
    case notRegistered
    case notFound
    case unsupportedInSandbox
    case unknown

    var displayMessage: String {
        switch self {
        case .enabled:
            return "后台守护进程 LaunchAgent 已启用。"
        case .requiresApproval:
            return "后台守护进程已注册，等待系统设置 → 通用 → 登录项批准；当前使用独立会话保活。"
        case .notRegistered:
            return "后台守护进程 LaunchAgent 未注册；当前使用独立会话保活。"
        case .notFound:
            return "未在应用包内检测到 LaunchAgent 清单；当前使用独立会话保活。"
        case .unsupportedInSandbox:
            return "App Store 沙盒版使用进程内核心，不支持外部 LaunchAgent。"
        case .unknown:
            return "系统返回未知 LaunchAgent 状态；当前使用独立会话保活。"
        }
    }
}

enum DaemonLaunchMode: String, Equatable, Sendable {
    case launchAgent
    case detachedSetsid
    case reattachedExisting
    case inProcess
}

protocol DaemonLaunchAgentServicing: Sendable {
    var plistName: String { get }
    var isPlistBundled: Bool { get }
    func currentStatus() -> DaemonLaunchAgentStatus
    func register() throws
    func startRegistered() async throws
    func unregister() async throws
}

struct SystemDaemonLaunchAgentService: DaemonLaunchAgentServicing {
    let plistName: String

    init(plistName: String = DaemonLaunchAgentController.defaultPlistName) {
        self.plistName = plistName
    }

    var isPlistBundled: Bool {
        #if SSHMON_MAS
        return false
        #else
        guard Bundle.main.bundlePath.hasSuffix(".app") else { return false }
        let plistURL = Bundle.main.bundleURL
            .appendingPathComponent("Contents/Library/LaunchAgents", isDirectory: true)
            .appendingPathComponent(plistName)
        return FileManager.default.fileExists(atPath: plistURL.path)
        #endif
    }

    func currentStatus() -> DaemonLaunchAgentStatus {
        #if SSHMON_MAS
        return .unsupportedInSandbox
        #else
        guard isPlistBundled else { return .notFound }
        switch SMAppService.agent(plistName: plistName).status {
        case .enabled: return .enabled
        case .requiresApproval: return .requiresApproval
        case .notRegistered: return .notRegistered
        case .notFound: return .notFound
        @unknown default: return .unknown
        }
        #endif
    }

    func register() throws {
        #if SSHMON_MAS
        return
        #else
        try SMAppService.agent(plistName: plistName).register()
        #endif
    }

    func startRegistered() async throws {
        #if SSHMON_MAS
        throw POSIXError(.ENOTSUP)
        #else
        let label = (plistName as NSString).deletingPathExtension
        let process = Process()
        let (events, exit) = AsyncStream<Int32>.makeStream(bufferingPolicy: .bufferingNewest(1))
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        // With no -k, kickstart can start a stopped, loaded agent without
        // interrupting a running instance and its terminal sessions.
        process.arguments = ["kickstart", "gui/\(getuid())/\(label)"]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.terminationHandler = { completed in
            exit.yield(completed.terminationStatus)
            exit.finish()
        }
        try Task.checkCancellation()
        try process.run()
        defer { if process.isRunning { process.terminate() } }

        var iterator = events.makeAsyncIterator()
        guard let code = await iterator.next() else { throw CancellationError() }
        try Task.checkCancellation()
        guard code == 0 else { throw AirTTYLaunchAgentStartError.exitCode(code) }
        #endif
    }

    func unregister() async throws {
        #if SSHMON_MAS
        return
        #else
        try await SMAppService.agent(plistName: plistName).unregister()
        #endif
    }
}

private enum AirTTYLaunchAgentStartError: LocalizedError {
    case exitCode(Int32)

    var errorDescription: String? {
        switch self {
        case .exitCode(let code): "无法启动 LaunchAgent（launchctl 退出码 \(code)）"
        }
    }
}

/// Manages optional `SMAppService.agent` registration for the macOS Direct
/// `airtty-netd` helper and reports status so callers can transparently fall
/// back to a `setsid`-detached launch in ad-hoc / unapproved builds.
@MainActor
@Observable
final class DaemonLaunchAgentController {
    nonisolated static let defaultPlistName = "\(BrandConstants.bundleIDPrefix).netd.plist"

    private(set) var status: DaemonLaunchAgentStatus
    private(set) var lastError: String?
    private(set) var lastLaunchMode: DaemonLaunchMode?

    @ObservationIgnored private let service: any DaemonLaunchAgentServicing

    init(service: any DaemonLaunchAgentServicing = SystemDaemonLaunchAgentService()) {
        self.service = service
        self.status = service.currentStatus()
    }

    var plistName: String { service.plistName }
    var isPlistBundled: Bool { service.isPlistBundled }

    @discardableResult
    func refreshStatus() -> DaemonLaunchAgentStatus {
        let latest = service.currentStatus()
        status = latest
        return latest
    }

    /// Registers the bundled LaunchAgent if available. Never throws so callers
    /// can smoothly fall back to `setsid`-detached spawning when ad-hoc signed
    /// or waiting for Login Items approval.
    @discardableResult
    func ensureRegisteredIfBundled() -> DaemonLaunchAgentStatus {
        #if SSHMON_MAS
        status = .unsupportedInSandbox
        return status
        #else
        guard service.isPlistBundled else {
            status = .notFound
            return status
        }
        let current = refreshStatus()
        guard current == .notRegistered else {
            if current == .enabled { lastError = nil }
            return current
        }
        do {
            try service.register()
            lastError = nil
        } catch {
            lastError = error.localizedDescription
        }
        return refreshStatus()
        #endif
    }

    func requestStartIfBundled() async -> Bool {
        guard !Task.isCancelled, isPlistBundled else { return false }
        if refreshStatus() != .enabled {
            // New registration starts the bundled agent via RunAtLoad.
            return ensureRegisteredIfBundled() == .enabled
        }
        do {
            try await service.startRegistered()
            lastError = nil
            return true
        } catch {
            if !Task.isCancelled { lastError = error.localizedDescription }
            return false
        }
    }

    func unregister() async {
        #if SSHMON_MAS
        status = .unsupportedInSandbox
        #else
        do {
            try await service.unregister()
            lastError = nil
        } catch {
            lastError = error.localizedDescription
        }
        _ = refreshStatus()
        #endif
    }

    func recordLaunchMode(_ mode: DaemonLaunchMode) {
        lastLaunchMode = mode
    }
}

#if !SSHMON_MAS
/// Spawns `airtty-netd` in its own POSIX session (`POSIX_SPAWN_SETSID`) with
/// `stdin`/`stdout` bound to `/dev/null`, `stderr` redirected to an open log fd,
/// and all unrelated descriptors closed (`POSIX_SPAWN_CLOEXEC_DEFAULT`).
enum DetachedDaemonSpawner {
    static func spawn(
        executableURL: URL,
        arguments: [String],
        environment: [String: String],
        stderrFileDescriptor: Int32
    ) throws -> SpawnedDaemonHandle {
        var fileActions: posix_spawn_file_actions_t?
        let faInit = posix_spawn_file_actions_init(&fileActions)
        guard faInit == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: faInit) ?? .ENOMEM)
        }
        defer { posix_spawn_file_actions_destroy(&fileActions) }

        // Redirect stderr BEFORE reopening fd 0/1 to /dev/null so that if
        // stderrFileDescriptor happens to be 0 or 1, it is duplicated to fd 2
        // before being overwritten by /dev/null.
        let stderrActionRC = stderrFileDescriptor == STDERR_FILENO
            ? posix_spawn_file_actions_addinherit_np(&fileActions, STDERR_FILENO)
            : posix_spawn_file_actions_adddup2(&fileActions, stderrFileDescriptor, STDERR_FILENO)
        for rc in [
            stderrActionRC,
            posix_spawn_file_actions_addopen(&fileActions, STDIN_FILENO, "/dev/null", O_RDONLY, 0),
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

        let spawnFlags = Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT)
        let flagRC = posix_spawnattr_setflags(&attr, spawnFlags)
        guard flagRC == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: flagRC) ?? .EINVAL)
        }

        let execPath = executableURL.path
        let argvStrings = [execPath] + arguments
        var cArgs: [UnsafeMutablePointer<CChar>?] = argvStrings.map { strdup($0) }
        cArgs.append(nil)
        defer { cArgs.forEach { if let p = $0 { free(p) } } }

        let envStrings = environment.map { "\($0.key)=\($0.value)" }
        var cEnv: [UnsafeMutablePointer<CChar>?] = envStrings.map { strdup($0) }
        cEnv.append(nil)
        defer { cEnv.forEach { if let p = $0 { free(p) } } }

        var childPID: pid_t = 0
        let rc = posix_spawn(&childPID, execPath, &fileActions, &attr, cArgs, cEnv)
        guard rc == 0, childPID > 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: rc) ?? .EIO)
        }
        return SpawnedDaemonHandle(pid: childPID)
    }
}
#endif
