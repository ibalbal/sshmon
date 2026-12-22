import XCTest
@testable import SwiftTerm

final class TerminalMouseEncodingAndMaintenanceTests: XCTestCase {
    private final class CapturingDelegate: TerminalDelegate {
        var sent: [[UInt8]] = []
        var scrolledPositions: [Int] = []
        func send(source: Terminal, data: ArraySlice<UInt8>) {
            sent.append(Array(data))
        }
        func scrolled(source: Terminal, yDisp: Int) {
            scrolledPositions.append(yDisp)
        }
        func drainBytes() -> [UInt8] {
            let result = sent.flatMap { $0 }
            sent.removeAll()
            return result
        }
    }

    private func makeTerminal(cols: Int = 80, rows: Int = 24) -> (Terminal, CapturingDelegate) {
        let delegate = CapturingDelegate()
        let terminal = Terminal(delegate: delegate, options: TerminalOptions(cols: cols, rows: rows, scrollback: 200))
        return (terminal, delegate)
    }

    private func legacyButtonNumber(_ button: TerminalMouseButton) -> Int {
        switch button {
        case .left: return 0
        case .middle: return 1
        case .right: return 2
        case .none: return 0
        }
    }

    private func legacyEncode(
        on terminal: Terminal,
        delegate: CapturingDelegate,
        event: TerminalMouseEvent
    ) -> [UInt8] {
        _ = delegate.drainBytes()
        let shift = event.modifiers.contains(.shift)
        let meta = !event.modifiers.isDisjoint(with: [.alt, .meta])
        let ctrl = event.modifiers.contains(.ctrl)
        let x = max(0, event.col)
        let y = max(0, event.row)
        let px = max(0, event.pixelX ?? x)
        let py = max(0, event.pixelY ?? y)

        switch event.action {
        case .press:
            let flags = terminal.encodeButton(button: legacyButtonNumber(event.button), release: false, shift: shift, meta: meta, control: ctrl)
            terminal.sendEvent(buttonFlags: flags, x: x, y: y, pixelX: px, pixelY: py)
        case .release:
            let flags = terminal.encodeButton(button: legacyButtonNumber(event.button), release: true, shift: shift, meta: meta, control: ctrl)
            terminal.sendEvent(buttonFlags: flags, x: x, y: y, pixelX: px, pixelY: py)
        case .drag:
            let flags = terminal.encodeButton(button: legacyButtonNumber(event.button), release: false, shift: shift, meta: meta, control: ctrl)
            terminal.sendMotion(buttonFlags: flags, x: x, y: y, pixelX: px, pixelY: py)
        case .move:
            let flags = terminal.encodeButton(button: 0, release: true, shift: shift, meta: meta, control: ctrl)
            terminal.sendMotion(buttonFlags: flags, x: x, y: y, pixelX: px, pixelY: py)
        case .wheelUp:
            let flags = terminal.encodeButton(button: 4, release: false, shift: shift, meta: meta, control: ctrl)
            terminal.sendEvent(buttonFlags: flags, x: x, y: y, pixelX: px, pixelY: py)
        case .wheelDown:
            let flags = terminal.encodeButton(button: 5, release: false, shift: shift, meta: meta, control: ctrl)
            terminal.sendEvent(buttonFlags: flags, x: x, y: y, pixelX: px, pixelY: py)
        }
        return delegate.drainBytes()
    }

    // MARK: - I-2: Mouse Value Type & Mode Filtering

