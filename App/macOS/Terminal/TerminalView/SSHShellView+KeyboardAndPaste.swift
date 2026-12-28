import AppKit
import Carbon.HIToolbox
import Foundation
import SSHMonCore
import SwiftTerm

extension SSHShellView {
    // MARK: - Key Equivalents, Keyboard Input & Broadcast Forwarding

    func handlePerformKeyEquivalent(
        with event: NSEvent,
        superPerform: (NSEvent) -> Bool
    ) -> Bool {
        let mods = event.modifierFlags.intersection([.command, .control, .option, .shift])
        guard ownsInputResponder else {
            return superPerform(event)
        }

        if !event.isARepeat { keyPressRoutes[event.keyCode] = .local }

        // Keep Shift+Tab inside the terminal when directly focused so AppKit key-view loop never steals focus.
        if event.keyCode == UInt16(kVK_Tab), mods == [.shift], window?.firstResponder === self, !hasMarkedText() {
            handleKeyDown(with: event)
            return true
        }

        // Ctrl+Tab / Ctrl+Shift+Tab switches terminal tabs.
        if event.keyCode == UInt16(kVK_Tab) && (mods == [.control] || mods == [.control, .shift]) {
            if let switchTabByDeltaRequested {
                switchTabByDeltaRequested(mods.contains(.shift) ? -1 : 1)
                return true
            }
        }

        // Option+Shift+Cmd+C copies last OSC 133 command output.
        if mods == [.command, .option, .shift] {
            let chars = event.charactersIgnoringModifiers?.lowercased() ?? ""
            if chars == "c" {
                Task { @MainActor [weak self] in
                    _ = await self?.copyLastCommandOutput(includeCommand: false)
                }
                return true
            }
        }

        // Cmd+Shift shortcuts: Command Palette, Prompt Jump, Split Down, Tab Step, Font Zoom, Find Previous.
        if mods == [.command, .shift] {
            let chars = event.charactersIgnoringModifiers ?? ""
            let lower = chars.lowercased()
            if lower == "p", let openCommandPaletteRequested {
                openCommandPaletteRequested()
                return true
            }
            if !isAlternateScreen {
                let scalarVal = chars.unicodeScalars.first.map { Int($0.value) }
                if event.keyCode == UInt16(kVK_UpArrow) || scalarVal == NSUpArrowFunctionKey {
                    _ = jumpToPreviousCommandPrompt()
                    return true
                }
                if event.keyCode == UInt16(kVK_DownArrow) || scalarVal == NSDownArrowFunctionKey {
                    _ = jumpToNextCommandPrompt()
                    return true
                }
            }
            if lower == "d", let splitDownRequested {
                splitDownRequested()
                return true
            }
            if chars == "[" || chars == "{" || event.keyCode == UInt16(kVK_LeftArrow) {
                if let switchTabByDeltaRequested {
                    switchTabByDeltaRequested(-1)
                    return true
                }
            }
            if chars == "]" || chars == "}" || event.keyCode == UInt16(kVK_RightArrow) {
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

        // Option+Cmd+I toggles Broadcast Input; Option+Cmd+O toggles Option-as-Meta;
        // Option+Cmd+Arrow cycles focus across split panes.
        if mods == [.command, .option] {
            let lower = event.charactersIgnoringModifiers?.lowercased() ?? ""
            if lower == "i", let toggleBroadcastInputRequested {
                toggleBroadcastInputRequested()
                return true
            }
            if lower == "o" {
                contextToggleOptionAsMeta(self)
                return true
            }
            let scalarVal = event.charactersIgnoringModifiers?.unicodeScalars.first.map { Int($0.value) }
            if event.keyCode == UInt16(kVK_LeftArrow) || event.keyCode == UInt16(kVK_UpArrow)
                || scalarVal == NSLeftArrowFunctionKey || scalarVal == NSUpArrowFunctionKey {
                if let focusPreviousPaneRequested {
                    focusPreviousPaneRequested()
                    return true
                }
            }
            if event.keyCode == UInt16(kVK_RightArrow) || event.keyCode == UInt16(kVK_DownArrow)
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
            switch Int(event.keyCode) {
            case kVK_UpArrow:
                scrollToHistoryTop()
                return true
            case kVK_DownArrow, kVK_End:
                returnToLatest()
                return true
            case kVK_PageUp:
                scrollByPages(-1)
                return true
            case kVK_PageDown:
                scrollByPages(1)
                return true
            default:
                break
            }
        }

        if isDirectTerminalResponder {
            switch key {
            case "c":
                copy(self)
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
        case "f":
            findInOutput()
        case "g":
            findMatch(next: true)
        case "+", "=":
            fontAdjustment?(1)
        case "-":
            fontAdjustment?(-1)
        case "0":
            resetFontRequested?()
        case "k":
            contextClearScreen(self)
        default:
            return superPerform(event)
        }
        return true
    }

    func handleKeyDown(with event: NSEvent) {
        // Only emitting a physical press transfers its release to the terminal.
        // Repeats and modifier changes cannot change the original destination.
        if !event.isARepeat { keyPressRoutes[event.keyCode] = .local }
        guard acceptsShellInput else {
            if event.modifierFlags.intersection([.command, .control, .option]).isEmpty
                && (event.keyCode == UInt16(kVK_Return) || event.keyCode == UInt16(kVK_ANSI_KeypadEnter)) {
                sessionCommands().first { $0.action == .attach }?.perform()
                return
            }
            if event.modifierFlags.contains(.command) {
                nextResponder?.keyDown(with: event)
            }
            return
        }

        // Preserve active selection on Command-modified keyDown (e.g. ⌘C).
        let flags = event.modifierFlags
        if !flags.contains(.command), hasSelection {
            clearLocalSelectionAnchors()
            driver?.select(.clear)
            selectionDidChange?(false)
        }

        // While IME composition is active, let macOS interpret every key so Arrows/Backspace/Enter/Esc
        // control the candidate window without leaking raw keystrokes to the remote terminal.
        if hasMarkedText() {
            pendingKeyDownEvent = nil
            interpretKeyEvents([event])
            return
        }

        // Shift+PageUp / Shift+PageDown scroll local scrollback on the normal screen.
        let cleanMods = flags.intersection([.command, .control, .option, .shift])
        if cleanMods == [.shift], !isAlternateScreen {
            let scalar = MacTerminalEventMapper.specialFunctionKeyScalar(from: event)
            if scalar == NSPageUpFunctionKey {
                scrollByPages(-1)
                return
            }
            if scalar == NSPageDownFunctionKey {
                scrollByPages(1)
                return
            }
        }

        // Esc dismisses active find bar when search is open and not composing.
        if event.keyCode == UInt16(kVK_Escape), currentSearchQuery != nil, cleanMods.isEmpty {
            dismissFindBar()
            return
        }

        let eventType: TerminalKeyEventType = event.isARepeat ? .repeatPress : .press

        // Functional keys (Arrows, Enter, Tab, Backspace, Escape, Function, Keypad) and
        // Control / Option-as-Meta chords map straight to `TerminalKeyEvent` for Core parser-queue encoding.
        if let functional = MacTerminalEventMapper.functionalKey(from: event, isComposing: false) {
            let mods = MacTerminalEventMapper.modifiers(from: flags, includeOptionAsAlt: optionAsMetaKey)
            let keyEvent = TerminalKeyEvent(
                key: .functional(functional),
                modifiers: mods,
                eventType: eventType,
                text: MacTerminalEventMapper.textForFunctionalKey(functional, event: event),
                textKind: .normal
            )
            emitKeyInput(keyEvent, from: event)
            return
        }

        if flags.contains(.control) || (optionAsMetaKey && flags.contains(.option)) {
            if let keyEvent = MacTerminalEventMapper.keyEvent(
                from: event,
                eventType: eventType,
                optionAsMeta: optionAsMetaKey,
                isComposing: false
            ) {
                emitKeyInput(keyEvent, from: event)
                return
            }
        }

        // Ordinary text & IME entry flow through AppKit's input manager; `insertText` / `setMarkedText`
        // consumes `pendingKeyDownEvent` cleanly with zero duplicate emissions.
        pendingKeyDownEvent = event
        didEmitFromInterpretKeyEvents = false
        interpretKeyEvents([event])
        let unconsumed = pendingKeyDownEvent
        pendingKeyDownEvent = nil
        if !didEmitFromInterpretKeyEvents, !hasMarkedText(), let unconsumed,
           let fallback = MacTerminalEventMapper.keyEvent(
               from: unconsumed,
               eventType: eventType,
               optionAsMeta: optionAsMetaKey,
               isComposing: false
           ) {
            emitKeyInput(fallback, from: unconsumed)
        }
    }

    func handleKeyUp(with event: NSEvent) {
        guard keyPressRoutes.removeValue(forKey: event.keyCode) == .terminal,
              acceptsShellInput else { return }
        if let keyEvent = MacTerminalEventMapper.keyEvent(
            from: event,
            eventType: .release,
            optionAsMeta: optionAsMetaKey,
            isComposing: false
        ) {
            dispatchInteractiveInput(.key(keyEvent), recordActivity: false)
        }
    }

    func handleFlagsChanged(with event: NSEvent) {
        let cmdDown = event.modifierFlags.contains(.command)
        if cmdDown != commandModifierActive {
            commandModifierActive = cmdDown
            surfaceHost?.updateInteraction(.hoveredLink(hoveredLink, modifierActive: cmdDown))
        }
        guard acceptsShellInput,
              let modifierKey = MacTerminalEventMapper.modifierFunctionalKey(for: event.keyCode),
              let flag = MacTerminalEventMapper.modifierFlag(for: modifierKey) else {
            return
        }
        let isDown = event.modifierFlags.contains(flag)
        let keyEvent = TerminalKeyEvent(
            key: .functional(modifierKey),
            modifiers: MacTerminalEventMapper.modifiers(from: event.modifierFlags, includeOptionAsAlt: true),
            eventType: isDown ? .press : .release,
            text: nil,
            textKind: hasMarkedText() ? .composing : .normal
        )
        dispatchInteractiveInput(.key(keyEvent), recordActivity: false)
    }

    override func doCommand(by selector: Selector) {
        // Handled explicitly via `keyDown` / `performKeyEquivalent`; prevent AppKit from beeping or
        // moving focus away on unhandled control selectors during `interpretKeyEvents`.
        if selector == #selector(insertBacktab(_:)) {
            didEmitFromInterpretKeyEvents = true
            emitKeyInput(TerminalKeyEvent(key: .functional(.tab), modifiers: [.shift]), from: pendingKeyDownEvent)
            return
        }
        if selector == #selector(insertTab(_:)) {
            didEmitFromInterpretKeyEvents = true
            emitKeyInput(TerminalKeyEvent(key: .functional(.tab)), from: pendingKeyDownEvent)
            return
        }
        if selector == #selector(insertNewline(_:)) {
            didEmitFromInterpretKeyEvents = true
            emitKeyInput(TerminalKeyEvent(key: .functional(.enter)), from: pendingKeyDownEvent)
            return
        }
        if selector == #selector(deleteBackward(_:)) {
            didEmitFromInterpretKeyEvents = true
            emitKeyInput(TerminalKeyEvent(key: .functional(.backspace)), from: pendingKeyDownEvent)
            return
        }
        if selector == #selector(cancelOperation(_:)) {
            didEmitFromInterpretKeyEvents = true
            if currentSearchQuery != nil {
                dismissFindBar()
            } else {
                emitKeyInput(TerminalKeyEvent(key: .functional(.escape)), from: pendingKeyDownEvent)
            }
            return
        }
    }

    func recordInputActivity() {
        inputEventSequence &+= 1
        surfaceHost?.updateInteraction(.inputActivity(sequence: inputEventSequence, at: .now))
        inputActivityChanged?(inputEventSequence)
    }

    func emitKeyInput(_ keyEvent: TerminalKeyEvent, from event: NSEvent?) {
        if let event {
            if event.isARepeat {
                guard keyPressRoutes[event.keyCode] == .terminal else { return }
            } else {
                keyPressRoutes[event.keyCode] = .terminal
            }
        }
        dispatchInteractiveInput(.key(keyEvent), recordActivity: true)
    }

    func emitCommittedTextInput(_ text: String) {
        guard !text.isEmpty else { return }
        dispatchInteractiveInput(.text(text), recordActivity: true)
    }

    /// Captures primary and all broadcast sibling write targets atomically in one pass and
    /// enqueues `input` onto each pane's FIFO input lane in that same order.
    func dispatchInteractiveInput(_ input: TerminalInput, recordActivity: Bool) {
        guard acceptsShellInput, let driver else { return }
        broadcastBarrierOwner?.broadcastPasteBarrier = nil
        let primaryTarget = driver.writeTarget
        let capturedSiblings = captureBroadcastSiblingShells().map { sibling in
            (shell: sibling, driver: sibling.driver, target: sibling.driver?.writeTarget)
        }

        enqueueOrderedInteractiveInput(
            input,
            expectedTarget: primaryTarget,
            on: driver,
            recordActivity: recordActivity,
            isBroadcastSibling: false
        )
        for sibling in capturedSiblings {
            guard let siblingDriver = sibling.driver else { continue }
            if sibling.shell.broadcastBarrierOwner?.broadcastPasteBarrier != nil,
               sibling.shell.pendingOrderedInputTail == nil {
                if sibling.shell.consumeBroadcastPasteBarrierIfActive(for: input) {
                    continue
                }
            }
            guard sibling.shell.acceptsShellInput else { continue }
            sibling.shell.enqueueOrderedInteractiveInput(
                input,
                expectedTarget: sibling.target,
                on: siblingDriver,
                recordActivity: recordActivity,
                isBroadcastSibling: true
            )
        }
    }

    func enqueueOrderedInteractiveInput(
        _ input: TerminalInput,
        expectedTarget: TerminalWriteTarget?,
        on targetDriver: any MacTerminalSessionDriver,
        recordActivity: Bool,
        isBroadcastSibling: Bool = false
    ) {
        guard pendingOrderedInputTail != nil else {
            if isBroadcastSibling && consumeBroadcastPasteBarrierIfActive(for: input) {
                return
            }
            if recordActivity {
                recordInputActivity()
            }
            targetDriver.send(input)
            return
        }
        let previous = pendingOrderedInputTail
        orderedInputTailToken &+= 1
        let token = orderedInputTailToken
        pendingOrderedInputTail = Task { @MainActor [weak self, weak targetDriver] in
            await previous?.value
            defer { self?.finishOrderedInputIfTail(token) }
            guard let self, let targetDriver, self.driver === targetDriver else {
                return
            }
            if isBroadcastSibling && self.consumeBroadcastPasteBarrierIfActive(for: input) {
                return
            }
            guard self.acceptsShellInput else { return }
            if let expectedTarget, targetDriver.writeTarget != expectedTarget {
                return
            }
            if recordActivity {
                self.recordInputActivity()
            }
            targetDriver.send(input)
        }
    }
}
