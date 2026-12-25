import Foundation
import XCTest
@testable import SwiftTerm

@MainActor
final class MobileTerminalHostContractsTests: XCTestCase {
    private final class FakeMobileTerminalHostView: MobileTerminalHostView {
        weak var eventReceiver: (any MobileTerminalHostEventReceiver)?

        private(set) var boundSourceIDs: [UInt64] = []
        private(set) var lastClearColor: TerminalLinearColor?
        private(set) var unbindCount: Int = 0
        private(set) var presentations: [TerminalPresentationState] = []
        private(set) var policies: [TerminalSurfacePolicyState] = []
        private(set) var interactionContexts: [MobileTerminalHostInteractionContext] = []
        private(set) var scrollInertiaCancelCount: Int = 0
        private(set) var imeClearCount: Int = 0
        private(set) var isHostFirstResponder: Bool = false
        private(set) var customSnippets: [MobileTerminalHostSnippet] = []
        private(set) var resetViewportZoomCount: Int = 0
        var minReadableFontPointSize: Double = MobileTerminalViewportGeometry.defaultMinReadableFontPointSize
        var stubbedViewportTransform: TerminalViewportTransform = .identity
        var stubbedManualViewportScale: Double?
        var stubbedAllowOuterPaging: Bool = false

        var stubbedPresentedSnapshot: TerminalPresentedSnapshot?
        var stubbedDiagnostics = TerminalRenderDiagnosticsSnapshot()
        var visibilityState = MobileTerminalHostVisibilityState(
            isMountedInWindow: true,
            isVisible: true,
            drawableSize: TerminalPixelSize(width: 780, height: 1200),
            scale: 3.0,
            displayMaxRefreshRateHz: 120,
            contentInsets: TerminalEdgeInsets(top: 6, leading: 6, bottom: 6, trailing: 6)
        )

        var presentedSnapshot: TerminalPresentedSnapshot? {
            stubbedPresentedSnapshot
        }

        var renderDiagnostics: TerminalRenderDiagnosticsSnapshot {
            stubbedDiagnostics
        }

        func bind(to renderSource: TerminalRenderSource, clearColor: TerminalLinearColor?) {
            boundSourceIDs.append(renderSource.sourceID)
            lastClearColor = clearColor
        }

        func unbindRenderSource() {
            unbindCount += 1
            stubbedPresentedSnapshot = nil
            scrollInertiaCancelCount += 1
            imeClearCount += 1
        }

        func applyPresentation(_ presentation: TerminalPresentationState) {
            presentations.append(presentation)
        }

        func applyPolicy(_ policy: TerminalSurfacePolicyState) {
            policies.append(policy)
        }

        func applyInteractionContext(_ context: MobileTerminalHostInteractionContext) {
            interactionContexts.append(context)
            if context.isAlternateScreen {
                scrollInertiaCancelCount += 1
            }
        }

        func computeLayoutSnapshot(
            for font: TerminalFontDescription,
            revision: UInt64,
            subrowOffset: Double
        ) -> TerminalLayoutSnapshot? {
            guard !visibilityState.drawableSize.isEmpty else { return nil }
            let metrics = TerminalCellMetrics(
                widthPoints: max(6.0, font.pointSize * 0.6),
                heightPoints: max(12.0, font.pointSize * font.lineHeightMultiplier * 1.2),
                scale: visibilityState.scale,
                baselinePoints: font.pointSize,
                underlineThicknessPoints: 1.0,
                underlineOffsetPoints: 2.0
            )
            let grid = TerminalLayoutSnapshot.computeGridDimensions(
                drawableSize: visibilityState.drawableSize,
                scale: visibilityState.scale,
                cellMetrics: metrics,
                contentInsets: visibilityState.contentInsets
            )
            return TerminalLayoutSnapshot(
                revision: revision,
                drawableSize: visibilityState.drawableSize,
                scale: visibilityState.scale,
                cellMetrics: metrics,
                columns: grid.columns,
                rows: grid.rows,
                contentInsets: visibilityState.contentInsets,
                subrowOffset: subrowOffset
            )
        }

