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
import QuartzCore
import AppKit

@available(macOS 14.0, *)
private final class TerminalVSyncDisplayLinkProxy: NSObject {
    private weak var scheduler: TerminalDisplayScheduler?
    private weak var boundView: NSView?
    private weak var boundWindow: NSWindow?
    private var displayLink: CADisplayLink?
    private(set) var targetDeadlineUptimeNs: UInt64 = 0

    init(scheduler: TerminalDisplayScheduler) {
        self.scheduler = scheduler
        super.init()
    }

    func arm(in view: TerminalView, deadlineUptimeNs: UInt64) {
        if boundView !== view || boundWindow !== view.window || displayLink == nil {
            invalidate()
            let link = view.displayLink(target: self, selector: #selector(handleDisplayLink(_:)))
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
            link.isPaused = true
            link.add(to: .main, forMode: .common)
            boundView = view
            boundWindow = view.window
            displayLink = link
        }
        targetDeadlineUptimeNs = deadlineUptimeNs
        if displayLink?.isPaused == true {
            displayLink?.isPaused = false
        }
    }

    func pause() {
        targetDeadlineUptimeNs = 0
        if displayLink?.isPaused == false {
            displayLink?.isPaused = true
        }
    }

    func invalidate() {
        targetDeadlineUptimeNs = 0
        displayLink?.isPaused = true
        displayLink?.remove(from: .main, forMode: .common)
        displayLink = nil
        boundView = nil
        boundWindow = nil
    }

    var isArmed: Bool {
        displayLink?.isPaused == false
    }

    @discardableResult
    func fireTick(nowUptimeNs: UInt64, vsyncTimestamp: CFTimeInterval?) -> Bool {
        guard let scheduler, let view = boundView as? TerminalView, scheduler.pendingDisplay else {
            pause()
            return false
        }
        // 1.5ms phase tolerance ensures a coalesced settle window aligns to the current 8.33ms 120Hz VSync tick.
        if targetDeadlineUptimeNs > 0 && nowUptimeNs + 1_500_000 < targetDeadlineUptimeNs {
            return false
        }
        pause()
        view.updateDisplayFromVSync(vsyncTimestamp: vsyncTimestamp)
        return true
    }

    @objc private func handleDisplayLink(_ link: CADisplayLink) {
        guard let view = boundView as? TerminalView,
              let window = view.window,
              window.occlusionState.contains(.visible) else {
            pause()
            return
        }
        _ = fireTick(nowUptimeNs: DispatchTime.now().uptimeNanoseconds, vsyncTimestamp: link.timestamp)
    }
}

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
    private var vsyncProxyStorage: AnyObject?

    /// Slightly below 1/120Hz (`8.333ms`) so 120Hz ProMotion VSync ticks never skip alternating frames on micro-jitter.
    private let minIntervalNs: UInt64 = 7_500_000
    private let quietSettleNs: UInt64 = 7_500_000
    private let maxCoalesceNs: UInt64 = 16_666_667
    private let interactiveEchoWindowNs: UInt64 = 750_000_000
    private let interactiveSettleNs: UInt64 = 2_000_000
    private let interactiveMaxCoalesceNs: UInt64 = 5_000_000

