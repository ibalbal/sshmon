import AppKit
import QuartzCore
@testable import SSHMonCore
@testable import SwiftTerm
import XCTest
@testable import SSHMonApp

@MainActor
final class ITermResizeAndSmoothScrollTests: XCTestCase {

    // MARK: - 1. Opaque Backing Store, Container Layer Sync & 10,000-Line Scrollback Engine Config

    func testOpaqueBackingStoreContainerSyncAndScrollbackConfiguration() {
        _ = NSApplication.shared
        let view = SSHShellView(frame: NSRect(x: 0, y: 0, width: 720, height: 380))
        let input = MacTerminalAppearanceInput(
            fontFamily: SSHTerminalAppearance.autoFontID,
            baseFontSize: 13,
            lineHeightMultiplier: 1.12,
            themeIDLight: TerminalColorTheme.catppuccinLatte.rawValue,
            themeIDDark: TerminalColorTheme.p10kDark.rawValue,
            ligaturesEnabled: true,
            cursorStyle: .steadyBlock,
            osc52Policy: .allow,
            scrollbackLines: SSHTerminalAppearance.defaultScrollbackLimit,
            isDarkAppearance: true
        )
        view.applyAppearanceInput(input)

        XCTAssertTrue(view.isOpaque)
        XCTAssertEqual(view.layerContentsPlacement, .topLeft)
        XCTAssertEqual(view.layerContentsRedrawPolicy, .duringViewResize)

        let config = SSHTerminalAppearance.presentationBuilder.engineConfiguration(
            revision: 1,
            layout: view.currentLayout,
            input: input
        )
        XCTAssertEqual(config.scrollbackLines, 10_000)

        let container = TerminalContainer(terminal: view)
        container.frame = NSRect(x: 0, y: 0, width: 760, height: 420)
        container.layoutSubtreeIfNeeded()

        XCTAssertTrue(container.wantsLayer)
        XCTAssertEqual(container.layerContentsRedrawPolicy, .onSetNeedsDisplay)
        XCTAssertEqual(container.layerContentsPlacement, .topLeft)
        XCTAssertEqual(container.layer?.backgroundColor, view.canvasBackgroundColor.cgColor)
        XCTAssertTrue(container.layer?.actions?["bounds"] is NSNull)
        XCTAssertTrue(container.layer?.actions?["position"] is NSNull)
        XCTAssertTrue(container.layer?.actions?["backgroundColor"] is NSNull)
        XCTAssertTrue(container.layer?.actions?["sublayers"] is NSNull)

        let lightInput = MacTerminalAppearanceInput(
            fontFamily: input.fontFamily,
            baseFontSize: input.baseFontSize,
            lineHeightMultiplier: input.lineHeightMultiplier,
            themeIDLight: input.themeIDLight,
            themeIDDark: input.themeIDDark,
            ligaturesEnabled: input.ligaturesEnabled,
            cursorStyle: input.cursorStyle,
            osc52Policy: input.osc52Policy,
            scrollbackLines: input.scrollbackLines,
            isDarkAppearance: false
        )
        view.applyAppearanceInput(lightInput)
        XCTAssertEqual(container.layer?.backgroundColor, view.canvasBackgroundColor.cgColor)
    }

    // MARK: - 2. 1:1 Sub-Row Smooth Trackpad Scrolling, Momentum Invalidation & Keyboard Navigation

