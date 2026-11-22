import AppKit
import SwiftUI
import SSHMonCore

@MainActor
final class FloatingPanelController: NSObject, NSWindowDelegate {
    let panel: NSPanel
    private let model: HostState
    private var applyingFrame = false
    private(set) var terminalSession: SSHTerminalSession?
    private var openTabs: [SSHTerminalSession] = []
    private(set) var monitorCollapsed = false
    private var terminalWidth = ServerDetailLayout.defaultTerminalWidth
    private var terminalHeight: CGFloat = 680
    static let compactPanelHeight: CGFloat = 204
    let presentation = ServerDetailPresentation()
    private var contentInstalled = false
    var hostStateProvider: ((UUID) -> HostState?)?
    var availableServersProvider: (() -> [ServerDefinition])?
    var createAdditionalTabProvider: ((UUID) -> SSHTerminalSession?)?
    var openServerTabProvider: ((UUID) -> SSHTerminalSession?)?
    var activateTabProvider: ((UUID) -> Void)?
    var removeUnusedTabProvider: ((UUID) -> Void)?
    var onTerminalCollapsed: (() -> Void)?
    var isContentMounted: Bool { contentInstalled }

    init(model: HostState) {
        self.model = model
        let screen = NSScreen.main?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 875)
        let initialFrame = CGRect(x: screen.maxX - model.preferences.width - 22,
                                  y: screen.maxY - 660 - 20, width: model.preferences.width, height: 660)
        panel = MonitorPanel(contentRect: initialFrame, styleMask: [.borderless, .nonactivatingPanel, .resizable], backing: .buffered, defer: false)
        super.init()
        panel.title = model.server.displayName
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.isFloatingPanel = true
        panel.becomesKeyOnlyIfNeeded = true
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.minSize = NSSize(width: 280, height: 170)
        panel.maxSize = NSSize(width: 440, height: 1000)
        panel.delegate = self
        (panel as? FloatingMonitorPanel)?.onInputFocusChanged = { [weak self] _ in
            guard let self, let terminal = self.terminalSession else { return }
            let focused = self.panel.isKeyWindow && terminal.terminal.ownsInputResponder
            guard terminal.inputFocused != focused else { return }
            terminal.inputFocused = focused
        }
        if !model.isDemo, let saved = UserDefaults.standard.string(forKey: "panel.frame.\(model.server.id).v1") {
            panel.setFrame(NSRectFromString(saved), display: false)
        }
        applyPreferences()
        NotificationCenter.default.addObserver(self, selector: #selector(screensChanged), name: NSApplication.didChangeScreenParametersNotification, object: nil)
    }

    func show() {
        applyPreferences()
        renderContent()
        terminalSession?.isPresented = true
        panel.orderFrontRegardless()
    }
    func hide() {
        presentation.finish()
        terminalSession?.isPresented = false
        terminalSession?.inputFocused = false
        panel.orderOut(nil)
        if terminalSession == nil, contentInstalled {
            panel.contentView = NSView(frame: .zero)
            contentInstalled = false
        }
    }
    func toggle() { panel.isVisible ? hide() : show() }

