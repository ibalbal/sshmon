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
        let other = try XCTUnwrap(tab.split(axis: .horizontal))
        XCTAssertTrue(sibling === other)
        XCTAssertEqual(tab.paneCount, 2)
        XCTAssertFalse(tab.isBroadcastInputEnabled)

        primary.terminal.bind(driver: primaryFixture.core)
        other.terminal.bind(driver: siblingFixture.core)
        primary.terminal.clipboard = InMemoryTerminalClipboard()
        other.terminal.clipboard = InMemoryTerminalClipboard()

        let outcome = await primary.terminal.submitPaste("echo one\necho two\necho three", mode: .interactive)
        guard case .confirmationRequired(let pending) = outcome else {
            return XCTFail("Expected confirmation, got \(outcome)")
        }
        XCTAssertEqual(primary.host.overlay.pendingMultilinePaste, pending)
        XCTAssertEqual(pending.lineCount, 3)
        XCTAssertEqual(pending.target, primaryFixture.core.writeTarget)
        XCTAssertTrue(pending.broadcastTargets.isEmpty, "Broadcast is off, so the confirmation is bound to the focused pane only")
        XCTAssertTrue(primaryFixture.transport.immediatePayloads.isEmpty)
        XCTAssertTrue(siblingFixture.transport.immediatePayloads.isEmpty)

        primary.confirmPendingMultilinePaste()
        let delivery = await primary.host.pasteDelivery?.value
        let delivered = try XCTUnwrap(delivery)
        guard case .written = delivered else {
            return XCTFail("Expected the confirmed paste to be written, got \(delivered)")
        }
        XCTAssertEqual(primaryFixture.transport.immediatePayloads.count, 1)
        XCTAssertEqual(
            String(decoding: primaryFixture.transport.immediatePayloads[0], as: UTF8.self),
            "echo one\recho two\recho three"
        )
        XCTAssertTrue(siblingFixture.transport.immediatePayloads.isEmpty, "A confirmed paste writes only the focused pane")
        XCTAssertNil(primary.host.overlay.pendingMultilinePaste)

        primaryFixture.transport.resetWrites()
        let second = await primary.terminal.submitPaste("echo no\necho write", mode: .interactive)
        guard case .confirmationRequired = second else {
            return XCTFail("Expected a second confirmation, got \(second)")
        }
        XCTAssertNotNil(primary.host.overlay.pendingMultilinePaste)
        primary.cancelPendingMultilinePaste()
        XCTAssertNil(primary.host.overlay.pendingMultilinePaste)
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

    private func makeLocalSession(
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
