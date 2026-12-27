#if os(macOS)
import AppKit
import Foundation
import Metal
import QuartzCore

/// Pure AppKit + `CAMetalLayer` macOS terminal rendering host backed exclusively by
/// `TerminalRenderSurface`, `TerminalWindowRenderThread`, and `TerminalPresentedSnapshot`
/// (P2-00 §5.2.1; P2-05C §2.2(1)).
///
/// Guarantees:
/// - Zero live `Terminal`, `Buffer`, `MTKView` references.
/// - Zero animation on terminal content, layout, selection, or cursor (`interaction-motion.md` §2).
/// - Mandatory cross-session physical `CAMetalLayer` isolation and synchronous revocation seal.
/// - Single owner of `TerminalPresentationState` and monotonic per-group invalidation revisions.
@MainActor
open class MacTerminalSurfaceView: NSView, MacTerminalPresentationSink {
    public weak var eventDelegate: (any MacTerminalViewEventDelegate)?
    public private(set) weak var renderThreadProvider: (any MacWindowRenderThreadProviding)?

    /// Overrides the window-derived render-thread provider and immediately reconciles attachment.
    public func setRenderThreadProvider(_ provider: (any MacWindowRenderThreadProviding)?) {
        guard renderThreadProvider !== provider else { return }
        renderThreadProvider = provider
        synchronizeWindowRenderThreadAttachment()
    }

    public let renderSurface: TerminalRenderSurface
    public let layerIsolator: TerminalCrossSessionLayerIsolator
    public let layerSwapDriver: TerminalMetalLayerSwapDriver
    public let layerConfiguration: TerminalMetalLayerConfiguration
    public let accessibilityAdapter: MacTerminalAccessibilityAdapter

    let drawableSource: TerminalIsolatedMetalLayerDrawableSource
    let handoffCoordinator: MacRenderThreadHandoffCoordinator
    var metalBackingView: MacTerminalDirectMetalBackingView?
    var layoutRevisionCounter: UInt64 = 0
    /// When `true`, an enclosing host view (e.g. `SSHShellView`) owns layout calculation and drives `applyLayout(_:)`.
    public var defersLayoutToHost: Bool = false
    var lastAppliedFindBarTopInset: Double = 0
    var lastStandaloneGeometryKey: StandaloneLayoutGeometryKey?
    private var presentedBindingIdentity: TerminalBindingIdentity = .unbound

    public internal(set) var presentationState: TerminalPresentationState
    private let viewportClip: TerminalRect?
    public private(set) var surfacePolicy: TerminalSurfacePolicyState
    public internal(set) var contentInsets: TerminalEdgeInsets
    public internal(set) var currentSearchSummary: TerminalSearchSummary
    public internal(set) var findBarView: TerminalFindBarView?
    public internal(set) var searchTickBarView: TerminalSearchTickBarView?

    var findBarConstraints: [NSLayoutConstraint] = []
    var searchTickBarConstraints: [NSLayoutConstraint] = []

    public var currentMetalLayer: CAMetalLayer? { layerSwapDriver.currentMetalLayer }
    public var latestPresentedSnapshot: TerminalPresentedSnapshot? { renderSurface.latestPresentedSnapshot }
    public var renderDiagnostics: TerminalRenderDiagnosticsSnapshot { renderSurface.diagnostics.snapshot() }
    public var currentLayoutSnapshot: TerminalLayoutSnapshot { presentationState.layout.layout }
    public var isFindBarVisible: Bool { findBarView.map { !$0.isHidden } ?? false }
    /// Surface-owned top inset reservation in points (e.g. visible find bar height) reported to the host.
    public var reservedTopInsetPoints: Double { activeFindBarTopInset() }

    public var attachedWindowRenderThread: TerminalWindowRenderThread? {
        handoffCoordinator.currentTargetThread
    }

    open override var isOpaque: Bool { layerConfiguration.isOpaque }
    open override var isFlipped: Bool { true }
    open override var acceptsFirstResponder: Bool {
        if let hostView = eventDelegate as? NSView, superview === hostView {
            return false
        }
        return true
    }
    open override func becomeFirstResponder() -> Bool {
        acceptsFirstResponder && super.becomeFirstResponder()
    }

