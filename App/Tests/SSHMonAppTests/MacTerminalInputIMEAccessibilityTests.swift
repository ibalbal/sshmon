import AppKit
import Foundation
@testable import SSHMonCore
@testable import SwiftTerm
import XCTest
@testable import SSHMonApp

@MainActor
final class MacTerminalInputIMEAccessibilityTests: XCTestCase {

    // MARK: - 1. Anchored Selection, Wide Chars, Reverse Drag & Trimmed Rejection (§4.4 #1)

    func testAnchoredSelectionUsesPresentedSnapshotRejectsTrimmedAndHandlesCJKReverseSoftWrap() async throws {
        _ = NSApplication.shared
        let (core, transport, _, _, tempDir) = try await makeRealCoreForInputTests(cols: 20, rows: 6, scrollbackLines: 1_000)
        defer {
            Task { await core.detach() }
            removeTemporaryDirectory(tempDir)
        }

        // Feed a soft-wrapped CJK + Emoji + ASCII paragraph followed by a hard newline.
        let wrappedParagraph = "你好世界🚀abcdef1234567890"
        transport.emitOutput(wrappedParagraph + "\r\nsecond-line\r\n")
        try await transport.waitForOutput(in: core)

        let metrics = SSHTerminalAppearance.layoutMetrics.cellMetrics(
            for: TerminalFontDescription(familyName: "Menlo", pointSize: 13, lineHeightMultiplier: 1.12),
            backingScale: 2.0
        )
        let layout = SSHTerminalAppearance.layoutMetrics.layoutSnapshot(
            revision: 1,
            boundsSize: CGSize(width: 20 * metrics.widthPoints, height: 6 * metrics.heightPoints),
            backingScale: 2.0,
            font: TerminalFontDescription(familyName: "Menlo", pointSize: 13, lineHeightMultiplier: 1.12),
            contentInsets: .zero,
            subrowOffset: 0
        )
        _ = await core.applyConfiguration(
            SSHTerminalAppearance.presentationBuilder.engineConfiguration(
                revision: 1,
                layout: layout,
                input: MacTerminalAppearanceInput(
                    fontFamily: "Menlo",
                    baseFontSize: 13,
                    lineHeightMultiplier: 1.12,
                    themeIDLight: TerminalColorTheme.adaptive.rawValue,
                    themeIDDark: TerminalColorTheme.p10kDark.rawValue,
                    ligaturesEnabled: true,
                    cursorStyle: .steadyBlock,
                    osc52Policy: .allow,
                    scrollbackLines: 1_000,
                    isDarkAppearance: true
                )
            )
        )
        await core.waitUntilParserIdle()

        // Verify soft-wrap logical selection joins wrapped rows without inserting a fake newline,
        // while preserving the hard newline before "second-line".
        let softWrapOutcome = core.select(
            TerminalAnchoredSelectionRequest(
                bufferGeneration: 1,
                historyTrimBaseline: 0,
                startHistoryRow: 0,
                startCol: 0,
                endHistoryRow: 2,
                endCol: 11
            )
        )
        if case .applied = softWrapOutcome {
            let copied = await core.selectedText()
            XCTAssertEqual(copied, "\(wrappedParagraph)\nsecond-line")
        } else {
            XCTFail("Expected anchored selection to apply, got \(softWrapOutcome)")
        }

        // Verify shell drag selection builds anchored requests from TerminalPresentedSnapshot.
        let host = StubMacTerminalSurfaceHost(frame: NSRect(x: 0, y: 0, width: 640, height: 192))
        let snap = MacTerminalSnapshotFixture.makeSnapshot(
            lines: ["你好世界🚀ab", "cdef1234", "hard-line"],
            columns: 20,
            rows: 6,
            wrappedRows: [1]
        )
        host.latestPresentedSnapshot = snap

        let driver = RecordingMacTerminalSessionDriver()
        let clipboard = TestInMemoryClipboard()
        let shell = SSHShellView(frame: NSRect(x: 0, y: 0, width: 640, height: 192))
        shell.clipboard = clipboard
        shell.copyOnSelectEnabled = true
        shell.bind(driver: driver, surfaceHost: host)

        let window = NSWindow(
            contentRect: shell.frame,
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = shell
        defer { window.close() }

        // Reverse drag across wide CJK characters: right-to-left on row 0 (top-down y=8 -> AppKit y=bounds.height-8)
        let row0Y = shell.bounds.height - 8
        let startDown = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: NSPoint(x: 84, y: row0Y), // inside emoji / 'a'
            modifierFlags: [],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 1,
            clickCount: 1,
            pressure: 1
        ))
        let reverseDrag = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDragged,
            location: NSPoint(x: 4, y: row0Y), // col 0 ('你')
            modifierFlags: [],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 2,
            clickCount: 1,
            pressure: 1
        ))
        let mouseUp = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseUp,
            location: NSPoint(x: 4, y: row0Y),
            modifierFlags: [],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 3,
            clickCount: 1,
            pressure: 0
        ))

        shell.mouseDown(with: startDown)
        shell.mouseDragged(with: reverseDrag)
        shell.mouseUp(with: mouseUp)

        let anchored = try XCTUnwrap(driver.anchoredSelections.last)
        XCTAssertTrue(anchored.isReverseDrag)
        XCTAssertEqual(anchored.startCol, 0)
        XCTAssertGreaterThan(anchored.endCol, anchored.startCol)

        // Trimmed anchor rejection on real TerminalSessionCore: evict history past anchor -> .rejectedTrimmed.
        let initialAnchor = TerminalAnchoredSelectionRequest(
            bufferGeneration: 1,
            historyTrimBaseline: 0,
            startHistoryRow: 0,
            startCol: 0,
            endHistoryRow: 0,
            endCol: 4
        )
        for idx in 0..<1_150 {
            transport.emitOutput("evict-line-\(idx)\r\n")
        }
        try await transport.waitForOutput(in: core)
        let trimOutcome = core.select(initialAnchor)
        XCTAssertEqual(trimOutcome, .rejectedTrimmed, "Trimmed anchor must explicitly reject and never clamp to row 0")
    }

    func testBurstOutputIncludesLastMultibyteLineAndModeChange() async throws {
        let (core, transport, _, _, tempDir) = try await makeRealCoreForInputTests()
        defer { removeTemporaryDirectory(tempDir) }
        for index in 0..<8_192 {
            transport.emitOutput("日志 \(index)\r\n")
        }
        transport.emitOutput("末行🚀\u{1b}[?2004h")
        try await transport.waitForOutput(in: core)

        XCTAssertTrue(core.state.modes.bracketedPasteMode)
        let screen = await core.screenText(
            range: TerminalTextRange(startRow: 0, startCol: 0, endRow: Int.max, endCol: Int.max)
        )
        XCTAssertTrue(screen.contains("末行🚀"), "The last output must already be visible")
        await core.detach()
    }

    // MARK: - 2. Chinese IME Full Lifecycle, Hidden Cursor Anchor & Pane Switch Isolation (§4.4 #2)

    func testChineseIMEPreeditPresentationHiddenCursorAnchorAndPaneSwitchIsolation() async throws {
        _ = NSApplication.shared
        let host = StubMacTerminalSurfaceHost(frame: NSRect(x: 0, y: 0, width: 640, height: 320))
        let anchorRect = TerminalRect(x: 160, y: 288, width: 8, height: 16) // bottom row, near right edge
        let snap = MacTerminalSnapshotFixture.makeSnapshot(
            lines: (0..<20).map { "line-\($0)" },
            columns: 80,
            rows: 20,
            inputAnchor: TerminalInputAnchor(col: 78, bufferRow: 19, viewportRow: 19, isPendingWrap: false, isCursorVisible: false),
            insertionPointRect: anchorRect
        )
        host.latestPresentedSnapshot = snap

        let driver = RecordingMacTerminalSessionDriver()
        driver.state.modes = TerminalModeSnapshot(cursorHidden: true)
        let shell = SSHShellView(frame: NSRect(x: 0, y: 0, width: 640, height: 320))
        shell.bind(driver: driver, surfaceHost: host)

        let window = NSWindow(
            contentRect: NSRect(x: 100, y: 120, width: 640, height: 320),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = shell
        defer { window.close() }
        XCTAssertTrue(window.makeFirstResponder(shell))

        // 1. Preedit goes ONLY to presentation sink (never sent to driver or buffer).
        shell.setMarkedText(
            NSAttributedString(string: "nihao"),
            selectedRange: NSRange(location: 5, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: 0)
        )
        XCTAssertTrue(shell.hasMarkedText())
        XCTAssertEqual(shell.markedRange(), NSRange(location: 0, length: 5))
        XCTAssertEqual(host.latestIMEComposition?.text, "nihao")
        XCTAssertTrue(driver.sentInputs.filter {
            if case .focus = $0 { return false }
            return true
        }.isEmpty, "Preedit must never be sent to terminal buffer/driver")

        // 2. Candidate box uses TerminalPresentedSnapshot.insertionPointRect even when cursorHidden == true.
        var actualRange = NSRange(location: NSNotFound, length: 0)
        let screenRect = shell.firstRect(forCharacterRange: NSRange(location: 0, length: 5), actualRange: &actualRange)
        let expectedLocal = NSRect(x: anchorRect.minX, y: shell.bounds.height - anchorRect.maxY, width: anchorRect.width, height: anchorRect.height)
        let expectedScreen = window.convertToScreen(shell.convert(expectedLocal, to: nil))
        XCTAssertEqual(screenRect.minX, expectedScreen.minX, accuracy: 0.5)
        XCTAssertEqual(screenRect.minY, expectedScreen.minY, accuracy: 0.5)

        // 3. Cancel via unmarkText clears presentation without sending text.
        shell.unmarkText()
        XCTAssertFalse(shell.hasMarkedText())
        XCTAssertNil(host.latestIMEComposition)

        // 4. Commit via insertText sends exactly ONCE via driver.send(.text) and clears preedit.
        shell.setMarkedText("zhongwen", selectedRange: NSRange(location: 8, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        shell.insertText("中文测试", replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertFalse(shell.hasMarkedText())
        XCTAssertNil(host.latestIMEComposition)
        let committedTexts = driver.sentInputs.compactMap { input -> String? in
            if case .text(let s) = input { return s }
            return nil
        }
        XCTAssertEqual(committedTexts, ["中文测试"], "IME commit must emit exactly once with zero duplicates")

        // 5. Switching pane / rebinding clears active preedit and never leaks to new driver.
        shell.setMarkedText("weiwancheng", selectedRange: NSRange(location: 11, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertTrue(shell.hasMarkedText())
        let secondDriver = RecordingMacTerminalSessionDriver()
        shell.bind(driver: secondDriver, surfaceHost: host)
        XCTAssertFalse(shell.hasMarkedText())
        XCTAssertNil(host.latestIMEComposition)
        XCTAssertTrue(secondDriver.sentInputs.isEmpty)
    }

    // MARK: - 3. Focus Reporting (DEC 1004 via TerminalInput.focus) & Mouse Reporting vs Option Scroll

    func testFocusReportingAndMouseWheelVsOptionLocalScroll() throws {
        _ = NSApplication.shared
        let host = StubMacTerminalSurfaceHost(frame: NSRect(x: 0, y: 0, width: 640, height: 320))
        host.latestPresentedSnapshot = MacTerminalSnapshotFixture.makeSnapshot(lines: (0..<20).map { "row-\($0)" })
        let driver = RecordingMacTerminalSessionDriver()
        driver.state.scroll = TerminalScrollState(topLine: 50, bottomLine: 50, isUserScrolling: false, unseenLinesBelow: 0, scrollbackLimit: 10_000)

        let shell = SSHShellView(frame: NSRect(x: 0, y: 0, width: 640, height: 320))
        shell.bind(driver: driver, surfaceHost: host)

        let window = NSWindow(
            contentRect: shell.frame,
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = shell
        defer { window.close() }

        XCTAssertTrue(window.makeFirstResponder(shell))
        XCTAssertTrue(driver.sentInputs.contains(.focus(true)))
        XCTAssertTrue(window.makeFirstResponder(nil))
        XCTAssertTrue(driver.sentInputs.contains(.focus(false)))

        // Mouse reporting ON: wheel sends .mouse(.wheelUp/.wheelDown) to remote, ZERO local scroll.
        driver.state.modes = TerminalModeSnapshot(alternateScreen: false, mouseReportingEnabled: true)
        shell.allowMouseReporting = true
        let wheelCG = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1, wheel1: 2, wheel2: 0, wheel3: 0))
        let wheelEvent = try XCTUnwrap(NSEvent(cgEvent: wheelCG))
        shell.scrollWheel(with: wheelEvent)

        let mouseEvents = driver.sentInputs.compactMap { input -> TerminalMouseEvent? in
            if case .mouse(let e) = input { return e }
            return nil
        }
        XCTAssertFalse(mouseEvents.isEmpty, "Mouse mode ON must forward wheel events via driver.send(.mouse)")
        XCTAssertTrue(mouseEvents.allSatisfy { $0.action == .wheelUp })
        XCTAssertTrue(driver.scrollRequests.isEmpty, "Mouse mode ON without Option must not scroll local history")

        // Mouse reporting ON + Option held: scrolls local history, sends ZERO additional .mouse events.
        let countBeforeOption = mouseEvents.count
        let optWheelCG = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1, wheel1: 2, wheel2: 0, wheel3: 0))
        optWheelCG.flags = .maskAlternate
        let optWheelEvent = try XCTUnwrap(NSEvent(cgEvent: optWheelCG))
        shell.scrollWheel(with: optWheelEvent)

        let mouseCountAfterOption = driver.sentInputs.filter {
            if case .mouse = $0 { return true }
            return false
        }.count
        XCTAssertEqual(mouseCountAfterOption, countBeforeOption, "Option+wheel must bypass remote mouse reporting")
        XCTAssertFalse(driver.scrollRequests.isEmpty, "Option+wheel must scroll local history via driver.scroll")
    }

    // MARK: - 4. Search Navigation & Superseded Generation Safety (§4.4 #3)

    func testSearchNavigationRoutesThroughDriverAndIgnoresSupersededSummary() async throws {
        let host = StubMacTerminalSurfaceHost(frame: NSRect(x: 0, y: 0, width: 640, height: 320))
        let driver = RecordingMacTerminalSessionDriver()
        driver.searchHandler = { query in
            if query?.text == "stale" {
                return TerminalSearchSummary(generation: 1, matchCount: 99, currentIndex: 0, truncated: false, status: .superseded)
            }
            return TerminalSearchSummary(generation: 2, matchCount: 5, currentIndex: 0, truncated: false, status: .ready)
        }
        driver.moveSearchHandler = { dir, gen in
            TerminalSearchSummary(generation: gen, matchCount: 5, currentIndex: dir == .next ? 1 : 4, truncated: false, status: .ready)
        }

        let shell = SSHShellView(frame: NSRect(x: 0, y: 0, width: 640, height: 320))
        shell.bind(driver: driver, surfaceHost: host)

        let fresh = await shell.performSearch(TerminalSearchQuery(text: "error"))
        XCTAssertEqual(fresh?.generation, 2)
        XCTAssertEqual(host.searchSummaries.last?.matchCount, 5)

        // Superseded response must NEVER overwrite the newer summary.
        let stale = await shell.performSearch(TerminalSearchQuery(text: "stale"))
        XCTAssertEqual(stale?.status, .superseded)
        XCTAssertEqual(host.searchSummaries.last?.generation, 2)
        XCTAssertEqual(host.searchSummaries.last?.matchCount, 5)

        let next = await shell.navigateSearch(.next)
        XCTAssertEqual(next?.currentIndex, 1)
        XCTAssertEqual(driver.moveSearchCalls.last?.0, .next)
        XCTAssertEqual(driver.moveSearchCalls.last?.1, 2)
    }
}
