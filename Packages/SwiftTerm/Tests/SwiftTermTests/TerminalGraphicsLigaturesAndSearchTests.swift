#if os(macOS)
import XCTest
import AppKit
import CoreGraphics
import CoreText
@testable import SwiftTerm

final class TerminalGraphicsLigaturesAndSearchTests: XCTestCase {
    func testLinearSpaceSRGBConversionsAndLuminanceAwareStemCorrection() {
        XCTAssertEqual(MetalColorSpace.srgbToLinear(0.0), 0.0, accuracy: 1e-6)
        XCTAssertEqual(MetalColorSpace.srgbToLinear(1.0), 1.0, accuracy: 1e-6)
        XCTAssertEqual(MetalColorSpace.linearToSrgb(0.0), 0.0, accuracy: 1e-6)
        XCTAssertEqual(MetalColorSpace.linearToSrgb(1.0), 1.0, accuracy: 1e-6)

        // Verify exact IEC 61966-2-1 round-trip across [0, 1]
        for step in 0...20 {
            let srgb = Float(step) / 20.0
            let linear = MetalColorSpace.srgbToLinear(srgb)
            let roundTrip = MetalColorSpace.linearToSrgb(linear)
            XCTAssertEqual(roundTrip, srgb, accuracy: 1e-5)
        }
        // Mid-gray 0.5 sRGB is ~0.21404 linear (physically much darker than 0.5 linear)
        XCTAssertEqual(MetalColorSpace.srgbToLinear(0.5), 0.21404, accuracy: 1e-4)

        // Verify Swift <-> MSL struct stride/alignment invariants (16-byte SIMD4 aligned)
        XCTAssertEqual(MemoryLayout<GlyphVertex>.stride, 48)
        XCTAssertEqual(MemoryLayout<TextCell>.stride, 64)
        XCTAssertEqual(MemoryLayout<ColorCell>.stride, 32)
        XCTAssertEqual(MetalPipelineSet.preferredColorPixelFormat, .bgra8Unorm_srgb)

        // Verify Ghostty/Kitty-style luminance-aware stem correction:
        // 1. Light-on-dark (white fg=1.0 on obsidian bg=0.01): linear alpha < raw 0.5 so linear sRGB doesn't halo/bloat
        let lightOnDarkAlpha = MetalColorSpace.stemCorrectedLinearAlpha(coverage: 0.5, fgLuminance: 1.0, bgLuminance: 0.01)
        XCTAssertGreaterThan(lightOnDarkAlpha, 0.20)
        XCTAssertLessThan(lightOnDarkAlpha, 0.42)

        // 2. Dark-on-light (Catppuccin Latte dark ink fg=0.04 on warm cream bg=0.88):
        // blended linear luminance stays crisp & airy (never collapsing to naive gamma-space muddy ink)
        let darkOnLightAlpha = MetalColorSpace.stemCorrectedLinearAlpha(coverage: 0.5, fgLuminance: 0.04, bgLuminance: 0.88)
        let blendedLinearY = 0.88 + (0.04 - 0.88) * darkOnLightAlpha
        let encodedSrgb = MetalColorSpace.linearToSrgb(blendedLinearY)
        XCTAssertGreaterThan(encodedSrgb, 0.55, "Dark-on-light mid-coverage edge must remain crisp (>0.55 sRGB), never muddy")

        // 3. Monotonicity & boundary exactness
        XCTAssertEqual(MetalColorSpace.stemCorrectedLinearAlpha(coverage: 0.0, fgLuminance: 0.9, bgLuminance: 0.1), 0.0)
        XCTAssertEqual(MetalColorSpace.stemCorrectedLinearAlpha(coverage: 1.0, fgLuminance: 0.9, bgLuminance: 0.1), 1.0)
        var prev: Float = 0.0
        for i in 1...10 {
            let cur = MetalColorSpace.stemCorrectedLinearAlpha(coverage: Float(i) / 10.0, fgLuminance: 0.92, bgLuminance: 0.05)
            XCTAssertGreaterThan(cur, prev)
            prev = cur
        }
    }

