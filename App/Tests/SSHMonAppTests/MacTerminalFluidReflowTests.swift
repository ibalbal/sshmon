import AppKit
import QuartzCore
@testable import SSHMonCore
@testable import SwiftTerm
import XCTest
@testable import SSHMonApp

private final class SilentTerminalDelegate: TerminalDelegate {
    func send(source: Terminal, data: ArraySlice<UInt8>) {}
}

@MainActor
final class MacTerminalFluidReflowTests: XCTestCase {

    // MARK: - 1. Bidirectional iTerm2 Flowing Scroll

    func testBidirectionalFluidReflowPullsScrollbackDownWithoutBottomGap() {
        let delegate = SilentTerminalDelegate()
        let term = Terminal(delegate: delegate, options: TerminalOptions(cols: 80, rows: 10, scrollback: 5_000))

        for i in 0..<8 {
            term.feed(text: String(format: "HIST-%02d-ANCHOR\r\n", i))
        }
        var expectedLongLines: [String] = []
        for i in 0..<9 {
            let prefix = String(format: "FLOW-%02d:", i)
            let line = prefix + (0..<(70 - prefix.count)).map { String($0 % 10) }.joined()
            expectedLongLines.append(line)
            term.feed(text: line + "\r\n")
        }
        let prompt = "deploy@sshmon:~/app$ git status"
        term.feed(text: prompt)

        XCTAssertEqual(term.buffer.yBase, 8)
        XCTAssertEqual(term.buffer.yDisp, 8)
        XCTAssertEqual(term.buffer.y, 9)

        term.resize(cols: 60, rows: 10)
        term.resize(cols: 40, rows: 10)
        XCTAssertEqual(term.buffer.yBase, 17)
        XCTAssertEqual(term.buffer.yDisp, term.buffer.yBase)
        XCTAssertEqual(term.buffer.y, 9)
        XCTAssertEqual(term.getLine(row: 9)?.translateToString(trimRight: true), prompt)

        term.resize(cols: 55, rows: 10)
        term.resize(cols: 80, rows: 10)

        XCTAssertEqual(term.buffer.yBase, 8)
        XCTAssertEqual(term.buffer.yDisp, 8)
        XCTAssertEqual(term.buffer.y, 9)
        for r in 0..<9 {
            XCTAssertEqual(term.getLine(row: r)?.translateToString(trimRight: true), expectedLongLines[r])
        }
        XCTAssertEqual(term.getLine(row: 9)?.translateToString(trimRight: true), prompt)
    }

    // MARK: - 2. Zsh PROMPT_SP & Cleared Screen Scrollback Isolation

    func testZshPromptSpacesAndClearedScreenDoNotCreatePhantomBlankRowsOrJumpPrompt() {
        let delegate = SilentTerminalDelegate()
        let term = Terminal(delegate: delegate, options: TerminalOptions(cols: 80, rows: 12, scrollback: 2_000))

        let zshPromptSP = "%\(String(repeating: " ", count: 79))\r \r"
        for i in 1...15 {
            let visible = String(format: "cli-padded-output-%02d", i)
            let paddedTo80 = visible + String(repeating: " ", count: 80 - visible.count)
            term.feed(text: zshPromptSP + "user@mac ~ % echo \(i)\r\n" + paddedTo80 + "\r\n")
        }
        term.feed(text: zshPromptSP + "user@mac ~/project % ")
        let cursorXAt80 = term.buffer.x
        XCTAssertEqual(cursorXAt80, 21)

        let linesBeforeNarrow = term.buffer.lines.count
        let yBaseBeforeNarrow = term.buffer.yBase
        term.resize(cols: 50, rows: 12)
        XCTAssertEqual(term.buffer.lines.count, linesBeforeNarrow)
        XCTAssertEqual(term.buffer.yBase, yBaseBeforeNarrow)
        XCTAssertEqual(term.buffer.x, cursorXAt80)

        term.resize(cols: 80, rows: 12)
        for i in 0..<10 {
            term.feed(text: String(format: "SCROLLBACK-LONG-%02d-", i) + String(repeating: "X", count: 55) + "\r\n")
        }
        term.feed(text: "\u{1b}[2J\u{1b}[Htop-prompt % ")
        XCTAssertEqual(term.buffer.y, 0)

        term.resize(cols: 40, rows: 12)
        XCTAssertEqual(term.buffer.y, 0)
        XCTAssertEqual(term.getLine(row: 0)?.translateToString(trimRight: true), "top-prompt % ")

        term.resize(cols: 80, rows: 12)
        XCTAssertEqual(term.buffer.y, 0)
        XCTAssertEqual(term.getLine(row: 0)?.translateToString(trimRight: true), "top-prompt % ")
    }

    // MARK: - 3. CJK Wide Character Lossless Multi-Width Drag Reflow

