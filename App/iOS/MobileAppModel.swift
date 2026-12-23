import SSHMonCore
import Foundation
import Observation
import SSHMonPersistence
import SSHMonShared
import SwiftTerm
import SwiftUI
import UIKit

public enum MobileTab: String, CaseIterable, Identifiable, Sendable {
    case inbox
    case terminal
    case nodes
    case settings
    case search
    public var id: String { rawValue }
    public static let dashboard: MobileTab = .nodes
    public static let alerts: MobileTab = .inbox
}

public enum FleetFilterMode: String, CaseIterable, Identifiable {
    case all = "全部"
    case attention = "关注"
    case offline = "离线"
    public var id: String { rawValue }
}

/// Thin `@Observable` composition root holding cross-store navigation state only.
/// Zero Combine broadcast forwarding: each view subscribes directly to the specific `@Observable` Store it reads.
@Observable
@MainActor
public final class MobileAppModel {
    public var selectedTab: MobileTab = .inbox { didSet { updateFleetVisibility() } }
    public var dashboardPath: [UUID] = [] { didSet { updateFleetVisibility() } }
    public var activeDeepLinkBanner: DeepLinkAlertPayload?
    public var appearanceMode: MobileAppearanceMode = .system {
        didSet { dataRoot.defaults.set(appearanceMode.rawValue, forKey: "ios.appearance.mode.v1") }
    }

    public var isPresentingTerminal: Bool {
        get { terminalStore.isPresentingWorkspace }
        set {
            terminalStore.isPresentingWorkspace = newValue
            updateFleetVisibility()
        }
    }

    public let apiClient = MobileServerAPIClient()
    /// Single app-owned render registry injected into every `MobileTerminalView` (P2-06C-D).
    public let windowRenderRegistry = MobileTerminalWindowRenderRegistry()
    public let terminalCheckpointStore: TerminalCheckpointStore
    public let terminalLayoutStore: TerminalWorkspaceLayoutStore
    public let authStore: AuthStore
    public let fleetStore: FleetStore
    public let terminalStore: TerminalStore
    public let terminalAppearanceStore: TerminalAppearanceStore
    public let alertStore: AlertStore
    public let cockpitStore: CockpitInboxStore
    public let orchestrationStore: CockpitOrchestrationStore
    public let ecosystemStore: MobileEcosystemStore
    public let dataRoot: AirTTYDataRoot
    let snippetSync: MobileSnippetSyncService
    public let pushCoordinator = PushNotificationCoordinator.shared

    @ObservationIgnored private var isSceneActive: Bool = true
    @ObservationIgnored private var isHostDetailVisible: Bool = false
    @ObservationIgnored private var backgroundedAt: Date?
    @ObservationIgnored private var isBootstrapping: Bool = false

    public convenience init(dataRoot: AirTTYDataRoot) {
        self.init(autoBootstrap: true, dataRoot: dataRoot,
                  terminalAppearanceStore: TerminalAppearanceStore(defaults: dataRoot.defaults),
                  authKeychainStore: MobileKeychainStore(service: dataRoot.iosSecretService))
    }

    public convenience init(
        autoBootstrap: Bool,
        terminalAppearanceStore: TerminalAppearanceStore,
        terminalCheckpointStore: TerminalCheckpointStore? = nil,
        terminalLayoutStore: TerminalWorkspaceLayoutStore? = nil
    ) {
        let root = AirTTYDataRoot.memory(defaults: terminalAppearanceStore.defaults)
        self.init(autoBootstrap: autoBootstrap, dataRoot: root, terminalAppearanceStore: terminalAppearanceStore,
                  terminalCheckpointStore: terminalCheckpointStore, terminalLayoutStore: terminalLayoutStore,
                  authKeychainStore: MobileKeychainStore(service: root.iosSecretService))
    }

    public convenience init(
        autoBootstrap: Bool,
        terminalAppearanceStore: TerminalAppearanceStore,
        terminalCheckpointStore: TerminalCheckpointStore? = nil,
        terminalLayoutStore: TerminalWorkspaceLayoutStore? = nil,
        authKeychainStore: MobileKeychainStore,
        authBundleAccount: String = MobileKeychainStore.defaultAuthSessionAccount
    ) {
        self.init(autoBootstrap: autoBootstrap, dataRoot: .memory(defaults: terminalAppearanceStore.defaults),
                  terminalAppearanceStore: terminalAppearanceStore, terminalCheckpointStore: terminalCheckpointStore,
                  terminalLayoutStore: terminalLayoutStore, authKeychainStore: authKeychainStore,
                  authBundleAccount: authBundleAccount)
    }

