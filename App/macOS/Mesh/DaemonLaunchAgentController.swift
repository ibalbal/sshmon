import Darwin
import Dispatch
import Foundation
import ServiceManagement
import SSHMonShared
import Synchronization

enum DaemonLaunchAgentStatus: String, Equatable, Sendable {
    case enabled, requiresApproval, notRegistered, notFound, unsupportedInSandbox, unknown
}

/// Positive kernel identity of a running LaunchAgent job instance (`pid` plus
/// process start timestamp so PID reuse cannot alias two instances).
public struct DaemonLaunchAgentJobIdentity: Equatable, Sendable {
    public let pid: Int32
    public let startSeconds: UInt64
    public let startMicroseconds: UInt64

    public init(pid: Int32, startSeconds: UInt64, startMicroseconds: UInt64) {
        self.pid = pid
        self.startSeconds = startSeconds
        self.startMicroseconds = startMicroseconds
    }
}

/// Authoritative runtime state of the LaunchAgent job in `launchd`, queried
/// read-only via `launchctl print` (never sends signals).
public enum DaemonLaunchAgentJobState: Equatable, Sendable {
    case running(DaemonLaunchAgentJobIdentity)
    case starting, stopped, missing
    case spawnFailed(runs: Int, lastExitCode: Int32)
    case indeterminate
}

/// Platform adapter for the bundled `launchd` LaunchAgent. Executes single
/// system operations and reports typed facts without lifecycle policy or
/// destructive unregistration.
protocol DaemonLaunchAgentServicing: Sendable {
    var plistName: String { get }
    var isPlistBundled: Bool { get }
    func matchesPeer(_ pid: Int32, expected: DaemonLaunchAgentJobIdentity) -> Bool
    func currentStatus() -> DaemonLaunchAgentStatus
    func currentJobState() async -> DaemonLaunchAgentJobState
    func register() throws
    /// `launchctl kickstart`; with `restarting`, `-k` stops the running instance first.
    func kickstart(restarting: Bool) async throws
    func openLoginItemsSettings()
}

enum LaunchctlTerminationReason: Equatable, Sendable { case exit, uncaughtSignal }

struct LaunchctlProcessOutput: Equatable, Sendable {
    let terminationReason: LaunchctlTerminationReason
    let terminationStatus: Int32
    let stdout: Data
}

struct SystemDaemonLaunchAgentService: DaemonLaunchAgentServicing {
    typealias ProcessRunner = @Sendable (_ arguments: [String], _ captureStdout: Bool) async throws -> LaunchctlProcessOutput

    let plistName: String
    private let allowsLaunchdAccess: @Sendable () -> Bool
    private let plistBundledProvider: (@Sendable () -> Bool)?
    private let processRunner: ProcessRunner
    private let processStartTimeProvider: @Sendable (Int32) -> (UInt64, UInt64)?

    nonisolated static let blockingQueue = DispatchQueue(
        label: "com.airtty.launchagent.system", qos: .userInitiated, attributes: .concurrent
    )

    init(
        plistName: String = DaemonLaunchAgentController.defaultPlistName,
        allowsLaunchdAccess: @escaping @Sendable () -> Bool = SystemDaemonLaunchAgentService.defaultAllowsLaunchdAccess,
        isPlistBundled: (@Sendable () -> Bool)? = nil,
        processRunner: @escaping ProcessRunner = { args, capture in
            try await SystemDaemonLaunchAgentService.runProcess(
                executableURL: URL(fileURLWithPath: "/bin/launchctl"), arguments: args, captureStdout: capture
            )
        },
        processStartTime: @escaping @Sendable (Int32) -> (UInt64, UInt64)? = SystemDaemonLaunchAgentService.readProcessStartTime
    ) {
        self.plistName = plistName
        self.allowsLaunchdAccess = allowsLaunchdAccess
        self.plistBundledProvider = isPlistBundled
        self.processRunner = processRunner
        self.processStartTimeProvider = processStartTime
    }

    nonisolated static func defaultAllowsLaunchdAccess() -> Bool {
        #if SSHMON_MAS
        false
        #else
        allowsLaunchdAccess(isXCTestHost: AirTTYProcessKind.isXCTestHost) { AirTTYDataPaths.current().isOverridden }
        #endif
    }

    nonisolated static func allowsLaunchdAccess(isXCTestHost: Bool, isDataRootOverridden: () -> Bool) -> Bool {
        !isXCTestHost && !isDataRootOverridden()
    }

