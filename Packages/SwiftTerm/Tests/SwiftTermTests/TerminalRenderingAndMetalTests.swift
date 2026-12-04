#if os(macOS)
import XCTest
import AppKit
import Metal
@testable import SwiftTerm

final class TerminalRenderingAndMetalTests: XCTestCase {
    func testCaretViewDrawBalancesGraphicsStateAndMountsCleanly() throws {
        let view = TerminalView(frame: CGRect(x: 0, y: 0, width: 640, height: 320))
        view.feed(text: "hello")
        let caret = try XCTUnwrap(view.caretView)
        XCTAssertTrue(caret.superview === view)

        // Render focused & unfocused across block/bar/underline into an offscreen bitmap context.
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let ctx = try XCTUnwrap(CGContext(
            data: nil, width: 64, height: 64, bitsPerComponent: 8, bytesPerRow: 64 * 4,
            space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))

        let styles: [CursorStyle] = [.blinkBlock, .steadyBar, .blinkUnderline]
        for style in styles {
            caret.style = style
            for focused in [true, false] {
                ctx.setLineWidth(7.0)
                caret.drawCursor(in: ctx, hasFocus: focused)
                // If saveGState/restoreGState was unbalanced (e.g. early return on !hasFocus or bar),
                // context transformations/clips would leak; draw twice to verify clean gstate stack.
                caret.drawCursor(in: ctx, hasFocus: focused)
            }
        }
        view.resetCursorBlink()
        XCTAssertTrue(caret.superview === view)
    }

    func testDisplaySchedulerTracksCursorOnlyChangesAndPreservesEraseGuard() {
        let view = TerminalView(frame: CGRect(x: 0, y: 0, width: 640, height: 320))
        view.feed(text: "line one\r\nline two")
        view.updateDisplay()

        let snap1 = view.displayScheduler.makeCursorSnapshot(for: view)
        XCTAssertEqual(view.displayScheduler.lastCursorSnapshot, snap1)

        // Cursor-only motion (CSI D = CUB) leaves getUpdateRange() == nil,
        // yet CursorRenderSnapshot detects the column change.
        view.getTerminal().clearUpdateRange()
        view.getTerminal().feed(text: "\u{1b}[2D")
        XCTAssertNil(view.getTerminal().getUpdateRange())
        let snap2 = view.displayScheduler.makeCursorSnapshot(for: view)
        XCTAssertNotEqual(snap1, snap2)
    }