    func testCJKWideCharacterBidirectionalReflowAcrossOddAndEvenColumns() {
        let delegate = SilentTerminalDelegate()
        let term = Terminal(delegate: delegate, options: TerminalOptions(cols: 84, rows: 14, scrollback: 1_000))

        let cjkParagraph = "状态同步：左右拖动放大和缩小 macOS 终端窗口时，中文宽字符与英文混排内容必须像 iTerm2 一样丝滑流式重排且绝不闪烁！"
        term.feed(text: cjkParagraph + "\r\n❯ claude --resume")

        for width in [63, 45, 44, 31, 28, 41, 58, 92] {
            term.resize(cols: width, rows: 14)
            for idx in 0..<term.buffer.lines.count {
                let line = term.buffer.lines[idx]
                for c in 0..<line.count {
                    let w = line[c].width
                    if w == 2 {
                        XCTAssertLessThan(c + 1, line.count)
                        XCTAssertEqual(line[c + 1].width, 0)
                    } else if w == 0 {
                        XCTAssertGreaterThan(c, 0)
                        XCTAssertEqual(line[c - 1].width, 2)
                    }
                }
            }
        }

        term.resize(cols: 120, rows: 14)
        XCTAssertEqual(term.getLine(row: 0)?.translateToString(trimRight: true, skipNullCellsFollowingWide: true), cjkParagraph)
        XCTAssertEqual(term.getLine(row: 1)?.translateToString(trimRight: true, skipNullCellsFollowingWide: true), "❯ claude --resume")
    }

    // MARK: - 4. Continuous Live Resize Layout Publication (Motion §4: No Drag-End-Only Stall)

    func testContinuousLiveResizePublishesMonotonicLayoutSnapshotsImmediatelyDuringDrag() async throws {
        _ = NSApplication.shared
        let host = StubMacTerminalSurfaceHost(frame: NSRect(x: 0, y: 0, width: 600, height: 320))
        let driver = RecordingMacTerminalSessionDriver()
        let view = SSHShellView(frame: NSRect(x: 0, y: 0, width: 600, height: 320))
        view.bind(driver: driver, surfaceHost: host)

        try await waitUntilMainActor("initial configuration committed") { !driver.appliedConfigurations.isEmpty }
        let baselineCount = driver.appliedConfigurations.count

        view.isInteractiveDividerResizing = true
        var lastCols = view.currentLayout.columns
        for step in 1...4 {
            let nextWidth = CGFloat(600 + step * 48)
            view.setFrameSize(NSSize(width: nextWidth, height: 320))
            view.layout()
            XCTAssertGreaterThanOrEqual(view.currentLayout.columns, lastCols)
            lastCols = view.currentLayout.columns
            XCTAssertTrue(view.isLiveResizeHUDVisible)
            XCTAssertEqual(view.liveResizeHUDText, "\(view.currentLayout.columns) × \(view.currentLayout.rows)")
        }

        try await waitUntilMainActor("continuous drag configs delivered without waiting for drag end") {
            driver.appliedConfigurations.count > baselineCount + 1
        }
        XCTAssertEqual(driver.appliedConfigurations.last?.layout.columns, lastCols)

        view.isInteractiveDividerResizing = false
        view.cancelPendingResizeWork()
        XCTAssertFalse(view.isLiveResizeHUDVisible)
    }

    // MARK: - 5. Solid Opaque Appearance Sync & Zero Live Terminal

    func testThemeAndAccessibilitySyncUpdatesContainerBackgroundAndPresentationWithoutRewritingANSI() {
        _ = NSApplication.shared
        let host = StubMacTerminalSurfaceHost(frame: NSRect(x: 0, y: 0, width: 640, height: 300))
        let driver = RecordingMacTerminalSessionDriver()
        let view = SSHShellView(frame: NSRect(x: 0, y: 0, width: 640, height: 300))
        view.bind(driver: driver, surfaceHost: host)
        let container = TerminalContainer(terminal: view)
        container.frame = NSRect(x: 0, y: 0, width: 664, height: 308)
        container.layoutSubtreeIfNeeded()

        let darkInput = MacTerminalAppearanceInput(
            fontFamily: SSHTerminalAppearance.systemMonoID,
            baseFontSize: 13,
            lineHeightMultiplier: 1.12,
            themeIDLight: TerminalColorTheme.catppuccinLatte.rawValue,
            themeIDDark: TerminalColorTheme.p10kDark.rawValue,
            ligaturesEnabled: true,
            cursorStyle: .steadyBlock,
            osc52Policy: .allow,
            scrollbackLines: 10_000,
            isDarkAppearance: true
        )
        view.applyAppearanceInput(darkInput)
        XCTAssertEqual(container.layer?.backgroundColor, view.canvasBackgroundColor.cgColor)
        XCTAssertEqual(host.appearanceUpdates.last?.0.isDarkAppearance, true)

        let lightInput = MacTerminalAppearanceInput(
            fontFamily: darkInput.fontFamily,
            baseFontSize: darkInput.baseFontSize,
            lineHeightMultiplier: darkInput.lineHeightMultiplier,
            themeIDLight: darkInput.themeIDLight,
            themeIDDark: darkInput.themeIDDark,
            ligaturesEnabled: darkInput.ligaturesEnabled,
            cursorStyle: darkInput.cursorStyle,
            osc52Policy: darkInput.osc52Policy,
            scrollbackLines: darkInput.scrollbackLines,
            isDarkAppearance: false
        )
        let layoutCountBeforeThemeSwitch = host.appliedLayouts.count
        view.applyAppearanceInput(lightInput)
        XCTAssertEqual(container.layer?.backgroundColor, view.canvasBackgroundColor.cgColor)
        XCTAssertEqual(host.appearanceUpdates.last?.0.isDarkAppearance, false)
        XCTAssertEqual(host.appliedLayouts.count, layoutCountBeforeThemeSwitch, "Pure theme change must NOT trigger layout re-shape")
    }
}
