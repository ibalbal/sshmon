import AppKit
import CoreGraphics
import Foundation
import Observation
import os
import SSHMonCore
import SSHMonTestSupport
import SwiftTerm
import XCTest
@testable import SSHMonApp

@MainActor
final class MacTerminalViewportPanningTests: XCTestCase {
    private func makeScaledSnapshot(
        gridCols: Int = 160,
        gridRows: Int = 48,
        viewWidth: Double = 400,
        viewHeight: Double = 320,
        cellWidth: Double = 8.0,
        cellHeight: Double = 16.0,
        minScale: Double = 8.0 / 13.0,
        insets: TerminalEdgeInsets = .zero,
        panOffset: TerminalPoint = .zero
    ) -> TerminalPresentedSnapshot {
        let scale = 2.0
        let drawable = TerminalPixelSize(
            width: Int((viewWidth * scale).rounded()),
            height: Int((viewHeight * scale).rounded())
        )
        let metrics = TerminalCellMetrics(
            widthPoints: cellWidth, heightPoints: cellHeight, scale: scale, baselinePoints: 4.0
        )
        let vt = TerminalViewportTransform.compute(
            gridCols: gridCols, gridRows: gridRows,
            cellWidthPoints: cellWidth, cellHeightPoints: cellHeight,
            viewportBoundsPoints: TerminalRect(x: 0, y: 0, width: viewWidth, height: viewHeight),
            contentInsets: insets, minViewportScale: minScale, requestedPanOffset: panOffset
        )
        let layout = TerminalLayoutSnapshot(
            revision: 1, drawableSize: drawable, scale: scale, cellMetrics: metrics,
            columns: gridCols, rows: gridRows, contentInsets: insets, subrowOffset: 0, viewportTransform: vt
        )
        let row0 = TerminalPresentedLine(
            identity: 1, absoluteRow: 0, historyRow: 0, viewportRow: 0,
            text: String(repeating: "A", count: gridCols), isWrappedFromPrevious: false,
            cellMappings: [], hyperlinks: [:],
            lineRect: TerminalRect(
                x: insets.leading,
                y: insets.top,
                width: Double(gridCols) * cellWidth * vt.scale,
                height: cellHeight * vt.scale
            ),
            logicalLineID: 1, logicalCellOffset: 0
        )
        return TerminalPresentedSnapshot(
            sessionID: 1, bindingGeneration: 1, bufferGeneration: 1,
            historyTrimBaseline: 0, viewportStartLine: 0, sceneRevision: 1, textContentRevision: 1,
            layout: layout, visibleLines: [row0], selection: nil, inputAnchor: .zero,
            insertionPointRect: layout.cellRectPoints(viewportRow: 0, column: 0, columnSpan: 1),
            preeditGeometry: nil, reflowGeneration: 0
        )
    }

    private func makeScrollEvent(
        deltaX: Int32,
        deltaY: Int32,
        modifiers: NSEvent.ModifierFlags = [],
        phase: NSEvent.Phase = [],
        momentumPhase: NSEvent.Phase = []
    ) throws -> NSEvent {
        let cgEvent = try XCTUnwrap(CGEvent(
            scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2,
            wheel1: deltaY, wheel2: deltaX, wheel3: 0
        ))
        if !phase.isEmpty || !momentumPhase.isEmpty {
            cgEvent.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
            cgEvent.setIntegerValueField(.scrollWheelEventScrollPhase, value: Int64(phase.rawValue))
            cgEvent.setIntegerValueField(.scrollWheelEventMomentumPhase, value: Int64(momentumPhase.rawValue))
        }
        var flags: CGEventFlags = []
        if modifiers.contains(.option) { flags.insert(.maskAlternate) }
        if modifiers.contains(.shift) { flags.insert(.maskShift) }
        cgEvent.flags = flags
        return try XCTUnwrap(NSEvent(cgEvent: cgEvent))
    }

    // MARK: - 1. Observer Mouse Block + Consecutive Pre-Presentation Pan Delta Accumulation (P1 #6)

