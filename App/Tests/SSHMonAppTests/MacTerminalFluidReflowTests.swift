import AppKit
import MetalKit
import QuartzCore
import XCTest
@testable import SwiftTerm
@testable import SSHMonApp
@testable import SSHMonCore

private final class SilentTerminalDelegate: TerminalDelegate {
    func send(source: Terminal, data: ArraySlice<UInt8>) {}
}

@MainActor
final class MacTerminalFluidReflowTests: XCTestCase {

    // MARK: - 1. Bidirectional iTerm2 Flowing Scroll (Narrow Pushes Up, Widen Pulls Scrollback Down Without Bottom Gap)

    func testBidirectionalFluidReflowPullsScrollbackDownWithoutBottomGap() {
        let delegate = SilentTerminalDelegate()
        let term = Terminal(delegate: delegate, options: TerminalOptions(cols: 80, rows: 10, scrollback: 5_000))

        // Seed 8 scrollback lines + 9 long 70-char output lines + active prompt on row 9 (full 10-row screen, yBase == 8)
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
        XCTAssertEqual(term.buffer.y, 9, "Active prompt starts anchored at bottom row 9")

        // Narrow progressively 80 -> 60 -> 40: each 70-char line wraps into 2 rows (+9 rows pushed into scrollback)
        term.resize(cols: 60, rows: 10)
        term.resize(cols: 40, rows: 10)
        XCTAssertEqual(term.buffer.yBase, 17, "9 wrapped continuations must push 9 older rows smoothly into scrollback")
        XCTAssertEqual(term.buffer.yDisp, term.buffer.yBase)
        XCTAssertEqual(term.buffer.y, 9, "Bottom prompt must stay anchored at row 9 during narrow")
        XCTAssertEqual(term.getLine(row: 9)?.translateToString(trimRight: true), prompt)

        // Widen progressively 40 -> 55 -> 80: unwrapped lines free rows and pull scrollback smoothly back down from top!
        term.resize(cols: 55, rows: 10)
        term.resize(cols: 80, rows: 10)

        XCTAssertEqual(term.buffer.yBase, 8, "Widening back to 80 cols must pull all 9 rows back down from scrollback")
        XCTAssertEqual(term.buffer.yDisp, 8)
        XCTAssertEqual(term.buffer.y, 9, "Active prompt must remain anchored at bottom row 9 with zero empty gap below it")
        for r in 0..<9 {
            XCTAssertEqual(term.getLine(row: r)?.translateToString(trimRight: true), expectedLongLines[r])
        }
        XCTAssertEqual(term.getLine(row: 9)?.translateToString(trimRight: true), prompt)
    }

    // MARK: - 2. Zsh PROMPT_SP & CLI Space-Padding Reflow + Cleared Screen Scrollback Isolation

