import Foundation
import XCTest
#if canImport(Metal)
import Metal
#endif
#if canImport(QuartzCore)
import QuartzCore
#endif
@testable import SwiftTerm

// MARK: - Deterministic Random Display-Phase PRNG (Breaks VSync Phase-Locking)

struct DeterministicPhasePRNG: Sendable {
    private var state: UInt64

    init(seed: UInt64 = 0xA1B2_C3D4_E5F6_0719) { self.state = seed }

    mutating func nextUInt64() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    /// Uniform display phase mod T across `[2 ms, 2 ms + 2T)` matching `@probe`'s
    /// `direct_random_input` (`ProbeRunner.swift:2469`) arrival-phase distribution so consecutive
    /// discrete samples cover full uniform `[0, T)` phase without colliding in the prior period.
    mutating func nextPhaseDelay(periodMs: Double) -> Duration {
        let spanUs = max(2_000, UInt64((2.0 * periodMs * 1_000.0).rounded()))
        let us = 2_000 + (nextUInt64() % spanUs)
        return .microseconds(Int64(us))
    }
}

// MARK: - Probe Optimal nextDrawable() Baseline & B3 Budget Gate (§5.2.1「取缓冲方式改定」)

/// Observed platform values (`平台实测值`) from `@probe` B1 optimal `nextDrawable()` config
/// (`direct_opt_backing_d3`: direct backing layer, `maximumDrawableCount = 3`, `allowsNextDrawableTimeout = true`,
/// `docs/refactor/phase-2-evidence/p2-04-r1-probe/summary.md`, M2 Max 60 Hz, `T = 16.6670 ms`).
struct ProbeOptimalLatencyBaseline: Sendable {
    let displayHz: Int
    var periodMs: Double { 1_000.0 / Double(max(1, displayHz)) }

    /// `direct_random_input` (n = 1,050, 100% foreground, discrete immediate submit, uniform [0,T)): P95 = 35.35 ms (2.121T).
    var discreteRandomInputP95Ms: Double
    /// `direct_random_input_continuous` (n = 1,050, 100% foreground, CADisplayLink-paced): P95 = 52.91 ms (3.175T).
    var continuousGestureInputP95Ms: Double
    /// `direct_idle_single` (n = 30, 100% foreground, >= 580 ms idle): P95 = 22.19 ms (1.331T); random-phase discrete = 35.35 ms.
    var idleWakeupP95Ms: Double
    /// Warm new pane / resume visible (discrete immediate submit, uniform [0,T)): P95 = 35.35 ms (2.121T).
    var warmFirstFrameP95Ms: Double
    /// `direct_cold_new_window` (`probe_cold_first_frame`, n = 1,000, 100% foreground at presentation,
    /// fresh 640x384 NSWindow + backing CAMetalLayer d3, 0 timeouts, PHL 241P8Q 60 Hz): P95 = 87.978 ms (5.279T).
    var coldNewWindowFirstFrameP95Ms: Double
    /// `direct_cold_new_window` (`probe_cold_after_window_to_pres`, windowCreated -> presentedTime,
    /// n = 1,000, 0 timeouts, PHL 241P8Q 60 Hz): P95 = 70.390 ms (4.223T).
    var coldNewWindowAfterWindowP95Ms: Double

    /// Contract hard kernel overhead budget above probe optimal: `<= 0.5T`.
    var maxKernelOverheadMs: Double { 0.5 * periodMs }

    static func current(displayHz: Int) -> ProbeOptimalLatencyBaseline {
        let hz = max(30, displayHz)
        if hz == 60 {
            return ProbeOptimalLatencyBaseline(
                displayHz: 60,
                discreteRandomInputP95Ms: 35.35,
                continuousGestureInputP95Ms: 52.91,
                idleWakeupP95Ms: 35.35,
                warmFirstFrameP95Ms: 35.35,
                coldNewWindowFirstFrameP95Ms: 87.978,
                coldNewWindowAfterWindowP95Ms: 70.390
            )
        }
        let t = 1_000.0 / Double(hz)
        return ProbeOptimalLatencyBaseline(
            displayHz: hz,
            discreteRandomInputP95Ms: 2.121 * t,
            continuousGestureInputP95Ms: 3.175 * t,
            idleWakeupP95Ms: 2.121 * t,
            warmFirstFrameP95Ms: 2.121 * t,
            coldNewWindowFirstFrameP95Ms: 5.279 * t,
            coldNewWindowAfterWindowP95Ms: 4.223 * t
        )
    }
}

