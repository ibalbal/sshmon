// SSHTerminalConversationAndStatusBarTests and TerminalTabsAndInputMethodTests,
// with terminal rows and OSC events supplied directly instead of by a view.
import XCTest
@testable import SSHMonCore

final class TitleResolverTests: XCTestCase {
    private var resolver = TitleResolver()
    private var screen = FakeTerminalScreenReader()
    private let start = ContinuousClock.now

    @discardableResult
    private func send(_ signal: TerminalSignal, after milliseconds: Int = 0) -> String? {
        resolver.handle(signal, screen: screen, now: start + .milliseconds(milliseconds))
    }

    private func enter(_ row: String) -> String? {
        screen.visibleLines = [row]
        screen.cursorRow = 0
        return send(.userInput(.enter))
    }

    func testInteractiveCLIPromptExtractionSlashCommandsAndGreetingUpgrade() {
        // 1. Generic interactive CLI title classification
        XCTAssertTrue(TitleResolver.isGenericInteractiveCLITitle(""))
        XCTAssertTrue(TitleResolver.isGenericInteractiveCLITitle("claude"))
        XCTAssertTrue(TitleResolver.isGenericInteractiveCLITitle("✳ Claude Code"))
        XCTAssertTrue(TitleResolver.isGenericInteractiveCLITitle("⠋ Claude Code"))
        XCTAssertTrue(TitleResolver.isGenericInteractiveCLITitle("claude --dangerously-skip-permissions"))
        XCTAssertTrue(TitleResolver.isGenericInteractiveCLITitle("codex --full-auto"))
        XCTAssertTrue(TitleResolver.isGenericInteractiveCLITitle("◇ Ready (sshmon)"))
        XCTAssertTrue(TitleResolver.isGenericInteractiveCLITitle("✦ Thinking"))
        XCTAssertFalse(TitleResolver.isGenericInteractiveCLITitle("✳ 修复磁盘 IO 监控"))
        XCTAssertFalse(TitleResolver.isGenericInteractiveCLITitle("帮我优化登录接口"))
        XCTAssertFalse(TitleResolver.isGenericInteractiveCLITitle("Refactor authentication"))

        // 2. Prompt topic extraction across TUI input styles, sensitive lines, and slash commands
        let standardPrompt = TitleResolver.extractInteractiveCLIPromptTopic(fromEchoedRow: "❯ 帮我优化登录接口")
        XCTAssertEqual(standardPrompt.topic, "帮我优化登录接口")
        XCTAssertFalse(standardPrompt.isSessionReset)

        let boxedPrompt = TitleResolver.extractInteractiveCLIPromptTopic(fromEchoedRow: "│ > 修复 macOS 磁盘 IO 监控   │")
        XCTAssertEqual(boxedPrompt.topic, "修复 macOS 磁盘 IO 监控")
        XCTAssertFalse(boxedPrompt.isSessionReset)

        let barePrompt = TitleResolver.extractInteractiveCLIPromptTopic(fromEchoedRow: ">排查 Redis 连接泄漏")
        XCTAssertEqual(barePrompt.topic, "排查 Redis 连接泄漏")
        XCTAssertFalse(barePrompt.isSessionReset)

        // Sensitive inputs must be rejected
        XCTAssertNil(TitleResolver.extractInteractiveCLIPromptTopic(fromEchoedRow: "❯ sk-ant-api03-secret").topic)
        XCTAssertNil(TitleResolver.extractInteractiveCLIPromptTopic(fromEchoedRow: "Enter API key: abcdef").topic)
        XCTAssertNil(TitleResolver.extractInteractiveCLIPromptTopic(fromEchoedRow: "❯ 登录密码是 123456").topic)

        // Menu picks, shell escapes, and exit words must be rejected
        XCTAssertNil(TitleResolver.extractInteractiveCLIPromptTopic(fromEchoedRow: "❯ 1").topic)
        XCTAssertNil(TitleResolver.extractInteractiveCLIPromptTopic(fromEchoedRow: "❯ yes").topic)
        XCTAssertNil(TitleResolver.extractInteractiveCLIPromptTopic(fromEchoedRow: "❯ !git status").topic)
        XCTAssertNil(TitleResolver.extractInteractiveCLIPromptTopic(fromEchoedRow: "❯ exit").topic)
        XCTAssertNil(TitleResolver.extractInteractiveCLIPromptTopic(fromEchoedRow: "❯   ").topic)

        // Slash commands: `/usage` / `/compact` keep current title; `/clear`, `/new`, `/reset` reset conversation
        let usageSlash = TitleResolver.extractInteractiveCLIPromptTopic(fromEchoedRow: "❯ /usage")
        XCTAssertNil(usageSlash.topic)
        XCTAssertFalse(usageSlash.isSessionReset)

        for resetCmd in ["❯ /clear", "│ > /new │", "> /reset"] {
            let parsed = TitleResolver.extractInteractiveCLIPromptTopic(fromEchoedRow: resetCmd)
            XCTAssertNil(parsed.topic, "Reset command \(resetCmd) must not produce a topic")
            XCTAssertTrue(parsed.isSessionReset, "Reset command \(resetCmd) must flag isSessionReset")
        }

        XCTAssertEqual(enter("deploy@dev-mac:~/data/ios/sshmon % claude"), "claude")
        XCTAssertEqual(send(.title("✳ Claude Code")), "Claude Code")
        XCTAssertEqual(enter("❯ 你好"), "你好")
        XCTAssertEqual(enter("❯ 帮我优化登录接口并补充测试"), "帮我优化登录接口并补充测试")
        XCTAssertNil(send(.title("⠋ Claude Code")))
        XCTAssertNil(send(.title("✳ Claude Code")))
        for row in ["❯ 继续", "❯ /usage", "❯ /compact"] { XCTAssertNil(enter(row)) }
    }

