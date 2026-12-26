import Foundation
#if canImport(CoreText)
import CoreText
#endif

// MARK: - Atlas-Independent Logical Scene Primitives

#if canImport(CoreText)
/// Immutable, reference-shared wrapper retaining the exact CoreText run `CTFont`.
///
/// Preserves full CoreText font identity (hidden UI fonts, cascade lists, optical variants,
/// variation axes, and font matrices) across shaping, row caches, and glyph atlas lookup
/// without reconstructing fonts by PostScript name.
///
/// Thread safety: `CTFont` is an immutable CoreFoundation type and every stored field is
/// initialized once as `let`.
/// Lock discipline: `==` calls `CFEqual`; callers must not compare or look up keys holding
/// `TerminalGlyphFont` while holding a lock that could invert with CoreText/system locks.
public final class TerminalGlyphFont: Hashable, @unchecked Sendable {
    let ctFont: CTFont
    private let cachedCFHash: CFHashCode
    public let isColorHint: Bool

    init(ctFont: CTFont) {
        self.ctFont = ctFont
        self.cachedCFHash = CFHash(ctFont)
        self.isColorHint = CTFontGetSymbolicTraits(ctFont).contains(.traitColorGlyphs)
    }

    public static func == (lhs: TerminalGlyphFont, rhs: TerminalGlyphFont) -> Bool {
        lhs === rhs || CFEqual(lhs.ctFont, rhs.ctFont)
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(cachedCFHash)
    }
}
#endif

/// Logical glyph identifier stored in long-lived `TerminalRowModel` caches.
///
/// Strictly forbids storing raw `MTLTexture` handles or absolute atlas UV coordinates so
/// atlas growth, atlas reset, and Metal device rebuilds never require re-shaping cached rows (§5.2.1).
public enum TerminalLogicalGlyphKey: Equatable, Hashable, Sendable {
    #if canImport(CoreText)
    /// CoreText glyph rasterized from the exact run `CTFont` at device scale `scaleMilli / 1000.0`.
    case fontGlyph(
        font: TerminalGlyphFont,
        scaleMilli: Int,
        glyphID: UInt16
    )
    #endif
    /// Procedurally rasterized box-drawing, block-element, Powerline, or geometric symbol.
    case procedural(
        codePoint: UInt32,
        cellWidthPx: Int,
        cellHeightPx: Int,
        baseThicknessPx: Int,
        scaleMilli: Int,
        antiAlias: Bool
    )

    /// Single shared scale-to-milli quantization used across shaping, overlays, IME, and atlas rasterization.
    public static func quantizedScaleMilli(for scale: Double) -> Int {
        let clamped = scale.isFinite ? max(1.0, scale) : 1.0
        return max(1000, Int((clamped * 1000.0).rounded()))
    }

    /// Converts a quantized `scaleMilli` key component back to a display scale factor (`>= 1.0`).
    public static func scale(fromScaleMilli scaleMilli: Int) -> Double {
        Double(max(1000, scaleMilli)) / 1000.0
    }
}

/// Solid-color rectangle primitive in bottom-left pixel space (row-local for rows, drawable-local for overlays).
public struct TerminalPreparedQuad: Equatable, Hashable, Sendable {
    public var x0: Float
    public var y0: Float
    public var x1: Float
    public var y1: Float
    public var color: TerminalLinearColor
    public var clip: TerminalGPUClipRect?

    public init(
        x0: Float,
        y0: Float,
        x1: Float,
        y1: Float,
        color: TerminalLinearColor,
        clip: TerminalGPUClipRect? = nil
    ) {
        self.x0 = x0
        self.y0 = y0
        self.x1 = x1
        self.y1 = y1
        self.color = color
        self.clip = clip
    }
}

