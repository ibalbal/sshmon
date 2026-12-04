#if os(macOS)
import Foundation
import CoreText
import Metal
import AppKit

final class MetalBufferPool {
    private let device: MTLDevice
    private let alignment = 256
    private let maxBuffersPerSize = 6
    private let lock = NSLock()
    private var available: [Int: [MTLBuffer]] = [:]
    private var frameBuffers: [MTLBuffer] = []

    init(device: MTLDevice) {
        self.device = device
    }

    func beginFrame() {
        frameBuffers.removeAll(keepingCapacity: true)
    }

    func makeBuffer<T>(_ vertices: [T]) -> MTLBuffer? {
        let byteCount = vertices.count * MemoryLayout<T>.stride
        guard byteCount > 0 else {
            return nil
        }
        let length = ((byteCount + alignment - 1) / alignment) * alignment
        guard let buffer = dequeue(length: length) else {
            return nil
        }
        _ = vertices.withUnsafeBytes { raw in
            memcpy(buffer.contents(), raw.baseAddress!, byteCount)
        }
        frameBuffers.append(buffer)
        return buffer
    }

    func commit(commandBuffer: MTLCommandBuffer) {
        let buffers = frameBuffers
        frameBuffers.removeAll(keepingCapacity: true)
        guard !buffers.isEmpty else {
            return
        }
        commandBuffer.addCompletedHandler { [weak self] _ in
            self?.recycle(buffers)
        }
    }

    private func dequeue(length: Int) -> MTLBuffer? {
        lock.lock()
        if var bucket = available[length], let buffer = bucket.popLast() {
            available[length] = bucket
            lock.unlock()
            return buffer
        }
        lock.unlock()
        return device.makeBuffer(length: length, options: .storageModeShared)
    }

    private func recycle(_ buffers: [MTLBuffer]) {
        lock.lock()
        defer { lock.unlock() }
        for buffer in buffers {
            let length = buffer.length
            var bucket = available[length, default: []]
            if bucket.count < maxBuffersPerSize {
                bucket.append(buffer)
                available[length] = bucket
            }
        }
    }
}

/// Caches `CTFont` metadata & scaled copies keyed by `ObjectIdentifier` to eliminate
/// per-glyph `CTFontCopyPostScriptName` CFString->String allocations.
/// Each entry retains its `sourceFont` so freed `CTFont` pointers can never ABA-collide.
final class MetalFontMetricsCache {
    static let maxEntries = 256

    private struct FontIdentity {
        let sourceFont: CTFont
        let postScriptName: String
        let size: CGFloat
    }

    private struct ScaledEntry {
        let sourceFont: CTFont
        let scaledFont: CTFont
    }

    private struct ScaledKey: Hashable {
        let fontID: ObjectIdentifier
        let scaleMilli: Int
    }

    private var identityCache: [ObjectIdentifier: FontIdentity] = [:]
    private var scaledFontCache: [ScaledKey: ScaledEntry] = [:]

    var identityEntryCount: Int { identityCache.count }
    var scaledEntryCount: Int { scaledFontCache.count }

    func retainedSourceFont(for font: CTFont) -> CTFont? {
        identityCache[ObjectIdentifier(font)]?.sourceFont
    }

    func identity(for font: CTFont) -> (name: String, size: CGFloat) {
        let id = ObjectIdentifier(font)
        if let cached = identityCache[id], cached.sourceFont === font {
            return (cached.postScriptName, cached.size)
        }
        if identityCache.count >= Self.maxEntries {
            identityCache.removeAll(keepingCapacity: true)
            scaledFontCache.removeAll(keepingCapacity: true)
        }
        let info = FontIdentity(
            sourceFont: font,
            postScriptName: CTFontCopyPostScriptName(font) as String,
            size: CTFontGetSize(font)
        )
        identityCache[id] = info
        return (info.postScriptName, info.size)
    }

