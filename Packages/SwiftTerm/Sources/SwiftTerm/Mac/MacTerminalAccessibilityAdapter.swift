#if os(macOS)
import AppKit
import Foundation

/// VoiceOver / `NSAccessibility` adapter driven strictly by `TerminalPresentedSnapshot`
/// (P2-00 §5.2.1; P2-05C §3.2, §4.2 #6).
///
/// Guarantees:
/// - Zero live `Terminal` access and zero duplicate text/layout calculations.
/// - Emits `.valueChanged` ONLY when `textContentRevision` advances or session identity / availability
///   changes — cursor blink phase changes and pure theme color updates NEVER trigger VoiceOver spam.
/// - Immediately clears exposed text when `snapshot` becomes `nil` (unbind or logout revocation).
@MainActor
public final class MacTerminalAccessibilityAdapter {
    public typealias NotificationPoster = @MainActor (NSView, NSAccessibility.Notification) -> Void

    public var sessionTitle: String?
    public var statusDescription: String?

    private let postNotification: NotificationPoster
    private var hasSyncedSnapshot = false
    private var lastSessionID: UInt64 = 0
    private var lastTextContentRevision: UInt64 = 0
    private var lastSelection: TerminalSelectionRange?

    public init(
        postNotification: @escaping NotificationPoster = { view, notification in
            NSAccessibility.post(element: view, notification: notification)
        }
    ) {
        self.postNotification = postNotification
    }

    // MARK: - Change Notification Gate

    /// Compares `snapshot` against the last notified state and posts VoiceOver notifications
    /// strictly on meaningful visible text or selection changes.
    public func sync(snapshot: TerminalPresentedSnapshot?, view: NSView) {
        guard let snapshot else {
            let hadContent = hasSyncedSnapshot
            let hadSelection = lastSelection != nil
            hasSyncedSnapshot = false
            lastSessionID = 0
            lastTextContentRevision = 0
            lastSelection = nil
            if hadContent {
                postNotification(view, .valueChanged)
            }
            if hadSelection {
                postNotification(view, .selectedTextChanged)
            }
            return
        }

        let valueChanged = !hasSyncedSnapshot
            || snapshot.sessionID != lastSessionID
            || snapshot.textContentRevision != lastTextContentRevision
        let selectionChanged = hasSyncedSnapshot
            ? (snapshot.selection != lastSelection)
            : (snapshot.selection != nil)

        hasSyncedSnapshot = true
        lastSessionID = snapshot.sessionID
        lastTextContentRevision = snapshot.textContentRevision
        lastSelection = snapshot.selection

        if valueChanged {
            postNotification(view, .valueChanged)
        }
        if selectionChanged {
            postNotification(view, .selectedTextChanged)
        }
    }

    // MARK: - NSAccessibility Readouts (Pure Functions of TerminalPresentedSnapshot)

    public func accessibilityRole() -> NSAccessibility.Role {
        .textArea
    }

