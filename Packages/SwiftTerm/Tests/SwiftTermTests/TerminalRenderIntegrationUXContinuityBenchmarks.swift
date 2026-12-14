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

final class TerminalRenderIntegrationUXContinuityBenchmarks: XCTestCase {
    private func requireBenchmarkOptIn() throws {
        let env = ProcessInfo.processInfo.environment
        let enabled = env["AIRTTY_P203_BENCH"] == "1" || env["AIRTTY_P204_BENCH"] == "1"
        try XCTSkipUnless(enabled, "Opt-in release UX benchmark (set AIRTTY_P203_BENCH=1 or AIRTTY_P204_BENCH=1)")
    }

    #if os(macOS)
    @MainActor
    func testUXContinuity100kLinesAnd50MiBConcurrentScroll() async throws {
        try requireBenchmarkOptIn()
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("Metal device unavailable")
        }
        try XCTSkipIf(
            StandaloneMacMetalHost.isScreenLocked,
            "UX continuity benchmark requires an unlocked visible display for real hardware scanout"
        )
        let host = StandaloneMacMetalHost(device: device, widthPoints: 720, heightPoints: 480, paneCount: 1)
        defer { host.teardown() }
        let hz = max(30, host.screenMaxRefreshRateHz)
        let periodMs = 1_000.0 / Double(hz)

        let driver = RealTerminalParserDriver(
            options: TerminalOptions(cols: 120, rows: 40, convertEol: true, scrollback: 100_000),
            label: "ux.continuity.parser"
        )
        defer { driver.close() }

        let block = (0..<1_000).map { "HistLine \($0) 你好AirTTY 0123456789 abcdefghij\r\n" }.joined()
        let blockBytes = Array(block.utf8)
        for _ in 0..<100 {
            driver.guardState.withLock { $0.feed(byteArray: blockBytes) }
        }
        _ = driver.guardState.drainEvents()

        let renderer = try TerminalMetalRenderer(device: device)
        let backend = ObservingMetalGPUBackend(renderer: renderer)
        let windowThread = TerminalWindowRenderThread(name: "ux.continuity.win", view: host.rootView, gpuBackend: backend)
        defer { windowThread.invalidate() }
        let layer = try XCTUnwrap(host.layers.first)
        let size = TerminalPixelSize(width: Int(layer.drawableSize.width), height: Int(layer.drawableSize.height))
        var pres = TerminalRenderFixtureBuilder.makePresentation(cols: 120, rows: 40, scale: Double(host.scale))
        let surface = TerminalRenderSurface(
            rowModel: TerminalRowModel(), gpuBackend: backend, presentation: pres,
            policy: TerminalSurfacePolicyState(displayMaxRefreshRateHz: hz, drawableSize: size)
        )
        defer { surface.invalidate() }
        surface.bind(to: driver.source)
        await host.ensureForegroundKeyWindowAsync()
        windowThread.attachPane(surface: surface, layer: layer)
        StandaloneMacMetalHost.flushAppKitEvents()
        let primed = await backend.asyncSignal.wait(timeout: 5.0) {
            surface.diagnostics.snapshot().presentedFrames >= 1
        }
        XCTAssertTrue(primed, "Continuity host must present initial frame")
        await host.ensureForegroundKeyWindowAsync()
        print("P2-04-UX4-HOST \(host.foregroundStatusSummary)")
        _ = driver.guardState.scroll(.lines(-2_000))
        backend.clearRecordedHistory()
        surface.diagnostics.reset()

