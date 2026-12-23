import AppKit
import Foundation
import Observation
import SSHMonCore
import SSHMonSSHMac
import SSHMonShared

/// App-owned registry. Selecting a settings row never tears down another host.
@MainActor
@Observable
final class AppModel {
    var servers: [ServerDefinition] = [] {
        didSet {
            guard bindingsReady else { return }
            for i in servers.indices {
                if let draft = pendingMaterial.removeValue(forKey: .server(servers[i].id)) {
                    servers[i].credentialFields = draft.persistedFields
                    servers[i].credentialRevision = draft.revision
                }
            }
            if let updated = servers.revisingCredentials(from: oldValue) {
                servers = updated
                // Import and peer discovery may create HostState before appending the record.
                for record in updated {
                    if let state = states[record.id], state.server.credentialRevision != record.credentialRevision {
                        state.server = record
                    }
                }
            }
            credentialBindingRegistry.syncSnapshot(servers: servers, jumps: jumpChannels)
        }
    }
    var jumpChannels: [SSHJumpChannel] = [] {
        didSet {
            guard bindingsReady else { return }
            for i in jumpChannels.indices {
                if let draft = pendingMaterial.removeValue(forKey: .jump(jumpChannels[i].id)) {
                    jumpChannels[i].credentialFields = draft.persistedFields
                    jumpChannels[i].credentialRevision = draft.revision
                }
            }
            if let updated = jumpChannels.revisingCredentials(from: oldValue) { jumpChannels = updated }
            SSHJumpChannelRegistry.shared.replaceAll(jumpChannels)
            credentialBindingRegistry.syncSnapshot(servers: servers, jumps: jumpChannels)
        }
    }
    var identities: [SSHIdentityProfile] = []
    var channelMessage = ""
    var selectedID: UUID?
    var settingsRoute: SettingsRoute = .connection
    var settingsResourceTarget: SettingsResourceTarget?
    var globalSettingsPage: GlobalSettingsPage = .panels
    var defaultPanelPreferences = PanelPreferences()
    @ObservationIgnored let panelPreferences: PanelPreferencesStore
    @ObservationIgnored let pendingPasswords = PendingPasswordStore()
    @ObservationIgnored private var bindingsReady = false
    // Generated keys can precede creation of the record in the editor/importer.
    @ObservationIgnored var pendingMaterial: [AirTTYMaterialOwner: SSHMaterialDraft] = [:]
    @ObservationIgnored let credentialBindingRegistry = AirTTYCredentialBindingRegistry()
    var restoreHostIDs: Set<UUID> = []
    var credentialMessage = ""
    var isUpdatingServers = false
    var stripVisible = false
    var stripOpacity: Double = 0.96
    var stripAppearance: PanelAppearance = .dark
    var appAppearance: PanelAppearance = .dark
    var globalHotKeyEnabled = true
    var backupMessage = ""
    var dockPreferences = MonitorDockPreferences()
    var detachedHostIDs: Set<UUID> = []
    var demoMaximum = false
    var pendingPeerNodeIDForNewServer: String?
    var statusRevision: Int = 0
    var panelPreferencesRevision: Int = 0
    var pendingPasswordsRevision: Int = 0
    var workspaceRevision: Int = 0
    let sshMaterialStorage: SSHMaterialStorage
    let isDemo: Bool
    let terminalAppearanceStore: TerminalAppearanceStore
    let terminalCheckpointStore: TerminalCheckpointStore
    let trustedIdentityProvider: MacTrustedIdentityProvider
    let workspaceLayoutStore: MacWorkspaceLayoutStore
    let coldRestoreCoordinator: MacTerminalColdRestoreCoordinator
    let terminalCloseConfirmation: MacTerminalCloseConfirmation
    @ObservationIgnored var coldRestoreTask: Task<Void, Never>?
    @ObservationIgnored let ephemeralAppearanceSuiteName: String?
    let airTTYBypassPreferences = AirTTYBypassPreferences()
    let connectionService: (any ConnectionService)?
    let services: MonitoringServices
    let meshController: MeshDaemonController
    let idleSleepController: IdleSleepAssertionController
    var states: [UUID: HostState] = [:]
    @ObservationIgnored var connections: [UUID: ConnectionController] = [:]
    let workbenchApp = WorkbenchAppState()
    var sessionCatalog = MacSessionCatalog()
    @ObservationIgnored var workbenchWindows: [WorkbenchWindowController] = []
    var workspaceWindows: [WorkspaceWindowController] = []
    var terminalSessions: [SSHTerminalSession] = []
    var sftpSessions: [SFTPSessionKey: SSHSFTPSession] = [:]
    var activeTerminalByHost: [UUID: UUID] = [:]
    let portForwards = AirTTYPortForwardStore()
    @ObservationIgnored var nextTerminalInstanceByHost: [UUID: Int] = [:]
    @ObservationIgnored private var lastMeshStatusSignature: String?
    @ObservationIgnored var strip: MultiHostStripController?
    @ObservationIgnored var lastObservedHostStatus: [UUID: String] = [:]
    @ObservationIgnored let defaults: UserDefaults
    @ObservationIgnored var openSettings: (() -> Void)?
    @ObservationIgnored var standardWindowsDidChange: ((_ activateIfRegular: Bool) -> Void)?
    @ObservationIgnored var appearanceDidChange: ((PanelAppearance) -> Void)?
    @ObservationIgnored var snapshotDidChange: ((UUID, LinuxMetricsSnapshot) -> Void)?
    var isShuttingDown = false
    @ObservationIgnored var stopBackgroundDaemonOnNextShutdown = false

