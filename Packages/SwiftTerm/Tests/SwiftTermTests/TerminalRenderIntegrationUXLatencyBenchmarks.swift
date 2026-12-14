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

final class TerminalRenderIntegrationUXLatencyBenchmarks: XCTestCase {
    private func requireBenchmarkOptIn() throws {
        let env = ProcessInfo.processInfo.environment
        let enabled = env["AIRTTY_P203_BENCH"] == "1" || env["AIRTTY_P204_BENCH"] == "1"
        try XCTSkipUnless(enabled, "Opt-in release UX benchmark (set AIRTTY_P203_BENCH=1 or AIRTTY_P204_BENCH=1)")
    }

    #if os(macOS)
    @MainActor
    func testUXColdAndWarmFirstFrameAndResumeLatency() async throws {
        try requireBenchmarkOptIn()
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("Metal device unavailable")
        }
        try XCTSkipIf(
            StandaloneMacMetalHost.isScreenLocked,
            "UX latency benchmark requires an unlocked visible display for real non-zero MTLDrawable.presentedTime"
        )
        let category = "normal_hardware_scanout"
        var prng = DeterministicPhasePRNG(seed: 0xC01D_F125_7001)

        // 1. Cold start first frame: explicit object-creation scope logged verbatim!
        // Scope timed [t0 -> first real presentedTime containing target marker]:
        //   StandaloneMacMetalHost(NSWindow + CAMetalLayer) + TerminalMetalRenderer(MetalPipelineSet + GlyphAtlas + ImageCache)
        //   + TerminalRowModel + TerminalWindowRenderThread + TerminalRenderSurface + bind(to:) + attachPane(surface:layer:).
        let probeHost = StandaloneMacMetalHost(device: device, widthPoints: 640, heightPoints: 384, paneCount: 1)
        let measuredHz = max(30, probeHost.screenMaxRefreshRateHz)
        let displayName = probeHost.window.screen?.localizedName ?? "Unknown"
        probeHost.teardown()
        let baseline = ProbeOptimalLatencyBaseline.current(displayHz: measuredHz)
        let periodMs = baseline.periodMs

        print("P2-04-UX-HOST display=\(displayName) display_hz=\(measuredHz) period_T_ms=\(String(format: "%.3f", periodMs)) screen_locked=false")
        print("P2-04-UX2-COLD-SCOPE objects=[StandaloneMacMetalHost(NSWindow+CAMetalLayer), TerminalMetalRenderer(Pipelines+GlyphAtlas+ImageCache), TerminalRowModel, TerminalWindowRenderThread, TerminalRenderSurface, bind(to:), attachPane]")

