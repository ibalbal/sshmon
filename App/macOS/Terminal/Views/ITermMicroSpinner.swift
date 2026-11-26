import Foundation
import SwiftUI
import SSHMonCore

/// Crisp 8-spoke macOS / iTerm2 micro-activity wheel (`11×11` pt).
/// Only mounted while `.connecting` or `.runningCommand`, consuming 0% CPU when idle.
struct ITermMicroSpinner: View {
    let tint: Color
    let paused: Bool

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 12.0, paused: paused)) { context in
            let step = paused
                ? 0
                : Int(floor(context.date.timeIntervalSinceReferenceDate * 12.0)) % 8
            Canvas { graphics, size in
                let center = CGPoint(x: size.width * 0.5, y: size.height * 0.5)
                let innerR = min(size.width, size.height) * 0.24
                let outerR = min(size.width, size.height) * 0.46
                for index in 0..<8 {
                    let age = (step - index + 8) % 8
                    let alpha = max(0.16, 1.0 - Double(age) * 0.115)
                    let angle = Double(index) * (.pi / 4.0) - (.pi / 2.0)
                    let p0 = CGPoint(
                        x: center.x + CGFloat(cos(angle)) * innerR,
                        y: center.y + CGFloat(sin(angle)) * innerR
                    )
                    let p1 = CGPoint(
                        x: center.x + CGFloat(cos(angle)) * outerR,
                        y: center.y + CGFloat(sin(angle)) * outerR
                    )
                    var spoke = Path()
                    spoke.move(to: p0)
                    spoke.addLine(to: p1)
                    graphics.stroke(
                        spoke,
                        with: .color(tint.opacity(alpha)),
                        style: StrokeStyle(lineWidth: 1.35, lineCap: .round)
                    )
                }
            }
            .frame(width: 11, height: 11)
        }
    }
}