    func testOfficialOSCTitleLocksConversationAndClearResetsForNewTopic() {
        XCTAssertEqual(enter("deploy@ai-node:~/projects/sshmon % claude"), "claude")
        XCTAssertEqual(enter("❯ 你好"), "你好")
        XCTAssertEqual(send(.title("✳ 修复磁盘 IO 监控")), "修复磁盘 IO 监控")
        XCTAssertNil(enter("❯ 请再顺便检查一下内存历史曲线的采样间隔设置是否正确"))
        XCTAssertNil(send(.title("✳ Claude Code")))
        XCTAssertNil(send(.title("◇ Ready (sshmon)")))
        XCTAssertEqual(enter("❯ /clear"), "")
        XCTAssertEqual(enter("❯ 重构 SFTP 并发上传队列"), "重构 SFTP 并发上传队列")
    }

    func testHiddenCursorFooterAndAltScreenTitles() throws {
        let cwd = try XCTUnwrap(URL(string: "file://dev-mac/Users/deploy/data/ios/sshmon"))
        send(.workingDirectory(cwd))
        XCTAssertEqual(enter("deploy@dev-mac:~/data/ios/sshmon % claude"), "claude")
        screen.isCursorHidden = true
        screen.visibleLines = [
            "──────────", "❯ 修复 SSH 终端上滑动花屏和输入延迟", "──────────",
            "  ⏵⏵ bypass permissions on (shift+tab to cycle)   ? for shortcuts"
        ]
        screen.cursorRow = 3
        XCTAssertEqual(send(.userInput(.enter)), "修复 SSH 终端上滑动花屏和输入延迟")
        for noise in ["sshmon", "2.1.76", "node", "✦ Working... (sshmon)"] {
            XCTAssertNil(send(.title(noise)))
        }
        for noise in ["⏵⏵ bypass permissions on (shift+tab to cycle)", "? for shortcuts"] {
            XCTAssertNil(TitleResolver.extractInteractiveCLIPromptTopic(fromEchoedRow: noise).topic)
        }
        screen.isCursorHidden = false
        screen.visibleLines = ["────────────────", "❯ "]
        screen.cursorRow = 1
        XCTAssertFalse(DirectoryTracker.looksLikeShellPromptReturnBeforeCursor(in: screen))
        screen.isAlternateScreen = true
        XCTAssertEqual(send(.title("OC | Refactor SFTP queue")), "Refactor SFTP queue")
        XCTAssertNil(send(.title("OpenCode")))
        XCTAssertNil(send(.title("2.1.76")))
        XCTAssertNil(send(.semanticMark(.promptStart)))
        screen.isAlternateScreen = false
        XCTAssertEqual(send(.alternateScreen(false)), "")
    }

