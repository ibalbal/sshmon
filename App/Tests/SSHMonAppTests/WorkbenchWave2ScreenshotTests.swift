import AppKit
import SwiftUI
import XCTest
@testable import SSHMonApp
@testable import SSHMonCore
@testable import SSHMonShared

/// Opt-in offscreen screenshot harness for visual verification of the Wave 2 macOS Workbench redesign.
/// Activated only when `AIRTTY_RENDER_WAVE2_SHOTS=/abs/dir` is passed via `TEST_RUNNER_AIRTTY_RENDER_WAVE2_SHOTS`.
final class WorkbenchWave2ScreenshotTests: XCTestCase {
    @MainActor
    func testRenderWave2ScreenshotsWhenRequested() async throws {
        guard let outputDir = ProcessInfo.processInfo.environment["AIRTTY_RENDER_WAVE2_SHOTS"],
              !outputDir.isEmpty else {
            return
        }
        _ = NSApplication.shared
        let outURL = URL(fileURLWithPath: outputDir, isDirectory: true)
        try FileManager.default.createDirectory(at: outURL, withIntermediateDirectories: true)

        let servers = [
            ServerDefinition(name: "prod-api-01", host: "203.0.113.10", username: "ops", peerNodeID: "peer-prod", isPeerSelfHost: true, spriteID: nil),
            ServerDefinition(name: "gpu-build-02", host: "203.0.113.11", username: "ci", spriteID: nil),
            ServerDefinition(name: "mysql-primary", host: "203.0.113.12", username: "dba", spriteID: nil),
            ServerDefinition(name: "bastion-tokyo", host: "203.0.113.13", username: "admin", spriteID: "captain"),
            ServerDefinition(name: "staging-cat", host: "203.0.113.14", username: "dev", spriteID: "cat"),
        ]
        let model = AppModel(isDemo: true, initialServers: servers)
        let now = Date()

        let localWorkingID = UUID()
        let localIdleID = UUID()
        model.workbenchState.localSessions = [
            WorkbenchSessionItem(
                id: localWorkingID, nodeID: WorkbenchNodeItem.localMacNodeID,
                title: "claude", directory: "~/ios/sshmon", statusText: "运行中",
                isConnected: true, isDetached: false, hasUnreadOutput: false,
                isLocalScaffold: true, launchCommand: "claude", agentKind: .claude,
                turnState: .working, pendingApproval: nil
            ),
            WorkbenchSessionItem(
                id: localIdleID, nodeID: WorkbenchNodeItem.localMacNodeID,
                title: "zsh", directory: "~/ios/sshmon", statusText: "空闲",
                isConnected: true, isDetached: false, hasUnreadOutput: false,
                isLocalScaffold: true, launchCommand: nil, agentKind: nil,
                turnState: .idle, pendingApproval: nil
            ),
        ]

        let prodSession = try XCTUnwrap(model.createAdditionalTerminalSession(for: servers[0].id))
        prodSession.showPreview()
        prodSession.tabState.remoteDirectory = "/srv/airtty-api"
        prodSession.tabState.latencyMilliseconds = 12
        prodSession.tabState.activeCommand = ""
        prodSession.tabState.activityState = .idlePrompt

        let gpuSession = try XCTUnwrap(model.createAdditionalTerminalSession(for: servers[1].id))
        gpuSession.showPreview()
        gpuSession.tabState.remoteDirectory = "~/builds/release"
        gpuSession.tabState.activeCommand = "cargo build --release"
        gpuSession.tabState.activityState = .runningCommand

        let dbSession = try XCTUnwrap(model.createAdditionalTerminalSession(for: servers[2].id))
        dbSession.showPreview()
        dbSession.tabState.remoteDirectory = "/var/lib/mysql"
        dbSession.tabState.activityState = .idlePrompt
        dbSession.tabState.hasCompletedUnreadTask = true

        // 1. Dark mode remote terminal + Telemetry inspector (0 pending approvals -> Inbox hidden!)
        let state = model.workbenchState
        state.selectedNodeID = servers[0].id
        state.selectedSessionID = prodSession.id
        state.sidebarVisible = true
        state.companionVisible = true
        state.companionTab = .telemetry
        state.sidebarWidth = 224
        state.inspectorWidth = 300
        try await renderSnapshot(
            model: model, state: state, size: CGSize(width: 1280, height: 780),
            appearance: .darkAqua, to: outURL.appendingPathComponent("workbench-dark-remote.png")
        )

        // 2. Dark mode remote terminal + embedded SFTP inspector (`文件`)
        model.ensureWorkbenchSFTPSessionPresented(for: servers[0].id, in: state)
        state.companionTab = .files
        try await renderSnapshot(
            model: model, state: state, size: CGSize(width: 1280, height: 780),
            appearance: .darkAqua, to: outURL.appendingPathComponent("workbench-dark-sftp.png")
        )

        // 3. Dark mode empty-node landing page (48×48 crisp sprite + primary CTA + preset row)
        state.selectedNodeID = servers[4].id
        state.selectedSessionID = nil
        state.companionVisible = false
        try await renderSnapshot(
            model: model, state: state, size: CGSize(width: 1180, height: 720),
            appearance: .darkAqua, to: outURL.appendingPathComponent("workbench-dark-landing.png")
        )

        // 4. Light mode `This Mac` with 4-tab `[Diff | Git | CI | 时间线]` inspector + pending approval bar
        let approval = WorkbenchPendingApproval(
            id: "demo-appr-1", sessionID: localWorkingID, nodeID: WorkbenchNodeItem.localMacNodeID,
            nodeTitle: "This Mac", agentKind: .claude, toolName: "Bash",
            commandPreview: "xcodebuild test -scheme SSHMon -only-testing:SSHMonAppTests",
            targetPath: "~/ios/sshmon", riskTier: .tierB, createdAt: now, expiresAt: now.addingTimeInterval(240)
        )
        state.pendingApprovals = [approval]
        state.inboxExpanded = true
        state.selectedNodeID = WorkbenchNodeItem.localMacNodeID
        state.selectedSessionID = localWorkingID
        state.companionVisible = true
        state.companionTab = .diff
        state.inspectorDiffWidth = 420
        try await renderSnapshot(
            model: model, state: state, size: CGSize(width: 1280, height: 780),
            appearance: .aqua, to: outURL.appendingPathComponent("workbench-light-local.png")
        )

        // 5. Dark mode collapsed sidebar -> compact TopBar Tab Strip (sprites + ×, zero ms)
        state.pendingApprovals = []
        state.selectedNodeID = servers[0].id
        state.selectedSessionID = prodSession.id
        state.sidebarVisible = false
        state.companionVisible = false
        try await renderSnapshot(
            model: model, state: state, size: CGSize(width: 1160, height: 700),
            appearance: .darkAqua, to: outURL.appendingPathComponent("workbench-dark-collapsed-sidebar.png")
        )

        // 6. Narrow 760×480 window (proving <960pt mutex, terminal >= 420pt, zero overflow)
        state.sidebarVisible = true
        state.companionVisible = true
        state.sidebarWidth = 220
        try await renderSnapshot(
            model: model, state: state, size: CGSize(width: 760, height: 480),
            appearance: .darkAqua, to: outURL.appendingPathComponent("workbench-narrow-760x480.png")
        )

        await model.shutdown()
    }