    var isVSyncProxyArmedForTesting: Bool {
        if #available(macOS 14.0, *), let proxy = vsyncProxyStorage as? TerminalVSyncDisplayLinkProxy {
            return proxy.isArmed
        }
        return false
    }

    private(set) var lastScheduledDeadlineNsForTesting: UInt64 = 0

    var vsyncTargetDeadlineNsForTesting: UInt64 {
        if #available(macOS 14.0, *), let proxy = vsyncProxyStorage as? TerminalVSyncDisplayLinkProxy {
            return proxy.targetDeadlineUptimeNs
        }
        return 0
    }

    @discardableResult
    func firePendingVSyncTickForTesting(
        nowUptimeNs: UInt64 = DispatchTime.now().uptimeNanoseconds,
        vsyncTimestamp: CFTimeInterval? = nil
    ) -> Bool {
        if #available(macOS 14.0, *), let proxy = vsyncProxyStorage as? TerminalVSyncDisplayLinkProxy {
            return proxy.fireTick(nowUptimeNs: nowUptimeNs, vsyncTimestamp: vsyncTimestamp)
        }
        return false
    }

    @available(macOS 14.0, *)
    func armVSyncProxyForTesting(in view: TerminalView, deadlineUptimeNs: UInt64) {
        displayWorkItem?.cancel()
        displayWorkItem = nil
        pendingDisplay = true
        lastScheduledDeadlineNsForTesting = deadlineUptimeNs
        let proxy: TerminalVSyncDisplayLinkProxy
        if let existing = vsyncProxyStorage as? TerminalVSyncDisplayLinkProxy {
            proxy = existing
        } else {
            let created = TerminalVSyncDisplayLinkProxy(scheduler: self)
            vsyncProxyStorage = created
            proxy = created
        }
        proxy.arm(in: view, deadlineUptimeNs: deadlineUptimeNs)
    }

    deinit {
        if #available(macOS 14.0, *), let proxy = vsyncProxyStorage as? TerminalVSyncDisplayLinkProxy {
            proxy.invalidate()
        }
        displayWorkItem?.cancel()
    }

    func tearDownDisplayLink() {
        if #available(macOS 14.0, *), let proxy = vsyncProxyStorage as? TerminalVSyncDisplayLinkProxy {
            proxy.invalidate()
        }
        vsyncProxyStorage = nil
    }

    private var hasScheduledDeferredTrigger: Bool {
        if displayWorkItem != nil {
            return true
        }
        if #available(macOS 14.0, *), let proxy = vsyncProxyStorage as? TerminalVSyncDisplayLinkProxy {
            return proxy.targetDeadlineUptimeNs > 0 || pendingDisplay
        }
        return false
    }

    func cancelPendingWork(clearEraseGuard: Bool = true) {
        if #available(macOS 14.0, *), let proxy = vsyncProxyStorage as? TerminalVSyncDisplayLinkProxy {
            proxy.pause()
        }
        displayWorkItem?.cancel()
        displayWorkItem = nil
        pendingDisplay = false
        coalesceWindowStartNs = 0
        lastScheduledDeadlineNsForTesting = 0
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
            && hasScheduledDeferredTrigger
            && subRowPixelOffset <= 0.01
    }

    func didBeginFlush() {
        if #available(macOS 14.0, *), let proxy = vsyncProxyStorage as? TerminalVSyncDisplayLinkProxy {
            proxy.pause()
        }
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
        let isSmallUpdate = updatedRowSpan <= 4
        let isIdleNonBurst = !pendingDisplay && elapsed >= maxCoalesceNs

        // Case B: Recent interactive user input (<= 750ms WAN RTT + AI CLI render window).
        if isRecentUserInput {
            if !pendingFrameHasErase {
                flushNowOrAtMinInterval(bypassMinInterval: isSmallUpdate)
                return
            }
            if isSmallUpdate && hasPopulatedUpdatedRow(in: view, updateRange: updateRange) {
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

        // Case C: Non-erase visible-cursor low-volume output (immediate single-row updates, plus
        // non-burst small chunks such as delayed WAN echoes or prompt redraws without 7.5ms settle).
        if !pendingFrameHasErase && !view.terminal.cursorHidden && (isSingleRowUpdate || (isSmallUpdate && !pendingDisplay && elapsed >= minIntervalNs)) {
            flushNowOrAtMinInterval()
            return
        }

        // Case C2: Low-volume non-burst update outside DEC 2026 (e.g. delayed WAN echo with cursor
        // hidden or populated single/small inline erase): use short 2ms settle so it lands on the
        // very next VSync instead of stalling behind the 7.5ms streaming settle gate.
        if isIdleNonBurst && isSmallUpdate && (!pendingFrameHasErase || hasPopulatedUpdatedRow(in: view, updateRange: updateRange)) {
            scheduleCoalescedWindow(
                now: now,
                settleNs: interactiveSettleNs,
                maxWindowNs: interactiveMaxCoalesceNs,
                bypassMinIntervalOnExpire: true,
                in: view
            )
            return
        }

        // Case D: Background streaming bursts / large multi-packet TUI redraws.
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
        displayWorkItem = nil
        pendingDisplay = true
        coalesceWindowStartNs = 0
        lastScheduledDeadlineNsForTesting = deadline?.uptimeNanoseconds ?? 0
        if Thread.isMainThread,
           #available(macOS 14.0, *),
           let window = view.window,
           window.occlusionState.contains(.visible) {
            let proxy: TerminalVSyncDisplayLinkProxy
            if let existing = vsyncProxyStorage as? TerminalVSyncDisplayLinkProxy {
                proxy = existing
            } else {
                let created = TerminalVSyncDisplayLinkProxy(scheduler: self)
                vsyncProxyStorage = created
                proxy = created
            }
            proxy.arm(in: view, deadlineUptimeNs: deadline?.uptimeNanoseconds ?? 0)
            return
        }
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
            displayWorkItem = nil
            lastScheduledDeadlineNsForTesting = targetNs
            if Thread.isMainThread,
               #available(macOS 14.0, *),
               let window = view.window,
               window.occlusionState.contains(.visible) {
                let proxy: TerminalVSyncDisplayLinkProxy
                if let existing = vsyncProxyStorage as? TerminalVSyncDisplayLinkProxy {
                    proxy = existing
                } else {
                    let created = TerminalVSyncDisplayLinkProxy(scheduler: self)
                    vsyncProxyStorage = created
                    proxy = created
                }
                proxy.arm(in: view, deadlineUptimeNs: targetNs)
                return
            }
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
