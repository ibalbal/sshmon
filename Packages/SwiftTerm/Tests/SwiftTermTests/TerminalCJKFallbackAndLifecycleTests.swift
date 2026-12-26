#if os(macOS)
import AppKit
import CoreGraphics
import CoreText
import Metal
import XCTest
@testable import SwiftTerm

final class TerminalCJKFallbackAndLifecycleTests: XCTestCase {
    private func shapeRuns(_ text: String, font: CTFont, ligatures: Bool = false) -> [(CTFont, [CGGlyph])] {
        let attrs: [CFString: Any] = [
            kCTFontAttributeName: font,
            kCTLigatureAttributeName: (ligatures ? 1 : 0) as CFNumber
        ]
        let attr = CFAttributedStringCreate(kCFAllocatorDefault, text as CFString, attrs as CFDictionary)!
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

    private func installedNerdFontFamily() -> String? {
        let available = Set(NSFontManager.shared.availableFontFamilies)
        let candidates = [
            "JetBrainsMono Nerd Font Mono",
            "Hack Nerd Font Mono",
            "MesloLGS Nerd Font",
            "MesloLGS NF",
            "Hack Nerd Font",
            "Symbols Nerd Font Mono"
        ]
        return candidates.first { available.contains($0) }
    }

    // MARK: - P2-4: Real Nerd Font PUA Priority & Ligature Preservation Across Styles

    func testRealNerdFontPrimaryAndCascadePUAPriorityWithStyledCJKFallback() throws {
        guard let nerdFamily = installedNerdFontFamily() else {
            throw XCTSkip("No Nerd Font family installed on this host")
        }
        let cache = TerminalFontCache()

        // 1. Nerd Font as primary font + CJK fallback.
        let nerdPrimary = TerminalFontDescription(
            familyName: nerdFamily,
            postScriptName: nil,
            pointSize: 13.0,
            fallbackFamilies: ["PingFang SC", "Apple Color Emoji"]
        )
        // 2. Menlo primary + Nerd Font BEFORE CJK in cascade (matches SSHTerminalAppearance fallback priority).
        let menloWithNerdCascade = TerminalFontDescription(
            familyName: "Menlo",
            postScriptName: "Menlo-Regular",
            pointSize: 13.0,
            fallbackFamilies: [nerdFamily, "PingFang SC", "Apple Color Emoji"]
        )

        let puaSample = "\u{F113}" // GitHub icon present in Nerd Fonts
        for (label, desc) in [("nerd-primary", nerdPrimary), ("menlo-nerd-cascade", menloWithNerdCascade)] {
            for (styleName, isBold, isItalic) in [
                ("regular", false, false),
                ("bold", true, false),
                ("italic", false, true),
                ("bold-italic", true, true)
            ] {
                let ctFont = cache.font(for: desc, isBold: isBold, isItalic: isItalic)

                let puaRuns = shapeRuns(puaSample, font: ctFont)
                let puaFont = try XCTUnwrap(puaRuns.first?.0)
                let puaFam = CTFontCopyFamilyName(puaFont) as String
                let puaPS = CTFontCopyPostScriptName(puaFont) as String
                XCTAssertEqual(puaFam, nerdFamily, "\(label)/\(styleName) PUA must prioritize Nerd Font over CJK/LastResort, got \(puaFam) (\(puaPS))")

                let cjkRuns = shapeRuns("中文", font: ctFont)
                let cjkFont = try XCTUnwrap(cjkRuns.first?.0)
                XCTAssertEqual(CTFontCopyFamilyName(cjkFont) as String, "PingFang SC")
                if isBold {
                    XCTAssertTrue(CTFontGetSymbolicTraits(cjkFont).contains(.traitBold), "\(label)/\(styleName) CJK must preserve bold weight")
                }

                let emojiRuns = shapeRuns("😀", font: ctFont)
                let emojiFont = try XCTUnwrap(emojiRuns.first?.0)
                XCTAssertEqual(CTFontCopyFamilyName(emojiFont) as String, "Apple Color Emoji")
            }
        }
    }

    func testLigaturesAndShaperCachePreservedAcrossStylesWithCascadeAttached() throws {
        let cache = TerminalFontCache()
        let shaper = TerminalCoreTextShaper()
        // Helvetica is built into macOS and forms a deterministic "fi" ligature across all 4 styles.
        let desc = TerminalFontDescription(
            familyName: "Helvetica",
            postScriptName: nil,
            pointSize: 13.0,
            fallbackFamilies: ["PingFang SC"]
        )

        for (styleName, isBold, isItalic) in [
            ("regular", false, false),
            ("bold", true, false),
            ("italic", false, true),
            ("bold-italic", true, true)
        ] {
            let ctFont = cache.font(for: desc, isBold: isBold, isItalic: isItalic)
            let ligOn = try XCTUnwrap(shaper.shape(text: "fi", font: ctFont, ligaturesEnabled: true, fontCache: cache))
            let ligOff = try XCTUnwrap(shaper.shape(text: "fi", font: ctFont, ligaturesEnabled: false, fontCache: cache))
            let onGlyphs = ligOn.runs.flatMap(\.glyphs)
            let offGlyphs = ligOff.runs.flatMap(\.glyphs)

            XCTAssertEqual(onGlyphs.count, 1, "Helvetica \(styleName) with cascade attached must preserve 'fi' ligature when enabled")
            XCTAssertEqual(offGlyphs.count, 2, "Helvetica \(styleName) must split 'fi' into 2 glyphs when ligatures disabled")
            XCTAssertNotEqual(onGlyphs, offGlyphs)

            // Confirm CJK cascade still works on the same styled font.
            let cjk = try XCTUnwrap(shaper.shape(text: "中文", font: ctFont, ligaturesEnabled: true, fontCache: cache))
            let cjkFont = try XCTUnwrap(cjk.runs.first?.font.ctFont)
            XCTAssertEqual(CTFontCopyFamilyName(cjkFont) as String, "PingFang SC")
            if isBold {
                XCTAssertTrue(CTFontGetSymbolicTraits(cjkFont).contains(.traitBold))
            }
        }
    }

    // MARK: - P2-3: Independent Lifecycle Release (Natural LRU, Ring, Atlas Reset, Overflow Reclaim, Device Rebuild)

    func testShaperNaturalRingEvictionReleasesTerminalGlyphFontWithoutReset() throws {
        let fontCache = TerminalFontCache()
        let shaper = TerminalCoreTextShaper(maxEntries: 64)
        weak var weakEvictedFont: TerminalGlyphFont?

        try autoreleasepool {
            let uniqueFont = CTFontCreateWithName("Menlo-Regular" as CFString, 15.25, nil)
            let shaped = try XCTUnwrap(shaper.shape(text: "target-0", font: uniqueFont, ligaturesEnabled: false, fontCache: fontCache))
            let runFont = try XCTUnwrap(shaped.runs.first?.font)
            weakEvictedFont = runFont
            XCTAssertNotNil(weakEvictedFont, "Expected non-nil TerminalGlyphFont before shaper ring eviction")
            // Release fontCache's interned reference so ONLY the shaper ring retains it.
            fontCache.reset()
        }
        XCTAssertNotNil(weakEvictedFont, "Shaper cache must still retain entry before 64-slot ring wraps")

        autoreleasepool {
            let fillerFont = CTFontCreateWithName("Menlo-Regular" as CFString, 13.0, nil)
            for idx in 0..<70 {
                _ = shaper.shape(text: "fill-\(idx)", font: fillerFont, ligaturesEnabled: false, fontCache: fontCache)
            }
        }
        XCTAssertNil(weakEvictedFont, "Natural 64-entry shaper ring wrap must evict and release old TerminalGlyphFont without reset()")
    }

    func testRowModelNaturalLRUEvictionDropsPreparedRowAndInvalidateReleasesFont() throws {
        let model = TerminalRowModel(maxCacheEntries: 2)
        let nsFont = NSFont.monospacedSystemFont(ofSize: 13.0, weight: .regular)
        var pres = TerminalRenderFixtureBuilder.makePresentation(cols: 12, rows: 1, scale: 2.0, layoutRevision: 1)
        pres.layout.font = TerminalFontDescription(
            familyName: nsFont.familyName ?? "Menlo",
            postScriptName: nsFont.fontName,
            pointSize: 13.0,
            fallbackFamilies: ["PingFang SC"]
        )

        weak var weakRowA: TerminalPreparedRow?
        weak var weakRowFont: TerminalGlyphFont?
        try autoreleasepool {
            let frameA = TerminalRenderFixtureBuilder.makeFrame(lines: ["中文A"], cols: 12, rows: 1, identityBase: 100)
            let sceneA = model.buildScene(frame: frameA, presentation: pres, sessionID: 1, bindingGeneration: 1, sceneRevision: 1)
            weakRowA = sceneA.rows[0].content
            let firstGlyph = try XCTUnwrap(sceneA.rows[0].content.glyphs.first)
            guard case .fontGlyph(let gf, _, _) = firstGlyph.key else {
                return XCTFail("Expected .fontGlyph in Row A")
            }
            weakRowFont = gf
            XCTAssertNotNil(weakRowA)
            XCTAssertNotNil(weakRowFont)
        }
        XCTAssertNotNil(weakRowA, "RowModel 2-entry LRU must retain Row A before eviction")
        XCTAssertNotNil(weakRowFont, "RowModel caches must retain TerminalGlyphFont before invalidation")

        // Insert 2 distinct rows -> naturally evicts Row A WITHOUT calling invalidateAll().
        autoreleasepool {
            let frameB = TerminalRenderFixtureBuilder.makeFrame(lines: ["中文B"], cols: 12, rows: 1, identityBase: 200)
            _ = model.buildScene(frame: frameB, presentation: pres, sessionID: 1, bindingGeneration: 1, sceneRevision: 2)
            let frameC = TerminalRenderFixtureBuilder.makeFrame(lines: ["中文C"], cols: 12, rows: 1, identityBase: 300)
            _ = model.buildScene(frame: frameC, presentation: pres, sessionID: 1, bindingGeneration: 1, sceneRevision: 3)
        }
        XCTAssertNil(weakRowA, "Natural LRU eviction must release evicted TerminalPreparedRow without invalidateAll()")

        // Explicit invalidateAll() releases remaining shaper/fontCache references to TerminalGlyphFont.
        model.invalidateAll()
        XCTAssertNil(weakRowFont, "invalidateAll() must release cached TerminalGlyphFont references")
    }

    func testAtlasNaturalResetOverflowReclaimAndDeviceInvalidationEachReleaseGlyphFonts() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("Metal device unavailable")
        }

