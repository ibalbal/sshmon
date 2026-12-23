import XCTest
@testable import SwiftTerm

final class TerminalKeyEncodingKittyTests: XCTestCase {
    private func makeTerminal(kittyFlags flags: KittyKeyboardFlags = []) -> TerminalStateGuard {
        let terminal = TerminalStateGuard()
        if !flags.isEmpty {
            terminal.feed(text: "\u{1B}[>\(flags.rawValue)u")
        }
        return terminal
    }

    private func ascii(_ literal: StaticString) -> [UInt8] {
        Array(literal.description.utf8)
    }

    // MARK: - 1. Disambiguate & ReportAllKeys: Arrows, F-keys, Esc/Enter/Tab/BS (V22-V23, V38-V39, V60-V64, V77-V80, V108-V119)

    func testKittyDisambiguateAndReportAllKeysSpecials() {
        let disambig = makeTerminal(kittyFlags: [.disambiguate])
        disambig.feed(text: "\u{1B}[?1h")
        XCTAssertEqual(disambig.encode(TerminalKeyEvent(key: .functional(.up))), [0x1B, 0x5B, 0x41], "V22")
        XCTAssertEqual(disambig.encode(TerminalKeyEvent(key: .functional(.home))), [0x1B, 0x5B, 0x48], "V38")
        XCTAssertEqual(disambig.encode(TerminalKeyEvent(key: .functional(.end))), [0x1B, 0x5B, 0x46], "V39")

        // reportEvents alone keeps SS3 on unmodified press when applicationCursor is on (V23)
        let eventsOnly = makeTerminal(kittyFlags: [.reportEvents])
        eventsOnly.feed(text: "\u{1B}[?1h")
        XCTAssertEqual(eventsOnly.encode(TerminalKeyEvent(key: .functional(.left))), [0x1B, 0x4F, 0x44], "V23")

        // F1-F4 & F13-F35 under disambiguate (V60-V64, V77-V80)
        XCTAssertEqual(disambig.encode(TerminalKeyEvent(key: .functional(.f1))), [0x1B, 0x5B, 0x50], "V60")
        XCTAssertEqual(disambig.encode(TerminalKeyEvent(key: .functional(.f2))), [0x1B, 0x5B, 0x51], "V61")
        XCTAssertEqual(disambig.encode(TerminalKeyEvent(key: .functional(.f3))), [0x1B, 0x5B, 0x31, 0x33, 0x7E], "V62")
        XCTAssertEqual(disambig.encode(TerminalKeyEvent(key: .functional(.f4))), [0x1B, 0x5B, 0x53], "V63")
        XCTAssertEqual(disambig.encode(TerminalKeyEvent(key: .functional(.f3), modifiers: [.shift])), ascii("\u{1B}[13;2~"), "V64")
        XCTAssertEqual(disambig.encode(TerminalKeyEvent(key: .functional(.f13))), ascii("\u{1B}[57376u"), "V77")
        XCTAssertEqual(disambig.encode(TerminalKeyEvent(key: .functional(.f13), modifiers: [.shift])), ascii("\u{1B}[57376;2u"), "V78")
        XCTAssertEqual(disambig.encode(TerminalKeyEvent(key: .functional(.f20))), ascii("\u{1B}[57383u"), "V79")

        // Esc, Enter, Tab, Backspace under disambiguate (V108-V116)
        XCTAssertEqual(disambig.encode(TerminalKeyEvent(key: .functional(.escape))), ascii("\u{1B}[27u"), "V108")
        XCTAssertEqual(disambig.encode(TerminalKeyEvent(key: .functional(.enter))), [0x0D], "V109")
        XCTAssertEqual(disambig.encode(TerminalKeyEvent(key: .functional(.enter), modifiers: [.shift])), ascii("\u{1B}[13;2u"), "V110")
        XCTAssertEqual(disambig.encode(TerminalKeyEvent(key: .functional(.tab))), [0x09], "V111")
        XCTAssertEqual(disambig.encode(TerminalKeyEvent(key: .functional(.tab), modifiers: [.shift])), ascii("\u{1B}[9;2u"), "V112")
        XCTAssertEqual(disambig.encode(TerminalKeyEvent(key: .functional(.backspace))), [0x7F], "V113")
        XCTAssertEqual(disambig.encode(TerminalKeyEvent(key: .functional(.backspace), backspaceSendsControlH: true)), [0x08], "V114")
        XCTAssertEqual(disambig.encode(TerminalKeyEvent(key: .functional(.backspace), modifiers: [.ctrl])), ascii("\u{1B}[127;5u"), "V115")
        XCTAssertEqual(disambig.encode(TerminalKeyEvent(key: .functional(.backspace), modifiers: [.alt])), ascii("\u{1B}[127;3u"), "V116")

        // Under reportAllKeys, unmodified Enter/Tab/BS & F35 all use CSI-u (V80, V117-V119)
        let allKeys = makeTerminal(kittyFlags: [.reportAllKeys])
        XCTAssertEqual(allKeys.encode(TerminalKeyEvent(key: .functional(.f35))), ascii("\u{1B}[57398u"), "V80")
        XCTAssertEqual(allKeys.encode(TerminalKeyEvent(key: .functional(.enter))), ascii("\u{1B}[13u"), "V117")
        XCTAssertEqual(allKeys.encode(TerminalKeyEvent(key: .functional(.tab))), ascii("\u{1B}[9u"), "V118")
        XCTAssertEqual(allKeys.encode(TerminalKeyEvent(key: .functional(.backspace), backspaceSendsControlH: true)), ascii("\u{1B}[127u"), "V119")
    }

