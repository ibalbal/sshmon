import Foundation
import os

/// Fixed-capacity nanosecond latency ring buffer computing exact percentiles without unbounded allocation.
/// Stores durations and counts ONLY — never records terminal text, input chars, commands, or credentials.
public struct TerminalTimingRingBuffer: Sendable {
    public let capacity: Int
    public let overBudgetThresholdNs: UInt64

    private var samples: [UInt64]
    private var writeIndex: Int = 0
    private var filledCount: Int = 0
    private var totalSampleCount: UInt64 = 0
    private var allTimeMaxNs: UInt64 = 0
    private var overBudgetCount: UInt64 = 0

    public init(capacity: Int = 256, overBudgetThresholdNs: UInt64 = 0) {
        let safeCap = max(1, capacity)
        self.capacity = safeCap
        self.overBudgetThresholdNs = overBudgetThresholdNs
        self.samples = Array(repeating: 0, count: safeCap)
    }

    public mutating func record(nanoseconds: UInt64) {
        samples[writeIndex] = nanoseconds
        writeIndex = (writeIndex + 1) % capacity
        if filledCount < capacity { filledCount += 1 }
        totalSampleCount &+= 1
        if nanoseconds > allTimeMaxNs { allTimeMaxNs = nanoseconds }
        if overBudgetThresholdNs > 0 && nanoseconds > overBudgetThresholdNs { overBudgetCount &+= 1 }
    }

    public mutating func record(duration: Duration) { record(nanoseconds: Self.nanoseconds(from: duration)) }

    public mutating func reset() {
        writeIndex = 0; filledCount = 0; totalSampleCount = 0; allTimeMaxNs = 0; overBudgetCount = 0
    }

    public func stats() -> TerminalTimingStats {
        guard filledCount > 0 else { return TerminalTimingStats() }
        let sorted = samples[0..<filledCount].sorted()
        return TerminalTimingStats(
            sampleCount: totalSampleCount,
            p50Nanoseconds: percentile(0.50, in: sorted),
            p95Nanoseconds: percentile(0.95, in: sorted),
            p99Nanoseconds: percentile(0.99, in: sorted),
            maxNanoseconds: allTimeMaxNs,
            overBudgetCount: overBudgetCount
        )
    }

    private func percentile(_ fraction: Double, in sorted: [UInt64]) -> UInt64 {
        guard !sorted.isEmpty else { return 0 }
        return sorted[min(sorted.count - 1, max(0, Int(ceil(fraction * Double(sorted.count))) - 1))]
    }

    public static func nanoseconds(from duration: Duration) -> UInt64 {
        let (seconds, attoseconds) = duration.components
        guard seconds >= 0, attoseconds >= 0 else { return 0 }
        let secNs = UInt64(seconds).multipliedReportingOverflow(by: 1_000_000_000)
        if secNs.overflow { return UInt64.max }
        let total = secNs.partialValue.addingReportingOverflow(UInt64(attoseconds / 1_000_000_000))
        return total.overflow ? UInt64.max : total.partialValue
    }
}

/// Strict separation of normal-load, fault-injection, and diagnostic-mode counters (§5.2.1 & UX #12).
public enum TerminalRenderDiagnosticsMode: UInt8, CaseIterable, Equatable, Hashable, Sendable {
    case normal = 0
    case faultInjection = 1
    case diagnostic = 2

    public var label: String {
        switch self {
        case .normal: return "normal"
        case .faultInjection: return "fault"
        case .diagnostic: return "diagnostic"
        }
    }
}

/// Complete per-pane, per-mode numeric diagnostic report (zero terminal text, input, or secrets).
public struct TerminalRenderDiagnosticsReport: Equatable, Sendable {
    public let mode: TerminalRenderDiagnosticsMode
    public let snapshot: TerminalRenderDiagnosticsSnapshot
    public let displayMaxRefreshRateHz: Int
    public let measuredDisplayCadenceHz: Double
    public let displayCadenceStats: TerminalTimingStats
    public let copyStats: TerminalTimingStats
    public let prepareTexturesStats: TerminalTimingStats
    public let effectivePresentedIntervalStats: TerminalTimingStats
    public let stallsOver50msCount: UInt64

