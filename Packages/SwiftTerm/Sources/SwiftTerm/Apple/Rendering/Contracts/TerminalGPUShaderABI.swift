import Foundation
import simd

// MARK: - Shared GPU Shader ABI Layout (Matches `Shaders.metal` byte-for-byte)

/// Matches `struct RowTransform` in `Shaders.metal` (32 bytes, 8-byte aligned).
public struct TerminalGPURowTransform: Equatable, Sendable {
    public var viewport: SIMD2<Float>
    public var rowOffset: SIMD2<Float>
    public var viewportTranslate: SIMD2<Float>
    public var viewportScale: Float
    public var _pad: Float

    public init(
        viewport: SIMD2<Float>,
        rowOffset: SIMD2<Float>,
        viewportTranslate: SIMD2<Float> = .zero,
        viewportScale: Float = 1.0
    ) {
        self.viewport = viewport
        self.rowOffset = rowOffset
        self.viewportTranslate = viewportTranslate
        self.viewportScale = viewportScale
        self._pad = 0
    }

    public static let expectedStride = 32
}

/// Matches `struct GlyphVertex` in `Shaders.metal` (48 bytes).
public struct TerminalGPUGlyphVertex: Equatable, Sendable {
    public var position: SIMD2<Float>
    public var texCoord: SIMD2<Float>
    public var color: SIMD4<Float>
    /// `x`: linear background luminance `[0..1]`;
    /// `y`: `1.0` premultiplied sRGB texture, `0.0` straight sRGB;
    /// `z`: `1.0` bypass stem weight correction (procedural), `0.0` CoreText glyph.
    public var styleParams: SIMD4<Float>

    public init(
        position: SIMD2<Float>,
        texCoord: SIMD2<Float>,
        color: SIMD4<Float>,
        styleParams: SIMD4<Float> = .zero
    ) {
        self.position = position
        self.texCoord = texCoord
        self.color = color
        self.styleParams = styleParams
    }

    public static let expectedStride = 48
}

/// Matches `struct ColorVertex` in `Shaders.metal` (32 bytes).
public struct TerminalGPUColorVertex: Equatable, Sendable {
    public var position: SIMD2<Float>
    public var color: SIMD4<Float>

    public init(position: SIMD2<Float>, color: SIMD4<Float>) {
        self.position = position
        self.color = color
    }

    public static let expectedStride = 32
}

/// Matches `struct TextCell` in `Shaders.metal` (64 bytes).
public struct TerminalGPUTextCell: Equatable, Sendable {
    public var position: SIMD2<Float>
    public var size: SIMD2<Float>
    public var texOrigin: SIMD2<Float>
    public var texSize: SIMD2<Float>
    public var color: SIMD4<Float>
    public var styleParams: SIMD4<Float>

    public init(
        position: SIMD2<Float>,
        size: SIMD2<Float>,
        texOrigin: SIMD2<Float>,
        texSize: SIMD2<Float>,
        color: SIMD4<Float>,
        styleParams: SIMD4<Float> = .zero
    ) {
        self.position = position
        self.size = size
        self.texOrigin = texOrigin
        self.texSize = texSize
        self.color = color
        self.styleParams = styleParams
    }

    public static let expectedStride = 64
}

/// Matches `struct ColorCell` in `Shaders.metal` (32 bytes).
public struct TerminalGPUColorCell: Equatable, Sendable {
    public var position: SIMD2<Float>
    public var size: SIMD2<Float>
    public var color: SIMD4<Float>

    public init(position: SIMD2<Float>, size: SIMD2<Float>, color: SIMD4<Float>) {
        self.position = position
        self.size = size
        self.color = color
    }

    public static let expectedStride = 32
}

/// Clip rectangle in row-local or drawable bottom-left pixel coordinates.
public struct TerminalGPUClipRect: Equatable, Hashable, Sendable {
    public var minX: Float
    public var minY: Float
    public var maxX: Float
    public var maxY: Float

    public init(minX: Float, minY: Float, maxX: Float, maxY: Float) {
        self.minX = minX
        self.minY = minY
        self.maxX = maxX
        self.maxY = maxY
    }
}
