import AppKit
import Foundation
import QuartzCore
import SSHMonCore
import SwiftTerm

/// Pure AppKit terminal input, IME, anchored selection, accessibility, semantic shell,
/// and responder host. Owns ZERO live `Terminal` references and communicates exclusively
/// with `MacTerminalSessionDriver` and `MacTerminalSurfaceHosting`.
@MainActor
final class SSHShellView: NSView, FloatingDragExcluding {
    // MARK: - Bound Session & Surface Owners

    weak var driver: (any MacTerminalSessionDriver)?
    var surfaceHost: (any MacTerminalSurfaceHosting)?

    var latestPresentedSnapshot: TerminalPresentedSnapshot? {
        surfaceHost?.latestPresentedSnapshot
    }

    /// Single-owner writable state projected directly from `MacTerminalSessionDriver`.
    var acceptsShellInput: Bool {
        driver?.state.canWrite ?? false
    }

    var isAlternateScreen: Bool {
        driver?.state.modes.alternateScreen ?? false
    }

    var isCursorHidden: Bool {
        driver?.state.modes.cursorHidden ?? false
    }

    var scrollbackDistance: Int {
        guard let scroll = driver?.state.scroll else { return 0 }
        return max(0, scroll.bottomLine - scroll.topLine)
    }

    var hasSelection: Bool {
        latestPresentedSnapshot?.selection != nil || hasPendingAppliedSelectionForCurrentSnapshot
    }

    var hasPendingAppliedSelectionForCurrentSnapshot: Bool {
        guard activeSelectionAnchorHit != nil,
              activeSelectionExtentHit != nil,
              let snapshot = latestPresentedSnapshot else {
            return false
        }
        return activeSelectionBindingGeneration == snapshot.bindingGeneration
            && activeSelectionSceneRevision == snapshot.sceneRevision
    }

    var currentViewportTransform: TerminalViewportTransform {
        latestPresentedSnapshot?.layout.viewportTransform ?? .identity
    }

    var rowHeight: CGFloat {
        if let snap = latestPresentedSnapshot {
            return max(8, CGFloat(snap.layout.cellMetrics.heightPoints))
        }
        return max(8, CGFloat(currentLayout.cellMetrics.heightPoints))
    }

    var canvasBackgroundColor: NSColor {
        let palette = SSHTerminalAppearance.presentationBuilder.enginePalette(for: appearanceInput)
        return SSHTerminalAppearance.nsColor(from: palette.background)
    }

    var appliedPaletteIsDark: Bool {
        let raw = appearanceInput.isDarkAppearance ? appearanceInput.themeIDDark : appearanceInput.themeIDLight
        let theme = TerminalColorTheme(rawValue: raw) ?? .adaptive
        return theme.resolvesDark(appIsDark: appearanceInput.isDarkAppearance)
    }

    // MARK: - Platform Behavior & Presentation State

    var optionAsMetaKey = false
    var confirmMultilinePasteEnabled = true
    var copyOnSelectEnabled = true
    var allowMouseReporting = true
    var allowRightClickMouseReporting = false
    var fontLigaturesEnabled: Bool {
        get { appearanceInput.ligaturesEnabled }
        set {
            guard newValue != appearanceInput.ligaturesEnabled else { return }
            let next = MacTerminalAppearanceInput(
                fontFamily: appearanceInput.fontFamily,
                baseFontSize: appearanceInput.baseFontSize,
                temporaryFontSizeDelta: appearanceInput.temporaryFontSizeDelta,
                lineHeightMultiplier: appearanceInput.lineHeightMultiplier,
                themeIDLight: appearanceInput.themeIDLight,
                themeIDDark: appearanceInput.themeIDDark,
                ligaturesEnabled: newValue,
                cursorStyle: appearanceInput.cursorStyle,
                osc52Policy: appearanceInput.osc52Policy,
                scrollbackLines: appearanceInput.scrollbackLines,
                isDarkAppearance: appearanceInput.isDarkAppearance,
                accessibility: appearanceInput.accessibility
            )
            applyAppearanceInput(next, forceLayout: true)
        }
    }
    var osc52Policy: TerminalOSC52Policy {
        get { appearanceInput.osc52Policy }
        set {
            guard newValue != appearanceInput.osc52Policy else { return }
            let next = MacTerminalAppearanceInput(
                fontFamily: appearanceInput.fontFamily,
                baseFontSize: appearanceInput.baseFontSize,
                temporaryFontSizeDelta: appearanceInput.temporaryFontSizeDelta,
                lineHeightMultiplier: appearanceInput.lineHeightMultiplier,
                themeIDLight: appearanceInput.themeIDLight,
                themeIDDark: appearanceInput.themeIDDark,
                ligaturesEnabled: appearanceInput.ligaturesEnabled,
                cursorStyle: appearanceInput.cursorStyle,
                osc52Policy: newValue,
                scrollbackLines: appearanceInput.scrollbackLines,
                isDarkAppearance: appearanceInput.isDarkAppearance,
                accessibility: appearanceInput.accessibility
            )
            applyAppearanceInput(next)
        }
    }
    var allowOSC52ClipboardEnabled: Bool {
        get { osc52Policy != .block }
        set { osc52Policy = newValue ? .confirmToast : .block }
    }
    var visualBellEnabled = true
    var clipboard: any TerminalClipboard = SystemTerminalClipboard()

