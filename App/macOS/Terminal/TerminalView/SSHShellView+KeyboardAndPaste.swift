import AppKit
import Foundation
import SwiftTerm

extension SSHShellView {
    func handlePerformKeyEquivalent(
        with event: NSEvent,
        superPerform: (NSEvent) -> Bool
    ) -> Bool {
        let mods = event.modifierFlags.intersection([.command, .control, .option, .shift])
        guard ownsInputResponder else {
            return superPerform(event)
        }

        // Ctrl+Tab / Ctrl+Shift+Tab switches terminal tabs
        if event.keyCode == 48 && (mods == [.control] || mods == [.control, .shift]) {
            if let switchTabByDeltaRequested {
                switchTabByDeltaRequested(mods.contains(.shift) ? -1 : 1)
                return true
            }
        }

        // Option+Shift+Cmd+C copies last OSC 133 command output
        if mods == [.command, .option, .shift] {
            let chars = event.charactersIgnoringModifiers?.lowercased() ?? ""
            if chars == "c" {
                _ = copyLastCommandOutput(includeCommand: false)
                return true
            }
        }

        // Cmd+Shift shortcuts: Command Palette (`⇧⌘P`), Prompt Jump (`⇧⌘↑`/`⇧⌘↓`), Split Down (`⇧⌘D`), Tab Step
        if mods == [.command, .shift] {
            let chars = event.charactersIgnoringModifiers ?? ""
            let lower = chars.lowercased()
            if lower == "p", let openCommandPaletteRequested {
                openCommandPaletteRequested()
                return true
            }
            if !isAlternateScreen {
                let scalarVal = chars.unicodeScalars.first.map { Int($0.value) }
                if event.keyCode == 126 || scalarVal == NSUpArrowFunctionKey {
                    _ = jumpToPreviousCommandPrompt()
                    return true
                }
                if event.keyCode == 125 || scalarVal == NSDownArrowFunctionKey {
                    _ = jumpToNextCommandPrompt()
                    return true
                }
            }
            if lower == "d", let splitDownRequested {
                splitDownRequested()
                return true
            }
            if chars == "[" || chars == "{" || event.keyCode == 123 {
                if let switchTabByDeltaRequested {
                    switchTabByDeltaRequested(-1)
                    return true
                }
            }
            if chars == "]" || chars == "}" || event.keyCode == 124 {
                if let switchTabByDeltaRequested {
                    switchTabByDeltaRequested(1)
                    return true
                }
            }
            if chars == "+" || chars == "=" {
                fontAdjustment?(1)
                return true
            }
            if chars == "-" || chars == "_" {
                fontAdjustment?(-1)
                return true
            }
            if lower == "g" {
                findMatch(next: false)
                return true
            }
        }

        // Option+Cmd+I toggles Broadcast Input across split panes; Option+Cmd+Arrow cycles focus across split panes
        if mods == [.command, .option] {
            let lower = event.charactersIgnoringModifiers?.lowercased() ?? ""
            if lower == "i", let toggleBroadcastInputRequested {
                toggleBroadcastInputRequested()
                return true
            }
            let scalarVal = event.charactersIgnoringModifiers?.unicodeScalars.first.map { Int($0.value) }
            if event.keyCode == 123 || event.keyCode == 126
                || scalarVal == NSLeftArrowFunctionKey || scalarVal == NSUpArrowFunctionKey {
                if let focusPreviousPaneRequested {
                    focusPreviousPaneRequested()
                    return true
                }
            }
            if event.keyCode == 124 || event.keyCode == 125
                || scalarVal == NSRightArrowFunctionKey || scalarVal == NSDownArrowFunctionKey {
                if let focusNextPaneRequested {
                    focusNextPaneRequested()
                    return true
                }
            }
        }

        guard mods == [.command] else {
            return superPerform(event)
        }
        let key = event.charactersIgnoringModifiers?.lowercased() ?? ""
        let isEditingTextField = (window?.firstResponder is NSTextView)
        let isDirectTerminalResponder = (window?.firstResponder === self) || (!isEditingTextField && ownsInputResponder)
        if isDirectTerminalResponder && !isAlternateScreen {
            switch event.keyCode {
            case 126: // Cmd+Up Arrow: jump to top of scrollback
                scrollAccumulator.reset()
                scroll(toPosition: 0)
                subRowPixelOffset = 0
                showScrollIndicator()
                fadeScrollIndicator()
                (superview as? TerminalContainer)?.refreshSemanticCommandGutter()
                notifyViewport()
                return true
            case 125: // Cmd+Down Arrow: jump to latest bottom
                returnToLatest()
                return true
            case 116: // Cmd+PageUp
                scrollAccumulator.reset()
                pageUp()
                subRowPixelOffset = 0
                showScrollIndicator()
                fadeScrollIndicator()
                (superview as? TerminalContainer)?.refreshSemanticCommandGutter()
                notifyViewport()
                return true
            case 121: // Cmd+PageDown
                scrollAccumulator.reset()
                pageDown()
                subRowPixelOffset = 0
                showScrollIndicator()
                fadeScrollIndicator()
                (superview as? TerminalContainer)?.refreshSemanticCommandGutter()
                notifyViewport()
                return true
            default:
                break
            }
        }
        if isDirectTerminalResponder {
            switch key {
            case "c":
                if hasSelection, let text = getSelection(), !text.isEmpty {
                    copy(self)
                }
                return true
            case "v":
                if acceptsShellInput {
                    paste(self)
                }
                return true
            case "a":
                selectAll(self)
                return true
            default:
                break
            }
        }
        if let digit = Int(key), (1...9).contains(digit), let selectTabIndexRequested {
            selectTabIndexRequested(digit)
            return true
        }
        switch key {
        case "o":
            if let openCommandPaletteRequested {
                openCommandPaletteRequested()
                return true
            }
            return superPerform(event)
        case "d":
            if let splitRightRequested {
                splitRightRequested()
                return true
            }
            return superPerform(event)
        case "t":
            if let newTabRequested {
                newTabRequested()
                return true
            }
            return superPerform(event)
        case "w":
            if let closeTabRequested {
                closeTabRequested()
                return true
            }
            return superPerform(event)
        case "f": findInOutput()
        case "g": findMatch(next: true)
        case "+", "=": fontAdjustment?(1)
        case "-": fontAdjustment?(-1)
        case "0": resetFontRequested?()
        case "k": clearRequested?()
        default: return superPerform(event)
        }
        return true
    }

