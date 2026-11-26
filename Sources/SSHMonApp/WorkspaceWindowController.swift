import AppKit
import SwiftUI
import SSHMonCore

/// Standard macOS top-level window hosting interactive SSH Terminal, SFTP, and Monitor columns.
/// Participates natively in macOS Dock, ⌘+Tab, ⌘+~, Mission Control, Stage Manager, and Fullscreen.
@MainActor
final class WorkspaceWindow: NSWindow {
    var onInputFocusChanged: ((Bool) -> Void)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    override func sendEvent(_ event: NSEvent) {
        defer { onInputFocusChanged?(isKeyWindow && firstResponder is any FloatingDragExcluding) }
        if event.type == .keyDown,
           event.keyCode == 48,
           event.modifierFlags.intersection([.command, .control]).isEmpty,
           let shell = firstResponder as? SSHShellView {
            shell.keyDown(with: event)
            return
        }
        super.sendEvent(event)
    }
}

/// Owns one standard macOS Workspace window containing Monitor + SSH Terminal tabs + SFTP.
/// Closing the window via the red traffic light disconnects all sessions hosted inside it (with
/// confirmation when active sessions exist), while minimizing keeps connections alive in the Dock.
@MainActor
final class WorkspaceWindowController: NSObject, NSWindowDelegate {
    static let sftpWidthDefaultsKey = "workspace.sftpWidth.v1"
    static let monitorWidthDefaultsKey = "workspace.monitorWidth.v1"
    static let monitorCollapsedDefaultsKey = "workspace.monitorCollapsed.v1"
    static let windowFrameDefaultsKey = "workspace.window.frame.v1"

    let id = UUID()
    let window: WorkspaceWindow
    private unowned let model: AppModel

    private(set) var currentHostID: UUID
    private(set) var openTabs: [SSHTerminalSession] = []
    private(set) var terminalSession: SSHTerminalSession?
    private(set) var sftpSession: SSHSFTPSession?
    private(set) var monitorCollapsed = false
    private(set) var customMonitorWidth: CGFloat?
    private(set) var sftpWidth = ServerDetailLayout.defaultSFTPWidth

    private var terminalWidth = ServerDetailLayout.defaultTerminalWidth
    private var windowHeight: CGFloat = 700
    private var applyingFrame = false
    private var isForceClosing = false
    private var hasCleanedUp = false
    private var contentInstalled = false

    let presentation = ServerDetailPresentation()

    var onDidClose: ((WorkspaceWindowController) -> Void)?
    var onWindowStateChanged: ((_ activate: Bool) -> Void)?

    var isOpenInDock: Bool { window.isVisible || window.isMiniaturized }
    var openTerminalHostIDs: Set<UUID> { Set(openTabs.map(\.server.id)) }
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

    func hasOpenTab(_ tabID: UUID) -> Bool {
        openTabs.contains(where: { $0.id == tabID }) || terminalSession?.id == tabID
    }

    func containsHost(_ hostID: UUID) -> Bool {
        currentHostID == hostID
            || openTabs.contains(where: { $0.server.id == hostID })
            || sftpSession?.server.id == hostID
    }

    func applyAppearance(_ appearance: PanelAppearance) {
        window.appearance = appearance.nativeAppearance
        for tab in openTabs {
            tab.splitContainer.refreshAllPaneAppearances()
        }
    }

    // MARK: - Open / Merge Terminal & SFTP

    func openTerminal(for hostID: UUID, session explicitSession: SSHTerminalSession? = nil, focus: Bool = true) {
        guard model.states[hostID] != nil else { return }
        hasCleanedUp = false
        isForceClosing = false

        let target: SSHTerminalSession
        if let explicitSession {
            target = explicitSession
            if !openTabs.contains(where: { $0.id == explicitSession.id }) {
                openTabs.append(explicitSession)
            }
        } else if let existingInWindow = openTabs.first(where: { $0.id == model.activeTerminalByHost[hostID] && $0.server.id == hostID })
            ?? openTabs.first(where: { $0.server.id == hostID }) {
            target = existingInWindow
        } else if let created = model.obtainTerminalSessionForWorkspace(hostID: hostID, in: self) {
            target = created
            if !openTabs.contains(where: { $0.id == target.id }) {
                openTabs.append(target)
            }
        } else {
            return
        }

        currentHostID = hostID
        terminalSession?.isPresented = false
        terminalSession?.splitContainer.syncInputFocus(windowIsKey: false)
        terminalSession = target
        target.isPresented = true
        model.setActiveTerminalTab(target.id)

        if sftpSession != nil, sftpSession?.server.id != hostID,
           let nextSFTP = model.sftpSession(for: hostID) {
            sftpSession?.isPresented = false
            sftpSession = nextSFTP
            nextSFTP.isPresented = true
            nextSFTP.activate()
        }

        presentWindow(focusTerminal: false)
        target.activate(in: window, focus: focus)
        window.contentView?.layoutSubtreeIfNeeded()
        if focus {
            let focusTarget = target.splitContainer.displaySession
            window.makeFirstResponder(focusTarget.terminal)
        }
    }

