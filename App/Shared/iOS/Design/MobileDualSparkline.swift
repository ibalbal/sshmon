import SwiftUI
import SSHMonShared

/// Dual-series 0–100% smooth spline chart (CPU solid + gradient area, Memory dashed secondary) for Detail & Widgets.
public struct MobileDualSparkline: View {
    @Environment(\.colorScheme) private var colorScheme
    public let cpuPoints: [SnapshotPoint]
    public let memoryPoints: [SnapshotPoint]
    public var windowSeconds: TimeInterval = 60
    public var stale: Bool = false
    public var cpuTint: Color? = nil

    public init(
        cpuPoints: [SnapshotPoint],
        memoryPoints: [SnapshotPoint] = [],
        windowSeconds: TimeInterval = 60,
        stale: Bool = false,
        cpuTint: Color? = nil
    ) {
        self.cpuPoints = cpuPoints
        self.memoryPoints = memoryPoints
        self.windowSeconds = windowSeconds
        self.stale = stale
        self.cpuTint = cpuTint
    }

    public var body: some View {
        Canvas { context, size in
            let gridInk = colorScheme == .dark ? Color.white.opacity(0.07) : Color.black.opacity(0.065)
            for frac in [0.0, 0.5, 1.0] {
                let y = 4 + max(0, size.height - 8) * CGFloat(frac)
                var grid = Path()
                grid.move(to: CGPoint(x: 0, y: y))
                grid.addLine(to: CGPoint(x: size.width, y: y))
                context.stroke(grid, with: .color(gridInk), style: StrokeStyle(lineWidth: 0.6, dash: [3, 3]))
            }

            let allDates = (cpuPoints + memoryPoints).map(\.sampledAt)
            guard let end = allDates.max() else { return }
            let sampling = Self.samplingParameters(baseWindow: windowSeconds, series: [cpuPoints, memoryPoints])
            let start = end.addingTimeInterval(-sampling.window)

            let memColor = stale ? MobilePalette.secondary.opacity(0.55) : MobilePalette.cyan.opacity(0.85)
            let primaryCPUColor = stale ? MobilePalette.secondary : (cpuTint ?? MobilePalette.pulse)

            drawSeries(
                context: context,
                size: size,
                points: memoryPoints,
                start: start,
                end: end,
                window: sampling.window,
                maxGap: sampling.maxGap,
                color: memColor,
                fillAlpha: 0.0,
                lineWidth: 1.4,
                dashed: true,
                showEndDot: false
            )
            drawSeries(
                context: context,
                size: size,
                points: cpuPoints,
                start: start,
                end: end,
                window: sampling.window,
                maxGap: sampling.maxGap,
                color: primaryCPUColor,
                fillAlpha: colorScheme == .dark ? 0.26 : 0.16,
                lineWidth: 2.1,
                dashed: false,
                showEndDot: true
            )
        }
        .accessibilityHidden(true)
    }

    /// Scales the visible window and gap tolerance to 15s–45s cloud/demo cadences while preserving
    /// 60s / 6s behavior for 1 Hz local telemetry.
    private static func samplingParameters(
        baseWindow: TimeInterval,
        series: [[SnapshotPoint]]
    ) -> (window: TimeInterval, maxGap: TimeInterval) {
        let cadence = series.compactMap(medianInterval).min()
        guard let cadence, cadence > 3 else {
            return (max(1, baseWindow), 6)
        }
        let window = min(6 * 3_600, max(baseWindow, cadence * 12))
        return (window, max(6, cadence * 3))
    }

    private static func medianInterval(_ points: [SnapshotPoint]) -> TimeInterval? {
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

    private func drawSeries(
        context: GraphicsContext,
        size: CGSize,
        points: [SnapshotPoint],
        start: Date,
        end: Date,
        window: TimeInterval,
        maxGap: TimeInterval,
        color: Color,
        fillAlpha: Double,
        lineWidth: CGFloat,
        dashed: Bool,
        showEndDot: Bool
    ) {
        let segments = WidgetSnapshotContract.segments(points, endingAt: end, window: window, maxGap: maxGap)
        guard !segments.isEmpty else { return }
        let span = max(1, end.timeIntervalSince(start))
        let usableW = max(2, size.width - 4)
        var overallLast: CGPoint?

        for segment in segments {
            var coords: [CGPoint] = []
            for pt in segment {
                guard let val = pt.value, val.isFinite else { continue }
                let x = 1 + CGFloat(pt.sampledAt.timeIntervalSince(start) / span) * usableW
                let y = 4 + max(0, size.height - 8) * CGFloat(1.0 - min(100, max(0, val)) / 100.0)
                coords.append(CGPoint(x: x, y: y))
            }
            guard let built = MobileSpline.build(coords: coords, canvasHeight: size.height) else { continue }
            overallLast = built.last
            if coords.count == 1 {
                context.fill(built.line, with: .color(color))
                continue
            }

            if fillAlpha > 0 {
                context.fill(
                    built.area,
                    with: .linearGradient(
                        Gradient(colors: [color.opacity(fillAlpha), color.opacity(0.0)]),
                        startPoint: CGPoint(x: 0, y: 0),
                        endPoint: CGPoint(x: 0, y: size.height)
                    )
                )
            }

            let stroke = dashed
                ? StrokeStyle(lineWidth: lineWidth, lineCap: .round, lineJoin: .round, dash: [4, 3])
                : StrokeStyle(lineWidth: lineWidth, lineCap: .round, lineJoin: .round)
            context.stroke(built.line, with: .color(color), style: stroke)
        }

        if showEndDot, let last = overallLast {
            let dot = CGRect(x: last.x - 2.8, y: last.y - 2.8, width: 5.6, height: 5.6)
            context.fill(Path(ellipseIn: dot), with: .color(color))
        }
    }
}
