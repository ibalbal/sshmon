/// Row-level history identity captured during a `readContent` search scan via `Terminal.sessionRow(at:)`.
public struct TerminalSearchRowAnchor: Sendable, Equatable {
    public let localRow: Int
    public let logicalLineID: UInt64
    public let logicalCellOffset: Int
    public let contentGeneration: UInt64

    public init(localRow: Int, logicalLineID: UInt64, logicalCellOffset: Int, contentGeneration: UInt64) {
        self.localRow = localRow
        self.logicalLineID = logicalLineID
        self.logicalCellOffset = logicalCellOffset
        self.contentGeneration = contentGeneration
    }
}

/// Immutable buffer/reflow/trim/row identity captured alongside search matches off-lock.
public struct TerminalSearchSnapshotIdentity: Sendable, Equatable {
    public let bufferGeneration: UInt64
    public let reflowGeneration: UInt64
    public let historyTrimBaseline: Int
    /// Unique matched rows sorted in strictly ascending `localRow` order.
    public let rowAnchors: [TerminalSearchRowAnchor]

    public init(
        bufferGeneration: UInt64,
        reflowGeneration: UInt64,
        historyTrimBaseline: Int,
        rowAnchors: [TerminalSearchRowAnchor]
    ) {
        self.bufferGeneration = bufferGeneration
        self.reflowGeneration = reflowGeneration
        self.historyTrimBaseline = historyTrimBaseline
        self.rowAnchors = rowAnchors
    }
}

public enum TerminalSearchStep: Sendable, Equatable {
    case previous
    case next
}

public enum TerminalSearchCommitKind: Sendable, Equatable {
    case matches(ranges: [TerminalHighlightRange], truncated: Bool, identity: TerminalSearchSnapshotIdentity)
    case noMatches
    case cleared
    case invalidRegex
}

public enum TerminalSearchCommitStatus: Sendable, Equatable {
    case ready
    case noMatches
    case cleared
    case invalidRegex
    case superseded
    case stale
}

public struct TerminalSearchCommitOutcome: Sendable, Equatable {
    public let generation: UInt64
    public let matchCount: Int
    public let currentIndex: Int?
    public let truncated: Bool
    public let status: TerminalSearchCommitStatus
    public let scrollState: TerminalScrollState
}

extension TerminalViewport {
    struct ManagedSearchState: Sendable {
        var generation: UInt64
        var status: TerminalSearchCommitStatus
        var currentIndex: Int?
        var truncated: Bool
        var bufferGeneration: UInt64
        var reflowGeneration: UInt64
        var origin: Int
        var rowAnchors: [TerminalSearchRowAnchor]

        func anchor(forOriginRow originRow: Int) -> TerminalSearchRowAnchor? {
            var lo = 0
            var hi = rowAnchors.count
            while lo < hi {
                let mid = lo + (hi - lo) / 2
                let midRow = rowAnchors[mid].localRow
                if midRow == originRow { return rowAnchors[mid] }
                if midRow < originRow { lo = mid + 1 } else { hi = mid }
            }
            return nil
        }

        func coversAllHitRows(in index: TerminalHighlightIndex) -> Bool {
            guard !rowAnchors.isEmpty else { return false }
            var prevRow = -1
            for anchor in rowAnchors {
                guard anchor.localRow > prevRow else { return false }
                prevRow = anchor.localRow
            }
            var lastVerifiedRow = -1
            for i in 0..<index.count {
                let hit = index[i]
                guard hit.startRow <= hit.endRow else { return false }
                for originRow in hit.startRow...hit.endRow {
                    if originRow == lastVerifiedRow { continue }
                    guard anchor(forOriginRow: originRow) != nil else { return false }
                    lastVerifiedRow = originRow
                }
            }
            return true
        }
    }
}

extension Terminal {
    /// Captures Q2 history identity (`sessionRow(at:)`) and row content generation
    /// for use inside `TerminalStateGuard.readContent`.
    public func searchRowAnchor(at localRow: Int) -> TerminalSearchRowAnchor? {
        guard let row = sessionRow(at: localRow),
              let line = buffer.lines.existingLine(at: localRow) else {
            return nil
        }
        return TerminalSearchRowAnchor(
            localRow: localRow,
            logicalLineID: row.logicalLineID,
            logicalCellOffset: row.logicalCellOffset,
            contentGeneration: line.contentGeneration
        )
    }