    func openSFTP(for hostID: UUID, session explicitSession: SSHSFTPSession? = nil, focus: Bool = true) {
        guard model.states[hostID] != nil else { return }
        hasCleanedUp = false
        isForceClosing = false

        guard let resolved = explicitSession ?? model.sftpSession(for: hostID) else { return }
        currentHostID = hostID
        sftpSession?.isPresented = false
        sftpSession = resolved
        resolved.isPresented = true

        if let hostTab = openTabs.first(where: { $0.id == model.activeTerminalByHost[hostID] && $0.server.id == hostID })
            ?? openTabs.first(where: { $0.server.id == hostID }) {
            terminalSession?.isPresented = false
            terminalSession?.splitContainer.syncInputFocus(windowIsKey: false)
            terminalSession = hostTab
            hostTab.isPresented = true
            model.setActiveTerminalTab(hostTab.id)
        }

        presentWindow(focusTerminal: false)
        resolved.activate()
    }

    func selectTab(_ tabID: UUID) {
        guard let target = openTabs.first(where: { $0.id == tabID }) else { return }
        currentHostID = target.server.id
        terminalSession?.isPresented = false
        terminalSession?.splitContainer.syncInputFocus(windowIsKey: false)
        terminalSession = target
        target.isPresented = true
        model.setActiveTerminalTab(target.id)

        if sftpSession != nil, sftpSession?.server.id != target.server.id,
           let switchedSFTP = model.sftpSession(for: target.server.id) {
            sftpSession?.isPresented = false
            sftpSession = switchedSFTP
            switchedSFTP.isPresented = true
            switchedSFTP.activate()
        }

        syncWorkspaceUI(animated: false)
        target.activate(in: window, focus: true)
    }

    func addSameServerTab(initialDirectory: String? = nil) {
        let hostID = terminalSession?.server.id ?? currentHostID
        guard let created = model.createAdditionalTerminalSession(for: hostID) else { return }
        if let initialDirectory, !initialDirectory.isEmpty {
            created.queueInitialDirectory(initialDirectory)
        }
        if let lastIdx = openTabs.lastIndex(where: { $0.server.id == hostID }) {
            openTabs.insert(created, at: lastIdx + 1)
        } else {
            openTabs.append(created)
        }
        selectTab(created.id)
    }

    func openTabInCurrentDirectory(from sourceTabID: UUID) {
        let sourceTab = openTabs.first(where: { $0.id == sourceTabID }) ?? terminalSession
        let hostID = sourceTab?.server.id ?? currentHostID
        guard let created = model.createAdditionalTerminalSession(for: hostID) else { return }
        if let dir = sourceTab?.currentWorkingDirectoryForNewTab {
            created.queueInitialDirectory(dir)
        }
        if let sourceIdx = openTabs.firstIndex(where: { $0.id == sourceTabID }) {
            openTabs.insert(created, at: sourceIdx + 1)
        } else if let lastIdx = openTabs.lastIndex(where: { $0.server.id == hostID }) {
            openTabs.insert(created, at: lastIdx + 1)
        } else {
            openTabs.append(created)
        }
        selectTab(created.id)
    }

    func openServerTab(_ serverID: UUID) {
        openTerminal(for: serverID, focus: true)
    }

    func stepTab(by delta: Int) {
        guard openTabs.count > 1 else { return }
        let currentIdx = terminalSession.flatMap { active in openTabs.firstIndex(where: { $0.id == active.id }) } ?? 0
        let nextIdx = (currentIdx + delta % openTabs.count + openTabs.count) % openTabs.count
        let target = openTabs[nextIdx]
        target.splitContainer.markAllRead()
        selectTab(target.id)
    }

    func selectTabAtShortcutIndex(_ oneBased: Int) {
        guard !openTabs.isEmpty, (1...9).contains(oneBased) else { return }
        let targetIdx = oneBased == 9 ? (openTabs.count - 1) : (oneBased - 1)
        guard openTabs.indices.contains(targetIdx) else { return }
        let target = openTabs[targetIdx]
        target.splitContainer.markAllRead()
        selectTab(target.id)
    }