    // MARK: - 2. Kitty Modifiers: Alt, Ctrl, Super, Hyper, Meta & Lock Bits (V162-V173, K4)

    func testKittyModifiersSuperHyperMetaAndLocks() {
        let disambig = makeTerminal(kittyFlags: [.disambiguate])
        XCTAssertEqual(disambig.encode(TerminalKeyEvent(key: .unicode(0x61), modifiers: [.alt], text: "a")), ascii("\u{1B}[97;3u"), "V162")
        XCTAssertEqual(disambig.encode(TerminalKeyEvent(key: .unicode(0x61), modifiers: [.ctrl], text: "a")), ascii("\u{1B}[97;5u"), "V163")
        XCTAssertEqual(disambig.encode(TerminalKeyEvent(key: .unicode(0x61), modifiers: [.ctrl, .shift])), ascii("\u{1B}[97;6u"), "V164")
        XCTAssertEqual(disambig.encode(TerminalKeyEvent(key: .unicode(0x61), modifiers: [.ctrl, .alt])), ascii("\u{1B}[97;7u"), "V165")

        // K4: Super, Hyper, Meta on text fast-path MUST emit CSI-u under disambiguate
        XCTAssertEqual(disambig.encode(TerminalKeyEvent(key: .unicode(0x61), modifiers: [.super], text: "a")), ascii("\u{1B}[97;9u"), "V166 K4")
        XCTAssertEqual(disambig.encode(TerminalKeyEvent(key: .unicode(0x61), modifiers: [.hyper], text: "a")), ascii("\u{1B}[97;17u"), "V167 K4")
        XCTAssertEqual(disambig.encode(TerminalKeyEvent(key: .unicode(0x61), modifiers: [.meta], text: "a")), ascii("\u{1B}[97;33u"), "V168 K4")
        XCTAssertEqual(disambig.encode(TerminalKeyEvent(key: .unicode(0x61), modifiers: [.shift, .alt, .ctrl, .super])), ascii("\u{1B}[97;16u"), "V169")

        // Lock bits under disambiguate vs reportAllKeys (V170-V173)
        XCTAssertEqual(disambig.encode(TerminalKeyEvent(key: .unicode(0x61), modifiers: [.capsLock], text: "A")), [0x41], "V170")
        XCTAssertEqual(disambig.encode(TerminalKeyEvent(key: .functional(.up), modifiers: [.capsLock])), ascii("\u{1B}[1;65A"), "V172")

        let allKeys = makeTerminal(kittyFlags: [.reportAllKeys])
        XCTAssertEqual(allKeys.encode(TerminalKeyEvent(key: .unicode(0x61), modifiers: [.capsLock], text: "A")), ascii("\u{1B}[97;65u"), "V171")
        XCTAssertEqual(
            allKeys.encode(TerminalKeyEvent(key: .unicode(0x61), modifiers: [.shift, .alt, .ctrl, .capsLock, .numLock])),
            ascii("\u{1B}[97;200u"),
            "V173"
        )
    }

    // MARK: - 3. Event Types: Press, Repeat, Release (V65-V66, V179-V203, K1, K12)

