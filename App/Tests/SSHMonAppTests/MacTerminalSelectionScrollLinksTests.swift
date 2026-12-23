import AppKit
import CoreGraphics
import Foundation
@testable import SSHMonCore
@testable import SwiftTerm
import XCTest
@testable import SSHMonApp

@MainActor
final class MacTerminalSelectionScrollLinksTests: XCTestCase {

    // MARK: - P1 #4: Copy Last Command Output Prefers Last .finished Block

    func testCopyLastCommandOutputPrefersLastFinishedBlockOverTrailingPromptAndRunning() async throws {
        _ = NSApplication.shared
        let finishedOld = SemanticCommandBlock(
            id: 1,
            phase: .finished,
            promptRowRange: 0...0,
            promptStartCol: 0,
            commandRowRange: 0...0,
            commandStartCol: 2,
            outputRowRange: 1...1,
            commandText: "echo old",
            exitCode: 0,
            startTime: Date(),
            endTime: Date()
        )
        let finishedLatest = SemanticCommandBlock(
            id: 2,
            phase: .finished,
            promptRowRange: 2...2,
            promptStartCol: 0,
            commandRowRange: 2...2,
            commandStartCol: 2,
            outputRowRange: 3...3,
            commandText: "make build",
            exitCode: 0,
            startTime: Date(),
            endTime: Date()
        )
        let running = SemanticCommandBlock(
            id: 3,
            phase: .running,
            promptRowRange: 4...4,
            promptStartCol: 0,
            commandRowRange: 4...4,
            commandStartCol: 2,
            outputRowRange: 5...5,
            commandText: "tail -f app.log",
            exitCode: nil,
            startTime: Date(),
            endTime: nil
        )
        let trailingPrompt = SemanticCommandBlock(
            id: 4,
            phase: .prompt,
            promptRowRange: 6...6,
            promptStartCol: 0,
            commandRowRange: nil,
            commandStartCol: nil,
            outputRowRange: nil,
            commandText: nil,
            exitCode: nil,
            startTime: nil,
            endTime: nil
        )

        let driver = RecordingMacTerminalSessionDriver()
        driver.commandOutputHandler = { blockID, _, includeCommand in
            switch blockID {
            case 1: return includeCommand ? "$ echo old\nOLD_OUTPUT" : "OLD_OUTPUT"
            case 2: return includeCommand ? "$ make build\nBUILD_OK" : "BUILD_OK"
            case 3: return includeCommand ? "$ tail -f app.log\nLIVE_LOG" : "LIVE_LOG"
            default: return ""
            }
        }
        let clipboard = TestInMemoryClipboard(string: "UNTOUCHED")
        let shell = SSHShellView(frame: NSRect(x: 0, y: 0, width: 640, height: 320))
        shell.clipboard = clipboard
        shell.bind(driver: driver)

        // 1. [finishedOld, finishedLatest, trailingPrompt] -> must pick finishedLatest ("BUILD_OK").
        driver.state.semanticRevision = 1
        driver.semanticSnapshotResult = TerminalSemanticSnapshot(
            sessionID: driver.id,
            revision: 1,
            bufferGeneration: 1,
            reflowGeneration: 0,
            historyTrimBaseline: 0,
            blocks: [finishedOld, finishedLatest, trailingPrompt]
        )
        let copiedWithPrompt = await shell.copyLastCommandOutput(includeCommand: false)
        XCTAssertTrue(copiedWithPrompt)
        XCTAssertEqual(clipboard.string(forType: .string), "BUILD_OK")

        // 2. [finishedOld, finishedLatest, running] -> must still prefer last .finished ("BUILD_OK").
        driver.state.semanticRevision = 2
        driver.semanticSnapshotResult = TerminalSemanticSnapshot(
            sessionID: driver.id,
            revision: 2,
            bufferGeneration: 1,
            reflowGeneration: 0,
            historyTrimBaseline: 0,
            blocks: [finishedOld, finishedLatest, running]
        )
        let copiedWithRunning = await shell.copyLastCommandOutput(includeCommand: true)
        XCTAssertTrue(copiedWithRunning)
        XCTAssertEqual(clipboard.string(forType: .string), "$ make build\nBUILD_OK")

        // 3. [running] with no finished blocks -> falls back to running ("LIVE_LOG").
        driver.state.semanticRevision = 3
        driver.semanticSnapshotResult = TerminalSemanticSnapshot(
            sessionID: driver.id,
            revision: 3,
            bufferGeneration: 1,
            reflowGeneration: 0,
            historyTrimBaseline: 0,
            blocks: [running]
        )
        let copiedRunningFallback = await shell.copyLastCommandOutput(includeCommand: false)
        XCTAssertTrue(copiedRunningFallback)
        XCTAssertEqual(clipboard.string(forType: .string), "LIVE_LOG")

        // 4. Only a bare prompt -> returns false and leaves clipboard untouched.
        clipboard.setString("KEEP_ME", forType: .string)
        driver.state.semanticRevision = 4
        driver.semanticSnapshotResult = TerminalSemanticSnapshot(
            sessionID: driver.id,
            revision: 4,
            bufferGeneration: 1,
            reflowGeneration: 0,
            historyTrimBaseline: 0,
            blocks: [trailingPrompt]
        )
        let copiedBarePrompt = await shell.copyLastCommandOutput(includeCommand: false)
        XCTAssertFalse(copiedBarePrompt)
        XCTAssertEqual(clipboard.string(forType: .string), "KEEP_ME")
    }