    public init(
        mode: TerminalRenderDiagnosticsMode, snapshot: TerminalRenderDiagnosticsSnapshot,
        displayMaxRefreshRateHz: Int, measuredDisplayCadenceHz: Double, displayCadenceStats: TerminalTimingStats,
        copyStats: TerminalTimingStats, prepareTexturesStats: TerminalTimingStats,
        effectivePresentedIntervalStats: TerminalTimingStats, stallsOver50msCount: UInt64
    ) {
        self.mode = mode; self.snapshot = snapshot; self.displayMaxRefreshRateHz = displayMaxRefreshRateHz
        self.measuredDisplayCadenceHz = measuredDisplayCadenceHz; self.displayCadenceStats = displayCadenceStats
        self.copyStats = copyStats; self.prepareTexturesStats = prepareTexturesStats
        self.effectivePresentedIntervalStats = effectivePresentedIntervalStats; self.stallsOver50msCount = stallsOver50msCount
    }
}

/// Wrapper over `OSSignposter` covering all 10 mandatory contract §5.2.1 signpost points.
/// Emits numeric metadata only — never logs terminal text, input characters, or user secrets.
public final class TerminalRenderSignposter: Sendable {
    public static let shared = TerminalRenderSignposter()
    private let signposter: OSSignposter

    public init(
        subsystem: String = TerminalRenderSignpost.subsystem,
        category: String = TerminalRenderSignpost.category
    ) {
        self.signposter = OSSignposter(subsystem: subsystem, category: category)
    }

    public func beginInterval(_ point: TerminalRenderSignpost) -> OSSignpostIntervalState {
        let id = signposter.makeSignpostID()
        switch point {
        case .parseSlice: return signposter.beginInterval("ParseSlice", id: id)
        case .viewportLockWait: return signposter.beginInterval("ViewportLockWait", id: id)
        case .frameCopy: return signposter.beginInterval("FrameCopy", id: id)
        case .rowShape: return signposter.beginInterval("RowShape", id: id)
        case .prepareTextures: return signposter.beginInterval("PrepareTextures", id: id)
        case .metalEncode: return signposter.beginInterval("MetalEncode", id: id)
        case .gpuComplete: return signposter.beginInterval("GPUComplete", id: id)
        case .presented: return signposter.beginInterval("Presented", id: id)
        case .surfaceResume: return signposter.beginInterval("SurfaceResume", id: id)
        case .resizeReflow: return signposter.beginInterval("ResizeReflow", id: id)
        }
    }

    public func endInterval(_ point: TerminalRenderSignpost, _ state: OSSignpostIntervalState) {
        switch point {
        case .parseSlice: signposter.endInterval("ParseSlice", state)
        case .viewportLockWait: signposter.endInterval("ViewportLockWait", state)
        case .frameCopy: signposter.endInterval("FrameCopy", state)
        case .rowShape: signposter.endInterval("RowShape", state)
        case .prepareTextures: signposter.endInterval("PrepareTextures", state)
        case .metalEncode: signposter.endInterval("MetalEncode", state)
        case .gpuComplete: signposter.endInterval("GPUComplete", state)
        case .presented: signposter.endInterval("Presented", state)
        case .surfaceResume: signposter.endInterval("SurfaceResume", state)
        case .resizeReflow: signposter.endInterval("ResizeReflow", state)
        }
    }

    public func emitEvent(_ point: TerminalRenderSignpost, value: UInt64 = 0) {
        let id = signposter.makeSignpostID()
        switch point {
        case .parseSlice: signposter.emitEvent("ParseSlice", id: id, "\(value, privacy: .public)")
        case .viewportLockWait: signposter.emitEvent("ViewportLockWait", id: id, "\(value, privacy: .public)")
        case .frameCopy: signposter.emitEvent("FrameCopy", id: id, "\(value, privacy: .public)")
        case .rowShape: signposter.emitEvent("RowShape", id: id, "\(value, privacy: .public)")
        case .prepareTextures: signposter.emitEvent("PrepareTextures", id: id, "\(value, privacy: .public)")
        case .metalEncode: signposter.emitEvent("MetalEncode", id: id, "\(value, privacy: .public)")
        case .gpuComplete: signposter.emitEvent("GPUComplete", id: id, "\(value, privacy: .public)")
        case .presented: signposter.emitEvent("Presented", id: id, "\(value, privacy: .public)")
        case .surfaceResume: signposter.emitEvent("SurfaceResume", id: id, "\(value, privacy: .public)")
        case .resizeReflow: signposter.emitEvent("ResizeReflow", id: id, "\(value, privacy: .public)")
        }
    }
}

