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

/// Positive kernel identity of a running LaunchAgent job instance (`pid` plus
/// process start timestamp so PID reuse cannot alias two instances).
struct DaemonLaunchAgentJobIdentity: Equatable, Sendable {
    let pid: Int32
    let startSeconds: UInt64
    let startMicroseconds: UInt64
}

/// Authoritative runtime state of the LaunchAgent job in `launchd`, queried
/// read-only via `launchctl print` (never sends signals).
enum DaemonLaunchAgentJobState: Equatable, Sendable {
    case running(DaemonLaunchAgentJobIdentity)
    case stopped
    case indeterminate
}

/// launchd, through the bundled LaunchAgent, is the sole owner of netd's
/// lifecycle in managed mode (P2-11 patch F.1). The App registers the agent,
/// inspects its runtime state read-only, asks launchd to start it, and, after
/// verified user confirmation, asks launchd to restart it.
protocol DaemonLaunchAgentServicing: Sendable {
    var plistName: String { get }
    var isPlistBundled: Bool { get }
    func currentStatus() -> DaemonLaunchAgentStatus
    func currentJobState() async -> DaemonLaunchAgentJobState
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

    func currentJobState() async -> DaemonLaunchAgentJobState {
        #if SSHMON_MAS
        return .indeterminate
        #else
        guard !Task.isCancelled else { return .indeterminate }
        let label = (plistName as NSString).deletingPathExtension
        let process = Process()
        let stdout = Pipe()
        let (events, exit) = AsyncStream<Int32>.makeStream(bufferingPolicy: .bufferingNewest(1))
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        process.arguments = ["print", "gui/\(getuid())/\(label)"]
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        process.terminationHandler = { completed in
            exit.yield(completed.terminationStatus)
            exit.finish()
        }
        do {
            try process.run()
        } catch {
            return .indeterminate
        }
        let outputData = await Task.detached(priority: .utility) {
            stdout.fileHandleForReading.readDataToEndOfFile()
        }.value
        var iterator = events.makeAsyncIterator()
        guard let code = await iterator.next() else { return .indeterminate }
        if code == AirTTYLaunchAgentStartError.serviceNotFoundExitCode {
            return .stopped
        }
        guard code == 0 else { return .indeterminate }
        let text = String(decoding: outputData, as: UTF8.self)
        return Self.parseLaunchctlPrintJobState(stdout: text, processStartTime: Self.readProcessStartTime)
        #endif
    }

    nonisolated static func parseLaunchctlPrintJobState(
        stdout: String,
        processStartTime: (Int32) -> (UInt64, UInt64)?
    ) -> DaemonLaunchAgentJobState {
        var parsedPID: Int32?
        var parsedState: String?
        for rawLine in stdout.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if parsedPID == nil, line.hasPrefix("pid = ") {
                let value = line.dropFirst("pid = ".count).trimmingCharacters(in: .whitespaces)
                if let pid = Int32(value), pid > 0 { parsedPID = pid }
            } else if parsedState == nil, line.hasPrefix("state = ") {
                parsedState = String(line.dropFirst("state = ".count)).trimmingCharacters(in: .whitespaces)
            }
        }
        if let pid = parsedPID {
            guard let (sec, usec) = processStartTime(pid) else { return .indeterminate }
            return .running(DaemonLaunchAgentJobIdentity(pid: pid, startSeconds: sec, startMicroseconds: usec))
        }
        if let parsedState,
           parsedState == "not running" || parsedState == "waiting" || parsedState == "spawn scheduled" {
            return .stopped
        }
        return .indeterminate
    }

    #if !SSHMON_MAS
    private nonisolated static func readProcessStartTime(pid: Int32) -> (UInt64, UInt64)? {
        var bsdInfo = proc_bsdinfo()
        let expected = Int32(MemoryLayout<proc_bsdinfo>.size)
        let actual = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &bsdInfo, expected)
        guard actual == expected else { return nil }
        return (bsdInfo.pbi_start_tvsec, bsdInfo.pbi_start_tvusec)
    }
    #endif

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

enum AirTTYLaunchAgentStartError: LocalizedError, Equatable, Sendable {
    static let serviceNotFoundExitCode: Int32 = 113

    case exitCode(Int32)

    var isServiceNotFound: Bool {
        self == .exitCode(Self.serviceNotFoundExitCode)
    }

    var errorDescription: String? {
        switch self {
        case .exitCode(let code): L10n.format("launchctl 退出码 %d", code)
        }
    }
}

enum DaemonLaunchAgentKickstartResult: Equatable, Sendable {
    case started
    case fallbackToApp(status: DaemonLaunchAgentStatus, reason: NetdDiagnosticDetail?)
    case failed(NetdDiagnosticDetail)
    case cancelled
}

@MainActor
@Observable
final class DaemonLaunchAgentController {
    nonisolated static let defaultPlistName = "\(BrandConstants.bundleIDPrefix).netd.plist"

    private(set) var status: DaemonLaunchAgentStatus
    private(set) var lastFailure: NetdDiagnosticDetail?

    @ObservationIgnored private let service: any DaemonLaunchAgentServicing

    init(service: any DaemonLaunchAgentServicing = SystemDaemonLaunchAgentService()) {
        self.service = service
        self.status = .unknown
    }

    var plistName: String { service.plistName }
    var isPlistBundled: Bool { service.isPlistBundled }

    @discardableResult
    func refreshStatus() -> DaemonLaunchAgentStatus {
        let latest = service.currentStatus()
        status = latest
        return latest
    }

