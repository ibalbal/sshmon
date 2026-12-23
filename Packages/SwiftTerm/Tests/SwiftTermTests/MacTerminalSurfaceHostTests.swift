#if os(macOS)
import AppKit
import Foundation
import Metal
import QuartzCore
import XCTest
import os
@testable import SwiftTerm

@MainActor
final class MacTerminalSurfaceHostTests: XCTestCase {
    private final class StubWindowRenderProvider: NSObject, MacWindowRenderThreadProviding, NSWindowDelegate {
        let renderThread: TerminalWindowRenderThread
        var displayMaxRefreshRateHz: Int
        var refreshCadenceCount = 0

        var windowRenderThread: TerminalWindowRenderThread? { renderThread }

        init(renderThread: TerminalWindowRenderThread, displayMaxRefreshRateHz: Int = 120) {
            self.renderThread = renderThread
            self.displayMaxRefreshRateHz = displayMaxRefreshRateHz
        }

        func refreshDisplayCadence(for view: NSView) {
            _ = view
            refreshCadenceCount += 1
        }

        func captureOffscreen(
            surface: TerminalRenderSurface,
            completion: @escaping @Sendable (Result<TerminalOffscreenCaptureResult?, Error>) -> Void
        ) {
            surface.captureOffscreen(on: renderThread, completion: completion)
        }
    }

    private final class SpyViewEventDelegate: MacTerminalViewEventDelegate {
        var layouts: [TerminalLayoutSnapshot] = []
        func terminalView(_ view: NSView, didEmitInput input: MacTerminalViewInput) { _ = (view, input) }
        func terminalView(_ view: NSView, didRequestSelection action: MacTerminalSelectionAction) { _ = (view, action) }
        func terminalView(_ view: NSView, didRequestScroll request: TerminalScrollRequest) { _ = (view, request) }
        func terminalView(_ view: NSView, didRequestSearch query: TerminalSearchQuery?) { _ = (view, query) }
        func terminalView(_ view: NSView, didRequestMoveSearch step: TerminalSearchStep, generation: UInt64) { _ = (view, step, generation) }
        func terminalView(_ view: NSView, didUpdateIMEComposition composition: TerminalIMEComposition?) { _ = (view, composition) }
        func terminalView(_ view: NSView, didChangeLayout layout: TerminalLayoutSnapshot) { _ = view; layouts.append(layout) }
    }

    private func requireDevice() throws -> MTLDevice {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("Metal device unavailable")
        }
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

    private func fillANSI(_ label: String, isRed: Bool) -> String {
        let padded = label.padding(toLength: 16, withPad: " ", startingAt: 0)
        let color = isRed
            ? "\u{1B}[48;2;235;24;24m\u{1B}[38;2;255;235;180m"
            : "\u{1B}[48;2;24;24;235m\u{1B}[38;2;180;235;255m"
        return "\u{1B}[H\(color)\(padded)\r\n\(padded)"
    }

    private func countSessionPixels(bgra: Data, expectRed: Bool) -> (correct: Int, wrong: Int) {
        var correct = 0
        var wrong = 0
        bgra.withUnsafeBytes { raw in
            guard let ptr = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            let count = raw.count / 4
            for i in 0..<count {
                let b = Int(ptr[i * 4])
                let r = Int(ptr[i * 4 + 2])
                if expectRed {
                    if b > r + 20 { wrong += 1 }
                    if r > b + 40 { correct += 1 }
                } else {
                    if r > b + 20 { wrong += 1 }
                    if b > r + 40 { correct += 1 }
                }
            }
        }
        return (correct, wrong)
    }

    private func makeTestWindow(
        size: CGSize = CGSize(width: 240, height: 120),
        provider: StubWindowRenderProvider
    ) -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(origin: CGPoint(x: 40, y: 40), size: size),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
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

    private func pumpRenderThread(
        _ thread: TerminalWindowRenderThread,
        clock: TestTerminalRenderClock,
        tickIndex: inout UInt64
    ) {
        thread.drainWakeupsSync()
        if !thread.isCadenceClockPaused {
            tickIndex &+= 1
            _ = thread.deliverCadenceTickSync(
                TerminalDisplayCadenceTick(
                    timestamp: clock.mediaTime,
                    targetTimestamp: clock.mediaTime + 1.0 / 60.0,
                    duration: 1.0 / 60.0,
                    tickIndex: tickIndex
                )
            )
        }
    }

