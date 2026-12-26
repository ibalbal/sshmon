import Foundation
#if canImport(Metal)
import Metal
#endif
#if canImport(QuartzCore)
import QuartzCore
#endif

// MARK: - Surface Lifecycle, Generations & GPU Submission Contracts

/// Generation tuple stamped onto every GPU submission and echoed back in completion/presentation callbacks.
///
/// Generation rule (§5.2.1):
/// - `surfaceGeneration` increments when the pane attaches/detaches a layer or tears down.
/// - `deviceGeneration` increments on Metal device invalidation/rebuild.
/// - `bindingGeneration` increments on `bind(to:)` / `unbind()` / session rebind.
/// - If any generation or `sessionID` mismatches the surface's active tuple when a callback fires,
///   the callback releases only its own GPU resources and MUST NOT mutate active surface state,
///   publish a stale `TerminalPresentedSnapshot`, or suppress pending retries for the new binding.
/// - Cross-session visual isolation: rebinding to a different `sessionID` immediately revokes
///   display eligibility for the prior session's scenes; until the new session produces its first
///   complete frame, only the new session's clear background color may be presented.
public struct TerminalSubmissionToken: Equatable, Hashable, Sendable {
    public let sessionID: UInt64
    public let surfaceGeneration: UInt64
    public let deviceGeneration: UInt64
    public let bindingGeneration: UInt64
    public let sceneRevision: UInt64
    public let submissionID: UInt64

    public init(
        sessionID: UInt64,
        surfaceGeneration: UInt64,
        deviceGeneration: UInt64,
        bindingGeneration: UInt64,
        sceneRevision: UInt64,
        submissionID: UInt64
    ) {
        self.sessionID = sessionID
        self.surfaceGeneration = surfaceGeneration
        self.deviceGeneration = deviceGeneration
        self.bindingGeneration = bindingGeneration
        self.sceneRevision = sceneRevision
        self.submissionID = submissionID
    }
}

public enum TerminalRenderFailureReason: Equatable, Hashable, Sendable {
    case inFlightLimitReached
    case surfaceUnavailable
    case drawableSizeZero
    /// `CAMetalLayer.nextDrawable()` returned `nil` (timeout or transient unavailability).
    case drawableUnavailable
    case deadlineMissed
    case atlasAllocationFailed
    case atlasFrameCapacityExhausted
    /// Image texture cache could not admit a resource within its decoded-byte memory budget (B5 backpressure).
    case imageMemoryBudgetExhausted
    case bufferAllocationFailed
    case commandBufferCreationFailed
    case renderEncoderCreationFailed
    case gpuCommandBufferError(String)
    case deviceLost
    case staleSession
}

public enum TerminalResourcePrepareResult: Equatable, Sendable {
    case ready(atlasGeneration: UInt64, glyphAtlasBytes: Int, imageTextureBytes: Int)
    case retryableFailure(reason: TerminalRenderFailureReason)
    case deviceInvalidated
    case fatalShaderError(String)
}

public enum TerminalGPUSubmissionOutcome: Equatable, Sendable {
    case submitted(token: TerminalSubmissionToken)
    case skipped(reason: TerminalRenderFailureReason)
    case retryableFailure(reason: TerminalRenderFailureReason)
    case deviceInvalidated
    case fatalError(String)
}

/// Identifies why a GPU submission completed without a real hardware display scanout timestamp (B7).
public enum TerminalGPUNonScreenCompletionKind: UInt8, Equatable, Hashable, Sendable {
    case simulator = 0
    case headless = 1
    case offscreen = 2
}

/// Content anchoring policy for `CAMetalLayer.contentsGravity` when bounds change before the
/// render thread presents a resized drawable.
///
/// Empirically verified on macOS (`MacTerminalSurfaceView.isFlipped == true`,
/// `MacTerminalDirectMetalBackingView.isFlipped == false`, `contentsAreFlipped() == false`):
/// `.topLeft` (paired with `NSView.layerContentsPlacement = .topLeft`) anchors stale drawables
/// at the visual top-left at 1:1 scale and fills newly exposed areas with clear background color.
/// iOS stays `.resize` by default until independently verified on device.
public enum TerminalLayerContentsGravity: UInt8, Equatable, Hashable, Sendable {
    case resize = 0
    case topLeft = 1
    case bottomLeft = 2