struct UXConditionSampleAccumulator: Sendable {
    let label: String
    let absoluteTargetMs: Double
    let probeBaselineMs: Double
    let periodMs: Double
    private(set) var issued: Int = 0
    private(set) var samplesNs: [UInt64] = []
    private(set) var timedOut: Int = 0
    private(set) var dropped: Int = 0

    init(label: String, absoluteTargetMs: Double, probeBaselineMs: Double, periodMs: Double, capacity: Int = 1_024) {
        self.label = label
        self.absoluteTargetMs = absoluteTargetMs
        self.probeBaselineMs = probeBaselineMs
        self.periodMs = periodMs
        self.samplesNs.reserveCapacity(capacity)
    }

    mutating func record(latencyNs: UInt64?, droppedDuringSample: Int) {
        issued += 1
        dropped += max(0, droppedDuringSample)
        if let ns = latencyNs { samplesNs.append(ns) } else { timedOut += 1 }
    }

    func stats() -> BenchmarkLatencyStats {
        BenchmarkLatencyStats(
            label: label, samplesNs: samplesNs, budgetMs: absoluteTargetMs,
            issued: issued, timedOut: timedOut, dropped: dropped
        )
    }

    /// Emits complete B3 comparison line (probe optimal vs kernel vs delta in T, sample counts, timeouts, drops)
    /// and enforces hard kernel budget assertions (`timedOut == 0` AND `kernelP95 <= probeOptimal + 0.5T`).
    func reportAndAssert(
        category: String,
        expectedIssued: Int,
        enforceLatencyBudget: Bool,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let st = stats()
        let deltaMs = st.p95Ms - probeBaselineMs
        let deltaT = periodMs > 0 ? deltaMs / periodMs : 0
        let kernelGateMs = probeBaselineMs + 0.5 * periodMs
        print(st.formattedLine(category: category))
        print(
            String(
                format: "P2-04-UX-DELTA [%@][%@] probeP95=%.3fms kernelP95=%.3fms delta=%.3fms (%.3fT) gate=%.3fms absTarget=%.2fms issued=%d ok=%d timeout=%d dropped=%d",
                category, label, probeBaselineMs, st.p95Ms, deltaMs, deltaT, kernelGateMs, absoluteTargetMs,
                issued, st.count, timedOut, dropped
            )
        )
        fflush(stdout)
        XCTAssertEqual(issued, expectedIssued, "\(label): issued count mismatch", file: file, line: line)
        XCTAssertEqual(timedOut, 0, "\(label): timeouts must be 0 (never silently dropped)", file: file, line: line)
        XCTAssertEqual(st.count, expectedIssued, "\(label): every issued sample must succeed", file: file, line: line)
        if enforceLatencyBudget {
            XCTAssertLessThanOrEqual(
                st.p95Ms, kernelGateMs,
                "\(label): kernel P95 (\(String(format: "%.3f", st.p95Ms))ms) exceeded probeOptimal + 0.5T (\(String(format: "%.3f", kernelGateMs))ms)",
                file: file, line: line
            )
        }
    }
}

// MARK: - Strictly submissionID-Correlated UX Sample Drivers (Echo, Scroll, Drag-Select)

#if canImport(Metal) && os(macOS)
@MainActor
enum UXCorrelatedSampler {
    static let standardSampleCount = 1_000
    static let idleControlSampleCount = 60