    func testKittyEventTypesPressRepeatRelease() {
        // Without reportEvents: no :2 suffix and release is suppressed (V179-V183)
        let disambig = makeTerminal(kittyFlags: [.disambiguate])
        XCTAssertEqual(disambig.encode(TerminalKeyEvent(key: .functional(.up), eventType: .repeatPress)), [0x1B, 0x5B, 0x41], "V179")
        XCTAssertEqual(disambig.encode(TerminalKeyEvent(key: .functional(.enter), eventType: .repeatPress)), [0x0D], "V180 K1")
        XCTAssertEqual(disambig.encode(TerminalKeyEvent(key: .functional(.up), eventType: .release)), [], "V181")

        let allKeys = makeTerminal(kittyFlags: [.reportAllKeys])
        XCTAssertEqual(allKeys.encode(TerminalKeyEvent(key: .unicode(0x61), eventType: .repeatPress, text: "a")), ascii("\u{1B}[97u"), "V182")
        XCTAssertEqual(allKeys.encode(TerminalKeyEvent(key: .unicode(0x61), eventType: .release, text: "a")), [], "V183")

        // Even without disambiguation, Ctrl+Shift is outside the legacy modifier combinations.
        let shortcut = TerminalKeyEvent(key: .unicode(0x63), modifiers: [.ctrl, .shift])
        XCTAssertEqual(disambig.encode(shortcut), ascii("\u{1B}[99;6u"))

        // reportEvents alone (V184-V186, V195-V196)
        let eventsOnly = makeTerminal(kittyFlags: [.reportEvents])
        XCTAssertEqual(eventsOnly.encode(shortcut), ascii("\u{1B}[99;6u"))
        XCTAssertEqual(eventsOnly.encode(TerminalKeyEvent(key: .unicode(0x63), modifiers: [.ctrl])), [0x03])
        XCTAssertEqual(eventsOnly.encode(TerminalKeyEvent(key: .unicode(0x63), modifiers: [.ctrl, .shift], eventType: .release)), ascii("\u{1B}[99;6:3u"))
        XCTAssertEqual(eventsOnly.encode(TerminalKeyEvent(key: .unicode(0x61), eventType: .repeatPress, text: "a")), [0x61], "V184")
        XCTAssertEqual(eventsOnly.encode(TerminalKeyEvent(key: .unicode(0x61), eventType: .release, text: "a")), [], "V185")
        XCTAssertEqual(eventsOnly.encode(TerminalKeyEvent(key: .functional(.enter), eventType: .repeatPress)), [0x0D], "V186 K1")
        XCTAssertEqual(eventsOnly.encode(TerminalKeyEvent(key: .functional(.delete), eventType: .repeatPress)), ascii("\u{1B}[3;1:2~"), "V195")
        XCTAssertEqual(eventsOnly.encode(TerminalKeyEvent(key: .functional(.delete), eventType: .release)), ascii("\u{1B}[3;1:3~"), "V196")

        // disambiguate + reportEvents (V65-V66, V187-V194, V197-V198, K1, K12)
        let disambigEvents = makeTerminal(kittyFlags: [.disambiguate, .reportEvents])
        XCTAssertEqual(disambigEvents.encode(TerminalKeyEvent(key: .functional(.enter), eventType: .repeatPress)), [0x0D], "V187 K1")
        XCTAssertEqual(disambigEvents.encode(TerminalKeyEvent(key: .functional(.tab), eventType: .repeatPress)), [0x09], "K1 tab repeat")
        XCTAssertEqual(disambigEvents.encode(TerminalKeyEvent(key: .functional(.backspace), eventType: .repeatPress)), [0x7F], "K1 bs repeat")
        XCTAssertEqual(disambigEvents.encode(TerminalKeyEvent(key: .functional(.enter), eventType: .release)), [], "V188")
        XCTAssertEqual(disambigEvents.encode(TerminalKeyEvent(key: .functional(.tab), eventType: .release)), [], "V189")
        XCTAssertEqual(disambigEvents.encode(TerminalKeyEvent(key: .functional(.backspace), eventType: .release)), [], "V190")
        XCTAssertEqual(disambigEvents.encode(TerminalKeyEvent(key: .functional(.enter), modifiers: [.shift], eventType: .repeatPress)), ascii("\u{1B}[13;2:2u"), "V191")
        XCTAssertEqual(disambigEvents.encode(TerminalKeyEvent(key: .functional(.enter), modifiers: [.shift], eventType: .release)), [], "V192 K12")
        XCTAssertEqual(disambigEvents.encode(TerminalKeyEvent(key: .functional(.tab), modifiers: [.shift], eventType: .release)), [], "K12 Shift+Tab release")
        XCTAssertEqual(disambigEvents.encode(TerminalKeyEvent(key: .functional(.backspace), modifiers: [.ctrl], eventType: .release)), [], "K12 Ctrl+BS release")
        XCTAssertEqual(disambigEvents.encode(TerminalKeyEvent(key: .functional(.up), eventType: .repeatPress)), ascii("\u{1B}[1;1:2A"), "V193")
        XCTAssertEqual(disambigEvents.encode(TerminalKeyEvent(key: .functional(.up), eventType: .release)), ascii("\u{1B}[1;1:3A"), "V194")
        XCTAssertEqual(disambigEvents.encode(TerminalKeyEvent(key: .functional(.f3), eventType: .repeatPress)), ascii("\u{1B}[13;1:2~"), "V65")
        XCTAssertEqual(disambigEvents.encode(TerminalKeyEvent(key: .functional(.f1), eventType: .release)), ascii("\u{1B}[1;1:3P"), "V66")
        XCTAssertEqual(disambigEvents.encode(TerminalKeyEvent(key: .functional(.escape), eventType: .release)), ascii("\u{1B}[27;1:3u"), "V197")
        XCTAssertEqual(disambigEvents.encode(TerminalKeyEvent(key: .unicode(0x61), modifiers: [.ctrl], eventType: .release)), ascii("\u{1B}[97;5:3u"), "V198")

        // reportAllKeys + reportEvents (V199-V203)
        let allEvents = makeTerminal(kittyFlags: [.reportAllKeys, .reportEvents])
        XCTAssertEqual(allEvents.encode(TerminalKeyEvent(key: .unicode(0x61), eventType: .repeatPress, text: "a")), ascii("\u{1B}[97;1:2u"), "V199")
        XCTAssertEqual(allEvents.encode(TerminalKeyEvent(key: .unicode(0x61), eventType: .release, text: "a")), ascii("\u{1B}[97;1:3u"), "V200")
        XCTAssertEqual(allEvents.encode(TerminalKeyEvent(key: .functional(.enter), eventType: .release)), ascii("\u{1B}[13;1:3u"), "V201")
        XCTAssertEqual(allEvents.encode(TerminalKeyEvent(key: .functional(.tab), eventType: .release)), ascii("\u{1B}[9;1:3u"), "V202")
        XCTAssertEqual(allEvents.encode(TerminalKeyEvent(key: .functional(.backspace), eventType: .release)), ascii("\u{1B}[127;1:3u"), "V203")
    }

