import AppKit
import Foundation
import os
import SSHMonCore
import SwiftTerm

private let semanticShellLogger = Logger(subsystem: "com.airtty.sshmon", category: "SemanticShell")

/// Pure value-type descriptor for the sticky OSC 133 command banner above a scrolled terminal pane.
struct TerminalStickyCommandBanner: Equatable, Sendable {
    let blockID: UInt64
    let commandText: String
    let isRunning: Bool
    let exitCode: Int?
    let durationText: String?
    let promptBufferRow: Int
}

extension SSHShellView {
    // MARK: - OSC 133 Semantic Snapshot, Prompt Navigation & Command Output Copy

    func refreshSemanticSnapshot(force: Bool = false) async {
        guard let driver else {
            cachedSemanticSnapshot = nil
            cachedSemanticRevision = 0
            (superview as? TerminalContainer)?.refreshSemanticCommandGutter()
            return
        }
        let targetRevision = driver.state.semanticRevision
        if !force && cachedSemanticSnapshot != nil && cachedSemanticRevision == targetRevision {
            return
        }
        let snapshot = await driver.semanticSnapshot()
        // Ignore stale completions if the view rebound to another session while awaiting.
        guard self.driver?.id == snapshot.sessionID else { return }
        cachedSemanticSnapshot = snapshot
        cachedSemanticRevision = snapshot.revision
        (superview as? TerminalContainer)?.refreshSemanticCommandGutter()
        semanticCommandStateChangedHandler?()
    }

    @discardableResult
    func jumpToPreviousCommandPrompt() -> Bool {
        guard !isAlternateScreen, let blocks = cachedSemanticSnapshot?.blocks, !blocks.isEmpty else {
            return false
        }
        let topRow = currentViewportTopRow()
        let anchorRow: Int
        if scrollbackDistance > 0,
           let covering = blocks.last(where: {
               $0.promptStartRow <= topRow && ($0.phase == .running || $0.fullRowRange.upperBound >= topRow)
           }) {
            anchorRow = covering.promptStartRow
        } else {
            anchorRow = topRow
        }
        guard let target = blocks.last(where: { $0.promptStartRow < anchorRow }) else {
            return false
        }
        jumpToBufferRow(target.promptStartRow)
        return true
    }

    @discardableResult
    func jumpToNextCommandPrompt() -> Bool {
        guard !isAlternateScreen else { return false }
        let blocks = cachedSemanticSnapshot?.blocks ?? []
        let topRow = currentViewportTopRow()
        if let target = blocks.first(where: { $0.promptStartRow > topRow }) {
            jumpToBufferRow(target.promptStartRow)
            return true
        }
        if scrollbackDistance > 0 {
            returnToLatest()
            (superview as? TerminalContainer)?.refreshSemanticCommandGutter()
            semanticCommandStateChangedHandler?()
            return true
        }
        return false
    }

    func jumpToBufferRow(_ targetBufferRow: Int) {
        guard !isAlternateScreen, let driver else { return }
        cancelMomentumScrolling()
        scrollAccumulator.reset()
        subrowOffset = 0
        surfaceHost?.updateSubrowOffset(0)
        driver.scroll(.toLine(max(0, targetBufferRow)))
        showScrollIndicator()
        fadeScrollIndicator()
        notifyViewport()
        (superview as? TerminalContainer)?.refreshSemanticCommandGutter()
        semanticCommandStateChangedHandler?()
    }

    /// Matches HEAD `MacTerminalView.extractLastCommandOutput`: prefers the most recent `.finished`
    /// command block and falls back to the currently `.running` block only when no finished block exists.
    static func preferredLastCommandBlock(in blocks: [SemanticCommandBlock]) -> SemanticCommandBlock? {
        blocks.last(where: { $0.phase == .finished })
            ?? blocks.last(where: { $0.phase == .running })
    }

