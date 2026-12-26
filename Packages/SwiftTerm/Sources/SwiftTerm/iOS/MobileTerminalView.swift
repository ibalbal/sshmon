#if os(iOS) || os(visionOS)
import CoreGraphics
import Metal
import QuartzCore
import UIKit

/// Pure UIKit + `CAMetalLayer` terminal host conforming to `MobileTerminalHostView` (06C-A).
///
/// Ownership invariants (P2-00 §1, §5.2.1; P2-06C):
/// - Owns ZERO live `Terminal`, ZERO CoreGraphics drawing, and ZERO local `SearchService`.
/// - Renders strictly via `TerminalRenderSurface` -> `TerminalRowModel` -> `TerminalMetalRenderer`
///   on the owning `UIWindow`'s dedicated `TerminalWindowRenderThread`.
/// - Cross-session binding/unbinding immediately swaps/detaches `CAMetalLayer` via
///   `TerminalMetalLayerSwapDriver` and revokes `presentedSnapshot`.
@MainActor
open class MobileTerminalView: UIView, MobileTerminalHostView {
    // MARK: - Frozen Boundary & Rendering Kernel

    public weak var eventReceiver: (any MobileTerminalHostEventReceiver)?

    let windowRenderProvider: any MobileWindowRenderThreadProviding
    let metalLayerConfiguration: TerminalMetalLayerConfiguration
    let metalLayerSwapDriver: TerminalMetalLayerSwapDriver
    let isolatedDrawableSource: TerminalIsolatedMetalLayerDrawableSource
    let renderSurface: TerminalRenderSurface
    private let fontMetricsCache = TerminalFontCache()
    private let deinitDetach = DeinitDetachBox()
    private weak var attachedWindow: UIWindow?

    // MARK: - UITextInputTraits & IME Backing Storage

    public var autocapitalizationType: UITextAutocapitalizationType = .none
    public var autocorrectionType: UITextAutocorrectionType = .no
    public var spellCheckingType: UITextSpellCheckingType = .no
    public var smartQuotesType: UITextSmartQuotesType = .no
    public var smartDashesType: UITextSmartDashesType = .no
    public var smartInsertDeleteType: UITextSmartInsertDeleteType = .no
    public var keyboardType: UIKeyboardType = .default
    public var keyboardAppearance: UIKeyboardAppearance = .dark
    public var returnKeyType: UIReturnKeyType = .default

    public weak var inputDelegate: UITextInputDelegate?
    lazy var textInputTokenizer = UITextInputStringTokenizer(textInput: self)
    public internal(set) var markedTextBuffer: String?
    public internal(set) var markedSelectedNSRange = NSRange(location: 0, length: 0)
    var lastPublishedIMEComposition: TerminalIMEComposition?
    public var optionAsMeta: Bool = true

    // MARK: - Layout Constants & Read-Only Core Projection

    let horizontalInset: Double = 6.0
    let verticalInset: Double = 6.0
    var _minReadableFontPointSize: Double = MobileTerminalViewportGeometry.defaultMinReadableFontPointSize
    private(set) var lastComputedCellMetrics: TerminalCellMetrics = .default
    var lastAppliedLayout: TerminalLayoutSnapshot?
    var lastAppliedFontPointSize: Double = 13.0
    var lastAppliedTransform = TerminalTransformPresentation()
    var lastReportedViewportTransform: TerminalViewportTransform?
    private var lastPublishedVisibility: MobileTerminalHostVisibilityState?
    private var isReportingFocus: Bool = false
    private(set) var interactionContext = MobileTerminalHostInteractionContext()

    // MARK: - Sticky Touch Modifiers (Ctrl / Alt / Cmd)

    private var _ctrlModifierState: MobileStickyModifierState = .inactive
    public var ctrlModifierState: MobileStickyModifierState {
        get { _ctrlModifierState }
        set { guard _ctrlModifierState != newValue else { return }; _ctrlModifierState = newValue; accessoryToolbar?.syncModifierStates() }
    }

    private var _altModifierState: MobileStickyModifierState = .inactive
    public var altModifierState: MobileStickyModifierState {
        get { _altModifierState }
        set { guard _altModifierState != newValue else { return }; _altModifierState = newValue; accessoryToolbar?.syncModifierStates() }
    }