    func toggleSFTP() {
        if sftpSession != nil {
            collapseSFTP()
        } else {
            openSFTP(for: terminalSession?.server.id ?? currentHostID)
        }
    }

    func toggleMonitorCollapsed() {
        guard terminalSession != nil || sftpSession != nil else { return }
        monitorCollapsed.toggle()
        persistColumnLayout()
        syncWorkspaceUI(animated: false)
    }

    func applyAdjustedColumnWidths(monitor nextMonitor: CGFloat?, sftp nextSFTP: CGFloat?) {
        var changed = false
        if !monitorCollapsed, let nextMonitor, nextMonitor >= 210 {
            let clamped = min(440, nextMonitor)
            if customMonitorWidth != clamped {
                customMonitorWidth = clamped
                changed = true
            }
        }
        if let nextSFTP, nextSFTP >= ServerDetailLayout.minimumSFTPWidth {
            if sftpWidth != nextSFTP {
                sftpWidth = nextSFTP
                changed = true
            }
        }
        if changed {
            persistColumnLayout()
        }
    }

    private func persistColumnLayout() {
        guard !model.isDemo else { return }
        model.defaults.set(Double(sftpWidth), forKey: Self.sftpWidthDefaultsKey)
        if let customMonitorWidth {
            model.defaults.set(Double(customMonitorWidth), forKey: Self.monitorWidthDefaultsKey)
        } else {
            model.defaults.removeObject(forKey: Self.monitorWidthDefaultsKey)
        }
        model.defaults.set(monitorCollapsed, forKey: Self.monitorCollapsedDefaultsKey)
    }

    func closeTab(_ tabID: UUID) {
        guard let idx = openTabs.firstIndex(where: { $0.id == tabID }) else { return }
        let removed = openTabs.remove(at: idx)
        removed.isPresented = false
        removed.inputFocused = false
        removed.stop()
        model.removeIdleDuplicateSessionIfUnused(tabID)

        if openTabs.isEmpty {
            terminalSession = nil
            window.makeFirstResponder(nil)
            if sftpSession != nil {
                syncWorkspaceUI(animated: false)
            } else {
                forceCloseAndDisconnect()
            }
            return
        }
        if terminalSession?.id == tabID {
            let next = openTabs[min(max(0, idx - 1), openTabs.count - 1)]
            selectTab(next.id)
        } else {
            syncWorkspaceUI(animated: false)
        }
    }

    func collapseTerminal() {
        if sftpSession != nil {
            // SFTP remains active: disconnect/hide terminal tabs or keep SFTP open
            for tab in openTabs {
                tab.isPresented = false
                tab.splitContainer.syncInputFocus(windowIsKey: false)
            }
            terminalSession = nil
            window.makeFirstResponder(nil)
            syncWorkspaceUI(animated: false)
        } else {
            // Terminal-only workspace: minimize to macOS Dock keeping sessions alive!
            window.miniaturize(nil)
        }
    }

    func collapseSFTP() {
        guard let session = sftpSession else { return }
        session.isPresented = false
        sftpSession = nil
        if terminalSession == nil && openTabs.isEmpty {
            forceCloseAndDisconnect()
        } else {
            syncWorkspaceUI(animated: false)
        }
    }

    func removeHostSessions(_ hostID: UUID) {
        let removedTabs = openTabs.filter { $0.server.id == hostID }
        openTabs.removeAll { $0.server.id == hostID }
        for tab in removedTabs {
            tab.isPresented = false
            tab.splitContainer.syncInputFocus(windowIsKey: false)
        }
        if terminalSession?.server.id == hostID {
            terminalSession = openTabs.last
            if let next = terminalSession {
                currentHostID = next.server.id
                next.isPresented = true
            }
        }
        if sftpSession?.server.id == hostID {
            sftpSession?.isPresented = false
            sftpSession = nil
        }
        if openTabs.isEmpty && sftpSession == nil {
            forceCloseAndDisconnect()
        } else {
            syncWorkspaceUI(animated: false)
        }
    }

    func bringToFront() {
        if window.isMiniaturized {
            window.deminiaturize(nil)
        }
        window.makeKeyAndOrderFront(nil)
        onWindowStateChanged?(true)
        if let terminalSession {
            let focusTarget = terminalSession.splitContainer.displaySession
            window.makeFirstResponder(focusTarget.terminal)
        }
    }

    /// Closes this standard window immediately and disconnects all terminal sessions owned by it.
    func forceCloseAndDisconnect() {
        isForceClosing = true
        cleanupOwnedSessions()
        if window.isVisible || window.isMiniaturized {
            window.close()
        } else {
            onDidClose?(self)
            onWindowStateChanged?(false)
        }
    }

