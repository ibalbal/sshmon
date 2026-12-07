import SwiftUI

struct StoredHistoryChart: View {
    let points: [HistoryChartPoint]
    let metric: HistoryMetric
    let period: HistoryPeriod
    private func value(_ point: HistoryChartPoint) -> Double? { metric == .cpu ? point.cpu : point.memory }

    var body: some View {
        let end = Date(), start = end.addingTimeInterval(-period.duration)
        HStack(spacing: 5) {
            VStack { Text("100%"); Spacer(); Text("50%"); Spacer(); Text("0%") }
                .font(.system(size: 10)).monospacedDigit().lineLimit(1)
                .foregroundStyle(MonitorColor.secondary).frame(width: 32, alignment: .trailing)
            Canvas { context, size in
                for fraction in [0.0, 0.5, 1.0] {
                    var grid = Path(); grid.move(to: CGPoint(x: 0, y: size.height * fraction)); grid.addLine(to: CGPoint(x: size.width, y: size.height * fraction))
                    context.stroke(grid, with: .color(MonitorColor.line), style: StrokeStyle(lineWidth: 0.5, dash: [2, 3]))
                }
                var path = Path(), previous: HistoryChartPoint?
                for point in points where point.date >= start && point.date <= end {
                    guard let number = value(point), number.isFinite else { previous = nil; continue }
                    let position = CGPoint(x: size.width * point.date.timeIntervalSince(start) / period.duration,
                                           y: size.height * (1 - min(100, max(0, number)) / 100))
                    // Separate sessions and missing buckets are actual gaps, never zeroes.
                    if let previous, previous.sessionID == point.sessionID,
                       point.date.timeIntervalSince(previous.date) <= (period == .hour ? 6 : 90) {
                        path.addLine(to: position)
                    } else { path.move(to: position) }
                    previous = point
                }
                context.stroke(path, with: .color(metric == .cpu ? MonitorColor.mint : MonitorColor.blue), style: StrokeStyle(lineWidth: 1.3, lineCap: .round))
            }
            .overlay {
                if points.allSatisfy({ value($0) == nil }) {
                    Text("暂无历史数据").font(.system(size: 10)).foregroundStyle(MonitorColor.secondary)
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(metric.rawValue) 最近\(period.rawValue)历史")
        .accessibilityValue(points.last.flatMap(value).map { "最后记录 \(MetricFormat.percent($0))" } ?? "暂无有效数据")
    }
}
