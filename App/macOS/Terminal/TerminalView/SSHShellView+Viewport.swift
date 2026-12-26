import AppKit
import Foundation
import SSHMonCore
import SwiftTerm

/// View-owned deadline-coalesced scroller fade controller (plain stored property on `SSHShellView`,
/// zero associated-object storage). Respects `accessibilityDisplayShouldReduceMotion` and motion spec `fade.quick` (0.15s).
@MainActor
final class ScrollIndicatorFadeController {
    private static let fadeDelayNs: UInt64 = 850_000_000
    private static let visibleAlpha: CGFloat = 0.65
    private static let fadeQuickDuration: TimeInterval = 0.15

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
            context.duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : Self.fadeQuickDuration
            for case let indicator as NSScroller in owner.subviews {
                indicator.animator().alphaValue = 0
            }
        }
    }
}

extension SSHShellView {
    // MARK: - Viewport Smooth Scroll, Momentum Invalidation & Core Search Binding

    func cancelMomentumScrolling() {
        momentumSuppressedUntilNextTrackpadBegin = true
        activeScrollGestureDestination = nil
    }

    /// Applies local 2D viewport panning against the surface's live requested pan offset
    /// (`panOffset` in `[0, maxPanOffset]`), settles gesture interaction lifecycle unconditionally on
    /// gesture end, and returns any unconsumed vertical scroll delta for scrollback continuation.
    @discardableResult
    func applyLocalViewportPan(
        deltaPointsX: Double,
        deltaPointsY: Double,
        isTrackpadGesture: Bool,
        ended: Bool
    ) -> (panned: Bool, residualDeltaY: Double) {
        let safeX = deltaPointsX.isFinite ? deltaPointsX : 0.0
        let safeY = deltaPointsY.isFinite ? deltaPointsY : 0.0
        // Positive scroll-wheel delta pans up/left (decreasing panOffset); negative pans down/right.
        let consumedPan = surfaceHost?.adjustViewportPanOffset(deltaX: -safeX, deltaY: -safeY) ?? .zero
        let moved = abs(consumedPan.x) > 1e-4 || abs(consumedPan.y) > 1e-4
        let residualDeltaY = safeY + consumedPan.y
        if ended {
            surfaceHost?.updateInteraction(.interactiveGesture(false))
        } else if isTrackpadGesture && moved {
            surfaceHost?.updateInteraction(.interactiveGesture(true))
        }
        if moved {
            notifyViewport()
        }
        return (moved, residualDeltaY)
    }

    /// 1:1 trackpad smooth scrolling maintaining zero-reshape `subrowOffset` in points and crossing
    /// whole rows via `driver.scroll(.lines(...))` with strict top/bottom clamping (Motion spec §5).
    func applySmoothScroll(
        pixelDeltaY: Double,
        began: Bool,
        ended: Bool,
        isMomentum: Bool = false
    ) {
        guard !isAlternateScreen, let driver, pixelDeltaY.isFinite else { return }
        let rowH = max(1.0, Double(rowHeight))
        if !isMomentum && began {
            momentumSuppressedUntilNextTrackpadBegin = false
        }
        if isMomentum && momentumSuppressedUntilNextTrackpadBegin {
            return
        }

        // Positive `scrollingDeltaY` on macOS scrolls upward into older history (decreases `topLine`).
        // In `TerminalLayoutSnapshot`, `rowTop = insets.top + row * cellH - subrowOffset`:
        // decreasing `subrowOffset` shifts rows downward to reveal older lines above.
        var combined = subrowOffset - pixelDeltaY
        var wholeRowsDelta = 0
        while combined <= -rowH {
            combined += rowH
            wholeRowsDelta -= 1
        }
        while combined >= rowH {
            combined -= rowH
            wholeRowsDelta += 1
        }

        if wholeRowsDelta != 0 {
            driver.scroll(.lines(wholeRowsDelta))
        }

        let scroll = driver.state.scroll
        let atTop = scroll.topLine <= 0
        let atBottom = scroll.topLine >= scroll.bottomLine
        if (atTop && combined < 0) || (atBottom && combined > 0) {
            combined = 0
        }
        if abs(combined) < 1e-4 {
            combined = 0
        }

        subrowOffset = combined
        surfaceHost?.updateSubrowOffset(subrowOffset)
        surfaceHost?.updateInteraction(.interactiveGesture(!ended))
        showScrollIndicator()
        fadeScrollIndicator()
        (superview as? TerminalContainer)?.refreshSemanticCommandGutter()
        notifyViewport()
    }

