import SwiftUI

struct Sparkline: View {
    let points: [MetricPoint]
    let color: Color
    var ceiling: Double? = nil
    var lineWidth: CGFloat = 1.4
    var showBaseline: Bool = true

    var body: some View {
        Canvas { context, size in
            guard size.width > 0, size.height > 0 else { return }
            if showBaseline {
                let baselineY = size.height - (size.height <= 16 ? 1.0 : 1.5)
                var baseline = Path()
                baseline.move(to: CGPoint(x: 0, y: baselineY))
                baseline.addLine(to: CGPoint(x: size.width, y: baselineY))
                context.stroke(baseline, with: .color(MonitorColor.line), style: StrokeStyle(lineWidth: 0.75, dash: [3, 3]))
            }

            let validPoints = points.compactMap { point -> (date: Date, value: Double)? in
                guard let value = point.value, value.isFinite else { return nil }
                return (point.date, value)
            }
            guard let end = validPoints.last?.date else { return }

            // Round variable-rate scales to a stable power of two; CPU uses 100%.
            let observed = max(validPoints.map(\.value).max() ?? 1, 1)
            let maximum = max(ceiling ?? pow(2, ceil(log2(observed * 1.1))), .ulpOfOne)
            let topPad: CGFloat = size.height <= 16 ? 1.5 : 2.0
            let bottomY = size.height - (size.height <= 16 ? 1.2 : 2.0)
            let usableHeight = max(2, bottomY - topPad)

            var segments: [[CGPoint]] = []
            var currentSegment: [CGPoint] = []
            var previousDate: Date?

            for point in points {
                guard let value = point.value, value.isFinite else {
                    if !currentSegment.isEmpty { segments.append(currentSegment); currentSegment = [] }
                    previousDate = nil
                    continue
                }
                let age = end.timeIntervalSince(point.date)
                guard age <= 60 else { continue }
                let position = CGPoint(
                    x: size.width * max(0, 1 - age / 60),
                    y: bottomY - usableHeight * min(1, max(0, value / maximum))
                )
                if let previousDate, point.date.timeIntervalSince(previousDate) <= 6 {
                    currentSegment.append(position)
                } else {
                    if !currentSegment.isEmpty { segments.append(currentSegment) }
                    currentSegment = [position]
                }
                previousDate = point.date
            }
            if !currentSegment.isEmpty { segments.append(currentSegment) }

            let fillGradient = Gradient(colors: [color.opacity(0.22), color.opacity(0.0)])
            let dotRadius = max(1.3, lineWidth * 1.2)
            for segment in segments {
                if segment.count >= 2, let first = segment.first, let last = segment.last {
                    var area = Path()
                    area.move(to: CGPoint(x: first.x, y: bottomY))
                    for pt in segment { area.addLine(to: pt) }
                    area.addLine(to: CGPoint(x: last.x, y: bottomY))
                    area.closeSubpath()
                    context.fill(area, with: .linearGradient(fillGradient, startPoint: CGPoint(x: 0, y: topPad), endPoint: CGPoint(x: 0, y: bottomY)))

                    var line = Path()
                    line.move(to: first)
                    for pt in segment.dropFirst() { line.addLine(to: pt) }
                    context.stroke(line, with: .color(color), style: StrokeStyle(lineWidth: lineWidth, lineCap: .round, lineJoin: .round))
                } else if let single = segment.first {
                    let dotX = min(max(dotRadius, single.x), max(dotRadius, size.width - dotRadius))
                    let dotY = min(max(dotRadius, single.y), max(dotRadius, size.height - dotRadius))
                    let dot = Path(ellipseIn: CGRect(x: dotX - dotRadius, y: dotY - dotRadius, width: dotRadius * 2, height: dotRadius * 2))
                    context.fill(dot, with: .color(color))
                }
            }
        }.accessibilityHidden(true)
    }
}