    var hasOpenStandardWorkspaceWindows: Bool {
        _ = workspaceRevision
        return workspaceWindows.contains(where: \.isOpenInDock)
            || workbenchWindows.contains(where: \.isOpenInDock)
    }
    var primaryWorkspaceWindow: WorkspaceWindowController? {
        _ = workspaceRevision
        return workspaceWindows.last(where: \.isOpenInDock) ?? workspaceWindows.last
    }
    var workspaceTerminalOpenHostIDs: Set<UUID> {
        _ = workspaceRevision
        var ids = workspaceWindows.reduce(into: Set<UUID>()) { $0.formUnion($1.openTerminalHostIDs) }
        if workbenchWindows.contains(where: \.isOpenInDock) {
            for session in terminalSessions {
                ids.insert(session.server.id)
                for pane in session.splitContainer.panes {
                    ids.insert(pane.server.id)
                }
            }
        }
        return ids
    }
    var workspaceSFTPOpenHostIDs: Set<UUID> {
        _ = workspaceRevision
        var ids = workspaceWindows.reduce(into: Set<UUID>()) { $0.formUnion($1.openSFTPHostIDs) }
        for controller in workbenchWindows where controller.isOpenInDock {
            if let hostID = controller.state.presentedSFTPHostID {
                ids.insert(hostID)
            }
        }
        return ids
    }

