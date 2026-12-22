#if os(macOS)
import AppKit
import Foundation
import Metal
import QuartzCore
import XCTest
import os
@testable import SwiftTerm

@MainActor
final class MacTerminalSurfaceRework2Tests: XCTestCase {
    private final class StubWindowRenderProvider: NSObject, MacWindowRenderThreadProviding, NSWindowDelegate {
        let renderThread: TerminalWindowRenderThread
        var displayMaxRefreshRateHz: Int
        var windowRenderThread: TerminalWindowRenderThread? { renderThread }
        init(renderThread: TerminalWindowRenderThread, displayMaxRefreshRateHz: Int = 120) {
            self.renderThread = renderThread; self.displayMaxRefreshRateHz = displayMaxRefreshRateHz
        }
        func refreshDisplayCadence(for view: NSView) { _ = view }
        func captureOffscreen(
            surface: TerminalRenderSurface,
            completion: @escaping @Sendable (Result<TerminalOffscreenCaptureResult?, Error>) -> Void
        ) { surface.captureOffscreen(on: renderThread, completion: completion) }
    }

    /// TSan-safe test GPU backend driving real `TerminalRenderSurface` -> `TerminalRowModel` ->
    /// `onPresented` -> `TerminalPresentedSnapshot` publication without manual adapter calls.
    private final class PresentingTestGPUBackend: TerminalGPUBackend, @unchecked Sendable {
        private struct State: Sendable {
            var nextPresentedTime: CFTimeInterval = 1.0
            var submittedPreeditTexts: [(sessionID: UInt64, preeditText: String?)] = []
        }
        private let clock: any TerminalRenderClock
        private let state = OSAllocatedUnfairLock(initialState: State())
        var deviceGeneration: UInt64 { 1 }
        var inFlightCount: Int { 0 }
        var maxInFlightFrames: Int { 3 }
        var glyphAtlasBytes: Int { 0 }
        var imageTextureBytes: Int { 0 }
        init(clock: any TerminalRenderClock) { self.clock = clock }
        var submittedPreeditRecords: [(sessionID: UInt64, preeditText: String?)] { state.withLock { $0.submittedPreeditTexts } }
        func prepareResources(for scene: TerminalRenderScene) -> TerminalResourcePrepareResult {
            _ = scene; return .ready(atlasGeneration: 1, glyphAtlasBytes: 0, imageTextureBytes: 0)
        }
        func submit(
            scene: TerminalRenderScene, cursorBlinkOn: Bool, token: TerminalSubmissionToken,
            correlation: TerminalPresentationCorrelation, target: TerminalGPURenderTarget,
            onComplete: @escaping @Sendable (TerminalGPUCompletionEvent) -> Void,
            onPresented: @escaping @Sendable (TerminalGPUPresentedEvent) -> Void
        ) -> TerminalGPUSubmissionOutcome {
            _ = cursorBlinkOn
            guard !target.pixelSize.isEmpty else { return .skipped(reason: .drawableSizeZero) }
            let presentedTime = state.withLock { s -> CFTimeInterval in
                let t = s.nextPresentedTime; s.nextPresentedTime += 1.0 / 60.0
                s.submittedPreeditTexts.append((scene.sessionID, scene.preeditOverlay?.geometry.text))
                return t
            }
            let now = clock.now
            onComplete(TerminalGPUCompletionEvent(token: token, succeeded: true, submittedTime: correlation.submittedTime ?? now, completedTime: now))
            var corr = correlation; corr.gpuCompletedTime = now; corr.presentedTime = presentedTime
            onPresented(TerminalGPUPresentedEvent(token: token, presentedTime: presentedTime, callbackInvokedTime: now, correlation: corr))
            return .submitted(token: token)
        }
        func invalidateDeviceResources() -> UInt64 { 1 }
        func invalidateSessionResources(sessionID: UInt64) { _ = sessionID }
        func captureOffscreen(scene: TerminalRenderScene, cursorBlinkOn: Bool) throws -> TerminalOffscreenCaptureResult {
            _ = (scene, cursorBlinkOn); throw MetalError.deviceUnavailable
        }
    }

    private func requireDevice() throws -> MTLDevice {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device unavailable") }
        return device
    }

    private func feed(_ text: String, into state: TerminalStateGuard) {
        var bytes = Array(text.utf8)[...]
        while !bytes.isEmpty {
            let consumed = state.feed(bytes)
            XCTAssertGreaterThan(consumed, 0)
            bytes = bytes.dropFirst(consumed)
        }
    }

