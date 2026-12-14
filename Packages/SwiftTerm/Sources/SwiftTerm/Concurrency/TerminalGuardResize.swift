import Foundation

extension TerminalStateGuard {
    /// Resizes the terminal by staging buffer reflow OFF-LOCK on the parser thread and committing
    /// via an O(1) atomic swap under a short guard lock (< 0.1 ms), retiring old buffers off-lock.
    ///
    /// Eliminates multi-millisecond lock holds and main-thread `scroll` starvation during 100k-line reflow.
    public func resize(cols: Int, rows: Int) {
        _ = resizeMeasured(cols: cols, rows: rows, onLock: {}, onUnlock: {})
    }

    /// Benchmark/diagnostic hook invoking `onLock` / `onUnlock` around each lock-held segment.
    func resize(
        cols: Int,
        rows: Int,
        onLock: () -> Void,
        onUnlock: () -> Void
    ) {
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

        struct ResizeStageSnapshot {
            let clampedCols: Int
            let clampedRows: Int
            let oldCols: Int
            let oldYBase: Int
            let initialYDisp: Int
            let tabStopWidth: Int
        }

        // Phase 1: short lock to validate dimensions, snapshot scalars, and claim parser read-barrier.
        var stageSnapshot: ResizeStageSnapshot?
        var capturedNormal: Buffer?
        var capturedAlt: Buffer?
        let w1Start = DispatchTime.now().uptimeNanoseconds
        var l1Start = w1Start
        var l1End = w1Start
        withParserLock(
            onLock: {
                l1Start = DispatchTime.now().uptimeNanoseconds
                onLock()
            },
            onUnlock: {
                l1End = DispatchTime.now().uptimeNanoseconds
                onUnlock()
            }
        ) { terminal in
            let clampedCols = max(cols, terminal.MINIMUM_COLS)
            let clampedRows = max(rows, terminal.MINIMUM_ROWS)
            guard clampedCols != terminal.cols || clampedRows != terminal.rows else {
                return
            }
            owner.readingContent = true
            capturedNormal = terminal.normalBuffer
            capturedAlt = terminal.altBuffer
            stageSnapshot = ResizeStageSnapshot(
                clampedCols: clampedCols,
                clampedRows: clampedRows,
                oldCols: terminal.cols,
                oldYBase: terminal.normalBuffer.yBase,
                initialYDisp: terminal.normalBuffer.yDisp,
                tabStopWidth: terminal.tabStopWidth
            )
        }
        let wait1 = l1Start >= w1Start ? l1Start - w1Start : 0
        let hold1 = l1End >= l1Start ? l1End - l1Start : 0
        totalWaitNs &+= wait1
        totalHoldNs &+= hold1
        maxSingleHoldNs = max(maxSingleHoldNs, hold1)
        lockAcquisitions += 1

        guard let snap = stageSnapshot, let oldNormal = capturedNormal, let oldAlt = capturedAlt else {
            let totalEnd = DispatchTime.now().uptimeNanoseconds
            let totalElapsed = totalEnd >= totalStart ? totalEnd - totalStart : 0
            let offLock = totalElapsed >= (totalWaitNs + totalHoldNs) ? totalElapsed - (totalWaitNs + totalHoldNs) : 0
            return TerminalLockTimingMeasurement(
                totalWaitNs: totalWaitNs,
                totalHoldNs: totalHoldNs,
                maxSingleHoldNs: maxSingleHoldNs,
                offLockNs: offLock,
                lockAcquisitions: lockAcquisitions
            )
        }

        // Phase 2: completely OFF-LOCK deep clone & reflow on the parser thread.
        // Live `oldNormal` / `oldAlt` remain completely immutable for concurrent
        // `copyFrame` and `scroll` operations while reflow runs.
        let oldCount = oldNormal.lines.count
        var oldAnchors: [(id: UInt64, offset: Int)] = []
        oldAnchors.reserveCapacity(oldCount)
        for idx in 0..<oldCount {
            if let line = oldNormal.lines.existingLine(at: idx) {
                oldAnchors.append((line.logicalLineID, line.logicalCellOffset))
            } else {
                oldAnchors.append((0, 0))
            }
        }

        let stagedNormal = Buffer(
            cloningForOffLockResize: oldNormal,
            targetCols: snap.clampedCols,
            initialYDisp: snap.initialYDisp
        )
        let dy = stagedNormal.savedY - stagedNormal.y
        stagedNormal.resize(newCols: snap.clampedCols, newRows: snap.clampedRows)
        stagedNormal.savedY = max(0, min(stagedNormal.y + dy, snap.clampedRows - 1))
        stagedNormal.setupTabStops(index: snap.oldCols, tabStopWidth: snap.tabStopWidth)

        let stagedAlt = Buffer(
            cloningForOffLockResize: oldAlt,
            targetCols: snap.clampedCols,
            initialYDisp: 0
        )
        stagedAlt.resize(newCols: snap.clampedCols, newRows: snap.clampedRows)
        stagedAlt.setupTabStops(index: snap.oldCols, tabStopWidth: snap.tabStopWidth)

        let oldRowToNewRow = Self.buildOldRowToNewRowMap(
            oldAnchors: oldAnchors,
            stagedLines: stagedNormal.lines
        )

        // Phase 3: short lock for O(1) atomic buffer swap & latest-yDisp remap.
        var shouldNotify = false
        var retiredBuffers: [Any] = []
        var deferredCleanup: [Any] = []
        let w2Start = DispatchTime.now().uptimeNanoseconds
        var l2Start = w2Start
        var l2End = w2Start
        withStagedResizeCommitLock(
            onLock: {
                l2Start = DispatchTime.now().uptimeNanoseconds
                onLock()
            },
            onUnlock: {
                l2End = DispatchTime.now().uptimeNanoseconds
                onUnlock()
            }
        ) { terminal in
            defer { owner.readingContent = false }
            let liveYDisp = terminal.normalBuffer.yDisp
            let wasAtBottom = liveYDisp >= snap.oldYBase
            let remappedYDisp: Int
            if wasAtBottom {
                remappedYDisp = stagedNormal.yBase
            } else if liveYDisp >= 0 && liveYDisp < oldRowToNewRow.count {
                remappedYDisp = min(max(0, oldRowToNewRow[liveYDisp]), stagedNormal.yBase)
            } else {
                remappedYDisp = stagedNormal.yBase
            }
            retiredBuffers = terminal.commitOffLockResize(
                stagedNormal: stagedNormal,
                stagedAlt: stagedAlt,
                newCols: snap.clampedCols,
                newRows: snap.clampedRows,
                remappedYDisp: remappedYDisp
            )
            let publication = finishParserTransactionLocked(terminal)
            shouldNotify = publication.shouldNotify
            deferredCleanup = publication.deferredCleanup
        }
        let wait2 = l2Start >= w2Start ? l2Start - w2Start : 0
        let hold2 = l2End >= l2Start ? l2End - l2Start : 0
        totalWaitNs &+= wait2
        totalHoldNs &+= hold2
        maxSingleHoldNs = max(maxSingleHoldNs, hold2)
        lockAcquisitions += 1

        // Phase 4: release previous 100k-line buffers and emit invalidations strictly OFF-LOCK.
        withExtendedLifetime(retiredBuffers) {}
        withExtendedLifetime(deferredCleanup) {}
        withExtendedLifetime(oldAnchors) {}
        withExtendedLifetime(oldRowToNewRow) {}
        if shouldNotify {
            notifyContentInvalidated()
        }

        let totalEnd = DispatchTime.now().uptimeNanoseconds
        let totalElapsed = totalEnd >= totalStart ? totalEnd - totalStart : 0
        let offLock = totalElapsed >= (totalWaitNs + totalHoldNs) ? totalElapsed - (totalWaitNs + totalHoldNs) : 0
        return TerminalLockTimingMeasurement(
            totalWaitNs: totalWaitNs,
            totalHoldNs: totalHoldNs,
            maxSingleHoldNs: maxSingleHoldNs,
            offLockNs: offLock,
            lockAcquisitions: lockAcquisitions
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
