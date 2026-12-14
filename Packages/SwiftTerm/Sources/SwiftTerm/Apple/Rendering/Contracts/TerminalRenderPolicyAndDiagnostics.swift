import Foundation

// MARK: - Surface Policy & Adaptive Refresh Rate (§5.2.1 & §9.2)

/// Single authoritative policy input evaluated by `TerminalFrameScheduler` / `TerminalRenderSurface`.
/// Platforms (P2-05 macOS / P2-06 iOS) publish events into this struct without duplicating refresh logic.
public struct TerminalSurfacePolicyState: Equatable, Hashable, Sendable {
    public var isVisible: Bool
    public var isWindowMinimized: Bool
    public var isAppActive: Bool
    public var isFocused: Bool
    public var isLowPowerModeEnabled: Bool
    /// Actual maximum display refresh rate in Hz (e.g. `60` on external 60 Hz display, `120` on ProMotion).
    public var displayMaxRefreshRateHz: Int
    public var drawableSize: TerminalPixelSize
    public var accessibility: TerminalAccessibilityPreferences

    public init(
        isVisible: Bool = true,
        isWindowMinimized: Bool = false,
        isAppActive: Bool = true,
        isFocused: Bool = true,
        isLowPowerModeEnabled: Bool = false,
        displayMaxRefreshRateHz: Int = 120,
        drawableSize: TerminalPixelSize = TerminalLayoutSnapshot.default.drawableSize,
        accessibility: TerminalAccessibilityPreferences = .default
    ) {
        self.isVisible = isVisible
        self.isWindowMinimized = isWindowMinimized
        self.isAppActive = isAppActive
        self.isFocused = isFocused
        self.isLowPowerModeEnabled = isLowPowerModeEnabled
        self.displayMaxRefreshRateHz = max(1, displayMaxRefreshRateHz)
        self.drawableSize = drawableSize
        self.accessibility = accessibility
    }

    /// False whenever hidden, minimized, backgrounded, or zero-sized (stops drawing, blink, and timers).
    public var isRenderable: Bool {
        isVisible && !isWindowMinimized && isAppActive && !drawableSize.isEmpty
    }

    public static let `default` = TerminalSurfacePolicyState()
}

/// Activity tier used by `TerminalFrameScheduler` to choose target refresh rate and pause behavior.
public enum TerminalRefreshActivity: UInt8, Equatable, Hashable, Sendable {
    case idle = 0
    case blinkOnly = 1
    case discreteUpdate = 2
    case continuousOutput = 3
    case interactive = 4
}

/// Target display-link frame rate range computed from `TerminalSurfacePolicyState` and activity.
public struct TerminalFrameRateTarget: Equatable, Hashable, Sendable {
    public var minimumHz: Float
    public var maximumHz: Float
    public var preferredHz: Float
    public var shouldPauseDisplayLink: Bool

    public init(
        minimumHz: Float,
        maximumHz: Float,
        preferredHz: Float,
        shouldPauseDisplayLink: Bool
    ) {
        self.minimumHz = minimumHz
        self.maximumHz = maximumHz
        self.preferredHz = preferredHz
        self.shouldPauseDisplayLink = shouldPauseDisplayLink
    }

    public static let paused = TerminalFrameRateTarget(
        minimumHz: 0,
        maximumHz: 0,
        preferredHz: 0,
        shouldPauseDisplayLink: true
    )
}

/// Bounded coalescing parameters for non-DEC destructive erase and DEC+resize protection (§5.2.1).
public struct TerminalEraseCoalescingPolicy: Equatable, Hashable, Sendable {
    /// Normal quiet settle delay after a destructive erase (7.5 ms baseline).
    public var normalSettleDuration: Duration
    /// Hard maximum coalescing window for non-interactive destructive erase (16.67 ms baseline).
    public var normalMaxWindow: Duration
    /// Interactive echo quiet settle delay (2 ms baseline).
    public var interactiveSettleDuration: Duration
    /// Hard maximum coalescing window during recent user input (5 ms baseline).
    public var interactiveMaxWindow: Duration
    /// Duration after user input considered interactive (750 ms baseline).
    public var interactiveEchoWindow: Duration

