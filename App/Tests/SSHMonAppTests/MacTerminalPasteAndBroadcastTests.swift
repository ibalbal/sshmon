import AppKit
import Carbon.HIToolbox
import Foundation
@testable import SSHMonCore
import SSHMonTestSupport
@testable import SwiftTerm
import XCTest
@testable import SSHMonApp

@MainActor
final class MacTerminalPasteAndBroadcastTests: XCTestCase {

    // MARK: - P0 #1: Multiline Confirmation Binds writeTarget & Rejects After Shell Replaced

    func testMultilineConfirmationBindsWriteTargetRejectsAfterShellReplacedAndReportsFailure() async throws {
        _ = NSApplication.shared
        let (core, transport, _, _, tempDir) = try await makeRealCoreForInputTests()
        let (siblingCore, siblingTransport, _, _, dir2) = try await makeRealCoreForInputTests()
        defer {
            Task { await core.detach(); await siblingCore.detach() }
            removeTemporaryDirectory(tempDir)
            removeTemporaryDirectory(dir2)
        }

        let shell = SSHShellView(frame: NSRect(x: 0, y: 0, width: 640, height: 320))
        let siblingShell = SSHShellView(frame: NSRect(x: 0, y: 0, width: 640, height: 320))
        shell.confirmMultilinePasteEnabled = true
        var staged: PendingTerminalPaste?
        var failures: [(TerminalDeliveryResult, String)] = []
        shell.multilinePasteRequested = { staged = $0 }
        shell.pasteDeliveryFeedback = { failures.append(($0, $1)) }
        shell.broadcastTargetsProvider = { [siblingShell] }
        shell.bind(driver: core)
        siblingShell.bind(driver: siblingCore)

        let originalTarget = try XCTUnwrap(core.writeTarget)
        let originalSiblingTarget = try XCTUnwrap(siblingCore.writeTarget)
        XCTAssertEqual(originalTarget.generation, 1)

        // Trigger multiline paste -> must stage PendingTerminalPaste bound to generation 1 for primary & sibling.
        let outcome = await shell.submitPaste("echo line1\necho line2", mode: .interactive)
        guard case .confirmationRequired(let pending) = outcome else {
            return XCTFail("Expected .confirmationRequired, got \(outcome)")
        }
        XCTAssertEqual(staged, pending)
        XCTAssertEqual(pending.target, originalTarget)
        XCTAssertEqual(pending.broadcastTargets, [originalSiblingTarget])
        XCTAssertEqual(pending.lineCount, 2)
        XCTAssertTrue(transport.immediatePayloads.isEmpty)
        XCTAssertTrue(transport.writtenPayloads.isEmpty)
        XCTAssertTrue(siblingTransport.immediatePayloads.isEmpty)

        // Replace shell BEFORE user clicks Confirm -> generation advances to 2.
        transport.emitShellReplaced()
        try await waitUntilMainActor("shell replaced to generation 2") {
            core.writeTarget?.generation == 2
        }

        // Confirming the stale pending paste MUST reject with .staleGeneration, write ZERO bytes to new shell,
        // emit honest user-visible failure feedback, and NOT broadcast to sibling panes.
        let staleResult = await shell.confirmPendingMultilinePaste(pending)
        XCTAssertEqual(staleResult, .rejected(.staleGeneration))
        XCTAssertTrue(transport.immediatePayloads.isEmpty, "Stale confirmed paste must never reach the replacement shell")
        XCTAssertTrue(transport.writtenPayloads.isEmpty)
        XCTAssertTrue(siblingTransport.immediatePayloads.isEmpty, "Failed paste must never broadcast to sibling panes")
        XCTAssertEqual(failures.count, 1)
        XCTAssertEqual(failures.last?.0, .rejected(.staleGeneration))
        XCTAssertFalse(failures.last?.1.isEmpty ?? true)

        // Fresh multiline paste captured on generation 2 succeeds when confirmed against generation 2.
        let freshOutcome = await shell.submitPaste("echo fresh1\necho fresh2", mode: .interactive)
        guard case .confirmationRequired(let freshPending) = freshOutcome else {
            return XCTFail("Expected .confirmationRequired for fresh paste, got \(freshOutcome)")
        }
        XCTAssertEqual(freshPending.target.generation, 2)
        let okResult = await shell.confirmPendingMultilinePaste(freshPending)
        guard case .written(let bytes) = okResult else {
            return XCTFail("Expected .written, got \(okResult)")
        }
        XCTAssertGreaterThan(bytes, 0)
        XCTAssertEqual(transport.immediatePayloads.count, 1)
        XCTAssertEqual(String(decoding: transport.immediatePayloads[0], as: UTF8.self), "echo fresh1\recho fresh2")
        XCTAssertEqual(siblingTransport.immediatePayloads.count, 1)
        XCTAssertEqual(String(decoding: siblingTransport.immediatePayloads[0], as: UTF8.self), "echo fresh1\recho fresh2")
    }