    private init(
        autoBootstrap: Bool,
        dataRoot: AirTTYDataRoot,
        terminalAppearanceStore: TerminalAppearanceStore,
        terminalCheckpointStore: TerminalCheckpointStore? = nil,
        terminalLayoutStore: TerminalWorkspaceLayoutStore? = nil,
        authKeychainStore: MobileKeychainStore,
        authBundleAccount: String = MobileKeychainStore.defaultAuthSessionAccount
    ) {
        let auth = AuthStore(keychainStore: authKeychainStore, authBundleAccount: authBundleAccount)
        self.dataRoot = dataRoot
        self.ecosystemStore = MobileEcosystemStore(defaults: dataRoot.defaults)
        let fleet = FleetStore(dataRoot: dataRoot, keychainStore: authKeychainStore)
        let terminalCheckpointStore = terminalCheckpointStore ?? TerminalCheckpointStore(
            directory: dataRoot.paths.file("terminal-checkpoints"))
        let terminalLayoutStore = terminalLayoutStore ?? TerminalWorkspaceLayoutStore(
            directoryURL: dataRoot.paths.file("terminal-workspace-layout"))
        let renderRegistry = self.windowRenderRegistry
        let terminal = TerminalStore(
            appearanceStore: terminalAppearanceStore,
            windowRenderProvider: renderRegistry,
            checkpoints: terminalCheckpointStore,
            layoutStore: terminalLayoutStore,
            targetResolver: { [weak fleet, weak auth] serverID, peerNodeID in
                guard let fleet, let auth else { return nil }
                if let serverID, let resolved = fleet.resolveConnectionTarget(for: serverID, daemonStatus: auth.daemonStatus) {
                    return resolved
                }
                if let peerNodeID, !peerNodeID.isEmpty {
                    let hostID = DeterministicNodeUUID.uuid(forNodeID: peerNodeID)
                    return fleet.resolveConnectionTarget(for: hostID, daemonStatus: auth.daemonStatus)
                }
                return nil
            },
            peerListProvider: { [weak auth] in auth?.remoteMeshPeers ?? [] }
        )
        self.snippetSync = MobileSnippetSyncService(
            store: terminal.snippets, defaults: dataRoot.defaults,
            stateDirectory: dataRoot.mobileDirectory.appendingPathComponent("SnippetSync", isDirectory: true)
        )
        let alerts = AlertStore(defaults: dataRoot.defaults)
        let cockpit = CockpitInboxStore(dataRoot: dataRoot)
        let orchestration = CockpitOrchestrationStore()
        self.terminalCheckpointStore = terminalCheckpointStore
        self.terminalLayoutStore = terminalLayoutStore
        self.authStore = auth
        self.fleetStore = fleet
        self.terminalStore = terminal
        self.terminalAppearanceStore = terminalAppearanceStore
        self.alertStore = alerts
        self.cockpitStore = cockpit
        self.orchestrationStore = orchestration

        if let savedMode = dataRoot.defaults.string(forKey: "ios.appearance.mode.v1"),
           let mode = MobileAppearanceMode(rawValue: savedMode) {
            appearanceMode = mode
        }

        auth.restoreCachedBundle()
        fleet.restoreCachedCloudHosts(hasAuth: auth.authBundle != nil)
        if auth.authBundle == nil && fleet.localServers.isEmpty,
           let staleCatalog = MobileAppGroupCache.loadCatalog(dataRoot: dataRoot) {
            let demoSet = Set(FleetStore.demoIDs)
            if !staleCatalog.hosts.isEmpty && staleCatalog.hosts.allSatisfy({ demoSet.contains($0.hostID) }) {
                MobileAppGroupCache.clear(dataRoot: dataRoot)
            }
        }

        bindCallbacks()
        bindCockpitCallbacks()
        #if DEBUG
        if DebugLaunchOptions.isRouteSnapshot { return }
        #endif
        MobileLifecycleCoordinator.shared.attach(terminalStore: terminal, authStore: auth)
        if autoBootstrap {
            isBootstrapping = true
            Task { await bootstrapSession() }
        }
    }

    private func bindCallbacks() {
        fleetStore.onCatalogChanged = { [weak self] in self?.publishWidgetCatalog() }
        fleetStore.onPollTick = { [weak self] in await self?.refreshSnapshotsOnce() }
        pushCoordinator.onDeviceTokenReady = { [weak self] hex in
            guard let self else { return }
            await self.authStore.uploadPushTokenIfLoggedIn(
                hex: hex, apiClient: self.apiClient, pushCoordinator: self.pushCoordinator
            )
        }
        pushCoordinator.onDeepLinkReceived = { [weak self] payload in
            self?.handleNotificationDeepLink(payload)
        }
        pushCoordinator.onTerminalSessionDeepLink = { [weak self] sessionID in
            self?.openTerminalFromIdentifier(sessionID: sessionID.uuidString, nodeID: nil)
        }
    }