        // 1. Natural primary-page reset releases cached TerminalGlyphFont without invalidate().
        do {
            let manager = try TerminalGlyphAtlasManager(device: device, initialSize: 256, maxSize: 256, maxPagesPerKind: 1)
            weak var weakResetFont: TerminalGlyphFont?
            autoreleasepool {
                let ct = CTFontCreateWithName("Menlo-Regular" as CFString, 14.5, nil)
                var ch: UniChar = 0x0041
                var gid: CGGlyph = 0
                XCTAssertTrue(CTFontGetGlyphsForCharacters(ct, &ch, &gid, 1))
                let wrapped = TerminalGlyphFont(ctFont: ct)
                weakResetFont = wrapped
                manager.beginPass()
                guard case .resolved = manager.resolve(.fontGlyph(font: wrapped, scaleMilli: 2000, glyphID: gid)) else {
                    return XCTFail("Expected primary page resolution")
                }
            }
            XCTAssertNotNil(weakResetFont, "Atlas page 0 must retain TerminalGlyphFont prior to reset")
            let resetsBefore = manager.resetCount
            for idx in 0..<6 {
                _ = manager.resolve(.procedural(
                    codePoint: 0x2588, cellWidthPx: 120 + idx, cellHeightPx: 120 + idx,
                    baseThicknessPx: 2, scaleMilli: 2000, antiAlias: false
                ))
            }
            XCTAssertGreaterThan(manager.resetCount, resetsBefore, "Expected natural primary-page reset")
            XCTAssertNil(weakResetFont, "Natural atlas primary-page reset must release evicted TerminalGlyphFont")
        }

