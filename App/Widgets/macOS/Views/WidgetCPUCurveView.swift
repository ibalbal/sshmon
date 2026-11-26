import SSHMonShared
import SwiftUI
import WidgetKit

struct CPUCurve: View {
    private struct CurveSegmentGeometry {
        let strokePath: Path
        let areaPath: Path?
        let singlePoint: CGPoint?
        let endPoint: CGPoint
    }

    @Environment(\.widgetRenderingMode) private var renderingMode
    @Environment(\.colorScheme) private var colorScheme
    let host: HostSnapshot
    var stale: Bool = false

    var body: some View {
        let theme = OpsWidgetTheme(renderingMode: renderingMode, colorScheme: colorScheme)
        let isHot = (host.cpuPercent ?? 0) >= WidgetHostHealth.highLoadThreshold
        let strokeColor: Color = stale
            ? (theme.isFullColor ? .secondary.opacity(0.65) : .primary.opacity(0.5))
            : (isHot ? theme.amber : theme.mint)

        GeometryReader { geometry in
            let size = geometry.size
            let segments = buildSegments(in: size)

            ZStack {
                // Calibrated instrument reference guides (un-accented for subtle glass etching in .vibrant mode)
                Path { path in
                    let topY: CGFloat = 2.5
                    let midY = size.height * 0.5
                    let botY = max(topY, size.height - 1.5)
                    for y in [midY, botY] {
                        path.move(to: CGPoint(x: 0, y: y))
                        path.addLine(to: CGPoint(x: size.width, y: y))
                    }
                }
                .stroke(
                    theme.hairline,
                    style: StrokeStyle(lineWidth: 0.65, dash: [2.5, 3])
                )

                // Subtle vertical gradient fill strictly in .fullColor mode
                if theme.isFullColor && !segments.isEmpty {
                    Path { path in
                        for segment in segments {
                            if let area = segment.areaPath {
                                path.addPath(area)
                            }
                        }
                    }
                    .fill(
                        LinearGradient(
                            colors: [
                                strokeColor.opacity(colorScheme == .dark ? 0.28 : 0.17),
                                strokeColor.opacity(0.0)
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                }

                // Crisp stroke across both .fullColor and .vibrant / .accented modes
                if !segments.isEmpty {
                    ZStack {
                        Path { path in
                            for segment in segments where segment.singlePoint == nil {
                                path.addPath(segment.strokePath)
                            }
                        }
                        .stroke(
                            strokeColor,
                            style: StrokeStyle(
                                lineWidth: theme.isFullColor ? 1.7 : 1.85,
                                lineCap: .round,
                                lineJoin: .round
                            )
                        )

                        Path { path in
                            for segment in segments {
                                if let pt = segment.singlePoint {
                                    path.addEllipse(in: CGRect(x: pt.x - 1.5, y: pt.y - 1.5, width: 3, height: 3))
                                }
                            }
                            if !stale, let latest = segments.last?.endPoint {
                                path.addEllipse(in: CGRect(x: latest.x - 2.1, y: latest.y - 2.1, width: 4.2, height: 4.2))
                            }
                        }
                        .fill(strokeColor)
                    }
                    .widgetAccentable(!stale)
                }
            }
        }
        .clipped()
        .accessibilityLabel("CPU 最近 60 秒曲线，缺失样本留空，范围零至百分之百")
    }

    private func buildSegments(in size: CGSize) -> [CurveSegmentGeometry] {
        guard let end = host.sampledAt, size.width > 4, size.height > 4 else { return [] }
        let rawSegments = WidgetSnapshotContract.segments(host.cpuHistory, endingAt: end)
        guard !rawSegments.isEmpty else { return [] }

        let topPad: CGFloat = 2.5
        let bottomPad: CGFloat = 2.0
        let leftPad: CGFloat = 1.0
        let rightPad: CGFloat = 3.0
        let usableWidth = max(2, size.width - leftPad - rightPad)
        let usableHeight = max(2, size.height - topPad - bottomPad)
        let minY = topPad
        let maxY = topPad + usableHeight
        let windowStart = end.addingTimeInterval(-60)

        return rawSegments.compactMap { segment -> CurveSegmentGeometry? in
            let coords: [CGPoint] = segment.compactMap { point in
                guard let value = point.value, value.isFinite else { return nil }
                let xRatio = min(1, max(0, point.sampledAt.timeIntervalSince(windowStart) / 60))
                let yRatio = 1 - min(100, max(0, value)) / 100
                return CGPoint(
                    x: leftPad + CGFloat(xRatio) * usableWidth,
                    y: topPad + CGFloat(yRatio) * usableHeight
                )
            }
            guard let first = coords.first, let last = coords.last else { return nil }
            if coords.count == 1 {
                return CurveSegmentGeometry(strokePath: Path(), areaPath: nil, singlePoint: first, endPoint: last)
            }

            var line = Path()
            line.move(to: first)
            for index in 0..<(coords.count - 1) {
                let p0 = coords[max(0, index - 1)]
                let p1 = coords[index]
                let p2 = coords[index + 1]
                let p3 = coords[min(coords.count - 1, index + 2)]
                let cp1 = CGPoint(
                    x: p1.x + (p2.x - p0.x) / 6,
                    y: min(maxY, max(minY, p1.y + (p2.y - p0.y) / 6))
                )
                let cp2 = CGPoint(
                    x: p2.x - (p3.x - p1.x) / 6,
                    y: min(maxY, max(minY, p2.y - (p3.y - p1.y) / 6))
                )
                line.addCurve(to: p2, control1: cp1, control2: cp2)
            }

            var area = line
            area.addLine(to: CGPoint(x: last.x, y: size.height))
            area.addLine(to: CGPoint(x: first.x, y: size.height))
            area.closeSubpath()

            return CurveSegmentGeometry(strokePath: line, areaPath: area, singlePoint: nil, endPoint: last)
        }
    }
}