    private func makeTestWindow(size: CGSize, provider: StubWindowRenderProvider? = nil) -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(origin: CGPoint(x: 40, y: 40), size: size),
            styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.delegate = provider
        let root = NSView(frame: NSRect(origin: .zero, size: size))
        root.wantsLayer = true
        window.contentView = root
        return window
    }

    private func installFakeCadenceClock(on thread: TerminalWindowRenderThread) {
        let sem = DispatchSemaphore(value: 0)
        thread.installCadenceClock(factory: { FakeTerminalDisplayCadenceClock() }, completion: { sem.signal() })
        XCTAssertEqual(sem.wait(timeout: .now() + 5), .success)
    }

    private func pumpRenderThread(_ thread: TerminalWindowRenderThread, clock: TestTerminalRenderClock, tickIndex: inout UInt64) {
        thread.drainWakeupsSync()
        if !thread.isCadenceClockPaused {
            tickIndex &+= 1
            _ = thread.deliverCadenceTickSync(
                TerminalDisplayCadenceTick(timestamp: clock.mediaTime, targetTimestamp: clock.mediaTime + 1.0 / 60.0, duration: 1.0 / 60.0, tickIndex: tickIndex)
            )
        }
    }

    private func drainMainQueue() {
        let exp = expectation(description: "Drain FIFO main queue")
        DispatchQueue.main.async { exp.fulfill() }
        wait(for: [exp], timeout: 5.0)
    }

    private func captureOffscreenSync(from view: MacTerminalSurfaceView) throws -> TerminalOffscreenCaptureResult? {
        let sem = DispatchSemaphore(value: 0)
        let box = OSAllocatedUnfairLock<Result<TerminalOffscreenCaptureResult?, Error>?>(initialState: nil)
        view.captureOffscreen { result in box.withLock { $0 = result }; sem.signal() }
        XCTAssertEqual(sem.wait(timeout: .now() + 5), .success, "Timed out waiting for captureOffscreen")
        return try XCTUnwrap(box.withLock { $0 }).get()
    }

    // MARK: - P0: Cross-Session Direct Rebind Resets All Session Presentation State (IME, Search, Hover, Interaction, A11y)

    func testCrossSessionDirectRebindClearsIMEPreeditFromScreenAndPresentedSnapshot() throws {
        let device = try requireDevice()
        let clock = TestTerminalRenderClock()

        // Part 1: Real Metal screen rendering check — A has active IME preedit, B is pure solid blue with hidden cursor.
        let metalRenderer = try TerminalMetalRenderer(device: device, maxInFlightFrames: 3, clock: clock)
        let metalThread = TerminalWindowRenderThread(name: "test.r2.p0.metal", clock: clock, gpuBackend: metalRenderer)
        defer { metalThread.invalidate() }
        installFakeCadenceClock(on: metalThread)

        let metalProvider = StubWindowRenderProvider(renderThread: metalThread)
        let metalWindow = makeTestWindow(size: CGSize(width: 260, height: 100), provider: metalProvider)
        let metalView = MacTerminalSurfaceView(frame: NSRect(x: 0, y: 0, width: 260, height: 100))
        metalWindow.contentView?.addSubview(metalView)
        defer {
            metalView.removeFromSuperview()
            metalWindow.orderOut(nil)
        }

        let guardA = TerminalStateGuard(options: .init(cols: 24, rows: 3))
        let guardB = TerminalStateGuard(options: .init(cols: 24, rows: 3))
        let sourceA = TerminalRenderSource(state: guardA)
        let sourceB = TerminalRenderSource(state: guardB)
        feed("SESSION_A_PROMPT ", into: guardA)
        feed("\u{1B}[?25l\u{1B}[48;2;24;24;235m\u{1B}[2J\u{1B}[H", into: guardB)

        let blueClear = MetalColorSpace.linearColor(from: TerminalFrameColor(red8: 24, green8: 24, blue8: 235))
        var metalTick: UInt64 = 0
        metalView.bind(to: sourceA)
        metalView.updateIMEComposition(TerminalIMEComposition(text: "PREEDIT_LEAK_TEXT", selectedUTF16Range: 0..<17))
        pumpRenderThread(metalThread, clock: clock, tickIndex: &metalTick)

        // Direct A -> B rebind WITHOUT calling unbind().
        clock.advance(by: .milliseconds(20))
        metalView.bind(to: sourceB, clearColor: blueClear)
        pumpRenderThread(metalThread, clock: clock, tickIndex: &metalTick)

        let captureB = try XCTUnwrap(try captureOffscreenSync(from: metalView))
        var nonBluePreeditPixels = 0
        captureB.bgraPixels.withUnsafeBytes { raw in
            guard let ptr = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            let pixelCount = raw.count / 4
            for i in 0..<pixelCount {
                let r = Int(ptr[i * 4 + 2])
                let g = Int(ptr[i * 4 + 1])
                if r > 80 || g > 80 {
                    nonBluePreeditPixels += 1
                }
            }
        }
        XCTAssertEqual(nonBluePreeditPixels, 0, "Session B rendered frame must contain zero leaked Session A IME preedit pixels")

        // Part 2: Snapshot & full session-presentation reset verification (IME, search & ticks, hover, interaction, subrow, a11y).
        let backend = PresentingTestGPUBackend(clock: clock)
        let snapThread = TerminalWindowRenderThread(name: "test.r2.p0.snap", clock: clock, gpuBackend: backend)
        defer { snapThread.invalidate() }
        installFakeCadenceClock(on: snapThread)

        var notifications: [NSAccessibility.Notification] = []
        let adapter = MacTerminalAccessibilityAdapter(postNotification: { _, n in notifications.append(n) })
        let snapProvider = StubWindowRenderProvider(renderThread: snapThread)
        let snapWindow = makeTestWindow(size: CGSize(width: 520, height: 120), provider: snapProvider)
        let view = MacTerminalSurfaceView(
            frame: NSRect(x: 0, y: 0, width: 520, height: 120),
            accessibilityAdapter: adapter
        )
        snapWindow.contentView?.addSubview(view)
        defer {
            view.removeFromSuperview()
            snapWindow.orderOut(nil)
        }

        var snapTick: UInt64 = 0
        view.updateInteraction(.focus(true, at: clock.now))
        view.bind(to: sourceA)
        view.updateIMEComposition(TerminalIMEComposition(text: "你好世界", selectedUTF16Range: 0..<4))
        view.updateInteraction(.hoveredLink(TerminalHoveredLink(absoluteRow: 0, columns: 0..<5, url: "https://a.invalid"), modifierActive: true))
        view.updateInteraction(.interactiveGesture(true))
        view.updateInteraction(.inputActivity(sequence: 42, at: clock.now))
        view.updateSubrowOffset(4.5)
        view.showFindBar(focusField: false)
        view.updateSearchSummary(
            TerminalSearchSummary(generation: 9, matchCount: 2, currentIndex: 0, truncated: false, status: .ready, matchRows: [0, 1], totalRows: 5)
        )

        pumpRenderThread(snapThread, clock: clock, tickIndex: &snapTick)
        drainMainQueue()
        XCTAssertEqual(view.latestPresentedSnapshot?.preeditGeometry?.text, "你好世界")

        // Direct A -> B rebind must clear every session-scoped presentation field while keeping view focus.
        clock.advance(by: .milliseconds(20))
        view.bind(to: sourceB, clearColor: blueClear)
        XCTAssertNil(view.presentationState.interaction.ime)
        XCTAssertNil(view.presentationState.interaction.hoveredLink)
        XCTAssertFalse(view.presentationState.interaction.linkModifierActive)
        XCTAssertFalse(view.presentationState.interaction.isInteractiveGestureActive)
        XCTAssertEqual(view.presentationState.interaction.lastInputEventSequence, 0)
        XCTAssertNil(view.presentationState.interaction.lastInputActivityTime)
        XCTAssertEqual(view.presentationState.transform.subrowOffset, 0)
        XCTAssertTrue(view.presentationState.interaction.isFocused, "View focus state must survive session switch")
        XCTAssertEqual(view.currentSearchSummary.status, .cleared)
        XCTAssertTrue(view.searchTickBarView?.isHidden ?? true)
        XCTAssertTrue(view.searchTickBarView?.tickRows.isEmpty ?? true)

        pumpRenderThread(snapThread, clock: clock, tickIndex: &snapTick)
        drainMainQueue()
        let snapshotB = try XCTUnwrap(view.latestPresentedSnapshot)
        XCTAssertEqual(snapshotB.sessionID, sourceB.sourceID)
        XCTAssertNil(snapshotB.preeditGeometry, "Session B presented snapshot must not inherit Session A IME preedit")
        let sessionBSubmissions = backend.submittedPreeditRecords.filter { $0.sessionID == sourceB.sourceID }
        XCTAssertFalse(sessionBSubmissions.isEmpty)
        XCTAssertTrue(sessionBSubmissions.allSatisfy { $0.preeditText == nil })

        // Same-session rebind (B -> B) must preserve B's active IME preedit.
        view.updateIMEComposition(TerminalIMEComposition(text: "KEEP_B_IME", selectedUTF16Range: 0..<10))
        view.bind(to: sourceB, clearColor: blueClear)
        XCTAssertEqual(view.presentationState.interaction.ime?.text, "KEEP_B_IME")

        // Unbind must clear B's IME & session presentation state cleanly via resetSessionPresentation().
        view.unbind()
        XCTAssertNil(view.presentationState.interaction.ime)
        XCTAssertEqual(view.currentSearchSummary.status, .cleared)
        XCTAssertEqual(view.accessibilityValue() as? String, "")
    }

    // MARK: - P1 #1: Layer Swap / Detach Callbacks Validate Layer Identity

    func testStaleBackgroundRevocationAndSwapCallbacksDoNotDetachOrOverwriteReboundLayer() throws {
        _ = try requireDevice()
        let window = NSWindow(
            contentRect: NSRect(x: 40, y: 40, width: 320, height: 180),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 180))
        root.wantsLayer = true
        window.contentView = root
        let view = MacTerminalSurfaceView(frame: NSRect(x: 0, y: 0, width: 320, height: 180))
        root.addSubview(view)
        defer {
            view.removeFromSuperview()
            window.orderOut(nil)
        }

        let guardA = TerminalStateGuard(options: .init(cols: 20, rows: 4))
        let guardB = TerminalStateGuard(options: .init(cols: 20, rows: 4))
        let sourceA = TerminalRenderSource(state: guardA)
        let sourceB = TerminalRenderSource(state: guardB)

        // Scenario 1: Background revoke enqueues main-queue detach; main rebinds B before it runs.
        view.bind(to: sourceA)
        let layerA = try XCTUnwrap(view.currentMetalLayer)
        XCTAssertTrue(view.subviews.contains(where: { $0.layer === layerA }))

        let revokeQueued = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            guardA.revokeRenderAccess()
            revokeQueued.signal()
        }
        XCTAssertEqual(revokeQueued.wait(timeout: .now() + 5), .success)

        // Main thread rebinds to B BEFORE the queued background detach callback executes on main.
        view.bind(to: sourceB)
        let layerB = try XCTUnwrap(view.currentMetalLayer)
        XCTAssertTrue(layerB !== layerA)
        XCTAssertTrue(view.subviews.contains(where: { $0.layer === layerB }))

        // Now let the stale detach callback from A's revocation run on main.
        drainMainQueue()

        XCTAssertTrue(view.currentMetalLayer === layerB, "Active metal layer must remain B")
        XCTAssertFalse(layerB.isHidden)
        XCTAssertTrue(view.subviews.contains(where: { $0.layer === layerB }), "Stale detach callback must NOT remove rebound session B's layer (black screen)")

        // Scenario 2: Background re-authorization enqueues main-queue layer install; main rebinds C before it runs.
        let guardC = TerminalStateGuard(options: .init(cols: 20, rows: 4))
        let sourceC = TerminalRenderSource(state: guardC)
        guardB.suspendRenderAccess()
        let reauthQueued = DispatchSemaphore(value: 0)
        let staleLayerBox = OSAllocatedUnfairLock<TerminalMetalLayerBox?>(initialState: nil)
        let driver = view.layerSwapDriver
        DispatchQueue.global(qos: .userInitiated).async {
            guardB.authorizeRenderAccess()
            staleLayerBox.withLock { $0 = driver.currentMetalLayer.map { TerminalMetalLayerBox($0) } }
            reauthQueued.signal()
        }
        XCTAssertEqual(reauthQueued.wait(timeout: .now() + 5), .success)
        let staleLayerB2 = try XCTUnwrap(staleLayerBox.withLock { $0 }?.layer)

        view.bind(to: sourceC)
        let layerC = try XCTUnwrap(view.currentMetalLayer)
        XCTAssertTrue(layerC !== staleLayerB2)
        drainMainQueue()

        XCTAssertTrue(view.currentMetalLayer === layerC)
        XCTAssertTrue(view.subviews.contains(where: { $0.layer === layerC }), "Rebound session C layer must stay mounted")
        XCTAssertFalse(view.subviews.contains(where: { $0.layer === staleLayerB2 }), "Stale background install callback must NOT replace C's layer")
    }

    // MARK: - P1 #2: Restoring Exact Same Size After Zero Restores Surface DrawableSize & Rendering

    func testRestoringExactPreviousSizeAfterZeroRestoresDrawableSizeAndContinuesRendering() throws {
        let device = try requireDevice()
        let clock = TestTerminalRenderClock()
        let renderer = try TerminalMetalRenderer(device: device, maxInFlightFrames: 3, clock: clock)
        let thread = TerminalWindowRenderThread(name: "test.r2.zero.restore", clock: clock, gpuBackend: renderer)
        defer { thread.invalidate() }
        installFakeCadenceClock(on: thread)

        let originalSize = NSSize(width: 320, height: 180)
        let provider = StubWindowRenderProvider(renderThread: thread)
        let window = makeTestWindow(size: originalSize, provider: provider)
        let view = MacTerminalSurfaceView(frame: NSRect(origin: .zero, size: originalSize))
        window.contentView?.addSubview(view)
        defer {
            view.removeFromSuperview()
            window.orderOut(nil)
        }

        let stateGuard = TerminalStateGuard(options: .init(cols: 24, rows: 6))
        feed("\u{1B}[48;2;24;24;235mBEFORE_ZERO\r\n", into: stateGuard)
        view.bind(to: TerminalRenderSource(state: stateGuard))

        var tickIndex: UInt64 = 0
        pumpRenderThread(thread, clock: clock, tickIndex: &tickIndex)
        let originalDrawableSize = view.surfacePolicy.drawableSize
        let colsBeforeZero = view.currentLayoutSnapshot.columns
        XCTAssertFalse(originalDrawableSize.isEmpty)
        XCTAssertTrue(view.surfacePolicy.isRenderable)

        // Collapse to zero: policy drawableSize becomes .zero while cached grid dimensions do not collapse.
        view.setFrameSize(.zero)
        XCTAssertEqual(view.surfacePolicy.drawableSize, .zero)
        XCTAssertFalse(view.surfacePolicy.isRenderable)
        XCTAssertEqual(view.currentLayoutSnapshot.columns, colsBeforeZero)

        // Restore to the EXACT SAME previous size.
        view.setFrameSize(originalSize)
        XCTAssertEqual(view.surfacePolicy.drawableSize, originalDrawableSize, "surfacePolicy.drawableSize must recover from zero when restored to same size")
        XCTAssertTrue(view.surfacePolicy.isRenderable)

        let submitsBeforeOutput = view.renderDiagnostics.submittedFrames
        clock.advance(by: .milliseconds(20))
        feed("\u{1B}[H\u{1B}[48;2;235;24;24mAFTER_ZERO_RESTORED", into: stateGuard)
        pumpRenderThread(thread, clock: clock, tickIndex: &tickIndex)

        XCTAssertGreaterThan(view.renderDiagnostics.submittedFrames, submitsBeforeOutput, "Pane must resume submitting frames after recovering from zero size")
        let capture = try XCTUnwrap(try captureOffscreenSync(from: view))
        var redPixels = 0
        capture.bgraPixels.withUnsafeBytes { raw in
            guard let ptr = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            for i in 0..<(raw.count / 4) {
                let b = Int(ptr[i * 4])
                let r = Int(ptr[i * 4 + 2])
                if r > b + 40 { redPixels += 1 }
            }
        }
        XCTAssertGreaterThan(redPixels, 200)
    }

    // MARK: - P1 #4: VoiceOver Updates Driven by Real Presented Snapshot Publication (No Manual Adapter Call)

    func testVoiceOverNotificationsDrivenByRealPresentedSnapshotPublication() throws {
        _ = try requireDevice()
        let clock = TestTerminalRenderClock()
        let backend = PresentingTestGPUBackend(clock: clock)
        let thread = TerminalWindowRenderThread(name: "test.r2.voiceover", clock: clock, gpuBackend: backend)
        defer { thread.invalidate() }
        installFakeCadenceClock(on: thread)

        var notifications: [NSAccessibility.Notification] = []
        let adapter = MacTerminalAccessibilityAdapter(postNotification: { _, notification in
            notifications.append(notification)
        })
        let provider = StubWindowRenderProvider(renderThread: thread)
        let window = makeTestWindow(size: CGSize(width: 320, height: 140), provider: provider)
        let view = MacTerminalSurfaceView(
            frame: NSRect(x: 0, y: 0, width: 320, height: 140),
            accessibilityAdapter: adapter
        )
        window.contentView?.addSubview(view)
        defer {
            view.removeFromSuperview()
            window.orderOut(nil)
        }

        let stateGuard = TerminalStateGuard(options: .init(cols: 40, rows: 4))
        view.bind(to: TerminalRenderSource(state: stateGuard))
        var tickIndex: UInt64 = 0

        // 1. Real terminal output publishes snapshot -> drives VoiceOver .valueChanged automatically.
        notifications.removeAll()
        feed("hello voiceover\r\n", into: stateGuard)
        pumpRenderThread(thread, clock: clock, tickIndex: &tickIndex)
        drainMainQueue()
        XCTAssertEqual(notifications, [.valueChanged])
        XCTAssertTrue((view.accessibilityValue() as? String)?.contains("hello voiceover") == true)

        // 2. Pure appearance/theme update publishes snapshot with unchanged textContentRevision -> 0 notifications.
        notifications.removeAll()
        var nextAppearance = view.presentationState.appearance
        nextAppearance.defaultBackground = TerminalFrameColor(red8: 250, green8: 248, blue8: 240)
        nextAppearance.isDarkAppearance = false
        view.updateDisplayAppearance(nextAppearance, accessibility: view.presentationState.accessibility)
        clock.advance(by: .milliseconds(20))
        pumpRenderThread(thread, clock: clock, tickIndex: &tickIndex)
        drainMainQueue()
        XCTAssertTrue(notifications.isEmpty, "Pure theme change must emit 0 VoiceOver notifications")

        // 3. Cursor blink tick publishes snapshot with unchanged textContentRevision -> 0 notifications.
        notifications.removeAll()
        clock.advance(by: .milliseconds(600))
        thread.evaluateTimersSync()
        pumpRenderThread(thread, clock: clock, tickIndex: &tickIndex)
        drainMainQueue()
        XCTAssertTrue(notifications.isEmpty, "Cursor blink phase toggle must emit 0 VoiceOver notifications")

        // 4. New terminal output publishes snapshot -> emits .valueChanged.
        notifications.removeAll()
        feed("second output line\r\n", into: stateGuard)
        clock.advance(by: .milliseconds(20))
        pumpRenderThread(thread, clock: clock, tickIndex: &tickIndex)
        drainMainQueue()
        XCTAssertEqual(notifications, [.valueChanged])
        XCTAssertTrue((view.accessibilityValue() as? String)?.contains("second output line") == true)

        // 5. Selection change publishes snapshot -> emits .selectedTextChanged.
        notifications.removeAll()
        stateGuard.setSelection(TerminalSelectionRange(startRow: 0, startCol: 0, endRow: 0, endCol: 5))
        clock.advance(by: .milliseconds(20))
        pumpRenderThread(thread, clock: clock, tickIndex: &tickIndex)
        drainMainQueue()
        XCTAssertTrue(notifications.contains(.selectedTextChanged), "Selection change must trigger .selectedTextChanged via real snapshot publication")
        XCTAssertEqual(view.accessibilitySelectedText(), "hello")

        // 6. Clearing selection publishes snapshot -> emits .selectedTextChanged.
        notifications.removeAll()
        stateGuard.setSelection(nil)
        clock.advance(by: .milliseconds(20))
        pumpRenderThread(thread, clock: clock, tickIndex: &tickIndex)
        drainMainQueue()
        XCTAssertTrue(notifications.contains(.selectedTextChanged), "Clearing selection must trigger .selectedTextChanged")
        XCTAssertEqual(view.accessibilitySelectedText(), "")

        // 7. Unbind clears snapshot and notifies VoiceOver.
        notifications.removeAll()
        view.unbind()
        XCTAssertEqual(notifications, [.valueChanged])
        XCTAssertEqual(view.accessibilityValue() as? String, "")
    }
}
#endif
