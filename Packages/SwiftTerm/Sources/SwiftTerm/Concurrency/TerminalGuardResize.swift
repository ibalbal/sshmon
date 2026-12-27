import Foundation

/// Atomic engine configuration update executed between parse slices in strict order:
/// cell metrics → grid resize (only when dimensions differ from actual terminal grid) →
/// theme palette → cursor style → scrollback → image relayout & single render publication.
public struct TerminalGuardConfigurationUpdate: Sendable, Equatable {
    public let cols: Int
    public let rows: Int
    public let cellMetrics: TerminalCellMetrics?
    public let palette: TerminalGuardThemePalette?
    public let cursorStyle: CursorStyle?
    public let scrollbackLines: Int?
    public let queryResponsePolicy: TerminalQueryResponsePolicy?

    public init(
        cols: Int, rows: Int, cellMetrics: TerminalCellMetrics? = nil,
        palette: TerminalGuardThemePalette? = nil, cursorStyle: CursorStyle? = nil,
        scrollbackLines: Int? = nil, queryResponsePolicy: TerminalQueryResponsePolicy? = nil
    ) {
        self.cols = cols; self.rows = rows; self.cellMetrics = cellMetrics
        self.palette = palette; self.cursorStyle = cursorStyle
        self.scrollbackLines = scrollbackLines; self.queryResponsePolicy = queryResponsePolicy
    }
}

public struct TerminalGuardConfigurationCommitResult: Sendable, Equatable {
    public let gridChanged: Bool
    public let scrollbackChanged: Bool
    public let appliedCols: Int
    public let appliedRows: Int
    public let anythingChanged: Bool

    public init(gridChanged: Bool, scrollbackChanged: Bool = false, appliedCols: Int, appliedRows: Int, anythingChanged: Bool) {
        self.gridChanged = gridChanged; self.scrollbackChanged = scrollbackChanged
        self.appliedCols = appliedCols; self.appliedRows = appliedRows; self.anythingChanged = anythingChanged
    }
}

extension TerminalStateGuard {
    private struct ResizeStageSnapshot {
        let clampedCols: Int
        let clampedRows: Int
        let oldCols: Int
        let oldYBase: Int
        let initialYDisp: Int
        let tabStopWidth: Int
        let oldNormal: Buffer
        let oldAlt: Buffer
    }

    private struct StagedResizeBuffers {
        let stagedNormal: Buffer
        let stagedAlt: Buffer
        let oldAnchors: [(id: UInt64, offset: Int)]
        let oldRowToNewRow: [Int]
    }

    private func captureResizeStageLocked(cols: Int, rows: Int, terminal: Terminal) -> ResizeStageSnapshot? {
        let clampedCols = max(cols, terminal.MINIMUM_COLS)
        let clampedRows = max(rows, terminal.MINIMUM_ROWS)
        guard clampedCols != terminal.cols || clampedRows != terminal.rows else { return nil }
        owner.readingContent = true
        return ResizeStageSnapshot(
            clampedCols: clampedCols, clampedRows: clampedRows, oldCols: terminal.cols,
            oldYBase: terminal.normalBuffer.yBase, initialYDisp: terminal.normalBuffer.yDisp,
            tabStopWidth: terminal.tabStopWidth, oldNormal: terminal.normalBuffer, oldAlt: terminal.altBuffer
        )
    }