    init(isDemo: Bool,
         sharedDirectory: URL? = nil,
         autoLaunchMeshDaemon: Bool = true,
         customDefaults: UserDefaults = .standard,
         customMeshController: MeshDaemonController? = nil,
         customIdleSleepController: IdleSleepAssertionController? = nil,
         initialServers: [ServerDefinition]? = nil,
         connectionService: (any ConnectionService)? = nil,
         terminalAppearanceStore: TerminalAppearanceStore? = nil,
         terminalCloseConfirmation: MacTerminalCloseConfirmation = MacTerminalCloseConfirmation(),
         terminalCheckpointStore: TerminalCheckpointStore? = nil,
         sshMaterialStorage: SSHMaterialStorage = .init()) {
        self.sshMaterialStorage = sshMaterialStorage
        self.isDemo = isDemo
        if let terminalAppearanceStore {
            self.terminalAppearanceStore = terminalAppearanceStore
            self.ephemeralAppearanceSuiteName = nil
        } else if isDemo {
            let ephemeral = SSHTerminalAppearance.makeEphemeralDemoStore()
            self.terminalAppearanceStore = ephemeral.store
            self.ephemeralAppearanceSuiteName = ephemeral.suiteName
        } else {
            self.terminalAppearanceStore = TerminalAppearanceStore(defaults: customDefaults)
            self.ephemeralAppearanceSuiteName = nil
        }
        self.connectionService = connectionService ?? (isDemo ? FakeConnectionService() : nil)
        self.defaults = customDefaults
        panelPreferences = PanelPreferencesStore(defaults: isDemo ? nil : customDefaults)
        defaultPanelPreferences = panelPreferences.defaultPreferences
        services = MonitoringServices(isDemo: isDemo, sharedDirectory: sharedDirectory)
        meshController = customMeshController ?? MeshDaemonController(
            isDemo: isDemo,
            autoLaunchDaemon: autoLaunchMeshDaemon,
            defaults: customDefaults
        )
        let checkpointDir = isDemo
            ? FileManager.default.temporaryDirectory.appendingPathComponent("airtty-demo-checkpoints-\(UUID().uuidString)", isDirectory: true)
            : meshController.stateDirectory.appendingPathComponent("checkpoints", isDirectory: true)
        let sharedCheckpointStore = terminalCheckpointStore ?? TerminalCheckpointStore(directory: checkpointDir)
        let identityProvider = MacTrustedIdentityProvider(checkpointStore: sharedCheckpointStore, isDemo: isDemo)
        let layoutStore = MacWorkspaceLayoutStore(
            directory: isDemo
                ? FileManager.default.temporaryDirectory.appendingPathComponent("airtty-demo-layouts-\(UUID().uuidString)", isDirectory: true)
                : meshController.stateDirectory
        )
        self.terminalCheckpointStore = sharedCheckpointStore
        self.trustedIdentityProvider = identityProvider
        self.workspaceLayoutStore = layoutStore
        self.terminalCloseConfirmation = terminalCloseConfirmation
        self.coldRestoreCoordinator = MacTerminalColdRestoreCoordinator(
            identityProvider: identityProvider,
            layoutStore: layoutStore,
            connectionService: self.connectionService
        )
        idleSleepController = customIdleSleepController ?? IdleSleepAssertionController(
            isEnabled: isDemo ? false : nil,
            defaults: customDefaults,
            persistPreference: !isDemo
        )
        if let initialServers {
            servers = initialServers
        } else if isDemo {
            servers = ["production-01", "production-02", "mysql-01", "cache-01", "worker-01", "staging"].enumerated().map {
                ServerDefinition(id: UUID(uuidString: String(format: "00000000-0000-0000-0000-%012d", $0.offset + 1)) ?? UUID(), name: $0.element, host: "demo.invalid")
            }
        } else if let data = defaults.data(forKey: "servers.v1"),
                  let saved = try? JSONDecoder().decode([ServerDefinition].self, from: data) {
            servers = saved
        }
        if !isDemo,
           let data = defaults.data(forKey: "ssh.jump-channels.v1"),
           let saved = try? JSONDecoder().decode([SSHJumpChannel].self, from: data) {
            jumpChannels = saved
        }
        if !isDemo,
           let data = defaults.data(forKey: "ssh.identities.v1"),
           let saved = try? JSONDecoder().decode([SSHIdentityProfile].self, from: data) {
            identities = saved
            SSHIdentityRegistry.shared.replaceAll(saved)
        }
        // Publish the first snapshot only after legacy revisions and profiles are loaded.
        if let updated = servers.revisingCredentials(from: []) {
            servers = updated
            if initialServers == nil { persist() }
        }
        if let updated = jumpChannels.revisingCredentials(from: []) {
            jumpChannels = updated
            persistJumpChannels()
        }
        SSHJumpChannelRegistry.shared.replaceAll(jumpChannels)
        bindingsReady = true
        credentialBindingRegistry.setMaterialRetention { [store = sshMaterialStorage.silent] fields in
            CredentialRevisionStore(store, fields: fields)
        }
        configureRecordRetirement()
        meshController.sshBindings = credentialBindingRegistry
        if meshController.status.sshAccountScope != AirTTYCredentialBindingRegistry.localAccountScope {
            credentialBindingRegistry.switchAccount(scope: meshController.status.sshAccountScope)
        }
        // After the identity profiles: a record's wire username can come from its profile.
        credentialBindingRegistry.syncSnapshot(servers: servers, jumps: jumpChannels)
        stripOpacity = defaults.object(forKey: "strip.opacity.v1") as? Double ?? 0.96
        let savedAppAppearance = defaults.string(forKey: "app.appearance.v1").flatMap(PanelAppearance.init(rawValue:))
            ?? defaults.string(forKey: "strip.appearance.v1").flatMap(PanelAppearance.init(rawValue:))
            ?? defaultPanelPreferences.appearance
        appAppearance = savedAppAppearance
        stripAppearance = savedAppAppearance
        if defaultPanelPreferences.appearance != savedAppAppearance {
            panelPreferences.updateDefaults { $0.appearance = savedAppAppearance }
            defaultPanelPreferences = panelPreferences.defaultPreferences
        }
        if !isDemo, defaults === UserDefaults.standard {
            AppAppearanceStore.shared.set(savedAppAppearance)
        }
        globalHotKeyEnabled = isDemo ? false : (defaults.object(forKey: "shortcut.toggle-workspace.enabled.v1") as? Bool ?? true)
        selectedID = servers.first?.id
        if !isDemo {
            let saved = defaults.stringArray(forKey: "monitoring.restore-hosts.v1") ?? []
            restoreHostIDs = Set(saved.compactMap(UUID.init(uuidString:))).intersection(Set(servers.map(\.id)))
        }
        let savedDock = isDemo ? nil : defaults.data(forKey: "dock.preferences.v1")
        dockPreferences = savedDock.flatMap { try? JSONDecoder().decode(MonitorDockPreferences.self, from: $0) } ?? MonitorDockPreferences()
        dockPreferences.sanitize()
        stripVisible = defaults.object(forKey: "strip.visible.v1") as? Bool ?? false
        if !isDemo {
            detachedHostIDs = Set((defaults.stringArray(forKey: "panel.detached.v2") ?? []).compactMap(UUID.init(uuidString:)))
                .intersection(Set(servers.map(\.id)))
            if let data = try? JSONEncoder().encode(dockPreferences) { defaults.set(data, forKey: "dock.preferences.v1") }
        }
        for server in servers { createSession(server, existing: true) }
        for server in servers { lastObservedHostStatus[server.id] = resolvedHostStatus(for: server.id) }
        services.alertDidChange = { [weak self] id, message in
            self?.states[id]?.alertMessage = message
            self?.notifyLowFrequencyStateChanged()
        }
        services.options.onSelectHostNotification = { [weak self] hostID in
            self?.handleHostNotificationSelection(hostID)
        }
        services.persistenceWarningDidChange = { [weak self] message in
            guard let self else { return }
            for state in states.values { state.persistenceWarning = message }
        }
        meshController.snapshotCollector = { [weak self] in
            self?.collectScalarHostSnapshots() ?? []
        }
        meshController.onWillLogoutAccount = { [weak self] in
            guard let self else { return }
            if let revoked = self.trustedIdentityProvider.revokeActiveAccount() {
                await self.revokeAccountCheckpointsAndSessions(login: revoked.login, accountID: revoked.accountID)
            }
        }
        observeMeshStatus()
        installMeshServerSyncHooksIfNeeded()
    }

