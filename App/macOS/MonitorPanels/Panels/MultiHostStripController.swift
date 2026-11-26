import AppKit
import Observation
import SwiftUI
import SSHMonCore

@MainActor
final class MultiHostStripController: NSObject, NSWindowDelegate {
    let panel: DockPanel
    let preview = DockPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel, .resizable], backing: .buffered, defer: false)
    unowned let model: AppModel
    let session: MonitorDockSession
    enum ScheduledTimerMode: Equatable {
        case none
        case transition
        case carousel(TimeInterval)
    }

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
    var timerMode: ScheduledTimerMode = .none
    var isTrackingBridgeCorridor = false
    var suspended = false

    var hasActiveTimerForTesting: Bool { cleanup.hasTimer }
    var activeTimerIntervalForTesting: TimeInterval? {
        guard cleanup.hasTimer else { return nil }
        switch timerMode {
        case .none: return nil
        case .transition: return 0.05
        case .carousel(let dueIn): return dueIn
        }
    }
    var stopped = false
    var sizing = false
    var detailPlacement = FloatingDetailPlacement()
    var draggingPreview = false
    var hostIDs: [UUID] = []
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
        let size = MonitorDockLayout.size(expanded: model.dockPreferences.expanded, hostCount: model.servers.count, screen: screen.size)
        let initial = CGRect(x: screen.maxX - size.width - 24, y: screen.minY + 24, width: size.width, height: size.height)
        panel = DockPanel(contentRect: initial, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        super.init()
        for window in [panel, preview] {
            window.hidesOnDeactivate = false; window.isReleasedWhenClosed = false
            window.isFloatingPanel = true; window.becomesKeyOnlyIfNeeded = true
            window.level = .floating; window.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary]
            window.isOpaque = false; window.backgroundColor = .clear; window.hasShadow = true; window.delegate = self
            window.onEscape = { [weak self] in
                guard let self, !self.session.workspaceExpanded else { return }
                self.session.dismiss()
                self.panel.makeKeyAndOrderFront(nil)
                self.panel.makeFirstResponder(nil)
            }
        }
        preview.level = NSWindow.Level(rawValue: panel.level.rawValue + 1)
        panel.title = "多服务器监控坞"; preview.title = "服务器详情"
        panel.onStep = { [weak self] delta in self?.session.step(delta) }
        panel.allowsScrollSwitching = { [weak self] in !(self?.session.preferences.expanded ?? true) }
        panel.onOpen = { [weak self] in if let id = self?.session.currentID { self?.session.open(id) } }
        let hosting = floatingHostingView(rootView: MonitorDockView(model: model, session: session),
            drag: { [weak self] moving in
                guard let self else { return }
                self.session.drag(moving, dismissPreview: !self.session.workspaceExpanded)
                if !moving { self.persist(); self.updateDemoPositionTitle() }
            })
        hosting.sizingOptions = []
        let dockTrackingContainer = DockTrackingHostView(frame: NSRect(origin: .zero, size: initial.size))
        hosting.frame = dockTrackingContainer.bounds
        hosting.autoresizingMask = [.width, .height]
        dockTrackingContainer.addSubview(hosting)
        dockTrackingContainer.onMousePresenceChanged = { [weak self] entered in
            self?.handleSurfaceTrackingChanged(isDock: true, entered: entered)
        }
        panel.contentView = dockTrackingContainer
        if !model.isDemo, let saved = UserDefaults.standard.string(forKey: "dock.frame.v2") {
            let old = NSRectFromString(saved)
            panel.setFrameOrigin(CGPoint(x: old.maxX - size.width, y: old.minY))
        }
        if !model.isDemo, let data = UserDefaults.standard.data(forKey: "dock.detail-placement.v1"),
           let saved = try? JSONDecoder().decode(FloatingDetailPlacement.self, from: data) { detailPlacement = saved }
        let wsObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] notification in
                guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                      app.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return }
                MainActor.assumeIsolated { self?.applicationActivated(processIdentifier: app.processIdentifier) }
            }
        session.changedPreview = { [weak self] in self?.renderPreview(); self?.reconcileTimerSchedule() }
        session.changedWorkspace = { [weak self] in self?.renderPreview(); self?.reconcileTimerSchedule() }
        session.didPublishInteraction = { [weak self] in self?.reconcileTimerSchedule() }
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
            if terminal.inputFocused != focused { terminal.inputFocused = focused }
            self.session.refreshTerminalFocus()
        }
        session.resetDockPosition = { [weak self] in self?.resetPosition() }
        session.changedFilter = { [weak self] in self?.resize() }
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
                Task { @MainActor in self?.resize(); self?.persist() }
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
        panel.orderFrontRegardless()
        updateDemoPositionTitle()
        guard !suspended else { return }
        syncPointerFromCurrentMouseLocation()
        session.interactionClockReset()
        reconcileTimerSchedule()
    }
    func hide() {
        stopTimer()
        isTrackingBridgeCorridor = false
        session.dismiss(); preview.orderOut(nil); panel.orderOut(nil)
    }
    func setSuspended(_ value: Bool) {
        guard suspended != value else { return }
        suspended = value
        if value {
            stopTimer()
            isTrackingBridgeCorridor = false
        } else if !stopped, panel.isVisible {
            syncPointerFromCurrentMouseLocation()
            session.interactionClockReset()
            reconcileTimerSchedule()
        }
    }
    func stopTimer() {
        cleanup.setTimer(nil)
        timerMode = .none
    }
    var needsCarouselTimer: Bool {
        guard !session.preferences.expanded,
              session.preferences.carouselEnabled,
              !session.interaction.paused else { return false }
        let rotationCount = session.ids.filter { !session.preferences.rotationExcluded.contains($0) }.count
        return rotationCount > 1
    }
    func reconcileTimerSchedule() {
        guard !stopped, !suspended, panel.isVisible else {
            stopTimer()
            return
        }
        if session.interaction.hasPendingTransition || isTrackingBridgeCorridor {
            guard !cleanup.hasTimer || timerMode != .transition else { return }
            stopTimer()
            timerMode = .transition
            let next = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.tick() }
            }
            next.tolerance = 0.015
            RunLoop.main.add(next, forMode: .common)
            cleanup.setTimer(next)
            return
        }
        if needsCarouselTimer {
            let now = ProcessInfo.processInfo.systemUptime
            let elapsed = max(0, now - session.interaction.lastAdvance)
            let dueIn = max(0.05, session.preferences.carouselInterval - elapsed)
            if case .carousel(let existingInterval) = timerMode,
               cleanup.hasTimer,
               abs(existingInterval - dueIn) < 0.05 {
                return
            }
            stopTimer()
            timerMode = .carousel(dueIn)
            let next = Timer(timeInterval: dueIn, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.cleanup.setTimer(nil)
                    self.timerMode = .none
                    self.tick()
                }
            }
            next.tolerance = min(0.4, dueIn * 0.1)
            RunLoop.main.add(next, forMode: .common)
            cleanup.setTimer(next)
            return
        }
        stopTimer()
    }
    func handleSurfaceTrackingChanged(isDock: Bool, entered: Bool) {
        guard !stopped, panel.isVisible else { return }
        if entered {
            isTrackingBridgeCorridor = false
            if isDock {
                session.pointer(dock: true)
            } else {
                session.pointer(preview: true)
            }
        } else {
            syncPointerFromCurrentMouseLocation()
        }
        reconcileTimerSchedule()
    }
    func syncPointerFromCurrentMouseLocation() {
        guard !stopped, panel.isVisible else { return }
        let point = NSEvent.mouseLocation
        let dockInside = panel.frame.contains(point)
        var previewInside = preview.isVisible && preview.frame.contains(point)
        if !dockInside && !previewInside && preview.isVisible && (session.interaction.overDock || session.interaction.overPreview) {
            let inBridge = Self.bridgeCorridor(between: panel.frame, and: preview.frame)?.contains(point) == true
            isTrackingBridgeCorridor = inBridge
            previewInside = inBridge
        } else {
            isTrackingBridgeCorridor = false
        }
        if dockInside != session.interaction.overDock || previewInside != session.interaction.overPreview {
            session.pointer(dock: dockInside, preview: previewInside)
        }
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
    func shutdown() {
        stopped = true; hide()
        cleanup.tearDownAll()
        preview.contentView = nil; panel.contentView = nil
    }
    func setOpacity(_ value: Double) { panel.alphaValue = value; preview.alphaValue = value }
    func setAppearance(_ value: PanelAppearance) {
        panel.appearance = value.nativeAppearance
        preview.appearance = value.nativeAppearance
        presentedTerminal?.refreshAppearance()
    }
    func restoreInteraction() { panel.ignoresMouseEvents = false; preview.ignoresMouseEvents = false }
    func resetPosition() {
        session.dismiss()
        let screen = MonitorScreenGeometry.visibleFrame(for: panel)
        panel.setFrameOrigin(CGPoint(x: screen.maxX - panel.frame.width - 24, y: screen.minY + 24))
        resize(); persist(); show()
    }
    func resetPreviewPosition() {
        detailPlacement.reset(); persistDetailPlacement()
        narrowFrameBeforeExpansion = nil
        positionPreview(animated: true, resetAnchor: true)
    }
    func persistDetailPlacement() {
        if !model.isDemo, let data = try? JSONEncoder().encode(detailPlacement) {
            UserDefaults.standard.set(data, forKey: "dock.detail-placement.v1")
        }
    }
    func synchronizeModel() {
        guard !stopped else { return }
        hostIDs = model.servers.map(\.id)
        session.configure(ids: hostIDs, preferences: model.dockPreferences)
        resize()
    }
    func tick() {
        guard !stopped, panel.isVisible else {
            stopTimer()
            return
        }
        if isTrackingBridgeCorridor || session.interaction.hasPendingTransition {
            syncPointerFromCurrentMouseLocation()
        }
        session.tick()
        let focused = session.terminalInputFocused
        if let terminal = presentedTerminal, terminal.inputFocused != focused { terminal.inputFocused = focused }
        reconcileTimerSchedule()
    }
}
