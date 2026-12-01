//
//  TerminalDisplayScheduler.swift
//  SwiftTerm
//
//  Adaptive display coalescing, destructive-erase frame protection, and cursor-change
//  tracking for macOS `TerminalView` (shared by CoreGraphics and Metal rendering).
//

#if os(macOS)
import Foundation
import CoreGraphics

struct CursorRenderSnapshot: Equatable {
    let bufferRow: Int
    let col: Int
    let hidden: Bool
    let style: CursorStyle
    let focused: Bool
    let yDisp: Int
    let quantizedSubRowOffset: Int
}

final class TerminalDisplayScheduler {
    var pendingDisplay: Bool = false
    var displayWorkItem: DispatchWorkItem?
    var coalesceWindowStartNs: UInt64 = 0
    var pendingFrameHasErase: Bool = false
    var completedSyncFrameInFeed: Bool = false
    var lastDisplayNanoseconds: UInt64 = 0
    var lastCursorSnapshot: CursorRenderSnapshot?

    private let minIntervalNs: UInt64 = 8_000_000
    private let quietSettleNs: UInt64 = 8_000_000
    private let maxCoalesceNs: UInt64 = 20_000_000
    private let interactiveEchoWindowNs: UInt64 = 750_000_000
    private let interactiveSettleNs: UInt64 = 2_000_000
    private let interactiveMaxCoalesceNs: UInt64 = 5_000_000

    deinit {
        displayWorkItem?.cancel()
    }

    func cancelPendingWork(clearEraseGuard: Bool = true) {
        displayWorkItem?.cancel()
        displayWorkItem = nil
        pendingDisplay = false
        coalesceWindowStartNs = 0
        if clearEraseGuard {
            pendingFrameHasErase = false
            completedSyncFrameInFeed = false
        }
    }

    func onSynchronizedOutputChanged(active: Bool) {
        if active {
            cancelPendingWork(clearEraseGuard: false)
            completedSyncFrameInFeed = false
        } else {
            completedSyncFrameInFeed = true
        }
    }

    func shouldHoldCommittedViewport(terminal: Terminal, subRowPixelOffset: CGFloat) -> Bool {
        !terminal.isSynchronizedOutputActive
            && pendingFrameHasErase
            && displayWorkItem != nil
            && subRowPixelOffset <= 0.01
    }

    func didBeginFlush() {
        displayWorkItem?.cancel()
        displayWorkItem = nil
        coalesceWindowStartNs = 0
        pendingFrameHasErase = false
        completedSyncFrameInFeed = false
    }

    func makeCursorSnapshot(for view: TerminalView) -> CursorRenderSnapshot {
        let buffer = view.terminal.displayBuffer
        let clampedX = max(0, min(buffer.x, max(0, buffer.cols - 1)))
        let subRow = view.terminal.isDisplayBufferAlternate ? 0 : view.subRowPixelOffset
        return CursorRenderSnapshot(
            bufferRow: buffer.yBase + buffer.y,
            col: clampedX,
            hidden: view.terminal.displayCursorHidden,
            style: view.terminal.options.cursorStyle,
            focused: view.caretViewTracksFocus ? view.hasFocus : true,
            yDisp: buffer.yDisp,
            quantizedSubRowOffset: Int((subRow * 100).rounded())
        )
    }

