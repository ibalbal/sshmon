//
//  KittyKeyboardEncoder.swift
//  SwiftTerm
//

import Foundation

typealias KittyKey = TerminalKey
typealias KittyFunctionalKey = TerminalFunctionalKey

struct KittyKeyEvent {
    var key: KittyKey
    var modifiers: KittyKeyboardModifiers
    var eventType: KittyKeyboardEventType
    var text: String?
    var shiftedKey: UnicodeScalar?
    var baseLayoutKey: UnicodeScalar?
    var composing: Bool = false
}

struct KittyKeyboardEncoder {
    let flags: KittyKeyboardFlags
    let applicationCursor: Bool
    let backspaceSendsControlH: Bool
    let applicationKeypad: Bool
    let modifyOtherKeys: Int

    init(
        flags: KittyKeyboardFlags,
        applicationCursor: Bool,
        backspaceSendsControlH: Bool,
        applicationKeypad: Bool = false,
        modifyOtherKeys: Int = 0
    ) {
        self.flags = flags
        self.applicationCursor = applicationCursor
        self.backspaceSendsControlH = backspaceSendsControlH
        self.applicationKeypad = applicationKeypad
        self.modifyOtherKeys = modifyOtherKeys
    }

    func encode(_ event: KittyKeyEvent) -> [UInt8]? {
        encode(TerminalKeyEvent(
            key: event.key,
            modifiers: event.modifiers,
            eventType: event.eventType,
            text: event.text,
            shiftedKey: event.shiftedKey,
            baseLayoutKey: event.baseLayoutKey,
            textKind: event.composing ? .composing : .normal,
            backspaceSendsControlH: backspaceSendsControlH
        ))
    }

    func encode(_ event: TerminalKeyEvent) -> [UInt8]? {
        let isLegacyMode = flags.isEmpty
        let wantsAllKeys = flags.contains(.reportAllKeys)
        let wantsDisambiguate = flags.contains(.disambiguate) || wantsAllKeys
        let wantsEvents = flags.contains(.reportEvents)
        let wantsAlternates = flags.contains(.reportAlternates)
        let wantsText = wantsAllKeys && flags.contains(.reportText)
        let includeLocks = !isLegacyMode
        let includeAssociatedText = wantsText &&
            event.eventType != .release &&
            !modifiersPreventText(event.modifiers)

        // IME-committed text (D13, K8, K9)
        if event.textKind == .imeCommitted {
            guard event.eventType != .release,
                  let text = event.text, !text.isEmpty else {
                return nil
            }
            if case .none = event.key,
               includeAssociatedText,
               let codepoints = textCodepoints(from: text), !codepoints.isEmpty {
                return encodeCsiU(event: event,
                                  overrideKeyCode: 0,
                                  includeText: true,
                                  includeAlternates: wantsAlternates,
                                  includeEventType: wantsEvents,
                                  includeLocks: includeLocks)
            }
            return [UInt8](text.utf8)
        }

        if event.eventType == .release && !wantsEvents {
            return nil
        }

        // When composing, only plain modifier keys are reported and only in
        // report-all-keys mode (D13).
        if event.isComposing {
            guard case let .functional(key) = event.key,
                  wantsAllKeys,
                  isModifierFunctionalKey(key) else {
                return nil
            }
        }

        // Modifier keys are only reported in report-all-keys mode.
        if !wantsAllKeys,
           case let .functional(key) = event.key,
           isModifierFunctionalKey(key) {
            return nil
        }

        // During IME/dead-key commit flows, Enter may carry committed text while
        // Backspace is used to edit preedit state (K9: never emit on release).
        if let text = event.text, !text.isEmpty,
           case let .functional(key) = event.key,
           key == .enter || key == .backspace,
           !containsControlScalars(text) {
            if key == .backspace || event.eventType == .release {
                return nil
            }
            return [UInt8](text.utf8)
        }

        // Unmapped text-only events never emit bogus CSI 0 u without text codepoints (K8).
        if case .none = event.key {
            guard event.eventType != .release,
                  let text = event.text, !text.isEmpty else {
                return nil
            }
            if wantsAllKeys && includeAssociatedText,
               let codepoints = textCodepoints(from: text), !codepoints.isEmpty {
                return encodeCsiU(event: event,
                                  overrideKeyCode: 0,
                                  includeText: true,
                                  includeAlternates: wantsAlternates,
                                  includeEventType: wantsEvents,
                                  includeLocks: includeLocks)
            }
            return [UInt8](text.utf8)
        }

        if wantsAllKeys {
            switch event.key {
            case .functional(let key):
                if key == .enter || key == .tab || key == .backspace {
                    return encodeCsiU(event: event,
                                      overrideKeyCode: functionalUnicodeCodepoint(for: key),
                                      includeText: includeAssociatedText,
                                      includeAlternates: wantsAlternates,
                                      includeEventType: wantsEvents,
                                      includeLocks: true)
                }
                return encodeFunctionalKey(key,
                                           event: event,
                                           disambiguate: true,
                                           includeText: includeAssociatedText,
                                           includeEventType: wantsEvents,
                                           includeAlternates: wantsAlternates,
                                           includeLocks: true)
            case .unicode:
                return encodeCsiU(event: event,
                                  includeText: includeAssociatedText,
                                  includeAlternates: wantsAlternates,
                                  includeEventType: wantsEvents,
                                  includeLocks: true)
            case .none:
                return nil
            }
        }

        // Alternate keys only enrich an escape sequence selected for other reasons.
        if case .unicode = event.key,
           let text = event.text, !text.isEmpty,
           !modifiersPreventText(event.modifiers) {
            return event.eventType == .release ? nil : [UInt8](text.utf8)
        }

        // Legacy xterm modifyOtherKeys levels 1 & 2 (D5, only when flags.isEmpty).
        if isLegacyMode && modifyOtherKeys > 0 {
            if let modified = encodeModifyOtherKeys(event: event) {
                return modified
            }
        }

        return encodeNonText(
            event: event,
            disambiguate: wantsDisambiguate,
            includeEventType: wantsEvents,
            includeAlternates: wantsAlternates,
            includeLocks: includeLocks
        )
    }

