#if os(iOS) || os(visionOS)
import UIKit
import QuartzCore

// MARK: - 120Hz ProMotion Kinetic Scroll Physics (`CADisplayLink`)

extension MobileTerminalView {
    private final class DisplayLinkProxy {
        weak var owner: MobileTerminalView?
        init(owner: MobileTerminalView) { self.owner = owner }
        @objc func tick(_ link: CADisplayLink) {
            owner?.handleDisplayLinkTick(link)
        }
    }

    public func scrollToBottom() {
        stopKineticScroll()
        isScrollbackLocked = false
        subRowPixelOffset = 0
        terminal.scrollToBottom()
        layoutSelectionHandles()
        notifyScrollState()
        setNeedsDisplay()
    }

    public func scrollLines(_ deltaLines: Int) {
        guard deltaLines != 0 else { return }
        let target = min(terminal.buffer.yBase, max(0, terminal.buffer.yDisp + deltaLines))
        if target != terminal.buffer.yDisp {
            terminal.buffer.yDisp = target
            if target >= terminal.buffer.yBase {
                subRowPixelOffset = 0
            }
            terminal.userScrolling = isScrollbackLocked || (target < terminal.buffer.yBase)
            layoutSelectionHandles()
            notifyScrollState()
            setNeedsDisplay()
        }
    }

    /// Translates continuous touch drag or momentum delta in points (`dy > 0` = finger moving down = scrolling up into history).
    public func scrollByPixelDelta(_ dyPoints: CGFloat) -> Bool {
        guard cellHeight > 0, terminal.buffer.yBase > 0 else {
            subRowPixelOffset = 0
            return false
        }
        let prevYDisp = terminal.buffer.yDisp
        let prevSub = subRowPixelOffset

        let maxTotalPx = CGFloat(terminal.buffer.yBase) * cellHeight
        let currentTotalPx = CGFloat(prevYDisp) * cellHeight + prevSub
        let nextTotalPx = min(maxTotalPx, max(0, currentTotalPx - dyPoints))

        let newYDisp = min(terminal.buffer.yBase, max(0, Int(floor(nextTotalPx / cellHeight))))
        let newSub = (newYDisp >= terminal.buffer.yBase) ? 0 : (nextTotalPx - CGFloat(newYDisp) * cellHeight)

        let changed = (newYDisp != prevYDisp) || (abs(newSub - prevSub) > 0.1)
        if changed {
            terminal.buffer.yDisp = newYDisp
            subRowPixelOffset = newSub
            terminal.userScrolling = isScrollbackLocked || (newYDisp < terminal.buffer.yBase) || (newSub > 0.5)
            layoutSelectionHandles()
            notifyScrollState()
            setNeedsDisplay()
        }
        let hitBoundary = (nextTotalPx <= 0 && dyPoints > 0) || (nextTotalPx >= maxTotalPx && dyPoints < 0)
        return !hitBoundary
    }

    func startKineticScroll(initialVelocityPointsPerSec velocityY: CGFloat) {
        scrollVelocityPointsPerSec = velocityY
        ensureDisplayLinkRunning()
    }

    func updateSelectionEdgeAutoScroll(velocityPointsPerSec: CGFloat) {
        selectionEdgeAutoScrollVelocity = velocityPointsPerSec
        if abs(velocityPointsPerSec) > 1.0 {
            ensureDisplayLinkRunning()
        } else if abs(scrollVelocityPointsPerSec) <= 8.0 {
            stopKineticScroll()
        }
    }

    public func stopKineticScroll() {
        scrollVelocityPointsPerSec = 0
        selectionEdgeAutoScrollVelocity = 0
        displayLink?.invalidate()
        displayLink = nil
        lastDisplayLinkTimestamp = 0
    }

    private func ensureDisplayLinkRunning() {
        guard displayLink == nil, window != nil else { return }
        let link = CADisplayLink(target: DisplayLinkProxy(owner: self), selector: #selector(DisplayLinkProxy.tick(_:)))
        if #available(iOS 15.0, *) {
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        }
        lastDisplayLinkTimestamp = 0
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    private func handleDisplayLinkTick(_ link: CADisplayLink) {
        let now = link.targetTimestamp > link.timestamp ? link.targetTimestamp : link.timestamp
        let dt: CGFloat
        if lastDisplayLinkTimestamp > 0 {
            dt = CGFloat(min(0.05, max(0.002, now - lastDisplayLinkTimestamp)))
        } else {
            dt = 1.0 / 120.0
        }
        lastDisplayLinkTimestamp = now

        if abs(selectionEdgeAutoScrollVelocity) > 1.0 {
            _ = scrollByPixelDelta(selectionEdgeAutoScrollVelocity * dt)
            extendSelectionAtCurrentHandlePosition()
            return
        }

        guard abs(scrollVelocityPointsPerSec) > 12.0 else {
            if subRowPixelOffset > 0 && subRowPixelOffset < 0.75 {
                subRowPixelOffset = 0
                setNeedsDisplay()
            }
            stopKineticScroll()
            return
        }

        let dy = scrollVelocityPointsPerSec * dt
        let canContinue = scrollByPixelDelta(dy)
        let decay = pow(0.998, dt * 1000.0)
        scrollVelocityPointsPerSec *= decay
        if !canContinue {
            stopKineticScroll()
        }
    }

    func notifyScrollState() {
        let dispBuf = terminal.displayBuffer
        let distance = max(0, dispBuf.yBase - dispBuf.yDisp)
        let locked = isScrollbackLocked || distance > 0
        guard locked != lastNotifiedScrollLocked || distance != lastNotifiedScrollDistance else { return }
        lastNotifiedScrollLocked = locked
        lastNotifiedScrollDistance = distance
        mobileDelegate?.mobileTerminalScrollStateChanged(
            source: self,
            isScrollLocked: locked,
            scrolledLinesFromBottom: distance
        )
    }
}
#endif