    // MARK: - 4. ReportAlternates & D12/K11 (V227-V233)

    func testKittyReportAlternatesAndD12() {
        let disambigAlt = makeTerminal(kittyFlags: [.disambiguate, .reportAlternates])
        XCTAssertEqual(
            disambigAlt.encode(TerminalKeyEvent(key: .unicode(0x61), modifiers: [.ctrl, .shift], shiftedKey: "A")),
            ascii("\u{1B}[97:65;6u"),
            "V227"
        )
        XCTAssertEqual(
            disambigAlt.encode(TerminalKeyEvent(key: .unicode(0x61), modifiers: [.ctrl], shiftedKey: "A")),
            ascii("\u{1B}[97;5u"),
            "V228 shifted omitted without .shift"
        )
        XCTAssertEqual(
            disambigAlt.encode(TerminalKeyEvent(key: .unicode(1089), modifiers: [.ctrl], baseLayoutKey: "c")),
            ascii("\u{1B}[1089::99;5u"),
            "V229"
        )
        XCTAssertEqual(
            disambigAlt.encode(TerminalKeyEvent(key: .unicode(1089), modifiers: [.ctrl, .shift], shiftedKey: UnicodeScalar(1057), baseLayoutKey: "c")),
            ascii("\u{1B}[1089:1057:99;6u"),
            "V230"
        )
        XCTAssertEqual(
            disambigAlt.encode(TerminalKeyEvent(key: .unicode(0x61), modifiers: [.shift], text: "A", shiftedKey: "A")),
            [0x41],
            "V233 alternate keys do not force Shift+A into CSI u"
        )
        XCTAssertEqual(
            disambigAlt.encode(TerminalKeyEvent(key: .unicode(1089), text: "с", baseLayoutKey: "c")),
            Array("с".utf8),
            "base layout metadata preserves plain text"
        )
        XCTAssertEqual(
            disambigAlt.encode(TerminalKeyEvent(key: .unicode(0x61), modifiers: [], text: "a", shiftedKey: "A")),
            [0x61],
            "unshifted event with shiftedKey metadata stays plain text under disambiguate+reportAlternates"
        )

        let allAlt = makeTerminal(kittyFlags: [.reportAllKeys, .reportAlternates])
        XCTAssertEqual(
            allAlt.encode(TerminalKeyEvent(key: .unicode(0x61), modifiers: [.shift], text: "A", shiftedKey: "A")),
            ascii("\u{1B}[97:65;2u"),
            "V231"
        )
        XCTAssertEqual(
            allAlt.encode(TerminalKeyEvent(key: .unicode(1089), text: "с", baseLayoutKey: "c")),
            ascii("\u{1B}[1089::99u"),
            "V232"
        )

        // D12 / K11: reportAlternates alone does NOT force CSI-u on shifted/alternate text keys
        let altOnly = makeTerminal(kittyFlags: [.reportAlternates])
        XCTAssertEqual(
            altOnly.encode(TerminalKeyEvent(key: .unicode(0x61), modifiers: [.shift], text: "A", shiftedKey: "A")),
            [0x41],
            "D12 reportAlternates alone press"
        )
        XCTAssertEqual(
            altOnly.encode(TerminalKeyEvent(key: .unicode(0x61), modifiers: [.shift], eventType: .repeatPress, text: "A", shiftedKey: "A")),
            [0x41],
            "D12 K11 reportAlternates alone repeat"
        )
        XCTAssertEqual(
            altOnly.encode(TerminalKeyEvent(key: .unicode(1089), text: "с", baseLayoutKey: "c")),
            [0xD1, 0x81],
            "D12 reportAlternates alone baseLayoutKey"
        )
    }