    private func captureOffscreenSync(
        from view: MacTerminalSurfaceView
    ) throws -> TerminalOffscreenCaptureResult? {
        let sem = DispatchSemaphore(value: 0)
        let box = OSAllocatedUnfairLock<Result<TerminalOffscreenCaptureResult?, Error>?>(initialState: nil)
        view.captureOffscreen { result in
            box.withLock { $0 = result }
            sem.signal()
        }
        XCTAssertEqual(sem.wait(timeout: .now() + 5), .success, "Timed out waiting for async captureOffscreen")
        let result = try XCTUnwrap(box.withLock { $0 })
        return try result.get()
    }

    // MARK: - 1. Cross-Session Isolation (100 switches, A->B->B, DEC 2026, late GPU frame)

    func testCrossSessionIsolation100SwitchesDoubleBindDEC2026AndLateGPUFrameZeroWrongPixels() throws {
        let device = try requireDevice()
        let clock = TestTerminalRenderClock()
        let renderer = try TerminalMetalRenderer(device: device, maxInFlightFrames: 3, clock: clock)
        let thread = TerminalWindowRenderThread(name: "test.surface.iso", clock: clock, gpuBackend: renderer)
        defer { thread.invalidate() }
        installFakeCadenceClock(on: thread)

        let provider = StubWindowRenderProvider(renderThread: thread)
        let window = makeTestWindow(size: CGSize(width: 240, height: 100), provider: provider)
        let view = MacTerminalSurfaceView(frame: NSRect(x: 0, y: 0, width: 240, height: 100))
        window.contentView?.addSubview(view)
        defer {
            view.removeFromSuperview()
            window.orderOut(nil)
        }

        let guardA = TerminalStateGuard(options: .init(cols: 16, rows: 2))
        let guardB = TerminalStateGuard(options: .init(cols: 16, rows: 2))
        let sourceA = TerminalRenderSource(state: guardA)
        let sourceB = TerminalRenderSource(state: guardB)
        let redLinear = MetalColorSpace.linearColor(from: TerminalFrameColor(red: 60395, green: 6168, blue: 6168))
        let blueLinear = MetalColorSpace.linearColor(from: TerminalFrameColor(red: 6168, green: 6168, blue: 60395))
        let delayQueue = try XCTUnwrap(device.makeCommandQueue())
        let sharedEvent = try XCTUnwrap(device.makeSharedEvent())
        var eventVal: UInt64 = 0
        var tickIndex: UInt64 = 0

        feed(fillANSI("INIT-A", isRed: true), into: guardA)
        feed(fillANSI("INIT-B", isRed: false), into: guardB)

        view.bind(to: sourceA, clearColor: redLinear)
        pumpRenderThread(thread, clock: clock, tickIndex: &tickIndex)
        let initCap = try XCTUnwrap(try captureOffscreenSync(from: view))
        XCTAssertEqual(countSessionPixels(bgra: initCap.bgraPixels, expectRed: true).wrong, 0)

        var totalWrongPixels = 0
        for step in 1...100 {
            let targetIsRed = (step % 2 == 0)
            let targetSource = targetIsRed ? sourceA : sourceB
            let targetGuard = targetIsRed ? guardA : guardB
            let targetClear = targetIsRed ? redLinear : blueLinear
            let oldClear = targetIsRed ? blueLinear : redLinear
            let useDEC2026 = (step % 7 == 0)
            let useDoubleBind = (step % 5 == 0)

            let oldLayer = try XCTUnwrap(view.currentMetalLayer)
            var lateDone: DispatchSemaphore?
            var releaseVal: UInt64 = 0
            if let oldDrawable = oldLayer.nextDrawable(), let cb = delayQueue.makeCommandBuffer() {
                eventVal += 1
                releaseVal = eventVal
                let doneSem = DispatchSemaphore(value: 0)
                lateDone = doneSem
                cb.encodeWaitForEvent(sharedEvent, value: releaseVal)
                let rp = MTLRenderPassDescriptor()
                rp.colorAttachments[0].texture = oldDrawable.texture
                rp.colorAttachments[0].loadAction = .clear
                rp.colorAttachments[0].storeAction = .store
                rp.colorAttachments[0].clearColor = MTLClearColor(
                    red: Double(oldClear.r), green: Double(oldClear.g), blue: Double(oldClear.b), alpha: 1.0
                )
                if let enc = cb.makeRenderCommandEncoder(descriptor: rp) { enc.endEncoding() }
                cb.present(oldDrawable)
                cb.addCompletedHandler { _ in doneSem.signal() }
                cb.commit()
            }

            let submitsBeforeBind = view.renderDiagnostics.submittedFrames
            let text = fillANSI("\(targetIsRed ? "A" : "B")-\(step)", isRed: targetIsRed)
            feed(useDEC2026 ? ("\u{1B}[?2026h" + text) : text, into: targetGuard)
            clock.advance(by: .milliseconds(20))

            view.bind(to: targetSource, clearColor: targetClear)
            if useDoubleBind {
                view.bind(to: targetSource, clearColor: targetClear)
            }
            XCTAssertNil(view.latestPresentedSnapshot, "Cross-session bind must immediately clear old snapshot")
            let freshLayer = try XCTUnwrap(view.currentMetalLayer)
            XCTAssertTrue(freshLayer !== oldLayer)
            XCTAssertTrue(oldLayer.isHidden && oldLayer.opacity == 0 && oldLayer.superlayer == nil)

            pumpRenderThread(thread, clock: clock, tickIndex: &tickIndex)
            if useDEC2026 {
                // While target session is frozen inside DEC 2026, fresh layer displays target clear color
                // and offscreen capture / snapshot MUST remain nil (zero stale A-session leakage).
                XCTAssertEqual(freshLayer.backgroundColor, TerminalMetalLayerSwapDriver.cgColor(from: targetClear))
                if !useDoubleBind {
                    XCTAssertGreaterThan(view.renderDiagnostics.submittedFrames, submitsBeforeBind, "Step \(step): clear frame must submit")
                }
                XCTAssertNil(view.latestPresentedSnapshot)
                XCTAssertNil(try captureOffscreenSync(from: view), "Step \(step): DEC 2026 must never leak prior session via offscreen capture")

                clock.advance(by: .milliseconds(20))
                feed("\u{1B}[?2026l", into: targetGuard)
                pumpRenderThread(thread, clock: clock, tickIndex: &tickIndex)
                let cap2 = try XCTUnwrap(try captureOffscreenSync(from: view))
                let stats2 = countSessionPixels(bgra: cap2.bgraPixels, expectRed: targetIsRed)
                totalWrongPixels += stats2.wrong
                XCTAssertEqual(stats2.wrong, 0, "Step \(step) post-DEC2026: wrong-session pixels must be 0")
                XCTAssertGreaterThan(stats2.correct, 500)
            } else {
                let cap1 = try XCTUnwrap(try captureOffscreenSync(from: view), "Expected content offscreen capture at step \(step)")
                let stats1 = countSessionPixels(bgra: cap1.bgraPixels, expectRed: targetIsRed)
                totalWrongPixels += stats1.wrong
                XCTAssertEqual(stats1.wrong, 0, "Step \(step): wrong-session pixels must be 0")
                XCTAssertGreaterThan(stats1.correct, 500)
            }

            if let done = lateDone {
                sharedEvent.signaledValue = releaseVal
                XCTAssertEqual(done.wait(timeout: .now() + 5), .success)
                XCTAssertTrue(oldLayer.isHidden && oldLayer.superlayer == nil)
                XCTAssertTrue(view.currentMetalLayer === freshLayer)
            }
        }
        XCTAssertEqual(totalWrongPixels, 0)
    }

