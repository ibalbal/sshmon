import AppKit
import Carbon.HIToolbox
import Foundation
@testable import SSHMonCore
import SSHMonTestSupport
@testable import SwiftTerm
import XCTest
@testable import SSHMonApp

@MainActor
private final class TestBroadcastBarrierOwner: MacTerminalBroadcastBarrierOwning {
    var broadcastPasteBarrier: TerminalBroadcastPasteBarrier?
}

@MainActor
final class MacTerminalBroadcastTargetAndViewportTests: XCTestCase {

    // MARK: - Item 1 (P0): Broadcast Captures All Write Targets Upfront & Preserves Per-Pane FIFO

    func testBroadcastPasteRejectsSiblingWhenShellReplacedMidDeliveryAndPreservesPerPaneFIFO() async throws {
        _ = NSApplication.shared
        let (primaryCore, primaryTransport, _, _, dir1) = try await makeRealCoreForInputTests()
        let (siblingCore, siblingTransport, _, _, dir2) = try await makeRealCoreForInputTests()
        defer {
            Task { await primaryCore.detach(); await siblingCore.detach() }
            removeTemporaryDirectory(dir1)
            removeTemporaryDirectory(dir2)
        }

        let primaryShell = SSHShellView(frame: NSRect(x: 0, y: 0, width: 640, height: 320))
        let siblingShell = SSHShellView(frame: NSRect(x: 0, y: 0, width: 640, height: 320))
        let primaryBarrierOwner = TestBroadcastBarrierOwner()
        let siblingBarrierOwner = TestBroadcastBarrierOwner()
        primaryShell.broadcastBarrierOwner = primaryBarrierOwner
        siblingShell.broadcastBarrierOwner = siblingBarrierOwner
        primaryShell.bind(driver: primaryCore)
        siblingShell.bind(driver: siblingCore)

        // Bidirectional provider mirrors real split container with zero recursion.
        primaryShell.broadcastTargetsProvider = { [siblingShell] }
        siblingShell.broadcastTargetsProvider = { [primaryShell] }

        let (siblingFeedbackStream, siblingFeedbackCont) = AsyncStream<(TerminalDeliveryResult, String)>.makeStream()
        defer { siblingFeedbackCont.finish() }
        var siblingFailures: [(TerminalDeliveryResult, String)] = []
        siblingShell.pasteDeliveryFeedback = { result, message in
            siblingFailures.append((result, message))
            siblingFeedbackCont.yield((result, message))
        }

        let window = NSWindow(contentRect: primaryShell.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = primaryShell
        XCTAssertTrue(window.makeFirstResponder(primaryShell))
        defer { window.close() }

        let enterEvent = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            characters: "\r",
            charactersIgnoringModifiers: "\r",
            isARepeat: false,
            keyCode: UInt16(kVK_Return)
        ))

        // Phase A: Paste immediately followed by Enter preserves strict per-pane FIFO (paste before Enter)
        // on BOTH primary and sibling panes.
        primaryTransport.resetWrites()
        siblingTransport.resetWrites()
        primaryShell.enqueuePaste("echo fifo-check", mode: .interactive)
        primaryShell.keyDown(with: enterEvent)

        let p1 = try await primaryTransport.nextWireWrite("primary paste write")
        let p2 = try await primaryTransport.nextWireWrite("primary enter write")
        let s1 = try await siblingTransport.nextWireWrite("sibling paste write")
        let s2 = try await siblingTransport.nextWireWrite("sibling enter write")
        XCTAssertEqual(String(decoding: p1.data, as: UTF8.self), "echo fifo-check")
        XCTAssertEqual(String(decoding: p2.data, as: UTF8.self), "\r")
        XCTAssertEqual(String(decoding: s1.data, as: UTF8.self), "echo fifo-check")
        XCTAssertEqual(String(decoding: s2.data, as: UTF8.self), "\r")

        // Phase B: Hold an in-flight write on sibling (simulating delivery in progress), broadcast
        // a paste + Enter from primary (capturing primary & sibling gen 1 targets upfront), then
        // replace sibling's shell before its queued paste commits -> sibling rejects with
        // .staleGeneration and sibling's replacement shell (gen 2) receives ZERO bytes (no paste, no Enter).
        primaryTransport.resetWrites()
        siblingTransport.resetWrites()
        let siblingPause = siblingTransport.armNextImmediateWritePause()
        let siblingPriorTarget = try XCTUnwrap(siblingCore.writeTarget)
        let priorWriteTask = Task {
            await siblingCore.deliver(.text("in-flight-write"), to: siblingPriorTarget)
        }
        _ = try await nextAirTTYTestEvent(siblingPause.entered, "sibling in-flight write entered", timeout: .seconds(3)) { $0 }

