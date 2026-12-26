import AppKit
import Foundation
import os
@testable import SSHMonCore
import SSHMonTestSupport
@testable import SwiftTerm
import SwiftUI
import XCTest
@testable import SSHMonApp

extension MacTerminalFlickerStructuralTests {
    // MARK: - F3: Stage Identity Across Local/Remote, Single/Split/Nested Split & Zero Hidden-Tab Fan-Out

    func testUnifiedStagePreservesSurvivingContainersAcrossSplitsAndNeverResizesHiddenTabs() async throws {
        _ = NSApplication.shared
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("stage-identity-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock {
            if FileManager.default.fileExists(atPath: tempDir.path) {
                try FileManager.default.removeItem(at: tempDir)
            }
        }

        let route = AirTTYRoute(kind: .direct, engine: .sshcore, rttMs: 5, observedAt: .now)
        let serviceA = FakeConnectionService(defaultRoute: route)
        serviceA.scriptPTYMetadata([.init(
            ptySessionID: "pty-tab-a", resumed: false, shellGeneration: 1,
            control: AirTTYPTYControlState(role: .controller, writeMode: "exclusive", controllerDeviceName: "This Mac"),
            accessScope: .owner, detachOffset: 0, exitCode: 0
        )])
        let serviceB = FakeConnectionService(defaultRoute: route)
        serviceB.scriptPTYMetadata([.init(
            ptySessionID: "pty-tab-b", resumed: false, shellGeneration: 1,
            control: AirTTYPTYControlState(role: .controller, writeMode: "exclusive", controllerDeviceName: "This Mac"),
            accessScope: .owner, detachOffset: 0, exitCode: 0
        )])

        let appearance = makeTestAppearanceStore()
        let server = ServerDefinition(name: "stage-host", host: "127.0.0.1")
        let hostState = HostState(server: server, defaults: .init())
        let localA = LocalPTYSession(
            request: WorkbenchLaunchRequest(nodeID: WorkbenchNodeItem.localMacNodeID, directory: "~", preset: .loginShell, customCommand: ""),
            isDemo: true, isDark: true, defaults: .init(), appearanceStore: appearance,
            connectionService: nil, localPTYLauncher: nil, checkpoints: TerminalCheckpointStore(directory: tempDir)
        )
        let localTab = TerminalSplitContainer(
            id: TerminalTabID(), root: localA, make: { _, _ in nil }, install: { _ in }, launch: { _, _ in },
            confirmation: MacTerminalCloseConfirmation(), closeTab: { _, _ in }, changed: {}
        )
        let remoteA = SSHTerminalSession(server: server, isDemo: false, connectionService: serviceA, appearanceStore: appearance)
        let remoteB = SSHTerminalSession(server: server, isDemo: false, connectionService: serviceB, appearanceStore: appearance)
        defer { remoteA.stop(); remoteB.stop() }

        let ptyA = try await openAirTTYTestTerminal(remoteA, using: serviceA, route: route)
        let ptyB = try await openAirTTYTestTerminal(remoteB, using: serviceB, route: route)

        let resizesA = OSAllocatedUnfairLock(initialState: [TerminalSize]())
        let (resizeStreamA, resizeContA) = AsyncStream<TerminalSize>.makeStream()
        defer { resizeContA.finish() }
        ptyA.setResizeAction { sz in
            resizesA.withLock { $0.append(sz) }
            resizeContA.yield(sz)
        }
        let resizesB = OSAllocatedUnfairLock(initialState: [TerminalSize]())
        let (resizeStreamB, resizeContB) = AsyncStream<TerminalSize>.makeStream()
        defer { resizeContB.finish() }
        ptyB.setResizeAction { sz in
            resizesB.withLock { $0.append(sz) }
            resizeContB.yield(sz)
        }

        func remoteConfig(for active: SSHTerminalSession) -> WorkbenchTerminalStageHost.Configuration {
            .remote(.init(
                session: active, hostState: hostState, tabs: [remoteA, remoteB], availableServers: [server],
                toggleSFTP: {}, selectTab: { _ in }, closeTab: { _ in }, addSameServerTab: {},
                openTabInCurrentDirectory: { _ in }, openServerTab: { _ in },
                stepSession: { _ in }, selectSessionIndex: { _ in }, connect: {}
            ))
        }

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 720, height: 420),
            styleMask: [.titled, .resizable], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }

        let hosting = NSHostingView(
            rootView: WorkbenchTerminalStageHost(configuration: .local(tab: localTab, restart: { _ in }))
        )
        hosting.frame = NSRect(x: 0, y: 0, width: 720, height: 420)
        window.contentView = hosting
        hosting.layoutSubtreeIfNeeded()

        let containerLocal = try XCTUnwrap(findFirst(TerminalContainer.self, in: hosting))
        XCTAssertTrue(localA.terminal.superview === containerLocal)

        // 1. Local -> Remote A reuses exact same TerminalContainer; settle A's initial mount config + transport commit.
        hosting.rootView = WorkbenchTerminalStageHost(configuration: remoteConfig(for: remoteA))
        hosting.layoutSubtreeIfNeeded()
        XCTAssertTrue(remoteA.terminal.superview === containerLocal)
        XCTAssertNil(localA.terminal.superview)
        let mountedSizeA = remoteA.localViewportCapacity
        try await nextAirTTYTestEvent(resizeStreamA, "tabA mount resize committed before switching to tabB") {
            $0 == mountedSizeA
        }
        await remoteA.core?.waitUntilParserIdle()
        XCTAssertEqual(resizesA.withLock { $0.last }, mountedSizeA)

        // 2. Remote A -> Remote B unmounts A (real tab in `tabs`), reuses exact same container, and settles B's mount.
        hosting.rootView = WorkbenchTerminalStageHost(configuration: remoteConfig(for: remoteB))
        hosting.layoutSubtreeIfNeeded()
        XCTAssertTrue(remoteB.terminal.superview === containerLocal)
        XCTAssertNil(remoteA.terminal.superview, "Hidden background tab A must be unmounted")
        let mountedSizeB = remoteB.localViewportCapacity
        try await nextAirTTYTestEvent(resizeStreamB, "tabB mount resize committed before window resize") {
            $0 == mountedSizeB
        }
        await remoteB.core?.waitUntilParserIdle()
        XCTAssertEqual(resizesB.withLock { $0.last }, mountedSizeB)

        // Drain any mount resize events from B's stream and record clean baseline AFTER both mounts settled!
        let baselineCountA = resizesA.withLock { $0.count }
        let hiddenFrameA = remoteA.terminal.frame
        let hiddenLayoutRevA = remoteA.terminal.layoutRevision
        let hiddenSurfaceLayoutRevA = remoteA.surfaceView.presentationState.layout.layoutRevision

        // Resize visible stage window -> wait for B to receive the EXACT new target size!
        window.setContentSize(NSSize(width: 960, height: 540))
        hosting.frame = NSRect(x: 0, y: 0, width: 960, height: 540)
        hosting.layoutSubtreeIfNeeded()
        let resizedSizeB = remoteB.localViewportCapacity
        XCTAssertNotEqual(resizedSizeB, mountedSizeB)
        try await nextAirTTYTestEvent(resizeStreamB, "visible tab B received post-resize size") {
            $0 == resizedSizeB
        }
        await remoteB.core?.waitUntilParserIdle()
        await remoteA.core?.waitUntilParserIdle()
        XCTAssertEqual(resizesB.withLock { $0.last }, resizedSizeB)

        XCTAssertNil(remoteA.terminal.superview, "Hidden tab A must remain unmounted after window resize")
        XCTAssertEqual(resizesA.withLock { $0.count }, baselineCountA, "Hidden tab A must receive ZERO transport resizes")
        XCTAssertEqual(remoteA.terminal.frame, hiddenFrameA)
        XCTAssertEqual(remoteA.terminal.layoutRevision, hiddenLayoutRevA)
        XCTAssertEqual(remoteA.surfaceView.presentationState.layout.layoutRevision, hiddenSurfaceLayoutRevA)

        // 3. Single -> Split -> Nested Split -> Close First Pane -> Close Last Pane preserves EVERY surviving container!
        let demoA = SSHTerminalSession(server: server, isDemo: true, appearanceStore: appearance)
        defer { demoA.stop() }
        demoA.showPreview()
        hosting.rootView = WorkbenchTerminalStageHost(configuration: remoteConfig(for: demoA))
        hosting.layoutSubtreeIfNeeded()
        let containerDemoA = try XCTUnwrap(demoA.terminal.superview as? TerminalContainer)

        let demoB = try XCTUnwrap(demoA.splitContainer.split(axis: .horizontal))
        hosting.rootView = WorkbenchTerminalStageHost(configuration: remoteConfig(for: demoA))
        hosting.layoutSubtreeIfNeeded()
        XCTAssertTrue(demoA.terminal.superview === containerDemoA, "Single -> Split keeps surviving pane A's container")
        let containerDemoB = try XCTUnwrap(demoB.terminal.superview as? TerminalContainer)
        XCTAssertFalse(containerDemoA === containerDemoB)

        let demoC = try XCTUnwrap(demoA.splitContainer.split(axis: .vertical))
        hosting.rootView = WorkbenchTerminalStageHost(configuration: remoteConfig(for: demoA))
        hosting.layoutSubtreeIfNeeded()
        XCTAssertTrue(demoA.terminal.superview === containerDemoA, "Nested split keeps pane A's exact container")
        XCTAssertTrue(demoB.terminal.superview === containerDemoB, "Nested split keeps pane B's exact container")
        let containerDemoC = try XCTUnwrap(demoC.terminal.superview as? TerminalContainer)

        // Close first pane (demoA) -> surviving demoB & demoC keep their exact containers without reparenting!
        demoA.splitContainer.requestClosePane(demoA.id)
        hosting.rootView = WorkbenchTerminalStageHost(configuration: remoteConfig(for: demoA))
        hosting.layoutSubtreeIfNeeded()
        XCTAssertTrue(demoB.terminal.superview === containerDemoB, "Closing first pane keeps B's exact container")
        XCTAssertTrue(demoC.terminal.superview === containerDemoC, "Closing first pane keeps C's exact container")

        // Close demoC -> back to single pane demoB, still keeping demoB's exact container!
        demoA.splitContainer.requestClosePane(demoC.id)
        hosting.rootView = WorkbenchTerminalStageHost(configuration: remoteConfig(for: demoA))
        hosting.layoutSubtreeIfNeeded()
        XCTAssertTrue(demoB.terminal.superview === containerDemoB, "Split -> Single keeps surviving B's exact container")
    }

    // MARK: - F3: Unstarted Split Pane Separates Logical Focus From Keyboard Responder Until Started

    func testUnstartedSplitPaneSeparatesLogicalFocusFromResponderUntilStarted() throws {
        _ = NSApplication.shared
        let appearance = makeTestAppearanceStore()
        let server = ServerDefinition(name: "unstarted-split", host: "127.0.0.1")
        let primary = SSHTerminalSession(server: server, isDemo: true, appearanceStore: appearance)
        defer { primary.stop() }
        // Split while unstarted so companion starts unstarted, then start ONLY primary.
        let companion = try XCTUnwrap(primary.splitContainer.split(axis: .horizontal))
        primary.showPreview()
        XCTAssertTrue(primary.hasStarted)
        XCTAssertFalse(companion.hasStarted)

        let stageView = TerminalStageView(
            session: primary, hostState: HostState(server: server, defaults: .init()), connect: {}
        )
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 800, height: 420),
            styleMask: [.titled, .resizable], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }

        let hosting = NSHostingView(rootView: stageView)
        hosting.frame = NSRect(x: 0, y: 0, width: 800, height: 420)
        window.contentView = hosting
        hosting.layoutSubtreeIfNeeded()

        // 1. Default NSWindow (`initialFirstResponder == nil`) + pre-visible focus cancellation:
        //    request pending focus on primary, switch logical focus to unstarted companion BEFORE window
        //    appears, then orderFront + key transition must preserve companion focus and keep primary unfocused.
        primary.terminal.requestFocusWhenAttached()
        XCTAssertTrue(primary.terminal.pendingFocusOnAttach)
        primary.splitContainer.focus(companion.id, makeFirstResponder: true)
        XCTAssertEqual(primary.splitContainer.focusedSessionID, companion.id)
        XCTAssertFalse(primary.terminal.pendingFocusOnAttach)

        window.orderFront(nil)
        primary.terminal.handleWindowKeyStateChanged(isKey: true)
        XCTAssertEqual(primary.splitContainer.focusedSessionID, companion.id)
        XCTAssertFalse(primary.terminal.ownsInputResponder, "Default orderFront + cancelled pending focus must NOT focus primary or its surface")
        XCTAssertFalse(companion.terminal.ownsInputResponder, "Hidden unstarted canvas or its surface must NOT become responder")

        // 2. Verify empty corner inside companion's half (x=780, y=20) is covered by the full-area unstarted overlay.
        let emptyCornerHit = hosting.hitTest(NSPoint(x: 780, y: 20))
        XCTAssertNotNil(emptyCornerHit)
        XCTAssertFalse(emptyCornerHit === companion.terminal || emptyCornerHit?.isDescendant(of: companion.terminal) == true)

        // 3. Started primary accepts first responder (including child NSTextField field editor); switching to
        //    unstarted companion resigns both terminal & descendant field editor and blocks unstarted responder.
        primary.splitContainer.focus(primary.id, makeFirstResponder: true)
        XCTAssertTrue(window.firstResponder === primary.terminal)
        let findField = NSTextField(frame: NSRect(x: 8, y: 8, width: 120, height: 22))
        primary.terminal.addSubview(findField)
        defer { findField.removeFromSuperview() }
        _ = window.makeFirstResponder(findField)
        XCTAssertTrue(primary.terminal.ownsInputResponder)

        primary.splitContainer.focusNextPane()
        XCTAssertEqual(primary.splitContainer.focusedSessionID, companion.id)
        XCTAssertFalse(primary.terminal.ownsInputResponder, "Old started pane & child field editor must resign on pane switch")
        XCTAssertFalse(window.firstResponder === companion.terminal, "Hidden unstarted canvas must NOT take responder focus")
        XCTAssertFalse(companion.terminal.acceptsFirstResponder)
        XCTAssertFalse(companion.terminal.becomeFirstResponder())
        XCTAssertFalse(companion.surfaceView.acceptsFirstResponder)
        XCTAssertFalse(companion.surfaceView.becomeFirstResponder())
        _ = window.makeFirstResponder(companion.terminal)
        _ = window.makeFirstResponder(companion.surfaceView)
        XCTAssertFalse(companion.terminal.ownsInputResponder, "Direct makeFirstResponder on shell or hosted surface must NOT focus unstarted canvas")

        // 3B. Direct `tabState.status` and `canvasState.setHasStarted` transitions preserve single-owner responder isolation.
        companion.tabState.status = .connected
        XCTAssertTrue(companion.isCanvasInteractive && companion.terminal.acceptsFirstResponder)
        _ = window.makeFirstResponder(companion.terminal)
        XCTAssertTrue(companion.terminal.ownsInputResponder)
        companion.tabState.status = .ended
        XCTAssertFalse(companion.isCanvasInteractive || companion.terminal.ownsInputResponder)
        companion.tabState.status = .idle
        companion.canvasState.setHasStarted(true)
        _ = window.makeFirstResponder(companion.terminal)
        XCTAssertTrue(companion.terminal.ownsInputResponder)
        companion.canvasState.setHasStarted(false)
        XCTAssertFalse(companion.isCanvasInteractive || companion.terminal.ownsInputResponder)

        // 4. Production `stageView.connectPane(companion)` starts companion and automatically hands off responder focus!
        stageView.connectPane(companion)
        hosting.layoutSubtreeIfNeeded()
        XCTAssertTrue(companion.hasStarted)
        XCTAssertTrue(companion.terminal.isCanvasInteractive)
        XCTAssertTrue(companion.terminal.acceptsFirstResponder)
        XCTAssertTrue(window.firstResponder === companion.terminal)
    }

    // MARK: - F4: Cross-Scale Deferred Initial Mount + Frame-Before-addSubview + Multi-Window Ownership

    func testTerminalContainerDefersZeroBoundsInitSetsFinalFrameBeforeAddSubviewAndRespectsKeyWindowOwnership() async throws {
        _ = NSApplication.shared

        final class ScaledTestWindow: NSWindow {
            var forcedBackingScale: CGFloat = 1.0
            override var backingScaleFactor: CGFloat { forcedBackingScale }
        }

        let driverA = RecordingMacTerminalSessionDriver(writable: true)
        let shellA = SSHShellView(frame: NSRect(x: 0, y: 0, width: 200, height: 120))
        shellA.bind(driver: driverA, surfaceHost: StubMacTerminalSurfaceHost(frame: shellA.bounds))
        let staleGridSize = TerminalSize(cols: shellA.currentLayout.columns, rows: shellA.currentLayout.rows)
        try await waitForAirTTYTerminalState("initial bind config settled") {
            !driverA.appliedConfigurations.isEmpty
        }
        let baselineConfigCount = driverA.appliedConfigurations.count
        let baselineEngineRev = shellA.engineConfigRevision

        var shellAFramesAtAttach: [CGRect] = []
        shellA.windowAttachmentChanged = { attached in
            if attached { shellAFramesAtAttach.append(shellA.frame) }
        }

        // 1. Zero-bounds init + TWO distinct offscreen resizes + offscreen layout MUST emit ZERO commits!
        let containerA = TerminalContainer(terminal: shellA)
        XCTAssertNil(shellA.superview, "init at zero bounds must defer addSubview until valid bounds arrive")
        XCTAssertTrue(shellAFramesAtAttach.isEmpty)
        XCTAssertEqual(shellA.engineConfigRevision, baselineEngineRev)

        let expectedInsetFrame = NSRect(x: 12, y: 4, width: 736, height: 412)
        containerA.frame = NSRect(x: 0, y: 0, width: 600, height: 340)
        containerA.frame = NSRect(x: 0, y: 0, width: 760, height: 420)
        containerA.needsLayout = true
        containerA.layoutSubtreeIfNeeded()
        XCTAssertEqual(shellA.frame, expectedInsetFrame, "Repeated offscreen geometry prep keeps shell sized to latest inset frame")
        XCTAssertEqual(
            shellA.engineConfigRevision,
            baselineEngineRev,
            "Offscreen resizes and offscreen layout before window attach must NOT commit with wrong main-screen backing scale"
        )
        XCTAssertEqual(driverA.appliedConfigurations.count, baselineConfigCount)

        // Attach to a 1x window (distinct from Retina 2x main screen) -> releases offscreen hold and commits ONCE at scale == 1.0!
        let windowA = ScaledTestWindow(
            contentRect: NSRect(x: 0, y: 0, width: 760, height: 420),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        windowA.isReleasedWhenClosed = false
        windowA.forcedBackingScale = 1.0
        defer { windowA.close() }

        windowA.contentView = containerA
        containerA.layoutSubtreeIfNeeded()

        let finalGridSize = TerminalSize(cols: shellA.currentLayout.columns, rows: shellA.currentLayout.rows)
        XCTAssertNotEqual(finalGridSize, staleGridSize)
        XCTAssertEqual(shellA.currentLayout.scale, 1.0, accuracy: 1e-4)
        XCTAssertFalse(shellA.geometrySuspended, "Attaching to target window must release offscreen geometry hold")
        XCTAssertTrue(shellA.superview === containerA)
        XCTAssertEqual(shellAFramesAtAttach, [expectedInsetFrame], "First mount must attach ONCE at exact final inset frame")
        XCTAssertEqual(shellA.engineConfigRevision, baselineEngineRev &+ 1, "Exactly ONE commit across offscreen prep + window attach")
        try await waitForAirTTYTerminalState("first mount committed final 1x target configuration") {
            driverA.appliedConfigurations.count > baselineConfigCount
        }
        let mountConfigs = Array(driverA.appliedConfigurations.dropFirst(baselineConfigCount))
        XCTAssertEqual(mountConfigs.count, 1, "Cross-scale first mount must emit exactly ONE config commit")
        XCTAssertTrue(
            mountConfigs.allSatisfy {
                abs($0.layout.scale - 1.0) < 1e-4
                    && $0.layout.columns == finalGridSize.cols
                    && $0.layout.rows == finalGridSize.rows
            },
            "First mount configuration sequence must use target 1x window scale and final grid"
        )

        // 1B. Window close (`unbindSurface()`) + un-held offscreen `rebindSurfaceIfNeeded()` + reopen
        //     must emit ZERO commits offscreen (even with `!geometrySuspended`) and EXACTLY ONE 1x commit on attach.
        let reopenBaselineRev = shellA.engineConfigRevision
        let reopenBaselineConfigs = driverA.appliedConfigurations.count
        shellA.unbindSurface()
        shellA.removeFromSuperview()
        XCTAssertNil(shellA.window)
        XCTAssertFalse(shellA.geometrySuspended)
        shellA.rebindSurfaceIfNeeded()
        XCTAssertTrue(shellA.surfaceHost?.isSurfaceBound == true)
        XCTAssertEqual(shellA.engineConfigRevision, reopenBaselineRev, "Offscreen rebind without hold must NOT commit before window attach")
        containerA.install(terminal: shellA)
        containerA.layoutSubtreeIfNeeded()
        XCTAssertEqual(shellA.engineConfigRevision, reopenBaselineRev &+ 1, "Reattach after offscreen rebind must commit ONCE")
        try await waitForAirTTYTerminalState("reattach after offscreen rebind committed once") {
            driverA.appliedConfigurations.count > reopenBaselineConfigs
        }
        XCTAssertEqual(driverA.appliedConfigurations.count - reopenBaselineConfigs, 1)
        XCTAssertEqual(driverA.appliedConfigurations.last?.layout.scale ?? 0, 1.0, accuracy: 1e-4)

        // 2. install / layout reclaim / mouseDown reclaim all set final frame BEFORE addSubview.
        let shellB = SSHShellView(frame: NSRect(x: 0, y: 0, width: 200, height: 120))
        var shellBFramesAtAttach: [CGRect] = []
        shellB.windowAttachmentChanged = { attached in
            if attached { shellBFramesAtAttach.append(shellB.frame) }
        }

        containerA.install(terminal: shellB)
        XCTAssertEqual(shellBFramesAtAttach, [expectedInsetFrame], "install() must set final frame BEFORE addSubview")

        shellB.removeFromSuperview()
        shellB.frame = NSRect(x: 0, y: 0, width: 240, height: 140)
        shellBFramesAtAttach.removeAll()
        containerA.needsLayout = true
        containerA.layoutSubtreeIfNeeded()
        XCTAssertEqual(shellBFramesAtAttach, [expectedInsetFrame], "layout() reclaim must set final frame BEFORE addSubview")

        shellB.removeFromSuperview()
        shellB.frame = NSRect(x: 0, y: 0, width: 240, height: 140)
        shellBFramesAtAttach.removeAll()
        if let click = NSEvent.mouseEvent(
            with: .leftMouseDown, location: NSPoint(x: 50, y: 50), modifierFlags: [],
            timestamp: 0, windowNumber: windowA.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1
        ) {
            containerA.mouseDown(with: click)
        }
        XCTAssertEqual(shellBFramesAtAttach, [expectedInsetFrame], "mouseDown() reclaim must set final frame BEFORE addSubview")

        // 3. Multi-window contention: non-key visible window B MUST NOT steal from visible key window A!
        final class ControlledKeyWindow: NSWindow {
            var forcedKeyWindow: Bool = false
            override var isKeyWindow: Bool { forcedKeyWindow }
            override var isVisible: Bool { true }
        }

        let keyWinA = ControlledKeyWindow(
            contentRect: NSRect(x: 0, y: 0, width: 760, height: 420),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        keyWinA.isReleasedWhenClosed = false
        keyWinA.forcedKeyWindow = true
        defer { keyWinA.close() }

        let bgWinB = ControlledKeyWindow(
            contentRect: NSRect(x: 80, y: 80, width: 760, height: 420),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        bgWinB.isReleasedWhenClosed = false
        bgWinB.forcedKeyWindow = false
        defer { bgWinB.close() }

        let sharedShell = SSHShellView(frame: NSRect(x: 0, y: 0, width: 200, height: 120))
        let hostA = TerminalContainer(terminal: sharedShell)
        hostA.frame = NSRect(x: 0, y: 0, width: 760, height: 420)
        keyWinA.contentView = hostA
        hostA.layoutSubtreeIfNeeded()
        XCTAssertTrue(sharedShell.superview === hostA)

        let hostB = TerminalContainer(terminal: sharedShell)
        hostB.frame = NSRect(x: 0, y: 0, width: 760, height: 420)
        bgWinB.contentView = hostB
        hostB.layoutSubtreeIfNeeded()
        XCTAssertTrue(sharedShell.superview === hostA, "Non-key window init/layout must NOT steal from visible key window")

        hostB.install(terminal: sharedShell)
        hostB.layoutSubtreeIfNeeded()
        XCTAssertTrue(sharedShell.superview === hostA, "Non-key window install() must NOT steal from visible key window")

        if let bgClick = NSEvent.mouseEvent(
            with: .leftMouseDown, location: NSPoint(x: 50, y: 50), modifierFlags: [],
            timestamp: 0, windowNumber: bgWinB.windowNumber, context: nil, eventNumber: 2, clickCount: 1, pressure: 1
        ) {
            hostB.mouseDown(with: bgClick)
        }
        XCTAssertTrue(sharedShell.superview === hostA, "Non-key window mouseDown() must NOT bypass multi-window claim")

        // Once window B becomes key and window A resigns key -> requestReclaimIfNeeded cleanly transfers ownership!
        keyWinA.forcedKeyWindow = false
        bgWinB.forcedKeyWindow = true
        TerminalContainer.requestReclaimIfNeeded(in: bgWinB.contentView)
        hostB.layoutSubtreeIfNeeded()
        XCTAssertTrue(sharedShell.superview === hostB, "Newly key window cleanly reclaims shared shell")
        XCTAssertEqual(sharedShell.frame, expectedInsetFrame)

        // 4. Cross-container reclaim from offscreen container A (holding offscreen transition) into
        //    different-sized windowed container B releases A's hold first and sets B's final frame BEFORE addSubview.
        let crossShell = SSHShellView(frame: NSRect(x: 0, y: 0, width: 200, height: 120))
        let offscreenHost = TerminalContainer(terminal: crossShell)
        offscreenHost.frame = NSRect(x: 0, y: 0, width: 500, height: 300)
        XCTAssertTrue(crossShell.superview === offscreenHost)
        XCTAssertTrue(crossShell.geometrySuspended, "Offscreen container A holds geometry transition")

        var crossFramesAtAttach: [CGRect] = []
        crossShell.windowAttachmentChanged = { attached in
            if attached { crossFramesAtAttach.append(crossShell.frame) }
        }
        containerA.install(terminal: crossShell)
        XCTAssertTrue(crossShell.superview === containerA)
        XCTAssertFalse(crossShell.geometrySuspended, "Reclaim by windowed container B must leave zero leaked holds")
        XCTAssertEqual(crossFramesAtAttach, [expectedInsetFrame], "Windowed container B must apply its final frame BEFORE addSubview")
        XCTAssertEqual(crossShell.frame, expectedInsetFrame)

        // 5. External `geometrySuspended` preserves frame across mount AND commits scale delta (2x -> 1x
        //    at identical frame) ONCE when `endGeometryTransition()` drops holds to zero while windowed.
        let frozenDriver = RecordingMacTerminalSessionDriver(writable: true)
        let frozenShell = SSHShellView(frame: NSRect(x: 0, y: 0, width: 300, height: 180))
        frozenShell.bind(driver: frozenDriver, surfaceHost: StubMacTerminalSurfaceHost(frame: frozenShell.bounds))
        let win2x = ScaledTestWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 180), styleMask: [.titled], backing: .buffered, defer: false)
        win2x.isReleasedWhenClosed = false; win2x.forcedBackingScale = 2.0; defer { win2x.close() }
        win2x.contentView = frozenShell
        XCTAssertEqual(frozenShell.currentLayout.scale, 2.0, accuracy: 1e-4)
        frozenShell.beginGeometryTransition()
        let suspendedRev = frozenShell.engineConfigRevision
        let frozenOffscreen = TerminalContainer(terminal: frozenShell)
        frozenOffscreen.frame = NSRect(x: 0, y: 0, width: 500, height: 300)
        XCTAssertEqual(frozenShell.frame, NSRect(x: 0, y: 0, width: 300, height: 180))
        containerA.install(terminal: frozenShell)
        XCTAssertEqual(frozenShell.frame, NSRect(x: 0, y: 0, width: 300, height: 180))
        XCTAssertEqual(frozenShell.engineConfigRevision, suspendedRev, "No commits while externally geometrySuspended")
        frozenShell.endGeometryTransition()
        XCTAssertFalse(frozenShell.geometrySuspended)
        XCTAssertEqual(frozenShell.currentLayout.scale, 1.0, accuracy: 1e-4)
        XCTAssertEqual(frozenShell.engineConfigRevision, suspendedRev &+ 1, "endGeometryTransition reconciles scale once")
    }
}
