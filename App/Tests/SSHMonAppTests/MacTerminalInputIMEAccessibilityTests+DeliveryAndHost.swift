import AppKit
import Foundation
@testable import SSHMonCore
@testable import SwiftTerm
import XCTest
@testable import SSHMonApp

extension MacTerminalInputIMEAccessibilityTests {

    // MARK: - 5. Semantic Command Gutter Locked to TerminalPresentedSnapshot & Safe Command Output Copy (§4.4 #4)

    func testSemanticCommandGutterUsesPresentedSnapshotLineRectAndSafeCommandOutputCopy() async throws {
        let host = StubMacTerminalSurfaceHost(frame: NSRect(x: 0, y: 0, width: 640, height: 320))
        let snap = MacTerminalSnapshotFixture.makeSnapshot(
            lines: ["$ ls", "file.swift", "$ make test", "PASS"],
            viewportStartLine: 10,
            cellHeight: 18.0,
            insets: TerminalEdgeInsets(top: 6, leading: 0, bottom: 0, trailing: 0),
            subrowOffset: 3.5
        )
        host.latestPresentedSnapshot = snap

        let block1 = SemanticCommandBlock(
            id: 101,
            phase: .finished,
            promptRowRange: 10...10,
            promptStartCol: 0,
            commandRowRange: 10...10,
            commandStartCol: 2,
            outputRowRange: 11...11,
            commandText: "ls",
            exitCode: 0,
            startTime: Date(),
            endTime: Date()
        )
        let block2 = SemanticCommandBlock(
            id: 102,
            phase: .finished,
            promptRowRange: 12...12,
            promptStartCol: 0,
            commandRowRange: 12...12,
            commandStartCol: 2,
            outputRowRange: 13...13,
            commandText: "make test",
            exitCode: 2,
            startTime: Date(),
            endTime: Date()
        )
        let driver = RecordingMacTerminalSessionDriver()
        driver.state.semanticRevision = 7
        driver.semanticSnapshotResult = TerminalSemanticSnapshot(
            sessionID: driver.id,
            revision: 7,
            bufferGeneration: 1,
            reflowGeneration: 0,
            historyTrimBaseline: 0,
            blocks: [block1, block2]
        )
        driver.commandOutputHandler = { blockID, revision, includeCommand in
            guard revision == 7 else { throw TerminalSemanticReadError.stale }
            return includeCommand ? "$ make test\nPASS" : "PASS"
        }

        let clipboard = TestInMemoryClipboard()
        let shell = SSHShellView(frame: NSRect(x: 12, y: 4, width: 640, height: 320))
        shell.clipboard = clipboard
        shell.bind(driver: driver, surfaceHost: host)
        await shell.refreshSemanticSnapshot()

        let gutter = SemanticCommandGutterView(frame: NSRect(x: 0, y: 0, width: 664, height: 328))
        gutter.terminal = shell
        gutter.refresh(terminalFrame: shell.frame)

        XCTAssertEqual(gutter.visibleMarkers.count, 2)
        let line10 = try XCTUnwrap(snap.line(forAbsoluteRow: 10))
        let line12 = try XCTUnwrap(snap.line(forAbsoluteRow: 12))
        let expectedTerminalTop = gutter.bounds.height - shell.frame.maxY
        XCTAssertEqual(gutter.visibleMarkers[0].topY, expectedTerminalTop + CGFloat(line10.lineRect.minY), accuracy: 0.01)
        XCTAssertEqual(gutter.visibleMarkers[1].topY, expectedTerminalTop + CGFloat(line12.lineRect.minY), accuracy: 0.01)

        // Valid revision copies command output cleanly; stale revision fails safely without mutating clipboard.
        let copied = await shell.copyCommandBlockOutput(block2, revision: 7, includeCommand: false)
        XCTAssertTrue(copied)
        XCTAssertEqual(clipboard.string(forType: .string), "PASS")

        let staleCopy = await shell.copyCommandBlockOutput(block2, revision: 6, includeCommand: false)
        XCTAssertFalse(staleCopy)
        XCTAssertEqual(clipboard.string(forType: .string), "PASS")
    }

    // MARK: - 6. WorkbenchReviewPaste Targeted Delivery & B1 Regression Cases Migrated to driver.deliver (§4.4 #5)