    func scaledFont(for font: CTFont, scale: CGFloat) -> CTFont {
        let key = ScaledKey(fontID: ObjectIdentifier(font), scaleMilli: Int((scale * 1000).rounded()))
        if let cached = scaledFontCache[key], cached.sourceFont === font {
            return cached.scaledFont
        }
        if scaledFontCache.count >= Self.maxEntries {
            scaledFontCache.removeAll(keepingCapacity: true)
        }
        let scaled = CTFontCreateCopyWithAttributes(font, CTFontGetSize(font) * scale, nil, nil)
        scaledFontCache[key] = ScaledEntry(sourceFont: font, scaledFont: scaled)
        return scaled
    }

    func reset() {
        identityCache.removeAll(keepingCapacity: true)
        scaledFontCache.removeAll(keepingCapacity: true)
    }
}

/// CoreText shaper cache with O(1) circular ring eviction and exact UTF-16 string-index mapping.
final class MetalShaperCache {
    private struct ShaperKey: Hashable {
        let fontName: String
        let fontSize: CGFloat
        let ligaturesEnabled: Bool
        let text: String
    }

    private let maxEntries: Int
    private var cache: [ShaperKey: MetalShaperRun] = [:]
    private var ring: [ShaperKey?]
    private var ringHead = 0

    init(maxEntries: Int = 2048) {
        self.maxEntries = max(64, maxEntries)
        self.ring = Array(repeating: nil, count: max(64, maxEntries))
    }

    func shape(
        text: String,
        font: CTFont,
        ligaturesEnabled: Bool = false,
        fontCache: MetalFontMetricsCache
    ) -> MetalShaperRun? {
        guard !text.isEmpty else {
            return nil
        }
        let info = fontCache.identity(for: font)
        let key = ShaperKey(fontName: info.name, fontSize: info.size, ligaturesEnabled: ligaturesEnabled, text: text)
        if let cached = cache[key] {
            return cached
        }

        let attributedString = NSAttributedString(
            string: text,
            attributes: [
                .font: font,
                .ligature: ligaturesEnabled ? 1 : 0
            ]
        )
        let line = CTLineCreateWithAttributedString(attributedString)
        guard let runs = CTLineGetGlyphRuns(line) as? [CTRun], !runs.isEmpty else {
            return nil
        }

        var glyphRuns: [MetalShaperGlyphRun] = []
        glyphRuns.reserveCapacity(runs.count)
        var totalGlyphs = 0

        for run in runs {
            let count = CTRunGetGlyphCount(run)
            guard count > 0 else { continue }
            let attributes = CTRunGetAttributes(run) as? [NSAttributedString.Key: Any] ?? [:]
            let runFont: CTFont = (attributes[.font] as? TTFont).map { $0 as CTFont } ?? font
            let glyphs = [CGGlyph](unsafeUninitializedCapacity: count) { bufferPointer, countOut in
                CTRunGetGlyphs(run, CFRange(), bufferPointer.baseAddress!)
                countOut = count
            }
            var runPositions = [CGPoint](repeating: .zero, count: count)
            CTRunGetPositions(run, CFRange(), &runPositions)
            let strRange = CTRunGetStringRange(run)
            var cfIndices = [CFIndex](repeating: 0, count: count)
            CTRunGetStringIndices(run, CFRange(), &cfIndices)
            let strIndices = cfIndices.map { max(0, Int($0)) }

            glyphRuns.append(MetalShaperGlyphRun(
                font: runFont,
                glyphs: glyphs,
                positions: runPositions,
                stringRangeLocation: max(0, Int(strRange.location)),
                stringRangeLength: max(0, Int(strRange.length)),
                stringIndices: strIndices
            ))
            totalGlyphs += count
        }

        let result = MetalShaperRun(
            glyphRuns: glyphRuns,
            glyphCount: totalGlyphs,
            utf16Length: text.utf16.count
        )
        insert(key: key, run: result)
        return result
    }

