import AppKit
import QuartzCore
import SwiftUI
import SSHMonCore
import SSHMonShared
import SwiftTerm

/// Owns one standard macOS Workspace window containing Monitor + SSH Terminal tabs + SFTP.
/// Closing the window via the red traffic light detaches the UI while keeping background terminal
/// and agent sessions alive (use explicit tab close / stop to terminate a single session).
@MainActor
final class WorkspaceWindowController: NSObject, NSWindowDelegate, MacWindowRenderThreadProviding {
    static let sftpWidthDefaultsKey = "workspace.sftpWidth.v1"
    static let monitorWidthDefaultsKey = "workspace.monitorWidth.v1"
    static let monitorCollapsedDefaultsKey = "workspace.monitorCollapsed.v1"
    static let windowFrameDefaultsKey = "workspace.window.frame.v1"

    let id = UUID()
    let window: WorkspaceWindow
    let renderHost: MacWindowRenderHost
    unowned let model: AppModel

    var currentHostID: UUID
    var openTabs: [SSHTerminalSession] = []
    var terminalSession: SSHTerminalSession?
    var sftpSession: SSHSFTPSession?
    /// D4 Clean Reboot default: monitor column starts collapsed so terminals claim full width;
    /// telemetry remains visible in the compact single-line footer bar.
    var monitorCollapsed = true
    var customMonitorWidth: CGFloat?
    var sftpWidth = ServerDetailLayout.defaultSFTPWidth

    var terminalWidth = ServerDetailLayout.defaultTerminalWidth
    var windowHeight: CGFloat = 700
    var applyingFrame = false
    var isForceClosing = false
    var hasCleanedUp = false
    var contentInstalled = false

    let presentation = ServerDetailPresentation()

    var onDidClose: ((WorkspaceWindowController) -> Void)?
    var onWindowStateChanged: ((_ activate: Bool) -> Void)?
    var closeCheckpointTask: Task<Void, Never>?

    var isOpenInDock: Bool { window.isVisible || window.isMiniaturized }
    var openTerminalHostIDs: Set<UUID> {
        Set(openTabs.flatMap { $0.splitContainer.allServerIDs })
    }
    var openSFTPHostIDs: Set<UUID> {
        if let id = sftpSession?.server.id { return [id] }
        return []
    }
    var hasActiveConnections: Bool {
        openTabs.reduce(0) { $0 + $1.splitContainer.activeConnectionCount } > 0
    }

    init(model: AppModel, initialHostID: UUID, cascadeOffset: CGFloat = 0) {
        self.model = model
        self.currentHostID = initialHostID
        let screen = NSScreen.main?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 875)
        let defaultWidth = min(max(980, screen.width * 0.72), screen.width - 60)
        let defaultHeight = min(max(620, screen.height * 0.78), screen.height - 60)
        var initialRect = CGRect(
            x: screen.midX - defaultWidth / 2 + cascadeOffset,
            y: screen.midY - defaultHeight / 2 - cascadeOffset,
            width: defaultWidth,
            height: defaultHeight
        )
        if !model.isDemo {
            if let savedSFTP = model.defaults.object(forKey: Self.sftpWidthDefaultsKey) as? Double,
               savedSFTP >= Double(ServerDetailLayout.minimumSFTPWidth) {
                self.sftpWidth = CGFloat(savedSFTP)
            }
            if let savedMonitor = model.defaults.object(forKey: Self.monitorWidthDefaultsKey) as? Double,
               savedMonitor >= 210, savedMonitor <= 440 {
                self.customMonitorWidth = CGFloat(savedMonitor)
            }
            if let savedCollapsed = model.defaults.object(forKey: Self.monitorCollapsedDefaultsKey) as? Bool {
                self.monitorCollapsed = savedCollapsed
            }
            if cascadeOffset == 0,
               let saved = model.defaults.string(forKey: Self.windowFrameDefaultsKey) {
                let parsed = NSRectFromString(saved)
                if parsed.width >= 560 && parsed.height >= 360 {
                    initialRect = PanelLayout.reachableFrame(parsed, visibleFrames: MonitorScreenGeometry.visibleFrames)
                }
            }
        }
        windowHeight = initialRect.height

