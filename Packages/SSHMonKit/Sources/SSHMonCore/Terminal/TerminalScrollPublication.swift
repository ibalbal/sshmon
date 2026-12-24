import Foundation
import SwiftTerm

/// Timing only. The trailing edge samples SwiftTerm again, never a queued viewport.
@MainActor
final class TerminalScrollPublication {
    private let scheduler: any TerminalSessionScheduling
    private var nextUpdate: ContinuousClock.Instant?
    private var pending: (any TerminalSessionTimerToken)?

    init(scheduler: any TerminalSessionScheduling) {
        self.scheduler = scheduler
    }

    func project(
        _ live: TerminalScrollState, over published: TerminalScrollState,
        refresh: @escaping @MainActor @Sendable () -> Void
    ) -> TerminalScrollState {
        let count = live.unseenLinesBelow
        guard count != published.unseenLinesBelow else { return live }
        if count > published.unseenLinesBelow, let nextUpdate, scheduler.now < nextUpdate {
            if pending == nil {
                pending = scheduler.scheduleOneShot(on: .main, after: nextUpdate - scheduler.now) { [weak self] in
                    MainActor.assumeIsolated {
                        self?.pending = nil
                        refresh()
                    }
                }
            }
            return live.replacingUnseenLines(published.unseenLinesBelow)
        }
        pending?.cancel()
        pending = nil
        nextUpdate = count > 0 ? scheduler.now + .milliseconds(250) : nil
        return live
    }
}

extension TerminalSessionCore {
    func scrollForPublication(_ live: TerminalScrollState) -> TerminalScrollState {
        scrollPublication.project(live, over: state.scroll) { [weak self] in
            guard let self, self.scope.isLive else { return }
            self.syncScrollMirrorFromGuard()
        }
    }

    // Buttons and tab labels observe only their own projection. Neither owns a copy.
    func publishState(from old: TerminalSessionState, to next: TerminalSessionState, install: () -> Void) {
        func updateHistory() {
            if old.isHistoryOnly != next.isHistoryOnly {
                withMutation(keyPath: \.isHistoryOnly) { withMutation(keyPath: \.state, install) }
            } else {
                withMutation(keyPath: \.state, install)
            }
        }
        if old.scroll.historyOutputCount != next.scroll.historyOutputCount {
            withMutation(keyPath: \.historyOutputCount, updateHistory)
        } else {
            updateHistory()
        }
    }
}
