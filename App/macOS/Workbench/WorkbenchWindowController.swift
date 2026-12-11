import AppKit
import QuartzCore
import SSHMonCore
import SSHMonShared
import SwiftUI

/// Primary (and multi-window `⌘N`) `.regular` macOS `WorkbenchWindow` hosting the unified
/// `Sidebar | MainStage | Inspector` container (`WorkbenchRootView`).
///
/// Closing the window detaches the UI without calling `tab.stop()` so background terminal
/// and agent sessions stay alive and reattach immediately when reopened from Dock / menu bar.
@MainActor
final class WorkbenchWindowController: NSObject, NSWindowDelegate {
    static let windowFrameDefaultsKey = "workbench.window.frame.v1"

    let id = UUID()
    let window: WorkspaceWindow
    let state: WorkbenchState
    let isPrimaryWindow: Bool
    weak var model: AppModel?
    var onDidClose: ((WorkbenchWindowController) -> Void)?
    private var contentInstalled = false

    init(
        model: AppModel,
        state: WorkbenchState? = nil,
        cascadeOffset: CGFloat = 0
    ) {
        self.model = model
        let resolvedState = state ?? model.workbenchState
        self.state = resolvedState
        self.isPrimaryWindow = (resolvedState === model.workbenchState)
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
        if let remoteID = model.activeWorkbenchRemoteSessionID(in: state) {
            model.syncWorkbenchPresentedRemoteSession(
                to: remoteID,
                in: state,
                activateIn: window,
                focus: focus
            )
            window.contentView?.layoutSubtreeIfNeeded()
        } else if focus, state.selectedNodeID == WorkbenchNodeItem.localMacNodeID,
                  let localID = model.activeWorkbenchLocalSessionID(in: state) {
            model.localPTYSession(for: localID)?.focus(in: window)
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
        if let botID = state.selectedBotID,
           let bot = model.workbenchBotStore.bot(id: botID),
           !bot.status.isArchived {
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
        if let remoteID = state.presentedRemoteSessionID ?? model.activeWorkbenchRemoteSessionID(in: state),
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
        model.syncWorkbenchPresentedRemoteSession(to: nil, in: state)
        model.syncWorkbenchPresentedSFTP(for: nil, in: state)
        for session in model.terminalSessions where session.terminal.window === window {
            if !model.isSessionPresentedOutsideWorkbench(session.id, excluding: self) {
                session.isPresented = false
                session.inputFocused = false
                session.splitContainer.syncInputFocus(windowIsKey: false)
            }
        }
        model.notifyWorkspaceSessionsChanged()
    }

    private func teardownDetachedWindow() {
        let isLastWorkbenchWindow: Bool = {
            guard let model else { return true }
            return !model.workbenchState.windowControllers.contains(where: { $0 !== self })
        }()
        if isLastWorkbenchWindow {
            model?.workbenchState.brokerCoordinator?.stop()
        }
        detachPresentedSessions()
        // Break strong cycle: NSMapTable(model -> state) -> windowController -> window -> hosting -> rootView(model).
        let previousContentView = window.contentViewController?.view
        window.contentViewController = nil
        if window.contentView === previousContentView {
            window.contentView = nil
        }
        previousContentView?.subviews.forEach { $0.removeFromSuperview() }
        contentInstalled = false
        if let model {
            model.unregisterWorkbenchWindow(self)
            for other in model.workbenchState.windowControllers where other.window.isVisible {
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
            if let remoteID = model.activeWorkbenchRemoteSessionID(in: state),
               let remote = model.session(byTabID: remoteID) {
                for pane in remote.splitContainer.panes {
                    pane.terminal.flushPendingWindowSizeIfNeeded()
                }
                remote.splitContainer.refreshAllPaneDimensions()
            } else if let localID = model.activeWorkbenchLocalSessionID(in: state),
                      let local = model.localPTYSession(for: localID) {
                local.terminal.flushPendingWindowSizeIfNeeded()
            }
        }
        persistFrame()
    }

    private func persistFrame() {
        guard isPrimaryWindow, let model, !model.isDemo, !state.isFullScreen else { return }
        model.defaults.set(NSStringFromRect(window.frame), forKey: Self.windowFrameDefaultsKey)
    }
}