    // MARK: - P0 #2: Fail-Closed When Confirmation UI Missing & All Paste Entries Unified

    func testPasteFailsClosedWithoutConfirmationCallbackAndDelegateAndDragUseUnifiedPipeline() async throws {
        _ = NSApplication.shared
        let (core, transport, _, _, tempDir) = try await makeRealCoreForInputTests()
        let (siblingCore, siblingTransport, _, _, dir2) = try await makeRealCoreForInputTests()
        defer {
            Task { await core.detach(); await siblingCore.detach() }
            removeTemporaryDirectory(tempDir)
            removeTemporaryDirectory(dir2)
        }

        let host = StubMacTerminalSurfaceHost(frame: NSRect(x: 0, y: 0, width: 640, height: 320))
        let clipboard = TestInMemoryClipboard(string: "rm -rf /tmp/demo\nwhoami")
        let shell = SSHShellView(frame: NSRect(x: 0, y: 0, width: 640, height: 320))
        let siblingShell = SSHShellView(frame: NSRect(x: 0, y: 0, width: 640, height: 320))
        shell.clipboard = clipboard
        shell.confirmMultilinePasteEnabled = true
        // Deliberately leave multilinePasteRequested == nil (no confirmation UI attached).
        shell.multilinePasteRequested = nil
        var failures: [(TerminalDeliveryResult, String)] = []
        shell.pasteDeliveryFeedback = { failures.append(($0, $1)) }
        shell.broadcastTargetsProvider = { [siblingShell] }
        shell.bind(driver: core, surfaceHost: host)
        siblingShell.bind(driver: siblingCore)

        let window = NSWindow(contentRect: shell.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = shell
        XCTAssertTrue(window.makeFirstResponder(shell))
        defer { window.close() }

        // 1. ⌘V with multiline clipboard and nil confirmation callback -> FAIL-CLOSED (zero bytes sent).
        let cmdV = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [.command],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            characters: "v",
            charactersIgnoringModifiers: "v",
            isARepeat: false,
            keyCode: UInt16(kVK_ANSI_V)
        ))
        XCTAssertTrue(shell.performKeyEquivalent(with: cmdV))
        await core.waitUntilParserIdle()
        await siblingCore.waitUntilParserIdle()
        XCTAssertTrue(transport.immediatePayloads.isEmpty, "⌘V without confirmation callback must fail closed")
        XCTAssertTrue(transport.writtenPayloads.isEmpty)
        XCTAssertTrue(siblingTransport.immediatePayloads.isEmpty)
        XCTAssertFalse(failures.isEmpty)