    func testMouseEventConformancesAndModeFiltering() {
        let a = TerminalMouseEvent(action: .press, button: .left, col: 3, row: 7)
        let b = TerminalMouseEvent(action: .move, button: .none, col: 3, row: 7, modifiers: [.shift], pixelX: 30, pixelY: 70)
        XCTAssertEqual(a, a)
        XCTAssertNotEqual(a, b)
        XCTAssertEqual(Set([a, b, a]).count, 2)

        let (terminal, _) = makeTerminal()
        let allActions: [TerminalMouseEvent] = [
            .init(action: .press, button: .left, col: 2, row: 4),
            .init(action: .release, button: .left, col: 2, row: 4),
            .init(action: .drag, button: .left, col: 2, row: 4),
            .init(action: .move, button: .none, col: 2, row: 4),
            .init(action: .wheelUp, button: .none, col: 2, row: 4),
            .init(action: .wheelDown, button: .none, col: 2, row: 4),
        ]

        // .off rejects all actions.
        for event in allActions {
            XCTAssertTrue(terminal.encode(event).isEmpty, "off mode must reject \(event.action)")
        }

        // X10 (DECSET 9): press & wheel only (no release, drag, move; no modifiers).
        terminal.feed(text: "\u{1b}[?9h")
        XCTAssertFalse(terminal.encode(allActions[0]).isEmpty)
        XCTAssertTrue(terminal.encode(allActions[1]).isEmpty, "X10 must not report release")
        XCTAssertTrue(terminal.encode(allActions[2]).isEmpty, "X10 must not report drag")
        XCTAssertTrue(terminal.encode(allActions[3]).isEmpty, "X10 must not report move")
        XCTAssertFalse(terminal.encode(allActions[4]).isEmpty)
        XCTAssertFalse(terminal.encode(allActions[5]).isEmpty)
        let x10Plain = terminal.encode(.init(action: .press, button: .left, col: 2, row: 4))
        let x10Mod = terminal.encode(.init(action: .press, button: .left, col: 2, row: 4, modifiers: [.shift, .alt, .ctrl]))
        XCTAssertEqual(x10Plain, x10Mod, "X10 must ignore modifiers")

        // VT200 (DECSET 1000): press, release, wheel; no drag, no move.
        terminal.feed(text: "\u{1b}[?1000h")
        XCTAssertFalse(terminal.encode(allActions[0]).isEmpty)
        XCTAssertFalse(terminal.encode(allActions[1]).isEmpty)
        XCTAssertTrue(terminal.encode(allActions[2]).isEmpty, "VT200 must not report drag")
        XCTAssertTrue(terminal.encode(allActions[3]).isEmpty, "VT200 must not report move")
        XCTAssertFalse(terminal.encode(allActions[4]).isEmpty)
        XCTAssertFalse(terminal.encode(allActions[5]).isEmpty)

        // Button-event tracking (DECSET 1002): press, release, drag, wheel; no move.
        terminal.feed(text: "\u{1b}[?1002h")
        XCTAssertFalse(terminal.encode(allActions[0]).isEmpty)
        XCTAssertFalse(terminal.encode(allActions[1]).isEmpty)
        XCTAssertFalse(terminal.encode(allActions[2]).isEmpty)
        XCTAssertTrue(terminal.encode(allActions[3]).isEmpty, "button-event must not report hover move")
        XCTAssertFalse(terminal.encode(allActions[4]).isEmpty)
        XCTAssertFalse(terminal.encode(allActions[5]).isEmpty)

        // Any-event tracking (DECSET 1003): all 6 actions accepted.
        terminal.feed(text: "\u{1b}[?1003h")
        for event in allActions {
            XCTAssertFalse(terminal.encode(event).isEmpty, "any-event must accept \(event.action)")
        }

        // .none button is rejected for button-bearing actions.
        XCTAssertTrue(terminal.encode(.init(action: .press, button: .none, col: 1, row: 1)).isEmpty)
        XCTAssertTrue(terminal.encode(.init(action: .release, button: .none, col: 1, row: 1)).isEmpty)
        XCTAssertTrue(terminal.encode(.init(action: .drag, button: .none, col: 1, row: 1)).isEmpty)
    }