    private func encodeNonText(event: TerminalKeyEvent,
                               disambiguate: Bool,
                               includeEventType: Bool,
                               includeAlternates: Bool,
                               includeLocks: Bool) -> [UInt8]? {
        switch event.key {
        case .none:
            return nil
        case .unicode(let codepoint):
            // Kitty's legacy text combinations exclude Ctrl+Shift and extended modifiers.
            // Keep the original xterm mappings when Kitty is inactive.
            let requiresCsiU = !flags.isEmpty &&
                (event.modifiers.contains([.ctrl, .shift]) || hasNonLegacyModifiers(event.modifiers))
            if !disambiguate && !requiresCsiU {
                return legacyTextKeySequence(event: event)
            }
            var updated = event
            updated.text = nil
            return encodeCsiU(event: updated,
                              overrideKeyCode: Int(codepoint),
                              includeText: false,
                              includeAlternates: includeAlternates,
                              includeEventType: includeEventType,
                              includeLocks: includeLocks)
        case .functional(let key):
            return encodeFunctionalKey(
                key,
                event: event,
                disambiguate: disambiguate,
                includeText: false,
                includeEventType: includeEventType,
                includeAlternates: includeAlternates,
                includeLocks: includeLocks
            )
        }
    }

    private func encodeFunctionalKey(_ key: TerminalFunctionalKey,
                                     event: TerminalKeyEvent,
                                     disambiguate: Bool,
                                     includeText: Bool,
                                     includeEventType: Bool,
                                     includeAlternates: Bool,
                                     includeLocks: Bool) -> [UInt8]? {
        if !disambiguate && flags.isEmpty && hasNonLegacyModifiers(event.modifiers) {
            return nil
        }

        let modifiers = modifiersValue(for: event.modifiers, includeLocks: includeLocks)
        let includeType = includeEventType && event.eventType != .press
        let wantsModifiersField = modifiers != 0 || includeType

        switch key {
        case .escape:
            if disambiguate {
                return encodeCsiU(event: event, overrideKeyCode: 27, includeText: false, includeAlternates: includeAlternates, includeEventType: includeEventType, includeLocks: includeLocks)
            }
            return legacySpecialKeySequence(for: key, modifiers: event.modifiers, eventType: event.eventType)
        case .enter, .tab, .backspace:
            // Only the report-all path above may send releases for these three keys.
            guard event.eventType != .release else { return nil }
            if disambiguate && hasNonLockModifiers(event.modifiers) {
                return encodeCsiU(event: event,
                                  overrideKeyCode: functionalUnicodeCodepoint(for: key),
                                  includeText: false,
                                  includeAlternates: includeAlternates,
                                  includeEventType: includeEventType,
                                  includeLocks: includeLocks)
            }
            return legacySpecialKeySequence(for: key, modifiers: event.modifiers, eventType: event.eventType)
        default:
            break
        }

        if !disambiguate {
            if let legacyKeypad = legacyKeypadSequence(for: key, modifiers: event.modifiers, eventType: event.eventType) {
                return legacyKeypad
            }
            if isLegacyKeypadNumericKey(key) {
                return nil
            }
            if let mappedNav = legacyKeypadNavigationTarget(for: key) {
                return encodeFunctionalKey(mappedNav,
                                           event: event,
                                           disambiguate: false,
                                           includeText: false,
                                           includeEventType: includeEventType,
                                           includeAlternates: includeAlternates,
                                           includeLocks: includeLocks)
            }
            if key == .keypadBegin {
                let letter = UInt8(ascii: "E")
                if !wantsModifiersField {
                    if applicationCursor {
                        return [ControlCodes.ESC, 0x4f, letter]
                    }
                    return buildCsi(String(UnicodeScalar(letter)))
                }
                return buildCsiWithModifier(number: 1,
                                            modifiers: modifiers,
                                            eventType: includeType ? event.eventType : nil,
                                            terminator: UnicodeScalar(letter),
                                            omitDefaultNumber: true)
            }
            if key == .f3 {
                let letter = UInt8(ascii: "R")
                if !wantsModifiersField {
                    return [ControlCodes.ESC, 0x4f, letter]
                }
                return buildCsiWithModifier(number: 1,
                                            modifiers: modifiers,
                                            eventType: includeType ? event.eventType : nil,
                                            terminator: UnicodeScalar(letter),
                                            omitDefaultNumber: true)
            }
        }

        switch functionalEncoding(for: key) {
        case .csiLetter(let letter):
            if !disambiguate && !wantsModifiersField {
                if usesSs3InLegacy(key: key) {
                    return [ControlCodes.ESC, 0x4f, letter]
                }
                let scalar = UnicodeScalar(letter)
                return buildCsi(String(scalar))
            }
            let scalar = UnicodeScalar(letter)
            return buildCsiWithModifier(number: 1,
                                        modifiers: modifiers,
                                        eventType: includeType ? event.eventType : nil,
                                        terminator: scalar,
                                        omitDefaultNumber: true)
        case .csiTilde(let number):
            return buildCsiWithModifier(number: number, modifiers: modifiers, eventType: includeType ? event.eventType : nil, terminator: "~")
        case .csiU(let codepoint):
            if !disambiguate {
                return nil
            }
            var updated = event
            if !includeText {
                updated.text = nil
            }
            return encodeCsiU(
                event: updated,
                overrideKeyCode: codepoint,
                includeText: includeText,
                includeAlternates: includeAlternates,
                includeEventType: includeEventType,
                includeLocks: includeLocks
            )
        }
    }

