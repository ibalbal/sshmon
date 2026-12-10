import Dispatch

/// SFTP's request RTT adapts the byte window using the LEDBAT controller in RFC 6817 §2.4.
struct AirTTYSFTPDelayController {
    static let targetNanoseconds: UInt64 = 50_000_000
    static let maximumWindowBytes = 2 * 1_024 * 1_024
    private static let minute: UInt64 = 60_000_000_000

    private enum WindowAdjustment {
        case slowStart, ledbat
    }

    private struct Sample {
        let receivedAt: UInt64
        let duration: UInt64
    }

    private struct MinuteBucket {
        let minute: UInt64
        private var minima: [Sample] = []
        private var head = 0

        init(minute: UInt64) { self.minute = minute }

        var minimum: UInt64? { head < minima.count ? minima[head].duration : nil }

        mutating func append(_ sample: Sample) {
            while minima.count > head, let last = minima.last, last.duration >= sample.duration {
                minima.removeLast()
            }
            minima.append(sample)
        }

        mutating func expire(before cutoff: UInt64) {
            while head < minima.count && minima[head].receivedAt < cutoff {
                head += 1
            }
            if head > 64 && head >= minima.count / 2 {
                minima.removeFirst(head)
                head = 0
            }
        }
    }

    let now: @Sendable () -> UInt64
    private var buckets: [MinuteBucket] = []
    private var adjustment = WindowAdjustment.slowStart
    private var window: Double = 0
    private(set) var baseDelayNanoseconds: UInt64?
    private(set) var queueDelayNanoseconds: UInt64?

    init(now: @escaping @Sendable () -> UInt64 = { DispatchTime.now().uptimeNanoseconds }) {
        self.now = now
    }

    func windowBytes(blockSize: Int) -> Int {
        Int(boundedWindow(window, blockSize: blockSize))
    }

    mutating func recordResponse(sentAt: UInt64, acknowledgedBytes: Int, blockSize: Int) {
        let receivedAt = now()
        let duration = receivedAt - sentAt
        let cutoff = receivedAt - min(receivedAt, 2 * Self.minute)
        let minute = receivedAt / Self.minute
        buckets.removeAll { $0.minute < cutoff / Self.minute }
        if !buckets.isEmpty { buckets[0].expire(before: cutoff) }

        if buckets.last?.minute != minute { buckets.append(MinuteBucket(minute: minute)) }
        buckets[buckets.count - 1].append(Sample(receivedAt: receivedAt, duration: duration))
        let base = buckets.compactMap(\.minimum).min() ?? duration
        let queue = duration - base
        baseDelayNanoseconds = base
        queueDelayNanoseconds = queue

        let currentWindow = boundedWindow(window, blockSize: blockSize)
        if adjustment == .slowStart, queue < Self.targetNanoseconds / 2 {
            window = boundedWindow(currentWindow + Double(blockSize), blockSize: blockSize)
            return
        }

        adjustment = .ledbat
        let target = Double(Self.targetNanoseconds)
        let offTarget = (target - Double(queue)) / target
        let delta = offTarget * Double(acknowledgedBytes) * Double(blockSize) / currentWindow
        window = boundedWindow(currentWindow + delta, blockSize: blockSize)
    }

    private func boundedWindow(_ bytes: Double, blockSize: Int) -> Double {
        min(Double(Self.maximumWindowBytes), max(Double(blockSize), bytes))
    }
}