        window = WorkspaceWindow(
            contentRect: initialRect,
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        renderHost = MacWindowRenderHost(window: window, label: "workspace-\(id.uuidString.prefix(8))")
        super.init()
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.titlebarSeparatorStyle = .none
        window.isMovableByWindowBackground = false
        window.isReleasedWhenClosed = false
        window.hidesOnDeactivate = false
        window.level = .normal
        window.collectionBehavior = [.fullScreenPrimary]
        window.appearance = model.appAppearance.nativeAppearance
        window.minSize = NSSize(width: 580, height: 360)
        window.delegate = self
        window.onInputFocusChanged = { [weak self] _ in
            guard let self, let terminalSession = self.terminalSession else { return }
            terminalSession.splitContainer.syncInputFocus(windowIsKey: self.window.isKeyWindow)
        }
        updateWindowTitle()
    }

    // MARK: - MacWindowRenderThreadProviding

    var windowRenderThread: TerminalWindowRenderThread? { renderHost.windowRenderThread }
    var displayMaxRefreshRateHz: Int { renderHost.displayMaxRefreshRateHz }
    func refreshDisplayCadence(for view: NSView) { renderHost.refreshDisplayCadence(for: view) }
    func captureOffscreen(
        surface: TerminalRenderSurface,
        completion: @escaping @Sendable (Result<TerminalOffscreenCaptureResult?, Error>) -> Void
    ) {
        renderHost.captureOffscreen(surface: surface, completion: completion)
    }

    func hasOpenTab(_ tabID: TerminalTabID) -> Bool {
        openTabs.contains(where: { $0.tabID == tabID }) || terminalSession?.tabID == tabID
    }

    func containsHost(_ hostID: UUID) -> Bool {
        currentHostID == hostID
            || openTabs.contains(where: { $0.server.id == hostID || $0.splitContainer.allServerIDs.contains(hostID) })
            || sftpSession?.server.id == hostID
    }

    func applyAppearance(_ appearance: PanelAppearance) {
        window.appearance = appearance.nativeAppearance
        for tab in openTabs {
            tab.splitContainer.refreshAllPaneAppearances()
        }
    }

    // MARK: - Presentation & Layout

    func presentWindow(focusTerminal: Bool) {
        renderContentIfNeeded()
        syncWorkspaceUI(animated: false)
        if window.isMiniaturized {
            window.deminiaturize(nil)
        }
        onWindowStateChanged?(true)
        window.makeKeyAndOrderFront(nil)
        if focusTerminal, let terminalSession {
            let focusTarget = terminalSession.splitContainer.displaySession
            window.makeFirstResponder(focusTarget.terminal)
        }
    }

    func renderContentIfNeeded() {
        guard !contentInstalled, let state = model.states[currentHostID] ?? model.servers.first.flatMap({ model.states[$0.id] }) else {
            return
        }
        contentInstalled = true
        let view = ServerDetailWorkspace(
            state: state,
            presentation: presentation,
            previewActions: nil,
            isStandardWindow: true,
            connectTerminal: { [weak self] in
                guard let self, let terminal = self.terminalSession else { return }
                if terminal.isDemo {
                    terminal.activate(in: self.window, focus: true)
                } else {
                    terminal.splitContainer.displaySession.start(focusOnConnect: true)
                }
            },
            collapseTerminal: { [weak self] in self?.collapseTerminal() },
            toggleSFTP: { [weak self] in self?.toggleSFTP() },
            collapseSFTP: { [weak self] in self?.collapseSFTP() },
            toggleMonitorCollapsed: { [weak self] in self?.toggleMonitorCollapsed() },
            selectTerminalTab: { [weak self] tabID in self?.selectTab(tabID) },
            closeTerminalTab: { [weak self] tabID in self?.requestCloseTab(tabID) },
            addSameServerTab: { [weak self] in self?.addSameServerTab() },
            openTabInCurrentDirectory: { [weak self] tabID in self?.openTabInCurrentDirectory(from: tabID) },
            openServerTab: { [weak self] serverID in self?.openServerTab(serverID) },
            onColumnWidthsAdjusted: { [weak self] nextMonitor, nextSFTP in
                self?.applyAdjustedColumnWidths(monitor: nextMonitor, sftp: nextSFTP)
            }
        )
        let container = NSView(frame: NSRect(origin: .zero, size: window.frame.size))
        container.autoresizesSubviews = true
        let hosting = NSHostingView(rootView: view.ignoresSafeArea(.container, edges: .top)
            .safeAreaInset(edge: .top, spacing: 0) { AirTTYConnectionAttention() }
            .airttyConnectionPrompts()
            .withAppLanguageEnvironment())
        hosting.safeAreaRegions = []
        hosting.sizingOptions = []
        hosting.frame = container.bounds
        hosting.autoresizingMask = [.width, .height]
        container.addSubview(hosting)
        window.contentView = container
    }