    func testMouseEncodingMatchesLegacyByteForByteAcrossProtocols() {
        let protocols: [(name: String, seq: String, isSGR: Bool)] = [
            ("x10", "", false),
            ("utf8", "\u{1b}[?1005h", false),
            ("sgr", "\u{1b}[?1006h", true),
            ("urxvt", "\u{1b}[?1015h", false),
            ("sgrPixel", "\u{1b}[?1016h", true),
        ]
        let modifierSets: [TerminalMouseModifiers] = [
            [], [.shift], [.alt], [.meta], [.ctrl], [.shift, .alt, .ctrl]
        ]
        let buttons: [TerminalMouseButton] = [.left, .middle, .right]

        for proto in protocols {
            let (terminal, delegate) = makeTerminal()
            terminal.feed(text: "\u{1b}[?1003h" + proto.seq)

            for mods in modifierSets {
                for btn in buttons {
                    let press = TerminalMouseEvent(action: .press, button: btn, col: 10, row: 5, modifiers: mods, pixelX: 88, pixelY: 112)
                    XCTAssertEqual(
                        terminal.encode(press),
                        legacyEncode(on: terminal, delegate: delegate, event: press),
                        "press mismatch for \(proto.name) \(btn) \(mods)"
                    )

                    let drag = TerminalMouseEvent(action: .drag, button: btn, col: 14, row: 9, modifiers: mods, pixelX: 120, pixelY: 180)
                    XCTAssertEqual(
                        terminal.encode(drag),
                        legacyEncode(on: terminal, delegate: delegate, event: drag),
                        "drag mismatch for \(proto.name) \(btn) \(mods)"
                    )

                    let release = TerminalMouseEvent(action: .release, button: btn, col: 10, row: 5, modifiers: mods, pixelX: 88, pixelY: 112)
                    if !proto.isSGR || btn == .left {
                        XCTAssertEqual(
                            terminal.encode(release),
                            legacyEncode(on: terminal, delegate: delegate, event: release),
                            "release mismatch for \(proto.name) \(btn) \(mods)"
                        )
                    } else {
                        // SGR / SGR-Pixel preserves released middle/right button code with 'm' terminator.
                        var expectedCode = (btn == .middle ? 1 : 2)
                        if mods.contains(.shift) { expectedCode |= 4 }
                        if !mods.isDisjoint(with: [.alt, .meta]) { expectedCode |= 8 }
                        if mods.contains(.ctrl) { expectedCode |= 16 }
                        let coords = proto.name == "sgrPixel" ? "88;112" : "11;6"
                        XCTAssertEqual(
                            terminal.encode(release),
                            Array("\u{1b}[<\(expectedCode);\(coords)m".utf8),
                            "SGR release should preserve button \(btn)"
                        )
                    }
                }

                for wheel: TerminalMouseAction in [.wheelUp, .wheelDown] {
                    let event = TerminalMouseEvent(action: wheel, button: .none, col: 7, row: 3, modifiers: mods, pixelX: 60, pixelY: 48)
                    XCTAssertEqual(
                        terminal.encode(event),
                        legacyEncode(on: terminal, delegate: delegate, event: event),
                        "\(wheel) mismatch for \(proto.name) \(mods)"
                    )
                }

                let move = TerminalMouseEvent(action: .move, button: .none, col: 12, row: 6, modifiers: mods, pixelX: 96, pixelY: 104)
                XCTAssertEqual(
                    terminal.encode(move),
                    legacyEncode(on: terminal, delegate: delegate, event: move),
                    "move mismatch for \(proto.name) \(mods)"
                )
                if proto.isSGR {
                    var expectedCode = 35
                    if mods.contains(.shift) { expectedCode |= 4 }
                    if !mods.isDisjoint(with: [.alt, .meta]) { expectedCode |= 8 }
                    if mods.contains(.ctrl) { expectedCode |= 16 }
                    let coords = proto.name == "sgrPixel" ? "96;104" : "13;7"
                    XCTAssertEqual(
                        terminal.encode(move),
                        Array("\u{1b}[<\(expectedCode);\(coords)M".utf8),
                        "SGR move must emit 35|mods with M terminator"
                    )
                }
            }
        }
    }

