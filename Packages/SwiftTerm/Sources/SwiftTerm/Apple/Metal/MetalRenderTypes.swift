#if os(macOS)
import Foundation
import CoreText
import Metal
import AppKit

struct RowTransform {
    var viewport: SIMD2<Float>
    var rowOffset: SIMD2<Float>
}

struct GlyphKey: Hashable {
    let fontName: String
    let size: CGFloat
    let glyph: CGGlyph
}

struct GlyphEntry {
    let region: AtlasRegion
    let size: CGSize
    let bearing: CGPoint
    let isColor: Bool
    let atlasKind: GlyphAtlasKind
}

enum GlyphAtlasKind {
    case grayscale
    case color
}

struct GlyphVertex {
    var position: SIMD2<Float>
    var texCoord: SIMD2<Float>
    var color: SIMD4<Float>
    var styleParams: SIMD4<Float> = .zero
}

struct ColorVertex {
    var position: SIMD2<Float>
    var color: SIMD4<Float>
}

struct TextCell {
    var position: SIMD2<Float>
    var size: SIMD2<Float>
    var texOrigin: SIMD2<Float>
    var texSize: SIMD2<Float>
    var color: SIMD4<Float>
    var styleParams: SIMD4<Float> = .zero
}

struct ColorCell {
    var position: SIMD2<Float>
    var size: SIMD2<Float>
    var color: SIMD4<Float>
}

struct ImageDraw {
    let texture: MTLTexture
    let vertices: [GlyphVertex]
}

struct ImageDrawBuffer {
    let texture: MTLTexture
    let buffer: MTLBuffer
    let vertexCount: Int
}

struct RowDrawData {
    var backgroundCells: [ColorCell]
    var glyphCellsGray: [TextCell]
    var glyphCellsColor: [TextCell]
    var decorationCells: [ColorCell]
    var underImageDraws: [ImageDraw]
    var placeholderImageDraws: [ImageDraw]
    var overImageDraws: [ImageDraw]
    var otherImageDraws: [ImageDraw]
    var hasKittyPlaceholders: Bool

    static let empty = RowDrawData(
        backgroundCells: [],
        glyphCellsGray: [],
        glyphCellsColor: [],
        decorationCells: [],
        underImageDraws: [],
        placeholderImageDraws: [],
        overImageDraws: [],
        otherImageDraws: [],
        hasKittyPlaceholders: false
    )
}

struct RowDrawBuffers {
    var backgroundBuffer: MTLBuffer?
    var backgroundCount: Int
    var glyphGrayBuffer: MTLBuffer?
    var glyphGrayCount: Int
    var glyphColorBuffer: MTLBuffer?
    var glyphColorCount: Int
    var decorationBuffer: MTLBuffer?
    var decorationCount: Int
    var underImageBuffers: [ImageDrawBuffer]
    var placeholderImageBuffers: [ImageDrawBuffer]
    var overImageBuffers: [ImageDrawBuffer]
    var otherImageBuffers: [ImageDrawBuffer]
}

struct RowVisualState: Equatable {
    let renderVersion: UInt64
    let renderMode: BufferLine.RenderLineMode
    let selectionColumns: Range<Int>?
    let searchSpans: [RowSearchHighlightSpan]
    let ligatureSuppressedColumns: Range<Int>?
    let hoveredLinkColumns: Range<Int>?
    let commandRelevant: Bool
}

struct RowCacheEntry {
    let lineID: UInt64
    let visualState: RowVisualState
    let builtAtRow: Int
    let hasKittyPlaceholders: Bool
    var data: RowDrawData?
    var buffers: RowDrawBuffers?
    var lastUsedFrame: UInt64
}

struct VisibleRowRenderItem {
    let buffers: RowDrawBuffers
    let rowOffsetY: Float
}

struct FrameDrawData {
    var backgroundCells: [ColorCell]
    var glyphCellsGray: [TextCell]
    var glyphCellsColor: [TextCell]
    var decorationCells: [ColorCell]
    var underImageDraws: [ImageDraw]
    var placeholderImageDraws: [ImageDraw]
    var overImageDraws: [ImageDraw]
    var otherImageDraws: [ImageDraw]
}

struct OverlayDrawData {
    var colorVertices: [ColorVertex]
    var glyphVerticesGray: [GlyphVertex]
    var glyphVerticesColor: [GlyphVertex]

    static let empty = OverlayDrawData(colorVertices: [], glyphVerticesGray: [], glyphVerticesColor: [])
}

struct DrawData {
    var rows: [VisibleRowRenderItem]
    var frame: FrameDrawData?
    var cursor: OverlayDrawData
    var markedText: OverlayDrawData

    static let empty = DrawData(rows: [], frame: nil, cursor: .empty, markedText: .empty)
}

struct KittyImageSignature: Hashable {
    let kind: UInt8
    let width: Int
    let height: Int
    let byteCount: Int
    let headHash: UInt32
}

struct ClipRect {
    let minX: Float
    let minY: Float
    let maxX: Float
    let maxY: Float
}

struct CustomGlyphKey: Hashable {
    let codePoint: UInt32
    let cellWidthPx: Int
    let cellHeightPx: Int
    let baseThicknessPx: Int
    let scale: Int
    let antiAlias: Bool
}

struct CustomGlyphEntry {
    let region: AtlasRegion
    let size: CGSize
}

struct CustomGlyphBitmap {
    let width: Int
    let height: Int
    let pixels: [UInt8]
}

struct KittyCacheStamp: Hashable {
    let imagesCount: Int
    let placementsCount: Int
    let nextImageId: UInt32
    let nextPlacementId: UInt32
}

/// Global row-cache validity signature. Deliberately excludes `yDisp`, `linesTop`, and
/// `subRowPixelOffset` so scrolling reuses cached row-local GPU buffers with zero rebuilds.
struct RendererCacheSignature: Hashable {
    let scale: Double
    let cellWidth: Double
    let cellHeight: Double
    let viewWidth: Double
    let cols: Int
    let fontName: String
    let fontSize: Double
    let isAltBuffer: Bool
    let clearsDefaultBg: Bool
    let bgColorSIMD: SIMD4<Float>
    let fgColorSIMD: SIMD4<Float>
    let paletteVersion: UInt64
    let customBlockGlyphs: Bool
    let antiAliasCustomBlockGlyphs: Bool
    let fontLigaturesEnabled: Bool
    let linkHighlightMode: LinkHighlightMode
    let kittyStamp: KittyCacheStamp
}

struct MetalShaperGlyphRun {
    let font: CTFont
    let glyphs: [CGGlyph]
    let positions: [CGPoint]
    let stringRangeLocation: Int
    let stringRangeLength: Int
    let stringIndices: [Int]
}

struct MetalShaperRun {
    let glyphRuns: [MetalShaperGlyphRun]
    let glyphCount: Int
    let utf16Length: Int
}

struct MetalShapedRun {
    let attributes: [NSAttributedString.Key: Any]
    let utf16Offset: Int
    let shaperRun: MetalShaperRun
}

struct MetalShapedSegment {
    let segment: ViewLineSegment
    let runs: [MetalShapedRun]
}
#endif
