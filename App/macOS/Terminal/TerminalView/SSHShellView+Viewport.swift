import AppKit
import Foundation
import ObjectiveC
import SwiftTerm

private nonisolated(unsafe) var scrollIndicatorFadeControllerKey: UInt8 = 0

/// Deadline-coalesced scroller fade timer that avoids allocating a `Task` + `UUID` + `Task.sleep`
/// on every 120Hz `scrollWheel` event.
@MainActor
private final class ScrollIndicatorFadeController {
    private static let fadeDelayNs: UInt64 = 850_000_000
    private static let visibleAlpha: CGFloat = 0.65

    private weak var owner: SSHShellView?
    private nonisolated(unsafe) var pendingWorkItem: DispatchWorkItem?
    private var fadeDeadlineNs: UInt64 = 0
    private var isPinnedVisible = false
    private var isShown = false

    init(owner: SSHShellView) {
        self.owner = owner
    }

    deinit {
        pendingWorkItem?.cancel()
    }

    func show() {
        isPinnedVisible = true
        guard let owner else { return }
        if !isShown {
            isShown = true
            for case let indicator as NSScroller in owner.subviews {
                indicator.alphaValue = Self.visibleAlpha
            }
            return
        }
        for case let indicator as NSScroller in owner.subviews where abs(indicator.alphaValue - Self.visibleAlpha) > 0.001 {
            indicator.alphaValue = Self.visibleAlpha
        }
    }

    func scheduleFade() {
        isPinnedVisible = false
        let now = DispatchTime.now().uptimeNanoseconds
        fadeDeadlineNs = now &+ Self.fadeDelayNs
        if pendingWorkItem == nil {
            armWorkItem(forDeadlineNs: fadeDeadlineNs)
        }
    }

    private func armWorkItem(forDeadlineNs deadlineNs: UInt64) {
        let item = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                self?.handleTimerFired()
            }
        }
        pendingWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: DispatchTime(uptimeNanoseconds: deadlineNs), execute: item)
    }

    private func handleTimerFired() {
        pendingWorkItem = nil
        guard !isPinnedVisible, let owner else { return }
        let now = DispatchTime.now().uptimeNanoseconds
        if fadeDeadlineNs > now {
            armWorkItem(forDeadlineNs: fadeDeadlineNs)
            return
        }
        isShown = false
        NSAnimationContext.runAnimationGroup { context in
            context.duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.18
            for case let indicator as NSScroller in owner.subviews {
                indicator.animator().alphaValue = 0
            }
        }
    }
}

extension SSHShellView {
    // MARK: - Viewport, Find & Scroller Core

    private var scrollIndicatorFadeController: ScrollIndicatorFadeController {
        if let existing = objc_getAssociatedObject(self, &scrollIndicatorFadeControllerKey) as? ScrollIndicatorFadeController {
            return existing
        }
        let created = ScrollIndicatorFadeController(owner: self)
        objc_setAssociatedObject(self, &scrollIndicatorFadeControllerKey, created, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        return created
    }

    func returnToLatest() {
        scrollAccumulator.reset()
        pendingSyncNewOutput = false
        scrollToBottom()
        notifyViewport()
    }

    func findInOutput() {
        window?.makeFirstResponder(self)
        let item = NSMenuItem()
        item.tag = Int(NSTextFinder.Action.showFindInterface.rawValue)
        performTextFinderAction(item)
    }

    func findMatch(next: Bool) {
        let item = NSMenuItem()
        item.tag = Int((next ? NSTextFinder.Action.nextMatch : NSTextFinder.Action.previousMatch).rawValue)
        performTextFinderAction(item)
    }

    func configureScrollIndicator() {
        scrollerStyle = .overlay
        for case let indicator as NSScroller in subviews {
            indicator.knobStyle = .light
            indicator.alphaValue = 0
            indicator.setAccessibilityLabel("终端输出历史")
        }
    }

    func showScrollIndicator() {
        scrollIndicatorFadeController.show()
    }

    func fadeScrollIndicator() {
        scrollIndicatorFadeController.scheduleFade()
    }

    func notifyViewport(newOutput: Bool = false) {
        pendingNewOutput = pendingNewOutput || newOutput
        guard !viewportPending else { return }
        viewportPending = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.viewportPending = false
            let pending = self.pendingNewOutput; self.pendingNewOutput = false
            let currentDist = self.scrollbackDistance
            self.lastNotifiedScrollback = currentDist
            self.viewportChanged?(currentDist, currentDist > 0 && pending)
        }
    }
}