        primaryShell.enqueuePaste("echo stale-broadcast", mode: .interactive)
        primaryShell.keyDown(with: enterEvent)

        let p3 = try await primaryTransport.nextWireWrite("primary paste write phase B")
        let p4 = try await primaryTransport.nextWireWrite("primary enter write phase B")
        XCTAssertEqual(String(decoding: p3.data, as: UTF8.self), "echo stale-broadcast")
        XCTAssertEqual(String(decoding: p4.data, as: UTF8.self), "\r")

        siblingTransport.emitShellReplaced()
        try await waitUntilMainActor("sibling replaced to generation 2") {
            siblingCore.writeTarget?.generation == 2
        }
        siblingPause.release()
        _ = await priorWriteTask.value

        let failure = try await nextAirTTYTestEvent(
            siblingFeedbackStream,
            "sibling staleGeneration feedback",
            timeout: .seconds(3)
        ) { $0 }
        XCTAssertEqual(failure.0, .rejected(.staleGeneration))
        XCTAssertFalse(failure.1.isEmpty)
        await siblingCore.waitUntilParserIdle()
        let siblingGen2Writes = siblingTransport.wirePayloads.filter { $0.generation == 2 }
        XCTAssertTrue(
            siblingGen2Writes.isEmpty,
            "Replacement shell (generation 2) on sibling pane must receive ZERO bytes from earlier paste or Enter"
        )

        // Phase C: Multiline confirmation with broadcast captures sibling's gen 2 target at popup time;
        // if sibling replaces shell to gen 3 before Confirm, primary delivers while sibling rejects
        // .staleGeneration and gen 3 receives ZERO bytes.
        primaryTransport.resetWrites()
        siblingTransport.resetWrites()
        siblingFailures.removeAll()
        primaryShell.confirmMultilinePasteEnabled = true
        var staged: PendingTerminalPaste?
        primaryShell.multilinePasteRequested = { staged = $0 }

        let multiOutcome = await primaryShell.submitPaste("echo m1\necho m2", mode: .interactive)
        guard case .confirmationRequired(let pending) = multiOutcome else {
            return XCTFail("Expected .confirmationRequired, got \(multiOutcome)")
        }
        XCTAssertEqual(staged, pending)
        XCTAssertEqual(pending.broadcastTargets.map(\.generation), [2])

        siblingCore.clearShellReplacedNotice()
        siblingTransport.emitShellReplaced()
        try await waitUntilMainActor("sibling replaced to generation 3") {
            siblingCore.state.shellReplacedNotice && siblingCore.writeTarget?.generation == 3
        }