/// Atlas-independent glyph placement resolved into atlas UVs by the Metal resource layer at encode time.
///
/// Coordinate & bearing convention (strictly shared by RowModel & Metal):
/// - For `.fontGlyph`: BOTH `originX` and `originY` are pre-bearing pen/baseline pixel coordinates
///   (row-local bottom-left pixels for row glyphs; drawable bottom-left pixels for overlays).
///   The Metal resource layer rasterizes the unscaled run `CTFont` at `scaleMilli / 1000.0`,
///   quantizes `(originX, originY)` (respecting `allowSubpixel`), and adds pixel-space
///   `bitmap.bearing.x` / `bitmap.bearing.y` without re-scaling origins or fit boxes.
/// - For `.procedural`: `originX` and `originY` are the cell box's bottom-left pixel coordinates and
///   `(explicitWidth, explicitHeight)` give the exact pixel box size (no bearing added).
/// - For DEC double-height modes (`renderMode == .doubledTop` / `.doubledDown`), the Metal layer
///   transforms with `pivotY = cellHeightPx` for `.doubledTop` and `pivotY = 0` for `.doubledDown`.
public struct TerminalPreparedGlyph: Equatable, Hashable, Sendable {
    public var key: TerminalLogicalGlyphKey
    /// Pre-bearing pen/baseline X for `.fontGlyph`; cell bottom-left X for `.procedural` (bottom-left pixels).
    public var originX: Float
    /// Pre-bearing pen/baseline Y for `.fontGlyph`; cell bottom-left Y for `.procedural` (bottom-left pixels).
    public var originY: Float
    /// Explicit pixel width (`> 0` for `.procedural` glyphs; `0` uses rasterized bitmap width for `.fontGlyph`).
    public var explicitWidth: Float
    /// Explicit pixel height (`> 0` for `.procedural` glyphs; `0` uses rasterized bitmap height for `.fontGlyph`).
    public var explicitHeight: Float
    public var color: TerminalLinearColor
    /// Linear luminance of the underlying cell background for stem-weight correction (`styleParams.x`).
    public var backgroundLuminance: Float
    /// True for procedural geometric glyphs to bypass stem-weight correction (`styleParams.z = 1`).
    public var bypassStemWeight: Bool
    /// Optional aspect-fit box (row-local bottom-left pixels) for oversized isolated PUA/NerdFont/emoji
    /// glyphs so the Metal layer can fit the rasterized bitmap without RowModel needing to rasterize.
    public var fitBox: TerminalGPUClipRect?
    /// When true, allows fractional subpixel Y placement (e.g. during non-zero sub-row smooth scroll).
    public var allowSubpixel: Bool
    public var renderMode: BufferLine.RenderLineMode
    public var clip: TerminalGPUClipRect?

    public init(
        key: TerminalLogicalGlyphKey,
        originX: Float,
        originY: Float,
        explicitWidth: Float = 0,
        explicitHeight: Float = 0,
        color: TerminalLinearColor,
        backgroundLuminance: Float = 0,
        bypassStemWeight: Bool = false,
        fitBox: TerminalGPUClipRect? = nil,
        allowSubpixel: Bool = false,
        renderMode: BufferLine.RenderLineMode = .single,
        clip: TerminalGPUClipRect? = nil
    ) {
        self.key = key
        self.originX = originX
        self.originY = originY
        self.explicitWidth = explicitWidth
        self.explicitHeight = explicitHeight
        self.color = color
        self.backgroundLuminance = backgroundLuminance
        self.bypassStemWeight = bypassStemWeight
        self.fitBox = fitBox
        self.allowSubpixel = allowSubpixel
        self.renderMode = renderMode
        self.clip = clip
    }
}

/// Resource-keyed image draw instruction in row-local bottom-left pixels (stores `ImageResourceKey`, NEVER `MTLTexture`).
public struct TerminalPreparedImageDraw: Equatable, Hashable, Sendable {
    public var placementID: UInt64
    public var resourceKey: ImageResourceKey
    public var rectX0: Float
    public var rectY0: Float
    public var rectX1: Float
    public var rectY1: Float
    /// Normalized source image crop `[0, 1]`.
    public var uvX0: Float
    public var uvY0: Float
    public var uvX1: Float
    public var uvY1: Float
    public var zIndex: Int
    public var isPlaceholder: Bool
    public var preserveAspectRatio: Bool
    public var clip: TerminalGPUClipRect?

