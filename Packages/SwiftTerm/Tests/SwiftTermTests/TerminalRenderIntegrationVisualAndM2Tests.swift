import Foundation
import XCTest
#if canImport(Metal)
import Metal
#endif
@testable import SwiftTerm

final class TerminalRenderIntegrationVisualAndM2Tests: XCTestCase {
    private static var shouldExportPNG: Bool {
        ProcessInfo.processInfo.environment["AIRTTY_P204_EXPORT_PNG"] == "1"
    }

    private static var evidenceDirectoryURL: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // SwiftTermTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // SwiftTerm
            .deletingLastPathComponent() // Packages
            .deletingLastPathComponent() // repo root
            .appendingPathComponent("docs/refactor/phase-2-evidence", isDirectory: true)
    }

    // MARK: - Tech #7 + S4 + UX #8: Full Palette Lifecycle, OSC Query Parity & Atomic Light/Dark Switch

    func testEndToEndPaletteOSCRoundtripAndAtomicLightDarkSwitch() async throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("Metal device unavailable in test environment")
        }
        let renderer = try TerminalMetalRenderer(device: device)
        let rowModel = TerminalRowModel()
        let driver = RealTerminalParserDriver(options: TerminalOptions(cols: 40, rows: 10, scrollback: 200, queryResponsePolicy: .localFull))
        defer { driver.close() }

        // Single transaction with multiple OSC color changes publishes once; OSC 10/11 queries match snapshot!
        driver.clearRecordedEvents()
        await driver.feedAsync(
            "\u{1b}]10;rgb:eeee/dddd/cccc\u{1b}\\"
            + "\u{1b}]11;rgb:1010/2020/3030\u{1b}\\"
            + "\u{1b}]12;rgb:0000/ffff/0000\u{1b}\\"
            + "\u{1b}]4;1;rgb:ff00/1100/2200\u{1b}\\"
            + "\u{1b}]10;?\u{1b}\\"
            + "\u{1b}[31mRED\u{1b}[0m TEXT"
        )
        var frame = TerminalRenderFrame()
        XCTAssertTrue(driver.source.copyFrame(into: &frame))
        XCTAssertEqual(frame.palette.ansiColor(at: 1), TerminalFrameColor(red: 0xFF00, green: 0x1100, blue: 0x2200))
        XCTAssertEqual(frame.palette.foreground, TerminalFrameColor(red: 0xEEEE, green: 0xDDDD, blue: 0xCCCC))
        XCTAssertEqual(frame.palette.background, TerminalFrameColor(red: 0x1010, green: 0x2020, blue: 0x3030))
        XCTAssertEqual(frame.palette.cursor, TerminalFrameColor(red: 0x0000, green: 0xFFFF, blue: 0x0000))

        let replies = driver.recordedEvents.compactMap { event -> String? in
            if case .send(let data) = event { return String(data: data, encoding: .utf8) }
            return nil
        }
        XCTAssertTrue(replies.contains { $0.contains("10;rgb:eeee/dddd/cccc") }, "OSC 10 query must match TerminalFramePalette")

        // S4 parity: explicit OSC 11 black (0000/0000/0000) on light theme MUST render black, NOT theme white!
        driver.clearRecordedEvents()
        await driver.feedAsync("\u{1b}]11;rgb:0000/0000/0000\u{1b}\\\u{1b}]11;?\u{1b}\\")
        XCTAssertTrue(driver.source.copyFrame(into: &frame))
        var lightPres = TerminalRenderFixtureBuilder.makePresentation(cols: 40, rows: 10, scale: 2.0)
        lightPres.appearance.appearanceRevision += 1
        lightPres.appearance.defaultBackground = TerminalFrameColor(red8: 245, green8: 246, blue8: 250)
        lightPres.appearance.defaultForeground = TerminalFrameColor(red8: 24, green8: 26, blue8: 32)
        lightPres.appearance.isDarkAppearance = false
        let oscBlackScene = rowModel.buildScene(frame: frame, presentation: lightPres, sessionID: 1, bindingGeneration: 1, sceneRevision: 1)
        let oscBlackImg = try renderer.captureOffscreen(scene: oscBlackScene, cursorBlinkOn: false)
        let oscBlackPx = RenderTestImageIO.pixelBGRA(in: oscBlackImg, x: oscBlackImg.width - 4, y: oscBlackImg.height - 4)
        XCTAssertLessThan(oscBlackPx.r, 16, "Explicit OSC 11 black must not be overwritten by light theme background")
        XCTAssertLessThan(oscBlackPx.g, 16)
        XCTAssertLessThan(oscBlackPx.b, 16)

        // Reset OSC 104/110/111/112 -> defaults restored & atomic Light/Dark switch renders pure target background!
        await driver.feedAsync("\u{1b}]104\u{1b}\\\u{1b}]110\u{1b}\\\u{1b}]111\u{1b}\\\u{1b}]112\u{1b}\\")
        XCTAssertTrue(driver.source.copyFrame(into: &frame))
        XCTAssertNil(frame.palette.cursor)

        var darkPres = TerminalRenderFixtureBuilder.makePresentation(cols: 40, rows: 10, scale: 2.0)
        darkPres.appearance.defaultBackground = TerminalFrameColor(red8: 16, green8: 18, blue8: 24)
        darkPres.appearance.defaultForeground = TerminalFrameColor(red8: 235, green8: 238, blue8: 245)
        darkPres.appearance.isDarkAppearance = true

        let darkScene = rowModel.buildScene(frame: frame, presentation: darkPres, sessionID: 1, bindingGeneration: 1, sceneRevision: 2)
        let lightScene = rowModel.buildScene(frame: frame, presentation: lightPres, sessionID: 1, bindingGeneration: 1, sceneRevision: 3)
        let darkImg = try renderer.captureOffscreen(scene: darkScene, cursorBlinkOn: true)
        let lightImg = try renderer.captureOffscreen(scene: lightScene, cursorBlinkOn: true)

        let darkBg = RenderTestImageIO.pixelBGRA(in: darkImg, x: darkImg.width - 4, y: darkImg.height - 4)
        let lightBg = RenderTestImageIO.pixelBGRA(in: lightImg, x: lightImg.width - 4, y: lightImg.height - 4)
        XCTAssertLessThan(darkBg.r, 35)
        XCTAssertGreaterThan(lightBg.r, 230)
    }

    // MARK: - Tech #8: M2 Full-Chain Kitty Direct, Kitty Virtual, Sixel & iTerm2 Images -> Metal Pixels

    func testEndToEndM2ImagesKittyDirectVirtualSixelAndITermLifecycle() async throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("Metal device unavailable in test environment")
        }
        let renderer = try TerminalMetalRenderer(device: device, imageCacheMaxBytes: 1024 * 1024)
        let rowModel = TerminalRowModel()
        let driver = RealTerminalParserDriver(options: TerminalOptions(cols: 40, rows: 12, scrollback: 200))
        defer { driver.close() }

        let metrics = TerminalCellMetrics(widthPoints: 8, heightPoints: 16, scale: 2.0, baselinePoints: 4)
        await driver.setCellMetricsAsync(metrics)
        let pres = TerminalRenderFixtureBuilder.makePresentation(cols: 40, rows: 12, scale: 2.0)

        var greenRGBA = Data(capacity: 16 * 16 * 4)
        for _ in 0..<(16 * 16) { greenRGBA.append(contentsOf: [0x10, 0xF0, 0x20, 0xFF]) }
        await driver.feedAsync("\u{1b}_Ga=T,f=32,s=16,v=16,i=7,p=1,c=2,r=1;\(greenRGBA.base64EncodedString())\u{1b}\\")

        var blueRGBA = Data(capacity: 16 * 16 * 4)
        for _ in 0..<(16 * 16) { blueRGBA.append(contentsOf: [0x15, 0x30, 0xF5, 0xFF]) }
        await driver.feedAsync("\u{1b}[3;1H\u{1b}_Ga=T,f=32,s=16,v=16,i=8,p=1,U=1,c=2,r=1;\(blueRGBA.base64EncodedString())\u{1b}\\")
        await driver.feedAsync("\u{1b}[3;1H\u{1b}[38;5;8m\u{10EEEE}\u{10EEEE}\u{1b}[0m")

        await driver.feedAsync("\u{1b}[6;1H\u{1b}Pq#1;2;100;0;0#1!12~-!12~\u{1b}\\")

        let yellowPNG = try RenderTestImageIO.makeSolidPNGData(width: 16, height: 16, rgba: (0xF5, 0xE5, 0x10, 0xFF))
        await driver.feedAsync("\u{1b}[9;1H\u{1b}]1337;File=inline=1;width=2;height=1;preserveAspectRatio=0:\(yellowPNG.base64EncodedString())\u{07}")

        var frame = TerminalRenderFrame()
        XCTAssertTrue(driver.source.copyFrame(into: &frame))
        XCTAssertGreaterThanOrEqual(frame.images.visiblePlacements.count, 4, "All 4 image types must appear in frame")

        let scene1 = rowModel.buildScene(frame: frame, presentation: pres, sessionID: driver.source.sourceID, bindingGeneration: 1, sceneRevision: 1)
        let img1 = try renderer.captureOffscreen(scene: scene1, cursorBlinkOn: false)

        let greenCount = RenderTestImageIO.countPixelsMatching(in: img1, rect: (0, 0, 40, 40)) { b, g, r, _ in g > 180 && r < 80 && b < 80 }
        let blueCount = RenderTestImageIO.countPixelsMatching(in: img1, rect: (0, 56, 40, 104)) { b, g, r, _ in b > 180 && r < 80 }
        let redCount = RenderTestImageIO.countPixelsMatching(in: img1, rect: (0, 145, 40, 200)) { b, g, r, _ in r > 180 && g < 80 && b < 80 }
        let yellowCount = RenderTestImageIO.countPixelsMatching(in: img1, rect: (0, 240, 40, 300)) { b, g, r, _ in r > 180 && g > 180 && b < 80 }
        XCTAssertGreaterThan(greenCount, 20, "Kitty direct image must render green pixels")
        XCTAssertGreaterThan(blueCount, 20, "Kitty virtual placeholder must render blue pixels")
        XCTAssertGreaterThan(redCount, 20, "Sixel image must render red pixels")
        XCTAssertGreaterThan(yellowCount, 20, "iTerm2 inline PNG must render yellow pixels")

        if Self.shouldExportPNG {
            try RenderTestImageIO.writeBGRAAsPNG(img1, to: Self.evidenceDirectoryURL.appendingPathComponent("p2-04-m2-images.png"))
        }

        // Same-ID Kitty replacement (i=7 green -> magenta) updates pixels immediately.
        var magentaRGBA = Data(capacity: 16 * 16 * 4)
        for _ in 0..<(16 * 16) { magentaRGBA.append(contentsOf: [0xF0, 0x10, 0xF0, 0xFF]) }
        await driver.feedAsync("\u{1b}[1;1H\u{1b}_Ga=T,f=32,s=16,v=16,i=7,p=1,c=2,r=1;\(magentaRGBA.base64EncodedString())\u{1b}\\")
        XCTAssertTrue(driver.source.copyFrame(into: &frame))
        let scene2 = rowModel.buildScene(frame: frame, presentation: pres, sessionID: driver.source.sourceID, bindingGeneration: 1, sceneRevision: 2)
        let img2 = try renderer.captureOffscreen(scene: scene2, cursorBlinkOn: false)
        let magentaCount = RenderTestImageIO.countPixelsMatching(in: img2, rect: (0, 0, 40, 40)) { b, g, r, _ in r > 180 && b > 180 && g < 80 }
        XCTAssertGreaterThan(magentaCount, 20, "Same-ID Kitty image replacement must update GPU pixels")

        // Delete Kitty images & restore checkpoint -> zero old image resurrection!
        let checkpoint = try driver.serializeStateSync()
        try driver.restoreStateSync(checkpoint)
        XCTAssertTrue(driver.source.copyFrame(into: &frame))
        XCTAssertTrue(frame.images.visiblePlacements.isEmpty, "Restored checkpoint must not resurrect old images")
        let scene3 = rowModel.buildScene(frame: frame, presentation: pres, sessionID: driver.source.sourceID, bindingGeneration: 1, sceneRevision: 3)
        let img3 = try renderer.captureOffscreen(scene: scene3, cursorBlinkOn: false)
        let residualMagenta = RenderTestImageIO.countPixelsMatching(in: img3, rect: (0, 0, 40, 40)) { b, g, r, _ in r > 180 && b > 180 && g < 80 }
        XCTAssertEqual(residualMagenta, 0, "Zero old image ghosting after restore")

        // Device rebuild after restore stays valid.
        _ = try renderer.invalidateDevice(newDevice: device)
        let img4 = try renderer.captureOffscreen(scene: scene3, cursorBlinkOn: false)
        XCTAssertEqual(img4.bgraPixels, img3.bgraPixels)
    }

    // MARK: - Tech #11, #12 + UX #7, #11: Full Corpus, Ligatures, Seamless Box/Block, Accessibility & IME

    @MainActor
    func testEndToEndCorpusVisualConsistencyLigaturesProceduralAccessibilityAndIME() async throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("Metal device unavailable in test environment")
        }
        let renderer = try TerminalMetalRenderer(device: device)
        let rowModel = TerminalRowModel()
        let driver = RealTerminalParserDriver(options: TerminalOptions(cols: 44, rows: 12, scrollback: 200))
        defer { driver.close() }

        let corpus = [
            "你好，AirTTY  中文ABC中文",
            "é  👩🏽‍💻  👨‍👩‍👧‍👦  🇨🇳  ✈️",
            "=>  !=  ===  ->  >=",
            "┌──────────┐  █▀▄▌▐░▒▓  \u{E0B0}\u{E0B2}",
            "│ Seamless │  \u{1b}[32mANSI-GREEN\u{1b}[0m",
            "└──────────┘  SearchTarget here",
            String(repeating: "x", count: 43) + "汉"
        ].joined(separator: "\r\n")

        await driver.feedAsync("\u{1b}[?2027h" + corpus + "\u{1b}[?25l")
        driver.guardState.setSearchHighlights(
            [TerminalHighlightRange(startRow: 5, startCol: 14, endRow: 5, endCol: 26)],
            current: TerminalHighlightRange(startRow: 5, startCol: 14, endRow: 5, endCol: 26)
        )

        var frame = TerminalRenderFrame()
        XCTAssertTrue(driver.source.copyFrame(into: &frame))
        XCTAssertNil(frame.cursor, "Hidden normal cursor must be nil")
        XCTAssertFalse(frame.inputAnchor.isCursorVisible)

        var darkPres = TerminalRenderFixtureBuilder.makePresentation(cols: 44, rows: 12, scale: 2.0)
        darkPres.accessibility = TerminalAccessibilityPreferences(
            increasedContrast: true, reduceMotion: false, reduceTransparency: true,
            prefersNonBlinkingCursor: false, differentiateWithoutColor: true
        )
        darkPres.interaction.ime = TerminalIMEComposition(
            text: "中文输入法", selectedUTF16Range: 0..<2, insertionUTF16Offset: 2
        )

        let sceneDark = rowModel.buildScene(frame: frame, presentation: darkPres, sessionID: 1, bindingGeneration: 1, sceneRevision: 1)
        let snap = sceneDark.presentedSnapshot

        let preeditGeom = try XCTUnwrap(snap.preeditGeometry)
        XCTAssertEqual(preeditGeom.text, "中文输入法")
        XCTAssertEqual(preeditGeom.insertionUTF16Offset, 2)
        XCTAssertGreaterThan(preeditGeom.pillRect.width, 0)
        XCTAssertFalse(snap.visibleText().contains("中文输入法"), "IME preedit must not enter terminal content")

        let searchRow = try XCTUnwrap(sceneDark.rows.first { $0.absoluteRow == 5 })
        XCTAssertFalse(searchRow.content.decorationQuads.isEmpty, "Current search hit must emit non-color outline/decoration")

        let captureDark = try renderer.captureOffscreen(scene: sceneDark, cursorBlinkOn: false)
        XCTAssertGreaterThan(
            RenderTestImageIO.countPixelsMatching(in: captureDark) { b, g, r, _ in r > 40 || g > 40 || b > 40 },
            500
        )

        var lightPres = darkPres
        lightPres.appearance.appearanceRevision += 1
        lightPres.appearance.defaultBackground = TerminalFrameColor(red8: 248, green8: 248, blue8: 252)
        lightPres.appearance.defaultForeground = TerminalFrameColor(red8: 20, green8: 22, blue8: 28)
        lightPres.appearance.isDarkAppearance = false
        let sceneLight = rowModel.buildScene(frame: frame, presentation: lightPres, sessionID: 1, bindingGeneration: 1, sceneRevision: 2)
        let captureLight = try renderer.captureOffscreen(scene: sceneLight, cursorBlinkOn: false)

        if Self.shouldExportPNG {
            try RenderTestImageIO.writeBGRAAsPNG(captureDark, to: Self.evidenceDirectoryURL.appendingPathComponent("p2-04-corpus-dark.png"))
            try RenderTestImageIO.writeBGRAAsPNG(captureLight, to: Self.evidenceDirectoryURL.appendingPathComponent("p2-04-corpus-light.png"))
        }

        // Verify ligature break at logical cursor & recovery when cursor leaves (no re-shape on blink/selection).
        await driver.feedAsync("\u{1b}[?25h\u{1b}[3;1H")
        XCTAssertTrue(driver.source.copyFrame(into: &frame))
        var ligPres = TerminalRenderFixtureBuilder.makePresentation(cols: 44, rows: 12, scale: 2.0)
        ligPres.layout.ligaturesEnabled = true
        let ligBroken = rowModel.buildScene(frame: frame, presentation: ligPres, sessionID: 1, bindingGeneration: 1, sceneRevision: 3)
        let row2Broken = try XCTUnwrap(ligBroken.rows.first { $0.absoluteRow == 2 })
        XCTAssertEqual(row2Broken.content.ligatureBreakColumns, 0..<2)

        await driver.feedAsync("\u{1b}[1;1H")
        XCTAssertTrue(driver.source.copyFrame(into: &frame))
        let ligRestored = rowModel.buildScene(frame: frame, presentation: ligPres, sessionID: 1, bindingGeneration: 1, sceneRevision: 4)
        let row2Restored = try XCTUnwrap(ligRestored.rows.first { $0.absoluteRow == 2 })
        XCTAssertNil(row2Restored.content.ligatureBreakColumns)
    }

    // MARK: - UX #5: Anchored Selection Trimming & ED 3 Rejection (Real Metal 100x isolation lives in TerminalRenderIsolationRealMetalTests)

    @MainActor
    func testAnchoredSelectionTrimRejectionAndED3Invalidation() async throws {
        let scrollDriver = RealTerminalParserDriver(options: TerminalOptions(cols: 32, rows: 6, scrollback: 20))
        defer { scrollDriver.close() }
        await scrollDriver.feedAsync((0..<26).map { "hist-\($0)" }.joined(separator: "\r\n"))
        _ = scrollDriver.guardState.scroll(.toLine(0))

        var scrollFrame = TerminalRenderFrame()
        XCTAssertTrue(scrollDriver.source.copyFrame(into: &scrollFrame))
        let rowModel = TerminalRowModel()
        let pres = TerminalRenderFixtureBuilder.makePresentation(cols: 32, rows: 6, scale: 2.0)
        let scene = rowModel.buildScene(frame: scrollFrame, presentation: pres, sessionID: 1, bindingGeneration: 1, sceneRevision: 1)
        let hitStart = try XCTUnwrap(scene.presentedSnapshot.hitTest(point: TerminalPoint(x: 4, y: 8)))
        let hitEnd = try XCTUnwrap(scene.presentedSnapshot.hitTest(point: TerminalPoint(x: 36, y: 8)))
        let anchoredReq = scene.presentedSnapshot.makeAnchoredSelectionRequest(from: hitEnd, to: hitStart)

        // Evict captured top rows before user's request reaches guard -> MUST reject as .rejectedTrimmed!
        await scrollDriver.feedAsync((26..<60).map { "new-\($0)" }.joined(separator: "\r\n"))
        let trimOutcome = scrollDriver.guardState.applyAnchoredSelection(anchoredReq)
        XCTAssertEqual(trimOutcome, .rejectedTrimmed, "Evicted history rows must explicitly reject, never select recycled rows")

        // ED 3 clears scrollback and bumps bufferGeneration -> stale anchor rejected as .rejectedBufferChanged!
        XCTAssertTrue(scrollDriver.source.copyFrame(into: &scrollFrame))
        let sceneFresh = rowModel.buildScene(frame: scrollFrame, presentation: pres, sessionID: 1, bindingGeneration: 1, sceneRevision: 2)
        let freshHit = try XCTUnwrap(sceneFresh.presentedSnapshot.hitTest(point: TerminalPoint(x: 4, y: 8)))
        let freshReq = sceneFresh.presentedSnapshot.makeAnchoredSelectionRequest(from: freshHit, to: freshHit)
        await scrollDriver.feedAsync("\u{1b}[3J")
        XCTAssertEqual(scrollDriver.guardState.applyAnchoredSelection(freshReq), .rejectedBufferChanged)
    }
}