/// Thread-safe, fixed-capacity per-pane render diagnostics collector (§5.2.1 & §9.1).
/// Strictly separates normal-load, fault-injection, and diagnostic-mode buckets and records
/// numeric counters, timing histograms, and generation/correlation metadata ONLY.
/// Never retains terminal text, snapshots, input characters, commands, clipboard, credentials, or images.
public final class TerminalRenderDiagnostics: Sendable {
    private struct Bucket: Sendable {
        var copyAttempts: UInt64 = 0; var framesChanged: UInt64 = 0; var copiedLines: UInt64 = 0
        var rowCacheHits: UInt64 = 0; var rowCacheMisses: UInt64 = 0; var rowCacheEvictions: UInt64 = 0
        var shapedRows: UInt64 = 0; var atlasResets: UInt64 = 0
        var encodedFrames: UInt64 = 0; var submittedFrames: UInt64 = 0
        var gpuCompletedFrames: UInt64 = 0; var nonScreenCompletedFrames: UInt64 = 0
        var presentedFrames: UInt64 = 0; var effectivePresentedFrames: UInt64 = 0
        var droppedFrames: UInt64 = 0; var failedSubmissions: UInt64 = 0; var retryCount: UInt64 = 0
        var prePreparedFrames: UInt64 = 0; var suppressedHiddenWakeups: UInt64 = 0
        var displayLinkWakeups: UInt64 = 0; var idlePauses: UInt64 = 0; var blinkWakeups: UInt64 = 0

        var lockWaitRing: TerminalTimingRingBuffer; var lockHoldRing: TerminalTimingRingBuffer
        var copyRing: TerminalTimingRingBuffer; var shapeRing: TerminalTimingRingBuffer
        var prepareTexturesRing: TerminalTimingRingBuffer; var encodeRing: TerminalTimingRingBuffer
        var gpuCompleteRing: TerminalTimingRingBuffer; var displayLinkWaitRing: TerminalTimingRingBuffer
        var presentLatencyRing: TerminalTimingRingBuffer; var presentedIntervalRing: TerminalTimingRingBuffer
        var displayCadenceRing: TerminalTimingRingBuffer

        var lastPresentedTime: CFTimeInterval = 0
        var lastEffectivePresentedTime: CFTimeInterval = 0
        var stallsOver50msCount: UInt64 = 0
        var correlationRing: [TerminalPresentationCorrelation] = []
        var correlationWriteIndex: Int = 0
        var submissionRecordRing: [TerminalSubmissionCorrelationRecord] = []
        var submissionRecordWriteIndex: Int = 0
        let correlationCapacity: Int = 64

        init(ringCapacity: Int, frameBudgetNs: UInt64) {
            lockWaitRing = TerminalTimingRingBuffer(capacity: ringCapacity, overBudgetThresholdNs: 500_000)
            lockHoldRing = TerminalTimingRingBuffer(capacity: ringCapacity, overBudgetThresholdNs: 500_000)
            copyRing = TerminalTimingRingBuffer(capacity: ringCapacity, overBudgetThresholdNs: 500_000)
            shapeRing = TerminalTimingRingBuffer(capacity: ringCapacity, overBudgetThresholdNs: 4_000_000)
            prepareTexturesRing = TerminalTimingRingBuffer(capacity: ringCapacity, overBudgetThresholdNs: 4_000_000)
            encodeRing = TerminalTimingRingBuffer(capacity: ringCapacity, overBudgetThresholdNs: 4_000_000)
            gpuCompleteRing = TerminalTimingRingBuffer(capacity: ringCapacity, overBudgetThresholdNs: frameBudgetNs)
            displayLinkWaitRing = TerminalTimingRingBuffer(capacity: ringCapacity, overBudgetThresholdNs: frameBudgetNs)
            presentLatencyRing = TerminalTimingRingBuffer(capacity: ringCapacity, overBudgetThresholdNs: frameBudgetNs)
            presentedIntervalRing = TerminalTimingRingBuffer(capacity: ringCapacity, overBudgetThresholdNs: frameBudgetNs * 2)
            displayCadenceRing = TerminalTimingRingBuffer(capacity: ringCapacity, overBudgetThresholdNs: frameBudgetNs * 2)
        }
    }