    public init(
        placementID: UInt64,
        resourceKey: ImageResourceKey,
        rectX0: Float,
        rectY0: Float,
        rectX1: Float,
        rectY1: Float,
        uvX0: Float = 0,
        uvY0: Float = 0,
        uvX1: Float = 1,
        uvY1: Float = 1,
        zIndex: Int = 0,
        isPlaceholder: Bool = false,
        preserveAspectRatio: Bool = true,
        clip: TerminalGPUClipRect? = nil
    ) {
        self.placementID = placementID
        self.resourceKey = resourceKey
        self.rectX0 = rectX0
        self.rectY0 = rectY0
        self.rectX1 = rectX1
        self.rectY1 = rectY1
        self.uvX0 = uvX0
        self.uvY0 = uvY0
        self.uvX1 = uvX1
        self.uvY1 = uvY1
        self.zIndex = zIndex
        self.isPlaceholder = isPlaceholder
        self.preserveAspectRatio = preserveAspectRatio
        self.clip = clip
    }
}

/// Immutable, reference-shared row representation cached in `TerminalRowModel` LRU.
///
/// All stored properties are `let` + `Sendable`, making this strictly `Sendable` under Swift 6
/// without `@unchecked` while allowing O(1) reuse across `TerminalRenderScene` snapshots.
public final class TerminalPreparedRow: Sendable {
    public let identity: UInt64
    public let layoutRevision: UInt64
    public let appearanceRevision: UInt64
    public let renderMode: BufferLine.RenderLineMode
    public let backgroundQuads: [TerminalPreparedQuad]
    public let glyphs: [TerminalPreparedGlyph]
    public let decorationQuads: [TerminalPreparedQuad]
    public let underImages: [TerminalPreparedImageDraw]
    public let placeholderImages: [TerminalPreparedImageDraw]
    public let overImages: [TerminalPreparedImageDraw]
    /// Columns where ligatures were intentionally broken by the logical cursor position (Ghostty semantics).
    public let ligatureBreakColumns: Range<Int>?
    public let hasSelection: Bool
    public let hasSearchHighlight: Bool

    public init(
        identity: UInt64,
        layoutRevision: UInt64,
        appearanceRevision: UInt64,
        renderMode: BufferLine.RenderLineMode = .single,
        backgroundQuads: [TerminalPreparedQuad] = [],
        glyphs: [TerminalPreparedGlyph] = [],
        decorationQuads: [TerminalPreparedQuad] = [],
        underImages: [TerminalPreparedImageDraw] = [],
        placeholderImages: [TerminalPreparedImageDraw] = [],
        overImages: [TerminalPreparedImageDraw] = [],
        ligatureBreakColumns: Range<Int>? = nil,
        hasSelection: Bool = false,
        hasSearchHighlight: Bool = false
    ) {
        self.identity = identity
        self.layoutRevision = layoutRevision
        self.appearanceRevision = appearanceRevision
        self.renderMode = renderMode
        self.backgroundQuads = backgroundQuads
        self.glyphs = glyphs
        self.decorationQuads = decorationQuads
        self.underImages = underImages
        self.placeholderImages = placeholderImages
        self.overImages = overImages
        self.ligatureBreakColumns = ligatureBreakColumns
        self.hasSelection = hasSelection
        self.hasSearchHighlight = hasSearchHighlight
    }
}

/// Places an immutable `TerminalPreparedRow` at a concrete viewport position and GPU row offset.
public struct TerminalPlacedRow: Sendable {
    public let content: TerminalPreparedRow
    public let absoluteRow: Int
    public let viewportRow: Int
    /// Bottom-left GPU pixel Y offset (`RowTransform.rowOffset.y`).
    public let rowOriginYPixels: Float

    public init(
        content: TerminalPreparedRow,
        absoluteRow: Int,
        viewportRow: Int,
        rowOriginYPixels: Float
    ) {
        self.content = content
        self.absoluteRow = absoluteRow
        self.viewportRow = viewportRow
        self.rowOriginYPixels = rowOriginYPixels
    }
}