    public init(
        frame frameRect: NSRect,
        gpuBackend: (any TerminalGPUBackend)? = nil,
        layerConfiguration: TerminalMetalLayerConfiguration = .default,
        presentation: TerminalPresentationState = .default,
        policy: TerminalSurfacePolicyState? = nil,
        accessibilityAdapter: MacTerminalAccessibilityAdapter? = nil
    ) {
        self.layerConfiguration = layerConfiguration
        self.accessibilityAdapter = accessibilityAdapter ?? MacTerminalAccessibilityAdapter()
        self.contentInsets = presentation.layout.layout.contentInsets
        self.viewportClip = presentation.transform.clipRect
        self.currentSearchSummary = TerminalSearchSummary(
            generation: 0,
            matchCount: 0,
            currentIndex: nil,
            truncated: false,
            status: .cleared
        )

        let initialScale: Double = 2.0
        let resolvedLayout: TerminalLayoutSnapshot
        if frameRect.width >= 1, frameRect.height >= 1 {
            resolvedLayout = MacTerminalLayoutCalculator.layoutSnapshot(
                revision: max(1, presentation.layout.layout.revision),
                boundsSize: frameRect.size,
                backingScale: initialScale,
                font: presentation.layout.font,
                contentInsets: presentation.layout.layout.contentInsets,
                subrowOffset: 0
            )
        } else {
            resolvedLayout = presentation.layout.layout
        }

        var initialPresentation = presentation
        initialPresentation.layout.layout = resolvedLayout
        initialPresentation.transform.drawableSize = resolvedLayout.drawableSize
        initialPresentation.transform.contentInsets = resolvedLayout.contentInsets
        if initialPresentation.transform.minViewportScale <= 0 {
            initialPresentation.transform.minViewportScale = Self.viewportMinScale(for: initialPresentation.layout.font)
        }
        self.presentationState = initialPresentation
        self.layoutRevisionCounter = resolvedLayout.revision

        var initialPolicy = policy ?? TerminalSurfacePolicyState(
            isVisible: false,
            isWindowMinimized: false,
            isAppActive: true,
            isFocused: initialPresentation.interaction.isFocused,
            isLowPowerModeEnabled: ProcessInfo.processInfo.isLowPowerModeEnabled,
            displayMaxRefreshRateHz: 120,
            drawableSize: resolvedLayout.drawableSize,
            accessibility: initialPresentation.accessibility
        )
        if policy == nil {
            initialPolicy.isVisible = false
        }
        self.surfacePolicy = initialPolicy

        let clearLinear = MetalColorSpace.linearColor(from: initialPresentation.appearance.defaultBackground)
        let initialMetalLayer = Self.makeConfiguredMetalLayer(
            frame: CGRect(origin: .zero, size: frameRect.size),
            scale: initialScale,
            configuration: layerConfiguration,
            clearColor: clearLinear
        )

        let weakBox = WeakMacTerminalSurfaceViewBox()
        let swapDriver = TerminalMetalLayerSwapDriver(
            initialLayer: initialMetalLayer,
            containerLayer: nil,
            installReplacement: { _, _ in },
            onLayerReplaced: { oldBox, newBox, _ in
                if let freshBox = newBox {
                    if Thread.isMainThread {
                        MainActor.assumeIsolated { weakBox.view?.installMetalBackingView(for: freshBox) }
                    } else {
                        DispatchQueue.main.async { weakBox.view?.installMetalBackingView(for: freshBox) }
                    }
                } else if let oldBox {
                    if Thread.isMainThread {
                        MainActor.assumeIsolated { weakBox.view?.handleDetachedMetalLayer(detachedBox: oldBox) }
                    } else {
                        DispatchQueue.main.async { weakBox.view?.handleDetachedMetalLayer(detachedBox: oldBox) }
                    }
                }
            }
        )
        let isolator = TerminalCrossSessionLayerIsolator(driver: swapDriver)
        let isolatedDrawableSource = TerminalIsolatedMetalLayerDrawableSource(
            swapDriver: swapDriver,
            isolator: isolator,
            configuration: layerConfiguration
        )
        let surface = TerminalRenderSurface(
            rowModel: TerminalRowModel(),
            gpuBackend: gpuBackend ?? UnattachedMacTerminalGPUBackend(),
            presentation: initialPresentation,
            policy: initialPolicy,
            layerIsolator: isolator
        )
        let invalidationRef = surface.invalidation
        isolatedDrawableSource.setOnSlotAvailable {
            invalidationRef.invalidate(.retry)
        }
        let adapterRef = self.accessibilityAdapter
        surface.onPresentedSnapshot = { _ in
            guard adapterRef.needsPresentedSnapshotSync else { return }
            if Thread.isMainThread { MainActor.assumeIsolated { weakBox.view?.syncPresentedSnapshotAccessibility() } }
            else { DispatchQueue.main.async { weakBox.view?.syncPresentedSnapshotAccessibility() } }
        }
        surface.onBindingIdentityChanged = { _ in
            if Thread.isMainThread { MainActor.assumeIsolated { weakBox.view?.syncBindingIdentity() } }
            else { DispatchQueue.main.async { weakBox.view?.syncBindingIdentity() } }
        }

        self.layerSwapDriver = swapDriver
        self.layerIsolator = isolator
        self.drawableSource = isolatedDrawableSource
        self.renderSurface = surface
        self.handoffCoordinator = MacRenderThreadHandoffCoordinator(
            surface: surface,
            drawableSource: isolatedDrawableSource
        )

        super.init(frame: frameRect)
        weakBox.view = self

        self.wantsLayer = true
        self.layerContentsPlacement = layerConfiguration.contentsGravity.nsViewLayerContentsPlacement
        self.layerContentsRedrawPolicy = .duringViewResize
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        self.layer?.isOpaque = layerConfiguration.isOpaque
        self.layer?.backgroundColor = TerminalMetalLayerSwapDriver.cgColor(from: clearLinear)
        CATransaction.commit()

        installMetalBackingView(for: TerminalMetalLayerBox(initialMetalLayer, layerID: swapDriver.activeLayerID))
    }

