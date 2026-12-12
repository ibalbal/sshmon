import AppKit
import Darwin
import Foundation
import IOKit.pwr_mgt
import LocalAuthentication
import Network
import Observation
import SSHMonCore
import SSHMonShared
import SSHMonSSHMac

@MainActor
@Observable
final class MeshDaemonController {
    enum TOTPChallengeOrigin: Equatable, Sendable {
        case unspecified
        case sidebarAccountSheet
    }

    enum LocalNodeRelation: Equatable, Sendable {
        case remote
        case exactSelf
        case staleLocalGhost
    }

    enum ServerSyncState: Equatable, Sendable {
        case idle
        case syncing
        case synced(addedCount: Int, totalRemoteCount: Int)
    }

    struct PendingTOTPContext: Equatable {
        var username: String
        var password: String
        var deviceName: String
    }

    struct PendingDaemonUpgrade: Equatable, Sendable {
        enum Reason: String, Equatable, Sendable {
            case incompatibleVersion
            case binaryMismatch
            case bridgeUpgradeRequested
        }

        var activePTYCount: Int
        var runningPID: Int
        var runningVersion: String
        var reason: Reason
        var deferredUntilIdle: Bool = false
    }

    enum DaemonUpgradeAction: Equatable, Sendable {
        case restartNow
        case deferUntilIdle
    }

    enum BannerSource: Equatable, Sendable {
        case daemonLifecycle
        case operation
    }

    private struct StatusRefresh {
        var afterLinkUp = false
        var bootstrap = false
    }

    static let defaultServerURL = "https://api.sshmon.com"
    private static let legacyDefaultServerURL = "https://mesh.sshmon.app"
    static let localDevServerURL = "http://127.0.0.1:8090"
    static let snapshotSyncDefaultsKey = "mesh.sync-snapshots.v1"
    static let hiddenStaleNodesDefaultsKey = "mesh.hidden-stale-nodes.v1"
    static let maxDaemonLogBytes: Int64 = 2 * 1_024 * 1_024

    var status: MeshDaemonStatus
    var isBusy = false
    var pingingNodeIDs: Set<String> = []
    var upgradingNodeIDs: Set<String> = []
    var deletingNodeIDs: Set<String> = []
    private(set) var bannerMessage = ""
    private(set) var bannerIsError = false
    private(set) var bannerSource: BannerSource?

    // Unified bottom-left account sheet presentation state
    var isAccountSheetPresented = false
    var accountSheetRegisterMode = false

    var totpRequiredForLogin = false
    var isTOTPModalPresented = false
    var totpModalError = ""
    var pendingTOTPUsername = ""
    var totpChallengeOrigin: TOTPChallengeOrigin = .unspecified
    var latestCreatedShare: MeshShareCodeInfo?
    var serverSyncState: ServerSyncState = .idle
    var hiddenStaleNodeIDs: Set<String> = []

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
    /// Latest `GET /v1/host-ssh/probe` result for this Mac's own Remote Login (`sshd`).
    var hostSSHProbe: MeshHostSSHProbeResult?
    var isProbingHostSSH = false
    var pendingDaemonUpgrade: PendingDaemonUpgrade?
    let launchAgentController: DaemonLaunchAgentController

    @ObservationIgnored var snapshotCollector: (@MainActor () -> [MeshScalarHostSnapshot])? {
        didSet {
            if isDemo, let snapshotCollector {
                syncedHostCount = snapshotCollector().count
            }
            updateSnapshotSyncLoop()
        }
    }

    @ObservationIgnored var onPeersUpdatedForSync: (@MainActor () -> Void)?
    @ObservationIgnored var onPeerDeleted: (@MainActor (String) -> Void)?
    @ObservationIgnored var syncFeedbackClearTask: Task<Void, Never>?

    let isDemo: Bool
    let stateDirectory: URL
    let controlSocketPath: String

    var daemonLogURL: URL { stateDirectory.appendingPathComponent("netd.log") }
    var daemonRotatedLogURL: URL { stateDirectory.appendingPathComponent("netd.log.1") }

