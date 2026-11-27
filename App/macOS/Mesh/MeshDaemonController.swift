import AppKit
import Darwin
import Foundation
import IOKit.pwr_mgt
import LocalAuthentication
import Network
import Observation
import SSHMonCore
import SSHMonSSHMac

@MainActor
@Observable
final class MeshDaemonController {
    static let defaultServerURL = "https://api.sshmon.com"
    private static let legacyDefaultServerURL = "https://mesh.sshmon.app"
    static let localDevServerURL = "http://127.0.0.1:8090"
    static let snapshotSyncDefaultsKey = "mesh.sync-snapshots.v1"
    static let maxDaemonLogBytes: Int64 = 2 * 1_024 * 1_024

    var status: MeshDaemonStatus
    var isBusy = false
    var pingingNodeIDs: Set<String> = []
    var bannerMessage = ""
    var bannerIsError = false
    var totpRequiredForLogin = false
    var latestCreatedShare: MeshShareCodeInfo?
    var serverURLInput: String {
        didSet {
            if !isDemo {
                defaults.set(serverURLInput, forKey: "mesh.server-url.v1")
            }
        }
    }
    var redeemCodeInput: String = ""
    var preventSleepWhenConnector: Bool
    var sleepAssertionActive = false

    var cloudSnapshotSyncEnabled: Bool {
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
    var lastSnapshotSyncAt: Date?
    var syncedHostCount: Int = 0
    var snapshotSyncError: String = ""
    var currentSnapshotSyncIntervalSeconds: Int = MeshSnapshotReportResponse.defaultIntervalSeconds
    var policyRefreshToken: Int = 0

    @ObservationIgnored var snapshotCollector: (@MainActor () -> [MeshScalarHostSnapshot])? {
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

    @ObservationIgnored let client: any MeshIPCClientProtocol
    @ObservationIgnored let usesInjectedIPCClient: Bool
    @ObservationIgnored let usesInProcessEngine: Bool
    @ObservationIgnored let defaults: UserDefaults
    @ObservationIgnored let autoLaunchDaemon: Bool
    @ObservationIgnored let netdURLProvider: (@Sendable () -> URL?)?
    @ObservationIgnored let snapshotDebounceDuration: Duration
    @ObservationIgnored let syncSleepHandler: (@Sendable (Int) async throws -> Void)?
    @ObservationIgnored var ownerAuthenticator: @Sendable (String) async throws -> Bool
    @ObservationIgnored var daemonProcess: Process?
    @ObservationIgnored var pollTask: Task<Void, Never>?
    @ObservationIgnored var snapshotSyncTask: Task<Void, Never>?
    @ObservationIgnored var syncSleepTask: Task<Void, Never>?
    @ObservationIgnored var snapshotDebounceTask: Task<Void, Never>?
    @ObservationIgnored var pendingImmediateResync = false
    @ObservationIgnored var isSettingsVisible = false
    @ObservationIgnored var isShuttingDown = false
    @ObservationIgnored var sleepAssertionID: IOPMAssertionID = IOPMAssertionID(0)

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
        if let ipcClient {
            self.usesInjectedIPCClient = true
            self.usesInProcessEngine = false
            self.client = ipcClient
        } else if SSHInProcessCoreRegistry.shared.isAvailable {
            self.usesInjectedIPCClient = false
            self.usesInProcessEngine = true
            self.client = InProcessMeshIPCClient()
        } else {
            #if SSHMON_MAS
            if !isDemo && autoLaunchDaemon {
                _ = MacInProcessCoreBridge.bootstrapIfNeeded(stateDirectory: customStateDirectory)
            }
            self.usesInjectedIPCClient = false
            self.usesInProcessEngine = true
            self.client = InProcessMeshIPCClient()
            #else
            self.usesInjectedIPCClient = false
            self.usesInProcessEngine = false
            self.client = MeshIPCClient(socketPath: self.controlSocketPath)
            #endif
        }

        let savedURL = isDemo ? nil : defaults.string(forKey: "mesh.server-url.v1")?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let savedURL, !savedURL.isEmpty, savedURL.caseInsensitiveCompare(Self.legacyDefaultServerURL) != .orderedSame {
            self.serverURLInput = savedURL
        } else {
            self.serverURLInput = Self.defaultServerURL
            if !isDemo, savedURL?.caseInsensitiveCompare(Self.legacyDefaultServerURL) == .orderedSame {
                defaults.set(Self.defaultServerURL, forKey: "mesh.server-url.v1")
            }
        }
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

    func updatePollingLoop() {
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

    func applyStatus(_ next: MeshDaemonStatus) {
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

    // MARK: - Authentication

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

    func setBanner(_ text: String, isError: Bool) {
        bannerMessage = text
        bannerIsError = isError
    }

    static func defaultDeviceName() -> String {
        let localized = Host.current().localizedName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !localized.isEmpty { return localized }
        return ProcessInfo.processInfo.hostName
    }
}
