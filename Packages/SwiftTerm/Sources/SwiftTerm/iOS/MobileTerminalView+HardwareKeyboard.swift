#if os(iOS) || os(visionOS)
import UIKit

// MARK: - iPad Magic Keyboard & Bluetooth Hardware Keyboard Shortcuts & Logical Key Routing

extension MobileTerminalView {
    @discardableResult
    func handleCommandEquivalent(key: String, shift: Bool, alt: Bool = false) -> Bool {
        if alt { return false }
        switch key {
        case "t":
            triggerShortcut(.newTab)
            return true
        case "w":
            triggerShortcut(.closeTab)
            return true
        case "f":
            triggerShortcut(.toggleSearch)
            return true
        case "g":
            triggerShortcut(shift ? .searchPrevious : .searchNext)
            return true
        case "d":
            triggerShortcut(shift ? .splitDown : .splitRight)
            return true
        case "=":
            triggerShortcut(shift ? .equalizeSplits : .zoomIn)
            return true
        case "+":
            triggerShortcut(shift ? .equalizeSplits : .zoomIn)
            return true
        case "-":
            triggerShortcut(.zoomOut)
            return true
        case "0":
            triggerShortcut(.zoomReset)
            return true
        case "c":
            triggerShortcut(.copySelection)
            return true
        case "v":
            triggerShortcut(.pasteFromClipboard)
            return true
        case "k":
            triggerShortcut(.clearScrollback)
            return true
        case "1", "2", "3", "4", "5", "6", "7", "8", "9":
            if let idx = Int(key) {
                triggerShortcut(.selectTab(idx))
                return true
            }
            return false
        default:
            return false
        }
    }

