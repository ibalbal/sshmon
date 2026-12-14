import Foundation
#if canImport(CoreText) && canImport(CoreGraphics)
import CoreGraphics
import CoreText

/// Cross-platform CoreText shaped run output (zero AppKit/UIKit/Metal dependencies).
struct TerminalShapedGlyphRun: Sendable {
    let fontPostScriptName: String
    let fontPointSize: Double
    let isColorHint: Bool
    let glyphs: [UInt16]
    let positionsX: [Double]
    let positionsY: [Double]
    let stringIndices: [Int]
}

struct TerminalShapedString: Sendable {
    let runs: [TerminalShapedGlyphRun]
    let typographicWidthPoints: Double
}

/// Cross-platform `CFAttributedString` CoreText shaper with O(1) bounded ring cache.
///
/// Shared by `TerminalRowShaper`, `TerminalOverlayBuilder`, and `TerminalIMEGeometryBuilder`
/// so macOS and iOS follow identical shaping and ligature rules without `NSAttributedString.Key`.
final class TerminalCoreTextShaper {
    private struct CacheKey: Hashable {
        let fontPostScriptName: String
        let fontPointSizeMilli: Int
        let ligaturesEnabled: Bool
        let text: String
    }

    private let maxEntries: Int
    private var cache: [CacheKey: TerminalShapedString] = [:]
    private var ring: [CacheKey?]
    private var ringHead = 0
    /// Number of actual CoreText `CTLineCreateWithAttributedString` shaping invocations (S7 verification).
    private(set) var coreTextCreateCount: UInt64 = 0

    init(maxEntries: Int = 2048) {
        self.maxEntries = max(64, maxEntries)
        self.ring = Array(repeating: nil, count: self.maxEntries)
    }

    func reset() {
        cache.removeAll(keepingCapacity: true)
        ring = Array(repeating: nil, count: maxEntries)
        ringHead = 0
    }

    func shape(
        text: String,
        font: CTFont,
        ligaturesEnabled: Bool,
        fontCache: TerminalFontCache
    ) -> TerminalShapedString? {
        guard !text.isEmpty else { return nil }
        let fontInfo = fontCache.identity(for: font)
        let key = CacheKey(
            fontPostScriptName: fontInfo.postScriptName,
            fontPointSizeMilli: Int((fontInfo.pointSize * 1000.0).rounded()),
            ligaturesEnabled: ligaturesEnabled,
            text: text
        )
        if let cached = cache[key] {
            return cached
        }

        let ligatureNum: CFNumber = (ligaturesEnabled ? 1 : 0) as CFNumber
        let attributes: [CFString: Any] = [
            kCTFontAttributeName: font,
            kCTLigatureAttributeName: ligatureNum
        ]
        guard let attrString = CFAttributedStringCreate(
            kCFAllocatorDefault,
            text as CFString,
            attributes as CFDictionary
        ) else {
            return nil
        }

        coreTextCreateCount &+= 1
        let ctLine = CTLineCreateWithAttributedString(attrString)
        let typographicWidth = Double(CTLineGetTypographicBounds(ctLine, nil, nil, nil))
        let runsArray = CTLineGetGlyphRuns(ctLine)
        let runCount = CFArrayGetCount(runsArray)
        guard runCount > 0 else { return nil }

        var shapedRuns: [TerminalShapedGlyphRun] = []
        shapedRuns.reserveCapacity(runCount)
        let fontAttrKey = Unmanaged.passUnretained(kCTFontAttributeName).toOpaque()

        for r in 0..<runCount {
            let run = unsafeBitCast(CFArrayGetValueAtIndex(runsArray, r), to: CTRun.self)
            let count = CTRunGetGlyphCount(run)
            guard count > 0 else { continue }

            let runAttrs = CTRunGetAttributes(run)
            let runFont: CTFont
            if let rawFont = CFDictionaryGetValue(runAttrs, fontAttrKey) {
                runFont = unsafeBitCast(rawFont, to: CTFont.self)
            } else {
                runFont = font
            }
            let runFontInfo = fontCache.identity(for: runFont)

            let glyphs = [CGGlyph](unsafeUninitializedCapacity: count) { ptr, outCount in
                CTRunGetGlyphs(run, CFRange(location: 0, length: count), ptr.baseAddress!)
                outCount = count
            }
            var positions = [CGPoint](repeating: .zero, count: count)
            CTRunGetPositions(run, CFRange(location: 0, length: count), &positions)
            var cfIndices = [CFIndex](repeating: 0, count: count)
            CTRunGetStringIndices(run, CFRange(location: 0, length: count), &cfIndices)

            shapedRuns.append(
                TerminalShapedGlyphRun(
                    fontPostScriptName: runFontInfo.postScriptName,
                    fontPointSize: runFontInfo.pointSize,
                    isColorHint: runFontInfo.isColorHint,
                    glyphs: glyphs,
                    positionsX: positions.map { Double($0.x) },
                    positionsY: positions.map { Double($0.y) },
                    stringIndices: cfIndices.map { max(0, Int($0)) }
                )
            )
        }

        let result = TerminalShapedString(
            runs: shapedRuns,
            typographicWidthPoints: max(0.0, typographicWidth)
        )
        if cache[key] == nil {
            if let evicted = ring[ringHead] {
                cache.removeValue(forKey: evicted)
            }
            ring[ringHead] = key
            ringHead = (ringHead + 1) % maxEntries
        }
        cache[key] = result
        return result
    }
}
#endif