    /// Measures echo latency strictly correlated by `submissionID` -> first real non-zero presentation
    /// whose exact immutable `TerminalPresentedSnapshot` contains `marker` AND `inputEventSequence >= seq`.
    /// Note: updates `lastInputEventSequence` WITHOUT spuriously bumping `interactionRevision`, so no stale
    /// pre-echo frame burns the current refresh period's immediate `nextDrawable()` slot (#28 root cause).
    static func measureEcho(
        surface: TerminalRenderSurface,
        driver: RealTerminalParserDriver,
        backend: ObservingMetalGPUBackend,
        presentation: inout TerminalPresentationState,
        sequence: inout UInt64,
        marker: String,
        timeout: TimeInterval = 5.0
    ) async -> (latencyNs: UInt64?, dropped: Int, t0ToCommitNs: UInt64?, commitToPresNs: UInt64?) {
        sequence += 1
        let targetSeq = sequence
        let sessionID = driver.source.sourceID
        let bindingGen = surface.activeGenerations.bindingGeneration
        presentation.interaction.isInteractiveGestureActive = false
        presentation.interaction.lastInputEventSequence = targetSeq
        presentation.interaction.lastInputActivityTime = .now

        let baseline = backend.presentedRecordCount
        let t0 = CACurrentMediaTime()
        surface.updatePresentation(presentation)
        driver.enqueue(text: "\(marker)\r\n")

        let matches: @Sendable (ObservingMetalGPUBackend.PresentedRecord) -> Bool = { rec in
            rec.event.token.sessionID == sessionID
                && rec.event.token.bindingGeneration == bindingGen
                && rec.event.correlation.isEffectiveContentChange
                && rec.event.correlation.inputEventSequence >= targetSeq
                && (rec.submitted?.snapshot.visibleText().contains(marker) ?? false)
        }
        let matched = await backend.asyncSignal.wait(timeout: timeout) {
            backend.firstRealPresentation(after: baseline, matching: matches) != nil
        }
        let dropped = backend.droppedPresentationCount(after: baseline, sessionID: sessionID)
        guard matched, let rec = backend.firstRealPresentation(after: baseline, matching: matches) else {
            return (nil, dropped, nil, nil)
        }
        let latNs = UInt64(max(0, rec.event.presentedTime - t0) * 1_000_000_000.0)
        let t0ToCommit = rec.event.correlation.submittedMediaTime.map { UInt64(max(0, $0 - t0) * 1e9) }
        let commitToPres = rec.event.correlation.submittedMediaTime.map { UInt64(max(0, rec.event.presentedTime - $0) * 1e9) }
        return (latNs, dropped, t0ToCommit, commitToPres)
    }

    /// Measures scroll latency strictly correlated by `submissionID` -> first real non-zero presentation
    /// whose immutable `TerminalPresentedSnapshot` actually carries the target `topLine` AND `subrowOffset`.
    /// When `lineDelta != 0`, updates `topLine` atomically (preserving `subrowOffset`); when `lineDelta == 0`,
    /// updates `subrowOffset` via the zero-reshape transform path so each sample triggers one clean submit.
    static func measureScroll(
        surface: TerminalRenderSurface,
        driver: RealTerminalParserDriver,
        backend: ObservingMetalGPUBackend,
        presentation: inout TerminalPresentationState,
        sequence: inout UInt64,
        lineDelta: Int,
        targetSubrow: Double,
        isContinuousGesture: Bool,
        timeout: TimeInterval = 5.0
    ) async -> (latencyNs: UInt64?, dropped: Int, t0ToCommitNs: UInt64?, commitToPresNs: UInt64?) {
        sequence += 1
        let targetSeq = sequence
        let sessionID = driver.source.sourceID
        let bindingGen = surface.activeGenerations.bindingGeneration
        presentation.interaction.isInteractiveGestureActive = isContinuousGesture
        presentation.interaction.lastInputEventSequence = targetSeq
        presentation.interaction.lastInputActivityTime = .now

        let baseline = backend.presentedRecordCount
        let targetHistoryTopLine: Int
        let expectedSubrow: Double
        let t0: CFTimeInterval

        if lineDelta != 0 {
            expectedSubrow = presentation.transform.subrowOffset
            t0 = CACurrentMediaTime()
            surface.updatePresentation(presentation)
            _ = driver.guardState.scroll(.lines(lineDelta))
            targetHistoryTopLine = driver.guardState.withViewportLock { $0.buffer.linesTop + $0.scrollState.topLine }
        } else {
            presentation.transform.transformRevision += 1
            presentation.transform.subrowOffset = targetSubrow
            expectedSubrow = targetSubrow
            targetHistoryTopLine = driver.guardState.withViewportLock { $0.buffer.linesTop + $0.scrollState.topLine }
            t0 = CACurrentMediaTime()
            surface.updatePresentation(presentation)
        }

        let matches: @Sendable (ObservingMetalGPUBackend.PresentedRecord) -> Bool = { rec in
            guard rec.event.token.sessionID == sessionID,
                  rec.event.token.bindingGeneration == bindingGen,
                  rec.event.correlation.inputEventSequence >= targetSeq,
                  let snap = rec.submitted?.snapshot else { return false }
            return (snap.historyTrimBaseline + snap.viewportStartLine) == targetHistoryTopLine
                && abs(snap.layout.subrowOffset - expectedSubrow) < 0.05
        }
        let matched = await backend.asyncSignal.wait(timeout: timeout) {
            backend.firstRealPresentation(after: baseline, matching: matches) != nil
        }
        let dropped = backend.droppedPresentationCount(after: baseline, sessionID: sessionID)
        guard matched, let rec = backend.firstRealPresentation(after: baseline, matching: matches) else {
            return (nil, dropped, nil, nil)
        }
        let latNs = UInt64(max(0, rec.event.presentedTime - t0) * 1_000_000_000.0)
        let t0ToCommit = rec.event.correlation.submittedMediaTime.map { UInt64(max(0, $0 - t0) * 1e9) }
        let commitToPres = rec.event.correlation.submittedMediaTime.map { UInt64(max(0, rec.event.presentedTime - $0) * 1e9) }
        return (latNs, dropped, t0ToCommit, commitToPres)
    }