    private func encodeCsiU(event: TerminalKeyEvent,
                            overrideKeyCode: Int? = nil,
                            includeText: Bool,
                            includeAlternates: Bool,
                            includeEventType: Bool,
                            includeLocks: Bool) -> [UInt8] {
        let keyCode: Int
        if let override = overrideKeyCode {
            keyCode = override
        } else {
            switch event.key {
            case .unicode(let codepoint):
                keyCode = Int(codepoint)
            case .functional(let key):
                keyCode = functionalUnicodeCodepoint(for: key) ?? 0
            case .none:
                keyCode = 0
            }
        }

        let modifiers = modifiersValue(for: event.modifiers, includeLocks: includeLocks)
        let includeType = includeEventType && event.eventType != .press
        let textCodepoints = includeText ? textCodepoints(from: event.text) : nil
        let includeModifiersField = includeType || modifiers != 0

        var body = "\(keyCode)"
        if includeAlternates {
            let shifted = event.modifiers.contains(.shift) ? event.shiftedKey : nil
            let base = event.baseLayoutKey
            if shifted != nil || base != nil {
                if let shifted {
                    body += ":\(shifted.value)"
                } else {
                    body += ":"
                }
                if let base {
                    body += ":\(base.value)"
                }
            }
        }

        if includeModifiersField {
            let modValue = modifiers + 1
            if includeType {
                body += ";\(modValue):\(event.eventType.rawValue)"
            } else {
                body += ";\(modValue)"
            }
        }

        if let textCodepoints, !textCodepoints.isEmpty {
            if !includeModifiersField {
                body += ";;"
            } else {
                body += ";"
            }
            body += textCodepoints.map(String.init).joined(separator: ":")
        }

        return buildCsi("\(body)u")
    }