    func testZshPromptSpacesAndClearedScreenDoNotCreatePhantomBlankRowsOrJumpPrompt() {
        let delegate = SilentTerminalDelegate()
        let term = Terminal(delegate: delegate, options: TerminalOptions(cols: 80, rows: 12, scrollback: 2_000))

        // Simulate zsh PROMPT_SP (`%` + 79 spaces + CR + space + CR + short prompt) and Ink/CLI space-padded output
        let zshPromptSP = "%\(String(repeating: " ", count: 79))\r \r"
        for i in 1...15 {
            let visible = String(format: "cli-padded-output-%02d", i)
            let paddedTo80 = visible + String(repeating: " ", count: 80 - visible.count)
            term.feed(text: zshPromptSP + "user@mac ~ % echo \(i)\r\n" + paddedTo80 + "\r\n")
        }
        term.feed(text: zshPromptSP + "user@mac ~/project % ")
        let cursorXAt80 = term.buffer.x
        XCTAssertEqual(cursorXAt80, 21)

        // Narrowing 80 -> 50 (>= all visible text lengths!) must insert ZERO phantom blank continuation lines
        let linesBeforeNarrow = term.buffer.lines.count
        let yBaseBeforeNarrow = term.buffer.yBase
        term.resize(cols: 50, rows: 12)
        XCTAssertEqual(term.buffer.lines.count, linesBeforeNarrow, "Trailing PROMPT_SP / TUI spaces must not wrap into blank rows")
        XCTAssertEqual(term.buffer.yBase, yBaseBeforeNarrow)
        XCTAssertEqual(term.buffer.x, cursorXAt80)
        XCTAssertEqual(term.getLine(row: term.buffer.y)?.translateToString(trimRight: false).prefix(cursorXAt80), "user@mac ~/project % ")

        // Now clear screen (Ctrl+L -> ESC[2J ESC[H) with 70-char history lines above yBase, leaving blank rows below cursor
        term.resize(cols: 80, rows: 12)
        for i in 0..<10 {
            term.feed(text: String(format: "SCROLLBACK-LONG-%02d-", i) + String(repeating: "X", count: 55) + "\r\n")
        }
        term.feed(text: "\u{1b}[2J\u{1b}[Htop-prompt % ")
        XCTAssertEqual(term.buffer.y, 0)
        XCTAssertGreaterThan(term.buffer.yBase, 20)

        // Narrowing 80 -> 40 wraps scrollback above yBase, which must NOT pop active-screen blank padding or jump prompt off row 0
        term.resize(cols: 40, rows: 12)
        XCTAssertEqual(term.buffer.y, 0, "Scrollback wrapping above a cleared screen must keep top-anchored prompt at row 0")
        XCTAssertEqual(term.getLine(row: 0)?.translateToString(trimRight: true), "top-prompt % ")

        term.resize(cols: 80, rows: 12)
        XCTAssertEqual(term.buffer.y, 0)
        XCTAssertEqual(term.getLine(row: 0)?.translateToString(trimRight: true), "top-prompt % ")
    }

