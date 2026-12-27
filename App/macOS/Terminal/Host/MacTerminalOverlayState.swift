import Foundation
import Observation

/// OSC 52 asked to write the clipboard and is waiting for the user.
/// Bound to an immutable `id` so preview, confirm, always-allow, and dismiss
/// can never act on a newer replacement request (TOCTOU protection).
struct PendingOSC52ClipboardRequest: Equatable, Identifiable, Sendable {
    let id: UUID
    let text: String
    let byteCount: Int
    let preview: String

    init(id: UUID = UUID(), text: String, byteCount: Int, preview: String) {
        self.id = id
        self.text = text
        self.byteCount = byteCount
        self.preview = preview
    }
}

/// Paste, copy, toast, OSC 52, and sticky-command chrome for one terminal host.
/// SSH reconnect and port forwards stay on `SSHTerminalSession.LinkChrome`.
@MainActor
@Observable
final class MacTerminalOverlayState {
    var canCopy = false
    var copiedBannerVisible = false
    var statusToastMessage: String?
    var pendingMultilinePaste: PendingTerminalPaste?
    var pendingOSC52Clipboard: PendingOSC52ClipboardRequest?
    var stickyCommandBanner: TerminalStickyCommandBanner?
}
