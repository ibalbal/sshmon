import XCTest
@testable import SSHMonCore

final class DirectoryTrackerTests: XCTestCase {
    private var tracker = DirectoryTracker()
    private var screen = FakeTerminalScreenReader()
    private var state = TerminalSessionState()

    @discardableResult
    private func send(_ signal: TerminalSignal) -> Bool {
        guard let update = tracker.handle(signal, screen: screen, now: .now) else { return false }
        state[keyPath: tracker.stateKey] = update
        return true
    }

    func testOSC7DirectoryIsSanitizedAndTitlePathsAreSeparatedFromCommands() throws {
        let url = try XCTUnwrap(URL(string: "file://prod-01/var/log/nginx%1B%5B31m"))
        XCTAssertTrue(send(.workingDirectory(url)))
        XCTAssertEqual(state.workingDirectory, "/var/log/nginx")
        XCTAssertFalse(send(.workingDirectory(url)))
        XCTAssertTrue(send(.title("deploy@mac:~/data/ios/sshmon — codex")))
        XCTAssertEqual(state.workingDirectory, "~/data/ios/sshmon")
        XCTAssertFalse(send(.title("⠋ Claude Code")))
        screen.isAlternateScreen = true
        XCTAssertFalse(send(.title("/tmp/vim")))
        let encoded = try XCTUnwrap(URL(string: "file://host/Users/Dev%20Team"))
        XCTAssertTrue(send(.workingDirectory(encoded)))
        XCTAssertEqual(state.workingDirectory, "/Users/Dev Team")
    }

    // AirTTYTerminalDirectoryTests, restricted to the signals that can reach the plugin.
    func testOldPromptAndPendingCDAreIgnoredAfterAutomaticReplacement() throws {
        send(.title("/workspace/old-shell"))
        screen.visibleLines = ["user@old:/workspace/old-shell$ cd -- \"$HOME/New Folder\""]
        XCTAssertFalse(send(.userInput(.enter)))
        XCTAssertEqual(tracker.unverifiedCDTarget, "~/New Folder")
        XCTAssertEqual(state.workingDirectory, "/workspace/old-shell")
        send(.link(.daemonRestarting))
        XCTAssertTrue(send(.link(.attached(resumed: false))))
        XCTAssertNil(state.workingDirectory)
        XCTAssertNil(tracker.unverifiedCDTarget)
        screen.visibleLines = ["user@old:/workspace/old-shell$ "]
        XCTAssertFalse(send(.probeTick))
        let url = try XCTUnwrap(URL(string: "file://box/workspace/new-shell"))
        XCTAssertTrue(send(.workingDirectory(url)))
        XCTAssertFalse(send(.probeTick))
        XCTAssertEqual(state.workingDirectory, "/workspace/new-shell")
        send(.link(.reconnecting))
        send(.link(.attached(resumed: true)))
        XCTAssertEqual(state.workingDirectory, "/workspace/new-shell")
        XCTAssertTrue(send(.link(.shellReplaced)))
        XCTAssertNil(state.workingDirectory)
    }

    func testPromptFallbackUsesStableMainScreenAndRecognizesShellFamilies() {
        for (line, expected) in [
            (#"PS C:\Users\Admin\Downloads>"#, #"C:\Users\Admin\Downloads"#),
            (#"C:\Users\Admin>"#, #"C:\Users\Admin"#),
            ("[user@db /var/log]#", "/var/log"),
            ("user@host:~/app %", "~/app"),
            ("user@host ~/Downloads %", "~/Downloads")
        ] {
            screen.visibleLines = [line, ""]
            send(.semanticMark(.promptStart))
            send(.synchronizedOutput(true))
            XCTAssertFalse(send(.probeTick))
            send(.synchronizedOutput(false))
            screen.isAlternateScreen = true
            XCTAssertFalse(send(.probeTick))
            screen.isAlternateScreen = false
            XCTAssertTrue(send(.probeTick), line)
            XCTAssertEqual(state.workingDirectory, expected)
        }
        screen.visibleLines = ["user@host:/tmp$ ", "more output"]
        XCTAssertFalse(DirectoryTracker.looksLikeIdlePromptBeforeCursor(in: screen))
        screen.visibleLines = ["~/repo git:main", "❯ "]
        screen.cursorRow = 1
        XCTAssertTrue(DirectoryTracker.looksLikeShellPromptReturnBeforeCursor(in: screen))
        for prompt in ["db=#", "db-#", "› ", "❯ "] {
            screen.visibleLines = ["────", prompt]
            XCTAssertFalse(DirectoryTracker.looksLikeShellPromptReturnBeforeCursor(in: screen))
        }
    }

    // TerminalTabsAndInputMethodTests.testOpenTabInCurrentDirectoryContextMenuPartialDirtyRectAndLiveLatency
    func testInitialDirectoryCommandEscapesPaths() {
        XCTAssertNil(DirectoryTracker.buildInitialDirectoryCommand(""))
        XCTAssertNil(DirectoryTracker.buildInitialDirectoryCommand("~"))
        XCTAssertEqual(
            DirectoryTracker.buildInitialDirectoryCommand("~/data/ios/sshmon"),
            #"cd -- "$HOME"/'data/ios/sshmon'"#
        )
        XCTAssertEqual(
            DirectoryTracker.buildInitialDirectoryCommand("/var/log/my app's logs"),
            #"cd -- '/var/log/my app'\''s logs'"#
        )
    }

    func testCDHeuristicsNeverPublishAFailedOrDynamicTarget() {
        XCTAssertEqual(DirectoryTracker.extractCDTarget(fromEchoedRow: "$ cd"), "~")
        XCTAssertEqual(DirectoryTracker.extractCDTarget(fromEchoedRow: "$ cd a && cd -P \"${HOME}/b c\""), "~/b c")
        XCTAssertNil(DirectoryTracker.extractCDTarget(fromEchoedRow: "$ cd $TMPDIR"))
        XCTAssertNil(DirectoryTracker.extractCDTarget(fromEchoedRow: "$ cd `pwd`"))
        screen.visibleLines = ["host$ cd /missing"]
        send(.userInput(.enter))
        XCTAssertEqual(tracker.unverifiedCDTarget, "/missing")
        send(.semanticMark(.commandFinished(exitCode: 1)))
        XCTAssertNil(tracker.unverifiedCDTarget)
        XCTAssertNil(state.workingDirectory)
    }
}