    public init(
        normalSettleDuration: Duration = .microseconds(7_500),
        normalMaxWindow: Duration = .microseconds(16_667),
        interactiveSettleDuration: Duration = .milliseconds(2),
        interactiveMaxWindow: Duration = .milliseconds(5),
        interactiveEchoWindow: Duration = .milliseconds(750)
    ) {
        self.normalSettleDuration = normalSettleDuration
        self.normalMaxWindow = normalMaxWindow
        self.interactiveSettleDuration = interactiveSettleDuration
        self.interactiveMaxWindow = interactiveMaxWindow
        self.interactiveEchoWindow = interactiveEchoWindow
    }

    public static let `default` = TerminalEraseCoalescingPolicy()
}

// MARK: - Input-to-Presentation Correlation & Diagnostics (§5.2.1 & §9.1)

/// Per-pane correlation metadata linking submission ID, source/session, input events,
/// content/interaction/layout/appearance/transform revisions, scene revision, binding/surface/device
/// generations, and strictly separated commit / GPU-complete / real display presentation clocks (B7 / O3).
public struct TerminalPresentationCorrelation: Equatable, Hashable, Sendable {
    public var submissionID: UInt64
    public var sourceID: UInt64
    public var inputEventSequence: UInt64
    public var contentRevision: UInt64
    public var interactionRevision: UInt64
    public var layoutRevision: UInt64
    public var appearanceRevision: UInt64
    public var transformRevision: UInt64
    public var sceneRevision: UInt64
    public var bindingGeneration: UInt64
    public var surfaceGeneration: UInt64
    public var deviceGeneration: UInt64
    /// Actual `commandBuffer.commit()` monotonic instant (NOT tick start).
    public var submittedTime: ContinuousClock.Instant?
    /// Actual `commandBuffer.commit()` host media time (`CACurrentMediaTime()` domain).
    public var submittedMediaTime: CFTimeInterval?
    /// Host media time (`CACurrentMediaTime()` domain) when the associated input event occurred.
    public var inputEventMediaTime: CFTimeInterval?
    /// Host media time when the cadence clock tick arrived (nil for immediate discrete submissions).
    public var displayLinkCallbackMediaTime: CFTimeInterval?
    /// Cadence clock target presentation timestamp when paced by `CADisplayLink` (nil for immediate discrete submissions).
    public var displayLinkTargetPresentationTime: CFTimeInterval?
    /// Duration spent waiting for the next cadence tick after invalidation/pre-prepare (0 / nil for immediate submits, B2).
    public var displayLinkWaitDuration: Duration?
    /// Actual `MTLCommandBuffer.addCompletedHandler` monotonic instant (NEVER set by `addPresentedHandler`).
    public var gpuCompletedTime: ContinuousClock.Instant?
    /// Metal command buffer GPU start time when reported (`MTLCommandBuffer.gpuStartTime`).
    public var gpuStartTime: CFTimeInterval?
    /// Metal command buffer GPU end time when reported (`MTLCommandBuffer.gpuEndTime`).
    public var gpuEndTime: CFTimeInterval?
    /// Real `MTLDrawable.presentedTime` (`0` if dropped, unpresented, or non-screen; non-zero required for effective FPS).
    public var presentedTime: CFTimeInterval
    /// Non-nil when completed via simulator, headless, or offscreen instead of real hardware scanout.
    public var nonScreenCompletionKind: TerminalGPUNonScreenCompletionKind?
    /// True only when this pane's visible content/scroll/layout/appearance actually changed
    /// (excludes cursor blink, cross-session clear, held pre-erase redraws, and duplicate resubmissions).
    public var isEffectiveContentChange: Bool

