import AppKit
import Foundation
import SwiftUI
@testable import SSHMonCore
import SSHMonTestSupport
@testable import SwiftTerm
import XCTest
@testable import SSHMonApp

extension MacLocalHostBindingTests {
    func testConfirmBarWritesOnlyTheFocusedPaneThatPresentedIt() async throws {
        _ = NSApplication.shared
        let primaryFixture = try await makeRealCoreForInputTests()
        let siblingFixture = try await makeRealCoreForInputTests()
        defer {
            Task { await primaryFixture.core.detach(); await siblingFixture.core.detach() }
            removeTemporaryDirectory(primaryFixture.tempDir)
            removeTemporaryDirectory(siblingFixture.tempDir)
        }
        let tab = try makeTwoPaneTab(primaryFixture: primaryFixture, siblingFixture: siblingFixture)
        let focused = try XCTUnwrap(tab.sibling)
        XCTAssertEqual(tab.container.focusedSessionID, focused.id)
        focused.terminal.bind(driver: siblingFixture.core)
        tab.primary.terminal.bind(driver: primaryFixture.core)

        let outcome = await focused.terminal.submitPaste("echo bar\necho pane", mode: .interactive)
        guard case .confirmationRequired = outcome else {
            return XCTFail("Expected the confirmation bar, got \(outcome)")
        }
        XCTAssertNotNil(focused.host.overlay.pendingMultilinePaste)
        try await clickConfirmationButton(titled: "粘贴", on: focused.host)
        XCTAssertTrue(
            focused.host.confirmMultilinePaste,
            "The 粘贴 button delivers this paste and leaves later confirmations enabled"
        )
        let delivery = await focused.host.pasteDelivery?.value
        guard case .written = try XCTUnwrap(delivery) else {
            return XCTFail("The 粘贴 button must deliver the paste the bar is showing")
        }
        XCTAssertTrue(primaryFixture.transport.immediatePayloads.isEmpty)
        XCTAssertEqual(siblingFixture.transport.immediatePayloads.count, 1)
        XCTAssertEqual(
            String(decoding: siblingFixture.transport.immediatePayloads[0], as: UTF8.self),
            "echo bar\recho pane"
        )
        XCTAssertNil(focused.host.overlay.pendingMultilinePaste)
    }

    func testBroadcastConfirmWritesCapturedTargetsThatRemainInTheGroup() async throws {
        _ = NSApplication.shared
        let primaryFixture = try await makeRealCoreForInputTests()
        let secondFixture = try await makeRealCoreForInputTests()
        let thirdFixture = try await makeRealCoreForInputTests()
        defer {
            Task {
                await primaryFixture.core.detach()
                await secondFixture.core.detach()
                await thirdFixture.core.detach()
            }
            removeTemporaryDirectory(primaryFixture.tempDir)
            removeTemporaryDirectory(secondFixture.tempDir)
            removeTemporaryDirectory(thirdFixture.tempDir)
        }
        let primary = makeLocalSession(appearance: primaryFixture.appearance, checkpoints: primaryFixture.checkpoints, directory: "/tmp/airtty-broadcast")
        var made: [LocalPTYSession] = []
        let fixtures = [secondFixture, thirdFixture]
        let tab = TerminalSplitContainer(
            id: TerminalTabID(),
            root: primary,
            make: { [unowned self] source, _ in
                let index = made.count
                let fixture = fixtures[index]
                let pane = self.makeLocalSession(
                    appearance: fixture.appearance,
                    checkpoints: fixture.checkpoints,
                    directory: source.workingDirectory
                )
                made.append(pane)
                return pane
            },
            install: { _ in },
            launch: { _, _ in },
            confirmation: MacTerminalCloseConfirmation(),
            closeTab: { _, _ in },
            changed: {}
        )
        let second = try XCTUnwrap(tab.split(axis: .horizontal))
        let third = try XCTUnwrap(tab.split(axis: .horizontal))
        XCTAssertEqual(tab.focusedSessionID, third.id)
        XCTAssertTrue(made[0] === second)
        XCTAssertTrue(made[1] === third)
        tab.setBroadcastInputEnabled(true)
        primary.terminal.bind(driver: primaryFixture.core)
        second.terminal.bind(driver: secondFixture.core)
        third.terminal.bind(driver: thirdFixture.core)

        let outcome = await third.terminal.submitPaste("echo all\necho three", mode: .interactive)
        guard case .confirmationRequired(let pending) = outcome else {
            return XCTFail("Expected confirmation, got \(outcome)")
        }
        XCTAssertEqual(pending.target, thirdFixture.core.writeTarget)
        let captured = Set(pending.broadcastTargets.map(\.sessionID))
        XCTAssertEqual(captured, Set([primaryFixture.core.id, secondFixture.core.id]))

        tab.removeSettledPane(second.id)
        XCTAssertNil(tab.session(for: second.id))
        third.host.confirmPendingMultilinePaste()
        let delivery = await third.host.pasteDelivery?.value
        guard case .written = try XCTUnwrap(delivery) else {
            return XCTFail("Expected the remaining panes to accept the paste")
        }
        XCTAssertEqual(payloads(of: thirdFixture.transport), ["echo all\recho three"])
        XCTAssertEqual(payloads(of: primaryFixture.transport), ["echo all\recho three"])
        XCTAssertTrue(secondFixture.transport.immediatePayloads.isEmpty, "A pane that left the group before confirm is not written")
    }

