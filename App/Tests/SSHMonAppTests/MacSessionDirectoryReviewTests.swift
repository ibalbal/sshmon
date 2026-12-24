import AppKit
import SwiftUI
import XCTest
import SSHMonTestSupport
@testable import SSHMonApp
@testable import SSHMonCore

extension MacColdRestoreAndLifecycleTests {
    func testOnlyPeerListRequestedAfterAttachmentCanEndPane() async throws {
        _ = NSApplication.shared
        let server = ServerDefinition(name: "Studio", host: "peer.test", username: "ops",
                                      usesSSHConfig: false, peerNodeID: "peer", isPeerSelfHost: true)
        let h = try makeIsolatedTestHarness(servers: [server])
        scheduleDirectoryCleanup(h.stateDir)
        let model = h.model
        // The fake sshcore transport attaches locally, leaving the peer's list empty.
        await model.refreshSessions(on: "peer")
        let pane = try XCTUnwrap(model.makeTerminalSession(for: server.id))
        let handle = try await openAirTTYTestTerminal(pane, using: h.service, route: testRoute)
        let row = try XCTUnwrap(model.directoryRows.first { $0.openTab?.paneID == pane.id })
        XCTAssertEqual(row.liveness, .live)
        XCTAssertFalse(row.actions.contains(.reconnectNew))
        await model.refreshSessions(on: "peer")
        handle.emitOutput("same attachment\r\n")
        _ = try await waitForAirTTYTerminalOutput(pane, containing: "same attachment")
        let refreshed = try XCTUnwrap(model.directoryRows.first { $0.id == row.id })
        XCTAssertEqual(refreshed.liveness, .ended(exitCode: nil))
        XCTAssertTrue(refreshed.actions.contains(.reconnectNew))
        XCTAssertEqual(refreshed.openTab, row.openTab)
        await model.shutdown()
    }

    func testDetachedPrimaryReturnsIndependently() async throws {
        try await exerciseRemovedPrimary(live: true)
        try await exerciseRemovedPrimary(live: false)
    }