    @discardableResult
    func copyLastCommandOutput(includeCommand: Bool = false) async -> Bool {
        if cachedSemanticSnapshot == nil || cachedSemanticRevision != (driver?.state.semanticRevision ?? 0) {
            await refreshSemanticSnapshot(force: true)
        }
        guard let snapshot = cachedSemanticSnapshot,
              let targetBlock = Self.preferredLastCommandBlock(in: snapshot.blocks) else {
            return false
        }
        return await copyCommandBlockOutput(targetBlock, revision: snapshot.revision, includeCommand: includeCommand)
    }

    @discardableResult
    func copyCommandBlockOutput(
        _ block: SemanticCommandBlock,
        revision: UInt64? = nil,
        includeCommand: Bool = false
    ) async -> Bool {
        guard let driver else { return false }
        let resolvedRevision = revision ?? cachedSemanticSnapshot?.revision ?? driver.state.semanticRevision
        do {
            let extracted = try await driver.commandOutput(
                blockID: block.id,
                revision: resolvedRevision,
                includeCommand: includeCommand
            ).trimmingCharacters(in: CharacterSet(charactersIn: "\r\n"))
            guard !extracted.isEmpty else { return false }
            clipboard.clearContents()
            clipboard.setString(extracted, forType: .string)
            clipboardCopiedFeedback?()
            return true
        } catch is TerminalSemanticReadError {
            // Stale revision or trimmed block: safely decline without corrupting clipboard (P2-00 §13.6.1).
            return false
        } catch is CancellationError {
            return false
        } catch {
            semanticShellLogger.error("Unexpected commandOutput read failure: \(String(describing: error), privacy: .public)")
            return false
        }
    }

    func semanticCommandBlock(at event: NSEvent) -> SemanticCommandBlock? {
        guard !isAlternateScreen,
              let blocks = cachedSemanticSnapshot?.blocks,
              !blocks.isEmpty else {
            return nil
        }
        let localPoint = convert(event.locationInWindow, from: nil)
        guard let hit = hitTestSnapshot(atViewPoint: localPoint) else { return nil }
        return blocks.last { $0.fullRowRange.contains(hit.absoluteRow) }
    }

