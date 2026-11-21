import AppKit
import SwiftUI
import SSHMonCore

@MainActor
final class FloatingPanelController: NSObject, NSWindowDelegate {
    let panel: NSPanel
    private let model: HostState
    private var applyingFrame = false
    private(set) var terminalSession: SSHTerminalSession?
    private var terminalWidth = ServerDetailLayout.defaultTerminalWidth
    private var terminalHeight: CGFloat = 680
    static let compactPanelHeight: CGFloat = 204
    let presentation = ServerDetailPresentation()
    private var contentInstalled = false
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
        panel.appearance = model.preferences.appearance.nativeAppearance
        panel.level = model.preferences.alwaysOnTop ? .floating : .normal
        panel.collectionBehavior = model.preferences.allSpaces ? [.canJoinAllSpaces, .fullScreenAuxiliary] : [.fullScreenAuxiliary]
        panel.ignoresMouseEvents = model.preferences.clickThrough && terminalSession == nil
        panel.alphaValue = model.preferences.opacity
        let oldFrame = panel.frame
        let isCompactOnly = terminalSession == nil && model.preferences.compact
        let visibleCount = model.preferences.moduleOrder.filter { !model.preferences.hiddenModules.contains($0) }.count
        let height: CGFloat = terminalSession != nil
            ? terminalHeight
            : (isCompactOnly ? Self.compactPanelHeight : min(740, max(190, CGFloat(visibleCount) * 95 + 90)))
        let screen = MonitorScreenGeometry.visibleFrame(for: panel)
        let size = ServerDetailLayout.size(monitorWidth: model.preferences.width, terminalExpanded: terminalSession != nil,
            terminalWidth: terminalWidth, height: height, screen: screen.size)
        let columnWidth = ServerDetailLayout.monitorColumnWidth(model.preferences.width, terminalExpanded: terminalSession != nil)
        let desired = CGRect(x: oldFrame.minX, y: oldFrame.maxY - size.height, width: size.width, height: size.height)
        let targetFrame = PanelLayout.reachableFrame(desired, visibleFrames: MonitorScreenGeometry.visibleFrames)
        let minSize: NSSize
        let maxSize: NSSize
        if terminalSession != nil {
            minSize = NSSize(width: columnWidth + 401, height: 280)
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
        if let terminalSession {
            terminalSession.prepareViewport(windowSize: targetFrame.size, monitorWidth: columnWidth)
        }
        presentation.transition(window: panel,
            frame: targetFrame,
            monitorWidth: columnWidth, terminal: terminalSession,
            minimumSize: minSize,
            maximumSize: maxSize, animated: animated)
        applyingFrame = false
    }

    func toggleTerminal(_ session: SSHTerminalSession) {
        if terminalSession != nil { collapseTerminal(); return }
        terminalSession = session
        session.isPresented = true
        renderContent()
        if !panel.isVisible { panel.orderFrontRegardless() }
        applyPreferences(animated: true)
        panel.makeKeyAndOrderFront(nil)
        session.activate(in: panel, focus: true)
    }
    func collapseTerminal() {
        guard let session = terminalSession else { return }
        panel.makeFirstResponder(nil)
        session.isPresented = false; session.inputFocused = false
        terminalSession = nil
        applyPreferences(animated: true)
        onTerminalCollapsed?()
    }
    private func renderContent() {
        guard !contentInstalled else { return }
        contentInstalled = true
        let view = ServerDetailWorkspace(state: model, presentation: presentation,
            connectTerminal: { [weak self] in
                guard let self, let terminal = self.terminalSession else { return }
                terminal.activate(in: self.panel, focus: true)
            }, collapseTerminal: { [weak self] in self?.collapseTerminal() })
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
            terminalWidth = ServerDetailLayout.terminalWidthBudget(windowWidth: panel.frame.width, monitorWidth: model.preferences.width)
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
