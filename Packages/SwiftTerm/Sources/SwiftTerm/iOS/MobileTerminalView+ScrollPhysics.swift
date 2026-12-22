#if os(iOS) || os(visionOS)
import QuartzCore
import UIKit

// MARK: - 120Hz ProMotion Kinetic Scroll Physics (`UIScrollView.DecelerationRate.normal` Aligned)

extension MobileTerminalView {
    private final class DisplayLinkProxy {
        weak var owner: MobileTerminalView?
        init(owner: MobileTerminalView) { self.owner = owner }
        @objc func tick(_ link: CADisplayLink) {
            MainActor.assumeIsolated {
                owner?.handleScrollDisplayLinkTick(link)
            }
        }
    }

    /// Translates continuous touch drag or kinetic momentum delta in points
    /// (`dyPoints > 0` = finger moving down = pulling older scrollback into view).
    ///
    /// Computes strictly relative line deltas against `subRowPixelOffset` clamped by
    /// `interactionContext.scroll`, so full-buffer history trimming never drifts the viewport.
    /// Emits whole-line scroll requests and fractional `subrowOffsetPoints` atomically in one
    /// `@MainActor` turn (`MobileTerminalHostContracts.swift`).
    @discardableResult
    public func scrollByPixelDelta(_ dyPoints: CGFloat) -> Bool {
        let cellH = effectiveCellHeightPoints
        let scroll = interactionContext.scroll
        guard cellH > 0, !interactionContext.isAlternateScreen, scroll.bottomLine > 0 else {
            if subRowPixelOffset != 0 {
                subRowPixelOffset = 0
                eventReceiver?.hostView(self, didRequestScroll: nil, subrowOffsetPoints: 0)
            }
            return false
        }

        let prevSub = subRowPixelOffset
        let candidate = prevSub - dyPoints
        var deltaLines = Int(floor(candidate / cellH))
        var nextSub = candidate - CGFloat(deltaLines) * cellH

        let minDeltaLines = -scroll.topLine
        let maxDeltaLines = max(0, scroll.bottomLine - scroll.topLine)
        var hitBoundary = false

        if deltaLines < minDeltaLines {
            deltaLines = minDeltaLines
            nextSub = 0
            hitBoundary = true
        } else if deltaLines > maxDeltaLines || (deltaLines == maxDeltaLines && nextSub > 0) {
            deltaLines = maxDeltaLines
            nextSub = 0
            hitBoundary = true
        } else if deltaLines == minDeltaLines && nextSub < 0 {
            nextSub = 0
            hitBoundary = true
        }

        let clampedSub = min(max(0, nextSub), max(0, cellH - 0.001))
        let request: TerminalScrollRequest? = (deltaLines != 0) ? .lines(deltaLines) : nil
        let subChanged = abs(clampedSub - prevSub) > 0.05

        if request != nil || subChanged {
            subRowPixelOffset = clampedSub
            eventReceiver?.hostView(self, didRequestScroll: request, subrowOffsetPoints: Double(clampedSub))
            layoutSelectionHandles()
        }
        return !hitBoundary
    }

    func startKineticScroll(initialVelocityPointsPerSec velocityY: CGFloat) {
        guard !interactionContext.isAlternateScreen,
              interactionContext.scroll.bottomLine > 0,
              window != nil else {
            stopKineticScroll()
            return
        }
        scrollVelocityPointsPerSec = velocityY
        ensureScrollDisplayLinkRunning()
        syncInteractiveGestureActiveState()
    }

    func updateSelectionEdgeAutoScroll(velocityPointsPerSec: CGFloat, fingerPoint: CGPoint?) {
        selectionEdgeAutoScrollVelocity = velocityPointsPerSec
        lastEdgeAutoScrollPoint = fingerPoint
        if abs(velocityPointsPerSec) > 1.0 {
            ensureScrollDisplayLinkRunning()
            syncInteractiveGestureActiveState()
        } else if abs(scrollVelocityPointsPerSec) <= 8.0 {
            stopKineticScroll()
        }
    }

    public func stopKineticScroll() {
        let hadMotion = (scrollDisplayLink != nil)
            || abs(scrollVelocityPointsPerSec) > 0
            || abs(selectionEdgeAutoScrollVelocity) > 0
        scrollVelocityPointsPerSec = 0
        selectionEdgeAutoScrollVelocity = 0
        lastEdgeAutoScrollPoint = nil
        scrollDisplayLink?.invalidate()
        scrollDisplayLink = nil
        lastDisplayLinkTimestamp = 0
        if hadMotion {
            syncInteractiveGestureActiveState()
        }
    }

    private func ensureScrollDisplayLinkRunning() {
        guard scrollDisplayLink == nil, window != nil else { return }
        let link = CADisplayLink(
            target: DisplayLinkProxy(owner: self),
            selector: #selector(DisplayLinkProxy.tick(_:))
        )
        let maxHz = Float(max(60, window?.screen.maximumFramesPerSecond ?? 120))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: maxHz, preferred: maxHz)
        lastDisplayLinkTimestamp = 0
        link.add(to: .main, forMode: .common)
        scrollDisplayLink = link
    }

    private func handleScrollDisplayLinkTick(_ link: CADisplayLink) {
        guard window != nil, !interactionContext.isAlternateScreen else {
            stopKineticScroll()
            return
        }

        let now = link.targetTimestamp > link.timestamp ? link.targetTimestamp : link.timestamp
        let dt: CGFloat
        if lastDisplayLinkTimestamp > 0 {
            dt = CGFloat(min(0.05, max(0.002, now - lastDisplayLinkTimestamp)))
        } else {
            let nominal = link.duration > 0 ? link.duration : (1.0 / 120.0)
            dt = CGFloat(min(0.05, max(0.002, nominal)))
        }
        lastDisplayLinkTimestamp = now

        if abs(selectionEdgeAutoScrollVelocity) > 1.0 {
            _ = scrollByPixelDelta(selectionEdgeAutoScrollVelocity * dt)
            extendSelectionAtCurrentAutoScrollPosition()
            return
        }

        guard abs(scrollVelocityPointsPerSec) > 12.0 else {
            if subRowPixelOffset > 0 && subRowPixelOffset < 0.75 {
                subRowPixelOffset = 0
                eventReceiver?.hostView(self, didRequestScroll: nil, subrowOffsetPoints: 0)
                layoutSelectionHandles()
            }
            stopKineticScroll()
            return
        }

        // Exact frame-rate-independent integral of `UIScrollView.DecelerationRate.normal` (0.998/ms).
        let decelPerMs = Double(UIScrollView.DecelerationRate.normal.rawValue)
        let dtMs = Double(dt) * 1000.0
        let decayFactor = pow(decelPerMs, dtMs)
        let logDecel = log(decelPerMs)
        let dy = CGFloat(Double(scrollVelocityPointsPerSec) * (decayFactor - 1.0) / (1000.0 * logDecel))

        let canContinue = scrollByPixelDelta(dy)
        scrollVelocityPointsPerSec *= CGFloat(decayFactor)
        if !canContinue {
            stopKineticScroll()
        }
    }
}
#endif
