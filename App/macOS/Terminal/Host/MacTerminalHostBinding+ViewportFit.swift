import Foundation
import SSHMonCore
import SwiftTerm

extension MacTerminalHostBinding {
    /// Core-owned authoritative viewport fit facts (nil for demo or unattached/uncreated cores).
    var currentViewportFitFacts: ViewportFitFacts? {
        guard !isDemo, let state = core()?.state else { return nil }
        return state.viewportFitFacts
    }

    /// Stateless synchronous evaluation of live viewport fit (no network-ACK pending state,
    /// no duplicated mutable fit cache). Reads `@Observable` Core state, local viewport capacity,
    /// interactive resize state, local layout timestamp, and the bounded settle tick.
    var viewportFit: ViewportFit {
        _ = fitEvaluationTick
        return ViewportFit.resolve(
            facts: currentViewportFitFacts,
            localCapacity: localViewportSize,
            interactionActive: isInteractiveResizeActive,
            lastLocalLayoutChangeAt: lastLocalLayoutChangeAt,
            now: viewportClock.now,
            settleWindow: viewportSettleWindow
        )
    }

    /// Replaces the clock/settle window (for deterministic zero-sleep tests) and reconciles state.
    func setViewportFitClock(
        _ clock: any ViewportFitClock,
        settleWindow: Duration? = nil
    ) {
        viewportClock = clock
        if let settleWindow {
            viewportSettleWindow = settleWindow
        }
        syncViewportFitState()
    }

    func setInteractiveResizeActive(_ active: Bool) {
        guard isInteractiveResizeActive != active else { return }
        isInteractiveResizeActive = active
        syncViewportFitState()
    }

    /// Reconciles the single bounded settle timer and pushes the derived GPU scale policy
    /// (`.naturalScale` when `.converging`/`.matched`/`.inactive`, `.autoFit` when `.constrained`)
    /// to the bound surface host.
    func syncViewportFitState() {
        let facts = currentViewportFitFacts
        let now = viewportClock.now
        let fit = ViewportFit.resolve(
            facts: facts,
            localCapacity: localViewportSize,
            interactionActive: isInteractiveResizeActive,
            lastLocalLayoutChangeAt: lastLocalLayoutChangeAt,
            now: now,
            settleWindow: viewportSettleWindow
        )
        let targetPolicy: TerminalViewportScalePolicy = fit.allowsAutoFitScale ? .autoFit : .naturalScale
        shell?.surfaceHost?.updateViewportScalePolicy(targetPolicy)

        let remaining = ViewportFit.remainingSettleDuration(
            facts: facts,
            localCapacity: localViewportSize,
            interactionActive: isInteractiveResizeActive,
            lastLocalLayoutChangeAt: lastLocalLayoutChangeAt,
            now: now,
            settleWindow: viewportSettleWindow
        )
        guard let remaining, let changedAt = lastLocalLayoutChangeAt else {
            cancelViewportFitSettleTimer()
            return
        }
        let targetDeadline = changedAt.advanced(by: viewportSettleWindow)
        if viewportSettleTimer != nil, viewportSettleDeadline == targetDeadline {
            return
        }
        cancelViewportFitSettleTimer()
        viewportSettleDeadline = targetDeadline
        let generation = viewportSettleGeneration &+ 1
        viewportSettleGeneration = generation
        viewportSettleTimer = viewportClock.scheduleOneShot(after: remaining) { [weak self] in
            guard let self, self.viewportSettleGeneration == generation else { return }
            self.viewportSettleTimer = nil
            self.viewportSettleDeadline = nil
            self.fitEvaluationTick &+= 1
            self.syncViewportFitState()
        }
    }

    func cancelViewportFitSettleTimer() {
        viewportSettleGeneration &+= 1
        viewportSettleTimer?.cancel()
        viewportSettleTimer = nil
        viewportSettleDeadline = nil
    }
}