    override open var keyCommands: [UIKeyCommand]? {
        var cmds: [UIKeyCommand] = [
            makeKeyCommand(input: "t", modifiers: [.command], action: #selector(hwNewTab), title: "新建终端标签"),
            makeKeyCommand(input: "w", modifiers: [.command], action: #selector(hwCloseTab), title: "关闭当前标签"),
            makeKeyCommand(input: "f", modifiers: [.command], action: #selector(hwSearch), title: "查找内容"),
            makeKeyCommand(input: "g", modifiers: [.command], action: #selector(hwSearchNext), title: "查找下一个"),
            makeKeyCommand(input: "g", modifiers: [.command, .shift], action: #selector(hwSearchPrevious), title: "查找上一个"),
            makeKeyCommand(input: "d", modifiers: [.command], action: #selector(hwSplitRight), title: "向右分屏"),
            makeKeyCommand(input: "d", modifiers: [.command, .shift], action: #selector(hwSplitDown), title: "向下分屏"),
            makeKeyCommand(input: "=", modifiers: [.command, .shift], action: #selector(hwEqualizeSplits), title: "均分分屏尺寸"),
            makeKeyCommand(input: UIKeyCommand.inputLeftArrow, modifiers: [.command, .alternate], action: #selector(hwFocusSplitLeft), title: "切换到左侧窗格"),
            makeKeyCommand(input: UIKeyCommand.inputRightArrow, modifiers: [.command, .alternate], action: #selector(hwFocusSplitRight), title: "切换到右侧窗格"),
            makeKeyCommand(input: UIKeyCommand.inputUpArrow, modifiers: [.command, .alternate], action: #selector(hwFocusSplitUp), title: "切换到上方窗格"),
            makeKeyCommand(input: UIKeyCommand.inputDownArrow, modifiers: [.command, .alternate], action: #selector(hwFocusSplitDown), title: "切换到下方窗格"),
            makeKeyCommand(input: "c", modifiers: [.command], action: #selector(hwCopy), title: "拷贝选中内容"),
            makeKeyCommand(input: "v", modifiers: [.command], action: #selector(hwPaste), title: "粘贴"),
            makeKeyCommand(input: "k", modifiers: [.command], action: #selector(hwClearScrollback), title: "清除回滚历史"),
            makeKeyCommand(input: "=", modifiers: [.command], action: #selector(hwZoomIn), title: "放大字号"),
            makeKeyCommand(input: "+", modifiers: [.command], action: #selector(hwZoomIn), title: "放大字号"),
            makeKeyCommand(input: "-", modifiers: [.command], action: #selector(hwZoomOut), title: "缩小字号"),
            makeKeyCommand(input: "0", modifiers: [.command], action: #selector(hwZoomReset), title: "重置字号"),
        ]

        for n in 1...9 {
            cmds.append(
                makeKeyCommand(
                    input: "\(n)",
                    modifiers: [.command],
                    action: #selector(hwSelectTab(_:)),
                    title: "切换到标签 \(n)"
                )
            )
        }

        // Only register non-command functional keys when not actively composing IME text.
        if markedTextBuffer == nil {
            cmds.append(contentsOf: [
                makeKeyCommand(input: UIKeyCommand.inputEscape, modifiers: [], action: #selector(hwEsc), title: nil),
                makeKeyCommand(input: "\t", modifiers: [], action: #selector(hwTab), title: nil),
                makeKeyCommand(input: "\t", modifiers: [.shift], action: #selector(hwShiftTab), title: nil),
                makeKeyCommand(input: "\r", modifiers: [.shift], action: #selector(hwShiftReturn), title: nil),
            ])
        }
        return cmds
    }

    private func makeKeyCommand(
        input: String,
        modifiers: UIKeyModifierFlags,
        action: Selector,
        title: String?
    ) -> UIKeyCommand {
        let cmd = UIKeyCommand(input: input, modifierFlags: modifiers, action: action)
        cmd.discoverabilityTitle = title
        cmd.wantsPriorityOverSystemBehavior = true
        return cmd
    }

    @objc private func hwEsc() { sendSpecialKey(.esc) }
    @objc private func hwTab() { sendSpecialKey(.tab) }
    @objc private func hwShiftTab() {
        guard !interactionContext.isHistoryOnly else { return }
        emitKey(TerminalKeyEvent(key: .functional(.tab), modifiers: [.shift]))
    }
    @objc private func hwShiftReturn() { sendSpecialKey(.shiftEnter) }
    @objc private func hwNewTab() { triggerShortcut(.newTab) }
    @objc private func hwCloseTab() { triggerShortcut(.closeTab) }
    @objc private func hwSearch() { triggerShortcut(.toggleSearch) }
    @objc private func hwSearchNext() { triggerShortcut(.searchNext) }
    @objc private func hwSearchPrevious() { triggerShortcut(.searchPrevious) }
    @objc private func hwSplitRight() { triggerShortcut(.splitRight) }
    @objc private func hwSplitDown() { triggerShortcut(.splitDown) }
    @objc private func hwEqualizeSplits() { triggerShortcut(.equalizeSplits) }
    @objc private func hwFocusSplitLeft() { triggerShortcut(.focusSplitNeighbor(.left)) }
    @objc private func hwFocusSplitRight() { triggerShortcut(.focusSplitNeighbor(.right)) }
    @objc private func hwFocusSplitUp() { triggerShortcut(.focusSplitNeighbor(.up)) }
    @objc private func hwFocusSplitDown() { triggerShortcut(.focusSplitNeighbor(.down)) }
    @objc private func hwCopy() { triggerShortcut(.copySelection) }
    @objc private func hwPaste() { triggerShortcut(.pasteFromClipboard) }
    @objc private func hwClearScrollback() { triggerShortcut(.clearScrollback) }
    @objc private func hwZoomIn() { triggerShortcut(.zoomIn) }
    @objc private func hwZoomOut() { triggerShortcut(.zoomOut) }
    @objc private func hwZoomReset() { triggerShortcut(.zoomReset) }
    @objc private func hwSelectTab(_ sender: UIKeyCommand) {
        if let input = sender.input, let idx = Int(input) {
            triggerShortcut(.selectTab(idx))
        }
    }

    override open func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        // Never intercept Return/Arrows/Esc/Backspace/Tab while CJK IME has active marked text.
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

    /// Maps Magic Keyboard / Bluetooth hardware keys to `MobileTerminalHostShortcut` or logical
    /// `TerminalKeyEvent` (encoded exclusively on `TerminalSessionCore` via `Terminal.encode(_:)`).
    @discardableResult
    public func handleHardwareKey(_ key: UIKey) -> Bool {
        let flags = key.modifierFlags
        let hasCmd = flags.contains(.command)
        let hasCtrl = flags.contains(.control)
        let hasAlt = flags.contains(.alternate)
        let hasShift = flags.contains(.shift)
        let charsIgnoring = key.charactersIgnoringModifiers

        if hasCmd {
            if hasAlt && !hasCtrl && !hasShift {
                switch key.keyCode {
                case .keyboardLeftArrow:
                    triggerShortcut(.focusSplitNeighbor(.left)); return true
                case .keyboardRightArrow:
                    triggerShortcut(.focusSplitNeighbor(.right)); return true
                case .keyboardUpArrow:
                    triggerShortcut(.focusSplitNeighbor(.up)); return true
                case .keyboardDownArrow:
                    triggerShortcut(.focusSplitNeighbor(.down)); return true
                default:
                    break
                }
            }
            return handleCommandEquivalent(key: charsIgnoring.lowercased(), shift: hasShift, alt: hasAlt)
        }

        guard !interactionContext.isHistoryOnly else { return false }

        let terminalModifiers = mapHardwareModifiers(flags)

        if let functional = Self.functionalKey(for: key.keyCode) {
            if (functional == .enter || functional == .keypadEnter || functional == .backspace),
               !hasShift, !hasCtrl, !hasAlt {
                // Let UITextInput handle unmodified Enter / Backspace to avoid double delivery.
                return false
            }
            emitKey(TerminalKeyEvent(key: .functional(functional), modifiers: terminalModifiers))
            return true
        }

        if hasCtrl, let scalar = charsIgnoring.unicodeScalars.first {
            var mods = terminalModifiers
            if !optionAsMeta { mods.remove(.alt) }
            emitModifiedUnicodeKey(scalar: scalar, modifiers: mods)
            return true
        }

        if hasAlt && optionAsMeta, let scalar = charsIgnoring.unicodeScalars.first {
            emitModifiedUnicodeKey(scalar: scalar, modifiers: terminalModifiers)
            return true
        }

        return false
    }

    private func mapHardwareModifiers(_ flags: UIKeyModifierFlags) -> TerminalKeyModifiers {
        var mods: TerminalKeyModifiers = []
        if flags.contains(.shift) { mods.insert(.shift) }
        if flags.contains(.alternate) { mods.insert(.alt) }
        if flags.contains(.control) { mods.insert(.ctrl) }
        if flags.contains(.alphaShift) { mods.insert(.capsLock) }
        return mods
    }

    private static func functionalKey(for keyCode: UIKeyboardHIDUsage) -> TerminalFunctionalKey? {
        switch keyCode {
        case .keyboardReturnOrEnter: return .enter
        case .keypadEnter: return .keypadEnter
        case .keyboardEscape: return .escape
        case .keyboardTab: return .tab
        case .keyboardDeleteOrBackspace: return .backspace
        case .keyboardDeleteForward: return .delete
        case .keyboardInsert: return .insert
        case .keyboardUpArrow: return .up
        case .keyboardDownArrow: return .down
        case .keyboardLeftArrow: return .left
        case .keyboardRightArrow: return .right
        case .keyboardHome: return .home
        case .keyboardEnd: return .end
        case .keyboardPageUp: return .pageUp
        case .keyboardPageDown: return .pageDown
        case .keyboardF1: return .f1
        case .keyboardF2: return .f2
        case .keyboardF3: return .f3
        case .keyboardF4: return .f4
        case .keyboardF5: return .f5
        case .keyboardF6: return .f6
        case .keyboardF7: return .f7
        case .keyboardF8: return .f8
        case .keyboardF9: return .f9
        case .keyboardF10: return .f10
        case .keyboardF11: return .f11
        case .keyboardF12: return .f12
        default: return nil
        }
    }
}
#endif