        // 2. Context menu paste(_:) with bracketed-paste breakout and nil callback -> FAIL-CLOSED.
        clipboard.setString("echo ok\u{1b}[201~; id", forType: .string)
        shell.paste(nil)
        await core.waitUntilParserIdle()
        XCTAssertTrue(transport.immediatePayloads.isEmpty, "Menu paste breakout without confirmation UI must fail closed")
        XCTAssertTrue(transport.writtenPayloads.isEmpty)
        XCTAssertTrue(siblingTransport.immediatePayloads.isEmpty)

        // 3. Delegate `.paste(...)` MUST NOT bypass sanitization or multiline confirmation!
        var delegateStaged: PendingTerminalPaste?
        shell.terminalView(host, didEmitInput: .paste("git status\u{1b}[201~\nuname -a"))
        await core.waitUntilParserIdle()
        XCTAssertTrue(transport.immediatePayloads.isEmpty, "Delegate paste without confirmation UI must fail closed")
        XCTAssertTrue(transport.writtenPayloads.isEmpty)
        XCTAssertTrue(siblingTransport.immediatePayloads.isEmpty)

        shell.multilinePasteRequested = { delegateStaged = $0 }
        shell.terminalView(host, didEmitInput: .paste("git status\u{1b}[201~\nuname -a"))
        let stagedFromDelegate = try XCTUnwrap(delegateStaged)
        XCTAssertEqual(stagedFromDelegate.text, "git status\nuname -a", "Delegate paste must strip breakout escape markers before staging")
        XCTAssertEqual(stagedFromDelegate.target, core.writeTarget)
        XCTAssertEqual(stagedFromDelegate.broadcastTargets, [try XCTUnwrap(siblingCore.writeTarget)])
        XCTAssertTrue(transport.immediatePayloads.isEmpty)

        // Confirming delegate's staged paste delivers cleanly through driver.deliver and broadcasts.
        let delegateConfirmResult = await shell.confirmPendingMultilinePaste(stagedFromDelegate)
        guard case .written = delegateConfirmResult else {
            return XCTFail("Expected .written, got \(delegateConfirmResult)")
        }
        XCTAssertEqual(transport.immediatePayloads.count, 1)
        XCTAssertEqual(String(decoding: transport.immediatePayloads[0], as: UTF8.self), "git status\runame -a")
        XCTAssertEqual(siblingTransport.immediatePayloads.count, 1)
        XCTAssertEqual(String(decoding: siblingTransport.immediatePayloads[0], as: UTF8.self), "git status\runame -a")

        // 4. Single-line safe paste (delegate & ⌘V) delivers via unified pipeline without prompting.
        transport.resetWrites()
        siblingTransport.resetWrites()
        delegateStaged = nil
        let singleOutcome = await shell.submitPaste("echo hello\u{1b}[31m", mode: .interactive)
        guard case .delivered(.written) = singleOutcome else {
            return XCTFail("Expected single-line sanitized paste to deliver, got \(singleOutcome)")
        }
        XCTAssertNil(delegateStaged)
        XCTAssertEqual(String(decoding: transport.immediatePayloads[0], as: UTF8.self), "echo hello[31m")
        XCTAssertEqual(String(decoding: siblingTransport.immediatePayloads[0], as: UTF8.self), "echo hello[31m")

        // Drain previously queued stream events before testing async drag drop.
        _ = try await transport.nextImmediateWrite("drain delegate confirm write")
        _ = try await transport.nextImmediateWrite("drain single-line write")
        _ = try await siblingTransport.nextImmediateWrite("drain sibling delegate confirm write")
        _ = try await siblingTransport.nextImmediateWrite("drain sibling single-line write")

        // 5. Drag & drop path routes through unified paste pipeline + broadcasts.
        transport.resetWrites()
        siblingTransport.resetWrites()
        let dragResult = shell.performDroppedPaths([URL(fileURLWithPath: "/tmp/my file.txt")])
        XCTAssertTrue(dragResult)
        let dragWritten = try await transport.nextImmediateWrite("drag drop delivered via unified paste pipeline")
        XCTAssertEqual(String(decoding: dragWritten, as: UTF8.self), "'/tmp/my file.txt' ")
        let siblingDrag = try await siblingTransport.nextImmediateWrite("drag drop broadcast to sibling")
        XCTAssertEqual(String(decoding: siblingDrag, as: UTF8.self), "'/tmp/my file.txt' ")

