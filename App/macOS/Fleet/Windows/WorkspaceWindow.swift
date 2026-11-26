import AppKit

/// Standard macOS top-level window hosting interactive SSH Terminal, SFTP, and Monitor columns.
/// Participates natively in macOS Dock, ⌘+Tab, ⌘+~, Mission Control, Stage Manager, and Fullscreen.
@MainActor
final class WorkspaceWindow: NSWindow {
    var onInputFocusChanged: ((Bool) -> Void)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    override func sendEvent(_ event: NSEvent) {
        defer { onInputFocusChanged?(isKeyWindow && firstResponder is any FloatingDragExcluding) }
        if event.type == .keyDown,
           event.keyCode == 48,
           event.modifierFlags.intersection([.command, .control]).isEmpty,
           let shell = firstResponder as? SSHShellView {
            shell.keyDown(with: event)
            return
        }
        super.sendEvent(event)
    }
}
