#if !SSHMON_MAS
import AppKit
import XCTest
import SSHMonTestSupport
@testable import SSHMonApp
@testable import SSHMonCore

extension MacColdRestoreAndLifecycleTests {
    private var localAutoClaimRoute: AirTTYRoute {
        AirTTYRoute(kind: .local, engine: nil, via: nil, rttMs: 0,
                    bypassTUN: false, interface: nil, peerService: nil, observedAt: Date())
    }

    private func makeLocalSessionInfo(
        ptyID: String,
        name: String = "Local Dev",
        openerKind: AirTTYPTYSessionInfo.Opener.Kind = .thisDevice,
        attachments: [AirTTYPTYSessionInfo.AttachedDevice] = []
    ) -> AirTTYPTYSessionInfo {
        let now = Date()
        return AirTTYPTYSessionInfo(
            ptySessionID: ptyID, shellGeneration: 1, name: name, nameIsDefault: false,
            opener: .init(
                kind: openerKind, deviceName: "This Mac",
                shareID: openerKind == .share ? "share-1" : nil,
                shareLabel: nil, shareExpiresAt: nil
            ),
            route: localAutoClaimRoute, serverID: nil, labels: nil, attachments: attachments,
            cols: 80, rows: 24, baseOffset: 0, currentOffset: 0, exited: false, exitCode: nil,
            createdAt: now, lastActivityAt: now, detachedAt: attachments.isEmpty ? now : nil
        )
    }

    // MARK: - 1. Directory Reopen Zero-Flash UI Projection (P2-01) & Strict One-Shot Reattach (P1-01)