        func cancelScrollInertiaAndResetSubrowOffset() {
            scrollInertiaCancelCount += 1
        }

        func clearIMEComposition() {
            imeClearCount += 1
        }

        func updateCustomSnippets(_ snippets: [MobileTerminalHostSnippet]) {
            customSnippets = snippets
        }

        @discardableResult
        func requestHostFocus() -> Bool {
            guard visibilityState.isMountedInWindow,
                  !(interactionContexts.last?.isHistoryOnly ?? false) else {
                return false
            }
            isHostFirstResponder = true
            eventReceiver?.hostView(self, didChangeFocus: true)
            return true
        }

        @discardableResult
        func resignHostFocus() -> Bool {
            isHostFirstResponder = false
            eventReceiver?.hostView(self, didChangeFocus: false)
            return true
        }

        var viewportTransform: TerminalViewportTransform { stubbedViewportTransform }
        var manualViewportScale: Double? { stubbedManualViewportScale }

        func resetViewportZoom() {
            resetViewportZoomCount += 1
            stubbedManualViewportScale = nil
            eventReceiver?.hostViewDidRequestResetViewportZoom(self)
        }

        func revealInsertionPointAfterAcceptedInput() {}

        func shouldAllowOuterHorizontalPaging(translationX: Double, velocityX: Double) -> Bool {
            _ = (translationX, velocityX)
            return stubbedAllowOuterPaging
        }
    }

    private final class SpyMobileTerminalHostEventReceiver: MobileTerminalHostEventReceiver {
        private(set) var keys: [TerminalKeyEvent] = []
        private(set) var texts: [String] = []
        private(set) var mice: [TerminalMouseEvent] = []
        private(set) var pastes: [String] = []
        private(set) var shortcuts: [MobileTerminalHostShortcut] = []
        private(set) var scrolls: [(TerminalScrollRequest?, Double)] = []
        private(set) var pinches: [(Double, TerminalPoint, MobileTerminalGesturePhase)] = []
        private(set) var links: [URL] = []
        private(set) var gestureActiveTransitions: [Bool] = []
        private(set) var anchoredSelections: [TerminalAnchoredSelectionRequest] = []
        private(set) var selectionCommands: [MobileTerminalHostSelectionCommand] = []
        private(set) var copySelectionCount: Int = 0
        private(set) var imeUpdates: [TerminalIMEComposition?] = []
        private(set) var visibilityUpdates: [MobileTerminalHostVisibilityState] = []
        private(set) var focusUpdates: [Bool] = []
        private(set) var selectedSnippets: [MobileTerminalHostSnippet] = []
        private(set) var viewportTransforms: [TerminalViewportTransform] = []
        private(set) var viewportPanRequests: [TerminalPoint] = []
        private(set) var resetViewportZoomRequestCount: Int = 0
        private(set) var twoFingerPanTransitions: [Bool] = []

        var nextAnchoredSelectionOutcome: TerminalAnchoredSelectionOutcome = .rejectedTrimmed

        func hostView(_ view: any MobileTerminalHostView, didReceiveKey event: TerminalKeyEvent) {
            keys.append(event)
        }

        func hostView(_ view: any MobileTerminalHostView, didReceiveText text: String) {
            texts.append(text)
        }

        func hostView(_ view: any MobileTerminalHostView, didReceiveMouse event: TerminalMouseEvent) {
            mice.append(event)
        }

        func hostView(_ view: any MobileTerminalHostView, didRequestPaste text: String) {
            pastes.append(text)
        }

        func hostView(_ view: any MobileTerminalHostView, didTriggerShortcut shortcut: MobileTerminalHostShortcut) {
            shortcuts.append(shortcut)
        }

        func hostView(
            _ view: any MobileTerminalHostView,
            didRequestScroll request: TerminalScrollRequest?,
            subrowOffsetPoints: Double
        ) {
            scrolls.append((request, subrowOffsetPoints))
        }

        func hostView(
            _ view: any MobileTerminalHostView,
            didChangePinchScale scale: Double,
            anchorPoint: TerminalPoint,
            phase: MobileTerminalGesturePhase
        ) {
            pinches.append((scale, anchorPoint, phase))
        }