    // MARK: - 5. ReportText & Full 5-Flag Combination (V234-V246)

    func testKittyReportTextAndAllFiveFlags() {
        // reportText alone without reportAllKeys stays plain text (V234)
        let textOnly = makeTerminal(kittyFlags: [.reportText])
        XCTAssertEqual(textOnly.encode(TerminalKeyEvent(key: .unicode(0x61), text: "a")), [0x61], "V234")

        // reportAllKeys + reportText (V235-V242, V245)
        let allText = makeTerminal(kittyFlags: [.reportAllKeys, .reportText])
        XCTAssertEqual(allText.encode(TerminalKeyEvent(key: .unicode(0x61), text: "a")), ascii("\u{1B}[97;;97u"), "V235")
        XCTAssertEqual(allText.encode(TerminalKeyEvent(key: .unicode(0x61), modifiers: [.shift], text: "A")), ascii("\u{1B}[97;2;65u"), "V236")
        XCTAssertEqual(allText.encode(TerminalKeyEvent(key: .unicode(0x61), modifiers: [.ctrl], text: "a")), ascii("\u{1B}[97;5u"), "V237")
        XCTAssertEqual(allText.encode(TerminalKeyEvent(key: .unicode(0x61), modifiers: [.alt], text: "a")), ascii("\u{1B}[97;3u"), "V238")
        XCTAssertEqual(allText.encode(TerminalKeyEvent(key: .unicode(0x61), modifiers: [.super], text: "a")), ascii("\u{1B}[97;9u"), "V239")
        XCTAssertEqual(allText.encode(TerminalKeyEvent(key: .unicode(0x61), modifiers: [.hyper], text: "a")), ascii("\u{1B}[97;17u"), "V240")
        XCTAssertEqual(allText.encode(TerminalKeyEvent(key: .unicode(0x61), modifiers: [.meta], text: "a")), ascii("\u{1B}[97;33u"), "V241")
        XCTAssertEqual(allText.encode(TerminalKeyEvent(key: .unicode(0x61), modifiers: [.capsLock], text: "A")), ascii("\u{1B}[97;65;65u"), "V242")
        XCTAssertEqual(allText.encode(TerminalKeyEvent(key: .functional(.enter), text: "\r")), ascii("\u{1B}[13u"), "V245")

        // reportAllKeys + reportEvents + reportText (V243-V244)
        let allEventsText = makeTerminal(kittyFlags: [.reportAllKeys, .reportEvents, .reportText])
        XCTAssertEqual(allEventsText.encode(TerminalKeyEvent(key: .unicode(0x61), eventType: .repeatPress, text: "a")), ascii("\u{1B}[97;1:2;97u"), "V243")
        XCTAssertEqual(allEventsText.encode(TerminalKeyEvent(key: .unicode(0x61), eventType: .release, text: "a")), ascii("\u{1B}[97;1:3u"), "V244")

        // All 5 flags (31) integration (V246)
        let full = makeTerminal(kittyFlags: [.disambiguate, .reportEvents, .reportAlternates, .reportAllKeys, .reportText])
        XCTAssertEqual(
            full.encode(TerminalKeyEvent(
                key: .unicode(1089),
                modifiers: [.shift],
                eventType: .repeatPress,
                text: "С",
                shiftedKey: UnicodeScalar(1057),
                baseLayoutKey: "c"
            )),
            ascii("\u{1B}[1089:1057:99;2:2;1057u"),
            "V246"
        )
    }

