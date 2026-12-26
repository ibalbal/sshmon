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

        // Convert view-space drag points into grid-space subrow offset so touch tracks 1:1 under viewport scaling.
        let viewScale = CGFloat(max(1e-4, viewportTransform.scale))
        let gridDyPoints = dyPoints / viewScale

        let prevSub = subRowPixelOffset
        let candidate = prevSub - gridDyPoints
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
        guard !UIAccessibility.isReduceMotionEnabled,
              !interactionContext.isAlternateScreen,
              interactionContext.scroll.bottomLine > 0,
              window != nil else {
            stopKineticScroll()
            return
        }
        viewportPanVelocityPointsPerSec = .zero
        scrollVelocityPointsPerSec = velocityY
        ensureScrollDisplayLinkRunning()
        syncInteractiveGestureActiveState()
    }

    func startKineticViewportPan(initialVelocityPointsPerSec velocity: CGPoint) {
        guard !UIAccessibility.isReduceMotionEnabled,
              viewportTransform.canPan,
              window != nil else {
            stopKineticScroll()
            return
        }
        scrollVelocityPointsPerSec = 0
        viewportPanVelocityPointsPerSec = velocity
        ensureScrollDisplayLinkRunning()
        syncInteractiveGestureActiveState()
    }

    func updateSelectionEdgeAutoScroll(
        velocityPointsPerSec: CGFloat,
        horizontalPanVelocityPointsPerSec: CGFloat = 0,
        fingerPoint: CGPoint?
    ) {
        selectionEdgeAutoScrollVelocity = velocityPointsPerSec
        selectionEdgeAutoPanVelocityX = horizontalPanVelocityPointsPerSec
        lastEdgeAutoScrollPoint = fingerPoint
        if abs(velocityPointsPerSec) > 1.0 || abs(horizontalPanVelocityPointsPerSec) > 1.0 {
            ensureScrollDisplayLinkRunning()
            syncInteractiveGestureActiveState()
        } else if abs(scrollVelocityPointsPerSec) <= 8.0
            && hypot(viewportPanVelocityPointsPerSec.x, viewportPanVelocityPointsPerSec.y) <= 8.0 {
            stopKineticScroll()
        }
    }

    public func stopKineticScroll() {
        let hadMotion = (scrollDisplayLink != nil)
            || abs(scrollVelocityPointsPerSec) > 0
            || hypot(viewportPanVelocityPointsPerSec.x, viewportPanVelocityPointsPerSec.y) > 0
            || abs(selectionEdgeAutoScrollVelocity) > 0
            || abs(selectionEdgeAutoPanVelocityX) > 0
        scrollVelocityPointsPerSec = 0
        viewportPanVelocityPointsPerSec = .zero
        selectionEdgeAutoScrollVelocity = 0
        selectionEdgeAutoPanVelocityX = 0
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
        guard window != nil else {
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

        if abs(selectionEdgeAutoScrollVelocity) > 1.0 || abs(selectionEdgeAutoPanVelocityX) > 1.0 {
            if abs(selectionEdgeAutoPanVelocityX) > 1.0 {
                _ = adjustViewportPanOffset(deltaX: Double(selectionEdgeAutoPanVelocityX * dt), deltaY: 0)
            }
            if abs(selectionEdgeAutoScrollVelocity) > 1.0 {
                let dy = selectionEdgeAutoScrollVelocity * dt
                let consumedY = adjustViewportPanOffset(deltaX: 0, deltaY: Double(-dy)).y
                let residualDy = dy + CGFloat(consumedY)
                if !interactionContext.isAlternateScreen && abs(residualDy) > 0.05 {
                    _ = scrollByPixelDelta(residualDy)
                }
            }
            extendSelectionAtCurrentAutoScrollPosition()
            return
        }

        let panSpeed = hypot(viewportPanVelocityPointsPerSec.x, viewportPanVelocityPointsPerSec.y)
        if panSpeed > 12.0 {
            let decelPerMs = Double(UIScrollView.DecelerationRate.normal.rawValue)
            let dtMs = Double(dt) * 1000.0
            let decayFactor = pow(decelPerMs, dtMs)
            let integralFactor = (decayFactor - 1.0) / (1000.0 * log(decelPerMs))
            let fingerDx = Double(viewportPanVelocityPointsPerSec.x) * integralFactor
            let fingerDy = Double(viewportPanVelocityPointsPerSec.y) * integralFactor
            let consumed = adjustViewportPanOffset(deltaX: -fingerDx, deltaY: -fingerDy)
            viewportPanVelocityPointsPerSec = CGPoint(
                x: abs(consumed.x) > 1e-4 ? viewportPanVelocityPointsPerSec.x * CGFloat(decayFactor) : 0,
                y: abs(consumed.y) > 1e-4 ? viewportPanVelocityPointsPerSec.y * CGFloat(decayFactor) : 0
            )
            if hypot(viewportPanVelocityPointsPerSec.x, viewportPanVelocityPointsPerSec.y) <= 12.0 {
                stopKineticScroll()
            }
            return
        }

        guard !interactionContext.isAlternateScreen, abs(scrollVelocityPointsPerSec) > 12.0 else {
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
