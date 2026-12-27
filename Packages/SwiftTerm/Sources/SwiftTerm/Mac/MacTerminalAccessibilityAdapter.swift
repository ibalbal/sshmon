#if os(macOS)
import AppKit
import Foundation
import os

/// VoiceOver / `NSAccessibility` adapter driven strictly by `TerminalPresentedSnapshot`
/// (P2-00 §5.2.1; P2-05C §3.2, §4.2 #6).
///
/// Guarantees:
/// - Zero live `Terminal` access and zero duplicate text/layout calculations.
/// - Emits `.valueChanged` ONLY when VoiceOver (or an injected accessibility observer) is active AND
///   `textContentRevision` advances or session identity / availability changes — cursor blink phase
///   changes, pure theme color updates, and VoiceOver-off typing NEVER trigger AX spam.
/// - Immediately clears exposed text when `snapshot` becomes `nil` (unbind or logout revocation).
@MainActor
public final class MacTerminalAccessibilityAdapter {
    public typealias NotificationPoster = @MainActor (NSView, NSAccessibility.Notification) -> Void

    public var sessionTitle: String?
    public var statusDescription: String?

    private let postNotification: NotificationPoster
    private let activeChecker: (@Sendable () -> Bool)?
    private let voiceOverEnabledLock = OSAllocatedUnfairLock(initialState: false)
    private var voiceOverObservation: NSKeyValueObservation?
    private var hasSyncedSnapshot = false
    private var lastSessionID: UInt64 = 0
    private var lastTextContentRevision: UInt64 = 0
    private var lastSelection: TerminalSelectionRange?

    /// Thread-safe fast gate checked on the render/GPU callback thread before enqueueing a main-queue
    /// accessibility sync hop: `false` when VoiceOver is disabled in production (zero main-queue wakeup).
    nonisolated public var needsPresentedSnapshotSync: Bool {
        if let activeChecker {
            return activeChecker()
        }
        return voiceOverEnabledLock.withLock { $0 }
    }

    public init(
        postNotification: NotificationPoster? = nil,
        isAccessibilityActive: (@Sendable () -> Bool)? = nil
    ) {
        if let postNotification {
            self.postNotification = postNotification
            self.activeChecker = isAccessibilityActive ?? { true }
        } else {
            self.postNotification = { view, notification in
                NSAccessibility.post(element: view, notification: notification)
            }
            self.activeChecker = isAccessibilityActive
            if isAccessibilityActive == nil {
                let lock = self.voiceOverEnabledLock
                lock.withLock { $0 = NSWorkspace.shared.isVoiceOverEnabled }
                self.voiceOverObservation = NSWorkspace.shared.observe(\.isVoiceOverEnabled, options: [.new]) { workspace, _ in
                    let enabled = workspace.isVoiceOverEnabled
                    lock.withLock { $0 = enabled }
                }
            }
        }
    }

    deinit {
        voiceOverObservation?.invalidate()
    }

    // MARK: - Change Notification Gate

    /// Compares `snapshot` against the last notified state and posts VoiceOver notifications
    /// strictly on meaningful visible text or selection changes when accessibility is active.
    public func sync(snapshot: TerminalPresentedSnapshot?, view: NSView) {
        let shouldPost = needsPresentedSnapshotSync
        guard let snapshot else {
            let hadContent = hasSyncedSnapshot
            let hadSelection = lastSelection != nil
            hasSyncedSnapshot = false
            lastSessionID = 0
            lastTextContentRevision = 0
            lastSelection = nil
            guard shouldPost else { return }
            if hadContent {
                postNotification(view, .valueChanged)
            }
            if hadSelection {
                postNotification(view, .selectedTextChanged)
            }
            return
        }

        guard shouldPost else { return }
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
            let segEnd = seg.range.location + seg.range.length
            if index < segEnd {
                return lineIndex
            }
            let nextStart = (lineIndex + 1 < segments.count) ? segments[lineIndex + 1].range.location : Int.max
            if index < nextStart {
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

    public func accessibilityTerminalRect(
        for range: NSRange,
        in snapshot: TerminalPresentedSnapshot?
    ) -> TerminalRect? {
        guard let snapshot else { return nil }
        let segments = lineUTF16Segments(in: snapshot)
        guard !segments.isEmpty, range.location != NSNotFound else {
            return snapshot.clipRect
        }

        let targetStart = max(0, range.location)
        if range.length <= 0 {
            let lineIndex = accessibilityLine(for: targetStart, in: snapshot)
            let seg = segments[min(lineIndex, segments.count - 1)]
            let localOffset = max(0, min(seg.range.length, targetStart - seg.range.location))
            let col = min(max(0, snapshot.layout.columns - 1), seg.line.column(forUTF16Offset: localOffset))
            let rect = seg.line.rect(forColumnRange: col..<(col + 1), layout: snapshot.layout)
                .intersection(snapshot.clipRect)
            if !rect.isEmpty { return rect }
            return snapshot.insertionPointRect ?? snapshot.clipRect
        }

        let targetEnd = targetStart + range.length
        var unionRect: TerminalRect?

        for (lineIndex, seg) in segments.enumerated() {
            let segStart = seg.range.location
            let segEnd = seg.range.location + seg.range.length
            let nextStart = (lineIndex + 1 < segments.count) ? segments[lineIndex + 1].range.location : segEnd
            // 1. Half-open intersection with line text [segStart, segEnd).
            if segEnd > segStart && targetEnd > segStart && targetStart < segEnd {
                let localStart = max(0, targetStart - segStart)
                let localEnd = min(seg.range.length, targetEnd - segStart)
                if localStart < localEnd {
                    let startCol = seg.line.column(forUTF16Offset: localStart)
                    let endCol = max(startCol + 1, seg.line.column(forUTF16Offset: localEnd))
                    let rect = seg.line.rect(forColumnRange: startCol..<endCol, layout: snapshot.layout)
                        .intersection(snapshot.clipRect)
                    if !rect.isEmpty { unionRect = Self.union(unionRect, rect) }
                }
            }
            // 2. Independently, half-open intersection with hard '\n' separator [segEnd, nextStart).
            if nextStart > segEnd && targetEnd > segEnd && targetStart < nextStart {
                let endCol = min(
                    max(0, snapshot.layout.columns - 1),
                    seg.line.column(forUTF16Offset: seg.range.length)
                )
                let rect = seg.line.rect(forColumnRange: endCol..<(endCol + 1), layout: snapshot.layout)
                    .intersection(snapshot.clipRect)
                if !rect.isEmpty { unionRect = Self.union(unionRect, rect) }
            }
        }

        if let unionRect {
            return unionRect
        }
        return snapshot.insertionPointRect ?? snapshot.clipRect
    }

    private static func union(_ existing: TerminalRect?, _ next: TerminalRect) -> TerminalRect {
        guard let existing else { return next }
        let minX = min(existing.minX, next.minX)
        let minY = min(existing.minY, next.minY)
        let maxX = max(existing.maxX, next.maxX)
        let maxY = max(existing.maxY, next.maxY)
        return TerminalRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    public func accessibilityFrame(
        for range: NSRange,
        in snapshot: TerminalPresentedSnapshot?,
        view: MacTerminalSurfaceView
    ) -> NSRect {
        guard let rect = accessibilityTerminalRect(for: range, in: snapshot) else { return .zero }
        return view.screenRect(fromTerminalRect: rect)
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
