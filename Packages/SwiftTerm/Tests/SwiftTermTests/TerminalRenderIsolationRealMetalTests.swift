#if canImport(Metal) && canImport(QuartzCore)
import CoreGraphics
import Foundation
import Metal
import QuartzCore
import XCTest
import os
@testable import SwiftTerm

final class TerminalRenderIsolationRealMetalTests: XCTestCase {

    // MARK: - Helpers (Real Metal, Zero FakeGPUBackend, Zero .headless, Zero Sleep)

    private struct CapturedMetalFrame: Sendable { let token: TerminalSubmissionToken; let layerObjectID: ObjectIdentifier?; let rowCount: Int; let bgraPixels: Data }
    private struct TextureReadbackBox: @unchecked Sendable { let texture: MTLTexture; let layerObjectID: ObjectIdentifier }

    private final class ObservingRealMetalBackend: TerminalSurfaceScopedGPUBackend, @unchecked Sendable {
        private struct State: Sendable {
            var completed: [CapturedMetalFrame] = []; var submitted: [TerminalSubmissionToken] = []
            var waiter: (@Sendable (CapturedMetalFrame) -> Void)?
        }
        let inner: TerminalMetalRenderer
        private let state = OSAllocatedUnfairLock(initialState: State())
        init(_ inner: TerminalMetalRenderer) { self.inner = inner }

        var deviceGeneration: UInt64 { inner.deviceGeneration }
        var inFlightCount: Int { inner.inFlightCount }
        var maxInFlightFrames: Int { inner.maxInFlightFrames }
        var glyphAtlasBytes: Int { inner.glyphAtlasBytes }
        var imageTextureBytes: Int { inner.imageTextureBytes }
        func inFlightCount(forSurfaceID id: UInt64) -> Int { inner.inFlightCount(forSurfaceID: id) }
        func completedFramesSnapshot() -> [CapturedMetalFrame] { state.withLock { $0.completed } }
        func submittedTokensSnapshot() -> [TerminalSubmissionToken] { state.withLock { $0.submitted } }
        func setFrameCompletedObserver(_ fn: (@Sendable (CapturedMetalFrame) -> Void)?) { state.withLock { $0.waiter = fn } }
        func prepareResources(for scene: TerminalRenderScene) -> TerminalResourcePrepareResult { inner.prepareResources(for: scene) }
        func invalidateDeviceResources() -> UInt64 { inner.invalidateDeviceResources() }
        func invalidateSessionResources(sessionID: UInt64) { inner.invalidateSessionResources(sessionID: sessionID) }
        func captureOffscreen(scene: TerminalRenderScene, cursorBlinkOn: Bool) throws -> TerminalOffscreenCaptureResult { try inner.captureOffscreen(scene: scene, cursorBlinkOn: cursorBlinkOn) }
        func captureOffscreenAsync(scene: TerminalRenderScene, cursorBlinkOn: Bool, completion: @escaping @Sendable (Result<TerminalOffscreenCaptureResult, Error>) -> Void) { inner.captureOffscreenAsync(scene: scene, cursorBlinkOn: cursorBlinkOn, completion: completion) }
        func registerSurfaceWakeHandler(surfaceID: UInt64, activeSessionID: @escaping @Sendable () -> UInt64, onAsyncImageReady: @escaping @Sendable () -> Void) { inner.registerSurfaceWakeHandler(surfaceID: surfaceID, activeSessionID: activeSessionID, onAsyncImageReady: onAsyncImageReady) }
        func registerDeviceInvalidationHandler(surfaceID: UInt64, onDeviceInvalidated: @escaping @Sendable (UInt64) -> Void) { inner.registerDeviceInvalidationHandler(surfaceID: surfaceID, onDeviceInvalidated: onDeviceInvalidated) }
        func registerSurfacePreCommitGate(surfaceID: UInt64, gate: @escaping @Sendable (TerminalSubmissionToken, TerminalGPURenderTarget) -> Bool) { inner.registerSurfacePreCommitGate(surfaceID: surfaceID, gate: gate) }
        func unregisterSurfaceWakeHandler(surfaceID: UInt64) { inner.unregisterSurfaceWakeHandler(surfaceID: surfaceID) }