    /// Measures drag-selection latency strictly correlated by `submissionID` -> first real non-zero presentation
    /// whose immutable `TerminalPresentedSnapshot.selection` equals `targetSelection`.
    static func measureDragSelection(
        surface: TerminalRenderSurface,
        driver: RealTerminalParserDriver,
        backend: ObservingMetalGPUBackend,
        presentation: inout TerminalPresentationState,
        sequence: inout UInt64,
        targetSelection: TerminalSelectionRange,
        isContinuousGesture: Bool,
        timeout: TimeInterval = 5.0
    ) async -> (latencyNs: UInt64?, dropped: Int, t0ToCommitNs: UInt64?, commitToPresNs: UInt64?) {
        sequence += 1
        let targetSeq = sequence
        let sessionID = driver.source.sourceID
        let bindingGen = surface.activeGenerations.bindingGeneration
        presentation.interaction.isInteractiveGestureActive = isContinuousGesture
        presentation.interaction.lastInputEventSequence = targetSeq
        presentation.interaction.lastInputActivityTime = .now

        let baseline = backend.presentedRecordCount
        let t0 = CACurrentMediaTime()
        surface.updatePresentation(presentation)
        driver.guardState.setSelection(targetSelection)
        let targetHistorySelection: TerminalSelectionRange = driver.guardState.withViewportLock { terminal in
            let trim = terminal.buffer.linesTop
            return TerminalSelectionRange(
                startRow: targetSelection.startRow + trim, startCol: targetSelection.startCol,
                endRow: targetSelection.endRow + trim, endCol: targetSelection.endCol
            )
        }

        let matches: @Sendable (ObservingMetalGPUBackend.PresentedRecord) -> Bool = { rec in
            guard rec.event.token.sessionID == sessionID,
                  rec.event.token.bindingGeneration == bindingGen,
                  rec.event.correlation.inputEventSequence >= targetSeq,
                  let snap = rec.submitted?.snapshot,
                  let sel = snap.selection else { return false }
            let histSel = TerminalSelectionRange(
                startRow: sel.startRow + snap.historyTrimBaseline, startCol: sel.startCol,
                endRow: sel.endRow + snap.historyTrimBaseline, endCol: sel.endCol
            )
            return histSel == targetHistorySelection
        }
        let matched = await backend.asyncSignal.wait(timeout: timeout) {
            backend.firstRealPresentation(after: baseline, matching: matches) != nil
        }
        let dropped = backend.droppedPresentationCount(after: baseline, sessionID: sessionID)
        guard matched, let rec = backend.firstRealPresentation(after: baseline, matching: matches) else {
            return (nil, dropped, nil, nil)
        }
        let latNs = UInt64(max(0, rec.event.presentedTime - t0) * 1_000_000_000.0)
        let t0ToCommit = rec.event.correlation.submittedMediaTime.map { UInt64(max(0, $0 - t0) * 1e9) }
        let commitToPres = rec.event.correlation.submittedMediaTime.map { UInt64(max(0, rec.event.presentedTime - $0) * 1e9) }
        return (latNs, dropped, t0ToCommit, commitToPres)
    }
}
#endif
