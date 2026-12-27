#if os(macOS)
import AppKit
import Foundation
import os
import XCTest
@testable import SwiftTerm

final class TerminalInputLatencyRegressionTests: XCTestCase {
    private final class LayoutSpyDelegate: MacTerminalViewEventDelegate {
        var layouts: [TerminalLayoutSnapshot] = []
        var reservedTopInsets: [Double] = []
        func terminalView(_ view: NSView, didEmitInput input: MacTerminalViewInput) {}
        func terminalView(_ view: NSView, didRequestSelection action: MacTerminalSelectionAction) {}
        func terminalView(_ view: NSView, didRequestScroll request: TerminalScrollRequest) {}
        func terminalView(_ view: NSView, didRequestSearch query: TerminalSearchQuery?) {}
        func terminalView(_ view: NSView, didRequestMoveSearch step: TerminalSearchStep, generation: UInt64) {}
        func terminalView(_ view: NSView, didUpdateIMEComposition composition: TerminalIMEComposition?) {}
        func terminalView(_ view: NSView, didChangeReservedTopInset topInset: Double) {
            _ = view
            reservedTopInsets.append(topInset)
        }
        func terminalView(_ view: NSView, didChangeLayout layout: TerminalLayoutSnapshot) {
            _ = view
            layouts.append(layout)
        }
    }

    // MARK: - 1. Unified Cell Metrics & Host-Deferred Layout Zero Ping-Pong

    @MainActor
    func testUnifiedLayoutCalculatorMatchesSurfaceViewAcrossFontsScalesAndCacheInvalidation() {
        var families = ["Menlo"]
        if Set(NSFontManager.shared.availableFontFamilies).contains("MesloLGS NF") {
            families.append("MesloLGS NF")
        }

        let bounds = CGSize(width: 800, height: 480)
        for family in families {
            for pointSize in [12.0, 13.0, 14.0] {
                let font = TerminalFontDescription(
                    familyName: family,
                    pointSize: pointSize,
                    lineHeightMultiplier: 1.12
                )
                for scale in [1.0, 2.0] {
                    let calcMetrics = MacTerminalLayoutCalculator.cellMetrics(for: font, backingScale: scale)
                    let surfaceMetrics = MacTerminalSurfaceView.computeCellMetrics(for: font, backingScale: scale)
                    XCTAssertEqual(calcMetrics, surfaceMetrics, "\(family) \(pointSize)pt @\(scale)x metrics must match")

                    let calcLayout = MacTerminalLayoutCalculator.layoutSnapshot(
                        revision: 7,
                        boundsSize: bounds,
                        backingScale: scale,
                        font: font
                    )
                    let surfaceLayout = MacTerminalSurfaceView.computeLayoutSnapshot(
                        revision: 7,
                        boundsSize: bounds,
                        backingScale: scale,
                        font: font
                    )
                    XCTAssertEqual(calcLayout, surfaceLayout, "\(family) \(pointSize)pt @\(scale)x layout must match")
                }
            }
        }

        let genBefore = MacTerminalLayoutCalculator.fontRegistryGeneration
        let menlo13 = TerminalFontDescription(familyName: "Menlo", pointSize: 13.0, lineHeightMultiplier: 1.12)
        let beforeInvalidate = MacTerminalLayoutCalculator.cellMetrics(for: menlo13, backingScale: 2.0)
        MacTerminalLayoutCalculator.invalidateFontMetricsCache()
        XCTAssertGreaterThan(MacTerminalLayoutCalculator.fontRegistryGeneration, genBefore)
        let afterInvalidate = MacTerminalLayoutCalculator.cellMetrics(for: menlo13, backingScale: 2.0)
        XCTAssertEqual(beforeInvalidate, afterInvalidate)
    }