    private func exerciseRemovedPrimary(live: Bool) async throws {
        _ = NSApplication.shared
        let server = ServerDefinition(name: "Studio", host: "peer.test", username: "ops",
                                      usesSSHConfig: false, peerNodeID: "peer", isPeerSelfHost: true)
        let h = try makeIsolatedTestHarness(servers: [server])
        scheduleDirectoryCleanup(h.stateDir)
        let model = h.model
        let a = try XCTUnwrap(model.makeTerminalSession(for: server.id))
        a.shellIntegrationAutoInject = false
        let handle = try await openAirTTYTestTerminal(a, using: h.service, route: testRoute)
        let b = try XCTUnwrap(a.splitRight())
        let sibling = try await nextAirTTYTestEvent(h.service.openedPTYHandles, "B")
        try await waitForAirTTYTerminalState("B live") { b.currentAttachmentIdentity != nil }
        let originalB = b.currentAttachmentIdentity
        handle.emitOutput("private screen A\r\n")
        _ = try await waitForAirTTYTerminalOutput(a, containing: "private screen A")
        await a.core?.saveCheckpoint()
        let all = try await h.service.fakePTYSessions.list()
        let info = try XCTUnwrap(all.first { $0.ptySessionID == handle.ptySessionID })
        if live { await h.service.fakePTYSessions.insert(info, peerNodeID: "peer") }
        else { model.meshController.status.peers = [.init(node: .init(id: "peer", name: "Studio", online: false, allowHostPTY: true))] }
        await model.refreshSessions(on: "peer")
        let old = try XCTUnwrap(model.directoryRows.first { $0.openTab?.paneID == a.id })
        let originalTab = a.tabID
        try await model.manage(.detach, target: model.managementTarget(old))
        XCTAssertEqual(a.splitContainer.leafIDs, [b.id])
        let detached = try XCTUnwrap(model.directoryRows.first { $0.id == old.id })
        XCTAssertNil(detached.openTab)
        XCTAssertEqual(detached.checkpoint?.sessionID, a.id.rawValue)
        try await model.manage(live ? .attach : .viewHistory, target: model.managementTarget(detached))
        let ref = try XCTUnwrap(model.directoryRows.first { $0.id == old.id }?.openTab)
        XCTAssertNotEqual(ref.tabID, originalTab)
        XCTAssertEqual(ref.paneID, a.id)
        let opened = try XCTUnwrap(model.directoryPane(ref))
        XCTAssertEqual(opened.core?.id, a.id.rawValue)
        _ = try await waitForAirTTYTerminalOutput(opened, containing: "private screen A")
        // The tab the pane left no longer answers for it, so a write bound to the reopened
        // pane reaches that pane and not the old core the tab still anchors.
        XCTAssertNil(model.session(byTabID: originalTab)?.splitContainer.session(for: a.id))
        XCTAssertTrue(model.remoteTab(containingPane: a.id) === model.session(byTabID: ref.tabID))
        if live {
            let resumed = try await nextAirTTYTestEvent(h.service.openedPTYHandles, "A resumed")
            XCTAssertEqual(resumed.ptySessionID, handle.ptySessionID)
            try await waitForAirTTYTerminalState("reopened A writable") { opened.core?.writeTarget != nil }
            let target = try XCTUnwrap(opened.core?.writeTarget)
            let (writes, received) = AsyncStream<Data>.makeStream()
            defer { received.finish() }
            resumed.setWriteAction { received.yield($0) }
            let outcome = await model.deliverTextToBoundWorkbenchTerminal("note for reopened A", target: target)
            guard case .written = outcome else { return XCTFail("Bound paste must reach the reopened pane, got \(outcome)") }
            let payload = try await nextAirTTYTestEvent(writes, "reopened A receives the note")
            XCTAssertTrue(String(decoding: payload, as: UTF8.self).contains("note for reopened A"))
        } else {
            XCTAssertTrue(opened.isHistoryOnly)
            XCTAssertEqual(h.service.openedPTYRequests.count, 2)
        }
        XCTAssertEqual(b.currentAttachmentIdentity, originalB)
        XCTAssertEqual(sibling.detachCount, 0)
        let account = try XCTUnwrap(model.trustedIdentityProvider.activeAccountID)
        let layout = try XCTUnwrap(model.workspaceLayoutStore.load(forAccountID: account))
        XCTAssertEqual(Set(layout.workbenchTabs.flatMap(\.leaves).map(\.sessionID)), [a.id, b.id])
        // The tab the first pane left keeps its identity; the reopened pane gets its own tab.
        let leavesByTab = Dictionary(uniqueKeysWithValues: layout.workbenchTabs.map { ($0.tabID, $0.splitTree.leaves) })
        XCTAssertEqual(leavesByTab, [originalTab: [b.id], ref.tabID: [a.id]])
        await model.shutdown()
    }

    func testAttachFocusedLeafDoesNotLaunchSibling() async throws {
        _ = NSApplication.shared
        let server = ServerDefinition(name: "Studio", host: "peer.test", username: "ops",
                                      usesSSHConfig: false, peerNodeID: "peer", isPeerSelfHost: true)
        let h = try makeIsolatedTestHarness(servers: [server])
        scheduleDirectoryCleanup(h.stateDir)
        let model = h.model
        let a = try XCTUnwrap(model.makeTerminalSession(for: server.id))
        let b = try XCTUnwrap(a.splitRight())
        for (pane, id) in [(a, "pty"), (b, "sibling")] {
            pane.startRestored(read: nil, intent: .restore(.init(ptySessionID: id, resumeOffset: 0,
                attachIntent: .observe, controlLease: nil)), restorationMode: .deferredAttach)
        }
        await h.service.fakePTYSessions.insert(directoryFixture(), peerNodeID: "peer")
        await model.refreshSessions(on: "peer")
        XCTAssertTrue(b.isAwaitingDeferredAttach)
        let target = try XCTUnwrap(model.directoryRows.first { $0.openTab?.paneID == a.id })
        try await model.manage(.attach, target: model.managementTarget(target))
        _ = try await nextAirTTYTestEvent(h.service.openedPTYHandles, "A requested")
        try await waitForAirTTYTerminalState("A connected") { a.currentAttachmentIdentity != nil }
        XCTAssertEqual(a.splitContainer.focusedSessionID, a.id)
        XCTAssertTrue(b.isAwaitingDeferredAttach)
        XCTAssertEqual(h.service.openedPTYRequests.map { $0.resume?.ptySessionID }, ["pty"])
        await model.shutdown()
    }