        func submit(scene: TerminalRenderScene, cursorBlinkOn: Bool, token: TerminalSubmissionToken, correlation: TerminalPresentationCorrelation, target: TerminalGPURenderTarget, onComplete: @escaping @Sendable (TerminalGPUCompletionEvent) -> Void, onPresented: @escaping @Sendable (TerminalGPUPresentedEvent) -> Void) -> TerminalGPUSubmissionOutcome {
            submit(surfaceID: token.sessionID, scene: scene, cursorBlinkOn: cursorBlinkOn, token: token, correlation: correlation, target: target, onComplete: onComplete, onPresented: onPresented, onNonScreenComplete: { _ in })
        }
        func submit(surfaceID: UInt64, scene: TerminalRenderScene, cursorBlinkOn: Bool, token: TerminalSubmissionToken, correlation: TerminalPresentationCorrelation, target: TerminalGPURenderTarget, onComplete: @escaping @Sendable (TerminalGPUCompletionEvent) -> Void, onPresented: @escaping @Sendable (TerminalGPUPresentedEvent) -> Void) -> TerminalGPUSubmissionOutcome {
            submit(surfaceID: surfaceID, scene: scene, cursorBlinkOn: cursorBlinkOn, token: token, correlation: correlation, target: target, onComplete: onComplete, onPresented: onPresented, onNonScreenComplete: { _ in })
        }
        func submit(
            surfaceID: UInt64, scene: TerminalRenderScene, cursorBlinkOn: Bool, token: TerminalSubmissionToken,
            correlation: TerminalPresentationCorrelation, target: TerminalGPURenderTarget,
            onComplete: @escaping @Sendable (TerminalGPUCompletionEvent) -> Void,
            onPresented: @escaping @Sendable (TerminalGPUPresentedEvent) -> Void,
            onNonScreenComplete: @escaping @Sendable (TerminalGPUNonScreenCompletionEvent) -> Void
        ) -> TerminalGPUSubmissionOutcome {
            let readback: TextureReadbackBox? = {
                if case .metalDrawable(let box) = target { return TextureReadbackBox(texture: box.drawable.texture, layerObjectID: ObjectIdentifier(box.drawable.layer)) }
                return nil
            }()
            let rowCount = scene.rows.count; let stateRef = state
            let outcome = inner.submit(
                surfaceID: surfaceID, scene: scene, cursorBlinkOn: cursorBlinkOn, token: token, correlation: correlation, target: target,
                onComplete: { event in
                    onComplete(event)
                    guard event.succeeded, let rb = readback else { return }
                    let captured = CapturedMetalFrame(token: event.token, layerObjectID: rb.layerObjectID, rowCount: rowCount, bgraPixels: TerminalRenderIsolationRealMetalTests.readBGRA(from: rb.texture))
                    let cb = stateRef.withLock { s -> (@Sendable (CapturedMetalFrame) -> Void)? in s.completed.append(captured); return s.waiter }
                    cb?(captured)
                },
                onPresented: onPresented, onNonScreenComplete: onNonScreenComplete
            )
            if case .submitted(let tok) = outcome { state.withLock { $0.submitted.append(tok) } }
            return outcome
        }
    }

    private final class MidCopyRebindFrameProvider: TerminalFrameProviding, @unchecked Sendable {
        private struct HookState: Sendable { var onCopy: (@Sendable () -> Void)? }
        let inner: TerminalRenderSource
        private let hook: OSAllocatedUnfairLock<HookState>
        init(inner: TerminalRenderSource, onMidCopy: @escaping @Sendable () -> Void) {
            self.inner = inner; self.hook = OSAllocatedUnfairLock(initialState: HookState(onCopy: onMidCopy))
        }
        var sourceID: UInt64 { inner.sourceID }
        func bind(to invalidation: TerminalRenderInvalidation) -> TerminalRenderBinding { inner.bind(to: invalidation) }
        func copyFrame(into frame: inout TerminalRenderFrame, onLock: () -> Void, onUnlock: () -> Void) -> Bool {
            let changed = inner.copyFrame(into: &frame, onLock: onLock, onUnlock: onUnlock)
            let cb = hook.withLock { s -> (@Sendable () -> Void)? in let f = s.onCopy; s.onCopy = nil; return f }
            cb?()
            return changed
        }
    }

    private struct FrameWaiterState: Sendable { var sessionID: UInt64 = 0; var requiredLayerID: ObjectIdentifier?; var matched: CapturedMetalFrame?; var sem: DispatchSemaphore? }
    private func requireDevice() throws -> MTLDevice { guard let d = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device unavailable") }; return d }

    private static func readBGRA(from texture: MTLTexture) -> Data {
        let w = texture.width; let h = texture.height; let bpr = w * 4
        var data = Data(count: bpr * h)
        data.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return }
            texture.getBytes(base, bytesPerRow: bpr, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
        }
        return data
    }

    private func feed(_ text: String, into state: TerminalStateGuard) {
        var input = Array(text.utf8)[...]; while !input.isEmpty { let n = state.feed(input); XCTAssertGreaterThan(n, 0); input = input.dropFirst(n) }
    }

    private func makeReadbackLayer(device: MTLDevice, size: CGSize) -> (container: CALayer, layer: CAMetalLayer) {
        let container = CALayer(); container.frame = CGRect(origin: .zero, size: size)
        let layer = CAMetalLayer()
        layer.device = device; layer.pixelFormat = .bgra8Unorm_srgb; layer.framebufferOnly = false
        layer.maximumDrawableCount = 3; layer.allowsNextDrawableTimeout = true; layer.presentsWithTransaction = false
        layer.isOpaque = true; layer.colorspace = CGColorSpace(name: CGColorSpace.sRGB); layer.contentsScale = 1.0
        layer.frame = CGRect(origin: .zero, size: size); layer.drawableSize = size
        #if os(macOS)
        layer.displaySyncEnabled = false; layer.wantsExtendedDynamicRangeContent = false
        #endif
        container.addSublayer(layer)
        return (container, layer)
    }