    func testLocalDirectoryReopenZeroFlashAcrossBannerStatusAndSidebarAndStrictOneShotOnReattach() async throws {
        _ = NSApplication.shared
        let h = try makeIsolatedTestHarness(servers: [])
        scheduleDirectoryCleanup(h.stateDir)
        let model = h.model
        let accountID = try XCTUnwrap(model.trustedIdentityProvider.activeAccountID)

        // 1. Uncontrolled local reopen -> zero "本机旁观"/"正在旁观" across banner, statusText, AND sidebar during claim.
        let freePTY = "local-reopen-free"
        await h.service.fakePTYSessions.insert(makeLocalSessionInfo(ptyID: freePTY))
        h.service.scriptPTYMetadata([
            .init(
                ptySessionID: freePTY, resumed: true, replayFrom: 0, replayUntil: 0, shellGeneration: 1,
                control: AirTTYPTYControlState(role: .observer, writeMode: "exclusive", controllerDeviceName: nil),
                accessScope: .owner
            )
        ])
        let freeKey = TerminalSessionKey.hosted(accountID: accountID, hostNodeID: "node-mac-01", ptySessionID: freePTY)
        try await waitForAirTTYTerminalState("local free row appears") {
            model.directoryRows.contains { $0.id == freeKey && $0.actions.contains(.attach) }
        }
        let freeRow = try XCTUnwrap(model.directoryRows.first { $0.id == freeKey })

        async let freeOpened: FakePTYHandle = nextAirTTYTestEvent(h.service.openedPTYHandles, "local free reopen")
        try await model.manage(.attach, target: model.managementTarget(freeRow))
        let freeHandle = try await freeOpened
        let freeTabRef = try XCTUnwrap(model.directoryRows.first { $0.id == freeKey }?.openTab)
        let freePane = try XCTUnwrap(model.directoryLocalPane(freeTabRef))

        // Phase A (initial observer while one-shot claim is in flight): ALL 3 UI projections suppress transient observer state!
        try await waitForAirTTYTerminalState("uncontrolled reopen submits one-shot claim") {
            freePane.isConnected && freePane.isRequestingControl
        }
        XCTAssertEqual(freeHandle.claimControlCount, 1)
        XCTAssertTrue(freePane.isAwaitingInitialControlClaim)
        XCTAssertNil(WorkbenchLocalTerminalPane.resolvePrimaryBanner(for: freePane))
        XCTAssertEqual(freePane.statusText, "本地后台运行中", "statusText must not flash '正在旁观' during auto-claim")
        XCTAssertNil(model.directoryDisplayRole(freeTabRef), "Sidebar displayRole must suppress .observer during auto-claim")
        let inFlightSidebar = WorkbenchSessionRowContent(
            row: try XCTUnwrap(model.directoryRows.first { $0.id == freeKey }),
            display: .init(
                title: model.directoryDisplayTitle(freeTabRef),
                directory: model.directoryWorkingDirectory(freeTabRef),
                role: model.directoryDisplayRole(freeTabRef)
            )
        )
        XCTAssertFalse(inFlightSidebar.notes.contains("本机旁观"), "Sidebar must not flash '本机旁观' during auto-claim")

        // Phase B (host grants controller): writable, settled, zero observer UI.
        freeHandle.emitEvent(.controlChanged(AirTTYPTYControlState(
            role: .controller, writeMode: "exclusive", controllerDeviceName: "This Mac", controlLease: "lease-local-1"
        )))
        try await waitForAirTTYTerminalState("uncontrolled reopen becomes controller") {
            freePane.sessionState?.controlRole == .controller && !freePane.isAwaitingInitialControlClaim
        }
        XCTAssertNil(WorkbenchLocalTerminalPane.resolvePrimaryBanner(for: freePane))
        XCTAssertEqual(model.directoryDisplayRole(freeTabRef), .controller)

        // Phase C (P1-01): Lose control -> disconnect -> reattach SAME tab via manage(.attach) when uncontrolled
        // MUST NOT send a second auto-claim (cumulative == 1)!
        freeHandle.emitEvent(.controlChanged(AirTTYPTYControlState(
            role: .observer, writeMode: "exclusive", controllerDeviceName: "MacBook Neo"
        )))
        try await waitForAirTTYTerminalState("demoted to observer") { freePane.isObserverReadOnly }
        freeHandle.scriptExitCode(nil)
        freeHandle.finishOutput()
        try await waitForAirTTYTerminalState("free tab disconnected") { freePane.core?.directoryState == .disconnected }

        await h.service.fakePTYSessions.insert(makeLocalSessionInfo(ptyID: freePTY))
        h.service.scriptPTYMetadata([
            .init(
                ptySessionID: freePTY, resumed: true, replayFrom: 0, replayUntil: 0, shellGeneration: 1,
                control: AirTTYPTYControlState(role: .observer, writeMode: "exclusive", controllerDeviceName: nil),
                accessScope: .owner
            )
        ])
        _ = await model.refreshSessions(on: "node-mac-01")
        try await waitForAirTTYTerminalState("disconnected row offers attach") {
            model.directoryRows.contains { $0.id == freeKey && $0.actions.contains(.attach) }
        }
        let discRow = try XCTUnwrap(model.directoryRows.first { $0.id == freeKey })
        async let reattached: FakePTYHandle = nextAirTTYTestEvent(h.service.openedPTYHandles, "same-tab reattach")
        try await model.manage(.attach, target: model.managementTarget(discRow))
        let reattachedHandle = try await reattached
        try await waitForAirTTYTerminalState("same-tab reattach settles as observer") {
            freePane.isConnected && freePane.isObserverReadOnly && !freePane.isAwaitingInitialControlClaim
        }
        await freePane.core?.waitUntilParserIdle()
        XCTAssertEqual(reattachedHandle.claimControlCount, 0, "Reattaching same tab after losing control must NOT re-claim")
        XCTAssertEqual(freeHandle.claimControlCount + reattachedHandle.claimControlCount, 1)

        // 2. Controlled by "MacBook Neo" -> 0 claims, observer banner + "MacBook Neo 正在控制" sidebar note.
        let busyPTY = "local-reopen-busy"
        await h.service.fakePTYSessions.insert(makeLocalSessionInfo(
            ptyID: busyPTY, name: "Neo Active", openerKind: .ownDevice,
            attachments: [.init(deviceName: "MacBook Neo", isController: true)]
        ))
        h.service.scriptPTYMetadata([
            .init(
                ptySessionID: busyPTY, resumed: true, replayFrom: 0, replayUntil: 0, shellGeneration: 1,
                control: AirTTYPTYControlState(role: .observer, writeMode: "exclusive", controllerDeviceName: "MacBook Neo"),
                accessScope: .owner
            )
        ])
        let busyKey = TerminalSessionKey.hosted(accountID: accountID, hostNodeID: "node-mac-01", ptySessionID: busyPTY)
        try await waitForAirTTYTerminalState("busy row appears") {
            model.directoryRows.contains { $0.id == busyKey && $0.actions.contains(.attach) }
        }
        let busyRow = try XCTUnwrap(model.directoryRows.first { $0.id == busyKey })
        async let busyOpened: FakePTYHandle = nextAirTTYTestEvent(h.service.openedPTYHandles, "busy reopen")
        try await model.manage(.attach, target: model.managementTarget(busyRow))
        let busyHandle = try await busyOpened
        let busyTabRef = try XCTUnwrap(model.directoryRows.first { $0.id == busyKey }?.openTab)
        let busyPane = try XCTUnwrap(model.directoryLocalPane(busyTabRef))

        try await waitForAirTTYTerminalState("busy reopen settles as observer") {
            busyPane.isConnected && busyPane.isObserverReadOnly && !busyPane.isAwaitingInitialControlClaim
        }
        await busyPane.core?.waitUntilParserIdle()
        XCTAssertEqual(busyHandle.claimControlCount, 0)
        if case .observer(let holder, let requesting, let error, _) = WorkbenchLocalTerminalPane.resolvePrimaryBanner(for: busyPane) {
            XCTAssertEqual(holder, "MacBook Neo"); XCTAssertFalse(requesting); XCTAssertNil(error)
        } else { XCTFail("Expected .observer banner for MacBook Neo") }
        let busySidebar = WorkbenchSessionRowContent(
            row: try XCTUnwrap(model.directoryRows.first { $0.id == busyKey }),
            display: .init(title: busyPane.title, directory: busyPane.workingDirectory, role: model.directoryDisplayRole(busyTabRef))
        )
        XCTAssertTrue(busySidebar.notes.contains("MacBook Neo 正在控制"))
        await model.shutdown()
    }