    func syncWorkspaceUI(animated: Bool = false) {
        guard let activeState = model.states[currentHostID]
            ?? terminalSession.flatMap({ model.states[$0.server.id] })
            ?? sftpSession.flatMap({ model.states[$0.server.id] }) else { return }

        if let terminalSession {
            SSHTerminalSession.installTabShortcutHandler(
                for: terminalSession,
                tabsProvider: { [weak self] in self?.openTabs ?? [] },
                addSameServerTab: { [weak self] in self?.addSameServerTab() },
                openTabInCurrentDirectory: { [weak self] tabID in self?.openTabInCurrentDirectory(from: tabID) },
                closeTab: { [weak self] tabID in self?.requestCloseTab(tabID) },
                selectTab: { [weak self] tabID in self?.selectTab(tabID) }
            )
        }

        let hasTerminal = terminalSession != nil
        let hasSFTP = sftpSession != nil
        let effectiveCollapsed = (hasTerminal || hasSFTP) && monitorCollapsed
        let baseMonitorWidth = customMonitorWidth ?? activeState.preferences.width
        let columnWidth: CGFloat
        if effectiveCollapsed {
            columnWidth = 0
        } else if (hasTerminal || hasSFTP), let customMonitorWidth {
            columnWidth = customMonitorWidth
        } else {
            columnWidth = ServerDetailLayout.monitorColumnWidth(
                baseMonitorWidth,
                terminalExpanded: hasTerminal,
                monitorCollapsed: effectiveCollapsed,
                sftpExpanded: hasSFTP
            )
        }
        let targetSFTPWidth = ServerDetailLayout.sftpColumnWidth(sftpWidth, sftpExpanded: hasSFTP)
        let minWidth: CGFloat = {
            guard hasTerminal || hasSFTP else { return baseMonitorWidth }
            switch (hasTerminal, hasSFTP) {
            case (true, false):
                return effectiveCollapsed ? ServerDetailLayout.minimumTerminalWidth : (columnWidth + ServerDetailLayout.minimumTerminalWidth + 1)
            case (false, true):
                return effectiveCollapsed ? ServerDetailLayout.minimumSFTPWidth : (columnWidth + ServerDetailLayout.minimumSFTPWidth + 1)
            case (true, true):
                let dividers: CGFloat = effectiveCollapsed ? 1 : 2
                return columnWidth + ServerDetailLayout.minimumTerminalWidth + ServerDetailLayout.minimumSFTPWidth + dividers
            case (false, false):
                return baseMonitorWidth
            }
        }()

        let screen = MonitorScreenGeometry.visibleFrame(for: window)
        var targetFrame = window.frame
        if targetFrame.width < minWidth {
            targetFrame.size.width = min(screen.width, max(minWidth, ServerDetailLayout.size(
                monitorWidth: baseMonitorWidth,
                terminalExpanded: hasTerminal,
                monitorCollapsed: effectiveCollapsed,
                terminalWidth: terminalWidth,
                sftpExpanded: hasSFTP,
                sftpWidth: sftpWidth,
                height: targetFrame.height,
                screen: screen.size
            ).width))
            targetFrame = PanelLayout.reachableFrame(targetFrame, visibleFrames: MonitorScreenGeometry.visibleFrames)
        }

        applyingFrame = true
        window.appearance = model.appAppearance.nativeAppearance
        presentation.prepare(
            terminal: terminalSession,
            monitorWidth: columnWidth,
            hostState: activeState,
            openTabs: openTabs,
            availableServers: model.orderedDockServers,
            monitorCollapsed: effectiveCollapsed,
            sftp: sftpSession,
            sftpWidth: targetSFTPWidth
        )
        window.minSize = NSSize(width: min(minWidth, screen.width), height: 360)
        window.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        if window.frame != targetFrame {
            window.setFrame(targetFrame, display: true, animate: animated)
        }
        if let terminalSession {
            terminalSession.prepareViewport(windowSize: window.frame.size, monitorWidth: columnWidth, sftpWidth: targetSFTPWidth)
        }
        applyingFrame = false

        updateWindowTitle()
        model.notifyWorkspaceSessionsChanged()
        model.refreshDetailVisibility()
    }

