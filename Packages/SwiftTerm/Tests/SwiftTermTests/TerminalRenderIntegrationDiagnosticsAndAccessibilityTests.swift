import Foundation
import XCTest
#if canImport(Metal)
import Metal
#endif
@testable import SwiftTerm

/// S9 Verification:
/// 1. All 5 `TerminalAccessibilityPreferences` fields + system `accentColor` have observable effects without full re-shaping.
/// 2. `TerminalRenderDiagnostics` separates normal / fault / diagnostic modes, records display cadence & zero PII.
/// 3. Visible Debug HUD overlay view (<= 4 Hz, default OFF, zero invalidation, zero idle extension) + full-window PNG export.
/// 4. Real 10-stage `os_signpost` workload exercising all 10 mandatory intervals (`ParseSlice`..`ResizeReflow`) for `xctrace`.
final class TerminalRenderIntegrationDiagnosticsAndAccessibilityTests: XCTestCase {
    private static var repoRootURL: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // SwiftTermTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // SwiftTerm
            .deletingLastPathComponent() // Packages
            .deletingLastPathComponent() // repo root
    }

    private static var hudEvidenceDirectoryURL: URL {
        repoRootURL.appendingPathComponent("docs/refactor/phase-2-evidence/p2-04-r1-hud", isDirectory: true)
    }

    // MARK: - S9.1: All 5 Accessibility Preferences + Accent Color Without Full Re-Shaping

    @MainActor
    func testAllFiveAccessibilityPreferencesAndAccentColorObservableWithoutReshaping() async throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("Metal device unavailable")
        }
        let renderer = try TerminalMetalRenderer(device: device)
        let rowModel = TerminalRowModel()
        let driver = RealTerminalParserDriver(options: TerminalOptions(cols: 44, rows: 10, scrollback: 200))
        defer { driver.close() }

        await driver.feedAsync(
            "DefaultText \u{1b}[32mANSI-GREEN\u{1b}[0m \u{1b}]8;;https://airtty.local\u{07}LinkItem\u{1b}]8;;\u{07}\r\n"
            + "SearchTarget line two\r\n"
            + "SelectionRow line three\r\n"
        )
        driver.guardState.setSelection(TerminalSelectionRange(startRow: 2, startCol: 0, endRow: 2, endCol: 12))
        driver.guardState.setSearchHighlights(
            [TerminalHighlightRange(startRow: 1, startCol: 0, endRow: 1, endCol: 12)],
            current: TerminalHighlightRange(startRow: 1, startCol: 0, endRow: 1, endCol: 12)
        )
        var frame = TerminalRenderFrame()
        XCTAssertTrue(driver.source.copyFrame(into: &frame))

        var basePres = TerminalRenderFixtureBuilder.makePresentation(cols: 44, rows: 10, scale: 2.0)
        basePres.appearance.clearsDefaultBackground = true
        basePres.appearance.backgroundOpacity = 0.55
        basePres.appearance.defaultBackground = TerminalFrameColor(red8: 34, green8: 38, blue8: 46)
        basePres.appearance.defaultForeground = TerminalFrameColor(red8: 150, green8: 154, blue8: 162)
        basePres.appearance.accentColor = TerminalFrameColor(red8: 0, green8: 122, blue8: 255)
        basePres.appearance.linkPolicy = .always
        basePres.interaction.hoveredLink = TerminalHoveredLink(absoluteRow: 0, columns: 23..<31, url: "https://airtty.local")

        let baseScene = rowModel.buildScene(frame: frame, presentation: basePres, sessionID: 1, bindingGeneration: 1, sceneRevision: 1)
        let shapedAfterWarm = rowModel.metrics.shapedRows
        XCTAssertGreaterThan(shapedAfterWarm, 0)

        // (1) increasedContrast: boosts AirTTY default/selection/search/cursor contrast, preserves ANSI, ZERO re-shape!
        var contrastPres = basePres
        contrastPres.appearance.appearanceRevision += 1
        contrastPres.accessibility.increasedContrast = true
        let contrastScene = rowModel.buildScene(frame: frame, presentation: contrastPres, sessionID: 1, bindingGeneration: 1, sceneRevision: 2)
        XCTAssertEqual(rowModel.metrics.shapedRows, shapedAfterWarm, "increasedContrast must NOT trigger full row re-shaping")
        let baseImg = try renderer.captureOffscreen(scene: baseScene, cursorBlinkOn: true)
        let contrastImg = try renderer.captureOffscreen(scene: contrastScene, cursorBlinkOn: true)
        XCTAssertNotEqual(baseImg.bgraPixels, contrastImg.bgraPixels, "increasedContrast must produce observable pixel contrast change")
        // Verify ANSI-GREEN foreground glyph color on row 0 is NOT rewritten by increasedContrast (§5.2.1).
        let baseAnsiRow = try XCTUnwrap(baseScene.rows.first { $0.absoluteRow == 0 })
        let contrastAnsiRow = try XCTUnwrap(contrastScene.rows.first { $0.absoluteRow == 0 })
        let baseGreenGlyph = baseAnsiRow.content.glyphs.first { $0.color.g > 0.3 && $0.color.r < 0.2 }
        let contrastGreenGlyph = contrastAnsiRow.content.glyphs.first { $0.color.g > 0.3 && $0.color.r < 0.2 }
        XCTAssertNotNil(baseGreenGlyph, "ANSI green text must be present in row 0")
        XCTAssertEqual(baseGreenGlyph?.color, contrastGreenGlyph?.color, "increasedContrast must NEVER alter ANSI colors")

        // (2) reduceTransparency: forces clearColor.a == 1.0 even when clearsDefaultBackground=true & opacity=0.55, ZERO re-shape!
        var opaquePres = basePres
        opaquePres.appearance.appearanceRevision += 1
        opaquePres.accessibility.reduceTransparency = true
        let opaqueScene = rowModel.buildScene(frame: frame, presentation: opaquePres, sessionID: 1, bindingGeneration: 1, sceneRevision: 3)
        XCTAssertEqual(rowModel.metrics.shapedRows, shapedAfterWarm, "reduceTransparency must NOT trigger full row re-shaping")
        XCTAssertEqual(baseScene.clearColor.a, 0.0, accuracy: 0.01)
        XCTAssertEqual(opaqueScene.clearColor.a, 1.0, accuracy: 0.001, "reduceTransparency must enforce fully opaque background")

        // (3) differentiateWithoutColor: adds non-color outline/decoration quads on current search match, ZERO re-shape!
        var diffPres = basePres
        diffPres.appearance.appearanceRevision += 1
        diffPres.accessibility.differentiateWithoutColor = true
        let diffScene = rowModel.buildScene(frame: frame, presentation: diffPres, sessionID: 1, bindingGeneration: 1, sceneRevision: 4)
        XCTAssertEqual(rowModel.metrics.shapedRows, shapedAfterWarm, "differentiateWithoutColor must NOT trigger full row re-shaping")
        let baseSearchDecs = baseScene.rows.first { $0.absoluteRow == 1 }?.content.decorationQuads.count ?? 0
        let diffSearchDecs = diffScene.rows.first { $0.absoluteRow == 1 }?.content.decorationQuads.count ?? 0
        XCTAssertGreaterThanOrEqual(diffSearchDecs, baseSearchDecs)
        XCTAssertGreaterThan(diffSearchDecs, 0, "differentiateWithoutColor must emit non-color outline/border decorations")

        // (4) prefersNonBlinkingCursor: suppresses cursor blink phase transitions in scheduler without re-shaping!
        let clock = TestTerminalRenderClock()
        let scheduler = TerminalFrameScheduler(clock: clock)
        let nonBlinkPolicy = TerminalSurfacePolicyState(isVisible: true, isFocused: true, accessibility: TerminalAccessibilityPreferences(prefersNonBlinkingCursor: true))
        var blinkPres = basePres
        blinkPres.accessibility.prefersNonBlinkingCursor = true
        _ = rowModel.buildScene(frame: frame, presentation: blinkPres, sessionID: 1, bindingGeneration: 1, sceneRevision: 5)
        XCTAssertEqual(rowModel.metrics.shapedRows, shapedAfterWarm, "prefersNonBlinkingCursor must NOT trigger full row re-shaping")
        let d0 = scheduler.evaluate(policy: nonBlinkPolicy, interaction: blinkPres.interaction, cursorPresent: true, cursorModeBlinks: true, hasPendingWork: false, at: clock.now)
        clock.advance(by: .milliseconds(500))
        let d1 = scheduler.evaluate(policy: nonBlinkPolicy, interaction: blinkPres.interaction, cursorPresent: true, cursorModeBlinks: true, hasPendingWork: false, at: clock.now)
        XCTAssertTrue(d0.cursorBlinkOn && d1.cursorBlinkOn, "prefersNonBlinkingCursor must keep cursor solid")
        XCTAssertFalse(d1.blinkPhaseChanged, "prefersNonBlinkingCursor must suppress blink phase toggles")

        // (5) reduceMotion: observable effect on TerminalRenderScene.prefersReducedMotion & snaps subrowOffset to 0 WITHOUT re-shaping!
        XCTAssertFalse(baseScene.prefersReducedMotion)
        var motionPres = basePres
        motionPres.appearance.appearanceRevision += 1
        motionPres.transform.transformRevision += 1
        motionPres.transform.subrowOffset = 5.5
        motionPres.accessibility.reduceMotion = true
        let motionScene = rowModel.buildScene(frame: frame, presentation: motionPres, sessionID: 1, bindingGeneration: 1, sceneRevision: 6)
        XCTAssertEqual(rowModel.metrics.shapedRows, shapedAfterWarm, "reduceMotion must NOT trigger full row re-shaping")
        XCTAssertTrue(motionScene.prefersReducedMotion, "reduceMotion preference must propagate visibly into TerminalRenderScene")
        XCTAssertEqual(motionScene.layout.subrowOffset, 0.0, accuracy: 0.001, "reduceMotion must snap subrowOffset to 0")

        // (6) System accentColor change: updates TerminalRenderScene.accentColor & IME/overlay WITHOUT full re-shaping!
        var accentPres = basePres
        accentPres.appearance.appearanceRevision += 1
        accentPres.appearance.accentColor = TerminalFrameColor(red8: 255, green8: 45, blue8: 85)
        accentPres.interaction.ime = TerminalIMEComposition(text: "A", selectedUTF16Range: 0..<1, insertionUTF16Offset: 1)
        let accentScene = rowModel.buildScene(frame: frame, presentation: accentPres, sessionID: 1, bindingGeneration: 1, sceneRevision: 7)
        XCTAssertEqual(rowModel.metrics.shapedRows, shapedAfterWarm, "accentColor change must NOT trigger full row re-shaping")
        XCTAssertNotEqual(accentScene.accentColor, baseScene.accentColor, "System accentColor must update scene accentColor")
        XCTAssertGreaterThan(accentScene.accentColor.r, 0.8, "Updated red accentColor must appear in linear scene color")
    }

    // MARK: - S9.2: Mode-Separated Diagnostics, Privacy, Visible Debug HUD Overlay & Full-Window Screenshot

    @MainActor
    func testDiagnosticsModeSeparationPrivacyAndVisibleDebugHUDScreenshot() async throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("Metal device unavailable")
        }

        // Verify strict mode separation (normal vs faultInjection vs diagnostic) & zero PII!
        let diag = TerminalRenderDiagnostics(ringCapacity: 64, frameBudgetNs: 16_666_667)
        diag.updateDisplayMaxRefreshRateHz(60)
        diag.setMode(.normal)
        diag.recordCopy(changed: true, copiedLines: 24, lockWait: .microseconds(12), lockHold: .microseconds(45), totalCopy: .microseconds(80))
        diag.recordSubmission(encodeDuration: .microseconds(320), inFlightFrames: 1, maxInFlightFrames: 3)
        diag.recordGPUCompletion(succeeded: true, gpuDuration: .microseconds(1_200), inFlightFrames: 0)
        let tok = TerminalSubmissionToken(sessionID: 1, surfaceGeneration: 1, deviceGeneration: 1, bindingGeneration: 1, sceneRevision: 1, submissionID: 1)
        let corr = TerminalPresentationCorrelation(submissionID: 1, sourceID: 1, sceneRevision: 1, presentedTime: 100.016, isEffectiveContentChange: true)
        diag.recordPresentation(event: TerminalGPUPresentedEvent(token: tok, presentedTime: 100.016, correlation: corr), inputToPresentDuration: .milliseconds(16))
        diag.recordPresentation(event: TerminalGPUPresentedEvent(token: tok, presentedTime: 100.032667, correlation: corr), inputToPresentDuration: .milliseconds(17))

        diag.setMode(.faultInjection)
        diag.recordFailedSubmission(isRetry: true)
        diag.recordPresentation(event: TerminalGPUPresentedEvent(token: tok, presentedTime: 0, correlation: corr))
        diag.setMode(.diagnostic)
        diag.recordDisplayLinkWakeup()
        diag.setMode(.normal)

        let reports = diag.allModeReports()
        XCTAssertEqual(reports[.normal]?.snapshot.presentedFrames, 2)
        XCTAssertEqual(reports[.normal]?.snapshot.failedSubmissions, 0, "Fault-injection failures must NEVER pollute normal bucket")
        XCTAssertEqual(reports[.normal]?.snapshot.droppedFrames, 0)
        XCTAssertGreaterThan(reports[.normal]?.measuredDisplayCadenceHz ?? 0, 50.0)
        XCTAssertEqual(reports[.faultInjection]?.snapshot.failedSubmissions, 1)
        XCTAssertEqual(reports[.faultInjection]?.snapshot.droppedFrames, 1)
        XCTAssertEqual(reports[.diagnostic]?.snapshot.displayLinkWakeups, 1)

        // Verify recordSubmissionCorrelation scrubs terminal snapshot text to nil (zero PII).
        let dummySnap = TerminalPresentedSnapshot(sessionID: 1, visibleLines: [
            TerminalPresentedLine(identity: 1, absoluteRow: 0, historyRow: 0, viewportRow: 0, text: "TOP-SECRET-PASSWORD", isWrappedFromPrevious: false, cellMappings: [], lineRect: .zero)
        ])
        diag.recordSubmissionCorrelation(TerminalSubmissionCorrelationRecord(token: tok, correlation: corr, presentedSnapshot: dummySnap))
        XCTAssertTrue(diag.recentSubmissionRecords.allSatisfy { $0.presentedSnapshot == nil }, "Diagnostics must never retain terminal text snapshots")

        #if DEBUG && os(macOS)
        let host = StandaloneMacMetalHost(device: device, widthPoints: 780, heightPoints: 440, paneCount: 1)
        defer { host.teardown() }
        let hudView = host.attachDebugHUD(widthPoints: 650, heightPoints: 196)
        XCTAssertTrue(hudView.isHidden, "Visible Debug HUD must be OFF/hidden by default")
        XCTAssertFalse(hudView.hud.isEnabled)

        let layer = try XCTUnwrap(host.layers.first)
        let renderer = try TerminalMetalRenderer(device: device)
        let backend = ObservingMetalGPUBackend(renderer: renderer)
        let windowThread = TerminalWindowRenderThread(name: "test.debug.hud", view: host.rootView, gpuBackend: backend)
        defer { windowThread.invalidate() }
        let driver = RealTerminalParserDriver(options: TerminalOptions(cols: 88, rows: 24, scrollback: 1_000))
        defer { driver.close() }
        await driver.feedAsync(
            "\u{1b}[1;36mAirTTY Shared Metal Render Kernel · Debug HUD Verification\u{1b}[0m\r\n"
            + "你好，AirTTY  中文ABC  => != === -> >=  ┌────────┐ █▀▄\r\n"
            + "\u{1b}[32mSECRET-DO-NOT-LOG-IN-HUD-999\u{1b}[0m\r\n"
        )

        let size = TerminalPixelSize(width: Int(layer.drawableSize.width), height: Int(layer.drawableSize.height))
        var pres = TerminalRenderFixtureBuilder.makePresentation(cols: 88, rows: 24, scale: Double(host.scale))
        pres.accessibility.prefersNonBlinkingCursor = true
        var hudPolicy = TerminalSurfacePolicyState(
            isVisible: true, isFocused: true, displayMaxRefreshRateHz: host.screenMaxRefreshRateHz, drawableSize: size,
            accessibility: TerminalAccessibilityPreferences(prefersNonBlinkingCursor: true)
        )
        let surface = TerminalRenderSurface(
            rowModel: TerminalRowModel(), gpuBackend: backend, presentation: pres,
            policy: hudPolicy
        )
        defer { surface.invalidate() }
        surface.diagnostics.updateDisplayMaxRefreshRateHz(host.screenMaxRefreshRateHz)
        surface.bind(to: driver.source)
        windowThread.attachPane(surface: surface, layer: layer)

        for step in 0..<6 {
            await driver.feedAsync("Live frame \(step) -> Metal nextDrawable telemetry sample\r\n")
            await RenderTestOneShotTimer.wait(duration: .milliseconds(25))
        }
        let locked = StandaloneMacMetalHost.isScreenLocked
        _ = await backend.asyncSignal.wait(timeout: 5.0) {
            locked ? backend.submissions.count >= 2 : surface.diagnostics.snapshot().presentedFrames >= 2
        }

        // Wait for idle pause, then enable visible Debug HUD and prove ZERO terminal invalidation & ZERO extra GPU submits!
        // Under a locked display (CGSSessionScreenIsLocked=1), WindowServer returns presentedTime==0 so B6 intentionally
        // retries every 500 ms while policy.isAppActive remains true; reflect actual inactive screen-lock policy here so
        // B6 retries pause cleanly while proving the HUD itself triggers 0 invalidations and 0 GPU submits.
        if locked {
            hudPolicy.isAppActive = false
            surface.updatePolicy(hudPolicy)
            windowThread.drainWakeupsSync()
        }
        await RenderTestOneShotTimer.wait(duration: .milliseconds(650))
        windowThread.drainWakeupsSync()
        _ = surface.invalidation.takePending()
        let submitsBeforeHUD = backend.submissions.count
        hudView.setEnabled(true, paneLabel: "Pane 1", diagnostics: surface.diagnostics, mode: .normal)
        XCTAssertFalse(hudView.isHidden)
        await RenderTestOneShotTimer.wait(duration: .milliseconds(600))
        XCTAssertFalse(surface.invalidation.hasPending, "Enabling/refreshing Debug HUD must NEVER invalidate terminal surface")
        XCTAssertEqual(backend.submissions.count, submitsBeforeHUD, "Active Debug HUD must NEVER extend idle window or trigger GPU submits")
        XCTAssertLessThanOrEqual(hudView.hud.refreshCount, 4, "Debug HUD refresh cadence must be <= 4 Hz")

        let hudText = hudView.displayedText
        XCTAssertTrue(hudText.contains("Cadence:"))
        XCTAssertTrue(hudText.contains("LockWait"))
        XCTAssertTrue(hudText.contains("LockHold"))
        XCTAssertTrue(hudText.contains("Shape"))
        XCTAssertTrue(hudText.contains("Encode"))
        XCTAssertTrue(hudText.contains("GPUComp"))
        XCTAssertTrue(hudText.contains("Interact"))
        XCTAssertTrue(hudText.contains("Cache:"))
        XCTAssertFalse(hudText.contains("SECRET-DO-NOT-LOG-IN-HUD-999"), "HUD must NEVER display terminal text or secrets")

        if ProcessInfo.processInfo.environment["AIRTTY_P204_EXPORT_HUD"] == "1" {
            let captured: TerminalOffscreenCaptureResult? = try await withCheckedThrowingContinuation { continuation in
                surface.captureOffscreen(on: windowThread) { continuation.resume(with: $0) }
            }
            let capture = try XCTUnwrap(captured)
            let outURL = Self.hudEvidenceDirectoryURL.appendingPathComponent("debug-hud-macos.png")
            try hudView.captureFullWindowPNG(metalCapture: capture, in: host.rootView, scale: host.scale, to: outURL)
            let attrs = try FileManager.default.attributesOfItem(atPath: outURL.path)
            XCTAssertGreaterThan((attrs[.size] as? UInt64) ?? 0, 5_000, "Exported Debug HUD screenshot must be non-empty PNG")
            print("P2-04-HUD-SCREENSHOT path=\(outURL.path) bytes=\((attrs[.size] as? UInt64) ?? 0)")
        }
        hudView.stop()
        #endif
    }

    // MARK: - S9.3: Real 10-Stage Signpost Workload for Instruments (`xctrace`) Trace Capture

    #if os(macOS)
    @MainActor
    func testSignpostAllTenStagesWorkload() async throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("Metal device unavailable")
        }
        let host = StandaloneMacMetalHost(device: device, widthPoints: 640, heightPoints: 384, paneCount: 1)
        defer { host.teardown() }
        let layer = try XCTUnwrap(host.layers.first)
        let renderer = try TerminalMetalRenderer(device: device)
        let backend = ObservingMetalGPUBackend(renderer: renderer)
        let windowThread = TerminalWindowRenderThread(name: "test.signpost.10stages", view: host.rootView, gpuBackend: backend)
        defer { windowThread.invalidate() }
        let driver = RealTerminalParserDriver(options: TerminalOptions(cols: 80, rows: 24, scrollback: 2_000))
        defer { driver.close() }

        let size = TerminalPixelSize(width: Int(layer.drawableSize.width), height: Int(layer.drawableSize.height))
        var pres = TerminalRenderFixtureBuilder.makePresentation(cols: 80, rows: 24, scale: Double(host.scale))
        var policy = TerminalSurfacePolicyState(displayMaxRefreshRateHz: host.screenMaxRefreshRateHz, drawableSize: size)
        let surface = TerminalRenderSurface(rowModel: TerminalRowModel(), gpuBackend: backend, presentation: pres, policy: policy)
        defer { surface.invalidate() }
        surface.bind(to: driver.source)
        windowThread.attachPane(surface: surface, layer: layer)

        // 1. ParseSlice + ViewportLockWait + FrameCopy + RowShape + PrepareTextures + MetalEncode + GPUComplete + Presented
        var raw = Data(capacity: 8 * 8 * 4)
        for _ in 0..<64 { raw.append(contentsOf: [0x20, 0xE0, 0x50, 0xFF]) }
        let kittySeq = "\u{1b}_Ga=T,f=32,s=8,v=8,i=91,p=1,c=2,r=1;\(raw.base64EncodedString())\u{1b}\\"
        for i in 0..<8 {
            await driver.feedAsync("Signpost frame \(i) 你好 => != ┌──┐ \(i == 0 ? kittySeq : "")\r\n")
            _ = driver.guardState.scroll(.lines(0))
            await RenderTestOneShotTimer.wait(duration: .milliseconds(30))
        }
        let locked = StandaloneMacMetalHost.isScreenLocked
        let initialOk = await backend.asyncSignal.wait(timeout: 5.0) {
            locked ? backend.completedEvents.count >= 4 : surface.diagnostics.snapshot().presentedFrames >= 4
        }
        XCTAssertTrue(initialOk, "Initial signpost frames must present (presented=\(surface.diagnostics.snapshot().presentedFrames))")

        // 2. SurfaceResume (hide pane -> visible resume without new output, preserving key window occlusion state)
        policy.isVisible = false
        surface.updatePolicy(policy)
        host.setPaneVisible(false, at: 0)
        windowThread.drainWakeupsSync()
        await RenderTestOneShotTimer.wait(duration: .milliseconds(50))
        let beforeResume = backend.presentedRecordCount
        host.setPaneVisible(true, at: 0)
        policy.isVisible = true
        surface.updatePolicy(policy)
        let resumeOk = await backend.asyncSignal.wait(timeout: 5.0) {
            locked ? backend.presentedRecordCount > beforeResume : backend.firstRealPresentation(after: beforeResume) { _ in true } != nil
        }
        XCTAssertTrue(
            resumeOk,
            "SurfaceResume must re-present cleanly (recordsAfter=\(backend.presentedRecordCount - beforeResume) winVisible=\(host.window.isVisible) occluded=\(!host.window.occlusionState.contains(.visible)) key=\(host.window.isKeyWindow))"
        )

        // 3. ResizeReflow (resize terminal cols/rows + present resized layout)
        await driver.resizeAsync(cols: 96, rows: 28)
        host.resizeWindow(widthPoints: 768, heightPoints: 448)
        let resized = TerminalPixelSize(width: Int(layer.drawableSize.width), height: Int(layer.drawableSize.height))
        pres.layout.layoutRevision += 1
        pres.layout.layout = TerminalLayoutSnapshot(
            revision: pres.layout.layoutRevision, drawableSize: resized, scale: Double(host.scale),
            cellMetrics: pres.layout.layout.cellMetrics, columns: 96, rows: 28
        )
        pres.transform.transformRevision += 1
        pres.transform.drawableSize = resized
        policy.drawableSize = resized
        let beforeResizeDone = backend.completedEvents.count
        surface.updatePolicy(policy)
        surface.updatePresentation(pres)
        await driver.feedAsync("Post-resize signpost frame\r\n")
        let resizedDone = await backend.asyncSignal.wait(timeout: 5.0) { backend.completedEvents.count > beforeResizeDone }
        XCTAssertTrue(resizedDone, "Post-resize frame must complete on GPU")
        await driver.resizeAsync(cols: 80, rows: 24)
        print("P2-04-SIGNPOST-WORKLOAD submits=\(backend.submissions.count) completed=\(backend.completedEvents.count) presented=\(surface.diagnostics.snapshot().presentedFrames)")
    }
    #endif
}
