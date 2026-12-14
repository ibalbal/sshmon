import AppKit
import Observation
import XCTest
@testable import SwiftTerm
@testable import SSHMonApp
@testable import SSHMonCore
@testable import SSHMonSSHMac

final class TerminalTabsAndInputMethodTests: SSHTerminalTestCase {
    @MainActor
    func testChineseInputMethodMarkedTextAndWideCharacterCursorAlignmentInAICLI() async throws {
        _ = NSApplication.shared
        let session = SSHTerminalSession(
            server: ServerDefinition(name: "chinese-ime", host: "demo.invalid"),
            isDemo: true,
            appearanceStore: makeTestAppearanceStore()
        )
        let termView = session.terminal
        termView.frame = NSRect(x: 0, y: 0, width: 680, height: 320)

        // Simulate AI CLI input line with 8 Chinese characters (16 columns) + inverse-video visual cursor at col 18
        let window = NSWindow(
            contentRect: NSRect(x: 60, y: 60, width: 680, height: 320),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        let hostView = NSView(frame: NSRect(x: 0, y: 0, width: 680, height: 320))
        hostView.wantsLayer = true
        hostView.layer?.backgroundColor = NSColor.black.cgColor
        window.contentView = hostView
        hostView.addSubview(termView)

        termView.feed(text: "\u{1b}[2J\u{1b}[H> 你好世界测试输入\u{1b}[7m \u{1b}[27m")
        try await Task.sleep(for: .milliseconds(25))
        window.displayIfNeeded()
        let rep = try XCTUnwrap(hostView.bitmapImageRepForCachingDisplay(in: hostView.bounds))
        hostView.cacheDisplay(in: hostView.bounds, to: rep)

        // Verify that the 8th Chinese character (columns 16..<18) actually renders ink immediately
        // before the visual cursor at column 18 (no cumulative 3pt/char gap before cursor).
        let cols = CGFloat(termView.getTerminal().cols)
        let approxCellWidth = floor(termView.bounds.width / max(1, cols))
        let lastChineseMinX = Int(16 * approxCellWidth)
        let cursorStartX = Int(18 * approxCellWidth)
        var foundInkRightBeforeCursor = false
        for x in max(0, lastChineseMinX)..<min(Int(hostView.bounds.width), cursorStartX) {
            for y in 2..<20 {
                if let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB),
                   (c.redComponent + c.greenComponent + c.blueComponent) > 0.4 {
                    foundInkRightBeforeCursor = true
                    break
                }
            }
            if foundInkRightBeforeCursor { break }
        }
        XCTAssertTrue(foundInkRightBeforeCursor,
                      "Last Chinese character must render in columns 16..<18 directly adjacent to visual cursor at column 18 without leading gap")

        // Verify NSTextInputClient marked text lifecycle & Kitty keyboard safety during Chinese IME composition
        termView.acceptsShellInput = true
        termView.feed(text: "\u{1b}[>1u") // Enable Kitty keyboard enhancement mode (like Claude Code / Codex)
        XCTAssertFalse(termView.hasMarkedText())

        termView.setMarkedText("ni hao", selectedRange: NSRange(location: 6, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertTrue(termView.hasMarkedText())
        XCTAssertEqual(termView.markedRange(), NSRange(location: 0, length: 6))

        termView.unmarkText()
        XCTAssertFalse(termView.hasMarkedText())
        XCTAssertEqual(termView.markedRange().location, NSNotFound)

        // Committing NSAttributedString via insertText must clear marked state
        termView.setMarkedText(NSAttributedString(string: "zhong wen"), selectedRange: NSRange(location: 9, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertTrue(termView.hasMarkedText())
        termView.insertText(NSAttributedString(string: "中文"), replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertFalse(termView.hasMarkedText())
    }

    @MainActor
    func testMultiTabSameServerCrossServerMonitorSyncAndMonitorCollapse() async throws {
        _ = NSApplication.shared
        let model = AppModel(isDemo: true)
        let dock = MultiHostStripController(model: model)
        defer { dock.shutdown() }
        dock.revealDrawer(focus: false, animated: false)
        let hostA = model.servers[0].id
        let hostB = model.servers[1].id

        // 1. Open initial terminal on host A in legacy WorkspaceWindowController directly to verify its standalone column logic
        let workspace = try XCTUnwrap(model.openWorkspaceTerminal(for: hostA))
        let tabA1 = try XCTUnwrap(workspace.presentation.terminal)
        tabA1.terminal.feed(text: "\r\nTAB_A1_OUTPUT\r\n")
        XCTAssertEqual(workspace.presentation.openTabs.count, 1)
        XCTAssertEqual(tabA1.tabServerTitle, model.servers[0].displayName)
        XCTAssertTrue(workspace.presentation.hostState === model.states[hostA])
        let initialContentView = workspace.window.contentView

        // 2. Open second terminal tab on the SAME server (Icon 1) -> no serial numbers, differentiated by execution content & status
        workspace.addSameServerTab()
        let tabA2 = try XCTUnwrap(workspace.presentation.terminal)
        XCTAssertFalse(tabA2 === tabA1, "Adding a same-server tab must create an independent terminal session")
        XCTAssertEqual(tabA2.server.id, hostA)
        XCTAssertEqual(workspace.presentation.openTabs.count, 2)
        XCTAssertEqual(tabA1.tabServerTitle, model.servers[0].displayName, "Tab title must show clean server name without serial suffix")
        XCTAssertEqual(tabA2.tabServerTitle, model.servers[0].displayName, "Second tab on same server must also omit serial suffix")
        tabA2.showPreview()
        XCTAssertNil(tabA2.tabInlineContext, "Idle at ~ must keep iTerm2-style single-line tab clean with no filler text")
        tabA2.recordSubmittedCommandLine("deploy@production-01:~/app$ docker logs -f api-server")
        XCTAssertEqual(tabA2.tabActivityState, .runningCommand)
        XCTAssertEqual(tabA2.tabActivitySubtitle, "docker logs -f api-server")
        XCTAssertEqual(tabA2.tabInlineContext, "docker logs -f api-server")
        // Verify password prompts are never captured into tab subtitle
        tabA1.recordSubmittedCommandLine("[sudo] password for deploy: supersecret")
        XCTAssertEqual(tabA1.activeCommand, "")
        // Verify OSC 7 directory update clears completed foreground command back to idle directory state
        tabA2.hostCurrentDirectoryUpdate(source: tabA2.terminal, directory: "file://production-01/home/deploy/workspace")
        XCTAssertEqual(tabA2.tabActivityState, .idlePrompt)
        XCTAssertTrue(tabA2.tabActivitySubtitle.contains("workspace"), "Expected directory in idle subtitle, got: \(tabA2.tabActivitySubtitle)")
        XCTAssertEqual(tabA2.tabInlineContext, "~/workspace")
        // Verify TUI alternate screen + OSC title detection
        tabA2.terminal.feed(text: "\u{1b}[?1049h")
        tabA2.setTerminalTitle(source: tabA2.terminal, title: "deploy@production-01: vim /etc/nginx/nginx.conf")
        XCTAssertEqual(tabA2.tabActivityState, .interactiveTUI)
        XCTAssertEqual(tabA2.tabActivitySubtitle, "vim /etc/nginx/nginx.conf")
        tabA2.terminal.feed(text: "\u{1b}[?1049l")
        tabA2.setTerminalTitle(source: tabA2.terminal, title: "deploy@production-01: ~/workspace")
        XCTAssertEqual(tabA2.tabActivityState, .idlePrompt)

        tabA2.terminal.feed(text: "\r\nTAB_A2_OUTPUT\r\n")
        XCTAssertFalse(buffer(tabA1.terminal).contains("TAB_A2_OUTPUT"))
        XCTAssertTrue(buffer(tabA2.terminal).contains("TAB_A2_OUTPUT"))

        // 3. Open another server's terminal tab in the same workspace (Icon 2) -> left monitor syncs to host B
        workspace.openServerTab(hostB)
        let tabB1 = try XCTUnwrap(workspace.presentation.terminal)
        XCTAssertEqual(tabB1.server.id, hostB)
        XCTAssertEqual(workspace.presentation.openTabs.count, 3)
        XCTAssertEqual(workspace.currentHostID, hostB)
        XCTAssertTrue(workspace.presentation.hostState === model.states[hostB],
                      "Opening/selecting host B's terminal tab must sync left monitor state to host B")
        XCTAssertTrue(workspace.window.contentView === initialContentView,
                      "Cross-server tab switch must update workspace in-place without recreating NSHostingView")
        tabB1.showPreview()
        tabB1.terminal.feed(text: "\r\nTAB_B1_OUTPUT\r\n")

        // 4. Switch back to tabA1 -> left monitor syncs back to host A
        workspace.selectTab(tabA1.id)
        XCTAssertTrue(workspace.presentation.terminal === tabA1)
        XCTAssertEqual(workspace.currentHostID, hostA)
        XCTAssertTrue(workspace.presentation.hostState === model.states[hostA],
                      "Selecting tabA1 must restore host A's monitor state on the left")
        XCTAssertTrue(buffer(tabA1.terminal).contains("TAB_A1_OUTPUT"))

        // 5. Fresh workspace starts with monitorCollapsed = true; expand then collapse to verify PTY widens while outer width stays fixed
        XCTAssertTrue(workspace.presentation.monitorCollapsed)
        XCTAssertEqual(workspace.presentation.monitorWidth, 0, accuracy: 0.5)
        workspace.toggleMonitorCollapsed()
        workspace.window.contentView?.layoutSubtreeIfNeeded()
        tabA1.refreshDimensions()

        let outerWidthBeforeCollapse = workspace.window.frame.width
        let colsWithMonitor = tabA1.columns
        XCTAssertEqual(workspace.presentation.monitorWidth, 240, accuracy: 0.5)
        XCTAssertFalse(workspace.presentation.monitorCollapsed)

        workspace.toggleMonitorCollapsed()
        workspace.window.contentView?.layoutSubtreeIfNeeded()
        tabA1.refreshDimensions()
        XCTAssertTrue(workspace.presentation.monitorCollapsed)
        XCTAssertEqual(workspace.presentation.monitorWidth, 0, accuracy: 0.5)
        XCTAssertEqual(workspace.window.frame.width, outerWidthBeforeCollapse, accuracy: 1,
                       "Pushing terminal leftward to hide monitor must preserve outer window width")
        XCTAssertGreaterThan(tabA1.columns, colsWithMonitor + 15,
                             "Hiding the 240pt monitor column must hand extra columns to the PTY")

        // Toggle again restores 240pt monitor column
        workspace.toggleMonitorCollapsed()
        XCTAssertFalse(workspace.presentation.monitorCollapsed)
        XCTAssertEqual(workspace.presentation.monitorWidth, 240, accuracy: 0.5)

        // 6. Closing a tab via its 'x' disconnects & removes that tab, while closing the workspace disconnects all remaining tabs
        workspace.closeTab(tabB1.id)
        XCTAssertEqual(workspace.presentation.openTabs.count, 2)
        XCTAssertEqual(model.sessions(for: hostB).count, 0,
                       "Closing a tab chip via its x button must disconnect and remove that session")

        XCTAssertTrue(buffer(tabA1.terminal).contains("TAB_A1_OUTPUT"))
        XCTAssertTrue(buffer(tabA2.terminal).contains("TAB_A2_OUTPUT"))
        workspace.forceCloseAndDisconnect()
        XCTAssertEqual(model.sessions(for: hostA).count, 0,
                       "Closing the standard Workspace window via red close button disconnects hosted tabs")

        await model.shutdown()
    }

    @MainActor
    func testAICLITabTitleSurvivesZshPreexecOSC2AndOSC1AndNeverShowsBarePath() throws {
        _ = NSApplication.shared
        let server = ServerDefinition(name: "mac", host: "demo.invalid", username: "deploy")
        let session = SSHTerminalSession(
            server: server,
            isDemo: true,
            appearanceStore: makeTestAppearanceStore()
        )
        session.showPreview()
        let shell = session.terminal

        // 1. User at ~/data/ios/sshmon submits `claude`; immediate (< 50ms) Oh-My-Zsh preexec OSC 2 + OSC 7
        // must NOT wipe `activeCommand` or revert tab label to a bare path.
        session.hostCurrentDirectoryUpdate(source: shell, directory: "file://mac/Users/deploy/data/ios/sshmon")
        session.recordSubmittedCommandLine("deploy@mac:~/data/ios/sshmon % claude")
        XCTAssertEqual(session.activeCommand, "claude")
        XCTAssertEqual(session.foregroundMode, .interactiveCLI)
        XCTAssertEqual(session.tabActivityState, .interactiveIdle)

        shell.feed(text: "\u{1b}]2;deploy@mac:~/data/ios/sshmon\u{07}")
        session.hostCurrentDirectoryUpdate(source: shell, directory: "file://mac/Users/deploy/data/ios/sshmon")
        XCTAssertFalse(session.activeCommand.isEmpty, "Immediate Zsh preexec OSC 2 / OSC 7 must not clear activeCommand")
        XCTAssertEqual(session.activeCommand, "claude")
        let postPreexecLabel = session.tabDisplayLabel(
            ordinal: 1,
            sameServerCount: 1,
            isWorkspaceServer: true,
            hasMultipleServersInBar: false
        )
        XCTAssertEqual(postPreexecLabel.primary, "claude")
        XCTAssertNotEqual(postPreexecLabel.primary, "~/ios/sshmon")
        XCTAssertNotEqual(postPreexecLabel.primary, "~/data/ios/sshmon")

        // 2. Combined Zsh title `<path> — <command>` extracts the foreground command.
        session.setTerminalTitle(source: shell, title: "~/data/ios/sshmon — codex")
        XCTAssertEqual(session.activeCommand, "codex")
        XCTAssertEqual(
            session.tabDisplayLabel(
                ordinal: 1,
                sameServerCount: 1,
                isWorkspaceServer: true,
                hasMultipleServersInBar: false
            ).primary,
            "codex"
        )

        // 3. OSC 1 icon/tab name (`\e]1;gemini\a`) survives subsequent directory-only OSC 2 while Kitty keyboard `\e[>1u` is active.
        shell.feed(text: "\u{1b}[>1u")
        shell.feed(text: "\u{1b}]1;gemini\u{07}")
        XCTAssertEqual(session.activeCommand, "gemini")
        shell.feed(text: "\u{1b}]2;~/data/ios/sshmon\u{07}")
        XCTAssertEqual(session.activeCommand, "gemini")
        XCTAssertEqual(
            session.tabDisplayLabel(
                ordinal: 1,
                sameServerCount: 1,
                isWorkspaceServer: true,
                hasMultipleServersInBar: false
            ).primary,
            "gemini"
        )

        // 4. Fallback when Kitty keyboard protocol (`\e[>1u`) is active even with empty `activeCommand`:
        // must start with "AI" rather than showing a bare path.
        let fallbackSession = SSHTerminalSession(
            server: server,
            isDemo: true,
            appearanceStore: makeTestAppearanceStore()
        )
        fallbackSession.showPreview()
        fallbackSession.hostCurrentDirectoryUpdate(
            source: fallbackSession.terminal,
            directory: "file://mac/Users/deploy/data/ios/sshmon"
        )
        fallbackSession.terminal.feed(text: "\u{1b}[>1u")
        XCTAssertTrue(fallbackSession.activeCommand.isEmpty)
        XCTAssertFalse(fallbackSession.terminal.getTerminal().keyboardEnhancementFlags.isEmpty)
        let fallbackLabel = fallbackSession.tabDisplayLabel(
            ordinal: 1,
            sameServerCount: 1,
            isWorkspaceServer: true,
            hasMultipleServersInBar: false
        )
        XCTAssertTrue(
            fallbackLabel.primary.hasPrefix("AI"),
            "Expected AI fallback label when Kitty keyboard protocol is active, got: \(fallbackLabel.primary)"
        )
        XCTAssertEqual(fallbackLabel.primary, "AI · sshmon")
    }

    @MainActor
    func testOpenTabInCurrentDirectoryContextMenuPartialDirtyRectAndLiveLatency() async throws {
        _ = NSApplication.shared

        // 1. Safe initial-directory command builder
        XCTAssertNil(SSHTerminalSession.buildInitialDirectoryCommand(""))
        XCTAssertNil(SSHTerminalSession.buildInitialDirectoryCommand("~"))
        XCTAssertEqual(
            SSHTerminalSession.buildInitialDirectoryCommand("~/data/ios/sshmon"),
            #"cd -- "$HOME"/'data/ios/sshmon'"#
        )
        XCTAssertEqual(
            SSHTerminalSession.buildInitialDirectoryCommand("/var/log/my app's logs"),
            #"cd -- '/var/log/my app'\''s logs'"#
        )

        // 2. Open new tab in current directory via MultiHostStripController
        let model = AppModel(isDemo: true)
        let dock = MultiHostStripController(model: model)
        var dockNeedsShutdown = true
        defer {
            if dockNeedsShutdown { dock.shutdown() }
        }
        dock.revealDrawer(focus: false, animated: false)
        let hostA = model.servers[0].id

        let workspace = try XCTUnwrap(model.openWorkspaceTerminal(for: hostA))
        let tab1 = try XCTUnwrap(workspace.presentation.terminal)
        tab1.showPreview()
        tab1.hostCurrentDirectoryUpdate(
            source: tab1.terminal,
            directory: "file://prod/home/deploy/projects/api"
        )
        XCTAssertNotNil(tab1.currentWorkingDirectoryForNewTab)

        workspace.openTabInCurrentDirectory(from: tab1.id)
        let tab2 = try XCTUnwrap(workspace.presentation.terminal)
        XCTAssertFalse(tab2 === tab1, "Opening tab in current directory must create and select a new tab")
        XCTAssertEqual(tab2.server.id, hostA)
        XCTAssertEqual(workspace.presentation.openTabs.count, 2)
        XCTAssertEqual(
            tab2.tabDisplayLabel(
                ordinal: 2,
                sameServerCount: 2,
                isWorkspaceServer: true,
                hasMultipleServersInBar: false
            ).primary,
            "~/projects/api"
        )

        // 3. Context menu (`SSHShellView.menu(for:)`) items and callbacks
        do {
            tab1.useInMemoryClipboardForTesting()
            var didRequestNewTabInDir = false
            var didInvokeConnectionAction = false
            tab1.terminal.newTabInCurrentDirectoryRequested = { didRequestNewTabInDir = true }
            tab1.terminal.connectionMenuAction = { ("断开 SSH", { didInvokeConnectionAction = true }) }
            defer {
                tab1.terminal.newTabInCurrentDirectoryRequested = nil
                tab1.terminal.connectionMenuAction = nil
            }

            let rightClick = try XCTUnwrap(NSEvent.mouseEvent(
                with: .rightMouseDown,
                location: NSPoint(x: 40, y: 40),
                modifierFlags: [],
                timestamp: 0,
                windowNumber: 0,
                context: nil,
                eventNumber: 1,
                clickCount: 1,
                pressure: 1
            ))
            let menu = try XCTUnwrap(tab1.terminal.menu(for: rightClick))
            let titles = menu.items.map(\.title)
            XCTAssertTrue(titles.contains("在当前路径新开标签页"), "Expected 在当前路径新开标签页 in menu: \(titles)")
            XCTAssertTrue(titles.contains("断开 SSH"), "Expected 断开 SSH in menu: \(titles)")

            if let newTabItem = menu.items.first(where: { $0.title == "在当前路径新开标签页" }),
               let action = newTabItem.action {
                XCTAssertTrue(NSApp.sendAction(action, to: newTabItem.target, from: newTabItem))
                XCTAssertTrue(didRequestNewTabInDir)
            } else {
                XCTFail("Missing actionable 在当前路径新开标签页 menu item")
            }

            if let disconnectItem = menu.items.first(where: { $0.title == "断开 SSH" }),
               let action = disconnectItem.action {
                XCTAssertTrue(NSApp.sendAction(action, to: disconnectItem.target, from: disconnectItem))
                XCTAssertTrue(didInvokeConnectionAction)
            } else {
                XCTFail("Missing actionable 断开 SSH menu item")
            }

            tab1.terminal.connectionMenuAction = { ("重新连接", {}) }
            let reconnectMenu = try XCTUnwrap(tab1.terminal.menu(for: rightClick))
            XCTAssertTrue(reconnectMenu.items.map(\.title).contains("重新连接"))
        }

        // 4. A session without an observed route has no measured RTT.
        XCTAssertNil(tab1.latencyMilliseconds)
        tab1.sessionSnapshot = .init(route: .init(kind: .direct, rttMs: 14, observedAt: .now), state: .connected)
        XCTAssertEqual(tab1.latencyMilliseconds, 14)
        tab1.sessionSnapshot = .init(route: .init(kind: .direct, rttMs: -1, observedAt: .now), state: .connected)
        XCTAssertNil(tab1.latencyMilliseconds)

        // 5. Transparent terminal partial-dirty-rect rendering integrity
        dock.shutdown()
        dockNeedsShutdown = false

        let renderWindow = NSWindow(
            contentRect: NSRect(x: 80, y: 80, width: 720, height: 380),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        renderWindow.isReleasedWhenClosed = false
        renderWindow.isOpaque = false
        renderWindow.backgroundColor = .clear
        tab1.terminal.removeFromSuperview()
        tab1.terminal.frame = NSRect(x: 0, y: 0, width: 720, height: 380)
        renderWindow.contentView = tab1.terminal
        defer { renderWindow.close() }
        tab1.refreshDimensions()
        XCTAssertGreaterThan(tab1.rows, 12)

        let initialRows = (0..<10).map { "Row-\($0)" }.joined(separator: "\r\n")
        tab1.terminal.feed(text: "\u{1b}[3J\u{1b}[2J\u{1b}[H" + initialRows)
        try await Task.sleep(for: .milliseconds(35))
        tab1.terminal.layoutSubtreeIfNeeded()
        renderWindow.displayIfNeeded()

        // Single-character update on 0-based row 9 (1-based ANSI row 10, col 6 -> 'Row-9' becomes 'Row-9!')
        tab1.terminal.feed(text: "\u{1b}[10;6H!")
        try await Task.sleep(for: .milliseconds(35))
        tab1.terminal.layoutSubtreeIfNeeded()
        renderWindow.displayIfNeeded()

        let term = tab1.terminal.getTerminal()
        XCTAssertEqual(term.getLine(row: 0)?.translateToString(trimRight: true), "Row-0")
        XCTAssertEqual(term.getLine(row: 9)?.translateToString(trimRight: true), "Row-9!")

        let rep = try XCTUnwrap(tab1.terminal.bitmapImageRepForCachingDisplay(in: tab1.terminal.bounds))
        tab1.terminal.cacheDisplay(in: tab1.terminal.bounds, to: rep)

        let scaleX = CGFloat(rep.pixelsWide) / max(1, tab1.terminal.bounds.width)
        let scaleY = CGFloat(rep.pixelsHigh) / max(1, tab1.terminal.bounds.height)
        let expectedBg = try XCTUnwrap(tab1.terminal.nativeBackgroundColor.usingColorSpace(.sRGB))
        func rowHasGlyphInk(_ row: Int) -> Bool {
            let minY = max(0, Int(floor(CGFloat(row) * tab1.terminal.rowHeight * scaleY)) + 1)
            let maxY = min(rep.pixelsHigh, Int(ceil(CGFloat(row + 1) * tab1.terminal.rowHeight * scaleY)) - 1)
            let maxX = min(rep.pixelsWide, Int(ceil(140 * scaleX)))
            guard minY < maxY, maxX > 2 else { return false }
            for y in minY..<maxY {
                for x in 2..<maxX {
                    if let pixel = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) {
                        let delta = abs(pixel.redComponent - expectedBg.redComponent)
                            + abs(pixel.greenComponent - expectedBg.greenComponent)
                            + abs(pixel.blueComponent - expectedBg.blueComponent)
                        if delta > 0.18 {
                            return true
                        }
                    }
                }
            }
            return false
        }

        XCTAssertTrue(rowHasGlyphInk(0), "Row 0 glyph ink must stay intact after partial dirty-rect update on row 9")
        XCTAssertTrue(rowHasGlyphInk(9), "Row 9 glyph ink must render cleanly after single-character update")
        XCTAssertFalse(rowHasGlyphInk(12), "Blank row 12 on opaque terminal must remain uncorrupted")

        await model.shutdown()
    }
}