    @ObservationIgnored let client: any MeshIPCClientProtocol
    @ObservationIgnored let usesInjectedIPCClient: Bool
    @ObservationIgnored let usesInProcessEngine: Bool
    @ObservationIgnored let defaults: UserDefaults
    @ObservationIgnored let autoLaunchDaemon: Bool
    @ObservationIgnored let usesDefaultDaemonPaths: Bool
    @ObservationIgnored let allowUpgradeCheckWithInjectedClient: Bool
    @ObservationIgnored let netdURLProvider: (@Sendable () -> URL?)?
    @ObservationIgnored let snapshotDebounceDuration: Duration
    @ObservationIgnored let syncSleepHandler: (@Sendable (Int) async throws -> Void)?
    @ObservationIgnored var ownerAuthenticator: @Sendable (String) async throws -> Bool
    @ObservationIgnored var spawnedDaemon: SpawnedDaemonHandle?
    @ObservationIgnored var launchedBinarySHA256: String?
    @ObservationIgnored var isPerformingDeferredUpgrade = false
    @ObservationIgnored var inFlightLifecycleTask: Task<Bool, Never>?
    @ObservationIgnored var inFlightLifecycleTaskID: UUID?
    @ObservationIgnored var upgradeCompletionGeneration: Int = 0
    @ObservationIgnored var lastUpgradeSucceeded: Bool = false
    @ObservationIgnored private(set) var daemonLinkTask: Task<Void, Never>?
    @ObservationIgnored private var statusRefreshTask: Task<Bool, Never>?
    @ObservationIgnored private var pendingStatusRefresh: StatusRefresh?
    @ObservationIgnored var snapshotSyncTask: Task<Void, Never>?
    @ObservationIgnored var syncSleepTask: Task<Void, Never>?
    @ObservationIgnored var snapshotDebounceTask: Task<Void, Never>?
    @ObservationIgnored var pendingImmediateResync = false
    @ObservationIgnored var isSettingsVisible = false
    @ObservationIgnored var isShuttingDown = false
    @ObservationIgnored var sleepAssertionID: IOPMAssertionID = IOPMAssertionID(0)
    @ObservationIgnored var pendingTOTPContext: PendingTOTPContext?

    init(isDemo: Bool,
         autoLaunchDaemon: Bool = true,
         customSocketPath: String? = nil,
         customStateDirectory: URL? = nil,
         ipcClient: (any MeshIPCClientProtocol)? = nil,
         inProcessClient: InProcessMeshIPCClient? = nil,
         defaults: UserDefaults = .standard,
         snapshotDebounceDuration: Duration = .milliseconds(350),
         syncSleepHandler: (@Sendable (Int) async throws -> Void)? = nil,
         ownerAuthenticator: (@Sendable (String) async throws -> Bool)? = nil,
         netdURLProvider: (@Sendable () -> URL?)? = nil,
         launchAgentController: DaemonLaunchAgentController? = nil,
         allowUpgradeCheckWithInjectedClient: Bool = false) {
        self.isDemo = isDemo
        self.autoLaunchDaemon = autoLaunchDaemon
        self.usesDefaultDaemonPaths = (customSocketPath == nil && customStateDirectory == nil && netdURLProvider == nil)
        self.allowUpgradeCheckWithInjectedClient = allowUpgradeCheckWithInjectedClient
        self.netdURLProvider = netdURLProvider
        self.launchAgentController = launchAgentController ?? DaemonLaunchAgentController()
        self.defaults = defaults
        self.snapshotDebounceDuration = snapshotDebounceDuration
        self.syncSleepHandler = syncSleepHandler

        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true).appendingPathComponent("Library/Application Support", isDirectory: true)
        let resolvedSocketPath = customSocketPath ?? DaemonSocketPathResolver.resolvePath()
        self.controlSocketPath = resolvedSocketPath

        let resolvedInjected: Bool
        let resolvedInProcess: Bool
        let resolvedClient: any MeshIPCClientProtocol
        if let ipcClient {
            resolvedInjected = true
            resolvedInProcess = false
            resolvedClient = ipcClient
        } else if let inProcessClient {
            resolvedInjected = false
            resolvedInProcess = true
            resolvedClient = inProcessClient
        } else {
            resolvedInjected = false
            resolvedInProcess = false
            resolvedClient = MeshIPCClient(socketPath: resolvedSocketPath)
        }
        self.usesInjectedIPCClient = resolvedInjected
        self.usesInProcessEngine = resolvedInProcess
        self.client = resolvedClient

        if let customStateDirectory {
            self.stateDirectory = customStateDirectory
        } else {
            self.stateDirectory = appSupport
                .appendingPathComponent(BrandConstants.appSupportDirName, isDirectory: true)
                .appendingPathComponent("mesh", isDirectory: true)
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
        if !isDemo {
            self.hiddenStaleNodeIDs = Set(defaults.stringArray(forKey: Self.hiddenStaleNodesDefaultsKey) ?? [])
        }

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
        if resolvedInProcess { self.launchAgentController.recordLaunchMode(.inProcess) }
    }

