import AppKit
import SwiftUI
import XCTest
@testable import SSHMonApp
@testable import SSHMonCore

/// Set TEST_RUNNER_AIRTTY_ROUTE_SCREENSHOTS to export the app views with local fixtures.
final class AirTTYRouteBadgeRenderingTests: XCTestCase {
    @MainActor
    func testRenderAppViewsWhenRequested() async throws {
        guard let path = ProcessInfo.processInfo.environment["AIRTTY_ROUTE_SCREENSHOTS"] else { return }
        let output = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let servers = [
            ServerDefinition(name: "qa.studio", host: "203.0.113.14", username: "studio"),
            ServerDefinition(name: "Mac Studio", host: "", username: "", peerNodeID: "peer-demo-direct", isPeerSelfHost: true),
            ServerDefinition(name: "Build Runner", host: "", username: "", peerNodeID: "peer-demo-relay", isPeerSelfHost: true),
            ServerDefinition(name: "backup.studio", host: "203.0.113.12", username: "ops"),
        ]
        let suite = "com.airtty.tests.routes.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = AppModel(isDemo: true, autoLaunchMeshDaemon: false, customDefaults: defaults, initialServers: servers)
        addTeardownBlock { @MainActor in await model.shutdown() }
        let session = try XCTUnwrap(model.createAdditionalTerminalSession(for: servers[0].id))
        session.showPreview()
        let service = FakeConnectionService()
        let route = AirTTYRoute(kind: .direct, engine: .sshcore, rttMs: 24, bypassTUN: true, interface: "en0", observedAt: .now)
        await service.emitRouteUpdate(route, forSession: "shell")
        await service.emitStateUpdate(.connected, forSession: "shell")
        var events = await service.events.session("shell").makeAsyncIterator()
        let snapshot = await events.next()
        session.sessionSnapshot = try XCTUnwrap(snapshot ?? nil)
        let controller = model.makeWorkbenchWindow()
        model.selectWorkbenchSession(nodeID: servers[0].id, sessionID: session.id, in: controller)
        let state = controller.state
        state.companionVisible = false
        state.pinTerminalAIBar = false
        state.terminalCmdKBarVisible = false
        for sidebar in [false, true] {
            state.sidebarVisible = sidebar
            let name = sidebar ? "macos-sidebar" : "macos-session"
            try await render(WorkbenchRootView(model: model, state: state), at: output, name: name)
        }
        let fleet = ServerFleetWorkspaceView(
            model: model, onAddServer: {}, onImportSSHConfig: {}, onEditServer: { _ in },
            onReviewHostKey: { _ in }, onOpenTrustList: {}, onRequestForgetCredentials: { _ in },
            onRequestDeleteServer: { _ in }
        )
        try await render(fleet, at: output, name: "macos-fleet")
        try await render(MeshNetworkView(model: model, mesh: model.meshController), at: output, name: "macos-mesh")
    }

    @MainActor
    private func render(_ content: some View, at directory: URL, name: String) async throws {
        let frame = NSRect(x: 0, y: 0, width: 1100, height: 620)
        let window = WorkspaceWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: .aqua)
        let host = NSHostingView(rootView: content.withAppLanguageEnvironment().background(Color(nsColor: .windowBackgroundColor)))
        host.sizingOptions = []
        host.frame = frame
        window.contentView = host
        defer {
            window.orderOut(nil)
            window.contentView = nil
        }
        await withCheckedContinuation { completion in
            CATransaction.begin()
            CATransaction.setCompletionBlock { completion.resume() }
            window.orderBack(nil)
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            CATransaction.commit()
        }
        host.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        XCTAssertGreaterThan(data.count, 10_000)
        try data.write(to: directory.appendingPathComponent(name + ".png"), options: .atomic)
    }
}