    private static func stageOffLockResize(_ snap: ResizeStageSnapshot) -> StagedResizeBuffers {
        let oldCount = snap.oldNormal.lines.count
        var oldAnchors: [(id: UInt64, offset: Int)] = []
        oldAnchors.reserveCapacity(oldCount)
        for idx in 0..<oldCount {
            if let line = snap.oldNormal.lines.existingLine(at: idx) {
                oldAnchors.append((line.logicalLineID, line.logicalCellOffset))
            } else {
                oldAnchors.append((0, 0))
            }
        }
        let stagedNormal = Buffer(cloningForOffLockResize: snap.oldNormal, targetCols: snap.clampedCols, initialYDisp: snap.initialYDisp)
        let dy = stagedNormal.savedY - stagedNormal.y
        stagedNormal.resize(newCols: snap.clampedCols, newRows: snap.clampedRows)
        stagedNormal.savedY = max(0, min(stagedNormal.y + dy, snap.clampedRows - 1))
        stagedNormal.setupTabStops(index: snap.oldCols, tabStopWidth: snap.tabStopWidth)
        let stagedAlt = Buffer(cloningForOffLockResize: snap.oldAlt, targetCols: snap.clampedCols, initialYDisp: 0)
        stagedAlt.resize(newCols: snap.clampedCols, newRows: snap.clampedRows)
        stagedAlt.setupTabStops(index: snap.oldCols, tabStopWidth: snap.tabStopWidth)
        let map = buildOldRowToNewRowMap(oldAnchors: oldAnchors, stagedLines: stagedNormal.lines)
        return StagedResizeBuffers(stagedNormal: stagedNormal, stagedAlt: stagedAlt, oldAnchors: oldAnchors, oldRowToNewRow: map)
    }

    private static func remappedYDisp(liveYDisp: Int, snap: ResizeStageSnapshot, staged: StagedResizeBuffers) -> Int {
        if liveYDisp >= snap.oldYBase { return staged.stagedNormal.yBase }
        if liveYDisp >= 0 && liveYDisp < staged.oldRowToNewRow.count {
            return min(max(0, staged.oldRowToNewRow[liveYDisp]), staged.stagedNormal.yBase)
        }
        return staged.stagedNormal.yBase
    }

    /// Commits configuration fields in strict spec order under a single guard lock:
    /// 1. cell metrics → 2. grid resize → 3. theme palette → 4. cursor style → 5. scrollback → 6. staged images.
    private func commitOrderedConfigLocked(
        _ update: TerminalGuardConfigurationUpdate, terminal: Terminal, metricsChanged: Bool,
        gridStage: (snap: ResizeStageSnapshot, staged: StagedResizeBuffers)?,
        stagedImages: [TerminalGuardImages.StagedRelayoutEntry], hasVirtual: Bool,
        retiredBuffers: inout [Any]
    ) -> (anythingChanged: Bool, scrollbackChanged: Bool) {
        if metricsChanged, let nextMetrics = update.cellMetrics { owner.cellMetrics = nextMetrics }
        var gridChanged = false
        if let gridStage {
            let remapped = Self.remappedYDisp(liveYDisp: terminal.normalBuffer.yDisp, snap: gridStage.snap, staged: gridStage.staged)
            retiredBuffers = terminal.commitOffLockResize(
                stagedNormal: gridStage.staged.stagedNormal, stagedAlt: gridStage.staged.stagedAlt,
                newCols: gridStage.snap.clampedCols, newRows: gridStage.snap.clampedRows, remappedYDisp: remapped
            )
            gridChanged = true
        }
        let paletteChanged = update.palette.map { terminal.applyThemePalette($0) } ?? false
        var cursorChanged = false
        if let nextCursor = update.cursorStyle, terminal.options.cursorStyle != nextCursor {
            terminal.setCursorStyle(nextCursor); cursorChanged = true
        }
        var scrollbackChanged = false
        if let nextScrollback = update.scrollbackLines, terminal.normalBuffer.scrollback != nextScrollback {
            terminal.changeScrollback(nextScrollback); scrollbackChanged = true
        }
        var queryPolicyChanged = false
        if let nextPolicy = update.queryResponsePolicy, terminal.options.queryResponsePolicy != nextPolicy {
            terminal.queryResponsePolicy = nextPolicy; queryPolicyChanged = true
        }
        if metricsChanged || !stagedImages.isEmpty {
            let relaidOut = owner.images.commitStagedRelayouts(stagedImages, terminal: terminal) { [owner] in
                owner.retiredResources.append($0)
            }
            if relaidOut || (metricsChanged && hasVirtual) { owner.images.bumpPlacementRevision() }
        }
        return (
            anythingChanged: metricsChanged || gridChanged || paletteChanged || cursorChanged || scrollbackChanged || queryPolicyChanged,
            scrollbackChanged: scrollbackChanged
        )
    }

