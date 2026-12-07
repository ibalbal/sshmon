import AppKit
import XCTest
@testable import SSHMonApp
@testable import SSHMonCore
@testable import SSHMonSSHMac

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
        window.isReleasedWhenClosed = false
        let session = SSHTerminalSession(
            server: ServerDefinition(name: "copy-host", host: "demo.invalid"),
            isDemo: true,
            presenter: AuthenticationPresenter()
        )
        let clipboard = session.useInMemoryClipboardForTesting()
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

        // performKeyEquivalent(⌘C) copies into the injected terminal clipboard and flashes copied banner.
        clipboard.clearContents()
        let handled = session.terminal.performKeyEquivalent(with: cmdCKeyDown)
        XCTAssertTrue(handled)
        let copied = clipboard.string(forType: .string) ?? ""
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
        window.isReleasedWhenClosed = false
        let session = SSHTerminalSession(
            server: ServerDefinition(name: "autosel", host: "demo.invalid"),
            isDemo: true,
            presenter: AuthenticationPresenter()
        )
        let clipboard = session.useInMemoryClipboardForTesting()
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

        clipboard.clearContents()
        session.terminal.mouseDown(with: down)
        XCTAssertTrue(window.firstResponder === session.terminal, "Mouse down must focus terminal as firstResponder")
        session.terminal.mouseDragged(with: drag)
        session.terminal.mouseUp(with: up)

        let autoCopied = clipboard.string(forType: .string) ?? ""
        XCTAssertTrue(autoCopied.contains("COPY_ON_SELECT"), "Drag release with copyOnSelect=true must copy automatically, got: \(autoCopied)")

        // Disable copy-on-select -> pasteboard must stay untouched on drag release.
        session.toggleCopyOnSelect()
        XCTAssertFalse(session.copyOnSelect)
        XCTAssertFalse(session.terminal.copyOnSelectEnabled)

        clipboard.clearContents()
        clipboard.setString("SENTINEL_UNTOUCHED", forType: .string)
        session.terminal.mouseDown(with: down)
        session.terminal.mouseDragged(with: drag)
        session.terminal.mouseUp(with: up)
        XCTAssertEqual(clipboard.string(forType: .string), "SENTINEL_UNTOUCHED")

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
        window.isReleasedWhenClosed = false
        let session = SSHTerminalSession(
            server: ServerDefinition(name: "claude-copy", host: "demo.invalid"),
            isDemo: true,
            presenter: AuthenticationPresenter()
        )
        let clipboard = session.useInMemoryClipboardForTesting()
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

        clipboard.clearContents()
        session.terminal.mouseDown(with: down)
        session.terminal.mouseDragged(with: drag)
        session.terminal.mouseUp(with: up)
        XCTAssertTrue((clipboard.string(forType: .string) ?? "").contains("CLAUDE_CODE_NORMAL"))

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

        clipboard.clearContents()
        session.terminal.mouseDown(with: optDown)
        session.terminal.mouseDragged(with: optDrag)
        session.terminal.mouseUp(with: optUp)
        XCTAssertTrue((clipboard.string(forType: .string) ?? "").contains("ALT_SCREEN_OPTION"))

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
        let clipboard = session.useInMemoryClipboardForTesting()
        XCTAssertTrue(session.allowOSC52Clipboard)

        clipboard.clearContents()
        session.terminal.clipboardCopy(source: session.terminal, content: Data("OSC52_FROM_CLAUDE".utf8))
        XCTAssertEqual(clipboard.string(forType: .string), "OSC52_FROM_CLAUDE")

        // Oversized payload (> 1 MB) must be rejected safely.
        let oversized = Data(repeating: 0x41, count: SSHShellView.maxOSC52ClipboardBytes + 1)
        session.terminal.clipboardCopy(source: session.terminal, content: oversized)
        XCTAssertEqual(clipboard.string(forType: .string), "OSC52_FROM_CLAUDE")

        // Toggling OSC 52 OFF must block remote clipboard writes.
        session.toggleAllowOSC52Clipboard()
        XCTAssertFalse(session.allowOSC52Clipboard)
        session.terminal.clipboardCopy(source: session.terminal, content: Data("SHOULD_NOT_WRITE".utf8))
        XCTAssertEqual(clipboard.string(forType: .string), "OSC52_FROM_CLAUDE")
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
        dock.revealDrawer(focus: false, animated: false)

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

        // Opening Terminal for A dismisses hover preview and opens unified WorkbenchWindow.
        dock.session.openTerminal(hostA)
        XCTAssertFalse(dock.preview.isVisible)
        XCTAssertTrue(model.hasOpenStandardWorkspaceWindows)
        XCTAssertTrue(model.workspaceWindows.isEmpty)
        XCTAssertEqual(model.workbenchWindows.count, 1)
        let primary = try XCTUnwrap(model.workbenchWindowController)
        XCTAssertTrue(primary.window.canBecomeMain)
        XCTAssertTrue(primary.window.styleMask.contains(.titled))
        XCTAssertTrue(primary.window.styleMask.contains(.closable))
        XCTAssertTrue(primary.window.styleMask.contains(.miniaturizable))
        XCTAssertFalse(policyEvents.isEmpty)

        // Opening Terminal for B merges into primary WorkbenchWindow without spawning a second window.
        dock.session.openTerminal(hostB)
        XCTAssertEqual(model.workbenchWindows.count, 1)
        XCTAssertEqual(model.terminalSessions.count, 2)
        XCTAssertEqual(primary.state.selectedNodeID, hostB)

        // Optional "在新窗口打开终端" opens an independent second WorkbenchWindow.
        dock.session.openTerminal(hostA, inNewWindow: true)
        XCTAssertEqual(model.workbenchWindows.count, 2)

        // Closing all Workbench windows detaches cleanly and returns hasOpenStandardWorkspaceWindows to false.
        for wb in Array(model.workbenchWindows) {
            wb.detachAndClose()
        }
        XCTAssertFalse(model.hasOpenStandardWorkspaceWindows)
        for session in Array(model.terminalSessions) {
            model.closeWorkbenchRemoteTab(session.id)
        }
        XCTAssertTrue(model.terminalSessions.isEmpty)

        await model.shutdown()
    }

    @MainActor
    func testSelectionSurvivesStreamingOutputInMouseModeAndResizeSubviews() {
        _ = NSApplication.shared
        let session = SSHTerminalSession(
            server: ServerDefinition(name: "stream-sel", host: "demo.invalid"),
            isDemo: true,
            presenter: AuthenticationPresenter()
        )
        session.terminal.frame = NSRect(x: 0, y: 0, width: 720, height: 360)
        session.refreshDimensions()

        // Simulate interactive CLI enabling SGR mouse reporting (?1000h + ?1006h)
        session.terminal.feed(text: "\u{1b}[?1000h\u{1b}[?1006hSTREAMING_KEEP_SELECTION_LINE\r\n")
        session.terminal.selectAll(self)
        XCTAssertTrue(session.terminal.hasSelection)

        // Incoming spinner/clock bytes MUST NOT clear manual selection!
        session.terminal.feed(text: "⠋ Working...\r\n")
        XCTAssertTrue(session.terminal.hasSelection, "Streaming output while mouseMode != .off must preserve active selection")

        // Non-grid subview relayout MUST NOT clear manual selection!
        session.terminal.resizeSubviews(withOldSize: session.terminal.bounds.size)
        XCTAssertTrue(session.terminal.hasSelection, "resizeSubviews without grid resize must preserve active selection")
    }

    @MainActor
    func testOSC52EndToEndEscapeSequencesWritePasteboardAndRejectReadQuery() {
        _ = NSApplication.shared
        let session = SSHTerminalSession(
            server: ServerDefinition(name: "osc52-e2e", host: "demo.invalid"),
            isDemo: true,
            presenter: AuthenticationPresenter()
        )
        let clipboard = session.useInMemoryClipboardForTesting()
        session.terminal.frame = NSRect(x: 0, y: 0, width: 720, height: 360)

        // 1. Standard OSC 52 ; c ; <base64> BEL
        let b64One = Data("HELLO_OSC52_STANDARD".utf8).base64EncodedString()
        clipboard.clearContents()
        session.terminal.feed(text: "\u{1b}]52;c;\(b64One)\u{07}")
        XCTAssertEqual(clipboard.string(forType: .string), "HELLO_OSC52_STANDARD")

        // 2. Empty target OSC 52 ; ; <base64> ST (used by tmux / modern CLIs)
        let b64Two = Data("HELLO_OSC52_EMPTY_TARGET".utf8).base64EncodedString()
        session.terminal.feed(text: "\u{1b}]52;;\(b64Two)\u{1b}\\")
        XCTAssertEqual(clipboard.string(forType: .string), "HELLO_OSC52_EMPTY_TARGET")

        // 3. Primary target "p;" with unpadded base64
        let unpadded = Data("OSC52_P".utf8).base64EncodedString().replacingOccurrences(of: "=", with: "")
        session.terminal.feed(text: "\u{1b}]52;p;\(unpadded)\u{07}")
        XCTAssertEqual(clipboard.string(forType: .string), "OSC52_P")

        // 4. Read query "?" must never overwrite or leak pasteboard
        session.terminal.feed(text: "\u{1b}]52;c;?\u{07}")
        XCTAssertEqual(clipboard.string(forType: .string), "OSC52_P")
    }

    @MainActor
    func testRightClickContextMenuAlwaysAvailableInMouseModeWithITermActions() throws {
        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 720, height: 360),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        let server = ServerDefinition(name: "relay-box", host: "10.0.0.2", peerNodeID: "peer-1", isPeerSelfHost: true)
        let session = SSHTerminalSession(
            server: server,
            isDemo: false,
            presenter: AuthenticationPresenter()
        )
        session.setSimulatedMeshLinkTypeForTesting(.relay)
        session.onUpgradePeerDirect = {}
        session.onOpenSFTP = {}
        session.useInMemoryClipboardForTesting()
        session.terminal.frame = NSRect(x: 0, y: 0, width: 720, height: 360)
        window.contentView = session.terminal
        session.refreshDimensions()

        // Enable mouse mode & feed a URL with NO active selection
        session.terminal.feed(text: "\u{1b}[?1000h\u{1b}[?1006hhttps://example.com/docs\r\n")
        XCTAssertFalse(session.terminal.hasSelection)

        let rowY = session.terminal.bounds.height - 10
        let rightClick = try XCTUnwrap(NSEvent.mouseEvent(
            with: .rightMouseDown,
            location: NSPoint(x: 40, y: rowY),
            modifierFlags: [],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 99,
            clickCount: 1,
            pressure: 1
        ))

        let menu = try XCTUnwrap(session.terminal.menu(for: rightClick), "Right-click menu must open even when mouseMode != .off and nothing is selected")
        let titles = menu.items.map(\.title)
        XCTAssertTrue(titles.contains("打开链接"), "Expected link open item in menu, got: \(titles)")
        XCTAssertTrue(titles.contains("复制链接地址"), "Expected link copy item in menu, got: \(titles)")
        XCTAssertTrue(titles.contains("复制"))
        XCTAssertTrue(titles.contains("粘贴"))
        XCTAssertTrue(titles.contains("全选"))
        XCTAssertTrue(titles.contains("重置终端状态（修复卡死/鼠标乱码）"))
        XCTAssertTrue(titles.contains("打开 SFTP 文件管理"))
        XCTAssertTrue(titles.contains("向远程上报鼠标事件（关闭可在 tmux/vim 直接划选）"))
        XCTAssertTrue(titles.contains("右键透传给远程应用（Shift+右键仍弹菜单）"))

        window.close()
    }

    func testSSHRemoteLocaleProbeCacheStoresAndSeparatesByHost() {
        SSHInteractiveConnection.clearRemoteLocaleCacheForTesting()
        let hostA = SSHConnectionConfiguration(host: "10.0.0.1", username: "root", port: 22)
        let hostB = SSHConnectionConfiguration(host: "10.0.0.2", username: "root", port: 22)

        XCTAssertFalse(SSHInteractiveConnection.cachedRemoteLocaleForTesting(for: hostA).hit)

        SSHInteractiveConnection.seedRemoteLocaleCacheForTesting(for: hostA, locale: "en_US.UTF-8", requiresBootstrap: true)
        SSHInteractiveConnection.seedRemoteLocaleCacheForTesting(for: hostB, locale: nil)

        let cachedA = SSHInteractiveConnection.cachedRemoteLocaleForTesting(for: hostA)
        XCTAssertTrue(cachedA.hit)
        XCTAssertEqual(cachedA.locale, "en_US.UTF-8")
        XCTAssertTrue(cachedA.requiresBootstrap)

        let cachedB = SSHInteractiveConnection.cachedRemoteLocaleForTesting(for: hostB)
        XCTAssertTrue(cachedB.hit)
        XCTAssertNil(cachedB.locale)
        XCTAssertFalse(cachedB.requiresBootstrap)

        SSHInteractiveConnection.clearRemoteLocaleCacheForTesting()
        XCTAssertFalse(SSHInteractiveConnection.cachedRemoteLocaleForTesting(for: hostA).hit)
    }
}
