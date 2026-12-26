import Foundation
import XCTest
@testable import SwiftTerm
#if os(macOS)
import AppKit
#endif

final class MacTerminalHostContractsAndFocusTests: XCTestCase {
    func testTerminalEncodeFocusAndSetTerminalFocusRespectsDEC1004Mode() {
        let terminal = TerminalStateGuard(options: TerminalOptions(cols: 80, rows: 24))

        // DEC 1004 is off by default: pure encoder returns empty and setTerminalFocus writes nothing.
        XCTAssertFalse(terminal.withViewportLock { $0.sendFocus })
        XCTAssertEqual(terminal.withViewportLock { $0.encodeFocus(true) }, [])
        XCTAssertEqual(terminal.withViewportLock { $0.encodeFocus(false) }, [])
        terminal.withLock { $0.setTerminalFocus(true) }
        terminal.withLock { $0.setTerminalFocus(false) }
        XCTAssertTrue(terminal.drainReplies().isEmpty)

        // Enable DEC 1004 (CSI ? 1004 h): CSI I (focus in) and CSI O (focus out).
        terminal.feed(text: "\u{1b}[?1004h")
        XCTAssertTrue(terminal.withViewportLock { $0.sendFocus })
        let focusIn = terminal.withViewportLock { $0.encodeFocus(true) }
        let focusOut = terminal.withViewportLock { $0.encodeFocus(false) }
        XCTAssertEqual(focusIn, [0x1b, 0x5b, 0x49])
        XCTAssertEqual(focusOut, [0x1b, 0x5b, 0x4f])

        terminal.withLock { $0.setTerminalFocus(true) }
        terminal.withLock { $0.setTerminalFocus(false) }
        XCTAssertEqual(terminal.drainReplies(), [focusIn, focusOut])

        // Disable DEC 1004 (CSI ? 1004 l): writes nothing again.
        terminal.feed(text: "\u{1b}[?1004l")
        XCTAssertFalse(terminal.withViewportLock { $0.sendFocus })
        XCTAssertEqual(terminal.withViewportLock { $0.encodeFocus(true) }, [])
        XCTAssertEqual(terminal.withViewportLock { $0.encodeFocus(false) }, [])
        terminal.withLock { $0.setTerminalFocus(true) }
        XCTAssertTrue(terminal.drainReplies().isEmpty)

        // Re-enable then resetTransientModes(): focus reporting clears cleanly.
        terminal.feed(text: "\u{1b}[?1004h")
        XCTAssertEqual(terminal.withViewportLock { $0.encodeFocus(true) }, [0x1b, 0x5b, 0x49])
        terminal.withLock { $0.resetTransientModes() }
        XCTAssertFalse(terminal.withViewportLock { $0.sendFocus })
        XCTAssertEqual(terminal.withViewportLock { $0.encodeFocus(true) }, [])
    }