    /// Unified row-level validity predicate: requires exact Q2 logical line identity
    /// (`logicalLineID` + `logicalCellOffset`) AND unchanged `contentGeneration` with zero exemptions.
    func validateSearchRowLocked(localRow: Int, anchor: TerminalSearchRowAnchor, in targetBuffer: Buffer? = nil) -> Bool {
        let buf = targetBuffer ?? buffer
        guard anchor.contentGeneration != 0,
              localRow >= 0, localRow < buf.lines.count,
              let line = buf.lines.existingLine(at: localRow) else {
            return false
        }
        return line.logicalLineID == anchor.logicalLineID
            && line.logicalCellOffset == anchor.logicalCellOffset
            && line.contentGeneration == anchor.contentGeneration
    }

    /// Validates every recorded matched row anchor (first, middle, last, and target) under the same criterion.
    func validateAllSearchAnchorsLocked(
        search: TerminalViewport.ManagedSearchState,
        trimDelta: Int,
        in targetBuffer: Buffer? = nil
    ) -> Bool {
        guard !search.rowAnchors.isEmpty else { return false }
        for anchor in search.rowAnchors {
            if !validateSearchRowLocked(localRow: anchor.localRow - trimDelta, anchor: anchor, in: targetBuffer) {
                return false
            }
        }
        return true
    }

    /// Single source of truth for managed-search validity (used by commit, navigation, trim, and frame extraction).
    func validatedManagedSearchTrimDeltaLocked(
        _ overlay: TerminalViewport.Overlay,
        search: TerminalViewport.ManagedSearchState,
        in targetBuffer: Buffer? = nil
    ) -> Int? {
        let buf = targetBuffer ?? buffer
        guard search.status == .ready,
              search.bufferGeneration == bufferGeneration,
              search.reflowGeneration == reflowGeneration,
              buf.linesTop >= search.origin,
              let minStart = overlay.highlights.minStartRow,
              let maxEnd = overlay.highlights.maxEndRow else {
            return nil
        }
        let trimDelta = buf.linesTop - search.origin
        guard minStart - trimDelta >= 0,
              maxEnd - trimDelta < buf.lines.count,
              validateAllSearchAnchorsLocked(search: search, trimDelta: trimDelta, in: buf) else {
            return nil
        }
        return trimDelta
    }

    /// Invalidates normal-buffer search overlay in-lock after history trimming without rebuilding indices.
    func invalidateNormalSearchAfterHistoryTrimLocked() {
        stateOwner?.requireLock()
        let linesTop = normalBuffer.linesTop
        let validUpper = linesTop + normalBuffer.lines.count
        if let search = viewport.normal.search {
            guard search.status == .ready,
                  validatedManagedSearchTrimDeltaLocked(viewport.normal, search: search, in: normalBuffer) == nil else {
                return
            }
            if !viewport.normal.highlights.isEmpty {
                var empty = TerminalHighlightIndex([], version: 0)
                swap(&viewport.normal.highlights, &empty)
                stateOwner?.retireForOffLockRelease(empty)
                viewport.normal.origin = linesTop
            }
            viewport.normal.currentHighlight = nil
            if !search.rowAnchors.isEmpty { stateOwner?.retireForOffLockRelease(search.rowAnchors) }
            viewport.normal.search = TerminalViewport.ManagedSearchState(
                generation: search.generation, status: .stale, currentIndex: nil, truncated: false,
                bufferGeneration: bufferGeneration, reflowGeneration: reflowGeneration,
                origin: linesTop, rowAnchors: []
            )
            return
        }
        if let cur = viewport.normal.currentHighlight, cur.startRow < linesTop || cur.endRow >= validUpper {
            viewport.normal.currentHighlight = nil
        }
        if !viewport.normal.highlights.isEmpty,
           let maxEnd = viewport.normal.highlights.maxEndRow,
           maxEnd - (linesTop - viewport.normal.origin) < 0 {
            var empty = TerminalHighlightIndex([], version: 0)
            swap(&viewport.normal.highlights, &empty)
            stateOwner?.retireForOffLockRelease(empty)
            viewport.normal.origin = linesTop
        }
    }
}