    private func buildCsi(_ payload: String) -> [UInt8] {
        var bytes = [ControlCodes.ESC, 0x5b]
        bytes.append(contentsOf: payload.utf8)
        return bytes
    }

    private func buildCsiWithModifier(number: Int,
                                      modifiers: Int,
                                      eventType: KittyKeyboardEventType?,
                                      terminator: UnicodeScalar,
                                      omitDefaultNumber: Bool) -> [UInt8] {
        let includeField = modifiers != 0 || eventType != nil
        var payload = ""
        if !omitDefaultNumber || includeField || number != 1 {
            payload = "\(number)"
        }
        if includeField {
            let modValue = modifiers + 1
            if payload.isEmpty {
                payload = "\(number)"
            }
            if let eventType {
                payload += ";\(modValue):\(eventType.rawValue)"
            } else {
                payload += ";\(modValue)"
            }
        }
        payload.append(Character(terminator))
        return buildCsi(payload)
    }

    private func buildCsiWithModifier(number: Int,
                                      modifiers: Int,
                                      eventType: KittyKeyboardEventType?,
                                      terminator: String) -> [UInt8] {
        let includeField = modifiers != 0 || eventType != nil
        var payload = "\(number)"
        if includeField {
            let modValue = modifiers + 1
            if let eventType {
                payload += ";\(modValue):\(eventType.rawValue)"
            } else {
                payload += ";\(modValue)"
            }
        }
        payload.append(contentsOf: terminator)
        return buildCsi(payload)
    }

    private func modifiersValue(for modifiers: KittyKeyboardModifiers, includeLocks: Bool) -> Int {
        var filtered = modifiers
        if !includeLocks {
            filtered.remove([.capsLock, .numLock])
        }
        return filtered.rawValue
    }

    private func encodeModifyOtherKeys(event: TerminalKeyEvent) -> [UInt8]? {
        guard event.eventType != .release,
              !hasNonLegacyModifiers(event.modifiers) else {
            return nil
        }

        let hasShift = event.modifiers.contains(.shift)
        let hasAlt = event.modifiers.contains(.alt)
        let hasCtrl = event.modifiers.contains(.ctrl)
        let modParam = 1 + (hasShift ? 1 : 0) + (hasAlt ? 2 : 0) + (hasCtrl ? 4 : 0)
        guard modParam > 1 else {
            return nil
        }

        switch event.key {
        case .functional(.tab):
            if modifyOtherKeys >= 2 || (modifyOtherKeys == 1 && (hasCtrl || hasAlt)) {
                return buildCsi("27;\(modParam);9~")
            }
            return nil
        case .functional(.enter), .functional(.keypadEnter):
            return buildCsi("27;\(modParam);13~")
        case .functional(.escape):
            if modifyOtherKeys >= 2 || hasShift || hasCtrl {
                return buildCsi("27;\(modParam);27~")
            }
            return nil
        case .functional(.backspace):
            if modifyOtherKeys >= 2 || (hasShift && (hasCtrl || hasAlt)) {
                return buildCsi("27;\(modParam);127~")
            }
            return nil
        case .unicode(let codepoint):
            if modifyOtherKeys >= 2 && (hasCtrl || hasAlt) && hasShift,
               let printable = modifyOtherKeysPrintableCodepoint(for: event, codepoint: codepoint, hasShift: hasShift) {
                return buildCsi("27;\(modParam);\(printable)~")
            }
            return nil
        default:
            return nil
        }
    }