    public static var platformDefault: TerminalLayerContentsGravity {
        #if os(macOS)
        return .topLeft
        #else
        return .resize
        #endif
    }
}

/// Authoritative Metal layer configuration for on-demand `nextDrawable()` rendering (B1/B2/§5.2.1).
/// Default matches the B1 standalone probe optimal baseline (`direct_opt_backing_d3`: direct backing
/// layer, `maximumDrawableCount = 3`, `allowsNextDrawableTimeout = true`, `displaySyncEnabled = true`,
/// `presentsWithTransaction = false`, `framebufferOnly = true`, `isOpaque = true`, SDR sRGB).
public struct TerminalMetalLayerConfiguration: Equatable, Hashable, Sendable {
    public var useDirectBackingLayer: Bool
    public var maximumDrawableCount: Int
    public var allowsNextDrawableTimeout: Bool
    public var displaySyncEnabled: Bool
    public var presentsWithTransaction: Bool
    public var framebufferOnly: Bool
    public var isOpaque: Bool
    public var wantsExtendedDynamicRangeContent: Bool
    public var contentsGravity: TerminalLayerContentsGravity

    public init(
        useDirectBackingLayer: Bool = true,
        maximumDrawableCount: Int = 3,
        allowsNextDrawableTimeout: Bool = true,
        displaySyncEnabled: Bool = true,
        presentsWithTransaction: Bool = false,
        framebufferOnly: Bool = true,
        isOpaque: Bool = true,
        wantsExtendedDynamicRangeContent: Bool = false,
        contentsGravity: TerminalLayerContentsGravity = .platformDefault
    ) {
        self.useDirectBackingLayer = useDirectBackingLayer
        self.maximumDrawableCount = max(2, min(3, maximumDrawableCount))
        self.allowsNextDrawableTimeout = allowsNextDrawableTimeout
        self.displaySyncEnabled = displaySyncEnabled
        self.presentsWithTransaction = presentsWithTransaction
        self.framebufferOnly = framebufferOnly
        self.isOpaque = isOpaque
        self.wantsExtendedDynamicRangeContent = wantsExtendedDynamicRangeContent
        self.contentsGravity = contentsGravity
    }

    public static let `default` = TerminalMetalLayerConfiguration()
}

/// Command buffer completion callback emitted strictly from `MTLCommandBuffer.addCompletedHandler` (B7).
public struct TerminalGPUCompletionEvent: Equatable, Sendable {
    public let token: TerminalSubmissionToken
    public let succeeded: Bool
    public let errorDescription: String?
    /// Actual `commandBuffer.commit()` monotonic instant (NOT tick start).
    public let submittedTime: ContinuousClock.Instant?
    /// Actual `addCompletedHandler` monotonic instant (NEVER overwritten by `addPresentedHandler`).
    public let completedTime: ContinuousClock.Instant
    public let gpuStartTime: CFTimeInterval?
    public let gpuEndTime: CFTimeInterval?
    /// Non-nil when the submission targeted simulator, headless, or offscreen instead of hardware scanout.
    public let nonScreenKind: TerminalGPUNonScreenCompletionKind?

    public init(
        token: TerminalSubmissionToken,
        succeeded: Bool,
        errorDescription: String? = nil,
        submittedTime: ContinuousClock.Instant? = nil,
        completedTime: ContinuousClock.Instant,
        gpuStartTime: CFTimeInterval? = nil,
        gpuEndTime: CFTimeInterval? = nil,
        nonScreenKind: TerminalGPUNonScreenCompletionKind? = nil
    ) {
        self.token = token
        self.succeeded = succeeded
        self.errorDescription = errorDescription
        self.submittedTime = submittedTime
        self.completedTime = completedTime
        self.gpuStartTime = gpuStartTime
        self.gpuEndTime = gpuEndTime
        self.nonScreenKind = nonScreenKind
    }
}