    // MARK: - P1 #5: Double/Triple Click Auto-Copy Synchronization & Shift-Click Extension

    func testDoubleAndTripleClickAutoCopySelectsFreshWordAndLineWithoutCopyingStaleSelection() async throws {
        _ = NSApplication.shared
        let (core, transport, _, _, tempDir) = try await makeRealCoreForInputTests(cols: 40, rows: 6)
        defer {
            Task { await core.detach() }
            removeTemporaryDirectory(tempDir)
        }

        transport.emitOutput("alpha beta gamma\r\nsecond line here\r\n")
        try await transport.waitForOutput(in: core)

        let host = StubMacTerminalSurfaceHost(frame: NSRect(x: 0, y: 0, width: 320, height: 96))
        host.latestPresentedSnapshot = MacTerminalSnapshotFixture.makeSnapshot(
            lines: ["alpha beta gamma", "second line here"],
            bufferGeneration: 1,
            columns: 40,
            rows: 6,
            cellWidth: 8.0,
            cellHeight: 16.0
        )

        let clipboard = TestInMemoryClipboard(string: "INITIAL")
        let shell = SSHShellView(frame: NSRect(x: 0, y: 0, width: 320, height: 96))
        shell.clipboard = clipboard
        shell.copyOnSelectEnabled = true
        shell.bind(driver: core, surfaceHost: host)

        let window = NSWindow(contentRect: shell.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = shell
        defer { window.close() }

        // Seed an older selection ("alpha") so any race would copy stale "alpha".
        let seedOutcome = core.select(TerminalAnchoredSelectionRequest(
            bufferGeneration: 1,
            historyTrimBaseline: 0,
            startHistoryRow: 0,
            startCol: 0,
            endHistoryRow: 0,
            endCol: 5
        ))
        guard case .applied = seedOutcome else {
            return XCTFail("Expected seed selection to apply, got \(seedOutcome)")
        }
        let seeded = await core.selectedText()
        XCTAssertEqual(seeded, "alpha")

        let row0Y = shell.bounds.height - 8
        let writesBeforeDouble = clipboard.writeCount
        // Double-click inside "gamma" (cols 11..<16 -> x = 12 * 8 + 4 = 100).
        let doubleClick = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: NSPoint(x: 100, y: row0Y),
            modifierFlags: [],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 1,
            clickCount: 2,
            pressure: 1
        ))
        shell.mouseDown(with: doubleClick)
        try await waitUntilMainActor("double-click auto-copy finished") {
            clipboard.writeCount > writesBeforeDouble
        }
        XCTAssertEqual(
            clipboard.string(forType: .string),
            "gamma",
            "Double-click auto-copy must copy the newly selected word, never the stale selection"
        )

