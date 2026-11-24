import Combine
import Foundation
import SSHMonPersistence
import SSHMonShared
import SwiftUI

public enum MobileTab: String, CaseIterable, Identifiable {
    case dashboard
    case terminal
    case alerts
    case settings
    public var id: String { rawValue }
}

public enum FleetFilterMode: String, CaseIterable, Identifiable {
    case all = "全部"
    case attention = "异常"
    case online = "运行中"
    case localDirect = "直连"
    public var id: String { rawValue }
}

/// Thin composition root coordinating `AuthStore`, `FleetStore`, `TerminalStore`, `AlertStore`, and `WatchBridge`.
@MainActor
public final class MobileAppModel: ObservableObject {
    @Published public var selectedTab: MobileTab = .dashboard
    @Published public var dashboardPath: [UUID] = []
    @Published public var activeDeepLinkBanner: DeepLinkAlertPayload?
    @Published public var appearanceMode: MobileAppearanceMode = .system {
        didSet {
            UserDefaults.standard.set(appearanceMode.rawValue, forKey: "ios.appearance.mode.v1")
        }
    }

    public let apiClient = MobileServerAPIClient()
    public let authStore: AuthStore
    public let fleetStore: FleetStore
    public let terminalStore: TerminalStore
    public let alertStore: AlertStore
    public let watchBridge: WatchBridge
    public let watchSync = WatchLink.shared
    public let pushCoordinator = PushNotificationCoordinator.shared

    private var cancellables = Set<AnyCancellable>()
    private var pollingTask: Task<Void, Never>?
    private var isSceneActive: Bool = true

    public init() {
        let auth = AuthStore()
        let fleet = FleetStore()
        let terminal = TerminalStore()
        let alerts = AlertStore()
        self.authStore = auth
        self.fleetStore = fleet
        self.terminalStore = terminal
        self.alertStore = alerts
        self.watchBridge = WatchBridge(link: .shared, apiClient: apiClient, authStore: auth, fleetStore: fleet)

        if let savedMode = UserDefaults.standard.string(forKey: "ios.appearance.mode.v1"),
           let mode = MobileAppearanceMode(rawValue: savedMode) {
            appearanceMode = mode
        }

        auth.restoreCachedBundle()
        fleet.restoreCachedCloudHosts(hasAuth: auth.authBundle != nil)
        if auth.authBundle == nil && fleet.localServers.isEmpty,
           let staleCatalog = MobileAppGroupCache.loadCatalog() {
            let demoSet = Set(FleetStore.demoIDs)
            if !staleCatalog.hosts.isEmpty && staleCatalog.hosts.allSatisfy({ demoSet.contains($0.hostID) }) {
                MobileAppGroupCache.clear()
            }
        }

        bindStores()
        watchSync.activate()
        Task { await bootstrapSession() }
    }