/// Completion event emitted for simulator, headless, or offscreen GPU targets that do NOT have a
/// real hardware `MTLDrawable.presentedTime` (B7 / §5.2.1).
///
/// Strictly separated from `TerminalGPUPresentedEvent`: MUST NEVER fabricate a positive `presentedTime`
/// and MUST NEVER update formal screen `TerminalPresentedSnapshot`, `presentedFrames`,
/// `effectivePresentedFrames`, or screen interaction latency statistics.
public struct TerminalGPUNonScreenCompletionEvent: Equatable, Sendable {
    public let kind: TerminalGPUNonScreenCompletionKind
    public let token: TerminalSubmissionToken
    public let succeeded: Bool
    public let errorDescription: String?
    public let submittedTime: ContinuousClock.Instant?
    public let gpuCompletedTime: ContinuousClock.Instant
    public let gpuStartTime: CFTimeInterval?
    public let gpuEndTime: CFTimeInterval?
    public let correlation: TerminalPresentationCorrelation

    public init(
        kind: TerminalGPUNonScreenCompletionKind,
        token: TerminalSubmissionToken,
        succeeded: Bool,
        errorDescription: String? = nil,
        submittedTime: ContinuousClock.Instant? = nil,
        gpuCompletedTime: ContinuousClock.Instant,
        gpuStartTime: CFTimeInterval? = nil,
        gpuEndTime: CFTimeInterval? = nil,
        correlation: TerminalPresentationCorrelation
    ) {
        self.kind = kind
        self.token = token
        self.succeeded = succeeded
        self.errorDescription = errorDescription
        self.submittedTime = submittedTime
        self.gpuCompletedTime = gpuCompletedTime
        self.gpuStartTime = gpuStartTime
        self.gpuEndTime = gpuEndTime
        self.correlation = correlation
    }
}

/// Real hardware screen presentation event emitted strictly from `MTLDrawable.addPresentedHandler` (B7).
///
/// - `presentedTime > 0` means the drawable scanned out to a real display at that host media time.
/// - `presentedTime == 0` means the drawable was dropped / never displayed.
/// - Simulator, headless, and offscreen targets MUST NOT emit synthetic positive `presentedTime` here.
public struct TerminalGPUPresentedEvent: Equatable, Sendable {
    public let token: TerminalSubmissionToken
    /// Real `MTLDrawable.presentedTime` (`0` indicates the drawable was dropped / never displayed).
    public let presentedTime: CFTimeInterval
    /// Monotonic instant when `addPresentedHandler` fired (distinct from `gpuCompletedTime` and `presentedTime`).
    public let callbackInvokedTime: ContinuousClock.Instant?
    public let correlation: TerminalPresentationCorrelation

    public init(
        token: TerminalSubmissionToken,
        presentedTime: CFTimeInterval,
        callbackInvokedTime: ContinuousClock.Instant? = nil,
        correlation: TerminalPresentationCorrelation
    ) {
        self.token = token
        self.presentedTime = presentedTime
        self.callbackInvokedTime = callbackInvokedTime
        self.correlation = correlation
    }
}

/// Metal offscreen screenshot result produced via the exact same scene and encoding path as screen rendering.
public struct TerminalOffscreenCaptureResult: Equatable, Sendable {
    public let width: Int
    public let height: Int
    public let bytesPerRow: Int
    /// Top-to-bottom 8-bit BGRA pixels (`height * bytesPerRow` bytes).
    public let bgraPixels: Data
    public let sceneRevision: UInt64
    public let sessionID: UInt64
    public let bindingGeneration: UInt64

    public init(
        width: Int,
        height: Int,
        bytesPerRow: Int,
        bgraPixels: Data,
        sceneRevision: UInt64,
        sessionID: UInt64 = 0,
        bindingGeneration: UInt64 = 0
    ) {
        self.width = width
        self.height = height
        self.bytesPerRow = bytesPerRow
        self.bgraPixels = bgraPixels
        self.sceneRevision = sceneRevision
        self.sessionID = sessionID
        self.bindingGeneration = bindingGeneration
    }
}

// MARK: - Testable Boundary Protocols (Clock, DisplayLink, GPU Backend)

/// Injectable monotonic clock for deterministic idle-pause, blink, erase-coalescing, and presentation latency.
public protocol TerminalRenderClock: Sendable {
    var now: ContinuousClock.Instant { get }
    /// Monotonic host media time in seconds (`CACurrentMediaTime()` timebase, matching `MTLDrawable.presentedTime`).
    var mediaTime: CFTimeInterval { get }
}