    func testMouseEncodingHighCoordinatesAndSGRPixelFallbackAnd8BitCSI() {
        let (terminal, delegate) = makeTerminal()
        terminal.feed(text: "\u{1b}[?1003h")

        // X10 clamps high coordinates safely to 255 without crashing (for both encode and sendEvent).
        let high = TerminalMouseEvent(action: .press, button: .left, col: 300, row: 400)
        XCTAssertEqual(terminal.encode(high), [0x1b, 0x5b, 0x4d, 32, 255, 255])
        XCTAssertEqual(terminal.encode(high), legacyEncode(on: terminal, delegate: delegate, event: high))

        // UTF-8 mode matches encodeMouseUtf for coordinates > 94.
        terminal.feed(text: "\u{1b}[?1005h")
        let utfHigh = TerminalMouseEvent(action: .press, button: .left, col: 150, row: 200)
        XCTAssertEqual(terminal.encode(utfHigh), legacyEncode(on: terminal, delegate: delegate, event: utfHigh))

        // SGR-Pixel with nil pixels falls back to col/row like sendEvent(buttonFlags:x:y:).
        terminal.feed(text: "\u{1b}[?1016h")
        let pixelFallback = TerminalMouseEvent(action: .press, button: .left, col: 15, row: 9)
        XCTAssertEqual(terminal.encode(pixelFallback), Array("\u{1b}[<0;15;9M".utf8))

        // 8-bit CSI (S8C1T: ESC SP G) matches legacy CSI prefix.
        terminal.feed(text: "\u{1b}[?1006h\u{1b} G")
        let sgr8 = TerminalMouseEvent(action: .press, button: .left, col: 4, row: 2)
        XCTAssertEqual(terminal.encode(sgr8), legacyEncode(on: terminal, delegate: delegate, event: sgr8))
        XCTAssertEqual(terminal.encode(sgr8).first, 0x9b)
    }

    // MARK: - I-2: TerminalGuardModeSnapshot Motion Flags

    func testGuardModeSnapshotExposesMouseReportingAndMotionFlags() {
        let stateGuard = TerminalStateGuard(options: TerminalOptions(cols: 80, rows: 24, scrollback: 200))
        var modes = stateGuard.semanticStateSummary().modes
        XCTAssertFalse(modes.mouseReportingEnabled)
        XCTAssertFalse(modes.mouseButtonMotionEnabled)
        XCTAssertFalse(modes.mouseAnyMotionEnabled)

        _ = stateGuard.feed(Array("\u{1b}[?1000h".utf8)[...])
        modes = stateGuard.semanticStateSummary().modes
        XCTAssertTrue(modes.mouseReportingEnabled)
        XCTAssertFalse(modes.mouseButtonMotionEnabled)
        XCTAssertFalse(modes.mouseAnyMotionEnabled)

        _ = stateGuard.feed(Array("\u{1b}[?1002h".utf8)[...])
        modes = stateGuard.semanticStateSummary().modes
        XCTAssertTrue(modes.mouseReportingEnabled)
        XCTAssertTrue(modes.mouseButtonMotionEnabled)
        XCTAssertFalse(modes.mouseAnyMotionEnabled)

        _ = stateGuard.feed(Array("\u{1b}[?1003h".utf8)[...])
        modes = stateGuard.semanticStateSummary().modes
        XCTAssertTrue(modes.mouseReportingEnabled)
        XCTAssertTrue(modes.mouseButtonMotionEnabled)
        XCTAssertTrue(modes.mouseAnyMotionEnabled)

        _ = stateGuard.feed(Array("\u{1b}[?1003l".utf8)[...])
        modes = stateGuard.semanticStateSummary().modes
        XCTAssertFalse(modes.mouseReportingEnabled)
        XCTAssertFalse(modes.mouseButtonMotionEnabled)
        XCTAssertFalse(modes.mouseAnyMotionEnabled)
    }

    // MARK: - I-3: clearScrollback & resetModesPreservingHistory

    @MainActor
    func testClearScrollbackTrimsNormalHistoryAndInvalidatesRender() {
        let stateGuard = TerminalStateGuard(options: TerminalOptions(cols: 40, rows: 10, scrollback: 200))
        let invalidation = TerminalRenderInvalidation()
        let binding = stateGuard.bind(to: invalidation)
        defer { binding.unbind() }

        let lines = (1...50).map { "line-\($0)" }.joined(separator: "\r\n")
        _ = stateGuard.feed(Array(lines.utf8)[...])
        _ = stateGuard.scroll(.lines(-15))
        XCTAssertGreaterThan(stateGuard.scrollState.bottomLine, 0)
        XCTAssertTrue(stateGuard.scrollState.isUserScrolling)

        _ = invalidation.takePending()
        stateGuard.clearScrollback()

        XCTAssertEqual(stateGuard.scrollState.bottomLine, 0)
        XCTAssertEqual(stateGuard.scrollState.topLine, 0)
        XCTAssertFalse(stateGuard.scrollState.isUserScrolling)
        XCTAssertTrue(invalidation.takePending().contains(.content))

        let visible = stateGuard.readContent { term in
            term.logicalText(in: TerminalSelectionRange(startRow: 0, startCol: 0, endRow: term.rows - 1, endCol: term.cols))
        }
        XCTAssertTrue(visible.contains("line-50"), "active viewport must be preserved: \(visible)")
        XCTAssertFalse(visible.contains("line-1\n"), "scrollback history must be cleared")
    }

