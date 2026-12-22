#if os(macOS)
import AppKit
import CoreGraphics
import CoreText
import Foundation
import Metal
import QuartzCore

extension MacTerminalSurfaceView {
    // MARK: - Window, Visibility & Backing-Scale Lifecycle

    open override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        synchronizeWindowRenderThreadAttachment()
        updateVisibilityAndBackingGeometry(notifyLayoutDelegate: true)
    }

    open override func viewDidHide() {
        super.viewDidHide()
        updateVisibilityPolicyOnly()
    }

    open override func viewDidUnhide() {
        super.viewDidUnhide()
        updateVisibilityAndBackingGeometry(notifyLayoutDelegate: false)
    }

    open override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateVisibilityAndBackingGeometry(notifyLayoutDelegate: true)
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
        let safeScale = max(1.0, backingScale.isFinite ? backingScale : 2.0)
        let fontCache = TerminalFontCache()
        let ctFont = fontCache.font(for: font, isBold: false, isItalic: false)

        var sampleChar: UniChar = 0x0057 // 'W'
        var glyph: CGGlyph = 0
        var advance = CGSize.zero
        if CTFontGetGlyphsForCharacters(ctFont, &sampleChar, &glyph, 1) {
            _ = CTFontGetAdvancesForGlyphs(ctFont, .horizontal, &glyph, &advance, 1)
        }

        let ascent = Double(CTFontGetAscent(ctFont))
        let descent = Double(CTFontGetDescent(ctFont))
        let leading = Double(max(0, CTFontGetLeading(ctFont)))
        let rawWidth = advance.width > 0 ? Double(advance.width) : (font.pointSize * 0.6)
        let rawHeight = max(1.0, (ascent + descent + leading) * font.lineHeightMultiplier)

        // Snap logical dimensions cleanly to physical pixel grid for razor-sharp 1x and 2x cells.
        let snappedWidthPx = max(1.0, (rawWidth * safeScale).rounded())
        let snappedHeightPx = max(1.0, ceil(rawHeight * safeScale - 1e-4))
        let widthPoints = snappedWidthPx / safeScale
        let heightPoints = snappedHeightPx / safeScale
        let baselinePoints = max(0.0, ceil((descent + leading) * safeScale) / safeScale)
        let underlineThickness = max(0.5, Double(CTFontGetUnderlineThickness(ctFont)))
        let underlineOffset = max(0.5, abs(Double(CTFontGetUnderlinePosition(ctFont))))

        return TerminalCellMetrics(
            widthPoints: widthPoints,
            heightPoints: heightPoints,
            scale: safeScale,
            baselinePoints: baselinePoints,
            underlineThicknessPoints: underlineThickness,
            underlineOffsetPoints: underlineOffset
        )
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
        let safeScale = max(1.0, backingScale.isFinite ? backingScale : 2.0)
        let effectiveFont = font ?? presentationState.layout.font
        let effectiveInsets = overrideInsets ?? contentInsets
        let metrics = Self.computeCellMetrics(for: effectiveFont, backingScale: safeScale)
        let drawableSize = TerminalPixelSize(
            width: max(1, Int((boundsSize.width * safeScale).rounded())),
            height: max(1, Int((boundsSize.height * safeScale).rounded()))
        )
        let grid = TerminalLayoutSnapshot.computeGridDimensions(
            drawableSize: drawableSize,
            scale: safeScale,
            cellMetrics: metrics,
            contentInsets: effectiveInsets
        )
        layoutRevisionCounter &+= 1
        return TerminalLayoutSnapshot(
            revision: layoutRevisionCounter,
            drawableSize: drawableSize,
            scale: safeScale,
            cellMetrics: metrics,
            columns: max(2, grid.columns),
            rows: max(1, grid.rows),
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
        let targetThread = provider?.windowRenderThread
        if targetThread != nil {
            syncCurrentMetalLayerGeometry(boundsSize: bounds.size, backingScale: currentBackingScale())
        }
        handoffCoordinator.setDesiredThread(targetThread)
        if targetThread != nil {
            provider?.refreshDisplayCadence(for: self)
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
        let drawableW = max(1.0, (frame.width * safeScale).rounded())
        let drawableH = max(1.0, (frame.height * safeScale).rounded())
        layer.drawableSize = CGSize(width: drawableW, height: drawableH)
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
        let wPx = max(1.0, (bounds.width * scale).rounded())
        let hPx = max(1.0, (bounds.height * scale).rounded())
        freshLayer.drawableSize = CGSize(width: wPx, height: hPx)

        let previousView = metalBackingView
        let freshView = MacTerminalDirectMetalBackingView(frame: bounds, metalLayer: freshLayer, layerID: freshID)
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
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        metalBackingView?.frame = NSRect(origin: .zero, size: boundsSize)
        if let activeLayer = currentMetalLayer {
            activeLayer.contentsScale = safeScale
            activeLayer.frame = CGRect(origin: .zero, size: boundsSize)
            let drawableW = boundsSize.width >= 1 ? max(1.0, (boundsSize.width * safeScale).rounded()) : 0
            let drawableH = boundsSize.height >= 1 ? max(1.0, (boundsSize.height * safeScale).rounded()) : 0
            activeLayer.drawableSize = CGSize(width: drawableW, height: drawableH)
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
        guard let nextSnapshot = computeLayoutSnapshot(boundsSize: boundsSize, backingScale: scale) else {
            var nextPolicy = surfacePolicy
            nextPolicy.drawableSize = .zero
            updateSurfacePolicy(nextPolicy)
            return
        }
        guard hasGeometryChanged(for: nextSnapshot) else { return }

        var nextLayoutPresentation = presentationState.layout
        nextLayoutPresentation.layout = nextSnapshot
        applyLayout(nextLayoutPresentation)
        eventDelegate?.terminalView(self, didChangeLayout: nextSnapshot)
    }

    private func updateVisibilityPolicyOnly() {
        let isVisible = window != nil && !isHiddenOrHasHiddenAncestor
        var nextPolicy = surfacePolicy
        nextPolicy.isVisible = isVisible
        nextPolicy.isWindowMinimized = window?.isMiniaturized ?? false
        updateSurfacePolicy(nextPolicy)
    }

    private func updateVisibilityAndBackingGeometry(notifyLayoutDelegate: Bool) {
        let provider = resolvedRenderThreadProvider()
        let scale = currentBackingScale()
        syncCurrentMetalLayerGeometry(boundsSize: bounds.size, backingScale: scale)

        let refreshHz = provider?.displayMaxRefreshRateHz
            ?? window?.screen?.maximumFramesPerSecond
            ?? surfacePolicy.displayMaxRefreshRateHz

        var nextPolicy = surfacePolicy
        nextPolicy.isVisible = window != nil && !isHiddenOrHasHiddenAncestor
        nextPolicy.isWindowMinimized = window?.isMiniaturized ?? false
        nextPolicy.displayMaxRefreshRateHz = max(1, refreshHz)

        if let nextSnapshot = computeLayoutSnapshot(boundsSize: bounds.size, backingScale: scale) {
            nextPolicy.drawableSize = nextSnapshot.drawableSize
            if hasGeometryChanged(for: nextSnapshot) {
                var nextLayoutPresentation = presentationState.layout
                nextLayoutPresentation.layout = nextSnapshot
                applyLayout(nextLayoutPresentation)
                if notifyLayoutDelegate {
                    eventDelegate?.terminalView(self, didChangeLayout: nextSnapshot)
                }
            }
        } else {
            nextPolicy.drawableSize = .zero
        }
        updateSurfacePolicy(nextPolicy)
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

    open override func isAccessibilityElement() -> Bool { true }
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
