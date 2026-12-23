import AppKit
import Foundation
import SSHMonTestSupport
import SwiftUI
import SwiftTerm
import XCTest
@testable import SSHMonApp
@testable import SSHMonCore
@testable import SSHMonSSHMac

/// P2-05C §4.5 RED-GREEN tests 1–2:
/// 1. Real cold restore (5 sessions × 10,000 lines, multi-window/tab/split manifest, foreground immediate
///    vs background deferred `transport.start == 0`, zero "已恢复会话" banner, `hostNodeID` verification
///    before display, corrupt checkpoint cleanup + offset-0 resume, ended/`.inProcess` history-only).
/// 2. Close / Detach / Forget state machine (`⌘W` confirm-target `.targetChanged`, `.denied`,
///    `.terminationUnconfirmed`, `.removalFailed(hostExitConfirmed: true)` retry, ended tab no-prompt close,
///    Detach keeping host process + writing final checkpoint, Forget active default button policy).
@MainActor
final class MacColdRestoreAndLifecycleTests: XCTestCase {
    let testRoute = AirTTYRoute(kind: .direct, engine: .sshcore, rttMs: 7, observedAt: Date())

    // MARK: - §4.5 #1: Real Cold Restore (5 Sessions × 10,000 Lines, Multi-Window/Tab/Split, Deferred Background, Corrupt & History-Only)

