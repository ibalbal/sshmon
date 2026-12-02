import AppKit
import Foundation
import SwiftTerm

extension SSHShellView {
    // MARK: - Active Screen Prompt Inspection

    private func activeScreenLine(_ term: Terminal, screenRow: Int) -> BufferLine? {
        term.getActiveLine(row: screenRow)
    }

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

    func currentInteractivePromptLine() -> String? {
        let term = getTerminal()
        let rows = term.rows
        guard rows > 0 else { return nil }

        let boxAndSpaceChars = CharacterSet(charactersIn: "│┃▏╭╮╰╯─━═╌╍┄┅┈┉").union(.whitespacesAndNewlines)
        let promptGlyphs: Set<Character> = ["❯", "›", "➜", ">", "λ"]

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
            return nil
        }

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
        if let rpromptGap = raw.range(of: "    ") {
            return String(raw[..<rpromptGap.lowerBound])
        }
        return raw
    }

    func resetLocalTerminalState() {
        resetTerminalModesPreservingHistory()
    }

    // MARK: - Context Menu & Main Menu Responder Actions

    @objc func contextOpenLink(_ sender: Any?) {
        guard let item = sender as? NSMenuItem, let url = item.representedObject as? URL else { return }
        browserOpener(url)
    }

    @objc func contextOpenSemanticLink(_ sender: Any?) {
        guard let item = sender as? NSMenuItem, let hit = item.representedObject as? SemanticLinkHit else { return }
        handleSemanticLinkActivation(hit: hit, rawLink: hit.displayString, params: [:])
    }

    @objc func contextPreviewRemoteFile(_ sender: Any?) {
        guard let item = sender as? NSMenuItem, let path = item.representedObject as? String, !path.isEmpty else { return }
        openRemoteFileInQuickLookRequested?(path)
    }

    @objc func contextOpenLocalhostDirect(_ sender: Any?) {
        guard let item = sender as? NSMenuItem, let url = item.representedObject as? URL else { return }
        if let openLocalhostDirectRequested {
            openLocalhostDirectRequested(url)
        } else {
            browserOpener(url)
        }
    }

    @objc func contextCopyLink(_ sender: Any?) {
        guard let item = sender as? NSMenuItem, let urlText = item.representedObject as? String, !urlText.isEmpty else { return }
        clipboard.clearContents()
        clipboard.setString(urlText, forType: .string)
        clipboardCopiedFeedback?()
    }

    @objc func contextCopySpecificBlockOutput(_ sender: Any?) {
        guard let item = sender as? NSMenuItem, let block = item.representedObject as? SemanticCommandBlock else { return }
        _ = copyCommandBlockOutput(block, includeCommand: false)
    }

    @objc func contextCopySpecificBlockCommandAndOutput(_ sender: Any?) {
        guard let item = sender as? NSMenuItem, let block = item.representedObject as? SemanticCommandBlock else { return }
        _ = copyCommandBlockOutput(block, includeCommand: true)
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
        if let toggleOptionAsMetaRequested { toggleOptionAsMetaRequested() }
        else { optionAsMetaKey.toggle() }
    }

    @objc func contextToggleCopyOnSelect(_ sender: Any?) {
        if let toggleCopyOnSelectRequested { toggleCopyOnSelectRequested() }
        else { copyOnSelectEnabled.toggle() }
    }

    @objc func contextToggleAllowOSC52(_ sender: Any?) {
        if let toggleAllowOSC52Requested { toggleAllowOSC52Requested() }
        else { allowOSC52ClipboardEnabled.toggle() }
    }

    @objc func contextToggleMouseReporting(_ sender: Any?) {
        if let toggleAllowMouseReportingRequested { toggleAllowMouseReportingRequested() }
        else { allowMouseReporting.toggle() }
    }

    @objc func contextToggleRightClickMouseReporting(_ sender: Any?) {
        if let toggleRightClickMouseReportingRequested { toggleRightClickMouseReportingRequested() }
        else { allowRightClickMouseReporting.toggle() }
    }

    @objc func contextToggleFontLigatures(_ sender: Any?) {
        if let toggleFontLigaturesRequested { toggleFontLigaturesRequested() }
        else { fontLigaturesEnabled.toggle() }
    }

    @objc func contextToggleVisualBell(_ sender: Any?) {
        if let toggleVisualBellRequested { toggleVisualBellRequested() }
        else { visualBellEnabled.toggle() }
    }

    @objc func contextCloseSplitPane(_ sender: Any?) { closeSplitPaneRequested?() }

    @objc func contextToggleMetalRenderer(_ sender: Any?) {
        if let toggleMetalRendererRequested { toggleMetalRendererRequested() }
        else { metalRendererEnabled.toggle() }
    }

    @objc func sshmonSplitRight(_ sender: Any?) { splitRightRequested?() }
    @objc func sshmonSplitDown(_ sender: Any?) { splitDownRequested?() }
    @objc func sshmonCloseSplitOrTab(_ sender: Any?) { closeTabRequested?() }
    @objc func sshmonFocusNextPane(_ sender: Any?) { focusNextPaneRequested?() }
    @objc func sshmonFocusPreviousPane(_ sender: Any?) { focusPreviousPaneRequested?() }
    @objc func sshmonClearScrollback(_ sender: Any?) { clearRequested?() }
    @objc func sshmonZoomIn(_ sender: Any?) { fontAdjustment?(1) }
    @objc func sshmonZoomOut(_ sender: Any?) { fontAdjustment?(-1) }
    @objc func sshmonZoomReset(_ sender: Any?) { resetFontRequested?() }
    @objc func sshmonReconnectSession(_ sender: Any?) { reconnectRequested?() }
    @objc func sshmonJumpPreviousPrompt(_ sender: Any?) { _ = jumpToPreviousCommandPrompt() }
    @objc func sshmonJumpNextPrompt(_ sender: Any?) { _ = jumpToNextCommandPrompt() }
    @objc func sshmonCopyLastCommandOutput(_ sender: Any?) { _ = copyLastCommandOutput(includeCommand: false) }
    @objc func sshmonCopyLastCommandAndOutput(_ sender: Any?) { _ = copyLastCommandOutput(includeCommand: true) }
    @objc func sshmonOpenCommandPalette(_ sender: Any?) { openCommandPaletteRequested?() }
    @objc func sshmonToggleBroadcastInput(_ sender: Any?) { toggleBroadcastInputRequested?() }
    @objc func sshmonInjectShellIntegration(_ sender: Any?) { injectShellIntegrationRequested?() }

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
             #selector(contextOpenSemanticLink(_:)),
             #selector(contextPreviewRemoteFile(_:)),
             #selector(contextOpenLocalhostDirect(_:)),
             #selector(contextCopyLink(_:)),
             #selector(contextCopySpecificBlockOutput(_:)),
             #selector(contextCopySpecificBlockCommandAndOutput(_:)),
             #selector(contextFindInOutput(_:)),
             #selector(contextClearScreen(_:)),
             #selector(contextResetTerminalState(_:)),
             #selector(contextToggleOptionAsMeta(_:)),
             #selector(contextToggleCopyOnSelect(_:)),
             #selector(contextToggleAllowOSC52(_:)),
             #selector(contextToggleMouseReporting(_:)),
             #selector(contextToggleRightClickMouseReporting(_:)),
             #selector(contextToggleFontLigatures(_:)),
             #selector(contextToggleVisualBell(_:)),
             #selector(contextToggleMetalRenderer(_:)),
             #selector(contextPerformConnectionAction(_:)):
            return true
        case #selector(sshmonJumpPreviousPrompt(_:)):
            return !isAlternateScreen && !getTerminal().semanticCommandBlocks.isEmpty
        case #selector(sshmonJumpNextPrompt(_:)):
            return !isAlternateScreen && (!getTerminal().semanticCommandBlocks.isEmpty || scrollbackDistance > 0)
        case #selector(sshmonCopyLastCommandOutput(_:)),
             #selector(sshmonCopyLastCommandAndOutput(_:)):
            return !getTerminal().semanticCommandBlocks.isEmpty
        case #selector(sshmonInjectShellIntegration(_:)):
            return injectShellIntegrationRequested != nil && acceptsShellInput
        case #selector(sshmonOpenCommandPalette(_:)):
            return openCommandPaletteRequested != nil
        case #selector(sshmonToggleBroadcastInput(_:)):
            if let menuItem = item as? NSMenuItem {
                menuItem.state = (isBroadcastInputActiveProvider?() ?? false) ? .on : .off
            }
            return toggleBroadcastInputRequested != nil && (hasSplitsProvider?() ?? false)
        case #selector(sshmonSplitRight(_:)):
            return splitRightRequested != nil && (canSplitProvider?() ?? true)
        case #selector(sshmonSplitDown(_:)):
            return splitDownRequested != nil && (canSplitProvider?() ?? true)
        case #selector(contextCloseSplitPane(_:)):
            return closeSplitPaneRequested != nil && (hasSplitsProvider?() ?? false)
        case #selector(sshmonCloseSplitOrTab(_:)):
            return closeTabRequested != nil
        case #selector(sshmonFocusNextPane(_:)), #selector(sshmonFocusPreviousPane(_:)):
            return focusNextPaneRequested != nil && (hasSplitsProvider?() ?? false)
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
