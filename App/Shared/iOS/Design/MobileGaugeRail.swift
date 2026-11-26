import SwiftUI

// MARK: - Calibrated 10-Tick Instrument Rail (Watch Instrument A)

public struct MobileGaugeRail: View {
    @Environment(\.colorScheme) private var colorScheme
    public let value: Double?
    public var tint: Color = MobilePalette.pulse
    public var showTicks: Bool = false
    public var showKnob: Bool = false

    public init(value: Double?, tint: Color = MobilePalette.pulse, showTicks: Bool = false, showKnob: Bool = false) {
        self.value = value
        self.tint = tint
        self.showTicks = showTicks
        self.showKnob = showKnob
    }

    public var body: some View {
        Canvas { context, size in
            let midY = showTicks ? size.height * 0.74 : size.height * 0.5
            let inset: CGFloat = showKnob ? 4 : 2
            let usableW = max(2, size.width - inset * 2)

            if showTicks {
                var ticks = Path()
                for i in 0...10 {
                    let x = inset + usableW * CGFloat(i) / 10.0
                    let h: CGFloat = (i % 5 == 0) ? size.height * 0.34 : size.height * 0.20
                    ticks.move(to: CGPoint(x: x, y: 0))
                    ticks.addLine(to: CGPoint(x: x, y: h))
                }
                let tickInk = colorScheme == .dark ? Color.white.opacity(0.22) : Color.black.opacity(0.18)
                context.stroke(ticks, with: .color(tickInk), lineWidth: 0.75)
            }

            var track = Path()
            track.move(to: CGPoint(x: inset, y: midY))
            track.addLine(to: CGPoint(x: size.width - inset, y: midY))
            let trackInk = colorScheme == .dark ? Color.white.opacity(0.12) : Color.black.opacity(0.09)
            context.stroke(track, with: .color(trackInk), style: StrokeStyle(lineWidth: 2.8, lineCap: .round))

            guard let value, value.isFinite else { return }
            let clamped = min(100, max(0, value))
            let endX = inset + usableW * CGFloat(clamped / 100.0)

            var fill = Path()
            fill.move(to: CGPoint(x: inset, y: midY))
            fill.addLine(to: CGPoint(x: endX, y: midY))
            context.stroke(fill, with: .color(tint), style: StrokeStyle(lineWidth: 2.8, lineCap: .round))

            if showKnob {
                let knobRect = CGRect(x: endX - 3.5, y: midY - 3.5, width: 7, height: 7)
                context.fill(Path(ellipseIn: knobRect), with: .color(MobilePalette.surface))
                context.stroke(Path(ellipseIn: knobRect), with: .color(tint), lineWidth: 1.8)
            }
        }
        .accessibilityHidden(true)
    }
}