    public init(
        submissionID: UInt64 = 0,
        sourceID: UInt64 = 0,
        inputEventSequence: UInt64 = 0,
        contentRevision: UInt64 = 0,
        interactionRevision: UInt64 = 0,
        layoutRevision: UInt64 = 0,
        appearanceRevision: UInt64 = 0,
        transformRevision: UInt64 = 0,
        sceneRevision: UInt64 = 0,
        bindingGeneration: UInt64 = 0,
        surfaceGeneration: UInt64 = 0,
        deviceGeneration: UInt64 = 0,
        submittedTime: ContinuousClock.Instant? = nil,
        submittedMediaTime: CFTimeInterval? = nil,
        inputEventMediaTime: CFTimeInterval? = nil,
        displayLinkCallbackMediaTime: CFTimeInterval? = nil,
        displayLinkTargetPresentationTime: CFTimeInterval? = nil,
        displayLinkWaitDuration: Duration? = nil,
        gpuCompletedTime: ContinuousClock.Instant? = nil,
        gpuStartTime: CFTimeInterval? = nil,
        gpuEndTime: CFTimeInterval? = nil,
        presentedTime: CFTimeInterval = 0,
        nonScreenCompletionKind: TerminalGPUNonScreenCompletionKind? = nil,
        isEffectiveContentChange: Bool = false
    ) {
        self.submissionID = submissionID
        self.sourceID = sourceID
        self.inputEventSequence = inputEventSequence
        self.contentRevision = contentRevision
        self.interactionRevision = interactionRevision
        self.layoutRevision = layoutRevision
        self.appearanceRevision = appearanceRevision
        self.transformRevision = transformRevision
        self.sceneRevision = sceneRevision
        self.bindingGeneration = bindingGeneration
        self.surfaceGeneration = surfaceGeneration
        self.deviceGeneration = deviceGeneration
        self.submittedTime = submittedTime
        self.submittedMediaTime = submittedMediaTime
        self.inputEventMediaTime = inputEventMediaTime
        self.displayLinkCallbackMediaTime = displayLinkCallbackMediaTime
        self.displayLinkTargetPresentationTime = displayLinkTargetPresentationTime
        self.displayLinkWaitDuration = displayLinkWaitDuration
        self.gpuCompletedTime = gpuCompletedTime
        self.gpuStartTime = gpuStartTime
        self.gpuEndTime = gpuEndTime
        self.presentedTime = presentedTime
        self.nonScreenCompletionKind = nonScreenCompletionKind
        self.isEffectiveContentChange = isEffectiveContentChange
    }

    public var sessionID: UInt64 { sourceID }

    public var isActuallyPresented: Bool {
        nonScreenCompletionKind == nil && presentedTime > 0
    }
}

/// Authoritative per-submission correlation record pairing submission metadata, separated clocks,
/// and the exact immutable `TerminalPresentedSnapshot` produced by that submission (O3 / B3 / §5.2.1).
///
/// Downstream platforms (P2-05/06/07) and UX latency benchmarks (B3) correlate every submission
/// strictly by `submissionID`.
public struct TerminalSubmissionCorrelationRecord: Equatable, Sendable {
    public let token: TerminalSubmissionToken
    public var correlation: TerminalPresentationCorrelation
    public let presentedSnapshot: TerminalPresentedSnapshot?
    public var gpuCompleted: Bool
    public var gpuSucceeded: Bool?
    public var gpuErrorDescription: String?
    public var nonScreenCompletionKind: TerminalGPUNonScreenCompletionKind?
    public var isCrossSessionClear: Bool

    public init(
        token: TerminalSubmissionToken,
        correlation: TerminalPresentationCorrelation,
        presentedSnapshot: TerminalPresentedSnapshot? = nil,
        gpuCompleted: Bool = false,
        gpuSucceeded: Bool? = nil,
        gpuErrorDescription: String? = nil,
        nonScreenCompletionKind: TerminalGPUNonScreenCompletionKind? = nil,
        isCrossSessionClear: Bool = false
    ) {
        self.token = token
        self.correlation = correlation
        self.presentedSnapshot = presentedSnapshot
        self.gpuCompleted = gpuCompleted
        self.gpuSucceeded = gpuSucceeded
        self.gpuErrorDescription = gpuErrorDescription
        self.nonScreenCompletionKind = nonScreenCompletionKind
        self.isCrossSessionClear = isCrossSessionClear
    }

