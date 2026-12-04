#if os(iOS) || os(visionOS)
import UIKit

// MARK: - iPad Magic Keyboard & Bluetooth Hardware Keyboard Shortcuts

extension MobileTerminalView {
    @discardableResult
    func handleCommandEquivalent(key: String, shift: Bool) -> Bool {
        switch key {
        case "t":
            mobileDelegate?.mobileTerminalPerformShortcut(source: self, action: .newTab)
            return true
        case "w":
            mobileDelegate?.mobileTerminalPerformShortcut(source: self, action: .closeTab)
            return true
        case "f":
            mobileDelegate?.mobileTerminalPerformShortcut(source: self, action: .toggleSearch)
            return true
        case "d":
            mobileDelegate?.mobileTerminalPerformShortcut(source: self, action: .toggleSplitPane)
            return true
        case "c":
            _ = copySelectionOrScreen()
            return true
        case "v":
            requestPasteFromClipboard()
            return true
        case "=", "+":
            stepFontSize(delta: 1.0)
            return true
        case "-":
            stepFontSize(delta: -1.0)
            return true
        case "0":
            setFontSize(13.0)
            return true
        case "k":
            sendBytes([0x0C])
            return true
        case "1", "2", "3", "4", "5", "6", "7", "8", "9":
            if let idx = Int(key) {
                mobileDelegate?.mobileTerminalPerformShortcut(source: self, action: .selectTab(idx))
                return true
            }
            return false
        default:
            return false
        }
    }