    func testPromptDoesNotUseDimSuggestionsOrUnmarkedFooter() {
        XCTAssertEqual(enter("$ claude"), "claude")
        screen.visibleLines = ["❯ Try \"refactor auth.ts\"", "? for shortcuts"]
        screen.filteredPromptLines = ["❯ ", "? for shortcuts"]
        XCTAssertNil(send(.userInput(.enter)))
        screen.filteredPromptLines = nil
        XCTAssertNil(enter("some unrelated terminal output"))
        screen.visibleLines = ["❯ refactor", "authentication", "code", "──────"]
        XCTAssertEqual(send(.userInput(.enter)), "refactor authentication code")
    }

    func testZshPreexecPathAndCompositeTitle() throws {
        let cwd = try XCTUnwrap(URL(string: "file://mac/Users/deploy/data/ios/sshmon"))
        send(.workingDirectory(cwd))
        XCTAssertEqual(enter("deploy@mac:~/data/ios/sshmon % claude"), "claude")
        XCTAssertNil(send(.title("deploy@mac:~/data/ios/sshmon"), after: 25))
        XCTAssertNil(send(.workingDirectory(cwd), after: 40))
        XCTAssertEqual(send(.title("~/data/ios/sshmon — codex"), after: 60), "codex")
        screen.hasKittyKeyboardFlags = true
        XCTAssertEqual(send(.title("gemini"), after: 90), "gemini")
        XCTAssertNil(send(.title("~/data/ios/sshmon"), after: 500))
        screen.hasKittyKeyboardFlags = false
        screen.visibleLines = ["deploy@mac:~/data/ios/sshmon % "]
        XCTAssertEqual(send(.probeTick, after: 800), "")
    }

    // TerminalKeyboardAndTypingTests and TerminalAICLIProtocolTests.
    func testTitleLengthSpinnerAndEmptyOSCWithTUIModes() {
        let title = "Refactor terminal latency and shift-tab"
        XCTAssertEqual(send(.title("✳ " + title)), title)
        XCTAssertEqual(send(.title("✳ " + String(repeating: "x", count: 50))), String(repeating: "x", count: 42))
        XCTAssertEqual(send(.title("◐ Fix auth bug")), "Fix auth bug")
        XCTAssertNil(send(.title("◑ Fix auth bug")))
        XCTAssertNil(send(.title("✳ Fix auth bug")))
        XCTAssertNil(send(.title("user@host:")))
        screen.isCursorHidden = true
        XCTAssertNil(send(.title("  ")))
        screen.isCursorHidden = false
        screen.isMouseModeActive = true
        XCTAssertNil(send(.title("")))
        screen.isMouseModeActive = false
        XCTAssertEqual(send(.title("")), "")
    }

    func testConfirmedShellReturnAfterExitOrEOFOverridesPreexecGrace() {
        for input in [TerminalInputKind.enter, .eof] {
            XCTAssertEqual(enter("$ claude"), "claude")
            screen.visibleLines = ["❯ /exit"]
            send(.userInput(input))
            screen.visibleLines = ["deploy@host:~/repo$ "]
            XCTAssertEqual(send(.probeTick, after: input == .enter ? 420 : 380), "")
        }
    }

    func testEnterSubmitsBothSidesOfCursorAndExcludesRightPrompt() {
        screen.prefixOverride = "host$ swift"
        XCTAssertEqual(enter("host$ swift test --filter Core    main"), "swift test --filter Core")
        screen.cursorRow = -1
        XCTAssertEqual(TitleResolver.submittedRow(screen, interactive: false), "")
    }

    func testShellSummaryInterruptAndSemanticMarks() {
        XCTAssertEqual(enter("host$ swift test --filter Core    right prompt"), "swift test --filter Core")
        XCTAssertEqual(send(.userInput(.interrupt)), "")
        for mark in [TerminalSemanticMark.promptStart, .commandStart, .commandFinished(exitCode: 0)] {
            XCTAssertEqual(enter("host$ git status"), "git status")
            XCTAssertEqual(send(.semanticMark(mark)), "")
        }
        XCTAssertNil(enter("Password: sensitive"))
        screen.isAlternateScreen = true
        XCTAssertNil(enter("editor content"))
    }
}
