import AppKit
import Foundation
import SSHMonCore
import SwiftTerm

extension SSHShellView: @preconcurrency NSTextInputClient {
    // MARK: - NSTextInputClient (Presentation-Only Preedit, Snapshot-Anchored Geometry)

    func clearIMEComposition() {
        let hadMarked = hasMarkedText()
        markedTextStorage = nil
        markedSelectedRange = NSRange(location: NSNotFound, length: 0)
        pendingKeyDownEvent = nil
        if hadMarked {
            surfaceHost?.updateIMEComposition(nil)
        }
    }

    func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        let attr = attributedString(from: string)
        guard attr.length > 0 else {
            clearIMEComposition()
            return
        }
        markedTextStorage = attr
        markedSelectedRange = selectedRange
        didEmitFromInterpretKeyEvents = true
        pendingKeyDownEvent = nil

        let text = attr.string
        let utf16Count = text.utf16.count
        let clampedLocation = selectedRange.location == NSNotFound
            ? utf16Count
            : max(0, min(utf16Count, selectedRange.location))
        let clampedLength = selectedRange.location == NSNotFound
            ? 0
            : max(0, min(utf16Count - clampedLocation, selectedRange.length))
        let selectedUTF16 = clampedLocation..<(clampedLocation + clampedLength)
        let styleSpans = buildPreeditStyleSpans(from: attr, selectedRange: selectedUTF16)

