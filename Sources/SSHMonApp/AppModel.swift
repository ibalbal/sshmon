import AppKit
import Combine
import Foundation
import SSHMonCore
import SSHMonShared

enum SettingsRoute: Hashable { case connection, hostPanel, global, channels, mesh }

/// App-owned registry. Selecting a settings row never tears down another host.
@MainActor
final class AppModel: ObservableObject {
    @Published var servers: [ServerDefinition] = []
    @Published var jumpChannels: [SSHJumpChannel] = []
    @Published var channelMessage = ""
    @Published var selectedID: UUID?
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
    @Published var dockPreferences = MonitorDockPreferences()
    @Published var detachedHostIDs: Set<UUID> = []
    @Published private(set) var demoMaximum = false
    @Published var pendingPeerNodeIDForNewServer: String?
    let isDemo: Bool
    let services: MonitoringServices
    let meshController: MeshDaemonController
    let watchBridge = WatchBridgeServer()
    let presenter = AuthenticationPresenter()
    private(set) var states: [UUID: HostState] = [:]
    var connections: [UUID: ConnectionController] = [:]
    var panels: [UUID: FloatingPanelController] = [:]
    var workspaceWindows: [WorkspaceWindowController] = []
    var terminalSessions: [SSHTerminalSession] = []
    var sftpSessions: [UUID: SSHSFTPSession] = [:]
    var activeTerminalByHost: [UUID: UUID] = [:]
    var nextTerminalInstanceByHost: [UUID: Int] = [:]
    private var meshObservation: AnyCancellable?
    var strip: MultiHostStripController?
    private var lastObservedHostStatus: [UUID: String] = [:]
    let defaults: UserDefaults
    var openSettings: (() -> Void)?
    var standardWindowsDidChange: ((_ activateIfRegular: Bool) -> Void)?
    var appearanceDidChange: ((PanelAppearance) -> Void)?
    var snapshotDidChange: ((UUID, LinuxMetricsSnapshot) -> Void)?

    var hasOpenStandardWorkspaceWindows: Bool {
        workspaceWindows.contains(where: \.isOpenInDock)
    }
    var primaryWorkspaceWindow: WorkspaceWindowController? {
        workspaceWindows.last(where: \.isOpenInDock) ?? workspaceWindows.last
    }
    var workspaceTerminalOpenHostIDs: Set<UUID> {
        workspaceWindows.reduce(into: Set<UUID>()) { $0.formUnion($1.openTerminalHostIDs) }
    }
    var workspaceSFTPOpenHostIDs: Set<UUID> {
        workspaceWindows.reduce(into: Set<UUID>()) { $0.formUnion($1.openSFTPHostIDs) }
    }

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
        services.alertDidChange = { [weak self] id, message in
            self?.states[id]?.alertMessage = message
            self?.objectWillChange.send()
        }
        services.options.onSelectHostNotification = { [weak self] hostID in
            self?.handleHostNotificationSelection(hostID)
        }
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

    func createSession(_ server: ServerDefinition, existing: Bool = false) {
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
        state.sshBypassTUNProvider = { [weak self] in
            self?.services.options.sshBypassTUNEnabled ?? RuntimeOptions.preferredSSHBypassTUNEnabled()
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
        // metric snapshots are observed directly via @Observable HostTelemetry.
        state.connectionState.onLowFrequencyChange = { [weak self] in
            self?.objectWillChange.send()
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
            let visibleInWorkspace = workspaceWindows.contains { $0.isOpenInDock && $0.containsHost(id) }
            let visible = (previewID == id) || (panels[id]?.panel.isVisible == true) || visibleInWorkspace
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
        for workspace in workspaceWindows {
            workspace.applyAppearance(value)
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
    func showStrip() { if strip == nil { strip = MultiHostStripController(model: self) }; strip?.show() }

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
            states[server.id]?.connectionState.onLowFrequencyChange = nil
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
        let openWorkspaces = workspaceWindows
        workspaceWindows.removeAll()
        for workspace in openWorkspaces {
            workspace.forceCloseAndDisconnect()
        }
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
    func persist() { if !isDemo, let data = try? JSONEncoder().encode(servers) { defaults.set(data, forKey: "servers.v1") } }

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
}
