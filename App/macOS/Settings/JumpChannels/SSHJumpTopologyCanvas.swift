import SwiftUI
import SSHMonCore

/// Precision SwiftUI `Canvas` backdrop + live trunk beam + cubic Bézier fan-out branches.
struct SSHJumpTopologyCanvas: View {
    let probeState: JumpChannelProbeState
    let branches: [SSHJumpTopologyBranch]
    let reduceMotion: Bool

    @Environment(\.colorScheme) private var colorScheme

    private var isDark: Bool { colorScheme == .dark }
    private var isReachable: Bool { if case .reachable = probeState { return true }; return false }
    private var isProbing: Bool { if case .probing = probeState { return true }; return false }
    private var isFailed: Bool { if case .failed = probeState { return true }; return false }

    private var bastionTint: Color {
        switch probeState {
        case .reachable: return MonitorColor.mint
        case .failed: return MonitorColor.coral
        case .probing: return MonitorColor.blue
        case .untested: return MonitorColor.secondary
        }
    }

    private static let isStaticRenderSession: Bool = ProcessInfo.processInfo.arguments.contains("--render-settings")

    var body: some View {
        let animated = !reduceMotion && !Self.isStaticRenderSession && (isReachable || isProbing)
        TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: !animated)) { timeline in
            Canvas { context, size in
                let raw = animated
                    ? timeline.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 2.8) / 2.8
                    : 0.62
                drawScene(in: &context, size: size, phase: CGFloat(raw < 0 ? raw + 1 : raw))
            }
        }
    }

    private func drawScene(in context: inout GraphicsContext, size: CGSize, phase: CGFloat) {
        guard size.width > 40, size.height > 40 else { return }
        let geo = SSHJumpTopologyGeometry(size: size, branchCount: branches.count)
        drawMicroDotGrid(in: &context, size: size)
        drawAmbientHalos(in: &context, geo: geo)
        drawNodeHalos(in: &context, geo: geo, phase: phase)
        drawTrunkBeam(in: &context, geo: geo, phase: phase)
        drawFanOutBranches(in: &context, geo: geo, phase: phase)
    }

    private func drawMicroDotGrid(in context: inout GraphicsContext, size: CGSize) {
        var path = Path()
        var y: CGFloat = 9
        while y < size.height - 4 {
            var x: CGFloat = 10
            while x < size.width - 4 {
                path.addEllipse(in: CGRect(x: x, y: y, width: 1.1, height: 1.1))
                x += 14
            }
            y += 14
        }
        context.fill(path, with: .color(isDark ? Color.white.opacity(0.055) : Color.black.opacity(0.065)))
    }

    private func drawAmbientHalos(in context: inout GraphicsContext, geo: SSHJumpTopologyGeometry) {
        let origin = CGPoint(x: geo.leftX, y: geo.centerY)
        context.fill(
            circlePath(center: origin, radius: 52),
            with: .radialGradient(
                Gradient(colors: [MonitorColor.blue.opacity(isDark ? 0.09 : 0.055), .clear]),
                center: origin, startRadius: 6, endRadius: 52
            )
        )
        guard isReachable || isFailed || isProbing else { return }
        let hub = CGPoint(x: geo.centerX, y: geo.centerY)
        let r = min(geo.size.width * 0.32, 128)
        let peak = isDark ? 0.135 : 0.085
        context.fill(
            circlePath(center: hub, radius: r),
            with: .radialGradient(
                Gradient(colors: [bastionTint.opacity(peak), bastionTint.opacity(peak * 0.35), .clear]),
                center: hub, startRadius: 8, endRadius: r
            )
        )
    }

    private func drawNodeHalos(in context: inout GraphicsContext, geo: SSHJumpTopologyGeometry, phase: CGFloat) {
        let origin = CGPoint(x: geo.leftX, y: geo.centerY)
        let originRing = circlePath(center: origin, radius: 22)
        context.fill(originRing, with: .color(MonitorColor.blue.opacity(isDark ? 0.07 : 0.055)))
        context.stroke(originRing, with: .color(MonitorColor.blue.opacity(isDark ? 0.22 : 0.18)), lineWidth: 0.75)

        let hub = CGPoint(x: geo.centerX, y: geo.centerY)
        context.stroke(
            circlePath(center: hub, radius: 29),
            with: .color(bastionTint.opacity(isDark ? 0.17 : 0.14)),
            lineWidth: 0.6
        )
        if isReachable || isProbing {
            var ticks = Path()
            for angle in [0.0, Double.pi * 0.5, Double.pi, Double.pi * 1.5] {
                let c = CGFloat(cos(angle)), s = CGFloat(sin(angle))
                ticks.move(to: CGPoint(x: hub.x + c * 27.5, y: hub.y + s * 27.5))
                ticks.addLine(to: CGPoint(x: hub.x + c * 31.0, y: hub.y + s * 31.0))
            }
            context.stroke(ticks, with: .color(bastionTint.opacity(isDark ? 0.30 : 0.25)), lineWidth: 0.8)
        }

        let midRing = circlePath(center: hub, radius: 23)
        context.fill(midRing, with: .color(bastionTint.opacity(isDark ? 0.08 : 0.06)))
        context.stroke(midRing, with: .color(bastionTint.opacity(isDark ? 0.26 : 0.21)), lineWidth: 0.75)

        if isReachable || isProbing {
            let waveRadius = 20 + phase * 14
            let waveAlpha = Double(max(0, (1 - phase) * (isDark ? 0.26 : 0.19)))
            context.stroke(
                circlePath(center: hub, radius: waveRadius),
                with: .color(bastionTint.opacity(waveAlpha)),
                lineWidth: 0.9
            )
        }
    }

    private func drawTrunkBeam(in context: inout GraphicsContext, geo: SSHJumpTopologyGeometry, phase: CGFloat) {
        let start = CGPoint(x: geo.trunkStartX, y: geo.centerY)
        let end = CGPoint(x: geo.trunkEndX, y: geo.centerY)
        guard end.x > start.x + 8 else { return }

        if isReachable {
            let line = linePath(from: start, to: end)
            context.stroke(
                line,
                with: .linearGradient(
                    Gradient(colors: [
                        MonitorColor.blue.opacity(isDark ? 0.24 : 0.16),
                        MonitorColor.mint.opacity(isDark ? 0.28 : 0.18)
                    ]),
                    startPoint: start, endPoint: end
                ),
                style: StrokeStyle(lineWidth: 6, lineCap: .round)
            )
            context.stroke(
                line,
                with: .linearGradient(Gradient(colors: [MonitorColor.blue, MonitorColor.mint]), startPoint: start, endPoint: end),
                style: StrokeStyle(lineWidth: 2, lineCap: .round)
            )
            let span = end.x - start.x
            // Sleek directional chevron positioned cleanly at t = 0.36 so orb and chevron stay separated
            drawChevron(
                in: &context,
                tip: CGPoint(x: start.x + span * 0.36, y: geo.centerY),
                color: MonitorColor.mint.opacity(0.9)
            )
            // Luminous gliding packet comet (at static phase 0.62 -> t = 0.66, well clear of chevron & hub ring)
            let t = 0.16 + phase * 0.80
            let clampedT = min(0.84, max(0.16, t))
            let head = CGPoint(x: start.x + span * clampedT, y: geo.centerY)
            let tail = CGPoint(x: max(start.x, head.x - span * 0.22), y: geo.centerY)
            context.stroke(
                linePath(from: tail, to: head),
                with: .linearGradient(Gradient(colors: [.clear, MonitorColor.mint.opacity(0.9)]), startPoint: tail, endPoint: head),
                style: StrokeStyle(lineWidth: 2.6, lineCap: .round)
            )
            drawLightPacket(in: &context, at: head, tint: MonitorColor.mint, radius: 3.3)
        } else if isProbing {
            context.stroke(
                linePath(from: start, to: end),
                with: .color(MonitorColor.blue.opacity(isDark ? 0.22 : 0.18)),
                style: StrokeStyle(lineWidth: 1.6, lineCap: .round)
            )
            let t = 0.10 + phase * 0.80
            let head = CGPoint(x: start.x + (end.x - start.x) * t, y: geo.centerY)
            let tail = CGPoint(x: max(start.x, head.x - (end.x - start.x) * 0.30), y: geo.centerY)
            let pulse = linePath(from: tail, to: head)
            context.stroke(
                pulse,
                with: .linearGradient(Gradient(colors: [.clear, MonitorColor.blue.opacity(0.32)]), startPoint: tail, endPoint: head),
                style: StrokeStyle(lineWidth: 5.5, lineCap: .round)
            )
            context.stroke(
                pulse,
                with: .linearGradient(Gradient(colors: [.clear, MonitorColor.blue]), startPoint: tail, endPoint: head),
                style: StrokeStyle(lineWidth: 2, lineCap: .round)
            )
            drawLightPacket(in: &context, at: head, tint: MonitorColor.blue, radius: 3.0)
        } else if isFailed {
            let midX = geo.trunkMidX
            let style = StrokeStyle(lineWidth: 1.5, lineCap: .round, dash: [4, 3.5])
            if midX - 10 > start.x {
                context.stroke(linePath(from: start, to: CGPoint(x: midX - 10, y: geo.centerY)), with: .color(MonitorColor.coral.opacity(0.78)), style: style)
            }
            if end.x > midX + 10 {
                context.stroke(linePath(from: CGPoint(x: midX + 10, y: geo.centerY), to: end), with: .color(MonitorColor.coral.opacity(0.42)), style: style)
            }
            let spark = CGPoint(x: midX, y: geo.centerY)
            context.fill(
                circlePath(center: spark, radius: 13),
                with: .radialGradient(Gradient(colors: [MonitorColor.coral.opacity(isDark ? 0.28 : 0.18), .clear]), center: spark, startRadius: 2, endRadius: 13)
            )
        } else {
            context.stroke(
                linePath(from: start, to: end),
                with: .color(SettingsPalette.tertiaryText.opacity(0.42)),
                style: StrokeStyle(lineWidth: 1.4, lineCap: .round, dash: [4, 4])
            )
            drawChevron(in: &context, tip: CGPoint(x: end.x - 1, y: geo.centerY), color: SettingsPalette.tertiaryText.opacity(0.5))
        }
    }

    private func drawFanOutBranches(in context: inout GraphicsContext, geo: SSHJumpTopologyGeometry, phase: CGFloat) {
        let hasLiveBranch = isReachable && branches.contains(where: \.isOnline)
        context.fill(
            circlePath(center: CGPoint(x: geo.hubExitX, y: geo.centerY), radius: 2),
            with: .color(hasLiveBranch ? MonitorColor.mint.opacity(0.85) : SettingsPalette.tertiaryText.opacity(0.45))
        )

        for (index, branch) in branches.enumerated() {
            let (p0, cp1, cp2, p3) = geo.branchCurve(at: index)
            var path = Path()
            path.move(to: p0)
            path.addCurve(to: p3, control1: cp1, control2: cp2)

            let active = isReachable && branch.isOnline && !branch.isPlaceholder && !branch.isOverflow
            if active {
                context.stroke(path, with: .color(MonitorColor.mint.opacity(isDark ? 0.17 : 0.11)), style: StrokeStyle(lineWidth: 4.5, lineCap: .round))
                context.stroke(
                    path,
                    with: .linearGradient(Gradient(colors: [MonitorColor.mint.opacity(0.9), MonitorColor.mint.opacity(0.55)]), startPoint: p0, endPoint: p3),
                    style: StrokeStyle(lineWidth: 1.55, lineCap: .round)
                )
                // Offset each branch's phase so flow dots spread cleanly along their curves
                // and stay well clear of the hub junction (t in [0.28, 0.86]).
                let staticOffsets: [CGFloat] = [0.54, 0.74, 0.36]
                let curveT: CGFloat
                if !reduceMotion && !Self.isStaticRenderSession {
                    let branchPhase = (phase + CGFloat(index) * 0.31).truncatingRemainder(dividingBy: 1.0)
                    curveT = 0.26 + branchPhase * 0.60
                } else {
                    curveT = staticOffsets[index % staticOffsets.count]
                }
                let dotPos = SSHJumpTopologyGeometry.cubicPoint(p0: p0, cp1: cp1, cp2: cp2, p3: p3, t: curveT)
                drawLightPacket(in: &context, at: dotPos, tint: MonitorColor.mint, radius: 2.5)
                context.fill(circlePath(center: p3, radius: 2.2), with: .color(MonitorColor.mint.opacity(0.9)))
            } else {
                let dashed = !isReachable || branch.isPlaceholder || branch.isOverflow
                context.stroke(
                    path,
                    with: .color(SettingsPalette.tertiaryText.opacity(isDark ? 0.35 : 0.34)),
                    style: StrokeStyle(lineWidth: 1.2, lineCap: .round, dash: dashed ? [3.5, 3.5] : [])
                )
                context.fill(circlePath(center: p3, radius: 1.8), with: .color(SettingsPalette.tertiaryText.opacity(0.45)))
            }
        }
    }

    private func drawLightPacket(in context: inout GraphicsContext, at point: CGPoint, tint: Color, radius: CGFloat) {
        let halo = radius * 2.5
        context.fill(
            circlePath(center: point, radius: halo),
            with: .radialGradient(Gradient(colors: [tint.opacity(isDark ? 0.55 : 0.42), .clear]), center: point, startRadius: 0.5, endRadius: halo)
        )
        context.fill(circlePath(center: point, radius: radius), with: .color(tint))
        context.fill(circlePath(center: point, radius: radius * 0.52), with: .color(Color.white.opacity(0.94)))
    }

    private func drawChevron(in context: inout GraphicsContext, tip: CGPoint, color: Color) {
        var chevron = Path()
        chevron.move(to: CGPoint(x: tip.x - 4.5, y: tip.y - 3.2))
        chevron.addLine(to: tip)
        chevron.addLine(to: CGPoint(x: tip.x - 4.5, y: tip.y + 3.2))
        context.stroke(chevron, with: .color(color), style: StrokeStyle(lineWidth: 1.4, lineCap: .round, lineJoin: .round))
    }

    private func circlePath(center: CGPoint, radius: CGFloat) -> Path {
        Path(ellipseIn: CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2))
    }

    private func linePath(from start: CGPoint, to end: CGPoint) -> Path {
        var path = Path()
        path.move(to: start)
        path.addLine(to: end)
        return path
    }
}
