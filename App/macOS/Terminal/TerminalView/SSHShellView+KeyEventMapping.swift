import AppKit
import Carbon.HIToolbox
import Foundation
import SwiftTerm

/// Pure stateless mapping from AppKit `NSEvent` keyboard / mouse values to platform-independent
/// `TerminalKeyEvent` / `TerminalMouseEvent` plus paste escape sanitization.
enum MacTerminalEventMapper {
    private static let regularArrowKeyCodes: Set<UInt16> = [
        UInt16(kVK_UpArrow),
        UInt16(kVK_DownArrow),
        UInt16(kVK_LeftArrow),
        UInt16(kVK_RightArrow)
    ]

    private static let baseLayoutKeyMap: [UInt16: UnicodeScalar] = {
        func scalar(_ ch: Character) -> UnicodeScalar { ch.unicodeScalars.first! }
        return [
            0: scalar("a"), 1: scalar("s"), 2: scalar("d"), 3: scalar("f"),
            4: scalar("h"), 5: scalar("g"), 6: scalar("z"), 7: scalar("x"),
            8: scalar("c"), 9: scalar("v"), 11: scalar("b"), 12: scalar("q"),
            13: scalar("w"), 14: scalar("e"), 15: scalar("r"), 16: scalar("y"),
            17: scalar("t"), 18: scalar("1"), 19: scalar("2"), 20: scalar("3"),
            21: scalar("4"), 22: scalar("6"), 23: scalar("5"), 24: scalar("="),
            25: scalar("9"), 26: scalar("7"), 27: scalar("-"), 28: scalar("8"),
            29: scalar("0"), 30: scalar("]"), 31: scalar("o"), 32: scalar("u"),
            33: scalar("["), 34: scalar("i"), 35: scalar("p"), 37: scalar("l"),
            38: scalar("j"), 39: scalar("'"), 40: scalar("k"), 41: scalar(";"),
            42: scalar("\\"), 43: scalar(","), 44: scalar("/"), 45: scalar("n"),
            46: scalar("m"), 47: scalar("."), 49: scalar(" "), 50: scalar("`")
        ]
    }()

    static func modifiers(
        from flags: NSEvent.ModifierFlags,
        includeOptionAsAlt: Bool
    ) -> TerminalKeyModifiers {
        var result: TerminalKeyModifiers = []
        if flags.contains(.shift) { result.insert(.shift) }
        if flags.contains(.control) { result.insert(.ctrl) }
        if includeOptionAsAlt, flags.contains(.option) { result.insert(.alt) }
        if flags.contains(.command) { result.insert(.super) }
        if flags.contains(.capsLock) { result.insert(.capsLock) }
        return result
    }

    static func modifierFunctionalKey(for keyCode: UInt16) -> TerminalFunctionalKey? {
        switch Int(keyCode) {
        case kVK_RightCommand: return .rightSuper
        case kVK_Command: return .leftSuper
        case kVK_Shift: return .leftShift
        case kVK_CapsLock: return .capsLock
        case kVK_Option: return .leftAlt
        case kVK_Control: return .leftControl
        case kVK_RightShift: return .rightShift
        case kVK_RightOption: return .rightAlt
        case kVK_RightControl: return .rightControl
        default: return nil
        }
    }

    static func modifierFlag(for key: TerminalFunctionalKey) -> NSEvent.ModifierFlags? {
        switch key {
        case .leftShift, .rightShift: return .shift
        case .leftControl, .rightControl: return .control
        case .leftAlt, .rightAlt: return .option
        case .leftSuper, .rightSuper: return .command
        case .capsLock: return .capsLock
        default: return nil
        }
    }

