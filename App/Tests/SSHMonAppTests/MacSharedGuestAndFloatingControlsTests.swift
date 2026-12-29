#if !SSHMON_MAS
import AppKit
import os
import SwiftUI
import XCTest
import SSHMonTestSupport
@testable import SSHMonApp
@testable import SSHMonCore

extension MacColdRestoreAndLifecycleTests {
    private var sharedGuestTestRoute: AirTTYRoute {
        AirTTYRoute(kind: .local, engine: nil, via: nil, rttMs: 0,
                    bypassTUN: false, interface: nil, peerService: nil, observedAt: Date())
    }

    private func makeSharedGuestInfo(
        ptyID: String,
        name: String = "Guest Session",
        shareID: String? = "share-guest-1",
        controllerName: String? = "Guest Mac"
    ) -> AirTTYPTYSessionInfo {
        let now = Date()
        let attachments: [AirTTYPTYSessionInfo.AttachedDevice] = controllerName.map {
            [.init(deviceName: $0, isController: true)]
        } ?? []
        return AirTTYPTYSessionInfo(
            ptySessionID: ptyID, shellGeneration: 1, name: name, nameIsDefault: false,
            opener: .init(kind: .share, deviceName: "Guest Mac", shareID: shareID, shareLabel: "Pair", shareExpiresAt: nil),
            route: sharedGuestTestRoute, serverID: nil, labels: nil, attachments: attachments,
            cols: 80, rows: 24, baseOffset: 0, currentOffset: 10, exited: false, exitCode: nil,
            createdAt: now, lastActivityAt: now, detachedAt: nil
        )
    }

    // MARK: - 1. Local Shared Guest: Watch -> Zero Checkpoint -> Takeover -> Detach-Only Close -> Wired Terminate

