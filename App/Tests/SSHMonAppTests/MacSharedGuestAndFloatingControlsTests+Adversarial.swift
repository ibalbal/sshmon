#if !SSHMON_MAS
import AppKit
import os
import SwiftUI
import XCTest
import SSHMonTestSupport
@testable import SSHMonApp
@testable import SSHMonCore

extension MacColdRestoreAndLifecycleTests {
    private var adversarialRoute: AirTTYRoute {
        AirTTYRoute(kind: .local, engine: nil, via: nil, rttMs: 0,
                    bypassTUN: false, interface: nil, peerService: nil, observedAt: Date())
    }

    private func makeAdversarialShareInfo(ptyID: String, shareID: String? = "share-adv") -> AirTTYPTYSessionInfo {
        let now = Date()
        return AirTTYPTYSessionInfo(
            ptySessionID: ptyID, shellGeneration: 1, name: "Adv Guest", nameIsDefault: false,
            opener: .init(kind: .share, deviceName: "Guest", shareID: shareID, shareLabel: nil, shareExpiresAt: nil),
            route: adversarialRoute, serverID: nil, labels: nil,
            attachments: [.init(deviceName: "Guest", isController: true)],
            cols: 80, rows: 24, baseOffset: 0, currentOffset: 10, exited: false, exitCode: nil,
            createdAt: now, lastActivityAt: now, detachedAt: nil
        )
    }

    // MARK: - P0 #1 & P0 #3: Colliding Owner Pane + Pending Removal Must Never Be Reused or Mutated by Visitor Ops

