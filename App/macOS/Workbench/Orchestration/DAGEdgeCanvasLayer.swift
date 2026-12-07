import SwiftUI
import SSHMonCore

/// 60/120fps native SwiftUI `Canvas` rendering cubic Bezier dependency edges from `DAGLayoutEngine`.
/// Running destination edges animate a subtle flowing dash phase strictly when `!reduceMotion`.
struct DAGEdgeCanvasLayer: View {
    let layout: DAGLayoutResult
    let nodesByID: [String: DAGNodeRecord]
    let animateRunning: Bool

    var body: some View {
        if animateRunning {
            TimelineView(.animation(minimumInterval: 1.0 / 60.0)) { timeline in
                let cycle = timeline.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1.6) / 1.6
                // -22pt == -2 * (dash 6 + gap 5) for a seamless continuous dash loop.
                canvas(dashPhase: CGFloat(cycle) * -22.0, dashedRunning: true)
            }
        } else {
            canvas(dashPhase: 0, dashedRunning: false)
        }
    }

    private func canvas(dashPhase: CGFloat, dashedRunning: Bool) -> some View {
        Canvas { ctx, _ in
            for edge in layout.edges {
                let dstStatus = nodesByID[edge.to]?.status ?? .pending
                let srcStatus = nodesByID[edge.from]?.status ?? .pending
                var path = Path()
                path.move(to: CGPoint(x: edge.start.x, y: edge.start.y))
                path.addCurve(
                    to: CGPoint(x: edge.end.x, y: edge.end.y),
                    control1: CGPoint(x: edge.control1.x, y: edge.control1.y),
                    control2: CGPoint(x: edge.control2.x, y: edge.control2.y)
                )
                let (color, style) = edgeStyle(src: srcStatus, dst: dstStatus, dashPhase: dashPhase, dashedRunning: dashedRunning)
                ctx.stroke(path, with: .color(color), style: style)

                let tip = CGPoint(x: edge.end.x, y: edge.end.y)
                var arrow = Path()
                arrow.move(to: tip)
                arrow.addLine(to: CGPoint(x: tip.x - 6, y: tip.y - 3.5))
                arrow.addLine(to: CGPoint(x: tip.x - 6, y: tip.y + 3.5))
                arrow.closeSubpath()
                ctx.fill(arrow, with: .color(color))
            }
        }
        .allowsHitTesting(false)
    }

    private func edgeStyle(
        src: DAGNodeStatus,
        dst: DAGNodeStatus,
        dashPhase: CGFloat,
        dashedRunning: Bool
    ) -> (Color, StrokeStyle) {
        if dst == .running {
            let style = dashedRunning
                ? StrokeStyle(lineWidth: 2.2, lineCap: .round, dash: [6, 5], dashPhase: dashPhase)
                : StrokeStyle(lineWidth: 2.2, lineCap: .round)
            return (MonitorColor.blue, style)
        }
        if src == .passed && dst == .passed {
            return (MonitorColor.mint.opacity(0.75), StrokeStyle(lineWidth: 1.8, lineCap: .round))
        }
        if dst == .waitingGate {
            return (MonitorColor.copper.opacity(0.85), StrokeStyle(lineWidth: 1.8, lineCap: .round, dash: [4, 3]))
        }
        if dst == .failed {
            return (MonitorColor.coral.opacity(0.75), StrokeStyle(lineWidth: 1.8, lineCap: .round))
        }
        return (SettingsPalette.tertiaryText.opacity(0.45), StrokeStyle(lineWidth: 1.4, lineCap: .round))
    }
}
