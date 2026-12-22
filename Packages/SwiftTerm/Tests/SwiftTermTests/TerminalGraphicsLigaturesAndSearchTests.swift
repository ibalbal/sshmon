#if os(macOS)
import AppKit
import CoreGraphics
import CoreText
import XCTest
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
        XCTAssertEqual(MemoryLayout<TerminalGPUGlyphVertex>.stride, TerminalGPUGlyphVertex.expectedStride)
        XCTAssertEqual(MemoryLayout<TerminalGPUTextCell>.stride, TerminalGPUTextCell.expectedStride)
        XCTAssertEqual(MemoryLayout<TerminalGPUColorCell>.stride, TerminalGPUColorCell.expectedStride)
        XCTAssertEqual(MetalPipelineSet.preferredColorPixelFormat, .bgra8Unorm_srgb)

        // Verify Ghostty/Kitty-style luminance-aware stem correction:
        let lightOnDarkAlpha = MetalColorSpace.stemCorrectedLinearAlpha(coverage: 0.5, fgLuminance: 1.0, bgLuminance: 0.01)
        XCTAssertGreaterThan(lightOnDarkAlpha, 0.20)
        XCTAssertLessThan(lightOnDarkAlpha, 0.42)

        let darkOnLightAlpha = MetalColorSpace.stemCorrectedLinearAlpha(coverage: 0.5, fgLuminance: 0.04, bgLuminance: 0.88)
        let blendedLinearY = 0.88 + (0.04 - 0.88) * darkOnLightAlpha
        let encodedSrgb = MetalColorSpace.linearToSrgb(blendedLinearY)
        XCTAssertGreaterThan(encodedSrgb, 0.55, "Dark-on-light mid-coverage edge must remain crisp (>0.55 sRGB), never muddy")

        // Monotonicity & boundary exactness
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
        let normalResolved = TerminalResolvedGlyph(
            pageIndex: 0, isColor: false, isProcedural: false,
            region: AtlasRegion(x: 0, y: 0, width: 14, height: 20),
            atlasSize: 256, atlasGeneration: 1, width: 14, height: 20, bearingX: -1, bearingY: -3
        )
        let normalGlyph = TerminalPreparedGlyph(
            key: .fontGlyph(fontPostScriptName: "Menlo-Regular", scaledPointSizeMilli: 26_000, glyphID: glyph, isColorHint: false),
            originX: 17.37, originY: 22.61, color: .white, allowSubpixel: false
        )
        let normalQuad = try XCTUnwrap(TerminalGlyphPlacementGeometry.compute(for: normalGlyph, resolved: normalResolved, cellHeightPx: 34))
        XCTAssertEqual(normalQuad.x0, 16.0, accuracy: 1e-4)
        XCTAssertEqual(normalQuad.y0, 20.0, accuracy: 1e-4)

        // Oversized isolated PUA/emoji glyph (42x36 px) clamps & aspect-fits cleanly inside 16x34 px cell
        let largeResolved = TerminalResolvedGlyph(
            pageIndex: 0, isColor: false, isProcedural: false,
            region: AtlasRegion(x: 0, y: 0, width: 42, height: 36),
            atlasSize: 256, atlasGeneration: 1, width: 42, height: 36, bearingX: 0, bearingY: 0
        )
        let fittedGlyph = TerminalPreparedGlyph(
            key: .fontGlyph(fontPostScriptName: "Menlo-Regular", scaledPointSizeMilli: 26_000, glyphID: glyph, isColorHint: false),
            originX: 32.0, originY: 8.0, color: .white,
            fitBox: TerminalGPUClipRect(minX: 32, minY: 0, maxX: 48, maxY: 34),
            allowSubpixel: false
        )
        let fittedQuad = try XCTUnwrap(TerminalGlyphPlacementGeometry.compute(for: fittedGlyph, resolved: largeResolved, cellHeightPx: 34))
        XCTAssertLessThanOrEqual(fittedQuad.x1 - fittedQuad.x0, 16.001)
        XCTAssertLessThanOrEqual(fittedQuad.y1 - fittedQuad.y0, 34.001)
        XCTAssertGreaterThanOrEqual(fittedQuad.x0, 31.999)
        XCTAssertLessThanOrEqual(fittedQuad.x1, 48.001)
    }

    func testProceduralGlyphSuiteSeamlessPixelEdgesAndComplementarySextants() throws {
        // Verify shared procedural mask rasterizer across Powerline, Braille, Geometric, and all 60 Sextants
        let sampleCodePoints: [UInt32] = [
            0xE0A0, 0xE0A2, 0xE0B0, 0xE0B1, 0xE0B2, 0xE0B3, 0xE0B4, 0xE0B6, 0xE0B8, 0xE0BA, 0xE0C0, 0xE0C4, 0xE0D2,
            0x2801, 0x283F, 0x28FF,
            0x25A0, 0x25A1, 0x25B2, 0x25B6, 0x25BC, 0x25C0, 0x25C6, 0x25CE, 0x25CF, 0x25D0, 0x25E2, 0x25E4,
            0x1FB00, 0x1FB13, 0x1FB14, 0x1FB28, 0x1FB3B, 0x1FB3C, 0x1FB70, 0x1FB7C, 0x1FB8C, 0x1FB9A
        ]
        for cp in sampleCodePoints {
            XCTAssertTrue(ProceduralGlyphRenderer.supports(codePoint: cp), "Expected procedural support for U+\(String(cp, radix: 16))")
            let pixels = try XCTUnwrap(ProceduralGlyphRenderer.rasterizeProceduralMask(
                codePoint: cp, cellWidthPx: 17, cellHeightPx: 37, scale: 2.0, baseThicknessPx: 2, antiAlias: true
            ))
            let nonZeroAlpha = stride(from: 3, to: pixels.count, by: 4).contains { pixels[$0] > 0 }
            XCTAssertTrue(nonZeroAlpha, "Procedural bitmap U+\(String(cp, radix: 16)) must emit visible alpha pixels")
        }

        // Verify all 60 block sextants (U+1FB00...U+1FB3B) render non-empty masks and complementary pair sums to full cell
        for cp in UInt32(0x1FB00)...UInt32(0x1FB3B) {
            let pixels = try XCTUnwrap(ProceduralGlyphRenderer.rasterizeProceduralMask(
                codePoint: cp, cellWidthPx: 15, cellHeightPx: 35, scale: 2.0, baseThicknessPx: 2, antiAlias: false
            ))
            let lit = stride(from: 3, to: pixels.count, by: 4).filter { pixels[$0] == 255 }.count
            XCTAssertGreaterThan(lit, 0)
        }
        // Complementary sextants: U+1FB00 (mask 1) + U+1FB3B (mask 62) cover 100% of pixels with 0 overlap!
        let s1 = try XCTUnwrap(ProceduralGlyphRenderer.rasterizeProceduralMask(
            codePoint: 0x1FB00, cellWidthPx: 15, cellHeightPx: 35, scale: 2.0, baseThicknessPx: 2, antiAlias: false
        ))
        let s62 = try XCTUnwrap(ProceduralGlyphRenderer.rasterizeProceduralMask(
            codePoint: 0x1FB3B, cellWidthPx: 15, cellHeightPx: 35, scale: 2.0, baseThicknessPx: 2, antiAlias: false
        ))
        for px in stride(from: 3, to: s1.count, by: 4) {
            XCTAssertEqual(Int(s1[px]) + Int(s62[px]), 255, "Complementary sextants at odd cell dimensions (15x35) must have zero gap and zero overlap")
        }
    }

    private func feed(_ text: String, into state: TerminalStateGuard) {
        var input = Array(text.utf8)[...]
        while !input.isEmpty {
            let consumed = state.feed(input)
            guard consumed > 0 else { return XCTFail("Slice did not advance") }
            input = input.dropFirst(consumed)
        }
    }

    private func captureMatches(
        _ needle: String,
        in state: TerminalStateGuard
    ) -> (ranges: [TerminalHighlightRange], identity: TerminalSearchSnapshotIdentity) {
        state.readContent { terminal in
            var ranges: [TerminalHighlightRange] = []
            var anchors: [TerminalSearchRowAnchor] = []
            let totalRows = terminal.buffer.lines.count
            let header = terminal.sessionRow(at: 0)
            for row in 0..<totalRows {
                guard let line = terminal.buffer.lines.existingLine(at: row) else { continue }
                let text = line.translateToString(trimRight: true)
                let ns = text as NSString
                var cursor = 0
                while cursor < ns.length {
                    let found = ns.range(
                        of: needle,
                        options: [],
                        range: NSRange(location: cursor, length: ns.length - cursor)
                    )
                    guard found.location != NSNotFound, found.length > 0 else { break }
                    ranges.append(TerminalHighlightRange(
                        startRow: row,
                        startCol: found.location,
                        endRow: row,
                        endCol: found.location + found.length
                    ))
                    if anchors.last?.localRow != row, let anchor = terminal.searchRowAnchor(at: row) {
                        anchors.append(anchor)
                    }
                    cursor = found.location + found.length
                }
            }
            let identity = TerminalSearchSnapshotIdentity(
                bufferGeneration: header?.bufferGeneration ?? 0,
                reflowGeneration: header?.reflowGeneration ?? 0,
                historyTrimBaseline: header?.historyTrimBaseline ?? terminal.buffer.linesTop,
                rowAnchors: anchors
            )
            return (ranges, identity)
        }
    }

    private func makeSummary(from outcome: TerminalSearchCommitOutcome) -> TerminalSearchSummary {
        let status: TerminalSearchStatus = switch outcome.status {
        case .ready: .ready
        case .noMatches: .noMatches
        case .cleared: .cleared
        case .invalidRegex: .invalidRegex
        case .superseded: .superseded
        case .stale: .stale
        }
        return TerminalSearchSummary(
            generation: outcome.generation,
            matchCount: outcome.matchCount,
            currentIndex: outcome.currentIndex,
            truncated: outcome.truncated,
            status: status,
            matchRows: outcome.matchRows,
            totalRows: outcome.totalRows
        )
    }

    @MainActor
    func testMultiMatchViewportSearchDecoupledSelectionFindBarCounterAndTickMarks() throws {
        let state = TerminalStateGuard(options: .init(cols: 60, rows: 10, scrollback: 200))
        let source = TerminalRenderSource(state: state)
        let view = MacTerminalSurfaceView(frame: NSRect(x: 0, y: 0, width: 520, height: 220))
        view.bind(to: source)
        defer { view.unbind() }

        for i in 0..<25 {
            if i % 5 == 0 {
                feed("line-\(i) WARN first WARN second\r\n", into: state)
            } else {
                feed("line-\(i) normal output\r\n", into: state)
            }
        }

        // Establish an independent user text selection BEFORE searching.
        let userSelection = TerminalSelectionRange(startRow: 1, startCol: 0, endRow: 1, endCol: 6)
        state.setSelection(userSelection)
        XCTAssertEqual(state.selectionSnapshot(), userSelection)

        view.showFindBar(focusField: false)
        let findBar = try XCTUnwrap(view.findBarView)

        let captured = captureMatches("WARN", in: state)
        XCTAssertEqual(captured.ranges.count, 10)
        let g1 = state.allocateSearchGeneration()
        let commit1 = state.commitSearch(
            .matches(ranges: captured.ranges, truncated: false, identity: captured.identity),
            generation: g1
        )
        let summary1 = makeSummary(from: commit1)
        view.updateSearchSummary(summary1)
        XCTAssertEqual(summary1.matchCount, 10)
        XCTAssertEqual(summary1.currentIndex, 0)
        XCTAssertEqual(summary1.matchRows, [0, 0, 5, 5, 10, 10, 15, 15, 20, 20])
        XCTAssertEqual(findBar.matchCountText, "1 / 10")

        // User selection MUST remain completely intact!
        XCTAssertEqual(state.selectionSnapshot(), userSelection)

        // Step next -> "2 / 10", step previous -> "1 / 10", step previous -> wraps to "10 / 10".
        let stepNext = makeSummary(from: state.navigateSearch(.next, generation: g1))
        view.updateSearchSummary(stepNext)
        XCTAssertEqual(stepNext.currentIndex, 1)
        XCTAssertEqual(findBar.matchCountText, "2 / 10")

        let stepPrev1 = makeSummary(from: state.navigateSearch(.previous, generation: g1))
        view.updateSearchSummary(stepPrev1)
        XCTAssertEqual(stepPrev1.currentIndex, 0)
        XCTAssertEqual(findBar.matchCountText, "1 / 10")

        let stepPrevWrap = makeSummary(from: state.navigateSearch(.previous, generation: g1))
        view.updateSearchSummary(stepPrevWrap)
        XCTAssertEqual(stepPrevWrap.currentIndex, 9)
        XCTAssertEqual(findBar.matchCountText, "10 / 10")

        // Verify scrollbar right-edge tick marks track all 5 matching rows + active row.
        let tickBar = try XCTUnwrap(view.searchTickBarView)
        XCTAssertFalse(tickBar.isHidden)
        XCTAssertEqual(tickBar.tickRows.count, 5)
        XCTAssertEqual(tickBar.tickRows, [0, 5, 10, 15, 20])
        XCTAssertEqual(tickBar.activeRow, summary1.matchRows.last)
        XCTAssertGreaterThanOrEqual(tickBar.totalRows, 25)

        // Verify per-row frame highlights expose both matches on row 20 simultaneously (one inactive, one active).
        let lastMatchRow = try XCTUnwrap(summary1.matchRows.last)
        var frame = TerminalRenderFrame()
        XCTAssertTrue(source.copyFrame(into: &frame))
        let row20Highlights = frame.searchHighlights.filter { $0.startRow == lastMatchRow }
        XCTAssertEqual(row20Highlights.count, 2)
        XCTAssertEqual(frame.currentSearchHighlight, row20Highlights.last)

        // Verify tick bar renders non-empty pixels into an offscreen graphics context.
        tickBar.frame = NSRect(x: 0, y: 0, width: 8, height: 220)
        var bitmapBytes = [UInt8](repeating: 0, count: 8 * 220 * 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let cgContext = try XCTUnwrap(CGContext(
            data: &bitmapBytes,
            width: 8,
            height: 220,
            bitsPerComponent: 8,
            bytesPerRow: 8 * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        let previousCtx = NSGraphicsContext.current
        NSGraphicsContext.current = NSGraphicsContext(cgContext: cgContext, flipped: true)
        tickBar.draw(tickBar.bounds)
        NSGraphicsContext.current = previousCtx
        let litPixels = stride(from: 3, to: bitmapBytes.count, by: 4).filter { bitmapBytes[$0] > 0 }.count
        XCTAssertGreaterThan(litPixels, 0, "Tick bar must draw visible match markers")

        // Non-matching query displays "0 / 0", hides tick bar, and preserves user selection.
        let g2 = state.allocateSearchGeneration()
        let noMatch = makeSummary(from: state.commitSearch(.noMatches, generation: g2))
        view.updateSearchSummary(noMatch)
        XCTAssertEqual(findBar.matchCountText, "0 / 0")
        XCTAssertTrue(tickBar.isHidden)
        XCTAssertTrue(tickBar.tickRows.isEmpty)
        XCTAssertNil(tickBar.activeRow)
        XCTAssertEqual(state.selectionSnapshot(), userSelection)

        // Clearing search resets summary while keeping user selection intact.
        let g3 = state.allocateSearchGeneration()
        let cleared = makeSummary(from: state.commitSearch(.cleared, generation: g3))
        view.updateSearchSummary(cleared)
        XCTAssertEqual(findBar.matchCountText, "")
        XCTAssertTrue(tickBar.isHidden)
        XCTAssertEqual(state.selectionSnapshot(), userSelection)
    }
}
#endif
