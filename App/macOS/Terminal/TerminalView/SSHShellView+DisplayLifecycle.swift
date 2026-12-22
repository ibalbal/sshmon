import AppKit
import Foundation
import SSHMonCore
import SwiftTerm

extension SSHShellView {
    // MARK: - Window Lifecycle, Surface Policy & DEC 1004 Focus Reporting

    func requestFocusWhenAttached() {
        if let window, window.isVisible {
            pendingFocusOnAttach = false
            if window.firstResponder !== self {
                _ = window.makeFirstResponder(self)
            }
            return
        }
        pendingFocusOnAttach = true
    }

    func cancelPendingFocusRequest() {
        pendingFocusOnAttach = false
    }

    func currentSurfacePolicy() -> TerminalSurfacePolicyState {
        let win = window
        let visible = (win != nil) && !isHiddenOrHasHiddenAncestor && (win?.occlusionState.contains(.visible) ?? true)
        let minimized = win?.isMiniaturized ?? false
        let isKey = win?.isKeyWindow ?? false
        let focused = isKey && ownsInputResponder
        let scale = Double(win?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0)
        let drawableSize = TerminalPixelSize(
            width: Int(floor(max(0, Double(bounds.width)) * scale + 1e-6)),
            height: Int(floor(max(0, Double(bounds.height)) * scale + 1e-6))
        )
        let maxHz = win?.macWindowRenderThreadProvider?.displayMaxRefreshRateHz
            ?? win?.screen?.maximumFramesPerSecond
            ?? 60
        return TerminalSurfacePolicyState(
            isVisible: visible,
            isWindowMinimized: minimized,
            isAppActive: NSApp?.isActive ?? true,
            isFocused: focused,
            isLowPowerModeEnabled: ProcessInfo.processInfo.isLowPowerModeEnabled,
            displayMaxRefreshRateHz: max(30, maxHz),
            drawableSize: drawableSize,
            accessibility: appearanceInput.accessibility
        )
    }

    func publishSurfacePolicy() {
        surfaceHost?.updateSurfacePolicy(currentSurfacePolicy())
    }

    func reportFocusChange(_ focused: Bool) {
        surfaceHost?.updateInteraction(.focus(focused, at: .now))
        publishSurfacePolicy()
        guard lastReportedFocusState != focused else { return }
        lastReportedFocusState = focused
        driver?.send(.focus(focused))
    }

    func handleViewDidMoveToWindow() {
        rebindWindowObservers(to: window)
        guard let window else {
            cancelMomentumScrolling()
            clearIMEComposition()
            reportFocusChange(false)
            windowAttachmentChanged?(false)
            publishSurfacePolicy()
            return
        }
        registerForDraggedTypes([.fileURL, .string])
        lastAppliedBackingScaleFactor = window.backingScaleFactor
        rebindSurfaceIfNeeded()
        windowAttachmentChanged?(true)
        publishSurfacePolicy()
        recomputeLayoutAndCommitIfNeeded(force: true)
        notifyViewport()
        fulfillPendingFocusIfPossible(in: window)
    }

    func handleBackingPropertiesChanged() {
        guard let window else { return }
        let scale = window.backingScaleFactor
        guard scale > 0, abs(scale - lastAppliedBackingScaleFactor) > 0.001 else { return }
        lastAppliedBackingScaleFactor = scale
        window.macWindowRenderThreadProvider?.refreshDisplayCadence(for: self)
        publishSurfacePolicy()
        recomputeLayoutAndCommitIfNeeded(force: true)
    }

    func handleWindowOcclusionChanged() {
        publishSurfacePolicy()
        if window?.occlusionState.contains(.visible) == true {
            notifyViewport()
        }
    }

    func handleWindowMiniaturized() {
        cancelMomentumScrolling()
        publishSurfacePolicy()
    }

    func handleWindowDeminiaturized() {
        guard let window else { return }
        publishSurfacePolicy()
        notifyViewport()
        fulfillPendingFocusIfPossible(in: window)
    }

    func handleWindowKeyStateChanged(isKey: Bool) {
        if isKey, let window {
            fulfillPendingFocusIfPossible(in: window)
        }
        let ownsFocus = isKey && ownsInputResponder
        windowKeyFocusChanged?(ownsFocus)
        reportFocusChange(ownsFocus)
    }

    /// Resets transient VT / AI CLI modes (DEC 2026 sync output, hidden cursor, alt-screen,
    /// Kitty keyboard stack, mouse reporting, DEC 1004 focus reporting, bracketed paste)
    /// via `MacTerminalSessionDriver.resetTerminalModes()` while preserving scrollback history.
    func resetTerminalModesPreservingHistory() {
        cancelMomentumScrolling()
        scrollAccumulator.reset()
        subrowOffset = 0
        surfaceHost?.updateSubrowOffset(0)
        clearIMEComposition()
        clearLocalSelectionAnchors()
        driver?.select(.clear)
        driver?.resetTerminalModes()
        selectionDidChange?(false)
        notifyViewport()
    }

    private func fulfillPendingFocusIfPossible(in window: NSWindow) {
        guard pendingFocusOnAttach else { return }
        if window.isVisible {
            pendingFocusOnAttach = false
            if window.firstResponder !== self {
                _ = window.makeFirstResponder(self)
            }
            return
        }
        DispatchQueue.main.async { [weak self, weak window] in
            guard let self, let window,
                  self.pendingFocusOnAttach,
                  self.window === window,
                  window.isVisible else { return }
            self.pendingFocusOnAttach = false
            if window.firstResponder !== self {
                _ = window.makeFirstResponder(self)
            }
        }
    }

    private func rebindWindowObservers(to window: NSWindow?) {
        windowObservers.removeAll()
        guard let window else { return }
        windowObservers = [
            makeWindowObserver(name: NSWindow.didBecomeKeyNotification, object: window) {
                $0.handleWindowKeyStateChanged(isKey: true)
            },
            makeWindowObserver(name: NSWindow.didResignKeyNotification, object: window) {
                $0.handleWindowKeyStateChanged(isKey: false)
            },
            makeWindowObserver(name: NSWindow.didChangeOcclusionStateNotification, object: window) {
                $0.handleWindowOcclusionChanged()
            },
            makeWindowObserver(name: NSWindow.didMiniaturizeNotification, object: window) {
                $0.handleWindowMiniaturized()
            },
            makeWindowObserver(name: NSWindow.didDeminiaturizeNotification, object: window) {
                $0.handleWindowDeminiaturized()
            }
        ]
    }

    private func makeWindowObserver(
        name: Notification.Name,
        object: NSWindow,
        action: @escaping @MainActor @Sendable (SSHShellView) -> Void
    ) -> NotificationObserverToken {
        NotificationObserverToken(name: name, object: object) { [weak self] _ in
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    action(self)
                }
            } else {
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    action(self)
                }
            }
        }
    }
}