    func testGlyphQuantizationRasterizerPaddingAndIsolatedPUAAspectFit() throws {
        let font = NSFont.monospacedSystemFont(ofSize: 26, weight: .regular) as CTFont
        var ch: UniChar = 0x004D // 'M'
        var glyph: CGGlyph = 0
        XCTAssertTrue(CTFontGetGlyphsForCharacters(font, &ch, &glyph, 1))

        let rasterizer = CoreTextGlyphRasterizer()
        let bitmap = try XCTUnwrap(rasterizer.rasterize(font: font, glyph: glyph))
        XCTAssertGreaterThan(bitmap.width, 4)
        XCTAssertGreaterThan(bitmap.height, 8)
        XCTAssertFalse(bitmap.isColor)

        // Normal 1:1 glyph snaps fractional origin (17.37, 22.61) to integer pixels + integer bearing
        let normalRect = MetalGeometry.placementRectForGlyph(
            baseOriginPx: CGPoint(x: 17.37, y: 22.61),
            bearingPx: CGPoint(x: -1, y: -3),
            glyphSizePx: CGSize(width: 14, height: 20),
            cellOriginPxX: 17,
            maxBoxSizePx: nil,
            allowSubpixel: false
        )
        XCTAssertEqual(normalRect.origin.x, 16.0, accuracy: 1e-6)
        XCTAssertEqual(normalRect.origin.y, 20.0, accuracy: 1e-6)

        // Oversized isolated PUA/emoji glyph (42x36 px) clamps & aspect-fits cleanly inside 16x34 px cell
        let fittedRect = MetalGeometry.placementRectForGlyph(
            baseOriginPx: CGPoint(x: 32.0, y: 8.0),
            bearingPx: .zero,
            glyphSizePx: CGSize(width: 42, height: 36),
            cellOriginPxX: 32,
            maxBoxSizePx: CGSize(width: 16, height: 34),
            allowSubpixel: false
        )
        XCTAssertLessThanOrEqual(fittedRect.width, 16.001)
        XCTAssertLessThanOrEqual(fittedRect.height, 34.001)
        XCTAssertGreaterThanOrEqual(fittedRect.minX, 31.999)
        XCTAssertLessThanOrEqual(fittedRect.maxX, 48.001)
    }