    @MainActor
    func testDefersLayoutToHostEliminatesLayoutRevisionChurnAndBounceCallbacks() {
        let view = MacTerminalSurfaceView(frame: NSRect(x: 0, y: 0, width: 640, height: 360))
        let spy = LayoutSpyDelegate()
        view.eventDelegate = spy

        XCTAssertTrue(view.isAccessibilityElement())
        view.defersLayoutToHost = true
        XCTAssertFalse(view.isAccessibilityElement(), "Hosted surface defers AX element ownership to SSHShellView")

        let font = TerminalFontDescription(familyName: "Menlo", pointSize: 13.0, lineHeightMultiplier: 1.12)
        let snapshot = MacTerminalLayoutCalculator.layoutSnapshot(
            revision: 1,
            boundsSize: view.bounds.size,
            backingScale: 2.0,
            font: font
        )
        let presentation = TerminalLayoutPresentation(
            layoutRevision: 1,
            layout: snapshot,
            font: font
        )
        view.applyLayout(presentation)
        spy.layouts.removeAll()
        let revisionAfterApply = view.currentLayoutSnapshot.revision

        // Repeated unchanged layout / setFrameSize passes must be complete no-ops.
        for _ in 0..<10 {
            view.setFrameSize(view.frame.size)
            view.layout()
        }
        XCTAssertTrue(spy.layouts.isEmpty, "Host-owned surface must not bounce didChangeLayout back on unchanged layout")
        XCTAssertEqual(view.currentLayoutSnapshot.revision, revisionAfterApply)

        // Standalone mode (defersLayoutToHost == false) must also skip redundant recomputation on unchanged layout.
        view.defersLayoutToHost = false
        view.layout()
        spy.layouts.removeAll()
        let standaloneRevision = view.currentLayoutSnapshot.revision
        for _ in 0..<10 {
            view.layout()
        }
        XCTAssertTrue(spy.layouts.isEmpty, "Standalone surface must not emit duplicate didChangeLayout on unchanged layout")
        XCTAssertEqual(view.currentLayoutSnapshot.revision, standaloneRevision)
    }

    @MainActor
    func testHostedSurfaceRecoversDrawablePolicyAfterZeroBoundsAndReportsFindBarInsetWithoutLayoutBounce() {
        XCTAssertEqual(MacTerminalLayoutCalculator.drawablePixelSize(for: .zero, backingScale: 2.0), .zero)
        XCTAssertEqual(
            MacTerminalLayoutCalculator.drawablePixelSize(for: CGSize(width: 640, height: 360), backingScale: 2.0),
            TerminalPixelSize(width: 1280, height: 720)
        )

        let sizeA = NSSize(width: 640, height: 360)
        let view = MacTerminalSurfaceView(frame: NSRect(origin: .zero, size: sizeA))
        let spy = LayoutSpyDelegate()
        view.eventDelegate = spy
        view.defersLayoutToHost = true

        let font = TerminalFontDescription(familyName: "Menlo", pointSize: 13.0, lineHeightMultiplier: 1.12)
        let snapA = MacTerminalLayoutCalculator.layoutSnapshot(
            revision: 1, boundsSize: sizeA, backingScale: 2.0, font: font
        )
        view.applyLayout(TerminalLayoutPresentation(layoutRevision: 1, layout: snapA, font: font))
        XCTAssertEqual(view.surfacePolicy.drawableSize, snapA.drawableSize)
        spy.layouts.removeAll()
        spy.reservedTopInsets.removeAll()

        // Collapse to .zero -> drawableSize must drop to .zero; restore exact same size A -> drawableSize MUST recover immediately!
        view.setFrameSize(.zero)
        XCTAssertEqual(view.surfacePolicy.drawableSize, .zero)
        view.setFrameSize(sizeA)
        XCTAssertEqual(
            view.surfacePolicy.drawableSize,
            snapA.drawableSize,
            "Hosted surface returning from .zero to identical size A must restore drawableSize without host relayout"
        )
        XCTAssertTrue(spy.layouts.isEmpty)

        // Toggling FindBar while defersLayoutToHost == true must report reservedTopInset ONLY (zero didChangeLayout bounce).
        view.showFindBar(focusField: false)
        view.layout()
        XCTAssertTrue(spy.layouts.isEmpty, "Hosted FindBar toggle must not bounce didChangeLayout")
        XCTAssertGreaterThan(view.reservedTopInsetPoints, 0)
        XCTAssertEqual(spy.reservedTopInsets.last ?? 0, view.reservedTopInsetPoints, accuracy: 0.5)

        view.hideFindBar()
        view.layout()
        XCTAssertTrue(spy.layouts.isEmpty)
        XCTAssertEqual(view.reservedTopInsetPoints, 0)
        XCTAssertEqual(spy.reservedTopInsets.last ?? -1, 0, accuracy: 0.5)
    }

    // MARK: - 2. VoiceOver Gating on Accessibility Adapter