    // MARK: - 2. Revocation Seals Snapshot & Offscreen Capture Synchronously (Q3)

    func testRevokeRenderAccessInvalidatesSnapshotAndBlocksOffscreenCapture() throws {
        let device = try requireDevice()
        let clock = TestTerminalRenderClock()
        let renderer = try TerminalMetalRenderer(device: device, maxInFlightFrames: 3, clock: clock)
        let thread = TerminalWindowRenderThread(name: "test.surface.revoke", clock: clock, gpuBackend: renderer)
        defer { thread.invalidate() }
        installFakeCadenceClock(on: thread)

        let provider = StubWindowRenderProvider(renderThread: thread)
        let window = makeTestWindow(size: CGSize(width: 240, height: 120), provider: provider)
        let view = MacTerminalSurfaceView(frame: NSRect(x: 0, y: 0, width: 240, height: 120))
        window.contentView?.addSubview(view)
        defer {
            view.removeFromSuperview()
            window.orderOut(nil)
        }

        let stateGuard = TerminalStateGuard(options: .init(cols: 20, rows: 4))
        feed("SECRET_TOKEN_XYZ\r\n", into: stateGuard)
        let source = TerminalRenderSource(state: stateGuard)
        view.bind(to: source)

        var tickIndex: UInt64 = 0
        pumpRenderThread(thread, clock: clock, tickIndex: &tickIndex)
        XCTAssertNotNil(try captureOffscreenSync(from: view))

        let layerBeforeRevoke = try XCTUnwrap(view.currentMetalLayer)
        stateGuard.revokeRenderAccess()

        XCTAssertNil(view.latestPresentedSnapshot, "Snapshot must be invalidated synchronously on revoke")
        XCTAssertTrue(layerBeforeRevoke.isHidden && layerBeforeRevoke.opacity == 0)
        XCTAssertNil(try captureOffscreenSync(from: view), "Offscreen capture must never return revoked session pixels")
    }

