import Foundation
import SSHMonShared

/// Adapts curve segmentation to the actual sample cadence of a history feed.
///
/// Local 1 Hz monitoring keeps the classic 60 s window / 6 s gap. Sparser feeds (15 s cloud
/// polling, iPhone relay, demo data) would otherwise be shredded into isolated dots by the
/// 6 s gap rule, so the window and allowed gap scale with the median sample interval.
enum WatchCurveSampling {
    struct Parameters: Equatable {
        let window: TimeInterval
        let maxGap: TimeInterval
    }

    static let local = Parameters(window: 60, maxGap: 6)
    /// Number of nominal sample intervals shown across the curve for sparse feeds.
    static let sparseSampleSpan: Double = 12
    /// A gap larger than this many nominal intervals means data was genuinely missing.
    static let gapTolerance: Double = 3
    static let maximumWindow: TimeInterval = 6 * 3_600

    static func parameters(for series: [[SnapshotPoint]]) -> Parameters {
        let cadence = series.compactMap { medianInterval($0) }.min()
        guard let cadence, cadence > local.maxGap / 2 else { return local }
        let window = min(maximumWindow, max(local.window, cadence * sparseSampleSpan))
        return Parameters(window: window, maxGap: max(local.maxGap, cadence * gapTolerance))
    }

    static func segments(_ points: [SnapshotPoint], endingAt end: Date, parameters: Parameters) -> [[SnapshotPoint]] {
        WidgetSnapshotContract.segments(points, endingAt: end, window: parameters.window, maxGap: parameters.maxGap)
    }

    /// Median positive spacing between consecutive samples, or nil when fewer than two samples.
    static func medianInterval(_ points: [SnapshotPoint]) -> TimeInterval? {
        let recent = points.suffix(HostSnapshot.maximumCurvePoints)
        guard recent.count >= 2 else { return nil }
        var deltas: [TimeInterval] = []
        deltas.reserveCapacity(recent.count - 1)
        var previous: Date?
        for point in recent {
            if let previous {
                let delta = point.sampledAt.timeIntervalSince(previous)
                if delta > 0, delta.isFinite { deltas.append(delta) }
            }
            previous = point.sampledAt
        }
        guard !deltas.isEmpty else { return nil }
        deltas.sort()
        return deltas[deltas.count / 2]
    }
}