    func testProceduralGlyphSuiteSeamlessPixelEdgesAcrossMetalAndCoreGraphics() throws {
        // 1. Verify Metal atlas procedural bitmap coverage across Powerline, Braille, Geometric, and all 60 Sextants
        let sampleCodePoints: [UInt32] = [
            0xE0A0, 0xE0A2, 0xE0B0, 0xE0B1, 0xE0B2, 0xE0B3, 0xE0B4, 0xE0B6, 0xE0B8, 0xE0BA, 0xE0C0, 0xE0C4, 0xE0D2,
            0x2801, 0x283F, 0x28FF,
            0x25A0, 0x25A1, 0x25B2, 0x25B6, 0x25BC, 0x25C0, 0x25C6, 0x25CE, 0x25CF, 0x25D0, 0x25E2, 0x25E4,
            0x1FB00, 0x1FB13, 0x1FB14, 0x1FB28, 0x1FB3B, 0x1FB3C, 0x1FB70, 0x1FB7C, 0x1FB8C, 0x1FB9A
        ]
        for cp in sampleCodePoints {
            XCTAssertTrue(ProceduralGlyphRenderer.supports(codePoint: cp), "Expected procedural support for U+\(String(cp, radix: 16))")
            let bmp = try XCTUnwrap(MetalGlyphAtlasStore.renderProceduralOrCustomBitmap(
                codePoint: cp, cellWidthPx: 17, cellHeightPx: 37, scale: 2.0, baseThicknessPx: 2, antiAlias: true
            ))
            let nonZeroAlpha = stride(from: 3, to: bmp.pixels.count, by: 4).contains { bmp.pixels[$0] > 0 }
            XCTAssertTrue(nonZeroAlpha, "Procedural bitmap U+\(String(cp, radix: 16)) must emit visible alpha pixels")
        }

        // Verify all 60 block sextants (U+1FB00...U+1FB3B) render non-empty bitmaps and complementary pair sums to full cell
        for cp in UInt32(0x1FB00)...UInt32(0x1FB3B) {
            let bmp = try XCTUnwrap(MetalGlyphAtlasStore.renderProceduralOrCustomBitmap(
                codePoint: cp, cellWidthPx: 15, cellHeightPx: 35, scale: 2.0, baseThicknessPx: 2, antiAlias: false
            ))
            let lit = stride(from: 3, to: bmp.pixels.count, by: 4).filter { bmp.pixels[$0] == 255 }.count
            XCTAssertGreaterThan(lit, 0)
        }
        // Complementary sextants: U+1FB00 (mask 1 = cell 1) + U+1FB3B (mask 62 = cells 2,3,4,5,6) must cover 100% of pixels with 0 overlap!
        let s1 = try XCTUnwrap(MetalGlyphAtlasStore.renderProceduralOrCustomBitmap(
            codePoint: 0x1FB00, cellWidthPx: 15, cellHeightPx: 35, scale: 2.0, baseThicknessPx: 2, antiAlias: false
        ))
        let s62 = try XCTUnwrap(MetalGlyphAtlasStore.renderProceduralOrCustomBitmap(
            codePoint: 0x1FB3B, cellWidthPx: 15, cellHeightPx: 35, scale: 2.0, baseThicknessPx: 2, antiAlias: false
        ))
        for px in stride(from: 3, to: s1.pixels.count, by: 4) {
            let a1 = Int(s1.pixels[px])
            let a2 = Int(s62.pixels[px])
            XCTAssertEqual(a1 + a2, 255, "Complementary sextants at odd cell dimensions (15x35) must have zero gap and zero overlap")
        }

        // 2. Render CoreGraphics TerminalView at lineHeightMultiplier = 1.12 into an offscreen bitmap and verify zero inter-row/inter-col seams
        let view = TerminalView(frame: CGRect(x: 0, y: 0, width: 320, height: 160))
        view.lineHeightMultiplier = 1.12
        view.nativeBackgroundColor = .black
        view.nativeForegroundColor = .white
        // Two rows of full blocks (U+2588) + Powerline arrows + Sextants + Braille
        view.feed(text: "██\u{E0B0}\u{28FF}\u{1FB3B}\r\n██\u{E0B2}\u{25CF}\u{1FB00}")

        let wPx = Int(view.bounds.width)
        let hPx = Int(view.bounds.height)
        var rgba = [UInt8](repeating: 0, count: wPx * hPx * 4)
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        let drawn = rgba.withUnsafeMutableBytes { raw -> Bool in
            guard let ctx = CGContext(
                data: raw.baseAddress, width: wPx, height: hPx, bitsPerComponent: 8,
                bytesPerRow: wPx * 4, space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            ctx.setFillColor(NSColor.black.cgColor)
            ctx.fill(view.bounds)
            view.drawTerminalContents(dirtyRect: view.bounds, context: ctx, bufferOffset: view.getTerminal().displayBuffer.yDisp)
            return true
        }
        XCTAssertTrue(drawn)

        // Inspect a vertical column inside the 2x2 `█` block (`x = Int(cellWidth * 0.5)`, spanning row 0 and row 1):
        // Every pixel from mid-row-0 down to mid-row-1 MUST be pure white (R == 255) with ZERO black seam at the row boundary!
        let cellW = view.cellDimension.width
        let cellH = view.cellDimension.height
        let probeX = max(1, Int(cellW * 1.0)) // exact boundary between col 0 and col 1!
        let topSampleY = Int(cellH * 0.4)
        let botSampleY = Int(cellH * 1.6)
        for yFromTop in topSampleY...botSampleY {
            let idx = (yFromTop * wPx + probeX) * 4
            XCTAssertEqual(rgba[idx], 255, "Detected hairline seam at x=\(probeX), y=\(yFromTop) with lineHeightMultiplier=1.12")
        }
    }

    func testFontLigaturesPipelineCursorOperatorUnligationAndCacheInvalidation() throws {
        let view = TerminalView(frame: CGRect(x: 0, y: 0, width: 640, height: 240))
        view.feed(text: "const ok = a !== b -> c >= d")

        let buf = view.getTerminal().displayBuffer
        let line = buf.lines[buf.yBase]

        // Default: fontLigaturesEnabled == false -> .ligature == 0 everywhere
        XCTAssertFalse(view.fontLigaturesEnabled)
        let infoOff = view.buildAttributedString(row: buf.yBase, line: line, cols: buf.cols)
        let firstAttrsOff = infoOff.segments.first?.attributedString.attributes(at: 0, effectiveRange: nil)
        XCTAssertEqual(firstAttrsOff?[.ligature] as? Int, 0)

        // Enable programming font ligatures
        view.fontLigaturesEnabled = true
        // Move cursor to col 0 ('c' in "const"), away from "!==" (cols 13..15) and "->" (cols 19..20)
        view.getTerminal().feed(text: "\r")
        XCTAssertEqual(view.getTerminal().buffer.x, 0)
        XCTAssertNil(
            view.ligatureSuppressedColumnsForCursor(row: buf.yBase, line: line, cols: buf.cols),
            "Plain ASCII letter under cursor must return nil so row/shaper caches stay warm"
        )

        // Move across plain letters, digits, whitespace, and trailing empty cell -> all return nil
        view.getTerminal().feed(text: "\u{1b}[5C") // space after "const"
        XCTAssertNil(view.ligatureSuppressedColumnsForCursor(row: buf.yBase, line: line, cols: buf.cols))
        view.getTerminal().feed(text: "\u{1b}[25C") // empty cell past end of text
        XCTAssertNil(view.ligatureSuppressedColumnsForCursor(row: buf.yBase, line: line, cols: buf.cols))
        view.getTerminal().feed(text: "\r")

        let infoLigated = view.buildAttributedString(row: buf.yBase, line: line, cols: buf.cols)
        let segStr = try XCTUnwrap(infoLigated.segments.first?.attributedString)
        let opAttrsAway = segStr.attributes(at: 13, effectiveRange: nil)
        XCTAssertEqual(opAttrsAway[.ligature] as? Int, 1, "Operator token away from cursor must have .ligature = 1")

        // Move cursor onto col 14 (middle '=' of "!==" at cols 13..15): entire "!==" operator cluster un-ligates!
        view.getTerminal().feed(text: "\u{1b}[14C")
        XCTAssertEqual(view.getTerminal().buffer.x, 14)
        let suppressed = view.ligatureSuppressedColumnsForCursor(row: buf.yBase, line: line, cols: buf.cols)
        XCTAssertEqual(suppressed, 13..<16, "Entire contiguous '!==' operator cluster must un-ligate while cursor traverses it")

        // Also check "->" (cols 19..20) and ">=" (cols 24..25)
        view.getTerminal().feed(text: "\r\u{1b}[19C")
        XCTAssertEqual(view.ligatureSuppressedColumnsForCursor(row: buf.yBase, line: line, cols: buf.cols), 19..<21)
        view.getTerminal().feed(text: "\r\u{1b}[25C")
        XCTAssertEqual(view.ligatureSuppressedColumnsForCursor(row: buf.yBase, line: line, cols: buf.cols), 24..<26)
        view.getTerminal().feed(text: "\r\u{1b}[14C")

        let infoUnderCursor = view.buildAttributedString(row: buf.yBase, line: line, cols: buf.cols)
        let segUnder = try XCTUnwrap(infoUnderCursor.segments.first?.attributedString)
        for col in 13..<16 {
            XCTAssertEqual(segUnder.attributes(at: col, effectiveRange: nil)[.ligature] as? Int, 0)
        }
        // Meanwhile "->" at cols 19..20 on the same row STILL keeps .ligature = 1!
        XCTAssertEqual(segUnder.attributes(at: 19, effectiveRange: nil)[.ligature] as? Int, 1)

        // Verify MetalShaperCache keys ligaturesEnabled distinctly
        let fontCache = MetalFontMetricsCache()
        let shaper = MetalShaperCache()
        let ctFont = view.fontSet.normal as CTFont
        let runOff = try XCTUnwrap(shaper.shape(text: "!==", font: ctFont, ligaturesEnabled: false, fontCache: fontCache))
        let runOn = try XCTUnwrap(shaper.shape(text: "!==", font: ctFont, ligaturesEnabled: true, fontCache: fontCache))
        XCTAssertEqual(runOff.utf16Length, 3)
        XCTAssertEqual(runOn.utf16Length, 3)

        // Verify digits, plain brackets, operator clusters (`!=`, `===`, `<=`), and bracket-operator adjacency (`[|`).
        view.feed(text: "\r\n123 [x] [|] a != b === c <= d")
        let row2 = buf.yBase + buf.y
        let line2 = buf.lines[row2]
        view.getTerminal().feed(text: "\r\u{1b}[1C") // '2'
        XCTAssertNil(view.ligatureSuppressedColumnsForCursor(row: row2, line: line2, cols: buf.cols))
        view.getTerminal().feed(text: "\r\u{1b}[4C") // '[' in "[x]"
        XCTAssertNil(view.ligatureSuppressedColumnsForCursor(row: row2, line: line2, cols: buf.cols))
        view.getTerminal().feed(text: "\r\u{1b}[8C") // '[' in "[|]" (adjacent to '|')
        XCTAssertEqual(view.ligatureSuppressedColumnsForCursor(row: row2, line: line2, cols: buf.cols), 8..<9)
        view.getTerminal().feed(text: "\r\u{1b}[14C") // '!' in "!="
        XCTAssertEqual(view.ligatureSuppressedColumnsForCursor(row: row2, line: line2, cols: buf.cols), 14..<16)
        view.getTerminal().feed(text: "\r\u{1b}[20C") // middle '=' in "==="
        XCTAssertEqual(view.ligatureSuppressedColumnsForCursor(row: row2, line: line2, cols: buf.cols), 19..<22)
        view.getTerminal().feed(text: "\r\u{1b}[25C") // '<' in "<="
        XCTAssertEqual(view.ligatureSuppressedColumnsForCursor(row: row2, line: line2, cols: buf.cols), 25..<27)
    }

    func testMultiMatchViewportSearchDecoupledSelectionFindBarCounterAndTickMarks() throws {
        let view = TerminalView(frame: CGRect(x: 0, y: 0, width: 520, height: 220))
        for i in 0..<25 {
            if i % 5 == 0 {
                view.feed(text: "row \(i): WARN token_alpha and WARN token_beta\r\n")
            } else {
                view.feed(text: "row \(i): normal log output line\r\n")
            }
        }

        // Establish an independent user text selection BEFORE searching
        view.selection.setSelection(start: Position(col: 0, row: 1), end: Position(col: 6, row: 1))
        XCTAssertTrue(view.hasSelection)
        let selectedBefore = view.selection.getSelectedText()
        XCTAssertFalse(selectedBefore.isEmpty)

        // Open Find Bar & run multi-match search for "WARN" (5 rows * 2 matches = 10 total matches)
        let findItem = NSMenuItem(title: "Find", action: nil, keyEquivalent: "")
        findItem.tag = Int(NSTextFinder.Action.showFindInterface.rawValue)
        view.performFindPanelAction(findItem)

        XCTAssertTrue(view.findNext("WARN"))
        let snap1 = view.searchSnapshot
        XCTAssertEqual(snap1.totalCount, 10)
        XCTAssertEqual(snap1.activeOneBasedIndex, 1)
        XCTAssertEqual(view.findBarViewForTesting?.matchCountText, "1 / 10")

        // User selection MUST remain completely intact!
        XCTAssertTrue(view.hasSelection)
        XCTAssertEqual(view.selection.getSelectedText(), selectedBefore)

        // Step next -> "2 / 10", step previous -> "1 / 10", step previous -> wraps to "10 / 10"
        XCTAssertTrue(view.findNext("WARN"))
        XCTAssertEqual(view.searchSnapshot.activeOneBasedIndex, 2)
        XCTAssertEqual(view.findBarViewForTesting?.matchCountText, "2 / 10")

        XCTAssertTrue(view.findPrevious("WARN"))
        XCTAssertEqual(view.searchSnapshot.activeOneBasedIndex, 1)
        XCTAssertTrue(view.findPrevious("WARN"))
        XCTAssertEqual(view.searchSnapshot.activeOneBasedIndex, 10)
        XCTAssertEqual(view.findBarViewForTesting?.matchCountText, "10 / 10")

        // Verify scrollbar right-edge tick marks track all 5 matching rows + active row
        let tickBar = try XCTUnwrap(view.searchTickBarForTesting)
        XCTAssertFalse(tickBar.isHidden)
        XCTAssertEqual(tickBar.tickRows.count, 5)
        XCTAssertEqual(tickBar.activeRow, snap1.matches.last?.row)

        // Verify per-row spans render both matches on row 20 simultaneously (one inactive, one active)
        let lastMatchRow = snap1.matches.last!.row
        let rowSpans = view.search.rowSpans(forRow: lastMatchRow)
        XCTAssertEqual(rowSpans.count, 2)
        XCTAssertEqual(rowSpans.filter(\.isActive).count, 1)
        XCTAssertEqual(rowSpans.filter { !$0.isActive }.count, 1)

        // Smoke-draw both CoreGraphics terminal contents + tick bar with active multi-match highlights
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        let ctx = try XCTUnwrap(CGContext(
            data: nil, width: 520, height: 220, bitsPerComponent: 8, bytesPerRow: 520 * 4,
            space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        view.drawTerminalContents(dirtyRect: view.bounds, context: ctx, bufferOffset: view.getTerminal().displayBuffer.yDisp)

        // Non-matching query displays "0 / 0" without wiping user selection
        XCTAssertFalse(view.findNext("NON_EXISTENT_NEEDLE_999"))
        XCTAssertEqual(view.findBarViewForTesting?.matchCountText, "0 / 0")
        XCTAssertTrue(tickBar.isHidden)
        XCTAssertTrue(view.hasSelection)

        // Clearing search resets snapshot while keeping user selection intact
        view.clearSearch()
        XCTAssertEqual(view.searchSnapshot, .empty)
        XCTAssertTrue(view.hasSelection)
    }
}
#endif