    private func alignViewportToRows() {
        cancelMomentumScrolling()
        scrollAccumulator.reset()
        subrowOffset = 0
        surfaceHost?.updateSubrowOffset(0)
        surfaceHost?.updateInteraction(.interactiveGesture(false))
    }

    func didFollowInput() {
        alignViewportToRows()
        (superview as? TerminalContainer)?.refreshSemanticCommandGutter()
        notifyViewport()
    }

    func returnToLatest() {
        alignViewportToRows()
        let maxPanY = currentViewportTransform.maxPanOffset.y
        if maxPanY > 1e-4 {
            _ = surfaceHost?.adjustViewportPanOffset(deltaX: 0, deltaY: maxPanY)
        }
        driver?.scroll(.toBottom)
        (superview as? TerminalContainer)?.refreshSemanticCommandGutter()
        notifyViewport()
    }

    func scrollToHistoryTop() {
        guard !isAlternateScreen else { return }
        alignViewportToRows()
        driver?.scroll(.toLine(0))
        showScrollIndicator()
        fadeScrollIndicator()
        (superview as? TerminalContainer)?.refreshSemanticCommandGutter()
        notifyViewport()
    }

    func scrollByPages(_ pages: Int) {
        guard !isAlternateScreen, pages != 0 else { return }
        alignViewportToRows()
        driver?.scroll(.pages(pages))
        showScrollIndicator()
        fadeScrollIndicator()
        (superview as? TerminalContainer)?.refreshSemanticCommandGutter()
        notifyViewport()
    }

    // MARK: - Search Navigation (`driver.search` / `driver.moveSearch` + `MacFindBarView`)

    func findInOutput() {
        surfaceHost?.setFindBarVisible(true)
    }

    func dismissFindBar() {
        surfaceHost?.setFindBarVisible(false)
    }

    func findMatch(next: Bool) {
        let direction: TerminalSearchDirection = next ? .next : .previous
        Task { @MainActor [weak self] in
            _ = await self?.navigateSearch(direction)
        }
    }

    @discardableResult
    func performSearch(_ query: TerminalSearchQuery?) async -> TerminalSearchSummary? {
        guard let driver else { return nil }
        alignViewportToRows()
        currentSearchQuery = query
        let summary = await driver.search(query)
        applySearchSummaryIfFresh(summary)
        return summary
    }

    @discardableResult
    func navigateSearch(
        _ direction: TerminalSearchDirection,
        explicitGeneration: UInt64? = nil
    ) async -> TerminalSearchSummary? {
        guard let driver else { return nil }
        guard let generation = explicitGeneration ?? currentSearchSummary?.generation else {
            return nil
        }
        alignViewportToRows()
        let summary = await driver.moveSearch(direction, generation: generation)
        applySearchSummaryIfFresh(summary)
        return summary
    }

    private func applySearchSummaryIfFresh(_ summary: TerminalSearchSummary) {
        guard summary.status != .superseded, summary.generation >= searchGenerationCeiling else {
            return
        }
        searchGenerationCeiling = summary.generation
        currentSearchSummary = summary
        if summary.status == .cleared {
            currentSearchQuery = nil
        }
        surfaceHost?.updateSearchSummary(summary)
        notifyViewport()
    }

    // MARK: - Scroll Indicator & Viewport Change Coalescing

    func showScrollIndicator() {
        scrollIndicatorController.show()
    }

    func fadeScrollIndicator() {
        scrollIndicatorController.scheduleFade()
    }

    func notifyViewport() {
        guard !viewportPending else { return }
        viewportPending = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.viewportPending = false
            self.viewportChanged?()
        }
    }
}