    // MARK: - 6. Pure Modifiers, Lock, Media & Keypad Kitty Codepoints (V205-V215, V220-V222, V224, V226)

    func testKittyPureModifiersLockMediaAndKeypadCodes() {
        let disambig = makeTerminal(kittyFlags: [.disambiguate])
        XCTAssertEqual(disambig.encode(TerminalKeyEvent(key: .functional(.leftShift), modifiers: [.shift])), [], "V205")

        let noAllKeys = makeTerminal(kittyFlags: [.disambiguate, .reportEvents, .reportAlternates])
        XCTAssertEqual(noAllKeys.encode(TerminalKeyEvent(key: .functional(.leftControl), modifiers: [.ctrl])), [], "V206")

        let allKeys = makeTerminal(kittyFlags: [.reportAllKeys])
        XCTAssertEqual(allKeys.encode(TerminalKeyEvent(key: .functional(.leftShift), modifiers: [.shift])), ascii("\u{1B}[57441;2u"), "V207")
        XCTAssertEqual(allKeys.encode(TerminalKeyEvent(key: .functional(.leftShift))), ascii("\u{1B}[57441u"), "V208")
        XCTAssertEqual(allKeys.encode(TerminalKeyEvent(key: .functional(.leftControl), modifiers: [.ctrl])), ascii("\u{1B}[57442;5u"), "V209")
        XCTAssertEqual(allKeys.encode(TerminalKeyEvent(key: .functional(.leftAlt), modifiers: [.alt])), ascii("\u{1B}[57443;3u"), "V210")
        XCTAssertEqual(allKeys.encode(TerminalKeyEvent(key: .functional(.leftSuper), modifiers: [.super])), ascii("\u{1B}[57444;9u"), "V211")
        XCTAssertEqual(allKeys.encode(TerminalKeyEvent(key: .functional(.rightShift), modifiers: [.shift])), ascii("\u{1B}[57447;2u"), "V212")
        XCTAssertEqual(allKeys.encode(TerminalKeyEvent(key: .functional(.isoLevel5Shift))), ascii("\u{1B}[57454u"), "V213")
        XCTAssertEqual(allKeys.encode(TerminalKeyEvent(key: .functional(.leftShift), eventType: .release)), [], "V214")
        XCTAssertEqual(allKeys.encode(TerminalKeyEvent(key: .functional(.capsLock), modifiers: [.capsLock])), ascii("\u{1B}[57358;65u"), "V224")
        XCTAssertEqual(allKeys.encode(TerminalKeyEvent(key: .functional(.scrollLock))), ascii("\u{1B}[57359u"), "scrollLock")
        XCTAssertEqual(allKeys.encode(TerminalKeyEvent(key: .functional(.numLock))), ascii("\u{1B}[57360u"), "numLock")
        XCTAssertEqual(allKeys.encode(TerminalKeyEvent(key: .functional(.menu))), ascii("\u{1B}[57363u"), "menu")
        XCTAssertEqual(allKeys.encode(TerminalKeyEvent(key: .functional(.mediaPlay))), ascii("\u{1B}[57428u"), "V226")
        XCTAssertEqual(allKeys.encode(TerminalKeyEvent(key: .functional(.volumeUp))), ascii("\u{1B}[57439u"), "volumeUp")

        let allEvents = makeTerminal(kittyFlags: [.reportAllKeys, .reportEvents])
        XCTAssertEqual(allEvents.encode(TerminalKeyEvent(key: .functional(.leftShift), eventType: .release)), ascii("\u{1B}[57441;1:3u"), "V215")

        // Keypad in Kitty mode (V220-V222)
        XCTAssertEqual(disambig.encode(TerminalKeyEvent(key: .functional(.keypad5), text: "5")), ascii("\u{1B}[57404u"), "V220")
        XCTAssertEqual(disambig.encode(TerminalKeyEvent(key: .functional(.keypadBegin))), ascii("\u{1B}[57427u"), "keypadBegin")
        let allText = makeTerminal(kittyFlags: [.reportAllKeys, .reportText])
        XCTAssertEqual(allText.encode(TerminalKeyEvent(key: .functional(.keypad5), modifiers: [.numLock], text: "5")), ascii("\u{1B}[57404;129;53u"), "V221")
        XCTAssertEqual(allText.encode(TerminalKeyEvent(key: .functional(.keypadEnter), text: "\r")), ascii("\u{1B}[57414u"), "V222")
    }

