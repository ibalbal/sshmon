import Foundation
import simd

// MARK: - Canonical Coordinate System & Units (Stage 0 Frozen Contract)
//
// 1. Logical Layout / Hit-Test / IME / VoiceOver Space (Top-Down Points):
//    - Origin `(0, 0)` is the top-left corner of the terminal surface bounds.
//    - `+X` points right; `+Y` points downward.
//    - Units are display-independent points (`Double`).
//    - `viewportRow = absoluteRow - scroll.topLine`:
//      row `0` is the top visible row, `rows - 1` is the bottom visible row;
//      `-1` and `rows` are the optional top/bottom overscan rows for smooth scrolling.
//    - `rowTopPoints(viewportRow) = contentInsets.top + Double(viewportRow) * cellMetrics.heightPoints - subrowOffset`
//    - `rowBottomPoints(viewportRow) = rowTopPoints(viewportRow) + cellMetrics.heightPoints`
//      When `subrowOffset > 0` (scrolling partially downward into newer lines), rows shift upward
//      so bottom overscan row `rows` enters from the bottom edge.
//
// 2. Physical Drawable Pixel Space (Bottom-Left Pixels, matching `Shaders.metal`):
//    - Origin `(0, 0)` is the bottom-left corner of the `CAMetalLayer` drawable.
//    - `+X` points right; `+Y` points upward.
//    - Units are physical pixels (`Float`), `viewport = (Float(drawableSize.width), Float(drawableSize.height))`.
//    - `rowOriginXPixels = Float(contentInsets.leading * scale)`
//    - `rowOriginYPixels(viewportRow) = Float(Double(drawableSize.height) - rowBottomPoints(viewportRow) * scale)`
//
// 3. Row-Local GPU Space (Bottom-Left Pixels within a single row):
//    - Origin `(0, 0)` is the bottom-left corner of the row (`x = 0` at col 0, `y = 0` at row bottom).
//    - Row height spans `[0, cellMetrics.heightPixels]`.
//    - `RowTransform.rowOffset = SIMD2<Float>(rowOriginXPixels, rowOriginYPixels(viewportRow))`.
//
// 4. Atlas UV Space:
//    - Normalized `[0, 1] x [0, 1]`. `GlyphAtlas.write` vertically flips CoreGraphics bitmap rows
//      so bottom-left quad corners (`kQuadCorners` y = 0) map directly to `texOrigin.y` and top
//      corners (y = 1) map to `texOrigin.y + texSize.y`.

/// Physical drawable dimensions in integer pixels.
public struct TerminalPixelSize: Equatable, Hashable, Sendable {
    public var width: Int
    public var height: Int

    public init(width: Int, height: Int) {
        self.width = max(0, width)
        self.height = max(0, height)
    }

    public var isEmpty: Bool {
        width <= 0 || height <= 0
    }

    public var simd: SIMD2<Float> {
        SIMD2<Float>(Float(width), Float(height))
    }

    public static let zero = TerminalPixelSize(width: 0, height: 0)
}

/// Logical surface content padding in display-independent points.
public struct TerminalEdgeInsets: Equatable, Hashable, Sendable {
    public var top: Double
    public var leading: Double
    public var bottom: Double
    public var trailing: Double

    public init(top: Double = 0, leading: Double = 0, bottom: Double = 0, trailing: Double = 0) {
        self.top = max(0, top)
        self.leading = max(0, leading)
        self.bottom = max(0, bottom)
        self.trailing = max(0, trailing)
    }

    public var horizontal: Double { leading + trailing }
    public var vertical: Double { top + bottom }

    public static let zero = TerminalEdgeInsets()
}

/// Top-down logical coordinate in display-independent points.
public struct TerminalPoint: Equatable, Hashable, Sendable {
    public var x: Double
    public var y: Double

    public init(x: Double, y: Double) {
        self.x = x
        self.y = y
    }

    public static let zero = TerminalPoint(x: 0, y: 0)
}

/// Top-down logical rectangle in display-independent points.
public struct TerminalRect: Equatable, Hashable, Sendable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = max(0, width)
        self.height = max(0, height)
    }

    public var minX: Double { x }
    public var minY: Double { y }
    public var maxX: Double { x + width }
    public var maxY: Double { y + height }
    public var isEmpty: Bool { width <= 0 || height <= 0 }

    public func contains(_ point: TerminalPoint) -> Bool {
        !isEmpty
            && point.x >= minX && point.x < maxX
            && point.y >= minY && point.y < maxY
    }

    public func intersection(_ other: TerminalRect) -> TerminalRect {
        let loX = max(minX, other.minX)
        let loY = max(minY, other.minY)
        let hiX = min(maxX, other.maxX)
        let hiY = min(maxY, other.maxY)
        guard hiX > loX, hiY > loY else {
            return TerminalRect(x: loX, y: loY, width: 0, height: 0)
        }
        return TerminalRect(x: loX, y: loY, width: hiX - loX, height: hiY - loY)
    }

    public static let zero = TerminalRect(x: 0, y: 0, width: 0, height: 0)
}

