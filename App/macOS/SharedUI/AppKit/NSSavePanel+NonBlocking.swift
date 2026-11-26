import AppKit

extension NSSavePanel {
    /// Presents the panel (also `NSOpenPanel`) without blocking the main run loop:
    /// as a window-modal sheet when a visible host window is available, otherwise
    /// as a standalone non-modal panel.
    @MainActor
    func presentNonBlocking(
        attachedTo window: NSWindow? = NSApp.keyWindow,
        completion: @escaping @MainActor (NSApplication.ModalResponse) -> Void
    ) {
        if let window, window.isVisible, window.attachedSheet == nil {
            beginSheetModal(for: window) { response in
                MainActor.assumeIsolated { completion(response) }
            }
        } else {
            // Stay above SSH Mon's floating monitor panels when shown standalone.
            if level.rawValue < NSWindow.Level.modalPanel.rawValue {
                level = .modalPanel
            }
            begin { response in
                MainActor.assumeIsolated { completion(response) }
            }
        }
    }
}