    func applyRestoreAtLaunchPreference(hostID: UUID, enabled: Bool) {
        if enabled { restoreHostIDs.insert(hostID) } else { restoreHostIDs.remove(hostID) }
        guard !isDemo else { return }
        defaults.set(restoreHostIDs.map(\.uuidString).sorted(), forKey: "monitoring.restore-hosts.v1")
    }

    private func observeMeshStatus() {
        guard !isShuttingDown else { return }
        let status = meshController.status
        let transition = trustedIdentityProvider.sync(status: status)
        if let revokedLogin = transition.revokedLogin, let revokedAccountID = transition.revokedAccountID {
            // Synchronously revoke render access & clear UI state BEFORE any async hop (`P2-05C.plan.md` §2.2(4)).
            sealAndClearRevokedAccountSessionsSynchronously()
            Task { @MainActor [weak self] in
                await self?.purgeRevokedAccountStorage(login: revokedLogin, accountID: revokedAccountID)
            }
        }
        if let activatedLogin = transition.activatedLogin, let activatedAccountID = transition.activatedAccountID {
            observeLocalSessions()
            activateVerifiedAccount(accountID: activatedAccountID, login: activatedLogin)
        }
        refreshPeerAvailability()
        idleSleepController.updateActiveSessionCount(status.activePTYCount)
        let signature = "\(status.loggedIn):\(transition.currentAccountID ?? ""):\(status.peers.filter { $0.node.online }.count):\(status.peers.count):\(status.activePTYCount)"
        if let previous = lastMeshStatusSignature, previous != signature {
            notifyLowFrequencyStateChanged()
        }
        lastMeshStatusSignature = signature
        withObservationTracking {
            _ = meshController.status
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                self?.observeMeshStatus()
            }
        }
    }

    func notifyLowFrequencyStateChanged() {
        statusRevision &+= 1
    }

    func resolvedHostStatus(for hostID: UUID) -> String {
        let ws = services.cachedSnapshot(hostID: hostID)
        let state = states[hostID]
        if let ws {
            if ws.status == .disconnected, let state, !state.connecting, !state.isMonitoring,
               (!state.diagnostic.isEmpty || state.hostKeyChanged) {
                return "error"
            }
            return ws.status.rawValue
        }
        if state?.connecting == true { return "connecting" }
        if state?.isMonitoring == true { return "connected" }
        if let state, !state.diagnostic.isEmpty || state.hostKeyChanged { return "error" }
        return "disconnected"
    }

    func observeHostStatusTransition(for hostID: UUID) {
        let current = resolvedHostStatus(for: hostID)
        if lastObservedHostStatus[hostID] != current {
            lastObservedHostStatus[hostID] = current
            meshController.notifyServerStateChanged()
        }
    }

    func collectScalarHostSnapshots() -> [MeshScalarHostSnapshot] {
        let eligibleServers = servers.filter { !$0.isPeerSelfHost && !$0.usesPeerHostSSH }.prefix(128)
        return eligibleServers.map { server in
            let ws = services.cachedSnapshot(hostID: server.id)
            let state = states[server.id]
            let safeName: String
            if let wsName = ws?.name.trimmingCharacters(in: .whitespacesAndNewlines), !wsName.isEmpty {
                safeName = wsName
            } else {
                let rawName = server.name.trimmingCharacters(in: .whitespacesAndNewlines)
                safeName = rawName.isEmpty ? "服务器 \(server.id.uuidString.prefix(6))" : cleanLabel(rawName)
            }

            let resolvedStatus = resolvedHostStatus(for: server.id)
            if let ws {
                return MeshScalarHostSnapshot(
                    hostID: server.id.uuidString,
                    name: safeName,
                    status: resolvedStatus,
                    sampledDate: ws.sampledAt,
                    cpuPercent: ws.cpuPercent,
                    memoryPercent: ws.memoryPercent,
                    temperatureCelsius: ws.temperatureCelsius,
                    receiveBytesPerSecond: ws.receiveBytesPerSecond,
                    sendBytesPerSecond: ws.sendBytesPerSecond,
                    diskPercent: ws.diskPercent
                )
            }

            let live = state?.snapshot
            let liveSampledAt = live?.modules["cpu"]?.sampledAt ?? live?.modules["memory"]?.sampledAt
            let liveCPU = live?.modules["cpu"]?.availability == .available ? live?.cpu?.overallPercent : nil
            let liveMem = live?.modules["memory"]?.availability == .available ? live?.memory?.usedPercent : nil
            let liveNet = live?.modules["network"]?.availability == .available ? state?.selectedNetwork : nil
            let liveTemp = live?.modules["temperatures"]?.availability == .available ? state?.selectedTemperature?.celsius : nil
            let liveDisk = live?.modules["volumes"]?.availability == .available ? state?.selectedVolume?.capacityPercent : nil

            return MeshScalarHostSnapshot(
                hostID: server.id.uuidString,
                name: safeName,
                status: resolvedStatus,
                sampledDate: liveSampledAt,
                cpuPercent: liveCPU,
                memoryPercent: liveMem,
                temperatureCelsius: liveTemp,
                receiveBytesPerSecond: liveNet?.receiveBytesPerSecond,
                sendBytesPerSecond: liveNet?.transmitBytesPerSecond,
                diskPercent: liveDisk
            )
        }
    }

    func createSession(_ server: ServerDefinition, existing: Bool = false) {
        panelPreferences.register(hostID: server.id, existing: existing)
        let state = HostState(server: server, isDemo: isDemo)
        if isDemo, server.name == "staging" { state.alertMessage = "演示异常 · 用于预览筛选效果" }
        var initialPreferences = panelPreferences.preferences(hostID: server.id)
        initialPreferences.clickThrough = false
        state.preferences = initialPreferences
        state.preferencesDidChange = { [weak self] value in
            guard let self else { return }
            self.panelPreferences.setOverride(value, hostID: server.id)
            self.panelPreferencesRevision &+= 1
        }
        state.persistenceWarning = services.persistenceWarning
        let connection = ConnectionController(
            model: state,
            service: connectionService,
            portForwards: portForwards,
            credentialBindingRegistry: credentialBindingRegistry,
            credentialStore: sshMaterialStorage.silent
        )
        states[server.id] = state
        connections[server.id] = connection
        state.availableServers = { [weak self] in self?.servers ?? [] }
        state.jumpHostProvider = { [weak self, weak state] in
            guard let state else { return nil }
            return self?.jumpChannel(for: state.server)
        }
        state.showHost = { [weak self] in self?.showPanel(for: $0) }
        state.showSettings = { [weak self] in self?.showPanelSettings(for: server.id); self?.openSettings?() }
        state.openTerminal = { [weak self] in self?.openTerminal(for: server.id) }
        state.openSFTP = { [weak self] in self?.openSFTP(for: server.id) }
        state.runInTerminal = { [weak self] command, execute in
            self?.runTerminalCommand(for: server.id, command: command, execute: execute)
        }
        state.applyPanelPreferences = { [weak self] in
            self?.strip?.refreshPreview(for: server.id)
        }
        state.resetPosition = { [weak self] in self?.showPanel(for: server.id) }
        state.hidePanel = { [weak self] in self?.hidePanel(for: server.id) }
        state.connectSelected = { [weak self] in self?.start(server.id) }
        state.cancelConnection = { [weak self] in self?.stop(server.id) }
        state.snapshotDidChange = { [weak self, weak state] id, value in
            guard let self, let state else { return }
            services.ingest(state: state, snapshot: value)
            observeHostStatusTransition(for: id)
            snapshotDidChange?(id, value)
        }
        state.connectionStateDidChange = { [weak self] id in
            guard let self else { return }
            services.disconnected(hostID: id)
            observeHostStatusTransition(for: id)
        }
        state.connectionAttemptDidBegin = { [weak self, weak state] in
            guard let self, let state else { return }
            services.connecting(hostID: server.id, name: state.server.name)
            observeHostStatusTransition(for: server.id)
        }
        state.requestHistory = { [weak self] period in
            try await self?.services.history(hostID: server.id, period: period) ?? []
        }
        // Relay only connection/alert/preference transitions to AppModel; per-second
        // metric snapshots are observed directly via @Observable HostTelemetry.
        state.connectionState.onLowFrequencyChange = { [weak self] in
            self?.notifyLowFrequencyStateChanged()
        }
    }

    deinit {
        SSHTerminalAppearance.discardEphemeralDemoStore(suiteName: ephemeralAppearanceSuiteName)
    }
}
