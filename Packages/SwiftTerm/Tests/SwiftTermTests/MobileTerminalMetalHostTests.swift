#if os(iOS)
import CoreGraphics
import Foundation
import Metal
import QuartzCore
import UIKit
import XCTest
@testable import SwiftTerm

@MainActor
final class MobileTerminalMetalHostTests: XCTestCase {
    private final class SpyHostEventReceiver: MobileTerminalHostEventReceiver {
        private(set) var keys: [TerminalKeyEvent] = []
        private(set) var texts: [String] = []
        private(set) var mice: [TerminalMouseEvent] = []
        private(set) var pastes: [String] = []
        private(set) var shortcuts: [MobileTerminalHostShortcut] = []
        private(set) var scrolls: [(request: TerminalScrollRequest?, subrowOffset: Double)] = []
        private(set) var pinches: [(scale: Double, anchorPoint: TerminalPoint, phase: MobileTerminalGesturePhase)] = []
        private(set) var links: [URL] = []
        private(set) var gestureActiveTransitions: [Bool] = []
        private(set) var anchoredSelections: [TerminalAnchoredSelectionRequest] = []
        private(set) var selectionCommands: [MobileTerminalHostSelectionCommand] = []
        private(set) var copySelectionCount: Int = 0
        private(set) var imeUpdates: [TerminalIMEComposition?] = []
        private(set) var visibilityUpdates: [MobileTerminalHostVisibilityState] = []
        private(set) var focusUpdates: [Bool] = []
        private(set) var selectedSnippets: [MobileTerminalHostSnippet] = []

        var onAnchoredSelection: ((TerminalAnchoredSelectionRequest) -> TerminalAnchoredSelectionOutcome)?
        var onScroll: ((TerminalScrollRequest?, Double) -> Void)?

        func hostView(_ view: any MobileTerminalHostView, didReceiveKey event: TerminalKeyEvent) { keys.append(event) }
        func hostView(_ view: any MobileTerminalHostView, didReceiveText text: String) { texts.append(text) }
        func hostView(_ view: any MobileTerminalHostView, didReceiveMouse event: TerminalMouseEvent) { mice.append(event) }
        func hostView(_ view: any MobileTerminalHostView, didRequestPaste text: String) { pastes.append(text) }
        func hostView(_ view: any MobileTerminalHostView, didTriggerShortcut shortcut: MobileTerminalHostShortcut) { shortcuts.append(shortcut) }
        func hostView(_ view: any MobileTerminalHostView, didRequestScroll request: TerminalScrollRequest?, subrowOffsetPoints: Double) {
            scrolls.append((request, subrowOffsetPoints)); onScroll?(request, subrowOffsetPoints)
        }
        func hostView(_ view: any MobileTerminalHostView, didChangePinchScale scale: Double, anchorPoint: TerminalPoint, phase: MobileTerminalGesturePhase) {
            pinches.append((scale, anchorPoint, phase))
        }
        func hostView(_ view: any MobileTerminalHostView, didActivateLink url: URL) { links.append(url) }
        func hostView(_ view: any MobileTerminalHostView, didChangeInteractiveGestureActive isActive: Bool) { gestureActiveTransitions.append(isActive) }
        @discardableResult
        func hostView(_ view: any MobileTerminalHostView, didRequestAnchoredSelection request: TerminalAnchoredSelectionRequest) -> TerminalAnchoredSelectionOutcome {
            anchoredSelections.append(request); return onAnchoredSelection?(request) ?? .rejectedBufferChanged
        }
        func hostView(_ view: any MobileTerminalHostView, didRequestSelection command: MobileTerminalHostSelectionCommand) { selectionCommands.append(command) }
        func hostViewDidRequestCopySelection(_ view: any MobileTerminalHostView) { copySelectionCount += 1 }
        func hostView(_ view: any MobileTerminalHostView, didUpdateIMEComposition composition: TerminalIMEComposition?) { imeUpdates.append(composition) }
        func hostView(_ view: any MobileTerminalHostView, didChangeVisibility visibility: MobileTerminalHostVisibilityState) { visibilityUpdates.append(visibility) }
        func hostView(_ view: any MobileTerminalHostView, didChangeFocus isFocused: Bool) { focusUpdates.append(isFocused) }
        func hostView(_ view: any MobileTerminalHostView, didSelectCustomSnippet snippet: MobileTerminalHostSnippet) { selectedSnippets.append(snippet) }
    }