    func testColdRestoreFiveTenThousandLineSessionsDeferredBackgroundHostNodeVerificationCorruptAndHistoryOnly() async throws {
        _ = NSApplication.shared
        #if SSHMON_MAS
        let expectedMainHostNodeID = "peer-node-main"
        let serverMain = ServerDefinition(
            name: "prod-main", host: "10.10.0.1", username: "deploy", usesSSHConfig: false,
            peerNodeID: expectedMainHostNodeID, isPeerSelfHost: true
        )
        let serverEnded = ServerDefinition(name: "mas-inprocess", host: "10.10.0.9", username: "deploy", usesSSHConfig: false)
        #else
        let expectedMainHostNodeID = "node-mac-01"
        let serverMain = ServerDefinition(name: "prod-main", host: "10.10.0.1", username: "deploy", usesSSHConfig: false)
        let serverEnded = serverMain
        #endif
        let serverPeer = ServerDefinition(
            name: "peer-gpu", host: "peer.local", username: "", usesSSHConfig: false,
            peerNodeID: "peer-node-gpu", isPeerSelfHost: true
        )
        let allServers = serverEnded.id == serverMain.id ? [serverMain, serverPeer] : [serverMain, serverEnded, serverPeer]
        let stateDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("airtty-coldrestore-5x10k-\(UUID().uuidString)", isDirectory: true)
        scheduleDirectoryCleanup(stateDir)

        // Phase 1: Establish 5 real sessions (1 foreground tab with 2 split panes + 2 background tabs + 1 workspace tab),
        // feed 10,000 lines each, save checkpoints & layout manifest, then detach (simulating clean Cmd+Q).
        let writerService = FakeConnectionService(defaultRoute: testRoute)
        let writer = try makeIsolatedTestHarness(
            servers: allServers,
            service: writerService,
            sharedStateDir: stateDir
        )
        defer { writer.defaults.removePersistentDomain(forName: writer.suiteName) }

        let tab1Primary = try XCTUnwrap(writer.model.createAdditionalTerminalSession(for: serverMain.id))
        tab1Primary.shellIntegrationAutoInject = false
        let tab1Handle = try await openAirTTYTestTerminal(tab1Primary, using: writerService, route: testRoute)
        let tab1Split = try XCTUnwrap(tab1Primary.splitRight())
        tab1Split.shellIntegrationAutoInject = false
        let tab1SplitHandle = try await nextAirTTYTestEvent(writerService.openedPTYHandles, "split PTY open")
        await writerService.emitRouteUpdate(testRoute, forSession: tab1SplitHandle.sessionID)
        await writerService.emitStateUpdate(.connected, forSession: tab1SplitHandle.sessionID)
        try await waitForAirTTYTerminalState("split connected") { tab1Split.status == .connected }

        let tab2Bg = try XCTUnwrap(writer.model.createAdditionalTerminalSession(for: serverMain.id))
        tab2Bg.shellIntegrationAutoInject = false
        let tab2Handle = try await openAirTTYTestTerminal(tab2Bg, using: writerService, route: testRoute)

        let tab3Corrupt = try XCTUnwrap(writer.model.createAdditionalTerminalSession(for: serverMain.id))
        tab3Corrupt.shellIntegrationAutoInject = false
        let tab3Handle = try await openAirTTYTestTerminal(tab3Corrupt, using: writerService, route: testRoute)

        let tab4Ended = try XCTUnwrap(writer.model.createAdditionalTerminalSession(for: serverEnded.id))
        tab4Ended.shellIntegrationAutoInject = false
        let tab4Handle = try await openAirTTYTestTerminal(tab4Ended, using: writerService, route: testRoute)

        let allFive: [(SSHTerminalSession, FakePTYHandle, String)] = [
            (tab1Primary, tab1Handle, "S1"),
            (tab1Split, tab1SplitHandle, "S2"),
            (tab2Bg, tab2Handle, "S3"),
            (tab3Corrupt, tab3Handle, "S4"),
            (tab4Ended, tab4Handle, "S5")
        ]
        for (sess, handle, tag) in allFive {
            handle.emitOutput(makeHeavyLogPayload(prefix: tag, lineCount: 10_000))
            _ = try await waitForAirTTYTerminalOutput(sess, containing: "\(tag)-line-10000", timeout: .seconds(10))
            await sess.core?.saveCheckpoint()
        }

        let pty1ID = try XCTUnwrap(tab1Handle.ptySessionID)
        let pty2ID = try XCTUnwrap(tab1SplitHandle.ptySessionID)
        let pty3ID = try XCTUnwrap(tab2Handle.ptySessionID)
        let pty4ID = try XCTUnwrap(tab3Handle.ptySessionID)
        let pty5ID = try XCTUnwrap(tab4Handle.ptySessionID)
        let expectedOffset1 = UInt64(makeHeavyLogPayload(prefix: "S1", lineCount: 10_000).utf8.count)

        // Persist v2 multi-window manifest: App-level Workbench tabs + Workbench window (frame/selection only)
        // plus Workspace window owning tab3 corrupt checkpoint with live ptySessionID.
        let accountID = try XCTUnwrap(writer.model.trustedIdentityProvider.activeAccountID)
        let manifest = MacWorkspaceLayoutManifest(
            workbenchTabs: [
                MacWorkspaceLayoutManifest.TabRecord(
                    tabID: tab1Primary.id,
                    serverID: serverMain.id,
                    isLocal: false,
                    splitTree: tab1Primary.splitContainer.splitTree,
                    leaves: [
                        .init(sessionID: tab1Primary.id, serverID: serverMain.id, isLocal: false, ptySessionID: pty1ID, instanceNumber: 1, splitPaneSlot: 0),
                        .init(sessionID: tab1Split.id, serverID: serverMain.id, isLocal: false, ptySessionID: pty2ID, instanceNumber: 1, splitPaneSlot: 1)
                    ]
                ),
                MacWorkspaceLayoutManifest.TabRecord(
                    tabID: tab2Bg.id,
                    serverID: serverMain.id,
                    isLocal: false,
                    splitTree: TerminalSplitTree(leaf: tab2Bg.id),
                    leaves: [.init(sessionID: tab2Bg.id, serverID: serverMain.id, isLocal: false, ptySessionID: pty3ID, instanceNumber: 2)]
                ),
                MacWorkspaceLayoutManifest.TabRecord(
                    tabID: tab4Ended.id,
                    serverID: serverEnded.id,
                    isLocal: false,
                    splitTree: TerminalSplitTree(leaf: tab4Ended.id),
                    leaves: [.init(sessionID: tab4Ended.id, serverID: serverEnded.id, isLocal: false, ptySessionID: pty5ID, instanceNumber: 4)]
                )
            ],
            windows: [
                .workbench(
                    selectedNodeID: serverMain.id,
                    selectedTabID: tab1Primary.id
                ),
                .workspace(
                    selectedNodeID: serverMain.id,
                    selectedTabID: tab3Corrupt.id,
                    tabs: [
                        MacWorkspaceLayoutManifest.TabRecord(
                            tabID: tab3Corrupt.id,
                            serverID: serverMain.id,
                            isLocal: false,
                            splitTree: TerminalSplitTree(leaf: tab3Corrupt.id),
                            leaves: [.init(sessionID: tab3Corrupt.id, serverID: serverMain.id, isLocal: false, ptySessionID: pty4ID, instanceNumber: 3)]
                        )
                    ]
                )
            ]
        )
        await writer.model.shutdown()
        try writer.model.workspaceLayoutStore.save(manifest, forAccountID: accountID)

        // Replace tab3's checkpoint with a valid signed envelope carrying corrupt opaque terminal state
        // so TerminalSessionCore must atomically delete the corrupt checkpoint via `removeCorrupt` and
        // resume the same hosted PTY (`pty4ID`) from offset 0 (NOT 900, and zero duplicate fresh shells).
        let corruptURL = stateDir
            .appendingPathComponent("checkpoints", isDirectory: true)
            .appendingPathComponent("\(tab3Corrupt.id.uuidString).checkpoint")
        XCTAssertTrue(FileManager.default.fileExists(atPath: corruptURL.path))
        let corruptCheckpoint = TerminalCheckpoint(
            sessionID: tab3Corrupt.id,
            ptySessionID: pty4ID,
            streamOffset: 900,
            shellGeneration: 1,
            accountID: accountID,
            hostNodeID: expectedMainHostNodeID,
            cols: 80,
            rows: 24,
            state: Data([0xDE, 0xAD, 0xBE, 0xEF]),
            title: "StaleCorruptTitle",
            workingDirectory: "/stale",
            savedAt: Date()
        )
        var corruptBytes = try corruptCheckpoint.header()
        corruptBytes.append(corruptCheckpoint.state)
        try corruptBytes.write(to: corruptURL, options: .atomic)

        // Phase 2: Cold launch a brand-new AppModel pointing at the same checkpoint/layout directory.
        // Live PTYs in netd: pty1, pty2, pty3, pty4 are alive; pty5 (tab4) has exited -> history-only.
        let readerService = FakeConnectionService(defaultRoute: testRoute)
        let liveOpener = AirTTYPTYSessionInfo.Opener(kind: .thisDevice, deviceName: "Mac", shareID: nil, shareLabel: nil, shareExpiresAt: nil)
        for ptyID in [pty1ID, pty2ID, pty3ID, pty4ID] {
            await readerService.fakePTYSessions.insert(AirTTYPTYSessionInfo(
                ptySessionID: ptyID, shellGeneration: 1, name: "shell", nameIsDefault: true,
                opener: liveOpener, route: testRoute, serverID: serverMain.id.uuidString,
                labels: nil, attachments: [], cols: 80, rows: 24,
                baseOffset: 0, currentOffset: expectedOffset1, exited: false, exitCode: nil,
                createdAt: Date(), lastActivityAt: Date(), detachedAt: Date()
            ))
        }
        await readerService.fakePTYSessions.insert(AirTTYPTYSessionInfo(
            ptySessionID: pty5ID, shellGeneration: 1, name: "ended", nameIsDefault: true,
            opener: liveOpener, route: testRoute, serverID: serverMain.id.uuidString,
            labels: nil, attachments: [], cols: 80, rows: 24,
            baseOffset: 0, currentOffset: expectedOffset1, exited: true, exitCode: 0,
            createdAt: Date(), lastActivityAt: Date(), detachedAt: Date()
        ))

        let reader = try makeIsolatedTestHarness(
            servers: allServers,
            service: readerService,
            sharedStateDir: stateDir
        )
        defer { reader.defaults.removePersistentDomain(forName: reader.suiteName) }

        // Verify hostNodeID mismatch check: if a checkpoint's hostNodeID differs from expected node,
        // buildRestorePlan MUST reject that checkpoint before displaying it.
        let wrongNodePlan = await reader.model.coldRestoreCoordinator.buildRestorePlan(
            knownServerIDs: [serverMain.id, serverPeer.id],
            peerNodeIDByServerID: [serverMain.id: "different-peer-node-id", serverPeer.id: "peer-node-gpu"]
        )
        let wrongNodeLeaf1 = wrongNodePlan?.workbenchTabs.flatMap(\.leaves).first { $0.sessionID == tab1Primary.id }
        XCTAssertNil(wrongNodeLeaf1?.checkpointRead, "Checkpoint with mismatched hostNodeID must be rejected before display")

        // Wait for the verified-account cold restore triggered automatically by observeMeshStatus().
        await reader.model.coldRestoreTask?.value

        // Multi-window selection isolation: Workbench selectedSessionID must stay tab1Primary (NOT overwritten by Workspace window's tab3Corrupt).
        XCTAssertEqual(reader.model.workbenchWindows.map(\.state.selectedSessionID), [tab1Primary.id])
        XCTAssertEqual(reader.model.workspaceWindows.count, 1)
        XCTAssertEqual(reader.model.workspaceWindows.first?.terminalSession?.id, tab3Corrupt.id)

        let restoredTab1 = try XCTUnwrap(reader.model.session(byTabID: tab1Primary.id))
        let restoredSplit = try XCTUnwrap(restoredTab1.splitContainer.session(for: tab1Split.id))
        let restoredTab2 = try XCTUnwrap(reader.model.session(byTabID: tab2Bg.id))
        let restoredTab3 = try XCTUnwrap(reader.model.session(byTabID: tab3Corrupt.id))
        let restoredTab4 = try XCTUnwrap(reader.model.session(byTabID: tab4Ended.id))

        // Foreground tab1 (2 panes) and foreground workspace tab3 restore checkpoint & attach immediately.
        let tab1Text = try await waitForAirTTYTerminalOutput(restoredTab1, containing: "S1-line-10000", timeout: .seconds(5))
        XCTAssertTrue(tab1Text.contains("S1-line-10000"))
        let splitText = try await waitForAirTTYTerminalOutput(restoredSplit, containing: "S2-line-10000", timeout: .seconds(5))
        XCTAssertTrue(splitText.contains("S2-line-10000"))

        // Zero "已恢复会话" toast/banner on normal restore.
        XCTAssertNil(restoredTab1.overlayState.statusToastMessage)
        XCTAssertNil(restoredTab1.lastLifecycleNotice)

        // Corrupt checkpoint file cleaned on disk by TerminalSessionCore and resumed from offset 0 without spawning a duplicate new shell.
        // Drain the 3 foreground PTY open attempts (tab1Primary, tab1Split, tab3Corrupt).
        var initialHandles: [FakePTYHandle] = []
        for idx in 1...3 {
            let h = try await nextAirTTYTestEvent(readerService.openedPTYHandles, "foreground restored PTY #\(idx)")
            initialHandles.append(h)
        }
        XCTAssertEqual(initialHandles.count, 3)
        XCTAssertFalse(FileManager.default.fileExists(atPath: corruptURL.path), "Corrupt checkpoint file must be cleaned on disk")
        let corruptReq = try XCTUnwrap(readerService.openedPTYRequests.first { $0.resume?.ptySessionID == pty4ID })
        XCTAssertEqual(corruptReq.resume?.resumeOffset, 0)
        XCTAssertEqual(readerService.openedPTYRequests.filter { $0.resume == nil }.count, 0, "Cold restore must never open duplicate fresh shells")

        // Background tab2 restored its 10,000-line checkpoint locally with ZERO transport.start until selected!
        let bgText = try await waitForAirTTYTerminalOutput(restoredTab2, containing: "S3-line-10000", timeout: .seconds(5))
        XCTAssertTrue(bgText.contains("S3-line-10000"))
        XCTAssertTrue(restoredTab2.isAwaitingDeferredAttach)
        XCTAssertFalse(readerService.openedPTYRequests.contains { $0.resume?.ptySessionID == pty3ID })

        // Selecting background tab2 triggers deferred attach immediately.
        restoredTab2.attachIfDeferred()
        _ = try await nextAirTTYTestEvent(readerService.openedPTYHandles, "background tab2 deferred attach PTY")
        XCTAssertTrue(readerService.openedPTYRequests.contains { $0.resume?.ptySessionID == pty3ID })

        // Ended tab4 stays `.historyOnly`: readable, searchable, non-writable, zero openPTY until explicit reconnect.
        let historyText = try await waitForAirTTYTerminalOutput(restoredTab4, containing: "S5-line-10000", timeout: .seconds(5))
        XCTAssertTrue(historyText.contains("S5-line-10000"))
        XCTAssertTrue(restoredTab4.isHistoryOnly)
        XCTAssertFalse(restoredTab4.terminal.acceptsShellInput)
        XCTAssertFalse(readerService.openedPTYRequests.contains { $0.resume?.ptySessionID == pty5ID })
        let searchSummary = await restoredTab4.terminal.performSearch(TerminalSearchQuery(text: "S5-line-9999"))
        XCTAssertGreaterThanOrEqual(searchSummary?.matchCount ?? 0, 1)
        XCTAssertEqual(restoredTab4.reconnectAction, .start)

        // Explicit Reconnect opens a fresh shell on history-only tab.
        restoredTab4.reconnect(focusOnConnect: false)
        _ = try await nextAirTTYTestEvent(readerService.openedPTYHandles, "history-only tab4 explicit reconnect PTY")
        XCTAssertTrue(readerService.openedPTYRequests.contains { $0.resume == nil })

        _ = restoredTab3
        await reader.model.shutdown()
    }