    private func modifyOtherKeysPrintableCodepoint(for event: TerminalKeyEvent,
                                                   codepoint: UInt32,
                                                   hasShift: Bool) -> UInt32? {
        if hasShift, let shifted = event.shiftedKey, (0x20...0x7E).contains(shifted.value) {
            return shifted.value
        }
        if (0x20...0x7E).contains(codepoint) {
            if hasShift, (0x61...0x7A).contains(codepoint) {
                return codepoint - 0x20
            }
            return codepoint
        }
        if let base = event.baseLayoutKey, (0x20...0x7E).contains(base.value) {
            if hasShift, (0x61...0x7A).contains(base.value) {
                return base.value - 0x20
            }
            return base.value
        }
        return nil
    }

    private func legacyTextKeySequence(event: TerminalKeyEvent) -> [UInt8]? {
        if event.eventType == .release {
            return nil
        }
        guard case let .unicode(codepoint) = event.key,
              let scalar = UnicodeScalar(codepoint) else {
            return nil
        }

        var modifiers = event.modifiers
        modifiers.remove([.capsLock, .numLock])
        let legacyMask: KittyKeyboardModifiers = [.shift, .alt, .ctrl]
        if !modifiers.subtracting(legacyMask).isEmpty {
            return nil
        }

        var output: [UInt8] = []
        if modifiers.contains(.alt) {
            output.append(ControlCodes.ESC)
        }

        if modifiers.contains(.ctrl) {
            let mapped: UInt8?
            if modifiers.contains(.shift),
               let shifted = event.shiftedKey,
               let shiftedMapped = legacyControlMapping(for: shifted) {
                mapped = shiftedMapped
            } else {
                mapped = legacyControlMapping(for: scalar)
            }
            guard let mapped else {
                return nil
            }
            output.append(mapped)
            return output
        }

        if let text = event.text, !text.isEmpty {
            output.append(contentsOf: text.utf8)
            return output
        }

        let outputScalar: UnicodeScalar
        if modifiers.contains(.shift) {
            outputScalar = event.shiftedKey ?? scalar
        } else {
            outputScalar = scalar
        }

        output.append(contentsOf: String(outputScalar).utf8)
        return output
    }

    private func legacyControlMapping(for scalar: UnicodeScalar) -> UInt8? {
        if scalar.value >= 0x41 && scalar.value <= 0x5A {
            return UInt8(scalar.value - 0x40)
        }
        if scalar.value >= 0x61 && scalar.value <= 0x7A {
            return UInt8(scalar.value - 0x60)
        }
        switch scalar {
        case " ", "@", "2":
            return ControlCodes.NUL
        case "[", "3":
            return ControlCodes.ESC
        case "\\", "4":
            return 0x1C
        case "]", "5":
            return 0x1D
        case "^", "6", "~":
            return 0x1E
        case "_", "/", "7":
            return 0x1F
        case "?", "8":
            return ControlCodes.DEL
        default:
            // Ctrl preserves unmapped ASCII, including the digits 0, 1 and 9.
            return scalar.isASCII ? UInt8(scalar.value) : nil
        }
    }

    private func legacySpecialKeySequence(for key: TerminalFunctionalKey,
                                          modifiers: KittyKeyboardModifiers,
                                          eventType: KittyKeyboardEventType) -> [UInt8]? {
        if eventType == .release || hasNonLegacyModifiers(modifiers) {
            return nil
        }
        let sequence: [UInt8]
        switch key {
        case .enter:
            sequence = EscapeSequences.cmdRet
        case .escape:
            sequence = EscapeSequences.cmdEsc
        case .backspace:
            if modifiers.contains(.ctrl) != backspaceSendsControlH {
                sequence = [ControlCodes.BS]
            } else {
                sequence = EscapeSequences.cmdDel
            }
        case .tab:
            if modifiers.contains(.shift) {
                sequence = EscapeSequences.cmdBackTab
            } else {
                sequence = EscapeSequences.cmdTab
            }
        default:
            return nil
        }
        if modifiers.contains(.alt) {
            return [ControlCodes.ESC] + sequence
        }
        return sequence
    }