    /// Persists the current merged host catalog to the shared App Group for iOS Widgets (`SSHMonIOSWidget`).
    private func publishWidgetCatalog() {
        guard authStore.authBundle != nil || !fleetStore.localServers.isEmpty else { return }
        let catalog = HostSnapshotCatalog(hosts: Array(fleetStore.realMergedHosts.prefix(128)))
        guard catalog.isValid else { return }
        MobileAppGroupCache.saveCatalog(catalog, dataRoot: dataRoot)
    }

    // MARK: - Lifecycle & Visibility-Driven Polling

    private func bootstrapSession() async {
        defer {
            isBootstrapping = false
            updateFleetVisibility()
            fleetStore.startPolling(immediatePoll: false)
            MobileLifecycleCoordinator.shared.schedulePowerPolicyEvaluation()
        }
        do {
            _ = try MobileBridgeClient.connectionClient()
        } catch {
            fleetStore.setPollError(error.localizedDescription)
            return
        }
        await authStore.refreshTrustedHostKeys()
        authStore.restoreCachedBundle()
        fleetStore.restoreCachedCloudHosts(hasAuth: authStore.authBundle != nil)

        if authStore.authBundle != nil {
            do {
                // Refresh/validate the persisted token BEFORE activating terminal trust or polling so
                // launch never grants checkpoint access to an unverified cached bundle (06C-B P0).
                _ = try await authStore.restoreSessionOnLaunch()
                await terminalStore.activateVerifiedAccount(
                    authStore.makeTerminalTrustContext(store: terminalCheckpointStore)
                )
                await refreshSnapshotsOnce()
                await refreshAlertsData()
                await refreshCockpitInbox()
                if !pushCoordinator.deviceTokenHex.isEmpty {
                    await authStore.uploadPushTokenIfLoggedIn(
                        hex: pushCoordinator.deviceTokenHex, apiClient: apiClient, pushCoordinator: pushCoordinator
                    )
                }
            } catch {
                fleetStore.setPollError(MobileAPIError.friendlyMessage(for: error, fallback: error.localizedDescription))
                publishWidgetCatalog()
            }
        } else if fleetStore.cloudHosts.isEmpty && fleetStore.localServers.isEmpty {
            fleetStore.isDemoMode = true
            cockpitStore.loadDemoData()
            orchestrationStore.loadDemoData(); ecosystemStore.loadDemoData()
            recomputeOrchestrationScores()
        }
    }

    public func setSceneActive(_ active: Bool) {
        let wasActive = isSceneActive
        isSceneActive = active
        MobileLifecycleCoordinator.shared.handleSceneActiveChanged(active)
        if active {
            backgroundedAt = nil
            updateFleetVisibility()
            cockpitStore.pruneExpiredApprovals()
            orchestrationStore.pruneExpiredGates()
            Task {
                await pushCoordinator.refreshAuthorizationStatus()
                await authStore.refreshTrustedHostKeys()
                await refreshCockpitInbox()
            }
        } else {
            if wasActive {
                backgroundedAt = Date()
            }
            updateFleetVisibility()
        }
    }

    public func setHostDetailVisible(_ visible: Bool) {
        isHostDetailVisible = visible
        updateFleetVisibility()
    }

    public func updateFleetVisibility() {
        #if DEBUG
        if DebugLaunchOptions.isRouteSnapshot { return }
        #endif
        guard !isBootstrapping else { return }
        let resolved = FleetPollingPolicy.resolveVisibility(
            isSceneActive: isSceneActive,
            isFleetTabSelected: selectedTab == .dashboard || selectedTab == .search,
            isHostDetailVisible: isHostDetailVisible || !dashboardPath.isEmpty,
            isTerminalFullScreen: terminalStore.isPresentingWorkspace
        )
        fleetStore.setVisibility(resolved)
    }

    // MARK: - Cross-Store Actions

    @discardableResult
    public func loginOrRegister(
        isRegister: Bool,
        serverURL: String,
        username: String,
        password: String,
        totpCode: String? = nil
    ) async -> Bool {
        guard await authStore.loginOrRegister(
            isRegister: isRegister,
            serverURL: serverURL,
            username: username,
            password: password,
            totpCode: totpCode
        ) != nil else {
            return false
        }
        if fleetStore.isDemoMode { fleetStore.isDemoMode = false }
        cockpitStore.clearForLogout(); orchestrationStore.clearForLogout(); ecosystemStore.clearForLogout()
        await terminalStore.activateVerifiedAccount(
            authStore.makeTerminalTrustContext(store: terminalCheckpointStore)
        )
        await refreshSnapshotsOnce()
        await refreshAlertsData()
        await prepareCockpitAfterLogin()
        if !pushCoordinator.deviceTokenHex.isEmpty {
            await authStore.uploadPushTokenIfLoggedIn(
                hex: pushCoordinator.deviceTokenHex, apiClient: apiClient, pushCoordinator: pushCoordinator
            )
        }
        updateFleetVisibility()
        fleetStore.startPolling(immediatePoll: false)
        return true
    }