    private struct State: Sendable {
        let ringCapacity: Int; let frameBudgetNs: UInt64
        var activeMode: TerminalRenderDiagnosticsMode = .normal
        var normal: Bucket; var faultInjection: Bucket; var diagnostic: Bucket
        var atlasGeneration: UInt64 = 0; var glyphAtlasBytes: Int = 0; var imageTextureBytes: Int = 0
        var inFlightFrames: Int = 0; var maxInFlightFrames: Int = 3
        var surfaceGeneration: UInt64 = 0; var deviceGeneration: UInt64 = 0; var bindingGeneration: UInt64 = 0
        var lastPresentedSceneRevision: UInt64 = 0; var displayMaxRefreshRateHz: Int = 60

        init(ringCapacity: Int, frameBudgetNs: UInt64) {
            self.ringCapacity = ringCapacity; self.frameBudgetNs = frameBudgetNs
            self.normal = Bucket(ringCapacity: ringCapacity, frameBudgetNs: frameBudgetNs)
            self.faultInjection = Bucket(ringCapacity: ringCapacity, frameBudgetNs: frameBudgetNs)
            self.diagnostic = Bucket(ringCapacity: ringCapacity, frameBudgetNs: frameBudgetNs)
        }

        mutating func withActiveBucket(_ body: (inout Bucket) -> Void) {
            switch activeMode {
            case .normal: body(&normal)
            case .faultInjection: body(&faultInjection)
            case .diagnostic: body(&diagnostic)
            }
        }
        func bucket(for mode: TerminalRenderDiagnosticsMode) -> Bucket {
            switch mode { case .normal: return normal; case .faultInjection: return faultInjection; case .diagnostic: return diagnostic }
        }
        mutating func resetBucket(_ mode: TerminalRenderDiagnosticsMode) {
            let fresh = Bucket(ringCapacity: ringCapacity, frameBudgetNs: frameBudgetNs)
            switch mode { case .normal: normal = fresh; case .faultInjection: faultInjection = fresh; case .diagnostic: diagnostic = fresh }
        }

        func makeSnapshot(from b: Bucket) -> TerminalRenderDiagnosticsSnapshot {
            TerminalRenderDiagnosticsSnapshot(
                copyAttempts: b.copyAttempts, framesChanged: b.framesChanged, copiedLines: b.copiedLines,
                rowCacheHits: b.rowCacheHits, rowCacheMisses: b.rowCacheMisses, rowCacheEvictions: b.rowCacheEvictions,
                shapedRows: b.shapedRows, atlasGeneration: atlasGeneration, atlasResets: b.atlasResets,
                glyphAtlasBytes: glyphAtlasBytes, imageTextureBytes: imageTextureBytes,
                encodedFrames: b.encodedFrames, submittedFrames: b.submittedFrames,
                gpuCompletedFrames: b.gpuCompletedFrames, nonScreenCompletedFrames: b.nonScreenCompletedFrames,
                presentedFrames: b.presentedFrames, effectivePresentedFrames: b.effectivePresentedFrames,
                droppedFrames: b.droppedFrames, failedSubmissions: b.failedSubmissions, retryCount: b.retryCount,
                prePreparedFrames: b.prePreparedFrames, suppressedHiddenWakeups: b.suppressedHiddenWakeups,
                inFlightFrames: inFlightFrames, maxInFlightFrames: maxInFlightFrames,
                displayLinkWakeups: b.displayLinkWakeups, idlePauses: b.idlePauses, blinkWakeups: b.blinkWakeups,
                surfaceGeneration: surfaceGeneration, deviceGeneration: deviceGeneration,
                bindingGeneration: bindingGeneration, lastPresentedSceneRevision: lastPresentedSceneRevision,
                lockWaitStats: b.lockWaitRing.stats(), lockHoldStats: b.lockHoldRing.stats(),
                shapeStats: b.shapeRing.stats(), encodeStats: b.encodeRing.stats(),
                gpuCompleteStats: b.gpuCompleteRing.stats(), displayLinkWaitStats: b.displayLinkWaitRing.stats(),
                presentLatencyStats: b.presentLatencyRing.stats()
            )
        }