    // MARK: - 2. Stale Directory Snapshot Still Promotes When Controller Leaves Before Attach (P1-05)

    func testStaleDirectoryControllerSnapshotStillAutoClaimsWhenControllerLeavesBeforeAttach() async throws {
        _ = NSApplication.shared
        let h = try makeIsolatedTestHarness(servers: [])
        scheduleDirectoryCleanup(h.stateDir)
        let model = h.model
        let accountID = try XCTUnwrap(model.trustedIdentityProvider.activeAccountID)
        let ptyID = "local-stale-snapshot"

        await h.service.fakePTYSessions.insert(makeLocalSessionInfo(ptyID: ptyID, attachments: [.init(deviceName: "iPhone", isController: true)]))
        let key = TerminalSessionKey.hosted(accountID: accountID, hostNodeID: "node-mac-01", ptySessionID: ptyID)
        try await waitForAirTTYTerminalState("stale busy row appears") {
            model.directoryRows.contains { $0.id == key && $0.hostInfo?.attachments.contains(where: \.isController) == true }
        }
        let staleRow = try XCTUnwrap(model.directoryRows.first { $0.id == key })

        // Before attach completes, iPhone leaves the host PTY (live host is now uncontrolled).
        await h.service.fakePTYSessions.insert(makeLocalSessionInfo(ptyID: ptyID, attachments: []))
        h.service.scriptPTYMetadata([.init(
            ptySessionID: ptyID, resumed: true, replayFrom: 0, replayUntil: 0, shellGeneration: 1,
            control: AirTTYPTYControlState(role: .observer, writeMode: "exclusive", controllerDeviceName: nil), accessScope: .owner
        )])
        async let opened: FakePTYHandle = nextAirTTYTestEvent(h.service.openedPTYHandles, "stale snapshot attach")
        try await model.manage(.attach, target: model.managementTarget(staleRow))
        let handle = try await opened
        let pane = try XCTUnwrap(model.directoryLocalPane(try XCTUnwrap(model.directoryRows.first { $0.id == key }?.openTab)))
        try await waitForAirTTYTerminalState("stale snapshot auto-claims once live host is uncontrolled") {
            pane.isConnected && pane.isRequestingControl
        }
        XCTAssertEqual(handle.claimControlCount, 1)
        await model.shutdown()
    }

    // MARK: - 3. Cold Restore: Foreground, Background Unnamed Controller (P1-03), Share & List-Failure Fail-Closed (P1-02)