    var isPlistBundled: Bool {
        #if SSHMON_MAS
        return false
        #else
        if let plistBundledProvider { return plistBundledProvider() }
        guard Bundle.main.bundlePath.hasSuffix(".app") else { return false }
        let plistURL = Bundle.main.bundleURL
            .appendingPathComponent("Contents/Library/LaunchAgents", isDirectory: true)
            .appendingPathComponent(plistName)
        return FileManager.default.fileExists(atPath: plistURL.path)
        #endif
    }

    func matchesPeer(_ pid: Int32, expected: DaemonLaunchAgentJobIdentity) -> Bool {
        guard pid == expected.pid, let (seconds, microseconds) = processStartTimeProvider(pid) else { return false }
        return seconds == expected.startSeconds && microseconds == expected.startMicroseconds
    }

    func currentStatus() -> DaemonLaunchAgentStatus {
        #if SSHMON_MAS
        .unsupportedInSandbox
        #else
        guard allowsLaunchdAccess() else { return .unknown }
        guard isPlistBundled else { return .notFound }
        return switch SMAppService.agent(plistName: plistName).status {
        case .enabled: .enabled
        case .requiresApproval: .requiresApproval
        case .notRegistered: .notRegistered
        case .notFound: .notFound
        @unknown default: .unknown
        }
        #endif
    }

    func currentJobState() async -> DaemonLaunchAgentJobState {
        #if SSHMON_MAS
        return .indeterminate
        #else
        guard !Task.isCancelled, allowsLaunchdAccess(), isPlistBundled else { return .indeterminate }
        let label = (plistName as NSString).deletingPathExtension
        let output: LaunchctlProcessOutput
        do { output = try await processRunner(["print", "gui/\(getuid())/\(label)"], true) }
        catch { return .indeterminate }
        guard !Task.isCancelled, output.terminationReason == .exit else { return .indeterminate }
        if output.terminationStatus == AirTTYLaunchAgentStartError.serviceNotFoundExitCode { return .missing }
        guard output.terminationStatus == 0,
              let text = String(data: output.stdout, encoding: .utf8) else { return .indeterminate }
        return Self.parseLaunchctlPrintJobState(stdout: text, processStartTime: processStartTimeProvider)
        #endif
    }

    func register() throws {
        #if SSHMON_MAS
        throw POSIXError(.ENOTSUP)
        #else
        guard allowsLaunchdAccess(), isPlistBundled else { throw POSIXError(.ENOTSUP) }
        try SMAppService.agent(plistName: plistName).register()
        #endif
    }

    func kickstart(restarting: Bool) async throws {
        #if SSHMON_MAS
        throw POSIXError(.ENOTSUP)
        #else
        try Task.checkCancellation()
        guard allowsLaunchdAccess(), isPlistBundled else { throw POSIXError(.ENOTSUP) }
        let label = (plistName as NSString).deletingPathExtension
        let args = ["kickstart"] + (restarting ? ["-k"] : []) + ["gui/\(getuid())/\(label)"]
        let output = try await processRunner(args, false)
        try Task.checkCancellation()
        guard output.terminationReason == .exit else { throw AirTTYLaunchAgentStartError.exitCode(128 + output.terminationStatus) }
        guard output.terminationStatus == 0 else { throw AirTTYLaunchAgentStartError.exitCode(output.terminationStatus) }
        #endif
    }

    func openLoginItemsSettings() {
        #if !SSHMON_MAS
        guard allowsLaunchdAccess() else { return }
        SMAppService.openSystemSettingsLoginItems()
        #endif
    }

    // MARK: - launchctl print Parsing

    private enum ParseBlockState { case beforeRoot, inRoot, inSubBlock, afterRoot }
    private enum LineIndent { case root, topLevel, nestedTabs, malformed }
    private enum ParsedExitCode: Equatable { case code(Int32), neverExited }

    private struct ParsedTopLevelFields {
        var pid: Int32?; var state: String?; var jobState: String?
        var runs: Int?; var lastExitCode: ParsedExitCode?; var hasConflict = false
    }