        func makeReport(for mode: TerminalRenderDiagnosticsMode) -> TerminalRenderDiagnosticsReport {
            let b = bucket(for: mode)
            let cadenceStats = b.displayCadenceRing.stats()
            let measuredHz = cadenceStats.p50Nanoseconds > 0 ? 1_000_000_000.0 / Double(cadenceStats.p50Nanoseconds) : 0
            return TerminalRenderDiagnosticsReport(
                mode: mode, snapshot: makeSnapshot(from: b),
                displayMaxRefreshRateHz: displayMaxRefreshRateHz, measuredDisplayCadenceHz: measuredHz,
                displayCadenceStats: cadenceStats, copyStats: b.copyRing.stats(),
                prepareTexturesStats: b.prepareTexturesRing.stats(),
                effectivePresentedIntervalStats: b.presentedIntervalRing.stats(),
                stallsOver50msCount: b.stallsOver50msCount
            )
        }
    }

    public let signposter: TerminalRenderSignposter
    private let state: OSAllocatedUnfairLock<State>

    public init(
        ringCapacity: Int = 256,
        frameBudgetNs: UInt64 = 8_333_333,
        signposter: TerminalRenderSignposter = .shared
    ) {
        self.signposter = signposter
        self.state = OSAllocatedUnfairLock(initialState: State(ringCapacity: ringCapacity, frameBudgetNs: frameBudgetNs))
    }

    public var currentMode: TerminalRenderDiagnosticsMode { state.withLock { $0.activeMode } }
    public func setMode(_ mode: TerminalRenderDiagnosticsMode) { state.withLock { $0.activeMode = mode } }
    public func updateDisplayMaxRefreshRateHz(_ hz: Int) { state.withLock { $0.displayMaxRefreshRateHz = max(1, hz) } }

    public func reset(mode: TerminalRenderDiagnosticsMode? = nil) {
        state.withLock { s in
            if let mode { s.resetBucket(mode) }
            else { for m in TerminalRenderDiagnosticsMode.allCases { s.resetBucket(m) } }
        }
    }

    public func recordCopy(changed: Bool, copiedLines: Int, lockWait: Duration, lockHold: Duration, totalCopy: Duration) {
        state.withLock { s in s.withActiveBucket { b in
            b.copyAttempts &+= 1
            if changed { b.framesChanged &+= 1; b.copiedLines &+= UInt64(max(0, copiedLines)) }
            b.lockWaitRing.record(duration: lockWait); b.lockHoldRing.record(duration: lockHold); b.copyRing.record(duration: totalCopy)
        } }
    }
    public func recordRowModel(metrics: TerminalRowModelMetrics, shapeDuration: Duration) {
        state.withLock { s in s.withActiveBucket { b in
            b.rowCacheHits = metrics.rowCacheHits; b.rowCacheMisses = metrics.rowCacheMisses
            b.rowCacheEvictions = metrics.rowCacheEvictions; b.shapedRows = metrics.shapedRows
            b.shapeRing.record(duration: shapeDuration)
        } }
    }
    public func recordResourcePrepare(
        atlasGeneration: UInt64, glyphAtlasBytes: Int, imageTextureBytes: Int, atlasResetsDelta: UInt64 = 0, duration: Duration
    ) {
        state.withLock { s in
            s.atlasGeneration = atlasGeneration
            s.glyphAtlasBytes = max(0, glyphAtlasBytes); s.imageTextureBytes = max(0, imageTextureBytes)
            s.withActiveBucket { $0.atlasResets &+= atlasResetsDelta; $0.prepareTexturesRing.record(duration: duration) }
        }
    }
    public func recordSubmission(encodeDuration: Duration, inFlightFrames: Int, maxInFlightFrames: Int) {
        state.withLock { s in
            s.inFlightFrames = max(0, inFlightFrames); s.maxInFlightFrames = max(1, maxInFlightFrames)
            s.withActiveBucket { $0.encodedFrames &+= 1; $0.submittedFrames &+= 1; $0.encodeRing.record(duration: encodeDuration) }
        }
    }
    public func recordFailedSubmission(isRetry: Bool = false) {
        state.withLock { s in s.withActiveBucket { $0.failedSubmissions &+= 1; if isRetry { $0.retryCount &+= 1 } } }
    }
    public func recordRetryAttempt() { state.withLock { s in s.withActiveBucket { $0.retryCount &+= 1 } } }
    public func recordPrePreparedFrame() { state.withLock { s in s.withActiveBucket { $0.prePreparedFrames &+= 1 } } }
    public func recordSuppressedHiddenWakeup() { state.withLock { s in s.withActiveBucket { $0.suppressedHiddenWakeups &+= 1 } } }
    public func recordDisplayLinkWait(_ duration: Duration) { state.withLock { s in s.withActiveBucket { $0.displayLinkWaitRing.record(duration: duration) } } }
    public func recordGPUCompletion(succeeded: Bool, gpuDuration: Duration?, inFlightFrames: Int) {
        state.withLock { s in
            s.inFlightFrames = max(0, inFlightFrames)
            s.withActiveBucket { b in
                if succeeded { b.gpuCompletedFrames &+= 1; if let gpuDuration { b.gpuCompleteRing.record(duration: gpuDuration) } }
                else { b.failedSubmissions &+= 1 }
            }
        }
    }
    /// Records simulator/headless/offscreen GPU completions separately (B7). Never increments presented counts.
    public func recordNonScreenCompletion(event: TerminalGPUNonScreenCompletionEvent) {
        state.withLock { s in s.withActiveBucket { if event.succeeded { $0.nonScreenCompletedFrames &+= 1 } else { $0.failedSubmissions &+= 1 } } }
    }