    override open var keyCommands: [UIKeyCommand]? {
        var cmds: [UIKeyCommand] = [
            UIKeyCommand(input: UIKeyCommand.inputEscape, modifierFlags: [], action: #selector(hwEsc)),
            UIKeyCommand(input: "\t", modifierFlags: [], action: #selector(hwTab)),
            UIKeyCommand(input: "\r", modifierFlags: [.shift], action: #selector(hwShiftReturn)),
            UIKeyCommand(input: "t", modifierFlags: [.command], action: #selector(hwNewTab)),
            UIKeyCommand(input: "w", modifierFlags: [.command], action: #selector(hwCloseTab)),
            UIKeyCommand(input: "f", modifierFlags: [.command], action: #selector(hwSearch)),
            UIKeyCommand(input: "d", modifierFlags: [.command], action: #selector(hwSplit)),
            UIKeyCommand(input: "c", modifierFlags: [.command], action: #selector(hwCopy)),
            UIKeyCommand(input: "v", modifierFlags: [.command], action: #selector(hwPaste)),
            UIKeyCommand(input: "=", modifierFlags: [.command], action: #selector(hwZoomIn)),
            UIKeyCommand(input: "+", modifierFlags: [.command, .shift], action: #selector(hwZoomIn)),
            UIKeyCommand(input: "-", modifierFlags: [.command], action: #selector(hwZoomOut)),
            UIKeyCommand(input: "0", modifierFlags: [.command], action: #selector(hwZoomReset)),
            UIKeyCommand(input: "k", modifierFlags: [.command], action: #selector(hwClear)),
        ]
        for n in 1...9 {
            let cmd = UIKeyCommand(input: "\(n)", modifierFlags: [.command], action: #selector(hwSelectTab(_:)))
            cmds.append(cmd)
        }
        if #available(iOS 15.0, *) {
            for cmd in cmds {
                cmd.wantsPriorityOverSystemBehavior = true
            }
        }
        return cmds
    }

    @objc private func hwEsc() { sendSpecialKey(.esc) }
    @objc private func hwTab() { sendSpecialKey(.tab) }
    @objc private func hwShiftReturn() { sendSpecialKey(.shiftEnter) }
    @objc private func hwNewTab() { _ = handleCommandEquivalent(key: "t", shift: false) }
    @objc private func hwCloseTab() { _ = handleCommandEquivalent(key: "w", shift: false) }
    @objc private func hwSearch() { _ = handleCommandEquivalent(key: "f", shift: false) }
    @objc private func hwSplit() { _ = handleCommandEquivalent(key: "d", shift: false) }
    @objc private func hwCopy() { _ = copySelectionOrScreen() }
    @objc private func hwPaste() { requestPasteFromClipboard() }
    @objc private func hwZoomIn() { stepFontSize(delta: 1.0) }
    @objc private func hwZoomOut() { stepFontSize(delta: -1.0) }
    @objc private func hwZoomReset() { setFontSize(13.0) }
    @objc private func hwClear() { sendBytes([0x0C]) }
    @objc private func hwSelectTab(_ sender: UIKeyCommand) {
        if let input = sender.input {
            _ = handleCommandEquivalent(key: input, shift: false)
        }
    }

    override open func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        // When CJK IME has active marked text, let UIKit's IME handle Return/Arrows/Esc/Backspace naturally!
        if let marked = markedTextBuffer, !marked.isEmpty {
            super.pressesBegan(presses, with: event)
            return
        }

        var unhandled = Set<UIPress>()
        for press in presses {
            guard let key = press.key else {
                unhandled.insert(press)
                continue
            }
            if handleHardwareKey(key) {
                continue
            }
            unhandled.insert(press)
        }
        if !unhandled.isEmpty {
            super.pressesBegan(unhandled, with: event)
        }
    }

    /// Encodes Magic Keyboard / Bluetooth hardware keys (`Shift+Enter` Kitty `CSI u`, `Option` as Meta,
    /// `Ctrl+A..Z`, modified arrows, Home/End/PageUp/PageDown) directly to wire bytes.
    @discardableResult
    public func handleHardwareKey(_ key: UIKey) -> Bool {
        let flags = key.modifierFlags
        let hasCmd = flags.contains(.command)
        let hasCtrl = flags.contains(.control)
        let hasAlt = flags.contains(.alternate)
        let hasShift = flags.contains(.shift)
        let charsIgnoring = key.charactersIgnoringModifiers

        if hasCmd {
            return handleCommandEquivalent(key: charsIgnoring.lowercased(), shift: hasShift)
        }

        // Shift + Return -> Kitty Keyboard Protocol `CSI 13;2u`
        if (key.keyCode == .keyboardReturnOrEnter || key.keyCode == .keypadEnter), hasShift, !hasCtrl, !hasAlt {
            sendSpecialKey(.shiftEnter)
            return true
        }

        let xtermMod = 1 + (hasShift ? 1 : 0) + (hasAlt ? 2 : 0) + (hasCtrl ? 4 : 0)
        switch key.keyCode {
        case .keyboardUpArrow:
            if xtermMod > 1 { sendBytes(Array("\u{001B}[1;\(xtermMod)A".utf8)) } else { sendSpecialKey(.up) }
            return true
        case .keyboardDownArrow:
            if xtermMod > 1 { sendBytes(Array("\u{001B}[1;\(xtermMod)B".utf8)) } else { sendSpecialKey(.down) }
            return true
        case .keyboardRightArrow:
            if xtermMod > 1 { sendBytes(Array("\u{001B}[1;\(xtermMod)C".utf8)) } else { sendSpecialKey(.right) }
            return true
        case .keyboardLeftArrow:
            if xtermMod > 1 { sendBytes(Array("\u{001B}[1;\(xtermMod)D".utf8)) } else { sendSpecialKey(.left) }
            return true
        case .keyboardHome:
            sendSpecialKey(.home); return true
        case .keyboardEnd:
            sendSpecialKey(.end); return true
        case .keyboardPageUp:
            sendSpecialKey(.pageUp); return true
        case .keyboardPageDown:
            sendSpecialKey(.pageDown); return true
        case .keyboardDeleteForward:
            sendBytes(EscapeSequences.cmdDelKey); return true
        case .keyboardEscape:
            sendSpecialKey(.esc); return true
        case .keyboardTab:
            sendBytes(hasShift ? [0x1B, 0x5B, 0x5A] : EscapeSequences.cmdTab)
            return true
        default:
            break
        }

        if hasCtrl, let scalar = charsIgnoring.unicodeScalars.first {
            let v = scalar.value
            var out: [UInt8] = (hasAlt && optionAsMeta) ? [0x1B] : []
            if v >= 0x61 && v <= 0x7A {
                out.append(UInt8((v - 0x20) & 0x1F))
                sendBytes(out); return true
            } else if v >= 0x40 && v <= 0x5F {
                out.append(UInt8(v & 0x1F))
                sendBytes(out); return true
            } else if scalar == " " {
                out.append(0x00)
                sendBytes(out); return true
            }
        }

        if hasAlt && optionAsMeta, !charsIgnoring.isEmpty {
            let base = hasShift ? charsIgnoring.uppercased() : charsIgnoring
            var out: [UInt8] = [0x1B]
            out.append(contentsOf: base.utf8)
            sendBytes(out)
            return true
        }

        return false
    }
}
#endif
