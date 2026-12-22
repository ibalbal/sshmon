#if os(macOS)
import AppKit
import Foundation
import Metal
import QuartzCore
import XCTest
import os
@testable import SwiftTerm

@MainActor
final class MacTerminalSurfaceIdentityAndTokenTests: XCTestCase {
    private final class StubWindowRenderProvider: NSObject, MacWindowRenderThreadProviding, NSWindowDelegate {
        let renderThread: TerminalWindowRenderThread
        var displayMaxRefreshRateHz: Int
        var windowRenderThread: TerminalWindowRenderThread? { renderThread }
        init(renderThread: TerminalWindowRenderThread, displayMaxRefreshRateHz: Int = 120) {
            self.renderThread = renderThread
            self.displayMaxRefreshRateHz = displayMaxRefreshRateHz
        }
        func refreshDisplayCadence(for view: NSView) { _ = view }
        func captureOffscreen(
            surface: TerminalRenderSurface,
            completion: @escaping @Sendable (Result<TerminalOffscreenCaptureResult?, Error>) -> Void
        ) { surface.captureOffscreen(on: renderThread, completion: completion) }
    }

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
            _ = scene
            return .ready(atlasGeneration: 1, glyphAtlasBytes: 0, imageTextureBytes: 0)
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
                let t = s.nextPresentedTime
                s.nextPresentedTime += 1.0 / 60.0
                s.submittedPreeditTexts.append((scene.sessionID, scene.preeditOverlay?.geometry.text))
                return t
            }
            let now = clock.now
            onComplete(TerminalGPUCompletionEvent(token: token, succeeded: true, submittedTime: correlation.submittedTime ?? now, completedTime: now))
            var corr = correlation
            corr.gpuCompletedTime = now
            corr.presentedTime = presentedTime
            onPresented(TerminalGPUPresentedEvent(token: token, presentedTime: presentedTime, callbackInvokedTime: now, correlation: corr))
            return .submitted(token: token)
        }
        func invalidateDeviceResources() -> UInt64 { 1 }
        func invalidateSessionResources(sessionID: UInt64) { _ = sessionID }
        func captureOffscreen(scene: TerminalRenderScene, cursorBlinkOn: Bool) throws -> TerminalOffscreenCaptureResult {
            _ = (scene, cursorBlinkOn)
            throw MetalError.deviceUnavailable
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

    private func pumpRenderThread(_ thread: TerminalWindowRenderThread, clock: TestTerminalRenderClock, tickIndex: inout UInt64) {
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

    private func drainMainQueue() {
        let exp = expectation(description: "Drain FIFO main queue")
        DispatchQueue.main.async { exp.fulfill() }
        wait(for: [exp], timeout: 5.0)
    }

    private func captureOffscreenSync(from view: MacTerminalSurfaceView) throws -> TerminalOffscreenCaptureResult? {
        let sem = DispatchSemaphore(value: 0)
        let box = OSAllocatedUnfairLock<Result<TerminalOffscreenCaptureResult?, Error>?>(initialState: nil)
        view.captureOffscreen { result in
            box.withLock { $0 = result }
            sem.signal()
        }
        XCTAssertEqual(sem.wait(timeout: .now() + 5), .success, "Timed out waiting for captureOffscreen")
        return try XCTUnwrap(box.withLock { $0 }).get()
    }

    // MARK: - 05C-A Leftover #1: PTY Replacement + Immediate Background Re-auth Resets Presentation

    func testBackgroundPTYReplacementWithImmediateReauthResetsSessionPresentationEvenWhenLateDetachSkips() throws {
        _ = try requireDevice()
        let clock = TestTerminalRenderClock()
        let backend = PresentingTestGPUBackend(clock: clock)
        let thread = TerminalWindowRenderThread(name: "test.05cd.pty.replace", clock: clock, gpuBackend: backend)
        defer { thread.invalidate() }
        installFakeCadenceClock(on: thread)

        let provider = StubWindowRenderProvider(renderThread: thread)
        let window = makeTestWindow(size: CGSize(width: 480, height: 140), provider: provider)
        let view = MacTerminalSurfaceView(frame: NSRect(x: 0, y: 0, width: 480, height: 140))
        window.contentView?.addSubview(view)
        defer {
            view.removeFromSuperview()
            window.orderOut(nil)
        }

        let stateGuard = TerminalStateGuard(options: .init(cols: 40, rows: 4))
        let source = TerminalRenderSource(state: stateGuard)
        feed("OLD_PTY_LINE ", into: stateGuard)

        var tickIndex: UInt64 = 0
        view.updateInteraction(.focus(true, at: clock.now))
        view.bind(to: source)
        view.updateIMEComposition(TerminalIMEComposition(text: "旧PTY预编辑", selectedUTF16Range: 0..<6))
        view.updateInteraction(.hoveredLink(TerminalHoveredLink(absoluteRow: 0, columns: 0..<4, url: "https://old.invalid"), modifierActive: true))
        view.updateSubrowOffset(5.0)
        view.showFindBar(focusField: false)
        view.updateSearchSummary(
            TerminalSearchSummary(generation: 3, matchCount: 1, currentIndex: 0, truncated: false, status: .ready, matchRows: [0], totalRows: 4)
        )

        pumpRenderThread(thread, clock: clock, tickIndex: &tickIndex)
        drainMainQueue()
        XCTAssertEqual(view.latestPresentedSnapshot?.preeditGeometry?.text, "旧PTY预编辑")

        let countBeforeReplace = backend.submittedPreeditRecords.count

        // Simulate TerminalSessionEventHandler.swift:375 -> 174 on background parserQueue:
        // suspendRenderAccess() IMMEDIATELY followed by authorizeRenderAccess() before main queue drains!
        let bgDone = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            stateGuard.suspendRenderAccess()
            stateGuard.resetParserState()
            var bytes = Array("\u{1B}[2J\u{1B}[HNEW_PTY_LINE".utf8)[...]
            while !bytes.isEmpty {
                let consumed = stateGuard.feed(bytes)
                bytes = bytes.dropFirst(consumed)
            }
            stateGuard.authorizeRenderAccess()
            bgDone.signal()
        }
        XCTAssertEqual(bgDone.wait(timeout: .now() + 5), .success)

        // Pump render thread BEFORE main queue drains: even an early frame of the new PTY
        // must never render stale IME preedit from the replaced PTY!
        clock.advance(by: .milliseconds(20))
        pumpRenderThread(thread, clock: clock, tickIndex: &tickIndex)

        // Now drain main queue (late detach callback runs AFTER new layer already exists).
        drainMainQueue()

        XCTAssertNil(view.presentationState.interaction.ime, "PTY replacement must clear IME even when late detach skips")
        XCTAssertNil(view.presentationState.interaction.hoveredLink)
        XCTAssertEqual(view.presentationState.transform.subrowOffset, 0)
        XCTAssertEqual(view.currentSearchSummary.status, .cleared)
        XCTAssertTrue(view.presentationState.interaction.isFocused, "View focus must survive PTY replacement")

        // Pump once more and verify ALL post-replacement submissions and final snapshot have zero stale preedit.
        clock.advance(by: .milliseconds(20))
        pumpRenderThread(thread, clock: clock, tickIndex: &tickIndex)
        drainMainQueue()

        let postReplaceSubmissions = Array(backend.submittedPreeditRecords.dropFirst(countBeforeReplace))
        XCTAssertFalse(postReplaceSubmissions.isEmpty)
        XCTAssertTrue(
            postReplaceSubmissions.allSatisfy { $0.preeditText == nil },
            "No frame after PTY replacement may carry stale IME preedit: \(postReplaceSubmissions)"
        )
        XCTAssertNil(view.latestPresentedSnapshot?.preeditGeometry)
    }

    // MARK: - 05C-A Leftover #2: Monotonic Layer Tokens Survive Memory Address Reuse

    func testMetalLayerSwapUsesMonotonicTokensAndSurvivesAddressReuse() throws {
        let device = try requireDevice()
        let clock = TestTerminalRenderClock()
        let renderer = try TerminalMetalRenderer(device: device, maxInFlightFrames: 3, clock: clock)
        let thread = TerminalWindowRenderThread(name: "test.05cd.addr.reuse", clock: clock, gpuBackend: renderer)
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

        let guardA = TerminalStateGuard(options: .init(cols: 20, rows: 4))
        let guardB = TerminalStateGuard(options: .init(cols: 20, rows: 4))
        feed("\u{1B}[48;2;20;180;40m\u{1B}[2J\u{1B}[HGREEN_A", into: guardA)
        feed("\u{1B}[48;2;20;40;220m\u{1B}[2J\u{1B}[HBLUE_B", into: guardB)
        let sourceA = TerminalRenderSource(state: guardA)
        let sourceB = TerminalRenderSource(state: guardB)

        view.bind(to: sourceA)
        var seenRevokedAddresses: Set<UInt> = []
        var reusedAddressCount = 0
        var lastLayerID: UInt64 = view.layerSwapDriver.activeLayerID

        // Cycle binds inside autoreleasepool so freed CAMetalLayer addresses return to libmalloc's
        // magazine and get reused by freshly allocated layers.
        for step in 1...200 {
            var activeAddr: UInt = 0
            var activeID: UInt64 = 0
            var activeEligible = false
            var installedMatchesActive = false
            autoreleasepool {
                if let prev = view.currentMetalLayer {
                    seenRevokedAddresses.insert(UInt(bitPattern: Unmanaged.passUnretained(prev).toOpaque()))
                }
                let nextSource = (step % 2 == 0) ? sourceA : sourceB
                view.bind(to: nextSource)
                if let fresh = view.currentMetalLayer {
                    activeAddr = UInt(bitPattern: Unmanaged.passUnretained(fresh).toOpaque())
                    activeID = view.layerSwapDriver.layerID(for: fresh)
                    activeEligible = view.layerSwapDriver.isMetalLayerEligible(fresh)
                    installedMatchesActive = view.subviews.contains(where: { $0.layer === fresh })
                }
                CATransaction.flush()
            }
            XCTAssertGreaterThan(activeID, lastLayerID, "Layer token must strictly increase at step \(step)")
            lastLayerID = activeID
            if seenRevokedAddresses.contains(activeAddr) {
                reusedAddressCount += 1
                XCTAssertTrue(activeEligible, "Fresh layer reusing freed address 0x\(String(activeAddr, radix: 16)) must remain eligible")
                XCTAssertTrue(installedMatchesActive, "Fresh layer reusing freed address must install in view (no black screen)")
            } else {
                XCTAssertTrue(activeEligible)
                XCTAssertTrue(installedMatchesActive)
            }
        }

        XCTAssertGreaterThan(reusedAddressCount, 0, "Test must observe at least one real CAMetalLayer heap address reuse on macOS")

        // Verify the final layer (after address reuse) still renders real non-black pixels.
        var tickIndex: UInt64 = 0
        pumpRenderThread(thread, clock: clock, tickIndex: &tickIndex)
        let capture = try XCTUnwrap(try captureOffscreenSync(from: view))
        var coloredPixels = 0
        capture.bgraPixels.withUnsafeBytes { raw in
            guard let ptr = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            for i in 0..<(raw.count / 4) {
                if Int(ptr[i * 4]) > 100 || Int(ptr[i * 4 + 1]) > 100 || Int(ptr[i * 4 + 2]) > 100 {
                    coloredPixels += 1
                }
            }
        }
        XCTAssertGreaterThan(coloredPixels, 200, "Rendered layer after address reuse must produce non-black pixels")
    }
}
#endif
