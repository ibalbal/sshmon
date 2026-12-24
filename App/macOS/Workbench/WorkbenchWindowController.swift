import AppKit
import QuartzCore
import SSHMonCore
import SSHMonShared
import SwiftTerm
import SwiftUI

/// Primary (and multi-window `⌘N`) `.regular` macOS `WorkbenchWindow` hosting the unified
/// `Sidebar | MainStage | Inspector` container (`WorkbenchRootView`).
///
/// Closing the window detaches the UI without calling `tab.stop()` so background terminal
/// and agent sessions stay alive and reattach immediately when reopened from Dock / menu bar.
@MainActor
final class WorkbenchWindowController: NSObject, NSWindowDelegate, MacWindowRenderThreadProviding {
    static let windowFrameDefaultsKey = "workbench.window.frame.v1"

    let id = UUID()
    let window: WorkspaceWindow
    let renderHost: MacWindowRenderHost
    let state: WorkbenchState
    weak var model: AppModel?
    var onDidClose: ((WorkbenchWindowController) -> Void)?
    private(set) var closeCheckpointTask: Task<Void, Never>?
    private var contentInstalled = false

    init(model: AppModel, cascadeOffset: CGFloat = 0) {
        self.model = model
        let resolvedState = WorkbenchState(app: model.workbenchApp)
        self.state = resolvedState
        resolvedState.loadPersistedLayoutIfNeeded(from: model.defaults, isDemo: model.isDemo)

        let screen = NSScreen.main?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 875)
        let defaultWidth = min(max(1100, screen.width * 0.78), screen.width - 48)
        let defaultHeight = min(max(680, screen.height * 0.80), screen.height - 48)
        var initialRect = CGRect(
            x: screen.midX - defaultWidth / 2 + cascadeOffset,
            y: screen.midY - defaultHeight / 2 - cascadeOffset,
            width: defaultWidth,
            height: defaultHeight
        )
        if !model.isDemo, cascadeOffset == 0,
           let saved = model.defaults.string(forKey: Self.windowFrameDefaultsKey) {
            let parsed = NSRectFromString(saved)
            if parsed.width >= WorkbenchLayoutMetrics.minimumWindowWidth,
               parsed.height >= WorkbenchLayoutMetrics.minimumWindowHeight {
                initialRect = PanelLayout.reachableFrame(parsed, visibleFrames: MonitorScreenGeometry.visibleFrames)
            }
        }