    func testLocalColdRestoreUncontrolledControlledUnnamedBgShareAndListFailureFailClosed() async throws {
        _ = NSApplication.shared
        let mac = WorkbenchNodeItem.localMacNodeID
        let stateDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("airtty-local-cold-policy-\(UUID().uuidString)", isDirectory: true)
        scheduleDirectoryCleanup(stateDir)
        let accountID = "https://mesh.airtty.test|user-alpha"
        let freeTab = TerminalTabID(), freePaneID = TerminalPaneID()
        let busyTab = TerminalTabID(), busyPaneID = TerminalPaneID()
        let bgUnnamedTab = TerminalTabID(), bgUnnamedPaneID = TerminalPaneID()
        let shareTab = TerminalTabID(), sharePaneID = TerminalPaneID()
        let manifest = MacWorkspaceLayoutManifest(
            workbenchTabs: [
                .init(tabID: freeTab, serverID: mac, isLocal: true, splitTree: TerminalSplitTree(leaf: freePaneID),
                      leaves: [.init(sessionID: freePaneID, serverID: mac, isLocal: true, ptySessionID: "cold-free", localDirectory: "/tmp")]),
                .init(tabID: busyTab, serverID: mac, isLocal: true, splitTree: TerminalSplitTree(leaf: busyPaneID),
                      leaves: [.init(sessionID: busyPaneID, serverID: mac, isLocal: true, ptySessionID: "cold-busy", localDirectory: "/tmp")]),
                .init(tabID: bgUnnamedTab, serverID: mac, isLocal: true, splitTree: TerminalSplitTree(leaf: bgUnnamedPaneID),
                      leaves: [.init(sessionID: bgUnnamedPaneID, serverID: mac, isLocal: true, ptySessionID: "cold-bg-unnamed", localDirectory: "/tmp")]),
                .init(tabID: shareTab, serverID: mac, isLocal: true, splitTree: TerminalSplitTree(leaf: sharePaneID),
                      leaves: [.init(sessionID: sharePaneID, serverID: mac, isLocal: true, ptySessionID: "cold-share", localDirectory: "/tmp")])
            ],
            windows: [
                .workbench(selectedNodeID: mac, selectedTabID: freeTab),
                .workbench(selectedNodeID: mac, selectedTabID: busyTab),
                .workbench(selectedNodeID: mac, selectedTabID: shareTab)
            ]
        )
        try MacWorkspaceLayoutStore(directory: stateDir).save(manifest, forAccountID: accountID)

        let service = FakeConnectionService(defaultRoute: localAutoClaimRoute)
        await service.fakePTYSessions.insert(makeLocalSessionInfo(ptyID: "cold-free"))
        await service.fakePTYSessions.insert(makeLocalSessionInfo(ptyID: "cold-busy", attachments: [.init(deviceName: "iPad Pro", isController: true)]))
        await service.fakePTYSessions.insert(makeLocalSessionInfo(ptyID: "cold-bg-unnamed", attachments: [.init(deviceName: "", isController: true)]))
        await service.fakePTYSessions.insert(makeLocalSessionInfo(ptyID: "cold-share", openerKind: .share))

        service.scriptPTYMetadata([
            .init(ptySessionID: "cold-free", resumed: true, replayFrom: 0, replayUntil: 0, shellGeneration: 1,
                  control: AirTTYPTYControlState(role: .observer, writeMode: "exclusive"), accessScope: .owner),
            .init(ptySessionID: "cold-busy", resumed: true, replayFrom: 0, replayUntil: 0, shellGeneration: 1,
                  control: AirTTYPTYControlState(role: .observer, writeMode: "exclusive", controllerDeviceName: "iPad Pro"), accessScope: .owner),
            .init(ptySessionID: "cold-share", resumed: true, replayFrom: 0, replayUntil: 0, shellGeneration: 1,
                  control: AirTTYPTYControlState(role: .observer, writeMode: "exclusive"), accessScope: .owner),
            .init(ptySessionID: "cold-bg-unnamed", resumed: true, replayFrom: 0, replayUntil: 0, shellGeneration: 1,
                  control: AirTTYPTYControlState(role: .observer, writeMode: "exclusive", controllerDeviceName: nil), accessScope: .owner)
        ])

        let reader = try makeIsolatedTestHarness(servers: [], service: service, sharedStateDir: stateDir)
        await reader.model.coldRestoreTask?.value

        // P1-05: foreground & background non-share local tabs both get .ifUncontrolled; .share gets .never.
        let builtPlan = await reader.model.coldRestoreCoordinator.buildRestorePlan(knownServerIDs: [], peerNodeIDByServerID: [:])
        let leafByPTY = Dictionary(uniqueKeysWithValues: (builtPlan?.workbenchTabs.flatMap(\.leaves) ?? []).compactMap { leaf in
            leaf.ptySessionID.map { ($0, leaf) }
        })
        XCTAssertEqual(leafByPTY["cold-free"]?.initialControlClaim, .ifUncontrolled)
        XCTAssertEqual(leafByPTY["cold-busy"]?.initialControlClaim, .ifUncontrolled)
        XCTAssertEqual(leafByPTY["cold-bg-unnamed"]?.initialControlClaim, .ifUncontrolled)
        XCTAssertEqual(leafByPTY["cold-share"]?.initialControlClaim, .never)

        let freePane = try XCTUnwrap(reader.model.workbenchApp.localPTYSessions[freePaneID])
        let busyPane = try XCTUnwrap(reader.model.workbenchApp.localPTYSessions[busyPaneID])
        let bgPane = try XCTUnwrap(reader.model.workbenchApp.localPTYSessions[bgUnnamedPaneID])
        let sharePane = try XCTUnwrap(reader.model.workbenchApp.localPTYSessions[sharePaneID])

        try await waitForAirTTYTerminalState("cold-free submits claim") { freePane.isConnected && freePane.isRequestingControl }
        try await waitForAirTTYTerminalState("cold-busy and cold-share settle as observer") {
            busyPane.isConnected && busyPane.isObserverReadOnly && !busyPane.isAwaitingInitialControlClaim
                && sharePane.isConnected && sharePane.isObserverReadOnly && !sharePane.isAwaitingInitialControlClaim
        }

        let handleByPTY = Dictionary(uniqueKeysWithValues: service.ptyHandles.values.compactMap { h in h.ptySessionID.map { ($0, h) } })
        XCTAssertEqual(handleByPTY["cold-free"]?.claimControlCount, 1)
        XCTAssertEqual(handleByPTY["cold-busy"]?.claimControlCount, 0)
        XCTAssertEqual(handleByPTY["cold-share"]?.claimControlCount, 0, "Share session with .owner scope must NEVER auto-claim")

        // P1-03: Selecting background tab controlled by an unnamed controller (empty deviceName) sends 0 claims!
        bgPane.attachIfDeferred()
        try await waitForAirTTYTerminalState("bg unnamed controller stays observer") {
            bgPane.isConnected && bgPane.isObserverReadOnly && !bgPane.isAwaitingInitialControlClaim
                && service.ptyHandles.values.contains { $0.ptySessionID == "cold-bg-unnamed" }
        }
        await bgPane.core?.waitUntilParserIdle()
        XCTAssertEqual(try XCTUnwrap(service.ptyHandles.values.first { $0.ptySessionID == "cold-bg-unnamed" }).claimControlCount, 0)
        // P1-02: When ptySessions.list fails during cold restore, coordinator MUST fail closed (.never).
        let failListService = ControlledListConnectionService(inner: FakeConnectionService(defaultRoute: localAutoClaimRoute))
        await failListService.listController.setAlwaysFail(true)
        let failPlan = await MacTerminalColdRestoreCoordinator(
            identityProvider: reader.model.trustedIdentityProvider,
            layoutStore: MacWorkspaceLayoutStore(directory: stateDir),
            connectionService: failListService
        ).buildRestorePlan(knownServerIDs: [], peerNodeIDByServerID: [:])
        let failLeaves = failPlan?.workbenchTabs.flatMap(\.leaves) ?? []
        XCTAssertEqual(failLeaves.count, 4)
        for leaf in failLeaves { XCTAssertEqual(leaf.initialControlClaim, .never, "Unavailable host list must fail closed to .never") }
        await reader.model.shutdown()
    }

