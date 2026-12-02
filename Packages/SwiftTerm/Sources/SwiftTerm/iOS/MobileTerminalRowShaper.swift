#if os(iOS) || os(visionOS)
import UIKit
import CoreText
import CoreGraphics

/// CoreText `CTLine` shaped row-cached renderer keyed by `BufferLine.cacheIdentity` + `renderVersion`.
///
/// Design invariants:
/// 1. Explicit font cascade (`SF Mono` -> `PingFang SC` -> Nerd Font / Symbols -> `Apple Color Emoji`)
///    so Chinese/CJK glyphs never fall back to inconsistent regional Han fonts and PUA icons resolve cleanly.
/// 2. Cell geometry (`cellWidth`, `cellHeight`, `baselineOffset`) snapped to exact device pixels (`1.0 / scale`).
/// 3. Row layout is shaped once per `BufferLine` mutation (`cacheIdentity` + `renderVersion`) via `CTLine` and
///    locked onto integer terminal columns, then replayed at 120Hz via zero-allocation `CTFontDrawGlyphs`.
public final class MobileTerminalRowShaper {
    struct BackgroundSpan {
        let startCol: Int
        let spanCols: Int
        let color: CGColor
    }

    struct DecorationSpan {
        let startCol: Int
        let spanCols: Int
        let color: CGColor
        let underline: Bool
        let strikethrough: Bool
    }

    struct ProceduralCell {
        let col: Int
        let spanCols: Int
        let scalar: UInt32
        let color: UIColor
    }

    struct ShapedGlyphBatch {
        let font: CTFont
        let fgColor: CGColor
        let glyphs: [CGGlyph]
        let positions: [CGPoint] // In baseline-origin Quartz coords (+Y up)
    }

    struct ColorEmojiCell {
        let ctLine: CTLine
        let xOffset: CGFloat
    }

    struct CachedRowLayout {
        let cacheIdentity: UInt64
        let renderVersion: UInt64
        let cols: Int
        let paletteEpoch: UInt64
        let geometryEpoch: UInt64
        var lastUsedTick: UInt64
        let backgroundSpans: [BackgroundSpan]
        let glyphBatches: [ShapedGlyphBatch]
        let colorEmojiCells: [ColorEmojiCell]
        let proceduralCells: [ProceduralCell]
        let decorations: [DecorationSpan]
    }

    public private(set) var cellWidth: CGFloat = 8.0
    public private(set) var cellHeight: CGFloat = 17.0
    public private(set) var baselineOffset: CGFloat = 13.0
    public private(set) var backingScale: CGFloat = 3.0

    public private(set) var cacheHits: UInt64 = 0
    public private(set) var cacheMisses: UInt64 = 0

    private var regularCTFont: CTFont
    private var boldCTFont: CTFont
    private var italicCTFont: CTFont
    private var boldItalicCTFont: CTFont

    private var geometryEpoch: UInt64 = 1
    private var accessTick: UInt64 = 0
    private var rowCache: [UInt64: CachedRowLayout] = [:]
    private let maxCachedRows: Int = 640

    init(fontSize: CGFloat, scale: CGFloat) {
        let base = UIFont.monospacedSystemFont(ofSize: fontSize, weight: .regular) as CTFont
        self.regularCTFont = base
        self.boldCTFont = base
        self.italicCTFont = base
        self.boldItalicCTFont = base
        self.backingScale = max(1.0, scale)
        configureFonts(fontSize: fontSize, scale: scale)
    }

    public func resetStats() {
        cacheHits = 0
        cacheMisses = 0
    }

    public func invalidateAll() {
        rowCache.removeAll(keepingCapacity: true)
        geometryEpoch &+= 1
    }

    public var cachedRowCount: Int {
        rowCache.count
    }