    @MainActor
    func testClearScrollbackMatchesED3ForSyncOutputAndAlternateScreen() {
        let stateGuard = TerminalStateGuard(options: TerminalOptions(cols: 40, rows: 10, scrollback: 200))
        let source = TerminalRenderSource(state: stateGuard)
        let invalidation = TerminalRenderInvalidation()
        let binding = source.bind(to: invalidation)
        defer { binding.unbind() }

        var frame = TerminalRenderFrame()
        let lines = (1...40).map { "row-\($0)" }.joined(separator: "\r\n")
        _ = stateGuard.feed(Array(lines.utf8)[...])
        XCTAssertTrue(source.copyFrame(into: &frame))
        let eraseRev0 = frame.updateHint.eraseRevision

        // Outside DEC 2026: clearScrollback advances eraseRevision by exactly 1 (same as ED 3).
        stateGuard.clearScrollback()
        XCTAssertTrue(source.copyFrame(into: &frame))
        XCTAssertEqual(frame.updateHint.eraseRevision, eraseRev0 + 1)

        // Inside DEC 2026: clearScrollback respects synchronized output coalescing (same as ED 3).
        _ = stateGuard.feed(Array(lines.utf8)[...])
        XCTAssertTrue(source.copyFrame(into: &frame))
        let eraseRevBeforeSync = frame.updateHint.eraseRevision
        _ = invalidation.takePending()

        _ = stateGuard.feed(Array("\u{1b}[?2026h".utf8)[...])
        stateGuard.clearScrollback()
        XCTAssertFalse(invalidation.hasPending, "DEC 2026 must coalesce clearScrollback invalidation")
        _ = stateGuard.feed(Array("\u{1b}[?2026l".utf8)[...])
        XCTAssertTrue(source.copyFrame(into: &frame))
        XCTAssertEqual(
            frame.updateHint.eraseRevision,
            eraseRevBeforeSync,
            "DEC 2026 wrapping clearScrollback must not bump non-DEC eraseRevision"
        )
        XCTAssertEqual(stateGuard.scrollState.bottomLine, 0)

        // While on alternate screen: normal scrollback, stale normal selection, and bufferGeneration
        // are updated while preserving active alternate-screen selection.
        _ = stateGuard.feed(Array(lines.utf8)[...])
        _ = stateGuard.scroll(.lines(-10))
        let normalSelection = TerminalSelectionRange(startRow: 2, startCol: 0, endRow: 2, endCol: 5)
        stateGuard.setSelection(normalSelection)
        XCTAssertEqual(stateGuard.selectionSnapshot(), normalSelection)

        _ = stateGuard.feed(Array("\u{1b}[?1049halt-screen".utf8)[...])
        let altSelection = TerminalSelectionRange(startRow: 0, startCol: 0, endRow: 0, endCol: 3)
        stateGuard.setSelection(altSelection)
        XCTAssertTrue(source.copyFrame(into: &frame))
        let genBeforeAltClear = frame.updateHint.bufferGeneration

        stateGuard.clearScrollback()
        XCTAssertTrue(source.copyFrame(into: &frame))
        XCTAssertGreaterThan(
            frame.updateHint.bufferGeneration,
            genBeforeAltClear,
            "clearScrollback must advance bufferGeneration even while on alternate screen"
        )
        XCTAssertEqual(
            stateGuard.selectionSnapshot(),
            altSelection,
            "clearScrollback must preserve active alternate-screen selection"
        )

        _ = stateGuard.feed(Array("\u{1b}[?1049l".utf8)[...])
        XCTAssertEqual(stateGuard.scrollState.bottomLine, 0)
        XCTAssertEqual(stateGuard.scrollState.topLine, 0)
        XCTAssertFalse(stateGuard.scrollState.isUserScrolling)
        XCTAssertNil(
            stateGuard.selectionSnapshot(),
            "stale normal-screen selection must be cleared when normal scrollback is erased"
        )

        // Standalone Terminal delegate parity: eraseScrollback suppresses `scrolled` during DEC 2026.
        let (terminal, delegate) = makeTerminal(cols: 40, rows: 10)
        terminal.feed(text: lines)
        delegate.scrolledPositions.removeAll()
        terminal.eraseScrollback()
        XCTAssertEqual(delegate.scrolledPositions, [0])

        terminal.feed(text: lines)
        terminal.feed(text: "\u{1b}[?2026h")
        delegate.scrolledPositions.removeAll()
        terminal.eraseScrollback()
        XCTAssertTrue(delegate.scrolledPositions.isEmpty, "DEC 2026 must suppress scrolled callback")
        terminal.feed(text: "\u{1b}[?2026l")
    }