    func handleKeyDown(with event: NSEvent, superKeyDown: (NSEvent) -> Void) {
        guard acceptsShellInput else {
            if event.modifierFlags.intersection([.command, .control, .option]).isEmpty
                && (event.keyCode == 36 || event.keyCode == 76) {
                sshmonReconnectSession(nil)
                return
            }
            if event.modifierFlags.contains(.command) {
                nextResponder?.keyDown(with: event)
            }
            return
        }
        let mods = event.modifierFlags.intersection([.command, .control, .option])
        let hasShift = event.modifierFlags.contains(.shift)
        let term = getTerminal()
        let isReturnKey = event.keyCode == 36 || event.keyCode == 76
        let isShiftedNewlineEdit = isReturnKey && hasShift && (!term.keyboardEnhancementFlags.isEmpty || term.modifyOtherKeys > 0)
        let isControlC = (mods == .control && event.charactersIgnoringModifiers?.lowercased() == "c")
        let isControlUOrD = (mods == .control && {
            let ch = event.charactersIgnoringModifiers?.lowercased()
            return ch == "u" || ch == "d"
        }())
        if isShiftedNewlineEdit {
            markUserTyping(.now)
            if !typedPromptBuffer.isEmpty && typedPromptBuffer.count < 240 {
                mutateTypedPromptBuffer { $0.append(" ") }
            }
        } else if isReturnKey || isControlC {
            markUserTyping(nil)
        } else if !mods.contains(.command) {
            markUserTyping(.now)
        }
        if !hasMarkedText() {
            if isControlUOrD || event.keyCode == 53 || event.keyCode == 126 || event.keyCode == 125 {
                mutateTypedPromptBuffer { $0 = "" }
            } else if mods.isEmpty && event.keyCode == 51 && !typedPromptBuffer.isEmpty {
                mutateTypedPromptBuffer { $0.removeLast() }
            }
            let inInteractiveCLI = isInteractiveCLISessionProvider?() == true
            if mods.isEmpty && !hasShift && isReturnKey {
                if inInteractiveCLI {
                    let candidate = currentInteractivePromptLine() ?? ""
                    mutateTypedPromptBuffer { $0 = "" }
                    commandLineSubmitted?(candidate)
                } else if !isAlternateScreen {
                    let rawRow = currentEchoedCursorRow()
                    mutateTypedPromptBuffer { $0 = "" }
                    commandLineSubmitted?(rawRow)
                } else {
                    mutateTypedPromptBuffer { $0 = "" }
                }
            } else if isControlC {
                mutateTypedPromptBuffer { $0 = "" }
                if !isAlternateScreen {
                    interruptSent?()
                }
            }
        }
        if !mods.contains(.command) {
            resetCursorBlink()
        }
        superKeyDown(event)
    }