    static func functionalKey(from event: NSEvent, isComposing: Bool) -> TerminalFunctionalKey? {
        if !isComposing {
            switch Int(event.keyCode) {
            case kVK_Return: return .enter
            case kVK_Tab: return .tab
            case kVK_Delete: return .backspace
            case kVK_Escape: return .escape
            default: break
            }
        }
        switch Int(event.keyCode) {
        case kVK_ANSI_Keypad0: return .keypad0
        case kVK_ANSI_Keypad1: return .keypad1
        case kVK_ANSI_Keypad2: return .keypad2
        case kVK_ANSI_Keypad3: return .keypad3
        case kVK_ANSI_Keypad4: return .keypad4
        case kVK_ANSI_Keypad5: return .keypad5
        case kVK_ANSI_Keypad6: return .keypad6
        case kVK_ANSI_Keypad7: return .keypad7
        case kVK_ANSI_Keypad8: return .keypad8
        case kVK_ANSI_Keypad9: return .keypad9
        case kVK_ANSI_KeypadDecimal: return .keypadDecimal
        case kVK_ANSI_KeypadDivide: return .keypadDivide
        case kVK_ANSI_KeypadMultiply: return .keypadMultiply
        case kVK_ANSI_KeypadMinus: return .keypadSubtract
        case kVK_ANSI_KeypadPlus: return .keypadAdd
        case kVK_ANSI_KeypadEnter: return .keypadEnter
        case kVK_ANSI_KeypadEquals: return .keypadEqual
        case kVK_ANSI_KeypadClear: return .keypadBegin
        default: break
        }
        guard let scalarValue = specialFunctionKeyScalar(from: event) else { return nil }
        if event.modifierFlags.contains(.numericPad),
           !regularArrowKeyCodes.contains(event.keyCode) {
            switch scalarValue {
            case NSUpArrowFunctionKey: return .keypadUp
            case NSDownArrowFunctionKey: return .keypadDown
            case NSLeftArrowFunctionKey: return .keypadLeft
            case NSRightArrowFunctionKey: return .keypadRight
            case NSHomeFunctionKey: return .keypadHome
            case NSEndFunctionKey: return .keypadEnd
            case NSPageUpFunctionKey: return .keypadPageUp
            case NSPageDownFunctionKey: return .keypadPageDown
            case NSInsertFunctionKey: return .keypadInsert
            case NSDeleteFunctionKey: return .keypadDelete
            default: break
            }
        }
        switch scalarValue {
        case NSUpArrowFunctionKey: return .up
        case NSDownArrowFunctionKey: return .down
        case NSLeftArrowFunctionKey: return .left
        case NSRightArrowFunctionKey: return .right
        case NSHomeFunctionKey: return .home
        case NSEndFunctionKey: return .end
        case NSPageUpFunctionKey: return .pageUp
        case NSPageDownFunctionKey: return .pageDown
        case NSInsertFunctionKey, NSHelpFunctionKey: return .insert
        case NSDeleteFunctionKey: return .delete
        case NSPrintScreenFunctionKey: return .printScreen
        case NSScrollLockFunctionKey: return .scrollLock
        case NSPauseFunctionKey: return .pause
        case NSMenuFunctionKey: return .menu
        case NSF1FunctionKey: return .f1
        case NSF2FunctionKey: return .f2
        case NSF3FunctionKey: return .f3
        case NSF4FunctionKey: return .f4
        case NSF5FunctionKey: return .f5
        case NSF6FunctionKey: return .f6
        case NSF7FunctionKey: return .f7
        case NSF8FunctionKey: return .f8
        case NSF9FunctionKey: return .f9
        case NSF10FunctionKey: return .f10
        case NSF11FunctionKey: return .f11
        case NSF12FunctionKey: return .f12
        case NSF13FunctionKey: return .f13
        case NSF14FunctionKey: return .f14
        case NSF15FunctionKey: return .f15
        case NSF16FunctionKey: return .f16
        case NSF17FunctionKey: return .f17
        case NSF18FunctionKey: return .f18
        case NSF19FunctionKey: return .f19
        case NSF20FunctionKey: return .f20
        case NSF21FunctionKey: return .f21
        case NSF22FunctionKey: return .f22
        case NSF23FunctionKey: return .f23
        case NSF24FunctionKey: return .f24
        case NSF25FunctionKey: return .f25
        case NSF26FunctionKey: return .f26
        case NSF27FunctionKey: return .f27
        case NSF28FunctionKey: return .f28
        case NSF29FunctionKey: return .f29
        case NSF30FunctionKey: return .f30
        case NSF31FunctionKey: return .f31
        case NSF32FunctionKey: return .f32
        case NSF33FunctionKey: return .f33
        case NSF34FunctionKey: return .f34
        case NSF35FunctionKey: return .f35
        default: return nil
        }
    }