    func applyPreferences(animated: Bool = false) {
        let activeState = terminalSession.flatMap { hostStateProvider?($0.server.id) } ?? model
        panel.hidesOnDeactivate = false
        panel.appearance = activeState.preferences.appearance.nativeAppearance
        if terminalSession != nil {
            panel.isFloatingPanel = false
            panel.level = .normal
        } else {
            panel.isFloatingPanel = activeState.preferences.alwaysOnTop
            panel.level = activeState.preferences.alwaysOnTop ? .floating : .normal
        }
        panel.collectionBehavior = (activeState.preferences.allSpaces || terminalSession != nil)
            ? [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary]
            : [.stationary, .fullScreenAuxiliary]
        panel.ignoresMouseEvents = activeState.preferences.clickThrough && terminalSession == nil
        panel.alphaValue = activeState.preferences.opacity
        let oldFrame = panel.frame
        let isCompactOnly = terminalSession == nil && activeState.preferences.compact
        let visibleCount = activeState.preferences.moduleOrder.filter { !activeState.preferences.hiddenModules.contains($0) }.count
        let height: CGFloat = terminalSession != nil
            ? terminalHeight
            : (isCompactOnly ? Self.compactPanelHeight : min(740, max(190, CGFloat(visibleCount) * 95 + 90)))
        let screen = MonitorScreenGeometry.visibleFrame(for: panel)
        let effectiveCollapsed = terminalSession != nil && monitorCollapsed
        let size = ServerDetailLayout.size(monitorWidth: activeState.preferences.width, terminalExpanded: terminalSession != nil,
            monitorCollapsed: effectiveCollapsed, terminalWidth: terminalWidth, height: height, screen: screen.size)
        let columnWidth = ServerDetailLayout.monitorColumnWidth(activeState.preferences.width, terminalExpanded: terminalSession != nil, monitorCollapsed: effectiveCollapsed)
        let desired = CGRect(x: oldFrame.minX, y: oldFrame.maxY - size.height, width: size.width, height: size.height)
        let targetFrame = PanelLayout.reachableFrame(desired, visibleFrames: MonitorScreenGeometry.visibleFrames)
        let minSize: NSSize
        let maxSize: NSSize
        if terminalSession != nil {
            let minWidth = effectiveCollapsed ? ServerDetailLayout.minimumTerminalWidth : columnWidth + 401
            minSize = NSSize(width: minWidth, height: 280)
            maxSize = NSSize(width: screen.width, height: 1000)
        } else if isCompactOnly {
            minSize = NSSize(width: 280, height: Self.compactPanelHeight)
            maxSize = NSSize(width: 440, height: Self.compactPanelHeight)
        } else {
            minSize = NSSize(width: 280, height: 190)
            maxSize = NSSize(width: 440, height: 1000)
        }
        applyingFrame = true
        if panel.isVisible || terminalSession != nil { renderContent() }
        presentation.syncWorkspaceContext(
            hostState: activeState,
            openTabs: openTabs,
            availableServers: availableServersProvider?() ?? activeState.servers,
            monitorCollapsed: effectiveCollapsed
        )
        if let terminalSession, !terminalSession.hasStarted || !animated {
            terminalSession.prepareViewport(windowSize: targetFrame.size, monitorWidth: columnWidth)
        }
        presentation.transition(window: panel,
            frame: targetFrame,
            monitorWidth: columnWidth, terminal: terminalSession,
            minimumSize: minSize,
            maximumSize: maxSize, animated: animated)
        applyingFrame = false
    }

    func syncTabs(_ sessions: [SSHTerminalSession], active: SSHTerminalSession) {
        for item in sessions where !openTabs.contains(where: { $0 === item }) {
            openTabs.append(item)
        }
        if !openTabs.contains(where: { $0 === active }) {
            openTabs.append(active)
        }
        terminalSession?.isPresented = false
        terminalSession = active
        active.isPresented = true
    }

    func toggleTerminal(_ session: SSHTerminalSession, initialTabs: [SSHTerminalSession] = []) {
        if terminalSession != nil { collapseTerminal(); return }
        openTabs = initialTabs.isEmpty ? [session] : initialTabs
        if !openTabs.contains(where: { $0 === session }) {
            openTabs.append(session)
        }
        terminalSession = session
        session.isPresented = true
        renderContent()
        if !panel.isVisible { panel.orderFrontRegardless() }
        applyPreferences(animated: true)
        panel.makeKeyAndOrderFront(nil)
        session.activate(in: panel, focus: true)
    }

    func toggleMonitorCollapsed() {
        guard terminalSession != nil else { return }
        monitorCollapsed.toggle()
        applyPreferences(animated: true)
    }

    func selectTab(_ tabID: UUID) {
        guard let target = openTabs.first(where: { $0.id == tabID }) else { return }
        terminalSession?.isPresented = false
        terminalSession?.inputFocused = false
        terminalSession = target
        target.isPresented = true
        activateTabProvider?(target.id)
        applyPreferences(animated: false)
        target.activate(in: panel, focus: true)
    }

    func addSameServerTab() {
        let hostID = terminalSession?.server.id ?? model.server.id
        let created = createAdditionalTabProvider?(hostID)
            ?? SSHTerminalSession(
                instanceNumber: openTabs.filter { $0.server.id == hostID }.count + 1,
                server: terminalSession?.server ?? model.server,
                isDemo: model.isDemo,
                presenter: AuthenticationPresenter()
            )
        if let lastIdx = openTabs.lastIndex(where: { $0.server.id == hostID }) {
            openTabs.insert(created, at: lastIdx + 1)
        } else {
            openTabs.append(created)
        }
        selectTab(created.id)
    }

    func openServerTab(_ serverID: UUID) {
        if let existing = openTabs.first(where: { $0.server.id == serverID }) {
            selectTab(existing.id)
            return
        }
        guard let target = openServerTabProvider?(serverID) else { return }
        openTabs.append(target)
        selectTab(target.id)
    }