/// Precomputed drawable-space cursor overlay geometry. Blink visibility phase is applied at encode time.
public struct TerminalCursorGeometry: Equatable, Sendable {
    public var col: Int
    public var viewportRow: Int
    public var style: CursorStyle
    public var isFocused: Bool
    /// True iff cursor style blinks AND pane is focused AND `!accessibility.prefersNonBlinkingCursor`.
    public var blinks: Bool
    /// Quads drawn when cursor is visible (solid block/bar/underline when focused, hollow outline when unfocused).
    public var quads: [TerminalPreparedQuad]
    /// Inverted character glyph drawn inside a solid block cursor when visible.
    public var blockGlyphs: [TerminalPreparedGlyph]
    public var cursorRectPoints: TerminalRect

    public init(
        col: Int,
        viewportRow: Int,
        style: CursorStyle,
        isFocused: Bool,
        blinks: Bool,
        quads: [TerminalPreparedQuad],
        blockGlyphs: [TerminalPreparedGlyph] = [],
        cursorRectPoints: TerminalRect
    ) {
        self.col = col
        self.viewportRow = viewportRow
        self.style = style
        self.isFocused = isFocused
        self.blinks = blinks
        self.quads = quads
        self.blockGlyphs = blockGlyphs
        self.cursorRectPoints = cursorRectPoints
    }
}

/// Precomputed drawable-space IME preedit overlay paired with its exact `TerminalPreeditGeometry`.
public struct TerminalPreeditOverlay: Equatable, Sendable {
    public var quads: [TerminalPreparedQuad]
    public var glyphs: [TerminalPreparedGlyph]
    public var geometry: TerminalPreeditGeometry

    public init(
        quads: [TerminalPreparedQuad],
        glyphs: [TerminalPreparedGlyph],
        geometry: TerminalPreeditGeometry
    ) {
        self.quads = quads
        self.glyphs = glyphs
        self.geometry = geometry
    }
}

/// Complete immutable scene handed from `TerminalRowModel` through `TerminalRenderSurface`
/// to `TerminalMetalRenderer`. Contains NO raw `MTLTexture`/`MTLBuffer` handles.
public struct TerminalRenderScene: Sendable {
    // Stamped by the surface from the originating frame, never from a later authorization.
    var renderTicket: TerminalRenderAccessTicket?

    var hasRenderAccess: Bool { renderTicket?.isCurrent ?? true }

    func commitIfAuthorized(_ commit: () -> Void) -> Bool {
        if let renderTicket { return renderTicket.commit(commit) }
        commit()
        return true
    }
    public let revision: UInt64
    public let sessionID: UInt64
    public let bindingGeneration: UInt64
    public let contentRevision: UInt64
    public let layoutRevision: UInt64
    public let appearanceRevision: UInt64
    public let interactionRevision: UInt64
    public let transformRevision: UInt64
    public let layout: TerminalLayoutSnapshot
    public let clearColor: TerminalLinearColor
    public let clearsDefaultBackground: Bool
    public let rows: [TerminalPlacedRow]
    public let imageResources: [ImageResourceKey: TerminalImageResource]
    public let cursor: TerminalCursorGeometry?
    public let preeditOverlay: TerminalPreeditOverlay?
    public let presentedSnapshot: TerminalPresentedSnapshot
    public let updateHint: TerminalFrameUpdateHint
    /// Resolved system accent color in linear light (consumed by IME/hover/chrome without re-shaping).
    public let accentColor: TerminalLinearColor
    /// Whether `TerminalAccessibilityPreferences.reduceMotion` was active for this scene.
    public let prefersReducedMotion: Bool
    /// Optional top-down clip rectangle from `TerminalTransformPresentation.clipRect`.
    public let clipRect: TerminalRect?

