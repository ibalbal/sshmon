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
    private var installedCadenceWindowNumber: Int?
    private var installedCadenceScreenNumber: UInt32?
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
        let fps = window?.screen?.maximumFramesPerSecond
            ?? NSScreen.main?.maximumFramesPerSecond
            ?? 60
        return max(60, min(120, fps))
    }

    func refreshDisplayCadence(for view: NSView) {
        guard !isInvalidated, let thread = windowRenderThread, let hostWindow = view.window else {
            return
        }
        let screenNumber = Self.screenNumber(for: hostWindow.screen)
        if installedCadenceWindowNumber == hostWindow.windowNumber,
           installedCadenceScreenNumber == screenNumber {
            return
        }
        installedCadenceWindowNumber = hostWindow.windowNumber
        installedCadenceScreenNumber = screenNumber
        thread.installCadenceClock(for: view)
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
        installedCadenceWindowNumber = nil
        installedCadenceScreenNumber = nil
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
        let refresh: @MainActor () -> Void = { [weak self] in
            guard let self, let contentView = self.window?.contentView else { return }
            self.installedCadenceScreenNumber = nil
            self.refreshDisplayCadence(for: contentView)
        }
        observers = [
            NotificationObserverToken(
                name: NSWindow.didChangeScreenNotification,
                object: window
            ) { _ in Task { @MainActor in refresh() } },
            NotificationObserverToken(
                name: NSWindow.didChangeBackingPropertiesNotification,
                object: window
            ) { _ in Task { @MainActor in refresh() } }
        ]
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

    private static func screenNumber(for screen: NSScreen?) -> UInt32? {
        guard let number = screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
            return nil
        }
        return number.uint32Value
    }
}
