import XCTest
@testable import SwiftTerm

final class TerminalKeyEncodingTests: XCTestCase {
    private func makeTerminal() -> TerminalStateGuard {
        TerminalStateGuard()
    }

    private func ascii(_ literal: StaticString) -> [UInt8] {
        Array(literal.description.utf8)
    }

    private func assertSendableEquatableHashable<T: Sendable & Equatable & Hashable>(
        _ a: T,
        _ b: T,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertEqual(a, a, file: file, line: line)
        XCTAssertNotEqual(a, b, file: file, line: line)
        let set: Set<T> = [a, b, a]
        XCTAssertEqual(set.count, 2, file: file, line: line)
    }

    // MARK: - Public API Contract & Swift 6 Conformances (K7)

    func testPublicAPIConformancesAndDefaults() {
        XCTAssertTrue(TerminalKeyEventType.self == KittyKeyboardEventType.self)
        XCTAssertTrue(TerminalKeyModifiers.self == KittyKeyboardModifiers.self)

        assertSendableEquatableHashable(KittyKeyboardFlags.disambiguate, KittyKeyboardFlags.reportAllKeys)
        assertSendableEquatableHashable(KittyKeyboardEventType.press, KittyKeyboardEventType.release)
        assertSendableEquatableHashable(TerminalKeyModifiers.ctrl, TerminalKeyModifiers.super)
        assertSendableEquatableHashable(TerminalKeyTextKind.normal, TerminalKeyTextKind.composing)
        assertSendableEquatableHashable(TerminalKeyTextKind.composing, TerminalKeyTextKind.imeCommitted)
        assertSendableEquatableHashable(TerminalFunctionalKey.enter, TerminalFunctionalKey.backspace)
        assertSendableEquatableHashable(TerminalKey.unicode(0x61), TerminalKey.functional(.up))
        assertSendableEquatableHashable(TerminalKey.none, TerminalKey.unicode(0x62))

        let defaultEvent = TerminalKeyEvent(key: .unicode(0x61))
        XCTAssertEqual(defaultEvent.key, .unicode(0x61))
        XCTAssertEqual(defaultEvent.modifiers, [])
        XCTAssertEqual(defaultEvent.eventType, .press)
        XCTAssertNil(defaultEvent.text)
        XCTAssertNil(defaultEvent.shiftedKey)
        XCTAssertNil(defaultEvent.baseLayoutKey)
        XCTAssertEqual(defaultEvent.textKind, .normal)
        XCTAssertFalse(defaultEvent.backspaceSendsControlH)
        XCTAssertFalse(defaultEvent.isComposing)

        let composingEvent = TerminalKeyEvent(key: .unicode(0x61), text: "a", textKind: .composing)
        XCTAssertTrue(composingEvent.isComposing)
        let imeEvent = TerminalKeyEvent(key: .none, text: "中", textKind: .imeCommitted)
        XCTAssertFalse(imeEvent.isComposing)

        assertSendableEquatableHashable(defaultEvent, composingEvent)
    }

    // MARK: - 1. Ordinary ASCII, Shifted Symbols & Multi-Scalar Unicode (V01-V13)

    func testLegacyPlainTextShiftedAndMultiScalarUTF8() {
        let terminal = makeTerminal()
        let cases: [(String, TerminalKeyEvent, [UInt8])] = [
            ("V01 a", TerminalKeyEvent(key: .unicode(0x61), text: "a"), [0x61]),
            ("V02 0", TerminalKeyEvent(key: .unicode(0x30), text: "0"), [0x30]),
            ("V03 space", TerminalKeyEvent(key: .unicode(0x20), text: " "), [0x20]),
            ("V04 Shift+a text", TerminalKeyEvent(key: .unicode(0x61), modifiers: [.shift], text: "A", shiftedKey: "A"), [0x41]),
            ("V05 Shift+a nil text", TerminalKeyEvent(key: .unicode(0x61), modifiers: [.shift], text: nil, shiftedKey: "A"), [0x41]),
            ("V06 Shift+1", TerminalKeyEvent(key: .unicode(0x31), modifiers: [.shift], text: "!", shiftedKey: "!"), [0x21]),
            ("V07 Shift+2", TerminalKeyEvent(key: .unicode(0x32), modifiers: [.shift], text: "@", shiftedKey: "@"), [0x40]),
            ("V08 e-acute", TerminalKeyEvent(key: .unicode(0x00E9), text: "é"), [0xC3, 0xA9]),
            ("V09 CJK", TerminalKeyEvent(key: .unicode(0x4E2D), text: "中"), [0xE4, 0xB8, 0xAD]),
            ("V10 multi-CJK", TerminalKeyEvent(key: .none, text: "你好"), [0xE4, 0xBD, 0xA0, 0xE5, 0xA5, 0xBD]),
            ("V11 emoji", TerminalKeyEvent(key: .unicode(0x1F680), text: "🚀"), [0xF0, 0x9F, 0x9A, 0x80]),
            ("V12 ZWJ emoji", TerminalKeyEvent(key: .none, text: "👩‍💻"), [0xF0, 0x9F, 0x91, 0xA9, 0xE2, 0x80, 0x8D, 0xF0, 0x9F, 0x92, 0xBB]),
            ("V13 combining", TerminalKeyEvent(key: .none, text: "e\u{0301}"), [0x65, 0xCC, 0x81])
        ]
        for (label, event, expected) in cases {
            XCTAssertEqual(terminal.encode(event), expected, label)
        }
    }

