import SwiftUI

// MARK: - Signature Watch Instrument A Triple-Slash Mark

public struct MobileSlashMark: View {
    public var color: Color = MobilePalette.pulse

    public init(color: Color = MobilePalette.pulse) {
        self.color = color
    }

    public var body: some View {
        Canvas { context, size in
            let strokeW = max(1.6, size.width * 0.13)
            for idx in 0..<3 {
                var path = Path()
                let x = CGFloat(idx) * size.width / 3.0
                path.move(to: CGPoint(x: x + 0.8, y: size.height - 1))
                path.addLine(to: CGPoint(x: x + size.width * 0.24, y: 1))
                context.stroke(path, with: .color(color), style: StrokeStyle(lineWidth: strokeW, lineCap: .round))
            }
        }
        .accessibilityHidden(true)
    }
}
