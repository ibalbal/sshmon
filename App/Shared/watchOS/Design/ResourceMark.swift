import SwiftUI
import SSHMonShared

struct ResourceMark: View {
    var color: Color = WatchPalette.accent
    var body: some View {
        Canvas { context, size in
            for index in 0..<3 {
                var path = Path()
                let x = CGFloat(index) * size.width / 3
                path.move(to: CGPoint(x: x + 1, y: size.height - 1))
                path.addLine(to: CGPoint(x: x + size.width / 5, y: 1))
                context.stroke(path, with: .color(color), style: StrokeStyle(lineWidth: max(1.4, size.width / 8), lineCap: .round))
            }
        }.accessibilityHidden(true)
    }
}
