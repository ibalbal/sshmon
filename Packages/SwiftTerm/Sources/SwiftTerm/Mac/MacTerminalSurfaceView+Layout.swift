#if os(macOS)
import AppKit
import CoreGraphics
import CoreText
import Foundation
import Metal
import QuartzCore

extension MacTerminalSurfaceView {
    struct StandaloneLayoutGeometryKey: Equatable {
        let widthBits: UInt64
        let heightBits: UInt64
        let scaleBits: UInt64
        let font: TerminalFontDescription
        let contentInsets: TerminalEdgeInsets
        let fontRegistryGeneration: UInt64
    }

    /// Readable minimum font floor on macOS (8.0 pt): auto-fit shrinks down to this readable floor
    /// before enabling 2D canvas panning.
    public static let defaultMinReadableFontPointSize: Double = 8.0

    public static func viewportMinScale(for font: TerminalFontDescription) -> Double {
        min(1.0, max(1e-4, defaultMinReadableFontPointSize / max(1.0, font.pointSize)))
    }

    public var currentViewportTransform: TerminalViewportTransform {
        latestPresentedSnapshot?.layout.viewportTransform ?? .identity
    }

    /// Computes viewport bounds/clamping against the surface's live requested `panOffset` so
    /// consecutive pan deltas arriving before the next Metal draw accumulate without loss.
    private var liveViewportTransform: TerminalViewportTransform {
        let baseLayout = latestPresentedSnapshot?.layout ?? presentationState.layout.layout
        return TerminalViewportTransform.compute(
            gridCols: baseLayout.columns,
            gridRows: baseLayout.rows,
            cellWidthPoints: baseLayout.cellMetrics.widthPoints,
            cellHeightPoints: baseLayout.cellMetrics.heightPoints,
            viewportBoundsPoints: baseLayout.viewportBoundsPoints,
            contentInsets: baseLayout.contentInsets,
            minViewportScale: presentationState.transform.minViewportScale,
            manualViewportScale: presentationState.transform.manualViewportScale,
            requestedPanOffset: presentationState.transform.panOffset,
            scalePolicy: presentationState.transform.viewportScalePolicy
        )
    }

    public func updateViewportScalePolicy(_ policy: TerminalViewportScalePolicy) {
        guard presentationState.transform.viewportScalePolicy != policy else { return }
        presentationState.transform.viewportScalePolicy = policy
        let maxPan = liveViewportTransform.maxPanOffset
        presentationState.transform.panOffset = TerminalPoint(
            x: min(maxPan.x, max(0.0, presentationState.transform.panOffset.x)),
            y: min(maxPan.y, max(0.0, presentationState.transform.panOffset.y))
        )
        presentationState.transform.transformRevision &+= 1
        renderSurface.updatePresentation(presentationState)
    }

    public func updateViewportPanOffset(_ panOffset: TerminalPoint) {
        let maxPan = liveViewportTransform.maxPanOffset
        let clampedX = panOffset.x.isFinite ? min(maxPan.x, max(0.0, panOffset.x)) : 0.0
        let clampedY = panOffset.y.isFinite ? min(maxPan.y, max(0.0, panOffset.y)) : 0.0
        let clamped = TerminalPoint(x: clampedX, y: clampedY)
        guard abs(presentationState.transform.panOffset.x - clamped.x) > 1e-4
            || abs(presentationState.transform.panOffset.y - clamped.y) > 1e-4 else { return }
        presentationState.transform.panOffset = clamped
        presentationState.transform.transformRevision &+= 1
        renderSurface.updatePresentation(presentationState)
    }

    /// Applies an incremental pan delta in view points against the live requested pan offset and
    /// returns the actually consumed `(dx, dy)` in pan-offset space.
    @discardableResult
    public func adjustViewportPanOffset(deltaX: Double, deltaY: Double) -> TerminalPoint {
        let transform = liveViewportTransform
        let current = transform.panOffset
        let safeDX = deltaX.isFinite ? deltaX : 0.0
        let safeDY = deltaY.isFinite ? deltaY : 0.0
        let targetX = transform.canPanHorizontally
            ? min(transform.maxPanOffset.x, max(0.0, current.x + safeDX))
            : current.x
        let targetY = transform.canPanVertically
            ? min(transform.maxPanOffset.y, max(0.0, current.y + safeDY))
            : current.y
        let consumed = TerminalPoint(x: targetX - current.x, y: targetY - current.y)
        updateViewportPanOffset(TerminalPoint(x: targetX, y: targetY))
        return consumed
    }