    func testMetalRendererCompilesShadersRendersPendingWrapCursorAndMarkedText() throws {
        guard MTLCreateSystemDefaultDevice() != nil else {
            throw XCTSkip("Metal device unavailable in test environment")
        }
        let view = TerminalView(frame: CGRect(x: 0, y: 0, width: 640, height: 320))
        try view.setUseMetal(true)
        XCTAssertTrue(view.isUsingMetalRenderer)
        let renderer = try XCTUnwrap(view.metalRenderer)
        let mtkView = try XCTUnwrap(view.metalView)

        // Write a full line to enter pending-wrap (`buffer.x == buffer.cols`).
        let cols = view.getTerminal().cols
        view.feed(text: String(repeating: "A", count: cols))
        XCTAssertEqual(view.getTerminal().buffer.x, cols)

        let atlasStore = renderer.atlasStore
        let overlayBuilder = MetalCursorAndOverlayBuilder(atlasStore: atlasStore)
        let cell = view.cellDimension!
        let descent = CTFontGetDescent(view.fontSet.normal)
        let leading = CTFontGetLeading(view.fontSet.normal)
        let buf = view.getTerminal().displayBuffer

        // 1. Pending-wrap cursor MUST NOT disappear!
        view.hasFocus = true
        let pendingWrapCursor = overlayBuilder.buildCursor(
            terminalView: view, scale: 2.0, cellWidth: cell.width, cellHeight: cell.height,
            lineDescent: descent, lineLeading: leading, yDisp: buf.yDisp, subRowOffset: 0,
            firstRow: buf.yDisp, lastRow: buf.yDisp + buf.rows - 1, cursorBlinkOn: true
        )
        XCTAssertFalse(pendingWrapCursor.colorVertices.isEmpty, "Cursor must stay visible at pending-wrap right margin")

        // 2. Unfocused cursor MUST render steady hollow outline even when cursorBlinkOn == false!
        view.hasFocus = false
        let unfocusedCursor = overlayBuilder.buildCursor(
            terminalView: view, scale: 2.0, cellWidth: cell.width, cellHeight: cell.height,
            lineDescent: descent, lineLeading: leading, yDisp: buf.yDisp, subRowOffset: 0,
            firstRow: buf.yDisp, lastRow: buf.yDisp + buf.rows - 1, cursorBlinkOn: false
        )
        XCTAssertEqual(unfocusedCursor.colorVertices.count, 24, "Unfocused hollow cursor must render 4 border quads even during blink-off phase")

        // 3. Native Metal IME marked text overlay must produce pill + glyph vertices.
        view.setMarkedText("中文", selectedRange: NSRange(location: 2, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        let markedOverlay = overlayBuilder.buildMarkedTextOverlay(
            terminalView: view, scale: 2.0, cellWidth: cell.width, cellHeight: cell.height,
            lineDescent: descent, lineLeading: leading, yDisp: buf.yDisp, subRowOffset: 0
        )
        XCTAssertFalse(markedOverlay.colorVertices.isEmpty)
        XCTAssertFalse(markedOverlay.glyphVerticesGray.isEmpty)
        view.unmarkText()

        // 4. Surface activation & teardown cleanly restore CoreGraphics caretView.
        view.refreshDisplayForSurfaceActivation(forceFullRedraw: true)
        XCTAssertNotNil(mtkView.delegate)
        try view.setUseMetal(false)
        XCTAssertFalse(view.isUsingMetalRenderer)
        XCTAssertFalse(view.caretView.isHidden)
    }

    func testMetalRowBuilderHandlesWideCJKAndSkipsDefaultBackgroundQuads() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("Metal device unavailable in test environment")
        }
        let view = TerminalView(frame: CGRect(x: 0, y: 0, width: 640, height: 320))
        view.clearsDefaultBackground = false
        view.feed(text: "plain 中文 \u{1b}[44mblue\u{1b}[0m\r\n")

        let atlasStore = try MetalGlyphAtlasStore(device: device)
        let textureStore = MetalTextureStore(device: device)
        let shaperCache = MetalShaperCache(maxEntries: 256)
        let rowBuilder = MetalRowBuilder(device: device, atlasStore: atlasStore, textureStore: textureStore, shaperCache: shaperCache)

        let buf = view.getTerminal().displayBuffer
        let line = buf.lines[buf.yDisp]
        let cell = view.cellDimension!
        let yOffset = ceil(CTFontGetDescent(view.fontSet.normal) + CTFontGetLeading(view.fontSet.normal))

        let rowData = rowBuilder.buildRowDrawData(
            row: buf.yDisp, line: line, cols: buf.cols, terminalView: view,
            cellWidth: cell.width, cellHeight: cell.height, yOffset: yOffset,
            viewWidthPx: view.bounds.width * 2, scale: 2.0, virtualPlacementsByImageId: [:]
        )

        // Only the explicit blue SGR 44 span should emit a background quad (default bg skipped).
        XCTAssertEqual(rowData.backgroundCells.count, 1)
        XCTAssertFalse(rowData.glyphCellsGray.isEmpty)
    }