        let coldTargetCount = UXCorrelatedSampler.standardSampleCount
        var coldAcc = UXConditionSampleAccumulator(
            label: "ux2_cold_first_frame", absoluteTargetMs: 50.0,
            probeBaselineMs: baseline.coldNewWindowFirstFrameP95Ms, periodMs: periodMs, capacity: coldTargetCount
        )
        var coldHostNs: [UInt64] = []; var coldRenderInitNs: [UInt64] = []
        var coldKernelOnlyNs: [UInt64] = []; var coldCommitToPresNs: [UInt64] = []
        var coldActiveAtPres = 0; var coldKeyAtPres = 0; var coldUnoccludedAtPres = 0
        for trial in 0..<coldTargetCount {
            await RenderTestOneShotTimer.wait(duration: prng.nextPhaseDelay(periodMs: periodMs))
            let driver = RealTerminalParserDriver(options: TerminalOptions(cols: 80, rows: 24, scrollback: 1_000))
            let marker = "COLD_TRIAL_\(trial)"
            await driver.feedAsync("\(marker) 你好，AirTTY\r\n")

            let t0 = CACurrentMediaTime()
            let host = StandaloneMacMetalHost(device: device, widthPoints: 640, heightPoints: 384, paneCount: 1)
            let tHostDone = CACurrentMediaTime()
            let layer = try XCTUnwrap(host.layers.first)
            let renderer = try TerminalMetalRenderer(device: device)
            let tRendererDone = CACurrentMediaTime()
            let backend = ObservingMetalGPUBackend(renderer: renderer)
            let rowModel = ThreadRecordingRowModel()
            let windowThread = TerminalWindowRenderThread(name: "ux.cold.\(trial)", view: host.rootView, gpuBackend: backend)
            let size = TerminalPixelSize(width: Int(layer.drawableSize.width), height: Int(layer.drawableSize.height))
            let pres = TerminalRenderFixtureBuilder.makePresentation(cols: 80, rows: 24, scale: Double(host.scale))
            let surface = TerminalRenderSurface(
                rowModel: rowModel, gpuBackend: backend, presentation: pres,
                policy: TerminalSurfacePolicyState(displayMaxRefreshRateHz: measuredHz, drawableSize: size)
            )
            surface.bind(to: driver.source)
            windowThread.attachPane(surface: surface, layer: layer)
            StandaloneMacMetalHost.flushAppKitEvents()

            let sessionID = driver.source.sourceID
            let matched = await backend.asyncSignal.wait(timeout: 5.0) {
                backend.firstRealPresentation(after: 0) { rec in
                    rec.event.token.sessionID == sessionID
                        && rec.event.correlation.isEffectiveContentChange
                        && (rec.submitted?.snapshot.visibleText().contains(marker) ?? false)
                } != nil
            }
            let dropped = backend.droppedPresentationCount(after: 0, sessionID: sessionID)
            let latNs: UInt64?
            if matched, let rec = backend.firstRealPresentation(after: 0, matching: {
                $0.event.token.sessionID == sessionID
                    && $0.event.correlation.isEffectiveContentChange
                    && ($0.submitted?.snapshot.visibleText().contains(marker) ?? false)
            }) {
                if NSApplication.shared.isActive { coldActiveAtPres += 1 }
                if host.window.isKeyWindow { coldKeyAtPres += 1 }
                if host.window.occlusionState.contains(.visible) { coldUnoccludedAtPres += 1 }
                latNs = UInt64(max(0, rec.event.presentedTime - t0) * 1_000_000_000.0)
                coldHostNs.append(UInt64(max(0, tHostDone - t0) * 1_000_000_000.0))
                coldRenderInitNs.append(UInt64(max(0, tRendererDone - tHostDone) * 1_000_000_000.0))
                coldKernelOnlyNs.append(UInt64(max(0, rec.event.presentedTime - tHostDone) * 1_000_000_000.0))
                if let subM = rec.event.correlation.submittedMediaTime {
                    coldCommitToPresNs.append(UInt64(max(0, rec.event.presentedTime - subM) * 1_000_000_000.0))
                }
            } else {
                let d = surface.diagnostics.snapshot()
                print("P2-04-UX2-COLD-TIMEOUT trial=\(trial) submits=\(d.submittedFrames) completes=\(d.gpuCompletedFrames) presents=\(d.presentedFrames) dropped=\(d.droppedFrames) failed=\(d.failedSubmissions) size=\(size.width)x\(size.height) \(host.foregroundStatusSummary)")
                fflush(stdout)
                latNs = nil
            }
            coldAcc.record(latencyNs: latNs, droppedDuringSample: dropped)

            surface.invalidate()
            windowThread.invalidate()
            host.teardown()
            driver.close()
        }
        print("P2-04-UX2-COLD-FG display=\(displayName) active=\(coldActiveAtPres)/\(coldTargetCount) key=\(coldKeyAtPres)/\(coldTargetCount) unoccluded_at_present=\(coldUnoccludedAtPres)/\(coldTargetCount)")
        print(BenchmarkLatencyStats(label: "ux2_cold_host_nswindow", samplesNs: coldHostNs, budgetMs: 30.0).formattedLine(category: category))
        print(BenchmarkLatencyStats(label: "ux2_cold_renderer_init", samplesNs: coldRenderInitNs, budgetMs: 20.0).formattedLine(category: category))
        print(BenchmarkLatencyStats(label: "ux2_cold_commit_to_pres", samplesNs: coldCommitToPresNs, budgetMs: 36.0).formattedLine(category: category))
        var coldKernelAcc = UXConditionSampleAccumulator(
            label: "ux2_cold_kernel_only_to_pres", absoluteTargetMs: 50.0,
            probeBaselineMs: baseline.coldNewWindowAfterWindowP95Ms, periodMs: periodMs, capacity: coldTargetCount
        )
        for (idx, ns) in coldKernelOnlyNs.enumerated() {
            coldKernelAcc.record(latencyNs: ns, droppedDuringSample: idx == 0 ? coldAcc.dropped : 0)
        }
        for _ in 0..<coldAcc.timedOut { coldKernelAcc.record(latencyNs: nil, droppedDuringSample: 0) }
        coldKernelAcc.reportAndAssert(category: category, expectedIssued: coldTargetCount, enforceLatencyBudget: true)
        coldAcc.reportAndAssert(category: category, expectedIssued: coldTargetCount, enforceLatencyBudget: true)