        let confirmResult = await primaryShell.confirmPendingMultilinePaste(pending)
        guard case .written = confirmResult else {
            return XCTFail("Expected primary .written, got \(confirmResult)")
        }
        XCTAssertEqual(String(decoding: primaryTransport.immediatePayloads[0], as: UTF8.self), "echo m1\recho m2")
        XCTAssertEqual(siblingFailures.last?.0, .rejected(.staleGeneration))
        XCTAssertTrue(siblingFailures.last?.1.contains("广播未送达") == true)
        await siblingCore.waitUntilParserIdle()
        let siblingGen3Writes = siblingTransport.wirePayloads.filter { $0.generation == 3 }
        XCTAssertTrue(siblingGen3Writes.isEmpty, "Sibling replacement shell (generation 3) must receive ZERO bytes")
    }

    // MARK: - 05C-C Leftover P1: Broadcast Paste Skipped While Reconnecting Blocks Subsequent Enter & Notifies

    func testBroadcastPasteWhileSiblingReconnectingSkipsSiblingShowsNoticeAndBlocksFollowUpEnter() async throws {
        _ = NSApplication.shared
        let (primaryCore, primaryTransport, _, _, dir1) = try await makeRealCoreForInputTests()
        let (siblingCore, siblingTransport, _, _, dir2) = try await makeRealCoreForInputTests()
        defer {
            Task { await primaryCore.detach(); await siblingCore.detach() }
            removeTemporaryDirectory(dir1)
            removeTemporaryDirectory(dir2)
        }

        let primaryShell = SSHShellView(frame: NSRect(x: 0, y: 0, width: 640, height: 320))
        let siblingShell = SSHShellView(frame: NSRect(x: 0, y: 0, width: 640, height: 320))
        let primaryBarrierOwner = TestBroadcastBarrierOwner()
        let siblingBarrierOwner = TestBroadcastBarrierOwner()
        primaryShell.broadcastBarrierOwner = primaryBarrierOwner
        siblingShell.broadcastBarrierOwner = siblingBarrierOwner
        primaryShell.bind(driver: primaryCore)
        siblingShell.bind(driver: siblingCore)
        primaryShell.broadcastTargetsProvider = { [siblingShell] }
        siblingShell.broadcastTargetsProvider = { [primaryShell] }

        var siblingFailures: [(TerminalDeliveryResult, String)] = []
        siblingShell.pasteDeliveryFeedback = { result, message in
            siblingFailures.append((result, message))
        }

        let window = NSWindow(contentRect: primaryShell.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = primaryShell
        XCTAssertTrue(window.makeFirstResponder(primaryShell))
        defer { window.close() }

        let enterDown = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: "\r",
            charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: UInt16(kVK_Return)
        ))
        let enterUp = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyUp, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: "\r",
            charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: UInt16(kVK_Return)
        ))
        let keyA = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: "a",
            charactersIgnoringModifiers: "a", isARepeat: false, keyCode: UInt16(kVK_ANSI_A)
        ))

        // Put sibling into `.reconnecting` (canWrite == true via Q40, writeTarget == nil).
        siblingTransport.emit(.reconnecting(attempt: 1, retryInSeconds: 1.0))
        try await waitUntilMainActor("sibling enters reconnecting with nil writeTarget") {
            if case .reconnecting = siblingCore.state.link {
                return siblingCore.state.canWrite && siblingCore.writeTarget == nil
            }
            return false
        }

        primaryTransport.resetWrites()
        siblingTransport.resetWrites()
        siblingFailures.removeAll()

        // Broadcast paste while sibling is reconnecting, followed by extra key + Enter.
        let outcome = await primaryShell.submitPaste("echo deploy-prod", mode: .interactive)
        guard case .delivered(.written) = outcome else {
            return XCTFail("Expected primary paste to succeed, got \(outcome)")
        }
        primaryShell.keyDown(with: keyA)
        primaryShell.keyDown(with: enterDown)
        primaryShell.keyUp(with: enterUp)
        await primaryCore.waitUntilParserIdle()
        await siblingCore.waitUntilParserIdle()

        XCTAssertEqual(siblingFailures.count, 1)
        XCTAssertEqual(siblingFailures.first?.1, "广播未送达")
        XCTAssertEqual(
            siblingCore.state.pendingInputBytes,
            0,
            "Sibling that missed broadcast paste must NOT queue follow-up typing or Enter into Q40"
        )
        XCTAssertTrue(siblingTransport.writtenPayloads.isEmpty)
        XCTAssertTrue(siblingTransport.immediatePayloads.isEmpty)

        // When sibling reconnects, zero queued Enter/typing flushes to it!
        siblingTransport.emit(.reconnected)
        siblingTransport.emit(.controlChanged(
            AirTTYPTYControlState(role: .controller, writeMode: "exclusive", controllerDeviceName: "This Mac")
        ))
        try await waitUntilMainActor("sibling reconnects with writeTarget") {
            siblingCore.writeTarget != nil
        }
        await siblingCore.waitUntilParserIdle()
        XCTAssertTrue(siblingTransport.writtenPayloads.isEmpty, "No stale follow-up Enter may execute after reconnect")

        // Next fresh command after the suppressed command ended broadcasts normally to both panes.
        primaryTransport.resetWrites()
        siblingTransport.resetWrites()
        primaryShell.keyDown(with: keyA)
        primaryShell.keyDown(with: enterDown)
        let s1 = try await siblingTransport.nextWireWrite("sibling next command char")
        let s2 = try await siblingTransport.nextWireWrite("sibling next command enter")
        XCTAssertEqual(String(decoding: s1.data, as: UTF8.self), "a")
        XCTAssertEqual(String(decoding: s2.data, as: UTF8.self), "\r")
    }

    // MARK: - Item 2 (P1): Rejected Anchored Selection Clears Selection Without Row-Number Fallback

    func testRejectedAnchoredSelectionClearsSelectionWithoutFallingBackToRowNumber() async throws {
        _ = NSApplication.shared
        let (core, transport, _, _, tempDir) = try await makeRealCoreForInputTests(cols: 40, rows: 6, scrollbackLines: 1_000)
        defer {
            Task { await core.detach() }
            removeTemporaryDirectory(tempDir)
        }

        // Seed initial lines and capture a snapshot at historyTrimBaseline = 0.
        transport.emitOutput("old-word-zero alpha\r\nold-line-one beta\r\n")
        try await transport.waitForOutput(in: core)
        let staleSnapshot = MacTerminalSnapshotFixture.makeSnapshot(
            lines: ["old-word-zero alpha", "old-line-one beta"],
            bufferGeneration: 1,
            historyTrimBaseline: 0,
            columns: 40,
            rows: 6,
            cellWidth: 8.0,
            cellHeight: 16.0
        )

        let host = StubMacTerminalSurfaceHost(frame: NSRect(x: 0, y: 0, width: 320, height: 96))
        host.latestPresentedSnapshot = staleSnapshot

        let clipboard = TestInMemoryClipboard(string: "UNTOUCHED")
        let shell = SSHShellView(frame: NSRect(x: 0, y: 0, width: 320, height: 96))
        shell.appearanceInput = MacTerminalAppearanceInput(
            fontFamily: SSHTerminalAppearance.autoFontID,
            baseFontSize: Double(SSHTerminalAppearance.defaultFontSize),
            lineHeightMultiplier: Double(SSHTerminalAppearance.lineHeight),
            themeIDLight: TerminalColorTheme.adaptive.rawValue,
            themeIDDark: TerminalColorTheme.adaptive.rawValue,
            ligaturesEnabled: true,
            cursorStyle: .steadyBlock,
            osc52Policy: .allow,
            scrollbackLines: 1_000,
            isDarkAppearance: true
        )
        shell.clipboard = clipboard
        shell.copyOnSelectEnabled = true
        var selectionEvents: [Bool] = []
        shell.selectionDidChange = { selectionEvents.append($0) }
        shell.bind(driver: core, surfaceHost: host)
        await core.waitUntilParserIdle()

        // Evict history past scrollback limit (1_000) so row 0 is recycled and staleSnapshot is truly trimmed!
        for idx in 0..<1_150 {
            transport.emitOutput("recycled-row-\(idx) payload\r\n")
        }
        try await transport.waitForOutput(in: core)

        // Sanity check: Core truly rejects the stale anchor with .rejectedTrimmed.
        let trimProbe = core.select(TerminalAnchoredSelectionRequest(
            bufferGeneration: 1,
            historyTrimBaseline: 0,
            startHistoryRow: 0,
            startCol: 0,
            endHistoryRow: 0,
            endCol: 4
        ))
        XCTAssertEqual(trimProbe, .rejectedTrimmed)

        // Seed an active selection in Core so we verify rejection CLEARS existing selection too.
        core.select(.all)
        let preRejectText = await core.selectedText()
        XCTAssertNotNil(preRejectText)

        // 1. Delegate `.word(row: 0, col: 2)` on trimmed snapshot MUST NOT fall back to row-number selection.
        selectionEvents.removeAll()
        shell.terminalView(host, didRequestSelection: .word(row: 0, col: 2))
        await core.waitUntilParserIdle()
        let afterWordReject = await core.selectedText()
        XCTAssertNil(afterWordReject, "Rejected anchored word selection must clear selection, never select recycled row 0")
        XCTAssertEqual(selectionEvents, [false], "Rejected word selection must report selectionDidChange(false)")
        XCTAssertEqual(clipboard.string(forType: .string), "UNTOUCHED")

        // 2. Delegate `.line(row: 1)` on trimmed snapshot MUST NOT fall back to row-number selection.
        core.select(.all)
        selectionEvents.removeAll()
        shell.terminalView(host, didRequestSelection: .line(row: 1))
        await core.waitUntilParserIdle()
        let afterLineReject = await core.selectedText()
        XCTAssertNil(afterLineReject, "Rejected anchored line selection must clear selection, never select recycled row 1")
        XCTAssertEqual(selectionEvents, [false], "Rejected line selection must report selectionDidChange(false)")
        XCTAssertEqual(clipboard.string(forType: .string), "UNTOUCHED")

        // 3. Verify against RecordingMacTerminalSessionDriver that ZERO row-number `.word`/`.line` calls are emitted
        //    both when Core rejects AND when the row is absent from the presented snapshot.
        let mockDriver = RecordingMacTerminalSessionDriver()
        mockDriver.anchoredSelectionHandler = { _ in .rejectedTrimmed }
        let mockShell = SSHShellView(frame: NSRect(x: 0, y: 0, width: 320, height: 96))
        var mockEvents: [Bool] = []
        mockShell.selectionDidChange = { mockEvents.append($0) }
        mockShell.bind(driver: mockDriver, surfaceHost: host)

        mockShell.terminalView(host, didRequestSelection: .word(row: 0, col: 2))
        mockShell.terminalView(host, didRequestSelection: .line(row: 0))
        mockShell.terminalView(host, didRequestSelection: .word(row: 99, col: 0))
        mockShell.terminalView(host, didRequestSelection: .line(row: 99))
        mockShell.terminalView(host, didRequestSelection: .anchored(TerminalAnchoredSelectionRequest(
            bufferGeneration: 1,
            historyTrimBaseline: 0,
            startHistoryRow: 0,
            startCol: 0,
            endHistoryRow: 0,
            endCol: 4
        )))

        let hasRowFallback = mockDriver.selectionRequests.contains { req in
            switch req {
            case .word, .line: return true
            case .clear, .range, .all: return false
            }
        }
        XCTAssertFalse(hasRowFallback, "Must never fall back to row-number .word/.line selection: \(mockDriver.selectionRequests)")
        XCTAssertEqual(mockDriver.selectionRequests, [.clear, .clear, .clear, .clear, .clear])
        XCTAssertEqual(mockEvents, [false, false, false, false, false])
    }

    // MARK: - Item 3 (P1): Paste Must Not Force Scroll-to-Bottom When Input Follow Is Disabled

    func testPasteDoesNotScrollViewportWhenScrollToBottomOnInputIsDisabled() async throws {
        _ = NSApplication.shared
        let (core, transport, appearance, _, tempDir) = try await makeRealCoreForInputTests(cols: 40, rows: 8)
        defer {
            Task { await core.detach() }
            removeTemporaryDirectory(tempDir)
        }

        // Disable input-follow in TerminalAppearanceStore (P2-00 §14.4).
        appearance.scrollToBottomOnInput = false

        // Populate scrollback history so viewport can scroll away from bottom.
        for idx in 0..<40 {
            transport.emitOutput("history-line-\(idx)\r\n")
        }
        try await transport.waitForOutput(in: core)
        XCTAssertGreaterThan(core.state.scroll.bottomLine, 10)

        let host = StubMacTerminalSurfaceHost(frame: NSRect(x: 0, y: 0, width: 320, height: 128))
        let shell = SSHShellView(frame: NSRect(x: 0, y: 0, width: 320, height: 128))
        shell.confirmMultilinePasteEnabled = true
        shell.bind(driver: core, surfaceHost: host)

        // Scroll up to history row 5 with a fractional subrow offset.
        core.scroll(.toLine(5))
        shell.subrowOffset = -6.0
        XCTAssertEqual(core.state.scroll.topLine, 5)
        XCTAssertTrue(core.state.scroll.isUserScrolling)

        // 1. Single-line interactive paste must leave viewport and subrowOffset untouched.
        let singleOutcome = await shell.submitPaste("echo keep-reading", mode: .interactive)
        guard case .delivered(.written) = singleOutcome else {
            return XCTFail("Expected .delivered(.written), got \(singleOutcome)")
        }
        await core.waitUntilParserIdle()
        XCTAssertEqual(core.state.scroll.topLine, 5, "Paste must not force scroll to bottom when scrollToBottomOnInput is false")
        XCTAssertTrue(core.state.scroll.isUserScrolling)
        XCTAssertEqual(shell.subrowOffset, -6.0, accuracy: 0.001, "Paste must not zero subrowOffset when scrollToBottomOnInput is false")

        // 2. Confirmed multiline paste must also leave viewport untouched when scrollToBottomOnInput is false.
        var staged: PendingTerminalPaste?
        shell.multilinePasteRequested = { staged = $0 }
        let multiOutcome = await shell.submitPaste("echo m1\necho m2", mode: .interactive)
        guard case .confirmationRequired(let pending) = multiOutcome else {
            return XCTFail("Expected .confirmationRequired, got \(multiOutcome)")
        }
        XCTAssertEqual(staged, pending)
        let confirmResult = await shell.confirmPendingMultilinePaste(pending)
        guard case .written = confirmResult else {
            return XCTFail("Expected .written, got \(confirmResult)")
        }
        await core.waitUntilParserIdle()
        XCTAssertEqual(core.state.scroll.topLine, 5, "Confirmed multiline paste must not force scroll to bottom when scrollToBottomOnInput is false")
        XCTAssertTrue(core.state.scroll.isUserScrolling)
        XCTAssertEqual(shell.subrowOffset, -6.0, accuracy: 0.001)
    }
}
