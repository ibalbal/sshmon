import AppKit
import SwiftUI
import XCTest
@testable import SwiftTerm
@testable import SSHMonApp
@testable import SSHMonCore
@testable import SSHMonSSHMac

final class SSHTerminalConversationAndStatusBarTests: XCTestCase {

    @MainActor
    func testInteractiveCLIPromptExtractionSlashCommandsAndGreetingUpgrade() {
        _ = NSApplication.shared

        // 1. Generic interactive CLI title classification
        XCTAssertTrue(SSHTerminalSession.isGenericInteractiveCLITitle(""))
        XCTAssertTrue(SSHTerminalSession.isGenericInteractiveCLITitle("claude"))
        XCTAssertTrue(SSHTerminalSession.isGenericInteractiveCLITitle("✳ Claude Code"))
        XCTAssertTrue(SSHTerminalSession.isGenericInteractiveCLITitle("⠋ Claude Code"))
        XCTAssertTrue(SSHTerminalSession.isGenericInteractiveCLITitle("claude --dangerously-skip-permissions"))
        XCTAssertTrue(SSHTerminalSession.isGenericInteractiveCLITitle("codex --full-auto"))
        XCTAssertTrue(SSHTerminalSession.isGenericInteractiveCLITitle("◇ Ready (sshmon)"))
        XCTAssertTrue(SSHTerminalSession.isGenericInteractiveCLITitle("✦ Thinking"))
        XCTAssertFalse(SSHTerminalSession.isGenericInteractiveCLITitle("✳ 修复磁盘 IO 监控"))
        XCTAssertFalse(SSHTerminalSession.isGenericInteractiveCLITitle("帮我优化登录接口"))
        XCTAssertFalse(SSHTerminalSession.isGenericInteractiveCLITitle("Refactor authentication"))

        // 2. Prompt topic extraction across TUI input styles, sensitive lines, and slash commands
        let standardPrompt = SSHTerminalSession.extractInteractiveCLIPromptTopic(fromEchoedRow: "❯ 帮我优化登录接口")
        XCTAssertEqual(standardPrompt.topic, "帮我优化登录接口")
        XCTAssertFalse(standardPrompt.isSessionReset)

        let boxedPrompt = SSHTerminalSession.extractInteractiveCLIPromptTopic(fromEchoedRow: "│ > 修复 macOS 磁盘 IO 监控   │")
        XCTAssertEqual(boxedPrompt.topic, "修复 macOS 磁盘 IO 监控")
        XCTAssertFalse(boxedPrompt.isSessionReset)

        let barePrompt = SSHTerminalSession.extractInteractiveCLIPromptTopic(fromEchoedRow: ">排查 Redis 连接泄漏")
        XCTAssertEqual(barePrompt.topic, "排查 Redis 连接泄漏")
        XCTAssertFalse(barePrompt.isSessionReset)

        // Sensitive inputs must be rejected
        XCTAssertNil(SSHTerminalSession.extractInteractiveCLIPromptTopic(fromEchoedRow: "❯ sk-ant-api03-secret").topic)
        XCTAssertNil(SSHTerminalSession.extractInteractiveCLIPromptTopic(fromEchoedRow: "Enter API key: abcdef").topic)
        XCTAssertNil(SSHTerminalSession.extractInteractiveCLIPromptTopic(fromEchoedRow: "❯ 登录密码是 123456").topic)

        // Menu picks, shell escapes, and exit words must be rejected
        XCTAssertNil(SSHTerminalSession.extractInteractiveCLIPromptTopic(fromEchoedRow: "❯ 1").topic)
        XCTAssertNil(SSHTerminalSession.extractInteractiveCLIPromptTopic(fromEchoedRow: "❯ yes").topic)
        XCTAssertNil(SSHTerminalSession.extractInteractiveCLIPromptTopic(fromEchoedRow: "❯ !git status").topic)
        XCTAssertNil(SSHTerminalSession.extractInteractiveCLIPromptTopic(fromEchoedRow: "❯ exit").topic)
        XCTAssertNil(SSHTerminalSession.extractInteractiveCLIPromptTopic(fromEchoedRow: "❯   ").topic)

        // Slash commands: `/usage` / `/compact` keep current title; `/clear`, `/new`, `/reset` reset conversation
        let usageSlash = SSHTerminalSession.extractInteractiveCLIPromptTopic(fromEchoedRow: "❯ /usage")
        XCTAssertNil(usageSlash.topic)
        XCTAssertFalse(usageSlash.isSessionReset)

        for resetCmd in ["❯ /clear", "│ > /new │", "> /reset"] {
            let parsed = SSHTerminalSession.extractInteractiveCLIPromptTopic(fromEchoedRow: resetCmd)
            XCTAssertNil(parsed.topic, "Reset command \(resetCmd) must not produce a topic")
            XCTAssertTrue(parsed.isSessionReset, "Reset command \(resetCmd) must flag isSessionReset")
        }

        // 3. End-to-end session conversation title lifecycle without official OSC title (custom API relay scenario)
        let server = ServerDefinition(name: "dev-mac", host: "demo.invalid", username: "deploy")
        let session = SSHTerminalSession(server: server, isDemo: true, presenter: AuthenticationPresenter())
        session.showPreview()
        session.hostCurrentDirectoryUpdate(source: session.terminal, directory: "file://dev-mac/Users/deploy/data/ios/sshmon")

        session.recordSubmittedCommandLine("deploy@dev-mac:~/data/ios/sshmon % claude")
        XCTAssertEqual(session.foregroundMode, .interactiveCLI)
        session.terminal.feed(text: "\u{1b}[>1u\u{1b}[?25l\u{1b}]0;✳ Claude Code\u{07}")
        XCTAssertEqual(session.activeCommand, "Claude Code")

        // Tiny greeting ("你好", <= 4 chars) sets initial topic, then upgrades when real task prompt arrives
        session.recordSubmittedCommandLine("❯ 你好")
        XCTAssertEqual(session.activeCommand, "你好")

        session.recordSubmittedCommandLine("❯ 帮我优化登录接口并补充测试")
        XCTAssertEqual(session.activeCommand, "帮我优化登录接口并补充测试")
        let label = session.tabDisplayLabel()
        XCTAssertEqual(label.primary, "帮我优化登录接口并补充测试")
        XCTAssertFalse(label.isMonospaced, "Conversation title in top tab must use proportional UI typography")

        // Subsequent generic spinner/idle OSC 0 titles ("⠋ Claude Code", "✳ Claude Code") must NEVER clobber user topic
        session.setTerminalTitle(source: session.terminal, title: "⠋ Claude Code")
        XCTAssertEqual(session.tabActivityState, .runningCommand)
        XCTAssertEqual(session.activeCommand, "帮我优化登录接口并补充测试")

        session.setTerminalTitle(source: session.terminal, title: "✳ Claude Code")
        XCTAssertEqual(session.tabActivityState, .interactiveIdle)
        XCTAssertEqual(session.activeCommand, "帮我优化登录接口并补充测试")

        // Follow-up short replies ("继续", "没问题 可以") and `/usage` must NOT overwrite substantive conversation topic
        session.recordSubmittedCommandLine("❯ 继续")
        XCTAssertEqual(session.activeCommand, "帮我优化登录接口并补充测试")
        session.recordSubmittedCommandLine("❯ /usage")
        XCTAssertEqual(session.activeCommand, "帮我优化登录接口并补充测试")
        session.recordSubmittedCommandLine("❯ /compact")
        XCTAssertEqual(session.activeCommand, "帮我优化登录接口并补充测试")
    }