    var appearanceInput = MacTerminalAppearanceInput(
        fontFamily: SSHTerminalAppearance.autoFontID,
        baseFontSize: Double(SSHTerminalAppearance.defaultFontSize),
        lineHeightMultiplier: Double(SSHTerminalAppearance.lineHeight),
        themeIDLight: TerminalColorTheme.adaptive.rawValue,
        themeIDDark: TerminalColorTheme.adaptive.rawValue,
        ligaturesEnabled: true,
        cursorStyle: .steadyBlock,
        osc52Policy: .confirmToast,
        scrollbackLines: SSHTerminalAppearance.defaultScrollbackLimit,
        isDarkAppearance: true,
        accessibility: .default
    )
    var currentLayout: TerminalLayoutSnapshot = .default {
        didSet {
            let previous = TerminalSize(cols: max(2, oldValue.columns), rows: max(1, oldValue.rows))
            let next = TerminalSize(cols: max(2, currentLayout.columns), rows: max(1, currentLayout.rows))
            if previous != next {
                localViewportSizeChanged?(next)
            }
        }
    }
    var layoutRevision: UInt64 = 0
    var baseContentInsets: TerminalEdgeInsets = .zero
    var lastComputedLayoutKey: ShellLayoutInputKey?
    var lastAppliedFontDescription: TerminalFontDescription?
    var lastAppliedFontRegistryGeneration: UInt64 = 0
    var fontRegistryObserver: NotificationObserverToken?
    var appearanceRevision: UInt64 = 0
    var engineConfigRevision: UInt64 = 0
    var inputEventSequence: UInt64 = 0
    enum ScrollGestureDestination: Equatable {
        case remoteMouse
        case localHorizontalPan
        case localPanOrScroll
    }

    var subrowOffset: Double = 0
    var scrollAccumulator = TerminalScrollAccumulator()
    var momentumSuppressedUntilNextTrackpadBegin = false
    var activeScrollGestureDestination: ScrollGestureDestination?

    // MARK: - View-Owned Transient Interaction State

    var markedTextStorage: NSAttributedString?
    var markedSelectedRange = NSRange(location: NSNotFound, length: 0)
    enum KeyPressRoute { case local, terminal }
    var keyPressRoutes: [UInt16: KeyPressRoute] = [:]
    var pendingKeyDownEvent: NSEvent?
    var didEmitFromInterpretKeyEvents = false
    var pendingOrderedInputTail: Task<Void, Never>?
    var orderedInputTailToken: UInt64 = 0
    /// Session-owned broadcast paste barrier storage (`SSHTerminalSession`); never wiped by `unbindSurface()`.
    weak var broadcastBarrierOwner: (any MacTerminalBroadcastBarrierOwning)?

