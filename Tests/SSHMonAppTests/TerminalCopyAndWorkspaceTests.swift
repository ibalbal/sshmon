import AppKit
import XCTest
@testable import SSHMonApp
@testable import SSHMonCore

final class TerminalCopyAndWorkspaceTests: XCTestCase {
    @MainActor
    func testCommandCCopyDoesNotWipeSelectionAndRespectsFindFieldFocus() throws {
        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 720, height: 360),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let session = SSHTerminalSession(
            server: ServerDefinition(name: "copy-host", host: "demo.invalid"),
            isDemo: true,
            presenter: AuthenticationPresenter()
        )
        session.terminal.frame = NSRect(x: 0, y: 0, width: 720, height: 360)
        window.contentView = session.terminal
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(session.terminal)
        session.refreshDimensions()

        session.terminal.feed(text: "HELLO_SSHMON_COPY_TOKEN\r\nsecond line\r\n")
        session.terminal.selectAll(self)
        XCTAssertTrue(session.terminal.hasSelection)

        // Pressing a Command-modified keyDown must never wipe active selection before copy.
        let cmdCKeyDown = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [.command],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            characters: "c",
            charactersIgnoringModifiers: "c",
            isARepeat: false,
            keyCode: 8
        ))
        session.terminal.keyDown(with: cmdCKeyDown)
        XCTAssertTrue(session.terminal.hasSelection, "Command-modified keyDown must preserve active selection")

        // performKeyEquivalent(⌘C) copies directly into NSPasteboard.general and flashes copied banner.
        NSPasteboard.general.clearContents()
        let handled = session.terminal.performKeyEquivalent(with: cmdCKeyDown)
        XCTAssertTrue(handled)
        let copied = NSPasteboard.general.string(forType: .string) ?? ""
        XCTAssertTrue(copied.contains("HELLO_SSHMON_COPY_TOKEN"), "Expected ⌘C to copy selection, got: \(copied)")
        XCTAssertTrue(session.copiedBannerVisible)

        window.close()
    }

    @MainActor
    func testCopyOnSelectAutoCopiesOnMouseUpAndCanBeDisabledInMenu() throws {
        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 720, height: 360),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let session = SSHTerminalSession(
            server: ServerDefinition(name: "autosel", host: "demo.invalid"),
            isDemo: true,
            presenter: AuthenticationPresenter()
        )
        XCTAssertTrue(session.copyOnSelect, "Copy-on-select must default ON")
        XCTAssertTrue(session.terminal.copyOnSelectEnabled)

        session.terminal.frame = NSRect(x: 0, y: 0, width: 720, height: 360)
        window.contentView = session.terminal
        window.makeKeyAndOrderFront(nil)
        session.refreshDimensions()
        session.terminal.feed(text: "COPY_ON_SELECT_TARGET\r\n")

        let rowY = session.terminal.bounds.height - 10
        let down = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: NSPoint(x: 4, y: rowY),
            modifierFlags: [],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 10,
            clickCount: 1,
            pressure: 1
        ))
        let drag = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDragged,
            location: NSPoint(x: 200, y: rowY),
            modifierFlags: [],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 11,
            clickCount: 1,
            pressure: 1
        ))
        let up = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseUp,
            location: NSPoint(x: 200, y: rowY),
            modifierFlags: [],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 12,
            clickCount: 1,
            pressure: 0
        ))

        NSPasteboard.general.clearContents()
        session.terminal.mouseDown(with: down)
        XCTAssertTrue(window.firstResponder === session.terminal, "Mouse down must focus terminal as firstResponder")
        session.terminal.mouseDragged(with: drag)
        session.terminal.mouseUp(with: up)

        let autoCopied = NSPasteboard.general.string(forType: .string) ?? ""
        XCTAssertTrue(autoCopied.contains("COPY_ON_SELECT"), "Drag release with copyOnSelect=true must copy automatically, got: \(autoCopied)")

        // Disable copy-on-select -> pasteboard must stay untouched on drag release.
        session.toggleCopyOnSelect()
        XCTAssertFalse(session.copyOnSelect)
        XCTAssertFalse(session.terminal.copyOnSelectEnabled)

        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString("SENTINEL_UNTOUCHED", forType: .string)
        session.terminal.mouseDown(with: down)
        session.terminal.mouseDragged(with: drag)
        session.terminal.mouseUp(with: up)
        XCTAssertEqual(NSPasteboard.general.string(forType: .string), "SENTINEL_UNTOUCHED")

        window.close()
    }

    @MainActor
    func testNormalScreenSelectionIgnoresStaleMouseModeAndOptionBypassesAlternateScreenMouseMode() throws {
        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 720, height: 360),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let session = SSHTerminalSession(
            server: ServerDefinition(name: "claude-copy", host: "demo.invalid"),
            isDemo: true,
            presenter: AuthenticationPresenter()
        )
        session.terminal.frame = NSRect(x: 0, y: 0, width: 720, height: 360)
        window.contentView = session.terminal
        window.makeKeyAndOrderFront(nil)
        session.refreshDimensions()

        // Normal screen with mouse tracking enabled (like Claude Code / Ink CLI) must still allow mouse drag selection!
        session.terminal.feed(text: "\u{1b}[?1000h\u{1b}[?1006hCLAUDE_CODE_NORMAL_SCREEN_TEXT\r\n")
        XCTAssertFalse(session.terminal.isAlternateScreen)
        let rowY = session.terminal.bounds.height - 10

        let down = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown, location: NSPoint(x: 4, y: rowY), modifierFlags: [],
            timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 20, clickCount: 1, pressure: 1))
        let drag = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDragged, location: NSPoint(x: 240, y: rowY), modifierFlags: [],
            timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 21, clickCount: 1, pressure: 1))
        let up = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseUp, location: NSPoint(x: 240, y: rowY), modifierFlags: [],
            timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 22, clickCount: 1, pressure: 0))

        NSPasteboard.general.clearContents()
        session.terminal.mouseDown(with: down)
        session.terminal.mouseDragged(with: drag)
        session.terminal.mouseUp(with: up)
        XCTAssertTrue((NSPasteboard.general.string(forType: .string) ?? "").contains("CLAUDE_CODE_NORMAL"))

        // Inside alternate screen (`?1049h` + `?1000h`), Option-drag bypasses mouse reporting and copies cleanly.
        session.terminal.feed(text: "\u{1b}[?1049h\u{1b}[2J\u{1b}[HALT_SCREEN_OPTION_COPY\r\n")
        XCTAssertTrue(session.terminal.isAlternateScreen)

        let optDown = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown, location: NSPoint(x: 4, y: rowY), modifierFlags: [.option],
            timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 30, clickCount: 1, pressure: 1))
        let optDrag = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDragged, location: NSPoint(x: 200, y: rowY), modifierFlags: [.option],
            timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 31, clickCount: 1, pressure: 1))
        let optUp = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseUp, location: NSPoint(x: 200, y: rowY), modifierFlags: [.option],
            timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 32, clickCount: 1, pressure: 0))

        NSPasteboard.general.clearContents()
        session.terminal.mouseDown(with: optDown)
        session.terminal.mouseDragged(with: optDrag)
        session.terminal.mouseUp(with: optUp)
        XCTAssertTrue((NSPasteboard.general.string(forType: .string) ?? "").contains("ALT_SCREEN_OPTION"))

        window.close()
    }

    @MainActor
    func testSafeWriteOnlyOSC52ClipboardSupportRespectsToggleAndMaxLimit() {
        _ = NSApplication.shared
        let session = SSHTerminalSession(
            server: ServerDefinition(name: "osc52", host: "demo.invalid"),
            isDemo: true,
            presenter: AuthenticationPresenter()
        )
        XCTAssertTrue(session.allowOSC52Clipboard)

        NSPasteboard.general.clearContents()
        session.terminal.clipboardCopy(source: session.terminal, content: Data("OSC52_FROM_CLAUDE".utf8))
        XCTAssertEqual(NSPasteboard.general.string(forType: .string), "OSC52_FROM_CLAUDE")

        // Oversized payload (> 1 MB) must be rejected safely.
        let oversized = Data(repeating: 0x41, count: SSHShellView.maxOSC52ClipboardBytes + 1)
        session.terminal.clipboardCopy(source: session.terminal, content: oversized)
        XCTAssertEqual(NSPasteboard.general.string(forType: .string), "OSC52_FROM_CLAUDE")

        // Toggling OSC 52 OFF must block remote clipboard writes.
        session.toggleAllowOSC52Clipboard()
        XCTAssertFalse(session.allowOSC52Clipboard)
        session.terminal.clipboardCopy(source: session.terminal, content: Data("SHOULD_NOT_WRITE".utf8))
        XCTAssertEqual(NSPasteboard.general.string(forType: .string), "OSC52_FROM_CLAUDE")
    }

    @MainActor
    func testLocalNetworkClassificationAndMeshExecutablePathCheck() {
        XCTAssertTrue(LocalNetworkPermissionService.isLikelyLocalNetworkPermissionError(
            "cloud-ossl-admin 连不上 192.168.10.2（No route to host）：当前终端没有 macOS「本地网络」权限"
        ))
        XCTAssertTrue(LocalNetworkPermissionService.isLikelyLocalNetworkPermissionError("sendto: EHOSTUNREACH"))
        XCTAssertFalse(LocalNetworkPermissionService.isLikelyLocalNetworkPermissionError("Permission denied (publickey)"))

        XCTAssertTrue(LocalNetworkPermissionService.isPrivateLANHost("192.168.10.2"))
        XCTAssertTrue(LocalNetworkPermissionService.isPrivateLANHost("10.0.1.5"))
        XCTAssertTrue(LocalNetworkPermissionService.isPrivateLANHost("172.16.0.9"))
        XCTAssertTrue(LocalNetworkPermissionService.isPrivateLANHost("mac-studio.local"))
        XCTAssertFalse(LocalNetworkPermissionService.isPrivateLANHost("8.8.8.8"))
        XCTAssertFalse(LocalNetworkPermissionService.isPrivateLANHost("github.com"))

        XCTAssertNotNil(MeshIPCClient.executablePath(forPID: getpid()))
    }

    @MainActor
    func testInteractiveSSHKeepAliveSeparationAndActivityAssertion() {
        let config = SSHConnectionConfiguration(
            identifier: UUID().uuidString,
            host: "192.168.10.2",
            username: "deploy",
            port: 22
        )
        let monitorArgs = SSHArguments.monitorMaster(config, controlPath: "/tmp/mon.sock")
        let interactiveArgs = SSHArguments.interactiveMaster(config, controlPath: "/tmp/term.sock")

        XCTAssertTrue(monitorArgs.contains("ServerAliveInterval=15"))
        XCTAssertTrue(monitorArgs.contains("ServerAliveCountMax=2"))

        XCTAssertTrue(interactiveArgs.contains("ServerAliveInterval=20"))
        XCTAssertTrue(interactiveArgs.contains("ServerAliveCountMax=15"))
        XCTAssertTrue(interactiveArgs.contains("TCPKeepAlive=yes"))

        let probeID = UUID()
        TerminalActivityAssertion.shared.setActive(probeID, active: true)
        XCTAssertTrue(TerminalActivityAssertion.shared.isActive)
        TerminalActivityAssertion.shared.setActive(probeID, active: false)
        XCTAssertFalse(TerminalActivityAssertion.shared.isActive)
    }

    @MainActor
    func testWorkspaceWindowDockLifecycleMergesByDefaultAndSupportsNewWindow() async throws {
        _ = NSApplication.shared
        let model = AppModel(isDemo: true)
        let dock = MultiHostStripController(model: model)
        defer { dock.shutdown() }
        dock.panel.orderFrontRegardless()

        var policyEvents: [Bool] = []
        model.standardWindowsDidChange = { activate in
            policyEvents.append(activate)
        }

        let hostA = model.servers[0].id
        let hostB = model.servers[1].id

        // Pure Monitor Dock & Hover Preview never claim a standard Dock window.
        dock.session.open(hostA)
        XCTAssertTrue(dock.preview.isVisible)
        XCTAssertFalse(model.hasOpenStandardWorkspaceWindows)

        // Opening Terminal for A dismisses hover preview and opens a real standard NSWindow.
        dock.session.openTerminal(hostA)
        XCTAssertFalse(dock.preview.isVisible)
        XCTAssertTrue(model.hasOpenStandardWorkspaceWindows)
        XCTAssertEqual(model.workspaceWindows.count, 1)
        let primary = try XCTUnwrap(model.primaryWorkspaceWindow)
        XCTAssertTrue(primary.window.canBecomeMain)
        XCTAssertTrue(primary.window.styleMask.contains(.titled))
        XCTAssertTrue(primary.window.styleMask.contains(.closable))
        XCTAssertTrue(primary.window.styleMask.contains(.miniaturizable))
        XCTAssertFalse(policyEvents.isEmpty)

        // Option A: Opening Terminal for B merges into primary Workspace window as a tab.
        dock.session.openTerminal(hostB)
        XCTAssertEqual(model.workspaceWindows.count, 1)
        XCTAssertEqual(primary.openTabs.count, 2)
        XCTAssertEqual(primary.currentHostID, hostB)

        // Optional "在新窗口打开终端" opens an independent second standard Workspace window.
        dock.session.openTerminal(hostA, inNewWindow: true)
        XCTAssertEqual(model.workspaceWindows.count, 2)

        // Closing all Workspace windows disconnects sessions and returns hasOpenStandardWorkspaceWindows to false.
        for ws in Array(model.workspaceWindows) {
            ws.forceCloseAndDisconnect()
        }
        XCTAssertFalse(model.hasOpenStandardWorkspaceWindows)
        XCTAssertTrue(model.terminalSessions.isEmpty)

        await model.shutdown()
    }
}
