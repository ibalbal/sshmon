import AppKit
import os
import SSHMonCore

@MainActor
final class MonitorDockEdgeController {
    private enum PendingTransition {
        case reveal, retract

        var delay: TimeInterval { self == .reveal ? 0.065 : 0.38 }
    }

    private final class TimerSlots: Sendable {
        private struct State {
            var pointer: MonitorDockCancellationHandle?
            var animation: MonitorDockCancellationHandle?
        }

        private let state = OSAllocatedUnfairLock(initialState: State())

        var hasAnimation: Bool { state.withLock { $0.animation != nil } }

        func replacePointer(_ next: MonitorDockCancellationHandle?) {
            let old = state.withLock { current -> MonitorDockCancellationHandle? in
                let previous = current.pointer
                current.pointer = next
                return previous
            }
            old?.cancel()
        }

        func replaceAnimation(_ next: MonitorDockCancellationHandle?) {
            let old = state.withLock { current -> MonitorDockCancellationHandle? in
                let previous = current.animation
                current.animation = next
                return previous
            }
            old?.cancel()
        }

        func cancelAll() {
            let (pointer, animation) = state.withLock { current -> (MonitorDockCancellationHandle?, MonitorDockCancellationHandle?) in
                defer {
                    current.pointer = nil
                    current.animation = nil
                }
                return (current.pointer, current.animation)
            }
            pointer?.cancel()
            animation?.cancel()
        }
    }

    unowned let dock: MultiHostStripController
    let presentation = MonitorEdgeDockPresentation()
    private var pending: PendingTransition?
    private let timers = TimerSlots()
    private var manuallyOpened = false
    private var suppressHover = false

    var isVisible: Bool { dock.panel.isVisible }
    var isAnimating: Bool { timers.hasAnimation }
    var drawerOpen: Bool { presentation.expanded }
    var drawerFrame: CGRect { geometry.drawer }
    var handleFrame: CGRect { geometry.handle }

    init(dock: MultiHostStripController) { self.dock = dock }

    deinit {
        timers.cancelAll()
    }

    var geometry: MonitorDockEdgeLayout {
        MonitorDockEdgeLayout(edge: dock.model.dockPreferences.edge, screen: MonitorScreenGeometry.visibleFrame(for: dock.panel))
    }

    func updateFrames() {
        let frames = geometry
        presentation.side = dock.model.dockPreferences.edge
        presentation.handleSize = frames.handle.size
        presentation.drawerSize = frames.drawer.size
        if !timers.hasAnimation {
            dock.panel.setFrame(drawerOpen ? frames.expandedFrame : frames.handle, display: dock.panel.isVisible)
        }
    }

    func show() {
        updateFrames()
        dock.panel.orderFrontRegardless()
        pointerChanged()
    }

    func hide() {
        cancelPending()
        timers.replaceAnimation(nil)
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
        let point = dock.environment.pointerLocation()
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
        timers.replacePointer(nil)
        pending = nil
    }

    private func schedule(_ transition: PendingTransition) {
        guard pending != transition else { return }
        cancelPending()
        pending = transition
        timers.replacePointer(dock.environment.schedule(after: transition.delay) { [weak self] in
            guard let self, self.pending == transition else { return }
            self.pending = nil
            self.timers.replacePointer(nil)
            guard self.isVisible, !self.dock.suspended, !self.dock.stopped else { return }
            let point = self.dock.environment.pointerLocation()
            switch transition {
            case .reveal:
                if !self.drawerOpen, !self.suppressHover, self.handleFrame.contains(point) {
                    self.reveal()
                }
            case .retract:
                if self.drawerOpen,
                   !self.manuallyOpened,
                   !self.handleFrame.contains(point),
                   !self.dock.panel.frame.contains(point),
                   !self.dock.session.interaction.overPreview,
                   !self.dock.session.interaction.menuOpen,
                   !self.dock.session.interaction.dragging {
                    self.retract()
                }
            }
        })
    }

    private func shouldAnimate(_ animated: Bool) -> Bool {
        animated && !dock.environment.reduceMotionEnabled()
    }

    private func animate(to frame: CGRect, duration: TimeInterval, animate: Bool) {
        timers.replaceAnimation(nil)
        let origin = dock.panel.frame
        guard shouldAnimate(animate), duration > 0, origin != frame else {
            finishAnimation()
            return
        }

        let expanding = drawerOpen
        let start = dock.environment.currentTime
        timers.replaceAnimation(dock.environment.scheduleRepeating(interval: 1.0 / 60.0, tolerance: 0) { [weak self] in
            guard let self else { return }
            let progress = min(1, max(0, (self.dock.environment.currentTime - start) / duration))
            if progress >= 1 {
                self.finishAnimation()
                return
            }
            let remaining = 1 - progress
            let eased = expanding ? 1 - remaining * remaining * remaining : progress * progress * (3 - 2 * progress)
            self.dock.panel.setFrame(
                CGRect(x: origin.minX + (frame.minX - origin.minX) * eased,
                       y: origin.minY + (frame.minY - origin.minY) * eased,
                       width: origin.width + (frame.width - origin.width) * eased,
                       height: origin.height + (frame.height - origin.height) * eased),
                display: false
            )
        })
    }

    private func finishAnimation() {
        timers.replaceAnimation(nil)
        if !drawerOpen { presentation.mountsDrawer = false }
        updateFrames()
        dock.syncPointerFromCurrentMouseLocation()
    }
}
