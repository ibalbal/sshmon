import Foundation
import Observation

/// Single shared ~3.85 Hz (`260ms`) animation clock driving all actively `.working` pixel sprites.
///
/// Energy invariant: the underlying `Timer` is allocated lazily when `workingCount` transitions
/// from `0 -> 1` and is synchronously invalidated and set to `nil` (`0% CPU`) the instant
/// `workingCount` returns to `0`.
@MainActor
@Observable
final class PixelSpriteClock {
    /// ~3.85 Hz cadence (`260ms` per frame = 1.04 s full 4-frame bouncy work loop).
    static let tickInterval: TimeInterval = 0.26

    static let shared = PixelSpriteClock()

    /// Monotonically advancing frame tick observed ONLY by active `.working` subviews.
    private(set) var tick: Int = 0

    /// Active subscriber count (manual count registrations + unique tokens).
    @ObservationIgnored
    private var manualWorkingCount: Int = 0

    @ObservationIgnored
    private var activeTokens: Set<UUID> = []

    @ObservationIgnored
    private var timer: Timer?

    private let interval: TimeInterval

    init(interval: TimeInterval = PixelSpriteClock.tickInterval) {
        self.interval = max(0.05, interval)
    }

    /// Total number of currently registered active `.working` sprites.
    var workingCount: Int {
        manualWorkingCount + activeTokens.count
    }

    /// Whether the underlying `Timer` is currently scheduled (`false` == `0% CPU`).
    var isTimerRunning: Bool {
        timer != nil
    }

    // MARK: - Count-based Registration

    /// Registers one actively working sprite and starts the shared animation timer if needed.
    func registerWorking() {
        manualWorkingCount += 1
        syncTimerState()
    }

    /// Unregisters one actively working sprite and invalidates the timer at `workingCount == 0`.
    func unregisterWorking() {
        if manualWorkingCount > 0 {
            manualWorkingCount -= 1
        }
        syncTimerState()
    }

    // MARK: - Idempotent Token-based Registration

    /// Acquires a unique registration token so duplicate SwiftUI lifecycle callbacks
    /// cannot double-increment or underflow `workingCount`.
    @discardableResult
    func acquireWorkingToken() -> UUID {
        let token = UUID()
        activeTokens.insert(token)
        syncTimerState()
        return token
    }

    /// Releases a previously acquired token and immediately tears down the timer when idle.
    func releaseWorkingToken(_ token: UUID?) {
        guard let token, activeTokens.remove(token) != nil else { return }
        syncTimerState()
    }

    // MARK: - Timer Management

    private func syncTimerState() {
        if workingCount > 0 {
            startTimerIfNeeded()
        } else {
            stopTimer()
        }
    }

    private func startTimerIfNeeded() {
        guard timer == nil else { return }
        let scheduled = Timer(timeInterval: interval, repeats: true) { [weak self] timer in
            let shouldContinue = MainActor.assumeIsolated {
                guard let self, self.workingCount > 0 else {
                    return false
                }
                self.tick &+= 1
                return true
            }
            if !shouldContinue {
                timer.invalidate()
            }
        }
        scheduled.tolerance = interval * 0.12
        RunLoop.main.add(scheduled, forMode: .common)
        timer = scheduled
    }

    private func stopTimer() {
        guard let existing = timer else { return }
        existing.invalidate()
        timer = nil
    }
}
