import SwiftUI
import SSHMonShared

/// Auto-ranging smooth waveform for Apple Stocks-style Fleet Ticker Cards.
public struct MobileStocksWaveform: View {
    @Environment(\.colorScheme) private var colorScheme
    public let points: [SnapshotPoint]
    public var color: Color = MobilePalette.mint
    public var showEndDot: Bool = true

    public init(points: [SnapshotPoint], color: Color = MobilePalette.mint, showEndDot: Bool = true) {
        self.points = points
        self.color = color
        self.showEndDot = showEndDot
    }

    public var body: some View {
        Canvas { context, size in
            let valid = points.compactMap { pt -> Double? in
                guard let v = pt.value, v.isFinite else { return nil }
                return v
            }
            guard valid.count >= 2 else {
                // Subtle baseline when waiting for second sample
                let midY = size.height * 0.55
                var base = Path()
                base.move(to: CGPoint(x: 2, y: midY))
                base.addLine(to: CGPoint(x: size.width - 2, y: midY))
                context.stroke(base, with: .color(MobilePalette.line), style: StrokeStyle(lineWidth: 1.2, dash: [3, 3]))
                return
            }

            let rawMin = valid.min() ?? 0
            let rawMax = valid.max() ?? 100
            let minV = max(0, rawMin - 8)
            let maxV = min(100, max(minV + 18, rawMax + 8))
            let span = max(5, maxV - minV)

            let topPad: CGFloat = 3.5
            let botPad: CGFloat = 2.5
            let usableH = max(2, size.height - topPad - botPad)
            let usableW = max(2, size.width - (showEndDot ? 5 : 2))

            let coords: [CGPoint] = valid.enumerated().map { idx, val in
                let x = 1 + usableW * CGFloat(idx) / CGFloat(valid.count - 1)
                let norm = min(1.0, max(0.0, (val - minV) / span))
                let y = topPad + usableH * CGFloat(1.0 - norm)
                return CGPoint(x: x, y: y)
            }

            guard let built = MobileSpline.build(coords: coords, canvasHeight: size.height) else { return }

            let fillTopAlpha = colorScheme == .dark ? 0.25 : 0.16
            context.fill(
                built.area,
                with: .linearGradient(
                    Gradient(colors: [color.opacity(fillTopAlpha), color.opacity(0.0)]),
                    startPoint: CGPoint(x: 0, y: 0),
                    endPoint: CGPoint(x: 0, y: size.height)
                )
            )
            context.stroke(
                built.line,
                with: .color(color),
                style: StrokeStyle(lineWidth: 1.75, lineCap: .round, lineJoin: .round)
            )

            if showEndDot {
                let dotRect = CGRect(x: built.last.x - 2.3, y: built.last.y - 2.3, width: 4.6, height: 4.6)
                context.fill(Path(ellipseIn: dotRect), with: .color(color))
            }
        }
        .accessibilityHidden(true)
    }
}