    // MARK: - 7. Composing, IME Committed & Empty/No-Op Guards (V256-V263, V265, V267, V270-V273, D13, K8, K9)

    func testKittyComposingIMECommittedAndEmptyGuards() {
        let allEventsText = makeTerminal(kittyFlags: [.reportAllKeys, .reportEvents, .reportText])
        let allText = makeTerminal(kittyFlags: [.reportAllKeys, .reportText])
        let disambig = makeTerminal(kittyFlags: [.disambiguate])
        let flags11 = makeTerminal(kittyFlags: [.disambiguate, .reportEvents, .reportAllKeys])

        // D13: composing suppresses non-modifiers, reports pure modifiers only under reportAllKeys
        XCTAssertEqual(allEventsText.encode(TerminalKeyEvent(key: .functional(.up), textKind: .composing)), [], "V256")
        XCTAssertEqual(allText.encode(TerminalKeyEvent(key: .unicode(0x61), text: "a", textKind: .composing)), [], "V257")
        XCTAssertEqual(disambig.encode(TerminalKeyEvent(key: .functional(.leftShift), modifiers: [.shift], textKind: .composing)), [], "V258")
        XCTAssertEqual(allText.encode(TerminalKeyEvent(key: .functional(.leftShift), modifiers: [.shift], textKind: .composing)), ascii("\u{1B}[57441;2u"), "V259 D13")

        // IME committed without reportText emits raw UTF-8, NEVER CSI 0 u (V260-V261)
        XCTAssertEqual(flags11.encode(TerminalKeyEvent(key: .none, text: "！", textKind: .imeCommitted)), [0xEF, 0xBC, 0x81], "V260")
        XCTAssertEqual(flags11.encode(TerminalKeyEvent(key: .none, text: "……", textKind: .imeCommitted)), [0xE2, 0x80, 0xA6, 0xE2, 0x80, 0xA6], "V261")

        // IME committed .none with reportAllKeys + reportText emits CSI 0;;<scalars>u (V262-V263)
        XCTAssertEqual(allText.encode(TerminalKeyEvent(key: .none, text: "你好", textKind: .imeCommitted)), ascii("\u{1B}[0;;20320:22909u"), "V262")
        XCTAssertEqual(allText.encode(TerminalKeyEvent(key: .none, text: "👩‍💻", textKind: .imeCommitted)), ascii("\u{1B}[0;;128105:8205:128187u"), "V263")

        // IME committed .enter emits UTF-8 text (V265); preedit .backspace with text returns [] (V267)
        XCTAssertEqual(allText.encode(TerminalKeyEvent(key: .functional(.enter), text: "中文", textKind: .imeCommitted)), [0xE4, 0xB8, 0xAD, 0xE6, 0x96, 0x87], "V265")
        XCTAssertEqual(allText.encode(TerminalKeyEvent(key: .functional(.backspace), text: "ni", textKind: .normal)), [], "V267")

        // K8: .none with nil or empty text MUST return [] (never CSI 0 u)
        XCTAssertEqual(disambig.encode(TerminalKeyEvent(key: .none, text: nil)), [], "V270 K8")
        XCTAssertEqual(allText.encode(TerminalKeyEvent(key: .none, text: "")), [], "V271 K8")
        XCTAssertEqual(allText.encode(TerminalKeyEvent(key: .none, text: nil, textKind: .imeCommitted)), [], "K8 imeCommitted nil")
        XCTAssertEqual(allText.encode(TerminalKeyEvent(key: .none, text: "", textKind: .imeCommitted)), [], "K8 imeCommitted empty")

        // K9: .release must NEVER emit committed text
        XCTAssertEqual(allEventsText.encode(TerminalKeyEvent(key: .none, eventType: .release, text: "你好", textKind: .imeCommitted)), [], "V272")
        XCTAssertEqual(allEventsText.encode(TerminalKeyEvent(key: .functional(.enter), eventType: .release, text: "中文", textKind: .imeCommitted)), [], "V273 K9 imeCommitted")
        XCTAssertEqual(allEventsText.encode(TerminalKeyEvent(key: .functional(.enter), eventType: .release, text: "中文", textKind: .normal)), [], "V273 K9 normal")
    }

