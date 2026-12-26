#if os(macOS)
import AppKit
import CoreGraphics
import CoreText
import Metal
import XCTest
@testable import SwiftTerm

final class TerminalCJKMetalRenderingTests: XCTestCase {
    private static let sRGB = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    private static let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
    private static let whiteColor = CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1)

    private func requireDevice() throws -> MTLDevice {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("Metal device unavailable in test environment")
        }
        return device
    }

    private func systemMonoFontDescription(
        pointSize: Double = 13.0,
        fallbacks: [String] = ["PingFang SC"]
    ) -> TerminalFontDescription {
        let nsFont = NSFont.monospacedSystemFont(ofSize: CGFloat(pointSize), weight: .regular)
        return TerminalFontDescription(
            familyName: nsFont.familyName ?? "Menlo",
            postScriptName: nsFont.fontName,
            pointSize: pointSize,
            lineHeightMultiplier: 1.15,
            fallbackFamilies: fallbacks
        )
    }

    private func feed(_ text: String, into state: TerminalStateGuard) {
        var remaining = Array(text.utf8)[...]
        while !remaining.isEmpty {
            let consumed = state.feed(remaining)
            guard consumed > 0 else {
                XCTFail("TerminalStateGuard.feed did not advance")
                return
            }
            remaining = remaining.dropFirst(consumed)
        }
    }

    private func readAtlasGrayscaleTexels(
        manager: TerminalGlyphAtlasManager,
        resolved: TerminalResolvedGlyph
    ) throws -> [UInt8] {
        let tex = try XCTUnwrap(manager.texture(isColor: resolved.isColor, pageIndex: resolved.pageIndex))
        var out = [UInt8](repeating: 0, count: resolved.regionWidth * resolved.regionHeight)
        tex.getBytes(
            &out,
            bytesPerRow: resolved.regionWidth,
            from: MTLRegionMake2D(resolved.regionX, resolved.regionY, resolved.regionWidth, resolved.regionHeight),
            mipmapLevel: 0
        )
        return out
    }

    private func rasterizeDirectCTFontFlippedAlpha(
        font: CTFont,
        glyph: CGGlyph,
        scale: CGFloat
    ) -> (width: Int, height: Int, bearing: CGPoint, flippedAlpha: [UInt8])? {
        var g = glyph
        let b = CTFontGetBoundingRectsForGlyphs(font, .default, &g, nil, 1)
        guard b.width > 0, b.height > 0 else { return nil }
        let left = floor(b.minX * scale) - 1
        let bottom = floor(b.minY * scale) - 1
        let right = ceil(b.maxX * scale) + 1
        let top = ceil(b.maxY * scale) + 1
        let w = Int(right - left)
        let h = Int(top - bottom)
        guard w > 0, h > 0 else { return nil }

        var pixels = [UInt8](repeating: 0, count: w * h * 4)
        pixels.withUnsafeMutableBytes { raw in
            let ctx = CGContext(
                data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8,
                bytesPerRow: w * 4, space: Self.sRGB, bitmapInfo: Self.bitmapInfo
            )!
            ctx.setAllowsAntialiasing(true)
            ctx.setShouldAntialias(true)
            ctx.setAllowsFontSubpixelPositioning(true)
            ctx.setShouldSubpixelPositionFonts(true)
            ctx.setAllowsFontSubpixelQuantization(true)
            ctx.setShouldSubpixelQuantizeFonts(true)
            ctx.setAllowsFontSmoothing(false)
            ctx.setShouldSmoothFonts(false)
            ctx.setFillColor(Self.whiteColor)
            ctx.setStrokeColor(Self.whiteColor)
            ctx.translateBy(x: -left, y: -bottom)
            ctx.scaleBy(x: scale, y: scale)
            var pos = CGPoint.zero
            CTFontDrawGlyphs(font, &g, &pos, 1, ctx)
        }
        var flipped = [UInt8](repeating: 0, count: w * h)
        for row in 0..<h {
            let srcRow = h - 1 - row
            for col in 0..<w {
                flipped[row * w + col] = pixels[(srcRow * w + col) * 4 + 3]
            }
        }
        return (w, h, CGPoint(x: left, y: bottom), flipped)
    }

    // MARK: - Plan A Independently: Atlas Byte-for-Byte Identity Including Hidden Dot-Prefixed Font

    func testAtlasBitmapIdentityForStyledCJKAndExplicitHiddenPingFangFont() throws {
        let device = try requireDevice()
        let manager = try TerminalGlyphAtlasManager(device: device, initialSize: 512, maxSize: 2048, maxPagesPerKind: 2)
        manager.beginPass()

        // 1. Explicit hidden dot-prefixed `.PingFangUITextSC-*` run font from un-cascaded bold system mono
        //    proves Plan A fixes garble completely INDEPENDENTLY of Plan B!
        let sysBoldNoCascade = NSFont.monospacedSystemFont(ofSize: 13.0, weight: .bold) as CTFont
        let fontCache = TerminalFontCache()
        let shaper = TerminalCoreTextShaper()
        let hiddenShaped = try XCTUnwrap(shaper.shape(text: "中文测试乱码", font: sysBoldNoCascade, ligaturesEnabled: false, fontCache: fontCache))
        let hiddenRun = try XCTUnwrap(hiddenShaped.runs.first)
        let hiddenPS = CTFontCopyPostScriptName(hiddenRun.font.ctFont) as String
        XCTAssertTrue(hiddenPS.hasPrefix("."), "Expected macOS hidden UI CJK run font, got \(hiddenPS)")

        let timesFont = CTFontCreateWithName("TimesNewRomanPSMT" as CFString, 13.0, nil)
        for glyphID in hiddenRun.glyphs {
            let key = TerminalLogicalGlyphKey.fontGlyph(font: hiddenRun.font, scaleMilli: 2000, glyphID: glyphID)
            guard case .resolved(let resolved) = manager.resolve(key) else {
                return XCTFail("Hidden font glyph \(glyphID) must resolve in atlas")
            }
            let atlasTexels = try readAtlasGrayscaleTexels(manager: manager, resolved: resolved)
            let ref = try XCTUnwrap(rasterizeDirectCTFontFlippedAlpha(font: hiddenRun.font.ctFont, glyph: glyphID, scale: 2.0))
            XCTAssertEqual(resolved.regionWidth, ref.width)
            XCTAssertEqual(resolved.regionHeight, ref.height)
            XCTAssertEqual(resolved.bearingX, Float(ref.bearing.x), accuracy: 1e-4)
            XCTAssertEqual(resolved.bearingY, Float(ref.bearing.y), accuracy: 1e-4)
            XCTAssertEqual(atlasTexels, ref.flippedAlpha, "Hidden font atlas texels must match CTFontDrawGlyphs byte-for-byte")

            if let timesRef = rasterizeDirectCTFontFlippedAlpha(font: timesFont, glyph: glyphID, scale: 2.0) {
                XCTAssertNotEqual(atlasTexels, timesRef.flippedAlpha, "Hidden font glyph must never render TimesNewRomanPSMT")
            }
        }

        // 2. Every glyph from TerminalFontCache styled bold/italic/bold-italic runs matches reference byte-for-byte.
        let sysDesc = systemMonoFontDescription(fallbacks: ["PingFang SC"])
        for (isBold, isItalic) in [(false, false), (true, false), (false, true), (true, true)] {
            let ctFont = fontCache.font(for: sysDesc, isBold: isBold, isItalic: isItalic)
            let shaped = try XCTUnwrap(shaper.shape(text: "中文测试乱码", font: ctFont, ligaturesEnabled: false, fontCache: fontCache))
            for run in shaped.runs {
                for glyphID in run.glyphs {
                    let key = TerminalLogicalGlyphKey.fontGlyph(font: run.font, scaleMilli: 2000, glyphID: glyphID)
                    guard case .resolved(let resolved) = manager.resolve(key) else {
                        return XCTFail("Styled CJK glyph \(glyphID) must resolve in atlas")
                    }
                    let atlasTexels = try readAtlasGrayscaleTexels(manager: manager, resolved: resolved)
                    let ref = try XCTUnwrap(rasterizeDirectCTFontFlippedAlpha(font: run.font.ctFont, glyph: glyphID, scale: 2.0))
                    XCTAssertEqual(atlasTexels, ref.flippedAlpha, "Styled CJK atlas texels must match CTFontDrawGlyphs byte-for-byte")
                }
            }
        }
    }

    // MARK: - Offscreen Metal Render Parity: Bold + Italic + Regular CJK

    func testOffscreenMetalBoldItalicCJKMatchesCoreTextReferenceAndNotTimes() throws {
        let device = try requireDevice()
        let renderer = try TerminalMetalRenderer(device: device)
        let state = TerminalStateGuard(options: .init(cols: 24, rows: 3, scrollback: 20))
        // Row 0: all 4 SGR styles independently: Bold("中文"), pure Italic("测试"), Bold+Italic("粗斜"), Regular("乱码").
        // Row 1: exact same 8 CJK chars in Regular weight for direct GPU ink-mass comparison.
        feed("\u{1b}[1m中文\u{1b}[0;3m测试\u{1b}[1;3m粗斜\u{1b}[0m乱码\r\n中文测试粗斜乱码", into: state)

        let source = TerminalRenderSource(state: state)
        var frame = TerminalRenderFrame()
        XCTAssertTrue(source.copyFrame(into: &frame))
        frame.cursor = TerminalFrameCursor(col: 0, row: 0)
        frame.modes.cursorStyle = .steadyBlock

        let ime = TerminalIMEComposition(text: "中文", selectedUTF16Range: 0..<2, insertionUTF16Offset: 2)
        var pres = TerminalRenderFixtureBuilder.makePresentation(
            cols: 24, rows: 3, scale: 2.0, cellWidthPoints: 8.0, cellHeightPoints: 18.0,
            isFocused: true, ime: ime
        )
        pres.layout.font = systemMonoFontDescription(pointSize: 13.0, fallbacks: ["PingFang SC"])

        let model = TerminalRowModel()
        let scene = model.buildScene(frame: frame, presentation: pres, sessionID: 1, bindingGeneration: 1, sceneRevision: 1)
        XCTAssertEqual(
            scene.presentedSnapshot.visibleLines.first?.text.trimmingCharacters(in: .whitespaces),
            "中文测试粗斜乱码",
            "Presented copy text must match exact CJK buffer contents across all 4 styles"
        )

        let blockGlyphs = try XCTUnwrap(scene.cursor?.blockGlyphs)
        XCTAssertEqual(blockGlyphs.count, 1)
        if case .fontGlyph(let cursorFont, let sm, _) = blockGlyphs[0].key {
            XCTAssertEqual(sm, 2000)
            XCTAssertEqual(CTFontCopyFamilyName(cursorFont.ctFont) as String, "PingFang SC")
            XCTAssertTrue(CTFontGetSymbolicTraits(cursorFont.ctFont).contains(.traitBold))
        } else {
            XCTFail("Expected .fontGlyph for bold CJK block cursor")
        }

        let imeGlyphs = try XCTUnwrap(scene.preeditOverlay?.glyphs)
        XCTAssertEqual(imeGlyphs.count, 2)
        for g in imeGlyphs {
            if case .fontGlyph(let f, let sm, _) = g.key {
                XCTAssertEqual(sm, 2000)
                XCTAssertEqual(CTFontCopyFamilyName(f.ctFont) as String, "PingFang SC")
            } else {
                XCTFail("Expected .fontGlyph for IME CJK preedit")
            }
        }

        // Capture without cursor/IME overlays so row 0 (styled) and row 1 (regular) are unobstructed.
        var cleanFrame = frame
        cleanFrame.cursor = nil
        var cleanPres = pres
        cleanPres.interaction.ime = nil
        let cleanScene = model.buildScene(frame: cleanFrame, presentation: cleanPres, sessionID: 1, bindingGeneration: 1, sceneRevision: 2)
        let capture = try renderer.captureOffscreen(scene: cleanScene, cursorBlinkOn: false)

        let row0 = cleanScene.rows[0]
        let row1 = cleanScene.rows[1]
        let expectedSpecs: [(char: String, isBold: Bool, label: String)] = [
            ("中", true, "bold"), ("文", true, "bold"),
            ("测", false, "italic"), ("试", false, "italic"),
            ("粗", true, "bold-italic"), ("斜", true, "bold-italic"),
            ("乱", false, "regular"), ("码", false, "regular")
        ]
        XCTAssertEqual(row0.content.glyphs.count, expectedSpecs.count)
        XCTAssertEqual(row1.content.glyphs.count, expectedSpecs.count)

        // Measure background luma from empty row 2 so ink comparisons subtract the exact clear color.
        let bgSampleOff = (capture.height - 4) * capture.bytesPerRow + 4 * 4
        let bgLuma = (Double(capture.bgraPixels[bgSampleOff]) + Double(capture.bgraPixels[bgSampleOff + 1]) + Double(capture.bgraPixels[bgSampleOff + 2])) / 3.0

        func cellInk(row: TerminalPlacedRow, colStart: Int, colSpan: Int) -> Double {
            let cellW = cleanScene.layout.cellMetrics.widthPixels
            let cellH = cleanScene.layout.cellMetrics.heightPixels
            let x0 = max(0, Int(floor(Double(cleanScene.layout.rowOriginXPixels) + Double(colStart) * cellW)))
            let x1 = min(capture.width, Int(ceil(Double(cleanScene.layout.rowOriginXPixels) + Double(colStart + colSpan) * cellW)))
            let y0 = Int(floor(Double(row.rowOriginYPixels)))
            let y1 = Int(ceil(Double(row.rowOriginYPixels) + cellH))
            var sum = 0.0
            for gy in y0..<y1 {
                let texY = capture.height - 1 - gy
                guard texY >= 0, texY < capture.height else { continue }
                for gx in x0..<x1 {
                    let off = texY * capture.bytesPerRow + gx * 4
                    let luma = (Double(capture.bgraPixels[off]) + Double(capture.bgraPixels[off + 1]) + Double(capture.bgraPixels[off + 2])) / 3.0
                    sum += max(0.0, luma - bgLuma)
                }
            }
            return sum
        }

        // Independent ground-truth CoreText fonts (NOT derived from the scene's emitted keys!).
        let independentPingFangReg = CTFontCreateWithName("PingFangSC-Regular" as CFString, 13.0, nil)
        let independentPingFangBold = CTFontCreateWithName("PingFangSC-Semibold" as CFString, 13.0, nil)
        let timesFont = CTFontCreateWithName("TimesNewRomanPSMT" as CFString, 13.0, nil)
        let cellHeightPx = Float(cleanScene.layout.cellMetrics.cellHeightPx)
        let rowOriginX = cleanScene.layout.rowOriginXPixels
        let rowOriginY = row0.rowOriginYPixels

        for (idx, (glyph, spec)) in zip(row0.content.glyphs, expectedSpecs).enumerated() {
            guard case .fontGlyph(_, let scaleMilli, let emittedGlyphID) = glyph.key else {
                return XCTFail("Expected .fontGlyph at index \(idx)")
            }
            guard case .resolved(let resolved) = renderer.atlasManager.resolve(glyph.key),
                  let geom = TerminalGlyphAtlasManager.placementGeometry(for: glyph, resolved: resolved, cellHeightPx: cellHeightPx) else {
                return XCTFail("Failed to resolve placement geometry for glyph \(idx)")
            }

            let scale = CGFloat(TerminalLogicalGlyphKey.scale(fromScaleMilli: scaleMilli))
            let expectedFont = spec.isBold ? independentPingFangBold : independentPingFangReg
            var utf16 = Array(spec.char.utf16)
            var independentGlyphID: CGGlyph = 0
            XCTAssertTrue(CTFontGetGlyphsForCharacters(expectedFont, &utf16, &independentGlyphID, 1))
            let expectedRef = try XCTUnwrap(rasterizeDirectCTFontFlippedAlpha(font: expectedFont, glyph: independentGlyphID, scale: scale))

            let xStart = max(0, Int(floor(geom.x0 + rowOriginX)))
            let yBottom = Int(floor(geom.y0 + rowOriginY))
            let w = min(expectedRef.width, capture.width - xStart)
            let h = expectedRef.height
            XCTAssertGreaterThan(w, 8)
            XCTAssertGreaterThan(h, 8)

            var metalLuma = [Double](repeating: 0, count: w * h)
            var refAlpha = [Double](repeating: 0, count: w * h)
            var litMetalPixels = 0
            for gy in 0..<h {
                let texY = capture.height - 1 - (yBottom + gy)
                guard texY >= 0, texY < capture.height else { continue }
                for gx in 0..<w {
                    let off = texY * capture.bytesPerRow + (xStart + gx) * 4
                    let luma = (Double(capture.bgraPixels[off]) + Double(capture.bgraPixels[off + 1]) + Double(capture.bgraPixels[off + 2])) / 3.0
                    metalLuma[gy * w + gx] = luma
                    if luma > 40 { litMetalPixels += 1 }
                    refAlpha[gy * w + gx] = Double(expectedRef.flippedAlpha[gy * expectedRef.width + gx])
                }
            }
            XCTAssertGreaterThan(litMetalPixels, 20, "CJK glyph #\(idx) (\(spec.label) '\(spec.char)') must draw visible pixels")
            let corrRef = pearsonCorrelation(metalLuma, refAlpha)
            XCTAssertGreaterThan(corrRef, 0.85, "Offscreen Metal \(spec.label) '\(spec.char)' must match independent CoreText reference (r=\(corrRef))")

            // Compare actual background-subtracted Metal GPU ink mass on row 0 vs regular-weight row 1.
            let styledInk = cellInk(row: row0, colStart: idx * 2, colSpan: 2)
            let regularInk = cellInk(row: row1, colStart: idx * 2, colSpan: 2)
            XCTAssertGreaterThan(regularInk, 1000.0)
            if spec.isBold {
                XCTAssertGreaterThan(
                    styledInk,
                    regularInk * 1.12,
                    "Actual Metal \(spec.label) '\(spec.char)' ink (\(styledInk)) must visibly exceed regular ink (\(regularInk))"
                )
            } else {
                XCTAssertEqual(styledInk, regularInk, accuracy: regularInk * 0.05)
            }

            if let timesRef = rasterizeDirectCTFontFlippedAlpha(font: timesFont, glyph: emittedGlyphID, scale: scale) {
                var timesAlpha = [Double](repeating: 0, count: w * h)
                let cw = min(w, timesRef.width)
                let ch = min(h, timesRef.height)
                for gy in 0..<ch {
                    for gx in 0..<cw {
                        timesAlpha[gy * w + gx] = Double(timesRef.flippedAlpha[gy * timesRef.width + gx])
                    }
                }
                let corrTimes = pearsonCorrelation(metalLuma, timesAlpha)
                XCTAssertGreaterThan(
                    corrRef - corrTimes,
                    0.35,
                    "\(spec.label) '\(spec.char)' must match independent CJK (r=\(corrRef)) far better than TimesNewRomanPSMT garble (r=\(corrTimes))"
                )
            }
        }
    }

    // MARK: - Atlas Pressure: 3,000 Unique CJK x {regular, bold, italic} at Scale 2

    func testAtlasPressureThreeThousandUniqueCJKAcrossStylesMatchesReferenceThroughGrowResetOverflow() throws {
        let device = try requireDevice()
        // 512 -> 1024 growth, then primary reset, then overflow pages up to 4 pages.
        let manager = try TerminalGlyphAtlasManager(device: device, initialSize: 512, maxSize: 1024, maxPagesPerKind: 4)
        let fontCache = TerminalFontCache()
        let shaper = TerminalCoreTextShaper()
        let rasterizer = CoreTextGlyphRasterizer()
        let desc = systemMonoFontDescription(pointSize: 13.0, fallbacks: ["PingFang SC"])

        let styleFonts: [CTFont] = [
            fontCache.font(for: desc, isBold: false, isItalic: false),
            fontCache.font(for: desc, isBold: true, isItalic: false),
            fontCache.font(for: desc, isBold: false, isItalic: true)
        ]

        // Collect 3,000 unique CJK Unified Ideographs (U+4E00 ..< U+4E00 + 3000) x 3 styles = 9,000 keys.
        var allKeys: [(key: TerminalLogicalGlyphKey, font: CTFont, glyphID: CGGlyph)] = []
        allKeys.reserveCapacity(9000)
        for styleFont in styleFonts {
            var scalarValue: UInt32 = 0x4E00
            var collected = 0
            while collected < 3000 && scalarValue <= 0x9FFF {
                defer { scalarValue += 1 }
                guard let scalar = UnicodeScalar(scalarValue) else { continue }
                let ch = String(scalar)
                guard let shaped = shaper.shape(text: ch, font: styleFont, ligaturesEnabled: false, fontCache: fontCache),
                      let run = shaped.runs.first,
                      let glyphID = run.glyphs.first else {
                    continue
                }
                allKeys.append((
                    key: .fontGlyph(font: run.font, scaleMilli: 2000, glyphID: glyphID),
                    font: run.font.ctFont,
                    glyphID: glyphID
                ))
                collected += 1
            }
            XCTAssertEqual(collected, 3000)
        }
        XCTAssertEqual(allKeys.count, 9000)

        manager.beginPass()
        var sawGrowth = false
        var sawReset = false
        var sawOverflowPage = false
        var verifiedCount = 0
        var prevGen = manager.combinedGeneration
        var prevResets = manager.resetCount

        for item in allKeys {
            var res = manager.resolve(item.key)
            if case .frameCapacityExhausted = res {
                // Deterministic frame-pass rollover so all 9,000 keys resolve cleanly.
                manager.beginPass()
                res = manager.resolve(item.key)
            }
            guard case .resolved(let resolved) = res else {
                return XCTFail("Expected resolution for CJK pressure glyph \(item.glyphID), got \(res)")
            }

            if manager.resetCount > prevResets {
                sawReset = true
                prevResets = manager.resetCount
            } else if manager.combinedGeneration > prevGen && resolved.pageIndex == 0 {
                sawGrowth = true
            }
            if resolved.pageIndex > 0 {
                sawOverflowPage = true
            }
            prevGen = manager.combinedGeneration

            // Verify every glyph around transitions and densely across all 9,000 entries byte-for-byte.
            let atlasTexels = try readAtlasGrayscaleTexels(manager: manager, resolved: resolved)
            let refBmp = try XCTUnwrap(rasterizer.rasterize(font: item.font, glyph: item.glyphID, scale: 2.0))
            var expectedAlpha = [UInt8](repeating: 0, count: refBmp.width * refBmp.height)
            for row in 0..<refBmp.height {
                let srcRow = refBmp.height - 1 - row
                for col in 0..<refBmp.width {
                    expectedAlpha[row * refBmp.width + col] = refBmp.pixels[(srcRow * refBmp.width + col) * 4 + 3]
                }
            }
            XCTAssertEqual(atlasTexels, expectedAlpha, "Atlas texels mismatched after pressure at verified index \(verifiedCount)")
            verifiedCount += 1
        }

        XCTAssertEqual(verifiedCount, 9000)
        XCTAssertTrue(sawGrowth, "3,000x3 CJK pressure must exercise atlas texture growth")
        XCTAssertTrue(sawReset, "3,000x3 CJK pressure must exercise atlas primary-page reset")
        XCTAssertTrue(sawOverflowPage, "3,000x3 CJK pressure must exercise atlas overflow pages")
    }

    // MARK: - Correlation Helper

    private func pearsonCorrelation(_ xs: [Double], _ ys: [Double]) -> Double {
        let n = Double(min(xs.count, ys.count))
        guard n > 1 else { return 0 }
        var sumX = 0.0, sumY = 0.0
        for i in 0..<Int(n) { sumX += xs[i]; sumY += ys[i] }
        let meanX = sumX / n, meanY = sumY / n
        var num = 0.0, denX = 0.0, denY = 0.0
        for i in 0..<Int(n) {
            let dx = xs[i] - meanX
            let dy = ys[i] - meanY
            num += dx * dy
            denX += dx * dx
            denY += dy * dy
        }
        let denom = sqrt(denX * denY)
        return denom > 1e-9 ? num / denom : 0
    }
}
#endif