        window = WorkspaceWindow(
            contentRect: initialRect,
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        renderHost = MacWindowRenderHost(window: window, label: "workbench-\(id.uuidString.prefix(8))")
        super.init()
        resolvedState.lastWindowWidth = initialRect.width
        resolvedState.isFullScreen = window.styleMask.contains(.fullScreen)
        window.title = BrandConstants.displayName
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.titlebarSeparatorStyle = .none
        window.isMovableByWindowBackground = false
        window.isReleasedWhenClosed = false
        window.hidesOnDeactivate = false
        window.level = .normal
        window.collectionBehavior = [.fullScreenPrimary]
        window.appearance = model.appAppearance.nativeAppearance
        window.minSize = NSSize(
            width: WorkbenchLayoutMetrics.minimumWindowWidth,
            height: WorkbenchLayoutMetrics.minimumWindowHeight
        )
        window.delegate = self
        window.onInputFocusChanged = { [weak self] _ in
            self?.syncActiveTerminalInputFocus()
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

    var isOpenInDock: Bool {
        window.isVisible || window.isMiniaturized
    }

    func present(focus: Bool) {
        guard let model else { return }
        model.installDefaultWorkbenchHooksIfNeeded()
        model.workbenchBrokerCoordinator.start()
        installContentIfNeeded()
        window.appearance = model.appAppearance.nativeAppearance
        state.isFullScreen = window.styleMask.contains(.fullScreen)
        state.lastWindowWidth = window.frame.width
        if window.isMiniaturized {
            window.deminiaturize(nil)
        }
        updateWindowTitle()
        model.standardWindowsDidChange?(focus)
        if focus {
            window.makeKeyAndOrderFront(nil)
        } else {
            window.orderFront(nil)
        }
        window.contentView?.layoutSubtreeIfNeeded()
        switch model.resolveWorkbenchStage(in: state).terminal {
        case .remote(let remoteID, _):
            model.session(byTabID: remoteID)?.rebindPresentedSurfaceIfNeeded()
            model.session(byTabID: remoteID)?.attachIfDeferred()
            model.syncWorkbenchPresentedRemoteSession(
                to: remoteID,
                in: state,
                activateIn: window,
                focus: focus
            )
            window.contentView?.layoutSubtreeIfNeeded()
            model.session(byTabID: remoteID)?.refreshDimensions()
        case .local(let localID, _):
            if let tab = model.workbenchApp.localTabs[localID] {
                for pane in tab.panes {
                    pane.rebindPresentedSurfaceIfNeeded()
                    pane.attachIfDeferred()
                }
                if focus { tab.displaySession.focus(in: window) }
            }
        case nil:
            break
        }
        if state.companionVisible, state.companionTab == .files, model.states[state.selectedNodeID] != nil {
            model.ensureWorkbenchSFTPSessionPresented(for: state.selectedNodeID, in: state)
        }
        syncActiveTerminalInputFocus()
        model.notifyWorkspaceSessionsChanged()
        model.refreshDetailVisibility()
    }

    func bringToFront() {
        present(focus: true)
    }

    func applyAppearance(_ appearance: PanelAppearance) {
        window.appearance = appearance.nativeAppearance
    }

    func updateWindowTitle() {
        guard let model else {
            window.title = BrandConstants.displayName
            return
        }
        let stage = model.resolveWorkbenchStage(in: state)
        if let botID = stage.botID,
           let bot = model.workbenchBotStore.bot(id: botID) {
            window.title = "\(bot.name) — \(BrandConstants.displayName)"
        } else if state.selectedNodeID == WorkbenchNodeItem.localMacNodeID {
            window.title = "This Mac — \(BrandConstants.displayName)"
        } else if let host = model.states[state.selectedNodeID] {
            window.title = "\(cleanLabel(host.title)) — \(BrandConstants.displayName)"
        } else {
            window.title = BrandConstants.displayName
        }
    }

    func syncActiveTerminalInputFocus() {
        guard let model else { return }
        let isKey = window.isKeyWindow
        if let remoteID = state.presentedRemoteSessionID ?? model.resolveWorkbenchStage(in: state).remoteTabID,
           let session = model.session(byTabID: remoteID),
           session.terminal.window === window || !isKey {
            session.splitContainer.syncInputFocus(windowIsKey: isKey)
        }
    }

    /// Closes this window while keeping all live terminal & agent sessions running in background,
    /// releasing the `NSHostingController` and controller references so `AppModel` cannot leak.
    func detachAndClose() {
        if window.isVisible || window.isMiniaturized {
            window.close()
        } else {
            teardownDetachedWindow()
        }
    }

    private func installContentIfNeeded() {
        guard !contentInstalled, let model else { return }
        contentInstalled = true
        let preservedFrame = window.frame
        let root = WorkbenchRootView(model: model, state: state, ownerWindow: self)
            .ignoresSafeArea(.container, edges: .top)
            .airttyConnectionPrompts()
            .withAppLanguageEnvironment()
        let container = NSView(frame: NSRect(origin: .zero, size: preservedFrame.size))
        container.autoresizesSubviews = true
        container.autoresizingMask = [.width, .height]
        let hosting = NSHostingView(rootView: root)
        hosting.safeAreaRegions = []
        hosting.sizingOptions = []
        hosting.frame = container.bounds
        hosting.autoresizingMask = [.width, .height]
        container.addSubview(hosting)
        let controller = NSViewController()
        controller.view = container
        window.contentViewController = controller
        if window.frame != preservedFrame {
            window.setFrame(preservedFrame, display: false)
        }
    }

    private func detachPresentedSessions() {
        guard let model else { return }
        var remoteByID: [TerminalTabID: SSHTerminalSession] = [:]
        var localByID: [TerminalPaneID: LocalPTYSession] = [:]

        func recordSession(id: TerminalTabID?) {
            guard let id else { return }
            if let remote = model.session(byTabID: id) {
                remoteByID[remote.tabID] = remote
            } else if let tab = model.workbenchApp.localTabs[id] {
                for pane in tab.panes { localByID[pane.id] = pane }
            }
        }
        // Window-close checkpoint saving and Surface unbinding inspect session registries
        // directly (independent of stage resolution or stage visibility).
        recordSession(id: state.presentedRemoteSessionID)
        recordSession(id: state.selectedSessionID)
        if let botID = state.selectedBotID, let bot = model.workbenchApp.botStore?.bot(id: botID) {
            recordSession(id: state.botStageMode.terminalSessionID)
            recordSession(id: bot.sessionForDisplay(selected: state.selectedSessionID))
        }
        for session in model.terminalSessions where session.splitContainer.panes.contains(where: { $0.terminal.window === window }) {
            remoteByID[session.tabID] = session
        }
        for local in model.workbenchApp.localPTYSessions.values where local.terminal.window === window {
            localByID[local.id] = local
        }

        let displayedRemotes = Array(remoteByID.values)
        let displayedLocals = Array(localByID.values)

        model.syncWorkbenchPresentedRemoteSession(to: nil, in: state)
        model.syncWorkbenchPresentedSFTP(for: nil, in: state)
        for session in displayedRemotes where !model.isSessionPresentedElsewhere(session.tabID, excludingWorkbench: self) {
            session.isPresented = false
            session.host.inputFocused = false
            session.splitContainer.syncInputFocus(windowIsKey: false)
            session.unbindPresentedSurface()
        }
        for local in displayedLocals {
            guard let tab = local.tab, !model.isSessionPresentedElsewhere(tab.id, excludingWorkbench: self) else { continue }
            local.unbindPresentedSurface()
        }
        if !model.isShuttingDown && (!displayedRemotes.isEmpty || !displayedLocals.isEmpty) {
            closeCheckpointTask = Task { @MainActor in
                for session in displayedRemotes {
                    await session.saveCheckpoint()
                }
                for local in displayedLocals {
                    await local.saveCheckpoint()
                }
            }
        }
        model.notifyWorkspaceSessionsChanged()
    }

    private func teardownDetachedWindow() {
        state.worktreePanel?.cancelPendingClose()
        state.worktreePanel = nil
        let isLastWorkbenchWindow: Bool = {
            guard let model else { return true }
            return !model.workbenchWindows.contains(where: { $0 !== self })
        }()
        if isLastWorkbenchWindow {
            model?.workbenchApp.brokerCoordinator?.stop()
        }
        detachPresentedSessions()
        renderHost.invalidate()
        // Break strong cycle: model -> windowController -> window -> hosting -> rootView(model).
        let previousContentView = window.contentViewController?.view
        window.contentViewController = nil
        if window.contentView === previousContentView {
            window.contentView = nil
        }
        previousContentView?.subviews.forEach { $0.removeFromSuperview() }
        contentInstalled = false
        if let model {
            model.unregisterWorkbenchWindow(self)
            model.persistWorkspaceLayoutManifest()
            for other in model.workbenchWindows where other.window.isVisible {
                TerminalContainer.requestReclaimIfNeeded(in: other.window.contentView)
            }
            for workspace in model.workspaceWindows where workspace.window.isVisible {
                TerminalContainer.requestReclaimIfNeeded(in: workspace.window.contentView)
            }
            model.refreshDetailVisibility()
            model.standardWindowsDidChange?(false)
        }
        onDidClose?(self)
        onDidClose = nil
    }

    // MARK: - NSWindowDelegate

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        true
    }

    func windowWillClose(_ notification: Notification) {
        persistFrame()
        teardownDetachedWindow()
    }

    func windowDidBecomeKey(_ notification: Notification) {
        TerminalContainer.requestReclaimIfNeeded(in: window.contentView)
        syncActiveTerminalInputFocus()
    }

    func windowDidResignKey(_ notification: Notification) {
        syncActiveTerminalInputFocus()
    }

    func windowWillEnterFullScreen(_ notification: Notification) {
        state.isFullScreen = true
    }

    func windowDidEnterFullScreen(_ notification: Notification) {
        state.isFullScreen = true
    }

    func windowWillExitFullScreen(_ notification: Notification) {
        state.isFullScreen = false
    }

    func windowDidExitFullScreen(_ notification: Notification) {
        state.isFullScreen = false
    }

    func windowDidResize(_ notification: Notification) {
        state.lastWindowWidth = window.frame.width
        guard contentInstalled else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        window.contentView?.layoutSubtreeIfNeeded()
        CATransaction.commit()
    }

    func windowDidMove(_ notification: Notification) { persistFrame() }

    func windowDidEndLiveResize(_ notification: Notification) {
        state.lastWindowWidth = window.frame.width
        if let model {
            switch model.resolveWorkbenchStage(in: state).terminal {
            case .remote(let remoteID, _):
                if let remote = model.session(byTabID: remoteID) {
                    for pane in remote.splitContainer.panes {
                        pane.terminal.recomputeLayoutAndCommitIfNeeded(force: true)
                    }
                    remote.splitContainer.refreshAllPaneDimensions()
                }
            case .local(let localID, _):
                model.workbenchApp.localTabs[localID]?.panes.forEach { $0.refreshDimensions() }
            case nil:
                break
            }
        }
        persistFrame()
    }

    private func persistFrame() {
        guard let model, !model.isDemo, !state.isFullScreen else { return }
        if window.isKeyWindow {
            model.defaults.set(NSStringFromRect(window.frame), forKey: Self.windowFrameDefaultsKey)
        }
        model.persistWorkspaceLayoutManifest()
    }
}
