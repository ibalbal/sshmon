import AppKit
import Combine
import Darwin
import Foundation
import IOKit.pwr_mgt
import LocalAuthentication
import Network
import SSHMonCore

@MainActor
final class MeshDaemonController: ObservableObject {
    static let defaultServerURL = "https://mesh.sshmon.app"
    static let localDevServerURL = "http://127.0.0.1:8090"
    static let snapshotSyncDefaultsKey = "mesh.sync-snapshots.v1"
    static let maxDaemonLogBytes: Int64 = 2 * 1_024 * 1_024

    @Published private(set) var status: MeshDaemonStatus
    @Published private(set) var isBusy = false
    @Published private(set) var pingingNodeIDs: Set<String> = []
    @Published var bannerMessage = ""
    @Published var bannerIsError = false
    @Published var totpRequiredForLogin = false
    @Published var latestCreatedShare: MeshShareCodeInfo?
    @Published var serverURLInput: String {
        didSet {
            if !isDemo {
                defaults.set(serverURLInput, forKey: "mesh.server-url.v1")
            }
        }
    }
    @Published var redeemCodeInput: String = ""
    @Published private(set) var preventSleepWhenConnector: Bool
    @Published private(set) var sleepAssertionActive = false

    @Published var cloudSnapshotSyncEnabled: Bool {
        didSet {
            guard oldValue != cloudSnapshotSyncEnabled else { return }
            if !isDemo {
                defaults.set(cloudSnapshotSyncEnabled, forKey: Self.snapshotSyncDefaultsKey)
            } else if cloudSnapshotSyncEnabled {
                lastSnapshotSyncAt = Date()
            }
            updateSnapshotSyncLoop()
        }
    }
    @Published private(set) var lastSnapshotSyncAt: Date?
    @Published private(set) var syncedHostCount: Int = 0
    @Published private(set) var snapshotSyncError: String = ""
    @Published private(set) var currentSnapshotSyncIntervalSeconds: Int = MeshSnapshotReportResponse.defaultIntervalSeconds

    var snapshotCollector: (@MainActor () -> [MeshScalarHostSnapshot])? {
        didSet {
            if isDemo, let snapshotCollector {
                syncedHostCount = snapshotCollector().count
            }
            updateSnapshotSyncLoop()
        }
    }

    let isDemo: Bool
    let stateDirectory: URL
    let controlSocketPath: String

    var daemonLogURL: URL { stateDirectory.appendingPathComponent("netd.log") }
    var daemonRotatedLogURL: URL { stateDirectory.appendingPathComponent("netd.log.1") }
    var isPollingActive: Bool { pollTask != nil }

    private let client: any MeshIPCClientProtocol
    private let usesInjectedIPCClient: Bool
    private let defaults: UserDefaults
    private let autoLaunchDaemon: Bool
    private let netdURLProvider: (@Sendable () -> URL?)?
    private let snapshotDebounceDuration: Duration
    private let syncSleepHandler: (@Sendable (Int) async throws -> Void)?
    private var ownerAuthenticator: @Sendable (String) async throws -> Bool
    private var daemonProcess: Process?
    private var pollTask: Task<Void, Never>?
    private var snapshotSyncTask: Task<Void, Never>?
    private var syncSleepTask: Task<Void, Never>?
    private var snapshotDebounceTask: Task<Void, Never>?
    private var pendingImmediateResync = false
    private(set) var isSettingsVisible = false
    private var isShuttingDown = false
    private var sleepAssertionID: IOPMAssertionID = IOPMAssertionID(0)

    init(isDemo: Bool,
         autoLaunchDaemon: Bool = true,
         customSocketPath: String? = nil,
         customStateDirectory: URL? = nil,
         ipcClient: (any MeshIPCClientProtocol)? = nil,
         defaults: UserDefaults = .standard,
         snapshotDebounceDuration: Duration = .milliseconds(350),
         syncSleepHandler: (@Sendable (Int) async throws -> Void)? = nil,
         ownerAuthenticator: (@Sendable (String) async throws -> Bool)? = nil,
         netdURLProvider: (@Sendable () -> URL?)? = nil) {
        self.isDemo = isDemo
        self.autoLaunchDaemon = autoLaunchDaemon
        self.netdURLProvider = netdURLProvider
        self.defaults = defaults
        self.snapshotDebounceDuration = snapshotDebounceDuration
        self.syncSleepHandler = syncSleepHandler

        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true).appendingPathComponent("Library/Application Support", isDirectory: true)
        self.stateDirectory = customStateDirectory
            ?? appSupport.appendingPathComponent("SSHMon/mesh", isDirectory: true)
        self.controlSocketPath = customSocketPath ?? "/tmp/sm-mesh-\(getuid())/control.sock"
        self.usesInjectedIPCClient = (ipcClient != nil)
        self.client = ipcClient ?? MeshIPCClient(socketPath: self.controlSocketPath)

        let savedURL = isDemo ? nil : defaults.string(forKey: "mesh.server-url.v1")
        self.serverURLInput = (savedURL?.isEmpty == false) ? savedURL! : Self.defaultServerURL
        self.preventSleepWhenConnector = isDemo ? true : (defaults.object(forKey: "mesh.prevent-sleep-connector.v1") as? Bool ?? false)
        self.cloudSnapshotSyncEnabled = isDemo ? true : (defaults.object(forKey: Self.snapshotSyncDefaultsKey) as? Bool ?? true)