        func hostView(_ view: any MobileTerminalHostView, didActivateLink url: URL) {
            links.append(url)
        }

        func hostView(_ view: any MobileTerminalHostView, didChangeInteractiveGestureActive isActive: Bool) {
            gestureActiveTransitions.append(isActive)
        }

        @discardableResult
        func hostView(
            _ view: any MobileTerminalHostView,
            didRequestAnchoredSelection request: TerminalAnchoredSelectionRequest
        ) -> TerminalAnchoredSelectionOutcome {
            anchoredSelections.append(request)
            return nextAnchoredSelectionOutcome
        }

        func hostView(_ view: any MobileTerminalHostView, didRequestSelection command: MobileTerminalHostSelectionCommand) {
            selectionCommands.append(command)
        }

        func hostViewDidRequestCopySelection(_ view: any MobileTerminalHostView) {
            copySelectionCount += 1
        }

        func hostView(_ view: any MobileTerminalHostView, didUpdateIMEComposition composition: TerminalIMEComposition?) {
            imeUpdates.append(composition)
        }

        func hostView(_ view: any MobileTerminalHostView, didChangeVisibility visibility: MobileTerminalHostVisibilityState) {
            visibilityUpdates.append(visibility)
        }

        func hostView(_ view: any MobileTerminalHostView, didChangeFocus isFocused: Bool) {
            focusUpdates.append(isFocused)
        }

        func hostView(_ view: any MobileTerminalHostView, didSelectCustomSnippet snippet: MobileTerminalHostSnippet) {
            selectedSnippets.append(snippet)
        }

        func hostView(_ view: any MobileTerminalHostView, didChangeViewportTransform transform: TerminalViewportTransform) {
            viewportTransforms.append(transform)
        }

        func hostView(_ view: any MobileTerminalHostView, didRequestViewportPan panOffset: TerminalPoint) {
            viewportPanRequests.append(panOffset)
        }

        func hostViewDidRequestResetViewportZoom(_ view: any MobileTerminalHostView) {
            resetViewportZoomRequestCount += 1
        }

        func hostView(_ view: any MobileTerminalHostView, didChangeTwoFingerViewportPanActive isActive: Bool) {
            twoFingerPanTransitions.append(isActive)
        }
    }

