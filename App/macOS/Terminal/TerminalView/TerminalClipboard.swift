import AppKit

/// Text clipboard abstraction used by `SSHShellView` for copy, copy-on-select,
/// paste and OSC 52 so tests can inject an isolated in-memory clipboard instead
/// of mutating the developer's real `NSPasteboard.general`.
@MainActor
protocol TerminalClipboard: AnyObject {
    @discardableResult
    func clearContents() -> Int
    @discardableResult
    func setString(_ string: String, forType dataType: NSPasteboard.PasteboardType) -> Bool
    func string(forType dataType: NSPasteboard.PasteboardType) -> String?
}

extension NSPasteboard: TerminalClipboard {}