    private var _cmdModifierState: MobileStickyModifierState = .inactive
    public var cmdModifierState: MobileStickyModifierState {
        get { _cmdModifierState }
        set { guard _cmdModifierState != newValue else { return }; _cmdModifierState = newValue; accessoryToolbar?.syncModifierStates() }
    }

    public var isCtrlModifierActive: Bool {
        get { ctrlModifierState.isActive }
        set { ctrlModifierState = newValue ? .latched : .inactive }
    }

    // MARK: - Scroll Physics & Interactive Gesture Ephemeral State

    public internal(set) var subRowPixelOffset: CGFloat = 0
    var scrollVelocityPointsPerSec: CGFloat = 0
    var viewportPanVelocityPointsPerSec: CGPoint = .zero
    var scrollDisplayLink: CADisplayLink?
    var lastDisplayLinkTimestamp: CFTimeInterval = 0
    var selectionEdgeAutoScrollVelocity: CGFloat = 0
    var selectionEdgeAutoPanVelocityX: CGFloat = 0
    var lastEdgeAutoScrollPoint: CGPoint?
    var isTouchGestureActive: Bool = false
    var isPinchGestureActive: Bool = false
    var isInteractiveGestureReported: Bool = false
    var isTwoFingerViewportPanActive: Bool = false
    var isTwoFingerViewportPanReported: Bool = false
    var multitouchOwner: MultitouchViewportOwner = .none
    var hasForwardedPinchToBridge: Bool = false
    var pendingRevealAfterInput: Bool = false
    var pendingRevealExpectsCursorMove: Bool = false
    var revealBaselineAnchor: TerminalInputAnchor?
    var revealBaselineSceneRevision: UInt64?

    weak var canvasPanGesture: UIPanGestureRecognizer?
    weak var twoFingerPanGesture: UIPanGestureRecognizer?
    weak var pinchGesture: UIPinchGestureRecognizer?
    var canvasPanMode: CanvasPanMode = .undecided
    var alternateScreenPanResidualPoints: CGFloat = 0
    var pinchAnchorHit: TerminalHitTestResult?
    var pinchFallbackAnchorPoint: TerminalPoint = .zero
    var isViewportScalePinchActive: Bool = false

    enum CanvasPanMode { case undecided, verticalScroll, viewportPan, horizontalSelection, tuiMouseDrag }
    enum MultitouchViewportOwner { case none, twoFingerPan, pinch }

    // MARK: - Selection Handles, Drag Anchors, Edit Menu & Accessibility Cache

    let startSelectionHandle = MobileSelectionHandleView(isStart: true)
    let endSelectionHandle = MobileSelectionHandleView(isStart: false)
    var activeDragAnchorHit: TerminalHitTestResult?
    var draggingHandleFixedHit: TerminalHitTestResult?
    var draggingHandleIsStart: Bool?
    var editMenuInteraction: UIEditMenuInteraction?

    var accessibilityCacheKey: MobileTerminalAccessibilityCacheKey?
    var cachedAccessibilityLineElements: [UIAccessibilityElement] = []

    // MARK: - Accessory Toolbar

    private var _accessoryToolbar: MobileTerminalAccessoryToolbar?
    public var accessoryToolbar: MobileTerminalAccessoryToolbar? {
        get { _accessoryToolbar }
        set { _accessoryToolbar = newValue; if isFirstResponder { reloadInputViews() } }
    }

    override open var inputAccessoryView: UIView? { _accessoryToolbar }

    // MARK: - Initialization & Teardown