    private func isLegacyKeypadNumericKey(_ key: TerminalFunctionalKey) -> Bool {
        switch key {
        case .keypad0, .keypad1, .keypad2, .keypad3, .keypad4,
             .keypad5, .keypad6, .keypad7, .keypad8, .keypad9,
             .keypadDecimal, .keypadDivide, .keypadMultiply, .keypadSubtract,
             .keypadAdd, .keypadEnter, .keypadEqual, .keypadSeparator:
            return true
        default:
            return false
        }
    }

    private func legacyKeypadSequence(for key: TerminalFunctionalKey,
                                      modifiers: KittyKeyboardModifiers,
                                      eventType: KittyKeyboardEventType) -> [UInt8]? {
        guard isLegacyKeypadNumericKey(key) else {
            return nil
        }
        if eventType == .release || hasNonLegacyModifiers(modifiers) {
            return nil
        }
        let ss3Byte: UInt8
        let numericByte: UInt8
        switch key {
        case .keypad0: ss3Byte = UInt8(ascii: "p"); numericByte = UInt8(ascii: "0")
        case .keypad1: ss3Byte = UInt8(ascii: "q"); numericByte = UInt8(ascii: "1")
        case .keypad2: ss3Byte = UInt8(ascii: "r"); numericByte = UInt8(ascii: "2")
        case .keypad3: ss3Byte = UInt8(ascii: "s"); numericByte = UInt8(ascii: "3")
        case .keypad4: ss3Byte = UInt8(ascii: "t"); numericByte = UInt8(ascii: "4")
        case .keypad5: ss3Byte = UInt8(ascii: "u"); numericByte = UInt8(ascii: "5")
        case .keypad6: ss3Byte = UInt8(ascii: "v"); numericByte = UInt8(ascii: "6")
        case .keypad7: ss3Byte = UInt8(ascii: "w"); numericByte = UInt8(ascii: "7")
        case .keypad8: ss3Byte = UInt8(ascii: "x"); numericByte = UInt8(ascii: "8")
        case .keypad9: ss3Byte = UInt8(ascii: "y"); numericByte = UInt8(ascii: "9")
        case .keypadEnter: ss3Byte = UInt8(ascii: "M"); numericByte = ControlCodes.CR
        case .keypadDecimal: ss3Byte = UInt8(ascii: "n"); numericByte = UInt8(ascii: ".")
        case .keypadDivide: ss3Byte = UInt8(ascii: "o"); numericByte = UInt8(ascii: "/")
        case .keypadMultiply: ss3Byte = UInt8(ascii: "j"); numericByte = UInt8(ascii: "*")
        case .keypadSubtract: ss3Byte = UInt8(ascii: "m"); numericByte = UInt8(ascii: "-")
        case .keypadAdd: ss3Byte = UInt8(ascii: "k"); numericByte = UInt8(ascii: "+")
        case .keypadSeparator: ss3Byte = UInt8(ascii: "l"); numericByte = UInt8(ascii: ",")
        case .keypadEqual: ss3Byte = UInt8(ascii: "X"); numericByte = UInt8(ascii: "=")
        default:
            return nil
        }

        if applicationKeypad {
            return [ControlCodes.ESC, 0x4f, ss3Byte]
        }
        if modifiers.contains(.alt) {
            return [ControlCodes.ESC, numericByte]
        }
        return [numericByte]
    }

    private func legacyKeypadNavigationTarget(for key: TerminalFunctionalKey) -> TerminalFunctionalKey? {
        switch key {
        case .keypadLeft: return .left
        case .keypadRight: return .right
        case .keypadUp: return .up
        case .keypadDown: return .down
        case .keypadHome: return .home
        case .keypadEnd: return .end
        case .keypadPageUp: return .pageUp
        case .keypadPageDown: return .pageDown
        case .keypadInsert: return .insert
        case .keypadDelete: return .delete
        default: return nil
        }
    }

    private func hasNonLockModifiers(_ modifiers: KittyKeyboardModifiers) -> Bool {
        !modifiers.subtracting([.capsLock, .numLock]).isEmpty
    }