    static func specialFunctionKeyScalar(from event: NSEvent) -> Int? {
        if let scalar = event.charactersIgnoringModifiers?.unicodeScalars.first {
            let v = Int(scalar.value)
            switch v {
            case NSUpArrowFunctionKey, NSDownArrowFunctionKey, NSRightArrowFunctionKey, NSLeftArrowFunctionKey,
                 NSHomeFunctionKey, NSEndFunctionKey, NSInsertFunctionKey, NSHelpFunctionKey,
                 NSDeleteFunctionKey, NSPageUpFunctionKey, NSPageDownFunctionKey,
                 NSPrintScreenFunctionKey, NSScrollLockFunctionKey, NSPauseFunctionKey, NSMenuFunctionKey,
                 NSF1FunctionKey...NSF35FunctionKey:
                return v
            default:
                break
            }
        }
        switch Int(event.keyCode) {
        case kVK_UpArrow: return NSUpArrowFunctionKey
        case kVK_DownArrow: return NSDownArrowFunctionKey
        case kVK_RightArrow: return NSRightArrowFunctionKey
        case kVK_LeftArrow: return NSLeftArrowFunctionKey
        case kVK_Home: return NSHomeFunctionKey
        case kVK_End: return NSEndFunctionKey
        case kVK_Help: return NSInsertFunctionKey
        case kVK_ForwardDelete: return NSDeleteFunctionKey
        case kVK_PageUp: return NSPageUpFunctionKey
        case kVK_PageDown: return NSPageDownFunctionKey
        case kVK_F1: return NSF1FunctionKey
        case kVK_F2: return NSF2FunctionKey
        case kVK_F3: return NSF3FunctionKey
        case kVK_F4: return NSF4FunctionKey
        case kVK_F5: return NSF5FunctionKey
        case kVK_F6: return NSF6FunctionKey
        case kVK_F7: return NSF7FunctionKey
        case kVK_F8: return NSF8FunctionKey
        case kVK_F9: return NSF9FunctionKey
        case kVK_F10: return NSF10FunctionKey
        case kVK_F11: return NSF11FunctionKey
        case kVK_F12: return NSF12FunctionKey
        default: return nil
        }
    }

    static func textForFunctionalKey(_ key: TerminalFunctionalKey, event: NSEvent) -> String? {
        switch key {
        case .keypad0, .keypad1, .keypad2, .keypad3, .keypad4,
             .keypad5, .keypad6, .keypad7, .keypad8, .keypad9,
             .keypadDecimal, .keypadDivide, .keypadMultiply, .keypadSubtract,
             .keypadAdd, .keypadEqual, .keypadSeparator:
            let text = event.characters ?? event.charactersIgnoringModifiers
            return text?.isEmpty == false ? text : nil
        default:
            return nil
        }
    }