    func testWorkbenchReviewPasteTargetedDeliveryAndB1Regressions() async throws {
        // Real TerminalSessionCore 1 (designated recipient) vs Core 2 (another pane).
        let (core1, transport1, _, _, dir1) = try await makeRealCoreForInputTests(role: .controller)
        let (core2, transport2, _, _, dir2) = try await makeRealCoreForInputTests(role: .controller)
        defer {
            Task { await core1.detach(); await core2.detach() }
            removeTemporaryDirectory(dir1)
            removeTemporaryDirectory(dir2)
        }

        let target1 = try XCTUnwrap(core1.writeTarget)
        let target2 = try XCTUnwrap(core2.writeTarget)

        // 1. Multiline note while bracketedPasteMode == false -> .rejected(.bracketedPasteRequired), ZERO writes.
        let noBracketResult = await WorkbenchReviewPaste.deliver("line 1\nline 2", to: core1, target: target1)
        XCTAssertEqual(noBracketResult, .rejected(.bracketedPasteRequired))
        let writesAfterReject = transport1.immediatePayloads
        XCTAssertTrue(writesAfterReject.isEmpty, "Multiline review must never split lines when bracketed paste is off")

        // 2. Enable bracketed paste on core1 & core2; deliver using target1 writes ONLY to core1 (never core2).
        transport1.emitOutput("\u{1b}[?2004h")
        transport2.emitOutput("\u{1b}[?2004h")
        try await transport1.waitForOutput(in: core1)
        try await transport2.waitForOutput(in: core2)

        let okResult = await WorkbenchReviewPaste.deliver("check designated delivery\nsecond line", to: core1, target: target1)
        guard case .written(let writtenBytes) = okResult else {
            return XCTFail("Expected .written, got \(okResult)")
        }
        XCTAssertGreaterThan(writtenBytes, 0)
        let writes1 = transport1.immediatePayloads
        let writes2 = transport2.immediatePayloads
        XCTAssertEqual(writes1.count, 1)
        XCTAssertTrue(writes2.isEmpty, "Targeted delivery must never leak to another session")
        let decoded1 = String(decoding: writes1[0], as: UTF8.self)
        XCTAssertTrue(decoded1.hasPrefix("\u{1b}[200~"))
        XCTAssertTrue(decoded1.hasSuffix("\u{1b}[201~"))
        XCTAssertTrue(decoded1.contains("check designated delivery"))

        // 3. Wrong target (target2 passed to core1) -> .rejected(.wrongSession).
        let wrongSessionResult = await WorkbenchReviewPaste.deliver("wrong-pane", to: core1, target: target2)
        XCTAssertEqual(wrongSessionResult, .rejected(.wrongSession))

        // 4. B1 Observer -> Start as controller to capture a valid target, then demote to exclusive observer:
        //    writeTarget becomes nil, captured target is rejected, and promoted controller with transport error returns .indeterminate; retry succeeds.
        let (obsCore, obsTransport, _, _, dir3) = try await makeRealCoreForInputTests(role: .controller, writeMode: "exclusive")
        defer {
            Task { await obsCore.detach() }
            removeTemporaryDirectory(dir3)
        }
        obsTransport.emitOutput("\u{1b}[?2004h")
        try await obsTransport.waitForOutput(in: obsCore)
        let capturedBeforeDemote = try XCTUnwrap(obsCore.writeTarget)

        obsTransport.emitControl(.observer, writeMode: "exclusive")
        try await waitUntilMainActor("demoted to read-only observer") { !obsCore.state.canWrite && obsCore.writeTarget == nil }
        XCTAssertNil(obsCore.writeTarget, "Read-only observer must not vend a writable target")

        let obsReject = await WorkbenchReviewPaste.deliver("observer-blocked", to: obsCore, target: capturedBeforeDemote)
        XCTAssertEqual(obsReject, .rejected(.notWritable))

        // Promote back to controller -> writeTarget becomes available (old target invalidated by permission revocation).
        obsTransport.emitControl(.controller, writeMode: "exclusive")
        try await waitUntilMainActor("observer promoted to controller") { obsCore.state.canWrite && obsCore.writeTarget != nil }
        let staleAfterRevoke = await WorkbenchReviewPaste.deliver("stale-after-revoke", to: obsCore, target: capturedBeforeDemote)
        guard case .rejected = staleAfterRevoke else {
            return XCTFail("Target captured before permission loss must stay rejected after re-promotion, got \(staleAfterRevoke)")
        }
        let promotedTarget = try XCTUnwrap(obsCore.writeTarget)

        // Scripted transport write error returns .indeterminate (never swallowed as success).
        let writeErr = AirTTYConnError(code: .policyDenied, message: "write denied")
        obsTransport.setNextWriteError(writeErr)
        let errResult = await WorkbenchReviewPaste.deliver("error-not-swallowed", to: obsCore, target: promotedTarget)
        XCTAssertEqual(errResult, .indeterminate(writeErr))

        // Subsequent delivery after transient error succeeds with .written.
        let retryResult = await WorkbenchReviewPaste.deliver("after-promotion", to: obsCore, target: promotedTarget)
        guard case .written = retryResult else {
            return XCTFail("Expected .written after promotion, got \(retryResult)")
        }
    }

