import Foundation
import XCTest
import os
#if canImport(Metal)
import Metal
#endif
@testable import SwiftTerm

extension TerminalRenderIntegrationLockBenchmarks {
    #if canImport(Metal)
    /// C6 (B8 + 4.3): Real 3-pane concurrent fast scroll + Kitty texture updates + REAL Metal submit & present
    /// on a shared `TerminalWindowRenderThread` with bounded event-driven cadence (zero busy-polling).
    @MainActor
    func runLockCorpusC6ThreePaneConcurrentSubmitAndPresent(device: MTLDevice) async throws {
        let drivers = (0..<3).map {
            RealTerminalParserDriver(options: TerminalOptions(cols: 40, rows: 20, scrollback: 8_000), label: "bench.c6.p\($0)")
        }
        defer { drivers.forEach { $0.close() } }
        let seed = (0..<400).map { "PaneLine \($0) 0123456789 abcdefghij\r\n" }.joined()
        for (idx, d) in drivers.enumerated() {
            await d.setCellMetricsAsync(TerminalCellMetrics(widthPoints: 8, heightPoints: 16, scale: 2.0, baselinePoints: 12))
            await d.feedAsync(seed + makeKittyRGBPayload(id: UInt32(10 + idx), width: 16, height: 16, rgb: (40, 200, 90)))
        }

        #if os(macOS)
        let host = StandaloneMacMetalHost(device: device, widthPoints: 720, heightPoints: 320, paneCount: 3)
        defer { host.teardown() }
        let hz = max(30, host.screenMaxRefreshRateHz)
        let renderer = try TerminalMetalRenderer(device: device)
        let backend = ObservingMetalGPUBackend(renderer: renderer)
        let windowThread = TerminalWindowRenderThread(name: "bench.c6.window", view: host.rootView, gpuBackend: backend)
        defer { windowThread.invalidate() }

        var surfaces: [TerminalRenderSurface] = []
        for idx in 0..<3 {
            let layer = host.layers[idx]
            let size = TerminalPixelSize(width: Int(layer.drawableSize.width), height: Int(layer.drawableSize.height))
            let pres = TerminalRenderFixtureBuilder.makePresentation(cols: 40, rows: 20, scale: Double(host.scale))
            let surface = TerminalRenderSurface(
                rowModel: TerminalRowModel(), gpuBackend: backend, presentation: pres,
                policy: TerminalSurfacePolicyState(displayMaxRefreshRateHz: hz, drawableSize: size)
            )
            surface.bind(to: drivers[idx].source)
            windowThread.attachPane(surface: surface, layer: layer)
            surfaces.append(surface)
        }
        let allSurfaces = surfaces
        defer { allSurfaces.forEach { $0.invalidate() } }

        // Await initial frame across all 3 panes before starting bounded concurrent workload.
        let locked = StandaloneMacMetalHost.isScreenLocked
        let initialReady = await backend.asyncSignal.wait(timeout: 5.0) {
            if locked {
                let sessions = Set(backend.submissions.map(\.sessionID))
                return drivers.allSatisfy { sessions.contains($0.source.sourceID) }
            }
            return allSurfaces.allSatisfy { $0.diagnostics.snapshot().presentedFrames >= 1 }
        }
        XCTAssertTrue(initialReady, "C6: all 3 panes must present initial frame")
        allSurfaces.forEach { $0.diagnostics.reset() }
        backend.clearRecordedHistory()

        // Bounded event-driven concurrent workload: 60 ticks at ~16 ms (~1s), updating Kitty images + output + scrolling!
        let totalSteps = 60
        let scrollWaits = OSAllocatedUnfairLock(initialState: [UInt64]())
        let scrollHolds = OSAllocatedUnfairLock(initialState: [UInt64]())
        let stepCounter = OSAllocatedUnfairLock(initialState: 0)
        let doneSignal = RenderTestAsyncSignal()
        let finishedFlag = OSAllocatedUnfairLock(initialState: false)
        let timer = DispatchSource.makeTimerSource(flags: .strict, queue: .main)
        timer.schedule(deadline: .now(), repeating: .milliseconds(16), leeway: .milliseconds(1))
        timer.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { timer.cancel(); return }
                let step = stepCounter.withLock { s -> Int in s += 1; return s }
                if step > totalSteps {
                    timer.cancel()
                    finishedFlag.withLock { $0 = true }
                    doneSignal.signal()
                    return
                }
                let delta = (step % 2 == 0) ? -3 : 2
                let c = UInt8((step * 7) & 0xFF)
                for (idx, d) in drivers.enumerated() {
                    let imgSeq = self.makeKittyRGBPayload(id: UInt32(10 + idx), width: 16, height: 16, rgb: (c, 255 &- c, 90))
                    d.enqueue(text: "Burst p\(idx) s\(step)\r\n" + imgSeq)
                    let sm = RealTerminalParserDriver.measureScroll(guardState: d.guardState, request: .lines(delta))
                    scrollWaits.withLock { $0.append(sm.waitNs) }
                    scrollHolds.withLock { $0.append(sm.holdNs) }
                }
            }
        }
        timer.resume()
        let workloadCompleted = await doneSignal.wait(timeout: 10.0) { finishedFlag.withLock { $0 } }
        XCTAssertTrue(workloadCompleted, "C6 bounded event-driven timer must complete")

        // Drain final parser updates and await trailing real submissions/presentations.
        for d in drivers { await d.feedAsync("C6-END\r\n") }
        let drained = await backend.asyncSignal.wait(timeout: 5.0) {
            if locked { return backend.submissions.count >= 30 }
            return allSurfaces.allSatisfy { $0.diagnostics.snapshot().presentedFrames >= 10 }
        }
        XCTAssertTrue(drained, "C6: all 3 panes must actively submit and present concurrently")

        var maxCopyHoldNs: UInt64 = 0
        var totalCopyOverBudget: UInt64 = 0
        for (idx, s) in surfaces.enumerated() {
            let snap = s.diagnostics.snapshot()
            maxCopyHoldNs = max(maxCopyHoldNs, snap.lockHoldStats.maxNanoseconds)
            totalCopyOverBudget &+= snap.lockHoldStats.overBudgetCount
            print(
                String(
                    format: "P2-04-BENCH [normal][c6_pane%d_real_submit_present] submitted=%llu presented=%llu effective=%llu lockWaitP95=%.4fms lockHoldP95=%.4fms lockHoldMax=%.4fms over=%llu",
                    idx, snap.submittedFrames, snap.presentedFrames, snap.effectivePresentedFrames,
                    Double(snap.lockWaitStats.p95Nanoseconds) / 1_000_000.0,
                    Double(snap.lockHoldStats.p95Nanoseconds) / 1_000_000.0,
                    Double(snap.lockHoldStats.maxNanoseconds) / 1_000_000.0,
                    snap.lockHoldStats.overBudgetCount
                )
            )
            if !locked {
                XCTAssertGreaterThanOrEqual(snap.presentedFrames, 10, "C6 pane \(idx) must present >= 10 real frames")
            }
            XCTAssertGreaterThanOrEqual(snap.submittedFrames, 10, "C6 pane \(idx) must submit >= 10 real frames")
        }
        let maxCopyHoldMs = Double(maxCopyHoldNs) / 1_000_000.0
        print(BenchmarkLatencyStats(label: "c6_three_pane_scroll_wait", samplesNs: scrollWaits.withLock { $0 }, budgetMs: 2.0).formattedLine())
        let c6ScrollHoldStats = BenchmarkLatencyStats(label: "c6_three_pane_scroll_hold", samplesNs: scrollHolds.withLock { $0 }, budgetMs: 0.5)
        print(c6ScrollHoldStats.formattedLine())
        assertHardLockBudget(c6ScrollHoldStats, context: "C6 3-pane concurrent scroll hold")
        XCTAssertEqual(totalCopyOverBudget, 0, "C6 3-pane real copy lock-hold over-budget count must be 0 (max=\(maxCopyHoldMs)ms)")
        XCTAssertLessThanOrEqual(maxCopyHoldMs, 0.5, "C6 3-pane real copy lock-hold absolute max must be <= 0.5 ms")
        #else
        _ = device
        #endif
    }

    /// C7 (B8 + 4.3): Real large Kitty image with source crop (`x,y,w,h`) + PNG decode + cell-metrics relayout
    /// + event-driven concurrent main-thread scroll & render-thread copyFrame (ZERO `parseDone` polling!).
    @MainActor
    func runLockCorpusC7LargeImageCropDecodeRelayout(
        device: MTLDevice,
        backend: ObservingMetalGPUBackend
    ) async throws {
        _ = device
        let driver = RealTerminalParserDriver(options: TerminalOptions(cols: 100, rows: 30, scrollback: 2_000), label: "bench.c7.largeimg")
        defer { driver.close() }
        let initialMetrics = TerminalCellMetrics(widthPoints: 8, heightPoints: 16, scale: 2.0, baselinePoints: 12)
        await driver.setCellMetricsAsync(initialMetrics)
        await driver.feedAsync((0..<240).map { "History line \($0) 0123456789\r\n" }.joined())

        // Build a REAL large 512x512 RGBA image (786 KB raw -> ~1.05 MB b64) with Kitty source crop x=64,y=64,w=384,h=384
        // AND a 256x256 PNG image (f=100) exercising real PNG decode + crop + placement relayout!
        let largePNG = try RenderTestImageIO.makeSolidPNGData(width: 256, height: 256, rgba: (0x30, 0xA8, 0xD4, 0xFF))
        let pngB64 = largePNG.base64EncodedString()
        let rawRGB = Data(repeating: 0x5C, count: 512 * 512 * 3)
        let rgbB64 = rawRGB.base64EncodedString()

        func makeChunkedKitty(header: String, b64: String) -> String {
            var out = ""
            let chunkLen = 4096
            var offset = b64.startIndex
            var first = true
            while offset < b64.endIndex {
                let end = b64.index(offset, offsetBy: chunkLen, limitedBy: b64.endIndex) ?? b64.endIndex
                let more = end < b64.endIndex ? 1 : 0
                if first {
                    out += "\u{1b}_G\(header),m=\(more);\(b64[offset..<end])\u{1b}\\"
                    first = false
                } else {
                    out += "\u{1b}_Gm=\(more);\(b64[offset..<end])\u{1b}\\"
                }
                offset = end
            }
            return out
        }

        let seqCrop = makeChunkedKitty(header: "a=T,f=24,s=512,v=512,x=64,y=64,w=384,h=384,i=500,p=1,c=12,r=6,q=2", b64: rgbB64)
        let seqPNG = makeChunkedKitty(header: "a=T,f=100,x=16,y=16,w=192,h=192,i=501,p=1,c=8,r=4,q=2", b64: pngB64)
        let payloadBytes = Array((seqCrop + "\r\n" + seqPNG + "\r\n").utf8)

        let copyWaits = OSAllocatedUnfairLock(initialState: [UInt64]())
        let copyHolds = OSAllocatedUnfairLock(initialState: [UInt64]())
        let copyOffLocks = OSAllocatedUnfairLock(initialState: [UInt64]())
        let scrollWaits = OSAllocatedUnfairLock(initialState: [UInt64]())
        let scrollHolds = OSAllocatedUnfairLock(initialState: [UInt64]())
        let renderQueue = DispatchQueue(label: "bench.c7.copy", qos: .userInteractive)
        let renderFrameBox = OSAllocatedUnfairLock(initialState: TerminalRenderFrame())
        let sliceCountBox = OSAllocatedUnfairLock(initialState: 0)

        // Pure event-driven concurrent workload: each completed parser slice triggers one copy + one main scroll!
        driver.setOnSliceCompleted { sliceIndex in
            guard sliceIndex <= 120 else { return }
            sliceCountBox.withLock { $0 += 1 }
            renderQueue.async {
                var local = renderFrameBox.withLock { $0 }
                let m = Self.measureCopy(source: driver.source, frame: &local)
                let updatedFrame = local
                renderFrameBox.withLock { $0 = updatedFrame }
                copyWaits.withLock { $0.append(m.waitNs) }
                copyHolds.withLock { $0.append(m.holdNs) }
                copyOffLocks.withLock { $0.append(m.offLockNs) }
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    let sm = RealTerminalParserDriver.measureScroll(guardState: driver.guardState, request: .lines(sliceIndex % 2 == 0 ? -1 : 1))
                    scrollWaits.withLock { $0.append(sm.waitNs) }
                    scrollHolds.withLock { $0.append(sm.holdNs) }
                }
            }
        }

        await driver.feedAsync(bytes: payloadBytes)
        driver.setOnSliceCompleted(nil)

        // Exercise real image relayout path via cellMetrics change + final copy + RowModel + Metal prepare/decode!
        let relayoutMetrics = TerminalCellMetrics(widthPoints: 9, heightPoints: 18, scale: 2.0, baselinePoints: 14)
        let relayoutStart = DispatchTime.now().uptimeNanoseconds
        await driver.setCellMetricsAsync(relayoutMetrics)
        let relayoutNs = DispatchTime.now().uptimeNanoseconds - relayoutStart

        // Synchronize queued renderQueue copies before asserting.
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            renderQueue.async { cont.resume() }
        }
        _ = driver.guardState.scroll(.toBottom)
        var finalFrame = TerminalRenderFrame()
        let finalCopy = Self.measureCopy(source: driver.source, frame: &finalFrame)
        copyWaits.withLock { $0.append(finalCopy.waitNs) }
        copyHolds.withLock { $0.append(finalCopy.holdNs) }
        copyOffLocks.withLock { $0.append(finalCopy.offLockNs) }

        let rowModel = TerminalRowModel()
        let pres = TerminalRenderFixtureBuilder.makePresentation(cols: 100, rows: 30, scale: 2.0)
        let scene = rowModel.buildScene(
            frame: finalFrame, presentation: pres, sessionID: driver.source.sourceID,
            bindingGeneration: 1, sceneRevision: 1
        )
        let prepStart = DispatchTime.now().uptimeNanoseconds
        _ = backend.prepareResources(for: scene)
        let prepNs = DispatchTime.now().uptimeNanoseconds - prepStart

        let parseStats = BenchmarkLatencyStats(label: "c7_large_img_parse_slice_hold", samplesNs: driver.sliceLockDurationsNs, budgetMs: 2.0)
        let scrollWaitStats = BenchmarkLatencyStats(label: "c7_large_img_concurrent_scroll_wait", samplesNs: scrollWaits.withLock { $0 }, budgetMs: 2.0)
        let scrollHoldStats = BenchmarkLatencyStats(label: "c7_large_img_concurrent_scroll_hold", samplesNs: scrollHolds.withLock { $0 }, budgetMs: 0.5)
        let copyWaitStats = BenchmarkLatencyStats(label: "c7_large_img_copy_wait", samplesNs: copyWaits.withLock { $0 }, budgetMs: 2.0)
        let copyHoldStats = BenchmarkLatencyStats(label: "c7_large_img_copy_hold", samplesNs: copyHolds.withLock { $0 }, budgetMs: 0.5)
        let copyOffLockStats = BenchmarkLatencyStats(label: "c7_large_img_copy_offlock", samplesNs: copyOffLocks.withLock { $0 }, budgetMs: 2.0)
        print(parseStats.formattedLine())
        print(scrollWaitStats.formattedLine())
        print(scrollHoldStats.formattedLine())
        print(copyWaitStats.formattedLine())
        print(copyHoldStats.formattedLine())
        print(copyOffLockStats.formattedLine())
        print(String(format: "P2-04-C7-DETAIL slices=%d visible_placements=%d relayout_ms=%.4f gpu_prepare_ms=%.4f",
                     sliceCountBox.withLock { $0 }, finalFrame.images.visiblePlacements.count,
                     Double(relayoutNs) / 1_000_000.0, Double(prepNs) / 1_000_000.0))
        XCTAssertGreaterThanOrEqual(finalFrame.images.visiblePlacements.count, 2, "C7 must materialize both cropped RGB & PNG Kitty images")
        XCTAssertEqual(parseStats.overBudgetCount, 0, "C7 large image parse-slice lock-hold over-budget count must be 0 (max=\(parseStats.maxMs)ms)")
        XCTAssertLessThanOrEqual(parseStats.maxMs, 2.0, "C7 large image parse-slice lock-hold max must be <= 2.0 ms")
        assertHardLockBudget(copyHoldStats, context: "C7 large image crop/decode/relayout copy")
        assertHardLockBudget(scrollHoldStats, context: "C7 large image concurrent scroll hold")
    }
    #endif
}