    // MARK: - 4. View History -> Attach Arms One-Shot .ifUncontrolled

    func testLocalViewHistoryThenAttachArmsAutoClaimForUncontrolledPTY() async throws {
        _ = NSApplication.shared
        let service = FakeConnectionService(defaultRoute: localAutoClaimRoute)
        let h = try makeIsolatedTestHarness(servers: [], service: service)
        scheduleDirectoryCleanup(h.stateDir)
        let model = h.model
        let accountID = try XCTUnwrap(model.trustedIdentityProvider.activeAccountID)
        let ptyID = "local-history-then-attach"

        let initialPane = model.makeLocalPane(.init(
            nodeID: WorkbenchNodeItem.localMacNodeID, directory: "/tmp", preset: .loginShell, customCommand: ""
        ))
        h.service.scriptPTYMetadata([
            .init(ptySessionID: ptyID, resumed: true, replayFrom: 0, replayUntil: 0, shellGeneration: 1,
                  control: AirTTYPTYControlState(role: .observer, writeMode: "exclusive", controllerDeviceName: "iPhone"),
                  accessScope: .owner)
        ])
        initialPane.attachExisting(ptySessionID: ptyID)
        let initHandle = try await nextAirTTYTestEvent(h.service.openedPTYHandles, "initial local history pane")
        initHandle.emitOutput("archived local output\r\n")
        try await waitForAirTTYTerminalState("initial local output parsed") {
            initialPane.core?.metrics.totalParsedBytes ?? 0 > 0
        }
        await initialPane.saveCheckpoint()
        await initialPane.detach()
        try await h.service.fakePTYSessions.terminate(ptySessionID: ptyID)

        model.sessionCatalog.hosts["node-mac-01"] = .unreachable(.owner)
        await model.readSessionArchives()
        let key = TerminalSessionKey.hosted(accountID: accountID, hostNodeID: "node-mac-01", ptySessionID: ptyID)
        let offlineRow = try XCTUnwrap(model.directoryRows.first { $0.id == key })
        XCTAssertTrue(offlineRow.actions.contains(.viewHistory))

        let opensBeforeView = h.service.openedPTYRequests.count
        try await model.manage(.viewHistory, target: model.managementTarget(offlineRow))
        let viewRef = try XCTUnwrap(model.directoryRows.first { $0.id == key }?.openTab)
        let viewPane = try XCTUnwrap(model.directoryLocalPane(viewRef))
        XCTAssertTrue(viewPane.isAwaitingDeferredAttach)
        XCTAssertFalse(viewPane.isAwaitingInitialControlClaim)
        XCTAssertEqual(h.service.openedPTYRequests.count, opensBeforeView)

        await h.service.fakePTYSessions.insert(makeLocalSessionInfo(ptyID: ptyID, name: "Recovered"))
        h.service.scriptPTYMetadata([
            .init(ptySessionID: ptyID, resumed: true, replayFrom: nil, replayUntil: nil, shellGeneration: 1,
                  control: AirTTYPTYControlState(role: .observer, writeMode: "exclusive"), accessScope: .owner)
        ])
        _ = await model.refreshSessions(on: "node-mac-01")
        try await waitForAirTTYTerminalState("recovered live row appears") {
            model.directoryRows.contains { $0.id == key && $0.actions.contains(.attach) && $0.hostInfo?.attachments.isEmpty == true }
        }
        let liveRow = try XCTUnwrap(model.directoryRows.first { $0.id == key })
        let existingCore = try XCTUnwrap(viewPane.core)

        async let attached: FakePTYHandle = nextAirTTYTestEvent(h.service.openedPTYHandles, "deferred history attach")
        try await model.manage(.attach, target: model.managementTarget(liveRow))
        let attachedHandle = try await attached
        XCTAssertTrue(viewPane.core === existingCore)
        try await waitForAirTTYTerminalState("deferred history pane auto-claims once when uncontrolled") {
            viewPane.isConnected && viewPane.isRequestingControl
        }
        XCTAssertEqual(attachedHandle.claimControlCount, 1)
        await model.shutdown()
    }

