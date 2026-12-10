import AppKit
import Darwin
import Foundation
import MetalKit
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

        // Run (c) concurrent 5-session RSS/CPU before (b) 100k scrollback so the 100k ring buffer
        // allocator high-water mark doesn't inflate (c)'s baseline RSS.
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
        let usingMetal = sessA.terminal.isUsingMetalRenderer
        let cols = sessA.terminal.getTerminal().cols
        let rows = sessA.terminal.getTerminal().rows
        let metalProxyA = sessA.installMetalCounter()
        let vsyncA = VSyncProbe(window: windowA, fallbackFPS: fallbackFPS)
        defer { vsyncA.stop() }
        await vsyncA.startAndVerify()

        var lastRedrawReqA = sessA.terminal.metalRenderer?.redrawRequestCountForTesting ?? 0
        if vsyncA.isTimerFallback {
            let viewA = sessA.terminal
            vsyncA.onTick = { ts in
                guard let renderer = viewA.metalRenderer else { return }
                let req = renderer.redrawRequestCountForTesting
                if req != lastRedrawReqA || renderer.pendingRedraw {
                    lastRedrawReqA = req
                    renderer.drawNowOnActiveVSync(vsyncTimestamp: ts)
                }
            }
        }
        try await Task.sleep(for: .milliseconds(100))
        vsyncA.reset()
        metalProxyA?.reset()

        let catSuffix = String(UUID().uuidString.prefix(8))
        let doneCatToken = "__CAT_DONE_\(catSuffix)__"
        let escapedPayload = payloadPath.replacingOccurrences(of: "'", with: "'\\''")
        let catStart = CACurrentMediaTime()
        sessA.sendCommand("cat '\(escapedPayload)' && printf '\\n%s%s\\n' '__CAT_DONE_' '\(catSuffix)__'")
        try await waitForSentinel(doneCatToken, in: sessA, timeoutSeconds: 180)
        let catEnd = CACurrentMediaTime()
        vsyncA.stop()

        let catDuration = max(0.001, catEnd - catStart)
        let payloadBytes = Double((try? FileManager.default.attributesOfItem(atPath: payloadPath)[.size] as? Int64) ?? 52_428_800)
        let catStats = computeFrameStats(
            timestamps: vsyncA.timestamps,
            duration: catDuration,
            targetFPS: vsyncA.targetFPS
        )
        let catResult = CatBenchResult(
            elapsedSeconds: catDuration,
            throughputMiBPerSec: (payloadBytes / (1024.0 * 1024.0)) / catDuration,
            targetFPS: vsyncA.targetFPS,
            vsyncTicksDelivered: vsyncA.timestamps.count,
            vsyncDroppedFrames: catStats.droppedFrames,
            vsyncDropRatePercent: catStats.dropRatePercent,
            maxFrameIntervalMs: catStats.maxIntervalMs,
            p95FrameIntervalMs: catStats.p95IntervalMs,
            metalFramesDrawn: metalProxyA?.drawTimestamps.count ?? 0
        )
        print(String(
            format: "[AIRTTY-BENCH] [%@] (a) cat 50MiB: %.3fs (%.2f MiB/s), ticks=%d, dropped=%d (%.1f%%), p95=%.1fms, maxStall=%.1fms, metalDraws=%d (fallback=%@)",
            kind.label, catResult.elapsedSeconds, catResult.throughputMiBPerSec,
            catResult.vsyncTicksDelivered, catResult.vsyncDroppedFrames, catResult.vsyncDropRatePercent,
            catResult.p95FrameIntervalMs, catResult.maxFrameIntervalMs, catResult.metalFramesDrawn,
            vsyncA.isTimerFallback ? "yes" : "no"
        ))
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
        try await waitForSentinel(fillToken, in: sessB, timeoutSeconds: 120)
        let fillElapsed = CACurrentMediaTime() - fillStart
        try await Task.sleep(for: .milliseconds(250))

        let termB = sessB.terminal.getTerminal()
        let actualYBase = termB.buffer.yBase
        let metalProxyB = sessB.installMetalCounter()
        let vsyncB = VSyncProbe(window: windowB, fallbackFPS: fallbackFPS)
        defer { vsyncB.stop() }
        await vsyncB.startAndVerify()

        var scrollDirection: CGFloat = 1.0 // +delta scrolls UP into history
        let pixelsPerTick: CGFloat = 140.0
        var scrollSteps = 0
        var beganSent = false
        let viewB = sessB.terminal
        let timerFallbackB = vsyncB.isTimerFallback
        vsyncB.onTick = { ts in
            let buf = viewB.getTerminal().buffer
            if scrollDirection > 0 && buf.yDisp <= 2 {
                scrollDirection = -1.0
            } else if scrollDirection < 0 && buf.yDisp >= max(0, buf.yBase - 2) {
                scrollDirection = 1.0
            }
            viewB.smoothScroll(pixelDeltaY: scrollDirection * pixelsPerTick, began: !beganSent, ended: false)
            beganSent = true
            scrollSteps += 1
            if timerFallbackB, let renderer = viewB.metalRenderer {
                renderer.drawNowOnActiveVSync(vsyncTimestamp: ts)
            }
        }

        let scrollStart = CACurrentMediaTime()
        vsyncB.reset()
        metalProxyB?.reset()
        while CACurrentMediaTime() - scrollStart < scrollSeconds {
            try await Task.sleep(for: .milliseconds(50))
        }
        viewB.smoothScroll(pixelDeltaY: 0, began: false, ended: true)
        let scrollEnd = CACurrentMediaTime()
        vsyncB.stop()

        let scrollElapsed = max(0.001, scrollEnd - scrollStart)
        let vsyncScrollStats = computeFrameStats(
            timestamps: vsyncB.timestamps,
            duration: scrollElapsed,
            targetFPS: vsyncB.targetFPS
        )
        let metalScrollStats = computeFrameStats(
            timestamps: metalProxyB?.drawTimestamps ?? [],
            duration: scrollElapsed,
            targetFPS: vsyncB.targetFPS
        )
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
            metalFramesDrawn: metalProxyB?.drawTimestamps.count ?? 0,
            metalAvgFPS: metalScrollStats.avgFPS,
            metalWorst1sFPS: metalScrollStats.worst1sFPS,
            metalMaxIntervalMs: metalScrollStats.maxIntervalMs
        )
        print(String(
            format: "[AIRTTY-BENCH] [%@] (b) scroll %d lines (%.1fs, steps=%d): vsync avg=%.1f worst1s=%.1f dropped=%d p99=%.1fms max=%.1fms | metal avg=%.1f worst1s=%.1f draws=%d",
            kind.label, actualYBase, scrollElapsed, scrollSteps,
            scrollResult.vsyncAvgFPS, scrollResult.vsyncWorst1sFPS, scrollResult.vsyncDroppedFrames,
            scrollResult.vsyncP99IntervalMs, scrollResult.vsyncMaxIntervalMs,
            scrollResult.metalAvgFPS, scrollResult.metalWorst1sFPS, scrollResult.metalFramesDrawn
        ))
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
        windowC.contentView = containerC

        var sessionsC: [ManagedBenchSession] = []
        let vsyncC = VSyncProbe(window: windowC, fallbackFPS: fallbackFPS)
        defer {
            vsyncC.stop()
            for s in sessionsC { s.stop() }
            windowC.contentView = nil
            windowC.close()
        }

        let paneWidth = floor(gridSize.width / CGFloat(max(1, concurrentCount)))
        for idx in 0..<concurrentCount {
            let pFrame = NSRect(x: CGFloat(idx) * paneWidth, y: 0, width: paneWidth, height: gridSize.height)
            let s = try await openSession(kind: kind, frame: pFrame, scrollback: 10_000)
            containerC.addSubview(s.terminal)
            if SSHTerminalSession.isMetalHardwareSupported && !s.terminal.isUsingMetalRenderer {
                try? s.terminal.setUseMetal(true)
            }
            if let ssh = s.sshSession {
                ssh.isPresented = true
                ssh.start(focusOnConnect: false)
            }
            sessionsC.append(s)
        }

        // Wait for all SSH sessions to connect before launching synchronized streams.
        let allConnectDeadline = CACurrentMediaTime() + 25
        for s in sessionsC {
            if let ssh = s.sshSession {
                while ssh.status != .connected {
                    if ssh.status == .failed {
                        throw NSError(domain: "AirTTYBench", code: 4, userInfo: [NSLocalizedDescriptionKey: ssh.statusText])
                    }
                    if CACurrentMediaTime() > allConnectDeadline {
                        throw NSError(domain: "AirTTYBench", code: 5, userInfo: [NSLocalizedDescriptionKey: "Concurrent SSH connect timeout"])
                    }
                    try await Task.sleep(for: .milliseconds(25))
                }
                if SSHTerminalSession.isMetalHardwareSupported && !s.terminal.isUsingMetalRenderer {
                    try? s.terminal.setUseMetal(true)
                }
            }
        }
        await vsyncC.startAndVerify()
        if vsyncC.isTimerFallback {
            var lastReqs = sessionsC.map { $0.terminal.metalRenderer?.redrawRequestCountForTesting ?? 0 }
            let views = sessionsC.map(\.terminal)
            vsyncC.onTick = { ts in
                for i in views.indices {
                    guard let renderer = views[i].metalRenderer else { continue }
                    let req = renderer.redrawRequestCountForTesting
                    if req != lastReqs[i] || renderer.pendingRedraw {
                        lastReqs[i] = req
                        renderer.drawNowOnActiveVSync(vsyncTimestamp: ts)
                    }
                }
            }
        }
        try await Task.sleep(for: .milliseconds(250))

        let runSecs = Int(ceil(concurrentSeconds)) + 2
        let batchPerTick = max(10, streamLinesPerSec / 20) // emit every 50ms -> deterministic sustained rate
        for (idx, s) in sessionsC.enumerated() {
            let cmd = "python3 -u -c 'import sys,time; t=time.monotonic()+\(runSecs); n=0; line=\"2026-12-08T14:00:00Z INFO sess=\(idx) worker=stream payload=0123456789abcdef0123456789abcdef\\n\"*\(batchPerTick)\nwhile time.monotonic()<t: sys.stdout.write(line); sys.stdout.flush(); n+=\(batchPerTick); time.sleep(0.05)'"
            s.sendCommand(cmd)
        }

        // 1s warmup so all 5 producers are running concurrently.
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
        for s in sessionsC {
            if let cb = s.terminal.inProcessCallbacks, cb.isRunning() {
                cb.sendData([0x03], .interactive)
            } else {
                s.terminal.send(source: s.terminal, data: [0x03][...])
            }
        }
        try await Task.sleep(for: .milliseconds(150))
        for s in sessionsC { s.stop() }
        sessionsC.removeAll()

        let concurrentResult = ConcurrentBenchResult(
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
        print(String(
            format: "[AIRTTY-BENCH] [%@] (c) %d concurrent: RSS avg=%.1fMiB peak=%.1fMiB (delta +%.1f), footprint peak=%.1fMiB, CPU avg=%.1f%% peak=%.1f%%",
            kind.label, concurrentCount, concurrentResult.avgRSSMiB, concurrentResult.peakRSSMiB,
            concurrentResult.peakRSSMiB - concurrentResult.baselineRSSMiB,
            concurrentResult.peakFootprintMiB, concurrentResult.avgCPUPercent, concurrentResult.peakCPUPercent
        ))
        return concurrentResult
    }
}