    var dragAnchorHit: TerminalHitTestResult?
    var dragAnchorBindingGeneration: UInt64 = 0
    var activeSelectionAnchorHit: TerminalHitTestResult?
    var activeSelectionExtentHit: TerminalHitTestResult?
    var activeSelectionBindingGeneration: UInt64 = 0
    var activeSelectionSceneRevision: UInt64 = 0
    var selectionCopyGeneration: UInt64 = 0
    var isSelectionDragging = false
    var activeRemoteMouseButton: TerminalMouseButton?
    var hoveredLink: TerminalHoveredLink?
    var commandModifierActive = false

    var cachedSemanticSnapshot: TerminalSemanticSnapshot?
    var cachedSemanticRevision: UInt64 = 0
    var currentSearchQuery: TerminalSearchQuery?
    var currentSearchSummary: TerminalSearchSummary?
    var searchGenerationCeiling: UInt64 = 0
    var lastReportedFocusState: Bool?
    var lastAnnouncedTextContentRevision: UInt64 = 0

    // MARK: - UI Coordination Callbacks (Wired by Session/Window Hosts)

    var viewportChanged: (() -> Void)?
    var localViewportSizeChanged: ((TerminalSize) -> Void)?
    var interactiveResizeStateChanged: ((Bool) -> Void)?
    var inputActivityChanged: ((UInt64) -> Void)?
    var selectionDidChange: ((Bool) -> Void)?
    var fontAdjustment: ((CGFloat) -> Void)?
    var resetFontRequested: (() -> Void)?
    var clearRequested: (() -> Void)?
    var toggleOptionAsMetaRequested: (() -> Void)?
    var newTabRequested: (() -> Void)?
    var newTabInCurrentDirectoryRequested: (() -> Void)?
    var closeTabRequested: (() -> Void)?
    var sessionCommands: @MainActor () -> [MacSessionCommand] = { [] }
    var requestControlRequested: (() -> Void)?
    var switchTabByDeltaRequested: ((Int) -> Void)?
    var selectTabIndexRequested: ((Int) -> Void)?
    var multilinePasteRequested: ((PendingTerminalPaste) -> Void)?
    var pasteDeliveryFeedback: ((TerminalDeliveryResult, String) -> Void)?
    var osc52ConfirmRequested: ((String, Int) -> Void)?
    var toggleCopyOnSelectRequested: (() -> Void)?
    var toggleAllowOSC52Requested: (() -> Void)?
    var selectOSC52PolicyRequested: ((TerminalOSC52Policy) -> Void)?
    var toggleAllowMouseReportingRequested: (() -> Void)?
    var toggleRightClickMouseReportingRequested: (() -> Void)?
    var toggleFontLigaturesRequested: (() -> Void)?
    var toggleVisualBellRequested: (() -> Void)?
    var injectShellIntegrationRequested: (() -> Void)?
    var resetTerminalStateRequested: (() -> Void)?
    var openSFTPRequested: (() -> Void)?
    var openCommandPaletteRequested: (() -> Void)?
    var toggleBroadcastInputRequested: (() -> Void)?
    var isBroadcastInputActiveProvider: (() -> Bool)?
    var linkStatusSummaryProvider: (() -> (summary: String, isRelay: Bool)?)?
    var clipboardCopiedFeedback: (() -> Void)?
    var semanticCommandStateChangedHandler: (() -> Void)?
    var currentDirectoryProvider: (() -> String?)?
    var semanticLinkOpened: ((SemanticLinkHit, String, [String: String]) -> Bool)?
    var openRemoteFileInQuickLookRequested: ((String) -> Void)?
    var openLocalhostDirectRequested: ((URL) -> Void)?
    var browserOpener: (URL) -> Void = { NSWorkspace.shared.open($0) }
    var connectionMenuAction: (() -> (title: String, action: () -> Void)?)?
    var appearanceChanged: (() -> Void)?
    var windowAttachmentChanged: ((Bool) -> Void)?
    var windowKeyFocusChanged: ((Bool) -> Void)?
    var didBecomeFirstResponder: (() -> Void)?
    var splitRightRequested: (() -> Void)?
    var splitDownRequested: (() -> Void)?
    var closeSplitPaneRequested: (() -> Void)?
    var focusNextPaneRequested: (() -> Void)?
    var focusPreviousPaneRequested: (() -> Void)?
    var canSplitProvider: (() -> Bool)?
    var hasSplitsProvider: (() -> Bool)?
    /// Returns sibling split panes participating in Broadcast Input (`⌥⌘I`) in deterministic order
    /// (empty when broadcast is off or there are no splits). Owned by `TerminalSplitContainer` (`05C-D`).
    var broadcastTargetsProvider: (() -> [SSHShellView])?