    private func bindStores() {
        authStore.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &cancellables)
        fleetStore.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &cancellables)
        terminalStore.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &cancellables)
        alertStore.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &cancellables)

        fleetStore.onCatalogChanged = { [weak self] in
            self?.watchBridge.publishCurrentCatalog()
        }
        pushCoordinator.onDeviceTokenReady = { [weak self] hex in
            guard let self else { return }
            await self.authStore.uploadPushTokenIfLoggedIn(hex: hex, apiClient: self.apiClient, pushCoordinator: self.pushCoordinator)
        }
        pushCoordinator.onDeepLinkReceived = { [weak self] payload in
            self?.handleNotificationDeepLink(payload)
        }
    }

    // MARK: - Store Forwarding Properties (Preserves View Surface Compatibility)

    public var authBundle: MobileAuthBundle? { authStore.authBundle }
    public var daemonStatus: MeshDaemonStatus { authStore.daemonStatus }
    public var isAuthenticating: Bool { authStore.isAuthenticating }
    public var authErrorMessage: String {
        get { authStore.authErrorMessage }
        set { authStore.authErrorMessage = newValue }
    }
    public var trustedHostKeys: [MobileTrustedHostKey] { authStore.trustedHostKeys }

    public var cloudHosts: [HostSnapshot] { fleetStore.cloudHosts }
    public var localServers: [ServerDefinition] { fleetStore.localServers }
    public var jumpChannels: [SSHJumpChannel] { fleetStore.jumpChannels }
    public var isDemoMode: Bool {
        get { fleetStore.isDemoMode }
        set { fleetStore.isDemoMode = newValue }
    }
    public var searchQuery: String {
        get { fleetStore.searchQuery }
        set { fleetStore.searchQuery = newValue }
    }
    public var filterMode: FleetFilterMode {
        get { fleetStore.filterMode }
        set { fleetStore.filterMode = newValue }
    }
    public var lastPollAt: Date? { fleetStore.lastPollAt }
    public var pollError: String { fleetStore.pollError }
    public var realMergedHosts: [HostSnapshot] { fleetStore.realMergedHosts }
    public var mergedHosts: [HostSnapshot] { fleetStore.mergedHosts }
    public var filteredHosts: [HostSnapshot] { fleetStore.filteredHosts }
    public var fleetSummary: (online: Int, attention: Int, offline: Int) { fleetStore.fleetSummary }

    public var alertRules: MobileAlertRulesConfig {
        get { alertStore.alertRules }
        set { alertStore.alertRules = newValue }
    }
    public var alertEvents: [MobileAlertEventItem] { alertStore.alertEvents }
    public var isSavingRules: Bool { alertStore.isSavingRules }
    public var alertFeedbackMessage: String {
        get { alertStore.alertFeedbackMessage }
        set { alertStore.alertFeedbackMessage = newValue }
    }
    public var triggeredAlertCount: Int { alertStore.triggeredAlertCount }

    public var terminalSessions: [MobileTerminalSessionController] { terminalStore.sessions }
    public var selectedTerminalID: UUID? {
        get { terminalStore.selectedSessionID }
        set { terminalStore.selectedSessionID = newValue }
    }
    public var isPresentingTerminal: Bool {
        get { terminalStore.isPresentingWorkspace }
        set { terminalStore.isPresentingWorkspace = newValue }
    }

    // MARK: - Lifecycle & Foreground Polling

    private func bootstrapSession() async {
        try? MobileBridgeClient.shared.initializeIfNeeded()
        await authStore.refreshTrustedHostKeys()
        authStore.restoreCachedBundle()
        fleetStore.restoreCachedCloudHosts(hasAuth: authStore.authBundle != nil)

        if authStore.authBundle != nil {
            startForegroundPollingLoop()
            do {
                _ = try await authStore.restoreSessionOnLaunch()
                await refreshAlertsData()
                if !pushCoordinator.deviceTokenHex.isEmpty {
                    await authStore.uploadPushTokenIfLoggedIn(
                        hex: pushCoordinator.deviceTokenHex, apiClient: apiClient, pushCoordinator: pushCoordinator
                    )
                }
            } catch {
                fleetStore.setPollError(error.localizedDescription)
                watchBridge.publishCurrentCatalog()
            }
        } else if fleetStore.cloudHosts.isEmpty && fleetStore.localServers.isEmpty {
            fleetStore.isDemoMode = true
        }
        startForegroundPollingLoop()
    }

    public func setSceneActive(_ active: Bool) {
        isSceneActive = active
        if active {
            startForegroundPollingLoop()
            Task {
                await pushCoordinator.refreshAuthorizationStatus()
                await authStore.refreshTrustedHostKeys()
            }
        } else {
            pollingTask?.cancel()
            pollingTask = nil
        }
    }

    private func startForegroundPollingLoop() {
        pollingTask?.cancel()
        pollingTask = Task { [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                if self.isSceneActive {
                    await self.refreshSnapshotsOnce()
                }
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }

    // MARK: - Delegated Actions

    public func loginOrRegister(isRegister: Bool, serverURL: String, username: String, password: String) async {
        guard await authStore.loginOrRegister(isRegister: isRegister, serverURL: serverURL, username: username, password: password) != nil else {
            return
        }
        if fleetStore.isDemoMode { fleetStore.isDemoMode = false }
        await refreshSnapshotsOnce()
        await refreshAlertsData()
        if !pushCoordinator.deviceTokenHex.isEmpty {
            await authStore.uploadPushTokenIfLoggedIn(
                hex: pushCoordinator.deviceTokenHex, apiClient: apiClient, pushCoordinator: pushCoordinator
            )
        }
        startForegroundPollingLoop()
    }

    public func logout() async {
        await authStore.logout(apiClient: apiClient, pushCoordinator: pushCoordinator)
        fleetStore.clearCloudHosts()
        alertStore.clearEvents()
        if fleetStore.localServers.isEmpty {
            MobileAppGroupCache.clear()
        }
        _ = await watchBridge.pushLoggedOutClear()
        watchBridge.publishCurrentCatalog()
    }

    public func refreshMeshPeers() async { await authStore.refreshMeshPeers() }

    public func redeemShareCode(_ code: String, serverURL: String = "") async throws -> MeshShareGrantInfo {
        let grant = try await authStore.redeemShareCode(code, serverURL: serverURL)
        await refreshSnapshotsOnce()
        return grant
    }

    public func refreshSnapshotsOnce() async {
        await fleetStore.refreshSnapshotsOnce(authStore: authStore, apiClient: apiClient)
    }

    public func recordLocalLiveMetrics(hostID: UUID, name: String, metrics: LinuxMetricsSnapshot) {
        fleetStore.recordLocalLiveMetrics(hostID: hostID, name: name, metrics: metrics)
    }

    public func isHostOffline(_ host: HostSnapshot, now: Date = Date()) -> Bool { fleetStore.isHostOffline(host, now: now) }
    public func isHostHighLoad(_ host: HostSnapshot, now: Date = Date()) -> Bool { fleetStore.isHostHighLoad(host, now: now) }
    public func isHostAnomaly(_ host: HostSnapshot, now: Date = Date()) -> Bool { fleetStore.isHostAnomaly(host, now: now) }
    public func filterCount(for mode: FleetFilterMode) -> Int { fleetStore.filterCount(for: mode) }
    public func hostMetadata(_ host: HostSnapshot) -> (endpoint: String, tag: String?) { fleetStore.hostMetadata(host, daemonStatus: daemonStatus) }
    public func shareSummary(for host: HostSnapshot) -> String { fleetStore.shareSummary(for: host) }
    public func queryHistory(hostID: UUID, hours: Double) async -> [BasicHistorySample] { await fleetStore.queryHistory(hostID: hostID, hours: hours) }

    public func pushWatchSnapshotNow() async -> WatchPushOutcome { await watchBridge.pushSnapshotNow() }
    public func rotateWatchToken() async throws -> WatchPushOutcome { try await watchBridge.rotateWatchToken() }

    public func refreshAlertsData() async {
        await alertStore.refreshAlertsData(authBundle: authBundle, isDemoMode: isDemoMode, apiClient: apiClient)
    }

    public func saveAlertRules() async {
        await alertStore.saveAlertRules(authBundle: authBundle, apiClient: apiClient)
    }

    public func handleNotificationDeepLink(_ payload: DeepLinkAlertPayload) {
        activeDeepLinkBanner = payload
        selectedTab = .dashboard
        dashboardPath = [payload.hostID]
    }

    public func handleIncomingURL(_ url: URL) {
        if let hostID = WidgetSnapshotContract.hostID(from: url) {
            selectedTab = .dashboard
            dashboardPath = [hostID]
        }
    }

    public func upsertServer(_ server: ServerDefinition, secrets: MobileKeychainStore.StoredSSHSecrets) throws {
        try fleetStore.upsertServer(server, secrets: secrets)
    }

    public func deleteServer(id: UUID) {
        fleetStore.deleteServer(id: id)
        if authBundle == nil && fleetStore.localServers.isEmpty {
            MobileAppGroupCache.clear()
            Task { _ = await watchBridge.pushLoggedOutClear() }
        } else {
            watchBridge.publishCurrentCatalog()
        }
    }

    public func upsertJumpChannel(_ jump: SSHJumpChannel, secrets: MobileKeychainStore.StoredSSHSecrets) throws {
        try fleetStore.upsertJumpChannel(jump, secrets: secrets)
    }

    public func deleteJumpChannel(id: UUID) { fleetStore.deleteJumpChannel(id: id) }
    public func refreshTrustedHostKeys() async { await authStore.refreshTrustedHostKeys() }
    public func resetTrustedHostKey(_ scopeKey: String) async { await authStore.resetTrustedHostKey(scopeKey) }

    public func resolveConnectionTarget(for hostID: UUID) -> (
        title: String, subtitle: String, transport: MobileChannelTransport, sshConfig: MobileBridgeSSHConfig, peerNodeID: String?
    )? {
        fleetStore.resolveConnectionTarget(for: hostID, daemonStatus: daemonStatus)
    }

    public func openTerminalForHost(_ hostID: UUID, presentImmediately: Bool = true) -> Bool {
        terminalStore.openSessionForHost(hostID, resolvedTarget: resolveConnectionTarget(for: hostID), presentImmediately: presentImmediately)
    }

    public func openCustomTerminal(
        title: String, subtitle: String, transport: MobileChannelTransport,
        peerNodeID: String?, sshConfig: MobileBridgeSSHConfig, presentImmediately: Bool = true
    ) {
        terminalStore.openCustomSession(
            title: title, subtitle: subtitle, transport: transport,
            peerNodeID: peerNodeID, sshConfig: sshConfig, presentImmediately: presentImmediately
        )
    }

    public func closeTerminal(id: UUID) { terminalStore.closeSession(id: id) }
}