    /// Parses top-level fields of `launchctl print gui/<uid>/<label>` stdout by tab-indentation framing
    /// (col 0 root, 1-tab entries/sub-blocks, `>=2`-tab nested lines ignored; malformed or unindented inner lines fail closed).
    nonisolated static func parseLaunchctlPrintJobState(stdout: String, processStartTime: (Int32) -> (UInt64, UInt64)?) -> DaemonLaunchAgentJobState {
        var blockState: ParseBlockState = .beforeRoot, fields = ParsedTopLevelFields()
        for rawLine in stdout.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { continue }
            switch (blockState, lineIndent(of: rawLine)) {
            case (.beforeRoot, .root):
                guard !trimmed.contains(" => "), let (_, value) = splitAssignment(trimmed), value == "{" else { return .indeterminate }
                blockState = .inRoot
            case (.beforeRoot, _), (.afterRoot, _), (.inSubBlock, .root), (_, .malformed): return .indeterminate
            case (.inRoot, .root):
                guard trimmed == "}" else { return .indeterminate }; blockState = .afterRoot
            case (.inRoot, .topLevel):
                if trimmed == "}" { return .indeterminate }
                if trimmed == "{" { blockState = .inSubBlock }
                else if !trimmed.contains(" => "), let (key, value) = splitAssignment(trimmed) {
                    if value == "{" { blockState = .inSubBlock } else { recordTopLevelField(key: key, value: value, into: &fields) }
                }
            case (.inSubBlock, .topLevel):
                guard trimmed == "}" else { return .indeterminate }; blockState = .inRoot
            case (.inRoot, .nestedTabs), (.inSubBlock, .nestedTabs): break
            }
        }
        guard case .afterRoot = blockState, !fields.hasConflict else { return .indeterminate }
        if let pid = fields.pid {
            if let state = fields.state, state != "running" && state != "spawning" && state != "xpcproxy" { return .indeterminate }
            if let jobState = fields.jobState,
               ["spawn failed", "exited", "not running", "never ran"].contains(jobState) { return .indeterminate }
            guard let (sec, usec) = processStartTime(pid) else { return .indeterminate }
            return .running(DaemonLaunchAgentJobIdentity(pid: pid, startSeconds: sec, startMicroseconds: usec))
        }

        guard let state = fields.state, fields.jobState != "running" else { return .indeterminate }
        if fields.jobState == "spawn failed" {
            guard state == "spawn scheduled" || state == "not running" || state == "waiting",
                  let runs = fields.runs, runs > 0,
                  case .code(let code) = fields.lastExitCode, code != 0,
                  AirTTYDaemonExit.status(code) != .binaryReplaced else { return .indeterminate }
            return .spawnFailed(runs: runs, lastExitCode: code)
        }

        return switch state {
        case "spawn scheduled", "spawning", "xpcproxy": .starting
        case "not running", "waiting": .stopped
        default: .indeterminate
        }
    }

    private nonisolated static func lineIndent(of rawLine: Substring) -> LineIndent {
        guard let first = rawLine.first, first.isWhitespace else { return .root }
        guard first == "\t", let second = rawLine.dropFirst().first else { return .malformed }
        if second == "\t" { return .nestedTabs }
        return second.isWhitespace ? .malformed : .topLevel
    }

    private nonisolated static func splitAssignment(_ line: String) -> (key: String, value: String)? {
        guard let sep = line.range(of: " = ") else { return nil }
        let key = line[..<sep.lowerBound].trimmingCharacters(in: .whitespaces)
        return key.isEmpty ? nil : (key, line[sep.upperBound...].trimmingCharacters(in: .whitespaces))
    }

    private nonisolated static func recordTopLevelField(key: String, value: String, into fields: inout ParsedTopLevelFields) {
        switch key {
        case "pid": if fields.pid == nil, let pid = Int32(value), pid > 0 { fields.pid = pid } else { fields.hasConflict = true }
        case "state": if fields.state == nil, !value.isEmpty { fields.state = value } else { fields.hasConflict = true }
        case "job state": if fields.jobState == nil, !value.isEmpty { fields.jobState = value } else { fields.hasConflict = true }
        case "runs": if fields.runs == nil, let runs = Int(value), runs >= 0 { fields.runs = runs } else { fields.hasConflict = true }
        case "last exit code": if fields.lastExitCode == nil, let parsed = parseLastExitCode(value) { fields.lastExitCode = parsed } else { fields.hasConflict = true }
        default: break
        }
    }

    private nonisolated static func parseLastExitCode(_ raw: String) -> ParsedExitCode? {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }
        if trimmed == "(never exited)" { return .neverExited }
        let numeric = trimmed.firstIndex(of: ":").map { trimmed[..<$0].trimmingCharacters(in: .whitespaces) } ?? trimmed
        return Int32(numeric).map(ParsedExitCode.code)
    }

    // MARK: - Platform Process & Kernel Helpers

    nonisolated static func runProcess(
        executableURL: URL, arguments: [String], captureStdout: Bool, onLaunch: (@Sendable () -> Void)? = nil
    ) async throws -> LaunchctlProcessOutput {
        #if SSHMON_MAS
        throw POSIXError(.ENOTSUP)
        #else
        return try await LaunchctlProcessExecution().run(
            executableURL: executableURL, arguments: arguments,
            captureStdout: captureStdout, queue: blockingQueue, onLaunch: onLaunch
        )
        #endif
    }

    nonisolated static func readProcessStartTime(pid: Int32) -> (UInt64, UInt64)? {
        #if SSHMON_MAS
        return nil
        #else
        var bsdInfo = proc_bsdinfo()
        let expected = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &bsdInfo, expected) == expected else { return nil }
        return (bsdInfo.pbi_start_tvsec, bsdInfo.pbi_start_tvusec)
        #endif
    }
}