    // MARK: - Helpers

    private func makeMountedHost(
        frame: CGRect = CGRect(x: 0, y: 0, width: 320, height: 240),
        registry: MobileTerminalWindowRenderRegistry
    ) -> (window: UIWindow, view: MobileTerminalView) {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let rootVC = UIViewController()
        rootVC.view.frame = window.bounds
        window.rootViewController = rootVC
        window.makeKeyAndVisible()
        let view = MobileTerminalView(frame: frame, windowRenderProvider: registry)
        rootVC.view.addSubview(view)
        view.layoutIfNeeded()
        return (window, view)
    }

    private func feed(_ text: String, into state: TerminalStateGuard) {
        var bytes = Array(text.utf8)[...]
        while !bytes.isEmpty {
            let n = state.feed(bytes)
            XCTAssertGreaterThan(n, 0)
            bytes = bytes.dropFirst(n)
        }
    }

    private func syncLayoutAndPolicy(
        for view: MobileTerminalView,
        stateGuard: TerminalStateGuard?,
        revision: UInt64 = 1,
        ime: TerminalIMEComposition? = nil,
        subrowOffset: Double = 0,
        isFocused: Bool = true
    ) throws -> TerminalLayoutSnapshot {
        let font = TerminalFontDescription(familyName: "Menlo", pointSize: 13.0, lineHeightMultiplier: 1.0)
        let layout = try XCTUnwrap(view.computeLayoutSnapshot(for: font, revision: revision, subrowOffset: subrowOffset))
        if let stateGuard {
            stateGuard.resize(cols: layout.columns, rows: layout.rows)
            stateGuard.setCellMetrics(layout.cellMetrics)
        }
        var presentation = TerminalPresentationState.default
        presentation.layout.layoutRevision = revision
        presentation.layout.layout = layout
        presentation.layout.font = font
        presentation.transform.transformRevision = revision
        presentation.transform.drawableSize = layout.drawableSize
        presentation.transform.contentInsets = layout.contentInsets
        presentation.transform.subrowOffset = subrowOffset
        presentation.interaction.interactionRevision = revision
        presentation.interaction.isFocused = isFocused
        presentation.interaction.ime = ime
        view.applyPresentation(presentation)

        let vis = view.visibilityState
        view.applyPolicy(TerminalSurfacePolicyState(
            isVisible: vis.isVisible, isWindowMinimized: false, isAppActive: true,
            isFocused: isFocused, displayMaxRefreshRateHz: vis.displayMaxRefreshRateHz,
            drawableSize: vis.drawableSize
        ))
        return layout
    }