    static func keyEvent(
        from event: NSEvent,
        eventType: TerminalKeyEventType,
        optionAsMeta: Bool,
        isComposing: Bool,
        textOverride: String? = nil,
        textKind: TerminalKeyTextKind = .normal
    ) -> TerminalKeyEvent? {
        let mods = modifiers(from: event.modifierFlags, includeOptionAsAlt: optionAsMeta)
        if let functional = functionalKey(from: event, isComposing: isComposing) {
            return TerminalKeyEvent(
                key: .functional(functional),
                modifiers: mods,
                eventType: eventType,
                text: textOverride ?? textForFunctionalKey(functional, event: event),
                textKind: isComposing ? .composing : textKind
            )
        }
        guard let scalar = unshiftedScalar(from: event),
              !(0xF700...0xF8FF).contains(scalar.value) else {
            return nil
        }
        let baseScalar = String(scalar).lowercased().unicodeScalars.first ?? scalar
        let shifted = shiftedScalar(from: event, baseScalar: baseScalar)
        let baseLayout = baseLayoutKeyMap[event.keyCode]
        let altLayoutKey = baseLayout == baseScalar ? nil : baseLayout
        let resolvedText = textOverride ?? resolvedDirectText(from: event, modifiers: mods)
        return TerminalKeyEvent(
            key: .unicode(baseScalar.value),
            modifiers: mods,
            eventType: eventType,
            text: resolvedText,
            shiftedKey: shifted,
            baseLayoutKey: altLayoutKey,
            textKind: isComposing ? .composing : textKind
        )
    }

    static func sanitizePastedText(_ raw: String) -> String {
        guard !raw.isEmpty else { return "" }
        var cleaned = raw
        let forbiddenMarkers = ["\u{1b}[200~", "\u{1b}[201~", "\u{009b}200~", "\u{009b}201~"]
        var stripped = true
        while stripped {
            stripped = false
            for marker in forbiddenMarkers where cleaned.contains(marker) {
                cleaned = cleaned.replacingOccurrences(of: marker, with: "")
                stripped = true
            }
        }
        var scalars = String.UnicodeScalarView()
        scalars.reserveCapacity(cleaned.unicodeScalars.count)
        for scalar in cleaned.unicodeScalars {
            switch scalar.value {
            case 0x00, 0x1B, 0x9B:
                continue
            default:
                scalars.append(scalar)
            }
        }
        return String(scalars)
    }

    private static func resolvedDirectText(from event: NSEvent, modifiers: TerminalKeyModifiers) -> String? {
        guard !modifiers.contains(.ctrl), !modifiers.contains(.alt), !modifiers.contains(.super) else {
            return nil
        }
        guard let chars = event.characters, !chars.isEmpty else { return nil }
        let hasControl = chars.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7F }
        return hasControl ? nil : chars
    }

    private static func unshiftedScalar(from event: NSEvent) -> UnicodeScalar? {
        let ignoringScalar = event.charactersIgnoringModifiers?.unicodeScalars.first
        guard event.modifierFlags.contains(.shift) else {
            return ignoringScalar ?? baseLayoutKeyMap[event.keyCode]
        }
        let shiftedScalar = event.characters?.unicodeScalars.first
        let baseLayout = baseLayoutKeyMap[event.keyCode]
        if let unshifted = event.characters(byApplyingModifiers: [])?.unicodeScalars.first,
           !(unshifted == shiftedScalar && baseLayout != nil && baseLayout != unshifted) {
            return unshifted
        }
        return baseLayout ?? ignoringScalar
    }

    private static func shiftedScalar(from event: NSEvent, baseScalar: UnicodeScalar) -> UnicodeScalar? {
        guard event.modifierFlags.contains(.shift) else { return nil }
        let candidates: [UnicodeScalar?] = [
            event.characters?.unicodeScalars.first,
            event.characters(byApplyingModifiers: [.shift])?.unicodeScalars.first,
            event.charactersIgnoringModifiers?.unicodeScalars.first
        ]
        for candidate in candidates {
            if let scalar = candidate,
               scalar.value >= 0x20,
               !(0x7F...0x9F).contains(scalar.value),
               !(0xF700...0xF8FF).contains(scalar.value),
               scalar != baseScalar {
                return scalar
            }
        }
        return nil
    }
}