    public func logout() async {
        await cleanupCockpitBeforeLogout()
        await authStore.logout(apiClient: apiClient, pushCoordinator: pushCoordinator)
        fleetStore.credentialBindingRegistry.switchAccount(scope: AirTTYCredentialBindingRegistry.localAccountScope)
        if let client = try? MobileBridgeClient.connectionClient() {
            await client.events.invalidateProviderRequests()
        }
        fleetStore.clearCloudHosts()
        alertStore.clearEvents()
        if fleetStore.localServers.isEmpty {
            MobileAppGroupCache.clear(dataRoot: dataRoot)
        } else {
            publishWidgetCatalog()
        }
    }

    public func redeemShareCode(_ code: String, serverURL: String = "") async throws -> MeshShareGrantInfo {
        let grant = try await authStore.redeemShareCode(code, serverURL: serverURL)
        await refreshSnapshotsOnce()
        return grant
    }

    @discardableResult
    public func approveMeshPeerNode(nodeID: String, approved: Bool = true) async -> Bool {
        let ok = await authStore.approvePeerNode(nodeID: nodeID, approved: approved)
        if ok && approved {
            await refreshSnapshotsOnce()
        }
        return ok
    }

    @discardableResult
    public func deleteMeshPeerNode(nodeID: String) async -> Bool {
        let ok = await authStore.deletePeerNode(nodeID: nodeID)
        if ok {
            do {
                try await fleetStore.removePeerNodeEntries(nodeID: nodeID, terminals: terminalStore)
            } catch {
                fleetStore.setPollError("节点已移除，本机历史清理失败。\(error.localizedDescription)")
                return false
            }
            if authStore.authBundle == nil && fleetStore.localServers.isEmpty {
                MobileAppGroupCache.clear(dataRoot: dataRoot)
            } else {
                publishWidgetCatalog()
            }
            await refreshSnapshotsOnce()
        }
        return ok
    }

    public func refreshSnapshotsOnce() async {
        await fleetStore.refreshSnapshotsOnce(authStore: authStore, apiClient: apiClient)
        recomputeOrchestrationScores()
    }

    public func refreshAlertsData() async {
        await alertStore.refreshAlertsData(authBundle: authStore.authBundle, isDemoMode: fleetStore.isDemoMode, apiClient: apiClient)
    }

    public func saveAlertRules() async {
        await alertStore.saveAlertRules(authBundle: authStore.authBundle, apiClient: apiClient)
    }

    public func handleNotificationDeepLink(_ payload: DeepLinkAlertPayload) {
        activeDeepLinkBanner = payload
        selectedTab = .dashboard
        dashboardPath = [payload.hostID]
    }

    public func handleIncomingURL(_ url: URL) {
        if handleCockpitURL(url) { return }
        if let hostID = WidgetSnapshotContract.hostID(from: url) {
            selectedTab = .nodes
            dashboardPath = [hostID]
        }
    }

    public func deleteServer(id: UUID) async throws {
        try await terminalStore.removeHost(id)
        try fleetStore.deleteServer(id: id)
        if authStore.authBundle == nil && fleetStore.localServers.isEmpty {
            MobileAppGroupCache.clear(dataRoot: dataRoot)
        } else {
            publishWidgetCatalog()
        }
    }

    public func resolveConnectionTarget(for hostID: UUID) -> FleetStore.ConnectionTarget? {
        fleetStore.resolveConnectionTarget(for: hostID, daemonStatus: authStore.daemonStatus)
    }

    @discardableResult
    public func openTerminalForHost(_ hostID: UUID, presentImmediately: Bool = true) -> Bool {
        // Legacy keys migrate in the user-initiated leader's preparation (B.21 K9-9), not here.
        guard fleetStore.connectionConfigurationError(for: hostID) == nil else { return false }
        let opened = terminalStore.openSessionForHost(
            hostID,
            resolvedTarget: resolveConnectionTarget(for: hostID),
            presentImmediately: presentImmediately
        )
        updateFleetVisibility()
        return opened
    }

    public func openCustomTerminal(
        title: String, subtitle: String, serverID: UUID? = nil,
        target: AirTTYConnectionTarget,
        credentialSource: (any AirTTYCredentialSource)? = nil,
        presentImmediately: Bool = true
    ) {
        terminalStore.openCustomSession(
            title: title, subtitle: subtitle, serverID: serverID,
            target: target, credentialSource: credentialSource, presentImmediately: presentImmediately
        )
        updateFleetVisibility()
    }
}