    func testResetModesPreservingHistoryResetsModesAndParserWhileKeepingScrollback() {
        let stateGuard = TerminalStateGuard(options: TerminalOptions(cols: 40, rows: 10, scrollback: 200))
        let invalidation = TerminalRenderInvalidation()
        let binding = stateGuard.bind(to: invalidation)
        defer { binding.unbind() }

        let history = (1...30).map { "hist-\($0)" }.joined(separator: "\r\n")
        _ = stateGuard.feed(Array(history.utf8)[...])
        let expectedBottomLine = stateGuard.scrollState.bottomLine
        XCTAssertGreaterThan(expectedBottomLine, 0)

        // Enter alt-screen, hide cursor, enable mouse any-event + SGR, bracketed paste, DEC 2026, Kitty,
        // and leave incomplete CSI + dangling UTF-8 lead byte in parser.
        var payload = Array("\u{1b}[?1049h\u{1b}[?25l\u{1b}[?1003h\u{1b}[?1006h\u{1b}[?2004h\u{1b}[?2026h\u{1b}[>5u\u{1b}[99".utf8)
        payload.append(0xE4)
        _ = stateGuard.feed(payload[...])

        let before = stateGuard.semanticStateSummary().modes
        XCTAssertTrue(before.alternateScreen)
        XCTAssertTrue(before.cursorHidden)
        XCTAssertTrue(before.mouseReportingEnabled)
        XCTAssertTrue(before.mouseAnyMotionEnabled)
        XCTAssertTrue(before.bracketedPasteMode)
        XCTAssertTrue(before.synchronizedOutput)

        _ = invalidation.takePending()
        stateGuard.resetModesPreservingHistory()
        XCTAssertTrue(invalidation.takePending().contains(.content))

        let after = stateGuard.semanticStateSummary().modes
        XCTAssertFalse(after.alternateScreen)
        XCTAssertFalse(after.cursorHidden)
        XCTAssertFalse(after.mouseReportingEnabled)
        XCTAssertFalse(after.mouseButtonMotionEnabled)
        XCTAssertFalse(after.mouseAnyMotionEnabled)
        XCTAssertFalse(after.bracketedPasteMode)
        XCTAssertFalse(after.synchronizedOutput)
        XCTAssertEqual(stateGuard.scrollState.bottomLine, expectedBottomLine, "normal scrollback must be preserved")

        // Verify parser state was completely reset: subsequent plain text renders cleanly.
        _ = stateGuard.feed(Array("\r\nCLEAN_AFTER_RESET".utf8)[...])
        let text = stateGuard.readContent { term in
            term.logicalText(in: TerminalSelectionRange(startRow: 0, startCol: 0, endRow: term.buffer.lines.count - 1, endCol: term.cols))
        }
        XCTAssertTrue(text.contains("hist-1"), "oldest scrollback line must remain")
        XCTAssertTrue(text.contains("CLEAN_AFTER_RESET"), "parser must be back in ground state")
    }
}
