import SSHMonShared
import AppKit
import Foundation
import SSHMonTestSupport
@testable import SwiftTerm
import XCTest
@testable import SSHMonApp
@testable import SSHMonCore
@testable import SSHMonSSHMac

@MainActor
private final class UpgradeTestClipboard: TerminalClipboard {
    private var stored: String?
    func clearContents() -> Int { stored = nil; return 1 }
    func setString(_ string: String, forType dataType: NSPasteboard.PasteboardType) -> Bool { stored = string; return true }
    func string(forType dataType: NSPasteboard.PasteboardType) -> String? { stored }
}

final class TerminalArchitectureUpgradeTests: XCTestCase {

    // MARK: - 1. Shared Metal Surface, Ligatures, Scrollback, OSC 52 Policy & Visual Bell

    @MainActor
    func testMetalDefaultFallbackLigaturesScrollbackOSC52PolicyAndVisualBell() async throws {
        _ = NSApplication.shared
        let isolatedDefaults = AirTTYPreferences()

        let server = ServerDefinition(name: "gpu-edge", host: "10.0.0.42", username: "deploy")

        // 1A. macOS unconditionally hosts the shared Metal MacTerminalSurfaceView (zero legacy toggle)
        let appearanceStore = TerminalAppearanceStore(defaults: isolatedDefaults)
        XCTAssertTrue(appearanceStore.ligaturesEnabled)
        XCTAssertEqual(SSHTerminalAppearance.clampScrollbackLimit(500), 1_000)
        XCTAssertEqual(SSHTerminalAppearance.clampScrollbackLimit(250_000), 100_000)
        XCTAssertEqual(SSHTerminalAppearance.clampScrollbackLimit(50_000), 50_000)
        appearanceStore.scrollbackLines = 500
        XCTAssertEqual(appearanceStore.scrollbackLines, 1_000)
        appearanceStore.scrollbackLines = 250_000
        XCTAssertEqual(appearanceStore.scrollbackLines, 100_000)
        appearanceStore.scrollbackLines = 50_000
        XCTAssertEqual(appearanceStore.scrollbackLines, 50_000)

        let session = SSHTerminalSession(server: server, isDemo: true, appearanceStore: makeTestAppearanceStore())
        defer { session.stop() }
        XCTAssertTrue(session.terminal.surfaceHost as AnyObject === session.surfaceView)
        XCTAssertTrue(session.surfaceView.superview === session.terminal)

        // 1B. Programming Font Ligatures & Configurable Scrollback Limit (1,000–100,000 via TerminalAppearanceStore)
        XCTAssertTrue(session.fontLigaturesEnabled)
        XCTAssertTrue(session.terminal.fontLigaturesEnabled)
        session.toggleFontLigatures()
        XCTAssertFalse(session.fontLigaturesEnabled)
        XCTAssertFalse(session.terminal.fontLigaturesEnabled)

        session.selectScrollbackLimit(50_000)
        XCTAssertEqual(session.scrollbackLimit, 50_000)
        XCTAssertEqual(session.terminal.appearanceInput.scrollbackLines, 50_000)

        // 1C. OSC 52 Clipboard Policy (`Allow` / `Toast Confirm` / `Block` via TerminalAppearanceStore; default `.confirmToast`)
        XCTAssertEqual(appearanceStore.osc52Policy, .confirmToast)
        appearanceStore.osc52Policy = .allow
        XCTAssertEqual(TerminalAppearanceStore(defaults: isolatedDefaults).osc52Policy, .allow)
        appearanceStore.osc52Policy = .confirmToast
        XCTAssertEqual(TerminalAppearanceStore(defaults: isolatedDefaults).osc52Policy, .confirmToast)

        let testBoard = UpgradeTestClipboard()
        session.terminal.clipboard = testBoard

        session.setOSC52Policy(.block)
        session.terminal.handleOSC52ClipboardCopy(content: Data("secret-blocked".utf8))
        XCTAssertNil(testBoard.string(forType: .string))
        XCTAssertNil(session.host.overlay.pendingOSC52Clipboard)

        session.setOSC52Policy(.confirmToast)
        session.terminal.handleOSC52ClipboardCopy(content: Data("staged-token-42".utf8))
        XCTAssertNil(testBoard.string(forType: .string), "Toast Confirm policy must stage before touching clipboard")
        let firstPending = try XCTUnwrap(session.host.overlay.pendingOSC52Clipboard)
        XCTAssertEqual(firstPending.text, "staged-token-42")

        session.dismissPendingOSC52Clipboard(id: firstPending.id)
        XCTAssertNil(session.host.overlay.pendingOSC52Clipboard)
        XCTAssertNil(testBoard.string(forType: .string))

        // TOCTOU protection: request A replaced by request B invalidates all stale actions targeting A.
        session.terminal.handleOSC52ClipboardCopy(content: Data("request-A-previewed".utf8))
        let requestA = try XCTUnwrap(session.host.overlay.pendingOSC52Clipboard)
        session.terminal.handleOSC52ClipboardCopy(content: Data("request-B-unconfirmed".utf8))
        let requestB = try XCTUnwrap(session.host.overlay.pendingOSC52Clipboard)
        XCTAssertNotEqual(requestA.id, requestB.id)
        XCTAssertEqual(requestB.text, "request-B-unconfirmed")

        session.confirmPendingOSC52Clipboard(id: requestA.id, alwaysAllow: false)
        XCTAssertNil(testBoard.string(forType: .string), "Stale confirm for A must not copy replacement B")
        XCTAssertEqual(session.host.overlay.pendingOSC52Clipboard?.id, requestB.id)

        session.confirmPendingOSC52Clipboard(id: requestA.id, alwaysAllow: true)
        XCTAssertNil(testBoard.string(forType: .string), "Stale always-allow for A must not copy B")
        XCTAssertEqual(session.osc52Policy, .confirmToast, "Stale always-allow for A must not persist .allow")
        XCTAssertEqual(session.host.overlay.pendingOSC52Clipboard?.id, requestB.id)

        session.dismissPendingOSC52Clipboard(id: requestA.id)
        XCTAssertEqual(session.host.overlay.pendingOSC52Clipboard?.id, requestB.id, "Stale dismiss for A must not clear B")

        session.confirmPendingOSC52Clipboard(id: requestB.id, alwaysAllow: false)
        XCTAssertNil(session.host.overlay.pendingOSC52Clipboard)
        XCTAssertEqual(testBoard.string(forType: .string), "request-B-unconfirmed")

        // Replaying confirm with already-consumed B id must be a no-op and never flip policy to .allow.
        session.confirmPendingOSC52Clipboard(id: requestB.id, alwaysAllow: true)
        XCTAssertEqual(session.osc52Policy, .confirmToast)

        // 1D. Visual Bell (120ms CALayer flash without subview mutation)
        let initialSubviews = session.terminal.subviews.count
        session.isPresented = false
        session.setVisualBellEnabled(true)

        session.triggerBell()
        XCTAssertEqual(session.terminal.subviews.count, initialSubviews, "Visual bell must never mutate SSHShellView.subviews")
        XCTAssertTrue(session.terminal.isVisualBellFlashing)
        XCTAssertTrue(session.bellActive)

        let flash = try XCTUnwrap(session.terminal.visualBellTask)
        await flash.value
        XCTAssertFalse(session.terminal.isVisualBellFlashing, "Visual bell flash must auto-clear after ~120ms")
    }