    /// Applies an ordered engine configuration update against the actual terminal state.
    /// All effective changes (metrics → grid → palette → cursor → scrollback → image layouts)
    /// become visible to concurrent `copyFrame` readers in one atomic frame transaction.
    @discardableResult
    public func applyConfiguration(
        _ update: TerminalGuardConfigurationUpdate
    ) -> TerminalGuardConfigurationCommitResult {
        applyConfiguration(update, relayoutSliceLimit: 16, onStageSlice: {})
    }

    @discardableResult
    func applyConfiguration(
        _ update: TerminalGuardConfigurationUpdate,
        relayoutSliceLimit: Int,
        onStageSlice: () -> Void
    ) -> TerminalGuardConfigurationCommitResult {
        var stageSnapshot: ResizeStageSnapshot?
        var imageEntries: [TerminalGuardImages.IndexedRelayoutEntry] = []
        var appliedCols = update.cols; var appliedRows = update.rows
        var metricsChanged = false; var relayoutMetrics: TerminalCellMetrics?
        var hasVirtual = false; var needsStagedCommit = false
        var anythingChanged = false; var scrollbackChanged = false
        var shouldNotify = false; var deferredCleanup: [Any] = []

        withParserLock { terminal in
            appliedCols = max(update.cols, terminal.MINIMUM_COLS)
            appliedRows = max(update.rows, terminal.MINIMUM_ROWS)
            if let nextMetrics = update.cellMetrics, owner.cellMetrics != nextMetrics { metricsChanged = true }
            let nextPolicy = update.queryResponsePolicy ?? terminal.options.queryResponsePolicy
            let nextEffective = nextPolicy.protocolCellMetrics(hostMetrics: update.cellMetrics ?? owner.cellMetrics)
            if nextEffective != terminal.protocolCellMetrics(hostMetrics: owner.cellMetrics) { relayoutMetrics = nextEffective }
            hasVirtual = !owner.images.virtualNormalByImageID.isEmpty || !owner.images.virtualAltByImageID.isEmpty

            if let snap = captureResizeStageLocked(cols: appliedCols, rows: appliedRows, terminal: terminal) {
                stageSnapshot = snap; needsStagedCommit = true; return
            }
            if relayoutMetrics != nil {
                imageEntries = owner.images.collectIndexedRelayoutEntries(terminal: terminal)
                if !imageEntries.isEmpty { owner.readingContent = true; needsStagedCommit = true; return }
            }

            let outcome = commitOrderedConfigLocked(
                update,
                terminal: terminal,
                metricsChanged: metricsChanged,
                gridStage: nil,
                stagedImages: [],
                hasVirtual: hasVirtual,
                retiredBuffers: &deferredCleanup
            )
            anythingChanged = outcome.anythingChanged
            scrollbackChanged = outcome.scrollbackChanged
            if anythingChanged {
                let publication = finishParserTransactionLocked(terminal)
                shouldNotify = publication.shouldNotify
                deferredCleanup.append(contentsOf: publication.deferredCleanup)
            }
        }

        if !needsStagedCommit {
            withExtendedLifetime(deferredCleanup) {}
            if shouldNotify { notifyContentInvalidated() }
            return TerminalGuardConfigurationCommitResult(
                gridChanged: false, scrollbackChanged: scrollbackChanged,
                appliedCols: appliedCols, appliedRows: appliedRows, anythingChanged: anythingChanged
            )
        }

        // Off-lock staging phase: live engine remains untouched so concurrent `copyFrame`
        // observes the consistent pre-configuration frame across all resize / image slices.
        let stagedResize = stageSnapshot.map(Self.stageOffLockResize)
        if let stagedResize, relayoutMetrics != nil {
            imageEntries = TerminalGuardImages.collectIndexedRelayoutEntries(
                normalBuffer: stagedResize.stagedNormal,
                altBuffer: stagedResize.stagedAlt
            )
        }
        let stagedImages: [TerminalGuardImages.StagedRelayoutEntry]
        if let effectiveMetrics = relayoutMetrics, !imageEntries.isEmpty {
            stagedImages = TerminalGuardImages.stageRelayoutSlices(
                entries: imageEntries,
                terminalCols: appliedCols,
                terminalRows: appliedRows,
                metrics: effectiveMetrics,
                sliceLimit: relayoutSliceLimit,
                onSliceCompleted: onStageSlice
            )
        } else {
            stagedImages = []
        }

        var retiredBuffers: [Any] = []
        withStagedResizeCommitLock(onLock: {}, onUnlock: {}) { terminal in
            defer { owner.readingContent = false }
            let gridStage: (snap: ResizeStageSnapshot, staged: StagedResizeBuffers)? =
                if let snap = stageSnapshot, let stagedResize { (snap, stagedResize) } else { nil }
            let outcome = commitOrderedConfigLocked(
                update,
                terminal: terminal,
                metricsChanged: metricsChanged,
                gridStage: gridStage,
                stagedImages: stagedImages,
                hasVirtual: hasVirtual,
                retiredBuffers: &retiredBuffers
            )
            anythingChanged = outcome.anythingChanged
            scrollbackChanged = outcome.scrollbackChanged
            if anythingChanged {
                let publication = finishParserTransactionLocked(terminal)
                shouldNotify = publication.shouldNotify
                deferredCleanup = publication.deferredCleanup
            }
        }
        withExtendedLifetime(retiredBuffers) {}
        withExtendedLifetime(deferredCleanup) {}
        withExtendedLifetime(stagedResize) {}
        if shouldNotify { notifyContentInvalidated() }
        return TerminalGuardConfigurationCommitResult(
            gridChanged: stageSnapshot != nil,
            scrollbackChanged: scrollbackChanged,
            appliedCols: appliedCols,
            appliedRows: appliedRows,
            anythingChanged: anythingChanged
        )
    }