    @MainActor
    func testAccessibilityAdapterSkipsNotificationsWhenAssistiveTechInactive() throws {
        var posted: [NSAccessibility.Notification] = []
        let activeLock = OSAllocatedUnfairLock(initialState: false)
        let adapter = MacTerminalAccessibilityAdapter(
            postNotification: { _, notification in
                posted.append(notification)
            },
            isAccessibilityActive: { activeLock.withLock { $0 } }
        )
        let view = MacTerminalSurfaceView(frame: NSRect(x: 0, y: 0, width: 320, height: 160))
        let layout = TerminalLayoutSnapshot(
            revision: 1,
            drawableSize: TerminalPixelSize(width: 640, height: 320),
            scale: 2.0,
            cellMetrics: .default,
            columns: 40,
            rows: 4
        )
        let snap1 = TerminalPresentedSnapshot(
            sessionID: 1,
            bindingGeneration: 1,
            bufferGeneration: 1,
            historyTrimBaseline: 0,
            viewportStartLine: 0,
            sceneRevision: 1,
            textContentRevision: 1,
            layout: layout,
            visibleLines: [],
            selection: nil,
            inputAnchor: TerminalInputAnchor(col: 0, bufferRow: 0, viewportRow: 0, isPendingWrap: false, isCursorVisible: true),
            insertionPointRect: nil
        )

        XCTAssertFalse(adapter.needsPresentedSnapshotSync)
        adapter.sync(snapshot: snap1, view: view)
        XCTAssertTrue(posted.isEmpty, "Inactive accessibility must emit zero notifications")

        activeLock.withLock { $0 = true }
        XCTAssertTrue(adapter.needsPresentedSnapshotSync)
        adapter.sync(snapshot: snap1, view: view)
        XCTAssertEqual(posted, [.valueChanged])

        // Soft-wrap half-open boundary check: line 0 = [0, 5), soft-wrapped line 1 = [5, 10), hard-newline line 2 = [11, 14).
        let cellW = layout.cellMetrics.widthPoints
        let cellH = layout.cellMetrics.heightPoints
        let makeLine: (Int, String, Bool) -> TerminalPresentedLine = { row, text, wrapped in
            let mappings = (0..<text.count).map { col in
                TerminalCellTextMapping(column: col, columnSpan: 1, utf16Range: col..<(col + 1), graphemeIndex: col)
            }
            let rowRect = TerminalRect(x: 0, y: Double(row) * cellH, width: Double(layout.columns) * cellW, height: cellH)
            let rowTransform = TerminalPresentedLineTransform(
                renderMode: .single,
                rowOriginXPixels: 0,
                rowOriginYPixels: Float(Double(row) * cellH * layout.scale),
                clipRect: rowRect
            )
            return TerminalPresentedLine(
                identity: UInt64(row + 1),
                absoluteRow: row,
                historyRow: row,
                viewportRow: row,
                text: text,
                isWrappedFromPrevious: wrapped,
                cellMappings: mappings,
                lineRect: rowRect,
                lineTransform: rowTransform
            )
        }
        let wrappedSnap = TerminalPresentedSnapshot(
            sessionID: 2, bindingGeneration: 1, bufferGeneration: 1, historyTrimBaseline: 0,
            viewportStartLine: 0, sceneRevision: 1, textContentRevision: 2, layout: layout,
            visibleLines: [makeLine(0, "abcde", false), makeLine(1, "fghij", true), makeLine(2, "xyz", false)],
            selection: nil,
            inputAnchor: TerminalInputAnchor(col: 0, bufferRow: 0, viewportRow: 0, isPendingWrap: false, isCursorVisible: true),
            insertionPointRect: nil
        )
        XCTAssertEqual(adapter.accessibilityValue(for: wrappedSnap), "abcdefghij\nxyz")
        XCTAssertEqual(adapter.accessibilityLine(for: 4, in: wrappedSnap), 0)
        XCTAssertEqual(adapter.accessibilityLine(for: 5, in: wrappedSnap), 1, "Offset 5 begins soft-wrapped line 1")
        XCTAssertEqual(adapter.accessibilityLine(for: 10, in: wrappedSnap), 1, "Offset 10 is the hard newline at end of line 1")
        XCTAssertEqual(adapter.accessibilityLine(for: 11, in: wrappedSnap), 2, "Offset 11 begins line 2 after hard newline")
        let line0Rect = try XCTUnwrap(adapter.accessibilityTerminalRect(for: NSRange(location: 0, length: 5), in: wrappedSnap))
        let line1Rect = try XCTUnwrap(adapter.accessibilityTerminalRect(for: NSRange(location: 5, length: 5), in: wrappedSnap))
        XCTAssertEqual(line0Rect.height, cellH, accuracy: 0.5, "Half-open [0, 5) on soft-wrapped line 0 must NOT spill into line 1")
        XCTAssertEqual(line1Rect.height, cellH, accuracy: 0.5)
        XCTAssertNotEqual(line0Rect.minY, line1Rect.minY, accuracy: 0.5)

        // Empty-line hard-newline check: "a\n\nb" queried with [0, 3) MUST include empty row 1!
        let emptyLineSnap = TerminalPresentedSnapshot(
            sessionID: 3, bindingGeneration: 1, bufferGeneration: 1, historyTrimBaseline: 0,
            viewportStartLine: 0, sceneRevision: 1, textContentRevision: 3, layout: layout,
            visibleLines: [makeLine(0, "a", false), makeLine(1, "", false), makeLine(2, "b", false)],
            selection: nil,
            inputAnchor: TerminalInputAnchor(col: 0, bufferRow: 0, viewportRow: 0, isPendingWrap: false, isCursorVisible: true),
            insertionPointRect: nil
        )
        XCTAssertEqual(adapter.accessibilityValue(for: emptyLineSnap), "a\n\nb")
        let spanEmptyRect = try XCTUnwrap(adapter.accessibilityTerminalRect(for: NSRange(location: 0, length: 3), in: emptyLineSnap))
        XCTAssertGreaterThan(spanEmptyRect.height, cellH * 1.5, "Range [0, 3) over 'a\\n\\nb' must include empty row 1")
        XCTAssertLessThan(spanEmptyRect.height, cellH * 2.5, "Range [0, 3) over 'a\\n\\nb' must not include row 2")

        // Full-width non-wrapped line trailing '\n' query MUST clamp to row 0 right edge (not fall back to insertionPointRect).
        let narrowLayout = TerminalLayoutSnapshot(
            revision: 2,
            drawableSize: TerminalPixelSize(
                width: Int((cellW * 4 * 2.0).rounded()),
                height: Int((cellH * 3 * 2.0).rounded())
            ),
            scale: 2.0,
            cellMetrics: .default,
            columns: 4,
            rows: 3
        )
        let makeNarrowLine: (Int, String) -> TerminalPresentedLine = { row, text in
            let mappings = (0..<text.count).map { col in
                TerminalCellTextMapping(column: col, columnSpan: 1, utf16Range: col..<(col + 1), graphemeIndex: col)
            }
            let rowRect = TerminalRect(x: 0, y: Double(row) * cellH, width: Double(narrowLayout.columns) * cellW, height: cellH)
            return TerminalPresentedLine(
                identity: UInt64(row + 10), absoluteRow: row, historyRow: row, viewportRow: row,
                text: text, isWrappedFromPrevious: false, cellMappings: mappings, lineRect: rowRect,
                lineTransform: TerminalPresentedLineTransform(
                    renderMode: .single, rowOriginXPixels: 0,
                    rowOriginYPixels: Float(Double(row) * cellH * narrowLayout.scale), clipRect: rowRect
                )
            )
        }
        let fullWidthSnap = TerminalPresentedSnapshot(
            sessionID: 4, bindingGeneration: 1, bufferGeneration: 1, historyTrimBaseline: 0,
            viewportStartLine: 0, sceneRevision: 1, textContentRevision: 4, layout: narrowLayout,
            visibleLines: [makeNarrowLine(0, "abcd"), makeNarrowLine(1, "ef")],
            selection: nil,
            inputAnchor: TerminalInputAnchor(col: 0, bufferRow: 1, viewportRow: 1, isPendingWrap: false, isCursorVisible: true),
            insertionPointRect: TerminalRect(x: 0, y: cellH, width: cellW, height: cellH)
        )
        let row0FirstCharRect = try XCTUnwrap(adapter.accessibilityTerminalRect(for: NSRange(location: 0, length: 1), in: fullWidthSnap))
        let trailingNewlineRect = try XCTUnwrap(adapter.accessibilityTerminalRect(for: NSRange(location: 4, length: 1), in: fullWidthSnap))
        XCTAssertEqual(trailingNewlineRect.minY, row0FirstCharRect.minY, accuracy: 0.5, "Full-width trailing '\\n' must anchor on row 0, not fallback insertionPointRect")
        XCTAssertEqual(trailingNewlineRect.minX, Double(narrowLayout.columns - 1) * cellW, accuracy: 0.5)
    }