    // MARK: - 2. Cursor Keys Normal, Application & Modified (V14-V21, V24-V33, D3)

    func testLegacyCursorKeysNormalApplicationAndModifiers() {
        let terminal = makeTerminal()
        XCTAssertFalse(terminal.withViewportLock { $0.applicationCursor })

        XCTAssertEqual(terminal.encode(TerminalKeyEvent(key: .functional(.up))), [0x1B, 0x5B, 0x41], "V14")
        XCTAssertEqual(terminal.encode(TerminalKeyEvent(key: .functional(.down))), [0x1B, 0x5B, 0x42], "V15")
        XCTAssertEqual(terminal.encode(TerminalKeyEvent(key: .functional(.right))), [0x1B, 0x5B, 0x43], "V16")
        XCTAssertEqual(terminal.encode(TerminalKeyEvent(key: .functional(.left))), [0x1B, 0x5B, 0x44], "V17")

        terminal.feed(text: "\u{1B}[?1h")
        XCTAssertTrue(terminal.withViewportLock { $0.applicationCursor })
        XCTAssertEqual(terminal.encode(TerminalKeyEvent(key: .functional(.up))), [0x1B, 0x4F, 0x41], "V18")
        XCTAssertEqual(terminal.encode(TerminalKeyEvent(key: .functional(.down))), [0x1B, 0x4F, 0x42], "V19")
        XCTAssertEqual(terminal.encode(TerminalKeyEvent(key: .functional(.right))), [0x1B, 0x4F, 0x43], "V20")
        XCTAssertEqual(terminal.encode(TerminalKeyEvent(key: .functional(.left))), [0x1B, 0x4F, 0x44], "V21")

        // Modified arrows use CSI even in application cursor mode
        XCTAssertEqual(terminal.encode(TerminalKeyEvent(key: .functional(.down), modifiers: [.shift])), [0x1B, 0x5B, 0x31, 0x3B, 0x32, 0x42], "V25")
        XCTAssertEqual(terminal.encode(TerminalKeyEvent(key: .functional(.right), modifiers: [.ctrl])), [0x1B, 0x5B, 0x31, 0x3B, 0x35, 0x43], "V30")

        terminal.feed(text: "\u{1B}[?1l")
        XCTAssertFalse(terminal.withViewportLock { $0.applicationCursor })

        let modified: [(String, TerminalFunctionalKey, TerminalKeyModifiers, [UInt8])] = [
            ("V24 Shift+Up", .up, [.shift], [0x1B, 0x5B, 0x31, 0x3B, 0x32, 0x41]),
            ("V26 D3 Alt+Left", .left, [.alt], [0x1B, 0x5B, 0x31, 0x3B, 0x33, 0x44]),
            ("V27 D3 Alt+Right", .right, [.alt], [0x1B, 0x5B, 0x31, 0x3B, 0x33, 0x43]),
            ("V28 Shift+Alt+Left", .left, [.shift, .alt], [0x1B, 0x5B, 0x31, 0x3B, 0x34, 0x44]),
            ("V29 Ctrl+Left", .left, [.ctrl], [0x1B, 0x5B, 0x31, 0x3B, 0x35, 0x44]),
            ("V31 Ctrl+Shift+Down", .down, [.ctrl, .shift], [0x1B, 0x5B, 0x31, 0x3B, 0x36, 0x42]),
            ("V32 Ctrl+Alt+Up", .up, [.ctrl, .alt], [0x1B, 0x5B, 0x31, 0x3B, 0x37, 0x41]),
            ("V33 Ctrl+Alt+Shift+Right", .right, [.ctrl, .alt, .shift], [0x1B, 0x5B, 0x31, 0x3B, 0x38, 0x43])
        ]
        for (label, key, mods, expected) in modified {
            XCTAssertEqual(terminal.encode(TerminalKeyEvent(key: .functional(key), modifiers: mods)), expected, label)
        }
    }

    // MARK: - 3. Navigation & Editing Keys (V34-V37, V40-V51, D7)