    #if os(macOS)
    @MainActor
    func testSwiftTermMacHostContractsAreImplementableWithoutSSHMonCore() {
        let renderThread = TerminalWindowRenderThread(name: "test.swiftterm.mac.contracts")
        defer { renderThread.invalidate() }

        let provider: any MacWindowRenderThreadProviding = StubWindowRenderProvider(renderThread: renderThread)
        XCTAssertTrue(provider.windowRenderThread === renderThread)
        XCTAssertEqual(provider.displayMaxRefreshRateHz, 120)

        let dummyView = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 200))
        provider.refreshDisplayCadence(for: dummyView)

        let sink = StubPresentationSink()
        let sinkProto: any MacTerminalPresentationSink = sink
        sinkProto.updateIMEComposition(TerminalIMEComposition(text: "拼音"))
        sinkProto.updateIMEComposition(nil)
        sinkProto.updateInteraction(.focus(true, at: .now))
        sinkProto.updateInteraction(.hoveredLink(TerminalHoveredLink(absoluteRow: 1, columns: 0..<5, url: "https://example.com"), modifierActive: true))
        sinkProto.updateInteraction(.interactiveGesture(true))
        sinkProto.updateInteraction(.inputActivity(sequence: 42, at: .now))
        sinkProto.updateSubrowOffset(3.5)
        sinkProto.applyLayout(TerminalLayoutPresentation(layoutRevision: 1, layout: .default, font: .default, ligaturesEnabled: true))
        sinkProto.updateDisplayAppearance(TerminalAppearancePresentation(appearanceRevision: 1, isDarkAppearance: true), accessibility: .default)
        sinkProto.updateSurfacePolicy(.default)

        let summary = TerminalSearchSummary(
            generation: 7,
            matchCount: 12,
            currentIndex: 2,
            truncated: false,
            status: .ready
        )
        sinkProto.updateSearchSummary(summary)
        XCTAssertEqual(sink.lastSearchSummary, summary)
        XCTAssertEqual(
            sink.recordedEvents,
            ["ime", "ime", "interaction", "interaction", "interaction", "interaction", "subrow", "layout", "appearance", "policy", "searchSummary"]
        )

        let delegate = StubViewEventDelegate()
        let delegateProto: any MacTerminalViewEventDelegate = delegate
        delegateProto.terminalView(dummyView, didEmitInput: .key(TerminalKeyEvent(key: .unicode(97), text: "a")))
        delegateProto.terminalView(dummyView, didEmitInput: .mouse(TerminalMouseEvent(action: .press, button: .left, col: 0, row: 0)))
        delegateProto.terminalView(dummyView, didEmitInput: .focus(true))
        delegateProto.terminalView(dummyView, didEmitInput: .text("hi"))
        delegateProto.terminalView(dummyView, didEmitInput: .paste("line1\nline2"))
        delegateProto.terminalView(dummyView, didEmitInput: .bytes(Data([0x0C])))
        delegateProto.terminalView(dummyView, didRequestSelection: .clear)
        delegateProto.terminalView(
            dummyView,
            didRequestSelection: .anchored(TerminalAnchoredSelectionRequest(
                bufferGeneration: 1,
                historyTrimBaseline: 0,
                startHistoryRow: 0,
                startCol: 0,
                endHistoryRow: 0,
                endCol: 3
            ))
        )
        delegateProto.terminalView(dummyView, didRequestSelection: .word(row: 0, col: 1))
        delegateProto.terminalView(dummyView, didRequestSelection: .line(row: 0))
        delegateProto.terminalView(dummyView, didRequestSelection: .all)
        delegateProto.terminalView(dummyView, didRequestScroll: .lines(-3))
        delegateProto.terminalView(dummyView, didRequestSearch: TerminalSearchQuery(text: "needle", caseSensitive: true, isRegex: false))
        delegateProto.terminalView(dummyView, didRequestSearch: nil)
        delegateProto.terminalView(dummyView, didRequestMoveSearch: .next, generation: 7)
        delegateProto.terminalView(dummyView, didUpdateIMEComposition: TerminalIMEComposition(text: "你好"))
        delegateProto.terminalView(dummyView, didChangeLayout: .default)

        XCTAssertEqual(delegate.inputs.count, 6)
        XCTAssertEqual(delegate.selections.count, 5)
        XCTAssertEqual(delegate.scrollCount, 1)
        XCTAssertEqual(delegate.searchQueries.count, 2)
        XCTAssertEqual(delegate.lastSearchMove?.step, .next)
        XCTAssertEqual(delegate.lastSearchMove?.generation, 7)
        XCTAssertEqual(delegate.lastIME?.text, "你好")
        XCTAssertEqual(delegate.lastLayout, .default)
    }
    #endif
}

#if os(macOS)
@MainActor
private final class StubWindowRenderProvider: MacWindowRenderThreadProviding {
    let windowRenderThread: TerminalWindowRenderThread?
    let displayMaxRefreshRateHz: Int = 120