    func testCollidingOwnerPaneAndPendingRemovalRemainStrictlyIsolatedAcrossVisitorAttachAndTerminate() async throws {
        _ = NSApplication.shared
        var respond: (@MainActor (NSApplication.ModalResponse) -> Void)?
        let sheets = MacTerminalCloseConfirmation(presentSheet: { _, _, complete in respond = complete })
        let h = try makeIsolatedTestHarness(servers: [], closeConfirmation: sheets)
        scheduleDirectoryCleanup(h.stateDir)
        let model = h.model
        let accountID = try XCTUnwrap(model.trustedIdentityProvider.activeAccountID)
        let ptyID = "colliding-shared-key"
        let key = TerminalSessionKey.hosted(accountID: accountID, hostNodeID: "node-mac-01", ptySessionID: ptyID)

        // 1. Seed a disconnected owner pane AND a pending owner removal under the exact same TerminalSessionKey.
        let ownerPane = model.makeLocalPane(.init(
            nodeID: WorkbenchNodeItem.localMacNodeID, directory: "/tmp", preset: .loginShell, customCommand: ""
        ))
        let ownerTabID = TerminalTabID()
        model.registerLocalPTYSession(ownerPane, as: ownerTabID)
        h.service.scriptPTYMetadata([.init(
            ptySessionID: ptyID, resumed: true, replayFrom: 0, replayUntil: 0, shellGeneration: 1,
            control: AirTTYPTYControlState(role: .controller, writeMode: "exclusive", controllerDeviceName: "This Mac"),
            accessScope: .owner
        )])
        ownerPane.attachExisting(ptySessionID: ptyID)
        let ownerHandle = try await nextAirTTYTestEvent(h.service.openedPTYHandles, "owner pane attach")
        try await waitForAirTTYTerminalState("owner pane attached") { ownerPane.isConnected }
        ownerHandle.scriptExitCode(nil)
        ownerHandle.finishOutput()
        try await waitForAirTTYTerminalState("owner pane disconnected") { ownerPane.core?.directoryState == .disconnected }
        let ownerCore = try XCTUnwrap(ownerPane.core)
        model.sessionCatalog.pending[key] = .init(
            core: ownerCore, failure: .init(hostExitConfirmed: false),
            tab: .init(tabID: ownerTabID, paneID: ownerPane.id), serverID: nil
        )

        // 2. Host list reports a live `.share` visitor session under that same PTY key.
        await h.service.fakePTYSessions.insert(makeAdversarialShareInfo(ptyID: ptyID))
        try await waitForAirTTYTerminalState("colliding share host info appears") {
            model.directoryRows.contains { $0.id == key && $0.hostInfo?.opener.kind == .share }
        }
        let row = try XCTUnwrap(model.directoryRows.first { $0.id == key })
        XCTAssertNil(row.openTab, "Colliding disconnected owner pane must NOT bind to visitor row")
        XCTAssertNil(row.removalFailure, "Colliding owner pending removal must NOT bind to visitor row")
        XCTAssertTrue(row.actions.contains(.attach))

        // 3. Attaching creates a brand-new isolated watch pane (never reuses ownerPane!).
        h.service.scriptPTYMetadata([.init(
            ptySessionID: ptyID, resumed: true, replayFrom: 0, replayUntil: 0, shellGeneration: 1,
            control: AirTTYPTYControlState(role: .observer, writeMode: "exclusive", controllerDeviceName: "Guest"),
            accessScope: .owner
        )])
        async let watchOpened: FakePTYHandle = nextAirTTYTestEvent(h.service.openedPTYHandles, "isolated watch attach")
        try await model.manage(.attach, target: model.managementTarget(row))
        _ = try await watchOpened
        let watchedRow = try XCTUnwrap(model.directoryRows.first { $0.id == key })
        let watchRef = try XCTUnwrap(watchedRow.openTab)
        XCTAssertNotEqual(watchRef.paneID, ownerPane.id, "Visitor attach must NEVER reuse colliding owner pane")
        let watchPane = try XCTUnwrap(model.directoryLocalPane(watchRef))
        XCTAssertTrue(watchPane.isSharedGuestSession)
        XCTAssertEqual(watchPane.checkpointStatus.eligibility, .disabled)
        try await waitForAirTTYTerminalState("isolated watch pane connected") { watchPane.isConnected }

        // 4. Terminating the visitor session deletes the guest PTY & closes ONLY watchPane, leaving ownerCore/pending intact!
        let promptWin = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 200),
                                 styleMask: [.titled], backing: .buffered, defer: false)
        promptWin.orderFront(nil)
        defer { promptWin.orderOut(nil) }
        try XCTUnwrap(watchPane.onTerminateSharedGuest)()
        try await waitForAirTTYTerminalState("terminate sheet shown") { respond != nil }
        try XCTUnwrap(respond)(.alertFirstButtonReturn)
        try await waitForAirTTYTerminalState("visitor terminated and watch tab closed") {
            model.workbenchApp.localTabs[watchRef.tabID] == nil
        }
        XCTAssertNotNil(model.workbenchApp.localTabs[ownerTabID], "Owner tab must survive visitor termination untouched")
        XCTAssertNotNil(model.sessionCatalog.pending[key], "Owner pending removal must NOT be consumed by visitor termination")
        XCTAssertTrue(model.sessionCatalog.pending[key]?.core === ownerCore)
        await model.shutdown()
    }

    // MARK: - P0 #2: Cold Restore Ignores Colliding Owner Checkpoint & Lease for Share PTY (Local + Peer)

    func testColdRestoreNeverInheritsOwnerLeaseOrCheckpointForLocalOrPeerSharePTY() async throws {
        _ = NSApplication.shared
        let mac = WorkbenchNodeItem.localMacNodeID
        let peer = ServerDefinition(name: "Studio", host: "peer.test", username: "ops",
                                    usesSSHConfig: false, peerNodeID: "peer", isPeerSelfHost: true)
        let stateDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cold-share-lease-\(UUID().uuidString)", isDirectory: true)
        scheduleDirectoryCleanup(stateDir)

        let service = FakeConnectionService(defaultRoute: adversarialRoute)
        let writer = try makeIsolatedTestHarness(servers: [peer], service: service, sharedStateDir: stateDir)
        let accountID = try XCTUnwrap(writer.model.trustedIdentityProvider.activeAccountID)
        await writer.model.shutdown()

        // Save owner checkpoints carrying explicit control leases for BOTH a local pane ID and a peer pane ID,
        // then cold-launch a fresh reader harness so TerminalCheckpointStore scans both from disk.
        let localPaneID = TerminalPaneID()
        let peerPaneID = TerminalPaneID()
        let localTabID = TerminalTabID()
        let peerTabID = TerminalTabID()

        let checkpointsDir = stateDir.appendingPathComponent("checkpoints", isDirectory: true)
        try FileManager.default.createDirectory(at: checkpointsDir, withIntermediateDirectories: true)
        func saveLeasedArchive(id: TerminalPaneID, hostNode: String, serverID: String?, ptyID: String, lease: String) throws {
            let cp = TerminalCheckpoint(
                sessionID: id.rawValue,
                ptySessionID: ptyID,
                streamOffset: 42,
                shellGeneration: 1,
                accountID: accountID,
                hostNodeID: hostNode,
                serverID: serverID,
                cols: 80,
                rows: 24,
                state: Data("OWNER SECRET SCREEN".utf8),
                title: "Owner Secret",
                workingDirectory: "/owner/secret",
                savedAt: Date(),
                controlLease: lease
            )
            var bytes = try cp.header()
            bytes.append(cp.state)
            try bytes.write(to: checkpointsDir.appendingPathComponent("\(id.uuidString).checkpoint"), options: .atomic)
        }
        try saveLeasedArchive(id: localPaneID, hostNode: "node-mac-01", serverID: nil, ptyID: "share-local-leased", lease: "lease-owner-local")
        try saveLeasedArchive(id: peerPaneID, hostNode: "peer", serverID: peer.id.uuidString, ptyID: "share-peer-leased", lease: "lease-owner-peer")

        let manifest = MacWorkspaceLayoutManifest(
            workbenchTabs: [
                .init(tabID: localTabID, serverID: mac, isLocal: true, splitTree: TerminalSplitTree(leaf: localPaneID),
                      leaves: [.init(sessionID: localPaneID, serverID: mac, isLocal: true, ptySessionID: "share-local-leased", localDirectory: "/tmp")]),
                .init(tabID: peerTabID, serverID: peer.id, isLocal: false, splitTree: TerminalSplitTree(leaf: peerPaneID),
                      leaves: [.init(sessionID: peerPaneID, serverID: peer.id, isLocal: false, ptySessionID: "share-peer-leased", localDirectory: "/tmp")])
            ],
            windows: [.workbench(selectedNodeID: mac, selectedTabID: localTabID)]
        )
        try MacWorkspaceLayoutStore(directory: stateDir).save(manifest, forAccountID: accountID)

        await service.fakePTYSessions.insert(makeAdversarialShareInfo(ptyID: "share-local-leased"))
        await service.fakePTYSessions.insert(makeAdversarialShareInfo(ptyID: "share-peer-leased"), peerNodeID: "peer")

        let reader = try makeIsolatedTestHarness(servers: [peer], service: service, sharedStateDir: stateDir)
        let readerLogin = try XCTUnwrap(reader.model.trustedIdentityProvider.activeLogin)
        let seededReads = try await reader.model.terminalCheckpointStore.all(for: readerLogin)
        XCTAssertEqual(seededReads.count, 2, "Both leased owner checkpoints must exist on disk before buildRestorePlan")

        let rawPlan = await reader.model.coldRestoreCoordinator.buildRestorePlan(
            knownServerIDs: [peer.id], peerNodeIDByServerID: [peer.id: "peer"]
        )
        let plan = try XCTUnwrap(rawPlan)
        let leavesByID = Dictionary(uniqueKeysWithValues: plan.workbenchTabs.flatMap(\.leaves).map { ($0.sessionID, $0) })
        for (id, expectedPTY) in [(localPaneID, "share-local-leased"), (peerPaneID, "share-peer-leased")] {
            let leaf = try XCTUnwrap(leavesByID[id])
            XCTAssertTrue(leaf.isSharedGuestSession, "Share PTY \(expectedPTY) must be tagged isSharedGuestSession")
            XCTAssertNil(leaf.checkpointRead, "Share PTY \(expectedPTY) must NOT inherit colliding owner checkpoint")
            XCTAssertEqual(leaf.initialControlClaim, .never)
            if case .restore(let resume) = leaf.openIntent {
                XCTAssertEqual(resume.ptySessionID, expectedPTY)
                XCTAssertEqual(resume.attachIntent, .observe, "Share PTY must NEVER inherit owner .auto lease intent")
                XCTAssertNil(resume.controlLease, "Share PTY must NEVER inherit owner controlLease")
            } else {
                XCTFail("Expected .restore(.observe) for \(expectedPTY)")
            }
        }
        await reader.model.shutdown()
    }

    // MARK: - P1 #4, P1 #6, P1 #7: Positive .controller Only, Dropped Host Record, Non-Silent Toast & Window Selection

    func testPositiveControllerProjectionDroppedHostRecordAndMixedSplitClose() async throws {
        _ = NSApplication.shared
        let h = try makeIsolatedTestHarness(servers: [])
        scheduleDirectoryCleanup(h.stateDir)
        let model = h.model
        let accountID = try XCTUnwrap(model.trustedIdentityProvider.activeAccountID)
        let ptyID = "share-awaiting-ctrl"
        let key = TerminalSessionKey.hosted(accountID: accountID, hostNodeID: "node-mac-01", ptySessionID: ptyID)

        // 1. Attached shared-guest pane with controlState == nil MUST NOT claim "本机已接管"!
        let local = model.makeLocalPane(.init(
            nodeID: WorkbenchNodeItem.localMacNodeID, directory: "/tmp", preset: .loginShell, customCommand: ""
        ), isSharedGuestSession: true)
        let tabID = TerminalTabID()
        model.registerLocalPTYSession(local, as: tabID)
        let transport = FakeTerminalPTYTransport(script: [
            .attached(AirTTYTerminalAttachedInfo(
                sessionID: "await-ctrl", ptySessionID: ptyID, route: adversarialRoute,
                resumed: true, replayFrom: 0, replayUntil: 0, shellGeneration: 1, replacedSession: false, accessScope: .owner
            ))
        ])
        local.controller.startCustomTransport(transport)
        try await waitForAirTTYTerminalState("local attached without controlState yet") { local.isConnected }
        XCTAssertFalse(local.isControllerAttached)
        XCTAssertNotEqual(WorkbenchLocalTerminalPane.resolvePrimaryBanner(for: local), .sharedGuestControlled)
        XCTAssertEqual(local.statusText, TerminalSharedGuestBannerCopy.awaitingControl)

        // Same for remote SSHTerminalSession before controlState arrives!
        let remoteTransport = FakeTerminalPTYTransport(script: [
            .attached(AirTTYTerminalAttachedInfo(
                sessionID: "remote-await-ctrl", ptySessionID: "remote-no-ctrl", route: adversarialRoute,
                resumed: true, replayFrom: 0, replayUntil: 0, shellGeneration: 1, replacedSession: false, accessScope: .owner
            ))
        ])
        let remote = SSHTerminalSession(
            server: ServerDefinition(name: "r", host: "127.0.0.1"),
            isDemo: false, connectionService: nil, appearanceStore: model.terminalAppearanceStore,
            checkpoints: model.terminalCheckpointStore, isSharedGuestSession: true
        )
        let remoteCore = TerminalSessionCore(
            id: remote.id.rawValue, transport: remoteTransport, appearance: model.terminalAppearanceStore,
            checkpoints: model.terminalCheckpointStore, checkpointing: nil,
            hostingResolver: MacTerminalHostingResolver(isDirectDaemon: true),
            restoring: nil, restorationMode: .automatic, opening: .new, initialSize: TerminalSize(cols: 80, rows: 24)
        )
        remote.installCore(remoteCore)
        remoteCore.start()
        defer { remote.stop() }
        try await waitForAirTTYTerminalState("remote attached with nil controlState") { remote.isLiveAttached }
        XCTAssertNil(remote.core?.state.controlState)
        XCTAssertFalse(remote.isControllerAttached)
        XCTAssertEqual(TerminalSessionStatusBanner.resolvePrimaryState(for: remote), .sharedGuestAwaitingControl)
        await remoteTransport.inject(.controlChanged(AirTTYPTYControlState(
            role: .controller, writeMode: "exclusive", controllerDeviceName: "This Mac"
        )))
        try await waitForAirTTYTerminalState("remote promoted to controller") { remote.isControllerAttached }
        XCTAssertEqual(TerminalSessionStatusBanner.resolvePrimaryState(for: remote), .sharedGuestControlled)

        // 2. Host list drops the guest PTY while watch tab is open -> stays [.focus, .closeDisplay], terminate unavailable,
        //    and clicking callback gives visible toast feedback instead of silent no-op!
        _ = await model.refreshSessions(on: "node-mac-01")
        let droppedRow = try XCTUnwrap(model.directoryRows.first { $0.id == key })
        XCTAssertEqual(droppedRow.actions, [.focus, .closeDisplay])
        XCTAssertFalse(local.isTerminateSharedGuestAvailable)
        try XCTUnwrap(local.onTerminateSharedGuest)()
        XCTAssertNotNil(local.host.overlay.statusToastMessage, "Unavailable terminate must surface visible toast feedback")

        // 3. Selecting the watch tab and saving layout filters BOTH the tab AND window.selectedTabID!
        let win = model.workbenchRouter.ensureWindow(selecting: WorkbenchNodeItem.localMacNodeID)
        win.state.selectedSessionID = tabID
        try model.saveSessionLayout()
        let saved = try XCTUnwrap(model.workspaceLayoutStore.load(forAccountID: accountID))
        XCTAssertTrue(saved.workbenchTabs.isEmpty)
        XCTAssertTrue(saved.windows.allSatisfy { $0.selectedTabID == nil })

        // 4. Explicit .controller event transitions local watch pane to .sharedGuestControlled.
        await transport.inject(.controlChanged(AirTTYPTYControlState(
            role: .controller, writeMode: "exclusive", controllerDeviceName: "This Mac"
        )))
        try await waitForAirTTYTerminalState("local promoted to controller") { local.isControllerAttached }
        XCTAssertEqual(WorkbenchLocalTerminalPane.resolvePrimaryBanner(for: local), .sharedGuestControlled)

        // 5. Mixed split (normal local pane + shared guest watch pane): closing the watch pane via
        //    requestClosePane detaches ONLY the watch pane and leaves the sibling normal pane alive.
        let tab = try XCTUnwrap(model.workbenchApp.localTabs[tabID])
        let sibling = try XCTUnwrap(tab.split(axis: .horizontal))
        XCTAssertEqual(tab.leafIDs.count, 2)
        tab.requestClosePane(local.id, in: nil)
        XCTAssertEqual(tab.leafIDs, [sibling.id], "Closing watch pane in a mixed split must remove only the watch leaf")
        await local.detach()
        await model.shutdown()
    }

    // MARK: - P1 #5 & P2 #8: Narrow 220pt Split Zero-Overlap Stacking & 28pt Paste Button Targets

    func testNarrowSplitAdaptiveTopOverlayStacksWithoutOverlapAndPasteButtonsMeet28ptFloor() async throws {
        _ = NSApplication.shared
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("narrow-stack-\(UUID().uuidString)", isDirectory: true)
        scheduleDirectoryCleanup(tempDir)
        let appearance = makeTestAppearanceStore()
        let checkpoints = TerminalCheckpointStore(directory: tempDir)

        let narrowRect = NSRect(x: 0, y: 0, width: 220, height: 280)
        let win = NSWindow(contentRect: narrowRect, styleMask: [.titled], backing: .buffered, defer: false)
        win.isReleasedWhenClosed = false
        defer { win.close() }

        let local = LocalPTYSession(
            request: .init(nodeID: WorkbenchNodeItem.localMacNodeID, directory: "~", preset: .loginShell, customCommand: ""),
            isDemo: false, isDark: true, defaults: .init(), appearanceStore: appearance,
            connectionService: nil, localPTYLauncher: nil, checkpoints: checkpoints, isSharedGuestSession: true
        )
        local.onTerminateSharedGuest = {}
        let transport = FakeTerminalPTYTransport(script: [
            .attached(AirTTYTerminalAttachedInfo(
                sessionID: "narrow-both", ptySessionID: "pty-narrow-both", route: adversarialRoute,
                resumed: true, replayFrom: 0, replayUntil: 0, shellGeneration: 1, replacedSession: false, accessScope: .owner
            )),
            .controlChanged(AirTTYPTYControlState(role: .controller, writeMode: "exclusive", controllerDeviceName: "This Mac")),
            .replayEnded(at: 0)
        ])
        local.controller.startCustomTransport(transport)
        try await waitForAirTTYTerminalState("narrow controller ready") { local.isControllerAttached }
        let localTarget = try XCTUnwrap(local.writeTarget)

        await transport.inject(.controlChanged(AirTTYPTYControlState(
            role: .observer, writeMode: "exclusive", controllerDeviceName: "Long-Guest-Name"
        )))
        try await waitForAirTTYTerminalState("narrow observer ready") { local.isObserverReadOnly }

        func settleWindow(_ window: NSWindow, hosting: NSView) async throws {
            window.makeKeyAndOrderFront(nil)
            for _ in 0..<6 {
                try await Task.sleep(for: .milliseconds(25))
                window.layoutIfNeeded()
                hosting.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
            }
        }

        func findInteractiveControls(in view: NSView) -> [NSView] {
            var found: [NSView] = []
            if view is NSButton || String(describing: type(of: view)).contains("KeyViewProxy") {
                found.append(view)
                return found
            }
            for child in view.subviews { found.append(contentsOf: findInteractiveControls(in: child)) }
            return found
        }

        let host = NSHostingView(rootView: WorkbenchLocalTerminalPane(activeSession: local, onRestartSession: {}))
        host.frame = narrowRect
        win.contentView = host
        win.setContentSize(narrowRect.size)
        try await settleWindow(win, hosting: host)
        let baseHeight = local.terminal.frame.height
        let baseRows = local.terminal.currentLayout.rows

        // Activate BOTH leading (sticky command) and trailing (observer + OSC52) inside a 220pt narrow pane.
        local.host.overlay.stickyCommandBanner = .init(
            blockID: 9, commandText: "swift test --filter VeryLongCommandName", isRunning: true, exitCode: nil, durationText: "9s", promptBufferRow: 0
        )
        local.host.overlay.pendingOSC52Clipboard = .init(text: "clip", byteCount: 4, preview: "clip")
        try await settleWindow(win, hosting: host)

        XCTAssertNotNil(local.host.overlay.stickyCommandBanner, "Sticky command banner must remain active after settle")
        XCTAssertNotNil(local.host.overlay.pendingOSC52Clipboard, "OSC 52 prompt must remain active after settle")
        XCTAssertEqual(local.terminal.frame.height, baseHeight, accuracy: 0.01)
        XCTAssertEqual(local.terminal.currentLayout.rows, baseRows)

        // Collect every mounted SwiftUI button via AppKit's official accessibility tree (handles ViewThatFits & GlassEffectContainer).
        let axSnap = NetdAccessibilitySnapshot.collect(from: host)
        var seenButtons = Set<String>()
        let narrowButtons: [(title: String, frame: NSRect, entry: NetdAccessibilitySnapshot.ButtonEntry)] = axSnap.buttons.compactMap { entry in
            guard entry.frame.width > 0.5 && entry.frame.height > 0.5 else { return nil }
            let hostFrame = host.convert(win.convertFromScreen(entry.frame), from: nil)
            let dedupKey = "\(entry.title)|\(Int(hostFrame.minX.rounded()))|\(Int(hostFrame.minY.rounded()))"
            guard seenButtons.insert(dedupKey).inserted else { return nil }
            return (entry.title, hostFrame, entry)
        }
        let summary = narrowButtons.map { "\($0.title)@\($0.frame)" }.joined(separator: ", ")
        let titles = Set(narrowButtons.map(\.title))
        XCTAssertTrue(titles.contains("接管控制"), "Observer Takeover button must mount: [\(summary)]")
        XCTAssertTrue(titles.contains("中断") || titles.contains("中断共享访客会话"), "Shared-guest Terminate button must mount: [\(summary)]")
        XCTAssertTrue(titles.contains("写入剪贴板"), "OSC 52 allow button must mount: [\(summary)]")
        XCTAssertTrue(titles.contains("拒绝"), "OSC 52 deny button must mount: [\(summary)]")
        XCTAssertTrue(titles.contains("跳至命令顶部"), "Leading sticky jump button must mount: [\(summary)]")
        XCTAssertTrue(titles.contains("复制当前命令完整输出") || titles.contains("复制输出"), "Leading sticky copy button must mount: [\(summary)]")

        for i in 0..<narrowButtons.count {
            let b = narrowButtons[i]
            XCTAssertGreaterThanOrEqual(b.frame.minX, -0.5, "Button \(b.title) must not overflow left edge: \(b.frame)")
            XCTAssertLessThanOrEqual(b.frame.maxX, narrowRect.width + 0.5, "Button \(b.title) must not overflow right edge: \(b.frame)")
            XCTAssertGreaterThanOrEqual(b.frame.width, 27.5, "Button \(b.title) width must meet 28pt floor: \(b.frame)")
            XCTAssertGreaterThanOrEqual(b.frame.height, 27.5, "Button \(b.title) height must meet 28pt floor: \(b.frame)")
            for j in (i + 1)..<narrowButtons.count {
                let overlap = b.frame.intersection(narrowButtons[j].frame)
                XCTAssertTrue(
                    overlap.isNull || overlap.width < 1 || overlap.height < 1,
                    "Floating buttons must NEVER overlap in 220pt narrow pane: \(b.title)@\(b.frame) vs \(narrowButtons[j].title)@\(narrowButtons[j].frame)"
                )
            }
        }

        // Verify clicking a mounted floating capsule button actually invokes its wired action (OSC 52 deny).
        let denyButton = try XCTUnwrap(narrowButtons.first { $0.title == "拒绝" })
        XCTAssertTrue(denyButton.entry.performPress(), "Pressing floating OSC 52 deny button must succeed")
        try await waitForAirTTYTerminalState("OSC 52 dismissed via floating capsule press") {
            local.host.overlay.pendingOSC52Clipboard == nil
        }

        // Verify all 3 multiline paste capsule controls have >= 28pt height & width via mounted control frames.
        let pasteSlot = TerminalMultilinePasteSlot(
            host: local.host, isDark: true, secondary: .secondary, mint: MonitorColor.mint, lineSeparator: .gray
        )
        local.host.overlay.pendingMultilinePaste = .init(text: "a\nb", target: localTarget, lineCount: 2, preview: "a")
        let pasteController = NSHostingController(rootView: pasteSlot)
        let pasteView = pasteController.view
        let fitting = pasteView.fittingSize
        let pasteSize = NSSize(width: max(fitting.width, 320), height: max(fitting.height, 44))
        pasteView.frame = NSRect(origin: .zero, size: pasteSize)
        let pasteWin = NSWindow(contentRect: pasteView.frame, styleMask: [.titled], backing: .buffered, defer: false)
        pasteWin.isReleasedWhenClosed = false
        pasteWin.contentViewController = pasteController
        pasteWin.setContentSize(pasteSize)
        defer { pasteWin.close() }
        try await settleWindow(pasteWin, hosting: pasteView)

        let pasteControls = findInteractiveControls(in: pasteView)
        XCTAssertEqual(pasteControls.count, 3, "Multiline paste capsule must expose all 3 interactive controls")
        for control in pasteControls {
            XCTAssertGreaterThanOrEqual(control.frame.width, 28.0, "Button width must meet 28pt macOS floor")
            XCTAssertGreaterThanOrEqual(control.frame.height, 28.0, "Button height must meet 28pt macOS floor")
        }
        await local.detach()
    }
}
#endif
