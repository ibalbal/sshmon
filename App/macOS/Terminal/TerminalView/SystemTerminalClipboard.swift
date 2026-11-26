import AppKit

/// Default production `TerminalClipboard` backed by macOS `NSPasteboard.general`.
/// Resolves `+[NSPasteboard generalPasteboard]` lazily via Objective-C messaging so
/// headless/sandboxed environments where `com.apple.pboard` returns `nil` (despite
/// AppKit's `NS_ASSUME_NONNULL` header audit) degrade gracefully instead of boxing
/// a null pointer inside a Swift existential container.
@MainActor
final class SystemTerminalClipboard: TerminalClipboard {
    static let shared = SystemTerminalClipboard()

    init() {}

    private var pasteboard: NSPasteboard? {
        guard let unmanaged = NSPasteboard.perform(#selector(getter: NSPasteboard.general)) else {
            return nil
        }
        return unmanaged.takeUnretainedValue() as? NSPasteboard
    }

    @discardableResult
    func clearContents() -> Int {
        pasteboard?.clearContents() ?? 0
    }

    @discardableResult
    func setString(_ string: String, forType dataType: NSPasteboard.PasteboardType) -> Bool {
        pasteboard?.setString(string, forType: dataType) ?? false
    }

    func string(forType dataType: NSPasteboard.PasteboardType) -> String? {
        pasteboard?.string(forType: dataType)
    }
}