/// Straight-alpha linear-light RGBA color matching `Shaders.metal` `.bgra8Unorm_srgb` targets.
public struct TerminalLinearColor: Equatable, Hashable, Sendable {
    public var r: Float
    public var g: Float
    public var b: Float
    public var a: Float

    public init(r: Float, g: Float, b: Float, a: Float = 1.0) {
        self.r = r
        self.g = g
        self.b = b
        self.a = min(1.0, max(0.0, a))
    }

    public init(simd: SIMD4<Float>) {
        self.init(r: simd.x, g: simd.y, b: simd.z, a: simd.w)
    }

    public var simd: SIMD4<Float> {
        SIMD4<Float>(r, g, b, a)
    }

    /// Rec. 709 relative luminance in linear light `[0, 1]`.
    public var relativeLuminance: Float {
        min(1.0, max(0.0, 0.2126 * r + 0.7152 * g + 0.0722 * b))
    }

    public static let clear = TerminalLinearColor(r: 0, g: 0, b: 0, a: 0)
    public static let black = TerminalLinearColor(r: 0, g: 0, b: 0, a: 1)
    public static let white = TerminalLinearColor(r: 1, g: 1, b: 1, a: 1)
}

/// Single authoritative layout geometry published by the platform layer and shared by
/// glyph/image positioning, background clipping, cursor, hit-testing, IME, handles,
/// VoiceOver, and PTY resize coordination (§5.2.1).
public struct TerminalLayoutSnapshot: Equatable, Hashable, Sendable {
    public var revision: UInt64
    /// Physical drawable dimensions in pixels.
    public var drawableSize: TerminalPixelSize
    /// Backing pixel scale factor (`> 0`).
    public var scale: Double
    /// Authoritative cell dimensions and baseline metrics.
    public var cellMetrics: TerminalCellMetrics
    /// Terminal grid column count (`>= 1`).
    public var columns: Int
    /// Terminal grid visible row count (`>= 1`).
    public var rows: Int
    /// Content insets in top-down points.
    public var contentInsets: TerminalEdgeInsets
    /// Fractional vertical sub-row scroll offset in points.
    public var subrowOffset: Double
    /// Uniform viewport scaling & 2D pan transform applied on GPU and inverse-mapped for hit-test/IME.
    public var viewportTransform: TerminalViewportTransform

    public init(
        revision: UInt64,
        drawableSize: TerminalPixelSize,
        scale: Double,
        cellMetrics: TerminalCellMetrics,
        columns: Int,
        rows: Int,
        contentInsets: TerminalEdgeInsets = .zero,
        subrowOffset: Double = 0,
        viewportTransform: TerminalViewportTransform = .identity
    ) {
        self.revision = revision
        self.drawableSize = drawableSize
        self.scale = max(1.0, scale)
        self.cellMetrics = cellMetrics
        self.columns = max(1, columns)
        self.rows = max(1, rows)
        self.contentInsets = contentInsets
        self.subrowOffset = subrowOffset
        self.viewportTransform = viewportTransform
    }

    /// Logical bounds width in points.
    public var boundsWidthPoints: Double {
        Double(drawableSize.width) / scale
    }

    /// Logical bounds height in points.
    public var boundsHeightPoints: Double {
        Double(drawableSize.height) / scale
    }

    /// Deterministic grid calculation guaranteeing identical inputs produce identical `(columns, rows)`
    /// and monotonic expansion of `drawableSize` never decreases `columns` or `rows`.
    public static func computeGridDimensions(
        drawableSize: TerminalPixelSize,
        scale: Double,
        cellMetrics: TerminalCellMetrics,
        contentInsets: TerminalEdgeInsets = .zero
    ) -> (columns: Int, rows: Int) {
        let safeScale = max(1.0, scale)
        let usableWidthPx = max(0.0, Double(drawableSize.width) - contentInsets.horizontal * safeScale)
        let usableHeightPx = max(0.0, Double(drawableSize.height) - contentInsets.vertical * safeScale)
        let cellWPx = max(1.0, cellMetrics.widthPoints * safeScale)
        let cellHPx = max(1.0, cellMetrics.heightPoints * safeScale)
        let cols = max(1, Int(floor((usableWidthPx + 1e-6) / cellWPx)))
        let rows = max(1, Int(floor((usableHeightPx + 1e-6) / cellHPx)))
        return (cols, rows)
    }