    deinit {
        daemonLinkTask?.cancel()
        statusRefreshTask?.cancel()
    }

    func presentAccountSheet(registerMode: Bool = false) {
        accountSheetRegisterMode = registerMode
        isAccountSheetPresented = true
    }

    func dismissAccountSheet() {
        isAccountSheetPresented = false
    }

    var onlinePeerCount: Int {
        remotePeers.filter { $0.node.online }.count
    }

    func peer(for nodeID: String) -> MeshPeerRuntimeStatus? {
        let trimmed = nodeID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if !status.selfNodeId.isEmpty && trimmed == status.selfNodeId {
            return nil
        }
        return status.peers.first { $0.node.id == trimmed && nodeRelation($0.node) != .exactSelf }
    }

    static func linkBadgeText(for peer: MeshPeerRuntimeStatus) -> String {
        let lang = AppLanguageStore.shared
        if peer.keyConflict { return lang.tr("公钥变更已阻断") }
        if peer.node.pendingApproval { return lang.tr("待审批隔离") }
        guard peer.node.online else { return lang.tr("离线") }
        switch peer.route?.kind {
        case .lan, .meshDirect: return lang.trFormat("已直连 · %lld ms", max(1, peer.route?.rttMs ?? 0))
        case .meshRelay: return lang.trFormat("中继连通 · %lld ms", max(1, peer.route?.rttMs ?? 0))
        default: return lang.tr("未激活")
        }
    }

    // MARK: - Lifecycle

    func startObservingDaemonLink(
        _ updates: @escaping @Sendable () async -> AsyncStream<ConnectionEventState>
    ) {
        guard !isDemo, !isShuttingDown, daemonLinkTask == nil else { return }
        daemonLinkTask = Task { [weak self] in
            defer {
                if !Task.isCancelled { self?.daemonLinkTask = nil }
            }
            var previousLink: AirTTYDaemonLink?
            var previousStatusRevision: UInt64?
            var bootstrappedEpoch: String?
            let states = await updates()
            for await state in states {
                guard let self, !self.isShuttingDown, !Task.isCancelled else { break }
                let linkChanged = state.link != previousLink
                let revision = state.daemonStatusRevision
                let statusChanged = revision != nil && revision != previousStatusRevision
                previousLink = state.link
                previousStatusRevision = revision
                switch state.link {
                case .down where linkChanged && !self.usesInProcessEngine:
                    await self.ensureDaemonRunningIfNeeded(silent: false)
                case .up(let epoch) where linkChanged:
                    let bootstrap = epoch != bootstrappedEpoch
                    bootstrappedEpoch = epoch
                    self.requestStatusRefresh(afterLinkUp: true, bootstrap: bootstrap)
                case .up where statusChanged:
                    self.requestStatusRefresh()
                default:
                    break
                }
            }
        }
    }

    func stopObservingDaemonLink() {
        daemonLinkTask?.cancel()
        daemonLinkTask = nil
        pendingStatusRefresh = nil
        statusRefreshTask?.cancel()
    }

    private func finishLinkRefresh(refreshedStatus: Bool, bootstrap: Bool) async {
        if refreshedStatus, bannerIsError, bannerSource == .daemonLifecycle { clearBanner() }
        if bootstrap && status.loggedIn {
            triggerLocalNetworkAuthorizationIfNeeded()
            markServerSyncStarted()
            onPeersUpdatedForSync?()
            if let refreshed = try? await client.refreshPeers(), !isShuttingDown, !Task.isCancelled {
                applyStatus(refreshed)
                onPeersUpdatedForSync?()
            }
            if onPeersUpdatedForSync == nil, case .syncing = serverSyncState {
                resetServerSyncState()
            }
        }
    }

    func triggerLocalNetworkAuthorizationIfNeeded() {
        guard !isDemo, !usesInjectedIPCClient else { return }
        LocalNetworkPermissionService.shared.triggerAuthorizationIfNeeded()
    }

    func setSettingsVisible(_ visible: Bool) {
        guard isSettingsVisible != visible else { return }
        isSettingsVisible = visible
        guard visible, !isDemo, !isShuttingDown else { return }
        Task { [weak self] in
            await self?.ensureDaemonRunningIfNeeded()
        }
    }

    @discardableResult
    func refreshStatusSilently() async -> Bool {
        guard !isDemo, !isShuttingDown, !Task.isCancelled else { return false }
        return await requestStatusRefresh().value
    }