        let composition = TerminalIMEComposition(
            text: text,
            selectedUTF16Range: selectedUTF16,
            insertionUTF16Offset: selectedUTF16.upperBound,
            styleSpans: styleSpans
        )
        // Preedit enters presentation ONLY — never terminal buffer, copy, checkpoint, or input-follow.
        surfaceHost?.updateIMEComposition(composition)
    }

    func unmarkText() {
        clearIMEComposition()
    }

    func insertText(_ string: Any, replacementRange: NSRange) {
        let text = plainString(from: string)
        let wasComposing = hasMarkedText()
        let pendingEvent = pendingKeyDownEvent
        pendingKeyDownEvent = nil
        markedTextStorage = nil
        markedSelectedRange = NSRange(location: NSNotFound, length: 0)
        if wasComposing {
            surfaceHost?.updateIMEComposition(nil)
        }
        didEmitFromInterpretKeyEvents = true

        guard acceptsShellInput, let text, !text.isEmpty else { return }

        if !wasComposing,
           let pendingEvent,
           text.unicodeScalars.count == 1,
           let scalar = text.unicodeScalars.first,
           scalar.value <= 0x7F || pendingEvent.characters == text,
           let keyEvent = MacTerminalEventMapper.keyEvent(
               from: pendingEvent,
               eventType: pendingEvent.isARepeat ? .repeatPress : .press,
               optionAsMeta: optionAsMetaKey,
               isComposing: false,
               textOverride: text,
               textKind: .normal
           ) {
            emitKeyInput(keyEvent, from: pendingEvent)
            return
        }

        // Committed IME text (CJK, dead-key accents, emoji, full-width punctuation):
        // emit once via `.text(text)` so Core sends exact UTF-8 and honors input-follow.
        emitCommittedTextInput(text)
    }

    func hasMarkedText() -> Bool {
        (markedTextStorage?.length ?? 0) > 0
    }

    func markedRange() -> NSRange {
        guard let length = markedTextStorage?.length, length > 0 else {
            return NSRange(location: NSNotFound, length: 0)
        }
        return NSRange(location: 0, length: length)
    }

    func selectedRange() -> NSRange {
        if hasMarkedText(), markedSelectedRange.location != NSNotFound {
            return markedSelectedRange
        }
        return NSRange(location: NSNotFound, length: 0)
    }

    func validAttributesForMarkedText() -> [NSAttributedString.Key] {
        [.underlineStyle, .markedClauseSegment]
    }

    func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? {
        guard let marked = markedTextStorage, marked.length > 0 else { return nil }
        let clampedStart = max(0, min(marked.length, range.location))
        let clampedEnd = max(clampedStart, min(marked.length, clampedStart + max(0, range.length)))
        let effective = NSRange(location: clampedStart, length: clampedEnd - clampedStart)
        actualRange?.pointee = effective
        return marked.attributedSubstring(from: effective)
    }

    func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        actualRange?.pointee = range
        guard let snapshot = latestPresentedSnapshot else {
            return fallbackCaretScreenRect()
        }

        let topDownRect: TerminalRect
        if let preedit = snapshot.preeditGeometry {
            if range.location != NSNotFound && range.length > 0 {
                let start = max(0, range.location)
                let end = max(start, start + range.length)
                topDownRect = preedit.rect(forUTF16Range: start..<end)
            } else {
                topDownRect = preedit.insertionCaretRect
            }
        } else if let insertion = snapshot.insertionPointRect {
            topDownRect = insertion
        } else if let anchorCell = snapshot.characterRect(
            absoluteRow: snapshot.inputAnchor.bufferRow,
            column: snapshot.inputAnchor.col
        ) {
            topDownRect = anchorCell
        } else {
            let clampedRow = max(0, min(max(0, snapshot.layout.rows - 1), snapshot.inputAnchor.viewportRow))
            let clampedCol = max(0, min(max(0, snapshot.layout.columns - 1), snapshot.inputAnchor.col))
            let gridCell = snapshot.layout.cellRectPoints(viewportRow: clampedRow, column: clampedCol, columnSpan: 1)
            topDownRect = snapshot.layout.viewportTransform.gridToView(gridCell)
        }

        let localRect = viewRect(fromTopDown: topDownRect)
        let windowRect = convert(localRect, to: nil)
        return window?.convertToScreen(windowRect) ?? windowRect
    }

    func characterIndex(for point: NSPoint) -> Int {
        guard let snapshot = latestPresentedSnapshot else { return NSNotFound }
        let windowPoint = window?.convertPoint(fromScreen: point) ?? point
        let localPoint = convert(windowPoint, from: nil)
        guard let hit = snapshot.hitTest(point: topDownPoint(fromViewPoint: localPoint)) else {
            return NSNotFound
        }
        return hit.utf16Offset
    }

    // MARK: - Private Helpers

    private func attributedString(from raw: Any) -> NSAttributedString {
        if let attributed = raw as? NSAttributedString { return attributed }
        if let plain = raw as? String { return NSAttributedString(string: plain) }
        if let nsPlain = raw as? NSString { return NSAttributedString(string: nsPlain as String) }
        return NSAttributedString()
    }

    private func plainString(from raw: Any) -> String? {
        if let attributed = raw as? NSAttributedString { return attributed.string }
        if let plain = raw as? String { return plain }
        if let nsPlain = raw as? NSString { return nsPlain as String }
        return nil
    }

    private func buildPreeditStyleSpans(
        from attributed: NSAttributedString,
        selectedRange: Range<Int>
    ) -> [TerminalPreeditStyleSpan] {
        var spans: [TerminalPreeditStyleSpan] = []
        let fullRange = NSRange(location: 0, length: attributed.length)
        attributed.enumerateAttributes(in: fullRange, options: []) { attrs, range, _ in
            guard range.length > 0 else { return }
            let underlineVal = (attrs[.underlineStyle] as? NSNumber)?.intValue ?? NSUnderlineStyle.single.rawValue
            let style = NSUnderlineStyle(rawValue: underlineVal)
            let isThick = style.contains(.thick)
            let rangeEnd = range.location + range.length
            let isSelected = isThick || (!selectedRange.isEmpty && range.location < selectedRange.upperBound && rangeEnd > selectedRange.lowerBound)
            spans.append(
                TerminalPreeditStyleSpan(
                    utf16Location: range.location,
                    utf16Length: range.length,
                    isUnderlined: underlineVal != 0,
                    isThickUnderline: isThick,
                    isSelectedClause: isSelected
                )
            )
        }
        return spans
    }

    private func fallbackCaretScreenRect() -> NSRect {
        let localRect = NSRect(x: 0, y: isFlipped ? 0 : max(0, bounds.height - rowHeight), width: 2, height: rowHeight)
        let windowRect = convert(localRect, to: nil)
        return window?.convertToScreen(windowRect) ?? windowRect
    }
}
