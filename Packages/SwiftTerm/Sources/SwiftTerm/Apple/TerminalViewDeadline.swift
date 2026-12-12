import Foundation

/// Only the legacy views feed on the main queue. A newer DEC 2026 interval
/// must never be closed by a delayed wakeup for a previous interval.
enum TerminalViewDeadline {
    static func arm(_ source: Terminal) {
        guard let window = source.synchronizedWindow else { return }
        let remaining = ContinuousClock.now.duration(to: window.deadline).components
        let delay = Double(remaining.seconds) + Double(remaining.attoseconds) / 1e18
        let wake = DispatchWorkItem { [weak source, weak window] in
            guard window != nil, let source else { return }
            source.expireSynchronizedOutput()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0, delay), execute: wake)
    }
}