    func configureFonts(fontSize: CGFloat, scale: CGFloat) {
        let s = max(1.0, scale)
        backingScale = s

        let regUI = UIFont.monospacedSystemFont(ofSize: fontSize, weight: .regular)
        let boldUI = UIFont.monospacedSystemFont(ofSize: fontSize, weight: .bold)
        let italicUI: UIFont = {
            if let desc = regUI.fontDescriptor.withSymbolicTraits(.traitItalic) {
                return UIFont(descriptor: desc, size: fontSize)
            }
            return UIFont.italicSystemFont(ofSize: fontSize)
        }()
        let boldItalicUI: UIFont = {
            if let desc = boldUI.fontDescriptor.withSymbolicTraits([.traitBold, .traitItalic]) {
                return UIFont(descriptor: desc, size: fontSize)
            }
            return boldUI
        }()

        regularCTFont = Self.makeCascadedCTFont(base: regUI, size: fontSize, isBold: false)
        boldCTFont = Self.makeCascadedCTFont(base: boldUI, size: fontSize, isBold: true)
        italicCTFont = Self.makeCascadedCTFont(base: italicUI, size: fontSize, isBold: false)
        boldItalicCTFont = Self.makeCascadedCTFont(base: boldItalicUI, size: fontSize, isBold: true)

        // Measure canonical ASCII advance from CoreText and snap cellWidth / cellHeight to exact device pixels
        var sampleChar: UniChar = 0x57 // 'W'
        var sampleGlyph: CGGlyph = 0
        var advance = CGSize.zero
        let rawWidth: CGFloat
        if CTFontGetGlyphsForCharacters(regularCTFont, &sampleChar, &sampleGlyph, 1) {
            _ = CTFontGetAdvancesForGlyphs(regularCTFont, .horizontal, &sampleGlyph, &advance, 1)
            rawWidth = advance.width
        } else {
            rawWidth = ("W" as NSString).size(withAttributes: [.font: regUI]).width
        }

        let snappedW = max(5.0, round(rawWidth * s) / s)
        let asc = CTFontGetAscent(regularCTFont)
        let desc = CTFontGetDescent(regularCTFont)
        let lead = max(0, CTFontGetLeading(regularCTFont))
        let verticalPad: CGFloat = 2.0
        let rawH = asc + desc + lead + verticalPad
        let snappedH = max(10.0, ceil(rawH * s) / s)
        let snappedBaseline = round((asc + verticalPad * 0.5) * s) / s

        cellWidth = snappedW
        cellHeight = snappedH
        baselineOffset = min(snappedH - 1.0 / s, max(1.0, snappedBaseline))
        invalidateAll()
    }

    /// Attaches an explicit CJK (`PingFang SC`) + Nerd Font + Symbols + Color Emoji cascade list
    /// so every terminal row renders with deterministic CJK metrics and icon coverage on iOS/iPadOS.
    private static func makeCascadedCTFont(base: UIFont, size: CGFloat, isBold: Bool) -> CTFont {
        let cjkName = isBold ? "PingFangSC-Semibold" : "PingFangSC-Regular"
        let candidateNames = [
            "SymbolsNerdFontMono-Regular",
            "JetBrainsMonoNFM-Regular",
            "MesloLGS-NF-Regular",
            cjkName,
            "HiraginoSans-W3",
            "AppleSymbols",
            "Menlo-Regular",
            "AppleColorEmoji",
        ]
        var cascadeDescs: [CTFontDescriptor] = []
        cascadeDescs.reserveCapacity(candidateNames.count)
        for name in candidateNames {
            let desc = CTFontDescriptorCreateWithNameAndSize(name as CFString, size)
            cascadeDescs.append(desc)
        }
        let attrs: [CFString: Any] = [
            kCTFontCascadeListAttribute: cascadeDescs
        ]
        let cascadedDesc = CTFontDescriptorCreateCopyWithAttributes(base.fontDescriptor as CTFontDescriptor, attrs as CFDictionary)
        return CTFontCreateWithFontDescriptor(cascadedDesc, size, nil)
    }

    func pickCTFont(for style: CharacterStyle) -> CTFont {
        let isBold = style.contains(.bold)
        let isItalic = style.contains(.italic)
        if isBold && isItalic { return boldItalicCTFont }
        if isBold { return boldCTFont }
        if isItalic { return italicCTFont }
        return regularCTFont
    }

    // MARK: - Row Lookup & Shaping

    func resolveRow(
        line: BufferLine,
        cols: Int,
        terminal: Terminal,
        palette: MobileTerminalColorPalette
    ) -> CachedRowLayout {
        accessTick &+= 1
        let identity = line.cacheIdentity
        let version = line.renderVersion
        if var hit = rowCache[identity],
           hit.renderVersion == version,
           hit.cols == cols,
           hit.paletteEpoch == palette.epoch,
           hit.geometryEpoch == geometryEpoch {
            hit.lastUsedTick = accessTick
            rowCache[identity] = hit
            cacheHits &+= 1
            return hit
        }

        cacheMisses &+= 1
        let shaped = buildRowLayout(
            line: line,
            cols: cols,
            terminal: terminal,
            palette: palette,
            tick: accessTick
        )
        evictIfNeeded()
        rowCache[identity] = shaped
        return shaped
    }

    private func evictIfNeeded() {
        guard rowCache.count >= maxCachedRows else { return }
        // Evict the oldest 25% of entries in O(N) without sorting overhead
        let sortedByAge = rowCache.sorted { $0.value.lastUsedTick < $1.value.lastUsedTick }
        let removeCount = max(64, maxCachedRows / 4)
        for i in 0..<min(removeCount, sortedByAge.count) {
            rowCache.removeValue(forKey: sortedByAge[i].key)
        }
    }