    @MainActor
    func testOfficialOSCTitleLocksConversationAndClearResetsForNewTopic() {
        _ = NSApplication.shared
        let server = ServerDefinition(name: "ai-node", host: "demo.invalid", username: "deploy")
        let session = SSHTerminalSession(server: server, isDemo: true, presenter: AuthenticationPresenter())
        session.showPreview()
        session.hostCurrentDirectoryUpdate(source: session.terminal, directory: "file://ai-node/Users/deploy/projects/sshmon")

        session.recordSubmittedCommandLine("deploy@ai-node:~/projects/sshmon % claude")
        session.terminal.feed(text: "\u{1b}[>1u\u{1b}[?25l")
        session.recordSubmittedCommandLine("❯ 你好")
        XCTAssertEqual(session.activeCommand, "你好")

        // 1. Official non-generic OSC 0 conversation title overrides initial prompt and locks explicit title
        session.setTerminalTitle(source: session.terminal, title: "✳ 修复磁盘 IO 监控")
        XCTAssertEqual(session.activeCommand, "修复磁盘 IO 监控")
        XCTAssertEqual(session.tabDisplayLabel().primary, "修复磁盘 IO 监控")
        XCTAssertFalse(session.tabDisplayLabel().isMonospaced)

        // Longer user follow-ups and generic OSC titles must NOT overwrite locked official OSC title
        session.recordSubmittedCommandLine("❯ 请再顺便检查一下内存历史曲线的采样间隔设置是否正确")
        XCTAssertEqual(session.activeCommand, "修复磁盘 IO 监控")
        session.setTerminalTitle(source: session.terminal, title: "✳ Claude Code")
        XCTAssertEqual(session.activeCommand, "修复磁盘 IO 监控")
        session.setTerminalTitle(source: session.terminal, title: "◇ Ready (sshmon)")
        XCTAssertEqual(session.activeCommand, "修复磁盘 IO 监控")

        // 2. Submitting `/clear` resets conversation title back to directory-scoped AI label until next topic
        session.recordSubmittedCommandLine("❯ /clear")
        XCTAssertEqual(session.activeCommand, "")
        let clearedLabel = session.tabDisplayLabel()
        XCTAssertEqual(clearedLabel.primary, "AI · sshmon")
        XCTAssertFalse(clearedLabel.isMonospaced)

        // Next user prompt in the fresh session becomes the new conversation title
        session.recordSubmittedCommandLine("❯ 重构 SFTP 并发上传队列")
        XCTAssertEqual(session.activeCommand, "重构 SFTP 并发上传队列")
        XCTAssertEqual(session.tabDisplayLabel().primary, "重构 SFTP 并发上传队列")
    }

