import AppKit
import SSHMonTestSupport
import SwiftUI
import XCTest
@testable import SwiftTerm
@testable import SSHMonApp
@testable import SSHMonCore
@testable import SSHMonSSHMac

final class SSHTerminalConversationAndStatusBarTests: XCTestCase {

    @MainActor
    private func submitPromptLine(
        _ line: String,
        clearScreen: Bool = true,
        pty: FakePTYHandle,
        session: SSHTerminalSession
    ) async throws {
        let core = try XCTUnwrap(session.core)
        let prefix = clearScreen ? "\u{1b}[2J\u{1b}[H" : "\r\n"
        pty.emitOutput(prefix + line)
        let marker = String(line.trimmingCharacters(in: .whitespacesAndNewlines).suffix(12))
        if !marker.isEmpty {
            _ = try await waitForAirTTYTerminalOutput(session, containing: marker)
        } else {
            await core.waitUntilParserIdle()
        }
        core.send(.key(TerminalKeyEvent(key: .functional(.enter), text: "\r")))
        await core.waitUntilParserIdle()
    }

    @MainActor
    func testInteractiveCLIPromptExtractionSlashCommandsAndGreetingUpgrade() async throws {
        _ = NSApplication.shared

        // 1. Generic interactive CLI title classification (single owner: SSHMonCore.TitleResolver)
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

        // 3. End-to-end session conversation title lifecycle without official OSC title (custom API relay scenario)
        let route = AirTTYRoute(kind: .direct, engine: .sshcore, rttMs: 6, observedAt: .now)
        let service = FakeConnectionService(defaultRoute: route)
        let server = ServerDefinition(name: "dev-mac", host: "127.0.0.1", username: "deploy")
        let session = SSHTerminalSession(
            server: server,
            isDemo: false,
            connectionService: service,
            appearanceStore: makeTestAppearanceStore()
        )
        session.shellIntegrationAutoInject = false
        defer { session.stop() }
        let pty = try await openAirTTYTestTerminal(session, using: service, route: route)

        pty.emitOutput("\u{1b}]7;file://dev-mac/Users/deploy/data/ios/sshmon\u{07}")
        try await waitForAirTTYTerminalState("cwd updated") {
            session.fullRemoteDirectory == "/Users/deploy/data/ios/sshmon"
        }

        try await submitPromptLine("deploy@dev-mac:~/data/ios/sshmon % claude", pty: pty, session: session)
        pty.emitOutput("\u{1b}[>1u\u{1b}[?25l\u{1b}]0;✳ Claude Code\u{07}")
        try await waitForAirTTYTerminalState("generic Claude Code title") {
            session.activeCommand == "Claude Code" && session.tabActivityState == .interactiveIdle
        }

        // Tiny greeting ("你好", <= 4 chars) sets initial topic, then upgrades when real task prompt arrives
        try await submitPromptLine("❯ 你好", pty: pty, session: session)
        try await waitForAirTTYTerminalState("greeting topic") { session.activeCommand == "你好" }

        try await submitPromptLine("❯ 帮我优化登录接口并补充测试", pty: pty, session: session)
        try await waitForAirTTYTerminalState("upgraded topic") {
            session.activeCommand == "帮我优化登录接口并补充测试"
        }
        let label = session.tabDisplayLabel()
        XCTAssertEqual(label.primary, "帮我优化登录接口并补充测试")
        XCTAssertFalse(label.isMonospaced, "Conversation title in top tab must use proportional UI typography")

        // Subsequent generic spinner/idle OSC 0 titles ("⠋ Claude Code", "✳ Claude Code") must NEVER clobber user topic
        pty.emitOutput("\u{1b}]0;⠋ Claude Code\u{07}")
        try await waitForAirTTYTerminalState("spinner busy") { session.tabActivityState == .runningCommand }
        XCTAssertEqual(session.activeCommand, "帮我优化登录接口并补充测试")

        pty.emitOutput("\u{1b}]0;✳ Claude Code\u{07}")
        try await waitForAirTTYTerminalState("spinner idle") { session.tabActivityState == .interactiveIdle }
        XCTAssertEqual(session.activeCommand, "帮我优化登录接口并补充测试")

        // Follow-up short replies ("继续") and `/usage` / `/compact` must NOT overwrite substantive conversation topic
        try await submitPromptLine("❯ 继续", pty: pty, session: session)
        XCTAssertEqual(session.activeCommand, "帮我优化登录接口并补充测试")
        try await submitPromptLine("❯ /usage", pty: pty, session: session)
        XCTAssertEqual(session.activeCommand, "帮我优化登录接口并补充测试")
        try await submitPromptLine("❯ /compact", pty: pty, session: session)
        XCTAssertEqual(session.activeCommand, "帮我优化登录接口并补充测试")
    }

