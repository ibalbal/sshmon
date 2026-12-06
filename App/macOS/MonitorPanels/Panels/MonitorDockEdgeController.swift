import AppKit
import SSHMonCore

@MainActor
final class MonitorDockEdgeController {
    private enum PendingTransition {
        case reveal, retract

        var delay: Duration { self == .reveal ? .milliseconds(65) : .milliseconds(380) }
    }

    unowned let dock: MultiHostStripController
    let presentation = MonitorEdgeDockPresentation()
    private var pending: PendingTransition?
    private var pointerTask: Task<Void, Never>?
    private var drawerAnimation: Task<Void, Never>?
    private var manuallyOpened = false
    private var suppressHover = false
    var pointerLocation: () -> CGPoint = { NSEvent.mouseLocation }

    var isVisible: Bool { dock.panel.isVisible }
    var drawerOpen: Bool { presentation.expanded }
    var drawerFrame: CGRect { geometry.drawer }
    var handleFrame: CGRect { geometry.handle }

    init(dock: MultiHostStripController) { self.dock = dock }

    var geometry: MonitorDockEdgeLayout {
        MonitorDockEdgeLayout(edge: dock.model.dockPreferences.edge, screen: MonitorScreenGeometry.visibleFrame(for: dock.panel))
    }

    func updateFrames() {
        let frames = geometry
        presentation.side = dock.model.dockPreferences.edge
        presentation.handleSize = frames.handle.size
        presentation.drawerSize = frames.drawer.size
        if drawerAnimation == nil {
            dock.panel.setFrame(drawerOpen ? frames.expandedFrame : frames.handle, display: true)
        }
    }

    func show() {
        updateFrames()
        dock.panel.orderFrontRegardless()
        pointerChanged()
    }

    func hide() {
        cancelPending()
        drawerAnimation?.cancel()
        drawerAnimation = nil
        manuallyOpened = false
        suppressHover = false
        presentation.expanded = false
        presentation.mountsDrawer = false
        dock.panel.orderOut(nil)
    }

    func reveal(focus: Bool = false, keepOpen: Bool = false, animated: Bool = true) {
        guard isVisible, !dock.suspended, !dock.stopped else { return }
        cancelPending()
        manuallyOpened = manuallyOpened || focus || keepOpen
        suppressHover = false
        if !drawerOpen {
            presentation.mountsDrawer = true
            presentation.expanded = true
            animate(to: geometry.expandedFrame, duration: 0.16, animate: animated)
        }
        if focus { dock.panel.makeKeyAndOrderFront(nil) }
    }

    func retract(suppressHover: Bool = false) {
        guard drawerOpen else { return }
        cancelPending()
        self.suppressHover = suppressHover
        manuallyOpened = false
        presentation.expanded = false
        if !dock.session.held, !dock.session.workspaceExpanded { dock.session.dismiss() }
        dock.panel.makeFirstResponder(nil)
        if dock.panel.isKeyWindow { dock.panel.resignKey() }
        animate(to: handleFrame, duration: 0.15, animate: true)
    }

    func pointerChanged() {
        guard isVisible, !dock.suspended, !dock.stopped else { cancelPending(); return }
        let point = pointerLocation()
        let onHandle = handleFrame.contains(point)
        if !onHandle { suppressHover = false }
        if drawerOpen {
            let menuOrDragging = dock.session.interaction.menuOpen || dock.session.interaction.dragging
            let overDockOrPreview = onHandle || (dock.panel.isVisible && dock.panel.frame.contains(point))
                || dock.session.interaction.overPreview
            if manuallyOpened || menuOrDragging || overDockOrPreview { cancelPending() }
            else { schedule(.retract) }
        } else if onHandle && !suppressHover {
            schedule(.reveal)
        } else {
            cancelPending()
        }
    }

    func outsideClick(_ point: CGPoint, window: NSWindow?) {
        guard drawerOpen, !dock.session.interaction.menuOpen, window?.level != .modalPanel,
              window !== dock.panel, window !== dock.preview,
              !dock.panel.frame.contains(point),
              !(dock.preview.isVisible && dock.preview.frame.contains(point)) else { return }
        retract(suppressHover: true)
    }

    func cancelPending() {
        pointerTask?.cancel()
        pointerTask = nil
        pending = nil
    }

    private func schedule(_ transition: PendingTransition) {
        guard pending != transition else { return }
        cancelPending()
        pending = transition
        pointerTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: transition.delay) } catch { return }
            guard let self, !Task.isCancelled, self.isVisible, !self.dock.suspended else { return }
            self.pending = nil
            self.pointerTask = nil
            let point = self.pointerLocation()
            switch transition {
            case .reveal:
                if self.handleFrame.contains(point) { self.reveal() }
            case .retract:
                if !self.handleFrame.contains(point), !self.dock.panel.frame.contains(point),
                   !self.dock.session.interaction.overPreview, !self.dock.session.interaction.menuOpen {
                    self.retract()
                }
            }
        }
    }

    private func shouldAnimate(_ animated: Bool) -> Bool {
        animated && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    private func animate(to frame: CGRect, duration: TimeInterval, animate: Bool) {
        drawerAnimation?.cancel()
        let origin = dock.panel.frame
        guard shouldAnimate(animate), origin != frame else {
            finishAnimation()
            return
        }

        let expanding = drawerOpen
        let start = ProcessInfo.processInfo.systemUptime
        drawerAnimation = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                let progress = min(1, (ProcessInfo.processInfo.systemUptime - start) / duration)
                if progress >= 1 {
                    self?.finishAnimation()
                    return
                }
                let remaining = 1 - progress
                let eased = expanding ? 1 - remaining * remaining * remaining : progress * progress * (3 - 2 * progress)
                self?.dock.panel.setFrame(
                    CGRect(x: origin.minX + (frame.minX - origin.minX) * eased,
                           y: origin.minY + (frame.minY - origin.minY) * eased,
                           width: origin.width + (frame.width - origin.width) * eased,
                           height: origin.height + (frame.height - origin.height) * eased),
                    display: true
                )
                do { try await Task.sleep(for: .milliseconds(16)) } catch { return }
            }
        }
    }

    private func finishAnimation() {
        drawerAnimation = nil
        if !drawerOpen { presentation.mountsDrawer = false }
        updateFrames()
        dock.syncPointerFromCurrentMouseLocation()
    }
}
