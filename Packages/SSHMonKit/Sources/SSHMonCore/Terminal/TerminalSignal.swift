import Foundation

public enum TerminalSignal: Sendable, Equatable {
    case outputBatch(byteCount: Int)
    case title(String)
    case workingDirectory(URL)
    case semanticMark(TerminalSemanticMark)
    case alternateScreen(Bool)
    case synchronizedOutput(Bool)
    case bell
    case userInput(TerminalInputKind)
    case link(TerminalLinkSignal)
    case progress(state: TerminalProgressState, percent: UInt8?)
    case probeTick
}

/// OSC 9;4 progress report state.
public enum TerminalProgressState: Sendable, Equatable {
    case remove
    case set
    case error
    case indeterminate
    case pause
}

public enum TerminalLinkSignal: Sendable, Equatable {
    case attached(resumed: Bool)
    case reconnecting
    case reconnected
    case daemonRestarting
    case shellReplaced
    case ended(exitCode: Int32?)
}

public enum TerminalInputKind: Sendable, Equatable {
    case typing
    case enter
    case interrupt
    case eof
}

/// OSC 133 A, B, C and D respectively.
public enum TerminalSemanticMark: Sendable, Equatable {
    case promptStart
    case commandStart
    case commandExecuted
    case commandFinished(exitCode: Int?)
}

/// Borrowed on the parser thread for one call. Rows are zero-based, in screen order,
/// independent of the user's scroll position. Never retain the reader in a plugin.
public protocol TerminalScreenReader {
    var visibleLines: [String] { get }
    /// Same rows, with dim inline suggestions after the prompt glyph blanked
    /// (SSHShellView.renderLineExcludingDimPlaceholders).
    var promptLines: [String] { get }
    var cursorRow: Int { get }
    var isAlternateScreen: Bool { get }
    var cursorColumn: Int { get }
    var cursorPrefix: String { get }
    var isCursorHidden: Bool { get }
    var hasKittyKeyboardFlags: Bool { get }
    var isMouseModeActive: Bool { get }
}