        // Build real 50 MiB stream and guarantee continuous active overlap throughout the ENTIRE 3.0s scroll window!
        let targetBytes = 50 * 1024 * 1024
        let unit = Array("Stream50MiB 0123456789 你好，AirTTY abcdefghijklmnopqrstuvwxyz\r\n".utf8)
        var corpus: [UInt8] = []
        corpus.reserveCapacity(targetBytes)
        while corpus.count < targetBytes {
            corpus.append(contentsOf: unit.prefix(targetBytes - corpus.count))
        }
        let topUpChunk = Array(corpus.prefix(4 * 1024 * 1024))
        let keepFeeding = OSAllocatedUnfairLock(initialState: true)
        let bytesAtStart = driver.totalConsumedBytes
        let feedCompletedSignal = RenderTestAsyncSignal()
        let fiftyMiBReached = OSAllocatedUnfairLock(initialState: false)

        @Sendable func feedNextTopUpIfActive() {
            if driver.totalConsumedBytes - bytesAtStart >= UInt64(targetBytes) {
                fiftyMiBReached.withLock { $0 = true }
                feedCompletedSignal.signal()
            }
            guard keepFeeding.withLock({ $0 }) else { return }
            driver.enqueue(bytes: topUpChunk) { feedNextTopUpIfActive() }
        }
        driver.enqueue(bytes: corpus) { feedNextTopUpIfActive() }

        // Bounded event-driven scroll timer at 2x display cadence (e.g. 120 Hz trackpad events on 60 Hz display)
        // preventing timer-vs-VSync beat-frequency starvation while keeping zero busy-polling!
        let scrollIntervalNs = max(4_000_000, 1_000_000_000 / (hz * 2))
        let stepBox = OSAllocatedUnfairLock(initialState: 0)
        let scrollTimer = DispatchSource.makeTimerSource(flags: .strict, queue: .main)
        scrollTimer.schedule(deadline: .now(), repeating: .nanoseconds(scrollIntervalNs), leeway: .microseconds(500))
        scrollTimer.setEventHandler {
            MainActor.assumeIsolated {
                let step = stepBox.withLock { s -> Int in s += 1; return s }
                let delta = (step % 60 < 30) ? -4 : 4
                _ = driver.guardState.scroll(.lines(delta))
                pres.interaction.interactionRevision += 1
                pres.interaction.isInteractiveGestureActive = true
                pres.interaction.lastInputActivityTime = .now
                pres.transform.transformRevision += 1
                pres.transform.subrowOffset = Double(step % 6) * 1.25
                surface.updatePresentation(pres)
            }
        }
        scrollTimer.resume()

        // Run for at least 3.0 s AND until full 50 MiB has been parsed concurrently while scrolling!
        await RenderTestOneShotTimer.wait(duration: .seconds(3))
        if !fiftyMiBReached.withLock({ $0 }) {
            _ = await feedCompletedSignal.wait(timeout: 20.0) { fiftyMiBReached.withLock { $0 } }
        }
        scrollTimer.cancel()
        keepFeeding.withLock { $0 = false }
        let bytesConsumedDuringScroll = driver.totalConsumedBytes - bytesAtStart

        // Strictly verify EVERY counted frame is a real non-zero presentation AND genuine visual content change!
        let records = backend.presentedRecords
        var effectiveTimes: [CFTimeInterval] = []
        var prevTopLine: Int?
        var prevSubrow: Double?
        var prevTextRevision: UInt64?
        var duplicateContentFrames = 0
        for rec in records {
            guard rec.event.presentedTime > 0,
                  rec.event.correlation.nonScreenCompletionKind == nil,
                  rec.event.correlation.isEffectiveContentChange,
                  let snap = rec.submitted?.snapshot else { continue }
            let changed = (prevTopLine != snap.viewportStartLine)
                || (prevSubrow != snap.layout.subrowOffset)
                || (prevTextRevision != snap.textContentRevision)
            if changed {
                effectiveTimes.append(rec.event.presentedTime)
                prevTopLine = snap.viewportStartLine
                prevSubrow = snap.layout.subrowOffset
                prevTextRevision = snap.textContentRevision
            } else {
                duplicateContentFrames += 1
            }
        }
        effectiveTimes.sort()

