import AppKit
import Combine
import Foundation
import SSHMonCore
import SSHMonShared

enum SettingsRoute: Hashable { case connection, hostPanel, global, channels, mesh }

/// App-owned registry. Selecting a settings row never tears down another host.
@MainActor
final class AppModel: ObservableObject {
    @Published private(set) var servers: [ServerDefinition] = []
    @Published private(set) var jumpChannels: [SSHJumpChannel] = []
    @Published var channelMessage = ""
    @Published private(set) var selectedID: UUID?
    @Published var settingsRoute: SettingsRoute = .connection
    @Published var globalSettingsPage: GlobalSettingsPage = .panels
    @Published private(set) var defaultPanelPreferences = PanelPreferences()
    private let panelPreferences: PanelPreferencesStore
    private let pendingPasswords = PendingPasswordStore()
    @Published private(set) var restoreHostIDs: Set<UUID> = []
    @Published var credentialMessage = ""
    @Published private(set) var isUpdatingServers = false
    @Published var stripVisible = true
    @Published var stripOpacity: Double = 0.96
    @Published var stripAppearance: PanelAppearance = .dark
    @Published private(set) var appAppearance: PanelAppearance = .dark
    @Published private(set) var globalHotKeyEnabled = true
    @Published var backupMessage = ""
    @Published private(set) var dockPreferences = MonitorDockPreferences()
    @Published private(set) var detachedHostIDs: Set<UUID> = []
    @Published private(set) var demoMaximum = false
    @Published var pendingPeerNodeIDForNewServer: String?
    let isDemo: Bool
    let services: MonitoringServices
    let meshController: MeshDaemonController
    let watchBridge = WatchBridgeServer()
    let presenter = AuthenticationPresenter()
    private(set) var states: [UUID: HostState] = [:]
    private var connections: [UUID: ConnectionController] = [:]
    private var panels: [UUID: FloatingPanelController] = [:]
    private var terminalSessions: [SSHTerminalSession] = []
    private var sftpSessions: [UUID: SSHSFTPSession] = [:]
    private var activeTerminalByHost: [UUID: UUID] = [:]
    private var nextTerminalInstanceByHost: [UUID: Int] = [:]
    private var observations: [UUID: AnyCancellable] = [:]
    private var meshObservation: AnyCancellable?
    private var strip: MultiHostStripController?
    private var lastObservedHostStatus: [UUID: String] = [:]
    private let defaults: UserDefaults
    var openSettings: (() -> Void)?
    var appearanceDidChange: ((PanelAppearance) -> Void)?
    var snapshotDidChange: ((UUID, LinuxMetricsSnapshot) -> Void)?