    @MainActor
    func testOfficialOSCTitleLocksConversationAndClearResetsForNewTopic() async throws {
        _ = NSApplication.shared
        let route = AirTTYRoute(kind: .direct, engine: .sshcore, rttMs: 6, observedAt: .now)
        let service = FakeConnectionService(defaultRoute: route)
        let server = ServerDefinition(name: "ai-node", host: "127.0.0.1", username: "deploy")
        let session = SSHTerminalSession(
            server: server,
            isDemo: false,
            connectionService: service,
            appearanceStore: makeTestAppearanceStore()
        )
        session.shellIntegrationAutoInject = false
        defer { session.stop() }
        let pty = try await openAirTTYTestTerminal(session, using: service, route: route)

        pty.emitOutput("\u{1b}]7;file://ai-node/Users/deploy/projects/sshmon\u{07}")
        try await waitForAirTTYTerminalState("cwd set") {
            session.fullRemoteDirectory == "/Users/deploy/projects/sshmon"
        }

        try await submitPromptLine("deploy@ai-node:~/projects/sshmon % claude", pty: pty, session: session)
        pty.emitOutput("\u{1b}[>1u\u{1b}[?25l")
        try await submitPromptLine("❯ 你好", pty: pty, session: session)
        try await waitForAirTTYTerminalState("greeting set") { session.activeCommand == "你好" }

        // 1. Official non-generic OSC 0 conversation title overrides initial prompt and locks explicit title
        pty.emitOutput("\u{1b}]0;✳ 修复磁盘 IO 监控\u{07}")
        try await waitForAirTTYTerminalState("official OSC title locked") {
            session.activeCommand == "修复磁盘 IO 监控"
        }
        XCTAssertEqual(session.tabDisplayLabel().primary, "修复磁盘 IO 监控")
        XCTAssertFalse(session.tabDisplayLabel().isMonospaced)

        // Longer user follow-ups and generic OSC titles must NOT overwrite locked official OSC title
        try await submitPromptLine("❯ 请再顺便检查一下内存历史曲线的采样间隔设置是否正确", pty: pty, session: session)
        XCTAssertEqual(session.activeCommand, "修复磁盘 IO 监控")
        pty.emitOutput("\u{1b}]0;✳ Claude Code\u{07}\u{1b}]0;◇ Ready (sshmon)\u{07}")
        await session.core?.waitUntilParserIdle()
        XCTAssertEqual(session.activeCommand, "修复磁盘 IO 监控")

        // 2. Submitting `/clear` resets conversation title back to directory-scoped AI label until next topic
        try await submitPromptLine("❯ /clear", pty: pty, session: session)
        try await waitForAirTTYTerminalState("title cleared") { session.activeCommand.isEmpty }
        let clearedLabel = session.tabDisplayLabel()
        XCTAssertEqual(clearedLabel.primary, "AI · sshmon")
        XCTAssertFalse(clearedLabel.isMonospaced)

        // Next user prompt in the fresh session becomes the new conversation title
        try await submitPromptLine("❯ 重构 SFTP 并发上传队列", pty: pty, session: session)
        try await waitForAirTTYTerminalState("new topic after clear") {
            session.activeCommand == "重构 SFTP 并发上传队列"
        }
        XCTAssertEqual(session.tabDisplayLabel().primary, "重构 SFTP 并发上传队列")
    }