    /// Resizes the terminal by staging buffer reflow OFF-LOCK on the parser thread and committing
    /// via an O(1) atomic swap under a short guard lock (< 0.1 ms), retiring old buffers off-lock.
    public func resize(cols: Int, rows: Int) {
        _ = resizeMeasured(cols: cols, rows: rows, onLock: {}, onUnlock: {})
    }

    func resize(cols: Int, rows: Int, onLock: () -> Void, onUnlock: () -> Void) {
        _ = resizeMeasured(cols: cols, rows: rows, onLock: onLock, onUnlock: onUnlock)
    }

    /// Performs off-lock staged resize and returns exact 3-phase timing breakdown (wait, hold, off-lock).
    @discardableResult
    func resizeMeasured(
        cols: Int,
        rows: Int,
        onLock: () -> Void = {},
        onUnlock: () -> Void = {}
    ) -> TerminalLockTimingMeasurement {
        let signpost = TerminalRenderSignposter.shared.beginInterval(.resizeReflow)
        defer { TerminalRenderSignposter.shared.endInterval(.resizeReflow, signpost) }

        let totalStart = DispatchTime.now().uptimeNanoseconds
        var totalWaitNs: UInt64 = 0
        var totalHoldNs: UInt64 = 0
        var maxSingleHoldNs: UInt64 = 0
        var lockAcquisitions = 0

        var stageSnapshot: ResizeStageSnapshot?
        let w1Start = DispatchTime.now().uptimeNanoseconds
        var l1Start = w1Start
        var l1End = w1Start
        withParserLock(
            onLock: { l1Start = DispatchTime.now().uptimeNanoseconds; onLock() },
            onUnlock: { l1End = DispatchTime.now().uptimeNanoseconds; onUnlock() }
        ) { terminal in
            stageSnapshot = captureResizeStageLocked(cols: cols, rows: rows, terminal: terminal)
        }
        let wait1 = l1Start >= w1Start ? l1Start - w1Start : 0
        let hold1 = l1End >= l1Start ? l1End - l1Start : 0
        totalWaitNs &+= wait1; totalHoldNs &+= hold1
        maxSingleHoldNs = max(maxSingleHoldNs, hold1); lockAcquisitions += 1

        guard let snap = stageSnapshot else {
            let totalElapsed = max(0, DispatchTime.now().uptimeNanoseconds &- totalStart)
            let offLock = totalElapsed >= (totalWaitNs + totalHoldNs) ? totalElapsed - (totalWaitNs + totalHoldNs) : 0
            return TerminalLockTimingMeasurement(
                totalWaitNs: totalWaitNs, totalHoldNs: totalHoldNs, maxSingleHoldNs: maxSingleHoldNs,
                offLockNs: offLock, lockAcquisitions: lockAcquisitions
            )
        }

        let staged = Self.stageOffLockResize(snap)
        var shouldNotify = false
        var retiredBuffers: [Any] = []
        var deferredCleanup: [Any] = []
        let w2Start = DispatchTime.now().uptimeNanoseconds
        var l2Start = w2Start
        var l2End = w2Start
        withStagedResizeCommitLock(
            onLock: { l2Start = DispatchTime.now().uptimeNanoseconds; onLock() },
            onUnlock: { l2End = DispatchTime.now().uptimeNanoseconds; onUnlock() }
        ) { terminal in
            defer { owner.readingContent = false }
            let remapped = Self.remappedYDisp(liveYDisp: terminal.normalBuffer.yDisp, snap: snap, staged: staged)
            retiredBuffers = terminal.commitOffLockResize(
                stagedNormal: staged.stagedNormal, stagedAlt: staged.stagedAlt,
                newCols: snap.clampedCols, newRows: snap.clampedRows, remappedYDisp: remapped
            )
            let publication = finishParserTransactionLocked(terminal)
            shouldNotify = publication.shouldNotify
            deferredCleanup = publication.deferredCleanup
        }
        let wait2 = l2Start >= w2Start ? l2Start - w2Start : 0
        let hold2 = l2End >= l2Start ? l2End - l2Start : 0
        totalWaitNs &+= wait2; totalHoldNs &+= hold2
        maxSingleHoldNs = max(maxSingleHoldNs, hold2); lockAcquisitions += 1

        withExtendedLifetime(retiredBuffers) {}
        withExtendedLifetime(deferredCleanup) {}
        withExtendedLifetime(staged) {}
        if shouldNotify { notifyContentInvalidated() }

        let totalElapsed = max(0, DispatchTime.now().uptimeNanoseconds &- totalStart)
        let offLock = totalElapsed >= (totalWaitNs + totalHoldNs) ? totalElapsed - (totalWaitNs + totalHoldNs) : 0
        return TerminalLockTimingMeasurement(
            totalWaitNs: totalWaitNs, totalHoldNs: totalHoldNs, maxSingleHoldNs: maxSingleHoldNs,
            offLockNs: offLock, lockAcquisitions: lockAcquisitions
        )
    }