    public init(
        frame: CGRect,
        windowRenderProvider: any MobileWindowRenderThreadProviding,
        layerConfiguration: TerminalMetalLayerConfiguration = .default
    ) {
        self.windowRenderProvider = windowRenderProvider
        self.metalLayerConfiguration = layerConfiguration

        let initialLayer = CAMetalLayer()
        initialLayer.device = MTLCreateSystemDefaultDevice()
        initialLayer.pixelFormat = MetalPipelineSet.preferredColorPixelFormat
        layerConfiguration.apply(to: initialLayer)
        initialLayer.backgroundColor = UIColor.black.cgColor
        initialLayer.frame = CGRect(origin: .zero, size: frame.size)

        let containerBox = WeakContainerLayerBox()
        let swapDriver = TerminalMetalLayerSwapDriver(
            initialLayer: initialLayer,
            installReplacement: { fresh, _ in containerBox.insertSublayerAtBottom(fresh.layer) }
        )
        let isolator = TerminalCrossSessionLayerIsolator(driver: swapDriver)
        let drawableSource = TerminalIsolatedMetalLayerDrawableSource(
            swapDriver: swapDriver, isolator: isolator, configuration: layerConfiguration
        )
        let initialPolicy = TerminalSurfacePolicyState(
            isVisible: false, isWindowMinimized: false, isAppActive: true,
            isFocused: false, displayMaxRefreshRateHz: 60, drawableSize: .zero
        )
        let surface = TerminalRenderSurface(
            rowModel: TerminalRowModel(), gpuBackend: UnmountedTerminalGPUBackend(),
            presentation: .default, policy: initialPolicy, layerIsolator: isolator
        )
        let inv = surface.invalidation
        drawableSource.setOnSlotAvailable { inv.invalidate(.retry) }

        self.metalLayerSwapDriver = swapDriver
        self.isolatedDrawableSource = drawableSource
        self.renderSurface = surface

        super.init(frame: frame)

        containerBox.set(self.layer)
        self.layer.insertSublayer(initialLayer, at: 0)
        commonSetup()
    }

    @available(*, unavailable)
    required public init?(coder: NSCoder) {
        return nil
    }

    deinit {
        if let thread = deinitDetach.take() {
            thread.detachPaneAsync(surfaceID: renderSurface.surfaceID, completion: nil)
        }
        renderSurface.invalidate()
        scrollDisplayLink?.invalidate()
    }

    private func commonSetup() {
        isOpaque = true
        backgroundColor = UIColor.black
        isMultipleTouchEnabled = true
        clipsToBounds = true
        isAccessibilityElement = false

        registerForTraitChanges([UITraitDisplayScale.self]) { (self: MobileTerminalView, _) in
            self.syncActiveMetalLayerGeometry()
            self.notifyVisibilityIfNeeded()
        }

        let snapshotBox = WeakMobileViewBox(view: self)
        renderSurface.onPresentedSnapshot = { _ in
            if Thread.isMainThread {
                MainActor.assumeIsolated { snapshotBox.view?.handlePresentedSnapshotDidUpdate() }
            } else {
                DispatchQueue.main.async { MainActor.assumeIsolated { snapshotBox.view?.handlePresentedSnapshotDidUpdate() } }
            }
        }

        setupSelectionHandlesAndInteractions()
        setupGestures()
        syncActiveMetalLayerGeometry()
    }

    // MARK: - MobileTerminalHostView Conformance

    public func bind(to renderSource: TerminalRenderSource, clearColor: TerminalLinearColor?) {
        cancelScrollInertiaAndResetSubrowOffset()
        clearIMEComposition()
        resetTransientSelectionInteraction()
        resetSessionScopedViewportTransform()
        invalidateAccessibilityElements()
        syncActiveMetalLayerGeometry()
        if let clearColor {
            backgroundColor = UIColor(cgColor: TerminalMetalLayerSwapDriver.cgColor(from: clearColor))
        }
        renderSurface.bind(to: renderSource, clearColor: clearColor)
        syncActiveMetalLayerGeometry()
        layoutSelectionHandles()
        notifyViewportTransformIfNeeded()
    }

    public func unbindRenderSource() {
        renderSurface.unbind()
        cancelScrollInertiaAndResetSubrowOffset()
        clearIMEComposition()
        resetTransientSelectionInteraction()
        resetSessionScopedViewportTransform()
        invalidateAccessibilityElements()
        layoutSelectionHandles()
        notifyViewportTransformIfNeeded()
    }

