import AppKit
import Foundation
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

    // MARK: - 1. Default Metal + Fallback, Ligatures, Scrollback, OSC 52 Policy & Visual Bell

    @MainActor
    func testMetalDefaultFallbackLigaturesScrollbackOSC52PolicyAndVisualBell() async throws {
        _ = NSApplication.shared
        let suiteName = "com.sshmon.tests.term.upgrade.\(UUID().uuidString)"
        let isolatedDefaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { isolatedDefaults.removePersistentDomain(forName: suiteName) }

        // 1A. Default Metal preference is true when Metal device is available, and false when unavailable
        XCTAssertTrue(SSHTerminalSession.preferredMetalRendererEnabled(defaults: isolatedDefaults, hardwareSupported: true))
        XCTAssertFalse(SSHTerminalSession.preferredMetalRendererEnabled(defaults: isolatedDefaults, hardwareSupported: false))

        // Automatic runtime fallback when Metal device is unavailable (`MTLCreateSystemDefaultDevice() == nil`)
        let server = ServerDefinition(name: "gpu-edge", host: "10.0.0.42", username: "deploy")
        let fallbackSession = SSHTerminalSession(server: server, isDemo: true, appearanceStore: makeTestAppearanceStore())
        fallbackSession.metalDeviceAvailableOverrideForTesting = false
        fallbackSession.metalRendererEnabled = true
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 360),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = fallbackSession.terminal
        fallbackSession.applyMetalRendererPreference()
        XCTAssertFalse(fallbackSession.metalRendererEnabled, "Must fall back automatically when Metal device is nil")
        XCTAssertFalse(fallbackSession.canvasState.metalRendererEnabled)
        #if canImport(MetalKit)
        XCTAssertFalse(fallbackSession.terminal.isUsingMetalRenderer)
        #endif
        window.contentView = nil
        window.close()
        fallbackSession.stop()

        // 1B. Programming Font Ligatures & Configurable Scrollback Limit (1,000–100,000 via TerminalAppearanceStore)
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
        XCTAssertTrue(session.fontLigaturesEnabled)
        XCTAssertTrue(session.terminal.fontLigaturesEnabled)
        session.toggleFontLigatures()
        XCTAssertFalse(session.fontLigaturesEnabled)
        XCTAssertFalse(session.terminal.fontLigaturesEnabled)

        session.selectScrollbackLimit(50_000)
        XCTAssertEqual(session.scrollbackLimit, 50_000)
        XCTAssertEqual(session.terminal.getTerminal().options.scrollback, 50_000)

        // 1C. OSC 52 Clipboard Policy (`Allow` / `Toast Confirm` / `Block` via TerminalAppearanceStore)
        XCTAssertEqual(appearanceStore.osc52Policy, .allow)
        appearanceStore.osc52Policy = .confirmToast
        XCTAssertEqual(TerminalAppearanceStore(defaults: isolatedDefaults).osc52Policy, .confirmToast)

        let testBoard = UpgradeTestClipboard()
        session.terminal.clipboard = testBoard

        session.setOSC52Policy(.block)
        session.terminal.handleOSC52ClipboardCopy(content: Data("secret-blocked".utf8))
        XCTAssertNil(testBoard.string(forType: .string))
        XCTAssertNil(session.overlayState.pendingOSC52Clipboard)

        session.setOSC52Policy(.confirmToast)
        session.terminal.handleOSC52ClipboardCopy(content: Data("staged-token-42".utf8))
        XCTAssertNil(testBoard.string(forType: .string), "Toast Confirm policy must stage before touching clipboard")
        XCTAssertEqual(session.overlayState.pendingOSC52Clipboard?.text, "staged-token-42")

        session.dismissPendingOSC52Clipboard()
        XCTAssertNil(session.overlayState.pendingOSC52Clipboard)
        XCTAssertNil(testBoard.string(forType: .string))

        session.terminal.handleOSC52ClipboardCopy(content: Data("approved-token-99".utf8))
        session.confirmPendingOSC52Clipboard(alwaysAllow: false)
        XCTAssertNil(session.overlayState.pendingOSC52Clipboard)
        XCTAssertEqual(testBoard.string(forType: .string), "approved-token-99")

        // 1D. Visual Bell (120ms CALayer flash without subview mutation + unfocused user attention request)
        let initialSubviews = session.terminal.subviews.count
        var attentionRequests: [NSApplication.RequestUserAttentionType] = []
        session.onRequestUserAttentionForTesting = { attentionRequests.append($0) }
        session.isAppActiveOverrideForTesting = false
        session.isPresented = false
        session.setVisualBellEnabled(true)

        session.triggerBell()
        XCTAssertEqual(session.terminal.subviews.count, initialSubviews, "Visual bell must never mutate SSHShellView.subviews")
        XCTAssertEqual(session.terminal.visualBellFlashCountForTesting, 1)
        XCTAssertTrue(session.terminal.isVisualBellFlashing)
        XCTAssertEqual(attentionRequests, [.informationalRequest])

        try await Task.sleep(for: .milliseconds(160))
        XCTAssertFalse(session.terminal.isVisualBellFlashing, "Visual bell flash must auto-clear after ~120ms")

        // Focused terminal suppresses Dock bounce / user attention
        let keyWin = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        keyWin.isReleasedWhenClosed = false
        keyWin.contentView = session.terminal
        keyWin.makeKeyAndOrderFront(nil)
        session.isPresented = true
        session.isAppActiveOverrideForTesting = true
        let priorCount = attentionRequests.count
        if keyWin.isKeyWindow {
            session.triggerBell()
            XCTAssertEqual(attentionRequests.count, priorCount)
        }
        keyWin.contentView = nil
        keyWin.close()
    }

    // MARK: - 2. OSC 133 Prompt Jump, Copy Output, Gutter, Sticky Banner & Zero-Invasion Hook

    @MainActor
    func testOSC133PromptJumpCopyOutputGutterStickyBannerAndZeroInvasionShellHooks() throws {
        _ = NSApplication.shared
        let server = ServerDefinition(name: "osc133-host", host: "10.0.1.9", username: "deploy")
        let session = SSHTerminalSession(server: server, isDemo: true, appearanceStore: makeTestAppearanceStore())
        defer { session.stop() }

        let testBoard = UpgradeTestClipboard()
        session.terminal.clipboard = testBoard

        let baselineSubviews = session.terminal.subviews.count
        session.terminal.frame = NSRect(x: 0, y: 0, width: 720, height: 220)
        let container = TerminalContainer(terminal: session.terminal)
        container.frame = NSRect(x: 0, y: 0, width: 720, height: 220)
        container.layoutSubtreeIfNeeded()
        session.refreshDimensions()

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
        session.terminal.feed(text: feedPayload)

        let blocks = session.terminal.getTerminal().semanticCommandBlocks
        XCTAssertGreaterThanOrEqual(blocks.count, 3)

        // Copy Last Command Output vs Copy Command + Output
        XCTAssertTrue(session.terminal.copyLastCommandOutput(includeCommand: false))
        let outputOnly = try XCTUnwrap(testBoard.string(forType: .string))
        XCTAssertTrue(outputOnly.contains("row-1"))
        XCTAssertTrue(outputOnly.contains("row-40"))
        XCTAssertFalse(outputOnly.contains("seq 1 40"))

        XCTAssertTrue(session.terminal.copyLastCommandOutput(includeCommand: true))
        let cmdAndOutput = try XCTUnwrap(testBoard.string(forType: .string))
        XCTAssertTrue(cmdAndOutput.contains("seq 1 40"))
        XCTAssertTrue(cmdAndOutput.contains("row-40"))

        // Jump to previous prompt (`⇧⌘↑`) lands inside the 40-line command; scrolling down 3 lines triggers Sticky Command Banner!
        let yBaseBefore = session.terminal.getTerminal().displayBuffer.yBase
        XCTAssertGreaterThan(yBaseBefore, 0)
        XCTAssertTrue(session.terminal.jumpToPreviousCommandPrompt())
        let thirdPromptRow = session.terminal.getTerminal().displayBuffer.yDisp
        XCTAssertLessThan(thirdPromptRow, yBaseBefore)

        // Scroll slightly below `seq 1 40`'s prompt row so its output fills the top of the viewport -> Sticky Banner appears!
        session.terminal.jumpToBufferRow(min(yBaseBefore - 1, thirdPromptRow + 3))
        session.refreshStickyCommandBanner()
        let banner = try XCTUnwrap(session.overlayState.stickyCommandBanner, "Sticky command banner must surface when scrolled inside long command output")
        XCTAssertTrue(banner.commandText.contains("seq 1 40"))

        // Jump further up to `false` (exit 127) and `echo first-pass` (exit 0), then `⇧⌘↓` back down
        XCTAssertTrue(session.terminal.jumpToPreviousCommandPrompt())
        let secondPromptRow = session.terminal.getTerminal().displayBuffer.yDisp
        XCTAssertLessThan(secondPromptRow, thirdPromptRow)
        XCTAssertTrue(session.terminal.jumpToNextCommandPrompt())
        XCTAssertEqual(session.terminal.getTerminal().displayBuffer.yDisp, thirdPromptRow)

        // Return to bottom clears sticky banner
        session.terminal.returnToLatest()
        session.refreshStickyCommandBanner()
        XCTAssertNil(session.overlayState.stickyCommandBanner)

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
        let sftp = SSHSFTPSession(server: server, isDemo: true)
        defer {
            session.stop()
            sftp.stop()
        }
        session.sftpSessionProvider = { sftp }
        session.showPreview()
        sftp.activate()

        // Track live CWD in terminal via OSC 7 so relative `./deploy.sh:18:4` resolves against `/home/deploy`
        session.setOSCPromptDirectory("/home/deploy")
        XCTAssertEqual(
            SSHSFTPSession.resolveRemotePath("./src/main.rs", baseDirectory: session.ownWorkingDirectoryForNewTab, homeDirectory: "/home/deploy"),
            "/home/deploy/src/main.rs"
        )

        var capturedLineJump: (URL, SFTPEditorJumpLocation?)?
        sftp.externalEditManager.lineAwareApplicationOpener = { fileURL, _, location in
            capturedLineJump = (fileURL, location)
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

        let deadline = Date().addingTimeInterval(2.5)
        while capturedLineJump == nil && Date() < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        let opened = try XCTUnwrap(capturedLineJump)
        XCTAssertEqual(opened.0.lastPathComponent, "deploy.sh")
        XCTAssertEqual(opened.1, SFTPEditorJumpLocation(line: 18, column: 4))

        // Trigger localhost semantic link click (`http://localhost:5173/preview?hot=1`) -> inline prompt -> 1-click forward & browser open!
        var openedBrowserURLs: [URL] = []
        session.terminal.browserOpener = { openedBrowserURLs.append($0) }
        session.ephemeralPortForwarder = { remotePort, _ in
            XCTAssertEqual(remotePort, 5173)
            return 55173
        }

        let localhostURL = try XCTUnwrap(URL(string: "http://localhost:5173/preview?hot=1"))
        let localhostHit = SemanticLinkHit.localhost(localhostURL, port: 5173)
        XCTAssertTrue(session.handleSemanticLinkHit(localhostHit, rawLink: localhostURL.absoluteString, params: [:]))
        XCTAssertEqual(session.overlayState.pendingLocalhostForward?.remotePort, 5173)
        XCTAssertTrue(openedBrowserURLs.isEmpty, "Must prompt for 1-click forward before opening unforwarded localhost")

        session.confirmPendingLocalhostForward()
        let forwardDeadline = Date().addingTimeInterval(2.0)
        while openedBrowserURLs.isEmpty && Date() < forwardDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(openedBrowserURLs.first?.absoluteString, "http://127.0.0.1:55173/preview?hot=1")
        XCTAssertEqual(session.overlayState.activeEphemeralForwards.first?.localPort, 55173)

        // Second click on same remote port reuses active ephemeral forward immediately without re-prompting!
        XCTAssertTrue(session.handleSemanticLinkHit(localhostHit, rawLink: localhostURL.absoluteString, params: [:]))
        XCTAssertNil(session.overlayState.pendingLocalhostForward)
        XCTAssertEqual(openedBrowserURLs.count, 2)
        XCTAssertEqual(openedBrowserURLs.last?.absoluteString, "http://127.0.0.1:55173/preview?hot=1")

        // Verify AppModel multi-port ephemeral forward coexistence (`:3000` + `:5173`) & cleanup on session stop!
        let appModel = AppModel(isDemo: true)
        let modelHost = try XCTUnwrap(appModel.servers.first)
        let modelSession = try XCTUnwrap(appModel.terminalSession(for: modelHost.id))
        let bound3000 = try await appModel.establishEphemeralLocalPortForward(
            for: modelHost.id,
            ownerSessionID: modelSession.id,
            remotePort: 3000
        )
        let bound5173 = try await appModel.establishEphemeralLocalPortForward(
            for: modelHost.id,
            ownerSessionID: modelSession.id,
            remotePort: 5173
        )
        XCTAssertEqual(appModel.existingActiveBoundLocalPort(for: modelHost.id, remotePort: 3000), bound3000)
        XCTAssertEqual(appModel.existingActiveBoundLocalPort(for: modelHost.id, remotePort: 5173), bound5173)
        XCTAssertEqual(appModel.portForwards.ephemeralRules(for: modelHost.id).count, 2)

        modelSession.overlayState.activeEphemeralForwards = [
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