    private func insert(key: ShaperKey, run: MetalShaperRun) {
        if cache[key] == nil {
            if let evicted = ring[ringHead] {
                cache.removeValue(forKey: evicted)
            }
            ring[ringHead] = key
            ringHead = (ringHead + 1) % maxEntries
        }
        cache[key] = run
    }
}

enum MetalGeometry {
    static func colorToSIMD(_ color: TTColor) -> SIMD4<Float> {
        MetalColorSpace.linearSIMD(from: color)
    }

    static func quadVertices(x0: CGFloat, y0: CGFloat, x1: CGFloat, y1: CGFloat, color: SIMD4<Float>) -> [ColorVertex] {
        let p0 = SIMD2<Float>(Float(x0), Float(y0))
        let p1 = SIMD2<Float>(Float(x1), Float(y0))
        let p2 = SIMD2<Float>(Float(x0), Float(y1))
        let p3 = SIMD2<Float>(Float(x1), Float(y1))
        return [
            ColorVertex(position: p0, color: color),
            ColorVertex(position: p1, color: color),
            ColorVertex(position: p2, color: color),
            ColorVertex(position: p1, color: color),
            ColorVertex(position: p3, color: color),
            ColorVertex(position: p2, color: color),
        ]
    }

    static func glyphQuadVertices(
        x0: Float, y0: Float, x1: Float, y1: Float,
        u0: Float, v0: Float, u1: Float, v1: Float,
        color: SIMD4<Float>,
        styleParams: SIMD4<Float> = .zero
    ) -> [GlyphVertex] {
        let p0 = SIMD2<Float>(x0, y0)
        let p1 = SIMD2<Float>(x1, y0)
        let p2 = SIMD2<Float>(x0, y1)
        let p3 = SIMD2<Float>(x1, y1)
        let t0 = SIMD2<Float>(u0, v0)
        let t1 = SIMD2<Float>(u1, v0)
        let t2 = SIMD2<Float>(u0, v1)
        let t3 = SIMD2<Float>(u1, v1)
        return [
            GlyphVertex(position: p0, texCoord: t0, color: color, styleParams: styleParams),
            GlyphVertex(position: p1, texCoord: t1, color: color, styleParams: styleParams),
            GlyphVertex(position: p2, texCoord: t2, color: color, styleParams: styleParams),
            GlyphVertex(position: p1, texCoord: t1, color: color, styleParams: styleParams),
            GlyphVertex(position: p3, texCoord: t3, color: color, styleParams: styleParams),
            GlyphVertex(position: p2, texCoord: t2, color: color, styleParams: styleParams),
        ]
    }

    static func makeColorCell(x0: Float, y0: Float, x1: Float, y1: Float, color: SIMD4<Float>) -> ColorCell {
        ColorCell(position: SIMD2<Float>(x0, y0), size: SIMD2<Float>(x1 - x0, y1 - y0), color: color)
    }

    static func makeTextCell(
        x0: Float, y0: Float, x1: Float, y1: Float,
        u0: Float, v0: Float, u1: Float, v1: Float,
        color: SIMD4<Float>,
        styleParams: SIMD4<Float> = .zero
    ) -> TextCell {
        TextCell(
            position: SIMD2<Float>(x0, y0),
            size: SIMD2<Float>(x1 - x0, y1 - y0),
            texOrigin: SIMD2<Float>(u0, v0),
            texSize: SIMD2<Float>(u1 - u0, v1 - v0),
            color: color,
            styleParams: styleParams
        )
    }