    func closeTab(_ tabID: UUID) {
        guard let idx = openTabs.firstIndex(where: { $0.id == tabID }) else { return }
        let removed = openTabs.remove(at: idx)
        removed.isPresented = false
        removed.inputFocused = false
        removeUnusedTabProvider?(tabID)
        if openTabs.isEmpty {
            terminalSession = nil
            monitorCollapsed = false
            panel.makeFirstResponder(nil)
            applyPreferences(animated: true)
            onTerminalCollapsed?()
            return
        }
        if terminalSession?.id == tabID {
            let next = openTabs[min(max(0, idx - 1), openTabs.count - 1)]
            selectTab(next.id)
        } else {
            applyPreferences(animated: false)
        }
    }

    func collapseTerminal() {
        guard let session = terminalSession else { return }
        panel.makeFirstResponder(nil)
        session.isPresented = false; session.inputFocused = false
        for tab in openTabs { tab.isPresented = false; tab.inputFocused = false }
        openTabs.removeAll()
        terminalSession = nil
        monitorCollapsed = false
        applyPreferences(animated: true)
        onTerminalCollapsed?()
    }
    private func renderContent() {
        guard !contentInstalled else { return }
        contentInstalled = true
        let view = ServerDetailWorkspace(
            state: model,
            presentation: presentation,
            connectTerminal: { [weak self] in
                guard let self, let terminal = self.terminalSession else { return }
                terminal.activate(in: self.panel, focus: true)
            },
            collapseTerminal: { [weak self] in self?.collapseTerminal() },
            toggleMonitorCollapsed: { [weak self] in self?.toggleMonitorCollapsed() },
            selectTerminalTab: { [weak self] tabID in self?.selectTab(tabID) },
            closeTerminalTab: { [weak self] tabID in self?.closeTab(tabID) },
            addSameServerTab: { [weak self] in self?.addSameServerTab() },
            openServerTab: { [weak self] serverID in self?.openServerTab(serverID) }
        )
        let hosting = floatingHostingView(rootView: view)
        hosting.sizingOptions = []
        panel.contentView = hosting
    }

    func resetPosition(show: Bool = true) {
        let screen = NSScreen.main?.visibleFrame ?? panel.screen?.visibleFrame ?? panel.frame
        var frame = panel.frame
        frame.origin = CGPoint(x: screen.maxX - frame.width - 22, y: screen.maxY - frame.height - 20)
        panel.setFrame(PanelLayout.clampedFrame(frame, visibleFrames: MonitorScreenGeometry.visibleFrames), display: true)
        persistFrame()
        if show { self.show() }
    }

    func windowDidMove(_ notification: Notification) { persistFrame() }
    func windowWillStartLiveResize(_ notification: Notification) { presentation.finish() }
    func windowDidEndLiveResize(_ notification: Notification) {
        if let terminalSession {
            let activeState = hostStateProvider?(terminalSession.server.id) ?? model
            terminalWidth = ServerDetailLayout.terminalWidthBudget(
                windowWidth: panel.frame.width,
                monitorWidth: activeState.preferences.width,
                monitorCollapsed: monitorCollapsed
            )
            terminalHeight = max(280, panel.frame.height)
            terminalSession.refreshDimensions(); persistFrame(); return
        }
        let width = panel.frame.width
        model.updatePreferences { $0.width = width }
        persistFrame()
    }

    @objc private func screensChanged() {
        presentation.finish()
        panel.setFrame(PanelLayout.clampedFrame(panel.frame, visibleFrames: MonitorScreenGeometry.visibleFrames), display: true)
        persistFrame()
    }

    private func persistFrame() {
        guard !applyingFrame, !presentation.isAnimating, !model.isDemo else { return }
        var frame = panel.frame
        if terminalSession != nil { frame.size.width = model.preferences.width }
        UserDefaults.standard.set(NSStringFromRect(frame), forKey: "panel.frame.\(model.server.id).v1")
    }
    func windowDidResignKey(_ notification: Notification) { terminalSession?.inputFocused = false }

    /// Captures this app's own rendered view only; it never reads other windows.
    func writeSnapshot(to url: URL) throws {
        renderContent()
        guard let view = panel.contentView else { throw SnapshotError.noView }
        view.layoutSubtreeIfNeeded()
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { throw SnapshotError.noView }
        view.cacheDisplay(in: view.bounds, to: rep)
        guard let data = rep.representation(using: .png, properties: [:]) else { throw SnapshotError.noView }
        try data.write(to: url)
    }

    private enum SnapshotError: Error { case noView }
}

private final class MonitorPanel: FloatingMonitorPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}