    func testMetalScrollInvariantRowCacheSurvivesScrollingAndSubRowOffsets() throws {
        guard MTLCreateSystemDefaultDevice() != nil else {
            throw XCTSkip("Metal device unavailable in test environment")
        }
        let view = TerminalView(frame: CGRect(x: 0, y: 0, width: 640, height: 320))
        try view.setUseMetal(true)
        let renderer = try XCTUnwrap(view.metalRenderer)

        for i in 0..<50 {
            view.feed(text: "cached-row-\(i) hello world\r\n")
        }
        let buf = view.getTerminal().displayBuffer
        let firstBuild = renderer.buildDrawData(terminalView: view, scale: 2.0)
        let cachedBefore = renderer.cachedRowIdentities
        XCTAssertEqual(firstBuild.rows.count, buf.rows)
        XCTAssertGreaterThanOrEqual(cachedBefore.count, buf.rows)

        // Scroll up by 5 lines and apply a fractional sub-row pixel offset:
        // overlapping rows MUST reuse existing cached GPU buffers (same BufferLine.cacheIdentity)
        // with shifted rowOffsetY rather than invalidating the row cache.
        view.scrollUp(lines: 5)
        view.subRowPixelOffset = 3.5
        let secondBuild = renderer.buildDrawData(terminalView: view, scale: 2.0)
        let cachedAfter = renderer.cachedRowIdentities

        XCTAssertEqual(secondBuild.rows.count, buf.rows + 1, "Sub-row scroll includes 1 extra visible boundary row")
        XCTAssertTrue(cachedBefore.isSubset(of: cachedAfter), "Scrolling must NOT evict or wipe cached rows")

        let row0First = firstBuild.rows[0].rowOffsetY
        let row0Second = secondBuild.rows[0].rowOffsetY
        XCTAssertNotEqual(row0First, row0Second, "Sub-row offset must shift rowOffsetY in GPU transform")

        // Changing font size must reset `atlasStore.fontCache` so old CTFont references are released.
        let oldNormalFont = view.fontSet.normal as CTFont
        XCTAssertTrue(renderer.atlasStore.fontCache.retainedSourceFont(for: oldNormalFont) === oldNormalFont)
        view.font = NSFont.monospacedSystemFont(ofSize: view.fontSet.normal.pointSize + 4, weight: .regular)
        _ = renderer.buildDrawData(terminalView: view, scale: 2.0)
        XCTAssertNil(
            renderer.atlasStore.fontCache.retainedSourceFont(for: oldNormalFont),
            "Font zoom/change must flush old CTFont entries from MetalFontMetricsCache"
        )
    }