enum AirTTYLaunchAgentStartError: LocalizedError, Equatable, Sendable {
    static let serviceNotFoundExitCode: Int32 = 113
    case exitCode(Int32)
    var isServiceNotFound: Bool { self == .exitCode(Self.serviceNotFoundExitCode) }
    var errorDescription: String? {
        switch self { case .exitCode(let code): L10n.format("launchctl 退出码 %d", code) }
    }
}

@MainActor
final class DaemonLaunchAgentController {
    nonisolated static let defaultPlistName = "\(BrandConstants.bundleIDPrefix).netd.plist"

    let plistName: String
    private let service: any DaemonLaunchAgentServicing

    init(service: any DaemonLaunchAgentServicing = SystemDaemonLaunchAgentService()) {
        self.service = service
        self.plistName = service.plistName
    }

    var isPlistBundled: Bool { service.isPlistBundled }
    func openLoginItemsSettings() { service.openLoginItemsSettings() }

    nonisolated func matchesPeer(_ pid: Int32, expected: DaemonLaunchAgentJobIdentity) -> Bool {
        service.matchesPeer(pid, expected: expected)
    }

    func currentStatus() async -> DaemonLaunchAgentStatus {
        guard !Task.isCancelled else { return .unknown }
        let service = self.service
        do { return try await CancellableBlockingCall<DaemonLaunchAgentStatus>().run(on: SystemDaemonLaunchAgentService.blockingQueue) { service.currentStatus() } }
        catch { return .unknown }
    }

    func currentJobState() async -> DaemonLaunchAgentJobState {
        guard !Task.isCancelled else { return .indeterminate }
        return await service.currentJobState()
    }

    func register() async throws {
        try Task.checkCancellation()
        let service = self.service
        try await CancellableBlockingCall<Void>().run(on: SystemDaemonLaunchAgentService.blockingQueue) { try service.register() }
    }

    func kickstart(restarting: Bool) async throws {
        try Task.checkCancellation()
        try await service.kickstart(restarting: restarting)
    }
}

// MARK: - Off-Main-Thread Cancellable Execution

private final class CancellableBlockingCall<Value: Sendable>: Sendable {
    private typealias ResultCont = CheckedContinuation<Result<Value, any Error>, Never>
    private struct State { var cancelled = false; var continuation: ResultCont? }
    private let state = Mutex(State())

    func run(on queue: DispatchQueue, operation: @escaping @Sendable () throws -> Value) async throws -> Value {
        try Task.checkCancellation()
        let result: Result<Value, any Error> = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let shouldRun = state.withLock { s -> Bool in
                    guard !s.cancelled else { return false }
                    s.continuation = continuation; return true
                }
                guard shouldRun else { continuation.resume(returning: .failure(CancellationError())); return }
                queue.async {
                    let outcome = Result(catching: operation)
                    let cont = self.state.withLock { s -> ResultCont? in defer { s.continuation = nil }; return s.continuation }
                    cont?.resume(returning: outcome)
                }
            }
        } onCancel: {
            let cont = self.state.withLock { s -> ResultCont? in s.cancelled = true; defer { s.continuation = nil }; return s.continuation }
            cont?.resume(returning: .failure(CancellationError()))
        }
        return try result.get()
    }
}

#if !SSHMON_MAS
private struct UncheckedSendableBox<Value>: @unchecked Sendable { let value: Value }

private final class LaunchctlProcessExecution: Sendable {
    private typealias OutputCont = CheckedContinuation<LaunchctlProcessOutput, any Error>

