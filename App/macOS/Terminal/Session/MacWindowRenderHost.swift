import AppKit
import Foundation
import Metal
import OSLog
import SwiftTerm

private let windowRenderHostLogger = Logger(subsystem: "com.airtty.sshmon", category: "MacWindowRenderHost")

/// Per-window owner of one `TerminalMetalRenderer` (atlas + pipeline + buffers) and one
/// dedicated `TerminalWindowRenderThread` (`P2-00` §1, §5.2.1; `P2-05C.plan.md` §3.2).
///
/// Each standard macOS window (`WorkspaceWindowController`, `WorkbenchWindowController`,
/// `MultiHostStripController`) owns exactly one `MacWindowRenderHost`, avoiding shared mutable
/// atlases across windows and shutting down asynchronously on window close.
@MainActor
final class MacWindowRenderHost: MacWindowRenderThreadProviding {
    private(set) var windowRenderThread: TerminalWindowRenderThread?
    private weak var window: NSWindow?
    private var observers: [NotificationObserverToken] = []
    private weak var cadenceRoot: NSView?
    private var applicationIsActive = NSApp.isActive
    private let panes = NSHashTable<MacTerminalSurfaceView>.weakObjects()
    private var isInvalidated = false

    init(window: NSWindow, label: String) {
        self.window = window
        let renderer = Self.makeMetalRenderer(label: label)
        self.windowRenderThread = TerminalWindowRenderThread(
            name: "com.airtty.render.\(label)",
            gpuBackend: renderer
        )
        installWindowObservers(for: window)
    }

    deinit {
        let thread = windowRenderThread
        thread?.invalidate(completion: {})
    }

    var displayMaxRefreshRateHz: Int {
        guard applicationIsActive, window?.occlusionState.contains(.visible) == true else { return 30 }
        let fps = window?.screen?.maximumFramesPerSecond
            ?? NSScreen.main?.maximumFramesPerSecond
            ?? 60
        return max(60, min(120, fps))
    }

    func refreshDisplayCadence(for view: NSView) {
        guard let window, view.window === window, !isInvalidated else { return }
        installClockIfNeeded(in: window)
        if let pane = view as? MacTerminalSurfaceView {
            panes.add(pane)
            publishWindowPolicy(in: window, to: [pane])
        }
    }

    private func installClockIfNeeded(in window: NSWindow) {
        guard let root = window.contentView, root !== cadenceRoot else { return }
        cadenceRoot = root
        windowRenderThread?.installCadenceClock(for: root)
    }

    // macOS inactivity is a pacing hint, unlike suspension in the background on iOS.
    // The pane supplies only its local attachment, focus, accessibility and pixel geometry.
    private func publishWindowPolicy(in window: NSWindow, to views: [MacTerminalSurfaceView]) {
        let rate = displayMaxRefreshRateHz
        let minimized = window.isMiniaturized
        let lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
        for pane in views {
            guard pane.window === window else {
                panes.remove(pane)
                continue
            }
            var policy = pane.surfacePolicy
            policy.isWindowMinimized = minimized
            policy.displayMaxRefreshRateHz = rate
            policy.isLowPowerModeEnabled = lowPower
            pane.updateSurfacePolicy(policy)
        }
    }

    func captureOffscreen(
        surface: TerminalRenderSurface,
        completion: @escaping @Sendable (Result<TerminalOffscreenCaptureResult?, Error>) -> Void
    ) {
        guard !isInvalidated, let thread = windowRenderThread else {
            completion(.success(nil))
            return
        }
        thread.captureOffscreen(surface: surface, completion: completion)
    }

    /// Asynchronously invalidates the dedicated window render thread on window teardown.
    func invalidate(completion: (@Sendable () -> Void)? = nil) {
        guard !isInvalidated else {
            completion?()
            return
        }
        isInvalidated = true
        observers.removeAll()
        cadenceRoot = nil
        panes.removeAllObjects()
        let thread = windowRenderThread
        windowRenderThread = nil
        if let thread {
            thread.invalidate {
                completion?()
            }
        } else {
            completion?()
        }
    }

    // MARK: - Private Helpers

    private func installWindowObservers(for window: NSWindow) {
        let windowEvents: [Notification.Name] = [
            NSWindow.didChangeOcclusionStateNotification, NSWindow.didMiniaturizeNotification,
            NSWindow.didDeminiaturizeNotification, NSWindow.didResizeNotification,
            NSWindow.didChangeScreenNotification, NSWindow.didChangeBackingPropertiesNotification
        ]
        let appEvents = [NSApplication.didBecomeActiveNotification, NSApplication.didResignActiveNotification]
        observers = (windowEvents + appEvents).map { name in
            NotificationObserverToken(name: name, object: appEvents.contains(name) ? NSApp : window) { [weak self] _ in
                // AppKit delivers these lifecycle notifications on the main thread.
                MainActor.assumeIsolated { self?.windowDidChange(name) }
            }
        }
    }

    private func windowDidChange(_ name: Notification.Name) {
        guard let window else { return }
        installClockIfNeeded(in: window)
        switch name {
        case NSApplication.didBecomeActiveNotification: applicationIsActive = true
        case NSApplication.didResignActiveNotification: applicationIsActive = false
        default: break
        }
        publishWindowPolicy(in: window, to: panes.allObjects)
        for pane in panes.allObjects {
            guard let shell = pane.eventDelegate as? SSHShellView else { continue }
            switch name {
            case NSWindow.didMiniaturizeNotification: shell.cancelMomentumScrolling()
            case NSWindow.didDeminiaturizeNotification: shell.handleWindowDeminiaturized()
            case NSWindow.didChangeOcclusionStateNotification:
                if window.occlusionState.contains(.visible) { shell.notifyViewport() }
            default: break
            }
        }
    }

    private static func makeMetalRenderer(label: String) -> TerminalMetalRenderer? {
        guard let device = MTLCreateSystemDefaultDevice() else {
            windowRenderHostLogger.error("No Metal device available for render host \(label, privacy: .public)")
            return nil
        }
        do {
            return try TerminalMetalRenderer(device: device, maxInFlightFrames: 3)
        } catch {
            windowRenderHostLogger.error(
                "Failed to initialize TerminalMetalRenderer for \(label, privacy: .public): \(error.localizedDescription, privacy: .public)"
            )
            return nil
        }
    }
}
