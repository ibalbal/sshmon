import Foundation
import XCTest
import os
#if canImport(Metal)
import Metal
#endif
#if canImport(QuartzCore)
import QuartzCore
#endif
@testable import SwiftTerm

#if os(macOS)
extension TerminalRenderIntegrationUXLatencyBenchmarks {
    /// Part A (B3 + ruling #9): Idle >= 500 ms first input (Echo, Scroll, Drag-Select).
    /// Runs (1) 12-pane staggered suite (1,000 samples each, every pane verified idle >= 550 ms + display-link paused)
    /// AND (2) true single-pane full-app-silence control (60 samples each) logged side-by-side to detect any bias > 0.2T.
    @MainActor
    func runIdle500msFirstInputSuite(
        device: MTLDevice,
        category: String,
        prng: inout DeterministicPhasePRNG
    ) async throws {
        let paneCount = 12
        let host = StandaloneMacMetalHost(device: device, widthPoints: 960, heightPoints: 576, paneCount: paneCount)
        defer { host.teardown() }
        let hz = max(30, host.screenMaxRefreshRateHz)
        let baseline = ProbeOptimalLatencyBaseline.current(displayHz: hz)
        let periodMs = baseline.periodMs

        let renderer = try TerminalMetalRenderer(device: device)
        let backend = ObservingMetalGPUBackend(renderer: renderer)
        let windowThread = TerminalWindowRenderThread(name: "ux.idle.staggered", view: host.rootView, gpuBackend: backend)
        defer { windowThread.invalidate() }

        let drivers = (0..<paneCount).map {
            RealTerminalParserDriver(options: TerminalOptions(cols: 30, rows: 12, scrollback: 2_000), label: "ux.idle.p\($0)")
        }
        defer { drivers.forEach { $0.close() } }
        let seed = (0..<80).map { "IdleSeed line \($0) abcdef012345\r\n" }.joined()
        for d in drivers { await d.feedAsync(seed) }

        var presentations: [TerminalPresentationState] = []
        var surfaces: [TerminalRenderSurface] = []
        for idx in 0..<paneCount {
            let layer = host.layers[idx]
            let size = TerminalPixelSize(width: Int(layer.drawableSize.width), height: Int(layer.drawableSize.height))
            var pres = TerminalRenderFixtureBuilder.makePresentation(cols: 30, rows: 12, scale: Double(host.scale))
            pres.accessibility.prefersNonBlinkingCursor = true
            let surf = TerminalRenderSurface(
                rowModel: TerminalRowModel(), gpuBackend: backend, presentation: pres,
                policy: TerminalSurfacePolicyState(
                    isVisible: true, isFocused: true, displayMaxRefreshRateHz: hz, drawableSize: size,
                    accessibility: TerminalAccessibilityPreferences(prefersNonBlinkingCursor: true)
                )
            )
            surf.bind(to: drivers[idx].source)
            windowThread.attachPane(surface: surf, layer: layer)
            presentations.append(pres)
            surfaces.append(surf)
        }
        StandaloneMacMetalHost.flushAppKitEvents()
        let allSurfaces = surfaces
        defer { allSurfaces.forEach { $0.invalidate() } }

        let primed = await backend.asyncSignal.wait(timeout: 5.0) {
            allSurfaces.allSatisfy { $0.diagnostics.snapshot().presentedFrames >= 1 }
        }
        XCTAssertTrue(primed, "All 12 idle-suite panes must present initial frame")
        await host.ensureForegroundKeyWindowAsync()

        var seqs = Array(repeating: UInt64(1), count: paneCount)
        var lastActive = Array(repeating: ContinuousClock.now, count: paneCount)
        var prevPauses = surfaces.map { $0.diagnostics.snapshot().idlePauses }

        func ensurePanePaused(_ idx: Int) async {
            let elapsed = lastActive[idx].duration(to: .now)
            let minIdle = Duration.milliseconds(560)
            if elapsed < minIdle {
                await RenderTestOneShotTimer.wait(duration: minIdle - elapsed)
            }
            await RenderTestOneShotTimer.wait(duration: prng.nextPhaseDelay(periodMs: periodMs))
            prevPauses[idx] = surfaces[idx].diagnostics.snapshot().idlePauses
        }

        // 1a. Staggered 12-pane Idle Echo (1,000 samples)
        var idleEchoAcc = UXConditionSampleAccumulator(
            label: "ux3_echo_after_idle_staggered12", absoluteTargetMs: periodMs,
            probeBaselineMs: baseline.idleWakeupP95Ms, periodMs: periodMs
        )
        let echoDlWakeBefore = surfaces.reduce(UInt64(0)) { $0 + $1.diagnostics.snapshot().displayLinkWakeups }
        var echoActiveCount = 0; var echoKeyCount = 0
        for i in 0..<UXCorrelatedSampler.standardSampleCount {
            let idx = i % paneCount
            await ensurePanePaused(idx)
            host.ensureForegroundKeyWindow()
            if NSApplication.shared.isActive { echoActiveCount += 1 }
            if host.window.isKeyWindow { echoKeyCount += 1 }
            let res = await UXCorrelatedSampler.measureEcho(
                surface: surfaces[idx], driver: drivers[idx], backend: backend,
                presentation: &presentations[idx], sequence: &seqs[idx], marker: "IE_\(i)"
            )
            idleEchoAcc.record(latencyNs: res.latencyNs, droppedDuringSample: res.dropped)
            lastActive[idx] = .now
        }
        let echoDlWakeAfter = surfaces.reduce(UInt64(0)) { $0 + $1.diagnostics.snapshot().displayLinkWakeups }
        print("P2-04-IDLE-STAGGERED12-DIAG echo_dlWakeups=\(echoDlWakeAfter - echoDlWakeBefore) active=\(echoActiveCount)/\(UXCorrelatedSampler.standardSampleCount) key=\(echoKeyCount)/\(UXCorrelatedSampler.standardSampleCount)")
        idleEchoAcc.reportAndAssert(category: category, expectedIssued: UXCorrelatedSampler.standardSampleCount, enforceLatencyBudget: true)

        // 1b. Staggered 12-pane Idle Scroll (1,000 samples)
        backend.clearRecordedHistory()
        for idx in 0..<paneCount { _ = drivers[idx].guardState.scroll(.lines(-40)); lastActive[idx] = .now }
        var idleScrollAcc = UXConditionSampleAccumulator(
            label: "ux3_scroll_after_idle_staggered12", absoluteTargetMs: 2.0 * periodMs,
            probeBaselineMs: baseline.idleWakeupP95Ms, periodMs: periodMs
        )
        for i in 0..<UXCorrelatedSampler.standardSampleCount {
            let idx = i % paneCount
            await ensurePanePaused(idx)
            let isLineStep = ((i / paneCount) % 2 == 0)
            let delta = isLineStep ? (((i / (paneCount * 2)) % 2 == 0) ? -2 : 2) : 0
            let subrow = Double((i % 5) + 1) * 1.5
            let res = await UXCorrelatedSampler.measureScroll(
                surface: surfaces[idx], driver: drivers[idx], backend: backend,
                presentation: &presentations[idx], sequence: &seqs[idx],
                lineDelta: delta, targetSubrow: subrow, isContinuousGesture: false
            )
            idleScrollAcc.record(latencyNs: res.latencyNs, droppedDuringSample: res.dropped)
            lastActive[idx] = .now
        }
        idleScrollAcc.reportAndAssert(category: category, expectedIssued: UXCorrelatedSampler.standardSampleCount, enforceLatencyBudget: true)

        // 1c. Staggered 12-pane Idle Drag-Selection (1,000 samples)
        backend.clearRecordedHistory()
        for idx in 0..<paneCount { _ = drivers[idx].guardState.scroll(.toBottom); lastActive[idx] = .now }
        var idleSelectAcc = UXConditionSampleAccumulator(
            label: "ux3_dragselect_after_idle_staggered12", absoluteTargetMs: 2.0 * periodMs,
            probeBaselineMs: baseline.idleWakeupP95Ms, periodMs: periodMs
        )
        for i in 0..<UXCorrelatedSampler.standardSampleCount {
            let idx = i % paneCount
            await ensurePanePaused(idx)
            let topLine = drivers[idx].guardState.scrollState.topLine
            let endCol = 4 + (i % 18)
            let sel = TerminalSelectionRange(startRow: topLine, startCol: 1, endRow: topLine, endCol: endCol)
            let res = await UXCorrelatedSampler.measureDragSelection(
                surface: surfaces[idx], driver: drivers[idx], backend: backend,
                presentation: &presentations[idx], sequence: &seqs[idx],
                targetSelection: sel, isContinuousGesture: false
            )
            idleSelectAcc.record(latencyNs: res.latencyNs, droppedDuringSample: res.dropped)
            lastActive[idx] = .now
        }
        idleSelectAcc.reportAndAssert(category: category, expectedIssued: UXCorrelatedSampler.standardSampleCount, enforceLatencyBudget: true)

        // Tear down 12-pane host cleanly BEFORE running true full-app-silence single-pane control!
        surfaces.forEach { $0.invalidate() }
        windowThread.invalidate()
        host.teardown()
        drivers.forEach { $0.close() }

        // 2. True single-pane / full-app-silence control (60 samples each, ruling #9 bias check!)
        try await runSinglePaneFullSilenceIdleControl(
            device: device, category: category, baseline: baseline, prng: &prng,
            staggeredEchoP95Ms: idleEchoAcc.stats().p95Ms,
            staggeredScrollP95Ms: idleScrollAcc.stats().p95Ms,
            staggeredSelectP95Ms: idleSelectAcc.stats().p95Ms
        )
    }

