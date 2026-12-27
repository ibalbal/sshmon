import AppKit
import Foundation
@testable import SSHMonCore
import SSHMonTestSupport
@testable import SwiftTerm
import XCTest
@testable import SSHMonApp

/// Local "This Mac" tabs must present the same host behaviors as SSH tabs.
/// The confirmation, refusal, copy feedback and copy-on-select toggle are user-visible
/// state on the shared host, not a second wiring of `SSHShellView` callbacks.
@MainActor
final class MacLocalHostBindingTests: XCTestCase {

    func testLocalMultilinePasteConfirmsIntoCurrentPaneOnlyAndCancelWritesNothing() async throws {
        _ = NSApplication.shared
        let primaryFixture = try await makeRealCoreForInputTests()
        let siblingFixture = try await makeRealCoreForInputTests()
        defer {
            Task { await primaryFixture.core.detach(); await siblingFixture.core.detach() }
            removeTemporaryDirectory(primaryFixture.tempDir)
            removeTemporaryDirectory(siblingFixture.tempDir)
        }

        let primary = makeLocalSession(appearance: primaryFixture.appearance, checkpoints: primaryFixture.checkpoints, directory: "/tmp/airtty-primary")
        var sibling: LocalPTYSession?
        let tab = TerminalSplitContainer(
            id: TerminalTabID(),
            root: primary,
            make: { [unowned self] source, _ in
                let pane = self.makeLocalSession(
                    appearance: siblingFixture.appearance,
                    checkpoints: siblingFixture.checkpoints,
                    directory: source.workingDirectory
                )
                sibling = pane
                return pane
            },
            install: { _ in },
            launch: { _, _ in },
            confirmation: MacTerminalCloseConfirmation(),
            closeTab: { _, _ in },
            changed: {}
        )
        let focused = try XCTUnwrap(tab.split(axis: .horizontal))
        XCTAssertTrue(sibling === focused)
        XCTAssertEqual(tab.focusedSessionID, focused.id)
        XCTAssertEqual(tab.paneCount, 2)
        XCTAssertFalse(tab.isBroadcastInputEnabled)

        primary.terminal.bind(driver: primaryFixture.core)
        focused.terminal.bind(driver: siblingFixture.core)
        primary.terminal.clipboard = InMemoryTerminalClipboard()
        focused.terminal.clipboard = InMemoryTerminalClipboard()

        let outcome = await focused.terminal.submitPaste("echo one\necho two\necho three", mode: .interactive)
        guard case .confirmationRequired(let pending) = outcome else {
            return XCTFail("Expected confirmation, got \(outcome)")
        }
        XCTAssertEqual(focused.host.overlay.pendingMultilinePaste, pending)
        XCTAssertEqual(pending.lineCount, 3)
        XCTAssertEqual(pending.target, siblingFixture.core.writeTarget)
        XCTAssertTrue(pending.broadcastTargets.isEmpty, "Broadcast is off, so the confirmation is bound to the focused pane only")
        XCTAssertTrue(primaryFixture.transport.immediatePayloads.isEmpty)
        XCTAssertTrue(siblingFixture.transport.immediatePayloads.isEmpty)

        focused.host.confirmPendingMultilinePaste()
        let delivery = await focused.host.pasteDelivery?.value
        let delivered = try XCTUnwrap(delivery)
        guard case .written = delivered else {
            return XCTFail("Expected the confirmed paste to be written, got \(delivered)")
        }
        XCTAssertTrue(primaryFixture.transport.immediatePayloads.isEmpty, "A confirmed paste writes only the focused pane")
        XCTAssertEqual(siblingFixture.transport.immediatePayloads.count, 1)
        XCTAssertEqual(
            String(decoding: siblingFixture.transport.immediatePayloads[0], as: UTF8.self),
            "echo one\recho two\recho three"
        )
        XCTAssertNil(focused.host.overlay.pendingMultilinePaste)

        siblingFixture.transport.resetWrites()
        let second = await focused.terminal.submitPaste("echo no\necho write", mode: .interactive)
        guard case .confirmationRequired = second else {
            return XCTFail("Expected a second confirmation, got \(second)")
        }
        XCTAssertNotNil(focused.host.overlay.pendingMultilinePaste)
        focused.host.cancelPendingMultilinePaste()
        XCTAssertNil(focused.host.overlay.pendingMultilinePaste)
        XCTAssertTrue(primaryFixture.transport.immediatePayloads.isEmpty, "Cancel writes nothing")
        XCTAssertTrue(siblingFixture.transport.immediatePayloads.isEmpty)
    }

    func testLocalPasteRefusalReachesVisibleStatus() async throws {
        _ = NSApplication.shared
        let session = makeLocalSession(
            appearance: makeTestAppearanceStore(),
            checkpoints: TerminalCheckpointStore(directory: FileManager.default.temporaryDirectory),
            directory: "/tmp"
        )
        let outcome = await session.terminal.submitPaste("echo a\necho b", mode: .interactive)
        XCTAssertEqual(outcome, .delivered(.rejected(.closed)))
        XCTAssertNil(session.host.overlay.pendingMultilinePaste)
        let message = try XCTUnwrap(session.host.overlay.statusToastMessage)
        XCTAssertFalse(message.isEmpty)
    }

