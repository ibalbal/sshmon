#if os(iOS) || os(visionOS)
import UIKit
import CoreText
import CoreGraphics

// MARK: - UITextPosition & UITextRange for Native CJK IME, Dictation & Scribble

final class MobileTerminalTextPosition: UITextPosition {
    let offset: Int
    init(_ offset: Int) { self.offset = max(0, offset) }
}

final class MobileTerminalTextRange: UITextRange {
    let rangeStart: MobileTerminalTextPosition
    let rangeEnd: MobileTerminalTextPosition

    init(start: Int, end: Int) {
        let lo = max(0, min(start, end))
        let hi = max(lo, max(start, end))
        self.rangeStart = MobileTerminalTextPosition(lo)
        self.rangeEnd = MobileTerminalTextPosition(hi)
    }

    var nsRange: NSRange {
        NSRange(location: rangeStart.offset, length: max(0, rangeEnd.offset - rangeStart.offset))
    }

    override var start: UITextPosition { rangeStart }
    override var end: UITextPosition { rangeEnd }
    override var isEmpty: Bool { rangeStart.offset == rangeEnd.offset }
}

// MARK: - Full UITextInput + Hardware Keyboard Pro Support

extension MobileTerminalView: UITextInput {
    public var hasText: Bool { true }

    // Provide a 1-character virtual anchor at offset 0 so iOS keyboard / Dictation / Scribble
    // always allows `deleteBackward()` even when `markedTextBuffer` is nil.
    private var virtualDocumentString: NSString {
        if let marked = markedTextBuffer, !marked.isEmpty {
            return (" " + marked) as NSString
        }
        return " " as NSString
    }

    public var beginningOfDocument: UITextPosition {
        MobileTerminalTextPosition(0)
    }

    public var endOfDocument: UITextPosition {
        MobileTerminalTextPosition(virtualDocumentString.length)
    }

    public var selectedTextRange: UITextRange? {
        get {
            if let marked = markedTextBuffer, !marked.isEmpty {
                let start = 1 + min(markedSelectedNSRange.location, (marked as NSString).length)
                let end = min(1 + (marked as NSString).length, start + markedSelectedNSRange.length)
                return MobileTerminalTextRange(start: start, end: end)
            }
            return MobileTerminalTextRange(start: 1, end: 1)
        }
        set {
            if let tr = newValue as? MobileTerminalTextRange,
               let marked = markedTextBuffer, !marked.isEmpty {
                let loc = max(0, tr.rangeStart.offset - 1)
                let len = min((marked as NSString).length - loc, tr.nsRange.length)
                markedSelectedNSRange = NSRange(location: loc, length: max(0, len))
                setNeedsDisplay()
            }
        }
    }

    public var markedTextRange: UITextRange? {
        guard let marked = markedTextBuffer, !marked.isEmpty else { return nil }
        return MobileTerminalTextRange(start: 1, end: 1 + (marked as NSString).length)
    }

    public var markedTextStyle: [NSAttributedString.Key: Any]? {
        get { nil }
        set { _ = newValue }
    }

    public var tokenizer: UITextInputTokenizer {
        textInputTokenizer
    }

    public func text(in range: UITextRange) -> String? {
        guard let tr = range as? MobileTerminalTextRange else { return nil }
        let doc = virtualDocumentString
        let clampedStart = min(tr.rangeStart.offset, doc.length)
        let clampedEnd = min(tr.rangeEnd.offset, doc.length)
        guard clampedEnd >= clampedStart else { return "" }
        return doc.substring(with: NSRange(location: clampedStart, length: clampedEnd - clampedStart))
    }

    public func replace(_ range: UITextRange, withText text: String) {
        if text.isEmpty {
            deleteBackward()
        } else {
            unmarkText()
            insertText(text)
        }
    }

    public func setMarkedText(_ markedText: String?, selectedRange: NSRange) {
        let content = markedText ?? ""
        if content.isEmpty {
            markedTextBuffer = nil
            markedSelectedNSRange = NSRange(location: 0, length: 0)
        } else {
            markedTextBuffer = content
            markedSelectedNSRange = selectedRange
        }
        setNeedsDisplay()
    }