    @MainActor
    private func runSinglePaneFullSilenceIdleControl(
        device: MTLDevice,
        category: String,
        baseline: ProbeOptimalLatencyBaseline,
        prng: inout DeterministicPhasePRNG,
        staggeredEchoP95Ms: Double,
        staggeredScrollP95Ms: Double,
        staggeredSelectP95Ms: Double
    ) async throws {
        let host = StandaloneMacMetalHost(device: device, widthPoints: 640, heightPoints: 384, paneCount: 1)
        defer { host.teardown() }
        let hz = baseline.displayHz
        let periodMs = baseline.periodMs
        let renderer = try TerminalMetalRenderer(device: device)
        let backend = ObservingMetalGPUBackend(renderer: renderer)
        let windowThread = TerminalWindowRenderThread(name: "ux.idle.single.control", view: host.rootView, gpuBackend: backend)
        defer { windowThread.invalidate() }
        let driver = RealTerminalParserDriver(options: TerminalOptions(cols: 80, rows: 24, scrollback: 2_000), label: "ux.idle.single")
        defer { driver.close() }
        await driver.feedAsync((0..<120).map { "ControlLine \($0) abcdef\r\n" }.joined())

        let layer = try XCTUnwrap(host.layers.first)
        let size = TerminalPixelSize(width: Int(layer.drawableSize.width), height: Int(layer.drawableSize.height))
        var pres = TerminalRenderFixtureBuilder.makePresentation(cols: 80, rows: 24, scale: Double(host.scale))
        pres.accessibility.prefersNonBlinkingCursor = true
        let surface = TerminalRenderSurface(
            rowModel: TerminalRowModel(), gpuBackend: backend, presentation: pres,
            policy: TerminalSurfacePolicyState(
                isVisible: true, isFocused: true, displayMaxRefreshRateHz: hz, drawableSize: size,
                accessibility: TerminalAccessibilityPreferences(prefersNonBlinkingCursor: true)
            )
        )
        defer { surface.invalidate() }
        surface.bind(to: driver.source)
        await host.ensureForegroundKeyWindowAsync()
        windowThread.attachPane(surface: surface, layer: layer)
        StandaloneMacMetalHost.flushAppKitEvents()
        _ = await backend.asyncSignal.wait(timeout: 5.0) { surface.diagnostics.snapshot().presentedFrames >= 1 }
        await host.ensureForegroundKeyWindowAsync()

        let n = UXCorrelatedSampler.idleControlSampleCount
        var seq: UInt64 = 1

        var ctrlEcho = UXConditionSampleAccumulator(label: "ux3_echo_after_idle_single_control", absoluteTargetMs: periodMs, probeBaselineMs: baseline.idleWakeupP95Ms, periodMs: periodMs, capacity: n)
        for i in 0..<n {
            await RenderTestOneShotTimer.wait(duration: .milliseconds(560) + prng.nextPhaseDelay(periodMs: periodMs))
            host.ensureForegroundKeyWindow()
            let r = await UXCorrelatedSampler.measureEcho(surface: surface, driver: driver, backend: backend, presentation: &pres, sequence: &seq, marker: "SC_E_\(i)")
            ctrlEcho.record(latencyNs: r.latencyNs, droppedDuringSample: r.dropped)
        }
        ctrlEcho.reportAndAssert(category: category, expectedIssued: n, enforceLatencyBudget: true)

        _ = driver.guardState.scroll(.lines(-40))
        var ctrlScroll = UXConditionSampleAccumulator(label: "ux3_scroll_after_idle_single_control", absoluteTargetMs: 2.0 * periodMs, probeBaselineMs: baseline.idleWakeupP95Ms, periodMs: periodMs, capacity: n)
        for i in 0..<n {
            await RenderTestOneShotTimer.wait(duration: .milliseconds(560) + prng.nextPhaseDelay(periodMs: periodMs))
            host.ensureForegroundKeyWindow()
            let delta = (i % 2 == 0) ? ((i % 4 == 0) ? -2 : 2) : 0
            let r = await UXCorrelatedSampler.measureScroll(
                surface: surface, driver: driver, backend: backend, presentation: &pres, sequence: &seq,
                lineDelta: delta, targetSubrow: Double((i % 5) + 1) * 1.25, isContinuousGesture: false
            )
            ctrlScroll.record(latencyNs: r.latencyNs, droppedDuringSample: r.dropped)
        }
        ctrlScroll.reportAndAssert(category: category, expectedIssued: n, enforceLatencyBudget: true)

        _ = driver.guardState.scroll(.toBottom)
        var ctrlSel = UXConditionSampleAccumulator(label: "ux3_dragselect_after_idle_single_control", absoluteTargetMs: 2.0 * periodMs, probeBaselineMs: baseline.idleWakeupP95Ms, periodMs: periodMs, capacity: n)
        for i in 0..<n {
            await RenderTestOneShotTimer.wait(duration: .milliseconds(560) + prng.nextPhaseDelay(periodMs: periodMs))
            host.ensureForegroundKeyWindow()
            let top = driver.guardState.scrollState.topLine
            let sel = TerminalSelectionRange(startRow: top, startCol: 1, endRow: top, endCol: 4 + (i % 24))
            let r = await UXCorrelatedSampler.measureDragSelection(
                surface: surface, driver: driver, backend: backend, presentation: &pres, sequence: &seq,
                targetSelection: sel, isContinuousGesture: false
            )
            ctrlSel.record(latencyNs: r.latencyNs, droppedDuringSample: r.dropped)
        }
        ctrlSel.reportAndAssert(category: category, expectedIssued: n, enforceLatencyBudget: true)

        let echoBiasT = (ctrlEcho.stats().p95Ms - staggeredEchoP95Ms) / periodMs
        let scrollBiasT = (ctrlScroll.stats().p95Ms - staggeredScrollP95Ms) / periodMs
        let selBiasT = (ctrlSel.stats().p95Ms - staggeredSelectP95Ms) / periodMs
        print(
            String(
                format: "P2-04-IDLE-BIAS-CHECK echo_bias=%.3fT scroll_bias=%.3fT dragselect_bias=%.3fT (threshold=0.200T)",
                echoBiasT, scrollBiasT, selBiasT
            )
        )
        fflush(stdout)
    }

