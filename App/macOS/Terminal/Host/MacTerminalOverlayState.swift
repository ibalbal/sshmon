import Foundation
import Observation

/// OSC 52 asked to write the clipboard and is waiting for the user.
struct PendingOSC52ClipboardRequest: Equatable, Sendable {
    let text: String
    let byteCount: Int
    let preview: String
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