    // MARK: - §4.5 #2: Close / Detach / Forget State Machine & Confirm-Target Binding

    func testCloseDetachForgetStateMachineAndConfirmTargetBinding() async throws {
        _ = NSApplication.shared
        let server = ServerDefinition(name: "lifecycle-srv", host: "10.10.0.2", username: "ops", usesSSHConfig: false)
        let visibleWindow = NSWindow(
            contentRect: NSRect(x: 100, y: 100, width: 420, height: 280),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        visibleWindow.isReleasedWhenClosed = false
        visibleWindow.orderFront(nil)
        defer { visibleWindow.close() }

        var pendingAlertCompletion: (@MainActor (NSApplication.ModalResponse) -> Void)?
        var autoConfirmAlerts = false
        let confirmation = MacTerminalCloseConfirmation(
            presentSheet: { _, _, completion in
                if autoConfirmAlerts {
                    completion(.alertFirstButtonReturn)
                } else {
                    pendingAlertCompletion = completion
                }
            },
            fallbackWindowProvider: { visibleWindow }
        )

        let harness = try makeIsolatedTestHarness(servers: [server], closeConfirmation: confirmation)
        scheduleDirectoryCleanup(harness.stateDir)
        defer { harness.defaults.removePersistentDomain(forName: harness.suiteName) }
        let service = harness.service
        let model = harness.model

        // 2A. Confirm-target `.targetChanged`: alert captures identity BEFORE shell replacement;
        // confirming AFTER replacement MUST NOT kill the replacement shell.
        let tabA = try XCTUnwrap(model.createAdditionalTerminalSession(for: server.id))
        tabA.shellIntegrationAutoInject = false
        await service.emitLink(.up(epoch: "e1"))
        let oldHandle = try await openAirTTYTestTerminal(tabA, using: service, route: testRoute)
        let capturedOldIdentity = try XCTUnwrap(tabA.currentAttachmentIdentity)

        model.requestCloseRemoteTab(tabA.id, in: visibleWindow)
        let confirmAfterReplacement = try XCTUnwrap(pendingAlertCompletion)
        pendingAlertCompletion = nil

        await service.emitLink(.down)
        oldHandle.interruptTransport(AirTTYConnError(code: .daemonUnavailable, message: "lost", retryable: true, stage: .channel))
        try await waitForAirTTYTerminalState("restarting") { tabA.status == .daemonRestarting }
        service.enqueueError(AirTTYConnError(code: .sessionNotFound, message: "gone"), for: .openPTY)
        await service.emitLink(.up(epoch: "e2"))
        let replacementHandle = try await nextAirTTYTestEvent(service.openedPTYHandles, "replacement")
        try await waitForAirTTYTerminalState("replacement connected") {
            tabA.status == .connected && tabA.currentAttachmentIdentity != capturedOldIdentity
        }

        confirmAfterReplacement(.alertFirstButtonReturn)
        try await waitForAirTTYTerminalState("targetChanged surfaced") {
            tabA.lastLifecycleNotice == .targetChanged
        }
        XCTAssertNotNil(model.session(byTabID: tabA.id), "Tab must remain open on .targetChanged")
        XCTAssertFalse(replacementHandle.isClosed, "Replacement shell must NOT be terminated when target changed")

        // 2B. Host `.denied` (observer tries to close): keeps tab, attachment, and checkpoint.
        autoConfirmAlerts = true
        let tabObserver = try XCTUnwrap(model.createAdditionalTerminalSession(for: server.id))
        tabObserver.shellIntegrationAutoInject = false
        let obsHandle = try await openAirTTYTestTerminal(tabObserver, using: service, route: testRoute)
        obsHandle.emitEvent(.controlChanged(AirTTYPTYControlState(
            role: .observer, writeMode: "exclusive", controllerDeviceName: "iPad Pro", controlLease: nil
        )))
        try await waitForAirTTYTerminalState("observer mode") { tabObserver.isObserverReadOnly }
        model.requestCloseRemoteTab(tabObserver.id, in: visibleWindow)
        try await waitForAirTTYTerminalState("closeDenied surfaced") {
            if case .closeDenied = tabObserver.lastLifecycleNotice { return true }
            return false
        }
        XCTAssertNotNil(model.session(byTabID: tabObserver.id), "Tab must stay open when host denies close")

        // 2C. `.terminationUnconfirmed` (EOF / transport error before close verdict): keeps tab & checkpoint.
        let tabUnconfirmed = try XCTUnwrap(model.createAdditionalTerminalSession(for: server.id))
        tabUnconfirmed.shellIntegrationAutoInject = false
        let unconfHandle = try await openAirTTYTestTerminal(tabUnconfirmed, using: service, route: testRoute)
        unconfHandle.emitOutput("keep-me\r\n")
        _ = try await waitForAirTTYTerminalOutput(tabUnconfirmed, containing: "keep-me")
        await tabUnconfirmed.core?.saveCheckpoint()
        unconfHandle.scriptExitError(AirTTYConnError(code: .unreachable, message: "network dropped"))
        unconfHandle.finishOutput()
        try await waitForAirTTYTerminalState("failed link") { tabUnconfirmed.status == .failed }
        let unconfOutcome = await model.closeUnattachedRemoteTab(tabUnconfirmed.id)
        if case .terminationUnconfirmed = unconfOutcome {
            XCTAssertNotNil(model.session(byTabID: tabUnconfirmed.id), "Tab must stay open when host exit is unconfirmed")
        } else {
            XCTFail("Expected .terminationUnconfirmed, got \(unconfOutcome)")
        }

        // 2D. Ended tab closes directly without prompt via `forget(.historyOnly)`.
        let tabEnded = try XCTUnwrap(model.createAdditionalTerminalSession(for: server.id))
        tabEnded.shellIntegrationAutoInject = false
        let endedHandle = try await openAirTTYTestTerminal(tabEnded, using: service, route: testRoute)
        endedHandle.scriptExitCode(0)
        endedHandle.finishOutput()
        try await waitForAirTTYTerminalState("ended") { tabEnded.status == .ended }
        let endedOutcome = await model.closeUnattachedRemoteTab(tabEnded.id)
        XCTAssertEqual(endedOutcome, .forgotten)
        XCTAssertNil(model.session(byTabID: tabEnded.id))

        // 2E. Detach keeps host process alive (`detachCount == 1`, `isClosed == false`) and writes final checkpoint.
        let tabDetach = try XCTUnwrap(model.createAdditionalTerminalSession(for: server.id))
        tabDetach.shellIntegrationAutoInject = false
        let detachHandle = try await openAirTTYTestTerminal(tabDetach, using: service, route: testRoute)
        detachHandle.emitOutput("detached-work-output\r\n")
        _ = try await waitForAirTTYTerminalOutput(tabDetach, containing: "detached-work-output")
        await tabDetach.detach()
        XCTAssertEqual(detachHandle.detachCount, 1)
        XCTAssertFalse(detachHandle.isClosed)
        let login = try XCTUnwrap(model.trustedIdentityProvider.activeLogin)
        let savedReads = try await model.terminalCheckpointStore.all(for: login)
        XCTAssertTrue(savedReads.contains { $0.checkpoint?.sessionID == tabDetach.id }, "Detach must persist final checkpoint")

        // 2F. Forget active session alert configuration: default button = "仅删除历史", destructive "结束进程并删除" is non-default.
        let activeForgetAlert = MacTerminalCloseConfirmation.makeForgetAlert(title: "prod-web", hasLiveSessions: true)
        XCTAssertEqual(activeForgetAlert.buttons.count, 3)
        XCTAssertEqual(activeForgetAlert.buttons[0].title, AppLanguageStore.shared.tr("仅删除历史"))
        XCTAssertEqual(activeForgetAlert.buttons[0].keyEquivalent, "\r")
        XCTAssertEqual(activeForgetAlert.buttons[1].title, AppLanguageStore.shared.tr("结束进程并删除"))
        XCTAssertTrue(activeForgetAlert.buttons[1].hasDestructiveAction)
        XCTAssertEqual(activeForgetAlert.buttons[1].keyEquivalent, "")
        XCTAssertEqual(activeForgetAlert.buttons[2].keyEquivalent, "\u{1b}")

        // 2G. `.removalFailed(hostExitConfirmed: true)` retry deletes checkpoint only without re-terminating host.
        final class FailOnceFlag: @unchecked Sendable {
            private let lock = NSLock()
            private var remaining = true
            func consume() -> Bool {
                lock.withLock {
                    defer { remaining = false }
                    return remaining
                }
            }
        }
        let failOnce = FailOnceFlag()
        let failStore = TerminalCheckpointStore(
            directory: harness.stateDir.appendingPathComponent("retry-cp", isDirectory: true),
            removeFile: { url in
                if failOnce.consume() { throw CocoaError(.fileWriteNoPermission) }
                try FileManager.default.removeItem(at: url)
            }
        )
        let retryLogin = try XCTUnwrap(failStore.signIn(account: "https://mesh.airtty.test|retry-user"))
        let retrySession = SSHTerminalSession(
            server: server,
            isDemo: false,
            connectionService: service,
            appearanceStore: makeTestAppearanceStore(),
            checkpoints: failStore,
            checkpointingProvider: { TerminalCheckpointContext(login: retryLogin, hostNodeID: "node-mac-01", policy: .persist) },
            hostingResolverProvider: { MacTerminalHostingResolver(isDirectDaemon: true) },
            closeConfirmation: confirmation
        )
        retrySession.shellIntegrationAutoInject = false
        let retryHandle = try await openAirTTYTestTerminal(retrySession, using: service, route: testRoute)
        retryHandle.emitOutput("retry-forget-output\r\n")
        _ = try await waitForAirTTYTerminalOutput(retrySession, containing: "retry-forget-output")
        await retrySession.core?.saveCheckpoint()
        let retryIdentity = try XCTUnwrap(retrySession.currentAttachmentIdentity)
        var confirmedToken: MacConfirmedTermination?
        confirmation.confirmCloseRemoteTab(
            title: retrySession.tabServerTitle,
            liveIdentities: [retrySession.id: retryIdentity],
            in: visibleWindow
        ) { confirmedToken = $0 }
        let token = try XCTUnwrap(confirmedToken)
        let firstForget = await retrySession.terminateAndForget(confirmed: token)
        XCTAssertEqual(firstForget, .removalFailed(hostExitConfirmed: true))
        XCTAssertEqual(retrySession.lastLifecycleNotice, .removalFailed(hostExitConfirmed: true))
        let closeCallsAfterFirst = retryHandle.closeRequestCount
        XCTAssertEqual(closeCallsAfterFirst, 1)

        // Retry deletes checkpoint ONLY without sending a second close/terminate to host.
        let secondForget = await retrySession.forgetHistoryOnly()
        XCTAssertEqual(secondForget, .forgotten)
        XCTAssertNil(retrySession.lastLifecycleNotice)
        XCTAssertEqual(retryHandle.closeRequestCount, closeCallsAfterFirst, "Retry after hostExitConfirmed must NOT re-terminate host")

        await model.shutdown()
    }
}
