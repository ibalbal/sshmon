import Foundation
import XCTest
#if canImport(Metal)
import Metal
#endif
#if canImport(QuartzCore)
import QuartzCore
#endif
@testable import SwiftTerm

final class TerminalRenderIntegrationPlatformHostTests: XCTestCase {
    #if os(macOS)
    @MainActor
    func testMacOSVisibleWindowRealMetalPresentationAndResume() async throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("Metal device unavailable in test environment")
        }
        let host = StandaloneMacMetalHost(device: device, widthPoints: 640, heightPoints: 384, paneCount: 1)
        defer { host.teardown() }

        let layer = try XCTUnwrap(host.layers.first)
        let renderer = try TerminalMetalRenderer(device: device)
        let backend = ObservingMetalGPUBackend(renderer: renderer)
        let rowModel = ThreadRecordingRowModel()
        let driver = RealTerminalParserDriver(options: TerminalOptions(cols: 80, rows: 24, scrollback: 2_000))
        let windowThread = TerminalWindowRenderThread(name: "test.macos.visible", view: host.rootView, gpuBackend: backend)
        defer { windowThread.invalidate(); driver.close() }

        let drawableSize = TerminalPixelSize(width: Int(layer.drawableSize.width), height: Int(layer.drawableSize.height))
        let presentation = TerminalRenderFixtureBuilder.makePresentation(cols: 80, rows: 24, scale: Double(host.scale))
        var policy = TerminalSurfacePolicyState(
            isVisible: true, isFocused: true,
            displayMaxRefreshRateHz: host.screenMaxRefreshRateHz, drawableSize: drawableSize
        )
        let surface = TerminalRenderSurface(rowModel: rowModel, gpuBackend: backend, presentation: presentation, policy: policy)
        defer { surface.invalidate() }

        surface.bind(to: driver.source)
        windowThread.attachPane(surface: surface, layer: layer)

        var updatedPres = presentation
        updatedPres.interaction.interactionRevision += 1
        updatedPres.interaction.lastInputEventSequence = 101
        updatedPres.interaction.lastInputActivityTime = .now
        surface.updatePresentation(updatedPres)
        await driver.feedAsync("macOS visible NSWindow Metal nextDrawable frame #1\r\n")

        let locked = StandaloneMacMetalHost.isScreenLocked
        let presented = await backend.asyncSignal.wait(timeout: 5.0) {
            if locked {
                return backend.presentedRecords.contains { $0.event.correlation.isEffectiveContentChange }
                    && backend.completedEvents.contains { $0.succeeded }
            }
            return backend.firstRealPresentation(after: 0) {
                $0.event.correlation.isEffectiveContentChange
                    && ($0.submitted?.snapshot.visibleText().contains("macOS visible NSWindow") ?? false)
            } != nil
        }
        let diagNow = surface.diagnostics.snapshot()
        XCTAssertTrue(
            presented,
            "Real macOS visible NSWindow must run Metal nextDrawable -> GPU -> addPresentedHandler "
                + "(locked=\(locked) submits=\(backend.submissions.count) completed=\(backend.completedEvents.count) "
                + "presented=\(backend.presentedRecords.count) wakeups=\(diagNow.displayLinkWakeups))"
        )
        XCTAssertGreaterThanOrEqual(diagNow.submittedFrames, 1, "Discrete frame must submit immediately via on-demand nextDrawable()")
        XCTAssertFalse(rowModel.sawMainThread, "RowModel must execute off main thread")
        XCTAssertFalse(backend.sawMainThread, "Metal submission must execute off main thread")
        XCTAssertFalse(driver.parserSawMainThread, "Parser must execute off main thread")

        if locked {
            let anyEvt = try XCTUnwrap(backend.presentedEvents.first { $0.correlation.isEffectiveContentChange })
            if anyEvt.presentedTime == 0 {
                XCTAssertEqual(diagNow.presentedFrames, 0, "Diagnostics must never fabricate presentedFrames when presentedTime == 0")
            }
        } else {
            let validRec = try XCTUnwrap(backend.firstRealPresentation(after: 0) {
                $0.event.correlation.isEffectiveContentChange
                    && ($0.submitted?.snapshot.visibleText().contains("macOS visible NSWindow") ?? false)
            })
            XCTAssertGreaterThan(validRec.event.presentedTime, 0)
            XCTAssertEqual(validRec.event.correlation.inputEventSequence, 101)
            XCTAssertGreaterThan(validRec.event.token.sceneRevision, 0)
            let snap = try XCTUnwrap(surface.latestPresentedSnapshot)
            XCTAssertTrue(snap.visibleText().contains("macOS visible NSWindow"))
        }

        // Hide -> zero new submissions -> resume visible -> re-presents WITHOUT new terminal output!
        policy.isVisible = false
        surface.updatePolicy(policy)
        host.setVisible(false)
        windowThread.drainWakeupsSync()
        let presentedBeforeResume = backend.presentedRecordCount

        host.setVisible(true)
        policy.isVisible = true
        surface.updatePolicy(policy)
        let resumed = await backend.asyncSignal.wait(timeout: 5.0) {
            if locked { return backend.presentedRecordCount > presentedBeforeResume }
            return backend.firstRealPresentation(after: presentedBeforeResume) {
                $0.submitted?.snapshot.visibleText().contains("macOS visible NSWindow") ?? false
            } != nil
        }
        XCTAssertTrue(resumed, "Resuming visible window must re-present existing scene without new terminal output")

        // Live window resize -> updates layer & surface without stretching or dropping final size.
        host.resizeWindow(widthPoints: 720, heightPoints: 416)
        let resizedSize = TerminalPixelSize(width: Int(layer.drawableSize.width), height: Int(layer.drawableSize.height))
        var resizedPres = updatedPres
        resizedPres.layout.layoutRevision += 1
        let grid = TerminalLayoutSnapshot.computeGridDimensions(
            drawableSize: resizedSize, scale: Double(host.scale), cellMetrics: resizedPres.layout.layout.cellMetrics
        )
        resizedPres.layout.layout = TerminalLayoutSnapshot(
            revision: resizedPres.layout.layoutRevision, drawableSize: resizedSize, scale: Double(host.scale),
            cellMetrics: resizedPres.layout.layout.cellMetrics, columns: grid.columns, rows: grid.rows
        )
        resizedPres.transform.transformRevision += 1
        resizedPres.transform.drawableSize = resizedSize
        policy.drawableSize = resizedSize
        await driver.resizeAsync(cols: grid.columns, rows: grid.rows)
        let submitsBeforeResize = backend.submissions.count
        let baseBeforeResize = backend.presentedRecordCount
        surface.updatePolicy(policy)
        surface.updatePresentation(resizedPres)

        let resizedPresented = await backend.asyncSignal.wait(timeout: 5.0) {
            if locked {
                return backend.submissions.count > submitsBeforeResize
                    && backend.completedEvents.count >= backend.submissions.count
            }
            return backend.firstRealPresentation(after: baseBeforeResize) {
                $0.submitted?.snapshot.layout.drawableSize == resizedSize
            } != nil
        }
        XCTAssertTrue(resizedPresented, "Final resize geometry must be applied and presented on real CAMetalLayer")
        let offscreenCheck: TerminalOffscreenCaptureResult? = try await withCheckedThrowingContinuation { continuation in
            surface.captureOffscreen(on: windowThread) { continuation.resume(with: $0) }
        }
        XCTAssertEqual(offscreenCheck?.width, resizedSize.width)
        XCTAssertEqual(offscreenCheck?.height, resizedSize.height)
    }

    @MainActor
    func testMacOSMultiWindowThreePaneRealHostAndCrossWindowMigrationWithOwnedRenderer() async throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("Metal device unavailable in test environment")
        }
        let host1 = StandaloneMacMetalHost(device: device, widthPoints: 720, heightPoints: 320, paneCount: 3, origin: CGPoint(x: 40, y: 80))
        let host2 = StandaloneMacMetalHost(device: device, widthPoints: 320, heightPoints: 320, paneCount: 1, origin: CGPoint(x: 800, y: 80))
        defer { host1.teardown(); host2.teardown() }

        // S1: Each window owns its OWN Metal renderer / atlas; NEVER share mutable renderer across window threads!
        let renderer1 = try TerminalMetalRenderer(device: device)
        let backend1 = ObservingMetalGPUBackend(renderer: renderer1)
        let renderer2 = try TerminalMetalRenderer(device: device)
        let backend2 = ObservingMetalGPUBackend(renderer: renderer2)
        let thread1 = TerminalWindowRenderThread(name: "test.macos.win1", view: host1.rootView, gpuBackend: backend1)
        let thread2 = TerminalWindowRenderThread(name: "test.macos.win2", view: host2.rootView, gpuBackend: backend2)
        defer { thread1.invalidate(); thread2.invalidate() }

        let drivers = (0..<3).map {
            RealTerminalParserDriver(options: TerminalOptions(cols: 30, rows: 16, scrollback: 200), label: "test.win.parser.\($0)")
        }
        defer { drivers.forEach { $0.close() } }

        let rowModels = (0..<3).map { _ in ThreadRecordingRowModel() }
        var surfaces: [TerminalRenderSurface] = []
        for i in 0..<3 {
            let layer = host1.layers[i]
            let size = TerminalPixelSize(width: Int(layer.drawableSize.width), height: Int(layer.drawableSize.height))
            let pres = TerminalRenderFixtureBuilder.makePresentation(cols: 30, rows: 16, scale: Double(host1.scale))
            let surface = TerminalRenderSurface(
                rowModel: rowModels[i], gpuBackend: backend1, presentation: pres,
                policy: TerminalSurfacePolicyState(displayMaxRefreshRateHz: host1.screenMaxRefreshRateHz, drawableSize: size)
            )
            surface.bind(to: drivers[i].source)
            thread1.attachPane(surface: surface, layer: layer)
            surfaces.append(surface)
            await drivers[i].feedAsync("win1-pane-\(i) active\r\n")
        }
        let allSurfaces = surfaces
        defer { allSurfaces.forEach { $0.invalidate() } }

        let locked = StandaloneMacMetalHost.isScreenLocked
        let win1Ready = await backend1.asyncSignal.wait(timeout: 5.0) {
            if locked {
                let sessions = Set(backend1.submissions.map(\.sessionID))
                return drivers.allSatisfy { sessions.contains($0.source.sourceID) }
            }
            return allSurfaces.allSatisfy { $0.diagnostics.snapshot().presentedFrames >= 1 }
        }
        XCTAssertTrue(win1Ready)
        XCTAssertEqual(rowModels[0].threadIDs, rowModels[1].threadIDs)
        XCTAssertEqual(rowModels[1].threadIDs, rowModels[2].threadIDs)
        XCTAssertFalse(rowModels[0].sawMainThread)

        // Migrate pane 2 from Window 1 (backend1/thread1) -> Window 2 (backend2/thread2) via atomic movePane (S1)!
        let movedSurface = surfaces[2]
        let oldSurfGen = movedSurface.activeGenerations.surfaceGeneration
        let oldWin1SubmitThreads = backend1.submitThreadIDs
        let targetLayer = host2.replaceLayer(atPaneIndex: 0, backgroundColor: CGColor(srgbRed: 0.06, green: 0.07, blue: 0.10, alpha: 1.0))
        let movedPres = TerminalRenderFixtureBuilder.makePresentation(cols: 30, rows: 16, scale: Double(host2.scale))
        movedSurface.updatePresentation(movedPres)
        movedSurface.updatePolicy(TerminalSurfacePolicyState(
            displayMaxRefreshRateHz: host2.screenMaxRefreshRateHz,
            drawableSize: TerminalPixelSize(width: Int(targetLayer.drawableSize.width), height: Int(targetLayer.drawableSize.height))
        ))
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            TerminalWindowRenderThread.movePane(surface: movedSurface, from: thread1, to: thread2, layer: targetLayer) {
                cont.resume()
            }
        }
        await drivers[2].feedAsync("moved-to-win2-owned-renderer\r\n")

        XCTAssertGreaterThan(movedSurface.activeGenerations.surfaceGeneration, oldSurfGen)
        XCTAssertEqual(thread1.attachedPaneCount, 2)
        XCTAssertEqual(thread2.attachedPaneCount, 1)
        let win2Presented = await backend2.asyncSignal.wait(timeout: 5.0) {
            if locked {
                return backend2.submissions.contains { $0.visibleText.contains("moved-to-win2-owned-renderer") }
            }
            return backend2.firstRealPresentation(after: 0) {
                $0.submitted?.snapshot.visibleText().contains("moved-to-win2-owned-renderer") ?? false
            } != nil
        }
        XCTAssertTrue(win2Presented, "Migrated session must render on Window 2's own TerminalMetalRenderer (backend2)")
        XCTAssertEqual(rowModels[2].threadIDs.count, 2, "Migrated pane must now execute on Window 2's distinct render thread")
        XCTAssertEqual(backend1.submitThreadIDs, oldWin1SubmitThreads, "Window 1's renderer must NEVER be touched by Window 2's thread")
        XCTAssertTrue(backend2.submitThreadIDs.isDisjoint(with: backend1.submitThreadIDs), "Each renderer must belong exclusively to its window thread")
    }
    #endif

    #if os(iOS)
    @MainActor
    func testIOSMinimalUIKitHostRealGuardToMetalPipelineAndShaderLibrary() async throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("Metal device unavailable on this iOS Simulator runtime")
        }
        let library = try MetalPipelineSet.makeLibrary(device: device)
        for fn in MetalPipelineSet.requiredShaderFunctions {
            XCTAssertNotNil(library.makeFunction(name: fn), "iOS metallib must expose \(fn)")
        }
        let pipelineSet = try MetalPipelineSet(device: device, colorPixelFormat: MetalPipelineSet.preferredColorPixelFormat)
        XCTAssertEqual(pipelineSet.colorPixelFormat, .bgra8Unorm_srgb)

        let host = StandaloneIOSMetalHost(device: device, widthPoints: 390, heightPoints: 320, paneCount: 1)
        defer { host.teardown() }
        let layer = try XCTUnwrap(host.layers.first)

        let renderer = try TerminalMetalRenderer(device: device)
        let backend = ObservingMetalGPUBackend(renderer: renderer)
        let rowModel = ThreadRecordingRowModel()
        let driver = RealTerminalParserDriver(options: TerminalOptions(cols: 44, rows: 16, scrollback: 1_000))
        let windowThread = TerminalWindowRenderThread(name: "test.ios.host", gpuBackend: backend, cadenceClockFactory: { FakeTerminalDisplayCadenceClock() })
        defer { windowThread.invalidate(); driver.close() }

        let drawableSize = TerminalPixelSize(width: Int(layer.drawableSize.width), height: Int(layer.drawableSize.height))
        let presentation = TerminalRenderFixtureBuilder.makePresentation(cols: 44, rows: 16, scale: Double(host.scale))
        let policy = TerminalSurfacePolicyState(displayMaxRefreshRateHz: 60, drawableSize: drawableSize)
        let surface = TerminalRenderSurface(rowModel: rowModel, gpuBackend: backend, presentation: presentation, policy: policy)
        defer { surface.invalidate() }

        let drawableSource = FakeTerminalDrawableSource(size: drawableSize, maximumDrawableCount: 3)
        surface.bind(to: driver.source)
        windowThread.attachPane(surface: surface, drawableSource: drawableSource)

        await driver.feedAsync("iOS Host 你好，AirTTY => != ┌──┐ █▀▄\r\n")
        windowThread.drainWakeupsSync()

        let tick = TerminalDisplayCadenceTick(timestamp: 1.0, targetTimestamp: 1.016, duration: 0.016, tickIndex: 1)
        _ = windowThread.deliverCadenceTickSync(tick)
        let completed = await backend.asyncSignal.wait(timeout: 5.0) {
            backend.completedEvents.count >= 1
        }
        XCTAssertTrue(completed)
        XCTAssertFalse(driver.parserSawMainThread)
        XCTAssertFalse(rowModel.sawMainThread)
        XCTAssertFalse(backend.sawMainThread)

        // B7: Headless/simulator GPU completion MUST NOT fabricate positive presentedTime or formal presentedFrames!
        XCTAssertTrue(backend.submissions.contains { $0.visibleText.contains("iOS Host 你好，AirTTY") })
        XCTAssertTrue(backend.presentedEvents.allSatisfy { $0.presentedTime == 0 }, "Headless target must never fabricate positive presentedTime")
        XCTAssertEqual(surface.diagnostics.snapshot().presentedFrames, 0)

        var frame = TerminalRenderFrame()
        _ = driver.source.copyFrame(into: &frame)
        let scene = TerminalRowModel().buildScene(frame: frame, presentation: presentation, sessionID: driver.source.sourceID, bindingGeneration: 1, sceneRevision: 1)
        let offscreen = try renderer.captureOffscreen(scene: scene, cursorBlinkOn: true)
        XCTAssertEqual(offscreen.width, presentation.transform.drawableSize.width)
        XCTAssertEqual(offscreen.height, presentation.transform.drawableSize.height)
        XCTAssertGreaterThan(
            RenderTestImageIO.countPixelsMatching(in: offscreen) { b, g, r, _ in r > 40 || g > 40 || b > 40 },
            100
        )
    }
    #endif

    func testCrossPlatformDeterministicGeometryAndProceduralPixelDigest() async throws {
        #if canImport(Metal)
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("Metal device unavailable")
        }
        let renderer = try TerminalMetalRenderer(device: device)
        let rowModel = TerminalRowModel()
        let driver = RealTerminalParserDriver(options: TerminalOptions(cols: 24, rows: 6, scrollback: 100))
        defer { driver.close() }

        let metrics = TerminalCellMetrics(widthPoints: 8, heightPoints: 16, scale: 2.0, baselinePoints: 4)
        await driver.setCellMetricsAsync(metrics)
        var raw = Data(capacity: 4 * 4 * 4)
        for _ in 0..<16 { raw.append(contentsOf: [0x20, 0xCC, 0x40, 0xFF]) }
        await driver.feedAsync(
            "┌────────┐\r\n"
            + "│\u{1b}[48;2;200;40;60m  RED   \u{1b}[0m│\r\n"
            + "└────────┘\r\n"
            + "█▀▄░▒▓\r\n"
            + "\u{1b}_Ga=T,f=32,s=4,v=4,i=31,p=1,c=2,r=1;\(raw.base64EncodedString())\u{1b}\\"
        )
        var frame = TerminalRenderFrame()
        XCTAssertTrue(driver.source.copyFrame(into: &frame))
        var pres = TerminalRenderFixtureBuilder.makePresentation(cols: 24, rows: 6, scale: 2.0)
        pres.layout.font = TerminalFontDescription(postScriptName: "Menlo-Regular", pointSize: 13.0)
        pres.appearance.defaultBackground = TerminalFrameColor(red8: 16, green8: 20, blue8: 28)
        pres.appearance.defaultForeground = TerminalFrameColor(red8: 230, green8: 235, blue8: 240)

        let scene = rowModel.buildScene(frame: frame, presentation: pres, sessionID: 99, bindingGeneration: 1, sceneRevision: 1)
        let capture = try renderer.captureOffscreen(scene: scene, cursorBlinkOn: false)

        let redPx = RenderTestImageIO.pixelBGRA(in: capture, x: 2 * 16 + 8, y: 1 * 32 + 16)
        XCTAssertGreaterThan(redPx.r, 185); XCTAssertLessThan(redPx.g, 55); XCTAssertLessThan(redPx.b, 75)
        let imgPx = RenderTestImageIO.pixelBGRA(in: capture, x: 8, y: 4 * 32 + 16)
        XCTAssertGreaterThan(imgPx.g, 185); XCTAssertLessThan(imgPx.r, 50)

        let bgCount = scene.rows.reduce(0) { $0 + $1.content.backgroundQuads.count }
        let glyphCount = scene.rows.reduce(0) { $0 + $1.content.glyphs.count }
        let procGlyphs: [TerminalPreparedGlyph] = scene.rows.flatMap { row in
            row.content.glyphs.filter { if case .procedural = $0.key { return true }; return false }
        }
        let imageCount = scene.rows.reduce(0) {
            $0 + $1.content.underImages.count + $1.content.placeholderImages.count + $1.content.overImages.count
        }
        XCTAssertGreaterThanOrEqual(procGlyphs.count, 20)
        XCTAssertEqual(imageCount, 1); XCTAssertEqual(scene.imageResources.count, 1)

        var geomSig: UInt64 = 14695981039346656037
        for g in procGlyphs {
            if case .procedural(let codePoint, let cw, let ch, let bt, let sm, _) = g.key {
                geomSig ^= UInt64(codePoint); geomSig &*= 1099511628211
                geomSig ^= UInt64(cw ^ (ch << 8) ^ (bt << 16) ^ (sm << 20)); geomSig &*= 1099511628211
            }
            geomSig ^= UInt64(bitPattern: Int64(g.originX.rounded())); geomSig &*= 1099511628211
            geomSig ^= UInt64(bitPattern: Int64(g.originY.rounded())); geomSig &*= 1099511628211
        }
        #if os(macOS)
        let platform = "macOS"
        #elseif os(iOS)
        let platform = "iOS"
        #else
        let platform = "other"
        #endif
        print(
            "P2-04-PARITY platform=\(platform) size=\(capture.width)x\(capture.height) "
                + "rows=\(scene.rows.count) bgs=\(bgCount) glyphs=\(glyphCount) procGlyphs=\(procGlyphs.count) "
                + "images=\(imageCount) procGeomHash=\(String(format: "%016llx", geomSig)) "
                + "redRGB=\(redPx.r),\(redPx.g),\(redPx.b) imgRGB=\(imgPx.r),\(imgPx.g),\(imgPx.b)"
        )
        #else
        throw XCTSkip("Metal unavailable")
        #endif
    }
}