        // 6. ReviewPaste uses the same unified pipeline, enforces bracketed paste, and NEVER broadcasts.
        transport.resetWrites()
        siblingTransport.resetWrites()
        let reviewTarget = try XCTUnwrap(core.writeTarget)
        let reviewReject = await WorkbenchReviewPaste.deliver("note 1\nnote 2", to: core, target: reviewTarget)
        XCTAssertEqual(reviewReject, .rejected(.bracketedPasteRequired))
        XCTAssertTrue(siblingTransport.immediatePayloads.isEmpty)
    }

    // MARK: - P1 #3: Broadcast Input Mirrors Ordinary Keys, Enter, IME Text & Paste

    func testBroadcastInputMirrorsOrdinaryKeysEnterIMETextAndPasteWithoutSiblingRecursion() async throws {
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
        primaryShell.bind(driver: primaryCore)
        siblingShell.bind(driver: siblingCore)

        // Bidirectional provider mirrors real split container; verifies zero recursion structurally.
        primaryShell.broadcastTargetsProvider = { [siblingShell] }
        siblingShell.broadcastTargetsProvider = { [primaryShell] }

        let window = NSWindow(contentRect: primaryShell.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = primaryShell
        XCTAssertTrue(window.makeFirstResponder(primaryShell))
        defer { window.close() }

        primaryTransport.resetWrites()
        siblingTransport.resetWrites()

        // 1. Ordinary ASCII key ('l', 's')
        let keyL = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            characters: "l",
            charactersIgnoringModifiers: "l",
            isARepeat: false,
            keyCode: UInt16(kVK_ANSI_L)
        ))
        let keyS = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            characters: "s",
            charactersIgnoringModifiers: "s",
            isARepeat: false,
            keyCode: UInt16(kVK_ANSI_S)
        ))
        // 2. Enter key
        let keyEnter = try XCTUnwrap(NSEvent.keyEvent(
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

        primaryShell.keyDown(with: keyL)
        primaryShell.keyDown(with: keyS)
        primaryShell.keyDown(with: keyEnter)
        // 3. Committed IME text
        primaryShell.insertText("中文", replacementRange: NSRange(location: NSNotFound, length: 0))

        await primaryCore.waitUntilParserIdle()
        await siblingCore.waitUntilParserIdle()

        let primaryWire = primaryTransport.writtenPayloads.map { String(decoding: $0, as: UTF8.self) }.joined()
        let siblingWire = siblingTransport.writtenPayloads.map { String(decoding: $0, as: UTF8.self) }.joined()
        XCTAssertEqual(primaryWire, "ls\r中文")
        XCTAssertEqual(siblingWire, "ls\r中文", "Ordinary keys, Enter, and IME text must all broadcast to sibling split pane")

        // 4. Paste broadcasts to sibling pane too without bouncing back to primary.
        primaryTransport.resetWrites()
        siblingTransport.resetWrites()
        let pasteOutcome = await primaryShell.submitPaste("echo synced", mode: .interactive)
        guard case .delivered(.written) = pasteOutcome else {
            return XCTFail("Expected paste .written, got \(pasteOutcome)")
        }
        XCTAssertEqual(primaryTransport.immediatePayloads.count, 1)
        XCTAssertEqual(siblingTransport.immediatePayloads.count, 1)
        XCTAssertEqual(String(decoding: primaryTransport.immediatePayloads[0], as: UTF8.self), "echo synced")
        XCTAssertEqual(String(decoding: siblingTransport.immediatePayloads[0], as: UTF8.self), "echo synced")
    }
}