    public var submissionID: UInt64 { token.submissionID }
    public var sourceID: UInt64 { token.sessionID }
    public var sessionID: UInt64 { token.sessionID }
    public var presentedTime: CFTimeInterval { correlation.presentedTime }
    public var isActuallyPresented: Bool {
        nonScreenCompletionKind == nil && correlation.isActuallyPresented
    }
}

/// All 10 mandatory Instruments signpost names defined in contract §5.2.1.
public enum TerminalRenderSignpost: String, CaseIterable, Sendable {
    case parseSlice = "ParseSlice"
    case viewportLockWait = "ViewportLockWait"
    case frameCopy = "FrameCopy"
    case rowShape = "RowShape"
    case prepareTextures = "PrepareTextures"
    case metalEncode = "MetalEncode"
    case gpuComplete = "GPUComplete"
    case presented = "Presented"
    case surfaceResume = "SurfaceResume"
    case resizeReflow = "ResizeReflow"

    public static let subsystem = "com.airtty.swiftterm.render"
    public static let category = "RenderKernel"
}

/// Fixed-capacity latency percentile summary (nanoseconds). Records counts/durations only — never text or input.
public struct TerminalTimingStats: Equatable, Sendable {
    public var sampleCount: UInt64
    public var p50Nanoseconds: UInt64
    public var p95Nanoseconds: UInt64
    public var p99Nanoseconds: UInt64
    public var maxNanoseconds: UInt64
    public var overBudgetCount: UInt64

    public init(
        sampleCount: UInt64 = 0,
        p50Nanoseconds: UInt64 = 0,
        p95Nanoseconds: UInt64 = 0,
        p99Nanoseconds: UInt64 = 0,
        maxNanoseconds: UInt64 = 0,
        overBudgetCount: UInt64 = 0
    ) {
        self.sampleCount = sampleCount
        self.p50Nanoseconds = p50Nanoseconds
        self.p95Nanoseconds = p95Nanoseconds
        self.p99Nanoseconds = p99Nanoseconds
        self.maxNanoseconds = maxNanoseconds
        self.overBudgetCount = overBudgetCount
    }
}

/// Fixed-capacity diagnostic counters per pane (Debug/internal HUD & verification; zero user text or secrets).
public struct TerminalRenderDiagnosticsSnapshot: Equatable, Sendable {
    public var copyAttempts: UInt64
    public var framesChanged: UInt64
    public var copiedLines: UInt64
    public var rowCacheHits: UInt64
    public var rowCacheMisses: UInt64
    public var rowCacheEvictions: UInt64
    public var shapedRows: UInt64
    public var atlasGeneration: UInt64
    public var atlasResets: UInt64
    public var glyphAtlasBytes: Int
    public var imageTextureBytes: Int
    public var encodedFrames: UInt64
    public var submittedFrames: UInt64
    public var gpuCompletedFrames: UInt64
    public var nonScreenCompletedFrames: UInt64
    public var presentedFrames: UInt64
    public var effectivePresentedFrames: UInt64
    public var droppedFrames: UInt64
    public var failedSubmissions: UInt64
    public var retryCount: UInt64
    public var prePreparedFrames: UInt64
    public var suppressedHiddenWakeups: UInt64
    public var inFlightFrames: Int
    public var maxInFlightFrames: Int
    public var displayLinkWakeups: UInt64
    public var idlePauses: UInt64
    public var blinkWakeups: UInt64
    public var surfaceGeneration: UInt64
    public var deviceGeneration: UInt64
    public var bindingGeneration: UInt64
    public var lastPresentedSceneRevision: UInt64
    public var lockWaitStats: TerminalTimingStats
    public var lockHoldStats: TerminalTimingStats
    public var shapeStats: TerminalTimingStats
    public var encodeStats: TerminalTimingStats
    public var gpuCompleteStats: TerminalTimingStats
    public var displayLinkWaitStats: TerminalTimingStats
    public var presentLatencyStats: TerminalTimingStats