    /// Top Y coordinate (top-down points) for a viewport-relative row (`0..<rows`, or overscan `-1`/`rows`).
    public func rowTopPoints(viewportRow: Int) -> Double {
        contentInsets.top + Double(viewportRow) * cellMetrics.heightPoints - subrowOffset
    }

    /// Bottom Y coordinate (top-down points) for a viewport-relative row.
    public func rowBottomPoints(viewportRow: Int) -> Double {
        rowTopPoints(viewportRow: viewportRow) + cellMetrics.heightPoints
    }

    /// Leading X coordinate (top-down points) for a zero-based column.
    public func columnLeftPoints(column: Int) -> Double {
        contentInsets.leading + Double(column) * cellMetrics.widthPoints
    }

    /// Cell bounding rectangle in top-down points.
    public func cellRectPoints(viewportRow: Int, column: Int, columnSpan: Int = 1) -> TerminalRect {
        TerminalRect(
            x: columnLeftPoints(column: column),
            y: rowTopPoints(viewportRow: viewportRow),
            width: Double(max(1, columnSpan)) * cellMetrics.widthPoints,
            height: cellMetrics.heightPoints
        )
    }

    /// Row-local horizontal offset in physical GPU pixels (`RowTransform.rowOffset.x`).
    public var rowOriginXPixels: Float {
        Float((contentInsets.leading * scale).rounded())
    }

    /// Bottom-left GPU pixel Y offset for a viewport-relative row (`RowTransform.rowOffset.y`),
    /// snapped to physical pixel boundaries for <= 0.5 px agreement across drawing, hit-test, and IME.
    public func rowOriginYPixels(viewportRow: Int) -> Float {
        Float((Double(drawableSize.height) - rowBottomPoints(viewportRow: viewportRow) * scale).rounded())
    }

    /// Top-down viewport bounds rectangle in logical points.
    public var viewportBoundsPoints: TerminalRect {
        TerminalRect(x: 0, y: 0, width: boundsWidthPoints, height: boundsHeightPoints)
    }

    /// Usable content rectangle in top-down logical points after subtracting `contentInsets`.
    public var usableContentRectPoints: TerminalRect {
        TerminalRect(
            x: contentInsets.leading,
            y: contentInsets.top,
            width: max(0.0, boundsWidthPoints - contentInsets.horizontal),
            height: max(0.0, boundsHeightPoints - contentInsets.vertical)
        )
    }

    /// Unified effective top-down clip rectangle shared by GPU scissor, hit-test, a11y, and IME
    /// (`usableContentRectPoints ∩ transformClip`, identical for identity and scaled states).
    public func effectiveClipRect(transformClip: TerminalRect?) -> TerminalRect {
        let base = usableContentRectPoints
        guard let transformClip else { return base }
        return base.intersection(transformClip)
    }

    /// Converts a top-down logical rect in points into physical bottom-left drawable pixels.
    public func drawablePixelClipRect(for topDownRect: TerminalRect) -> TerminalGPUClipRect {
        let drawableH = Double(drawableSize.height)
        let minX = Float((topDownRect.minX * scale).rounded())
        let maxX = Float((topDownRect.maxX * scale).rounded())
        let minY = Float((drawableH - topDownRect.maxY * scale).rounded())
        let maxY = Float((drawableH - topDownRect.minY * scale).rounded())
        return TerminalGPUClipRect(
            minX: minX,
            minY: min(minY, maxY),
            maxX: max(minX, maxX),
            maxY: max(minY, maxY)
        )
    }

    /// Maps a top-down point Y to a viewport-relative row index (may be negative or `>= rows` for overscan).
    public func viewportRow(atPointY y: Double) -> Int {
        Int(floor((y - contentInsets.top + subrowOffset) / cellMetrics.heightPoints))
    }