    @MainActor
    func testObservedRelayAndBottomTelemetryStripLayout() {
        _ = NSApplication.shared

        let directSSHServer = ServerDefinition(name: "prod-ssh", host: "10.0.1.8", username: "ubuntu")
        let sshSession = SSHTerminalSession(server: directSSHServer, isDemo: true, appearanceStore: makeTestAppearanceStore())
        sshSession.showPreview()
        XCTAssertNil(sshSession.connectionRoute)
        XCTAssertNil(sshSession.latencyMilliseconds)
        let meshServer = ServerDefinition(
            name: "office-mac", host: "peer.local", peerNodeID: "node-office-01", isPeerSelfHost: true
        )
        let meshSession = SSHTerminalSession(server: meshServer, isDemo: false, appearanceStore: makeTestAppearanceStore())
        meshSession.status = .connecting
        XCTAssertEqual(meshSession.routeSource.summary(languageCode: "zh"), "等待路由")
        meshSession.sessionSnapshot = .init(
            route: .init(kind: .meshRelay, rttMs: -1, observedAt: .now), state: .connected
        )
        XCTAssertTrue(meshSession.isRelayFallback)
        XCTAssertEqual(meshSession.routeSource.summary(languageCode: "zh"), "Mesh 中继")
        meshSession.sessionSnapshot = nil
        meshSession.stop()
        XCTAssertNil(meshSession.connectionRoute)
        XCTAssertFalse(meshSession.isRelayFallback)

        // Mount SSHTerminalPane with monitorCollapsed = true to exercise bottom status bar + Sparkline gauges
        let hostState = HostState(server: directSSHServer, isDemo: true, defaults: .init())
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
    func testAICLIHiddenCursorFooterPromptScanNoiseRejectionAndAltScreenTitles() async throws {
        _ = NSApplication.shared
        let route = AirTTYRoute(kind: .direct, engine: .sshcore, rttMs: 6, observedAt: .now)
        let service = FakeConnectionService(defaultRoute: route)
        let server = ServerDefinition(name: "dev-mac", host: "127.0.0.1", username: "deploy")
        let session = SSHTerminalSession(
            server: server,
            isDemo: false,
            connectionService: service,
            appearanceStore: makeTestAppearanceStore()
        )
        session.shellIntegrationAutoInject = false
        defer { session.stop() }
        let pty = try await openAirTTYTestTerminal(session, using: service, route: route)
        let core = try XCTUnwrap(session.core)

        pty.emitOutput("\u{1b}]7;file://dev-mac/Users/deploy/data/ios/sshmon\u{07}")
        try await waitForAirTTYTerminalState("cwd set") {
            session.fullRemoteDirectory == "/Users/deploy/data/ios/sshmon"
        }

        // Enter Claude Code
        try await submitPromptLine("deploy@dev-mac:~/data/ios/sshmon % claude", pty: pty, session: session)
        try await waitForAirTTYTerminalState("interactive idle") { session.tabActivityState == .interactiveIdle }

        // 1. Simulate real Claude Code Ink TUI: hidden cursor parked on the bottom footer bar,
        // NOT on the `❯ <prompt>` row above it!
        pty.emitOutput(
            "\u{1b}[2J\u{1b}[H\u{1b}[?25l"
            + "──────────────────────────────────────────────\r\n"
            + "❯ 修复 SSH 终端上滑动花屏和输入延迟\r\n"
            + "──────────────────────────────────────────────\r\n"
            + "  ⏵⏵ bypass permissions on (shift+tab to cycle)   ? for shortcuts"
        )
        _ = try await waitForAirTTYTerminalOutput(session, containing: "shortcuts")
        core.send(.key(TerminalKeyEvent(key: .functional(.enter), text: "\r")))
        try await waitForAirTTYTerminalState("footer prompt extracted") {
            session.activeCommand == "修复 SSH 终端上滑动花屏和输入延迟"
        }

        // Footer/chrome strings passed directly to resolver must ALSO be rejected
        XCTAssertNil(TitleResolver.extractInteractiveCLIPromptTopic(
            fromEchoedRow: "  ⏵⏵ bypass permissions on (shift+tab to cycle)"
        ).topic)
        XCTAssertNil(TitleResolver.extractInteractiveCLIPromptTopic(
            fromEchoedRow: "? for shortcuts"
        ).topic)

        // 2. Oh-My-Zsh OSC 1 bare directory basename (`sshmon`), Claude binary version (`2.1.76`),
        // `node`, and Gemini `Working... (sshmon)` must NEVER overwrite or lock the conversation title
        pty.emitOutput(
            "\u{1b}]1;sshmon\u{07}"
            + "\u{1b}]1;2.1.76\u{07}"
            + "\u{1b}]0;2.1.76\u{07}"
            + "\u{1b}]0;node\u{07}"
            + "\u{1b}]0;✦ Working... (sshmon)\u{07}"
        )
        try await waitForAirTTYTerminalState("working busy") { session.tabActivityState == .runningCommand }
        XCTAssertEqual(session.activeCommand, "修复 SSH 终端上滑动花屏和输入延迟")

        // 3. Alternate-screen AI CLI (OpenCode / Codex / tmux): `OC | ` stripped, explicit title protected from generic overwrites
        let altService = FakeConnectionService(defaultRoute: route)
        let altSession = SSHTerminalSession(
            server: server,
            isDemo: false,
            connectionService: altService,
            appearanceStore: makeTestAppearanceStore()
        )
        altSession.shellIntegrationAutoInject = false
        defer { altSession.stop() }
        let altPTY = try await openAirTTYTestTerminal(altSession, using: altService, route: route)

        altPTY.emitOutput("\u{1b}]7;file://dev-mac/Users/deploy/data/ios/sshmon\u{07}")
        try await submitPromptLine("deploy@dev-mac:~/data/ios/sshmon % opencode", pty: altPTY, session: altSession)
        altPTY.emitOutput("\u{1b}[?1049h\u{1b}[2J\u{1b}[H")
        try await waitForAirTTYTerminalState("alt screen active") { altSession.inAlternateScreen }

        altPTY.emitOutput("\u{1b}]0;OC | Refactor SFTP queue\u{07}")
        try await waitForAirTTYTerminalState("OC title set") {
            altSession.activeCommand == "Refactor SFTP queue"
        }
        let altLabel = altSession.tabDisplayLabel()
        XCTAssertEqual(altLabel.primary, "Refactor SFTP queue")
        XCTAssertFalse(altLabel.isMonospaced, "Alternate-screen AI CLI conversation title must use proportional UI typography")

        // Generic `OpenCode` or `2.1.76` must NOT clobber the explicit conversation title inside alt screen
        altPTY.emitOutput("\u{1b}]0;OpenCode\u{07}\u{1b}]0;2.1.76\u{07}")
        await altSession.core?.waitUntilParserIdle()
        XCTAssertEqual(altSession.activeCommand, "Refactor SFTP queue")
    }
}