    func resolveStickyCommandBanner() -> TerminalStickyCommandBanner? {
        guard !isAlternateScreen,
              let blocks = cachedSemanticSnapshot?.blocks,
              !blocks.isEmpty else {
            return nil
        }
        let yDisp = currentViewportTopRow()
        var lo = 0
        var hi = blocks.count
        while lo < hi {
            let mid = lo + (hi - lo) / 2
            if blocks[mid].promptStartRow < yDisp {
                lo = mid + 1
            } else {
                hi = mid
            }
        }
        var covering: SemanticCommandBlock?
        var idx = lo - 1
        while idx >= 0 {
            let candidate = blocks[idx]
            if candidate.phase == .running || candidate.fullRowRange.upperBound >= yDisp {
                covering = candidate
                break
            }
            idx -= 1
        }
        guard let covering else { return nil }
        if scrollbackDistance == 0 && covering.phase != .running {
            return nil
        }

        let rawCommand = (covering.commandText ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let commandTitle: String
        if !rawCommand.isEmpty {
            commandTitle = String(cleanLabel(rawCommand).prefix(72))
        } else {
            commandTitle = "命令输出"
        }
        let durationStr = (covering.duration ?? covering.liveDuration())
            .flatMap(SemanticCommandGutterView.formatDuration)
        return TerminalStickyCommandBanner(
            blockID: covering.id,
            commandText: commandTitle,
            isRunning: covering.phase == .running,
            exitCode: covering.exitCode,
            durationText: durationStr,
            promptBufferRow: covering.promptStartRow
        )
    }

    // MARK: - Snapshot-Based Logical-Line Semantic Link Resolution & Activation

    struct ResolvedSemanticLink: Equatable, Sendable {
        let hit: SemanticLinkHit
        let rawLink: String
        let absoluteRow: Int
        let hoveredColumnsOnTargetRow: Range<Int>
    }

    func resolveSemanticLinkHit(at event: NSEvent) -> SemanticLinkHit? {
        resolveSemanticLinkMatch(at: event)?.hit
    }

    func resolveSemanticLinkMatch(at event: NSEvent) -> ResolvedSemanticLink? {
        guard let snapshot = latestPresentedSnapshot else { return nil }
        let localPoint = convert(event.locationInWindow, from: nil)
        guard let hit = snapshot.hitTest(point: topDownPoint(fromViewPoint: localPoint)) else {
            return nil
        }
        let cwd = currentDirectoryProvider?() ?? driver?.state.workingDirectory
        if let explicit = hit.hyperlink, !explicit.isEmpty,
           let classified = SemanticLinkHit.classify(explicit, currentDirectory: cwd) {
            let cols = Self.explicitHyperlinkColumnRange(
                in: snapshot,
                absoluteRow: hit.absoluteRow,
                column: hit.column,
                url: explicit,
                fallbackSpan: hit.columnSpan
            )
            return ResolvedSemanticLink(
                hit: classified,
                rawLink: explicit,
                absoluteRow: hit.absoluteRow,
                hoveredColumnsOnTargetRow: cols
            )
        }
        guard let targetIdx = snapshot.visibleLines.firstIndex(where: { $0.absoluteRow == hit.absoluteRow }) else {
            return nil
        }
        let targetLine = snapshot.visibleLines[targetIdx]
        guard !targetLine.text.isEmpty, hit.utf16Offset < targetLine.text.utf16.count else {
            return nil
        }

        // Assemble full logical line across adjacent soft-wrapped rows (`isWrappedFromPrevious`).
        let lines = snapshot.visibleLines
        var startIdx = targetIdx
        while startIdx > 0
            && lines[startIdx].isWrappedFromPrevious
            && lines[startIdx - 1].absoluteRow == lines[startIdx].absoluteRow - 1 {
            startIdx -= 1
        }
        var endIdx = targetIdx
        while endIdx + 1 < lines.count
            && lines[endIdx + 1].isWrappedFromPrevious
            && lines[endIdx + 1].absoluteRow == lines[endIdx].absoluteRow + 1 {
            endIdx += 1
        }

        var logicalText = ""
        var targetRowUTF16Start = 0
        var targetRowUTF16End = 0
        for idx in startIdx...endIdx {
            let rowLen = lines[idx].text.utf16.count
            if idx == targetIdx {
                targetRowUTF16Start = logicalText.utf16.count
                targetRowUTF16End = targetRowUTF16Start + rowLen
            }
            logicalText.append(lines[idx].text)
        }
        let logicalOffset = targetRowUTF16Start + hit.utf16Offset
        guard let extracted = Self.extractImplicitLinkToken(in: logicalText, aroundUTF16Offset: logicalOffset),
              let classified = SemanticLinkHit.classify(extracted.token, currentDirectory: cwd) else {
            return nil
        }

        let overlapStart = max(extracted.utf16Range.lowerBound, targetRowUTF16Start) - targetRowUTF16Start
        let overlapEnd = min(extracted.utf16Range.upperBound, targetRowUTF16End) - targetRowUTF16Start
        let startCol = targetLine.column(forUTF16Offset: overlapStart)
        let lastCharOffset = max(overlapStart, overlapEnd - 1)
        let lastColStart = targetLine.column(forUTF16Offset: lastCharOffset)
        let lastColSpan = targetLine.mapping(forColumn: lastColStart)?.columnSpan ?? 1
        let hoverCols = startCol..<max(startCol + 1, lastColStart + lastColSpan)

        return ResolvedSemanticLink(
            hit: classified,
            rawLink: classified.displayString,
            absoluteRow: hit.absoluteRow,
            hoveredColumnsOnTargetRow: hoverCols
        )
    }

    func handleSemanticLinkActivation(
        hit: SemanticLinkHit,
        rawLink: String,
        params: [String: String]
    ) {
        if let semanticLinkOpened, semanticLinkOpened(hit, rawLink, params) {
            return
        }
        switch hit {
        case .web(let url), .localhost(let url, _):
            browserOpener(url)
        case .file:
            break
        }
    }

    private func currentViewportTopRow() -> Int {
        driver?.state.scroll.topLine ?? latestPresentedSnapshot?.viewportStartLine ?? 0
    }

    private static func explicitHyperlinkColumnRange(
        in snapshot: TerminalPresentedSnapshot,
        absoluteRow: Int,
        column: Int,
        url: String,
        fallbackSpan: Int
    ) -> Range<Int> {
        guard let line = snapshot.line(forAbsoluteRow: absoluteRow) else {
            return column..<(column + max(1, fallbackSpan))
        }
        var lo = column
        while lo > 0 && line.hyperlinks[lo - 1] == url { lo -= 1 }
        var hi = column + max(1, fallbackSpan)
        while hi < snapshot.layout.columns && line.hyperlinks[hi] == url { hi += 1 }
        return lo..<max(lo + 1, hi)
    }

    private static func extractImplicitLinkToken(
        in text: String,
        aroundUTF16Offset offset: Int
    ) -> (token: String, utf16Range: Range<Int>)? {
        let utf16 = text.utf16
        guard !utf16.isEmpty, offset >= 0, offset < utf16.count else { return nil }
        let pivotUTF16 = utf16.index(utf16.startIndex, offsetBy: offset)
        guard let strIdx = pivotUTF16.samePosition(in: text) ?? text.indices.last else { return nil }

        let hardDelimiters = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\"'`<>"))
        func isHardDelimiter(_ idx: String.Index) -> Bool {
            text[idx].unicodeScalars.allSatisfy { hardDelimiters.contains($0) }
        }
        guard !isHardDelimiter(strIdx) else { return nil }

