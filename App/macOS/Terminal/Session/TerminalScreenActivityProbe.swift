import Foundation
import SwiftTerm

/// High-level activity cue observed directly on the live terminal viewport.
enum TerminalScreenActivitySignal: Equatable, Sendable {
    case none
    /// Active AI CLI execution/thinking/tool-running status line (e.g. `esc to interrupt`, live spinner).
    case aiBusy
    /// Interactive confirmation/permission/approval widget waiting for explicit user choice.
    case aiWaitingApproval
    /// Idle AI CLI composer/input prompt with no active busy or approval cues.
    case aiIdlePrompt
    /// Returned to an ordinary shell prompt (`user@host:~/dir$ `) with TUI modes off.
    case shellPromptReturn
}

/// Pure, testable snapshot of the live bottom viewport region used by `TerminalScreenActivityProbe`.
struct TerminalScreenSnapshot: Equatable, Sendable {
    let bottomLines: [String]
    let cursorLineIndex: Int?
    let cursorColumn: Int
    let isCursorHidden: Bool
    let isAlternateScreen: Bool
    let hasKittyKeyboardFlags: Bool
    let isMouseModeActive: Bool
    let looksLikeIdleShellPromptAtCursor: Bool
    let looksLikeShellPromptReturnAtCursor: Bool
}

/// Classifies real AI CLI runtime state (Claude Code, Codex CLI, Gemini CLI, OpenCode, Aider)
/// directly from the bounded live bottom region of the SwiftTerm screen buffer.
enum TerminalScreenActivityProbe {
    static let maxInspectedNonEmptyRows = 12
    static let boxAndSpaceChars = CharacterSet(charactersIn: "│┃▏╭╮╰╯─━═╌╍┄┅┈┉").union(.whitespacesAndNewlines)
    static let boxRuleChars = CharacterSet(charactersIn: "─━═╌╍┄┅┈┉╭╮╰╯┌┐└┘├┤┬┴┼│┃▏ ")
    static let promptGlyphs: Set<Character> = ["❯", "›", "➜", ">", "λ"]
    static let selectionGlyphs: Set<Character> = ["❯", "›", "●", "▸", ">", "*"]

    static let completedSummaryRegex = try? NSRegularExpression(
        pattern: #"\bfor\s+\d+(?:h\s*\d+m|m\s*\d+s|m|s|ms)\b"#,
        options: [.caseInsensitive]
    )
    static let activeTimerRegex = try? NSRegularExpression(
        pattern: #"(?:\(\s*\d+(?:m\s*\d+s|s)\b|[·•,]\s*\d+(?:m\s*\d+s|s)\b|\b\d+(?:m\s*\d+s|s)\s*[·•)])"#,
        options: [.caseInsensitive]
    )
    static let aiderPromptRegex = try? NSRegularExpression(
        pattern: #"^(?:[a-z0-9._/-]+\s+)?(?:ask|code|architect|help)?>\s*$"#,
        options: [.caseInsensitive]
    )
    static let aiderWaitingRegex = try? NSRegularExpression(
        pattern: #"^waiting\s+for\s+[a-z0-9._:/-]+"#,
        options: [.caseInsensitive]
    )

    struct ComposerRegion {
        let promptIndex: Int
        let topBorderIndex: Int
        let hasAIChrome: Bool
    }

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
            looksLikeShellPromptReturnAtCursor: looksShellReturn
        )
    }

    @MainActor
    static func probe(terminal: SSHShellView) -> TerminalScreenActivitySignal? {
        guard let snapshot = captureSnapshot(from: terminal) else { return nil }
        return classify(snapshot)
    }

    /// Pure classifier operating solely on a `TerminalScreenSnapshot`.
    static func classify(_ snapshot: TerminalScreenSnapshot) -> TerminalScreenActivitySignal {
        let lines = snapshot.bottomLines
        guard !lines.isEmpty else { return .none }

        let composer = findBottomComposerRegion(in: lines, snapshot: snapshot)

        // Live status/spinner window: directly above the composer (if present) or bottom-most 8 rows.
        let busyStartIndex = composer.map { max(0, $0.topBorderIndex - 3) } ?? max(0, lines.count - 8)
        let busySlice = Array(lines[busyStartIndex...])

        // 1. Unmistakable live interrupt hints (`esc to interrupt`, `ctrl+c to interrupt`, etc.) always win.
        if busySlice.contains(where: isExplicitInterruptBusyLine) {
            return .aiBusy
        }

        // 2. Explicit confirmation / permission widgets (checked before `esc to cancel` busy fallback
        //    so `Press enter to confirm or esc to cancel` / `Do you want to proceed?` resolves immediately).
        if composer == nil || composer?.hasAIChrome == false {
            let approvalStart = max(0, lines.count - 10)
            if detectApprovalPrompt(in: Array(lines[approvalStart...])) {
                return .aiWaitingApproval
            }
        }

        // 3. Active spinner glyphs, elapsed-timer working rows, live tool execution (`⎿ Running…`),
        //    or cancel-with-timer status lines (`(esc to cancel, 8s)`).
        for (offset, line) in busySlice.enumerated() {
            let distanceFromBottom = (lines.count - 1) - (busyStartIndex + offset)
            if isActiveSpinnerOrStatusLine(line, distanceFromBottom: distanceFromBottom) {
                return .aiBusy
            }
        }

        // 4. Clean return to a normal shell prompt (TUI modes off).
        if !snapshot.isAlternateScreen,
           !snapshot.hasKittyKeyboardFlags,
           !snapshot.isCursorHidden,
           !snapshot.isMouseModeActive,
           snapshot.looksLikeIdleShellPromptAtCursor,
           snapshot.looksLikeShellPromptReturnAtCursor {
            return .shellPromptReturn
        }

        // 5. Confirmed idle AI CLI composer prompt.
        //    Inside alternate screen, require explicit AI chrome so vim/htop/less never misclassify.
        if let composer, !snapshot.isAlternateScreen || composer.hasAIChrome {
            return .aiIdlePrompt
        }

        return .none
    }
}
