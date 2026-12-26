import AppKit
import Observation
import os
import SwiftUI
import SSHMonCore
import SwiftTerm

@MainActor
final class MultiHostStripController: NSObject, NSWindowDelegate, MacWindowRenderThreadProviding {
    let panel: DockPanel
    let preview = DockPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel, .resizable], backing: .buffered, defer: false)
    let renderHost: MacWindowRenderHost
    unowned let model: AppModel
    let environment: any MonitorDockEnvironment
    let session: MonitorDockSession
    lazy var edge = MonitorDockEdgeController(dock: self)

    private final class CleanupBox: Sendable {
        private struct State {
            var systemEvents: MonitorDockCancellationHandle?
            var timer: MonitorDockCancellationHandle?
        }

        private let state = OSAllocatedUnfairLock(initialState: State())

        var hasTimer: Bool { state.withLock { $0.timer != nil } }

        func setTimer(_ next: MonitorDockCancellationHandle?) {
            let old = state.withLock { current -> MonitorDockCancellationHandle? in
                let previous = current.timer
                current.timer = next
                return previous
            }
            old?.cancel()
        }

        func setSystemEvents(_ next: MonitorDockCancellationHandle?) {
            let old = state.withLock { current -> MonitorDockCancellationHandle? in
                let previous = current.systemEvents
                current.systemEvents = next
                return previous
            }
            old?.cancel()
        }

        func tearDownAll() {
            let (events, activeTimer) = state.withLock { current -> (MonitorDockCancellationHandle?, MonitorDockCancellationHandle?) in
                defer {
                    current.systemEvents = nil
                    current.timer = nil
                }
                return (current.systemEvents, current.timer)
            }
            events?.cancel()
            activeTimer?.cancel()
        }
    }

    private enum TimerSchedule: Equatable {
        case bridgePolling
        case transition(deadline: TimeInterval)
    }

    private let cleanup = CleanupBox()
    private var activeTimerSchedule: TimerSchedule?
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

    init(model: AppModel, environment: any MonitorDockEnvironment = LiveMonitorDockEnvironment()) {
        self.model = model
        self.environment = environment
        session = MonitorDockSession(model: model, clock: { environment.currentTime })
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
        cleanup.setSystemEvents(environment.observeSystemEvents { [weak self] event in
            self?.handleSystemEvent(event)
        })
        setOpacity(model.stripOpacity); setAppearance(model.stripAppearance); resize()
    }

    private func handleSystemEvent(_ event: MonitorDockSystemEvent) {
        guard !stopped else { return }
        switch event {
        case .otherApplicationActivated(let pid):
            applicationActivated(processIdentifier: pid)
        case .mouseDown(let window):
            closeIfOutside(window: window)
        case .screenParametersChanged:
            resize()
        case .menuTrackingChanged(let open):
            session.setMenuOpen(open)
        }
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

    func stopTimer() {
        activeTimerSchedule = nil
        cleanup.setTimer(nil)
    }

    func reconcileTimerSchedule() {
        guard !stopped, !suspended, edge.isVisible else {
            stopTimer()
            return
        }
        if isTrackingBridgeCorridor {
            guard activeTimerSchedule != .bridgePolling || !cleanup.hasTimer else { return }
            activeTimerSchedule = .bridgePolling
            cleanup.setTimer(environment.scheduleRepeating(interval: 0.05, tolerance: 0.015) { [weak self] in
                self?.tick()
            })
            return
        }
        if let deadline = session.interaction.nextTransitionTime {
            let target = TimerSchedule.transition(deadline: deadline)
            guard activeTimerSchedule != target || !cleanup.hasTimer else { return }
            activeTimerSchedule = target
            let delay = max(0, deadline - environment.currentTime)
            cleanup.setTimer(environment.schedule(after: delay) { [weak self] in
                guard let self else { return }
                self.stopTimer()
                self.tick()
            })
            return
        }
        stopTimer()
    }

    func syncPointerFromCurrentMouseLocation() {
        guard !stopped, edge.isVisible else { return }
        let point = environment.pointerLocation()
        let wasTrackingBridge = isTrackingBridgeCorridor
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
        } else if wasTrackingBridge != isTrackingBridgeCorridor {
            reconcileTimerSchedule()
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