    /// Records a real hardware display presentation event. Strictly requires non-zero `presentedTime`
    /// and `nonScreenCompletionKind == nil` to advance presented counts, cadence, or interaction latency.
    public func recordPresentation(event: TerminalGPUPresentedEvent, inputToPresentDuration: Duration? = nil) {
        state.withLock { s in
            guard event.correlation.nonScreenCompletionKind == nil else {
                s.withActiveBucket { $0.nonScreenCompletedFrames &+= 1 }
                return
            }
            guard event.presentedTime > 0 else {
                s.withActiveBucket { $0.droppedFrames &+= 1 }
                return
            }
            s.lastPresentedSceneRevision = event.token.sceneRevision
            s.withActiveBucket { b in
                b.presentedFrames &+= 1
                if b.lastPresentedTime > 0 && event.presentedTime >= b.lastPresentedTime {
                    let dt = event.presentedTime - b.lastPresentedTime
                    if dt > 0 && dt < 1.0 {
                        b.displayCadenceRing.record(nanoseconds: UInt64((dt * 1_000_000_000.0).rounded()))
                    }
                }
                b.lastPresentedTime = event.presentedTime
                if let latency = inputToPresentDuration { b.presentLatencyRing.record(duration: latency) }
                if event.correlation.isEffectiveContentChange {
                    b.effectivePresentedFrames &+= 1
                    if b.lastEffectivePresentedTime > 0 && event.presentedTime >= b.lastEffectivePresentedTime {
                        let deltaNs = UInt64(((event.presentedTime - b.lastEffectivePresentedTime) * 1_000_000_000.0).rounded())
                        b.presentedIntervalRing.record(nanoseconds: deltaNs)
                        if deltaNs > 50_000_000 { b.stallsOver50msCount &+= 1 }
                    }
                    b.lastEffectivePresentedTime = event.presentedTime
                }
                if b.correlationRing.count < b.correlationCapacity { b.correlationRing.append(event.correlation) }
                else {
                    b.correlationRing[b.correlationWriteIndex] = event.correlation
                    b.correlationWriteIndex = (b.correlationWriteIndex + 1) % b.correlationCapacity
                }
            }
        }
    }

    /// Stores a privacy-scrubbed (numeric metadata only, `presentedSnapshot: nil`) submission correlation record.
    public func recordSubmissionCorrelation(_ record: TerminalSubmissionCorrelationRecord) {
        let scrubbed = TerminalSubmissionCorrelationRecord(
            token: record.token, correlation: record.correlation, presentedSnapshot: nil,
            gpuCompleted: record.gpuCompleted, gpuSucceeded: record.gpuSucceeded,
            gpuErrorDescription: record.gpuErrorDescription,
            nonScreenCompletionKind: record.nonScreenCompletionKind,
            isCrossSessionClear: record.isCrossSessionClear
        )
        state.withLock { s in
            s.withActiveBucket { b in
                if b.submissionRecordRing.count < b.correlationCapacity { b.submissionRecordRing.append(scrubbed) }
                else {
                    b.submissionRecordRing[b.submissionRecordWriteIndex] = scrubbed
                    b.submissionRecordWriteIndex = (b.submissionRecordWriteIndex + 1) % b.correlationCapacity
                }
            }
        }
    }