    init(isDemo: Bool,
         sharedDirectory: URL? = nil,
         autoLaunchMeshDaemon: Bool = true,
         customDefaults: UserDefaults = .standard,
         customMeshController: MeshDaemonController? = nil,
         initialServers: [ServerDefinition]? = nil) {
        self.isDemo = isDemo
        self.defaults = customDefaults
        panelPreferences = PanelPreferencesStore(defaults: isDemo ? nil : customDefaults)
        defaultPanelPreferences = panelPreferences.defaultPreferences
        services = MonitoringServices(isDemo: isDemo, sharedDirectory: sharedDirectory)
        meshController = customMeshController ?? MeshDaemonController(
            isDemo: isDemo,
            autoLaunchDaemon: autoLaunchMeshDaemon,
            defaults: customDefaults
        )
        if let initialServers {
            servers = initialServers
        } else if isDemo {
            servers = ["production-01", "production-02", "mysql-01", "cache-01", "worker-01", "staging"].enumerated().map {
                ServerDefinition(id: UUID(uuidString: String(format: "00000000-0000-0000-0000-%012d", $0.offset + 1))!, name: $0.element, host: "demo.invalid")
            }
        } else if let data = defaults.data(forKey: "servers.v1"), let saved = try? JSONDecoder().decode([ServerDefinition].self, from: data) { servers = saved }
        if !isDemo, let data = defaults.data(forKey: "ssh.jump-channels.v1"),
           let saved = try? JSONDecoder().decode([SSHJumpChannel].self, from: data) { jumpChannels = saved }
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
        if !isDemo {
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
        stripVisible = isDemo || savedDock == nil || (defaults.object(forKey: "strip.visible.v1") as? Bool ?? true)
        if !isDemo {
            detachedHostIDs = Set((defaults.stringArray(forKey: "panel.detached.v2") ?? []).compactMap(UUID.init(uuidString:)))
                .intersection(Set(servers.map(\.id)))
            if let data = try? JSONEncoder().encode(dockPreferences) { defaults.set(data, forKey: "dock.preferences.v1") }
        }
        for server in servers { createSession(server, existing: true) }
        for server in servers { lastObservedHostStatus[server.id] = resolvedHostStatus(for: server.id) }
        services.alertDidChange = { [weak self] id, message in self?.states[id]?.alertMessage = message }
        services.persistenceWarningDidChange = { [weak self] message in
            guard let self else { return }
            for state in states.values { state.persistenceWarning = message }
        }
        watchBridge.catalog = { [weak self] in
            guard let self else { return WatchCatalog(hosts: []) }
            return WatchCatalog(hosts: Array(self.servers.prefix(128)).map { server in
                self.services.watchSnapshot(hostID: server.id) ?? HostSnapshot(hostID: server.id,
                    name: server.name, status: .disconnected, sampledAt: nil)
            })
        }
        meshObservation = meshController.$status
            .map { "\($0.loggedIn):\($0.peers.filter { $0.node.online }.count):\($0.peers.count)" }
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] _ in
                MainActor.assumeIsolated { self?.objectWillChange.send() }
            }
        meshController.snapshotCollector = { [weak self] in
            self?.collectScalarHostSnapshots() ?? []
        }
    }

    private func resolvedHostStatus(for hostID: UUID) -> String {
        let ws = services.watchSnapshot(hostID: hostID)
        let state = states[hostID]
        if let ws {
            if ws.status == .disconnected, let state, !state.connecting, !state.isMonitoring,
               (!state.diagnostic.isEmpty || state.hostKeyChanged) {
                return "error"
            }
            return ws.status.rawValue
        }
        if state?.connecting == true {
            return "connecting"
        }
        if state?.isMonitoring == true {
            return "connected"
        }
        if let state, !state.diagnostic.isEmpty || state.hostKeyChanged {
            return "error"
        }
        return "disconnected"
    }

    private func observeHostStatusTransition(for hostID: UUID) {
        let current = resolvedHostStatus(for: hostID)
        if lastObservedHostStatus[hostID] != current {
            lastObservedHostStatus[hostID] = current
            meshController.notifyServerStateChanged()
        }
    }

    func collectScalarHostSnapshots() -> [MeshScalarHostSnapshot] {
        let eligibleServers = servers.filter { !$0.isPeerSelfHost }.prefix(128)
        return eligibleServers.map { server in
            let ws = services.watchSnapshot(hostID: server.id)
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

    func setDemoMaximum(_ value: Bool) {
        guard isDemo else { return }
        demoMaximum = value
        for state in states.values { state.demoMaximum = value }
    }

    var selectedServer: ServerDefinition? { servers.first { $0.id == selectedID } }
    var selectedState: HostState? { selectedID.flatMap { states[$0] } }
    var hasPendingPassword: Bool { selectedID.map { pendingPasswords.contains($0) } ?? false }
    var preferences: PanelPreferences { selectedState?.preferences ?? defaultPanelPreferences }
    var connecting: Bool { selectedState?.connecting ?? false }
    var isMonitoring: Bool { selectedState?.isMonitoring ?? false }
    var isShuttingDown = false
    var isManagingCredentials: Bool { isUpdatingServers || (selectedState?.isManagingCredentials ?? false) }
    var hostKeyChanged: Bool { selectedState?.hostKeyChanged ?? false }
    var diagnostic: String { selectedState?.diagnostic ?? "" }
    var lastChecked: Date? { selectedState?.lastChecked }
    var connectionMessage: String { selectedState?.connectionMessage ?? "尚未连接" }
    var useSavedCredentials: Bool {
        get { selectedState?.useSavedCredentials ?? true }
        set { selectedState?.useSavedCredentials = newValue }
    }
    var connectSelected: (() -> Void)? { { [weak self] in self?.startSelected() } }
    var resetPosition: (() -> Void)? { { [weak self] in
        guard let self, let id = selectedID else { return }
        panels[id]?.resetPosition(show: false); showPanel(for: id)
    } }
    var forgetCredentials: ((ServerDefinition) -> Void)? { { [weak self] in self?.forget(for: $0) } }

    private func createSession(_ server: ServerDefinition, existing: Bool = false) {
        panelPreferences.register(hostID: server.id, existing: existing)
        let state = HostState(server: server, isDemo: isDemo)
        if isDemo, server.name == "staging" { state.alertMessage = "演示异常 · 用于预览筛选效果" }
        var initialPreferences = panelPreferences.preferences(hostID: server.id)
        initialPreferences.clickThrough = false
        state.preferences = initialPreferences
        state.preferencesDidChange = { [weak self] value in self?.panelPreferences.setOverride(value, hostID: server.id) }
        state.persistenceWarning = services.persistenceWarning
        let connection = ConnectionController(model: state, presenter: presenter)
        let panel = FloatingPanelController(model: state)
        panel.hostStateProvider = { [weak self] hostID in self?.states[hostID] }
        panel.availableServersProvider = { [weak self] in self?.orderedDockServers ?? [] }
        panel.createAdditionalTabProvider = { [weak self] hostID in self?.createAdditionalTerminalSession(for: hostID) }
        panel.openServerTabProvider = { [weak self] hostID in self?.terminalSession(for: hostID) }
        panel.sftpSessionProvider = { [weak self] hostID in self?.sftpSession(for: hostID) }
        panel.activateTabProvider = { [weak self] tabID in self?.setActiveTerminalTab(tabID) }
        panel.removeUnusedTabProvider = { [weak self] tabID in self?.removeIdleDuplicateSessionIfUnused(tabID) }
        panel.onTerminalCollapsed = { [weak self] in
            self?.strip?.collapseTerminal(for: server.id)
        }
        panel.onSFTPCollapsed = { [weak self] in
            self?.strip?.collapseSFTP(for: server.id)
        }
        if !isDemo, defaults.string(forKey: "panel.frame.\(server.id).v1") == nil, let screen = NSScreen.main?.visibleFrame {
            let offset = CGFloat(states.count % 5) * 24
            var frame = panel.panel.frame
            frame.origin = CGPoint(x: screen.maxX - frame.width - 22 - offset, y: screen.maxY - frame.height - 20 - offset)
            panel.panel.setFrame(PanelLayout.clampedFrame(frame, visibleFrames: NSScreen.screens.map(\.visibleFrame)), display: false)
        }
        states[server.id] = state; connections[server.id] = connection; panels[server.id] = panel
        state.availableServers = { [weak self] in self?.servers ?? [] }
        state.jumpHostProvider = { [weak self, weak state] in
            guard let state else { return nil }
            return self?.jumpChannel(for: state.server)
        }
        state.netdURLProvider = { SSHAppSupport.netdURL() }
        state.meshControlSocketProvider = { [weak self] in self?.meshController.controlSocketPath }
        state.ensureMeshDaemonReady = { [weak self] in
            await self?.meshController.ensureDaemonRunningIfNeeded(silent: true) ?? false
        }
        state.showHost = { [weak self] in self?.showPanel(for: $0) }
        state.showSettings = { [weak self] in self?.showPanelSettings(for: server.id); self?.openSettings?() }
        state.openTerminal = { [weak self] in self?.openTerminal(for: server.id) }
        state.openSFTP = { [weak self] in self?.openSFTP(for: server.id) }
        state.runInTerminal = { [weak self] command, execute in
            self?.runTerminalCommand(for: server.id, command: command, execute: execute)
        }
        state.applyPanelPreferences = { [weak self, weak panel] in
            panel?.applyPreferences(); self?.strip?.refreshPreview(for: server.id)
        }
        state.resetPosition = { [weak self] in self?.panels[server.id]?.resetPosition(show: false); self?.showPanel(for: server.id) }
        state.hidePanel = { [weak self] in self?.hidePanel(for: server.id) }
        state.resetHostTrust = { [weak self] in
            guard let self, let current = self.states[server.id]?.server else { return }
            self.resetHostTrust(for: current)
        }
        state.connectSelected = { [weak self] in self?.start(server.id) }
        state.cancelConnection = { [weak connection] in connection?.disconnect() }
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
        state.requestHistory = { [weak self] period in try await self?.services.history(hostID: server.id, period: period) ?? [] }
        // Relay only connection/alert/preference transitions to AppModel; per-second
        // metric snapshots are observed directly by each visible HostState view.
        let statusRelay = Publishers.MergeMany(
            state.$connecting.removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
            state.$isMonitoring.removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
            state.$connectionMessage.removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
            state.$diagnostic.removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
            state.$credentialMessage.removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
            state.$alertMessage.removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
            state.$persistenceWarning.removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
            state.$isManagingCredentials.removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
            state.$hostKeyChanged.removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
            state.$useSavedCredentials.removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
            state.$preferences.removeDuplicates().map { _ in () }.eraseToAnyPublisher()
        ).dropFirst(11)
        observations[server.id] = statusRelay.sink { [weak self] _ in
            MainActor.assumeIsolated { self?.objectWillChange.send() }
        }
    }

    func showInitialPanels() {
        for id in detachedHostIDs { panels[id]?.show() }
        if servers.isEmpty { openSettings?() }
        if stripVisible { showStrip() }
        refreshDetailVisibility()
        if !isDemo {
            GlobalHotKeyCenter.shared.onTrigger = { [weak self] in self?.toggleWorkspaceVisibility() }
            GlobalHotKeyCenter.shared.setEnabled(globalHotKeyEnabled)
            meshController.bootstrapIfAvailable()
            for id in restoreHostIDs { start(id, automatic: true) }
        }
    }
    func refreshDetailVisibility() {
        let previewID = strip?.session.previewID
        for id in servers.map(\.id) {
            let visible = (previewID == id) || (panels[id]?.panel.isVisible == true)
            connections[id]?.setDetailActive(visible)
        }
    }
    func setGlobalHotKeyEnabled(_ enabled: Bool) {
        guard !isDemo else { return }
        globalHotKeyEnabled = enabled
        defaults.set(enabled, forKey: "shortcut.toggle-workspace.enabled.v1")
        GlobalHotKeyCenter.shared.onTrigger = { [weak self] in self?.toggleWorkspaceVisibility() }
        GlobalHotKeyCenter.shared.setEnabled(enabled)
    }
    func toggleWorkspaceVisibility() {
        let anyDetachedVisible = detachedHostIDs.contains { panels[$0]?.panel.isVisible == true }
        if stripVisible || anyDetachedVisible {
            if stripVisible {
                stripVisible = false
                if !isDemo { defaults.set(false, forKey: "strip.visible.v1") }
                strip?.hide()
            }
            for id in detachedHostIDs { panels[id]?.hide() }
            refreshDetailVisibility()
        } else {
            showDock()
            for id in detachedHostIDs { panels[id]?.show() }
            refreshDetailVisibility()
        }
    }
    func selectServer(_ id: UUID?) {
        pendingPeerNodeIDForNewServer = nil
        selectedID = id
        settingsRoute = .connection
    }

    func addOrSelectPeerSelfServer(_ node: MeshNodeInfo) {
        if let existing = servers.first(where: { $0.peerNodeID == node.id && $0.isPeerSelfHost }) {
            selectedID = existing.id
            showDock(focus: existing.id)
            if states[existing.id]?.isMonitoring != true && states[existing.id]?.connecting != true {
                start(existing.id)
            }
            return
        }
        let server = ServerDefinition(
            name: node.displayName,
            host: "peer.local",
            port: 22,
            username: "",
            authentication: .agent,
            usesSSHConfig: false,
            peerNodeID: node.id,
            isPeerSelfHost: true
        )
        save(server: server, connect: true)
    }

    func beginAddingServerViaPeer(_ peerNodeID: String) {
        pendingPeerNodeIDForNewServer = peerNodeID
        selectedID = nil
        settingsRoute = .connection
    }

    func handleMeshShareLink(_ share: MeshParsedShareLink) {
        settingsRoute = .mesh
        meshController.receiveShareLink(share)
    }
    func showGlobalSettings(page: GlobalSettingsPage? = nil) {
        if let page { globalSettingsPage = page }
        settingsRoute = .global
    }
    func showPanelSettings(for id: UUID) {
        guard states[id] != nil else { return }
        selectedID = id; settingsRoute = .hostPanel
    }
    var selectedPanelUsesDefaults: Bool { selectedID.map { panelPreferences.usesDefaults(hostID: $0) } ?? true }
    func setSelectedPanelUsesDefaults(_ enabled: Bool) {
        guard let id = selectedID, let state = states[id] else { return }
        if enabled {
            panelPreferences.useDefaults(hostID: id)
            state.applyPreferences(panelPreferences.preferences(hostID: id))
        } else { panelPreferences.setOverride(state.preferences, hostID: id) }
        objectWillChange.send()
    }
    func updateDefaultPanelPreferences(_ update: (inout PanelPreferences) -> Void) {
        let previousAppearance = defaultPanelPreferences.appearance
        panelPreferences.updateDefaults(update)
        defaultPanelPreferences = panelPreferences.defaultPreferences
        for (id, state) in states where panelPreferences.usesDefaults(hostID: id) {
            state.applyPreferences(panelPreferences.preferences(hostID: id))
        }
        if defaultPanelPreferences.appearance != previousAppearance {
            updateAppAppearance(defaultPanelPreferences.appearance)
        }
    }
    func showPanel(for id: UUID) {
        guard let panel = panels[id] else { return }
        detachedHostIDs.insert(id)
        panel.show()
        panel.panel.makeKeyAndOrderFront(nil)
        persistDetachedPanels()
        refreshDetailVisibility()
    }
    func hidePanel(for id: UUID) {
        panels[id]?.hide(); detachedHostIDs.remove(id); persistDetachedPanels()
        refreshDetailVisibility()
    }
    func sessions(for id: UUID) -> [SSHTerminalSession] {
        terminalSessions.filter { $0.server.id == id }
    }
    func session(byTabID tabID: UUID) -> SSHTerminalSession? {
        terminalSessions.first { $0.id == tabID }
    }
    func setActiveTerminalTab(_ tabID: UUID) {
        guard let session = session(byTabID: tabID) else { return }
        let hostID = session.server.id
        let changed = (activeTerminalByHost[hostID] != tabID)
        activeTerminalByHost[hostID] = tabID
        if changed, let sftp = sftpSessions[hostID], sftp.isLiveFollowingActive {
            sftp.followTerminalPath(silentIfUnavailable: true)
        }
    }
    func removeIdleDuplicateSessionIfUnused(_ tabID: UUID) {
        guard let idx = terminalSessions.firstIndex(where: { $0.id == tabID }) else { return }
        let target = terminalSessions[idx]
        target.stop()
        terminalSessions.remove(at: idx)
        if activeTerminalByHost[target.server.id] == tabID {
            activeTerminalByHost[target.server.id] = sessions(for: target.server.id).last?.id
        }
    }
    func openTabInCurrentDirectory(from sourceTabID: UUID) {
        guard let source = session(byTabID: sourceTabID) else { return }
        if let ownerPanel = panels.values.first(where: { $0.hasOpenTab(sourceTabID) }) {
            ownerPanel.openTabInCurrentDirectory(from: sourceTabID)
            return
        }
        if let strip {
            strip.session.openTabInCurrentDirectory(from: sourceTabID)
            return
        }
        panels[source.server.id]?.openTabInCurrentDirectory(from: sourceTabID)
    }
    private func makeTerminalSession(for id: UUID) -> SSHTerminalSession? {
        guard !isShuttingDown, let state = states[id] else { return nil }
        let instance = (nextTerminalInstanceByHost[id] ?? 0) + 1
        nextTerminalInstanceByHost[id] = instance
        let session = SSHTerminalSession(
            instanceNumber: instance,
            server: state.server,
            isDemo: isDemo,
            presenter: presenter,
            jumpHost: jumpChannel(for: state.server),
            useSavedCredentials: { [weak state] in state?.useSavedCredentials ?? true },
            netdURLProvider: { SSHAppSupport.netdURL() },
            meshControlSocketProvider: { [weak self] in self?.meshController.controlSocketPath },
            ensureMeshDaemonReady: { [weak self] in
                await self?.meshController.ensureDaemonRunningIfNeeded(silent: true) ?? false
            }
        )
        session.onOpenTabInCurrentDirectory = { [weak self, weak session] in
            guard let self, let session else { return }
            self.openTabInCurrentDirectory(from: session.id)
        }
        session.didConnect = { [weak self] in
            guard let self else { return }
            self.start(id, automatic: true, reveal: false)
            if let sftp = self.sftpSessions[id], sftp.isLiveFollowingActive {
                sftp.followTerminalPath(silentIfUnavailable: true)
            }
        }
        session.shouldLiveSyncDirectory = { [weak self, weak session] in
            guard let self, let session else { return false }
            return self.existingTerminalSession(for: id)?.id == session.id
                && self.sftpSessions[id]?.isLiveFollowingActive == true
        }
        session.onRemoteDirectoryChanged = { [weak self, weak session] dir in
            guard let self, let session, self.existingTerminalSession(for: id)?.id == session.id else { return }
            self.sftpSessions[id]?.handleTerminalDirectoryChanged(dir, verified: true)
        }
        session.onHeuristicDirectoryChanged = { [weak self, weak session] dir in
            guard let self, let session, self.existingTerminalSession(for: id)?.id == session.id else { return }
            self.sftpSessions[id]?.handleTerminalDirectoryChanged(dir, verified: false)
        }
        if let lastSameHostIndex = terminalSessions.lastIndex(where: { $0.server.id == id }) {
            terminalSessions.insert(session, at: lastSameHostIndex + 1)
        } else {
            terminalSessions.append(session)
        }
        activeTerminalByHost[id] = session.id
        return session
    }
    func terminalSession(for id: UUID) -> SSHTerminalSession? {
        if let existing = existingTerminalSession(for: id) { return existing }
        return makeTerminalSession(for: id)
    }
    @discardableResult
    func createAdditionalTerminalSession(for id: UUID) -> SSHTerminalSession? {
        makeTerminalSession(for: id)
    }
    func existingTerminalSession(for id: UUID) -> SSHTerminalSession? {
        if let activeID = activeTerminalByHost[id],
           let match = terminalSessions.first(where: { $0.id == activeID && $0.server.id == id }) {
            return match
        }
        return terminalSessions.first { $0.server.id == id }
    }
    func prepareSharedTerminal(for id: UUID) -> SSHTerminalSession? {
        panels[id]?.collapseTerminal()
        return terminalSession(for: id)
    }

    func existingSFTPSession(for id: UUID) -> SSHSFTPSession? {
        sftpSessions[id]
    }

    func sftpSession(for id: UUID) -> SSHSFTPSession? {
        if let existing = sftpSessions[id] { return existing }
        guard !isShuttingDown, let state = states[id] else { return nil }
        let created = SSHSFTPSession(
            server: state.server,
            isDemo: isDemo,
            presenter: presenter,
            jumpHost: jumpChannel(for: state.server),
            useSavedCredentials: { [weak state] in state?.useSavedCredentials ?? true },
            netdURLProvider: { SSHAppSupport.netdURL() },
            meshControlSocketProvider: { [weak self] in self?.meshController.controlSocketPath },
            ensureMeshDaemonReady: { [weak self] in
                await self?.meshController.ensureDaemonRunningIfNeeded(silent: true) ?? false
            },
            restartMeshDaemon: { [weak self] in
                await self?.meshController.restartDaemonForBridgeUpgrade() ?? false
            }
        )
        created.didConnect = { [weak self] in self?.start(id, automatic: true, reveal: false) }
        created.activeTerminalProvider = { [weak self] in
            self?.existingTerminalSession(for: id)
        }
        created.openTerminalAction = { [weak self] in
            self?.openTerminal(for: id, toggle: false)
        }
        sftpSessions[id] = created
        return created
    }

    func prepareSharedSFTP(for id: UUID) -> SSHSFTPSession? {
        panels[id]?.collapseSFTP()
        return sftpSession(for: id)
    }

    func openSFTP(for id: UUID, toggle: Bool = true) {
        guard !isUpdatingServers, let session = sftpSession(for: id), let panel = panels[id] else { return }
        strip?.handoffTerminalPreview(for: id)
        detachedHostIDs.insert(id)
        if panel.sftpSession != nil && (!toggle || !panel.panel.isVisible) {
            panel.presentSFTP(session, animated: false)
        } else {
            panel.toggleSFTP(session)
        }
        persistDetachedPanels()
        refreshDetailVisibility()
    }

    func detachWorkspace(for id: UUID, expandTerminal: Bool, expandSFTP: Bool) {
        guard !isUpdatingServers, let panel = panels[id] else { return }
        strip?.handoffTerminalPreview(for: id)
        detachedHostIDs.insert(id)
        if expandTerminal, let termSession = terminalSession(for: id) {
            let hostTabs = sessions(for: id)
            panel.syncTabs(hostTabs, active: termSession)
        }
        if expandSFTP, let fileSession = sftpSession(for: id) {
            panel.presentSFTP(fileSession, animated: false)
        } else {
            panel.show()
            panel.panel.makeKeyAndOrderFront(nil)
        }
        if expandTerminal, let termSession = panel.terminalSession {
            termSession.activate(in: panel.panel, focus: true)
        }
        persistDetachedPanels()
        refreshDetailVisibility()
    }

    func openTerminal(for id: UUID, toggle: Bool = true) {
        guard !isUpdatingServers, let session = terminalSession(for: id), let panel = panels[id] else { return }
        let hostTabs = sessions(for: id)
        strip?.handoffTerminalPreview(for: id)
        detachedHostIDs.insert(id)
        if panel.terminalSession != nil && (!toggle || !panel.panel.isVisible) {
            panel.syncTabs(hostTabs, active: session)
            panel.show()
            panel.panel.makeKeyAndOrderFront(nil)
            session.activate(in: panel.panel, focus: true)
        } else {
            panel.toggleTerminal(session, initialTabs: hostTabs)
        }
        persistDetachedPanels()
        refreshDetailVisibility()
    }

    func runTerminalCommand(for id: UUID, command: String, execute: Bool = true) {
        guard !isUpdatingServers else { return }
        if !detachedHostIDs.contains(id),
           let strip,
           strip.preview.isVisible,
           strip.session.previewID == id {
            if !strip.session.terminalExpanded {
                strip.openTerminal(for: id)
            }
            (existingTerminalSession(for: id) ?? terminalSession(for: id))?
                .sendShellCommand(command, execute: execute)
            return
        }
        openTerminal(for: id, toggle: false)
        existingTerminalSession(for: id)?.sendShellCommand(command, execute: execute)
    }
    private func discardTerminal(for id: UUID) {
        panels[id]?.collapseTerminal()
        panels[id]?.collapseSFTP()
        strip?.collapseTerminal(for: id)
        strip?.collapseSFTP(for: id)
        let matching = terminalSessions.filter { $0.server.id == id }
        terminalSessions.removeAll { $0.server.id == id }
        activeTerminalByHost.removeValue(forKey: id)
        nextTerminalInstanceByHost.removeValue(forKey: id)
        for session in matching { session.stop() }
        if let sftp = sftpSessions.removeValue(forKey: id) {
            sftp.stop()
        }
    }
    func showTerminalPreview() {
        guard isDemo, let id = selectedID else { return }
        showStrip()
        strip?.openTerminal(for: id)
    }
    private func persistDetachedPanels() {
        if !isDemo { defaults.set(detachedHostIDs.map(\.uuidString).sorted(), forKey: "panel.detached.v2") }
    }
    var orderedDockServers: [ServerDefinition] {
        let indexed = Dictionary(servers.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return dockPreferences.orderedIDs(servers.map(\.id)).compactMap { indexed[$0] }
    }
    func updateDockPreferences(_ update: (inout MonitorDockPreferences) -> Void) {
        var value = dockPreferences; update(&value); value.sanitize()
        guard value != dockPreferences else { return }
        dockPreferences = value
        if !isDemo, let data = try? JSONEncoder().encode(value) { defaults.set(data, forKey: "dock.preferences.v1") }
    }
    func showDock(focus id: UUID? = nil) {
        if let id { updateDockPreferences { $0.selectedHostID = id } }
        stripVisible = true
        if !isDemo { defaults.set(true, forKey: "strip.visible.v1") }
        showStrip()
    }
    func collectPanels() {
        strip?.closePreview()
        for panel in panels.values { panel.hide() }
        detachedHostIDs.removeAll(); persistDetachedPanels(); showDock()
        refreshDetailVisibility()
    }
    func moveDockServer(_ id: UUID, by offset: Int) {
        var ids = orderedDockServers.map(\.id)
        guard let index = ids.firstIndex(of: id), ids.indices.contains(index + offset) else { return }
        guard dockPreferences.favorites.contains(id) == dockPreferences.favorites.contains(ids[index + offset]) else { return }
        ids.swapAt(index, index + offset)
        updateDockPreferences { $0.order = ids }
    }

    func reorderDockServer(fromID: UUID, toID: UUID) {
        guard fromID != toID else { return }
        var ids = orderedDockServers.map(\.id)
        guard let fromIdx = ids.firstIndex(of: fromID),
              let toIdx = ids.firstIndex(of: toID),
              dockPreferences.favorites.contains(fromID) == dockPreferences.favorites.contains(toID) else { return }
        let moved = ids.remove(at: fromIdx)
        ids.insert(moved, at: toIdx)
        updateDockPreferences { $0.order = ids }
    }
    func startSelected() { if let id = selectedID { start(id) } }
    func start(_ id: UUID, automatic: Bool = false, password: PasswordSubmission? = nil, reveal: Bool = true) {
        guard !isUpdatingServers, !isShuttingDown, !isDemo, let state = states[id],
              !state.connecting, !state.isMonitoring, !state.isShuttingDown else { return }
        if let password { pendingPasswords.set(password, for: id) }
        let submission = automatic ? nil : pendingPasswords.take(for: id)
        connections[id]?.connect(automatic: automatic, password: submission)
        if !automatic && reveal { showDock(focus: id) }
        objectWillChange.send()
    }
    func setRestoreAtLaunch(hostID: UUID, enabled: Bool) {
        guard !isDemo, states[hostID] != nil else { return }
        if enabled { restoreHostIDs.insert(hostID) } else { restoreHostIDs.remove(hostID) }
        defaults.set(restoreHostIDs.map(\.uuidString).sorted(), forKey: "monitoring.restore-hosts.v1")
    }
    func stop(_ id: UUID) { connections[id]?.disconnect() }
    func disconnect() { if let id = selectedID { stop(id) } }
    func updatePreferences(_ update: (inout PanelPreferences) -> Void) {
        let previousAppearance = selectedState?.preferences.appearance
        selectedState?.updatePreferences(update)
        if let nextAppearance = selectedState?.preferences.appearance, nextAppearance != previousAppearance {
            updateAppAppearance(nextAppearance)
        }
    }
    func toggleAllPanels() {
        guard !detachedHostIDs.isEmpty else { showDock(); return }
        let visible = detachedHostIDs.contains { panels[$0]?.panel.isVisible == true }
        for id in detachedHostIDs { if visible { panels[id]?.hide() } else { panels[id]?.show() } }
    }
    func restoreInteraction() {
        for state in states.values where state.preferences.clickThrough { state.updatePreferences { $0.clickThrough = false } }
        strip?.restoreInteraction()
    }
    func resetAllPositions() {
        restoreInteraction()
        for panel in panels.values { panel.resetPosition(show: false) }
        showDock(); strip?.resetPreviewPosition(); strip?.resetPosition()
    }
    func toggleStrip() {
        stripVisible.toggle()
        if !isDemo { defaults.set(stripVisible, forKey: "strip.visible.v1") }
        if stripVisible { showStrip() } else { strip?.hide() }
    }
    func updateStripOpacity(_ value: Double) { stripOpacity = min(1, max(0.5, value)); strip?.setOpacity(stripOpacity); if !isDemo { defaults.set(stripOpacity, forKey: "strip.opacity.v1") } }
    func updateStripAppearance(_ value: PanelAppearance) {
        updateAppAppearance(value)
    }
    func updateAppAppearance(_ value: PanelAppearance) {
        appAppearance = value
        stripAppearance = value
        AppAppearanceStore.shared.set(value)
        if defaultPanelPreferences.appearance != value {
            panelPreferences.updateDefaults { $0.appearance = value }
            defaultPanelPreferences = panelPreferences.defaultPreferences
        }
        for (id, state) in states {
            if state.preferences.appearance != value {
                if !panelPreferences.usesDefaults(hostID: id) {
                    var overridden = state.preferences
                    overridden.appearance = value
                    panelPreferences.setOverride(overridden, hostID: id)
                }
                state.applyPreferences(panelPreferences.preferences(hostID: id))
            }
        }
        strip?.setAppearance(value)
        for panel in panels.values {
            panel.applyPreferences()
        }
        let isDark = AppAppearanceStore.shared.resolvedIsDark()
        for session in terminalSessions {
            session.refreshAppearance(isDark: isDark)
        }
        appearanceDidChange?(value)
        if !isDemo {
            defaults.set(value.rawValue, forKey: "app.appearance.v1")
            defaults.set(value.rawValue, forKey: "strip.appearance.v1")
        }
    }
    func writeSelectedSnapshot(to url: URL) throws { if let id = selectedID { try panels[id]?.writeSnapshot(to: url) } }
    private func showStrip() { if strip == nil { strip = MultiHostStripController(model: self) }; strip?.show() }

    func save(server: ServerDefinition, connect: Bool = false, password: PasswordSubmission? = nil, reveal: Bool = true) {
        guard !isUpdatingServers, !isShuttingDown else { return }
        pendingPeerNodeIDForNewServer = nil
        isUpdatingServers = true
        Task {
            discardTerminal(for: server.id)
            if let existing = connections[server.id] { await existing.shutdown() }
            guard !isShuttingDown else { isUpdatingServers = false; return }
            if let previous = states[server.id]?.server, !previous.hasSameAuthenticationTarget(as: server) {
                pendingPasswords.discard(for: server.id)
            }
            if let password { pendingPasswords.set(password, for: server.id) }
            if let state = states[server.id] { state.updateServer(server) }
            else { createSession(server) }
            services.resetHost(hostID: server.id, name: server.name)
            if let index = servers.firstIndex(where: { $0.id == server.id }) { servers[index] = server }
            else { servers.append(server) }
            selectedID = server.id
            persist(); isUpdatingServers = false
            meshController.notifyServerStateChanged()
            showDock(focus: server.id)
            if connect { start(server.id) }
        }
    }
    func delete(server: ServerDefinition) {
        guard !isUpdatingServers, !isShuttingDown else { return }
        pendingPasswords.discard(for: server.id)
        isUpdatingServers = true
        Task {
            discardTerminal(for: server.id)
            if let connection = connections[server.id] {
                await connection.shutdown()
                let result = await connection.deleteCredentials()
                credentialMessage = result.message
                guard result.success else {
                    states[server.id]?.isShuttingDown = isShuttingDown
                    isUpdatingServers = false
                    return
                }
            }
            guard await services.removeHost(hostID: server.id) else {
                states[server.id]?.isShuttingDown = isShuttingDown
                credentialMessage = "凭据已清理，但脱敏快照清理失败；已保留服务器，请检查本地目录权限后重试。"
                isUpdatingServers = false
                return
            }
            panels.removeValue(forKey: server.id)?.hide()
            observations.removeValue(forKey: server.id)
            connections.removeValue(forKey: server.id); states.removeValue(forKey: server.id)
            servers.removeAll { $0.id == server.id }
            detachedHostIDs.remove(server.id); persistDetachedPanels()
            updateDockPreferences {
                $0.favorites.remove(server.id); $0.rotationExcluded.remove(server.id); $0.order.removeAll { $0 == server.id }
                if $0.selectedHostID == server.id { $0.selectedHostID = nil }
            }
            restoreHostIDs.remove(server.id)
            if !isDemo { defaults.set(restoreHostIDs.map(\.uuidString).sorted(), forKey: "monitoring.restore-hosts.v1") }
            if selectedID == server.id { selectedID = servers.first?.id }
            panelPreferences.remove(hostID: server.id)
            if !isDemo {
                defaults.removeObject(forKey: "panel.frame.\(server.id).v1")
                defaults.removeObject(forKey: "panel.visible.\(server.id)")
            }
            persist(); isUpdatingServers = false
            meshController.notifyServerStateChanged()
        }
    }
    private func forget(for server: ServerDefinition) {
        guard !isUpdatingServers, !isShuttingDown, let connection = connections[server.id] else { return }
        pendingPasswords.discard(for: server.id)
        discardTerminal(for: server.id)
        isUpdatingServers = true
        Task { credentialMessage = await connection.deleteCredentials().message; isUpdatingServers = false }
    }
    func resetHostTrust(for server: ServerDefinition) {
        guard !isUpdatingServers, !isShuttingDown, let connection = connections[server.id] else { return }
        discardTerminal(for: server.id)
        isUpdatingServers = true
        Task {
            credentialMessage = await connection.resetHostTrust().message
            isUpdatingServers = false
        }
    }
    func resetJumpChannelHostTrust(_ channel: SSHJumpChannel) {
        guard !isUpdatingServers, !isShuttingDown else { return }
        isUpdatingServers = true
        Task {
            let attached = servers.filter { $0.jumpChannelID == channel.id }
            for server in attached {
                discardTerminal(for: server.id)
                await connections[server.id]?.shutdown()
            }
            guard !isShuttingDown else { isUpdatingServers = false; return }
            for server in attached { states[server.id]?.isShuttingDown = false }
            do {
                let store = SSHCoordinator(helperURL: SSHAppSupport.helperURL() ?? Bundle.main.bundleURL)
                try await store.resetHostTrust(configuration: channel.configuration(useSavedCredentials: false))
                channelMessage = "已清除跳板「\(cleanLabel(channel.displayName))」的旧主机指纹记录，下次连接或测试时将提示重新核对。"
            } catch {
                channelMessage = "无法清除跳板指纹记录：\(cleanLabel(error.localizedDescription))"
            }
            isUpdatingServers = false
        }
    }
    func shutdown() async {
        isShuttingDown = true
        GlobalHotKeyCenter.shared.unregister()
        watchBridge.stop()
        strip?.shutdown()
        for terminal in terminalSessions { terminal.stop() }
        terminalSessions.removeAll()
        for sftp in sftpSessions.values { sftp.stop() }
        sftpSessions.removeAll()
        activeTerminalByHost.removeAll()
        nextTerminalInstanceByHost.removeAll()
        pendingPasswords.discardAll()
        for state in states.values { state.isShuttingDown = true }
        for connection in connections.values { connection.disconnect() }
        presenter.cancelAll()
        for connection in connections.values { await connection.shutdown() }
        presenter.cancelAll()
        meshController.shutdown()
        await services.shutdown()
    }
    private func persist() { if !isDemo, let data = try? JSONEncoder().encode(servers) { defaults.set(data, forKey: "servers.v1") } }

    func jumpChannel(for server: ServerDefinition) -> SSHJumpChannel? {
        jumpChannels.first { $0.id == server.jumpChannelID }
    }
    func channelUseCount(_ id: UUID) -> Int { servers.filter { $0.jumpChannelID == id }.count }
    func saveJumpChannel(_ channel: SSHJumpChannel) {
        guard !isUpdatingServers, !isShuttingDown else { return }
        if let error = channel.validationMessage { channelMessage = error; return }
        isUpdatingServers = true
        Task {
            let attached = servers.filter { $0.jumpChannelID == channel.id }
            for server in attached {
                pendingPasswords.discard(for: server.id)
                discardTerminal(for: server.id)
                await connections[server.id]?.shutdown()
            }
            guard !isShuttingDown else { isUpdatingServers = false; return }
            if let index = jumpChannels.firstIndex(where: { $0.id == channel.id }) { jumpChannels[index] = channel }
            else { jumpChannels.append(channel) }
            for server in attached {
                states[server.id]?.isShuttingDown = false
                states[server.id]?.diagnostic = "跳板通道已更新，请重新连接。"
            }
            persistJumpChannels(); channelMessage = attached.isEmpty ? "通道已保存，可在服务器连接配置中选择。" : "通道已更新，关联服务器已断开，请重新连接。"
            isUpdatingServers = false
        }
    }
    func forgetJumpChannelCredentials(_ channel: SSHJumpChannel) {
        guard !isUpdatingServers, !isShuttingDown else { return }
        isUpdatingServers = true
        Task {
            let attached = servers.filter { $0.jumpChannelID == channel.id }
            for server in attached {
                discardTerminal(for: server.id)
                await connections[server.id]?.shutdown()
            }
            guard !isShuttingDown else { isUpdatingServers = false; return }
            for server in attached { states[server.id]?.isShuttingDown = false }
            do {
                let store = SSHCoordinator(helperURL: SSHAppSupport.helperURL() ?? Bundle.main.bundleURL)
                try await store.forgetSavedCredentials(configuration: channel.configuration(useSavedCredentials: false))
                channelMessage = "已删除“\(cleanLabel(channel.displayName))”保存的跳板凭据。下次连接需重新输入。"
            } catch { channelMessage = "无法删除“\(cleanLabel(channel.displayName))”的凭据，请在钥匙串访问中检查权限后重试。" }
            isUpdatingServers = false
        }
    }
    func deleteJumpChannel(_ channel: SSHJumpChannel) {
        guard !isUpdatingServers, !isShuttingDown else { return }
        guard channelUseCount(channel.id) == 0 else { channelMessage = "请先为关联服务器改选其他通道，再删除。"; return }
        isUpdatingServers = true
        Task {
            do {
                let store = SSHCoordinator(helperURL: SSHAppSupport.helperURL() ?? Bundle.main.bundleURL)
                try await store.forgetSavedCredentials(configuration: channel.configuration())
                jumpChannels.removeAll { $0.id == channel.id }
                persistJumpChannels(); channelMessage = "通道及其保存的凭据已删除。"
            } catch { channelMessage = "无法清理通道凭据，已保留通道，请重试。" }
            isUpdatingServers = false
        }
    }
    func checkTerminalsAfterNetworkOrWake() {
        for terminal in terminalSessions { terminal.handleNetworkOrWakeChange() }
    }
    func checkSFTPAfterNetworkOrWake() {
        for sftp in sftpSessions.values { sftp.handleNetworkOrWakeChange() }
    }
    func suspendAll() { strip?.setSuspended(true); for connection in connections.values { connection.suspend() } }
    func resumeAll() {
        strip?.setSuspended(false)
        for connection in connections.values { connection.resume() }
        checkTerminalsAfterNetworkOrWake()
        checkSFTPAfterNetworkOrWake()
    }

    func exportConfigurationData() throws -> Data {
        let archive = SSHMonConfigurationArchive(
            jumpChannels: jumpChannels,
            servers: servers,
            defaultPanelPreferences: defaultPanelPreferences,
            dockPreferences: dockPreferences
        )
        return try archive.encoded()
    }

    @discardableResult
    func importConfigurationData(_ data: Data) throws -> (addedServers: Int, addedChannels: Int) {
        let archive = try SSHMonConfigurationArchive.decode(from: data)
        var addedChannels = 0
        var channelIDMap: [UUID: UUID] = [:]
        for incoming in archive.jumpChannels {
            if let existing = jumpChannels.first(where: { $0.id == incoming.id || ($0.host == incoming.host && $0.port == incoming.port && $0.username == incoming.username) }) {
                channelIDMap[incoming.id] = existing.id
            } else {
                jumpChannels.append(incoming)
                channelIDMap[incoming.id] = incoming.id
                addedChannels += 1
            }
        }
        persistJumpChannels()

        var addedServers = 0
        for var incoming in archive.servers {
            if let oldJump = incoming.jumpChannelID {
                incoming.jumpChannelID = channelIDMap[oldJump] ?? oldJump
            }
            let duplicate = servers.contains {
                $0.id == incoming.id || ($0.host == incoming.host && $0.port == incoming.port && $0.username == incoming.username && $0.jumpChannelID == incoming.jumpChannelID && $0.peerNodeID == incoming.peerNodeID && $0.isPeerSelfHost == incoming.isPeerSelfHost)
            }
            guard !duplicate else { continue }
            createSession(incoming)
            servers.append(incoming)
            addedServers += 1
        }
        if selectedID == nil { selectedID = servers.first?.id }
        persist()
        synchronizeStripIfNeeded()
        if addedServers > 0 {
            meshController.notifyServerStateChanged()
        }
        return (addedServers, addedChannels)
    }

    private func synchronizeStripIfNeeded() {
        objectWillChange.send()
        refreshDetailVisibility()
    }

    func exportConfigurationInteractive() {
        guard !isDemo else { backupMessage = "演示模式不导出真实配置。"; return }
        NSApp.activate(ignoringOtherApps: true)
        let panel = NSSavePanel()
        panel.title = "导出 SSH Mon 脱敏配置"
        panel.message = "导出全部服务器与跳板拓扑配置（不含任何密码、私钥或访问令牌）。"
        panel.nameFieldStringValue = "ssh-mon-config.json"
        panel.canCreateDirectories = true
        panel.level = .modalPanel
        panel.begin { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            Task { @MainActor [weak self] in
                guard let self else { return }
                do {
                    let data = try self.exportConfigurationData()
                    try data.write(to: url, options: .atomic)
                    self.backupMessage = "已成功导出 \(self.servers.count) 台服务器与 \(self.jumpChannels.count) 条跳板配置（不含敏感凭据）。"
                } catch {
                    self.backupMessage = "导出失败：\(cleanLabel(error.localizedDescription))"
                }
            }
        }
    }

    func importConfigurationInteractive() {
        guard !isDemo, !isUpdatingServers, !isShuttingDown else { return }
        NSApp.activate(ignoringOtherApps: true)
        let picker = NSOpenPanel()
        picker.title = "导入 SSH Mon 配置文件"
        picker.message = "合并导入服务器与跳板拓扑（已有同地址连接会自动去重，不会覆盖现有配置）。"
        picker.canChooseDirectories = false
        picker.allowsMultipleSelection = false
        picker.level = .modalPanel
        picker.begin { [weak self] response in
            guard response == .OK, let url = picker.url else { return }
            Task { @MainActor [weak self] in
                guard let self, !self.isUpdatingServers, !self.isShuttingDown else { return }
                do {
                    let values = try url.resourceValues(forKeys: [.fileSizeKey, .isSymbolicLinkKey])
                    guard values.isSymbolicLink != true else { self.backupMessage = "拒绝导入符号链接文件。"; return }
                    if let size = values.fileSize, size > SSHMonConfigurationArchive.maximumBytes {
                        self.backupMessage = "配置文件过大，已停止导入。"; return
                    }
                    let data = try Data(contentsOf: url)
                    let result = try self.importConfigurationData(data)
                    self.backupMessage = "导入完成：新增 \(result.addedServers) 台服务器、\(result.addedChannels) 条跳板通道。"
                } catch {
                    self.backupMessage = "导入失败：\(cleanLabel(error.localizedDescription))"
                }
            }
        }
    }

    private func persistJumpChannels() {
        if !isDemo, let data = try? JSONEncoder().encode(jumpChannels) { defaults.set(data, forKey: "ssh.jump-channels.v1") }
    }
}