    // MARK: - 3. CJK Wide Characters Lossless Multi-Width Drag Reflow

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
                        XCTAssertLessThan(c + 1, line.count, "Width-2 CJK lead cell cannot sit at last col \(c) for width \(width)")
                        XCTAssertEqual(line[c + 1].width, 0)
                    } else if w == 0 {
                        XCTAssertGreaterThan(c, 0)
                        XCTAssertEqual(line[c - 1].width, 2)
                    }
                }
            }
        }

        // At 92 cols (wider than the paragraph), wait: cjkParagraph display width is ~97 cols; widen to 120 to unwrap completely
        term.resize(cols: 120, rows: 14)
        let unwrapped0 = term.getLine(row: 0)?.translateToString(trimRight: true, skipNullCellsFollowingWide: true) ?? ""
        let unwrapped1 = term.getLine(row: 1)?.translateToString(trimRight: true, skipNullCellsFollowingWide: true) ?? ""
        XCTAssertEqual(unwrapped0, cjkParagraph)
        XCTAssertEqual(unwrapped1, "❯ claude --resume")
    }

    // MARK: - 4. Trailing Quiet-Period SIGWINCH Debounce During Continuous Live Resize

    func testContinuousLiveResizeTrailingDebounceSuppressesMidDragSIGWINCHStorm() async throws {
        _ = NSApplication.shared
        let view = SSHShellView(frame: NSRect(x: 0, y: 0, width: 700, height: 360))
        view.simulateRunningProcessForWinSizeTesting = true
        view.isInteractiveDividerResizing = true

        // Simulate 4 continuous drag ticks spaced 40ms apart (total 120ms > old 45ms timer!).
        // Trailing quiet-period debounce (160ms on normal screen) must reset on every tick and send ZERO mid-drag SIGWINCHs.
        for step in 1...4 {
            view.sizeChanged(source: view, newCols: 80 + step * 4, newRows: 25)
            if step < 4 {
                try await Task.sleep(for: .milliseconds(40))
            }
        }
        XCTAssertEqual(
            view.winSizeApplyCountForTesting,
            0,
            "Continuous normal-screen drag must suppress intermediate PTY SIGWINCHs so remote zsh/CLI never fights local reflow"
        )
        XCTAssertTrue(view.hasPendingWinSizeForTesting)

        // Pausing motion past the 160ms quiet window fires exactly ONE coalesced PTY size update
        try await Task.sleep(for: .milliseconds(210))
        XCTAssertEqual(view.winSizeApplyCountForTesting, 1)
        XCTAssertFalse(view.hasPendingWinSizeForTesting)

        // Ending interactive resize flushes any remaining pending resize immediately without duplicate syscalls
        view.sizeChanged(source: view, newCols: 104, newRows: 25)
        XCTAssertTrue(view.hasPendingWinSizeForTesting)
        view.isInteractiveDividerResizing = false
        XCTAssertEqual(view.winSizeApplyCountForTesting, 2)
        XCTAssertFalse(view.hasPendingWinSizeForTesting)
    }

    // MARK: - 5. Sub-Column Exposed Strip Background Fill (CoreGraphics) & Synchronous Transaction Setup (Metal)

    func testSubColumnResizePaintsExposedStripAndMetalPresentsWithTransaction() throws {
        _ = NSApplication.shared
        let view = SSHShellView(frame: NSRect(x: 0, y: 0, width: 640, height: 300))
        SSHTerminalAppearance.apply(to: view, fontSize: 13, theme: .p10kDark, isDark: true)

        let window = NSWindow(
            contentRect: view.frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = view
        defer { window.close() }

        // Start in CoreGraphics mode and align `baseWidth` just past a column boundary so a
        // sub-column widening delta strictly below `cellWidth` preserves `cols` on any font metric.
        try view.setUseMetal(false)
        let height: CGFloat = 300
        let cellWidth = max(view.cellDimension.width, 4)
        let scrollerWidth = view.bounds.width - view.getEffectiveWidth(size: view.bounds.size)
        let targetCols = max(20, view.getTerminal().cols)
        let baseWidth = ceil(CGFloat(targetCols) * cellWidth + scrollerWidth) + 1
        view.setFrameSize(NSSize(width: baseWidth, height: height))

        view.feed(text: "Sub-column resize test\r\n")
        view.updateDisplay(notifyAccessibility: false)
        let stableCols = view.getTerminal().cols

        let nextColBoundary = CGFloat(stableCols + 1) * cellWidth + scrollerWidth
        let headroom = nextColBoundary - baseWidth
        let subColumnDelta = max(1, min(3, floor(headroom - 1)))
        XCTAssertLessThan(subColumnDelta, cellWidth)
        let widenedWidth = baseWidth + subColumnDelta

        // Widen strictly inside the current column cell so `cols` does NOT change and `getUpdateRange()` is nil.
        view.setFrameSize(NSSize(width: widenedWidth, height: height))
        XCTAssertEqual(view.getTerminal().cols, stableCols)
        XCTAssertEqual(view.layer?.isOpaque, true)
        XCTAssertEqual(view.layer?.backgroundColor, view.nativeBackgroundColor.cgColor)

        func assertExposedRightStripPaintsBackground(contextLabel: String) throws {
            let widthPx = Int(widenedWidth)
            let heightPx = Int(height)
            let bytesPerRow = widthPx * 4
            var pixels = [UInt8](repeating: 0, count: bytesPerRow * heightPx)
            let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
            let drew: Bool = pixels.withUnsafeMutableBytes { rawBuf in
                guard let baseAddress = rawBuf.baseAddress,
                      let ctx = CGContext(
                          data: baseAddress,
                          width: widthPx,
                          height: heightPx,
                          bitsPerComponent: 8,
                          bytesPerRow: bytesPerRow,
                          space: colorSpace,
                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                      ) else {
                    return false
                }
                let prevContext = NSGraphicsContext.current
                NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
                view.draw(NSRect(x: baseWidth, y: 0, width: subColumnDelta, height: height))
                NSGraphicsContext.current = prevContext
                return true
            }
            XCTAssertTrue(drew, "Failed to allocate test CGContext (\(contextLabel))")

            let expectedBg = try XCTUnwrap(view.nativeBackgroundColor.usingColorSpace(.sRGB))
            let sampleX = Int(baseWidth) + max(0, Int(subColumnDelta) / 2)
            for sampleY in [10, 150, 295] {
                let rowOffset = (heightPx - 1 - sampleY) * bytesPerRow
                let pxOffset = rowOffset + sampleX * 4
                let r = CGFloat(pixels[pxOffset]) / 255.0
                let g = CGFloat(pixels[pxOffset + 1]) / 255.0
                let b = CGFloat(pixels[pxOffset + 2]) / 255.0
                let a = CGFloat(pixels[pxOffset + 3]) / 255.0
                XCTAssertGreaterThan(a, 0.99, "Exposed right-edge strip at y=\(sampleY) must be opaque (\(contextLabel))")
                let diff = abs(r - expectedBg.redComponent)
                    + abs(g - expectedBg.greenComponent)
                    + abs(b - expectedBg.blueComponent)
                XCTAssertLessThan(diff, 0.02, "Exposed right-edge strip must paint sRGB terminal background (\(contextLabel))")
            }

            let untouchedOffset = (heightPx - 1 - 150) * bytesPerRow + 4 * 4
            XCTAssertEqual(pixels[untouchedOffset + 3], 0, "Pixels outside dirtyRect must stay unclipped/untouched (\(contextLabel))")
        }

        // 1. CoreGraphics path (`metalView == nil`) fills the newly-exposed sub-column strip in sRGB.
        XCTAssertNil(view.metalView)
        try assertExposedRightStripPaintsBackground(contextLabel: "CoreGraphics dark")

        // 2. Metal path (`metalView != nil`): verify async presentation during normal interactive
        //    typing/output (no main-thread `waitUntilScheduled` stalls), synchronous CATransaction
        //    presentation ONLY during live resize, `draw(_:)` background fill, and theme layer updates.
        if MTLCreateSystemDefaultDevice() != nil {
            try view.setUseMetal(true)
            let mtkView = try XCTUnwrap(view.metalView)
            XCTAssertFalse(
                mtkView.presentsWithTransaction,
                "Normal interactive Metal rendering must stay asynchronous to avoid main-thread waitUntilScheduled() stalls"
            )
            XCTAssertTrue(mtkView.isPaused)
            XCTAssertTrue(mtkView.enableSetNeedsDisplay)
            XCTAssertEqual(mtkView.layerContentsRedrawPolicy, .duringViewResize)
            XCTAssertEqual(mtkView.layer?.isOpaque, true)
            XCTAssertEqual(view.layer?.backgroundColor, view.nativeBackgroundColor.cgColor)
            XCTAssertEqual(mtkView.layer?.backgroundColor, view.nativeBackgroundColor.cgColor)
            try assertExposedRightStripPaintsBackground(contextLabel: "Metal active dark")

            // Entering divider or AppKit live resize engages synchronous CATransaction presentation
            view.isInteractiveDividerResizing = true
            XCTAssertTrue(
                mtkView.presentsWithTransaction,
                "MTKView must enable presentsWithTransaction during interactive divider live resize"
            )
            view.isInteractiveDividerResizing = false
            XCTAssertFalse(
                mtkView.presentsWithTransaction,
                "MTKView must immediately restore async presentation once divider resize ends"
            )

            view.viewWillStartLiveResize()
            XCTAssertTrue(
                mtkView.presentsWithTransaction,
                "MTKView must enable presentsWithTransaction during AppKit window live resize"
            )
            view.viewDidEndLiveResize()
            XCTAssertFalse(
                mtkView.presentsWithTransaction,
                "MTKView must immediately restore async presentation once AppKit live resize ends"
            )

            SSHTerminalAppearance.applyColors(to: view, theme: .catppuccinLatte, isDark: false)
            XCTAssertEqual(view.layer?.backgroundColor, view.nativeBackgroundColor.cgColor)
            XCTAssertEqual(mtkView.layer?.backgroundColor, view.nativeBackgroundColor.cgColor)
            XCTAssertFalse(mtkView.presentsWithTransaction)
            try assertExposedRightStripPaintsBackground(contextLabel: "Metal active light")

            SSHTerminalAppearance.applyColors(to: view, theme: .p10kDark, isDark: true)
            XCTAssertEqual(view.layer?.backgroundColor, view.nativeBackgroundColor.cgColor)
            XCTAssertEqual(mtkView.layer?.backgroundColor, view.nativeBackgroundColor.cgColor)
            XCTAssertFalse(mtkView.presentsWithTransaction)

            try view.setUseMetal(false)
            XCTAssertNil(view.metalView)
        }
    }
}