    func testLocalCopyFeedbackAndCopyOnSelectToggleTakeEffect() async throws {
        _ = NSApplication.shared
        let appearance = makeTestAppearanceStore()
        let session = makeLocalSession(
            appearance: appearance,
            checkpoints: TerminalCheckpointStore(directory: FileManager.default.temporaryDirectory),
            directory: "/tmp/airtty-cwd"
        )
        let clipboard = InMemoryTerminalClipboard()
        session.terminal.clipboard = clipboard

        let item = NSMenuItem()
        item.representedObject = "https://example.com/copied"
        session.terminal.contextCopyLink(item)
        XCTAssertEqual(clipboard.string(forType: .string), "https://example.com/copied")
        XCTAssertTrue(session.host.overlay.copiedBannerVisible)

        let before = session.terminal.copyOnSelectEnabled
        session.terminal.contextToggleCopyOnSelect(nil)
        XCTAssertEqual(session.terminal.copyOnSelectEnabled, !before)
        XCTAssertEqual(session.host.copyOnSelect, !before)
        XCTAssertEqual(
            SSHTerminalAppearance.preferredCopyOnSelect(defaults: appearance.defaults),
            !before,
            "The toggle must persist, not only flip the view flag"
        )
        XCTAssertEqual(session.terminal.currentDirectoryProvider?(), "/tmp/airtty-cwd")

        session.terminal.windowKeyFocusChanged?(true)
        XCTAssertTrue(session.host.inputFocused)
        session.terminal.windowKeyFocusChanged?(false)
        XCTAssertFalse(session.host.inputFocused)
    }

    func testTurningOffMultilineConfirmationLeavesPastesAlreadyWaiting() async throws {
        _ = NSApplication.shared
        let primaryFixture = try await makeRealCoreForInputTests()
        let siblingFixture = try await makeRealCoreForInputTests()
        let otherTabFixture = try await makeRealCoreForInputTests()
        defer {
            Task {
                await primaryFixture.core.detach()
                await siblingFixture.core.detach()
                await otherTabFixture.core.detach()
            }
            removeTemporaryDirectory(primaryFixture.tempDir)
            removeTemporaryDirectory(siblingFixture.tempDir)
            removeTemporaryDirectory(otherTabFixture.tempDir)
        }

        let sharedAppearance = primaryFixture.appearance
        let primary = makeLocalSession(
            appearance: sharedAppearance,
            checkpoints: primaryFixture.checkpoints,
            directory: "/tmp/airtty-primary"
        )
        var sibling: LocalPTYSession?
        let tab = TerminalSplitContainer(
            id: TerminalTabID(),
            root: primary,
            make: { [unowned self] source, _ in
                let pane = self.makeLocalSession(
                    appearance: sharedAppearance,
                    checkpoints: siblingFixture.checkpoints,
                    directory: source.workingDirectory
                )
                sibling = pane
                return pane
            },
            install: { _ in },
            launch: { _, _ in },
            confirmation: MacTerminalCloseConfirmation(),
            closeTab: { _, _ in },
            changed: {}
        )
        let focused = try XCTUnwrap(tab.split(axis: .horizontal))
        XCTAssertTrue(sibling === focused)
        let otherTab = makeLocalSession(
            appearance: sharedAppearance,
            checkpoints: otherTabFixture.checkpoints,
            directory: "/tmp/airtty-other-tab"
        )
        primary.terminal.bind(driver: primaryFixture.core)
        focused.terminal.bind(driver: siblingFixture.core)
        otherTab.terminal.bind(driver: otherTabFixture.core)

        let focusedOutcome = await focused.terminal.submitPaste("echo keep\necho me", mode: .interactive)
        guard case .confirmationRequired = focusedOutcome else {
            return XCTFail("Expected confirmation, got \(focusedOutcome)")
        }
        let otherOutcome = await otherTab.terminal.submitPaste("echo other\necho tab", mode: .interactive)
        guard case .confirmationRequired = otherOutcome else {
            return XCTFail("Expected the other tab to stage a confirmation, got \(otherOutcome)")
        }
        let focusedWaiting = try XCTUnwrap(focused.host.overlay.pendingMultilinePaste)
        let otherWaiting = try XCTUnwrap(otherTab.host.overlay.pendingMultilinePaste)

        primary.host.toggleConfirmMultilinePaste()
        XCTAssertFalse(primary.host.confirmMultilinePaste)
        XCTAssertFalse(focused.host.confirmMultilinePaste)
        XCTAssertFalse(focused.terminal.confirmMultilinePasteEnabled)
        XCTAssertEqual(focused.host.overlay.pendingMultilinePaste, focusedWaiting, "Closing the preference must not dismiss a confirmation that is already showing")
        XCTAssertEqual(otherTab.host.overlay.pendingMultilinePaste, otherWaiting, "Another tab's open confirmation stays until that tab confirms or cancels")
        try await waitForAirTTYTerminalState("other tab adopts the saved preference") {
            otherTab.host.confirmMultilinePaste == false && otherTab.terminal.confirmMultilinePasteEnabled == false
        }

        otherTab.host.cancelPendingMultilinePaste()
        XCTAssertNil(otherTab.host.overlay.pendingMultilinePaste)
        XCTAssertEqual(focused.host.overlay.pendingMultilinePaste, focusedWaiting)
        XCTAssertTrue(otherTabFixture.transport.immediatePayloads.isEmpty)

        focused.host.confirmPendingMultilinePaste()
        let delivery = await focused.host.pasteDelivery?.value
        guard case .written = try XCTUnwrap(delivery) else {
            return XCTFail("The confirmation that was already showing can still be confirmed")
        }
        XCTAssertEqual(siblingFixture.transport.immediatePayloads.count, 1)
        XCTAssertTrue(primaryFixture.transport.immediatePayloads.isEmpty)
        XCTAssertTrue(otherTabFixture.transport.immediatePayloads.isEmpty)

        let later = await focused.terminal.submitPaste("echo later\necho paste", mode: .interactive)
        guard case .delivered(let laterResult) = later, case .written = laterResult else {
            return XCTFail("A paste started after the preference is off must not ask again, got \(later)")
        }
        XCTAssertNil(focused.host.overlay.pendingMultilinePaste)
        XCTAssertEqual(siblingFixture.transport.immediatePayloads.count, 2)
    }