    // MARK: - 2. OSC 133 Prompt Jump, Copy Output, Gutter, Sticky Banner & Zero-Invasion Hook

    @MainActor
    func testOSC133PromptJumpCopyOutputGutterStickyBannerAndZeroInvasionShellHooks() async throws {
        _ = NSApplication.shared
        let route = AirTTYRoute(kind: .direct, engine: .sshcore, rttMs: 5, observedAt: .now)
        let service = FakeConnectionService(defaultRoute: route)
        let server = ServerDefinition(name: "osc133-host", host: "10.0.1.9", username: "deploy")
        let session = SSHTerminalSession(
            server: server,
            isDemo: false,
            connectionService: service,
            appearanceStore: makeTestAppearanceStore()
        )
        session.shellIntegrationAutoInject = false
        defer { session.stop() }

        let testBoard = UpgradeTestClipboard()
        session.terminal.clipboard = testBoard

        let baselineSubviews = session.terminal.subviews.count
        session.terminal.frame = NSRect(x: 0, y: 0, width: 720, height: 220)
        let container = TerminalContainer(terminal: session.terminal)
        container.frame = NSRect(x: 0, y: 0, width: 720, height: 220)
        container.layoutSubtreeIfNeeded()
        session.refreshDimensions()

        let pty = try await openAirTTYTestTerminal(session, using: service, route: route)
        let core = try XCTUnwrap(session.core)

        // Feed 2 finished commands + 1 long command so prompt #1 & #2 scroll above viewport
        var feedPayload = ""
        feedPayload += "\u{1b}]133;A\u{07}deploy@host:~$ \u{1b}]133;B\u{07}echo first-pass\r\n"
        feedPayload += "\u{1b}]133;C\u{07}first-output-line-1\r\nfirst-output-line-2\r\n\u{1b}]133;D;0\u{07}"
        feedPayload += "\u{1b}]133;A\u{07}deploy@host:~$ \u{1b}]133;B\u{07}false\r\n"
        feedPayload += "\u{1b}]133;C\u{07}error: command failed\r\n\u{1b}]133;D;127\u{07}"
        feedPayload += "\u{1b}]133;A\u{07}deploy@host:~$ \u{1b}]133;B\u{07}seq 1 40\r\n\u{1b}]133;C\u{07}"
        for lineIdx in 1...40 {
            feedPayload += "row-\(lineIdx)\r\n"
        }
        feedPayload += "\u{1b}]133;D;0\u{07}"
        feedPayload += "\u{1b}]133;A\u{07}deploy@host:~$ \u{1b}]133;B\u{07}"
        pty.emitOutput(feedPayload)
        _ = try await waitForAirTTYTerminalOutput(session, containing: "row-40")
        await session.terminal.refreshSemanticSnapshot(force: true)

        let snapshot = await core.semanticSnapshot()
        XCTAssertGreaterThanOrEqual(snapshot.blocks.count, 3)

        // Copy Last Command Output vs Copy Command + Output
        let copiedOutput = await session.terminal.copyLastCommandOutput(includeCommand: false)
        XCTAssertTrue(copiedOutput)
        let outputOnly = try XCTUnwrap(testBoard.string(forType: .string))
        XCTAssertTrue(outputOnly.contains("row-1"))
        XCTAssertTrue(outputOnly.contains("row-40"))
        XCTAssertFalse(outputOnly.contains("seq 1 40"))

        let copiedCmdAndOutput = await session.terminal.copyLastCommandOutput(includeCommand: true)
        XCTAssertTrue(copiedCmdAndOutput)
        let cmdAndOutput = try XCTUnwrap(testBoard.string(forType: .string))
        XCTAssertTrue(cmdAndOutput.contains("seq 1 40"))
        XCTAssertTrue(cmdAndOutput.contains("row-40"))

        // Jump to previous prompt (`⇧⌘↑`) lands inside the 40-line command; scrolling down 3 lines triggers Sticky Command Banner!
        try await waitForAirTTYTerminalState("scrollback published to main actor") {
            core.state.scroll.bottomLine > 0
        }
        let yBaseBefore = core.state.scroll.bottomLine
        XCTAssertGreaterThan(yBaseBefore, 0)
        XCTAssertTrue(session.terminal.jumpToPreviousCommandPrompt())
        let thirdPromptRow = core.state.scroll.topLine
        XCTAssertLessThan(thirdPromptRow, yBaseBefore)

        // Scroll slightly below `seq 1 40`'s prompt row so its output fills the top of the viewport -> Sticky Banner appears!
        session.terminal.jumpToBufferRow(min(yBaseBefore - 1, thirdPromptRow + 3))
        session.refreshStickyCommandBanner()
        let banner = try XCTUnwrap(session.host.overlay.stickyCommandBanner, "Sticky command banner must surface when scrolled inside long command output")
        XCTAssertTrue(banner.commandText.contains("seq 1 40"))

        // Jump further up to `false` (exit 127) and `echo first-pass` (exit 0), then `⇧⌘↓` back down
        XCTAssertTrue(session.terminal.jumpToPreviousCommandPrompt())
        let secondPromptRow = core.state.scroll.topLine
        XCTAssertLessThan(secondPromptRow, thirdPromptRow)
        XCTAssertTrue(session.terminal.jumpToNextCommandPrompt())
        XCTAssertEqual(core.state.scroll.topLine, thirdPromptRow)

        // Return to bottom clears sticky banner
        session.terminal.returnToLatest()
        session.refreshStickyCommandBanner()
        XCTAssertNil(session.host.overlay.stickyCommandBanner)

        // Gutter duration formatting & zero-subview guarantee
        XCTAssertEqual(SemanticCommandGutterView.formatDuration(0.42), "420ms")
        XCTAssertEqual(SemanticCommandGutterView.formatDuration(12.34), "12.3s")
        XCTAssertEqual(SemanticCommandGutterView.formatDuration(125), "2m 5s")
        XCTAssertEqual(session.terminal.subviews.count, baselineSubviews)

        // Zero-invasion shell hook generators (`zsh` / `bash` / `fish` / `auto`) never touch rc files
        for kind in TerminalShellIntegration.ShellKind.allCases {
            let script = TerminalShellIntegration.buildZeroInvasionBootstrapCommand(shell: kind)
            XCTAssertTrue(script.contains("133;A"))
            XCTAssertTrue(script.contains("133;D"))
            XCTAssertFalse(script.contains(".zshrc"))
            XCTAssertFalse(script.contains(".bashrc"))
        }

        // Verify `.auto` includes zsh, bash, AND fish inside single-quoted `eval` guards (fish-safe outer syntax)
        // and executes cleanly in both `/bin/zsh` and `/bin/bash`!
        let autoBootstrap = TerminalShellIntegration.buildZeroInvasionBootstrapCommand(shell: .auto)
        XCTAssertTrue(autoBootstrap.contains("$ZSH_VERSION"))
        XCTAssertTrue(autoBootstrap.contains("$BASH_VERSION"))
        XCTAssertTrue(autoBootstrap.contains("$FISH_VERSION"))
        XCTAssertTrue(autoBootstrap.contains("fish_prompt"))
        XCTAssertFalse(autoBootstrap.hasPrefix(" if "), "Outer `.auto` pipeline must not use POSIX `if ... then ... fi` that breaks fish")

        for shellBinary in ["/bin/zsh", "/bin/bash"] where FileManager.default.isExecutableFile(atPath: shellBinary) {
            let proc = Process()
            let outPipe = Pipe()
            proc.executableURL = URL(fileURLWithPath: shellBinary)
            let verifyCmd = shellBinary.hasSuffix("zsh")
                ? "\(autoBootstrap); __sshmon_precmd; __sshmon_preexec"
                : "\(autoBootstrap); __sshmon_prompt_cmd"
            proc.arguments = ["-c", verifyCmd]
            proc.standardOutput = outPipe
            proc.standardError = Pipe()
            try proc.run()
            proc.waitUntilExit()
            XCTAssertEqual(proc.terminationStatus, 0, "`.auto` bootstrap must run cleanly in \(shellBinary)")
            let emitted = String(decoding: outPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            XCTAssertTrue(emitted.contains("\u{1b}]133;D;0\u{07}"), "\(shellBinary) must emit OSC 133;D")
            XCTAssertTrue(emitted.contains("\u{1b}]7;file://"), "\(shellBinary) must emit OSC 7")
            XCTAssertTrue(emitted.contains("\u{1b}]133;A\u{07}"), "\(shellBinary) must emit OSC 133;A")
        }
    }

    // MARK: - 3. Terminal ⇄ SFTP External Editor (:line) & 1-Click Localhost Port-Forward Bridge

    @MainActor
    func testTerminalSemanticFileClickToSFTPEditorAtLineAndLocalhostOneClickForward() async throws {
        _ = NSApplication.shared
        let server = ServerDefinition(name: "dev-box", host: "10.0.8.15", username: "deploy")
        let session = SSHTerminalSession(server: server, isDemo: true, appearanceStore: makeTestAppearanceStore())
        let sftp = SSHSFTPSession(defaults: .init(), server: server, isDemo: true)
        defer {
            session.stop()
            sftp.stop()
        }
        session.sftpSessionProvider = { sftp }
        session.showPreview()
        sftp.activate()

        // Track live CWD in terminal so relative `./deploy.sh:18:4` resolves against `/home/deploy`
        session.publishVerifiedDirectory("/home/deploy")
        XCTAssertEqual(
            SSHSFTPSession.resolveRemotePath("./src/main.rs", baseDirectory: session.ownWorkingDirectoryForNewTab, homeDirectory: "/home/deploy"),
            "/home/deploy/src/main.rs"
        )

        let jumps = AsyncStream<(URL, SFTPEditorJumpLocation?)>.makeStream()
        sftp.externalEditManager.lineAwareApplicationOpener = { fileURL, _, location in
            jumps.continuation.yield((fileURL, location))
        }

        #if !SSHMON_MAS
        // Verify non-blocking cooperative `runEditorCLI` (zero `Thread.sleep`)
        let trueOK = await SFTPExternalEditManager.runEditorCLI(
            executableURL: URL(fileURLWithPath: "/usr/bin/true"),
            arguments: []
        )
        XCTAssertTrue(trueOK)
        let falseOK = await SFTPExternalEditManager.runEditorCLI(
            executableURL: URL(fileURLWithPath: "/usr/bin/false"),
            arguments: []
        )
        XCTAssertFalse(falseOK)
        #endif

        // Verify Editor CLI `--goto` & URI deep-link builders
        let jumpLoc = SFTPEditorJumpLocation(line: 142, column: 9)
        XCTAssertEqual(
            SFTPExternalEditManager.formatLineTargetArgument(path: "/tmp/main.go", location: jumpLoc),
            "/tmp/main.go:142:9"
        )
        XCTAssertEqual(
            SFTPExternalEditManager.buildEditorDeepLinkURL(scheme: "cursor", filePath: "/tmp/main.go", location: jumpLoc)?.absoluteString,
            "cursor://file/tmp/main.go:142:9"
        )

        // Trigger semantic file hit (`./deploy.sh:18:4`) on terminal session -> opens staged file at line 18, column 4!
        let fileHit = try XCTUnwrap(
            SemanticLinkHit.classify("./deploy.sh:18:4", currentDirectory: session.ownWorkingDirectoryForNewTab)
        )
        XCTAssertEqual(fileHit, .file(path: "/home/deploy/deploy.sh", line: 18, column: 4))
        XCTAssertTrue(session.handleSemanticLinkHit(fileHit, rawLink: "./deploy.sh:18:4", params: [:]))

        let opened = try await nextAirTTYTestEvent(jumps.stream, "editor jump")
        XCTAssertEqual(opened.0.lastPathComponent, "deploy.sh")
        XCTAssertEqual(opened.1, SFTPEditorJumpLocation(line: 18, column: 4))

        // Trigger localhost semantic link click (`http://localhost:5173/preview?hot=1`) -> inline prompt -> 1-click forward & browser open!
        var openedBrowserURLs: [URL] = []
        let openedURL = AsyncStream<URL>.makeStream()
        session.terminal.browserOpener = { openedBrowserURLs.append($0); openedURL.continuation.yield($0) }
        session.ephemeralPortForwarder = { remotePort, _ in
            XCTAssertEqual(remotePort, 5173)
            return 55173
        }

        let localhostURL = try XCTUnwrap(URL(string: "http://localhost:5173/preview?hot=1"))
        let localhostHit = SemanticLinkHit.localhost(localhostURL, port: 5173)
        XCTAssertTrue(session.handleSemanticLinkHit(localhostHit, rawLink: localhostURL.absoluteString, params: [:]))
        XCTAssertEqual(session.linkChrome.pendingLocalhostForward?.remotePort, 5173)
        XCTAssertTrue(openedBrowserURLs.isEmpty, "Must prompt for 1-click forward before opening unforwarded localhost")

        session.confirmPendingLocalhostForward()
        try await nextAirTTYTestEvent(openedURL.stream, "forward opens browser")
        XCTAssertEqual(openedBrowserURLs.first?.absoluteString, "http://127.0.0.1:55173/preview?hot=1")
        XCTAssertEqual(session.linkChrome.activeEphemeralForwards.first?.localPort, 55173)

        // Second click on same remote port reuses active ephemeral forward immediately without re-prompting!
        XCTAssertTrue(session.handleSemanticLinkHit(localhostHit, rawLink: localhostURL.absoluteString, params: [:]))
        XCTAssertNil(session.linkChrome.pendingLocalhostForward)
        XCTAssertEqual(openedBrowserURLs.count, 2)
        XCTAssertEqual(openedBrowserURLs.last?.absoluteString, "http://127.0.0.1:55173/preview?hot=1")

        // Verify AppModel multi-port ephemeral forward coexistence (`:3000` + `:5173`) & cleanup on session stop!
        let appModel = AppModel(isDemo: true)
        let modelHost = try XCTUnwrap(appModel.servers.first)
        let modelSession = try XCTUnwrap(appModel.terminalSession(for: modelHost.id))
        let bound3000 = try await appModel.establishEphemeralLocalPortForward(
            for: modelHost.id,
            ownerSessionID: modelSession.id.rawValue,
            remotePort: 3000
        )
        let bound5173 = try await appModel.establishEphemeralLocalPortForward(
            for: modelHost.id,
            ownerSessionID: modelSession.id.rawValue,
            remotePort: 5173
        )
        XCTAssertEqual(appModel.existingActiveBoundLocalPort(for: modelHost.id, remotePort: 3000), bound3000)
        XCTAssertEqual(appModel.existingActiveBoundLocalPort(for: modelHost.id, remotePort: 5173), bound5173)
        XCTAssertEqual(appModel.portForwards.ephemeralRules(for: modelHost.id).count, 2)

        modelSession.linkChrome.activeEphemeralForwards = [
            SSHTerminalSession.EphemeralPortForward(
                ruleID: UUID(),
                localPort: bound3000,
                remotePort: 3000,
                localURL: URL(string: "http://127.0.0.1:\(bound3000)")!
            )
        ]
        modelSession.stop()
        XCTAssertTrue(appModel.portForwards.ephemeralRules(for: modelHost.id).isEmpty)
        await appModel.shutdown()
    }
}
