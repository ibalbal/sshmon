import Foundation
import SwiftTerm

/// Off-lock logical-line buffer scanner and atomic viewport search/navigation bridge (§13.3).
/// The sole owner of the match set, active hit, and monotonic search generation is
/// `TerminalStateGuard` (`TerminalStateGuard.swift` / `TerminalViewport+Search.swift`);
/// neither `TerminalSessionCore` nor platform layers retain a copy of the match array.
enum TerminalSessionSearchEngine {
    static let maxSearchMatches = 10_000
    /// Boundary characters matching legacy `SearchEngine.nonWordCharacters`.
    private static let nonWordCharacters: Set<Character> = Set(" ~!@#$%^&*()+`-=[]{}|\\;:\"',./<>?")

    enum PreparedQuery: Sendable {
        case clear
        case invalidRegex
        case plain(text: String, caseSensitive: Bool, wholeWord: Bool)
        case regex(NSRegularExpression, wholeWord: Bool)
    }

    static func prepare(_ query: TerminalSearchQuery?) -> PreparedQuery {
        guard let query, !query.text.isEmpty else {
            return .clear
        }
        if query.isRegex {
            let options: NSRegularExpression.Options = query.caseSensitive ? [] : [.caseInsensitive]
            do {
                return .regex(
                    try NSRegularExpression(pattern: query.text, options: options),
                    wholeWord: query.wholeWord
                )
            } catch {
                return .invalidRegex
            }
        }
        return .plain(
            text: query.text,
            caseSensitive: query.caseSensitive,
            wholeWord: query.wholeWord
        )
    }

    /// Evaluates whole-word boundaries against `nonWordCharacters` (matching legacy `SearchEngine.isWholeWord`),
    /// while also rejecting matches whose boundaries fall inside a composed grapheme cluster.
    static func isWholeWord(utf16Range: NSRange, in text: String) -> Bool {
        guard utf16Range.location >= 0,
              utf16Range.length > 0,
              let range = Range(utf16Range, in: text) else {
            return false
        }

        let beforeIsBoundary: Bool
        if range.lowerBound == text.startIndex {
            beforeIsBoundary = true
        } else {
            guard text.rangeOfComposedCharacterSequence(at: range.lowerBound).lowerBound == range.lowerBound else {
                return false
            }
            let prevIndex = text.index(before: range.lowerBound)
            beforeIsBoundary = nonWordCharacters.contains(text[prevIndex])
        }

        let afterIsBoundary: Bool
        if range.upperBound == text.endIndex {
            afterIsBoundary = true
        } else {
            guard text.rangeOfComposedCharacterSequence(at: range.upperBound).lowerBound == range.upperBound else {
                return false
            }
            afterIsBoundary = nonWordCharacters.contains(text[range.upperBound])
        }

        return beforeIsBoundary && afterIsBoundary
    }