    func handleInsertText(
        _ string: Any,
        replacementRange: NSRange,
        superInsertText: (Any, NSRange) -> Void
    ) {
        let committedText = (string as? NSAttributedString)?.string ?? (string as? String)
        if acceptsShellInput, let committedText, !committedText.isEmpty,
           !committedText.contains("\r"), !committedText.contains("\n") {
            markUserTyping(.now)
            let remaining = 240 - typedPromptBuffer.count
            if remaining > 0 {
                let printable = String(committedText.unicodeScalars.filter { scalar in
                    scalar.value >= 0x20 && scalar.value != 0x7F && !(0x80...0x9F).contains(scalar.value)
                })
                if !printable.isEmpty {
                    mutateTypedPromptBuffer { $0.append(String(printable.prefix(remaining))) }
                }
            }
        }
        superInsertText(string, replacementRange)
    }

    // MARK: - Paste Interception & OSC 52 Clipboard Policy (`Allow` / `Toast Confirm` / `Block`)

    static let maxOSC52ClipboardBytes = 1_048_576

    // Safe write-only OSC 52 support (never allows clipboard reads; bounded to 1 MB UTF-8).
    func handleOSC52ClipboardCopy(content: Data) {
        guard osc52Policy != .block,
              !content.isEmpty,
              content.count <= Self.maxOSC52ClipboardBytes,
              let text = String(data: content, encoding: .utf8),
              !text.isEmpty else {
            return
        }
        switch osc52Policy {
        case .allow:
            clipboard.clearContents()
            clipboard.setString(text, forType: .string)
            clipboardCopiedFeedback?()
        case .confirmToast:
            osc52ConfirmRequested?(text, content.count)
        case .block:
            return
        }
    }

    nonisolated static func sanitizePastedText(_ raw: String, bracketedMode: Bool = true) -> String {
        _ = bracketedMode
        return TerminalView.sanitizePastedText(raw)
    }

    func handlePasteText(_ rawText: String) {
        guard acceptsShellInput, !rawText.isEmpty else { return }
        let bracketed = getTerminal().bracketedPasteMode
        let sanitized = Self.sanitizePastedText(rawText, bracketedMode: bracketed)
        guard !sanitized.isEmpty else { return }
        let requiresConfirmation = rawText.contains("\u{1b}[201~")
            || rawText.contains("\u{009b}201~")
            || rawText.contains("\n")
            || rawText.contains("\r")
        if requiresConfirmation, confirmMultilinePasteEnabled, let multilinePasteRequested {
            multilinePasteRequested(sanitized)
            return
        }
        sendPasteTextDirectly(sanitized)
    }

    func encodedPasteBytes(for text: String) -> [UInt8]? {
        guard acceptsShellInput, !text.isEmpty else { return nil }
        let bracketed = getTerminal().bracketedPasteMode
        let sanitized = Self.sanitizePastedText(text, bracketedMode: bracketed)
        guard !sanitized.isEmpty else { return nil }
        let normalized = sanitized
            .replacingOccurrences(of: "\r\n", with: "\r")
            .replacingOccurrences(of: "\n", with: "\r")
        let payload = bracketed ? "\u{1b}[200~\(normalized)\u{1b}[201~" : normalized
        return Array(payload.utf8)
    }

    func sendPasteTextDirectly(_ text: String) {
        guard let bytes = encodedPasteBytes(for: text) else { return }
        sendSessionBytes(bytes)
        requestFocusWhenAttached()
    }

    static func shellEscapePath(_ raw: String) -> String {
        let safe = String(raw.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) })
        return "'" + safe.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