    func testFocusSwitchDuringConfirmationKeepsTheOriginalTarget() async throws {
        _ = NSApplication.shared
        let primaryFixture = try await makeRealCoreForInputTests()
        let siblingFixture = try await makeRealCoreForInputTests()
        defer {
            Task { await primaryFixture.core.detach(); await siblingFixture.core.detach() }
            removeTemporaryDirectory(primaryFixture.tempDir)
            removeTemporaryDirectory(siblingFixture.tempDir)
        }
        let tab = try makeTwoPaneTab(primaryFixture: primaryFixture, siblingFixture: siblingFixture)
        let focused = try XCTUnwrap(tab.sibling)
        focused.terminal.bind(driver: siblingFixture.core)
        tab.primary.terminal.bind(driver: primaryFixture.core)
        let outcome = await focused.terminal.submitPaste("echo stay\necho here", mode: .interactive)
        guard case .confirmationRequired(let pending) = outcome else {
            return XCTFail("Expected confirmation, got \(outcome)")
        }
        XCTAssertEqual(pending.target, siblingFixture.core.writeTarget)
        tab.container.focus(tab.primary.id)
        XCTAssertEqual(tab.container.focusedSessionID, tab.primary.id)
        focused.host.confirmPendingMultilinePaste()
        let delivery = await focused.host.pasteDelivery?.value
        guard case .written = try XCTUnwrap(delivery) else {
            return XCTFail("Expected the original pane to accept the paste")
        }
        XCTAssertEqual(payloads(of: siblingFixture.transport), ["echo stay\recho here"])
        XCTAssertTrue(primaryFixture.transport.immediatePayloads.isEmpty)
    }

    func testNewSplitDoesNotReceiveAPasteThatWasAlreadyWaiting() async throws {
        _ = NSApplication.shared
        let primaryFixture = try await makeRealCoreForInputTests()
        let secondFixture = try await makeRealCoreForInputTests()
        let thirdFixture = try await makeRealCoreForInputTests()
        defer {
            Task {
                await primaryFixture.core.detach()
                await secondFixture.core.detach()
                await thirdFixture.core.detach()
            }
            removeTemporaryDirectory(primaryFixture.tempDir)
            removeTemporaryDirectory(secondFixture.tempDir)
            removeTemporaryDirectory(thirdFixture.tempDir)
        }
        let primary = makeLocalSession(appearance: primaryFixture.appearance, checkpoints: primaryFixture.checkpoints, directory: "/tmp/airtty-new-split")
        var made: [LocalPTYSession] = []
        let fixtures = [secondFixture, thirdFixture]
        let tab = TerminalSplitContainer(
            id: TerminalTabID(),
            root: primary,
            make: { [unowned self] source, _ in
                let fixture = fixtures[made.count]
                let pane = self.makeLocalSession(
                    appearance: fixture.appearance,
                    checkpoints: fixture.checkpoints,
                    directory: source.workingDirectory
                )
                made.append(pane)
                return pane
            },
            install: { _ in },
            launch: { _, _ in },
            confirmation: MacTerminalCloseConfirmation(),
            closeTab: { _, _ in },
            changed: {}
        )
        let second = try XCTUnwrap(tab.split(axis: .horizontal))
        second.terminal.bind(driver: secondFixture.core)
        primary.terminal.bind(driver: primaryFixture.core)
        let outcome = await second.terminal.submitPaste("echo before\necho split", mode: .interactive)
        guard case .confirmationRequired(let pending) = outcome else {
            return XCTFail("Expected confirmation, got \(outcome)")
        }
        XCTAssertEqual(pending.target, secondFixture.core.writeTarget)
        let third = try XCTUnwrap(tab.split(axis: .horizontal))
        XCTAssertEqual(tab.focusedSessionID, third.id)
        third.terminal.bind(driver: thirdFixture.core)
        XCTAssertEqual(second.host.overlay.pendingMultilinePaste?.target, pending.target)
        second.host.confirmPendingMultilinePaste()
        let delivery = await second.host.pasteDelivery?.value
        guard case .written = try XCTUnwrap(delivery) else {
            return XCTFail("Expected the pane that presented the confirmation to accept the paste")
        }
        XCTAssertEqual(payloads(of: secondFixture.transport), ["echo before\recho split"])
        XCTAssertTrue(primaryFixture.transport.immediatePayloads.isEmpty)
        XCTAssertTrue(thirdFixture.transport.immediatePayloads.isEmpty)
    }