    // MARK: - 5. Zero-Flash During Suspended Authoritative List Check & List Failure Fail-Closed (P2-01)

    func testAuthoritativeListCheckSuppressesObserverUIDuringSuspensionAndFailsClosedOnListError() async throws {
        _ = NSApplication.shared
        let inner = FakeConnectionService(defaultRoute: localAutoClaimRoute)
        let gated = ControlledListConnectionService(inner: inner)
        let h = try makeIsolatedTestHarness(servers: [], service: inner)
        scheduleDirectoryCleanup(h.stateDir)
        let model = h.model
        let ptyID = "local-suspended-list-check"
        await inner.fakePTYSessions.insert(makeLocalSessionInfo(ptyID: ptyID))
        inner.scriptPTYMetadata([
            .init(ptySessionID: ptyID, resumed: true, replayFrom: 0, replayUntil: 0, shellGeneration: 1,
                  control: AirTTYPTYControlState(role: .observer, writeMode: "exclusive"), accessScope: .owner)
        ])

        // Arm suspension for the controller's authoritative list check, then attach with .ifUncontrolled.
        await gated.listController.suspendNextList()
        let pane = LocalPTYSession(
            id: TerminalPaneID(),
            request: .init(nodeID: WorkbenchNodeItem.localMacNodeID, directory: "/tmp", preset: .loginShell, customCommand: ""),
            isDemo: false, isDark: true, defaults: model.defaults, appearanceStore: model.terminalAppearanceStore,
            connectionService: gated, localPTYLauncher: nil, checkpoints: model.terminalCheckpointStore
        )
        let tabID = TerminalTabID()
        model.registerLocalPTYSession(pane, as: tabID)
        pane.attachExisting(ptySessionID: ptyID, initialControlClaim: .ifUncontrolled)
        await gated.listController.waitUntilSuspended()
        try await waitForAirTTYTerminalState("initial observer delivered while authoritative list is pending") {
            pane.isConnected && pane.isObserverReadOnly
        }

        // P2-01 Window A: BEFORE claim submission (during suspended async list check), ALL 3 UI projections suppress observer state!
        let handle = try XCTUnwrap(inner.ptyHandles[inner.openedPTYRequests[0].sessionID])
        let ref = TerminalOpenTabRef(tabID: tabID, paneID: pane.id)
        XCTAssertEqual(handle.claimControlCount, 0)
        XCTAssertFalse(pane.isRequestingControl)
        XCTAssertTrue(pane.isAwaitingInitialControlClaim)
        XCTAssertNil(WorkbenchLocalTerminalPane.resolvePrimaryBanner(for: pane))
        XCTAssertEqual(pane.statusText, "本地后台运行中")
        XCTAssertNil(model.directoryDisplayRole(ref))

        // P2-01 Window B: Authoritative list fails -> fail closed: 0 claims, awaiting clears, observer UI recovers, no error!
        await gated.listController.resumeSuspended(withError: AirTTYConnError(code: .daemonUnavailable, message: "simulated list failure"))
        try await waitForAirTTYTerminalState("list failure settles cleanly into observer without error") {
            !pane.isAwaitingInitialControlClaim && pane.isObserverReadOnly
        }
        await pane.core?.waitUntilParserIdle()
        XCTAssertEqual(handle.claimControlCount, 0)
        XCTAssertNil(pane.lastControlClaimError)
        XCTAssertNotNil(WorkbenchLocalTerminalPane.resolvePrimaryBanner(for: pane))
        XCTAssertEqual(pane.statusText, "正在旁观 · 只读")
        XCTAssertEqual(model.directoryDisplayRole(ref), .observer)
        await pane.detach()
        await model.shutdown()
    }
}