    private func makePresentation(cols: Int, rows: Int, drawableSize: TerminalPixelSize) -> TerminalPresentationState {
        var pres = TerminalRenderFixtureBuilder.makePresentation(cols: cols, rows: rows, scale: 1.0)
        pres.layout.layout.drawableSize = drawableSize; pres.transform.drawableSize = drawableSize
        pres.appearance.defaultBackground = TerminalFrameColor(red: 0, green: 0, blue: 0)
        pres.appearance.clearsDefaultBackground = false
        return pres
    }

    private func countSessionPixels(bgra: Data, expectRed: Bool) -> (correct: Int, wrong: Int) {
        var correct = 0; var wrong = 0
        bgra.withUnsafeBytes { raw in
            guard let ptr = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            for i in 0..<(raw.count / 4) {
                let b = Int(ptr[i * 4]); let r = Int(ptr[i * 4 + 2])
                if expectRed { if b > r + 20 { wrong += 1 }; if r > b + 40 { correct += 1 } }
                else { if r > b + 20 { wrong += 1 }; if b > r + 40 { correct += 1 } }
            }
        }
        return (correct, wrong)
    }

    private func fillANSI(_ label: String, isRed: Bool) -> String {
        let pad = label.padding(toLength: 16, withPad: " ", startingAt: 0)
        return "\u{1B}[H\(isRed ? "\u{1B}[48;2;235;24;24m\u{1B}[38;2;255;235;180m" : "\u{1B}[48;2;24;24;235m\u{1B}[38;2;180;235;255m")\(pad)\r\n\(pad)"
    }

    // MARK: - 1. All 4 B4 Counterexamples End-to-End (Real Metal + Physical Layer Swap)

    func testAllFourB4CounterexamplesEndToEnd() throws {
        let device = try requireDevice()
        let realRenderer = try TerminalMetalRenderer(device: device, maxInFlightFrames: 3)
        let backend = ObservingRealMetalBackend(realRenderer)
        let clock = TestTerminalRenderClock()
        let pixelSize = TerminalPixelSize(width: 128, height: 40)
        let redLinear = MetalColorSpace.linearColor(from: TerminalFrameColor(red: 60395, green: 6168, blue: 6168))
        let blueLinear = MetalColorSpace.linearColor(from: TerminalFrameColor(red: 6168, green: 6168, blue: 60395))

        let (_, initialLayer) = makeReadbackLayer(device: device, size: CGSize(width: 128, height: 40))
        let swapDriver = TerminalMetalLayerSwapDriver(initialLayer: initialLayer)
        let isolator = TerminalCrossSessionLayerIsolator(driver: swapDriver)
        let drawableSource = TerminalIsolatedMetalLayerDrawableSource(swapDriver: swapDriver, isolator: isolator)
        let pres = makePresentation(cols: 16, rows: 2, drawableSize: pixelSize)
        let surface = TerminalRenderSurface(
            rowModel: TerminalRowModel(), gpuBackend: backend, scheduler: TerminalFrameScheduler(clock: clock),
            presentation: pres, policy: TerminalSurfacePolicyState(drawableSize: pixelSize), layerIsolator: isolator
        )
        defer { surface.invalidate() }

        let guardA = TerminalStateGuard(options: .init(cols: 16, rows: 2))
        let guardB = TerminalStateGuard(options: .init(cols: 16, rows: 2))
        feed(fillANSI("SESSION-A", isRed: true), into: guardA)
        let sourceA = TerminalRenderSource(state: guardA); let sourceB = TerminalRenderSource(state: guardB)

        func awaitCompletedCount(_ targetCount: Int) throws -> CapturedMetalFrame {
            let sem = DispatchSemaphore(value: 0)
            let hit = OSAllocatedUnfairLock<CapturedMetalFrame?>(initialState: nil)
            backend.setFrameCompletedObserver { frame in
                if backend.completedFramesSnapshot().count >= targetCount { hit.withLock { if $0 == nil { $0 = frame; sem.signal() } } }
            }
            if backend.completedFramesSnapshot().count >= targetCount {
                backend.setFrameCompletedObserver(nil); return backend.completedFramesSnapshot()[targetCount - 1]
            }
            XCTAssertEqual(sem.wait(timeout: .now() + 5), .success); backend.setFrameCompletedObserver(nil)
            return try XCTUnwrap(hit.withLock { $0 } ?? backend.completedFramesSnapshot().last)
        }

        func renderImmediateOrCadence(tickIndex: UInt64) -> TerminalSurfaceTickOutcome {
            let out = surface.renderImmediateIfNeeded(drawableSource: drawableSource, at: clock.now)
            if out.submissionOutcome != nil { return out }
            let tick = TerminalDisplayCadenceTick(timestamp: clock.mediaTime, targetTimestamp: clock.mediaTime + 1.0 / 60.0, duration: 1.0 / 60.0, tickIndex: tickIndex)
            return surface.renderCadenceTick(tick: tick, drawableSource: drawableSource, at: clock.now)
        }

        let imgA = TerminalImageResource(
            key: ImageResourceKey(sourceGeneration: 1, resourceID: 99, revision: 1),
            payload: .rgba(bytes: Data(repeating: 255, count: 64), width: 4, height: 4), pixelWidth: 4, pixelHeight: 4
        )
        _ = realRenderer.imageCache.prepareTexture(for: imgA, sessionID: sourceA.sourceID)
        XCTAssertTrue(realRenderer.imageCache.containsCachedTexture(for: imgA.key, sessionID: sourceA.sourceID))

        surface.bind(to: sourceA, clearColor: redLinear)
        guard case .submitted(let tokA) = surface.renderImmediateIfNeeded(drawableSource: drawableSource, at: clock.now).submissionOutcome else { return XCTFail("Expected A submit") }
        XCTAssertEqual(tokA.sessionID, sourceA.sourceID)
        let pxA = countSessionPixels(bgra: try awaitCompletedCount(1).bgraPixels, expectRed: true)
        XCTAssertEqual(pxA.wrong, 0); XCTAssertGreaterThan(pxA.correct, 1000)

        // Counterexamples 1 & 3: A -> B -> B before drain while B is in DEC 2026 (copyFrame == false).
        feed("\u{1B}[?2026h" + fillANSI("PENDING-B", isRed: false), into: guardB)
        let layerBeforeAB = try XCTUnwrap(swapDriver.currentMetalLayer)
        surface.bind(to: sourceB, clearColor: blueLinear); surface.bind(to: sourceB, clearColor: blueLinear)
        XCTAssertTrue(layerBeforeAB.isHidden && layerBeforeAB.opacity == 0 && layerBeforeAB.superlayer == nil); XCTAssertNil(surface.latestPresentedSnapshot)

        clock.advance(by: .milliseconds(20))
        guard case .submitted(let tokB) = surface.renderImmediateIfNeeded(drawableSource: drawableSource, at: clock.now).submissionOutcome else { return XCTFail("Expected B clear submit") }
        XCTAssertEqual(tokB.sessionID, sourceB.sourceID)
        XCTAssertFalse(realRenderer.imageCache.containsCachedTexture(for: imgA.key, sessionID: sourceA.sourceID))
        let frameBClear = try awaitCompletedCount(2)
        XCTAssertEqual(frameBClear.rowCount, 0)
        let pxBClear = countSessionPixels(bgra: frameBClear.bgraPixels, expectRed: false)
        XCTAssertEqual(pxBClear.wrong, 0); XCTAssertGreaterThan(pxBClear.correct, 1000); XCTAssertNil(surface.latestPresentedSnapshot)

        feed("\u{1B}[?2026l", into: guardB); clock.advance(by: .milliseconds(20))
        guard case .submitted = renderImmediateOrCadence(tickIndex: 1).submissionOutcome else { return XCTFail("Expected B content submit") }
        let frameBContent = try awaitCompletedCount(3)
        XCTAssertGreaterThan(frameBContent.rowCount, 0)
        XCTAssertEqual(countSessionPixels(bgra: frameBContent.bgraPixels, expectRed: false).wrong, 0)

        // Counterexample 2: Rebind A -> B MID-copyFrame -> copy wiped, ZERO A scene built/submitted.
        let hookedA = MidCopyRebindFrameProvider(inner: sourceA) { surface.bind(to: sourceB, clearColor: blueLinear) }
        surface.bind(to: hookedA, clearColor: redLinear)
        feed(fillANSI("MIDCOPY-A", isRed: true), into: guardA); clock.advance(by: .milliseconds(20))
        let submitsBeforeMid = backend.submittedTokensSnapshot().count
        XCTAssertNil(surface.renderImmediateIfNeeded(drawableSource: drawableSource, at: clock.now).submissionOutcome)
        XCTAssertEqual(backend.submittedTokensSnapshot().count, submitsBeforeMid); XCTAssertNil(surface.latestPresentedSnapshot)

        clock.advance(by: .milliseconds(20))
        guard case .submitted(let tokPostMid) = renderImmediateOrCadence(tickIndex: 2).submissionOutcome else { return XCTFail("Expected B submit after mid-copy rebind") }
        XCTAssertEqual(tokPostMid.sessionID, sourceB.sourceID)
        XCTAssertEqual(countSessionPixels(bgra: try awaitCompletedCount(4).bgraPixels, expectRed: false).wrong, 0)

        // Counterexample 4: Stale acquired drawable + physical layer revocation + pre-commit gate rejection.
        let detachedLayerB = try XCTUnwrap(swapDriver.currentMetalLayer)
        let staleDrawableB = try XCTUnwrap(detachedLayerB.nextDrawable())
        let staleTokenB = TerminalSubmissionToken(
            sessionID: sourceB.sourceID, surfaceGeneration: surface.activeGenerations.surfaceGeneration,
            deviceGeneration: realRenderer.deviceGeneration, bindingGeneration: surface.activeGenerations.bindingGeneration,
            sceneRevision: 999, submissionID: 999
        )
        surface.bind(to: sourceA, clearColor: redLinear)
        XCTAssertTrue(detachedLayerB.isHidden && detachedLayerB.opacity == 0 && detachedLayerB.superlayer == nil)
        XCTAssertFalse(swapDriver.isMetalLayerEligible(detachedLayerB))
        let staleScene = makeTerminalCrossSessionClearScene(
            context: TerminalCapturedFrameContext(sourceID: sourceB.sourceID, bindingGeneration: staleTokenB.bindingGeneration, surfaceGeneration: staleTokenB.surfaceGeneration, deviceGeneration: staleTokenB.deviceGeneration, isCrossSessionClear: true),
            sceneRevision: 999, drawableSize: pixelSize, presentation: pres, clearColorOverride: blueLinear
        )
        let rejected = realRenderer.submit(
            surfaceID: surface.surfaceID, scene: staleScene, cursorBlinkOn: false, token: staleTokenB,
            correlation: TerminalPresentationCorrelation(submissionID: 999, sourceID: sourceB.sourceID),
            target: .metalDrawable(TerminalMetalDrawableBox(staleDrawableB)),
            onComplete: { _ in }, onPresented: { _ in }, onNonScreenComplete: { _ in }
        )
        guard case .skipped(reason: .staleSession) = rejected else { return XCTFail("Expected .skipped(.staleSession), got \(rejected)") }
    }

    // MARK: - 2. Real Metal 100 Cross-Session Migrations & Window Moves (0 Wrong-Session Pixels)

    func testRealMetal100CrossSessionMigrationsAndWindowMovesZeroWrongSessionPixels() throws {
        let device = try requireDevice()
        let backend1 = ObservingRealMetalBackend(try TerminalMetalRenderer(device: device, maxInFlightFrames: 3))
        let backend2 = ObservingRealMetalBackend(try TerminalMetalRenderer(device: device, maxInFlightFrames: 3))
        let delayQueue = try XCTUnwrap(device.makeCommandQueue())
        let sharedEvent = try XCTUnwrap(device.makeSharedEvent())
        var eventCounter: UInt64 = 0; var tickIndex: UInt64 = 1

        let clock = TestTerminalRenderClock()
        let pixelSize = TerminalPixelSize(width: 128, height: 40)
        let redLinear = MetalColorSpace.linearColor(from: TerminalFrameColor(red: 60395, green: 6168, blue: 6168))
        let blueLinear = MetalColorSpace.linearColor(from: TerminalFrameColor(red: 6168, green: 6168, blue: 60395))

        let (container, initialLayer) = makeReadbackLayer(device: device, size: CGSize(width: 128, height: 40))
        let swapDriver = TerminalMetalLayerSwapDriver(initialLayer: initialLayer, containerLayer: container)
        let isolator = TerminalCrossSessionLayerIsolator(driver: swapDriver)
        let drawableSource = TerminalIsolatedMetalLayerDrawableSource(swapDriver: swapDriver, isolator: isolator)
        let pres = makePresentation(cols: 16, rows: 2, drawableSize: pixelSize)

        let window1 = TerminalWindowRenderThread(name: "test.iso.window1", clock: clock, gpuBackend: backend1)
        let window2 = TerminalWindowRenderThread(name: "test.iso.window2", clock: clock, gpuBackend: backend2)
        defer { window1.invalidate(); window2.invalidate() }
        let installSem = DispatchSemaphore(value: 0)
        window1.installCadenceClock(factory: { FakeTerminalDisplayCadenceClock() }, completion: { installSem.signal() })
        window2.installCadenceClock(factory: { FakeTerminalDisplayCadenceClock() }, completion: { installSem.signal() })
        XCTAssertEqual(installSem.wait(timeout: .now() + 5), .success); XCTAssertEqual(installSem.wait(timeout: .now() + 5), .success)

        let surface = TerminalRenderSurface(
            rowModel: TerminalRowModel(), gpuBackend: backend1, scheduler: TerminalFrameScheduler(clock: clock),
            presentation: pres, policy: TerminalSurfacePolicyState(drawableSize: pixelSize), layerIsolator: isolator
        )
        defer { surface.invalidate() }

        let guardA = TerminalStateGuard(options: .init(cols: 16, rows: 2))
        let guardB = TerminalStateGuard(options: .init(cols: 16, rows: 2))
        feed(fillANSI("SESSION-A-000", isRed: true), into: guardA); feed(fillANSI("SESSION-B-000", isRed: false), into: guardB)
        let sourceA = TerminalRenderSource(state: guardA); let sourceB = TerminalRenderSource(state: guardB)

        let attachSem = DispatchSemaphore(value: 0)
        window1.attachPane(surface: surface, drawableSource: drawableSource) { attachSem.signal() }
        XCTAssertEqual(attachSem.wait(timeout: .now() + 5), .success)

        let waiterLock = OSAllocatedUnfairLock(initialState: FrameWaiterState())
        let handleCompleted: @Sendable (CapturedMetalFrame) -> Void = { frame in
            let sem = waiterLock.withLock { s -> DispatchSemaphore? in
                guard let sem = s.sem, s.matched == nil, s.sessionID == frame.token.sessionID,
                      s.requiredLayerID == nil || s.requiredLayerID == frame.layerObjectID else { return nil }
                s.matched = frame; return sem
            }
            sem?.signal()
        }
        backend1.setFrameCompletedObserver(handleCompleted); backend2.setFrameCompletedObserver(handleCompleted)

        func armWaiter(sessionID: UInt64, layerID: ObjectIdentifier?) -> DispatchSemaphore {
            let sem = DispatchSemaphore(value: 0)
            waiterLock.withLock { $0 = FrameWaiterState(sessionID: sessionID, requiredLayerID: layerID, matched: nil, sem: sem) }
            return sem
        }
        func awaitFrame(_ sem: DispatchSemaphore, on win: TerminalWindowRenderThread, label: String) throws -> CapturedMetalFrame {
            win.drainWakeupsSync()
            if !win.isCadenceClockPaused {
                tickIndex &+= 1
                _ = win.deliverCadenceTickSync(TerminalDisplayCadenceTick(timestamp: clock.mediaTime, targetTimestamp: clock.mediaTime + 1.0 / 60.0, duration: 1.0 / 60.0, tickIndex: tickIndex))
            }
            XCTAssertEqual(sem.wait(timeout: .now() + 5), .success, "Timeout awaiting real Metal frame: \(label)")
            return try XCTUnwrap(waiterLock.withLock { let m = $0.matched; $0 = FrameWaiterState(); return m })
        }

        let initSem = armWaiter(sessionID: sourceA.sourceID, layerID: nil)
        surface.bind(to: sourceA, clearColor: redLinear)
        XCTAssertEqual(countSessionPixels(bgra: try awaitFrame(initSem, on: window1, label: "initA").bgraPixels, expectRed: true).wrong, 0)

        var activeWindow = window1; var totalWrongPixels = 0; var totalVerifiedFrames = 0
        for step in 1...100 {
            let targetIsRed = (step % 2 == 0)
            let targetSource = targetIsRed ? sourceA : sourceB; let targetGuard = targetIsRed ? guardA : guardB
            let targetClear = targetIsRed ? redLinear : blueLinear; let oldClear = targetIsRed ? blueLinear : redLinear
            let useDEC2026 = (step % 7 == 0); let useDoubleBind = (step % 5 == 0); let migrateWindow = (step % 4 == 0)

            let oldLayer = try XCTUnwrap(swapDriver.currentMetalLayer)
            var delayedOldDone: DispatchSemaphore?; var releaseEventVal: UInt64 = 0
            if let oldDrawable = oldLayer.nextDrawable(), let delayCB = delayQueue.makeCommandBuffer() {
                eventCounter += 1; releaseEventVal = eventCounter
                let doneSem = DispatchSemaphore(value: 0); delayedOldDone = doneSem
                delayCB.encodeWaitForEvent(sharedEvent, value: releaseEventVal)
                let rp = MTLRenderPassDescriptor()
                rp.colorAttachments[0].texture = oldDrawable.texture; rp.colorAttachments[0].loadAction = .clear; rp.colorAttachments[0].storeAction = .store
                rp.colorAttachments[0].clearColor = MTLClearColor(red: Double(oldClear.r), green: Double(oldClear.g), blue: Double(oldClear.b), alpha: 1)
                if let enc = delayCB.makeRenderCommandEncoder(descriptor: rp) { enc.endEncoding() }
                delayCB.present(oldDrawable); delayCB.addCompletedHandler { _ in doneSem.signal() }; delayCB.commit()
            }

            let text = fillANSI("\(targetIsRed ? "A" : "B")-\(step)", isRed: targetIsRed)
            feed(useDEC2026 ? ("\u{1B}[?2026h" + text) : text, into: targetGuard)
            clock.advance(by: .milliseconds(20))
            let sem1 = armWaiter(sessionID: targetSource.sourceID, layerID: nil)
            surface.bind(to: targetSource, clearColor: targetClear)
            if useDoubleBind { surface.bind(to: targetSource, clearColor: targetClear) }

            let activeLayerNow = try XCTUnwrap(swapDriver.currentMetalLayer)
            XCTAssertTrue(activeLayerNow !== oldLayer && activeLayerNow.superlayer === container)
            XCTAssertTrue(oldLayer.isHidden && oldLayer.opacity == 0 && oldLayer.superlayer == nil)

            let f1 = try awaitFrame(sem1, on: activeWindow, label: "step-\(step)")
            XCTAssertNotEqual(f1.layerObjectID, ObjectIdentifier(oldLayer))
            let px1 = countSessionPixels(bgra: f1.bgraPixels, expectRed: targetIsRed)
            totalWrongPixels += px1.wrong; totalVerifiedFrames += 1
            XCTAssertEqual(px1.wrong, 0, "Step \(step): wrong-session pixels must be 0"); XCTAssertGreaterThan(px1.correct, 1000)

            if useDEC2026 {
                XCTAssertEqual(f1.rowCount, 0); clock.advance(by: .milliseconds(20))
                let sem2 = armWaiter(sessionID: targetSource.sourceID, layerID: ObjectIdentifier(activeLayerNow))
                feed("\u{1B}[?2026l", into: targetGuard)
                let px2 = countSessionPixels(bgra: try awaitFrame(sem2, on: activeWindow, label: "step-\(step)-postDEC").bgraPixels, expectRed: targetIsRed)
                totalWrongPixels += px2.wrong; totalVerifiedFrames += 1
                XCTAssertEqual(px2.wrong, 0); XCTAssertGreaterThan(px2.correct, 1000)
            }

            if migrateWindow {
                let nextWindow = (activeWindow === window1) ? window2 : window1
                clock.advance(by: .milliseconds(20))
                let semMove = armWaiter(sessionID: targetSource.sourceID, layerID: ObjectIdentifier(activeLayerNow))
                let moveDone = DispatchSemaphore(value: 0)
                TerminalWindowRenderThread.movePane(surface: surface, from: activeWindow, to: nextWindow, drawableSource: drawableSource) { moveDone.signal() }
                XCTAssertEqual(moveDone.wait(timeout: .now() + 5), .success); activeWindow = nextWindow
                let pxMove = countSessionPixels(bgra: try awaitFrame(semMove, on: activeWindow, label: "step-\(step)-move").bgraPixels, expectRed: targetIsRed)
                totalWrongPixels += pxMove.wrong; totalVerifiedFrames += 1
                XCTAssertEqual(pxMove.wrong, 0); XCTAssertGreaterThan(pxMove.correct, 1000)
            }

            if let oldDone = delayedOldDone {
                sharedEvent.signaledValue = releaseEventVal
                XCTAssertEqual(oldDone.wait(timeout: .now() + 5), .success)
                XCTAssertTrue(oldLayer.isHidden && oldLayer.superlayer == nil && swapDriver.currentMetalLayer === activeLayerNow)
            }
        }
        XCTAssertEqual(totalWrongPixels, 0); XCTAssertGreaterThanOrEqual(totalVerifiedFrames, 125)
    }

    // MARK: - 3. Real Metal Two TerminalStateGuards Identical Local Kitty ID (0 Cross-Session Leakage)

    func testRealMetalTwoGuardsIdenticalLocalKittyIDAlternatingDrawsZeroLeakage() throws {
        let device = try requireDevice()
        let renderer = try TerminalMetalRenderer(device: device, maxInFlightFrames: 3)
        let guardA = TerminalStateGuard(options: .init(cols: 16, rows: 4)); let guardB = TerminalStateGuard(options: .init(cols: 16, rows: 4))
        let sourceA = TerminalRenderSource(state: guardA); let sourceB = TerminalRenderSource(state: guardB)
        XCTAssertNotEqual(sourceA.sourceID, sourceB.sourceID)

        let redRGBA = Data((0..<(16 * 16)).flatMap { _ in [UInt8(250), UInt8(10), UInt8(10), UInt8(255)] })
        let blueRGBA = Data((0..<(16 * 16)).flatMap { _ in [UInt8(10), UInt8(10), UInt8(250), UInt8(255)] })
        feed("\u{1B}_Ga=T,f=32,s=16,v=16,i=1,p=1,c=4,r=2;\(redRGBA.base64EncodedString())\u{1B}\\", into: guardA)
        feed("\u{1B}_Ga=T,f=32,s=16,v=16,i=1,p=1,c=4,r=2;\(blueRGBA.base64EncodedString())\u{1B}\\", into: guardB)

        var frameA = TerminalRenderFrame(); var frameB = TerminalRenderFrame()
        XCTAssertTrue(sourceA.copyFrame(into: &frameA)); XCTAssertTrue(sourceB.copyFrame(into: &frameB))
        let keyA = try XCTUnwrap(frameA.images.resources.keys.first); let keyB = try XCTUnwrap(frameB.images.resources.keys.first)
        XCTAssertEqual(keyA, ImageResourceKey(sourceGeneration: 1, resourceID: 1, revision: 1)); XCTAssertEqual(keyA, keyB)

        let pres = TerminalRenderFixtureBuilder.makePresentation(cols: 16, rows: 4, scale: 1.0)
        let size = pres.layout.layout.drawableSize
        let sceneA = TerminalRowModel().buildScene(frame: frameA, presentation: pres, sessionID: sourceA.sourceID, bindingGeneration: 1, sceneRevision: 1)
        let sceneB = TerminalRowModel().buildScene(frame: frameB, presentation: pres, sessionID: sourceB.sourceID, bindingGeneration: 1, sceneRevision: 1)
        let (_, layer) = makeReadbackLayer(device: device, size: CGSize(width: size.width, height: size.height))

        func submitAndReadPixels(scene: TerminalRenderScene, subID: UInt64) throws -> Data {
            guard case .ready = renderer.prepareResources(for: scene) else { XCTFail("prepareResources failed"); return Data() }
            return try autoreleasepool {
                let drawable = try XCTUnwrap(layer.nextDrawable())
                let token = TerminalSubmissionToken(sessionID: scene.sessionID, surfaceGeneration: 1, deviceGeneration: renderer.deviceGeneration, bindingGeneration: 1, sceneRevision: scene.revision, submissionID: subID)
                let sem = DispatchSemaphore(value: 0)
                let out = renderer.submit(
                    surfaceID: scene.sessionID, scene: scene, cursorBlinkOn: false, token: token,
                    correlation: TerminalPresentationCorrelation(submissionID: subID, sourceID: scene.sessionID),
                    target: .metalDrawable(TerminalMetalDrawableBox(drawable)),
                    onComplete: { ev in XCTAssertTrue(ev.succeeded); sem.signal() }, onPresented: { _ in }, onNonScreenComplete: { _ in }
                )
                XCTAssertEqual(out, .submitted(token: token)); XCTAssertEqual(sem.wait(timeout: .now() + 5), .success)
                return Self.readBGRA(from: drawable.texture)
            }
        }

        for i in 0..<20 {
            let isA = (i % 2 == 0)
            let stats = countSessionPixels(bgra: try submitAndReadPixels(scene: isA ? sceneA : sceneB, subID: UInt64(i + 1)), expectRed: isA)
            XCTAssertGreaterThan(stats.correct, 200); XCTAssertEqual(stats.wrong, 0)
        }
        renderer.invalidateSessionResources(sessionID: sourceA.sourceID)
        XCTAssertFalse(renderer.imageCache.containsCachedTexture(for: keyA, sessionID: sourceA.sourceID))
        XCTAssertTrue(renderer.imageCache.containsCachedTexture(for: keyB, sessionID: sourceB.sourceID))
        let postB = countSessionPixels(bgra: try submitAndReadPixels(scene: sceneB, subID: 99), expectRed: false)
        XCTAssertGreaterThan(postB.correct, 200); XCTAssertEqual(postB.wrong, 0)
    }

    // MARK: - 4. Renderer Budget Backpressure Propagation (B5)

    func testRendererPrepareResourcesSurfacesImageBudgetBackpressure() throws {
        let device = try requireDevice()
        let renderer = try TerminalMetalRenderer(device: device, imageCacheMaxBytes: 16_384)
        let key1 = ImageResourceKey(sourceGeneration: 1, resourceID: 1, revision: 1)
        let key2 = ImageResourceKey(sourceGeneration: 1, resourceID: 2, revision: 1)
        let res1 = TerminalImageResource(key: key1, payload: .rgba(bytes: Data(repeating: 200, count: 16_384), width: 64, height: 64), pixelWidth: 64, pixelHeight: 64)
        let res2 = TerminalImageResource(key: key2, payload: .rgba(bytes: Data(repeating: 100, count: 16_384), width: 64, height: 64), pixelWidth: 64, pixelHeight: 64)

        guard case .ready(let pinnedTex) = renderer.imageCache.prepareTexture(for: res1, sessionID: 77, pinForInFlight: true) else { return XCTFail("Expected first 16KB texture to pin") }
        let layout = TerminalRenderFixtureBuilder.makePresentation(cols: 8, rows: 2, scale: 1.0).layout.layout
        let scene2 = TerminalRenderScene(
            revision: 1, sessionID: 77, bindingGeneration: 1, contentRevision: 1, layoutRevision: 1, appearanceRevision: 1,
            interactionRevision: 1, transformRevision: 1, layout: layout, clearColor: .black, clearsDefaultBackground: false,
            rows: [], imageResources: [key2: res2], presentedSnapshot: TerminalPresentedSnapshot(sessionID: 77, bindingGeneration: 1, sceneRevision: 1, layout: layout)
        )
        XCTAssertEqual(renderer.prepareResources(for: scene2), .retryableFailure(reason: .imageMemoryBudgetExhausted))
        XCTAssertLessThanOrEqual(renderer.imageTextureBytes, 16_384)

        renderer.imageCache.unpin(keys: [pinnedTex.cacheKey])
        guard case .ready = renderer.prepareResources(for: scene2) else { return XCTFail("Expected recovery after unpin") }
    }
}
#endif