private struct RetiredSearchResources {
    var activeIndex = TerminalHighlightIndex([], version: 0)
    var inactiveIndex = TerminalHighlightIndex([], version: 0)
    var activeAnchors: [TerminalSearchRowAnchor] = []
    var inactiveAnchors: [TerminalSearchRowAnchor] = []
}

extension TerminalStateGuard {
    /// Atomically commits search highlights, initial current match (index 0), minimal viewport
    /// scroll, generation check, unified history identity check, and authorization check in ONE lock.
    public func commitSearch(
        _ kind: TerminalSearchCommitKind,
        generation: UInt64,
        isAuthorized: () -> Bool = { true }
    ) -> TerminalSearchCommitOutcome {
        let effectiveKind: TerminalSearchCommitKind
        if case .matches(let ranges, _, _) = kind, ranges.isEmpty {
            effectiveKind = .noMatches
        } else {
            effectiveKind = kind
        }

        // Fast-path off-lock rejection before building a potentially large highlight index.
        let preparedIndex: (index: TerminalHighlightIndex, reused: Bool)?
        if case .matches(let ranges, _, _) = effectiveKind {
            let preflight: TerminalSearchCommitOutcome? = withViewportLock { terminal in
                guard renderAccess.snapshot.mode == .allowed, isAuthorized() else {
                    return emptySearchOutcome(generation: generation, status: .cleared, terminal: terminal)
                }
                guard generation > 0, generation == owner.latestSearchGeneration else {
                    return emptySearchOutcome(generation: generation, status: .superseded, terminal: terminal)
                }
                return nil
            }
            if let preflight { return preflight }
            preparedIndex = resolveSearchHighlightIndex(ranges)
        } else {
            preparedIndex = nil
        }

        var prepared = preparedIndex?.index ?? TerminalHighlightIndex([], version: 0)
        var retired = RetiredSearchResources()

        let outcome = withViewportMutation { terminal -> (TerminalSearchCommitOutcome, Bool) in
            guard renderAccess.snapshot.mode == .allowed, isAuthorized() else {
                return (emptySearchOutcome(generation: generation, status: .cleared, terminal: terminal), false)
            }
            guard generation > 0, generation == owner.latestSearchGeneration else {
                return (emptySearchOutcome(generation: generation, status: .superseded, terminal: terminal), false)
            }

            switch effectiveKind {
            case .cleared, .noMatches, .invalidRegex:
                let status: TerminalSearchCommitStatus = switch effectiveKind {
                case .cleared: .cleared
                case .noMatches: .noMatches
                case .invalidRegex: .invalidRegex
                case .matches: .cleared
                }
                let changed = clearManagedSearchLocked(
                    terminal: terminal, generation: generation, status: status, retired: &retired
                )
                return (emptySearchOutcome(generation: generation, status: status, terminal: terminal), changed)

            case .matches(_, let truncated, let identity):
                let count = prepared.count
                guard count > 0,
                      identity.bufferGeneration == terminal.bufferGeneration,
                      identity.reflowGeneration == terminal.reflowGeneration,
                      terminal.buffer.linesTop >= identity.historyTrimBaseline,
                      let minStart = prepared.minStartRow,
                      let maxEnd = prepared.maxEndRow else {
                    return staleOutcomeLocked(terminal: terminal, generation: generation, retired: &retired)
                }

                let trimDelta = terminal.buffer.linesTop - identity.historyTrimBaseline
                let candidateSearch = TerminalViewport.ManagedSearchState(
                    generation: generation,
                    status: .ready,
                    currentIndex: 0,
                    truncated: truncated,
                    bufferGeneration: terminal.bufferGeneration,
                    reflowGeneration: terminal.reflowGeneration,
                    origin: identity.historyTrimBaseline,
                    rowAnchors: identity.rowAnchors
                )
                guard minStart - trimDelta >= 0,
                      maxEnd - trimDelta < terminal.buffer.lines.count,
                      candidateSearch.coversAllHitRows(in: prepared),
                      terminal.validateAllSearchAnchorsLocked(search: candidateSearch, trimDelta: trimDelta),
                      let localFirst = prepared[0].offset(by: -trimDelta) else {
                    return staleOutcomeLocked(terminal: terminal, generation: generation, retired: &retired)
                }

                let previouslyInvalidManaged: Bool
                if let oldSearch = terminal.activeOverlay.search {
                    previouslyInvalidManaged = (terminal.validatedManagedSearchTrimDeltaLocked(
                        terminal.activeOverlay, search: oldSearch
                    ) == nil)
                    retired.activeAnchors = oldSearch.rowAnchors
                } else {
                    previouslyInvalidManaged = false
                }
                let highlightsChanged = applySearchHighlightsLocked(
                    prepared: &prepared,
                    reused: preparedIndex?.reused ?? false,
                    origin: identity.historyTrimBaseline,
                    current: localFirst,
                    terminal: terminal,
                    forceHighlightChange: previouslyInvalidManaged
                )
                terminal.activeOverlay.search = candidateSearch
                clearInactiveManagedSearchLocked(terminal: terminal, retired: &retired)

                let scrolled: Bool
                if let target = minimalScrollTargetLocked(for: localFirst, terminal: terminal) {
                    scrolled = applyScrollLocked(.toLine(target), terminal: terminal).changed
                } else {
                    scrolled = false
                }
                return (TerminalSearchCommitOutcome(
                    generation: generation, matchCount: count, currentIndex: 0,
                    truncated: truncated, status: .ready,
                    scrollState: terminal.scrollState
                ), highlightsChanged || scrolled)
            }
        }

        withExtendedLifetime(prepared) {}
        withExtendedLifetime(retired) {}
        return outcome
    }