private actor ControlledListPTYSessionService: PTYSessionService {
    let inner: any PTYSessionService
    private var alwaysFail = false
    private var suspendNext = false
    private var pendingResume: CheckedContinuation<Result<[AirTTYPTYSessionInfo], any Error>, Never>?
    private var suspendedWaiters: [CheckedContinuation<Void, Never>] = []

    init(inner: any PTYSessionService) { self.inner = inner }
    func setAlwaysFail(_ flag: Bool) { alwaysFail = flag }
    func suspendNextList() { suspendNext = true }
    func waitUntilSuspended() async {
        if pendingResume != nil { return }
        await withCheckedContinuation { suspendedWaiters.append($0) }
    }
    func resumeSuspended(withError error: any Error) {
        let cont = pendingResume; pendingResume = nil
        cont?.resume(returning: .failure(error))
    }
    func list(peerNodeID: String?) async throws -> [AirTTYPTYSessionInfo] {
        if alwaysFail { throw AirTTYConnError(code: .daemonUnavailable, message: "simulated list failure") }
        if suspendNext {
            suspendNext = false
            return try await withCheckedContinuation { (cont: CheckedContinuation<Result<[AirTTYPTYSessionInfo], any Error>, Never>) in
                pendingResume = cont
                let waiters = suspendedWaiters; suspendedWaiters.removeAll()
                waiters.forEach { $0.resume() }
            }.get()
        }
        return try await inner.list(peerNodeID: peerNodeID)
    }
    func rename(ptySessionID: String, name: String, peerNodeID: String?) async throws -> AirTTYPTYSessionInfo {
        try await inner.rename(ptySessionID: ptySessionID, name: name, peerNodeID: peerNodeID)
    }
    func terminate(ptySessionID: String, peerNodeID: String?) async throws {
        try await inner.terminate(ptySessionID: ptySessionID, peerNodeID: peerNodeID)
    }
}