    // MARK: - 3. Layout Monotonicity, Scale Rebuild, Zero-Reshape Appearance & Subrow Offset

    func testLayoutMonotonicityScaleRebuildAndZeroReshapeOnAppearanceAndSubrow() throws {
        let device = try requireDevice()
        let clock = TestTerminalRenderClock()
        let renderer = try TerminalMetalRenderer(device: device, maxInFlightFrames: 3, clock: clock)
        let thread = TerminalWindowRenderThread(name: "test.surface.layout", clock: clock, gpuBackend: renderer)
        defer { thread.invalidate() }
        installFakeCadenceClock(on: thread)

        let provider = StubWindowRenderProvider(renderThread: thread)
        let window = makeTestWindow(size: CGSize(width: 320, height: 200), provider: provider)
        let view = MacTerminalSurfaceView(frame: NSRect(x: 0, y: 0, width: 320, height: 200))
        let spy = SpyViewEventDelegate()
        view.eventDelegate = spy
        window.contentView?.addSubview(view)
        defer {
            view.removeFromSuperview()
            window.orderOut(nil)
        }

        // Monotonic column growth as width expands; zero-size bounds never collapse grid.
        var prevCols = view.currentLayoutSnapshot.columns
        var prevRev = view.currentLayoutSnapshot.revision
        for width in stride(from: CGFloat(340), through: CGFloat(720), by: 20) {
            view.setFrameSize(NSSize(width: width, height: 200))
            let snap = view.currentLayoutSnapshot
            XCTAssertGreaterThanOrEqual(snap.columns, prevCols, "Columns must never decrease when widening")
            XCTAssertGreaterThan(snap.revision, prevRev)
            prevCols = snap.columns
            prevRev = snap.revision
        }
        let colsBeforeZero = view.currentLayoutSnapshot.columns
        let layoutCountBeforeZero = spy.layouts.count
        view.setFrameSize(.zero)
        XCTAssertEqual(view.currentLayoutSnapshot.columns, colsBeforeZero, "Zero frame must not collapse grid")
        XCTAssertEqual(spy.layouts.count, layoutCountBeforeZero)

        // Restore non-zero size & test 1x <-> 2x scale rebuild.
        view.setFrameSize(NSSize(width: 480, height: 200))
        let snap1x = try XCTUnwrap(view.computeLayoutSnapshot(boundsSize: CGSize(width: 480, height: 200), backingScale: 1.0))
        let snap2x = try XCTUnwrap(view.computeLayoutSnapshot(boundsSize: CGSize(width: 480, height: 200), backingScale: 2.0))
        XCTAssertEqual(snap1x.scale, 1.0)
        XCTAssertEqual(snap2x.scale, 2.0)
        XCTAssertEqual(snap2x.drawableSize.width, snap1x.drawableSize.width * 2)
        XCTAssertGreaterThan(snap2x.revision, snap1x.revision)

        // Render initial frame, then verify pure appearance & subrow updates cause shapedRows delta == 0.
        let stateGuard = TerminalStateGuard(options: .init(cols: view.currentLayoutSnapshot.columns, rows: view.currentLayoutSnapshot.rows))
        feed("Zero reshape verification line 1\r\nline 2\r\n", into: stateGuard)
        view.bind(to: TerminalRenderSource(state: stateGuard))

        var tickIndex: UInt64 = 0
        pumpRenderThread(thread, clock: clock, tickIndex: &tickIndex)
        let shapedAfterInit = view.renderDiagnostics.shapedRows
        XCTAssertGreaterThan(shapedAfterInit, 0)

        let layoutRevBefore = view.presentationState.layout.layoutRevision
        let appearanceRevBefore = view.presentationState.appearance.appearanceRevision
        var newAppearance = view.presentationState.appearance
        newAppearance.defaultBackground = TerminalFrameColor(red8: 250, green8: 248, blue8: 242)
        newAppearance.defaultForeground = TerminalFrameColor(red8: 20, green8: 24, blue8: 32)
        newAppearance.isDarkAppearance = false
        view.updateDisplayAppearance(newAppearance, accessibility: TerminalAccessibilityPreferences(increasedContrast: true))
        XCTAssertEqual(view.presentationState.layout.layoutRevision, layoutRevBefore)
        XCTAssertGreaterThan(view.presentationState.appearance.appearanceRevision, appearanceRevBefore)

        clock.advance(by: .milliseconds(20))
        pumpRenderThread(thread, clock: clock, tickIndex: &tickIndex)
        XCTAssertEqual(view.renderDiagnostics.shapedRows, shapedAfterInit, "Pure theme/appearance change must cause 0 row reshapes")

        let transformRevBefore = view.presentationState.transform.transformRevision
        view.updateSubrowOffset(4.5)
        XCTAssertEqual(view.presentationState.layout.layoutRevision, layoutRevBefore)
        XCTAssertGreaterThan(view.presentationState.transform.transformRevision, transformRevBefore)

        clock.advance(by: .milliseconds(20))
        pumpRenderThread(thread, clock: clock, tickIndex: &tickIndex)
        XCTAssertEqual(view.renderDiagnostics.shapedRows, shapedAfterInit, "Sub-row scroll offset must cause 0 row reshapes")
    }