    /// Atomically advances/rewinds the active search match inside `TerminalHighlightIndex.sorted`,
    /// verifies authorization, generation, and unified validity across all hits, and applies minimal
    /// scroll in ONE lock without rebuilding `TerminalHighlightIndex`.
    public func navigateSearch(
        _ step: TerminalSearchStep,
        generation: UInt64,
        isAuthorized: () -> Bool = { true }
    ) -> TerminalSearchCommitOutcome {
        var retired = RetiredSearchResources()

        let outcome = withViewportMutation { terminal -> (TerminalSearchCommitOutcome, Bool) in
            guard renderAccess.snapshot.mode == .allowed, isAuthorized() else {
                return (emptySearchOutcome(generation: generation, status: .cleared, terminal: terminal), false)
            }
            let latest = owner.latestSearchGeneration
            if latest == 0 && generation == 0 {
                return (emptySearchOutcome(generation: 0, status: .cleared, terminal: terminal), false)
            }
            guard generation > 0, generation == latest else {
                return (emptySearchOutcome(generation: generation, status: .superseded, terminal: terminal), false)
            }
            guard let search = terminal.activeOverlay.search, search.generation == generation else {
                return staleOutcomeLocked(terminal: terminal, generation: generation, retired: &retired)
            }
            guard search.status == .ready else {
                return (emptySearchOutcome(generation: generation, status: search.status, terminal: terminal), false)
            }

            let count = terminal.activeOverlay.highlights.count
            guard count > 0,
                  let trimDelta = terminal.validatedManagedSearchTrimDeltaLocked(
                    terminal.activeOverlay, search: search
                  ) else {
                return staleOutcomeLocked(terminal: terminal, generation: generation, retired: &retired)
            }

            let current = search.currentIndex ?? 0
            let nextIndex = (step == .next) ? ((current + 1) % count) : ((current - 1 + count) % count)
            guard let localHit = terminal.activeOverlay.highlights[nextIndex].offset(by: -trimDelta) else {
                return staleOutcomeLocked(terminal: terminal, generation: generation, retired: &retired)
            }

            terminal.activeOverlay.search?.currentIndex = nextIndex
            let currentChanged = applyCurrentSearchHighlightLocked(localHit, terminal: terminal)
            let scrolled: Bool
            if let target = minimalScrollTargetLocked(for: localHit, terminal: terminal) {
                scrolled = applyScrollLocked(.toLine(target), terminal: terminal).changed
            } else {
                scrolled = false
            }
            return (TerminalSearchCommitOutcome(
                generation: generation, matchCount: count, currentIndex: nextIndex,
                truncated: search.truncated, status: .ready,
                scrollState: terminal.scrollState
            ), currentChanged || scrolled)
        }

        withExtendedLifetime(retired) {}
        return outcome
    }