        // 2. Overflow page reclaim on beginPass() releases overflow-page TerminalGlyphFont.
        do {
            let manager = try TerminalGlyphAtlasManager(device: device, initialSize: 256, maxSize: 256, maxPagesPerKind: 2)
            manager.beginPass()
            // Fill page 0 (4 x 120px), trigger 1 reset (+4 x 120px), then spill the 9th onto overflow page 1.
            for idx in 0..<9 {
                _ = manager.resolve(.procedural(
                    codePoint: 0x2588, cellWidthPx: 120 + idx, cellHeightPx: 120 + idx,
                    baseThicknessPx: 2, scaleMilli: 2000, antiAlias: false
                ))
            }
            XCTAssertEqual(manager.grayscalePageCount, 2, "Expected active overflow page 1")

            weak var weakOverflowFont: TerminalGlyphFont?
            autoreleasepool {
                let ct = CTFontCreateWithName("Menlo-Regular" as CFString, 15.75, nil)
                var ch: UniChar = 0x0042
                var gid: CGGlyph = 0
                XCTAssertTrue(CTFontGetGlyphsForCharacters(ct, &ch, &gid, 1))
                let wrapped = TerminalGlyphFont(ctFont: ct)
                weakOverflowFont = wrapped
                guard case .resolved(let entry) = manager.resolve(.fontGlyph(font: wrapped, scaleMilli: 2000, glyphID: gid)) else {
                    return XCTFail("Expected overflow page resolution")
                }
                XCTAssertEqual(entry.pageIndex, 1)
            }
            XCTAssertNotNil(weakOverflowFont, "Overflow page 1 must retain TerminalGlyphFont until next pass")
            manager.beginPass()
            XCTAssertEqual(manager.grayscalePageCount, 1)
            XCTAssertNil(weakOverflowFont, "beginPass() overflow page reclaim must release overflow TerminalGlyphFont")
        }