    func testLocalSharedGuestWatchTakeoverDetachAndTerminateFlow() async throws {
        _ = NSApplication.shared
        var respond: (@MainActor (NSApplication.ModalResponse) -> Void)?
        let sheets = MacTerminalCloseConfirmation(presentSheet: { _, _, complete in respond = complete })
        let h = try makeIsolatedTestHarness(servers: [], closeConfirmation: sheets)
        scheduleDirectoryCleanup(h.stateDir)
        let model = h.model
        let accountID = try XCTUnwrap(model.trustedIdentityProvider.activeAccountID)
        let login = try XCTUnwrap(model.trustedIdentityProvider.activeLogin)
        let ptyID = "shared-local-guest-pty"
        let key = TerminalSessionKey.hosted(accountID: accountID, hostNodeID: "node-mac-01", ptySessionID: ptyID)

        await h.service.fakePTYSessions.insert(makeSharedGuestInfo(ptyID: ptyID))
        try await waitForAirTTYTerminalState("local visitor row appears") {
            model.directoryRows.contains { $0.id == key && $0.actions.contains(.attach) }
        }
        let initialRow = try XCTUnwrap(model.directoryRows.first { $0.id == key })
        XCTAssertEqual(initialRow.actions, [.attach, .terminate, .revokeShare])
        XCTAssertNil(initialRow.checkpoint)

        // 1. Open watch tab: attaches as read-only .observer with initialControlClaim == .never and zero checkpoints.
        h.service.scriptPTYMetadata([.init(
            ptySessionID: ptyID, resumed: true, replayFrom: 0, replayUntil: 0, shellGeneration: 1,
            control: AirTTYPTYControlState(role: .observer, writeMode: "exclusive", controllerDeviceName: "Guest Mac"),
            accessScope: .owner
        )])
        async let firstWatch: FakePTYHandle = nextAirTTYTestEvent(h.service.openedPTYHandles, "first local watch attach")
        try await model.manage(.attach, target: model.managementTarget(initialRow))
        let watchHandle1 = try await firstWatch

        let watchedRow = try XCTUnwrap(model.directoryRows.first { $0.id == key })
        XCTAssertEqual(watchedRow.actions, [.focus, .closeDisplay, .terminate, .revokeShare])
        XCTAssertNil(watchedRow.checkpoint)
        let watchRef = try XCTUnwrap(watchedRow.openTab)
        let watchPane = try XCTUnwrap(model.directoryLocalPane(watchRef))
        XCTAssertTrue(watchPane.isSharedGuestSession)
        XCTAssertNotNil(watchPane.onTerminateSharedGuest)

        try await waitForAirTTYTerminalState("local watch settles in read-only observer") {
            watchPane.isConnected && watchPane.isObserverReadOnly && !watchPane.isAwaitingInitialControlClaim
        }
        await watchPane.core?.waitUntilParserIdle()
        XCTAssertEqual(watchHandle1.claimControlCount, 0, "Opening watch tab must NEVER auto-claim control")
        XCTAssertEqual(watchPane.checkpointStatus.eligibility, .disabled)
        if case .observer(let holder, let requesting, let error, _) = WorkbenchLocalTerminalPane.resolvePrimaryBanner(for: watchPane) {
            XCTAssertEqual(holder, "Guest Mac"); XCTAssertFalse(requesting); XCTAssertNil(error)
        } else {
            XCTFail("Expected floating .observer capsule for shared guest watch")
        }

        // Emit guest output, attempt checkpoint save & layout persist -> ZERO owner checkpoints or manifest tabs/selections!
        watchHandle1.emitOutput("guest secret output\r\n")
        try await waitForAirTTYTerminalState("guest output parsed") { (watchPane.core?.metrics.totalParsedBytes ?? 0) > 0 }
        await watchPane.saveCheckpoint()
        try model.saveSessionLayout()
        let savedArchives = try await model.terminalCheckpointStore.all(for: login)
        XCTAssertTrue(savedArchives.isEmpty, "Shared guest screens must NEVER be written to owner checkpoint store")
        let persistedManifest = try XCTUnwrap(model.workspaceLayoutStore.load(forAccountID: accountID))
        XCTAssertTrue(persistedManifest.workbenchTabs.isEmpty, "Ephemeral watch tab must not persist into layout manifest")
        for win in persistedManifest.windows {
            XCTAssertNotEqual(win.selectedTabID, watchRef.tabID, "Window selection must not reference filtered watch tab")
        }
        XCTAssertEqual(h.service.openedPTYRequests.last?.resume?.attachIntent, .observe)
        XCTAssertNil(h.service.openedPTYRequests.last?.resume?.controlLease)

        // 2. Direct takeover via requestControl() promotes host to .controller and switches capsule to .sharedGuestControlled.
        _ = await watchPane.requestControl()
        XCTAssertEqual(watchHandle1.claimControlCount, 1)
        watchHandle1.emitEvent(.controlChanged(AirTTYPTYControlState(
            role: .controller, writeMode: "exclusive", controllerDeviceName: "This Mac", controlLease: "host-takeover-1"
        )))
        try await waitForAirTTYTerminalState("host takeover settled as controller") {
            watchPane.isConnected && !watchPane.isObserverReadOnly && watchPane.terminal.acceptsShellInput
        }
        XCTAssertEqual(WorkbenchLocalTerminalPane.resolvePrimaryBanner(for: watchPane), .sharedGuestControlled)
        XCTAssertEqual(watchPane.statusText, "共享访客 · 本机已接管")

        // 3. Closing the watch tab via Tab X / Cmd+W (even while .controller!) detaches ONLY and NEVER kills guest PTY!
        let watchTab = try XCTUnwrap(model.workbenchApp.localTabs[watchRef.tabID])
        watchTab.requestClosePane(watchPane.id, in: nil)
        try await waitForAirTTYTerminalState("tab close removes watch tab without confirmation or terminate") {
            model.workbenchApp.localTabs[watchRef.tabID] == nil
        }
        XCTAssertNil(respond, "Closing a shared guest watch tab must not prompt to kill the guest PTY")
        XCTAssertEqual(watchHandle1.detachCount, 1)
        XCTAssertEqual(watchHandle1.closeRequestCount, 0)
        let stillLive = try await h.service.fakePTYSessions.list()
        XCTAssertEqual(stillLive.map(\.ptySessionID), [ptyID], "Guest PTY must remain alive after watch tab closes")

        // 4. Re-open watch tab and trigger wired `onTerminateSharedGuest` -> authoritative DELETE + closes watch tab!
        h.service.scriptPTYMetadata([.init(
            ptySessionID: ptyID, resumed: true, replayFrom: 0, replayUntil: 0, shellGeneration: 1,
            control: AirTTYPTYControlState(role: .observer, writeMode: "exclusive", controllerDeviceName: "Guest Mac"),
            accessScope: .owner
        )])
        let reopenedRow = try XCTUnwrap(model.directoryRows.first { $0.id == key && $0.actions.contains(.attach) })
        async let secondWatch: FakePTYHandle = nextAirTTYTestEvent(h.service.openedPTYHandles, "second watch attach")
        try await model.manage(.attach, target: model.managementTarget(reopenedRow))
        _ = try await secondWatch
        let secondRef = try XCTUnwrap(model.directoryRows.first { $0.id == key }?.openTab)
        let secondPane = try XCTUnwrap(model.directoryLocalPane(secondRef))
        try await waitForAirTTYTerminalState("second watch connected") { secondPane.isConnected }

        let promptWin = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 200),
                                 styleMask: [.titled], backing: .buffered, defer: false)
        promptWin.orderFront(nil)
        defer { promptWin.orderOut(nil) }
        try XCTUnwrap(secondPane.onTerminateSharedGuest)()
        try await waitForAirTTYTerminalState("terminate confirmation presented") { respond != nil }
        try XCTUnwrap(respond)(.alertFirstButtonReturn)
        try await waitForAirTTYTerminalState("authoritative terminate removes guest PTY and closes watch tab") {
            model.workbenchApp.localTabs[secondRef.tabID] == nil && model.directoryRows.isEmpty
        }
        let afterTerminate = try await h.service.fakePTYSessions.list()
        XCTAssertTrue(afterTerminate.isEmpty, "Wired terminate action must DELETE the hosted guest PTY")
        let finalArchives = try await model.terminalCheckpointStore.all(for: login)
        XCTAssertTrue(finalArchives.isEmpty)
        await model.shutdown()
    }

    // MARK: - 2. Peer Shared Guest: Watch -> Takeover -> Detach-Only Close -> Wired Terminate

    func testRemotePeerSharedGuestWatchTakeoverDetachAndTerminateFlow() async throws {
        _ = NSApplication.shared
        var respond: (@MainActor (NSApplication.ModalResponse) -> Void)?
        let sheets = MacTerminalCloseConfirmation(presentSheet: { _, _, complete in respond = complete })
        let peer = ServerDefinition(name: "Studio", host: "peer.test", username: "ops",
                                    usesSSHConfig: false, peerNodeID: "peer", isPeerSelfHost: true)
        let h = try makeIsolatedTestHarness(servers: [peer], closeConfirmation: sheets)
        scheduleDirectoryCleanup(h.stateDir)
        let model = h.model
        let accountID = try XCTUnwrap(model.trustedIdentityProvider.activeAccountID)
        let login = try XCTUnwrap(model.trustedIdentityProvider.activeLogin)
        let ptyID = "shared-peer-guest-pty"
        let key = TerminalSessionKey.hosted(accountID: accountID, hostNodeID: "peer", ptySessionID: ptyID)

        await h.service.fakePTYSessions.insert(makeSharedGuestInfo(ptyID: ptyID), peerNodeID: "peer")
        _ = await model.refreshSessions(on: "peer")
        let row = try XCTUnwrap(model.directoryRows.first { $0.id == key })
        XCTAssertEqual(row.actions, [.attach, .terminate])

        h.service.scriptPTYMetadata([.init(
            ptySessionID: ptyID, resumed: true, replayFrom: 0, replayUntil: 0, shellGeneration: 1,
            control: AirTTYPTYControlState(role: .observer, writeMode: "exclusive", controllerDeviceName: "Guest iPad"),
            accessScope: .owner
        )])
        async let opened: FakePTYHandle = nextAirTTYTestEvent(h.service.openedPTYHandles, "peer watch attach")
        try await model.manage(.attach, target: model.managementTarget(row))
        let handle = try await opened
        let ref = try XCTUnwrap(model.directoryRows.first { $0.id == key }?.openTab)
        let pane = try XCTUnwrap(model.directoryPane(ref))
        XCTAssertTrue(pane.isSharedGuestSession)
        XCTAssertNotNil(pane.onTerminateSharedGuest)
        XCTAssertEqual(h.service.openedPTYRequests.last?.resume?.attachIntent, .observe)

        try await waitForAirTTYTerminalState("peer watch settles as observer") {
            pane.isLiveAttached && pane.isObserverReadOnly
        }
        XCTAssertEqual(pane.checkpointStatus.eligibility, .disabled)
        let banner = TerminalSessionStatusBanner(
            session: pane, isDark: true, primaryText: .white, secondary: .secondary, mint: .green, lineSeparator: .gray
        )
        if case .observer(let holder, _, _, _) = banner.primaryState {
            XCTAssertEqual(holder, "Guest iPad")
        } else {
            XCTFail("Expected .observer banner on peer watch pane")
        }

        // Direct takeover promotes peer watch pane to .sharedGuestControlled.
        _ = await pane.requestControl()
        XCTAssertEqual(handle.claimControlCount, 1)
        handle.emitEvent(.controlChanged(AirTTYPTYControlState(
            role: .controller, writeMode: "exclusive", controllerDeviceName: "This Mac", controlLease: "peer-takeover"
        )))
        try await waitForAirTTYTerminalState("peer watch promoted to controller") {
            pane.isLiveAttached && pane.isControllerAttached && !pane.isObserverReadOnly
        }
        XCTAssertEqual(banner.primaryState, .sharedGuestControlled)

        // Post-takeover `.closeDisplay` via Directory also detaches ONLY and leaves guest PTY alive on peer!
        let controlledRow = try XCTUnwrap(model.directoryRows.first { $0.id == key && $0.actions.contains(.closeDisplay) })
        try await model.manage(.closeDisplay, target: model.managementTarget(controlledRow))
        XCTAssertNil(model.session(byTabID: ref.tabID))
        XCTAssertNil(respond)
        XCTAssertEqual(handle.detachCount, 1)
        XCTAssertEqual(handle.closeRequestCount, 0)
        let peerRemaining = try await h.service.fakePTYSessions.list(peerNodeID: "peer")
        XCTAssertEqual(peerRemaining.map(\.ptySessionID), [ptyID])

        // Re-open and invoke wired terminate action -> DELETE on peer!
        h.service.scriptPTYMetadata([.init(
            ptySessionID: ptyID, resumed: true, replayFrom: 0, replayUntil: 0, shellGeneration: 1,
            control: AirTTYPTYControlState(role: .observer, writeMode: "exclusive", controllerDeviceName: "Guest iPad"),
            accessScope: .owner
        )])
        let liveRow = try XCTUnwrap(model.directoryRows.first { $0.id == key && $0.actions.contains(.attach) })
        async let opened2: FakePTYHandle = nextAirTTYTestEvent(h.service.openedPTYHandles, "peer watch reopen")
        try await model.manage(.attach, target: model.managementTarget(liveRow))
        _ = try await opened2
        let ref2 = try XCTUnwrap(model.directoryRows.first { $0.id == key }?.openTab)
        let pane2 = try XCTUnwrap(model.directoryPane(ref2))
        try await waitForAirTTYTerminalState("peer watch 2 live") { pane2.isLiveAttached }

        let promptWin = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 200),
                                 styleMask: [.titled], backing: .buffered, defer: false)
        promptWin.orderFront(nil)
        defer { promptWin.orderOut(nil) }
        try XCTUnwrap(pane2.onTerminateSharedGuest)()
        try await waitForAirTTYTerminalState("peer terminate sheet presented") { respond != nil }
        try XCTUnwrap(respond)(.alertFirstButtonReturn)
        try await waitForAirTTYTerminalState("peer guest terminated and watch tab closed") {
            model.session(byTabID: ref2.tabID) == nil && !model.directoryRows.contains(where: { $0.id == key })
        }
        let afterDelete = try await h.service.fakePTYSessions.list(peerNodeID: "peer")
        XCTAssertTrue(afterDelete.isEmpty)
        let archives = try await model.terminalCheckpointStore.all(for: login)
        XCTAssertTrue(archives.isEmpty)
        await model.shutdown()
    }

    // MARK: - 3. Mounted Floating Controls: 0.0 pt Canvas Height Delta, 0 Row Delta, Split Alignment & Hit-Test Pass-Through

    func testMountedLocalAndRemoteFloatingControlsKeepZeroHeightDeltaZeroRowDeltaAndPassThroughHits() async throws {
        _ = NSApplication.shared
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("floating-controls-\(UUID().uuidString)", isDirectory: true)
        scheduleDirectoryCleanup(tempDir)
        let appearance = makeTestAppearanceStore()
        let checkpoints = TerminalCheckpointStore(directory: tempDir)
        let rect = NSRect(x: 0, y: 0, width: 720, height: 420)
        let expectedCanvasHeight = rect.height - 8 // TerminalContainer top+bottom 4pt inset

        // 3A. Local pane across .controller <-> .observer <-> .reconnecting <-> .sharedGuest (+ paste/sticky overlays)
        let localWindow = NSWindow(contentRect: rect, styleMask: [.titled], backing: .buffered, defer: false)
        localWindow.isReleasedWhenClosed = false
        defer { localWindow.close() }

        let local = LocalPTYSession(
            request: .init(nodeID: WorkbenchNodeItem.localMacNodeID, directory: "~", preset: .loginShell, customCommand: ""),
            isDemo: false, isDark: true, defaults: .init(), appearanceStore: appearance,
            connectionService: nil, localPTYLauncher: nil, checkpoints: checkpoints, isSharedGuestSession: true
        )
        local.onTerminateSharedGuest = {}
        let transport = FakeTerminalPTYTransport(script: [
            .attached(AirTTYTerminalAttachedInfo(
                sessionID: "flt-local", ptySessionID: "pty-flt-local", route: sharedGuestTestRoute,
                resumed: true, replayFrom: 0, replayUntil: 0, shellGeneration: 1, replacedSession: false, accessScope: .owner
            )),
            .controlChanged(AirTTYPTYControlState(role: .controller, writeMode: "exclusive", controllerDeviceName: "This Mac")),
            .replayEnded(at: 0)
        ])
        local.controller.startCustomTransport(transport)
        try await waitForAirTTYTerminalState("local controller ready") {
            local.isConnected && !local.isObserverReadOnly
        }
        let localHost = NSHostingView(rootView: WorkbenchLocalTerminalPane(activeSession: local, onRestartSession: {}))
        localHost.frame = rect
        localWindow.contentView = localHost
        localHost.layoutSubtreeIfNeeded()

        let baseLocalHeight = local.terminal.frame.height
        let baseLocalRows = local.terminal.currentLayout.rows
        let localTarget = try XCTUnwrap(local.writeTarget)
        XCTAssertEqual(baseLocalHeight, expectedCanvasHeight, accuracy: 0.01)
        XCTAssertEqual(WorkbenchLocalTerminalPane.resolvePrimaryBanner(for: local), .sharedGuestControlled)

        // Transition to .observer + multiline paste + sticky command banner!
        await transport.inject(.controlChanged(AirTTYPTYControlState(
            role: .observer, writeMode: "exclusive", controllerDeviceName: "Guest Mac"
        )))
        try await waitForAirTTYTerminalState("local became observer") { local.isObserverReadOnly }
        local.host.overlay.pendingMultilinePaste = .init(text: "a\nb\nc", target: localTarget, lineCount: 3, preview: "a")
        local.host.overlay.stickyCommandBanner = .init(
            blockID: 1, commandText: "swift test", isRunning: true, exitCode: nil, durationText: "4s", promptBufferRow: 0
        )
        localHost.layoutSubtreeIfNeeded()
        XCTAssertEqual(local.terminal.frame.height, baseLocalHeight, accuracy: 0.01, "Observer + paste + sticky must produce 0.0 pt delta")
        XCTAssertEqual(local.terminal.currentLayout.rows, baseLocalRows, "Observer + paste + sticky must produce 0 row delta")

        // Hit-test pass-through on center/left of terminal canvas while floating capsules are mounted!
        let centerHit = localHost.hitTest(NSPoint(x: 180, y: 200))
        XCTAssertNotNil(centerHit)
        XCTAssertTrue(
            centerHit === local.terminal || centerHit?.isDescendant(of: local.terminal) == true
                || (centerHit is TerminalContainer),
            "Transparent floating overlay backdrop must pass pointer hits to terminal canvas (got \(String(describing: centerHit)))"
        )

        // Transition to .reconnecting -> still 0.0 pt delta and 0 row delta!
        await transport.inject(.reconnecting(attempt: 2, retryInSeconds: 1.5))
        try await waitForAirTTYTerminalState("local reconnecting") {
            if case .reconnecting = local.sessionState?.link { return true }
            return false
        }
        localHost.layoutSubtreeIfNeeded()
        XCTAssertEqual(local.terminal.frame.height, baseLocalHeight, accuracy: 0.01, "Reconnecting capsule must produce 0.0 pt delta")
        XCTAssertEqual(local.terminal.currentLayout.rows, baseLocalRows, "Reconnecting capsule must produce 0 row delta")

        // Back to .controller (sharedGuestControlled) with overlays cleared -> still 0.0 pt delta!
        local.host.overlay.pendingMultilinePaste = nil
        local.host.overlay.stickyCommandBanner = nil
        await transport.inject(.reconnected)
        await transport.inject(.controlChanged(AirTTYPTYControlState(
            role: .controller, writeMode: "exclusive", controllerDeviceName: "This Mac"
        )))
        try await waitForAirTTYTerminalState("local back to controller") { local.isConnected && !local.isObserverReadOnly }
        localHost.layoutSubtreeIfNeeded()
        XCTAssertEqual(local.terminal.frame.height, baseLocalHeight, accuracy: 0.01)
        XCTAssertEqual(local.terminal.currentLayout.rows, baseLocalRows)
        await local.detach()

        // 3B. Remote split stage: Pane A (.observer + paste + OSC52) vs Pane B (silent .controller) -> 0.0 pt delta & aligned!
        let route = AirTTYRoute(kind: .direct, engine: .sshcore, rttMs: 5, observedAt: .now)
        let service = FakeConnectionService(defaultRoute: route)
        service.scriptPTYMetadata([
            .init(ptySessionID: "pty-flt-a", resumed: false, shellGeneration: 1,
                  control: AirTTYPTYControlState(role: .controller, writeMode: "exclusive", controllerDeviceName: "This Mac"),
                  accessScope: .owner),
            .init(ptySessionID: "pty-flt-b", resumed: false, shellGeneration: 1,
                  control: AirTTYPTYControlState(role: .controller, writeMode: "exclusive", controllerDeviceName: "This Mac"),
                  accessScope: .owner)
        ])
        let server = ServerDefinition(name: "flt-remote", host: "127.0.0.1")
        let paneA = SSHTerminalSession(
            server: server, isDemo: false, connectionService: service, appearanceStore: appearance, isSharedGuestSession: true
        )
        paneA.onTerminateSharedGuest = {}
        defer { paneA.stop() }
        let ptyA = try await openAirTTYTestTerminal(paneA, using: service, route: route)
        let paneB = try XCTUnwrap(paneA.splitRight(server: server))
        _ = try await nextAirTTYTestEvent(service.openedPTYHandles, "split pane B")
        try await waitForAirTTYTerminalState("both remote panes attached") {
            paneA.isLiveAttached && paneB.isLiveAttached
        }

        let remoteWin = NSWindow(contentRect: rect, styleMask: [.titled], backing: .buffered, defer: false)
        remoteWin.isReleasedWhenClosed = false
        defer { remoteWin.close() }
        let remoteHost = NSHostingView(rootView: TerminalStageView(
            session: paneA, hostState: HostState(server: server, defaults: .init()), connect: {}
        ))
        remoteHost.frame = rect
        remoteWin.contentView = remoteHost
        remoteHost.layoutSubtreeIfNeeded()

        let baseRemoteHeightA = paneA.terminal.frame.height
        let baseRemoteRowsA = paneA.terminal.currentLayout.rows
        let remoteTargetA = try XCTUnwrap(paneA.writeTarget)
        XCTAssertEqual(baseRemoteHeightA, expectedCanvasHeight, accuracy: 0.01)
        XCTAssertEqual(paneB.terminal.frame.height, baseRemoteHeightA, accuracy: 0.01)

        // Flip Pane A to .observer + paste + OSC 52 + broadcast + sticky + policy note while Pane B stays silent .controller!
        let resizesBefore = os.OSAllocatedUnfairLock(initialState: 0)
        ptyA.setResizeAction { _ in resizesBefore.withLock { $0 += 1 } }
        ptyA.emitEvent(.controlChanged(AirTTYPTYControlState(
            role: .observer, writeMode: "exclusive", controllerDeviceName: "Remote Peer"
        )))
        try await waitForAirTTYTerminalState("paneA observer") { paneA.isObserverReadOnly }
        paneA.checkpointPolicyNote = "当前会话不保存本地存档"
        paneA.host.overlay.pendingMultilinePaste = .init(text: "line1\nline2", target: remoteTargetA, lineCount: 2, preview: "line1")
        paneA.host.overlay.pendingOSC52Clipboard = .init(text: "hello", byteCount: 5, preview: "hello")
        paneA.host.overlay.stickyCommandBanner = .init(
            blockID: 2, commandText: "tail -f app.log", isRunning: true, exitCode: nil, durationText: "12s", promptBufferRow: 0
        )
        paneA.splitContainer.setBroadcastInputEnabled(true)
        remoteHost.layoutSubtreeIfNeeded()

        XCTAssertEqual(paneA.terminal.frame.height, baseRemoteHeightA, accuracy: 0.01, "Remote floating capsules must keep 0.0 pt delta")
        XCTAssertEqual(paneA.terminal.currentLayout.rows, baseRemoteRowsA, "Remote floating capsules must keep 0 row delta")
        XCTAssertEqual(paneA.terminal.frame.height, paneB.terminal.frame.height, accuracy: 0.01, "Split panes must stay pixel-aligned")
        XCTAssertEqual(paneA.terminal.currentLayout.rows, paneB.terminal.currentLayout.rows)
        XCTAssertEqual(resizesBefore.withLock { $0 }, 0, "Floating overlay changes must emit ZERO transport resizes")

        // Remote hit-test pass-through on exposed Pane A canvas while all 6 top-trailing capsules are mounted!
        try await Task.sleep(for: .milliseconds(50))
        remoteWin.layoutIfNeeded()
        remoteHost.layoutSubtreeIfNeeded()
        let remoteLowerHit = remoteHost.hitTest(NSPoint(x: 120, y: 60))
        XCTAssertNotNil(remoteLowerHit)
        XCTAssertTrue(
            remoteLowerHit === paneA.terminal || remoteLowerHit?.isDescendant(of: paneA.terminal) == true
                || (remoteLowerHit is TerminalContainer),
            "Remote floating overlay backdrop must pass clicks through to terminal canvas (got \(String(describing: remoteLowerHit)))"
        )
        paneA.host.overlay.pendingMultilinePaste = nil
        paneA.host.overlay.pendingOSC52Clipboard = nil
        try await Task.sleep(for: .milliseconds(50))
        remoteWin.layoutIfNeeded()
        remoteHost.layoutSubtreeIfNeeded()
        let remoteCenterHit = remoteHost.hitTest(NSPoint(x: 120, y: 180))
        XCTAssertTrue(
            remoteCenterHit === paneA.terminal || remoteCenterHit?.isDescendant(of: paneA.terminal) == true
                || (remoteCenterHit is TerminalContainer),
            "Remote floating overlay backdrop must pass center clicks through to terminal canvas (got \(String(describing: remoteCenterHit)))"
        )
    }
}
#endif