    func testHostedHistoryOnlyCanResumeSameCore() async throws {
        _ = NSApplication.shared
        let server = ServerDefinition(name: "Studio", host: "peer.test", username: "ops",
                                      usesSSHConfig: false, peerNodeID: "peer", isPeerSelfHost: true)
        let h = try makeIsolatedTestHarness(servers: [server])
        scheduleDirectoryCleanup(h.stateDir)
        let model = h.model
        let session = try XCTUnwrap(model.makeTerminalSession(for: server.id))
        let handle = try await openAirTTYTestTerminal(session, using: h.service, route: testRoute)
        handle.emitOutput("historic screen\r\n")
        _ = try await waitForAirTTYTerminalOutput(session, containing: "historic screen")
        await session.detach()
        model.removeSettledRemoteTab(session.tabID)
        let account = try XCTUnwrap(model.trustedIdentityProvider.activeLogin)
        let archives = try await model.terminalCheckpointStore.all(for: account)
        let read = try XCTUnwrap(archives.first { $0.checkpoint?.sessionID == session.id.rawValue })
        let restored = try XCTUnwrap(model.makeTerminalSession(for: server.id, explicitID: session.id))
        restored.startRestored(read: read, intent: .new, restorationMode: .historyOnly)
        let core = try XCTUnwrap(restored.core)
        _ = try await waitForAirTTYTerminalOutput(restored, containing: "historic screen")
        let info = try await h.service.fakePTYSessions.list()
        await h.service.fakePTYSessions.insert(try XCTUnwrap(info.first), peerNodeID: "peer")
        await model.refreshSessions(on: "peer")
        let row = try XCTUnwrap(model.directoryRows.first { $0.openTab?.tabID == restored.tabID })
        XCTAssertTrue(restored.isHistoryOnly)
        XCTAssertTrue(row.actions.contains(.attach))
        XCTAssertEqual(h.service.openedPTYRequests.count, 1)
        try await model.manage(.attach, target: model.managementTarget(row))
        _ = try await nextAirTTYTestEvent(h.service.openedPTYHandles, "history resumed")
        XCTAssertTrue(restored.core === core)
        XCTAssertEqual(h.service.openedPTYRequests.last?.resume?.ptySessionID, handle.ptySessionID)
        await model.shutdown()
    }

    func testAllMenuActionsMatchDirectory() async throws {
        _ = NSApplication.shared
        let h = try makeIsolatedTestHarness(servers: [])
        scheduleDirectoryCleanup(h.stateDir)
        let model = h.model
        let id = UUID()
        model.sessionCatalog.checkpoints = [.init(key: .direct(sessionID: id), sessionID: id,
                                                  serverID: nil, title: "history", savedAt: .now)]
        let row = try XCTUnwrap(model.directoryRows.first)
        XCTAssertEqual(Set(model.commands(for: row, in: nil).map(\.action)), row.actions)
        let delegate = ApplicationDelegate(keyWindowProvider: { nil })
        delegate.configureForTesting(model: model)
        let items = try XCTUnwrap(NSApp.mainMenu).items.flatMap { $0.submenu?.items ?? [] }
        XCTAssertFalse(items.contains { $0.title == "重新连接终端" })
        await model.shutdown()
    }