    func testSSHCoreReplacementAndRevokeDropPendingPasteAndOSC52() async throws {
        _ = NSApplication.shared
        let session = SSHTerminalSession(
            server: ServerDefinition(name: "host-binding", host: "demo.invalid", username: "deploy"),
            isDemo: true,
            appearanceStore: makeTestAppearanceStore()
        )
        defer { session.stop() }
        let clipboard = InMemoryTerminalClipboard()
        session.terminal.clipboard = clipboard
        session.terminal.osc52Policy = .confirmToast
        session.showPreview()
        try await waitForAirTTYTerminalState("demo core writable") { session.core?.writeTarget != nil }
        let firstTarget = try XCTUnwrap(session.core?.writeTarget)
        session.host.stageMultilinePaste(
            MacTerminalPastePipeline.makePendingPaste(sanitized: "echo ssh\necho old", target: firstTarget)
        )
        session.terminal.handleOSC52ClipboardCopy(content: Data("ssh-old-secret".utf8))
        let firstOSC52ID = try XCTUnwrap(session.host.overlay.pendingOSC52Clipboard?.id)

        session.status = .ended
        session.showPreview()
        XCTAssertNil(session.host.overlay.pendingMultilinePaste, "Replacing the SSH core drops the paste staged for the previous core")
        XCTAssertNil(session.host.overlay.pendingOSC52Clipboard, "Replacing the SSH core drops the OSC 52 request")
        session.host.confirmPendingOSC52Clipboard(id: firstOSC52ID)
        XCTAssertNil(clipboard.string(forType: .string))

        try await waitForAirTTYTerminalState("replacement demo core writable") { session.core?.writeTarget != nil }
        let replacementTarget = try XCTUnwrap(session.core?.writeTarget)
        session.host.stageMultilinePaste(
            MacTerminalPastePipeline.makePendingPaste(sanitized: "echo ssh\necho gone", target: replacementTarget)
        )
        session.terminal.handleOSC52ClipboardCopy(content: Data("ssh-unbind-secret".utf8))
        let secondOSC52ID = try XCTUnwrap(session.host.overlay.pendingOSC52Clipboard?.id)
        session.revokeRenderAccessAndUnbind()
        XCTAssertNil(session.host.overlay.pendingMultilinePaste)
        XCTAssertNil(session.host.overlay.pendingOSC52Clipboard)
        session.host.confirmPendingOSC52Clipboard(id: secondOSC52ID)
        XCTAssertNil(clipboard.string(forType: .string), "An OSC 52 request from a detached SSH session must not reach the clipboard")
    }

    private struct TwoPaneTab {
        let container: TerminalSplitContainer<LocalPTYSession>
        let primary: LocalPTYSession
        let sibling: LocalPTYSession
    }

