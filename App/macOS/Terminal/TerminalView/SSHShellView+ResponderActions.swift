import AppKit
import Foundation
import SwiftTerm

extension SSHShellView {
    // MARK: - Active Screen Prompt Inspection

    private func activeScreenLine(_ term: Terminal, screenRow: Int) -> BufferLine? {
        term.getActiveLine(row: screenRow)
    }

    /// Translates an active screen row while omitting dim/faint ghost placeholder text
    /// that appears after an AI CLI input prompt (e.g. Claude Code's `❯ Try "..."`).
    private func renderLineExcludingDimPlaceholders(_ line: BufferLine, term: Terminal) -> String {
        var sawPromptGlyph = false
        let translated = line.translateToString(trimRight: true, skipNullCellsFollowingWide: true) { cell in
            let ch = term.getCharacter(for: cell)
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

    /// Scans the active screen bottom-up to locate the actual AI CLI input prompt row
    /// (`❯` / `›` / `➜` / `>`) even when Ink/TUI frameworks hide the hardware cursor
    /// and park `buffer.y` on the bottom footer/status line.
    func currentInteractivePromptLine() -> String? {
        let term = getTerminal()
        let rows = term.rows
        guard rows > 0 else { return nil }

        let boxAndSpaceChars = CharacterSet(charactersIn: "│┃▏╭╮╰╯─━═╌╍┄┅┈┉").union(.whitespacesAndNewlines)
        let promptGlyphs: Set<Character> = ["❯", "›", "➜", ">", "λ"]

        // Find the bottom-most non-empty row on the active screen.
        var lastContentRow = min(rows - 1, max(0, term.buffer.y))
        for r in stride(from: rows - 1, through: 0, by: -1) {
            if let line = activeScreenLine(term, screenRow: r), line.getTrimmedLength() > 0 {
                lastContentRow = r
                break
            }
        }

        let scanFloor = max(0, lastContentRow - 16)
        for r in stride(from: lastContentRow, through: scanFloor, by: -1) {
            guard let line = activeScreenLine(term, screenRow: r) else { continue }
            let raw = renderLineExcludingDimPlaceholders(line, term: term)
            let trimmed = raw.trimmingCharacters(in: boxAndSpaceChars)
            guard !trimmed.isEmpty else { continue }
            if TerminalTitleResolver.looksLikeTUIStatusOrChrome(trimmed) {
                continue
            }
            guard let first = trimmed.first, promptGlyphs.contains(first) else {
                continue
            }

            // Found the bottom-most active prompt row. Collect up to 2 wrapped continuation lines
            // inside the input box (before closing box rule `───` / `╰──` or footer chrome).
            var combined = trimmed
            if r + 1 <= lastContentRow {
                for contRow in (r + 1)...min(lastContentRow, r + 2) {
                    guard let nextLine = activeScreenLine(term, screenRow: contRow) else { break }
                    let nextRaw = renderLineExcludingDimPlaceholders(nextLine, term: term)
                    let nextTrimmed = nextRaw.trimmingCharacters(in: boxAndSpaceChars)
                    if nextTrimmed.isEmpty { break }
                    if TerminalTitleResolver.looksLikeTUIStatusOrChrome(nextTrimmed) { break }
                    if let nextFirst = nextTrimmed.first, promptGlyphs.contains(nextFirst) { break }
                    combined += " " + nextTrimmed
                }
            }

            let parsed = TerminalTitleResolver.extractInteractiveCLIPromptTopic(
                fromEchoedRow: combined,
                requirePromptMarker: true
            )
            if parsed.isSessionReset || parsed.topic != nil {
                return combined
            }
            // The active input prompt itself was empty (or rejected like `yes` / `1` / `/usage`).
            // Stop scanning so we never pick up an older historical `❯` turn higher on the screen.
            return nil
        }

        // Clean fallback for AI CLIs that do not render a recognized prompt glyph:
        // use locally typed text (still filtered by `extractInteractiveCLIPromptTopic`), never footer chrome.
        let typed = typedPromptBuffer.trimmingCharacters(in: .whitespacesAndNewlines)
        if typed.count >= 2 {
            return "❯ \(typed)"
        }
        return nil
    }

    func currentEchoedCursorRow() -> String {
        let term = getTerminal()
        let raw = activeScreenLine(term, screenRow: term.buffer.y)?
            .translateToString(trimRight: true, skipNullCellsFollowingWide: true) ?? ""
        // Strip Zsh/p10k right-aligned RPROMPT separated by >= 4 spaces
        if let rpromptGap = raw.range(of: "    ") {
            return String(raw[..<rpromptGap.lowerBound])
        }
        return raw
    }

    func resetLocalTerminalState() {
        // Soft reset DECSTR + disable stuck mouse reporting / bracketed paste / kitty flags
        feed(text: "\u{1b}[!p\u{1b}[?1000l\u{1b}[?1002l\u{1b}[?1003l\u{1b}[?1006l\u{1b}[?2004l\u{1b}[?25h")
        selectNone()
    }

    // MARK: - Context Menu & Main Menu Responder Actions

    @objc func contextOpenLink(_ sender: Any?) {
        guard let item = sender as? NSMenuItem, let url = item.representedObject as? URL else { return }
        NSWorkspace.shared.open(url)
    }

    @objc func contextCopyLink(_ sender: Any?) {
        guard let item = sender as? NSMenuItem, let urlText = item.representedObject as? String, !urlText.isEmpty else { return }
        clipboard.clearContents()
        clipboard.setString(urlText, forType: .string)
        clipboardCopiedFeedback?()
    }

    @objc func contextPasteDirectly(_ sender: Any?) {
        guard acceptsShellInput, let text = clipboard.string(forType: .string), !text.isEmpty else { return }
        sendPasteTextDirectly(text)
    }

    @objc func contextClearSelection(_ sender: Any?) { selectNone() }
    @objc func contextFindInOutput(_ sender: Any?) { findInOutput() }
    @objc func contextClearScreen(_ sender: Any?) { clearRequested?() }
    @objc func contextResetTerminalState(_ sender: Any?) {
        if let resetTerminalStateRequested {
            resetTerminalStateRequested()
        } else {
            resetLocalTerminalState()
        }
    }
    @objc func contextOpenNewTab(_ sender: Any?) { newTabRequested?() }
    @objc func contextOpenNewTabInCurrentDirectory(_ sender: Any?) { newTabInCurrentDirectoryRequested?() }
    @objc func contextOpenSFTP(_ sender: Any?) { openSFTPRequested?() }
    @objc func contextUpgradePeerDirect(_ sender: Any?) { upgradePeerDirectRequested?() }

    @objc func contextToggleOptionAsMeta(_ sender: Any?) {
        if let toggleOptionAsMetaRequested {
            toggleOptionAsMetaRequested()
        } else {
            optionAsMetaKey.toggle()
        }
    }

    @objc func contextToggleCopyOnSelect(_ sender: Any?) {
        if let toggleCopyOnSelectRequested {
            toggleCopyOnSelectRequested()
        } else {
            copyOnSelectEnabled.toggle()
        }
    }

    @objc func contextToggleAllowOSC52(_ sender: Any?) {
        if let toggleAllowOSC52Requested {
            toggleAllowOSC52Requested()
        } else {
            allowOSC52ClipboardEnabled.toggle()
        }
    }

    @objc func contextToggleMouseReporting(_ sender: Any?) {
        if let toggleAllowMouseReportingRequested {
            toggleAllowMouseReportingRequested()
        } else {
            allowMouseReporting.toggle()
        }
    }

    @objc func contextToggleRightClickMouseReporting(_ sender: Any?) {
        if let toggleRightClickMouseReportingRequested {
            toggleRightClickMouseReportingRequested()
        } else {
            allowRightClickMouseReporting.toggle()
        }
    }

    @objc func contextCloseSplitPane(_ sender: Any?) { closeSplitPaneRequested?() }

    @objc func contextToggleMetalRenderer(_ sender: Any?) {
        if let toggleMetalRendererRequested {
            toggleMetalRendererRequested()
        } else {
            metalRendererEnabled.toggle()
        }
    }

    @objc func sshmonSplitRight(_ sender: Any?) {
        splitRightRequested?()
    }

    @objc func sshmonSplitDown(_ sender: Any?) {
        splitDownRequested?()
    }

    @objc func sshmonCloseSplitOrTab(_ sender: Any?) {
        closeTabRequested?()
    }

    @objc func sshmonFocusNextPane(_ sender: Any?) {
        focusNextPaneRequested?()
    }

    @objc func sshmonFocusPreviousPane(_ sender: Any?) {
        focusPreviousPaneRequested?()
    }

    @objc func sshmonClearScrollback(_ sender: Any?) {
        clearRequested?()
    }

    @objc func sshmonZoomIn(_ sender: Any?) {
        fontAdjustment?(1)
    }

    @objc func sshmonZoomOut(_ sender: Any?) {
        fontAdjustment?(-1)
    }

    @objc func sshmonZoomReset(_ sender: Any?) {
        resetFontRequested?()
    }

    @objc func sshmonReconnectSession(_ sender: Any?) {
        reconnectRequested?()
    }

    @objc func contextPerformConnectionAction(_ sender: Any?) {
        if let item = sender as? NSMenuItem, let action = item.representedObject as? () -> Void {
            action()
        } else {
            connectionMenuAction?()?.action()
        }
    }

    func validateTerminalUserInterfaceItem(
        _ item: NSValidatedUserInterfaceItem,
        superValidate: (NSValidatedUserInterfaceItem) -> Bool
    ) -> Bool {
        switch item.action {
        case #selector(copy(_:)):
            return hasSelection && !(getSelection()?.isEmpty ?? true)
        case #selector(paste(_:)), #selector(contextPasteDirectly(_:)):
            return acceptsShellInput
        case #selector(selectAll(_:)),
             #selector(contextClearSelection(_:)),
             #selector(contextOpenLink(_:)),
             #selector(contextCopyLink(_:)),
             #selector(contextFindInOutput(_:)),
             #selector(contextClearScreen(_:)),
             #selector(contextResetTerminalState(_:)),
             #selector(contextToggleOptionAsMeta(_:)),
             #selector(contextToggleCopyOnSelect(_:)),
             #selector(contextToggleAllowOSC52(_:)),
             #selector(contextToggleMouseReporting(_:)),
             #selector(contextToggleRightClickMouseReporting(_:)),
             #selector(contextToggleMetalRenderer(_:)),
             #selector(contextPerformConnectionAction(_:)):
            return true
        case #selector(sshmonSplitRight(_:)):
            return splitRightRequested != nil && (canSplitProvider?() ?? true)
        case #selector(sshmonSplitDown(_:)):
            return splitDownRequested != nil && (canSplitProvider?() ?? true)
        case #selector(contextCloseSplitPane(_:)):
            return closeSplitPaneRequested != nil && (hasSplitsProvider?() ?? false)
        case #selector(sshmonCloseSplitOrTab(_:)):
            return closeTabRequested != nil
        case #selector(sshmonFocusNextPane(_:)):
            return focusNextPaneRequested != nil && (hasSplitsProvider?() ?? false)
        case #selector(sshmonFocusPreviousPane(_:)):
            return focusPreviousPaneRequested != nil && (hasSplitsProvider?() ?? false)
        case #selector(sshmonClearScrollback(_:)):
            return clearRequested != nil
        case #selector(sshmonZoomIn(_:)), #selector(sshmonZoomOut(_:)):
            return fontAdjustment != nil
        case #selector(sshmonZoomReset(_:)):
            return resetFontRequested != nil
        case #selector(sshmonReconnectSession(_:)):
            return reconnectRequested != nil && (canReconnectProvider?() ?? true)
        case #selector(contextOpenNewTab(_:)):
            return newTabRequested != nil
        case #selector(contextOpenNewTabInCurrentDirectory(_:)):
            return newTabInCurrentDirectoryRequested != nil
        case #selector(contextOpenSFTP(_:)):
            return openSFTPRequested != nil
        case #selector(contextUpgradePeerDirect(_:)):
            return upgradePeerDirectRequested != nil
        default:
            return superValidate(item)
        }
    }
}