private final class ControlledListConnectionService: ConnectionService, @unchecked Sendable {
    let inner: FakeConnectionService
    let listController: ControlledListPTYSessionService
    var ptySessions: any PTYSessionService { listController }
    init(inner: FakeConnectionService) { self.inner = inner; self.listController = ControlledListPTYSessionService(inner: inner.ptySessions) }
    var events: ConnectionEventStore { inner.events }
    var trust: any TrustService { inner.trust }
    var preferences: any ConnectionPreferencesService { inner.preferences }
    var maintenance: any ConnectionMaintenanceService { inner.maintenance }
    func plan(_ target: AirTTYConnectionTarget) async throws -> AirTTYRoutePlan { try await inner.plan(target) }
    func openPTY(_ t: AirTTYConnectionTarget, size: TerminalSize, term: String, name: String?, labels: [String: String], resume: AirTTYPTYResume?, interactive: Bool, credentialSource: (any AirTTYCredentialSource)?, requestContext: AirTTYConnectionRequestContext) async throws -> any PTYHandle {
        try await inner.openPTY(t, size: size, term: term, name: name, labels: labels, resume: resume, interactive: interactive, credentialSource: credentialSource, requestContext: requestContext)
    }
    func openExec(_ t: AirTTYConnectionTarget, command: String, timeoutSeconds: Int, interactive: Bool, credentialSource: (any AirTTYCredentialSource)?, requestContext: AirTTYConnectionRequestContext) async throws -> any ExecHandle {
        try await inner.openExec(t, command: command, timeoutSeconds: timeoutSeconds, interactive: interactive, credentialSource: credentialSource, requestContext: requestContext)
    }
    func openSFTP(_ t: AirTTYConnectionTarget, interactive: Bool, credentialSource: (any AirTTYCredentialSource)?, requestContext: AirTTYConnectionRequestContext) async throws -> any SFTPHandle {
        try await inner.openSFTP(t, interactive: interactive, credentialSource: credentialSource, requestContext: requestContext)
    }
    func openMonitor(_ t: AirTTYConnectionTarget, options: AirTTYMonitorOptions, interactive: Bool, credentialSource: (any AirTTYCredentialSource)?, requestContext: AirTTYConnectionRequestContext) async throws -> any MonitorHandle {
        try await inner.openMonitor(t, options: options, interactive: interactive, credentialSource: credentialSource, requestContext: requestContext)
    }
    func syncForwards(serverID: String, target: AirTTYConnectionTarget?, rules: [ForwardSpec], interactive: Bool, credentialSource: (any AirTTYCredentialSource)?, mayAuthenticate: Bool, requestContext: AirTTYConnectionRequestContext) async throws -> [AirTTYForwardStatus] {
        try await inner.syncForwards(serverID: serverID, target: target, rules: rules, interactive: interactive, credentialSource: credentialSource, mayAuthenticate: mayAuthenticate, requestContext: requestContext)
    }
    func forwardStatuses(serverID: String?) async throws -> [AirTTYForwardStatus] { try await inner.forwardStatuses(serverID: serverID) }
    func respond(promptID: String, _ answer: AirTTYPromptAnswer) async throws { try await inner.respond(promptID: promptID, answer) }
    func reconnectNow(sessionID: String) async throws { try await inner.reconnectNow(sessionID: sessionID) }
    @discardableResult func evictIdle(serverID: String) async throws -> Int { try await inner.evictIdle(serverID: serverID) }
    func notifyEnvironment(_ event: AirTTYEnvironmentEvent) async { await inner.notifyEnvironment(event) }
}
#endif