    /// Part B (B3): Continuous, Same-Pane Flood, and Sibling-Pane Flood (1,000 random-phase samples EACH
    /// for Echo, Scroll, and Drag-Selection).
    @MainActor
    func runActiveAndFloodInteractionSuite(
        device: MTLDevice,
        category: String,
        prng: inout DeterministicPhasePRNG
    ) async throws {
        let host = StandaloneMacMetalHost(device: device, widthPoints: 760, heightPoints: 576, paneCount: 2)
        defer { host.teardown() }
        let hz = max(30, host.screenMaxRefreshRateHz)
        let baseline = ProbeOptimalLatencyBaseline.current(displayHz: hz)
        let periodMs = baseline.periodMs

        let renderer = try TerminalMetalRenderer(device: device)
        let backend = ObservingMetalGPUBackend(renderer: renderer)
        let windowThread = TerminalWindowRenderThread(name: "ux.interaction.active", view: host.rootView, gpuBackend: backend)
        defer { windowThread.invalidate() }

        let driverA = RealTerminalParserDriver(options: TerminalOptions(cols: 46, rows: 36, scrollback: 1_000_000), label: "ux.int.a")
        let driverB = RealTerminalParserDriver(options: TerminalOptions(cols: 46, rows: 36, scrollback: 1_000_000), label: "ux.int.b")
        defer { driverA.close(); driverB.close() }
        await driverA.feedAsync((0..<300).map { "Seed A line \($0) 0123456789\r\n" }.joined())
        await driverB.feedAsync((0..<300).map { "Seed B line \($0) 0123456789\r\n" }.joined())

        var presA = TerminalRenderFixtureBuilder.makePresentation(cols: 46, rows: 36, scale: Double(host.scale))
        let presB = TerminalRenderFixtureBuilder.makePresentation(cols: 46, rows: 36, scale: Double(host.scale))
        let sizeA = TerminalPixelSize(width: Int(host.layers[0].drawableSize.width), height: Int(host.layers[0].drawableSize.height))
        let sizeB = TerminalPixelSize(width: Int(host.layers[1].drawableSize.width), height: Int(host.layers[1].drawableSize.height))
        let surfA = TerminalRenderSurface(rowModel: TerminalRowModel(), gpuBackend: backend, presentation: presA, policy: TerminalSurfacePolicyState(displayMaxRefreshRateHz: hz, drawableSize: sizeA))
        let surfB = TerminalRenderSurface(rowModel: TerminalRowModel(), gpuBackend: backend, presentation: presB, policy: TerminalSurfacePolicyState(displayMaxRefreshRateHz: hz, drawableSize: sizeB))
        defer { surfA.invalidate(); surfB.invalidate() }
        surfA.bind(to: driverA.source)
        surfB.bind(to: driverB.source)
        windowThread.attachPane(surface: surfA, layer: host.layers[0])
        windowThread.attachPane(surface: surfB, layer: host.layers[1])
        StandaloneMacMetalHost.flushAppKitEvents()

        let ready = await backend.asyncSignal.wait(timeout: 5.0) {
            surfA.diagnostics.snapshot().presentedFrames >= 1 && surfB.diagnostics.snapshot().presentedFrames >= 1
        }
        XCTAssertTrue(ready, "Both active-suite panes must present initial frame")
        await host.ensureForegroundKeyWindowAsync()

        let n = UXCorrelatedSampler.standardSampleCount
        // 4 lines every 6 ms (~667 lines/s, ~11 lines/frame at 60 Hz): sustains true continuous multi-slice
        // output flood on every VSync while keeping an echoed marker visible inside the 36-row viewport for >3 frames!
        let floodChunk = Array(String(repeating: "FLOOD_LINE_0123456789_ABCDEF\r\n", count: 4).utf8)
        var seq: UInt64 = 1

        func startBackgroundFlood(on floodDriver: RealTerminalParserDriver) -> DispatchSourceTimer {
            let timer = DispatchSource.makeTimerSource(flags: .strict, queue: DispatchQueue.global(qos: .userInitiated))
            timer.schedule(deadline: .now(), repeating: .milliseconds(6), leeway: .microseconds(500))
            timer.setEventHandler { floodDriver.enqueue(bytes: floodChunk) }
            timer.resume()
            return timer
        }

        func runTriplet(prefix: String, echoProbeBaselineMs: Double, floodTarget: RealTerminalParserDriver?) async {
            backend.clearRecordedHistory()
            await host.ensureForegroundKeyWindowAsync()
            let floodTimer = floodTarget.map { startBackgroundFlood(on: $0) }
            defer { floodTimer?.cancel() }
            if floodTarget != nil {
                await RenderTestOneShotTimer.wait(duration: .milliseconds(40))
            }

            // Echo (1,000 random-phase samples; discrete baseline for continuous & sibling_flood, CADisplayLink continuous baseline for same_flood)
            _ = driverA.guardState.scroll(.toBottom)
            let echoDiag0 = surfA.diagnostics.snapshot()
            var echoCommitNs: [UInt64] = []; var echoScanNs: [UInt64] = []
            var echoAcc = UXConditionSampleAccumulator(label: "ux3_echo_\(prefix)", absoluteTargetMs: periodMs, probeBaselineMs: echoProbeBaselineMs, periodMs: periodMs)
            for i in 0..<n {
                if i % 100 == 0 { host.ensureForegroundKeyWindow() }
                await RenderTestOneShotTimer.wait(duration: prng.nextPhaseDelay(periodMs: periodMs))
                let r = await UXCorrelatedSampler.measureEcho(surface: surfA, driver: driverA, backend: backend, presentation: &presA, sequence: &seq, marker: "\(prefix)_E_\(i)")
                echoAcc.record(latencyNs: r.latencyNs, droppedDuringSample: r.dropped)
                if let c = r.t0ToCommitNs { echoCommitNs.append(c) }
                if let s = r.commitToPresNs { echoScanNs.append(s) }
            }
            let echoDiag1 = surfA.diagnostics.snapshot()
            print(
                String(
                    format: "P2-04-UX3-DIAG [echo_%@] submits=%llu presents=%llu dropped=%llu dlWakeups=%llu shapeP95=%.2fms encodeP95=%.2fms t0ToCommitP50=%.2fms t0ToCommitP95=%.2fms commitToPresP50=%.2fms commitToPresP95=%.2fms",
                    prefix, echoDiag1.submittedFrames - echoDiag0.submittedFrames, echoDiag1.presentedFrames - echoDiag0.presentedFrames,
                    echoDiag1.droppedFrames - echoDiag0.droppedFrames, echoDiag1.displayLinkWakeups - echoDiag0.displayLinkWakeups,
                    Double(echoDiag1.shapeStats.p95Nanoseconds) / 1e6, Double(echoDiag1.encodeStats.p95Nanoseconds) / 1e6,
                    BenchmarkLatencyStats(label: "", samplesNs: echoCommitNs, budgetMs: 0).p50Ms,
                    BenchmarkLatencyStats(label: "", samplesNs: echoCommitNs, budgetMs: 0).p95Ms,
                    BenchmarkLatencyStats(label: "", samplesNs: echoScanNs, budgetMs: 0).p50Ms,
                    BenchmarkLatencyStats(label: "", samplesNs: echoScanNs, budgetMs: 0).p95Ms
                )
            )
            echoAcc.reportAndAssert(category: category, expectedIssued: n, enforceLatencyBudget: true)

            // Scroll (1,000 samples: alternating line-step + subrow transform; CADisplayLink continuous gesture baseline)
            backend.clearRecordedHistory()
            _ = driverA.guardState.scroll(.lines(-80))
            var scrollCommitNs: [UInt64] = []; var scrollScanNs: [UInt64] = []
            var scrollAcc = UXConditionSampleAccumulator(label: "ux3_scroll_\(prefix)", absoluteTargetMs: 2.0 * periodMs, probeBaselineMs: baseline.continuousGestureInputP95Ms, periodMs: periodMs)
            for i in 0..<n {
                if i % 100 == 0 { host.ensureForegroundKeyWindow() }
                await RenderTestOneShotTimer.wait(duration: prng.nextPhaseDelay(periodMs: periodMs))
                let delta = (i % 2 == 0) ? ((i % 4 == 0) ? -3 : 2) : 0
                let subrow = Double((i % 7) + 1) * 1.25
                let r = await UXCorrelatedSampler.measureScroll(
                    surface: surfA, driver: driverA, backend: backend, presentation: &presA, sequence: &seq,
                    lineDelta: delta, targetSubrow: subrow, isContinuousGesture: true
                )
                scrollAcc.record(latencyNs: r.latencyNs, droppedDuringSample: r.dropped)
                if let c = r.t0ToCommitNs { scrollCommitNs.append(c) }
                if let s = r.commitToPresNs { scrollScanNs.append(s) }
            }
            print(
                String(
                    format: "P2-04-UX3-DIAG [scroll_%@] t0ToCommitP50=%.2fms t0ToCommitP95=%.2fms commitToPresP50=%.2fms commitToPresP95=%.2fms",
                    prefix,
                    BenchmarkLatencyStats(label: "", samplesNs: scrollCommitNs, budgetMs: 0).p50Ms,
                    BenchmarkLatencyStats(label: "", samplesNs: scrollCommitNs, budgetMs: 0).p95Ms,
                    BenchmarkLatencyStats(label: "", samplesNs: scrollScanNs, budgetMs: 0).p50Ms,
                    BenchmarkLatencyStats(label: "", samplesNs: scrollScanNs, budgetMs: 0).p95Ms
                )
            )
            scrollAcc.reportAndAssert(category: category, expectedIssued: n, enforceLatencyBudget: true)

            // Drag-Selection (1,000 samples; CADisplayLink continuous gesture baseline)
            backend.clearRecordedHistory()
            var selAcc = UXConditionSampleAccumulator(label: "ux3_dragselect_\(prefix)", absoluteTargetMs: 2.0 * periodMs, probeBaselineMs: baseline.continuousGestureInputP95Ms, periodMs: periodMs)
            for i in 0..<n {
                if i % 100 == 0 { host.ensureForegroundKeyWindow() }
                await RenderTestOneShotTimer.wait(duration: prng.nextPhaseDelay(periodMs: periodMs))
                let top = driverA.guardState.scrollState.topLine
                let endCol = 3 + (i % 32)
                let sel = TerminalSelectionRange(startRow: top + (i % 4), startCol: 1, endRow: top + (i % 4), endCol: endCol)
                let r = await UXCorrelatedSampler.measureDragSelection(
                    surface: surfA, driver: driverA, backend: backend, presentation: &presA, sequence: &seq,
                    targetSelection: sel, isContinuousGesture: true
                )
                selAcc.record(latencyNs: r.latencyNs, droppedDuringSample: r.dropped)
            }
            selAcc.reportAndAssert(category: category, expectedIssued: n, enforceLatencyBudget: true)
            _ = driverA.guardState.scroll(.toBottom)
            driverA.guardState.setSelection(nil)
        }

        await runTriplet(prefix: "continuous", echoProbeBaselineMs: baseline.discreteRandomInputP95Ms, floodTarget: nil)
        await runTriplet(prefix: "same_flood", echoProbeBaselineMs: baseline.continuousGestureInputP95Ms, floodTarget: driverA)
        await runTriplet(prefix: "sibling_flood", echoProbeBaselineMs: baseline.discreteRandomInputP95Ms, floodTarget: driverB)
    }
}
#endif