    public func resetViewportPanOffset() {
        updateViewportPanOffset(.zero)
    }

    // MARK: - Window, Visibility & Backing-Scale Lifecycle

    open override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updatePaneAttachment()
        synchronizeWindowRenderThreadAttachment()
        handleBoundsGeometryChanged(boundsSize: bounds.size)
    }

    open override func viewDidHide() {
        super.viewDidHide()
        updatePaneAttachment()
    }

    open override func viewDidUnhide() {
        super.viewDidUnhide()
        updatePaneAttachment()
        handleBoundsGeometryChanged(boundsSize: bounds.size)
    }

    open override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        handleBoundsGeometryChanged(boundsSize: bounds.size)
        resolvedRenderThreadProvider()?.refreshDisplayCadence(for: self)
    }

    open override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        handleBoundsGeometryChanged(boundsSize: newSize)
    }

    open override func layout() {
        super.layout()
        handleBoundsGeometryChanged(boundsSize: bounds.size)
    }

    /// Updates logical content insets in top-down points and recomputes the deterministic layout snapshot.
    public func updateContentInsets(_ insets: TerminalEdgeInsets) {
        guard contentInsets != insets else { return }
        contentInsets = insets
        handleBoundsGeometryChanged(boundsSize: bounds.size)
    }

    // MARK: - Deterministic Monotonic Layout Snapshot Computation

    public static func computeCellMetrics(
        for font: TerminalFontDescription,
        backingScale: Double
    ) -> TerminalCellMetrics {
        MacTerminalLayoutCalculator.cellMetrics(for: font, backingScale: backingScale)
    }

    public static func computeLayoutSnapshot(
        revision: UInt64,
        boundsSize: CGSize,
        backingScale: Double,
        font: TerminalFontDescription,
        contentInsets: TerminalEdgeInsets = .zero,
        subrowOffset: Double = 0.0
    ) -> TerminalLayoutSnapshot {
        MacTerminalLayoutCalculator.layoutSnapshot(
            revision: revision,
            boundsSize: boundsSize,
            backingScale: backingScale,
            font: font,
            contentInsets: contentInsets,
            subrowOffset: subrowOffset
        )
    }

    func activeFindBarTopInset() -> Double {
        guard let bar = findBarView, !bar.isHidden else { return 0 }
        return ceil(Double(bar.frame.maxY)) + 6.0
    }

    func resolveLayoutWithFindBarReservation(_ layout: TerminalLayoutPresentation) -> TerminalLayoutPresentation {
        var nextLayout = layout
        if isFindBarVisible {
            let barTop = activeFindBarTopInset()
            if nextLayout.layout.contentInsets.top < barTop {
                var adjustedInsets = nextLayout.layout.contentInsets
                adjustedInsets.top = barTop
                nextLayout.layout = MacTerminalLayoutCalculator.layoutSnapshot(
                    revision: nextLayout.layout.revision,
                    boundsSize: CGSize(width: nextLayout.layout.boundsWidthPoints, height: nextLayout.layout.boundsHeightPoints),
                    backingScale: nextLayout.layout.scale,
                    font: nextLayout.font,
                    contentInsets: adjustedInsets,
                    subrowOffset: nextLayout.layout.subrowOffset
                )
            }
            lastAppliedFindBarTopInset = barTop
        } else {
            lastAppliedFindBarTopInset = 0
        }
        return nextLayout
    }

    /// Computes a deterministic `TerminalLayoutSnapshot` for `boundsSize` and `backingScale`.
    /// Returns `nil` for zero/non-positive bounds so transient empty frames never collapse the grid.
    public func computeLayoutSnapshot(
        boundsSize: CGSize,
        backingScale: Double,
        font: TerminalFontDescription? = nil,
        contentInsets overrideInsets: TerminalEdgeInsets? = nil
    ) -> TerminalLayoutSnapshot? {
        guard boundsSize.width >= 1, boundsSize.height >= 1,
              boundsSize.width.isFinite, boundsSize.height.isFinite else {
            return nil
        }
        let safeScale = (backingScale.isFinite && backingScale > 0) ? max(1.0, backingScale) : 2.0
        let effectiveFont = font ?? presentationState.layout.font
        var effectiveInsets = overrideInsets ?? contentInsets
        let barTop = activeFindBarTopInset()
        if barTop > 0 {
            // Both the Metal transform and parser grid use this top-down point inset.
            effectiveInsets.top = max(effectiveInsets.top, barTop)
        }
        layoutRevisionCounter &+= 1
        return MacTerminalLayoutCalculator.layoutSnapshot(
            revision: layoutRevisionCounter,
            boundsSize: boundsSize,
            backingScale: safeScale,
            font: effectiveFont,
            contentInsets: effectiveInsets,
            subrowOffset: 0
        )
    }

    // MARK: - Window Render Thread Resolution & Serialized Migration

    func resolvedRenderThreadProvider() -> (any MacWindowRenderThreadProviding)? {
        if let explicit = renderThreadProvider { return explicit }
        guard let window else { return nil }
        if let direct = window as? any MacWindowRenderThreadProviding { return direct }
        if let delegateProvider = window.delegate as? any MacWindowRenderThreadProviding { return delegateProvider }
        if let controllerProvider = window.windowController as? any MacWindowRenderThreadProviding { return controllerProvider }
        return nil
    }

    func synchronizeWindowRenderThreadAttachment() {
        let provider = resolvedRenderThreadProvider()
        let targetThread = window == nil ? nil : provider?.windowRenderThread
        if targetThread != nil {
            syncCurrentMetalLayerGeometry(boundsSize: bounds.size, backingScale: currentBackingScale())
        }
        handoffCoordinator.setDesiredThread(targetThread)
        if targetThread != nil {
            if let provider {
                var policy = surfacePolicy
                policy.displayMaxRefreshRateHz = provider.displayMaxRefreshRateHz
                updateSurfacePolicy(policy)
                provider.refreshDisplayCadence(for: self)
            }
        }
    }

    // MARK: - Layer Geometry & Physical Layer Swap (Zero Implicit Animation)

    static func makeConfiguredMetalLayer(
        frame: CGRect,
        scale: Double,
        configuration: TerminalMetalLayerConfiguration,
        clearColor: TerminalLinearColor
    ) -> CAMetalLayer {
        let layer = TerminalTokenizedMetalLayer(token: 1)
        layer.device = MTLCreateSystemDefaultDevice()
        layer.pixelFormat = MetalPipelineSet.preferredColorPixelFormat
        layer.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        layer.backgroundColor = TerminalMetalLayerSwapDriver.cgColor(from: clearColor)
        configuration.apply(to: layer)
        let safeScale = max(1.0, scale)
        layer.contentsScale = safeScale
        layer.frame = frame
        let px = MacTerminalLayoutCalculator.drawablePixelSize(for: frame.size, backingScale: safeScale)
        layer.drawableSize = CGSize(width: max(1, px.width), height: max(1, px.height))
        return layer
    }

    func installMetalBackingView(for freshBox: TerminalMetalLayerBox) {
        let freshLayer = freshBox.layer
        let freshID = freshBox.layerID != 0 ? freshBox.layerID : layerSwapDriver.layerID(for: freshLayer)
        guard freshID != 0,
              freshID == layerSwapDriver.activeLayerID,
              layerSwapDriver.isMetalLayerEligible(freshLayer) else {
            return
        }
        guard metalBackingView?.layerID != freshID else { return }

        let scale = currentBackingScale()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layerConfiguration.apply(to: freshLayer)
        freshLayer.contentsScale = scale
        freshLayer.frame = CGRect(origin: .zero, size: bounds.size)
        let px = MacTerminalLayoutCalculator.drawablePixelSize(for: bounds.size, backingScale: scale)
        freshLayer.drawableSize = CGSize(width: max(1, px.width), height: max(1, px.height))

        let previousView = metalBackingView
        let freshView = MacTerminalDirectMetalBackingView(
            frame: bounds,
            metalLayer: freshLayer,
            layerID: freshID,
            layerContentsPlacement: layerConfiguration.contentsGravity.nsViewLayerContentsPlacement
        )
        if let firstOverlay = subviews.first(where: { $0 !== previousView }) {
            addSubview(freshView, positioned: .below, relativeTo: firstOverlay)
        } else {
            addSubview(freshView)
        }
        previousView?.removeFromSuperview()
        metalBackingView = freshView
        CATransaction.commit()
    }

    func handleDetachedMetalLayer(detachedBox: TerminalMetalLayerBox) {
        guard layerSwapDriver.activeLayerID == 0 else { return }
        guard let installed = metalBackingView else { return }
        let detachedID = detachedBox.layerID != 0 ? detachedBox.layerID : layerSwapDriver.layerID(for: detachedBox.layer)
        guard detachedID != 0, installed.layerID <= detachedID else { return }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        installed.removeFromSuperview()
        metalBackingView = nil
        self.layer?.backgroundColor = TerminalMetalLayerSwapDriver.cgColor(from: .black)
        CATransaction.commit()
    }

    func syncCurrentMetalLayerGeometry(boundsSize: CGSize, backingScale: Double) {
        let safeScale = max(1.0, backingScale)
        let targetFrame = NSRect(origin: .zero, size: boundsSize)
        let targetLayerFrame = CGRect(origin: .zero, size: boundsSize)
        let px = MacTerminalLayoutCalculator.drawablePixelSize(for: boundsSize, backingScale: safeScale)
        let targetDrawableSize = CGSize(width: px.width, height: px.height)

        let backingNeedsUpdate = metalBackingView.map { $0.frame != targetFrame } ?? false
        let layerNeedsUpdate: Bool
        if let activeLayer = currentMetalLayer {
            layerNeedsUpdate = activeLayer.contentsScale != safeScale
                || activeLayer.frame != targetLayerFrame
                || activeLayer.drawableSize != targetDrawableSize
        } else {
            layerNeedsUpdate = false
        }
        guard backingNeedsUpdate || layerNeedsUpdate else { return }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if backingNeedsUpdate {
            metalBackingView?.frame = targetFrame
        }
        if layerNeedsUpdate, let activeLayer = currentMetalLayer {
            if activeLayer.contentsScale != safeScale {
                activeLayer.contentsScale = safeScale
            }
            if activeLayer.frame != targetLayerFrame {
                activeLayer.frame = targetLayerFrame
            }
            if activeLayer.drawableSize != targetDrawableSize {
                activeLayer.drawableSize = targetDrawableSize
            }
        }
        CATransaction.commit()
    }

    func currentBackingScale() -> Double {
        if let scale = window?.backingScaleFactor, scale >= 1.0 {
            return Double(scale)
        }
        if let scale = NSScreen.main?.backingScaleFactor, scale >= 1.0 {
            return Double(scale)
        }
        return max(1.0, currentLayoutSnapshot.scale)
    }

    private func hasGeometryChanged(for nextSnapshot: TerminalLayoutSnapshot) -> Bool {
        let current = presentationState.layout.layout
        return surfacePolicy.drawableSize != nextSnapshot.drawableSize
            || current.scale != nextSnapshot.scale
            || current.columns != nextSnapshot.columns
            || current.rows != nextSnapshot.rows
            || current.cellMetrics != nextSnapshot.cellMetrics
            || current.contentInsets != nextSnapshot.contentInsets
    }

    private func handleBoundsGeometryChanged(boundsSize: CGSize) {
        let scale = currentBackingScale()
        syncCurrentMetalLayerGeometry(boundsSize: boundsSize, backingScale: scale)
        guard boundsSize.width >= 1, boundsSize.height >= 1,
              boundsSize.width.isFinite, boundsSize.height.isFinite else {
            lastStandaloneGeometryKey = nil
            if !surfacePolicy.drawableSize.isEmpty {
                var nextPolicy = surfacePolicy
                nextPolicy.drawableSize = .zero
                updateSurfacePolicy(nextPolicy)
            }
            return
        }

        let barTop = activeFindBarTopInset()
        if defersLayoutToHost {
            // Host (`SSHShellView`) is the sole layout snapshot owner.
            // 1. Recover drawable policy if returning from `.zero` bounds to valid bounds.
            let recoveryScale = window != nil ? scale : presentationState.layout.layout.scale
            let expectedDrawable = MacTerminalLayoutCalculator.drawablePixelSize(for: boundsSize, backingScale: recoveryScale)
            if surfacePolicy.drawableSize.isEmpty && !expectedDrawable.isEmpty {
                var nextPolicy = surfacePolicy
                nextPolicy.drawableSize = expectedDrawable
                updateSurfacePolicy(nextPolicy)
            }
            // 2. Report surface-owned find-bar top inset changes without recomputing layout locally.
            if abs(barTop - lastAppliedFindBarTopInset) > 1e-4 {
                lastAppliedFindBarTopInset = barTop
                eventDelegate?.terminalView(self, didChangeReservedTopInset: barTop)
            }
            return
        }

        var effectiveInsets = contentInsets
        if barTop > 0 {
            effectiveInsets.top = max(effectiveInsets.top, barTop)
        }
        let geometryKey = StandaloneLayoutGeometryKey(
            widthBits: Double(boundsSize.width).bitPattern,
            heightBits: Double(boundsSize.height).bitPattern,
            scaleBits: scale.bitPattern,
            font: presentationState.layout.font,
            contentInsets: effectiveInsets,
            fontRegistryGeneration: MacTerminalLayoutCalculator.fontRegistryGeneration
        )
        if lastStandaloneGeometryKey == geometryKey && !surfacePolicy.drawableSize.isEmpty {
            return
        }
        guard let nextSnapshot = computeLayoutSnapshot(boundsSize: boundsSize, backingScale: scale) else {
            return
        }
        lastStandaloneGeometryKey = geometryKey
        guard hasGeometryChanged(for: nextSnapshot) else { return }

        var nextLayoutPresentation = presentationState.layout
        nextLayoutPresentation.layout = nextSnapshot
        applyLayout(nextLayoutPresentation)
        lastStandaloneGeometryKey = geometryKey
        eventDelegate?.terminalView(self, didChangeLayout: nextSnapshot)
    }

    private func updatePaneAttachment() {
        var policy = surfacePolicy
        policy.isVisible = window != nil && !isHiddenOrHasHiddenAncestor
        updateSurfacePolicy(policy)
    }

    // MARK: - Canonical Top-Down <-> AppKit Coordinate Conversions

    public func terminalPoint(fromViewPoint point: NSPoint) -> TerminalPoint {
        let y = isFlipped ? Double(point.y) : Double(bounds.height - point.y)
        return TerminalPoint(x: Double(point.x), y: y)
    }

    public func viewRect(fromTerminalRect rect: TerminalRect) -> NSRect {
        let y = isFlipped ? CGFloat(rect.y) : bounds.height - CGFloat(rect.maxY)
        return NSRect(x: CGFloat(rect.x), y: y, width: CGFloat(rect.width), height: CGFloat(rect.height))
    }

    public func screenRect(fromTerminalRect rect: TerminalRect) -> NSRect {
        let localRect = viewRect(fromTerminalRect: rect)
        guard let window else { return localRect }
        let windowRect = convert(localRect, to: nil)
        return window.convertToScreen(windowRect)
    }

    // MARK: - NSAccessibility Bridge (Read-Only from TerminalPresentedSnapshot)

    open override func isAccessibilityElement() -> Bool { !defersLayoutToHost }
    open override func accessibilityRole() -> NSAccessibility.Role? { accessibilityAdapter.accessibilityRole() }
    open override func accessibilityLabel() -> String? { accessibilityAdapter.accessibilityLabel() }
    open override func accessibilityValue() -> Any? { accessibilityAdapter.accessibilityValue(for: latestPresentedSnapshot) }
    open override func accessibilityNumberOfCharacters() -> Int { accessibilityAdapter.accessibilityNumberOfCharacters(for: latestPresentedSnapshot) }
    open override func accessibilityVisibleCharacterRange() -> NSRange { accessibilityAdapter.accessibilityVisibleCharacterRange(for: latestPresentedSnapshot) }
    open override func accessibilitySelectedText() -> String? { accessibilityAdapter.accessibilitySelectedText(for: latestPresentedSnapshot) }
    open override func accessibilitySelectedTextRange() -> NSRange { accessibilityAdapter.accessibilitySelectedTextRange(for: latestPresentedSnapshot) }
    open override func accessibilityString(for range: NSRange) -> String? { accessibilityAdapter.accessibilityString(for: range, in: latestPresentedSnapshot) }
    open override func accessibilityLine(for index: Int) -> Int { accessibilityAdapter.accessibilityLine(for: index, in: latestPresentedSnapshot) }
    open override func accessibilityRange(forLine line: Int) -> NSRange { accessibilityAdapter.accessibilityRange(forLine: line, in: latestPresentedSnapshot) }
    open override func accessibilityFrame(for range: NSRange) -> NSRect { accessibilityAdapter.accessibilityFrame(for: range, in: latestPresentedSnapshot, view: self) }
}
#endif
