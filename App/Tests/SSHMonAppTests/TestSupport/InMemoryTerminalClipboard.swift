import AppKit
@testable import SSHMonApp

/// Purely in-memory `TerminalClipboard` for tests.
///
/// Injected onto `SSHShellView.clipboard` so copy / copy-on-select / paste / OSC 52
/// tests never touch the developer's real `NSPasteboard.general` and keep passing
/// inside a Seatbelt sandbox or headless CI where `pboard` XPC is unavailable.
@MainActor
final class InMemoryTerminalClipboard: TerminalClipboard {
    private var storage: [NSPasteboard.PasteboardType: String] = [:]
    private(set) var changeCount = 0

    init(string: String? = nil) {
        if let string {
            storage[.string] = string
        }
    }

    @discardableResult
    func clearContents() -> Int {
        storage.removeAll()
        changeCount += 1
        return changeCount
    }

    @discardableResult
    func setString(_ string: String, forType dataType: NSPasteboard.PasteboardType) -> Bool {
        storage[dataType] = string
        changeCount += 1
        return true
    }

    func string(forType dataType: NSPasteboard.PasteboardType) -> String? {
        storage[dataType]
    }
}

extension SSHTerminalSession {
    /// Injects an isolated in-memory clipboard on this session's terminal (and any
    /// companion split panes that already exist). Inject before splitting so new
    /// companions inherit it through `wireCompanionSplitSession`.
    @MainActor
    @discardableResult
    func useInMemoryClipboardForTesting(_ clipboard: InMemoryTerminalClipboard = InMemoryTerminalClipboard()) -> InMemoryTerminalClipboard {
        terminal.clipboard = clipboard
        for companion in _splitContainer?.companions ?? [] {
            companion.terminal.clipboard = clipboard
        }
        return clipboard
    }
}