    public func accessibilityLabel() -> String {
        let base = (sessionTitle?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap {
            $0.isEmpty ? nil : $0
        } ?? "终端"
        if let status = statusDescription?.trimmingCharacters(in: .whitespacesAndNewlines), !status.isEmpty {
            return "\(base)，\(status)"
        }
        return base
    }

    public func accessibilityValue(for snapshot: TerminalPresentedSnapshot?) -> String {
        snapshot?.visibleText() ?? ""
    }

    public func visibleLineTexts(for snapshot: TerminalPresentedSnapshot?) -> [String] {
        guard let snapshot else { return [] }
        return viewportLines(in: snapshot).map(\.text)
    }

    public func accessibilityNumberOfCharacters(for snapshot: TerminalPresentedSnapshot?) -> Int {
        accessibilityValue(for: snapshot).utf16.count
    }

    public func accessibilityVisibleCharacterRange(for snapshot: TerminalPresentedSnapshot?) -> NSRange {
        NSRange(location: 0, length: accessibilityNumberOfCharacters(for: snapshot))
    }

    public func accessibilitySelectedText(for snapshot: TerminalPresentedSnapshot?) -> String {
        snapshot?.selectedTextInVisibleLines() ?? ""
    }

    public func accessibilitySelectedTextRange(for snapshot: TerminalPresentedSnapshot?) -> NSRange {
        guard let snapshot else { return NSRange(location: 0, length: 0) }
        let segments = lineUTF16Segments(in: snapshot)
        guard !segments.isEmpty else { return NSRange(location: 0, length: 0) }

        if let sel = snapshot.selection {
            let (sRow, sCol, eRow, eCol) = (sel.startRow, sel.startCol) <= (sel.endRow, sel.endCol)
                ? (sel.startRow, sel.startCol, sel.endRow, sel.endCol)
                : (sel.endRow, sel.endCol, sel.startRow, sel.startCol)
            var lowerOffset: Int?
            var upperOffset: Int?
            for seg in segments {
                let row = seg.line.absoluteRow
                guard row >= sRow && row <= eRow else { continue }
                let rowStartCol = (row == sRow) ? sCol : 0
                let rowEndCol = (row == eRow) ? eCol : snapshot.layout.columns
                let localStart = utf16Offset(forColumn: rowStartCol, in: seg.line, inclusiveEnd: false)
                let localEnd = utf16Offset(forColumn: rowEndCol, in: seg.line, inclusiveEnd: true)
                let absStart = seg.range.location + localStart
                let absEnd = seg.range.location + max(localStart, localEnd)
                lowerOffset = min(lowerOffset ?? absStart, absStart)
                upperOffset = max(upperOffset ?? absEnd, absEnd)
            }
            if let lo = lowerOffset, let hi = upperOffset, hi >= lo {
                return NSRange(location: lo, length: hi - lo)
            }
        }

        // Fall back to logical input anchor caret offset when no selection is active.
        if let anchorSeg = segments.first(where: { $0.line.viewportRow == snapshot.inputAnchor.viewportRow }) {
            let offset = utf16Offset(forColumn: snapshot.inputAnchor.col, in: anchorSeg.line, inclusiveEnd: false)
            return NSRange(location: anchorSeg.range.location + offset, length: 0)
        }
        return NSRange(location: 0, length: 0)
    }

    public func accessibilityString(for range: NSRange, in snapshot: TerminalPresentedSnapshot?) -> String? {
        guard range.location != NSNotFound, range.length >= 0 else { return nil }
        let full = accessibilityValue(for: snapshot) as NSString
        guard range.location <= full.length else { return nil }
        let clampedLength = min(range.length, full.length - range.location)
        return full.substring(with: NSRange(location: range.location, length: clampedLength))
    }

    public func accessibilityLine(for index: Int, in snapshot: TerminalPresentedSnapshot?) -> Int {
        guard let snapshot, index >= 0 else { return 0 }
        let segments = lineUTF16Segments(in: snapshot)
        guard !segments.isEmpty else { return 0 }
        for (lineIndex, seg) in segments.enumerated() {
            let end = seg.range.location + seg.range.length
            if index <= end {
                return lineIndex
            }
        }
        return max(0, segments.count - 1)
    }

    public func accessibilityRange(forLine line: Int, in snapshot: TerminalPresentedSnapshot?) -> NSRange {
        guard let snapshot, line >= 0 else { return NSRange(location: 0, length: 0) }
        let segments = lineUTF16Segments(in: snapshot)
        guard line < segments.count else { return NSRange(location: 0, length: 0) }
        return segments[line].range
    }

    public func accessibilityFrame(
        for range: NSRange,
        in snapshot: TerminalPresentedSnapshot?,
        view: MacTerminalSurfaceView
    ) -> NSRect {
        guard let snapshot else { return .zero }
        let segments = lineUTF16Segments(in: snapshot)
        guard !segments.isEmpty else {
            return view.screenRect(fromTerminalRect: snapshot.clipRect)
        }
        guard range.location != NSNotFound else {
            return view.screenRect(fromTerminalRect: snapshot.clipRect)
        }

        let targetStart = max(0, range.location)
        let targetEnd = max(targetStart, targetStart + max(0, range.length))
        var unionRect: TerminalRect?

        for seg in segments {
            let segStart = seg.range.location
            let segEnd = seg.range.location + seg.range.length
            if targetEnd < segStart || (targetStart > segEnd && range.length > 0) {
                continue
            }
            if range.length == 0 && (targetStart < segStart || targetStart > segEnd) {
                continue
            }
            let localStart = max(0, targetStart - segStart)
            let localEnd = max(localStart, min(seg.range.length, targetEnd - segStart))
            let startCol = seg.line.column(forUTF16Offset: localStart)
            let endCol = max(startCol + 1, seg.line.column(forUTF16Offset: max(localStart, localEnd)))
            let rect = seg.line.rect(forColumnRange: startCol..<endCol, layout: snapshot.layout)
                .intersection(snapshot.clipRect)
            guard !rect.isEmpty else { continue }
            if let existing = unionRect {
                let minX = min(existing.minX, rect.minX)
                let minY = min(existing.minY, rect.minY)
                let maxX = max(existing.maxX, rect.maxX)
                let maxY = max(existing.maxY, rect.maxY)
                unionRect = TerminalRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
            } else {
                unionRect = rect
            }
        }

        if let unionRect {
            return view.screenRect(fromTerminalRect: unionRect)
        }
        if let insertion = snapshot.insertionPointRect {
            return view.screenRect(fromTerminalRect: insertion)
        }
        return view.screenRect(fromTerminalRect: snapshot.clipRect)
    }

    public func accessibilityInsertionPointRect(
        for snapshot: TerminalPresentedSnapshot?,
        in view: MacTerminalSurfaceView
    ) -> NSRect? {
        guard let rect = snapshot?.insertionPointRect else { return nil }
        return view.screenRect(fromTerminalRect: rect)
    }

    // MARK: - Internal UTF-16 <-> Snapshot Line Mapping

    private struct LineSegment {
        let line: TerminalPresentedLine
        let range: NSRange
    }

    private func viewportLines(in snapshot: TerminalPresentedSnapshot) -> [TerminalPresentedLine] {
        snapshot.visibleLines.filter { $0.viewportRow >= 0 && $0.viewportRow < snapshot.layout.rows }
    }

    private func lineUTF16Segments(in snapshot: TerminalPresentedSnapshot) -> [LineSegment] {
        let lines = viewportLines(in: snapshot)
        var segments: [LineSegment] = []
        segments.reserveCapacity(lines.count)
        var cursor = 0
        for (idx, line) in lines.enumerated() {
            if idx > 0 && !line.isWrappedFromPrevious {
                cursor += 1 // '\n' separator matching `TerminalPresentedSnapshot.visibleText()`
            }
            let length = line.text.utf16.count
            segments.append(LineSegment(line: line, range: NSRange(location: cursor, length: length)))
            cursor += length
        }
        return segments
    }

    private func utf16Offset(
        forColumn column: Int,
        in line: TerminalPresentedLine,
        inclusiveEnd: Bool
    ) -> Int {
        let maxLen = line.text.utf16.count
        guard !line.cellMappings.isEmpty else { return 0 }
        for entry in line.cellMappings where !entry.isPlaceholder {
            let entryEnd = entry.column + entry.columnSpan
            if inclusiveEnd {
                if column <= entry.column { return min(maxLen, entry.utf16Range.lowerBound) }
                if column < entryEnd { return min(maxLen, entry.utf16Range.upperBound) }
            } else {
                if column < entryEnd { return min(maxLen, entry.utf16Range.lowerBound) }
            }
        }
        return maxLen
    }
}
#endif