    /// Scans the active buffer in document order by logical lines (joining soft-wrapped rows),
    /// recording Q2 history row identity (`Terminal.searchRowAnchor(at:)`) for every matched row.
    /// Caps recorded matches at `maxMatches` (10,000) and sets `truncated == true` only when a
    /// `(maxMatches + 1)`-th match exists.
    static func scan(
        terminal: Terminal,
        prepared: PreparedQuery,
        maxMatches: Int = maxSearchMatches
    ) -> TerminalSearchCommitKind {
        switch prepared {
        case .clear:
            return .cleared
        case .invalidRegex:
            return .invalidRegex
        case .plain, .regex:
            break
        }
        guard maxMatches > 0 else { return .noMatches }

        let totalRows = TerminalSessionTextAndSearch.lineCount(in: terminal)
        guard totalRows > 0, let headerRow = terminal.sessionRow(at: 0) else {
            return .noMatches
        }

        var matches: [TerminalHighlightRange] = []
        var rowAnchors: [TerminalSearchRowAnchor] = []
        var truncated = false

        var utf16StartRow: [Int] = []
        var utf16StartCol: [Int] = []
        var utf16EndRow: [Int] = []
        var utf16EndCol: [Int] = []
        var paragraphAnchors: [Int: TerminalSearchRowAnchor] = [:]

        func recordAnchors(from startRow: Int, through endRow: Int) {
            for r in startRow...endRow {
                if rowAnchors.last?.localRow == r { continue }
                if let anchor = paragraphAnchors[r] {
                    rowAnchors.append(anchor)
                }
            }
        }

        var rowIndex = 0
        while rowIndex < totalRows && !truncated {
            // Group one logical paragraph: starting physical row plus consecutive `isWrapped` rows.
            let groupStart = rowIndex
            var groupEnd = rowIndex + 1
            while groupEnd < totalRows,
                  let nextInfo = terminal.sessionRow(at: groupEnd),
                  nextInfo.isWrapped {
                groupEnd += 1
            }
            rowIndex = groupEnd

            utf16StartRow.removeAll(keepingCapacity: true)
            utf16StartCol.removeAll(keepingCapacity: true)
            utf16EndRow.removeAll(keepingCapacity: true)
            utf16EndCol.removeAll(keepingCapacity: true)
            paragraphAnchors.removeAll(keepingCapacity: true)

            var paragraphText = ""
            for localRow in groupStart..<groupEnd {
                guard let line = TerminalSessionTextAndSearch.bufferLine(in: terminal, localRow: localRow),
                      let anchor = terminal.searchRowAnchor(at: localRow) else {
                    continue
                }
                paragraphAnchors[localRow] = anchor

                let trimmedLen = min(line.count, line.getTrimmedLength())
                guard trimmedLen > 0 else { continue }
                paragraphText.reserveCapacity(paragraphText.utf8.count + trimmedLen)

                var col = 0
                while col < trimmedLen {
                    let cell = line[col]
                    let ch = TerminalSessionScreenReader.cellCharacter(cell, in: terminal)
                    let width = (cell.width == 2 && col + 1 < line.count) ? 2 : 1
                    let colEnd = min(line.count, col + width)
                    paragraphText.append(ch)
                    for _ in 0..<ch.utf16.count {
                        utf16StartRow.append(localRow)
                        utf16StartCol.append(col)
                        utf16EndRow.append(localRow)
                        utf16EndCol.append(colEnd)
                    }
                    col += width
                }
            }

            let utf16Len = utf16StartCol.count
            guard utf16Len > 0 else { continue }

            switch prepared {
            case .regex(let compiledRegex, let wholeWord):
                compiledRegex.enumerateMatches(
                    in: paragraphText,
                    options: [],
                    range: NSRange(location: 0, length: utf16Len)
                ) { result, _, stop in
                    guard let match = result, match.range.length > 0 else { return }
                    let lo = match.range.location
                    let hi = lo + match.range.length - 1
                    guard lo >= 0, hi < utf16Len else { return }
                    if wholeWord && !Self.isWholeWord(utf16Range: match.range, in: paragraphText) {
                        return
                    }
                    if matches.count >= maxMatches {
                        truncated = true
                        stop.pointee = true
                        return
                    }
                    let startRow = utf16StartRow[lo]
                    let endRow = utf16EndRow[hi]
                    matches.append(
                        TerminalHighlightRange(
                            startRow: startRow,
                            startCol: utf16StartCol[lo],
                            endRow: endRow,
                            endCol: utf16EndCol[hi]
                        )
                    )
                    recordAnchors(from: startRow, through: endRow)
                }

            case .plain(let text, let caseSensitive, let wholeWord):
                let compareOptions: NSString.CompareOptions = caseSensitive ? [] : [.caseInsensitive]
                let nsText = paragraphText as NSString
                var cursor = 0
                while cursor < utf16Len {
                    let found = nsText.range(
                        of: text,
                        options: compareOptions,
                        range: NSRange(location: cursor, length: utf16Len - cursor)
                    )
                    guard found.location != NSNotFound, found.length > 0 else { break }
                    let lo = found.location
                    let hi = lo + found.length - 1
                    guard lo >= 0, hi < utf16Len else { break }
                    if wholeWord && !Self.isWholeWord(utf16Range: found, in: paragraphText) {
                        if let range = Range(found, in: paragraphText), range.lowerBound < paragraphText.endIndex {
                            let nextIdx = paragraphText.index(after: range.lowerBound)
                            let nextUTF16 = paragraphText.utf16.distance(from: paragraphText.startIndex, to: nextIdx)
                            cursor = max(lo + 1, nextUTF16)
                        } else {
                            cursor = lo + 1
                        }
                        continue
                    }
                    if matches.count >= maxMatches {
                        truncated = true
                        break
                    }
                    let startRow = utf16StartRow[lo]
                    let endRow = utf16EndRow[hi]
                    matches.append(
                        TerminalHighlightRange(
                            startRow: startRow,
                            startCol: utf16StartCol[lo],
                            endRow: endRow,
                            endCol: utf16EndCol[hi]
                        )
                    )
                    recordAnchors(from: startRow, through: endRow)
                    cursor = found.location + found.length
                }

            case .clear, .invalidRegex:
                break
            }
        }

        guard !matches.isEmpty else {
            return .noMatches
        }
        let identity = TerminalSearchSnapshotIdentity(
            bufferGeneration: headerRow.bufferGeneration,
            reflowGeneration: headerRow.reflowGeneration,
            historyTrimBaseline: headerRow.historyTrimBaseline,
            rowAnchors: rowAnchors
        )
        return .matches(ranges: matches, truncated: truncated, identity: identity)
    }
}