    @MainActor
    func testConnectionModeLabelRelayFallbackAndBottomTelemetryStripLayout() {
        _ = NSApplication.shared
        let presenter = AuthenticationPresenter()

        // 1. Standard direct SSH -> "SSH 直连"
        let directSSHServer = ServerDefinition(name: "prod-ssh", host: "10.0.1.8", username: "ubuntu")
        let sshSession = SSHTerminalSession(server: directSSHServer, isDemo: true, presenter: presenter)
        sshSession.showPreview()
        XCTAssertEqual(sshSession.connectionModeLabel, "SSH 直连")
        XCTAssertFalse(sshSession.isRelayFallback)
        XCTAssertEqual(sshSession.latencyMilliseconds, 18)

        // 2. Bastion / Jump Host SSH -> "跳板 SSH"
        let jumpID = UUID()
        let jumpServer = ServerDefinition(
            name: "internal-db",
            host: "10.20.0.9",
            username: "postgres",
            authentication: .password,
            usesSSHConfig: false,
            jumpChannelID: jumpID
        )
        let jumpSession = SSHTerminalSession(server: jumpServer, isDemo: true, presenter: presenter)
        XCTAssertEqual(jumpSession.connectionModeLabel, "跳板 SSH")
        XCTAssertFalse(jumpSession.isRelayFallback)

        // 3. Mesh P2P Direct vs Encrypted Relay -> "加密直连" vs "加密中继"
        let meshServer = ServerDefinition(
            name: "office-mac",
            host: "peer.local",
            peerNodeID: "node-office-01",
            isPeerSelfHost: true
        )
        let meshSession = SSHTerminalSession(server: meshServer, isDemo: true, presenter: presenter)
        XCTAssertEqual(meshSession.meshLinkType, .direct)
        XCTAssertEqual(meshSession.connectionModeLabel, "加密直连")
        XCTAssertFalse(meshSession.isRelayFallback)
        XCTAssertEqual(meshSession.latencyMilliseconds, 5)

        meshSession.setSimulatedMeshLinkTypeForTesting(.relay)
        XCTAssertEqual(meshSession.meshLinkType, .relay)
        XCTAssertEqual(meshSession.connectionModeLabel, "加密中继")
        XCTAssertTrue(meshSession.isRelayFallback)

        meshSession.stop()
        XCTAssertEqual(meshSession.meshLinkType, .disconnected)
        XCTAssertEqual(meshSession.connectionModeLabel, "加密直连")
        XCTAssertFalse(meshSession.isRelayFallback)

        // 4. Mount SSHTerminalPane with monitorCollapsed = true to exercise bottom status bar + Sparkline gauges
        let hostState = HostState(server: directSSHServer, isDemo: true)
        let pane = SSHTerminalPane(
            session: sshSession,
            hostState: hostState,
            tabs: [sshSession],
            availableServers: [directSSHServer],
            monitorCollapsed: true,
            connect: {},
            collapse: {}
        )
        let hosting = NSHostingView(rootView: pane)
        hosting.frame = NSRect(x: 0, y: 0, width: 920, height: 520)
        hosting.layoutSubtreeIfNeeded()
        XCTAssertEqual(hosting.bounds.width, 920)
    }

