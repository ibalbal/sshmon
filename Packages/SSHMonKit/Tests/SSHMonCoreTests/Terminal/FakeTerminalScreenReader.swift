import SSHMonCore

struct FakeTerminalScreenReader: TerminalScreenReader {
    var visibleLines: [String] = []
    var cursorRow = 0
    var isAlternateScreen = false
    var isCursorHidden = false
    var hasKittyKeyboardFlags = false
    var isMouseModeActive = false
    var prefixOverride: String?
    var cursorPrefix: String {
        prefixOverride ?? (visibleLines.indices.contains(cursorRow) ? visibleLines[cursorRow] : "")
    }
    var cursorColumn: Int { cursorPrefix.count }
    var filteredPromptLines: [String]?
    var promptLines: [String] { filteredPromptLines ?? visibleLines }
}
