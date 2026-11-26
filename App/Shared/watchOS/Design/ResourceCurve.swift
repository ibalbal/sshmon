import SwiftUI
import SSHMonShared

struct ResourceCurve: View {
    let cpu: [SnapshotPoint]
    var memory: [SnapshotPoint] = []
    var stale = false
    var filledGradient = false
    var body: some View {
        Canvas { context, size in
            guard let end = (cpu + memory).map(\.sampledAt).max() else { return }
            let sampling = WatchCurveSampling.parameters(for: [cpu, memory])
            let window = sampling.window
            for (points, color) in [(memory, WatchPalette.memory), (cpu, WatchPalette.accent)] {
                for segment in WatchCurveSampling.segments(points, endingAt: end, parameters: sampling) {
                    var path = Path()
                    var positions: [CGPoint] = []
                    for point in segment {
                        guard let value = point.value, value.isFinite else { continue }
                        positions.append(CGPoint(x: size.width * (point.sampledAt.timeIntervalSince(end) + window) / window,
                                                 y: 2 + max(0, size.height - 4) * (1 - value / 100)))
                    }
                    guard let first = positions.first, let last = positions.last else { continue }
                    path.move(to: first)
                    for position in positions.dropFirst() { path.addLine(to: position) }
                    let warning = (points.last?.value ?? nil).map { $0 >= 90 } ?? false
                    let ink = stale ? WatchPalette.secondary : (warning ? WatchPalette.warning : color)
                    if positions.count == 1 {
                        context.fill(Path(ellipseIn: CGRect(x: first.x - 1.5, y: first.y - 1.5, width: 3, height: 3)), with: .color(ink))
                    } else {
                        if memory.isEmpty {
                            var area = path
                            area.addLine(to: CGPoint(x: last.x, y: size.height))
                            area.addLine(to: CGPoint(x: first.x, y: size.height)); area.closeSubpath()
                            if filledGradient {
                                context.fill(
                                    area,
                                    with: .linearGradient(
                                        Gradient(colors: [ink.opacity(0.32), ink.opacity(0.0)]),
                                        startPoint: CGPoint(x: 0, y: 0),
                                        endPoint: CGPoint(x: 0, y: size.height)
                                    )
                                )
                            } else {
                                context.fill(area, with: .color(ink.opacity(0.10)))
                            }
                        }
                        context.stroke(
                            path,
                            with: .color(ink),
                            style: StrokeStyle(lineWidth: filledGradient ? 1.8 : 1.1, lineCap: .round, lineJoin: .round)
                        )
                        if filledGradient {
                            let dot = CGRect(x: last.x - 2.2, y: last.y - 2.2, width: 4.4, height: 4.4)
                            context.fill(Path(ellipseIn: dot), with: .color(ink))
                        }
                    }
                }
            }
        }.accessibilityHidden(true)
    }
}