    func testLegacyNavigationAndEditingKeys() {
        let terminal = makeTerminal()

        XCTAssertEqual(terminal.encode(TerminalKeyEvent(key: .functional(.home))), [0x1B, 0x5B, 0x48], "V34")
        XCTAssertEqual(terminal.encode(TerminalKeyEvent(key: .functional(.end))), [0x1B, 0x5B, 0x46], "V36")

        terminal.feed(text: "\u{1B}[?1h")
        XCTAssertEqual(terminal.encode(TerminalKeyEvent(key: .functional(.home))), [0x1B, 0x4F, 0x48], "V35")
        XCTAssertEqual(terminal.encode(TerminalKeyEvent(key: .functional(.end))), [0x1B, 0x4F, 0x46], "V37")
        XCTAssertEqual(terminal.encode(TerminalKeyEvent(key: .functional(.end), modifiers: [.ctrl])), [0x1B, 0x5B, 0x31, 0x3B, 0x35, 0x46], "V41")
        terminal.feed(text: "\u{1B}[?1l")

        let cases: [(String, TerminalFunctionalKey, TerminalKeyModifiers, [UInt8])] = [
            ("V40 Shift+Home", .home, [.shift], [0x1B, 0x5B, 0x31, 0x3B, 0x32, 0x48]),
            ("V42 Insert", .insert, [], [0x1B, 0x5B, 0x32, 0x7E]),
            ("V43 Shift+Insert", .insert, [.shift], [0x1B, 0x5B, 0x32, 0x3B, 0x32, 0x7E]),
            ("V44 Delete", .delete, [], [0x1B, 0x5B, 0x33, 0x7E]),
            ("V45 Shift+Delete", .delete, [.shift], [0x1B, 0x5B, 0x33, 0x3B, 0x32, 0x7E]),
            ("V46 Alt+Delete", .delete, [.alt], [0x1B, 0x5B, 0x33, 0x3B, 0x33, 0x7E]),
            ("V47 Ctrl+Delete", .delete, [.ctrl], [0x1B, 0x5B, 0x33, 0x3B, 0x35, 0x7E]),
            ("V48 D7 PageUp", .pageUp, [], [0x1B, 0x5B, 0x35, 0x7E]),
            ("V49 D7 Shift+PageUp", .pageUp, [.shift], [0x1B, 0x5B, 0x35, 0x3B, 0x32, 0x7E]),
            ("V50 D7 PageDown", .pageDown, [], [0x1B, 0x5B, 0x36, 0x7E]),
            ("V51 D7 Ctrl+PageDown", .pageDown, [.ctrl], [0x1B, 0x5B, 0x36, 0x3B, 0x35, 0x7E])
        ]
        for (label, key, mods, expected) in cases {
            XCTAssertEqual(terminal.encode(TerminalKeyEvent(key: .functional(key), modifiers: mods)), expected, label)
        }
    }

    // MARK: - 4. Function Keys F1-F35 (V52-V59, V67-V76, V81, K5, D8)

    func testLegacyFunctionKeysF1ToF35() {
        let terminal = makeTerminal()
        let cases: [(String, TerminalFunctionalKey, TerminalKeyModifiers, [UInt8])] = [
            ("V52 F1", .f1, [], [0x1B, 0x4F, 0x50]),
            ("V53 F2", .f2, [], [0x1B, 0x4F, 0x51]),
            ("V54 K5 F3", .f3, [], [0x1B, 0x4F, 0x52]),
            ("V55 F4", .f4, [], [0x1B, 0x4F, 0x53]),
            ("V56 Shift+F1", .f1, [.shift], [0x1B, 0x5B, 0x31, 0x3B, 0x32, 0x50]),
            ("V57 Alt+F2", .f2, [.alt], [0x1B, 0x5B, 0x31, 0x3B, 0x33, 0x51]),
            ("V58 K5 Ctrl+F3", .f3, [.ctrl], [0x1B, 0x5B, 0x31, 0x3B, 0x35, 0x52]),
            ("V59 Ctrl+Shift+F4", .f4, [.ctrl, .shift], [0x1B, 0x5B, 0x31, 0x3B, 0x36, 0x53]),
            ("V67 F5", .f5, [], [0x1B, 0x5B, 0x31, 0x35, 0x7E]),
            ("V68 F6", .f6, [], [0x1B, 0x5B, 0x31, 0x37, 0x7E]),
            ("V69 F7", .f7, [], [0x1B, 0x5B, 0x31, 0x38, 0x7E]),
            ("V70 F8", .f8, [], [0x1B, 0x5B, 0x31, 0x39, 0x7E]),
            ("V71 F9", .f9, [], [0x1B, 0x5B, 0x32, 0x30, 0x7E]),
            ("V72 F10", .f10, [], [0x1B, 0x5B, 0x32, 0x31, 0x7E]),
            ("V73 F11", .f11, [], [0x1B, 0x5B, 0x32, 0x33, 0x7E]),
            ("V74 F12", .f12, [], [0x1B, 0x5B, 0x32, 0x34, 0x7E]),
            ("V75 Shift+F5", .f5, [.shift], [0x1B, 0x5B, 0x31, 0x35, 0x3B, 0x32, 0x7E]),
            ("V76 Ctrl+F12", .f12, [.ctrl], [0x1B, 0x5B, 0x32, 0x34, 0x3B, 0x35, 0x7E]),
            ("V81 D8 F13", .f13, [], []),
            ("D8 F20", .f20, [], []),
            ("D8 F35", .f35, [], [])
        ]
        for (label, key, mods, expected) in cases {
            XCTAssertEqual(terminal.encode(TerminalKeyEvent(key: .functional(key), modifiers: mods)), expected, label)
        }
    }

    // MARK: - 5. Enter, Tab, Escape, Backspace (V82-V98, D1, D2, D4, D6)

