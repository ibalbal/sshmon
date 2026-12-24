import SSHMonShared
import AppKit
import CoreGraphics
import Foundation
import SSHMonCore
import SwiftTerm

extension AppModel {
    // MARK: - Selected Host Facade & Panel / Appearance Controls

    func setDemoMaximum(_ value: Bool) {
        guard isDemo else { return }
        demoMaximum = value
        for state in states.values { state.demoMaximum = value }
    }

    var selectedServer: ServerDefinition? { servers.first { $0.id == selectedID } }
    var selectedState: HostState? { selectedID.flatMap { states[$0] } }
    var hasPendingPassword: Bool {
        _ = pendingPasswordsRevision
        return selectedID.map { pendingPasswords.contains($0) } ?? false
    }
    var preferences: PanelPreferences { selectedState?.preferences ?? defaultPanelPreferences }
    var connecting: Bool { selectedState?.connecting ?? false }
    var isMonitoring: Bool { selectedState?.isMonitoring ?? false }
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
        workbenchRouter.ensureWindow(selecting: id, focus: true)
    } }
    var forgetCredentials: ((ServerDefinition) -> Void)? { { [weak self] in self?.forget(for: $0) } }

    func showInitialPanels() {
        // Fresh installs keep the optional edge strip hidden (`stripVisible = false`)
        // and open a `.regular` WorkbenchWindow with `This Mac` pinned first.
        if defaults.object(forKey: "strip.visible.v1") == nil {
            stripVisible = false
        }
        if !detachedHostIDs.isEmpty {
            detachedHostIDs.removeAll()
            persistDetachedPanels()
        }
        workbenchRouter.ensureWindow(selecting: selectedID, focus: true)
        if stripVisible { showStrip() }
        refreshDetailVisibility()
        if !isDemo {
            GlobalHotKeyCenter.shared.onTrigger = { [weak self] in self?.toggleServerSidebar() }
            GlobalHotKeyCenter.shared.setEnabled(globalHotKeyEnabled)
            installMeshServerSyncHooksIfNeeded()
            for id in restoreHostIDs { start(id, automatic: true) }
        }
    }

    func refreshDetailVisibility() {
        let previewID = strip?.session.previewID
        let visibleWorkbenchIDs = activeWorkbenchVisibleHostIDs
        for id in servers.map(\.id) {
            let visibleInWorkspace = workspaceWindows.contains { $0.isOpenInDock && $0.containsHost(id) }
            let visible = (previewID == id) || visibleWorkbenchIDs.contains(id) || visibleInWorkspace
            connections[id]?.setDetailActive(visible)
        }
    }

    func setGlobalHotKeyEnabled(_ enabled: Bool) {
        guard !isDemo else { return }
        globalHotKeyEnabled = enabled
        defaults.set(enabled, forKey: "shortcut.toggle-workspace.enabled.v1")
        GlobalHotKeyCenter.shared.onTrigger = { [weak self] in self?.toggleServerSidebar() }
        GlobalHotKeyCenter.shared.setEnabled(enabled)
    }

    func toggleServerSidebar() {
        if let strip, strip.edge.drawerOpen {
            strip.edge.retract(suppressHover: true)
        } else {
            showSidebarHandle()
            strip?.revealDrawer(focus: true)
        }
    }

    func selectServer(_ id: UUID?) {
        pendingPeerNodeIDForNewServer = nil
        selectedID = id
        settingsRoute = .connection
    }

    func addOrSelectPeerSelfServer(_ node: MeshNodeInfo) {
        if meshController.isSelfOrStaleLocalNode(node) {
            // `This Mac` is always pinned first as a first-class execution node in the Workbench.
            selectWorkbenchNode(WorkbenchNodeItem.localMacNodeID, in: workbenchRouter.ensureWindow(), connectIfEmpty: false)
            meshController.setBanner("已定位到本机一等节点「This Mac」。", isError: false, source: .operation)
            return
        }
        clearPeerDismissedFromAutoSync(node.id)
        if let existing = servers.first(where: { $0.peerNodeID == node.id && $0.isPeerSelfHost }) {
            selectedID = existing.id
            settingsRoute = .connection
            return
        }
        var serverID = isDemo ? UUID() : MeshPeerServerUUID.uuid(forNodeID: node.id)
        if servers.contains(where: { $0.id == serverID }) {
            serverID = UUID()
        }
        let server = ServerDefinition(
            id: serverID,
            name: node.displayName,
            host: "peer.local",
            port: 22,
            username: "",
            authentication: .agent,
            usesSSHConfig: false,
            peerNodeID: node.id,
            isPeerSelfHost: true
        )
        save(server: server, connect: false, reveal: false)
    }

    /// Adds (or selects) an SSH server entry that reaches `node`'s own Remote Login through the
    /// sandbox-compliant `HOST_SSH` Mesh tunnel, prefilled with the peer's advisory login name.
    func addOrSelectPeerHostSSHServer(_ node: MeshNodeInfo) {
        guard !meshController.isSelfOrStaleLocalNode(node) else {
            meshController.setBanner("当前设备为本机节点，无需作为远端服务器加入列表。", isError: false, source: .operation)
            return
        }
        clearPeerDismissedFromAutoSync(node.id)
        if let existing = servers.first(where: { $0.peerNodeID == node.id && $0.usesPeerHostSSH }) {
            selectedID = existing.id
            settingsRoute = .connection
            return
        }
        var serverID = isDemo ? UUID() : MeshPeerServerUUID.uuid(forNodeID: node.id + "#host-ssh")
        if servers.contains(where: { $0.id == serverID }) {
            serverID = UUID()
        }
        let server = Self.makePeerHostSSHServer(for: node, id: serverID)
        save(server: server, connect: false, reveal: false)
        selectedID = server.id
        settingsRoute = .connection
    }

    static func makePeerHostSSHServer(for node: MeshNodeInfo, id: UUID) -> ServerDefinition {
        ServerDefinition(
            id: id,
            name: cleanLabel(node.displayName),
            host: ServerDefinition.hostSSHPlaceholderHost,
            port: node.effectiveHostSSHPort,
            username: node.sanitizedHostSSHUser ?? "",
            authentication: .password,
            usesSSHConfig: false,
            peerNodeID: node.id,
            isPeerSelfHost: false,
            peerRouteMode: .hostSSH
        )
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
        selectedID = id
        settingsRoute = .hostPanel
    }

    var selectedPanelUsesDefaults: Bool {
        _ = panelPreferencesRevision
        return selectedID.map { panelPreferences.usesDefaults(hostID: $0) } ?? true
    }

    func setSelectedPanelUsesDefaults(_ enabled: Bool) {
        guard let id = selectedID, let state = states[id] else { return }
        if enabled {
            panelPreferences.useDefaults(hostID: id)
            state.applyPreferences(panelPreferences.preferences(hostID: id))
        } else {
            panelPreferences.setOverride(state.preferences, hostID: id)
        }
        panelPreferencesRevision &+= 1
        notifyLowFrequencyStateChanged()
    }

    func updateDefaultPanelPreferences(_ update: (inout PanelPreferences) -> Void) {
        let previousAppearance = defaultPanelPreferences.appearance
        panelPreferences.updateDefaults(update)
        defaultPanelPreferences = panelPreferences.defaultPreferences
        panelPreferencesRevision &+= 1
        for (id, state) in states where panelPreferences.usesDefaults(hostID: id) {
            state.applyPreferences(panelPreferences.preferences(hostID: id))
        }
        if defaultPanelPreferences.appearance != previousAppearance {
            updateAppAppearance(defaultPanelPreferences.appearance)
        }
    }

    /// Routes legacy per-host floating-panel callers to the unified primary `WorkbenchWindow`
    /// without starting or altering any connection (N3 retirement).
    func showPanel(for id: UUID) {
        guard states[id] != nil else { return }
        selectedID = id
        workbenchRouter.ensureWindow(selecting: id, focus: true)
        refreshDetailVisibility()
    }

    func hidePanel(for id: UUID) {
        detachedHostIDs.remove(id)
        persistDetachedPanels()
        refreshDetailVisibility()
    }

    func updatePreferences(_ update: (inout PanelPreferences) -> Void) {
        let previousAppearance = selectedState?.preferences.appearance
        selectedState?.updatePreferences(update)
        if let nextAppearance = selectedState?.preferences.appearance, nextAppearance != previousAppearance {
            updateAppAppearance(nextAppearance)
        }
    }

    func toggleAllPanels() {
        let visible = workbenchWindows.filter { $0.window.isVisible }
        if !visible.isEmpty {
            for wb in visible { wb.detachAndClose() }
        } else {
            workbenchRouter.ensureWindow(selecting: selectedID, focus: true)
        }
    }

    func restoreInteraction() {
        for state in states.values where state.preferences.clickThrough {
            state.updatePreferences { $0.clickThrough = false }
        }
        strip?.restoreInteraction()
    }

    func resetAllPositions() {
        restoreInteraction()
        if stripVisible {
            strip?.resetPreviewPosition()
            strip?.resetPosition()
        }
        workbenchWindow(for: NSApp.keyWindow)?.window.center()
    }

    func toggleStrip() {
        stripVisible.toggle()
        if !isDemo { defaults.set(stripVisible, forKey: "strip.visible.v1") }
        if stripVisible { showStrip() } else { strip?.hide() }
    }

    func updateStripOpacity(_ value: Double) {
        stripOpacity = min(1, max(0.5, value))
        strip?.setOpacity(stripOpacity)
        if !isDemo { defaults.set(stripOpacity, forKey: "strip.opacity.v1") }
    }

    func updateStripAppearance(_ value: PanelAppearance) {
        updateAppAppearance(value)
    }

    func updateAppAppearance(_ value: PanelAppearance) {
        appearanceStore.set(value)
        var didMutatePreferences = false
        if defaultPanelPreferences.appearance != value {
            panelPreferences.updateDefaults { $0.appearance = value }
            defaultPanelPreferences = panelPreferences.defaultPreferences
            didMutatePreferences = true
        }
        for (id, state) in states where state.preferences.appearance != value {
            if !panelPreferences.usesDefaults(hostID: id) {
                var overridden = state.preferences
                overridden.appearance = value
                panelPreferences.setOverride(overridden, hostID: id)
                didMutatePreferences = true
            }
            state.applyPreferences(panelPreferences.preferences(hostID: id))
        }
        if didMutatePreferences {
            panelPreferencesRevision &+= 1
        }
        appearanceDidChange?(value)
        strip?.setAppearance(value)
        for wb in workbenchWindows { wb.applyAppearance(value) }
        for workspace in workspaceWindows { workspace.applyAppearance(value) }
        let isDark: Bool
        switch value {
        case .dark: isDark = true
        case .light: isDark = false
        case .system: isDark = appearanceStore.resolvedIsDark()
        }
        for session in terminalSessions { session.refreshAppearance(isDark: isDark) }
        for localSession in workbenchApp.localPTYSessions.values { localSession.refreshAppearance(isDark: isDark) }
    }

    /// Shuts down UI clients and local streams. By default (`stopBackgroundDaemon == false`,
    /// standard `⌘Q`), `airtty-netd` remains running in the background so managed PTYs stay
    /// alive across GUI restarts. Pass `true` (or trigger `⌥⌘Q`) to stop `airtty-netd`.
    func shutdown(stopBackgroundDaemon: Bool = false) async {
        let shouldStopDaemon = stopBackgroundDaemon || stopBackgroundDaemonOnNextShutdown
        stopBackgroundDaemonOnNextShutdown = false
        // Observation may still be queued behind this same-turn shutdown. Seal the
        // outgoing account before saving anything, without restoring the incoming one.
        if trustedIdentityProvider.activeAccountID != nil {
            let transition = synchronizeMeshAccount(meshController.status)
            if transition.revokedAccountID == nil { persistWorkspaceLayoutManifest() }
        }
        coldRestoreTask?.cancel()
        coldRestoreTask = nil
        isShuttingDown = true
        idleSleepController.releaseForTermination()
        GlobalHotKeyCenter.shared.unregister()
        strip?.shutdown()
        let openWorkbenches = workbenchWindows
        for wb in openWorkbenches { wb.detachAndClose() }
        await shutdownWorkbenchResourcesAsync()
        let openWorkspaces = workspaceWindows
        workspaceWindows.removeAll()
        workspaceRevision &+= 1
        for workspace in openWorkspaces { workspace.detachAndCloseWindow() }
        await withTaskGroup(of: Void.self) { group in
            for terminal in terminalSessions {
                group.addTask {
                    await terminal.saveCheckpoint()
                    await terminal.detach()
                }
            }
        }
        terminalSessions.removeAll()
        for sftp in sftpSessions.values { sftp.stop() }
        sftpSessions.removeAll()
        activeTerminalByHost.removeAll()
        nextTerminalInstanceByHost.removeAll()
        pendingPasswords.discardAll()
        pendingPasswordsRevision &+= 1
        for state in states.values { state.isShuttingDown = true }
        for connection in connections.values { await connection.shutdown(evict: shouldStopDaemon) }
        await meshController.shutdown(stopBackgroundDaemon: shouldStopDaemon)
        await revocationPurge?.value
        await services.shutdown()
    }

    func writeSelectedSnapshotAsync(to url: URL) async throws {
        guard let contentView = workbenchWindow(for: NSApp.keyWindow)?.window.contentView ?? primaryWorkspaceWindow?.window.contentView else {
            return
        }
        contentView.layoutSubtreeIfNeeded()
        if let surfaceView = Self.firstVisibleTerminalSurfaceView(in: contentView) {
            let captured: TerminalOffscreenCaptureResult? = try await withCheckedThrowingContinuation { continuation in
                surfaceView.captureOffscreen { result in
                    continuation.resume(with: result)
                }
            }
            if let captured, let png = Self.encodeOffscreenCapturePNG(captured) {
                try png.write(to: url, options: .atomic)
            }
            return
        }
    }

    private static func firstVisibleTerminalSurfaceView(in root: NSView) -> MacTerminalSurfaceView? {
        if let surface = root as? MacTerminalSurfaceView, !surface.isHiddenOrHasHiddenAncestor, surface.bounds.width > 1, surface.bounds.height > 1 {
            return surface
        }
        for child in root.subviews {
            if let match = firstVisibleTerminalSurfaceView(in: child) {
                return match
            }
        }
        return nil
    }

    private static func encodeOffscreenCapturePNG(_ capture: TerminalOffscreenCaptureResult) -> Data? {
        guard capture.width > 0, capture.height > 0, capture.bytesPerRow >= capture.width * 4 else { return nil }
        guard let provider = CGDataProvider(data: capture.bgraPixels as CFData) else { return nil }
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        guard let cgImage = CGImage(
            width: capture.width,
            height: capture.height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: capture.bytesPerRow,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: bitmapInfo,
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        ) else { return nil }
        return NSBitmapImageRep(cgImage: cgImage).representation(using: .png, properties: [:])
    }

    func showStrip() {
        if strip == nil { strip = MultiHostStripController(model: self) }
        strip?.show()
    }

    func persistDetachedPanels() {
        if !isDemo { defaults.set(detachedHostIDs.map(\.uuidString).sorted(), forKey: "panel.detached.v2") }
    }

    var orderedDockServers: [ServerDefinition] {
        let indexed = Dictionary(servers.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return dockPreferences.orderedIDs(servers.map(\.id)).compactMap { indexed[$0] }
    }

    func updateDockPreferences(_ update: (inout MonitorDockPreferences) -> Void) {
        var value = dockPreferences
        update(&value)
        value.sanitize()
        guard value != dockPreferences else { return }
        dockPreferences = value
        if !isDemo, let data = try? JSONEncoder().encode(value) {
            defaults.set(data, forKey: "dock.preferences.v1")
        }
    }

    func showSidebarHandle(focus id: UUID? = nil) {
        if let id { updateDockPreferences { $0.selectedHostID = id } }
        stripVisible = true
        if !isDemo { defaults.set(true, forKey: "strip.visible.v1") }
        showStrip()
    }

    func collectPanels() {
        strip?.closePreview()
        if !detachedHostIDs.isEmpty {
            detachedHostIDs.removeAll()
            persistDetachedPanels()
        }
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
}