    public init(
        revision: UInt64,
        sessionID: UInt64,
        bindingGeneration: UInt64,
        contentRevision: UInt64,
        layoutRevision: UInt64,
        appearanceRevision: UInt64,
        interactionRevision: UInt64,
        transformRevision: UInt64,
        layout: TerminalLayoutSnapshot,
        clearColor: TerminalLinearColor,
        clearsDefaultBackground: Bool,
        rows: [TerminalPlacedRow],
        imageResources: [ImageResourceKey: TerminalImageResource] = [:],
        cursor: TerminalCursorGeometry? = nil,
        preeditOverlay: TerminalPreeditOverlay? = nil,
        presentedSnapshot: TerminalPresentedSnapshot,
        updateHint: TerminalFrameUpdateHint = .initial,
        accentColor: TerminalLinearColor = .white,
        prefersReducedMotion: Bool = false,
        clipRect: TerminalRect? = nil
    ) {
        self.revision = revision
        self.sessionID = sessionID
        self.bindingGeneration = bindingGeneration
        self.contentRevision = contentRevision
        self.layoutRevision = layoutRevision
        self.appearanceRevision = appearanceRevision
        self.interactionRevision = interactionRevision
        self.transformRevision = transformRevision
        self.layout = layout
        self.clearColor = clearColor
        self.clearsDefaultBackground = clearsDefaultBackground
        self.rows = rows
        self.imageResources = imageResources
        self.cursor = cursor
        self.preeditOverlay = preeditOverlay
        self.presentedSnapshot = presentedSnapshot
        self.updateHint = updateHint
        self.accentColor = accentColor
        self.prefersReducedMotion = prefersReducedMotion
        self.clipRect = clipRect
    }
}

/// Observable cache and shaping counters exposed by `TerminalRowModel`.
public struct TerminalRowModelMetrics: Equatable, Sendable {
    public var rowCacheHits: UInt64
    public var rowCacheMisses: UInt64
    public var rowCacheEvictions: UInt64
    public var shapedRows: UInt64
    public var cachedRowCount: Int
    public var maxCacheEntries: Int

    public init(
        rowCacheHits: UInt64 = 0,
        rowCacheMisses: UInt64 = 0,
        rowCacheEvictions: UInt64 = 0,
        shapedRows: UInt64 = 0,
        cachedRowCount: Int = 0,
        maxCacheEntries: Int = 512
    ) {
        self.rowCacheHits = rowCacheHits
        self.rowCacheMisses = rowCacheMisses
        self.rowCacheEvictions = rowCacheEvictions
        self.shapedRows = shapedRows
        self.cachedRowCount = cachedRowCount
        self.maxCacheEntries = maxCacheEntries
    }
}

/// Concrete boundary between `TerminalRenderSurface` (Agent C) and `TerminalRowModel` (Agent B).
/// RowModel has zero knowledge of display links, DEC gating, or GPU backpressure.
public protocol TerminalRowModeling: AnyObject {
    var metrics: TerminalRowModelMetrics { get }

    func buildScene(
        frame: TerminalRenderFrame,
        presentation: TerminalPresentationState,
        sessionID: UInt64,
        bindingGeneration: UInt64,
        sceneRevision: UInt64
    ) -> TerminalRenderScene

    /// Transform-only fast path (e.g. sub-row scroll offset, content insets, or drawable clip change):
    /// performs O(visible rows) coordinate arithmetic with ZERO row re-shaping.
    ///
    /// Implementations MUST update ALL layout-dependent coordinates atomically:
    /// 1. `rows[i].rowOriginYPixels`
    /// 2. `cursor` (`quads`, `blockGlyphs` origins, and `cursorRectPoints`)
    /// 3. `preeditOverlay` (`quads`, `glyphs` origins, and `geometry` rects)
    /// 4. `presentedSnapshot` (`layout`, `visibleLines[i].lineRect`, `insertionPointRect`, `preeditGeometry`)
    func updateTransform(
        for scene: TerminalRenderScene,
        transform: TerminalTransformPresentation,
        sceneRevision: UInt64
    ) -> TerminalRenderScene

    func invalidateAll()
}