    func testLegacyEnterTabEscapeBackspace() {
        let terminal = makeTerminal()
        let cases: [(String, TerminalKeyEvent, [UInt8])] = [
            ("V82 Enter", TerminalKeyEvent(key: .functional(.enter)), [0x0D]),
            ("V83 Alt+Enter", TerminalKeyEvent(key: .functional(.enter), modifiers: [.alt]), [0x1B, 0x0D]),
            ("V84 D4 Shift+Enter", TerminalKeyEvent(key: .functional(.enter), modifiers: [.shift]), [0x0D]),
            ("V85 Tab", TerminalKeyEvent(key: .functional(.tab)), [0x09]),
            ("V86 Shift+Tab", TerminalKeyEvent(key: .functional(.tab), modifiers: [.shift]), [0x1B, 0x5B, 0x5A]),
            ("V87 D6 Alt+Tab", TerminalKeyEvent(key: .functional(.tab), modifiers: [.alt]), [0x1B, 0x09]),
            ("V88 D6 Alt+Shift+Tab", TerminalKeyEvent(key: .functional(.tab), modifiers: [.alt, .shift]), [0x1B, 0x1B, 0x5B, 0x5A]),
            ("V89 Ctrl+Tab", TerminalKeyEvent(key: .functional(.tab), modifiers: [.ctrl]), [0x09]),
            ("V90 Escape", TerminalKeyEvent(key: .functional(.escape)), [0x1B]),
            ("V91 Alt+Escape", TerminalKeyEvent(key: .functional(.escape), modifiers: [.alt]), [0x1B, 0x1B]),
            ("V92 BS default", TerminalKeyEvent(key: .functional(.backspace)), [0x7F]),
            ("V93 D1 BS ctrlH", TerminalKeyEvent(key: .functional(.backspace), backspaceSendsControlH: true), [0x08]),
            ("V94 Ctrl+BS", TerminalKeyEvent(key: .functional(.backspace), modifiers: [.ctrl]), [0x08]),
            ("V95 Ctrl+BS ctrlH", TerminalKeyEvent(key: .functional(.backspace), modifiers: [.ctrl], backspaceSendsControlH: true), [0x7F]),
            ("V96 Alt+BS", TerminalKeyEvent(key: .functional(.backspace), modifiers: [.alt]), [0x1B, 0x7F]),
            ("V97 D1 Alt+BS ctrlH", TerminalKeyEvent(key: .functional(.backspace), modifiers: [.alt], backspaceSendsControlH: true), [0x1B, 0x08]),
            ("V98 D2 Ctrl+Alt+BS", TerminalKeyEvent(key: .functional(.backspace), modifiers: [.ctrl, .alt]), [0x1B, 0x08]),
            ("Ctrl+Alt+BS ctrlH", TerminalKeyEvent(key: .functional(.backspace), modifiers: [.ctrl, .alt], backspaceSendsControlH: true), [0x1B, 0x7F])
        ]
        for (label, event, expected) in cases {
            XCTAssertEqual(terminal.encode(event), expected, label)
        }
    }

    // MARK: - 5.2 xterm modifyOtherKeys Levels 1 & 2 (V99-V107, D4, D5)