    func testObserverMouseReportingNeverForwardsWheelAndAccumulatesConsecutivePrePresentationDeltas() throws {
        let view = SSHShellView(frame: NSRect(x: 0, y: 0, width: 400, height: 320))
        let surface = StubMacTerminalSurfaceHost(frame: view.bounds)
        let driver = RecordingMacTerminalSessionDriver(writable: false)
        driver.state.modes = TerminalModeSnapshot(alternateScreen: true, mouseReportingEnabled: true)
        driver.state.controlState = AirTTYPTYControlState(role: .observer, writeMode: "exclusive", controllerDeviceName: "MacBook Pro")
        surface.latestPresentedSnapshot = makeScaledSnapshot()
        view.bind(driver: driver, surfaceHost: surface)

        XCTAssertFalse(view.isRemoteMouseReportingActive)

        // Two consecutive deltas arrive BEFORE any new presented snapshot: must accumulate to 40pt, NOT overwrite at 20pt (P1 #6)!
        view.handleScrollWheel(with: try makeScrollEvent(deltaX: -20, deltaY: 0, phase: .began))
        view.handleScrollWheel(with: try makeScrollEvent(deltaX: -20, deltaY: 0, phase: .changed))
        // Zero-delta `.ended` must unconditionally clear `.interactiveGesture(false)` (P2 #3)!
        view.handleScrollWheel(with: try makeScrollEvent(deltaX: 0, deltaY: 0, phase: .ended))

        XCTAssertTrue(driver.sentInputs.isEmpty, "Observer scroll must never forward mouse wheel to remote")
        XCTAssertEqual(surface.requestedPanOffset.x, 40.0, accuracy: 0.5, "Consecutive pre-presentation deltas must accumulate")
        XCTAssertEqual(surface.interactionHistory.last, .interactiveGesture(false), "Zero-delta ended must settle interactive state")

        // Discrete wheel pan must never leave interactive gesture stuck true.
        view.handleScrollWheel(with: try makeScrollEvent(deltaX: -15, deltaY: 0))
        XCTAssertEqual(surface.interactionHistory.last, .interactiveGesture(false))
    }

    // MARK: - 2. Real MacTerminalSurfaceView Consecutive Pan Delta Accumulation (P1 #6)

    func testRealMacTerminalSurfaceViewAccumulatesPrePresentationPanDeltas() {
        let surface = MacTerminalSurfaceView(frame: NSRect(x: 0, y: 0, width: 400, height: 320))
        let snap = makeScaledSnapshot()
        surface.applyLayout(TerminalLayoutPresentation(
            layoutRevision: 1,
            layout: snap.layout,
            font: TerminalFontDescription(familyName: "Menlo", pointSize: 13.0, lineHeightMultiplier: 1.0),
            ligaturesEnabled: false,
            customProceduralGlyphsEnabled: true,
            antiAliasCustomBlockGlyphs: false
        ))

        let c1 = surface.adjustViewportPanOffset(deltaX: 20, deltaY: 15)
        let c2 = surface.adjustViewportPanOffset(deltaX: 20, deltaY: 15)
        XCTAssertEqual(c1.x, 20, accuracy: 0.1)
        XCTAssertEqual(c2.x, 20, accuracy: 0.1)
        XCTAssertEqual(surface.presentationState.transform.panOffset.x, 40, accuracy: 0.1)
        XCTAssertEqual(surface.presentationState.transform.panOffset.y, 30, accuracy: 0.1)
    }

    // MARK: - 3. Writable TUI: Zero-Delta Began -> Horizontal Local Pan, Option+Scroll, & Mid-Gesture Demotion (P1 #4 & #5)