    private struct RunKey: Equatable {
        let styleBits: CharacterStyle
        let fg: Attribute.Color
        let bg: Attribute.Color
    }

    private func buildRowLayout(
        line: BufferLine,
        cols: Int,
        terminal: Terminal,
        palette: MobileTerminalColorPalette,
        tick: UInt64
    ) -> CachedRowLayout {
        var bgSpans: [BackgroundSpan] = []
        var decorations: [DecorationSpan] = []
        var proceduralCells: [ProceduralCell] = []
        var glyphBatches: [ShapedGlyphBatch] = []
        var emojiCells: [ColorEmojiCell] = []

        // Coalesced text run accumulator
        var activeRunKey: RunKey?
        var activeRunFont: CTFont = regularCTFont
        var activeRunFG: UIColor = palette.defaultForeground
        var activeRunUTF16: [UniChar] = []
        var activeUTF16ToCol: [Int] = []
        var activeUTF16ToSpan: [Int] = []

        func flushTextRun() {
            guard !activeRunUTF16.isEmpty else { return }
            defer {
                activeRunKey = nil
                activeRunUTF16.removeAll(keepingCapacity: true)
                activeUTF16ToCol.removeAll(keepingCapacity: true)
                activeUTF16ToSpan.removeAll(keepingCapacity: true)
            }
            let str = String(utf16CodeUnits: activeRunUTF16, count: activeRunUTF16.count)
            let attrs: [NSAttributedString.Key: Any] = [
                NSAttributedString.Key(kCTFontAttributeName as String): activeRunFont,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): activeRunFG.cgColor,
                .ligature: 0,
            ]
            let attrStr = NSAttributedString(string: str, attributes: attrs)
            let ctLine = CTLineCreateWithAttributedString(attrStr)
            let runs = CTLineGetGlyphRuns(ctLine) as? [CTRun] ?? []

            for run in runs {
                let count = CTRunGetGlyphCount(run)
                guard count > 0 else { continue }
                let runAttrs = CTRunGetAttributes(run) as NSDictionary
                let runFont: CTFont = {
                    if let raw = runAttrs[kCTFontAttributeName as String] {
                        return raw as! CTFont
                    }
                    return activeRunFont
                }()
                let traits = CTFontGetSymbolicTraits(runFont)
                let isColorGlyph = traits.contains(.traitColorGlyphs)

                var glyphs = Array<CGGlyph>(repeating: 0, count: count)
                var indices = Array<CFIndex>(repeating: 0, count: count)
                var basePositions = Array<CGPoint>(repeating: .zero, count: count)
                var advances = Array<CGSize>(repeating: .zero, count: count)
                let fullRange = CFRangeMake(0, count)
                CTRunGetGlyphs(run, fullRange, &glyphs)
                CTRunGetStringIndices(run, fullRange, &indices)
                CTRunGetPositions(run, fullRange, &basePositions)
                CTRunGetAdvances(run, fullRange, &advances)

                if isColorGlyph {
                    // Render color emoji via dedicated per-cluster CTLine so CoreText's SBIX/COLR tables draw in full color
                    var processedCols = Set<Int>()
                    for i in 0..<count {
                        let u16Idx = min(max(0, indices[i]), activeUTF16ToCol.count - 1)
                        let col = activeUTF16ToCol[u16Idx]
                        guard processedCols.insert(col).inserted else { continue }
                        // Extract cluster slice sharing this col
                        var startU16 = u16Idx
                        while startU16 > 0 && activeUTF16ToCol[startU16 - 1] == col { startU16 -= 1 }
                        var endU16 = u16Idx
                        while endU16 + 1 < activeUTF16ToCol.count && activeUTF16ToCol[endU16 + 1] == col { endU16 += 1 }
                        let subStr = String(utf16CodeUnits: Array(activeRunUTF16[startU16...endU16]), count: endU16 - startU16 + 1)
                        let emojiAttr = NSAttributedString(string: subStr, attributes: [
                            NSAttributedString.Key(kCTFontAttributeName as String): runFont
                        ])
                        emojiCells.append(ColorEmojiCell(
                            ctLine: CTLineCreateWithAttributedString(emojiAttr),
                            xOffset: CGFloat(col) * cellWidth
                        ))
                    }
                    continue
                }

                var lockedPositions: [CGPoint] = []
                lockedPositions.reserveCapacity(count)
                var prevBaseU16: Int = -1
                var prevBaseCTPosX: CGFloat = 0
                var prevLockedOriginX: CGFloat = 0

                for i in 0..<count {
                    let u16Idx = min(max(0, indices[i]), activeUTF16ToCol.count - 1)
                    let col = activeUTF16ToCol[u16Idx]
                    let span = activeUTF16ToSpan[u16Idx]
                    let targetSlotWidth = CGFloat(span) * cellWidth

                    if u16Idx == prevBaseU16 && i > 0 {
                        // Combining mark attached to the same base UTF-16 index: preserve CoreText's relative delta
                        let dx = basePositions[i].x - prevBaseCTPosX
                        lockedPositions.append(CGPoint(x: prevLockedOriginX + dx, y: basePositions[i].y))
                    } else {
                        let glyphAdvance = advances[i].width
                        // Center double-width / fallback glyphs gently within their allotted cell slot if narrower/wider
                        let centerDelta: CGFloat
                        if abs(glyphAdvance - targetSlotWidth) > 0.75 && glyphAdvance > 0 && glyphAdvance <= targetSlotWidth * 1.25 {
                            centerDelta = (targetSlotWidth - glyphAdvance) * 0.5
                        } else {
                            centerDelta = 0
                        }
                        let x = round((CGFloat(col) * cellWidth + centerDelta) * backingScale) / backingScale
                        prevBaseU16 = u16Idx
                        prevBaseCTPosX = basePositions[i].x
                        prevLockedOriginX = x
                        lockedPositions.append(CGPoint(x: x, y: basePositions[i].y))
                    }
                }

                glyphBatches.append(ShapedGlyphBatch(
                    font: runFont,
                    fgColor: activeRunFG.cgColor,
                    glyphs: glyphs,
                    positions: lockedPositions
                ))
            }
        }