    func testModifyOtherKeysLevels1And2AndPrecedence() {
        let terminal = makeTerminal()

        // Level 1: CSI > 4;1 m
        terminal.feed(text: "\u{1B}[>4;1m")
        XCTAssertEqual(terminal.withViewportLock { $0.modifyOtherKeys }, 1)
        XCTAssertEqual(terminal.encode(TerminalKeyEvent(key: .functional(.enter), modifiers: [.shift])), ascii("\u{1B}[27;2;13~"), "V99")
        XCTAssertEqual(terminal.encode(TerminalKeyEvent(key: .functional(.tab), modifiers: [.shift])), [0x1B, 0x5B, 0x5A], "V101")
        XCTAssertEqual(terminal.encode(TerminalKeyEvent(key: .functional(.tab), modifiers: [.ctrl])), ascii("\u{1B}[27;5;9~"), "V102")
        XCTAssertEqual(terminal.encode(TerminalKeyEvent(key: .functional(.tab), modifiers: [.alt])), ascii("\u{1B}[27;3;9~"), "mok1 Alt+Tab")
        XCTAssertEqual(terminal.encode(TerminalKeyEvent(key: .functional(.escape), modifiers: [.shift])), ascii("\u{1B}[27;2;27~"), "V104")
        XCTAssertEqual(terminal.encode(TerminalKeyEvent(key: .functional(.escape), modifiers: [.alt])), [0x1B, 0x1B], "mok1 Alt+Esc legacy")
        XCTAssertEqual(terminal.encode(TerminalKeyEvent(key: .functional(.backspace), modifiers: [.ctrl, .shift])), ascii("\u{1B}[27;6;127~"), "V105")
        XCTAssertEqual(terminal.encode(TerminalKeyEvent(key: .functional(.backspace), modifiers: [.alt])), [0x1B, 0x7F], "mok1 Alt+BS legacy")
        XCTAssertEqual(terminal.encode(TerminalKeyEvent(key: .unicode(0x61), modifiers: [.ctrl, .shift], shiftedKey: "A")), [0x01], "mok1 Ctrl+Shift+a legacy")

        // Level 2: CSI > 4;2 m
        terminal.feed(text: "\u{1B}[>4;2m")
        XCTAssertEqual(terminal.withViewportLock { $0.modifyOtherKeys }, 2)
        XCTAssertEqual(terminal.encode(TerminalKeyEvent(key: .functional(.enter), modifiers: [.shift])), ascii("\u{1B}[27;2;13~"), "V100")
        XCTAssertEqual(terminal.encode(TerminalKeyEvent(key: .functional(.tab), modifiers: [.shift])), ascii("\u{1B}[27;2;9~"), "V103")
        XCTAssertEqual(terminal.encode(TerminalKeyEvent(key: .functional(.escape), modifiers: [.alt])), ascii("\u{1B}[27;3;27~"), "mok2 Alt+Esc")
        XCTAssertEqual(terminal.encode(TerminalKeyEvent(key: .functional(.backspace), modifiers: [.alt])), ascii("\u{1B}[27;3;127~"), "V106")
        XCTAssertEqual(terminal.encode(TerminalKeyEvent(key: .unicode(0x61), modifiers: [.ctrl, .shift], shiftedKey: "A")), ascii("\u{1B}[27;6;65~"), "V107")
        XCTAssertEqual(terminal.encode(TerminalKeyEvent(key: .unicode(0x61), modifiers: [.alt, .shift], shiftedKey: "A")), ascii("\u{1B}[27;4;65~"), "mok2 Alt+Shift+a")
        XCTAssertEqual(terminal.encode(TerminalKeyEvent(key: .unicode(0x61), modifiers: [.ctrl, .alt, .shift], shiftedKey: "A")), ascii("\u{1B}[27;8;65~"), "mok2 Ctrl+Alt+Shift+a")

        // Kitty flags take precedence over modifyOtherKeys when non-empty
        terminal.feed(text: "\u{1B}[>1u")
        XCTAssertEqual(terminal.encode(TerminalKeyEvent(key: .functional(.enter), modifiers: [.shift])), ascii("\u{1B}[13;2u"), "Kitty wins over mok2")
        terminal.feed(text: "\u{1B}[<u")

        // Reset via CSI > 4;0 m
        terminal.feed(text: "\u{1B}[>4;0m")
        XCTAssertEqual(terminal.withViewportLock { $0.modifyOtherKeys }, 0)
        XCTAssertEqual(terminal.encode(TerminalKeyEvent(key: .functional(.enter), modifiers: [.shift])), [0x0D], "mok0 reset")
    }

    // MARK: - 6. Control Key Table & Ctrl+Shift (V120-V152, V280-V281, D10, K2, K10)

    func testLegacyControlTableCtrlShiftAndUnmapped() {
        let terminal = makeTerminal()

        // All 26 lowercase and uppercase letters (V120-V131)
        for offset in UInt32(0)..<26 {
            let expected: [UInt8] = [UInt8(offset + 1)]
            XCTAssertEqual(
                terminal.encode(TerminalKeyEvent(key: .unicode(0x61 + offset), modifiers: [.ctrl])),
                expected,
                "Ctrl+lower \(offset)"
            )
            XCTAssertEqual(
                terminal.encode(TerminalKeyEvent(key: .unicode(0x41 + offset), modifiers: [.ctrl])),
                expected,
                "Ctrl+upper \(offset)"
            )
        }

        let symbolAndDigitCases: [(String, UInt32, [UInt8])] = [
            ("V132 Ctrl+Space", 0x20, [0x00]),
            ("V133 Ctrl+@", 0x40, [0x00]),
            ("V134 Ctrl+[", 0x5B, [0x1B]),
            ("V135 Ctrl+\\", 0x5C, [0x1C]),
            ("V136 Ctrl+]", 0x5D, [0x1D]),
            ("V137 Ctrl+^", 0x5E, [0x1E]),
            ("V138 Ctrl+_", 0x5F, [0x1F]),
            ("V139 Ctrl+/", 0x2F, [0x1F]),
            ("V140 Ctrl+?", 0x3F, [0x7F]),
            ("V141 Ctrl+~", 0x7E, [0x1E]),
            ("V142 Ctrl+2", 0x32, [0x00]),
            ("V143 Ctrl+3", 0x33, [0x1B]),
            ("V144 Ctrl+4", 0x34, [0x1C]),
            ("V145 Ctrl+5", 0x35, [0x1D]),
            ("V146 Ctrl+6", 0x36, [0x1E]),
            ("V147 Ctrl+7", 0x37, [0x1F]),
            ("V148 Ctrl+8", 0x38, [0x7F]),
            ("K10 Ctrl+0", 0x30, [0x30]),
            ("K10 Ctrl+1", 0x31, [0x31]),
            ("K10 Ctrl+9", 0x39, [0x39]),
            // ASCII keys outside the legacy Ctrl table retain their original byte.
            ("V280 Ctrl+-", 0x2D, [0x2D]),
            ("V281 Ctrl+;", 0x3B, [0x3B])
        ]
        for (label, cp, expected) in symbolAndDigitCases {
            XCTAssertEqual(terminal.encode(TerminalKeyEvent(key: .unicode(cp), modifiers: [.ctrl])), expected, label)
        }

        // Ctrl+Shift checks shiftedKey first (V149-V151, K2, D10) & Ctrl+Alt (V152)
        XCTAssertEqual(terminal.encode(TerminalKeyEvent(key: .unicode(0x61), modifiers: [.ctrl, .shift], shiftedKey: "A")), [0x01], "V149 K2")
        XCTAssertEqual(terminal.encode(TerminalKeyEvent(key: .unicode(0x2D), modifiers: [.ctrl, .shift], shiftedKey: "_")), [0x1F], "V150 D10")
        XCTAssertEqual(terminal.encode(TerminalKeyEvent(key: .unicode(0x2F), modifiers: [.ctrl, .shift], shiftedKey: "?")), [0x7F], "V151 D10")
        XCTAssertEqual(terminal.encode(TerminalKeyEvent(key: .unicode(0x63), modifiers: [.ctrl, .alt])), [0x1B, 0x03], "V152")
    }

