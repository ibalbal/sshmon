import AppKit
import Darwin
import Foundation
import QuartzCore
import XCTest
@testable import SSHMonApp
@testable import SSHMonCore
@testable import SSHMonSSHMac
@testable import SwiftTerm

extension TerminalPerformanceBaselineBench {
    @MainActor
    func runSuite(
        kind: SessionKind,
        payloadPath: String,
        scrollLines: Int,
        scrollSeconds: Double,
        concurrentCount: Int,
        concurrentSeconds: Double,
        streamLinesPerSec: Int,
        fallbackFPS: Int
    ) async throws -> (BenchModeResult, Bool, Int) {
        print("[AIRTTY-BENCH] === Starting mode: \(kind.label) ===")

        let (catResult, usingMetal, cols, rows, fallbackA, fpsA) = try await runCatBench(
            kind: kind,
            payloadPath: payloadPath,
            fallbackFPS: fallbackFPS
        )
        try await Task.sleep(for: .milliseconds(300))

        // Phase 0 order: (c) five sessions before (b) 100k scrollback, so the scrollback
        // allocator high-water mark does not inflate the five-session memory sample.
        let concurrentResult = try await runConcurrentBench(
            kind: kind,
            concurrentCount: concurrentCount,
            concurrentSeconds: concurrentSeconds,
            streamLinesPerSec: streamLinesPerSec,
            fallbackFPS: fallbackFPS
        )
        try await Task.sleep(for: .milliseconds(300))

        let (scrollResult, fallbackB, fpsB) = try await runScrollBench(
            kind: kind,
            scrollLines: scrollLines,
            scrollSeconds: scrollSeconds,
            fallbackFPS: fallbackFPS
        )
        try await Task.sleep(for: .milliseconds(300))

        let result = BenchModeResult(
            modeLabel: kind.label,
            usingMetalRenderer: usingMetal,
            terminalCols: cols,
            terminalRows: rows,
            cat50MB: catResult,
            scroll100k: scrollResult,
            concurrent5: concurrentResult
        )
        return (result, fallbackA || fallbackB, max(fpsA, fpsB))
    }

    @MainActor
    private func runCatBench(
        kind: SessionKind,
        payloadPath: String,
        fallbackFPS: Int
    ) async throws -> (CatBenchResult, Bool, Int, Int, Bool, Int) {
        let winSize = NSSize(width: 1120, height: 680)
        let frame = NSRect(origin: .zero, size: winSize)
        let windowA = makeBenchWindow(size: winSize, title: "AirTTY Bench A [\(kind.label)]")
        let sessA = try await openSession(kind: kind, frame: frame, scrollback: 10_000)
        defer {
            sessA.stop()
            windowA.contentView = nil
            windowA.close()
        }
        try await attachAndWaitReady(sessA, in: windowA, scrollback: 10_000)
        let usingMetal = sessA.surfaceView.currentMetalLayer != nil
        let cols = sessA.terminal.currentLayout.columns
        let rows = sessA.terminal.currentLayout.rows
        let vsyncA = VSyncProbe(window: windowA, fallbackFPS: fallbackFPS)
        defer { vsyncA.stop() }
        await vsyncA.startAndVerify()

        try await Task.sleep(for: .milliseconds(100))
        vsyncA.reset()
        let renderSampler = RenderFrameSampler(surface: sessA.surfaceView)

        let catSuffix = String(UUID().uuidString.prefix(8))
        let doneCatToken = "__CAT_DONE_\(catSuffix)__"
        let escapedPayload = payloadPath.replacingOccurrences(of: "'", with: "'\\''")
        let catStart = CACurrentMediaTime()
        sessA.sendCommand("cat '\(escapedPayload)' && printf '\\n%s%s\\n' '__CAT_DONE_' '\(catSuffix)__'")
        try await waitForSentinel(doneCatToken, in: sessA, timeout: .seconds(180))
        let catEnd = CACurrentMediaTime()
        vsyncA.stop()

        let catDuration = max(0.001, catEnd - catStart)
        let payloadBytes = Double((try? FileManager.default.attributesOfItem(atPath: payloadPath)[.size] as? Int64) ?? 52_428_800)
        let catStats = computeFrameStats(
            timestamps: vsyncA.timestamps,
            duration: catDuration,
            targetFPS: vsyncA.targetFPS
        )
        let render = renderSampler.finish(duration: catDuration)
        let catResult = CatBenchResult(
            elapsedSeconds: catDuration,
            throughputMiBPerSec: (payloadBytes / (1024.0 * 1024.0)) / catDuration,
            targetFPS: vsyncA.targetFPS,
            vsyncTicksDelivered: vsyncA.timestamps.count,
            vsyncDroppedFrames: catStats.droppedFrames,
            vsyncDropRatePercent: catStats.dropRatePercent,
            maxFrameIntervalMs: catStats.maxIntervalMs,
            p95FrameIntervalMs: catStats.p95IntervalMs,
            metalFramesDrawn: render.presentedFrames,
            render: render
        )
        return (catResult, usingMetal, cols, rows, vsyncA.isTimerFallback, vsyncA.targetFPS)
    }