    public func applyPresentation(_ presentation: TerminalPresentationState) {
        lastAppliedLayout = presentation.layout.layout
        lastAppliedFontPointSize = presentation.layout.font.pointSize
        lastAppliedTransform = presentation.transform
        renderSurface.updatePresentation(presentation)
        lastComputedCellMetrics = presentation.layout.layout.cellMetrics
        let desiredKeyboard: UIKeyboardAppearance = presentation.appearance.isDarkAppearance ? .dark : .light
        if keyboardAppearance != desiredKeyboard {
            keyboardAppearance = desiredKeyboard
            if isFirstResponder { reloadInputViews() }
        }
        let bgLinear = MetalColorSpace.linearColor(from: presentation.appearance.defaultBackground)
        let bgCG = TerminalMetalLayerSwapDriver.cgColor(from: bgLinear)
        backgroundColor = UIColor(cgColor: bgCG)
        if let metalLayer = metalLayerSwapDriver.currentMetalLayer {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            metalLayer.backgroundColor = bgCG
            CATransaction.commit()
        }
        let accent = presentation.appearance.accentColor
        let handleColor = UIColor(red: CGFloat(accent.redUnit), green: CGFloat(accent.greenUnit), blue: CGFloat(accent.blueUnit), alpha: 1.0)
        startSelectionHandle.setHandleTint(handleColor)
        endSelectionHandle.setHandleTint(handleColor)
        layoutSelectionHandles()
        notifyViewportTransformIfNeeded()
    }

    public func applyPolicy(_ policy: TerminalSurfacePolicyState) {
        renderSurface.updatePolicy(policy)
        if !policy.isRenderable { stopKineticScroll() }
    }

    public func applyInteractionContext(_ context: MobileTerminalHostInteractionContext) {
        interactionContext = context
        if context.isAlternateScreen {
            cancelScrollInertiaAndResetSubrowOffset()
        } else if context.scroll.topLine >= context.scroll.bottomLine,
                  canvasPanMode != .verticalScroll, abs(scrollVelocityPointsPerSec) < 1.0 {
            subRowPixelOffset = 0
        }
        if context.isHistoryOnly {
            clearIMEComposition()
            if isFirstResponder { _ = resignFirstResponder() }
        }
        layoutSelectionHandles()
        notifyViewportTransformIfNeeded()
    }

    public func computeLayoutSnapshot(for font: TerminalFontDescription, revision: UInt64, subrowOffset: Double) -> TerminalLayoutSnapshot? {
        let vis = visibilityState
        guard !vis.drawableSize.isEmpty else { return nil }
        let metrics = MobileTerminalCellMetricsBuilder.compute(for: font, scale: vis.scale, fontCache: fontMetricsCache)
        lastComputedCellMetrics = metrics
        let grid = TerminalLayoutSnapshot.computeGridDimensions(
            drawableSize: vis.drawableSize, scale: vis.scale, cellMetrics: metrics, contentInsets: vis.contentInsets
        )
        return TerminalLayoutSnapshot(
            revision: revision, drawableSize: vis.drawableSize, scale: vis.scale,
            cellMetrics: metrics, columns: grid.columns, rows: grid.rows,
            contentInsets: vis.contentInsets, subrowOffset: subrowOffset
        )
    }

    public func cancelScrollInertiaAndResetSubrowOffset() {
        stopKineticScroll()
        subRowPixelOffset = 0
        alternateScreenPanResidualPoints = 0
        syncInteractiveGestureActiveState()
    }

    public func clearIMEComposition() {
        guard markedTextBuffer != nil || lastPublishedIMEComposition != nil else { return }
        inputDelegate?.textWillChange(self)
        markedTextBuffer = nil
        markedSelectedNSRange = NSRange(location: 0, length: 0)
        inputDelegate?.textDidChange(self)
        publishIMECompositionIfNeeded(nil)
    }

    public func updateCustomSnippets(_ snippets: [MobileTerminalHostSnippet]) {
        accessoryToolbar?.customSnippets = snippets
    }

    public var presentedSnapshot: TerminalPresentedSnapshot? {
        renderSurface.latestPresentedSnapshot
    }

    public var renderDiagnostics: TerminalRenderDiagnosticsSnapshot {
        renderSurface.diagnostics.snapshot()
    }