    // MARK: - 7. Alt, Super, Hyper, Meta & Lock Modifiers in Legacy (V153-V161, D9, D11, K3, K6)

    func testLegacyAltSuperHyperMetaAndLockModifiers() {
        let terminal = makeTerminal()

        XCTAssertEqual(terminal.encode(TerminalKeyEvent(key: .unicode(0x61), modifiers: [.alt], text: "a")), [0x1B, 0x61], "V153")
        XCTAssertEqual(terminal.encode(TerminalKeyEvent(key: .unicode(0x61), modifiers: [.alt], text: nil)), [0x1B, 0x61], "V153 nil text")
        XCTAssertEqual(terminal.encode(TerminalKeyEvent(key: .unicode(0x61), modifiers: [.alt, .shift], text: nil, shiftedKey: "A")), [0x1B, 0x41], "V154")
        XCTAssertEqual(terminal.encode(TerminalKeyEvent(key: .unicode(0x31), modifiers: [.alt], text: "1")), [0x1B, 0x31], "V155")
        XCTAssertEqual(terminal.encode(TerminalKeyEvent(key: .unicode(0x00E9), modifiers: [.alt], text: "é")), [0x1B, 0xC3, 0xA9], "V156")

        // D11 / K3: Super, Hyper, Meta in legacy must return [] (never plain text, never CSI-u)
        XCTAssertEqual(terminal.encode(TerminalKeyEvent(key: .unicode(0x61), modifiers: [.super], text: "a")), [], "V157 text")
        XCTAssertEqual(terminal.encode(TerminalKeyEvent(key: .unicode(0x61), modifiers: [.super], text: nil)), [], "V157 nil")
        XCTAssertEqual(terminal.encode(TerminalKeyEvent(key: .unicode(0x61), modifiers: [.hyper], text: "a")), [], "V158 text")
        XCTAssertEqual(terminal.encode(TerminalKeyEvent(key: .unicode(0x61), modifiers: [.hyper], text: nil)), [], "V158 nil")
        XCTAssertEqual(terminal.encode(TerminalKeyEvent(key: .unicode(0x61), modifiers: [.meta], text: "a")), [], "V159 text")
        XCTAssertEqual(terminal.encode(TerminalKeyEvent(key: .unicode(0x61), modifiers: [.meta], text: nil)), [], "V159 nil")

        // K6: Legacy ignores CapsLock & NumLock bits
        XCTAssertEqual(terminal.encode(TerminalKeyEvent(key: .functional(.up), modifiers: [.capsLock])), [0x1B, 0x5B, 0x41], "V160 K6")
        XCTAssertEqual(terminal.encode(TerminalKeyEvent(key: .functional(.up), modifiers: [.shift, .numLock])), [0x1B, 0x5B, 0x31, 0x3B, 0x32, 0x41], "V161 K6")
        XCTAssertEqual(terminal.encode(TerminalKeyEvent(key: .functional(.delete), modifiers: [.capsLock])), [0x1B, 0x5B, 0x33, 0x7E], "K6 delete")
        XCTAssertEqual(terminal.encode(TerminalKeyEvent(key: .functional(.f5), modifiers: [.numLock])), [0x1B, 0x5B, 0x31, 0x35, 0x7E], "K6 f5")
    }

    // MARK: - 9.2 Legacy Keypad (applicationKeypad), Nav & Lock/Media (V216-V219, V223, V225, D8)