    public func unmarkText() {
        guard markedTextBuffer != nil else { return }
        markedTextBuffer = nil
        markedSelectedNSRange = NSRange(location: 0, length: 0)
        setNeedsDisplay()
    }

    public func textRange(from fromPosition: UITextPosition, to toPosition: UITextPosition) -> UITextRange? {
        guard let f = fromPosition as? MobileTerminalTextPosition,
              let t = toPosition as? MobileTerminalTextPosition else { return nil }
        return MobileTerminalTextRange(start: f.offset, end: t.offset)
    }

    public func position(from position: UITextPosition, offset: Int) -> UITextPosition? {
        guard let p = position as? MobileTerminalTextPosition else { return nil }
        let target = p.offset + offset
        guard target >= 0, target <= virtualDocumentString.length else { return nil }
        return MobileTerminalTextPosition(target)
    }

    public func position(from position: UITextPosition, in direction: UITextLayoutDirection, offset: Int) -> UITextPosition? {
        let signed = (direction == .left || direction == .up) ? -offset : offset
        return self.position(from: position, offset: signed)
    }

    public func compare(_ position: UITextPosition, to other: UITextPosition) -> ComparisonResult {
        let a = (position as? MobileTerminalTextPosition)?.offset ?? 0
        let b = (other as? MobileTerminalTextPosition)?.offset ?? 0
        if a < b { return .orderedAscending }
        if a > b { return .orderedDescending }
        return .orderedSame
    }

    public func offset(from: UITextPosition, to toPosition: UITextPosition) -> Int {
        let a = (from as? MobileTerminalTextPosition)?.offset ?? 0
        let b = (toPosition as? MobileTerminalTextPosition)?.offset ?? 0
        return b - a
    }

    public func position(within range: UITextRange, farthestIn direction: UITextLayoutDirection) -> UITextPosition? {
        (direction == .left || direction == .up) ? range.start : range.end
    }

    public func characterRange(byExtending position: UITextPosition, in direction: UITextLayoutDirection) -> UITextRange? {
        guard let p = position as? MobileTerminalTextPosition else { return nil }
        return MobileTerminalTextRange(start: p.offset, end: p.offset)
    }

    public func baseWritingDirection(for position: UITextPosition, in direction: UITextStorageDirection) -> NSWritingDirection {
        .leftToRight
    }

    public func setBaseWritingDirection(_ writingDirection: NSWritingDirection, for range: UITextRange) {}

    public func firstRect(for range: UITextRange) -> CGRect {
        let disp = terminal.displayBuffer
        let curCol = min(max(0, disp.x), max(0, terminal.cols - 1))
        let visRow = min(max(0, disp.yBase + disp.y - disp.yDisp), max(0, terminal.rows - 1))
        let x = horizontalInset + CGFloat(curCol) * cellWidth
        let y = verticalInset + CGFloat(visRow) * cellHeight
        let spanCols = max(1, (markedTextBuffer?.count ?? 1))
        return CGRect(x: x, y: y, width: cellWidth * CGFloat(spanCols), height: cellHeight)
    }

    public func caretRect(for position: UITextPosition) -> CGRect {
        let disp = terminal.displayBuffer
        let extraCols = (markedTextBuffer as NSString?)?.length ?? 0
        let curCol = min(max(0, disp.x + extraCols), max(0, terminal.cols - 1))
        let visRow = min(max(0, disp.yBase + disp.y - disp.yDisp), max(0, terminal.rows - 1))
        return CGRect(
            x: horizontalInset + CGFloat(curCol) * cellWidth,
            y: verticalInset + CGFloat(visRow) * cellHeight,
            width: max(2.0, cellWidth),
            height: cellHeight
        )
    }

    public func selectionRects(for range: UITextRange) -> [UITextSelectionRect] {
        []
    }

    public func closestPosition(to point: CGPoint) -> UITextPosition? {
        endOfDocument
    }

    public func closestPosition(to point: CGPoint, within range: UITextRange) -> UITextPosition? {
        range.end
    }