        var start = strIdx
        while start > text.startIndex {
            let prev = text.index(before: start)
            if isHardDelimiter(prev) { break }
            start = prev
        }
        var end = text.index(after: strIdx)
        while end < text.endIndex && !isHardDelimiter(end) {
            end = text.index(after: end)
        }

        // If the token embeds a URL scheme (e.g. Markdown `[docs](https://...)` or `url=https://...`)
        // and the pointer is inside that URL, advance `start` to the scheme prefix.
        let rawSlice = text[start..<end]
        for scheme in ["https://", "http://", "file://"] {
            if let schemeRange = rawSlice.range(of: scheme, options: [.caseInsensitive]),
               schemeRange.lowerBound > start,
               strIdx >= schemeRange.lowerBound {
                start = schemeRange.lowerBound
                break
            }
        }

        // Trim leading wrappers while preserving IPv6 bare localhost (`[::1]:port`).
        while start < end {
            let ch = text[start]
            if ch == "(" || ch == "{" {
                start = text.index(after: start)
            } else if ch == "[", !text[start..<end].hasPrefix("[::1]:") {
                start = text.index(after: start)
            } else {
                break
            }
        }

        // Trim trailing sentence punctuation and unbalanced closing wrappers while preserving balanced
        // parentheses inside URLs (e.g. Wikipedia) and compiler paths (e.g. `src/app.ts(42,10)`).
        while start < end {
            let prev = text.index(before: end)
            let ch = text[prev]
            if ",.;!?".contains(ch) {
                end = prev
            } else if ch == ")" || ch == "]" || ch == "}" {
                let openChar: Character = (ch == ")") ? "(" : (ch == "]" ? "[" : "{")
                let candidate = text[start..<end]
                let openCount = candidate.filter { $0 == openChar }.count
                let closeCount = candidate.filter { $0 == ch }.count
                if closeCount > openCount {
                    end = prev
                } else {
                    break
                }
            } else {
                break
            }
        }

        guard start < end else { return nil }
        let startUTF16 = utf16.distance(from: utf16.startIndex, to: start)
        let endUTF16 = utf16.distance(from: utf16.startIndex, to: end)
        guard offset >= startUTF16 && offset < endUTF16 else { return nil }
        return (String(text[start..<end]), startUTF16..<endUTF16)
    }
}