    func testWritableTUIZeroDeltaBeganHorizontalNoOverflowAndMidGestureDemotion() throws {
        let view = SSHShellView(frame: NSRect(x: 0, y: 0, width: 400, height: 320))
        let surface = StubMacTerminalSurfaceHost(frame: view.bounds)
        let driver = RecordingMacTerminalSessionDriver(writable: true)
        driver.state.modes = TerminalModeSnapshot(alternateScreen: true, mouseReportingEnabled: true, mouseButtonMotionEnabled: true)
        driver.state.controlState = AirTTYPTYControlState(role: .controller, writeMode: "exclusive", controllerDeviceName: "This Mac")
        // Non-overflowing grid (40x20 fits 1:1 in 400x320): horizontal-dominant gesture STILL must stay local (P1 #5)!
        surface.latestPresentedSnapshot = makeScaledSnapshot(gridCols: 40, gridRows: 20)
        view.bind(driver: driver, surfaceHost: surface)

        // 1. Zero-delta `.began` followed by horizontal `.changed` (-80, -4) must NOT leak into remote wheel!
        view.handleScrollWheel(with: try makeScrollEvent(deltaX: 0, deltaY: 0, phase: .began))
        view.handleScrollWheel(with: try makeScrollEvent(deltaX: -80, deltaY: -4, phase: .changed))
        view.handleScrollWheel(with: try makeScrollEvent(deltaX: 0, deltaY: 0, phase: .ended))
        XCTAssertTrue(driver.sentInputs.isEmpty, "Zero-delta began + horizontal drag must not forward remote wheel")

        // 1B. Fractional remote wheel carryover prevention across zero-delta `.began` (R2 P1 #3):
        // Gesture A leaves 12pt (< 1 row), ends; Gesture B begins with 0 delta then moves 4pt -> MUST NOT emit wheel!
        view.handleScrollWheel(with: try makeScrollEvent(deltaX: 0, deltaY: -12, phase: .began))
        view.handleScrollWheel(with: try makeScrollEvent(deltaX: 0, deltaY: 0, phase: .ended))
        XCTAssertTrue(driver.sentInputs.isEmpty)
        view.handleScrollWheel(with: try makeScrollEvent(deltaX: 0, deltaY: 0, phase: .began))
        view.handleScrollWheel(with: try makeScrollEvent(deltaX: 0, deltaY: -4, phase: .changed))
        view.handleScrollWheel(with: try makeScrollEvent(deltaX: 0, deltaY: 0, phase: .ended))
        XCTAssertTrue(driver.sentInputs.isEmpty, "Zero-delta began must reset wheel accumulator so fractional remainder never carries over")

        // 2. Now attach a scaled overflowing snapshot, start vertical remote wheel, then demote mid-momentum (P1 #4)!
        surface.latestPresentedSnapshot = makeScaledSnapshot(gridCols: 160, gridRows: 48)
        view.handleScrollWheel(with: try makeScrollEvent(deltaX: 0, deltaY: -32, phase: .began))
        let remoteAfterBegin = driver.sentInputs.count
        XCTAssertGreaterThan(remoteAfterBegin, 0, "Controller vertical wheel must report remote mouse")

        // Demote to read-only observer mid-gesture during momentum!
        driver.state.controlState = AirTTYPTYControlState(role: .observer, writeMode: "exclusive", controllerDeviceName: "OtherMac")
        driver.state.controlRole = .observer
        view.handleScrollWheel(with: try makeScrollEvent(deltaX: -25, deltaY: -40, momentumPhase: .changed))
        view.handleScrollWheel(with: try makeScrollEvent(deltaX: 0, deltaY: 0, momentumPhase: .ended))

        XCTAssertEqual(driver.sentInputs.count, remoteAfterBegin, "Demoted observer must send zero remote wheel events during momentum")
        XCTAssertGreaterThan(surface.requestedPanOffset.y, 0, "Demoted momentum must route into local panning")
        XCTAssertEqual(surface.interactionHistory.last, .interactiveGesture(false))

        // 3. Re-promote, start remote drag, demote mid-drag -> drag/release MUST send zero remote mouse events (P1 #4)!
        driver.state.controlState = AirTTYPTYControlState(role: .controller, writeMode: "exclusive", controllerDeviceName: "This Mac")
        driver.state.controlRole = .controller
        let press = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown, location: NSPoint(x: 20, y: 300), modifierFlags: [],
            timestamp: 0, windowNumber: 0, context: nil, eventNumber: 1, clickCount: 1, pressure: 1
        ))
        view.handleMouseDown(with: press)
        let afterPress = driver.sentInputs.count
        XCTAssertGreaterThan(afterPress, remoteAfterBegin)

        driver.state.controlState = AirTTYPTYControlState(role: .observer, writeMode: "exclusive", controllerDeviceName: "OtherMac")
        driver.state.controlRole = .observer
        let drag = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDragged, location: NSPoint(x: 40, y: 280), modifierFlags: [],
            timestamp: 0, windowNumber: 0, context: nil, eventNumber: 2, clickCount: 1, pressure: 1
        ))
        let up = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseUp, location: NSPoint(x: 40, y: 280), modifierFlags: [],
            timestamp: 0, windowNumber: 0, context: nil, eventNumber: 3, clickCount: 1, pressure: 1
        ))
        view.handleMouseDragged(with: drag)
        view.handleMouseUp(with: up)
        XCTAssertEqual(driver.sentInputs.count, afterPress, "Demoted drag/release must send zero remote mouse events")
    }

    // MARK: - 4. SGR-Pixel Coordinates Subtract Content Insets (P1 #7)

    func testSGRPixelMouseEventSubtractsViewportPaddingInsets() throws {
        let view = SSHShellView(frame: NSRect(x: 0, y: 0, width: 400, height: 320))
        let surface = StubMacTerminalSurfaceHost(frame: view.bounds)
        let driver = RecordingMacTerminalSessionDriver(writable: true)
        driver.state.modes = TerminalModeSnapshot(alternateScreen: true, mouseReportingEnabled: true)
        let insets = TerminalEdgeInsets(top: 8, leading: 12, bottom: 8, trailing: 12)
        surface.latestPresentedSnapshot = makeScaledSnapshot(
            gridCols: 40, gridRows: 16, viewWidth: 400, viewHeight: 320, minScale: 1.0, insets: insets
        )
        view.bind(driver: driver, surfaceHost: surface)

        // Click at exact top-left of cell (0, 0): top-down (12, 8) -> NSView bottom-up (12, 320 - 8 = 312).
        let click = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown, location: NSPoint(x: 12, y: 312), modifierFlags: [],
            timestamp: 0, windowNumber: 0, context: nil, eventNumber: 1, clickCount: 1, pressure: 1
        ))
        view.handleMouseDown(with: click)

        guard case .mouse(let mouse) = try XCTUnwrap(driver.sentInputs.last) else {
            return XCTFail("expected mouse input")
        }
        XCTAssertEqual(mouse.col, 0)
        XCTAssertEqual(mouse.row, 0)
        XCTAssertEqual(mouse.pixelX, 0, "SGR-Pixel X must subtract leading inset")
        XCTAssertEqual(mouse.pixelY, 0, "SGR-Pixel Y must subtract top inset")

        // Exclusive upper bound at right/bottom trailing padding (40*8*2 = 640 -> max 639, 16*16*2 = 512 -> max 511).
        let bottomRightClick = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown, location: NSPoint(x: 399, y: 1), modifierFlags: [],
            timestamp: 0, windowNumber: 0, context: nil, eventNumber: 2, clickCount: 1, pressure: 1
        ))
        view.handleMouseDown(with: bottomRightClick)
        guard case .mouse(let brMouse) = try XCTUnwrap(driver.sentInputs.last) else { return XCTFail("expected mouse") }
        XCTAssertEqual(brMouse.pixelX, 639)
        XCTAssertEqual(brMouse.pixelY, 511)

        // Fallback path (nil snapshot) also subtracts insets and clamps strictly to exclusive upper bound!
        surface.latestPresentedSnapshot = nil
        driver.state.gridSize = TerminalSize(cols: 40, rows: 16)
        view.handleMouseDown(with: bottomRightClick)
        guard case .mouse(let fbMouse) = try XCTUnwrap(driver.sentInputs.last) else { return XCTFail("expected mouse") }
        XCTAssertLessThan(fbMouse.pixelX ?? Int.max, Int(floor(Double(40) * view.currentLayout.cellMetrics.widthPoints * view.currentLayout.scale)))
        XCTAssertLessThan(fbMouse.pixelY ?? Int.max, Int(floor(Double(16) * view.currentLayout.cellMetrics.heightPoints * view.currentLayout.scale)))

        // Last-resort IME fallback cellRectPoints must map through viewportTransform.gridToView (Verifier P2 #2).
        let pan = TerminalPoint(x: 40, y: 24)
        let scaled = makeScaledSnapshot(gridCols: 160, gridRows: 48, viewWidth: 400, viewHeight: 320, panOffset: pan)
        let anchor = TerminalInputAnchor(col: 20, bufferRow: 10, viewportRow: 10, isPendingWrap: false, isCursorVisible: true)
        let fallbackOnly = TerminalPresentedSnapshot(
            sessionID: 1, bindingGeneration: 1, bufferGeneration: 1,
            historyTrimBaseline: 0, viewportStartLine: 0, sceneRevision: 2, textContentRevision: 2,
            layout: scaled.layout, visibleLines: [], selection: nil, inputAnchor: anchor,
            insertionPointRect: nil, preeditGeometry: nil, reflowGeneration: 0
        )
        surface.latestPresentedSnapshot = fallbackOnly
        let expectedTopDown = scaled.layout.viewportTransform.gridToView(
            scaled.layout.cellRectPoints(viewportRow: 10, column: 20, columnSpan: 1)
        )
        let expectedLocal = view.viewRect(fromTopDown: expectedTopDown)
        let actualIME = view.firstRect(forCharacterRange: NSRange(location: 0, length: 0), actualRange: nil)
        XCTAssertEqual(actualIME.origin.x, expectedLocal.origin.x, accuracy: 0.01)
        XCTAssertEqual(actualIME.origin.y, expectedLocal.origin.y, accuracy: 0.01)
        XCTAssertEqual(actualIME.size.width, expectedLocal.size.width, accuracy: 0.01)
        XCTAssertEqual(actualIME.size.height, expectedLocal.size.height, accuracy: 0.01)
    }

    // MARK: - 5. Banner Copy, Wired Takeover Action & Demo Preview Initial Size (R2 P1 #4 & P2 #4)

    func testBannerCopyAndWiredTakeoverActionInvokesRequestControl() async throws {
        let mismatched = TerminalSize(cols: 160, rows: 48)
        XCTAssertEqual(
            TerminalSessionStatusBanner.observerBannerText(holder: "MacBook Pro", error: nil, mismatchedSize: mismatched),
            "远端尺寸 160×48（由 MacBook Pro 控制）"
        )
        XCTAssertEqual(
            TerminalSessionStatusBanner.observerBannerText(holder: nil, error: nil, mismatchedSize: mismatched),
            "远端尺寸 160×48（只读旁观）"
        )
        XCTAssertEqual(
            TerminalSessionStatusBanner.observerBannerText(holder: "MacBook Pro", error: nil, mismatchedSize: nil),
            "旁观 · 只读（MacBook Pro）"
        )
        XCTAssertEqual(
            TerminalSessionStatusBanner.constrainedWritableBannerText(remoteSize: TerminalSize(cols: 120, rows: 40)),
            "实际尺寸 120×40"
        )

        // Wire a real SSHTerminalSession as observer with 160x48 host outputSize and verify banner primaryState + takeover action.
        let route = AirTTYRoute(kind: .direct, engine: .sshcore, rttMs: 5, observedAt: .now)
        let service = FakeConnectionService(defaultRoute: route)
        service.scriptPTYMetadata([.init(
            ptySessionID: "pty-banner", resumed: false, shellGeneration: 1,
            control: AirTTYPTYControlState(role: .observer, writeMode: "exclusive", controllerDeviceName: "MacBook Pro"),
            accessScope: .owner, detachOffset: 0, exitCode: 0
        )])
        let session = SSHTerminalSession(
            server: ServerDefinition(name: "banner", host: "127.0.0.1"),
            isDemo: false, connectionService: service, appearanceStore: makeTestAppearanceStore()
        )
        defer { session.stop() }
        let pty = try await openAirTTYTestTerminal(session, using: service, route: route)
        pty.emitEvent(.outputSize(cols: 160, rows: 48, atOffset: 0))
        try await waitForAirTTYTerminalState("observer received 160x48") {
            session.isObserverReadOnly && session.remoteGridSize == TerminalSize(cols: 160, rows: 48)
        }
        let banner = TerminalSessionStatusBanner(
            session: session, isDark: true,
            primaryText: .white, secondary: .secondary, mint: .green, lineSeparator: .gray
        )
        XCTAssertEqual(
            banner.primaryState,
            .observer(holder: "MacBook Pro", requesting: false, error: nil, mismatchedSize: TerminalSize(cols: 160, rows: 48))
        )
        // Invoke the exact button action wired into `"接管控制"` (`performTakeoverAction`) and verify claim submission!
        banner.performTakeoverAction()
        try await waitForAirTTYTerminalState("banner takeover action submitted requestControl") {
            session.isRequestingControl
        }

        // Demo preview initialized from a custom layout preserves that layout instead of reverting to 80x24 (R2 P1 #4).
        let demoSession = SSHTerminalSession(
            server: ServerDefinition(name: "demo-120", host: "demo.invalid"),
            isDemo: true, appearanceStore: makeTestAppearanceStore()
        )
        defer { demoSession.stop() }
        demoSession.terminal.frame = NSRect(x: 0, y: 0, width: 1000, height: 640)
        demoSession.showPreview()
        let expectedDemoSize = demoSession.currentPTYSize
        XCTAssertGreaterThan(expectedDemoSize.cols, 80)
        try await waitForAirTTYTerminalState("demo preview kept initial layout size") {
            demoSession.core?.state.gridSize == expectedDemoSize && demoSession.columns == expectedDemoSize.cols
        }
    }

    // MARK: - 6. Synchronous Observer ViewportFit & Controller Converging Semantics (TERM-flicker-fix)

    func testBannerAndViewportFitReactSynchronouslyForObserverAndConvergeForController() async throws {
        // 6A. SSHTerminalSession observer: shell frame resize & font zoom immediately resolve `.constrained(.notResizable)`!
        let route = AirTTYRoute(kind: .direct, engine: .sshcore, rttMs: 5, observedAt: .now)
        let service = FakeConnectionService(defaultRoute: route)
        service.scriptPTYMetadata([.init(
            ptySessionID: "pty-reactive", resumed: false, shellGeneration: 1,
            control: AirTTYPTYControlState(role: .observer, writeMode: "exclusive", controllerDeviceName: "MacBook Pro"),
            accessScope: .owner, detachOffset: 0, exitCode: 0
        )])
        let session = SSHTerminalSession(
            server: ServerDefinition(name: "reactive", host: "127.0.0.1"),
            isDemo: false, connectionService: service, appearanceStore: makeTestAppearanceStore()
        )
        defer { session.stop() }
        let pty = try await openAirTTYTestTerminal(session, using: service, route: route)
        let initialLocal = session.localViewportCapacity
        pty.emitEvent(.outputSize(cols: initialLocal.cols, rows: initialLocal.rows, atOffset: 0))
        try await waitForAirTTYTerminalState("ssh observer attached at matching size") {
            session.isObserverReadOnly && session.remoteGridSize == initialLocal && session.viewportFit == .matched
        }
        let banner = TerminalSessionStatusBanner(
            session: session, isDark: true,
            primaryText: .white, secondary: .secondary, mint: .green, lineSeparator: .gray
        )
        XCTAssertEqual(banner.primaryState, .observer(holder: "MacBook Pro", requesting: false, error: nil, mismatchedSize: nil))
        XCTAssertEqual(session.surfaceView.presentationState.transform.viewportScalePolicy, .naturalScale)

        let sshFitInvalidations = OSAllocatedUnfairLock(initialState: 0)
        withObservationTracking { _ = session.viewportFit } onChange: {
            sshFitInvalidations.withLock { $0 += 1 }
        }
        // Shrink shell frame directly: observer must resolve `.constrained(.notResizable)` synchronously!
        session.terminal.frame = NSRect(x: 0, y: 0, width: 320, height: 200)
        session.terminal.layoutSubtreeIfNeeded()
        XCTAssertEqual(sshFitInvalidations.withLock { $0 }, 1, "SSHTerminalSession.viewportFit must notify @Observable on shell frame resize")
        XCTAssertEqual(session.viewportFit, .constrained(remote: initialLocal, reason: .notResizable))
        XCTAssertEqual(session.surfaceView.presentationState.transform.viewportScalePolicy, .autoFit)
        XCTAssertEqual(banner.primaryState, .observer(holder: "MacBook Pro", requesting: false, error: nil, mismatchedSize: initialLocal))

        // Restore matching frame, then zoom font to verify font changes also invalidate @Observable observer viewportFit.
        session.terminal.frame = NSRect(x: 0, y: 0, width: 680, height: 350)
        XCTAssertEqual(session.viewportFit, .matched)
        XCTAssertEqual(session.surfaceView.presentationState.transform.viewportScalePolicy, .naturalScale)
        let fontFitInvalidations = OSAllocatedUnfairLock(initialState: 0)
        withObservationTracking { _ = session.viewportFit } onChange: {
            fontFitInvalidations.withLock { $0 += 1 }
        }
        session.host.changeFont(by: 6)
        XCTAssertEqual(fontFitInvalidations.withLock { $0 }, 1, "Font resize must also invalidate @Observable viewportFit")
        XCTAssertEqual(session.viewportFit, .constrained(remote: initialLocal, reason: .notResizable))

        // 6B. LocalPTYSession observer: resizing shell frame fires @Observable viewportFit synchronously!
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("local-reactive-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock {
            if FileManager.default.fileExists(atPath: tempDir.path) {
                try FileManager.default.removeItem(at: tempDir)
            }
        }
        let localSession = LocalPTYSession(
            request: WorkbenchLaunchRequest(nodeID: WorkbenchNodeItem.localMacNodeID, directory: "~", preset: .loginShell, customCommand: ""),
            isDemo: false, isDark: true, defaults: .init(), appearanceStore: makeTestAppearanceStore(),
            connectionService: nil, localPTYLauncher: nil, checkpoints: TerminalCheckpointStore(directory: tempDir)
        )
        let localInitial = localSession.currentTerminalSize
        let fakeLocal = FakeTerminalPTYTransport(script: [
            .attached(AirTTYTerminalAttachedInfo(
                sessionID: "local-react", ptySessionID: "pty-local-react", route: route,
                resumed: false, replayFrom: 0, replayUntil: 0, shellGeneration: 1, replacedSession: false, accessScope: .owner
            )),
            .controlChanged(AirTTYPTYControlState(role: .observer, writeMode: "exclusive", controllerDeviceName: "iPad")),
            .replayEnded(at: 0),
            .outputSize(cols: localInitial.cols, rows: localInitial.rows, atOffset: 0)
        ])
        localSession.controller.startCustomTransport(fakeLocal)
        try await waitForAirTTYTerminalState("local observer attached at matching size") {
            localSession.isConnected && localSession.remoteGridSize == localInitial && localSession.viewportFit == .matched
        }
        let localFitInvalidations = OSAllocatedUnfairLock(initialState: 0)
        withObservationTracking { _ = localSession.viewportFit } onChange: {
            localFitInvalidations.withLock { $0 += 1 }
        }
        localSession.terminal.frame = NSRect(x: 0, y: 0, width: 280, height: 180)
        localSession.terminal.layoutSubtreeIfNeeded()
        XCTAssertEqual(localFitInvalidations.withLock { $0 }, 1, "LocalPTYSession.viewportFit must notify @Observable on shell frame resize")
        XCTAssertEqual(localSession.viewportFit, .constrained(remote: localInitial, reason: .notResizable))
        XCTAssertNotEqual(localSession.currentTerminalSize, localInitial)
        await localSession.detach()
    }
}