    @discardableResult
    private func requestStatusRefresh(afterLinkUp: Bool = false, bootstrap: Bool = false) -> Task<Bool, Never> {
        var pending = pendingStatusRefresh ?? StatusRefresh()
        pending.afterLinkUp = pending.afterLinkUp || afterLinkUp
        pending.bootstrap = pending.bootstrap || bootstrap
        pendingStatusRefresh = pending

        let previous = statusRefreshTask
        if let previous, !previous.isCancelled { return previous }
        let task = Task { [weak self] in
            // A stopped observer can leave a cancelled IPC read winding down.
            _ = await previous?.value
            defer { if !Task.isCancelled { self?.statusRefreshTask = nil } }
            var refreshed = false
            while let self, !self.isShuttingDown, !Task.isCancelled, let pending = self.pendingStatusRefresh {
                self.pendingStatusRefresh = nil
                refreshed = await self.readDaemonStatus()
                guard !self.isShuttingDown, !Task.isCancelled else { break }
                if pending.afterLinkUp {
                    await self.finishLinkRefresh(refreshedStatus: refreshed, bootstrap: pending.bootstrap)
                }
            }
            return refreshed
        }
        statusRefreshTask = task
        return task
    }

    private func readDaemonStatus() async -> Bool {
        do {
            let latest = try await client.status(timeout: 3)
            guard !isShuttingDown, !Task.isCancelled else { return false }
            applyStatus(latest)
            return true
        } catch {
            guard !isShuttingDown, !Task.isCancelled else { return false }
            if status.running { status.running = false }
            updateSleepAssertion()
            return false
        }
    }

    func applyStatus(_ next: MeshDaemonStatus) {
        var sanitized = next
        let selfID = next.selfNodeId.trimmingCharacters(in: .whitespacesAndNewlines)
        let selfPub = next.selfPublicKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if !selfID.isEmpty || !selfPub.isEmpty {
            sanitized.peers.removeAll { entry in
                let nid = entry.node.id.trimmingCharacters(in: .whitespacesAndNewlines)
                let npub = entry.node.publicKey.trimmingCharacters(in: .whitespacesAndNewlines)
                return (!selfID.isEmpty && nid == selfID)
                    || (!selfPub.isEmpty && !npub.isEmpty && npub == selfPub)
            }
        }

        let wasLoggedIn = status.loggedIn
        let prevSignalConnected = status.signalConnected
        let prevSelfID = status.selfNodeId
        let prevPeerSig = status.peers.map { "\($0.node.id):\($0.node.pendingApproval):\($0.node.allowHostMetrics):\($0.node.allowHostPTY):\($0.node.allowHostSSH):\($0.node.hostSSHPort):\($0.node.allowLocalForwards):\($0.node.localForwardPorts):\($0.keyConflict):\($0.node.displayName)" }
        let nextPeerSig = sanitized.peers.map { "\($0.node.id):\($0.node.pendingApproval):\($0.node.allowHostMetrics):\($0.node.allowHostPTY):\($0.node.allowHostSSH):\($0.node.hostSSHPort):\($0.node.allowLocalForwards):\($0.node.localForwardPorts):\($0.keyConflict):\($0.node.displayName)" }

        if status != sanitized { status = sanitized }
        if !sanitized.serverUrl.isEmpty && serverURLInput.isEmpty {
            serverURLInput = sanitized.serverUrl
        }
        if !sanitized.loggedIn { resetServerSyncState() }
        reconcilePendingDaemonUpgrade(with: sanitized)
        updateSleepAssertion()
        updateSnapshotSyncLoop()

        if sanitized.loggedIn && (!wasLoggedIn || prevSignalConnected != sanitized.signalConnected || prevSelfID != sanitized.selfNodeId || prevPeerSig != nextPeerSig) {
            onPeersUpdatedForSync?()
        }
    }

    func setBanner(_ text: String, isError: Bool, source: BannerSource) {
        bannerMessage = text
        bannerIsError = isError
        bannerSource = source
    }

    func clearBanner() {
        bannerMessage = ""
        bannerIsError = false
        bannerSource = nil
    }

    func clearInFlightLifecycleTask(id: UUID) {
        guard inFlightLifecycleTaskID == id else { return }
        inFlightLifecycleTask = nil
        inFlightLifecycleTaskID = nil
    }

    static func defaultDeviceName() -> String {
        let localized = Host.current().localizedName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return localized.isEmpty ? ProcessInfo.processInfo.hostName : localized
    }
}
