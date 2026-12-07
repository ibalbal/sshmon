import Foundation
import SSHMonCore
import SwiftTerm

/// macOS `SSHShellView` adapter bridging live SwiftTerm buffers onto the shared
/// `SSHMonCore.TerminalScreenActivityProbe` Tier-3 classifier.
extension TerminalScreenActivityProbe {
    /// Captures a bounded snapshot of the live screen buffer.
    /// Returns `nil` during DEC 2026 synchronized output (`?2026h ... ?2026l`) so partial/erased frames are never misread.
    @MainActor
    static func captureSnapshot(from terminal: SSHShellView) -> TerminalScreenSnapshot? {
        let term = terminal.getTerminal()
        guard !term.isSynchronizedOutputActive else { return nil }
        let rows = term.rows
        guard rows > 0 else { return nil }

        var collected: [(row: Int, text: String)] = []
        collected.reserveCapacity(maxInspectedNonEmptyRows)
        for row in stride(from: rows - 1, through: 0, by: -1) {
            guard let line = term.getActiveLine(row: row), line.getTrimmedLength() > 0 else {
                continue
            }
            let text = line.translateToString(trimRight: true, skipNullCellsFollowingWide: true)
            if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                collected.append((row, text))
                if collected.count >= maxInspectedNonEmptyRows { break }
            }
        }
        collected.reverse()

        let cursorRow = term.buffer.y
        let cursorLineIndex = collected.firstIndex(where: { $0.row == cursorRow })
        let isAlt = terminal.isAlternateScreen
        let hasKitty = !term.keyboardEnhancementFlags.isEmpty
        let isMouseActive = term.mouseMode != .off
        let isHidden = terminal.isCursorHidden

        let looksIdleShell: Bool
        let looksShellReturn: Bool
        if !isAlt && !hasKitty && !isHidden && !isMouseActive {
            looksIdleShell = TerminalDirectoryTracker.looksLikeIdlePromptBeforeCursor(in: terminal)
            looksShellReturn = looksIdleShell
                && TerminalDirectoryTracker.looksLikeShellPromptReturnBeforeCursor(in: terminal)
        } else {
            looksIdleShell = false
            looksShellReturn = false
        }

        return TerminalScreenSnapshot(
            bottomLines: collected.map(\.text),
            cursorLineIndex: cursorLineIndex,
            cursorColumn: max(0, term.buffer.x),
            isCursorHidden: isHidden,
            isAlternateScreen: isAlt,
            hasKittyKeyboardFlags: hasKitty,
            isMouseModeActive: isMouseActive,
            looksLikeIdleShellPromptAtCursor: looksIdleShell,
            looksLikeShellPromptReturnAtCursor: looksShellReturn,
            isSynchronizedOutputActive: false
        )
    }

    @MainActor
    static func probe(terminal: SSHShellView) -> TerminalScreenActivitySignal? {
        guard let snapshot = captureSnapshot(from: terminal) else { return nil }
        return classifyIfStable(snapshot)
    }
}