    private func makeTwoPaneTab(
        primaryFixture: (core: TerminalSessionCore, transport: ControlledTerminalPTYTransport, appearance: TerminalAppearanceStore, checkpoints: TerminalCheckpointStore, tempDir: URL),
        siblingFixture: (core: TerminalSessionCore, transport: ControlledTerminalPTYTransport, appearance: TerminalAppearanceStore, checkpoints: TerminalCheckpointStore, tempDir: URL)
    ) throws -> TwoPaneTab {
        let primary = makeLocalSession(
            appearance: primaryFixture.appearance,
            checkpoints: primaryFixture.checkpoints,
            directory: "/tmp/airtty-primary"
        )
        var sibling: LocalPTYSession?
        let container = TerminalSplitContainer(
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
        _ = try XCTUnwrap(container.split(axis: .horizontal))
        return TwoPaneTab(container: container, primary: primary, sibling: try XCTUnwrap(sibling))
    }

    private func payloads(of transport: ControlledTerminalPTYTransport) -> [String] {
        transport.immediatePayloads.map { String(decoding: $0, as: UTF8.self) }
    }

    /// The confirmation bar reads `overlay.pendingMultilinePaste` and presents 粘贴,
    /// 粘贴且不再提示, then 取消. On this macOS those SwiftUI buttons are not `NSButton`s;
    /// the installed controls are the bar's key-view proxies, in that same left-to-right order.
    private func clickConfirmationButton(titled title: String, on host: MacTerminalHostBinding) async throws {
        let slot = TerminalMultilinePasteSlot(
            host: host,
            isDark: true,
            secondary: .secondary,
            mint: Color(red: 0.2, green: 0.7, blue: 0.45),
            lineSeparator: Color(white: 0.5)
        )
        let controller = NSHostingController(rootView: slot)
        let hosting = controller.view
        let fitting = hosting.fittingSize
        let width = max(fitting.width, 320)
        let height = max(fitting.height, 44)
        hosting.frame = NSRect(x: 0, y: 0, width: width, height: height)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: width, height: height),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentViewController = controller
        window.setContentSize(NSSize(width: width, height: height))
        window.makeKeyAndOrderFront(nil)
        for _ in 0..<8 {
            window.layoutIfNeeded()
            hosting.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            if Self.activateConfirmationControl(titled: title, in: hosting) {
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    DispatchQueue.main.async { continuation.resume() }
                }
                if host.overlay.pendingMultilinePaste == nil {
                    window.close()
                    return
                }
            }
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                DispatchQueue.main.async { continuation.resume() }
            }
        }
        XCTFail("The confirmation bar must present \(title) from pendingMultilinePaste\n\(Self.describe(hosting))")
        window.close()
    }

    /// `true` when the named control was activated. An AppKit button wins when this OS bridges one.
    /// Otherwise the bar's own key-view proxies are clicked in the slot's button order.
    private static func activateConfirmationControl(titled title: String, in hosting: NSView) -> Bool {
        if let button = button(titled: title, in: hosting) {
            button.performClick(nil)
            return true
        }
        let proxies = confirmationProxies(in: hosting)
        let order = ["粘贴", "粘贴且不再提示", "取消"]
        guard proxies.count == order.count, let index = order.firstIndex(of: title) else { return false }
        let proxy = proxies[index]
        let rings = focusRings(in: hosting).filter {
            abs($0.frame.minX - proxy.frame.minX) < 1 && abs($0.frame.width - proxy.frame.width) < 1
        }
        for control in rings + [proxy] {
            click(control, through: hosting)
        }
        return true
    }

    private static func confirmationProxies(in hosting: NSView) -> [NSView] {
        views(in: hosting, whoseClassContains: "KeyViewProxy").sorted { $0.frame.minX < $1.frame.minX }
    }

    private static func focusRings(in hosting: NSView) -> [NSView] {
        views(in: hosting, whoseClassContains: "FocusRing")
    }

    private static func views(in view: NSView, whoseClassContains fragment: String) -> [NSView] {
        var found: [NSView] = []
        if String(describing: type(of: view)).contains(fragment) { found.append(view) }
        for child in view.subviews {
            found.append(contentsOf: views(in: child, whoseClassContains: fragment))
        }
        return found
    }

    private static func click(_ control: NSView, through hosting: NSView) {
        guard let window = hosting.window ?? control.window else { return }
        let center = control.convert(NSPoint(x: control.bounds.midX, y: control.bounds.midY), to: nil)
        func mouse(_ type: NSEvent.EventType) -> NSEvent? {
            NSEvent.mouseEvent(
                with: type,
                location: center,
                modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber,
                context: nil,
                eventNumber: 1,
                clickCount: 1,
                pressure: 1
            )
        }
        guard let down = mouse(.leftMouseDown), let up = mouse(.leftMouseUp) else { return }
        window.sendEvent(down)
        window.sendEvent(up)
        hosting.mouseDown(with: down)
        hosting.mouseUp(with: up)
    }

    private static func button(titled title: String, in view: NSView) -> NSButton? {
        if let button = view as? NSButton, labels(of: button).contains(title) {
            return button
        }
        for child in view.subviews {
            if let found = button(titled: title, in: child) { return found }
        }
        return nil
    }

    private static func labels(of button: NSButton) -> [String] {
        [button.title, button.attributedTitle.string, button.accessibilityLabel() ?? ""]
    }

    private static func describe(_ view: NSView, indent: String = "") -> String {
        let role = String(describing: view.accessibilityRole())
        let label = view.accessibilityLabel() ?? ""
        var line = "\(indent)\(type(of: view)) frame=\(view.frame) role=\(role) label=\(label)"
        if let button = view as? NSButton {
            line += " titles=\(labels(of: button))"
        }
        return ([line] + view.subviews.map { describe($0, indent: indent + "  ") }).joined(separator: "\n")
    }
}
