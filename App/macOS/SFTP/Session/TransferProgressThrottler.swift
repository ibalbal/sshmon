import Foundation

/// Throttles high-frequency chunk progress callbacks (~80 ms cadence) and computes
/// an exponentially smoothed transfer rate so gigabit SFTP streams do not flood `@MainActor`.
final class TransferProgressThrottler: @unchecked Sendable {
    struct Sample: Sendable {
        let bytes: UInt64
        let total: UInt64?
        let speed: Double
    }

    private let lock = NSLock()
    private let minInterval: TimeInterval
    private var startedAt: TimeInterval
    private var lastEmitAt: TimeInterval = 0
    private var lastEmitBytes: UInt64 = 0
    private var smoothedSpeed: Double = 0

    init(minInterval: TimeInterval = 0.08) {
        self.minInterval = minInterval
        self.startedAt = ProcessInfo.processInfo.systemUptime
    }

    func record(transferred: UInt64, total: UInt64?) -> Sample? {
        let now = ProcessInfo.processInfo.systemUptime
        return lock.withLock {
            let isComplete = total.map { $0 > 0 && transferred >= $0 } ?? false
            let dt = now - lastEmitAt
            guard lastEmitAt == 0 || dt >= minInterval || isComplete else {
                return nil
            }
            let instantSpeed: Double
            if lastEmitAt > 0, dt > 0.005, transferred >= lastEmitBytes {
                instantSpeed = Double(transferred - lastEmitBytes) / dt
            } else {
                let totalElapsed = max(0.02, now - startedAt)
                instantSpeed = Double(transferred) / totalElapsed
            }
            if smoothedSpeed <= 0 {
                smoothedSpeed = instantSpeed
            } else {
                smoothedSpeed = smoothedSpeed * 0.65 + instantSpeed * 0.35
            }
            lastEmitAt = now
            lastEmitBytes = transferred
            return Sample(bytes: transferred, total: total, speed: smoothedSpeed)
        }
    }
}