    public init(
        copyAttempts: UInt64 = 0,
        framesChanged: UInt64 = 0,
        copiedLines: UInt64 = 0,
        rowCacheHits: UInt64 = 0,
        rowCacheMisses: UInt64 = 0,
        rowCacheEvictions: UInt64 = 0,
        shapedRows: UInt64 = 0,
        atlasGeneration: UInt64 = 0,
        atlasResets: UInt64 = 0,
        glyphAtlasBytes: Int = 0,
        imageTextureBytes: Int = 0,
        encodedFrames: UInt64 = 0,
        submittedFrames: UInt64 = 0,
        gpuCompletedFrames: UInt64 = 0,
        nonScreenCompletedFrames: UInt64 = 0,
        presentedFrames: UInt64 = 0,
        effectivePresentedFrames: UInt64 = 0,
        droppedFrames: UInt64 = 0,
        failedSubmissions: UInt64 = 0,
        retryCount: UInt64 = 0,
        prePreparedFrames: UInt64 = 0,
        suppressedHiddenWakeups: UInt64 = 0,
        inFlightFrames: Int = 0,
        maxInFlightFrames: Int = 3,
        displayLinkWakeups: UInt64 = 0,
        idlePauses: UInt64 = 0,
        blinkWakeups: UInt64 = 0,
        surfaceGeneration: UInt64 = 0,
        deviceGeneration: UInt64 = 0,
        bindingGeneration: UInt64 = 0,
        lastPresentedSceneRevision: UInt64 = 0,
        lockWaitStats: TerminalTimingStats = TerminalTimingStats(),
        lockHoldStats: TerminalTimingStats = TerminalTimingStats(),
        shapeStats: TerminalTimingStats = TerminalTimingStats(),
        encodeStats: TerminalTimingStats = TerminalTimingStats(),
        gpuCompleteStats: TerminalTimingStats = TerminalTimingStats(),
        displayLinkWaitStats: TerminalTimingStats = TerminalTimingStats(),
        presentLatencyStats: TerminalTimingStats = TerminalTimingStats()
    ) {
        self.copyAttempts = copyAttempts
        self.framesChanged = framesChanged
        self.copiedLines = copiedLines
        self.rowCacheHits = rowCacheHits
        self.rowCacheMisses = rowCacheMisses
        self.rowCacheEvictions = rowCacheEvictions
        self.shapedRows = shapedRows
        self.atlasGeneration = atlasGeneration
        self.atlasResets = atlasResets
        self.glyphAtlasBytes = glyphAtlasBytes
        self.imageTextureBytes = imageTextureBytes
        self.encodedFrames = encodedFrames
        self.submittedFrames = submittedFrames
        self.gpuCompletedFrames = gpuCompletedFrames
        self.nonScreenCompletedFrames = nonScreenCompletedFrames
        self.presentedFrames = presentedFrames
        self.effectivePresentedFrames = effectivePresentedFrames
        self.droppedFrames = droppedFrames
        self.failedSubmissions = failedSubmissions
        self.retryCount = retryCount
        self.prePreparedFrames = prePreparedFrames
        self.suppressedHiddenWakeups = suppressedHiddenWakeups
        self.inFlightFrames = inFlightFrames
        self.maxInFlightFrames = maxInFlightFrames
        self.displayLinkWakeups = displayLinkWakeups
        self.idlePauses = idlePauses
        self.blinkWakeups = blinkWakeups
        self.surfaceGeneration = surfaceGeneration
        self.deviceGeneration = deviceGeneration
        self.bindingGeneration = bindingGeneration
        self.lastPresentedSceneRevision = lastPresentedSceneRevision
        self.lockWaitStats = lockWaitStats
        self.lockHoldStats = lockHoldStats
        self.shapeStats = shapeStats
        self.encodeStats = encodeStats
        self.gpuCompleteStats = gpuCompleteStats
        self.displayLinkWaitStats = displayLinkWaitStats
        self.presentLatencyStats = presentLatencyStats
    }
}