    func testLegacyKeypadNormalApplicationNavAndLockMedia() {
        let terminal = makeTerminal()

        let numericAndApp: [(TerminalFunctionalKey, [UInt8], [UInt8])] = [
            (.keypad0, [0x30], [0x1B, 0x4F, 0x70]),
            (.keypad1, [0x31], [0x1B, 0x4F, 0x71]),
            (.keypad2, [0x32], [0x1B, 0x4F, 0x72]),
            (.keypad3, [0x33], [0x1B, 0x4F, 0x73]),
            (.keypad4, [0x34], [0x1B, 0x4F, 0x74]),
            (.keypad5, [0x35], [0x1B, 0x4F, 0x75]),
            (.keypad6, [0x36], [0x1B, 0x4F, 0x76]),
            (.keypad7, [0x37], [0x1B, 0x4F, 0x77]),
            (.keypad8, [0x38], [0x1B, 0x4F, 0x78]),
            (.keypad9, [0x39], [0x1B, 0x4F, 0x79]),
            (.keypadEnter, [0x0D], [0x1B, 0x4F, 0x4D]),
            (.keypadDecimal, [0x2E], [0x1B, 0x4F, 0x6E]),
            (.keypadDivide, [0x2F], [0x1B, 0x4F, 0x6F]),
            (.keypadMultiply, [0x2A], [0x1B, 0x4F, 0x6A]),
            (.keypadSubtract, [0x2D], [0x1B, 0x4F, 0x6D]),
            (.keypadAdd, [0x2B], [0x1B, 0x4F, 0x6B]),
            (.keypadSeparator, [0x2C], [0x1B, 0x4F, 0x6C]),
            (.keypadEqual, [0x3D], [0x1B, 0x4F, 0x58])
        ]

        for (key, numericBytes, _) in numericAndApp {
            XCTAssertEqual(terminal.encode(TerminalKeyEvent(key: .functional(key))), numericBytes, "numeric \(key)")
        }

        // DECKPAM (ESC =) enables application keypad
        terminal.feed(text: "\u{1B}=")
        for (key, _, appBytes) in numericAndApp {
            XCTAssertEqual(terminal.encode(TerminalKeyEvent(key: .functional(key))), appBytes, "DECKPAM \(key)")
        }

        // DECKPNM (ESC >) restores numeric keypad
        terminal.feed(text: "\u{1B}>")
        XCTAssertEqual(terminal.encode(TerminalKeyEvent(key: .functional(.keypad5), text: "5")), [0x35], "V216 restored")
        XCTAssertEqual(terminal.encode(TerminalKeyEvent(key: .functional(.keypadEnter))), [0x0D], "V218 restored")

        // Keypad nav maps to standard nav in legacy
        let keypadNav: [(TerminalFunctionalKey, [UInt8])] = [
            (.keypadUp, [0x1B, 0x5B, 0x41]),
            (.keypadDown, [0x1B, 0x5B, 0x42]),
            (.keypadRight, [0x1B, 0x5B, 0x43]),
            (.keypadLeft, [0x1B, 0x5B, 0x44]),
            (.keypadHome, [0x1B, 0x5B, 0x48]),
            (.keypadEnd, [0x1B, 0x5B, 0x46]),
            (.keypadPageUp, [0x1B, 0x5B, 0x35, 0x7E]),
            (.keypadPageDown, [0x1B, 0x5B, 0x36, 0x7E]),
            (.keypadInsert, [0x1B, 0x5B, 0x32, 0x7E]),
            (.keypadDelete, [0x1B, 0x5B, 0x33, 0x7E])
        ]
        for (key, expected) in keypadNav {
            XCTAssertEqual(terminal.encode(TerminalKeyEvent(key: .functional(key))), expected, "nav \(key)")
        }
        terminal.feed(text: "\u{1B}[?1h")
        XCTAssertEqual(terminal.encode(TerminalKeyEvent(key: .functional(.keypadUp))), [0x1B, 0x4F, 0x41], "appCursor keypadUp")
        terminal.feed(text: "\u{1B}[?1l")

        // Lock & media keys emit [] in legacy (D8)
        let ignoredInLegacy: [TerminalFunctionalKey] = [
            .capsLock, .scrollLock, .numLock, .printScreen, .pause, .menu,
            .mediaPlay, .mediaPause, .mediaStop, .volumeDown, .volumeUp, .volumeMute
        ]
        for key in ignoredInLegacy {
            XCTAssertEqual(terminal.encode(TerminalKeyEvent(key: .functional(key))), [], "legacy ignored \(key)")
        }
    }

    // MARK: - 8, 11, 12. Legacy Repeat/Release, Composing, IME & No-Ops (V174-V178, V253-V255, V264-V269, K1, D13)