        var intervalsNs: [UInt64] = []
        var stallsOver50Ms = 0
        if effectiveTimes.count >= 2 {
            for i in 1..<effectiveTimes.count {
                let dtSec = max(0, effectiveTimes[i] - effectiveTimes[i - 1])
                intervalsNs.append(UInt64(dtSec * 1_000_000_000.0))
                if dtSec > 0.050 { stallsOver50Ms += 1 }
            }
        }
        var worst1sCount = effectiveTimes.count
        var slidingWindowsChecked = 0
        if let first = effectiveTimes.first, let last = effectiveTimes.last, last - first >= 1.0 {
            worst1sCount = Int.max
            var right = 0
            for left in 0..<effectiveTimes.count {
                let winEnd = effectiveTimes[left] + 1.0
                if winEnd > last { break }
                while right < effectiveTimes.count && effectiveTimes[right] <= winEnd { right += 1 }
                worst1sCount = min(worst1sCount, right - left)
                slidingWindowsChecked += 1
            }
        }
        let spanSec = (effectiveTimes.last ?? 0) - (effectiveTimes.first ?? 0)
        let avgFPS = spanSec > 0 ? Double(effectiveTimes.count) / spanSec : 0
        let intervalStats = BenchmarkLatencyStats(label: "ux4_frame_interval", samplesNs: intervalsNs, budgetMs: 2.0 * periodMs)
        let minRequiredFPS = hz >= 100 ? 110 : 55

        let d4 = surface.diagnostics.snapshot()
        let cacheTotal = d4.rowCacheHits + d4.rowCacheMisses
        let cacheHitPct = cacheTotal > 0 ? (Double(d4.rowCacheHits) * 100.0 / Double(cacheTotal)) : 0
        print(
            String(
                format: "P2-04-UX4-CONTINUITY [normal_hardware_scanout] hz=%d T=%.3fms effectiveFrames=%d dupFiltered=%d bytesDuringScroll=%llu span=%.3fs avgFPS=%.2f worst1s=%d windows=%d minReqFPS=%d stallsOver50ms=%d",
                hz, periodMs, effectiveTimes.count, duplicateContentFrames, bytesConsumedDuringScroll,
                spanSec, avgFPS, worst1sCount, slidingWindowsChecked, minRequiredFPS, stallsOver50Ms
            )
        )
        print(
            String(
                format: "P2-04-UX4-DIAG submits=%llu presents=%llu dropped=%llu dlWakeups=%llu idlePauses=%llu prePrep=%llu dlWaitP95=%.2fms shapeP95=%.2fms encodeP95=%.2fms gpuP95=%.2fms lockHoldMax=%.3fms cacheHit=%.1f%%",
                d4.submittedFrames, d4.presentedFrames, d4.droppedFrames, d4.displayLinkWakeups, d4.idlePauses,
                d4.prePreparedFrames, Double(d4.displayLinkWaitStats.p95Nanoseconds) / 1_000_000.0,
                Double(d4.shapeStats.p95Nanoseconds) / 1_000_000.0, Double(d4.encodeStats.p95Nanoseconds) / 1_000_000.0,
                Double(d4.gpuCompleteStats.p95Nanoseconds) / 1_000_000.0, Double(d4.lockHoldStats.maxNanoseconds) / 1_000_000.0,
                cacheHitPct
            )
        )
        print(intervalStats.formattedLine(category: "normal_hardware_scanout"))
        fflush(stdout)