    // MARK: - Subviews, Visual Bell, Live Resize HUD & Lifecycle State

    var visualBellOverlayLayer: CALayer?
    var visualBellTask: Task<Void, Never>?
    var visualBellToken = UUID()
    var isVisualBellFlashing = false

    let resizeWorkItems = ResizeWorkItemBox()
    var liveResizeHUDView: NSView?
    var liveResizeHUDLabel: NSTextField?
    private var dividerResizingActive = false
    var isInteractiveDividerResizing: Bool {
        get { dividerResizingActive }
        set {
            guard newValue != dividerResizingActive else { return }
            dividerResizingActive = newValue
            notifyInteractiveResizeStateChanged()
            if newValue {
                recomputeLayoutAndCommitIfNeeded(force: true)
            } else {
                scheduleLiveResizeHUDAutoHide()
            }
        }
    }
    var isLiveResizeHUDVisible: Bool { liveResizeHUDView.map { !$0.isHidden && $0.alphaValue > 0.01 } ?? false }
    var liveResizeHUDText: String? { isLiveResizeHUDVisible ? liveResizeHUDLabel?.stringValue : nil }

    var pendingFocusOnAttach = false
    var lastAppliedBackingScaleFactor: CGFloat = 0
    var windowObservers: [NotificationObserverToken] = []
    var tracking: NSTrackingArea?
    var viewportPending = false
    var geometryHolds = 0
    var geometrySuspended: Bool { geometryHolds > 0 }
    func beginGeometryTransition() { geometryHolds += 1 }

    lazy var scrollIndicatorController = ScrollIndicatorFadeController(owner: self)

    var ownsInputResponder: Bool {
        guard let responder = window?.firstResponder else { return false }
        if responder === self { return true }
        if let view = responder as? NSView, view.isDescendant(of: self) { return true }
        if let editor = responder as? NSTextView, let field = editor.delegate as? NSView {
            return field.isDescendant(of: self)
        }
        return false
    }

    // MARK: - Initialization & Binding

    override init(frame: CGRect) { super.init(frame: frame); configureViewHierarchy() }
    required init?(coder: NSCoder) { super.init(coder: coder); configureViewHierarchy() }
    deinit { visualBellTask?.cancel(); resizeWorkItems.cancelAll() }