        if let ownerAuthenticator {
            self.ownerAuthenticator = ownerAuthenticator
        } else {
            self.ownerAuthenticator = { reason in
                let context = LAContext()
                var policyError: NSError?
                guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &policyError) else {
                    throw policyError ?? NSError(domain: LAErrorDomain, code: Int(kLAErrorPasscodeNotSet))
                }
                return try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)
            }
        }

        if isDemo {
            self.status = Self.makeDemoStatus()
            self.sleepAssertionActive = true
            self.syncedHostCount = 6
            self.lastSnapshotSyncAt = Date()
        } else {
            self.status = MeshDaemonStatus()
        }
    }

    var onlinePeerCount: Int {
        status.peers.filter { $0.node.online }.count
    }

    func peer(for nodeID: String) -> MeshPeerRuntimeStatus? {
        status.peers.first { $0.node.id == nodeID }
    }

    static func linkBadgeText(for peer: MeshPeerRuntimeStatus) -> String {
        if peer.keyConflict {
            return "🔴 公钥变更已阻断"
        }
        if peer.node.pendingApproval {
            return "🟠 待审批隔离"
        }
        guard peer.node.online else { return "离线" }
        switch peer.linkType {
        case .direct:
            return "🟢 P2P 直连 · \(max(1, peer.rttMillis))ms"
        case .relay:
            return "🟡 加密中继 · \(max(1, peer.rttMillis))ms"
        case .disconnected:
            return "未激活"
        }
    }

    // MARK: - Lifecycle & Polling

    func bootstrapIfAvailable() {
        guard !isDemo, !isShuttingDown else { return }
        Task { [weak self] in
            guard let self else { return }
            let ready = await self.ensureDaemonRunningIfNeeded(silent: true)
            guard ready, !self.isShuttingDown else { return }
            await self.refreshStatusSilently()
            if self.status.loggedIn {
                self.triggerLocalNetworkAuthorizationIfNeeded()
            }
            self.updatePollingLoop()
        }
    }

    /// Triggers macOS 15+ Local Network Privacy registration for the parent .app bundle so the
    /// child `sshmon-netd` helper can send LAN UDP hole-punch/QUIC datagrams without hitting
    /// `EHOSTUNREACH` (`sendto: no route to host`).
    func triggerLocalNetworkAuthorizationIfNeeded() {
        guard !isDemo, !usesInjectedIPCClient else { return }
        LocalNetworkPermissionService.shared.triggerAuthorizationIfNeeded()
    }

    func setSettingsVisible(_ visible: Bool) {
        guard isSettingsVisible != visible else { return }
        isSettingsVisible = visible
        guard !isDemo, !isShuttingDown else { return }
        if visible {
            Task { [weak self] in
                guard let self else { return }
                let ready = await self.ensureDaemonRunningIfNeeded(silent: false)
                if ready {
                    await self.refreshStatusSilently()
                }
                self.updatePollingLoop()
            }
        } else {
            updatePollingLoop()
        }
    }

    private func updatePollingLoop() {
        guard !isDemo, !isShuttingDown else {
            pollTask?.cancel()
            pollTask = nil
            return
        }
        let shouldPoll = status.loggedIn || isSettingsVisible
        if shouldPoll {
            guard pollTask == nil else { return }
            pollTask = Task { [weak self] in
                while !Task.isCancelled {
                    do {
                        try await Task.sleep(for: .seconds(3))
                    } catch {
                        break
                    }
                    guard !Task.isCancelled, let self, !self.isShuttingDown else { break }
                    if !(self.status.loggedIn || self.isSettingsVisible) { break }
                    await self.refreshStatusSilently()
                }
                self?.pollTask = nil
            }
        } else {
            pollTask?.cancel()
            pollTask = nil
        }
    }

    func refreshStatusSilently() async {
        guard !isDemo, !isShuttingDown else { return }
        do {
            let latest = try await client.status(timeout: 3)
            applyStatus(latest)
        } catch {
            if status.running {
                status.running = false
            }
            updateSleepAssertion()
        }
    }

    private func applyStatus(_ next: MeshDaemonStatus) {
        if status != next {
            status = next
        }
        if !next.serverUrl.isEmpty && serverURLInput.isEmpty {
            serverURLInput = next.serverUrl
        }
        updateSleepAssertion()
        updatePollingLoop()
        updateSnapshotSyncLoop()
    }

    @discardableResult
    func ensureDaemonRunningIfNeeded(silent: Bool = false) async -> Bool {
        guard !isDemo, !isShuttingDown else { return isDemo }
        if let reachable = try? await client.status(timeout: 1.2) {
            let expectedNetdURL = netdURLProvider?() ?? SSHAppSupport.netdURL()
            let runningBinaryMismatchesBundle: Bool = {
                guard Bundle.main.bundlePath.hasSuffix(".app"),
                      let expectedPath = expectedNetdURL?.resolvingSymlinksInPath().path else {
                    return false
                }
                let runningPID = MeshIPCClient.resolveListeningDaemonPID(socketPath: controlSocketPath)
                    ?? (reachable.pid > 1 ? pid_t(reachable.pid) : nil)
                guard let runningPID,
                      let actualRawPath = MeshIPCClient.executablePath(forPID: runningPID) else {
                    return false
                }
                let actualPath = URL(fileURLWithPath: actualRawPath).resolvingSymlinksInPath().path
                return actualPath != expectedPath
            }()
            let requiresUpgrade = autoLaunchDaemon
                && !usesInjectedIPCClient
                && expectedNetdURL != nil
                && (!MeshDaemonStatus.isVersionCompatible(reachable.version) || runningBinaryMismatchesBundle)
            if !requiresUpgrade {
                applyStatus(reachable)
                return true
            }
            await stopExistingDaemonForUpgrade(reportedPID: reachable.pid)
        }
        guard autoLaunchDaemon else {
            if !silent {
                setBanner(MeshIPCError.daemonUnavailable.localizedDescription, isError: true)
            }
            return false
        }
        guard let netdURL = netdURLProvider?() ?? SSHAppSupport.netdURL() else {
            if !silent {
                setBanner("未找到组网组件 sshmon-netd，请通过 scripts/build-app.sh 编译完整应用包。", isError: true)
            }
            return false
        }
        var logStartOffset: UInt64?
        if daemonProcess?.isRunning != true {
            do {
                try prepareDirectories()
                let (logHandle, startOffset) = try openDaemonLogFileHandle()
                defer { try? logHandle.close() }
                logStartOffset = startOffset
                let proc = Process()
                proc.executableURL = netdURL
                proc.arguments = [
                    "daemon",
                    "--state-dir", stateDirectory.path,
                    "--control-socket", controlSocketPath,
                    "--watch-ppid", "\(getpid())"
                ]
                var env = ProcessInfo.processInfo.environment
                for key in Array(env.keys) where key.hasPrefix("LC_") {
                    env.removeValue(forKey: key)
                }
                if env["LANG"] == nil {
                    env["LANG"] = "en_US.UTF-8"
                }
                proc.environment = env
                proc.standardInput = FileHandle.nullDevice
                proc.standardOutput = FileHandle.nullDevice
                proc.standardError = logHandle
                try proc.run()
                daemonProcess = proc
            } catch {
                if !silent {
                    setBanner("无法启动本地组网守护进程：\(cleanLabel(error.localizedDescription))", isError: true)
                }
                return false
            }
        }

        for _ in 0..<25 {
            if isShuttingDown { return false }
            if let readyStatus = try? await client.status(timeout: 1.0) {
                applyStatus(readyStatus)
                return true
            }
            if let proc = daemonProcess, !proc.isRunning {
                break
            }
            try? await Task.sleep(for: .milliseconds(80))
        }
        if !silent {
            var detail = ""
            if let logStartOffset,
               let snippet = readDaemonLogSnippet(fromOffset: logStartOffset, maxBytes: 512),
               !snippet.isEmpty {
                detail = "（" + snippet + "）"
            } else if let proc = daemonProcess, !proc.isRunning {
                detail = "（进程退出码 \(proc.terminationStatus)，请重新通过 scripts/build-app.sh 或最新 Xcode 工程编译签名）"
            }
            setBanner("本地组网守护进程启动失败\(detail)", isError: true)
        }
        return false
    }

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

        let fd = Darwin.open(logPath, O_CREAT | O_WRONLY | O_APPEND | O_NOFOLLOW, mode_t(0o600))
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
        let fd = Darwin.open(daemonLogURL.path, O_RDONLY | O_NOFOLLOW)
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

    @discardableResult
    func restartDaemonForBridgeUpgrade() async -> Bool {
        guard !isDemo, !isShuttingDown else { return isDemo }
        await stopExistingDaemonForUpgrade(reportedPID: status.pid)
        return await ensureDaemonRunningIfNeeded(silent: true)
    }

    private func stopExistingDaemonForUpgrade(reportedPID: Int) async {
        let socketPath = controlSocketPath
        let kernelPID = MeshIPCClient.resolveListeningDaemonPID(socketPath: socketPath)
        let candidatePID: pid_t? = {
            if let kernelPID { return kernelPID }
            let raw = pid_t(reportedPID)
            return MeshIPCClient.isSSHMonNetdProcess(pid: raw) ? raw : nil
        }()

        if let proc = daemonProcess {
            daemonProcess = nil
            if proc.isRunning {
                proc.terminate()
            }
        }

        try? await client.shutdown(timeout: 0.6)

        if let pid = candidatePID {
            _ = Darwin.kill(pid, SIGTERM)
            for _ in 0..<20 {
                if Darwin.kill(pid, 0) != 0 { break }
                try? await Task.sleep(for: .milliseconds(35))
            }
            if Darwin.kill(pid, 0) == 0 {
                _ = Darwin.kill(pid, SIGKILL)
                for _ in 0..<10 {
                    if Darwin.kill(pid, 0) != 0 { break }
                    try? await Task.sleep(for: .milliseconds(25))
                }
            }
        }
        try? FileManager.default.removeItem(atPath: socketPath)
    }

    private func prepareDirectories() throws {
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
        }
    }

    func shutdown() {
        guard !isShuttingDown else { return }
        isShuttingDown = true
        pollTask?.cancel()
        pollTask = nil
        cancelSnapshotSyncTasks()
        releaseSleepAssertion()
        guard let proc = daemonProcess else { return }
        daemonProcess = nil
        if proc.isRunning {
            proc.terminate()
            DispatchQueue.global(qos: .utility).async {
                let deadline = Date().addingTimeInterval(0.8)
                while proc.isRunning && Date() < deadline {
                    Thread.sleep(forTimeInterval: 0.03)
                }
                if proc.isRunning {
                    _ = Darwin.kill(proc.processIdentifier, SIGKILL)
                }
            }
        }
    }

    // MARK: - Plan A Adaptive Cloud Snapshot Sync

    var isSnapshotSyncActive: Bool {
        !isDemo && !isShuttingDown && status.loggedIn && cloudSnapshotSyncEnabled && snapshotCollector != nil
    }

    func setCloudSnapshotSyncEnabled(_ enabled: Bool) {
        cloudSnapshotSyncEnabled = enabled
    }

    func createWatchToken() async throws -> MeshWatchTokenResponse {
        try await client.createWatchToken(timeout: 15)
    }

    /// Triggers an immediate debounced push when server connection state or inventory changes.
    func notifyServerStateChanged() {
        if isDemo, let snapshotCollector {
            syncedHostCount = snapshotCollector().count
            if cloudSnapshotSyncEnabled && status.loggedIn {
                lastSnapshotSyncAt = Date()
            }
            return
        }
        guard isSnapshotSyncActive else { return }
        snapshotDebounceTask?.cancel()
        let delay = snapshotDebounceDuration
        snapshotDebounceTask = Task { [weak self] in
            do {
                try await Task.sleep(for: delay)
            } catch {
                return
            }
            guard !Task.isCancelled, let self, self.isSnapshotSyncActive else { return }
            self.triggerImmediateSnapshotSync()
        }
    }

    func triggerImmediateSnapshotSync() {
        if isDemo {
            if let snapshotCollector {
                syncedHostCount = snapshotCollector().count
            }
            if cloudSnapshotSyncEnabled && status.loggedIn {
                lastSnapshotSyncAt = Date()
            }
            return
        }
        guard isSnapshotSyncActive else { return }
        if snapshotSyncTask == nil {
            updateSnapshotSyncLoop()
        } else if let sleeper = syncSleepTask {
            syncSleepTask = nil
            sleeper.cancel()
        } else {
            pendingImmediateResync = true
        }
    }

    private func updateSnapshotSyncLoop() {
        guard isSnapshotSyncActive else {
            cancelSnapshotSyncTasks()
            if !status.loggedIn || !cloudSnapshotSyncEnabled {
                snapshotSyncError = ""
                currentSnapshotSyncIntervalSeconds = MeshSnapshotReportResponse.defaultIntervalSeconds
            }
            return
        }
        guard snapshotSyncTask == nil else { return }
        snapshotSyncTask = Task { [weak self] in
            await self?.runSnapshotSyncLoop()
        }
    }

    private func cancelSnapshotSyncTasks() {
        snapshotDebounceTask?.cancel()
        snapshotDebounceTask = nil
        syncSleepTask?.cancel()
        syncSleepTask = nil
        snapshotSyncTask?.cancel()
        snapshotSyncTask = nil
        pendingImmediateResync = false
    }

    private func runSnapshotSyncLoop() async {
        while !Task.isCancelled && isSnapshotSyncActive {
            let nextInterval = await performSingleSnapshotSync()
            guard !Task.isCancelled && isSnapshotSyncActive else { break }
            if pendingImmediateResync {
                pendingImmediateResync = false
                continue
            }
            await sleepUntilNextSyncOrWake(seconds: nextInterval)
        }
        snapshotSyncTask = nil
    }

    private func performSingleSnapshotSync() async -> Int {
        guard let snapshotCollector else {
            return MeshSnapshotReportResponse.defaultIntervalSeconds
        }
        let hosts = snapshotCollector()
        let request = MeshSnapshotReportRequest(
            sourceNodeId: status.selfNodeId,
            hosts: hosts
        )
        do {
            let response = try await client.reportSnapshots(request, timeout: 10)
            let clamped = response.clampedNextIntervalSeconds
            syncedHostCount = hosts.count
            lastSnapshotSyncAt = Date()
            snapshotSyncError = ""
            currentSnapshotSyncIntervalSeconds = clamped
            return clamped
        } catch is CancellationError {
            return currentSnapshotSyncIntervalSeconds
        } catch {
            snapshotSyncError = cleanLabel(error.localizedDescription)
            currentSnapshotSyncIntervalSeconds = MeshSnapshotReportResponse.defaultIntervalSeconds
            return MeshSnapshotReportResponse.defaultIntervalSeconds
        }
    }

    private func sleepUntilNextSyncOrWake(seconds: Int) async {
        let clamped = MeshSnapshotReportResponse.clampIntervalSeconds(seconds)
        let sleepFn = syncSleepHandler
        let sleeper = Task<Void, Never> {
            if let sleepFn {
                try? await sleepFn(clamped)
            } else {
                try? await Task.sleep(for: .seconds(clamped))
            }
        }
        syncSleepTask = sleeper
        await sleeper.value
        if syncSleepTask == sleeper {
            syncSleepTask = nil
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

    private func updateSleepAssertion() {
        if isDemo {
            sleepAssertionActive = preventSleepWhenConnector && status.selfPolicy.actAsConnector
            return
        }
        let shouldHold = !isShuttingDown && preventSleepWhenConnector && status.loggedIn && status.selfPolicy.actAsConnector
        if shouldHold && !sleepAssertionActive {
            var assertionID = IOPMAssertionID(0)
            let reason = "SSH Mon 组网内网入口保持在线" as CFString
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

    private func releaseSleepAssertion() {
        if !isDemo && sleepAssertionActive {
            IOPMAssertionRelease(sleepAssertionID)
        }
        sleepAssertionID = IOPMAssertionID(0)
        sleepAssertionActive = false
    }

    // MARK: - User Actions & Security Guardrails

    func authenticate(isRegister: Bool, username: String, password: String, totpCode: String = "", deviceName: String) async {
        let cleanUser = username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let validServer = MeshShareLinkParser.validateServerURL(serverURLInput) else {
            let trimmedURL = serverURLInput.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if trimmedURL.hasPrefix("http://") {
                setBanner("安全拦截：公网协调服务器必须使用 https:// 加密协议（仅本机 127.0.0.1 调试允许 http://）。", isError: true)
            } else {
                setBanner("协调服务器地址无效，请输入完整的 https:// 服务器地址。", isError: true)
            }
            return
        }
        guard !cleanUser.isEmpty else {
            setBanner("请输入组网账号用户名。", isError: true)
            return
        }
        guard !password.isEmpty else {
            setBanner("请输入登录密码。", isError: true)
            return
        }
        if isRegister && password.count < 8 {
            setBanner("安全策略要求：新账号密码长度至少为 8 位字符。", isError: true)
            return
        }
        let resolvedDevice = deviceName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? Self.defaultDeviceName()
            : deviceName.trimmingCharacters(in: .whitespacesAndNewlines)

        if isDemo {
            var next = Self.makeDemoStatus()
            next.serverUrl = validServer
            next.user?.username = cleanUser
            status = next
            totpRequiredForLogin = false
            setBanner("演示模式：已切换账号预览为 @\(cleanLabel(cleanUser))。", isError: false)
            return
        }

        isBusy = true
        defer { isBusy = false }
        guard await ensureDaemonRunningIfNeeded(silent: false) else { return }

        do {
            let next = isRegister
                ? try await client.register(serverURL: validServer, username: cleanUser, password: password, deviceName: resolvedDevice)
                : try await client.loginWithTOTP(serverURL: validServer, username: cleanUser, password: password, totpCode: totpCode, deviceName: resolvedDevice, timeout: 20)
            serverURLInput = validServer
            totpRequiredForLogin = false
            applyStatus(next)
            triggerLocalNetworkAuthorizationIfNeeded()
            setBanner(isRegister ? "注册成功并已接入组网协调服务器。" : "登录成功，本机组网节点已上线。", isError: false)
        } catch {
            let msg = cleanLabel(error.localizedDescription)
            if !isRegister && (msg.contains("两步验证") || msg.contains("2FA") || msg.lowercased().contains("totp")) {
                totpRequiredForLogin = true
            }
            setBanner(msg, isError: true)
        }
    }

    func logout() async {
        if isDemo {
            status.loggedIn = false
            status.signalConnected = false
            setBanner("演示模式：已退出组网预览会话。", isError: false)
            return
        }
        isBusy = true
        defer { isBusy = false }
        do {
            let next = try await client.logout()
            latestCreatedShare = nil
            applyStatus(next)
            setBanner("已退出组网账号并断开所有对端隧道。", isError: false)
        } catch {
            setBanner(cleanLabel(error.localizedDescription), isError: true)
        }
    }

    func updateSelfPolicy(_ nextPolicy: MeshNodeSelfPolicy) async {
        let enablingPTY = nextPolicy.allowHostPTY && !status.selfPolicy.allowHostPTY
        let enablingConnector = nextPolicy.actAsConnector && !status.selfPolicy.actAsConnector
        if enablingPTY || enablingConnector {
            let authReason = enablingPTY
                ? "开启本机直连终端授信需要验证你的 Mac 管理员/登录身份"
                : "开启本机作为局域网穿透入口需要验证你的 Mac 管理员/登录身份"
            do {
                let approved = try await ownerAuthenticator(authReason)
                guard approved else {
                    setBanner(enablingPTY ? "未通过身份验证，本机直连终端授信保持关闭。" : "未通过身份验证，内网穿透入口保持关闭。", isError: true)
                    objectWillChange.send()
                    return
                }
            } catch {
                setBanner(enablingPTY ? "身份验证已取消或失败，本机直连终端授信保持关闭。" : "身份验证已取消或失败，内网穿透入口保持关闭。", isError: true)
                objectWillChange.send()
                return
            }
        }

        if isDemo {
            status.selfPolicy = nextPolicy
            updateSleepAssertion()
            setBanner("演示模式：已更新本机授信与内网入口策略。", isError: false)
            return
        }

        isBusy = true
        defer { isBusy = false }
        guard await ensureDaemonRunningIfNeeded(silent: false) else { return }
        do {
            let next = try await client.updateSelfPolicy(nextPolicy)
            applyStatus(next)
            setBanner("本机授信与内网入口策略已更新并实时同步。", isError: false)
        } catch {
            setBanner(cleanLabel(error.localizedDescription), isError: true)
        }
    }

    func pingPeer(nodeID: String) async {
        guard !pingingNodeIDs.contains(nodeID) else { return }
        pingingNodeIDs.insert(nodeID)
        defer { pingingNodeIDs.remove(nodeID) }

        if isDemo {
            try? await Task.sleep(for: .milliseconds(180))
            if let index = status.peers.firstIndex(where: { $0.node.id == nodeID }) {
                status.peers[index].rttMillis = status.peers[index].linkType == .direct ? 4 : 26
            }
            return
        }

        do {
            let updatedPeer = try await client.pingPeer(nodeID: nodeID)
            if let index = status.peers.firstIndex(where: { $0.node.id == nodeID }) {
                status.peers[index] = updatedPeer
            } else {
                await refreshStatusSilently()
            }
        } catch {
            setBanner("节点测速失败：\(cleanLabel(error.localizedDescription))", isError: true)
        }
    }

    func upgradePeerDirect(nodeID: String) async {
        guard !pingingNodeIDs.contains(nodeID) else { return }
        pingingNodeIDs.insert(nodeID)
        defer { pingingNodeIDs.remove(nodeID) }

        if isDemo {
            try? await Task.sleep(for: .milliseconds(200))
            if let index = status.peers.firstIndex(where: { $0.node.id == nodeID }) {
                status.peers[index].linkType = .direct
                status.peers[index].rttMillis = 6
            }
            setBanner("演示模式：已切换至 P2P 直连。", isError: false)
            return
        }

        do {
            let updatedPeer = try await client.upgradePeerDirect(nodeID: nodeID)
            if let index = status.peers.firstIndex(where: { $0.node.id == nodeID }) {
                status.peers[index] = updatedPeer
            } else {
                await refreshStatusSilently()
            }
            if updatedPeer.linkType == .direct {
                let rtt = updatedPeer.rttMillis > 0 ? "（\(updatedPeer.rttMillis) ms）" : ""
                setBanner("已成功打通 P2P 直连\(rtt)。", isError: false)
            } else {
                setBanner("本次打洞未建立直连，仍通过安全中继保持连通（后台将持续尝试直连）。", isError: false)
            }
        } catch {
            setBanner("切换 P2P 直连失败：\(cleanLabel(error.localizedDescription))", isError: true)
        }
    }

    func updateNetPreferences(_ nextPrefs: MeshNetPreferences) async {
        if isDemo {
            status.netPrefs = nextPrefs
            status.portMapStatus = nextPrefs.enablePortMap ? "upnp: 203.0.113.8:51820" : "disabled"
            setBanner("演示模式：已更新 P2P 直连与穿透策略。", isError: false)
            return
        }

        isBusy = true
        defer { isBusy = false }
        guard await ensureDaemonRunningIfNeeded(silent: false) else { return }
        do {
            let next = try await client.updateNetPreferences(nextPrefs)
            applyStatus(next)
            setBanner("P2P 直连与加速策略已生效。", isError: false)
        } catch {
            setBanner("更新网络策略失败：\(cleanLabel(error.localizedDescription))", isError: true)
        }
    }

    func notifyNetworkChanged() async {
        guard !isDemo, !isShuttingDown, status.running else { return }
        try? await client.notifyNetworkChanged(timeout: 3)
    }

    func refreshPeers() async {
        if isDemo {
            setBanner("演示节点状态已刷新。", isError: false)
            return
        }
        isBusy = true
        defer { isBusy = false }
        guard await ensureDaemonRunningIfNeeded(silent: false) else { return }
        do {
            let next = try await client.refreshPeers()
            applyStatus(next)
            setBanner("已同步最新组网设备与授权列表。", isError: false)
        } catch {
            setBanner(cleanLabel(error.localizedDescription), isError: true)
        }
    }

    func approvePeerNode(nodeID: String, approved: Bool) async {
        if isDemo {
            if let idx = status.peers.firstIndex(where: { $0.node.id == nodeID }) {
                status.peers[idx].node.pendingApproval = !approved
            }
            setBanner(approved ? "演示模式：已批准该设备入网。" : "演示模式：已隔离该设备。", isError: false)
            return
        }
        isBusy = true
        defer { isBusy = false }
        guard await ensureDaemonRunningIfNeeded(silent: false) else { return }
        do {
            let next = try await client.approveNode(nodeID: nodeID, approved: approved)
            applyStatus(next)
            setBanner(approved ? "已批准该设备接入组网。" : "已将该设备移入待审批隔离。", isError: false)
        } catch {
            setBanner(cleanLabel(error.localizedDescription), isError: true)
        }
    }

    func trustChangedPeerKey(nodeID: String) async {
        do {
            let ok = try await ownerAuthenticator("确认信任对端节点变更后的新 Ed25519 公钥需要验证你的 Mac 身份")
            guard ok else { return }
        } catch {
            setBanner("身份验证已取消，保持锁定阻断该节点。", isError: true)
            return
        }
        if isDemo {
            if let idx = status.peers.firstIndex(where: { $0.node.id == nodeID }) {
                status.peers[idx].keyConflict = false
            }
            setBanner("演示模式：已重新锁定新节点公钥。", isError: false)
            return
        }
        isBusy = true
        defer { isBusy = false }
        guard await ensureDaemonRunningIfNeeded(silent: false) else { return }
        do {
            let next = try await client.trustPeerKey(nodeID: nodeID)
            applyStatus(next)
            setBanner("已更新并重新固定该节点的 Ed25519 公钥指纹。", isError: false)
        } catch {
            setBanner(cleanLabel(error.localizedDescription), isError: true)
        }
    }

    func createShare(note: String,
                     allowHostMetrics: Bool,
                     allowHostPTY: Bool,
                     subnetPolicy: MeshSubnetPolicy,
                     maxUses: Int,
                     expiresInSeconds: Int64) async {
        guard allowHostMetrics || allowHostPTY || subnetPolicy.mode != .none else {
            setBanner("请至少勾选一项共享权限（本机监控、本机终端或内网访问范围）。", isError: true)
            return
        }

        if isDemo {
            let code = "SM-DEMO-2026"
            let share = MeshShareCodeInfo(
                id: UUID().uuidString,
                code: code,
                shareUrl: "sshmon://share/\(code)?server=\(status.serverUrl)",
                nodeId: status.selfNodeId,
                nodeName: "本机 Mac Studio",
                ownerUserId: status.user?.id ?? "u-demo",
                ownerUsername: status.user?.username ?? "ops-lead",
                note: note,
                allowHostMetrics: allowHostMetrics,
                allowHostPTY: allowHostPTY,
                subnetPolicy: subnetPolicy,
                maxUses: maxUses,
                usedCount: 0,
                maxSessions: 0,
                expiresAt: expiresInSeconds > 0 ? Date().addingTimeInterval(TimeInterval(expiresInSeconds)) : nil
            )
            latestCreatedShare = share
            status.myShares.insert(share, at: 0)
            setBanner("演示共享码 \(code) 已生成。", isError: false)
            return
        }

        isBusy = true
        defer { isBusy = false }
        guard await ensureDaemonRunningIfNeeded(silent: false) else { return }
        let req = MeshCreateShareRequest(
            nodeId: status.selfNodeId,
            note: note.trimmingCharacters(in: .whitespacesAndNewlines),
            allowHostMetrics: allowHostMetrics,
            allowHostPTY: allowHostPTY,
            subnetPolicy: subnetPolicy,
            maxUses: maxUses,
            maxSessions: 0,
            expiresInSeconds: expiresInSeconds
        )
        do {
            let created = try await client.createShare(req)
            latestCreatedShare = created
            await refreshStatusSilently()
            setBanner("共享码 \(created.code) 已创建，可复制给受邀成员兑换。", isError: false)
        } catch {
            setBanner(cleanLabel(error.localizedDescription), isError: true)
        }
    }

    func revokeShare(_ shareID: String) async {
        if isDemo {
            status.myShares.removeAll { $0.id == shareID }
            if latestCreatedShare?.id == shareID { latestCreatedShare = nil }
            setBanner("演示模式：共享码已作废。", isError: false)
            return
        }
        isBusy = true
        defer { isBusy = false }
        do {
            try await client.revokeShare(shareID: shareID)
            if latestCreatedShare?.id == shareID { latestCreatedShare = nil }
            await refreshStatusSilently()
            setBanner("共享码已作废，关联外部授权已同步吊销。", isError: false)
        } catch {
            setBanner(cleanLabel(error.localizedDescription), isError: true)
        }
    }

    func revokeGrant(_ grantID: String) async {
        if isDemo {
            status.receivedGrants.removeAll { $0.id == grantID }
            status.peers.removeAll { $0.node.grantId == grantID }
            setBanner("演示模式：已移除共享节点授权。", isError: false)
            return
        }
        isBusy = true
        defer { isBusy = false }
        do {
            try await client.revokeGrant(grantID: grantID)
            await refreshStatusSilently()
            setBanner("已移除该跨账号授权节点。", isError: false)
        } catch {
            setBanner(cleanLabel(error.localizedDescription), isError: true)
        }
    }

    func redeemShareInput(_ rawInput: String? = nil) async {
        let candidate = (rawInput ?? redeemCodeInput).trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parsed = MeshShareLinkParser.parse(candidate) else {
            setBanner("共享码或链接格式无效，请输入如 SM-8K2P-9X4A 或 sshmon://share/... 链接。", isError: true)
            return
        }
        let targetServer = parsed.serverURL ?? (status.serverUrl.isEmpty ? serverURLInput : status.serverUrl)
        guard let validServer = MeshShareLinkParser.validateServerURL(targetServer) else {
            setBanner("请先配置或登录有效的组网协调服务器后再兑换共享码。", isError: true)
            return
        }

        if isDemo {
            let newGrant = MeshShareGrantInfo(
                id: UUID().uuidString,
                code: parsed.code,
                nodeId: "peer-redeemed-\(parsed.code.lowercased())",
                nodeName: "受邀共享节点 (\(parsed.code))",
                ownerUsername: "team-admin",
                granteeUsername: status.user?.username ?? "ops-lead",
                allowHostMetrics: true,
                allowHostPTY: false,
                subnetPolicy: MeshSubnetPolicy(mode: .lanAuto)
            )
            status.receivedGrants.insert(newGrant, at: 0)
            redeemCodeInput = ""
            setBanner("演示模式：已成功接入共享节点「\(newGrant.nodeName)」。", isError: false)
            return
        }

        isBusy = true
        defer { isBusy = false }
        guard await ensureDaemonRunningIfNeeded(silent: false) else { return }
        do {
            let grant = try await client.redeemShare(serverURL: validServer, code: parsed.code)
            redeemCodeInput = ""
            if let refreshed = try? await client.refreshPeers() {
                applyStatus(refreshed)
            } else {
                await refreshStatusSilently()
            }
            setBanner("接入成功！已获得来自 @\(cleanLabel(grant.ownerUsername)) 的节点「\(cleanLabel(grant.nodeName))」访问权限。", isError: false)
        } catch {
            setBanner(cleanLabel(error.localizedDescription), isError: true)
        }
    }

    func receiveShareLink(_ link: MeshParsedShareLink) {
        redeemCodeInput = link.code
        if let server = link.serverURL, !status.loggedIn {
            serverURLInput = server
        }
        if status.loggedIn {
            Task { [weak self] in
                await self?.redeemShareInput(link.serverURL != nil ? "sshmon://share/\(link.code)?server=\(link.serverURL!)" : link.code)
            }
        } else {
            setBanner("已自动填入共享码 \(link.code)，请先登录你的组网账号后点击「立即接入」。", isError: false)
        }
    }

    func setBanner(_ text: String, isError: Bool) {
        bannerMessage = text
        bannerIsError = isError
    }

    static func defaultDeviceName() -> String {
        let localized = Host.current().localizedName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !localized.isEmpty { return localized }
        return ProcessInfo.processInfo.hostName
    }

    // MARK: - Demo Mock Snapshot

    static func makeDemoStatus() -> MeshDaemonStatus {
        let now = Date()
        let demoUser = MeshUserInfo(
            id: "user-demo-1",
            username: "ops-lead",
            role: "admin",
            disabled: false,
            maxNodes: 20,
            relayKbpsCap: 8192,
            createdAt: now.addingTimeInterval(-86_400 * 30)
        )
        let directPeer = MeshPeerRuntimeStatus(
            node: MeshNodeInfo(
                id: "peer-demo-direct",
                ownerUserId: "user-demo-1",
                ownerUsername: "ops-lead",
                name: "办公室 Mac mini 网关",
                hostname: "office-mac-mini.local",
                osType: "darwin",
                version: "0.6.1",
                publicKey: "demo-pk-direct",
                natType: .easyCone,
                online: true,
                lanSubnets: ["192.168.10.0/24"],
                allowHostMetrics: true,
                allowHostPTY: true,
                actAsConnector: true,
                subnetPolicy: MeshSubnetPolicy(mode: .lanAuto, allowedRules: ["192.168.10.0/24"]),
                isSharedWithMe: false,
                lastSeenAt: now,
                createdAt: now.addingTimeInterval(-86_400 * 14)
            ),
            linkType: .direct,
            rttMillis: 5,
            remoteAddr: "192.168.10.8:51820"
        )
        let relayPeer = MeshPeerRuntimeStatus(
            node: MeshNodeInfo(
                id: "peer-demo-relay",
                ownerUserId: "user-demo-2",
                ownerUsername: "partner-sre",
                name: "深圳机房边缘节点",
                hostname: "sz-edge-gw-01",
                osType: "linux",
                version: "0.6.1",
                publicKey: "demo-pk-relay",
                natType: .hardSymmetric,
                online: true,
                lanSubnets: ["10.20.0.0/24"],
                allowHostMetrics: true,
                allowHostPTY: false,
                actAsConnector: true,
                subnetPolicy: MeshSubnetPolicy(mode: .customList, allowedRules: ["10.20.0.0/24:22"]),
                isSharedWithMe: true,
                grantId: "grant-demo-1",
                lastSeenAt: now,
                createdAt: now.addingTimeInterval(-86_400 * 5)
            ),
            linkType: .relay,
            rttMillis: 29,
            remoteAddr: "wss://mesh.sshmon.app/relay"
        )
        let demoShare = MeshShareCodeInfo(
            id: "share-demo-1",
            code: "SM-8K2P-9X4A",
            shareUrl: "sshmon://share/SM-8K2P-9X4A?server=https://mesh.sshmon.app",
            nodeId: "node-mac-studio-local",
            nodeName: "Mac Studio 控制台",
            ownerUserId: "user-demo-1",
            ownerUsername: "ops-lead",
            note: "研发内网数据库只读排障通道",
            allowHostMetrics: true,
            allowHostPTY: false,
            subnetPolicy: MeshSubnetPolicy(mode: .customList, allowedRules: ["192.168.1.50:22"]),
            maxUses: 5,
            usedCount: 2,
            maxSessions: 0,
            expiresAt: now.addingTimeInterval(86_400 * 6),
            createdAt: now.addingTimeInterval(-3_600)
        )
        let demoGrant = MeshShareGrantInfo(
            id: "grant-demo-1",
            shareCodeId: "share-ext-9",
            code: "SM-4T7W-2M9C",
            nodeId: "peer-demo-relay",
            nodeName: "深圳机房边缘节点",
            ownerUserId: "user-demo-2",
            ownerUsername: "partner-sre",
            granteeUserId: "user-demo-1",
            granteeUsername: "ops-lead",
            allowHostMetrics: true,
            allowHostPTY: false,
            subnetPolicy: MeshSubnetPolicy(mode: .customList, allowedRules: ["10.20.0.0/24:22"]),
            maxSessions: 0,
            usedSessions: 1,
            expiresAt: now.addingTimeInterval(86_400 * 7),
            createdAt: now.addingTimeInterval(-86_400 * 2)
        )
        return MeshDaemonStatus(
            running: true,
            loggedIn: true,
            serverUrl: Self.defaultServerURL,
            signalConnected: true,
            selfNodeId: "node-mac-studio-local",
            selfPublicKey: "demo-self-ed25519-pub",
            selfNatType: .easyCone,
            selfPolicy: MeshNodeSelfPolicy(
                allowHostMetrics: true,
                allowHostPTY: false,
                actAsConnector: true,
                subnetPolicy: MeshSubnetPolicy(mode: .lanAuto, allowedRules: [])
            ),
            user: demoUser,
            peers: [directPeer, relayPeer],
            myShares: [demoShare],
            receivedGrants: [demoGrant]
        )
    }
}