    func testHostViewBindingPresentationPolicyAndReadOnlySnapshot() throws {
        let host = FakeMobileTerminalHostView()
        let receiver = SpyMobileTerminalHostEventReceiver()
        host.eventReceiver = receiver

        let guardState = TerminalStateGuard(options: TerminalOptions(cols: 80, rows: 24, scrollback: 1_000))
        let renderSource = TerminalRenderSource(state: guardState)

        host.bind(to: renderSource, clearColor: .black)
        XCTAssertEqual(host.boundSourceIDs, [renderSource.sourceID])
        XCTAssertEqual(host.lastClearColor, .black)

        let font = TerminalFontDescription(familyName: "Menlo", pointSize: 14.0, lineHeightMultiplier: 1.0)
        let layout = try XCTUnwrap(host.computeLayoutSnapshot(for: font, revision: 1, subrowOffset: 0))
        XCTAssertEqual(layout.revision, 1)
        XCTAssertGreaterThan(layout.columns, 1)
        XCTAssertGreaterThan(layout.rows, 1)

        var presentation = TerminalPresentationState.default
        presentation.layout.layoutRevision = 1
        presentation.layout.layout = layout
        presentation.layout.font = font
        host.applyPresentation(presentation)
        XCTAssertEqual(host.presentations.count, 1)

        let policy = TerminalSurfacePolicyState(
            isVisible: true,
            isWindowMinimized: false,
            isAppActive: true,
            isFocused: true,
            displayMaxRefreshRateHz: 120,
            drawableSize: layout.drawableSize
        )
        host.applyPolicy(policy)
        XCTAssertEqual(host.policies.last, policy)

        let line = TerminalPresentedLine(
            identity: 1,
            absoluteRow: 0,
            historyRow: 10,
            viewportRow: 0,
            text: "hello",
            isWrappedFromPrevious: false,
            cellMappings: [
                TerminalCellTextMapping(column: 0, columnSpan: 1, utf16Range: 0..<1, graphemeIndex: 0),
                TerminalCellTextMapping(column: 1, columnSpan: 1, utf16Range: 1..<2, graphemeIndex: 1),
            ],
            lineRect: layout.cellRectPoints(viewportRow: 0, column: 0, columnSpan: layout.columns),
            logicalLineID: 42,
            logicalCellOffset: 0,
            lineTransform: TerminalPresentedLineTransform.make(viewportRow: 0, renderMode: .single, layout: layout)
        )
        let snapshot = TerminalPresentedSnapshot(
            sessionID: renderSource.sourceID,
            bindingGeneration: 1,
            bufferGeneration: 7,
            historyTrimBaseline: 10,
            viewportStartLine: 0,
            sceneRevision: 3,
            textContentRevision: 2,
            layout: layout,
            visibleLines: [line],
            reflowGeneration: 1
        )
        host.stubbedPresentedSnapshot = snapshot
        XCTAssertEqual(host.presentedSnapshot, snapshot)

        // Anchored selection uses TerminalPresentedSnapshot exclusively and returns Core's exact outcome.
        let hitStart = try XCTUnwrap(snapshot.hitTest(point: TerminalPoint(x: 8, y: 8)))
        let hitEnd = try XCTUnwrap(snapshot.hitTest(point: TerminalPoint(x: 20, y: 8)))
        let req = snapshot.makeAnchoredSelectionRequest(from: hitStart, to: hitEnd)
        let appliedRange = TerminalSelectionRange(startRow: 0, startCol: 0, endRow: 0, endCol: 2)
        receiver.nextAnchoredSelectionOutcome = .applied(appliedRange)
        let outcome = receiver.hostView(host, didRequestAnchoredSelection: req)
        XCTAssertEqual(outcome, .applied(appliedRange))
        XCTAssertEqual(receiver.anchoredSelections, [req])

        // History-only context rejects host focus while alternate-screen context cancels inertia.
        let altContext = MobileTerminalHostInteractionContext(
            isAlternateScreen: true,
            isMouseReportingEnabled: true,
            isMouseButtonMotionEnabled: true,
            isMouseAnyMotionEnabled: false,
            isWritable: true,
            isHistoryOnly: true,
            scroll: guardState.scrollState
        )
        host.applyInteractionContext(altContext)
        XCTAssertEqual(host.scrollInertiaCancelCount, 1)
        XCTAssertFalse(host.requestHostFocus())

        // Unbinding immediately revokes presentedSnapshot and clears transient scroll/IME state.
        host.unbindRenderSource()
        XCTAssertNil(host.presentedSnapshot)
        XCTAssertEqual(host.unbindCount, 1)
        XCTAssertEqual(host.imeClearCount, 1)
    }

