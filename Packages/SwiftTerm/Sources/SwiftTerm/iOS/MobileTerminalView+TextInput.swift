#if os(iOS) || os(visionOS)
import CoreGraphics
import UIKit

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

// MARK: - Full UITextInput, IME Preedit Presentation & Logical Key Dispatch

extension MobileTerminalView: UITextInput {
    public var hasText: Bool { true }

    /// 1-character virtual leading anchor at offset 0 so iOS software keyboard, Dictation,
    /// and Scribble always allow `deleteBackward()` even when no IME composition is active.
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
                let len = (marked as NSString).length
                let start = 1 + min(markedSelectedNSRange.location, len)
                let end = min(1 + len, start + markedSelectedNSRange.length)
                return MobileTerminalTextRange(start: start, end: end)
            }
            return MobileTerminalTextRange(start: 1, end: 1)
        }
        set {
            guard let tr = newValue as? MobileTerminalTextRange,
                  let marked = markedTextBuffer, !marked.isEmpty else { return }
            let utf16Len = (marked as NSString).length
            let loc = min(utf16Len, max(0, tr.rangeStart.offset - 1))
            let len = min(utf16Len - loc, max(0, tr.nsRange.length))
            markedSelectedNSRange = NSRange(location: loc, length: len)
            publishCurrentIMEComposition()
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
        _ = range
        if text.isEmpty {
            deleteBackward()
        } else {
            unmarkText()
            insertText(text)
        }
    }

    public func setMarkedText(_ markedText: String?, selectedRange: NSRange) {
        guard !interactionContext.isHistoryOnly else { return }
        let content = markedText ?? ""
        if content.isEmpty {
            markedTextBuffer = nil
            markedSelectedNSRange = NSRange(location: 0, length: 0)
            publishIMECompositionIfNeeded(nil)
        } else {
            let utf16Len = (content as NSString).length
            let loc = min(utf16Len, max(0, selectedRange.location))
            let len = min(utf16Len - loc, max(0, selectedRange.length))
            markedTextBuffer = content
            markedSelectedNSRange = NSRange(location: loc, length: len)
            requestInsertionPointRevealForUserInput(expectsRemoteCursorMove: false)
            publishCurrentIMEComposition()
        }
    }

    public func unmarkText() {
        guard markedTextBuffer != nil || lastPublishedIMEComposition != nil else { return }
        markedTextBuffer = nil
        markedSelectedNSRange = NSRange(location: 0, length: 0)
        publishIMECompositionIfNeeded(nil)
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
        if let preedit = presentedSnapshot?.preeditGeometry {
            if let tr = range as? MobileTerminalTextRange {
                let utf16Len = preedit.text.utf16.count
                let lo = min(utf16Len, max(0, tr.rangeStart.offset - 1))
                let hi = min(utf16Len, max(lo, tr.rangeEnd.offset - 1))
                let rect = lo < hi ? preedit.rect(forUTF16Range: lo..<hi) : preedit.pillRect
                return cgRect(from: rect)
            }
            return cgRect(from: preedit.pillRect)
        }
        if let insertion = presentedSnapshot?.insertionPointRect {
            return cgRect(from: insertion)
        }
        return fallbackInsertionRect()
    }

    public func caretRect(for position: UITextPosition) -> CGRect {
        _ = position
        if let preedit = presentedSnapshot?.preeditGeometry {
            return cgRect(from: preedit.insertionCaretRect)
        }
        if let insertion = presentedSnapshot?.insertionPointRect {
            return cgRect(from: insertion)
        }
        return fallbackInsertionRect()
    }

    public func selectionRects(for range: UITextRange) -> [UITextSelectionRect] {
        _ = range
        return []
    }

    public func closestPosition(to point: CGPoint) -> UITextPosition? {
        _ = point
        return endOfDocument
    }

    public func closestPosition(to point: CGPoint, within range: UITextRange) -> UITextPosition? {
        _ = point
        return range.end
    }

    public func characterRange(at point: CGPoint) -> UITextRange? {
        _ = point
        return MobileTerminalTextRange(start: 1, end: 1)
    }

    // MARK: - Paste Forwarding (Raw Text to Core)

    public func requestPasteFromClipboard() {
        guard !interactionContext.isHistoryOnly else { return }
        guard let text = UIPasteboard.general.string, !text.isEmpty else { return }
        requestPaste(text)
    }

    public func requestPaste(_ text: String) {
        guard !interactionContext.isHistoryOnly, !text.isEmpty else { return }
        eventReceiver?.hostView(self, didRequestPaste: text)
    }

    // MARK: - Text Insertion, Sticky Modifiers & Logical Special Keys

    public func insertText(_ text: String) {
        guard !text.isEmpty, !interactionContext.isHistoryOnly else { return }
        if markedTextBuffer != nil || lastPublishedIMEComposition != nil {
            markedTextBuffer = nil
            markedSelectedNSRange = NSRange(location: 0, length: 0)
            publishIMECompositionIfNeeded(nil)
        }
        clearSelectionIfNeeded()

        if cmdModifierState.isActive, text.count == 1 {
            let lower = text.lowercased()
            var nextCmd = cmdModifierState
            nextCmd.consumeIfLatched()
            cmdModifierState = nextCmd
            if handleCommandEquivalent(key: lower, shift: text != lower) {
                return
            }
        }

        requestInsertionPointRevealForUserInput()
        let modifiers = consumeStickyCtrlAltModifiers()

        if text == "\n" || text == "\r" {
            emitKey(TerminalKeyEvent(key: .functional(.enter), modifiers: modifiers))
            return
        }
        if text == "\t" {
            emitKey(TerminalKeyEvent(key: .functional(.tab), modifiers: modifiers))
            return
        }

        if !modifiers.isEmpty {
            if text.unicodeScalars.count == 1, let scalar = text.unicodeScalars.first {
                emitModifiedUnicodeKey(scalar: scalar, modifiers: modifiers)
                return
            }
            for scalar in text.unicodeScalars {
                emitModifiedUnicodeKey(scalar: scalar, modifiers: modifiers)
            }
            return
        }

        eventReceiver?.hostView(self, didReceiveText: text)
    }

    public func deleteBackward() {
        guard !interactionContext.isHistoryOnly else { return }
        requestInsertionPointRevealForUserInput()
        if let marked = markedTextBuffer, !marked.isEmpty {
            var chars = Array(marked)
            chars.removeLast()
            if chars.isEmpty {
                markedTextBuffer = nil
                markedSelectedNSRange = NSRange(location: 0, length: 0)
                publishIMECompositionIfNeeded(nil)
            } else {
                let updated = String(chars)
                let utf16Len = (updated as NSString).length
                markedTextBuffer = updated
                markedSelectedNSRange = NSRange(location: utf16Len, length: 0)
                publishCurrentIMEComposition()
            }
            return
        }

        clearSelectionIfNeeded()
        let modifiers = consumeStickyCtrlAltModifiers()
        emitKey(TerminalKeyEvent(key: .functional(.backspace), modifiers: modifiers))
    }

    public enum SpecialKey: Equatable, Sendable {
        case esc, tab, ctrlC, ctrlD, ctrlZ, ctrlL, ctrlR
        case up, down, left, right, home, end, pageUp, pageDown
        case shiftEnter
        case literal(String)
    }

    public func sendSpecialKey(_ key: SpecialKey) {
        guard !interactionContext.isHistoryOnly else { return }
        requestInsertionPointRevealForUserInput()
        clearSelectionIfNeeded()
        let modifiers = consumeStickyCtrlAltModifiers()

        switch key {
        case .esc:
            emitKey(TerminalKeyEvent(key: .functional(.escape), modifiers: modifiers))
        case .tab:
            emitKey(TerminalKeyEvent(key: .functional(.tab), modifiers: modifiers))
        case .ctrlC:
            ctrlModifierState = .inactive
            emitKey(TerminalKeyEvent(key: .unicode(UInt32(UInt8(ascii: "c"))), modifiers: modifiers.union(.ctrl)))
        case .ctrlD:
            ctrlModifierState = .inactive
            emitKey(TerminalKeyEvent(key: .unicode(UInt32(UInt8(ascii: "d"))), modifiers: modifiers.union(.ctrl)))
        case .ctrlZ:
            ctrlModifierState = .inactive
            emitKey(TerminalKeyEvent(key: .unicode(UInt32(UInt8(ascii: "z"))), modifiers: modifiers.union(.ctrl)))
        case .ctrlL:
            ctrlModifierState = .inactive
            emitKey(TerminalKeyEvent(key: .unicode(UInt32(UInt8(ascii: "l"))), modifiers: modifiers.union(.ctrl)))
        case .ctrlR:
            ctrlModifierState = .inactive
            emitKey(TerminalKeyEvent(key: .unicode(UInt32(UInt8(ascii: "r"))), modifiers: modifiers.union(.ctrl)))
        case .up:
            emitKey(TerminalKeyEvent(key: .functional(.up), modifiers: modifiers))
        case .down:
            emitKey(TerminalKeyEvent(key: .functional(.down), modifiers: modifiers))
        case .left:
            emitKey(TerminalKeyEvent(key: .functional(.left), modifiers: modifiers))
        case .right:
            emitKey(TerminalKeyEvent(key: .functional(.right), modifiers: modifiers))
        case .home:
            emitKey(TerminalKeyEvent(key: .functional(.home), modifiers: modifiers))
        case .end:
            emitKey(TerminalKeyEvent(key: .functional(.end), modifiers: modifiers))
        case .pageUp:
            emitKey(TerminalKeyEvent(key: .functional(.pageUp), modifiers: modifiers))
        case .pageDown:
            emitKey(TerminalKeyEvent(key: .functional(.pageDown), modifiers: modifiers))
        case .shiftEnter:
            emitKey(TerminalKeyEvent(key: .functional(.enter), modifiers: modifiers.union(.shift)))
        case .literal(let literalText):
            guard !literalText.isEmpty else { return }
            if !modifiers.isEmpty, literalText.unicodeScalars.count == 1, let scalar = literalText.unicodeScalars.first {
                emitModifiedUnicodeKey(scalar: scalar, modifiers: modifiers)
            } else {
                eventReceiver?.hostView(self, didReceiveText: literalText)
            }
        }
    }

    // MARK: - Internal IME & Key Helpers

    func emitKey(_ event: TerminalKeyEvent, revealCursor: Bool = true) {
        if revealCursor { requestInsertionPointRevealForUserInput() }
        eventReceiver?.hostView(self, didReceiveKey: event)
    }

    func emitModifiedUnicodeKey(scalar: UnicodeScalar, modifiers: TerminalKeyModifiers) {
        var resolvedModifiers = modifiers
        let baseCodepoint: UInt32
        let shiftedKey: UnicodeScalar?
        if scalar.value >= 0x41 && scalar.value <= 0x5A {
            resolvedModifiers.insert(.shift)
            baseCodepoint = scalar.value + 0x20
            shiftedKey = scalar
        } else {
            baseCodepoint = scalar.value
            shiftedKey = nil
        }
        emitKey(
            TerminalKeyEvent(
                key: .unicode(baseCodepoint),
                modifiers: resolvedModifiers,
                eventType: .press,
                text: nil,
                shiftedKey: shiftedKey
            )
        )
    }

    func publishIMECompositionIfNeeded(_ composition: TerminalIMEComposition?) {
        guard composition != lastPublishedIMEComposition else { return }
        lastPublishedIMEComposition = composition
        eventReceiver?.hostView(self, didUpdateIMEComposition: composition)
    }

    private func publishCurrentIMEComposition() {
        guard let marked = markedTextBuffer, !marked.isEmpty else {
            publishIMECompositionIfNeeded(nil)
            return
        }
        let utf16Count = marked.utf16.count
        let lo = min(utf16Count, max(0, markedSelectedNSRange.location))
        let hi = min(utf16Count, max(lo, lo + max(0, markedSelectedNSRange.length)))
        let composition = TerminalIMEComposition(
            text: marked,
            selectedUTF16Range: lo..<hi,
            insertionUTF16Offset: hi
        )
        publishIMECompositionIfNeeded(composition)
    }

    private func consumeStickyCtrlAltModifiers() -> TerminalKeyModifiers {
        var mods: TerminalKeyModifiers = []
        if ctrlModifierState.isActive {
            mods.insert(.ctrl)
            var next = ctrlModifierState
            next.consumeIfLatched()
            ctrlModifierState = next
        }
        if altModifierState.isActive {
            mods.insert(.alt)
            var next = altModifierState
            next.consumeIfLatched()
            altModifierState = next
        }
        return mods
    }

    private func clearSelectionIfNeeded() {
        if presentedSnapshot?.selection != nil || activeDragAnchorHit != nil {
            activeDragAnchorHit = nil
            draggingHandleFixedHit = nil
            draggingHandleIsStart = nil
            dismissEditMenu()
            eventReceiver?.hostView(self, didRequestSelection: .clear)
        }
    }

    private func cgRect(from rect: TerminalRect) -> CGRect {
        CGRect(
            x: CGFloat(rect.x),
            y: CGFloat(rect.y),
            width: max(2.0, CGFloat(rect.width)),
            height: max(1.0, CGFloat(rect.height))
        )
    }

    private func fallbackInsertionRect() -> CGRect {
        let s = CGFloat(max(1e-4, viewportTransform.scale))
        let cellW = max(2.0, CGFloat(lastComputedCellMetrics.widthPoints) * s)
        let cellH = max(6.0, CGFloat(lastComputedCellMetrics.heightPoints) * s)
        return CGRect(x: CGFloat(horizontalInset), y: CGFloat(verticalInset), width: cellW, height: cellH)
    }
}
#endif