    private static func buildOldRowToNewRowMap(
        oldAnchors: [(id: UInt64, offset: Int)],
        stagedLines: CircularBufferLineList
    ) -> [Int] {
        let oldCount = oldAnchors.count
        let newCount = stagedLines.count
        guard oldCount > 0, newCount > 0 else { return [] }
        var map = Array(repeating: 0, count: oldCount)
        var j = 0
        for i in 0..<oldCount {
            let target = oldAnchors[i]
            guard target.id != 0 else {
                map[i] = min(i, newCount - 1)
                continue
            }
            while j + 1 < newCount {
                guard let nextLine = stagedLines.existingLine(at: j + 1) else { break }
                if nextLine.logicalLineID < target.id
                    || (nextLine.logicalLineID == target.id && nextLine.logicalCellOffset <= target.offset) {
                    j += 1
                } else {
                    break
                }
            }
            map[i] = j
        }
        return map
    }
}

/// Deterministic logical-line + cell-offset lookup across reflows (O(log N) binary search + active-screen check).
enum TerminalAnchoredSelectionReflowMapper {
    enum EndpointLookup {
        case mapped(row: Int, col: Int)
        case rejectedTrimmed
        case rejectedBufferChanged
    }

    static func mapLogicalAnchorLocked(
        logicalLineID: UInt64?,
        logicalCellOffset: Int?,
        isExclusiveEnd: Bool,
        terminal: Terminal
    ) -> EndpointLookup {
        guard let targetID = logicalLineID, targetID != 0,
              let targetOffset = logicalCellOffset, targetOffset >= 0 else {
            return .rejectedBufferChanged
        }
        let lines = terminal.buffer.lines
        let count = lines.count
        guard count > 0 else {
            return .rejectedTrimmed
        }

        var foundIdx: Int?
        // 1. O(log N) binary search over monotonic scrollback history.
        var lo = 0
        var hi = count
        while lo < hi {
            let mid = lo + (hi - lo) / 2
            let midID = lines.existingLine(at: mid)?.logicalLineID ?? 0
            if midID < targetID {
                lo = mid + 1
            } else {
                hi = mid
            }
        }
        if lo < count, lines.existingLine(at: lo)?.logicalLineID == targetID {
            foundIdx = lo
        } else {
            // 2. Bounded scan of active viewport rows in case a scroll-region splice broke monotonicity.
            let activeStart = max(0, terminal.buffer.yBase - 4)
            for idx in activeStart..<count {
                if lines.existingLine(at: idx)?.logicalLineID == targetID {
                    foundIdx = idx
                    break
                }
            }
        }

        guard var pStart = foundIdx else {
            if let oldestID = lines.existingLine(at: 0)?.logicalLineID, oldestID > targetID {
                return .rejectedTrimmed
            }
            return .rejectedBufferChanged
        }

        // Walk back to first row of the logical paragraph (bounded to avoid pathological scan).
        var backSteps = 0
        while pStart > 0 && backSteps < 512,
              lines.existingLine(at: pStart - 1)?.logicalLineID == targetID {
            pStart -= 1
            backSteps += 1
        }

        // Walk forward through rows belonging to `targetID` to map `targetOffset` to exact `(row, col)`.
        var r = pStart
        var forwardSteps = 0
        while r < count && forwardSteps < 512,
              let line = lines.existingLine(at: r),
              line.logicalLineID == targetID {
            let rowStart = line.logicalCellOffset
            let nextLine: BufferLine? = (r + 1 < count) ? lines.existingLine(at: r + 1) : nil
            let hasNextInParagraph = nextLine?.logicalLineID == targetID
            let nextRowStart = hasNextInParagraph ? (nextLine?.logicalCellOffset ?? Int.max) : Int.max

            if isExclusiveEnd {
                if targetOffset <= nextRowStart {
                    let col = max(0, min(terminal.cols, targetOffset - rowStart))
                    return .mapped(row: r, col: col)
                }
            } else {
                if targetOffset < nextRowStart {
                    let col = max(0, min(terminal.cols, targetOffset - rowStart))
                    return .mapped(row: r, col: col)
                }
            }
            r += 1
            forwardSteps += 1
        }

        return .rejectedBufferChanged
    }
}