    // MARK: - 4. Cross-Window movePane Transfers Render Thread Ownership Cleanly

    func testCrossWindowMovePaneMigratesRenderThreadAndContinuesRendering() throws {
        let device = try requireDevice()
        let clock = TestTerminalRenderClock()
        let rendererA = try TerminalMetalRenderer(device: device, maxInFlightFrames: 3, clock: clock)
        let rendererB = try TerminalMetalRenderer(device: device, maxInFlightFrames: 3, clock: clock)
        let threadA = TerminalWindowRenderThread(name: "test.move.winA", clock: clock, gpuBackend: rendererA)
        let threadB = TerminalWindowRenderThread(name: "test.move.winB", clock: clock, gpuBackend: rendererB)
        defer {
            threadA.invalidate()
            threadB.invalidate()
        }
        installFakeCadenceClock(on: threadA)
        installFakeCadenceClock(on: threadB)

        let providerA = StubWindowRenderProvider(renderThread: threadA, displayMaxRefreshRateHz: 120)
        let providerB = StubWindowRenderProvider(renderThread: threadB, displayMaxRefreshRateHz: 60)
        let windowA = makeTestWindow(size: CGSize(width: 240, height: 120), provider: providerA)
        let windowB = makeTestWindow(size: CGSize(width: 240, height: 120), provider: providerB)
        defer {
            windowA.orderOut(nil)
            windowB.orderOut(nil)
        }

        let view = MacTerminalSurfaceView(frame: NSRect(x: 0, y: 0, width: 240, height: 120))
        let stateGuard = TerminalStateGuard(options: .init(cols: 16, rows: 3))
        feed(fillANSI("MOVING-PANE", isRed: true), into: stateGuard)
        view.bind(to: TerminalRenderSource(state: stateGuard))

        windowA.contentView?.addSubview(view)
        threadA.drainWakeupsSync()
        XCTAssertEqual(threadA.attachedPaneCount, 1)
        XCTAssertEqual(threadB.attachedPaneCount, 0)
        XCTAssertEqual(view.surfacePolicy.displayMaxRefreshRateHz, 120)

        let surfGenBeforeMove = view.renderSurface.activeGenerations.surfaceGeneration
        windowB.contentView?.addSubview(view)
        threadA.drainWakeupsSync()
        threadB.drainWakeupsSync()

        XCTAssertEqual(threadA.attachedPaneCount, 0, "Old window thread must have 0 panes after movePane")
        XCTAssertEqual(threadB.attachedPaneCount, 1, "New window thread must own moved pane")
        XCTAssertGreaterThan(view.renderSurface.activeGenerations.surfaceGeneration, surfGenBeforeMove)
        XCTAssertEqual(view.surfacePolicy.displayMaxRefreshRateHz, 60)

        var tickIndex: UInt64 = 0
        clock.advance(by: .milliseconds(20))
        pumpRenderThread(threadB, clock: clock, tickIndex: &tickIndex)
        let capAfterMove = try XCTUnwrap(try captureOffscreenSync(from: view))
        XCTAssertEqual(countSessionPixels(bgra: capAfterMove.bgraPixels, expectRed: true).wrong, 0)
        XCTAssertGreaterThan(countSessionPixels(bgra: capAfterMove.bgraPixels, expectRed: true).correct, 500)

        view.removeFromSuperview()
        threadB.drainWakeupsSync()
        XCTAssertEqual(threadB.attachedPaneCount, 0)
        XCTAssertFalse(view.surfacePolicy.isVisible)
    }

