import XCTest
import os
#if canImport(Metal)
import CoreGraphics
import CoreText
import ImageIO
import Metal
import UniformTypeIdentifiers
#endif
@testable import SwiftTerm

final class TerminalMetalRendererTests: XCTestCase {
    #if canImport(Metal)
    private func requireDevice() throws -> MTLDevice {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("Metal device unavailable in test environment")
        }
        return device
    }

    func testRealMetalOffscreenRenderingParityCursorBlinkProceduralFontImageAndAsyncCapture() throws {
        let device = try requireDevice()
        let renderer = try TerminalMetalRenderer(device: device)
        let presentation = TerminalRenderFixtureBuilder.makePresentation(cols: 12, rows: 4, scale: 2.0)
        let layout = presentation.layout.layout
        let font = CTFontCreateWithName("Menlo-Regular" as CFString, 13.0, nil)
        let glyphFont = TerminalGlyphFont(ctFont: font)
        var uniChar: UniChar = 0x0041 // 'A'
        var glyphID: CGGlyph = 0
        XCTAssertTrue(CTFontGetGlyphsForCharacters(font, &uniChar, &glyphID, 1))

        let imgRes = TerminalRenderFixtureBuilder.makeRGBAImageResource(
            sourceGeneration: 1, resourceID: 5, revision: 1, width: 16, height: 16,
            rgba: (0x20, 0xE0, 0x40, 0xFF), isPremultiplied: false
        )
        let row0 = TerminalPreparedRow(
            identity: 1, layoutRevision: 1, appearanceRevision: 1,
            backgroundQuads: [
                TerminalPreparedQuad(x0: 0, y0: 0, x1: 64, y1: 32, color: TerminalLinearColor(r: 0.8, g: 0.1, b: 0.1, a: 1.0))
            ],
            glyphs: [
                TerminalPreparedGlyph(
                    key: .fontGlyph(font: glyphFont, scaleMilli: 2000, glyphID: glyphID),
                    originX: 4, originY: 8, color: .white, backgroundLuminance: 0.1
                ),
                TerminalPreparedGlyph(
                    key: .procedural(codePoint: 0x2500, cellWidthPx: 16, cellHeightPx: 32, baseThicknessPx: 2, scaleMilli: 2000, antiAlias: false),
                    originX: 32, originY: 0, explicitWidth: 16, explicitHeight: 32,
                    color: TerminalLinearColor(r: 0.1, g: 0.9, b: 0.9, a: 1.0), bypassStemWeight: true
                )
            ],
            overImages: [
                TerminalPreparedImageDraw(
                    placementID: 1, resourceKey: imgRes.key,
                    rectX0: 80, rectY0: 0, rectX1: 112, rectY1: 32, zIndex: 1, preserveAspectRatio: false
                )
            ]
        )
        let cursorY0 = layout.rowOriginYPixels(viewportRow: 1)
        let cursor = TerminalCursorGeometry(
            col: 0, viewportRow: 1, style: .blinkBlock, isFocused: true, blinks: true,
            quads: [TerminalPreparedQuad(x0: 0, y0: cursorY0, x1: 16, y1: cursorY0 + 32, color: .white)],
            cursorRectPoints: layout.cellRectPoints(viewportRow: 1, column: 0)
        )
        let scene = TerminalRenderScene(
            revision: 7, sessionID: 1, bindingGeneration: 3,
            contentRevision: 1, layoutRevision: 1, appearanceRevision: 1, interactionRevision: 1, transformRevision: 1,
            layout: layout, clearColor: TerminalLinearColor(r: 0.02, g: 0.02, b: 0.08, a: 1.0), clearsDefaultBackground: false,
            rows: [TerminalPlacedRow(content: row0, absoluteRow: 0, viewportRow: 0, rowOriginYPixels: layout.rowOriginYPixels(viewportRow: 0))],
            imageResources: [imgRes.key: imgRes], cursor: cursor, preeditOverlay: nil,
            presentedSnapshot: TerminalPresentedSnapshot(sessionID: 1, bindingGeneration: 3, sceneRevision: 7, layout: layout)
        )

        let capOn1 = try renderer.captureOffscreen(scene: scene, cursorBlinkOn: true)
        let capOn2 = try renderer.captureOffscreen(scene: scene, cursorBlinkOn: true)
        XCTAssertEqual(capOn1.width, layout.drawableSize.width)
        XCTAssertEqual(capOn1.height, layout.drawableSize.height)
        XCTAssertEqual(capOn1.sceneRevision, 7)
        XCTAssertEqual(capOn1.bgraPixels, capOn2.bgraPixels, "Offscreen Metal capture must be deterministic")

        // S1: async offscreen capture returns identical deterministic BGRA pixels without blocking.
        let asyncExp = expectation(description: "Async offscreen Metal capture completes")
        let asyncResultBox = OSAllocatedUnfairLock<TerminalOffscreenCaptureResult?>(initialState: nil)
        renderer.captureOffscreenAsync(scene: scene, cursorBlinkOn: true) { result in
            if case .success(let cap) = result { asyncResultBox.withLock { $0 = cap } }
            asyncExp.fulfill()
        }
        wait(for: [asyncExp], timeout: 5.0)
        let asyncCap = try XCTUnwrap(asyncResultBox.withLock { $0 })
        XCTAssertEqual(asyncCap.bgraPixels, capOn1.bgraPixels)
        XCTAssertEqual(asyncCap.sessionID, 1)
        XCTAssertEqual(asyncCap.bindingGeneration, 3)

        let redPixelOffset = (4 * capOn1.bytesPerRow) + (2 * 4)
        XCTAssertGreaterThan(capOn1.bgraPixels[redPixelOffset + 2], 180)
        XCTAssertLessThan(capOn1.bgraPixels[redPixelOffset], 100)
        let imgPixelOffset = (16 * capOn1.bytesPerRow) + (96 * 4)
        XCTAssertGreaterThan(capOn1.bgraPixels[imgPixelOffset + 1], 180)

        let capOff = try renderer.captureOffscreen(scene: scene, cursorBlinkOn: false)
        let cursorOffset = (48 * capOn1.bytesPerRow) + (8 * 4)
        XCTAssertGreaterThan(capOn1.bgraPixels[cursorOffset + 2], 230)
        XCTAssertLessThan(capOff.bgraPixels[cursorOffset + 2], 80)
    }

    func testHeadlessMetalEmitsNonScreenCompletionNeverSyntheticPresentedAndDeviceRemovalWakesSurfaces() throws {
        let device = try requireDevice()
        let renderer = try TerminalMetalRenderer(device: device, maxInFlightFrames: 3)
        let scene = TerminalRenderFixtureBuilder.makeScene(revision: 3, sessionID: 42, bindingGeneration: 1)

        guard case .ready = renderer.prepareResources(for: scene) else {
            return XCTFail("Expected .ready from real Metal prepareResources")
        }

        let completeExp = expectation(description: "Metal command buffer completes")
        let nonScreenExp = expectation(description: "Headless non-screen completion fires")
        let presentedCalls = OSAllocatedUnfairLock(initialState: 0)
        let token = TerminalSubmissionToken(
            sessionID: 42, surfaceGeneration: 1, deviceGeneration: renderer.deviceGeneration,
            bindingGeneration: 1, sceneRevision: 3, submissionID: 1
        )
        let corr = TerminalPresentationCorrelation(sceneRevision: 3, bindingGeneration: 1, isEffectiveContentChange: true)
        let outcome = renderer.submit(
            scene: scene, cursorBlinkOn: true, token: token, correlation: corr,
            target: .headless(drawableID: 1, size: scene.layout.drawableSize),
            onComplete: { event in
                XCTAssertTrue(event.succeeded)
                XCTAssertEqual(event.token, token)
                XCTAssertEqual(event.nonScreenKind, .headless)
                XCTAssertNotNil(event.submittedTime)
                completeExp.fulfill()
            },
            onPresented: { _ in
                presentedCalls.withLock { $0 += 1 }
            },
            onNonScreenComplete: { event in
                XCTAssertEqual(event.kind, .headless)
                XCTAssertTrue(event.succeeded)
                XCTAssertEqual(event.token, token)
                XCTAssertEqual(event.correlation.presentedTime, 0, "Headless MUST NEVER synthesize positive presentedTime (B7)")
                XCTAssertEqual(event.correlation.nonScreenCompletionKind, .headless)
                XCTAssertNotNil(event.submittedTime)
                nonScreenExp.fulfill()
            }
        )
        XCTAssertEqual(outcome, .submitted(token: token))
        wait(for: [completeExp, nonScreenExp], timeout: 5.0)
        XCTAssertEqual(presentedCalls.withLock { $0 }, 0, "Headless target MUST NEVER invoke onPresented (B7)")
        XCTAssertEqual(renderer.inFlightCount, 0)

        // B6.4: Device rebuild & macOS device-removal notification wake registered surfaces to recover with 0 new output!
        let surface = TerminalRenderSurface(rowModel: FakeTerminalRowModel(), gpuBackend: renderer)
        defer { surface.invalidate() }
        let source = ScriptedFrameProvider(sourceID: 42, frame: TerminalRenderFixtureBuilder.makeFrame(lines: ["KeepMe"], cols: 40, rows: 10))
        surface.bind(to: source)
        _ = surface.renderTick(
            tick: TerminalDisplayCadenceTick(timestamp: 1, targetTimestamp: 1.016, duration: 1.0 / 60.0),
            target: .headless(drawableID: 1, size: scene.layout.drawableSize)
        )
        _ = surface.invalidation.takePending()

        #if os(macOS)
        let newGen = try XCTUnwrap(renderer.handleDeviceRemovalNotification(removedRegistryID: device.registryID, replacementDevice: device))
        #else
        let newGen = try renderer.invalidateDevice(newDevice: device)
        #endif
        XCTAssertEqual(newGen, 2)
        XCTAssertEqual(surface.activeGenerations.deviceGeneration, 2)
        XCTAssertTrue(surface.invalidation.peekPending().contains(.surface), "Device rebuild must wake all registered surfaces")

        let staleOutcome = renderer.submit(
            scene: scene, cursorBlinkOn: true, token: token, correlation: corr,
            target: .headless(drawableID: 2, size: scene.layout.drawableSize),
            onComplete: { _ in }, onPresented: { _ in }, onNonScreenComplete: { _ in }
        )
        XCTAssertEqual(staleOutcome, .deviceInvalidated)
    }

    func testB6PermanentSingleFrameAtlasExhaustionRendersAllGlyphsViaDeterministicBatchedPasses() throws {
        let device = try requireDevice()
        // Tiny 256x256 atlas with maxPagesPerKind = 1 -> fits at most 4 x (120x120) glyphs per pass!
        let renderer = try TerminalMetalRenderer(
            device: device, atlasInitialSize: 256, atlasMaxSize: 256, atlasMaxPagesPerKind: 1
        )
        let presentation = TerminalRenderFixtureBuilder.makePresentation(cols: 20, rows: 2, scale: 2.0)
        let layout = presentation.layout.layout
        let codePoints: [UInt32] = [0x2588, 0x2588, 0x2588, 0x2588, 0x2588, 0x2588, 0x2588, 0x2588, 0x2588, 0x2588]
        // 10 distinct glyph keys (unique cell sizes 110..119) -> exceeds total single-page capacity (4), requires 3 passes!
        let glyphs: [TerminalPreparedGlyph] = codePoints.enumerated().map { idx, cp in
            TerminalPreparedGlyph(
                key: .procedural(codePoint: cp, cellWidthPx: 110 + idx, cellHeightPx: 110 + idx, baseThicknessPx: 2, scaleMilli: 2000, antiAlias: false),
                originX: Float(idx * 24), originY: 4, explicitWidth: 20, explicitHeight: 24,
                color: TerminalLinearColor(r: 0.02, g: 0.9, b: 0.05, a: 1.0), bypassStemWeight: true
            )
        }
        let row = TerminalPreparedRow(identity: 1, layoutRevision: 1, appearanceRevision: 1, glyphs: glyphs)
        let scene = TerminalRenderScene(
            revision: 99, sessionID: 1, bindingGeneration: 1,
            contentRevision: 1, layoutRevision: 1, appearanceRevision: 1, interactionRevision: 1, transformRevision: 1,
            layout: layout, clearColor: .black, clearsDefaultBackground: false,
            rows: [TerminalPlacedRow(content: row, absoluteRow: 0, viewportRow: 0, rowOriginYPixels: layout.rowOriginYPixels(viewportRow: 0))],
            presentedSnapshot: TerminalPresentedSnapshot(sessionID: 1, bindingGeneration: 1, sceneRevision: 99, layout: layout)
        )

        // prepareResources MUST switch cleanly to deterministic batched passes rather than failing permanently!
        guard case .ready = renderer.prepareResources(for: scene) else {
            return XCTFail("Permanent atlas capacity exhaustion must switch to deterministic batched encoding")
        }
        XCTAssertTrue(renderer.atlasManager.requiresBatchedEncoding(for: scene))

        let cap = try renderer.captureOffscreen(scene: scene, cursorBlinkOn: false)
        // Verify ALL 10 glyphs across all 3 deterministic Metal render passes actually drew green pixels!
        for idx in 0..<10 {
            let x = idx * 24 + 10
            let y = 16
            let off = (y * cap.bytesPerRow) + (x * 4)
            XCTAssertGreaterThan(cap.bgraPixels[off + 1], 180, "Batched glyph #\(idx) at x=\(x) must be rendered")
            XCTAssertLessThan(cap.bgraPixels[off + 2], 80)
        }
    }

    func testGlyphAtlasManagerMultiPageOverflowNoLivelockAndPlacementGeometry() throws {
        let device = try requireDevice()
        let manager = try TerminalGlyphAtlasManager(device: device, initialSize: 256, maxSize: 256, maxPagesPerKind: 2)
        manager.beginPass()

        let boxCodePoints: [UInt32] = [0x2500, 0x2502, 0x250C, 0x2510, 0x2514, 0x2518, 0x251C, 0x2524, 0x252C, 0x2534, 0x253C, 0x2550]
        var pageIndices: Set<Int> = []
        for cp in boxCodePoints {
            let key = TerminalLogicalGlyphKey.procedural(
                codePoint: cp, cellWidthPx: 120, cellHeightPx: 120, baseThicknessPx: 2, scaleMilli: 2000, antiAlias: false
            )
            if case .resolved(let entry) = manager.resolve(key) { pageIndices.insert(entry.pageIndex) }
        }
        XCTAssertTrue(pageIndices.contains(0))
        XCTAssertTrue(pageIndices.contains(1))
        XCTAssertEqual(manager.grayscalePageCount, 2)

        let resolvedLarge = TerminalResolvedGlyph(
            pageIndex: 0, isColor: false, isProcedural: false, region: AtlasRegion(x: 0, y: 0, width: 64, height: 64),
            atlasSize: 256, atlasGeneration: 1, width: 64, height: 64, bearingX: 0, bearingY: 0
        )
        let fitGlyphFont = TerminalGlyphFont(ctFont: CTFontCreateWithName("Menlo-Regular" as CFString, 13.0, nil))
        let fitGlyph = TerminalPreparedGlyph(
            key: .fontGlyph(font: fitGlyphFont, scaleMilli: 2000, glyphID: 1),
            originX: 0, originY: 4, color: .white, fitBox: TerminalGPUClipRect(minX: 0, minY: 0, maxX: 16, maxY: 32)
        )
        let fitted = try XCTUnwrap(TerminalGlyphAtlasManager.placementGeometry(for: fitGlyph, resolved: resolvedLarge, cellHeightPx: 32))
        XCTAssertEqual(fitted.x1 - fitted.x0, 16, accuracy: 0.01)
        XCTAssertEqual(fitted.y1 - fitted.y0, 16, accuracy: 0.01)

        let decGlyph = TerminalPreparedGlyph(
            key: .procedural(codePoint: 0x2500, cellWidthPx: 16, cellHeightPx: 32, baseThicknessPx: 2, scaleMilli: 2000, antiAlias: false),
            originX: 10, originY: 0, explicitWidth: 16, explicitHeight: 32, color: .white, renderMode: .doubledTop
        )
        let resolvedProc = TerminalResolvedGlyph(
            pageIndex: 0, isColor: false, isProcedural: true, region: AtlasRegion(x: 0, y: 0, width: 16, height: 32),
            atlasSize: 256, atlasGeneration: 1, width: 16, height: 32, bearingX: 0, bearingY: 0
        )
        let doubled = try XCTUnwrap(TerminalGlyphAtlasManager.placementGeometry(for: decGlyph, resolved: resolvedProc, cellHeightPx: 32))
        XCTAssertEqual(doubled.x0, 20, accuracy: 0.01); XCTAssertEqual(doubled.x1, 52, accuracy: 0.01)
        XCTAssertEqual(doubled.y0, -32, accuracy: 0.01); XCTAssertEqual(doubled.y1, 32, accuracy: 0.01)
    }

    func testC4MultiFrameAtlasOverflowReclaimsPagesAndNeverWedges() throws {
        let device = try requireDevice()
        let manager = try TerminalGlyphAtlasManager(device: device, initialSize: 256, maxSize: 256, maxPagesPerKind: 2)
        let presentation = TerminalRenderFixtureBuilder.makePresentation(cols: 12, rows: 4, scale: 2.0)
        let boxCodePoints: [UInt32] = [0x2500, 0x2502, 0x250C, 0x2510, 0x2514, 0x2518, 0x251C, 0x2524]

        for pass in 0..<8 {
            let sizePx = 110 + pass
            let glyphs = boxCodePoints.enumerated().map { idx, cp in
                TerminalPreparedGlyph(
                    key: .procedural(codePoint: cp, cellWidthPx: sizePx, cellHeightPx: sizePx, baseThicknessPx: 2, scaleMilli: 2000, antiAlias: false),
                    originX: Float(idx * 10), originY: 0, explicitWidth: 16, explicitHeight: 32, color: .white, bypassStemWeight: true
                )
            }
            let row = TerminalPreparedRow(identity: UInt64(pass + 1), layoutRevision: 1, appearanceRevision: 1, glyphs: glyphs)
            let scene = TerminalRenderScene(
                revision: UInt64(pass + 1), sessionID: 1, bindingGeneration: 1,
                contentRevision: UInt64(pass + 1), layoutRevision: 1, appearanceRevision: 1, interactionRevision: 1, transformRevision: 1,
                layout: presentation.layout.layout, clearColor: .black, clearsDefaultBackground: false,
                rows: [TerminalPlacedRow(content: row, absoluteRow: 0, viewportRow: 0, rowOriginYPixels: 0)],
                presentedSnapshot: TerminalPresentedSnapshot(sessionID: 1, bindingGeneration: 1, sceneRevision: UInt64(pass + 1), layout: presentation.layout.layout)
            )
            guard case .ready = manager.prepareScene(scene) else {
                return XCTFail("Pass \(pass) must NOT wedge after prior overflow passes")
            }
        }
    }

    func testC3AsyncImageDecodeWakesRegisteredSurfaceAutomatically() throws {
        let device = try requireDevice()
        let renderer = try TerminalMetalRenderer(device: device, asyncDecodeThresholdBytes: 1)
        let pngData = try makeTopRedBottomBluePNG(width: 16, height: 16)
        let key = ImageResourceKey(sourceGeneration: 1, resourceID: 77, revision: 1)
        let resource = TerminalImageResource(key: key, payload: .png(pngData), pixelWidth: 16, pixelHeight: 16)

        let presentation = TerminalRenderFixtureBuilder.makePresentation(cols: 12, rows: 4, scale: 2.0)
        let target = TerminalGPURenderTarget.headless(drawableID: 1, size: presentation.transform.drawableSize)
        let surface = TerminalRenderSurface(rowModel: FakeTerminalRowModel(), gpuBackend: renderer, presentation: presentation)
        let frame = TerminalRenderFixtureBuilder.makeFrame(
            lines: ["img"], cols: 12, rows: 4,
            images: TerminalFrameImages(sourceGeneration: 1, imageRevision: 1, placementRevision: 1, visiblePlacements: [], resources: [key: resource])
        )
        surface.bind(to: ScriptedFrameProvider(sourceID: 707, frame: frame))

        let wakeExp = expectation(description: "Async PNG decode wakes surface invalidation")
        let wakeState = OSAllocatedUnfairLock(initialState: (armed: false, fulfilled: false))
        surface.invalidation.setWakeHandler {
            let shouldFulfill = wakeState.withLock { s -> Bool in
                guard s.armed, !s.fulfilled else { return false }
                s.fulfilled = true; return true
            }
            if shouldFulfill { wakeExp.fulfill() }
        }
        wakeState.withLock { $0.armed = true }
        _ = surface.renderTick(
            tick: TerminalDisplayCadenceTick(timestamp: 1, targetTimestamp: 1.016, duration: 1.0 / 60.0),
            target: target
        )
        wait(for: [wakeExp], timeout: 3.0)
        XCTAssertTrue(renderer.imageCache.containsCachedTexture(for: key, sessionID: 707))
        XCTAssertTrue(surface.invalidation.hasPending)
        surface.invalidate()
    }

    func testC7CrossRowImageZIndexOrderingAndVerticalOrientationForRGBAAndPNG() throws {
        let device = try requireDevice()
        let renderer = try TerminalMetalRenderer(device: device)
        let presentation = TerminalRenderFixtureBuilder.makePresentation(cols: 12, rows: 4, scale: 2.0)
        let layout = presentation.layout.layout

        let redRes = TerminalRenderFixtureBuilder.makeRGBAImageResource(sourceGeneration: 1, resourceID: 10, revision: 1, width: 16, height: 16, rgba: (240, 20, 20, 255))
        let blueRes = TerminalRenderFixtureBuilder.makeRGBAImageResource(sourceGeneration: 1, resourceID: 11, revision: 1, width: 16, height: 16, rgba: (20, 20, 240, 255))
        let row0 = TerminalPreparedRow(identity: 1, layoutRevision: 1, appearanceRevision: 1, overImages: [
            TerminalPreparedImageDraw(placementID: 1, resourceKey: redRes.key, rectX0: 0, rectY0: -32, rectX1: 32, rectY1: 32, zIndex: 5, preserveAspectRatio: false)
        ])
        let row1 = TerminalPreparedRow(identity: 2, layoutRevision: 1, appearanceRevision: 1, overImages: [
            TerminalPreparedImageDraw(placementID: 2, resourceKey: blueRes.key, rectX0: 0, rectY0: 0, rectX1: 32, rectY1: 32, zIndex: 1, preserveAspectRatio: false)
        ])
        let splitRGBARes = TerminalImageResource(
            key: ImageResourceKey(sourceGeneration: 1, resourceID: 20, revision: 1),
            payload: .rgba(bytes: makeTopRedBottomBlueRGBA(width: 16, height: 16), width: 16, height: 16, isPremultiplied: false),
            pixelWidth: 16, pixelHeight: 16
        )
        let splitPNGRes = TerminalImageResource(
            key: ImageResourceKey(sourceGeneration: 1, resourceID: 21, revision: 1),
            payload: .png(try makeTopRedBottomBluePNG(width: 16, height: 16)), pixelWidth: 16, pixelHeight: 16
        )
        let row2 = TerminalPreparedRow(identity: 3, layoutRevision: 1, appearanceRevision: 1, overImages: [
            TerminalPreparedImageDraw(placementID: 3, resourceKey: splitRGBARes.key, rectX0: 48, rectY0: 0, rectX1: 80, rectY1: 32, zIndex: 1, preserveAspectRatio: false),
            TerminalPreparedImageDraw(placementID: 4, resourceKey: splitPNGRes.key, rectX0: 96, rectY0: 0, rectX1: 128, rectY1: 32, zIndex: 1, preserveAspectRatio: false)
        ])
        let scene = TerminalRenderScene(
            revision: 9, sessionID: 1, bindingGeneration: 1,
            contentRevision: 1, layoutRevision: 1, appearanceRevision: 1, interactionRevision: 1, transformRevision: 1,
            layout: layout, clearColor: .black, clearsDefaultBackground: false,
            rows: [
                TerminalPlacedRow(content: row0, absoluteRow: 0, viewportRow: 0, rowOriginYPixels: layout.rowOriginYPixels(viewportRow: 0)),
                TerminalPlacedRow(content: row1, absoluteRow: 1, viewportRow: 1, rowOriginYPixels: layout.rowOriginYPixels(viewportRow: 1)),
                TerminalPlacedRow(content: row2, absoluteRow: 2, viewportRow: 2, rowOriginYPixels: layout.rowOriginYPixels(viewportRow: 2))
            ],
            imageResources: [redRes.key: redRes, blueRes.key: blueRes, splitRGBARes.key: splitRGBARes, splitPNGRes.key: splitPNGRes],
            presentedSnapshot: TerminalPresentedSnapshot(sessionID: 1, bindingGeneration: 1, sceneRevision: 9, layout: layout)
        )
        let cap = try renderer.captureOffscreen(scene: scene, cursorBlinkOn: false)
        let overlapOffset = (48 * cap.bytesPerRow) + (16 * 4)
        XCTAssertGreaterThan(cap.bgraPixels[overlapOffset + 2], 180)
        XCTAssertLessThan(cap.bgraPixels[overlapOffset], 80)
        for x in [64, 112] {
            let topOffset = (70 * cap.bytesPerRow) + (x * 4)
            let botOffset = (88 * cap.bytesPerRow) + (x * 4)
            XCTAssertGreaterThan(cap.bgraPixels[topOffset + 2], 180)
            XCTAssertLessThan(cap.bgraPixels[topOffset], 80)
            XCTAssertGreaterThan(cap.bgraPixels[botOffset], 180)
            XCTAssertLessThan(cap.bgraPixels[botOffset + 2], 80)
        }
    }

    private func makeTopRedBottomBlueRGBA(width: Int, height: Int) -> Data {
        var bytes = Data(count: width * height * 4)
        bytes.withUnsafeMutableBytes { raw in
            guard let ptr = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            for y in 0..<height {
                let isTop = y < (height / 2)
                for x in 0..<width {
                    let i = (y * width + x) * 4
                    ptr[i] = isTop ? 240 : 20; ptr[i + 1] = 20; ptr[i + 2] = isTop ? 20 : 240; ptr[i + 3] = 255
                }
            }
        }
        return bytes
    }

    private func makeTopRedBottomBluePNG(width: Int, height: Int) throws -> Data {
        var bytes = [UInt8](makeTopRedBottomBlueRGBA(width: width, height: height))
        let sRGB = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        let cgImage: CGImage = try bytes.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress,
                  let ctx = CGContext(data: base, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: sRGB, bitmapInfo: bitmapInfo),
                  let image = ctx.makeImage() else { throw XCTSkip("Unable to create CGImage") }
            return image
        }
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else { throw XCTSkip("Unable to create PNG destination") }
        CGImageDestinationAddImage(dest, cgImage, nil)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        return data as Data
    }
    #endif

    func testDiagnosticsRingBufferPercentilesAndAllSignposts() {
        var ring = TerminalTimingRingBuffer(capacity: 100, overBudgetThresholdNs: 80)
        for v: UInt64 in 1...100 { ring.record(nanoseconds: v) }
        let stats = ring.stats()
        XCTAssertEqual(stats.sampleCount, 100); XCTAssertEqual(stats.p50Nanoseconds, 50)
        XCTAssertEqual(stats.p95Nanoseconds, 95); XCTAssertEqual(stats.p99Nanoseconds, 99)
        XCTAssertEqual(stats.maxNanoseconds, 100); XCTAssertEqual(stats.overBudgetCount, 20)
        let signposter = TerminalRenderSignposter()
        for point in TerminalRenderSignpost.allCases {
            let state = signposter.beginInterval(point)
            signposter.endInterval(point, state)
            signposter.emitEvent(point, value: 1)
        }
    }
}