public extension TerminalRenderClock {
    var mediaTime: CFTimeInterval {
        #if canImport(QuartzCore)
        return CACurrentMediaTime()
        #else
        return ProcessInfo.processInfo.systemUptime
        #endif
    }
}

public struct SystemTerminalRenderClock: TerminalRenderClock {
    public init() {}
    public var now: ContinuousClock.Instant { .now }
    public var mediaTime: CFTimeInterval {
        #if canImport(QuartzCore)
        return CACurrentMediaTime()
        #else
        return ProcessInfo.processInfo.systemUptime
        #endif
    }
}

/// Timestamp-only refresh cadence tick emitted by the per-window `CADisplayLink` clock (§5.2.1).
/// Carries timing metadata ONLY — never acquires or carries a `CAMetalDrawable`.
public struct TerminalDisplayCadenceTick: Equatable, Sendable {
    public let timestamp: CFTimeInterval
    public let targetTimestamp: CFTimeInterval
    public let duration: CFTimeInterval
    public let tickIndex: UInt64

    public init(
        timestamp: CFTimeInterval,
        targetTimestamp: CFTimeInterval,
        duration: CFTimeInterval = 1.0 / 60.0,
        tickIndex: UInt64 = 0
    ) {
        self.timestamp = timestamp
        self.targetTimestamp = targetTimestamp
        self.duration = duration > 0 ? duration : (1.0 / 60.0)
        self.tickIndex = tickIndex
    }
}

/// Per-window display cadence clock boundary (macOS `NSView.displayLink` -> `CADisplayLink`,
/// iOS `CADisplayLink`, or deterministic test double).
/// Mutated EXCLUSIVELY on the owning window render thread; provides timestamps ONLY (no drawable).
public protocol TerminalDisplayCadenceClocking: AnyObject {
    var isPaused: Bool { get set }
    var preferredFrameRateRange: TerminalFrameRateTarget { get set }
    var onTick: ((TerminalDisplayCadenceTick) -> Void)? { get set }
    func attach(to runLoop: RunLoop)
    func detach(from runLoop: RunLoop)
    func invalidate()
}

/// Outcome of an on-demand drawable acquisition on the owning window render thread (§5.2.1).
public enum TerminalDrawableAcquireResult: Sendable {
    case acquired(TerminalGPURenderTarget)
    /// Per-layer in-flight drawable count reached `maximumDrawableCount` (skipped without calling `nextDrawable()`).
    case inFlightDrawablesFull
    /// `CAMetalLayer.nextDrawable()` returned `nil` (`allowsNextDrawableTimeout = true`); recover without blocking.
    case unavailable
    /// Target layer currently has zero drawable size.
    case drawableSizeZero
}

/// Per-pane on-demand drawable acquisition boundary executed EXCLUSIVELY on the owning window render thread.
/// Production implementation wraps `CAMetalLayer.nextDrawable()` gated by `inFlightDrawableCount < maximumDrawableCount`.
public protocol TerminalDrawableProviding: AnyObject, Sendable {
    var maximumDrawableCount: Int { get }
    var inFlightDrawableCount: Int { get }
    var drawablePixelSize: TerminalPixelSize { get }
    func acquireDrawableIfAvailable() -> TerminalDrawableAcquireResult
    func releaseDrawableSlot()
}

#if canImport(QuartzCore) && canImport(Metal)
/// Non-retaining transfer box for handing a single-frame `CAMetalDrawable` acquired via
/// `CAMetalLayer.nextDrawable()` on the owning window render thread into `TerminalGPUBackend.submit(...)`.
public final class TerminalMetalDrawableBox: @unchecked Sendable {
    public let drawable: CAMetalDrawable

    public init(_ drawable: CAMetalDrawable) {
        self.drawable = drawable
    }
}
#endif

/// Target passed to `TerminalGPUBackend.submit(...)`.
public enum TerminalGPURenderTarget: Sendable {
    #if canImport(QuartzCore) && canImport(Metal)
    case metalDrawable(TerminalMetalDrawableBox)
    #endif
    case headless(drawableID: UInt64, size: TerminalPixelSize)

    public var pixelSize: TerminalPixelSize {
        switch self {
        #if canImport(QuartzCore) && canImport(Metal)
        case .metalDrawable(let box):
            return TerminalPixelSize(width: box.drawable.texture.width, height: box.drawable.texture.height)
        #endif
        case .headless(_, let size):
            return size
        }
    }
}