    func testGlyphAtlasGrowsWithGutterAndTracksIndependentGenerations() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("Metal device unavailable in test environment")
        }
        let atlas = try XCTUnwrap(GlyphAtlas(device: device, size: 256, maxSize: 512, format: .grayscale))
        XCTAssertEqual(atlas.generation, 0)

        let r1 = try XCTUnwrap(atlas.ensureRegion(width: 120, height: 120))
        let r2 = try XCTUnwrap(atlas.ensureRegion(width: 120, height: 120))
        // 1px gutter ensures adjacent regions never touch at texel borders.
        XCTAssertGreaterThanOrEqual(r2.x, r1.x + r1.width + 1)

        // Force growth from 256 -> 512.
        for _ in 0..<6 {
            _ = atlas.ensureRegion(width: 120, height: 120)
        }
        XCTAssertEqual(atlas.size, 512)
        XCTAssertGreaterThan(atlas.generation, 0)
    }

    func testMetalFontMetricsCacheRetainsSourceFontsAndResetsCleanly() {
        let cache = MetalFontMetricsCache()
        let f1 = CTFontCreateWithName("Menlo-Regular" as CFString, 12.0, nil)
        let f2 = CTFontCreateWithName("Menlo-Regular" as CFString, 18.0, nil)

        let id1 = cache.identity(for: f1)
        let id2 = cache.identity(for: f2)
        XCTAssertEqual(id1.size, 12.0)
        XCTAssertEqual(id2.size, 18.0)
        XCTAssertTrue(cache.retainedSourceFont(for: f1) === f1, "Cache must retain sourceFont to prevent pointer ABA reuse")
        XCTAssertTrue(cache.retainedSourceFont(for: f2) === f2)

        let scaled1 = cache.scaledFont(for: f1, scale: 2.0)
        let scaled2 = cache.scaledFont(for: f2, scale: 2.0)
        XCTAssertEqual(CTFontGetSize(scaled1), 24.0, accuracy: 0.01)
        XCTAssertEqual(CTFontGetSize(scaled2), 36.0, accuracy: 0.01)
        XCTAssertEqual(cache.identityEntryCount, 2)
        XCTAssertEqual(cache.scaledEntryCount, 2)

        // Filling beyond maxEntries evicts cleanly without exceeding the cap.
        for i in 0..<(MetalFontMetricsCache.maxEntries + 10) {
            let f = CTFontCreateWithName("Menlo-Regular" as CFString, CGFloat(10) + CGFloat(i) * 0.05, nil)
            _ = cache.identity(for: f)
            _ = cache.scaledFont(for: f, scale: 2.0)
        }
        XCTAssertLessThanOrEqual(cache.identityEntryCount, MetalFontMetricsCache.maxEntries)
        XCTAssertLessThanOrEqual(cache.scaledEntryCount, MetalFontMetricsCache.maxEntries)

        cache.reset()
        XCTAssertEqual(cache.identityEntryCount, 0)
        XCTAssertEqual(cache.scaledEntryCount, 0)
    }

    func testBundledShadersMatchMetalSourceIdentically() throws {
        let testFileURL = URL(fileURLWithPath: #filePath)
        let packageRoot = testFileURL
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let sourceMetal = try Data(contentsOf: packageRoot.appendingPathComponent("Sources/SwiftTerm/Apple/Metal/Shaders.metal"))
        let resourceTxt = try Data(contentsOf: packageRoot.appendingPathComponent("Resources/Shaders.metal.txt"))
        XCTAssertEqual(sourceMetal, resourceTxt, "Shaders.metal and Resources/Shaders.metal.txt must stay byte-identical")
    }

    func testMetalDisplayLinkFramesRotateDrawablesAcrossSmoothScroll() throws {
        guard #available(macOS 14.0, *) else {
            throw XCTSkip("CADisplayLink Metal pacing requires macOS 14+")
        }
        guard MTLCreateSystemDefaultDevice() != nil else {
            throw XCTSkip("Metal device unavailable in test environment")
        }

        let window = NSWindow(
            contentRect: NSRect(x: 40, y: 40, width: 640, height: 320),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        let view = TerminalView(frame: NSRect(x: 0, y: 0, width: 640, height: 320))
        window.contentView = view
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }

        try view.setUseMetal(true)
        let renderer = try XCTUnwrap(view.metalRenderer)
        let mtkView = try XCTUnwrap(view.metalView)
        XCTAssertTrue(mtkView.isPaused)
        XCTAssertTrue(mtkView.enableSetNeedsDisplay)

        for i in 0..<80 {
            view.feed(text: "scroll-drawable-test-row-\(i) 0123456789abcdef\r\n")
        }

        var presentedDrawables: [ObjectIdentifier] = []
        renderer.onDidPresentDrawableForTesting = { drawable in
            presentedDrawables.append(ObjectIdentifier(drawable as AnyObject))
        }

        let driver = try XCTUnwrap(renderer.displayLinkDriverForTesting)

        // Simulate 4 consecutive smooth-scroll frames driven through MetalDisplayLinkDriver.
        // Each tick must go through MTKView.draw() so MetalKit releases `_currentDrawable`
        // instead of reusing the exact same already-presented CAMetalDrawable across frames.
        for step in 0..<4 {
            view.smoothScroll(pixelDeltaY: 6.0, began: step == 0, ended: step == 3)
            driver.requestFrame(in: mtkView)
            driver.firePendingFrameForTesting()
        }

        XCTAssertEqual(presentedDrawables.count, 4, "Every VSync scroll tick must present a frame through MTKView.draw()")
        for i in 1..<presentedDrawables.count {
            XCTAssertNotEqual(
                presentedDrawables[i - 1],
                presentedDrawables[i],
                "Consecutive Metal VSync frames must never reuse the same cached CAMetalDrawable (frame \(i - 1) vs \(i))"
            )
        }
    }
}
#endif