    private func configureViewHierarchy() {
        wantsLayer = true; layer?.isOpaque = true
        layerContentsPlacement = .topLeft; layerContentsRedrawPolicy = .duringViewResize
        registerForDraggedTypes([.fileURL, .string])
        let font = SSHTerminalAppearance.presentationBuilder.fontDescription(for: appearanceInput)
        currentLayout = SSHTerminalAppearance.layoutMetrics.layoutSnapshot(
            revision: 0, boundsSize: bounds.size,
            backingScale: Double(window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0),
            font: font, contentInsets: baseContentInsets, subrowOffset: 0
        )
        fontRegistryObserver = NotificationObserverToken(
            name: MacTerminalLayoutCalculator.fontRegistryDidChangeNotification, object: nil
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, !self.geometrySuspended else { return }
                self.recomputeLayoutAndCommitIfNeeded(force: false)
            }
        }
    }

    // MARK: - NSView Responder, Layout & Event Overrides

    var isCanvasInteractiveProvider: (() -> Bool)?
    var isLogicallyFocusedPaneProvider: (() -> Bool)?
    var isCanvasInteractive: Bool { isCanvasInteractiveProvider?() ?? true }
    override var acceptsFirstResponder: Bool { isCanvasInteractive }
    override var canBecomeKeyView: Bool {
        super.canBecomeKeyView && (isLogicallyFocusedPaneProvider?() ?? true)
    }
    override var isOpaque: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    override func becomeFirstResponder() -> Bool {
        guard isCanvasInteractive else { return false }
        let accepted = super.becomeFirstResponder()
        if accepted {
            pendingFocusOnAttach = false
            didBecomeFirstResponder?()
            reportFocusChange(true)
        }
        return accepted
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned {
            keyPressRoutes.removeAll()
            clearIMEComposition()
            reportFocusChange(false)
        }
        return resigned
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        if let hostedView = surfaceHost?.hostedSurfaceView, hostedView.frame != bounds {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            hostedView.frame = bounds
            CATransaction.commit()
        }
        guard !geometrySuspended else { return }
        recomputeLayoutAndCommitIfNeeded(force: false)
    }

    override func layout() {
        super.layout()
        if let hostedView = surfaceHost?.hostedSurfaceView, hostedView.frame != bounds {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            hostedView.frame = bounds
            CATransaction.commit()
        }
        if !geometrySuspended {
            recomputeLayoutAndCommitIfNeeded(force: false)
        }
        layoutLiveResizeHUDIfNeeded()
        layoutVisualBellLayerIfNeeded()
        (superview as? TerminalContainer)?.refreshSemanticCommandGutter()
    }

    override func viewWillStartLiveResize() {
        super.viewWillStartLiveResize()
        notifyInteractiveResizeStateChanged()
    }

    override func viewDidEndLiveResize() {
        super.viewDidEndLiveResize()
        notifyInteractiveResizeStateChanged()
        recomputeLayoutAndCommitIfNeeded(force: true)
        scheduleLiveResizeHUDAutoHide()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        handleViewDidMoveToWindow()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        handleBackingPropertiesChanged()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        appearanceChanged?()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.inVisibleRect, .mouseEnteredAndExited, .mouseMoved, .activeAlways],
            owner: self
        )
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) { super.mouseEntered(with: event); showScrollIndicator() }
    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        fadeScrollIndicator()
        clearHoveredLinkIfNeeded()
    }

    override func scrollWheel(with event: NSEvent) { handleScrollWheel(with: event) }
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        handlePerformKeyEquivalent(with: event) { super.performKeyEquivalent(with: $0) }
    }
    override func keyDown(with event: NSEvent) { handleKeyDown(with: event) }
    override func keyUp(with event: NSEvent) { handleKeyUp(with: event) }
    override func flagsChanged(with event: NSEvent) { handleFlagsChanged(with: event) }
    override func mouseDown(with event: NSEvent) { handleMouseDown(with: event) }
    override func mouseDragged(with event: NSEvent) { handleMouseDragged(with: event) }
    override func mouseUp(with event: NSEvent) { handleMouseUp(with: event) }
    override func mouseMoved(with event: NSEvent) { handleMouseMoved(with: event) }
    override func rightMouseDown(with event: NSEvent) { handleRightMouseDown(with: event) }
    override func rightMouseDragged(with event: NSEvent) { handleRightMouseDragged(with: event) }
    override func rightMouseUp(with event: NSEvent) { handleRightMouseUp(with: event) }
    override func otherMouseDown(with event: NSEvent) { handleOtherMouseDown(with: event) }
    override func otherMouseDragged(with event: NSEvent) { handleOtherMouseDragged(with: event) }
    override func otherMouseUp(with event: NSEvent) { handleOtherMouseUp(with: event) }
    override func menu(for event: NSEvent) -> NSMenu? { buildContextMenu(for: event) }
    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation { handleDraggingEntered(sender) }
    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation { handleDraggingUpdated(sender) }
    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool { handlePerformDragOperation(sender) }

    @objc func copy(_ sender: Any?) {
        Task { @MainActor [weak self] in
            _ = await self?.copySelectionToClipboard()
        }
    }

    @objc func paste(_ sender: Any?) {
        guard acceptsShellInput else { return }
        let rawText = clipboard.string(forType: .string) ?? ""
        enqueuePaste(rawText, mode: .interactive)
    }

    override func selectAll(_ sender: Any?) {
        clearLocalSelectionAnchors()
        driver?.select(.all)
        selectionDidChange?(true)
    }

    @objc func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        validateTerminalUserInterfaceItem(item)
    }
}
