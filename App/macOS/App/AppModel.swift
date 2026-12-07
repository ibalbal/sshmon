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
    var servers: [ServerDefinition] = []
    var jumpChannels: [SSHJumpChannel] = [] {
        didSet { SSHJumpChannelRegistry.shared.replaceAll(jumpChannels) }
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
    var restoreHostIDs: Set<UUID> = []
    var credentialMessage = ""
    var isUpdatingServers = false
    var stripVisible = true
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
    let isDemo: Bool
    let services: MonitoringServices
    let meshController: MeshDaemonController
    let idleSleepController: IdleSleepAssertionController
    @ObservationIgnored let presenter = AuthenticationPresenter()
    var states: [UUID: HostState] = [:]
    @ObservationIgnored var connections: [UUID: ConnectionController] = [:]
    @ObservationIgnored var panels: [UUID: FloatingPanelController] = [:]
    var workspaceWindows: [WorkspaceWindowController] = []
    var terminalSessions: [SSHTerminalSession] = []
    var sftpSessions: [UUID: SSHSFTPSession] = [:]
    var activeTerminalByHost: [UUID: UUID] = [:]
    var portForwardStatusesByServer: [UUID: [SSHPortForwardStatus]] = [:]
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
    }
    var primaryWorkspaceWindow: WorkspaceWindowController? {
        _ = workspaceRevision
        return workspaceWindows.last(where: \.isOpenInDock) ?? workspaceWindows.last
    }
    var workspaceTerminalOpenHostIDs: Set<UUID> {
        _ = workspaceRevision
        return workspaceWindows.reduce(into: Set<UUID>()) { $0.formUnion($1.openTerminalHostIDs) }
    }
    var workspaceSFTPOpenHostIDs: Set<UUID> {
        _ = workspaceRevision
        return workspaceWindows.reduce(into: Set<UUID>()) { $0.formUnion($1.openSFTPHostIDs) }
    }

    init(isDemo: Bool,
         sharedDirectory: URL? = nil,
         autoLaunchMeshDaemon: Bool = true,
         customDefaults: UserDefaults = .standard,
         customMeshController: MeshDaemonController? = nil,
         customIdleSleepController: IdleSleepAssertionController? = nil,
         initialServers: [ServerDefinition]? = nil) {
        self.isDemo = isDemo
        self.defaults = customDefaults
        #if SSHMON_MAS
        if !isDemo && autoLaunchMeshDaemon && customMeshController == nil {
            MacInProcessCoreBridge.bootstrapIfNeeded()
        }
        #endif
        panelPreferences = PanelPreferencesStore(defaults: isDemo ? nil : customDefaults)
        defaultPanelPreferences = panelPreferences.defaultPreferences
        services = MonitoringServices(isDemo: isDemo, sharedDirectory: sharedDirectory)
        meshController = customMeshController ?? MeshDaemonController(
            isDemo: isDemo,
            autoLaunchDaemon: autoLaunchMeshDaemon,
            defaults: customDefaults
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
        SSHJumpChannelRegistry.shared.replaceAll(jumpChannels)
        if !isDemo,
           let data = defaults.data(forKey: "ssh.identities.v1"),
           let saved = try? JSONDecoder().decode([SSHIdentityProfile].self, from: data) {
            identities = saved
            SSHIdentityRegistry.shared.replaceAll(saved)
        }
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
        idleSleepController.updateActiveSessionCount(status.activePTYCount)
        let signature = "\(status.loggedIn):\(status.peers.filter { $0.node.online }.count):\(status.peers.count):\(status.activePTYCount)"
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
            presenter: presenter,
            onPortForwardStatusesChanged: { [weak self] serverID, statuses in
                self?.portForwardStatusesByServer[serverID] = statuses
            }
        )
        let panel = FloatingPanelController(model: state)
        panel.hostStateProvider = { [weak self] hostID in self?.states[hostID] }
        panel.availableServersProvider = { [weak self] in self?.orderedDockServers ?? [] }
        panel.createAdditionalTabProvider = { [weak self] hostID in self?.createAdditionalTerminalSession(for: hostID) }
        panel.openServerTabProvider = { [weak self] hostID in self?.terminalSession(for: hostID) }
        panel.sftpSessionProvider = { [weak self] hostID in self?.sftpSession(for: hostID) }
        panel.activateTabProvider = { [weak self] tabID in self?.setActiveTerminalTab(tabID) }
        panel.removeUnusedTabProvider = { [weak self] tabID in self?.removeIdleDuplicateSessionIfUnused(tabID) }
        panel.onTerminalCollapsed = { [weak self] in self?.strip?.collapseTerminal(for: server.id) }
        panel.onSFTPCollapsed = { [weak self] in self?.strip?.collapseSFTP(for: server.id) }
        if !isDemo, defaults.string(forKey: "panel.frame.\(server.id).v1") == nil, let screen = NSScreen.main?.visibleFrame {
            let offset = CGFloat(states.count % 5) * 24
            var frame = panel.panel.frame
            frame.origin = CGPoint(x: screen.maxX - frame.width - 22 - offset, y: screen.maxY - frame.height - 20 - offset)
            panel.panel.setFrame(PanelLayout.clampedFrame(frame, visibleFrames: NSScreen.screens.map(\.visibleFrame)), display: false)
        }
        states[server.id] = state
        connections[server.id] = connection
        panels[server.id] = panel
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
            panel?.applyPreferences()
            self?.strip?.refreshPreview(for: server.id)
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
        state.requestHistory = { [weak self] period in
            try await self?.services.history(hostID: server.id, period: period) ?? []
        }
        // Relay only connection/alert/preference transitions to AppModel; per-second
        // metric snapshots are observed directly via @Observable HostTelemetry.
        state.connectionState.onLowFrequencyChange = { [weak self] in
            self?.notifyLowFrequencyStateChanged()
        }
    }

    /// Shuts down UI clients and local streams. By default (`stopBackgroundDaemon == false`,
    /// standard `⌘Q`), `airtty-netd` remains running in the background so managed PTYs stay
    /// alive across GUI restarts. Pass `true` (or trigger `⌥⌘Q`) to stop `airtty-netd`.
    func shutdown(stopBackgroundDaemon: Bool = false) async {
        let shouldStopDaemon = stopBackgroundDaemon || stopBackgroundDaemonOnNextShutdown
        stopBackgroundDaemonOnNextShutdown = false
        isShuttingDown = true
        idleSleepController.releaseForTermination()
        GlobalHotKeyCenter.shared.unregister()
        strip?.shutdown()
        let openWorkspaces = workspaceWindows
        workspaceWindows.removeAll()
        workspaceRevision &+= 1
        for workspace in openWorkspaces {
            workspace.forceCloseAndDisconnect()
        }
        for terminal in terminalSessions { terminal.stop() }
        terminalSessions.removeAll()
        for sftp in sftpSessions.values { sftp.stop() }
        sftpSessions.removeAll()
        activeTerminalByHost.removeAll()
        nextTerminalInstanceByHost.removeAll()
        portForwardStatusesByServer.removeAll()
        pendingPasswords.discardAll()
        pendingPasswordsRevision &+= 1
        for state in states.values { state.isShuttingDown = true }
        for connection in connections.values { connection.disconnect() }
        presenter.cancelAll()
        for connection in connections.values { await connection.shutdown() }
        presenter.cancelAll()
        meshController.shutdown(stopBackgroundDaemon: shouldStopDaemon)
        await services.shutdown()
    }
}