    init(renderThread: TerminalWindowRenderThread) {
        self.windowRenderThread = renderThread
    }

    func refreshDisplayCadence(for view: NSView) {
        _ = view
    }

    func captureOffscreen(
        surface: TerminalRenderSurface,
        completion: @escaping @Sendable (Result<TerminalOffscreenCaptureResult?, Error>) -> Void
    ) {
        _ = surface
        completion(.success(nil))
    }
}

@MainActor
private final class StubPresentationSink: MacTerminalPresentationSink {
    var recordedEvents: [String] = []
    var lastSearchSummary: TerminalSearchSummary?

    func updateIMEComposition(_ composition: TerminalIMEComposition?) {
        _ = composition
        recordedEvents.append("ime")
    }

    func updateInteraction(_ change: MacTerminalInteractionChange) {
        _ = change
        recordedEvents.append("interaction")
    }

    func updateSubrowOffset(_ subrowOffset: Double) {
        _ = subrowOffset
        recordedEvents.append("subrow")
    }

    func updateViewportPanOffset(_ panOffset: TerminalPoint) {
        _ = panOffset
        recordedEvents.append("viewportPan")
    }

    @discardableResult
    func adjustViewportPanOffset(deltaX: Double, deltaY: Double) -> TerminalPoint {
        recordedEvents.append("viewportPanDelta")
        return TerminalPoint(x: deltaX, y: deltaY)
    }

    func updateViewportScalePolicy(_ policy: TerminalViewportScalePolicy) {
        _ = policy
        recordedEvents.append("viewportScalePolicy")
    }

    func applyLayout(_ layout: TerminalLayoutPresentation) {
        _ = layout
        recordedEvents.append("layout")
    }

    func updateDisplayAppearance(
        _ appearance: TerminalAppearancePresentation,
        accessibility: TerminalAccessibilityPreferences
    ) {
        _ = (appearance, accessibility)
        recordedEvents.append("appearance")
    }

    func updateSurfacePolicy(_ policy: TerminalSurfacePolicyState) {
        _ = policy
        recordedEvents.append("policy")
    }

    func updateSearchSummary(_ summary: TerminalSearchSummary) {
        lastSearchSummary = summary
        recordedEvents.append("searchSummary")
    }
}

@MainActor
private final class StubViewEventDelegate: MacTerminalViewEventDelegate {
    var inputs: [MacTerminalViewInput] = []
    var selections: [MacTerminalSelectionAction] = []
    var scrollCount = 0
    var searchQueries: [TerminalSearchQuery?] = []
    var lastSearchMove: (step: TerminalSearchStep, generation: UInt64)?
    var lastIME: TerminalIMEComposition?
    var lastLayout: TerminalLayoutSnapshot?

    func terminalView(_ view: NSView, didEmitInput input: MacTerminalViewInput) {
        _ = view
        inputs.append(input)
    }

    func terminalView(_ view: NSView, didRequestSelection action: MacTerminalSelectionAction) {
        _ = view
        selections.append(action)
    }

    func terminalView(_ view: NSView, didRequestScroll request: TerminalScrollRequest) {
        _ = (view, request)
        scrollCount += 1
    }

    func terminalView(_ view: NSView, didRequestSearch query: TerminalSearchQuery?) {
        _ = view
        searchQueries.append(query)
    }

    func terminalView(_ view: NSView, didRequestMoveSearch step: TerminalSearchStep, generation: UInt64) {
        _ = view
        lastSearchMove = (step, generation)
    }

    func terminalView(_ view: NSView, didUpdateIMEComposition composition: TerminalIMEComposition?) {
        _ = view
        lastIME = composition
    }

    func terminalView(_ view: NSView, didChangeLayout layout: TerminalLayoutSnapshot) {
        _ = view
        lastLayout = layout
    }
}
#endif