    private func hasNonLegacyModifiers(_ modifiers: KittyKeyboardModifiers) -> Bool {
        !modifiers.subtracting([.shift, .alt, .ctrl, .capsLock, .numLock]).isEmpty
    }

    private func usesSs3InLegacy(key: KittyFunctionalKey) -> Bool {
        switch key {
        case .f1, .f2, .f3, .f4:
            return true
        case .up, .down, .left, .right, .home, .end:
            return applicationCursor
        default:
            return false
        }
    }

    private func textCodepoints(from text: String?) -> [Int]? {
        guard let text else { return nil }
        var codepoints: [Int] = []
        for scalar in text.unicodeScalars {
            if scalar.value < 0x20 || (scalar.value >= 0x7f && scalar.value <= 0x9f) {
                continue
            }
            codepoints.append(Int(scalar.value))
        }
        if codepoints.isEmpty {
            return nil
        }
        return codepoints
    }

    private func modifiersPreventText(_ modifiers: KittyKeyboardModifiers) -> Bool {
        let textPreventing: KittyKeyboardModifiers = [.alt, .ctrl, .super, .hyper, .meta]
        return !modifiers.intersection(textPreventing).isEmpty
    }

    private func containsControlScalars(_ text: String) -> Bool {
        for scalar in text.unicodeScalars {
            if scalar.value < 0x20 || (scalar.value >= 0x7f && scalar.value <= 0x9f) {
                return true
            }
        }
        return false
    }

    private func isModifierFunctionalKey(_ key: KittyFunctionalKey) -> Bool {
        switch key {
        case .leftShift, .rightShift,
             .leftControl, .rightControl,
             .leftAlt, .rightAlt,
             .leftSuper, .rightSuper,
             .leftHyper, .rightHyper,
             .leftMeta, .rightMeta,
             .isoLevel3Shift, .isoLevel5Shift:
            return true
        default:
            return false
        }
    }

    private enum FunctionalEncoding {
        case csiLetter(UInt8)
        case csiTilde(Int)
        case csiU(Int)
    }