    // MARK: - 7. SSHTerminalAppearance Layout Metrics, Presentation Builder & Increased Contrast

    func testAppearanceLayoutMetricsMonotonicAndIncreasedContrastOnlyModifiesDefaults() {
        let input = MacTerminalAppearanceInput(
            fontFamily: SSHTerminalAppearance.systemMonoID,
            baseFontSize: 13,
            lineHeightMultiplier: 1.12,
            themeIDLight: TerminalColorTheme.catppuccinLatte.rawValue,
            themeIDDark: TerminalColorTheme.p10kDark.rawValue,
            ligaturesEnabled: true,
            cursorStyle: .steadyBlock,
            osc52Policy: .allow,
            scrollbackLines: 10_000,
            isDarkAppearance: true,
            accessibility: TerminalAccessibilityPreferences(increasedContrast: false)
        )
        let highContrastInput = MacTerminalAppearanceInput(
            fontFamily: input.fontFamily,
            baseFontSize: input.baseFontSize,
            lineHeightMultiplier: input.lineHeightMultiplier,
            themeIDLight: input.themeIDLight,
            themeIDDark: input.themeIDDark,
            ligaturesEnabled: input.ligaturesEnabled,
            cursorStyle: input.cursorStyle,
            osc52Policy: input.osc52Policy,
            scrollbackLines: input.scrollbackLines,
            isDarkAppearance: true,
            accessibility: TerminalAccessibilityPreferences(increasedContrast: true)
        )

        let font = SSHTerminalAppearance.presentationBuilder.fontDescription(for: input)
        let metrics = SSHTerminalAppearance.layoutMetrics.cellMetrics(for: font, backingScale: 2.0)
        XCTAssertGreaterThan(metrics.widthPoints, 0)
        XCTAssertGreaterThan(metrics.heightPoints, 0)

        var previousCols = 0
        for width in stride(from: 20.0, through: 900.0, by: 7.0) {
            let snap = SSHTerminalAppearance.layoutMetrics.layoutSnapshot(
                revision: 1,
                boundsSize: CGSize(width: width, height: 320),
                backingScale: 2.0,
                font: font,
                contentInsets: .zero,
                subrowOffset: 0
            )
            XCTAssertGreaterThanOrEqual(snap.columns, 2)
            XCTAssertGreaterThanOrEqual(snap.rows, 1)
            XCTAssertGreaterThanOrEqual(snap.columns, previousCols, "Columns must grow monotonically as width expands")
            previousCols = snap.columns
        }

        let normalPalette = SSHTerminalAppearance.presentationBuilder.enginePalette(for: input)
        let highContrastPalette = SSHTerminalAppearance.presentationBuilder.enginePalette(for: highContrastInput)
        XCTAssertEqual(normalPalette.ansi16.count, 16)
        XCTAssertEqual(normalPalette.ansi16, highContrastPalette.ansi16, "increasedContrast must NEVER rewrite ANSI 16 colors")
    }

    // MARK: - 8. VoiceOver Snapshot Deduplication & TerminalContainer Cross-Window Render Thread Move