    private func emptySearchOutcome(
        generation: UInt64,
        status: TerminalSearchCommitStatus,
        terminal: Terminal
    ) -> TerminalSearchCommitOutcome {
        TerminalSearchCommitOutcome(
            generation: generation, matchCount: 0, currentIndex: nil,
            truncated: false, status: status,
            scrollState: terminal.scrollState
        )
    }

    private func staleOutcomeLocked(
        terminal: Terminal,
        generation: UInt64,
        retired: inout RetiredSearchResources
    ) -> (TerminalSearchCommitOutcome, Bool) {
        let changed = clearManagedSearchLocked(
            terminal: terminal, generation: generation, status: .stale, retired: &retired
        )
        return (emptySearchOutcome(generation: generation, status: .stale, terminal: terminal), changed)
    }

    private func minimalScrollTargetLocked(
        for range: TerminalHighlightRange,
        terminal: Terminal
    ) -> Int? {
        guard !terminal.isCurrentBufferAlternate, terminal.rows > 0 else { return nil }
        let yDisp = terminal.buffer.yDisp
        let yBase = terminal.buffer.yBase
        let rows = terminal.rows
        if range.startRow >= yDisp && range.endRow < yDisp + rows { return nil }
        let rawTarget = (range.startRow < yDisp) ? range.startRow : min(range.startRow, range.endRow - rows + 1)
        let clamped = min(yBase, max(0, rawTarget))
        return clamped == yDisp ? nil : clamped
    }

    private func clearInactiveManagedSearchLocked(
        terminal: Terminal,
        retired: inout RetiredSearchResources
    ) {
        guard let inactiveSearch = terminal.inactiveOverlay.search else { return }
        retired.inactiveAnchors = inactiveSearch.rowAnchors
        if !terminal.inactiveOverlay.highlights.isEmpty {
            var empty = TerminalHighlightIndex([], version: 0)
            swap(&terminal.inactiveOverlay.highlights, &empty)
            retired.inactiveIndex = empty
        }
        terminal.inactiveOverlay.currentHighlight = nil
        terminal.inactiveOverlay.search = nil
    }

    private func clearManagedSearchLocked(
        terminal: Terminal,
        generation: UInt64,
        status: TerminalSearchCommitStatus,
        retired: inout RetiredSearchResources
    ) -> Bool {
        let hadHighlights = !terminal.activeOverlay.highlights.isEmpty
        let hadCurrent = terminal.activeOverlay.currentHighlight != nil
        if hadHighlights {
            var empty = TerminalHighlightIndex([], version: 0)
            swap(&terminal.activeOverlay.highlights, &empty)
            retired.activeIndex = empty
            terminal.activeOverlay.origin = terminal.buffer.linesTop
        }
        if hadCurrent {
            terminal.activeOverlay.currentHighlight = nil
        }
        if let existing = terminal.activeOverlay.search {
            retired.activeAnchors = existing.rowAnchors
        }
        terminal.activeOverlay.search = TerminalViewport.ManagedSearchState(
            generation: generation,
            status: status,
            currentIndex: nil,
            truncated: false,
            bufferGeneration: terminal.bufferGeneration,
            reflowGeneration: terminal.reflowGeneration,
            origin: terminal.buffer.linesTop,
            rowAnchors: []
        )
        clearInactiveManagedSearchLocked(terminal: terminal, retired: &retired)
        return hadHighlights || hadCurrent
    }
}