/// Injectable GPU resource preparation, submission, and offscreen capture boundary.
/// Screen rendering consumes ONLY the single-frame `TerminalGPURenderTarget` acquired on demand on the
/// owning window render thread (never retaining drawables across frames).
public protocol TerminalGPUBackend: AnyObject {
    var deviceGeneration: UInt64 { get }
    var inFlightCount: Int { get }
    var maxInFlightFrames: Int { get }
    var glyphAtlasBytes: Int { get }
    var imageTextureBytes: Int { get }

    func prepareResources(for scene: TerminalRenderScene) -> TerminalResourcePrepareResult

    func submit(
        scene: TerminalRenderScene,
        cursorBlinkOn: Bool,
        token: TerminalSubmissionToken,
        correlation: TerminalPresentationCorrelation,
        target: TerminalGPURenderTarget,
        onComplete: @escaping @Sendable (TerminalGPUCompletionEvent) -> Void,
        onPresented: @escaping @Sendable (TerminalGPUPresentedEvent) -> Void
    ) -> TerminalGPUSubmissionOutcome

    /// Canonical submission entry point separating real hardware screen presentations (`onPresented`)
    /// from simulator/headless/offscreen completions (`onNonScreenComplete`) (B7).
    func submit(
        scene: TerminalRenderScene,
        cursorBlinkOn: Bool,
        token: TerminalSubmissionToken,
        correlation: TerminalPresentationCorrelation,
        target: TerminalGPURenderTarget,
        onComplete: @escaping @Sendable (TerminalGPUCompletionEvent) -> Void,
        onPresented: @escaping @Sendable (TerminalGPUPresentedEvent) -> Void,
        onNonScreenComplete: @escaping @Sendable (TerminalGPUNonScreenCompletionEvent) -> Void
    ) -> TerminalGPUSubmissionOutcome

    /// Unified GPU invalidation entry point (device lost / changed / reset). Returns new `deviceGeneration`.
    @discardableResult
    func invalidateDeviceResources() -> UInt64

    /// Drops texture cache associations owned by a specific session on rebind, restore, or teardown.
    func invalidateSessionResources(sessionID: UInt64)

    /// Renders `scene` via the identical Metal encoding pipeline into an offscreen BGRA target.
    func captureOffscreen(
        scene: TerminalRenderScene,
        cursorBlinkOn: Bool
    ) throws -> TerminalOffscreenCaptureResult

    /// Asynchronous offscreen Metal capture via the identical scene and encoding pipeline without
    /// blocking the calling thread or window render thread on GPU completion (S1).
    func captureOffscreenAsync(
        scene: TerminalRenderScene,
        cursorBlinkOn: Bool,
        completion: @escaping @Sendable (Result<TerminalOffscreenCaptureResult, Error>) -> Void
    )
}

public extension TerminalGPUBackend {
    func submit(
        scene: TerminalRenderScene,
        cursorBlinkOn: Bool,
        token: TerminalSubmissionToken,
        correlation: TerminalPresentationCorrelation,
        target: TerminalGPURenderTarget,
        onComplete: @escaping @Sendable (TerminalGPUCompletionEvent) -> Void,
        onPresented: @escaping @Sendable (TerminalGPUPresentedEvent) -> Void,
        onNonScreenComplete: @escaping @Sendable (TerminalGPUNonScreenCompletionEvent) -> Void
    ) -> TerminalGPUSubmissionOutcome {
        _ = onNonScreenComplete
        return submit(
            scene: scene,
            cursorBlinkOn: cursorBlinkOn,
            token: token,
            correlation: correlation,
            target: target,
            onComplete: onComplete,
            onPresented: onPresented
        )
    }

    func captureOffscreenAsync(
        scene: TerminalRenderScene,
        cursorBlinkOn: Bool,
        completion: @escaping @Sendable (Result<TerminalOffscreenCaptureResult, Error>) -> Void
    ) {
        do {
            let result = try captureOffscreen(scene: scene, cursorBlinkOn: cursorBlinkOn)
            completion(.success(result))
        } catch {
            completion(.failure(error))
        }
    }
}