    @MainActor
    private func runScrollBench(
        kind: SessionKind,
        scrollLines: Int,
        scrollSeconds: Double,
        fallbackFPS: Int
    ) async throws -> (ScrollBenchResult, Bool, Int) {
        let winSize = NSSize(width: 1120, height: 680)
        let frame = NSRect(origin: .zero, size: winSize)
        let windowB = makeBenchWindow(size: winSize, title: "AirTTY Bench B [\(kind.label)]")
        let sessB = try await openSession(kind: kind, frame: frame, scrollback: scrollLines)
        defer {
            sessB.stop()
            windowB.contentView = nil
            windowB.close()
        }
        try await attachAndWaitReady(sessB, in: windowB, scrollback: scrollLines)
        let fillSuffix = String(UUID().uuidString.prefix(8))
        let fillToken = "__FILL_DONE_\(fillSuffix)__"
        let fillStart = CACurrentMediaTime()
        let fillCmd = "awk 'BEGIN{for(i=1;i<=\(scrollLines);i++) printf \"line-%06d | INFO | svc=airtty-bench seq=%06d payload=0123456789abcdef0123456789abcdef\\n\",i,i}' && printf '%s%s\\n' '__FILL_DONE_' '\(fillSuffix)__'"
        sessB.sendCommand(fillCmd)
        try await waitForSentinel(fillToken, in: sessB, timeout: .seconds(120))
        let fillElapsed = CACurrentMediaTime() - fillStart
        await sessB.core?.waitUntilParserIdle()

        let actualYBase = sessB.core?.state.scroll.bottomLine ?? 0
        let vsyncB = VSyncProbe(window: windowB, fallbackFPS: fallbackFPS)
        defer { vsyncB.stop() }
        await vsyncB.startAndVerify()

        var scrollDirection: Double = 1.0
        let pixelsPerTick: Double = 140.0
        var scrollSteps = 0
        var beganSent = false
        let viewB = sessB.terminal
        let coreB = sessB.core
        vsyncB.onTick = { _ in
            let scroll = coreB?.state.scroll
            let topLine = scroll?.topLine ?? 0
            let bottomLine = scroll?.bottomLine ?? 0
            if scrollDirection > 0 && topLine <= 2 {
                scrollDirection = -1.0
            } else if scrollDirection < 0 && topLine >= max(0, bottomLine - 2) {
                scrollDirection = 1.0
            }
            viewB.applySmoothScroll(pixelDeltaY: scrollDirection * pixelsPerTick, began: !beganSent, ended: false)
            beganSent = true
            scrollSteps += 1
        }

        let publishBefore = Int(sessB.core?.statePublishCount ?? 0)
        let (chipCounter, chipReader) = armChipCounter(for: sessB)
        let scrollStart = CACurrentMediaTime()
        vsyncB.reset()
        let renderSampler = RenderFrameSampler(surface: sessB.surfaceView)
        while CACurrentMediaTime() - scrollStart < scrollSeconds {
            try await Task.sleep(for: .milliseconds(50))
            renderSampler.record()
        }
        viewB.applySmoothScroll(pixelDeltaY: 0, began: false, ended: true)
        let scrollEnd = CACurrentMediaTime()
        vsyncB.stop()
        chipCounter.stop()

        let scrollElapsed = max(0.001, scrollEnd - scrollStart)
        let vsyncScrollStats = computeFrameStats(
            timestamps: vsyncB.timestamps,
            duration: scrollElapsed,
            targetFPS: vsyncB.targetFPS
        )
        let render = renderSampler.finish(duration: scrollElapsed)
        let scrollResult = ScrollBenchResult(
            fillElapsedSeconds: fillElapsed,
            scrollbackLinesActual: actualYBase,
            scrollDurationSeconds: scrollElapsed,
            scrollStepsApplied: scrollSteps,
            targetFPS: vsyncB.targetFPS,
            vsyncAvgFPS: vsyncScrollStats.avgFPS,
            vsyncWorst1sFPS: vsyncScrollStats.worst1sFPS,
            vsyncWorstInstantFPS: vsyncScrollStats.worstInstantFPS,
            vsyncDroppedFrames: vsyncScrollStats.droppedFrames,
            vsyncP95IntervalMs: vsyncScrollStats.p95IntervalMs,
            vsyncP99IntervalMs: vsyncScrollStats.p99IntervalMs,
            vsyncMaxIntervalMs: vsyncScrollStats.maxIntervalMs,
            metalFramesDrawn: render.presentedFrames,
            metalAvgFPS: render.presentedAvgFPS,
            metalWorst1sFPS: render.presentedWorst1sFPS,
            metalMaxIntervalMs: render.maxPresentedIntervalMs,
            render: render,
            chipInvalidations: chipCounter.invalidations,
            statePublishDelta: Int(sessB.core?.statePublishCount ?? 0) - publishBefore,
            chipReader: chipReader
        )
        return (scrollResult, vsyncB.isTimerFallback, vsyncB.targetFPS)
    }

