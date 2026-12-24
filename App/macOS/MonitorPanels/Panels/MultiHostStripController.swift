import AppKit
import Observation
import SwiftUI
import SSHMonCore
import SwiftTerm

@MainActor
final class MultiHostStripController: NSObject, NSWindowDelegate, MacWindowRenderThreadProviding {
    let panel: DockPanel
    let preview = DockPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel, .resizable], backing: .buffered, defer: false)
    let renderHost: MacWindowRenderHost
    unowned let model: AppModel
    let session: MonitorDockSession
    lazy var edge = MonitorDockEdgeController(dock: self)

    private final class CleanupBox: @unchecked Sendable {
        private let lock = NSLock()
        private var notifications: [NSObjectProtocol] = []
        private var workspaceObserver: NSObjectProtocol?
        private var localMouse: Any?
        private var globalMouse: Any?
        private var timer: Timer?

        var hasTimer: Bool { lock.withLock { timer != nil } }
        func setTimer(_ next: Timer?) {
            let old = lock.withLock { defer { timer = next }; return timer }
            if let old, old !== next { old.invalidate() }
        }
        func setObservers(notifications: [NSObjectProtocol], workspace: NSObjectProtocol?, local: Any?, global: Any?) {
            lock.withLock {
                self.notifications = notifications
                self.workspaceObserver = workspace
                self.localMouse = local
                self.globalMouse = global
            }
        }
        func tearDownAll() {
            let (notes, ws, local, global, activeTimer) = lock.withLock {
                defer { notifications.removeAll(); workspaceObserver = nil; localMouse = nil; globalMouse = nil; timer = nil }
                return (notifications, workspaceObserver, localMouse, globalMouse, timer)
            }
            for observer in notes { NotificationCenter.default.removeObserver(observer) }
            if let ws { NSWorkspace.shared.notificationCenter.removeObserver(ws) }
            let removeMainItems = {
                activeTimer?.invalidate()
                if let local { NSEvent.removeMonitor(local) }
                if let global { NSEvent.removeMonitor(global) }
            }
            if Thread.isMainThread { removeMainItems() } else { DispatchQueue.main.async(execute: removeMainItems) }
        }
    }

    private let cleanup = CleanupBox()
    var isTrackingBridgeCorridor = false
    var suspended = false

    var hasActiveTimerForTesting: Bool { cleanup.hasTimer }
    var stopped = false
    var detailPlacement = FloatingDetailPlacement()
    var draggingPreview = false
    var presentedTerminal: SSHTerminalSession?
    var presentedSFTP: SSHSFTPSession?
    var keepsPreviewPersistent: Bool { session.workspaceExpanded }
    var terminalWidth = ServerDetailLayout.defaultTerminalWidth
    var sftpWidth = ServerDetailLayout.defaultSFTPWidth
    var previewHeight: CGFloat = 680
    var layoutWasExpanded = false
    var previousExpansionState: (terminal: Bool, sftp: Bool) = (false, false)
    var narrowFrameBeforeExpansion: CGRect?
    let presentation = ServerDetailPresentation()
    var renderedHostID: UUID?

    init(model: AppModel) {
        self.model = model; session = MonitorDockSession(model: model)
        let screen = NSScreen.main?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 875)
        let initial = MonitorDockEdgeLayout(edge: model.dockPreferences.edge, screen: screen).handle
        panel = DockPanel(contentRect: initial, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        renderHost = MacWindowRenderHost(window: preview, label: "strip-preview")
        super.init()
        for window in [panel, preview] {
            window.hidesOnDeactivate = false; window.isReleasedWhenClosed = false
            window.isFloatingPanel = true; window.becomesKeyOnlyIfNeeded = true
            window.level = .floating; window.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary]
            window.isOpaque = false; window.backgroundColor = .clear; window.hasShadow = true; window.delegate = self
        }
        preview.level = NSWindow.Level(rawValue: panel.level.rawValue + 1)
        panel.title = AppLanguageStore.shared.tr("侧边服务器列表"); preview.title = "服务器详情"
        panel.allowsFloatingDrag = false
        panel.onStep = { [weak self] delta in self?.session.step(delta) }
        panel.onOpen = { [weak self] in
            guard let self else { return }
            if !self.edge.drawerOpen { self.edge.reveal(focus: true) }
            else if let id = self.session.currentID { self.session.open(id) }
        }
        panel.onEscape = { [weak self] in self?.edge.retract(suppressHover: true) }
        preview.onEscape = { [weak self] in
            guard let self, !self.session.workspaceExpanded else { return }
            self.session.dismiss()
            if self.edge.drawerOpen { self.panel.makeKeyAndOrderFront(nil) }
        }
        let hosting = floatingHostingView(rootView: MonitorEdgeDockSurface(
            model: model, session: session, presentation: edge.presentation,
            onReveal: { [weak self] in self?.edge.reveal(focus: true) },
            onCollapse: { [weak self] in self?.edge.retract(suppressHover: true) }
        ))
        hosting.sizingOptions = []
        let tracking = DockTrackingHostView(frame: NSRect(origin: .zero, size: initial.size))
        hosting.frame = tracking.bounds
        hosting.autoresizingMask = [.width, .height]
        tracking.addSubview(hosting)
        tracking.onMousePresenceChanged = { [weak self] _ in self?.syncPointerFromCurrentMouseLocation() }
        panel.contentView = tracking
        if !model.isDemo, let data = model.defaults.data(forKey: "dock.detail-placement.v1"),
           let saved = try? JSONDecoder().decode(FloatingDetailPlacement.self, from: data) { detailPlacement = saved }
        let wsObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] notification in
                guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                      app.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return }
                MainActor.assumeIsolated { self?.applicationActivated(processIdentifier: app.processIdentifier) }
            }
        session.changedPreview = { [weak self] in self?.renderPreview(); self?.reconcileTimerSchedule() }
        session.changedWorkspace = { [weak self] in self?.renderPreview(); self?.reconcileTimerSchedule() }
        session.didPublishInteraction = { [weak self] in self?.reconcileTimerSchedule(); self?.edge.pointerChanged() }
        session.changedMonitorLayout = { [weak self] in
            guard let self else { return }
            if let id = self.session.previewID, let state = self.model.states[id] {
                self.presentation.syncWorkspaceContext(
                    hostState: state,
                    openTabs: self.session.resolvedVisibleTabs(),
                    availableServers: self.model.orderedDockServers,
                    monitorCollapsed: self.session.monitorCollapsed,
                    sftp: self.presentedSFTP
                )
            }
            self.positionPreview(animated: true)
        }
        session.terminalInputIsFocused = { [weak self] in
            guard let self, self.session.terminalExpanded, self.preview.isVisible, self.preview.isKeyWindow,
                  let terminal = self.presentedTerminal else { return false }
            return terminal.terminal.ownsInputResponder
        }
        preview.onInputFocusChanged = { [weak self] _ in
            guard let self, let terminal = self.presentedTerminal else { return }
            let focused = self.preview.isKeyWindow && terminal.terminal.ownsInputResponder
            if terminal.host.inputFocused != focused { terminal.host.inputFocused = focused }
            self.session.refreshTerminalFocus()
        }
        session.resetDockPosition = { [weak self] in self?.resetPosition() }
        session.focusPreview = { [weak self] in
            guard let self, self.preview.isVisible, !self.preview.isKeyWindow else { return }
            self.preview.makeKeyAndOrderFront(nil)
        }
        session.activateTerminal = { [weak self] in
            guard let self else { return }
            self.presentedTerminal?.activate(in: self.preview, focus: true)
        }
        session.activateSFTP = { [weak self] in
            guard let self else { return }
            self.presentedSFTP?.activate()
        }
        synchronizeModel()
        observeModelChanges()
        let center = NotificationCenter.default
        let notes: [NSObjectProtocol] = [
            center.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.resize() }
            },
            center.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.session.setMenuOpen(true) }
            },
            center.addObserver(forName: NSMenu.didEndTrackingNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.session.setMenuOpen(false) }
            }
        ]
        let localMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            MainActor.assumeIsolated { self?.closeIfOutside(event: event) }
            return event
        }
        let globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            Task { @MainActor in self?.closeIfOutside() }
        }
        cleanup.setObservers(notifications: notes, workspace: wsObserver, local: localMonitor, global: globalMonitor)
        setOpacity(model.stripOpacity); setAppearance(model.stripAppearance); resize()
    }

    deinit {
        cleanup.tearDownAll()
    }

    private func observeModelChanges() {
        guard !stopped else { return }
        withObservationTracking {
            _ = model.servers
            _ = model.dockPreferences
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, !self.stopped else { return }
                self.synchronizeModel()
                self.observeModelChanges()
            }
        }
    }

    func show() {
        guard !stopped else { return }
        edge.show()
        guard !suspended else { return }
        syncPointerFromCurrentMouseLocation()
        session.interactionClockReset()
        reconcileTimerSchedule()
    }

    func revealDrawer(focus: Bool, animated: Bool = true) {
        show()
        edge.reveal(focus: focus, keepOpen: true, animated: animated)
    }

    func hide() {
        stopTimer()
        isTrackingBridgeCorridor = false
        edge.hide()
        session.dismiss()
        session.pointer(dock: false, preview: false)
        preview.orderOut(nil)
    }

    func setSuspended(_ value: Bool) {
        guard suspended != value else { return }
        suspended = value
        if value {
            stopTimer()
            edge.cancelPending()
            edge.retract()
            isTrackingBridgeCorridor = false
        } else if !stopped, edge.isVisible {
            syncPointerFromCurrentMouseLocation()
            session.interactionClockReset()
            reconcileTimerSchedule()
        }
    }

    func stopTimer() { cleanup.setTimer(nil) }

    func reconcileTimerSchedule() {
        guard !stopped, !suspended, edge.isVisible,
              session.interaction.hasPendingTransition || isTrackingBridgeCorridor else {
            stopTimer()
            return
        }
        guard !cleanup.hasTimer else { return }
        let next = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        next.tolerance = 0.015
        RunLoop.main.add(next, forMode: .common)
        cleanup.setTimer(next)
    }

    func syncPointerFromCurrentMouseLocation() {
        guard !stopped, edge.isVisible else { return }
        let point = edge.pointerLocation()
        let dockInside = edge.drawerOpen && panel.frame.contains(point) && !edge.handleFrame.contains(point)
        var previewInside = preview.isVisible && preview.frame.contains(point)
        if edge.drawerOpen && !dockInside && !previewInside && preview.isVisible && (session.interaction.overDock || session.interaction.overPreview) {
            let inBridge = Self.bridgeCorridor(between: edge.drawerFrame, and: preview.frame)?.contains(point) == true
            isTrackingBridgeCorridor = inBridge
            previewInside = inBridge
        } else {
            isTrackingBridgeCorridor = false
        }
        if dockInside != session.interaction.overDock || previewInside != session.interaction.overPreview {
            session.pointer(dock: dockInside, preview: previewInside)
        }
        edge.pointerChanged()
    }
    func closePreview() { session.dismiss() }
    func openTerminal(for id: UUID) { session.openTerminal(id) }
    func collapseTerminal(for id: UUID) { session.closeTerminal(for: id) }
    func openSFTP(for id: UUID) { session.openSFTP(id) }
    func collapseSFTP(for id: UUID) { session.closeSFTP(for: id) }
    func handoffTerminalPreview(for id: UUID) {
        if session.previewID == id { session.dismiss() }
    }
    func toggleTerminal() {
        if let id = session.previewID { session.openTerminal(id) }
    }
    func toggleSFTP() {
        if let id = session.previewID { session.openSFTP(id) }
    }
    func refreshPreview(for id: UUID) {
        guard session.previewID == id, let state = model.states[id] else { return }
        preview.appearance = model.appAppearance.nativeAppearance
        preview.alphaValue = state.preferences.opacity
        positionPreview()
    }
    var windowRenderThread: TerminalWindowRenderThread? { renderHost.windowRenderThread }
    var displayMaxRefreshRateHz: Int { renderHost.displayMaxRefreshRateHz }
    func refreshDisplayCadence(for view: NSView) { renderHost.refreshDisplayCadence(for: view) }
    func captureOffscreen(
        surface: TerminalRenderSurface,
        completion: @escaping @Sendable (Result<TerminalOffscreenCaptureResult?, Error>) -> Void
    ) {
        renderHost.captureOffscreen(surface: surface, completion: completion)
    }

    func shutdown() {
        stopped = true; hide()
        renderHost.invalidate()
        cleanup.tearDownAll()
        preview.contentView = nil; panel.contentView = nil
    }
    func setOpacity(_ value: Double) {
        panel.alphaValue = value; preview.alphaValue = value
    }
    func setAppearance(_ value: PanelAppearance) {
        panel.appearance = value.nativeAppearance
        preview.appearance = value.nativeAppearance
        presentedTerminal?.refreshAppearance()
    }
    func restoreInteraction() {
        panel.ignoresMouseEvents = false
        preview.ignoresMouseEvents = false
    }
    func resetPosition() {
        session.dismiss()
        resize()
        show()
    }
    func resetPreviewPosition() {
        detailPlacement.reset(); persistDetailPlacement()
        narrowFrameBeforeExpansion = nil
        positionPreview(animated: true, resetAnchor: true)
    }
    func persistDetailPlacement() {
        if !model.isDemo, let data = try? JSONEncoder().encode(detailPlacement) {
            model.defaults.set(data, forKey: "dock.detail-placement.v1")
        }
    }
    func synchronizeModel() {
        guard !stopped else { return }
        var preferences = model.dockPreferences
        preferences.expanded = true
        preferences.hoverPreview = true
        session.configure(ids: model.servers.map(\.id), preferences: preferences)
        resize()
    }
    func tick() {
        guard !stopped, edge.isVisible else {
            stopTimer()
            return
        }
        if isTrackingBridgeCorridor || session.interaction.hasPendingTransition {
            syncPointerFromCurrentMouseLocation()
        }
        session.tick()
        let focused = session.terminalInputFocused
        if let terminal = presentedTerminal, terminal.host.inputFocused != focused { terminal.host.inputFocused = focused }
        reconcileTimerSchedule()
    }
}