    /// Aspect-fits oversized isolated PUA/NerdFont/emoji glyphs into `columnWidth * cellWidth * scale`
    /// while quantizing normal 1:1 glyphs to exact integer device pixels so stems never blur.
    static func placementRectForGlyph(
        baseOriginPx: CGPoint,
        bearingPx: CGPoint,
        glyphSizePx: CGSize,
        cellOriginPxX: CGFloat,
        maxBoxSizePx: CGSize?,
        allowSubpixel: Bool = false
    ) -> CGRect {
        if let maxBoxSizePx,
           maxBoxSizePx.width > 0, maxBoxSizePx.height > 0,
           glyphSizePx.width > 0, glyphSizePx.height > 0,
           (glyphSizePx.width > maxBoxSizePx.width * 1.02 || glyphSizePx.height > maxBoxSizePx.height * 1.02) {
            let fit = min(maxBoxSizePx.width / glyphSizePx.width, maxBoxSizePx.height / glyphSizePx.height)
            let fittedW = glyphSizePx.width * fit
            let fittedH = glyphSizePx.height * fit
            let centeredX = cellOriginPxX + (maxBoxSizePx.width - fittedW) * 0.5
            let rawY = baseOriginPx.y + bearingPx.y * fit
            let clampedY = min(max(0, rawY), max(0, maxBoxSizePx.height - fittedH))
            return CGRect(x: centeredX, y: clampedY, width: fittedW, height: fittedH)
        }
        let snappedX = MetalColorSpace.quantizePixelOrigin(baseOriginPx.x, allowSubpixel: allowSubpixel) + bearingPx.x
        let snappedY = MetalColorSpace.quantizePixelOrigin(baseOriginPx.y, allowSubpixel: allowSubpixel) + bearingPx.y
        return CGRect(x: snappedX, y: snappedY, width: glyphSizePx.width, height: glyphSizePx.height)
    }

    static func transformRect(
        x0: CGFloat, y0: CGFloat, x1: CGFloat, y1: CGFloat,
        renderMode: BufferLine.RenderLineMode,
        pivotY: CGFloat
    ) -> (Float, Float, Float, Float) {
        func transformPoint(_ point: CGPoint) -> CGPoint {
            switch renderMode {
            case .single:
                return point
            case .doubleWidth:
                return CGPoint(x: point.x * 2, y: point.y)
            case .doubledDown, .doubledTop:
                return CGPoint(x: point.x * 2, y: pivotY + (point.y - pivotY) * 2)
            }
        }
        let p0 = transformPoint(CGPoint(x: x0, y: y0))
        let p1 = transformPoint(CGPoint(x: x1, y: y1))
        return (Float(min(p0.x, p1.x)), Float(min(p0.y, p1.y)), Float(max(p0.x, p1.x)), Float(max(p0.y, p1.y)))
    }

    static func clipRect(_ x0: Float, _ y0: Float, _ x1: Float, _ y1: Float, _ clip: ClipRect?) -> (Float, Float, Float, Float)? {
        guard let clip else { return (x0, y0, x1, y1) }
        let minX = max(x0, clip.minX)
        let minY = max(y0, clip.minY)
        let maxX = min(x1, clip.maxX)
        let maxY = min(y1, clip.maxY)
        guard minX < maxX, minY < maxY else { return nil }
        return (minX, minY, maxX, maxY)
    }

    static func clipRect(
        _ x0: Float, _ y0: Float, _ x1: Float, _ y1: Float,
        _ u0: Float, _ v0: Float, _ u1: Float, _ v1: Float,
        _ clip: ClipRect?
    ) -> (x0: Float, y0: Float, x1: Float, y1: Float, u0: Float, v0: Float, u1: Float, v1: Float)? {
        guard let clip else {
            return (x0, y0, x1, y1, u0, v0, u1, v1)
        }
        let width = x1 - x0
        let height = y1 - y0
        guard width > 0, height > 0 else { return nil }
        let minX = max(x0, clip.minX)
        let minY = max(y0, clip.minY)
        let maxX = min(x1, clip.maxX)
        let maxY = min(y1, clip.maxY)
        guard minX < maxX, minY < maxY else { return nil }
        let du = u1 - u0
        let dv = v1 - v0
        return (
            minX, minY, maxX, maxY,
            u0 + (minX - x0) / width * du,
            v0 + (minY - y0) / height * dv,
            u0 + (maxX - x0) / width * du,
            v0 + (maxY - y0) / height * dv
        )
    }