    func testVoiceOverReadsPresentedSnapshotAndDeduplicatesByTextContentRevision() {
        let host = StubMacTerminalSurfaceHost(frame: NSRect(x: 0, y: 0, width: 640, height: 320))
        host.latestPresentedSnapshot = MacTerminalSnapshotFixture.makeSnapshot(
            lines: ["hello", "world"],
            textContentRevision: 4
        )
        let driver = RecordingMacTerminalSessionDriver(writable: false)
        driver.state.title = "prod-api"
        let shell = SSHShellView(frame: NSRect(x: 0, y: 0, width: 640, height: 320))
        shell.bind(driver: driver, surfaceHost: host)

        XCTAssertEqual(shell.accessibilityRole(), .textArea)
        XCTAssertEqual(shell.accessibilityValue() as? String, "hello\nworld")
        XCTAssertEqual(shell.accessibilityLabel(), "prod-api，旁观只读")
        XCTAssertTrue(shell.notifyAccessibilityIfTextContentChanged())
        // Same textContentRevision (e.g., cursor blink or pure theme change) must NOT re-post.
        XCTAssertFalse(shell.notifyAccessibilityIfTextContentChanged())

        host.latestPresentedSnapshot = MacTerminalSnapshotFixture.makeSnapshot(
            lines: ["hello", "updated"],
            textContentRevision: 5
        )
        XCTAssertTrue(shell.notifyAccessibilityIfTextContentChanged())
        XCTAssertEqual(shell.accessibilityValue() as? String, "hello\nupdated")
    }