    @MainActor
    private func renderSnapshot(
        model: AppModel,
        state: WorkbenchState,
        size: CGSize,
        appearance name: NSAppearance.Name,
        to url: URL
    ) async throws {
        let appearance = NSAppearance(named: name)
        let isDark = (name == .darkAqua)
        model.updateAppAppearance(isDark ? .dark : .light)
        let targetFrame = NSRect(x: 60, y: 60, width: size.width, height: size.height)
        let window = WorkspaceWindow(
            contentRect: targetFrame,
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.titlebarSeparatorStyle = .none
        window.appearance = appearance
        window.minSize = NSSize(width: 600, height: 420)

        let container = NSView(frame: NSRect(origin: .zero, size: size))
        container.autoresizesSubviews = true
        container.autoresizingMask = [.width, .height]
        container.appearance = appearance

        let root = WorkbenchRootView(model: model, state: state)
            .ignoresSafeArea(.container, edges: .top)
            .withAppLanguageEnvironment()
        let hosting = NSHostingView(rootView: root)
        hosting.safeAreaRegions = []
        hosting.sizingOptions = []
        hosting.frame = container.bounds
        hosting.autoresizingMask = [.width, .height]
        hosting.appearance = appearance
        container.addSubview(hosting)

        let vc = NSViewController()
        vc.view = container
        window.contentViewController = vc
        window.setFrame(targetFrame, display: false)
        window.orderBack(nil)
        container.frame = NSRect(origin: .zero, size: size)
        hosting.frame = container.bounds
        container.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(180))
        window.setFrame(targetFrame, display: true)
        container.layoutSubtreeIfNeeded()

        XCTAssertEqual(hosting.bounds.width, size.width, accuracy: 1, url.lastPathComponent)
        XCTAssertEqual(hosting.bounds.height, size.height, accuracy: 1, url.lastPathComponent)

        let rep = try XCTUnwrap(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
        try png.write(to: url, options: .atomic)
        window.contentViewController = nil
        window.contentView = nil
        window.orderOut(nil)
    }
}