    func testUnbindAndCoreReplacementDropPendingPasteAndOSC52() async throws {
        _ = NSApplication.shared
        let session = makeLocalSession(
            appearance: makeTestAppearanceStore(),
            checkpoints: TerminalCheckpointStore(directory: FileManager.default.temporaryDirectory),
            directory: "/tmp/airtty-unbind"
        )
        let clipboard = InMemoryTerminalClipboard()
        session.terminal.clipboard = clipboard
        session.terminal.osc52Policy = .confirmToast
        session.controller.startCustomTransport(
            DemoTerminalPTYTransport(scenario: .localPreview(directory: "/tmp/airtty-unbind")),
            hostingResolver: DemoTerminalHostingResolver()
        )
        try await waitForAirTTYTerminalState("first local core writable") {
            session.core?.writeTarget != nil
        }
        let firstTarget = try XCTUnwrap(session.core?.writeTarget)
        session.host.stageMultilinePaste(
            MacTerminalPastePipeline.makePendingPaste(sanitized: "echo old\necho core", target: firstTarget)
        )
        session.terminal.handleOSC52ClipboardCopy(content: Data("old-clipboard-secret".utf8))
        XCTAssertNotNil(session.host.overlay.pendingMultilinePaste)
        let firstOSC52ID = try XCTUnwrap(session.host.overlay.pendingOSC52Clipboard?.id)
        XCTAssertEqual(session.host.overlay.pendingOSC52Clipboard?.text, "old-clipboard-secret")

        session.controller.startCustomTransport(
            DemoTerminalPTYTransport(scenario: .localPreview(directory: "/tmp/airtty-unbind-next")),
            hostingResolver: DemoTerminalHostingResolver()
        )
        XCTAssertNil(session.host.overlay.pendingMultilinePaste, "Replacing the core drops the paste staged for the previous core")
        XCTAssertNil(session.host.overlay.pendingOSC52Clipboard, "Replacing the core drops the OSC 52 request")
        session.host.confirmPendingOSC52Clipboard(id: firstOSC52ID)
        XCTAssertNil(clipboard.string(forType: .string))

        try await waitForAirTTYTerminalState("replacement core writable") {
            session.core?.writeTarget != nil
        }
        let replacementTarget = try XCTUnwrap(session.core?.writeTarget)
        session.host.stageMultilinePaste(
            MacTerminalPastePipeline.makePendingPaste(sanitized: "echo gone\necho away", target: replacementTarget)
        )
        session.terminal.handleOSC52ClipboardCopy(content: Data("unbind-clipboard-secret".utf8))
        let secondOSC52ID = try XCTUnwrap(session.host.overlay.pendingOSC52Clipboard?.id)

        session.revokeRenderAccessAndUnbind()
        XCTAssertNil(session.host.overlay.pendingMultilinePaste)
        XCTAssertNil(session.host.overlay.pendingOSC52Clipboard)
        session.host.confirmPendingOSC52Clipboard(id: secondOSC52ID)
        XCTAssertNil(clipboard.string(forType: .string), "An OSC 52 request from a detached session must not reach the clipboard")
    }

    func makeLocalSession(
        appearance: TerminalAppearanceStore,
        checkpoints: TerminalCheckpointStore,
        directory: String
    ) -> LocalPTYSession {
        LocalPTYSession(
            request: WorkbenchLaunchRequest(
                nodeID: WorkbenchNodeItem.localMacNodeID,
                directory: directory,
                preset: .loginShell,
                customCommand: ""
            ),
            isDemo: false,
            isDark: true,
            defaults: appearance.defaults,
            appearanceStore: appearance,
            connectionService: nil,
            localPTYLauncher: nil,
            checkpoints: checkpoints
        )
    }
}