extension TerminalSearchSummary {
    init(_ outcome: TerminalSearchCommitOutcome) {
        let mappedStatus: TerminalSearchStatus
        switch outcome.status {
        case .ready: mappedStatus = .ready
        case .noMatches: mappedStatus = .noMatches
        case .cleared: mappedStatus = .cleared
        case .invalidRegex: mappedStatus = .invalidRegex
        case .superseded: mappedStatus = .superseded
        case .stale: mappedStatus = .stale
        }
        self.init(
            generation: outcome.generation,
            matchCount: outcome.matchCount,
            currentIndex: outcome.currentIndex,
            truncated: outcome.truncated,
            status: mappedStatus,
            matchRows: outcome.matchRows,
            totalRows: outcome.totalRows
        )
    }

    static func redacted(generation: UInt64) -> TerminalSearchSummary {
        TerminalSearchSummary(
            generation: generation,
            matchCount: 0,
            currentIndex: nil,
            truncated: false,
            status: .cleared
        )
    }
}

extension TerminalSessionCore {
    public func search(_ query: TerminalSearchQuery?) async -> TerminalSearchSummary {
        guard canRead else { return .redacted(generation: 0) }
        let generation = stateGuard.allocateSearchGeneration()
        let prepared = TerminalSessionSearchEngine.prepare(query)
        switch prepared {
        case .plain, .regex:
            // Supersede any earlier in-flight input-follow so it cannot snap the viewport back to
            // bottom between parser-queue search positioning and MainActor return.
            scrollRevision &+= 1
        case .clear, .invalidRegex:
            break
        }
        let outcome = await withCheckedContinuation { continuation in
            driver.enqueueSearch(prepared, generation: generation, continuation: continuation)
        }
        return finalizeSearchOutcome(outcome, requestedGeneration: generation)
    }

    public func moveSearch(
        _ direction: TerminalSearchDirection,
        generation: UInt64
    ) async -> TerminalSearchSummary {
        guard canRead else { return .redacted(generation: generation) }
        if generation > 0 && generation == stateGuard.latestSearchGeneration {
            scrollRevision &+= 1
        }
        let step: TerminalSearchStep = (direction == .next) ? .next : .previous
        let outcome = await withCheckedContinuation { continuation in
            driver.enqueueMoveSearch(step, generation: generation, continuation: continuation)
        }
        return finalizeSearchOutcome(outcome, requestedGeneration: generation)
    }

    private func finalizeSearchOutcome(
        _ outcome: TerminalSearchCommitOutcome,
        requestedGeneration: UInt64
    ) -> TerminalSearchSummary {
        guard canRead else { return .redacted(generation: requestedGeneration) }
        syncScrollMirrorFromGuard()
        let latest = stateGuard.latestSearchGeneration
        let isCurrent = (requestedGeneration == 0) ? (latest == 0) : (requestedGeneration == latest)
        guard isCurrent else {
            return TerminalSearchSummary(
                generation: requestedGeneration,
                matchCount: 0,
                currentIndex: nil,
                truncated: false,
                status: .superseded
            )
        }
        return TerminalSearchSummary(outcome)
    }
}

extension TerminalSessionParserDriver {
    func enqueueSearch(
        _ prepared: TerminalSessionSearchEngine.PreparedQuery,
        generation: UInt64,
        continuation: CheckedContinuation<TerminalSearchCommitOutcome, Never>
    ) {
        parserQueue.async { [stateGuard, scope = checkpointController.scope] in
            guard scope.isLive else {
                continuation.resume(returning: stateGuard.commitSearch(.cleared, generation: generation, isAuthorized: { false }))
                return
            }
            guard stateGuard.latestSearchGeneration == generation else {
                continuation.resume(returning: stateGuard.commitSearch(.cleared, generation: generation, isAuthorized: { scope.isLive }))
                return
            }
            let commitKind: TerminalSearchCommitKind
            switch prepared {
            case .clear:
                commitKind = .cleared
            case .invalidRegex:
                commitKind = .invalidRegex
            case .plain, .regex:
                commitKind = stateGuard.readContent { terminal in
                    TerminalSessionSearchEngine.scan(terminal: terminal, prepared: prepared)
                }
            }
            let outcome = stateGuard.commitSearch(
                commitKind,
                generation: generation,
                isAuthorized: { scope.isLive }
            )
            continuation.resume(returning: outcome)
        }
    }

    func enqueueMoveSearch(
        _ step: TerminalSearchStep,
        generation: UInt64,
        continuation: CheckedContinuation<TerminalSearchCommitOutcome, Never>
    ) {
        parserQueue.async { [stateGuard, scope = checkpointController.scope] in
            let outcome = stateGuard.navigateSearch(
                step,
                generation: generation,
                isAuthorized: { scope.isLive }
            )
            continuation.resume(returning: outcome)
        }
    }
}
