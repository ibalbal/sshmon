import Foundation
import XCTest
import os
#if canImport(Metal)
import Metal
#endif
@testable import SwiftTerm

final class TerminalRenderIntegrationThreadAndFairnessTests: XCTestCase {
    // MARK: - Tech #1: Three-Thread Isolation & Per-Window Render Thread

    func testThreeThreadIsolationAndTwoWindowsWithThreePanes() async throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("Metal device unavailable in test environment")
        }
        let mainTID = RealTerminalParserDriver.currentThreadID()
        let renderer1 = try TerminalMetalRenderer(device: device)
        let backend1 = ObservingMetalGPUBackend(renderer: renderer1)
        let renderer2 = try TerminalMetalRenderer(device: device)
        let backend2 = ObservingMetalGPUBackend(renderer: renderer2)

        let window1 = TerminalWindowRenderThread(name: "test.window.1", gpuBackend: backend1, cadenceClockFactory: { FakeTerminalDisplayCadenceClock() })
        let window2 = TerminalWindowRenderThread(name: "test.window.2", gpuBackend: backend2, cadenceClockFactory: { FakeTerminalDisplayCadenceClock() })
        defer { window1.invalidate(); window2.invalidate() }

        let presentation = TerminalRenderFixtureBuilder.makePresentation(cols: 40, rows: 12, scale: 2.0)
        let policy = TerminalSurfacePolicyState(drawableSize: presentation.transform.drawableSize)

        let drivers = (0..<4).map {
            RealTerminalParserDriver(options: TerminalOptions(cols: 40, rows: 12, scrollback: 200), label: "test.parser.\($0)")
        }
        defer { drivers.forEach { $0.close() } }

        let rowModels = (0..<4).map { _ in ThreadRecordingRowModel() }
        let sources = (0..<4).map { _ in FakeTerminalDrawableSource(size: presentation.transform.drawableSize, maximumDrawableCount: 3) }
        var surfaces: [TerminalRenderSurface] = []
        for i in 0..<4 {
            let backend = i < 3 ? backend1 : backend2
            let surface = TerminalRenderSurface(rowModel: rowModels[i], gpuBackend: backend, presentation: presentation, policy: policy)
            surface.bind(to: drivers[i].source)
            surfaces.append(surface)
            if i < 3 { window1.attachPane(surface: surface, drawableSource: sources[i]) }
            else { window2.attachPane(surface: surface, drawableSource: sources[i]) }
        }
        defer { surfaces.forEach { $0.invalidate() } }

        for i in 0..<4 { await drivers[i].feedAsync("pane-\(i) hello world\r\n") }
        window1.drainWakeupsSync()
        window2.drainWakeupsSync()

        let tick1 = TerminalDisplayCadenceTick(timestamp: 1.0, targetTimestamp: 1.008, duration: 0.008, tickIndex: 1)
        _ = window1.deliverCadenceTickSync(tick1)
        _ = window2.deliverCadenceTickSync(tick1)

        let ok1 = await backend1.asyncSignal.wait(timeout: 3.0) { backend1.completedEvents.count >= 3 }
        let ok2 = await backend2.asyncSignal.wait(timeout: 3.0) { backend2.completedEvents.count >= 1 }
        XCTAssertTrue(ok1)
        XCTAssertTrue(ok2)

        // B7: Headless GPU targets MUST NOT fabricate positive presentedTime!
        XCTAssertTrue(backend1.presentedEvents.allSatisfy { $0.presentedTime == 0 })
        XCTAssertTrue(backend2.presentedEvents.allSatisfy { $0.presentedTime == 0 })

        for i in 0..<4 {
            XCTAssertFalse(drivers[i].parserSawMainThread)
            XCTAssertFalse(rowModels[i].sawMainThread)
            XCTAssertFalse(rowModels[i].threadIDs.contains(mainTID))
            XCTAssertTrue(drivers[i].parserThreadIDs.isDisjoint(with: rowModels[i].threadIDs))
        }
        XCTAssertFalse(backend1.sawMainThread)
        XCTAssertFalse(backend2.sawMainThread)

        XCTAssertEqual(rowModels[0].threadIDs.count, 1)
        XCTAssertEqual(rowModels[0].threadIDs, rowModels[1].threadIDs)
        XCTAssertEqual(rowModels[1].threadIDs, rowModels[2].threadIDs)
        XCTAssertEqual(rowModels[3].threadIDs.count, 1)
        XCTAssertNotEqual(rowModels[0].threadIDs, rowModels[3].threadIDs)
    }

    @MainActor
    func testMainThreadBlocked200msDoesNotStallRenderAndRenderBlockDoesNotStallMainOrParser() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("Metal device unavailable in test environment")
        }
        let renderer = try TerminalMetalRenderer(device: device)
        let backend = ObservingMetalGPUBackend(renderer: renderer)
        let rowModel = ThreadRecordingRowModel()
        let driver = RealTerminalParserDriver(options: TerminalOptions(cols: 40, rows: 12, scrollback: 500))
        let presentation = TerminalRenderFixtureBuilder.makePresentation(cols: 40, rows: 12, scale: 2.0)
        let policy = TerminalSurfacePolicyState(drawableSize: presentation.transform.drawableSize)
        let surface = TerminalRenderSurface(rowModel: rowModel, gpuBackend: backend, presentation: presentation, policy: policy)
        let window = TerminalWindowRenderThread(name: "test.independence", gpuBackend: backend, cadenceClockFactory: { FakeTerminalDisplayCadenceClock() })
        let drawableSource = FakeTerminalDrawableSource(size: presentation.transform.drawableSize, maximumDrawableCount: 3)
        defer { surface.invalidate(); window.invalidate(); driver.close() }

        surface.bind(to: driver.source)
        window.attachPane(surface: surface, drawableSource: drawableSource)

        // Part A: Deliberately stall main thread for 200ms via timed semaphore (verifying render & parser keep advancing!).
        let mainStallDone = DispatchSemaphore(value: 0)
        let bgWorkDone = DispatchSemaphore(value: 0)
        let stallDriverQueue = DispatchQueue(label: "test.stall.driver")
        stallDriverQueue.async {
            for step in 0..<8 {
                driver.feedSync("main-blocked-line-\(step)\r\n")
                window.drainWakeupsSync()
                let tick = TerminalDisplayCadenceTick(
                    timestamp: Double(step + 1) * 0.016, targetTimestamp: Double(step + 2) * 0.016,
                    duration: 0.016, tickIndex: UInt64(step + 1)
                )
                _ = window.deliverCadenceTickSync(tick)
                _ = backend.presentationLatch.wait(timeout: 2.0) { backend.completedEvents.count >= backend.submissions.count }
            }
            bgWorkDone.signal()
        }
        _ = mainStallDone.wait(timeout: .now() + .milliseconds(200))
        XCTAssertEqual(bgWorkDone.wait(timeout: .now() + .seconds(5)), .success)
        XCTAssertTrue(backend.presentationLatch.wait(timeout: 3.0) { backend.completedEvents.count >= 8 })
        XCTAssertGreaterThanOrEqual(rowModel.buildCount, 8)
        XCTAssertFalse(rowModel.sawMainThread)

        // Part B: Block render thread inside RowModel.buildScene and prove main scroll/selection & parser proceed!
        for i in 0..<40 { driver.feedSync("scroll-history-\(i)\r\n") }
        let enteredShape = DispatchSemaphore(value: 0)
        let releaseShape = DispatchSemaphore(value: 0)
        rowModel.installBlockingGate(entered: enteredShape, release: releaseShape)

        let blockedTickFinished = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            driver.feedSync("trigger-blocked-shape\r\n")
            window.drainWakeupsSync()
            let tick = TerminalDisplayCadenceTick(timestamp: 2.0, targetTimestamp: 2.008, duration: 0.008, tickIndex: 99)
            _ = window.deliverCadenceTickSync(tick)
            blockedTickFinished.signal()
        }
        XCTAssertEqual(enteredShape.wait(timeout: .now() + .seconds(3)), .success)

        let scrolled = driver.guardState.scroll(.lines(-5))
        XCTAssertTrue(scrolled.isUserScrolling)
        driver.guardState.setSelection(TerminalSelectionRange(startRow: 0, startCol: 0, endRow: 0, endCol: 6))
        driver.feedSync("parser-continues-while-render-stalled\r\n")

        releaseShape.signal()
        XCTAssertEqual(blockedTickFinished.wait(timeout: .now() + .seconds(3)), .success)
    }

    // MARK: - Tech #2: Same-Window Three-Pane Fairness (Including Atlas Growth, Scroll & Echo Under Backpressure)

    func testSameWindowThreePaneFairnessUnderPaneAAtlasGrowthAndGPUBackpressure() async throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("Metal device unavailable in test environment")
        }
        let clock = TestTerminalRenderClock()
        let renderer = try TerminalMetalRenderer(
            device: device, maxInFlightFrames: 2, atlasInitialSize: 256, atlasMaxSize: 1024, clock: clock
        )
        let backend = ObservingMetalGPUBackend(renderer: renderer)
        let window = TerminalWindowRenderThread(name: "test.fairness", clock: clock, gpuBackend: backend, cadenceClockFactory: { FakeTerminalDisplayCadenceClock() })
        defer { window.invalidate() }

        let presentation = TerminalRenderFixtureBuilder.makePresentation(cols: 32, rows: 10, scale: 2.0)
        let policy = TerminalSurfacePolicyState(drawableSize: presentation.transform.drawableSize)

        let driverA = RealTerminalParserDriver(options: TerminalOptions(cols: 32, rows: 10, scrollback: 200))
        let driverB = RealTerminalParserDriver(options: TerminalOptions(cols: 32, rows: 10, scrollback: 500))
        let driverC = RealTerminalParserDriver(options: TerminalOptions(cols: 32, rows: 10, scrollback: 200))
        defer { driverA.close(); driverB.close(); driverC.close() }

        let surfaceA = TerminalRenderSurface(rowModel: TerminalRowModel(), gpuBackend: backend, scheduler: TerminalFrameScheduler(clock: clock), presentation: presentation, policy: policy)
        let surfaceB = TerminalRenderSurface(rowModel: TerminalRowModel(), gpuBackend: backend, scheduler: TerminalFrameScheduler(clock: clock), presentation: presentation, policy: policy)
        let surfaceC = TerminalRenderSurface(rowModel: TerminalRowModel(), gpuBackend: backend, scheduler: TerminalFrameScheduler(clock: clock), presentation: presentation, policy: policy)
        defer { surfaceA.invalidate(); surfaceB.invalidate(); surfaceC.invalidate() }

        surfaceA.bind(to: driverA.source)
        surfaceB.bind(to: driverB.source)
        surfaceC.bind(to: driverC.source)
        window.attachPane(surface: surfaceA, drawableSource: FakeTerminalDrawableSource(size: presentation.transform.drawableSize))
        window.attachPane(surface: surfaceB, drawableSource: FakeTerminalDrawableSource(size: presentation.transform.drawableSize))
        window.attachPane(surface: surfaceC, drawableSource: FakeTerminalDrawableSource(size: presentation.transform.drawableSize))

        backend.setInjectedSubmitOverride(.skipped(reason: .inFlightLimitReached), forSurfaceID: surfaceA.surfaceID)
        await driverA.feedAsync("PaneA 中文测试日本語한국어=>!=┌──┐█▀▄\r\n")
        await driverB.feedAsync((0..<30).map { "PaneB-line-\($0)" }.joined(separator: "\r\n"))
        await driverC.feedAsync("PaneC-echo-0\r\n")

        for step in 0..<6 {
            clock.advance(by: .milliseconds(16))
            await driverA.feedAsync("flood-\(step) αβγδεζηθικλμνξοπ\r\n")
            await driverB.feedAsync("scroll-new-\(step)\r\n")
            await driverC.feedAsync("echo-\(step)\r\n")
            window.drainWakeupsSync()
            let tick = TerminalDisplayCadenceTick(
                timestamp: Double(step + 1) * 0.016, targetTimestamp: Double(step + 2) * 0.016,
                duration: 0.016, tickIndex: UInt64(step + 1)
            )
            _ = window.deliverCadenceTickSync(tick)
            _ = await backend.asyncSignal.wait(timeout: 2.0) { backend.completedEvents.count >= backend.submissions.count }
        }

        let bDone = backend.submissions.filter { $0.surfaceID == surfaceB.surfaceID }.count
        let cDone = backend.submissions.filter { $0.surfaceID == surfaceC.surfaceID }.count
        XCTAssertGreaterThanOrEqual(bDone, 5, "Pane B must keep getting render turns under Pane A backpressure")
        XCTAssertGreaterThanOrEqual(cDone, 5, "Pane C must keep getting render turns under Pane A backpressure")

        // Release Pane A backpressure -> Pane A recovers without new output!
        backend.setInjectedSubmitOverride(nil, forSurfaceID: surfaceA.surfaceID)
        surfaceA.invalidation.invalidate(.retry)
        clock.advance(by: .milliseconds(20))
        window.drainWakeupsSync()
        let recoverTick = TerminalDisplayCadenceTick(timestamp: 1.0, targetTimestamp: 1.016, duration: 0.016, tickIndex: 100)
        _ = window.deliverCadenceTickSync(recoverTick)
        let aRecovered = await backend.asyncSignal.wait(timeout: 3.0) {
            backend.completedEvents.contains { $0.token.sessionID == driverA.source.sourceID && $0.succeeded }
        }
        XCTAssertTrue(aRecovered, "Pane A must recover cleanly once GPU backpressure clears")
    }

    // MARK: - Tech #5: DEC 2026, 150ms Timeout, Non-DEC Erase Coalescing & DEC+Resize Crossover

    func testRealPipelineDEC2026TimeoutNonDECEraseAndDECResizeCrossover() async throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("Metal device unavailable in test environment")
        }
        let clock = TestTerminalRenderClock()
        let renderer = try TerminalMetalRenderer(device: device, clock: clock)
        let backend = ObservingMetalGPUBackend(renderer: renderer)
        let driver = RealTerminalParserDriver(options: TerminalOptions(cols: 40, rows: 10, scrollback: 200))
        let presentation = TerminalRenderFixtureBuilder.makePresentation(cols: 40, rows: 10, scale: 2.0)
        let policy = TerminalSurfacePolicyState(drawableSize: presentation.transform.drawableSize)
        let surface = TerminalRenderSurface(
            rowModel: TerminalRowModel(), gpuBackend: backend,
            scheduler: TerminalFrameScheduler(clock: clock), presentation: presentation, policy: policy
        )
        let target = TerminalGPURenderTarget.headless(drawableID: 1, size: presentation.transform.drawableSize)
        defer { surface.invalidate(); driver.close() }

        surface.bind(to: driver.source)
        func stepTick(_ t: CFTimeInterval) -> TerminalSurfaceTickOutcome {
            let tick = TerminalDisplayCadenceTick(timestamp: t, targetTimestamp: t + 0.016, duration: 0.016, tickIndex: UInt64(t * 1000))
            return surface.renderTick(tick: tick, target: target, at: clock.now)
        }

        await driver.feedAsync("INITIAL-CONTENT\r\n")
        _ = stepTick(0.1)
        let initDone = await backend.asyncSignal.wait(timeout: 3.0) { backend.completedEvents.count >= 1 }
        XCTAssertTrue(initDone)
        let submissionsBeforeDEC = backend.submissions.count

        // 1. Cross-slice DEC 2026 clear + partial write -> ZERO intermediate blank submissions!
        await driver.feedAsync("\u{1b}[?2026h\u{1b}[2J\u{1b}[H")
        _ = stepTick(0.11)
        await driver.feedAsync("PARTIAL-SYNC-LINE")
        _ = stepTick(0.12)
        XCTAssertEqual(backend.submissions.count, submissionsBeforeDEC, "DEC 2026 must block intermediate GPU submissions")

        await driver.feedAsync("-COMPLETE\u{1b}[?2026l")
        _ = stepTick(0.13)
        let decDone = await backend.asyncSignal.wait(timeout: 3.0) { backend.submissions.count > submissionsBeforeDEC }
        XCTAssertTrue(decDone)
        XCTAssertTrue(backend.submissions.last?.visibleText.contains("PARTIAL-SYNC-LINE-COMPLETE") ?? false)

        // 2. DEC 2026 150ms one-shot timeout (no subsequent output; repeated begin must NOT extend deadline).
        let beforeTimeoutSubmits = backend.submissions.count
        let deadlineSignal = RenderTestAsyncSignal()
        surface.invalidation.setWakeHandler { deadlineSignal.signal() }
        await driver.feedAsync("\u{1b}[?2026hTIMEOUT-PAYLOAD")
        let firstDeadline = try XCTUnwrap(driver.guardState.synchronizedOutputDeadline)
        await driver.feedAsync("\u{1b}[?2026h")
        XCTAssertEqual(driver.guardState.synchronizedOutputDeadline, firstDeadline)
        let expired = await deadlineSignal.wait(timeout: 2.0) { driver.decTimerExpirations >= 1 && surface.invalidation.hasPending }
        XCTAssertTrue(expired)
        _ = stepTick(0.35)
        XCTAssertGreaterThan(backend.submissions.count, beforeTimeoutSubmits)
        XCTAssertTrue(backend.submissions.last?.visibleText.contains("TIMEOUT-PAYLOAD") ?? false)

        // 3. Non-DEC segmented clear: held during coalescing window, presented after max window if standalone clear.
        let beforeClearSubmits = backend.submissions.count
        await driver.feedAsync("\u{1b}[2J\u{1b}[H")
        clock.set(.now)
        _ = stepTick(0.40)
        XCTAssertEqual(backend.submissions.count, beforeClearSubmits, "Non-DEC destructive erase must coalesce")
        clock.advance(by: .milliseconds(25))
        _ = stepTick(0.42)
        XCTAssertGreaterThan(backend.submissions.count, beforeClearSubmits, "Standalone clear must present after max window")

        // 4. DEC 2026 + resize crossover: hold prior complete scene clipped to new size under bounded coalescing!
        await driver.feedAsync("BEFORE-RESIZE-TEXT\r\n")
        clock.set(.now)
        clock.advance(by: .milliseconds(25))
        _ = stepTick(0.45)
        XCTAssertTrue(backend.submissions.last?.visibleText.contains("BEFORE-RESIZE-TEXT") ?? false)
        let submitsBeforeCrossover = backend.submissions.count

        await driver.feedAsync("\u{1b}[?2026h\u{1b}[2J\u{1b}[H")
        await driver.resizeAsync(cols: 36, rows: 10)
        clock.set(.now)
        let resizeTarget = TerminalGPURenderTarget.headless(drawableID: 2, size: TerminalPixelSize(width: 576, height: 320))
        let crossoverOutcome = surface.renderTick(
            tick: TerminalDisplayCadenceTick(timestamp: 0.46, targetTimestamp: 0.476, duration: 0.016, tickIndex: 500),
            target: resizeTarget, at: clock.now
        )
        if backend.submissions.count > submitsBeforeCrossover {
            XCTAssertTrue(backend.submissions.last?.visibleText.contains("BEFORE-RESIZE-TEXT") ?? false)
        }
        XCTAssertTrue(crossoverOutcome.decision.isHoldingForEraseCoalescing)

        clock.advance(by: .milliseconds(25))
        _ = surface.renderTick(
            tick: TerminalDisplayCadenceTick(timestamp: 0.48, targetTimestamp: 0.496, duration: 0.016, tickIndex: 501),
            target: resizeTarget, at: clock.now
        )
        XCTAssertGreaterThan(backend.submissions.count, submitsBeforeCrossover)
    }

    // MARK: - Tech #4, #9, #10: Wakeups, Recovery & Adaptive 499/500/501ms + 60s Idle

    @MainActor
    func testRealPipelineWakeupSourcesGPURecoveryAnd60sAdaptiveIdle() async throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("Metal device unavailable in test environment")
        }
        let clock = TestTerminalRenderClock()
        let renderer = try TerminalMetalRenderer(device: device, clock: clock)
        let backend = ObservingMetalGPUBackend(renderer: renderer)
        let driver = RealTerminalParserDriver(options: TerminalOptions(cols: 40, rows: 10, scrollback: 200))
        let presentation = TerminalRenderFixtureBuilder.makePresentation(cols: 40, rows: 10, scale: 2.0)
        var policy = TerminalSurfacePolicyState(drawableSize: presentation.transform.drawableSize)
        let surface = TerminalRenderSurface(
            rowModel: TerminalRowModel(), gpuBackend: backend,
            scheduler: TerminalFrameScheduler(clock: clock), presentation: presentation, policy: policy
        )
        let target = TerminalGPURenderTarget.headless(drawableID: 1, size: presentation.transform.drawableSize)
        defer { surface.invalidate(); driver.close() }

        surface.bind(to: driver.source)
        await driver.feedAsync((0..<20).map { "wake-row-\($0)" }.joined(separator: "\r\n"))

        let tick0 = TerminalDisplayCadenceTick(timestamp: 1.0, targetTimestamp: 1.016, duration: 0.016, tickIndex: 1)
        _ = surface.renderTick(tick: tick0, target: target, at: clock.now)
        let initDone = await backend.asyncSignal.wait(timeout: 3.0) { backend.completedEvents.count >= 1 }
        XCTAssertTrue(initDone)

        _ = surface.invalidation.takePending()
        _ = driver.guardState.drainEvents()
        _ = driver.guardState.readContent { $0.cols }
        var tmpFrame = TerminalRenderFrame()
        _ = driver.source.copyFrame(into: &tmpFrame)
        XCTAssertFalse(surface.invalidation.hasPending, "Read-only guard/source APIs must never trigger wakeups")

        _ = driver.guardState.scroll(.lines(-3))
        XCTAssertTrue(surface.invalidation.takePending().contains(.content))
        driver.guardState.setSelection(TerminalSelectionRange(startRow: 0, startCol: 0, endRow: 0, endCol: 4))
        XCTAssertTrue(surface.invalidation.takePending().contains(.content))
        driver.guardState.setSearchHighlights([TerminalHighlightRange(startRow: 0, startCol: 0, endRow: 0, endCol: 4)], current: TerminalHighlightRange(startRow: 0, startCol: 0, endRow: 0, endCol: 4))
        XCTAssertTrue(surface.invalidation.takePending().contains(.content))
        let cp = try driver.serializeStateSync()
        try driver.restoreStateSync(cp)
        XCTAssertTrue(surface.invalidation.takePending().contains(.content))

        _ = driver.guardState.scroll(.toBottom)
        _ = surface.renderTick(tick: tick0, target: target, at: clock.now)

        surface.diagnostics.setMode(.faultInjection)
        backend.setInjectedPrepareFailure(.retryableFailure(reason: .atlasAllocationFailed))
        await driver.feedAsync("RECOVER-ME\r\n")
        let submitsBeforeFail = backend.submissions.count
        _ = surface.renderTick(tick: tick0, target: target, at: clock.now)
        XCTAssertEqual(backend.submissions.count, submitsBeforeFail)

        backend.setInjectedPrepareFailure(nil)
        clock.advance(by: .milliseconds(20))
        _ = surface.renderTick(tick: tick0, target: target, at: clock.now)
        XCTAssertGreaterThan(backend.submissions.count, submitsBeforeFail)
        XCTAssertTrue(backend.submissions.last?.visibleText.contains("RECOVER-ME") ?? false)
        surface.diagnostics.setMode(.normal)

        let newDevGen = backend.invalidateDeviceResources()
        surface.noteDeviceInvalidated(newDeviceGeneration: newDevGen)
        let submitsBeforeDevRebuild = backend.submissions.count
        _ = surface.renderTick(tick: tick0, target: target, at: clock.now)
        XCTAssertGreaterThan(backend.submissions.count, submitsBeforeDevRebuild)

        // 60s steady idle with blink OFF -> 0 GPU submits.
        var nonBlinkPres = presentation
        nonBlinkPres.accessibility.prefersNonBlinkingCursor = true
        surface.updatePresentation(nonBlinkPres)
        _ = surface.renderTick(tick: tick0, target: target, at: clock.now)
        clock.advance(by: .milliseconds(550))
        XCTAssertTrue(surface.prepareWakeup(at: clock.now).frameRateTarget.shouldPauseDisplayLink)

        let submitsAtIdleStart = backend.submissions.count
        for _ in 0..<120 {
            clock.advance(by: .milliseconds(500))
            XCTAssertTrue(surface.prepareWakeup(at: clock.now).frameRateTarget.shouldPauseDisplayLink)
        }
        XCTAssertEqual(backend.submissions.count, submitsAtIdleStart)

        // 60s steady idle with blink ON -> ~120 phase toggles & GPU submits.
        await driver.feedAsync("\u{1b}[?12h")
        var blinkPres = presentation
        blinkPres.accessibility.prefersNonBlinkingCursor = false
        blinkPres.interaction.interactionRevision += 1
        blinkPres.interaction.isFocused = true
        surface.updatePresentation(blinkPres)
        _ = surface.renderTick(tick: tick0, target: target, at: clock.now)
        _ = await backend.asyncSignal.wait(timeout: 2.0) { backend.completedEvents.count >= backend.submissions.count }

        var blinkToggles = 0
        let submitsBeforeBlink = backend.submissions.count
        for _ in 0..<120 {
            clock.advance(by: .milliseconds(500))
            let d = surface.prepareWakeup(at: clock.now)
            if d.blinkPhaseChanged {
                blinkToggles += 1
                _ = surface.renderTick(tick: tick0, target: target, at: clock.now)
                _ = await backend.asyncSignal.wait(timeout: 2.0) { backend.completedEvents.count >= backend.submissions.count }
            }
        }
        XCTAssertGreaterThanOrEqual(blinkToggles, 118)
        XCTAssertLessThanOrEqual(blinkToggles, 121)
        XCTAssertEqual(backend.submissions.count - submitsBeforeBlink, blinkToggles)

        // Hidden pane -> 0 blink wakeups & 0 submits over 60s.
        policy.isVisible = false
        surface.updatePolicy(policy)
        _ = surface.prepareWakeup(at: clock.now)
        var hiddenBlinkToggles = 0
        for _ in 0..<120 {
            clock.advance(by: .milliseconds(500))
            let d = surface.prepareWakeup(at: clock.now)
            if d.blinkPhaseChanged { hiddenBlinkToggles += 1 }
            XCTAssertTrue(d.frameRateTarget.shouldPauseDisplayLink)
        }
        XCTAssertEqual(hiddenBlinkToggles, 0)
    }
}