    private func cleanupOwnedSessions() {
        guard !hasCleanedUp else { return }
        hasCleanedUp = true
        presentation.finish()
        let tabsToClose = openTabs
        openTabs.removeAll()
        terminalSession = nil
        for tab in tabsToClose {
            tab.isPresented = false
            tab.inputFocused = false
            tab.stop()
            model.removeIdleDuplicateSessionIfUnused(tab.id)
        }
        if let sftp = sftpSession {
            sftp.isPresented = false
            sftpSession = nil
        }
        model.notifyWorkspaceSessionsChanged()
    }

    // MARK: - Presentation & Layout

    private func presentWindow(focusTerminal: Bool) {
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

    private func renderContentIfNeeded() {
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
                terminal.activate(in: self.window, focus: true)
            },
            collapseTerminal: { [weak self] in self?.collapseTerminal() },
            toggleSFTP: { [weak self] in self?.toggleSFTP() },
            collapseSFTP: { [weak self] in self?.collapseSFTP() },
            toggleMonitorCollapsed: { [weak self] in self?.toggleMonitorCollapsed() },
            selectTerminalTab: { [weak self] tabID in self?.selectTab(tabID) },
            closeTerminalTab: { [weak self] tabID in self?.closeTab(tabID) },
            addSameServerTab: { [weak self] in self?.addSameServerTab() },
            openTabInCurrentDirectory: { [weak self] tabID in self?.openTabInCurrentDirectory(from: tabID) },
            openServerTab: { [weak self] serverID in self?.openServerTab(serverID) },
            onColumnWidthsAdjusted: { [weak self] nextMonitor, nextSFTP in
                self?.applyAdjustedColumnWidths(monitor: nextMonitor, sftp: nextSFTP)
            }
        )
        let hosting = NSHostingView(rootView: view.ignoresSafeArea(.container, edges: .top))
        hosting.safeAreaRegions = []
        hosting.sizingOptions = []
        hosting.frame = NSRect(origin: .zero, size: window.frame.size)
        hosting.autoresizingMask = [.width, .height]
        window.contentView = hosting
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
                closeTab: { [weak self] tabID in self?.closeTab(tabID) },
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

    private func updateWindowTitle() {
        let hostTitle = model.states[currentHostID].map { cleanLabel($0.title) } ?? "终端工作台"
        if openTabs.count > 1 {
            window.title = "\(hostTitle)（\(openTabs.count) 个标签）— SSH Mon"
        } else if terminalSession != nil && sftpSession != nil {
            window.title = "\(hostTitle) · 终端与 SFTP — SSH Mon"
        } else if sftpSession != nil {
            window.title = "\(hostTitle) · SFTP — SSH Mon"
        } else {
            window.title = "\(hostTitle) — SSH Mon"
        }
    }

    // MARK: - NSWindowDelegate

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if isForceClosing {
            return true
        }
        let activeCount = openTabs.reduce(0) { $0 + $1.splitContainer.activeConnectionCount }
        guard activeCount > 0 else {
            cleanupOwnedSessions()
            return true
        }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "关闭工作台并断开 \(activeCount) 个活跃连接？"
        alert.informativeText = "关闭此窗口将断开窗口内所有终端会话。如需暂时隐藏并保持连接，请点击左上角黄色按钮最小化到程序坞。"
        let closeButton = alert.addButton(withTitle: "断开并关闭")
        closeButton.hasDestructiveAction = true
        alert.addButton(withTitle: "取消")
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self, response == .alertFirstButtonReturn else { return }
            self.forceCloseAndDisconnect()
        }
        return false
    }

    func windowWillClose(_ notification: Notification) {
        cleanupOwnedSessions()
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
        terminalSession?.splitContainer.syncInputFocus(windowIsKey: true)
    }

    func windowDidResignKey(_ notification: Notification) {
        terminalSession?.splitContainer.syncInputFocus(windowIsKey: false)
    }

    func windowDidMove(_ notification: Notification) {
        persistFrame()
    }

    func windowDidEndLiveResize(_ notification: Notification) {
        guard let activeState = model.states[currentHostID] else { return }
        let baseMonitorWidth = customMonitorWidth ?? activeState.preferences.width
        if let terminalSession {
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

    private func persistFrame() {
        guard !applyingFrame, !model.isDemo else { return }
        model.defaults.set(NSStringFromRect(window.frame), forKey: Self.windowFrameDefaultsKey)
    }
}