    func testHostEventReceiverCoversInputGesturesSelectionIMEAndVisibility() throws {
        let host = FakeMobileTerminalHostView()
        let receiver = SpyMobileTerminalHostEventReceiver()
        host.eventReceiver = receiver

        let shiftEnter = TerminalKeyEvent(key: .functional(.enter), modifiers: [.shift])
        let mouseTap = TerminalMouseEvent(action: .press, button: .left, col: 4, row: 2)
        receiver.hostView(host, didReceiveKey: shiftEnter)
        receiver.hostView(host, didReceiveText: "你好")
        receiver.hostView(host, didReceiveMouse: mouseTap)
        receiver.hostView(host, didRequestPaste: "line1\nline2")
        receiver.hostView(host, didTriggerShortcut: .focusSplitNeighbor(.right))
        receiver.hostView(host, didTriggerShortcut: .clearScrollback)

        receiver.hostView(host, didChangeInteractiveGestureActive: true)
        receiver.hostView(host, didRequestScroll: nil, subrowOffsetPoints: 4.5)
        receiver.hostView(host, didRequestScroll: .lines(-1), subrowOffsetPoints: 0.5)
        receiver.hostView(host, didChangePinchScale: 1.25, anchorPoint: TerminalPoint(x: 120, y: 200), phase: .changed)
        let url = try XCTUnwrap(URL(string: "http://localhost:5173"))
        receiver.hostView(host, didActivateLink: url)

        receiver.hostView(host, didRequestSelection: .word(absoluteRow: 3, column: 5))
        receiver.hostViewDidRequestCopySelection(host)

        let composition = TerminalIMEComposition(text: "nihao", selectedUTF16Range: 0..<5)
        receiver.hostView(host, didUpdateIMEComposition: composition)
        receiver.hostView(host, didUpdateIMEComposition: nil)

        let hiddenState = MobileTerminalHostVisibilityState(
            isMountedInWindow: false,
            isVisible: false,
            drawableSize: .zero,
            scale: 3.0,
            displayMaxRefreshRateHz: 120,
            contentInsets: .zero
        )
        receiver.hostView(host, didChangeVisibility: hiddenState)
        XCTAssertTrue(host.requestHostFocus())
        XCTAssertTrue(host.resignHostFocus())

        let templatedSnippet = MobileTerminalHostSnippet(
            id: "snip-param",
            title: "Tail Service Logs",
            command: "journalctl -u {{service:nginx}} -n 50",
            category: "Ops",
            requiresVariableInput: true,
            autoExecute: true
        )
        let draftSnippet = MobileTerminalHostSnippet(
            id: "snip-draft",
            title: "Prepare Restart",
            command: "systemctl restart nginx",
            category: "Ops",
            requiresVariableInput: false,
            autoExecute: false
        )
        host.updateCustomSnippets([templatedSnippet, draftSnippet])
        receiver.hostView(host, didSelectCustomSnippet: templatedSnippet)
        receiver.hostView(host, didSelectCustomSnippet: draftSnippet)
        let scaled = TerminalViewportTransform(scale: 0.65, panOffset: TerminalPoint(x: 40, y: 12), maxPanOffset: TerminalPoint(x: 120, y: 80))
        receiver.hostView(host, didChangeViewportTransform: scaled)
        receiver.hostView(host, didRequestViewportPan: TerminalPoint(x: 55, y: 20))
        receiver.hostView(host, didChangeTwoFingerViewportPanActive: true)
        host.resetViewportZoom()

        XCTAssertEqual(receiver.keys, [shiftEnter])
        XCTAssertEqual(receiver.texts, ["你好"])
        XCTAssertEqual(receiver.mice, [mouseTap])
        XCTAssertEqual(receiver.pastes, ["line1\nline2"])
        XCTAssertEqual(receiver.shortcuts, [.focusSplitNeighbor(.right), .clearScrollback])
        XCTAssertEqual(receiver.scrolls.count, 2)
        XCTAssertNil(receiver.scrolls[0].0)
        XCTAssertEqual(receiver.scrolls[0].1, 4.5)
        XCTAssertEqual(receiver.pinches.count, 1)
        XCTAssertEqual(receiver.links, [url])
        XCTAssertEqual(receiver.gestureActiveTransitions, [true])
        XCTAssertEqual(receiver.selectionCommands, [.word(absoluteRow: 3, column: 5)])
        XCTAssertEqual(receiver.copySelectionCount, 1)
        XCTAssertEqual(receiver.imeUpdates, [composition, nil])
        XCTAssertEqual(receiver.visibilityUpdates, [hiddenState])
        XCTAssertEqual(receiver.focusUpdates, [true, false])
        XCTAssertEqual(host.customSnippets, [templatedSnippet, draftSnippet])
        XCTAssertEqual(receiver.selectedSnippets, [templatedSnippet, draftSnippet])
        XCTAssertEqual(receiver.viewportTransforms, [scaled])
        XCTAssertEqual(receiver.viewportPanRequests, [TerminalPoint(x: 55, y: 20)])
        XCTAssertEqual(receiver.twoFingerPanTransitions, [true])
        XCTAssertEqual(host.resetViewportZoomCount, 1)
        XCTAssertEqual(receiver.resetViewportZoomRequestCount, 1)
    }
}