    func testTerminalContainerCoordinatesWindowRenderThreadAttachAndMovePane() async throws {
        _ = NSApplication.shared
        let threadA = TerminalWindowRenderThread(name: "test.05cc.windowA")
        let threadB = TerminalWindowRenderThread(name: "test.05cc.windowB")
        defer {
            threadA.invalidate()
            threadB.invalidate()
        }

        final class WindowProvider: NSObject, NSWindowDelegate, MacWindowRenderThreadProviding {
            let windowRenderThread: TerminalWindowRenderThread?
            let displayMaxRefreshRateHz: Int = 120
            var cadenceRefreshedViews: [ObjectIdentifier] = []
            var cadenceRefreshCount: Int { cadenceRefreshedViews.count }
            init(_ thread: TerminalWindowRenderThread) { self.windowRenderThread = thread }
            func refreshDisplayCadence(for view: NSView) {
                cadenceRefreshedViews.append(ObjectIdentifier(view))
            }
            func captureOffscreen(surface: TerminalRenderSurface, completion: @escaping @Sendable (Result<TerminalOffscreenCaptureResult?, Error>) -> Void) {
                completion(.success(nil))
            }
        }
        final class CountingSurfaceView: MacTerminalSurfaceView {
            var windowAttachEvents: [ObjectIdentifier: Int] = [:]
            var backingPropertyEvents: [ObjectIdentifier: Int] = [:]
            override func viewDidMoveToWindow() {
                if let window {
                    windowAttachEvents[ObjectIdentifier(window), default: 0] += 1
                }
                super.viewDidMoveToWindow()
            }
            override func viewDidChangeBackingProperties() {
                if let window {
                    backingPropertyEvents[ObjectIdentifier(window), default: 0] += 1
                }
                super.viewDidChangeBackingProperties()
            }
        }
        final class DummyBackend: TerminalGPUBackend {
            let deviceGeneration: UInt64 = 1
            let inFlightCount: Int = 0
            let maxInFlightFrames: Int = 3
            let glyphAtlasBytes: Int = 0
            let imageTextureBytes: Int = 0
            func prepareResources(for scene: TerminalRenderScene) -> TerminalResourcePrepareResult {
                .ready(atlasGeneration: 1, glyphAtlasBytes: 0, imageTextureBytes: 0)
            }
            func submit(
                scene: TerminalRenderScene,
                cursorBlinkOn: Bool,
                token: TerminalSubmissionToken,
                correlation: TerminalPresentationCorrelation,
                target: TerminalGPURenderTarget,
                onComplete: @escaping @Sendable (TerminalGPUCompletionEvent) -> Void,
                onPresented: @escaping @Sendable (TerminalGPUPresentedEvent) -> Void
            ) -> TerminalGPUSubmissionOutcome {
                .skipped(reason: .surfaceUnavailable)
            }
            func submit(
                scene: TerminalRenderScene,
                cursorBlinkOn: Bool,
                token: TerminalSubmissionToken,
                correlation: TerminalPresentationCorrelation,
                target: TerminalGPURenderTarget,
                onComplete: @escaping @Sendable (TerminalGPUCompletionEvent) -> Void,
                onPresented: @escaping @Sendable (TerminalGPUPresentedEvent) -> Void,
                onNonScreenComplete: @escaping @Sendable (TerminalGPUNonScreenCompletionEvent) -> Void
            ) -> TerminalGPUSubmissionOutcome {
                .skipped(reason: .surfaceUnavailable)
            }
            func invalidateDeviceResources() -> UInt64 { deviceGeneration }
            func invalidateSessionResources(sessionID: UInt64) {}
            func captureOffscreen(scene: TerminalRenderScene, cursorBlinkOn: Bool) throws -> TerminalOffscreenCaptureResult {
                throw NSError(domain: "DummyBackend", code: 1)
            }
            func captureOffscreenAsync(scene: TerminalRenderScene, cursorBlinkOn: Bool, completion: @escaping @Sendable (Result<TerminalOffscreenCaptureResult, Error>) -> Void) {
                completion(.failure(NSError(domain: "DummyBackend", code: 1)))
            }
        }

        // Render-thread handoff is owned solely by `MacTerminalSurfaceView` (no duplicate owner on `TerminalContainer`).
        let surfaceView = CountingSurfaceView(
            frame: NSRect(x: 0, y: 0, width: 400, height: 240),
            gpuBackend: DummyBackend()
        )
        let driver = RecordingMacTerminalSessionDriver()
        let shell = SSHShellView(frame: NSRect(x: 0, y: 0, width: 400, height: 240))
        shell.bind(driver: driver, surfaceHost: surfaceView)
        let container = TerminalContainer(terminal: shell)

        let provA = WindowProvider(threadA)
        let winA = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 420, height: 260), styleMask: [.titled], backing: .buffered, defer: false)
        winA.isReleasedWhenClosed = false
        winA.delegate = provA
        winA.contentView = container
        defer { winA.close() }

        func drainRenderThread(_ thread: TerminalWindowRenderThread) async {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                thread.detachPane(surfaceID: 0) { _ in cont.resume() }
            }
        }

        await drainRenderThread(threadA)
        let winAID = ObjectIdentifier(winA)
        let expectedWinARefreshes = (surfaceView.windowAttachEvents[winAID] ?? 0)
            + (surfaceView.backingPropertyEvents[winAID] ?? 0)
        XCTAssertEqual(threadA.attachedPaneCount, 1)
        XCTAssertEqual(surfaceView.windowAttachEvents[winAID], 1, "Initial window attach must happen exactly once")
        XCTAssertEqual(provA.cadenceRefreshCount, expectedWinARefreshes, "Every cadence refresh must map 1:1 to a surface lifecycle event")
        XCTAssertTrue(
            provA.cadenceRefreshedViews.allSatisfy { $0 == ObjectIdentifier(surfaceView) },
            "Sole handoff owner must be MacTerminalSurfaceView (zero calls from TerminalContainer)"
        )

        // Layout-only container pass must emit ZERO extra cadence refreshes; explicit backing change emits +1.
        let beforeLayoutCount = provA.cadenceRefreshCount
        container.needsLayout = true
        container.layoutSubtreeIfNeeded()
        XCTAssertEqual(provA.cadenceRefreshCount, beforeLayoutCount)
        surfaceView.viewDidChangeBackingProperties()
        XCTAssertEqual(provA.cadenceRefreshCount, beforeLayoutCount + 1)
        let provACountBeforeMove = provA.cadenceRefreshCount

        // Move container to window B -> `MacTerminalSurfaceView` migrates pane from threadA to threadB.
        let provB = WindowProvider(threadB)
        let winB = NSWindow(contentRect: NSRect(x: 40, y: 40, width: 420, height: 260), styleMask: [.titled], backing: .buffered, defer: false)
        winB.isReleasedWhenClosed = false
        winB.delegate = provB
        container.removeFromSuperview()
        winB.contentView = container
        defer { winB.close() }

        await drainRenderThread(threadA)
        await drainRenderThread(threadB)
        let winBID = ObjectIdentifier(winB)
        let expectedWinBRefreshes = (surfaceView.windowAttachEvents[winBID] ?? 0)
            + (surfaceView.backingPropertyEvents[winBID] ?? 0)
        XCTAssertEqual(threadA.attachedPaneCount, 0)
        XCTAssertEqual(threadB.attachedPaneCount, 1)
        XCTAssertEqual(surfaceView.windowAttachEvents[winBID], 1, "Window migration attach must happen exactly once")
        XCTAssertEqual(provB.cadenceRefreshCount, expectedWinBRefreshes)
        XCTAssertEqual(provA.cadenceRefreshCount, provACountBeforeMove, "Detached window A must receive zero refreshes during move")
        XCTAssertTrue(
            provB.cadenceRefreshedViews.allSatisfy { $0 == ObjectIdentifier(surfaceView) },
            "Sole handoff owner after move must remain MacTerminalSurfaceView"
        )
    }
}