        // 3. Explicit device invalidation releases page 0 TerminalGlyphFont.
        do {
            let manager = try TerminalGlyphAtlasManager(device: device, initialSize: 256, maxSize: 256, maxPagesPerKind: 1)
            weak var weakDeviceFont: TerminalGlyphFont?
            autoreleasepool {
                let ct = CTFontCreateWithName("Menlo-Regular" as CFString, 16.25, nil)
                var ch: UniChar = 0x0043
                var gid: CGGlyph = 0
                XCTAssertTrue(CTFontGetGlyphsForCharacters(ct, &ch, &gid, 1))
                let wrapped = TerminalGlyphFont(ctFont: ct)
                weakDeviceFont = wrapped
                manager.beginPass()
                guard case .resolved = manager.resolve(.fontGlyph(font: wrapped, scaleMilli: 2000, glyphID: gid)) else {
                    return XCTFail("Expected resolution before device invalidation")
                }
            }
            XCTAssertNotNil(weakDeviceFont, "Atlas must retain TerminalGlyphFont before device invalidation")
            try manager.invalidate(newDevice: device)
            XCTAssertNil(weakDeviceFont, "invalidate(newDevice:) must release all cached TerminalGlyphFont keys")
        }
    }

    // MARK: - AI-TUI Byte Stream Slicing Invariance (DEC 2026 + Bold/Italic CJK + Box Drawing)

    func testAITUIByteStreamRandomSlicesMatchUnslicedGlyphKeys() {
        let stream =
            "\u{1b}[?2026h"
            + "┌──────────────────────────────┐\r\n"
            + "│ \u{1b}[1m● 任务进度：\u{1b}[0m\u{1b}[3m正在分析中文乱码\u{1b}[0m │\r\n"
            + "│ \u{1b}[1;3m重要提示：\u{1b}[0m测试 Mixed ASCII 123 │\r\n"
            + "│ 状态：🚀 全部通过 (100%)     │\r\n"
            + "└──────────────────────────────┘\r\n"
            + "\u{1b}[?2026l"

        var rngState: UInt64 = 0x5EED_C1A0_2026_1226
        var slices: [Int] = [1, 2, 1, 3, 2, 5, 1, 7]
        for _ in 0..<64 {
            rngState = rngState &* 6364136223846793005 &+ 1442695040888963407
            slices.append(Int((rngState >> 33) % 300) + 1)
        }

        func feedStream(_ text: String, into state: TerminalStateGuard, chunkSizes: [Int]? = nil) {
            var remaining = Array(text.utf8)[...]
            var chunkIdx = 0
            while !remaining.isEmpty {
                let slice: ArraySlice<UInt8>
                if let chunkSizes, !chunkSizes.isEmpty {
                    let n = max(1, chunkSizes[chunkIdx % chunkSizes.count])
                    chunkIdx += 1
                    slice = remaining.prefix(n)
                } else {
                    slice = remaining
                }
                var pending = slice
                while !pending.isEmpty {
                    let consumed = state.feed(pending)
                    guard consumed > 0 else { XCTFail("TerminalStateGuard.feed did not advance"); return }
                    pending = pending.dropFirst(consumed)
                }
                remaining = remaining.dropFirst(slice.count)
            }
        }

        let stateUnsliced = TerminalStateGuard(options: .init(cols: 44, rows: 8, scrollback: 50))
        feedStream(stream, into: stateUnsliced)
        let stateSliced = TerminalStateGuard(options: .init(cols: 44, rows: 8, scrollback: 50))
        feedStream(stream, into: stateSliced, chunkSizes: slices)

        var frameUnsliced = TerminalRenderFrame()
        var frameSliced = TerminalRenderFrame()
        XCTAssertTrue(TerminalRenderSource(state: stateUnsliced).copyFrame(into: &frameUnsliced))
        XCTAssertTrue(TerminalRenderSource(state: stateSliced).copyFrame(into: &frameSliced))

        let nsFont = NSFont.monospacedSystemFont(ofSize: 13.0, weight: .regular)
        var pres = TerminalRenderFixtureBuilder.makePresentation(cols: 44, rows: 8, scale: 2.0)
        pres.layout.font = TerminalFontDescription(
            familyName: nsFont.familyName ?? "Menlo",
            postScriptName: nsFont.fontName,
            pointSize: 13.0,
            lineHeightMultiplier: 1.15,
            fallbackFamilies: ["PingFang SC"]
        )

        let sceneUnsliced = TerminalRowModel().buildScene(
            frame: frameUnsliced, presentation: pres, sessionID: 1, bindingGeneration: 1, sceneRevision: 1
        )
        let sceneSliced = TerminalRowModel().buildScene(
            frame: frameSliced, presentation: pres, sessionID: 2, bindingGeneration: 1, sceneRevision: 1
        )

        XCTAssertEqual(sceneUnsliced.rows.count, sceneSliced.rows.count)
        var totalKeysCompared = 0
        for (r1, r2) in zip(sceneUnsliced.rows, sceneSliced.rows) {
            let keys1 = r1.content.glyphs.map(\.key)
            let keys2 = r2.content.glyphs.map(\.key)
            XCTAssertEqual(keys1, keys2, "Sliced AI-TUI stream must produce identical logical glyph keys on row \(r1.viewportRow)")
            totalKeysCompared += keys1.count
        }
        XCTAssertGreaterThan(totalKeysCompared, 40)
    }
}
#endif