        XCTAssertGreaterThanOrEqual(bytesConsumedDuringScroll, UInt64(targetBytes), "Full 50 MiB stream must overlap active scrolling")
        XCTAssertGreaterThan(slidingWindowsChecked, 0, "Must evaluate sliding 1-second windows over >= 1s span")
        XCTAssertGreaterThanOrEqual(worst1sCount, minRequiredFPS, "Every sliding 1-second window must meet >= \(minRequiredFPS) effective fps")
        XCTAssertLessThanOrEqual(intervalStats.p99Ms, 2.0 * periodMs + 0.25, "UX #4 frame interval P99 must be <= 2T")
        XCTAssertLessThanOrEqual(intervalStats.maxMs, 4.0 * periodMs + 0.25, "UX #4 max adjacent effective frame interval must be <= 4T")
        XCTAssertEqual(stallsOver50Ms, 0, "UX #4 stalls > 50 ms must be 0")
    }

    @MainActor
    func testUXFontThemeSwitch100kResizeReflowAndVisibleIdle() async throws {
        try requireBenchmarkOptIn()
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("Metal device unavailable")
        }
        try XCTSkipIf(
            StandaloneMacMetalHost.isScreenLocked,
            "UX appearance/idle benchmark requires an unlocked visible display"
        )
        let host = StandaloneMacMetalHost(device: device, widthPoints: 640, heightPoints: 384, paneCount: 1)
        defer { host.teardown() }
        let hz = max(30, host.screenMaxRefreshRateHz)
        let baseline = ProbeOptimalLatencyBaseline.current(displayHz: hz)
        let periodMs = baseline.periodMs
        let category = "normal_hardware_scanout"
        var prng = DeterministicPhasePRNG(seed: 0xF047_7E4E_0001)

        let renderer = try TerminalMetalRenderer(device: device)
        let backend = ObservingMetalGPUBackend(renderer: renderer)
        let windowThread = TerminalWindowRenderThread(name: "ux.visual.resize", view: host.rootView, gpuBackend: backend)
        defer { windowThread.invalidate() }
        let driver = RealTerminalParserDriver(options: TerminalOptions(cols: 80, rows: 24, scrollback: 100_000))
        defer { driver.close() }
        await driver.feedAsync((0..<24).map { "Visual line \($0) 你好 => != ┌─┐ █▀▄\r\n" }.joined())

        let layer = try XCTUnwrap(host.layers.first)
        let size = TerminalPixelSize(width: Int(layer.drawableSize.width), height: Int(layer.drawableSize.height))
        var pres = TerminalRenderFixtureBuilder.makePresentation(cols: 80, rows: 24, scale: Double(host.scale))
        let surface = TerminalRenderSurface(
            rowModel: TerminalRowModel(), gpuBackend: backend, presentation: pres,
            policy: TerminalSurfacePolicyState(displayMaxRefreshRateHz: hz, drawableSize: size)
        )
        defer { surface.invalidate() }
        surface.bind(to: driver.source)
        windowThread.attachPane(surface: surface, layer: layer)
        let primed = await backend.asyncSignal.wait(timeout: 5.0) { surface.diagnostics.snapshot().presentedFrames >= 1 }
        XCTAssertTrue(primed)
        await host.ensureForegroundKeyWindowAsync()

        let sessionID = driver.source.sourceID
        let bindingGen = surface.activeGenerations.bindingGeneration
        let n = UXCorrelatedSampler.standardSampleCount

        // 1. Font switch (1,000 random display-phase samples, strictly matched by target layoutRevision on submissionID)
        print("P2-04-UX8-HOST \(host.foregroundStatusSummary)")
        let fontDiagBefore = surface.diagnostics.snapshot()
        var fontCommitNs: [UInt64] = []; var fontScanoutNs: [UInt64] = []
        var fontAcc = UXConditionSampleAccumulator(
            label: "ux8_font_switch", absoluteTargetMs: 50.0,
            probeBaselineMs: baseline.discreteRandomInputP95Ms, periodMs: periodMs
        )
        let fontSizes: [Double] = [12, 13, 14, 15, 16]
        for i in 0..<n {
            await RenderTestOneShotTimer.wait(duration: prng.nextPhaseDelay(periodMs: periodMs))
            pres.layout.layoutRevision += 1
            pres.layout.layout.revision = pres.layout.layoutRevision
            pres.layout.font.pointSize = fontSizes[i % fontSizes.count]
            let targetRev = pres.layout.layoutRevision
            let baseCount = backend.presentedRecordCount
            let t0 = CACurrentMediaTime()
            surface.updatePresentation(pres)
            let ok = await backend.asyncSignal.wait(timeout: 5.0) {
                backend.firstRealPresentation(after: baseCount) {
                    $0.event.token.sessionID == sessionID
                        && $0.event.token.bindingGeneration == bindingGen
                        && $0.submitted?.layoutRevision == targetRev
                        && $0.submitted?.snapshot.layout.revision == targetRev
                } != nil
            }
            let dropped = backend.droppedPresentationCount(after: baseCount, sessionID: sessionID)
            let latNs: UInt64?
            if ok, let rec = backend.firstRealPresentation(after: baseCount, matching: {
                $0.event.token.sessionID == sessionID
                    && $0.event.token.bindingGeneration == bindingGen
                    && $0.submitted?.layoutRevision == targetRev
                    && $0.submitted?.snapshot.layout.revision == targetRev
            }) {
                latNs = UInt64(max(0, rec.event.presentedTime - t0) * 1_000_000_000.0)
                if let subM = rec.event.correlation.submittedMediaTime {
                    fontCommitNs.append(UInt64(max(0, subM - t0) * 1_000_000_000.0))
                    fontScanoutNs.append(UInt64(max(0, rec.event.presentedTime - subM) * 1_000_000_000.0))
                }
            } else { latNs = nil }
            fontAcc.record(latencyNs: latNs, droppedDuringSample: dropped)
        }
        let fontDiagAfter = surface.diagnostics.snapshot()
        let fCommitSt = BenchmarkLatencyStats(label: "ux8_font_t0_to_commit", samplesNs: fontCommitNs, budgetMs: 8.0)
        let fScanSt = BenchmarkLatencyStats(label: "ux8_font_commit_to_pres", samplesNs: fontScanoutNs, budgetMs: 36.0)
        print(fCommitSt.formattedLine(category: category))
        print(fScanSt.formattedLine(category: category))
        print(
            String(
                format: "P2-04-UX8-FONT-DIAG submits=%llu presents=%llu dlWakeups=%llu dlWaitCount=%llu dlWaitP95=%.2fms shapeP95=%.2fms encodeP95=%.2fms",
                fontDiagAfter.submittedFrames - fontDiagBefore.submittedFrames,
                fontDiagAfter.presentedFrames - fontDiagBefore.presentedFrames,
                fontDiagAfter.displayLinkWakeups - fontDiagBefore.displayLinkWakeups,
                fontDiagAfter.displayLinkWaitStats.sampleCount - fontDiagBefore.displayLinkWaitStats.sampleCount,
                Double(fontDiagAfter.displayLinkWaitStats.p95Nanoseconds) / 1_000_000.0,
                Double(fontDiagAfter.shapeStats.p95Nanoseconds) / 1_000_000.0,
                Double(fontDiagAfter.encodeStats.p95Nanoseconds) / 1_000_000.0
            )
        )
        fontAcc.reportAndAssert(category: category, expectedIssued: n, enforceLatencyBudget: true)

        // 2. Atomic Light/Dark Theme Switch (1,000 random display-phase samples, matched by appearanceRevision + polarity)
        await host.ensureForegroundKeyWindowAsync()
        let themeDiagBefore = surface.diagnostics.snapshot()
        var themeCommitNs: [UInt64] = []; var themeScanoutNs: [UInt64] = []
        var themeCommitToGPUNs: [UInt64] = []; var themeGPUDurNs: [UInt64] = []
        var themeActiveCount = 0; var themeKeyCount = 0
        var themeAcc = UXConditionSampleAccumulator(
            label: "ux8_theme_switch_atomic", absoluteTargetMs: 2.0 * periodMs,
            probeBaselineMs: baseline.discreteRandomInputP95Ms, periodMs: periodMs
        )
        for i in 0..<n {
            await RenderTestOneShotTimer.wait(duration: prng.nextPhaseDelay(periodMs: periodMs))
            let isLight = (i % 2 == 0)
            pres.appearance.appearanceRevision += 1
            pres.appearance.isDarkAppearance = !isLight
            pres.appearance.defaultBackground = isLight
                ? TerminalFrameColor(red8: 245, green8: 245, blue8: 245)
                : TerminalFrameColor(red8: 10, green8: 13, blue8: 18)
            pres.appearance.defaultForeground = isLight
                ? TerminalFrameColor(red8: 15, green8: 15, blue8: 20)
                : TerminalFrameColor(red8: 235, green8: 240, blue8: 245)
            let targetRev = pres.appearance.appearanceRevision
            let baseCount = backend.presentedRecordCount
            let t0 = CACurrentMediaTime()
            surface.updatePresentation(pres)
            let matches: @Sendable (ObservingMetalGPUBackend.PresentedRecord) -> Bool = { rec in
                guard rec.event.token.sessionID == sessionID,
                      rec.event.token.bindingGeneration == bindingGen,
                      let sub = rec.submitted,
                      sub.appearanceRevision == targetRev else { return false }
                return isLight ? sub.clearColor.r > 0.5 : sub.clearColor.r < 0.2
            }
            let ok = await backend.asyncSignal.wait(timeout: 5.0) { backend.firstRealPresentation(after: baseCount, matching: matches) != nil }
            let dropped = backend.droppedPresentationCount(after: baseCount, sessionID: sessionID)
            let latNs: UInt64?
            if ok, let rec = backend.firstRealPresentation(after: baseCount, matching: matches) {
                if NSApplication.shared.isActive { themeActiveCount += 1 }
                if host.window.isKeyWindow { themeKeyCount += 1 }
                latNs = UInt64(max(0, rec.event.presentedTime - t0) * 1_000_000_000.0)
                if let subM = rec.event.correlation.submittedMediaTime {
                    themeCommitNs.append(UInt64(max(0, subM - t0) * 1_000_000_000.0))
                    themeScanoutNs.append(UInt64(max(0, rec.event.presentedTime - subM) * 1_000_000_000.0))
                    if let gEnd = rec.event.correlation.gpuEndTime {
                        themeCommitToGPUNs.append(UInt64(max(0, gEnd - subM) * 1_000_000_000.0))
                    }
                }
                if let gStart = rec.event.correlation.gpuStartTime, let gEnd = rec.event.correlation.gpuEndTime {
                    themeGPUDurNs.append(UInt64(max(0, gEnd - gStart) * 1_000_000_000.0))
                }
            } else { latNs = nil }
            themeAcc.record(latencyNs: latNs, droppedDuringSample: dropped)
        }
        let themeDiagAfter = surface.diagnostics.snapshot()
        let tCommitSt = BenchmarkLatencyStats(label: "ux8_theme_t0_to_commit", samplesNs: themeCommitNs, budgetMs: 8.0)
        let tScanSt = BenchmarkLatencyStats(label: "ux8_theme_commit_to_pres", samplesNs: themeScanoutNs, budgetMs: 36.0)
        let tC2GSt = BenchmarkLatencyStats(label: "ux8_theme_commit_to_gpuEnd", samplesNs: themeCommitToGPUNs, budgetMs: 8.0)
        let tGPUSt = BenchmarkLatencyStats(label: "ux8_theme_gpu_dur", samplesNs: themeGPUDurNs, budgetMs: 4.0)
        print("P2-04-UX8-THEME-FG active=\(themeActiveCount)/\(n) key=\(themeKeyCount)/\(n) \(host.foregroundStatusSummary)")
        print(tCommitSt.formattedLine(category: category))
        print(tScanSt.formattedLine(category: category))
        print(tC2GSt.formattedLine(category: category))
        print(tGPUSt.formattedLine(category: category))
        print(
            String(
                format: "P2-04-UX8-THEME-DIAG submits=%llu presents=%llu dlWakeups=%llu dlWaitCount=%llu dlWaitP95=%.2fms shapeP95=%.2fms encodeP95=%.2fms",
                themeDiagAfter.submittedFrames - themeDiagBefore.submittedFrames,
                themeDiagAfter.presentedFrames - themeDiagBefore.presentedFrames,
                themeDiagAfter.displayLinkWakeups - themeDiagBefore.displayLinkWakeups,
                themeDiagAfter.displayLinkWaitStats.sampleCount - themeDiagBefore.displayLinkWaitStats.sampleCount,
                Double(themeDiagAfter.displayLinkWaitStats.p95Nanoseconds) / 1_000_000.0,
                Double(themeDiagAfter.shapeStats.p95Nanoseconds) / 1_000_000.0,
                Double(themeDiagAfter.encodeStats.p95Nanoseconds) / 1_000_000.0
            )
        )
        themeAcc.reportAndAssert(category: category, expectedIssued: n, enforceLatencyBudget: true)

        // 3. 100k-line continuous resize reflow (zero busy-polling; bounded event-driven scroll timer!)
        let block = Array((0..<1_000).map { "ReflowLine \($0) 0123456789 abcdefghijklmnop\r\n" }.joined().utf8)
        for _ in 0..<100 { driver.guardState.withLock { $0.feed(byteArray: block) } }
        _ = driver.guardState.drainEvents()

        let scrollWaits = OSAllocatedUnfairLock(initialState: [UInt64]())
        let scrollHolds = OSAllocatedUnfairLock(initialState: [UInt64]())
        let scrollTimer = DispatchSource.makeTimerSource(flags: .strict, queue: .main)
        scrollTimer.schedule(deadline: .now(), repeating: .milliseconds(4), leeway: .microseconds(500))
        scrollTimer.setEventHandler {
            MainActor.assumeIsolated {
                let sm = RealTerminalParserDriver.measureScroll(guardState: driver.guardState, request: .lines(-1))
                scrollWaits.withLock { $0.append(sm.waitNs) }
                scrollHolds.withLock { $0.append(sm.holdNs) }
            }
        }
        scrollTimer.resume()

        let widths = [72, 88, 64, 100, 80, 96, 76, 104, 84, 92]
        var resizeWaits: [UInt64] = [], resizeHolds: [UInt64] = [], resizeOffLocks: [UInt64] = []
        for cols in widths {
            let m = await driver.measureResizeAsync(cols: cols, rows: 24)
            resizeWaits.append(m.totalWaitNs); resizeHolds.append(m.maxSingleHoldNs); resizeOffLocks.append(m.offLockNs)
        }
        scrollTimer.cancel()
        let resizeHoldStats = BenchmarkLatencyStats(label: "ux6_100k_resize_reflow_hold", samplesNs: resizeHolds, budgetMs: 0.5)
        let scrollWaitStats = BenchmarkLatencyStats(label: "ux6_100k_resize_scroll_wait", samplesNs: scrollWaits.withLock { $0 }, budgetMs: 2.0)
        let scrollHoldStats = BenchmarkLatencyStats(label: "ux6_100k_resize_scroll_hold", samplesNs: scrollHolds.withLock { $0 }, budgetMs: 0.5)
        print(BenchmarkLatencyStats(label: "ux6_100k_resize_reflow_wait", samplesNs: resizeWaits, budgetMs: 2.0).formattedLine())
        print(resizeHoldStats.formattedLine())
        print(BenchmarkLatencyStats(label: "ux6_100k_resize_reflow_offlock", samplesNs: resizeOffLocks, budgetMs: 80.0).formattedLine())
        print(scrollWaitStats.formattedLine())
        print(scrollHoldStats.formattedLine())
        XCTAssertEqual(resizeHoldStats.overBudgetCount, 0, "100k resize single lock-hold over-budget count must be 0")
        XCTAssertLessThanOrEqual(resizeHoldStats.maxMs, 0.5, "100k resize single lock-hold max must be <= 0.5 ms")
        XCTAssertEqual(scrollHoldStats.overBudgetCount, 0, "100k resize concurrent scroll lock-hold over-budget count must be 0")
        XCTAssertLessThanOrEqual(scrollWaitStats.p95Ms, 2.0, "100k resize concurrent scroll wait P95 must be <= 2.0 ms")

        // 4. UX #10 Real extended idle windows (5.0s visible non-blinking + 5.0s hidden under live output -> 0 wakeups & 0 submits!)
        var idlePolicy = TerminalSurfacePolicyState(
            isVisible: true, isFocused: true, displayMaxRefreshRateHz: hz, drawableSize: size,
            accessibility: TerminalAccessibilityPreferences(prefersNonBlinkingCursor: true)
        )
        pres.accessibility.prefersNonBlinkingCursor = true
        surface.updatePresentation(pres)
        surface.updatePolicy(idlePolicy)
        await RenderTestOneShotTimer.wait(duration: .milliseconds(700))

        let submitsVisStart = backend.submissions.count
        let wakeupsVisStart = surface.diagnostics.snapshot().displayLinkWakeups
        await RenderTestOneShotTimer.wait(duration: .seconds(5))
        let submitsDuringVisibleIdle = backend.submissions.count - submitsVisStart
        let wakeupsDuringVisibleIdle = surface.diagnostics.snapshot().displayLinkWakeups - wakeupsVisStart
        XCTAssertEqual(submitsDuringVisibleIdle, 0, "5s visible idle (blink OFF) must issue 0 GPU submits")
        XCTAssertEqual(wakeupsDuringVisibleIdle, 0, "5s visible idle (blink OFF) must trigger 0 display-link wakeups")

        // Hidden surface under ACTIVE live terminal output for 5.0s -> 0 display-link wakeups AND 0 GPU submits!
        idlePolicy.isVisible = false
        surface.updatePolicy(idlePolicy)
        host.setVisible(false)
        windowThread.drainWakeupsSync()
        await RenderTestOneShotTimer.wait(duration: .milliseconds(100))

        let submitsHidStart = backend.submissions.count
        let wakeupsHidStart = surface.diagnostics.snapshot().displayLinkWakeups
        let suppressedHidStart = surface.diagnostics.snapshot().suppressedHiddenWakeups
        for tick in 0..<25 {
            await driver.feedAsync("HIDDEN_OUTPUT_\(tick)\r\n")
            await RenderTestOneShotTimer.wait(duration: .milliseconds(200))
        }
        let submitsWhileHidden = backend.submissions.count - submitsHidStart
        let wakeupsWhileHidden = surface.diagnostics.snapshot().displayLinkWakeups - wakeupsHidStart
        let suppressedWhileHidden = surface.diagnostics.snapshot().suppressedHiddenWakeups - suppressedHidStart
        XCTAssertEqual(submitsWhileHidden, 0, "5s hidden window under active output must issue 0 GPU submits")
        XCTAssertEqual(wakeupsWhileHidden, 0, "5s hidden window under active output must trigger 0 display-link wakeups")
        print(
            "P2-04-UX10-REAL-IDLE visible_5s_submits=\(submitsDuringVisibleIdle) visible_5s_wakeups=\(wakeupsDuringVisibleIdle) "
                + "hidden_5s_submits=\(submitsWhileHidden) hidden_5s_wakeups=\(wakeupsWhileHidden) hidden_suppressed=\(suppressedWhileHidden)"
        )
        fflush(stdout)
    }
    #endif
}
