#if os(macOS)
import AppKit
import CoreGraphics
import CoreText
import XCTest
@testable import SwiftTerm

final class TerminalCJKFontIdentityTests: XCTestCase {
    private static let sRGB = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    private static let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
    private static let whiteColor = CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1)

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

    private func shapeCTRunFonts(_ text: String, font: CTFont) -> [(CTFont, [CGGlyph])] {
        let attr = CFAttributedStringCreate(
            kCFAllocatorDefault,
            text as CFString,
            [kCTFontAttributeName: font] as CFDictionary
        )!
        let line = CTLineCreateWithAttributedString(attr)
        let runs = CTLineGetGlyphRuns(line)
        let key = Unmanaged.passUnretained(kCTFontAttributeName).toOpaque()
        var out: [(CTFont, [CGGlyph])] = []
        for idx in 0..<CFArrayGetCount(runs) {
            let run = unsafeBitCast(CFArrayGetValueAtIndex(runs, idx), to: CTRun.self)
            let count = CTRunGetGlyphCount(run)
            guard count > 0, let raw = CFDictionaryGetValue(CTRunGetAttributes(run), key) else { continue }
            let rf = unsafeBitCast(raw, to: CTFont.self)
            var glyphs = [CGGlyph](repeating: 0, count: count)
            CTRunGetGlyphs(run, CFRange(location: 0, length: count), &glyphs)
            out.append((rf, glyphs))
        }
        return out
    }

    // MARK: - Plan B: FontCache Traits -> Cascade Order & Bold CJK Weight

    func testFontCacheBoldItalicCJKPreservesConfiguredCascadeAndBoldWeight() {
        let cache = TerminalFontCache()
        let configs: [(String, TerminalFontDescription)] = [
            ("system-mono", systemMonoFontDescription(fallbacks: ["PingFang SC"])),
            ("menlo-cjk-symbols-emoji", TerminalFontDescription(
                familyName: "Menlo",
                postScriptName: "Menlo-Regular",
                pointSize: 13.0,
                fallbackFamilies: ["PingFang SC", "Apple Symbols", "Apple Color Emoji"]
            )),
            ("monaco-regular-only", TerminalFontDescription(
                familyName: "Monaco",
                postScriptName: "Monaco",
                pointSize: 13.0,
                fallbackFamilies: ["PingFang SC", "Apple Symbols", "Apple Color Emoji"]
            ))
        ]
        let sample = "中文测试乱码"

        for (configLabel, desc) in configs {
            for (styleLabel, isBold, isItalic) in [
                ("regular", false, false),
                ("bold", true, false),
                ("italic", false, true),
                ("bold-italic", true, true)
            ] {
                let ctFont = cache.font(for: desc, isBold: isBold, isItalic: isItalic)
                let runs = shapeCTRunFonts(sample, font: ctFont)
                XCTAssertFalse(runs.isEmpty, "\(configLabel)/\(styleLabel) should shape CJK runs")
                for (rf, _) in runs {
                    let ps = CTFontCopyPostScriptName(rf) as String
                    let fam = CTFontCopyFamilyName(rf) as String
                    let traits = CTFontGetSymbolicTraits(rf)
                    XCTAssertFalse(ps.hasPrefix("."), "\(configLabel)/\(styleLabel) must not fall back to hidden dot-prefixed font, got \(ps)")
                    XCTAssertEqual(fam, "PingFang SC", "\(configLabel)/\(styleLabel) must honor configured CJK fallback, got \(fam) (\(ps))")
                    if isBold {
                        XCTAssertTrue(traits.contains(.traitBold), "\(configLabel)/\(styleLabel) CJK fallback must preserve bold weight, got \(ps)")
                    }
                }
            }
        }

        // Verify non-bold fallback families (Apple Color Emoji & Apple Symbols) survive bold/italic intact.
        let menloDesc = configs[1].1
        let boldMenlo = cache.font(for: menloDesc, isBold: true, isItalic: true)
        let emojiRuns = shapeCTRunFonts("😀", font: boldMenlo)
        XCTAssertEqual(emojiRuns.first.map { CTFontCopyFamilyName($0.0) as String }, "Apple Color Emoji")
    }

    // MARK: - Plan A: TerminalGlyphFont Hashable/CFEqual & Shaper Cache Non-Collision

    func testGlyphFontHashableCFEqualAndScaleKeyDistinction() throws {
        let f1 = CTFontCreateWithName("Menlo-Regular" as CFString, 13.0, nil)
        let f2 = CTFontCreateCopyWithAttributes(f1, 13.0, nil, nil)
        let w1 = TerminalGlyphFont(ctFont: f1)
        let w2 = TerminalGlyphFont(ctFont: f2)
        XCTAssertEqual(w1, w2, "CFEqual CTFonts must compare equal in TerminalGlyphFont")
        XCTAssertEqual(w1.hashValue, w2.hashValue, "Equal TerminalGlyphFonts must hash identically")

        var dict: [TerminalGlyphFont: Int] = [w1: 42]
        XCTAssertEqual(dict[w2], 42, "Dictionary lookup must coalesce CFEqual TerminalGlyphFont wrappers")
        dict[w2] = 99
        XCTAssertEqual(dict.count, 1)

        // Same pixel height (13pt@2x vs 26pt@1x) MUST produce distinct logical glyph keys.
        let f26 = CTFontCreateWithName("Menlo-Regular" as CFString, 26.0, nil)
        let key13x2 = TerminalLogicalGlyphKey.fontGlyph(font: w1, scaleMilli: 2000, glyphID: 10)
        let key26x1 = TerminalLogicalGlyphKey.fontGlyph(font: TerminalGlyphFont(ctFont: f26), scaleMilli: 1000, glyphID: 10)
        XCTAssertNotEqual(key13x2, key26x1, "13pt@2x and 26pt@1x must remain distinct glyph keys")

        XCTAssertEqual(TerminalLogicalGlyphKey.quantizedScaleMilli(for: 2.0), 2000)
        XCTAssertEqual(TerminalLogicalGlyphKey.quantizedScaleMilli(for: 3.0), 3000)
        XCTAssertEqual(TerminalLogicalGlyphKey.quantizedScaleMilli(for: .nan), 1000)
        XCTAssertEqual(TerminalLogicalGlyphKey.scale(fromScaleMilli: 2500), 2.5, accuracy: 1e-6)
    }

    func testShaperCacheDoesNotCollideAcrossDifferentCascadeLists() throws {
        let cache = TerminalFontCache()
        let shaper = TerminalCoreTextShaper()
        let descPingFang = TerminalFontDescription(
            familyName: "Menlo",
            postScriptName: "Menlo-Regular",
            pointSize: 13.0,
            fallbackFamilies: ["PingFang SC"]
        )
        let descHiragino = TerminalFontDescription(
            familyName: "Menlo",
            postScriptName: "Menlo-Regular",
            pointSize: 13.0,
            fallbackFamilies: ["Hiragino Sans GB"]
        )
        let descOrderAB = TerminalFontDescription(
            familyName: "Menlo",
            postScriptName: "Menlo-Regular",
            pointSize: 13.0,
            fallbackFamilies: ["PingFang SC", "Hiragino Sans GB"]
        )
        let descOrderBA = TerminalFontDescription(
            familyName: "Menlo",
            postScriptName: "Menlo-Regular",
            pointSize: 13.0,
            fallbackFamilies: ["Hiragino Sans GB", "PingFang SC"]
        )

        let fPF = cache.font(for: descPingFang, isBold: false, isItalic: false)
        let fHG = cache.font(for: descHiragino, isBold: false, isItalic: false)
        let fAB = cache.font(for: descOrderAB, isBold: false, isItalic: false)
        let fBA = cache.font(for: descOrderBA, isBold: false, isItalic: false)

        let sPF = try XCTUnwrap(shaper.shape(text: "中文", font: fPF, ligaturesEnabled: false, fontCache: cache))
        let sHG = try XCTUnwrap(shaper.shape(text: "中文", font: fHG, ligaturesEnabled: false, fontCache: cache))
        let sAB = try XCTUnwrap(shaper.shape(text: "中文", font: fAB, ligaturesEnabled: false, fontCache: cache))
        let sBA = try XCTUnwrap(shaper.shape(text: "中文", font: fBA, ligaturesEnabled: false, fontCache: cache))

        let psPF = CTFontCopyPostScriptName(try XCTUnwrap(sPF.runs.first).font.ctFont) as String
        let psHG = CTFontCopyPostScriptName(try XCTUnwrap(sHG.runs.first).font.ctFont) as String
        let psAB = CTFontCopyPostScriptName(try XCTUnwrap(sAB.runs.first).font.ctFont) as String
        let psBA = CTFontCopyPostScriptName(try XCTUnwrap(sBA.runs.first).font.ctFont) as String

        XCTAssertNotEqual(psPF, psHG, "Different cascade lists must not collide in shaper cache")
        XCTAssertNotEqual(psAB, psBA, "Different cascade orders must not collide in shaper cache")
    }

    func testFractionalNonThousandthScaleUsesUnifiedQuantizedScaleAcrossShaperOverlaysAndRasterizer() throws {
        let rawScale = 1.3335
        let expectedScaleMilli = TerminalLogicalGlyphKey.quantizedScaleMilli(for: rawScale)
        XCTAssertEqual(expectedScaleMilli, 1334)
        let unifiedScale = TerminalLogicalGlyphKey.scale(fromScaleMilli: expectedScaleMilli)
        XCTAssertEqual(unifiedScale, 1.334, accuracy: 1e-6)

        let ime = TerminalIMEComposition(text: "中", selectedUTF16Range: 0..<1, insertionUTF16Offset: 1)
        var pres = TerminalRenderFixtureBuilder.makePresentation(
            cols: 12, rows: 2, scale: rawScale, cellWidthPoints: 8.0, cellHeightPoints: 18.0,
            isFocused: true, ime: ime
        )
        pres.layout.font = systemMonoFontDescription(pointSize: 13.0, fallbacks: ["PingFang SC"])
        let baselinePts = pres.layout.layout.cellMetrics.baselinePoints

        var frame = TerminalRenderFixtureBuilder.makeFrame(
            lines: ["中文A"], cols: 12, rows: 2, cursor: TerminalFrameCursor(col: 0, row: 0)
        )
        frame.modes.cursorStyle = .steadyBlock
        let scene = TerminalRowModel().buildScene(frame: frame, presentation: pres, sessionID: 1, bindingGeneration: 1, sceneRevision: 1)

        // Row, block cursor, and IME glyphs all emit scaleMilli == 1334 and baseline scaled by unifiedScale == 1.334.
        // Note: |baselinePts * (1.334 - 1.3335)| > 0.005px, so accuracy 1e-4 strictly rejects unquantized rawScale.
        let expectedBaselinePx = baselinePts * unifiedScale
        let rawBaselinePx = baselinePts * rawScale
        XCTAssertGreaterThan(abs(expectedBaselinePx - rawBaselinePx), 1e-3)

        let rowGlyph = try XCTUnwrap(scene.rows[0].content.glyphs.first)
        guard case .fontGlyph(let gf, let rowSM, let gid) = rowGlyph.key else {
            return XCTFail("Expected .fontGlyph on row 0")
        }
        XCTAssertEqual(rowSM, expectedScaleMilli)
        XCTAssertEqual(Double(rowGlyph.originY), expectedBaselinePx, accuracy: 1e-4)

        let cursorGlyph = try XCTUnwrap(scene.cursor?.blockGlyphs.first)
        if case .fontGlyph(_, let curSM, _) = cursorGlyph.key {
            XCTAssertEqual(curSM, expectedScaleMilli)
            let cursorY0 = try XCTUnwrap(scene.cursor?.quads.first?.y0)
            XCTAssertEqual(Double(cursorGlyph.originY - cursorY0), expectedBaselinePx, accuracy: 1e-4)
        } else {
            XCTFail("Expected .fontGlyph on block cursor")
        }
        let imeGlyph = try XCTUnwrap(scene.preeditOverlay?.glyphs.first)
        if case .fontGlyph(_, let imeSM, _) = imeGlyph.key {
            XCTAssertEqual(imeSM, expectedScaleMilli)
            let imeBottomY = try XCTUnwrap(imeGlyph.clip?.minY)
            XCTAssertEqual(Double(imeGlyph.originY - imeBottomY), expectedBaselinePx, accuracy: 1e-4)
        } else {
            XCTFail("Expected .fontGlyph on IME preedit")
        }

        // Rasterizer at unifiedScale produces exact padded bounds with zero outer-border clipping.
        let bmp = try XCTUnwrap(CoreTextGlyphRasterizer().rasterize(font: gf.ctFont, glyph: gid, scale: CGFloat(unifiedScale)))
        XCTAssertEqual(maxOuterBorderAlpha(bmp), 0)
    }

    // MARK: - CoreTextGlyphRasterizer CTM Geometry, Negative Bearing & Emoji sbix Sharpness

    func testRasterizerRetinaGeometryNegativeBearingItalicNoClipping() throws {
        let base = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular) as CTFont
        let italic = try XCTUnwrap(CTFontCreateCopyWithSymbolicTraits(base, 0, nil, .traitItalic, .traitItalic))
        let rasterizer = CoreTextGlyphRasterizer()

        for text in ["f", "j", "g", "W", "_", "e\u{0301}"] {
            let runs = shapeCTRunFonts(text, font: italic)
            for (rf, glyphs) in runs {
                for var g in glyphs {
                    let bbox = CTFontGetBoundingRectsForGlyphs(rf, .default, &g, nil, 1)
                    guard bbox.width > 0, bbox.height > 0 else { continue }
                    for scale in [1.0, 2.0, 3.0] as [CGFloat] {
                        let bmp = try XCTUnwrap(rasterizer.rasterize(font: rf, glyph: g, scale: scale))
                        let expectedLeft = floor(bbox.minX * scale) - 1
                        let expectedBottom = floor(bbox.minY * scale) - 1
                        let expectedRight = ceil(bbox.maxX * scale) + 1
                        let expectedTop = ceil(bbox.maxY * scale) + 1
                        XCTAssertEqual(bmp.bearing.x, expectedLeft, accuracy: 1e-4)
                        XCTAssertEqual(bmp.bearing.y, expectedBottom, accuracy: 1e-4)
                        XCTAssertEqual(bmp.width, Int(expectedRight - expectedLeft))
                        XCTAssertEqual(bmp.height, Int(expectedTop - expectedBottom))
                        XCTAssertEqual(maxOuterBorderAlpha(bmp), 0, "Glyph '\(text)' @\(scale)x clipped at outer 1px border")
                    }
                }
            }
        }
    }

    func testAppleColorEmojiSbixStrikeSharpnessMatchesNativeCoreTextAtRetinaScales() throws {
        let rasterizer = CoreTextGlyphRasterizer()
        let emojis = ["😀", "🚀", "👍🏽", "👨‍👩‍👧‍👦", "🇨🇳", "❤️"]

        for (pt, scale) in [(13.0, 2.0), (24.0, 2.0), (24.0, 3.0)] as [(CGFloat, CGFloat)] {
            let base = NSFont.monospacedSystemFont(ofSize: pt, weight: .regular) as CTFont
            for emoji in emojis {
                let runs = shapeCTRunFonts(emoji, font: base)
                let (rf, glyphs) = try XCTUnwrap(runs.first)
                let g = try XCTUnwrap(glyphs.first)
                let bmp = try XCTUnwrap(rasterizer.rasterize(font: rf, glyph: g, scale: scale))
                XCTAssertTrue(bmp.isColor, "\(emoji) at \(pt)pt@\(scale)x must be detected as color")
                XCTAssertEqual(maxOuterBorderAlpha(bmp), 0, "\(emoji) at \(pt)pt@\(scale)x must not clip")

                // Native CoreText CTLineDraw reference at the exact same CTM scale & pixel origin.
                let refPixels = rasterizeCTLineReference(
                    text: emoji,
                    font: base,
                    scale: scale,
                    left: Int(bmp.bearing.x),
                    bottom: Int(bmp.bearing.y),
                    width: bmp.width,
                    height: bmp.height
                )
                XCTAssertEqual(bmp.pixels, refPixels, "\(emoji) at \(pt)pt@\(scale)x must match native CTLineDraw byte-for-byte")

                // Verify high-res sbix strike selection (not upscaled blurry 1x bitmap).
                if emoji == "😀" || emoji == "🚀" {
                    let bmp1x = try XCTUnwrap(rasterizer.rasterize(font: rf, glyph: g, scale: 1.0))
                    let upscaled1x = upscaleBitmap(bmp1x.pixels, sw: bmp1x.width, sh: bmp1x.height, dw: bmp.width, dh: bmp.height)
                    let sharpCTM = laplacianEnergy(bmp.pixels, width: bmp.width, height: bmp.height)
                    let sharpUpscaled = laplacianEnergy(upscaled1x, width: bmp.width, height: bmp.height)
                    XCTAssertGreaterThan(
                        sharpCTM,
                        sharpUpscaled * 1.3,
                        "\(emoji) at \(pt)pt@\(scale)x must use high-res sbix strike (CTM=\(sharpCTM) vs upscaled1x=\(sharpUpscaled))"
                    )
                }
            }
        }
    }

    // MARK: - Static Guard: Zero Name-Based Font Reconstruction Under Rendering / Metal

    func testStaticGuardZeroNameBasedFontReconstructionInRenderingAndMetal() throws {
        let testFileURL = URL(fileURLWithPath: #filePath)
        let swiftTermRoot = testFileURL
            .deletingLastPathComponent() // SwiftTermTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // Packages/SwiftTerm
        let appleRoot = swiftTermRoot.appendingPathComponent("Sources/SwiftTerm/Apple", isDirectory: true)
        let scanDirs = [
            appleRoot.appendingPathComponent("Rendering", isDirectory: true),
            appleRoot.appendingPathComponent("Metal", isDirectory: true)
        ]

        let forbiddenSymbols = [
            "fontPostScriptName",
            "resolveCTFont",
            "scaledPointSizeMilli",
            "FontCacheKey"
        ]
        var ctFontCreateWithNameHits: [String] = []
        var forbiddenHits: [String] = []
        var scannedFileCount = 0

        let fm = FileManager.default
        for dir in scanDirs {
            guard let enumerator = fm.enumerator(at: dir, includingPropertiesForKeys: nil) else {
                XCTFail("Failed to enumerate \(dir.path)")
                continue
            }
            for case let fileURL as URL in enumerator where fileURL.pathExtension == "swift" {
                scannedFileCount += 1
                let contents = try String(contentsOf: fileURL, encoding: .utf8)
                let relPath = fileURL.path.replacingOccurrences(of: swiftTermRoot.path + "/", with: "")
                for symbol in forbiddenSymbols where contents.contains(symbol) {
                    forbiddenHits.append("\(relPath): contains forbidden symbol '\(symbol)'")
                }
                for (lineIndex, line) in contents.components(separatedBy: .newlines).enumerated() {
                    if line.contains("CTFontCreateWithName(") {
                        let isAllowedMenloFallback = fileURL.lastPathComponent == "TerminalFontCache.swift"
                            && line.contains("\"Menlo-Regular\"")
                        if !isAllowedMenloFallback {
                            ctFontCreateWithNameHits.append("\(relPath):\(lineIndex + 1): \(line.trimmingCharacters(in: .whitespaces))")
                        }
                    }
                }
            }
        }

        XCTAssertGreaterThan(scannedFileCount, 10, "Static guard must scan SwiftTerm Apple/Rendering and Apple/Metal sources")
        XCTAssertTrue(forbiddenHits.isEmpty, "Forbidden name-based font symbols found:\n\(forbiddenHits.joined(separator: "\n"))")
        XCTAssertTrue(ctFontCreateWithNameHits.isEmpty, "Disallowed CTFontCreateWithName calls found:\n\(ctFontCreateWithNameHits.joined(separator: "\n"))")
    }

    // MARK: - Pixel Helpers

    private func maxOuterBorderAlpha(_ bmp: GlyphBitmap) -> UInt8 {
        var maxA: UInt8 = 0
        for x in 0..<bmp.width {
            maxA = max(maxA, bmp.pixels[(x * 4) + 3])
            maxA = max(maxA, bmp.pixels[((bmp.height - 1) * bmp.width + x) * 4 + 3])
        }
        for y in 0..<bmp.height {
            maxA = max(maxA, bmp.pixels[(y * bmp.width) * 4 + 3])
            maxA = max(maxA, bmp.pixels[(y * bmp.width + bmp.width - 1) * 4 + 3])
        }
        return maxA
    }

    private func rasterizeCTLineReference(
        text: String,
        font: CTFont,
        scale: CGFloat,
        left: Int,
        bottom: Int,
        width: Int,
        height: Int
    ) -> [UInt8] {
        let attr = CFAttributedStringCreate(kCFAllocatorDefault, text as CFString, [kCTFontAttributeName: font] as CFDictionary)!
        let line = CTLineCreateWithAttributedString(attr)
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        pixels.withUnsafeMutableBytes { raw in
            let ctx = CGContext(
                data: raw.baseAddress, width: width, height: height, bitsPerComponent: 8,
                bytesPerRow: width * 4, space: Self.sRGB, bitmapInfo: Self.bitmapInfo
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
            ctx.translateBy(x: CGFloat(-left), y: CGFloat(-bottom))
            ctx.scaleBy(x: scale, y: scale)
            ctx.textPosition = .zero
            CTLineDraw(line, ctx)
        }
        return pixels
    }

    private func upscaleBitmap(_ pixels: [UInt8], sw: Int, sh: Int, dw: Int, dh: Int) -> [UInt8] {
        let data = Data(pixels) as CFData
        let provider = CGDataProvider(data: data)!
        let image = CGImage(
            width: sw, height: sh, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: sw * 4,
            space: Self.sRGB, bitmapInfo: CGBitmapInfo(rawValue: Self.bitmapInfo),
            provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent
        )!
        var out = [UInt8](repeating: 0, count: dw * dh * 4)
        out.withUnsafeMutableBytes { raw in
            let ctx = CGContext(
                data: raw.baseAddress, width: dw, height: dh, bitsPerComponent: 8,
                bytesPerRow: dw * 4, space: Self.sRGB, bitmapInfo: Self.bitmapInfo
            )!
            ctx.interpolationQuality = .high
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: dw, height: dh))
        }
        return out
    }

    private func laplacianEnergy(_ pixels: [UInt8], width: Int, height: Int) -> Double {
        var sum = 0.0
        var active = 0
        for y in 1..<(height - 1) {
            for x in 1..<(width - 1) {
                let c = (y * width + x) * 4
                guard pixels[c + 3] > 10 else { continue }
                active += 1
                let l = (y * width + x - 1) * 4
                let r = (y * width + x + 1) * 4
                let u = ((y - 1) * width + x) * 4
                let d = ((y + 1) * width + x) * 4
                for ch in 0..<3 {
                    let lap = 4 * Int(pixels[c + ch])
                        - Int(pixels[l + ch]) - Int(pixels[r + ch])
                        - Int(pixels[u + ch]) - Int(pixels[d + ch])
                    sum += Double(abs(lap))
                }
            }
        }
        return sum / Double(max(1, active))
    }
}
#endif