    func currentJobState() async -> DaemonLaunchAgentJobState {
        await service.currentJobState()
    }

    func ensureRegistered() throws -> DaemonLaunchAgentStatus {
        #if SSHMON_MAS
        status = .unsupportedInSandbox
        return status
        #else
        guard service.isPlistBundled else {
            status = .notFound
            return status
        }
        switch refreshStatus() {
        case .enabled, .requiresApproval:
            return status
        case .notRegistered, .notFound, .unsupportedInSandbox, .unknown:
            break
        }
        do {
            try service.register()
        } catch {
            lastFailure = .from(error)
            _ = refreshStatus()
            throw error
        }
        lastFailure = nil
        return refreshStatus()
        #endif
    }

    func startDetailed() async -> DaemonLaunchAgentKickstartResult { await kickstartDetailed(restarting: false) }
    func restartDetailed() async -> DaemonLaunchAgentKickstartResult { await kickstartDetailed(restarting: true) }
    func openLoginItemsSettings() { service.openLoginItemsSettings() }

    private func kickstartDetailed(restarting: Bool) async -> DaemonLaunchAgentKickstartResult {
        guard !Task.isCancelled else { return .cancelled }
        do {
            try await service.kickstart(restarting: restarting)
            return resolveCompletedKickstartSuccess()
        } catch let error as AirTTYLaunchAgentStartError where error.isServiceNotFound && service.isPlistBundled {
            return await recoverMissingServiceAndStart(originalError: error)
        } catch {
            return resolveCompletedKickstartFailure(error)
        }
    }

    /// Resolves any completed kickstart success against cancellation and
    /// current authoritative approval so approval revocation during an async
    /// kickstart or exit-113 probe always transitions cleanly to `.withApp`.
    private func resolveCompletedKickstartSuccess() -> DaemonLaunchAgentKickstartResult {
        guard !Task.isCancelled else { return .cancelled }
        let latest = refreshStatus()
        guard latest == .enabled else {
            lastFailure = nil
            return .fallbackToApp(status: latest, reason: nil)
        }
        lastFailure = nil
        return .started
    }

    private func resolveCompletedKickstartFailure(_ error: any Error) -> DaemonLaunchAgentKickstartResult {
        if Task.isCancelled { return .cancelled }
        let latest = refreshStatus()
        let detail = NetdDiagnosticDetail.from(error)
        lastFailure = detail
        if latest != .enabled {
            return .fallbackToApp(status: latest, reason: latest == .requiresApproval ? nil : detail)
        }
        return .failed(detail)
    }

    /// When `backgroundtaskmanagementd` reports `.enabled` but `launchd` has no
    /// job (`exit 113`), refresh authoritative status, re-submit the bundled
    /// plist once, and start non-destructively (`restarting: false`) so any
    /// replacement already spawned by `RunAtLoad = true` is never terminated.
    private func recoverMissingServiceAndStart(
        originalError: AirTTYLaunchAgentStartError
    ) async -> DaemonLaunchAgentKickstartResult {
        #if SSHMON_MAS
        let detail = NetdDiagnosticDetail.from(originalError)
        lastFailure = detail
        return .failed(detail)
        #else
        guard !Task.isCancelled else { return .cancelled }
        let authoritative = refreshStatus()
        guard authoritative == .enabled else {
            lastFailure = nil
            return .fallbackToApp(status: authoritative, reason: nil)
        }

        do {
            try service.register()
        } catch let registerError {
            guard !Task.isCancelled else { return .cancelled }
            let afterRegisterFailure = refreshStatus()
            guard afterRegisterFailure == .enabled else {
                let detail = NetdDiagnosticDetail.from(registerError)
                lastFailure = detail
                return .fallbackToApp(
                    status: afterRegisterFailure,
                    reason: afterRegisterFailure == .requiresApproval ? nil : detail
                )
            }
            // Non-destructive probe before unregistering protects any job
            // restored concurrently while the first kickstart was in flight.
            do {
                try await service.kickstart(restarting: false)
                return resolveCompletedKickstartSuccess()
            } catch let probeError as AirTTYLaunchAgentStartError where probeError.isServiceNotFound {
                guard !Task.isCancelled else { return .cancelled }
                let beforeUnregister = refreshStatus()
                guard beforeUnregister == .enabled else {
                    lastFailure = nil
                    return .fallbackToApp(status: beforeUnregister, reason: nil)
                }
            } catch let probeError {
                return resolveCompletedKickstartFailure(probeError)
            }

            do {
                try await service.unregister()
                guard !Task.isCancelled else { return .cancelled }
                try service.register()
            } catch let reregisterError {
                return resolveCompletedKickstartFailure(reregisterError)
            }
        }

        guard !Task.isCancelled else { return .cancelled }
        let afterSubmit = refreshStatus()
        guard afterSubmit == .enabled else {
            lastFailure = nil
            return .fallbackToApp(status: afterSubmit, reason: nil)
        }

        do {
            try await service.kickstart(restarting: false)
            return resolveCompletedKickstartSuccess()
        } catch let retryError {
            return resolveCompletedKickstartFailure(retryError)
        }
        #endif
    }

    func unregister() async {
        #if SSHMON_MAS
        status = .unsupportedInSandbox
        #else
        do {
            try await service.unregister()
            lastFailure = nil
        } catch {
            lastFailure = .from(error)
        }
        _ = refreshStatus()
        #endif
    }
}