    func testSubRowSmoothTrackpadScrollingMomentumInvalidationAndKeyboardNavigation() throws {
        _ = NSApplication.shared
        let host = StubMacTerminalSurfaceHost(frame: NSRect(x: 0, y: 0, width: 700, height: 320))
        host.latestPresentedSnapshot = MacTerminalSnapshotFixture.makeSnapshot(
            lines: (0..<20).map { "Smooth-Line-\($0)" },
            viewportStartLine: 60,
            cellHeight: 16.0
        )
        let driver = RecordingMacTerminalSessionDriver()
        driver.state.scroll = TerminalScrollState(
            topLine: 60,
            bottomLine: 60,
            isUserScrolling: false,
            unseenLinesBelow: 0,
            scrollbackLimit: 10_000
        )

        let view = SSHShellView(frame: NSRect(x: 0, y: 0, width: 700, height: 320))
        view.bind(driver: driver, surfaceHost: host)

        let window = NSWindow(
            contentRect: NSRect(x: 80, y: 80, width: 700, height: 320),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = view
        XCTAssertTrue(window.makeFirstResponder(view))
        defer { window.close() }

        // 1. Sub-row fractional trackpad scroll (+6.0 pt < rowHeight 16.0) updates subrowOffset only.
        view.applySmoothScroll(pixelDeltaY: 6.0, began: true, ended: false)
        XCTAssertEqual(view.subrowOffset, -6.0, accuracy: 0.01)
        XCTAssertEqual(host.subrowOffsets.last ?? 0, -6.0, accuracy: 0.01)
        XCTAssertTrue(driver.scrollRequests.isEmpty)

        // 2. Continuing (+15.0 pt -> cumulative 21.0 pt > 16.0) crosses 1 whole row into scrollback.
        view.applySmoothScroll(pixelDeltaY: 15.0, began: false, ended: false)
        XCTAssertEqual(driver.state.scroll.topLine, 59)
        XCTAssertEqual(view.subrowOffset, -5.0, accuracy: 0.01)

        // 3. Overscrolling past top clamps cleanly at topLine == 0 and subrowOffset == 0.
        view.applySmoothScroll(pixelDeltaY: 50_000, began: false, ended: true)
        XCTAssertEqual(driver.state.scroll.topLine, 0)
        XCTAssertEqual(view.subrowOffset, 0, accuracy: 0.001)

        // 4. returnToLatest() atomically zeroes subrowOffset, jumps to bottom, and suppresses residual momentum.
        view.applySmoothScroll(pixelDeltaY: -160, began: true, ended: false)
        view.returnToLatest()
        XCTAssertEqual(driver.state.scroll.topLine, 60)
        XCTAssertEqual(view.subrowOffset, 0, accuracy: 0.001)

        // Residual momentum arriving after returnToLatest() MUST NOT move the viewport!
        view.applySmoothScroll(pixelDeltaY: 32.0, began: false, ended: false, isMomentum: true)
        XCTAssertEqual(driver.state.scroll.topLine, 60)
        XCTAssertEqual(view.subrowOffset, 0, accuracy: 0.001)

        // 5. Keyboard navigation: ⌘↑ (top), ⌘PageDown, ⌘PageUp, ⌘↓ (bottom).
        func makeCommandKey(keyCode: UInt16, scalar: UnicodeScalar) throws -> NSEvent {
            let str = String(scalar)
            return try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown,
                location: NSPoint(x: 20, y: 20),
                modifierFlags: [.command, .function],
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber,
                context: nil,
                characters: str,
                charactersIgnoringModifiers: str,
                isARepeat: false,
                keyCode: keyCode
            ))
        }

        XCTAssertTrue(view.performKeyEquivalent(with: try makeCommandKey(keyCode: 126, scalar: UnicodeScalar(NSUpArrowFunctionKey)!)))
        XCTAssertEqual(driver.state.scroll.topLine, 0)

        XCTAssertTrue(view.performKeyEquivalent(with: try makeCommandKey(keyCode: 121, scalar: UnicodeScalar(NSPageDownFunctionKey)!)))
        XCTAssertGreaterThan(driver.state.scroll.topLine, 0)

        XCTAssertTrue(view.performKeyEquivalent(with: try makeCommandKey(keyCode: 116, scalar: UnicodeScalar(NSPageUpFunctionKey)!)))
        XCTAssertEqual(driver.state.scroll.topLine, 0)

        XCTAssertTrue(view.performKeyEquivalent(with: try makeCommandKey(keyCode: 119, scalar: UnicodeScalar(NSEndFunctionKey)!)))
        XCTAssertEqual(driver.state.scroll.topLine, 60)
        view.scrollToHistoryTop()

        XCTAssertTrue(view.performKeyEquivalent(with: try makeCommandKey(keyCode: 125, scalar: UnicodeScalar(NSDownArrowFunctionKey)!)))
        XCTAssertEqual(driver.state.scroll.topLine, 60)
        XCTAssertEqual(view.subrowOffset, 0, accuracy: 0.001)
    }

    // MARK: - 3. Live Resize HUD Lifecycle

    func testLiveResizeHUDPillShowsDuringDividerDragAndCancelsCleanly() {
        _ = NSApplication.shared
        let host = StubMacTerminalSurfaceHost(frame: NSRect(x: 0, y: 0, width: 700, height: 360))
        let driver = RecordingMacTerminalSessionDriver()
        let view = SSHShellView(frame: NSRect(x: 0, y: 0, width: 700, height: 360))
        view.bind(driver: driver, surfaceHost: host)

        XCTAssertFalse(view.isLiveResizeHUDVisible)
        view.isInteractiveDividerResizing = true
        XCTAssertTrue(view.isLiveResizeHUDVisible)
        XCTAssertEqual(view.liveResizeHUDText, "\(view.currentLayout.columns) × \(view.currentLayout.rows)")

        view.isInteractiveDividerResizing = false
        view.cancelPendingResizeWork()
        XCTAssertFalse(view.isLiveResizeHUDVisible)
        XCTAssertNil(view.liveResizeHUDText)
    }
}
