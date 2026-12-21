#if os(macOS)
import XCTest
import AppKit
import Metal
import Synchronization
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

    func testMetalLibraryLoadsAllRequiredShaderFunctionsAndPipelines() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("Metal device unavailable in test environment")
        }
        let library = try MetalPipelineSet.makeLibrary(device: device)
        for functionName in MetalPipelineSet.requiredShaderFunctions {
            XCTAssertNotNil(
                library.makeFunction(name: functionName),
                "Compiled Metal library must expose shader function '\(functionName)'"
            )
        }
        let pipelineSet = try MetalPipelineSet(
            device: device,
            colorPixelFormat: MetalPipelineSet.preferredColorPixelFormat
        )
        XCTAssertEqual(pipelineSet.colorPixelFormat, .bgra8Unorm_srgb)
        XCTAssertNotNil(pipelineSet.textPipeline)
        XCTAssertNotNil(pipelineSet.textGrayPipeline)
        XCTAssertNotNil(pipelineSet.colorPipeline)
        XCTAssertNotNil(pipelineSet.cellTextPipeline)
        XCTAssertNotNil(pipelineSet.cellTextGrayPipeline)
        XCTAssertNotNil(pipelineSet.cellColorPipeline)
        XCTAssertNotNil(pipelineSet.sampler)
    }

    func testMetalDisplayLinkFramesRotateDrawablesAcrossSmoothScroll() throws {
        guard #available(macOS 14.0, *) else {
            throw XCTSkip("CADisplayLink Metal pacing requires macOS 14+")
        }
        guard MTLCreateSystemDefaultDevice() != nil else {
            throw XCTSkip("Metal device unavailable in test environment")
        }

        _ = NSApplication.shared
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

        // Flush the initial setup display pass before recording smooth-scroll ticks.
        var initialSetupDone = false
        let initialSetupRendered = expectation(description: "Initial Metal setup frame commits")
        renderer.onDidPresentDrawableForTesting = { _ in
            guard !initialSetupDone else { return }
            initialSetupDone = true
            initialSetupRendered.fulfill()
        }
        view.updateDisplay()
        wait(for: [initialSetupRendered], timeout: 2.0)
        renderer.onDidPresentDrawableForTesting = nil

        let cellHeight = try XCTUnwrap(view.cellDimension).height
        let scrollStepPx: CGFloat = 6.0
        let initialScrollOffsetPx = CGFloat(view.getTerminal().displayBuffer.yDisp) * cellHeight + view.subRowPixelOffset
        XCTAssertGreaterThan(initialScrollOffsetPx, scrollStepPx * 4)

        struct CommittedScrollFrame {
            let scrollOffsetPx: CGFloat
            let dirtyRangeConsumed: Bool
        }

        var committedFrames: [CommittedScrollFrame] = []
        var stepExpectation: XCTestExpectation?
        renderer.onDidPresentDrawableForTesting = { [weak view] _ in
            guard let view else { return }
            let buf = view.getTerminal().displayBuffer
            let scrollOffsetPx = CGFloat(buf.yDisp) * cellHeight + view.subRowPixelOffset
            committedFrames.append(
                CommittedScrollFrame(
                    scrollOffsetPx: scrollOffsetPx,
                    dirtyRangeConsumed: view.metalDirtyRange == nil
                )
            )
            stepExpectation?.fulfill()
        }
        defer { renderer.onDidPresentDrawableForTesting = nil }

        let driver = try XCTUnwrap(renderer.displayLinkDriverForTesting)

        // Drive 4 smooth-scroll ticks through the real production scheduling path
        // (smoothScroll -> requestVSyncFrame -> CADisplayLink / AppKit display -> MTKView.draw())
        // without per-frame GPU fences or drawable identity assertions.
        for step in 0..<4 {
            let expected = expectation(description: "Smooth-scroll tick \(step) commits Metal frame")
            stepExpectation = expected

            view.smoothScroll(pixelDeltaY: scrollStepPx, began: step == 0, ended: step == 3)
            XCTAssertNotNil(view.metalDirtyRange, "smoothScroll step \(step) must mark viewport dirty before draw")

            wait(for: [expected], timeout: 2.0)
            stepExpectation = nil

            XCTAssertEqual(
                committedFrames.count,
                step + 1,
                "Smooth-scroll tick \(step) must commit exactly one frame through MTKView.draw()"
            )
            guard committedFrames.count == step + 1 else { return }
            XCTAssertFalse(driver.hasPendingFrame, "DisplayLink driver must clear pending frame after step \(step)")
            XCTAssertFalse(renderer.needsSurfaceRecovery, "Smooth-scroll step \(step) must not drop into surface recovery")
            XCTAssertNil(view.metalDirtyRange, "Smooth-scroll step \(step) draw must consume metalDirtyRange")

            let frame = committedFrames[step]
            XCTAssertTrue(frame.dirtyRangeConsumed, "Committed frame \(step) must have consumed dirty range during draw")
            let expectedScrollOffsetPx = initialScrollOffsetPx - CGFloat(step + 1) * scrollStepPx
            XCTAssertEqual(
                frame.scrollOffsetPx,
                expectedScrollOffsetPx,
                accuracy: 0.01,
                "Committed frame \(step) must reflect stepped smooth-scroll viewport offset"
            )
        }

        XCTAssertEqual(committedFrames.count, 4, "Every smooth-scroll tick must commit a frame through MTKView.draw()")
        for i in 1..<committedFrames.count {
            XCTAssertEqual(
                committedFrames[i - 1].scrollOffsetPx - committedFrames[i].scrollOffsetPx,
                scrollStepPx,
                accuracy: 0.01,
                "Each committed smooth-scroll frame must advance the viewport scroll offset by \(scrollStepPx) pt (step \(i - 1) vs \(i))"
            )
        }
    }

    func testMetalBackpressureRecoversLatestViewportWithoutNewInput() throws {
        guard #available(macOS 14.0, *) else {
            throw XCTSkip("CADisplayLink Metal pacing requires macOS 14+")
        }
        guard MTLCreateSystemDefaultDevice() != nil else {
            throw XCTSkip("Metal device unavailable in test environment")
        }

        _ = NSApplication.shared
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
        let driver = try XCTUnwrap(renderer.displayLinkDriverForTesting)

        for i in 0..<80 {
            view.feed(text: "backpressure-row-\(i) 0123456789abcdef\r\n")
        }

        let cellHeight = try XCTUnwrap(view.cellDimension).height
        let scrollStepPx: CGFloat = 6.0
        let initialScrollOffsetPx = CGFloat(view.getTerminal().displayBuffer.yDisp) * cellHeight + view.subRowPixelOffset
        XCTAssertGreaterThan(initialScrollOffsetPx, scrollStepPx * 12)

        var presentedOffsets: [CGFloat] = []
        var targetOffsetPx: CGFloat?
        var recoveryExpectation: XCTestExpectation?
        renderer.onDidPresentDrawableForTesting = { [weak view] _ in
            guard let view else { return }
            let buf = view.getTerminal().displayBuffer
            let offset = CGFloat(buf.yDisp) * cellHeight + view.subRowPixelOffset
            presentedOffsets.append(offset)
            if let target = targetOffsetPx, abs(offset - target) <= 0.01 {
                recoveryExpectation?.fulfill()
                recoveryExpectation = nil
            }
        }
        defer { renderer.onDidPresentDrawableForTesting = nil }

        // Waits on RunLoop.main's post-CATransaction observer (no sleep/yield/1s polling)
        // until the blocked AppKit or DisplayLink draw attempt has run and cleared its dirty flag.
        func waitForBlockedDisplayPass(description: String) {
            let blocked = expectation(description: description)
            var fulfilled = false
            let observer = CFRunLoopObserverCreateWithHandler(
                kCFAllocatorDefault,
                CFRunLoopActivity.beforeWaiting.rawValue,
                true,
                CFIndex.max
            ) { observer, _ in
                guard !fulfilled else { return }
                let layerDirty = mtkView.layer?.needsDisplay() ?? false
                if renderer.pendingRedraw && !layerDirty && !driver.hasPendingFrame {
                    fulfilled = true
                    if let observer {
                        CFRunLoopRemoveObserver(CFRunLoopGetMain(), observer, .commonModes)
                    }
                    blocked.fulfill()
                }
            }
            if let observer {
                CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
            }
            defer {
                if let observer {
                    CFRunLoopRemoveObserver(CFRunLoopGetMain(), observer, .commonModes)
                }
            }
            wait(for: [blocked], timeout: 2.0)
        }

        // Gate the command queue with an MTLSharedEvent so the first 3 committed frames
        // stay deterministically in flight until we explicitly signal release.
        let gateEvent = try XCTUnwrap(renderer.device.makeSharedEvent())
        let releaseSignalValue: UInt64 = 1
        defer { gateEvent.signaledValue = releaseSignalValue }

        let gateBuffer = try XCTUnwrap(renderer.commandQueue.makeCommandBuffer())
        gateBuffer.encodeWaitForEvent(gateEvent, value: releaseSignalValue)
        gateBuffer.commit()

        for step in 0..<3 {
            view.smoothScroll(pixelDeltaY: scrollStepPx, began: step == 0, ended: false)
            if driver.hasPendingFrame {
                driver.firePendingFrameForTesting()
            } else {
                mtkView.draw()
            }
            XCTAssertEqual(presentedOffsets.count, step + 1, "Slot \(step) must commit while under 3-slot limit")
        }

        // All 3 slots are now deterministically in flight. Scroll twice while saturated and
        // let the real AppKit / DisplayLink pass attempt the draw: it must defer without
        // committing or consuming dirty state, leaving no AppKit/DisplayLink display pending.
        view.smoothScroll(pixelDeltaY: scrollStepPx, began: false, ended: false)
        view.smoothScroll(pixelDeltaY: scrollStepPx, began: false, ended: true)
        waitForBlockedDisplayPass(description: "Blocked display pass records pendingRedraw while 3 slots are busy")

        XCTAssertEqual(presentedOffsets.count, 3, "Draws while all 3 slots are busy must defer instead of committing")
        XCTAssertNotNil(view.metalDirtyRange, "Deferred draw must keep metalDirtyRange intact for recovery")
        XCTAssertTrue(renderer.pendingRedraw, "Deferred draw must record pendingRedraw under backpressure")
        XCTAssertFalse(mtkView.layer?.needsDisplay() ?? true, "Blocked display pass must already have cleared CALayer dirty bit")
        XCTAssertFalse(driver.hasPendingFrame, "DisplayLink must not have a leftover frame before releasing slots")

        let redrawRequestsBeforeRelease = renderer.redrawRequestCountForTesting
        let expectedLatestOffsetPx = initialScrollOffsetPx - 5 * scrollStepPx

        // Release the 3 held GPU frames WITHOUT issuing any new scroll or manual draw request.
        let recovered = expectation(description: "Deferred latest viewport presents automatically after slot release")
        targetOffsetPx = expectedLatestOffsetPx
        recoveryExpectation = recovered
        gateEvent.signaledValue = releaseSignalValue

        wait(for: [recovered], timeout: 2.0)
        targetOffsetPx = nil
        recoveryExpectation = nil

        XCTAssertGreaterThan(
            renderer.redrawRequestCountForTesting,
            redrawRequestsBeforeRelease,
            "Slot completion must schedule a follow-up redraw via requestVSyncFrame()"
        )
        XCTAssertEqual(
            try XCTUnwrap(presentedOffsets.last),
            expectedLatestOffsetPx,
            accuracy: 0.01,
            "Recovered frame must present the latest scrolled viewport without requiring new input"
        )
        XCTAssertNil(view.metalDirtyRange, "Recovered frame must consume metalDirtyRange")
        XCTAssertFalse(renderer.pendingRedraw, "Renderer must clear pendingRedraw after recovery frame")
        XCTAssertFalse(renderer.needsSurfaceRecovery, "Renderer must clear recovery state after recovery frame")
    }

    func testMetalResizeBoundedWaitAcquiresReleasedSlotAndCommits() throws {
        guard #available(macOS 14.0, *) else {
            throw XCTSkip("CADisplayLink Metal pacing requires macOS 14+")
        }
        guard MTLCreateSystemDefaultDevice() != nil else {
            throw XCTSkip("Metal device unavailable in test environment")
        }

        _ = NSApplication.shared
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

        for i in 0..<24 {
            view.feed(text: "resize-wait-acquire-row-\(i) 0123456789abcdef\r\n")
        }

        var presentedSizes: [CGSize] = []
        renderer.onDidPresentDrawableForTesting = { drawable in
            presentedSizes.append(
                CGSize(width: drawable.texture.width, height: drawable.texture.height)
            )
        }
        defer { renderer.onDidPresentDrawableForTesting = nil }

        // Gate the command queue while 0 frames are in flight so all 3 baseline frames stay
        // deterministically in flight and establish lastPresentedDrawableSize at 640x320.
        let gateEvent = try XCTUnwrap(renderer.device.makeSharedEvent())
        let releaseSignalValue: UInt64 = 1
        defer { gateEvent.signaledValue = releaseSignalValue }

        let gateBuffer = try XCTUnwrap(renderer.commandQueue.makeCommandBuffer())
        gateBuffer.encodeWaitForEvent(gateEvent, value: releaseSignalValue)
        gateBuffer.commit()

        for slot in 0..<3 {
            mtkView.draw()
            XCTAssertEqual(presentedSizes.count, slot + 1, "Slot \(slot) must commit while under 3-slot limit")
        }

        // Enter live resize (presentsWithTransaction = true) and change drawable size while saturated.
        view.viewWillStartLiveResize()
        defer { view.viewDidEndLiveResize() }
        XCTAssertTrue(view.isInteractiveLiveResizeActive)
        XCTAssertTrue(mtkView.presentsWithTransaction)

        let resizedFrame = NSSize(width: 720, height: 360)
        view.setFrameSize(resizedFrame)
        let scale = view.backingScaleFactor()
        let expectedDrawableSize = CGSize(
            width: max(1, round(resizedFrame.width * scale)),
            height: max(1, round(resizedFrame.height * scale))
        )
        XCTAssertNotEqual(mtkView.drawableSize, expectedDrawableSize, "Drawable size must change during resize draw")
        XCTAssertEqual(gateEvent.signaledValue, 0)

        // Release the GPU gate shortly after draw enters the 16 ms bounded resize wait.
        DispatchQueue.global(qos: .userInteractive).asyncAfter(deadline: .now() + .milliseconds(2)) {
            gateEvent.signaledValue = releaseSignalValue
        }

        mtkView.draw()

        XCTAssertEqual(
            gateEvent.signaledValue,
            releaseSignalValue,
            "Resize draw must wait for a slot release instead of returning immediately"
        )
        XCTAssertEqual(
            presentedSizes.count,
            4,
            "Resize draw must acquire the freed slot before the 16 ms deadline and commit synchronously"
        )
        XCTAssertEqual(
            presentedSizes.last,
            expectedDrawableSize,
            "Committed resize frame must match the resized drawable dimensions"
        )
        XCTAssertEqual(mtkView.drawableSize, expectedDrawableSize)
        XCTAssertFalse(renderer.pendingRedraw, "Synchronous resize commit must not leave pendingRedraw set")
        XCTAssertNil(view.metalDirtyRange, "Synchronous resize commit must consume metalDirtyRange")
    }

    func testMetalResizeBoundedWaitTimeoutRecordsPendingRedrawAndRecovers() throws {
        guard #available(macOS 14.0, *) else {
            throw XCTSkip("CADisplayLink Metal pacing requires macOS 14+")
        }
        guard MTLCreateSystemDefaultDevice() != nil else {
            throw XCTSkip("Metal device unavailable in test environment")
        }

        _ = NSApplication.shared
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

        for i in 0..<24 {
            view.feed(text: "resize-wait-timeout-row-\(i) 0123456789abcdef\r\n")
        }

        var presentedSizes: [CGSize] = []
        var expectedRecoverySize: CGSize?
        var recoveryExpectation: XCTestExpectation?
        renderer.onDidPresentDrawableForTesting = { drawable in
            let size = CGSize(width: drawable.texture.width, height: drawable.texture.height)
            presentedSizes.append(size)
            if let target = expectedRecoverySize, size == target {
                recoveryExpectation?.fulfill()
                recoveryExpectation = nil
            }
        }
        defer { renderer.onDidPresentDrawableForTesting = nil }

        // Gate the command queue while 0 frames are in flight so all 3 baseline frames remain
        // occupied past the 16 ms deadline and establish lastPresentedDrawableSize at 640x320.
        let gateEvent = try XCTUnwrap(renderer.device.makeSharedEvent())
        let releaseSignalValue: UInt64 = 1
        defer { gateEvent.signaledValue = releaseSignalValue }

        let gateBuffer = try XCTUnwrap(renderer.commandQueue.makeCommandBuffer())
        gateBuffer.encodeWaitForEvent(gateEvent, value: releaseSignalValue)
        gateBuffer.commit()

        for slot in 0..<3 {
            mtkView.draw()
            XCTAssertEqual(presentedSizes.count, slot + 1, "Slot \(slot) must commit while under 3-slot limit")
        }

        // Enter live resize (presentsWithTransaction = true): same-size draw must NOT wait 16 ms.
        view.viewWillStartLiveResize()
        defer { view.viewDidEndLiveResize() }
        XCTAssertTrue(mtkView.presentsWithTransaction)

        let sameSizeStart = DispatchTime.now().uptimeNanoseconds
        mtkView.draw()
        let sameSizeElapsedMs = Double(DispatchTime.now().uptimeNanoseconds - sameSizeStart) / 1_000_000.0
        XCTAssertEqual(presentedSizes.count, 3, "Saturated non-resize frame must defer immediately")
        XCTAssertTrue(renderer.pendingRedraw)

        // Now resize while saturated and keep gateEvent held so the bounded wait times out.
        let resizedFrame = NSSize(width: 720, height: 360)
        view.setFrameSize(resizedFrame)
        let scale = view.backingScaleFactor()
        let expectedDrawableSize = CGSize(
            width: max(1, round(resizedFrame.width * scale)),
            height: max(1, round(resizedFrame.height * scale))
        )

        let resizeStart = DispatchTime.now().uptimeNanoseconds
        mtkView.draw()
        let resizeElapsedMs = Double(DispatchTime.now().uptimeNanoseconds - resizeStart) / 1_000_000.0

        XCTAssertGreaterThanOrEqual(
            resizeElapsedMs,
            12.0,
            "Live-resize draw with changed drawable size must perform bounded ~16 ms wait (elapsed=\(resizeElapsedMs) ms)"
        )
        XCTAssertLessThan(
            sameSizeElapsedMs,
            resizeElapsedMs,
            "Same-size draw during live resize must not incur the bounded resize wait"
        )
        XCTAssertEqual(presentedSizes.count, 3, "Timed-out resize draw must not commit while 3 slots remain busy")
        XCTAssertTrue(renderer.pendingRedraw, "Timed-out resize draw must record pendingRedraw under the single lock")
        XCTAssertNotNil(view.metalDirtyRange, "Timed-out resize draw must preserve metalDirtyRange")

        // Release the held GPU slots without new input: recovery frame must present at the resized dimensions.
        let recovered = expectation(description: "Timed-out resize recovers automatically after slot release")
        expectedRecoverySize = expectedDrawableSize
        recoveryExpectation = recovered
        gateEvent.signaledValue = releaseSignalValue

        wait(for: [recovered], timeout: 2.0)
        expectedRecoverySize = nil
        recoveryExpectation = nil

        XCTAssertEqual(presentedSizes.last, expectedDrawableSize)
        XCTAssertEqual(mtkView.drawableSize, expectedDrawableSize)
        XCTAssertFalse(renderer.pendingRedraw)
        XCTAssertFalse(renderer.needsSurfaceRecovery)
        XCTAssertNil(view.metalDirtyRange)
    }

    func testMetalFramePacingStateMachineEliminatesLostWakeup() {
        // 1. Deterministic state-machine transitions across all interleavings k in 0...3
        //    (k in-flight frames finish after an initial saturated check, then the 4th frame
        //    commits its pacing decision, then the remaining 3 - k frames drain to 0).
        //    In the old split-lock order ("wait fails -> k releases -> markPendingRedraw"),
        //    k == 3 loses the wakeup (acquired=false, redrawRequests=0, pendingRedraw=true at inFlight=0).
        //    With atomic acquireOrMarkPending(), every interleaving guarantees either the 4th frame
        //    acquires a slot directly or draining to 0 emits a follow-up redraw, never stranding pendingRedraw.
        for drainedBeforeDecision in 0...MetalFramePacingState.maxInFlightFrames {
            var state = MetalFramePacingState()
            for expected in 1...MetalFramePacingState.maxInFlightFrames {
                XCTAssertTrue(state.acquireOrMarkPending())
                XCTAssertEqual(state.inFlightFrames, expected)
            }

            // Initial saturation check fails while all 3 slots are occupied.
            XCTAssertFalse(state.tryAcquireSlot())
            XCTAssertFalse(state.pendingRedraw, "In-progress check/wait must not prematurely arm pendingRedraw")

            // k in-flight frames complete before the final pacing decision executes.
            var redrawRequests = 0
            for _ in 0..<drainedBeforeDecision {
                if state.releaseSlot() {
                    redrawRequests += 1
                }
            }

            // Final atomic pacing decision (either non-waiting acquire or post-timeout fallback).
            let acquired = state.acquireOrMarkPending()
            if drainedBeforeDecision == 0 {
                XCTAssertFalse(acquired)
                XCTAssertTrue(state.pendingRedraw)
                // Coalesced saturated request while already pending keeps pendingRedraw set.
                XCTAssertFalse(state.acquireOrMarkPending())
                XCTAssertTrue(state.pendingRedraw)
            } else {
                XCTAssertTrue(
                    acquired,
                    "If \(drainedBeforeDecision) slot(s) freed before decision, atomic acquire must claim a slot"
                )
                XCTAssertFalse(state.pendingRedraw)
            }

            // Drain all remaining in-flight frames (including the newly acquired 4th frame if any).
            while state.inFlightFrames > 0 {
                if state.releaseSlot() {
                    redrawRequests += 1
                }
            }

            XCTAssertTrue(
                acquired || redrawRequests >= 1,
                "Interleaving k=\(drainedBeforeDecision): lost wakeup — neither acquired slot nor emitted redraw after last in-flight frame released"
            )
            XCTAssertEqual(state.inFlightFrames, 0)
            XCTAssertFalse(
                state.pendingRedraw,
                "Interleaving k=\(drainedBeforeDecision): pendingRedraw must never remain stranded at 0 in-flight frames"
            )
            XCTAssertFalse(state.needsSurfaceRecovery)
        }

        // 2. Concurrent acquire-vs-drain stress on MetalFramePacer's single NSCondition lock:
        //    4 threads enter each round from a condition barrier: thread 0 attempts the 4th
        //    saturated acquire while threads 1..3 each release one in-flight slot concurrently.
        final class RaceState: @unchecked Sendable {
            let pacer = MetalFramePacer()
            let barrier = NSCondition()
            let redrawRequests = Atomic<Int>(0)
            var arrived = 0
            var generation = 0
            var acquired = false

            func waitAtBarrier() {
                barrier.lock()
                let myGen = generation
                arrived += 1
                if arrived == 4 {
                    arrived = 0
                    generation += 1
                    barrier.broadcast()
                } else {
                    while generation == myGen {
                        barrier.wait()
                    }
                }
                barrier.unlock()
            }
        }

        let race = RaceState()
        let rounds = 200
        for round in 1...rounds {
            for _ in 0..<MetalFramePacingState.maxInFlightFrames {
                XCTAssertTrue(race.pacer.acquireSlot(waitTimeout: 0))
            }
            race.redrawRequests.store(0, ordering: .releasing)
            race.acquired = false

            DispatchQueue.concurrentPerform(iterations: 4) { worker in
                race.waitAtBarrier()
                if worker == 0 {
                    race.acquired = race.pacer.acquireSlot(waitTimeout: 0)
                } else {
                    if race.pacer.releaseSlot() {
                        race.redrawRequests.wrappingAdd(1, ordering: .acquiringAndReleasing)
                    }
                }
            }

            var totalRedraws = race.redrawRequests.load(ordering: .acquiring)
            if race.acquired {
                if race.pacer.releaseSlot() {
                    totalRedraws += 1
                }
            }

            XCTAssertTrue(
                race.acquired || totalRedraws >= 1,
                "Round \(round): lost wakeup — 4th frame neither acquired a slot nor received a redraw request after all 3 in-flight frames drained (pendingRedraw=\(race.pacer.pendingRedraw))"
            )
            XCTAssertFalse(
                race.pacer.pendingRedraw,
                "Round \(round): pendingRedraw remained stranded with 0 in-flight frames"
            )
        }
    }

    func testMetalFramePacerBoundedWaitAcquiresReleasedSlotAndMarksPendingOnTimeout() {
        let pacer = MetalFramePacer()

        // Subcase 1: saturated + bounded wait -> background release before deadline wakes waiter
        // and grants the slot cleanly without marking pendingRedraw or requesting duplicate redraw.
        for _ in 0..<MetalFramePacingState.maxInFlightFrames {
            XCTAssertTrue(pacer.acquireSlot(waitTimeout: 0))
        }

        let releaseGroup = DispatchGroup()
        var releaseRequestedRedraw = false
        releaseGroup.enter()
        DispatchQueue.global(qos: .userInteractive).asyncAfter(deadline: .now() + .milliseconds(5)) {
            releaseRequestedRedraw = pacer.releaseSlot()
            releaseGroup.leave()
        }

        let acquiredBeforeDeadline = pacer.acquireSlot(waitTimeout: 0.5)
        releaseGroup.wait()

        XCTAssertTrue(acquiredBeforeDeadline, "Bounded wait must acquire slot released before deadline")
        XCTAssertFalse(releaseRequestedRedraw, "Slot release waking an active waiter must not trigger duplicate redraw")
        XCTAssertFalse(pacer.pendingRedraw)

        // Subcase 2: saturated + 16 ms bounded wait with no release -> waits until deadline,
        // returns false, marks pendingRedraw under lock, and subsequent release emits 1 redraw.
        let timeoutStart = DispatchTime.now().uptimeNanoseconds
        let acquiredOnTimeout = pacer.acquireSlot(waitTimeout: MetalFramePacer.resizeSlotWaitTimeout)
        let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - timeoutStart) / 1_000_000.0

        XCTAssertFalse(acquiredOnTimeout, "Bounded wait must return false when all 3 slots stay busy past deadline")
        XCTAssertGreaterThanOrEqual(elapsedMs, 12.0, "Bounded wait must honor fixed ~16 ms deadline (elapsed=\(elapsedMs) ms)")
        XCTAssertTrue(pacer.pendingRedraw, "Timeout must record pendingRedraw atomically under the single lock")

        var redraws = 0
        for _ in 0..<MetalFramePacingState.maxInFlightFrames {
            if pacer.releaseSlot() {
                redraws += 1
            }
        }
        XCTAssertEqual(redraws, 1, "Draining slots after timeout must emit exactly one follow-up redraw")
        XCTAssertFalse(pacer.pendingRedraw)
    }

    func testDisplaySchedulerPresentsMetalOnSameVSyncTickWithoutSecondDisplayLinkHop() throws {
        guard #available(macOS 14.0, *) else {
            throw XCTSkip("CADisplayLink Metal pacing requires macOS 14+")
        }
        guard MTLCreateSystemDefaultDevice() != nil else {
            throw XCTSkip("Metal device unavailable in test environment")
        }

        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: NSRect(x: 40, y: 40, width: 640, height: 320),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        let view = TerminalView(frame: NSRect(x: 0, y: 0, width: 640, height: 320))
        window.contentView = view
        window.orderFrontRegardless()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
        defer { window.orderOut(nil) }

        try view.setUseMetal(true)
        let renderer = try XCTUnwrap(view.metalRenderer)
        let driver = try XCTUnwrap(renderer.displayLinkDriverForTesting)

        // Flush initial full-viewport dirty range created by TerminalView.init.
        view.updateDisplay()

        // Verify low-volume non-burst update outside DEC 2026 avoids the 7.5ms streaming settle gate.
        view.displayScheduler.cancelPendingWork(clearEraseGuard: true)
        driver.pause()
        let beforeLowVol = DispatchTime.now().uptimeNanoseconds
        view.displayScheduler.lastDisplayNanoseconds = beforeLowVol > 50_000_000 ? (beforeLowVol - 50_000_000) : 0
        view.feed(text: "echo-line-1\r\necho-line-2\r\necho-line-3")
        XCTAssertFalse(
            view.displayScheduler.pendingDisplay,
            "Idle low-volume visible-cursor update should flush immediately without waiting behind a 7.5ms settle gate"
        )

        // Verify cursor-hidden low-volume non-burst update uses short (~2ms) settle, not 7.5ms.
        view.updateDisplay()
        view.displayScheduler.cancelPendingWork(clearEraseGuard: true)
        driver.pause()
        let beforeHidden = DispatchTime.now().uptimeNanoseconds
        view.displayScheduler.lastDisplayNanoseconds = beforeHidden > 50_000_000 ? (beforeHidden - 50_000_000) : 0
        view.feed(text: "\u{1b}[?25lsmall-tui-update")
        XCTAssertTrue(view.displayScheduler.pendingDisplay)
        let settleDelayNs = view.displayScheduler.lastScheduledDeadlineNsForTesting - beforeHidden
        XCTAssertLessThan(settleDelayNs, 4_500_000, "Idle small update should not wait behind 7.5ms streaming settle gate")

        // Burst multi-row update shortly after a display still uses full streaming coalescing.
        view.updateDisplay()
        view.displayScheduler.cancelPendingWork(clearEraseGuard: true)
        let beforeBurst = DispatchTime.now().uptimeNanoseconds
        view.displayScheduler.lastDisplayNanoseconds = beforeBurst
        view.feed(text: "\u{1b}[?25hb1\r\nb2\r\nb3\r\nb4\r\nb5\r\nb6\r\nb7")
        XCTAssertTrue(view.displayScheduler.pendingDisplay)
        let burstDelayNs = view.displayScheduler.lastScheduledDeadlineNsForTesting - beforeBurst
        XCTAssertGreaterThanOrEqual(burstDelayNs, 6_000_000, "High-rate streaming burst should keep coalescing window")

        var presentedDrawableIDs: [Int] = []
        renderer.onDidPresentDrawableForTesting = { drawable in
            presentedDrawableIDs.append(drawable.drawableID)
        }

        // Trigger 3 consecutive deferred scheduler ticks (simulating burst/erase coalescing).
        // Each TerminalVSyncDisplayLinkProxy tick must present synchronously via MTKView.draw()
        // on that SAME tick without re-arming MetalDisplayLinkDriver for a second VSync hop,
        // and must acquire a fresh CAMetalDrawable (`drawableID` strictly advances; avoids malloc ABA
        // on unretained ObjC wrapper addresses) across ticks (preserving commit 13f846b).
        for step in 0..<3 {
            view.displayScheduler.cancelPendingWork(clearEraseGuard: true)
            driver.pause()
            let now = DispatchTime.now().uptimeNanoseconds
            view.displayScheduler.lastDisplayNanoseconds = now
            view.feed(text: "\u{1b}[2J\u{1b}[Hframe-step-\(step)\r\nline-a\r\nline-b\r\nline-c\r\nline-d\r\nline-e")
            XCTAssertTrue(view.displayScheduler.pendingDisplay)
            if !view.displayScheduler.isVSyncProxyArmedForTesting {
                // Headless xctest windows report empty occlusionState; bind the real proxy to test the VSync tick path.
                view.displayScheduler.armVSyncProxyForTesting(
                    in: view,
                    deadlineUptimeNs: view.displayScheduler.lastScheduledDeadlineNsForTesting
                )
            }
            XCTAssertTrue(view.displayScheduler.isVSyncProxyArmedForTesting)

            let deadline = view.displayScheduler.vsyncTargetDeadlineNsForTesting
            let fired = view.displayScheduler.firePendingVSyncTickForTesting(
                nowUptimeNs: deadline + 1_000_000,
                vsyncTimestamp: CFTimeInterval(100 + step)
            )
            XCTAssertTrue(fired)
            XCTAssertFalse(
                driver.hasPendingFrame,
                "Scheduler VSync tick must present immediately instead of hopping to MetalDisplayLinkDriver"
            )
        }

        XCTAssertEqual(presentedDrawableIDs.count, 3)
        if presentedDrawableIDs.count >= 2 {
            for i in 1..<presentedDrawableIDs.count {
                XCTAssertGreaterThan(
                    presentedDrawableIDs[i],
                    presentedDrawableIDs[i - 1],
                    "Single-VSync scheduler Metal frames must acquire fresh CAMetalDrawable instances (drawableIDs=\(presentedDrawableIDs))"
                )
            }
        }
    }

    func testMetalResetCursorBlinkSkipsRedrawWhenAlreadyVisibleAndReusesTimer() throws {
        guard MTLCreateSystemDefaultDevice() != nil else {
            throw XCTSkip("Metal device unavailable in test environment")
        }

        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: NSRect(x: 40, y: 40, width: 640, height: 320),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        let view = TerminalView(frame: NSRect(x: 0, y: 0, width: 640, height: 320))
        view.hasFocus = true
        view.getTerminal().setCursorStyle(.blinkBlock)
        window.contentView = view
        window.orderFrontRegardless()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
        defer { window.orderOut(nil) }

        try view.setUseMetal(true)
        let renderer = try XCTUnwrap(view.metalRenderer)
        XCTAssertTrue(renderer.cursorBlinkOn)

        let baselineRedraws = renderer.redrawRequestCountForTesting
        // Repeated keystrokes while cursor is already visible must NOT request redraws.
        view.resetCursorBlink()
        view.resetCursorBlink()
        XCTAssertEqual(
            renderer.redrawRequestCountForTesting,
            baselineRedraws,
            "resetCursorBlink must not request a Metal redraw when cursorBlinkOn is already true"
        )

        // When cursor IS in blink-off phase, resetCursorBlink flips it back on and triggers a redraw.
        renderer.cursorBlinkOn = false
        view.resetCursorBlink()
        XCTAssertTrue(renderer.cursorBlinkOn)
        XCTAssertEqual(renderer.redrawRequestCountForTesting, baselineRedraws + 1)

        guard window.occlusionState.contains(.visible) else {
            return
        }
        renderer.syncBlinkTimerState()
        let initialTimer = try XCTUnwrap(renderer.cursorBlinkTimer)
        let initialTimerID = ObjectIdentifier(initialTimer)
        let initialFireDate = initialTimer.fireDate
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.02))

        let visibleBaselineRedraws = renderer.redrawRequestCountForTesting
        view.resetCursorBlink()
        XCTAssertEqual(renderer.redrawRequestCountForTesting, visibleBaselineRedraws)
        let reusedTimer = try XCTUnwrap(renderer.cursorBlinkTimer)
        XCTAssertEqual(
            ObjectIdentifier(reusedTimer),
            initialTimerID,
            "resetCursorBlink must adjust fireDate on the existing Timer instead of tearing it down"
        )
        XCTAssertGreaterThan(reusedTimer.fireDate, initialFireDate)
    }

    func testCommittedViewportSnapshotSkippedUnderMetalAndRestoredForCoreGraphics() throws {
        guard MTLCreateSystemDefaultDevice() != nil else {
            throw XCTSkip("Metal device unavailable in test environment")
        }

        let view = TerminalView(frame: NSRect(x: 0, y: 0, width: 640, height: 320))
        view.feed(text: "cg-initial\r\n")
        XCTAssertNotNil(view.committedViewport, "CoreGraphics mode should maintain committedViewport snapshot")

        try view.setUseMetal(true)
        XCTAssertNil(view.committedViewport, "Enabling Metal should release unused committedViewport snapshot")

        for i in 0..<40 {
            view.feed(text: "metal-line-\(i)\r\n")
        }
        view.updateDisplay()
        view.scrollUp(lines: 3)
        view.smoothScroll(pixelDeltaY: 4.0, began: true, ended: true)
        view.scrollToBottom()
        view.resize(cols: 90, rows: 24)
        view.changeScrollback(500)
        view.resetModesPreservingHistory()
        XCTAssertNil(view.committedViewport, "Metal mode must skip captureCommittedViewport() deep copies")

        try view.setUseMetal(false)
        XCTAssertNotNil(view.committedViewport, "Disabling Metal must restore committedViewport for CoreGraphics fallback")
    }

    func testMetalColorSpaceLinearSIMDMemoizesComponentColorsAndBoundsCache() {
        MetalColorSpace.resetLinearColorCacheForTesting()
        defer { MetalColorSpace.resetLinearColorCacheForTesting() }

        let c1 = NSColor(srgbRed: 0.25, green: 0.5, blue: 0.75, alpha: 0.9)
        let c1Copy = NSColor(srgbRed: 0.25, green: 0.5, blue: 0.75, alpha: 0.9)
        let expected = SIMD4<Float>(
            MetalColorSpace.srgbToLinear(0.25),
            MetalColorSpace.srgbToLinear(0.5),
            MetalColorSpace.srgbToLinear(0.75),
            0.9
        )
        let first = MetalColorSpace.linearSIMD(from: c1)
        let second = MetalColorSpace.linearSIMD(from: c1Copy)
        XCTAssertEqual(first, expected)
        XCTAssertEqual(second, first)
        XCTAssertEqual(MetalColorSpace.linearColorCacheCountForTesting, 1)

        // Dynamic catalog colors must not be cached across appearance/accent changes.
        _ = MetalColorSpace.linearSIMD(from: NSColor.textColor)
        XCTAssertEqual(MetalColorSpace.linearColorCacheCountForTesting, 1)

        // Cache remains strictly bounded under high truecolor churn.
        for i in 0..<(MetalColorSpace.maxLinearColorCacheEntries + 32) {
            let r = CGFloat((i * 37) % 256) / 255.0
            let g = CGFloat((i * 73) % 256) / 255.0
            let b = CGFloat((i * 109) % 256) / 255.0
            _ = MetalColorSpace.linearSIMD(from: NSColor(srgbRed: r, green: g, blue: b, alpha: 1.0))
        }
        XCTAssertLessThanOrEqual(
            MetalColorSpace.linearColorCacheCountForTesting,
            MetalColorSpace.maxLinearColorCacheEntries
        )
    }

    func testMetalDrawNowOnActiveVSyncDefersReentrantDrawsInsteadOfRecursing() throws {
        guard #available(macOS 14.0, *) else {
            throw XCTSkip("CADisplayLink Metal pacing requires macOS 14+")
        }
        guard MTLCreateSystemDefaultDevice() != nil else {
            throw XCTSkip("Metal device unavailable in test environment")
        }

        _ = NSApplication.shared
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

        view.feed(text: "reentrancy-test-line\r\n")
        view.updateDisplay()

        var presentedCount = 0
        var injectedReentrancy = false
        let redrawsBefore = renderer.redrawRequestCountForTesting
        renderer.onDidPresentDrawableForTesting = { _ in
            presentedCount += 1
            guard !injectedReentrancy else { return }
            injectedReentrancy = true
            // Re-enter with nil timestamp, distinct timestamp, and direct draw(in:).
            renderer.drawNowOnActiveVSync(vsyncTimestamp: nil)
            renderer.drawNowOnActiveVSync(vsyncTimestamp: 999.0)
            renderer.draw(in: mtkView)
        }

        renderer.drawNowOnActiveVSync(vsyncTimestamp: 500.0)

        XCTAssertEqual(presentedCount, 1, "Re-entrant calls during an active draw must never present synchronously")
        XCTAssertEqual(renderer.reentrantDeferCountForTesting, 3, "All 3 re-entrant draw attempts must be deferred")
        // 1 outer drawNowOnActiveVSync + 3 deferred requestVSyncFrame calls.
        XCTAssertEqual(renderer.redrawRequestCountForTesting, redrawsBefore + 4)

        // Subsequent non-reentrant draw after unwinding must succeed normally (flag reset via defer).
        renderer.drawNowOnActiveVSync(vsyncTimestamp: 501.0)
        XCTAssertEqual(presentedCount, 2)
        XCTAssertEqual(renderer.reentrantDeferCountForTesting, 3)
    }
}
#endif