    private func waitForCondition(
        timeout: TimeInterval = 5.0,
        driving thread: TerminalWindowRenderThread? = nil,
        _ predicate: @MainActor () -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        var tickIndex: UInt64 = 1
        while !predicate() {
            if Date() >= deadline { return false }
            if let thread {
                let now = CACurrentMediaTime()
                let tick = TerminalDisplayCadenceTick(
                    timestamp: now, targetTimestamp: now + (1.0 / 60.0),
                    duration: 1.0 / 60.0, tickIndex: tickIndex
                )
                tickIndex &+= 1
                _ = thread.deliverCadenceTickSync(tick)
            }
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.01) { continuation.resume() }
            }
        }
        return true
    }

    private func activeMetalLayers(in view: UIView) -> [CAMetalLayer] {
        (view.layer.sublayers ?? []).compactMap { $0 as? CAMetalLayer }
    }

    // MARK: - 1. Zero Live Terminal Rendering, Cross-Session Isolation & Window Lifecycle

    func testMetalHostCrossSessionIsolationWindowMigrationAndDetachZeroSubmissions() async throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("Metal device unavailable") }
        let registry = MobileTerminalWindowRenderRegistry()
        defer { registry.invalidateAll() }

        let (window1, view) = makeMountedHost(registry: registry)
        let host: any MobileTerminalHostView = view
        let receiver = SpyHostEventReceiver()
        host.eventReceiver = receiver

        let guardA = TerminalStateGuard(options: TerminalOptions(cols: 40, rows: 12, scrollback: 200))
        let guardB = TerminalStateGuard(options: TerminalOptions(cols: 40, rows: 12, scrollback: 200))
        let sourceA = TerminalRenderSource(state: guardA)
        let sourceB = TerminalRenderSource(state: guardB)

        _ = try syncLayoutAndPolicy(for: view, stateGuard: guardA, revision: 1)
        feed("SESSION-A-ONLY\r\n", into: guardA)
        host.bind(to: sourceA, clearColor: TerminalLinearColor(r: 0.8, g: 0.05, b: 0.05, a: 1.0))

        let renderedA = await waitForCondition { host.presentedSnapshot?.visibleText().contains("SESSION-A-ONLY") == true }
        XCTAssertTrue(renderedA, "Session A must render via Metal and publish presentedSnapshot")
        #if targetEnvironment(simulator)
        XCTAssertEqual(host.renderDiagnostics.presentedFrames, 0)
        XCTAssertTrue(view.renderSurface.recentSubmissionRecords.allSatisfy { $0.correlation.presentedTime == 0 })
        #endif
        let layerA = try XCTUnwrap(activeMetalLayers(in: view).first)

        // Rapid A -> B -> B while B is inside DEC 2026: old layer & snapshot MUST revoke immediately.
        _ = try syncLayoutAndPolicy(for: view, stateGuard: guardB, revision: 2)
        feed("\u{1B}[?2026hPENDING-B-ONLY\r\n", into: guardB)
        let blueClear = TerminalLinearColor(r: 0.05, g: 0.05, b: 0.8, a: 1.0)
        host.bind(to: sourceB, clearColor: blueClear)
        host.bind(to: sourceB, clearColor: blueClear)

        XCTAssertNil(host.presentedSnapshot, "Cross-session rebind must immediately revoke prior presentedSnapshot")
        XCTAssertTrue(layerA.isHidden && layerA.opacity == 0 && layerA.superlayer == nil)
        XCTAssertEqual(activeMetalLayers(in: view).count, 1)
        XCTAssertFalse(activeMetalLayers(in: view).first === layerA)

        feed("\u{1B}[?2026l", into: guardB)
        let renderedB = await waitForCondition { host.presentedSnapshot?.visibleText().contains("PENDING-B-ONLY") == true }
        XCTAssertTrue(renderedB, "Session B must render after DEC 2026 completes")
        XCTAssertFalse(host.presentedSnapshot?.visibleText().contains("SESSION-A-ONLY") ?? true)

        // Migrate across two UIWindows: each window owns a distinct render thread & Metal backend (S1).
        let thread1 = registry.renderThread(for: window1)
        let window2 = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let rootVC2 = UIViewController(); rootVC2.view.frame = window2.bounds
        window2.rootViewController = rootVC2; window2.isHidden = false
        rootVC2.view.addSubview(view); view.layoutIfNeeded()

        let thread2 = registry.renderThread(for: window2)
        XCTAssertFalse(thread1 === thread2)
        XCTAssertFalse(thread1.ownedGPUBackend === thread2.ownedGPUBackend)
        let migrated = await waitForCondition { thread1.attachedPaneCount == 0 && thread2.attachedPaneCount == 1 }
        XCTAssertTrue(migrated)

        guardB.revokeRenderAccess()
        XCTAssertNil(host.presentedSnapshot)

        // Detach from window -> attachedPaneCount == 0 and zero GPU submissions while unmounted.
        view.removeFromSuperview()
        let detached = await waitForCondition { thread2.attachedPaneCount == 0 }
        XCTAssertTrue(detached)
        XCTAssertFalse(host.visibilityState.isMountedInWindow)
        XCTAssertFalse(host.visibilityState.isVisible)

        let submitsBefore = host.renderDiagnostics.submittedFrames
        let wakeupsBefore = host.renderDiagnostics.displayLinkWakeups
        let guardC = TerminalStateGuard(options: TerminalOptions(cols: 40, rows: 12, scrollback: 200))
        host.bind(to: TerminalRenderSource(state: guardC), clearColor: .black)
        feed("HIDDEN-UNMOUNTED-OUTPUT\r\n", into: guardC)
        thread2.drainWakeupsSync()
        XCTAssertEqual(host.renderDiagnostics.submittedFrames, submitsBefore)
        XCTAssertEqual(host.renderDiagnostics.displayLinkWakeups, wakeupsBefore)

        host.unbindRenderSource()
        XCTAssertNil(host.presentedSnapshot)
    }

    // MARK: - 2. PresentedSnapshot Single Coordinate Source & Anchored Selection Rejection

    func testPresentedSnapshotHitTestAnchoredSelectionTrimAndBufferChangeRejection() async throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("Metal device unavailable") }
        let registry = MobileTerminalWindowRenderRegistry()
        defer { registry.invalidateAll() }

        let (window, view) = makeMountedHost(frame: CGRect(x: 0, y: 0, width: 220, height: 140), registry: registry)
        let thread = registry.renderThread(for: window)
        let receiver = SpyHostEventReceiver()
        view.eventReceiver = receiver

        let guardState = TerminalStateGuard(options: TerminalOptions(cols: 20, rows: 6, scrollback: 12))
        _ = try syncLayoutAndPolicy(for: view, stateGuard: guardState, revision: 1)
        receiver.onAnchoredSelection = { guardState.applyAnchoredSelection($0) }

        let initialLines = (0..<5).map { "ROW-\(String(format: "%02d", $0)) alpha beta" }.joined(separator: "\r\n")
        feed(initialLines, into: guardState)
        view.bind(to: TerminalRenderSource(state: guardState), clearColor: .black)

        let ready = await waitForCondition(driving: thread) { view.presentedSnapshot?.visibleText().contains("ROW-00") == true }
        XCTAssertTrue(ready)
        let snap1 = try XCTUnwrap(view.presentedSnapshot)
        let row0Line = try XCTUnwrap(snap1.visibleLines.first(where: { $0.text.contains("ROW-00") }))
        let anchorHit = try XCTUnwrap(snap1.hitTest(point: TerminalPoint(x: row0Line.lineRect.minX + 4, y: row0Line.lineRect.minY + 4)))
        let extentHit = try XCTUnwrap(snap1.hitTest(point: TerminalPoint(x: row0Line.lineRect.minX + snap1.layout.cellMetrics.widthPoints * 5, y: row0Line.lineRect.minY + 4)))

        if case .applied(let range) = view.submitAnchoredSelection(from: anchorHit, to: extentHit) {
            XCTAssertEqual(range.startRow, row0Line.absoluteRow)
        } else {
            XCTFail("Expected valid anchored selection to apply")
        }

        let handlesReady = await waitForCondition(driving: thread) { view.presentedSnapshot?.selection != nil }
        XCTAssertTrue(handlesReady)
        view.layoutSelectionHandles()
        XCTAssertFalse(view.startSelectionHandle.isHidden)
        XCTAssertGreaterThanOrEqual(view.startSelectionHandle.bounds.width, 44.0)
        XCTAssertGreaterThanOrEqual(view.startSelectionHandle.bounds.height, 44.0)

        // Evict anchor row by overflowing small scrollback -> MUST return .rejectedTrimmed.
        let overflow = (8..<60).map { "OVERFLOW-\($0)" }.joined(separator: "\r\n")
        feed("\r\n" + overflow, into: guardState)
        let afterTrim = await waitForCondition(driving: thread) { view.presentedSnapshot?.visibleText().contains("OVERFLOW-59") == true }
        XCTAssertTrue(afterTrim)
        let snap2 = try XCTUnwrap(view.presentedSnapshot)
        let newExtentHit = try XCTUnwrap(snap2.hitTest(point: TerminalPoint(x: 20, y: 20)))
        XCTAssertEqual(view.submitAnchoredSelection(from: anchorHit, to: newExtentHit), .rejectedTrimmed)
        XCTAssertEqual(receiver.selectionCommands.last, .clear)

        // Switch to alternate screen -> bufferGeneration changes -> MUST return .rejectedBufferChanged.
        feed("\u{1B}[?1049hALT-SCREEN\r\n", into: guardState)
        let afterAlt = await waitForCondition(driving: thread) { view.presentedSnapshot?.visibleText().contains("ALT-SCREEN") == true }
        XCTAssertTrue(afterAlt)
        let snap3 = try XCTUnwrap(view.presentedSnapshot)
        let altHit = try XCTUnwrap(snap3.hitTest(point: TerminalPoint(x: 12, y: 12)))
        XCTAssertEqual(view.submitAnchoredSelection(from: newExtentHit, to: altHit), .rejectedBufferChanged)
    }

    // MARK: - 3. IME Preedit Isolation, Hidden-Cursor Geometry & Single Commit

    func testIMEPreeditHiddenCursorGeometryIsolationAndSingleCommit() async throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("Metal device unavailable") }
        let registry = MobileTerminalWindowRenderRegistry()
        defer { registry.invalidateAll() }

        let (window, view) = makeMountedHost(registry: registry)
        let thread = registry.renderThread(for: window)
        let receiver = SpyHostEventReceiver()
        view.eventReceiver = receiver

        let guardState = TerminalStateGuard(options: TerminalOptions(cols: 40, rows: 12, scrollback: 100))
        _ = try syncLayoutAndPolicy(for: view, stateGuard: guardState, revision: 1)
        feed("\u{1B}[?25lprompt> ", into: guardState)
        view.bind(to: TerminalRenderSource(state: guardState), clearColor: .black)

        let ready = await waitForCondition(driving: thread) { view.presentedSnapshot?.visibleText().contains("prompt>") == true }
        XCTAssertTrue(ready)

        view.setMarkedText("nihao", selectedRange: NSRange(location: 0, length: 5))
        let composition = try XCTUnwrap(receiver.imeUpdates.last ?? nil)
        XCTAssertEqual(composition.text, "nihao")
        XCTAssertTrue(receiver.texts.isEmpty && receiver.keys.isEmpty)

        _ = try syncLayoutAndPolicy(for: view, stateGuard: nil, revision: 2, ime: composition)
        let preeditReady = await waitForCondition(driving: thread) { view.presentedSnapshot?.preeditGeometry?.text == "nihao" }
        XCTAssertTrue(preeditReady)
        let snap = try XCTUnwrap(view.presentedSnapshot)
        let preeditGeo = try XCTUnwrap(snap.preeditGeometry)
        XCTAssertEqual(preeditGeo.anchorCol, 8, "Hidden cursor must anchor IME preedit at logical inputAnchor")
        XCTAssertFalse(snap.visibleText().contains("nihao"), "IME preedit must never enter visibleText")

        let markedRange = try XCTUnwrap(view.markedTextRange)
        let firstRect = view.firstRect(for: markedRange)
        let caretRect = view.caretRect(for: view.endOfDocument)
        XCTAssertEqual(firstRect.origin.x, preeditGeo.pillRect.minX, accuracy: 1.0)
        XCTAssertEqual(firstRect.origin.y, preeditGeo.pillRect.minY, accuracy: 1.0)
        XCTAssertEqual(caretRect.origin.x, preeditGeo.insertionCaretRect.minX, accuracy: 1.0)
        XCTAssertEqual(caretRect.origin.y, preeditGeo.insertionCaretRect.minY, accuracy: 1.0)

        view.insertText("你好")
        XCTAssertNil(view.markedTextRange)
        XCTAssertNil(receiver.imeUpdates.last ?? TerminalIMEComposition(text: "stale"))
        XCTAssertEqual(receiver.texts, ["你好"])

        view.setMarkedText("zhong", selectedRange: NSRange(location: 0, length: 5))
        view.clearIMEComposition()
        XCTAssertNil(view.markedTextRange)
        XCTAssertEqual(receiver.texts, ["你好"])
    }

    // MARK: - 4. ScrollPhysics Full-Buffer No-Drift, Alternate Screen Cancel, Pinch Anchor & Focus

    func testScrollPhysicsFullBufferNoDriftPinchAnchorAndFocus() async throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("Metal device unavailable") }
        let registry = MobileTerminalWindowRenderRegistry()
        defer { registry.invalidateAll() }

        let (window, view) = makeMountedHost(registry: registry)
        let receiver = SpyHostEventReceiver()
        view.eventReceiver = receiver

        let guardState = TerminalStateGuard(options: TerminalOptions(cols: 32, rows: 8, scrollback: 40))
        let layout = try syncLayoutAndPolicy(for: view, stateGuard: guardState, revision: 1)
        let cellH = CGFloat(layout.cellMetrics.heightPoints)
        feed((1...60).map { "LINE-\($0)" }.joined(separator: "\r\n"), into: guardState)
        view.bind(to: TerminalRenderSource(state: guardState), clearColor: .black)

        func syncScrollContext(isAlt: Bool = false, mouseReporting: Bool = false, historyOnly: Bool = false) {
            view.applyInteractionContext(MobileTerminalHostInteractionContext(
                isAlternateScreen: isAlt, isMouseReportingEnabled: mouseReporting,
                isMouseButtonMotionEnabled: mouseReporting, isMouseAnyMotionEnabled: false,
                isWritable: !historyOnly, isHistoryOnly: historyOnly, scroll: guardState.scrollState
            ))
        }
        receiver.onScroll = { req, _ in
            if let req { _ = guardState.scroll(req); syncScrollContext() }
        }
        syncScrollContext()

        let baseBottom = guardState.scrollState.bottomLine
        XCTAssertGreaterThan(baseBottom, 10)
        XCTAssertTrue(view.scrollByPixelDelta(cellH * 1.5))
        XCTAssertEqual(guardState.scrollState.topLine, baseBottom - 2)
        XCTAssertEqual(view.subRowPixelOffset, cellH * 0.5, accuracy: 0.5)

        // Full-buffer trim while scrolled away -> relative delta stays drift-free.
        let beforeTrimTop = guardState.scrollState.topLine
        feed("\r\n" + (61...80).map { "LINE-\($0)" }.joined(separator: "\r\n"), into: guardState)
        syncScrollContext()
        let afterTrimTop = guardState.scrollState.topLine
        XCTAssertLessThan(afterTrimTop, beforeTrimTop)
        _ = view.scrollByPixelDelta(cellH)
        XCTAssertEqual(guardState.scrollState.topLine, max(0, afterTrimTop - 1))

        view.startKineticScroll(initialVelocityPointsPerSec: 600)
        view.cancelScrollInertiaAndResetSubrowOffset()
        XCTAssertEqual(view.subRowPixelOffset, 0)

        view.startKineticScroll(initialVelocityPointsPerSec: 500)
        syncScrollContext(isAlt: true, mouseReporting: true)
        XCTAssertEqual(view.subRowPixelOffset, 0)

        // Alternate-screen vertical scroll emits mouse wheel when mouse reporting is enabled, or arrows otherwise.
        let rendered = await waitForCondition(driving: registry.renderThread(for: window)) { view.presentedSnapshot != nil }
        XCTAssertTrue(rendered)
        let snap = try XCTUnwrap(view.presentedSnapshot)
        let targetLine = try XCTUnwrap(snap.visibleLines.first)
        let targetCellRect = targetLine.cellRectPoints(column: 3, columnSpan: 1, layout: snap.layout)
        let pinchLocation = CGPoint(x: targetCellRect.minX + 1.0, y: targetCellRect.minY + 1.0)

        view.handleAlternateScreenVerticalScroll(deltaPoints: cellH * 1.2, at: pinchLocation)
        XCTAssertEqual(receiver.mice.last?.action, .wheelUp)
        syncScrollContext(isAlt: true, mouseReporting: false)
        view.handleAlternateScreenVerticalScroll(deltaPoints: -cellH * 1.2, at: pinchLocation)
        XCTAssertEqual(receiver.keys.last?.key, .functional(.down))

        // Pinch zoom anchors to character cell center under fingers and settles with no rebound.
        syncScrollContext(isAlt: false, mouseReporting: false)
        view.dispatchPinch(scale: 1.0, location: pinchLocation, phase: .began)
        view.dispatchPinch(scale: 1.35, location: pinchLocation, phase: .changed)
        view.dispatchPinch(scale: 1.35, location: pinchLocation, phase: .ended)
        XCTAssertEqual(receiver.pinches.count, 3)
        XCTAssertEqual(receiver.pinches[0].anchorPoint.x, targetCellRect.minX + targetCellRect.width * 0.5, accuracy: 1.0)
        XCTAssertEqual(receiver.pinches[0].anchorPoint.y, targetCellRect.minY + targetCellRect.height * 0.5, accuracy: 1.0)
        XCTAssertEqual(receiver.pinches[2].phase, .ended)

        // Focus gating & real UIKit first-responder transition reporting (routed by 06C-B to TerminalInput.focus).
        XCTAssertTrue(view.canBecomeFirstResponder)
        XCTAssertTrue(view.requestHostFocus())
        XCTAssertTrue(view.isHostFirstResponder)
        XCTAssertEqual(receiver.focusUpdates, [true])
        XCTAssertTrue(view.resignHostFocus())
        XCTAssertFalse(view.isHostFirstResponder)
        XCTAssertEqual(receiver.focusUpdates, [true, false])
        syncScrollContext(historyOnly: true)
        XCTAssertFalse(view.canBecomeFirstResponder)
        XCTAssertFalse(view.requestHostFocus())
        withExtendedLifetime(window) {}
    }

    // MARK: - 5. Key Encoding via Terminal.encode(_:), Toolbar Snippets & VoiceOver Accessibility

    func testKeyEncodingDelegationToolbarSnippetsAndAccessibility() async throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("Metal device unavailable") }
        let registry = MobileTerminalWindowRenderRegistry()
        defer { registry.invalidateAll() }

        let (window, view) = makeMountedHost(registry: registry)
        let thread = registry.renderThread(for: window)
        let receiver = SpyHostEventReceiver()
        view.eventReceiver = receiver

        view.ctrlModifierState = .latched; view.insertText("c")
        view.altModifierState = .latched; view.insertText("f")
        view.sendSpecialKey(.shiftEnter)
        view.sendSpecialKey(.up)
        view.deleteBackward()
        XCTAssertEqual(receiver.keys.count, 5)
        XCTAssertTrue(receiver.texts.isEmpty)

        let encoderGuard = TerminalStateGuard(options: TerminalOptions(cols: 80, rows: 24))
        XCTAssertEqual(encoderGuard.readContent { $0.encode(receiver.keys[0]) }, [0x03])
        XCTAssertEqual(encoderGuard.readContent { $0.encode(receiver.keys[1]) }, [0x1B, 0x66])
        XCTAssertEqual(encoderGuard.readContent { $0.encode(receiver.keys[3]) }, EscapeSequences.moveUpNormal)
        XCTAssertEqual(encoderGuard.readContent { $0.encode(receiver.keys[4]) }, EscapeSequences.cmdDel)

        feed("\u{1B}[>1u", into: encoderGuard)
        XCTAssertEqual(encoderGuard.readContent { $0.encode(receiver.keys[2]) }, Array("\u{1B}[13;2u".utf8))

        let commands = try XCTUnwrap(view.keyCommands)
        let cmdShortcuts = commands.filter { $0.modifierFlags.contains(.command) }
        XCTAssertGreaterThanOrEqual(cmdShortcuts.count, 16)
        XCTAssertTrue(cmdShortcuts.allSatisfy { !($0.discoverabilityTitle ?? "").isEmpty })

        XCTAssertTrue(view.handleCommandEquivalent(key: "g", shift: false))
        XCTAssertTrue(view.handleCommandEquivalent(key: "g", shift: true))
        XCTAssertTrue(view.handleCommandEquivalent(key: "d", shift: false))
        XCTAssertTrue(view.handleCommandEquivalent(key: "d", shift: true))
        XCTAssertTrue(view.handleCommandEquivalent(key: "k", shift: false))
        XCTAssertEqual(receiver.shortcuts, [.searchNext, .searchPrevious, .splitRight, .splitDown, .clearScrollback])

        let snippet = MobileTerminalHostSnippet(
            id: "s-1", title: "Tail Logs", command: "journalctl -u {{svc:nginx}}",
            category: "Ops", requiresVariableInput: true, autoExecute: true
        )
        view.updateCustomSnippets([snippet])
        XCTAssertEqual(view.accessoryToolbar?.customSnippets, [snippet])
        view.handleCustomSnippetSelection(snippet)
        XCTAssertEqual(receiver.selectedSnippets, [snippet])

        let guardState = TerminalStateGuard(options: TerminalOptions(cols: 40, rows: 10, scrollback: 100))
        _ = try syncLayoutAndPolicy(for: view, stateGuard: guardState, revision: 1)
        feed("VOICEOVER-LINE-1\r\nVOICEOVER-LINE-2", into: guardState)
        view.bind(to: TerminalRenderSource(state: guardState), clearColor: .black)

        let a11yReady = await waitForCondition(driving: thread) { view.presentedSnapshot?.visibleText().contains("VOICEOVER-LINE-2") == true }
        XCTAssertTrue(a11yReady)
        let elements = try XCTUnwrap(view.accessibilityElements as? [UIAccessibilityElement])
        let labels = elements.compactMap(\.accessibilityLabel)
        XCTAssertTrue(labels.contains { $0.contains("VOICEOVER-LINE-1") })
        XCTAssertTrue(labels.contains { $0.contains("VOICEOVER-LINE-2") })

        view.unbindRenderSource()
        let clearedElements = (view.accessibilityElements as? [UIAccessibilityElement]) ?? []
        XCTAssertTrue(clearedElements.allSatisfy { !($0.accessibilityLabel?.contains("VOICEOVER-LINE") ?? false) })
        withExtendedLifetime(window) {}
    }
}
#endif