    /// Schedules or flushes display updates using adaptive interactive vs streaming coalescing.
    func scheduleDisplay(in view: TerminalView) {
        if view.isFeeding {
            return
        }
        if view.terminal.consumePendingDestructiveErase() {
            pendingFrameHasErase = true
        }
        if view.terminal.isSynchronizedOutputActive {
            cancelPendingWork(clearEraseGuard: false)
            return
        }

        let now = DispatchTime.now().uptimeNanoseconds
        let elapsed = now >= lastDisplayNanoseconds ? (now - lastDisplayNanoseconds) : minIntervalNs
        let lastInput = view.terminal.lastUserInputNanoseconds
        let isRecentUserInput = lastInput > 0 && now >= lastInput && (now - lastInput) <= interactiveEchoWindowNs

        func flushNowOrAtMinInterval(bypassMinInterval: Bool = false) {
            if bypassMinInterval || elapsed >= minIntervalNs {
                if Thread.isMainThread && !view.isFeeding {
                    didBeginFlush()
                    view.updateDisplay()
                } else {
                    scheduleDeferredFlush(at: nil, in: view)
                }
            } else {
                // Keep `pendingFrameHasErase` intact until the scheduled flush executes
                // so any intervening AppKit `draw(_:)` continues showing `committedViewport`.
                let remaining = minIntervalNs - elapsed
                scheduleDeferredFlush(at: DispatchTime(uptimeNanoseconds: now + remaining), in: view)
            }
        }

        // Case A: Completed DEC 2026 synchronized frame is atomic by definition.
        if completedSyncFrameInFeed {
            flushNowOrAtMinInterval(bypassMinInterval: isRecentUserInput || elapsed >= 4_000_000)
            return
        }

        let updateRange = view.terminal.getUpdateRange()
        let updatedRowSpan: Int
        if let (rStart, rEnd) = updateRange {
            updatedRowSpan = max(0, rEnd - rStart)
        } else {
            updatedRowSpan = 0
        }
        let isSingleRowUpdate = updatedRowSpan <= 1

        // Case B: Recent interactive user input (<= 750ms WAN RTT + AI CLI render window).
        if isRecentUserInput {
            let isInteractiveSmallUpdate = updatedRowSpan <= 4
            if !pendingFrameHasErase {
                flushNowOrAtMinInterval(bypassMinInterval: isInteractiveSmallUpdate)
                return
            }
            if isInteractiveSmallUpdate && hasPopulatedUpdatedRow(in: view, updateRange: updateRange) {
                flushNowOrAtMinInterval(bypassMinInterval: true)
                return
            }
            scheduleCoalescedWindow(
                now: now,
                settleNs: interactiveSettleNs,
                maxWindowNs: interactiveMaxCoalesceNs,
                bypassMinIntervalOnExpire: true,
                in: view
            )
            return
        }

        // Case C: Normal visible-cursor single-row output.
        if !pendingFrameHasErase && !view.terminal.cursorHidden && isSingleRowUpdate {
            flushNowOrAtMinInterval()
            return
        }

        // Case D: Background streaming / multi-packet TUI redraws.
        scheduleCoalescedWindow(
            now: now,
            settleNs: quietSettleNs,
            maxWindowNs: maxCoalesceNs,
            bypassMinIntervalOnExpire: false,
            in: view
        )
    }

    private func scheduleDeferredFlush(at deadline: DispatchTime?, in view: TerminalView) {
        displayWorkItem?.cancel()
        pendingDisplay = true
        coalesceWindowStartNs = 0
        let item = DispatchWorkItem { [weak view] in
            view?.updateDisplay()
        }
        displayWorkItem = item
        if let deadline {
            DispatchQueue.main.asyncAfter(deadline: deadline, execute: item)
        } else {
            DispatchQueue.main.async(execute: item)
        }
    }

    private func scheduleCoalescedWindow(
        now: UInt64,
        settleNs: UInt64,
        maxWindowNs: UInt64,
        bypassMinIntervalOnExpire: Bool,
        in view: TerminalView
    ) {
        if !pendingDisplay || coalesceWindowStartNs == 0 {
            coalesceWindowStartNs = now
        }
        let targetNs = min(now + settleNs, coalesceWindowStartNs + maxWindowNs)
        if targetNs <= now {
            let elapsed = now >= lastDisplayNanoseconds ? (now - lastDisplayNanoseconds) : minIntervalNs
            if bypassMinIntervalOnExpire || elapsed >= minIntervalNs {
                if Thread.isMainThread && !view.isFeeding {
                    didBeginFlush()
                    view.updateDisplay()
                } else {
                    scheduleDeferredFlush(at: nil, in: view)
                }
            } else {
                let remaining = minIntervalNs - elapsed
                scheduleDeferredFlush(at: DispatchTime(uptimeNanoseconds: now + remaining), in: view)
            }
        } else {
            pendingDisplay = true
            displayWorkItem?.cancel()
            let item = DispatchWorkItem { [weak view] in
                view?.updateDisplay()
            }
            displayWorkItem = item
            DispatchQueue.main.asyncAfter(deadline: DispatchTime(uptimeNanoseconds: targetNs), execute: item)
        }
    }

    private func hasPopulatedUpdatedRow(in view: TerminalView, updateRange: (startY: Int, endY: Int)?) -> Bool {
        let displayBuffer = view.terminal.displayBuffer
        let cursorRow = displayBuffer.yBase + displayBuffer.y
        if cursorRow >= 0 && cursorRow < displayBuffer.lines.count &&
            displayBuffer.lines[cursorRow].getTrimmedLength() > 0 {
            return true
        }
        if let (rStart, rEnd) = updateRange {
            let lo = max(0, min(rStart, rEnd))
            let hi = min(displayBuffer.rows - 1, max(rStart, rEnd))
            if lo <= hi {
                for relRow in lo...hi {
                    let absRow = displayBuffer.yBase + relRow
                    if absRow >= 0 && absRow < displayBuffer.lines.count &&
                        displayBuffer.lines[absRow].getTrimmedLength() > 0 {
                        return true
                    }
                }
            }
        }
        return false
    }
}
#endif