    @MainActor
    func testAICLIHiddenCursorFooterPromptScanNoiseRejectionAndAltScreenTitles() {
        _ = NSApplication.shared
        let server = ServerDefinition(name: "dev-mac", host: "demo.invalid", username: "deploy")
        let session = SSHTerminalSession(server: server, isDemo: true, presenter: AuthenticationPresenter())
        session.showPreview()
        session.hostCurrentDirectoryUpdate(source: session.terminal, directory: "file://dev-mac/Users/deploy/data/ios/sshmon")

        // Enter Claude Code
        session.recordSubmittedCommandLine("deploy@dev-mac:~/data/ios/sshmon % claude")
        XCTAssertEqual(session.foregroundMode, .interactiveCLI)
        XCTAssertTrue(session.tabState.enteredInteractiveCLISession)

        // 1. Simulate real Claude Code Ink TUI: hidden cursor parked on the bottom footer bar,
        // NOT on the `❯ <prompt>` row above it!
        session.terminal.feed(text: "\u{1b}[2J\u{1b}[H\u{1b}[?25l")
        session.terminal.feed(text: "──────────────────────────────────────────────\r\n")
        session.terminal.feed(text: "❯ 修复 SSH 终端上滑动花屏和输入延迟\r\n")
        session.terminal.feed(text: "──────────────────────────────────────────────\r\n")
        session.terminal.feed(text: "  ⏵⏵ bypass permissions on (shift+tab to cycle)   ? for shortcuts")

        let extractedPrompt = session.terminal.currentInteractivePromptLine()
        XCTAssertEqual(extractedPrompt, "❯ 修复 SSH 终端上滑动花屏和输入延迟")

        // Footer/chrome strings passed directly to resolver must ALSO be rejected
        XCTAssertNil(SSHTerminalSession.extractInteractiveCLIPromptTopic(
            fromEchoedRow: "  ⏵⏵ bypass permissions on (shift+tab to cycle)"
        ).topic)
        XCTAssertNil(SSHTerminalSession.extractInteractiveCLIPromptTopic(
            fromEchoedRow: "? for shortcuts"
        ).topic)

        session.recordSubmittedCommandLine(extractedPrompt ?? "")
        XCTAssertEqual(session.activeCommand, "修复 SSH 终端上滑动花屏和输入延迟")

        // 2. Dim ghost placeholder (`Try "..."`) after `❯ ` must NOT be adopted as a prompt topic
        session.terminal.feed(text: "\u{1b}[2J\u{1b}[H\u{1b}[?25l")
        session.terminal.feed(text: "❯ \u{1b}[2mTry \"refactor auth.ts\"\u{1b}[0m\r\n")
        session.terminal.feed(text: "  ? for shortcuts")
        XCTAssertNil(session.terminal.currentInteractivePromptLine())

        // 3. Oh-My-Zsh OSC 1 bare directory basename (`sshmon`), Claude binary version (`2.1.76`),
        // `node`, and Gemini `Working... (sshmon)` must NEVER overwrite or lock the conversation title
        session.terminal.feed(text: "\u{1b}]1;sshmon\u{07}")
        XCTAssertEqual(session.activeCommand, "修复 SSH 终端上滑动花屏和输入延迟")
        session.terminal.feed(text: "\u{1b}]1;2.1.76\u{07}")
        XCTAssertEqual(session.activeCommand, "修复 SSH 终端上滑动花屏和输入延迟")
        session.setTerminalTitle(source: session.terminal, title: "2.1.76")
        XCTAssertEqual(session.activeCommand, "修复 SSH 终端上滑动花屏和输入延迟")
        session.setTerminalTitle(source: session.terminal, title: "node")
        XCTAssertEqual(session.activeCommand, "修复 SSH 终端上滑动花屏和输入延迟")
        session.setTerminalTitle(source: session.terminal, title: "✦ Working... (sshmon)")
        XCTAssertEqual(session.activeCommand, "修复 SSH 终端上滑动花屏和输入延迟")
        XCTAssertEqual(session.tabActivityState, .runningCommand)

        // 4. Bare `❯ ` inside Claude Code must NOT be mistaken for returning to bash/zsh
        session.terminal.feed(text: "\u{1b}[2J\u{1b}[H\u{1b}[?25h────────────────\r\n❯ ")
        XCTAssertFalse(
            TerminalDirectoryTracker.looksLikeShellPromptReturnBeforeCursor(in: session.terminal),
            "Bare AI CLI `❯ ` framed by box rules must not trigger shell prompt reset"
        )

        // 5. Alternate-screen AI CLI (OpenCode / Codex / tmux): `OC | ` stripped, explicit title protected from generic overwrites
        let altSession = SSHTerminalSession(server: server, isDemo: true, presenter: AuthenticationPresenter())
        altSession.showPreview()
        altSession.hostCurrentDirectoryUpdate(source: altSession.terminal, directory: "file://dev-mac/Users/deploy/data/ios/sshmon")
        altSession.recordSubmittedCommandLine("deploy@dev-mac:~/data/ios/sshmon % opencode")
        altSession.terminal.feed(text: "\u{1b}[?1049h\u{1b}[2J\u{1b}[H")
        XCTAssertTrue(altSession.inAlternateScreen)

        altSession.setTerminalTitle(source: altSession.terminal, title: "OC | Refactor SFTP queue")
        XCTAssertEqual(altSession.activeCommand, "Refactor SFTP queue")
        let altLabel = altSession.tabDisplayLabel()
        XCTAssertEqual(altLabel.primary, "Refactor SFTP queue")
        XCTAssertFalse(altLabel.isMonospaced, "Alternate-screen AI CLI conversation title must use proportional UI typography")

        // Generic `OpenCode` or `2.1.76` must NOT clobber the explicit conversation title inside alt screen
        altSession.setTerminalTitle(source: altSession.terminal, title: "OpenCode")
        XCTAssertEqual(altSession.activeCommand, "Refactor SFTP queue")
        altSession.setTerminalTitle(source: altSession.terminal, title: "2.1.76")
        XCTAssertEqual(altSession.activeCommand, "Refactor SFTP queue")
    }
}