    // MARK: - 3. Narrowed Destructive Erase Classification

    func testPromptEditingEL0AndEmptyTrailingED0DoNotBumpEraseRevisionWhileFullScreenClearsDo() {
        let guardState = TerminalStateGuard(options: TerminalOptions(cols: 40, rows: 10, scrollback: 100))
        let source = TerminalRenderSource(state: guardState)
        var frame = TerminalRenderFrame()

        // Initial prompt on row 0 (rows 1..9 are completely empty).
        guardState.feed(text: "user@mac ~ % hello")
        XCTAssertTrue(source.copyFrame(into: &frame))
        let baseEraseRev = frame.updateHint.eraseRevision

        // 1. Backspace + EL 0 (\x1b[K) and EL 2 (\x1b[2K) must NOT bump eraseRevision.
        guardState.feed(text: "\u{08}\u{1b}[K")
        XCTAssertTrue(source.copyFrame(into: &frame))
        XCTAssertEqual(frame.updateHint.eraseRevision, baseEraseRev, "EL 0 on backspace must not mark destructive erase")

        guardState.feed(text: "\r\u{1b}[2Kuser@mac ~ % hi")
        XCTAssertTrue(source.copyFrame(into: &frame))
        XCTAssertEqual(frame.updateHint.eraseRevision, baseEraseRev, "EL 2 single-line redraw must not mark destructive erase")

        // 2. Zsh prompt edit with ED 0 (\x1b[J) when trailing rows below cursor are already empty:
        //    must NOT bump eraseRevision AND must NOT inflate changedRowCount across untouched blank rows!
        guardState.feed(text: "\u{08}\u{1b}[J")
        XCTAssertTrue(source.copyFrame(into: &frame))
        XCTAssertEqual(frame.updateHint.eraseRevision, baseEraseRev, "ED 0 with empty trailing rows must not mark destructive erase")
        XCTAssertLessThanOrEqual(frame.updateHint.changedRowCount, 1, "ED 0 on empty trailing rows must not dirty untouched rows")

        // 3. Real multi-line ED 0 (\x1b[J) when rows below cursor actually contain content MUST bump eraseRevision.
        guardState.feed(text: "\r\nsecond-line-content\r\nthird-line-content\u{1b}[1;1H")
        XCTAssertTrue(source.copyFrame(into: &frame))
        let revBeforeMultiLineED0 = frame.updateHint.eraseRevision
        guardState.feed(text: "\u{1b}[J")
        XCTAssertTrue(source.copyFrame(into: &frame))
        XCTAssertEqual(frame.updateHint.eraseRevision, revBeforeMultiLineED0 + 1, "Multi-line ED 0 clearing live rows below must preserve erase coalescing")

        // 4. Real multi-line ED 1 (\x1b[1J) clearing live rows above cursor MUST bump eraseRevision.
        guardState.feed(text: "top-row-content\u{1b}[3;1Hbottom")
        XCTAssertTrue(source.copyFrame(into: &frame))
        let revBeforeMultiLineED1 = frame.updateHint.eraseRevision
        guardState.feed(text: "\u{1b}[1J")
        XCTAssertTrue(source.copyFrame(into: &frame))
        XCTAssertEqual(frame.updateHint.eraseRevision, revBeforeMultiLineED1 + 1, "Multi-line ED 1 clearing live rows above must preserve erase coalescing")

        // 5. Full-screen ED 2 (\x1b[2J) MUST always bump eraseRevision.
        let revBeforeED2 = frame.updateHint.eraseRevision
        guardState.feed(text: "\u{1b}[2J")
        XCTAssertTrue(source.copyFrame(into: &frame))
        XCTAssertEqual(frame.updateHint.eraseRevision, revBeforeED2 + 1, "ED 2 full-screen clear must always bump eraseRevision")

        // 6. Non-default background fill (CSI 41m + CSI J) on blank rows changes visible content -> MUST bump eraseRevision;
        //    repeated same-color CSI 41m + CSI J on already-red blank rows -> must NOT bump;
        //    restoring default background (CSI 0m + CSI J) -> MUST bump; same for ED 1 (\x1b[1J).
        guardState.feed(text: "\u{1b}[0m\u{1b}[2J\u{1b}[1;1H")
        XCTAssertTrue(source.copyFrame(into: &frame))
        let revBeforeRedED0 = frame.updateHint.eraseRevision
        guardState.feed(text: "\u{1b}[41m\u{1b}[J")
        XCTAssertTrue(source.copyFrame(into: &frame))
        XCTAssertEqual(frame.updateHint.eraseRevision, revBeforeRedED0 + 1, "Colored-background ED 0 painting blank rows must bump eraseRevision")

        let revBeforeRepeatRedED0 = frame.updateHint.eraseRevision
        guardState.feed(text: "\u{1b}[41m\u{1b}[J")
        XCTAssertTrue(source.copyFrame(into: &frame))
        XCTAssertEqual(frame.updateHint.eraseRevision, revBeforeRepeatRedED0, "Repeated same-color ED 0 over identical blank rows must not bump eraseRevision")

        let revBeforeRestoreDefaultED0 = frame.updateHint.eraseRevision
        guardState.feed(text: "\u{1b}[0m\u{1b}[J")
        XCTAssertTrue(source.copyFrame(into: &frame))
        XCTAssertEqual(frame.updateHint.eraseRevision, revBeforeRestoreDefaultED0 + 1, "Restoring default background via ED 0 over red blank rows must bump eraseRevision")

        // Non-default background ED 1 (\x1b[1J) painting rows above cursor must also bump eraseRevision.
        guardState.feed(text: "\u{1b}[4;1H")
        XCTAssertTrue(source.copyFrame(into: &frame))
        let revBeforeRedED1 = frame.updateHint.eraseRevision
        guardState.feed(text: "\u{1b}[41m\u{1b}[1J")
        XCTAssertTrue(source.copyFrame(into: &frame))
        XCTAssertEqual(frame.updateHint.eraseRevision, revBeforeRedED1 + 1, "Colored-background ED 1 painting blank rows above cursor must bump eraseRevision")
    }