    public func characterRange(at point: CGPoint) -> UITextRange? {
        MobileTerminalTextRange(start: 1, end: 1)
    }

    // MARK: - Inline CJK Marked-Text Preedit Drawing

    func drawMarkedTextPreedit(_ marked: String, at origin: CGPoint, in ctx: CGContext) {
        let font = UIFont.monospacedSystemFont(ofSize: fontSize, weight: .medium)
        let attr = NSAttributedString(string: marked, attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): font as CTFont,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): colorPalette.defaultForeground.cgColor,
        ])
        let ctLine = CTLineCreateWithAttributedString(attr)
        let typographicW = max(cellWidth, ceil(CGFloat(CTLineGetTypographicBounds(ctLine, nil, nil, nil))) + 4)
        let boxRect = CGRect(
            x: min(origin.x, max(horizontalInset, bounds.width - horizontalInset - typographicW)),
            y: origin.y,
            width: typographicW,
            height: cellHeight
        )

        ctx.saveGState()
        let bgPill = colorPalette.isDark
            ? UIColor(red: 0.14, green: 0.20, blue: 0.25, alpha: 0.96)
            : UIColor(red: 0.88, green: 0.93, blue: 0.98, alpha: 0.96)
        ctx.setFillColor(bgPill.cgColor)
        ctx.fill(boxRect)

        // Crisp IME active underline
        ctx.setFillColor(colorPalette.cursorTint.cgColor)
        ctx.fill(CGRect(x: boxRect.minX, y: boxRect.maxY - 2.0, width: boxRect.width, height: 2.0))

        ctx.translateBy(x: boxRect.minX + 2.0, y: boxRect.minY + rowShaper.baselineOffset)
        ctx.scaleBy(x: 1.0, y: -1.0)
        ctx.textMatrix = .identity
        ctx.textPosition = .zero
        CTLineDraw(ctLine, ctx)
        ctx.restoreGState()
    }

    // MARK: - Text Insertion, Sticky Modifiers & Special Keys

    public func insertText(_ text: String) {
        guard !text.isEmpty else { return }
        if markedTextBuffer != nil {
            markedTextBuffer = nil
            markedSelectedNSRange = NSRange(location: 0, length: 0)
            setNeedsDisplay()
        }
        clearSelection()
        terminal.recordUserInput()

        // Handle sticky Cmd shortcut if active on touch bar
        if cmdModifierState.isActive, text.count == 1 {
            let lower = text.lowercased()
            cmdModifierState.consumeIfLatched()
            if handleCommandEquivalent(key: lower, shift: text != lower) {
                return
            }
        }

        let useCtrl = ctrlModifierState.isActive
        let useAlt = altModifierState.isActive
        if useCtrl { ctrlModifierState.consumeIfLatched() }
        if useAlt { altModifierState.consumeIfLatched() }

        if useCtrl, text.count == 1, let scalar = text.unicodeScalars.first {
            let v = scalar.value
            var out: [UInt8] = useAlt ? [0x1B] : []
            if v >= 0x40 && v <= 0x7F {
                out.append(UInt8(v & 0x1F))
                sendBytes(out)
                return
            } else if v >= 0x61 && v <= 0x7A {
                out.append(UInt8((v - 0x20) & 0x1F))
                sendBytes(out)
                return
            } else if scalar == " " || scalar == "@" {
                out.append(0x00)
                sendBytes(out)
                return
            } else if scalar == "/" || scalar == "_" {
                out.append(0x1F)
                sendBytes(out)
                return
            }
        }

        if text == "\n" || text == "\r" {
            if !isScrollbackLocked { scrollToBottom() }
            sendBytes(useAlt ? [0x1B, 0x0D] : EscapeSequences.cmdRet)
            return
        }

        if !isScrollbackLocked {
            scrollToBottom()
        }
        var payload: [UInt8] = useAlt ? [0x1B] : []
        payload.append(contentsOf: text.utf8)
        sendBytes(payload)
    }

    public func deleteBackward() {
        if let marked = markedTextBuffer, !marked.isEmpty {
            var chars = Array(marked)
            chars.removeLast()
            markedTextBuffer = chars.isEmpty ? nil : String(chars)
            setNeedsDisplay()
            return
        }
        clearSelection()
        terminal.recordUserInput()
        if ctrlModifierState.isActive {
            ctrlModifierState.consumeIfLatched()
            sendBytes([0x08])
            return
        }
        if altModifierState.isActive {
            altModifierState.consumeIfLatched()
            sendBytes([0x1B, 0x7F])
            return
        }
        sendBytes(EscapeSequences.cmdDel)
    }

    public func sendBytes(_ bytes: [UInt8]) {
        guard !bytes.isEmpty else { return }
        mobileDelegate?.mobileTerminalSend(source: self, data: Data(bytes))
    }

    public enum SpecialKey {
        case esc, tab, ctrlC, ctrlD, ctrlZ, ctrlL, ctrlR
        case up, down, left, right, home, end, pageUp, pageDown
        case shiftEnter
        case literal(String)
    }

    public func sendSpecialKey(_ key: SpecialKey) {
        clearSelection()
        terminal.recordUserInput()
        let appCursor = terminal.applicationCursor
        let hasCtrl = ctrlModifierState.isActive
        let hasAlt = altModifierState.isActive
        if hasCtrl { ctrlModifierState.consumeIfLatched() }
        if hasAlt { altModifierState.consumeIfLatched() }

        // Modified arrow keys (CSI 1;<mod>A/B/C/D where mod = 1 + alt*2 + ctrl*4)
        if hasCtrl || hasAlt {
            let mod = 1 + (hasAlt ? 2 : 0) + (hasCtrl ? 4 : 0)
            switch key {
            case .up: sendBytes(Array("\u{001B}[1;\(mod)A".utf8)); return
            case .down: sendBytes(Array("\u{001B}[1;\(mod)B".utf8)); return
            case .right: sendBytes(Array("\u{001B}[1;\(mod)C".utf8)); return
            case .left: sendBytes(Array("\u{001B}[1;\(mod)D".utf8)); return
            default: break
            }
        }

        switch key {
        case .esc:
            sendBytes(EscapeSequences.cmdEsc)
        case .tab:
            sendBytes(EscapeSequences.cmdTab)
        case .ctrlC:
            ctrlModifierState = .inactive
            sendBytes([0x03])
        case .ctrlD:
            ctrlModifierState = .inactive
            sendBytes([0x04])
        case .ctrlZ:
            ctrlModifierState = .inactive
            sendBytes([0x1A])
        case .ctrlL:
            ctrlModifierState = .inactive
            sendBytes([0x0C])
        case .ctrlR:
            ctrlModifierState = .inactive
            sendBytes([0x12])
        case .up:
            sendBytes(appCursor ? EscapeSequences.moveUpApp : EscapeSequences.moveUpNormal)
        case .down:
            sendBytes(appCursor ? EscapeSequences.moveDownApp : EscapeSequences.moveDownNormal)
        case .left:
            sendBytes(appCursor ? EscapeSequences.moveLeftApp : EscapeSequences.moveLeftNormal)
        case .right:
            sendBytes(appCursor ? EscapeSequences.moveRightApp : EscapeSequences.moveRightNormal)
        case .home:
            sendBytes(appCursor ? EscapeSequences.moveHomeApp : EscapeSequences.moveHomeNormal)
        case .end:
            sendBytes(appCursor ? EscapeSequences.moveEndApp : EscapeSequences.moveEndNormal)
        case .pageUp:
            sendBytes(EscapeSequences.cmdPageUp)
        case .pageDown:
            sendBytes(EscapeSequences.cmdPageDown)
        case .shiftEnter:
            // Kitty Keyboard Protocol `CSI 13;2u` (`\u{1b}[13;2u`) understood by Claude Code, Codex, Gemini CLI, fish, and Kitty-aware TUIs!
            sendBytes(Array("\u{001B}[13;2u".utf8))
        case .literal(let s):
            if hasAlt {
                var out: [UInt8] = [0x1B]
                out.append(contentsOf: s.utf8)
                sendBytes(out)
            } else {
                sendBytes([UInt8](s.utf8))
            }
        }
    }
}
#endif