        // 2. Warm new pane (1,000 random display-phase samples, strictly correlated by submissionID + marker text)
        let host = StandaloneMacMetalHost(device: device, widthPoints: 640, heightPoints: 384, paneCount: 2)
        defer { host.teardown() }
        let renderer = try TerminalMetalRenderer(device: device)
        let backend = ObservingMetalGPUBackend(renderer: renderer)
        let windowThread = TerminalWindowRenderThread(name: "ux.warm", view: host.rootView, gpuBackend: backend)
        defer { windowThread.invalidate() }

        let layer0 = host.layers[0]
        let size0 = TerminalPixelSize(width: Int(layer0.drawableSize.width), height: Int(layer0.drawableSize.height))
        let pres = TerminalRenderFixtureBuilder.makePresentation(cols: 40, rows: 24, scale: Double(host.scale))
        let driver0 = RealTerminalParserDriver(options: TerminalOptions(cols: 40, rows: 24, scrollback: 1_000))
        defer { driver0.close() }
        let resumeMarker = "WARM_HOST_RESUME_ANCHOR"
        await driver0.feedAsync("\(resumeMarker)\r\n")
        let surface0 = TerminalRenderSurface(
            rowModel: TerminalRowModel(), gpuBackend: backend, presentation: pres,
            policy: TerminalSurfacePolicyState(displayMaxRefreshRateHz: measuredHz, drawableSize: size0)
        )
        defer { surface0.invalidate() }
        surface0.bind(to: driver0.source)
        windowThread.attachPane(surface: surface0, layer: layer0)
        StandaloneMacMetalHost.flushAppKitEvents()
        let primed = await backend.asyncSignal.wait(timeout: 5.0) {
            backend.firstRealPresentation(after: 0) { $0.submitted?.snapshot.visibleText().contains(resumeMarker) ?? false } != nil
        }
        XCTAssertTrue(primed, "Warm host pane 0 must present initial frame")
        await host.ensureForegroundKeyWindowAsync()

        var warmAcc = UXConditionSampleAccumulator(
            label: "ux2_warm_new_pane", absoluteTargetMs: 2.0 * periodMs,
            probeBaselineMs: baseline.warmFirstFrameP95Ms, periodMs: periodMs
        )
        let layer1 = host.layers[1]
        let size1 = TerminalPixelSize(width: Int(layer1.drawableSize.width), height: Int(layer1.drawableSize.height))
        for i in 0..<UXCorrelatedSampler.standardSampleCount {
            await RenderTestOneShotTimer.wait(duration: prng.nextPhaseDelay(periodMs: periodMs))
            let d = RealTerminalParserDriver(options: TerminalOptions(cols: 40, rows: 24, scrollback: 200))
            let marker = "WARM_PANE_\(i)"
            await d.feedAsync("\(marker)\r\n")
            let baseCount = backend.presentedRecordCount
            let sessionID = d.source.sourceID
            let t0 = CACurrentMediaTime()
            let s = TerminalRenderSurface(
                rowModel: TerminalRowModel(), gpuBackend: backend, presentation: pres,
                policy: TerminalSurfacePolicyState(displayMaxRefreshRateHz: measuredHz, drawableSize: size1)
            )
            s.bind(to: d.source)
            windowThread.attachPane(surface: s, layer: layer1)
            let ok = await backend.asyncSignal.wait(timeout: 5.0) {
                backend.firstRealPresentation(after: baseCount) {
                    $0.event.token.sessionID == sessionID
                        && ($0.submitted?.snapshot.visibleText().contains(marker) ?? false)
                } != nil
            }
            let dropped = backend.droppedPresentationCount(after: baseCount, sessionID: sessionID)
            let latNs: UInt64?
            if ok, let rec = backend.firstRealPresentation(after: baseCount, matching: {
                $0.event.token.sessionID == sessionID && ($0.submitted?.snapshot.visibleText().contains(marker) ?? false)
            }) {
                latNs = UInt64(max(0, rec.event.presentedTime - t0) * 1_000_000_000.0)
            } else { latNs = nil }
            warmAcc.record(latencyNs: latNs, droppedDuringSample: dropped)

            _ = windowThread.detachPane(surfaceID: s.surfaceID)
            s.invalidate()
            d.close()
        }
        warmAcc.reportAndAssert(category: category, expectedIssued: UXCorrelatedSampler.standardSampleCount, enforceLatencyBudget: true)