    func updateWindowTitle() {
        let lang = AppLanguageStore.shared
        let brand = BrandConstants.displayName
        let hostTitle = model.states[currentHostID].map { cleanLabel($0.title) } ?? lang.tr("终端工作台")
        if openTabs.count > 1 {
            window.title = "\(hostTitle)（\(openTabs.count) 个标签）— \(brand)"
        } else if terminalSession != nil && sftpSession != nil {
            window.title = "\(hostTitle) · 终端与 SFTP — \(brand)"
        } else if sftpSession != nil {
            window.title = "\(hostTitle) · SFTP — \(brand)"
        } else {
            window.title = "\(hostTitle) — \(brand)"
        }
    }

    // MARK: - NSWindowDelegate

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        // Default window close detaches UI without killing live terminal / agent sessions.
        // Explicit termination happens only on per-tab close (`requestCloseTab` / `closeTab`)
        // or `forceCloseAndDisconnect()` during explicit shutdown.
        true
    }

    func windowWillClose(_ notification: Notification) {
        if isForceClosing {
            cleanupOwnedSessions()
        } else {
            detachOwnedSessions()
        }
        renderHost.invalidate()
        onDidClose?(self)
        onWindowStateChanged?(false)
        model.refreshDetailVisibility()
    }

    func windowDidMiniaturize(_ notification: Notification) {
        onWindowStateChanged?(false)
    }

    func windowDidDeminiaturize(_ notification: Notification) {
        onWindowStateChanged?(true)
    }

    func windowDidBecomeKey(_ notification: Notification) {
        TerminalContainer.requestReclaimIfNeeded(in: window.contentView)
        terminalSession?.splitContainer.syncInputFocus(windowIsKey: true)
    }

    func windowDidResignKey(_ notification: Notification) {
        terminalSession?.splitContainer.syncInputFocus(windowIsKey: false)
    }

    func windowDidMove(_ notification: Notification) {
        persistFrame()
    }

    func windowDidResize(_ notification: Notification) {
        guard contentInstalled, !applyingFrame else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        window.contentView?.layoutSubtreeIfNeeded()
        CATransaction.commit()
    }

    func windowDidEndLiveResize(_ notification: Notification) {
        guard let activeState = model.states[currentHostID] else { return }
        let baseMonitorWidth = customMonitorWidth ?? activeState.preferences.width
        if let terminalSession {
            for pane in terminalSession.splitContainer.panes {
                pane.terminal.recomputeLayoutAndCommitIfNeeded(force: true)
            }
            terminalWidth = ServerDetailLayout.terminalWidthBudget(
                windowWidth: window.frame.width,
                monitorWidth: monitorCollapsed ? 0 : baseMonitorWidth,
                monitorCollapsed: monitorCollapsed,
                sftpExpanded: sftpSession != nil,
                sftpWidth: sftpWidth
            )
            terminalSession.splitContainer.refreshAllPaneDimensions()
        } else if sftpSession != nil {
            sftpWidth = ServerDetailLayout.sftpWidthBudget(
                windowWidth: window.frame.width,
                monitorWidth: baseMonitorWidth,
                monitorCollapsed: monitorCollapsed
            )
            persistColumnLayout()
        }
        windowHeight = max(360, window.frame.height)
        persistFrame()
    }

    func persistFrame() {
        guard !applyingFrame, !model.isDemo else { return }
        model.defaults.set(NSStringFromRect(window.frame), forKey: Self.windowFrameDefaultsKey)
        model.persistWorkspaceLayoutManifest()
    }
}