    public convenience override init(frame frameRect: NSRect) {
        self.init(
            frame: frameRect,
            gpuBackend: nil,
            layerConfiguration: .default,
            presentation: .default,
            policy: nil
        )
    }

    public required convenience init?(coder: NSCoder) {
        self.init(frame: .zero)
    }

    deinit {
        handoffCoordinator.setDesiredThread(nil)
        renderSurface.invalidate()
    }

    // MARK: - Session Binding & Offscreen Capture

    public func bind(to source: TerminalRenderSource, clearColor: TerminalLinearColor? = nil) {
        let targetIdentity = source.currentBindingIdentity
        if targetIdentity != presentedBindingIdentity {
            presentedBindingIdentity = targetIdentity
            resetSessionPresentation()
        }
        let resolvedClear = clearColor ?? MetalColorSpace.linearColor(from: presentationState.appearance.defaultBackground)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        self.layer?.backgroundColor = TerminalMetalLayerSwapDriver.cgColor(from: resolvedClear)
        if let activeLayer = currentMetalLayer {
            activeLayer.backgroundColor = TerminalMetalLayerSwapDriver.cgColor(from: resolvedClear)
        }
        CATransaction.commit()

        renderSurface.bind(to: source, clearColor: resolvedClear)
        syncBindingIdentity()
    }

    public func unbind() {
        renderSurface.unbind()
        syncBindingIdentity()
    }

    /// Synchronizes session-scoped presentation exclusively against the authoritative binding source
    /// identity (`sessionID` + `accessGeneration`), completely decoupled from layer callback timing.
    func syncBindingIdentity() {
        let current = renderSurface.currentBindingIdentity
        guard current != presentedBindingIdentity else { return }
        presentedBindingIdentity = current
        resetSessionPresentation()
    }

    /// Resets all session-scoped presentation state (IME preedit, hovered link, interaction
    /// metadata, sub-row offset, search results/ticks, and VoiceOver snapshot cache) while
    /// preserving view-scoped layout, appearance, and focus ownership.
    func resetSessionPresentation() {
        if presentationState.clearSessionScopedState() {
            renderSurface.updatePresentation(presentationState)
        }
        updateSearchSummary(
            TerminalSearchSummary(
                generation: 0,
                matchCount: 0,
                currentIndex: nil,
                truncated: false,
                status: .cleared
            )
        )
        accessibilityAdapter.sync(snapshot: nil, view: accessibilityNotificationTarget)
    }