    public func recordDisplayLinkWakeup() { state.withLock { s in s.withActiveBucket { $0.displayLinkWakeups &+= 1 } } }
    public func recordIdlePause() { state.withLock { s in s.withActiveBucket { $0.idlePauses &+= 1 } } }
    public func recordBlinkWakeup() { state.withLock { s in s.withActiveBucket { $0.blinkWakeups &+= 1 } } }

    public func updateGenerations(surfaceGeneration: UInt64, deviceGeneration: UInt64, bindingGeneration: UInt64) {
        state.withLock { s in
            s.surfaceGeneration = surfaceGeneration; s.deviceGeneration = deviceGeneration
            s.bindingGeneration = bindingGeneration
        }
    }

    public func resetEffectivePresentationBaseline() {
        state.withLock { s in s.withActiveBucket { $0.lastEffectivePresentedTime = 0; $0.lastPresentedTime = 0 } }
    }

    public func snapshot() -> TerminalRenderDiagnosticsSnapshot { state.withLock { $0.makeSnapshot(from: $0.bucket(for: $0.activeMode)) } }
    public func snapshot(for mode: TerminalRenderDiagnosticsMode) -> TerminalRenderDiagnosticsSnapshot { state.withLock { $0.makeSnapshot(from: $0.bucket(for: mode)) } }
    public func report(for mode: TerminalRenderDiagnosticsMode? = nil) -> TerminalRenderDiagnosticsReport { state.withLock { $0.makeReport(for: mode ?? $0.activeMode) } }

    public func allModeReports() -> [TerminalRenderDiagnosticsMode: TerminalRenderDiagnosticsReport] {
        state.withLock { s in
            var result: [TerminalRenderDiagnosticsMode: TerminalRenderDiagnosticsReport] = [:]
            for m in TerminalRenderDiagnosticsMode.allCases { result[m] = s.makeReport(for: m) }
            return result
        }
    }

    public var copyTimingStats: TerminalTimingStats { state.withLock { $0.bucket(for: $0.activeMode).copyRing.stats() } }
    public var prepareTexturesTimingStats: TerminalTimingStats { state.withLock { $0.bucket(for: $0.activeMode).prepareTexturesRing.stats() } }
    public var presentedIntervalStats: TerminalTimingStats { state.withLock { $0.bucket(for: $0.activeMode).presentedIntervalRing.stats() } }
    public var displayCadenceStats: TerminalTimingStats { state.withLock { $0.bucket(for: $0.activeMode).displayCadenceRing.stats() } }
    public var stallsOver50msCount: UInt64 { state.withLock { $0.bucket(for: $0.activeMode).stallsOver50msCount } }

    public var recentCorrelations: [TerminalPresentationCorrelation] {
        state.withLock { s in
            let b = s.bucket(for: s.activeMode)
            guard b.correlationRing.count == b.correlationCapacity else { return b.correlationRing }
            return Array(b.correlationRing[b.correlationWriteIndex...]) + Array(b.correlationRing[..<b.correlationWriteIndex])
        }
    }

    public var recentSubmissionRecords: [TerminalSubmissionCorrelationRecord] {
        state.withLock { s in
            let b = s.bucket(for: s.activeMode)
            guard b.submissionRecordRing.count == b.correlationCapacity else { return b.submissionRecordRing }
            return Array(b.submissionRecordRing[b.submissionRecordWriteIndex...]) + Array(b.submissionRecordRing[..<b.submissionRecordWriteIndex])
        }
    }

    public var rowCacheHitRate: Double {
        state.withLock { s in
            let b = s.bucket(for: s.activeMode)
            let total = b.rowCacheHits &+ b.rowCacheMisses
            return total > 0 ? Double(b.rowCacheHits) / Double(total) : 0
        }
    }
}