        var col = 0
        while col < cols {
            let cd = line[col]
            if cd.width == 0 {
                col += 1
                continue
            }
            let span = max(1, min(cols - col, Int(cd.width)))
            let (fg, bg) = palette.resolve(attribute: cd.attribute)

            // Coalesce adjacent identical background spans
            if let bgColor = bg?.cgColor {
                if let last = bgSpans.last,
                   last.startCol + last.spanCols == col,
                   last.color === bgColor || last.color == bgColor {
                    bgSpans[bgSpans.count - 1] = BackgroundSpan(
                        startCol: last.startCol,
                        spanCols: last.spanCols + span,
                        color: last.color
                    )
                } else {
                    bgSpans.append(BackgroundSpan(startCol: col, spanCols: span, color: bgColor))
                }
            }

            let hasUnderline = cd.attribute.style.contains(.underline)
            let hasStrike = cd.attribute.style.contains(.crossedOut)
            if hasUnderline || hasStrike {
                if let last = decorations.last,
                   last.startCol + last.spanCols == col,
                   last.underline == hasUnderline,
                   last.strikethrough == hasStrike,
                   last.color == fg.cgColor {
                    decorations[decorations.count - 1] = DecorationSpan(
                        startCol: last.startCol,
                        spanCols: last.spanCols + span,
                        color: last.color,
                        underline: hasUnderline,
                        strikethrough: hasStrike
                    )
                } else {
                    decorations.append(DecorationSpan(
                        startCol: col,
                        spanCols: span,
                        color: fg.cgColor,
                        underline: hasUnderline,
                        strikethrough: hasStrike
                    ))
                }
            }

            let ch = terminal.getCharacter(for: cd)
            if ch == "\0" || ch == " " || cd.attribute.style.contains(.invisible) {
                flushTextRun()
                col += span
                continue
            }

            if ch.unicodeScalars.count == 1,
               let firstScalar = ch.unicodeScalars.first,
               MobileProceduralGlyphRenderer.isProceduralScalar(firstScalar.value) {
                flushTextRun()
                proceduralCells.append(ProceduralCell(
                    col: col,
                    spanCols: span,
                    scalar: firstScalar.value,
                    color: fg
                ))
                col += span
                continue
            }

            let key = RunKey(
                styleBits: cd.attribute.style.intersection([.bold, .italic, .dim, .inverse]),
                fg: cd.attribute.fg,
                bg: cd.attribute.style.contains(.inverse) ? cd.attribute.bg : .defaultColor
            )
            if activeRunKey != key {
                flushTextRun()
                activeRunKey = key
                activeRunFont = pickCTFont(for: cd.attribute.style)
                activeRunFG = fg
            }

            for unit in String(ch).utf16 {
                activeRunUTF16.append(unit)
                activeUTF16ToCol.append(col)
                activeUTF16ToSpan.append(span)
            }

            col += span
        }

        flushTextRun()

        return CachedRowLayout(
            cacheIdentity: line.cacheIdentity,
            renderVersion: line.renderVersion,
            cols: cols,
            paletteEpoch: palette.epoch,
            geometryEpoch: geometryEpoch,
            lastUsedTick: tick,
            backgroundSpans: bgSpans,
            glyphBatches: glyphBatches,
            colorEmojiCells: emojiCells,
            proceduralCells: proceduralCells,
            decorations: decorations
        )
    }
}
#endif