        // Triple-click on row 1 ("second line here").
        let row1Y = shell.bounds.height - 24
        let writesBeforeTriple = clipboard.writeCount
        let tripleClick = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: NSPoint(x: 20, y: row1Y),
            modifierFlags: [],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 2,
            clickCount: 3,
            pressure: 1
        ))
        shell.mouseDown(with: tripleClick)
        try await waitUntilMainActor("triple-click auto-copy finished") {
            clipboard.writeCount > writesBeforeTriple
        }
        XCTAssertEqual(
            clipboard.string(forType: .string)?.trimmingCharacters(in: .whitespaces),
            "second line here",
            "Triple-click auto-copy must copy the newly selected line, never the previous word"
        )
    }

    func testShiftSingleClickExtendsExistingSelectionForwardAndBackward() async throws {
        _ = NSApplication.shared
        let (core, transport, _, _, tempDir) = try await makeRealCoreForInputTests(cols: 40, rows: 6)
        defer {
            Task { await core.detach() }
            removeTemporaryDirectory(tempDir)
        }

        transport.emitOutput("hello world foo bar\r\nsecond row text\r\n")
        try await transport.waitForOutput(in: core)

        let host = StubMacTerminalSurfaceHost(frame: NSRect(x: 0, y: 0, width: 320, height: 96))
        host.latestPresentedSnapshot = MacTerminalSnapshotFixture.makeSnapshot(
            lines: ["hello world foo bar", "second row text"],
            bufferGeneration: 1,
            columns: 40,
            rows: 6,
            cellWidth: 8.0,
            cellHeight: 16.0
        )

        let clipboard = TestInMemoryClipboard()
        let shell = SSHShellView(frame: NSRect(x: 0, y: 0, width: 320, height: 96))
        shell.clipboard = clipboard
        shell.copyOnSelectEnabled = true
        shell.bind(driver: core, surfaceHost: host)

        let window = NSWindow(contentRect: shell.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = shell
        defer { window.close() }

        let row0Y = shell.bounds.height - 8
        // 1. Double-click "world" (cols 6..<11 -> x = 7*8+4 = 60).
        let doubleClick = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: NSPoint(x: 60, y: row0Y),
            modifierFlags: [],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 10,
            clickCount: 2,
            pressure: 1
        ))
        shell.mouseDown(with: doubleClick)
        let wordSelected = await core.selectedText()
        XCTAssertEqual(wordSelected, "world")

        // 2. Shift+click at col 14 ('o' at end of "foo" -> x = 14*8+4 = 116) extends forward to "world foo".
        let writesBeforeForward = clipboard.writeCount
        let shiftForward = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: NSPoint(x: 116, y: row0Y),
            modifierFlags: [.shift],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 11,
            clickCount: 1,
            pressure: 1
        ))
        shell.mouseDown(with: shiftForward)
        let extendedForward = await core.selectedText()
        XCTAssertEqual(extendedForward, "world foo")
        try await waitUntilMainActor("shift-extend auto-copied") { clipboard.writeCount > writesBeforeForward }
        XCTAssertEqual(clipboard.string(forType: .string), "world foo")

        // 3. Shift+click BEFORE original start at col 0 ('h' -> x = 4) swaps pivot to end and extends to "hello world foo".
        let shiftBackward = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: NSPoint(x: 4, y: row0Y),
            modifierFlags: [.shift],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 12,
            clickCount: 1,
            pressure: 1
        ))
        shell.mouseDown(with: shiftBackward)
        let extendedBackward = await core.selectedText()
        XCTAssertEqual(extendedBackward, "hello world foo")
    }

    // MARK: - P1 #6: Scroll Gesture Ownership Locked Through Momentum Phase

    func testScrollGestureOwnershipStaysLockedThroughMomentumPhaseUntilMomentumEnds() throws {
        _ = NSApplication.shared
        let host = StubMacTerminalSurfaceHost(frame: NSRect(x: 0, y: 0, width: 640, height: 320))
        host.latestPresentedSnapshot = MacTerminalSnapshotFixture.makeSnapshot(
            lines: (0..<20).map { "line-\($0)" },
            viewportStartLine: 40,
            cellHeight: 16.0
        )
        let driver = RecordingMacTerminalSessionDriver()
        driver.state.modes = TerminalModeSnapshot(alternateScreen: false, mouseReportingEnabled: true)
        driver.state.scroll = TerminalScrollState(
            topLine: 40,
            bottomLine: 40,
            isUserScrolling: false,
            unseenLinesBelow: 0,
            scrollbackLimit: 10_000
        )

        let shell = SSHShellView(frame: NSRect(x: 0, y: 0, width: 640, height: 320))
        shell.allowMouseReporting = true
        shell.bind(driver: driver, surfaceHost: host)

        func makeTrackpadScroll(
            pixelDeltaY: Int32,
            phase: Int64,
            momentumPhase: Int64,
            flags: CGEventFlags = []
        ) throws -> NSEvent {
            let cg = try XCTUnwrap(CGEvent(
                scrollWheelEvent2Source: nil,
                units: .pixel,
                wheelCount: 1,
                wheel1: pixelDeltaY,
                wheel2: 0,
                wheel3: 0
            ))
            cg.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
            cg.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase)
            cg.setIntegerValueField(.scrollWheelEventMomentumPhase, value: momentumPhase)
            cg.flags = flags
            return try XCTUnwrap(NSEvent(cgEvent: cg))
        }

        // Case A: Gesture starts with Option held (local scroll), Option released on finger lift (.ended),
        // momentum phase continues WITHOUT Option -> MUST remain local scroll and send ZERO remote mouse events!
        shell.scrollWheel(with: try makeTrackpadScroll(pixelDeltaY: 20, phase: 1, momentumPhase: 0, flags: .maskAlternate)) // began
        shell.scrollWheel(with: try makeTrackpadScroll(pixelDeltaY: 20, phase: 2, momentumPhase: 0, flags: .maskAlternate)) // changed
        shell.scrollWheel(with: try makeTrackpadScroll(pixelDeltaY: 0, phase: 4, momentumPhase: 0, flags: []))              // ended (fingers lifted, Option released)
        shell.scrollWheel(with: try makeTrackpadScroll(pixelDeltaY: 24, phase: 0, momentumPhase: 1, flags: []))             // momentum began (no Option!)
        shell.scrollWheel(with: try makeTrackpadScroll(pixelDeltaY: 24, phase: 0, momentumPhase: 2, flags: []))             // momentum changed (no Option!)
        shell.scrollWheel(with: try makeTrackpadScroll(pixelDeltaY: 0, phase: 0, momentumPhase: 4, flags: []))              // momentum ended

        let remoteMouseDuringLocalGesture = driver.sentInputs.filter {
            if case .mouse = $0 { return true }
            return false
        }
        XCTAssertTrue(
            remoteMouseDuringLocalGesture.isEmpty,
            "Momentum phase of an Option-local scroll gesture must stay local and never leak remote mouse events"
        )
        XCTAssertLessThan(driver.state.scroll.topLine, 38, "Momentum events must keep scrolling local history")

        // Case B: Next gesture begins WITHOUT Option (remote mouse target), then Option is pressed during momentum
        // -> MUST remain remote target through momentumPhase.ended and trigger ZERO local scroll!
        let localScrollsBeforeRemote = driver.scrollRequests.count
        let topLineBeforeRemote = driver.state.scroll.topLine
        shell.scrollWheel(with: try makeTrackpadScroll(pixelDeltaY: 20, phase: 1, momentumPhase: 0, flags: []))              // began (remote)
        shell.scrollWheel(with: try makeTrackpadScroll(pixelDeltaY: 0, phase: 4, momentumPhase: 0, flags: []))               // fingers lifted
        shell.scrollWheel(with: try makeTrackpadScroll(pixelDeltaY: 24, phase: 0, momentumPhase: 1, flags: .maskAlternate))  // momentum began (Option pressed!)
        shell.scrollWheel(with: try makeTrackpadScroll(pixelDeltaY: 24, phase: 0, momentumPhase: 2, flags: .maskAlternate))  // momentum changed
        shell.scrollWheel(with: try makeTrackpadScroll(pixelDeltaY: 0, phase: 0, momentumPhase: 4, flags: .maskAlternate))   // momentum ended

        XCTAssertEqual(driver.scrollRequests.count, localScrollsBeforeRemote, "Momentum of remote scroll gesture must never leak into local scroll")
        XCTAssertEqual(driver.state.scroll.topLine, topLineBeforeRemote)
        let remoteMouseAfterRemoteGesture = driver.sentInputs.filter {
            if case .mouse = $0 { return true }
            return false
        }
        XCTAssertGreaterThanOrEqual(remoteMouseAfterRemoteGesture.count, 3, "Both trackpad and momentum phases must send remote mouse wheel")
    }

    // MARK: - P1 #7: Implicit Soft-Wrapped Long URLs (Click & Context Menu Copy)

    func testSoftWrappedLongURLResolvesFullURLOnClickAndRightClickCopy() throws {
        _ = NSApplication.shared
        let fullURL = "https://example.com/very/long/path/segment?foo=1&bar=2&token=xyz"
        let host = StubMacTerminalSurfaceHost(frame: NSRect(x: 0, y: 0, width: 192, height: 96))
        host.latestPresentedSnapshot = MacTerminalSnapshotFixture.makeSnapshot(
            lines: [
                "See https://example.com/",
                "very/long/path/segment?f",
                "oo=1&bar=2&token=xyz end",
                "/unrelated-hard-newline"
            ],
            columns: 24,
            rows: 6,
            cellWidth: 8.0,
            cellHeight: 16.0,
            wrappedRows: [1, 2]
        )

        let driver = RecordingMacTerminalSessionDriver()
        let clipboard = TestInMemoryClipboard()
        var openedURLs: [URL] = []
        let shell = SSHShellView(frame: NSRect(x: 0, y: 0, width: 192, height: 96))
        shell.clipboard = clipboard
        shell.browserOpener = { openedURLs.append($0) }
        shell.bind(driver: driver, surfaceHost: host)

        let window = NSWindow(contentRect: shell.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = shell
        defer { window.close() }

        // Row 0 (col 8 inside "https://"), Row 1 (col 4 inside "very/long"), Row 2 (col 4 inside "oo=1&bar").
        let clickPoints: [(label: String, point: NSPoint)] = [
            ("row0", NSPoint(x: 68, y: shell.bounds.height - 8)),
            ("row1", NSPoint(x: 36, y: shell.bounds.height - 24)),
            ("row2", NSPoint(x: 36, y: shell.bounds.height - 40))
        ]

        for (idx, item) in clickPoints.enumerated() {
            // 1. Cmd+Click activates the FULL URL regardless of which wrapped row was clicked.
            let cmdClick = try XCTUnwrap(NSEvent.mouseEvent(
                with: .leftMouseDown,
                location: item.point,
                modifierFlags: [.command],
                timestamp: 0,
                windowNumber: window.windowNumber,
                context: nil,
                eventNumber: 100 + idx,
                clickCount: 1,
                pressure: 1
            ))
            openedURLs.removeAll()
            shell.mouseDown(with: cmdClick)
            XCTAssertEqual(openedURLs.last?.absoluteString, fullURL, "Cmd+Click on \(item.label) must open full wrapped URL")

            // 2. Right-click context menu exposes "打开链接" & "复制链接地址" with FULL URL.
            let rightClick = try XCTUnwrap(NSEvent.mouseEvent(
                with: .rightMouseDown,
                location: item.point,
                modifierFlags: [],
                timestamp: 0,
                windowNumber: window.windowNumber,
                context: nil,
                eventNumber: 200 + idx,
                clickCount: 1,
                pressure: 1
            ))
            let menu = try XCTUnwrap(shell.menu(for: rightClick))
            let copyItem = try XCTUnwrap(
                menu.items.first(where: { $0.title == "复制链接地址" }),
                "Context menu on \(item.label) must offer 复制链接地址 for wrapped URL"
            )
            clipboard.clearContents()
            XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(copyItem.action), to: copyItem.target, from: copyItem))
            XCTAssertEqual(clipboard.string(forType: .string), fullURL, "Right-click copy on \(item.label) must copy full wrapped URL")
        }
    }
}