    // MARK: - 4. Frame Scheduler Echo Preemption Over Dark-Cursor Blink Reset

    func testBlinkResetSubmissionDoesNotStealRefreshSlotFromImminentKeystrokeEcho() {
        for refreshRate in [60, 120] {
            let clock = TestTerminalRenderClock()
            let scheduler = TerminalFrameScheduler(clock: clock, blinkInterval: .milliseconds(500))
            let policy = TerminalSurfacePolicyState(isFocused: true, displayMaxRefreshRateHz: refreshRate)
            var interaction = TerminalInteractionPresentation(interactionRevision: 1, isFocused: true)

            let initialPhase = scheduler.evaluate(
                policy: policy, interaction: interaction,
                cursorPresent: true, cursorModeBlinks: true, hasPendingWork: false
            )
            XCTAssertTrue(initialPhase.cursorBlinkOn)

            clock.advance(by: .milliseconds(500))
            let darkPhase = scheduler.evaluate(
                policy: policy, interaction: interaction,
                cursorPresent: true, cursorModeBlinks: true, hasPendingWork: false
            )
            XCTAssertFalse(darkPhase.cursorBlinkOn)

            // Dark-cursor blink-reset on keydown submits immediately.
            clock.advance(by: .milliseconds(60))
            interaction.interactionRevision = 2
            interaction.lastInputEventSequence = 1
            interaction.lastInputActivityTime = clock.now
            scheduler.noteInteraction(interaction, policy: policy)
            let blinkResetDecision = scheduler.evaluate(
                policy: policy, interaction: interaction,
                cursorPresent: true, cursorModeBlinks: true, hasPendingWork: true
            )
            XCTAssertTrue(blinkResetDecision.cursorBlinkOn)
            XCTAssertTrue(blinkResetDecision.canSubmitImmediately)
            scheduler.markFrameSubmitted(isBlinkOnly: true, includesContentUpdate: false)

            // 1ms later: an intervening non-content surface redraw AND bulk 20-row background output
            // MUST NOT steal discrete echo preemption!
            clock.advance(by: .milliseconds(1))
            let surfaceRedrawDecision = scheduler.evaluate(
                policy: policy, interaction: interaction,
                cursorPresent: true, cursorModeBlinks: true, hasPendingWork: true
            )
            XCTAssertFalse(
                surfaceRedrawDecision.canSubmitImmediately,
                "@\(refreshRate)Hz non-content surface redraw must NOT steal discrete echo preemption"
            )
            scheduler.markFrameSubmitted(isBlinkOnly: false, includesContentUpdate: false)

            // Bulk 20-line background output 0.5ms later must be classified as burst and NOT steal echo preemption.
            clock.advance(by: .microseconds(500))
            scheduler.noteContentUpdate(
                hint: TerminalFrameUpdateHint(contentRevision: 1, changedRowCount: 20, touchesCursorRow: true),
                hasPreviousCompleteScene: true,
                isInteractiveGestureActive: false
            )
            let bulkDecision = scheduler.evaluate(
                policy: policy, interaction: interaction,
                cursorPresent: true, cursorModeBlinks: true, hasPendingWork: true
            )
            XCTAssertFalse(
                bulkDecision.canSubmitImmediately,
                "@\(refreshRate)Hz bulk multi-row background output must NOT steal discrete echo preemption"
            )

            // Zero-row non-content update (changedRowCount == 0) must NEVER steal discrete echo preemption!
            clock.advance(by: .microseconds(100))
            scheduler.noteContentUpdate(
                hint: TerminalFrameUpdateHint(contentRevision: 200, changedRowCount: 0, touchesCursorRow: true),
                hasPreviousCompleteScene: true,
                isInteractiveGestureActive: false
            )
            let zeroRowDecision = scheduler.evaluate(
                policy: policy, interaction: interaction,
                cursorPresent: true, cursorModeBlinks: true, hasPendingWork: true
            )
            XCTAssertFalse(
                zeroRowDecision.canSubmitImmediately,
                "@\(refreshRate)Hz zero-row update must NOT steal discrete echo preemption"
            )

            // 1-row off-cursor background progress bar (touchesCursorRow == false) must ALSO NOT steal echo preemption!
            clock.advance(by: .microseconds(250))
            scheduler.noteContentUpdate(
                hint: TerminalFrameUpdateHint(contentRevision: 2, changedRowCount: 1, touchesCursorRow: false),
                hasPreviousCompleteScene: true,
                isInteractiveGestureActive: false
            )
            let progressBarDecision = scheduler.evaluate(
                policy: policy, interaction: interaction,
                cursorPresent: true, cursorModeBlinks: true, hasPendingWork: true
            )
            XCTAssertFalse(
                progressBarDecision.canSubmitImmediately,
                "@\(refreshRate)Hz off-cursor 1-row background progress bar must NOT steal discrete echo preemption"
            )

            // Second rapid keydown before first echo arrives (seq 1 -> seq 2) must keep preemption armed!
            clock.advance(by: .microseconds(250))
            interaction.interactionRevision = 3
            interaction.lastInputEventSequence = 2
            interaction.lastInputActivityTime = clock.now
            scheduler.noteInteraction(interaction, policy: policy)

            // 2ms later: real discrete character echo on cursor row arrives -> MUST submit immediately!
            clock.advance(by: .milliseconds(1))
            scheduler.noteContentUpdate(
                hint: TerminalFrameUpdateHint(contentRevision: 3, changedRowCount: 1, touchesCursorRow: true),
                hasPreviousCompleteScene: true,
                isInteractiveGestureActive: false
            )
            let echoDecision = scheduler.evaluate(
                policy: policy, interaction: interaction,
                cursorPresent: true, cursorModeBlinks: true, hasPendingWork: true
            )
            XCTAssertTrue(
                echoDecision.canSubmitImmediately,
                "@\(refreshRate)Hz imminent character echo after blink-reset, surface redraw, bulk burst, progress bar & 2nd key must submit immediately"
            )
            scheduler.markFrameSubmitted(isBlinkOnly: false, includesContentUpdate: true)

            // Back-to-back second real content update 1ms later MUST still coalesce normally.
            clock.advance(by: .milliseconds(1))
            scheduler.noteContentUpdate(
                hint: TerminalFrameUpdateHint(contentRevision: 4, changedRowCount: 1, touchesCursorRow: true),
                hasPreviousCompleteScene: true,
                isInteractiveGestureActive: false
            )
            let secondContentDecision = scheduler.evaluate(
                policy: policy, interaction: interaction,
                cursorPresent: true, cursorModeBlinks: true, hasPendingWork: true
            )
            XCTAssertFalse(
                secondContentDecision.canSubmitImmediately,
                "@\(refreshRate)Hz back-to-back real content updates must coalesce"
            )
            XCTAssertTrue(secondContentDecision.requiresCadenceClock)
        }

        // Verify real TerminalStateGuard sets touchesCursorRow == false for DECSC off-cursor progress bars
        // (both distant row 1 and adjacent row 4 where CUP marks changedRowCount == 2) and
        // touchesCursorRow == true for actual typing or in-place editing on the prompt row!
        let guardState = TerminalStateGuard(options: TerminalOptions(cols: 40, rows: 10, scrollback: 100))
        let source = TerminalRenderSource(state: guardState)
        var frame = TerminalRenderFrame()
        guardState.feed(text: "\u{1b}[5;1Hprompt% ")
        XCTAssertTrue(source.copyFrame(into: &frame))
        XCTAssertTrue(frame.updateHint.touchesCursorRow)

        guardState.feed(text: "\u{1b}7\u{1b}[1;1H[==== 50%]\u{1b}8")
        XCTAssertTrue(source.copyFrame(into: &frame))
        XCTAssertFalse(frame.updateHint.touchesCursorRow, "Distant off-cursor DECSC/DECRC progress bar must report touchesCursorRow == false")

        guardState.feed(text: "\u{1b}7\u{1b}[4;1H[==== 75%]\u{1b}8")
        XCTAssertTrue(source.copyFrame(into: &frame))
        XCTAssertEqual(frame.updateHint.changedRowCount, 1)
        XCTAssertFalse(frame.updateHint.touchesCursorRow, "Adjacent off-cursor DECSC/DECRC progress bar must report touchesCursorRow == false")

        guardState.feed(text: "x")
        XCTAssertTrue(source.copyFrame(into: &frame))
        XCTAssertEqual(frame.updateHint.changedRowCount, 1)
        XCTAssertTrue(frame.updateHint.touchesCursorRow, "Character echo on prompt row must report touchesCursorRow == true")

        // In-place overwrite on cursor row without cursor movement (DECSC + print + DECRC on row 5)
        // still mutates the cursor row's contentGeneration and reports touchesCursorRow == true.
        guardState.feed(text: "\u{1b}7\u{1b}[5;1HPROMPT% \u{1b}8")
        XCTAssertTrue(source.copyFrame(into: &frame))
        XCTAssertTrue(frame.updateHint.touchesCursorRow, "In-place prompt-row rewrite must report touchesCursorRow == true")

        // Multi-transaction frame-diff (both directions) on one unified consumer baseline:
        // (1) Echo 'y' in Tx A + 0-row OSC title in Tx B before copyFrame MUST preserve changedRowCount == 1 & touchesCursorRow == true!
        guardState.feed(text: "y")
        guardState.feed(text: "\u{1b}]0;window-title\u{07}")
        XCTAssertTrue(source.copyFrame(into: &frame))
        XCTAssertEqual(frame.updateHint.changedRowCount, 1, "Trailing 0-row OSC transaction must NOT zero out changedRowCount from prior echo")
        XCTAssertTrue(frame.updateHint.touchesCursorRow, "Prior cursor-row echo must remain touchesCursorRow == true across trailing 0-row tx")

        // (2) Bulk 20-line output in Tx A + 1-char append in Tx B before copyFrame MUST report changedRowCount > 2 (burst, NOT discrete echo)!
        guardState.feed(text: String(repeating: "bulk-background-line\r\n", count: 20))
        guardState.feed(text: "!")
        XCTAssertTrue(source.copyFrame(into: &frame))
        XCTAssertGreaterThan(frame.updateHint.changedRowCount, 2, "20-line bulk output + 1-char append before copyFrame must NOT shrink changedRowCount to 1")

        // (3) Standalone off-cursor progress bar after bulk settles -> changedRowCount == 1, touchesCursorRow == false.
        guardState.feed(text: "\u{1b}[5;1Hprompt% ")
        XCTAssertTrue(source.copyFrame(into: &frame))
        guardState.feed(text: "\u{1b}7\u{1b}[4;1H[==== 85%]\u{1b}8")
        XCTAssertTrue(source.copyFrame(into: &frame))
        XCTAssertEqual(frame.updateHint.changedRowCount, 1)
        XCTAssertFalse(frame.updateHint.touchesCursorRow, "Standalone off-cursor progress bar must report touchesCursorRow == false")

        // Split-packet progress bar across TWO separate parser transactions before copyFrame:
        // Tx A saves cursor, moves to row 4, writes bar; Tx B restores cursor to row 5 -> frame diff sees
        // identical cursor position AND identical row-5 contentGeneration -> touchesCursorRow MUST be false!
        guardState.feed(text: "\u{1b}7\u{1b}[4;1H[==== 90%]")
        guardState.feed(text: "\u{1b}8")
        XCTAssertTrue(source.copyFrame(into: &frame))
        XCTAssertEqual(frame.updateHint.changedRowCount, 1)
        XCTAssertFalse(frame.updateHint.touchesCursorRow, "Split-packet DECSC/CUP + DECRC progress bar must report touchesCursorRow == false")

        // Multi-consumer independence: two independent render frames copying from the same source
        // must each observe changedRowCount == 1 & touchesCursorRow == true on a character echo regardless of copy order!
        var consumerB = TerminalRenderFrame()
        XCTAssertTrue(source.copyFrame(into: &consumerB))
        guardState.feed(text: "z")
        XCTAssertTrue(source.copyFrame(into: &frame))
        XCTAssertEqual(frame.updateHint.changedRowCount, 1)
        XCTAssertTrue(frame.updateHint.touchesCursorRow)
        XCTAssertTrue(source.copyFrame(into: &consumerB))
        XCTAssertEqual(consumerB.updateHint.changedRowCount, 1)
        XCTAssertTrue(consumerB.updateHint.touchesCursorRow, "Second render consumer must still observe touchesCursorRow == true after first consumer copied")

        // Visible row shift via insert-line (ESC[1;1H ESC[L !) reuses cached row snapshots via `prior`,
        // yet shifts all visible rows down — MUST report changedRowCount > 2 (NOT misclassified as 1-row echo)!
        let distinctRows = (1...10).map { "distinct-row-\($0)" }.joined(separator: "\r\n")
        guardState.feed(text: "\u{1b}[2J\u{1b}[1;1H" + distinctRows)
        XCTAssertTrue(source.copyFrame(into: &frame))
        guardState.feed(text: "\u{1b}[1;1H\u{1b}[L!")
        XCTAssertTrue(source.copyFrame(into: &frame))
        XCTAssertGreaterThan(
            frame.updateHint.changedRowCount, 2,
            "Insert-line shifting reused row snapshots across viewport must report all shifted visible rows (not 1)"
        )
    }
}
#endif