    @MainActor
    private func runConcurrentBench(
        kind: SessionKind,
        concurrentCount: Int,
        concurrentSeconds: Double,
        streamLinesPerSec: Int,
        fallbackFPS: Int
    ) async throws -> ConcurrentBenchResult {
        let baselineMem = sampleMemoryMiB()
        let gridSize = NSSize(width: 1400, height: 760)
        let windowC = makeBenchWindow(size: gridSize, title: "AirTTY Bench C [\(kind.label)] x\(concurrentCount)")
        let containerC = NSView(frame: NSRect(origin: .zero, size: gridSize))
        let renderBridge = installRenderBridge(on: windowC, label: windowC.title)
        windowC.contentView = containerC

        var sessionsC: [ManagedBenchSession] = []
        let vsyncC = VSyncProbe(window: windowC, fallbackFPS: fallbackFPS)
        defer {
            vsyncC.stop()
            for s in sessionsC { s.stop() }
            renderBridge.invalidate()
            windowC.contentView = nil
            windowC.close()
        }

        let paneWidth = floor(gridSize.width / CGFloat(max(1, concurrentCount)))
        for idx in 0..<concurrentCount {
            let pFrame = NSRect(x: CGFloat(idx) * paneWidth, y: 0, width: paneWidth, height: gridSize.height)
            let s = try await openSession(kind: kind, frame: pFrame, scrollback: 10_000)
            containerC.addSubview(s.terminal)
            if let ssh = s.sshSession {
                ssh.isPresented = true
                ssh.start(focusOnConnect: false)
            }
            sessionsC.append(s)
        }

        for session in sessionsC { try await waitForBenchConnection(session) }
        await vsyncC.startAndVerify()
        try await Task.sleep(for: .milliseconds(250))

        let runSecs = Int(ceil(concurrentSeconds)) + 2
        let batchPerTick = max(10, streamLinesPerSec / 20)
        for (idx, s) in sessionsC.enumerated() {
            let cmd = "python3 -u -c 'import sys,time; t=time.monotonic()+\(runSecs); n=0; line=\"2026-12-08T14:00:00Z INFO sess=\(idx) worker=stream payload=0123456789abcdef0123456789abcdef\\n\"*\(batchPerTick)\nwhile time.monotonic()<t: sys.stdout.write(line); sys.stdout.flush(); n+=\(batchPerTick); time.sleep(0.05)'"
            s.sendCommand(cmd)
        }

        try await Task.sleep(for: .seconds(1))

        var rssSamples: [Double] = []
        var footprintSamples: [Double] = []
        var cpuSamples: [Double] = []

        var prevCPU = sampleProcessCPUTimeSeconds()
        var prevWall = CACurrentMediaTime()
        let sampleStart = prevWall
        let sampleEndTarget = sampleStart + concurrentSeconds
        while CACurrentMediaTime() < sampleEndTarget {
            try await Task.sleep(for: .milliseconds(250))
            let nowWall = CACurrentMediaTime()
            let nowCPU = sampleProcessCPUTimeSeconds()
            let dtWall = max(0.001, nowWall - prevWall)
            let cpuPct = max(0.0, ((nowCPU - prevCPU) / dtWall) * 100.0)
            prevWall = nowWall
            prevCPU = nowCPU

            let mem = sampleMemoryMiB()
            rssSamples.append(mem.rssMiB)
            footprintSamples.append(mem.physFootprintMiB)
            cpuSamples.append(cpuPct)
        }

        vsyncC.stop()
        for s in sessionsC { s.sendInterrupt() }
        try await Task.sleep(for: .milliseconds(150))
        for s in sessionsC { s.stop() }
        sessionsC.removeAll()

        return ConcurrentBenchResult(
            sessionCount: concurrentCount,
            sampleDurationSeconds: CACurrentMediaTime() - sampleStart,
            sampleCount: rssSamples.count,
            targetLinesPerSecPerSession: streamLinesPerSec,
            baselineRSSMiB: baselineMem.rssMiB,
            avgRSSMiB: average(rssSamples),
            peakRSSMiB: rssSamples.max() ?? baselineMem.rssMiB,
            baselineFootprintMiB: baselineMem.physFootprintMiB,
            avgFootprintMiB: average(footprintSamples),
            peakFootprintMiB: footprintSamples.max() ?? baselineMem.physFootprintMiB,
            avgCPUPercent: average(cpuSamples),
            peakCPUPercent: cpuSamples.max() ?? 0
        )
    }
}