    /// Converts a grid-space top-down point to exclusive physical SGR-Pixel (DECSET 1016)
    /// coordinates in `0..<gridWidthPx` × `0..<gridHeightPx`.
    public func sgrPixelCoordinates(
        forGridPoint gridPoint: TerminalPoint,
        gridColumns: Int? = nil,
        gridRows: Int? = nil
    ) -> (pixelX: Int, pixelY: Int) {
        let cols = max(1, gridColumns ?? columns)
        let rowsCount = max(1, gridRows ?? rows)
        let gridWidthPts = Double(cols) * max(1e-4, cellMetrics.widthPoints)
        let gridHeightPts = Double(rowsCount) * max(1e-4, cellMetrics.heightPoints)
        let localX = min(gridWidthPts, max(0.0, gridPoint.x - contentInsets.leading))
        let localY = min(gridHeightPts, max(0.0, gridPoint.y - rowTopPoints(viewportRow: 0)))
        let safeScale = max(1.0, scale)
        let maxPixelX = max(0, Int(floor(gridWidthPts * safeScale)) - 1)
        let maxPixelY = max(0, Int(floor(gridHeightPts * safeScale)) - 1)
        return (
            pixelX: min(maxPixelX, max(0, Int(floor(localX * safeScale)))),
            pixelY: min(maxPixelY, max(0, Int(floor(localY * safeScale))))
        )
    }

    /// Maps a top-down point X to a clamped zero-based column (`0..<columns`).
    public func clampedColumn(atPointX x: Double) -> Int {
        let raw = Int(floor((x - contentInsets.leading) / cellMetrics.widthPoints))
        return max(0, min(columns - 1, raw))
    }

    public static let `default` = TerminalLayoutSnapshot(
        revision: 0,
        drawableSize: TerminalPixelSize(width: 1280, height: 768),
        scale: 2.0,
        cellMetrics: .default,
        columns: 80,
        rows: 24,
        contentInsets: .zero,
        subrowOffset: 0
    )
}

/// Single authoritative per-line geometric transform shared by GPU drawing, hit-testing, IME,
/// selection handles, hyperlinks, and accessibility (§5.2.1 / S3).
public struct TerminalPresentedLineTransform: Equatable, Hashable, Sendable {
    public var renderMode: BufferLine.RenderLineMode
    /// Horizontal cell scaling (`1.0` for `.single`, `2.0` for DEC double-width / double-height).
    public var horizontalScale: Double
    /// Vertical cell scaling (`1.0` for `.single`/`.doubleWidth`, `2.0` for `.doubledTop`/`.doubledDown`).
    public var verticalScale: Double
    /// Physical-pixel-rounded row origin X in bottom-left drawable pixels.
    public var rowOriginXPixels: Float
    /// Physical-pixel-rounded row origin Y in bottom-left drawable pixels.
    public var rowOriginYPixels: Float
    /// Effective top-down clip rectangle in logical points.
    public var clipRect: TerminalRect

    public init(
        renderMode: BufferLine.RenderLineMode = .single,
        horizontalScale: Double? = nil,
        verticalScale: Double? = nil,
        rowOriginXPixels: Float = 0,
        rowOriginYPixels: Float = 0,
        clipRect: TerminalRect = TerminalLayoutSnapshot.default.viewportBoundsPoints
    ) {
        self.renderMode = renderMode
        self.horizontalScale = horizontalScale ?? ((renderMode == .single) ? 1.0 : 2.0)
        self.verticalScale = verticalScale ?? ((renderMode == .doubledTop || renderMode == .doubledDown) ? 2.0 : 1.0)
        self.rowOriginXPixels = rowOriginXPixels
        self.rowOriginYPixels = rowOriginYPixels
        self.clipRect = clipRect
    }

    public static func make(
        viewportRow: Int,
        renderMode: BufferLine.RenderLineMode,
        layout: TerminalLayoutSnapshot,
        clipRect: TerminalRect? = nil
    ) -> TerminalPresentedLineTransform {
        TerminalPresentedLineTransform(
            renderMode: renderMode,
            horizontalScale: (renderMode == .single) ? 1.0 : 2.0,
            verticalScale: (renderMode == .doubledTop || renderMode == .doubledDown) ? 2.0 : 1.0,
            rowOriginXPixels: layout.rowOriginXPixels,
            rowOriginYPixels: layout.rowOriginYPixels(viewportRow: viewportRow),
            clipRect: layout.effectiveClipRect(transformClip: clipRect)
        )
    }

    /// Visible column count on this row accounting for DEC double-width scaling.
    public func visibleColumnCount(layout: TerminalLayoutSnapshot) -> Int {
        max(1, Int(ceil(Double(layout.columns) / max(1.0, horizontalScale))))
    }

    /// Physical-pixel-rounded row-local X offset for `column` under this row's horizontal scale.
    public func columnLeftLocalPixels(column: Int, layout: TerminalLayoutSnapshot) -> Float {
        Float((Double(column) * layout.cellMetrics.widthPixels * horizontalScale).rounded())
    }

