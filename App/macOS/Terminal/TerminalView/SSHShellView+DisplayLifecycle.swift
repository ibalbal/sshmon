import AppKit
import Foundation
import SwiftTerm

extension SSHShellView {
    // MARK: - Window Attachment, Occlusion, Backing Scale & Focus Recovery

    func requestFocusWhenAttached() {
        if let window, window.isVisible {
            pendingFocusOnAttach = false
            if window.firstResponder !== self {
                _ = window.makeFirstResponder(self)
            }
            resetCursorBlink()
            return
        }
        pendingFocusOnAttach = true
    }

    func cancelPendingFocusRequest() {
        pendingFocusOnAttach = false
    }

    func handleViewDidMoveToWindow() {
        rebindWindowObservers(to: window)
        guard let window else {
            windowAttachmentChanged?(false)
            return
        }
        registerForDraggedTypes([.fileURL, .string])
        lastAppliedBackingScaleFactor = window.backingScaleFactor
        windowAttachmentChanged?(true)
        performSurfaceActivationRefresh(forceFullRedraw: true)
        notifyViewport()
        syncPtyWindowSizeIfNeeded()
        fulfillPendingFocusIfPossible(in: window)
    }

    func handleBackingPropertiesChanged() {
        guard let window else { return }
        let scale = window.backingScaleFactor
        guard scale > 0, abs(scale - lastAppliedBackingScaleFactor) > 0.001 else { return }
        lastAppliedBackingScaleFactor = scale
        performSurfaceActivationRefresh(forceFullRedraw: true)
        syncPtyWindowSizeIfNeeded()
    }

    func handleWindowOcclusionChanged() {
        guard let window, window.occlusionState.contains(.visible) else { return }
        performSurfaceActivationRefresh(forceFullRedraw: true)
        notifyViewport()
    }

    func handleWindowDeminiaturized() {
        guard let window else { return }
        performSurfaceActivationRefresh(forceFullRedraw: true)
        notifyViewport()
        fulfillPendingFocusIfPossible(in: window)
    }

    func handleWindowKeyStateChanged(isKey: Bool) {
        if isKey, let window {
            fulfillPendingFocusIfPossible(in: window)
        }
        let ownsFocus = isKey && ownsInputResponder
        windowKeyFocusChanged?(ownsFocus)
        performSurfaceActivationRefresh(forceFullRedraw: false)
        if ownsFocus {
            resetCursorBlink()
        }
    }

    /// Resets transient VT / AI CLI modes (DEC 2026 sync output, hidden DECTCEM cursor, alt-screen,
    /// DECSTBM margins, Kitty keyboard stack, mouse reporting, bracketed paste, scroll lock)
    /// without clearing scrollback history.
    func resetTerminalModesPreservingHistory() {
        scrollAccumulator.reset()
        pendingSyncNewOutput = false
        resetModesPreservingHistory()
        selectNone()
        mutateTypedPromptBuffer { $0 = "" }
        markUserTyping(nil)
        notifyViewport()
        resetCursorBlink()
    }

    func performSurfaceActivationRefresh(forceFullRedraw: Bool) {
        surfaceActivationRefreshCountForTesting &+= 1
        refreshDisplayForSurfaceActivation(forceFullRedraw: forceFullRedraw)
    }

    private func fulfillPendingFocusIfPossible(in window: NSWindow) {
        guard pendingFocusOnAttach else { return }
        if window.isVisible {
            pendingFocusOnAttach = false
            if window.firstResponder !== self {
                _ = window.makeFirstResponder(self)
            }
            resetCursorBlink()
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
            self.resetCursorBlink()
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