    private func functionalEncoding(for key: KittyFunctionalKey) -> FunctionalEncoding {
        switch key {
        case .up:
            return .csiLetter(UInt8(ascii: "A"))
        case .down:
            return .csiLetter(UInt8(ascii: "B"))
        case .right:
            return .csiLetter(UInt8(ascii: "C"))
        case .left:
            return .csiLetter(UInt8(ascii: "D"))
        case .home:
            return .csiLetter(UInt8(ascii: "H"))
        case .end:
            return .csiLetter(UInt8(ascii: "F"))
        case .f1:
            return .csiLetter(UInt8(ascii: "P"))
        case .f2:
            return .csiLetter(UInt8(ascii: "Q"))
        case .f3:
            return .csiTilde(13)
        case .f4:
            return .csiLetter(UInt8(ascii: "S"))
        case .keypadBegin:
            return .csiU(57427)
        case .insert:
            return .csiTilde(2)
        case .delete:
            return .csiTilde(3)
        case .pageUp:
            return .csiTilde(5)
        case .pageDown:
            return .csiTilde(6)
        case .f5:
            return .csiTilde(15)
        case .f6:
            return .csiTilde(17)
        case .f7:
            return .csiTilde(18)
        case .f8:
            return .csiTilde(19)
        case .f9:
            return .csiTilde(20)
        case .f10:
            return .csiTilde(21)
        case .f11:
            return .csiTilde(23)
        case .f12:
            return .csiTilde(24)
        case .menu:
            return .csiU(57363)
        case .f13:
            return .csiU(57376)
        case .f14:
            return .csiU(57377)
        case .f15:
            return .csiU(57378)
        case .f16:
            return .csiU(57379)
        case .f17:
            return .csiU(57380)
        case .f18:
            return .csiU(57381)
        case .f19:
            return .csiU(57382)
        case .f20:
            return .csiU(57383)
        case .f21:
            return .csiU(57384)
        case .f22:
            return .csiU(57385)
        case .f23:
            return .csiU(57386)
        case .f24:
            return .csiU(57387)
        case .f25:
            return .csiU(57388)
        case .f26:
            return .csiU(57389)
        case .f27:
            return .csiU(57390)
        case .f28:
            return .csiU(57391)
        case .f29:
            return .csiU(57392)
        case .f30:
            return .csiU(57393)
        case .f31:
            return .csiU(57394)
        case .f32:
            return .csiU(57395)
        case .f33:
            return .csiU(57396)
        case .f34:
            return .csiU(57397)
        case .f35:
            return .csiU(57398)
        case .capsLock:
            return .csiU(57358)
        case .scrollLock:
            return .csiU(57359)
        case .numLock:
            return .csiU(57360)
        case .printScreen:
            return .csiU(57361)
        case .pause:
            return .csiU(57362)
        case .keypad0:
            return .csiU(57399)
        case .keypad1:
            return .csiU(57400)
        case .keypad2:
            return .csiU(57401)
        case .keypad3:
            return .csiU(57402)
        case .keypad4:
            return .csiU(57403)
        case .keypad5:
            return .csiU(57404)
        case .keypad6:
            return .csiU(57405)
        case .keypad7:
            return .csiU(57406)
        case .keypad8:
            return .csiU(57407)
        case .keypad9:
            return .csiU(57408)
        case .keypadDecimal:
            return .csiU(57409)
        case .keypadDivide:
            return .csiU(57410)
        case .keypadMultiply:
            return .csiU(57411)
        case .keypadSubtract:
            return .csiU(57412)
        case .keypadAdd:
            return .csiU(57413)
        case .keypadEnter:
            return .csiU(57414)
        case .keypadEqual:
            return .csiU(57415)
        case .keypadSeparator:
            return .csiU(57416)
        case .keypadLeft:
            return .csiU(57417)
        case .keypadRight:
            return .csiU(57418)
        case .keypadUp:
            return .csiU(57419)
        case .keypadDown:
            return .csiU(57420)
        case .keypadPageUp:
            return .csiU(57421)
        case .keypadPageDown:
            return .csiU(57422)
        case .keypadHome:
            return .csiU(57423)
        case .keypadEnd:
            return .csiU(57424)
        case .keypadInsert:
            return .csiU(57425)
        case .keypadDelete:
            return .csiU(57426)
        case .mediaPlay:
            return .csiU(57428)
        case .mediaPause:
            return .csiU(57429)
        case .mediaPlayPause:
            return .csiU(57430)
        case .mediaReverse:
            return .csiU(57431)
        case .mediaStop:
            return .csiU(57432)
        case .mediaFastForward:
            return .csiU(57433)
        case .mediaRewind:
            return .csiU(57434)
        case .mediaTrackNext:
            return .csiU(57435)
        case .mediaTrackPrevious:
            return .csiU(57436)
        case .mediaRecord:
            return .csiU(57437)
        case .volumeDown:
            return .csiU(57438)
        case .volumeUp:
            return .csiU(57439)
        case .volumeMute:
            return .csiU(57440)
        case .leftShift:
            return .csiU(57441)
        case .leftControl:
            return .csiU(57442)
        case .leftAlt:
            return .csiU(57443)
        case .leftSuper:
            return .csiU(57444)
        case .leftHyper:
            return .csiU(57445)
        case .leftMeta:
            return .csiU(57446)
        case .rightShift:
            return .csiU(57447)
        case .rightControl:
            return .csiU(57448)
        case .rightAlt:
            return .csiU(57449)
        case .rightSuper:
            return .csiU(57450)
        case .rightHyper:
            return .csiU(57451)
        case .rightMeta:
            return .csiU(57452)
        case .isoLevel3Shift:
            return .csiU(57453)
        case .isoLevel5Shift:
            return .csiU(57454)
        case .escape, .enter, .tab, .backspace:
            return .csiU(0)
        }
    }

    private func functionalUnicodeCodepoint(for key: KittyFunctionalKey) -> Int? {
        switch key {
        case .escape:
            return 27
        case .enter:
            return 13
        case .tab:
            return 9
        case .backspace:
            return 127
        default:
            if case let .csiU(codepoint) = functionalEncoding(for: key) {
                return codepoint
            }
            return nil
        }
    }
}

