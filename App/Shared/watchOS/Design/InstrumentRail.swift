import SwiftUI
import SSHMonShared

struct InstrumentRail: View {
    let value: Double?
    var color: Color = WatchPalette.text
    var ticks = true
    var body: some View {
        Canvas { context, size in
            let y = size.height * 0.75
            var track = Path()
            track.move(to: CGPoint(x: 2, y: y)); track.addLine(to: CGPoint(x: size.width - 2, y: y))
            context.stroke(track, with: .color(WatchPalette.secondary.opacity(0.32)), style: StrokeStyle(lineWidth: 2, lineCap: .round))
            if ticks {
                var scale = Path()
                for index in 0...10 {
                    let x = 2 + (size.width - 4) * CGFloat(index) / 10
                    scale.move(to: CGPoint(x: x, y: 0)); scale.addLine(to: CGPoint(x: x, y: size.height * 0.24))
                }
                context.stroke(scale, with: .color(WatchPalette.secondary.opacity(0.65)), lineWidth: 0.5)
            }
            guard let value, value.isFinite else { return }
            let x = 2 + (size.width - 4) * min(100, max(0, value)) / 100
            var filled = Path()
            filled.move(to: CGPoint(x: 2, y: y)); filled.addLine(to: CGPoint(x: x, y: y))
            context.stroke(filled, with: .color(color), style: StrokeStyle(lineWidth: 2, lineCap: .round))
            context.fill(Path(ellipseIn: CGRect(x: x - 2, y: y - 2, width: 4, height: 4)), with: .color(color))
        }.accessibilityHidden(true)
    }
}