        // 3. Resume visible WITHOUT new terminal output (1,000 random display-phase samples)
        backend.clearRecordedHistory()
        await host.ensureForegroundKeyWindowAsync()
        var resumeAcc = UXConditionSampleAccumulator(
            label: "ux2_resume_visible_no_output", absoluteTargetMs: 2.0 * periodMs,
            probeBaselineMs: baseline.warmFirstFrameP95Ms, periodMs: periodMs
        )
        var policy0 = TerminalSurfacePolicyState(displayMaxRefreshRateHz: measuredHz, drawableSize: size0)
        let session0 = driver0.source.sourceID
        let resumeDlBefore = surface0.diagnostics.snapshot().displayLinkWakeups
        var resumeActiveCount = 0; var resumeKeyCount = 0
        for _ in 0..<UXCorrelatedSampler.standardSampleCount {
            host.ensureForegroundKeyWindow()
            policy0.isVisible = false
            surface0.updatePolicy(policy0)
            windowThread.drainWakeupsSync()
            await RenderTestOneShotTimer.wait(duration: prng.nextPhaseDelay(periodMs: periodMs))

            let baseCount = backend.presentedRecordCount
            let t0 = CACurrentMediaTime()
            policy0.isVisible = true
            surface0.updatePolicy(policy0)
            let ok = await backend.asyncSignal.wait(timeout: 5.0) {
                backend.firstRealPresentation(after: baseCount) {
                    $0.event.token.sessionID == session0
                        && ($0.submitted?.snapshot.visibleText().contains(resumeMarker) ?? false)
                } != nil
            }
            let dropped = backend.droppedPresentationCount(after: baseCount, sessionID: session0)
            let latNs: UInt64?
            if ok, let rec = backend.firstRealPresentation(after: baseCount, matching: {
                $0.event.token.sessionID == session0
                    && ($0.submitted?.snapshot.visibleText().contains(resumeMarker) ?? false)
            }) {
                if NSApplication.shared.isActive { resumeActiveCount += 1 }
                if host.window.isKeyWindow { resumeKeyCount += 1 }
                latNs = UInt64(max(0, rec.event.presentedTime - t0) * 1_000_000_000.0)
            } else { latNs = nil }
            resumeAcc.record(latencyNs: latNs, droppedDuringSample: dropped)
        }
        let resumeDlAfter = surface0.diagnostics.snapshot().displayLinkWakeups
        print("P2-04-UX2-RESUME-DIAG active=\(resumeActiveCount)/\(UXCorrelatedSampler.standardSampleCount) key=\(resumeKeyCount)/\(UXCorrelatedSampler.standardSampleCount) dlWakeups=\(resumeDlAfter - resumeDlBefore)")
        resumeAcc.reportAndAssert(category: category, expectedIssued: UXCorrelatedSampler.standardSampleCount, enforceLatencyBudget: true)
    }

    @MainActor
    func testUXInteractionLatencyFourConditions() async throws {
        try requireBenchmarkOptIn()
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("Metal device unavailable")
        }
        try XCTSkipIf(
            StandaloneMacMetalHost.isScreenLocked,
            "UX interaction benchmark requires an unlocked visible display for real non-zero MTLDrawable.presentedTime"
        )
        let category = "normal_hardware_scanout"
        var prng = DeterministicPhasePRNG(seed: 0xBEEF_1234_5678)

        // Part A: Idle >= 500 ms first input — 12-pane staggered (1,000 samples each) + true single-pane full-silence control (60 each)
        try await runIdle500msFirstInputSuite(device: device, category: category, prng: &prng)

        // Part B: Continuous, Same-Pane Flood, and Sibling-Pane Flood (1,000 random-phase samples each for Echo, Scroll, Drag-Select)
        try await runActiveAndFloodInteractionSuite(device: device, category: category, prng: &prng)
    }
    #endif
}