    // MARK: - 8. Kitty Stack Push/Pop/Set & Normal/Alt Screen Isolation (V247-V252)

    func testKittyStackOperationsAndAltScreenIsolation() {
        let terminal = makeTerminal()

        // Push 1 (V247) -> Push 31 (V248) -> Pop 1 (V249) -> Pop default (V250)
        terminal.feed(text: "\u{1B}[>1u")
        XCTAssertEqual(terminal.encode(TerminalKeyEvent(key: .functional(.escape))), ascii("\u{1B}[27u"), "V247")

        terminal.feed(text: "\u{1B}[>31u")
        XCTAssertEqual(terminal.encode(TerminalKeyEvent(key: .unicode(0x61), text: "a")), ascii("\u{1B}[97;;97u"), "V248")

        terminal.feed(text: "\u{1B}[<1u")
        XCTAssertEqual(terminal.encode(TerminalKeyEvent(key: .unicode(0x61), text: "a")), [0x61], "V249a")
        XCTAssertEqual(terminal.encode(TerminalKeyEvent(key: .functional(.escape))), ascii("\u{1B}[27u"), "V249b")

        terminal.feed(text: "\u{1B}[<u")
        XCTAssertEqual(terminal.encode(TerminalKeyEvent(key: .functional(.escape))), [0x1B], "V250")

        // CSI = flags;mode u: OR (mode 2) and subtract (mode 3) (V251)
        terminal.feed(text: "\u{1B}[=1;2u\u{1B}[=2;2u\u{1B}[=1;3u")
        XCTAssertEqual(terminal.withViewportLock { $0.keyboardEnhancementFlags }, [.reportEvents])
        XCTAssertEqual(terminal.encode(TerminalKeyEvent(key: .functional(.escape))), [0x1B], "V251a")
        XCTAssertEqual(terminal.encode(TerminalKeyEvent(key: .functional(.up), eventType: .release)), ascii("\u{1B}[1;1:3A"), "V251b")

        // Reset normal to 0, then verify normal vs alt screen stack isolation (V252)
        terminal.feed(text: "\u{1B}[=0;1u\u{1B}[>1u")
        XCTAssertFalse(terminal.withViewportLock { $0.isCurrentBufferAlternate })
        XCTAssertEqual(terminal.withViewportLock { $0.keyboardEnhancementFlags }, [.disambiguate])

        terminal.feed(text: "\u{1B}[?1049h")
        XCTAssertTrue(terminal.withViewportLock { $0.isCurrentBufferAlternate })
        XCTAssertEqual(terminal.withViewportLock { $0.keyboardEnhancementFlags }, [])
        XCTAssertEqual(terminal.encode(TerminalKeyEvent(key: .functional(.escape))), [0x1B], "V252 alt default legacy")

        terminal.feed(text: "\u{1B}[>8u")
        XCTAssertEqual(terminal.encode(TerminalKeyEvent(key: .unicode(0x61), text: "a")), ascii("\u{1B}[97u"), "V252 alt reportAllKeys")

        terminal.feed(text: "\u{1B}[?1049l")
        XCTAssertFalse(terminal.withViewportLock { $0.isCurrentBufferAlternate })
        XCTAssertEqual(terminal.withViewportLock { $0.keyboardEnhancementFlags }, [.disambiguate])
        XCTAssertEqual(terminal.encode(TerminalKeyEvent(key: .unicode(0x61), text: "a")), [0x61], "V252 normal preserved text")
        XCTAssertEqual(terminal.encode(TerminalKeyEvent(key: .functional(.escape))), ascii("\u{1B}[27u"), "V252 normal preserved esc")
    }
}