    private struct State {
        var process: UncheckedSendableBox<Process>?; var cancelled = false; var finished = false
        var stdoutResult: Result<Data, any Error>?; var exitInfo: (LaunchctlTerminationReason, Int32)?; var continuation: OutputCont?
    }

    private let state = Mutex(State())

    func run(
        executableURL: URL, arguments: [String], captureStdout: Bool,
        queue: DispatchQueue, onLaunch: (@Sendable () -> Void)? = nil
    ) async throws -> LaunchctlProcessOutput {
        try Task.checkCancellation()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let shouldStart = state.withLock { s -> Bool in
                    guard !s.cancelled else { return false }
                    s.continuation = continuation
                    if !captureStdout { s.stdoutResult = .success(Data()) }
                    return true
                }
                guard shouldStart else { continuation.resume(throwing: CancellationError()); return }
                queue.async {
                    self.startOnQueue(executableURL: executableURL, arguments: arguments, captureStdout: captureStdout, queue: queue, onLaunch: onLaunch)
                }
            }
        } onCancel: { self.cancel() }
    }

    private func startOnQueue(
        executableURL: URL, arguments: [String], captureStdout: Bool,
        queue: DispatchQueue, onLaunch: (@Sendable () -> Void)?
    ) {
        guard !state.withLock({ $0.cancelled }) else { return }
        let process = Process()
        let stdoutPipe = captureStdout ? Pipe() : nil
        process.executableURL = executableURL
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = stdoutPipe ?? FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.terminationHandler = { completed in
            let reason: LaunchctlTerminationReason = completed.terminationReason == .exit ? .exit : .uncaughtSignal
            self.completePart { s in s.process = nil; s.exitInfo = (reason, completed.terminationStatus) }
        }
        do {
            try process.run()
        } catch {
            if let stdoutPipe { Self.closeHandle(stdoutPipe.fileHandleForReading); Self.closeHandle(stdoutPipe.fileHandleForWriting) }
            let cont = state.withLock { s -> OutputCont? in
                s.process = nil; guard !s.finished else { return nil }
                s.finished = true; defer { s.continuation = nil }; return s.continuation
            }
            cont?.resume(throwing: error)
            return
        }
        let abortAfterLaunch = state.withLock { s -> Bool in
            if s.cancelled || s.finished { return true }
            if s.exitInfo == nil { s.process = UncheckedSendableBox(value: process) }
            return false
        }
        if abortAfterLaunch {
            if process.isRunning { process.terminate() }
            if let stdoutPipe { Self.closeHandle(stdoutPipe.fileHandleForReading) }
            return
        }
        onLaunch?()
        if let readHandle = stdoutPipe?.fileHandleForReading {
            let handleBox = UncheckedSendableBox(value: readHandle)
            queue.async {
                defer { Self.closeHandle(handleBox.value) }
                let outcome = Result<Data, any Error>(catching: { try handleBox.value.readToEnd() ?? Data() })
                self.completePart { $0.stdoutResult = outcome }
            }
        }
    }

    private func completePart(_ mutate: (inout State) -> Void) {
        let ready: (OutputCont, Result<LaunchctlProcessOutput, any Error>)? = state.withLock { s in
            guard !s.finished else { return nil }
            mutate(&s)
            guard let exitInfo = s.exitInfo, let stdoutResult = s.stdoutResult else { return nil }
            s.finished = true
            guard let continuation = s.continuation else { return nil }
            s.continuation = nil
            return (continuation, stdoutResult.map {
                LaunchctlProcessOutput(terminationReason: exitInfo.0, terminationStatus: exitInfo.1, stdout: $0)
            })
        }
        if let (continuation, result) = ready { continuation.resume(with: result) }
    }

    private func cancel() {
        let (box, cont) = state.withLock { s -> (UncheckedSendableBox<Process>?, OutputCont?) in
            s.cancelled = true
            guard !s.finished else { return (nil, nil) }
            s.finished = true
            let box = s.process; s.process = nil
            defer { s.continuation = nil }; return (box, s.continuation)
        }
        if let process = box?.value, process.isRunning { process.terminate() }
        cont?.resume(throwing: CancellationError())
    }

    private static func closeHandle(_ handle: FileHandle) {
        do { try handle.close() } catch {
            NSLog("AirTTY: closing launchctl pipe handle failed: %@", String(describing: error))
        }
    }
}
#endif