    func testLocalRunningPTYWindowHasNoWaitingRoute() async throws {
        _ = NSApplication.shared
        let h = try makeIsolatedTestHarness(servers: [])
        scheduleDirectoryCleanup(h.stateDir)
        let model = h.model
        let mac = WorkbenchNodeItem.localMacNodeID
        // MAS has no daemon attachment service. Exercise the same local Core and window on both tracks.
        let session = LocalPTYSession(
            request: .init(nodeID: mac, directory: "~", preset: .loginShell, customCommand: ""),
            isDemo: false, isDark: true, defaults: h.defaults, appearanceStore: model.terminalAppearanceStore,
            connectionService: nil, localPTYLauncher: nil, checkpoints: model.terminalCheckpointStore
        )
        let tabID = TerminalTabID()
        model.registerLocalPTYSession(session, as: tabID)
        session.controller.startCustomTransport(ControlledTerminalPTYTransport())
        try await waitForAirTTYTerminalState("local attached") { session.isConnected && session.isRunning }
        let controller = model.workbenchRouter.ensureWindow(selecting: mac)
        model.selectWorkbenchSession(nodeID: mac, sessionID: tabID, in: controller)
        controller.window.appearance = NSAppearance(named: .darkAqua)
        let root = try XCTUnwrap(controller.window.contentView)
        root.layoutSubtreeIfNeeded()
        XCTAssertTrue(session.terminal.window === controller.window)
        let rep = try XCTUnwrap(root.bitmapImageRepForCachingDisplay(in: root.bounds))
        root.cacheDisplay(in: root.bounds, to: rep)
        let badge = NSHostingView(rootView: RouteBadgeView(source: .session(nil), destination: "这台 Mac")
            .environment(\.locale, Locale(identifier: "zh_CN")).environment(\.colorScheme, .dark)
            .padding(4).background(Color.black))
        badge.frame.size = badge.fittingSize
        let win = NSWindow(contentRect: badge.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        win.contentView = badge
        badge.layoutSubtreeIfNeeded()
        let target = try XCTUnwrap(badge.bitmapImageRepForCachingDisplay(in: badge.bounds))
        badge.cacheDisplay(in: badge.bounds, to: target)
        win.contentView = nil
        let glyphs = try inkRows(target)
        XCTAssertTrue(try inkRows(rep).contains { !$0.isEmpty })
        XCTAssertTrue(containsBadge(in: glyphs, badge: glyphs))
        XCTAssertFalse(containsBadge(in: try inkRows(rep), badge: glyphs), "等待路由 shown for a running local PTY")
        if let path = ProcessInfo.processInfo.environment["AIRTTY_CAPTURE_P205D2_DIR"] {
            let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
            try png.write(to: URL(fileURLWithPath: path).appendingPathComponent("running-local.png"))
        }
        await model.shutdown()
    }
}

extension MacColdRestoreAndLifecycleTests {
    // Compare the visible glyphs of the real localized badge, independent of toolbar position.
    private func inkRows(_ bitmap: NSBitmapImageRep) throws -> [[Int]] {
        let image = try XCTUnwrap(bitmap.cgImage)
        let context = try XCTUnwrap(CGContext(data: nil, width: image.width, height: image.height,
            bitsPerComponent: 8, bytesPerRow: image.width, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0))
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let pixels = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
        return (0..<image.height).map { y in (0..<image.width).filter { pixels[y * image.width + $0] > 120 } }
    }

    private func containsBadge(in image: [[Int]], badge: [[Int]]) -> Bool {
        guard let top = badge.firstIndex(where: { !$0.isEmpty }), let left = badge[top].first else { return false }
        let ink = badge.enumerated().flatMap { y, row in row.map { ($0 - left, y - top) } }
        for (y, row) in image.enumerated() where y + badge.count - top <= image.count {
            for x in row {
                var missed = 0
                for (dx, dy) in ink where !image[y + dy].contains(x + dx) {
                    missed += 1
                    if missed > ink.count / 8 { break }
                }
                if missed <= ink.count / 8 { return true }
            }
        }
        return false
    }
}
