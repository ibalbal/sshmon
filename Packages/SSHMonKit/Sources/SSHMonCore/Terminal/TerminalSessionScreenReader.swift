import Foundation
import SwiftTerm

/// Ephemeral `TerminalScreenReader` borrowed on `parserQueue` inside `TerminalStateGuard.readContent`.
/// Reads ONLY active-screen lines (`getActiveLine(row:)` + `getCharacter(for:)`) and parser-owned modes;
/// never accesses `getLine(row:)` or viewport scalars (`yDisp`). Lazily materializes line arrays once
/// per dispatch wave so high-throughput `.outputBatch` signals perform O(1) work with zero allocations.
struct TerminalSessionScreenReader: TerminalScreenReader {
    private final class Backing {
        private var terminal: Terminal?
        private let kind: Terminal.BufferKind
        private let rows: Int
        private let cursorRow: Int
        private let cursorColumn: Int
        private var cachedVisibleLines: [String]?
        private var cachedPromptLines: [String]?
        private var cachedCursorPrefix: String?

        init(terminal: Terminal, kind: Terminal.BufferKind, rows: Int, cursorRow: Int, cursorColumn: Int) {
            self.terminal = terminal
            self.kind = kind
            self.rows = rows
            self.cursorRow = cursorRow
            self.cursorColumn = cursorColumn
        }

        func invalidate() {
            terminal = nil
        }

        var visibleLines: [String] {
            if let cached = cachedVisibleLines { return cached }
            guard let terminal, rows > 0 else {
                cachedVisibleLines = []
                return []
            }
            var lines: [String] = []
            lines.reserveCapacity(rows)
            for row in 0..<rows {
                if let line = terminal.getActiveLine(row: row, in: kind) {
                    let rendered = line.translateToString(
                        trimRight: true,
                        skipNullCellsFollowingWide: true
                    ) { TerminalSessionScreenReader.cellCharacter($0, in: terminal) }
                    lines.append(rendered)
                } else {
                    lines.append("")
                }
            }
            cachedVisibleLines = lines
            return lines
        }

        var promptLines: [String] {
            if let cached = cachedPromptLines { return cached }
            guard let terminal, rows > 0 else {
                cachedPromptLines = []
                return []
            }
            var lines: [String] = []
            lines.reserveCapacity(rows)
            for row in 0..<rows {
                if let line = terminal.getActiveLine(row: row, in: kind) {
                    lines.append(
                        TerminalSessionScreenReader.renderLineExcludingDimPlaceholders(
                            line,
                            terminal: terminal
                        )
                    )
                } else {
                    lines.append("")
                }
            }
            cachedPromptLines = lines
            return lines
        }

        var cursorPrefix: String {
            if let cached = cachedCursorPrefix { return cached }
            guard let terminal, cursorColumn > 0,
                  let line = terminal.getActiveLine(row: cursorRow, in: kind) else {
                cachedCursorPrefix = ""
                return ""
            }
            let endCol = min(cursorColumn, line.count)
            let prefix = line.translateToString(
                trimRight: true,
                startCol: 0,
                endCol: endCol,
                skipNullCellsFollowingWide: true
            ) { TerminalSessionScreenReader.cellCharacter($0, in: terminal) }
            cachedCursorPrefix = prefix
            return prefix
        }
    }

    private let backing: Backing
    let cursorRow: Int
    let cursorColumn: Int
    let isAlternateScreen: Bool
    let isCursorHidden: Bool
    let hasKittyKeyboardFlags: Bool
    let isMouseModeActive: Bool

    init(terminal: Terminal, kind: Terminal.BufferKind = .active) {
        let rows = max(0, terminal.rows)
        let cols = max(0, terminal.cols)
        let clampedRow = rows > 0 ? max(0, min(rows - 1, terminal.buffer.y)) : 0
        let clampedCol = max(0, min(cols, terminal.buffer.x))
        self.cursorRow = clampedRow
        self.cursorColumn = clampedCol
        switch kind {
        case .active: self.isAlternateScreen = terminal.isCurrentBufferAlternate
        case .normal: self.isAlternateScreen = false
        case .alt: self.isAlternateScreen = true
        }
        self.isCursorHidden = terminal.isCursorHidden
        self.hasKittyKeyboardFlags = !terminal.keyboardEnhancementFlags.isEmpty
        self.isMouseModeActive = terminal.mouseMode != .off
        self.backing = Backing(
            terminal: terminal,
            kind: kind,
            rows: rows,
            cursorRow: clampedRow,
            cursorColumn: clampedCol
        )
    }

    var visibleLines: [String] { backing.visibleLines }
    var promptLines: [String] { backing.promptLines }
    var cursorPrefix: String { backing.cursorPrefix }

    /// Releases the borrowed `Terminal` reference when `readContent` exits so the reader
    /// cannot retain or touch engine state even if accidentally escaped.
    func invalidate() {
        backing.invalidate()
    }

    @inline(__always)
    static func cellCharacter(_ cell: CharData, in terminal: Terminal) -> Character {
        let ch = terminal.getCharacter(for: cell)
        return ch == "\0" ? " " : ch
    }

    /// Mirrors `SSHShellView.renderLineExcludingDimPlaceholders`: once a prompt glyph
    /// (`❯`, `›`, `➜`, `>`, `λ`) has been seen on the row, any `.dim` suggestion cells
    /// after it are replaced with spaces and leading/trailing spaces are trimmed.
    static func renderLineExcludingDimPlaceholders(_ line: BufferLine, terminal: Terminal) -> String {
        var sawPromptGlyph = false
        let translated = line.translateToString(
            trimRight: true,
            skipNullCellsFollowingWide: true
        ) { cell in
            let ch = cellCharacter(cell, in: terminal)
            if !sawPromptGlyph {
                if ch == "❯" || ch == "›" || ch == "➜" || ch == ">" || ch == "λ" {
                    sawPromptGlyph = true
                }
                return ch
            }
            return cell.attribute.style.contains(.dim) ? " " : ch
        }
        return translated.trimmingCharacters(in: CharacterSet(charactersIn: " "))
    }
}