    /// Asynchronously captures the current Metal scene on the owning window's render thread
    /// (`addCompletedHandler`), guaranteeing zero stale pixels after unbind or revocation.
    public func captureOffscreen(
        completion: @escaping @Sendable (Result<TerminalOffscreenCaptureResult?, Error>) -> Void
    ) {
        let gate = renderSurface.sessionGate
        let binding = gate.current
        guard binding.sessionID != 0 else {
            completion(.success(nil))
            return
        }
        if let provider = resolvedRenderThreadProvider() {
            provider.captureOffscreen(surface: renderSurface) { result in
                let current = gate.current
                guard current.sessionID == binding.sessionID,
                      current.bindingGeneration == binding.bindingGeneration else {
                    completion(.success(nil))
                    return
                }
                completion(result)
            }
            return
        }
        if let thread = attachedWindowRenderThread {
            renderSurface.captureOffscreen(on: thread, completion: completion)
            return
        }
        completion(.success(nil))
    }

    // MARK: - MacTerminalPresentationSink

    public func updateIMEComposition(_ composition: TerminalIMEComposition?) {
        guard presentationState.interaction.ime != composition else { return }
        presentationState.interaction.ime = composition
        presentationState.interaction.interactionRevision &+= 1
        renderSurface.updatePresentation(presentationState)
    }

    public func updateInteraction(_ change: MacTerminalInteractionChange) {
        var changed = false
        switch change {
        case .focus(let focused, at: let instant):
            if presentationState.interaction.isFocused != focused {
                presentationState.interaction.isFocused = focused
                changed = true
            }
            if focused && presentationState.interaction.lastInputActivityTime != instant {
                presentationState.interaction.lastInputActivityTime = instant
                changed = true
            }
            if surfacePolicy.isFocused != focused {
                surfacePolicy.isFocused = focused
            }
        case .hoveredLink(let link, modifierActive: let modifierActive):
            if presentationState.interaction.hoveredLink != link
                || presentationState.interaction.linkModifierActive != modifierActive {
                presentationState.interaction.hoveredLink = link
                presentationState.interaction.linkModifierActive = modifierActive
                changed = true
            }
        case .interactiveGesture(let isActive):
            if presentationState.interaction.isInteractiveGestureActive != isActive {
                presentationState.interaction.isInteractiveGestureActive = isActive
                changed = true
            }
        case .inputActivity(sequence: let sequence, at: let instant):
            let nextSeq = max(presentationState.interaction.lastInputEventSequence, sequence)
            if presentationState.interaction.lastInputEventSequence != nextSeq
                || presentationState.interaction.lastInputActivityTime != instant {
                presentationState.interaction.lastInputEventSequence = nextSeq
                presentationState.interaction.lastInputActivityTime = instant
                changed = true
            }
        }
        guard changed else { return }
        presentationState.interaction.interactionRevision &+= 1
        renderSurface.updatePresentation(presentationState)
    }

    public func updateSubrowOffset(_ subrowOffset: Double) {
        let clamped = subrowOffset.isFinite ? subrowOffset : 0
        guard abs(presentationState.transform.subrowOffset - clamped) > 1e-6 else { return }
        presentationState.transform.subrowOffset = clamped
        presentationState.transform.transformRevision &+= 1
        renderSurface.updatePresentation(presentationState)
    }