    /// Unscaled grid-space bottom-left pixel rect `(x0, y0, x1, y1)` for a column span on this line.
    public func gridCellDrawablePixelRect(
        column: Int,
        columnSpan: Int = 1,
        layout: TerminalLayoutSnapshot
    ) -> (x0: Float, y0: Float, x1: Float, y1: Float) {
        let lo = max(0, column)
        let hi = lo + max(1, columnSpan)
        let x0 = rowOriginXPixels + columnLeftLocalPixels(column: lo, layout: layout)
        let x1 = rowOriginXPixels + columnLeftLocalPixels(column: hi, layout: layout)
        let y0 = rowOriginYPixels
        let y1 = rowOriginYPixels + Float(layout.cellMetrics.heightPixels.rounded())
        return (x0, y0, x1, y1)
    }

    /// Drawable-space bottom-left pixel rect `(x0, y0, x1, y1)` in unscaled grid pixels.
    public func cellDrawablePixelRect(
        column: Int,
        columnSpan: Int = 1,
        layout: TerminalLayoutSnapshot
    ) -> (x0: Float, y0: Float, x1: Float, y1: Float) {
        gridCellDrawablePixelRect(column: column, columnSpan: columnSpan, layout: layout)
    }

    /// Unscaled grid-space top-down logical point rect for a column span (for IME layout & GPU quads).
    public func gridCellRectPoints(
        column: Int,
        columnSpan: Int = 1,
        layout: TerminalLayoutSnapshot
    ) -> TerminalRect {
        let px = gridCellDrawablePixelRect(column: column, columnSpan: columnSpan, layout: layout)
        let scale = max(1.0, layout.scale)
        let drawableH = Double(layout.drawableSize.height)
        let ptX0 = Double(px.x0) / scale
        let ptX1 = Double(px.x1) / scale
        let ptY0 = (drawableH - Double(px.y1)) / scale
        let ptY1 = (drawableH - Double(px.y0)) / scale
        return TerminalRect(
            x: ptX0,
            y: ptY0,
            width: max(0, ptX1 - ptX0),
            height: max(0, ptY1 - ptY0)
        )
    }

    /// View-space top-down logical point rect for a column span (mapped via `layout.viewportTransform`).
    public func cellRectPoints(
        column: Int,
        columnSpan: Int = 1,
        layout: TerminalLayoutSnapshot,
        clipped: Bool = false
    ) -> TerminalRect {
        let gridRect = gridCellRectPoints(column: column, columnSpan: columnSpan, layout: layout)
        let viewRect = layout.viewportTransform.gridToView(gridRect)
        return clipped ? viewRect.intersection(clipRect) : viewRect
    }

    /// View-space top-down logical bounding rect for the row (spanning authoritative grid width).
    public func lineRectPoints(layout: TerminalLayoutSnapshot) -> TerminalRect {
        let scale = max(1.0, layout.scale)
        let drawableH = Double(layout.drawableSize.height)
        let pxX0 = Double(rowOriginXPixels)
        let pxX1 = pxX0 + (Double(layout.columns) * layout.cellMetrics.widthPixels).rounded()
        let pxY0 = Double(rowOriginYPixels)
        let pxY1 = pxY0 + layout.cellMetrics.heightPixels.rounded()
        let gridRect = TerminalRect(
            x: pxX0 / scale,
            y: (drawableH - pxY1) / scale,
            width: max(0, (pxX1 - pxX0) / scale),
            height: max(0, (pxY1 - pxY0) / scale)
        )
        return layout.viewportTransform.gridToView(gridRect)
    }

    /// Maps an unscaled grid-space X point to a zero-based column across authoritative `layout.columns`.
    public func clampedColumn(atGridPointX x: Double, layout: TerminalLayoutSnapshot) -> Int {
        let scale = max(1.0, layout.scale)
        let localPx = x * scale - Double(rowOriginXPixels)
        let stepPx = max(1.0, layout.cellMetrics.widthPixels * horizontalScale)
        let raw = Int(floor((localPx + 1e-6) / stepPx))
        let maxCol = max(0, visibleColumnCount(layout: layout) - 1)
        return max(0, min(maxCol, raw))
    }

    /// Maps a view-space logical X point to a zero-based column by inverse-mapping through `viewportTransform`.
    public func clampedColumn(atPointX x: Double, layout: TerminalLayoutSnapshot) -> Int {
        let gridX = layout.viewportTransform.viewToGrid(TerminalPoint(x: x, y: 0)).x
        return clampedColumn(atGridPointX: gridX, layout: layout)
    }
}