    static func alignToPixel(_ value: CGFloat, scale: CGFloat, rule: FloatingPointRoundingRule) -> CGFloat {
        guard scale > 0 else { return value }
        return (value * scale).rounded(rule) / scale
    }

    static func pixelAlignedRect(_ rect: CGRect, scale: CGFloat) -> CGRect {
        let minX = alignToPixel(rect.minX, scale: scale, rule: .down)
        let maxX = alignToPixel(rect.maxX, scale: scale, rule: .up)
        let minY = alignToPixel(rect.minY, scale: scale, rule: .down)
        let maxY = alignToPixel(rect.maxY, scale: scale, rule: .up)
        return CGRect(x: minX, y: minY, width: max(0, maxX - minX), height: max(0, maxY - minY))
    }

    static func resolveUnderlineStyle(_ attributes: [NSAttributedString.Key: Any]) -> UnderlineStyle {
        if let raw = attributes[SwiftTermUnderlineStyleKey] as? Int,
           let style = UnderlineStyle(rawValue: UInt8(raw)) {
            return style
        }
        let rawStyle = attributes[.underlineStyle] as? NSUnderlineStyle.RawValue ?? 0
        let underlineStyle = NSUnderlineStyle(rawValue: rawStyle)
        if underlineStyle.contains(.double) { return .double }
        if underlineStyle.contains(.patternDot) { return .dotted }
        if underlineStyle.contains(.patternDash) || underlineStyle.contains(.patternDashDot) || underlineStyle.contains(.patternDashDotDot) {
            return .dashed
        }
        return underlineStyle.isEmpty ? .none : .single
    }

    static func appendUnderlineSegments(
        x0: CGFloat,
        x1: CGFloat,
        yCenter: CGFloat,
        thickness: CGFloat,
        color: SIMD4<Float>,
        style: UnderlineStyle,
        patternScale: CGFloat,
        renderMode: BufferLine.RenderLineMode,
        clipRect: ClipRect?,
        pivotY: CGFloat,
        output: inout [ColorCell]
    ) {
        let half = thickness / 2
        let dashLength = max(thickness * 2, patternScale * 2)
        let dotLength = max(thickness, patternScale)

        func emitSegment(start: CGFloat, end: CGFloat, centerY: CGFloat) {
            let rects = transformRect(x0: start, y0: centerY - half, x1: end, y1: centerY + half, renderMode: renderMode, pivotY: pivotY)
            if let clipped = Self.clipRect(rects.0, rects.1, rects.2, rects.3, clipRect) {
                output.append(makeColorCell(x0: clipped.0, y0: clipped.1, x1: clipped.2, y1: clipped.3, color: color))
            }
        }

        switch style {
        case .curly:
            let amplitude = max(thickness, patternScale)
            let wavelength = max(thickness * 4, patternScale * 4)
            let step = max(thickness, patternScale)
            var x = x0
            while x < x1 {
                let phase = Double((x - x0) / wavelength * (CGFloat.pi * 2))
                let y = yCenter + amplitude * CGFloat(sin(phase))
                let end = min(x + step, x1)
                emitSegment(start: x, end: end, centerY: y)
                x = end
            }
        case .dotted, .dashed:
            let segmentLength = style == .dotted ? dotLength : dashLength
            let gapLength = style == .dotted ? (dotLength * 2) : dashLength
            var start = x0
            while start < x1 {
                let end = min(start + segmentLength, x1)
                emitSegment(start: start, end: end, centerY: yCenter)
                start += segmentLength + gapLength
            }
        case .none:
            break
        case .double, .single:
            emitSegment(start: x0, end: x1, centerY: yCenter)
        }
    }
}
#endif
