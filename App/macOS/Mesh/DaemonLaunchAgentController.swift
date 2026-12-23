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
}

/// launchd, through the bundled LaunchAgent, is the sole owner of netd's
/// lifecycle in managed mode (P2-11 patch F.1). The App registers the agent,
/// asks launchd to start it, and, after the user confirms, to restart it.
protocol DaemonLaunchAgentServicing: Sendable {
    var plistName: String { get }
    var isPlistBundled: Bool { get }
    /// Whether the agent's netd serves these paths. The plist starts netd with
    /// its default state directory and socket, so a controller using any
    /// other paths is not served by the agent.
    func serves(controlSocketPath: String, stateDirectory: URL) -> Bool
    func currentStatus() -> DaemonLaunchAgentStatus
    func register() throws
    /// `launchctl kickstart`; with `restarting`, `-k` makes launchd stop the
    /// running instance first.
    func kickstart(restarting: Bool) async throws
    func openLoginItemsSettings()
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

    func serves(controlSocketPath: String, stateDirectory: URL) -> Bool {
        let defaults = AirTTYDataPaths.current()
        return controlSocketPath == defaults.controlSocketPath
            && stateDirectory.standardizedFileURL == defaults.stateDirectory.standardizedFileURL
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
        #if !SSHMON_MAS
        try SMAppService.agent(plistName: plistName).register()
        #endif
    }

    func kickstart(restarting: Bool) async throws {
        #if SSHMON_MAS
        throw POSIXError(.ENOTSUP)
        #else
        let label = (plistName as NSString).deletingPathExtension
        let process = Process()
        let (events, exit) = AsyncStream<Int32>.makeStream(bufferingPolicy: .bufferingNewest(1))
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        // Without -k, kickstart starts a stopped agent and leaves a running
        // one, with its terminal sessions, alone.
        process.arguments = ["kickstart"] + (restarting ? ["-k"] : []) + ["gui/\(getuid())/\(label)"]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.terminationHandler = { completed in
            exit.yield(completed.terminationStatus)
            exit.finish()
        }
        try Task.checkCancellation()
        try process.run()
        var iterator = events.makeAsyncIterator()
        guard let code = await iterator.next() else { throw CancellationError() }
        guard code == 0 else { throw AirTTYLaunchAgentStartError.exitCode(code) }
        #endif
    }

    func openLoginItemsSettings() {
        #if !SSHMON_MAS
        SMAppService.openSystemSettingsLoginItems()
        #endif
    }

    func unregister() async throws {
        #if !SSHMON_MAS
        try await SMAppService.agent(plistName: plistName).unregister()
        #endif
    }
}

private enum AirTTYLaunchAgentStartError: LocalizedError {
    case exitCode(Int32)

    var errorDescription: String? {
        switch self {
        case .exitCode(let code): "无法启动后台服务（launchctl 退出码 \(code)）"
        }
    }
}

@MainActor
@Observable
final class DaemonLaunchAgentController {
    nonisolated static let defaultPlistName = "\(BrandConstants.bundleIDPrefix).netd.plist"

    private(set) var status: DaemonLaunchAgentStatus
    private(set) var lastError: String?

    @ObservationIgnored private let service: any DaemonLaunchAgentServicing

    init(service: any DaemonLaunchAgentServicing = SystemDaemonLaunchAgentService()) {
        self.service = service
        self.status = service.currentStatus()
    }

    var plistName: String { service.plistName }

    /// Whether launchd can own netd for these paths: the agent is bundled and
    /// its netd serves them.
    func canManage(controlSocketPath: String, stateDirectory: URL) -> Bool {
        service.isPlistBundled && service.serves(controlSocketPath: controlSocketPath, stateDirectory: stateDirectory)
    }

    @discardableResult
    func refreshStatus() -> DaemonLaunchAgentStatus {
        let latest = service.currentStatus()
        status = latest
        return latest
    }

    /// Registers the bundled agent unless it already is, and reports the result.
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

    /// Asks launchd to start the agent if it is not running (`kickstart`, no `-k`).
    func start() async -> Bool {
        await kickstart(restarting: false)
    }

    /// Asks launchd to stop and start the agent (`kickstart -k`). Only a user
    /// confirmation leads here: it ends the running netd's sessions.
    func restart() async -> Bool {
        await kickstart(restarting: true)
    }

    func openLoginItemsSettings() {
        service.openLoginItemsSettings()
    }

    private func kickstart(restarting: Bool) async -> Bool {
        do {
            try await service.kickstart(restarting: restarting)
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
}