    func testLegacyRepeatReleaseComposingIMEAndNoOps() {
        let terminal = makeTerminal()

        // Legacy repeatPress == press (K1)
        XCTAssertEqual(terminal.encode(TerminalKeyEvent(key: .unicode(0x61), eventType: .repeatPress, text: "a")), [0x61], "V174")
        XCTAssertEqual(terminal.encode(TerminalKeyEvent(key: .unicode(0x63), modifiers: [.ctrl], eventType: .repeatPress)), [0x03], "K1 repeat Ctrl+c")
        XCTAssertEqual(terminal.encode(TerminalKeyEvent(key: .functional(.enter), eventType: .repeatPress)), [0x0D], "K1 repeat Enter")
        XCTAssertEqual(terminal.encode(TerminalKeyEvent(key: .functional(.tab), eventType: .repeatPress)), [0x09], "K1 repeat Tab")
        XCTAssertEqual(terminal.encode(TerminalKeyEvent(key: .functional(.backspace), eventType: .repeatPress)), [0x7F], "V175 K1")
        XCTAssertEqual(terminal.encode(TerminalKeyEvent(key: .functional(.escape), eventType: .repeatPress)), [0x1B], "K1 repeat Esc")
        XCTAssertEqual(terminal.encode(TerminalKeyEvent(key: .functional(.up), eventType: .repeatPress)), [0x1B, 0x5B, 0x41], "V176")

        // Legacy release == []
        XCTAssertEqual(terminal.encode(TerminalKeyEvent(key: .unicode(0x61), eventType: .release, text: "a")), [], "V177")
        XCTAssertEqual(terminal.encode(TerminalKeyEvent(key: .functional(.up), eventType: .release)), [], "V178")
        XCTAssertEqual(terminal.encode(TerminalKeyEvent(key: .functional(.enter), eventType: .release)), [], "legacy enter release")

        // Composing suppresses all keys in legacy (V253-V255, D13)
        XCTAssertEqual(terminal.encode(TerminalKeyEvent(key: .unicode(0x6E), text: "n", textKind: .composing)), [], "V253")
        XCTAssertEqual(terminal.encode(TerminalKeyEvent(key: .functional(.enter), textKind: .composing)), [], "V254")
        XCTAssertEqual(terminal.encode(TerminalKeyEvent(key: .functional(.backspace), textKind: .composing)), [], "V255")
        XCTAssertEqual(terminal.encode(TerminalKeyEvent(key: .functional(.leftShift), modifiers: [.shift], textKind: .composing)), [], "legacy composing shift")

        // IME committed & preedit edit in legacy (V264, V266)
        XCTAssertEqual(terminal.encode(TerminalKeyEvent(key: .functional(.enter), text: "中文", textKind: .imeCommitted)), [0xE4, 0xB8, 0xAD, 0xE6, 0x96, 0x87], "V264")
        XCTAssertEqual(terminal.encode(TerminalKeyEvent(key: .none, text: "你好", textKind: .imeCommitted)), [0xE4, 0xBD, 0xA0, 0xE5, 0xA5, 0xBD], "imeCommitted .none")
        XCTAssertEqual(terminal.encode(TerminalKeyEvent(key: .none, eventType: .release, text: "你好", textKind: .imeCommitted)), [], "imeCommitted release")
        XCTAssertEqual(terminal.encode(TerminalKeyEvent(key: .none, text: "", textKind: .imeCommitted)), [], "imeCommitted empty")
        XCTAssertEqual(terminal.encode(TerminalKeyEvent(key: .none, text: nil, textKind: .imeCommitted)), [], "imeCommitted nil")
        XCTAssertEqual(terminal.encode(TerminalKeyEvent(key: .functional(.backspace), text: "ni", textKind: .normal)), [], "V266")

        // No-ops & pure modifiers in legacy (V204, V268-V269)
        XCTAssertEqual(terminal.encode(TerminalKeyEvent(key: .none, text: nil)), [], "V268")
        XCTAssertEqual(terminal.encode(TerminalKeyEvent(key: .none, text: "")), [], "V269")
        XCTAssertEqual(terminal.encode(TerminalKeyEvent(key: .functional(.leftShift), modifiers: [.shift])), [], "V204")
    }

    // MARK: - Dynamic Mode Switching Integration

    func testDynamicModeSwitchingOnSingleTerminal() {
        let terminal = makeTerminal()

        // 1. Normal legacy
        XCTAssertEqual(terminal.encode(TerminalKeyEvent(key: .functional(.up))), [0x1B, 0x5B, 0x41])
        XCTAssertEqual(terminal.encode(TerminalKeyEvent(key: .functional(.keypad5))), [0x35])
        XCTAssertEqual(terminal.encode(TerminalKeyEvent(key: .functional(.enter), modifiers: [.shift])), [0x0D])

        // 2. Enable DECCKM + DECKPAM + modifyOtherKeys=2
        terminal.feed(text: "\u{1B}[?1h\u{1B}=\u{1B}[>4;2m")
        XCTAssertEqual(terminal.encode(TerminalKeyEvent(key: .functional(.up))), [0x1B, 0x4F, 0x41])
        XCTAssertEqual(terminal.encode(TerminalKeyEvent(key: .functional(.keypad5))), [0x1B, 0x4F, 0x75])
        XCTAssertEqual(terminal.encode(TerminalKeyEvent(key: .functional(.enter), modifiers: [.shift])), ascii("\u{1B}[27;2;13~"))

        // 3. Push Kitty disambiguate (overrides SS3, DECKPAM & modifyOtherKeys)
        terminal.feed(text: "\u{1B}[>1u")
        XCTAssertEqual(terminal.encode(TerminalKeyEvent(key: .functional(.up))), [0x1B, 0x5B, 0x41])
        XCTAssertEqual(terminal.encode(TerminalKeyEvent(key: .functional(.keypad5))), ascii("\u{1B}[57404u"))
        XCTAssertEqual(terminal.encode(TerminalKeyEvent(key: .functional(.enter), modifiers: [.shift])), ascii("\u{1B}[13;2u"))

        // 4. Pop Kitty & reset all modes back to legacy defaults
        terminal.feed(text: "\u{1B}[<u\u{1B}[?1l\u{1B}>\u{1B}[>4;0m")
        XCTAssertEqual(terminal.encode(TerminalKeyEvent(key: .functional(.up))), [0x1B, 0x5B, 0x41])
        XCTAssertEqual(terminal.encode(TerminalKeyEvent(key: .functional(.keypad5))), [0x35])
        XCTAssertEqual(terminal.encode(TerminalKeyEvent(key: .functional(.enter), modifiers: [.shift])), [0x0D])
    }
}