    // MARK: - 5. Idle Static & Hidden Pane Produce Zero GPU Submissions

    func testIdleStaticAndHiddenPaneProduceZeroGPUSubmissions() throws {
        _ = try requireDevice()
        let clock = TestTerminalRenderClock()
        // This window never reaches the screen, so real Metal reports every frame as dropped and B6 retries it.
        let thread = TerminalWindowRenderThread(name: "test.surface.idle", clock: clock, gpuBackend: FakeTerminalGPUBackend(clock: clock))
        defer { thread.invalidate() }
        installFakeCadenceClock(on: thread)

        let provider = StubWindowRenderProvider(renderThread: thread)
        let window = makeTestWindow(size: CGSize(width: 240, height: 120), provider: provider)
        let view = MacTerminalSurfaceView(frame: NSRect(x: 0, y: 0, width: 240, height: 120))
        window.contentView?.addSubview(view)
        defer {
            view.removeFromSuperview()
            window.orderOut(nil)
        }

        // Disable cursor blinking via accessibility preference.
        view.updateDisplayAppearance(
            view.presentationState.appearance,
            accessibility: TerminalAccessibilityPreferences(prefersNonBlinkingCursor: true)
        )
        let stateGuard = TerminalStateGuard(options: .init(cols: 20, rows: 4))
        feed("static idle prompt> ", into: stateGuard)
        view.bind(to: TerminalRenderSource(state: stateGuard))

        var tickIndex: UInt64 = 0
        pumpRenderThread(thread, clock: clock, tickIndex: &tickIndex)
        let submittedAfterInit = view.renderDiagnostics.submittedFrames
        XCTAssertGreaterThan(submittedAfterInit, 0)

        // Advance time over 3 seconds with zero new output -> 0 GPU submissions.
        for _ in 0..<10 {
            clock.advance(by: .milliseconds(300))
            thread.evaluateTimersSync()
            thread.drainWakeupsSync()
        }
        XCTAssertEqual(view.renderDiagnostics.submittedFrames, submittedAfterInit, "Idle static pane must submit 0 frames")

        // Hide pane and feed continuous output -> 0 GPU submissions while hidden.
        view.isHidden = true
        XCTAssertFalse(view.surfacePolicy.isVisible)
        let submittedBeforeHide = view.renderDiagnostics.submittedFrames
        for i in 0..<10 {
            feed("hidden output line \(i)\r\n", into: stateGuard)
            clock.advance(by: .milliseconds(20))
            thread.drainWakeupsSync()
        }
        XCTAssertEqual(view.renderDiagnostics.submittedFrames, submittedBeforeHide, "Hidden pane must submit 0 GPU frames")
    }
}
#endif
