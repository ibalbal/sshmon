import AppKit
import Foundation
import SSHMonTestSupport
import SwiftUI
import XCTest
@testable import SwiftTerm
@testable import SSHMonApp
@testable import SSHMonCore
@testable import SSHMonSSHMac

extension TerminalSplitTreeMigrationTests {
    // MARK: - A15: Divider interaction, tiny-window safety & real view rendering

    @MainActor
    func testA15_DividerDragDoubleClickTinyWindowSafetyAndSplitTreeViewRendering() throws {
        _ = NSApplication.shared
        // 1. Vertical & horizontal SplitDividerGrabNSView double-click and cursor/drag semantics
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }

        let grab = SplitDividerGrabNSView(frame: NSRect(x: 0, y: 146, width: 400, height: 8))
        grab.axis = .vertical
        var doubleClicks = 0
        var dragStarts = 0
        grab.onDoubleClick = { doubleClicks += 1 }
        grab.onBeginDrag = {
            dragStarts += 1
            return SplitDividerDragSession(onDelta: { _ in }, onEnd: {})
        }
        window.contentView = grab

        let doubleClick = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown, location: NSPoint(x: 100, y: 4), modifierFlags: [],
            timestamp: 0, windowNumber: window.windowNumber, context: nil,
            eventNumber: 1, clickCount: 2, pressure: 1
        ))
        grab.mouseDown(with: doubleClick)
        XCTAssertEqual(doubleClicks, 1)
        XCTAssertEqual(dragStarts, 0)
        XCTAssertFalse(grab.isDragging)

        // 2. Real SSHTerminalPane + TerminalSplitTreeView under tiny window sizes (0x0 and 10x10)
        let server = ServerDefinition(name: "a15-host", host: "203.0.113.24", username: "deploy")
        let hostState = HostState(server: server, isDemo: true, defaults: .init())
        let session = SSHTerminalSession(server: server, isDemo: true, appearanceStore: makeTestAppearanceStore())
        session.showPreview()
        defer { session.stop() }

        let p2 = try XCTUnwrap(session.splitRight())
        _ = try XCTUnwrap(session.splitContainer.split(axis: .vertical, from: p2.id))
        guard case .split(let rootID, _, _, .split(let childID, _, _, _, _), _) = try XCTUnwrap(session.splitContainer.rootNode) else {
            return XCTFail("Expected nested split")
        }
        session.splitContainer.updateRatio(splitID: rootID, ratio: 0.30)
        session.splitContainer.updateRatio(splitID: childID, ratio: 0.75)

        let paneView = SSHTerminalPane(
            session: session,
            hostState: hostState,
            tabs: [session],
            availableServers: [server],
            connect: { session.showPreview() },
            collapse: {}
        )
        let hosting = NSHostingView(rootView: paneView)
        for tinySize in [NSSize(width: 0, height: 0), NSSize(width: 10, height: 10), NSSize(width: 900, height: 560)] {
            window.setContentSize(tinySize)
            hosting.frame = NSRect(origin: .zero, size: tinySize)
            window.contentView = hosting
            hosting.layoutSubtreeIfNeeded()
        }
        // Ratios in shared tree must NOT have been mutated by tiny window layout!
        if case .split(_, _, _, .split(_, _, _, _, let cRatio), let rRatio) = try XCTUnwrap(session.splitContainer.rootNode) {
            XCTAssertEqual(rRatio, 0.30, accuracy: 1e-9)
            XCTAssertEqual(cRatio, 0.75, accuracy: 1e-9)
        }
    }

    // MARK: - A16: Same-host split connection service & credential reuse without extra auth

    @MainActor
    func testA16_SameHostSplitReusesConnectionServiceAndCredentialsWithoutExtraAuth() async throws {
        _ = NSApplication.shared
        let fakeService = FakeConnectionService(defaultRoute: testRoute)
        let jump = SSHJumpChannel(name: "bastion-a16", host: "203.0.113.3", username: "jump")
        let serverA = ServerDefinition(
            name: "a16-host-a",
            host: "203.0.113.25",
            username: "alice",
            authentication: .password,
            usesSSHConfig: false,
            jumpChannelID: jump.id
        )
        let serverB = ServerDefinition(
            name: "a16-host-b",
            host: "203.0.113.26",
            username: "bob",
            authentication: .password,
            usesSSHConfig: false
        )

        var savedCredentialReads = 0
        let credProvider: () -> Bool = {
            savedCredentialReads += 1
            return true
        }
        let primary = SSHTerminalSession(
            server: serverA,
            isDemo: false,
            jumpHost: jump,
            useSavedCredentials: credProvider,
            connectionService: fakeService,
            appearanceStore: makeTestAppearanceStore()
        )
        defer { primary.stop() }

        primary.start()
        let firstHandle = try await nextAirTTYTestEvent(fakeService.openedPTYHandles, "primary PTY open")
        try await waitForAirTTYTerminalState("primary attached") { primary.status == .connected }
        XCTAssertEqual(fakeService.openedPTYRequests.count, 1)
        let readsAfterPrimary = savedCredentialReads

        // Same-host split reuses the exact ConnectionService instance, jumpHost, and saved-credentials provider.
        let companion = try XCTUnwrap(primary.splitRight())
        XCTAssertTrue(
            companion.connectionService as AnyObject === fakeService,
            "Same-host split must reuse primary's ConnectionService"
        )
        XCTAssertEqual(companion.storedJumpHost?.id, jump.id)
        _ = companion.useSavedCredentialsProvider()
        XCTAssertGreaterThan(savedCredentialReads, readsAfterPrimary, "Companion must reuse primary's useSavedCredentialsProvider")

        let secondHandle = try await nextAirTTYTestEvent(fakeService.openedPTYHandles, "companion PTY open")
        try await waitForAirTTYTerminalState("companion attached") { companion.status == .connected }

        XCTAssertNotEqual(firstHandle.ptySessionID, secondHandle.ptySessionID)
        XCTAssertEqual(fakeService.openedPTYRequests.count, 2)
        XCTAssertEqual(fakeService.openedPTYRequests[0].target.host, "203.0.113.25")
        XCTAssertEqual(fakeService.openedPTYRequests[0].target.jumpChain?.count, 1)
        XCTAssertEqual(fakeService.openedPTYRequests[1].target.host, "203.0.113.25")
        XCTAssertEqual(fakeService.openedPTYRequests[1].target.username, "alice")
        XCTAssertEqual(fakeService.openedPTYRequests[1].target.jumpChain?.count, 1)
        XCTAssertEqual(fakeService.recordedRenegotiateCount, 0, "Same-host split must not trigger extra renegotiation")
        XCTAssertTrue(fakeService.recordedPromptAnswers.isEmpty, "Same-host split must not trigger extra auth prompts")
        XCTAssertTrue(fakeService.plannedTargets.isEmpty, "Same-host split must not introduce an extra planning/auth path")

        // Cross-host split reuses ConnectionService without inheriting host-a's jumpHost.
        let crossCompanion = try XCTUnwrap(primary.splitRight(server: serverB))
        XCTAssertTrue(crossCompanion.connectionService as AnyObject === fakeService)
        XCTAssertNil(crossCompanion.storedJumpHost)
        let thirdHandle = try await nextAirTTYTestEvent(fakeService.openedPTYHandles, "cross-host PTY open")
        try await waitForAirTTYTerminalState("cross-host attached") { crossCompanion.status == .connected }
        XCTAssertNotEqual(thirdHandle.ptySessionID, secondHandle.ptySessionID)
        XCTAssertEqual(fakeService.openedPTYRequests.count, 3)
        XCTAssertEqual(fakeService.openedPTYRequests[2].target.host, "203.0.113.26")
        XCTAssertEqual(fakeService.openedPTYRequests[2].target.username, "bob")
        XCTAssertNil(fakeService.openedPTYRequests[2].target.jumpChain, "Cross-host PTY target must not inherit source jump chain")
        XCTAssertTrue(fakeService.recordedPromptAnswers.isEmpty)
    }

    // MARK: - Opt-in Post-Migration Screenshot Capture (`AIRTTY_CAPTURE_P205A_AFTER_DIR`)

    @MainActor
    func testCaptureP205AAfterScreenshotsWhenRequested() async throws {
        guard let outputDir = ProcessInfo.processInfo.environment["AIRTTY_CAPTURE_P205A_AFTER_DIR"],
              !outputDir.isEmpty else {
            return
        }
        _ = NSApplication.shared
        let outURL = URL(fileURLWithPath: outputDir, isDirectory: true)
        try FileManager.default.createDirectory(at: outURL, withIntermediateDirectories: true)

        let serverA = ServerDefinition(name: "prod-api-01", host: "203.0.113.10", username: "deploy")
        let serverB = ServerDefinition(name: "prod-db-02", host: "203.0.113.20", username: "postgres")
        let hostState = HostState(server: serverA, isDemo: true, defaults: .init())
        let size = CGSize(width: 1200, height: 760)

        func makeSession() -> SSHTerminalSession {
            let s = SSHTerminalSession(server: serverA, isDemo: true, appearanceStore: makeTestAppearanceStore())
            s.showPreview()
            s.publishVerifiedDirectory("/srv/airtty-api")
            return s
        }

        // 1. single.png
        do {
            let s = makeSession()
            defer { s.stop() }
            try await capturePane(
                session: s, hostState: hostState, servers: [serverA, serverB],
                size: size, to: outURL.appendingPathComponent("single.png")
            )
        }

        // 2. horizontal.png
        do {
            let s = makeSession()
            defer { s.stop() }
            let right = try XCTUnwrap(s.splitRight())
            right.sendSinglePaneShellCommand("ls -la /srv/airtty-api", execute: true)
            try await capturePane(
                session: s, hostState: hostState, servers: [serverA, serverB],
                size: size, to: outURL.appendingPathComponent("horizontal.png")
            )
        }

        // 3. vertical.png
        do {
            let s = makeSession()
            defer { s.stop() }
            let bottom = try XCTUnwrap(s.splitDown())
            bottom.sendSinglePaneShellCommand("tail -n 5 /var/log/nginx/access.log", execute: true)
            try await capturePane(
                session: s, hostState: hostState, servers: [serverA, serverB],
                size: size, to: outURL.appendingPathComponent("vertical.png")
            )
        }

        // 4. nested.png (asymmetric nested split with cross-server pane + custom ratios)
        do {
            let s = makeSession()
            defer { s.stop() }
            let rightTop = try XCTUnwrap(s.splitRight(server: serverB))
            rightTop.sendSinglePaneShellCommand("psql -c 'SELECT now();'", execute: true)
            let rightBottom = try XCTUnwrap(s.splitContainer.split(axis: .vertical, from: rightTop.id))
            rightBottom.sendSinglePaneShellCommand("pg_stat_activity", execute: true)
            if case .split(let rootID, _, _, .split(let childID, _, _, _, _), _) = s.splitContainer.rootNode {
                s.splitContainer.updateRatio(splitID: rootID, ratio: 0.42)
                s.splitContainer.updateRatio(splitID: childID, ratio: 0.38)
            }
            s.splitContainer.focus(rightBottom.id, makeFirstResponder: false)
            try await capturePane(
                session: s, hostState: hostState, servers: [serverA, serverB],
                size: size, to: outURL.appendingPathComponent("nested.png")
            )
        }

        // 5. eight-panes.png (new TerminalSplitTree.maxLeaves == 8 cap)
        do {
            let s = makeSession()
            defer { s.stop() }
            let p2 = try XCTUnwrap(s.splitContainer.split(axis: .horizontal, from: s.id))
            let p3 = try XCTUnwrap(s.splitContainer.split(axis: .vertical, from: s.id))
            let p4 = try XCTUnwrap(s.splitContainer.split(axis: .vertical, from: p2.id))
            let p5 = try XCTUnwrap(s.splitContainer.split(axis: .horizontal, from: s.id))
            let p6 = try XCTUnwrap(s.splitContainer.split(axis: .horizontal, from: p2.id))
            let p7 = try XCTUnwrap(s.splitContainer.split(axis: .horizontal, from: p3.id))
            let p8 = try XCTUnwrap(s.splitContainer.split(axis: .horizontal, from: p4.id))
            XCTAssertEqual(s.splitContainer.paneCount, TerminalSplitTree.maxLeaves)
            XCTAssertFalse(s.splitContainer.canSplit)
            for (idx, pane) in [s, p5, p2, p6, p3, p7, p4, p8].enumerated() {
                pane.sendSinglePaneShellCommand("echo PANE_\(idx + 1)_OF_8", execute: true)
            }
            try await capturePane(
                session: s, hostState: hostState, servers: [serverA, serverB],
                size: size, to: outURL.appendingPathComponent("eight-panes.png")
            )
        }

        // 6. closed-primary.png (surviving companions after closing original primary)
        do {
            let s = makeSession()
            defer { s.stop() }
            let c1 = try XCTUnwrap(s.splitRight())
            c1.sendSinglePaneShellCommand("echo surviving_companion_1", execute: true)
            let c2 = try XCTUnwrap(s.splitContainer.split(axis: .vertical, from: c1.id))
            c2.sendSinglePaneShellCommand("echo surviving_companion_2", execute: true)
            s.splitContainer.requestClosePane(s.id)
            XCTAssertEqual(s.splitContainer.paneCount, 2)
            XCTAssertEqual(s.splitContainer.focusedSessionID, c1.id)
            try await capturePane(
                session: s, hostState: hostState, servers: [serverA, serverB],
                size: size, to: outURL.appendingPathComponent("closed-primary.png")
            )
        }

        // 7. broadcast.png (cross-server split with Broadcast Input active)
        do {
            let s = makeSession()
            defer { s.stop() }
            _ = try XCTUnwrap(s.splitRight(server: serverB))
            s.splitContainer.setBroadcastInputEnabled(true)
            s.splitContainer.broadcastShellCommand("uptime", execute: true)
            try await capturePane(
                session: s, hostState: hostState, servers: [serverA, serverB],
                size: size, to: outURL.appendingPathComponent("broadcast.png")
            )
        }
    }

    @MainActor
    private func capturePane(
        session: SSHTerminalSession,
        hostState: HostState,
        servers: [ServerDefinition],
        size: CGSize,
        to url: URL
    ) async throws {
        let intendedFocusID = session.splitContainer.focusedSessionID
        let appearance = NSAppearance(named: .darkAqua)
        let targetFrame = NSRect(x: 60, y: 60, width: size.width, height: size.height)
        let window = NSWindow(
            contentRect: targetFrame,
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.appearance = appearance

        let container = NSView(frame: NSRect(origin: .zero, size: size))
        container.autoresizesSubviews = true
        container.autoresizingMask = [.width, .height]
        container.appearance = appearance

        let paneView = SSHTerminalPane(
            session: session,
            hostState: hostState,
            tabs: [session],
            availableServers: servers,
            connect: { session.showPreview() },
            collapse: {}
        )
        .environment(\.colorScheme, .dark)
        .withAppLanguageEnvironment()

        let hosting = NSHostingView(rootView: paneView)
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
        session.splitContainer.refreshAllPaneAppearances(isDark: true)
        session.splitContainer.refreshAllPaneDimensions()
        for pane in session.splitContainer.panes { await pane.core?.waitUntilParserIdle() }
        session.splitContainer.focus(intendedFocusID, makeFirstResponder: false)
        window.setFrame(targetFrame, display: true)
        container.layoutSubtreeIfNeeded()
        session.splitContainer.refreshAllPaneDimensions()
        window.displayIfNeeded()

        let rep = try XCTUnwrap(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
        try png.write(to: url, options: .atomic)

        window.contentViewController = nil
        window.contentView = nil
        window.close()
    }
}