    public func applyLayout(_ layout: TerminalLayoutPresentation) {
        var nextLayout = defersLayoutToHost ? layout : resolveLayoutWithFindBarReservation(layout)
        let layoutContentChanged = nextLayout.layout != presentationState.layout.layout
            || nextLayout.font != presentationState.layout.font
            || nextLayout.ligaturesEnabled != presentationState.layout.ligaturesEnabled
            || nextLayout.customProceduralGlyphsEnabled != presentationState.layout.customProceduralGlyphsEnabled
            || nextLayout.antiAliasCustomBlockGlyphs != presentationState.layout.antiAliasCustomBlockGlyphs
        if layoutContentChanged {
            let nextRevision = max(nextLayout.layoutRevision, presentationState.layout.layoutRevision &+ 1)
            nextLayout.layoutRevision = nextRevision
            layoutRevisionCounter = max(layoutRevisionCounter, nextLayout.layout.revision)
        }
        presentationState.layout = nextLayout
        if !defersLayoutToHost { lastStandaloneGeometryKey = nil }
        if !defersLayoutToHost, !isFindBarVisible { contentInsets = nextLayout.layout.contentInsets }
        syncCurrentMetalLayerGeometry(boundsSize: bounds.size, backingScale: nextLayout.layout.scale)

        var transformChanged = false
        // The grid inset moves row zero. Clip the extra row drawn during smooth scrolling too.
        let grid = nextLayout.layout
        let top = grid.contentInsets.top
        let clip = isFindBarVisible
            ? grid.effectiveClipRect(transformClip: viewportClip).intersection(
                TerminalRect(x: 0, y: top, width: grid.boundsWidthPoints, height: grid.boundsHeightPoints - top))
            : viewportClip
        if presentationState.transform.clipRect != clip {
            presentationState.transform.clipRect = clip
            transformChanged = true
        }
        if presentationState.transform.drawableSize != nextLayout.layout.drawableSize {
            presentationState.transform.drawableSize = nextLayout.layout.drawableSize
            transformChanged = true
        }
        if presentationState.transform.contentInsets != nextLayout.layout.contentInsets {
            presentationState.transform.contentInsets = nextLayout.layout.contentInsets
            transformChanged = true
        }
        let nextMinScale = Self.viewportMinScale(for: nextLayout.font)
        if abs(presentationState.transform.minViewportScale - nextMinScale) > 1e-6 {
            presentationState.transform.minViewportScale = nextMinScale
            transformChanged = true
        }
        if transformChanged {
            presentationState.transform.transformRevision &+= 1
        }

        renderSurface.updatePresentation(presentationState)

        if surfacePolicy.drawableSize != nextLayout.layout.drawableSize {
            surfacePolicy.drawableSize = nextLayout.layout.drawableSize
            renderSurface.updatePolicy(surfacePolicy)
        }
    }

    public func updateDisplayAppearance(
        _ appearance: TerminalAppearancePresentation,
        accessibility: TerminalAccessibilityPreferences
    ) {
        var nextAppearance = appearance
        let appearanceChanged = nextAppearance != presentationState.appearance
        if appearanceChanged {
            nextAppearance.appearanceRevision = max(
                nextAppearance.appearanceRevision,
                presentationState.appearance.appearanceRevision &+ 1
            )
            presentationState.appearance = nextAppearance
        }
        let accessibilityChanged = presentationState.accessibility != accessibility
        presentationState.accessibility = accessibility

        if appearanceChanged {
            let clearLinear = MetalColorSpace.linearColor(from: nextAppearance.defaultBackground)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            self.layer?.backgroundColor = TerminalMetalLayerSwapDriver.cgColor(from: clearLinear)
            if let activeLayer = currentMetalLayer {
                activeLayer.backgroundColor = TerminalMetalLayerSwapDriver.cgColor(from: clearLinear)
            }
            CATransaction.commit()
        }

        if appearanceChanged || accessibilityChanged {
            renderSurface.updatePresentation(presentationState)
        }

        if surfacePolicy.accessibility != accessibility {
            surfacePolicy.accessibility = accessibility
            renderSurface.updatePolicy(surfacePolicy)
        }
        findBarView?.applyAccessibility(accessibility)
        searchTickBarView?.applyAccessibility(accessibility)
    }

    public func updateSurfacePolicy(_ policy: TerminalSurfacePolicyState) {
        guard surfacePolicy != policy else { return }
        surfacePolicy = policy
        presentationState.interaction.isFocused = policy.isFocused
        presentationState.accessibility = policy.accessibility
        renderSurface.updatePolicy(policy)
        findBarView?.applyAccessibility(policy.accessibility)
        searchTickBarView?.applyAccessibility(policy.accessibility)
    }

    private var accessibilityNotificationTarget: NSView {
        defersLayoutToHost ? (eventDelegate as? NSView ?? self) : self
    }

    private func syncPresentedSnapshotAccessibility() {
        accessibilityAdapter.sync(snapshot: latestPresentedSnapshot, view: accessibilityNotificationTarget)
    }
}
#endif