    public var visibilityState: MobileTerminalHostVisibilityState {
        let scale = resolvedDisplayScale
        let drawableSize = TerminalPixelSize(
            width: max(0, Int((bounds.width * CGFloat(scale)).rounded())),
            height: max(0, Int((bounds.height * CGFloat(scale)).rounded()))
        )
        let mounted = window != nil
        let visible = mounted && !isHidden && alpha > 0.001 && !drawableSize.isEmpty
        return MobileTerminalHostVisibilityState(
            isMountedInWindow: mounted,
            isVisible: visible,
            drawableSize: drawableSize,
            scale: scale,
            displayMaxRefreshRateHz: max(1, window?.screen.maximumFramesPerSecond ?? 60),
            contentInsets: TerminalEdgeInsets(
                top: verticalInset, leading: horizontalInset,
                bottom: verticalInset, trailing: horizontalInset
            )
        )
    }

    public var isHostFirstResponder: Bool { isFirstResponder }

    @discardableResult
    public func requestHostFocus() -> Bool {
        guard window != nil, !interactionContext.isHistoryOnly else { return false }
        return becomeFirstResponder()
    }

    @discardableResult
    public func resignHostFocus() -> Bool { resignFirstResponder() }

    // MARK: - UIView Lifecycle & Focus

    override open var isHidden: Bool {
        get { super.isHidden }
        set {
            guard super.isHidden != newValue else { return }
            super.isHidden = newValue
            if newValue { stopKineticScroll() }
            notifyVisibilityIfNeeded()
        }
    }

    override open var alpha: CGFloat {
        get { super.alpha }
        set {
            guard super.alpha != newValue else { return }
            super.alpha = newValue
            if newValue <= 0.001 { stopKineticScroll() }
            notifyVisibilityIfNeeded()
        }
    }

    override open func didMoveToWindow() {
        super.didMoveToWindow()
        let previousWindow = attachedWindow
        let nextWindow = window
        syncActiveMetalLayerGeometry()
        if previousWindow !== nextWindow {
            attachedWindow = nextWindow
            let attachedThread = migrateRenderThread(from: previousWindow, to: nextWindow)
            deinitDetach.set(attachedThread)
        }
        if nextWindow == nil {
            stopKineticScroll()
            if !isFirstResponder { notifyFocusChanged(false) }
        }
        notifyVisibilityIfNeeded()
    }

    override open func layoutSubviews() {
        super.layoutSubviews()
        syncActiveMetalLayerGeometry()
        layoutSelectionHandles()
        notifyVisibilityIfNeeded()
        notifyViewportTransformIfNeeded()
    }

    override open var canBecomeFirstResponder: Bool {
        window != nil && !interactionContext.isHistoryOnly
    }

    override open func becomeFirstResponder() -> Bool {
        guard canBecomeFirstResponder else { return false }
        let ok = super.becomeFirstResponder()
        if ok { notifyFocusChanged(true) }
        return ok
    }

    override open func resignFirstResponder() -> Bool {
        let ok = super.resignFirstResponder()
        if ok { notifyFocusChanged(false) }
        return ok
    }

    func notifyFocusChanged(_ isFocused: Bool) {
        guard isFocused != isReportingFocus else { return }
        isReportingFocus = isFocused
        eventReceiver?.hostView(self, didChangeFocus: isFocused)
    }

    override open func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        // interaction-motion.md §5: finger-down stops kinetic scroll on the very same frame.
        stopKineticScroll()
        super.touchesBegan(touches, with: event)
    }

    // MARK: - Internal Helpers

    var effectiveCellHeightPoints: CGFloat {
        max(10.0, CGFloat(presentedSnapshot?.layout.cellMetrics.heightPoints ?? lastComputedCellMetrics.heightPoints))
    }

    func handleCustomSnippetSelection(_ snippet: MobileTerminalHostSnippet) {
        eventReceiver?.hostView(self, didSelectCustomSnippet: snippet)
    }

    func triggerShortcut(_ shortcut: MobileTerminalHostShortcut) {
        eventReceiver?.hostView(self, didTriggerShortcut: shortcut)
    }

    private func notifyVisibilityIfNeeded() {
        let next = visibilityState
        guard next != lastPublishedVisibility else { return }
        lastPublishedVisibility = next
        eventReceiver?.hostView(self, didChangeVisibility: next)
    }

    private var resolvedDisplayScale: Double {
        if let winScale = window?.screen.scale, winScale > 0 { return Double(winScale) }
        let traitScale = traitCollection.displayScale
        return traitScale > 0 ? Double(traitScale) : 2.0
    }
}
#endif
