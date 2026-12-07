import AppKit
import SSHMonCore
import SSHMonShared
import SwiftUI

/// Primary `.regular` macOS `WorkbenchWindow` hosting the unified
/// `Sidebar | MainStage | CompanionDrawer` container (`WorkbenchRootView`).
///
/// Closing the window detaches the UI without calling `tab.stop()` so background terminal
/// and agent sessions stay alive and reattach immediately when reopened from Dock / menu bar.
@MainActor
final class WorkbenchWindowController: NSObject, NSWindowDelegate {
    static let windowFrameDefaultsKey = "workbench.window.frame.v1"

    let window: WorkspaceWindow
    weak var model: AppModel?
    private var contentInstalled = false

    init(model: AppModel) {
        self.model = model
        let screen = NSScreen.main?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 875)
        let defaultWidth = min(max(1080, screen.width * 0.78), screen.width - 48)
        let defaultHeight = min(max(660, screen.height * 0.80), screen.height - 48)
        var initialRect = CGRect(
            x: screen.midX - defaultWidth / 2,
            y: screen.midY - defaultHeight / 2,
            width: defaultWidth,
            height: defaultHeight
        )
        if !model.isDemo,
           let saved = model.defaults.string(forKey: Self.windowFrameDefaultsKey) {
            let parsed = NSRectFromString(saved)
            if parsed.width >= 760 && parsed.height >= 480 {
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
        window.minSize = NSSize(width: 760, height: 480)
        window.delegate = self
    }

    func present(focus: Bool) {
        guard let model else { return }
        model.installDefaultWorkbenchHooksIfNeeded()
        model.workbenchBrokerCoordinator.start()
        installContentIfNeeded()
        window.appearance = model.appAppearance.nativeAppearance
        if window.isMiniaturized {
            window.deminiaturize(nil)
        }
        model.standardWindowsDidChange?(focus)
        if focus {
            window.makeKeyAndOrderFront(nil)
        } else {
            window.orderFront(nil)
        }
        model.syncWorkbenchPresentedRemoteSession(
            to: model.activeWorkbenchRemoteSessionID,
            activateIn: window,
            focus: focus
        )
        let wb = model.workbenchState
        if wb.companionVisible, wb.companionTab == .files, model.states[wb.selectedNodeID] != nil {
            model.ensureWorkbenchSFTPSessionPresented(for: wb.selectedNodeID)
        }
        model.refreshDetailVisibility()
    }

    func bringToFront() {
        present(focus: true)
    }

    func applyAppearance(_ appearance: PanelAppearance) {
        window.appearance = appearance.nativeAppearance
    }

    /// Closes the primary window while keeping all live terminal & agent sessions running in background,
    /// releasing the `NSHostingController` and `windowController` reference so `AppModel` cannot leak.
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
        let root = WorkbenchRootView(model: model, state: model.workbenchState)
            .ignoresSafeArea(.container, edges: .top)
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
        model.syncWorkbenchPresentedRemoteSession(to: nil)
        model.syncWorkbenchPresentedSFTP(for: nil)
        for session in model.terminalSessions where session.terminal.window === window {
            if !model.isSessionPresentedOutsideWorkbench(session.id) {
                session.isPresented = false
                session.inputFocused = false
                session.splitContainer.syncInputFocus(windowIsKey: false)
            }
        }
        model.notifyWorkspaceSessionsChanged()
    }

    private func teardownDetachedWindow() {
        model?.workbenchState.brokerCoordinator?.stop()
        detachPresentedSessions()
        // Break strong cycle: NSMapTable(model -> state) -> windowController -> window -> hosting -> rootView(model).
        let previousContentView = window.contentViewController?.view
        window.contentViewController = nil
        if window.contentView === previousContentView {
            window.contentView = nil
        }
        previousContentView?.subviews.forEach { $0.removeFromSuperview() }
        if let model {
            for workspace in model.workspaceWindows where workspace.window.isVisible {
                TerminalContainer.requestReclaimIfNeeded(in: workspace.window.contentView)
            }
            contentInstalled = false
            if model.workbenchState.windowController === self {
                model.workbenchState.windowController = nil
            }
            model.refreshDetailVisibility()
            model.standardWindowsDidChange?(false)
        } else {
            contentInstalled = false
        }
    }

    // MARK: - NSWindowDelegate

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        // Detach UI on window close — background sessions survive!
        true
    }

    func windowWillClose(_ notification: Notification) {
        persistFrame()
        teardownDetachedWindow()
    }

    func windowDidBecomeKey(_ notification: Notification) {
        TerminalContainer.requestReclaimIfNeeded(in: window.contentView)
    }

    func windowDidMove(_ notification: Notification) { persistFrame() }
    func windowDidEndLiveResize(_ notification: Notification) { persistFrame() }

    private func persistFrame() {
        guard let model, !model.isDemo else { return }
        model.defaults.set(NSStringFromRect(window.frame), forKey: Self.windowFrameDefaultsKey)
    }
}
